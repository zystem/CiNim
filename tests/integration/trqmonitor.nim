## docs/database.md, section 9: the monitoring of rqlite through the core, against the scratch cluster of the tests (two nodes behind a proxy that hands each connection to the next one):
## the core asks the address of the Service, learns every node from `/nodes`, and reads each of them. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils]
import common/rqlite
import core/[schema, rqmonitor]

let url = getEnv("CINIM_RQLITE_URL")

suite "docs/database.md 9 the monitoring of rqlite, against a cluster":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    migrate(c)
    test "NFR-001 every node of the cluster is found through the address of the Service, and read: one leader, the database has a size, the Raft log is applied":
      let cl = pollCluster(url)
      check cl.asked
      check cl.nodes.len >= 2
      var leaders, up = 0
      for n in cl.nodes:
        if n.raftState == "Leader": inc leaders
        if n.up: inc up
        check n.voter and n.reachable
        check n.dbSize > 0 and n.pages > 0
        check n.commitIndex > 0 and n.commitIndex >= n.appliedIndex
      check leaders == 1
      check up == cl.nodes.len
    test "NFR-001 the text of the metrics of the cluster says the same":
      let text = renderRqliteMetrics(url)
      check "cinim_rqlite_has_leader 1\n" in text
      check "cinim_rqlite_nodes_reachable 2\n" in text or "cinim_rqlite_nodes_reachable 3\n" in text
      check text.count("cinim_rqlite_node_up{node=") >= 2
      check "cinim_rqlite_node_up{node=\"" in text and not ("cinim_rqlite_node_up{node=\"\"} 0" in text)
    test "NFR-001 a write moves the commit index on the leader":
      let before = pollCluster(url)
      var maxBefore = 0'i64
      for n in before.nodes: maxBefore = max(maxBefore, n.commitIndex)
      discard c.execute(%*[["CREATE TABLE IF NOT EXISTS bench_rqmonitor (id INTEGER PRIMARY KEY, at INTEGER)"], ["INSERT INTO bench_rqmonitor (at) VALUES (1)"]])
      var maxAfter = 0'i64
      for n in pollCluster(url).nodes: maxAfter = max(maxAfter, n.commitIndex)
      check maxAfter > maxBefore
