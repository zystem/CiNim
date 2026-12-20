## A small PKI for the tests of the TLS sink (core/auditexport.nim), made with the `openssl` program (the one thing here that is not Nim; it is started with a list of arguments, never through a shell):
## a CA, a server certificate that is good (the address 127.0.0.1), one for another name, one that has expired, one signed by a CA that nobody trusts, and a client certificate. An empty result means the
## certificates could not be made (no openssl): the test says so and does not run.
import std/[os, osproc, streams]

type Pki* = object
  dir*: string
  caCert*, goodCert*, goodKey*, otherNameCert*, otherNameKey*, expiredCert*, expiredKey*, strangerCert*, strangerKey*, clientCert*, clientKey*: string   ## full paths

proc openssl(args: openArray[string]; cwd: string): bool =
  let p = startProcess("openssl", workingDir = cwd, args = args, options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  discard p.outputStream.readAll()
  p.waitForExit() == 0

proc makePki*(dir: string): tuple[ok: bool, pki: Pki] =
  createDir dir
  var ok = true
  proc run(args: varargs[string]) =
    if ok and not openssl(args, dir): ok = false
  proc key(name: string) = run("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", name & ".key")
  proc ca(name: string) =
    key(name)
    run("req", "-x509", "-new", "-key", name & ".key", "-subj", "/CN=" & name, "-days", "2", "-out", name & ".crt")
  # `openssl ca` is the one that can give a certificate a past start and end: the files it keeps are made here
  writeFile(dir / "index.txt", "")
  writeFile(dir / "serial", "1000\n")
  writeFile(dir / "ca.cnf", "[ca]\ndefault_ca = d\n[d]\ndatabase = index.txt\nnew_certs_dir = .\nserial = serial\ndefault_md = sha256\npolicy = p\ncopy_extensions = none\n[p]\ncommonName = supplied\n")
  proc leaf(name, cn, signer, ext: string; past = false) =
    key(name)
    run("req", "-new", "-key", name & ".key", "-subj", "/CN=" & cn, "-out", name & ".csr")
    writeFile(dir / name & ".ext", ext & "\n")
    if past:
      run("ca", "-config", "ca.cnf", "-batch", "-notext", "-in", name & ".csr", "-cert", signer & ".crt", "-keyfile", signer & ".key", "-startdate", "20200101000000Z", "-enddate", "20200102000000Z", "-extfile", name & ".ext", "-out", name & ".crt")
    else:
      run("x509", "-req", "-in", name & ".csr", "-CA", signer & ".crt", "-CAkey", signer & ".key", "-CAcreateserial", "-days", "2", "-extfile", name & ".ext", "-out", name & ".crt")
  ca("audit-ca")
  ca("stranger-ca")
  leaf("good", "good", "audit-ca", "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth")
  leaf("othername", "othername", "audit-ca", "subjectAltName=DNS:somewhere-else.example\nextendedKeyUsage=serverAuth")
  leaf("expired", "expired", "audit-ca", "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth", past = true)
  leaf("stranger", "stranger", "stranger-ca", "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth")
  leaf("client", "audit-client", "audit-ca", "extendedKeyUsage=clientAuth")
  result.ok = ok
  result.pki = Pki(dir: dir, caCert: dir / "audit-ca.crt", goodCert: dir / "good.crt", goodKey: dir / "good.key", otherNameCert: dir / "othername.crt", otherNameKey: dir / "othername.key",
                   expiredCert: dir / "expired.crt", expiredKey: dir / "expired.key", strangerCert: dir / "stranger.crt", strangerKey: dir / "stranger.key", clientCert: dir / "client.crt", clientKey: dir / "client.key")

proc makePkiPaths*(dir: string): Pki =
  ## the paths of the files `makePki` made in `dir` (a thread that runs a server needs them and not the process that made them)
  Pki(dir: dir, caCert: dir / "audit-ca.crt", goodCert: dir / "good.crt", goodKey: dir / "good.key", otherNameCert: dir / "othername.crt", otherNameKey: dir / "othername.key",
      expiredCert: dir / "expired.crt", expiredKey: dir / "expired.key", strangerCert: dir / "stranger.crt", strangerKey: dir / "stranger.key", clientCert: dir / "client.crt", clientKey: dir / "client.key")
