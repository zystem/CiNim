## The short-lived state of a login, in the memory of the core (docs/database.md, section 5.2; decided by the owner, 2026-12-11): the logins of OpenID Connect that are under way, the challenges
## of security keys, and the tickets between a right password and the second factor. They were three tables of rqlite (`oidc_pending`, `webauthn_challenges`, `login_tickets`) and cost three writes
## to Raft for each login. The core is one replica: a restart ends only a login that was not finished, and the person logs in again. A ticket's tries are counted here too: a new ticket is given
## only after a right password, so the reset of the counter at a restart does not help guessing.
##
## What is held is fixed-size: no `string` and no `ref` crosses a thread (CLAUDE.md, "Things that cost time"). A value that does not fit is refused, never cut. Every slot is looked at by a scan of
## a small array under one lock; the arrays are the limits (`oidcSlots`, `challengeSlots`, `ticketSlots`), and an old slot is taken over when its term is over.
import std/locks

const
  oidcSlots* = 2000
  challengeSlots* = 2000
  ticketSlots* = 2000

type
  Fx[N: static int] = object
    n: uint8
    d: array[N, char]

func put[N: static int](x: var Fx[N]; s: string): bool =
  if s.len > N or s.len > 255: return false
  x.n = uint8(s.len)
  for i in 0 ..< s.len: x.d[i] = s[i]
  true

func get[N: static int](x: Fx[N]): string =
  result = newString(int(x.n))
  for i in 0 ..< int(x.n): result[i] = x.d[i]

func same[N: static int](x: Fx[N]; s: string): bool =
  if s.len != int(x.n): return false
  for i in 0 ..< s.len:
    if x.d[i] != s[i]: return false
  true

type
  OidcSlot = object
    used: bool
    expires: int64
    state: Fx[64]
    provider: Fx[64]
    verifier: Fx[128]
    nonce: Fx[64]
  ChallengeSlot = object
    used: bool
    expires: int64
    challenge: Fx[96]
    user: Fx[128]
    kind: Fx[24]
  TicketSlot = object
    used: bool
    expires: int64
    attempts: int
    hash: Fx[96]
    user: Fx[128]

var
  lock: Lock
  oidc {.guard: lock.}: array[oidcSlots, OidcSlot]
  challenges {.guard: lock.}: array[challengeSlots, ChallengeSlot]
  tickets {.guard: lock.}: array[ticketSlots, TicketSlot]
initLock(lock)

type OidcPending* = tuple[found: bool, provider, verifier, nonce: string]

proc oidcCount*(now: int64): int =
  ## how many logins of OpenID Connect are under way (the ones whose term is over are not)
  withLock lock:
    for s in oidc:
      if s.used and s.expires >= now: inc result

proc oidcBegin*(state, provider, verifier, nonce: string; now, expires: int64; maxPending: int): bool =
  ## false when too many are under way, or a value is too long
  withLock lock:
    var free = -1
    var live = 0
    for i in 0 ..< oidcSlots:
      if oidc[i].used and oidc[i].expires >= now: inc live
      elif free < 0: free = i
    if free < 0 or live >= maxPending: return false
    var s = OidcSlot(used: true, expires: expires)
    if not (s.state.put(state) and s.provider.put(provider) and s.verifier.put(verifier) and s.nonce.put(nonce)): return false
    oidc[free] = s
    result = true

proc oidcTake*(state: string; now: int64): OidcPending =
  ## the state is used up here whatever comes of the rest; a login whose term is over is not found
  withLock lock:
    for i in 0 ..< oidcSlots:
      if oidc[i].used and oidc[i].state.same(state):
        let s = oidc[i]
        oidc[i] = OidcSlot()
        if s.expires >= now: return (true, s.provider.get, s.verifier.get, s.nonce.get)
        return

proc challengeBegin*(challenge, user, kind: string; now, expires: int64): bool =
  withLock lock:
    var free = -1
    for i in 0 ..< challengeSlots:
      if not challenges[i].used or challenges[i].expires < now:
        free = i
        break
    if free < 0: return false
    var s = ChallengeSlot(used: true, expires: expires)
    if not (s.challenge.put(challenge) and s.user.put(user) and s.kind.put(kind)): return false
    challenges[free] = s
    result = true

proc challengeSpend*(challenge, user, kind: string; now: int64): bool =
  ## a challenge is good once, for the person it was made for and for the thing it was made for
  withLock lock:
    for i in 0 ..< challengeSlots:
      if challenges[i].used and challenges[i].challenge.same(challenge):
        let ok = challenges[i].expires >= now and challenges[i].user.same(user) and challenges[i].kind.same(kind)
        if ok: challenges[i] = ChallengeSlot()
        return ok

proc ticketBegin*(hash, user: string; now, expires: int64): bool =
  withLock lock:
    var free = -1
    for i in 0 ..< ticketSlots:
      if not tickets[i].used or tickets[i].expires < now:
        free = i
        break
    if free < 0: return false
    var s = TicketSlot(used: true, expires: expires)
    if not (s.hash.put(hash) and s.user.put(user)): return false
    tickets[free] = s
    result = true

proc ticketUse*(hash: string; now: int64; tries: int): string =
  ## the person a ticket was made for, and one try is counted; "" for a ticket that is unknown, old or out of tries
  withLock lock:
    for i in 0 ..< ticketSlots:
      if tickets[i].used and tickets[i].hash.same(hash):
        if tickets[i].expires < now or tickets[i].attempts >= tries: return ""
        inc tickets[i].attempts
        return tickets[i].user.get

proc ticketSpend*(hash: string): bool =
  withLock lock:
    for i in 0 ..< ticketSlots:
      if tickets[i].used and tickets[i].hash.same(hash):
        tickets[i] = TicketSlot()
        return true

proc forgetUser*(user: string) =
  ## the challenges and the tickets of a person who is gone, or whose second factor was reset
  withLock lock:
    for i in 0 ..< challengeSlots:
      if challenges[i].used and challenges[i].user.same(user): challenges[i] = ChallengeSlot()
    for i in 0 ..< ticketSlots:
      if tickets[i].used and tickets[i].user.same(user): tickets[i] = TicketSlot()

proc resetAll*() =
  ## for the tests: a restart of the core
  withLock lock:
    for i in 0 ..< oidcSlots: oidc[i] = OidcSlot()
    for i in 0 ..< challengeSlots: challenges[i] = ChallengeSlot()
    for i in 0 ..< ticketSlots: tickets[i] = TicketSlot()
