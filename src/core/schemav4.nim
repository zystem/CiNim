## Migration 4 of the schema (docs/database.md, 5.3 and 12.4, step M4): `run_live` ends with its run. Like steps 2 and 3 it is a new numbered step, not an edit of an earlier one.
##
## A row of `run_live` exists only for a run that has not ended (5.3). The rule is kept by the database and not by each of the ways a run can end (the executor finishes it, a person cancels it, the
## time to be approved runs out, a step is lost beyond its retries, the journal does not check, a script that was to be read cannot be): the trigger `runs_end` fires when `runs.state` moves
## to a final state and, in the same transaction, writes what the archive and the list of runs read from the run (`steps_total`, `steps_failed`, `journal_tip`), keeps the two values of the live
## row that the run still needs when it is run again (`lease_attempt`: a lease token of an earlier life of the run must not match a lease of the next one), and deletes the live row.
##
## Two columns of `runs` come with it. `lease_attempt` is the one above. `status_sent` is the state of the run that was last told to the git host (`core/prstatus.nim`): it lived in `run_live`
## and the run's last state is told after the run has ended, so it cannot stay there; the outbox of step M5 replaces it and the column goes with that step.
##
## The data of the runs that ended before this step is brought to the same form: the values are copied to `runs` and the live rows of the ended runs are deleted.
import ./migrate

const finalStates = "('OK', 'FAILED', 'ABORTED', 'SKIPPED', 'TIMED_OUT', 'INFRASTRUCTURE_ERROR')"
  ## the final states of `common/states.nim`, as the SQL of the trigger and of the move of data names them

const runsEndTrigger* =
  # `AFTER UPDATE OF state`, and only a move into a final state from one that is not: the update inside it does not change the state, so it does not fire the trigger again
  "CREATE TRIGGER IF NOT EXISTS runs_end AFTER UPDATE OF state ON runs " &
  "WHEN NEW.state IN " & finalStates & " AND OLD.state NOT IN " & finalStates & " BEGIN " &
  "UPDATE runs SET " &
  "steps_total = (SELECT count(*) FROM steps s WHERE s.run_id = NEW.id), " &
  "steps_failed = (SELECT count(*) FROM steps s WHERE s.run_id = NEW.id AND s.state IN ('FAILED', 'LOST', 'TIMED_OUT')), " &
  "journal_tip = COALESCE((SELECT l.journal_tip FROM run_live l WHERE l.run_id = NEW.id), NEW.journal_tip), " &
  "lease_attempt = COALESCE((SELECT l.lease_attempt FROM run_live l WHERE l.run_id = NEW.id), NEW.lease_attempt) " &
  "WHERE id = NEW.id; " &
  "DELETE FROM run_live WHERE run_id = NEW.id; END"
  ## the text of the trigger, for the step that rebuilds `steps` and `run_live` (core/schemav8.nim) and has to make it again: one text, so that the two cannot differ

const v4ddl = [
  # the runs that have ended and still have a live row (every run that was not archived): what the row held that the run keeps, and the totals that only `handleFinish` wrote
  "UPDATE runs SET " &
  "lease_attempt = (SELECT l.lease_attempt FROM run_live l WHERE l.run_id = runs.id), " &
  "status_sent = (SELECT l.status_sent FROM run_live l WHERE l.run_id = runs.id), " &
  "journal_tip = CASE WHEN journal_tip = '' THEN (SELECT l.journal_tip FROM run_live l WHERE l.run_id = runs.id) ELSE journal_tip END, " &
  "steps_total = (SELECT count(*) FROM steps s WHERE s.run_id = runs.id), " &
  "steps_failed = (SELECT count(*) FROM steps s WHERE s.run_id = runs.id AND s.state IN ('FAILED', 'LOST', 'TIMED_OUT')) " &
  "WHERE archived_at = 0 AND state IN " & finalStates & " AND EXISTS (SELECT 1 FROM run_live l WHERE l.run_id = runs.id)",
  # an archived run has no live row and was never told again: what it was told last is its state
  "UPDATE runs SET status_sent = state WHERE archived_at > 0 AND status_sent = ''",
  "DELETE FROM run_live WHERE run_id IN (SELECT id FROM runs WHERE state IN " & finalStates & ")",
  runsEndTrigger,
]

const v4* = Migration(version: 4, name: "run_live ends with its run (docs/database.md, 5.3)", statements: @v4ddl,
  addColumns: @[("runs", "lease_attempt", "INTEGER NOT NULL DEFAULT 0"), ("runs", "status_sent", "TEXT NOT NULL DEFAULT ''")])
