## NFR-013: the shapes of code that lose memory because of the compiler are not in the repository, and a thread gives back what ORC keeps for it (tests/support/leakshapes.nim).
## The shapes below marked "loses" and "keeps nothing" were each run under LeakSanitizer with Nim 2.4.0 on 2026-11-29 (100 calls each).
import std/[unittest, os, strutils]
import ../support/leakshapes

proc lines(source: string): seq[int] =
  for s in leakShapes(source): result.add s.line

suite "NFR-013 shapes of code that lose memory":
  test "NFR-013 `return value` after `result` was appended to is found, in and outside of a loop":
    check lines("""
proc f(): string =
  result.add "x"
  return "y"
""") == @[3]
    check lines("""
proc f(a: seq[int]): tuple[e: string, p: seq[int]] =
  for x in a:
    if x < 0: return ("no", @[])
    result.p.add x
""") == @[3]
    check lines("""
proc f(s: string): string =
  for c in s:
    if c == '!': return ""
    result &= c
""") == @[3]

  test "NFR-013 an assignment after appends that were only inside a loop or a branch is found":
    check lines("""
proc f(n: int): string =
  for i in 0 ..< n: result.add 'a'
  result = "x" & "y"
""") == @[3]
    check lines("""
proc f(n: int): int =
  var s: string
  if n > 0: s.add 'a'
  s = "x" & "y"
  s.len
""") == @[4]
    check lines("""
proc f(a: seq[int]): seq[int] =
  for x in a:
    result.add x
  result = @[]
""") == @[4]

  test "NFR-013 what keeps nothing is not found: a bare return, `return result`, a local that ends in `result`":
    check lines("""
proc f(n: int): string =
  for i in 0 ..< n:
    result.add 'a'
    if i == 3: return
    if i == 4: return result
""").len == 0
    check lines("""
proc f(n: int): string =
  var acc: string
  for i in 0 ..< n:
    acc.add 'a'
    if i == 3: return "x"
  result = acc
""").len == 0
    check lines("""
proc f(n: int): string =
  for i in 0 ..< n:
    result.add 'a'
    if i == 3:
      reset(result)
      return "x"
""").len == 0

  test "NFR-013 what keeps nothing is not found: the variable is read first, or the branch that appended has left":
    check lines("""
proc f(s: string): string =
  for c in s: result.add c
  result = result.strip
""").len == 0
    check lines("""
proc f(n: int): string =
  for i in 0 ..< n: result.add 'a'
  if result.len > 3: discard
  result = "x"
""").len == 0
    check lines("""
proc f(n: int): string =
  if n > 0:
    result.add "x"
    return
  result = "y"
""").len == 0
    check lines("""
proc f(n: int): string =
  if n > 0:
    result.add "x"
  else:
    return "y"
""").len == 0
    check lines("""
proc f(): tuple[ok: bool, e: string] =
  result.ok = true
  result.e = ""
  return (false, "y")
""").len == 0                          # a literal and a flag hold nothing

  test "NFR-013 `return value` after something was assigned into `result` is found":
    check lines("""
proc f(s: string): tuple[e: string, name: string] =
  result.name = s.strip
  if s.len == 0: return ("no name", "")
""") == @[3]
    check lines("""
proc f(s: string): string =
  result = s & "x"
  return "y"
""") == @[3]
    check lines("""
proc f(s: string): string =
  result = s & "x"
  if s.len == 0: reset(result); return "y"
""").len == 0
    check lines("""
proc f(s: string): string =
  result = s & "x"
  reset(result); return result & "y"
""") == @[3]                           # the value would be read after the reset

  test "NFR-013 a thread that does not start with the collection is found":
    check threadsWithoutCollect("proc f() {.thread.} =\n  echo 1\n").len == 1
    check threadsWithoutCollect("proc f(a: int) {.thread.} =\n  defer: GC_fullCollect()\n  echo a\n").len == 0
    check threadsWithoutCollect("proc f() =\n  echo 1\n").len == 0
    check threadsWithoutCollect("proc f() {.thread.} =\n  ## what it does\n  defer: GC_fullCollect()\n  echo 1\n").len == 0
    check threadsWithoutCollect("createThread(t, proc (a: int) {.thread.} = echo a, 1)\n").len == 1

  test "NFR-013 no source, test or tool of the repository has a shape that loses memory":
    var found: seq[string]
    var read = 0
    for dir in ["src", "tests", "tools"]:
      for file in walkDirRec(dir):
        if not file.endsWith(".nim"): continue
        inc read
        for s in leakShapes(readFile(file), file): found.add file & ":" & $s.line & " " & s.routine & ": " & s.why
    check read > 200                    # the test runs from the root of the repository: without files it would say nothing
    check found.join("\n") == ""

  test "NFR-013 every thread of the product starts with the collection":
    var found: seq[string]
    for file in walkDirRec("src"):
      if file.endsWith(".nim"):
        for s in threadsWithoutCollect(readFile(file), file): found.add file & ":" & $s.line & " " & s.routine & ": " & s.why
    check found.join("\n") == ""
