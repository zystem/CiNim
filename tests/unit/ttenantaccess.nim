## docs/database.md, principle 7 and 12.4 (step M6), NFR-010: the tenant of the access tables. Migration 7 (`core/schemav7.nim`) makes triggers that fill `tenant_id` of `role_bindings`, `api_tokens` and
## `controller_credentials` from what the row names, and brings the rows that exist to the same form. Here the triggers and the move on SQLite in memory; the purge of an organisation through the core's own
## code against a real rqlite is tests/integration/ttenantaccess.nim.
import std/[unittest, strutils]
import db_connector/db_sqlite
import core/[schema, schemav1, schemav2, schemav3, schemav4, schemav5, schemav6, schemav7]

proc apply(db: DbConn; m: Migration) =
  for col in m.addColumns: db.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
  for st in m.statements: db.exec(sql(st))

proc upTo(n: int): DbConn =
  result = open(":memory:", "", "", "")
  for m in migrations:
    if m.version <= n: result.apply(m)

proc org(db: DbConn; id, slug: string) = db.exec(sql"INSERT INTO organizations (id, slug, name, created_at) VALUES (?, ?, ?, 1)", id, slug, slug)
proc binding(db: DbConn; user, scope: string; verb = "INSERT") = db.exec(sql("" & verb & " INTO role_bindings (user_name, role, scope) VALUES (?, 'dev', ?)"), user, scope)
proc tenantOfBinding(db: DbConn; user, scope: string): string = db.getValue(sql"SELECT tenant_id FROM role_bindings WHERE user_name = ? AND scope = ?", user, scope)
proc token(db: DbConn; id, scope: string) = db.exec(sql"INSERT INTO api_tokens (id, secret_hash, scope, created_at) VALUES (?, 'h', ?, 1)", id, scope)
proc tenantOfToken(db: DbConn; id: string): string = db.getValue(sql"SELECT tenant_id FROM api_tokens WHERE id = ?", id)
proc profile(db: DbConn; id, tenant, ns: string) = db.exec(sql"INSERT INTO execution_profiles (id, tenant_id, name, namespace) VALUES (?, ?, 'default', ?)", id, tenant, ns)
proc credential(db: DbConn; ns: string) = db.exec(sql"INSERT INTO controller_credentials (namespace, bootstrap_expires_at) VALUES (?, 1)", ns)
proc tenantOfCredential(db: DbConn; ns: string): string = db.getValue(sql"SELECT tenant_id FROM controller_credentials WHERE namespace = ?", ns)

suite "NFR-010 the tenant of the access tables: migration 7 (docs/database.md, principle 7)":
  test "NFR-001 the step is number 7, it follows migration 6, and the core runs all seven":
    check v7.version == 7 and migrations.len >= 7 and migrations[6].version == 7

  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v7.checksum == "3ad68e633659f0211e6712ac38c145f422cccfb13f4e696e6a25d636aa497e53"

  test "NFR-010 a binding at an organisation, or at a group or project in it, has the tenant of that organisation; one at the shard has none":
    let db = upTo(7)
    db.org("t-acme", "acme")
    db.org("t-beta", "beta")
    db.binding("ann", "org:acme")
    db.binding("ann", "org:acme/ci/app")
    db.binding("bob", "org:beta")
    db.binding("root", "shard")
    check db.tenantOfBinding("ann", "org:acme") == "t-acme" and db.tenantOfBinding("ann", "org:acme/ci/app") == "t-acme"
    check db.tenantOfBinding("bob", "org:beta") == "t-beta"
    check db.tenantOfBinding("root", "shard") == ""
  test "NFR-010 the same through INSERT OR IGNORE (the form the directory sync and OIDC use), and a binding that names no organisation gets '' and is no error":
    let db = upTo(7)
    db.org("t-acme", "acme")
    db.binding("ann", "org:acme", "INSERT OR IGNORE")
    db.binding("ann", "org:acme", "INSERT OR IGNORE")                      # a second time: nothing new, nothing changed
    db.binding("zed", "org:nowhere")
    check db.tenantOfBinding("ann", "org:acme") == "t-acme" and db.tenantOfBinding("zed", "org:nowhere") == ""
    check db.getValue(sql"SELECT count(*) FROM role_bindings") == "2"
  test "NFR-010 a slug that is the start of another is not taken for it":
    let db = upTo(7)
    db.org("t-ab", "ab")
    db.org("t-abc", "abc")
    db.binding("u", "org:abc/x")
    db.binding("v", "org:ab")
    check db.tenantOfBinding("u", "org:abc/x") == "t-abc" and db.tenantOfBinding("v", "org:ab") == "t-ab"
  test "NFR-010 a token of an organisation and a token of a run have its tenant; a token of the shard or of a person has none":
    let db = upTo(7)
    db.org("t-acme", "acme")
    db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES ('run1', 't-acme', 'QUEUED', 1, 1)")
    db.token("a", "org:acme")
    db.token("b", "run:run1")
    db.token("c", "admin")
    db.token("d", "user:ann")
    db.token("e", "run:no-such-run")
    check db.tenantOfToken("a") == "t-acme" and db.tenantOfToken("b") == "t-acme"
    check db.tenantOfToken("c") == "" and db.tenantOfToken("d") == "" and db.tenantOfToken("e") == ""
  test "NFR-010 the credential of a controller has the tenant of the profile of its namespace, whichever row is made first":
    let db = upTo(7)
    db.profile("p1", "t-acme", "cinim-acme")
    db.credential("cinim-acme")                                           # the profile first
    db.credential("cinim-late")                                           # the credential first, the profile after
    check db.tenantOfCredential("cinim-acme") == "t-acme" and db.tenantOfCredential("cinim-late") == ""
    db.profile("p2", "t-late", "cinim-late")
    check db.tenantOfCredential("cinim-late") == "t-late"
    db.credential("cinim-none")
    check db.tenantOfCredential("cinim-none") == ""
  test "NFR-010 a profile that is made later does not take the tenant of a credential that has one":
    let db = upTo(7)
    db.profile("p1", "t-acme", "ns")
    db.credential("ns")
    db.profile("p2", "t-other", "ns")
    check db.tenantOfCredential("ns") == "t-acme"
  test "NFR-010 the rows that exist before the step get their tenants when it runs: bindings, tokens, credentials; the rows of the shard stay ''":
    let db = upTo(6)
    db.org("t-acme", "acme")
    db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES ('run1', 't-acme', 'QUEUED', 1, 1)")
    db.binding("ann", "org:acme")
    db.binding("ann", "org:acme/ci")
    db.binding("old", "org:gone")
    db.binding("root", "shard")
    db.token("a", "org:acme")
    db.token("b", "run:run1")
    db.token("c", "admin")
    db.profile("p1", "t-acme", "cinim-acme")
    db.credential("cinim-acme")
    db.credential("cinim-orphan")
    db.apply(v7)
    check db.tenantOfBinding("ann", "org:acme") == "t-acme" and db.tenantOfBinding("ann", "org:acme/ci") == "t-acme"
    check db.tenantOfBinding("old", "org:gone") == "" and db.tenantOfBinding("root", "shard") == ""
    check db.tenantOfToken("a") == "t-acme" and db.tenantOfToken("b") == "t-acme" and db.tenantOfToken("c") == ""
    check db.tenantOfCredential("cinim-acme") == "t-acme" and db.tenantOfCredential("cinim-orphan") == ""
  test "NFR-010 a row that is given a tenant by the caller keeps it":
    let db = upTo(7)
    db.org("t-acme", "acme")
    db.exec(sql"INSERT INTO role_bindings (user_name, role, scope, tenant_id) VALUES ('x', 'dev', 'org:acme', 't-explicit')")
    check db.tenantOfBinding("x", "org:acme") == "t-explicit"
