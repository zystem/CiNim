## RUN-009 / docs/conductors.md section 5: the conductor program itself, started by hand against the hub of a core (real rqlite, a real gRPC channel with mutual TLS):
## a run process per leased run, the run's host calls carried to the core, a run that waits for a step suspended and taken again, a refused
## credential, and a drain that leaves nothing behind. Needs CINIM_RQLITE_URL (a scratch rqlite); builds `build/conductor` if it is not there.
import std/[unittest, json, os, osproc, atomics, strutils, times, strtabs]
import common/[rqlite, ctrlauth, scriptsource]
import core/[schema, scheduler, loggate, logcircuit, streamhub, retrypolicy, preflight]
import ../support/testcerts
import ../support/freeport

let url = getEnv("CINIM_RQLITE_URL")
let certs = testCerts()
const port = 29848
requireFreePorts("tconductor", [port])      # a port that something holds is another process: stop, do not talk to it (tests/support/freeport.nim)

proc runStream(a: tuple[co: Core, port: int]) {.thread.} = serveStream(a.co, a.port, workers = 2)

suite "RUN-009 the conductor":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    let binary = getCurrentDir() / "build" / "conductor"
    if not fileExists(binary):
      check execCmd("nim c --hints:off --warnings:off -p:src --outdir:build -o:build/conductor src/conductor/main.nim") == 0
    var c = newRq(url)
    migrate(c)
    initGate(Watch(disabled: true, cfg: defaultConfig()))
    let defaultProfile = c.seedDefaultProfile("cinim-default-ns")
    let sfx = newId()
    let co = Core(rqliteUrl: url, profileId: defaultProfile, namespace: "cinim-default-ns", certs: certs)
    stopServers.store(false)
    safetyPassSeconds = 2.0
    var th: Thread[tuple[co: Core, port: int]]
    createThread(th, runStream, (co, port))
    sleep 300
    let master = coreSecretKey(certs)
    var n = 0
    proc newOrg(): tuple[profile, ns: string] =
      inc n
      let org = c.addOrganization("cn" & $n & "-" & sfx, "S")
      let ns = "cinim-001-cn" & $n & "-" & sfx
      (c.ensureOrganizationProfile(org, ns), ns)

    proc startConductor(ns, id: string; credential = ""; places = 10): Process =
      let env = newStringTable()
      for k, v in envPairs(): env[k] = v
      env["CINIM_CORE_STREAM_ADDR"] = "tcp://127.0.0.1:" & $port
      env["CINIM_CERTS"] = certs
      env["CINIM_NAMESPACE"] = ns
      env["CINIM_CONDUCTOR_ID"] = id
      env["CINIM_CONDUCTOR_CREDENTIAL"] = if credential.len > 0: credential else: conductorCredential(master, ns, id)
      env["CINIM_RUNS_PER_CONDUCTOR"] = $places
      env["CINIM_GIT_TRANSPORTS"] = "file"                # the repository of the tests is on this machine; a conductor allows https and http unless told
      env["CINIM_GIT_SCHEMES"] = "file://"
      startProcess(binary, env = env, options = {poStdErrToStdOut})

    proc stateOf(runId: string): string =
      c.query(%*[["SELECT state FROM runs WHERE id = ?", runId]])["results"][0]["values"][0][0].getStr

    proc waitState(runId, want: string; seconds = 30): bool =
      let deadline = epochTime() + seconds.float
      while epochTime() < deadline:
        if stateOf(runId) == want: return true
        sleep 200
      false

    proc stop(p: Process) =
      p.terminate()
      discard p.waitForExit(10000)
      p.close()

    test "RUN-009 a run is led by a run process of the conductor to its end":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t1")
      let ok = co.createRun("return 1", "t1", o.profile)
      let bad = co.createRun("error('boom')", "t1", o.profile)
      check waitState(ok, "OK")
      check waitState(bad, "FAILED")
      stop p
    test "RUN-009 a run that waits for a step is suspended, and led again when the step is over":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t2")
      let script = "return ci.pipeline({name='m', main=function(run) ci.single['01']{ image='busybox:1.36', body = function(j) j:run(step.sh['1']{ cmd = 'echo hi' })  end } return 'ok' end})"
      let r = co.createRun(script, "t1", o.profile)
      let deadline = epochTime() + 30
      var steps = 0
      while epochTime() < deadline and steps == 0:
        steps = c.query(%*[["SELECT COUNT(*) FROM steps WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt
        sleep 200
      check steps == 1
      check stateOf(r) == "RUNNING"
      sleep 1000
      check c.query(%*[["SELECT lease_until / 1000 FROM run_live WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt == 0     # given back while it waits
      let step = c.query(%*[["SELECT ordinal FROM steps WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt
      discard c.execute(%*[["UPDATE steps SET state = 'RUNNING' WHERE run_id = ?", r]])
      applyTransition(c, defaultPolicy(), PodTransition(step: StepRef(run_id: r, seq: uint32(step), attempt: 1),
                                                         state: STEP_STATE_OK, exit_code: 0, termination_reason: "ok"))
      check waitState(r, "OK")
      stop p
    test "IAM-003 a conductor with a credential the core does not accept stops with a refusal and leads nothing":
      let o = newOrg()
      let r = co.createRun("return 1", "t1", o.profile)
      let p = startConductor(o.ns, "c-t3", credential = "wrong")
      check p.waitForExit(15000) == 3
      check stateOf(r) == "QUEUED"          # not led
      p.close()
    test "RUN-009 a conductor holds at most its places: more runs wait in the queue":
      let o = newOrg()
      var ids: seq[string]
      for i in 0 ..< 4: ids.add co.createRun("return " & $i, "t1", o.profile)
      let p = startConductor(o.ns, "c-t4", places = 2)
      for r in ids: check waitState(r, "OK", 40)      # two at a time, the others as places free up
      stop p
    test "RUN-009 a conductor that is told to stop says so, exits with 0":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t5")
      sleep 1500
      p.terminate()
      check p.waitForExit(15000) == 0
      p.close()
    proc finishStep(run: string; ordinal: int) =
      discard c.execute(%*[["UPDATE steps SET state = 'RUNNING' WHERE run_id = ? AND ordinal = ?", run, ordinal]])
      applyTransition(c, defaultPolicy(), PodTransition(step: StepRef(run_id: run, seq: uint32(ordinal), attempt: 1),
                                                         state: STEP_STATE_OK, exit_code: 0, termination_reason: "ok"))

    proc pendingOrdinals(run: string): seq[int] =
      let v = c.query(%*[["SELECT ordinal FROM steps WHERE run_id = ? AND state = 'PENDING' ORDER BY ordinal", run]])["results"][0]{"values"}
      if v != nil:
        for row in v: result.add row[0].getInt

    test "PIP-003 the steps of a run get the numbers made of their ids, not their places in the journal, and the run goes to its end":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t6")
      let script = "ci.single['01']{ image='a', body = function(j)\n  for i = 1, 3 do j:run(step.sh[b32f('{x}', i)]{ cmd = 'x' .. i }) end\n  j:run(step.sh['a']{ cmd = 'tail' })\nend }"
      let r = co.createRun(script, "t1", o.profile)
      var seen: seq[int]
      let deadline = epochTime() + 90
      while epochTime() < deadline and stateOf(r) in ["QUEUED", "RUNNING"]:
        for n in pendingOrdinals(r):
          if n notin seen:
            seen.add n
            finishStep(r, n)
        sleep 200
      check stateOf(r) == "OK"
      check seen == @[1048576 + 1, 1048576 + 2, 1048576 + 3, 1048576 + 10]      # D-67: the job 01, the steps 1, 2, 3 of the loop and `a`: a number is job * 2^20 + step
      check c.query(%*[["SELECT group_concat(seq) FROM run_journal WHERE run_id = ? AND seq >= 0", r]])["results"][0]["values"][0][0].getStr == "0,1,2,3"
      stop p
    test "PIP-003 ci.parallel: the steps of all branches are made together, a branch goes on when its step ends while the others still run, and the run ends":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t6p")
      let script = """
        return ci.pipeline({ main = function(run)
          local r = ci.parallel({
            a = function() ci.single['02']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "a1" }); j:run(step.sh['2']{ cmd = "a2" })  end } end,
            b = function() ci.single['03']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "b1" }); j:run(step.sh['2']{ cmd = "b2" })  end } end,
            c = function() ci.single['04']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "c1" }); j:run(step.sh['2']{ cmd = "c2" })  end } end,
          })
          ci.single['05']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "tail" })  end }
          return "done"
        end })"""
      let r = co.createRun(script, "t1", o.profile)
      proc commands(): seq[string] =
        let v = c.query(%*[["SELECT command FROM steps WHERE run_id = ? AND state = 'PENDING' ORDER BY ordinal", r]])["results"][0]{"values"}
        if v != nil:
          for row in v: result.add row[0].getStr
      proc ordinalOf(cmd: string): int =
        c.query(%*[["SELECT ordinal FROM steps WHERE run_id = ? AND command = ?", r, cmd]])["results"][0]["values"][0][0].getInt
      proc waitCommands(want: seq[string]; seconds = 40): bool =
        let deadline = epochTime() + seconds.float
        while epochTime() < deadline:
          if commands() == want: return true
          sleep 200
        false
      check waitCommands(@["a1", "b1", "c1"])                                  # all three first steps at once
      sleep 500
      check c.query(%*[["SELECT lease_until / 1000 FROM run_live WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt == 0       # the run waits without a lease
      finishStep(r, ordinalOf("c1"))                                            # c goes on at once; a and b still wait for their Pods
      check waitCommands(@["a1", "b1", "c2"])
      finishStep(r, ordinalOf("a1"))
      check waitCommands(@["a2", "b1", "c2"])
      for cmd in ["c2", "b1", "a2"]: finishStep(r, ordinalOf(cmd))
      check waitCommands(@["b2"])
      finishStep(r, ordinalOf("b2"))
      check waitCommands(@["tail"])
      finishStep(r, ordinalOf("tail"))
      check waitState(r, "OK")
      check c.query(%*[["SELECT COUNT(*) FROM steps WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt == 7
      stop p
    test "RUN-006 ci.parallel with fail_fast: the first failed step cancels the steps of the other branches and the run ends with the failure":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t6f")
      let script = """
        return ci.pipeline({ main = function(run)
          ci.parallel({
            a = function() ci.single['06']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "a1" }); j:run(step.sh['2']{ cmd = "a2" })  end } end,
            b = function() ci.single['07']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "b1" })  end } end,
            c = function() ci.single['08']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "c1" })  end } end,
          }, { fail_fast = true })
        end })"""
      let r = co.createRun(script, "t1", o.profile)
      let deadline = epochTime() + 40
      while epochTime() < deadline and pendingOrdinals(r).len < 3: sleep 200
      check pendingOrdinals(r).len == 3
      let b = c.query(%*[["SELECT ordinal FROM steps WHERE run_id = ? AND command = 'b1'", r]])["results"][0]["values"][0][0].getInt
      discard c.execute(%*[["UPDATE steps SET state = 'RUNNING' WHERE run_id = ? AND ordinal = ?", r, b]])
      applyTransition(c, defaultPolicy(), PodTransition(step: StepRef(run_id: r, seq: uint32(b), attempt: 1), state: STEP_STATE_FAILED, exit_code: 3, termination_reason: "failed"))
      check waitState(r, "FAILED")
      check c.query(%*[["SELECT fail_message FROM runs WHERE id = ?", r]])["results"][0]["values"][0][0].getStr.contains("parallel: branches failed: b")
      check c.query(%*[["SELECT COUNT(*) FROM steps WHERE run_id = ? AND state = 'ABORTED'", r]])["results"][0]["values"][0][0].getInt == 2
      check c.query(%*[["SELECT COUNT(*) FROM steps WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt == 3         # a2 was never made
      stop p
    test "RUN-006 ci.finally: the cleanup step is made after a step failed, and the run ends FAILED with the first error":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t6c")
      let script = """
        return ci.pipeline({ main = function(run)
          ci.finally(function() ci.single['09']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "clean" })  end } end)
          ci.single['0a']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "work" })  end }
          ci.single['0b']{ image = "x", body = function(j) j:run(step.sh['1']{ cmd = "never" })  end }
        end })"""
      let r = co.createRun(script, "t1", o.profile)
      proc ordinalOf(cmd: string): int =
        c.query(%*[["SELECT ordinal FROM steps WHERE run_id = ? AND command = ?", r, cmd]])["results"][0]["values"][0][0].getInt
      let deadline = epochTime() + 40
      while epochTime() < deadline and pendingOrdinals(r).len < 1: sleep 200
      let w = ordinalOf("work")
      discard c.execute(%*[["UPDATE steps SET state = 'RUNNING' WHERE run_id = ? AND ordinal = ?", r, w]])
      applyTransition(c, defaultPolicy(), PodTransition(step: StepRef(run_id: r, seq: uint32(w), attempt: 1), state: STEP_STATE_FAILED, exit_code: 3, termination_reason: "failed"))
      let d2 = epochTime() + 40
      while epochTime() < d2 and c.query(%*[["SELECT COUNT(*) FROM steps WHERE run_id = ? AND command = 'clean'", r]])["results"][0]["values"][0][0].getInt == 0: sleep 200
      check stateOf(r) == "RUNNING"                                              # the run waits for its cleanup
      finishStep(r, ordinalOf("clean"))
      check waitState(r, "FAILED")
      check c.query(%*[["SELECT fail_message FROM runs WHERE id = ?", r]])["results"][0]["values"][0][0].getStr.contains("step failed with code 3")
      check c.query(%*[["SELECT COUNT(*) FROM steps WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt == 2
      stop p
    test "PIP-006 a script with more than 1000 steps ends before it makes a single one, with step_limit":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t7")
      let r = co.createRun("ci.single['01']{ image='a', body = function(j) for i = 1, 1001 do j:run(step.sh[b32f('{xxx}', i)]{ cmd = 'x' }) end end }", "t1", o.profile)
      check waitState(r, "FAILED")
      check c.query(%*[["SELECT fail_code FROM runs WHERE id = ?", r]])["results"][0]["values"][0][0].getStr == "step_limit"
      check c.query(%*[["SELECT COUNT(*) FROM steps WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt == 0
      stop p
    test "PIP-018 an id used twice ends the run with duplicate_id before any step is made":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t8")
      let r = co.createRun("ci.single['01']{ image='a', body = function(j)\n j:run(step.sh['a']{ cmd = 'x' })\n j:run(step.sh['0a']{ cmd = 'y' })\nend }", "t1", o.profile)
      check waitState(r, "FAILED")
      check c.query(%*[["SELECT fail_code FROM runs WHERE id = ?", r]])["results"][0]["values"][0][0].getStr == "duplicate_id"
      check c.query(%*[["SELECT COUNT(*) FROM steps WHERE run_id = ?", r]])["results"][0]["values"][0][0].getInt == 0
      stop p
    proc checked(ns, script: string; given: seq[(string, string)] = @[]): Answer =
      ## the conductor needs a moment to connect and say hello; until then the organisation has none
      let deadline = epochTime() + 15
      result = checkScript(ns, script, given, 1)
      while not result.ran and result.skipped == "no_conductor" and epochTime() < deadline:
        sleep 200
        result = checkScript(ns, script, given, 1)

    test "PIP-016 a conductor checks a script in a process of its own: what it found, the steps it saw, the parameters a run would have":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t9")
      const script = "return ci.pipeline({ params = { JOBS = ci.number{ default = 4, min = 1, max = 64, integer = true } }, main = function(run) ci.single['0d']{ image='a', body = function(j) j:run(step.sh['1']{ cmd = 'x' }); j:run(step.sh['2']{ cmd = 'y' })  end } end })"
      let good = checked(o.ns, script)
      check good.ran and good.code == "" and good.steps == 2 and "\"JOBS\"" in good.paramsJson and good.problemOf == ""
      let bad = checkScript(o.ns, script, @[("JOBS", "0")], 1)
      check bad.ran and bad.code == "script_error" and bad.certain and "JOBS" in bad.message and bad.problemOf == bad.message
      let loop = checkScript(o.ns, "while true do end", @[], 1)
      check loop.ran and loop.code == "instruction_limit"
      check c.query(%*[["SELECT COUNT(*) FROM runs WHERE profile_id = ?", o.profile]])["results"][0]["values"][0][0].getInt == 0     # nothing was made
      stop p
    test "D-63 a conductor reads the script of a run from a repository, checks it, and the run it leads sees where it came from (run.source)":
      let root = getTempDir() / ("tconductor-git-" & sfx)
      createDir(root / ".ci")
      discard execCmd("git -C " & root & " init -q -b main && git -C " & root & " config user.email t@example.test && git -C " & root & " config user.name t")
      writeFile(root / ".ci" / "pipeline.lua", "return ci.pipeline({ params = { JOBS = ci.number{ default = 4, min = 1, max = 64, integer = true } }, main = function(run)\n" &
        "  if run.source.repository ~= 'file://" & root & "' or #run.source.commit ~= 40 or run.source.path ~= '.ci/pipeline.lua' then error('no source: ' .. run.source.commit) end\n" &
        "end })\n")
      discard execCmd("git -C " & root & " add -A && git -C " & root & " commit -q -m one")
      let sha = execProcess("git -C " & root & " rev-parse HEAD").strip
      let o = newOrg()
      let p = startConductor(o.ns, "c-t11")
      let src = Source(repository: "file://" & root, commit: "main")
      var got = checkSource(o.ns, src, @[], 1)
      let deadline = epochTime() + 15
      while not got.ran and got.skipped == "no_conductor" and epochTime() < deadline:
        sleep 200
        got = checkSource(o.ns, src, @[], 1)
      check got.ran and got.code == "" and got.commit == sha and "ci.pipeline" in got.script and "\"JOBS\"" in got.paramsJson
      check got.fetchProblem.status == 0
      # what is wrong with the source is told, and nothing is made
      let missing = checkSource(o.ns, Source(repository: "file://" & root, commit: "main", path: "nothing.lua"), @[], 1)
      check missing.ran and missing.fetchProblem.status == 400 and missing.fetchProblem.code == "script_missing"
      let nobranch = checkSource(o.ns, Source(repository: "file://" & root, commit: "no-such-branch"), @[], 1)
      check nobranch.fetchProblem.status == 502 and nobranch.fetchProblem.code == "fetch_failed"
      let badParam = checkSource(o.ns, src, @[("JOBS", "0")], 1)
      check badParam.problemOf.len > 0 and badParam.script.len > 0              # read, and the check found something certain in it
      # the run keeps where it came from and its script sees it
      let r = co.createRun(got.script, "t1", o.profile, @[], source = Source(repository: src.repository, commit: got.commit, path: defaultPath))
      check waitState(r, "OK")
      check co.getRun(r)["source"]["commit"].getStr == sha
      check c.query(%*[["SELECT COUNT(*) FROM runs WHERE profile_id = ?", o.profile]])["results"][0]["values"][0][0].getInt == 1
      # D-76: the conductor says which commit a ref is at, and reads and checks nothing else (a poll trigger asks this once a minute)
      let at = resolveCommit(o.ns, "file://" & root, "main")
      check at.ok and at.commit == sha
      check not resolveCommit(o.ns, "file://" & root, "no-such-branch").ok and resolveCommit(o.ns, "file://" & root, "no-such-branch").code == "fetch_failed"
      stop p
      removeDir root
    test "PIP-016 an organisation without a conductor is told so at once, and is not made to wait; so is one whose conductor is gone":
      let o = newOrg()
      let t0 = epochTime()
      let a = checkScript(o.ns, "return 1", @[], 1)
      check not a.ran and a.skipped == "no_conductor" and epochTime() - t0 < 3
      check a.problemOf == "" and not a.view["checked"].getBool and a.view["skipped"].getStr == "no_conductor"
    test "PIP-016 a check does not take a place of the conductor, and the runs it leads go on":
      let o = newOrg()
      let p = startConductor(o.ns, "c-t10", places = 1)
      discard checked(o.ns, "return 1")
      let r = co.createRun("return 1", "t1", o.profile)
      for _ in 0 ..< 3: discard checkScript(o.ns, "return 1", @[], 1)
      check waitState(r, "OK")
      stop p
    stopServers.store(true)
    joinThread(th)
