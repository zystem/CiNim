## The core's view of the Kubernetes API (SHD-007): create, read, list and delete the objects of an organisation with the Pod's ServiceAccount token and CA.
## Since 2026-12-06 the calls are made by nim-kubeclient (github.com/zystem/nim-kubeclient), as the job controller's are (src/jobcontroller/k8s.nim); before that this module had a
## client of its own over std/httpclient. What stays here is what is the core's: the kinds it handles by name (`resourceOf`), the result types its code has always read, and
## a seam for the tests, which put a function in place of the network (`kubeApiOf`).
import std/[json, httpclient, locks]
from kubeclient import nil
from yyjson import JsonVal, writeJson

type
  KubeTransport* = proc (meth, path, body: string): tuple[code: int, body: string] {.closure.}
    ## what a test puts in place of the network: the method, the path with its query, the body; the code and the body of the answer

  KubeApi* = object
    client: kubeclient.Client
    ready: bool                 ## false: there is no cluster (the core runs outside Kubernetes, or provisioning is off)

  Outcome* = enum
    oCreated, oExists, oDeleted, oAbsent, oFailed

  KubeResult* = object
    outcome*: Outcome
    code*: int
    detail*: string             ## the API server's message when it failed

func available*(k: KubeApi): bool = k.ready

# One call at a time through the clients of this process. A client keeps one TLS context and a closure, and ORC counts the references to them without atomics: two threads that call through
# the same client (the HTTP threads share the one of api.nim) would corrupt the count. The calls are few and each is short, and a lock that is no allocation leaves nothing for LeakSanitizer.
# The clients are made once, at the start of a process or of a thread, never for a request (NFR-013): the context of a client is destroyed with it (kubeclient 0.2.1 and later, 0.3.0 now).
var callLock: Lock
initLock(callLock)

func resourceOf(kind: string): kubeclient.Resource =
  ## the kinds the core creates and where each lives
  case kind
  of "Namespace": kubeclient.Namespaces
  of "ServiceAccount": kubeclient.ServiceAccounts
  of "Secret": kubeclient.Secrets
  of "PersistentVolumeClaim": kubeclient.resource("", "v1", "persistentvolumeclaims")
  of "ResourceQuota": kubeclient.resource("", "v1", "resourcequotas")
  of "LimitRange": kubeclient.resource("", "v1", "limitranges")
  of "Deployment": kubeclient.Deployments
  of "Pod": kubeclient.Pods
  of "RoleBinding": kubeclient.resource("rbac.authorization.k8s.io", "v1", "rolebindings")
  of "NetworkPolicy": kubeclient.resource("networking.k8s.io", "v1", "networkpolicies")
  of "Ingress": kubeclient.resource("networking.k8s.io", "v1", "ingresses")
  of "CiliumNetworkPolicy": kubeclient.resource("cilium.io", "v2", "ciliumnetworkpolicies")
  else: raise newException(ValueError, "the core does not handle objects of kind " & kind)

func collectionPath*(kind, namespace: string): string = kubeclient.collectionPath(resourceOf(kind), namespace)

func objectPath*(kind, namespace, name: string): string = kubeclient.objectPath(resourceOf(kind), namespace, name)

proc kubeApiOf*(transport: KubeTransport): KubeApi =
  ## for a test: the calls go to `transport`, with the path as the API server would see it
  KubeApi(ready: true, client: kubeclient.newClient("", proc (meth: HttpMethod; url, body: string): kubeclient.HttpResult {.gcsafe.} =
    {.cast(gcsafe).}:
      let r = transport($meth, url, body)
      kubeclient.HttpResult(code: r.code, body: r.body)))

proc refused(e: ref ValueError): KubeResult =
  ## a name that the client refuses (it sends nothing) is a failed call like any other, and tells so
  KubeResult(outcome: oFailed, code: 400, detail: e.msg)

proc created(w: kubeclient.WriteResult): KubeResult =
  case w.outcome
  of kubeclient.oCreated: KubeResult(outcome: oCreated, code: w.code)
  of kubeclient.oExists: KubeResult(outcome: oExists, code: w.code)
  else: KubeResult(outcome: oFailed, code: w.code, detail: w.detail)

proc create*(k: KubeApi; kind, namespace: string; obj: JsonNode): KubeResult =
  ## 201 is created; 409 (AlreadyExists) is as good: creating again is how a retry and the reconciliation work
  let r = resourceOf(kind)
  let body = $obj
  acquire callLock
  defer: release callLock
  try: created(kubeclient.create(k.client, r, namespace, body))
  except ValueError as e: refused(e)

proc getObject*(k: KubeApi; kind, namespace, name: string): tuple[found: bool, obj: JsonNode, error: string] =
  ## reading what the core itself made, for the reconciliation (SHD-008); only the kinds that its ClusterRole lets it read are asked for
  ## (namespaces, and the ones that `get` is granted on in the chart). error "" with found false is a clean 404
  let r = resourceOf(kind)
  acquire callLock
  defer: release callLock
  let g =
    try: kubeclient.getObject(k.client, r, namespace, name)
    except ValueError as e: return (false, nil, e.msg)
  if g.error.len > 0: return (false, nil, g.error)
  if not g.found: return (false, nil, "")
  try: (true, parseJson(g.body), "")
  except CatchableError: (false, nil, "the answer was not JSON")

proc listKind(k: KubeApi; r: kubeclient.Resource; namespace, labelSelector: string): tuple[items: seq[JsonNode], error: string] =
  ## every object of one kind with a label, page after page. An error gives no items: what came is not the whole list
  var items: seq[JsonNode]
  var unreadable = ""
  proc collect(item: JsonVal) =
    try: items.add parseJson(writeJson(item))
    except CatchableError: unreadable = "the answer was not JSON"
  acquire callLock
  defer: release callLock
  let res =
    try: kubeclient.listAll(k.client, r, collect, namespace = namespace, labelSelector = labelSelector)
    except ValueError as e: return (@[], e.msg)
  if not res.ok: return (@[], res.error)
  if unreadable.len > 0: return (@[], unreadable)
  (items, "")

proc listNamespaces*(k: KubeApi; labelSelector: string): tuple[items: seq[JsonNode], error: string] =
  ## the namespaces with a label, as the API returns them (the core may `list` namespaces)
  k.listKind(kubeclient.Namespaces, "", labelSelector)

proc listObjects*(k: KubeApi; kind, namespace, labelSelector: string): tuple[items: seq[JsonNode], error: string] =
  ## the objects of one kind in a namespace with a label (the core lists the controller Pods of an organisation, SHD-008)
  k.listKind(resourceOf(kind), namespace, labelSelector)

proc remove*(k: KubeApi; kind, namespace, name: string): KubeResult =
  ## 404 is as good as a delete: the object is gone either way
  let r = resourceOf(kind)
  acquire callLock
  defer: release callLock
  let w =
    try: kubeclient.remove(k.client, r, namespace, name)
    except ValueError as e: return refused(e)
  case w.outcome
  of kubeclient.oDeleted: KubeResult(outcome: oDeleted, code: w.code)
  of kubeclient.oAbsent: KubeResult(outcome: oAbsent, code: w.code)
  else: KubeResult(outcome: oFailed, code: w.code, detail: w.detail)

const requestTimeoutMs = 15000

proc inClusterAt*(host, port, tokenFile, caFile: string): KubeApi =
  ## the Kubernetes API at `host:port` over TLS, checked against `caFile`, with the token of `tokenFile` (read again for every request: a projected ServiceAccount token is rotated by the kubelet)
  KubeApi(ready: true, client: kubeclient.newClient(kubeclient.ClusterConfig(apiBase: "https://" & host & ":" & port, tokenFile: tokenFile, caFile: caFile, timeoutMs: requestTimeoutMs)))

proc inCluster*(): KubeApi =
  ## the Pod's own ServiceAccount; not available when there is none, i.e. outside a cluster
  try:
    var cfg = kubeclient.inClusterConfig()
    cfg.timeoutMs = requestTimeoutMs
    KubeApi(ready: true, client: kubeclient.newClient(cfg))
  except kubeclient.KubeError:
    KubeApi()

proc ownNamespace*(): string =
  ## the namespace this Pod runs in (the namespace of the shard); "" outside a cluster
  kubeclient.ownNamespace()
