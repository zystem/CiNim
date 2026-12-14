## A SELECT on SQLite in memory, answered as rqlite answers it (`{"columns": [...], "values": [[...]]}`, an integer is a JSON integer, text is a string, NULL is null), so that code written for
## rqlite's answers runs on it in a unit test.
import std/json
import db_connector/[db_sqlite, sqlite3]

proc queryJson*(db: DbConn; sql: string): JsonNode =
  var st: PStmt
  if prepare_v2(db, sql.cstring, sql.len.cint, st, nil) != SQLITE_OK:
    raise newException(DbError, $errmsg(db) & ": " & sql)
  defer: discard finalize(st)
  var cols = newJArray()
  for i in 0 ..< column_count(st): cols.add %($column_name(st, i.cint))
  var values = newJArray()
  while step(st) == SQLITE_ROW:
    var row = newJArray()
    for i in 0 ..< column_count(st):
      case column_type(st, i.cint)
      of SQLITE_INTEGER: row.add %column_int64(st, i.cint)
      of SQLITE_FLOAT: row.add %column_double(st, i.cint)
      of SQLITE_NULL: row.add newJNull()
      else: row.add %($column_text(st, i.cint))
    values.add row
  result = %*{"columns": cols}
  if values.len > 0: result["values"] = values
