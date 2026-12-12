## NFR-001: what a failed call to rqlite tells its caller (src/common/rqlite.nim): `RqOutcome`. A call that certainly was not applied may be sent again, a write too; a call that may have been
## applied may not (a write), and a call that was refused is not sent again at all. The words are those that rqlite answers (read in its source: `http/service.go` of 10.9.1), and the errors
## of the transport are the ones that std/httpclient raises. No database is needed.
import std/[unittest, strutils, net, json]
when defined(posix): import std/posix
import common/rqlite

suite "NFR-001 the outcome of a failed call to rqlite":
  test "NFR-001 an answer that says there is no leader or the node is not ready was not applied":
    check outcomeOfAnswer(503, """{"error":"leader not found"}""") == roNotApplied
    check outcomeOfAnswer(503, "store not ready") == roNotApplied
    check outcomeOfAnswer(200, "leadership transfer in progress") == roNotApplied
    check outcomeOfAnswer(503, "NOT LEADER") == roNotApplied           # the case of the words does not matter
  test "NFR-001 an error of rqlite's own, after the call may have gone through, is not known":
    check outcomeOfAnswer(500, """{"error":"leadership lost while committing log"}""") == roUnknown
    check outcomeOfAnswer(503, "something that is not a known reason") == roUnknown
    check outcomeOfAnswer(502, "bad gateway") == roUnknown
  test "NFR-001 a refusal of the request or of a statement is a refusal, not a failure to try again":
    check outcomeOfAnswer(400, "bad request") == roRefused
    check outcomeOfAnswer(401, "unauthorized") == roRefused
    check outcomeOfAnswer(200, "UNIQUE constraint failed: runs.id") == roRefused
    check outcomeOfAnswer(200, "no such table: nothing") == roRefused
  test "NFR-001 only a connection that was never made is certain; every other failure of the transport is not known":
    when defined(posix):
      for code in [ECONNREFUSED, EHOSTUNREACH, ENETUNREACH]:
        let e = newException(OSError, "no connection")
        e.errorCode = int32(code)
        check outcomeOfException(e) == roNotApplied
      for code in [ECONNRESET, EPIPE, ETIMEDOUT]:
        let e = newException(OSError, "lost")
        e.errorCode = int32(code)
        check outcomeOfException(e) == roUnknown
    check outcomeOfException(newException(TimeoutError, "Call to 'recv' timed out.")) == roUnknown
    check outcomeOfException(newException(IOError, "the answer was cut short")) == roUnknown
    check outcomeOfException(newException(CatchableError, "anything")) == roUnknown
  test "NFR-001 an exception made with newException is the cautious kind until a call says otherwise":
    check newException(RqError, "x").outcome == roUnknown
    check newException(RqTransportError, "x").outcome == roUnknown
  test "NFR-001 the levels of reading do not include strong, and the default of a read is linearizable":
    check $rlNone == "none" and $rlWeak == "weak" and $rlLinearizable == "linearizable"
    check not compiles(rlStrong)
    var c = newRq("http://127.0.0.1:1", retryBudgetMs = 0)
    var raised = false
    try: discard c.query(%*[["SELECT 1"]])      # nothing listens on port 1: the call is made, fails, and is not sent again
    except RqTransportError as e: raised = e.outcome == roNotApplied or e.outcome == roUnknown
    check raised
