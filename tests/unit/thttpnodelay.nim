## `noDelay` of src/common/httpnodelay.nim: a POST on a connection that is kept does not wait 40 ms for the acknowledgement of its head.
## The stand-in answers only when it has the whole body, as rqlite does, and listens on a port that the kernel chose.
import std/[unittest, net, nativesockets, strutils, times, algorithm, httpclient, posix]
import ../../src/common/httpnodelay

var
  listener: Socket
  port: int
  server: Thread[void]

proc serve() {.thread.} =
  defer: GC_fullCollect()                 # NFR-013: a thread that ends gives back what ORC keeps for it
  {.cast(gcsafe).}:
    while true:
      var client: Socket
      try: listener.accept(client)
      except CatchableError: break        # the listener was closed: the test is over
      try:
        while true:
          let first = client.recvLine(timeout = 2000)
          if first.len == 0: break
          var length = 0
          while true:
            let line = client.recvLine(timeout = 2000).strip
            if line.len == 0: break
            if line.toLowerAscii.startsWith("content-length:"): length = parseInt(line.split(':')[1].strip)
          if length > 0: discard client.recv(length, timeout = 2000)
          client.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
      except CatchableError: discard
      client.close()

proc median(v: seq[float]): float =
  var s = v
  s.sort
  s[s.len div 2]

suite "TCP_NODELAY of a kept connection of std/httpclient":
  setup:
    listener = newSocket()
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(0), "127.0.0.1")       # the kernel chooses (the rule for the ports of tests)
    listener.listen()
    port = int(listener.getLocalAddr()[1])
    createThread(server, serve)

  teardown:
    # `close` alone does not wake a thread that is blocked in `accept` on Linux: when the server had already gone back to `accept` (it does as soon as the client closes, which a busy machine
    # makes the usual order), `joinThread` waited for ever (8 of 72 runs in parallel; the pipeline's Pod killed it after 900 s). `shutdown` makes `accept` fail, and the loop ends.
    discard shutdown(listener.getFd(), SHUT_RDWR)
    listener.close()
    joinThread(server)

  test "a POST on a kept connection takes milliseconds, not the 40 ms of a delayed acknowledgement":
    let c = newHttpClient(timeout = 5000)
    defer: c.close()
    var ms: seq[float]
    for i in 1 .. 40:
      let t = epochTime()
      let r = c.request("http://127.0.0.1:" & $port & "/x", HttpPost, "{\"a\":1}")
      c.noDelay()
      check r.code.int == 200
      ms.add (epochTime() - t) * 1000
    # the first requests are on a connection that the kernel acknowledges at once; the rest show it
    check median(ms[10 .. ^1]) < 25.0

  test "a client with no socket yet, or one that is closed, is no error":
    let c = newHttpClient()
    c.noDelay()
    c.close()
    c.noDelay()
