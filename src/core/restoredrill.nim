## The check that the backup of the shard's rqlite can be restored (docs/database.md, section 9; the CronJob of the chart `cinim-shard` runs it every day). A backup nobody has restored is a hope.
##
## It is two steps in two containers of one Pod, with a node of rqlite between them that restores the newest backup at its start (`-auto-restore`, from the same place the live nodes upload to):
##   `core restore-drill begin`   puts a marker row into the live database (`restore_drills`), waits until the leader has uploaded a backup, changes the row, and waits for the next upload:
##                                the second upload is not skipped (rqlite skips one when nothing changed) and holds the marker with its last value. Without a backup in time the drill fails: backups are not made.
##   (the node restores)
##   `core restore-drill verify`  asks the restored node: `PRAGMA integrity_check` says ok; the tables of the schema are there (and no table that the live database lacks); the migrations are not newer;
##                                the marker is there with its last value (so the backup is recent and is the live one); the sealed master secret is there; the chain of the audit is whole. The verdict, the
##                                time from the marker to the upload and the checks are written into the marker row, and the core shows the last of them as `cinim_rqlite_restore_drill_*` (docs/metrics.md).
## The counts of rows are written down, not judged: the live database moves on while the drill runs.
import std/[json, strutils, times, os, httpclient]
import ../common/[rqlite, clock, ids]
import audit, rqmonitor

const
  keyTables* = ["organizations", "users", "roles", "vault_meta", "org_keys", "secrets", "runs", "audit_events", "bundles", "schema_migrations", "restore_drills"]
  defaultPollMs* = 2000
  keepDays = 90

type
  Check* = object
    name*, detail*: string
    ok*: bool
  DrillReport* = object
    ok*: bool
    lagMs*: int64
    checks*: seq[Check]
    counts*: JsonNode                  ## the rows of the key tables in the live and in the restored database, written down and not judged

func check(name: string; ok: bool; detail = ""): Check = Check(name: name, ok: ok, detail: detail)

func verdict*(checks: openArray[Check]): bool =
  ## a drill is good when every check is; no check at all is not good
  if checks.len == 0: return false
  for c in checks:
    if not c.ok: return false
  true

func view*(r: DrillReport): JsonNode =
  var cs = newJArray()
  for c in r.checks: cs.add %*{"name": c.name, "ok": c.ok, "detail": c.detail}
  result = %*{"ok": r.ok, "backup_lag_ms": r.lagMs, "checks": cs}
  if r.counts != nil: result["counts"] = r.counts

# ------------------------------------------------------------------ the first step

type UploadCounter* = proc (): tuple[known: bool, total: int64] {.closure.}
  ## the number of backups the cluster has uploaded since its nodes started; `known` is false when the nodes could not be listed

proc liveUploads*(liveUrl: string): UploadCounter =
  ## the backups the nodes of the cluster at `liveUrl` have uploaded (the leader does it), read from `/nodes` and `/debug/vars` of each
  result = proc (): tuple[known: bool, total: int64] =
    let cl = pollCluster(liveUrl)
    if not cl.asked: return
    var total = 0'i64
    for n in cl.nodes: total += n.uploadsOk
    (true, total)

proc waitForUpload(uploads: UploadCounter; baseline: int64; deadline: float; what: string; pollMs: int): tuple[ok: bool, error: string] =
  while epochTime() < deadline:
    let u = uploads()
    if u.known and u.total > baseline: return (true, "")
    sleep pollMs
  (false, "no backup was uploaded " & what & ": the leader of rqlite is not backing up (docs/database.md, section 9)")

proc beginDrill*(c: var RqClient; uploads: UploadCounter; timeoutSeconds: int; pollMs = defaultPollMs): tuple[ok: bool, id, error: string, lagMs: int64] =
  ## the marker, and the two uploads that carry it
  let deadline = epochTime() + float(timeoutSeconds)
  let first = uploads()
  if not first.known: return (false, "", "the nodes of rqlite could not be listed", 0'i64)
  let id = newId()
  let started = nowMs()
  discard c.execute(%*[["INSERT INTO restore_drills (id, started_at, detail) VALUES (?, ?, '{\"step\": \"marker\"}')", id, started]])
  let one = waitForUpload(uploads, first.total, deadline, "after the marker", pollMs)
  if not one.ok: return (false, id, one.error, 0'i64)
  # the upload may have begun before the marker was written; one more change makes sure that the next one has it, and an upload is not skipped when something changed
  let second = uploads()
  discard c.execute(%*[["UPDATE restore_drills SET detail = '{\"step\": \"marker, changed\"}' WHERE id = ?", id]])
  let two = waitForUpload(uploads, second.total, deadline, "after the marker was changed", pollMs)
  if not two.ok: return (false, id, two.error, 0'i64)
  (true, id, "", nowMs() - started)

# ------------------------------------------------------------------ the second step

proc waitReady*(url: string; seconds: int; pollMs = defaultPollMs): bool =
  ## whether the node at `url` answers `/readyz` with 200 within `seconds`: a node that restores a backup is not ready until it has loaded it
  let deadline = epochTime() + float(seconds)
  while true:
    var http = newHttpClient(timeout = 3000)
    try:
      if http.get(url.strip(chars = {'/'}) & "/readyz").code == Http200: return true
    except CatchableError: discard                 # not up yet
    finally: http.close()
    if epochTime() >= deadline: return false
    sleep pollMs

proc rows(c: var RqClient; sql: string; args: varargs[JsonNode]): seq[seq[JsonNode]] =
  var stmt = %*[sql]
  for a in args: stmt.add a
  let v = c.query(%*[stmt], level = rlWeak)["results"][0]{"values"}
  if v != nil:
    for r in v: result.add r.elems

proc tableNames(c: var RqClient): seq[string] =
  for r in c.rows("SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"): result.add r[0].getStr

proc countOf(c: var RqClient; table: string): int64 =
  let r = c.rows("SELECT count(*) FROM " & table)
  if r.len > 0: r[0][0].getBiggestInt else: -1

proc verifyRestored*(live, restored: var RqClient; markerId: string; lagMs: int64): DrillReport =
  ## the checks of the second step; `live` and `restored` are clients of the two databases
  var cs: seq[Check]
  let integrity = restored.rows("PRAGMA integrity_check")
  cs.add check("integrity_check", integrity.len == 1 and integrity[0][0].getStr == "ok", (if integrity.len > 0: integrity[0][0].getStr else: "no answer"))
  let liveTables = live.tableNames
  let restoredTables = restored.tableNames
  var missing, extra: seq[string]
  for t in keyTables:
    if t notin restoredTables: missing.add t
  for t in restoredTables:
    if t notin liveTables: extra.add t
  cs.add check("tables", missing.len == 0 and extra.len == 0, (if missing.len > 0: "missing: " & missing.join(", ") & "; " else: "") & (if extra.len > 0: "not in the live database: " & extra.join(", ") else: "") &
    (if missing.len == 0 and extra.len == 0: $restoredTables.len & " tables" else: ""))
  let lm = live.rows("SELECT COALESCE(max(version), 0) FROM schema_migrations")
  let rm = restored.rows("SELECT COALESCE(max(version), 0) FROM schema_migrations")
  let liveV = if lm.len > 0: lm[0][0].getBiggestInt else: -1
  let restoredV = if rm.len > 0: rm[0][0].getBiggestInt else: -2
  cs.add check("migrations", restoredV >= 1 and restoredV <= liveV, "restored step " & $restoredV & ", live step " & $liveV)
  let marker = restored.rows("SELECT detail FROM restore_drills WHERE id = ?", %markerId)
  cs.add check("marker", marker.len == 1 and marker[0][0].getStr.contains("marker, changed"), (if marker.len == 1: marker[0][0].getStr else: "the marker row is not in the restored database: the backup is not the live one, or is older than the drill"))
  let vault = if "vault_meta" in restoredTables: restored.countOf("vault_meta") else: -1
  let liveVault = if "vault_meta" in liveTables: live.countOf("vault_meta") else: -1
  cs.add check("vault_meta", vault >= 1 and vault == liveVault, "restored " & $vault & " rows, live " & $liveVault)
  var counts = newJObject()
  for t in keyTables:
    if t in restoredTables and t in liveTables: counts[t] = %*{"live": live.countOf(t), "restored": restored.countOf(t)}
  let chain = restored.verifyChain()
  cs.add check("audit_chain", chain.ok, (if chain.ok: $chain.checked & " records" else: chain.problem))
  DrillReport(ok: verdict(cs), lagMs: lagMs, checks: cs, counts: counts)

proc finishDrill*(c: var RqClient; id: string; rep: DrillReport) =
  let d = rep.view
  discard c.execute(%*[["UPDATE restore_drills SET finished_at = ?, ok = ?, backup_lag_ms = ?, detail = ? WHERE id = ?", nowMs(), (if rep.ok: 1 else: 0), rep.lagMs, $d, id],
                       ["DELETE FROM restore_drills WHERE started_at < ?", nowMs() - keepDays * 86400 * 1000]], transaction = true)

# ------------------------------------------------------------------ what the core shows

proc drillMetrics*(c: var RqClient): string =
  ## Prometheus text (docs/metrics.md): the time of the last good drill (0: none yet), the verdict of the last one that ended, and the time a backup took to come (from the marker to the upload)
  let last = c.query(%*[["SELECT finished_at, ok, backup_lag_ms FROM restore_drills WHERE finished_at > 0 ORDER BY started_at DESC LIMIT 1"],
                        ["SELECT COALESCE(max(finished_at), 0) FROM restore_drills WHERE ok = 1"]], level = rlWeak)["results"]
  let lv = last[0]{"values"}
  let good = last[1]["values"][0][0].getBiggestInt
  result = "# HELP cinim_rqlite_restore_drill_last_success_timestamp_seconds When the last restore drill that passed ended (0: none has yet).\n# TYPE cinim_rqlite_restore_drill_last_success_timestamp_seconds gauge\n" &
           "cinim_rqlite_restore_drill_last_success_timestamp_seconds " & $(good div 1000) & "\n"
  if lv != nil and lv.len > 0:
    result.add "# HELP cinim_rqlite_restore_drill_last_ok 1 when the last restore drill that ended passed, 0 when it failed.\n# TYPE cinim_rqlite_restore_drill_last_ok gauge\ncinim_rqlite_restore_drill_last_ok " & $lv[0][1].getInt & "\n" &
               "# HELP cinim_rqlite_restore_drill_backup_lag_seconds From the marker of the last drill to the upload that held it: how long a change waits for its backup.\n# TYPE cinim_rqlite_restore_drill_backup_lag_seconds gauge\ncinim_rqlite_restore_drill_backup_lag_seconds " &
               $(lv[0][2].getBiggestInt div 1000) & "\n"

# ------------------------------------------------------------------ the command

proc argOf(args: seq[string]; name: string; default = ""): string =
  for i in 0 ..< args.len:
    if args[i] == "--" & name and i + 1 < args.len: return args[i + 1]
    if args[i].startsWith("--" & name & "="): return args[i]["--".len + name.len + 1 .. ^1]
  default

proc runDrill*(args: seq[string]): int =
  ## `restore-drill begin --live URL --out FILE [--timeout SECONDS]` and `restore-drill verify --live URL --restored URL --marker FILE [--wait SECONDS]`; the exit code is 0 when the step passed
  if args.len == 0 or args[0] notin ["begin", "verify"]:
    stderr.writeLine "usage: restore-drill begin --live URL --out FILE [--timeout SECONDS] | restore-drill verify --live URL --restored URL --marker FILE"
    return 2
  let liveUrl = argOf(args, "live")
  if liveUrl.len == 0:
    stderr.writeLine "restore-drill: --live is the address of the rqlite that is backed up"
    return 2
  var live = newRq(liveUrl)
  case args[0]
  of "begin":
    let outFile = argOf(args, "out")
    if outFile.len == 0:
      stderr.writeLine "restore-drill begin: --out is the file the marker is written to"
      return 2
    let timeout = try: parseInt(argOf(args, "timeout", "1200")) except ValueError: 1200
    let b = live.beginDrill(liveUploads(liveUrl), timeout)
    if b.id.len > 0: writeFile(outFile, b.id & "\n" & $b.lagMs & "\n")
    if not b.ok:
      stderr.writeLine "restore-drill begin: " & b.error
      if b.id.len > 0:
        live.finishDrill(b.id, DrillReport(ok: false, checks: @[check("backup", false, b.error)]))
      return 1
    echo "restore-drill begin: marker ", b.id, ", the backup came in ", b.lagMs div 1000, " s"
    0
  else:
    let restoredUrl = argOf(args, "restored")
    let markerFile = argOf(args, "marker")
    if restoredUrl.len == 0 or markerFile.len == 0:
      stderr.writeLine "restore-drill verify: --restored is the address of the node that restored the backup, --marker the file that begin wrote"
      return 2
    let lines = readFile(markerFile).splitLines
    if lines.len < 2 or lines[0].len == 0:
      stderr.writeLine "restore-drill verify: the marker file is empty: the first step did not end"
      return 1
    let waitSeconds = try: parseInt(argOf(args, "wait", "300")) except ValueError: 300
    if not waitReady(restoredUrl, waitSeconds):
      let msg = "the node that restores the backup was not ready in " & $waitSeconds & " s: the backup could not be read or restored (its log says why)"
      stderr.writeLine "restore-drill verify: " & msg
      live.finishDrill(lines[0], DrillReport(ok: false, checks: @[check("restore", false, msg)]))
      return 1
    var restored = newRq(restoredUrl)
    let rep = verifyRestored(live, restored, lines[0], (try: parseBiggestInt(lines[1]) except ValueError: 0'i64))
    live.finishDrill(lines[0], rep)
    for ch in rep.checks: echo (if ch.ok: "  ok     " else: "  FAILED ") & ch.name & ": " & ch.detail
    echo "restore-drill verify: ", (if rep.ok: "the backup was restored and checks out" else: "the backup does NOT check out")
    if rep.ok: 0 else: 1
