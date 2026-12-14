## A database of the OLD schema (tools/move/oldschema.nim) with a row in every table that the move carries over, and some that it does not: what the tests of tools/move/moveconfig.nim read.
## Times are seconds, as the old core wrote them. Plain SQL with the values in it, so that SQLite (tests/unit/tmoveconfig.nim) and rqlite (tests/integration/tmoveconfig.nim) run the same text.
import ../../tools/move/oldschema
import ../../src/core/schema

proc oldDatabase*(): seq[string] =
  for st in oldDdl: result.add st
  result.add "CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, checksum TEXT NOT NULL, applied_at INTEGER NOT NULL)"
  result.add "INSERT INTO schema_migrations (version, name, checksum, applied_at) VALUES (1, '" & oldName & "', '" & oldStep.checksum & "', 1700000000)"
  result.add [
    "INSERT INTO organizations (id, tenant_id, slug, name, state, created_at, network_egress, network_ingress, disabled_at) VALUES ('org1', 'org1', 'acme', 'Acme', 'active', '1700000000', '', '', 0)",
    "INSERT INTO organizations (id, tenant_id, slug, name, state, created_at, network_egress, network_ingress, disabled_at) VALUES ('org2', 'org2', 'beta', 'Beta', 'disabled', '1700000100', 'deny', '', 1700005000)",
    "INSERT INTO groups (id, tenant_id, parent_id, slug, path, depth, created_at, repository, protected_refs, allowed_profiles, required_approvals, allowed_callers, status_target, default_ref, allowed_registries, max_step_timeout) VALUES ('g1', 'org1', '', 'web', 'web', 1, 1700000200, 'https://git.example/web.git', 'main', 'build,deploy', 2, '', 'github', 'main', 'gh', 3600)",
    "INSERT INTO groups (id, tenant_id, parent_id, slug, path, depth, created_at) VALUES ('g2', 'org1', 'g1', 'api', 'web/api', 2, 1700000300)",
    "INSERT INTO group_settings (group_id, cache_quota_bytes, cache_retention_days) VALUES ('g1', 1000000, 7)",
    "INSERT INTO shard_variables (name, value, updated_at) VALUES ('REGION', 'eu', 1700000400)",
    "INSERT INTO org_variables (tenant_id, name, value, updated_at) VALUES ('org1', 'CI', '1', 1700000500)",
    "INSERT INTO group_variables (group_id, name, value, updated_at) VALUES ('g1', 'LEVEL', 'group', 1700000600)",
    "INSERT INTO group_variables (group_id, name, value, updated_at) VALUES ('gone', 'ORPHAN', 'x', 1700000700)",
    "INSERT INTO step_secrets (tenant_id, group_id, name, version, updated_at, value_enc, protected) VALUES ('org1', '', 'TOKEN', 3, 1700000800, 'sealed:abc', 1)",
    "INSERT INTO org_keys (tenant_id, wrapped, created_at) VALUES ('org1', 'wrapped-key', 1700000900)",
    "INSERT INTO vault_meta (key, value) VALUES ('master_check', 'sealed-check')",
    "INSERT INTO users (name, password_hash, created_at, disabled, must_change, source, dn) VALUES ('admin', '$argon$1', 1700001000, 0, 0, '', '')",
    "INSERT INTO users (name, password_hash, created_at, disabled, must_change, source, dn) VALUES ('ann', '$argon$2', 1700001100, 2, 1, 'ldap:s1', 'cn=ann,ou=u')",
    "INSERT INTO roles (name, description) VALUES ('dev', 'Developers')",
    "INSERT INTO role_permissions (role, permission) VALUES ('dev', 'run.read')",
    "INSERT INTO role_bindings (user_name, role, scope, source, expires_at, only_own, refs) VALUES ('ann', 'dev', 'org:acme', '', 1800000000, 1, 'refs/heads/main')",
    "INSERT INTO api_tokens (id, name, secret_hash, scope, created_at, expires_at, last_used_at, revoked_at, restrict) VALUES ('t1', 'ci', 'hash', 'org:acme', 1700001200, 0, 1700001300, 0, '')",
    "INSERT INTO teams (id, tenant_id, name, description, group_dn, server_id, created_at) VALUES ('tm1', 'org1', 'ops', '', '', '', 1700001400)",
    "INSERT INTO team_members (team_id, user_name, source) VALUES ('tm1', 'ann', '')",
    "INSERT INTO ldap_servers (id, tenant_id, name, priority, url, start_tls, ca_pem, bind_dn, bind_secret_enc, user_base, user_filter, uid_attr, group_base, group_filter, group_attr, enabled, auto_create, tls_insecure, created_at, last_sync_at, last_sync_result) VALUES ('s1', 'org1', 'corp', 0, 'ldaps://ldap.example', 0, '', 'cn=bind', 'sealed:b', 'ou=u', '(uid=%s)', 'uid', '', '', '', 1, 0, 0, 1700001500, 1700001600, 'ok')",
    "INSERT INTO ldap_group_map (id, tenant_id, server_id, group_dn, role, created_at) VALUES ('lm1', 'org1', 's1', 'cn=g', 'dev', 1700001700)",
    "INSERT INTO oidc_providers (id, tenant_id, name, issuer, client_id, redirect_uri, created_at) VALUES ('o1', 'org1', 'idp', 'https://idp.example', 'cid', 'https://cb.example', 1700001800)",
    "INSERT INTO oidc_group_map (id, tenant_id, provider_id, claim_value, role, created_at) VALUES ('om1', 'org1', 'o1', 'admins', 'dev', 1700001850)",
    "INSERT INTO user_mfa (user_name, enabled, last_counter, recovery, created_at) VALUES ('admin', 1, 55, 'h1,h2', 1700001900)",
    "INSERT INTO webauthn_credentials (id, user_name, public_key, sign_count, name, created_at, last_used_at) VALUES ('wc1', 'admin', 'pk', 9, 'key', 1700001950, 1700001960)",
    "INSERT INTO vcs_identities (tenant_id, provider, login, user_name) VALUES ('org1', 'github', 'ann-gh', 'ann')",
    "INSERT INTO registries (id, tenant_id, name, address, insecure, username, secret_enc, description, created_at, updated_at) VALUES ('r1', 'org1', 'gh', 'ghcr.io', 0, 'bot', 'sealed:r', '', 1700001970, 1700001980)",
    "INSERT INTO deploy_profiles (id, tenant_id, name, service_account, target_namespace, description, created_at, updated_at) VALUES ('d1', 'org1', 'platform', 'deployer', 'prod', '', 1700001990, 1700001995)",
    "INSERT INTO execution_profiles (id, tenant_id, name, cluster_id, namespace) VALUES ('p1', 'org1', 'default', 'local', 'acme-ns')",
    "INSERT INTO triggers (id, tenant_id, name, kind, schedule, script, created_at, last_fired_at, last_checked_at) VALUES ('tr1', 'org1', 'nightly', 'schedule', '0 3 * * *', 'return 1', 1700002000, 1700002100, 1700002200)",
    "INSERT INTO webhooks (id, tenant_id, name, url, events, created_at) VALUES ('w1', 'org1', 'hook', 'https://hook.example', 'run.finished', 1700002300)",
    "INSERT INTO audit_sinks (name, url, cursor, last_ok_at) VALUES ('wazuh', 'syslog://wazuh.example', 42, 1700002400)",
    "INSERT INTO org_storage (tenant_id, purpose, store_name, updated_by, updated_at) VALUES ('org1', 'artifacts', 'main', 'admin', 1700002450)",
    "INSERT INTO scope_holds (tenant_id, group_id, reason, placed_by, placed_at) VALUES ('org1', '', 'audit', 'admin', 1700002470)",
    "INSERT INTO controller_credentials (namespace, generation, confirmed, bootstrap_expires_at) VALUES ('acme-ns', 2, 1, 1700002500)",
    "INSERT INTO audit_log (at, actor, action, target, outcome) VALUES (1700002600, 'admin', 'login', 'admin', 'ok')",
    "INSERT INTO audit_log (at, actor, action, target, outcome) VALUES (1700002700, 'admin', 'token.create', 't1', 'ok')",
  ]

const notCarried* = ["runs", "run_journal", "jobs", "steps", "step_attempts", "run_approvals", "run_holds", "run_live", "run_locks", "lock_waiters", "step_drains", "bundles", "artifacts", "caches",
  "held_logs", "outbox", "audit_events", "audit_anchors", "restore_drills", "org_retention"]
  ## the tables of schema v1 that the move does not fill: history, live state, content, the new audit chain, and `org_retention` (new at stage 4: the terms start at their defaults)

proc storageDatabase*(): seq[string] =
  ## the tables blobgate writes into the database of the shard (its own `internal/db/schema.go`, the stores and the objects of them), with rows: what `copyStorage` carries to the cluster of cinim-storage
  result = @[
    "CREATE TABLE IF NOT EXISTS storage_stores (name TEXT PRIMARY KEY, kind TEXT NOT NULL, config TEXT NOT NULL, secret TEXT NOT NULL, is_default INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS storage_objects (store TEXT NOT NULL, key TEXT NOT NULL, size INTEGER NOT NULL, written_at INTEGER NOT NULL, PRIMARY KEY (store, key))",
    "CREATE TABLE IF NOT EXISTS storage_sets (store TEXT NOT NULL, cid TEXT NOT NULL, owner TEXT NOT NULL, generation TEXT NOT NULL, size INTEGER NOT NULL, block_size INTEGER NOT NULL, blocks TEXT NOT NULL, plain TEXT NOT NULL, enc INTEGER NOT NULL DEFAULT 0, refs INTEGER NOT NULL DEFAULT 0, zero_since INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, PRIMARY KEY (store, cid))",
    "CREATE INDEX IF NOT EXISTS storage_sets_free ON storage_sets (refs, zero_since)",
    "CREATE TABLE IF NOT EXISTS storage_guard (upload INTEGER NOT NULL, cond INTEGER NOT NULL)",
    "INSERT INTO storage_stores (name, kind, config, secret, is_default, created_at, updated_at) VALUES ('main', 'garage', '{\"url\":\"http://garage\"}', 'sealed:store', 1, 1700000000, 1700000100)",
  ]
  for i in 1 .. 1200:        # more than a page of the copy (500 rows), so that the paging is run
    result.add "INSERT INTO storage_objects (store, key, size, written_at) VALUES ('main', 'artifacts/run" & $i & "/out.tar', " & $(i * 10) & ", 1700000200)"
  result.add "INSERT INTO storage_sets (store, cid, owner, generation, size, block_size, blocks, plain, enc, refs, zero_since, created_at) VALUES ('main', 'cid1', 'org1', 'g1', 10, 4, '[\"a\"]', 'p', 0, 2, 0, 1700000300)"
