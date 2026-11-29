## A TLS context of std/net with a destructor (NFR-013). `net.newContext` gives a `ref` that nothing frees: what OpenSSL keeps for a context (17 KB and more) stays until `destroyContext` is called. The
## core made one for every request to the Kubernetes API and grew by 13.5 MiB an hour doing nothing (2026-11-29). So `newContext` is called here and nowhere else in src/ (tests/unit/trepository.nim),
## and what comes out of here is destroyed by the compiler: at the end of the scope, or with the object that holds it. It is not copied.
## A connection that is open keeps its own reference to the context (OpenSSL counts them); a new connection must not be made from a destroyed one, so a `TlsContext` is held as long as the client or the
## socket that was given its `sslContext`: declare it before the client.
import std/net

when defined(ssl):
  type TlsContext* = object
    context: SslContext

  proc `=destroy`*(t: TlsContext) =
    if t.context != nil:
      try: t.context.destroyContext()
      except Exception: discard          # nothing is left to do with a context that fails to go
    `=destroy`(t.context)

  proc `=copy`*(dest: var TlsContext; src: TlsContext) {.error.}
  proc `=dup`*(src: TlsContext): TlsContext {.error.}

  proc newTlsContext*(verifyMode = CVerifyPeer; certFile = ""; keyFile = ""; caFile = ""): TlsContext =
    TlsContext(context: newContext(verifyMode = verifyMode, certFile = certFile, keyFile = keyFile, caFile = caFile))

  proc sslContext*(t: TlsContext): SslContext = t.context
    ## for a client or a socket; `t` must live as long as they make connections
