## Migration 7 of the schema (docs/database.md, principle 7 and 12.4, step M6): the tenant of the access tables. A row of an organisation has its `tenant_id`, so that the deletion of the organisation
## finds it by it (5.5); `role_bindings`, `api_tokens` and `controller_credentials` had `''` in every row, an organisation's too, and the purge of an organisation left them behind.
## The rule is kept by the database and not by each place that inserts (`apiauth.nim`, `ldapauth.nim`, `oidc.nim`, `orgreconcile.nim`): a trigger after the insert fills the tenant from what the row names.
## - a binding or a token whose scope is `org:<slug>` or `org:<slug>/<group path>` has the tenant of that organisation; the rows of the shard (`shard`, `admin`, a user's own token) keep `''`;
## - a token of a run (`run:<id>`) has the tenant of the run;
## - the credential of the controller of a namespace has the tenant of the profile that places steps in that namespace, whichever of the two rows is made first (two triggers).
## A name that no organisation has (a binding made before its organisation, a namespace with no profile yet) gives `''` and is not an error. `audit_events` stays `''` (its chain is the shard's).
## The rows that exist are brought to the same form.
import std/strutils
import ./migrate

const
  scopeSlug = "CASE WHEN instr(substr(scope, 5), '/') > 0 THEN substr(scope, 5, instr(substr(scope, 5), '/') - 1) ELSE substr(scope, 5) END"
    ## the organisation's slug in a scope `org:<slug>[/<group path>]`, for a row (a trigger says `NEW.scope`: the same text with that prefix)
  newScopeSlug = "CASE WHEN instr(substr(NEW.scope, 5), '/') > 0 THEN substr(NEW.scope, 5, instr(substr(NEW.scope, 5), '/') - 1) ELSE substr(NEW.scope, 5) END"

const v7ddl = [
  "UPDATE role_bindings SET tenant_id = COALESCE((SELECT o.id FROM organizations o WHERE o.slug = " & scopeSlug.replace("scope", "role_bindings.scope") & "), '') WHERE scope LIKE 'org:%' AND tenant_id = ''",
  "UPDATE api_tokens SET tenant_id = COALESCE((SELECT o.id FROM organizations o WHERE o.slug = " & scopeSlug.replace("scope", "api_tokens.scope") & "), '') WHERE scope LIKE 'org:%' AND tenant_id = ''",
  "UPDATE api_tokens SET tenant_id = COALESCE((SELECT r.tenant_id FROM runs r WHERE r.id = substr(api_tokens.scope, 5)), '') WHERE scope LIKE 'run:%' AND tenant_id = ''",
  "UPDATE controller_credentials SET tenant_id = COALESCE((SELECT p.tenant_id FROM execution_profiles p WHERE p.namespace = controller_credentials.namespace LIMIT 1), '') WHERE tenant_id = ''",
  "CREATE TRIGGER IF NOT EXISTS role_bindings_tenant AFTER INSERT ON role_bindings WHEN NEW.scope LIKE 'org:%' AND NEW.tenant_id = '' BEGIN " &
  "UPDATE role_bindings SET tenant_id = COALESCE((SELECT o.id FROM organizations o WHERE o.slug = " & newScopeSlug & "), '') WHERE rowid = NEW.rowid; END",
  "CREATE TRIGGER IF NOT EXISTS api_tokens_tenant_org AFTER INSERT ON api_tokens WHEN NEW.scope LIKE 'org:%' AND NEW.tenant_id = '' BEGIN " &
  "UPDATE api_tokens SET tenant_id = COALESCE((SELECT o.id FROM organizations o WHERE o.slug = " & newScopeSlug & "), '') WHERE rowid = NEW.rowid; END",
  "CREATE TRIGGER IF NOT EXISTS api_tokens_tenant_run AFTER INSERT ON api_tokens WHEN NEW.scope LIKE 'run:%' AND NEW.tenant_id = '' BEGIN " &
  "UPDATE api_tokens SET tenant_id = COALESCE((SELECT r.tenant_id FROM runs r WHERE r.id = substr(NEW.scope, 5)), '') WHERE rowid = NEW.rowid; END",
  "CREATE TRIGGER IF NOT EXISTS controller_credentials_tenant AFTER INSERT ON controller_credentials WHEN NEW.tenant_id = '' BEGIN " &
  "UPDATE controller_credentials SET tenant_id = COALESCE((SELECT p.tenant_id FROM execution_profiles p WHERE p.namespace = NEW.namespace LIMIT 1), '') WHERE rowid = NEW.rowid; END",
  "CREATE TRIGGER IF NOT EXISTS execution_profiles_credential_tenant AFTER INSERT ON execution_profiles BEGIN " &
  "UPDATE controller_credentials SET tenant_id = NEW.tenant_id WHERE namespace = NEW.namespace AND tenant_id = ''; END",
]

const v7* = Migration(version: 7, name: "the tenant of the access tables (docs/database.md, 12.4 M6)", statements: @v7ddl)
