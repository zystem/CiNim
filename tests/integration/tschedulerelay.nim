## NFR-001, TRG-001: the firing of a schedule (core/triggers.nim: fireSchedules, fire; core/scheduler.nim: createRun with a ScheduleClaim) when rqlite's forwarding does to a call what a cluster can
## do to one that is forwarded to a leader: applies it twice, loses the answer of one that was applied, or refuses one that was not (tests/support/rqrelay.nim makes it on purpose; the owner's rule of
## 2026-12-09). Before, the claim of the minute (the move of `last_fired_at`) was a call of its own and the run another: a claim whose answer was lost, or a core that stopped between the two,
## lost the firing. Now the claim is the first statement of the transaction that makes the run, and the run is written only where the claim was made. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils, times]
import common/rqlite
import core/[schema, scheduler, triggers]
import ../support/rqrelay

let url = getEnv("CINIM_RQLITE_URL")

suite "NFR-001 the firing of a schedule under what rqlite's forwarding does to a call":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)                    # reads and the plain setup: straight to rqlite
    migrate(c)
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let port = 24000 + getCurrentProcessId() mod 400          # below the kernel's own range (32768); asked for free by startRelay
    startRelay(port, url)
    let sfx = newId()[^6 .. ^1].toLowerAscii
    let slug = "sr" & sfx
    let orgId = c.addOrganization(slug, "Schedule relay")
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns", orgPrefix: "cinim-001", orgShard: "")
    let viaRelay = Core(rqliteUrl: "http://127.0.0.1:" & $port, profileId: defaultProfile, namespace: "cinim-default-ns", orgPrefix: "cinim-001", orgShard: "")
    let now = getTime().toUnix()
    let due = (now div 60) * 60                 # the minute the schedule `* * * * *` fires at now
    var n = 0
    proc newSchedule(): TriggerRow =
      ## a schedule that last fired five minutes ago, so that one firing is due
      inc n
      let made = c.createTrigger(orgId, TriggerSpec(name: "s" & $n, kind: "schedule", schedule: "* * * * *", script: "return 1", concurrency: "parallel", enabled: true), now)
      discard c.execute(%*[["UPDATE triggers SET last_fired_at = ? WHERE id = ?", (now - 300) * 1000, made.id]])
      c.getTriggerById(made.id).row
    proc runsOf(t: TriggerRow): seq[string] =
      let v = c.query(%*[["SELECT id FROM runs WHERE trigger_id = ? ORDER BY id", t.id]])["results"][0]{"values"}
      if v != nil:
        for r in v: result.add r[0].getStr
    proc clockOf(t: TriggerRow): TriggerRow = c.getTriggerById(t.id).row
    proc look(core: Core): int =
      ## a look at the clock, as the loop of the core makes it; it fires the schedules of the whole database, so the checks below count the runs of the trigger under test
      core.fireSchedules(now)

    test "NFR-001 the control: a schedule that is due starts one run, the clock moves with it, and the next look starts none":
      setRelay(url, rmPass)
      let t = newSchedule()
      check viaRelay.look() >= 1
      let runs = runsOf(t)
      check runs.len == 1
      let after = clockOf(t)
      check after.lastFiredAt == due and after.lastRunId == runs[0] and after.lastResult == "started"
      discard viaRelay.look()
      check runsOf(t) == runs

    test "NFR-001 a claim whose answer was lost: the run is there, the clock has moved, and the next look does not start a second":
      let t = newSchedule()
      setRelay(url, rmLostAnswer, "UPDATE triggers SET last_fired_at")
      discard viaRelay.look()
      check matchedCount() >= 1
      setRelay(url, rmPass)
      let runs = runsOf(t)
      check runs.len == 1
      check clockOf(t).lastFiredAt == due and clockOf(t).lastRunId == runs[0]
      discard viaRelay.look()
      check runsOf(t) == runs

    test "NFR-001 a claim that was applied twice is one firing":
      let t = newSchedule()
      setRelay(url, rmTwice, "UPDATE triggers SET last_fired_at")
      discard viaRelay.look()
      check matchedCount() >= 1
      setRelay(url, rmPass)
      check runsOf(t).len == 1 and clockOf(t).lastFiredAt == due

    test "NFR-001 a claim that was refused, because the leader had gone, is made when the client sends it again: one run":
      let t = newSchedule()
      setRelay(url, rmRefuse, "UPDATE triggers SET last_fired_at", times = 1)
      discard viaRelay.look()
      check matchedCount() == 1
      setRelay(url, rmPass)
      check runsOf(t).len == 1 and clockOf(t).lastFiredAt == due

    test "NFR-001 two looks at the same minute with the same row: the second finds the clock moved and makes no run":
      setRelay(url, rmPass)
      let t = newSchedule()
      let a = co.fire(t, @[], due, byClock = true)
      let b = co.fire(t, @[], due, byClock = true)
      check a.started and not b.started and b.reason == "claimed_by_another"
      check runsOf(t) == @[a.runId] and clockOf(t).lastRunId == a.runId

    test "NFR-001 a schedule of an organisation that is switched off does not start, and its clock moves so that it is not looked at again at once":
      setRelay(url, rmPass)
      let t = newSchedule()
      discard c.execute(%*[["UPDATE organizations SET state = 'disabled' WHERE id = ?", orgId]])
      let f = co.fire(t, @[], due, byClock = true)
      discard c.execute(%*[["UPDATE organizations SET state = 'active' WHERE id = ?", orgId]])
      check not f.started and f.reason == "organization_disabled"
      check runsOf(t).len == 0 and clockOf(t).lastFiredAt == due

    test "NFR-001 a start by hand of a schedule makes a run and does not move its clock":
      setRelay(url, rmPass)
      let t = newSchedule()
      let f = co.fire(t, @[], now)
      check f.started and runsOf(t) == @[f.runId]
      check clockOf(t).lastFiredAt == t.lastFiredAt and clockOf(t).lastRunId == f.runId
