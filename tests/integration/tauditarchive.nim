## docs/database.md, 12.4 step M8 item 4, 5.8: the archive of the audit (core/auditarchive.nim), against a real rqlite and a store in memory. Events a week short of their term are written as segments of the
## chain, each with an anchor; the term deletes what is older than 90 days, with a copy or without one, and says which. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, tables, strutils, times, sequtils]
import common/[rqlite, storagebackend]
import core/[schema, audit, auditarchive, objectstore]

type MemStore = ref object of ObjectBackend
  objects: Table[string, string]
  down: bool                               # the store does not answer
  garble: bool                             # a read gives other bytes than were put

method putObject(b: MemStore; key, data: string): Outcome =
  if b.down: return fail("connection refused", retry = true)
  b.objects[key] = data
  done()
method objectSize(b: MemStore; key: string): tuple[res: Outcome, size: int64] =
  if b.down: return (fail("connection refused", retry = true), -1'i64)
  if key notin b.objects: return (fail("no such object"), -1'i64)
  (done(), int64(b.objects[key].len))
method readRange(b: MemStore; key: string; offset, length: int64): tuple[res: Outcome, data: string] =
  if b.down: return (fail("connection refused", retry = true), "")
  if key notin b.objects: return (fail("no such object"), "")
  var d = b.objects[key][int(offset) ..< int(min(offset + length, int64(b.objects[key].len)))]
  if b.garble and d.len > 0: d[d.len div 2] = char(ord(d[d.len div 2]) xor 1)
  (done(), d)
method deleteObject(b: MemStore; key: string): Outcome =
  if key notin b.objects: return fail("no such object")
  b.objects.del key
  done()

let url = getEnv("CINIM_RQLITE_URL")

suite "docs/database.md 5.8 the archive of the audit":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let day = 86400'i64
    let now = getTime().toUnix()
    proc newStore(): MemStore = MemStore(objects: initTable[string, string]())
    proc one(q: string; args: varargs[JsonNode, `%`]): JsonNode =
      var st = newJArray()
      st.add %q
      for a in args: st.add a
      let v = c.query(%*[st])["results"][0]{"values"}
      if v == nil or v.len == 0: newJNull() else: v[0]
    proc clean() =
      discard c.execute(%*[["DELETE FROM audit_anchors"], ["DELETE FROM audit_events"]])
    proc events(first, n: int; ageDays: int; prevHash = ""): string =
      ## `n` events of the chain from seq `first`, each `ageDays` old (a minute apart); the hash of the last one
      var prev = prevHash
      for i in 0 ..< n:
        let seq = first + i
        let at = (now - ageDays * day) * 1000 + i * 60000
        let h = chainHash(prev, seq, eventCanonical(at, "", "user:ann", "member.set", "bob-" & $seq, "ok", "d", "", "", ""))
        discard c.execute(%*[["INSERT INTO audit_events (seq, at, tenant_id, actor, action, resource, outcome, detail, before, after, ip, prev_hash, hash) VALUES (?, ?, '', 'user:ann', 'member.set', ?, 'ok', 'd', '', '', '', ?, ?)",
                               seq, at, "bob-" & $seq, prev, h]])
        prev = h
      prev
    proc anchors(): JsonNode =
      let v = c.query(%*[["SELECT from_seq, to_seq, events, exported_at > 0 FROM audit_anchors ORDER BY to_seq"]])["results"][0]{"values"}
      if v == nil: newJArray() else: v
    proc pass(be: MemStore; limit = 5; maxEvents = 2000): PassReport = c.archiveAudit(fixedStoreSet(be), now, limit, maxEvents)
    proc ss(be: MemStore): StoreSet = fixedStoreSet(be)

    test "the events a week short of their term are written as one segment with its anchor, the younger ones are not, and the archive checks":
      clean()
      let be = newStore()
      let head = events(1, 5, ageDays = 85)
      discard events(6, 3, ageDays = 2, prevHash = head)
      let rep = pass(be)
      check rep.written == 1 and rep.failed == 0 and rep.broken == 0 and not rep.noStore
      check be.objects.len == 1 and segmentKey(1, 5) in be.objects
      check anchors() == %*[[1, 5, 5, 1]]
      check one("SELECT head_hash, store, key, sha256 FROM audit_anchors")[0].getStr == head
      check one("SELECT key FROM audit_anchors")[0].getStr == segmentKey(1, 5) and one("SELECT sha256 FROM audit_anchors")[0].getStr.len == 64
      let rep2 = c.verifyArchive(ss(be))
      check rep2.ok and rep2.verified and rep2.segments.len == 1 and rep2.segments[0].ok and rep2.archivedUpTo == 5
    test "a second pass writes only what is new, and the segments follow one another: the first event of the next one has the head of the one before":
      clean()
      let be = newStore()
      let h1 = events(1, 4, ageDays = 86)
      check pass(be).written == 1
      discard events(5, 3, ageDays = 85, prevHash = h1)
      check pass(be).written == 1
      check pass(be).written == 0                                  # nothing is due
      check anchors() == %*[[1, 4, 4, 1], [5, 7, 3, 1]]
      check be.objects.len == 2
      let rep = c.verifyArchive(ss(be))
      check rep.ok and rep.archivedUpTo == 7
    test "a segment holds at most the number of events asked, and a pass writes at most `limit` objects; the next pass goes on":
      clean()
      let be = newStore()
      discard events(1, 7, ageDays = 85)
      let first = pass(be, limit = 2, maxEvents = 3)
      check first.written == 2 and anchors() == %*[[1, 3, 3, 1], [4, 6, 3, 1]]
      let second = pass(be, limit = 2, maxEvents = 3)
      check second.written == 1 and anchors()[2] == %*[7, 7, 1, 1]
      check c.verifyArchive(ss(be)).ok
    test "the time of the chain decides where a segment ends: an event that is not due ends it, whatever the later ones say":
      clean()
      let be = newStore()
      let h = events(1, 2, ageDays = 85)
      let h2 = events(3, 1, ageDays = 1, prevHash = h)            # the clock went back: a recent event
      discard events(4, 2, ageDays = 85, prevHash = h2)           # older ones after it
      check pass(be).written == 1 and anchors() == %*[[1, 2, 2, 1]]
      check pass(be).written == 0
      check c.verifyArchive(ss(be)).ok
    test "a store that does not answer writes nothing and leaves the events; when it answers again the next pass writes them":
      clean()
      let be = newStore()
      discard events(1, 3, ageDays = 85)
      be.down = true
      let rep = pass(be)
      check rep.failed == 1 and rep.written == 0 and anchors().len == 0
      check one("SELECT count(*) FROM audit_events")[0].getInt == 3
      be.down = false
      check pass(be).written == 1 and anchors().len == 1
    test "an object that does not read back as it was written is not anchored":
      clean()
      let be = newStore()
      discard events(1, 3, ageDays = 85)
      be.garble = true
      check pass(be).failed == 1 and anchors().len == 0
    test "a chain that does not check is not written: the events are the evidence, and the pass counts it":
      clean()
      let be = newStore()
      discard events(1, 4, ageDays = 85)
      discard c.execute(%*[["UPDATE audit_events SET actor = 'user:eve' WHERE seq = 3"]])
      let rep = pass(be)
      check rep.broken == 1 and rep.written == 0 and be.objects.len == 0 and anchors().len == 0
      check "cinim_audit_chain_broken_total" in auditArchiveMetrics(0)
    test "a segment that does not follow the head of the one before it is not written":
      clean()
      let be = newStore()
      let h = events(1, 2, ageDays = 85)
      check pass(be).written == 1
      discard events(3, 2, ageDays = 85, prevHash = "not the head")
      let rep = pass(be)
      check rep.broken == 1 and anchors().len == 1
    test "a shard with no store for the audit says so and writes nothing":
      clean()
      discard events(1, 3, ageDays = 85)
      let rep = c.archiveAudit(newStoreSet(), now)
      check rep.noStore and rep.written == 0 and anchors().len == 0
    test "the archive is read back and checked: a damaged object, an object that is gone and a hole between segments are told":
      clean()
      let be = newStore()
      let h1 = events(1, 3, ageDays = 86)
      check pass(be).written == 1
      let h2 = events(4, 3, ageDays = 85, prevHash = h1)
      check pass(be).written == 1
      discard events(7, 2, ageDays = 84, prevHash = h2)
      check pass(be).written == 1
      check c.verifyArchive(ss(be)).ok
      be.garble = true
      let bad = c.verifyArchive(ss(be))
      check not bad.ok and bad.segments.allIt("damaged" in it.problem or "does not unpack" in it.problem or "cut short" in it.problem or "not JSON" in it.problem or "does not say" in it.problem)
      be.garble = false
      be.objects.del segmentKey(4, 6)
      let gone = c.verifyArchive(ss(be))
      check not gone.ok and gone.segments[1].problem.startsWith("the segment could not be read") and gone.segments[0].ok and gone.segments[2].ok
      let listed = c.verifyArchive(ss(be), verify = false)          # listing touches no object
      check listed.ok and not listed.verified and listed.segments.len == 3
      discard c.execute(%*[["DELETE FROM audit_anchors WHERE to_seq = 6"]])
      be.objects[segmentKey(4, 6)] = "x"
      let hole = c.verifyArchive(ss(be), verify = false)
      check not hole.ok and "events 4 to 6 are in no segment" in hole.segments[1].problem
    test "the term deletes what is older than 90 days, and counts the events that go with no exported copy, so that nothing goes in silence":
      clean()
      let be = newStore()
      let h = events(1, 3, ageDays = 95)
      check pass(be).written == 1                                   # these three have a copy
      discard events(4, 2, ageDays = 94, prevHash = h)               # these two have none
      discard events(6, 2, ageDays = 3, prevHash = one("SELECT hash FROM audit_events WHERE seq = 5")[0].getStr)
      c.pruneAudit(now)
      check one("SELECT count(*), min(seq) FROM audit_events") == %*[2, 6]
      check "cinim_audit_pruned_unarchived_total 2" in auditArchiveMetrics(0)
      let again = c.verifyArchive(ss(be), verify = false)
      check again.ok                                                  # the oldest event that is left is not next to the last segment, which is not a fault: the term took the ones between
    test "an event with a copy that the term deletes is not counted as lost; with nothing due the term writes nothing":
      clean()
      let be = newStore()
      discard events(1, 3, ageDays = 95)
      check pass(be).written == 1
      let before = auditArchiveMetrics(0)
      c.pruneAudit(now)
      check one("SELECT count(*) FROM audit_events")[0].getInt == 0 and auditArchiveMetrics(0) == before
      c.pruneAudit(now)                                               # nothing left: no write, no count
      check auditArchiveMetrics(0) == before
    test "the alert counts the events that are a day late for their archive, and not the ones that are on time":
      clean()
      let be = newStore()
      let h = events(1, 3, ageDays = 85)                              # due since 2 days
      discard events(4, 2, ageDays = 83, prevHash = h)                # due now, not late
      discard events(6, 1, ageDays = 10, prevHash = one("SELECT hash FROM audit_events WHERE seq = 5")[0].getStr)
      check c.overdueEvents(now) == 3
      check pass(be).written == 1
      check c.overdueEvents(now) == 0
    clean()
