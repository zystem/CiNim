## The wrong passwords of the last minutes, in the memory of the core (docs/database.md, 5.2 and 5.8; decided by the owner, 2026-12-12). The limit on logins counted them from the rows
## of the audit (`audit_log`, now `audit_events`); with a chain of hashes that records every event of the audit, a failed login must not pass through the lock of the chain just to be counted, so the counters
## moved here. The core is one replica, and a restart resets them, as it resets the tickets of the second step. The event "login refused" is still written to the audit, as an event.
##
## Fixed size, like the other state of the logins (`loginmem.nim`): no string crosses a thread. A name or an address that does not fit is cut to the size: a longer name is not a name that
## exists, and two cut ones that agree are counted together, which is the safe way to be wrong.
import std/locks

const
  slots = 8192                  ## the failures of the longest window; an older one is taken over when the ring is full

type
  Failure = object
    at: int64
    nameLen, addrLen: uint8
    name: array[64, char]
    address: array[48, char]

var
  lock: Lock
  ring {.guard: lock.}: array[slots, Failure]
  next {.guard: lock.}: int
initLock(lock)

proc cut[N: static int](dst: var array[N, char]; len: var uint8; s: string) =
  let k = min(s.len, N)
  for i in 0 ..< k: dst[i] = s[i]
  len = uint8(k)

func eq[N: static int](a: array[N, char]; alen: uint8; s: string): bool =
  let k = min(s.len, N)
  if int(alen) != k: return false
  for i in 0 ..< k:
    if a[i] != s[i]: return false
  true

proc noteFailure*(now: int64; name, address: string) =
  withLock lock:
    var f = Failure(at: now)
    cut(f.name, f.nameLen, name)
    cut(f.address, f.addrLen, address)
    ring[next] = f
    next = (next + 1) mod slots

proc failuresOfName*(name: string; since: int64): tuple[count: int, oldest: int64] =
  ## the wrong passwords for this name since `since`, and when the oldest was
  withLock lock:
    for f in ring:
      if f.at >= since and f.at > 0 and f.name.eq(f.nameLen, name):
        inc result.count
        if result.oldest == 0 or f.at < result.oldest: result.oldest = f.at

proc failuresOfAddress*(address: string; since: int64): tuple[count: int, oldest: int64] =
  if address.len == 0: return
  withLock lock:
    for f in ring:
      if f.at >= since and f.at > 0 and f.address.eq(f.addrLen, address):
        inc result.count
        if result.oldest == 0 or f.at < result.oldest: result.oldest = f.at

proc failuresAll*(since: int64): int =
  withLock lock:
    for f in ring:
      if f.at >= since and f.at > 0: inc result

proc resetThrottle*() =
  ## for the tests: a restart of the core
  withLock lock:
    for i in 0 ..< slots: ring[i] = Failure()
    next = 0
