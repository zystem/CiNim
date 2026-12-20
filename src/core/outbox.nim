## docs/database.md, 5.7 (step M5): the rules of keeping the rows of the outbox that are not the webhooks' (`core/webhooks.nim` prunes its own topic).
##
## `pr_status` (the states of runs told to the host of a repository, `core/prstatus.nim`): a row that was sent is kept for 7 days; one that was never sent (the host did not take it, the run was
## deleted) is dropped after 3 days, the time the poll that the outbox replaced looked back.
## `audit_export` (every event of the audit, `core/audit.nim`): a row is kept for 7 days **and never before the slowest enabled sink has passed it** (a sink that is switched off does not hold rows:
## it starts at the oldest row kept when it is switched on again). With no enabled sink the rows are deleted after 7 days like the others.
import std/json
import ../common/rqlite

const
  sentKeptSeconds* = 7'i64 * 86400
  unsentKeptSeconds* = 3'i64 * 86400

const
  prSentWhere = "topic = 'pr_status' AND sent_at > 0 AND created_at < ?"
  prUnsentWhere = "topic = 'pr_status' AND sent_at = 0 AND created_at < ?"
  auditWhere = "topic = 'audit_export' AND created_at < ? AND id <= COALESCE((SELECT min(cursor) FROM audit_sinks WHERE enabled = 1), (SELECT max(id) FROM outbox WHERE topic = 'audit_export'))"

proc pruneOutbox*(c: var RqClient; now: int64): int =
  ## Deletes what the rules above allow; returns how many rows. It reads first and writes only when there is something to delete: a write that deletes nothing is still an entry of the Raft log.
  let sentBefore = (now - sentKeptSeconds) * 1000
  let unsentBefore = (now - unsentKeptSeconds) * 1000
  let any = c.query(%*[["SELECT EXISTS (SELECT 1 FROM outbox WHERE " & prSentWhere & ") OR EXISTS (SELECT 1 FROM outbox WHERE " & prUnsentWhere & ") OR EXISTS (SELECT 1 FROM outbox WHERE " & auditWhere & ")",
                        sentBefore, unsentBefore, sentBefore]])["results"][0]{"values"}
  if any == nil or any.len == 0 or any[0][0].getInt == 0: return
  let r = c.execute(%*[["DELETE FROM outbox WHERE " & prSentWhere, sentBefore], ["DELETE FROM outbox WHERE " & prUnsentWhere, unsentBefore], ["DELETE FROM outbox WHERE " & auditWhere, sentBefore]],
                    transaction = true)
  for x in r["results"]: result += x{"rows_affected"}.getInt
