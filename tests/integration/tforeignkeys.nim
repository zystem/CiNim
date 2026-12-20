## docs/database.md, 12.4 (step M7) and section 15 item 11, NFR-010: the foreign keys through the client of rqlite, on a cluster of two nodes that the test starts itself (the database must be at schema 7 when the
## step runs, and the cluster of a worker is already at the newest). A database of schema 7 with history migrates to 8 with the same counts of rows in every table, a row with no parent is refused after it, and the
## deletion of a run in the order of the archive leaves no child; one with an orphan row is stopped with the count and is unchanged, and goes through when the orphan is gone. The size of the history is
## CINIM_FK_RUNS runs of 20 steps (600 by default; 3000 is about the history of a day and a half at the rate of the load tool), and the time of the step is printed.
import std/[unittest, json, os, strutils, times, algorithm]
import common/rqlite
import core/[schema, migrate, archive, objectstore]
import ../support/rqcluster

let runs = try: parseInt(getEnv("CINIM_FK_RUNS", "600")) except ValueError: 600
const steps = 20

suite "NFR-010 the foreign keys through rqlite":
  let why = available()
  if why.len > 0:
    echo "  skipped: ", why
  else:
    var cl = startCluster(2, 27300 + (getCurrentProcessId() mod 40) * 12, "fk" & $getCurrentProcessId())
    defer: close(cl)
    var c = newRq(cl.url, timeoutMs = 600000)
    let upTo7 = migrations[0 .. 6]
    migrate(c, upTo7)
    proc scalar(sql: string; args: varargs[string]): string =
      var st = newJArray()
      st.add %sql
      for a in args: st.add %a
      let v = c.query(%*[st])["results"][0]{"values"}
      if v == nil or v.len == 0: "" elif v[0][0].kind == JString: v[0][0].getStr else: $v[0][0]
    const tablesOf = ["runs", "jobs", "steps", "step_attempts", "run_live", "run_journal", "step_drains", "run_approvals", "held_logs", "lock_waiters"]
    proc counts(): seq[string] =
      for t in tablesOf: result.add t & "=" & scalar("SELECT count(*) FROM " & t)
    proc keysCount(): int = parseInt(scalar("SELECT count(*) FROM sqlite_schema m, pragma_foreign_key_list(m.name) f WHERE m.type = 'table' AND f.seq = 0"))

    # the history: finished runs with a job, their steps, attempts and journal, and a few live rows, approvals and waiters of runs that are not finished
    var stmts = newJArray()
    proc flush() =
      if stmts.len > 0: discard c.execute(stmts, transaction = true)
      stmts = newJArray()
    for r in 0 ..< runs:
      let id = "h" & $r
      let live = r mod 50 == 0
      stmts.add %*["INSERT INTO runs (id, tenant_id, state, created_at, updated_at, finished_at, version, steps_total) VALUES (?, 't1', ?, ?, ?, ?, 2, ?)", id, (if live: "RUNNING" else: "OK"), 1000 + r, 1000 + r, 2000 + r, steps]
      stmts.add %*["INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, 'job-1', 'OK', 'p1')", "hj" & $r, id]
      for s in 1 .. steps:
        stmts.add %*["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at, finished_at) VALUES (?, 't1', ?, ?, ?, 'sh', 'OK', 'p1', 'alpine', 'echo hello', '', 1, 2)", "hs" & $r & "-" & $s, id, "hj" & $r, s]
        stmts.add %*["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, started_at, finished_at, exit_code, termination, log_index, line_count) VALUES (?, ?, 1, 't1', 1, 2, 0, 'ok', ?, 12)", id, s, "ix" & $r]
        for k in 0 .. 1:
          stmts.add %*["INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, hash, created_at) VALUES (?, ?, 't1', ?, 'job_sh', 'payload of a record about as long as a real one is', '0', ?, 1)", id, (s - 1) * 2 + k, "s" & $s & "-" & $k, "hash" & $r & "-" & $s & "-" & $k]
        stmts.add %*["INSERT INTO step_drains (run_id, ordinal, attempt, tenant_id, profile_id, created_at, updated_at) VALUES (?, ?, 1, 't1', 'p1', 1, 1)", id, s]
      if live:
        stmts.add %*["INSERT INTO run_live (run_id, tenant_id, profile_id, journal_seq, journal_tip) VALUES (?, 't1', 'p1', 40, 'tip')", id]
        stmts.add %*["INSERT INTO run_approvals (run_id, user_name, tenant_id, decision, at) VALUES (?, 'ann', 't1', 'approve', 1)", id]
        stmts.add %*["INSERT INTO lock_waiters (run_id, tenant_id, profile_id, name, call_key, payload, since) VALUES (?, 't1', 'p1', 'n', 'k', 'p', 1)", id]
        stmts.add %*["INSERT INTO held_logs (run_id, ordinal, attempt, tenant_id, s3_key, created_at) VALUES (?, 1, 1, 't1', 'k', 1)", id]
      if stmts.len >= 1500: flush()
    flush()
    let before = counts()
    check keysCount() == 0

    test "NFR-010 a database with one row that has no parent is stopped with the count of such rows, and is as it was":
      discard c.execute(%*[["INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES ('orphan-1', 't1', 'no-such-run', 'k', 'OK', 'p')"],
                           ["INSERT INTO run_journal (run_id, seq, tenant_id, kind, payload, result, created_at) VALUES ('no-such-run', 1, 't1', 'k', 'p', 'r', 1)"],
                           ["INSERT INTO run_journal (run_id, seq, tenant_id, kind, payload, result, created_at) VALUES ('no-such-run', 2, 't1', 'k', 'p', 'r', 1)"]], transaction = true)
      let mid = counts()
      var said = ""
      try:
        migrate(c)
        check false
      except SchemaError as e: said = e.msg
      check "jobs.run_id has no run: 1" in said and "run_journal.run_id has no run: 2" in said and "Nothing was changed" in said
      check counts() == mid and keysCount() == 0
      check scalar("SELECT count(*) FROM schema_migrations WHERE version = 8") == "0"
      check scalar("SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name LIKE '%!_new' ESCAPE '!'") == "0"
      discard c.execute(%*[["DELETE FROM run_journal WHERE run_id = 'no-such-run'"], ["DELETE FROM jobs WHERE id = 'orphan-1'"]], transaction = true)
      check counts() == before

    test "NFR-010 the history goes through the rebuild with the same count of rows in every table, and the step says how long it took":
      let t0 = epochTime()
      migrate(c)
      let took = epochTime() - t0
      echo "  migration 8 on ", before, " took ", took.formatFloat(ffDecimal, 1), " s"
      var after = counts()
      check scalar("SELECT count(*) FROM schema_migrations WHERE version = 8") == "1"
      for i in 0 ..< before.len: check after[i] == before[i]
      check keysCount() == 10 + 1                                        # the ten of this step, and the one of `user_mfa_recovery` (migration 10, which the same migrate(c) ran)
      check scalar("SELECT count(*) FROM pragma_foreign_key_check") == "0"
      check scalar("SELECT count(*) FROM pragma_table_info('run_live') WHERE name = 'status_sent'") == "0"
      migrate(c)                                                         # a second time: nothing to do, nothing changed
      check counts() == before

    test "NFR-010 a row with no parent is refused, and so is the deletion of a parent that has children; the order of the archive deletes a run and leaves nothing of it":
      expect RqError: discard c.execute(%*[["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, created_at) VALUES ('x', 't1', 'h1', 'no-job', 99, 'sh', 'OK', 'p', 'i', 'c', 1)"]])
      expect RqError: discard c.execute(%*[["INSERT INTO run_approvals (run_id, user_name, tenant_id, decision, at) VALUES ('no-such-run', 'ann', 't1', 'approve', 1)"]])
      expect RqError: discard c.execute(%*[["DELETE FROM runs WHERE id = 'h1'"]])
      expect RqError: discard c.execute(%*[["DELETE FROM jobs WHERE id = 'hj1'"]])
      check counts() == before
      let id = "h2"
      var order = newJArray()
      for t in ["run_journal", "step_attempts", "steps", "jobs", "step_drains", "run_live", "run_approvals", "held_logs", "lock_waiters"]:
        order.add %*["DELETE FROM " & t & " WHERE run_id = ?", id]
      order.add %*["DELETE FROM runs WHERE id = ?", id]
      discard c.execute(order, transaction = true)
      for t in tablesOf:
        check scalar("SELECT count(*) FROM " & t & " WHERE " & (if t == "runs": "id" else: "run_id") & " = ?", id) == "0"
      check scalar("SELECT count(*) FROM runs WHERE id = 'h3'") == "1" and scalar("SELECT count(*) FROM steps WHERE run_id = 'h3'") == $steps

    test "NFR-010 the trigger of step M4 and the guard of the journal work over the rebuilt tables":
      discard c.execute(%*[["UPDATE runs SET state = 'OK' WHERE id = 'h0'"]])
      check scalar("SELECT count(*) FROM run_live WHERE run_id = 'h0'") == "0" and scalar("SELECT steps_total FROM runs WHERE id = 'h0'") == $steps
      check scalar("SELECT count(*) FROM sqlite_schema WHERE type = 'trigger' AND name IN ('runs_end', 'journal_guard_check')") == "2"

    test "NFR-010 the purge of an organisation's runs (core/archive.nim) deletes a run that is still live, with every child, and the keys do not stop it":
      discard c.execute(%*[["INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES ('p1', 'tpurge', 'RUNNING', 1, 1)"],
                           ["INSERT INTO run_live (run_id, tenant_id, profile_id) VALUES ('p1', 'tpurge', 'p')"],
                           ["INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES ('pj', 'tpurge', 'p1', 'job-1', 'RUNNING', 'p')"],
                           ["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, created_at) VALUES ('ps', 'tpurge', 'p1', 'pj', 1, 'sh', 'RUNNING', 'p', 'i', 'c', 1)"],
                           ["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id) VALUES ('p1', 1, 1, 'tpurge')"],
                           ["INSERT INTO run_journal (run_id, seq, tenant_id, kind, payload, result, created_at) VALUES ('p1', 1, 'tpurge', 'k', 'p', 'r', 1)"],
                           ["INSERT INTO run_approvals (run_id, user_name, tenant_id, decision, at) VALUES ('p1', 'ann', 'tpurge', 'approve', 1)"],
                           ["INSERT INTO lock_waiters (run_id, tenant_id, profile_id, name, call_key, payload, since) VALUES ('p1', 'tpurge', 'p', 'n', 'k', 'p', 1)"]], transaction = true)
      let gone = c.purgeTenantRuns(newStoreSet(), "tpurge")
      check gone.deleted == 1 and gone.failed == 0
      for t in tablesOf:
        check scalar("SELECT count(*) FROM " & t & " WHERE tenant_id = 'tpurge'") == "0"
