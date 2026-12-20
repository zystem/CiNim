## D-97, docs/database.md 12.4 (step M5a), AUD-005: the file sink of the audit export (core/auditfile.nim): a line to a line, the file turned over by size, the number of files kept, no line split between two files,
## and what was written before a restart of the core counted again (the size is read from the disk, not remembered).
import std/[unittest, os, strutils, sequtils]
import core/auditfile

let base = getTempDir() / ("cinim-auditfile-" & $getCurrentProcessId())

proc fresh(name: string): string =
  result = base / name
  removeDir result
  createDir result

proc readAllLines(dir, name: string; keep: int): seq[string] =
  ## the lines of all the files in the order they were written: the oldest turned file first, the current last
  for i in countdown(keep, 1):
    if fileExists(dir / name & "." & $i): result.add readFile(dir / name & "." & $i).splitLines.filterIt(it.len > 0)
  if fileExists(dir / name): result.add readFile(dir / name).splitLines.filterIt(it.len > 0)

proc lines(prefix: string; n: int; width = 39): seq[string] =
  for i in 1 .. n: result.add prefix & align($i, 4, '0') & "x".repeat(width - prefix.len - 4)

suite "AUD-005 the file sink":
  test "AUD-005 a name is a name: letters, digits, . _ -, not a dot first, no .., at most 64":
    for good in ["audit.log", "a", "audit-2026_12.log", "A.B"]: check validFileName(good)
    for bad in ["", ".hidden", "a/b", "../a", "a..b", "a b", "a\nb", "x".repeat(65), "/etc/passwd"]: check not validFileName(bad)
  test "AUD-005 lines are appended one to a line, and a second call goes on after the first":
    let d = fresh("append")
    appendLines(d, "a.log", @["one", "two"], 1_000_000, 3)
    appendLines(d, "a.log", @["three"], 1_000_000, 3)
    check readFile(d / "a.log") == "one\ntwo\nthree\n"
    check not fileExists(d / "a.log.1")
  test "AUD-005 the file is turned over when the next line would take it over the size: a.log becomes a.log.1, no line is split":
    let d = fresh("turn")
    let ls = lines("e", 7)                                    # 40 bytes with the newline: two fit in 100
    appendLines(d, "a.log", ls, 100, 5)
    check fileExists(d / "a.log.1") and fileExists(d / "a.log.2") and fileExists(d / "a.log.3") and not fileExists(d / "a.log.4")
    for f in ["a.log", "a.log.1", "a.log.2", "a.log.3"]:
      check getFileSize(d / f) <= 100
      for l in readFile(d / f).splitLines: check l.len == 0 or l in ls
    check readAllLines(d, "a.log", 5) == ls                   # nothing lost, nothing twice, in order
  test "AUD-005 only `keep` turned files are kept: the oldest goes":
    let d = fresh("keep")
    let ls = lines("k", 12)
    appendLines(d, "a.log", ls, 100, 2)
    check fileExists(d / "a.log") and fileExists(d / "a.log.1") and fileExists(d / "a.log.2") and not fileExists(d / "a.log.3")
    let kept = readAllLines(d, "a.log", 2)
    check kept.len == 6 and kept == ls[^6 .. ^1]              # the newest six: three files of two
  test "AUD-005 a restart of the core counts what is on the disk: the next call turns the file over where the last one left off":
    let d = fresh("restart")
    let ls = lines("r", 6)
    appendLines(d, "a.log", ls[0 .. 2], 100, 5)               # two lines in a.log.1, one in a.log
    check getFileSize(d / "a.log") == 40
    appendLines(d, "a.log", ls[3 .. 5], 100, 5)               # a second process, no memory of the first
    check readAllLines(d, "a.log", 5) == ls
    for f in ["a.log", "a.log.1", "a.log.2"]: check getFileSize(d / f) <= 100
  test "AUD-005 a line longer than the size is alone in its file, and the file after it is a new one":
    let d = fresh("long")
    let big = "B".repeat(300)
    appendLines(d, "a.log", @["small", big, "after"], 100, 4)
    check readAllLines(d, "a.log", 4) == @["small", big, "after"]
    check readFile(d / "a.log.1").strip == big and readFile(d / "a.log").strip == "after"
  test "AUD-005 a file that is a symbolic link is refused, and so is a directory that is not there":
    let d = fresh("link")
    writeFile(d / "target.txt", "")
    createSymlink(d / "target.txt", d / "a.log")
    expect IOError: appendLines(d, "a.log", @["x"], 1000, 3)
    check readFile(d / "target.txt") == ""
    expect IOError: appendLines(d / "nope", "a.log", @["x"], 1000, 3)
  test "AUD-005 the file is for its owner and its group to read, and nobody else":
    let d = fresh("mode")
    appendLines(d, "a.log", @["x"], 1000, 3)
    check getFilePermissions(d / "a.log") == {fpUserRead, fpUserWrite, fpGroupRead}
  test "AUD-005 an empty list writes nothing and makes no file turn over":
    let d = fresh("empty")
    appendLines(d, "a.log", @[], 100, 3)
    check readFile(d / "a.log") == "" and not fileExists(d / "a.log.1")

removeDir base
