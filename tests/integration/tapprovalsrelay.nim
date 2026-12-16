## NFR-001, D-93: the answer to an approval (core/scheduler.nim: answerApproval) when rqlite's forwarding does to a call what a cluster can do to one that is forwarded to a leader: applies it
## twice, loses the answer of one that was applied, or refuses one that was not (tests/support/rqrelay.nim makes it on purpose; the owner's rule of 2026-12-09). Before, the answer and the move of the
## run were two calls: an answer that was applied and reported as an error left the run WAITING with all its approvals, for ever, and the same answer sent again said "already answered".
## Now both are one transaction, and an error that may have been applied is settled by reading the person's own row. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils, times]
import common/[rqlite, scriptsource]
import core/[schema, scheduler, apiauth, groups, projectpolicy, approvals, loggate, logcircuit, runlease]
import ../support/rqrelay

let url = getEnv("CINIM_RQLITE_URL")

suite "NFR-001 the answers to approvals under what rqlite's forwarding does to a call":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)                    # reads and the plain setup: straight to rqlite
    migrate(c)
    initGate(Watch(disabled: true, cfg: defaultConfig()))
    let port = 22000 + getCurrentProcessId() mod 1000          # below the kernel's own range (32768); asked for free by startRelay
    startRelay(port, url)
    var r = newRq("http://127.0.0.1:" & $port)                 # the calls under test: through the relay
    let sfx = newId()[^6 .. ^1].toLowerAscii
    let slug = "ar" & sfx
    let org = c.addOrganization(slug, "A")
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let prof = c.ensureOrganizationProfile(org, "cinim-001-" & slug)
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns")
    let now = getTime().toUnix()
    check c.createGroup(org, "ci", now).error.len == 0
    check c.createProject(org, "ci/app", "https://example.test/app.git", now).error.len == 0
    let gid = c.groupIdOf(org, "ci/app").id
    var n = 0
    proc person(role: string): string =
      inc n
      let name = "u" & sfx & $n
      check c.createUser(name, role, "a-long-password-of-" & name, now, "org:" & slug)
      name
    proc startRun(author: string; required = 1): string =
      co.createRun("return 1", org, prof, @[], groupId = gid, source = Source(repository: "https://example.test/app.git", commit: "a".repeat(40), path: ".ci/pipeline.lua"),
                   actor = "user:" & author, approval = ApprovalSpec(required: required, timeoutSeconds: 3600))
    proc stateOf(id: string): string = co.getRun(id)["state"].getStr
    proc answers(id: string): int = c.query(%*[["SELECT count(*) FROM run_approvals WHERE run_id = ?", id]])["results"][0]["values"][0][0].getInt
    c.setRequiredApprovals(gid, 1)
    let author = person("dev")
    let boss = person("rw")
    let boss2 = person("rw")
    let writes = "INSERT OR IGNORE INTO run_approvals"          # the statement that makes the answer: the relay changes the calls that hold it

    test "NFR-001 the control: with nothing changed the last approval starts the run, and the same answer again is told so":
      setRelay(url, rmPass)
      let id = startRun(author)
      let a = r.answerApproval(id, boss, "approve", "", now)
      check a.outcome == aoApproved and a.state == "QUEUED" and stateOf(id) == "QUEUED" and answers(id) == 1
      check r.answerApproval(id, boss, "approve", "", now).outcome == aoNotWaiting

    test "NFR-001 an answer that was applied and reported as an error still starts the run: the last approval is not lost":
      let id = startRun(author)
      setRelay(url, rmLostAnswer, writes)
      let a = r.answerApproval(id, boss, "approve", "", now)
      check matchedCount() >= 1
      check a.outcome == aoApproved and a.state == "QUEUED"
      check stateOf(id) == "QUEUED" and answers(id) == 1

    test "NFR-001 an answer that was applied twice is one answer: the run starts once":
      let id = startRun(author)
      setRelay(url, rmTwice, writes)
      let a = r.answerApproval(id, boss, "approve", "", now)
      check matchedCount() >= 1
      check a.outcome == aoApproved and stateOf(id) == "QUEUED" and answers(id) == 1

    test "NFR-001 an answer that was refused, because the leader had gone, is written when the client sends it again":
      let id = startRun(author)
      setRelay(url, rmRefuse, writes, times = 1)
      let a = r.answerApproval(id, boss, "approve", "", now)
      check matchedCount() == 1
      check a.outcome == aoApproved and stateOf(id) == "QUEUED" and answers(id) == 1

    test "NFR-001 the first of two approvals, lost on the way back: the person is told it was taken, and a second try is told they answered":
      let id = startRun(author, required = 2)
      setRelay(url, rmLostAnswer, writes)
      let first = r.answerApproval(id, boss, "approve", "", now)
      check first.outcome == aoGiven and first.have == 1 and first.required == 2 and stateOf(id) == "WAITING"
      setRelay(url, rmPass)
      check r.answerApproval(id, boss, "approve", "", now).outcome == aoAlreadyAnswered
      check r.answerApproval(id, boss2, "approve", "", now).outcome == aoApproved
      check stateOf(id) == "QUEUED" and answers(id) == 2

    test "NFR-001 a rejection that was applied and reported as an error still aborts the run, with the reason":
      let id = startRun(author)
      setRelay(url, rmLostAnswer, writes)
      let a = r.answerApproval(id, boss, "reject", "not now", now)
      check matchedCount() >= 1
      check a.outcome == aoRejected and stateOf(id) == "ABORTED"
      let run = co.getRun(id)
      check run["failure"]["code"].getStr == "rejected" and "not now" in run["failure"]["message"].getStr

    test "NFR-001 a person who answered one way and is told they answered is not turned round by the other answer":
      setRelay(url, rmPass)
      let id = startRun(author, required = 2)
      check r.answerApproval(id, boss, "approve", "", now).outcome == aoGiven
      check r.answerApproval(id, boss, "reject", "changed my mind", now).outcome == aoAlreadyAnswered
      check stateOf(id) == "WAITING"
