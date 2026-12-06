## The real Backend of the job controller (src/jobcontroller/k8s.nim) against a client whose transport is a function: what it sends to the API server (method, path, query, body) and what it
## makes of the answers (the verdict of a refused create, a Pod that is gone against one that could not be read, a list in pages). Until 2026-12-06 this module held the official C client
## and nothing of it could be run without a cluster.
import std/[unittest, json, strutils, httpclient, uri, os]
import kubeclient
import jobcontroller/[k8s, backend]

type Cluster = ref object
  calls: seq[string]                     ## "METHOD path?query"
  bodies: seq[string]
  answers: seq[(int, string)]            ## the answers in order; the last one repeats
  failing: bool                          ## the transport raises (no answer at all)
  turn: int

proc newCluster(answers: varargs[(int, string)]): Cluster = Cluster(answers: @answers)

proc clientOn(c: Cluster): Client =
  newClient("", proc (meth: HttpMethod; url, body: string): HttpResult {.gcsafe.} =
    {.cast(gcsafe).}:
      c.calls.add $meth & " " & url
      c.bodies.add body
      if c.failing: raise newException(IOError, "connection refused")
      let a = c.answers[min(c.turn, c.answers.high)]
      inc c.turn
      HttpResult(code: a[0], body: a[1]))

proc k8sOn(c: Cluster; ns = "cinim-001-acme"): K8s = newK8s(clientOn(c), ns)

proc backendOn(c: Cluster; ns = "cinim-001-acme"): Backend = backendOf(k8sOn(c, ns))

proc status(code: int; reason, message: string): (int, string) =
  (code, $(%*{"kind": "Status", "status": "Failure", "code": code, "reason": reason, "message": message}))

const empty = (200, """{"items": [], "metadata": {}}""")
let podReq = PodRequest(name: "s1-abc-1-1", image: "alpine:3", runId: "s1_abc", cmd: @["/cicd/shim/cicd-shim", "--", "true"])

suite "the Pods of the controller go to the API server as the C client sent them":
  test "a Pod is a POST to the pods of the namespace, and 201 or 409 (a poll retried) is a Pod that exists":
    for answer in [(201, "{}"), status(409, "AlreadyExists", "pods \"x\" already exists")]:
      let c = newCluster(answer)
      check c.backendOn().createPod(podReq).kind == ckOk
      check c.calls == @["POST /api/v1/namespaces/cinim-001-acme/pods"]
      check parseJson(c.bodies[0])["metadata"]["name"].getStr == "s1-abc-1-1"
  test "a refusal is told as it is: a used-up quota and a server in trouble wait, anything else is for good, no answer at all is the transport's":
    check newCluster(status(403, "Forbidden", "pods \"x\" is forbidden: exceeded quota: q")).backendOn().createPod(podReq).kind == ckQuota
    check newCluster(status(429, "TooManyRequests", "slow down")).backendOn().createPod(podReq).kind == ckQuota
    check newCluster(status(500, "InternalError", "etcdserver: request timed out")).backendOn().createPod(podReq).kind == ckQuota
    let rejected = newCluster(status(403, "Forbidden", "violates PodSecurity \"restricted\"")).backendOn().createPod(podReq)
    check rejected.kind == ckRejected and rejected.reason == "Forbidden" and "PodSecurity" in rejected.message
    let c = newCluster((200, "{}"))
    c.failing = true
    check c.backendOn().createPod(podReq).kind == ckTransport
  test "a name that is not a Kubernetes name in a path sends nothing and does not stop the controller: no Pod, nothing deleted, no log":
    let c = newCluster((200, "{}"))
    let be = c.backendOn()
    check be.readPod("S1_ABC") == nil and be.readLogTail("S1_ABC") == "" and not be.deletePod("S1_ABC", 0) and not be.deleteConductor("S1_ABC")
    check c.calls.len == 0

suite "what a Pod that was asked about is":
  test "a Pod that is there is the Pod; one that the server says is not there is the Status that classifyPod reads as lost; one that could not be read is nil (taken as still running)":
    let pod = %*{"kind": "Pod", "metadata": {"name": "p"}, "status": {"phase": "Running"}}
    check newCluster((200, $pod)).backendOn().readPod("p")["status"]["phase"].getStr == "Running"
    let gone = newCluster(status(404, "NotFound", "pods \"p\" not found")).backendOn().readPod("p")
    check gone{"kind"}.getStr == "Status" and gone{"code"}.getInt == 404 and gone{"reason"}.getStr == "NotFound"
    check newCluster(status(500, "InternalError", "boom")).backendOn().readPod("p") == nil
    check newCluster(status(403, "Forbidden", "no")).backendOn().readPod("p") == nil
    let c = newCluster((200, "{}"))
    c.failing = true
    check c.backendOn().readPod("p") == nil
  test "the log tail is the last 40 lines of the Pod, and a log that cannot be read is empty":
    let c = newCluster((200, "CICD-SHIM {}\n"))
    check c.backendOn().readLogTail("p") == "CICD-SHIM {}\n"
    check c.calls == @["GET /api/v1/namespaces/cinim-001-acme/pods/p/log?tailLines=40"]
    check newCluster(status(404, "NotFound", "no")).backendOn().readLogTail("p") == ""
  test "the events of a Pod are asked for by the name of their subject":
    let c = newCluster((200, """{"items": [{"reason": "Scheduled"}, {"reason": "Pulled"}], "metadata": {}}"""))
    let ev = c.backendOn().readEvents("p")
    check ev.len == 2 and ev[1]["reason"].getStr == "Pulled"
    check c.calls.len == 1 and c.calls[0].startsWith("GET /api/v1/namespaces/cinim-001-acme/events?") and "fieldSelector=involvedObject.name%3Dp" in c.calls[0]
    check newCluster(status(500, "InternalError", "boom")).backendOn().readEvents("p").len == 0

suite "what is deleted, and how":
  test "a Pod goes with the grace period it was given, one that is already gone is as good, a refusal is false":
    let c = newCluster((200, "{}"))
    check c.backendOn().deletePod("p", 0)
    check c.calls == @["DELETE /api/v1/namespaces/cinim-001-acme/pods/p?gracePeriodSeconds=0"]
    check newCluster(status(404, "NotFound", "no")).backendOn().deletePod("p", 30)
    check not newCluster(status(403, "Forbidden", "no")).backendOn().deletePod("p", 30)
  test "the volumes of a run are the claims that carry its label and the run's own, each deleted; a list that cannot be read releases nothing":
    let c = newCluster((200, """{"items": [{"metadata": {"name": "cicd-job-s1-abc-j2"}}], "metadata": {}}"""), (200, "{}"))
    check c.backendOn().releaseRunVolume("s1_abc")
    check c.calls[0].startsWith("GET /api/v1/namespaces/cinim-001-acme/persistentvolumeclaims?") and "labelSelector=" in c.calls[0]
    check "DELETE /api/v1/namespaces/cinim-001-acme/persistentvolumeclaims/cicd-run-s1-abc" in c.calls
    check "DELETE /api/v1/namespaces/cinim-001-acme/persistentvolumeclaims/cicd-job-s1-abc-j2" in c.calls
    let c2 = newCluster(status(500, "InternalError", "boom"))
    check not c2.backendOn().releaseRunVolume("s1_abc") and c2.calls.len == 1
  test "a conductor goes with its Secret; the Pod first, the Secret then; a Pod that is gone does not stop the Secret":
    let c = newCluster((200, "{}"))
    check c.backendOn().deleteConductor("cond-1")
    check c.calls == @["DELETE /api/v1/namespaces/cinim-001-acme/pods/cond-1?gracePeriodSeconds=0", "DELETE /api/v1/namespaces/cinim-001-acme/secrets/cond-1"]

suite "lists":
  test "the Pods of a namespace are read page after page, and a page that fails makes the whole list not ok":
    let c = newCluster(
      (200, """{"items": [{"metadata": {"name": "a", "creationTimestamp": "2026-12-06T10:00:00Z"}, "status": {"phase": "Running"}}], "metadata": {"continue": "T1"}}"""),
      (200, """{"items": [{"metadata": {"name": "b"}, "status": {"phase": "Succeeded"}}], "metadata": {}}"""))
    let l = c.backendOn().listPods()
    check l.ok and l.pods.len == 2 and l.pods[0].name == "a" and l.pods[0].phase == "Running" and l.pods[0].createdAt > 0 and l.pods[1].name == "b"
    check c.calls.len == 2 and "continue=T1" in c.calls[1]
    let bad = newCluster((200, """{"items": [{"metadata": {"name": "a"}}], "metadata": {"continue": "T1"}}"""), status(410, "Expired", "gone"))
    check not bad.backendOn().listPods().ok
  test "the conductors are the Pods with the label of a conductor, with their image":
    let c = newCluster((200, """{"items": [{"metadata": {"name": "k1"}, "status": {"phase": "Running"}, "spec": {"containers": [{"image": "reg/c:1"}]}}], "metadata": {}}"""))
    let l = c.backendOn().listConductors()
    check l.ok and l.pods.len == 1 and l.pods[0].image == "reg/c:1"
    check "labelSelector=app.kubernetes.io%2Fname%3Dcinim-conductor" in c.calls[0]
  test "the storage quota is read from the ResourceQuota of the namespace":
    let c = newCluster((200, """{"status": {"hard": {"requests.storage": "10Gi"}, "used": {"requests.storage": "2Gi"}}}"""))
    let q = c.backendOn().readStorageQuota()
    check q.hard == 10'u64 * 1024 * 1024 * 1024 and q.used == 2'u64 * 1024 * 1024 * 1024
    check c.calls == @["GET /api/v1/namespaces/cinim-001-acme/resourcequotas/cinim-default"]
    check newCluster(status(404, "NotFound", "no")).backendOn().readStorageQuota() == (0'u64, 0'u64)

suite "the shim travels in a ConfigMap that is replaced when it is there":
  test "a ConfigMap that exists is replaced with a PUT of the same object":
    let dir = getTempDir() / "tk8s-shim"
    createDir(dir)
    let shim = dir / "cicd-shim"
    writeFile(shim, "binary")
    let c = newCluster(status(409, "AlreadyExists", "exists"), (200, "{}"))
    c.k8sOn().ensureShimAssets(shim, dir, withCerts = false)
    check c.calls == @["POST /api/v1/namespaces/cinim-001-acme/configmaps", "PUT /api/v1/namespaces/cinim-001-acme/configmaps/cicd-shim"]
    check parseJson(c.bodies[1])["binaryData"]["cicd-shim"].getStr == "YmluYXJ5"
    removeDir(dir)
  test "a ConfigMap that does not exist is created and nothing is replaced":
    let dir = getTempDir() / "tk8s-shim2"
    createDir(dir)
    writeFile(dir / "cicd-shim", "binary")
    let c = newCluster((201, "{}"))
    c.k8sOn().ensureShimAssets(dir / "cicd-shim", dir, withCerts = false)
    check c.calls == @["POST /api/v1/namespaces/cinim-001-acme/configmaps"]
    removeDir(dir)
