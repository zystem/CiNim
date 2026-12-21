## docs/database.md, 5.7 and 12.4 (step M5), NFR-001: the outbox, through the core's own code against a real rqlite (a cluster of two nodes: CINIM_RQLITE_URL).
## The audit: an event and its row of the outbox (topic `audit_export`) are one transaction; a sink is sent the rows after its cursor, once and in order; a row is kept until the slowest enabled sink has
## passed it. The statuses of pull requests: a run made from a repository, and each move of its state, write the row (topic `pr_status`) in the transaction of the change.
import std/[unittest, json, os, strutils, times]
import common/rqlite
import common/scriptsource
import core/[schema, scheduler, audit, auditexport, outbox]

let url = getEnv("CINIM_RQLITE_URL")

suite "NFR-001 the outbox":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns")
    let sfx = newId()[^8 .. ^1].toLowerAscii
    let t0 = getTime().toUnix()
    proc scalar(sql: string; args: varargs[string]): string =
      var st = newJArray()
      st.add %sql
      for a in args: st.add %a
      let v = c.query(%*[st])["results"][0]{"values"}
      if v == nil or v.len == 0: "" elif v[0][0].kind == JString: v[0][0].getStr else: $v[0][0]
    proc topSeq(): int64 = parseBiggestInt(scalar("SELECT COALESCE(max(seq), 0) FROM audit_events"))
    proc audited(i: int; outcome = "ok") = c.record(t0 + i, "user:ann-" & sfx, "member.set", "bob-" & sfx & "-" & $i, outcome, "dev")
    proc exportRows(): int = parseInt(scalar("SELECT count(*) FROM outbox WHERE topic = 'audit_export'"))
    proc prRow(run: string): tuple[state: string, sent: bool, attempts: int] =
      let v = c.query(%*[["SELECT payload, sent_at > 0, attempts FROM outbox WHERE topic = 'pr_status' AND key = ?", run]])["results"][0]{"values"}
      if v == nil or v.len == 0: return ("", false, 0)
      (parseJson(v[0][0].getStr)["state"].getStr, v[0][1].getInt == 1, v[0][2].getInt)
    proc prRows(run: string): int = parseInt(scalar("SELECT count(*) FROM outbox WHERE topic = 'pr_status' AND key = ?", run))
    proc fromRepo(): string =
      co.createRun("return 1", "t1", defaultProfile, source = Source(repository: "https://example.test/o-" & sfx & ".git", commit: "c".repeat(40), path: ".ci/pipeline.lua", refName: "main"))

    test "NFR-001 an event of the audit and its row of the outbox are written together, and the row is the line the export gives":
      let before = topSeq()
      let rowsBefore = exportRows()
      audited(1)
      check topSeq() == before + 1 and exportRows() == rowsBefore + 1
      check scalar("SELECT key FROM outbox WHERE topic = 'audit_export' ORDER BY id DESC LIMIT 1") == scalar("SELECT hash FROM audit_events WHERE seq = ?", $(before + 1))
      let line = scalar("SELECT payload FROM outbox WHERE topic = 'audit_export' ORDER BY id DESC LIMIT 1")
      check parseJson(line) == parseJson(c.eventsAfter(before, 1)[0].json)
    test "NFR-001 when the row of the outbox cannot be written the event is not written either, and the next event goes in once the cause is gone":
      let before = topSeq()
      discard c.execute(%*[["CREATE TRIGGER IF NOT EXISTS toutbox_refuse BEFORE INSERT ON outbox WHEN NEW.topic = 'audit_export' BEGIN SELECT RAISE(ABORT, 'refused by the test'); END"]])
      audited(2)
      check topSeq() == before                                            # `record` says it to stderr and does not fail the request; neither row is there
      discard c.execute(%*[["DROP TRIGGER toutbox_refuse"]])
      audited(3)
      check topSeq() == before + 1 and scalar("SELECT json_extract(payload, '$.id') FROM outbox WHERE topic = 'audit_export' ORDER BY id DESC LIMIT 1") == $(before + 1)
    test "NFR-001 the key of the row is the hash of the event, so a seq that is used again (the tail of the audit was deleted) does not stop the audit":
      let before = topSeq()
      audited(4)
      check scalar("SELECT key FROM outbox WHERE topic = 'audit_export' ORDER BY id DESC LIMIT 1") == scalar("SELECT hash FROM audit_events WHERE seq = ?", $(before + 1))
      # a write that fails makes the core read the head of the chain again; with the tail deleted the next event takes the seq again, and its outbox row must not meet the old one
      discard c.execute(%*[["CREATE TRIGGER IF NOT EXISTS toutbox_refuse BEFORE INSERT ON outbox WHEN NEW.topic = 'audit_export' BEGIN SELECT RAISE(ABORT, 'refused by the test'); END"]])
      audited(98)
      discard c.execute(%*[["DROP TRIGGER toutbox_refuse"]])
      discard c.execute(%*[["DELETE FROM audit_events WHERE seq = ?", $(before + 1)]])
      let rowsBefore = exportRows()
      audited(5)
      check topSeq() == before + 1 and scalar("SELECT resource FROM audit_events WHERE seq = ?", $(before + 1)) == "bob-" & sfx & "-5"
      check exportRows() == rowsBefore + 1
    test "NFR-001 a sink is sent the rows after its cursor once and in order, and a sink that is behind is given what it missed":
      discard c.execute(%*[["DELETE FROM audit_sinks"]])
      c.putSink(parseSink("late", %*{"url": "syslog+udp://127.0.0.1:9"}).sink, false)          # nobody listens: a datagram is sent and not looked for
      let cursor0 = c.listSinks()[0].cursor
      check cursor0 == parseBiggestInt(scalar("SELECT COALESCE(max(id), 0) FROM outbox WHERE topic = 'audit_export'"))
      for i in 10 .. 12: audited(i)
      let got = c.outboxAfter(cursor0, 100)
      check got.len == 3 and got[0].id < got[1].id and got[1].id < got[2].id
      for i, e in got: check parseJson(e.json)["target"].getStr == "bob-" & sfx & "-" & $(10 + i)
      check c.outboxAfter(got[1].id, 100).len == 1 and c.outboxAfter(got[2].id, 100).len == 0
      check deliverAudit(url, t0 + 20) == 3
      check c.listSinks()[0].cursor == got[2].id and deliverAudit(url, t0 + 21) == 0
    test "NFR-001 a sink that asks for the start gets the rows the outbox holds; the cursor of a new one is the newest row":
      discard c.execute(%*[["DELETE FROM audit_sinks"]])
      c.putSink(parseSink("all", %*{"url": "syslog+udp://127.0.0.1:9"}).sink, true)
      check c.listSinks()[0].cursor == 0 and c.outboxAfter(0, 1000).len == exportRows()

    test "NFR-001 a row is kept 7 days and never before the slowest enabled sink has passed it; a sink that is off holds nothing":
      discard c.execute(%*[["DELETE FROM audit_sinks"], ["DELETE FROM outbox WHERE topic = 'audit_export'"]])
      # `pruneOutbox` counts what it deletes in every topic, and the database of a worker is shared by the files that run on it one after another: the runs that other files made from a
      # repository with a date ten days back (trerun, tsourcebase, ...) left rows of `pr_status` that are due for deletion, and the first count of this test was 2 and those (found 2026-12-21:
      # 15 of them, the count was 17). The rows of the other topic are cleared first, by the code under test itself, so that the counts below are the audit's own.
      discard c.pruneOutbox(t0)
      let day = 86400'i64
      for k in 1 .. 4:
        discard c.execute(%*[["INSERT INTO outbox (tenant_id, topic, key, payload, created_at) VALUES ('', 'audit_export', ?, '{}', ?)", "k" & $k & sfx, (t0 - 10 * day + k) * 1000]])
      discard c.execute(%*[["INSERT INTO outbox (tenant_id, topic, key, payload, created_at) VALUES ('', 'audit_export', ?, '{}', ?)", "young" & sfx, (t0 - 1 * day) * 1000]])
      let ids = c.query(%*[["SELECT id FROM outbox WHERE topic = 'audit_export' ORDER BY id"]])["results"][0]["values"]
      c.putSink(parseSink("slow", %*{"url": "syslog+udp://127.0.0.1:9"}).sink, false)
      discard c.execute(%*[["UPDATE audit_sinks SET cursor = ? WHERE name = 'slow'", ids[1][0].getInt]])          # it has passed two rows
      c.putSink(parseSink("off", %*{"url": "syslog+udp://127.0.0.1:9", "enabled": false}).sink, true)             # off, at the start: holds nothing
      check c.pruneOutbox(t0) == 2 and exportRows() == 3                                                              # the two it has passed; the old rows after its cursor stay, and the young one
      check c.pruneOutbox(t0) == 0                                                                                    # nothing to delete: no second write
      discard c.execute(%*[["UPDATE audit_sinks SET cursor = ? WHERE name = 'slow'", ids[4][0].getInt]])
      check c.pruneOutbox(t0) == 2 and exportRows() == 1
      discard c.execute(%*[["DELETE FROM audit_sinks"]])
      discard c.execute(%*[["INSERT INTO outbox (tenant_id, topic, key, payload, created_at) VALUES ('', 'audit_export', ?, '{}', ?)", "old2" & sfx, (t0 - 9 * day) * 1000]])
      check c.pruneOutbox(t0) == 1 and exportRows() == 1                                                              # no enabled sink: the 7 days alone

    test "NFR-001 a run made from a repository has its row of the outbox when the run exists; a run from nowhere has none":
      let r = fromRepo()
      check prRow(r) == ("QUEUED", false, 0)
      let own = co.createRun("return 1", "t1", defaultProfile)
      check prRows(own) == 0
    test "NFR-001 each move of the state replaces the row; the end of a run and its cancel are told through the core's own code":
      let r = fromRepo()
      discard c.execute(%*[["UPDATE outbox SET sent_at = 1, attempts = 2 WHERE topic = 'pr_status' AND key = ?", r]])
      discard c.execute(%*[["UPDATE runs SET state = 'RUNNING' WHERE id = ?", r]])
      check prRow(r) == ("RUNNING", false, 0) and prRows(r) == 1
      check c.abortRun(r, t0).outcome == coAborted
      check prRow(r) == ("ABORTED", false, 0) and prRows(r) == 1
    test "NFR-001 a transaction that fails after the move of the state leaves the row as it was: both or neither":
      let r = fromRepo()
      discard c.execute(%*[["UPDATE outbox SET sent_at = 1 WHERE topic = 'pr_status' AND key = ?", r]])
      try:
        discard c.execute(%*[["UPDATE runs SET state = 'RUNNING' WHERE id = ?", r], ["INSERT INTO no_such_table VALUES (1)"]], transaction = true)
        check false
      except RqError: discard
      check prRow(r) == ("QUEUED", true, 0) and scalar("SELECT state FROM runs WHERE id = ?", r) == "QUEUED"
    test "NFR-001 pr_status rows: a sent one is kept 7 days, one never sent 3 days":
      let day = 86400'i64
      let a, b, d, e = fromRepo()
      discard c.execute(%*[["UPDATE outbox SET sent_at = 1, created_at = ? WHERE topic = 'pr_status' AND key = ?", (t0 - 8 * day) * 1000, a],
                           ["UPDATE outbox SET sent_at = 1, created_at = ? WHERE topic = 'pr_status' AND key = ?", (t0 - 6 * day) * 1000, b],
                           ["UPDATE outbox SET created_at = ? WHERE topic = 'pr_status' AND key = ?", (t0 - 4 * day) * 1000, d],
                           ["UPDATE outbox SET created_at = ? WHERE topic = 'pr_status' AND key = ?", (t0 - 2 * day) * 1000, e]])
      discard c.pruneOutbox(t0)
      check prRows(a) == 0 and prRows(b) == 1 and prRows(d) == 0 and prRows(e) == 1
