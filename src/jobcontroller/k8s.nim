## The real Backend: the Kubernetes API through nim-kubeclient (A.6, D-26; since 2026-12-06, before that the official C client). The only module of the controller that knows
## Kubernetes; it turns the platform's PodRequest into a Pod spec and answers the questions logic.nim asks of the cluster.
## SEC-010 per-job projected tokens are deferred: the shim gets the shared TLS "client" identity through a Secret.
import std/[os, json, strutils, times, base64, options]
import kubeclient
from yyjson import JsonVal, writeJson
import ../common/[kubeconn, quantity]
import backend, podsec, runvolume, shardsettings

type K8s* = object
  client: Client
  ns: string

const
  shimConfigMap = "cicd-shim"
  tlsSecret = "cicd-tls-certs"
  PersistentVolumeClaims = resource("", "v1", "persistentvolumeclaims")
  ResourceQuotas = resource("", "v1", "resourcequotas")
  Events = resource("", "v1", "events")

proc newK8s*(client: Client; ns: string): K8s = K8s(client: client, ns: ns)
  ## for a test: a client with a transport of its own

proc connectK8s*(ns, apiBase: string): K8s =
  ## In a cluster (the controller of an organisation, SHD-007) the Pod's own ServiceAccount. `apiBase` (CINIM_KUBE_API, for a controller that runs outside a cluster: a
  ## `kubectl proxy`, `http://127.0.0.1:8001`) is dialled with no token, or with the one in CINIM_KUBE_TOKEN_FILE. There is no kubeconfig: it is a context that follows the
  ## shared ~/.kube/config and drifts under unrelated work, and a client certificate that nim-kubeclient does not carry.
  let cfg =
    try: (if apiBase.len > 0: devConfig(apiBase, getEnv("CINIM_KUBE_TOKEN_FILE")) else: inClusterConfig())
    except KubeError as e:
      stderr.writeLine "jobcontroller: " & e.msg & " (outside a cluster set CINIM_KUBE_API, for example to a `kubectl proxy`)"
      quit 1
  K8s(client: newKubeClient(cfg), ns: ns)

# What the module asks of the API. A name that the client refuses (it raises ValueError and sends nothing) is an answer like any other failure here: the controller must not die of it.
proc create(k: K8s; r: Resource; json: string): WriteResult =
  try: k.client.create(r, k.ns, json)
  except ValueError as e: WriteResult(outcome: oFailed, code: 400, reason: "Invalid", detail: e.msg)

proc replace(k: K8s; r: Resource; name, json: string): WriteResult =
  try: k.client.replace(r, k.ns, name, json)
  except ValueError as e: WriteResult(outcome: oFailed, code: 400, reason: "Invalid", detail: e.msg)

proc remove(k: K8s; r: Resource; name: string; grace = -1): WriteResult =
  try: k.client.remove(r, k.ns, name, gracePeriodSeconds = grace)
  except ValueError as e: WriteResult(outcome: oFailed, code: 400, reason: "Invalid", detail: e.msg)

proc get(k: K8s; r: Resource; name: string): GetResult =
  try: k.client.getObject(r, k.ns, name)
  except ValueError as e: GetResult(error: e.msg)

proc toNode(item: JsonVal): JsonNode =
  try: parseJson(writeJson(item))
  except CatchableError: newJNull()

proc listNodes(k: K8s; r: Resource; labelSelector = ""; fieldSelector = ""): tuple[ok: bool, items: seq[JsonNode]] =
  ## every object of one kind in the namespace, page after page; ok is false when a page could not be read (what came is not the whole list)
  var items: seq[JsonNode]
  proc collect(item: JsonVal) = items.add toNode(item)
  let res =
    try: k.client.listAll(r, collect, namespace = k.ns, labelSelector = labelSelector, fieldSelector = fieldSelector)
    except ValueError as e: ListResult(error: e.msg)
  (res.ok, items)

proc parsed(body: string): JsonNode =
  try: parseJson(body)
  except JsonParsingError: newJNull()

proc refused(w: WriteResult): CreateOutcome =
  ## a create that did not go: no answer at all (code 0) is the transport's, else the API server said no
  if w.code == 0: CreateOutcome(kind: ckTransport, reason: "NoResponse", message: "no response from the Kubernetes API: " & w.detail)
  else: classifyCreateFailure(w.code, w.reason, w.detail)

proc createOrReplace(k: K8s; r: Resource; kind, name, body: string) =
  ## The shim travels in a ConfigMap that the controller makes at every start. Leaving an existing one as it is meant that a new controller image, and the shim in it, never reached a
  ## step Pod: it kept running the shim of the first controller of the namespace.
  let c = k.create(r, body)
  case c.outcome
  of oCreated: echo "jobcontroller: ensured ", kind, " ", name
  of oExists:
    let rep = k.replace(r, name, body)
    if rep.outcome == oReplaced:
      echo "jobcontroller: replaced ", kind, " ", name, " (it was there; the content of this controller's image is what runs)"
    else:
      stderr.writeLine "jobcontroller: replace " & kind & " " & name & " failed: " & rep.detail
  else:
    stderr.writeLine "jobcontroller: create " & kind & " " & name & " failed: " & c.detail

proc ensureShimAssets*(k: K8s; shimBinPath, certs: string; withCerts: bool) =
  ## Safe at every startup. The ConfigMap is unconditional: every step Pod runs through the shim, and it is replaced when it exists, so that
  ## the shim is that of the controller's own image. The Secret (the shim's TLS identity) only when logs are streamed; an existing one is replaced, so that a renewed pair
  ## reaches the step Pods that start after it.
  createOrReplace(k, ConfigMaps, "configmap", shimConfigMap, $(%*{
    "apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": shimConfigMap},
    "binaryData": {"cicd-shim": encode(readFile(shimBinPath))}}))
  if withCerts:
    createOrReplace(k, Secrets, "secret", tlsSecret, $(%*{
      "apiVersion": "v1", "kind": "Secret", "metadata": {"name": tlsSecret},
      "stringData": {"ca.pem": readFile(certs / "tls" / "ca.pem"),
                     "client.pem": readFile(certs / "tls" / "client.pem"),
                     "client.key": readFile(certs / "tls" / "client.key")}}))

var shard {.threadvar.}: ShardSettings
  ## the settings of the shard (the build profile of D-42, what a build Pod is is in podsec.nim; the volume of a run, runvolume.nim): given by the core in every answer to a
  ## poll (applyShardSettings), used by the Pod and the claim that the next step gets. The Pods are made by the thread that polls, which is the thread that applies them.

proc applyShardSettings*(s: ShardSettings) = shard = s

proc podBody(r: PodRequest): JsonNode =
  let sec = podsec.podSecurity(shard.build, r.build, r.deploy)
  let shimMount = %*{"name": "shim", "mountPath": "/cicd/shim", "readOnly": true}
  let vol = runvolume.podVolume(shard.volume, r.runId, r.image, shimMount, sec.containerCtx, sec.resources, r.volume, r.shm)
  result = %*{
    "apiVersion": "v1", "kind": "Pod",
    "metadata": {"name": r.name, "labels": {runvolume.runLabel: r.runId, runvolume.volumeLabel: runvolume.volumeId(r.runId, r.volume)}},
    "spec": {
      "restartPolicy": "Never", "automountServiceAccountToken": false,
      # the kubelet's SIGTERM -> SIGKILL window must cover the shim's own: build grace (20 s) + a short log flush
      "terminationGracePeriodSeconds": 60,
      "securityContext": sec.podCtx,
      "containers": [{"name": "step", "image": r.image, "command": r.cmd,
        "volumeMounts": (@[shimMount] & vol.mounts &
          (if r.logging: @[%*{"name": "certs", "mountPath": "/cicd/certs", "readOnly": true}] else: @[])),
        "securityContext": sec.containerCtx,
        "resources": sec.resources}],
      "volumes": (@[%*{"name": "shim", "configMap": {"name": shimConfigMap, "defaultMode": 493}}] & vol.volumes &   # the run's volume (the spool of the log and the manifest of the artifacts are on it), and an emptyDir for the shim's own files
        (if r.logging: @[%*{"name": "certs", "secret": {"secretName": tlsSecret, "items": [   # shim reads <certs-dir>/tls/{ca.pem,client.pem,client.key}
          {"key": "ca.pem", "path": "tls/ca.pem"}, {"key": "client.pem", "path": "tls/client.pem"},
          {"key": "client.key", "path": "tls/client.key"}]}}] else: @[]))}}
  if r.deployAccount.len > 0:
    # D-115: the credential of a deployment into this cluster is the Pod's own token, of the account the profile names and the operator has bound a role to; no other step has a token of the cluster
    result["spec"]["serviceAccountName"] = %r.deployAccount
    result["spec"]["automountServiceAccountToken"] = %true
  if vol.initContainers.len > 0: result["spec"]["initContainers"] = %vol.initContainers
  if vol.affinity != nil: result["spec"]["affinity"] = vol.affinity
  if vol.spread != nil: result["spec"]["topologySpreadConstraints"] = vol.spread
  let podEnv = r.podEnv
  if podEnv.len > 0:
    var env = newJArray()
    for (n, v) in podEnv: env.add %*{"name": n, "value": v}
    result["spec"]["containers"][0]["env"] = env
  for k, v in sec.labels: result["metadata"]["labels"][k] = v
  if not sec.hostUsers: result["spec"]["hostUsers"] = %false

proc drainBody(name, runId, volume, image: string; cmd: seq[string]): JsonNode =
  ## The Pod of a drain (docs/artifacts.md): the run's volume as a step Pod sees it (`/cicd/workspace`, `/cicd/state`), the shim, and the keys of the shim to reach the core, running
  ## `cicd-shim --drain`. Same security class as an ordinary step, so that it reads what a step of that user wrote. On the node of the run's other Pods when there are any (a
  ## ReadWriteOnce volume is attached to one node), anywhere else when there are none. It is a Pod of the steps' policy: DNS and the core's ports, nothing else.
  let sec = podsec.podSecurity(shard.build, false, false)
  let shimMount = %*{"name": "shim", "mountPath": "/cicd/shim", "readOnly": true}
  result = %*{
    "apiVersion": "v1", "kind": "Pod",
    "metadata": {"name": name, "labels": {runvolume.runLabel: runId, runvolume.volumeLabel: runvolume.volumeId(runId, volume), "cicd.io/drain": "true"}},
    "spec": {
      "restartPolicy": "Never", "automountServiceAccountToken": false, "terminationGracePeriodSeconds": 30,
      "securityContext": sec.podCtx,
      "containers": [{"name": "drain", "image": image, "command": cmd,
        "volumeMounts": [shimMount,
          {"name": "certs", "mountPath": "/cicd/certs", "readOnly": true},
          {"name": "data", "mountPath": "/cicd/workspace", "subPath": runvolume.workspaceDir},
          {"name": "data", "mountPath": "/cicd/state", "subPath": runvolume.stateDir}],
        "securityContext": sec.containerCtx, "resources": sec.resources}],
      "volumes": [%*{"name": "shim", "configMap": {"name": shimConfigMap, "defaultMode": 493}},
                  %*{"name": "certs", "secret": {"secretName": tlsSecret, "items": [
                    {"key": "ca.pem", "path": "tls/ca.pem"}, {"key": "client.pem", "path": "tls/client.pem"}, {"key": "client.key", "path": "tls/client.key"}]}},
                  %*{"name": "data", "persistentVolumeClaim": {"claimName": runvolume.claimName(runId, volume)}}],
      "affinity": {"podAffinity": {"preferredDuringSchedulingIgnoredDuringExecution": [
        {"weight": 100, "podAffinityTerm": {"labelSelector": {"matchLabels": {runvolume.volumeLabel: runvolume.volumeId(runId, volume)}}, "topologyKey": "kubernetes.io/hostname"}}]}}}}
  for k, v in sec.labels: result["metadata"]["labels"][k] = v
  if not sec.hostUsers: result["spec"]["hostUsers"] = %false

proc parseTime(s: string): int64 =
  try: parse(s, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc()).toTime.toUnix
  except CatchableError: 0

proc backendOf*(k: K8s): Backend =
  let kk = k            # the closures capture a copy of the handle
  Backend(
    createPod: proc (r: PodRequest): CreateOutcome =
      # 409 AlreadyExists on a poll-response retry is fine and expected (RUN-002 idempotent create)
      let w = kk.create(Pods, $podBody(r))
      if w.outcome == oFailed:
        stderr.writeLine "jobcontroller: create pod " & r.name & " failed: " & $w.code & " " & w.reason & " " & w.detail
        return w.refused
      echo "jobcontroller: created pod ", r.name
      CreateOutcome(kind: ckOk),
    createDrainPod: proc (name, runId, volume, image: string; cmd: seq[string]): CreateOutcome =
      let w = kk.create(Pods, $drainBody(name, runId, volume, image, cmd))
      if w.outcome == oFailed:
        stderr.writeLine "jobcontroller: create drain pod " & name & " failed: " & $w.code & " " & w.reason & " " & w.detail
        return w.refused
      echo "jobcontroller: created drain pod ", name
      CreateOutcome(kind: ckOk),
    readEvents: proc (name: string): seq[JsonNode] =
      ## the events whose subject is this Pod: the cluster forgets them after about an hour, so they are read when the Pod's story is over
      let l = kk.listNodes(Events, fieldSelector = "involvedObject.name=" & name)
      if l.ok: result = l.items,
    readPod: proc (name: string): JsonNode =
      ## The Pod, or what classifyPod reads: nil when the answer is not known (a timeout, a 5xx, no answer: the Pod is taken as still running), and a Status of 404 NotFound when the
      ## API server said there is no such Pod (the only failure that is taken for a loss, podverdict.nim).
      let g = kk.get(Pods, name)
      if g.found:
        let j = parsed(g.body)
        return if j.kind == JNull: nil else: j
      if g.error.len > 0: return nil
      %*{"kind": "Status", "status": "Failure", "code": 404, "reason": "NotFound"},
    readLogTail: proc (name: string): string =
      ## pods/<name>/log?tailLines=40: the shim's own CICD-SHIM lines are all that is in it. Any failure is "" (concludes nothing)
      try:
        let g = kk.client.podLog(kk.ns, name, tailLines = 40)
        if g.found: result = g.body
      except ValueError: discard,       # a name that is not a Pod's: there is no log
    deletePod: proc (name: string; graceSeconds: int): bool =
      let w = kk.remove(Pods, name, graceSeconds)
      if w.outcome == oFailed:
        stderr.writeLine "jobcontroller: delete pod " & name & " failed: " & $w.code & " " & w.reason & " " & w.detail
        return false
      echo "jobcontroller: deleted pod ", name
      true,
    ensureRunVolume: proc (runId, volume: string): CreateOutcome =
      let name = claimName(runId, volume)
      let w = kk.create(PersistentVolumeClaims, $claimBody(shard.volume, runId, volume))
      if w.outcome == oFailed:
        stderr.writeLine "jobcontroller: create claim " & name & " failed: " & $w.code & " " & w.reason & " " & w.detail
        return w.refused
      if w.outcome == oCreated: echo "jobcontroller: created claim ", name
      CreateOutcome(kind: ckOk),
    releaseRunVolume: proc (runId: string): bool =
      ## the run's claim and those of its jobs (STO-002): every claim that carries the run's label, and the run's own by name in case the list could not be read
      var names = @[claimName(runId)]
      let l = kk.listNodes(PersistentVolumeClaims, labelSelector = runLabel & "=" & runId)
      if not l.ok: return false       # not read: conclude nothing, ask again
      for it in l.items:
        let n = it{"metadata", "name"}.getStr
        if n.len > 0 and n notin names: names.add n
      var allGone = true
      for n in names:
        let w = kk.remove(PersistentVolumeClaims, n)
        if w.outcome == oFailed:
          stderr.writeLine "jobcontroller: delete claim " & n & " failed: " & $w.code & " " & w.reason & " " & w.detail
          allGone = false
      if allGone: echo "jobcontroller: released the volumes of run ", runId, " (", names.len, ")"
      allGone,
    createConductor: proc (name, secretJson, podJson: string): CreateOutcome =
      ## the conductor's Secret first (its credential; one that is there already is the same), then its Pod
      let ws = kk.create(Secrets, secretJson)
      if ws.outcome == oFailed:
        stderr.writeLine "jobcontroller: create secret " & name & " failed: " & $ws.code & " " & ws.reason & " " & ws.detail
        return ws.refused
      let wp = kk.create(Pods, podJson)
      if wp.outcome == oFailed:
        stderr.writeLine "jobcontroller: create pod " & name & " failed: " & $wp.code & " " & wp.reason & " " & wp.detail
        return wp.refused
      echo "jobcontroller: created conductor ", name
      CreateOutcome(kind: ckOk),
    readStorageQuota: proc (): tuple[used, hard: uint64] =
      ## the namespace's ResourceQuota `cinim-default` (core/orgprovision.nim): requests.storage, used and hard
      let g = kk.get(ResourceQuotas, "cinim-default")
      if not g.found: return
      let j = parsed(g.body)
      if j.kind != JObject or j{"status"}.isNil: return
      let hard = parseQuantity(j{"status", "hard", "requests.storage"}.getStr)
      let used = parseQuantity(j{"status", "used", "requests.storage"}.getStr)
      if hard.isSome and used.isSome:
        result = (used.get, hard.get),
    listConductors: proc (): tuple[ok: bool, pods: seq[ConductorPod]] =
      let l = kk.listNodes(Pods, labelSelector = "app.kubernetes.io/name=cinim-conductor")
      if not l.ok: return
      result.ok = true
      for it in l.items:
        result.pods.add(ConductorPod(name: it{"metadata", "name"}.getStr, phase: it{"status", "phase"}.getStr,
                                     image: it{"spec", "containers"}[0]{"image"}.getStr)),
    deleteConductor: proc (name: string): bool =
      let wp = kk.remove(Pods, name, 0)
      if wp.outcome == oFailed:
        stderr.writeLine "jobcontroller: delete conductor " & name & " failed: " & $wp.code & " " & wp.reason & " " & wp.detail
        return false
      let ws = kk.remove(Secrets, name)
      if ws.outcome == oFailed:
        stderr.writeLine "jobcontroller: delete secret " & name & " failed: " & $ws.code & " " & ws.reason & " " & ws.detail
      echo "jobcontroller: removed conductor ", name
      true,
    listPods: proc (): tuple[ok: bool, pods: seq[PodSummary]] =
      let l = kk.listNodes(Pods)
      if not l.ok: return
      result.ok = true
      for it in l.items:
        result.pods.add PodSummary(name: it{"metadata", "name"}.getStr, phase: it{"status", "phase"}.getStr,
                                   createdAt: parseTime(it{"metadata", "creationTimestamp"}.getStr)))
