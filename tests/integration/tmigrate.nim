## NFR-001, NFR-010: the migrations of the schema (`migrate` of src/core/schema.nim; docs/database.md, section 7): each step runs once and is written down with its checksum; a database of a newer
## schema, or a step that was changed after it ran, stops the program; a step survives being applied twice and an answer that was lost (the relay of tests/support/rqrelay.nim makes both
## on purpose). The tests keep a table of versions of their own and tables named `bench_...`. Needs CINIM_RQLITE_URL.
import std/[unittest, json, os, strutils]
import common/rqlite
import core/schema
import ../support/rqrelay

let url = getEnv("CINIM_RQLITE_URL")

proc steps(tag: string): seq[Migration] =
  @[Migration(version: 1, name: "first", statements: @["CREATE TABLE IF NOT EXISTS bench_mig_" & tag & "_a (id INTEGER PRIMARY KEY)"]),
    Migration(version: 2, name: "second", statements: @["CREATE TABLE IF NOT EXISTS bench_mig_" & tag & "_b (id INTEGER PRIMARY KEY)"],
              addColumns: @[(table: "bench_mig_" & tag & "_a", column: "note", definition: "TEXT NOT NULL DEFAULT ''")])]

suite "NFR-001 NFR-010 the migrations of the schema":
  if url.len == 0:
    echo "  skipped: CINIM_RQLITE_URL is not set"
  else:
    var c = newRq(url)
    let pid = $getCurrentProcessId()
    let port = 21000 + getCurrentProcessId() mod 1000          # below the kernel's own range (32768); asked for free by startRelay (one relay for the whole file: a server cannot start again)
    startRelay(port, url)
    var r = newRq("http://127.0.0.1:" & $port)
    var n = 0
    proc fresh(): tuple[tag, table: string] =
      inc n
      let tag = pid & "x" & $n
      result = (tag, "bench_migrations_" & tag)
      discard c.execute(%*["DROP TABLE IF EXISTS bench_mig_" & tag & "_a", "DROP TABLE IF EXISTS bench_mig_" & tag & "_b", "DROP TABLE IF EXISTS " & result.table])
    proc versions(table: string): seq[int] =
      let v = c.query(%*[["SELECT version FROM " & table & " ORDER BY version"]])["results"][0]{"values"}
      if v != nil:
        for r in v: result.add r[0].getInt
    proc hasColumn(tag, column: string): bool =
      let v = c.query(%*[["SELECT 1 FROM pragma_table_info(?) WHERE name = ?", "bench_mig_" & tag & "_a", column]])["results"][0]{"values"}
      v != nil and v.len > 0
    proc hasTable(name: string): bool =
      let v = c.query(%*[["SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?", name]])["results"][0]{"values"}
      v != nil and v.len > 0

    test "NFR-010 every step runs once, is written down, and a second run changes nothing":
      let (tag, table) = fresh()
      migrate(c, steps(tag), table)
      check versions(table) == @[1, 2]
      check hasTable("bench_mig_" & tag & "_a") and hasTable("bench_mig_" & tag & "_b") and hasColumn(tag, "note")
      let at = c.query(%*[["SELECT applied_at FROM " & table & " WHERE version = 1"]])["results"][0]["values"][0][0].getBiggestInt
      sleep 1100
      migrate(c, steps(tag), table)
      check versions(table) == @[1, 2]
      check c.query(%*[["SELECT applied_at FROM " & table & " WHERE version = 1"]])["results"][0]["values"][0][0].getBiggestInt == at
    test "NFR-010 a database that holds a step this program does not know is refused, and nothing is made":
      let (tag, table) = fresh()
      migrate(c, steps(tag)[0 .. 0], table)
      discard c.execute(%*[["INSERT INTO " & table & " (version, name, checksum, applied_at) VALUES (99, 'from the future', 'x', 1)"]])
      var why = ""
      try: migrate(c, steps(tag), table)
      except SchemaError as e: why = e.msg
      check "newer than this build" in why
      check not hasTable("bench_mig_" & tag & "_b")
    test "NFR-010 a step that was changed after it ran is refused":
      let (tag, table) = fresh()
      migrate(c, steps(tag)[0 .. 0], table)
      var changed = steps(tag)
      changed[0].statements.add "CREATE TABLE IF NOT EXISTS bench_mig_" & tag & "_c (id INTEGER PRIMARY KEY)"
      var why = ""
      try: migrate(c, changed, table)
      except SchemaError as e: why = e.msg
      check "is not the one that ran" in why
      check not hasTable("bench_mig_" & tag & "_c")
    test "NFR-001 an ALTER TABLE that rqlite applies twice (the second says `duplicate column name`) is forgiven when the column is there":
      let (tag, table) = fresh()
      migrate(c, steps(tag)[0 .. 0], table)
      setRelay(url, rmTwice, "ADD COLUMN note")
      migrate(r, steps(tag), table)
      check matchedCount() >= 1
      check versions(table) == @[1, 2] and hasColumn(tag, "note")
    test "NFR-001 an answer lost after the step was applied: the next run finds it done":
      let (tag, table) = fresh()
      setRelay(url, rmLostAnswer, "INSERT OR IGNORE INTO " & table)
      var raised = false
      try: migrate(r, steps(tag), table)
      except RqError: raised = true
      check raised
      setRelay(url, rmPass)
      migrate(r, steps(tag), table)
      check versions(table) == @[1, 2] and hasColumn(tag, "note")
    setRelay(url, rmPass)
    stopRelay()
