## docs/database.md, 12.4 (step M8, item 3), PIP-015 (docs/parallel.md section 11): the retry of a run that was archived is a new run made from its archive (`core/rerun.nim`). Here the part
## that needs no database: migration 9 (`runs.retry_of`) on SQLite in memory, and `planRerun`, which says which steps and which records of the journal the new run takes. The whole retry
## against a real rqlite and a store is tests/integration/trerun.nim.
import std/[unittest, json, strutils, sequtils, options]
import db_connector/db_sqlite
import core/[schema, schemav9, migrate, rerun, archive, journalchain]
import executor/[sandbox, replay]
import executor/journal as ej

proc upTo(n: int): DbConn =
  result = open(":memory:", "", "", "")
  for m in migrations:
    if m.version <= n:
      for col in m.addColumns: result.exec(sql("ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition))
      for st in m.statements: result.exec(sql(st))

proc step(ordinal: int; state: string; retries = 0; opts = ""): JsonNode =
  %*{"ordinal": ordinal, "state": state, "retries": retries, "opts": opts}

proc rec(at: int; key, kind, payload, outcome: string): JsonNode =
  %*{"seq": at, "call_key": key, "kind": kind, "payload": payload, "result": outcome}

proc viewOf(steps, journal: seq[JsonNode]): ArchiveView =
  ArchiveView(found: true, ok: true, steps: steps, journal: journal)

proc keys(p: RerunPlan): seq[string] = p.journal.mapIt(it.key)

suite "docs/database.md 12.4 M8 migration 9: runs.retry_of":
  test "the step is number 9, it follows migration 8, and the core runs all nine":
    check v9.version == 9 and migrations.len >= 9 and migrations[8].version == 9
  test "NFR-010 the step's checksum does not change after it was released: a change is a new step (docs/database.md, section 7)":
    check v9.checksum == "301f1853f259625a1c2b32b9e889977cd31ab3521478a62676b7ece49c1e8d83"
  test "a run has no retry_of unless it says so, and the partial index holds only the runs that are retries":
    let db = upTo(9)
    db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at) VALUES ('a', 't1', 'FAILED', 1, 1)")
    db.exec(sql"INSERT INTO runs (id, tenant_id, state, created_at, updated_at, retry_of) VALUES ('b', 't1', 'QUEUED', 2, 2, 'a')")
    check db.getValue(sql"SELECT retry_of FROM runs WHERE id = 'a'") == ""
    check db.getValue(sql"SELECT retry_of FROM runs WHERE id = 'b'") == "a"
    check db.getValue(sql"SELECT sql FROM sqlite_schema WHERE name = 'runs_retry_of'").contains("WHERE retry_of <> ''")
    check db.getValue(sql"SELECT count(*) FROM runs WHERE retry_of = 'a'") == "1"

suite "PIP-015 what a retry of an archived run takes (planRerun)":
  test "a step that succeeded is taken with its record, a step that failed is not, and the records of a decision of the old run are left out":
    let v = viewOf(@[step(0, "OK"), step(1, "FAILED")],
      @[rec(0, "params#0", "params", "{}", "{}"), rec(1, "s0", "job_sh", "p0", "0\n"), rec(2, "now#0", "now", "", "100"), rec(3, "s1", "job_sh", "p1", "1\n"),
        rec(4, "par_cancel#0", "par_cancel", "x", "y"), rec(5, "lock#0", "lock", "l", ""), rec(6, "unlock#0", "unlock", "l", ""), rec(7, "retry#0", "retry", "[\"s1\"]", ""),
        rec(8, "verify#0", "verify", "", "ok"), rec(9, "registry#0", "registry", "gh", "t")])
    let p = planRerun(v)
    check p.failed and p.reused == @[0] and p.rerun == @[1] and p.withFiles.len == 0
    check p.keys == @["params#0", "s0", "now#0"]
  test "the new journal is numbered from 0, chained from the first record, and checks like any journal":
    let v = viewOf(@[step(0, "OK"), step(1, "FAILED")], @[rec(3, "params#0", "params", "{}", "{}"), rec(7, "s0", "job_sh", "p0", "0\n"), rec(9, "s1", "job_sh", "p1", "1\n")])
    let p = planRerun(v)
    check p.journal.mapIt(it.seq) == @[0, 1]
    check checkChain(p.journal, p.journal[^1].hash).verdict == cvOk
    check p.journal[0].hash.len == 64 and p.journal[0].hash == chainHash("", journalchain.Row(seq: 0, key: "params#0", kind: "params", payload: "{}", result: "{}"))
    check checkChain(p.journal, "not the tip").verdict == cvBroken
  test "a step that succeeded only after it was retried in place is taken under the key of a first answer, with the answer it ended with":
    let v = viewOf(@[step(0, "OK", retries = 1), step(1, "FAILED")],
      @[rec(0, "s0", "job_sh", "p0", "1\n"), rec(1, "s1", "job_sh", "p1", "1\n"), rec(2, "retry#0", "retry", "[\"s0\"]", ""), rec(3, "s0~1", "job_sh", "p0", "0\n")])
    let p = planRerun(v)
    check p.keys == @["s0"] and p.journal[0].result == "0\n"
  test "a step that was cancelled is run again like one that failed, and a cancelled step alone is not a failure":
    let v = viewOf(@[step(0, "OK"), step(1, "FAILED"), step(2, "ABORTED")],
      @[rec(0, "s0", "job_sh", "p0", "0\n"), rec(1, "s1", "job_sh", "p1", "1\n"), rec(2, "s2", "job_sh", "p2", "~canceled:x")])
    let p = planRerun(v)
    check p.failed and p.reused == @[0] and p.rerun == @[1, 2] and p.keys == @["s0"]
    check not planRerun(viewOf(@[step(0, "OK"), step(1, "ABORTED")], @[rec(0, "s0", "job_sh", "p0", "0\n")])).failed
  test "a lost step and a step that timed out count as failed":
    check planRerun(viewOf(@[step(0, "LOST")], @[])).failed
    check planRerun(viewOf(@[step(0, "TIMED_OUT")], @[])).failed
  test "a run in which no step failed (the script ended it) has nothing to run again":
    let p = planRerun(viewOf(@[step(0, "OK")], @[rec(0, "s0", "job_sh", "p0", "0\n")]))
    check not p.failed and p.reused == @[0]
  test "a step that succeeded and declares artifacts is named, so that the retry can refuse it":
    let v = viewOf(@[step(0, "OK", opts = """{"artifacts": {"upload": ["out/app"]}}"""), step(1, "OK", opts = """{"artifacts": {}}"""), step(2, "FAILED")], @[])
    check planRerun(v).withFiles == @[0]
  test "a row of the journal with a negative seq (the old place of the bundle) is not taken":
    let p = planRerun(viewOf(@[step(0, "FAILED")], @[rec(-1, "bundle", "params", "x", "y"), rec(0, "params#0", "params", "{}", "{}")]))
    check p.keys == @["params#0"]
  test "the records that a replay must answer alike are taken: params, now, random, sleep and the child runs of ci.trigger":
    let rows = takenKinds.toSeq.mapIt(rec(0, it & "#0", it, "p", "r"))
    let p = planRerun(viewOf(@[step(0, "FAILED")], rows))
    check p.journal.mapIt(it.kind) == @takenKinds

const threeSteps = """
return ci.pipeline({
  main = function(run)
    ci.single['01']{ image = "a", body = function(j) j:run(step.sh['1']{ cmd = "build" })  end }
    ci.single['02']{ image = "a", body = function(j) j:run(step.sh['1']{ cmd = "test" })  end }
    ci.single['03']{ image = "a", body = function(j) j:run(step.sh['1']{ cmd = "push" })  end }
    return "done"
  end,
})
"""

suite "PIP-015 the new journal is the one a replay can use (planRerun with the executor)":
  test "the script that failed at its second step, run again from the new journal, asks the host for the second and the third step only; the first is answered from the journal":
    # the old run: the host fails "test"
    var asked: seq[string]
    proc oldHost(seq: int; kind, payload: string): Option[string] =
      if kind == "job_sh":
        let cmd = payload.split('\t', 4)[4]
        return some(if cmd == "test": "1\n" else: "0\n")
      some("")
    var sb = newSandbox()
    var first = ej.Journal()
    check sb.execute(first, threeSteps, oldHost, runId = "s1_old").code == "script_error"
    check first.entries.len == 2 and first.entries.allIt(it.kind == "job_sh")           # the third step was never reached
    # the archive of it: the journal and the steps that the archive keeps
    var steps: seq[JsonNode]
    var rows: seq[JsonNode]
    for e in first.entries:
      let ordinal = e.key[1 .. ^1].parseInt
      steps.add step(ordinal, if e.result.startsWith("0"): "OK" else: "FAILED")
      rows.add rec(e.seq, e.key, e.kind, e.payload, e.result)
    let plan = planRerun(viewOf(steps, rows))
    check plan.failed and plan.reused.len == 1 and plan.rerun.len == 1
    # the new run: its journal is the plan's, read by the executor as any journal
    var second = ej.Journal()
    for r in plan.journal: second.entries.add ej.Entry(seq: r.seq, key: r.key, kind: r.kind, payload: r.payload, result: r.result, hash: r.hash)
    check second.verify()
    proc newHost(seq: int; kind, payload: string): Option[string] =
      if kind == "job_sh": asked.add payload.split('\t', 4)[4]
      some("0\n")
    var sb2 = newSandbox()
    let res = sb2.execute(second, threeSteps, newHost, runId = "s1_new")
    check res.code == "ok" and res.value == "done"
    check asked == @["test", "push"]                            # build is not run again
