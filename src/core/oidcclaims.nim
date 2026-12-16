## D-102, the pure part of the login by an OpenID Connect provider: what the provider's discovery document and its ID token say, and the checks of the claims (issuer, audience, expiry, nonce).
## No database and no network in it, so that the fuzz targets (tests/fuzz/targets.nim: `oidc_id_token`, `oidc_discovery`) can compile it alone; `oidc.nim` calls it. The ID token came over TLS
## from the token endpoint itself (OIDC Core 3.1.3.7), so its signature is not checked: these checks are all that stands between a provider's answer and a login.
import std/[json, strutils, base64]

func b64urlDecode*(s: string): string =
  var t = s.replace('-', '+').replace('_', '/')
  while t.len mod 4 != 0: t.add '='
  try: decode(t) except CatchableError: ""

func claimStrings*(j: JsonNode; name: string): seq[string] =
  ## a claim that is a string or an array of strings (`aud`, the groups); anything else is no value
  let v = j{name}
  if v.isNil: return
  if v.kind == JString: result.add v.getStr
  elif v.kind == JArray:
    for x in v: (if x.kind == JString: result.add x.getStr)

proc readDiscovery*(body, issuer: string): tuple[ok: bool, authz, token, userinfo, error: string] =
  ## the discovery document of the provider; a body that is not JSON raises `JsonParsingError` (the caller says the provider could not be asked)
  let j = parseJson(body)
  if j{"issuer"}.getStr.strip(leading = false, chars = {'/'}) != issuer: return (false, "", "", "", "the issuer in the discovery is not " & issuer)
  result = (true, j{"authorization_endpoint"}.getStr, j{"token_endpoint"}.getStr, j{"userinfo_endpoint"}.getStr, "")
  if result.authz.len == 0 or result.token.len == 0: reset(result); return (false, "", "", "", "the discovery names no authorization or token endpoint")

proc readIdToken*(idToken: string): tuple[claims: JsonNode, error: string] =
  ## the claims of an ID token (`header.payload.signature`); a payload that is not JSON raises `JsonParsingError`
  let parts = idToken.split('.')
  if parts.len != 3: return (nil, "the provider gave no ID token")
  let claims = parseJson(b64urlDecode(parts[1]))
  if claims.kind != JObject: return (nil, "the ID token is not readable")
  (claims, "")

proc checkIdClaims*(claims: JsonNode; issuer, clientId, nonce: string; now: int64): string =
  ## "" when the token is for this client, from this issuer, not expired and answers this login's nonce; else what is wrong
  if claims{"iss"}.getStr.strip(leading = false, chars = {'/'}) != issuer: return "the ID token is from another issuer"
  if clientId notin claimStrings(claims, "aud"): return "the ID token is for another client"
  if claims{"exp"}.getBiggestInt <= now: return "the ID token has expired"
  if claims{"nonce"}.getStr != nonce: return "the nonce is not the one of this login"
