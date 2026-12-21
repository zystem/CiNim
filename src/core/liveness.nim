## Liveness of a step's Pod and shim as seen by core (D-29). Pure.
## One timeout from the profile (`liveness_timeout`, default 5 min, set in the UI) covers both failures core can see:
##   - the Pod never came up (bad image, unschedulable, the controller died before creating it): no word from the shim since
##     the step was handed to a controller;
##   - the shim has gone quiet: no heartbeat, no log batch, nothing from the Pod's log for this long (the shim heartbeats every
##     5 s, so this is a dead shim, a dead node or a partition that did not heal).
## Silence is measured from the later of the last sign of life and core's own start, so a restart of core never kills the Pods
## of steps that were fine while core was down.
##
## **A Pod that waits for room is not a Pod that failed to start** (decided by the owner, 2026-12-21, after the self-build of the platform ended `INFRASTRUCTURE_ERROR` on a cluster whose workers had
## all their CPU and memory requested: the scheduler said `0/6 nodes are available: 1 Insufficient cpu, 2 Insufficient memory` and the start timeout killed the steps that did not fit). When the
## scheduler says that the Pod does not fit for want of a resource (`waitsForCapacity`), it stays in the queue of Kubernetes, which places as many of the Pods as fit and the others as the
## running ones end: the steps of a run that are parallel on paper go one after another where there is no room for them together. That wait has a bound of its own, `capacity_timeout`
## (an hour by default), after which the step ends with the reason `capacity_timeout`. **Only while a step of the same run is running** (the owner, the same day): that step ends and frees room,
## so the wait leads somewhere; if not even one step of the run can be started, nothing of the run will free room and the old behaviour stays, the start timeout and the run ends in an infrastructure
## error. (A run whose steps ran and ended while the others found no room is given the start timeout from the last end, not from the hand-out, so that the wait that was honest is not punished.)
## The start timeout stays for every other reason a Pod does not start (an image that cannot be pulled, a taint,
## a selector that no node matches, a volume that is not there), which are mistakes of configuration that waiting does not mend.
import std/strutils
import ../common/states

type
  Liveness* = enum
    lOk
    lStartTimeout        ## no sign of life from a step handed out at least `timeout` ago: the Pod did not come up
    lSilent              ## it had been alive, then went silent for `timeout`
    lCapacityTimeout     ## the Pod has waited for room for longer than `capacityTimeout`: there was none

  StepLiveness* = object
    state*: StepState
    claimedAt*: int64    ## when the step was handed to a controller
    shimN*: int          ## the number of the newest shim event recorded (0 = never heard from the shim)
    shimSeenAt*: int64   ## when that was recorded
    waitingForCapacity*: bool   ## the Pod has not started and the scheduler says there is no room for it (`waitsForCapacity`)
    runBusy*: bool              ## another step of the same run is running: it will end and free room, so a wait for room leads somewhere
    runProgressAt*: int64       ## when a step of the same run last ended (0: none has); the start timeout of a Pod that waits for room, with no step of its run running, counts from it

const defaultCapacityTimeout* = 3600     ## seconds; the profile's `capacity_timeout`

func waitsForCapacity*(podReason, podMessage: string): bool =
  ## The words of the scheduler for a Pod that does not fit *for want of a resource*: its reason is `Unschedulable` and some node was refused with `Insufficient <resource>` (cpu, memory,
  ## ephemeral-storage, pods, ...) or `Too many pods`. A Pod that no node could take for any other reason (taints, a selector, an affinity, a volume) is not waiting for room:
  ## it will not be placed when the others end. A message with another reason is not the scheduler's (an image that cannot be pulled may say anything).
  podReason == "Unschedulable" and ("Insufficient " in podMessage or "Too many pods" in podMessage)

func judge*(s: StepLiveness; now, coreStartedAt: int64; timeout: int; capacityTimeout = defaultCapacityTimeout): Liveness =
  if s.state notin {ssStarting, ssRunning}: return lOk
  if s.shimN == 0:
    if s.state == ssStarting:
      if s.waitingForCapacity and s.runBusy:
        if now - max(s.claimedAt, coreStartedAt) > capacityTimeout: return lCapacityTimeout
      else:
        let since = if s.waitingForCapacity: max(max(s.claimedAt, coreStartedAt), s.runProgressAt) else: max(s.claimedAt, coreStartedAt)
        if now - since > timeout: return lStartTimeout
    return lOk
  if now - max(s.shimSeenAt, coreStartedAt) > timeout: return lSilent
  lOk
