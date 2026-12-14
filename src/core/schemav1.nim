## Schema v1 of the database of the core (docs/database.md, section 5 and the table of 5.10): the DDL as a migration of its own, `migrationsV1`.
##
## The core runs it since the cutover of stage 3 (docs/database.md, 12.3): `core/schema.nim` gives `migrationsV1` to `migrate(c)`, and the code of `src/core` reads and writes these tables. The old
## database is not migrated (a database of the old schema is refused at the start); the TESTING cluster moves as section 12.1 says. Its tests: `tests/unit/tschemav1.nim` (SQLite in memory) and
## `tests/integration/tschemav1.nim` (a cluster of rqlite, twice, and with the relay).
##
## The rules every table follows (section 4, principles 7 to 10), checked by `tests/unit/tschemav1.nim`:
##   * `STRICT`; time is an `INTEGER` of milliseconds UTC (a column that ends in `_at` or `_until`, or is named `at`, `since`, `not_before`, `deadline`); a flag is an `INTEGER` 0 or 1;
##   * a row of an organisation has a `tenant_id` (the tables that do not are named in the test: the shard's own ones);
##   * every table has a row in the table of section 5.10 of the document, with its owner, class and term;
##   * the SQL that the core runs on these tables never calls the time or a random value (`trepository`).
## A step of a migration is never changed after it was released: `tests/unit/tmigrations.nim` pins the checksum, and a change is a new step.

import ./migrate

const v1ddl = [
  # ---- the shard and the organisations (5.1)
  """CREATE TABLE IF NOT EXISTS organizations (
       id TEXT PRIMARY KEY, slug TEXT NOT NULL, name TEXT NOT NULL DEFAULT '', state TEXT NOT NULL DEFAULT 'active',
       network_egress TEXT NOT NULL DEFAULT '', network_ingress TEXT NOT NULL DEFAULT '',
       disabled_at INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS organizations_slug ON organizations (slug)",
  """CREATE TABLE IF NOT EXISTS org_retention (
       tenant_id TEXT PRIMARY KEY, archive_after_days INTEGER NOT NULL DEFAULT 0, run_retention_days INTEGER NOT NULL DEFAULT 0,
       updated_by TEXT NOT NULL DEFAULT '', updated_at INTEGER NOT NULL DEFAULT 0) STRICT""",
  """CREATE TABLE IF NOT EXISTS groups (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, parent_id TEXT NOT NULL DEFAULT '', slug TEXT NOT NULL, path TEXT NOT NULL, depth INTEGER NOT NULL,
       repository TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS groups_tenant_path ON groups (tenant_id, path)",
  "CREATE INDEX IF NOT EXISTS groups_parent ON groups (parent_id)",
  """CREATE TABLE IF NOT EXISTS group_policy (
       group_id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, protected_refs TEXT NOT NULL DEFAULT '', allowed_profiles TEXT NOT NULL DEFAULT '',
       required_approvals INTEGER NOT NULL DEFAULT 1, allowed_callers TEXT NOT NULL DEFAULT '', status_target TEXT NOT NULL DEFAULT '', default_ref TEXT NOT NULL DEFAULT '',
       allowed_registries TEXT NOT NULL DEFAULT '', max_step_timeout INTEGER NOT NULL DEFAULT 0,
       cache_quota_bytes INTEGER NOT NULL DEFAULT 0, cache_retention_days INTEGER NOT NULL DEFAULT 0) STRICT""",
  # the three tables of variables are one: the shard has tenant_id '' and scope_kind 'shard', an organisation scope_kind 'org' and scope_id '', a group scope_kind 'group' and its id
  """CREATE TABLE IF NOT EXISTS variables (
       tenant_id TEXT NOT NULL, scope_kind TEXT NOT NULL CHECK (scope_kind IN ('shard', 'org', 'group')), scope_id TEXT NOT NULL DEFAULT '', name TEXT NOT NULL,
       value TEXT NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (tenant_id, scope_kind, scope_id, name)) STRICT""",
  """CREATE TABLE IF NOT EXISTS secrets (
       tenant_id TEXT NOT NULL, group_id TEXT NOT NULL DEFAULT '', name TEXT NOT NULL, version INTEGER NOT NULL, value_enc TEXT NOT NULL DEFAULT '',
       protected INTEGER NOT NULL DEFAULT 0 CHECK (protected IN (0, 1)), updated_at INTEGER NOT NULL, PRIMARY KEY (tenant_id, group_id, name)) STRICT""",
  "CREATE TABLE IF NOT EXISTS org_keys (tenant_id TEXT PRIMARY KEY, wrapped TEXT NOT NULL, created_at INTEGER NOT NULL) STRICT",
  "CREATE TABLE IF NOT EXISTS vault_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT",
  """CREATE TABLE IF NOT EXISTS registries (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, name TEXT NOT NULL, address TEXT NOT NULL, insecure INTEGER NOT NULL DEFAULT 0 CHECK (insecure IN (0, 1)),
       username TEXT NOT NULL DEFAULT '', secret_enc TEXT NOT NULL DEFAULT '', description TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS registries_name ON registries (tenant_id, name)",
  """CREATE TABLE IF NOT EXISTS deploy_profiles (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, name TEXT NOT NULL, service_account TEXT NOT NULL DEFAULT '', target_namespace TEXT NOT NULL DEFAULT '',
       description TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS deploy_profiles_name ON deploy_profiles (tenant_id, name)",
  """CREATE TABLE IF NOT EXISTS org_storage (
       tenant_id TEXT NOT NULL, purpose TEXT NOT NULL, store_name TEXT NOT NULL, updated_by TEXT NOT NULL DEFAULT '', updated_at INTEGER NOT NULL,
       PRIMARY KEY (tenant_id, purpose)) STRICT""",
  # the columns `cluster_id`, `node_selector`, `runtime_class`, `storage_class`, `network_class` and `trust_level` of the old table were never read, and are not here
  """CREATE TABLE IF NOT EXISTS execution_profiles (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, name TEXT NOT NULL, namespace TEXT NOT NULL, resources TEXT NOT NULL DEFAULT '{}',
       max_parallel INTEGER NOT NULL DEFAULT 100, infra_retries INTEGER NOT NULL DEFAULT 3, log_max_bytes INTEGER NOT NULL DEFAULT 1073741824,
       liveness_timeout INTEGER NOT NULL DEFAULT 300, log_spool_bytes INTEGER NOT NULL DEFAULT 10485760, log_hold_timeout INTEGER NOT NULL DEFAULT 600,
       pod_limit INTEGER NOT NULL DEFAULT 20, job_pod_limit_percent INTEGER NOT NULL DEFAULT 20, runs_per_conductor INTEGER NOT NULL DEFAULT 10,
       artifact_quota_bytes INTEGER NOT NULL DEFAULT 0, cache_quota_bytes INTEGER NOT NULL DEFAULT 0, cache_retention_days INTEGER NOT NULL DEFAULT 0,
       artifact_retention_days INTEGER NOT NULL DEFAULT 0, conductor_min INTEGER NOT NULL DEFAULT 1, audit_variables TEXT NOT NULL DEFAULT 'off') STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS execution_profiles_tenant_name ON execution_profiles (tenant_id, name)",
  "CREATE INDEX IF NOT EXISTS execution_profiles_namespace ON execution_profiles (namespace)",
  """CREATE TABLE IF NOT EXISTS triggers (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL, schedule TEXT NOT NULL DEFAULT '', secret_hash TEXT NOT NULL DEFAULT '',
       group_id TEXT NOT NULL DEFAULT '', script TEXT NOT NULL, params TEXT NOT NULL DEFAULT '', repository TEXT NOT NULL DEFAULT '', ref TEXT NOT NULL DEFAULT '',
       script_path TEXT NOT NULL DEFAULT '', concurrency TEXT NOT NULL DEFAULT 'parallel', enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
       created_at INTEGER NOT NULL, last_fired_at INTEGER NOT NULL DEFAULT 0, last_run_id TEXT NOT NULL DEFAULT '', last_result TEXT NOT NULL DEFAULT '',
       seen_commit TEXT NOT NULL DEFAULT '', last_checked_at INTEGER NOT NULL DEFAULT 0) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS triggers_project_name ON triggers (tenant_id, group_id, name)",
  """CREATE TABLE IF NOT EXISTS webhooks (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, group_id TEXT NOT NULL DEFAULT '', name TEXT NOT NULL, url TEXT NOT NULL, secret TEXT NOT NULL DEFAULT '',
       events TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)), created_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS webhooks_scope_name ON webhooks (tenant_id, group_id, name)",
  # where the audit is sent (D-97); `cursor` is the `seq` of the last event the receiver was given
  """CREATE TABLE IF NOT EXISTS audit_sinks (
       name TEXT PRIMARY KEY, url TEXT NOT NULL, token_env TEXT NOT NULL DEFAULT '', enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)), cursor INTEGER NOT NULL DEFAULT 0,
       last_ok_at INTEGER NOT NULL DEFAULT 0, last_error TEXT NOT NULL DEFAULT '') STRICT""",

  # ---- access (5.1). The users are the shard's: a role is given in an organisation or below by a binding, whose `tenant_id` is '' for a binding of the shard
  """CREATE TABLE IF NOT EXISTS users (
       name TEXT PRIMARY KEY, password_hash TEXT NOT NULL, created_at INTEGER NOT NULL, disabled INTEGER NOT NULL DEFAULT 0, must_change INTEGER NOT NULL DEFAULT 0,
       source TEXT NOT NULL DEFAULT '', dn TEXT NOT NULL DEFAULT '') STRICT""",
  "CREATE TABLE IF NOT EXISTS roles (name TEXT PRIMARY KEY, description TEXT NOT NULL DEFAULT '') STRICT",
  "CREATE TABLE IF NOT EXISTS role_permissions (role TEXT NOT NULL, permission TEXT NOT NULL, PRIMARY KEY (role, permission)) STRICT",
  """CREATE TABLE IF NOT EXISTS role_bindings (
       user_name TEXT NOT NULL, role TEXT NOT NULL, scope TEXT NOT NULL DEFAULT 'shard', tenant_id TEXT NOT NULL DEFAULT '', source TEXT NOT NULL DEFAULT '',
       expires_at INTEGER NOT NULL DEFAULT 0, only_own INTEGER NOT NULL DEFAULT 0 CHECK (only_own IN (0, 1)), refs TEXT NOT NULL DEFAULT '',
       PRIMARY KEY (user_name, role, scope)) STRICT""",
  "CREATE INDEX IF NOT EXISTS role_bindings_tenant ON role_bindings (tenant_id)",
  """CREATE TABLE IF NOT EXISTS api_tokens (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL DEFAULT '', name TEXT NOT NULL DEFAULT '', secret_hash TEXT NOT NULL, scope TEXT NOT NULL, created_at INTEGER NOT NULL,
       expires_at INTEGER NOT NULL DEFAULT 0, last_used_at INTEGER NOT NULL DEFAULT 0, revoked_at INTEGER NOT NULL DEFAULT 0, restrict TEXT NOT NULL DEFAULT '') STRICT""",
  "CREATE INDEX IF NOT EXISTS api_tokens_hash ON api_tokens (secret_hash)",
  """CREATE TABLE IF NOT EXISTS teams (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', group_dn TEXT NOT NULL DEFAULT '', server_id TEXT NOT NULL DEFAULT '',
       created_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS teams_name ON teams (tenant_id, name)",
  "CREATE TABLE IF NOT EXISTS team_members (team_id TEXT NOT NULL, tenant_id TEXT NOT NULL, user_name TEXT NOT NULL, source TEXT NOT NULL DEFAULT '', PRIMARY KEY (team_id, user_name)) STRICT",
  "CREATE INDEX IF NOT EXISTS team_members_user ON team_members (user_name)",
  """CREATE TABLE IF NOT EXISTS ldap_servers (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, name TEXT NOT NULL, priority INTEGER NOT NULL DEFAULT 0, url TEXT NOT NULL, start_tls INTEGER NOT NULL DEFAULT 0 CHECK (start_tls IN (0, 1)),
       ca_pem TEXT NOT NULL DEFAULT '', bind_dn TEXT NOT NULL DEFAULT '', bind_secret_enc TEXT NOT NULL DEFAULT '', user_base TEXT NOT NULL, user_filter TEXT NOT NULL,
       uid_attr TEXT NOT NULL DEFAULT 'uid', group_base TEXT NOT NULL DEFAULT '', group_filter TEXT NOT NULL DEFAULT '', group_attr TEXT NOT NULL DEFAULT '',
       enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)), auto_create INTEGER NOT NULL DEFAULT 0 CHECK (auto_create IN (0, 1)),
       tls_insecure INTEGER NOT NULL DEFAULT 0 CHECK (tls_insecure IN (0, 1)), created_at INTEGER NOT NULL, last_sync_at INTEGER NOT NULL DEFAULT 0,
       last_sync_result TEXT NOT NULL DEFAULT '') STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS ldap_servers_name ON ldap_servers (tenant_id, name)",
  """CREATE TABLE IF NOT EXISTS ldap_group_map (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, server_id TEXT NOT NULL DEFAULT '', group_dn TEXT NOT NULL, role TEXT NOT NULL, created_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS ldap_group_map_key ON ldap_group_map (tenant_id, server_id, group_dn, role)",
  """CREATE TABLE IF NOT EXISTS oidc_providers (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, name TEXT NOT NULL, issuer TEXT NOT NULL, client_id TEXT NOT NULL, redirect_uri TEXT NOT NULL,
       scopes TEXT NOT NULL DEFAULT 'openid profile email', user_claim TEXT NOT NULL DEFAULT 'preferred_username', groups_claim TEXT NOT NULL DEFAULT 'groups',
       auto_create INTEGER NOT NULL DEFAULT 0 CHECK (auto_create IN (0, 1)), enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)), created_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS oidc_providers_name ON oidc_providers (tenant_id, name)",
  """CREATE TABLE IF NOT EXISTS oidc_group_map (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, provider_id TEXT NOT NULL, claim_value TEXT NOT NULL, role TEXT NOT NULL, created_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS oidc_group_map_key ON oidc_group_map (tenant_id, provider_id, claim_value, role)",
  # the pending logins (`oidc_pending`, `webauthn_challenges`, `login_tickets`) are not here: they live in the memory of the core (section 5.2)
  """CREATE TABLE IF NOT EXISTS user_mfa (
       user_name TEXT PRIMARY KEY, enabled INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0, 1)), last_counter INTEGER NOT NULL DEFAULT 0, recovery TEXT NOT NULL DEFAULT '',
       created_at INTEGER NOT NULL) STRICT""",
  """CREATE TABLE IF NOT EXISTS webauthn_credentials (
       id TEXT PRIMARY KEY, user_name TEXT NOT NULL, public_key TEXT NOT NULL, sign_count INTEGER NOT NULL DEFAULT 0, name TEXT NOT NULL DEFAULT '',
       created_at INTEGER NOT NULL, last_used_at INTEGER NOT NULL DEFAULT 0) STRICT""",
  "CREATE INDEX IF NOT EXISTS webauthn_credentials_user ON webauthn_credentials (user_name)",
  "CREATE TABLE IF NOT EXISTS vcs_identities (tenant_id TEXT NOT NULL, provider TEXT NOT NULL, login TEXT NOT NULL, user_name TEXT NOT NULL, PRIMARY KEY (tenant_id, provider, login)) STRICT",
  """CREATE TABLE IF NOT EXISTS controller_credentials (
       namespace TEXT PRIMARY KEY, tenant_id TEXT NOT NULL DEFAULT '', generation INTEGER NOT NULL DEFAULT 1, confirmed INTEGER NOT NULL DEFAULT 0 CHECK (confirmed IN (0, 1)),
       bootstrap_expires_at INTEGER NOT NULL) STRICT""",

  # ---- the bundle of a script (5.4): kept once for each content, `digest` is the SHA-256 of the canonical form. A bundle that no run refers to is deleted by a collector
  """CREATE TABLE IF NOT EXISTS bundles (
       digest TEXT PRIMARY KEY, source TEXT NOT NULL, module_digests TEXT NOT NULL DEFAULT '[]' CHECK (json_valid(module_digests)), runtime_version TEXT NOT NULL DEFAULT '',
       api_version INTEGER NOT NULL DEFAULT 1, size INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL) STRICT""",

  # ---- runs: the immutable facts and the result (5.3). `journal_tip` is the tip of the chain when the run ended, what the archive is checked against (5.5); `profile_id`,
  # `storage_released`, `verified` and `updated_at` are of the old table (the polls of the controllers and `ci.verified()` read them)
  """CREATE TABLE IF NOT EXISTS runs (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, group_id TEXT NOT NULL DEFAULT '', trigger_id TEXT NOT NULL DEFAULT '', parent_run_id TEXT NOT NULL DEFAULT '',
       parent_key TEXT NOT NULL DEFAULT '', actor_id TEXT NOT NULL DEFAULT '', profile_id TEXT NOT NULL DEFAULT '',
       bundle_digest TEXT NOT NULL DEFAULT '', source_repository TEXT NOT NULL DEFAULT '', source_commit TEXT NOT NULL DEFAULT '', source_path TEXT NOT NULL DEFAULT '',
       source_ref TEXT NOT NULL DEFAULT '', source_base TEXT NOT NULL DEFAULT '', params TEXT NOT NULL DEFAULT '', api_version INTEGER NOT NULL DEFAULT 1,
       trusted INTEGER NOT NULL DEFAULT 0 CHECK (trusted IN (0, 1)), verified INTEGER NOT NULL DEFAULT 0 CHECK (verified IN (0, 1)),
       approval_required INTEGER NOT NULL DEFAULT 0, approval_deadline INTEGER NOT NULL DEFAULT 0,
       state TEXT NOT NULL, fail_code TEXT NOT NULL DEFAULT '', fail_message TEXT NOT NULL DEFAULT '',
       created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, finished_at INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 1,
       steps_total INTEGER NOT NULL DEFAULT 0, steps_failed INTEGER NOT NULL DEFAULT 0, journal_tip TEXT NOT NULL DEFAULT '',
       storage_released INTEGER NOT NULL DEFAULT 0 CHECK (storage_released IN (0, 1)),
       archived_at INTEGER NOT NULL DEFAULT 0, archive_store TEXT NOT NULL DEFAULT '', archive_key TEXT NOT NULL DEFAULT '', archive_sha256 TEXT NOT NULL DEFAULT '') STRICT""",
  "CREATE INDEX IF NOT EXISTS runs_group ON runs (tenant_id, group_id, created_at)",
  "CREATE INDEX IF NOT EXISTS runs_trigger ON runs (trigger_id, state)",
  "CREATE INDEX IF NOT EXISTS runs_storage ON runs (profile_id, storage_released, state)",
  "CREATE INDEX IF NOT EXISTS runs_archive ON runs (archived_at, finished_at)",
  # a run that was archived does not run again (5.5): its rows are deleted once the pointer is published, so a retry of it would run on nothing. The export publishes the pointer with a condition on
  # `version`, and a retry changes `version`; this trigger is the other half: a retry that comes after the pointer is refused by the database, whatever the code that sent it
  """CREATE TRIGGER IF NOT EXISTS runs_archived_stays_ended BEFORE UPDATE ON runs WHEN OLD.archived_at > 0 AND NEW.finished_at = 0
       BEGIN SELECT RAISE(ABORT, 'a run that was archived does not run again'); END""",
  # a row exists only while the run has not ended; it is deleted in the batch that moves `runs.state` to a final one (5.3)
  """CREATE TABLE IF NOT EXISTS run_live (
       run_id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, profile_id TEXT NOT NULL DEFAULT '', lease_owner TEXT NOT NULL DEFAULT '', lease_attempt INTEGER NOT NULL DEFAULT 0,
       lease_until INTEGER NOT NULL DEFAULT 0, dirty INTEGER NOT NULL DEFAULT 0 CHECK (dirty IN (0, 1)), journal_seq INTEGER NOT NULL DEFAULT 0, journal_tip TEXT NOT NULL DEFAULT '',
       script_pending INTEGER NOT NULL DEFAULT 0 CHECK (script_pending IN (0, 1)), status_sent TEXT NOT NULL DEFAULT '') STRICT""",
  "CREATE INDEX IF NOT EXISTS run_live_lease ON run_live (profile_id, lease_until)",
  # `fingerprint` is of the old table (the replay compares it); the row `seq = -1` that held the script is gone, the script is the bundle
  """CREATE TABLE IF NOT EXISTS run_journal (
       run_id TEXT NOT NULL, seq INTEGER NOT NULL, tenant_id TEXT NOT NULL, call_key TEXT NOT NULL DEFAULT '', kind TEXT NOT NULL, fingerprint TEXT NOT NULL DEFAULT '',
       payload TEXT NOT NULL, result TEXT NOT NULL, hash TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, PRIMARY KEY (run_id, seq)) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS run_journal_key ON run_journal (run_id, call_key) WHERE call_key != ''",
  """CREATE TABLE IF NOT EXISTS jobs (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, run_id TEXT NOT NULL, key TEXT NOT NULL, attempt INTEGER NOT NULL DEFAULT 1, state TEXT NOT NULL,
       profile_id TEXT NOT NULL, version INTEGER NOT NULL DEFAULT 1) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS jobs_run_key_attempt ON jobs (run_id, key, attempt)",
  # the description of a step and its current state, with no field of an attempt (those are `step_attempts`); `ordinal` is the `seq` of the `job_sh` call it answers
  """CREATE TABLE IF NOT EXISTS steps (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, run_id TEXT NOT NULL, job_id TEXT NOT NULL, ordinal INTEGER NOT NULL, type TEXT NOT NULL, profile TEXT NOT NULL DEFAULT '',
       profile_id TEXT NOT NULL, image TEXT NOT NULL, command TEXT NOT NULL, opts TEXT NOT NULL DEFAULT '', state TEXT NOT NULL, wait_reason TEXT NOT NULL DEFAULT '',
       attempt INTEGER NOT NULL DEFAULT 1, retries INTEGER NOT NULL DEFAULT 0, priority INTEGER NOT NULL DEFAULT 0, not_before INTEGER NOT NULL DEFAULT 0,
       claimed_at INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, finished_at INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 1) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS steps_run_ordinal ON steps (run_id, ordinal)",
  "CREATE INDEX IF NOT EXISTS steps_state_profile_priority ON steps (state, profile_id, priority)",
  # every attempt is kept (a retry overwrote them); the table replaces `log_streams` and the fields of an attempt in `steps`. `log_index` is the VictoriaLogs `job` label of the attempt
  """CREATE TABLE IF NOT EXISTS step_attempts (
       run_id TEXT NOT NULL, ordinal INTEGER NOT NULL, attempt INTEGER NOT NULL, tenant_id TEXT NOT NULL, controller_id TEXT NOT NULL DEFAULT '', pod_name TEXT NOT NULL DEFAULT '',
       started_at INTEGER NOT NULL DEFAULT 0, finished_at INTEGER NOT NULL DEFAULT 0, exit_code INTEGER, termination TEXT NOT NULL DEFAULT '',
       pod_reason TEXT NOT NULL DEFAULT '', pod_message TEXT NOT NULL DEFAULT '', pod_diag TEXT NOT NULL DEFAULT '', shim_last_event TEXT NOT NULL DEFAULT '',
       shim_last_phase TEXT NOT NULL DEFAULT '', log_index TEXT NOT NULL DEFAULT '', line_count INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (run_id, ordinal, attempt)) STRICT""",
  """CREATE TABLE IF NOT EXISTS step_drains (
       run_id TEXT NOT NULL, ordinal INTEGER NOT NULL, attempt INTEGER NOT NULL, tenant_id TEXT NOT NULL, profile_id TEXT NOT NULL, image TEXT NOT NULL DEFAULT '',
       volume TEXT NOT NULL DEFAULT '', artifacts INTEGER NOT NULL DEFAULT 0, logs INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT 'pending', tries INTEGER NOT NULL DEFAULT 0,
       next_at INTEGER NOT NULL DEFAULT 0, detail TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (run_id, ordinal, attempt)) STRICT""",
  "CREATE INDEX IF NOT EXISTS step_drains_state ON step_drains (profile_id, state, next_at)",
  """CREATE TABLE IF NOT EXISTS run_locks (
       profile_id TEXT NOT NULL, name TEXT NOT NULL, tenant_id TEXT NOT NULL, run_id TEXT NOT NULL, depth INTEGER NOT NULL DEFAULT 1, acquired_at INTEGER NOT NULL,
       job_key TEXT NOT NULL DEFAULT '', PRIMARY KEY (profile_id, name)) STRICT""",
  """CREATE TABLE IF NOT EXISTS lock_waiters (
       id INTEGER PRIMARY KEY AUTOINCREMENT, run_id TEXT NOT NULL UNIQUE, tenant_id TEXT NOT NULL, profile_id TEXT NOT NULL, name TEXT NOT NULL, call_key TEXT NOT NULL,
       payload TEXT NOT NULL, since INTEGER NOT NULL, job_key TEXT NOT NULL DEFAULT '') STRICT""",
  """CREATE TABLE IF NOT EXISTS run_approvals (
       run_id TEXT NOT NULL, user_name TEXT NOT NULL, tenant_id TEXT NOT NULL, decision TEXT NOT NULL, comment TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL,
       PRIMARY KEY (run_id, user_name)) STRICT""",
  "CREATE TABLE IF NOT EXISTS run_holds (run_id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, reason TEXT NOT NULL, placed_by TEXT NOT NULL, placed_at INTEGER NOT NULL) STRICT",
  "CREATE INDEX IF NOT EXISTS run_holds_tenant ON run_holds (tenant_id)",
  """CREATE TABLE IF NOT EXISTS scope_holds (
       tenant_id TEXT NOT NULL, group_id TEXT NOT NULL DEFAULT '', reason TEXT NOT NULL, placed_by TEXT NOT NULL, placed_at INTEGER NOT NULL, PRIMARY KEY (tenant_id, group_id)) STRICT""",

  # ---- artifacts, caches and the copy of a log under a hold (5.6)
  """CREATE TABLE IF NOT EXISTS artifacts (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, run_id TEXT NOT NULL, step_ordinal INTEGER NOT NULL, path TEXT NOT NULL, s3_key TEXT NOT NULL, size INTEGER NOT NULL,
       sha256 TEXT NOT NULL, state TEXT NOT NULL, upload_id TEXT NOT NULL DEFAULT '', store TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS artifacts_run_path ON artifacts (run_id, path)",
  """CREATE TABLE IF NOT EXISTS caches (
       id TEXT PRIMARY KEY, tenant_id TEXT NOT NULL, scope TEXT NOT NULL DEFAULT '', key TEXT NOT NULL, s3_key TEXT NOT NULL, size INTEGER NOT NULL DEFAULT 0,
       sha256 TEXT NOT NULL DEFAULT '', state TEXT NOT NULL, upload_id TEXT NOT NULL DEFAULT '', store TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL,
       last_used_at INTEGER NOT NULL) STRICT""",
  "CREATE UNIQUE INDEX IF NOT EXISTS caches_scope_key ON caches (tenant_id, scope, key)",
  "CREATE INDEX IF NOT EXISTS caches_used ON caches (tenant_id, last_used_at)",
  """CREATE TABLE IF NOT EXISTS held_logs (
       run_id TEXT NOT NULL, ordinal INTEGER NOT NULL, attempt INTEGER NOT NULL, tenant_id TEXT NOT NULL, s3_key TEXT NOT NULL, size INTEGER NOT NULL DEFAULT 0,
       line_count INTEGER NOT NULL DEFAULT 0, complete INTEGER NOT NULL DEFAULT 1 CHECK (complete IN (0, 1)), store TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL,
       PRIMARY KEY (run_id, ordinal, attempt)) STRICT""",

  # ---- one outbox (5.7): the event is written in the batch of the change it tells about; `(topic, key)` is unique, so a repeat is an empty write. It replaces `webhook_deliveries`
  """CREATE TABLE IF NOT EXISTS outbox (
       id INTEGER PRIMARY KEY AUTOINCREMENT, tenant_id TEXT NOT NULL, topic TEXT NOT NULL, key TEXT NOT NULL, payload TEXT NOT NULL CHECK (json_valid(payload)),
       created_at INTEGER NOT NULL, next_at INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0, sent_at INTEGER NOT NULL DEFAULT 0, last_error TEXT NOT NULL DEFAULT '',
       UNIQUE (topic, key)) STRICT""",
  "CREATE INDEX IF NOT EXISTS outbox_due ON outbox (sent_at, next_at)",

  # ---- the audit with a chain of hashes (5.8). `hash` is the SHA-256 of `prev_hash`, `seq` and the canonical JSON of the other fields; `outcome` and `detail` are of the old `audit_log`.
  # It replaces `audit_log`; the counters of the limit on logins are in the memory of the core
  """CREATE TABLE IF NOT EXISTS audit_events (
       seq INTEGER PRIMARY KEY, at INTEGER NOT NULL, tenant_id TEXT NOT NULL DEFAULT '', actor TEXT NOT NULL, action TEXT NOT NULL, resource TEXT NOT NULL DEFAULT '',
       outcome TEXT NOT NULL DEFAULT '', detail TEXT NOT NULL DEFAULT '', before TEXT NOT NULL DEFAULT '', after TEXT NOT NULL DEFAULT '', ip TEXT NOT NULL DEFAULT '',
       prev_hash TEXT NOT NULL, hash TEXT NOT NULL) STRICT""",
  "CREATE INDEX IF NOT EXISTS audit_events_tenant ON audit_events (tenant_id, seq)",
  """CREATE TABLE IF NOT EXISTS audit_anchors (
       chain TEXT NOT NULL, from_seq INTEGER NOT NULL, to_seq INTEGER NOT NULL, head_hash TEXT NOT NULL, at INTEGER NOT NULL, exported_at INTEGER NOT NULL DEFAULT 0,
       PRIMARY KEY (chain, to_seq)) STRICT""",

  # the daily check that the backup can be restored (docs/database.md, section 9; core/restoredrill.nim): a row is made when a drill starts (its marker, which the next backup must carry) and
  # filled in when it ends. `ok` is the verdict, `backup_lag_ms` the time from the marker to the upload that held it, `detail` the checks with their results
  """CREATE TABLE IF NOT EXISTS restore_drills (
       id TEXT PRIMARY KEY, started_at INTEGER NOT NULL, finished_at INTEGER NOT NULL DEFAULT 0, ok INTEGER NOT NULL DEFAULT 0 CHECK (ok IN (0, 1)),
       backup_lag_ms INTEGER NOT NULL DEFAULT 0, detail TEXT NOT NULL DEFAULT '{}' CHECK (json_valid(detail))) STRICT""",
  "CREATE INDEX IF NOT EXISTS restore_drills_started ON restore_drills (started_at)",
]

const v1* = Migration(version: 1, name: "schema v1 (docs/database.md, section 5)", statements: @v1ddl)

let migrationsV1*: seq[Migration] = @[v1]
