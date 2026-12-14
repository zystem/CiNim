## The archive of finished runs and the terms of keeping (docs/database.md, sections 5.5 and 12, stage 4).
##
## A run that ended `archive_after_days` ago (7 by default) is written as one compressed object into the store of its organisation (the purpose `history`): its journal with the hashes,
## its jobs, steps and attempts, its bundle and its row. Then the rows are deleted from rqlite, and `runs` keeps the result, the totals and the reference (`archived_at`, `archive_*`).
## The order, each step can be repeated and a break at any point loses nothing:
##   1. read the rows (linearizable) and check the chain of the journal against the tip of the run (a run that does not check is not exported: the rows are the evidence);
##   2. write the object under a key that belongs to this version of the run (`history/<tenant>/<run>/v<version>.jsonl.gz`, never written again with other content);
##   3. read the size and the SHA-256 back from the store;
##   4. one write: `UPDATE runs SET archived_at ... WHERE id = ? AND archived_at = 0 AND version = ? AND the state is final`. A retry of the run changes `version` (and the trigger of
##      schema v1 refuses to move an archived run out of a final state), so the retry and the publication cannot both win; the one that lost leaves the object (which is deleted) or the run as it was;
##   5. delete the rows of the run in batches, only for a run whose pointer is published.
## `run_retention_days` (90) ends the life of the row and of the archive. A run under a legal hold (core/holds.nim) is never deleted. An organisation may shorten both terms
## (`org_retention`), never lengthen them. Reading the archive checks the SHA-256 of the object and the chain of the journal against `runs.journal_tip`: an object that does not
## agree with the database is reported as damaged, not shown as the truth.
import std/[json, strutils, sets, os, atomics, tables, times]
import crunchy
import nimgrpc/compress/gzip
import ../common/[rqlite, clock, states, storagebackend]
import journalchain, holds, objectstore

const
  archiveFormat* = 1
  defaultArchiveAfterDays* = 7'i64
  defaultRunRetentionDays* = 90'i64
  exportBatch* = 50                      ## runs written to the store in one pass
  passBudgetSeconds* = 30.0              ## a pass stops starting new work after this long: it runs in the thread of the watchdog, which has the liveness of the steps to look at
  deleteBatch* = 500                     ## rows deleted in one statement
  retentionBatch* = 100                  ## runs deleted for the term in one pass
  maxArchiveBytes* = 512 * 1024 * 1024   ## an object of the archive is read up to this size (and unpacked up to twice it)
  finishWindowDays* = 3                  ## a run archived within this time that still has rows is finished by the next pass
  overdueGraceSeconds* = 86400'i64       ## a run is "not exported" for the alert when it is this late after its term
  purposeHistory* = "history"

type
  Terms* = object
    ## the terms of the shard (settings of the core); an organisation's are in `org_retention`
    archiveAfterDays*: int64             ## at least 1
    runRetentionDays*: int64             ## 0: the rows of runs are kept for ever

  ExportOutcome* = enum
    eoDone, eoNoStore, eoBroken, eoStale, eoFailed

  PassReport* = object
    exported*, broken*, stale*, failed*, rowsDeleted*, runsDeleted*, archivesDeleted*, bundlesDeleted*: int

  ArchiveState* = ref object
    ## what a pass remembers: the runs whose journal did not check (not tried again in this process: they would stand first in every pass)
    broken*: HashSet[string]

  ArchiveView* = object
    found*: bool                         ## the run has an archive
    ok*: bool                            ## the object was read and agrees with the database
    problem*: string
    runRow*: JsonNode
    bundle*: JsonNode
    journal*, jobs*, steps*, attempts*: seq[JsonNode]
    archivedAt*: int64                   ## seconds

var
  exportedTotal, exportFailedTotal, brokenTotal, deletedRunsTotal, deletedArchivesTotal: Atomic[int]

func newArchiveState*(): ArchiveState = ArchiveState(broken: initHashSet[string]())

# ------------------------------------------------------------------ the terms

proc intFromEnv(name: string; default: int64): int64 =
  try: parseBiggestInt(getEnv(name, $default)) except ValueError: default

proc shardTerms*(): Terms =
  ## `CINIM_ARCHIVE_AFTER_DAYS` (7, at least 1) and `CINIM_RUN_RETENTION_DAYS` (90; 0 keeps the rows of runs for ever). The export is never later than the deletion.
  result.archiveAfterDays = max(intFromEnv("CINIM_ARCHIVE_AFTER_DAYS", defaultArchiveAfterDays), 1'i64)
  result.runRetentionDays = max(intFromEnv("CINIM_RUN_RETENTION_DAYS", defaultRunRetentionDays), 0'i64)
  if result.runRetentionDays > 0: result.archiveAfterDays = min(result.archiveAfterDays, result.runRetentionDays)

func finalList(): string =
  for i, s in [rsOk, rsFailed, rsAborted, rsSkipped, rsTimedOut, rsInfrastructureError]:
    result.add (if i == 0: "'" else: ",'") & protoName(s) & "'"

func effArchiveSql(shard: Terms): string =
  ## SQL: the days after which a run of the organisation `o` is exported; the organisation's own value counts when it is shorter than the shard's
  "(CASE WHEN COALESCE(o.archive_after_days, 0) > 0 AND o.archive_after_days < " & $shard.archiveAfterDays & " THEN o.archive_after_days ELSE " & $shard.archiveAfterDays & " END)"

func effRetentionSql(shard: Terms): string =
  ## SQL: the days after which a run of the organisation `o` is deleted; 0 is for ever
  "(CASE WHEN COALESCE(o.run_retention_days, 0) > 0 AND (" & $shard.runRetentionDays & " = 0 OR o.run_retention_days < " & $shard.runRetentionDays & ") THEN o.run_retention_days ELSE " &
    $shard.runRetentionDays & " END)"

type OrgTerms* = object
  own*: tuple[archiveAfterDays, runRetentionDays: int64]       ## what the organisation set; 0 is the shard's value
  effective*: tuple[archiveAfterDays, runRetentionDays: int64]

func effectiveTerms*(shard: Terms; ownArchive, ownRetention: int64): tuple[archiveAfterDays, runRetentionDays: int64] =
  var a = shard.archiveAfterDays
  var r = shard.runRetentionDays
  if ownRetention > 0 and (shard.runRetentionDays == 0 or ownRetention < shard.runRetentionDays): r = ownRetention
  if ownArchive > 0 and ownArchive < shard.archiveAfterDays: a = ownArchive
  (a, r)

proc orgTerms*(c: var RqClient; tenant: string; shard: Terms): OrgTerms =
  let v = c.query(%*[["SELECT archive_after_days, run_retention_days FROM org_retention WHERE tenant_id = ?", tenant]])["results"][0]{"values"}
  var a, r = 0'i64
  if v != nil and v.len > 0:
    a = v[0][0].getBiggestInt
    r = v[0][1].getBiggestInt
  OrgTerms(own: (a, r), effective: effectiveTerms(shard, a, r))

proc validateTerms*(shard: Terms; archiveAfterDays, runRetentionDays: int64): string =
  ## "" when the values may be set by an organisation, else why not. 0 is the shard's value. A value above the shard's is refused, and the export is never later than the deletion.
  if archiveAfterDays < 0 or runRetentionDays < 0: return "a term is a number of days, 0 or more (0 is the value of the shard)"
  if archiveAfterDays > shard.archiveAfterDays: return "archive_after_days is at most " & $shard.archiveAfterDays & ", the value of the shard"
  if shard.runRetentionDays > 0 and runRetentionDays > shard.runRetentionDays: return "run_retention_days is at most " & $shard.runRetentionDays & ", the value of the shard"
  let eff = effectiveTerms(shard, archiveAfterDays, runRetentionDays)
  if eff.runRetentionDays > 0 and eff.archiveAfterDays > eff.runRetentionDays:
    return "archive_after_days (" & $eff.archiveAfterDays & ") cannot be more than run_retention_days (" & $eff.runRetentionDays & ")"
  ""

proc setOrgTerms*(c: var RqClient; tenant: string; archiveAfterDays, runRetentionDays: int64; by: string; now: int64) =
  discard c.execute(%*[["INSERT INTO org_retention (tenant_id, archive_after_days, run_retention_days, updated_by, updated_at) VALUES (?, ?, ?, ?, ?) " &
    "ON CONFLICT(tenant_id) DO UPDATE SET archive_after_days = excluded.archive_after_days, run_retention_days = excluded.run_retention_days, updated_by = excluded.updated_by, updated_at = excluded.updated_at",
    tenant, archiveAfterDays, runRetentionDays, by, now * 1000]])

# ------------------------------------------------------------------ the object

func archiveKey*(tenant, runId: string; version: int64): string =
  ## one key for one version of a run: a run that is retried and ends again is another version, so an older object is never written over
  "history/" & tenant & "/" & runId & "/v" & $version & ".jsonl.gz"

proc sha256Hex*(data: string): string = toHex(sha256(data)).toLowerAscii

proc tableRows(c: var RqClient; table, runId, order: string): seq[JsonNode] =
  let r = c.query(%*[["SELECT * FROM " & table & " WHERE run_id = ? ORDER BY " & order, runId]])["results"][0]
  let cols = r{"columns"}
  let vals = r{"values"}
  if vals != nil and cols != nil:
    for v in vals:
      var o = newJObject()
      for i, col in cols.elems: o[col.getStr] = v[i]
      result.add o

proc oneRow(c: var RqClient; sql: string; arg: string): JsonNode =
  let r = c.query(%*[[sql, arg]])["results"][0]
  let cols = r{"columns"}
  let vals = r{"values"}
  if vals == nil or vals.len == 0 or cols == nil: return nil
  var o = newJObject()
  for i, col in cols.elems: o[col.getStr] = vals[0][i]
  o

func rowOf(j: JsonNode): Row =
  Row(seq: j{"seq"}.getInt, key: j{"call_key"}.getStr, kind: j{"kind"}.getStr, payload: j{"payload"}.getStr, result: j{"result"}.getStr, hash: j{"hash"}.getStr)

type Built = object
  ok: bool
  why: string
  broken: bool                  ## the journal does not check
  version: int64
  tenant, tip, key: string
  data, sha: string             ## the object (compressed) and its SHA-256
  stepsTotal, stepsFailed: int

proc build(c: var RqClient; runId: string; now: int64): Built =
  let run = oneRow(c, "SELECT * FROM runs WHERE id = ?", runId)
  if run == nil: return Built(why: "no such run")
  let state = run["state"].getStr
  if state notin [protoName(rsOk), protoName(rsFailed), protoName(rsAborted), protoName(rsSkipped), protoName(rsTimedOut), protoName(rsInfrastructureError)] or run["finished_at"].getBiggestInt == 0:
    return Built(why: "the run has not ended")
  if run["archived_at"].getBiggestInt > 0: return Built(why: "the run is archived already")
  let journal = tableRows(c, "run_journal", runId, "seq")
  let jobs = tableRows(c, "jobs", runId, "key, attempt")
  let steps = tableRows(c, "steps", runId, "ordinal")
  let attempts = tableRows(c, "step_attempts", runId, "ordinal, attempt")
  var tip = run["journal_tip"].getStr
  if tip.len == 0:
    let lv = c.query(%*[["SELECT journal_tip FROM run_live WHERE run_id = ?", runId]])["results"][0]{"values"}
    if lv != nil and lv.len > 0: tip = lv[0][0].getStr
  var rows: seq[Row]
  for j in journal:
    if j["seq"].getInt >= 0: rows.add rowOf(j)
  let verdict = checkChain(rows, tip)
  let version = run["version"].getBiggestInt
  let tenant = run["tenant_id"].getStr
  if verdict.verdict != cvOk:
    return Built(why: "the journal does not check: " & verdict.why, broken: true, version: version)
  var failed = 0
  for s in steps:
    if s["state"].getStr in [protoName(ssFailed), protoName(ssLost), protoName(ssTimedOut)]: inc failed
  var bundle = newJNull()
  if run["bundle_digest"].getStr.len > 0:
    let b = oneRow(c, "SELECT * FROM bundles WHERE digest = ?", run["bundle_digest"].getStr)
    if b != nil: bundle = b
  var lines: seq[string]
  lines.add $(%*{"format": archiveFormat, "run_id": runId, "tenant_id": tenant, "version": version, "exported_at": now * 1000, "journal_tip": tip, "run": run, "bundle": bundle,
                  "counts": {"run_journal": journal.len, "jobs": jobs.len, "steps": steps.len, "step_attempts": attempts.len}})
  for (table, rowSet) in [("run_journal", journal), ("jobs", jobs), ("steps", steps), ("step_attempts", attempts)]:
    for r in rowSet: lines.add $(%*{"table": table, "row": r})
  lines.add $(%*{"end": true, "lines": lines.len})
  let raw = lines.join("\n") & "\n"
  let packed = gzipCompress(raw.toOpenArrayByte(0, raw.high))
  var data = newString(packed.len)
  if packed.len > 0: copyMem(addr data[0], unsafeAddr packed[0], packed.len)
  Built(ok: true, version: version, tenant: tenant, tip: tip, key: archiveKey(tenant, runId, version), data: data, sha: sha256Hex(data), stepsTotal: steps.len, stepsFailed: failed)

# ------------------------------------------------------------------ the store

proc dropObject(ss: StoreSet; store, key: string): bool =
  ## true when the object is gone (or was never there, or its store is not known any more); false when the store did not answer and the row must wait
  let rb = ss.resolve(store)
  if rb.be == nil: return false
  let r = rb.be.deleteObject(key)
  r.ok or (not r.retry and ("no such object" in r.error.toLowerAscii or r.error == "no such store"))

proc putWhole*(be: ObjectBackend; key, data: string): Outcome =
  if data.len <= partSize: return be.putObject(key, data)
  let mp = be.createMultipart(key)
  if not mp.res.ok: return mp.res
  var parts: seq[(int, string)]
  var i = 0
  var n = 1
  while i < data.len:
    let e = min(i + partSize, data.len)
    let up = be.uploadPart(key, mp.uploadId, n, data[i ..< e])
    if not up.res.ok:
      discard be.abortMultipart(key, mp.uploadId)
      return up.res
    parts.add (n, up.etag)
    inc n
    i = e
  be.completeMultipart(key, mp.uploadId, parts)

proc readWhole*(be: ObjectBackend; key: string; limit: int64): tuple[res: Outcome, data: string] =
  let sz = be.objectSize(key)
  if not sz.res.ok: return (sz.res, "")
  if sz.size > limit: return (fail("the object is larger than " & $limit & " bytes"), "")
  var buf = newStringOfCap(int(sz.size))
  let got = be.readStream(key, 0, sz.size, proc (chunk: string): bool = (buf.add chunk; true))
  if not got.ok: return (got, "")
  if int64(buf.len) != sz.size: return (fail("a short read: " & $buf.len & " of " & $sz.size & " bytes", retry = true), "")
  (done(), buf)

# ------------------------------------------------------------------ the export

proc deleteRows*(c: var RqClient; runId: string): int =
  ## the rows of a run whose pointer to the archive is published, in batches; the number of rows deleted. A statement is conditional on the pointer, so a run that is not archived loses nothing
  const guard = " AND EXISTS (SELECT 1 FROM runs WHERE id = ? AND archived_at > 0)"
  for table in ["run_journal", "step_attempts", "steps", "jobs", "step_drains"]:
    while true:
      let r = c.execute(%*[["DELETE FROM " & table & " WHERE rowid IN (SELECT rowid FROM " & table & " WHERE run_id = ? LIMIT " & $deleteBatch & ")" & guard, runId, runId]])
      let n = r["results"][0]{"rows_affected"}.getInt
      result += n
      if n < deleteBatch: break
  # the row of the live state and the approvals stay while the run does; the live row of an ended run is of no use
  result += c.execute(%*[["DELETE FROM run_live WHERE run_id = ?" & guard, runId, runId]])["results"][0]{"rows_affected"}.getInt

proc exportRun*(c: var RqClient; ss: StoreSet; runId: string; now: int64; stores: var Table[string, string]): ExportOutcome =
  ## one run: written, checked, published. `stores` remembers the store of each organisation for the pass.
  let b = build(c, runId, now)
  if not b.ok:
    if b.broken: return eoBroken
    return eoStale
  if b.tenant notin stores: stores[b.tenant] = c.storeFor(b.tenant, purposeHistory)
  let store = stores[b.tenant]
  let rb = ss.resolve(store)
  if rb.be == nil: return eoNoStore
  let put = putWhole(rb.be, b.key, b.data)
  if not put.ok: return eoFailed
  let size = rb.be.objectSize(b.key)
  if not size.res.ok or size.size != int64(b.data.len): return eoFailed
  let back = readWhole(rb.be, b.key, maxArchiveBytes)
  if not back.res.ok or sha256Hex(back.data) != b.sha: return eoFailed
  let pub = c.execute(%*[["UPDATE runs SET archived_at = ?, archive_store = ?, archive_key = ?, archive_sha256 = ?, steps_total = ?, steps_failed = ?, journal_tip = ? " &
    "WHERE id = ? AND archived_at = 0 AND version = ? AND finished_at > 0 AND state IN (" & finalList() & ")",
    now * 1000, store, b.key, b.sha, b.stepsTotal, b.stepsFailed, b.tip, runId, b.version]])
  if pub["results"][0]{"rows_affected"}.getInt == 0:
    # the run changed while it was written (a retry): the object belongs to a version that is not the run's now
    discard dropObject(ss, store, b.key)
    return eoStale
  eoDone

proc exportPass*(c: var RqClient; ss: StoreSet; st: ArchiveState; now: int64; shard: Terms; limit = exportBatch): PassReport =
  ## The runs that are past their term (the shard's or a shorter one of the organisation) and not archived, oldest first, then the deletion of the rows of every archived run that still has some.
  ## A store that does not answer ends the pass at the first run: the rows stay and the next pass tries again.
  let due = c.query(%*[["SELECT r.id FROM runs r LEFT JOIN org_retention o ON o.tenant_id = r.tenant_id " &
    "WHERE r.archived_at = 0 AND r.finished_at > 0 AND r.state IN (" & finalList() & ") AND r.finished_at < (? - " & effArchiveSql(shard) & " * 86400) * 1000 " &
    "ORDER BY r.finished_at LIMIT ?", now, limit + st.broken.len]])["results"][0]{"values"}
  var stores = initTable[string, string]()
  let started = epochTime()
  if due != nil:
    var done = 0
    for v in due:
      let id = v[0].getStr
      if id in st.broken: continue
      if done >= limit or epochTime() - started > passBudgetSeconds: break
      inc done
      case c.exportRun(ss, id, now, stores)
      of eoDone:
        inc result.exported
        discard exportedTotal.fetchAdd(1)
      of eoBroken:
        st.broken.incl id
        inc result.broken
        discard brokenTotal.fetchAdd(1)
      of eoStale: inc result.stale
      of eoNoStore, eoFailed:
        inc result.failed
        discard exportFailedTotal.fetchAdd(1)
        break
  # the rows of archived runs: those archived just now, and those a break left behind
  let left = c.query(%*[["SELECT r.id FROM runs r WHERE r.archived_at >= ? AND (EXISTS (SELECT 1 FROM steps s WHERE s.run_id = r.id) OR EXISTS (SELECT 1 FROM run_journal j WHERE j.run_id = r.id) " &
    "OR EXISTS (SELECT 1 FROM step_attempts a WHERE a.run_id = r.id) OR EXISTS (SELECT 1 FROM jobs b WHERE b.run_id = r.id) OR EXISTS (SELECT 1 FROM run_live l WHERE l.run_id = r.id) " &
    "OR EXISTS (SELECT 1 FROM step_drains d WHERE d.run_id = r.id)) LIMIT ?", (now - finishWindowDays * 86400) * 1000, limit]])["results"][0]{"values"}
  if left != nil:
    for v in left: result.rowsDeleted += c.deleteRows(v[0].getStr)

# ------------------------------------------------------------------ the term of the rows of a run

proc dropHeldLogs(c: var RqClient; ss: StoreSet; runId: string): bool =
  let v = c.query(%*[["SELECT s3_key, store FROM held_logs WHERE run_id = ?", runId]])["results"][0]{"values"}
  if v != nil:
    for row in v:
      if not dropObject(ss, row[1].getStr, row[0].getStr): return false
  true

proc deleteRun(c: var RqClient; ss: StoreSet; runId: string; archivedAt: int64; store, key: string): bool =
  ## the archive object of a run and then every row of it, in one write; false when the object could not be deleted (the store did not answer): the run stays for the next pass
  if archivedAt > 0 and key.len > 0:
    if not dropObject(ss, store, key): return false
    discard deletedArchivesTotal.fetchAdd(1)
  if not dropHeldLogs(c, ss, runId): return false
  discard c.execute(%*[["DELETE FROM run_journal WHERE run_id = ?", runId], ["DELETE FROM step_attempts WHERE run_id = ?", runId], ["DELETE FROM steps WHERE run_id = ?", runId],
    ["DELETE FROM jobs WHERE run_id = ?", runId], ["DELETE FROM step_drains WHERE run_id = ?", runId], ["DELETE FROM run_live WHERE run_id = ?", runId],
    ["DELETE FROM run_approvals WHERE run_id = ?", runId], ["DELETE FROM held_logs WHERE run_id = ?", runId], ["DELETE FROM lock_waiters WHERE run_id = ?", runId],
    ["DELETE FROM runs WHERE id = ?", runId]], transaction = true)
  discard deletedRunsTotal.fetchAdd(1)
  true

proc retentionPass*(c: var RqClient; ss: StoreSet; now: int64; shard: Terms; limit = retentionBatch): PassReport =
  ## The runs past `run_retention_days`: the archive object goes first, then every row of the run in one write. A run under a legal hold (its own, its group's or its organisation's)
  ## is never taken. An object that could not be deleted leaves the run for the next pass.
  let held = heldRunSql("r.id", "r.tenant_id", "r.group_id")
  let due = c.query(%*[["SELECT r.id, r.archived_at, r.archive_store, r.archive_key FROM runs r LEFT JOIN org_retention o ON o.tenant_id = r.tenant_id " &
    "WHERE r.finished_at > 0 AND r.state IN (" & finalList() & ") AND NOT " & held & " AND " & effRetentionSql(shard) & " > 0 AND r.finished_at < (? - " & effRetentionSql(shard) & " * 86400) * 1000 " &
    "ORDER BY r.finished_at LIMIT ?", now, limit]])["results"][0]{"values"}
  if due == nil: return
  let started = epochTime()
  for v in due:
    if epochTime() - started > passBudgetSeconds: break
    if c.deleteRun(ss, v[0].getStr, v[1].getBiggestInt, v[2].getStr, v[3].getStr):
      inc result.runsDeleted
      if v[1].getBiggestInt > 0: inc result.archivesDeleted
    else: inc result.failed

proc purgeTenantRuns*(c: var RqClient; ss: StoreSet; tenant: string): tuple[deleted, failed: int] =
  ## The runs of an organisation that is deleted for good, with their archives (docs/database.md, 5.5). `failed` runs are left: the caller does not delete the organisation yet, and the call is made again.
  var deleted = 0
  var failedIds = initHashSet[string]()
  while true:
    let due = c.query(%*[["SELECT id, archived_at, archive_store, archive_key FROM runs WHERE tenant_id = ? ORDER BY id LIMIT ?", tenant, retentionBatch + failedIds.len]])["results"][0]{"values"}
    if due == nil: break
    var fresh = 0
    for v in due:
      let id = v[0].getStr
      if id in failedIds: continue
      inc fresh
      if c.deleteRun(ss, id, v[1].getBiggestInt, v[2].getStr, v[3].getStr): inc deleted
      else: failedIds.incl id
    if fresh == 0: break
  (deleted, failedIds.len)

proc collectBundles*(c: var RqClient; now: int64): int =
  ## a bundle that no run refers to (the runs that used it were deleted); a bundle that is a day old is never taken, so a bundle written a moment before its run is safe
  c.execute(%*[["DELETE FROM bundles WHERE created_at < ? AND digest NOT IN (SELECT bundle_digest FROM runs WHERE bundle_digest <> '')", (now - 86400) * 1000]])["results"][0]{"rows_affected"}.getInt

proc historyPass*(c: var RqClient; ss: StoreSet; st: ArchiveState; now: int64; shard: Terms; storesUp: bool): PassReport =
  ## the whole of one pass of the watchdog: export (only when a store is set up), then the terms
  if storesUp: result = c.exportPass(ss, st, now, shard)
  let t = c.retentionPass(ss, now, shard)
  result.rowsDeleted += t.rowsDeleted
  result.runsDeleted += t.runsDeleted
  result.archivesDeleted += t.archivesDeleted
  result.failed += t.failed
  result.bundlesDeleted = c.collectBundles(now)

# ------------------------------------------------------------------ what the terms would do (the API says it before a shorter term is set)

type Impact* = object
  toExport*, toDelete*, archives*: int       ## runs that would be exported at once, runs that would be deleted, and archives among them

proc impact*(c: var RqClient; tenant: string; now: int64; shard: Terms; archiveAfterDays, runRetentionDays: int64): Impact =
  ## the effect of the terms an organisation would set, on the runs it has now (a run under a legal hold is not counted: it is not deleted)
  let eff = effectiveTerms(shard, archiveAfterDays, runRetentionDays)
  let held = heldRunSql("r.id", "r.tenant_id", "r.group_id")
  let q = c.query(%*[
    ["SELECT count(*) FROM runs r WHERE r.tenant_id = ? AND r.archived_at = 0 AND r.finished_at > 0 AND r.state IN (" & finalList() & ") AND r.finished_at < ? * 1000", tenant, (now - eff.archiveAfterDays * 86400)],
    ["SELECT count(*), COALESCE(sum(r.archived_at > 0), 0) FROM runs r WHERE r.tenant_id = ? AND r.finished_at > 0 AND r.state IN (" & finalList() & ") AND NOT " & held & " AND ? > 0 AND r.finished_at < (? - ? * 86400) * 1000",
     tenant, eff.runRetentionDays, now, eff.runRetentionDays]])
  result.toExport = q["results"][0]["values"][0][0].getInt
  let d = q["results"][1]["values"][0]
  result.toDelete = d[0].getInt
  result.archives = d[1].getInt

type TermPlan* = object
  problem*: string                  ## "" when the terms may be set (a value above the shard's, a negative one, an export later than the deletion)
  needsConfirm*: bool               ## the terms would delete runs that the terms in force keep: the caller has to say it knows (it cannot be undone)
  before*, after*: Impact           ## what the terms in force and the new ones would do to the runs the organisation has now

proc planTerms*(c: var RqClient; tenant: string; now: int64; shard: Terms; archiveAfterDays, runRetentionDays: int64): TermPlan =
  ## the check that stands before `setOrgTerms`, for the API: whether the terms are allowed, and whether they delete more than the ones in force do
  result.problem = validateTerms(shard, archiveAfterDays, runRetentionDays)
  if result.problem.len > 0: return
  let cur = c.orgTerms(tenant, shard).own
  result.before = c.impact(tenant, now, shard, cur.archiveAfterDays, cur.runRetentionDays)
  result.after = c.impact(tenant, now, shard, archiveAfterDays, runRetentionDays)
  result.needsConfirm = result.after.toDelete > result.before.toDelete

proc overdueRuns*(c: var RqClient; now: int64; shard: Terms): int =
  ## runs that should have been exported more than a day ago and were not (the alert: the store does not answer, or a journal does not check)
  c.query(%*[["SELECT count(*) FROM runs r LEFT JOIN org_retention o ON o.tenant_id = r.tenant_id WHERE r.archived_at = 0 AND r.finished_at > 0 AND r.state IN (" & finalList() & ") " &
    "AND r.finished_at < (? - " & effArchiveSql(shard) & " * 86400 - ?) * 1000", now, overdueGraceSeconds]], level = rlWeak)["results"][0]{"values"}[0][0].getInt

proc archiveMetrics*(overdue: int): string =
  ## Prometheus text (docs/metrics.md)
  result = "# HELP cinim_archive_overdue_runs Finished runs that were not exported more than a day after their term (alert: the store of the history does not answer, or a journal does not check).\n" &
           "# TYPE cinim_archive_overdue_runs gauge\ncinim_archive_overdue_runs " & $overdue & "\n" &
           "# HELP cinim_archive_exported_total Runs written to the store since the core started.\n# TYPE cinim_archive_exported_total counter\ncinim_archive_exported_total " & $exportedTotal.load & "\n" &
           "# HELP cinim_archive_export_failed_total Exports that did not end (the store did not answer, or the object did not read back).\n# TYPE cinim_archive_export_failed_total counter\ncinim_archive_export_failed_total " & $exportFailedTotal.load & "\n" &
           "# HELP cinim_archive_chain_broken_total Runs not exported because the chain of their journal does not check.\n# TYPE cinim_archive_chain_broken_total counter\ncinim_archive_chain_broken_total " & $brokenTotal.load & "\n" &
           "# HELP cinim_runs_deleted_total Runs deleted at the end of their term since the core started.\n# TYPE cinim_runs_deleted_total counter\ncinim_runs_deleted_total " & $deletedRunsTotal.load & "\n" &
           "# HELP cinim_archives_deleted_total Archive objects deleted at the end of their term since the core started.\n# TYPE cinim_archives_deleted_total counter\ncinim_archives_deleted_total " & $deletedArchivesTotal.load & "\n"

# ------------------------------------------------------------------ reading

proc readArchive*(c: var RqClient; ss: StoreSet; runId: string): ArchiveView =
  ## The archive of a run, checked: the SHA-256 of the object against the database, the version, the counts and the end of the object, and the chain of the journal against the tip of the run.
  ## `found` false: the run has no archive (its rows are in the database). `ok` false with `problem`: the object is damaged or cannot be read, and what it holds must not be shown as the truth.
  let run = oneRow(c, "SELECT * FROM runs WHERE id = ?", runId)
  if run == nil or run["archived_at"].getBiggestInt == 0: return
  result.found = true
  result.archivedAt = run["archived_at"].getBiggestInt div 1000
  let rb = ss.resolve(run["archive_store"].getStr)
  if rb.be == nil:
    result.problem = "the store of the history is not available (" & rb.error & ")"
    return
  let got = readWhole(rb.be, run["archive_key"].getStr, maxArchiveBytes)
  if not got.res.ok:
    result.problem = "the archive could not be read: " & got.res.error
    return
  if sha256Hex(got.data) != run["archive_sha256"].getStr:
    result.problem = "the SHA-256 of the archive is not the one the database holds: the object is damaged"
    return
  var text: string
  try:
    let raw = gzipDecompress(got.data.toOpenArrayByte(0, got.data.high), 2 * maxArchiveBytes)
    text = newString(raw.len)
    if raw.len > 0: copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  except CatchableError as e:
    result.problem = "the archive does not unpack: " & e.msg
    return
  var header: JsonNode
  var ended = false
  var n = 0
  for line in text.splitLines:
    if line.len == 0: continue
    var j: JsonNode
    try: j = parseJson(line)
    except JsonParsingError:
      result.problem = "the archive has a line that is not JSON"
      return
    if header == nil: header = j; continue
    if j{"end"}.getBool:
      ended = true
      if j{"lines"}.getInt != n + 1:
        result.problem = "the archive has " & $(n + 1) & " lines before its end and says " & $j{"lines"}.getInt
        return
      continue
    inc n
    case j{"table"}.getStr
    of "run_journal": result.journal.add j["row"]
    of "jobs": result.jobs.add j["row"]
    of "steps": result.steps.add j["row"]
    of "step_attempts": result.attempts.add j["row"]
    else:
      result.problem = "the archive has a row of an unknown table"
      return
  if header == nil or not ended:
    result.problem = "the archive is cut short"
    return
  if header{"format"}.getInt != archiveFormat or header{"run_id"}.getStr != runId or header{"version"}.getBiggestInt != run["version"].getBiggestInt:
    result.problem = "the archive is of another run or of another version of it"
    return
  for (table, have) in [("run_journal", result.journal.len), ("jobs", result.jobs.len), ("steps", result.steps.len), ("step_attempts", result.attempts.len)]:
    if header{"counts", table}.getInt != have:
      result.problem = "the archive holds " & $have & " rows of " & table & " and says " & $header{"counts", table}.getInt
      return
  var rows: seq[Row]
  for j in result.journal:
    if j{"seq"}.getInt >= 0: rows.add rowOf(j)
  let tip = run["journal_tip"].getStr
  let verdict = checkChain(rows, tip)
  if verdict.verdict != cvOk:
    result.problem = "the chain of the journal does not agree with the tip of the run: " & verdict.why
    return
  result.runRow = header["run"]
  result.bundle = header{"bundle"}
  result.ok = true

proc logIndexOf*(view: ArchiveView; ordinal: int): string =
  ## the `log_index` of the newest attempt of a step in an archive that was read ("" when there is none)
  var best = -1
  var name = ""
  for a in view.attempts:
    if a["ordinal"].getInt == ordinal and a["log_index"].getStr.len > 0 and a["attempt"].getInt > best:
      best = a["attempt"].getInt
      name = a["log_index"].getStr
  name
