## docs/database.md, 12.2 "Integration tests" (step M9): local development and CI have one entry point for the suites that need rqlite. `nimble testint` used to list two files while `tools/test/run.sh`
## found them all (and so `trqleader`, the leader-change test, and the tests of a lost answer, were never in the first). Now `nimble testint` is `tools/test/run.sh -i`, the Kubernetes scenario is its own
## (the suite `tm1skeleton`, which needed a cluster of its own and was left out of it, is gone: 2026-12-21, docs/database.md 12.4 M9), and this file keeps it true: it asks the script what it selects (`--list`, nothing is built or started) and reads the tasks of cinim.nimble.
import std/[unittest, os, osproc, strutils, sequtils, sets]

let root = currentSourcePath.parentDir.parentDir.parentDir

proc selected(args: openArray[string]): seq[string] =
  ## the files tools/test/run.sh would run for these arguments
  let output = execProcess(root / "tools/test/run.sh", workingDir = root, args = @args & @["--list"], options = {poStdErrToStdOut})
  result = output.splitLines.filterIt(it.len > 0)
  doAssert result.len > 0 and result.allIt(it.startsWith("tests/")), "run.sh --list said: " & output

proc taskBody(name: string): seq[string] =
  ## the lines of a task of cinim.nimble, up to the next task
  var inTask = false
  for line in lines(root / "cinim.nimble"):
    if line.startsWith("task "):
      inTask = line.startsWith("task " & name & ",")
    elif inTask:
      result.add line

suite "docs/database.md 12.2 one entry point for the rqlite suites":
  test "the integration files that the script selects are every integration test: none is left out":
    let got = selected(["-i"]).toHashSet
    var want: HashSet[string]
    for f in walkFiles(root / "tests/integration/t*.nim"): want.incl "tests/integration" / f.extractFilename
    check got == want and want.len > 0
  test "the leader-change test and the tests of a lost answer are among them":
    let got = selected(["-i"])
    for name in ["trqleader", "tcreaterunrelay", "tapprovalsrelay", "tschedulerelay", "tjoblocksrelay", "trqliteerror", "trqliteretry", "tmfa", "tjournalcas", "trunend", "tcoreepoch"]:
      check "tests/integration/" & name & ".nim" in got
  test "`nimble testint` is the one call of the script, with no file of its own":
    let body = taskBody("testint").mapIt(it.strip).filterIt(it.len > 0 and not it.startsWith("#"))
    check body == @["exec \"tools/test/run.sh -i\""]
  test "no task of cinim.nimble starts a file of its own: there is no second entry for the integration tests":
    for name in ["test", "testcontract", "testint", "testsan"]:
      check not taskBody(name).anyIt("tests/integration/" in it)
    check taskBody("testk8s").len == 0                        # the suite that needed a cluster of its own is gone
  test "a file that is named on the command line is selected as it is, and so are the unit tests with -u":
    check selected(["tests/integration/trqleader.nim"]) == @["tests/integration/trqleader.nim"]
    let units = selected(["-u"])
    check "tests/unit/ttestentry.nim" in units and units.allIt(not it.startsWith("tests/integration/"))
