## D-97: the audit log (core/audit.nim) goes to the systems that watch it. A shard has **sinks** (`audit_sinks`), of these kinds (docs/audit-export.md has the table, and a test fails when a kind has no line
## in it): `stdout` (one line of JSON to the core's standard output, for a collector that reads the node's logs), `file:NAME` (the same lines in a file of the directory `CINIM_AUDIT_FILE_DIR`, turned over by
## size, `core/auditfile.nim`), `syslog+udp://host:port`, `syslog+tcp://host:port` and `syslog+tls://host:port` (RFC 5424 with the framing of RFC 6587, 5425 and 5426, or RFC 3164, the event as one line of
## JSON after the tag `cinim-audit`: `core/auditsyslog.nim`), and `http://` / `https://` (the events as lines of JSON, `application/x-ndjson`, with a bearer token read from an environment variable of the
## core whose name begins `CINIM_AUDIT_TOKEN_`). Every event of the audit is written also as one row of the outbox (topic `audit_export`, docs/database.md 5.7) in the transaction of the event, and each
## sink has a cursor, the id of the last row it was given: the core sends the rows that are newer each beat and moves the cursor when the receiver took them (for UDP: when they were sent; for `stdout` and
## `file`: when they were written), so an event is delivered at least once and in order; a receiver that does not answer is tried again. A row is kept for 7 days and never before the slowest enabled
## sink has passed it (`core/outbox.nim`).
## `GET /api/v1/audit/export?after=<id>&limit=` gives the same lines to a system that fetches. The old and the new value of a variable (`before`, `after`) are not sent: a flag `changed` says there were any.
import std/[json, strutils, os, net, httpclient]
from std/posix import Time, Timeval, Suseconds, setsockopt, SOL_SOCKET, SO_RCVTIMEO, SO_SNDTIMEO, SockLen
import ../common/[rqlite, tlsctx]
import ./auditevent, ./auditsyslog, ./auditfile
export auditevent, auditsyslog

const
  maxBatch* = 500
  tokenEnvPrefix* = "CINIM_AUDIT_TOKEN_"
  fileDirEnv* = "CINIM_AUDIT_FILE_DIR"       ## the directory of the file sinks (a volume of the chart); with none set a file sink is refused
  tlsDirEnv* = "CINIM_AUDIT_TLS_DIR"         ## the directory of the CA and the client certificate of the TLS sinks (a Secret of the chart); with none set they are not asked for
  sinkTimeoutMs = 5000
  sinkKinds* = ["stdout", "file", "syslog-udp", "syslog-tcp", "syslog-tls", "http"]
  udpWarning* = "UDP gives no guarantee: a datagram can be lost, reordered or cut on the way, and nothing says so; the events of this sink are the responsibility of whoever chose UDP. Use syslog+tcp or syslog+tls to know that a receiver took them."
  defaultFileBytes = 10'i64 * 1024 * 1024
  defaultKeep = 5

var auditStdout*: File = stdout                  ## where the `stdout` sink writes; a test points it to a file

type Sink* = object
  name*, url*, tokenEnv*: string
  enabled*: bool
  cursor*, lastOkAt*: int64
  lastError*: string
  format*: string            ## syslog kinds: "rfc5424" or "rfc3164"
  framing*: string           ## `syslog+tcp`: "octet" (RFC 6587 octet counting) or "newline" (a message to a line); `syslog+tls` is always "octet"
  maxBytes*: int             ## `syslog+udp`: the size of a datagram; what is longer is cut and says so (`"truncated": true`)
  serverName*, caFile*, certFile*, keyFile*: string      ## `syslog+tls`: the name the certificate must have (the host of the address when empty), and names of files of `CINIM_AUDIT_TLS_DIR`
  fileMaxBytes*: int64       ## `file`: the size at which the file is turned over
  fileKeep*: int             ## `file`: how many turned files are kept besides the current one

func validSinkName*(n: string): bool =
  if n.len < 1 or n.len > 40 or n[0] notin {'a' .. 'z'}: return false
  for ch in n:
    if ch notin {'a' .. 'z', '0' .. '9', '-', '_'}: return false
  true

func sinkKind*(url: string): string =
  if url == "stdout:": "stdout"
  elif url.startsWith("file:"): "file"
  elif url.startsWith("syslog+udp://"): "syslog-udp"
  elif url.startsWith("syslog+tcp://"): "syslog-tcp"
  elif url.startsWith("syslog+tls://"): "syslog-tls"
  elif url.startsWith("http://") or url.startsWith("https://"): "http"
  else: ""

func hostPort(url: string): tuple[host: string, port: int] =
  let rest = url[url.find("://") + 3 .. ^1].split('/')[0]
  let colon = rest.rfind(':')
  if colon <= 0: return
  result.host = rest[0 ..< colon].strip(chars = {'[', ']'})
  result.port = try: parseInt(rest[colon + 1 .. ^1]) except ValueError: 0

func fileNameOf*(s: Sink): string = s.url[len("file:") .. ^1]

proc fileDir*(): string = getEnv(fileDirEnv)
proc tlsDir*(): string = getEnv(tlsDirEnv)

const knownFields* = ["url", "token_env", "enabled", "from_start", "format", "framing", "max_bytes", "server_name", "ca_file", "cert_file", "key_file", "max_size", "keep"]

proc parseSink*(name: string; j: JsonNode): tuple[sink: Sink, error: string] =
  ## {"url": "stdout:" | "file:NAME" | "syslog+udp://host:514" | "syslog+tcp://host:514" | "syslog+tls://host:6514" | "https://...", "token_env"?, "enabled"?, and the options of the kind}; every field that is not
  ## one of the kind is refused, so that a setting that does nothing is not taken for one that does
  if not validSinkName(name): return (Sink(), "a sink is named by lowercase letters, digits, - and _, starting with a letter, at most 40")
  if j == nil or j.kind != JObject or not j.hasKey("url") or j["url"].kind != JString:
    return (Sink(), "{\"url\": \"stdout:\" | \"file:NAME\" | \"syslog+udp://host:514\" | \"syslog+tcp://host:514\" | \"syslog+tls://host:6514\" | \"https://...\"} is required")
  for k, _ in j.pairs:
    if k notin knownFields: return (Sink(), "unknown field " & k & " (" & @knownFields.join(", ") & ")")
  let url = j["url"].getStr.strip
  let kind = sinkKind(url)
  if url.len > 300 or kind.len == 0: return (Sink(), "url is stdout:, file:NAME, syslog+udp://host:port, syslog+tcp://host:port, syslog+tls://host:port, http:// or https://")
  var s = Sink(name: name, url: url, enabled: not (j.hasKey("enabled") and j["enabled"].kind == JBool and not j["enabled"].getBool))
  proc has(k: string): bool = j.hasKey(k)
  proc onlyFor(k: string; kinds: openArray[string]): string =
    if j.hasKey(k) and kind notin kinds: k & " is not a setting of a sink of this kind (it is for " & @kinds.join(", ") & ")" else: ""
  for (k, kinds) in [("token_env", @["http"]), ("format", @["syslog-udp", "syslog-tcp", "syslog-tls"]), ("framing", @["syslog-tcp"]), ("max_bytes", @["syslog-udp"]),
                     ("server_name", @["syslog-tls"]), ("ca_file", @["syslog-tls"]), ("cert_file", @["syslog-tls"]), ("key_file", @["syslog-tls"]), ("max_size", @["file"]), ("keep", @["file"])]:
    let why = onlyFor(k, kinds)
    if why.len > 0: return (Sink(), why)
  proc text(k: string): string = (if j.hasKey(k) and j[k].kind == JString: j[k].getStr else: "")
  for k in ["token_env", "format", "framing", "server_name", "ca_file", "cert_file", "key_file"]:
    if has(k) and j[k].kind != JString: return (Sink(), k & " is a text")
  case kind
  of "stdout": discard
  of "file":
    let n = s.fileNameOf
    if not validFileName(n): return (Sink(), "a file sink is file:NAME, a name of letters, digits, . _ - (at most " & $maxNameBytes & ", not starting with a dot): it is written in the directory the shard sets, never at a path")
    if fileDir().len == 0: return (Sink(), "the shard has no directory for file sinks: set " & fileDirEnv & " on the core (a volume of the chart)")
    s.fileMaxBytes = defaultFileBytes
    s.fileKeep = defaultKeep
    if has("max_size"):
      if j["max_size"].kind != JInt or j["max_size"].getBiggestInt < minFileBytes or j["max_size"].getBiggestInt > maxFileBytes: return (Sink(), "max_size is a number of bytes from " & $minFileBytes & " to " & $maxFileBytes)
      s.fileMaxBytes = j["max_size"].getBiggestInt
    if has("keep"):
      if j["keep"].kind != JInt or j["keep"].getInt < 1 or j["keep"].getInt > maxKeep: return (Sink(), "keep is the number of turned files to keep, 1 to " & $maxKeep)
      s.fileKeep = j["keep"].getInt
  of "syslog-udp", "syslog-tcp", "syslog-tls":
    let hp = hostPort(url)
    if hp.host.len == 0 or hp.port < 1 or hp.port > 65535: return (Sink(), "a syslog url needs a host and a port: syslog+udp://host:514")
    s.format = text("format")
    if s.format.len == 0: s.format = "rfc5424"
    if s.format notin ["rfc5424", "rfc3164"]: return (Sink(), "format is rfc5424 or rfc3164 (rfc3164 is what Wazuh's syslog listener is known to read)")
    if kind == "syslog-tls":
      if s.format != "rfc5424": return (Sink(), "a TLS sink sends RFC 5424 (RFC 5425)")
      s.serverName = text("server_name")
      if s.serverName.len > 253 or s.serverName.contains({' ', '/', '\n'}): return (Sink(), "server_name is a host name or an address")
      for (k, v) in [("ca_file", text("ca_file")), ("cert_file", text("cert_file")), ("key_file", text("key_file"))]:
        if v.len > 0:
          if not validFileName(v): return (Sink(), k & " is the name of a file in the directory the shard sets for certificates (" & tlsDirEnv & "), not a path")
          if tlsDir().len == 0: return (Sink(), "the shard has no directory for certificates: set " & tlsDirEnv & " on the core (a Secret of the chart)")
      s.caFile = text("ca_file"); s.certFile = text("cert_file"); s.keyFile = text("key_file")
      if (s.certFile.len > 0) != (s.keyFile.len > 0): return (Sink(), "cert_file and key_file go together (a client certificate)")
    if kind == "syslog-tcp":
      s.framing = text("framing")
      if s.framing.len == 0: s.framing = "octet"
      if s.framing notin ["octet", "newline"]: return (Sink(), "framing is octet (RFC 6587 octet counting) or newline (a message to a line)")
    if kind == "syslog-tls": s.framing = "octet"
    if kind == "syslog-udp":
      s.maxBytes = defaultDatagram
      if has("max_bytes"):
        if j["max_bytes"].kind != JInt or j["max_bytes"].getInt < minDatagram or j["max_bytes"].getInt > maxDatagram: return (Sink(), "max_bytes is the size of a datagram, " & $minDatagram & " to " & $maxDatagram)
        s.maxBytes = j["max_bytes"].getInt
  of "http":
    s.tokenEnv = text("token_env")
    if s.tokenEnv.len > 0:
      if not s.tokenEnv.startsWith(tokenEnvPrefix) or s.tokenEnv.len > 60: return (Sink(), "token_env is the name of an environment variable of the core that begins " & tokenEnvPrefix)
      for ch in s.tokenEnv:
        if ch notin {'A' .. 'Z', '0' .. '9', '_'}: return (Sink(), "token_env is the name of an environment variable of the core that begins " & tokenEnvPrefix)
  else: discard
  (s, "")

func optionsJson*(s: Sink): JsonNode =
  ## what is kept in the column `options` (the kind and the address are in `url`)
  result = newJObject()
  case sinkKind(s.url)
  of "syslog-udp": result["format"] = %s.format; result["max_bytes"] = %s.maxBytes
  of "syslog-tcp": result["format"] = %s.format; result["framing"] = %s.framing
  of "syslog-tls":
    result["format"] = %s.format
    for (k, v) in [("server_name", s.serverName), ("ca_file", s.caFile), ("cert_file", s.certFile), ("key_file", s.keyFile)]:
      if v.len > 0: result[k] = %v
  of "file": result["max_size"] = %s.fileMaxBytes; result["keep"] = %s.fileKeep
  else: discard

proc withOptions(s: Sink; o: JsonNode): Sink =
  result = s
  if o == nil or o.kind != JObject: return
  result.format = o{"format"}.getStr
  result.framing = o{"framing"}.getStr
  result.maxBytes = o{"max_bytes"}.getInt
  result.serverName = o{"server_name"}.getStr
  result.caFile = o{"ca_file"}.getStr
  result.certFile = o{"cert_file"}.getStr
  result.keyFile = o{"key_file"}.getStr
  result.fileMaxBytes = o{"max_size"}.getBiggestInt
  result.fileKeep = o{"keep"}.getInt

proc putSink*(c: var RqClient; s: Sink; fromStart: bool) =
  ## a new sink starts at the newest event (`fromStart` false) or at the oldest the outbox still holds (true); a sink that exists keeps its cursor
  let top = c.query(%*[["SELECT COALESCE(max(id), 0) FROM outbox WHERE topic = 'audit_export'"]])["results"][0]{"values"}[0][0].getBiggestInt
  discard c.execute(%*[["INSERT INTO audit_sinks (name, url, token_env, enabled, cursor, options) VALUES (?, ?, ?, ?, ?, ?) " &
    "ON CONFLICT(name) DO UPDATE SET url = excluded.url, token_env = excluded.token_env, enabled = excluded.enabled, options = excluded.options",
    s.name, s.url, s.tokenEnv, (if s.enabled: 1 else: 0), (if fromStart: 0'i64 else: top), $s.optionsJson]])

proc deleteSink*(c: var RqClient; name: string): bool =
  c.execute(%*[["DELETE FROM audit_sinks WHERE name = ?", name]])["results"][0]{"rows_affected"}.getInt > 0

proc listSinks*(c: var RqClient): seq[Sink] =
  let v = c.query(%*[["SELECT name, url, token_env, enabled, cursor, last_ok_at, last_error, options FROM audit_sinks ORDER BY name"]])["results"][0]{"values"}
  if v != nil:
    for r in v:
      let o = try: parseJson(r[7].getStr) except CatchableError: newJObject()
      result.add Sink(name: r[0].getStr, url: r[1].getStr, tokenEnv: r[2].getStr, enabled: r[3].getInt > 0, cursor: r[4].getBiggestInt, lastOkAt: r[5].getBiggestInt div 1000,
                      lastError: r[6].getStr).withOptions(o)

func view*(s: Sink): JsonNode =
  result = %*{"name": s.name, "url": s.url, "kind": sinkKind(s.url), "enabled": s.enabled, "cursor": s.cursor, "last_ok_at": s.lastOkAt}
  if s.tokenEnv.len > 0: result["token_env"] = %s.tokenEnv
  if s.lastError.len > 0: result["last_error"] = %s.lastError
  let o = s.optionsJson
  for k, v in o.pairs: result[k] = v
  if sinkKind(s.url) == "syslog-udp": result["warning"] = %udpWarning

proc eventsAfter*(c: var RqClient; after: int64; limit: int): seq[Event] =
  ## the events of the audit itself after a `seq` (the call that fetches them, `GET /api/v1/audit/export`)
  let v = c.query(%*[["SELECT seq, at / 1000, actor, action, resource, outcome, detail, before <> '' OR after <> '' FROM audit_events WHERE seq > ? ORDER BY seq LIMIT ?", after, max(1, min(limit, maxBatch))]])["results"][0]{"values"}
  if v == nil: return
  for r in v:
    result.add Event(id: r[0].getBiggestInt, at: r[1].getBiggestInt, severity: severityOf(r[5].getStr),
                     json: eventJson(r[0].getBiggestInt, r[1].getBiggestInt, r[2].getStr, r[3].getStr, r[4].getStr, r[5].getStr, r[6].getStr, r[7].getInt > 0))

proc outboxAfter*(c: var RqClient; cursor: int64; limit: int): seq[Event] =
  ## the rows of the topic `audit_export` after the cursor of a sink, in order: what a sink is sent
  let v = c.query(%*[["SELECT id, payload FROM outbox WHERE topic = 'audit_export' AND id > ? ORDER BY id LIMIT ?", cursor, max(1, min(limit, maxBatch))]])["results"][0]{"values"}
  if v == nil: return
  for r in v:
    let j = try: parseJson(r[1].getStr) except CatchableError: continue         # the column holds valid JSON (a CHECK): a row that is not an object is skipped, not sent
    if j.kind != JObject: continue
    result.add Event(id: r[0].getBiggestInt, at: j{"at"}.getBiggestInt, json: r[1].getStr, severity: severityOf(j{"outcome"}.getStr))

func ndjson*(events: seq[Event]): string =
  for e in events: result.add e.json & "\n"

proc exportLines*(c: var RqClient; after: int64; limit: int): string = ndjson(c.eventsAfter(after, limit))

proc syslogLine*(e: Event; host: string): string =
  ## RFC 3164 (`core/auditsyslog.nim`), as the first version of the export sent it
  rfc3164(e, host)

proc setTimeouts(sock: Socket; ms: int) =
  ## a receiver that takes the connection and then says nothing must not hold the loop of the beats for ever: a read and a write give up after `ms`
  var tv = Timeval(tv_sec: Time(ms div 1000), tv_usec: Suseconds((ms mod 1000) * 1000))
  discard setsockopt(sock.getFd, SOL_SOCKET, SO_RCVTIMEO, addr tv, SockLen(sizeof tv))
  discard setsockopt(sock.getFd, SOL_SOCKET, SO_SNDTIMEO, addr tv, SockLen(sizeof tv))

proc messages(s: Sink; events: seq[Event]; host: string): seq[string] =
  ## the lines of syslog of these events, as the sink is set (a datagram is cut to `maxBytes`)
  let limit = if sinkKind(s.url) == "syslog-udp": s.maxBytes else: 0
  for e in events: result.add (if s.format == "rfc3164": rfc3164(e, host, limit) else: rfc5424(e, host, limit))

func framed(s: Sink; msgs: seq[string]): string =
  for m in msgs: result.add (if s.framing == "newline": m & "\n" else: octetFrame(m))

proc sendUdp(s: Sink; msgs: seq[string]): string =
  let hp = hostPort(s.url)
  try:
    let sock = newSocket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    defer: sock.close()
    for m in msgs: sock.sendTo(hp.host, Port(hp.port), m)
    ""
  except CatchableError as e:
    e.msg

proc sendTcp(s: Sink; payload: string): string =
  let hp = hostPort(s.url)
  try:
    let sock = newSocket()
    defer: sock.close()
    sock.connect(hp.host, Port(hp.port), sinkTimeoutMs)
    sock.setTimeouts(sinkTimeoutMs)
    sock.send(payload)
    ""
  except CatchableError as e:
    e.msg

proc sendTls(s: Sink; payload: string): string =
  ## RFC 5425: TLS, the certificate of the receiver checked against the CA (the files of the shard when none is named) and against the name (`server_name`, else the host of the address)
  let hp = hostPort(s.url)
  try:
    let dir = tlsDir()
    func inDir(n: string): string = (if n.len > 0: dir / n else: "")
    for n in [s.caFile, s.certFile, s.keyFile]:
      if n.len > 0 and not fileExists(inDir(n)): return "the file " & n & " is not in the directory " & tlsDirEnv & " (" & dir & ")"
    let tls = newTlsContext(verifyMode = CVerifyPeer, certFile = inDir(s.certFile), keyFile = inDir(s.keyFile), caFile = inDir(s.caFile))         # before the socket: it must outlive it
    let sock = newSocket()
    defer: sock.close()
    sock.connect(hp.host, Port(hp.port), sinkTimeoutMs)
    sock.setTimeouts(sinkTimeoutMs)
    wrapConnectedSocket(tls.sslContext, sock, handshakeAsClient, (if s.serverName.len > 0: s.serverName else: hp.host))
    sock.send(payload)
    ""
  except CatchableError as e:
    e.msg

proc sendHttp(url, token: string; body: string): string =
  try:
    let client = newHttpClient(timeout = sinkTimeoutMs, headers = newHttpHeaders({"Content-Type": "application/x-ndjson", "User-Agent": "cinim-core"}))
    defer: client.close()
    if token.len > 0: client.headers["Authorization"] = "Bearer " & token
    let r = client.post(url, body)
    if r.code.int in 200 .. 299: "" else: "the receiver answered " & $r.code.int
  except CatchableError as e:
    e.msg

proc writeStdout(events: seq[Event]): string =
  try:
    for e in events: auditStdout.write e.json & "\n"
    auditStdout.flushFile()
    ""
  except CatchableError as e:
    e.msg

proc writeFile(s: Sink; events: seq[Event]): string =
  try:
    var lines: seq[string]
    for e in events: lines.add e.json
    appendLines(fileDir(), s.fileNameOf, lines, s.fileMaxBytes, s.fileKeep)
    ""
  except CatchableError as e:
    e.msg

proc sendTo*(s: Sink; events: seq[Event]; host: string): string =
  ## One batch to one sink; "" when the receiver took it (for UDP: when it was sent; for `stdout` and `file`: when it was written), else why not
  case sinkKind(s.url)
  of "stdout": writeStdout(events)
  of "file": writeFile(s, events)
  of "http": sendHttp(s.url, (if s.tokenEnv.len > 0: getEnv(s.tokenEnv) else: ""), ndjson(events))
  of "syslog-udp": sendUdp(s, s.messages(events, host))
  of "syslog-tcp": sendTcp(s, s.framed(s.messages(events, host)))
  of "syslog-tls": sendTls(s, s.framed(s.messages(events, host)))
  else: "this kind of sink is not known: " & s.url

proc deliverAudit*(rqliteUrl: string; now: int64): int =
  ## One look: each enabled sink is given the events newer than its cursor (at most 500 at a time), and its cursor moves when the receiver took them. Returns how many events were delivered.
  var c = newRq(rqliteUrl)
  let host = block:
    let h = getEnv("HOSTNAME")
    if h.len > 0: h else: "cinim-core"
  for s in c.listSinks():
    if not s.enabled: continue
    let events = c.outboxAfter(s.cursor, maxBatch)
    if events.len == 0: continue
    let err = s.sendTo(events, host)
    if err.len == 0:
      discard c.execute(%*[["UPDATE audit_sinks SET cursor = ?, last_ok_at = ?, last_error = '' WHERE name = ?", events[^1].id, now * 1000, s.name]])
      result += events.len
    else:
      discard c.execute(%*[["UPDATE audit_sinks SET last_error = ? WHERE name = ?", err[0 ..< min(err.len, 200)], s.name]])
      stderr.writeLine "core: the audit sink " & s.name & " did not take the events: " & err
