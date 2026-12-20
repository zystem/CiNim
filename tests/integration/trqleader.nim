## NFR-001, D-02: the leader of rqlite is killed under the core's own writes, five times, and started again each time. The shard's rqlite is three nodes behind a Service (the chart cinim-shard),
## so this is what the core meets when a node of it ends: an election, and rqlite's forwarding of a command to a leader that went away (a command whose answer was lost is answered with an error although it may have
## been applied; rqlite 10.0.0 to 10.6.6 also sent it again by itself, so a write could be applied twice: fixed in 10.7.0, rqlite/rqlite#3000). The owner's rule of 2026-12-09: at least one test kills the leader under the program's own load.
##
## A cluster of the test's own (tests/support/rqcluster.nim: three nodes, so that two are left to elect a leader; the cluster of the worker is not touched) behind tools/test/rqproxy.nim. Eight
## threads do what the core does, each with its own client, over and over: make a run (`createRun`: the run and its script), append three records to its journal (`appendRow`), and take a lock of a
## job twice and let it go once (`acquire`, `acquire`, `release`: the run holds it still). Five times: the leader is killed, the other two elect one, the node is started again and becomes a
## follower; then the load stops and what is in the database is compared with what the calls were answered.
##
## What is required:
## - nothing acknowledged is lost: every run that `createRun` returned is there with its script; every record that `appendRow` said it wrote is there once, and the chain of every journal holds;
##   a lock taken twice and let go once, with all three calls answered, is held by its run at depth 1;
## - no run is left without its script, whatever was answered (a run with no script row is given an empty script when it is led, `loadScript` in core/scheduler.nim, not the one it was made with);
## - every call that failed raised one of the errors of a failed call to the database (`RqError`, a failure of HTTP, of the socket, a timeout), nothing else;
## - after each kill a run is made again within 15 s (an election takes a few seconds), and the killed node is a follower again within 60 s of its start.
##
## Run on 2026-12-09 before any change of the core: a run with no script was found in 4 runs of 4 with rqlited processes and in 1 of 6 with containers (`createRun` made the run and its script
## in two separate writes). `createRun` is one transaction now (tests/integration/tcreaterunrelay.nim makes the same faults on purpose), and 7 runs of 7 (4 with processes, 3 with containers)
## found nothing. A lock let go twice (a fault of the audit) was never met here: its window is narrower. The approvals, the schedules and the second factor, which the audit found the same
## faults in, are not in this load.
## Needs Docker or rqlited (CINIM_RQLITE_BIN); does not need CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils, times, atomics, tables, sets, algorithm, httpclient, net]
import common/rqlite
import core/[schema, scheduler, joblocks, journaldb, journalchain]
import ../support/[rqcluster, eventlog]

const
  workers = 8
  rounds = 5                    ## the leader is killed so many times, each time a new one
  clientTimeout = 15.0          ## what newRq waits for an answer (src/common/rqlite.nim)

type
  OpKind = enum opRun, opAppend, opLock
  Event = object
    op: OpKind
    worker: int
    ok: bool                    ## the call was answered (true for opAppend: it said it wrote the record)
    run, key: string            ## opRun: key is the script
    error: string               ## the name and message of what was raised; "" when nothing
    expected: bool              ## what was raised is one of the errors of a failed call
    detail: string              ## opLock: what the lock was found to be when all three calls were answered
    t0, t1: float

var
  url, profile: string
  stopFlag: Atomic[bool]
  threads: array[workers, Thread[int]]

proc classify(e: ref Exception): (string, bool) =
  let name = $e.name
  let known = e of RqError or e of RqTransportError or e of HttpRequestError or e of OSError or e of IOError or e of TimeoutError or e of ProtocolError
  (name & ": " & e.msg.splitLines()[0][0 ..< min(200, e.msg.splitLines()[0].len)], known)

proc sendEvent(e: Event) =
  addEventLine $(%*{"op": ord(e.op), "worker": e.worker, "ok": e.ok, "run": e.run, "key": e.key, "error": e.error, "expected": e.expected, "detail": e.detail, "t0": e.t0, "t1": e.t1})

proc load(w: int) {.thread.} =
  defer: GC_fullCollect()               # NFR-013: a thread that ends gives back what ORC keeps for it
  {.cast(gcsafe).}:
    var c = newRq(url)
    let co = Core(rqliteUrl: url, profileId: profile, namespace: "cinim-default-ns")
    var i = 0
    while not stopFlag.load:
      inc i
      var ev = Event(op: opRun, worker: w, key: "return '" & $w & "-" & $i & "'", t0: epochTime())
      var run = ""
      try:
        run = co.createRun(ev.key, "t1", profile)
        ev.ok = true
        ev.run = run
      except Exception as e:
        (ev.error, ev.expected) = classify(e)
      ev.t1 = epochTime()
      sendEvent ev
      if run.len == 0:
        sleep 20
        continue
      for j in 0 ..< 3:
        var a = Event(op: opAppend, worker: w, run: run, key: "k" & $j, t0: epochTime())
        try:
          a.ok = c.appendRow(run, a.key, "test", "p" & $j, "")
          if not a.ok: a.detail = "appendRow said the record was there already"
        except Exception as e:
          (a.error, a.expected) = classify(e)
        a.t1 = epochTime()
        sendEvent a
      let name = "lk-" & $w & "-" & $i
      var l = Event(op: opLock, worker: w, run: run, key: name, t0: epochTime())
      try:
        let now = getTime().toUnix()
        let first = c.acquire(run, profile, name, "lock#a", name, now)
        let second = c.acquire(run, profile, name, "lock#b", name, now)
        c.release(run, profile, name, "unlock#a", now)
        l.ok = true
        let r = c.query(%*[["SELECT run_id, depth FROM run_locks WHERE profile_id = ? AND name = ?", profile, name]])["results"][0]{"values"}
        let held = if r != nil and r.len > 0: r[0][0].getStr & " at depth " & $r[0][1].getInt else: "nobody"
        if not (first and second and r != nil and r.len == 1 and r[0][0].getStr == run and r[0][1].getInt == 1):
          l.detail = "acquire " & $first & ", acquire " & $second & ", release: the lock is held by " & held
      except Exception as e:
        (l.error, l.expected) = classify(e)
      l.t1 = epochTime()
      sendEvent l
      sleep 20

let why = available()
suite "NFR-001 the leader of rqlite is killed under the core's writes":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let base = 27000 + (getCurrentProcessId() mod 490) * 8
    doAssert base + 7 < 31000            # below tldap's ports (31000 and up) and the kernel's own range (32768)
    var cl = startCluster(3, base, "lk" & $getCurrentProcessId())
    url = cl.url
    block:
      var c0 = newRq(url)
      migrate(c0)
      profile = c0.seedDefaultProfile("cinim-default-ns")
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
      sleep 3000                                      # the cluster goes on without the node
      let restarted = epochTime()
      cl.startAgain(leader)
      var b = -1.0
      while epochTime() - restarted < 60:
        if cl.nodes[leader].state == "Follower":
          b = epochTime() - restarted
          break
        sleep 250
      back.add b
      echo "  kill ", round + 1, ": the leader ", cl.nodes[leader].name, "; a new one ", formatFloat(e, ffDecimal, 1), " s after; the node a follower again ",
        formatFloat(b, ffDecimal, 1), " s after its start"
    sleep 3000
    stopFlag.store(true)
    joinThreads(threads)

    var all: seq[Event]
    let (logged, dropped) = closeEventLog()
    doAssert dropped == 0, "the list of events was full: " & $dropped & " were not kept"
    for line in logged:
      let j = parseJson(line)
      all.add Event(op: OpKind(j["op"].getInt), worker: j["worker"].getInt, ok: j["ok"].getBool, run: j["run"].getStr, key: j["key"].getStr, error: j["error"].getStr,
                    expected: j["expected"].getBool, detail: j["detail"].getStr, t0: j["t0"].getFloat, t1: j["t1"].getFloat)

    proc roundOf(t: float): int =
      ## the kill that came last before `t`; -1 before the first
      result = -1
      for r, k in kills:
        if t >= k: result = r

    # what was found afterwards is read with a client of its own once every node is ready (the connection of the first client may have been to a node that was killed since)
    for k in 0 ..< cl.nodes.len:
      let until = epochTime() + 60
      while not cl.nodes[k].ready and epochTime() < until: sleep 250
    var c = newRq(url)
    var acked: seq[Event]
    var appended = initTable[string, HashSet[string]]()
    var wrong, unexpected: seq[string]
    var counts = initCountTable[string]()
    var firstRunAfter = newSeq[float](rounds)          # of the runs begun after a kill (and before the next), the first that was made: seconds from the kill
    for x in firstRunAfter.mitems: x = -1.0
    var longest = 0.0
    for e in all:
      counts.inc $e.op & (if e.error.len > 0: " failed" elif e.ok: " ok" else: " refused")
      if e.error.len > 0 and not e.expected: unexpected.add $e.op & " of worker " & $e.worker & ": " & e.error
      if e.detail.len > 0: wrong.add $e.op & " " & e.run & " " & e.key & ": " & e.detail
      longest = max(longest, e.t1 - e.t0)
      case e.op
      of opRun:
        if e.ok:
          acked.add e
          let r = roundOf(e.t0)
          if r >= 0 and (firstRunAfter[r] < 0 or e.t1 - kills[r] < firstRunAfter[r]): firstRunAfter[r] = e.t1 - kills[r]
      of opAppend:
        if e.ok: appended.mgetOrPut(e.run, initHashSet[string]()).incl e.key
      of opLock: discard
    # the failures by their error: how many, and from when to when (seconds from the kill before them)
    var spans = initOrderedTable[string, (int, float, float)]()
    for e in all:
      if e.error.len == 0: continue
      let k = $e.op & ": " & e.error
      let r = roundOf(e.t1)
      let t = if r >= 0: e.t1 - kills[r] else: -1.0
      if k in spans:
        let (n, a, b) = spans[k]
        spans[k] = (n + 1, min(a, t), max(b, t))
      else: spans[k] = (1, t, t)
    for k, (n, a, b) in spans:
      echo "  ", n, " x ", k, " (", formatFloat(a, ffDecimal, 1), " to ", formatFloat(b, ffDecimal, 1), " s after a kill)"
    var took = initTable[OpKind, (int, float)]()
    for e in all:
      if e.error.len == 0:
        let (n, t) = took.getOrDefault(e.op)
        took[e.op] = (n + 1, t + e.t1 - e.t0)
    for op, (n, t) in took: echo "  ", op, ": ", n, " answered, ", formatFloat(t / n.float * 1000, ffDecimal, 0), " ms each on average"
    var keys: seq[string]
    for k, n in counts: keys.add k & " " & $n
    keys.sort()
    echo "  calls: ", keys.join(", ")
    var firsts: seq[string]
    for f in firstRunAfter: firsts.add formatFloat(f, ffDecimal, 1)
    echo "  the first run made after each kill, seconds after it: ", firsts.join(", "), "; the longest call took ", formatFloat(longest, ffDecimal, 1), " s"

    test "NFR-001 after each kill a new leader is elected, the core makes runs again within 15 s, and the node that was killed comes back":
      for r in 0 ..< rounds:
        checkpoint "kill " & $(r + 1)
        check elected[r] >= 0
        check firstRunAfter[r] >= 0 and firstRunAfter[r] <= clientTimeout
        check back[r] >= 0

    test "NFR-001 every call that failed raised an error of a failed call to the database, nothing else":
      for u in unexpected: checkpoint u
      check unexpected.len == 0

    test "NFR-001 nothing acknowledged is lost: every run that was made is there with its script":
      var missing: seq[string]
      for e in acked:
        let r = c.query(%*[["SELECT r.state, b.source FROM runs r LEFT JOIN bundles b ON b.digest = r.bundle_digest WHERE r.id = ?", e.run]])["results"][0]{"values"}
        if r == nil or r.len == 0: missing.add e.run & ": no run"
        elif r[0][1].kind == JNull: missing.add e.run & ": no script"
        elif r[0][1].getStr != e.key: missing.add e.run & ": another script, " & r[0][1].getStr
      for m in missing: checkpoint m
      check missing.len == 0
      check acked.len > 0

    test "NFR-001 no run is left without its script, whatever the core was answered":
      let r = c.query(%*[["SELECT r.id, r.created_at / 1000 FROM runs r WHERE NOT EXISTS (SELECT 1 FROM bundles b WHERE b.digest = r.bundle_digest) OR NOT EXISTS (SELECT 1 FROM run_live l WHERE l.run_id = r.id)"]])["results"][0]{"values"}
      var bare: seq[string]
      if r != nil:
        for v in r:
          let at = if v[1].kind == JInt: v[1].getBiggestInt.float else: (try: v[1].getStr.parseFloat except ValueError: 0.0)
          var near = 0                                  # the kill nearest to it (created_at is in whole seconds)
          for r, k in kills:
            if abs(at - k) < abs(at - kills[near]): near = r
          bare.add v[0].getStr & ": made " & $int(at - kills[near]) & " s from kill " & $(near + 1) & " (createRun wrote the run and failed on its script, or was cut between them)"
      for b in bare: checkpoint b
      check bare.len == 0

    test "NFR-001 every record the journal was said to have is there once, and every chain holds":
      var bad: seq[string]
      for run, ks in appended:
        let (chk, rows) = c.verifyJournal(run)
        if chk.verdict != cvOk: bad.add run & ": the chain is broken at " & $chk.at & ": " & chk.why
        var seen = initCountTable[string]()
        for row in rows: seen.inc row.key
        for k in ks:
          if seen[k] != 1: bad.add run & ": the record " & k & " is there " & $seen[k] & " times"
      for b in bad: checkpoint b
      check bad.len == 0
      check appended.len > 0

    test "NFR-001 the core was never answered wrongly: a lock taken twice and let go once is held at depth 1, and a new record is never said to be there already":
      for w in wrong: checkpoint w
      check wrong.len == 0

    cl.close()
