## The writer epoch of the core (docs/database.md, 6.7, step M2): a safeguard for the moment two cores overlap, not an election. A core that starts takes the epoch over (`takeEpoch`) and writes
## under it from then on (`setProcessEpoch` of `common/rqlite.nim`); a batch of a core that is not the holder is refused whole by the fence of `core/schemav2.nim`, and that core learns it is
## fenced and ends (`setFencedHook`). `epochIsCurrent` is for a core that writes seldom: the watchdog asks, so that a fenced core does not live on until its next write.
import std/json
import ../common/[rqlite, clock]

proc takeEpoch*(c: var RqClient; holder: string): int64 =
  ## Raises the epoch by one, for `holder` (the Pod's name), and returns the new value, which is the caller's alone: the increment and the read of it are one statement (`RETURNING`), so two cores
  ## that start together get two numbers. The write is sent with no fence (it is the thing that moves it). Needs migration 2.
  let r = c.executeBare(%*[["UPDATE core_epoch SET epoch = epoch + 1, holder = ?, started_at = ? WHERE id = 1 RETURNING epoch", holder, nowMs()]], transaction = true)
  r["results"][0]["values"][0][0].getBiggestInt

proc epochIsCurrent*(c: var RqClient; epoch: int64): bool =
  ## whether `epoch` is the one the database holds now (a read for a decision: through the leader)
  let r = c.query(%*[["SELECT epoch FROM core_epoch WHERE id = 1"]])["results"][0]{"values"}
  r != nil and r.len > 0 and r[0][0].getBiggestInt == epoch
