## The monitoring of the shard's rqlite (docs/database.md, section 9, stage 5). rqlite 9.1.3 and 10.9.1 have no Prometheus endpoint (`/metrics` and `/debug/prom` answer 404, checked
## 2026-12-14): what they serve is `/status` (Raft and SQLite state), `/nodes` (who is a voter, reachable, the leader) and the expvar of `/debug/vars`. The core is the one thing that
## is scraped (docs/metrics.md), so it reads those from every node on each scrape and writes them as `cinim_rqlite_*`: the leader, the nodes that answer, the size of the database and its free
## pages, the delay of applying the Raft log, the snapshots, the elections, the writes that found no leader, the uploads of the backup and the automatic VACUUMs. A node that does not answer is
## `cinim_rqlite_node_up 0`; a cluster that cannot be asked at all gives `cinim_rqlite_nodes 0`. Nothing is kept between two scrapes (a string must not cross threads), and a scrape asks
## each node with a short timeout, so a dead node costs the scrape a second, not the whole of its time.
import std/[json, httpclient, strutils, algorithm]

const requestTimeoutMs* = 1000

type
  NodeStat* = object
    id*, apiAddr*: string
    voter*, reachable*, leaderByNodes*: bool      ## as `/nodes` of the node that answered says
    up*: bool                                      ## `/status` and `/debug/vars` of the node itself were read
    raftState*: string                             ## Leader, Follower, Candidate, Shutdown
    dbSize*, freelistPages*, pages*: int64
    commitIndex*, appliedIndex*: int64
    snapshots*, snapshotCreateMs*, leaderChanges*, leaderNotFound*: int64
    uploadsOk*, uploadsFailed*, lastUploadBytes*: int64
    autoVacuums*, autoVacuumsFailed*: int64

  Cluster* = object
    asked*: bool                                   ## `/nodes` answered
    nodes*: seq[NodeStat]

proc getJson(http: HttpClient; url: string): JsonNode =
  ## nil when the node does not answer or does not answer JSON
  try: parseJson(http.getContent(url))
  except CatchableError: nil

proc int64Of(j: JsonNode; path: varargs[string]): int64 =
  var cur = j
  for p in path:
    if cur == nil or cur.kind != JObject: return 0
    cur = cur{p}
  if cur == nil: return 0
  case cur.kind
  of JInt: cur.getBiggestInt
  of JFloat: int64(cur.getFloat)
  else: 0

proc strOf(j: JsonNode; path: varargs[string]): string =
  var cur = j
  for p in path:
    if cur == nil or cur.kind != JObject: return ""
    cur = cur{p}
  if cur != nil and cur.kind == JString: cur.getStr else: ""

proc readNode*(status, vars: JsonNode; n: var NodeStat) =
  ## what `/status` and `/debug/vars` of one node say (pure: the tests give it what rqlite 10.9.1 answered)
  n.up = status != nil and vars != nil
  if status != nil:
    n.raftState = status.strOf("store", "raft", "state")
    n.commitIndex = status.int64Of("store", "raft", "commit_index")
    n.appliedIndex = status.int64Of("store", "raft", "applied_index")
    n.dbSize = status.int64Of("store", "sqlite3", "db_size")
    n.freelistPages = status.int64Of("store", "sqlite3", "mem_stats", "freelist_count")
    n.pages = status.int64Of("store", "sqlite3", "mem_stats", "page_count")
  if vars != nil:
    n.snapshots = vars.int64Of("store", "num_snapshots")
    n.snapshotCreateMs = vars.int64Of("store", "snapshot_create_duration")
    n.leaderChanges = vars.int64Of("store", "leader_changes_observed")
    n.leaderNotFound = vars.int64Of("http", "leader_not_found")
    n.uploadsOk = vars.int64Of("uploader", "num_uploads_ok")
    n.uploadsFailed = vars.int64Of("uploader", "num_uploads_fail")
    n.lastUploadBytes = vars.int64Of("uploader", "last_upload_bytes")
    n.autoVacuums = vars.int64Of("store", "num_auto_vacuums")
    n.autoVacuumsFailed = vars.int64Of("store", "num_auto_vacuums_failed")

proc nodesFrom*(nodes: JsonNode): seq[NodeStat] =
  ## the list `/nodes` answers (an object of nodes by id), in the order of the ids
  if nodes == nil or nodes.kind != JObject: return
  for id, v in nodes:
    result.add NodeStat(id: id, apiAddr: v.strOf("api_addr"), voter: v{"voter"}.getBool, reachable: v{"reachable"}.getBool, leaderByNodes: v{"leader"}.getBool)
  result.sort(proc (a, b: NodeStat): int = cmp(a.id, b.id))

proc pollCluster*(rqliteUrl: string): Cluster =
  ## `rqliteUrl` is the Service of the cluster; it names every node, and each node is then asked for itself
  var http = newHttpClient(timeout = requestTimeoutMs)
  defer: http.close()
  let list = http.getJson(rqliteUrl.strip(chars = {'/'}) & "/nodes")
  if list == nil: return
  result.asked = true
  result.nodes = nodesFrom(list)
  for n in result.nodes.mitems:
    if n.apiAddr.len == 0: continue
    let status = http.getJson(n.apiAddr.strip(trailing = true, chars = {'/'}) & "/status")
    let vars = if status != nil: http.getJson(n.apiAddr.strip(trailing = true, chars = {'/'}) & "/debug/vars") else: nil
    readNode(status, vars, n)

func label(id: string): string =
  var esc = ""
  for ch in id:
    case ch
    of '\\': esc.add "\\\\"
    of '"': esc.add "\\\""
    of '\n': esc.add "\\n"
    else: esc.add ch
  "{node=\"" & esc & "\"}"

proc render*(c: Cluster): string =
  ## Prometheus text (docs/metrics.md)
  var leaders = 0
  var reachable = 0
  for n in c.nodes:
    if n.leaderByNodes and n.reachable: inc leaders
    if n.reachable: inc reachable
  var o = "# HELP cinim_rqlite_nodes Nodes of the rqlite cluster as `/nodes` lists them (0 when the cluster could not be asked).\n# TYPE cinim_rqlite_nodes gauge\ncinim_rqlite_nodes " & $c.nodes.len & "\n" &
          "# HELP cinim_rqlite_nodes_reachable Nodes that `/nodes` says are reachable.\n# TYPE cinim_rqlite_nodes_reachable gauge\ncinim_rqlite_nodes_reachable " & $reachable & "\n" &
          "# HELP cinim_rqlite_has_leader 1 when a reachable node is the leader.\n# TYPE cinim_rqlite_has_leader gauge\ncinim_rqlite_has_leader " & (if leaders > 0: "1" else: "0") & "\n"
  proc family(name, help, kind: string; value: proc (n: NodeStat): int64) =
    o.add "# HELP " & name & " " & help & "\n# TYPE " & name & " " & kind & "\n"
    for n in c.nodes: o.add name & label(n.id) & " " & $value(n) & "\n"
  family("cinim_rqlite_node_up", "1 when the core could read `/status` and `/debug/vars` of the node.", "gauge", proc (n: NodeStat): int64 = (if n.up: 1 else: 0))
  family("cinim_rqlite_node_leader", "1 when the node says it is the Raft leader.", "gauge", proc (n: NodeStat): int64 = (if n.raftState == "Leader": 1 else: 0))
  family("cinim_rqlite_db_size_bytes", "The size of the SQLite file of the node.", "gauge", proc (n: NodeStat): int64 = n.dbSize)
  family("cinim_rqlite_db_freelist_pages", "Free pages in the SQLite file of the node (what a VACUUM would give back).", "gauge", proc (n: NodeStat): int64 = n.freelistPages)
  family("cinim_rqlite_db_pages", "Pages in the SQLite file of the node.", "gauge", proc (n: NodeStat): int64 = n.pages)
  family("cinim_rqlite_raft_apply_lag", "Raft log entries committed on the node and not yet applied to its database.", "gauge", proc (n: NodeStat): int64 = max(n.commitIndex - n.appliedIndex, 0'i64))
  family("cinim_rqlite_raft_commit_index", "The commit index of the node.", "gauge", proc (n: NodeStat): int64 = n.commitIndex)
  family("cinim_rqlite_snapshots_total", "Snapshots the node has made since it started.", "counter", proc (n: NodeStat): int64 = n.snapshots)
  family("cinim_rqlite_last_snapshot_create_ms", "How long the node's last snapshot took to create, in milliseconds (writes wait while it is made).", "gauge", proc (n: NodeStat): int64 = n.snapshotCreateMs)
  family("cinim_rqlite_leader_changes_total", "Changes of leader the node has seen since it started.", "counter", proc (n: NodeStat): int64 = n.leaderChanges)
  family("cinim_rqlite_leader_not_found_total", "Requests the node refused because it knew no leader.", "counter", proc (n: NodeStat): int64 = n.leaderNotFound)
  family("cinim_rqlite_backup_uploads_ok_total", "Backups the node uploaded (only the leader does, and only when something changed).", "counter", proc (n: NodeStat): int64 = n.uploadsOk)
  family("cinim_rqlite_backup_uploads_failed_total", "Backups the node tried to upload and could not.", "counter", proc (n: NodeStat): int64 = n.uploadsFailed)
  family("cinim_rqlite_backup_last_upload_bytes", "The size of the last backup the node uploaded.", "gauge", proc (n: NodeStat): int64 = n.lastUploadBytes)
  family("cinim_rqlite_auto_vacuums_total", "Automatic VACUUMs the node has run since it started (`-auto-vacuum-int`).", "counter", proc (n: NodeStat): int64 = n.autoVacuums)
  family("cinim_rqlite_auto_vacuums_failed_total", "Automatic VACUUMs that failed.", "counter", proc (n: NodeStat): int64 = n.autoVacuumsFailed)
  o

proc renderRqliteMetrics*(rqliteUrl: string): string =
  ## one scrape: ask the cluster and write what it says
  render(pollCluster(rqliteUrl))
