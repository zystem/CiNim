## The core's KubeApi (src/core/kubeapi.nim): the HTTP threads share one client, which keeps a TLS context and a closure that ORC counts without atomics, so a call holds a lock:
## two calls are never inside the transport at once (NFR-013). And what the module makes of the answers of the API server, through a fake transport.
import std/[unittest, json, strutils, atomics, os]
import ../../src/core/kubeapi

var
  inside, overlaps, served: Atomic[int]
  shared: KubeApi

proc slowTransport(meth, path, body: string): tuple[code: int, body: string] =
  if inside.fetchAdd(1) != 0: overlaps.atomicInc
  sleep 1
  discard inside.fetchSub(1)
  served.atomicInc
  (200, """{"metadata": {"name": "x"}, "items": [], "status": {}}""")

const threads = 6
const callsEach = 25

proc worker(id: int) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    for i in 1 .. callsEach:
      if id mod 2 == 0: discard shared.getObject("Pod", "ns", "p")
      else: discard shared.listObjects("Pod", "ns", "a=b")

suite "NFR-013 the HTTP threads share one client, one call at a time":
  var ts: array[threads, Thread[int]]
  test "calls from several threads through one KubeApi are never inside the transport together":
    shared = kubeApiOf(slowTransport)
    for i in 0 ..< threads: createThread(ts[i], worker, i)
    for i in 0 ..< threads: joinThread(ts[i])
    check served.load == threads * callsEach and overlaps.load == 0

proc answering(code: int; body: string): KubeApi =
  kubeApiOf(proc (meth, path, b: string): tuple[code: int, body: string] = (code, body))

suite "what the core makes of the answers":
  test "create: 201 made, 409 already there, anything else is a failure with the message of the server":
    let o = %*{"metadata": {"name": "x"}}
    check answering(201, "{}").create("Secret", "ns", o).outcome == oCreated
    check answering(409, "{}").create("Secret", "ns", o).outcome == oExists
    let r = answering(403, """{"kind": "Status", "message": "secrets is forbidden"}""").create("Secret", "ns", o)
    check r.outcome == oFailed and r.code == 403 and "forbidden" in r.detail
  test "a name that is not a Kubernetes name is a failed call, an unknown kind is a ValueError":
    let o = %*{}
    check answering(201, "{}").create("Secret", "NS", o).outcome == oFailed
    check answering(200, "{}").remove("Secret", "ns", "Bad_Name").outcome == oFailed
    expect ValueError: discard answering(201, "{}").create("Foo", "ns", o)
  test "remove: 200 gone, 404 is as good, the rest failed":
    check answering(200, "{}").remove("Pod", "ns", "p").outcome == oDeleted
    check answering(404, "{}").remove("Pod", "ns", "p").outcome == oAbsent
    check answering(500, "{}").remove("Pod", "ns", "p").outcome == oFailed
  test "getObject: the object, a clean 404 (no error), an error that says why":
    let g = answering(200, """{"metadata": {"name": "p"}}""").getObject("Pod", "ns", "p")
    check g.found and g.obj["metadata"]["name"].getStr == "p"
    let nf = answering(404, "{}").getObject("Pod", "ns", "p")
    check not nf.found and nf.error.len == 0
    check answering(403, """{"message": "no"}""").getObject("Pod", "ns", "p").error == "no"
    check answering(200, "<html>").getObject("Pod", "ns", "p").error == "the answer was not JSON"
  test "a list is every page; a page that fails gives no items and the reason":
    var turn = 0
    let paged = kubeApiOf(proc (meth, path, b: string): tuple[code: int, body: string] =
      inc turn
      if turn == 1: (200, """{"items": [{"metadata": {"name": "a"}}], "metadata": {"continue": "C"}}""")
      else: (200, """{"items": [{"metadata": {"name": "b"}}], "metadata": {}}"""))
    let l = paged.listObjects("Pod", "ns", "x=y")
    check l.error == "" and l.items.len == 2 and l.items[1]["metadata"]["name"].getStr == "b"
    check answering(403, """{"message": "pods is forbidden"}""").listNamespaces("a=b").error.contains "pods is forbidden"
  test "the paths of the kinds the core handles":
    check collectionPath("Namespace", "") == "/api/v1/namespaces"
    check objectPath("CiliumNetworkPolicy", "x", "y") == "/apis/cilium.io/v2/namespaces/x/ciliumnetworkpolicies/y"
