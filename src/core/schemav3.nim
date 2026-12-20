## Migration 3 of the schema (docs/database.md, 6.2 and 12.4, step M3): the journal of a run as a compare-and-swap. Like step 2 it is a new numbered step, not an edit of an earlier one.
##
## The core keeps the position (`journal_seq`) and the tip of each live run in its memory, so that a record is one call and not a read of the whole journal (`core/journaldb.nim`). The copy in
## memory can be old (an answer that was lost, another writer before it was fenced), so a record goes with a guard in front of it, as one transaction: an insert into `journal_guard` that the
## trigger refuses, and the whole batch with it (the record, the tip, and the side effect the caller put into the batch), unless the run's row in `run_live` holds that position and that tip.
## A run that has no row there (it has ended) is refused as well. The trigger leaves no row behind: the table is always empty.
import ./migrate

const journalStaleMessage* = "journal: the run is not at the position that was read"
  ## the words of the error of the trigger; `core/journaldb.nim` tells a refusal of the guard from every other error by them

const journalGuardTrigger* = "CREATE TRIGGER IF NOT EXISTS journal_guard_check BEFORE INSERT ON journal_guard BEGIN " &
  "SELECT CASE WHEN EXISTS (SELECT 1 FROM run_live WHERE run_id = NEW.run_id AND journal_seq = NEW.seq AND journal_tip = NEW.tip) THEN RAISE(IGNORE) " &
  "ELSE RAISE(ABORT, '" & journalStaleMessage & "') END; END"
  ## the text of the trigger, for the step that rebuilds `run_live` (core/schemav8.nim) and has to make it again: one text, so that the two cannot differ

const v3ddl = [
  "CREATE TABLE IF NOT EXISTS journal_guard (run_id TEXT NOT NULL, seq INTEGER NOT NULL, tip TEXT NOT NULL) STRICT",
  journalGuardTrigger,
]

const v3* = Migration(version: 3, name: "the journal of a run as a compare-and-swap (docs/database.md, 6.2)", statements: @v3ddl)
