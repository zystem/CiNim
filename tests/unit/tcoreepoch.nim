## docs/database.md, 6.7 and 12.4 (step M2), NFR-001: the writer epoch of the core, a safeguard for the moment two cores overlap (a rolling update; the owner, 2026-12-19). Here the parts that need
## no cluster: migration 2 on SQLite in memory (the table, the fence that refuses a batch of a core that is not the holder, and leaves no row behind), and the batch the client builds
## (`withFence` of `src/common/rqlite.nim`). The two cores on rqlite are tests/integration/tcoreepoch.nim.
import std/[unittest, json, strutils]
import db_connector/db_sqlite
import common/rqlite
import core/[schema, schemav1, schemav2]

proc fresh(): DbConn =
  result = open(":memory:", "", "", "")
  for st in v1.statements: result.exec(sql(st))
  for st in v2.statements: result.exec(sql(st))

suite "NFR-001 the writer epoch: migration 2 (docs/database.md, 6.7)":
  let db = fresh()

  test "NFR-001 the step is number 2, it follows schema v1, and the core runs both":
    check v2.version == 2
    check migrationsV1.len == 1
    check migrations.len >= 2 and migrations[0].version == 1 and migrations[1].version == 2      # later steps follow (core/schemav3.nim)

  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v2.checksum == "f6c3eeb8ed252602b30989d3629f6dba2d53bf393deb75ab7796414f9abfd3f3"

  test "NFR-001 the statements are safe to run again: a second run changes nothing":
    let before = db.getAllRows(sql"SELECT type, name, sql FROM sqlite_schema ORDER BY name")
    let epochBefore = db.getAllRows(sql"SELECT id, epoch, holder, started_at FROM core_epoch")
    for st in v2.statements: db.exec(sql(st))
    check db.getAllRows(sql"SELECT type, name, sql FROM sqlite_schema ORDER BY name") == before
    check db.getAllRows(sql"SELECT id, epoch, holder, started_at FROM core_epoch") == epochBefore

  test "NFR-001 the epoch is one row that starts at 0, and no other row can be made":
    check db.getAllRows(sql"SELECT id, epoch, holder, started_at FROM core_epoch") == @[@["1", "0", "", "0"]]
    expect DbError: db.exec(sql"INSERT INTO core_epoch (id, epoch, holder, started_at) VALUES (2, 1, 'x', 1)")

  test "NFR-001 both tables are STRICT":
    for t in ["core_epoch", "epoch_fence"]:
      check db.getValue(sql"SELECT strict FROM pragma_table_list WHERE name = ?", t) == "1"

  test "NFR-001 the fence of the holder passes and leaves no row behind":
    db.exec(sql"UPDATE core_epoch SET epoch = 7 WHERE id = 1")
    db.exec(sql"INSERT INTO epoch_fence (epoch) VALUES (7)")
    check db.getValue(sql"SELECT count(*) FROM epoch_fence") == "0"

  test "NFR-001 the fence of a core that is not the holder is refused with the words the client knows":
    for old in [6, 8, 0]:
      var msg = ""
      try: db.exec(sql"INSERT INTO epoch_fence (epoch) VALUES (?)", $old)
      except DbError: msg = getCurrentExceptionMsg()
      check fenceMessage in msg
      check db.getValue(sql"SELECT count(*) FROM epoch_fence") == "0"

  test "NFR-001 a batch whose fence is refused is rolled back whole: the statements before it and after it":
    db.exec(sql"CREATE TABLE side (x INTEGER)")
    db.exec(sql"BEGIN")
    var failed = false
    try:
      db.exec(sql"INSERT INTO side (x) VALUES (1)")
      db.exec(sql"INSERT INTO epoch_fence (epoch) VALUES (3)")
      db.exec(sql"INSERT INTO side (x) VALUES (2)")
    except DbError: failed = true
    db.exec(sql"ROLLBACK")
    check failed
    check db.getValue(sql"SELECT count(*) FROM side") == "0"

suite "NFR-001 the batch of a core that has an epoch (docs/database.md, 6.7)":
  test "NFR-001 the fence is the first statement and the others follow in their order, strings and arrays as they were":
    let b = withFence(%*["DELETE FROM a", ["INSERT INTO b (x) VALUES (?)", 1]], 5)
    check b.len == 3
    check b[0] == %*["INSERT INTO epoch_fence (epoch) VALUES (?)", 5]
    check b[1] == %"DELETE FROM a"
    check b[2] == %*["INSERT INTO b (x) VALUES (?)", 1]

  test "NFR-001 the batch that was given is not changed":
    let given = %*[["DELETE FROM a"]]
    discard withFence(given, 9)
    check given == %*[["DELETE FROM a"]]

  test "NFR-001 a refused fence is a refusal that is never sent again, and it is told from every other error":
    check outcomeOfAnswer(200, fenceMessage) == roRefused
    check isFenceError(fenceMessage)
    check isFenceError("SQL logic error: " & fenceMessage)
    check not isFenceError("UNIQUE constraint failed: runs.id")
