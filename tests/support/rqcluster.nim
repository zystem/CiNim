## An rqlite cluster of a test's own, for a test that does to the nodes what the cluster of a worker of tools/test/run.sh must not have done to it (kill the leader, start it again). The nodes are
## containers of the image that run.sh pins (CINIM_RQLITE_IMAGE, exported by it; read from its `rqimage=` line when the test runs by itself) or rqlited processes (CINIM_RQLITE_BIN), and their
## address is tools/test/rqproxy.nim, as for a worker: a connection goes to the next node whose /readyz answers 200, as through the Service of the shard's rqlite.
##
## Ports: what the caller gives, `base` to `base + 2*nodes` (HTTP and Raft of each node, then the proxy), below 32768 and checked free (the owner's rule of 2026-11-18).
import std/[httpclient, json, os, osproc, posix, streams, strutils, times]
import freeport

type
  RqNode* = object
    name*: string
    http*, raft*: int
    pid: Pid                    ## the process, in the way of processes
    dir: string                 ## its data, in the way of processes

  RqCluster* = object
    docker*: bool               ## containers (true) or rqlited processes
    bin, image: string
    nodes*: seq[RqNode]
    url*: string                ## the address of the cluster: the proxy
    proxy: Pid                  ## the proxy (its log is proxy.log)
    dir: string                 ## the data and the logs of the processes, the log of the proxy

proc pinnedImage*(): string =
  var image = getEnv("CINIM_RQLITE_IMAGE")
  if image.len == 0:
    for line in lines(currentSourcePath().parentDir / ".." / ".." / "tools" / "test" / "run.sh"):
      if line.startsWith("rqimage="): image = line["rqimage=".len .. ^1].strip
  doAssert image.len > 0, "no image of rqlite: CINIM_RQLITE_IMAGE is not set and tools/test/run.sh has no rqimage= line"
  image

proc hasDocker(): bool = findExe("docker").len > 0

proc available*(): string =
  ## "" when a cluster can be started here; otherwise why not
  if getEnv("CINIM_RQLITE_BIN").len == 0 and not hasDocker() and findExe("rqlited").len == 0:
    "neither docker nor rqlited (CINIM_RQLITE_BIN) is here"
  else: ""

proc run(args: openArray[string]): tuple[code: int, output: string] =
  ## a program with its arguments (no shell), its output and exit code
  let p = startProcess(args[0], args = args[1 .. ^1], options = {poUsePath, poStdErrToStdOut})
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()
  p.close()

proc nodeArgs(c: RqCluster; k: int; data: string): seq[string] =
  var join: seq[string]
  for n in c.nodes: join.add "127.0.0.1:" & $n.raft
  @["-node-id", c.nodes[k].name, "-http-addr", "127.0.0.1:" & $c.nodes[k].http, "-raft-addr", "127.0.0.1:" & $c.nodes[k].raft,
    "-bootstrap-expect", $c.nodes.len, "-join", join.join(","), "-fk", "-disco-mode=", data]

var environ {.importc, header: "<unistd.h>".}: cstringArray

proc spawnLogged*(bin: string; args: seq[string]; log: string): Pid =
  ## the program with its output appended to `log` (a pipe that nobody reads would stop it when full)
  let fd = posix.open(log.cstring, O_WRONLY or O_CREAT or O_APPEND, 0o644)
  doAssert fd >= 0, "cannot open " & log
  var actions: Tposix_spawn_file_actions
  doAssert posix_spawn_file_actions_init(actions) == 0
  doAssert posix_spawn_file_actions_adddup2(actions, fd, 1) == 0
  doAssert posix_spawn_file_actions_adddup2(actions, fd, 2) == 0
  var argv = @[bin] & args
  let cargv = allocCStringArray(argv)
  var attr: Tposix_spawnattr
  doAssert posix_spawnattr_init(attr) == 0
  let rc = posix_spawn(result, bin.cstring, actions, attr, cargv, environ)
  deallocCStringArray(cargv)
  discard posix_spawn_file_actions_destroy(actions)
  discard posix_spawnattr_destroy(attr)
  discard posix.close(fd)
  doAssert rc == 0, "cannot start " & bin & ": " & $strerror(rc)

proc startNode(c: var RqCluster; k: int) =
  if c.docker:
    # the data in the node's directory of this machine (RAM when /dev/shm has room), as this user: it outlives a kill, and the test can remove it
    let r = run(@["docker", "run", "-d", "--name", c.nodes[k].name, "--network", "host", "--user", $getuid() & ":" & $getgid(), "-v", c.nodes[k].dir & ":/rqlite/file",
                  "--entrypoint", "/bin/rqlited", c.image] & c.nodeArgs(k, "/rqlite/file/data"))
    doAssert r.code == 0, "docker run " & c.nodes[k].name & ": " & r.output
  else:
    c.nodes[k].pid = spawnLogged(c.bin, c.nodeArgs(k, c.nodes[k].dir), c.dir / c.nodes[k].name & ".log")

proc get(port: int; path: string; timeoutMs = 2000): tuple[code: int, body: string] =
  var h = newHttpClient(timeout = timeoutMs, sslContext = nil)      # http only: no default TLS context for the thread
  defer: h.close()
  try:
    let r = h.get("http://127.0.0.1:" & $port & path)
    (r.code.int, r.body)
  except CatchableError:
    (0, "")

proc ready*(n: RqNode): bool = get(n.http, "/readyz").code == 200

proc state*(n: RqNode): string =
  ## the Raft state of a node ("Leader", "Follower", "Candidate"); "" when it does not answer
  let r = get(n.http, "/status")
  if r.code != 200: return ""
  try:
    let j = parseJson(r.body)
    let s = j{"store"}{"raft"}{"state"}
    if s != nil and s.kind == JString: s.getStr else: ""
  except CatchableError: ""

proc leader*(c: RqCluster; skip = -1): int =
  ## the index of the node that says it is the leader (not `skip`); -1 when none does
  for k, n in c.nodes:
    if k != skip and n.state == "Leader": return k
  -1

proc logOf*(c: RqCluster; k: int): string =
  ## what a node wrote (for a message when it did not come up)
  if c.docker: run(@["docker", "logs", "--tail", "40", c.nodes[k].name]).output
  else: (try: readFile(c.dir / c.nodes[k].name & ".log") except IOError: "")

proc waitReady(c: RqCluster; k: int; seconds: int) =
  let until = epochTime() + seconds.float
  while not c.nodes[k].ready:
    doAssert epochTime() < until, "rqlite node " & c.nodes[k].name & " is not ready after " & $seconds & " s:\n" & c.logOf(k)
    sleep 250

proc startCluster*(nodes, base: int; tag: string): RqCluster =
  ## `nodes` nodes on the ports from `base`, named `cinim-rqlite-<tag>-<k>`, and the proxy in front of them; returns when the proxy answers /readyz
  doAssert base + 2 * nodes < 32768, "the ports of the cluster reach the kernel's own range"
  for p in base .. base + 2 * nodes: requireFreePort(p, "the rqlite cluster of the test")
  result.bin = getEnv("CINIM_RQLITE_BIN")
  if result.bin.len == 0 and not hasDocker(): result.bin = findExe("rqlited")
  result.docker = result.bin.len == 0
  if result.docker: result.image = pinnedImage()
  # RAM (no fsync to wait for: more writes in flight when a node is killed) when /dev/shm has 150 MB for every node, as tools/test/run.sh does; else the temporary directory
  var fs: Statvfs
  let shm = dirExists("/dev/shm") and statvfs("/dev/shm", fs) == 0 and fs.f_bavail.int64 * fs.f_frsize.int64 > nodes.int64 * 150_000_000
  result.dir = (if shm: "/dev/shm" else: getTempDir()) / ("cinim-rqcluster-" & tag & "-" & $getCurrentProcessId())
  createDir(result.dir)
  for k in 0 ..< nodes:
    result.nodes.add RqNode(name: "cinim-rqlite-" & tag & "-" & $k, http: base + 2 * k, raft: base + 2 * k + 1, dir: result.dir / ("node" & $k))
    createDir(result.nodes[^1].dir)
  for k in 0 ..< nodes:
    if result.docker: discard run(@["docker", "rm", "-f", "-v", result.nodes[k].name])      # a fresh, empty database
    result.startNode(k)
  for k in 0 ..< nodes: result.waitReady(k, 120)
  var proxyBin = getEnv("CINIM_RQPROXY_BIN")
  if proxyBin.len == 0:
    proxyBin = result.dir / "rqproxy"
    let src = currentSourcePath().parentDir / ".." / ".." / "tools" / "test" / "rqproxy.nim"
    let r = run(@["nim", "c", "--hints:off", "--warnings:off", "-d:release", "--nimcache:" & result.dir / "nimcache", "-o:" & proxyBin, src])
    doAssert r.code == 0, "tools/test/rqproxy.nim does not compile: " & r.output
  var args = @[$(base + 2 * nodes)]
  for n in result.nodes: args.add $n.http
  result.proxy = spawnLogged(proxyBin, args, result.dir / "proxy.log")
  result.url = "http://127.0.0.1:" & $(base + 2 * nodes)
  let until = epochTime() + 30
  while get(base + 2 * nodes, "/readyz").code != 200:
    doAssert epochTime() < until, "the proxy of the cluster does not answer"
    sleep 200

proc kill*(c: var RqCluster; k: int) =
  ## the node ends at once, with no goodbye to the others (SIGKILL; `docker kill` sends it too)
  if c.docker:
    let r = run(@["docker", "kill", c.nodes[k].name])
    doAssert r.code == 0, "docker kill: " & r.output
  else:
    doAssert posix.kill(c.nodes[k].pid, SIGKILL) == 0
    var status: cint
    discard waitpid(c.nodes[k].pid, status, 0)
    c.nodes[k].pid = 0

proc startAgain*(c: var RqCluster; k: int) =
  ## the node that was killed, with the data it had
  if c.docker:
    let r = run(@["docker", "start", c.nodes[k].name])
    doAssert r.code == 0, "docker start: " & r.output
  else:
    c.startNode(k)

proc close*(c: var RqCluster) =
  if c.proxy > 0:
    discard posix.kill(c.proxy, SIGTERM)
    var status: cint
    discard waitpid(c.proxy, status, 0)
    c.proxy = 0
  for k in 0 ..< c.nodes.len:
    if c.docker:
      discard run(@["docker", "rm", "-f", "-v", c.nodes[k].name])
    elif c.nodes[k].pid > 0:
      discard posix.kill(c.nodes[k].pid, SIGKILL)
      var status: cint
      discard waitpid(c.nodes[k].pid, status, 0)
      c.nodes[k].pid = 0
  removeDir(c.dir)
