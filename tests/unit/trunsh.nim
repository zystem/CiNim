## E-004: tools/test/run.sh removes the databases it started in Docker once a run is done, and leaves them when an integration test failed, for a look. The script runs here in a tree of its own
## (a copy of it and of what it builds, with one integration test), with stand-ins for `docker` and `curl` in PATH: what is looked at is what it asked Docker to do. The databases of a worker are a
## cluster of two nodes behind an address (7.2; tools/test/rqproxy.nim, which runs for real here, on ports of a base of its own: the outer run of the tests holds 24600 and above).
import std/[unittest, os, osproc, strutils, sequtils, strtabs, posix]
import ../support/freeport

let root = getTempDir() / ("trunsh-" & $getCurrentProcessId())
let portBase = 26000 + (getCurrentProcessId() mod 50) * 10      ## two workers: the addresses base+0, +1, the nodes +200.. +501
doAssert portBase + 501 < 32768
for offset in [0, 1, 200, 201, 300, 301, 400, 401, 500, 501]: requireFreePort(portBase + offset, "trunsh: a port of the inner run")
const containers = @["cinim-rqlite-0-0", "cinim-rqlite-0-1", "cinim-rqlite-1-0", "cinim-rqlite-1-1"]

proc tree(body: string): string =
  ## a tree with the script and one integration test that does `body`
  result = root / "tree"
  removeDir root
  for dir in ["tools/test", "tests/support", "tests/integration", "bin", "cache"]:
    createDir(if dir in ["bin", "cache"]: root / dir else: result / dir)
  for file in ["tools/test/run.sh", "tools/test/testresults.nim", "tools/test/rqproxy.nim", "tests/support/xmlresults.nim"]:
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
  env["CINIM_TEST_PORT_BASE"] = $portBase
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
    check r.docker.countIt(it.startsWith("run ")) == 4
    check removedAtEnd(r.docker) == containers

  test "E-004 a failed integration test leaves them, and the run says how to remove them":
    let r = run(tree("check false"))
    check r.code == 1
    check removedAtEnd(r.docker).len == 0
    check "docker rm -f " & containers.join(" ") in r.output

  test "E-004 CINIM_TEST_KEEP_DB=1 leaves them after a run that passed":
    let r = run(tree("check true"), {"CINIM_TEST_KEEP_DB": "1"})
    check r.code == 0
    check removedAtEnd(r.docker).len == 0
    check "docker rm -f " & containers.join(" ") in r.output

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
      check removedAtEnd(calls()) == containers
      # the test that was running goes on: `timeout` of run.sh gives it a process group of its own, which the signal does not reach. It is ended here, so that nothing stays behind this test
      if fileExists(marker): discard posix.kill(Pid(parseInt(readFile(marker).strip)), SIGKILL)

suite "7.2 the rqlite of a worker is a cluster, never one node":
  test "7.2 every worker has two nodes of the pinned image that join each other, on the host's network":
    let r = run(tree("check true"))
    check r.code == 0
    let runs = r.docker.filterIt(it.startsWith("run "))
    check runs.len == 4
    for w in 0 .. 1:
      let raft = @[portBase + 300 + w, portBase + 500 + w]
      for k in 0 .. 1:
        let line = runs.filterIt(" cinim-rqlite-" & $w & "-" & $k & " " in it)
        check line.len == 1
        if line.len == 1:
          let words = line[0].splitWhitespace()
          check "--network" in words and words[words.find("--network") + 1] == "host"
          check words.anyIt(it.startsWith("rqlite/rqlite:") and "@sha256:" in it)       # a version and its digest, not latest
          check words[words.find("-bootstrap-expect") + 1] == "2"
          check words[words.find("-join") + 1] == raft.mapIt("127.0.0.1:" & $it).join(",")
          check words[words.find("-http-addr") + 1] == "127.0.0.1:" & $(portBase + 200 + 200 * k + w)

  test "7.2 one node is refused: a single rqlite has no forwarding, no election and no change of leader":
    let r = run(tree("check true"), {"CINIM_TEST_RQLITE_NODES": "1"})
    check r.code == 2
    check "never one" in r.output
    check r.docker.countIt(it.startsWith("run ")) == 0

removeDir root
