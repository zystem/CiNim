## docs/database.md, 5.3 and 12.4 (step M4), NFR-001: `run_live` ends with its run, for every way a run ends, through the core's own code against a real rqlite (a cluster of two nodes: CINIM_RQLITE_URL).
## After each of them the run has no row in `run_live`, its own row is complete (`steps_total`, `steps_failed`, `journal_tip`, `lease_attempt`), and the chain of its journal checks against `runs.journal_tip`.
## A run that is run again gets a live row back, with the position of its journal and a lease counter that goes on (a token of its first life is worth nothing in the second).
import std/[unittest, json, os, strutils, times, options]
import common/rqlite
import core/[schema, scheduler, runlease, journalchain, journaldb, retrypolicy, approvals]

let url = getEnv("CINIM_RQLITE_URL")
const master = "master"

suite "NFR-001 run_live ends with its run":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns")
    proc now(): int64 = getTime().toUnix()
    proc scalar(sql: string; args: varargs[string]): string =
      var st = newJArray()
      st.add %sql
      for a in args: st.add %a
      let v = c.query(%*[st])["results"][0]{"values"}
      if v == nil or v.len == 0: "" elif v[0][0].kind == JString: v[0][0].getStr else: $v[0][0]
    proc liveRows(run: string): int = parseInt(scalar("SELECT count(*) FROM run_live WHERE run_id = ?", run))
    proc stateOf(run: string): string = scalar("SELECT state FROM runs WHERE id = ?", run)
    proc stepsOf(run: string): tuple[total, failed: int] =
      (parseInt(scalar("SELECT steps_total FROM runs WHERE id = ?", run)), parseInt(scalar("SELECT steps_failed FROM runs WHERE id = ?", run)))
    proc tipOf(run: string): string = scalar("SELECT journal_tip FROM runs WHERE id = ?", run)
    proc addStep(run: string; ordinal: int; state: string; exit = 0) =
      discard c.execute(%*[["INSERT OR IGNORE INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, ?, 'RUNNING', ?)", newId(), run, "job-" & $(ordinal + 1), defaultProfile]])
      discard c.execute(%*[["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at, finished_at) " &
        "VALUES (?, 't1', ?, (SELECT id FROM jobs WHERE run_id = ? AND key = ?), ?, 'sh', ?, ?, 'alpine', ?, '', 1, 1)", newId(), run, run, "job-" & $(ordinal + 1), ordinal, state, defaultProfile, "cmd" & $ordinal],
        ["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, exit_code) VALUES (?, ?, 1, 't1', ?)", run, ordinal, exit]])
    proc journalStep(run: string; ordinal: int; exit = 0) =
      doAssert c.appendRow(run, "s" & $ordinal, "job_sh", "job-" & $(ordinal + 1) & "\talpine\t\t\tcmd" & $ordinal, $exit & "\n")
    proc runWith(okSteps, failedSteps: int): string =
      ## a run with `okSteps` steps that succeeded and `failedSteps` that failed, each with a record in its journal
      result = co.createRun("return 1", "t1", defaultProfile)
      for i in 0 ..< okSteps + failedSteps:
        addStep(result, i, (if i < okSteps: "OK" else: "FAILED"), (if i < okSteps: 0 else: 1))
        journalStep(result, i, (if i < okSteps: 0 else: 1))
    template complete(run: string; steps: tuple[total, failed: int]; attempt = 1) =
      ## a template and not a proc: a `check` in a proc does not fail the test that called it
      ## the run has ended in the way this test made it end
      check liveRows(run) == 0
      check stepsOf(run) == steps
      check scalar("SELECT lease_attempt FROM runs WHERE id = ?", run) == $attempt
      let rows = c.readRows(run)
      check rows.len > 0 and tipOf(run) == rows[^1].hash
      check checkChain(rows, tipOf(run)).verdict == cvOk
    proc leased(run: string): string =
      result = c.takeRunLease(master, run, "exec-a")
      doAssert result.len > 0

    test "NFR-001 the executor finishes the run (OK, FAILED, or an error of the platform): the live row is gone, the totals and the tip are written":
      for (wire, name) in [(RUN_STATE_OK, "OK"), (RUN_STATE_FAILED, "FAILED"), (RUN_STATE_UNSPECIFIED, "INFRASTRUCTURE_ERROR")]:
        let r = runWith(2, 1)
        let tok = leased(r)
        check liveRows(r) == 1
        discard handleFinish(c, FinishRun(run_id: r, state: wire, lease_token: tok, code: "x", message: "m"), master)
        check stateOf(r) == name
        r.complete((3, 1))

    test "NFR-001 a person cancels the run: the run is ABORTED, its steps that were under way too, and nothing of the live row is left":
      let r = runWith(1, 0)
      addStep(r, 5, "RUNNING")
      discard leased(r)
      check c.abortRun(r, now()).outcome == coAborted
      r.complete((2, 0))
      check scalar("SELECT state FROM steps WHERE run_id = ? AND ordinal = 5", r) == "ABORTED"

    test "NFR-001 a step is lost beyond its retries: the run is INFRASTRUCTURE_ERROR, with the lost step counted as failed":
      let r = runWith(1, 0)
      addStep(r, 1, "RUNNING")
      discard c.execute(%*[["UPDATE runs SET state = 'RUNNING' WHERE id = ?", r]])
      applyTransition(c, defaultPolicy(), PodTransition(step: StepRef(run_id: r, seq: 1, attempt: 1), state: STEP_STATE_LOST, termination_reason: "pod_rejected"))
      check stateOf(r) == "INFRASTRUCTURE_ERROR"
      r.complete((2, 1), attempt = 0)

    test "NFR-001 the journal does not check when the run is leased: the run ends INFRASTRUCTURE_ERROR (journal_corrupt) and its live row goes":
      let r = runWith(2, 0)
      discard c.execute(%*[["UPDATE run_journal SET result = '0' || char(10) || 'x' WHERE run_id = ? AND seq = 1", r]])
      check grantLease(c, master, r, "exec-t", @[1]).isNone
      check stateOf(r) == "INFRASTRUCTURE_ERROR" and scalar("SELECT fail_code FROM runs WHERE id = ?", r) == "journal_corrupt"
      check liveRows(r) == 0 and stepsOf(r) == (2, 0)
      check scalar("SELECT lease_attempt FROM runs WHERE id = ?", r) == "1"

    test "NFR-001 the time to be approved runs out, and nobody is left who could approve: the run ends and the live row goes":
      let a = co.createRun("return 1", "t1", defaultProfile)
      let b = co.createRun("return 1", "t1", defaultProfile)
      for r in [a, b]: discard c.execute(%*[["UPDATE runs SET state = 'WAITING', approval_required = 1, approval_deadline = ? WHERE id = ?", (now() - 5) * 1000, r]])
      discard c.execute(%*[["UPDATE runs SET approval_deadline = 0 WHERE id = ?", b]])        # b has no time limit: only that nobody could approve it ends it
      check c.sweepApprovals(now()) >= 1
      check stateOf(a) == "TIMED_OUT" and liveRows(a) == 0 and scalar("SELECT fail_code FROM runs WHERE id = ?", a) == "approval_timeout"
      check stateOf(b) == "ABORTED" and liveRows(b) == 0 and scalar("SELECT fail_code FROM runs WHERE id = ?", b) == "no_approvers"

    test "NFR-001 a person rejects the run: ABORTED, and the live row goes":
      let r = co.createRun("return 1", "t1", defaultProfile)
      discard c.execute(%*[["UPDATE runs SET state = 'WAITING', approval_required = 1 WHERE id = ?", r]])
      check c.answerApproval(r, "boss", "reject", "no", now()).outcome == aoRejected
      check stateOf(r) == "ABORTED" and liveRows(r) == 0

    test "NFR-001 a run that is ABORTED when it is made (nobody could approve it) never has a live row":
      let r = co.createRun("return 1", "t1", defaultProfile, approval = ApprovalSpec(required: 1, timeoutSeconds: 60))
      check stateOf(r) == "ABORTED" and liveRows(r) == 0
      check stepsOf(r) == (0, 0)

    test "NFR-001 a run that goes on has its live row, and a move that is not an end leaves it":
      let r = co.createRun("return 1", "t1", defaultProfile)
      discard leased(r)
      check stateOf(r) == "RUNNING" and liveRows(r) == 1
      check c.query(%*[["SELECT journal_tip, lease_attempt FROM runs WHERE id = ?", r]])["results"][0]["values"][0] == %*["", 0]

    test "NFR-001 a late record for a run that has ended is not written (the chain of the run stays what its tip says), and a late result of a step still ends the step":
      let r = runWith(1, 0)
      addStep(r, 1, "RUNNING")
      let tok = leased(r)
      discard handleFinish(c, FinishRun(run_id: r, state: RUN_STATE_FAILED, lease_token: tok, code: "x", message: "m"), master)
      let tip = tipOf(r)
      check not c.appendRow(r, "s9", "job_sh", "job-9\talpine\t\t\tcmd9", "0\n")
      check c.readRows(r).len == 1 and tipOf(r) == tip
      applyTransition(c, defaultPolicy(), PodTransition(step: StepRef(run_id: r, seq: 1, attempt: 1), state: STEP_STATE_OK, exit_code: 0, termination_reason: "ok"))
      check scalar("SELECT state FROM steps WHERE run_id = ? AND ordinal = 1", r) == "OK"
      check scalar("SELECT exit_code FROM step_attempts WHERE run_id = ? AND ordinal = 1", r) == "0"
      check tipOf(r) == tip and checkChain(c.readRows(r), tip).verdict == cvOk

    test "NFR-001 PIP-015 a run that ended FAILED is run again: its live row comes back with the position of its journal and the lease counter it had, and a token of its first life is refused":
      let r = runWith(1, 1)
      let first = leased(r)                                   # attempt 1
      discard handleFinish(c, FinishRun(run_id: r, state: RUN_STATE_FAILED, lease_token: first, code: "x", message: "m"), master)
      let tipBefore = tipOf(r)
      check liveRows(r) == 0
      check c.retryRun(r, now()).outcome == roRetried
      check stateOf(r) == "RUNNING" and liveRows(r) == 1
      check scalar("SELECT journal_seq FROM run_live WHERE run_id = ?", r) == "3"          # two steps and the record of the retry
      check scalar("SELECT lease_attempt FROM run_live WHERE run_id = ?", r) == "1"
      check checkChain(c.readRows(r), scalar("SELECT journal_tip FROM run_live WHERE run_id = ?", r)).verdict == cvOk
      check tipOf(r) == tipBefore                            # what the run keeps is of its first end, until it ends again
      let second = leased(r)
      check second.startsWith("2.") and second != first
      check handleCall(c, co, HostCall(run_id: r, lease_token: first, seq: 0, key: "now#0", kind: "now"), master).body.kind == ExecutorResponseBodyKind.failure
      discard c.execute(%*[["UPDATE steps SET state = 'OK' WHERE run_id = ?", r]])
      discard handleFinish(c, FinishRun(run_id: r, state: RUN_STATE_OK, lease_token: second, code: "", message: ""), master)
      check stateOf(r) == "OK" and liveRows(r) == 0
      check scalar("SELECT lease_attempt FROM runs WHERE id = ?", r) == "2"
      check stepsOf(r) == (2, 0)
      check checkChain(c.readRows(r), tipOf(r)).verdict == cvOk and tipOf(r) != tipBefore

    test "NFR-001 two retries of one run at once are one retry, and a retry of a run that is not over leaves no live row behind":
      let r = runWith(1, 1)
      discard c.execute(%*[["UPDATE runs SET state = 'FAILED', fail_code = 'x', finished_at = 1 WHERE id = ?", r]])
      check c.retryRun(r, now()).outcome == roRetried
      check c.retryRun(r, now()).outcome in [roNotRetryable]
      check liveRows(r) == 1
      let q = co.createRun("return 1", "t1", defaultProfile)
      check c.retryRun(q, now()).outcome == roNotRetryable
      check liveRows(q) == 1 and stateOf(q) == "QUEUED"
