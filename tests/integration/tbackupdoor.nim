## docs/database.md, section 9: the backup of rqlite through the S3 door of the storage service (blobgate, `BLOBGATE_BIN`), the way the chart sets it up: a node with `-auto-backup` uploads the database to a
## store of the service (the bucket is the name of a store, the keys are the tenant's: `blobgate s3-key`), and nodes that start with no data restore it with `-auto-restore`. The nodes are rqlite 10.9.1
## (the image of tools/test/run.sh, or rqlited processes where there is no Docker), the store is a directory. Needs BLOBGATE_BIN and docker or rqlited; elsewhere it is skipped and says so.
import std/[unittest, json, os, osproc, strutils, httpclient, times, posix, streams, sequtils]
import common/rqlite
import core/[schema, audit, restoredrill]
import ../support/[rqcluster, freeport, storagebin]

const
  tenant = "001"
  tenantSecret = "the-secret-of-shard-001-backup-door"
  adminTok = "an-admin-token-for-the-backup-door"

let why = available()
let bin = blobgateBin()

proc waitFor(what: string; seconds: int; ok: proc (): bool) =
  for _ in 0 ..< seconds * 5:
    if ok(): return
    sleep 200
  doAssert false, "timed out: " & what

proc get(port: int; path: string): tuple[code: int, body: string] =
  var http = newHttpClient(timeout = 3000)
  defer: http.close()
  try:
    let r = http.get("http://127.0.0.1:" & $port & path)
    (r.code.int, r.body)
  except CatchableError: (0, "")

proc post(port: int; path, body: string): string =
  var http = newHttpClient(timeout = 20000, headers = newHttpHeaders({"Content-Type": "application/json"}))
  defer: http.close()
  http.request("http://127.0.0.1:" & $port & path, httpMethod = HttpPost, body = body).body

type Rq = object
  name: string
  http: int
  docker: bool
  pid: Pid

proc startRq(name: string; http: int; dir: string; extra: seq[string]; env: seq[(string, string)]): Rq =
  ## one node of rqlite, advertising its own address; `dir` holds its data and the configuration files (`/cfg` in a container)
  let docker = getEnv("CINIM_RQLITE_BIN").len == 0 and findExe("docker").len > 0
  createDir(dir / "data")
  let cfg = if docker: "/cfg/" else: dir & "/"
  var args = @["-node-id", name, "-http-addr", "127.0.0.1:" & $http, "-http-adv-addr", "127.0.0.1:" & $http, "-raft-addr", "127.0.0.1:" & $(http + 1), "-raft-adv-addr", "127.0.0.1:" & $(http + 1)]
  for a in extra: args.add a.replace("{cfg}", cfg)
  if docker:
    var cmd = @["run", "-d", "--name", name, "--network", "host", "--user", $getuid() & ":" & $getgid(), "-v", dir & ":/cfg", "-v", dir / "data" & ":/rqlite/file/data"]
    for (k, v) in env: cmd.add ["-e", k & "=" & v]
    let p = startProcess("docker", args = cmd & @["--entrypoint", "/bin/rqlited", pinnedImage()] & args & @["/rqlite/file/data"], options = {poUsePath, poStdErrToStdOut})
    let output = p.outputStream.readAll()
    doAssert p.waitForExit() == 0, "docker run " & name & ": " & output
    p.close()
    Rq(name: name, http: http, docker: true)
  else:
    # the keys are in the environment of this process, which the child inherits (spawnLogged writes its output to a file: a pipe that nobody reads would stop it)
    for (k, v) in env: putEnv(k, v)
    let bin = getEnv("CINIM_RQLITE_BIN", findExe("rqlited"))
    Rq(name: name, http: http, pid: spawnLogged(bin, args & @[dir / "data"], dir / "rqlited.log"))

proc stop(n: var Rq) =
  if n.docker:
    discard execProcess("docker", args = ["rm", "-f", "-v", n.name], options = {poUsePath, poStdErrToStdOut})
  elif n.pid > 0:
    discard posix.kill(n.pid, SIGKILL)
    var status: cint
    discard waitpid(n.pid, status, 0)
    n.pid = 0

proc ready(n: Rq): bool = get(n.http, "/readyz").code == 200

proc uploadsOk(n: Rq): int =
  let r = get(n.http, "/debug/vars")
  if r.code != 200: return 0
  parseJson(r.body){"uploader", "num_uploads_ok"}.getInt

proc rows(n: Rq): JsonNode =
  ## the count and the notes the node has, or null while its copy has no such table yet (a follower applies what the leader restored a moment later)
  let r = parseJson(post(n.http, "/db/query?level=none", $ %*[["SELECT count(*), group_concat(note) FROM runs"]]))["results"][0]
  if r.hasKey("values"): r["values"][0] else: newJNull()

suite "NFR-007 the backup of rqlite goes through the S3 door of the storage service, and is restored":
  if why.len > 0 or bin.len == 0:
    echo "  skipped: ", (if why.len > 0: why else: "BLOBGATE_BIN is not set"), " (the test image has rqlited and blobgate: the pipeline's Pod runs it)"
  else:
    let base = 25400 + (getCurrentProcessId() mod 50) * 26
    doAssert base + 25 < 27000      # below the other tests' ports, and the kernel's own range (32768)
    let apiPort = base + 4
    let s3Port = base + 5
    requireFreePorts("tbackupdoor", [base + 18, base + 19, base + 20, base + 21, apiPort, s3Port, base + 6, base + 7, base + 8, base + 9, base + 10, base + 11, base + 12, base + 13, base + 14, base + 15, base + 16, base + 17])
    let work = getTempDir() / ("tbackupdoor-" & $getCurrentProcessId())
    removeDir(work)
    createDir(work / "store" / "n1")
    var gateDb = startCluster(1, base, "bd" & $getCurrentProcessId())
    putEnv("BLOBGATE_RQLITE_URL", gateDb.url)
    putEnv("BLOBGATE_PORT", $apiPort)
    putEnv("BLOBGATE_S3_PORT", $s3Port)
    putEnv("BLOBGATE_SHIM_PORT", "0")                # the default 18091 is another blobgate's on a machine that has one running (the port of the test is the one it was given)
    putEnv("BLOBGATE_TENANTS", tenant & "=" & tenantSecret)
    putEnv("BLOBGATE_ADMIN_TOKEN", adminTok)
    putEnv("BLOBGATE_SEAL_KEY", "a-seal-key-for-the-backup-door-test")
    var gate = spawnLogged(bin, @[], work / "blobgate.log")
    waitFor("the storage service", 30, proc (): bool = get(apiPort, "/healthz").code != 0 or get(apiPort, "/").code != 0)
    sleep 1500
    var admin = newHttpClient(timeout = 20000, headers = newHttpHeaders({"Authorization": "Bearer " & adminTok, "Content-Type": "application/json"}))
    let made = admin.request("http://127.0.0.1:" & $apiPort & "/v1/admin/stores/rqlite-state", httpMethod = HttpPut, body = $ %*{"kind": "mirror", "nodes": [{"remote": ":local:" & work / "store" / "n1"}]})
    doAssert made.code.int == 200, "the store was refused: " & made.body
    # the keys of the door, as the operator makes them (docs/deployment.md, "The backup of rqlite")
    let keyOut = execProcess(bin, args = ["s3-key", tenant, tenantSecret], options = {poUsePath, poStdErrToStdOut})
    let secretKey = keyOut.split("secret key:")[1].strip
    # the files the chart makes (templates of the subchart: config.backup): $NAMES that rqlite reads from the environment, the endpoint with its scheme
    let sub = %*{"access_key_id": "$RQLITE_BACKUP_ACCESS_KEY_ID", "secret_access_key": "$RQLITE_BACKUP_SECRET_ACCESS_KEY", "region": "us-east-1", "bucket": "rqlite-state",
                 "path": "rqlite/db.sqlite.gz", "endpoint": "http://127.0.0.1:" & $s3Port, "force_path_style": true}
    let keys = @[("RQLITE_BACKUP_ACCESS_KEY_ID", tenant), ("RQLITE_BACKUP_SECRET_ACCESS_KEY", secretKey)]
    let srcDir = work / "src"
    createDir(srcDir)
    writeFile(srcDir / "backup.json", $ %*{"version": 1, "type": "s3", "interval": "3s", "sub": sub})
    var src = startRq("tbd-src-" & $getCurrentProcessId(), base + 6, srcDir, @["-auto-backup={cfg}backup.json"], keys)

    test "NFR-007 a node with -auto-backup uploads its database through the door, and the upload is a file in the store of the service":
      waitFor("the source node", 60, proc (): bool = src.ready)
      discard post(src.http, "/db/execute", $ %*["CREATE TABLE runs (id INTEGER PRIMARY KEY, note TEXT)", "INSERT INTO runs (note) VALUES ('one'), ('two'), ('three')"])
      waitFor("an upload", 60, proc (): bool = src.uploadsOk >= 1)
      var files = 0
      for f in walkDirRec(work / "store"): inc files
      check files >= 1
      stop(src)
    test "NFR-007 three nodes that start with no data and -auto-restore come up with the rows, and write: only the one that leads restores":
      let dirs = [work / "c0", work / "c1", work / "c2"]
      let join = [base + 9, base + 11, base + 13].mapIt("127.0.0.1:" & $it).join(",")
      var nodes: seq[Rq]
      for i in 0 ..< 3:
        createDir(dirs[i])
        writeFile(dirs[i] / "restore.json", $ %*{"version": 1, "type": "s3", "timeout": "60s", "continue_on_failure": false, "sub": sub})
        nodes.add startRq("tbd-c" & $i & "-" & $getCurrentProcessId(), base + 8 + 2 * i, dirs[i], @["-auto-restore={cfg}restore.json", "-bootstrap-expect=3", "-join=" & join], keys)
      defer:
        for n in nodes.mitems: stop(n)
      for n in nodes: waitFor("a restored node", 120, proc (): bool = n.ready)
      for n in nodes: waitFor("the rows on a node", 30, proc (): bool = n.rows.kind == JArray)
      for n in nodes: check n.rows == %*[3, "one,two,three"]
      discard post(nodes[0].http, "/db/execute", $ %*["INSERT INTO runs (note) VALUES ('four')"])
      for n in nodes: waitFor("the write on a node", 30, proc (): bool = n.rows.kind == JArray and n.rows[0].getInt == 4)
    test "NFR-007 a first start with no backup goes on with continue_on_failure, and stops without it":
      let dir = work / "fresh"
      createDir(dir)
      var nosub = sub
      nosub["path"] = %"rqlite/nothing-here.gz"
      writeFile(dir / "restore.json", $ %*{"version": 1, "type": "s3", "timeout": "20s", "continue_on_failure": true, "sub": nosub})
      var n = startRq("tbd-fresh-" & $getCurrentProcessId(), base + 14, dir, @["-auto-restore={cfg}restore.json"], keys)
      defer: stop(n)
      waitFor("a node with no backup", 60, proc (): bool = n.ready)
      check get(n.http, "/readyz").code == 200
      # without it (a drill, for one: it must fail when there is no backup) the node does not come up
      let dir2 = work / "fresh-strict"
      createDir(dir2)
      writeFile(dir2 / "restore.json", $ %*{"version": 1, "type": "s3", "timeout": "5s", "continue_on_failure": false, "sub": nosub})
      var strict = startRq("tbd-strict-" & $getCurrentProcessId(), base + 16, dir2, @["-auto-restore={cfg}restore.json"], keys)
      defer: stop(strict)
      sleep 12000
      check not strict.ready
    test "NFR-007 the restore drill, both steps, against a live node that backs up through the door and a node that restores: it passes, and says so in the marker row":
      # the live database is the core's schema with a sealed master secret and some audit events; the drill's marker is made in it, waits for two uploads, and the restored node is checked
      let liveDir = work / "drill-live"
      createDir(liveDir)
      var subLive = sub
      subLive["path"] = %"rqlite/drill.gz"
      writeFile(liveDir / "backup.json", $ %*{"version": 1, "type": "s3", "interval": "3s", "sub": subLive})
      var live = startRq("tbd-live-" & $getCurrentProcessId(), base + 18, liveDir, @["-auto-backup={cfg}backup.json"], keys)
      defer: stop(live)
      waitFor("the live node", 60, proc (): bool = live.ready)
      let liveUrl = "http://127.0.0.1:" & $live.http
      var c = newRq(liveUrl)
      migrate(c)
      discard c.execute(%*[["INSERT INTO vault_meta (key, value) VALUES ('check', 'sealed text')"]])
      for i in 1 .. 3: c.record(1_700_000_000 + i, "user:ann", "test.event", "r" & $i, "ok")
      let markerFile = work / "marker"
      check runDrill(@["begin", "--live", liveUrl, "--out", markerFile, "--timeout", "90"]) == 0
      # the node that restores: no data, the newest backup of the same place, and a failure when there is none
      let restoredDir = work / "drill-restored"
      createDir(restoredDir)
      writeFile(restoredDir / "restore.json", $ %*{"version": 1, "type": "s3", "timeout": "60s", "continue_on_failure": false, "sub": subLive})
      var restored = startRq("tbd-restored-" & $getCurrentProcessId(), base + 20, restoredDir, @["-auto-restore={cfg}restore.json"], keys)
      defer: stop(restored)
      check runDrill(@["verify", "--live", liveUrl, "--restored", "http://127.0.0.1:" & $restored.http, "--marker", markerFile, "--wait", "90"]) == 0
      let id = readFile(markerFile).splitLines[0]
      let row = c.query(%*[["SELECT ok, backup_lag_ms > 0, json_array_length(json_extract(detail, '$.checks')) FROM restore_drills WHERE id = ?", id]])["results"][0]["values"][0]
      check row[0].getInt == 1 and row[1].getInt == 1 and row[2].getInt == 6
      check "cinim_rqlite_restore_drill_last_ok 1\n" in drillMetrics(c)
    stop(src)
    discard posix.kill(gate, SIGKILL)
    var gateStatus: cint
    discard waitpid(gate, gateStatus, 0)
    close(gateDb)
    removeDir(work)
