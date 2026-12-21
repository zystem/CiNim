## docs/database.md, section 5 and 5.10, NFR-010: the rules of schema v1 (`src/core/schemav1.nim`), checked on SQLite in memory (the SQLite of rqlite 10.9 is 3.4x, `STRICT` needs 3.37; no cluster
## is needed here, `tests/integration/tschemav1.nim` runs it through rqlite). A table that breaks a rule, or has no row in the table of section 5.10, fails here.
import std/[unittest, strutils, sets, tables, os, json]
import db_connector/db_sqlite
import core/[schema, schemav1]

const
  # the tables of the shard itself: no `tenant_id` (docs/database.md, principle 7). `organizations` has the id of the tenant as its key; a user, a role and the key of the vault belong to the
  # shard; a bundle is kept once for each content, whoever's script it is; the audit chain is one for the shard
  shardTables = ["organizations", "users", "roles", "role_permissions", "vault_meta", "audit_sinks", "user_mfa", "user_mfa_recovery", "webauthn_credentials", "bundles", "audit_anchors", "restore_drills", "core_epoch", "epoch_fence", "journal_guard"]
  timeNames = ["at", "since", "not_before", "approval_deadline"]    ## besides the names that end in `_at` or `_until`

proc fresh(): DbConn =
  ## schema v1 and every step after it, as `migrate` applies them (core/schema.nim: `migrations`; the columns of a step first, then its statements): the rules of the schema hold for each step,
  ## and a step that is added is under them without a line here (the list was written out by hand before, and left out steps 9, 10 and 12)
  result = open(":memory:", "", "", "")
  for m in migrations:
    for col in m.addColumns: result.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
    for st in m.statements: result.exec(sql(st))

proc tables(db: DbConn): seq[string] =
  for r in db.getAllRows(sql"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"): result.add r[0]

proc docTables(): Table[string, seq[string]] =
  ## the rows of the table of section 5.10 of docs/database.md: `| `name` | owner | class | term |`
  var inSection = false
  for line in lines(currentSourcePath.parentDir / ".." / ".." / "docs" / "database.md"):
    if line.startsWith("### 5.10"): inSection = true; continue
    if inSection and line.startsWith("##"): break
    if inSection and line.startsWith("| `"):
      let cells = line.split('|')
      let name = cells[1].strip.strip(chars = {'`'})
      result[name] = @[cells[2].strip, cells[3].strip, cells[4].strip]

suite "NFR-010 schema v1: the rules of docs/database.md, section 4":
  let db = fresh()
  let names = db.tables

  test "NFR-010 the step is number 1 and its checksum does not change after it was released":
    check v1.version == 1
    check v1.checksum == "5cfe9602de0fd09737523b97184acf25baa174ae42ba4f79f3e5f33335a28740"

  test "NFR-010 the statements are safe to run again: a second run changes nothing":
    let before = db.getAllRows(sql"SELECT type, name, sql FROM sqlite_schema ORDER BY name")
    for st in v1.statements: db.exec(sql(st))
    check db.getAllRows(sql"SELECT type, name, sql FROM sqlite_schema ORDER BY name") == before

  test "NFR-010 every table is STRICT":
    for t in names:
      check db.getValue(sql"SELECT strict FROM pragma_table_list WHERE name = ?", t) == "1"

  test "NFR-010 a time is an INTEGER (a column that ends in _at or _until, or is named at, since, not_before)":
    var seen = 0
    for t in names:
      for c in db.getAllRows(sql"SELECT name, type FROM pragma_table_info(?)", t):
        let n = c[0]
        if n.endsWith("_at") or n.endsWith("_until") or n in timeNames:
          inc seen
          check (t & "." & n & " " & c[1]) == (t & "." & n & " INTEGER")
    check seen > 60

  test "NFR-010 a row of an organisation has a tenant_id: every table has the column, the shard's own tables are named in this test":
    for t in names:
      let hasTenant = db.getValue(sql"SELECT count(*) FROM pragma_table_info(?) WHERE name = 'tenant_id'", t) == "1"
      check (t, hasTenant or t in shardTables) == (t, true)
    for t in shardTables:
      check t in names
    # a table that is not the shard's has the column: a shard table that got one by mistake is found as well
    for t in shardTables:
      check db.getValue(sql"SELECT count(*) FROM pragma_table_info(?) WHERE name = 'tenant_id'", t) == "0"

  test "NFR-010 a flag that is checked takes 0 or 1 only, and a column of an INTEGER does not take text (STRICT)":
    db.exec(sql"INSERT INTO org_keys (tenant_id, wrapped, created_at) VALUES ('t', 'w', 1)")
    expect DbError: db.exec(sql"INSERT INTO org_keys (tenant_id, wrapped, created_at) VALUES ('u', 'w', 'yesterday')")
    expect DbError: db.exec(sql"INSERT INTO secrets (tenant_id, name, version, protected, updated_at) VALUES ('t', 'a', 1, 2, 1)")
    db.exec(sql"INSERT INTO secrets (tenant_id, name, version, protected, updated_at) VALUES ('t', 'a', 1, 1, 1)")

  test "NFR-010 the JSON that is checked is JSON: the module digests of a bundle, the payload of the outbox":
    expect DbError: db.exec(sql"INSERT INTO bundles (digest, source, module_digests, created_at) VALUES ('d', 's', 'not json', 1)")
    db.exec(sql"INSERT INTO bundles (digest, source, module_digests, created_at) VALUES ('d', 's', '[]', 1)")
    expect DbError: db.exec(sql"INSERT INTO outbox (tenant_id, topic, key, payload, created_at) VALUES ('t', 'webhook', 'k', '{', 1)")
    db.exec(sql"INSERT INTO outbox (tenant_id, topic, key, payload, created_at) VALUES ('t', 'webhook', 'k', '{}', 1)")

  test "NFR-010 an event of the outbox is unique by topic and key: a repeat is an empty write":
    db.exec(sql"INSERT OR IGNORE INTO outbox (tenant_id, topic, key, payload, created_at) VALUES ('t', 'webhook', 'k', '{}', 2)")
    check db.getValue(sql"SELECT count(*) FROM outbox WHERE topic = 'webhook' AND key = 'k'") == "1"
    check db.getValue(sql"SELECT created_at FROM outbox WHERE topic = 'webhook' AND key = 'k'") == "1"

  test "NFR-010 a call of the journal has one record, and calls with no key do not collide":
    db.exec(sql"INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, created_at) VALUES ('r', 0, 't', 'k1', 'x', '{}', '{}', 1)")
    expect DbError: db.exec(sql"INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, created_at) VALUES ('r', 1, 't', 'k1', 'x', '{}', '{}', 1)")
    db.exec(sql"INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, created_at) VALUES ('r', 2, 't', '', 'x', '{}', '{}', 1)")
    db.exec(sql"INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, created_at) VALUES ('r', 3, 't', '', 'x', '{}', '{}', 1)")

  test "NFR-010 one name of a variable in one scope, and the scope is one of the three":
    db.exec(sql"INSERT INTO variables (tenant_id, scope_kind, scope_id, name, value, updated_at) VALUES ('', 'shard', '', 'A', '1', 1)")
    expect DbError: db.exec(sql"INSERT INTO variables (tenant_id, scope_kind, scope_id, name, value, updated_at) VALUES ('', 'shard', '', 'A', '2', 2)")
    expect DbError: db.exec(sql"INSERT INTO variables (tenant_id, scope_kind, scope_id, name, value, updated_at) VALUES ('t', 'team', 'x', 'A', '2', 2)")

  test "NFR-010 a run that was archived does not run again: the database refuses it (docs/database.md, 5.5)":
    db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at, finished_at, version, archived_at) VALUES ('ra', 't', 'FAILED', 1, 1, 5, 2, 0)")
    db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at, finished_at, version, archived_at) VALUES ('rb', 't', 'FAILED', 1, 1, 5, 2, 9)")
    # a run that was not archived may run again, and an archived one may change what does not reopen it
    db.exec(sql"UPDATE runs SET state = 'RUNNING', finished_at = 0 WHERE id = 'ra'")
    db.exec(sql"UPDATE runs SET steps_total = 3 WHERE id = 'rb'")
    expect DbError: db.exec(sql"UPDATE runs SET state = 'RUNNING', finished_at = 0 WHERE id = 'rb'")
    check db.getValue(sql"SELECT state FROM runs WHERE id = 'rb'") == "FAILED"

  test "NFR-010 the tables that section 5.9 deletes are not there":
    for gone in ["leases", "job_controllers", "log_streams", "group_settings", "shard_variables", "org_variables", "group_variables", "step_secrets", "audit_log",
                 "webhook_deliveries", "oidc_pending", "webauthn_challenges", "login_tickets"]:
      check gone notin names
    check db.getValue(sql"SELECT count(*) FROM pragma_table_info('runs') WHERE name = 'bundle_id'") == "0"
    check db.getValue(sql"SELECT count(*) FROM pragma_table_info('organizations') WHERE name IN ('settings', 'plan', 'tenant_id')") == "0"
    for dead in ["cluster_id", "node_selector", "runtime_class", "storage_class", "network_class", "trust_level"]:
      check db.getValue(sql"SELECT count(*) FROM pragma_table_info('execution_profiles') WHERE name = ?", dead) == "0"

  test "NFR-010 the schema that these rules are checked on is every step of `migrations`: a column or a table of a later step is under the rules too":
    let db = fresh()
    var seenSteps = 0
    var missing: seq[string]
    for m in migrations:
      inc seenSteps
      for col in m.addColumns:
        var cols: seq[string]
        for r in db.getAllRows(sql("SELECT name FROM pragma_table_info('" & col.table & "')")): cols.add r[0]
        var dropped = false          # a column that a later step drops (step 5 drops `runs.status_sent`, which step 4 added) is not there at the end
        for later in migrations:
          if later.version > m.version:
            for st in later.statements:
              if st.contains("ALTER TABLE " & col.table & " DROP COLUMN " & col.column): dropped = true
        if col.column notin cols and not dropped: missing.add "step " & $m.version & ": " & col.table & "." & col.column
    check missing == newSeq[string]()
    check seenSteps >= 12
  test "NFR-010 the text of section 5.10 names the file of every step after schema v1 and of what it changes":
    var text = ""
    var inSection = false
    for line in lines(currentSourcePath.parentDir / ".." / ".." / "docs" / "database.md"):
      if line.startsWith("### 5.10"): inSection = true; continue
      if inSection and line.startsWith("| Table"): break
      if inSection: text.add line & "\n"
    var unnamed: seq[string]
    for m in migrations:
      if m.version >= 2 and ("schemav" & $m.version & ".nim") notin text: unnamed.add "src/core/schemav" & $m.version & ".nim"
    check unnamed == newSeq[string]()
  test "NFR-010 every table has a row in section 5.10 of docs/database.md (owner, class, term), and every row is a table":
    let docs = docTables()
    var missing, extra: seq[string]
    for t in names:
      if t notin docs: missing.add t
    for t in docs.keys:
      if t notin names: extra.add t
    check missing == newSeq[string]()
    check extra == newSeq[string]()
    for t, cells in docs:
      for c in cells: check (t, c.len > 0) == (t, true)
