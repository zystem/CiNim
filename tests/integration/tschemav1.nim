## NFR-010, NFR-001: schema v1 (`src/core/schemav1.nim`, docs/database.md, section 5) is made by rqlite as it is made by SQLite (the rules are checked in tests/unit/tschemav1.nim): every table
## is there and STRICT, a second run changes nothing, and the step survives being applied twice and an answer that was lost (the relay of tests/support/rqrelay.nim makes both on purpose).
## The tables have the names of the old schema in part (`runs`, `steps`), which the shared database of a worker holds, so the test has a cluster of two nodes of its own (tests/support/rqcluster.nim)
## and empties it between the tests. Needs Docker or rqlited (CINIM_RQLITE_BIN); does not need CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils]
import common/rqlite
import core/[schema, schemav1]
import ../support/[rqcluster, rqrelay]

let why = available()
suite "NFR-010 NFR-001 schema v1 on rqlite":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let base = 26000 + (getCurrentProcessId() mod 120) * 8
    doAssert base + 8 < 27000            # below the ports of trqleader (27000 and up), tldap (31000) and the kernel's own range (32768)
    var cl = startCluster(2, base, "sv" & $getCurrentProcessId())
    let url = cl.url
    let relayPort = 21000 + getCurrentProcessId() mod 1000
    startRelay(relayPort, url)
    var c = newRq(url)
    var r = newRq("http://127.0.0.1:" & $relayPort)
    var tablesInStep = 0
    for st in v1.statements:
      if st.startsWith("CREATE TABLE"): inc tablesInStep

    proc wipe() =
      let rows = c.query(%*[["SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"]])["results"][0]{"values"}
      if rows != nil:
        for t in rows: discard c.execute(%*["DROP TABLE IF EXISTS " & t[0].getStr])
    proc dump(): string =
      let rows = c.query(%*[["SELECT type, name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' AND name <> 'schema_migrations' ORDER BY type, name"]])["results"][0]{"values"}
      if rows != nil: $rows else: ""
    var reference = ""
    wipe()

    test "NFR-010 the step makes every table, each one STRICT, and is written down once":
      migrate(c, migrationsV1)
      reference = dump()
      let t = c.query(%*[["SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'schema_migrations'"]])["results"][0]["values"][0][0].getInt
      check t == tablesInStep
      let loose = c.query(%*[["SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'table' AND strict = 0 AND name NOT LIKE 'sqlite_%' AND name <> 'schema_migrations'"]])["results"][0]{"values"}
      check loose == nil
      let v = c.query(%*[["SELECT version, checksum FROM schema_migrations"]])["results"][0]["values"]
      check v.len == 1 and v[0][0].getInt == 1 and v[0][1].getStr == v1.checksum
      migrate(c, migrationsV1)
      check dump() == reference

    test "NFR-001 the step applied twice by rqlite's own forwarding (rqlite 10.0.0 to 10.6.6) makes the same schema":
      wipe()
      setRelay(url, rmTwice, "CREATE TABLE IF NOT EXISTS runs ")
      migrate(r, migrationsV1)
      check matchedCount() >= 1
      check dump() == reference

    test "NFR-001 an answer lost after the step was applied: the next run finds it done and the schema is the same":
      wipe()
      setRelay(url, rmLostAnswer, "INSERT OR IGNORE INTO schema_migrations")
      var raised = false
      try: migrate(r, migrationsV1)
      except RqError, RqTransportError: raised = true
      check raised
      setRelay(url, rmPass)
      migrate(r, migrationsV1)
      check dump() == reference

    test "NFR-010 a database that was made by the step and a step that was changed afterwards: refused":
      var changed = migrationsV1
      changed[0].statements.add "CREATE TABLE IF NOT EXISTS added_later (id INTEGER PRIMARY KEY) STRICT"
      var why = ""
      try: migrate(c, changed)
      except SchemaError as e: why = e.msg
      check "is not the one that ran" in why
    setRelay(url, rmPass)
    stopRelay()
    cl.close()
