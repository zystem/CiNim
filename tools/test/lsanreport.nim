## What LeakSanitizer found in a test log (tools/test/run.sh, CINIM_TEST_ASAN=1, NFR-013). Usage: lsanreport [--xml=FILE] LOG...
## With --xml the result is also written as XML in the JUnit format (tools/test/testresults.nim reads it): a suite for each log, the leaks and the bytes of each class as its properties, and a
## failed test case for every leak that fails the run, with its whole report as its text. A program or a test reads that file; what is printed is for a person.
##
## Every leak fails the run but three kinds that are memory of a library kept for one of its threads, which this repository cannot give back (the first two seen 2026-11-29, in tests that stop a server; the third 2026-12-21, step M9):
##   guildenstern-http-context  what `handleHttpThreadInitialization` of the HTTP library allocates for a worker thread and never frees: the allocation is made by that procedure itself (a
##                              `threadInitializerCallback` of ours that it calls is not covered: its allocations are made by our code)
##   library-thread-roots       the buffer that ORC keeps for a thread (its candidates for cycles) in a worker thread of the HTTP library or of nimgrpc: a thread of ours gives it back with
##                              `defer: GC_fullCollect()` (tests/unit/tleakshapes.nim), a library's thread cannot be made to
##   std-times-zone             the time zone that `times.utc()` (or `local()`) of the standard library makes the first time a thread asks for it and keeps in a thread variable that nothing frees: 64 bytes for
##                              each thread that formats a time (the allocation is `newTimezone` called by `utc` or `local`; a `newTimezone` that code of ours calls itself is a leak)
## All are said, with their bytes, on the line of the file. A thread's own memory of this kind is made once for the thread, so none of them grows in a running process.
## The sum of the leaks that were read must be the sum of the sanitizer's own summary lines: a report in a form this program does not know fails, it is not passed over. So does a LeakSanitizer
## that could not run ("has encountered a fatal error": no ptrace).
import std/[strutils, tables, algorithm, os, sequtils, xmltree]

type
  Frame* = tuple[fn, path: string]
  Leak* = object
    direct*: bool
    bytes*, objects*: int
    frames*: seq[Frame]
    text*: string
  Summary* = object
    counts*, bytes*: Table[string, int]     ## by class: the number of reports and their bytes
    failing*: seq[tuple[title, text: string]]

const
  httpContext* = "guildenstern-http-context"
  threadRoots* = "library-thread-roots"
  timeZone* = "std-times-zone"
  ofOurs* = "leak"
  unread* = "unread"                                      ## the reports and the summary of the sanitizer do not agree, or it could not run
  noise* = [httpContext, threadRoots, timeZone]
  ## frames that are on the way to an allocation and not its cause
  runtimeMarks = ["libsanitizer", "sanitizer_common", "asan_", "lib/system/", "lib/system.nim", "lib/pure/", "lib/std/"]

proc parseFrame(line: string): Frame =
  ## `    #8 0x55.. in client::recv(...) /path/nimgrpc/client.nim:435`, or with a module in brackets where there is no source
  var rest = line.strip
  let at = rest.find(" in ")
  if at < 0: return ("", rest)
  rest = rest[at + 4 .. ^1]
  if rest.endsWith(")") and " (BuildId: " in rest: rest = rest[0 ..< rest.rfind(" (BuildId: ")]
  let last = rest.rfind(' ')
  if last < 0: return (rest, "")
  (rest[0 ..< last], rest[last + 1 .. ^1])

proc parseLeaks*(log: string): seq[Leak] =
  var cur: Leak
  var inside = false
  proc done(all: var seq[Leak]; leak: Leak) = all.add leak
  for line in log.splitLines:
    if (line.startsWith("Direct leak of ") or line.startsWith("Indirect leak of ")) and line.endsWith("allocated from:"):
      if inside: result.done(cur)
      let words = line.splitWhitespace          # Direct leak of N byte(s) in M object(s) allocated from:
      cur = Leak(direct: words[0] == "Direct", bytes: parseInt(words[3]), objects: parseInt(words[6]), text: line & "\n")
      inside = true
    elif inside and line.strip.startsWith("#"):
      cur.frames.add parseFrame(line)
      cur.text.add line & "\n"
    elif inside:
      result.done(cur)
      inside = false
  if inside: result.done(cur)

proc isRuntime(f: Frame): bool = runtimeMarks.anyIt(it in f.path)

proc origin*(l: Leak): Frame =
  for f in l.frames:
    if not isRuntime(f): return f
  ("?", "?")

proc isCandidateBuffer(l: Leak): bool =
  ## the allocation is the growth of the list of candidates for cycles: `init`, `add` or `resize` of cellseqs, called by `registerCycle`
  for i, f in l.frames:
    if "lib/system/orc.nim" in f.path and f.fn.startsWith("system::registerCycle"):
      return i > 0 and "lib/system/cellseqs_v2.nim" in l.frames[i - 1].path

proc inLibraryWorker(l: Leak): bool =
  l.frames.anyIt((it.fn.startsWith("dispatcher::workerthreadLoop(") and "/guildenstern/dispatcher.nim" in it.path) or
                 (it.fn.startsWith("blocking::workerLoop(") and "/nimgrpc/h2/blocking.nim" in it.path))

proc isZoneCache(l: Leak): bool =
  ## the allocation is the time zone of a thread: `newTimezone` of `times`, called by `utc` or `local` of `times` (and not by code of ours)
  for i in 0 ..< l.frames.high:
    let f = l.frames[i]
    if f.fn.startsWith("times::newTimezone(") and "lib/pure/times.nim" in f.path:
      let by = l.frames[i + 1]
      return (by.fn.startsWith("times::utc") or by.fn.startsWith("times::local")) and "lib/pure/times.nim" in by.path

proc classOf*(l: Leak): string =
  let o = origin(l)
  if o.fn.startsWith("httpserver::handleHttpThreadInitialization(") and "/guildenstern/httpserver.nim" in o.path: return httpContext
  if isCandidateBuffer(l) and inLibraryWorker(l): return threadRoots
  if l.direct and isZoneCache(l): return timeZone
  ofOurs

proc title(l: Leak): string =
  ## where it was made: the first frame of the cause, and what it kept
  let o = origin(l)
  (if l.direct: "direct " else: "indirect ") & $l.bytes & " B in " & $l.objects & ": " & o.fn.split('(')[0] & " @ " & o.path.splitPath.tail

proc reported(log: string): tuple[bytes, objects: int] =
  ## the sums of the sanitizer's summary lines (one for every process that reported)
  for line in log.splitLines:
    if line.startsWith("SUMMARY: AddressSanitizer: ") and " byte(s) leaked in " in line:
      let words = line.splitWhitespace          # SUMMARY: AddressSanitizer: N byte(s) leaked in M allocation(s).
      result.bytes += parseInt(words[2])
      result.objects += parseInt(words[6])

proc summarize*(log: string): Summary =
  var bytes, objects = 0
  for l in parseLeaks(log):
    let class = classOf(l)
    result.counts.mgetOrPut(class, 0).inc
    result.bytes.mgetOrPut(class, 0).inc l.bytes
    bytes += l.bytes
    objects += l.objects
    if class notin noise: result.failing.add (title(l), l.text)
  let said = reported(log)
  proc cannot(s: var Summary; why: string) =
    s.counts.mgetOrPut(unread, 0).inc
    s.bytes.mgetOrPut(unread, 0).inc 0
    s.failing.add (why, why)
  if "LeakSanitizer has encountered a fatal error" in log:
    result.cannot "LeakSanitizer could not run (it needs ptrace): nothing was looked for"
  if said != (bytes, objects):
    result.cannot "the leaks read (" & $bytes & " B in " & $objects & ") are not what the sanitizer's summary says (" & $said.bytes & " B in " & $said.objects & ")"
  if "ERROR: LeakSanitizer" in log and said.objects == 0:
    result.cannot "a report of LeakSanitizer with no summary line"

proc junit*(logs: openArray[tuple[name: string, summary: Summary]]): string =
  var root = newElement("testsuites")
  for log in logs:
    var suite = newElement("testsuite")
    suite.attrs = {"name": log.name, "tests": $log.summary.failing.len, "failures": $log.summary.failing.len}.toXmlAttributes
    var props = newElement("properties")
    for class in toSeq(log.summary.counts.keys).sorted:
      for (name, value) in [(class, log.summary.counts[class]), (class & "-bytes", log.summary.bytes[class])]:
        var prop = newElement("property")
        prop.attrs = {"name": name, "value": $value}.toXmlAttributes
        props.add prop
    if props.len > 0: suite.add props
    for leak in log.summary.failing:
      var failure = newElement("failure")
      failure.attrs = {"message": leak.title}.toXmlAttributes
      failure.add newText(leak.text)
      var testcase = newElement("testcase")
      testcase.attrs = {"name": leak.title}.toXmlAttributes
      testcase.add failure
      suite.add testcase
    root.add suite
  xmlHeader & $root & "\n"

when isMainModule:
  var xml = ""
  var logs: seq[tuple[name: string, summary: Summary]]
  for arg in commandLineParams():
    if arg.startsWith("--xml="): xml = arg["--xml=".len .. ^1]
    else: logs.add (arg.extractFilename, summarize(readFile(arg)))
  var bad = false
  for log in logs:
    var parts: seq[string]
    for class in toSeq(log.summary.counts.keys).sorted: parts.add class & "=" & $log.summary.counts[class] & " (" & $log.summary.bytes[class] & " B)"
    echo log.name.alignLeft(44), (if parts.len > 0: parts.join("  ") else: "no leaks")
    for leak in log.summary.failing:
      bad = true
      echo "  ", leak.title
  if xml.len > 0: writeFile(xml, junit(logs))
  quit(if bad: 1 else: 0)
