# The archive of finished runs and how long runs are kept

A run that has ended keeps its journal, its steps and its attempts in the database (rqlite) for a few days. After that they are written as **one compressed object** into the store of the history (blobgate, the purpose `history`) and deleted from the database. The row of the run stays, with its result, the totals of steps and a pointer to the object. After a longer term the run and its object are deleted for good.

This page is a reference for the operator and for the author of an integration. The plan, the reasons and the decisions of the owner are in [database.md](database.md), section 5.5.

**Run on 2026-12-14** (the workstation, rqlite 10.9.1 with two nodes behind a proxy): `tests/integration/tarchive.nim` (26 tests), `tests/unit/tarchive.nim`, `tests/unit/tschemav1.nim`, `tests/unit/tpermissions.nim`. **Not run:** a core in a cluster with a real blobgate and a real history of runs; a run with a journal of megabytes; an archive of a run that was retried (only the race with a retry is tested); the pipeline's Pod.

## What happens, and when

| Term | Default | What happens |
|---|---|---|
| `archive_after_days` | 7 | The run is written to the store, checked, and its rows are deleted. Counted from the end of the run |
| `run_retention_days` | 90 | The row of the run, and its archive object, are deleted. `0` in the settings of the shard: the rows of runs are kept for ever |

The core looks at this every 5 minutes (at most 50 runs exported and 100 runs deleted in a pass, and no new work after 30 seconds, because the pass runs in the thread of the watchdog; the rest in the next one). The order of an export, which can be repeated at every step:

1. The rows of the run are read (linearizable) and **the chain of its journal is checked** against the tip of the run (`runs.journal_tip`, which the update that ends a run writes for every way a run ends: docs/database.md, 5.3). A run whose journal does not check is **not exported**: the rows are the evidence. It is counted (`cinim_archive_chain_broken_total`) and not tried again until the core restarts.
2. The object `history/<tenant>/<run>/v<version>.jsonl.gz` is written. The key belongs to one **version** of the run: a run that is retried and ends again is another version, so an older object is never written over.
3. The size and the SHA-256 of the object are read back from the store.
4. One write publishes the pointer: `UPDATE runs SET archived_at, archive_store, archive_key, archive_sha256 ... WHERE id = ? AND archived_at = 0 AND version = ? AND the state is final`. A retry changes `version`, so the retry and the publication cannot both win: if the retry came first, nothing is published and the new object is deleted; if the pointer came first, the retry is refused (`409 run_archived`), and the database refuses to reopen an archived run whatever sent it (a trigger of `runs`).
5. The rows of the run (`run_journal`, `step_attempts`, `steps`, `jobs`, `step_drains`; a run that has ended has no `run_live` row) are deleted in batches of 500, and only for a run whose pointer is published. A break at any step leaves the rows, and the next pass finishes (it looks at runs archived in the last 3 days that still have rows).

If the store does not answer, or the organisation has no store, the rows stay and the run is tried again at the next pass. **A run that is not exported a day after its term is the alert** `cinim_archive_overdue_runs` (see below).

## What is in the object

A gzip of lines of JSON. The first line is the header (`format`, `run_id`, `tenant_id`, `version`, `exported_at`, `journal_tip`, the row of the run, the bundle of its script, the number of rows of each table), then one line `{"table": ..., "row": {...}}` for each row of `run_journal`, `jobs`, `steps` and `step_attempts` (every column, by name), then a line `{"end": true, "lines": N}` that tells a cut-short object from a whole one. The object is self-contained: the text of the script is in it, so the run can be shown without the table of bundles.

## Reading the archive

`GET /api/v1/runs/{id}` of a run that has an archive reads it and says so:

```json
{"id": "…", "state": "FAILED", "steps": [ … ], "archive": {"archived_at": 1765670400, "verified": true}}
```

The steps come from the object. The log of a step is read through the stream name that the archive keeps (`log_index`), from the log store, whose own retention is independent. Before an archive is shown it is checked: the SHA-256 of the object against `runs.archive_sha256`, the version, the number of rows, the end line, and **the chain of the journal against `runs.journal_tip`**. An object that does not agree with the database is not shown: `"verified": false`, `"problem": "…"` and no steps. The messages are in the table below.

| `archive.problem` | Meaning | What to do |
|---|---|---|
| `the store of the history is not available (…)` | The storage module is not configured, or the store is not known to it | Check `CINIM_STORAGE_URL` and `GET /api/v1/stores`; the object is not lost |
| `the archive could not be read: …` | The store did not answer, or the object is not there | The store: see its own log. An object that is gone cannot be brought back: the rows were deleted after it was written |
| `the SHA-256 of the archive is not the one the database holds: the object is damaged` | The bytes of the object changed | Restore the object from the backup of the store; it is not shown until then |
| `the archive does not unpack` / `…is cut short` / `…a line that is not JSON` / `…of another run or of another version of it` | The object is damaged or is not this run's | The same |
| `the chain of the journal does not agree with the tip of the run` | The object is whole, but its journal is not the one the run ended with | Treat as an incident: someone changed the object and the pointer, or the database |

## The terms of an organisation

An organisation may **shorten** both terms and never lengthen them. A value of `0` is the value of the shard. `archive_after_days` cannot be more than `run_retention_days`.

The UI has the same on the page `/ui/orgs/<slug>/retention` ([ui.md](ui.md)), with the confirmation as a page of its own.

```
GET /api/v1/organizations/{slug}/retention
PUT /api/v1/organizations/{slug}/retention   {"archive_after_days": 3, "run_retention_days": 30, "confirm": true}
```

| Permission | Who has it |
|---|---|
| `retention.read` | every role that reads |
| `retention.write` | the administrators of the organisation (the change deletes for good) |

`GET` answers the values of the shard, the organisation's own values (`0`: not set) and the effective ones. A field left out of the `PUT` keeps its value; a value above the shard's is refused with `400 invalid_term`. **A shorter term acts on the old runs too, and this cannot be undone.** A `PUT` that would delete runs that the terms in force keep is refused with `409 confirmation_required` and says how many runs and archives (`would_delete_runs`, `would_delete_archives`); it is set when the call is repeated with `"confirm": true`. Every change is in the audit (`retention.set`, with the old and the new values).

A run under a **legal hold** (its own, its group's or its organisation's, [artifacts.md](artifacts.md)) is exported like any other, but it is never deleted, whatever the term. An organisation that is deleted for good (`DELETE /api/v1/organizations/{slug}?purge=true`) loses its runs and their archives first; if the store does not answer the call fails with `502 history_purge_failed`, the organisation stays, and the call can be made again.

## Settings of the shard

| Setting | Helm value | Default | Notes |
|---|---|---|---|
| `CINIM_ARCHIVE_AFTER_DAYS` | `history.archiveAfterDays` | 7 | at least 1; never more than the retention; a change needs a restart of the core |
| `CINIM_RUN_RETENTION_DAYS` | `history.runRetentionDays` | 90 | `0` keeps the rows of runs for ever (no limit is a default and it is dangerous: the database grows) |

The store of an organisation for the history is the one it chose for the purpose `history` (`PUT /api/v1/organizations/{slug}/storage`), else the default store of the storage module.

## The archive of the audit

The audit is **one chain of hashes** for the shard (`audit_events`, docs/database.md 5.8) and is kept **90 days** in rqlite. A week before that term, the events that have no copy yet are written to the store of the purpose `audit` (the shard's own choice, `storeFor` with no organisation: the default store of the module when none is chosen) as **segments of the chain** (`core/auditarchive.nim`, once in a pass of the history, with the runs):

* A segment is an object `audit/<from>-<to>.jsonl.gz` (the numbers have 12 digits, so the keys sort in the order of the chain) of at most 2 000 events: a header line (`from_seq`, `to_seq`, `events`, the `prev_hash` of its first event and the `head_hash` of its last), a line for each event with every column, and an end line that says how many lines came before it. The same events give the same bytes, so a write that is repeated changes nothing. A pass writes at most 5 objects; the next goes on.
* A segment is **checked before it is written**: every hash is worked out again, no `seq` is missing, and its first event has the head hash of the segment before it. A chain that does not check is **not written** (the events are the evidence; `cinim_audit_chain_broken_total` rises and the log says which events). The object is then written, its size and its bytes read back and compared, and **only then** is its anchor written to `audit_anchors`: the range, the head hash, the store, the key, the SHA-256, the number of events and `exported_at`.
* A segment ends at the first event that is not due, so a clock that went back leaves a younger event inside the chain and the older ones after it wait for it.
* **What the term does.** The events older than 90 days are deleted whether or not they have a copy (the owner, 2026-12-20: a shard with no store keeps the audit 90 days, as it always did). Nothing goes in silence: an event that goes with no exported anchor over it is counted (`cinim_audit_pruned_unarchived_total`) and the log says `core: audit: N events past their term are deleted with no copy in a store`. The week between the archive and the term is the time a store that does not answer has to come back, and **`cinim_audit_overdue_events` is the alert** for it (above 0: events a day late for their archive; it is also above 0 on a shard with no store for the audit). The segments have **no term** of their own: the store's rules (object lock, lifecycle) decide.
* The check of the chain that `audit.verifyChain` does takes the oldest event in the database as it stands, so the deletion of the tail does not break it.

```
GET /api/v1/audit/archive                 the segments, from the anchors; no object is read
GET /api/v1/audit/archive?verify=true     every object is read and checked
```

`audit.read` is the right. The answer lists each segment (`from_seq`, `to_seq`, `events`, `exported_at`, `store`, `key`) and `archived_up_to`, the last `seq` that an exported anchor covers. With `verify=true` each segment has `ok` and, when it is not, a `problem`, and the answer has `ok`. A segment is checked as the archive of a run is: the SHA-256 of the object against the anchor, the hashes of its events worked out again, its range and head against the anchor's, then **that the segments follow one another** (a hole is `events N to M are in no segment`) and that the oldest event the database still holds after the last segment has its head hash.

| `problem` | Meaning | What to do |
|---|---|---|
| `the store of the segment is not available (…)` | The module is not set up, or the store is not known to it | Check `CINIM_STORAGE_URL` and `GET /api/v1/stores` |
| `the segment could not be read: …` | The store did not answer, or the object is not there | The store's own log; an object that is gone cannot be brought back from the core |
| `the SHA-256 of the segment is not the one the anchor holds: the object is damaged` | The bytes changed | Restore the object from the backup of the store |
| `the segment does not unpack` / `…is cut short` / `…a line that is not JSON` / `…holds N events and says M` / `…does not say what its events are` | The object is damaged | The same |
| `the hash of event N is not the one its fields give` / `event N does not follow the hash of the one before it` / `the events jump from N to M` | The object is whole but its chain is not: someone changed an event and the object | Treat as an incident |
| `the segment does not follow the one before it: events N to M are in no segment` | An anchor was deleted, or a segment was never written | The events between are lost to the archive; the audit sinks (D-97) may still have them |

**Not archived, on purpose** (decided by the owner, 2026-12-20): **the outbox.** `pr_status` rows are derived from `runs`, `audit_export` rows are copies of the events of the audit (archived above) and `webhook` rows are deliveries that live 3 days. They have their own terms (7 and 3 days, `core/outbox.nim`), and there is nothing in them that is not somewhere else.

## Running an archived run again

The rows of an archived run are gone and the database refuses to reopen it, so `:retry` cannot run its failed steps again in the same run. `POST /api/v1/runs/{id}:retry` of a run that was archived and ended `FAILED`, `INFRASTRUCTURE_ERROR` or `TIMED_OUT` makes **a new run** instead (`core/rerun.nim`), from the archive after it has been checked as above, and answers `201`:

```json
{"id": "<the new run>", "retry_of": "<the old run>", "state": "QUEUED", "reused_steps": [0, 2], "retried_steps": [1]}
```

* The new run has the script, the parameters, the source (repository, commit, path, ref), the project, the profile and the `trusted` flag of the old one. The person who retries is its actor. It asks for **no new approval** (the old run was approved, and the content is the same). It is not owned by the trigger of the old run (`trigger_id` is empty, so a rule of the trigger does not stop it), and its status goes to the pull request like any run from a repository. `retry_of` names the old run: `GET /api/v1/runs/{id}` and the page of the run show it.
* A step that **succeeded** is taken as it was: its row and its attempts (so its log is read from the stream the attempt names) and its record in the journal, which the new run replays. A step that failed, was lost, timed out or was cancelled has no row and no record, so the script's call of it goes to the host and it runs again. Of the other records only `params`, `now`, `random`, `sleep` and `trigger` are taken; `retry`, `par_cancel`, `lock`, `unlock`, `verify` and `registry` are not (they belong to the old run, or are asked again). The chain of hashes of the new journal is made again from its first record.
* **The files of the earlier steps are not in the new run**: it has a volume of its own. If a step that succeeded declares artifacts, or has an artifact in the store, the retry is refused (`409 artifacts_not_carried`) until the second confirmation that the owner's rule asks for is built.
* One retry of a run at a time: while a run with `retry_of` = the old run has not ended, another retry is `409 already_retrying`. The check is in the statement that makes the run, so two calls at once make one run.
* The archive stays as it was. The old run is not changed, and the new one is a run of its own that the term of keeping counts from its own end.

| Answer | Meaning | What to do |
|---|---|---|
| `409 run_not_retryable` | The run did not end `FAILED`, `INFRASTRUCTURE_ERROR` or `TIMED_OUT` | Start a new run |
| `409 nothing_to_retry` | No step failed: the script itself ended the run | Start a new run |
| `409 archive_unreadable` | The archive is damaged, cannot be read, or has no script (the text is the problem of "Reading the archive") | Mend the store; see the table above |
| `409 artifacts_not_carried` | A step that succeeded left files | Start a new run |
| `409 already_retrying` | A retry of this run has not ended | Wait for it |
| `429 queue_full` | The organisation has too many runs that have not ended | Try again later |

## What to do

* **`cinim_audit_overdue_events` is above 0.** The store of the purpose `audit` is not set up or does not answer. `GET /api/v1/stores`, the storage module's `:check` of the store, and the log lines `core: audit archive:`. You have a week from the first event that is late before the term deletes it; one that goes with no copy is counted in `cinim_audit_pruned_unarchived_total`.
* **`cinim_archive_overdue_runs` is above 0 for an hour.** Look at the log of the core for `core: history:` lines. If the store is the reason: `GET /api/v1/stores`, then the store itself (blobgate's `:check` of the store). If the log says runs were "not exported (their journal does not check)", `cinim_archive_chain_broken_total` rises: the rows of those runs are the evidence; do not delete them by hand.
* **The database is big.** The rows of runs older than `archive_after_days` should be gone: check `cinim_archive_overdue_runs`. The file of rqlite does not shrink after a deletion by itself: SQLite reuses the free pages for new rows, so the file stops growing when the load is steady. The chart runs an automatic `VACUUM` once a day (`rqlite.extraArgs`: `-auto-vacuum-int=24h`), which gives the space back (a database of 308 MB with 90 % deleted went to 31 MB in 0.09 s on a scratch node, with the worst write at 0.77 s; `docs/database.md` section 9). `cinim_rqlite_db_freelist_pages` and `cinim_rqlite_auto_vacuums_total` show it; a `VACUUM` blocks writes while it runs, so on a big database look at the time it took before shortening the interval.
* **A retry of an old run says `artifacts_not_carried`, `archive_unreadable` or `nothing_to_retry`.** See "Running an archived run again": the first means the steps that succeeded left files that a new run does not have (start a new run), the second that the archive is damaged or its script is gone, the third that no step failed.

## What is not built

* The UI shows what the API answers; there is no page for the terms and no button to confirm a shorter term.
* The alert rules are in the chart but off (`metrics.alerts.enabled`; the CRDs of your monitoring operator must exist).
* The second confirmation for a retry of an archived run whose earlier steps left files, the rule of results that a changed step makes stale, and the pairing of groups with the same branch names (`docs/parallel.md` section 11). A run that is not archived and whose volume is gone still says `volume_gone`.
* The archive of the log (it has its own term). The outbox is not archived, and a term for the segments of the audit is the store's to set (see "The archive of the audit").
* The objects are not signed and not encrypted by the core: the store's own settings apply.
* Rows that arrive later than 3 days after the pointer was published (a very late drain) are deleted with the run at its term, not before.
