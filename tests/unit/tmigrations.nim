## NFR-010: a step of the schema is never changed after it was released (docs/database.md, section 7). The checksum of schema v1 is pinned in tests/unit/tschemav1.nim: a change of its text
## fails there, and the change is then made as a new step and not in the old text. No database is needed.
import std/unittest
import core/schema

suite "NFR-010 the steps of the schema":
  test "NFR-010 the numbers of the steps are 1, 2, 3 in order, with no gap and no repeat":
    for i, m in migrations: check m.version == i + 1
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
