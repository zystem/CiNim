## Core shard process (D-23): scheduler (run creation, the push channel of the controllers and conductors), the log
## collector (LogIngest, StepReport, RUN-007/DAT-001) and the REST API (including the log-window read) in one process - spec 7.3's component table puts all of this in one shard
## process; the log-circuit module (loggate.nim polls the VictoriaLogs nodes and vlagent, RUN-015's launch gate)
## runs as another thread, and a watchdog thread enforces liveness_timeout and probes rqlite and the log circuit (D-29).
## One shard, one execution profile, no directory.
import std/[times, os, strutils, posix, atomics, uri]
import common/[rqlite, ctrlauth]
import health
import coreepoch, ldapauth, apiauth, archive, auditarchive, restoredrill, artifactsweep, cachestore, objectstore, schema, scheduler, triggers, artifactingest, api, logcollector, logcircuit, loggate, routerclient, orgrules, streamhub, vaultsetup, secretvault, kekprovider, certwatch

if paramCount() >= 1 and paramStr(1) == "admin-password-reset":
  # `kubectl -n <ns> exec deploy/cinim-core -- /core admin-password-reset`: a new password and a new token for the user `admin` (IAM-001, D-50), written as the line
  # of the first start; every token of that user is revoked, and the password has to be changed at the next login. This is the only way to reset the administrator's credentials: the API refuses it, so a shell in the
  # core's Pod is needed (the other users' credentials are reset by an administrator through the API).
  var uc = newRq(getEnv("CINIM_RQLITE_URL", "http://127.0.0.1:4001"))
  let made = uc.resetUserCredentials(roleAdmin, getTime().toUnix())
  if not made.ok:
    stderr.writeLine "core: there is no user admin (the users are made at the first start with the API authentication on)"
    quit 1
  echo credentialLine(made.cred)
  quit 0

if paramCount() >= 1 and paramStr(1) == "rekey":
  # `kubectl -n <ns> exec deploy/cinim-core -- /core rekey [--dry-run]` (D-80, docs/hardware-key.md): the master key moves to another key service, the new one given by CINIM_NEW_KEYSERVICE_*
  # next to the old one that the core runs with. Every data key of an organisation and the check text of the vault are opened with the old key and sealed with the new
  # one (the secrets themselves are not touched); with --dry-run nothing changes. Then the core is started with the new key. Safe to run again.
  let dry = paramCount() >= 2 and paramStr(2) == "--dry-run"
  if not keyGiven():
    stderr.writeLine "core: " & noKeyText & ": nothing to move from"
    quit 1
  let mo = resolveMasterSecret(getEnv("CINIM_RQLITE_URL", "http://127.0.0.1:4001"))
  if not mo.ok:
    stderr.writeLine "core: the master secret: " & mo.error
    quit 1
  let oldK = buildKek()
  if not oldK.ok:
    stderr.writeLine "core: the old key: " & oldK.error
    quit 1
  let newK = buildNewKek()
  if not newK.ok:
    stderr.writeLine "core: the new key: " & newK.error
    quit 1
  if oldK.kek.id == newK.kek.id:
    stderr.writeLine "core: the new key is the old one (" & oldK.kek.id & "): nothing to move"
    quit 1
  var rc = newRq(getEnv("CINIM_RQLITE_URL", "http://127.0.0.1:4001"))
  let rep = rc.rekeySealed(oldK.kek, newK.kek, dryRun = dry)
  echo (if dry: "dry run: " else: ""), "from ", oldK.kek.id, " to ", newK.kek.id, ": ", (if dry: "would move " else: "moved "), rep.moved, ", already moved: ", rep.already, ", failed: ", rep.failed
  for e in rep.errors: stderr.writeLine "  " & e
  if rep.retry: stderr.writeLine "core: a key service did not answer: run it again"
  if rep.ok and not dry: echo "core: start the core with the new key now (docs/hardware-key.md); the old key opens nothing in this database any more"
  quit (if rep.ok: 0 else: 1)

if paramCount() >= 1 and paramStr(1) == "restore-drill":
  # `/core restore-drill begin|verify ...` (docs/database.md, section 9): the two steps of the daily check that the backup of rqlite can be restored; the CronJob of the chart runs them, with a node
  # of rqlite that restores the backup between them (core/restoredrill.nim)
  quit runDrill(commandLineParams()[1 .. ^1])

if paramCount() >= 3 and paramStr(1) == "conductor-credential":
  # `/core conductor-credential <namespace> <conductor id>`: what a conductor of that organisation proves itself with (IAM-003). The controller will
  # hand it to the conductors it makes (docs/conductors.md phase 3); a conductor started by hand is given it this way.
  let certsDir = getEnv("CINIM_CERTS", getCurrentDir() / "tests" / "certs")
  let m = resolveMasterSecret(getEnv("CINIM_RQLITE_URL", "http://127.0.0.1:4001"))
  if not m.ok:
    stderr.writeLine "core: the master secret: " & m.error
    quit 1
  echo conductorCredential(coreSecretKey(certsDir), paramStr(2), paramStr(3))
  quit 0

if unenrolledControllers:
  stderr.writeLine "core: CINIM_UNENROLLED_CONTROLLERS=on: a controller of a namespace with no identity is served (development only)"

let
  rqliteUrl = getEnv("CINIM_RQLITE_URL", "http://127.0.0.1:4001")
  namespace = getEnv("CINIM_NAMESPACE", "cinim")
  certs = getEnv("CINIM_CERTS", getCurrentDir() / "tests" / "certs")
  apiPort = parseInt(getEnv("CINIM_API_PORT", "18081"))
  stepReportPort = parseInt(getEnv("CINIM_STEPREPORT_PORT", "19742"))
  statusPort = parseInt(getEnv("CINIM_STATUS_PORT", "19746"))     ## the state of the shims, apart from the log (D-75)
  logIngestPort = parseInt(getEnv("CINIM_LOGINGEST_PORT", "19743"))
  artifactPort = parseInt(getEnv("CINIM_ARTIFACTINGEST_PORT", "19744"))
  streamPort = parseInt(getEnv("CINIM_STREAM_PORT", "19745"))   ## the push channel of the controllers (docs/conductors.md section 12)
  vlagentUrl = getEnv("CINIM_VLAGENT_URL", "http://127.0.0.1:19429/insert/jsonline")
  # one VictoriaLogs node URL, or several separated by commas, in the same order as vlagent's remoteWrite list
  # (vlagent labels its per-destination queues by that position); reads still go to the first node
  victoriaLogsUrls = getEnv("CINIM_VICTORIALOGS_URL", "http://127.0.0.1:19428").split(',')
  victoriaLogsUrl = victoriaLogsUrls[0]
  # RUN-015 launch gate. "off" exists only for test setups that run no log circuit at all (the open question Q-16
  # - an emergency bypass in production - is the owner's call and is not decided here); it is announced loudly.
  launchGateOff = getEnv("CINIM_LAUNCH_GATE", "on") == "off"
  # SHD-006: the router of the `multi` mode. Without CINIM_ROUTER_URL there is no router (the `single` mode).
  shardName = getEnv("CINIM_SHARD", "001")
  routerUrl = getEnv("CINIM_ROUTER_URL").strip(chars = {'/', ' '})
  routerKey = getEnv("CINIM_ROUTER_KEY")
  publicUrl = getEnv("CINIM_PUBLIC_URL").strip(chars = {'/', ' '})   ## https://<domain><basePath>: the URL of an organisation is <publicUrl>/<slug>/
  routerInterval = parseInt(getEnv("CINIM_ROUTER_INTERVAL", "60"))

type
  Args = tuple[co: Core, port: int]
  StepReportArgs = tuple[rqliteUrl, certs: string, port: int, profileId: string]

proc runStream(a: Args) {.thread.} =
  defer: GC_fullCollect()
  serveStream(a.co, a.port)
proc runLogIngest(a: tuple[co: Collector, certs: string, port: int]) {.thread.} =
  defer: GC_fullCollect()
  serveLogIngest(a.co, a.certs, a.port)
proc runStepReport(a: StepReportArgs) {.thread.} =
  defer: GC_fullCollect()
  serveStepReport(a.rqliteUrl, a.certs, a.port, a.profileId)
proc runStatus(a: tuple[rqliteUrl, certs: string, port: int]) {.thread.} =
  defer: GC_fullCollect()
  serveStatus(a.rqliteUrl, a.certs, a.port)
proc runLogBookkeeping(rqliteUrl: string) {.thread.} =
  defer: GC_fullCollect()
  serveBookkeeping(rqliteUrl)

const
  artifactSweepSeconds = 600.0       ## how often the artifacts are looked at (DAT-006)
  historySweepSeconds = 300.0        ## how often finished runs are exported and the terms of keeping are applied (docs/database.md, 5.5)

proc exitImmediately(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}
  ## `quit` runs the exit handlers of Nim while the other threads still work, and they crash; `_exit` does not (as in `vaultsetup.nim`)

proc onFenced(epoch: int64) {.nimcall, gcsafe.} =
  ## another core holds the writer epoch (docs/database.md, 6.7): this one is not the writer and ends at once; Kubernetes starts a core again, which takes the epoch over
  stderr.writeLine "core: FATAL: another core holds the writer epoch (this core's was " & $epoch & "): exiting"
  flushFile(stderr)
  exitImmediately(1)

proc runWatchdog(a: tuple[rqliteUrl, profileId, certs: string, startedAt: int64]) {.thread.} =
  ## every few seconds: steps whose Pod never came up or whose shim went quiet (liveness_timeout, D-29)
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(a.rqliteUrl)
    var lastSweep = 0.0
    var lastHistory = 0.0
    var archiveState = newArchiveState()
    var certs: CertWatch
    let certEvery = reloadSecondsFromEnv()
    while not stopServers.load:
      beat(bWatchdog)
      try:
        let held = processEpoch()
        if held != 0 and not c.epochIsCurrent(held): onFenced(held)      # a core that writes seldom still finds out that it was replaced (docs/database.md, 6.7)
        discard certs.checkCerts(a.certs, certEvery)          # the files of the keys changed: the channels start again with them (core/certwatch.nim)
        probeAndAge(c, a.startedAt)
        watchdogPass(c, a.profileId, a.startedAt)
        if epochTime() - lastSweep >= artifactSweepSeconds:
          # DAT-006: expired artifacts, abandoned uploads and orphans leave the stores (core/artifactsweep.nim); only when a store is set up; each row is dealt with in the store it was written to (D-59)
          lastSweep = epochTime()
          if storesReady():
            let ss = newStoreSet()
            let rep = c.sweepArtifacts(ss, getTime().toUnix(), retentionFromEnv(), abandonAfterFromEnv())
            if rep.expired + rep.abandoned + rep.orphans + rep.failed > 0:
              echo "core: artifacts swept: ", rep.expired, " expired, ", rep.abandoned, " abandoned uploads, ", rep.orphans, " of runs that are gone, ", rep.failed, " left for the next pass"
            let cr = c.sweepCaches(ss, getTime().toUnix(), cacheRetentionFromEnv())      # DAT-004: caches not used for the retention, and abandoned uploads
            if cr.expired + cr.abandoned + cr.failed > 0:
              echo "core: caches swept: ", cr.expired, " not used for long, ", cr.abandoned, " abandoned uploads, ", cr.failed, " left for the next pass"
        if epochTime() - lastHistory >= historySweepSeconds:
          # docs/database.md, 5.5: runs that ended a term ago go to the store of the history and lose their rows; runs past their retention are deleted (core/archive.nim)
          lastHistory = epochTime()
          let hr = c.historyPass(newStoreSet(), archiveState, getTime().toUnix(), shardTerms(), storesReady())
          if hr.exported + hr.broken + hr.failed + hr.runsDeleted + hr.rowsDeleted + hr.bundlesDeleted > 0:
            echo "core: history: ", hr.exported, " runs exported, ", hr.broken, " not exported (their journal does not check), ", hr.failed, " left for the next pass, ", hr.rowsDeleted, " rows and ",
                 hr.runsDeleted, " runs deleted (", hr.archivesDeleted, " archives), ", hr.bundlesDeleted, " bundles"
          if storesReady():
            # docs/database.md, 5.8: the events of the audit a week short of their term are written to the store of the purpose audit as segments of the chain (core/auditarchive.nim)
            let ar = c.archiveAudit(newStoreSet(), getTime().toUnix())
            if ar.written + ar.failed + ar.broken > 0:
              echo "core: audit archive: ", ar.written, " segments written, ", ar.failed, " not taken by the store (left for the next pass), ", ar.broken, " not written (their chain does not check)"
      except Exception as e: stderr.writeLine "core: watchdog: " & $e.name & ": " & e.msg & "\n" & e.getStackTrace()
      for _ in 0 ..< 50:
        if stopServers.load: break
        sleep 100
proc runArtifactIngest(a: tuple[rqliteUrl, certs: string, port: int]) {.thread.} =
  defer: GC_fullCollect()
  serveArtifactIngest(a.rqliteUrl, a.certs, a.port)
proc runLogGate(a: tuple[w: Watch, stop: ptr Atomic[bool]]) {.thread.} =
  defer: GC_fullCollect()
  serveLogGate(a.w, a.stop)

proc runRouterClient(a: tuple[rqliteUrl: string]) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    let url = a.rqliteUrl
    proc readOrgs(): seq[OwnOrg] {.gcsafe.} =
      {.cast(gcsafe).}:
        var c = newRq(url)
        for o in c.listOrganizationRows():
          if o.state == "active": result.add OwnOrg(slug: o.slug, name: o.name)
    serveRouterClient(readOrgs, addr stopServers)

proc main() =
  # D-60: the stores are the storage module's; the core holds its address and the secret its calls are signed with (a Secret of the shard)
  configureStorage(getEnv("CINIM_STORAGE_URL"), getEnv("CINIM_STORAGE_TOKEN"), shardName, getEnv("CINIM_STORAGE_DIRECT_URL"))
  setStdIoUnbuffered()           # a supervisor that kills the process must still find its log complete
  var c = newRq(rqliteUrl)
  var profileId: string
  try:
    migrate(c)
    profileId = seedDefaultProfile(c, namespace)
    # the writer epoch (docs/database.md, 6.7): this core takes it over from any core that is still running, and every write of the process goes under it from now on; the core that was
    # replaced finds its writes refused and ends. A safeguard for two cores that overlap (a rolling update), not an election: Kubernetes keeps one core and kills one that fails its probe
    let holder = getEnv("HOSTNAME", "core")
    let epoch = c.takeEpoch(holder)
    setProcessEpoch(epoch)
    setFencedHook(onFenced)
    echo "core: writer epoch ", epoch, " (", holder, ")"
  except CatchableError as e:
    # in a cluster this happens while rqlite is still starting: say what failed, exit, and let Kubernetes start the core again
    stderr.writeLine "core: cannot use the database at " & rqliteUrl & " (CINIM_RQLITE_URL): " & e.msg
    quit 1
  for f in ["ca.pem", "core.pem", "core.key"]:
    if not fileExists(certs / "tls" / f):
      stderr.writeLine "core: the transport key " & (certs / "tls" / f) & " is missing (CINIM_CERTS; in a cluster the chart's tls values: cert-manager, or tls.secretName; tools/grpc/gen_tls.sh makes the set)"
      quit 2
  # the master secret: in the database, sealed by the key of the secrets (a key service). Before any thread that uses it.
  block:
    let m = resolveMasterSecret(rqliteUrl)
    if not m.ok:
      stderr.writeLine "core: FATAL: the master secret: " & m.error
      stderr.writeLine (if m.retry: "core: exiting; the key service may be back in a moment: Kubernetes starts the core again" else: "core: exiting; waiting will not help, a person must look")
      flushFile(stderr)
      quit 1
  let co = Core(rqliteUrl: rqliteUrl, profileId: profileId, namespace: namespace, certs: certs,
                orgPrefix: getEnv("CINIM_NAMESPACE_PREFIX", "cinim"), orgShard: shardName, buildOn: getEnv("CINIM_BUILD", "off") == "on", deployOn: getEnv("CINIM_DEPLOY", "off") == "on",
                victoriaLogsUrl: victoriaLogsUrl)
  echo "core: profile=", profileId, " namespace=", namespace

  let agent = parseUri(vlagentUrl)
  let watch = Watch(nodes: victoriaLogsUrls, agentUrl: agent.scheme & "://" & agent.hostname & (if agent.port.len > 0: ":" & agent.port else: ""),
                    cfg: defaultConfig(), disabled: launchGateOff)
  initGate(watch)
  if not validShardName(shardName):
    stderr.writeLine "core: CINIM_SHARD must be made of digits only (SHD-001), got '" & shardName & "'"
    quit 2
  configure(RouterConfig(url: routerUrl, key: routerKey, coreId: getEnv("CINIM_CORE_ID", shardName), publicBase: publicUrl,
                         intervalSec: routerInterval))
  var routerThread: Thread[tuple[rqliteUrl: string]]
  if routerUrl.len > 0:
    let unsupported = urlSupported(routerUrl)
    if unsupported.len > 0 or routerKey.len == 0:
      stderr.writeLine "core: router: " & (if unsupported.len > 0: unsupported else: "CINIM_ROUTER_KEY is required")
      quit 2
    if publicUrl.len == 0: echo "core: WARNING - CINIM_PUBLIC_URL is not set: organisations are registered without a URL"
    createThread(routerThread, runRouterClient, (rqliteUrl,))
    echo "core: registering with the router ", routerUrl, " as ", getEnv("CINIM_CORE_ID", shardName), " every ", routerInterval, " s"
  if launchGateOff: echo "core: WARNING - launch gate DISABLED (CINIM_LAUNCH_GATE=off): steps start whatever the log circuit does"
  var gateThread: Thread[tuple[w: Watch, stop: ptr Atomic[bool]]]
  if not launchGateOff:
    createThread(gateThread, runLogGate, (watch, addr stopServers))
  startReconciler(co)      # SHD-008: the organisations against their objects, and the retention of a switched-off one
  startLdapSync(rqliteUrl, (try: parseInt(getEnv("CINIM_LDAP_SYNC_SECONDS", "900")) except ValueError: 900), addr stopServers)      # D-87: the accounts of the directories against the directories
  var stepReportThread: Thread[StepReportArgs]
  var logIngestThread: Thread[tuple[co: Collector, certs: string, port: int]]
  var streamThread: Thread[Args]
  createThread(streamThread, runStream, (co, streamPort))
  createThread(logIngestThread, runLogIngest,
    (Collector(rqliteUrl: rqliteUrl, vlagentUrl: vlagentUrl), certs, logIngestPort))
  createThread(stepReportThread, runStepReport, (rqliteUrl, certs, stepReportPort, profileId))
  var statusThread: Thread[tuple[rqliteUrl, certs: string, port: int]]
  createThread(statusThread, runStatus, (rqliteUrl, certs, statusPort))
  var bookkeepingThread: Thread[string]
  createThread(bookkeepingThread, runLogBookkeeping, rqliteUrl)
  var artifactThread: Thread[tuple[rqliteUrl, certs: string, port: int]]
  createThread(artifactThread, runArtifactIngest, (rqliteUrl, certs, artifactPort))
  var triggerThread: Thread[tuple[co: Core, stop: ptr Atomic[bool]]]
  createThread(triggerThread, runTriggerLoop, (co, addr stopServers))
  var watchdogThread: Thread[tuple[rqliteUrl, profileId, certs: string, startedAt: int64]]
  createThread(watchdogThread, runWatchdog, (rqliteUrl, profileId, certs, getTime().toUnix()))
  echo "core: LogIngest on ", logIngestPort, ", ArtifactIngest on ", artifactPort, ", the push channel on ", streamPort, ", StepReport on ", stepReportPort, ", Status on ", statusPort, ", API on ", apiPort
  serveApi(co, apiPort)   # returns immediately: GuildenStern runs its own thread pool (D-25)
  # GuildenStern installs its own SIGTERM/SIGINT handler that only stops *its* threads, and the loop that
  # used to sit here (`while true: sleep`) never noticed - so the process ignored SIGTERM and a supervisor
  # (systemd, kubectl delete) had to wait out its kill timeout. Take the signals over once the server is up:
  # set the flag every REP-server thread already polls (they wake at least every 200 ms) and leave.
  proc onSignal(sig: cint) {.noconv.} = stopServers.store(true)
  signal(SIGTERM, onSignal)
  signal(SIGINT, onSignal)
  while not stopServers.load: sleep(100)
  echo "core: stopping"
  joinThread(stepReportThread)
  joinThread(statusThread)
  joinThread(bookkeepingThread)
  joinThread(logIngestThread)
  joinThread(watchdogThread)
  joinThread(triggerThread)
  joinThread(artifactThread)
  joinVault()
  if not launchGateOff: joinThread(gateThread)
  if routerUrl.len > 0: joinThread(routerThread)
  joinReconciler()
  joinLdapSync()

main()
