## The mechanism of the migrations of the schema (docs/database.md, section 7): a list of numbered steps, each run once and written down with its checksum. The steps themselves are in
## `core/schemav1.nim`; `core/schema.nim` gives them to the core.

import std/[json, times, strutils]
import crunchy
import ../common/rqlite

type
  Migration* = object
    ## One step of the schema. `statements` are SQL that is safe to run again (`CREATE ... IF NOT EXISTS`, an `INSERT OR IGNORE`); a column is added with `addColumns`, which looks at the table
    ## first. The checksum is that of the text of both, so that a step that was changed after it ran is found (docs/database.md, section 7).
    version*: int
    name*: string
    statements*: seq[string]
    addColumns*: seq[tuple[table, column, definition: string]]
    preflight*: seq[tuple[name, sql: string]]
      ## checks that run before the step does anything: each `sql` counts the rows that the step cannot take (one number); when any is not 0 the step stops with the counts and the database is as it was.
      ## For a step that adds a rule the old rows may break (a foreign key). They are part of the checksum, when there are any.

  SchemaError* = object of CatchableError
    ## the database is of a newer schema than this program, or a step that ran has been changed: the core must not go on

proc checksum*(m: Migration): string =
  var text = $m.version & "\n" & m.name
  for st in m.statements: text.add "\n" & st
  for col in m.addColumns: text.add "\nADD " & col.table & " " & col.column & " " & col.definition
  for p in m.preflight: text.add "\nCHECK " & p.name & " " & p.sql
  toHex(sha256(text))

proc columnExists(c: var RqClient; table, column: string): bool =
  let r = c.query(%*[["SELECT 1 FROM pragma_table_info(?) WHERE name = ?", table, column]])["results"][0]{"values"}
  r != nil and r.len > 0

proc addColumn(c: var RqClient; col: tuple[table, column, definition: string]) =
  ## `ALTER TABLE ... ADD COLUMN` cannot be made safe to repeat in SQL, so it is looked at first, and an error is forgiven when the column is there after all: the node of rqlite that forwards a
  ## call can apply it twice (rqlite 10.0.0 to 10.6.6), and an answer can be lost; the second `ALTER` then says `duplicate column name`
  if c.columnExists(col.table, col.column): return
  try: discard c.execute(%*[["ALTER TABLE " & col.table & " ADD COLUMN " & col.column & " " & col.definition]])
  except RqError:
    if not c.columnExists(col.table, col.column): raise

proc migrate*(c: var RqClient; list: openArray[Migration]; table = "schema_migrations") =
  ## Brings the database to the newest step of `list`. Safe to run again, by two processes at once, and after an answer was lost. Raises `SchemaError` (and changes nothing) when the database holds
  ## a step that this program does not know (it is newer) or one whose text is not the one that ran. `table` is for the tests, which keep their own.
  discard c.execute(%*[["CREATE TABLE IF NOT EXISTS " & table & " (version INTEGER PRIMARY KEY, name TEXT NOT NULL, checksum TEXT NOT NULL, applied_at INTEGER NOT NULL)"]])
  var applied: seq[tuple[version: int, checksum: string]]
  let rows = c.query(%*[["SELECT version, checksum FROM " & table & " ORDER BY version"]])["results"][0]{"values"}
  if rows != nil:
    for v in rows: applied.add (v[0].getInt, v[1].getStr)
  var newest = 0
  for m in list: newest = max(newest, m.version)
  for a in applied:
    if a.version > newest:
      raise newException(SchemaError, "schema " & $a.version & " is newer than this build (it knows up to " & $newest & ")")
    for m in list:
      if m.version == a.version and m.checksum != a.checksum:
        raise newException(SchemaError, "step " & $a.version & " of the schema (" & m.name & ") is not the one that ran: a step is never changed after it was released")
  for m in list:
    var done = false
    for a in applied:
      if a.version == m.version: done = true
    if done: continue
    if m.preflight.len > 0:
      var bad: seq[string]
      for p in m.preflight:
        let v = c.query(%*[[p.sql]])["results"][0]{"values"}
        let n = if v != nil and v.len > 0: v[0][0].getBiggestInt else: 0
        if n > 0: bad.add p.name & ": " & $n
      if bad.len > 0:
        raise newException(SchemaError, "step " & $m.version & " of the schema (" & m.name & ") cannot be run: rows that it cannot take, by what is wrong with them: " & bad.join("; ") &
                                        ". Nothing was changed; mend or remove these rows and start again")
    for col in m.addColumns: c.addColumn(col)
    var batch = newJArray()
    for st in m.statements: batch.add %st
    batch.add %*["INSERT OR IGNORE INTO " & table & " (version, name, checksum, applied_at) VALUES (?, ?, ?, ?)", m.version, m.name, m.checksum, getTime().toUnix()]
    discard c.execute(batch, transaction = true)

