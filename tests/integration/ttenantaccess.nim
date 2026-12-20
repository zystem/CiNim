## docs/database.md, principle 7 and 12.4 (step M6), NFR-010: the access rows of an organisation (`role_bindings`, `api_tokens`, `controller_credentials`) have its tenant when they are made by the core's own
## code, and the purge of the organisation (`deleteOrganization`) leaves none of them; the rows of the shard and of another organisation stay. Against a real rqlite (a cluster of two nodes).
import std/[unittest, json, os, strutils, times]
import common/rqlite
import core/[schema, apiauth]

let url = getEnv("CINIM_RQLITE_URL")

suite "NFR-010 the tenant of the access tables":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let sfx = newId()[^6 .. ^1].toLowerAscii
    let acme = "acme" & sfx
    let beta = "beta" & sfx
    let acmeId = c.addOrganization(acme, "Acme")
    let betaId = c.addOrganization(beta, "Beta")
    let now = getTime().toUnix()
    proc scalar(sql: string; args: varargs[string]): string =
      var st = newJArray()
      st.add %sql
      for a in args: st.add %a
      let v = c.query(%*[st])["results"][0]{"values"}
      if v == nil or v.len == 0: "" elif v[0][0].kind == JString: v[0][0].getStr else: $v[0][0]
    proc count(table, tenant: string): int = parseInt(scalar("SELECT count(*) FROM " & table & " WHERE tenant_id = ?", tenant))
    discard c.ensureOrganizationProfile(acmeId, "cinim-" & acme)
    discard c.ensureOrganizationProfile(betaId, "cinim-" & beta)

    test "NFR-010 a user made in an organisation, a token of its scope and the identity of its controller carry its tenant":
      check c.createUser("ann-" & sfx, "dev", "a-password-1", now, "org:" & acme)
      check c.createUser("bob-" & sfx, "dev", "a-password-2", now, "org:" & beta)
      discard c.createApiToken("acme-token", "org:" & acme, 0, now)
      discard c.createApiToken("beta-token", "org:" & beta, 0, now)
      discard c.createApiToken("shard-token", "admin", 0, now)
      c.ensureCredentialRow("cinim-" & acme, now + 600)
      c.ensureCredentialRow("cinim-" & beta, now + 600)
      check scalar("SELECT tenant_id FROM role_bindings WHERE user_name = ?", "ann-" & sfx) == acmeId
      check scalar("SELECT tenant_id FROM role_bindings WHERE user_name = ?", "bob-" & sfx) == betaId
      check scalar("SELECT tenant_id FROM api_tokens WHERE name = 'acme-token' AND scope = ?", "org:" & acme) == acmeId
      check scalar("SELECT tenant_id FROM api_tokens WHERE name = 'shard-token' AND scope = 'admin'") == ""
      check scalar("SELECT tenant_id FROM controller_credentials WHERE namespace = ?", "cinim-" & acme) == acmeId
    test "NFR-010 the forms the directory sync and OIDC use (INSERT OR IGNORE with a source) and a binding at a group of the organisation have it too; a binding at the shard has none":
      discard c.execute(%*[["INSERT OR IGNORE INTO role_bindings (user_name, role, scope, source) VALUES (?, 'viewer', ?, 'ldap')", "dir-" & sfx, "org:" & acme],
                           ["INSERT OR IGNORE INTO role_bindings (user_name, role, scope, source) VALUES (?, 'dev', ?, 'oidc')", "dir-" & sfx, "org:" & acme & "/ci/app"],
                           ["INSERT OR IGNORE INTO role_bindings (user_name, role, scope) VALUES (?, 'admin', 'shard')", "root-" & sfx]])
      check scalar("SELECT count(*) FROM role_bindings WHERE user_name = ? AND tenant_id = ?", "dir-" & sfx, acmeId) == "2"
      check scalar("SELECT tenant_id FROM role_bindings WHERE user_name = ?", "root-" & sfx) == ""
    test "NFR-010 the purge of an organisation leaves none of its bindings, tokens or controller identity, and touches nothing of the shard or of another organisation":
      let betaBefore = (count("role_bindings", betaId), count("api_tokens", betaId), count("controller_credentials", betaId))
      let shardBindings = scalar("SELECT count(*) FROM role_bindings WHERE tenant_id = ''")
      let shardTokens = scalar("SELECT count(*) FROM api_tokens WHERE tenant_id = ''")
      check count("role_bindings", acmeId) >= 3 and count("api_tokens", acmeId) >= 1 and count("controller_credentials", acmeId) == 1
      c.deleteOrganization(acme)
      check count("role_bindings", acmeId) == 0 and count("api_tokens", acmeId) == 0 and count("controller_credentials", acmeId) == 0
      check scalar("SELECT count(*) FROM role_bindings WHERE scope = ? OR scope LIKE ?", "org:" & acme, "org:" & acme & "/%") == "0"
      check (count("role_bindings", betaId), count("api_tokens", betaId), count("controller_credentials", betaId)) == betaBefore
      check scalar("SELECT count(*) FROM role_bindings WHERE tenant_id = ''") == shardBindings and scalar("SELECT count(*) FROM api_tokens WHERE tenant_id = ''") == shardTokens
    test "NFR-010 the same for a second organisation, so that the first deletion was not a lucky one":
      c.deleteOrganization(beta)
      check count("role_bindings", betaId) == 0 and count("api_tokens", betaId) == 0 and count("controller_credentials", betaId) == 0
