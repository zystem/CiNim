## A retry of a run that was archived (docs/database.md, 12.4 step M8 item 3; docs/parallel.md section 11, "A new run that refers to the old one, when the volume is gone").
##
## The rows of an archived run are gone and the database refuses to reopen it (`runs_archived_stays_ended`), so `:retry` cannot run its failed steps again in place. The run is read from its
## **verified archive** (`readArchive`: the SHA-256, the counts and the chain of the journal agree with the database), and a **new** run is made from it, with `runs.retry_of` naming the old one:
## * the script (the bundle), the parameters, the source (repository, commit, path, ref), the project, the profile and `trusted` are the old run's (the run was approved once and its content is the same,
##   so there is no new approval; the actor is the person who retries);
## * a step that **succeeded** is taken as it was: its row (with its attempts, so its log is still read from the stream the attempt names) and its record in the journal, which the new run replays
##   from; a step that did not (failed, lost, timed out, cancelled) has no row and no record, so the script's call of it goes to the host and runs again;
## * of the other records of the journal only `params`, `now`, `random`, `sleep` and `trigger` are taken (a call that must give the same answer on a replay). `retry` is not (it belongs to the
##   old run), and neither are `par_cancel` (the decision to cancel the branches of a failure that has not happened in this run), `lock` and `unlock` (the new run holds no lock), `verify` and `registry`
##   (asked again). The chain of hashes is made again from the first record, so the new journal checks like any other.
## The files of the earlier steps are **not** in the new run (it has a volume of its own). A step that declares artifacts, or has an artifact in the store, refuses the retry (`rrNeedsFiles`): the
## owner's rule is a second confirmation by the person, which is not built.
## The run, its live row, its journal, its jobs, steps and attempts are one transaction, so a retry that fails halfway leaves nothing. A run that is retried already (a run with `retry_of` = this one that
## has not ended) is not retried again: the guard is in the same statement that makes the run.
import std/[json, strutils, tables]
import ../common/[rqlite, states, ids]
import journalchain, archive, objectstore, bundles, workkick

type
  RerunOutcome* = enum
    rrMade, rrNotArchived, rrNotRetryable, rrNothingToRetry, rrArchiveBad, rrNoScript, rrNeedsFiles, rrAlreadyRetrying

  RerunPlan* = object
    failed*: bool                    ## a step failed, was lost or timed out: there is something to run again
    reused*: seq[int]                ## the steps (their `ordinal`) that succeeded and are taken as they were
    rerun*: seq[int]                 ## the steps that existed and did not succeed: they run again
    withFiles*: seq[int]             ## of `reused`, the ones that declare artifacts
    journal*: seq[Row]               ## the records of the new journal, numbered from 0 and chained

  RerunResult* = object
    outcome*: RerunOutcome
    runId*: string                   ## the new run (rrMade)
    why*: string                     ## the problem of the archive (rrArchiveBad), or what the state is (rrNotRetryable)
    reused*, rerun*: seq[int]

const
  takenKinds* = ["params", "now", "random", "sleep", "trigger"]
    ## the kinds of record other than a step's that a retry takes over: a replay must give the same answer to them
  retryableStates = ["FAILED", "INFRASTRUCTURE_ERROR", "TIMED_OUT"]
  finalStates = "('OK', 'FAILED', 'ABORTED', 'SKIPPED', 'TIMED_OUT', 'INFRASTRUCTURE_ERROR')"

func ordinalOf(row: JsonNode): int = row{"ordinal"}.getInt

proc planRerun*(view: ArchiveView): RerunPlan =
  ## What the new run takes of an archive that was read and checked. Pure: the rows are those of the archive.
  var keyOfOrdinal = initTable[string, int]()           # the key of the answer a succeeded step has in the old journal -> its ordinal
  for s in view.steps:
    let o = s.ordinalOf
    let st = s{"state"}.getStr
    if st == protoName(ssOk):
      result.reused.add o
      keyOfOrdinal[stepKeyOf(o, s{"retries"}.getInt)] = o
      if hasArtifacts(s{"opts"}.getStr): result.withFiles.add o
    else:
      result.rerun.add o
      if st in [protoName(ssFailed), protoName(ssLost), protoName(ssTimedOut)]: result.failed = true
  var prev = ""
  for j in view.journal:
    if j{"seq"}.getInt < 0: continue
    let kind = j{"kind"}.getStr
    var key = j{"call_key"}.getStr
    if kind == "job_sh":
      if key notin keyOfOrdinal: continue               # a step that did not succeed, an answer that a retry superseded, a cancelled step
      key = stepKeyOf(keyOfOrdinal[key], 0)             # the new run has not retried it: the key of its first answer
    elif kind notin takenKinds: continue
    var r = Row(seq: result.journal.len, key: key, kind: kind, payload: j{"payload"}.getStr, result: j{"result"}.getStr)
    r.hash = chainHash(prev, r)
    prev = r.hash
    result.journal.add r

proc str(row: JsonNode; k: string): string = row{k}.getStr
proc num(row: JsonNode; k: string): int64 = row{k}.getBiggestInt

proc rerunArchived*(c: var RqClient; ss: StoreSet; oldId, actor: string; now: int64): RerunResult =
  ## Make a new run from the archive of `oldId`; see the top of the file. `now` is in seconds.
  let view = c.readArchive(ss, oldId)
  if not view.found: return RerunResult(outcome: rrNotArchived)
  if not view.ok: return RerunResult(outcome: rrArchiveBad, why: view.problem)
  let old = view.runRow
  let state = old.str("state")
  if state notin retryableStates: return RerunResult(outcome: rrNotRetryable, why: state)
  let plan = planRerun(view)
  if not plan.failed: return RerunResult(outcome: rrNothingToRetry, reused: plan.reused, rerun: plan.rerun)
  if view.bundle == nil or view.bundle.kind != JObject or view.bundle.str("digest") != old.str("bundle_digest"):
    return RerunResult(outcome: rrNoScript)
  var files = plan.withFiles
  let stored = c.query(%*[["SELECT step_ordinal FROM artifacts WHERE run_id = ?", oldId]])["results"][0]{"values"}
  if stored != nil:
    for v in stored:
      if v[0].getInt in plan.reused and v[0].getInt notin files: files.add v[0].getInt
  if files.len > 0: return RerunResult(outcome: rrNeedsFiles, why: "steps " & $files, reused: plan.reused, rerun: plan.rerun)
  let id = newId()
  let ms = now * 1000
  var batch = newJArray()
  let b = view.bundle
  batch.add bundleStatement(b.str("digest"), b.str("source"), b{"api_version"}.getInt, now, b.str("module_digests"), b.str("runtime_version"))
  # the run: written only if no retry of the old run is under way (the guard is in the statement); everything after it selects from `runs` by the new id, so it is written only where the run is
  batch.add %*["INSERT INTO runs (id, tenant_id, group_id, trigger_id, parent_run_id, parent_key, actor_id, profile_id, bundle_digest, source_repository, source_commit, source_path, source_ref, source_base, " &
    "params, api_version, trusted, verified, approval_required, approval_deadline, state, fail_code, fail_message, created_at, updated_at, finished_at, version, retry_of) " &
    "SELECT ?, ?, ?, '', '', '', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0, 'QUEUED', '', '', ?, ?, 0, 1, ? " &
    "WHERE NOT EXISTS (SELECT 1 FROM runs WHERE retry_of = ? AND state NOT IN " & finalStates & ")",
    id, old.str("tenant_id"), old.str("group_id"), actor, old.str("profile_id"), old.str("bundle_digest"), old.str("source_repository"), old.str("source_commit"), old.str("source_path"),
    old.str("source_ref"), old.str("source_base"), old.str("params"), old{"api_version"}.getInt, old{"trusted"}.getInt, ms, ms, oldId, oldId]
  batch.add %*["INSERT INTO run_live (run_id, tenant_id, profile_id, journal_seq, journal_tip) SELECT id, tenant_id, profile_id, ?, ? FROM runs WHERE id = ?",
    plan.journal.len, (if plan.journal.len > 0: plan.journal[^1].hash else: ""), id]
  for r in plan.journal:
    batch.add %*["INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, fingerprint, payload, result, created_at, hash) SELECT id, ?, tenant_id, ?, ?, '', ?, ?, ?, ? FROM runs WHERE id = ?",
      r.seq, r.key, r.kind, r.payload, r.result, ms, r.hash, id]
  var jobOf = initTable[string, string]()                # the job of an old step -> the job made for the new run
  for s in view.steps:
    if s.ordinalOf notin plan.reused: continue
    let oldJob = s.str("job_id")
    if oldJob in jobOf: continue
    jobOf[oldJob] = newId()
    for j in view.jobs:
      if j.str("id") == oldJob:
        batch.add %*["INSERT INTO jobs (id, tenant_id, run_id, key, attempt, state, profile_id) SELECT ?, tenant_id, id, ?, ?, ?, profile_id FROM runs WHERE id = ?",
          jobOf[oldJob], j.str("key"), j{"attempt"}.getInt, j.str("state"), id]
  for s in view.steps:
    if s.ordinalOf notin plan.reused: continue
    batch.add %*["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, profile, profile_id, image, command, opts, state, wait_reason, attempt, retries, priority, not_before, claimed_at, created_at, finished_at, version) " &
      "SELECT ?, tenant_id, id, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, 1 FROM runs WHERE id = ?",
      newId(), jobOf[s.str("job_id")], s.ordinalOf, s.str("type"), s.str("profile"), s.str("profile_id"), s.str("image"), s.str("command"), s.str("opts"), s.str("state"), s.str("wait_reason"),
      s{"attempt"}.getInt, s{"priority"}.getInt, s.num("not_before"), s.num("claimed_at"), s.num("created_at"), s.num("finished_at"), id]
  for a in view.attempts:
    if a.ordinalOf notin plan.reused: continue
    batch.add %*["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, controller_id, pod_name, started_at, finished_at, exit_code, termination, pod_reason, pod_message, pod_diag, shim_last_event, shim_last_phase, log_index, line_count) " &
      "SELECT id, ?, ?, tenant_id, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? FROM runs WHERE id = ?",
      a.ordinalOf, a{"attempt"}.getInt, a.str("controller_id"), a.str("pod_name"), a.num("started_at"), a.num("finished_at"), (if a{"exit_code"}.kind == JNull: newJNull() else: %a{"exit_code"}.getBiggestInt),
      a.str("termination"), a.str("pod_reason"), a.str("pod_message"), a.str("pod_diag"), a.str("shim_last_event"), a.str("shim_last_phase"), a.str("log_index"), a{"line_count"}.getInt, id]
  let done = c.execute(batch, transaction = true)
  if done["results"][1]{"rows_affected"}.getInt == 0: return RerunResult(outcome: rrAlreadyRetrying)
  kickProfile(old.str("profile_id"))
  RerunResult(outcome: rrMade, runId: id, reused: plan.reused, rerun: plan.rerun)
