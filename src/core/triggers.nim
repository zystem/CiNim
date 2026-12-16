## Triggers (spec 6.3, TRG-001..TRG-004): a stored way to start a run of an organisation, so that nobody has to POST the script each time.
##
##   schedule  the clock: a cron expression in UTC (common/cron.nim). Core looks every 20 seconds; a firing is claimed with a compare-and-swap on
##             `last_fired_at`, so it starts one run even if two cores look at the same time, and a core that was down fires once when it is up again.
##   webhook   a call to `POST /api/v1/hooks/{id}` with the trigger's own secret as the bearer token (shown once, only its SHA-256 is kept). The secret
##             can start this trigger's run and nothing else: it is no API token. The call may carry `{"params": {...}}`, checked as launch parameters.
##   manual    `POST /api/v1/organizations/{slug}/triggers/{id}:fire` by an administrator, for any trigger (and for trying one out).
##
## A trigger keeps the group, the pipeline script and the launch parameters of the runs it starts (until pipelines are read from repositories,
## PRJ-003, the script lives here). `concurrency` is `parallel` (every firing starts a run at once; when the organisation has no room, the run waits for it, which is the queue), `abort_newest` (the new firing is cancelled - no run is started - while an earlier run of the same
## trigger has not ended - any run that is not in a final state, not only a RUNNING one: the usual answer to a slow nightly, and "never start a new one while the old one works")
## or `abort_previous` (the earlier runs of the trigger that have not ended are aborted, RUN-006, and the new one is started: the usual answer to a push storm, where
## only the newest commit matters). A run started by a trigger carries `trigger_id`.
import std/[json, strutils, times, atomics, os, tables]
import health
import ../common/[rqlite, states, cron, ctrlauth, luaapi]
import bundles, auditexport, prstatus, webhooks, workkick, schema, scheduler, runparams, orgrules, apiauth, groups, preflight, projectpolicy
from ../common/scriptsource import Source, defaultPath, validRepository, validRef, validPath

const
  maxScriptBytes* = 256 * 1024
  maxTriggersPerOrg* = 200
  loopEverySeconds = 20
  pollEverySeconds* = 60         ## D-76: how often a poll trigger looks at its ref
  pollsPerPass = 4               ## a look is a conductor's git, up to half a minute: a pass of the loop makes a few, the rest are taken at the next pass

type
  TriggerSpec* = object
    name*, kind*, schedule*, groupPath*, script*, concurrency*: string        ## groupPath: the project the runs belong to (D-68: the whole path of a group that has a repository)
    ref0*, scriptPath*: string   ## D-63, D-68: the project's repository is read (the project is `groupPath`); the commit / branch / tag a firing runs when the call names none ("" = HEAD), and the path of the script in it
    params*: seq[(string, string)]
    enabled*: bool

  TriggerRow* = object
    id*, tenantId*, slug*, name*, kind*, schedule*, secretHash*, groupId*, groupPath*, script*, concurrency*, lastRunId*, lastResult*: string
    seenCommit*: string                       ## a poll trigger: the commit its ref was at at the last look (D-76)
    repository*, ref0*, scriptPath*: string
    params*: seq[(string, string)]
    enabled*: bool
    createdAt*, lastFiredAt*, lastCheckedAt*: int64

  Fired* = object
    started*: bool
    runId*, reason*: string      ## when not started: why (`disabled`, `organization_disabled`, `still_running`, or a code of the script that could not be read from the repository)
    status*: int                 ## the HTTP status to answer with when it is not 409 (0 = the usual)
    detail*: string

func validTriggerName*(n: string): bool =
  if n.len < 1 or n.len > 64: return false
  for ch in n:
    if ch notin {'a' .. 'z', '0' .. '9', '-', '_', '.'}: return false
  true

proc parseTriggerSpec*(j: JsonNode): tuple[error: string, spec: TriggerSpec] =
  ## the body of the creation call; "" if it describes a trigger
  if j == nil or j.kind != JObject: result.error = "the body is a JSON object"; return
  template str(key: string; into: untyped; required = true) =
    if j.hasKey(key):
      if j[key].kind != JString: result.error = key & " must be a string"; return
      into = j[key].getStr
    elif required: result.error = key & " is required"; return
  str("name", result.spec.name)
  str("kind", result.spec.kind)
  str("project", result.spec.groupPath, required = false)         # the missing one is told below, after the names that are refused
  str("script", result.spec.script, required = false)
  str("ref", result.spec.ref0, required = false)
  str("path", result.spec.scriptPath, required = false)
  str("schedule", result.spec.schedule, required = false)
  result.spec.concurrency = "parallel"
  str("concurrency", result.spec.concurrency, required = false)
  result.spec.enabled = true
  if j.hasKey("enabled"):
    if j["enabled"].kind != JBool: result.error = "enabled must be a boolean"; return
    result.spec.enabled = j["enabled"].getBool
  if not validTriggerName(result.spec.name):
    result.error = "name is 1..64 characters: lowercase letters, digits, - _ ."
    return
  if result.spec.kind notin ["schedule", "webhook", "poll"]: result.error = "kind is schedule, webhook or poll (a manual start is the :fire call on any)"; return
  if result.spec.concurrency notin ["parallel", "abort_newest", "abort_previous"]: result.error = "concurrency is parallel, abort_newest or abort_previous"; return
  # D-68: a trigger belongs to a project, whose repository holds the pipelines; the repository and the old name of the project are not taken
  if j.hasKey("repository"): result.error = "the repository is the project's (a group with a repository): give project, not repository"; return
  if j.hasKey("group"): result.error = "a trigger belongs to a project, the whole path of a group that has a repository: give project, not group"; return
  # D-63, D-73: the script is read from the project's repository at every firing, and from nowhere else: a script in the definition of a trigger is refused
  if j.hasKey("script"): result.error = "a script is read from git: give project (and ref and path), a script in the trigger is not taken"; return
  result.spec.groupPath = normalPath(result.spec.groupPath)
  if result.spec.groupPath.len == 0: result.error = "project is required: the path of the project, for example cinim or ci/cinim"; return
  if result.spec.groupPath.len > 400: result.error = "project is too long"; return
  for part in pathParts(result.spec.groupPath):
    if not validGroupSlug(part): result.error = "project is a path of names of groups (lowercase letters, digits and '-'): " & part; return
  if result.spec.ref0.len > 0 and not validRef(result.spec.ref0): result.error = "ref is a branch or a tag name (or a SHA)"; return
  if result.spec.scriptPath.len > 0 and not validPath(result.spec.scriptPath): result.error = "path is a relative path inside the repository"; return
  if result.spec.kind == "schedule":
    let c = parseCron(result.spec.schedule)
    if not c.ok: result.error = "schedule: " & c.error; return
  elif result.spec.schedule.len > 0: result.error = "only a schedule trigger has a schedule (a poll trigger looks at its ref once a minute)"; return
  let p = checkParams(j{"params"})
  if p.error.len > 0: result.error = "params: " & p.error; return
  result.spec.params = p.pairs

proc parseTriggerUpdate*(j: JsonNode; cur: TriggerRow): tuple[error: string, spec: TriggerSpec] =
  ## The body of a change (`PATCH .../triggers/{id}`, TRG-005): the fields named replace the trigger's own, the rest stay, and the result is checked as a trigger that is made. What may change:
  ## `params` (as a whole; `{}` clears them), `concurrency`, `ref`, `path`, and `schedule` of a schedule trigger. The name, the kind and the project make it another trigger (a webhook's secret,
  ## the runs it started), so they are not changed here; on and off are `:enable` and `:disable`.
  if j == nil or j.kind != JObject: result.error = "the body is a JSON object"; return
  for key, _ in j.pairs:
    if key in ["name", "kind", "project", "group", "repository", "script"]:
      result.error = key & " cannot be changed: make a new trigger (its runs, and a webhook's secret, belong to this one)"
      return
    if key == "enabled": result.error = "enabled cannot be changed here: POST :enable or :disable"; return
    if key notin ["params", "concurrency", "ref", "path", "schedule"]:
      result.error = "unknown field " & key & " (params, concurrency, ref, path or schedule can be changed)"
      return
  if j.len == 0: result.error = "nothing to change: give params, concurrency, ref, path or schedule"; return
  var merged = %*{"name": cur.name, "kind": cur.kind, "project": cur.groupPath, "concurrency": cur.concurrency, "ref": cur.ref0, "path": cur.scriptPath,
                  "params": (if cur.params.len > 0: parseJson(toJson(cur.params)) else: newJObject())}
  if cur.kind == "schedule": merged["schedule"] = %cur.schedule
  for key, v in j.pairs: merged[key] = v
  parseTriggerSpec(merged)

# ------------------------------------------------------------------ the rows

const columns = "t.id, t.tenant_id, o.slug, t.name, t.kind, t.schedule, t.secret_hash, t.group_id, t.script, t.concurrency, t.last_run_id, " &
                "t.last_result, t.params, t.enabled, t.created_at, t.last_fired_at, COALESCE((SELECT g.path FROM groups g WHERE g.id = t.group_id), ''), " &
                "COALESCE((SELECT g2.repository FROM groups g2 WHERE g2.id = t.group_id), ''), t.ref, t.script_path, t.seen_commit, t.last_checked_at"

proc rowOf(v: JsonNode): TriggerRow =
  TriggerRow(id: v[0].getStr, tenantId: v[1].getStr, slug: v[2].getStr, name: v[3].getStr, kind: v[4].getStr, schedule: v[5].getStr,
             secretHash: v[6].getStr, groupId: v[7].getStr, groupPath: v[16].getStr, script: v[8].getStr, concurrency: v[9].getStr, lastRunId: v[10].getStr,
             lastResult: v[11].getStr, params: fromJson(v[12].getStr), enabled: v[13].getInt > 0, createdAt: v[14].getBiggestInt div 1000,
             lastFiredAt: v[15].getBiggestInt div 1000, repository: v[17].getStr, ref0: v[18].getStr, scriptPath: v[19].getStr,
             seenCommit: v[20].getStr, lastCheckedAt: v[21].getBiggestInt div 1000)

proc view*(t: TriggerRow): JsonNode =
  ## what the API shows; never the secret or its hash
  result = %*{"id": t.id, "organization": t.slug, "name": t.name, "kind": t.kind, "project": t.groupPath, "concurrency": t.concurrency,
              "enabled": t.enabled, "created_at": t.createdAt, "last_fired_at": t.lastFiredAt, "script_bytes": t.script.len}
  if t.repository.len > 0: result["source"] = %*{"repository": t.repository, "ref": t.ref0, "path": (if t.scriptPath.len > 0: t.scriptPath else: defaultPath)}
  if t.kind == "schedule": result["schedule"] = %t.schedule
  if t.kind == "webhook": result["hook"] = %("/api/v1/hooks/" & t.id)
  if t.kind == "poll":
    result["polls_every_seconds"] = %pollEverySeconds
    result["seen_commit"] = %t.seenCommit
    result["last_checked_at"] = %t.lastCheckedAt
  if t.params.len > 0: result["params"] = parseJson(toJson(t.params))
  if t.lastRunId.len > 0: result["last_run_id"] = %t.lastRunId
  if t.lastResult.len > 0: result["last_result"] = %t.lastResult

proc selectTriggers(c: var RqClient; where: string; args: seq[JsonNode]): seq[TriggerRow] =
  var stmt = %*["SELECT " & columns & " FROM triggers t JOIN organizations o ON o.id = t.tenant_id " & where]
  for a in args: stmt.add a
  let r = c.query(%*[stmt])
  let vals = r["results"][0]{"values"}
  if vals != nil:
    for v in vals: result.add rowOf(v)

proc listTriggers*(c: var RqClient; tenantId: string): seq[TriggerRow] =
  c.selectTriggers("WHERE t.tenant_id = ? ORDER BY t.name", @[%tenantId])

proc getTrigger*(c: var RqClient; tenantId, id: string): tuple[found: bool, row: TriggerRow] =
  let l = c.selectTriggers("WHERE t.tenant_id = ? AND t.id = ?", @[%tenantId, %id])
  if l.len > 0: (true, l[0]) else: (false, TriggerRow())

proc getTriggerById*(c: var RqClient; id: string): tuple[found: bool, row: TriggerRow] =
  let l = c.selectTriggers("WHERE t.id = ?", @[%id])
  if l.len > 0: (true, l[0]) else: (false, TriggerRow())

proc countTriggers*(c: var RqClient; tenantId: string): int =
  c.query(%*[["SELECT count(*) FROM triggers WHERE tenant_id = ?", tenantId]])["results"][0]{"values"}[0][0].getInt

proc hookCommit*(body: JsonNode; t: TriggerRow): tuple[error, commit: string] =
  ## What a webhook call may say (D-63): the commit to run, and the repository only if it is the trigger's own. It carries no launch parameters, and a commit means something only to a trigger that
  ## has a repository. `error` is the 400's words.
  if body == nil or body.kind != JObject: return ("the body is empty or {\"commit\": \"...\"}", "")
  if body.hasKey("params"):
    return ("a webhook carries no params; the parameters of the trigger are used. Name the commit: {\"commit\": \"...\"}", "")
  for k in ["commit", "repository"]:
    if body.hasKey(k) and body[k].kind != JString: return (k & " must be text", "")
  if body.hasKey("repository") and body["repository"].getStr != t.repository:
    return ("repository is not this trigger's repository: a webhook cannot point the trigger elsewhere", "")
  let wanted = body{"commit"}.getStr
  if wanted.len > 0 and t.repository.len == 0: return ("this trigger has a script of its own, not a repository: there is no commit to name", "")
  if wanted.len > 0 and not validRef(wanted): return ("commit is a SHA, a branch or a tag name", "")
  ("", wanted)

proc nameTaken*(c: var RqClient; tenantId, groupId, name: string): bool =
  ## a name is unique within its project (`groupId`): two projects may both have a trigger `nightly`
  c.query(%*[["SELECT count(*) FROM triggers WHERE tenant_id = ? AND group_id = ? AND name = ?", tenantId, groupId, name]])["results"][0]{"values"}[0][0].getInt > 0

proc createTrigger*(c: var RqClient; tenantId: string; s: TriggerSpec; now: int64; groupId = ""): tuple[id, secret: string] =
  ## `secret` is the webhook's secret, shown once ("" for a schedule); `groupId` is the id of the group named by `s.groupPath` ("" = the organisation), which the caller has looked up
  result.id = newId()
  var hash = ""
  if s.kind == "webhook":
    result.secret = mintToken().secret
    hash = secretHash(result.secret)
  discard c.execute(%*[["INSERT INTO triggers (id, tenant_id, name, kind, schedule, secret_hash, group_id, script, params, concurrency, enabled, created_at, last_fired_at, repository, ref, script_path) " &
    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", result.id, tenantId, s.name, s.kind, s.schedule, hash, groupId, s.script,
    (if s.params.len > 0: toJson(s.params) else: ""), s.concurrency, (if s.enabled: 1 else: 0), now * 1000, now * 1000, "", s.ref0, s.scriptPath]])      # the repository is the project's, read at every firing

proc updateTrigger*(c: var RqClient; tenantId, id: string; s: TriggerSpec; refChanged: bool): bool =
  ## TRG-005: the changed fields of a trigger (`parseTriggerUpdate` made `s` from the trigger and the change). A poll trigger whose ref changed has seen nothing on the new one: it looks again from
  ## nothing, and runs at once on what the ref is at, as a new trigger does; one whose parameters changed keeps the commit it has seen (a change of parameters is not a new commit). False if there is
  ## no such trigger in the organisation.
  c.execute(%*[["UPDATE triggers SET schedule = ?, concurrency = ?, ref = ?, script_path = ?, params = ?, " &
                "seen_commit = CASE WHEN ? = 1 THEN '' ELSE seen_commit END, last_checked_at = CASE WHEN ? = 1 THEN 0 ELSE last_checked_at END WHERE tenant_id = ? AND id = ?",
                s.schedule, s.concurrency, s.ref0, s.scriptPath, (if s.params.len > 0: toJson(s.params) else: ""),
                (if refChanged: 1 else: 0), (if refChanged: 1 else: 0), tenantId, id]])["results"][0]{"rows_affected"}.getInt > 0

proc deleteTrigger*(c: var RqClient; tenantId, id: string): bool =
  c.execute(%*[["DELETE FROM triggers WHERE tenant_id = ? AND id = ?", tenantId, id]])["results"][0]{"rows_affected"}.getInt > 0

proc setEnabled*(c: var RqClient; tenantId, id: string; on: bool; now: int64): bool =
  ## switching a schedule on does not fire what was missed while it was off: the clock starts from now
  c.execute(%*[["UPDATE triggers SET enabled = ?, last_fired_at = CASE WHEN ? = 1 AND enabled = 0 THEN ? ELSE last_fired_at END WHERE tenant_id = ? AND id = ?",
                (if on: 1 else: 0), (if on: 1 else: 0), now * 1000, tenantId, id]])["results"][0]{"rows_affected"}.getInt > 0

proc rotateHookSecret*(c: var RqClient; tenantId, id: string): string =
  ## a new secret for a webhook, the old one stops working at once; "" if there is no such webhook
  let t = mintToken().secret
  let r = c.execute(%*[["UPDATE triggers SET secret_hash = ? WHERE tenant_id = ? AND id = ? AND kind = 'webhook'", secretHash(t), tenantId, id]])
  if r["results"][0]{"rows_affected"}.getInt > 0: t else: ""

proc authenticateHook*(c: var RqClient; id, bearer: string): tuple[ok: bool, row: TriggerRow] =
  ## the trigger a webhook call is for, if the secret is its own. An unknown id and a wrong secret look the same to the caller.
  let t = c.getTriggerById(id)
  if bearer.len == 0 or not t.found or t.row.kind != "webhook": return
  if not constantTimeEqual(secretHash(bearer), t.row.secretHash): return
  (true, t.row)

# ------------------------------------------------------------------ firing

const finalRunStates = [rsOk, rsFailed, rsAborted, rsSkipped, rsTimedOut, rsInfrastructureError]

proc unfinishedRuns(c: var RqClient; triggerId: string): seq[string] =
  ## the runs of the trigger that have not reached a final state (created, queued, running, waiting): they are what `abort_newest` waits for and `abort_previous` aborts
  var stmt = %*["SELECT id FROM runs WHERE trigger_id = ? AND state NOT IN (" & "?,".repeat(finalRunStates.len - 1) & "?) ORDER BY created_at", triggerId]
  for s in finalRunStates: stmt.add %protoName(s)
  let vals = c.query(%*[stmt])["results"][0]{"values"}
  if vals != nil:
    for v in vals: result.add v[0].getStr

proc stillRunning(c: var RqClient; triggerId: string): bool = c.unfinishedRuns(triggerId).len > 0

proc fire*(co: Core; t: TriggerRow; extra: seq[(string, string)]; now: int64; byClock = false; commit = ""; asRef = ""; actor = ""): Fired =
  ## `actor` is who fired it by hand (`actorOf`); a firing by the clock, a poll or a webhook is the trigger's own (`trigger:<id>`).
  ## Starts the trigger's run (or says why not). `extra` are launch parameters of this call; they replace the trigger's own of the same name. `commit` (a webhook's, D-63) is the commit of a trigger
  ## that reads its script from a repository; without one the trigger's `ref` is run. `asRef` is the ref the run is on when the commit is given by its hash (a poll found it at the ref).
  var c = newRq(co.rqliteUrl)
  # a manual start of a schedule does not move its clock
  let clock = if byClock or t.kind != "schedule": now else: t.lastFiredAt
  # the firing of a schedule by the clock is claimed by the move of its clock from the value that was read (a second look finds nothing to do); where the firing comes to no run the move is made
  # on its own and may be made again (it sets the same value), where it comes to a run it is a part of the transaction that makes the run (`ScheduleClaim`, docs/database.md, 6.6)
  let byTheClock = byClock and t.kind == "schedule"
  proc moveClock() =
    if byTheClock: discard c.execute(%*[["UPDATE triggers SET last_fired_at = ? WHERE id = ?", clock * 1000, t.id]])
  let org = c.query(%*[["SELECT state FROM organizations WHERE id = ?", t.tenantId]])["results"][0]{"values"}
  if org == nil or org.len == 0 or org[0][0].getStr != "active":
    moveClock()
    return Fired(reason: "organization_disabled")
  if not t.enabled and byClock: return Fired(reason: "disabled")
  if t.script.len == 0 and t.repository.len == 0:
    # D-68: the repository is the project's, read at every firing; a project that has lost its repository (or a trigger of the time before projects) has nothing to read
    discard c.execute(%*[["UPDATE triggers SET last_result = ? WHERE id = ?", "not started: the project " & t.groupPath & " has no repository", t.id]])
    moveClock()
    return Fired(reason: "project_has_no_repository", status: 409, detail: "the project " & t.groupPath & " has no repository")
  if t.concurrency == "abort_newest" and c.stillRunning(t.id):
    discard c.execute(%*[["UPDATE triggers SET last_fired_at = ?, last_result = ? WHERE id = ?", clock * 1000, "aborted the new firing: the previous run has not ended", t.id]])
    return Fired(reason: "still_running")
  var params = initOrderedTable[string, string]()
  for (k, v) in t.params: params[k] = v
  for (k, v) in extra: params[k] = v
  var pairs: seq[(string, string)]
  for k, v in params: pairs.add (k, v)
  # the script is had before anything is aborted: a firing that cannot read its repository must not stop the runs that are going
  var script = t.script
  var source = Source()
  if t.repository.len > 0:
    # D-63: a conductor of the organisation reads the script at the commit; a run that cannot be had is told in the trigger's last result
    let ask = Source(repository: t.repository, commit: (if commit.len > 0: commit else: t.ref0), path: t.scriptPath)
    let ans = checkSource(namespaceName(co.orgPrefix, co.orgShard, t.slug), ask, pairs, currentApiVersion)
    let fp = ans.fetchProblem
    if fp.status != 0 and ans.script.len == 0:
      discard c.execute(%*[["UPDATE triggers SET last_fired_at = ?, last_result = ? WHERE id = ?", clock * 1000, "not started: " & fp.message, t.id]])
      return Fired(reason: fp.code, status: fp.status, detail: fp.message)
    if ans.problemOf.len > 0:
      discard c.execute(%*[["UPDATE triggers SET last_fired_at = ?, last_result = ? WHERE id = ?", clock * 1000, "not started: " & ans.message, t.id]])
      return Fired(reason: ans.code, status: 400, detail: ans.message)
    script = ans.script
    source = Source(repository: t.repository, commit: ans.commit, path: (if t.scriptPath.len > 0: t.scriptPath else: defaultPath), refName: runRefOf(asRef, ask.commit))
  var aborted: seq[string]
  if t.concurrency == "abort_previous":
    # the newest commit is the one that matters: the runs of this trigger that have not ended are stopped first (their Pods are removed by the controllers)
    for old in c.unfinishedRuns(t.id):
      if c.abortRun(old, now).outcome == coAborted: aborted.add old
  let profile = c.ensureOrganizationProfile(t.tenantId, namespaceName(co.orgPrefix, co.orgShard, t.slug))
  if c.queueIsFull(profile):
    discard c.execute(%*[["UPDATE triggers SET last_fired_at = ?, last_result = ? WHERE id = ?", clock * 1000, "not started: the organisation has " & $maxUnfinishedRuns & " runs that have not ended", t.id]])
    return Fired(reason: "queue_full")
  let outcome = if aborted.len == 0: "started" else: "started; aborted the earlier run" & (if aborted.len > 1: "s " else: " ") & aborted.join(", ")
  if byTheClock:
    let id = co.createRun(script, t.tenantId, profile, pairs, t.id, t.groupId, source, actor = (if actor.len > 0: actor else: "trigger:" & t.id),
                          claim = ScheduleClaim(triggerId: t.id, fromMs: t.lastFiredAt * 1000, toMs: clock * 1000, lastResult: outcome))
    if id.len == 0: return Fired(reason: "claimed_by_another")
    return Fired(started: true, runId: id)
  let id = co.createRun(script, t.tenantId, profile, pairs, t.id, t.groupId, source, actor = (if actor.len > 0: actor else: "trigger:" & t.id))
  discard c.execute(%*[["UPDATE triggers SET last_fired_at = ?, last_run_id = ?, last_result = ? WHERE id = ?", clock * 1000, id, outcome, t.id]])
  Fired(started: true, runId: id)

proc fireSchedules*(co: Core; now: int64): int =
  ## One look at the clock: every enabled schedule that came due since its last firing starts one run. The claim of the firing is the compare-and-swap
  ## of `last_fired_at` from the value read to the minute that fired, made in the transaction that creates the run (`fire`, `ScheduleClaim`), so that a second core (or a second look) finds nothing to do
  ## and a claim is never left without its run.
  var c = newRq(co.rqliteUrl)
  for t in c.selectTriggers("WHERE t.kind = 'schedule' AND t.enabled = 1", @[]):
    let p = parseCron(t.schedule)
    if not p.ok: continue
    let due = p.cron.latestDue(t.lastFiredAt, now)
    if due == 0: continue
    beat(bTriggers)                              # a firing that reads its script from a repository can take a minute
    # the claim of the minute is made by `fire`, in the transaction that makes the run; this loop is one thread, and a second core would find the clock moved. An error that may have been
    # applied is not settled here: the next look reads the clock, which has moved if the firing was claimed (and then the run is there) and has not if it was not
    try:
      let f = co.fire(t, @[], due, byClock = true)
      if f.started:
        inc result
        echo "core: trigger ", t.name, " (", t.slug, ") started run ", f.runId
    except RqError, RqTransportError:
      stderr.writeLine "core: trigger " & t.name & " (" & t.slug & "): " & getCurrentExceptionMsg() & (if getCurrentException().ambiguous: " (it may have been applied; the next look finds out)" else: "")

type
  ResolvedRef* = preflight.ResolvedRef
  Resolver* = proc (t: TriggerRow): ResolvedRef {.gcsafe.}      ## what the commit of a poll trigger's ref is now (a stand-in in the tests)

proc conductorResolver*(co: Core): Resolver =
  ## the real one: a conductor of the trigger's organisation reads the ref with git
  result = proc (t: TriggerRow): ResolvedRef {.gcsafe.} =
    {.cast(gcsafe).}:
      resolveCommit(namespaceName(co.orgPrefix, co.orgShard, t.slug), t.repository, t.ref0)

proc pollTriggers*(co: Core; now: int64; resolve: Resolver): int =
  ## D-76: every enabled poll trigger that has not looked for a minute looks at its ref. A commit that is not the one seen last starts a run on it (the first look has seen none: it starts one on the commit
  ## the ref is at), the trigger remembers it, and a look that failed (no conductor, a repository that does not answer) starts nothing, keeps what was seen and says why in `last_result`; the next
  ## look is a minute later. The claim of a look is the compare-and-swap of `last_checked_at`, as for a schedule. Returns how many runs it started.
  var c = newRq(co.rqliteUrl)
  var looked = 0
  for t in c.selectTriggers("WHERE t.kind = 'poll' AND t.enabled = 1 AND t.last_checked_at <= ? ORDER BY t.last_checked_at", @[%((now - pollEverySeconds) * 1000)]):
    if looked >= pollsPerPass: break
    let claim = c.execute(%*[["UPDATE triggers SET last_checked_at = ? WHERE id = ? AND last_checked_at = ?", now * 1000, t.id, t.lastCheckedAt * 1000]])
    if claim["results"][0]{"rows_affected"}.getInt == 0: continue
    inc looked
    beat(bTriggers)
    if t.script.len == 0 and t.repository.len == 0:        # D-68: the project has no repository to look at
      discard c.execute(%*[["UPDATE triggers SET last_result = ? WHERE id = ?", "not looked at: the project " & t.groupPath & " has no repository", t.id]])
      continue
    let r = resolve(t)
    if not r.ok:
      discard c.execute(%*[["UPDATE triggers SET last_result = ? WHERE id = ?", "not looked at: " & r.code & (if r.message.len > 0: ": " & r.message else: ""), t.id]])
      continue
    c.setDefaultRef(t.groupId, r.defaultBranch)            # D-82: the base of a run falls back to the branch the repository calls its own
    if r.commit == t.seenCommit:
      if t.lastResult.startsWith("not looked at"):          # the look that failed is over: the result does not stay as the last word
        discard c.execute(%*[["UPDATE triggers SET last_result = '' WHERE id = ?", t.id]])
      continue
    # the commit is remembered whatever the firing came to: a script that cannot be read at it is said in `last_result` and not tried again every minute
    discard c.execute(%*[["UPDATE triggers SET seen_commit = ? WHERE id = ?", r.commit, t.id]])
    beat(bTriggers)
    # the poll looked at the ref `t.ref0` and found `r.commit`: the run is on that ref, though it is asked for by the hash (so that it reads exactly what the poll saw)
    let f = co.fire(t, @[], now, byClock = true, commit = r.commit, asRef = t.ref0)
    if f.started:
      inc result
      echo "core: trigger ", t.name, " (", t.slug, ") saw ", r.commit[0 ..< 12], " and started run ", f.runId

proc fillScripts*(co: Core; now: int64): int =
  ## D-93: a run started by `ci.trigger` is made at once and its script is read afterwards, from the repository, by a conductor of its organisation (as for a trigger). Until it is read the run is
  ## not led (`script_pending`); it may be waiting for approval meanwhile, and the script is read all the same, so that a script that is not there is told early. A script that is not
  ## there or does not pass the check ends the run FAILED; no conductor to read it is waited for a quarter of an hour. Returns how many runs were filled in.
  var c = newRq(co.rqliteUrl)
  let rows = c.query(%*[["SELECT r.id, COALESCE(o.slug, ''), r.source_repository, r.source_commit, r.source_path, r.created_at / 1000 FROM runs r LEFT JOIN organizations o ON o.id = r.tenant_id JOIN run_live l ON l.run_id = r.id " &
    "WHERE l.script_pending = 1 AND r.state IN (?, ?)", protoName(rsWaiting), protoName(rsQueued)]])["results"][0]{"values"}
  if rows == nil: return
  for v in rows:
    let id = v[0].getStr
    var pairs: seq[(string, string)]
    for kv in runParams(c, id): pairs.add (kv[0], kv[1])
    let ans = checkSource(namespaceName(co.orgPrefix, co.orgShard, v[1].getStr), Source(repository: v[2].getStr, commit: v[3].getStr, path: v[4].getStr), pairs, currentApiVersion)
    let fp = ans.fetchProblem
    var failCode, failMessage = ""
    if fp.status != 0 and ans.script.len == 0:
      let age = now - v[5].getBiggestInt
      if age < 900: continue
      failCode = "script_unavailable"
      failMessage = "the script could not be read: " & fp.message
    elif ans.problemOf.len > 0:
      failCode = ans.code
      failMessage = ans.message
    if failCode.len > 0:
      discard c.execute(%*[["UPDATE runs SET state = ?, updated_at = ?, finished_at = ?, version = version + 1, fail_code = ?, fail_message = ? WHERE id = ? AND state IN (?, ?)",
                            protoName(rsFailed), now * 1000, now * 1000, failCode, failMessage, id, protoName(rsWaiting), protoName(rsQueued)],
                           ["UPDATE run_live SET script_pending = 0 WHERE run_id = ?", id]], transaction = true)
      continue
    # the script is read: it becomes the run's bundle (kept once for each content, docs/database.md 5.4), and the run is no longer waiting for it
    let digest = bundleDigest(ans.script, currentApiVersion)
    discard c.execute(%*[bundleStatement(digest, ans.script, currentApiVersion, now),
                         ["UPDATE runs SET bundle_digest = ?, source_commit = ? WHERE id = ? AND bundle_digest = ''", digest, (if ans.commit.len > 0: ans.commit else: v[3].getStr), id],
                         ["UPDATE run_live SET script_pending = 0 WHERE run_id = ?", id]], transaction = true)
    let pv = c.query(%*[["SELECT profile_id FROM runs WHERE id = ?", id]])["results"][0]{"values"}
    if pv != nil and pv.len > 0: kickProfile(pv[0][0].getStr)
    inc result

proc runTriggerLoop*(a: tuple[co: Core, stop: ptr Atomic[bool]]) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    while not a.stop[].load:
      beat(bTriggers)
      try:
        discard fireSchedules(a.co, getTime().toUnix())
        block approvals:
          var ac = newRq(a.co.rqliteUrl)
          discard ac.sweepApprovals(getTime().toUnix())
          discard fillScripts(a.co, getTime().toUnix())
          discard syncStatuses(a.co.rqliteUrl, getTime().toUnix())
          discard syncWebhooks(a.co.rqliteUrl, getTime().toUnix())          # D-111: what happens to the runs, told to the addresses of the webhooks
          discard deliverAudit(a.co.rqliteUrl, getTime().toUnix())          # D-97: the audit log, to the sinks of the shard          # D-96: the state of the runs, told to the host of the repository          # D-93: the scripts of runs started by ci.trigger          # D-93: runs that wait for approval past their time, or with nobody left to approve
        discard pollTriggers(a.co, getTime().toUnix(), conductorResolver(a.co))
      except Exception as e: stderr.writeLine "core: triggers: " & $e.name & ": " & e.msg & "\n" & e.getStackTrace()
      for _ in 0 ..< loopEverySeconds * 10:
        if a.stop[].load: break
        sleep 100
