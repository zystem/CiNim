## The shim's side of its channels to the core over gRPC (nim-grpc) with mutual TLS. The shape is that of a ZeroMQ REQ socket, which the shim used before, so that the code of the shim changed little: `dialCore` (lazy: nothing happens until the first request), `exchange` (one request, one answer, `avail` false when the core
## did not answer in time, as `waitForReceive` said), `close`. The messages are the same protobuf bytes, the method is the name of the channel.
##
## Keys: `<certs>/tls/ca.pem` (what the core's certificate must chain to), `<certs>/tls/client.pem` and `client.key` (the shared identity of the shims, as `curve/client.*` was). The core's
## certificate is checked against the fixed name `cinim-core`, not against the address the shim dials, so one certificate serves every namespace. The core needs the CA to check the shims
## and `tls/core.pem`, `tls/core.key` (`tools/grpc/gen_tls.sh` makes the set).
##
## nim-grpc's `dial` connects at once; its `connectTimeoutMs` bounds the TCP connect (a core behind a rule that drops packets would otherwise hold the shim for the system's timeout, minutes).
## Resolving the name is not covered by it.
import std/[os, locks, tables, times, atomics]
import nimgrpc

const
  coreServerName* = "cinim-core"
  logIngestMethod* = "/cicd.LogIngest/Send"
  stepReportMethod* = "/cicd.StepReport/Report"
  statusMethod* = "/cicd.Status/Report"
  artifactMethod* = "/cicd.ArtifactIngest/Call"
  connectTimeoutMs = 5000

var handlerErrors*: Atomic[int]
  ## how many handlers of the servers of this process failed with an exception that is not a GrpcError (counted by `logHandlerError`)

proc handlerErrorLine*(path: string; e: ref CatchableError): string =
  ## the line for the log of the process: the method, the kind of the exception and its text, on one line and not longer than 300 characters of the text (the text may hold what the handler was working with:
  ## a query, a path; it belongs in the log of the operator and nowhere else: the client is told only "internal error", nimgrpc 0.5.0)
  var msg = if e.isNil: "" else: e.msg
  for i in 0 ..< msg.len:
    if msg[i] in {'\n', '\r'}: msg[i] = ' '
  if msg.len > 300: msg = msg[0 ..< 300] & "..."
  "grpc: handler " & path & " failed: " & (if e.isNil: "nil" else: $e.name) & ": " & msg

proc logHandlerError*(path: string; e: ref CatchableError) {.nimcall, gcsafe, raises: [].} =
  ## the `setErrorHook` of every gRPC server of the platform (the channels of the shims, the push channel): without a hook nimgrpc 0.5.0 writes nothing anywhere about an exception of a handler. It runs on the worker thread of the call.
  handlerErrors.atomicInc
  {.cast(gcsafe).}:
    try:
      stderr.writeLine handlerErrorLine(path, e)
      stderr.flushFile()
    except CatchableError: discard

type
  CoreChannel* = ref object
    host: string
    port: int
    certs: string
    ch: GrpcChannel
    open: bool

proc parseTarget*(address: string): tuple[host: string, port: int] =
  ## `tcp://host:port`, `grpc://host:port` or `host:port`
  var a = address
  for prefix in ["tcp://", "grpc://"]:
    if a.len > prefix.len and a[0 ..< prefix.len] == prefix: a = a[prefix.len .. ^1]
  var i = a.len - 1
  while i >= 0 and a[i] != ':': dec i
  if i < 1 or i == a.len - 1: raise newException(ValueError, "an address of the core is host:port")
  var port = 0
  for ch in a[i + 1 .. ^1]:
    if ch notin {'0' .. '9'}: raise newException(ValueError, "the port of the core is a number")
    port = port * 10 + (ord(ch) - ord('0'))
  if port < 1 or port > 65535: raise newException(ValueError, "the port of the core is 1 to 65535")
  (a[0 ..< i], port)

proc dialCore*(address, certs: string): CoreChannel =
  let (host, port) = parseTarget(address)
  CoreChannel(host: host, port: port, certs: certs)

proc drop(c: CoreChannel) =
  if c.open:
    try: c.ch.close() except CatchableError: discard
    c.open = false

proc close*(c: CoreChannel) = c.drop()

var
  configLock: Lock
  configs {.guard: configLock.}: Table[string, tuple[stamp: string, tls: TlsConfig]]
initLock(configLock)

proc clientKeysStamp*(certs: string): string =
  ## when the client's files were last written and how long they are: it changes when cert-manager (or a person) puts a renewed pair there; a mounted Secret is replaced as a whole, so the time of the
  ## file that the link points to is a new one. "" for a file that is not there.
  for name in ["ca.pem", "client.pem", "client.key"]:
    try:
      let i = getFileInfo(certs / "tls" / name)
      result.add $i.lastWriteTime.toUnix & "." & $i.lastWriteTime.nanosecond & ":" & $i.size & ";"
    except OSError: result.add "-;"

proc clientTls*(certs: string): TlsConfig =
  ## One TLS configuration per directory of keys for the whole process, not one per channel: nim-grpc keeps the TLS session of the last connection in the configuration and resumes it (for ten minutes) on
  ## the next connection with the same configuration and server name, which skips the public-key work of the handshake. A channel made for each report or secrets request would otherwise start from scratch.
  ## The keys are `<certs>/tls/{ca.pem,client.pem,client.key}`; an unreadable one is an IOError.
  ## **What is returned is an object of its own (`share`) over that one configuration, never the object that is kept here.** A Nim `ref` must not be copied between threads (ORC counts references without
  ## atomics): the one object that every thread copied had its count drift, was freed while a handshake still read its trust anchors, and the soak (NFR-013) died with SIGSEGV in BearSSL within minutes. The
  ## configuration itself is counted by nim-grpc with atomic operations and a connection holds a count of its own; the object returned here is used by the caller's connection alone.
  ## Made again when the files have changed since it was made (`clientKeysStamp`): a process that lives for months and connects again now and then (a controller, a conductor) takes up a renewed pair at
  ## its next connection. A connection that is up keeps what it was made with, which is good until the old certificate ends.
  {.cast(gcsafe).}:
    withLock configLock:
      let stamp = clientKeysStamp(certs)
      if certs notin configs or configs[certs].stamp != stamp:
        # the files are read before the entry is built: when one cannot be read inside the building of it, what the compiler had made of the entry so far is lost (NFR-013)
        let config = tlsClientConfig(readFile(certs / "tls" / "ca.pem"), readFile(certs / "tls" / "client.pem"), readFile(certs / "tls" / "client.key"))
        configs[certs] = (stamp, config)
      result = configs[certs].tls.share

proc serverTls*(certs: string): TlsConfig =
  ## the core's side of the mutual TLS: its certificate, and the CA the clients' certificates must chain to (`<certs>/tls/{core.pem,core.key,ca.pem}`)
  tlsServerConfig(readFile(certs / "tls" / "core.pem"), readFile(certs / "tls" / "core.key"), clientCaPem = readFile(certs / "tls" / "ca.pem"))

proc connectNow(c: CoreChannel; tls: TlsConfig) =
  c.ch = dial(c.host, c.port, tls, serverName = coreServerName, connectTimeoutMs = connectTimeoutMs)
  c.open = true

proc toBytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0: copyMem(addr result[0], unsafeAddr s[0], s.len)

proc toStr(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0: copyMem(addr result[0], unsafeAddr b[0], b.len)

proc exchange*(c: CoreChannel; meth, request: string; timeoutMs: int): tuple[avail: bool, body: string] =
  ## One request and its answer. `avail` false: the core did not answer within `timeoutMs` or could not be reached; the channel is dropped and made again by the next call. A key that cannot be read is raised, as it was by `connectReq`.
  if not c.open:
    let tls = clientTls(c.certs)         # at every connection: the files may have been renewed since the channel was made; the object is this connection's own (see `clientTls`); outside the `try`, so that a key that cannot be read is raised
    try: c.connectNow(tls)
    except CatchableError: return (false, "")
  try:
    let r = c.ch.unaryCall(meth, toBytes(request), timeoutMs = timeoutMs)
    result = (true, toStr(r.message))
  except GrpcError as e:
    c.drop()
    if e.code in {scUnavailable, scDeadlineExceeded, scCancelled}: result = (false, "")
    else: raise
