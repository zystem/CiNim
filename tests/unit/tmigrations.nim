## NFR-010: a step of the schema is never changed after it was released (docs/database.md, section 7). The checksum of the baseline is written here: a change of the `ddl` of src/core/schema.nim
## changes it and fails this test, and the change is then made as a new step (`migrations`) and not in the old text. No database is needed.
import std/unittest
import core/schema

suite "NFR-010 the steps of the schema":
  test "NFR-010 the numbers of the steps are 1, 2, 3 in order, with no gap and no repeat":
    for i, m in migrations: check m.version == i + 1
  test "NFR-010 the baseline is the text that ran on the databases that exist: its checksum does not change":
    check migrations[0].checksum == "4a2112a5bff5805095dea159c693be7fafeecf173f367bab62339772867618ed"
  test "NFR-010 the checksum depends on every part of a step":
    let a = Migration(version: 1, name: "n", statements: @["CREATE TABLE IF NOT EXISTS t (id INTEGER)"])
    var b = a
    b.name = "m"
    var c = a
    c.statements.add "CREATE INDEX IF NOT EXISTS i ON t (id)"
    var d = a
    d.addColumns.add (table: "t", column: "x", definition: "TEXT")
    check a.checksum != b.checksum and a.checksum != c.checksum and a.checksum != d.checksum
    check a.checksum == Migration(version: 1, name: "n", statements: @["CREATE TABLE IF NOT EXISTS t (id INTEGER)"]).checksum
