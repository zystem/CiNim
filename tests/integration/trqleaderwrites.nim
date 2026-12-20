## NFR-001, D-02, docs/database.md 12.4 step M9: the leader of rqlite is killed under the writes that `tests/integration/trqleader.nim` does not make: the ones of stage 11 (an answer to an approval,
## the second factor) and of M3 and M4 (a run that ends, its journal, its live row), and the record of the audit with its row of the outbox (M5). The owner's rule of 2026-12-09: at least one test
## kills the leader under the program's own load; `trqleader` does it for `createRun`, `appendRow` and the locks, this one for the rest.
##
## A cluster of the test's own (tests/support/rqcluster.nim: three nodes, so that two are left to elect a leader) behind tools/test/rqproxy.nim. Eight threads do what the core does, each with
## its own client, over and over; five times the leader is killed, the other two elect one, and the node is started again. Then the load stops and what is in the database is compared with what the
## calls were answered. What each thread does in a round:
## - **an approval**: a run that waits for one (`createRun` with an `ApprovalSpec`), and the answer of a person (`answerApproval`): an approval, or, one round in three, a rejection;
## - **an end**: a run, three records of its journal (`appendRow`), and `abortRun`;
## - **a recovery code, two logins at once**: the threads go in pairs, and the two threads of a pair send the same recovery code of the same person at the same moment (`checkSecondFactor`):
##   the gap that docs/database.md 6.6 had until step M8 item 5 was two logins with one code, both of whose answers are lost;
## - **the audit**: two records (`record`), whose rows of the outbox are written in the same transaction.
##
## What is required:
## - an answer that was given is one transaction with the move of the run: no run is left WAITING with an approval of enough people, or with a rejection; an answer that was acknowledged is a row;
## - a run that ended has no row in `run_live`, its `journal_tip` is the hash of its last record, and every record said to be written is there once with the chain intact;
## - a recovery code lets one login in, never two; a code that is spent has the id of a call in `used_by`, and a spent code that nobody was told about was spent by a call that raised an error;
## - the chain of the audit holds from the first record to the last, and every record has exactly one row of the outbox;
## - every call that failed raised one of the errors of a failed call to the database, nothing else; after each kill a new leader is elected and the node comes back.
## Needs Docker or rqlited (CINIM_RQLITE_BIN); does not need CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils, times, atomics, tables, sets, algorithm, httpclient, net, sequtils]
import common/[rqlite, scriptsource]
import core/[schema, scheduler, apiauth, groups, projectpolicy, approvals, loggate, logcircuit, journaldb, journalchain, mfa, audit]
import ../support/[rqcluster, testkek, eventlog]

const
  workers = 8
  rounds = 5                    ## the leader is killed so many times, each time a new one
  clientTimeout = 15.0          ## what newRq waits for an answer (src/common/rqlite.nim)
  codesPerPair = 600            ## the recovery codes of a pair of threads (they send one for each round)

type
  OpKind = enum opApprove, opReject, opAbort, opAppend, opMfa, opAudit
  Event = object
    op: OpKind
    worker: int
    ok: bool                    ## the call was answered as it should be
    run, key: string            ## the run; opMfa: the number of the code (with the person) in key
    result: string              ## what the call answered
    error: string               ## the name and message of what was raised; "" when nothing
    expected: bool              ## what was raised is one of the errors of a failed call
    detail: string              ## what was found wrong at once
    t0, t1: float

var
  url, profile, org, orgProfile, group, author, boss: string
  stopFlag: Atomic[bool]
  threads: array[workers, Thread[int]]
  arrived: array[workers, Atomic[int]]

proc classify(e: ref Exception): (string, bool) =
  let name = $e.name
  let known = e of RqError or e of RqTransportError or e of HttpRequestError or e of OSError or e of IOError or e of TimeoutError or e of ProtocolError
  (name & ": " & e.msg.splitLines()[0][0 ..< min(200, e.msg.splitLines()[0].len)], known)

proc mfaUser(pair: int): string = "pair" & $pair
proc codeText(pair, i: int): string = "ZQ" & $pair & align($i, 7, '0')       ## not six digits, so it is taken for a recovery code

proc load(w: int) {.thread.} =
  defer: GC_fullCollect()               # NFR-013: a thread that ends gives back what ORC keeps for it
  {.cast(gcsafe).}:
    var c = newRq(url)
    let co = Core(rqliteUrl: url, profileId: profile, namespace: "cinim-default-ns")
    let kek = derivedKek("trqleaderwrites")
    let pair = w div 2
    let partner = w xor 1
    var i = 0
    proc send(op: OpKind; run, key: string; t0: float; ok: bool; res, err: string; expected: bool; detail = "") =
      addEventLine $(%*{"op": ord(op), "worker": w, "ok": ok, "run": run, "key": key, "result": res, "error": err, "expected": expected, "detail": detail, "t0": t0, "t1": epochTime()})
    proc waitingRun(): string =
      co.createRun("return 1", org, orgProfile, @[], groupId = group,
                   source = Source(repository: "https://example.test/app.git", commit: "a".repeat(40), path: ".ci/pipeline.lua"),
                   actor = "user:" & author, approval = ApprovalSpec(required: 1, timeoutSeconds: 3600))
    while not stopFlag.load:
      inc i
      # an approval, or a rejection
      block:
        let reject = i mod 3 == 0
        let op = if reject: opReject else: opApprove
        var run = ""
        let t0 = epochTime()
        try: run = waitingRun()
        except Exception as e:
          let (m, known) = classify(e)
          send(op, "", "", t0, false, "", m, known)
        if run.len > 0:
          let t1 = epochTime()
          try:
            let a = c.answerApproval(run, boss, (if reject: "reject" else: "approve"), "", getTime().toUnix())
            send(op, run, "", t1, true, $a.outcome & " " & a.state, "", false)
          except Exception as e:
            let (m, known) = classify(e)
            send(op, run, "", t1, false, "", m, known)
      # an end
      block:
        var run = ""
        let t0 = epochTime()
        try: run = co.createRun("return " & $w & "." & $i, "t1", profile)
        except Exception as e:
          let (m, known) = classify(e)
          send(opAbort, "", "", t0, false, "", m, known)
        if run.len > 0:
          for j in 0 ..< 3:
            let ta = epochTime()
            try:
              let wrote = c.appendRow(run, "k" & $j, "test", "p" & $j, "")
              send(opAppend, run, "k" & $j, ta, wrote, "", "", false, (if wrote: "" else: "appendRow said the record was there already"))
            except Exception as e:
              let (m, known) = classify(e)
              send(opAppend, run, "k" & $j, ta, false, "", m, known)
          let tb = epochTime()
          try:
            let a = c.abortRun(run, getTime().toUnix())
            send(opAbort, run, "", tb, true, $a.outcome & " " & a.state, "", false)
          except Exception as e:
            let (m, known) = classify(e)
            send(opAbort, run, "", tb, false, "", m, known)
      # the same recovery code, sent by the two threads of a pair at the same moment: each waits (a moment at most) for the other
      block:
        arrived[w].store i
        let until = epochTime() + 1.5
        while arrived[partner].load < i and epochTime() < until and not stopFlag.load: sleep 1
        if i <= codesPerPair:
          let t0 = epochTime()
          try:
            let r = c.checkSecondFactor(kek, mfaUser(pair), codeText(pair, i), getTime().toUnix())
            send(opMfa, "", $pair & ":" & $i, t0, true, $r, "", false)
          except Exception as e:
            let (m, known) = classify(e)
            send(opMfa, "", $pair & ":" & $i, t0, false, "", m, known)
      # the audit
      for j in 0 ..< 2:
        let target = "w" & $w & "-" & $i & "-" & $j
        let t0 = epochTime()
        c.record(getTime().toUnix(), "user:trqleader", "test.write", target, "ok")            # it does not raise: a failed write is told on stderr and the head is read again
        send(opAudit, "", target, t0, true, "", "", false)
      sleep 20

let why = available()
suite "NFR-001 the leader of rqlite is killed under the writes of approvals, ends of runs, recovery codes and the audit":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let base = 27000 + ((getCurrentProcessId() + 211) mod 490) * 8
    doAssert base + 7 < 31000            # below tldap's ports (31000 and up) and the kernel's own range (32768)
    var cl = startCluster(3, base, "lw" & $getCurrentProcessId())
    url = cl.url
    let now = getTime().toUnix()
    block:
      var c0 = newRq(url)
      migrate(c0)
      initGate(Watch(disabled: true, cfg: defaultConfig()))
      profile = c0.seedDefaultProfile("cinim-default-ns")
      let sfx = newId()[^6 .. ^1].toLowerAscii
      let slug = "lw" & sfx
      org = c0.addOrganization(slug, "Leader writes")
      orgProfile = c0.ensureOrganizationProfile(org, "cinim-001-" & slug)
      doAssert c0.createGroup(org, "ci", now).error.len == 0
      doAssert c0.createProject(org, "ci/app", "https://example.test/app.git", now).error.len == 0
      group = c0.groupIdOf(org, "ci/app").id
      c0.setRequiredApprovals(group, 1)
      author = "a" & sfx
      boss = "b" & sfx
      doAssert c0.createUser(author, "dev", "a-long-password-of-" & author, now, "org:" & slug)
      doAssert c0.createUser(boss, "rw", "a-long-password-of-" & boss, now, "org:" & slug)
      # the second factor of a person for each pair of threads: the app is on and the person has codesPerPair recovery codes (the hashes, as `confirmTotp` writes them)
      for pair in 0 ..< workers div 2:
        doAssert c0.execute(%*[["INSERT INTO user_mfa (user_name, enabled, last_counter, created_at) VALUES (?, 1, 0, ?)", mfaUser(pair), now * 1000]])["results"][0]{"rows_affected"}.getInt == 1
        var i = 1
        while i <= codesPerPair:
          var batch = newJArray()
          for k in i ..< min(i + 100, codesPerPair + 1):
            batch.add %*["INSERT INTO user_mfa_recovery (user_name, code_hash, created_at) VALUES (?, ?, ?)", mfaUser(pair), secretHash(codeText(pair, k)), now * 1000]
          discard c0.execute(batch, transaction = true)
          i += 100
    openEventLog()
    for w in 0 ..< workers: createThread(threads[w], load, w)

    var kills, elected, back: seq[float]
    for round in 0 ..< rounds:
      sleep 2000
      let leader = cl.leader()
      doAssert leader >= 0, "no leader before kill " & $(round + 1)
      let killed = epochTime()
      cl.kill(leader)
      kills.add killed
      var e = -1.0
      while epochTime() - killed < 30:
        if cl.leader(skip = leader) >= 0:
          e = epochTime() - killed
          break
        sleep 100
      elected.add e
      sleep 3000
      let restarted = epochTime()
      cl.startAgain(leader)
      var b = -1.0
      while epochTime() - restarted < 60:
        if cl.nodes[leader].state == "Follower":
          b = epochTime() - restarted
          break
        sleep 250
      back.add b
      echo "  kill ", round + 1, ": the leader ", cl.nodes[leader].name, "; a new one ", formatFloat(e, ffDecimal, 1), " s after; the node a follower again ", formatFloat(b, ffDecimal, 1), " s after its start"
    sleep 3000
    stopFlag.store(true)
    joinThreads(threads)

    var all: seq[Event]
    let (logged, dropped) = closeEventLog()
    doAssert dropped == 0, "the list of events was full: " & $dropped & " were not kept"
    for line in logged:
      let j = parseJson(line)
      all.add Event(op: OpKind(j["op"].getInt), worker: j["worker"].getInt, ok: j["ok"].getBool, run: j["run"].getStr, key: j["key"].getStr, result: j["result"].getStr,
                    error: j["error"].getStr, expected: j["expected"].getBool, detail: j["detail"].getStr, t0: j["t0"].getFloat, t1: j["t1"].getFloat)

    for k in 0 ..< cl.nodes.len:
      let until = epochTime() + 60
      while not cl.nodes[k].ready and epochTime() < until: sleep 250
    var c = newRq(url)
    var counts = initCountTable[string]()
    var unexpected, wrong: seq[string]
    for e in all:
      counts.inc $e.op & (if e.error.len > 0: " failed" else: " answered")
      if e.error.len > 0 and not e.expected: unexpected.add $e.op & " of worker " & $e.worker & ": " & e.error
      if e.detail.len > 0: wrong.add $e.op & " " & e.run & " " & e.key & ": " & e.detail
    var keys: seq[string]
    for k, n in counts: keys.add k & " " & $n
    keys.sort()
    echo "  calls: ", keys.join(", ")
    var firstAfter = newSeq[float](rounds)
    for x in firstAfter.mitems: x = -1.0
    for e in all:
      if e.op == opAppend or e.error.len > 0 or e.t0 < kills[0]: continue
      var r = -1
      for k, t in kills:
        if e.t0 >= t: r = k
      if r >= 0 and (firstAfter[r] < 0 or e.t1 - kills[r] < firstAfter[r]): firstAfter[r] = e.t1 - kills[r]
    echo "  the first answered call after each kill, seconds after it: ", firstAfter.mapIt(formatFloat(it, ffDecimal, 1)).join(", ")

    proc scalar(q: string; args: varargs[JsonNode, `%`]): JsonNode =
      var st = %*[q]
      for a in args: st.add a
      c.query(%*[st])["results"][0]["values"][0][0]

    test "NFR-001 after each kill a new leader is elected, the core writes again within 15 s, and the node that was killed comes back":
      for r in 0 ..< rounds:
        checkpoint "kill " & $(r + 1)
        check elected[r] >= 0
        check firstAfter[r] >= 0 and firstAfter[r] <= clientTimeout
        check back[r] >= 0

    test "NFR-001 every call that failed raised an error of a failed call to the database, nothing else":
      for u in unexpected: checkpoint u
      check unexpected.len == 0
      check all.len > 0

    test "NFR-001 an approval or a rejection is one transaction with the move of the run: no run waits with an approval of enough people or with a rejection, and an answer that was given is a row":
      var bad: seq[string]
      let stuckApproved = c.query(%*[["SELECT r.id FROM runs r WHERE r.state = 'WAITING' AND r.approval_required > 0 AND EXISTS (SELECT 1 FROM run_approvals a WHERE a.run_id = r.id AND a.decision = 'approve')"]])["results"][0]{"values"}
      let stuckRejected = c.query(%*[["SELECT r.id FROM runs r WHERE r.state = 'WAITING' AND EXISTS (SELECT 1 FROM run_approvals a WHERE a.run_id = r.id AND a.decision = 'reject')"]])["results"][0]{"values"}
      if stuckApproved != nil: (for r in stuckApproved: bad.add r[0].getStr & ": waits and has the approval of enough people")
      if stuckRejected != nil: (for r in stuckRejected: bad.add r[0].getStr & ": waits and has a rejection")
      var answered = 0
      for e in all:
        if e.op notin {opApprove, opReject} or e.error.len > 0 or e.run.len == 0 or e.result.len == 0: continue
        inc answered
        let decision = if e.op == opReject: "reject" else: "approve"
        let rows = scalar("SELECT count(*) FROM run_approvals WHERE run_id = ? AND user_name = ? AND decision = ?", e.run, boss, decision).getInt
        let state = scalar("SELECT state FROM runs WHERE id = ?", e.run).getStr
        let outcome = e.result.split(' ')[0]
        if outcome in ["aoApproved", "aoRejected", "aoGiven", "aoAlreadyAnswered"]:
          if rows != 1: bad.add e.run & ": " & e.result & " but the row of the answer is there " & $rows & " times"
          if outcome == "aoApproved" and state != "QUEUED": bad.add e.run & ": approved, and the run is " & state
          if outcome == "aoRejected" and state != "ABORTED": bad.add e.run & ": rejected, and the run is " & state
        else: bad.add e.run & ": the answer was " & e.result
      for b in bad: checkpoint b
      check bad.len == 0
      check answered > 0

    test "NFR-001 a run that ended has no live row, its journal tip is its last record, and every record said to be written is there once":
      var bad: seq[string]
      let live = c.query(%*[["SELECT r.id, r.state FROM runs r JOIN run_live l ON l.run_id = r.id WHERE r.state IN ('OK', 'FAILED', 'ABORTED', 'SKIPPED', 'TIMED_OUT', 'INFRASTRUCTURE_ERROR')"]])["results"][0]{"values"}
      if live != nil: (for r in live: bad.add r[0].getStr & ": " & r[1].getStr & " and has a live row")
      var wrote = initTable[string, HashSet[string]]()
      var ended = 0
      for e in all:
        if e.op == opAppend and e.ok: wrote.mgetOrPut(e.run, initHashSet[string]()).incl e.key
        if e.op == opAbort and e.error.len == 0 and e.run.len > 0:
          inc ended
          let state = scalar("SELECT state FROM runs WHERE id = ?", e.run).getStr
          if state != "ABORTED": bad.add e.run & ": abortRun said " & e.result & ", the run is " & state
      for run, ks in wrote:
        # the tip of a run that is live is in `run_live`, that of a run that ended is in `runs` (the trigger of step M4 moves it there)
        let rows = c.readRows(run)
        let liveTip = c.query(%*[["SELECT journal_tip FROM run_live WHERE run_id = ?", run]])["results"][0]{"values"}
        let tipNow = if liveTip != nil and liveTip.len > 0: liveTip[0][0].getStr else: scalar("SELECT journal_tip FROM runs WHERE id = ?", run).getStr
        let chk = checkChain(rows, tipNow)
        if chk.verdict != cvOk: bad.add run & ": the chain is broken at " & $chk.at & ": " & chk.why
        var seen = initCountTable[string]()
        for row in rows: seen.inc row.key
        for k in ks:
          if seen[k] != 1: bad.add run & ": the record " & k & " is there " & $seen[k] & " times"
        let state = scalar("SELECT state FROM runs WHERE id = ?", run).getStr
        let tip = scalar("SELECT journal_tip FROM runs WHERE id = ?", run).getStr
        if state == "ABORTED" and rows.len > 0 and tip != rows[^1].hash: bad.add run & ": ended, and its journal_tip is not the hash of its last record"
      for b in bad: checkpoint b
      check bad.len == 0
      check wrote.len > 0 and ended > 0

    test "NFR-001 a recovery code lets one login in, never two, whatever answers were lost; a spent code has the id of a call, and one that nobody was told about was spent by a call that raised":
      var okBy = initCountTable[string]()
      var raised = initCountTable[string]()
      for e in all:
        if e.op != opMfa: continue
        if e.error.len > 0: raised.inc e.key
        elif e.result == "mcOk": okBy.inc e.key
      var bad: seq[string]
      var twice, tried = 0
      for e in all:
        if e.op == opMfa: inc tried
      for key, n in okBy:
        if n > 1: bad.add "the code " & key & " let " & $n & " logins in"; inc twice
      for pair in 0 ..< workers div 2:
        let spent = c.query(%*[["SELECT code_hash, used_by FROM user_mfa_recovery WHERE user_name = ? AND used_at > 0", mfaUser(pair)]])["results"][0]{"values"}
        var byHash = initTable[string, string]()
        if spent != nil:
          for r in spent: byHash[r[0].getStr] = r[1].getStr
        for i in 1 .. codesPerPair:
          let key = $pair & ":" & $i
          let used = secretHash(codeText(pair, i)) in byHash
          if key in okBy and not used: bad.add "the code " & key & " let a login in and is not spent"
          if used and byHash[secretHash(codeText(pair, i))].len == 0: bad.add "the code " & key & " is spent and says by which call: nothing"
          if used and key notin okBy and key notin raised: bad.add "the code " & key & " is spent, nobody was told it let them in, and no call raised: a code lost"
      for b in bad: checkpoint b
      check bad.len == 0
      check tried > 0 and okBy.len > 0

    test "NFR-001 the chain of the audit holds from the first record to the last, and every record has exactly one row of the outbox":
      let rep = c.verifyChain()
      check rep.ok
      if not rep.ok: checkpoint rep.problem
      check rep.checked > 0
      check scalar("SELECT count(*) FROM audit_events e WHERE (SELECT count(*) FROM outbox o WHERE o.topic = 'audit_export' AND o.key = e.hash) <> 1").getInt == 0
      check scalar("SELECT count(*) FROM outbox o WHERE o.topic = 'audit_export' AND NOT EXISTS (SELECT 1 FROM audit_events e WHERE e.hash = o.key)").getInt == 0
      var targets = initCountTable[string]()
      let v = c.query(%*[["SELECT resource FROM audit_events WHERE action = 'test.write'"]])["results"][0]{"values"}
      if v != nil: (for r in v: targets.inc r[0].getStr)
      for t, n in targets: check n == 1                                   # a record that was written twice by a repeat would be there twice

    test "NFR-001 no call was answered wrongly: a new record is never said to be there already":
      for w in wrong: checkpoint w
      check wrong.len == 0

    cl.close()
