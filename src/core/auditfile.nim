## The file sink of the audit export (docs/audit-export.md): the lines of events appended to a file, one to a line, and the file turned over by size, so that a collector in the pod's volume (the image is
## `FROM scratch`: nothing else would rotate it) reads `NAME`, `NAME.1`, ... `NAME.<keep>`. When the next line would take the file over `maxBytes` it becomes `NAME.1`, `NAME.1` becomes `NAME.2`, and so on,
## and `NAME.<keep>` is deleted; a new `NAME` is made. A line is never split between two files, and a line longer than `maxBytes` is alone in its file.
## The file is flushed to the disk before the call returns, because the cursor of the sink moves after it: an event that was acknowledged is on the disk, and a core that dies between the write and the cursor
## writes it again (delivery is at least once). The name is a name in one directory, never a path; a file that is a symbolic link is refused.
import std/[os, strutils, posix]

const
  maxNameBytes* = 64
  minFileBytes* = 1024'i64
  maxFileBytes* = 1024'i64 * 1024 * 1024
  maxKeep* = 100

func validFileName*(n: string): bool =
  ## letters, digits, `.`, `_`, `-`; not starting with a dot; no `..`; at most 64 bytes
  if n.len < 1 or n.len > maxNameBytes or n[0] == '.' or n.contains(".."): return false
  for ch in n:
    if ch notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '.', '_', '-'}: return false
  true

proc rotate(path: string; keep: int) =
  discard tryRemoveFile(path & "." & $keep)
  for i in countdown(keep - 1, 1):
    if fileExists(path & "." & $i): moveFile(path & "." & $i, path & "." & $(i + 1))
  moveFile(path, path & ".1")

proc appendLines*(dir, name: string; lines: seq[string]; maxBytes: int64; keep: int) =
  ## Raises `IOError` or `OSError` with the reason. `keep` is the number of turned files kept besides the current one (1 to 100).
  doAssert validFileName(name) and keep >= 1 and keep <= maxKeep and maxBytes >= 1
  if not dirExists(dir): raise newException(IOError, "the directory " & dir & " of the file sinks is not there")
  let path = dir / name
  if symlinkExists(path): raise newException(IOError, name & " is a symbolic link")
  var size = if fileExists(path): getFileSize(path) else: 0'i64
  var f: File
  var isOpen = false
  proc open() =
    if not f.open(path, fmAppend): raise newException(IOError, "cannot open " & path)
    isOpen = true
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead})
  proc finish() =
    f.flushFile()
    if fsync(getFileHandle(f)) != 0: raise newException(OSError, "fsync of " & path & " failed")
    isOpen = false
    f.close()
  open()
  try:
    for line in lines:
      let need = line.len.int64 + 1
      if size > 0 and size + need > maxBytes:
        finish()
        rotate(path, keep)
        size = 0
        open()
      f.write line & "\n"
      size += need
    finish()
  except CatchableError:
    if isOpen:
      try: f.close() except CatchableError: discard
    raise
