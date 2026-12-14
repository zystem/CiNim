## Log collector (RUN-007, DAT-001, D-27): the LogIngest and StepReport gRPC servers (mutual TLS). Lives inside the
## `core` process (spec 7.3: scheduler + log collector + log-circuit are one process).
##
## Since D-27 the collector is a transparent proxy. The shim (not core) turns output into VictoriaLogs jsonline
## records, masks secrets, numbers the lines (`ln`) and compresses them in independent gzip blocks; core checks the CRC32C
## of each block's compressed bytes, forwards the blocks to vlagent's /insert/jsonline with the matching
## `Content-Encoding` (vlagent reads independently compressed blocks glued into one body) and acknowledges the shim only
## after vlagent answered 2xx. It never decompresses or recompresses anything.
##
## Acknowledgement is by sequence number: `acked_seq` = every block up to and including it is durable (or was refused for
## good), so a partly forwarded batch is not re-sent. A refusal that retrying cannot fix (4xx except 408/429) is reported
## as `rejected` so the shim drops that block instead of retrying it forever.
##
## A late batch from an earlier attempt is accepted and stored under that attempt's own label (never mixed into the retry).
##
## StepReport lives here too: it closes the line count of the attempt in `step_attempts` with the line count this module saw. It is informational -
## it does not touch `steps.state` (job-controller's Pod polling stays the source of truth for step completion).
##
## SEC-010 (job_token) is deferred: accepted but not checked.
import std/[json, tables, strutils, httpclient, locks, atomics, times, options, sequtils, os]
import health
import protobuf_serialization
import common/[rqlite, shimstate, states]
import grpcserve
import crunchy
import schema, shimrecord, components, stepmetrics, loggate, secretvault, stepsecrets, apiauth, registries, projectpolicy
import common/[ctrlauth, bytestr]
import scheduler   ## for stopServers*, the shared shutdown flag every core REP-server thread polls

import ../../build/nimproto/protos     # the types of the messages, made once by tools/proto/nim_flatten.sh (the macro import_proto3 took 7 s in every compile)
export protos

const attemptRecheckSeconds = 5.0

type
  StreamKey = tuple[runId: string; seq, attempt: uint32]
  StreamState = object
    forwarded: uint64      ## highest block sequence already given to vlagent: a resend after a lost ack is not forwarded twice
    lines: uint64          ## highest `first_ln + lines` seen: idempotent under retries, becomes step_attempts.line_count
    jobId, stepId: string  ## resolved once from (run_id, seq) via `steps`, cached for the writes to `step_attempts`
    stale: bool            ## the step has moved on to a later attempt: this stream is a ghost (see freshness)
    checkedAt: float       ## when `stale` was last verified against `steps.attempt`
    queued, opened: bool   ## D-75: the row of `step_attempts` is written apart from the log (`serveBookkeeping`); opened = it was written

  Collector* = object
    rqliteUrl*: string
    vlagentUrl*: string    ## e.g. http://127.0.0.1:19429/insert/jsonline

  ForwardResult* = enum
    frOk, frRetry, frRejected

var
  streamsLock: Lock
  streams {.guard: streamsLock.}: Table[StreamKey, StreamState]
  bookQueue {.guard: streamsLock.}: seq[StreamKey]      ## the streams whose row of `step_attempts` is yet to be written
initLock(streamsLock)

func verifyChunk*(chunk: LogChunk): bool =
  ## true iff the chunk's declared crc32c matches its (compressed) bytes - checked without decompressing.
  crc32c(bytesToStr(chunk.data)) == chunk.crc32c

func classifyStatus*(code: int): ForwardResult =
  ## vlagent's answer: 2xx done; 408/429/5xx (and no answer at all) are worth retrying; other 4xx will never succeed.
  if code in 200 .. 299: frOk
  elif code == 408 or code == 429 or code >= 500: frRetry
  else: frRejected

proc forward(co: Collector; body, encoding: string): ForwardResult =
  var http = newHttpClient(timeout = 5000)
  defer: http.close()
  var headers = newHttpHeaders({"Content-Type": "application/stream+json"})
  if encoding.len > 0: headers["Content-Encoding"] = encoding
  try:
    classifyStatus(http.request(co.vlagentUrl, httpMethod = HttpPost, body = body, headers = headers).code.int)
  except CatchableError:
    frRetry

proc resolveStep(c: var RqClient; runId: string; seq: uint32): tuple[jobId, stepId: string, attempt: int] =
  let r = c.query(%*[["SELECT id, job_id, attempt FROM steps WHERE run_id = ? AND ordinal = ?", runId, int(seq)]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0: (vals[0][1].getStr, vals[0][0].getStr, vals[0][2].getInt) else: ("", "", 0)

func podName(runId: string; seq, attempt: uint32): string =
  ## Must match src/jobcontroller/main.nim's podName() and the shim's - the VictoriaLogs `job` label
  ## (`step_attempts.log_index`), so a reader can reconstruct the query from that row alone.
  runId.replace("_", "-") & "-" & $seq & "-" & $attempt

proc ack(step: StepRef; acked: uint64; code = ""): LogAck =
  LogAck(step: step, acked_seq: acked, failure: Failure(code: code))

proc freshness(c: var RqClient; key: StreamKey; open = false): StreamState =
  ## The stream's state, with `stale` re-verified at most every few seconds. A report for an attempt that is no longer the
  ## step's current one (it was lost and requeued) comes from a ghost - a shim that outlived its Pod's verdict - and must
  ## not touch the new attempt's stream or bookkeeping. Without a `steps` row (unknown step) nothing can be fenced.
  {.cast(gcsafe).}:
    withLock streamsLock:
      if key notin streams and open:
        streams[key] = StreamState()
      if key notin streams: return StreamState(stale: true)
      result = streams[key]
  let now = epochTime()
  if now - result.checkedAt >= attemptRecheckSeconds:
    let (jobId, stepId, current) = resolveStep(c, key.runId, key.seq)
    result.jobId = jobId
    result.stepId = stepId
    result.stale = stepId.len > 0 and current != int(key.attempt)
    result.checkedAt = now
    if open and stepId.len > 0 and not result.stale:
      c.openLogStream(key.runId, int(key.seq), int(key.attempt), podName(key.runId, key.seq, key.attempt))
    {.cast(gcsafe).}:
      withLock streamsLock:
        if key in streams:
          streams[key].jobId = jobId
          streams[key].stepId = stepId
          streams[key].stale = result.stale
          streams[key].checkedAt = now

proc applyStatus(c: var RqClient; step: StepRef; status: ShimStatus) =
  ## The shim's state, recorded through the one function that reconciles it with what the Pod log said (D-29). It comes on the status channel (D-75) or, from a shim of an older controller, in a batch of
  ## the log. The database is asked here and nowhere on the path of the log.
  let rec = recordShimState(c, step.run_id, int(step.seq), int(step.attempt), status.state_json, "channel")
  if rec.judgement == jInconsistent:
    stderr.writeLine "core: inconsistent shim state for " & step.run_id & "/" & $step.seq & " (channel): " & status.state_json
  # the state is the shim's heartbeat (D-29): a shim that stops sending it shows up as a component that went down
  if rec.state.isSome and rec.judgement in {jApply, jStale}:
    discard registryTouch("shim", step.run_id & "/" & $step.seq & "/" & $step.attempt, epochTime(),
                          @[("phase", $rec.state.get.phase), ("event", $rec.state.get.event)])
    var ms: seq[tuple[name: string, value: float]]
    for m in status.metrics: ms.add (m.name, m.value)
    if ms.len > 0: stepmetrics.update(step.run_id & "/" & $step.seq & "/" & $step.attempt, ms)

proc noteStream(key: StreamKey) =
  ## The stream of the log in memory, at the first batch, and a note for `serveBookkeeping` to write its row of `step_attempts`: no call to the database on the path of the log (D-75).
  {.cast(gcsafe).}:
    withLock streamsLock:
      if key notin streams: streams[key] = StreamState()
      if not streams[key].opened and not streams[key].queued:
        streams[key].queued = true
        bookQueue.add key

proc handleBatch(c: var RqClient; co: Collector; req: LogBatch): LogAck =
  let key: StreamKey = (req.step.run_id, req.step.seq, req.step.attempt)
  # the log below does not touch the database: the state of the shim comes on the status channel (`answerStatus`, D-75)
  if req.chunks.len == 0: return ack(req.step, 0)
  # A shim that outlived its Pod's verdict (a "ghost") is not fenced off here: its attempt number is part of the stream key
  # and of the VictoriaLogs `job` label, so whatever it still delivers lands in *its own* (earlier) attempt's log - the
  # restart is a new attempt with its own label and cannot be polluted. Late lines complete the old attempt's log, which is
  # what a reader of that attempt wants. Only the bookkeeping of a current attempt is fresh-checked (see handleStepReport).
  noteStream(key)
  for chunk in req.chunks:
    if not verifyChunk(chunk): return ack(req.step, 0, "corrupt_chunk")   # shim re-reads the block from its spool and resends
  # Idempotent: vlagent already has every block up to `forwarded`. When an acknowledgement was lost (the shim's receive timed
  # out while core was still forwarding) the shim sends the same blocks again; they are acknowledged, not stored twice.
  var forwardedBefore = 0'u64
  {.cast(gcsafe).}:
    withLock streamsLock:
      if key in streams: forwardedBefore = streams[key].forwarded
  var chunks: seq[LogChunk]
  var acked = 0'u64
  for ch in req.chunks:
    if ch.seq <= forwardedBefore: acked = ch.seq else: chunks.add ch
  if chunks.len == 0: return ack(req.step, acked)
  var refused = false
  var i = 0
  while i < chunks.len:               # consecutive chunks with the same encoding go out as one request
    var j = i
    var body = ""
    while j < chunks.len and chunks[j].encoding == chunks[i].encoding:
      body.add bytesToStr(chunks[j].data)
      inc j
    case forward(co, body, chunks[i].encoding)
    of frRetry:
      noteProxyFailure()                                              # vlagent refused or did not answer: close the launch gate now
      return ack(req.step, acked, "logs_unavailable")                  # what was already forwarded stays acknowledged
    of frRejected:
      refused = true
    of frOk:
      discard
    acked = chunks[j - 1].seq
    {.cast(gcsafe).}:
      withLock streamsLock:
        streams[key].forwarded = max(streams[key].forwarded, acked)
        for k in i ..< j:
          streams[key].lines = max(streams[key].lines, chunks[k].first_ln + chunks[k].lines)
    i = j
  ack(req.step, acked, if refused: "rejected" else: "")

proc handleSecretsRequest(c: var RqClient; req: StepReport; master: string): StepReportAck =
  ## The shim asks for the values of its step's secrets (6.7). The credential is bound to this run, step and attempt; the attempt must be the current one and
  ## still running, and what is handed out is what the step's own options asked for, nothing the shim names.
  let refuse = proc (code, detail: string): StepReportAck =
    StepReportAck(header: Header(protocol: 1), accepted: false, may_exit: false, disposition: "refused", failure: Failure(code: code, detail: detail))
  if req.job_token.len == 0 or not constantTimeEqual(req.job_token, stepToken(master, req.step.run_id, int(req.step.seq), int(req.step.attempt))):
    return refuse("bad_token", "the step's credential is not right")
  let r = c.query(%*[["SELECT s.state, s.opts, ru.tenant_id, ru.group_id, ru.trusted FROM steps s JOIN runs ru ON ru.id = s.run_id " &
                      "WHERE s.run_id = ? AND s.ordinal = ? AND s.attempt = ?", req.step.run_id, int(req.step.seq), int(req.step.attempt)]])
  let v = r["results"][0]{"values"}
  if v == nil or v.len == 0 or v[0][0].getStr notin [protoName(ssStarting), protoName(ssRunning)]:
    return refuse("not_current", "this attempt of the step is not running")
  var names = secretNamesOf(v[0][1].getStr)
  # D-99: the token of the API that the step asked for with `api = {...}` is made here, not read from the vault
  let wantsToken = apiTokenName in names
  # D-114: the Docker config of the registries the step named is made here from the organisation's registry objects, not read from the vault as a secret
  let wantsRegistries = registryConfigName in names and registryNamesOf(v[0][1].getStr).len > 0
  names.keepItIf(it notin [apiTokenName, registryConfigName])
  let vk = vaultKek()
  if (names.len > 0 or wantsRegistries) and not vk.ready: return refuse("secrets_unavailable", "core's secrets are not available")
  let got = if names.len > 0: c.getSecrets(vk.kek, v[0][2].getStr, names, v[0][3].getStr, v[0][4].getInt > 0)       # D-86: the run's project and whether its ref is protected
            else: (ok: true, retry: false, values: newSeq[(string, string)](), error: "")
  if not got.ok: return refuse(if got.retry: "secrets_unavailable" else: "unknown_secret", got.error)
  result = StepReportAck(header: Header(protocol: 1), accepted: true, may_exit: false, disposition: "secrets")
  for (n, val) in got.values: result.secrets.add StepSecret(name: n, value: val)
  if wantsRegistries:
    let allowedHere = c.effectiveRegistries(v[0][3].getStr)                  # the groups above may have narrowed the registries since the step was made
    for n in registryNamesOf(v[0][1].getStr):
      if not allowedHere.available(n): reset(result); return refuse("unknown_registry", registryRefused(n))
    let made = c.registriesConfig(vk.kek, vk.ready, v[0][2].getStr, registryNamesOf(v[0][1].getStr), trusted = v[0][4].getInt > 0)
    if not made.ok: reset(result); return refuse(if made.retry: "secrets_unavailable" else: "unknown_registry", made.error)
    result.secrets.add StepSecret(name: registryConfigName, value: made.config)
  if wantsToken:
    var perms: seq[string]
    try:
      let oj = parseJson(v[0][1].getStr)
      if oj.kind == JObject and oj.hasKey("api") and oj["api"].kind == JArray:
        for x in oj["api"]: (if x.kind == JString: perms.add x.getStr)
    except JsonParsingError: discard
    let made = c.mintStepToken(req.step.run_id, int(req.step.seq), int(req.step.attempt), perms, getTime().toUnix())
    if made.error.len > 0: reset(result); return refuse("api_token_refused", made.error)
    result.secrets.add StepSecret(name: apiTokenName, value: made.token)

proc handleStepReport(c: var RqClient; req: StepReport; profileId: string): StepReportAck =
  ## The completion handshake (D-29): the shim reports its result and waits for this answer before it exits. The result is
  ## the shim's own account - recorded here, through the same path as a Pod's verdict (applyTransition, idempotent and fenced) -
  ## so the Pod's status is only the fallback for a shim that could not reach core. `may_exit` means "recorded (or no longer
  ## wanted): you can go"; without it the shim keeps asking.
  let key: StreamKey = (req.step.run_id, req.step.seq, req.step.attempt)
  let ok = StepReportAck(header: Header(protocol: 1), accepted: true, may_exit: true, disposition: "recorded")
  try:
    # Whether this is still the step's current attempt is asked of the step table, not of the in-memory stream table: a step
    # that printed nothing never opened a stream, and its result must be recorded all the same.
    let (jobId, stepId, current) = resolveStep(c, req.step.run_id, req.step.seq)
    if stepId.len == 0:
      return StepReportAck(header: Header(protocol: 1), accepted: false, may_exit: true, disposition: "superseded",
                           failure: Failure(code: "unknown_step"))
    if current != int(req.step.attempt):      # a ghost: its attempt was lost and the step moved on
      {.cast(gcsafe).}:
        withLock streamsLock: streams.del(key)
      return StepReportAck(header: Header(protocol: 1), accepted: false, may_exit: true, disposition: "superseded",
                           failure: Failure(code: "stale_attempt"))
    if req.state_json.len > 0:
      let rec = recordShimState(c, req.step.run_id, int(req.step.seq), int(req.step.attempt), req.state_json, "channel")
      if rec.judgement == jInconsistent:
        stderr.writeLine "core: inconsistent shim state for " & req.step.run_id & "/" & $req.step.seq & " (step report): " & req.state_json
      let parsed = try: fromJson(parseJson(req.state_json)) except CatchableError: none(ShimState)
      if parsed.isSome and parsed.get.phase == spDone:
        finalizeFromShim(c, profileId, req.step.run_id, int(req.step.seq), int(req.step.attempt), req.state_json, parsed.get)
    var lines = 0
    var rowMissing = false
    {.cast(gcsafe).}:
      withLock streamsLock:
        if key in streams:
          lines = int(streams[key].lines)
          rowMissing = not streams[key].opened         # the bookkeeping has not written the row yet (D-75): it is written now, once (idempotent)
          streams.del(key)
    if rowMissing: c.openLogStream(key.runId, int(key.seq), int(key.attempt), podName(key.runId, key.seq, key.attempt))
    c.closeLogStream(key.runId, int(key.seq), int(key.attempt), lines)
    registryRemove("shim", req.step.run_id & "/" & $req.step.seq & "/" & $req.step.attempt)     # finished: not a component to watch
    stepmetrics.finish(req.step.run_id & "/" & $req.step.seq & "/" & $req.step.attempt)
    ok
  except CatchableError as e:
    stderr.writeLine "core: step report for " & req.step.run_id & "/" & $req.step.seq & " not recorded: " & e.msg
    StepReportAck(header: Header(protocol: 1), accepted: false, may_exit: false, disposition: "retry_later",
                  failure: Failure(code: "retry_later"))

proc wireString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0: copyMem(addr result[0], unsafeAddr b[0], b.len)

proc encodeLogBatch*(r: LogBatch): string = wireString(Protobuf.encode(r))
proc decodeLogAck*(s: string): LogAck = Protobuf.decode(cast[seq[byte]](s), LogAck)
proc encodeStepReport*(r: StepReport): string = wireString(Protobuf.encode(r))
proc decodeStepReportAck*(s: string): StepReportAck = Protobuf.decode(cast[seq[byte]](s), StepReportAck)
proc encodeStatusReport*(r: StatusReport): string = wireString(Protobuf.encode(r))
proc decodeStatusAck*(s: string): StatusAck = Protobuf.decode(cast[seq[byte]](s), StatusAck)

proc answerLogBatch*(c: var RqClient; co: Collector; body: string): string =
  ## The answer to one request of LogIngest, encoded. An error in one request is the answer to that request and never the end of the thread, which would be the end of the core: the
  ## database that does not answer in time (a call that timed out) is `logs_unavailable`, the shim keeps its buffer and sends the batch again; a message that is not a batch is `rejected`.
  let ack =
    try:
      let req = try: some(Protobuf.decode(cast[seq[byte]](body), LogBatch)) except CatchableError: none(LogBatch)
      if req.isNone: LogAck(header: Header(protocol: 1), failure: Failure(code: "rejected", detail: "not a batch of the log"))
      else: handleBatch(c, co, req.get)
    except Exception as e:
      stderr.writeLine "core: log ingest: " & $e.name & ": " & e.msg
      LogAck(header: Header(protocol: 1), failure: Failure(code: "logs_unavailable", detail: e.msg))
  wireString(Protobuf.encode(ack))

proc answerStepReport*(c: var RqClient; master, profileId, body: string): string =
  ## The same for StepReport: a report that cannot be recorded now is `retry_later`, the shim does not exit and asks again.
  let ack =
    try:
      let rep = Protobuf.decode(cast[seq[byte]](body), StepReport)
      if rep.request == "secrets": handleSecretsRequest(c, rep, master) else: handleStepReport(c, rep, profileId)
    except Exception as e:
      stderr.writeLine "core: step report: " & $e.name & ": " & e.msg
      StepReportAck(header: Header(protocol: 1), accepted: false, may_exit: false, disposition: "retry_later", failure: Failure(code: "unavailable", detail: e.msg))
  wireString(Protobuf.encode(ack))

proc answerStatus*(c: var RqClient; body: string): string =
  ## The answer to one status report (D-75), encoded: recorded, or `retry_later` (the database does not answer; the next report carries the newer state), or `rejected` (not a report).
  let ack =
    try:
      let req = try: some(Protobuf.decode(cast[seq[byte]](body), StatusReport)) except CatchableError: none(StatusReport)
      if req.isNone or req.get.status.state_json.len == 0:
        StatusAck(header: Header(protocol: 1), failure: Failure(code: "rejected", detail: "not a report of the shim's state"))
      else:
        applyStatus(c, req.get.step, req.get.status)
        StatusAck(header: Header(protocol: 1))
    except Exception as e:
      stderr.writeLine "core: status: " & $e.name & ": " & e.msg
      StatusAck(header: Header(protocol: 1), failure: Failure(code: "retry_later", detail: e.msg))
  wireString(Protobuf.encode(ack))

var
  statusLock, ingestLock, reportLock: Lock
  statusC, ingestC, reportC: RqClient
  ingestCo: Collector
  reportMaster, reportProfile: string
initLock(statusLock)
initLock(ingestLock)
initLock(reportLock)

proc statusHandler(ctx: var ServerContext; req: seq[byte]): seq[byte] {.nimcall, gcsafe, raises: [CatchableError].} =
  {.cast(gcsafe).}:
    {.cast(raises: [CatchableError]).}:
      withLock statusLock: result = toBytes(answerStatus(statusC, toStr(req)))

proc ingestHandler(ctx: var ServerContext; req: seq[byte]): seq[byte] {.nimcall, gcsafe, raises: [CatchableError].} =
  {.cast(gcsafe).}:
    {.cast(raises: [CatchableError]).}:
      withLock ingestLock: result = toBytes(answerLogBatch(ingestC, ingestCo, toStr(req)))

proc reportHandler(ctx: var ServerContext; req: seq[byte]): seq[byte] {.nimcall, gcsafe, raises: [CatchableError].} =
  {.cast(gcsafe).}:
    {.cast(raises: [CatchableError]).}:
      withLock reportLock: result = toBytes(answerStepReport(reportC, reportMaster, reportProfile, toStr(req)))

proc serveStatus*(rqliteUrl, certs: string; port: int) {.thread.} =
  ## D-75: the state, the heartbeat and the metrics of the shims, on a port and a thread of their own, so that a database that is slow delays these and not the log.
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    statusC = newRq(rqliteUrl)
    var srv = startReloading(port, certs, statusMethod, statusHandler)
    while not stopServers.load:
      beat(bStatus)
      sleep 200
      if srv.refresh(): echo "core: Status restarted with the new keys"
    srv.stop()

proc serveBookkeeping*(rqliteUrl: string) {.thread.} =
  ## D-75: writes the row of `step_attempts` of each stream the log has opened (the first batch only notes it), apart from the log. A database that does not answer is tried again a second later;
  ## the final report of the step writes the row itself if this has not (`handleStepReport`).
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(rqliteUrl)
    while not stopServers.load:
      beat(bLogBook)
      var key: StreamKey
      var have = false
      withLock streamsLock:
        if bookQueue.len > 0:
          key = bookQueue[0]
          bookQueue.delete(0)
          have = true
      if not have:
        sleep 100
        continue
      var live = false
      withLock streamsLock: live = key in streams and not streams[key].opened
      if not live: continue
      try:
        discard freshness(c, key, open = true)     # resolves the step and writes the row of `step_attempts` (unless this is a ghost)
        withLock streamsLock:
          if key in streams: streams[key].opened = true
      except CatchableError as e:
        stderr.writeLine "core: log stream " & key.runId & "/" & $key.seq & ": " & e.msg
        withLock streamsLock: bookQueue.add key       # tried again
        sleep 1000

proc serveLogIngest*(co: Collector; certs: string; port: int) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    ingestC = newRq(co.rqliteUrl)
    ingestCo = co
    var srv = startReloading(port, certs, logIngestMethod, ingestHandler)
    while not stopServers.load:
      beat(bLogIngest)
      sleep 200
      if srv.refresh(): echo "core: LogIngest restarted with the new keys"
    srv.stop()

proc serveStepReport*(rqliteUrl, certs: string; port: int; profileId: string) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    reportC = newRq(rqliteUrl)
    reportMaster = coreSecretKey(certs)
    reportProfile = profileId
    var srv = startReloading(port, certs, stepReportMethod, reportHandler)
    while not stopServers.load:
      beat(bStepReport)
      sleep 200
      if srv.refresh(): echo "core: StepReport restarted with the new keys"
    srv.stop()
