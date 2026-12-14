## `TCP_NODELAY` for a connection of std/httpclient that is used for more than one request.
##
## std/httpclient writes the head of a request and its body in two calls. With Nagle's algorithm the second waits for the acknowledgement of the first, and a server that has nothing to
## say yet (it wants the body before it answers) delays that acknowledgement by 40 ms on Linux. Only a connection that has been used already is hit: the kernel acknowledges the first
## segments of a new connection at once (measured 2026-12-14: a POST on a new connection 0.1 ms, on a kept one 41 ms; rqlite on the same machine took 43 ms a call, 1.4 ms in one piece,
## docs/database.md section 3.1). So a client that makes a new connection for each call needs nothing, and one that keeps its connection calls this after each request.
import std/[httpclient, net, nativesockets]
when defined(posix): import std/posix

proc noDelay*(http: HttpClient) =
  ## Done after a request, when the socket exists; a connection made again is set again by the next call.
  try:
    let s = http.getSocket
    if s != nil: s.setSockOpt(OptNoDelay, true, level = cint(IPPROTO_TCP))     # the `level` must be given: with the default (SOL_SOCKET) the call fails with "Permission denied"
  except CatchableError: discard          # a socket that is already gone: the next request makes another
