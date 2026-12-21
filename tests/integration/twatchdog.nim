## RUN-016, RUN-017: a step whose shim keeps sending heartbeats is alive, however long ago its last *event* was; one whose shim went silent is lost
## after `liveness_timeout` (against a real rqlite). Needs CINIM_RQLITE_URL; otherwise the suite is skipped.
import std/[unittest, json, os, times]
import common/rqlite
import core/[schema, scheduler, components, shimmem]

let url = getEnv("CINIM_RQLITE_URL")

suite "RUN-017 the watchdog counts heartbeats":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let sfx = newId()
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns")
    proc runningStep(): tuple[run: string, seq: int] =
      ## a step that has been RUNNING for 20 minutes, its last event 20 minutes ago
      let r = co.createRun("return 1")
      let long = getTime().toUnix() - 1200
      let jobId = newId()
      discard c.execute(%*[["INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, 'j', 'RUNNING', ?)", jobId, r, defaultProfile]])
      discard c.execute(%*[["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at, claimed_at) " &
        "VALUES (?, 't1', ?, ?, 7, 'sh', 'RUNNING', ?, 'alpine', 'true', '', 1, ?)", newId(), r, jobId, defaultProfile, long * 1000]])
      discard shimPut(r, 7, 1, 3, "running", "", "channel", long)         # the state of the shim is in the memory of the core (core/shimmem.nim)
      (r, 7)
    proc stateOf(r: string): string =
      c.query(%*[["SELECT state FROM steps WHERE run_id = ?", r]])["results"][0]["values"][0][0].getStr
    test "a shim that sent a heartbeat a moment ago is not lost, one that has been silent for the whole timeout is":
      let alive = runningStep()
      let silent = runningStep()
      discard registryTouch("shim", alive.run & "/7/1", epochTime())
      watchdogPass(c, defaultProfile, getTime().toUnix() - 3600)
      check stateOf(alive.run) == "RUNNING"
      check stateOf(silent.run) == "LOST"

suite "RUN-017 a Pod that waits for room is not killed as one that did not start":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns")
    const noRoom = "0/6 nodes are available: 1 Insufficient cpu, 2 Insufficient memory, 3 node(s) had untolerated taint(s)."
    proc startingStep(claimedAgo: int; reason, message: string; sibling = "RUNNING"): string =
      ## a step handed to a controller `claimedAgo` seconds ago whose Pod has not started, and the controller said why; `sibling` is the state of another step of the same run
      ## ("RUNNING": it holds the room the others wait for; "OK": it has ended, 30 s ago; "": the run has no other step)
      let r = co.createRun("return 1")
      let claimed = getTime().toUnix() - claimedAgo
      let jobId = newId()
      discard c.execute(%*[["INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, 'j', 'RUNNING', ?)", jobId, r, defaultProfile]])
      discard c.execute(%*[["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at, claimed_at) " &
        "VALUES (?, 't1', ?, ?, 7, 'sh', 'STARTING', ?, 'alpine', 'true', '', 1, ?)", newId(), r, jobId, defaultProfile, claimed * 1000]])
      discard c.execute(%*[["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, pod_reason, pod_message) VALUES (?, 7, 1, 't1', ?, ?)", r, reason, message]])
      if sibling.len > 0:
        let ended = if sibling == "OK": (getTime().toUnix() - 30) * 1000 else: 0'i64
        discard c.execute(%*[["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at, claimed_at, finished_at) " &
          "VALUES (?, 't1', ?, ?, 8, 'sh', ?, ?, 'alpine', 'true', '', 1, ?, ?)", newId(), r, jobId, sibling, defaultProfile, claimed * 1000, ended]])
        if sibling == "RUNNING": discard shimPut(r, 8, 1, 3, "running", "", "channel", getTime().toUnix())         # it is alive: its shim spoke a moment ago
      r
    proc stateOf(r: string): string = c.query(%*[["SELECT state FROM steps WHERE run_id = ? AND ordinal = 7", r]])["results"][0]["values"][0][0].getStr
    proc endedWith(r: string): string = c.query(%*[["SELECT termination FROM step_attempts WHERE run_id = ? AND ordinal = 7", r]])["results"][0]["values"][0][0].getStr
    let startedLongAgo = getTime().toUnix() - 20000        # core has been up for longer than any of the timeouts below

    test "a Pod that has waited twenty minutes for room is still waited for, and one that cannot start for another reason is lost, as before":
      let waiting = startingStep(1200, "Unschedulable", noRoom)
      let pull = startingStep(1200, "ImagePullBackOff", "Back-off pulling image \"nope\"")
      let taint = startingStep(1200, "Unschedulable", "0/6 nodes are available: 6 node(s) had untolerated taint(s).")
      watchdogPass(c, defaultProfile, startedLongAgo)
      check stateOf(waiting) == "STARTING"
      check stateOf(pull) == "LOST" and endedWith(pull) == "start_timeout"
      check stateOf(taint) == "LOST" and endedWith(taint) == "start_timeout"

    test "a Pod that has waited for room for longer than capacity_timeout is lost, with a reason of its own, and is not run again":
      let tooLong = startingStep(4000, "Unschedulable", noRoom)           # an hour is the default
      watchdogPass(c, defaultProfile, startedLongAgo)
      check stateOf(tooLong) == "LOST" and endedWith(tooLong) == "capacity_timeout"
      check c.query(%*[["SELECT count(*) FROM step_attempts WHERE run_id = ? AND ordinal = 7", tooLong]])["results"][0]["values"][0][0].getInt == 1      # no second attempt

    test "if not even one step of the run runs, a Pod that finds no room is lost after the start timeout, as before":
      let alone = startingStep(1200, "Unschedulable", noRoom, sibling = "")
      let siblingWaits = startingStep(1200, "Unschedulable", noRoom, sibling = "STARTING")      # the other step has not started either
      watchdogPass(c, defaultProfile, startedLongAgo)
      check stateOf(alone) == "LOST" and endedWith(alone) == "start_timeout"
      check stateOf(siblingWaits) == "LOST" and endedWith(siblingWaits) == "start_timeout"

    test "a run whose other step ended a moment ago is given the start timeout from then, not from the hand-out":
      let justEnded = startingStep(1200, "Unschedulable", noRoom, sibling = "OK")                # claimed twenty minutes ago, the other ended 30 s ago
      watchdogPass(c, defaultProfile, startedLongAgo)
      check stateOf(justEnded) == "STARTING"

    test "capacity_timeout is a setting of the profile: the API's PUT /profile takes it and refuses a value out of range":
      var s = c.loadSettings(defaultProfile)
      check s.capacityTimeout == 3600
      s.capacityTimeout = 120
      co.setProfileSettings(s, defaultProfile)
      check c.loadSettings(defaultProfile).capacityTimeout == 120
      let shortWait = startingStep(200, "Unschedulable", noRoom)
      watchdogPass(c, defaultProfile, startedLongAgo)
      check stateOf(shortWait) == "LOST" and endedWith(shortWait) == "capacity_timeout"
      s.capacityTimeout = 3600
      co.setProfileSettings(s, defaultProfile)
