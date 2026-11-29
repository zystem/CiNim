## Reads the results of test files as XML in the JUnit format (E-004), for tools/test/run.sh and for whoever wants to know what failed. Usage:
##   testresults count FILE        one line: `passed failed skipped complete` (complete is 1 or 0); a missing file is `0 0 0 0`
##   testresults note FILE         the properties of the file, `name=value` separated by two spaces (the classes of ThreadSanitizer's reports, tools/test/tsanreport.nim)
##   testresults failures FILE...  every failure: the file, the suite, the test, the message and its text; a file that is missing or not complete is said
## A file is complete when every suite it opened was closed and so was the list of suites: a process that crashed or left early does not get that far.
## It reads the events of the XML (std/parsexml) and not a tree, so that a file cut off in the middle still gives the tests that had ended.
import std/[parsexml, streams, strutils, os]

type
  Failure* = tuple[suite, test, message, text: string]
  Results* = object
    passed*, failed*, skipped*: int
    complete*: bool
    failures*: seq[Failure]
    properties*: seq[tuple[name, value: string]]

proc readResults*(path: string): Results =
  let stream = newFileStream(path, fmRead)
  if stream.isNil: return
  var res: Results            # not `result`: the procedure inside cannot capture it
  var x: XmlParser
  open(x, stream, path, {reportWhitespace})
  defer: close(x)
  var
    element = ""                       # the element whose attributes are being read
    attrs: seq[tuple[name, value: string]]
    suite = ""
    suitesOpen = 0
    closed = false                     # `</testsuites>` was read
    test = ""
    inCase = false
    inFailure = false
    state = 0                          # of the test case: 0 passed, 1 failed, 2 skipped
    current: Failure

  proc attr(name: string): string =
    for a in attrs:
      if a.name == name: return a.value

  proc started(name: string) =
    case name
    of "testsuite":
      suite = attr("name")
      inc suitesOpen
    of "testcase":
      test = attr("name")
      inCase = true
      state = 0
    of "failure", "error":
      if inCase:
        state = 1
        inFailure = true
        current = (suite, test, attr("message"), "")
    of "skipped":
      if inCase and state == 0: state = 2
    of "property":
      res.properties.add (attr("name"), attr("value"))
    else: discard

  while true:
    x.next()
    case x.kind
    of xmlElementStart:
      element = x.elementName
      attrs.setLen(0)
      started(element)
    of xmlElementOpen:
      element = x.elementName
      attrs.setLen(0)
    of xmlAttribute: attrs.add (x.attrKey, x.attrValue)
    of xmlElementClose: started(element)
    of xmlElementEnd:
      case x.elementName
      of "testsuites": closed = true
      of "testsuite": dec suitesOpen
      of "testcase":
        if inCase:
          case state
          of 1: inc res.failed
          of 2: inc res.skipped
          else: inc res.passed
          inCase = false
      of "failure", "error":
        if inFailure:
          res.failures.add current
          inFailure = false
      else: discard
    of xmlCharData, xmlWhitespace:
      if inFailure: current.text.add x.charData
    of xmlCData:
      if inFailure: current.text.add x.charData
    of xmlEof: break
    else: discard
  res.complete = closed and suitesOpen == 0 and not inCase
  res

when isMainModule:
  let args = commandLineParams()
  if args.len < 2: quit("usage: testresults count|note|failures FILE...", 2)
  case args[0]
  of "count":
    let r = readResults(args[1])
    echo r.passed, " ", r.failed, " ", r.skipped, " ", ord(r.complete)
  of "note":
    var parts: seq[string]
    for p in readResults(args[1]).properties: parts.add p.name & "=" & p.value
    echo parts.join("  ")
  of "failures":
    for path in args[1 .. ^1]:
      let r = readResults(path)
      let name = path.extractFilename.changeFileExt("")
      if not r.complete: echo "=== ", name, ": the results are not complete (", r.passed, " passed and ", r.failed, " failed had ended)"
      for f in r.failures:
        echo "=== ", name, ": ", f.suite, " / ", f.test
        echo f.message
        if f.text.strip.len > 0: echo f.text.strip
  else: quit("testresults: unknown command " & args[0], 2)
