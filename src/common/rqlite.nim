## Minimal rqlite HTTP client. Not a StateStore: raw statements in,
## parsed JSON out. One client per thread.

import std/[httpclient, json, strutils]
import httpguard

type
  RqClient* = object
    ## It owns one connection, closed when the client goes out of scope (NFR-013). std/httpclient closes nothing by itself: a client that was only dropped left its socket open, and the
    ## core, which makes a client for a request, held 30 000 of them after 14 hours; its last restart was a kill at the memory limit (found 2026-11-28). Not copied: two copies
    ## would share the connection, and the end of one would close it under the other.
    http: HttpClient
    base: string

  RqError* = object of CatchableError

proc `=destroy`*(c: RqClient) =
  if c.http != nil:
    try: c.http.close()
    except Exception: discard      # the connection is given up: there is nothing left to do with a socket that fails to close
  `=destroy`(c.http)
  `=destroy`(c.base)

proc `=copy`*(dest: var RqClient; src: RqClient) {.error.}
proc `=dup`*(src: RqClient): RqClient {.error.}

proc newRq*(base: string; timeoutMs = 15000): RqClient =
  RqClient(http: newHttpClient(timeout = timeoutMs), base: base.strip(chars = {'/'}))

proc post(c: var RqClient; path: string; body: JsonNode): JsonNode =
  c.http.headers = newHttpHeaders({"Content-Type": "application/json"})
  # A request that failed in the middle (a timeout above all: the database was slow) leaves its connection with an answer still to come, and std/httpclient reuses the connection for
  # the next request, which then reads THAT answer: a query that wanted three columns got the one of an earlier count, "no row" was read for a row that was there (measured 2026-10-18,
  # a core under a slow database misjudged controllers and ended). After any failure the connection is closed, and the next request makes a new one.
  let r =
    try: guardedHttp("rqlite"): c.http.request(c.base & path, httpMethod = HttpPost, body = $body)
    except Exception:
      c.http.close()
      raise
  if not r.code.is2xx:
    raise newException(RqError, "HTTP " & $r.code & ": " & r.body[0 ..< min(200, r.body.len)])
  result = parseJson(r.body)
  # 200 does not mean success: during a leadership change rqlite answers
  # {"results":[],"error":"leadership transfer in progress"} with HTTP 200.
  if result.hasKey("error"):
    raise newException(RqError, result["error"].getStr)
  for item in result{"results"}:
    if item.hasKey("error"):
      raise newException(RqError, item["error"].getStr)

proc execute*(c: var RqClient; stmts: JsonNode; transaction = false): JsonNode =
  ## Write path: always linearizable through Raft. `stmts` is an array of
  ## strings or [sql, param, ...] arrays. `transaction` makes the batch atomic.
  c.post("/db/execute" & (if transaction: "?transaction" else: ""), stmts)

proc query*(c: var RqClient; stmts: JsonNode; level = "strong"): JsonNode =
  c.post("/db/query?level=" & level, stmts)

proc leaderId*(c: var RqClient): string =
  let r = c.http.getContent(c.base & "/nodes")
  for id, n in parseJson(r):
    if n{"leader"}.getBool: return id
