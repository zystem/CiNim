## `cfgmove`: the move of the configuration of a shard to schema v1 (docs/move.md, docs/database.md section 12.1).
##
##   cfgmove export --rqlite=<url of the OLD rqlite> --out=<file>     reads the old database, writes one JSON file (mode 0600); the old database is not changed
##   cfgmove import --rqlite=<url of the NEW rqlite> --in=<file>      into an empty database: runs the steps of schema v1, writes the rows, checks the counts, writes one audit record
##   cfgmove storage --from=<url of the OLD rqlite> --to=<url of the rqlite of cinim-storage>
##                                                                    copies the tables storage_* of blobgate (blobgate stopped); the source is not changed
##
## Nothing here opens a secret: they stay sealed with the keys they were sealed with, so no key service is needed. The file holds the hashes of passwords and tokens and the sealed secrets:
## keep it as a secret and delete it when the move is checked. Exit code 0 is done, 1 is a refusal or a failure (the message says which and what to do).
import std/[json, os, parseopt, strutils, times]
import ../../src/common/rqlite
import moveconfig

proc usage() =
  stderr.writeLine "usage: cfgmove export --rqlite=URL --out=FILE | cfgmove import --rqlite=URL --in=FILE | cfgmove storage --from=URL --to=URL"
  quit 2

proc main() =
  var command, url, file, fromUrl, toUrl: string
  var p = initOptParser(commandLineParams())
  for kind, key, val in p.getopt():
    case kind
    of cmdArgument:
      if command.len == 0: command = key else: usage()
    of cmdLongOption:
      case key
      of "rqlite": url = val
      of "out", "in": file = val
      of "from": fromUrl = val
      of "to": toUrl = val
      else: usage()
    else: usage()
  if command == "storage":
    if fromUrl.len == 0 or toUrl.len == 0: usage()
    var source = newRq(fromUrl)
    var target = newRq(toUrl)
    try:
      let report = copyStorage(source, target)
      for l in report.lines: echo l
      echo "done: ", report.rows, " rows; the tables stay in the source until you delete them"
      quit 0
    except CatchableError as e:
      stderr.writeLine "cfgmove: " & e.msg
      quit 1
  if command notin ["export", "import"] or url.len == 0 or file.len == 0: usage()
  var c = newRq(url)
  let now = getTime().toUnix()
  try:
    case command
    of "export":
      if fileExists(file):
        stderr.writeLine "cfgmove: " & file & " exists: not overwritten"
        quit 1
      let q: Querier = proc (sql: string): JsonNode = c.query(%*[[sql]])["results"][0]
      let doc = exportConfig(q, now)
      writeFile(file, "")
      setFilePermissions(file, {fpUserRead, fpUserWrite})        # before it holds anything
      writeFile(file, $doc)
      for tb in doc["tables"]:
        echo tb["table"].getStr, ": ", tb["rows"].len, " rows (", tb["old_table"].getStr, " has ", tb["old_rows"].getInt, ")"
      echo "written ", file, " (mode 0600; it holds sealed secrets and hashes: keep it secret)"
    else:
      let report = importConfig(c, parseFile(file), now)
      for l in report.lines: echo l
      echo "done: ", report.written, " rows; the audit log has one record, config.import"
  except MoveError as e:
    stderr.writeLine "cfgmove: " & e.msg
    quit 1
  except CatchableError as e:
    stderr.writeLine "cfgmove: " & e.msg
    quit 1

main()
