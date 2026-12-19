## Migration 2 of the schema (docs/database.md, 6.7 and 12.4, step M2): the writer epoch of the core. Schema v1 has run in the TESTING shard since 2026-12-14, so a change of the schema is a new
## numbered step and never an edit of `core/schemav1.nim` (its checksum is pinned, `core/migrate.nim`).
##
## The owner's frame (2026-12-19): Kubernetes runs one core and kills it when its health check fails, so the epoch is **only a safeguard for the moment two cores overlap** (a rolling update, a
## Pod that is cut off and not yet gone). A core takes the epoch at its start (`core/coreepoch.nim`); every write it makes carries the fence (`withFence` of `common/rqlite.nim`): an insert into
## `epoch_fence` that the trigger refuses, with the whole transaction, unless the epoch of the core is the one `core_epoch` holds. The trigger never lets a row stay: the table is always empty.
import ./migrate

const v2ddl = [
  # one row, `id = 1`; `epoch` is raised by one by each core that starts and `holder` is its name (the Pod's); 0 is "no core has started yet"
  """CREATE TABLE IF NOT EXISTS core_epoch (
       id INTEGER PRIMARY KEY CHECK (id = 1), epoch INTEGER NOT NULL, holder TEXT NOT NULL, started_at INTEGER NOT NULL) STRICT""",
  "INSERT OR IGNORE INTO core_epoch (id, epoch, holder, started_at) VALUES (1, 0, '', 0)",

  # the fence: `INSERT INTO epoch_fence (epoch) VALUES (?)` in front of a batch. The words of the error are `fenceMessage` of `common/rqlite.nim`: change them there too
  "CREATE TABLE IF NOT EXISTS epoch_fence (epoch INTEGER NOT NULL) STRICT",
  """CREATE TRIGGER IF NOT EXISTS epoch_fence_check BEFORE INSERT ON epoch_fence BEGIN
       SELECT CASE WHEN NEW.epoch <> (SELECT epoch FROM core_epoch WHERE id = 1) THEN RAISE(ABORT, 'fenced: another core holds the epoch') ELSE RAISE(IGNORE) END;
     END""",
]

const v2* = Migration(version: 2, name: "the writer epoch of the core (docs/database.md, 6.7)", statements: @v2ddl)
