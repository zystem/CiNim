## docs/database.md, 6.6 and 12.4 (step M8, item 5): the recovery codes of MFA in a table of their own (migration 11, `core/schemav11.nim`). Here, on SQLite in memory: the move of the text `user_mfa.recovery` into rows,
## the end of the column, the key and the cascade, and the statement that spends a code (it changes the row once, and says by which call). The code of `core/mfa.nim` against a real cluster, with the answers
## of both logins lost, is tests/integration/tmfa.nim.
import std/[unittest, strutils]
import db_connector/db_sqlite
import core/[schema, schemav11, migrate]

proc upTo(n: int): DbConn =
  result = open(":memory:", "", "", "")
  result.exec(sql"PRAGMA foreign_keys = ON")           # rqlite runs with -fk
  for m in migrations:
    if m.version <= n:
      for col in m.addColumns: result.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
      for st in m.statements: result.exec(sql(st))

proc person(db: DbConn; name, recovery: string; created = 5000'i64) =
  db.exec(sql"INSERT INTO user_mfa (user_name, enabled, last_counter, recovery, created_at) VALUES (?, 1, 0, ?, ?)", name, recovery, created)

proc nrows(db: DbConn; q: string; args: varargs[string, `$`]): int = parseInt(db.getValue(sql(q), args))

const spend = "UPDATE user_mfa_recovery SET used_at = ?, used_by = ? WHERE user_name = ? AND code_hash = ? AND used_at = 0"

suite "NFR-010 migration 11: the recovery codes of MFA in a table of their own":
  test "the step is number 11, and the core runs it":
    check v11.version == 11 and migrations.len >= 11 and migrations[10].version == 11
  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v11.checksum == "4c22d81a458d2a008bf3fa498e989640d34494d1f82af98c2310abc0295bceee"
  test "the text of hashes is cut into rows, one for each line, with the time of the person's row; a person with none has none; the column is gone":
    let db = upTo(10)
    db.person("ann", "h1\nh2\nh3", created = 7000)
    db.person("bob", "")
    db.person("cat", "only")
    for st in v11.statements: db.exec(sql(st))
    check db.nrows("SELECT count(*) FROM user_mfa_recovery WHERE user_name = 'ann'") == 3
    check db.getValue(sql"SELECT group_concat(code_hash, ',') FROM (SELECT code_hash FROM user_mfa_recovery WHERE user_name = 'ann' ORDER BY code_hash)") == "h1,h2,h3"
    check db.nrows("SELECT count(*) FROM user_mfa_recovery WHERE user_name = 'bob'") == 0
    check db.getValue(sql"SELECT code_hash FROM user_mfa_recovery WHERE user_name = 'cat'") == "only"
    check db.nrows("SELECT count(*) FROM user_mfa_recovery WHERE created_at = 7000 AND used_at = 0 AND used_by = ''") == 3
    expect DbError: discard db.getValue(sql"SELECT recovery FROM user_mfa LIMIT 1")
    check db.nrows("SELECT count(*) FROM user_mfa") == 3                                          # the people are still there
  test "a code that is moved is not in the table twice when the move is run again (INSERT OR IGNORE)":
    let db = upTo(10)
    db.person("ann", "h1\nh2")
    db.exec(sql(v11.statements[0]))
    db.exec(sql(v11.statements[1]))
    db.exec(sql(v11.statements[1]))
    check db.nrows("SELECT count(*) FROM user_mfa_recovery") == 2
  test "a code of a person who has no row in user_mfa is refused; the codes go with the row (ON DELETE CASCADE)":
    let db = upTo(11)
    expect DbError: db.exec(sql"INSERT INTO user_mfa_recovery (user_name, code_hash, created_at) VALUES ('nobody', 'h', 1)")
    db.exec(sql"INSERT INTO user_mfa (user_name, enabled, last_counter, created_at) VALUES ('ann', 1, 0, 1), ('bob', 1, 0, 1)")
    db.exec(sql"INSERT INTO user_mfa_recovery (user_name, code_hash, created_at, used_at, used_by) VALUES ('ann', 'a', 1, 0, ''), ('ann', 'b', 1, 9, 'x'), ('bob', 'a', 1, 0, '')")
    db.exec(sql"DELETE FROM user_mfa WHERE user_name = 'ann'")
    check db.nrows("SELECT count(*) FROM user_mfa_recovery WHERE user_name = 'ann'") == 0
    check db.nrows("SELECT count(*) FROM user_mfa_recovery WHERE user_name = 'bob'") == 1        # the other person keeps theirs
  test "the same hash may be held by two people, but not twice by one":
    let db = upTo(11)
    db.exec(sql"INSERT INTO user_mfa (user_name, enabled, last_counter, created_at) VALUES ('ann', 1, 0, 1), ('bob', 1, 0, 1)")
    db.exec(sql"INSERT INTO user_mfa_recovery (user_name, code_hash, created_at) VALUES ('ann', 'h', 1), ('bob', 'h', 1)")
    expect DbError: db.exec(sql"INSERT INTO user_mfa_recovery (user_name, code_hash, created_at) VALUES ('ann', 'h', 2)")

suite "docs/database.md 6.6 the statement that spends a code":
  proc fresh(): DbConn =
    result = upTo(11)
    result.exec(sql"INSERT INTO user_mfa (user_name, enabled, last_counter, created_at) VALUES ('ann', 1, 0, 1)")
    result.exec(sql"INSERT INTO user_mfa_recovery (user_name, code_hash, created_at) VALUES ('ann', 'a', 1), ('ann', 'b', 1)")
  test "the first call spends it and the second changes nothing, so two logins with one code cannot both pass":
    let db = fresh()
    check db.execAffectedRows(sql(spend), 111, "call-1", "ann", "a") == 1
    check db.execAffectedRows(sql(spend), 112, "call-2", "ann", "a") == 0
    check db.getValue(sql"SELECT used_by || '|' || used_at FROM user_mfa_recovery WHERE code_hash = 'a'") == "call-1|111"       # the row says which call spent it, and when
    check db.nrows("SELECT count(*) FROM user_mfa_recovery WHERE user_name = 'ann' AND used_at = 0") == 1
  test "a code that is not there, or is another person's, changes nothing":
    let db = fresh()
    check db.execAffectedRows(sql(spend), 1, "c", "ann", "zzz") == 0
    check db.execAffectedRows(sql(spend), 1, "c", "bob", "a") == 0
  test "two different codes of one person are spent independently (they were one text that two logins fought over)":
    let db = fresh()
    check db.execAffectedRows(sql(spend), 1, "c1", "ann", "a") == 1
    check db.execAffectedRows(sql(spend), 1, "c2", "ann", "b") == 1
    check db.nrows("SELECT count(*) FROM user_mfa_recovery WHERE used_at = 0") == 0
