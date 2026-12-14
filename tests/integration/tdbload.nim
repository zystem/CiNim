## docs/load.md (docs/database.md, stage 7): the tool that loads the database of a shard with the core's own write paths (tools/bench/dbload.nim) still builds and still finishes a small load with
## no failed call: every run it makes ends, every call it times is answered, and the report has what the document says it has. A small run (two steps, a few seconds, one node of its own), not a
## measurement. Needs Docker or rqlited (the tool starts its own scratch cluster); builds the tool, which takes a minute.
import std/[unittest, json, os, osproc, strutils, streams]
import ../support/rqcluster

let why = available()
let root = currentSourcePath().parentDir.parentDir.parentDir

proc run(exe: string; args: seq[string]): tuple[output: string, code: int] =
  let p = startProcess(exe, args = args, workingDir = root, options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()

suite "NFR-006 the load tool of the database":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let dir = getTempDir() / ("tdbload-" & $getCurrentProcessId())
    createDir(dir)
    let bin = dir / "dbload"
    let built = run("nim", @["c", "-d:ssl", "-p:src", "--hints:off", "--warnings:off", "--nimcache:" & dir / "cache", "-o:" & bin, "tools/bench/dbload.nim"])
    doAssert built.code == 0, "tools/bench/dbload.nim does not compile: " & built.output
    test "NFR-006 a small load ends every run, and every call that was timed was answered":
      let report = dir / "load.json"
      let r = run(bin, @["--rate=2", "--duration=6", "--steps=2", "--workers=8", "--shims=4", "--nodes=1", "--json=" & report])
      check r.code == 0
      let j = parseJson(readFile(report))
      check j["runs_arrived"].getInt >= 8
      check j["runs_done"].getInt == j["runs_arrived"].getInt and j["runs_failed"].getInt == 0
      for name, op in j["ops"]: check (name, op["errors"].getInt) == (name, 0)
      for name in ["createRun", "grantLease", "call job_sh (new step)", "call job_sh (result)", "handleFinish", "handlePoll (claim and report)", "recordShimState", "openLogStream", "closeLogStream"]:
        check j["ops"].hasKey(name)
      check j["raft"]["entries_per_run"].getFloat > 10                  # a run of two steps takes some tens of entries of the Raft log
      check j["database"]["bytes_after"].getInt >= j["database"]["bytes_before"].getInt
    test "NFR-006 the writes alone: every row of the table has a rate and a latency":
      let report = dir / "micro.json"
      let r = run(bin, @["--micro", "--duration=3", "--nodes=1", "--json=" & report])
      check r.code == 0
      let rows = parseJson(readFile(report))["rows"]
      check rows.len == 9
      for row in rows: check row["statements_per_second"].getFloat > 0 and row["p95_ms"].getFloat > 0
    removeDir(dir)
