## 7.2: the address of the rqlite cluster of a worker of tools/test/run.sh (tools/test/rqproxy.nim) is what a Service is in front of the shard's rqlite: a connection goes to the next node
## that is ready, in turn; a node whose `/readyz` does not answer 200 gets none until it does again; with no node ready a connection is refused at once. Two stand-in nodes in threads
## (ports chosen by the kernel) answer `/readyz` as they are told and any other request with their own name.
import std/[unittest, os, osproc, net, nativesockets, strutils, streams, times, atomics, sequtils, algorithm]

const nodeCount = 2

var
  listeners: array[nodeCount, Socket]
  nodePorts: array[nodeCount, int]
  readyFlags: array[nodeCount, Atomic[bool]]
  servers: array[nodeCount, Thread[int]]

proc node(k: int) {.thread.} =
  defer: GC_fullCollect()                 # NFR-013: a thread that ends gives back what ORC keeps for it
  {.cast(gcsafe).}:
    while true:
      var client: Socket
      try: listeners[k].accept(client)
      except CatchableError: break        # the listener was closed: the test is over
      try:
        while true:                         # more than one request on a connection, while the client does not say `close` (a client that keeps its connection, as the core does)
          let first = client.recvLine(timeout = 2000)
          if first.len == 0: break
          var length = 0
          var closing = first.contains("HTTP/1.0")
          while true:
            let line = client.recvLine(timeout = 2000).strip
            if line.len == 0: break
            if line.toLowerAscii.startsWith("content-length:"): length = parseInt(line.split(':')[1].strip)
            if line.toLowerAscii == "connection: close": closing = true
          if length > 0: discard client.recv(length, timeout = 2000)         # the body of a request: the answer comes when it has come, as rqlite's does
          let words = first.splitWhitespace()
          let path = if words.len >= 2: words[1] else: ""
          let (status, body) =
            if path == "/readyz": (if readyFlags[k].load: ("200 OK", "ready") else: ("503 Service Unavailable", "not ready"))
            else: ("200 OK", "node" & $k)
          client.send("HTTP/1.1 " & status & "\r\nContent-Length: " & $body.len & "\r\n" & (if closing: "Connection: close\r\n" else: "") & "\r\n" & body)
          if closing: break
      except CatchableError: discard      # the proxy's probe gave up on the answer, or the client has gone: nothing to do for it
      client.close()

for k in 0 ..< nodeCount:
  readyFlags[k].store(true)
  listeners[k] = newSocket()
  listeners[k].setSockOpt(OptReuseAddr, true)
  listeners[k].bindAddr(Port(0), "127.0.0.1")
  listeners[k].listen()
  nodePorts[k] = listeners[k].getLocalAddr()[1].int
  createThread(servers[k], node, k)

let bin = getTempDir() / ("trqproxy-" & $getCurrentProcessId())
doAssert execCmd("nim c --hints:off --warnings:off -d:release --nimcache:" & quoteShell(bin & "-cache") & " -o:" & quoteShell(bin) & " tools/test/rqproxy.nim") == 0
var args = @["0"]
for p in nodePorts: args.add $p
let proxy = startProcess(bin, args = args, options = {poStdErrToStdOut})
let first = proxy.outputStream.readLine()
doAssert first.startsWith("listening "), first
let proxyPort = parseInt(first.split(' ')[1])

proc ask(): tuple[body: string, seconds: float] =
  ## one request through the proxy; "" when the connection was closed with no answer
  let t0 = epochTime()
  let s = newSocket()
  try:
    s.connect("127.0.0.1", Port(proxyPort), timeout = 2000)
    s.send("GET /db/query HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
    var answer = ""
    while true:
      let part = s.recv(4096, timeout = 3000)
      if part.len == 0: break
      answer.add part
    let at = answer.find("\r\n\r\n")
    result.body = if at >= 0: answer[at + 4 .. ^1] else: ""
  except CatchableError:
    result.body = ""
  s.close()
  result.seconds = epochTime() - t0

proc post(requests: int): seq[float] =
  ## the seconds each POST takes through the proxy on one connection that is kept, when the client sends the head of a request and its body apart, as std/httpclient does
  let s = newSocket()
  s.connect("127.0.0.1", Port(proxyPort), timeout = 2000)
  s.setSockOpt(OptNoDelay, true, level = cint(IPPROTO_TCP))      # the client's own Nagle is not what is looked at: the two segments reach the proxy apart, and what the proxy does with them is
  for i in 0 ..< requests:
    let t0 = epochTime()
    s.send("POST /db/execute HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 5\r\n\r\n")
    sleep 2
    s.send("hello")
    let status = s.recvLine(timeout = 3000)
    var length = 0
    while true:
      let line = s.recvLine(timeout = 3000).strip
      if line.len == 0: break
      if line.toLowerAscii.startsWith("content-length:"): length = parseInt(line.split(':')[1].strip)
    discard s.recv(length, timeout = 3000)
    doAssert status.startsWith("HTTP/1.1 200"), status
    result.add epochTime() - t0
  s.close()

proc answers(n: int): seq[string] =
  for i in 0 ..< n: result.add ask().body

proc settle() = sleep 1500                # three probes of the proxy (one every half second)

suite "7.2 the address of the rqlite cluster of a test worker":
  test "7.2 the connections go to the ready nodes in turn, so that a follower is reached as often as the leader":
    let got = answers(6)
    check got.count("node0") == 3
    check got.count("node1") == 3
    for i in 1 ..< got.len: check got[i] != got[i - 1]

  test "7.2 the proxy adds no 40 ms to a request: a head and a body that arrive apart are passed on at once (TCP_NODELAY on both legs)":
    # measured 2026-12-14 without it: 42 ms for a write through the proxy and 1.4 ms to the node itself (the delayed ACK that Nagle waits for), which made every call of every test 40 ms slower
    var times = post(40)[10 ..< 40]                    # the first requests of a connection are answered at once by the kernel (quick acknowledgements); the delay is in the later ones
    times.sort
    check times[times.len div 2] < 0.025
  test "7.2 a node that is not ready gets no connection, and gets them again once it is ready":
    readyFlags[1].store(false)
    settle()
    check answers(4) == @["node0", "node0", "node0", "node0"]
    readyFlags[1].store(true)
    settle()
    let got = answers(4)
    check got.count("node0") == 2
    check got.count("node1") == 2

  test "7.2 with no node ready a connection is refused at once, not held":
    readyFlags[0].store(false)
    readyFlags[1].store(false)
    settle()
    let r = ask()
    check r.body == ""
    check r.seconds < 1.0
    readyFlags[0].store(true)
    readyFlags[1].store(true)

proxy.terminate()
discard proxy.waitForExit()
proxy.close()
for k in 0 ..< nodeCount: listeners[k].close()
removeFile bin
removeDir bin & "-cache"
quit(programResult)                       # the node threads are in `accept`: the process ends without waiting for them
