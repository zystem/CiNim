## PIP-015 (docs/parallel.md section 11), docs/database.md 12.4 step M8 item 3: a run that was archived cannot be run again where it is, so `rerunArchived` (core/rerun.nim) makes a **new** run from its
## verified archive: the steps that succeeded are taken as they were, the ones that failed run again. Against a real rqlite and a store in memory. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, tables, strutils, times, sequtils]
import common/[rqlite, storagebackend, scriptsource]
import core/[schema, scheduler, archive, objectstore, journaldb, journalchain, rerun]

type MemStore = ref object of ObjectBackend
  objects: Table[string, string]
  garble: bool                             # a read gives other bytes than were put

method putObject(b: MemStore; key, data: string): Outcome =
  b.objects[key] = data
  done()
method objectSize(b: MemStore; key: string): tuple[res: Outcome, size: int64] =
  if key notin b.objects: return (fail("no such object"), -1'i64)
  (done(), int64(b.objects[key].len))
method readRange(b: MemStore; key: string; offset, length: int64): tuple[res: Outcome, data: string] =
  if key notin b.objects: return (fail("no such object"), "")
  var d = b.objects[key][int(offset) ..< int(min(offset + length, int64(b.objects[key].len)))]
  if b.garble and d.len > 0: d[d.len div 2] = char(ord(d[d.len div 2]) xor 1)
  (done(), d)
method deleteObject(b: MemStore; key: string): Outcome =
  if key notin b.objects: return fail("no such object")
  b.objects.del key
  done()

let url = getEnv("CINIM_RQLITE_URL")

suite "PIP-015 a retry of an archived run is a new run":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns")
    let day = 86400'i64
    let now = getTime().toUnix()
    let shard = Terms(archiveAfterDays: 7, runRetentionDays: 90)
    proc rowOf(q: string; args: seq[JsonNode]): JsonNode =
      var st = newJArray()
      st.add %q
      for a in args: st.add a
      let v = c.query(%*[st])["results"][0]{"values"}
      if v == nil or v.len == 0: newJNull() else: v[0]
    proc one(q: string; args: varargs[JsonNode, `%`]): JsonNode = rowOf(q, @args)
    proc rows(q: string; args: varargs[JsonNode, `%`]): int = rowOf(q, @args)[0].getInt           # not `count`: strutils has one, and it would take the call
    proc addStep(run: string; ordinal: int; state: string; exit = 0; opts = ""; retries = 0) =
      discard c.execute(%*[["INSERT OR IGNORE INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, 't1', ?, ?, 'RUNNING', ?)", newId(), run, "job-" & $(ordinal + 1), defaultProfile]])
      discard c.execute(%*[["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, retries, attempt, created_at, finished_at) " &
        "VALUES (?, 't1', ?, (SELECT id FROM jobs WHERE run_id = ? AND key = ?), ?, 'sh', ?, ?, 'alpine', ?, ?, ?, ?, 1, 1)", newId(), run, run, "job-" & $(ordinal + 1), ordinal, state, defaultProfile, "cmd" & $ordinal, opts, retries, retries + 1],
        ["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, exit_code, log_index, line_count) VALUES (?, ?, ?, 't1', ?, ?, 3)", run, ordinal, retries + 1, exit, "stream-" & run & "-" & $ordinal]])
    proc payloadOf(ordinal: int): string = "job-" & $(ordinal + 1) & "\talpine\t\t\tcmd" & $ordinal
    proc ended(steps: seq[string] = @["OK", "FAILED", "OK"]; state = "FAILED"; opts = ""): string =
      ## a run from a repository, trusted, that ended 10 days ago: step i has the state steps[i] (a failed step has no successor here: the third is `OK` so that a step after the failure is also taken)
      result = co.createRun("return 'script " & newId() & "'", "t1", defaultProfile, params = @[("target", "prod")], groupId = "", source = Source(repository: "https://example.test/r.git", commit: "c0ffee", path: ".ci/p.lua", refName: "main"), actor = "user:bob")
      discard c.execute(%*[["UPDATE runs SET trusted = 1 WHERE id = ?", result]])
      discard c.appendRow(result, "params#0", "params", "{}", "{}")
      for i, st in steps:
        addStep(result, i, st, (if st == "FAILED": 1 else: 0), (if i == 0: opts else: ""))
        discard c.appendRow(result, "s" & $i, "job_sh", payloadOf(i), (if st == "FAILED": "1\n" else: "0\n"))
      discard c.appendRow(result, "par_cancel#0", "par_cancel", "x", "y")
      discard c.execute(%*[["UPDATE runs SET state = ?, finished_at = ?, updated_at = ? WHERE id = ?", state, (now - 10 * day) * 1000, (now - 10 * day) * 1000, result]])
    proc archived(run: string; be: MemStore) =
      var stores = initTable[string, string]()
      doAssert c.exportRun(fixedStoreSet(be), run, now, stores) == eoDone
      doAssert c.deleteRows(run) > 0                  # as the pass does once the pointer is published: the rows of the run are gone, only the archive has them
    proc newStore(): MemStore = MemStore(objects: initTable[string, string]())
    proc again(run: string; be: MemStore; actor = "user:ann"): RerunResult = c.rerunArchived(fixedStoreSet(be), run, actor, now)

    test "the failed run that was archived is run again as a new run: the script, parameters, source, project and trusted are the old run's, the actor is who retries, there is no approval":
      let be = newStore()
      let old = ended()
      archived(old, be)
      let res = again(old, be)
      check res.outcome == rrMade and res.runId.len > 0 and res.runId != old
      let n = one("SELECT tenant_id, group_id, actor_id, profile_id, bundle_digest, source_repository, source_commit, source_path, source_ref, params, trusted, approval_required, state, retry_of, trigger_id, parent_run_id, finished_at, verified FROM runs WHERE id = ?", res.runId)
      let o = one("SELECT tenant_id, group_id, actor_id, profile_id, bundle_digest, source_repository, source_commit, source_path, source_ref, params, trusted, approval_required, state, retry_of, trigger_id, parent_run_id, finished_at, verified FROM runs WHERE id = ?", old)
      check n[0 .. 1] == o[0 .. 1] and n[3 .. 11] == o[3 .. 11]
      check n[2].getStr == "user:ann" and n[12].getStr == "QUEUED" and n[13].getStr == old and n[10].getInt == 1 and n[11].getInt == 0
      check n[14].getStr == "" and n[15].getStr == "" and n[16].getInt == 0 and n[17].getInt == 0
      check rows("SELECT count(*) FROM bundles WHERE digest = ?", n[4].getStr) == 1
    test "the steps that succeeded are taken (their rows, with their attempts and the stream of their log), the one that failed is not, and the new run keeps the old one's totals out of it":
      let be = newStore()
      let old = ended()
      archived(old, be)
      let res = again(old, be)
      check res.reused == @[0, 2] and res.rerun == @[1]
      check c.query(%*[["SELECT ordinal, state, attempt, retries FROM steps WHERE run_id = ? ORDER BY ordinal", res.runId]])["results"][0]["values"] == %*[[0, "OK", 1, 0], [2, "OK", 1, 0]]
      check c.query(%*[["SELECT ordinal, attempt, log_index, line_count, exit_code FROM step_attempts WHERE run_id = ? ORDER BY ordinal", res.runId]])["results"][0]["values"] ==
        %*[[0, 1, "stream-" & old & "-0", 3, 0], [2, 1, "stream-" & old & "-2", 3, 0]]
      check rows("SELECT count(*) FROM jobs WHERE run_id = ?", res.runId) == 2
      check rows("SELECT count(*) FROM steps s JOIN jobs j ON j.id = s.job_id WHERE s.run_id = ? AND j.run_id = s.run_id", res.runId) == 2           # the jobs are the new run's own
    test "the journal of the new run holds the params and the steps that succeeded under the first key, nothing of the failed step or of a decision of the old run, and its chain checks; the live row has its position and tip":
      let be = newStore()
      let old = ended()
      archived(old, be)
      let res = again(old, be)
      let rows = c.readRows(res.runId)
      check rows.mapIt(it.key) == @["params#0", "s0", "s2"] and rows.mapIt(it.seq) == @[0, 1, 2]
      check rows[1].payload == payloadOf(0) and rows[1].result == "0\n"
      let v = c.verifyJournal(res.runId)
      check v.check.verdict == cvOk
      check one("SELECT journal_seq, journal_tip FROM run_live WHERE run_id = ?", res.runId) == %*[3, rows[^1].hash]
    test "the old run is not touched: it stays archived and ended, with its pointer":
      let be = newStore()
      let old = ended()
      archived(old, be)
      let before = one("SELECT state, archived_at, archive_key, archive_sha256, version, finished_at FROM runs WHERE id = ?", old)
      discard again(old, be)
      check one("SELECT state, archived_at, archive_key, archive_sha256, version, finished_at FROM runs WHERE id = ?", old) == before
      check rows("SELECT count(*) FROM run_journal WHERE run_id = ?", old) == 0
    test "a step that succeeded after it was retried in place is taken under the key of a first answer":
      let be = newStore()
      let old = co.createRun("return 'x " & newId() & "'", "t1", defaultProfile)
      addStep(old, 0, "OK", retries = 1)
      addStep(old, 1, "FAILED", 1)
      discard c.appendRow(old, "s0", "job_sh", payloadOf(0), "1\n")
      discard c.appendRow(old, "s1", "job_sh", payloadOf(1), "1\n")
      discard c.appendRow(old, "retry#0", "retry", "[\"s0\"]", "")
      discard c.appendRow(old, "s0~1", "job_sh", payloadOf(0), "0\n")
      discard c.execute(%*[["UPDATE runs SET state = 'FAILED', finished_at = ?, updated_at = ? WHERE id = ?", (now - 10 * day) * 1000, (now - 10 * day) * 1000, old]])
      archived(old, be)
      let res = again(old, be)
      check res.outcome == rrMade
      let rows = c.readRows(res.runId)
      check rows.mapIt(it.key) == @["s0"] and rows[0].result == "0\n"
      check one("SELECT retries, attempt FROM steps WHERE run_id = ? AND ordinal = 0", res.runId) == %*[0, 2]
    test "the script is taken from the archive when the table of bundles no longer has it":
      let be = newStore()
      let old = ended()
      archived(old, be)
      let digest = one("SELECT bundle_digest FROM runs WHERE id = ?", old)[0].getStr
      discard c.execute(%*[["DELETE FROM bundles WHERE digest = ?", digest]])
      let res = again(old, be)
      check res.outcome == rrMade and rows("SELECT count(*) FROM bundles WHERE digest = ?", digest) == 1
    test "a retry that is under way is not made twice; when the new run has ended, the old one may be retried again":
      let be = newStore()
      let old = ended()
      archived(old, be)
      let first = again(old, be)
      check first.outcome == rrMade
      check again(old, be).outcome == rrAlreadyRetrying
      check rows("SELECT count(*) FROM runs WHERE retry_of = ?", old) == 1
      discard c.execute(%*[["UPDATE runs SET state = 'FAILED', finished_at = ?, updated_at = ? WHERE id = ?", now * 1000, now * 1000, first.runId]])
      let third = again(old, be)
      check third.outcome == rrMade and third.runId != first.runId
    test "a run that was not archived, one that ended OK, one in which no step failed, one that was stopped: nothing is made":
      let be = newStore()
      let live = ended()
      check again(live, be).outcome == rrNotArchived
      let ok = ended(@["OK", "OK"], state = "OK")
      archived(ok, be)
      check again(ok, be) .outcome == rrNotRetryable
      let script = ended(@["OK", "OK"])
      archived(script, be)
      check again(script, be).outcome == rrNothingToRetry
      let stopped = ended(state = "ABORTED")
      archived(stopped, be)
      check again(stopped, be).outcome == rrNotRetryable
      check rows("SELECT count(*) FROM runs WHERE retry_of IN (?, ?, ?, ?)", live, ok, script, stopped) == 0
    test "an archive that is damaged is not used: nothing is made, and the problem is told":
      let be = newStore()
      let old = ended()
      archived(old, be)
      be.garble = true
      let res = again(old, be)
      check res.outcome == rrArchiveBad and "damaged" in res.why
      check rows("SELECT count(*) FROM runs WHERE retry_of = ?", old) == 0
    test "a step that succeeded and declares artifacts, or has an artifact in the store, refuses the retry: the files are not in a new run":
      let be = newStore()
      let declared = ended(opts = """{"artifacts": {"upload": ["out/app"]}}""")
      archived(declared, be)
      check again(declared, be).outcome == rrNeedsFiles
      let stored = ended()
      discard c.execute(%*[["INSERT INTO artifacts (id, tenant_id, run_id, step_ordinal, path, s3_key, size, sha256, state, created_at) VALUES (?, 't1', ?, 0, 'out/app', 'k', 1, 'x', 'committed', 1)", newId(), stored]])
      archived(stored, be)
      let res = again(stored, be)
      check res.outcome == rrNeedsFiles and "0" in res.why
      check rows("SELECT count(*) FROM runs WHERE retry_of IN (?, ?)", declared, stored) == 0
    test "an artifact of the step that failed does not refuse it (its files are made again)":
      let be = newStore()
      let old = ended()
      discard c.execute(%*[["INSERT INTO artifacts (id, tenant_id, run_id, step_ordinal, path, s3_key, size, sha256, state, created_at) VALUES (?, 't1', ?, 1, 'out/log', 'k', 1, 'x', 'committed', 1)", newId(), old]])
      archived(old, be)
      check again(old, be).outcome == rrMade
    test "the new run is shown with the run it is the retry of, and an archived run that may be run again is offered the button":
      let be = newStore()
      let old = ended()
      archived(old, be)
      check c.runActions(old, "FAILED").retry
      let res = again(old, be)
      let shown = co.getRun(res.runId)
      check shown{"retry_of"}.getStr == old and shown{"state"}.getStr == "QUEUED"
      check co.getRun(old){"retry_of"} == nil
