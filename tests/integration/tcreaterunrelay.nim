## NFR-001: `createRun` when rqlite's forwarding does to a call what a cluster can do to one that is forwarded to a leader: applies it twice, loses the answer of one that was applied, or loses the
## leader between two calls (the faults that tests/integration/trqleader.nim finds by killing a leader, here made on purpose with tests/support/rqrelay.nim, so that a run does not depend on
## the moment of a kill). A run is made with its script or not made: never left with no script (it would be led with an empty one, `loadScript` in core/scheduler.nim), and a call that was
## applied twice answers what is true, the run. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils]
import common/rqlite
import core/[schema, scheduler]
import ../support/rqrelay

let url = getEnv("CINIM_RQLITE_URL")

type Made = tuple[id, state: string; scripts: int; script: string]

suite "NFR-001 createRun under what rqlite's forwarding does to a call":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let profile = c.seedDefaultProfile("cinim-default-ns")
    let port = 20000 + getCurrentProcessId() mod 1000             # below the kernel's own range (32768); asked for free by startRelay
    startRelay(port, url)
    let co = Core(rqliteUrl: "http://127.0.0.1:" & $port, profileId: profile, namespace: "cinim-default-ns")
    let sfx = newId()[^8 .. ^1]
    var n = 0
    proc tenant(): string =
      inc n
      "relay-" & sfx & "-" & $n
    proc madeFor(t: string): seq[Made] =
      ## every run of the tenant, read straight from rqlite (not through the relay), with the number of script rows it has and the script
      let rows = c.query(%*[["SELECT r.id, r.state, (SELECT count(*) FROM bundles b WHERE b.digest = r.bundle_digest) + (SELECT count(*) FROM run_live l WHERE l.run_id = r.id) - 1, " &
        "COALESCE((SELECT source FROM bundles b WHERE b.digest = r.bundle_digest), '') FROM runs r WHERE r.tenant_id = ? ORDER BY r.id", t]])["results"][0]{"values"}
      if rows != nil:
        for v in rows: result.add (v[0].getStr, v[1].getStr, v[2].getInt, v[3].getStr)
    proc tryCreate(t, script: string): tuple[id, error: string] =
      try: result.id = co.createRun(script, t, profile)
      except RqError as e: result.error = e.msg

    test "NFR-001 a call that is not changed makes the run with its script (the control of the others)":
      setRelay(url, rmPass)
      let t = tenant()
      let r = tryCreate(t, "return 'plain'")
      check r.error == ""
      check madeFor(t) == @[(r.id, "QUEUED", 1, "return 'plain'")]

    test "NFR-001 a call applied twice answers what is true: the run is made, once, with its one script":
      for part in [" INTO runs (", " INTO run_live ("]:
        setRelay(url, rmTwice, part)
        let t = tenant()
        let r = tryCreate(t, "return 'twice'")
        checkpoint "the call with " & part & " sent twice"
        check matchedCount() >= 1
        check r.error == ""
        check madeFor(t) == @[(r.id, "QUEUED", 1, "return 'twice'")]

    test "NFR-001 an answer lost after the call was applied is an error, and the run it made is whole":
      setRelay(url, rmLostAnswer, " INTO runs (")
      let t = tenant()
      let r = tryCreate(t, "return 'lost'")
      check matchedCount() >= 1
      check r.error.len > 0
      for m in madeFor(t):
        checkpoint "the run " & m.id & " has " & $m.scripts & " script rows"
        check m.scripts == 1
        check m.script == "return 'lost'"

    test "NFR-001 a call refused between the run and its script leaves no run, not a run with no script":
      setRelay(url, rmRefuse, " INTO run_live (")
      let t = tenant()
      let r = tryCreate(t, "return 'refused'")
      check matchedCount() >= 1
      check r.error.len > 0
      check madeFor(t).len == 0

    stopRelay()
