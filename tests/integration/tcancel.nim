## RUN-006: cancelling a run (against a real rqlite). The run ends as ABORTED, its steps that have not ended are ABORTED, its lease is given back, the Pods of those
## steps are wanted no more (the controller removes them at its next poll), and a late report about such a step changes nothing. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, times]
import common/rqlite
import core/[schema, scheduler, retrypolicy]

let url = getEnv("CINIM_RQLITE_URL")

suite "RUN-006 cancelling a run":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns")
    proc addStep(run: string; ordinal: int; state: string) =
      let jobId = newId()
      discard c.execute(%*[["INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, ?, 'RUNNING', ?)", jobId, run, "j" & $ordinal, defaultProfile]])
      discard c.execute(%*[["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at) " &
        "VALUES (?, 't1', ?, ?, ?, 'sh', ?, ?, 'alpine', 'true', '', '1')", newId(), run, jobId, ordinal, state, defaultProfile]])
    proc stepState(run: string; ordinal: int): string =
      c.query(%*[["SELECT state FROM steps WHERE run_id = ? AND ordinal = ?", run, ordinal]])["results"][0]["values"][0][0].getStr
    proc runState(run: string): string =
      c.query(%*[["SELECT state FROM runs WHERE id = ?", run]])["results"][0]["values"][0][0].getStr
    proc leaseUntil(run: string): int64 =
      c.query(%*[["SELECT lease_until / 1000 FROM run_live WHERE run_id = ?", run]])["results"][0]["values"][0][0].getBiggestInt
    proc podOf(run: string; ordinal: int): PodInfo =
      PodInfo(step: StepRef(run_id: run, seq: uint32(ordinal), attempt: 1))

    test "the run and its steps that have not ended are cancelled, the lease is given back, a step that has ended stays as it was":
      let r = co.createRun("return 1")
      addStep(r, 0, "OK")
      addStep(r, 1, "RUNNING")
      addStep(r, 2, "STARTING")
      addStep(r, 3, "PENDING")
      discard c.execute(%*[["UPDATE run_live SET lease_until = ? WHERE run_id = ?", (getTime().toUnix() + 60) * 1000, r]])
      let done = c.abortRun(r, getTime().toUnix())
      check done.outcome == coAborted and done.state == "ABORTED"
      check runState(r) == "ABORTED"
      check c.query(%*[["SELECT count(*) FROM run_live WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt == 0          # the lease goes with the live row of a run that has ended (docs/database.md, 5.3)
      check stepState(r, 0) == "OK"
      for i in 1 .. 3: check stepState(r, i) == "ABORTED"
    test "another run is not touched":
      let a = co.createRun("return 1")
      let b = co.createRun("return 1")
      discard c.execute(%*[["UPDATE runs SET state = 'RUNNING' WHERE id IN (?, ?)", a, b]])          # both are being led
      addStep(a, 0, "RUNNING")
      addStep(b, 0, "RUNNING")
      discard c.abortRun(a, getTime().toUnix())
      check runState(b) == "RUNNING" and stepState(b, 0) == "RUNNING"
    test "a run that has ended is left as it is, a run that is not there is not found, and a second cancel says the run has ended":
      let r = co.createRun("return 1")
      discard c.execute(%*[["UPDATE runs SET state = 'OK' WHERE id = ?", r]])
      check c.abortRun(r, getTime().toUnix()) == (coAlreadyFinished, "OK")
      check runState(r) == "OK"
      check c.abortRun("no-such-run", getTime().toUnix()).outcome == coNotFound
      let q = co.createRun("return 1")
      check c.abortRun(q, getTime().toUnix()).outcome == coAborted
      check c.abortRun(q, getTime().toUnix()) == (coAlreadyFinished, "ABORTED")
    test "the Pod of a cancelled step is wanted no more at once, the Pod of a step that is running is wanted":
      let r = co.createRun("return 1")
      addStep(r, 1, "RUNNING")
      addStep(r, 2, "RUNNING")
      discard c.abortRun(r, getTime().toUnix())
      let other = co.createRun("return 1")
      addStep(other, 1, "RUNNING")
      let unwanted = c.unwantedPods(@[podOf(r, 1), podOf(r, 2), podOf(other, 1)])
      check unwanted.len == 2 and unwanted[0].run_id == r and unwanted[1].run_id == r
    test "a report about a cancelled step that arrives later (the Pod ended with a failure) changes neither the step nor the run":
      let r = co.createRun("return 1")
      addStep(r, 1, "RUNNING")
      discard c.abortRun(r, getTime().toUnix())
      applyTransition(c, defaultPolicy(), PodTransition(step: StepRef(run_id: r, seq: 1, attempt: 1), state: STEP_STATE_FAILED, exit_code: 143, termination_reason: "ok"))
      check stepState(r, 1) == "ABORTED" and runState(r) == "ABORTED"
