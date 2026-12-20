## docs/database.md, 5.5 (stage 4): the archive of finished runs, the terms of keeping, and the reading of an archive, against a real rqlite and a store in memory. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, tables, strutils, times, sets, sequtils]
import common/[rqlite, storagebackend]
import core/[schema, scheduler, archive, objectstore, holds, journaldb]

type MemStore = ref object of ObjectBackend
  objects: Table[string, string]
  deleted: seq[string]
  down: bool                               # the store does not answer
  garble: bool                             # a read gives other bytes than were put
  onPut: proc () {.closure.}               # something that happens while an object is being written

method putObject(b: MemStore; key, data: string): Outcome =
  if b.down: return fail("connection refused", retry = true)
  b.objects[key] = data
  if b.onPut != nil: b.onPut()
  done()
method objectSize(b: MemStore; key: string): tuple[res: Outcome, size: int64] =
  if b.down: return (fail("connection refused", retry = true), -1'i64)
  if key notin b.objects: return (fail("no such object"), -1'i64)
  (done(), int64(b.objects[key].len))
method readRange(b: MemStore; key: string; offset, length: int64): tuple[res: Outcome, data: string] =
  if b.down: return (fail("connection refused", retry = true), "")
  if key notin b.objects: return (fail("no such object"), "")
  var d = b.objects[key][int(offset) ..< int(min(offset + length, int64(b.objects[key].len)))]
  if b.garble and d.len > 0: d[d.len div 2] = char(ord(d[d.len div 2]) xor 1)
  (done(), d)
method deleteObject(b: MemStore; key: string): Outcome =
  if b.down: return fail("connection refused", retry = true)
  if key notin b.objects: return fail("no such object")
  b.objects.del key
  b.deleted.add key
  done()

let url = getEnv("CINIM_RQLITE_URL")

suite "docs/database.md 5.5 the archive of runs":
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
    proc newStore(): MemStore = MemStore(objects: initTable[string, string]())
    proc newOrg(): string = c.addOrganization("arc" & newId(), "archive test")
    proc count(table, run: string): int =
      let col = if table == "runs": "id" else: "run_id"
      c.query(%*[["SELECT count(*) FROM " & table & " WHERE " & col & " = ?", run]])["results"][0]["values"][0][0].getInt
    proc runRow(run: string): tuple[state: string, archivedAt, version, stepsTotal, stepsFailed: int64, tip, key, sha: string] =
      let v = c.query(%*[["SELECT state, archived_at, version, steps_total, steps_failed, journal_tip, archive_key, archive_sha256 FROM runs WHERE id = ?", run]])["results"][0]["values"][0]
      (v[0].getStr, v[1].getBiggestInt, v[2].getBiggestInt, v[3].getBiggestInt, v[4].getBiggestInt, v[5].getStr, v[6].getStr, v[7].getStr)
    proc addStep(run, tenant: string; ordinal: int; state: string; exit = 0; logIndex = "") =
      discard c.execute(%*[["INSERT OR IGNORE INTO jobs (id, tenant_id, run_id, key, state, profile_id) VALUES (?, ?, ?, ?, 'RUNNING', ?)", newId(), tenant, run, "job-" & $(ordinal + 1), defaultProfile]])
      discard c.execute(%*[["INSERT INTO steps (id, tenant_id, run_id, job_id, ordinal, type, state, profile_id, image, command, opts, created_at, finished_at) " &
        "VALUES (?, ?, ?, (SELECT id FROM jobs WHERE run_id = ? AND key = ?), ?, 'sh', ?, ?, 'alpine', ?, '', 1, 1)", newId(), tenant, run, run, "job-" & $(ordinal + 1), ordinal, state, defaultProfile, "cmd" & $ordinal],
        ["INSERT INTO step_attempts (run_id, ordinal, attempt, tenant_id, exit_code, log_index, line_count) VALUES (?, ?, 1, ?, ?, ?, 3)", run, ordinal, tenant, exit, logIndex]])
    proc journal(run: string; n: int) =
      for i in 0 ..< n: discard c.appendRow(run, "s" & $i, "job_sh", "job-" & $(i + 1) & "\talpine\t\t\tcmd" & $i, $(if i == 1: 1 else: 0) & "\n")
    proc endRun(run, state: string; ago: int64) =
      discard c.execute(%*[["UPDATE runs SET state = ?, finished_at = ?, updated_at = ? WHERE id = ?", state, (now - ago) * 1000, (now - ago) * 1000, run]])
    proc ended(tenant = "t1"; state = "FAILED"; ago = 10 * day; steps = 2): string =
      ## a run with a journal of `steps` records, that many steps (the second failed) and attempts, ended `ago` seconds ago
      result = co.createRun("return 1 -- " & newId(), tenant, defaultProfile)
      for i in 0 ..< steps: addStep(result, tenant, i, (if i == 1: "FAILED" else: "OK"), (if i == 1: 1 else: 0), "stream-" & result & "-" & $i)
      journal(result, steps)
      endRun(result, state, ago)
    proc pass(be: MemStore; st = newArchiveState()): PassReport = c.exportPass(fixedStoreSet(be), st, now, shard, 500)
    proc exportOne(run: string; be: MemStore): ExportOutcome =
      var stores = initTable[string, string]()
      c.exportRun(fixedStoreSet(be), run, now, stores)

    test "NFR-010 a run that ended a term ago is written to the store, checked, and its rows go: the result stays with the totals and the pointer":
      let be = newStore()
      let r = ended()
      let rep = pass(be)
      check rep.exported >= 1
      let row = runRow(r)
      check row.archivedAt > 0 and row.key == archiveKey("t1", r, row.version) and row.key in be.objects
      check row.sha == sha256Hex(be.objects[row.key])
      check row.stepsTotal == 2 and row.stepsFailed == 1 and row.tip.len == 64         # the tip came from the live row: the run ended by a path that did not write it
      for table in ["run_journal", "steps", "step_attempts", "jobs", "run_live"]: check count(table, r) == 0
      check count("runs", r) == 1
    test "NFR-010 a run that ended less than the term ago is not touched, and a shorter term of its organisation exports it":
      let be = newStore()
      let org = newOrg()
      let young = ended(org, ago = 4 * day)
      let youngOther = ended("t1", ago = 4 * day)
      discard pass(be)
      check runRow(young).archivedAt == 0 and runRow(youngOther).archivedAt == 0
      c.setOrgTerms(org, 3, 0, "test", now)
      discard pass(be)
      check runRow(young).archivedAt > 0
      check runRow(youngOther).archivedAt == 0          # the term of one organisation is not the term of another
    test "NFR-010 a run that has not ended is never archived, whatever its age":
      let be = newStore()
      let r = co.createRun("return 1", "t1", defaultProfile)
      discard c.execute(%*[["UPDATE runs SET created_at = ? WHERE id = ?", (now - 40 * day) * 1000, r]])
      discard pass(be)
      check runRow(r).archivedAt == 0 and count("run_live", r) == 1
    test "NFR-010 the archive reads back whole and checked: the run, its journal with the hashes, the steps with their attempts and the script":
      let be = newStore()
      let r = ended()
      check exportOne(r, be) == eoDone
      let view = c.readArchive(fixedStoreSet(be), r)
      check view.found and view.ok and view.problem == ""
      check view.journal.len == 2 and view.steps.len == 2 and view.attempts.len == 2 and view.jobs.len == 2
      check view.journal[0]["hash"].getStr.len == 64 and view.journal[1]["call_key"].getStr == "s1"
      check view.bundle.kind == JObject and view.bundle["source"].getStr.startsWith("return 1")
      check view.runRow["state"].getStr == "FAILED"
      check view.logIndexOf(1) == "stream-" & r & "-1"
    test "NFR-010 a run with no archive is not found, and one that is archived shows its steps through the API from the archive":
      let be = newStore()
      let r = ended()
      check not c.readArchive(fixedStoreSet(be), r).found
      let before = co.getRun(r)
      check exportOne(r, be) == eoDone
      let after = co.getRun(r, fixedStoreSet(be))
      check after["archive"]["verified"].getBool and after["archive"]["archived_at"].getBiggestInt == runRow(r).archivedAt div 1000
      check after["steps"].len == 2 and after["steps"][1]["state"].getStr == "FAILED" and after["steps"][1]["exit_code"].getInt == 1
      check after["steps"][0]["seq"].getInt == before["steps"][0]["seq"].getInt and after["steps"][1]["attempt"].getInt == 1
    test "NFR-010 an archive whose bytes changed is damaged: it is not shown, and the run says so":
      let be = newStore()
      let r = ended()
      check exportOne(r, be) == eoDone
      be.garble = true
      let view = c.readArchive(fixedStoreSet(be), r)
      check view.found and not view.ok and "damaged" in view.problem and view.steps.len == 0
      let shown = co.getRun(r, fixedStoreSet(be))
      check not shown["archive"]["verified"].getBool and shown["archive"]["problem"].getStr.len > 0 and shown["steps"].len == 0
    test "NFR-010 an archive that does not agree with the tip the run keeps is damaged, even when its own bytes are whole":
      let be = newStore()
      let r = ended()
      check exportOne(r, be) == eoDone
      discard c.execute(%*[["UPDATE runs SET journal_tip = ? WHERE id = ?", "0".repeat(64), r]])
      let view = c.readArchive(fixedStoreSet(be), r)
      check not view.ok and "chain of the journal" in view.problem
    test "NFR-010 the object is gone from the store: the run says the archive cannot be read":
      let be = newStore()
      let r = ended()
      check exportOne(r, be) == eoDone
      be.objects.clear()
      let view = c.readArchive(fixedStoreSet(be), r)
      check view.found and not view.ok and "could not be read" in view.problem
    test "NFR-010 a journal whose chain does not check is not exported: the rows are the evidence, and the run is counted":
      let be = newStore()
      let r = ended()
      discard c.execute(%*[["UPDATE run_journal SET payload = 'changed' WHERE run_id = ? AND seq = 0", r]])
      check exportOne(r, be) == eoBroken
      check runRow(r).archivedAt == 0 and count("run_journal", r) == 2 and be.objects.len == 0
      let st = newArchiveState()
      let rep = pass(be, st)
      check rep.broken >= 1 and r in st.broken
      let again = pass(be, st)
      check again.broken == 0                           # not tried again in this process
    test "NFR-010 a store that does not answer leaves the rows and the run, and the next pass writes it":
      let be = newStore()
      let r = ended()
      be.down = true
      let rep = pass(be)
      check rep.failed >= 1 and rep.exported == 0
      check runRow(r).archivedAt == 0 and count("steps", r) == 2
      be.down = false
      check pass(be).exported >= 1
      check runRow(r).archivedAt > 0
    test "NFR-010 an object that does not read back as it was written is not published":
      let be = newStore()
      let r = ended()
      be.garble = true
      check exportOne(r, be) == eoFailed
      check runRow(r).archivedAt == 0 and count("steps", r) == 2
    test "NFR-010 a retry that comes while the object is written wins: nothing is published, the object goes, and the run goes on with its rows":
      let be = newStore()
      let r = ended()
      let version = runRow(r).version
      be.onPut = proc () =
        var other = newRq(url)
        discard other.retryRun(r, now)
      check exportOne(r, be) == eoStale
      let row = runRow(r)
      check row.archivedAt == 0 and row.state == "RUNNING" and row.version > version
      check be.objects.len == 0 and be.deleted.len == 1
      check count("steps", r) == 2
    test "NFR-010 a retry after the pointer is published is refused, and the database refuses to reopen the run whatever asks":
      let be = newStore()
      let r = ended()
      check exportOne(r, be) == eoDone
      check c.retryRun(r, now).outcome == roArchived
      check c.runActions(r, "FAILED").retry == true             # offered: an archived run is run again as a new run (core/rerun.nim, tests/integration/trerun.nim)
      expect RqError: discard c.execute(%*[["UPDATE runs SET state = 'RUNNING', finished_at = 0 WHERE id = ?", r]])
      check runRow(r).state == "FAILED"
    test "NFR-010 the rows of a run are deleted only when its pointer is published":
      let r = ended()
      check c.deleteRows(r) == 0
      check count("steps", r) == 2 and count("run_journal", r) == 2
    test "NFR-010 rows that a break left behind are deleted by the next pass, and so is a row that came late":
      let be = newStore()
      let r = ended()
      check exportOne(r, be) == eoDone                  # the process broke here: the pointer is published and no row is deleted
      check count("steps", r) == 2 and count("run_journal", r) == 2
      discard pass(be)
      check count("steps", r) == 0 and count("run_journal", r) == 0 and count("run_live", r) == 0
      addStep(r, "t1", 7, "OK")                         # something that arrived late, after the pointer was published
      check count("steps", r) == 1
      discard pass(be)
      check count("steps", r) == 0 and count("step_attempts", r) == 0
    test "NFR-010 a long journal is deleted in batches":
      let be = newStore()
      let r = ended(steps = 1)
      var stmts = newJArray()
      for i in 1 ..< 1300: stmts.add %*["INSERT INTO run_journal (run_id, seq, tenant_id, call_key, kind, payload, result, hash, created_at) VALUES (?, ?, 't1', ?, 'x', '', '', 'h', 1)", r, i, "k" & $i]
      discard c.execute(stmts, transaction = true)
      check count("run_journal", r) == 1300
      discard c.execute(%*[["UPDATE runs SET archived_at = 1, archive_key = 'k' WHERE id = ?", r]])
      check c.deleteRows(r) >= 1300
      check count("run_journal", r) == 0

    test "DAT-006 a run past the term of retention is deleted with its archive; one under a hold, of its own, of its group or of its organisation, stays":
      let be = newStore()
      let org = newOrg()
      let plain = ended(org, ago = 100 * day)
      let heldRun = ended(org, ago = 100 * day)
      let young = ended(org, ago = 20 * day)
      discard c.placeHold(heldRun, org, "an investigation", "test", now)
      for r in [plain, heldRun, young]: check exportOne(r, be) == eoDone
      let keyPlain = runRow(plain).key
      let rep = c.retentionPass(fixedStoreSet(be), now, shard)
      check rep.runsDeleted >= 1 and rep.archivesDeleted >= 1
      check count("runs", plain) == 0 and keyPlain notin be.objects
      check count("runs", heldRun) == 1 and runRow(heldRun).key in be.objects
      check count("runs", young) == 1
      # the hold of the organisation covers every run of it, and releasing it lets the next pass take them
      discard c.placeScopeHold(org, "", "audit", "test", now)
      check c.retentionPass(fixedStoreSet(be), now, shard).runsDeleted == 0
      discard c.releaseScopeHold(org, "")
      discard c.releaseHold(heldRun)
      check c.retentionPass(fixedStoreSet(be), now, shard).runsDeleted >= 1
      check count("runs", heldRun) == 0
    test "DAT-006 a run that was never archived is deleted at its term too, with the rows it still has":
      let r = ended(ago = 100 * day)
      discard c.execute(%*[["INSERT INTO run_approvals (run_id, user_name, tenant_id, decision, at) VALUES (?, 'ann', 't1', 'approve', 1)", r]])
      let be = newStore()
      check c.retentionPass(fixedStoreSet(be), now, shard).runsDeleted >= 1
      for table in ["runs", "steps", "run_journal", "jobs", "step_attempts", "run_live", "run_approvals"]: check count(table, r) == 0
    test "DAT-006 an archive that cannot be deleted from the store leaves the run for the next pass":
      let be = newStore()
      let r = ended(ago = 100 * day)
      check exportOne(r, be) == eoDone
      be.down = true
      let rep = c.retentionPass(fixedStoreSet(be), now, shard)
      check rep.failed >= 1 and count("runs", r) == 1
      be.down = false
      check c.retentionPass(fixedStoreSet(be), now, shard).runsDeleted >= 1
      check count("runs", r) == 0
    test "NFR-010 a shorter term of an organisation deletes its old runs and no other organisation's; 0 days of the shard keeps for ever":
      let be = newStore()
      let org = newOrg()
      let mine = ended(org, ago = 40 * day)
      let other = ended("t1", ago = 40 * day)
      c.setOrgTerms(org, 0, 30, "test", now)
      check c.retentionPass(fixedStoreSet(be), now, shard).runsDeleted >= 1
      check count("runs", mine) == 0 and count("runs", other) == 1
      let forever = Terms(archiveAfterDays: 7, runRetentionDays: 0)
      let foreverRun = ended("t1", ago = 400 * day)
      discard c.retentionPass(fixedStoreSet(be), now, forever)
      check count("runs", foreverRun) == 1
    test "NFR-010 the runs of an organisation that is deleted for good go with their archives":
      let be = newStore()
      let org = newOrg()
      let a = ended(org, ago = 10 * day)
      let b = ended(org, ago = 1 * day)
      check exportOne(a, be) == eoDone
      let key = runRow(a).key
      be.down = true
      let part = c.purgeTenantRuns(fixedStoreSet(be), org)
      check part.failed == 1 and part.deleted == 1 and count("runs", a) == 1
      be.down = false
      check count("runs", b) == 0                         # what could be deleted was
      let gone = c.purgeTenantRuns(fixedStoreSet(be), org)
      check gone.failed == 0 and gone.deleted == 1
      check count("runs", a) == 0 and key notin be.objects
    test "NFR-010 a bundle that no run refers to is deleted when it is a day old, one that a run uses or that is new stays":
      let used = ended()
      let usedDigest = c.query(%*[["SELECT bundle_digest FROM runs WHERE id = ?", used]])["results"][0]["values"][0][0].getStr
      discard c.execute(%*[["INSERT INTO bundles (digest, source, module_digests, created_at) VALUES ('old-unused', 's', '[]', ?)", (now - 3 * day) * 1000],
                           ["INSERT INTO bundles (digest, source, module_digests, created_at) VALUES ('new-unused', 's', '[]', ?)", (now - 100) * 1000]])
      check c.collectBundles(now) >= 1
      proc has(d: string): bool = c.query(%*[["SELECT count(*) FROM bundles WHERE digest = ?", d]])["results"][0]["values"][0][0].getInt > 0
      check not has("old-unused") and has("new-unused") and has(usedDigest)

    test "NFR-010 what a shorter term would do is counted before it is set: the runs it would delete and the archives among them":
      let be = newStore()
      let org = newOrg()
      let archived = ended(org, ago = 40 * day)
      let plain = ended(org, ago = 35 * day)
      let kept = ended(org, ago = 5 * day)
      discard c.placeHold(plain, org, "hold", "test", now)       # a held run is not counted: it is not deleted
      check exportOne(archived, be) == eoDone
      let none = c.impact(org, now, shard, 0, 0)
      check none.toDelete == 0
      let imp = c.impact(org, now, shard, 0, 30)
      check imp.toDelete == 1 and imp.archives == 1
      check c.impact(org, now, shard, 0, 3).toDelete == 2         # the archived one and the young one; the held one never
      check kept.len > 0
      discard c.releaseHold(plain)                                 # the database is shared with the other files: no hold is left in it
    test "NFR-010 the runs that are late are counted for the alert: a day after their term, not before":
      let be = newStore()
      let before = c.overdueRuns(now, shard)
      let late = ended(ago = 9 * day)                    # 7 days of term and a day of grace passed
      let inGrace = ended(ago = 7 * day + 3600)
      check late.len > 0 and inGrace.len > 0
      check c.overdueRuns(now, shard) == before + 1
      check exportOne(late, be) == eoDone
      check c.overdueRuns(now, shard) == before
    test "NFR-010 the terms an organisation sets are kept, and a second write replaces the first":
      let org = newOrg()
      check c.orgTerms(org, shard).own == (0'i64, 0'i64)
      c.setOrgTerms(org, 3, 30, "ann", now)
      c.setOrgTerms(org, 2, 20, "bob", now)
      let t = c.orgTerms(org, shard)
      check t.own == (2'i64, 20'i64) and t.effective == (2'i64, 20'i64)
    test "NFR-010 the terms an organisation asks for are checked before they are set: a longer one is refused, one that deletes more than the terms in force wants a confirmation":
      let be = newStore()
      let org = newOrg()
      let old = ended(org, ago = 40 * day)
      check exportOne(old, be) == eoDone
      check c.planTerms(org, now, shard, 8, 0).problem.len > 0              # longer than the shard's
      check c.planTerms(org, now, shard, 0, 5).problem.len > 0              # the export would be later than the deletion
      let same = c.planTerms(org, now, shard, 0, 0)
      check same.problem == "" and not same.needsConfirm
      let shorter = c.planTerms(org, now, shard, 0, 30)
      check shorter.problem == "" and shorter.needsConfirm and shorter.after.toDelete == 1 and shorter.after.archives == 1 and shorter.before.toDelete == 0
      # a term that deletes only what the terms in force delete anyway needs nothing from the caller
      c.setOrgTerms(org, 0, 30, "test", now)
      let narrower = c.planTerms(org, now, shard, 0, 35)
      check not narrower.needsConfirm and narrower.before.toDelete == 1
