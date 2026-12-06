## The one place that makes a client of nim-kubeclient for the platform (the job controller, src/jobcontroller/k8s.nim, and the core, src/core/kubeapi.nim). Two things are done here that the
## library's own transport (`newTransport`, 0.2.0) does not do:
##  * The TLS context is ours (`common/tlsctx.nim`), so it is destroyed with the client. The library makes one with `newContext` and nothing frees it (NFR-013, CLAUDE.md): LeakSanitizer
##    reports it, and a client that is made again (a thread that starts again) would lose it.
##  * `std/httpclient` reads the status line of an answer with `split(' ')` and indexes the parts: an answer cut short (a server or a proxy under load that drops the connection in the middle
##    of the line) raises an `IndexDefect`, which is not a `CatchableError`, so the library lets it through and the process ends (measured 2026-10-18: the core exited twice under a stalled
##    database; src/common/httpguard.nim). Here the Defect becomes an `IOError`, which the client reports as the failure of the call.
## What is the library's own stays its own: the paths, the paging, the outcomes, the token read again for every request, a connection for each request and one more try after a failure.
import std/[httpclient, net, strutils]
import kubeclient
import tlsctx

proc newKubeTransport*(cfg: ClusterConfig): Transport =
  ## Like `kubeclient.newTransport`, with the context of `tlsctx` and the guard against an IndexDefect. The token file is read again for every request: a bound token is rotated.
  let timeout = if cfg.timeoutMs > 0: cfg.timeoutMs else: 30000
  var tls = newTlsContext(verifyMode = CVerifyPeer, caFile = cfg.caFile)      # declared before the clients that use it
  result = proc (meth: HttpMethod; url, body: string): HttpResult {.gcsafe.} =
    {.cast(gcsafe).}:
      var h = newHttpHeaders()
      h["Accept"] = "application/json, text/plain;q=0.9, */*;q=0.8"       # JSON for the objects, text for the log of a Pod
      if body.len > 0:
        h["Content-Type"] = "application/json"
      if cfg.tokenFile.len > 0:
        h["Authorization"] = "Bearer " & readFile(cfg.tokenFile).strip()
      for attempt in 1 .. 2:
        let client = newHttpClient(sslContext = tls.sslContext, timeout = timeout)
        try:
          let resp = client.request(url, httpMethod = meth, body = body, headers = h)
          return HttpResult(code: resp.code.int, body: resp.body)
        except IndexDefect as e:
          raise newException(IOError, "the Kubernetes API: the answer was cut short (" & e.msg & ")")
        except CatchableError:
          if attempt == 2:
            raise
        finally:
          client.close()

proc newKubeClient*(cfg: ClusterConfig): Client =
  ## a client for the API server of `cfg`
  newClient(cfg.apiBase, newKubeTransport(cfg))
