## The organisations, the execution profiles and the identity of the controller of a namespace, on schema v1 (`core/schemav1.nim`; docs/database.md, section 5), and the start of the database:
## `migrate(c)` brings it to the newest step of `migrations`. Identifiers are a shard prefix and the time in microseconds in base32 (`common/ids.nim`, SHD-004, D-66); one shard is hardcoded, no
## directory yet. Times in the database are milliseconds UTC (section 4, principle 10).

import std/[json, times, strutils]
import ../common/[rqlite, ctrlauth, ids, clock]
import ./[migrate, schemav1, schemav2, schemav3, schemav4, schemav5, schemav6, schemav7, schemav8, schemav9, schemav10, schemav11, schemav12]
export ids.shardId, ids.newId, migrate

let migrations*: seq[Migration] = migrationsV1 & @[v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12]
  ## every step of the schema in its order: schema v1 (`core/schemav1.nim`), then the numbered steps that follow it

proc migrate*(c: var RqClient) =
  ## the database to the newest schema this build knows (docs/database.md, section 7)
  migrate(c, migrations)

proc seedDefaultProfile*(c: var RqClient; namespace: string; id = "default"): string =
  ## Idempotent: the one execution profile needed for now (there is no admin UI to create one yet).
  let r = c.query(%*[["SELECT id FROM execution_profiles WHERE tenant_id = 't1' AND name = ?", id]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0: return vals[0][0].getStr
  let pid = newId()
  discard c.execute(%*[["INSERT INTO execution_profiles (id, tenant_id, name, namespace) " &
    "VALUES (?, 't1', ?, ?)", pid, id, namespace]])
  pid

# ------------------------------------------------------------------ the log of an attempt (DAT-001): `step_attempts.log_index` and `line_count`

proc openLogStream*(c: var RqClient; runId: string; ordinal, attempt: int; indexName: string) =
  ## Called by the collector on the first batch it sees for a step attempt. Idempotent (a reconnect of the shim opens it again): the row of the attempt is made if it is not there, and its
  ## `log_index` (the VictoriaLogs `job` label, so that a reader can build the query from the row alone) is set once.
  discard c.execute(%*[
    ["INSERT OR IGNORE INTO step_attempts (run_id, ordinal, attempt, tenant_id) SELECT id, ?, ?, tenant_id FROM runs WHERE id = ?", ordinal, attempt, runId],
    ["UPDATE step_attempts SET log_index = ? WHERE run_id = ? AND ordinal = ? AND attempt = ? AND log_index = ''", indexName, runId, ordinal, attempt]], transaction = true)

proc closeLogStream*(c: var RqClient; runId: string; ordinal, attempt, lineCount: int) =
  ## Called from the StepReport handler once the shim's process ends (logcollector.nim): the number of lines the collector saw
  discard c.execute(%*[["UPDATE step_attempts SET line_count = ? WHERE run_id = ? AND ordinal = ? AND attempt = ?", lineCount, runId, ordinal, attempt]])

proc streamIndexName*(c: var RqClient; runId: string; ordinal: int): string =
  ## The newest attempt's stream. "" if none has been opened yet (core/api.nim's log-window read 404s on that).
  let r = c.query(%*[["SELECT log_index FROM step_attempts WHERE run_id = ? AND ordinal = ? AND log_index <> '' ORDER BY attempt DESC LIMIT 1", runId, ordinal]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0: vals[0][0].getStr else: ""

# ------------------------------------------------------------------ organizations (SHD-001, SHD-007)

proc listOrganizationRows*(c: var RqClient): seq[tuple[id, slug, name, state: string]] =
  let r = c.query(%*[["SELECT id, slug, name, state FROM organizations ORDER BY slug"]])
  let vals = r["results"][0]{"values"}
  if vals != nil:
    for v in vals: result.add (v[0].getStr, v[1].getStr, v[2].getStr, v[3].getStr)

proc addOrganization*(c: var RqClient; slug, name: string; egress = ""; ingress = ""): string =
  ## the record only; raises RqError when the slug exists (the unique index). `egress` and `ingress` are the network mode asked for at
  ## creation ("" = the shard's default), kept so that a later reconciliation (SHD-008) makes the same objects
  let id = newId()
  discard c.execute(%*[["INSERT INTO organizations (id, slug, name, created_at, network_egress, network_ingress) VALUES (?, ?, ?, ?, ?, ?)",
    id, slug, name, nowMs(), egress, ingress]])
  id

proc organizationState*(c: var RqClient; slug: string): string =
  ## "" if the shard has no such organisation
  let r = c.query(%*[["SELECT state FROM organizations WHERE slug = ?", slug]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0: vals[0][0].getStr else: ""

proc setOrganizationState*(c: var RqClient; slug, state: string) =
  ## `disabled_at` starts the retention period of a switched-off organisation and is cleared when it is anything else again
  discard c.execute(%*[["UPDATE organizations SET state = ?, disabled_at = ? WHERE slug = ?", state,
    (if state == "disabled": nowMs() else: 0'i64), slug]])

proc startRetention*(c: var RqClient; slug: string; at: int64) =
  ## `at` in unix seconds, as the callers have it; the database holds milliseconds
  ## an organisation switched off before `disabled_at` existed: the retention runs from now
  discard c.execute(%*[["UPDATE organizations SET disabled_at = ? WHERE slug = ? AND state = 'disabled' AND disabled_at = 0", at * 1000, slug]])

type OrganizationFull* = object
  ## `held`: how many of its runs are under a legal hold (DAT-006); an organisation with any is not deleted for good
  slug*, name*, state*, egress*, ingress*: string   ## egress and ingress: the network mode asked for at creation, "" = the shard's default
  disabledAt*: int64        ## unix seconds (the database holds milliseconds), 0 when the organisation is not disabled
  held*: int

proc listOrganizationsFull*(c: var RqClient): seq[OrganizationFull] =
  ## everything the reconciliation (SHD-008) needs to make an organisation's objects again
  let r = c.query(%*[["SELECT slug, name, state, network_egress, network_ingress, disabled_at, " &
    "(SELECT count(*) FROM run_holds h WHERE h.tenant_id = organizations.id) + (SELECT count(*) FROM scope_holds s WHERE s.tenant_id = organizations.id) FROM organizations ORDER BY slug"]])
  let vals = r["results"][0]{"values"}
  if vals != nil:
    for v in vals:
      result.add OrganizationFull(slug: v[0].getStr, name: v[1].getStr, state: v[2].getStr, egress: v[3].getStr, ingress: v[4].getStr,
                                  disabledAt: v[5].getBiggestInt div 1000, held: v[6].getInt)

proc organizationRow*(c: var RqClient; slug: string): tuple[id, state: string] =
  ## ("", "") if the shard has no such organisation
  let r = c.query(%*[["SELECT id, state FROM organizations WHERE slug = ?", slug]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0: (vals[0][0].getStr, vals[0][1].getStr) else: ("", "")

proc deleteOrganization*(c: var RqClient; slug: string) =
  ## the record and its execution profile; its runs and the rest are the organisation's data and go with the tenant's own
  ## deletion (not built yet)
  let o = c.organizationRow(slug)
  if o.id.len > 0:
    discard c.execute(%*[["DELETE FROM execution_profiles WHERE tenant_id = ?", o.id]])
    discard c.execute(%*[["DELETE FROM secrets WHERE tenant_id = ?", o.id], ["DELETE FROM ldap_servers WHERE tenant_id = ?", o.id], ["DELETE FROM ldap_group_map WHERE tenant_id = ?", o.id],
      ["DELETE FROM role_bindings WHERE user_name IN (SELECT 'team:' || ? || '/' || name FROM teams WHERE tenant_id = ?)", slug, o.id],
      ["DELETE FROM team_members WHERE team_id IN (SELECT id FROM teams WHERE tenant_id = ?)", o.id], ["DELETE FROM teams WHERE tenant_id = ?", o.id]])
    discard c.execute(%*[["DELETE FROM triggers WHERE tenant_id = ?", o.id]])
    discard c.execute(%*[["DELETE FROM org_storage WHERE tenant_id = ?", o.id]])
    discard c.execute(%*[["DELETE FROM artifacts WHERE tenant_id = ?", o.id]])      # the objects stay in the store until a sweeper removes them (not built)
    discard c.execute(%*[["DELETE FROM org_keys WHERE tenant_id = ?", o.id]])
    # the access of the organisation (docs/database.md 12.4 M6): bindings and tokens at its scope, and the identity of its controller; the rows of the shard have no tenant and stay
    discard c.execute(%*[["DELETE FROM role_bindings WHERE tenant_id = ?", o.id], ["DELETE FROM api_tokens WHERE tenant_id = ?", o.id], ["DELETE FROM controller_credentials WHERE tenant_id = ?", o.id]])
  discard c.execute(%*[["DELETE FROM organizations WHERE slug = ?", slug]])

# ------------------------------------------------------------------ execution profile of an organisation (SHD-007)

proc ensureOrganizationProfile*(c: var RqClient; orgId, namespace: string; name = "default"): string =
  ## Every organisation has a profile of its own (default settings) that places its steps in its namespace; made on the first run.
  let r = c.query(%*[["SELECT id FROM execution_profiles WHERE tenant_id = ? AND name = ?", orgId, name]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0: return vals[0][0].getStr
  let pid = newId()
  discard c.execute(%*[["INSERT INTO execution_profiles (id, tenant_id, name, namespace) VALUES (?, ?, ?, ?)",
    pid, orgId, name, namespace]])
  pid

proc profileOfNamespace*(c: var RqClient; namespace: string): string =
  ## the profile whose steps run in that namespace; "" if there is none
  let r = c.query(%*[["SELECT id FROM execution_profiles WHERE namespace = ? ORDER BY tenant_id LIMIT 1", namespace]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0: vals[0][0].getStr else: ""

proc profileOfRun*(c: var RqClient; runId, fallback: string): string =
  ## the profile of the run's organisation; `fallback` (the shard's default profile) for a run made without one
  let r = c.query(%*[["SELECT profile_id FROM runs WHERE id = ?", runId]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0 and vals[0][0].getStr.len > 0: vals[0][0].getStr else: fallback

# ------------------------------------------------------------------ identity of the controller of a namespace (IAM-003, T-46)

proc credentialRow*(c: var RqClient; namespace: string): CredentialRow =
  let r = c.query(%*[["SELECT generation, confirmed, bootstrap_expires_at FROM controller_credentials WHERE namespace = ?", namespace]])
  let vals = r["results"][0]{"values"}
  if vals != nil and vals.len > 0:
    CredentialRow(found: true, generation: vals[0][0].getInt, confirmed: vals[0][1].getInt != 0, bootstrapExpiresAt: vals[0][2].getBiggestInt div 1000)
  else: CredentialRow()

proc ensureCredentialRow*(c: var RqClient; namespace: string; expiresAt: int64) =
  ## made with the namespace; asking again (a retried provisioning) leaves the generation and the expiry as they are
  discard c.execute(%*[["INSERT OR IGNORE INTO controller_credentials (namespace, generation, confirmed, bootstrap_expires_at) VALUES (?, 1, 0, ?)",
    namespace, expiresAt * 1000]])

proc confirmCredential*(c: var RqClient; namespace: string) =
  discard c.execute(%*[["UPDATE controller_credentials SET confirmed = 1 WHERE namespace = ?", namespace]])

proc rotateCredential*(c: var RqClient; namespace: string; expiresAt: int64) =
  ## a new generation: the old credential and the old bootstrap token stop working, a new bootstrap token is due
  discard c.execute(%*[["UPDATE controller_credentials SET generation = generation + 1, confirmed = 0, bootstrap_expires_at = ? WHERE namespace = ?",
    expiresAt * 1000, namespace]])

proc deleteCredentialRow*(c: var RqClient; namespace: string) =
  discard c.execute(%*[["DELETE FROM controller_credentials WHERE namespace = ?", namespace]])
