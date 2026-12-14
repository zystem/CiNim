## The hsmgate service refuses a TLS handshake in which the client offers no ALPN protocol (hsmgate PR 167; the client sees `internal error`). The Transit client of the core is
## std/httpclient over OpenSSL, which offers none unless the context says so (checked 2026-12-14 with a ClientHello read from a listener). These tests read the ClientHello that a client really
## sends, from a listener that takes the first bytes and closes: the extension 16 of RFC 7301 has to be there, with `http/1.1`, for the Transit client, and has to be absent from a context that
## was not asked for it (the LDAP and the other clients of the core are not HTTP).
import std/[unittest, net, os, strutils, nativesockets, posix]
import common/tlsctx
import core/transitclient
import ../support/freeport

proc u16(d: string; p: int): int = (ord(d[p]) shl 8) or ord(d[p + 1])

proc helloExtensions(d: string): tuple[ok: bool, alpn: seq[string], types: seq[int]] =
  ## the extensions of a TLS ClientHello that begins at the start of `d` (a TLS record), and the protocol names of its ALPN extension
  if d.len < 48 or d[0] != '\x16': return
  var p = 5 + 4 + 2 + 32                               # record header, handshake header, version, random
  p += 1 + ord(d[p])                                   # session id
  p += 2 + u16(d, p)                                   # cipher suites
  p += 1 + ord(d[p])                                   # compression methods
  if p + 2 > d.len: return
  let ends = p + 2 + u16(d, p)
  p += 2
  var alpn: seq[string]
  var types: seq[int]
  while p + 4 <= ends and ends <= d.len:
    let t = u16(d, p)
    let l = u16(d, p + 2)
    types.add t
    if t == 16:
      var q = p + 4 + 2                                # the extension header, the length of the list
      while q < p + 4 + l:
        let n = ord(d[q])
        alpn.add d[q + 1 ..< q + 1 + n]
        q += 1 + n
    p += 4 + l
  (true, alpn, types)

proc listen(port: int): Socket =
  doAssert port < 32768, "a port that a test chooses is below the range of the kernel (ip_local_port_range)"
  requireFreePort(port, "talpn")
  result = newSocket()
  result.setSockOpt(OptReuseAddr, true)
  result.bindAddr(Port(port), "127.0.0.1")
  result.listen()

proc firstBytes(server: Socket): string =
  ## what the first client to connect sends before it waits for an answer; the connection is closed then, so the client's handshake fails
  var client: Socket
  server.accept(client)
  defer: client.close()
  var buf = newString(4096)
  # recv(pointer, size) of std/net waits for all `size` bytes, whatever is there (CLAUDE.md, checked again here: it never returned): wait until something came, then take what there is with the system call
  var ready = @[client.getFd]
  if selectRead(ready, 5000) <= 0: return ""
  let n = posix.recv(client.getFd, addr buf[0], buf.len, 0)
  buf[0 ..< max(n, 0)]

var worker: Thread[tuple[port: int, alpn: bool]]
var transitWorker: Thread[int]

proc plainClient(a: tuple[port: int, alpn: bool]) {.thread.} =
  ## a context of the core's own (`newTlsContext`), with or without the list, connecting once
  try:
    let ctx = if a.alpn: newTlsContext(verifyMode = CVerifyNone, alpn = ["http/1.1"]) else: newTlsContext(verifyMode = CVerifyNone)
    var s = newSocket()
    s.connect("127.0.0.1", Port(a.port))
    wrapConnectedSocket(ctx.sslContext, s, handshakeAsClient, "")
  except CatchableError:
    discard                                           # the listener closes the connection: the handshake cannot end

proc askTransit(port: int) {.thread.} =
  ## the real Transit client of the core, asking a key service at an https address
  discard transitInfo(TransitConfig(url: "https://127.0.0.1:" & $port, keyName: "k", timeoutMs: 3000))

let base = 31300 + getCurrentProcessId() mod 300 * 2                 # below 32768 with room for the second

suite "hsmgate PR 167 the client offers an ALPN protocol":
  test "NFR-009 a context that is asked for ALPN sends the extension with http/1.1, and one that is not sends none":
    let withList = listen(base)
    createThread(worker, plainClient, (base, true))
    let a = helloExtensions(firstBytes(withList))
    joinThread(worker)
    withList.close()
    check a.ok and a.alpn == @["http/1.1"]
    let without = listen(base)
    createThread(worker, plainClient, (base, false))
    let b = helloExtensions(firstBytes(without))
    joinThread(worker)
    without.close()
    check b.ok and b.alpn.len == 0 and 16 notin b.types
    check b.types.len > 3                                             # the hello was read: it has other extensions (the server name, the groups...), so "none" is not a short read
  test "NFR-009 the Transit client of the core offers http/1.1 in its handshake":
    let server = listen(base + 1)
    createThread(transitWorker, askTransit, base + 1)
    let h = helloExtensions(firstBytes(server))
    joinThread(transitWorker)
    server.close()
    check h.ok and h.alpn == @["http/1.1"]
  test "NFR-009 a protocol name that cannot be written in the wire form is refused, and the context is not left behind":
    expect ValueError: discard newTlsContext(verifyMode = CVerifyNone, alpn = [""])
    expect ValueError: discard newTlsContext(verifyMode = CVerifyNone, alpn = ["x".repeat(256)])
