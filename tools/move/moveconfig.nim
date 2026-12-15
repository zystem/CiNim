## The move of the configuration of a shard from the old schema to schema v1 (docs/database.md, section 12.1, stage 9; reference: docs/move.md).
##
## The new shard gets a rqlite cluster of its own with an empty schema v1, and the old database stays as it is. `exportConfig` reads the old database (the schema of `oldschema.nim`) and gives one
## JSON document: for each table of schema v1 that is carried over, its columns and its rows, made by a `SELECT` over the old tables (the renames, the split of `groups` into `groups` and
## `group_policy`, the three tables of variables into one, seconds into milliseconds are all in the SELECT, which is why the import is dull). `importConfig` writes the document into an empty database of
## schema v1, table by table, checks the rows it wrote against the document and writes one record into the audit. Secrets stay sealed with the keys of their organisations and the master secret of the
## vault stays sealed with the master key: nothing here opens them, and the file is as secret as the database is (it holds the hashes of passwords and tokens).
##
## What is carried over is the list `moves` below; what is not (runs, journals, steps, logs, artifacts, deliveries, the audit chain, a login under way) is in docs/database.md, section 12.1.
import std/[json, strutils, tables]
import crunchy
import ../../src/common/rqlite
import ../../src/core/[schema, schemav1, audit]
import oldschema

type
  MoveError* = object of CatchableError
    ## the move was refused or failed; what the message says is for the person who runs it

  Col* = tuple[name, expr: string]     ## the column of the new table, and the expression of the old tables that gives it
  TableMove* = object
    table*: string                     ## the table of schema v1
    oldTable*: string                  ## the old table whose rows are counted, to see what a join left out
    source*: string                    ## what follows FROM in the query of the old database
    cols*: seq[Col]

  Querier* = proc (sql: string): JsonNode      ## the answer of rqlite to one SELECT: `{"columns": [...], "values": [[...]]}` (`values` is absent for no rows)

const
  formatName* = "cinim-config-move/1"
  chunkRows = 100                                ## rows of a table in one request to the new database

func c(n: string): Col = (n, n)
func t(n: string): Col = (n, n & " * 1000")      ## a time: seconds in the old schema, milliseconds in v1 (a value of 0 stays 0: never, or not yet)
func e(n, expr: string): Col = (n, expr)

func mv(table, source, oldTable: string; cols: varargs[Col]): TableMove =
  TableMove(table: table, source: source, oldTable: oldTable, cols: @cols)

let moves* = @[
  mv("organizations", "organizations", "organizations", c("id"), c("slug"), c("name"), c("state"), c("network_egress"), c("network_ingress"), t("disabled_at"),
     e("created_at", "CAST(created_at AS INTEGER) * 1000")),                    # the old column held the seconds as text
  mv("groups", "groups", "groups", c("id"), c("tenant_id"), c("parent_id"), c("slug"), c("path"), c("depth"), c("repository"), t("created_at")),
  mv("group_policy", "groups g LEFT JOIN group_settings s ON s.group_id = g.id", "groups",
     e("group_id", "g.id"), e("tenant_id", "g.tenant_id"), e("protected_refs", "g.protected_refs"), e("allowed_profiles", "g.allowed_profiles"),
     e("required_approvals", "g.required_approvals"), e("allowed_callers", "g.allowed_callers"), e("status_target", "g.status_target"), e("default_ref", "g.default_ref"),
     e("allowed_registries", "g.allowed_registries"), e("max_step_timeout", "g.max_step_timeout"),
     e("cache_quota_bytes", "COALESCE(s.cache_quota_bytes, 0)"), e("cache_retention_days", "COALESCE(s.cache_retention_days, 0)")),
  # the variables of the three levels in one table; a variable of a group that is gone is not carried
  mv("variables", "shard_variables", "shard_variables", e("tenant_id", "''"), e("scope_kind", "'shard'"), e("scope_id", "''"), c("name"), c("value"), t("updated_at")),
  mv("variables", "org_variables", "org_variables", c("tenant_id"), e("scope_kind", "'org'"), e("scope_id", "''"), c("name"), c("value"), t("updated_at")),
  mv("variables", "group_variables v JOIN groups g ON g.id = v.group_id", "group_variables", e("tenant_id", "g.tenant_id"), e("scope_kind", "'group'"), e("scope_id", "v.group_id"),
     e("name", "v.name"), e("value", "v.value"), e("updated_at", "v.updated_at * 1000")),
  mv("secrets", "step_secrets", "step_secrets", c("tenant_id"), c("group_id"), c("name"), c("version"), c("value_enc"), c("protected"), t("updated_at")),
  mv("org_keys", "org_keys", "org_keys", c("tenant_id"), c("wrapped"), t("created_at")),
  mv("vault_meta", "vault_meta", "vault_meta", c("key"), c("value")),
  mv("users", "users", "users", c("name"), c("password_hash"), t("created_at"), c("disabled"), c("must_change"), c("source"), c("dn")),
  mv("roles", "roles", "roles", c("name"), c("description")),
  mv("role_permissions", "role_permissions", "role_permissions", c("role"), c("permission")),
  mv("role_bindings", "role_bindings", "role_bindings", c("user_name"), c("role"), c("scope"), e("tenant_id", "''"), c("source"), t("expires_at"), c("only_own"), c("refs")),
  mv("api_tokens", "api_tokens", "api_tokens", c("id"), e("tenant_id", "''"), c("name"), c("secret_hash"), c("scope"), t("created_at"), t("expires_at"), t("last_used_at"), t("revoked_at"),
     c("restrict")),
  mv("teams", "teams", "teams", c("id"), c("tenant_id"), c("name"), c("description"), c("group_dn"), c("server_id"), t("created_at")),
  mv("team_members", "team_members m JOIN teams t ON t.id = m.team_id", "team_members", e("team_id", "m.team_id"), e("tenant_id", "t.tenant_id"), e("user_name", "m.user_name"),
     e("source", "m.source")),
  mv("ldap_servers", "ldap_servers", "ldap_servers", c("id"), c("tenant_id"), c("name"), c("priority"), c("url"), c("start_tls"), c("ca_pem"), c("bind_dn"), c("bind_secret_enc"), c("user_base"),
     c("user_filter"), c("uid_attr"), c("group_base"), c("group_filter"), c("group_attr"), c("enabled"), c("auto_create"), c("tls_insecure"), t("created_at"), t("last_sync_at"),
     c("last_sync_result")),
  mv("ldap_group_map", "ldap_group_map", "ldap_group_map", c("id"), c("tenant_id"), c("server_id"), c("group_dn"), c("role"), t("created_at")),
  mv("oidc_providers", "oidc_providers", "oidc_providers", c("id"), c("tenant_id"), c("name"), c("issuer"), c("client_id"), c("redirect_uri"), c("scopes"), c("user_claim"),
     c("groups_claim"), c("auto_create"), c("enabled"), t("created_at")),
  mv("oidc_group_map", "oidc_group_map", "oidc_group_map", c("id"), c("tenant_id"), c("provider_id"), c("claim_value"), c("role"), t("created_at")),
  mv("user_mfa", "user_mfa", "user_mfa", c("user_name"), c("enabled"), c("last_counter"), c("recovery"), t("created_at")),
  mv("webauthn_credentials", "webauthn_credentials", "webauthn_credentials", c("id"), c("user_name"), c("public_key"), c("sign_count"), c("name"), t("created_at"), t("last_used_at")),
  mv("vcs_identities", "vcs_identities", "vcs_identities", c("tenant_id"), c("provider"), c("login"), c("user_name")),
  mv("registries", "registries", "registries", c("id"), c("tenant_id"), c("name"), c("address"), c("insecure"), c("username"), c("secret_enc"), c("description"), t("created_at"), t("updated_at")),
  mv("deploy_profiles", "deploy_profiles", "deploy_profiles", c("id"), c("tenant_id"), c("name"), c("service_account"), c("target_namespace"), c("description"), t("created_at"), t("updated_at")),
  mv("execution_profiles", "execution_profiles", "execution_profiles", c("id"), c("tenant_id"), c("name"), c("namespace"), c("resources"), c("max_parallel"), c("infra_retries"), c("log_max_bytes"),
     c("liveness_timeout"), c("log_spool_bytes"), c("log_hold_timeout"), c("pod_limit"), c("job_pod_limit_percent"), c("runs_per_conductor"), c("artifact_quota_bytes"),
     c("cache_quota_bytes"), c("cache_retention_days"), c("artifact_retention_days"), c("conductor_min"), c("audit_variables")),
  mv("triggers", "triggers", "triggers", c("id"), c("tenant_id"), c("name"), c("kind"), c("schedule"), c("secret_hash"), c("group_id"), c("script"), c("params"), c("repository"), c("ref"),
     c("script_path"), c("concurrency"), c("enabled"), t("created_at"), t("last_fired_at"), c("last_run_id"), c("last_result"), c("seen_commit"), t("last_checked_at")),
  mv("webhooks", "webhooks", "webhooks", c("id"), c("tenant_id"), c("group_id"), c("name"), c("url"), c("secret"), c("events"), c("enabled"), t("created_at")),
  # the cursor is the number of an event of the old audit log; the new chain starts again, so the sink asks for everything from the first record
  mv("audit_sinks", "audit_sinks", "audit_sinks", c("name"), c("url"), c("token_env"), c("enabled"), e("cursor", "0"), t("last_ok_at"), c("last_error")),
  mv("org_storage", "org_storage", "org_storage", c("tenant_id"), c("purpose"), c("store_name"), c("updated_by"), t("updated_at")),
  mv("scope_holds", "scope_holds", "scope_holds", c("tenant_id"), c("group_id"), c("reason"), c("placed_by"), t("placed_at")),
  mv("controller_credentials", "controller_credentials", "controller_credentials", c("namespace"), e("tenant_id", "''"), c("generation"), c("confirmed"), t("bootstrap_expires_at")),
]

func selectOf*(m: TableMove): string =
  var parts: seq[string]
  for col in m.cols: parts.add col.expr & " AS " & col.name
  "SELECT " & parts.join(", ") & " FROM " & m.source

func valuesOf(a: JsonNode): JsonNode =
  if a.hasKey("values"): a["values"] else: newJArray()

proc scalar(q: Querier; sql: string): BiggestInt =
  let v = q(sql).valuesOf
  if v.len == 0 or v[0].len == 0: 0 else: v[0][0].getBiggestInt

# ------------------------------------------------------------------ export

func splitTop(body: string): seq[string] =
  ## the parts of a column list that are separated by commas outside brackets
  var depth = 0
  var cur = ""
  for ch in body:
    case ch
    of '(': (inc depth; cur.add ch)
    of ')': (dec depth; cur.add ch)
    of ',':
      if depth == 0: (result.add cur; cur = "") else: cur.add ch
    else: cur.add ch
  if cur.strip.len > 0: result.add cur

proc oldColumns*(): OrderedTable[string, seq[string]] =
  ## the columns of every table of the old schema, read from its definitions (`oldschema.nim`), in the order they were written
  const head = "CREATE TABLE IF NOT EXISTS "
  for st in oldDdl:
    if not st.startsWith(head): continue
    let open = st.find('(')
    let name = st[head.len ..< open].strip
    let body = st[open + 1 ..< st.rfind(')')]
    var cols: seq[string]
    for part in body.splitTop:
      let word = part.strip.splitWhitespace[0]
      if word.toUpperAscii notin ["PRIMARY", "UNIQUE", "FOREIGN", "CHECK", "CONSTRAINT"]: cols.add word
    result[name] = cols

proc tablesRead(): seq[string] =
  ## the old tables that a query of `moves` or the audit look at
  for m in moves:
    if m.oldTable notin result: result.add m.oldTable
  for t in ["groups", "group_settings", "teams", "audit_log"]:
    if t notin result: result.add t

proc oldShapeProblems*(q: Querier): seq[string] =
  ## what a database lacks of the old schema's tables and columns that the export reads (a column it has beyond them does no harm)
  let want = oldColumns()
  for t in tablesRead():
    var have: seq[string]
    try:
      for r in q("SELECT name FROM pragma_table_info('" & t & "')").valuesOf: have.add r[0].getStr
    except CatchableError: discard
    if have.len == 0:
      result.add "the table " & t & " is missing"
      continue
    var missing: seq[string]
    for col in want[t]:
      if col notin have: missing.add col
    if missing.len > 0: result.add "the table " & t & " has no column " & missing.join(", ")

proc exportConfig*(q: Querier; now: int64): JsonNode =
  ## The document of the old database. The queries below are written for the old schema as `oldschema.nim` keeps it, so the database is looked at first: the tables and columns it must have, and
  ## the record of its steps: none (the core before the numbered steps of 2026-12-12 wrote none, and the schema was the same), or step 1 with the checksum the old release wrote.
  let problems = oldShapeProblems(q)
  if problems.len > 0:
    raise newException(MoveError, "this database is not of the old schema (" & problems[0 ..< min(3, problems.len)].join("; ") & (if problems.len > 3: "; and " & $(problems.len - 3) & " more" else: "") &
      "): the URL may be another database, or the core that wrote it is older than the schema of 2026-11-29: run the last release of the old core on it first")
  var steps = newJArray()
  try: steps = q("SELECT version, checksum FROM schema_migrations ORDER BY version").valuesOf
  except CatchableError: discard                              # no such table: the core that wrote this database had no numbered steps
  if steps.len > 0 and (steps.len != 1 or steps[0][0].getInt != 1 or steps[0][1].getStr != oldStep.checksum):
    var seen: seq[string]
    for st in steps: seen.add "step " & $st[0].getInt & " " & st[1].getStr[0 ..< min(12, st[1].getStr.len)]
    raise newException(MoveError, "this database has a record of schema steps that is not the old release's (step 1 with checksum " & oldStep.checksum[0 ..< 12] & "): it holds " & seen.join(", ") &
      ". Run the last release of the old core, so that it brings the schema there, and try again; or this database is on schema v1 already")
  var tables = newJArray()
  for m in moves:
    let r = q(selectOf(m))
    let rows = r.valuesOf
    var columns = newJArray()
    for col in m.cols: columns.add %col.name
    tables.add %*{"table": m.table, "old_table": m.oldTable, "old_rows": scalar(q, "SELECT count(*) FROM " & m.oldTable), "columns": columns, "rows": rows}
  # the old audit log has no chain: its last record is named so that the first record of the new one can say what it follows
  let last = q("SELECT id, at, actor, action, target, outcome FROM audit_log ORDER BY id DESC LIMIT 1").valuesOf
  let auditLast = if last.len > 0: %*{"id": last[0][0], "digest": toHex(sha256($last[0])).toLowerAscii, "records": scalar(q, "SELECT count(*) FROM audit_log")} else: %*{"id": 0, "digest": "", "records": 0}
  %*{"format": formatName, "exported_at": now, "source_step": {"version": (if steps.len > 0: 1 else: 0), "checksum": (if steps.len > 0: oldStep.checksum else: "")}, "target_step": {"version": v1.version, "checksum": v1.checksum},
     "old_audit": auditLast, "tables": tables}

# ------------------------------------------------------------------ import

type ImportReport* = object
  lines*: seq[string]               ## what was written for each table, and what was left out of it
  written*: int

proc checkDocument(doc: JsonNode) =
  if doc.kind != JObject or doc{"format"}.getStr != formatName:
    raise newException(MoveError, "this is not a file of the move of a configuration (format " & formatName & ")")
  if doc{"target_step"}{"checksum"}.getStr != v1.checksum:
    raise newException(MoveError, "the file was made for another schema v1 (its checksum " & doc{"target_step"}{"checksum"}.getStr & ", this build's " & v1.checksum & "): export it again with this build")
  for tb in doc["tables"]:
    for row in tb["rows"]:
      if row.len != tb["columns"].len:
        raise newException(MoveError, "a row of " & tb["table"].getStr & " has " & $row.len & " values for " & $tb["columns"].len & " columns")

func reversed(s: seq[string]): seq[string] =
  for i in countdown(s.high, 0): result.add s[i]

proc countOf(c: var RqClient; table: string): BiggestInt =
  let v = c.query(%*[["SELECT count(*) FROM " & table]])["results"][0]{"values"}
  if v == nil or v.len == 0: 0 else: v[0][0].getBiggestInt

proc importConfig*(c: var RqClient; doc: JsonNode; now: int64; actor = "cfgmove"): ImportReport =
  ## Into a database that holds schema v1 and no configuration: the steps of schema v1 are run first (as the core does at its start), a table that already has a row stops the move before it writes
  ## anything. A failure in the middle takes back what was written (the target was empty), so that the move can be run again.
  checkDocument(doc)
  migrate(c)
  var want = initOrderedTable[string, BiggestInt]()
  for tb in doc["tables"]:
    let name = tb["table"].getStr
    want[name] = want.getOrDefault(name) + tb["rows"].len
  for name in want.keys:
    let have = c.countOf(name)
    if have != 0:
      raise newException(MoveError, "the table " & name & " of the new database already has " & $have & " rows: the move goes into an empty database (delete the volume of the new rqlite and start it again)")
  var done: seq[string]
  try:
    for tb in doc["tables"]:
      let name = tb["table"].getStr
      var cols: seq[string]
      for col in tb["columns"]: cols.add col.getStr
      let insert = "INSERT INTO " & name & " (" & cols.join(", ") & ") VALUES (" & repeat("?", cols.len).join(", ") & ")"
      # the one name of a table is in `done` once, however many entries it has: a delete at the end of a failure is for the whole table
      if name notin done: done.add name
      let rows = tb["rows"]
      var i = 0
      while i < rows.len:
        var batch = newJArray()
        for row in rows.elems[i ..< min(i + chunkRows, rows.len)]:
          var st = newJArray()
          st.add %insert
          for v in row: st.add v
          batch.add st
        discard c.execute(batch, transaction = true)
        i += chunkRows
      let left = tb["old_rows"].getBiggestInt - rows.len
      result.lines.add name & ": " & $rows.len & " rows from " & tb["old_table"].getStr & (if left > 0: ", " & $left & " of its rows left out (they belong to nothing that is carried: a group that is gone)" else: "")
      result.written += rows.len
    for name, n in want:
      let have = c.countOf(name)
      if have != n:
        raise newException(MoveError, "the table " & name & " has " & $have & " rows after the move, the file has " & $n)
  except CatchableError as ex:
    for name in done.reversed:
      try: discard c.execute(%*[["DELETE FROM " & name]])
      except CatchableError: discard
    raise newException(MoveError, "the move failed and what it had written was deleted: " & ex.msg)
  let old = doc{"old_audit"}
  c.record(now, actor, "config.import", "", "ok", "tables " & $want.len & ", rows " & $result.written & ", from the old audit log: " & $old{"records"}.getInt & " records, the last " & $old{"id"}.getInt &
    " sha256 " & old{"digest"}.getStr & " (the chain of the new log starts here)")

# ------------------------------------------------------------------ the tables of the storage service

type StorageReport* = object
  lines*: seq[string]
  rows*: int

const storageLike = "name LIKE 'storage\\_%' ESCAPE '\\'"

proc valuesAt(c: var RqClient; sql: string; args: varargs[JsonNode, `%`]): JsonNode =
  var st = newJArray()
  st.add %sql
  for a in args: st.add a
  let v = c.query(%*[st])["results"][0]{"values"}
  if v == nil: newJArray() else: v

proc copyStorage*(source, target: var RqClient): StorageReport =
  ## The tables `storage_*` that blobgate made in the database of the shard (docs/database.md, section 10, "What is needed for the move of the TESTING cluster") into the database of its own
  ## cluster: the definition of each table as the old database holds it, then the rows, then the indexes, then the counts compared. blobgate is stopped for the time (its uploads wait and repeat), the
  ## source is only read and the tables stay in it until the owner says to delete them. A table of the target that has rows stops the copy before it writes anything. The version of blobgate is the same
  ## on both sides (the definitions are copied, not made). What was made in the target is taken back when the copy fails.
  let tables = source.valuesAt("SELECT name, sql FROM sqlite_schema WHERE type = 'table' AND " & storageLike & " ORDER BY name")
  if tables.len == 0:
    raise newException(MoveError, "the database has no storage_ tables: this is not the database blobgate wrote into (or the move was done already)")
  for t in tables:
    let blobs = source.valuesAt("SELECT count(*) FROM pragma_table_info(?) WHERE upper(type) LIKE '%BLOB%'", t[0])
    if blobs[0][0].getInt > 0:
      raise newException(MoveError, "the table " & t[0].getStr & " has a BLOB column, which this copy does not carry (the rows go through JSON)")
  var made: seq[string]                  # tables that the target did not have
  var filled: seq[string]
  try:
    for t in tables:
      let name = t[0].getStr
      if target.valuesAt("SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = ?", name)[0][0].getInt == 0:
        discard target.execute(%*[[t[1].getStr]])
        made.add name
      elif target.countOf(name) != 0:
        raise newException(MoveError, "the table " & name & " of the target already has " & $target.countOf(name) & " rows: the copy goes into tables that are empty")
    for t in tables:
      let name = t[0].getStr
      var offset = 0
      var cols: seq[string]
      while true:
        let r = source.query(%*[["SELECT * FROM " & name & " LIMIT ? OFFSET ?", 500, offset]])["results"][0]
        let rows = r{"values"}
        if cols.len == 0:
          for col in r["columns"]: cols.add col.getStr
        if rows == nil or rows.len == 0: break
        let insert = "INSERT INTO " & name & " (" & cols.join(", ") & ") VALUES (" & repeat("?", cols.len).join(", ") & ")"
        var batch = newJArray()
        for row in rows:
          var st = newJArray()
          st.add %insert
          for v in row: st.add v
          batch.add st
        if name notin filled: filled.add name
        discard target.execute(batch, transaction = true)
        offset += rows.len
        if rows.len < 500: break
      let have = target.countOf(name)
      let want = source.countOf(name)
      if have != want:
        raise newException(MoveError, "the table " & name & " has " & $have & " rows in the target and " & $want & " in the source")
      result.lines.add name & ": " & $have & " rows"
      result.rows += int(have)
    # the indexes and the triggers, after the rows: written once, and a name that the target has is left as it is
    for ix in source.valuesAt("SELECT name, sql FROM sqlite_schema WHERE type IN ('index', 'trigger') AND tbl_name LIKE 'storage\\_%' ESCAPE '\\' AND sql IS NOT NULL ORDER BY name"):
      if target.valuesAt("SELECT count(*) FROM sqlite_schema WHERE name = ?", ix[0])[0][0].getInt == 0:
        discard target.execute(%*[[ix[1].getStr]])
        result.lines.add "index " & ix[0].getStr
  except CatchableError as ex:
    for name in filled.reversed:
      try: discard target.execute(%*[["DELETE FROM " & name]])
      except CatchableError: discard
    for name in made.reversed:
      try: discard target.execute(%*[["DROP TABLE IF EXISTS " & name]])
      except CatchableError: discard
    raise newException(MoveError, "the copy failed and what it had written was taken back: " & ex.msg)
