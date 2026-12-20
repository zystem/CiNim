## The audit of security-relevant events (IAM-001, D-52): who did what to whom, and how it ended. A row per event in `audit_events`, chained by hashes (docs/database.md, 5.8; AUD-002):
## logins (the right password, the wrong one, a refusal because of too many wrong ones), the making and deleting of users, the change of a password, the making, revoking and rotation
## of API tokens, a request refused to a role (`access.denied`), and the cancel and retry of a run. `hash` is the SHA-256 of `prev_hash`, the `seq` and the canonical JSON of the other
## fields; the core is the one writer and keeps the head of the chain in memory. The wrong passwords that the limit on logins counts are in the memory of the core (`loginthrottle.nim`),
## not in these rows. A row never holds a password, a token or a hash. Rows older than the retention (90 days) are deleted by the watchdog's pass.
## Recording never fails a request: an audit that cannot be written is said once to stderr.
import std/[json, strutils, locks]
import crunchy
import ../common/rqlite
import apiauth, loginthrottle, auditexport

const
  auditRetention* = 90 * 86400'i64
  loginMaxFailures* = 5                  ## wrong passwords for one name within `loginWindow` seconds, and the next attempt is refused until the oldest has aged out
  loginWindow* = 300'i64
  loginAddrMax* = 20                     ## D-97: wrong passwords from one address within `loginWindow` seconds (all names together)
  loginGlobalMax* = 100                  ## wrong passwords for all names within a minute: somebody is trying many names, nobody may log in until it calms down
  loginGlobalWindow* = 60'i64
  maxDetail = 300
  maxChange = 16384                      ## the old or the new value of a variable (VAR-006): a value is at most 8 KiB

func actorOf*(p: Principal): string =
  ## who is acting: a user by name, the operator's token, another token by its id
  if p.limited: "token:" & p.id                      # D-99: a token with a subset of permissions acts as itself, though it stands for a user
  elif p.user.len > 0: "user:" & p.user
  elif p.operator: "operator"
  elif p.id.len > 0: "token:" & p.id
  else: "open"

func clip(s: string; n: int): string = (if s.len > n: s[0 ..< n] else: s)

var
  chainLock: Lock
  headSeq {.guard: chainLock.}: int64          ## the seq of the newest record, 0 when there is none
  headHash {.guard: chainLock.}: string        ## its hash
  headKnown {.guard: chainLock.}: bool         ## false until the newest record has been read, and after a write that failed (another writer may have been first)
initLock(chainLock)

proc chainHash*(prevHash: string; seq: int64; canonical: string): string =
  toHex(sha256(prevHash & "\n" & $seq & "\n" & canonical)).toLowerAscii

func eventCanonical*(at: int64; tenant, actor, action, resource, outcome, detail, before, after, ip: string): string =
  ## the text a hash of the chain is made over: the fields of a record, in this order (docs/database.md, section 5.8)
  $(%*{"at": at, "tenant_id": tenant, "actor": actor, "action": action, "resource": resource, "outcome": outcome, "detail": detail, "before": before, "after": after, "ip": ip})

type ChainReport* = object
  ok*: bool
  checked*: int
  firstSeq*, lastSeq*: int64
  problem*: string

proc verifyChain*(c: var RqClient): ChainReport =
  ## Reads the whole table of events in the order of `seq` and works every hash out again: a record's `prev_hash` is the hash of the one before, its `hash` is the one its fields give, and no `seq` is
  ## missing. The oldest record that is kept (the events older than the term are deleted, `prune`) is taken as it stands, unless it is the first of all (seq 1: its `prev_hash` is empty). Used on a
  ## database that was restored from a backup (core/restoredrill.nim) and by whoever asks the chain (AUD-005).
  var after = -1'i64
  var prevSeq = 0'i64
  var prevHash = ""
  var first = true
  var checked = 0
  var firstSeq, lastSeq = 0'i64
  while true:
    let v = c.query(%*[["SELECT seq, at, tenant_id, actor, action, resource, outcome, detail, before, after, ip, prev_hash, hash FROM audit_events WHERE seq > ? ORDER BY seq LIMIT 1000", after]])["results"][0]{"values"}
    if v == nil or v.len == 0: break
    for r in v:
      let seq = r[0].getBiggestInt
      if first:
        if seq == 1 and r[11].getStr.len != 0: return ChainReport(problem: "record 1 has a prev_hash", checked: checked, firstSeq: seq, lastSeq: seq)
        firstSeq = seq
        first = false
      else:
        if seq != prevSeq + 1: return ChainReport(problem: "the records jump from " & $prevSeq & " to " & $seq, checked: checked, firstSeq: firstSeq, lastSeq: prevSeq)
        if r[11].getStr != prevHash: return ChainReport(problem: "record " & $seq & " does not follow the hash of record " & $prevSeq, checked: checked, firstSeq: firstSeq, lastSeq: prevSeq)
      let canonical = eventCanonical(r[1].getBiggestInt, r[2].getStr, r[3].getStr, r[4].getStr, r[5].getStr, r[6].getStr, r[7].getStr, r[8].getStr, r[9].getStr, r[10].getStr)
      if chainHash(r[11].getStr, seq, canonical) != r[12].getStr:
        return ChainReport(problem: "the hash of record " & $seq & " is not the one its fields give", checked: checked, firstSeq: firstSeq, lastSeq: prevSeq)
      prevSeq = seq
      prevHash = r[12].getStr
      after = seq
      inc checked
      lastSeq = seq
  ChainReport(ok: true, checked: checked, firstSeq: firstSeq, lastSeq: lastSeq)

proc record*(c: var RqClient; now: int64; actor, action, target, outcome: string; detail = ""; before = ""; after = "") =
  ## `outcome` is `ok`, `failed`, `denied` or `throttled`. `before` and `after` are the old and the new value of a variable, or their digests (VAR-006, core/varaudit.nim)
  if action == "login" and outcome == "failed":
    var address = ""
    let at = detail.find("addr=")
    if at >= 0:
      var e = at + 5
      while e < detail.len and detail[e] notin {' ', ',', ';'}: inc e
      address = detail[at + 5 ..< e]
    noteFailure(now, clip(target, 200), address)
  try:
    withLock chainLock:
      if not headKnown:
        let v = c.query(%*[["SELECT seq, hash FROM audit_events ORDER BY seq DESC LIMIT 1"]])["results"][0]{"values"}
        if v != nil and v.len > 0:
          headSeq = v[0][0].getBiggestInt
          headHash = v[0][1].getStr
        else:
          headSeq = 0
          headHash = ""
        headKnown = true
      let seq = headSeq + 1
      let canonical = eventCanonical(now * 1000, "", clip(actor, 100), clip(action, 60), clip(target, 200), outcome, clip(detail, maxDetail), clip(before, maxChange), clip(after, maxChange), "")
      let h = chainHash(headHash, seq, canonical)
      try:
        # the event and its row of the outbox (the topic `audit_export`, docs/database.md 5.7) are one transaction: a kill between the two leaves both or neither
        let line = eventJson(seq, now, clip(actor, 100), clip(action, 60), clip(target, 200), outcome, clip(detail, maxDetail), before.len > 0 or after.len > 0)
        discard c.execute(%*[["INSERT INTO audit_events (seq, at, tenant_id, actor, action, resource, outcome, detail, before, after, ip, prev_hash, hash) VALUES (?, ?, '', ?, ?, ?, ?, ?, ?, ?, '', ?, ?)",
                              seq, now * 1000, clip(actor, 100), clip(action, 60), clip(target, 200), outcome, clip(detail, maxDetail), clip(before, maxChange), clip(after, maxChange), headHash, h],
                             ["INSERT INTO outbox (tenant_id, topic, key, payload, created_at) VALUES ('', 'audit_export', ?, ?, ?)", h, line, now * 1000]], transaction = true)
        headSeq = seq
        headHash = h
      except CatchableError:
        headKnown = false                 # the write may have been applied, or another writer was first: look at the newest record again next time
        raise
  except CatchableError as e:
    stderr.writeLine "core: the audit could not be written: " & e.msg

proc list*(c: var RqClient; limit: int; actor = ""; action = ""; target = ""): JsonNode =
  ## the newest first
  var where = ""
  var args: seq[JsonNode]
  for (col, v) in [("actor", actor), ("action", action), ("resource", target)]:
    if v.len > 0:
      where.add (if where.len == 0: " WHERE " else: " AND ") & col & " = ?"
      args.add %v
  var stmt = %*["SELECT seq, at, actor, action, resource, outcome, detail, before, after FROM audit_events" & where & " ORDER BY seq DESC LIMIT ?"]
  for a in args: stmt.add a
  stmt.add %max(1, min(limit, 1000))
  result = newJArray()
  let vals = c.query(%*[stmt])["results"][0]{"values"}
  if vals != nil:
    for v in vals:
      var e = %*{"id": v[0].getBiggestInt, "at": v[1].getBiggestInt div 1000, "actor": v[2].getStr, "action": v[3].getStr, "target": v[4].getStr, "outcome": v[5].getStr,
                 "detail": v[6].getStr}
      if v[7].getStr.len > 0: e["before"] = v[7]
      if v[8].getStr.len > 0: e["after"] = v[8]
      result.add e

proc prune*(c: var RqClient; now: int64) =
  ## Deletes the events older than the term. It reads first and writes only when there is something to delete: a write that deletes nothing is still an entry of the Raft log (and this is asked every minute).
  let due = c.query(%*[["SELECT EXISTS (SELECT 1 FROM audit_events WHERE at < ?)", (now - auditRetention) * 1000]])["results"][0]{"values"}
  if due == nil or due.len == 0 or due[0][0].getInt == 0: return
  discard c.execute(%*[["DELETE FROM audit_events WHERE at < ?", (now - auditRetention) * 1000]])

func loginBlocked*(nameFailures, allFailures: int): bool =
  nameFailures >= loginMaxFailures or allFailures >= loginGlobalMax

proc loginFailures*(c: var RqClient; name: string; since: int64): tuple[count: int, oldest: int64] =
  ## the wrong passwords for this name since `since`, and when the oldest was (counted in the memory of the core; `c` stays for the callers)
  failuresOfName(clip(name, 200), since)

proc loginFailuresAll*(c: var RqClient; since: int64): int =
  failuresAll(since)

func validAddress*(a: string): bool =
  ## an IPv4 or IPv6 address as text (digits, hex digits, dots, colons, a %zone is not taken), at most 45 characters: what a proxy puts in a header, checked before it is kept or looked up
  if a.len < 2 or a.len > 45 or not (a.contains('.') or a.contains(':')): return false
  for ch in a:
    if ch notin {'0' .. '9', 'a' .. 'f', 'A' .. 'F', '.', ':'}: return false
  true

func clientAddressOf*(headerValue: string): string =
  ## D-97: the address in the header the shard names (`CINIM_CLIENT_ADDR_HEADER`, set by the proxy in front, which overwrites what a client sends); a list takes its first, one that is not an address is none
  let first = headerValue.split(',')[0].strip
  if validAddress(first): first else: ""

proc loginFailuresFrom*(c: var RqClient; address: string; since: int64): tuple[count: int, oldest: int64] =
  ## the wrong passwords from this address since `since`
  failuresOfAddress(address, since)

proc loginRetryAfter*(c: var RqClient; name: string; now: int64; address = ""): tuple[blocked: bool, seconds: int] =
  ## whether a login of this name (or from this address) is refused now, and for how long (at least a second)
  let n = c.loginFailures(name, now - loginWindow)
  let a = c.loginFailuresFrom(address, now - loginWindow)
  let all = c.loginFailuresAll(now - loginGlobalWindow)
  if not loginBlocked(n.count, all) and a.count < loginAddrMax: return (false, 0)
  let byName = if n.count >= loginMaxFailures: int(n.oldest + loginWindow - now) else: 0
  let byAddr = if a.count >= loginAddrMax: int(a.oldest + loginWindow - now) else: 0
  let byAll = if all >= loginGlobalMax: int(loginGlobalWindow) else: 0
  (true, max(1, max(byName, max(byAddr, byAll))))
