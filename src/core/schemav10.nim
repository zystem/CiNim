## Migration 10 of the schema (docs/database.md, 6.6 and 12.4, step M8 item 5): the recovery codes of MFA in a table of their own. Until now the hashes of the codes of a person were one text, `user_mfa.recovery`
## (a line for each code), and spending a code was a compare-and-swap of the whole text. That left one gap (6.6): two logins with the same code, **both** of whose answers are lost, can both be let in, because
## each finds the text as it wrote it and takes that for "the code was spent by me". A code of its own row says who spent it.
##
## `user_mfa_recovery (user_name, code_hash, created_at, used_at, used_by)`: the key is the person and the hash. A code is **spent** by `UPDATE ... SET used_at = <now>, used_by = <the id of the call> WHERE
## used_at = 0`, which changes the row once; the call that finds the row with its own `used_by` after an answer that was lost knows that it spent the code, and a call that finds another one does not (the id
## is random for each call to check a second factor, so two logins never share it). A spent code stays as a row (when, and by which call) until the person's `user_mfa` row goes: `ON DELETE CASCADE` takes the codes
## with it when two-step login is turned off, the credentials are reset or the user is deleted. The codes that are left are the rows with `used_at = 0`.
##
## The step moves the codes that are there (the old text held only the codes that were not spent: a spent one was cut out of it) and drops the column. A step that is applied a second time after the column
## has gone fails at the move, as the step of the outbox (migration 5) would; the shard's rqlite is a version that does not apply a call twice (docs/database.md, section 7).
import ./migrate

const v10ddl = [
  """CREATE TABLE IF NOT EXISTS user_mfa_recovery (
       user_name TEXT NOT NULL REFERENCES user_mfa (user_name) ON DELETE CASCADE, code_hash TEXT NOT NULL, created_at INTEGER NOT NULL,
       used_at INTEGER NOT NULL DEFAULT 0, used_by TEXT NOT NULL DEFAULT '', PRIMARY KEY (user_name, code_hash)) STRICT""",
  # the text was one line for each hash: it is cut at the line ends (a recursive query), the rows get the time of the person's row
  "INSERT OR IGNORE INTO user_mfa_recovery (user_name, code_hash, created_at) " &
  "WITH RECURSIVE split(user_name, hash, rest, created_at) AS (" &
  "SELECT user_name, '', recovery || char(10), created_at FROM user_mfa WHERE recovery <> '' " &
  "UNION ALL SELECT user_name, substr(rest, 1, instr(rest, char(10)) - 1), substr(rest, instr(rest, char(10)) + 1), created_at FROM split WHERE rest <> '') " &
  "SELECT user_name, hash, created_at FROM split WHERE hash <> ''",
  "ALTER TABLE user_mfa DROP COLUMN recovery",
]

const v10* = Migration(version: 10, name: "the recovery codes of MFA in a table of their own, with the call that spent each (docs/database.md, 6.6)", statements: @v10ddl)
