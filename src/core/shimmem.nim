## The last state of the shim of each step attempt, in the memory of the core (docs/database.md, 5.3: "the state of the shim in memory"). It was four columns of `steps`
## (`shim_n`, `shim_phase`, `shim_json`, `shim_seen_at`, `shim_source`) written to Raft on every event of every running step. Now only the meaningful transitions of an attempt go to
## `step_attempts` (the start, the end, `shim_last_event`, `shim_last_phase`); the state itself lives here and is learned again from the next heartbeat of the shim (every 5 s) after a restart
## of the core, which is one replica.
##
## Everything held is fixed-size, so that no string made in one thread is freed by another (CLAUDE.md, "Things that cost time"): a state longer than `jsonCap` is not kept (its event number
## still moves, so repeats and old news are still told apart), and a table that is full takes the place of the oldest attempt.
import std/locks

const
  slots* = 4096
  jsonCap* = 3072

type
  Slot = object
    used: bool
    run: array[48, char]
    runLen: uint8
    ordinal, attempt: int32
    n: int32
    phase: array[24, char]
    phaseLen: uint8
    source: array[12, char]
    sourceLen: uint8
    json: array[jsonCap, char]
    jsonLen: uint16
    seenAt: int64
    stamp: int64          ## a counter, for the oldest

  ShimMem* = tuple[found: bool, n: int, phase, json, source: string, seenAt: int64]

var
  lock: Lock
  table {.guard: lock.}: array[slots, Slot]
  tick {.guard: lock.}: int64
initLock(lock)

proc setText[N: static int](dst: var array[N, char]; len: var uint8; s: string) =
  let k = min(s.len, N)
  for i in 0 ..< k: dst[i] = s[i]
  len = uint8(k)

proc text[N: static int](src: array[N, char]; len: int): string =
  result = newString(len)
  for i in 0 ..< len: result[i] = src[i]

proc runIs(s: Slot; run: string): bool =
  if s.runLen.int != run.len: return false
  for i in 0 ..< run.len:
    if s.run[i] != run[i]: return false
  true

template findSlot(run: string; ord, att: int): int =
  ## index of the slot, or -1; the caller holds the lock
  var found = -1
  for k in 0 ..< slots:
    if table[k].used and table[k].ordinal == int32(ord) and table[k].attempt == int32(att) and table[k].runIs(run):
      found = k
      break
  found

proc shimGet*(run: string; ordinal, attempt: int): ShimMem =
  withLock lock:
    let i = findSlot(run, ordinal, attempt)
    if i >= 0:
      let s = table[i]
      result = (true, s.n.int, text(s.phase, s.phaseLen.int), text(s.json, s.jsonLen.int), text(s.source, s.sourceLen.int), s.seenAt)

type ShimStats* = tuple[held, silent: int; oldestAge: int64]

proc shimStats*(now, silentAfter: int64): ShimStats =
  ## What the core knows of the heartbeats of the shims it holds a state for (the steps that run: a state is dropped when its step ends): how many, how long ago the oldest last heartbeat was, and how many are
  ## older than `silentAfter` seconds. A number and not a series for each Pod: the Pods are short-lived and a series for each would never end (docs/metrics.md).
  withLock lock:
    for k in 0 ..< slots:
      if not table[k].used: continue
      inc result.held
      let age = max(0'i64, now - table[k].seenAt)
      result.oldestAge = max(result.oldestAge, age)
      if age > silentAfter: inc result.silent

proc renderShimMetrics*(now, silentAfter: int64): string =
  let st = shimStats(now, silentAfter)
  "# HELP cinim_shim_states Attempts whose shim the core holds a state for (the steps that run now).\n# TYPE cinim_shim_states gauge\ncinim_shim_states " & $st.held & "\n" &
  "# HELP cinim_shim_heartbeat_oldest_seconds Seconds since the oldest of the last heartbeats of those shims (0 when there is none).\n# TYPE cinim_shim_heartbeat_oldest_seconds gauge\ncinim_shim_heartbeat_oldest_seconds " & $st.oldestAge & "\n" &
  "# HELP cinim_shim_silent Shims of those whose last heartbeat is older than the limit of the component check (30 s): a step that has gone quiet.\n# TYPE cinim_shim_silent gauge\ncinim_shim_silent " & $st.silent & "\n"

proc shimPut*(run: string; ordinal, attempt, n: int; phase, json, source: string; seenAt: int64): bool =
  ## stores the state if its event number is higher than the stored one (two paths racing cannot move it back); true when it was stored
  if run.len > 48: return false
  withLock lock:
    var i = findSlot(run, ordinal, attempt)
    if i >= 0 and table[i].n >= int32(n): return false
    if i < 0:
      var oldest = 0
      for k in 0 ..< slots:
        if not table[k].used:
          oldest = k
          break
        if table[k].stamp < table[oldest].stamp: oldest = k
      i = oldest
      table[i] = Slot(used: true, ordinal: int32(ordinal), attempt: int32(attempt))
      setText(table[i].run, table[i].runLen, run)
    inc tick
    table[i].stamp = tick
    table[i].n = int32(n)
    setText(table[i].phase, table[i].phaseLen, phase)
    setText(table[i].source, table[i].sourceLen, source)
    table[i].seenAt = seenAt
    if json.len <= jsonCap:
      for k in 0 ..< json.len: table[i].json[k] = json[k]
      table[i].jsonLen = uint16(json.len)
    else: table[i].jsonLen = 0
    result = true

proc shimDrop*(run: string; ordinal: int) =
  ## every attempt of a step: it was run again, and the old attempt's state is not the new one's
  withLock lock:
    for i in 0 ..< slots:
      if table[i].used and table[i].ordinal == int32(ordinal) and table[i].runIs(run): table[i] = Slot()

proc shimDropRun*(run: string) =
  withLock lock:
    for i in 0 ..< slots:
      if table[i].used and table[i].runIs(run): table[i] = Slot()

proc shimResetAll*() =
  ## for the tests: a restart of the core
  withLock lock:
    for i in 0 ..< slots: table[i] = Slot()
