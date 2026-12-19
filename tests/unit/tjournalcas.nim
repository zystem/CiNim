## docs/database.md, 6.2 and 12.4 (step M3), NFR-001: the journal of a run as a compare-and-swap. Migration 3 (`core/schemav3.nim`) makes the guard `journal_guard`: an insert into it in front of a
## batch is refused, and the whole transaction with it, unless the run's row in `run_live` holds the position (`journal_seq`) and the tip the writer read, and it leaves no row behind. Here the
## guard on SQLite in memory; the journal on rqlite, with a stale copy, a lost answer and threads, is tests/integration/tjournalcas.nim.
import std/[unittest, strutils]
import db_connector/db_sqlite
import core/[schema, schemav1, schemav2, schemav3]

proc fresh(): DbConn =
  result = open(":memory:", "", "", "")
  for st in v1.statements: result.exec(sql(st))
  for st in v2.statements: result.exec(sql(st))
  for st in v3.statements: result.exec(sql(st))
  result.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES ('r1', 't1', 'RUNNING', 1, 1)")
  result.exec(sql"INSERT INTO run_live (run_id, tenant_id, journal_seq, journal_tip) VALUES ('r1', 't1', 3, 'tip3')")

suite "NFR-001 the journal as a compare-and-swap: migration 3 (docs/database.md, 6.2)":
  let db = fresh()

  test "NFR-001 the step is number 3, it follows the writer epoch, and the core runs all three":
    check v3.version == 3
    check migrations.len >= 3 and migrations[2].version == 3          # later steps follow (core/schemav4.nim)

  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v3.checksum == "284a17dd4257e643b7626110952bdc2016fb5ae5cec260beec39a5afebb6a0c2"

  test "NFR-001 the statements are safe to run again: a second run changes nothing":
    let before = db.getAllRows(sql"SELECT type, name, sql FROM sqlite_schema ORDER BY name")
    for st in v3.statements: db.exec(sql(st))
    check db.getAllRows(sql"SELECT type, name, sql FROM sqlite_schema ORDER BY name") == before

  test "NFR-001 the table is STRICT":
    check db.getValue(sql"SELECT strict FROM pragma_table_list WHERE name = 'journal_guard'") == "1"

  test "NFR-001 the guard of the position and the tip that are held passes and leaves no row behind":
    db.exec(sql"INSERT INTO journal_guard (run_id, seq, tip) VALUES ('r1', 3, 'tip3')")
    check db.getValue(sql"SELECT count(*) FROM journal_guard") == "0"

  test "NFR-001 a stale position, a stale tip and a run that is not live are each refused, with the words the journal knows":
    for (run, seq, tip) in [("r1", "2", "tip3"), ("r1", "4", "tip3"), ("r1", "3", "tip2"), ("r1", "3", ""), ("r9", "3", "tip3")]:
      var msg = ""
      try: db.exec(sql"INSERT INTO journal_guard (run_id, seq, tip) VALUES (?, ?, ?)", run, seq, tip)
      except DbError: msg = getCurrentExceptionMsg()
      check (run, seq, tip, journalStaleMessage in msg) == (run, seq, tip, true)
      check db.getValue(sql"SELECT count(*) FROM journal_guard") == "0"

  test "NFR-001 a batch whose guard is refused is rolled back whole: what came before it and what came after":
    db.exec(sql"CREATE TABLE side (x INTEGER)")
    db.exec(sql"BEGIN")
    var failed = false
    try:
      db.exec(sql"INSERT INTO side (x) VALUES (1)")
      db.exec(sql"INSERT INTO journal_guard (run_id, seq, tip) VALUES ('r1', 1, 'tip3')")
      db.exec(sql"INSERT INTO side (x) VALUES (2)")
    except DbError: failed = true
    db.exec(sql"ROLLBACK")
    check failed
    check db.getValue(sql"SELECT count(*) FROM side") == "0"
