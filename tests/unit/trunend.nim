## docs/database.md, 5.3 and 12.4 (step M4), NFR-001: `run_live` ends with its run. Migration 4 (`core/schemav4.nim`) makes the trigger `runs_end`: when `runs.state` moves into a final state the same
## transaction writes `steps_total`, `steps_failed`, `journal_tip` and `lease_attempt` into the row of the run and deletes the row of `run_live`, whatever sent the update. Here the rule and the
## move of the data on SQLite in memory; every way a run ends, through the core's own code and a real rqlite, is tests/integration/trunend.nim.
import std/[unittest, strutils]
import db_connector/db_sqlite
import core/[schema, schemav1, schemav2, schemav3, schemav4]

const finals = ["OK", "FAILED", "ABORTED", "SKIPPED", "TIMED_OUT", "INFRASTRUCTURE_ERROR"]

proc upTo3(): DbConn =
  result = open(":memory:", "", "", "")
  for m in [v1, v2, v3]:
    for st in m.statements: result.exec(sql(st))

proc applyV4(db: DbConn) =
  for col in v4.addColumns: db.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
  for st in v4.statements: db.exec(sql(st))

proc addRun(db: DbConn; id, state: string; leaseAttempt = 3; tip = "tip9"; statusSent = "") =
  db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES (?, 't1', ?, 1, 1)", id, state)
  if state notin finals:
    db.exec(sql"INSERT INTO run_live (run_id, tenant_id, lease_attempt, journal_seq, journal_tip) VALUES (?, 't1', ?, 4, ?)", id, leaseAttempt, tip)
    if statusSent.len > 0: db.exec(sql"UPDATE run_live SET status_sent = ? WHERE run_id = ?", statusSent, id)

proc addStep(db: DbConn; run: string; ordinal: int; state: string) =
  db.exec(sql"INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, ?, 'OK', 'p')", "j" & run & $ordinal, run, "k" & $ordinal)
  db.exec(sql"INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at) VALUES (?, 't1', ?, ?, ?, 'sh', ?, 'p', 'i', 'c', '', 1)",
          "s" & run & $ordinal, run, "j" & run & $ordinal, ordinal, state)

proc live(db: DbConn; run: string): int = parseInt(db.getValue(sql"SELECT count(*) FROM run_live WHERE run_id = ?", run))

suite "NFR-001 run_live ends with its run: migration 4 (docs/database.md, 5.3)":
  test "NFR-001 the step is number 4, it follows the journal guard, and the core runs all four":
    check v4.version == 4
    check migrations.len >= 4 and migrations[3].version == 4

  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v4.checksum == "266d85bd8c8fdd73996652fd3f831987c44d959cbaf979af51205212d9fe1c78"

  test "NFR-001 every move into a final state deletes the live row and writes the run's totals, the tip and the lease attempt":
    for state in finals:
      let db = upTo3()
      db.applyV4()
      db.addRun("r1", "RUNNING")
      db.addStep("r1", 0, "OK")
      db.addStep("r1", 1, "FAILED")
      db.addStep("r1", 2, "LOST")
      db.addStep("r1", 3, "TIMED_OUT")
      db.addStep("r1", 4, "ABORTED")
      db.exec(sql"UPDATE runs SET state = ?, finished_at = 5 WHERE id = 'r1'", state)
      check db.live("r1") == 0
      let row = db.getRow(sql"SELECT steps_total, steps_failed, journal_tip, lease_attempt FROM runs WHERE id = 'r1'")
      check row == @["5", "3", "tip9", "3"]
      db.close()

  test "NFR-001 a move that is not into a final state leaves the live row and the run as they are":
    let db = upTo3()
    db.applyV4()
    db.addRun("r1", "QUEUED")
    db.addRun("r2", "WAITING")
    db.exec(sql"UPDATE runs SET state = 'RUNNING' WHERE id = 'r1'")
    db.exec(sql"UPDATE runs SET state = 'QUEUED' WHERE id = 'r2'")
    check db.live("r1") == 1 and db.live("r2") == 1
    check db.getValue(sql"SELECT journal_tip || lease_attempt FROM runs WHERE id = 'r1'") == "0"
    db.close()

  test "NFR-001 a run that is final already is not written again by a move to another final state, and an update that does not touch the state does nothing":
    let db = upTo3()
    db.applyV4()
    db.addRun("r1", "RUNNING")
    db.exec(sql"UPDATE runs SET state = 'FAILED', finished_at = 5 WHERE id = 'r1'")
    db.exec(sql"UPDATE runs SET journal_tip = 'other', lease_attempt = 9 WHERE id = 'r1'")
    db.exec(sql"UPDATE runs SET state = 'ABORTED' WHERE id = 'r1'")
    check db.getRow(sql"SELECT journal_tip, lease_attempt FROM runs WHERE id = 'r1'") == @["other", "9"]
    db.close()

  test "NFR-001 a run that is run again (a retry) leaves its final state with its totals and its tip, and the live row is made again by the code that reopens it":
    let db = upTo3()
    db.applyV4()
    db.addRun("r1", "RUNNING", leaseAttempt = 7)
    db.exec(sql"UPDATE runs SET state = 'FAILED', finished_at = 5 WHERE id = 'r1'")
    db.exec(sql"UPDATE runs SET state = 'RUNNING', finished_at = 0 WHERE id = 'r1'")
    check db.live("r1") == 0
    check db.getRow(sql"SELECT journal_tip, lease_attempt FROM runs WHERE id = 'r1'") == @["tip9", "7"]
    db.exec(sql"INSERT INTO run_live (run_id, tenant_id, profile_id, lease_attempt, journal_seq, journal_tip) SELECT id, tenant_id, profile_id, lease_attempt, 4, journal_tip FROM runs WHERE id = 'r1'")
    db.exec(sql"UPDATE runs SET state = 'OK', finished_at = 9 WHERE id = 'r1'")
    check db.live("r1") == 0
    db.close()

  test "NFR-001 the statements are safe to run again: a second run changes nothing":
    let db = upTo3()
    db.applyV4()
    db.addRun("r1", "RUNNING")
    db.exec(sql"UPDATE runs SET state = 'OK', finished_at = 5 WHERE id = 'r1'")
    let before = (db.getAllRows(sql"SELECT type, name, sql FROM sqlite_schema ORDER BY name"), db.getAllRows(sql"SELECT * FROM runs"))
    for st in v4.statements: db.exec(sql(st))
    check (db.getAllRows(sql"SELECT type, name, sql FROM sqlite_schema ORDER BY name"), db.getAllRows(sql"SELECT * FROM runs")) == before
    db.close()

suite "NFR-001 run_live ends with its run: the runs that ended before migration 4":
  test "NFR-001 a run that ended keeps what its live row held, its totals are counted, and its live row goes":
    let db = upTo3()
    db.addRun("done", "OK", leaseAttempt = 5, tip = "tipD", statusSent = "OK")
    db.exec(sql"UPDATE runs SET finished_at = 5 WHERE id = 'done'")          # written by hand: the live row of an ended run, as the old code left it
    db.exec(sql"INSERT INTO run_live (run_id, tenant_id, lease_attempt, journal_tip) VALUES ('done', 't1', 5, 'tipD')")
    db.exec(sql"UPDATE run_live SET status_sent = 'OK' WHERE run_id = 'done'")
    db.addStep("done", 0, "OK")
    db.addStep("done", 1, "FAILED")
    db.addRun("alive", "RUNNING", leaseAttempt = 2, tip = "tipA", statusSent = "RUNNING")
    db.applyV4()
    check db.live("done") == 0 and db.live("alive") == 1
    check db.getRow(sql"SELECT steps_total, steps_failed, journal_tip, lease_attempt, status_sent FROM runs WHERE id = 'done'") == @["2", "1", "tipD", "5", "OK"]
    check db.getRow(sql"SELECT journal_tip, lease_attempt, status_sent FROM runs WHERE id = 'alive'") == @["", "0", ""]
    db.close()

  test "NFR-001 a tip that the run kept is not overwritten by the live row's, and an archived run is taken as told":
    let db = upTo3()
    db.addRun("done", "OK")
    db.exec(sql"UPDATE runs SET finished_at = 5, journal_tip = 'kept' WHERE id = 'done'")
    db.addRun("old", "FAILED")
    db.exec(sql"UPDATE runs SET finished_at = 5, archived_at = 7, steps_total = 4 WHERE id = 'old'")
    db.applyV4()
    check db.getValue(sql"SELECT journal_tip FROM runs WHERE id = 'done'") == "kept"
    check db.getRow(sql"SELECT status_sent, steps_total FROM runs WHERE id = 'old'") == @["FAILED", "4"]
    db.close()
