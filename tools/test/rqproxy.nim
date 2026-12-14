## The address of the rqlite cluster of one worker of tools/test/run.sh: what a Service of Kubernetes is in front of the shard's rqlite (7.2; the owner's rule of 2026-12-09, a cluster of
## at least two nodes in every test). A connection goes to the next node that is ready, in turn, so that the calls of a test reach a follower as often as the leader and go through the
## forwarding to the leader (a command whose answer was lost is answered with an error although it may have been applied; rqlite 10.0.0 to 10.6.6 also sent it again by itself, so a write could be applied twice: fixed in 10.7.0, rqlite/rqlite#3000).
## A node is ready while `GET /readyz` answers 200 (asked every half second, as a readiness probe is); with no node ready a connection is closed at once, as a Service with no endpoint
## refuses it. A connection stays with the node it went to until one side closes it (rqlite's HTTP keeps it), as through a Service.
##
## rqproxy <listen port> <node HTTP port>...   (127.0.0.1; listen port 0: the kernel chooses it)
## The first line on stdout is `listening <port>`; what changes (a node ready or not) is written to stderr with the time.
import std/[asyncdispatch, asyncnet, nativesockets, net, os, strutils, times]

type Node = object
  port: int
  ready: bool

var
  nodes: seq[Node]
  turn = 0                     ## the node the next connection is offered to first

proc say(msg: string) =
  stderr.writeLine now().format("HH:mm:ss'.'fff") & " rqproxy: " & msg
  stderr.flushFile()

proc probe(port: int): Future[bool] {.async.} =
  ## ready: a connection is taken within a second and `/readyz` answers 200 within two
  let s = newAsyncSocket(buffered = false)
  var ok = false
  try:
    let conn = s.connect("127.0.0.1", Port(port))
    if await withTimeout(conn, 1000):
      await s.send("GET /readyz HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
      let line = s.recvLine()
      if await withTimeout(line, 2000):
        let words = line.read.splitWhitespace()
        ok = words.len >= 2 and words[0].startsWith("HTTP/") and words[1] == "200"
  except CatchableError:
    ok = false                 # refused, reset, or the answer ended early: not ready
  s.close()
  ok

proc watch() {.async.} =
  while true:
    for i in 0 ..< nodes.len:
      let ok = await probe(nodes[i].port)
      if ok != nodes[i].ready:
        nodes[i].ready = ok
        say "node 127.0.0.1:" & $nodes[i].port & (if ok: " is ready" else: " is NOT ready")
    await sleepAsync(500)

proc pick(): int =
  ## the next ready node after the one given last; -1 when none is ready
  result = -1
  for i in 0 ..< nodes.len:
    let k = (turn + i) mod nodes.len
    if nodes[k].ready:
      turn = (k + 1) mod nodes.len
      result = k
      break

proc closeQuietly(s: AsyncSocket) =
  if not s.isClosed:
    try: s.close()
    except CatchableError: discard        # the socket is given up either way

proc relay(src, dst: AsyncSocket) {.async.} =
  ## bytes one way until one side ends; then both sides are closed, which ends the other way too
  try:
    while true:
      let data = await src.recv(65536)
      if data.len == 0: break
      await dst.send(data)
  except CatchableError:
    discard                               # the other side went away: the connection ends, as below
  closeQuietly(src)
  closeQuietly(dst)

proc handle(client: AsyncSocket) {.async.} =
  let k = pick()
  if k < 0:
    closeQuietly(client)                  # no node is ready: refused at once, the caller sees a failed call
    return
  let up = newAsyncSocket(buffered = false)
  # no Nagle on either leg: a client that sends the head of a request and then its body (std/httpclient does) would wait, with the proxy in between, for the delayed ACK of the head, 40 ms for
  # every request (measured 2026-12-14: a write took 42 ms through the proxy and 1.4 ms to the node itself)
  var connected = false
  try:
    await up.connect("127.0.0.1", Port(nodes[k].port))
    connected = true
  except CatchableError:
    connected = false                     # the node went away since its last probe
  if not connected:
    closeQuietly(up)
    closeQuietly(client)
    return
  try:
    up.setSockOpt(OptNoDelay, true, level = cint(IPPROTO_TCP))
    client.setSockOpt(OptNoDelay, true, level = cint(IPPROTO_TCP))
  except OSError:
    discard                               # a connection that is already gone: the relay below ends it
  asyncCheck relay(client, up)
  asyncCheck relay(up, client)

proc serve(server: AsyncSocket) {.async.} =
  while true:
    let client = await server.accept()
    asyncCheck handle(client)

proc main() =
  let args = commandLineParams()
  if args.len < 2:
    stderr.writeLine "usage: rqproxy <listen port> <node HTTP port>..."
    quit 2
  for a in args[1 .. ^1]: nodes.add Node(port: parseInt(a))
  let server = newAsyncSocket(buffered = false)
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(parseInt(args[0])), "127.0.0.1")
  server.listen()
  let port = server.getLocalAddr()[1].int
  for i in 0 ..< nodes.len: nodes[i].ready = waitFor probe(nodes[i].port)
  stdout.writeLine "listening " & $port
  stdout.flushFile()
  var ready: seq[string]
  for n in nodes:
    if n.ready: ready.add $n.port
  say "127.0.0.1:" & $port & " -> nodes " & args[1 .. ^1].join(", ") & "; ready at the start: " & (if ready.len > 0: ready.join(", ") else: "none")
  asyncCheck watch()
  waitFor serve(server)

main()
