## The load on the database of a shard (docs/database.md, section 3 and stage 7): runs of the core's own write paths against a cluster of rqlite, at a rate that is asked for, and what it costs.
##
##   nim c -d:ssl -p:src --outdir:build tools/bench/dbload.nim
##   build/dbload --rate=1.2 --duration=120 --steps=20 --nodes=3 --json=build/dbload.json
##
## It is not a model of the SQL: every call is the core's (`createRun`, `grantLease`, `handleCall` of the host calls of an executor, `handlePoll` of a controller that claims steps and reports them,
## `recordShimState`, the log bookkeeping, `handleFinish`), so what is measured is what a shard does. Three roles, as in a shard: a pool of *conductors* (threads), each leading one run at a time: it
## creates the run, and for every step leases the run, makes the step (`job_sh`), parks, waits for its end, leases again and takes the result; *one controller* (a thread per organisation, `--orgs`) that
## polls, claims the steps, reports them running and ended with the events of their shims; and the main thread, which makes runs arrive at the rate (an open loop: a run that finds every conductor
## busy waits, and how long is measured) and samples the cluster (`/status` and `/debug/vars` of each node). A step takes no time of its own (`--step-ms` adds some), so the load is the writes and
## reads of the database, and nothing else.
##
## Reported: the latency of each call (mean, p50, p95, p99, max), the runs per second achieved, the entries the Raft log took for a run (the commit index), the statements and requests rqlite
## counted, the size of the database, the snapshots and their duration, the elections. `--prefill-runs N` first writes N finished runs with their steps, attempts and journal (the history of a
## week), so that the claim and the lease are measured on tables of that size.
import std/[json, os, strutils, times, atomics, algorithm, options, httpclient, monotimes, math, parseopt, sequtils]
import common/[rqlite, ctrlauth, shimstate, ids, clock, scriptsource]
import core/[schema, scheduler, loggate, logcircuit, shimrecord, rqmonitor]
import ../../tests/support/rqcluster

const
  maxWorkers = 256
  idChars = 24                          ## the ids of runs are shorter; the slot holds them as characters, not as a string that two threads would share

type
  Op = enum
    opCreate = "createRun", opLease = "grantLease", opParams = "call params", opJobNew = "call job_sh (new step)", opPark = "call park", opJobResult = "call job_sh (result)",
    opFinish = "handleFinish", opPoll = "handlePoll (claim and report)", opShim = "recordShimState", opLogOpen = "openLogStream", opLogClose = "closeLogStream"

  Sample = tuple[op: Op, micros: int32, ok: bool]

  Job = object
    id: int
    arrival: float                      ## when the run was due, seconds since the start of the load

  Config = object
    url, json: string
    rate, duration, stepMs: float
    steps, workers, nodes, orgs, prefill, shims: int
    pollMs: int
    warmup: float
    micro: bool
    sourceRuns: bool         ## `--source-runs`: the runs come from a repository, as the runs of a project that tells a pull request do (a row of the outbox is written at each move of the state, docs/database.md 5.7)

var
  cfg: Config
  profiles: array[8, string]
  namespaces: array[8, string]
  jobs: Channel[Job]
  stopFlag: Atomic[bool]
  startedAt: float
  samples: array[maxWorkers + 8 + 64, seq[Sample]]                 ## one slot for each thread, written by it alone and read after the threads are joined
  waits: array[maxWorkers + 8 + 64, seq[float]]                    ## the time a run waited for a conductor
  runsDone, runsFailed: Atomic[int]
  stepsEnded: array[maxWorkers, Atomic[int]]                 ## per conductor: the steps of its run that the controller has reported ended
  slotRun: array[maxWorkers, array[idChars, char]]           ## per conductor: the id of the run it leads (what the controller compares a step's run with)
  slotLock: Atomic[int]
  conductors, controllers: array[maxWorkers, Thread[int]]
  controllerStop: Atomic[bool]

# ------------------------------------------------------------------ timing

template timed(slot: int; kind: Op; body: untyped): untyped =
  let t0 = getMonoTime()
  var ok = true
  try:
    body
  except CatchableError as e:
    ok = false
    stderr.writeLine "dbload: " & $kind & ": " & $e.name & ": " & e.msg.splitLines()[0][0 ..< min(160, e.msg.splitLines()[0].len)]
  samples[slot].add (kind, int32(inMicroseconds(getMonoTime() - t0)), ok)

proc setSlot(w: int; id: string) =
  for i in 0 ..< idChars: slotRun[w][i] = (if i < id.len: id[i] else: '\0')

proc slotOf(id: string): int =
  ## the conductor that leads this run, or -1
  for w in 0 ..< cfg.workers:
    var same = true
    for i in 0 ..< idChars:
      let want = if i < id.len: id[i] else: '\0'
      if slotRun[w][i] != want:
        same = false
        break
    if same: return w
  -1

proc ms(x: float): string = formatFloat(x * 1000, ffDecimal, 1)

proc percentile(sorted: seq[float]; p: float): float =
  if sorted.len == 0: return 0
  sorted[min(sorted.high, int(float(sorted.len) * p))]

# ------------------------------------------------------------------ the roles

const master = "master"

proc conductor(w: int) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(cfg.url)
    let orgIndex = w mod cfg.orgs
    let co = Core(rqliteUrl: cfg.url, profileId: profiles[orgIndex], namespace: "cinim-default-ns")
    while true:
      let got = jobs.recv()
      if got.id < 0: break
      waits[w].add max(0.0, epochTime() - startedAt - got.arrival)
      var run = ""
      var good = true
      timed(w, opCreate): run = co.createRun("return 'load " & $got.id & "'", "t1", profiles[orgIndex], source = (if cfg.sourceRuns: Source(repository: "https://example.test/load.git", commit: "c".repeat(40), path: ".ci/pipeline.lua", refName: "main") else: Source()))
      if run.len == 0:
        discard runsFailed.fetchAdd 1
        continue
      setSlot(w, run)
      stepsEnded[w].store 0
      proc lease(): string =
        var token = ""
        timed(w, opLease):
          let g = c.grantLease(master, run, "load-" & $w, @[1])
          if g.isSome: token = g.get.lease_token
        token
      proc call(token: string; kind: Op; seq: int; key, jkind, payload: string): bool =
        var response: ExecutorResponse
        timed(w, kind): response = handleCall(c, co, HostCall(run_id: run, lease_token: token, seq: uint64(seq), kind: jkind, key: key, step_no: uint32(seq), payload: cast[seq[byte]](payload)), master)
        response.body.kind != ExecutorResponseBodyKind.failure
      var token = lease()
      good = token.len > 0
      if good: good = call(token, opParams, 0, "params#0", "params", "{}")
      for n in 1 .. cfg.steps:
        if not good: break
        let payload = "m.p1[x]/job-1\talpine\t\t\tcmd" & $n
        if not call(token, opJobNew, n, "s" & $n, "job_sh", payload):
          good = false
          break
        good = call(token, opPark, 99, "", "park", "")
        # the lease ends with the park; the controller runs the step, and the conductor is woken when it has ended
        let deadline = epochTime() + 120.0
        while stepsEnded[w].load < n and epochTime() < deadline: sleep 1
        if stepsEnded[w].load < n:
          good = false
          break
        token = lease()
        if token.len == 0:
          good = false
          break
        good = call(token, opJobResult, n, "s" & $n, "job_sh", payload)
      if good:
        timed(w, opFinish): discard handleFinish(c, FinishRun(run_id: run, state: RUN_STATE_OK, lease_token: token), master)
        discard runsDone.fetchAdd 1
      else: discard runsFailed.fetchAdd 1
      setSlot(w, "")

proc shimEvent(run: string; seq, n: int; ev: ShimEvent; ph: ShimPhase; exit = none(int)): string =
  $toJson(ShimState(run: run, seq: seq, attempt: 1, n: n, event: ev, phase: ph, cmdStarted: ev != seStarted, cmdExit: exit,
                    result: (if ev == seDone: "success" else: ""), exitCode: exit), 1000)

type StepWork = object
  ended: bool                           ## false: the step was claimed; true: its end was reported
  org: int
  run: string
  seq, attempt: int

var
  shimWork: Channel[StepWork]           ## from the controller to the shims: what to do for a step that was claimed or has ended
  running: Channel[StepWork]            ## from the shims to the controller: the step is started, report it running
  shimThreads: array[64, Thread[int]]

proc shim(slot: int) {.thread.} =
  ## the shim of a step, and the log of the core that takes its words: many at once, as many Pods are (the controller does not wait for them)
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(cfg.url)
    while true:
      let w = shimWork.recv()
      if w.seq < 0: break
      if not w.ended:
        timed(slot, opLogOpen): c.openLogStream(w.run, w.seq, w.attempt, "load-" & w.run & "-" & $w.seq)
        timed(slot, opShim): discard c.recordShimState(w.run, w.seq, w.attempt, shimEvent(w.run, w.seq, 1, seStarted, spStarting), "channel")
        timed(slot, opShim): discard c.recordShimState(w.run, w.seq, w.attempt, shimEvent(w.run, w.seq, 2, seCommandStarted, spRunning), "channel")
        if cfg.stepMs > 0: sleep int(cfg.stepMs)
        running.send w
      else:
        timed(slot, opShim): discard c.recordShimState(w.run, w.seq, w.attempt, shimEvent(w.run, w.seq, 9, seDone, spDone, some(0)), "channel")
        timed(slot, opLogClose): c.closeLogStream(w.run, w.seq, w.attempt, 12)
        let cond = slotOf(w.run)
        if cond >= 0: discard stepsEnded[cond].fetchAdd 1

proc controller(org: int) {.thread.} =
  ## polls without pause (a poll that has nothing to hand out or report sleeps `--poll-ms`, 100 by default: the core's controller polls every second and is kicked by the push channel when there is work): claims what is pending, reports each step running when its shim has started, and ended in the poll after
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(cfg.url)
    let slot = maxWorkers + org
    var reported: seq[StepWork]                  ## reported running in the poll before; they end in this one
    while not controllerStop.load:
      var transitions: seq[PodTransition]
      let ending = reported
      reported = @[]
      for h in ending: transitions.add PodTransition(step: StepRef(run_id: h.run, seq: uint32(h.seq), attempt: uint32(h.attempt)), state: STEP_STATE_OK, exit_code: 0, termination_reason: "ok")
      while true:
        let got = running.tryRecv()
        if not got.dataAvailable: break
        transitions.add PodTransition(step: StepRef(run_id: got.msg.run, seq: uint32(got.msg.seq), attempt: uint32(got.msg.attempt)), state: STEP_STATE_RUNNING)
        reported.add got.msg
      var resp: PollResponse
      timed(slot, opPoll):
        resp = handlePoll(c, profiles[org], master, PollRequest(session_id: "load-ctrl-" & $org, namespace: namespaces[org], free_pod_slots: 64, transitions: transitions))
      for h in ending: shimWork.send StepWork(ended: true, org: org, run: h.run, seq: h.seq, attempt: h.attempt)
      var claimed = 0
      for cmd in resp.commands:
        if cmd.body.kind != CommandBodyKind.start: continue
        inc claimed
        let st = cmd.body.start.step
        shimWork.send StepWork(ended: false, org: org, run: st.run_id, seq: int(st.seq), attempt: int(st.attempt))
      if claimed == 0 and ending.len == 0 and transitions.len == 0: sleep cfg.pollMs

# ------------------------------------------------------------------ the prefill

proc prefill(c: var RqClient; runs, steps: int) =
  ## `runs` finished runs of `steps` steps, with their jobs, attempts and a journal of two records for a step: what a week of history leaves (docs/database.md, section 5.5)
  let base = nowMs() - 3 * 86400 * 1000
  var stmts = newJArray()
  proc flush(c: var RqClient) =
    if stmts.len > 0: discard c.execute(stmts, transaction = true)
    stmts = newJArray()
  for r in 0 ..< runs:
    let id = "pre" & $r
    stmts.add %*["INSERT INTO runs (id, tenant_id, state, created_at, updated_at, finished_at, version, steps_total) VALUES (?, 't1', 'OK', ?, ?, ?, 2, ?)", id, base + r, base + r, base + r + 1000, steps]
    stmts.add %*["INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, 'job-1', 'OK', ?)", "pj" & $r, id, profiles[0]]
    for s in 1 .. steps:
      stmts.add %*["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at, finished_at) VALUES (?, 't1', ?, ?, ?, 'sh', 'OK', ?, 'alpine', 'echo hello world', '', ?, ?)",
                   "ps" & $r & "-" & $s, id, "pj" & $r, s, profiles[0], base + r, base + r + 900]
      stmts.add %*["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, started_at, finished_at, exit_code, termination, log_index, line_count) VALUES (?, ?, 1, 't1', ?, ?, 0, 'ok', ?, 12)", id, s, base + r, base + r + 900, "ix-" & id & "-" & $s]
      for k in 0 .. 1:
        stmts.add %*["INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, hash, created_at) VALUES (?, ?, 't1', ?, 'job_sh', ?, '0\n', ?, ?)",
                     id, (s - 1) * 2 + k, "s" & $s & "-" & $k, "m.p1[x]/job-1\talpine\t\t\tcmd" & $s & " and some more text so that a record is about as long as a real one is", "h" & $(r * 1000 + s * 2 + k), base + r]
    if stmts.len >= 1500: c.flush()
  c.flush()

# ------------------------------------------------------------------ the writes alone (--micro)

var
  microStop: Atomic[bool]
  microStatements, microRequests: Atomic[int]
  microLatency: array[maxWorkers, seq[float]]
  microThreads: array[maxWorkers, Thread[tuple[w, batch: int]]]

proc microClient(a: tuple[w, batch: int]) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(cfg.url)
    var i = 0
    while not microStop.load:
      var stmts = newJArray()
      for k in 0 ..< a.batch:
        inc i
        stmts.add %*["INSERT INTO bench_micro (client, n, payload) VALUES (?, ?, ?)", a.w, i, "x".repeat(120)]
      let t0 = epochTime()
      try:
        discard c.execute(stmts, transaction = a.batch > 1)
        microLatency[a.w].add epochTime() - t0
        discard microRequests.fetchAdd 1
        discard microStatements.fetchAdd a.batch
      except CatchableError: sleep 5

proc micro(c: var RqClient) =
  ## what the cluster takes when it is only written to: a number of clients, each sending a request of `batch` INSERTs again and again for a while (docs/database.md, section 3.1 and 6.8: the writes of
  ## rqlite are one request each, and a batch is one Raft entry)
  discard c.execute(%*[["DROP TABLE IF EXISTS bench_micro"], ["CREATE TABLE bench_micro (client INTEGER, n INTEGER, payload TEXT)"]])
  echo alignLeft("clients x statements a request", 34), align("requests/s", 12), align("statements/s", 14), align("p50 ms", 9), align("p95 ms", 9), align("p99 ms", 9)
  var rows = newJArray()
  for (clients, batch) in [(1, 1), (8, 1), (32, 1), (128, 1), (1, 20), (8, 20), (32, 20), (1, 200), (8, 200)]:
    microStop.store false
    microStatements.store 0
    microRequests.store 0
    for w in 0 ..< clients: microLatency[w] = @[]
    let t0 = epochTime()
    for w in 0 ..< clients: createThread(microThreads[w], microClient, (w, batch))
    sleep int(cfg.duration * 1000)
    microStop.store true
    for w in 0 ..< clients: joinThread(microThreads[w])
    let secs = epochTime() - t0
    var lat = microLatency[0 ..< clients].concat
    lat.sort
    let rps = float(microRequests.load) / secs
    let sps = float(microStatements.load) / secs
    echo alignLeft($clients & " x " & $batch, 34), align(formatFloat(rps, ffDecimal, 1), 12), align(formatFloat(sps, ffDecimal, 0), 14), align(ms(percentile(lat, 0.5)), 9), align(ms(percentile(lat, 0.95)), 9), align(ms(percentile(lat, 0.99)), 9)
    rows.add %*{"clients": clients, "batch": batch, "requests_per_second": rps, "statements_per_second": sps, "p50_ms": percentile(lat, 0.5) * 1000, "p95_ms": percentile(lat, 0.95) * 1000, "p99_ms": percentile(lat, 0.99) * 1000}
  discard c.execute(%*[["DROP TABLE IF EXISTS bench_micro"]])
  if cfg.json.len > 0: writeFile(cfg.json, pretty(%*{"nodes": cfg.nodes, "seconds_each": cfg.duration, "rows": rows}))

# ------------------------------------------------------------------ the sampler and the report

type Snap = object
  at: float
  commit: int64                        ## the highest commit index of the nodes: the entries the Raft log has taken
  dbSize, snapshots, snapshotMs, leaderChanges: int64
  executions, queries, statements: int64     ## `http.executions`, `http.queries` and `http.execute_stmts_rx` of the nodes, summed: the requests to execute, the requests to query, the statements in them

proc snap(url: string): Snap =
  let cl = pollCluster(url)
  result.at = epochTime()
  for n in cl.nodes:
    result.commit = max(result.commit, n.commitIndex)
    result.dbSize = max(result.dbSize, n.dbSize)
    result.snapshots = max(result.snapshots, n.snapshots)
    result.snapshotMs = max(result.snapshotMs, n.snapshotCreateMs)
    result.leaderChanges = max(result.leaderChanges, n.leaderChanges)
  var http = newHttpClient(timeout = 2000)
  defer: http.close()
  for n in cl.nodes:
    try:
      let v = parseJson(http.getContent(n.apiAddr.strip(chars = {'/'}) & "/debug/vars"))
      result.executions += v{"http", "executions"}.getBiggestInt
      result.queries += v{"http", "queries"}.getBiggestInt
      result.statements += v{"http", "execute_stmts_rx"}.getBiggestInt
    except CatchableError: discard

proc main() =
  cfg = Config(rate: 1.0, duration: 60, steps: 20, workers: 32, nodes: 3, orgs: 1, shims: 16, pollMs: 100, warmup: 5)
  var p = initOptParser(commandLineParams())
  for kind, key, val in p.getopt():
    if kind != cmdLongOption: continue
    case key
    of "rate": cfg.rate = parseFloat(val)
    of "duration": cfg.duration = parseFloat(val)
    of "steps": cfg.steps = parseInt(val)
    of "workers": cfg.workers = parseInt(val)
    of "nodes": cfg.nodes = parseInt(val)
    of "orgs": cfg.orgs = parseInt(val)
    of "shims": cfg.shims = parseInt(val)
    of "poll-ms": cfg.pollMs = parseInt(val)
    of "step-ms": cfg.stepMs = parseFloat(val)
    of "prefill-runs": cfg.prefill = parseInt(val)
    of "micro": cfg.micro = true
    of "source-runs": cfg.sourceRuns = true
    of "url": cfg.url = val
    of "json": cfg.json = val
    else: quit "unknown option --" & key, 2
  doAssert cfg.workers in 1 .. maxWorkers and cfg.orgs in 1 .. 8 and cfg.shims in 1 .. 64
  var cl: RqCluster
  var started = false
  if cfg.url.len == 0:
    let why = available()
    if why.len > 0: quit "dbload: " & why, 2
    let base = 26600 + (getCurrentProcessId() mod 40) * 12
    cl = startCluster(cfg.nodes, base, "load" & $getCurrentProcessId())
    started = true
    cfg.url = cl.url
  defer:
    if started: close(cl)
  unenrolledControllers = true
  initGate(Watch(disabled: true, cfg: defaultConfig()))
  var c = newRq(cfg.url)
  migrate(c)
  let sfx = newId()[^6 .. ^1].toLowerAscii
  for o in 0 ..< cfg.orgs:
    let org = c.addOrganization("load" & $o & "-" & sfx, "load")
    namespaces[o] = "cinim-001-load" & $o & "-" & sfx
    profiles[o] = c.ensureOrganizationProfile(org, namespaces[o])
  if cfg.micro:
    c.micro()
    return
  if cfg.prefill > 0:
    let t = epochTime()
    c.prefill(cfg.prefill, cfg.steps)
    echo "prefill: ", cfg.prefill, " runs of ", cfg.steps, " steps in ", int(epochTime() - t), " s"
  let before = snap(cfg.url)
  echo "load: ", cfg.rate, " runs/s for ", cfg.duration, " s, ", cfg.steps, " steps a run, ", cfg.workers, " conductors, ", cfg.shims, " shims, ", cfg.orgs, " controller(s), ", cl.nodes.len, " node(s) at ", cfg.url
  jobs.open()
  startedAt = epochTime()
  for w in 0 ..< cfg.workers: createThread(conductors[w], conductor, w)
  shimWork.open()
  running.open()
  for k in 0 ..< cfg.shims: createThread(shimThreads[k], shim, maxWorkers + 8 + k)
  for o in 0 ..< cfg.orgs: createThread(controllers[o], controller, o)
  # the arrivals: one run each 1/rate seconds, until the duration; the sampler looks at the cluster between them
  var snaps: seq[Snap]
  var nextSnap = 0.0
  var id = 0
  var warm: Snap
  var warmDone = false
  while true:
    let now = epochTime() - startedAt
    if now >= cfg.duration: break
    if not warmDone and now >= cfg.warmup:
      warm = snap(cfg.url)
      warmDone = true
    if now >= nextSnap:
      snaps.add snap(cfg.url)
      nextSnap = now + 5
    let due = float(id) / cfg.rate
    if due <= now:
      jobs.send Job(id: id, arrival: due)
      inc id
    else: sleep max(1, min(20, int((due - now) * 1000)))
  let arrivedUntil = epochTime() - startedAt
  # what has arrived is finished (not for ever)
  let drainBy = epochTime() + 120
  while runsDone.load + runsFailed.load < id and epochTime() < drainBy: sleep 100
  let finished = epochTime() - startedAt
  for w in 0 ..< cfg.workers: jobs.send Job(id: -1)
  for w in 0 ..< cfg.workers: joinThread(conductors[w])
  controllerStop.store true
  for o in 0 ..< cfg.orgs: joinThread(controllers[o])
  for k in 0 ..< cfg.shims: shimWork.send StepWork(seq: -1)
  for k in 0 ..< cfg.shims: joinThread(shimThreads[k])
  let after = snap(cfg.url)
  jobs.close()
  # ---- the report
  var perOp: array[Op, seq[float]]
  var errors: array[Op, int]
  for s in samples:
    for x in s:
      perOp[x.op].add float(x.micros) / 1e6
      if not x.ok: inc errors[x.op]
  var report = %*{"rate": cfg.rate, "duration": cfg.duration, "steps": cfg.steps, "workers": cfg.workers, "nodes": cfg.nodes, "orgs": cfg.orgs, "prefill_runs": cfg.prefill,
                  "runs_arrived": id, "runs_done": runsDone.load, "runs_failed": runsFailed.load, "arrival_seconds": arrivedUntil, "finished_seconds": finished}
  echo ""
  echo "runs: ", id, " arrived, ", runsDone.load, " done, ", runsFailed.load, " failed; the last run arrived at ", int(arrivedUntil), " s and the last one ended at ", int(finished), " s"
  let achieved = if finished > 0: float(runsDone.load) / finished else: 0.0
  echo "runs a second: asked ", cfg.rate, ", done ", formatFloat(achieved, ffDecimal, 2)
  var wait = waits[0 ..< cfg.workers].concat
  wait.sort
  echo "a run waited for a conductor: p50 ", ms(percentile(wait, 0.5)), " ms, p95 ", ms(percentile(wait, 0.95)), " ms, max ", ms(if wait.len > 0: wait[^1] else: 0)
  report["wait_ms"] = %*{"p50": percentile(wait, 0.5) * 1000, "p95": percentile(wait, 0.95) * 1000, "max": (if wait.len > 0: wait[^1] else: 0.0) * 1000}
  echo ""
  echo alignLeft("call", 34), align("n", 8), align("errors", 8), align("mean ms", 9), align("p50", 8), align("p95", 8), align("p99", 8), align("max", 9)
  var opsJson = newJObject()
  for op in Op:
    var d = perOp[op]
    if d.len == 0: continue
    d.sort
    let mean = d.sum / float(d.len)
    echo alignLeft($op, 34), align($d.len, 8), align($errors[op], 8), align(ms(mean), 9), align(ms(percentile(d, 0.5)), 8), align(ms(percentile(d, 0.95)), 8), align(ms(percentile(d, 0.99)), 8), align(ms(d[^1]), 9)
    opsJson[$op] = %*{"n": d.len, "errors": errors[op], "mean_ms": mean * 1000, "p50_ms": percentile(d, 0.5) * 1000, "p95_ms": percentile(d, 0.95) * 1000, "p99_ms": percentile(d, 0.99) * 1000, "max_ms": d[^1] * 1000}
  report["ops"] = opsJson
  let runs = max(1, runsDone.load)
  let entries = after.commit - before.commit
  echo ""
  echo "the Raft log: ", entries, " entries for ", runsDone.load, " runs, ", formatFloat(float(entries) / float(runs), ffDecimal, 1), " a run, ", formatFloat(float(entries) / finished, ffDecimal, 1), " a second"
  echo "rqlite counted (all nodes): ", after.executions - before.executions, " requests to execute (", formatFloat(float(after.executions - before.executions) / float(runs), ffDecimal, 1), " a run) with ", after.statements - before.statements,
       " statements in them (", formatFloat(float(after.statements - before.statements) / float(runs), ffDecimal, 1), " a run), and ", after.queries - before.queries, " requests to query (", formatFloat(float(after.queries - before.queries) / float(runs), ffDecimal, 1), " a run)"
  echo "the database: ", before.dbSize div 1024, " KiB before, ", after.dbSize div 1024, " KiB after (", (after.dbSize - before.dbSize) div max(1, int64(runs)), " bytes a run)"
  var snapMs = 0'i64
  for s in snaps: snapMs = max(snapMs, s.snapshotMs)
  echo "snapshots: ", after.snapshots - before.snapshots, " made, the longest to create ", max(snapMs, after.snapshotMs), " ms; leader changes: ", after.leaderChanges - before.leaderChanges
  report["raft"] = %*{"entries": entries, "entries_per_run": float(entries) / float(runs), "entries_per_second": float(entries) / finished, "executions": after.executions - before.executions, "queries": after.queries - before.queries,
                       "statements": after.statements - before.statements, "statements_per_run": float(after.statements - before.statements) / float(runs)}
  report["database"] = %*{"bytes_before": before.dbSize, "bytes_after": after.dbSize, "bytes_per_run": (after.dbSize - before.dbSize) div max(1, int64(runs)), "snapshots": after.snapshots - before.snapshots,
                           "longest_snapshot_ms": max(snapMs, after.snapshotMs), "leader_changes": after.leaderChanges - before.leaderChanges}
  report["runs_per_second"] = %achieved
  if cfg.json.len > 0: writeFile(cfg.json, pretty(report))
  discard warm

main()
