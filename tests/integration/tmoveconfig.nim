## docs/database.md, section 12.1, stage 9: the whole move through rqlite (tools/move/moveconfig.nim): an old database of two nodes is read, the document is made, the tables are dropped and the new
## schema is made and filled by the import, and what the import refuses and what it takes back is looked at. The old and the new tables have the same names, so one cluster of its own serves for both
## (what the document holds is all that goes between). Needs Docker or rqlited (CINIM_RQLITE_BIN); does not need CINIM_RQLITE_URL.
import std/[unittest, json, os, osproc, strutils, streams]
import common/rqlite
import core/[schema, schemav1, audit]
import ../../tools/move/moveconfig
import ../support/[rqcluster, oldconfig]

let why = available()
let root = currentSourcePath().parentDir.parentDir.parentDir

proc run(exe: string; args: seq[string]): tuple[output: string, code: int] =
  let p = startProcess(exe, args = args, workingDir = root, options = {poUsePath, poStdErrToStdOut})
  defer: p.close()
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()

suite "docs/database.md 12.1 the move of the configuration through rqlite":
  if why.len > 0:
    echo "  skipped: ", why, " (the test image has rqlited: the pipeline's Pod runs it)"
  else:
    let base = 28100 + (getCurrentProcessId() mod 30) * 16
    doAssert base + 16 < 28790                           # below tcorechannel's 28790 and the kernel's own range (32768)
    var cl = startCluster(2, base, "mv" & $getCurrentProcessId())
    var other = startCluster(2, base + 8, "ms" & $getCurrentProcessId())      # the cluster of cinim-storage, for the copy of the tables of blobgate
    var c = newRq(cl.url)
    let q: Querier = proc (sql: string): JsonNode = c.query(%*[[sql]])["results"][0]

    proc wipeOther() =
      var o = newRq(other.url)
      let rows = o.query(%*[["SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"]])["results"][0]{"values"}
      if rows != nil:
        for t in rows: discard o.execute(%*["DROP TABLE IF EXISTS " & t[0].getStr])
    proc wipe() =
      let rows = c.query(%*[["SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"]])["results"][0]{"values"}
      if rows != nil:
        for t in rows: discard c.execute(%*["DROP TABLE IF EXISTS " & t[0].getStr])
    proc count(table: string): int =
      c.query(%*[["SELECT count(*) FROM " & table]])["results"][0]["values"][0][0].getInt
    proc loadOld() =
      wipe()
      for st in oldDatabase(): discard c.execute(%*[[st]])

    loadOld()
    let doc = exportConfig(q, 1800000000)
    wipe()

    test "12.1 the export reads the old database through rqlite and leaves it as it was":
      loadOld()
      let before = count("users")
      let again = exportConfig(q, 1800000001)
      check again["tables"].len == doc["tables"].len
      check count("users") == before
      check $again["tables"] == $doc["tables"]
      wipe()

    test "12.1 the import makes schema v1, writes every row, and the counts are the file's":
      let report = importConfig(c, doc, 1800000002)
      check report.written > 30
      check count("organizations") == 2
      check count("variables") == 3
      check count("group_policy") == 2
      check count("secrets") == 1
      check c.query(%*[["SELECT created_at FROM organizations WHERE id = 'org1'"]])["results"][0]["values"][0][0].getBiggestInt == 1700000000000'i64
      check c.query(%*[["SELECT value_enc FROM secrets"]])["results"][0]["values"][0][0].getStr == "sealed:abc"
      check "variables: 1 rows from group_variables, 1 of its rows left out" in report.lines.join("\n")

    test "12.1 the import wrote one record into the audit, and the chain of the new log is whole":
      check count("audit_events") == 1
      check c.query(%*[["SELECT action, outcome FROM audit_events"]])["results"][0]["values"][0][0].getStr == "config.import"
      check c.verifyChain.ok

    test "12.1 a second import into the same database is refused before anything is written":
      let before = count("users")
      expect MoveError:
        discard importConfig(c, doc, 1800000003)
      check count("users") == before

    test "12.1 a file for another schema v1, or one that is not a file of the move, is refused":
      wipe()
      var other = doc.copy
      other["target_step"]["checksum"] = %"0000"
      expect MoveError:
        discard importConfig(c, other, 1)
      expect MoveError:
        discard importConfig(c, %*{"format": "something else"}, 1)
      check c.query(%*[["SELECT count(*) FROM sqlite_schema WHERE name = 'users'"]])["results"][0]["values"][0][0].getInt == 0     # nothing was made

    test "12.1 a failure in the middle takes back what was written, and the move can be run again":
      wipe()
      var broken = doc.copy
      var last = broken["tables"][broken["tables"].len - 1]
      last["rows"].add last["rows"][0]                    # a row twice: the primary key refuses it, after the tables before it were written
      last["old_rows"] = %(last["old_rows"].getInt + 1)
      try:
        discard importConfig(c, broken, 1)
        fail()
      except MoveError as e:
        check "deleted" in e.msg
      check count("organizations") == 0
      check count("users") == 0
      let report = importConfig(c, doc, 2)               # the same database, now with the right file
      check report.written > 30
      check count("users") == 2

    test "12.1 the program: export writes a file only its owner can read, import fills an empty database from it, and neither overwrites nor repeats":
      let dir = getTempDir() / ("tmoveconfig-" & $getCurrentProcessId())
      createDir(dir)
      defer: removeDir(dir)
      let bin = dir / "cfgmove"
      let built = run("nim", @["c", "-d:ssl", "-p:src", "--hints:off", "--warnings:off", "--nimcache:" & dir / "cache", "-o:" & bin, "tools/move/cfgmove.nim"])
      doAssert built.code == 0, "tools/move/cfgmove.nim does not compile: " & built.output
      loadOld()
      let file = dir / "config.json"
      let ex = run(bin, @["export", "--rqlite=" & cl.url, "--out=" & file])
      check ex.code == 0
      check "organizations: 2 rows" in ex.output
      check getFilePermissions(file) == {fpUserRead, fpUserWrite}
      check parseFile(file)["format"].getStr == formatName
      check run(bin, @["export", "--rqlite=" & cl.url, "--out=" & file]).code == 1          # not overwritten
      wipe()
      let im = run(bin, @["import", "--rqlite=" & cl.url, "--in=" & file])
      check im.code == 0
      check "done: " in im.output
      check count("users") == 2
      let again = run(bin, @["import", "--rqlite=" & cl.url, "--in=" & file])
      check again.code == 1
      check "already has" in again.output
      check count("users") == 2
      check run(bin, @["export", "--rqlite=" & cl.url]).code == 2                          # no --out: the usage
      loadOld()
      for st in storageDatabase(): discard c.execute(%*[[st]])
      let cp = run(bin, @["storage", "--from=" & cl.url, "--to=" & other.url])
      check cp.code == 0
      check "storage_objects: 1200 rows" in cp.output
      wipeOther()

    test "12.1 the tables of blobgate go to the cluster of its own: every row, the indexes, the counts; the source stays as it was":
      loadOld()
      for st in storageDatabase(): discard c.execute(%*[[st]])
      var target = newRq(other.url)
      let report = copyStorage(c, target)
      check report.rows == 1 + 1200 + 1
      check target.query(%*[["SELECT count(*) FROM storage_objects"]])["results"][0]["values"][0][0].getInt == 1200
      check target.query(%*[["SELECT secret FROM storage_stores WHERE name = 'main'"]])["results"][0]["values"][0][0].getStr == "sealed:store"
      check target.query(%*[["SELECT count(*) FROM sqlite_schema WHERE name = 'storage_sets_free'"]])["results"][0]["values"][0][0].getInt == 1
      check count("storage_objects") == 1200
      check count("users") == 2                              # only storage_ tables were looked at
      check target.query(%*[["SELECT count(*) FROM sqlite_schema WHERE name = 'users'"]])["results"][0]["values"][0][0].getInt == 0
      # a second copy into tables that have rows is refused before it writes
      expect MoveError:
        discard copyStorage(c, target)
      check target.query(%*[["SELECT count(*) FROM storage_objects"]])["results"][0]["values"][0][0].getInt == 1200

    test "12.1 a copy that fails takes back the tables it made; a database with no storage_ tables is refused":
      var target = newRq(other.url)
      discard target.execute(%*[["DROP TABLE storage_objects"], ["DROP TABLE storage_stores"], ["DROP TABLE storage_sets"], ["DROP TABLE storage_guard"]])
      discard target.execute(%*[["CREATE TABLE storage_stores (name TEXT PRIMARY KEY)"]])       # another shape: the insert of the rows of the source fails
      try:
        discard copyStorage(c, target)
        fail()
      except MoveError as e:
        check "taken back" in e.msg
      check target.query(%*[["SELECT count(*) FROM sqlite_schema WHERE name IN ('storage_objects', 'storage_sets', 'storage_guard')"]])["results"][0]["values"][0][0].getInt == 0
      var empty = newRq(other.url)
      discard empty.execute(%*[["DROP TABLE storage_stores"]])
      expect MoveError:
        discard copyStorage(empty, target)

    other.close()
    cl.close()
