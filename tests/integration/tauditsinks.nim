## D-97, docs/database.md 12.4 (step M5a), AUD-005: every kind of audit sink, against a real rqlite (a cluster of two nodes: CINIM_RQLITE_URL) and receivers that the test runs: standard output, a file that is
## turned over, RFC 5424 over TCP (octet counting and a line to a message), over UDP (a datagram that is cut) and over TLS with certificates made by tests/support/tlspki.nim (a good one, one for another name,
## an expired one, one of a CA nobody trusts, and a client certificate). What a receiver got is read with the parser of tests/support/syslogparse.nim: fields, not substrings.
import std/[unittest, json, os, strutils, net, locks, times, sequtils]
import std/openssl
import common/[rqlite, tlsctx]
import core/[schema, audit, auditexport]
import ../support/[freeport, syslogparse, tlspki]

const
  tcpPort = 24891          # RFC 5424, octet counting
  lineTcpPort = 24892      # RFC 5424, a message to a line
  udpPort = 24893
  tlsGood = 24894          # a good certificate; asks for a client certificate
  tlsOtherName = 24895     # a certificate for another name
  tlsExpired = 24896
  tlsStranger = 24897      # a certificate of a CA that is not trusted
requireFreePorts("tauditsinks", [tcpPort, lineTcpPort, tlsGood, tlsOtherName, tlsExpired, tlsStranger])
requireFreePort(udpPort, "tauditsinks", udp = true)

let url = getEnv("CINIM_RQLITE_URL")
let pkiDir = getTempDir() / ("cinim-auditsinks-" & $getCurrentProcessId())
let made = makePki(pkiDir)

var
  lock: Lock
  tcpData, lineData: string
  datagrams: seq[string]
  tlsData: array[4, string]            ## by port - tlsGood
  tlsPeerCert: array[4, int]           ## how many connections presented a client certificate
  tlsRefused: array[4, int]            ## how many handshakes failed on the server's side
initLock lock

proc collect(cl: Socket; sink: var string) =
  while true:
    var chunk = ""
    try:
      chunk = cl.recv(65536, timeout = 1500)
    except CatchableError: break
    if chunk.len == 0: break
    withLock lock: sink.add chunk

proc tcpServer(port: int) {.thread.} =
  {.cast(gcsafe).}:
    let s = newSocket()
    s.setSockOpt(OptReuseAddr, true)
    s.bindAddr(Port(port), "127.0.0.1")
    s.listen()
    while true:
      var cl: Socket
      s.accept(cl)
      var got = ""
      collect(cl, got)
      withLock lock:
        if port == tcpPort: tcpData.add got else: lineData.add got
      cl.close()

proc udpServer() {.thread.} =
  {.cast(gcsafe).}:
    let s = newSocket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    s.bindAddr(Port(udpPort), "127.0.0.1")
    while true:
      var data = ""
      var host = ""
      var port: Port
      if s.recvFrom(data, 70000, host, port) > 0:
        withLock lock: datagrams.add data

proc tlsServer(port: int) {.thread.} =
  {.cast(gcsafe).}:
    let pki = makePkiPaths(pkiDir)
    let (cert, key) = case port
      of tlsGood: (pki.goodCert, pki.goodKey)
      of tlsOtherName: (pki.otherNameCert, pki.otherNameKey)
      of tlsExpired: (pki.expiredCert, pki.expiredKey)
      else: (pki.strangerCert, pki.strangerKey)
    let ctx = newTlsContext(verifyMode = (if port == tlsGood: CVerifyPeer else: CVerifyNone), certFile = cert, keyFile = key, caFile = (if port == tlsGood: pki.caCert else: ""))
    let s = newSocket()
    s.setSockOpt(OptReuseAddr, true)
    s.bindAddr(Port(port), "127.0.0.1")
    s.listen()
    while true:
      var cl: Socket
      s.accept(cl)
      try:
        wrapConnectedSocket(ctx.sslContext, cl, handshakeAsServer)
        let peer = cl.sslHandle.SSL_get_peer_certificate         # a new reference to the certificate of the client: it is freed here (AddressSanitizer found it kept, step M9)
        if peer != nil:
          X509_free(peer)
          withLock lock: inc tlsPeerCert[port - tlsGood]
        var got = ""
        collect(cl, got)
        withLock lock: tlsData[port - tlsGood].add got
      except CatchableError:
        withLock lock: inc tlsRefused[port - tlsGood]
      cl.close()

var threads: array[8, Thread[int]]
var udpThread: Thread[void]

suite "AUD-005 the sinks of the audit export":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  elif not made.ok:
    echo "  skipped: the certificates could not be made (no openssl)"
  else:
    var c = newRq(url)
    migrate(c)
    createThread(threads[0], tcpServer, tcpPort)
    createThread(threads[1], tcpServer, lineTcpPort)
    createThread(udpThread, udpServer)
    for i, p in [tlsGood, tlsOtherName, tlsExpired, tlsStranger]: createThread(threads[2 + i], tlsServer, p)
    sleep 600
    let sfx = newId()[^6 .. ^1].toLowerAscii
    let t0 = getTime().toUnix()
    let filesDir = getTempDir() / ("cinim-auditfiles-" & $getCurrentProcessId())
    createDir filesDir
    putEnv(fileDirEnv, filesDir)
    putEnv(tlsDirEnv, pkiDir)
    proc clearSinks() = discard c.execute(%*[["DELETE FROM audit_sinks"]])
    proc ev(i: int; detail = "dev") = c.record(t0 + i, "user:ann-" & sfx, "member.set", "bob-" & sfx & "-" & $i, "ok", detail)
    proc sinkNamed(name: string): Sink =
      for s in c.listSinks():
        if s.name == name: return s
    proc put(name: string; j: JsonNode; fromStart = false) =
      let p = parseSink(name, j)
      doAssert p.error.len == 0, p.error
      c.putSink(p.sink, fromStart)
    proc targets(lines: seq[string]): seq[string] =
      for l in lines: result.add parseJson(l)["target"].getStr
    proc mine(targets: seq[string]): seq[string] = targets.filterIt(("-" & sfx & "-") in it)
    proc want(range: Slice[int]): seq[string] = toSeq(range).mapIt("bob-" & sfx & "-" & $it)
    proc snapshot(f: var string): string = withLock lock: result = f

    test "AUD-005 stdout: one line of JSON for an event, once, in order; the cursor moves when the lines are written":
      clearSinks()
      let path = filesDir / "stdout.txt"
      let saved = auditStdout
      auditStdout = open(path, fmWrite)
      try:
        put("o", %*{"url": "stdout:"})
        ev(1); ev(2); ev(3)
        check deliverAudit(url, t0) == 3 and deliverAudit(url, t0 + 1) == 0
      finally:
        auditStdout.close()
        auditStdout = saved
      let lines = readFile(path).splitLines.filterIt(it.len > 0)
      check lines.len == 3 and lines.targets.mine == want(1 .. 3)
      for l in lines: check parseJson(l)["source"].getStr == "cinim" and parseJson(l)["type"].getStr == "audit"
      check sinkNamed("o").lastError == "" and sinkNamed("o").lastOkAt == t0
    test "AUD-005 file: the lines go to the file of the directory, the file is turned over by size, and no event is lost or doubled across a turn over or a restart of the core":
      clearSinks()
      for f in walkFiles(filesDir / "audit.log*"): removeFile f
      put("f", %*{"url": "file:audit.log", "max_size": 1024, "keep": 20})
      for i in 10 .. 14: ev(i, detail = "d".repeat(100))
      check deliverAudit(url, t0 + 2) == 5
      for i in 15 .. 22: ev(i, detail = "d".repeat(100))                      # a second beat, as after a restart: the writer remembers nothing
      check deliverAudit(url, t0 + 3) == 8
      check deliverAudit(url, t0 + 4) == 0
      check fileExists(filesDir / "audit.log.1")                               # 13 events of about 300 bytes in files of 1024: it was turned over
      var all: seq[string]
      for i in countdown(20, 1):
        if fileExists(filesDir / "audit.log." & $i): all.add readFile(filesDir / "audit.log." & $i).splitLines.filterIt(it.len > 0)
      all.add readFile(filesDir / "audit.log").splitLines.filterIt(it.len > 0)
      check all.targets.mine == want(10 .. 22)
      for f in walkFiles(filesDir / "audit.log*"): check getFileSize(f) <= 1024
    test "AUD-005 TCP, RFC 5424, octet counting: frames in order, each a message that the parser reads, the message the event":
      clearSinks()
      put("t", %*{"url": "syslog+tcp://127.0.0.1:" & $tcpPort})
      check sinkNamed("t").format == "rfc5424" and sinkNamed("t").framing == "octet"
      ev(30); ev(31, detail = "line\nbreak and ü"); ev(32)
      check deliverAudit(url, t0 + 5) == 3
      sleep 700
      let d = deframe(snapshot(tcpData))
      check d.ok and d.rest == ""
      var got: seq[string]
      for m in d.messages:
        let p = parse5424(m)
        check p.ok
        check p.m.app == "cinim-audit" and p.m.msgId == "audit" and p.m.pri == 134
        got.add p.m.msg
      check got.targets.mine == want(30 .. 32)
      check parseJson(got[^2])["detail"].getStr == "line\nbreak and ü"
    test "AUD-005 TCP, RFC 5424, a message to a line; and RFC 3164 as the first version sent it":
      clearSinks()
      put("t", %*{"url": "syslog+tcp://127.0.0.1:" & $lineTcpPort, "framing": "newline"})
      ev(40); ev(41)
      check deliverAudit(url, t0 + 6) == 2
      sleep 700
      var msgs = snapshot(lineData).splitLines.filterIt(it.len > 0)
      check msgs.len == 2 and msgs.mapIt(parse5424(it)).allIt(it.ok)
      check msgs.mapIt(parse5424(it).m.msg).targets.mine == want(40 .. 41)
      put("t", %*{"url": "syslog+tcp://127.0.0.1:" & $lineTcpPort, "framing": "newline", "format": "rfc3164"})         # the same sink, changed: it keeps its cursor
      ev(42)
      check deliverAudit(url, t0 + 7) == 1
      sleep 700
      msgs = snapshot(lineData).splitLines.filterIt(it.len > 0)
      check msgs.len == 3 and not parse5424(msgs[2]).ok and "cinim-audit: {" in msgs[2] and ("bob-" & sfx & "-42") in msgs[2]
    test "AUD-005 UDP: one datagram to an event, RFC 5424, and an event longer than the datagram is cut and says so; the list and the answer carry the warning":
      clearSinks()
      withLock lock: datagrams.setLen 0
      put("u", %*{"url": "syslog+udp://127.0.0.1:" & $udpPort, "max_bytes": 480})
      check sinkNamed("u").maxBytes == 480 and sinkNamed("u").view["warning"].getStr.contains("lost")
      ev(50); ev(51, detail = "d".repeat(300))
      check deliverAudit(url, t0 + 8) == 2
      sleep 600
      var got: seq[string]
      withLock lock: got = datagrams
      check got.len == 2
      for g in got: check g.len <= 480
      let p0 = parse5424(got[0])
      let p1 = parse5424(got[1])
      check p0.ok and p1.ok
      check not parseJson(p0.m.msg).hasKey("truncated")
      check parseJson(p1.m.msg)["truncated"].getBool and parseJson(p1.m.msg)["id"].getInt > 0 and parseJson(p1.m.msg)["detail"].getStr.len < 300
    test "AUD-005 TLS: a real handshake against a certificate of the CA the sink trusts and for the name it connects to; the lines are the same as over TCP":
      clearSinks()
      put("l", %*{"url": "syslog+tls://127.0.0.1:" & $tlsGood, "ca_file": "audit-ca.crt", "cert_file": "client.crt", "key_file": "client.key"})
      ev(60); ev(61)
      check deliverAudit(url, t0 + 9) == 2
      sleep 700
      let d = deframe(snapshot(tlsData[0]))
      check d.ok and d.messages.len == 2 and d.messages.allIt(parse5424(it).ok)
      check d.messages.mapIt(parse5424(it).m.msg).targets.mine == want(60 .. 61)
      var seenCert = 0
      withLock lock: seenCert = tlsPeerCert[0]
      check seenCert == 1                                                   # the client certificate was presented
      check sinkNamed("l").lastError == ""
    test "AUD-005 TLS: a certificate for another name is refused, the events stay where they were, and the reason is on the sink":
      clearSinks()
      put("l", %*{"url": "syslog+tls://127.0.0.1:" & $tlsOtherName, "ca_file": "audit-ca.crt"})
      ev(70)
      let cursor = sinkNamed("l").cursor
      check deliverAudit(url, t0 + 10) == 0
      check sinkNamed("l").cursor == cursor and sinkNamed("l").lastError.len > 0 and sinkNamed("l").lastOkAt == 0
      var got = ""
      withLock lock: got = tlsData[1]
      check got == ""                                                       # nothing was sent after the failed check
      put("l", %*{"url": "syslog+tls://127.0.0.1:" & $tlsOtherName, "ca_file": "audit-ca.crt", "server_name": "somewhere-else.example"})          # the name it has: taken
      check deliverAudit(url, t0 + 11) == 1 and sinkNamed("l").lastError == ""
    test "AUD-005 TLS: an expired certificate is refused":
      clearSinks()
      put("l", %*{"url": "syslog+tls://127.0.0.1:" & $tlsExpired, "ca_file": "audit-ca.crt"})
      ev(80)
      check deliverAudit(url, t0 + 12) == 0
      check sinkNamed("l").lastError.len > 0 and sinkNamed("l").cursor < c.query(%*[["SELECT max(id) FROM outbox WHERE topic = 'audit_export'"]])["results"][0]["values"][0][0].getBiggestInt
      var got = ""
      withLock lock: got = tlsData[2]
      check got == ""
    test "AUD-005 TLS: a certificate of a CA that is not trusted is refused, with the CA named or with the trust of the system":
      clearSinks()
      put("l", %*{"url": "syslog+tls://127.0.0.1:" & $tlsStranger, "ca_file": "audit-ca.crt"})
      ev(90)
      check deliverAudit(url, t0 + 13) == 0 and sinkNamed("l").lastError.len > 0
      put("l", %*{"url": "syslog+tls://127.0.0.1:" & $tlsStranger})
      check deliverAudit(url, t0 + 14) == 0 and sinkNamed("l").lastError.len > 0
      var got = ""
      withLock lock: got = tlsData[3]
      check got == ""
    test "AUD-005 TLS: a file that is not in the directory of certificates is said, not skipped":
      clearSinks()
      put("l", %*{"url": "syslog+tls://127.0.0.1:" & $tlsGood, "ca_file": "no-such-ca.crt"})
      ev(95)
      check deliverAudit(url, t0 + 15) == 0
      check "no-such-ca.crt" in sinkNamed("l").lastError
    clearSinks()
    removeDir filesDir
    removeDir pkiDir
