## E-004: the results of a test file as XML in the JUnit format (tests/support/xmlresults.nim, put into every test by tools/test/run.sh) and the program that reads them (tools/test/testresults.nim).
## What decides something reads that file with a parser, never the console text; a file that is missing or not closed is a failure, whatever the exit code says.
import std/[unittest, os, osproc, strutils, strtabs]
import ../../tools/test/testresults

const complete = """<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
	<testsuite name="a &lt;b&gt;">
		<testcase name="passes" time="0.1">
		</testcase>
		<testcase name="fails" time="0.1">
			<failure message="t.nim(4): Check failed: &quot;x&quot; == &quot;y&quot;">first&#10;second</failure>
		</testcase>
		<testcase name="raises" time="0.1">
			<error message="Unhandled exception: boom [ValueError]">t.nim(5) t&#10;</error>
		</testcase>
		<testcase name="not here" time="0.1">
<skipped />
		</testcase>
	</testsuite>
	<testsuite name="second">
		<testcase name="passes too" time="0.1">
		</testcase>
	</testsuite>
</testsuites>
"""

let dir = getTempDir() / ("ttestresults-" & $getCurrentProcessId())
createDir dir

proc read(text: string): Results =
  let p = dir / "r.xml"
  writeFile(p, text)
  readResults(p)

suite "E-004 the results of a test file are read from its XML":
  test "E-004 passed, failed (a failed check and an exception) and skipped are counted; a closed file is complete":
    let r = read(complete)
    check (r.passed, r.failed, r.skipped, r.complete) == (2, 2, 1, true)

  test "E-004 a failure keeps its suite, test, message and text, with the entities read":
    let r = read(complete)
    check r.failures.len == 2
    check r.failures[0].suite == "a <b>" and r.failures[0].test == "fails"
    check r.failures[0].message == "t.nim(4): Check failed: \"x\" == \"y\""
    check r.failures[0].text == "first\nsecond"
    check r.failures[1].test == "raises" and "boom" in r.failures[1].message

  test "E-004 a file cut off in the middle is not complete, and counts what had ended":
    let r = read(complete[0 ..< complete.find("name=\"raises\"")])
    check (r.passed, r.failed, r.complete) == (1, 1, false)

  test "E-004 a file closed with a suite still open (a test left the process early) is not complete":
    let r = read(complete[0 ..< complete.find("<testcase name=\"not here\"")] & "</testsuites>\n")
    check (r.passed, r.failed, r.complete) == (1, 2, false)

  test "E-004 an empty or a missing file is not complete; a file with no tests is":
    check read("").complete == false
    check readResults(dir / "none.xml").complete == false
    check read("<?xml version=\"1.0\"?>\n<testsuites>\n</testsuites>\n").complete
    check read("<?xml version=\"1.0\"?>\n<testsuites />\n").complete

suite "E-004 the module that tools/test/run.sh puts into every test":
  let root = currentSourcePath().parentDir.parentDir.parentDir
  writeFile(dir / "probe.nim", """
import std/[unittest, os]
suite "probe":
  test "passes": check true
  test "fails": check 1 == 2
  test "may leave":
    case getEnv("PROBE_LEAVE")
    of "quit": quit(0)
    of "crash": (var p: ptr int = nil; p[] = 1)
    else: check getEnv("CINIM_TEST_XML") == ""          # a child that the test starts must not write over the file
  test "left out": skip()
""")
  let built = execCmdEx("nim c --hints:off --warnings:off --nimcache:" & quoteShell(dir / "cache") & " --import:" & quoteShell(root / "tests" / "support" / "xmlresults.nim") &
                        " -o:" & quoteShell(dir / "probe") & " " & quoteShell(dir / "probe.nim"))

  proc run(leave: string): tuple[output: string, code: int, r: Results] =
    let xml = dir / ("probe-" & leave & ".xml")
    let env = newStringTable({"CINIM_TEST_XML": xml, "PROBE_LEAVE": leave, "NIMTEST_COLOR": "never", "PATH": getEnv("PATH")})
    let (o, c) = execCmdEx(quoteShell(dir / "probe"), env = env)
    (o, c, readResults(xml))

  test "E-004 a test file writes its results, and the console still says what it said":
    checkpoint built.output
    check built.exitCode == 0
    let (o, code, r) = run("no")
    check code == 1
    check (r.passed, r.failed, r.skipped, r.complete) == (2, 1, 1, true)
    check "[OK] passes" in o and "[FAILED] fails" in o

  test "E-004 a test that leaves the process with 0 gives results that are not complete":
    let (_, code, r) = run("quit")
    check code == 0
    check r.complete == false

  test "E-004 a test file that crashes keeps the results of the tests that had ended":
    let (_, code, r) = run("crash")
    check code != 0
    check (r.passed, r.failed, r.complete) == (1, 1, false)

removeDir dir
