## NFR-001: the locks of jobs (core/joblocks.nim) when rqlite's forwarding does to a call what a cluster can do to one that is forwarded to a leader: applies it twice, or loses the
## answer of one that was applied (tests/support/rqrelay.nim makes it on purpose; the owner's rule of 2026-12-09). Before, a level of a hold was `depth - 1` and a call done twice
## let go of a lock that a job inside a job still held: two jobs in the stand at once. Now the depth is what the run's journal says, so the same call again changes nothing.
## Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils, times]
import common/rqlite
import core/[schema, scheduler, joblocks, journaldb]
import ../support/rqrelay

let url = getEnv("CINIM_RQLITE_URL")

suite "NFR-001 locks of jobs under what rqlite's forwarding does to a call":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)                    # reads and the plain setup: straight to rqlite
    migrate(c)
    let profile = c.seedDefaultProfile("cinim-default-ns")
    let port = 21000 + getCurrentProcessId() mod 1000          # below the kernel's own range (32768); asked for free by startRelay
    startRelay(port, url)
    var r = newRq("http://127.0.0.1:" & $port)                 # the calls under test: through the relay
    let co = Core(rqliteUrl: url, profileId: profile, namespace: "cinim-default-ns")
    let sfx = newId()[^8 .. ^1]
    var n = 0
    proc lockName(): string =
      inc n
      "relay-" & sfx & "-" & $n
    proc newRun(): string = co.createRun("return 1", "t1", profile)
    proc now(): int64 = getTime().toUnix()
    proc held(name: string): tuple[run: string, depth: int] =
      let v = c.query(%*[["SELECT run_id, depth FROM run_locks WHERE profile_id = ? AND name = ?", profile, name]])["results"][0]{"values"}
      if v != nil and v.len > 0: (v[0][0].getStr, v[0][1].getInt) else: ("", 0)
    proc waiters(name: string): int =
      c.query(%*[["SELECT count(*) FROM lock_waiters WHERE name = ?", name]])["results"][0]["values"][0][0].getInt
    proc records(run: string): seq[string] =
      for x in c.readRows(run): result.add x.key & ":" & x.kind
    proc fails(body: proc()): bool =
      ## did the call end with an error from rqlite (a call that was done may end so: the answer was lost, or the second of two was refused)
      try: body()
      except RqError: return true

    test "NFR-001 the control: with nothing changed a lock goes down level by level, to the waiter at the last":
      setRelay(url, rmPass)
      let l = lockName()
      let a = newRun()
      let b = newRun()
      check r.acquire(a, profile, l, "lock#0", l, now())
      check r.acquire(a, profile, l, "lock#1", l, now())
      check not r.acquire(b, profile, l, "lock#0", l, now())
      r.release(a, profile, l, "unlock#0", now())
      check held(l) == (a, 1)
      r.release(a, profile, l, "unlock#1", now())
      check held(l) == (b, 1) and waiters(l) == 0
      check records(a) == @["lock#0:lock", "lock#1:lock", "unlock#0:unlock", "unlock#1:unlock"]
      check records(b) == @["lock#0:lock"]

    test "NFR-001 a level let go of that is done twice is one level: the lock stays with the run that still holds a level, and nobody gets it":
      let l = lockName()
      let a = newRun()
      let b = newRun()
      check c.acquire(a, profile, l, "lock#0", l, now())
      check c.acquire(a, profile, l, "lock#1", l, now())
      check not c.acquire(b, profile, l, "lock#0", l, now())
      setRelay(url, rmTwice, "UPDATE run_locks SET depth")
      r.release(a, profile, l, "unlock#0", now())
      check matchedCount() >= 1
      check held(l) == (a, 1)
      check waiters(l) == 1
      check c.holderOf(profile, l) == a

    test "NFR-001 a level taken that is done twice is one level: the next release lets the lock go":
      let l = lockName()
      let a = newRun()
      check c.acquire(a, profile, l, "lock#0", l, now())
      setRelay(url, rmTwice, "UPDATE run_locks SET depth")
      check r.acquire(a, profile, l, "lock#1", l, now())
      check matchedCount() >= 1
      check held(l) == (a, 2)
      setRelay(url, rmPass)
      r.release(a, profile, l, "unlock#0", now())
      check held(l) == (a, 1)
      r.release(a, profile, l, "unlock#1", now())
      check held(l) == ("", 0)

    test "NFR-001 an answer lost after a level was let go: the error, and the same call again, make it one level":
      let l = lockName()
      let a = newRun()
      let b = newRun()
      check c.acquire(a, profile, l, "lock#0", l, now())
      check c.acquire(a, profile, l, "lock#1", l, now())
      check not c.acquire(b, profile, l, "lock#0", l, now())
      setRelay(url, rmLostAnswer, "UPDATE run_locks SET depth")
      check fails(proc() = r.release(a, profile, l, "unlock#0", now()))
      check matchedCount() >= 1
      setRelay(url, rmPass)
      r.release(a, profile, l, "unlock#0", now())              # the executor sends the call again
      check held(l) == (a, 1)
      check waiters(l) == 1
      check records(a) == @["lock#0:lock", "lock#1:lock", "unlock#0:unlock"]

    test "NFR-001 the record of an unlock that rqlite applied twice is one record, and the call answers that it is done":
      let l = lockName()
      let a = newRun()
      check c.acquire(a, profile, l, "lock#0", l, now())
      check c.acquire(a, profile, l, "lock#1", l, now())
      setRelay(url, rmTwice, " INTO run_journal (")
      r.release(a, profile, l, "unlock#0", now())              # the second of the two is refused by rqlite: the record is there, so the call is done
      check matchedCount() >= 1
      check held(l) == (a, 1)
      check records(a) == @["lock#0:lock", "lock#1:lock", "unlock#0:unlock"]

    test "NFR-001 a lock that is free goes to the run once when the claim is done twice, with its one record":
      let l = lockName()
      let a = newRun()
      setRelay(url, rmTwice, "INSERT OR IGNORE INTO run_locks")
      check r.acquire(a, profile, l, "lock#0", l, now())
      check matchedCount() >= 1
      check held(l) == (a, 1)
      check waiters(l) == 0
      check records(a) == @["lock#0:lock"]

    test "NFR-001 the hand-over that is done twice still gives the waiter its record and takes it off the list":
      let l = lockName()
      let a = newRun()
      let b = newRun()
      check c.acquire(a, profile, l, "lock#0", l, now())
      check not c.acquire(b, profile, l, "lock#0", l, now())
      setRelay(url, rmTwice, "INSERT OR IGNORE INTO run_locks")
      r.release(a, profile, l, "unlock#0", now())
      check matchedCount() >= 1
      check held(l) == (b, 1)
      check waiters(l) == 0
      check records(b) == @["lock#0:lock"]

    test "NFR-001 the last level let go of with the answer lost: the call again hands the lock over once":
      let l = lockName()
      let a = newRun()
      let b = newRun()
      check c.acquire(a, profile, l, "lock#0", l, now())
      check not c.acquire(b, profile, l, "lock#0", l, now())
      setRelay(url, rmLostAnswer, "DELETE FROM run_locks")
      check fails(proc() = r.release(a, profile, l, "unlock#0", now()))
      setRelay(url, rmPass)
      r.release(a, profile, l, "unlock#0", now())
      check held(l) == (b, 1)
      check waiters(l) == 0
      check records(a) == @["lock#0:lock", "unlock#0:unlock"]
      check records(b) == @["lock#0:lock"]

    test "NFR-001 a lock call asked again after its answer was lost (the claim was done, the record was not) is the run's, once":
      let l = lockName()
      let a = newRun()
      setRelay(url, rmLostAnswer, "INSERT OR IGNORE INTO run_locks")
      check fails(proc() = discard r.acquire(a, profile, l, "lock#0", l, now()))
      setRelay(url, rmPass)
      check r.acquire(a, profile, l, "lock#0", l, now())
      check held(l) == (a, 1)
      check records(a) == @["lock#0:lock"]
      r.release(a, profile, l, "unlock#0", now())
      check held(l) == ("", 0)

    stopRelay()
