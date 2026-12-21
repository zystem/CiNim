import std/unittest
import db_connector/db_sqlite
import common/states
import core/[liveness, retrypolicy, schema, schemav12, migrate]

suite "liveness_timeout":
  let T = 300
  test "a step handed out recently, not yet heard from, is fine; after the timeout the Pod is deemed not started":
    let s = StepLiveness(state: ssStarting, claimedAt: 1000, shimN: 0)
    check judge(s, 1100, 0, T) == lOk
    check judge(s, 1300, 0, T) == lOk                       # exactly the timeout: not yet
    check judge(s, 1301, 0, T) == lStartTimeout
  test "a heard-from shim is fine while it keeps talking and silent after the timeout":
    let s = StepLiveness(state: ssRunning, claimedAt: 1000, shimN: 2, shimSeenAt: 2000)
    check judge(s, 2100, 0, T) == lOk
    check judge(s, 2301, 0, T) == lSilent
  test "a restart of core gives everyone a fresh timeout":
    let s = StepLiveness(state: ssRunning, claimedAt: 1000, shimN: 2, shimSeenAt: 2000)
    check judge(s, 5000, 4900, T) == lOk                    # core came back 100 s ago
    check judge(s, 5201, 4900, T) == lSilent
    let q = StepLiveness(state: ssStarting, claimedAt: 1000, shimN: 0)
    check judge(q, 5000, 4900, T) == lOk
    check judge(q, 5201, 4900, T) == lStartTimeout
  test "steps that are not in flight are never judged":
    for st in [ssPending, ssOk, ssFailed, ssLost, ssAborted, ssTimedOut]:
      check judge(StepLiveness(state: st, claimedAt: 1, shimN: 0), 99999, 0, T) == lOk
  test "a running step with no shim record is not a start timeout (the shim was heard from through another route)":
    check judge(StepLiveness(state: ssRunning, claimedAt: 1, shimN: 0), 99999, 0, T) == lOk

suite "profile settings":
  test "defaults are valid; ranges are enforced":
    check validate(defaultSettings()) == ""
    var s = defaultSettings()
    s.infraRetries = 21
    check validate(s) != ""
    s = defaultSettings()
    s.logMaxBytes = 1000
    check validate(s) != ""
    s.logMaxBytes = 0                                       # unlimited is allowed
    check validate(s) == ""
    s = defaultSettings()
    s.livenessTimeout = 10
    check validate(s) != ""
    s.livenessTimeout = 3600
    check validate(s) == ""
  test "spool and hold timeout have ranges too":
    var s = defaultSettings()
    s.logSpoolBytes = 1000
    check validate(s) != ""
    s.logSpoolBytes = 2'i64 shl 30
    check validate(s) != ""
    s = defaultSettings()
    s.logHoldTimeout = 5
    check validate(s) != ""
    s.logHoldTimeout = 20
    check validate(s) == ""
  test "the documented defaults":
    let d = defaultSettings()
    check d.infraRetries == 3 and d.logMaxBytes == 1073741824 and d.livenessTimeout == 300
    check d.logSpoolBytes == 10 * 1024 * 1024 and d.logHoldTimeout == 600

suite "DAT-006 the artifact settings of an organisation":
  test "the quota is 0 (no limit) or 1 MiB..1 PiB, the retention 0 (the shard's) to 3650 days; the defaults are no quota and the shard's retention":
    check defaultSettings().artifactQuotaBytes == 0 and defaultSettings().artifactRetentionDays == 0
    var s = defaultSettings()
    for ok in [0'i64, 1024 * 1024, 50'i64 shl 30, 1'i64 shl 50]:
      s.artifactQuotaBytes = ok
      check validate(s) == ""
    for bad in [-1'i64, 1, 1024 * 1024 - 1, (1'i64 shl 50) + 1]:
      s.artifactQuotaBytes = bad
      check validate(s) != ""
    s = defaultSettings()
    for ok in [0, 1, 30, 3650]:
      s.artifactRetentionDays = ok
      check validate(s) == ""
    for bad in [-1, 3651]:
      s.artifactRetentionDays = bad
      check validate(s) != ""

suite "DAT-004 the cache settings of an organisation":
  test "the quota is 0 (the shard's), -1 (no limit) or 1 MiB..1 PiB, the retention 0 (the shard's), -1 (for ever) or 1..3650 days; the defaults are the shard's":
    check defaultSettings().cacheQuotaBytes == 0 and defaultSettings().cacheRetentionDays == 0
    var s = defaultSettings()
    for ok in [0'i64, -1, 1024 * 1024, 50'i64 shl 30, 1'i64 shl 50]:
      s.cacheQuotaBytes = ok
      check validate(s) == ""
    for bad in [-2'i64, 1, 1024 * 1024 - 1, (1'i64 shl 50) + 1]:
      s.cacheQuotaBytes = bad
      check validate(s) != ""
    s = defaultSettings()
    for ok in [0, -1, 1, 7, 3650]:
      s.cacheRetentionDays = ok
      check validate(s) == ""
    for bad in [-2, 3651]:
      s.cacheRetentionDays = bad
      check validate(s) != ""

suite "a Pod that waits for room is not a Pod that failed to start (the capacity wait, step capacity-wait of docs/settings.md)":
  let T = 300
  const noRoom = "0/6 nodes are available: 1 Insufficient cpu, 2 Insufficient memory, 3 node(s) had untolerated taint(s). preemption: 0/6 nodes are available: 3 No preemption victims found for incoming pod, 3 Preemption is not helpful for scheduling."
  test "the scheduler's words that say there is no room are told from the ones that say the Pod can never be placed":
    check waitsForCapacity("Unschedulable", noRoom)
    check waitsForCapacity("Unschedulable", "0/3 nodes are available: 3 Too many pods. preemption: 0/3 nodes are available: 3 No preemption victims found for incoming pod.")
    check waitsForCapacity("Unschedulable", "0/4 nodes are available: 2 Insufficient ephemeral-storage, 2 Insufficient pods.")
    # a Pod that can never be placed, or that is held for another reason, is a configuration fault and keeps the start timeout
    check not waitsForCapacity("Unschedulable", "0/6 nodes are available: 3 node(s) didn't match Pod's node affinity/selector, 3 node(s) had untolerated taint(s).")
    check not waitsForCapacity("Unschedulable", "0/6 nodes are available: pod has unbound immediate PersistentVolumeClaims.")
    check not waitsForCapacity("ImagePullBackOff", "Back-off pulling image \"x\": Insufficient space left")
    check not waitsForCapacity("", noRoom)                               # a message with no reason is not the scheduler's
    check not waitsForCapacity("Unschedulable", "")
  test "while it waits for room, and a step of its run is running, the start timeout does not apply; the capacity timeout does":
    let s = StepLiveness(state: ssStarting, claimedAt: 1000, shimN: 0, waitingForCapacity: true, runBusy: true)
    check judge(s, 1301, 0, T, 3600) == lOk                              # the start timeout would have fired here
    check judge(s, 4600, 0, T, 3600) == lOk                              # exactly the capacity timeout: not yet
    check judge(s, 4601, 0, T, 3600) == lCapacityTimeout
    check judge(s, 1301, 0, T) == lOk                                   # the default capacity timeout is an hour
  test "a Pod that does not wait for room is judged as before, whatever its run is doing":
    for busy in [false, true]:
      let s = StepLiveness(state: ssStarting, claimedAt: 1000, shimN: 0, waitingForCapacity: false, runBusy: busy, runProgressAt: 1250)
      check judge(s, 1300, 0, T, 3600) == lOk
      check judge(s, 1301, 0, T, 3600) == lStartTimeout                  # the progress of the run does not move the clock of a Pod that is not waiting for room
  test "if not even one step of the run runs, the old behaviour stays: the start timeout, the run ends in an infrastructure error":
    let s = StepLiveness(state: ssStarting, claimedAt: 1000, shimN: 0, waitingForCapacity: true, runBusy: false)
    check judge(s, 1300, 0, T, 3600) == lOk
    check judge(s, 1301, 0, T, 3600) == lStartTimeout
  test "a run whose steps ran and ended, and whose others still find no room, is given the start timeout from the last end, not from the hand-out":
    let s = StepLiveness(state: ssStarting, claimedAt: 1000, shimN: 0, waitingForCapacity: true, runBusy: false, runProgressAt: 5000)
    check judge(s, 5300, 0, T, 3600) == lOk                              # a step of its run ended at 5000: the others have the whole timeout from then
    check judge(s, 5301, 0, T, 3600) == lStartTimeout
    check judge(s, 5301, 5200, T, 3600) == lOk                           # and a restart of core still gives everyone a fresh timeout
  test "a restart of core gives the wait a fresh start, as it does the other timeouts":
    let s = StepLiveness(state: ssStarting, claimedAt: 1000, shimN: 0, waitingForCapacity: true, runBusy: true)
    check judge(s, 9000, 8000, T, 3600) == lOk
    check judge(s, 11601, 8000, T, 3600) == lCapacityTimeout
  test "a shim that has spoken is judged by its silence whatever the Pod once said":
    let s = StepLiveness(state: ssRunning, claimedAt: 1000, shimN: 2, shimSeenAt: 2000, waitingForCapacity: true, runBusy: true)
    check judge(s, 2100, 0, T, 3600) == lOk
    check judge(s, 2301, 0, T, 3600) == lSilent
  test "a step that ended for want of room is not run again, like one that did not start; the setting has a range and a default of an hour":
    check decide("capacity_timeout", 1, defaultPolicy()) == dFailInfra
    check decide("capacity_timeout", 3, RetryPolicy(infraRetries: 20, backoffBase: 5)) == dFailInfra
    var st = defaultSettings()
    check st.capacityTimeout == 3600 and validate(st) == ""
    st.capacityTimeout = 59
    check validate(st) != ""
    st.capacityTimeout = 60
    check validate(st) == ""
    st.capacityTimeout = 86400
    check validate(st) == ""
    st.capacityTimeout = 86401
    check validate(st) != ""

suite "migration 12: capacity_timeout of an execution profile (docs/settings.md)":
  test "the step is number 12 and the core runs it; the column is added with the default to the profiles that exist":
    check v12.version == 12 and migrations.len >= 12 and migrations[11].version == 12
    let db = open(":memory:", "", "", "")
    for m in migrations:
      if m.version > 11: break
      for col in m.addColumns: db.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
      for st in m.statements: db.exec(sql(st))
    db.exec(sql"INSERT INTO execution_profiles (id, tenant_id, name, namespace) VALUES ('p1', 't1', 'n', 'ns')")
    for col in v12.addColumns: db.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
    check db.getValue(sql"SELECT capacity_timeout FROM execution_profiles WHERE id = 'p1'") == "3600"
    check $defaultSettings().capacityTimeout == db.getValue(sql"SELECT capacity_timeout FROM execution_profiles WHERE id = 'p1'")      # the default of the table and of the code are one number
