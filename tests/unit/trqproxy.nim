## 7.2: the address of the rqlite cluster of a worker of tools/test/run.sh (tools/test/rqproxy.nim) is what a Service is in front of the shard's rqlite: a connection goes to the next node
## that is ready, in turn; a node whose `/readyz` does not answer 200 gets none until it does again; with no node ready a connection is refused at once. Two stand-in nodes in threads
## (ports chosen by the kernel) answer `/readyz` as they are told and any other request with their own name.
import std/[unittest, os, osproc, net, strutils, streams, times, atomics, sequtils]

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
        let first = client.recvLine(timeout = 2000)
        while client.recvLine(timeout = 2000).strip.len > 0: discard
        let words = first.splitWhitespace()
        let path = if words.len >= 2: words[1] else: ""
        let (status, body) =
          if path == "/readyz": (if readyFlags[k].load: ("200 OK", "ready") else: ("503 Service Unavailable", "not ready"))
          else: ("200 OK", "node" & $k)
        client.send("HTTP/1.1 " & status & "\r\nContent-Length: " & $body.len & "\r\nConnection: close\r\n\r\n" & body)
      except CatchableError: discard      # the proxy's probe gave up on the answer: nothing to do for it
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

proc answers(n: int): seq[string] =
  for i in 0 ..< n: result.add ask().body

proc settle() = sleep 1500                # three probes of the proxy (one every half second)

suite "7.2 the address of the rqlite cluster of a test worker":
  test "7.2 the connections go to the ready nodes in turn, so that a follower is reached as often as the leader":
    let got = answers(6)
    check got.count("node0") == 3
    check got.count("node1") == 3
    for i in 1 ..< got.len: check got[i] != got[i - 1]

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
