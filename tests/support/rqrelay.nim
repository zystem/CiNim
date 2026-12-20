## A relay between the core and rqlite that does to a call what a cluster of rqlite can do to one that is forwarded to a leader (NFR-001; the owner's rule of 2026-12-09). rqlite 10.0.0 to 10.6.6
## sent a forwarded command again by itself when it read no answer (`cluster.Client.retry`, `max(1, retries)`; fixed in 10.7.0, rqlite/rqlite#3000), and any version answers with an error for a call
## that it applied when the answer is lost, so the caller can meet, in place of the plain answer (rmTwice is what the old versions did, and what a caller that sends a call again does):
## - rmTwice: the call was applied twice and the answer is the second one's (a write that cannot be applied again, such as an INSERT of a row that is there, is refused the second time);
## - rmLostAnswer: the call was applied and the answer was lost: the caller gets an error for a call that was done;
## - rmRefuse: the call was not applied and is refused ("leader not found"): the leader went away between this call and the one before it.
## Every other call goes through as it is. Only the calls to `/db/execute` (or to the path `onPath`, `/db/query` for a read) whose body holds `matches` are changed, the first `times` of them
## when `times` is more than 0 (then the relay passes the rest: a leader that comes back); `matchedCount` says how many were changed.
## A deterministic stand-in for what tests/integration/trqleader.nim finds by killing a leader, as blobgate's `twiceDB` is for its own.
import std/[httpclient, locks, strutils]
import freeport
import ../../src/common/httpsrv
import guildenstern/guildenserver

type RelayMode* = enum rmPass, rmTwice, rmLostAnswer, rmRefuse

var
  lock: Lock
  target = ""
  mode = rmPass
  matching = ""
  onPath = "/db/execute"
  limit = 0
  matchedCalls = 0
initLock(lock)

proc setRelay*(base: string; m: RelayMode; matches = ""; path = "/db/execute"; times = 0) =
  withLock lock:
    target = base.strip(chars = {'/'})
    mode = m
    matching = matches
    onPath = path
    limit = times
    matchedCalls = 0

proc matchedCount*(): int =
  withLock lock: result = matchedCalls

proc send(base, uri, meth, body: string): tuple[code: HttpCode, text: string] =
  var h = newHttpClient(timeout = 15000, sslContext = nil)      # http only: the default context (the system's certificates, 3 MiB for each thread, never freed) is not wanted
  defer: h.close()
  let r = h.request(base & uri, httpMethod = (if meth == "POST": HttpPost else: HttpGet), body = body, headers = newHttpHeaders({"Content-Type": "application/json"}))
  (r.code, r.body)

proc onRequest() {.raises: [], gcsafe.} =
  {.cast(gcsafe).}:
    try:
      let uri = getUri()
      let meth = getMethod()
      let body = if meth == "POST": getBody() else: ""
      var base, want, wantPath: string
      var m: RelayMode
      var hit = false
      withLock lock:
        base = target
        m = mode
        want = matching
        wantPath = onPath
        hit = m != rmPass and uri.startsWith(wantPath) and want.len > 0 and want in body and (limit == 0 or matchedCalls < limit)
        if hit: inc matchedCalls
      let json = @["Content-Type: application/json"]
      if hit and m == rmRefuse:
        reply(Http503, """{"error":"leader not found"}""", json)
        return
      var answer = send(base, uri, meth, body)
      if hit and m == rmTwice: answer = send(base, uri, meth, body)           # the second one's answer is the caller's
      if hit and m == rmLostAnswer:
        reply(Http500, """{"error":"relay: the answer was lost"}""", json)
        return
      reply(answer.code, answer.text, json)
    except Exception as e:                   # std/httpclient's close can raise a bare Exception
      try: reply(Http502, "relay: " & e.msg)
      except Exception: discard              # the connection is gone

proc startRelay*(port: int; base: string) =
  requireFreePort(port, "startRelay")
  setRelay(base, rmPass)
  let s = newService(onRequest)
  doAssert s.start(port, 4), "the relay could not bind port " & $port & " (something holds it)"

proc stopRelay*() =
  shutdown()
