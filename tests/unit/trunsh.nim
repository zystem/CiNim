## E-004: tools/test/run.sh removes the databases it started in Docker once a run is done, and leaves them when an integration test failed, for a look. The script runs here in a tree of its own
## (a copy of it and of what it builds, with one integration test), with stand-ins for `docker` and `curl` in PATH: what is looked at is what it asked Docker to do.
import std/[unittest, os, osproc, strutils, sequtils, strtabs, posix]

let root = getTempDir() / ("trunsh-" & $getCurrentProcessId())

proc tree(body: string): string =
  ## a tree with the script and one integration test that does `body`
  result = root / "tree"
  removeDir root
  for dir in ["tools/test", "tests/support", "tests/integration", "bin", "cache"]:
    createDir(if dir in ["bin", "cache"]: root / dir else: result / dir)
  for file in ["tools/test/run.sh", "tools/test/testresults.nim", "tests/support/xmlresults.nim"]:
    copyFile(file, result / file)
  writeFile(result / "tests/integration/tone.nim", "import std/unittest\nsuite \"one\":\n  test \"E-004 one\":\n    " & body & "\n")
  for (name, script) in [("docker", "echo \"$@\" >> '" & root / "docker.log" & "'"), ("curl", "exit 0")]:
    writeFile(root / "bin" / name, "#!/bin/sh\n" & script & "\n")
    setFilePermissions(root / "bin" / name, {fpUserRead, fpUserWrite, fpUserExec})

proc inner(extra: openArray[(string, string)]): StringTableRef =
  ## the environment of a run of run.sh that is not this one's: what the outer run exports must not reach the inner one
  var env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if not k.startsWith("CINIM_") and k notin ["asan", "san", "sandir", "jobs", "slotdir", "leaks_unchecked"]: env[k] = v
  env["PATH"] = root / "bin" & ":" & getEnv("PATH")
  env["XDG_CACHE_HOME"] = root / "cache"
  for (k, v) in extra: env[k] = v
  env

proc calls(): seq[string] = readFile(root / "docker.log").splitLines.filterIt(it.len > 0)

proc run(dir: string; extra: openArray[(string, string)] = []): tuple[output: string, code: int, docker: seq[string]] =
  let env = inner(extra)
  writeFile(root / "docker.log", "")
  let (output, code) = execCmdEx("bash " & quoteShell(dir / "tools/test/run.sh") & " -j 2 tests/integration/tone.nim", env = env, workingDir = dir)
  (output, code, calls())

proc removedAtEnd(docker: seq[string]): seq[string] =
  ## what was asked to be removed after the last container was started
  var last = -1
  for i, call in docker:
    if call.startsWith("run "): last = i
  for call in docker[last + 1 .. ^1]:
    if call.startsWith("rm -f "): result.add call.splitWhitespace[2 .. ^1]

suite "E-004 the databases that a run of the tests started":
  test "E-004 a run in which every file passed removes them":
    let r = run(tree("check true"))
    check r.code == 0
    check r.docker.countIt(it.startsWith("run ")) == 2
    check removedAtEnd(r.docker) == @["cinim-rqlite-0", "cinim-rqlite-1"]

  test "E-004 a failed integration test leaves them, and the run says how to remove them":
    let r = run(tree("check false"))
    check r.code == 1
    check removedAtEnd(r.docker).len == 0
    check "docker rm -f cinim-rqlite-0 cinim-rqlite-1" in r.output

  test "E-004 CINIM_TEST_KEEP_DB=1 leaves them after a run that passed":
    let r = run(tree("check true"), {"CINIM_TEST_KEEP_DB": "1"})
    check r.code == 0
    check removedAtEnd(r.docker).len == 0
    check "docker rm -f cinim-rqlite-0 cinim-rqlite-1" in r.output

  test "E-004 a run that is interrupted (Ctrl-C) or told to end removes them":
    for signal in [SIGINT, SIGTERM]:
      let marker = root / "started"
      let dir = tree("writeFile(\"" & marker & "\", $getCurrentProcessId()); sleep 60000")
      writeFile(dir / "tests/integration/tone.nim", "import std/os\n" & readFile(dir / "tests/integration/tone.nim"))
      writeFile(root / "docker.log", "")
      # a session of its own: the signal goes to the script and to what it started, as a terminal's does
      let p = startProcess("setsid", args = ["bash", dir / "tools/test/run.sh", "-j", "2", "tests/integration/tone.nim"], env = inner([]), workingDir = dir,
                           options = {poUsePath, poParentStreams})
      var waited = 0
      while not fileExists(marker) and waited < 120_000 and p.running:
        sleep 100
        waited += 100
      check fileExists(marker)                            # without that the signal would not interrupt a test that runs
      check posix.kill(Pid(-p.processID), signal) == 0     # the negative number: the whole group
      discard p.waitForExit(30_000)
      check not p.running
      p.close()
      check removedAtEnd(calls()) == @["cinim-rqlite-0", "cinim-rqlite-1"]
      # the test that was running goes on: `timeout` of run.sh gives it a process group of its own, which the signal does not reach. It is ended here, so that nothing stays behind this test
      if fileExists(marker): discard posix.kill(Pid(parseInt(readFile(marker).strip)), SIGKILL)

removeDir root
