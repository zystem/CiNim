## NFR-001, docs/database.md 12.2 and 12.4 (step M9, journal contention): the lock of the journal is for a run (core/journaldb.nim: `withRunLock`, `journalShard`), not one for the whole core.
## A long journal that holds its lock must not hold up the records of a run that has another lock, and a run that shares its lock must wait for it. The test holds the lock of one run itself, as a long
## append in flight does, and sends a record of another run from a thread: it is there while the lock is held. Needs Docker or rqlited (CINIM_RQLITE_BIN); does not need CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils, times, atomics, sets]
import common/rqlite
import core/[schema, journaldb, journalchain]
import ../support/rqcluster

var
  clusterUrl: string
  target: string                 ## the run the thread writes to
  wrote: Atomic[bool]
  failed: Atomic[bool]

proc writer(n: int) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(clusterUrl)
    try:
      if c.appendRow(target, "from-thread-" & $n, "test", "p", ""): wrote.store(true)
      else: failed.store(true)
    except CatchableError: failed.store(true)

let why = available()
suite "NFR-001 the lock of the journal is for a run":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let base = 22300 + (getCurrentProcessId() mod 20) * 8
    doAssert base + 8 < 22500            # below the ports of run.sh (24600 and up), above the relays of the tests (21000 to 21999) and the cluster of tjournalcas (22000 to 22299)
    var cl = startCluster(2, base, "jl" & $getCurrentProcessId())
    clusterUrl = cl.url
    var c = newRq(clusterUrl)
    migrate(c)
    var n = 0
    proc makeRun(): string =
      inc n
      result = "jl" & $getCurrentProcessId() & "x" & $n
      discard c.execute(%*[["INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES (?, 't1', 'RUNNING', 1, 1)", result],
                           ["INSERT INTO run_live (run_id, tenant_id) VALUES (?, 't1')", result]], transaction = true)
    proc runIn(shard: int; same: bool): string =
      ## a new run whose lock is (or is not) the given one
      while true:
        let r = makeRun()
        if (journalShard(r) == shard) == same: return r
    proc waitFor(flag: var Atomic[bool]; seconds: float): bool =
      let until = epochTime() + seconds
      while epochTime() < until:
        if flag.load: return true
        sleep 10
      false

    test "NFR-001 the same id always has the same lock, and the runs are spread over the locks":
      check journalShard("abc") == journalShard("abc")
      var seen = initHashSet[int]()
      for i in 0 ..< 8 * lockShards: seen.incl journalShard("run" & $i)
      check seen.len > lockShards * 9 div 10 and seen.len <= lockShards
      for s in seen: check s in 0 ..< lockShards

    test "NFR-001 a record of a run that has another lock is written while the lock of a long journal is held":
      let long = makeRun()
      let other = runIn(journalShard(long), same = false)
      target = other
      wrote.store(false)
      failed.store(false)
      var t: Thread[int]
      withRunLock(long):                                  # a long append is in flight
        createThread(t, writer, 1)
        check waitFor(wrote, 10.0)                        # with one lock for all the runs this waits for ever
      joinThread(t)
      check not failed.load
      check c.readRows(other).len == 1

    test "NFR-001 a record of a run that shares the lock waits for it, and is written when it is let go":
      let long = makeRun()
      let sharing = runIn(journalShard(long), same = true)
      target = sharing
      wrote.store(false)
      failed.store(false)
      var t: Thread[int]
      withRunLock(long):
        createThread(t, writer, 2)
        sleep 400
        check not wrote.load                              # it waits: the lock is the one the long journal holds
      check waitFor(wrote, 10.0)
      joinThread(t)
      check not failed.load
      check c.readRows(sharing).len == 1

    test "NFR-001 the chain of a run that is written to from several threads at once holds, and no record is lost or doubled":
      let r = makeRun()
      target = r
      const threadsN = 4
      var ts: array[threadsN, Thread[int]]
      wrote.store(false)
      for i in 0 ..< threadsN: createThread(ts[i], writer, 10 + i)
      joinThreads(ts)
      let (chk, rows) = c.verifyJournal(r)
      check chk.verdict == cvOk
      check rows.len == threadsN
      var keys = initHashSet[string]()
      for row in rows: keys.incl row.key
      check keys.len == threadsN

    cl.close()
