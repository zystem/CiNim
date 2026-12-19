## NFR-001, docs/database.md 6.7 and 12.4 (step M2): the writer epoch of the core on a real rqlite cluster of two nodes of the test's own (tests/support/rqcluster.nim). The owner's frame (2026-12-19):
## Kubernetes runs one core and kills it when its health check fails, so the epoch is only a safeguard for the moment two cores overlap (a rolling update, a Pod that is cut off and not yet gone):
## the new core takes the epoch over, a batch of the old one is refused whole and the old one learns it is fenced. Needs Docker or rqlited (CINIM_RQLITE_BIN); does not need CINIM_RQLITE_URL.
import std/[unittest, json, os, atomics, strutils]
import common/rqlite
import core/[schema, coreepoch]
import ../support/rqcluster

var fencedCalls: Atomic[int]
var takenInThreads: array[2, Atomic[int64]]
var lastFenced: Atomic[int64]
proc noteFenced(epoch: int64) {.nimcall, gcsafe.} =
  discard fencedCalls.fetchAdd(1)
  lastFenced.store(epoch)

let why = available()
suite "NFR-001 two cores on one database: the writer epoch":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let base = 25300 + (getCurrentProcessId() mod 80) * 8
    doAssert base + 8 < 26000            # below the ports of tschemav1 (26000 and up), trqleader (27000 and up), tldap (31000) and the kernel's own range (32768)
    var cl = startCluster(2, base, "ce" & $getCurrentProcessId())
    var c = newRq(cl.url)
    migrate(c)
    discard c.execute(%*[["CREATE TABLE IF NOT EXISTS epoch_side (x INTEGER NOT NULL)"]])

    proc side(): seq[int] =
      let r = c.query(%*[["SELECT x FROM epoch_side ORDER BY x"]])["results"][0]{"values"}
      if r != nil:
        for v in r: result.add v[0].getInt

    test "NFR-001 the epoch counts up by one each time a core takes it, and the holder is the last one":
      check c.takeEpoch("core-0") == 1
      check c.takeEpoch("core-1") == 2
      let row = c.query(%*[["SELECT epoch, holder FROM core_epoch WHERE id = 1"]])["results"][0]["values"][0]
      check row[0].getInt == 2 and row[1].getStr == "core-1"

    test "NFR-001 two cores that start at the same moment get two different numbers":
      var threads: array[2, Thread[int]]
      let port = parseInt(cl.url.rsplit(':', 1)[1])             # an int crosses to a thread; a string made here and freed there does not
      proc takeIn(arg: int) {.thread.} =
        defer: GC_fullCollect()
        var cc = newRq("http://127.0.0.1:" & $(arg div 10))
        takenInThreads[arg mod 10].store(cc.takeEpoch("core-t" & $(arg mod 10)))
      for k in 0 .. 1: createThread(threads[k], takeIn, port * 10 + k)
      joinThreads(threads)
      let a = takenInThreads[0].load
      let b = takenInThreads[1].load
      check a > 2 and b > 2 and a != b

    test "NFR-001 the new core's batch is applied and the answer has the results of its own statements only":
      var b = newRq(cl.url)
      b.setEpoch(b.takeEpoch("core-new"))
      let r = b.execute(%*[["INSERT INTO epoch_side (x) VALUES (?)", 1], ["INSERT INTO epoch_side (x) VALUES (?)", 2]], transaction = true)
      check r["results"].len == 2
      check r["results"][0]["rows_affected"].getInt == 1
      check side() == @[1, 2]
      let loose = b.execute(%*[["DELETE FROM epoch_side WHERE x = 2"]])
      check loose["results"].len == 1 and loose["results"][0]["rows_affected"].getInt == 1
      check c.query(%*[["SELECT count(*) FROM epoch_fence"]])["results"][0]["values"][0][0].getInt == 0

    test "NFR-001 the old core's batch is refused whole, whatever its form, and nothing of it is applied":
      var old = newRq(cl.url)
      old.setEpoch(old.takeEpoch("core-old"))
      var fresh = newRq(cl.url)
      fresh.setEpoch(fresh.takeEpoch("core-fresh"))          # the old one is not the holder now
      let before = side()
      setFencedHook(noteFenced)
      fencedCalls.store(0)
      expect RqFencedError: discard old.execute(%*[["INSERT INTO epoch_side (x) VALUES (?)", 10]])
      expect RqFencedError: discard old.execute(%*[["INSERT INTO epoch_side (x) VALUES (?)", 11], ["INSERT INTO epoch_side (x) VALUES (?)", 12]])
      expect RqFencedError: discard old.execute(%*[["INSERT INTO epoch_side (x) VALUES (?)", 13], ["INSERT INTO epoch_side (x) VALUES (?)", 14]], transaction = true)
      check side() == before
      check fencedCalls.load == 3
      check lastFenced.load == old.epoch
      # an error that is not the fence is not taken for it
      expect RqError: discard fresh.execute(%*[["INSERT INTO no_such_table (x) VALUES (1)"]])
      check fencedCalls.load == 3
      setFencedHook(nil)

    test "NFR-001 a refused call is an error that is not sent again: it came back at once":
      var old = newRq(cl.url)
      old.setEpoch(old.takeEpoch("core-old2"))
      var fresh = newRq(cl.url)
      fresh.setEpoch(fresh.takeEpoch("core-fresh2"))
      let t0 = rqStats()
      expect RqFencedError: discard old.execute(%*[["INSERT INTO epoch_side (x) VALUES (?)", 20]])
      let t1 = rqStats()
      check t1.retries == t0.retries
      check t1.refused == t0.refused + 1

    test "NFR-001 a read of the core that was fenced still works, and the check of the epoch says which core holds it":
      var old = newRq(cl.url)
      let mine = old.takeEpoch("core-old3")
      var fresh = newRq(cl.url)
      let theirs = fresh.takeEpoch("core-fresh3")
      check old.query(%*[["SELECT count(*) FROM epoch_side"]])["results"][0]["values"].len == 1
      check not old.epochIsCurrent(mine)
      check fresh.epochIsCurrent(theirs)

    test "NFR-001 a core with no epoch sends its batches as they are (the tests, the tools), and the epoch of the process is the default of a client":
      var plain = newRq(cl.url)
      let r = plain.execute(%*[["INSERT INTO epoch_side (x) VALUES (?)", 30]])
      check r["results"].len == 1
      let held = c.takeEpoch("core-process")
      setProcessEpoch(held)
      var viaProcess = newRq(cl.url)
      check viaProcess.execute(%*[["INSERT INTO epoch_side (x) VALUES (?)", 31]])["results"].len == 1
      discard c.takeEpoch("core-takes-over")                  # the process's epoch is old now
      expect RqFencedError: discard viaProcess.execute(%*[["INSERT INTO epoch_side (x) VALUES (?)", 32]])
      check 32 notin side()
      setProcessEpoch(0)

    close(cl)
