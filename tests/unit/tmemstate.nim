## docs/database.md, 5.2 and 5.3: the state that left rqlite for the memory of the core. The logins that are under way (OpenID Connect, the challenges of security keys, the tickets of the second
## factor), the wrong passwords the limit on logins counts, and the last state of the shim of each step attempt. A restart of the core empties all of it (`reset...`), which is what a restart does.
import std/[unittest, strutils]
import core/[loginmem, loginthrottle, shimmem, bundles]

suite "docs/database.md 5.2 the state of a login is in the memory of the core":
  setup: resetAll()
  test "an OpenID Connect login is found once, with what was kept, and not after its term":
    check oidcBegin("st1", "prov", "v" & "x".repeat(63), "nn", 100, 700, 10)
    check oidcCount(100) == 1
    let a = oidcTake("st1", 200)
    check a.found and a.provider == "prov" and a.verifier.len == 64 and a.nonce == "nn"
    check not oidcTake("st1", 200).found                          # used up whatever comes of the rest
    check oidcBegin("st2", "prov", "v", "n", 100, 700, 10)
    check not oidcTake("st2", 701).found                          # too late
  test "too many logins under way are refused, and a login whose term is over makes room":
    for i in 0 ..< 3: check oidcBegin("s" & $i, "p", "v", "n", 100, 200, 3)
    check not oidcBegin("s9", "p", "v", "n", 100, 200, 3)
    check oidcBegin("s9", "p", "v", "n", 300, 400, 3)             # the first three are over by then
  test "a value that does not fit is refused, never cut":
    check not oidcBegin("s".repeat(65), "p", "v", "n", 100, 200, 10)
  test "a challenge is good once, for the person and the thing it was made for, and not after its term":
    check challengeBegin("c1", "ann", "get", 100, 400)
    check not challengeSpend("c1", "bob", "get", 101)             # another person: refused, and the challenge is still there
    check not challengeSpend("c1", "ann", "create", 101)
    check challengeSpend("c1", "ann", "get", 101)
    check not challengeSpend("c1", "ann", "get", 102)             # spent
    check challengeBegin("c2", "ann", "get", 100, 400)
    check not challengeSpend("c2", "ann", "get", 401)
  test "a ticket counts a try each time it is asked, runs out after the tries and after its term, and is spent once":
    check ticketBegin("h1", "ann", 100, 400)
    for i in 1 .. 5: check ticketUse("h1", 101, 5) == "ann"
    check ticketUse("h1", 101, 5) == ""                            # the sixth
    check ticketBegin("h2", "bob", 100, 400)
    check ticketUse("h2", 401, 5) == ""
    check ticketBegin("h3", "cat", 100, 400)
    check ticketSpend("h3") and not ticketSpend("h3")
  test "a person who is gone has no challenge and no ticket left":
    check challengeBegin("c3", "dan", "get", 100, 400) and ticketBegin("h4", "dan", 100, 400)
    forgetUser("dan")
    check not challengeSpend("c3", "dan", "get", 101) and ticketUse("h4", 101, 5) == ""

suite "docs/database.md 5.8 the wrong passwords are counted in the memory of the core":
  setup: resetThrottle()
  test "they are counted by name, by address and in all, within a window":
    noteFailure(1000, "ann", "10.0.0.1")
    noteFailure(1010, "ann", "10.0.0.2")
    noteFailure(1020, "bob", "10.0.0.1")
    check failuresOfName("ann", 900) == (2, 1000'i64)
    check failuresOfName("ann", 1005) == (1, 1010'i64)
    check failuresOfAddress("10.0.0.1", 900).count == 2
    check failuresOfAddress("", 900).count == 0
    check failuresAll(1015) == 1
    check failuresAll(900) == 3

suite "docs/database.md 5.3 the shim state of an attempt is in the memory of the core":
  setup: shimResetAll()
  test "a state replaces the stored one only if its event number is higher":
    check shimPut("run1", 0, 1, 3, "running", "{\"n\":3}", "channel", 50)
    check not shimPut("run1", 0, 1, 3, "running", "{}", "pod_log", 51)      # the same number: already known
    check not shimPut("run1", 0, 1, 2, "starting", "{}", "pod_log", 52)     # older news
    check shimPut("run1", 0, 1, 4, "done", "{\"n\":4}", "pod_log", 53)
    let s = shimGet("run1", 0, 1)
    check s.found and s.n == 4 and s.phase == "done" and s.json == "{\"n\":4}" and s.source == "pod_log" and s.seenAt == 53
    check not shimGet("run1", 0, 2).found and not shimGet("run2", 0, 1).found
  test "the attempts of a step are dropped together, and the run's too":
    discard shimPut("run1", 0, 1, 1, "starting", "{}", "channel", 1)
    discard shimPut("run1", 0, 2, 1, "starting", "{}", "channel", 1)
    discard shimPut("run1", 1, 1, 1, "starting", "{}", "channel", 1)
    shimDrop("run1", 0)
    check not shimGet("run1", 0, 1).found and not shimGet("run1", 0, 2).found and shimGet("run1", 1, 1).found
    shimDropRun("run1")
    check not shimGet("run1", 1, 1).found
  test "a state too long to keep still moves the event number":
    check shimPut("r", 0, 1, 1, "running", "x".repeat(jsonCap + 1), "channel", 1)
    check shimGet("r", 0, 1).n == 1 and shimGet("r", 0, 1).json == ""
    check not shimPut("r", 0, 1, 1, "running", "{}", "channel", 2)

suite "docs/database.md 12.4 M8 the heartbeat of the shims in /metrics":
  setup: shimResetAll()
  test "RUN-016 with no shim held the numbers are 0, and the page says so":
    check shimStats(1000, 30) == (held: 0, silent: 0, oldestAge: 0'i64)
    let page = renderShimMetrics(1000, 30)
    check "cinim_shim_states 0\n" in page and "cinim_shim_heartbeat_oldest_seconds 0\n" in page and "cinim_shim_silent 0\n" in page
  test "RUN-016 the number held, the age of the oldest heartbeat and how many are older than the limit; a step that ends leaves the count":
    discard shimPut("a", 0, 1, 1, "running", "{}", "channel", 990)       # 10 s ago
    discard shimPut("b", 0, 1, 1, "running", "{}", "channel", 970)       # 30 s ago: not yet silent (older than the limit is)
    discard shimPut("c", 0, 1, 1, "running", "{}", "pod_log", 900)       # 100 s ago
    check shimStats(1000, 30) == (held: 3, silent: 1, oldestAge: 100'i64)
    let page = renderShimMetrics(1000, 30)
    check "cinim_shim_states 3\n" in page and "cinim_shim_heartbeat_oldest_seconds 100\n" in page and "cinim_shim_silent 1\n" in page
    shimDrop("c", 0)
    check shimStats(1000, 30) == (held: 2, silent: 0, oldestAge: 30'i64)
  test "RUN-016 a heartbeat that is later than now (a clock that moved back) is an age of 0, never negative":
    discard shimPut("d", 0, 1, 1, "running", "{}", "channel", 2000)
    check shimStats(1000, 30).oldestAge == 0
  test "RUN-016 every line of the page is a number, as Prometheus reads it, and there is a series for no Pod":
    discard shimPut("e", 0, 1, 1, "running", "{}", "channel", 990)
    for l in renderShimMetrics(1000, 30).splitLines:
      if l.len == 0 or l[0] == '#': continue
      check l.split(' ').len == 2 and '{' notin l
      discard parseInt(l.split(' ')[1])

suite "docs/database.md 5.4 the digest of a bundle":
  test "the same script gives the same digest, another script, version of the API or module another":
    let d = bundleDigest("return 1", 1)
    check d == bundleDigest("return 1", 1) and d.len == 64
    check d != bundleDigest("return 2", 1) and d != bundleDigest("return 1", 2) and d != bundleDigest("return 1", 1, "[\"m\"]") and d != bundleDigest("return 1", 1, "[]", "5.4")
