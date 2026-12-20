## docs/database.md, 12.4 (step M7) and section 15 item 11, NFR-010: the foreign keys. Migration 8 (`core/schemav8.nim`) rebuilds nine tables so that they have `REFERENCES`, and adds the index `steps (job_id)`.
## Here on SQLite in memory with the keys switched on (rqlite runs with `-fk`): the list of keys, the rule that a key's child has an index that starts with the key's columns (and that the check itself finds a
## key that has none), the rows that come through the rebuild unchanged, the refusal of a row with no parent, the order of the deletions, and the counts of the rows that the step cannot take.
## The step through the client of rqlite, with a database that has history and one that has an orphan, is tests/integration/tforeignkeys.nim.
import std/[unittest, strutils, sequtils, tables, algorithm, sets]
import db_connector/db_sqlite
import core/[schema, schemav1, schemav2, schemav3, schemav4, schemav5, schemav6, schemav7, schemav8, migrate]

proc apply(db: DbConn; m: Migration) =
  for col in m.addColumns: db.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
  for st in m.statements: db.exec(sql(st))

proc upTo(n: int): DbConn =
  result = open(":memory:", "", "", "")
  for m in migrations:
    if m.version <= n: result.apply(m)

proc scalar(db: DbConn; q: string; args: varargs[string, `$`]): string = db.getValue(sql(q), args)

type Key = tuple[child, parent, fromCols, toCols: string]

proc keysOf(db: DbConn): seq[Key] =
  for t in db.getAllRows(sql"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"):
    var byId = initOrderedTable[string, Key]()
    for r in db.getAllRows(sql("SELECT id, \"table\", \"from\", \"to\" FROM pragma_foreign_key_list('" & t[0] & "') ORDER BY id, seq")):
      var k = byId.getOrDefault(r[0], (t[0], r[1], "", ""))
      k.fromCols.add (if k.fromCols.len > 0: ", " else: "") & r[2]
      k.toCols.add (if k.toCols.len > 0: ", " else: "") & r[3]
      byId[r[0]] = k
    for k in byId.values: result.add k

proc unindexedKeys(db: DbConn): seq[string] =
  ## the keys whose child table has no index that starts with the columns of the key (the order of the columns is the key's)
  for k in db.keysOf:
    let cols = k.fromCols.split(", ")
    var found = false
    for ix in db.getAllRows(sql("SELECT name FROM pragma_index_list('" & k.child & "')")):
      let ixCols = db.getAllRows(sql("SELECT name FROM pragma_index_info('" & ix[0] & "') ORDER BY seqno")).mapIt(it[0])
      if ixCols.len >= cols.len and ixCols[0 ..< cols.len].toHashSet == cols.toHashSet: found = true
    if not found: result.add k.child & "(" & k.fromCols & ") -> " & k.parent

proc fillRun(db: DbConn; r: int; steps = 3) =
  let id = "r" & $r
  db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES (?, 't1', 'RUNNING', 1, 1)", id)
  db.exec(sql"INSERT INTO run_live (run_id, tenant_id, profile_id, lease_owner, journal_seq, journal_tip) VALUES (?, 't1', 'p', 'o', 4, 'tip')", id)
  db.exec(sql"INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, 'job-1', 'RUNNING', 'p')", "j" & $r, id)
  for s in 1 .. steps:
    db.exec(sql"INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, created_at) VALUES (?, 't1', ?, ?, ?, 'sh', 'OK', 'p', 'i', 'c', 1)", "s" & $r & "-" & $s, id, "j" & $r, s)
    db.exec(sql"INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, exit_code) VALUES (?, ?, 1, 't1', 0)", id, s)
    db.exec(sql"INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, created_at) VALUES (?, ?, 't1', ?, 'job_sh', 'p', 'r', 1)", id, s, "k" & $s)
    db.exec(sql"INSERT INTO step_drains (run_id, ordinal, attempt, tenant_id, profile_id, created_at, updated_at) VALUES (?, ?, 1, 't1', 'p', 1, 1)", id, s)
    db.exec(sql"INSERT INTO held_logs (run_id, ordinal, attempt, tenant_id, s3_key, created_at) VALUES (?, ?, 1, 't1', 'k', 1)", id, s)
  db.exec(sql"INSERT INTO run_approvals (run_id, user_name, tenant_id, decision, at) VALUES (?, 'ann', 't1', 'approve', 1)", id)
  db.exec(sql"INSERT INTO lock_waiters (run_id, tenant_id, profile_id, name, call_key, payload, since) VALUES (?, 't1', 'p', 'n', 'k', 'p', 1)", id)

const rebuilt = ["jobs", "steps", "step_attempts", "run_live", "run_journal", "step_drains", "run_approvals", "held_logs", "lock_waiters"]

proc dump(db: DbConn; table: string; skip: seq[string] = @[]): string =
  ## every row of a table, in the order of its key, as text; the columns in `skip` are left out
  let cols = db.getAllRows(sql("SELECT name FROM pragma_table_info('" & table & "') ORDER BY cid")).mapIt(it[0]).filterIt(it notin skip)
  for r in db.getAllRows(sql("SELECT " & cols.join(", ") & " FROM " & table & " ORDER BY " & cols.join(", "))): result.add r.join("|") & "\n"

suite "NFR-010 the foreign keys: migration 8 (docs/database.md, 12.4 M7)":
  test "NFR-001 the step is number 8, it follows migration 7, and the core runs all eight":
    check v8.version == 8 and migrations.len >= 8 and migrations[7].version == 8

  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v8.checksum == "635d5d776ee63fa970e0be1d234c26423301184130d4ecbbf8bb2acf191fdb60"

  test "NFR-010 every key of the shard is on the list: the children of runs, steps.job_id and step_attempts; and no other table has one":
    let db = upTo(8)
    let keys = db.keysOf.mapIt(it.child & "(" & it.fromCols & ") -> " & it.parent & "(" & it.toCols & ")").sorted
    check keys == @["held_logs(run_id) -> runs(id)", "jobs(run_id) -> runs(id)", "lock_waiters(run_id) -> runs(id)", "run_approvals(run_id) -> runs(id)", "run_journal(run_id) -> runs(id)",
                    "run_live(run_id) -> runs(id)", "step_attempts(run_id, ordinal) -> steps(run_id, ordinal)", "step_drains(run_id) -> runs(id)", "steps(job_id) -> jobs(id)", "steps(run_id) -> runs(id)"].sorted

  test "NFR-010 a key whose child has no index that starts with its columns is found by the check (so that the rule below can fail)":
    let db = open(":memory:", "", "", "")
    db.exec(sql"CREATE TABLE p (id TEXT PRIMARY KEY) STRICT")
    db.exec(sql"CREATE TABLE c (id TEXT PRIMARY KEY, p_id TEXT NOT NULL REFERENCES p (id)) STRICT")
    check db.unindexedKeys == @["c(p_id) -> p"]
    db.exec(sql"CREATE INDEX c_p ON c (p_id)")
    check db.unindexedKeys.len == 0
    db.exec(sql"CREATE TABLE d (a TEXT, b TEXT, p_id TEXT REFERENCES p (id))")
    db.exec(sql"CREATE INDEX d_ab ON d (a, p_id)")                       # the column is there but not first: it does not serve the key
    check db.unindexedKeys == @["d(p_id) -> p"]

  test "NFR-010 every key of the shard has an index in its child that starts with the key's columns (the deletion of a run does not scan)":
    check upTo(8).unindexedKeys.len == 0
  test "NFR-010 without the index steps (job_id) the check fails for steps.job_id":
    let db = upTo(8)
    db.exec(sql"DROP INDEX steps_job")
    check db.unindexedKeys == @["steps(job_id) -> jobs"]

  test "NFR-010 the rows come through the rebuild as they were: the same count and the same values in every table (run_live without its unused column)":
    let db = upTo(7)
    for r in 1 .. 12: db.fillRun(r, steps = 1 + r mod 4)
    db.exec(sql"UPDATE run_live SET status_sent = 'RUNNING'")
    var before: Table[string, string]
    var counts: Table[string, string]
    for t in rebuilt:
      before[t] = db.dump(t, skip = @["status_sent"])
      counts[t] = db.scalar("SELECT count(*) FROM " & t)
    check counts["steps"] == "30" and counts["run_live"] == "12"
    db.apply(v8)
    for t in rebuilt:
      check db.scalar("SELECT count(*) FROM " & t) == counts[t]
      check db.dump(t) == before[t]
    check db.scalar("SELECT count(*) FROM pragma_table_info('run_live') WHERE name = 'status_sent'") == "0"
    check db.scalar("SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name LIKE '%!_new' ESCAPE '!'") == "0"
  test "NFR-010 the indexes and the two triggers are there after the rebuild, with their text":
    let db = upTo(7)
    db.fillRun(1)
    db.apply(v8)
    for ix in ["run_live_lease", "run_journal_key", "jobs_run_key_attempt", "steps_state_profile_priority", "steps_job", "step_drains_state"]:
      check db.scalar("SELECT count(*) FROM sqlite_schema WHERE type = 'index' AND name = ?", ix) == "1"
    check db.scalar("SELECT count(*) FROM sqlite_schema WHERE type = 'trigger' AND name IN ('runs_end', 'journal_guard_check')") == "2"
    # the trigger of step M4 still works over the new tables: a run that ends loses its live row and takes the totals
    db.exec(sql"UPDATE runs SET state = 'OK' WHERE id = 'r1'")
    check db.scalar("SELECT count(*) FROM run_live") == "0" and db.scalar("SELECT steps_total FROM runs WHERE id = 'r1'") == "3"
  test "NFR-010 a key refuses a row with no parent, and a parent that still has children":
    let db = upTo(8)
    db.exec(sql"PRAGMA foreign_keys = ON")
    db.fillRun(1)
    expect DbError: db.exec(sql"INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES ('x', 't1', 'no-run', 'k', 'OK', 'p')")
    expect DbError: db.exec(sql"INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, created_at) VALUES ('x', 't1', 'r1', 'no-job', 9, 'sh', 'OK', 'p', 'i', 'c', 1)")
    expect DbError: db.exec(sql"INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id) VALUES ('r1', 99, 1, 't1')")
    expect DbError: db.exec(sql"INSERT INTO run_journal (run_id, seq, tenant_id, kind, payload, result, created_at) VALUES ('no-run', 1, 't1', 'k', 'p', 'r', 1)")
    expect DbError: db.exec(sql"DELETE FROM runs WHERE id = 'r1'")
    expect DbError: db.exec(sql"DELETE FROM jobs WHERE id = 'j1'")
    expect DbError: db.exec(sql"DELETE FROM steps WHERE id = 's1-1'")
    check db.scalar("SELECT count(*) FROM runs") == "1"
  test "NFR-010 the order of the archive (children first, the run last) deletes a run and leaves nothing of it":
    let db = upTo(8)
    db.exec(sql"PRAGMA foreign_keys = ON")
    db.fillRun(1)
    db.fillRun(2)
    for t in ["run_journal", "step_attempts", "steps", "jobs", "step_drains", "run_live", "run_approvals", "held_logs", "lock_waiters"]:
      db.exec(sql("DELETE FROM " & t & " WHERE run_id = 'r1'"))
    db.exec(sql"DELETE FROM runs WHERE id = 'r1'")
    for t in rebuilt: check db.scalar("SELECT count(*) FROM " & t & " WHERE run_id = 'r1'") == "0"
    check db.scalar("SELECT count(*) FROM steps WHERE run_id = 'r2'") == "3"
    check db.scalar("PRAGMA foreign_key_check") == ""
  test "NFR-010 the checks before the step count the rows that have no parent, one number for each key, and are 0 for a database that has none":
    let db = upTo(7)
    db.fillRun(1)
    for p in v8.preflight: check db.scalar(p.sql) == "0"
    db.exec(sql"INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES ('orphan-job', 't1', 'gone', 'k', 'OK', 'p')")
    db.exec(sql"INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, created_at) VALUES ('os', 't1', 'r1', 'nojob', 9, 'sh', 'OK', 'p', 'i', 'c', 1)")
    db.exec(sql"INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id) VALUES ('r1', 77, 1, 't1')")
    db.exec(sql"INSERT INTO run_journal (run_id, seq, tenant_id, kind, payload, result, created_at) VALUES ('gone', 1, 't1', 'k', 'p', 'r', 1)")
    db.exec(sql"INSERT INTO run_journal (run_id, seq, tenant_id, kind, payload, result, created_at) VALUES ('gone', 2, 't1', 'k', 'p', 'r', 1)")
    var counts: Table[string, string]
    for p in v8.preflight: counts[p.name] = db.scalar(p.sql)
    check counts["jobs.run_id has no run"] == "1" and counts["steps.job_id has no job"] == "1" and counts["step_attempts (run_id, ordinal) has no step"] == "1" and counts["run_journal.run_id has no run"] == "2"
    check counts["run_live.run_id has no run"] == "0" and counts["steps.run_id has no run"] == "0"
