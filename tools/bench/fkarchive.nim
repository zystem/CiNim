## The cost of DELETING the rows of finished runs (the archive and the retention of docs/database.md, section 5.5), against a cluster of rqlite that holds the history of a week:
## `--runs` finished runs are written first (as `dbload --prefill-runs` does), then the oldest `--delete` of them are removed by the core's own code, in two ways:
##   rows       `deleteRows` of core/archive.nim, which runs after a run was exported: the rows of its journal, attempts, steps, jobs and drains, in batches; then `DELETE FROM runs`
##              as the retention pass does it afterwards (the second half of the 10 statements of `deleteRun`)
##   retention  the 10 statements of `deleteRun` in one transaction, with every row of the run still there
## Time of every run's deletion is measured (mean, p50, p95, p99, max) and the totals; the report is JSON. A tool of the measurement of foreign keys (docs/load.md), not part of the program.
##   nim c -d:ssl -d:release -p:src --outdir:build tools/bench/fkarchive.nim
##   build/fkarchive --runs=3000 --delete=300 --steps=20 --nodes=3 --json=build/fkarchive.json
import std/[json, os, strutils, times, algorithm, parseopt, sequtils, math]
import common/[rqlite, clock]
import core/[schema, archive]
import ../../tests/support/rqcluster

proc prefill(c: var RqClient; runs, steps: int) =
  ## the same rows as `prefill` of dbload.nim: `runs` finished runs of `steps` steps with their job, attempts and a journal of two records for a step
  let base = nowMs() - 3 * 86400 * 1000
  var stmts = newJArray()
  proc flush(c: var RqClient) =
    if stmts.len > 0: discard c.execute(stmts, transaction = true)
    stmts = newJArray()
  for r in 0 ..< runs:
    let id = "pre" & $r
    stmts.add %*["INSERT INTO runs (id, tenant_id, state, created_at, updated_at, finished_at, version, steps_total) VALUES (?, 't1', 'OK', ?, ?, ?, 2, ?)", id, base + r, base + r, base + r + 1000, steps]
    stmts.add %*["INSERT INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, 'job-1', 'OK', 'p1')", "pj" & $r, id]
    for s in 1 .. steps:
      stmts.add %*["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at, finished_at) VALUES (?, 't1', ?, ?, ?, 'sh', 'OK', 'p1', 'alpine', 'echo hello world', '', ?, ?)",
                   "ps" & $r & "-" & $s, id, "pj" & $r, s, base + r, base + r + 900]
      stmts.add %*["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, started_at, finished_at, exit_code, termination, log_index, line_count) VALUES (?, ?, 1, 't1', ?, ?, 0, 'ok', ?, 12)", id, s, base + r, base + r + 900, "ix-" & id & "-" & $s]
      for k in 0 .. 1:
        stmts.add %*["INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, hash, created_at) VALUES (?, ?, 't1', ?, 'job_sh', ?, '0\n', ?, ?)",
                     id, (s - 1) * 2 + k, "s" & $s & "-" & $k, "m.p1[x]/job-1\talpine\t\t\tcmd" & $s & " and some more text so that a record is about as long as a real one is", "h" & $(r * 1000 + s * 2 + k), base + r]
    if stmts.len >= 1500: c.flush()
  c.flush()

proc scalar(c: var RqClient; sql: string): int64 =
  c.query(%*[[sql]])["results"][0]["values"][0][0].getBiggestInt

proc deleteRunStatements(runId: string): JsonNode =
  ## the statements of `deleteRun` in core/archive.nim (it is not exported), in its order
  %*[["DELETE FROM run_journal WHERE run_id = ?", runId], ["DELETE FROM step_attempts WHERE run_id = ?", runId], ["DELETE FROM steps WHERE run_id = ?", runId],
     ["DELETE FROM jobs WHERE run_id = ?", runId], ["DELETE FROM step_drains WHERE run_id = ?", runId], ["DELETE FROM run_live WHERE run_id = ?", runId],
     ["DELETE FROM run_approvals WHERE run_id = ?", runId], ["DELETE FROM held_logs WHERE run_id = ?", runId], ["DELETE FROM lock_waiters WHERE run_id = ?", runId],
     ["DELETE FROM runs WHERE id = ?", runId]]

proc stats(xs: seq[float]): JsonNode =
  var s = xs
  s.sort
  proc at(q: float): float = (if s.len == 0: 0.0 else: s[min(s.len - 1, int(q * float(s.len)))])
  %*{"n": s.len, "total_ms": sum(s) * 1000, "mean_ms": (if s.len == 0: 0.0 else: sum(s) / float(s.len) * 1000), "p50_ms": at(0.5) * 1000, "p95_ms": at(0.95) * 1000, "p99_ms": at(0.99) * 1000, "max_ms": at(1.0) * 1000}

proc main() =
  var runs = 3000
  var delete = 300
  var steps = 20
  var nodes = 3
  var url, jsonOut: string
  var p = initOptParser(commandLineParams())
  for kind, key, val in p.getopt():
    if kind != cmdLongOption: continue
    case key
    of "runs": runs = parseInt(val)
    of "delete": delete = parseInt(val)
    of "steps": steps = parseInt(val)
    of "nodes": nodes = parseInt(val)
    of "url": url = val
    of "json": jsonOut = val
    else: quit "unknown option --" & key, 2
  doAssert delete >= 2 and delete <= runs
  var cl: RqCluster
  var started = false
  if url.len == 0:
    let why = available()
    if why.len > 0: quit "fkarchive: " & why, 2
    let base = 27100 + (getCurrentProcessId() mod 40) * 12
    cl = startCluster(nodes, base, "arch" & $getCurrentProcessId())
    started = true
    url = cl.url
  defer:
    if started: close(cl)
  var c = newRq(url, timeoutMs = 120000)
  migrate(c)
  let t0 = epochTime()
  c.prefill(runs, steps)
  let prefillSeconds = epochTime() - t0
  let before = %*{"runs": c.scalar("SELECT count(*) FROM runs"), "steps": c.scalar("SELECT count(*) FROM steps"), "journal": c.scalar("SELECT count(*) FROM run_journal"),
                  "attempts": c.scalar("SELECT count(*) FROM step_attempts"), "foreign_keys_in_schema": c.scalar("SELECT count(*) FROM sqlite_schema, pragma_foreign_key_list(sqlite_schema.name) WHERE sqlite_schema.type = 'table'")}
  echo "prefilled ", runs, " runs in ", prefillSeconds.formatFloat(ffDecimal, 1), " s: ", before

  let half = delete div 2
  # the first half: the way after an export (rows, then the run itself); the second half: the retention in one transaction
  for r in 0 ..< delete:
    discard c.execute(%*[["UPDATE runs SET archived_at = ?, archive_store = 's', archive_key = ? WHERE id = ?", nowMs(), "k" & $r, "pre" & $r]])
  var rowsTimes, parentTimes, retentionTimes: seq[float]
  var rowsDeleted = 0
  for r in 0 ..< half:
    let id = "pre" & $r
    let t1 = epochTime()
    rowsDeleted += c.deleteRows(id)
    rowsTimes.add epochTime() - t1
    let t2 = epochTime()
    discard c.execute(deleteRunStatements(id), transaction = true)
    parentTimes.add epochTime() - t2
  for r in half ..< delete:
    let t3 = epochTime()
    discard c.execute(deleteRunStatements("pre" & $r), transaction = true)
    retentionTimes.add epochTime() - t3
  let after = %*{"runs": c.scalar("SELECT count(*) FROM runs"), "steps": c.scalar("SELECT count(*) FROM steps")}
  let report = %*{"runs": runs, "steps": steps, "delete": delete, "nodes": nodes, "prefill_seconds": prefillSeconds, "before": before, "after": after, "rows_deleted_by_deleteRows": rowsDeleted,
                  "deleteRows": stats(rowsTimes), "then_the_run_row": stats(parentTimes), "retention_one_transaction": stats(retentionTimes)}
  echo pretty(report)
  if jsonOut.len > 0: writeFile(jsonOut, pretty(report))

main()
