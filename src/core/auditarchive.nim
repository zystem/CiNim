## The archive of the audit (docs/database.md, 12.4 step M8 item 4; 5.8 "Term and check"; decided by the owner, 2026-12-20).
##
## The audit is **one chain** for the shard (`audit_events`, every event has a `prev_hash` and a `hash`; `core/audit.nim`), kept 90 days in rqlite. A week before that term (`archiveLead`) the events
## that have no copy yet are written to the store of the purpose `audit` as **segments of the chain**: an object `audit/<from>-<to>.jsonl.gz` of at most `segmentMax` events, with the range of `seq`,
## the `prev_hash` of its first event and the hash of its head. The object is deterministic (the same events give the same bytes), so a write that is repeated after a lost answer changes nothing.
## A segment is **checked before it is written** (every hash is worked out again, no `seq` is missing, and its first event follows the head of the segment before it), written, read back and compared, and
## only then is its **anchor** (`audit_anchors`: the range, the hash of the head, the store, the key, the SHA-256, the time it was exported) written. A chain that does not check is not written, and counted.
##
## **What is deleted, and when.** `pruneAudit` deletes the events older than the term, as `audit.prune` always did, whether or not they have a copy: the owner decided (2026-12-20) that where there is no store
## the audit goes after 90 days as before. The difference is that **nothing is lost in silence**: the events that go without an exported anchor are counted (`cinim_audit_pruned_unarchived_total`) and
## said in the log, and `cinim_audit_overdue_events` is the alert before it happens. The week of `archiveLead` is the time a store that does not answer has to come back.
## The segments themselves have no term: the store's own rules (object lock, lifecycle) decide how long they live.
##
## **Reading it back.** `verifyArchive` reads every segment, compares the SHA-256 with the anchor and works the hashes out again, and checks that the segments follow one another (the first event of a
## segment has the head hash of the one before) and that the head of the last one is followed by the oldest event that is still in the database.
import std/[json, strutils, atomics]
import nimgrpc/compress/gzip
import ../common/[rqlite, storagebackend]
import audit, archive, objectstore

const
  purposeAudit* = "audit"
  chainName* = "audit"
  segmentFormat* = 1
  segmentMax* = 2000                       ## events in one object
  segmentsPerPass* = 5                     ## a pass writes at most this many objects (the next pass goes on)
  archiveLead* = 7'i64 * 86400             ## events are archived this long before the term deletes them
  overdueGraceSeconds* = 86400'i64         ## an event is "overdue" for the alert when it is this late after the time it should have been archived
  maxSegmentBytes* = 256 * 1024 * 1024

type
  AuditEvent* = object
    ## a row of `audit_events`, as the object holds it
    seq*, at*: int64
    tenant*, actor*, action*, resource*, outcome*, detail*, before*, after*, ip*, prevHash*, hash*: string

  Segment* = object
    fromSeq*, toSeq*: int64
    prevHash*, headHash*: string
    events*: seq[AuditEvent]

  PassReport* = object
    written*, failed*, broken*: int       ## segments written; segments the store did not take; segments whose chain does not check
    noStore*: bool                        ## there is no store to write to (the module is not set up)

  SegmentCheck* = object
    ok*: bool
    problem*: string
    fromSeq*, toSeq*: int64
    events*: int
    store*, key*: string
    exportedAt*: int64

  ArchiveReport* = object
    ok*: bool
    verified*: bool                       ## the objects were read (`verify`), not only listed
    segments*: seq[SegmentCheck]
    problem*: string                      ## what is wrong between the segments, or between the last one and the database
    archivedUpTo*: int64                  ## the `seq` of the last event that an exported anchor covers (0: none)

var
  writtenTotal, failedTotal, brokenTotal, prunedUnarchivedTotal: Atomic[int]

func eventOf(v: JsonNode): AuditEvent =
  AuditEvent(seq: v[0].getBiggestInt, at: v[1].getBiggestInt, tenant: v[2].getStr, actor: v[3].getStr, action: v[4].getStr, resource: v[5].getStr, outcome: v[6].getStr, detail: v[7].getStr,
             before: v[8].getStr, after: v[9].getStr, ip: v[10].getStr, prevHash: v[11].getStr, hash: v[12].getStr)

const eventColumns = "seq, at, tenant_id, actor, action, resource, outcome, detail, before, after, ip, prev_hash, hash"

func segmentKey*(fromSeq, toSeq: int64): string =
  ## sorted by the range: the keys of a store come out in the order of the chain
  "audit/" & intToStr(int(fromSeq), 12) & "-" & intToStr(int(toSeq), 12) & ".jsonl.gz"

func archiveBefore*(now: int64): int64 =
  ## the time (milliseconds) before which an event is archived: a week short of the term
  (now - auditRetention + archiveLead) * 1000

proc checkEvents*(events: seq[AuditEvent]; prevHash: string): tuple[ok: bool, problem: string] =
  ## the hashes of events that follow one another, worked out again: each `prev_hash` is the hash of the one before (the first one's is `prevHash`), each hash is the one its fields give, no `seq` is missing
  var prev = prevHash
  var prevSeq = -1'i64
  for e in events:
    if prevSeq >= 0 and e.seq != prevSeq + 1: return (false, "the events jump from " & $prevSeq & " to " & $e.seq)
    if e.prevHash != prev: return (false, "event " & $e.seq & " does not follow the hash of the one before it")
    if chainHash(e.prevHash, e.seq, eventCanonical(e.at, e.tenant, e.actor, e.action, e.resource, e.outcome, e.detail, e.before, e.after, e.ip)) != e.hash:
      return (false, "the hash of event " & $e.seq & " is not the one its fields give")
    prev = e.hash
    prevSeq = e.seq
  (true, "")

func eventJsonRow(e: AuditEvent): JsonNode =
  %*{"seq": e.seq, "at": e.at, "tenant_id": e.tenant, "actor": e.actor, "action": e.action, "resource": e.resource, "outcome": e.outcome, "detail": e.detail, "before": e.before,
     "after": e.after, "ip": e.ip, "prev_hash": e.prevHash, "hash": e.hash}

proc encodeSegment*(events: seq[AuditEvent]): tuple[data: string, header: JsonNode] =
  ## the object: a header line, a line for each event, an end line that says how many lines came before it. Deterministic.
  doAssert events.len > 0
  let header = %*{"format": segmentFormat, "chain": chainName, "from_seq": events[0].seq, "to_seq": events[^1].seq, "events": events.len, "prev_hash": events[0].prevHash, "head_hash": events[^1].hash}
  var lines = @[$header]
  for e in events: lines.add $eventJsonRow(e)
  lines.add $(%*{"end": true, "lines": lines.len})
  let raw = lines.join("\n") & "\n"
  let packed = gzipCompress(raw.toOpenArrayByte(0, raw.high))
  var data = newString(packed.len)
  if packed.len > 0: copyMem(addr data[0], unsafeAddr packed[0], packed.len)
  (data, header)

proc decodeSegment*(data: string): tuple[seg: Segment, problem: string] =
  ## the object read back: unpacked, the header and the end line checked against the lines. The hashes are checked by `checkEvents`, not here.
  var seg = Segment()                                  # a local: `result` is not written before a `return`, which loses what it held (tests/unit/tleakshapes.nim)
  var text: string
  try:
    let raw = gzipDecompress(data.toOpenArrayByte(0, data.high), 2 * maxSegmentBytes)
    text = newString(raw.len)
    if raw.len > 0: copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  except CatchableError as e:
    return (Segment(), "the segment does not unpack: " & e.msg)
  var header: JsonNode
  var ended = false
  var n = 0
  for line in text.splitLines:
    if line.len == 0: continue
    var j: JsonNode
    try: j = parseJson(line)
    except JsonParsingError: return (Segment(), "the segment has a line that is not JSON")
    if header == nil: header = j; continue
    if j{"end"}.getBool:
      ended = true
      if j{"lines"}.getInt != n + 1: return (Segment(), "the segment has " & $(n + 1) & " lines before its end and says " & $j{"lines"}.getInt)
      continue
    inc n
    seg.events.add AuditEvent(seq: j{"seq"}.getBiggestInt, at: j{"at"}.getBiggestInt, tenant: j{"tenant_id"}.getStr, actor: j{"actor"}.getStr, action: j{"action"}.getStr,
      resource: j{"resource"}.getStr, outcome: j{"outcome"}.getStr, detail: j{"detail"}.getStr, before: j{"before"}.getStr, after: j{"after"}.getStr, ip: j{"ip"}.getStr,
      prevHash: j{"prev_hash"}.getStr, hash: j{"hash"}.getStr)
  if header == nil or not ended: return (Segment(), "the segment is cut short")
  if header{"format"}.getInt != segmentFormat or header{"chain"}.getStr != chainName: return (Segment(), "the object is not a segment of the audit")
  if header{"events"}.getInt != seg.events.len: return (Segment(), "the segment holds " & $seg.events.len & " events and says " & $header{"events"}.getInt)
  seg.fromSeq = header{"from_seq"}.getBiggestInt
  seg.toSeq = header{"to_seq"}.getBiggestInt
  seg.prevHash = header{"prev_hash"}.getStr
  seg.headHash = header{"head_hash"}.getStr
  if seg.events.len == 0 or seg.events[0].seq != seg.fromSeq or seg.events[^1].seq != seg.toSeq or seg.events[^1].hash != seg.headHash or
     seg.events[0].prevHash != seg.prevHash:
    return (Segment(), "the header of the segment does not say what its events are")
  (seg, "")

# ------------------------------------------------------------------ writing

proc lastAnchor(c: var RqClient): tuple[found: bool, toSeq: int64, headHash: string] =
  let v = c.query(%*[["SELECT to_seq, head_hash FROM audit_anchors WHERE chain = ? AND exported_at > 0 ORDER BY to_seq DESC LIMIT 1", chainName]])["results"][0]{"values"}
  if v != nil and v.len > 0: (true, v[0][0].getBiggestInt, v[0][1].getStr) else: (false, 0'i64, "")

proc archiveAudit*(c: var RqClient; ss: StoreSet; now: int64; limit = segmentsPerPass; maxEvents = segmentMax): PassReport =
  ## Writes the segments that are due, oldest first, up to `limit` objects of at most `maxEvents` events. A store that does not answer ends the pass at the first segment: the events stay and the next pass tries again.
  let store = c.storeFor("", purposeAudit)
  let rb = ss.resolve(store)
  if rb.be == nil:
    result.noStore = true
    return
  let before = archiveBefore(now)
  var last = c.lastAnchor()
  for _ in 0 ..< limit:
    # the next event in the order of the chain decides: a segment is a run of events that follow one another, so it ends at the first event that is not due, whatever the clock did
    let nextAt = c.query(%*[["SELECT at FROM audit_events WHERE seq > ? ORDER BY seq LIMIT 1", last.toSeq]])["results"][0]{"values"}
    if nextAt == nil or nextAt.len == 0 or nextAt[0][0].getBiggestInt >= before: break
    let v = c.query(%*[["SELECT " & eventColumns & " FROM audit_events WHERE seq > ? ORDER BY seq LIMIT ?", last.toSeq, maxEvents]])["results"][0]{"values"}
    if v == nil or v.len == 0: break
    var events: seq[AuditEvent]
    for r in v:
      let e = eventOf(r)
      if e.at >= before: break
      events.add e
    if events.len == 0: break
    # it must follow the segment before it, and its own hashes must check: a chain that does not is the evidence and is not written over
    if last.found and events[0].prevHash != last.headHash:
      inc result.broken
      discard brokenTotal.fetchAdd(1)
      break
    let verdict = checkEvents(events, events[0].prevHash)
    if not verdict.ok:
      inc result.broken
      discard brokenTotal.fetchAdd(1)
      echo "core: audit archive: the events ", events[0].seq, " to ", events[^1].seq, " are not written, their chain does not check: ", verdict.problem
      break
    let (data, header) = encodeSegment(events)
    let key = segmentKey(events[0].seq, events[^1].seq)
    let sha = sha256Hex(data)
    let put = putWhole(rb.be, key, data)
    var ok = put.ok
    if ok:
      let size = rb.be.objectSize(key)
      ok = size.res.ok and size.size == int64(data.len)
    if ok:
      let back = readWhole(rb.be, key, maxSegmentBytes)
      ok = back.res.ok and sha256Hex(back.data) == sha
    if not ok:
      inc result.failed
      discard failedTotal.fetchAdd(1)
      break
    discard c.execute(%*[["INSERT INTO audit_anchors (chain, from_seq, to_seq, head_hash, at, exported_at, store, key, sha256, events) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) " &
      "ON CONFLICT(chain, to_seq) DO UPDATE SET from_seq = excluded.from_seq, head_hash = excluded.head_hash, exported_at = excluded.exported_at, store = excluded.store, key = excluded.key, " &
      "sha256 = excluded.sha256, events = excluded.events",
      chainName, events[0].seq, events[^1].seq, header["head_hash"].getStr, now * 1000, now * 1000, store, key, sha, events.len]])
    last = (true, events[^1].seq, events[^1].hash)
    inc result.written
    discard writtenTotal.fetchAdd(1)

proc pruneAudit*(c: var RqClient; now: int64) =
  ## The term: the events older than 90 days go, with or without a copy (see the top of the file). The ones that go with no exported anchor over them are counted and said.
  let cutoff = (now - auditRetention) * 1000
  let v = c.query(%*[["SELECT count(*), COALESCE(sum(seq > (SELECT COALESCE(max(to_seq), 0) FROM audit_anchors WHERE chain = ? AND exported_at > 0)), 0), COALESCE(min(seq), 0), COALESCE(max(seq), 0) " &
    "FROM audit_events WHERE at < ?", chainName, cutoff]])["results"][0]{"values"}
  if v == nil or v.len == 0 or v[0][0].getInt == 0: return
  let lost = v[0][1].getInt
  if lost > 0:
    discard prunedUnarchivedTotal.fetchAdd(lost)
    echo "core: audit: ", lost, " events past their term are deleted with no copy in a store (events ", v[0][2].getBiggestInt, " to ", v[0][3].getBiggestInt, "); set the store of the purpose audit (docs/archive.md)"
  c.prune(now)

# ------------------------------------------------------------------ reading

proc verifyArchive*(c: var RqClient; ss: StoreSet; verify = true): ArchiveReport =
  ## The anchors in the order of the chain. With `verify` every object is read, its SHA-256 compared with the anchor's, its hashes worked out again and its range and head compared with the anchor's.
  ## Always: the segments follow one another, and the oldest event still in the database follows the head of the last segment (when the database has an event next to it).
  result.verified = verify
  let rows = c.query(%*[["SELECT from_seq, to_seq, head_hash, exported_at, store, key, sha256, events FROM audit_anchors WHERE chain = ? ORDER BY to_seq", chainName]])["results"][0]{"values"}
  result.ok = true
  var prevHead = ""
  var prevTo = 0'i64
  var havePrev = false
  if rows != nil:
    for r in rows:
      var chk = SegmentCheck(ok: true, fromSeq: r[0].getBiggestInt, toSeq: r[1].getBiggestInt, exportedAt: r[3].getBiggestInt div 1000, store: r[4].getStr, key: r[5].getStr, events: r[7].getInt)
      let head = r[2].getStr
      if chk.exportedAt == 0:
        chk.ok = false
        chk.problem = "an anchor with no exported object"
      elif verify:
        let rb = ss.resolve(chk.store)
        if rb.be == nil:
          chk.ok = false
          chk.problem = "the store of the segment is not available (" & rb.error & ")"
        else:
          let got = readWhole(rb.be, chk.key, maxSegmentBytes)
          if not got.res.ok:
            chk.ok = false
            chk.problem = "the segment could not be read: " & got.res.error
          elif sha256Hex(got.data) != r[6].getStr:
            chk.ok = false
            chk.problem = "the SHA-256 of the segment is not the one the anchor holds: the object is damaged"
          else:
            let d = decodeSegment(got.data)
            if d.problem.len > 0:
              chk.ok = false
              chk.problem = d.problem
            elif d.seg.fromSeq != chk.fromSeq or d.seg.toSeq != chk.toSeq or d.seg.headHash != head:
              chk.ok = false
              chk.problem = "the segment is not the one the anchor names"
            else:
              let verdict = checkEvents(d.seg.events, d.seg.prevHash)
              if not verdict.ok:
                chk.ok = false
                chk.problem = verdict.problem
      if havePrev and chk.ok:
        if chk.fromSeq != prevTo + 1:
          chk.ok = false
          chk.problem = "the segment does not follow the one before it: events " & $(prevTo + 1) & " to " & $(chk.fromSeq - 1) & " are in no segment"
      if chk.exportedAt > 0 and chk.ok: result.archivedUpTo = chk.toSeq
      if not chk.ok: result.ok = false
      result.segments.add chk
      prevHead = head
      prevTo = chk.toSeq
      havePrev = true
  if havePrev:
    # the oldest event that the database still holds after the last segment must follow its head
    let nx = c.query(%*[["SELECT seq, prev_hash FROM audit_events WHERE seq > ? ORDER BY seq LIMIT 1", prevTo]])["results"][0]{"values"}
    if nx != nil and nx.len > 0 and nx[0][0].getBiggestInt == prevTo + 1 and nx[0][1].getStr != prevHead:
      result.ok = false
      result.problem = "event " & $(prevTo + 1) & " does not follow the head of the last segment"

# ------------------------------------------------------------------ the alert

proc overdueEvents*(c: var RqClient; now: int64): int =
  ## events that should have been written to a store more than a day ago and were not (the store of the audit is not set up or does not answer): the term deletes them in a week
  let last = c.lastAnchor()
  c.query(%*[["SELECT count(*) FROM audit_events WHERE seq > ? AND at < ?", last.toSeq, archiveBefore(now) - overdueGraceSeconds * 1000]], level = rlWeak)["results"][0]{"values"}[0][0].getInt

proc auditArchiveMetrics*(overdue: int): string =
  ## Prometheus text (docs/metrics.md)
  "# HELP cinim_audit_overdue_events Events of the audit that were not written to a store more than a day after they were due (alert: no store for the purpose audit, or it does not answer; the term deletes them in a week).\n" &
  "# TYPE cinim_audit_overdue_events gauge\ncinim_audit_overdue_events " & $overdue & "\n" &
  "# HELP cinim_audit_segments_written_total Segments of the audit written to the store since the core started.\n# TYPE cinim_audit_segments_written_total counter\ncinim_audit_segments_written_total " & $writtenTotal.load & "\n" &
  "# HELP cinim_audit_segments_failed_total Segments that the store did not take or that did not read back as written.\n# TYPE cinim_audit_segments_failed_total counter\ncinim_audit_segments_failed_total " & $failedTotal.load & "\n" &
  "# HELP cinim_audit_chain_broken_total Segments not written because the chain of their events does not check.\n# TYPE cinim_audit_chain_broken_total counter\ncinim_audit_chain_broken_total " & $brokenTotal.load & "\n" &
  "# HELP cinim_audit_pruned_unarchived_total Events deleted at the end of their term with no exported copy in a store since the core started.\n# TYPE cinim_audit_pruned_unarchived_total counter\ncinim_audit_pruned_unarchived_total " & $prunedUnarchivedTotal.load & "\n"
