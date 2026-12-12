## NFR-001: what the client of rqlite sends again by itself (src/common/rqlite.nim; docs/database.md, section 6.8). A read is sent again after any failure that may pass; a write only when it
## certainly was not applied (no connection, or rqlite said it has no leader); a refused call and a write whose answer is lost are raised at once. The relay of tests/support/rqrelay.nim makes
## the failures on purpose; a port that nothing listens on makes a real refused connection. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils, times]
import common/rqlite
import core/schema
import ../support/[rqrelay, freeport]

let url = getEnv("CINIM_RQLITE_URL")

suite "NFR-001 the client of rqlite sends again only what it may":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var direct = newRq(url)                                    # the plain setup and the reads of the results: straight to rqlite
    discard direct.execute(%*["DROP TABLE IF EXISTS bench_retry", "CREATE TABLE bench_retry (id INTEGER PRIMARY KEY, note TEXT NOT NULL)"])
    let port = 22000 + getCurrentProcessId() mod 1000          # below the kernel's own range (32768); asked for free by startRelay
    startRelay(port, url)
    let relayUrl = "http://127.0.0.1:" & $port
    var n = 0
    proc nextId(): int =
      inc n
      n + getCurrentProcessId() mod 1000 * 1000
    proc rowsOf(id: int): int =
      direct.query(%*[["SELECT count(*) FROM bench_retry WHERE id = ?", id]])["results"][0]["values"][0][0].getInt

    test "NFR-001 a write that is refused with `leader not found` is sent again and goes through once":
      let id = nextId()
      var c = newRq(relayUrl, retryBudgetMs = 5000)
      setRelay(url, rmRefuse, "bench_retry", times = 2)
      let before = rqStats()
      discard c.execute(%*[["INSERT INTO bench_retry (id, note) VALUES (?, 'again')", id]])
      check matchedCount() == 2
      check rqStats().retries - before.retries == 2
      check rowsOf(id) == 1
    test "NFR-001 a read that is refused is sent again, and a read after a weak level is the same":
      let id = nextId()
      discard direct.execute(%*[["INSERT INTO bench_retry (id, note) VALUES (?, 'read')", id]])
      var c = newRq(relayUrl, retryBudgetMs = 5000)
      setRelay(url, rmRefuse, "bench_retry", path = "/db/query", times = 2)
      let r = c.query(%*[["SELECT note FROM bench_retry WHERE id = ?", id]], level = rlWeak)
      check r["results"][0]["values"][0][0].getStr == "read"
      check matchedCount() == 2
    test "NFR-001 a write whose answer was lost may have been applied: it is raised as unknown and not sent again":
      let id = nextId()
      var c = newRq(relayUrl, retryBudgetMs = 5000)
      setRelay(url, rmLostAnswer, "bench_retry")
      let before = rqStats()
      var outcome = roNotApplied
      try: discard c.execute(%*[["INSERT INTO bench_retry (id, note) VALUES (?, 'lost')", id]])
      except RqError as e: outcome = e.outcome
      check outcome == roUnknown
      check matchedCount() == 1                                  # one call reached the relay, no second
      check rqStats().retries == before.retries
      check rowsOf(id) == 1                                      # and it was applied, which is why it is not sent again
    test "NFR-001 a refused statement is not sent again":
      let id = nextId()
      discard direct.execute(%*[["INSERT INTO bench_retry (id, note) VALUES (?, 'first')", id]])
      var c = newRq(relayUrl, retryBudgetMs = 5000)
      setRelay(url, rmPass)
      let before = rqStats()
      var outcome = roNotApplied
      try: discard c.execute(%*[["INSERT INTO bench_retry (id, note) VALUES (?, 'second')", id]])      # the key is taken
      except RqError as e: outcome = e.outcome
      check outcome == roRefused
      check rqStats().retries == before.retries
    test "NFR-001 the budget is the end: a call that keeps being refused is raised, with the number of tries in its message":
      let id = nextId()
      var c = newRq(relayUrl, retryBudgetMs = 700)
      setRelay(url, rmRefuse, "bench_retry")
      let before = rqStats()
      let t0 = epochTime()
      var msg = ""
      var outcome = roUnknown
      try: discard c.execute(%*[["INSERT INTO bench_retry (id, note) VALUES (?, 'never')", id]])
      except RqError as e:
        msg = e.msg
        outcome = e.outcome
      let took = epochTime() - t0
      check outcome == roNotApplied
      check "tries" in msg
      check took >= 0.3 and took < 3.0
      check rqStats().gaveUp - before.gaveUp == 1
      check rowsOf(id) == 0
    test "NFR-001 a probe (retry = false) is answered at once, and so is a client with no budget":
      var c = newRq(relayUrl, retryBudgetMs = 5000)
      setRelay(url, rmRefuse, "SELECT 1", path = "/db/query")
      let t0 = epochTime()
      var raised = false
      try: discard c.query(%*[["SELECT 1"]], level = rlWeak, retry = false)
      except RqError: raised = true
      check raised and epochTime() - t0 < 0.5
      var z = newRq(relayUrl, retryBudgetMs = 0)
      raised = false
      try: discard z.query(%*[["SELECT 1"]], level = rlWeak)
      except RqError: raised = true
      check raised and epochTime() - t0 < 1.0
    test "NFR-001 no connection at all is certain not to have been applied: a write is sent again until the budget is spent":
      let dead = 23000 + getCurrentProcessId() mod 1000
      requireFreePort(dead, "nothing listens on this port")
      var c = newRq("http://127.0.0.1:" & $dead, retryBudgetMs = 800)
      let before = rqStats()
      let t0 = epochTime()
      var outcome = roUnknown
      var msg = ""
      try: discard c.execute(%*[["INSERT INTO bench_retry (id, note) VALUES (1, 'nobody')"]])
      except RqTransportError as e:
        outcome = e.outcome
        msg = e.msg
      check outcome == roNotApplied
      check rqStats().retries - before.retries >= 2
      check "tries" in msg
      check epochTime() - t0 < 3.0
    setRelay(url, rmPass)
    stopRelay()
