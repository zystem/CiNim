## NFR-013, E-004: the classifier of LeakSanitizer reports (tools/test/lsanreport.nim, used by tools/test/run.sh with CINIM_TEST_ASAN=1) and the check whether the sanitizer can run
## (tools/test/check-lsan.sh). A leak fails the file; the two kinds of memory that a library keeps for its threads do not, and are counted. The reports are as GCC 13's libasan printed them for
## this repository on 2026-11-29, cut and with another home directory.
import std/[unittest, strutils, tables, os, osproc]
import ../../tools/test/[lsanreport, testresults]

const
  nim = "/home/u/.choosenim/toolchains/nim-2.4.0/lib"
  gs = "/home/u/.nimble/pkgs2/guildenstern-9.0.2-1beb59/guildenstern"
  alloc = """
    #0 0x1 in malloc ../../../../src/libsanitizer/asan/asan_malloc_linux.cpp:69
    #1 0x1 in system::allocImpl(range09223372036854775807) $nim/system/mm/malloc.nim:7
    #2 0x1 in allocSharedImpl $nim/system/mm/malloc.nim:33
"""
  candidates = alloc & """
    #3 0x1 in system::init(var<CellSeq<ptr<system::RefHeader> > >, int) $nim/system/cellseqs_v2.nim:41
    #4 0x1 in system::registerCycle(ptr<system::RefHeader>, ptr<system::TNimTypeV2>) $nim/system/orc.nim:524
    #5 0x1 in system::rememberCycle(bool, ptr<system::RefHeader>, ptr<system::TNimTypeV2>) $nim/system/orc.nim:589
    #6 0x1 in nimDecRefIsLastCyclicDyn $nim/system/orc.nim:601
    #7 0x1 in streams::eqdestroy_(ref<streams::StringStreamObj>) $nim/pure/streams.nim:1210
"""

proc block1(kind: string; bytes, objects: int; frames: string): string =
  kind & " leak of " & $bytes & " byte(s) in " & $objects & " object(s) allocated from:\n" & frames.replace("$nim", nim).replace("$gs", gs) & "\n"

proc report(blocks: openArray[string]; bytes, objects: int): string =
  "=================================================================\n==7==ERROR: LeakSanitizer: detected memory leaks\n\n" & blocks.join("") &
    "SUMMARY: AddressSanitizer: " & $bytes & " byte(s) leaked in " & $objects & " allocation(s).\n"

let
  httpHeaders = block1("Direct", 1216, 8, alloc & """
    #3 0x1 in system::new(typeDesc<ref<httpserver::HttpContextcolonObjectType_> >) $nim/system.nim:847
    #4 0x1 in httpserver::handleHttpThreadInitialization(ptr<guildenserver::GuildenServerObj>) $gs/httpserver.nim:98
    #5 0x1 in dispatcher::workerthreadLoop(ptr<guildenserver::GuildenServerObj>) $gs/dispatcher.nim:120
""")
  httpBuffer = block1("Indirect", 800000, 8, alloc & """
    #3 0x1 in rawNewString $nim/system/strs_v2.nim:90
    #4 0x1 in httpserver::handleHttpThreadInitialization(ptr<guildenserver::GuildenServerObj>) $gs/httpserver.nim:101
    #5 0x1 in dispatcher::workerthreadLoop(ptr<guildenserver::GuildenServerObj>) $gs/dispatcher.nim:120
""")
  workerRoots = block1("Direct", 131072, 8, candidates & """
    #8 0x1 in dispatcher::workerthreadLoop(ptr<guildenserver::GuildenServerObj>) $gs/dispatcher.nim:152
""")
  ourRoots = block1("Direct", 16384, 1, candidates & """
    #8 0x1 in stream::readLoop(tuple<ptr<stream::ClientState> >) /home/u/github/CiNim/src/common/stream.nim:307
""")
  ourCallback = block1("Direct", 64, 1, alloc & """
    #3 0x1 in app::prepare(ptr<guildenserver::GuildenServerObj>) /home/u/github/CiNim/src/common/httpsrv.nim:40
    #4 0x1 in httpserver::handleHttpThreadInitialization(ptr<guildenserver::GuildenServerObj>) $gs/httpserver.nim:105
""")
  zoneCache = block1("Direct", 512, 8, alloc & """
    #3 0x1 in nimNewObjUninit $nim/system/arc.nim:144
    #4 0x1 in times::newTimezone(string, proc<times::ZonedTime, times::Time>, proc<times::ZonedTime, times::Time>) $nim/pure/times.nim:1100
    #5 0x1 in times::utc $nim/pure/times.nim:1394
    #6 0x1 in times::utc(times::Time) $nim/pure/times.nim:1410
    #7 0x1 in auditevent::eventJson(int64, int64, string, string, string, string, string, bool) /home/u/github/CiNim/src/core/auditevent.nim:27
    #8 0x1 in trqleaderwrites::load(int) /home/u/github/CiNim/tests/integration/trqleaderwrites.nim:142
""")
  ourZone = block1("Direct", 64, 1, alloc & """
    #3 0x1 in nimNewObjUninit $nim/system/arc.nim:144
    #4 0x1 in times::newTimezone(string, proc<times::ZonedTime, times::Time>, proc<times::ZonedTime, times::Time>) $nim/pure/times.nim:1100
    #5 0x1 in mytz::makeZone() /home/u/github/CiNim/src/core/mytz.nim:12
""")
  ours = block1("Direct", 17, 1, alloc & """
    #3 0x1 in totp::base32Decode(string) /home/u/github/CiNim/src/core/totp.nim:85
    #4 0x1 in NimMainModule /home/u/github/CiNim/tests/unit/ttotp.nim:64
""")
  libraryCycle = block1("Direct", 96, 1, alloc & """
    #3 0x1 in nimNewObj $nim/system/arc.nim:123
    #4 0x1 in app::handle(string) /home/u/github/CiNim/src/ui/app.nim:10
    #5 0x1 in dispatcher::workerthreadLoop(ptr<guildenserver::GuildenServerObj>) $gs/dispatcher.nim:152
""")

suite "NFR-013 the classifier of LeakSanitizer reports":
  test "NFR-013 a leak is read with its kind, its bytes, its objects and its frames":
    let leaks = parseLeaks(report([httpHeaders, ours], 1233, 9))
    check leaks.len == 2
    check leaks[0].direct and leaks[0].bytes == 1216 and leaks[0].objects == 8
    check origin(leaks[0]).fn.startsWith("httpserver::handleHttpThreadInitialization(")
    check origin(leaks[1]).path == "/home/u/github/CiNim/src/core/totp.nim:85"

  test "NFR-013 what a library keeps for its threads is counted by class and does not fail":
    let s = summarize(report([httpHeaders, httpBuffer, workerRoots], 932288, 24))
    check s.failing.len == 0
    check s.counts[httpContext] == 2 and s.bytes[httpContext] == 801216
    check s.counts[threadRoots] == 1 and s.bytes[threadRoots] == 131072
    check s.counts.len == 2

  test "NFR-013 the time zone that std/times keeps for a thread is counted and does not fail, and a zone that code of ours makes does":
    let s = summarize(report([zoneCache], 512, 8))
    check s.failing.len == 0 and s.counts == {timeZone: 1}.toTable and s.bytes[timeZone] == 512
    let t = summarize(report([ourZone], 64, 1))
    check t.failing.len == 1 and t.counts == {ofOurs: 1}.toTable

  test "NFR-013 a leak of ours fails, and what looks like the library's but is not fails too":
    # our own thread that did not give back its list; a callback of ours that the library's initialisation calls; an object of a handler of ours in a library's thread
    for (one, bytes) in [(ours, 17), (ourRoots, 16384), (ourCallback, 64), (libraryCycle, 96)]:
      let s = summarize(report([one], bytes, 1))
      check s.failing.len == 1
      check s.counts == {ofOurs: 1}.toTable

  test "NFR-013 a report that this program cannot read whole fails: the sums must be the sanitizer's":
    let s = summarize(report([httpHeaders], 1216 + 500, 9))
    check s.counts[unread] == 1 and s.failing.len == 1
    let t = summarize("==7==ERROR: LeakSanitizer: detected memory leaks\n\nLeak of a new form: 5 bytes\n")
    check t.counts == {unread: 1}.toTable

  test "NFR-013 a LeakSanitizer that could not run fails: nothing was looked for":
    let s = summarize("==7==LeakSanitizer has encountered a fatal error.\n==7==HINT: LeakSanitizer does not work under ptrace (strace, gdb, etc)\n")
    check s.counts == {unread: 1}.toTable and s.failing.len == 1

  test "NFR-013 two processes that reported into one log are summed":
    let s = summarize(report([httpHeaders], 1216, 8) & report([workerRoots], 131072, 8))
    check s.failing.len == 0 and s.counts.len == 2

  test "E-004 the program writes the XML of the results and exits 1 only when a leak fails the file":
    let dir = getTempDir() / ("tlsanreport-" & $getCurrentProcessId())
    createDir dir
    defer: removeDir dir
    check execCmd("nim c --hints:off --warnings:off --nimcache:" & quoteShell(dir / "nc") & " -o:" & quoteShell(dir / "lsanreport") & " tools/test/lsanreport.nim >/dev/null") == 0
    writeFile(dir / "noise.log", report([httpHeaders, workerRoots], 132288, 16))
    writeFile(dir / "bad.log", report([httpHeaders, ours], 1233, 9))
    let quiet = execCmdEx(quoteShell(dir / "lsanreport") & " --xml=" & quoteShell(dir / "noise.xml") & " " & quoteShell(dir / "noise.log"))
    check quiet.exitCode == 0
    let a = readResults(dir / "noise.xml")
    check a.complete and a.failed == 0 and a.failures.len == 0
    check (httpContext & "-bytes", "1216") in a.properties and (threadRoots, "1") in a.properties
    let loud = execCmdEx(quoteShell(dir / "lsanreport") & " --xml=" & quoteShell(dir / "bad.xml") & " " & quoteShell(dir / "bad.log"))
    check loud.exitCode == 1
    let b = readResults(dir / "bad.xml")
    check b.complete and b.failed == 1 and b.failures.len == 1
    check b.failures[0].message == "direct 17 B in 1: totp::base32Decode @ totp.nim:85"
    check b.failures[0].text.splitLines[0] == "Direct leak of 17 byte(s) in 1 object(s) allocated from:"

suite "NFR-013 whether the leaks can be looked for is asked, not assumed":
  test "NFR-013 check-lsan says no where the sanitizer cannot run, and where a leak is not reported":
    let script = "sh tools/test/check-lsan.sh "
    let none = execCmdEx(script & "sh -c " & quoteShell("echo '==1==LeakSanitizer has encountered a fatal error.'; exit 1"))
    check none.exitCode == 1
    check execCmdEx(script & "true").exitCode == 1                  # a probe that reports nothing proves nothing
    let yes = execCmdEx(script & "sh -c " & quoteShell("echo '==1==ERROR: LeakSanitizer: detected memory leaks'; exit 23"))
    check yes.exitCode == 0
