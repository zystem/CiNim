## docs/database.md, section 12.1, stage 9: the move of the configuration from the old schema to schema v1 (tools/move/moveconfig.nim), checked on SQLite in memory: no cluster is needed to see that
## every column is carried, every time is in milliseconds and the rows fit the STRICT tables of schema v1. tests/integration/tmoveconfig.nim runs the whole move through rqlite.
import std/[unittest, json, strutils, sets, tables, sequtils]
import db_connector/db_sqlite
import ../../tools/move/[moveconfig, oldschema]
import core/[schema, schemav1]
import ../support/[oldconfig, sqlitejson]

proc oldDb(): DbConn =
  result = open(":memory:", "", "", "")
  for st in oldDatabase(): result.exec(sql(st))

proc newDb(): DbConn =
  result = open(":memory:", "", "", "")
  for st in v1.statements: result.exec(sql(st))

func literal(v: JsonNode): string =
  case v.kind
  of JNull: "NULL"
  of JInt: $v.getBiggestInt
  of JString: "'" & v.getStr.replace("'", "''") & "'"
  else: "'" & $v & "'"

proc exported(): JsonNode =
  let db = oldDb()
  exportConfig(proc (s: string): JsonNode = db.queryJson(s), 1800000000)

proc entry(doc: JsonNode; table: string; n = 0): JsonNode =
  var k = 0
  for tb in doc["tables"]:
    if tb["table"].getStr == table:
      if k == n: return tb
      inc k
  raise newException(KeyError, table)

func cell(tb: JsonNode; row: int; col: string): JsonNode =
  for i in 0 ..< tb["columns"].len:
    if tb["columns"][i].getStr == col: return tb["rows"][row][i]
  raise newException(KeyError, col)

proc applied(doc: JsonNode): DbConn =
  ## the document written into an empty schema v1 on SQLite, as `importConfig` writes it into rqlite
  result = newDb()
  for tb in doc["tables"]:
    var cols: seq[string]
    for col in tb["columns"]: cols.add col.getStr
    for row in tb["rows"]:
      var vals: seq[string]
      for v in row: vals.add literal(v)
      result.exec(sql("INSERT INTO " & tb["table"].getStr & " (" & cols.join(", ") & ") VALUES (" & vals.join(", ") & ")"))

suite "docs/database.md 12.1 the old schema is kept as it was":
  test "12.1 the step of the old schema has the checksum that the old release wrote into schema_migrations":
    check oldStep.checksum == "4a2112a5bff5805095dea159c693be7fafeecf173f367bab62339772867618ed"

suite "docs/database.md 12.1 what is carried over":
  let nv = newDb()
  let newTables = block:
    var r: HashSet[string]
    for row in nv.getAllRows(sql"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"): r.incl row[0]
    r

  test "12.1 every table of schema v1 is carried or named as one that is not: a new table makes this test fail until somebody decides":
    var carried: HashSet[string]
    for m in moves: carried.incl m.table
    for tb in newTables:
      if tb == "schema_migrations": continue
      check (tb in carried) != (tb in notCarried)          # exactly one of the two
    for tb in carried: check tb in newTables
    for tb in notCarried: check tb in newTables

  test "12.1 the columns of a move are columns of the new table, and every column the table needs without a default is in it":
    for m in moves:
      var have: HashSet[string]
      for col in m.cols: have.incl col.name
      var all, required: HashSet[string]
      for r in nv.getAllRows(sql("SELECT name, \"notnull\", dflt_value FROM pragma_table_info('" & m.table & "')")):
        all.incl r[0]
        if r[1] == "1" and r[2].len == 0: required.incl r[0]
      for n in have: check n in all
      for n in required:
        if n notin have: checkpoint m.table & "." & n & " has no default and is not carried"
        check n in have

  test "12.1 every time column is multiplied by 1000: seconds in the old schema, milliseconds in v1":
    for m in moves:
      for col in m.cols:
        if col.name.endsWith("_at") or col.name.endsWith("_until"):
          if col.expr notin ["0", "''"]:
            checkpoint m.table & "." & col.name & " is " & col.expr
            check "1000" in col.expr

suite "docs/database.md 12.1 the export":
  let doc = exported()

  test "12.1 the document says what it is, and for which schema it was made":
    check doc["format"].getStr == formatName
    check doc["target_step"]["checksum"].getStr == v1.checksum
    check doc["source_step"]["checksum"].getStr == oldStep.checksum

  test "12.1 times become milliseconds, the text of the seconds of an organisation too":
    let orgs = doc.entry("organizations")
    check orgs.cell(0, "created_at").getBiggestInt == 1700000000000'i64
    check orgs.cell(1, "disabled_at").getBiggestInt == 1700005000000'i64
    check orgs.cell(0, "disabled_at").getBiggestInt == 0              # never stays never
    check doc.entry("users").cell(1, "created_at").getBiggestInt == 1700001100000'i64
    check doc.entry("controller_credentials").cell(0, "bootstrap_expires_at").getBiggestInt == 1700002500000'i64
    check doc.entry("role_bindings").cell(0, "expires_at").getBiggestInt == 1800000000000'i64

  test "12.1 groups and their settings are two tables now: the policy of a group carries the cache limits, a group with none has zero":
    let pol = doc.entry("group_policy")
    check pol["rows"].len == 2
    check pol.cell(0, "group_id").getStr == "g1"
    check pol.cell(0, "cache_quota_bytes").getBiggestInt == 1000000
    check pol.cell(0, "cache_retention_days").getBiggestInt == 7
    check pol.cell(0, "required_approvals").getBiggestInt == 2
    check pol.cell(0, "max_step_timeout").getBiggestInt == 3600
    check pol.cell(1, "cache_quota_bytes").getBiggestInt == 0
    check doc.entry("groups").cell(0, "repository").getStr == "https://git.example/web.git"

  test "12.1 the variables of the three levels are one table; one of a group that is gone is left out and the report says so":
    var rows = 0
    var kinds: HashSet[string]
    var orphan = 0
    for tb in doc["tables"]:
      if tb["table"].getStr != "variables": continue
      rows += tb["rows"].len
      for i in 0 ..< tb["rows"].len: kinds.incl tb.cell(i, "scope_kind").getStr
      if tb["old_table"].getStr == "group_variables": orphan = tb["old_rows"].getInt - tb["rows"].len
    check rows == 3
    check kinds == ["shard", "org", "group"].toHashSet
    check orphan == 1
    check doc.entry("variables", 2).cell(0, "tenant_id").getStr == "org1"      # the tenant of a group's variable is the group's

  test "12.1 a member of a team has the tenant of the team, a secret stays sealed as it was, the cursor of a sink starts again":
    check doc.entry("team_members").cell(0, "tenant_id").getStr == "org1"
    check doc.entry("secrets").cell(0, "value_enc").getStr == "sealed:abc"
    check doc.entry("secrets").cell(0, "protected").getBiggestInt == 1
    check doc.entry("org_keys").cell(0, "wrapped").getStr == "wrapped-key"
    check doc.entry("vault_meta").cell(0, "value").getStr == "sealed-check"
    check doc.entry("audit_sinks").cell(0, "cursor").getBiggestInt == 0
    check doc.entry("audit_sinks").cell(0, "last_ok_at").getBiggestInt == 1700002400000'i64

  test "12.1 what the new schema has no column for is left behind: the cluster of an execution profile":
    check "cluster_id" notin doc.entry("execution_profiles")["columns"].mapIt(it.getStr)
    check doc.entry("execution_profiles").cell(0, "namespace").getStr == "acme-ns"

  test "12.1 the last record of the old audit log is named for the first record of the new chain":
    check doc["old_audit"]["records"].getInt == 2
    check doc["old_audit"]["id"].getInt == 2
    check doc["old_audit"]["digest"].getStr.len == 64

  test "12.1 every row of every table fits the STRICT tables and the checks of schema v1, and the rows are all there":
    let db = doc.applied
    var perTable = initTable[string, int]()
    for tb in doc["tables"]: perTable[tb["table"].getStr] = perTable.getOrDefault(tb["table"].getStr) + tb["rows"].len
    for name, n in perTable:
      check db.getValue(sql("SELECT count(*) FROM " & name)) == $n

  test "12.1 every old table that is carried had a row in the fixture: a table the test never fills would pass whatever the query says":
    for m in moves:
      let tb = doc.entry(m.table)
      var total = 0
      for t2 in doc["tables"]:
        if t2["table"].getStr == m.table: total += t2["rows"].len
      checkpoint m.table
      check total > 0

suite "docs/database.md 12.1 the export looks at the database before it reads it":
  test "12.1 the columns that the export expects are the columns of the old definitions, in their order, for every table":
    let db = oldDb()
    let want = oldColumns()
    check want.len > 40
    for table, cols in want:
      var have: seq[string]
      for r in db.getAllRows(sql("SELECT name FROM pragma_table_info('" & table & "') ORDER BY cid")): have.add r[0]
      checkpoint table
      check have == cols

  test "12.1 a database with no schema_migrations but the old tables is exported: the core before the numbered steps wrote none, and its schema was this one":
    let db = oldDb()
    db.exec(sql"DROP TABLE schema_migrations")
    let doc = exportConfig(proc (s: string): JsonNode = db.queryJson(s), 1)
    check doc["source_step"]["version"].getInt == 0
    check doc.entry("users")["rows"].len == 2

  test "12.1 an empty database is refused, with the first problems named":
    let db = open(":memory:", "", "", "")
    try:
      discard exportConfig(proc (s: string): JsonNode = db.queryJson(s), 1)
      fail()
    except MoveError as e:
      check "is not of the old schema" in e.msg
      check "the table organizations is missing" in e.msg

  test "12.1 a table that lacks a column the export reads is refused, and the column is named":
    let db = oldDb()
    db.exec(sql"ALTER TABLE users DROP COLUMN dn")
    try:
      discard exportConfig(proc (s: string): JsonNode = db.queryJson(s), 1)
      fail()
    except MoveError as e:
      check "the table users has no column dn" in e.msg

  test "12.1 a column that the old schema does not have does no harm":
    let db = oldDb()
    db.exec(sql"ALTER TABLE users ADD COLUMN extra TEXT NOT NULL DEFAULT ''")
    check exportConfig(proc (s: string): JsonNode = db.queryJson(s), 1).entry("users")["rows"].len == 2

  test "12.1 a step 1 with another checksum is refused, with the way out in the message":
    let db = oldDb()
    db.exec(sql"UPDATE schema_migrations SET checksum = 'abc'")
    try:
      discard exportConfig(proc (s: string): JsonNode = db.queryJson(s), 1)
      fail()
    except MoveError as e:
      check "last release of the old core" in e.msg

  test "12.1 a database that is already on schema v1 (a step 2) is refused too":
    let db = oldDb()
    db.exec(sql"INSERT INTO schema_migrations (version, name, checksum, applied_at) VALUES (2, 'x', 'y', 1)")
    expect MoveError:
      discard exportConfig(proc (s: string): JsonNode = db.queryJson(s), 1)
