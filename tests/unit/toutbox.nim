## (Migration 6, the options of an audit sink, is the last suite of this file: it needs the same SQLite set-up.)
## docs/database.md, 5.7 and 12.4 (step M5), NFR-001: the outbox for the statuses of pull requests and the export of the audit. Migration 5 (`core/schemav5.nim`) makes the triggers `runs_pr_status_new` and
## `runs_pr_status_move`, which write the row of a run in the transaction of the change, drops `runs.status_sent` and turns the cursors of the audit sinks into ids of the outbox. Here the triggers and the
## move of the data on SQLite in memory; the core's own code against a real cluster is tests/integration/toutbox.nim.
import std/[unittest, strutils, json]
import db_connector/db_sqlite
import core/[schema, schemav1, schemav2, schemav3, schemav4, schemav5, schemav6, auditexport]

proc upTo4(): DbConn =
  result = open(":memory:", "", "", "")
  for m in [v1, v2, v3]:
    for st in m.statements: result.exec(sql(st))
  for col in v4.addColumns: result.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
  for st in v4.statements: result.exec(sql(st))

proc applyV5(db: DbConn) =
  for st in v5.statements: db.exec(sql(st))

proc addRun(db: DbConn; id, state: string; repo = "https://example.test/r.git"; created = 1000'i64; statusSent = "-") =
  ## `statusSent` is for a database that is before migration 5 (the column is there); "-" leaves it out
  db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at, source_repository) VALUES (?, 't1', ?, ?, ?, ?)", id, state, created, created, repo)
  if statusSent != "-": db.exec(sql"UPDATE runs SET status_sent = ? WHERE id = ?", statusSent, id)

proc rows(db: DbConn; topic: string): seq[Row] = db.getAllRows(sql"SELECT key, payload, created_at, sent_at, attempts FROM outbox WHERE topic = ? ORDER BY id", topic)

proc addEvent(db: DbConn; seq: int; before = "") =
  db.exec(sql"INSERT INTO audit_events (seq, at, actor, action, resource, outcome, detail, before, after, prev_hash, hash) VALUES (?, ?, 'user:ann', 'member.set', ?, 'ok', 'dev', ?, '', 'p', ?)",
          seq, seq * 1000, "bob-" & $seq, before, "h" & $seq)

suite "NFR-001 the outbox: migration 5 (docs/database.md, 5.7)":
  test "NFR-001 the step is number 5, it follows migration 4, and the core runs all five":
    check v5.version == 5
    check migrations.len >= 5 and migrations[4].version == 5

  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v5.checksum == "636d8f4b55a8c99aa3d4a5c1c168837b5f94ee40b7ab8f2ee6199612d9869ef0"

  test "NFR-001 a run made from a repository gets one row, with its state; a run with no repository gets none":
    let db = upTo4()
    db.applyV5()
    db.addRun("r1", "QUEUED")
    db.addRun("r2", "QUEUED", repo = "")
    let rs = db.rows("pr_status")
    check rs.len == 1 and rs[0][0] == "r1"
    let j = parseJson(rs[0][1])
    check j["run_id"].getStr == "r1" and j["state"].getStr == "QUEUED"
    check rs[0][3] == "0" and rs[0][4] == "0"

  test "NFR-001 a move of the state replaces the row (one row for a run), clears what was sent and the attempts; a change that is not of the state writes nothing":
    let db = upTo4()
    db.applyV5()
    db.addRun("r1", "QUEUED")
    db.exec(sql"UPDATE outbox SET sent_at = 5, attempts = 3, last_error = 'x', next_at = 9 WHERE topic = 'pr_status'")
    db.exec(sql"UPDATE runs SET fail_message = 'no state change' WHERE id = 'r1'")
    check db.rows("pr_status")[0][3] == "5"
    db.exec(sql"UPDATE runs SET state = 'RUNNING', updated_at = 2000 WHERE id = 'r1'")
    let rs = db.rows("pr_status")
    check rs.len == 1 and parseJson(rs[0][1])["state"].getStr == "RUNNING" and rs[0][2] == "2000" and rs[0][3] == "0" and rs[0][4] == "0"
    check db.getValue(sql"SELECT last_error || next_at FROM outbox WHERE topic = 'pr_status'") == "0"
    db.exec(sql"UPDATE runs SET state = 'RUNNING' WHERE id = 'r1'")          # the same state again: nothing to tell
    db.exec(sql"UPDATE outbox SET sent_at = 7 WHERE topic = 'pr_status'")
    db.exec(sql"UPDATE runs SET state = 'RUNNING', updated_at = 3000 WHERE id = 'r1'")
    check db.rows("pr_status")[0][3] == "7"

  test "NFR-001 the end of a run (the trigger of step M4) is told too, and so is a run that is run again":
    let db = upTo4()
    db.applyV5()
    db.addRun("r1", "RUNNING")
    db.exec(sql"UPDATE runs SET state = 'OK', finished_at = 5, updated_at = 5000 WHERE id = 'r1'")
    check parseJson(db.rows("pr_status")[0][1])["state"].getStr == "OK"
    db.exec(sql"UPDATE outbox SET sent_at = 1 WHERE topic = 'pr_status'")
    db.exec(sql"UPDATE runs SET state = 'RUNNING', updated_at = 6000 WHERE id = 'r1'")
    check db.rows("pr_status")[0][3] == "0" and parseJson(db.rows("pr_status")[0][1])["state"].getStr == "RUNNING"

  test "NFR-001 the column status_sent is gone; the runs of the last three days that were not told their state get a row, the others do not":
    let db = upTo4()
    let day = 86400000'i64
    db.addRun("old", "OK", created = 1000, statusSent = "")                                # three days older than the newest: not told again
    db.addRun("told", "OK", created = 10 * day, statusSent = "OK")
    db.addRun("late", "FAILED", created = 10 * day + 5, statusSent = "RUNNING")
    db.addRun("norepo", "FAILED", repo = "", created = 10 * day + 6, statusSent = "")
    db.applyV5()
    let rs = db.rows("pr_status")
    check rs.len == 1 and rs[0][0] == "late" and parseJson(rs[0][1])["state"].getStr == "FAILED"
    expect DbError: discard db.getValue(sql"SELECT status_sent FROM runs LIMIT 1")

  test "NFR-001 the events of the audit that the slowest enabled sink was not given are written to the outbox in the order of seq, and the cursors become ids of the outbox":
    let db = upTo4()
    for i in 1 .. 6: db.addEvent(i, before = (if i == 5: "old value" else: ""))
    db.exec(sql"INSERT INTO audit_sinks (name, url, enabled, cursor) VALUES ('a', 'https://a', 1, 2), ('b', 'https://b', 1, 4), ('off', 'https://o', 0, 1), ('done', 'https://d', 0, 6)")
    db.applyV5()
    let rs = db.rows("audit_export")
    check rs.len == 4 and parseJson(rs[0][1])["id"].getInt == 3 and parseJson(rs[3][1])["id"].getInt == 6 and rs[0][0] == "h3"                       # seq 3 to 6: after the cursor of the slowest enabled sink (2)
    check parseJson(rs[2][1])["changed"].getBool and not parseJson(rs[0][1]).hasKey("changed")
    let first = parseJson(rs[0][1])
    check first["id"].getInt == 3 and first["source"].getStr == "cinim" and first["type"].getStr == "audit" and first["action"].getStr == "member.set" and first["target"].getStr == "bob-3" and
          first["time"].getStr == "1970-01-01T00:00:03Z" and first["at"].getInt == 3
    var ids: seq[int]
    for r in db.getAllRows(sql"SELECT id FROM outbox WHERE topic = 'audit_export' ORDER BY json_extract(payload, '$.id')"): ids.add parseInt(r[0])
    check ids == @[ids[0], ids[0] + 1, ids[0] + 2, ids[0] + 3]                         # the ids follow seq
    check db.getValue(sql"SELECT cursor FROM audit_sinks WHERE name = 'a'") == "0"        # a was given seq 2: it is before the first row, so the next row is the first
    check db.getValue(sql"SELECT cursor FROM audit_sinks WHERE name = 'b'") == $ids[1]    # b was given seq 4, the second row
    check db.getValue(sql"SELECT cursor FROM audit_sinks WHERE name = 'off'") == "0"      # a sink that is switched off and is behind starts at the oldest row kept
    check db.getValue(sql"SELECT cursor FROM audit_sinks WHERE name = 'done'") == $ids[3]

  test "NFR-001 the line the migration writes is the line eventJson makes, key for key":
    let db = upTo4()
    db.addEvent(1)
    db.addEvent(2, before = "x")
    db.exec(sql"INSERT INTO audit_sinks (name, url, enabled, cursor) VALUES ('a', 'https://a', 1, 0)")
    db.applyV5()
    let rs = db.rows("audit_export")
    check rs.len == 2
    check parseJson(rs[0][1]) == parseJson(eventJson(1, 1, "user:ann", "member.set", "bob-1", "ok", "dev", false))
    check parseJson(rs[1][1]) == parseJson(eventJson(2, 2, "user:ann", "member.set", "bob-2", "ok", "dev", true))

  test "NFR-001 no enabled sink: nothing of the audit is written to the outbox by the migration":
    let db = upTo4()
    db.addEvent(1)
    db.exec(sql"INSERT INTO audit_sinks (name, url, enabled, cursor) VALUES ('off', 'https://o', 0, 0)")
    db.applyV5()
    check db.rows("audit_export").len == 0

suite "D-97 migration 6: the options of an audit sink (docs/database.md, 12.4 M5a)":
  proc applyV6(db: DbConn) =
    for col in v6.addColumns: db.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
    for st in v6.statements: db.exec(sql(st))
  test "NFR-001 the step is number 6, and the core runs all six":
    check v6.version == 6 and migrations.len >= 6 and migrations[5].version == 6
  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v6.checksum == "1068a9a62d912996fab1e725b27af61917a4d843491a99269867a79a4e2eb163"
  test "D-97 the sinks that exist keep what they did: syslog over UDP and TCP send RFC 3164 (TCP a message to a line), the others have no options":
    let db = upTo4()
    db.applyV5()
    db.exec(sql"INSERT INTO audit_sinks (name, url, enabled, cursor) VALUES ('u', 'syslog+udp://h:514', 1, 3), ('t', 'syslog+tcp://h:514', 1, 4), ('h', 'https://siem/in', 1, 5)")
    db.applyV6()
    check parseJson(db.getValue(sql"SELECT options FROM audit_sinks WHERE name = 'u'")) == %*{"format": "rfc3164", "max_bytes": 2048}
    check parseJson(db.getValue(sql"SELECT options FROM audit_sinks WHERE name = 't'")) == %*{"format": "rfc3164", "framing": "newline"}
    check db.getValue(sql"SELECT options FROM audit_sinks WHERE name = 'h'") == "{}"
    check db.getValue(sql"SELECT cursor FROM audit_sinks WHERE name = 'u'") == "3"
  test "D-97 the column takes JSON only":
    let db = upTo4()
    db.applyV5()
    db.applyV6()
    expect DbError: db.exec(sql"INSERT INTO audit_sinks (name, url, options) VALUES ('x', 'stdout:', 'not json')")
