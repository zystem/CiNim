## Recording the shim's state in rqlite (D-29). The state arrives by two paths - the channel to the core (LogBatch.status, StepReport) and
## the Pod log (read by the job-controller through the Kubernetes API) - as the *same* JSON (common/shimstate.nim), numbered
## by event. This is the one place where either path is applied, so the sources reconcile by construction:
##   - a state replaces what is stored only if its event number is higher (repeats and old news change nothing);
##   - an event that cannot follow the stored one is not applied and is reported (it means a bug or a forged line);
##   - a state about another attempt, or for a step core does not know, changes nothing.
## Alongside the state, steps.state moves starting -> running on the first event past `started`; the final states stay with
## the verdict path (applyTransition / the completion handshake), which compares itself against what is recorded here.
import std/[json, options, times]
import ../common/[rqlite, shimstate, states]
import shimmem

type
  Judgement* = enum
    jApply              ## newer and consistent: store it
    jStale              ## same or lower event number: already known
    jInconsistent       ## newer, but the event cannot follow the stored one
    jWrongAttempt       ## about a different attempt (or run / step) than the one asked about
    jBadState           ## not a state at all

  RecordResult* = object
    judgement*: Judgement
    state*: Option[ShimState]
    movedToRunning*: bool

func judge*(prev: Option[ShimState]; incoming: ShimState; run: string; seq, attempt: int): Judgement =
  ## Pure: what to do with `incoming`, given what is stored (`prev`).
  if incoming.run != run or incoming.seq != seq or incoming.attempt != attempt: return jWrongAttempt
  if prev.isNone: return jApply
  if not newer(prev.get, incoming): return jStale
  if not reachable(prev.get.event, incoming.event): return jInconsistent
  jApply

proc recordShimState*(c: var RqClient; runId: string; seq, attempt: int; stateJson, source: string): RecordResult =
  ## `source`: "channel" | "pod_log" (so the API can say where the picture came from). The state is kept in the memory of the core (`shimmem.nim`, docs/database.md 5.3), and only a change of phase
  ## goes to the database (`step_attempts.shim_last_event`, `shim_last_phase`, the start of the attempt, and `steps.state` from starting to running): the heartbeat of every running step is no write to Raft.
  var incoming: Option[ShimState]
  try: incoming = fromJson(parseJson(stateJson))
  except CatchableError: discard
  if incoming.isNone: return RecordResult(judgement: jBadState)
  let q = c.query(%*[["SELECT attempt FROM steps WHERE run_id = ? AND ordinal = ?", runId, seq]], level = rlWeak)
  let vals = q["results"][0]{"values"}
  if vals == nil or vals.len == 0 or vals[0][0].getInt != attempt:
    return RecordResult(judgement: jWrongAttempt, state: incoming)       # unknown step, or the step has moved on
  var prev: Option[ShimState]
  let stored = shimGet(runId, seq, attempt)
  if stored.found and stored.json.len > 0:
    try: prev = fromJson(parseJson(stored.json))
    except CatchableError: discard
  let j = judge(prev, incoming.get, runId, seq, attempt)
  result = RecordResult(judgement: j, state: incoming)
  if j != jApply: return
  let s = incoming.get
  let now = getTime().toUnix()
  # compare-and-swap on the event number: two paths racing cannot move the stored state backwards
  if not shimPut(runId, seq, attempt, s.n, $s.phase, stateJson, source, now):
    result.judgement = jStale
    return
  if prev.isSome and prev.get.phase == s.phase: return                   # the same phase again: nothing to write
  let r = c.execute(%*[
    ["INSERT OR IGNORE INTO step_attempts (run_id, ordinal, attempt, tenant_id) SELECT id, ?, ?, tenant_id FROM runs WHERE id = ?", seq, attempt, runId],
    ["UPDATE step_attempts SET started_at = CASE WHEN started_at = 0 AND ? <> ? THEN ? ELSE started_at END, shim_last_event = ?, shim_last_phase = ? WHERE run_id = ? AND ordinal = ? AND attempt = ?",
     $s.phase, $spStarting, now * 1000, $s.event, $s.phase, runId, seq, attempt],
    ["UPDATE steps SET state = ?, version = version + 1 WHERE run_id = ? AND ordinal = ? AND attempt = ? AND state = ? AND ? <> ?",
     protoName(ssRunning), runId, seq, attempt, protoName(ssStarting), $s.phase, $spStarting]], transaction = true)
  result.movedToRunning = s.phase != spStarting and r["results"].len > 2 and r["results"][2]{"rows_affected"}.getInt > 0
