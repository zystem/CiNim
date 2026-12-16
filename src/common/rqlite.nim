## Minimal rqlite HTTP client. Not a StateStore: raw statements in, parsed JSON out. One client per thread.
##
## What a failed call tells its caller (docs/database.md, sections 4 and 6.8): `RqOutcome`.
##   roNotApplied  the call was certainly not applied: no connection was made, or rqlite said it had no leader or was not ready. It may be sent again, a write too.
##   roUnknown     the call may have been applied: a timeout, a connection lost after the request went out, an answer cut short, an error of rqlite's own (HTTP 500). A read may be sent again; a
##                 write may not, unless it is idempotent by a key of its own, and the caller finds out what came of it by reading by that key.
##   roRefused     rqlite refused what was asked (HTTP 4xx, an error of a statement: a constraint, a syntax error). Sending it again changes nothing.
## `RqError` is an answer of rqlite with an error (as it always was, and a handler that catches it still catches only that); `RqTransportError` is no answer (the connection, the time).
## Both carry `outcome`. A call is sent again by itself, for up to `retryBudgetMs` (10 s by default, enough for an election: 1.5 to 3.6 s in tests/integration/trqleader.nim): a read after any
## failure that may pass, a write only after roNotApplied. What was tried is counted (`rqStats`), and the error that is raised in the end says how many tries there were.
## A `DELETE`, an `UPDATE` or an `INSERT` that is sent twice is not made safe by this: only a call that certainly was not applied is sent again.

import std/[httpclient, json, strutils, os, monotimes, times, atomics]
when defined(posix): import std/posix
import httpguard, httpnodelay

type
  RqOutcome* = enum
    roUnknown       ## first, so that the default of an exception made by `newException` is the cautious one
    roNotApplied
    roRefused

  ReadLevel* = enum
    ## the read consistency of rqlite. `strong` is not here on purpose: it goes through the Raft log like a write, and the documentation of rqlite names it a mode for tests.
    rlNone = "none"                    ## the node's own copy, however old
    rlWeak = "weak"                    ## the leader's copy, with no check that it is still the leader: for what is shown
    rlLinearizable = "linearizable"    ## a check that the node is the leader at that moment: for what a decision is made on

  RqClient* = object
    ## It owns one connection, closed when the client goes out of scope (NFR-013). std/httpclient closes nothing by itself: a client that was only dropped left its socket open, and the
    ## core, which makes a client for a request, held 30 000 of them after 14 hours; its last restart was a kill at the memory limit (found 2026-11-28). Not copied: two copies
    ## would share the connection, and the end of one would close it under the other.
    http: HttpClient
    base: string
    retryBudgetMs: int

  RqError* = object of CatchableError
    outcome*: RqOutcome

  RqTransportError* = object of CatchableError
    outcome*: RqOutcome

var
  statCalls, statRetries, statNotApplied, statUnknown, statRefused, statGaveUp: Atomic[int]

proc rqStats*(): tuple[calls, retries, notApplied, unknown, refused, gaveUp: int] =
  ## since the start of the process, for all the clients: the calls made, the calls sent again, how the failed ones ended (by `RqOutcome`), and the calls that were given up with the budget spent
  (statCalls.load, statRetries.load, statNotApplied.load, statUnknown.load, statRefused.load, statGaveUp.load)

proc `=destroy`*(c: RqClient) =
  if c.http != nil:
    try: c.http.close()
    except Exception: discard      # the connection is given up: there is nothing left to do with a socket that fails to close
  `=destroy`(c.http)
  `=destroy`(c.base)

proc `=copy`*(dest: var RqClient; src: RqClient) {.error.}
proc `=dup`*(src: RqClient): RqClient {.error.}

const defaultRetryBudgetMs* = 10_000

proc newRq*(base: string; timeoutMs = 15000; retryBudgetMs = defaultRetryBudgetMs): RqClient =
  ## `retryBudgetMs` 0: a call is never sent again
  RqClient(http: newHttpClient(timeout = timeoutMs), base: base.strip(chars = {'/'}), retryBudgetMs: retryBudgetMs)

# ------------------------------------------------------------------ what a failure means

const notAppliedWords = ["leader not found", "not leader", "store not ready", "not ready", "leadership transfer in progress", "no leader"]

func outcomeOfAnswer*(code: int; body: string): RqOutcome =
  ## an answer of rqlite that is an error: HTTP status and the text of the error
  let text = body.toLowerAscii
  if code == 503 or code == 200:
    for w in notAppliedWords:
      if w in text: return roNotApplied
  if code >= 400 and code < 500: roRefused
  elif code == 200: roRefused       # an error of a statement or of the request in the body of a 200
  else: roUnknown

proc outcomeOfException*(e: ref Exception): RqOutcome =
  ## the failure of the transport: only a connection that was never made is certain
  when defined(posix):
    if e of OSError:
      let code = cint((ref OSError)(e).errorCode)
      if code == ECONNREFUSED or code == EHOSTUNREACH or code == ENETUNREACH: return roNotApplied
  roUnknown

proc retryable(outcome: RqOutcome; isRead: bool): bool =
  if isRead: outcome != roRefused else: outcome == roNotApplied

proc count(outcome: RqOutcome) =
  case outcome
  of roNotApplied: discard statNotApplied.fetchAdd(1)
  of roUnknown: discard statUnknown.fetchAdd(1)
  of roRefused: discard statRefused.fetchAdd(1)

# ------------------------------------------------------------------ one call

proc postOnce(c: var RqClient; path: string; body: JsonNode): JsonNode =
  c.http.headers = newHttpHeaders({"Content-Type": "application/json"})
  # A request that failed in the middle (a timeout above all: the database was slow) leaves its connection with an answer still to come, and std/httpclient reuses the connection for
  # the next request, which then reads THAT answer: a query that wanted three columns got the one of an earlier count, "no row" was read for a row that was there (measured 2026-10-18,
  # a core under a slow database misjudged controllers and ended). After any failure the connection is closed, and the next request makes a new one.
  let r =
    try: guardedHttp("rqlite"): c.http.request(c.base & path, httpMethod = HttpPost, body = $body)
    except Exception as e:
      try: c.http.close()
      except Exception: discard
      let t = newException(RqTransportError, e.msg)
      t.outcome = outcomeOfException(e)
      raise t
  c.http.noDelay()
  if not r.code.is2xx:
    let e = newException(RqError, "HTTP " & $r.code & ": " & r.body[0 ..< min(200, r.body.len)])
    e.outcome = outcomeOfAnswer(int(r.code.int), r.body)
    raise e
  result = parseJson(r.body)
  # 200 does not mean success: during a leadership change rqlite answers
  # {"results":[],"error":"leadership transfer in progress"} with HTTP 200.
  if result.hasKey("error"):
    let e = newException(RqError, result["error"].getStr)
    e.outcome = outcomeOfAnswer(200, result["error"].getStr)
    raise e
  for item in result{"results"}:
    if item.hasKey("error"):
      let e = newException(RqError, item["error"].getStr)
      e.outcome = outcomeOfAnswer(200, item["error"].getStr)
      raise e

proc outcomeOf(e: ref Exception): RqOutcome =
  if e of RqError: (ref RqError)(e).outcome
  elif e of RqTransportError: (ref RqTransportError)(e).outcome
  else: roUnknown

proc ambiguous*(e: ref Exception): bool =
  ## the write that raised `e` may have been applied (`roUnknown`): the caller finds out what came of it by reading the key of the operation (docs/database.md, 6.8)
  outcomeOf(e) == roUnknown

proc post(c: var RqClient; path: string; body: JsonNode; isRead: bool; retry: bool): JsonNode =
  ## sends the call, and again after a failure that the kind of call allows, with a pause that grows (100 ms to 1 s), while the budget lasts
  discard statCalls.fetchAdd(1)
  let started = getMonoTime()
  var pause = 100
  var tries = 0
  let budget = if retry: c.retryBudgetMs else: 0
  while true:
    inc tries
    try:
      return c.postOnce(path, body)
    except RqError, RqTransportError:
      let e = getCurrentException()
      let outcome = outcomeOf(e)
      count(outcome)
      let spent = int((getMonoTime() - started).inMilliseconds)
      if not retryable(outcome, isRead) or spent + pause > budget:
        if retryable(outcome, isRead) and budget > 0: discard statGaveUp.fetchAdd(1)
        if tries > 1: e.msg.add " (after " & $tries & " tries in " & $spent & " ms)"
        raise
    discard statRetries.fetchAdd(1)
    sleep(pause)
    pause = min(pause * 2, 1000)

proc execute*(c: var RqClient; stmts: JsonNode; transaction = false; retry = true): JsonNode =
  ## Write path: always linearizable through Raft. `stmts` is an array of
  ## strings or [sql, param, ...] arrays. `transaction` makes the batch atomic.
  ## A failure with `outcome` roNotApplied is sent again by the client itself; any other is raised at once (see the head of this file).
  c.post("/db/execute" & (if transaction: "?transaction" else: ""), stmts, isRead = false, retry = retry)

proc query*(c: var RqClient; stmts: JsonNode; level = rlLinearizable; retry = true): JsonNode =
  ## Read path. The default is `linearizable`, what a decision needs; a read that is only shown says `rlWeak`. `retry = false` for a probe, which says what is now and does not wait.
  c.post("/db/query?level=" & $level, stmts, isRead = true, retry = retry)

proc readForDecision*(c: var RqClient; stmts: JsonNode): JsonNode =
  ## a read that a decision is made on: a claim, a check of rights, a check of the state before a write
  c.query(stmts, rlLinearizable)

proc readForView*(c: var RqClient; stmts: JsonNode): JsonNode =
  ## a read of what is shown (the API, the UI): it may be a little old
  c.query(stmts, rlWeak)

proc leaderId*(c: var RqClient): string =
  let r = c.http.getContent(c.base & "/nodes")
  for id, n in parseJson(r):
    if n{"leader"}.getBool: return id
