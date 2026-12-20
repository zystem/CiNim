## Migration 9 of the schema (docs/database.md, 12.4, step M8 item 3): `runs.retry_of`, the id of the run that this one is the retry of. A run that was archived cannot be run again where it
## is (its rows are gone, `core/scheduler.nim` `retryRun` says `run_archived`); `core/rerun.nim` makes a **new** run from its verified archive and keeps here which run it came from. `''` is none, as
## it is in `parent_run_id`. There is no key: the old run may be deleted at the end of its term while the new one stays. The partial index is for the one question the code asks of the column, whether
## a run is being retried now (`rerunArchived`), so it holds only the runs that are retries.
import ./migrate

const v9ddl = [
  "CREATE INDEX IF NOT EXISTS runs_retry_of ON runs (retry_of) WHERE retry_of <> ''",
]

const v9* = Migration(version: 9, name: "the run that a run is the retry of (docs/database.md, 12.4 M8)", statements: @v9ddl,
  addColumns: @[("runs", "retry_of", "TEXT NOT NULL DEFAULT ''")])
