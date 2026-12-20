## Migration 8 of the schema (docs/database.md, 12.4 step M7 and section 15 item 11): the foreign keys, with the index `steps (job_id)`. The shard's rqlite runs with `-fk` and the 50 tables of schema v1 have no
## `REFERENCES`, so the flag checked nothing. The owner decided (2026-12-19): the children of `runs` (`run_live`, `run_journal`, `jobs`, `steps`, `step_drains`, `run_approvals`, `held_logs`, `lock_waiters`
## by `run_id`), `steps.job_id` to `jobs (id)` and `step_attempts (run_id, ordinal)` to `steps`. Left out on purpose: `artifacts`, `run_locks` and `run_holds` (they may outlive the run) and every column that
## holds `''` for "none" (`runs.group_id` and the like), which a key cannot hold.
##
## SQLite cannot add a key to a table, so the nine tables are **rebuilt** in this one step (a transaction): the new tables are made under the names `<table>_new` with their keys among the `_new` tables, the rows are
## copied (the parents first), the old tables and the two triggers that name them are dropped, the new tables take the old names (a rename makes the keys that point at them follow), and the indexes and the
## triggers are made again. Nothing is lost or changed in the rows. `run_live` loses its column `status_sent`, which step M4 left unused.
## **A key refuses the rows that have no parent**, and the copy would fail under `-fk` halfway. So the step first counts them (`preflight`, core/migrate.nim) and **stops with the counts, changing nothing**, when there
## are any: nothing is deleted behind the owner's back, and the rows are mended or removed by a person.
## No `ON DELETE`: a run that still has children is not deleted, which is what the order of the deletions of `core/archive.nim` (children first) already keeps. The step runs once, in a transaction with the row of
## `schema_migrations`; it does not run again on a database that has it.
import std/strutils
import ./[migrate, schemav3, schemav4]

const
  tables = ["jobs", "steps", "step_attempts", "run_live", "run_journal", "step_drains", "run_approvals", "held_logs", "lock_waiters"]

  jobsNew = """CREATE TABLE jobs_new (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, run_id TEXT NOT NULL REFERENCES runs (id), key TEXT NOT NULL, attempt INTEGER NOT NULL DEFAULT 1, state TEXT NOT NULL,
       profile_id TEXT NOT NULL, version INTEGER NOT NULL DEFAULT 1) STRICT"""
  stepsNew = """CREATE TABLE steps_new (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, run_id TEXT NOT NULL REFERENCES runs (id), job_id TEXT NOT NULL REFERENCES jobs_new (id), ordinal INTEGER NOT NULL, type TEXT NOT NULL,
       profile TEXT NOT NULL DEFAULT '', profile_id TEXT NOT NULL, image TEXT NOT NULL, command TEXT NOT NULL, opts TEXT NOT NULL DEFAULT '', state TEXT NOT NULL, wait_reason TEXT NOT NULL DEFAULT '',
       attempt INTEGER NOT NULL DEFAULT 1, retries INTEGER NOT NULL DEFAULT 0, priority INTEGER NOT NULL DEFAULT 0, not_before INTEGER NOT NULL DEFAULT 0,
       claimed_at INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, finished_at INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 1) STRICT"""
  stepAttemptsNew = """CREATE TABLE step_attempts_new (
       run_id TEXT NOT NULL, ordinal INTEGER NOT NULL, attempt INTEGER NOT NULL, tenant_id TEXT NOT NULL, controller_id TEXT NOT NULL DEFAULT '', pod_name TEXT NOT NULL DEFAULT '',
       started_at INTEGER NOT NULL DEFAULT 0, finished_at INTEGER NOT NULL DEFAULT 0, exit_code INTEGER, termination TEXT NOT NULL DEFAULT '',
       pod_reason TEXT NOT NULL DEFAULT '', pod_message TEXT NOT NULL DEFAULT '', pod_diag TEXT NOT NULL DEFAULT '', shim_last_event TEXT NOT NULL DEFAULT '',
       shim_last_phase TEXT NOT NULL DEFAULT '', log_index TEXT NOT NULL DEFAULT '', line_count INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (run_id, ordinal, attempt),
       FOREIGN KEY (run_id, ordinal) REFERENCES steps_new (run_id, ordinal)) STRICT"""
  runLiveNew = """CREATE TABLE run_live_new (
       run_id TEXT PRIMARY KEY REFERENCES runs (id), tenant_id TEXT NOT NULL, profile_id TEXT NOT NULL DEFAULT '', lease_owner TEXT NOT NULL DEFAULT '', lease_attempt INTEGER NOT NULL DEFAULT 0,
       lease_until INTEGER NOT NULL DEFAULT 0, dirty INTEGER NOT NULL DEFAULT 0 CHECK (dirty IN (0, 1)), journal_seq INTEGER NOT NULL DEFAULT 0, journal_tip TEXT NOT NULL DEFAULT '',
       script_pending INTEGER NOT NULL DEFAULT 0 CHECK (script_pending IN (0, 1))) STRICT"""
  runJournalNew = """CREATE TABLE run_journal_new (
       run_id TEXT NOT NULL REFERENCES runs (id), seq INTEGER NOT NULL, tenant_id TEXT NOT NULL, call_key TEXT NOT NULL DEFAULT '', kind TEXT NOT NULL, fingerprint TEXT NOT NULL DEFAULT '',
       payload TEXT NOT NULL, result TEXT NOT NULL, hash TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, PRIMARY KEY (run_id, seq)) STRICT"""
  stepDrainsNew = """CREATE TABLE step_drains_new (
       run_id TEXT NOT NULL REFERENCES runs (id), ordinal INTEGER NOT NULL, attempt INTEGER NOT NULL, tenant_id TEXT NOT NULL, profile_id TEXT NOT NULL, image TEXT NOT NULL DEFAULT '',
       volume TEXT NOT NULL DEFAULT '', artifacts INTEGER NOT NULL DEFAULT 0, logs INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT 'pending', tries INTEGER NOT NULL DEFAULT 0,
       next_at INTEGER NOT NULL DEFAULT 0, detail TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (run_id, ordinal, attempt)) STRICT"""
  runApprovalsNew = """CREATE TABLE run_approvals_new (
       run_id TEXT NOT NULL REFERENCES runs (id), user_name TEXT NOT NULL, tenant_id TEXT NOT NULL, decision TEXT NOT NULL, comment TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL,
       PRIMARY KEY (run_id, user_name)) STRICT"""
  heldLogsNew = """CREATE TABLE held_logs_new (
       run_id TEXT NOT NULL REFERENCES runs (id), ordinal INTEGER NOT NULL, attempt INTEGER NOT NULL, tenant_id TEXT NOT NULL, s3_key TEXT NOT NULL, size INTEGER NOT NULL DEFAULT 0,
       line_count INTEGER NOT NULL DEFAULT 0, complete INTEGER NOT NULL DEFAULT 1 CHECK (complete IN (0, 1)), store TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL,
       PRIMARY KEY (run_id, ordinal, attempt)) STRICT"""
  lockWaitersNew = """CREATE TABLE lock_waiters_new (
       id INTEGER PRIMARY KEY AUTOINCREMENT, run_id TEXT NOT NULL UNIQUE REFERENCES runs (id), tenant_id TEXT NOT NULL, profile_id TEXT NOT NULL, name TEXT NOT NULL, call_key TEXT NOT NULL,
       payload TEXT NOT NULL, since INTEGER NOT NULL, job_key TEXT NOT NULL DEFAULT '') STRICT"""

func copyOf(table, columns: string): string =
  "INSERT INTO " & table & "_new (" & columns & ") SELECT " & columns & " FROM " & table

func noParent(table, parent, childColumns, parentColumns: string): string =
  ## the rows of `table` that name a row of `parent` that is not there
  var cond: seq[string]
  let cc = childColumns.split(", ")
  let pc = parentColumns.split(", ")
  for i in 0 ..< cc.len: cond.add "p." & pc[i] & " = c." & cc[i]
  "SELECT count(*) FROM " & table & " c WHERE NOT EXISTS (SELECT 1 FROM " & parent & " p WHERE " & cond.join(" AND ") & ")"

const
  childrenOfRuns = ["run_live", "run_journal", "jobs", "steps", "step_drains", "run_approvals", "held_logs", "lock_waiters"]

proc preflightList(): seq[tuple[name, sql: string]] =
  for t in childrenOfRuns: result.add (t & ".run_id has no run", noParent(t, "runs", "run_id", "id"))
  result.add ("steps.job_id has no job", noParent("steps", "jobs", "job_id", "id"))
  result.add ("step_attempts (run_id, ordinal) has no step", noParent("step_attempts", "steps", "run_id, ordinal", "run_id, ordinal"))

proc v8Statements(): seq[string] =
  for t in tables: result.add "DROP TABLE IF EXISTS " & t & "_new"
  result.add [jobsNew, stepsNew, stepAttemptsNew, runLiveNew, runJournalNew, stepDrainsNew, runApprovalsNew, heldLogsNew, lockWaitersNew]
  # `(run_id, ordinal)` of `steps` is the key `step_attempts` points at, and it must be there while the rows are copied: the unique index takes its name from the old table (an index name is the schema's)
  result.add "DROP INDEX IF EXISTS steps_run_ordinal"
  result.add "CREATE UNIQUE INDEX steps_run_ordinal ON steps_new (run_id, ordinal)"
  # the rows, the parents first: `jobs` before `steps` before `step_attempts`
  result.add copyOf("jobs", "id, tenant_id, run_id, key, attempt, state, profile_id, version")
  result.add copyOf("steps", "id, tenant_id, run_id, job_id, ordinal, type, profile, profile_id, image, command, opts, state, wait_reason, attempt, retries, priority, not_before, claimed_at, created_at, finished_at, version")
  result.add copyOf("step_attempts", "run_id, ordinal, attempt, tenant_id, controller_id, pod_name, started_at, finished_at, exit_code, termination, pod_reason, pod_message, pod_diag, shim_last_event, shim_last_phase, log_index, line_count")
  result.add copyOf("run_live", "run_id, tenant_id, profile_id, lease_owner, lease_attempt, lease_until, dirty, journal_seq, journal_tip, script_pending")
  result.add copyOf("run_journal", "run_id, seq, tenant_id, call_key, kind, fingerprint, payload, result, hash, created_at")
  result.add copyOf("step_drains", "run_id, ordinal, attempt, tenant_id, profile_id, image, volume, artifacts, logs, state, tries, next_at, detail, created_at, updated_at")
  result.add copyOf("run_approvals", "run_id, user_name, tenant_id, decision, comment, at")
  result.add copyOf("held_logs", "run_id, ordinal, attempt, tenant_id, s3_key, size, line_count, complete, store, created_at")
  result.add copyOf("lock_waiters", "id, run_id, tenant_id, profile_id, name, call_key, payload, since, job_key")
  # the two triggers that name `steps` and `run_live` in their bodies go while the tables are away, and come back with the same text
  result.add "DROP TRIGGER IF EXISTS runs_end"
  result.add "DROP TRIGGER IF EXISTS journal_guard_check"
  for t in ["step_attempts", "steps", "jobs"]: result.add "DROP TABLE " & t
  for t in ["run_live", "run_journal", "step_drains", "run_approvals", "held_logs", "lock_waiters"]: result.add "DROP TABLE " & t
  # the keys among the new tables follow the renames
  for t in tables: result.add "ALTER TABLE " & t & "_new RENAME TO " & t
  result.add [
    "CREATE INDEX IF NOT EXISTS run_live_lease ON run_live (profile_id, lease_until)",
    "CREATE UNIQUE INDEX IF NOT EXISTS run_journal_key ON run_journal (run_id, call_key) WHERE call_key != ''",
    "CREATE UNIQUE INDEX IF NOT EXISTS jobs_run_key_attempt ON jobs (run_id, key, attempt)",
    "CREATE INDEX IF NOT EXISTS steps_state_profile_priority ON steps (state, profile_id, priority)",
    "CREATE INDEX IF NOT EXISTS steps_job ON steps (job_id)",              # the child side of `steps.job_id`: without it deleting a job, or a run, scans `steps` for each row
    "CREATE INDEX IF NOT EXISTS step_drains_state ON step_drains (profile_id, state, next_at)"]
  result.add [runsEndTrigger, journalGuardTrigger]

const v8* = Migration(version: 8, name: "the foreign keys, with the index of steps (job_id) (docs/database.md, 12.4 M7)", statements: v8Statements(), preflight: preflightList())
