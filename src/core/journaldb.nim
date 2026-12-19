## The run journal in the database, with its hash chain (T-03; the chain itself is core/journalchain.nim). Only the core writes it: one lock for all the threads of the core, so that the hash of
## a new record is chained to the newest one that is really there. The newest hash is kept with the run (`run_live.journal_tip`) in the same transaction.
##
## A compare-and-swap (docs/database.md, 6.2, step M3): the core keeps the position (`journal_seq`) and the tip of each live run in its memory, so a record costs one call, and not a read of the
## whole journal of the run as it did. The copy can be old (an answer that was lost, another writer before it was fenced), so every record goes with the guard of migration 3 in front of it,
## in one transaction with the record, the tip and the side effect the caller put into the batch: a stale position or tip, or a run that is not live, refuses the whole batch
## (`journalStaleMessage`); the copy is then read again, once. A write whose outcome is not known drops the copy: the next call reads the position, and finds its own record by the key of the call.
##
## What is held is fixed-size, so that no string made in one thread is freed by another (CLAUDE.md, "Things that cost time"): a table of slots, and a full table takes the place of the oldest run.
import std/[json, locks, strutils]
import ../common/[rqlite, clock]
import journalchain, schemav3

const
  slots = 2048
  tipWidth = 64                    ## a SHA-256 in hex; a tip of another width is not kept (it is read every time)
  runWidth = 32                    ## the id of a run is 14 characters; a longer one is not kept

type Slot = object
  used: bool
  run: array[runWidth, char]
  runLen: uint8
  seq: int32
  tip: array[tipWidth, char]
  tipLen: uint8
  stamp: int64

var
  journalLock: Lock
  table: array[slots, Slot]          ## read and written with `journalLock` held, always (`appendRow`)
  tick: int64
initLock(journalLock)

proc sameRun(s: Slot; run: string): bool =
  if not s.used or s.runLen.int != run.len: return false
  for i in 0 ..< run.len:
    if s.run[i] != run[i]: return false
  true

proc heldPosition(run: string): tuple[found: bool, seq: int, tip: string] =
  ## the copy of the position of `run`, if there is one; called with the lock held
  {.cast(gcsafe).}:
    for i in 0 ..< slots:
      if table[i].sameRun(run):
        var tip = newString(table[i].tipLen.int)
        for k in 0 ..< tip.len: tip[k] = table[i].tip[k]
        return (true, table[i].seq.int, tip)
  (false, 0, "")

proc dropPosition(run: string) =
  {.cast(gcsafe).}:
    for i in 0 ..< slots:
      if table[i].sameRun(run): table[i].used = false

proc keepPosition(run: string; seq: int; tip: string) =
  if run.len > runWidth or tip.len > tipWidth or seq > high(int32).int: return
  {.cast(gcsafe).}:
    inc tick
    var at = -1                     # the slot of this run, else a free one, else the oldest
    var free = -1
    var oldest = 0
    for i in 0 ..< slots:
      if table[i].sameRun(run): at = i; break
      if not table[i].used:
        if free < 0: free = i
      elif table[i].stamp < table[oldest].stamp or not table[oldest].used: oldest = i
    if at < 0: at = (if free >= 0: free else: oldest)
    table[at].used = true
    table[at].runLen = uint8(run.len)
    for i in 0 ..< run.len: table[at].run[i] = run[i]
    table[at].seq = int32(seq)
    table[at].tipLen = uint8(tip.len)
    for i in 0 ..< tip.len: table[at].tip[i] = tip[i]
    table[at].stamp = tick

proc readRows*(c: var RqClient; runId: string): seq[Row] =
  let r = c.query(%*[["SELECT seq, kind, payload, result, hash, call_key FROM run_journal WHERE run_id = ? AND seq >= 0 ORDER BY seq", runId]])
  let vals = r["results"][0]{"values"}
  if vals != nil:
    for v in vals:
      result.add Row(seq: v[0].getInt, kind: v[1].getStr, payload: v[2].getStr, result: v[3].getStr, hash: v[4].getStr, key: v[5].getStr)

proc readTip*(c: var RqClient; runId: string): string =
  let r = c.query(%*[["SELECT journal_tip FROM run_live WHERE run_id = ?", runId]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0: vals[0][0].getStr else: ""

proc verifyJournal*(c: var RqClient; runId: string): tuple[check: ChainCheck, rows: seq[Row]] =
  ## The journal as it stands, and whether its chain holds.
  withLock journalLock:
    let rows = c.readRows(runId)
    result = (checkChain(rows, c.readTip(runId)), rows)

proc livePosition(c: var RqClient; runId: string): tuple[live: bool, seq: int, tip: string] =
  ## what the database says now: the position and the tip of the run; `live` false when the run has no row in `run_live` (it has ended)
  let v = c.query(%*[["SELECT journal_seq, journal_tip FROM run_live WHERE run_id = ?", runId]])["results"][0]{"values"}
  if v == nil or v.len == 0: (false, 0, "") else: (true, v[0][0].getInt, v[0][1].getStr)

proc appendRow*(c: var RqClient; runId, key, kind, payload, outcome: string; alongside: JsonNode = nil; revive = false): bool =
  ## Add the record of the call `key`, chained to the newest one, and keep the run's tip, in one transaction with `alongside` (statements the caller wants to succeed or fail with it). Its
  ## place (`seq`) is the next one: the order in which records are appended, which is the order of completion. false, and nothing done, when the call has a record already (the same call
  ## twice, the unique key of the call refuses the batch) or the run is not live. Raises what the database raises: an answer that is lost leaves the copy of the position dropped, and the call
  ## made again finds its record by the key.
  ## `revive` is for the one call that reopens a run that has ended (`retryRun`): a run that has ended has no row in `run_live` (docs/database.md, 5.3), so the batch makes it first, in the same
  ## transaction, at the position the journal itself says and with the lease counter the run kept; it is made only for a run that has ended, and the guard then sees it like any other. A run that is
  ## not over is refused by the guard, and nothing is kept.
  withLock journalLock:
    for attempt in 0 .. 1:
      var held = (found: false, seq: 0, tip: "")
      if revive:
        let last = c.query(%*[["SELECT seq, hash FROM run_journal WHERE run_id = ? AND seq >= 0 ORDER BY seq DESC LIMIT 1", runId]])["results"][0]{"values"}
        held = (true, (if last != nil and last.len > 0: last[0][0].getInt + 1 else: 0), (if last != nil and last.len > 0: last[0][1].getStr else: ""))
      else:
        held = heldPosition(runId)
      if not held.found:
        let p = c.livePosition(runId)
        if not p.live: return false
        held = (true, p.seq, p.tip)
      let row = Row(seq: held.seq, key: key, kind: kind, payload: payload, result: outcome)
      let h = chainHash(held.tip, row)
      var stmts = newJArray()
      if revive:
        stmts.add %*["INSERT OR IGNORE INTO run_live (run_id, tenant_id, profile_id, lease_attempt, journal_seq, journal_tip) SELECT id, tenant_id, profile_id, lease_attempt, ?, ? FROM runs WHERE id = ? AND state IN ('OK', 'FAILED', 'ABORTED', 'SKIPPED', 'TIMED_OUT', 'INFRASTRUCTURE_ERROR')",
          held.seq, held.tip, runId]
      stmts.add %*["INSERT INTO journal_guard (run_id, seq, tip) VALUES (?, ?, ?)", runId, held.seq, held.tip]
      if alongside != nil:
        for s in alongside: stmts.add s
      stmts.add %*["INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, fingerprint, payload, result, created_at, hash) SELECT ?, ?, tenant_id, ?, ?, '', ?, ?, ?, ? FROM runs WHERE id = ?",
        runId, held.seq, key, kind, payload, outcome, nowMs(), h, runId]
      stmts.add %*["UPDATE run_live SET journal_tip = ?, journal_seq = ? WHERE run_id = ?", h, held.seq + 1, runId]
      try:
        let r = c.execute(stmts, transaction = true)
        keepPosition(runId, held.seq + 1, h)
        discard r
        return true
      except RqError as e:
        if "run_journal.call_key" in e.msg and e.outcome == roRefused:
          return false                          # the call has its record: nothing was done, and the copy of the position is as good as it was
        dropPosition(runId)
        if journalStaleMessage in e.msg and attempt == 0: continue          # the copy was old: read the position again, once
        raise
      except RqTransportError:
        dropPosition(runId)
        raise
