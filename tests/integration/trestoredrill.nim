## docs/database.md, section 9: the restore drill (core/restoredrill.nim) against two scratch databases of the test's own: a "live" one, which the core's schema is made in, and a "restored" one that a copy
## of the live one is loaded into (what the node that restores the backup holds). `beginDrill` gets a counter of uploads that the test moves, as the leader of rqlite would. Needs docker or rqlited.
import std/[unittest, json, os, strutils, httpclient, times]
import common/[rqlite, clock]
import core/[schema, audit, restoredrill]
import ../support/rqcluster

let why = available()

proc fileOf(url: string): string =
  var http = newHttpClient(timeout = 30000)
  defer: http.close()
  http.getContent(url & "/db/backup")

proc load(url, data: string) =
  var http = newHttpClient(timeout = 30000, headers = newHttpHeaders({"Content-Type": "application/octet-stream"}))
  defer: http.close()
  let r = http.request(url & "/db/load", httpMethod = HttpPost, body = data)
  doAssert r.code.int == 200, "the load was refused: " & r.status & " " & r.body

suite "NFR-007 the backup is restored and checked":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let base = 29000 + (getCurrentProcessId() mod 100) * 20
    var liveCl = startCluster(1, base, "dl" & $getCurrentProcessId())
    var restoredCl = startCluster(1, base + 8, "dr" & $getCurrentProcessId())
    var live = newRq(liveCl.url)
    var restored = newRq(restoredCl.url)
    migrate(live)
    discard live.execute(%*[["INSERT INTO vault_meta (key, value) VALUES ('check', 'sealed text')"]])
    for i in 1 .. 4: live.record(1_700_000_000 + i, "user:ann", "test.event", "r" & $i, "ok", "detail " & $i)

    proc sequence(values: seq[int64]): UploadCounter =
      ## the counter that answers the values in turn and then the last one: an upload is when it grows
      var i = 0
      result = proc (): tuple[known: bool, total: int64] =
        let v = values[min(i, values.high)]
        inc i
        (true, v)
    proc drill(): tuple[id: string, report: DrillReport] =
      ## a marker through a counter that grows twice, then the live database copied into the restored one, then the checks
      let b = live.beginDrill(sequence(@[5'i64, 5, 6, 6, 6, 7]), 5, pollMs = 10)
      doAssert b.ok, b.error
      load(restoredCl.url, fileOf(liveCl.url))
      (b.id, verifyRestored(live, restored, b.id, b.lagMs))

    test "NFR-007 a backup that is the live database passes every check, and the verdict goes into the marker row":
      let d = drill()
      check d.report.ok
      for ch in d.report.checks: check (ch.name, ch.ok) == (ch.name, true)
      check d.report.checks.len == 6
      live.finishDrill(d.id, d.report)
      let row = live.query(%*[["SELECT ok, finished_at > started_at, json_extract(detail, '$.checks[0].name') FROM restore_drills WHERE id = ?", d.id]])["results"][0]["values"][0]
      check row[0].getInt == 1 and row[1].getInt == 1 and row[2].getStr == "integrity_check"
    test "NFR-007 a node that is up is ready, and the command waits for it, not for ever":
      check waitReady(restoredCl.url, 5, pollMs = 100)
    test "NFR-007 the counts of the key tables are written down for the live and the restored database":
      let d = drill()
      check d.report.counts != nil and d.report.counts["audit_events"]["live"].getInt == d.report.counts["audit_events"]["restored"].getInt
      check d.report.counts["audit_events"]["restored"].getInt >= 4
    test "NFR-007 no upload after the marker: the drill says that backups are not made, and the marker row stays as the evidence":
      let b = live.beginDrill(sequence(@[5'i64]), 1, pollMs = 10)
      check not b.ok and "no backup was uploaded" in b.error and b.id.len > 0
      check live.query(%*[["SELECT count(*) FROM restore_drills WHERE id = ?", b.id]])["results"][0]["values"][0][0].getInt == 1
    test "NFR-007 only the first upload, not the second: the drill fails as well (the second is the one that holds the marker's last value)":
      let b = live.beginDrill(sequence(@[5'i64, 5, 6, 6, 6]), 1, pollMs = 10)
      check not b.ok and "after the marker was changed" in b.error
    test "NFR-007 a cluster that cannot be listed is no drill, and no marker is written":
      let before = live.query(%*[["SELECT count(*) FROM restore_drills"]])["results"][0]["values"][0][0].getInt
      let b = live.beginDrill(proc (): tuple[known: bool, total: int64] = (false, 0'i64), 1, pollMs = 10)
      check not b.ok and b.id == ""
      check live.query(%*[["SELECT count(*) FROM restore_drills"]])["results"][0]["values"][0][0].getInt == before
    test "NFR-007 a backup that has no marker (older than the drill) is refused":
      let b = live.beginDrill(sequence(@[5'i64, 5, 6, 6, 6, 7]), 5, pollMs = 10)
      doAssert b.ok
      load(restoredCl.url, fileOf(liveCl.url))
      discard restored.execute(%*[["DELETE FROM restore_drills WHERE id = ?", b.id]])
      let r = verifyRestored(live, restored, b.id, b.lagMs)
      check not r.ok
      for ch in r.checks:
        if ch.name == "marker": check not ch.ok and "not in the restored database" in ch.detail
    test "NFR-007 a backup that lacks a table of the schema, or has one the live database has not, is refused":
      let d = drill()
      discard restored.execute(%*[["DROP TABLE secrets"]])
      let r = verifyRestored(live, restored, d.id, d.report.lagMs)
      check not r.ok
      for ch in r.checks:
        if ch.name == "tables": check not ch.ok and "secrets" in ch.detail
      load(restoredCl.url, fileOf(liveCl.url))
      discard restored.execute(%*[["CREATE TABLE only_in_the_backup (a INTEGER)"]])
      let r2 = verifyRestored(live, restored, d.id, d.report.lagMs)
      for ch in r2.checks:
        if ch.name == "tables": check not ch.ok and "only_in_the_backup" in ch.detail
    test "NFR-007 a backup whose audit chain was changed is refused, and so is one with no master secret":
      let d = drill()
      discard restored.execute(%*[["UPDATE audit_events SET detail = 'changed' WHERE seq = 2"]])
      let r = verifyRestored(live, restored, d.id, d.report.lagMs)
      check not r.ok
      for ch in r.checks:
        if ch.name == "audit_chain": check not ch.ok and "record 2" in ch.detail
      load(restoredCl.url, fileOf(liveCl.url))
      discard restored.execute(%*[["DELETE FROM vault_meta"]])
      let r2 = verifyRestored(live, restored, d.id, d.report.lagMs)
      for ch in r2.checks:
        if ch.name == "vault_meta": check not ch.ok
    test "AUD-002 the chain of the audit is checked whole: a missing record, a record that does not follow, and a start that was pruned":
      load(restoredCl.url, fileOf(liveCl.url))
      let whole = restored.verifyChain()
      check whole.ok and whole.checked >= 4 and whole.firstSeq == 1 and whole.lastSeq >= 4
      discard restored.execute(%*[["DELETE FROM audit_events WHERE seq = 3"]])
      let gap = restored.verifyChain()
      check not gap.ok and "jump from 2 to 4" in gap.problem
      load(restoredCl.url, fileOf(liveCl.url))
      discard restored.execute(%*[["UPDATE audit_events SET prev_hash = 'x' WHERE seq = 3"]])
      check "record 3 does not follow" in restored.verifyChain().problem
      load(restoredCl.url, fileOf(liveCl.url))
      discard restored.execute(%*[["DELETE FROM audit_events WHERE seq < 3"]])           # the events older than the term are deleted (`prune`): the chain starts at what is kept
      let pruned = restored.verifyChain()
      check pruned.ok and pruned.firstSeq == 3
      discard restored.execute(%*[["INSERT INTO audit_events (seq, at, actor, action, prev_hash, hash) VALUES (1, 1, 'a', 'b', 'x', 'y')"]])
      check "record 1 has a prev_hash" in restored.verifyChain().problem
      discard restored.execute(%*[["DELETE FROM audit_events"]])
      check restored.verifyChain().ok                                                     # no event: nothing to be wrong
    test "NFR-007 a backup of a newer schema than the live database is refused":
      let d = drill()
      discard restored.execute(%*[["INSERT INTO schema_migrations (version, name, checksum, applied_at) VALUES (99, 'from the future', 'x', 1)"]])
      let r = verifyRestored(live, restored, d.id, d.report.lagMs)
      for ch in r.checks:
        if ch.name == "migrations": check not ch.ok and "restored step 99" in ch.detail
    test "NFR-007 the metrics: none ended yet, the last good one, and a last one that failed":
      discard live.execute(%*[["DELETE FROM restore_drills"]])
      var m = drillMetrics(live)
      check "cinim_rqlite_restore_drill_last_success_timestamp_seconds 0\n" in m and "last_ok" notin m
      let d = drill()
      live.finishDrill(d.id, d.report)
      m = drillMetrics(live)
      check "cinim_rqlite_restore_drill_last_ok 1\n" in m
      check not ("cinim_rqlite_restore_drill_last_success_timestamp_seconds 0\n" in m)
      live.finishDrill(d.id, DrillReport(ok: false, checks: @[Check(name: "marker", ok: false)]))
      let b = live.beginDrill(sequence(@[5'i64, 5, 6, 6, 6, 7]), 5, pollMs = 10)
      live.finishDrill(b.id, DrillReport(ok: false, lagMs: 1000, checks: @[Check(name: "marker", ok: false)]))
      m = drillMetrics(live)
      check "cinim_rqlite_restore_drill_last_ok 0\n" in m
    test "NFR-007 the drills older than the term are deleted when one ends":
      let b = live.beginDrill(sequence(@[5'i64, 5, 6, 6, 6, 7]), 5, pollMs = 10)
      discard live.execute(%*[["INSERT INTO restore_drills (id, started_at) VALUES ('old', ?)", nowMs() - 100 * 86400 * 1000]])
      live.finishDrill(b.id, DrillReport(ok: true, checks: @[Check(name: "x", ok: true)]))
      check live.query(%*[["SELECT count(*) FROM restore_drills WHERE id = 'old'"]])["results"][0]["values"][0][0].getInt == 0
    close(restoredCl)
    close(liveCl)
