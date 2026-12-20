## Migration 5 of the schema (docs/database.md, 5.7 and 12.4, step M5): the outbox for the statuses of pull requests and for the export of the audit. Like steps 2 to 4 it is a new numbered step.
##
## **The statuses of pull requests (topic `pr_status`).** The event is written by the database in the transaction of the change it tells about, not found later by a look at `runs`: the triggers
## `runs_pr_status_new` (a run is made) and `runs_pr_status_move` (its `state` changes) write one row of `outbox` for the run, key = the id of the run, payload = `{"run_id", "state"}`. A move that
## comes before the old row was sent replaces it (`ON CONFLICT ... DO UPDATE`: the new state, `sent_at = 0`, no attempts): the host is told the newest state, as the poll it replaces told it, and a
## run has one row, not one for each state. The commit, the path, the failure and the approvals are read from the run when the row is sent, so a commit that is resolved later is still the one told.
## Only runs that came from a repository (`source_repository <> ''`) have a row; whether the project tells a host (`group_policy.status_target`, inherited) is looked at when the row is sent, because
## the target is set by the groups above and a trigger cannot walk them. `runs.status_sent` is not needed any more and is dropped; the runs whose last state was not told yet, made within three days
## of the newest run, are given a row, so that an upgrade tells what the poll was about to tell.
##
## **The export of the audit (topic `audit_export`).** Every event of the audit is written also as one row of `outbox` in the transaction of the event (`core/audit.nim`): key = its hash, payload =
## the event as the line of JSON that is sent. Each sink keeps a cursor over the rows of the topic, so the cursor of a sink (`audit_sinks.cursor`) is **the `id` of an outbox row now, not a `seq`
## of the audit**; its `key` is the hash of the event in the chain, which is unique even where a `seq` is used again (the tail of the audit was deleted, or the database was restored). This step writes the rows of the events the slowest enabled sink has not been given yet and turns every cursor into the id of the row of its last event. A sink that was off for
## longer than that starts at the oldest row kept.
import ./migrate

const auditPayload = "'id', seq, 'time', strftime('%Y-%m-%dT%H:%M:%SZ', at / 1000, 'unixepoch'), 'at', at / 1000, 'source', 'cinim', 'type', 'audit', " &
  "'actor', actor, 'action', action, 'target', resource, 'outcome', outcome, 'detail', detail"
  ## the line of the export as `eventJson` of `core/auditexport.nim` makes it (the order of the keys is the same)

const upsert = "INSERT INTO outbox (tenant_id, topic, key, payload, created_at) VALUES (NEW.tenant_id, 'pr_status', NEW.id, json_object('run_id', NEW.id, 'state', NEW.state), NEW.updated_at) " &
  "ON CONFLICT (topic, key) DO UPDATE SET payload = excluded.payload, created_at = excluded.created_at, next_at = 0, attempts = 0, sent_at = 0, last_error = ''; "
  ## the time of the row is `updated_at` of the run, not a function of the clock: the statement is run again on each node and must give the same row on each

const v5ddl = [
  "CREATE TRIGGER IF NOT EXISTS runs_pr_status_new AFTER INSERT ON runs WHEN NEW.source_repository <> '' BEGIN " & upsert & "END",
  "CREATE TRIGGER IF NOT EXISTS runs_pr_status_move AFTER UPDATE OF state ON runs WHEN NEW.state <> OLD.state AND NEW.source_repository <> '' BEGIN " & upsert & "END",
  # what the poll was about to tell: the runs of the last three days (counted from the newest run, not from the clock) whose last told state is not their state
  "INSERT OR IGNORE INTO outbox (tenant_id, topic, key, payload, created_at) " &
  "SELECT tenant_id, 'pr_status', id, json_object('run_id', id, 'state', state), updated_at FROM runs " &
  "WHERE source_repository <> '' AND status_sent <> state AND created_at > (SELECT COALESCE(max(created_at), 0) FROM runs) - 259200000",
  "ALTER TABLE runs DROP COLUMN status_sent",
  # the events of the audit the slowest enabled sink was not given yet, in the order of `seq`: one statement, so that the ids follow `seq` (the mapping of the cursors below needs that);
  # `changed` is there only for an event that changed a value
  "INSERT OR IGNORE INTO outbox (tenant_id, topic, key, payload, created_at) " &
  "SELECT tenant_id, 'audit_export', hash, CASE WHEN before <> '' OR after <> '' THEN json_set(json_object(" & auditPayload & "), '$.changed', json('true')) " &
  "ELSE json_object(" & auditPayload & ") END, at FROM audit_events " &
  "WHERE seq > (SELECT COALESCE(min(cursor), (SELECT COALESCE(max(seq), 0) FROM audit_events)) FROM audit_sinks WHERE enabled = 1) ORDER BY seq",
  "UPDATE audit_sinks SET cursor = (SELECT COALESCE(max(o.id), 0) FROM outbox o WHERE o.topic = 'audit_export' AND json_extract(o.payload, '$.id') <= audit_sinks.cursor)",
]

const v5* = Migration(version: 5, name: "the outbox for the statuses of pull requests and the export of the audit (docs/database.md, 5.7)", statements: @v5ddl)
