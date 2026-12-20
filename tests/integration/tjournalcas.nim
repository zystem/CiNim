## NFR-001, docs/database.md 6.2 and 12.4 (step M3): the journal of a run on a real rqlite cluster of two nodes of the test's own (tests/support/rqcluster.nim). A record is chained to the tip the
## writer read, and goes in one transaction with its side effect and a guard (migration 3, `journal_guard`): a stale position, a stale tip or a run that is not live refuses the whole batch.
## The position and the tip of a live run are kept in memory, so a record costs one call and not a read of the whole journal. Needs Docker or rqlited (CINIM_RQLITE_BIN).
import std/[unittest, json, os, strutils, atomics]
import common/rqlite
import core/[schema, journaldb, journalchain, schemav3]
import ../support/[rqcluster, rqrelay]

var done: array[4, Atomic[int]]

let why = available()
suite "NFR-001 the journal of a run as a compare-and-swap":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let base = 22000 + (getCurrentProcessId() mod 50) * 8
    doAssert base + 8 < 22500            # below the ports of run.sh (24600 and up) and above the relays of the tests (21000 to 21999)
    var cl = startCluster(2, base, "jc" & $getCurrentProcessId())
    let url = cl.url
    var c = newRq(url)
    migrate(c)
    discard c.execute(%*[["CREATE TABLE IF NOT EXISTS jcas_side (run_id TEXT NOT NULL, note TEXT NOT NULL)"]])
    let relayPort = 21000 + getCurrentProcessId() mod 1000
    startRelay(relayPort, url)
    var viaRelay = newRq("http://127.0.0.1:" & $relayPort)
    var n = 0

    proc makeRun(): string =
      inc n
      result = "jc" & $getCurrentProcessId() & "x" & $n
      discard c.execute(%*[["INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES (?, 't1', 'RUNNING', 1, 1)", result],
                           ["INSERT INTO run_live (run_id, tenant_id) VALUES (?, 't1')", result]], transaction = true)
    proc side(run: string): seq[string] =
      let r = c.query(%*[["SELECT note FROM jcas_side WHERE run_id = ? ORDER BY rowid", run]])["results"][0]{"values"}
      if r != nil:
        for v in r: result.add v[0].getStr
    proc effect(run, note: string): JsonNode = %*[["INSERT INTO jcas_side (run_id, note) VALUES (?, ?)", run, note]]
    proc rows(run: string): int = c.query(%*[["SELECT count(*) FROM run_journal WHERE run_id = ?", run]])["results"][0]["values"][0][0].getInt
    proc position(run: string): tuple[seq: int, tip: string] =
      let v = c.query(%*[["SELECT journal_seq, journal_tip FROM run_live WHERE run_id = ?", run]])["results"][0]["values"][0]
      (v[0].getInt, v[1].getStr)
    proc chainOk(run: string): bool =
      let v = c.verifyJournal(run)
      v.check.verdict == cvOk

    test "NFR-001 the lock of the journal counts how often it was taken, and how long it was waited for and held (journalLockStats, the metrics cinim_journal_lock_*; docs/database.md 12.2)":
      let run = makeRun()
      let before = journalLockStats()
      check c.appendRow(run, "a", "test", "p", "")
      check c.appendRow(run, "b", "test", "p", "")
      let after = journalLockStats()
      check after.taken - before.taken == 2
      check after.heldMicros > before.heldMicros                      # the call to the database is made with the lock held: it took some time
      check after.waitMicros >= before.waitMicros

    test "NFR-001 records are a chain, and a record costs one call once the position of the run is known":
      let run = makeRun()
      check c.appendRow(run, "k0", "job_sh", "p0", "r0", alongside = effect(run, "k0"))
      let before = rqStats().calls
      for i in 1 .. 10: check c.appendRow(run, "k" & $i, "job_sh", "p" & $i, "r" & $i, alongside = effect(run, "k" & $i))
      check rqStats().calls - before == 10
      check rows(run) == 11 and position(run).seq == 11
      check chainOk(run)
      check side(run).len == 11

    test "NFR-001 the first record of a run costs two calls: the position is read once, and not the journal":
      let run = makeRun()
      let before = rqStats().calls
      check c.appendRow(run, "a", "job_sh", "p", "r")
      check rqStats().calls - before == 2

    test "NFR-001 a copy of the position that is old (another writer moved the run) is read again once, and the record is chained to what is there":
      let run = makeRun()
      check c.appendRow(run, "k0", "job_sh", "p0", "r0")
      check c.appendRow(run, "k1", "job_sh", "p1", "r1")
      # another writer: a record, its hash and the position, as one transaction (what a second core would have made before it was fenced)
      let theirs = Row(seq: 2, key: "theirs", kind: "job_sh", payload: "pt", result: "rt")
      let h = chainHash(position(run).tip, theirs)
      discard c.execute(%*[["INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, created_at, hash) VALUES (?, 2, 't1', 'theirs', 'job_sh', 'pt', 'rt', 1, ?)", run, h],
                           ["UPDATE run_live SET journal_seq = 3, journal_tip = ? WHERE run_id = ?", h, run]], transaction = true)
      check c.appendRow(run, "k3", "job_sh", "p3", "r3", alongside = effect(run, "k3"))
      check rows(run) == 4 and position(run).seq == 4
      check chainOk(run)
      check side(run) == @["k3"]

    test "NFR-001 a stale position, a stale tip and a run that is not live each refuse the whole batch: no row, no tip, no side effect":
      let run = makeRun()
      check c.appendRow(run, "k0", "job_sh", "p0", "r0")
      let now = position(run)
      let ended = makeRun()
      discard c.execute(%*[["DELETE FROM run_live WHERE run_id = ?", ended]])
      for (target, seq, tip) in [(run, now.seq - 1, now.tip), (run, now.seq + 1, now.tip), (run, now.seq, "not the tip"), (ended, 0, "")]:
        var msg = ""
        try:
          discard c.execute(%*[["INSERT INTO journal_guard (run_id, seq, tip) VALUES (?, ?, ?)", target, seq, tip],
                               ["INSERT INTO jcas_side (run_id, note) VALUES (?, 'must not stay')", target],
                               ["UPDATE run_live SET journal_seq = 99 WHERE run_id = ?", target]], transaction = true)
        except RqError as e: msg = e.msg
        check journalStaleMessage in msg
      check position(run) == now
      check side(run).len == 0 and side(ended).len == 0

    test "NFR-001 the same call twice is one record and one side effect: the second says so, and the copy of the position is still good":
      let run = makeRun()
      check c.appendRow(run, "once", "job_sh", "p", "r", alongside = effect(run, "once"))
      check not c.appendRow(run, "once", "job_sh", "p", "r", alongside = effect(run, "once"))
      check side(run) == @["once"] and rows(run) == 1
      let before = rqStats().calls
      check c.appendRow(run, "next", "job_sh", "p", "r")
      check rqStats().calls - before == 1
      check chainOk(run)

    test "NFR-001 the answer is lost after the record was written: the record and its side effect are there once, the call made again says so, and the next record is chained":
      let run = makeRun()
      check viaRelay.appendRow(run, "first", "job_sh", "p", "r")
      setRelay(url, rmLostAnswer, matches = "lost-key", times = 1)
      var raised = false
      try: discard viaRelay.appendRow(run, "lost-key", "job_sh", "p", "r", alongside = effect(run, "lost-key"))
      except CatchableError: raised = true
      check raised
      check matchedCount() == 1
      check rows(run) == 2 and side(run) == @["lost-key"]
      check not viaRelay.appendRow(run, "lost-key", "job_sh", "p", "r", alongside = effect(run, "lost-key"))
      check viaRelay.appendRow(run, "after", "job_sh", "p", "r")
      check rows(run) == 3 and side(run) == @["lost-key"]
      check chainOk(run)
      setRelay(url, rmPass)

    test "NFR-001 the call is applied twice by the cluster's own forwarding: one record, one side effect":
      let run = makeRun()
      check viaRelay.appendRow(run, "first", "job_sh", "p", "r")
      setRelay(url, rmTwice, matches = "twice-key", times = 1)
      var ok = false
      try: ok = viaRelay.appendRow(run, "twice-key", "job_sh", "p", "r", alongside = effect(run, "twice-key"))
      except CatchableError: discard
      check matchedCount() == 1
      check rows(run) == 2 and side(run) == @["twice-key"]
      check viaRelay.appendRow(run, "after", "job_sh", "p", "r")
      check rows(run) == 3
      check chainOk(run)
      setRelay(url, rmPass)
      discard ok

    test "NFR-001 a run that has no live row (it ended) takes no record, and nothing of the batch is done":
      let run = makeRun()
      check c.appendRow(run, "k0", "job_sh", "p0", "r0")
      discard c.execute(%*[["DELETE FROM run_live WHERE run_id = ?", run]])
      check not c.appendRow(run, "late", "job_sh", "p", "r", alongside = effect(run, "late"))
      check rows(run) == 1 and side(run).len == 0

    test "NFR-001 threads that write to one run make one chain, with every record and every side effect there once":
      let run = makeRun()
      let port = parseInt(cl.url.rsplit(':', 1)[1])
      var threads: array[4, Thread[int]]
      proc writeIn(arg: int) {.thread.} =
        defer: GC_fullCollect()
        let k = arg mod 10
        var cc = newRq("http://127.0.0.1:" & $(arg div 10))
        var ok = 0
        for i in 0 ..< 8:
          if cc.appendRow("jc-threads", "t" & $k & "-" & $i, "job_sh", "p", "r", alongside = %*[["INSERT INTO jcas_side (run_id, note) VALUES (?, ?)", "jc-threads", "t" & $k & "-" & $i]]): inc ok
        done[k].store(ok)
      discard c.execute(%*[["INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES ('jc-threads', 't1', 'RUNNING', 1, 1)"], ["INSERT INTO run_live (run_id, tenant_id) VALUES ('jc-threads', 't1')"]], transaction = true)
      for k in 0 .. 3: createThread(threads[k], writeIn, port * 10 + k)
      joinThreads(threads)
      for k in 0 .. 3: check done[k].load == 8
      check rows("jc-threads") == 32 and position("jc-threads").seq == 32
      check chainOk("jc-threads")
      check side("jc-threads").len == 32
      discard run

    stopRelay()
    close(cl)
