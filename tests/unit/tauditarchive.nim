## docs/database.md, 12.4 (step M8, item 4), 5.8: the archive of the audit (`core/auditarchive.nim`). Here the part that needs no database: migration 10 on SQLite in memory, the key and the time of a segment,
## the check of a chain of events (the hashes worked out again), and the object (what is written and what is read back, and the ways it can be damaged). The whole archive, with rqlite and a store in
## memory, is tests/integration/tauditarchive.nim.
import std/[unittest, json, strutils, sequtils]
import db_connector/db_sqlite
import nimgrpc/compress/gzip
import core/[schema, schemav10, migrate, audit, auditarchive]

proc upTo(n: int): DbConn =
  result = open(":memory:", "", "", "")
  for m in migrations:
    if m.version <= n:
      for col in m.addColumns: result.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
      for st in m.statements: result.exec(sql(st))

proc chain(first, n: int; prevHash = ""; at = 1000'i64): seq[AuditEvent] =
  var prev = prevHash
  for i in 0 ..< n:
    let seq = first + i
    var e = AuditEvent(seq: seq, at: at + i, actor: "user:ann", action: "member.set", resource: "bob-" & $seq, outcome: "ok", detail: "dev", prevHash: prev)
    e.hash = chainHash(prev, seq, eventCanonical(e.at, e.tenant, e.actor, e.action, e.resource, e.outcome, e.detail, e.before, e.after, e.ip))
    prev = e.hash
    result.add e

proc pack(lines: seq[string]): string =
  let raw = lines.join("\n") & "\n"
  let p = gzipCompress(raw.toOpenArrayByte(0, raw.high))
  result = newString(p.len)
  copyMem(addr result[0], unsafeAddr p[0], p.len)

suite "docs/database.md 12.4 M8 migration 10: where the archive of the audit is":
  test "the step is number 10, and the core runs it":
    check v10.version == 10 and migrations.anyIt(it.version == 10)
  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v10.checksum == "cb1eedeb233212991ef55201c62dbb440f8a2fe4bbb50aa02f9972deb1eb5c0d"
  test "an anchor has the store, the key, the SHA-256 and the number of events of its segment, and an old one has none":
    let db = upTo(10)
    db.exec(sql"INSERT INTO audit_anchors (chain, from_seq, to_seq, head_hash, at) VALUES ('audit', 1, 5, 'h', 1)")
    check db.getValue(sql"SELECT store || '|' || key || '|' || sha256 || '|' || events FROM audit_anchors") == "|||0"
    db.exec(sql"UPDATE audit_anchors SET store = 's', key = 'audit/k', sha256 = 'x', events = 5, exported_at = 2")
    check db.getValue(sql"SELECT store || '|' || key || '|' || sha256 || '|' || events || '|' || exported_at FROM audit_anchors") == "s|audit/k|x|5|2"

suite "NFR-010 the segments of the audit: the key, the time and the check of the chain":
  test "the key of a segment sorts in the order of the chain, and names its range":
    check segmentKey(1, 2000) == "audit/000000000001-000000002000.jsonl.gz"
    check segmentKey(2, 9) < segmentKey(10, 12) and segmentKey(999, 1000) < segmentKey(1001, 1002)
  test "an event is archived a week short of its term":
    check archiveBefore(100 * 86400) == (100 * 86400 - auditRetention + archiveLead) * 1000
    check auditRetention - archiveLead == 83 * 86400
  test "events that follow one another check, from the hash that is given for the first one":
    let ev = chain(5, 4, prevHash = "anything")
    check checkEvents(ev, "anything").ok
    check not checkEvents(ev, "something else").ok
  test "a changed field, a missing event and an event that does not follow are told, each in its own words":
    var changed = chain(1, 3)
    changed[1].actor = "user:eve"
    check "hash of event 2 is not the one its fields give" in checkEvents(changed, "").problem
    var gap = chain(1, 3)
    gap.delete(1)
    check "jump from 1 to 3" in checkEvents(gap, "").problem
    var swapped = chain(1, 3)
    swapped[2].prevHash = "x"
    check "event 3 does not follow" in checkEvents(swapped, "").problem

suite "NFR-010 the object of a segment":
  test "what is written reads back as the same events, with the range and the head in its header, and the same events give the same bytes":
    let ev = chain(7, 5)
    let a = encodeSegment(ev)
    check a.data == encodeSegment(ev).data
    check a.header["from_seq"].getInt == 7 and a.header["to_seq"].getInt == 11 and a.header["events"].getInt == 5 and a.header["head_hash"].getStr == ev[^1].hash
    let d = decodeSegment(a.data)
    check d.problem == "" and d.seg.events == ev and d.seg.fromSeq == 7 and d.seg.toSeq == 11 and d.seg.headHash == ev[^1].hash and d.seg.prevHash == ev[0].prevHash
    check checkEvents(d.seg.events, d.seg.prevHash).ok
  test "an object that is cut short, that has a line that is not JSON, that counts wrong or whose header does not say its events is refused":
    let ev = chain(1, 3)
    let good = encodeSegment(ev).header
    let rows = ev.mapIt($(%*{"seq": it.seq, "at": it.at, "tenant_id": it.tenant, "actor": it.actor, "action": it.action, "resource": it.resource, "outcome": it.outcome,
                              "detail": it.detail, "before": it.before, "after": it.after, "ip": it.ip, "prev_hash": it.prevHash, "hash": it.hash}))
    check "cut short" in decodeSegment(pack(@[$good] & rows)).problem                                               # no end line
    check "not JSON" in decodeSegment(pack(@[$good, "{bad"])).problem
    check "lines before its end" in decodeSegment(pack(@[$good] & rows & @[$(%*{"end": true, "lines": 99})])).problem
    var wrongCount = good.copy
    wrongCount["events"] = %9
    check "holds 3 events and says 9" in decodeSegment(pack(@[$wrongCount] & rows & @[$(%*{"end": true, "lines": 4})])).problem
    var wrongHead = good.copy
    wrongHead["head_hash"] = %"other"
    check "does not say what its events are" in decodeSegment(pack(@[$wrongHead] & rows & @[$(%*{"end": true, "lines": 4})])).problem
    var wrongChain = good.copy
    wrongChain["chain"] = %"other"
    check "not a segment of the audit" in decodeSegment(pack(@[$wrongChain] & rows & @[$(%*{"end": true, "lines": 4})])).problem
    check "does not unpack" in decodeSegment("not gzip at all").problem
  test "the metrics have the alert and the counters":
    let m = auditArchiveMetrics(3)
    for name in ["cinim_audit_overdue_events 3", "cinim_audit_segments_written_total", "cinim_audit_segments_failed_total", "cinim_audit_chain_broken_total", "cinim_audit_pruned_unarchived_total"]:
      check name in m
