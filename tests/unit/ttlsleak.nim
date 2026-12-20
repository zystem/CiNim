## NFR-013: what talks TLS through std/net frees the context it makes. A `SslContext` of Nim has no destructor: one that is only dropped stays, 17 KB of OpenSSL's memory each. The core made one for every request
## to the Kubernetes API (two every 15 s to look at a controller, two dozen every 300 s to reconcile an organisation) and grew by 13.5 MiB an hour doing nothing (found 2026-11-29).
## The three places that make one are asked here many times; what the process keeps must not grow with the number of calls.
import std/[unittest, os, osproc, net, strutils]
import ../../src/core/[kubeapi, transitclient]
import ../../src/common/[ldapclient, tlsctx, rqlite]
from kubeclient import nil

const
  calls = 400
  allowedKiB = 2048          ## a context that stays is 17 KB: 400 of them are 6.8 MiB, without the client's certificate

proc anonKiB(): int =
  for line in lines("/proc/self/status"):
    if line.startsWith("RssAnon:"): return line.splitWhitespace()[1].parseInt

template keptKiB(body: untyped): int =
  ## what stays after `calls` runs of `body`, after a few runs that fill what is filled once
  block:
    for i in 0 ..< 50: body
    GC_fullCollect()
    let before = anonKiB()
    for i in 0 ..< calls: body
    GC_fullCollect()
    anonKiB() - before

let dir = getTempDir() / ("ttlsleak-" & $getCurrentProcessId())
createDir dir
doAssert execCmd("sh " & quoteShell(getCurrentDir() / "tools" / "grpc" / "gen_tls.sh") & " " & quoteShell(dir) & " 2 >/dev/null") == 0
let tls = dir / "tls"
writeFile(dir / "token", "a-token\n")

# a server that does the TLS handshake of a directory and waits for the client to go: the connection of openLdap succeeds, and `close` is the way out of it
var
  listener = newSocket()
  server: Thread[tuple[cert, key: string]]
listener.bindAddr(Port(0), "127.0.0.1")
listener.listen()
let ldapPort = listener.getLocalAddr()[1].int

proc serve(a: tuple[cert, key: string]) {.thread.} =
  {.cast(gcsafe).}:
    let ctx = newContext(verifyMode = CVerifyNone, certFile = a.cert, keyFile = a.key)
    while true:
      var client: Socket
      try: listener.accept(client)
      except OSError: break
      try:
        ctx.wrapConnectedSocket(client, handshakeAsServer)
        var buf = newString(64)
        while client.recv(addr buf[0], buf.len) > 0: discard
      except CatchableError: discard
      try: client.close() except CatchableError: discard

createThread(server, serve, (tls / "core.pem", tls / "core.key"))

template checkKept(kept: int) =
  ## The memory of the process says nothing under a sanitizer (it keeps what is freed): there the calls are made all the same, so that a context destroyed too early shows, and the line says
  ## that the measure was not taken; the run without a sanitizer takes it.
  checkpoint $kept & " KiB kept"
  when defined(cinimSanitized): echo "    memory not measured under a sanitizer (", kept, " KiB): the run without one measures it"
  else: check kept < allowedKiB

suite "NFR-013 a TLS context does not outlive what it was made for":
  test "NFR-013 a TlsContext that is only dropped keeps nothing: the compiler destroys it":
    var made = 0
    let kept = keptKiB:
      let t = newTlsContext(caFile = tls / "ca.pem")
      if not t.sslContext.isNil: inc made
    check made == calls + 50
    checkKept(kept)

  test "NFR-013 a request to the Kubernetes API, one that fails to connect among them, keeps nothing":
    let kube = inClusterAt("127.0.0.1", "1", dir / "token", tls / "ca.pem")
    var failed = 0
    let kept = keptKiB:
      if kube.getObject("Namespace", "", "x").error.len > 0: inc failed
    check failed == calls + 50                    # nothing listens on port 1: every call made its client and its context, and failed
    checkKept(kept)

  test "NFR-013 a client of the Kubernetes API that is made and dropped takes its TLS context with it (kubeclient 0.2.1 and later)":
    ## The clients are made once in a process, but a thread that starts again makes its own: 0.2.0 kept the context of every client for ever (the platform had a transport of
    ## its own until 0.2.1). The library counts the contexts of its transports, so this holds under a sanitizer too.
    let before = kubeclient.tlsContextsInUse()
    var failed = 0
    let kept = keptKiB:
      let kube = inClusterAt("127.0.0.1", "1", dir / "token", tls / "ca.pem")
      if kube.getObject("Namespace", "", "x").error.len > 0: inc failed
    check failed == calls + 50
    check kubeclient.tlsContextsInUse() == before
    checkKept(kept)

  test "NFR-013 a call of the key service over mutual TLS keeps nothing":
    let cfg = TransitConfig(url: "https://127.0.0.1:1", keyName: "k", ca: tls / "ca.pem", cert: tls / "client.pem", key: tls / "client.key", timeoutMs: 1000)
    var failed = 0
    let kept = keptKiB:
      if not transitInfo(cfg).ok: inc failed
    check failed == calls + 50
    checkKept(kept)

  test "NFR-013 a connection to a directory over ldaps keeps nothing once it is closed":
    let settings = LdapSettings(url: "ldaps://127.0.0.1:" & $ldapPort, insecureTls: true, timeoutMs: 5000)
    var connected = 0
    let kept = keptKiB:
      let c = openLdap(settings)
      inc connected
      c.close()
    check connected == calls + 50
    checkKept(kept)

proc makeClient(n: int) {.thread.} =
  defer: GC_fullCollect()               # NFR-013: a thread gives back what ORC keeps for it
  var c = newRq("http://127.0.0.1:1")     # nothing listens there: no call is made, only the client exists
  discard c

suite "NFR-013 a client of rqlite over http needs no TLS context (docs/database.md 12.4, step M9: found by AddressSanitizer)":
  test "NFR-013 a thread that makes a client of rqlite and ends keeps nothing: std/httpclient made a default context with the whole store of certificates (about 3 MiB) for each thread, and nothing freed it":
    ## `newHttpClient` takes `sslContext = getDefaultSSL()` as a default: one context for each thread that makes a client, with the certificates of the system loaded, even for an address of http.
    ## A thread that ended left it (LeakSanitizer: 968 certificates in the indirect leaks of trqleader). Thirty threads that end are 90 MiB when it is kept.
    var t: Thread[int]
    for i in 0 ..< 5:                                     # what is filled once
      createThread(t, makeClient, i)
      joinThread(t)
    GC_fullCollect()
    let before = anonKiB()
    for i in 0 ..< 30:
      createThread(t, makeClient, i)
      joinThread(t)
    GC_fullCollect()
    checkKept(anonKiB() - before)

removeDir dir
quit(programResult)          # the server thread is in `accept`: the process ends without waiting for it
