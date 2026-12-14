## docs/database.md, section 3.1: the time a call to rqlite takes. std/httpclient writes the head of a request and its body in two calls; with Nagle's algorithm the second waits for the
## acknowledgement of the first, and rqlite, which wants the body before it answers, makes the other side wait 40 ms for it: every write of the core took 43 ms where one written in one piece takes
## 1.4 ms (measured 2026-12-14; core/rqlite.nim sets TCP_NODELAY on the connection now). A client that keeps its connection and writes, one call after another, is what is measured. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, times, algorithm]
import common/rqlite

let url = getEnv("CINIM_RQLITE_URL")

suite "NFR-006 a call to rqlite takes milliseconds, not the 40 ms of Nagle's algorithm":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    discard c.execute(%*[["DROP TABLE IF EXISTS bench_latency"], ["CREATE TABLE bench_latency (n INTEGER)"]])
    proc median(f: proc ()): float =
      var d: seq[float]
      for i in 0 ..< 60:
        let t0 = epochTime()
        f()
        d.add epochTime() - t0
      d = d[10 ..< 60]                    # the first calls of a connection are answered at once by the kernel (quick acknowledgements): the delay is in the later ones
      d.sort
      d[d.len div 2]
    test "NFR-006 a write on a connection that is kept is answered in a few milliseconds, through the Service-like address of the cluster of the tests":
      var n = 0
      let m = median(proc () = (inc n; discard c.execute(%*[["INSERT INTO bench_latency (n) VALUES (?)", n]])))
      check m < 0.020
    test "NFR-006 a read is too":
      let m = median(proc () = discard c.query(%*[["SELECT count(*) FROM bench_latency"]]))
      check m < 0.020
    test "NFR-006 a batch of twenty statements in a transaction takes as long as one, so the price of a request is the price of the write, not of the statements":
      var n = 1000
      let one = median(proc () = (inc n; discard c.execute(%*[["INSERT INTO bench_latency (n) VALUES (?)", n]])))
      let twenty = median(proc () =
        var stmts = newJArray()
        for k in 0 ..< 20:
          inc n
          stmts.add %*["INSERT INTO bench_latency (n) VALUES (?)", n]
        discard c.execute(stmts, transaction = true))
      check twenty < one * 4 + 0.005
    discard c.execute(%*[["DROP TABLE IF EXISTS bench_latency"]])
