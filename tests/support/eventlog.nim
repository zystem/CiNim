## A list of lines that threads add to and the main thread reads when they have ended, for the tests that load a cluster from several threads and compare what was answered with what is in the database
## (tests/integration/trqleader.nim, trqleaderwrites.nim). It replaces the `Channel` of the standard library there: ThreadSanitizer reports a data race inside `send` of a `Channel` that grows (it
## reads `cap` before it takes the lock, and `grow` writes it under the lock; Nim 2.4.0, lib/system/channels_builtin.nim:378), and the classifier (tools/test/tsanreport.nim) takes the first frame that
## is not the runtime for the origin, which is the test's own `send`. A line is a JSON object made by the caller; its text is copied to the shared heap here, so no string made in one thread is freed
## in another (CLAUDE.md), and one lock guards the list.
import std/locks

const capacity = 4_000_000          ## lines at most; the rest are counted and not kept (the test says how many)

var
  lock: Lock
  lines: ptr UncheckedArray[cstring]
  used: int
  dropped: int

proc openEventLog*() =
  {.cast(gcsafe).}:
    initLock(lock)
    lines = cast[ptr UncheckedArray[cstring]](allocShared0(capacity * sizeof(cstring)))
    used = 0
    dropped = 0

proc addEventLine*(line: string) =
  {.cast(gcsafe).}:
    let p = cast[cstring](allocShared0(line.len + 1))
    if line.len > 0: copyMem(p, unsafeAddr line[0], line.len)
    var kept = false
    withLock lock:
      if used < capacity:
        lines[used] = p
        inc used
        kept = true
      else: inc dropped
    if not kept: deallocShared(p)

proc closeEventLog*(): tuple[lines: seq[string], dropped: int] =
  ## what was added; the list is empty afterwards. Call it when the threads have been joined.
  {.cast(gcsafe).}:
    withLock lock:
      for i in 0 ..< used:
        result.lines.add $lines[i]
        deallocShared(lines[i])
      result.dropped = dropped
      used = 0
    deallocShared(lines)
    lines = nil
    deinitLock(lock)
