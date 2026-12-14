## docs/database.md, section 9: the monitoring of rqlite through the core (core/rqmonitor.nim). The answers of rqlite 10.9.1 in tests/vectors were read from a node on 2026-12-14 (`/status`, `/debug/vars`
## without the command line and the memory statistics, `/nodes`); the tests read what the core makes of them, and what it makes of a node that does not answer.
import std/[unittest, json, strutils, os, sequtils]
import core/rqmonitor

let vectors = currentSourcePath.parentDir / ".." / "vectors"
proc vector(name: string): JsonNode = parseJson(readFile(vectors / name))

proc sample(line: string): tuple[name, labels, value: string] =
  ## `name{labels} value` or `name value`
  let sp = line.rfind(' ')
  let head = line[0 ..< sp]
  let br = head.find('{')
  let name = if br < 0: head else: head[0 ..< br]
  let labels = if br < 0: "" else: head[br .. ^1]
  (name, labels, line[sp + 1 .. ^1])

proc value(text, name: string; node = ""): string =
  for line in text.splitLines:
    if line.len == 0 or line[0] == '#': continue
    let s = sample(line)
    if s.name == name and (node.len == 0 or s.labels == "{node=\"" & node & "\"}"): return s.value
  "(none)"

suite "docs/database.md 9 the monitoring of rqlite":
  test "NFR-001 what rqlite 10.9.1 says about a node is read: the Raft state, the size of the database, its free pages, the snapshots":
    var n = NodeStat(id: "c491c6954774")
    readNode(vector("rqlite-10.9.1-status.json"), vector("rqlite-10.9.1-vars.json"), n)
    check n.up
    check n.raftState == "Leader"
    check n.dbSize == vector("rqlite-10.9.1-status.json")["store"]["sqlite3"]["db_size"].getBiggestInt and n.dbSize > 0
    check n.pages > 0 and n.freelistPages >= 0
    check n.commitIndex >= n.appliedIndex and n.appliedIndex > 0
    check n.snapshots == 3 and n.leaderChanges == 0 and n.leaderNotFound == 0
    check n.uploadsOk == 0 and n.uploadsFailed == 0 and n.autoVacuums == 0
  test "NFR-001 a node that does not answer, or answers something else, is down and has no numbers":
    var n = NodeStat(id: "a")
    readNode(nil, nil, n)
    check not n.up and n.dbSize == 0 and n.raftState == ""
    var half = NodeStat(id: "b")
    readNode(vector("rqlite-10.9.1-status.json"), nil, half)         # `/status` read and `/debug/vars` not
    check not half.up
    var odd = NodeStat(id: "c")
    readNode(%*[1, 2], %*"text", odd)                              # not what rqlite says
    check odd.up and odd.dbSize == 0 and odd.snapshots == 0 and odd.raftState == ""
  test "NFR-001 the list of nodes is read in the order of the ids, with who is a voter, reachable and the leader":
    let one = nodesFrom(vector("rqlite-10.9.1-nodes.json"))
    check one.len == 1 and one[0].voter and one[0].reachable and one[0].leaderByNodes and one[0].apiAddr == "http://c491c6954774:4001"
    let three = nodesFrom(%*{"b": {"id": "b", "api_addr": "http://b:4001", "voter": true, "reachable": true, "leader": false},
                             "c": {"id": "c", "api_addr": "http://c:4001", "voter": true, "reachable": false, "leader": false},
                             "a": {"id": "a", "api_addr": "http://a:4001", "voter": true, "reachable": true, "leader": true}})
    check three.mapIt(it.id) == @["a", "b", "c"]
    check nodesFrom(nil).len == 0 and nodesFrom(%*[1]).len == 0
  test "NFR-001 the metrics of a cluster with a leader: one node up, one that does not answer":
    var good = NodeStat(id: "a", apiAddr: "http://a:4001", voter: true, reachable: true, leaderByNodes: true)
    readNode(vector("rqlite-10.9.1-status.json"), vector("rqlite-10.9.1-vars.json"), good)
    let down = NodeStat(id: "b", apiAddr: "http://b:4001", voter: true, reachable: false)
    let text = render(Cluster(asked: true, nodes: @[good, down]))
    check value(text, "cinim_rqlite_nodes") == "2"
    check value(text, "cinim_rqlite_nodes_reachable") == "1"
    check value(text, "cinim_rqlite_has_leader") == "1"
    check value(text, "cinim_rqlite_node_up", "a") == "1" and value(text, "cinim_rqlite_node_up", "b") == "0"
    check value(text, "cinim_rqlite_node_leader", "a") == "1" and value(text, "cinim_rqlite_node_leader", "b") == "0"
    check value(text, "cinim_rqlite_db_size_bytes", "a") == $good.dbSize
    check value(text, "cinim_rqlite_snapshots_total", "a") == "3"
  test "NFR-001 a leader that is not reachable is no leader, and a cluster that could not be asked has no nodes":
    let lost = NodeStat(id: "a", voter: true, reachable: false, leaderByNodes: true)
    check value(render(Cluster(asked: true, nodes: @[lost])), "cinim_rqlite_has_leader") == "0"
    let none = render(Cluster())
    check value(none, "cinim_rqlite_nodes") == "0" and value(none, "cinim_rqlite_has_leader") == "0"
  test "NFR-001 the lag of applying is what is committed and not applied, and never negative":
    let late = NodeStat(id: "a", up: true, commitIndex: 120, appliedIndex: 100)
    let odd = NodeStat(id: "b", up: true, commitIndex: 5, appliedIndex: 9)
    let text = render(Cluster(asked: true, nodes: @[late, odd]))
    check value(text, "cinim_rqlite_raft_apply_lag", "a") == "20" and value(text, "cinim_rqlite_raft_apply_lag", "b") == "0"
  test "NFR-001 every line of the text is a comment or `name{labels} number`, and the label of a node is escaped":
    let text = render(Cluster(asked: true, nodes: @[NodeStat(id: "we\"ird\\id", up: true, dbSize: 7)]))
    var samples = 0
    for line in text.splitLines:
      if line.len == 0 or line[0] == '#': continue
      let s = sample(line)
      check s.name.len > 0
      check s.value.allCharsInSet({'0'..'9'})
      inc samples
    check samples > 15
    check "{node=\"we\\\"ird\\\\id\"}" in text
  test "NFR-001 a cluster at an address that answers nothing gives a cluster that was not asked":
    check not pollCluster("http://127.0.0.1:1").asked
