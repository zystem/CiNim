# The database of CiNim (rqlite): design and plan

*Explanation and reference, written as a design. Status: accepted by the owner on 2026-12-12, except the load target of a small cluster, which is postponed. **Stages 1 to 11 of the plan (section 12) are built and schema v1 (50 tables) has run in the TESTING shard since 2026-12-14 (checked against the code on 2026-12-19). The migration is not complete: what remains is stage 12, section 12.4** (the compare-and-swap of the journal and the writer epoch, the end of `run_live` with its run, the outbox for the statuses of pull requests, the open decisions, and the checks that were never run). Where the text of sections 2 and 3 says "now", it means the code of `main` on 2026-12-12, before stage 1. A schema of the old shape need not be kept: the owner decided that backward compatibility with today's schema is not needed. The document rests on `docs/specification.md` (decisions D-xx, requirements NFR, DAT, BKP, PIP, AUD) and on the sources of section 14.*

Marks: **[code]** checked in the code; **[spec]** said so in the specification; **[external]** from an outside source; **[estimate]** a calculation, not a measurement; **[not checked]** has to be checked before it is relied on.

## 1. What is decided already, and what the database rests on

| Decision | What follows for the database |
|:---|:---|
| D-02: the state of a shard is in rqlite; capacity grows by sharding | one rqlite database for a shard; the key of sharding is the organisation |
| The core is one replica, restarted with `Recreate` (owner, 2026-11-16) | one process of the core writes to rqlite. No coordination between cores is needed, but a second core that wakes up must be refused (section 6.7) |
| D-23: the scheduler, the log collector and the log circuit are one process | all writes come from one process, so they can be grouped inside it |
| D-27, DAT-001, D-75: logs are in VictoriaLogs, the database holds only the bookkeeping of streams; the state of a shim goes on a channel of its own | the content of logs is not in the database and never will be (the lesson of Woodpecker, section 13) |
| D-29: the job controller keeps its memory in a local SQLite file (`pods`) | the controller does not write to rqlite, and that is right |
| D-45, D-64: secrets are sealed with the key of the organisation, the master key is in hsmgate | a copy of the database does not show the secrets, but the master secret cannot be restored without it |
| D-63, D-73: a script is read from git only, its text is kept with the run (PIP-001: an immutable bundle) | a store for bundles is needed (section 5.4) |
| D-81: boundaries of the components; nobody imports `core` | only `core` (and `common/rqlite`) reaches the database; the UI goes through the API of the core |
| D-111, D-96, D-97: webhooks, statuses of pull requests, export of the audit are queues inside the core | these are three outboxes; they should be one (section 5.7) |
| D-116: blobgate is a project of its own | **Decided by the owner on 2026-12-12: blobgate has its own rqlite, CiNim has its own; the shared mode goes.** Today blobgate writes to the same Raft log and the same SQLite file as the core [code: `deploy/charts/cinim-storage/values.yaml`], and that changes (section 10). The tables of blobgate start with `storage_` (nine tables), its migrations are its own, and it has a backup of its whole database with sealing [code and documentation of blobgate, package `internal/backup`, page backup.md] |
| NFR-012: a small installation (one shard, 8 vCPU / 10 GiB, one rqlite node) | **the main case (owner, 2026-12-11: 100 000 runs a day on small clusters are not likely).** The schema must be light and right on one node and on three, on the slow disks of virtual machines. **Tests always run on at least two rqlite nodes** (the owner's rule of 2026-12-09, confirmed 2026-12-11): one node in production is a special case with no forwarding and no election, and what is special in it is covered by a test of its own (section 11) |
| NFR-006: a shard has 1 000 concurrent steps and 100 000 runs a day | a ceiling, not the aim. The way to it is a set of options that are switched on by measurement (section 3) |
| NFR-007: RPO at most 5 min, RTO at most 30 min; BKP-005: `-auto-backup` and `-auto-restore` of rqlite | a backup is mandatory, and there is none now (section 9) |
| NFR-010: migrations are backward compatible for at least one release | after the new base version of the schema, migrations go as expand and contract (section 7) |

## 2. What there was (the start of the plan, 2026-12-12)

This is the state that the plan set out from, kept so that the reasons of the later sections can be read. The code no longer has it; what changed is in the list that follows, and each stage of section 12 says what it built.

**Since then (checked against the code on 2026-12-14):** the schema is 50 tables of `src/core/schemav1.nim` with numbered migrations that carry a checksum (`core/migrate.nim`, stages 2 and 3); `RqClient` has levels of reading and repeats what certainly was not applied (stage 1); every attempt of a step is a row of `step_attempts` (stage 3); history is archived and deleted by terms (stage 4, `docs/archive.md`); there is a backup and a daily check of restoring it (stage 5); the dead tables and columns are not in schema v1 (stage 3). **Not changed:** the journal of a run is still read again on every append, under one lock (the compare-and-swap of stage 3 is not built).

- **Schema.** 52 tables in `src/core/schema.nim`. `migrate` is only `CREATE ... IF NOT EXISTS`; there have been no migrations since 2026-11-10 (commit `a197333`), so a column added to a table that exists never reaches a live database.
- **Client.** Of 261 calls of `query` in `src`, 260 read with `level=strong`, the default of `RqClient`. A strong read goes through the Raft log like a write [external: the rqlite documentation on read consistency].
- **Retries.** `RqClient` has none. Every failure is an `RqError`, also when the write was applied.
- **Journal of a run.** Every append reads the whole journal of the run again (`readRows` in `appendRow`): O(n²) reads for a run. The appends are serialised by one lock for the whole process.
- **Deletion.** The history of runs is never deleted: there is no `DELETE` for `runs`, `run_journal`, `steps`, `jobs`, `log_streams`, `step_drains`, `run_approvals`.
- **A retry of a step** overwrites the fields of the attempt in `steps` (`src/core/scheduler.nim`): the exit code, the reason, the diagnosis of the Pod. The history of attempts is left only in `log_streams`.
- **No backup.** The rqlite subchart 2.0.0 installs rqlite 9.1.3 (the chart pins 10.9.1 since stage 5, section 9).
- **Dead parts.** The tables `leases` and `job_controllers`, the column `runs.bundle_id` and six columns of `execution_profiles` are never read: `node_selector`, `runtime_class`, `storage_class`, `network_class` and `trust_level` are not touched at all, and `cluster_id` is only written, always as `'default'`, when a profile is made. The columns `organizations.settings` and `organizations.plan` are never read or written either.

## 3. Load: a small cluster by default, the ceiling by measurement

**The aim of the project.** A small cluster (NFR-012): one shard, one or three rqlite nodes, the disks of virtual machines; from hundreds to a few thousand runs a day **[estimate; the number is the owner's decision, postponed on 2026-12-12]**. On such a cluster what matters is:
- correctness: atomic operations, migrations, a backup;
- little memory and disk;
- a database that does not grow for ever (a year at 2 000 runs a day is 730 000 runs and about 15 million rows of steps [estimate]).

The speed of writes is a reserve here, not the bottleneck. The calculation below is for the ceiling of NFR-006. It shows which optimisations are cheap and done at once (reads without `strong`), and which are switched on only when a measurement asks for them (section 12, stage 7).

### 3.1 The ceiling of NFR-006: fewer writes to Raft

**Measured** [spec, A.2]: one write to rqlite p50 / p95 = 21.8 / 82.7 ms; a claim of a step with 8 clients, 46 a second; 500 inserts one by one, 32 a second; a batch insert of 500 rows, 5 022 rows a second. After the leader was killed, writes were unavailable for 0.17 to 0.21 s; in our own tests of 2026-12-09 a new leader appeared after 1.5 to 3.6 s.

**The aim** [spec, NFR-006]: 100 000 runs a day, that is 1.2 runs a second on average, 12 a second at ten times the average.

**Writes for one run now** [estimate, from the code, for a run of 20 steps]:
- `createRun`: 1;
- the claim and the lease of the run: 2 to 4;
- the journal: about 2 host calls for a step, about 40 writes (and about 40 reads of the whole journal);
- transitions of steps: about 5 for a step, 100;
- the state of the shim: about 6 events for a step, 120;
- the bookkeeping of logs: 2 for a step, 40;
- audit, webhooks, the status of a pull request: about 5.

That is about 300 writes and more than 300 strong reads for a run, and every strong read is a write to Raft too.

**For a shard** [estimate]: 1.2 × 600 is about 700 Raft operations a second on average, about 7 000 at the peak. The measured speed was tens of writes a second for a client and hundreds with parallel clients (Raft batches parallel writes). **NFR-006 cannot be reached with this schema** [estimate; the figure has to be measured under load: stage 7 of the plan].

**Measured at stage 7** (2026-12-14, `docs/load.md`; a workstation, three nodes of rqlite 10.9.1 in Docker with RAM disks, the calls of the core itself with steps that take no time): **a run of 20 steps takes 267 entries of the Raft log** (13 a step; the estimate above said about 300 writes and more than 300 reads that were writes too: the reads of the core are `linearizable`, which is no entry, so the entries are the writes alone), 551 statements, and 670 to 830 requests to read. At 1.2 runs a second (100 000 a day, the average of NFR-006) the cluster has room to spare (312 entries a second, `grantLease` p95 15 ms, a poll of a controller 30 ms). **The sustained ceiling of that machine is 3.6 to 4 runs a second, about 350 000 runs a day**: the average of NFR-006 is reached, **its peak (ten times the average) is not**. What stops it is the CPU of the nodes, not the Raft log (the log alone takes about 40 runs a second), and for one organisation the serial order in which a poll applies its reports. Measuring it found two faults that every number above had hidden, both fixed: every call of the client took 43 ms more than it had to (Nagle's algorithm and a delayed acknowledgement: a write is 0.9 ms now, 11 000 a second for 32 clients), and a poll with nothing to do wrote an entry (`docs/load.md`, "What was found, and changed").

What follows, by price:
- **At once, because it is cheap and useful on any cluster:**
  1. drop the strong reads (about half of the Raft operations);
  2. one logical operation is one request to rqlite (needed for correctness too);
  3. terms of keeping the history, and a mandatory archive of finished runs in blobgate after 7 days (section 5.5).
- **By measurement** (stage 7), that is only if a small cluster is out of room (decided on the numbers of `docs/load.md`, 2026-12-14):
  4. the volatile state of the shim in the memory of the core: **built** at stage 3, stays;
  5. a separate hot queue of steps: **not built**: a claim is no slower with 280 000 rows of steps in the table;
  6. grouping of the writes of a thread into batches: **not built**: the Raft log is not the limit (40 runs a second against 4); fewer reads would pay more (670 to 830 a run), and one poll applying its reports in one batch would take the serial order out of a controller.

## 4. Principles

1. **Every history has a term, and rqlite holds only what is needed now.** Logs are in VictoriaLogs (as now). The journal and the steps of a finished run go to the object store (blobgate) as an archive after 7 days, and only the result of the run stays in rqlite (section 5.5). Terms from the first day come from GitLab (CI data decay), the archive of history from Temporal [external].
2. **One logical operation is one request.** The conditions of a decision are written inside the SQL (`INSERT ... SELECT ... WHERE`, `UPDATE ... WHERE version = ?`). rqlite has no interactive transactions, so "read, decide in Nim, write" is allowed only with a compare-and-swap on a version.
3. **Every operation that changes something is idempotent by a key.** The key is natural (the key of a call in the journal, `(run, step, attempt)`) or given by the core (the id of a run). A repeat becomes an empty operation, and what came of a lost answer is found by reading by the key. It is the same idea as the idempotency keys of Stripe [external].
4. **The read is chosen by its meaning.**
   - `linearizable` for decisions: a claim, a check of rights, a check of the state before a write.
   - `weak` (the default of rqlite) for the API and the UI.
   - `strong` is not used: the rqlite documentation names it a mode for tests [external].
5. **What is volatile does not go to Raft when it measurably hurts.** The heartbeat of a shim is not written itself now: the state is written only on a new event [code: `src/core/shimrecord.nim`]. But every heartbeat causes a strong read, and after the move to `linearizable` that is no longer a write. Later, by measurement: the heartbeat of a shim, "seen at", the caches of plans and the sessions of conductors live in the memory of the core (one replica) and are restored after a restart from events. Only meaningful transitions are written. Kubernetes moved the heartbeat of nodes to a small Lease object, which halved the size of etcd on clusters of 5 000 nodes [external].
6. **Hot apart from cold (by measurement).** The table that is polled for claims is small and holds only rows that are ready. Rows with big JSON do not go into it. It is the way of Solid Queue (`ready_executions` apart from `jobs`) [external].
7. **Every row of an organisation has a `tenant_id`.** The deletion of an organisation, its move to another shard (SHD-003) and an export are one condition. Notion and GitLab divide data by workspace and namespace this way [external].
8. **Every table has a recorded owner, a class of keeping and a term.** A test checks that each table has a row in this document: the owner (the module), the class (configuration, live state, history, TTL), the term of deletion.
9. **Deterministic SQL.** Time, random values and ids are given by the core. `datetime('now')` and `random()` are forbidden in queries (rqlite 10.9 fixes the time itself, but the code does not rely on it) [external].
10. **Strict types.** Tables are `STRICT` (SQLite 3.37 and later), time is an `INTEGER` in milliseconds UTC, booleans are `INTEGER` 0 or 1, JSON is `TEXT` with a check of `json_valid` where it is cheap [external: the SQLite documentation].
11. **The core does not know the database of blobgate, and blobgate does not know the database of the core.** Each has a rqlite cluster of its own (section 10). The core reaches blobgate only through its API (D-81, D-116: `src/core/storageclient.nim`), and no table `storage_*` lives in the database of the core. A test of the repository checks that `src/` has no SQL with a table `storage_`.

## 5. The model of data (schema v1, new)

The tables are given by class. The main columns are named; the full DDL is `src/core/schemav1.nim` (stage 2, built), and section 5.10 lists every table with its owner, class and term.

### 5.1 Configuration of the shard and of the organisations (cold, small, kept without a term)

- `organizations(id, slug, name, state, network_egress, network_ingress, disabled_at, created_at)`. The columns `settings` and `plan` (never read or written) and the separate `tenant_id` go: `tenant_id = id`.
- `groups(id, tenant_id, parent_id, slug, path, depth, repository, created_at)` and `group_policy(group_id, protected_refs, allowed_profiles, required_approvals, allowed_callers, status_target, default_ref, allowed_registries, max_step_timeout, cache_quota_bytes, cache_retention_days)`. The policy is apart from the tree, and `group_settings` is merged into it.
- `variables(tenant_id, scope_kind, scope_id, name, value, updated_at)`: one table in place of `shard_variables`, `org_variables` and `group_variables`. For the shard, `tenant_id = ''` and `scope_kind = 'shard'`.
- `secrets(tenant_id, group_id, name, version, value_enc, protected, updated_at)`, `org_keys`, `vault_meta`: the same in meaning.
- `registries`, `deploy_profiles`, `org_storage`, `triggers`, `webhooks`, `audit_sinks`: the same in meaning.
- `org_retention`: the terms of an organisation (section 5.5).
- `execution_profiles`: only the columns that are read. `cluster_id` (written, never read), `node_selector`, `runtime_class`, `storage_class`, `network_class` and `trust_level` go until there is code for them.
- Access: `users`, `roles`, `role_permissions`, `role_bindings`, `api_tokens`, `teams`, `team_members`, `ldap_servers`, `ldap_group_map`, `oidc_providers`, `oidc_group_map`, `user_mfa`, `webauthn_credentials`, `vcs_identities`, `controller_credentials`.

### 5.2 The short-lived state of a login: in the memory of the core (decided by the owner, 2026-12-11)

`oidc_pending`, `webauthn_challenges` and `login_tickets` leave rqlite and live in the memory of the core, which is one replica. A restart of the core breaks only a login that is not finished, and the person logs in again. Every login costs three writes to Raft less.

**What does not change** [code]:
- The session of the UI is a token in `api_tokens` (`src/ui/app.nim`, a cookie with the token). It stays in rqlite and survives a restart.
- The limits on logins by name and by address are counted today from `audit_log` (`src/core/audit.nim`). With the chain of the audit (section 5.8) the counters move to the memory of the core, like the tickets.
- The ticket of the second step: 300 s and 5 tries (`src/core/mfa.nim`). A new ticket is given only after a right password, so a reset of the counter at a restart does not help guessing.
- The limit on the number of OIDC logins that are not finished (`maxPending`) is counted in memory as it was counted in the table.

**How.** One store for the process of the core: a table under one `Lock` with a limit of size and a term of life, cleaned once a minute. It holds only values without `ref`: the hash of a ticket or of a challenge is an array of 32 bytes, the name of a user and the `verifier` and `nonce` of OIDC are strings of a fixed length. That is how the project avoids the crashes of a `ref` or a string that passes between threads (`CLAUDE.md`, "Things that cost time"). Tests: a restart of the core in the middle of a login (the login breaks and goes again), the end of the term, the limit of size, a run under ThreadSanitizer.

### 5.3 The live state of runs (hot)

- **`runs`**: the immutable facts of a run and its result:
  - `id`, `tenant_id`, `group_id`, `trigger_id`, `parent_run_id`, `parent_key`, `actor_id`;
  - `bundle_digest`, `source_repository`, `source_commit`, `source_path`, `source_ref`, `source_base`, `params`, `api_version`, `trusted`;
  - `approval_required`, `approval_deadline`;
  - `state`, `fail_code`, `fail_message`, `created_at`, `finished_at`, `version`;
  - the totals of steps: `steps_total`, `steps_failed` (the list of runs in the UI does not read the archive);
  - the archive (section 5.5): `archived_at`, `archive_store`, `archive_key`, `archive_sha256`.
- **`run_live(run_id PK, tenant_id, profile_id, lease_owner, lease_attempt, lease_until, dirty, journal_seq, journal_tip, script_pending, status_sent)`.** A row exists only for a run that has not ended, and it is deleted in the same transaction that moves `runs.state` to a final state. The claim and the lease of a run touch only this row.
- **`run_journal(run_id, seq, call_key, kind, payload, result, hash, created_at)`**, `UNIQUE(run_id, call_key)`. A record is written as one batch with a compare-and-swap (section 6.2), without reading the whole journal.
- **`jobs(id, tenant_id, run_id, key, attempt, state, profile_id, version)`.**
- **`steps(id, tenant_id, run_id, job_id, ordinal, profile, image, command, opts, state, attempt, priority, not_before, created_at, finished_at, version)`.** The description of a step and its current state, without the fields of an attempt.
- **`step_attempts(run_id, ordinal, attempt, controller_id, pod_name, started_at, finished_at, exit_code, termination, pod_reason, pod_message, pod_diag, shim_last_event, shim_last_phase, log_index, line_count)`.** Every attempt is kept: a retry overwrites them now. The table replaces `log_streams` and the fields of an attempt in `steps`.
- **`step_queue(step_id PK, profile_id, priority, not_before)`, an option by measurement.** Only the steps that are ready to be claimed. Until it exists a claim works as now, by the index `steps (state, profile_id, priority)`. A claim is one batch: `DELETE FROM step_queue WHERE step_id = ?` and `UPDATE steps SET state = 'STARTING', version = version + 1 WHERE id = ? AND state = 'PENDING'`, and the result is read from `rows_affected`.
- `step_drains`, `run_locks`, `lock_waiters`, `run_approvals`, `run_holds`, `scope_holds`: the same in meaning, with a `tenant_id`; the atomic operations are in section 6.

The state of the shim (an option by measurement): `shim_json` and `shim_seen_at` are no longer written to Raft with each event. The core keeps it in memory and writes meaningful transitions to `step_attempts`: the start, the first output, the end, the loss. After a restart the core learns the current state from the next heartbeat of the shim (every 5 s [code: `src/shim/logclient.nim`]).

### 5.4 The bundle (PIP-001)

`bundles(digest PK, source, module_digests, runtime_version, api_version, size, created_at)`, where `digest` is the SHA-256 of the canonical form.
- `createRun` writes one batch: `INSERT OR IGNORE INTO bundles`, `INSERT INTO runs`, `INSERT INTO run_live`. Runs of the same script share one row of bundle.
- A script that is read later (`script_pending`, `ci.trigger`) gets its bundle when the script is read: `UPDATE runs SET bundle_digest = ? WHERE id = ? AND bundle_digest = ''`. The journal row `seq = -1` goes away, and the entry in `docs/compat.md` is closed.
- A bundle that no live or kept run refers to is deleted by a garbage collector.

**Size** [code and measurement, 2026-12-12]:
- The biggest real script in the repository is `.ci/pipeline.lua` of CiNim itself, 37 025 bytes (36 KiB). The others are a few KiB. `src/executor/bootstrap.lua` (104 KB) and `lua/stdlib/cicd.d.lua` (16 KB) belong to the platform and are not in a bundle.
- The limits in the code: a script from git is at most 1 MiB (`src/common/scriptsource.nim`), a script of a trigger is at most 256 KiB (`src/core/triggers.nim`).
- The digests of modules and plugins (64 characters each) and two versions are added to the text: hundreds of bytes.
- **Now** the script is copied into every run (the journal row `seq = -1`): at 2 000 runs a day and a script of 37 KiB that is 74 MB a day, about 0.5 GB in 7 days before the archive. The estimate of size in section 5.5 does not include these 0.5 GB; they come on top.
- **With a bundle by digest** the script is kept once for each change of its content, not for each run or commit: the digest is computed from the script and the modules, and the commit stays in `runs.source_commit`. The script of CiNim changes a few times a day, which is a few MB a month.
- A bundle lives while at least one row of `runs` refers to it (up to 90 days); then the collector deletes it. The archive of a run is self-contained: the text of the script is put into the object, so the run can be shown without the table.

**Decided by the owner on 2026-12-12: the bundle is in rqlite**, not in blobgate. It is small and deduplicated, `createRun` should not depend on the store being available, and a blob would be needed only for scripts of megabytes.

### 5.5 History: a mandatory archive after 7 days (decided by the owner, 2026-12-11)

**The rule.** 7 days after a run has ended (`archive_after_days`, 7 by default) its journal, its `steps` and its `step_attempts` are written as one compressed object into the store of the organisation: blobgate, the purpose `history` in `org_storage`. Then the rows are deleted from rqlite, and `runs.archived_at` is filled. The UI and the API read the archive when `archived_at` is filled. In rqlite there stays only the row of `runs` with the result, the totals of steps and the reference to the archive. Temporal archives the history of closed workflow executions to blob storage, S3 among them, in the same way [external].

**The order of the export.** Each step can be repeated, and a break at any point loses nothing:
1. The core reads the rows of the run (`linearizable`), checks the chain of the journal against the tip of the run (a run that does not check is not exported, the rows are the evidence), and writes the object `history/<tenant>/<run_id>/v<version>.jsonl.gz` into the store of the organisation. **The key belongs to one version of the run** (`runs.version`, which a retry changes), so an object is never written over with other content. The object holds the version of the format, the run, its bundle, the journal with its hashes, the jobs, the steps and the attempts, and an end line.
2. The core checks the object: it reads the size and the SHA-256 back from the store.
3. One write: `UPDATE runs SET archived_at = ?, archive_key = ?, archive_sha256 = ?, archive_store = ?, steps_total, steps_failed, journal_tip WHERE id = ? AND archived_at = 0 AND version = ? AND finished_at > 0 AND the state is final`. A retry changes `version`, so the retry and the publication exclude each other in the database: if the retry came first nothing is published and the object is deleted; if the pointer came first the retry is refused, and a trigger of `runs` (`runs_archived_stays_ended`) refuses to reopen an archived run whatever sent the request.
4. The rows of `run_journal`, `steps`, `step_attempts`, `jobs`, `step_drains` and `run_live` of a run with `archived_at` filled are deleted in batches of 500 rows, each statement conditional on the published pointer. If the process breaks, the next pass finishes (it looks at runs archived in the last 3 days that still have rows).

If the object is not written (the store is not available, the organisation has no store), the rows stay, the run is tried again at the next pass, and the core gives a metric and an alert "runs not exported more than 1 day after their term".

**Reading the archive** (built, stage 4: `GET /api/v1/runs/{id}` and the log of a step; `docs/archive.md`). The UI and the API take the object, check its SHA-256 and the chain of hashes of the journal against `runs.journal_tip`. An object that does not agree with the database is shown as damaged, not as the truth. This is a check of integrity that the rows in rqlite do not have now.

**What this changes.**
- **A retry of a run** (`:retry`, PIP-015). Steps can be retried only while their rows are in rqlite, that is for 7 days. A retry after the archive is a new run that refers to the old one (the open item 12 of `CLAUDE.md`: "a new run that refers to the old one").
- **Legal hold** (DAT-006). A run under a hold is exported in the same way, but its archive is not deleted while the hold stands.
- **The deletion of an organisation** deletes its archives with the other objects of the store.

**Terms (decided by the owner, 2026-12-11 and 2026-12-12).**
- `archive_after_days`: 7, the days after the end of a run when it is exported.
- `run_retention_days`: 90, how long the row of `runs` and its archive live.
- The values of the shard are settings of the core (`CINIM_ARCHIVE_AFTER_DAYS`, `CINIM_RUN_RETENTION_DAYS`) and are the upper limit.
- **An organisation may shorten** both terms, never lengthen them:
  - it is kept in `org_retention(tenant_id PK, archive_after_days, run_retention_days, updated_by, updated_at)`, 0 meaning the value of the shard;
  - a value above the value of the shard is refused with 400;
  - `archive_after_days` cannot be more than `run_retention_days`.
- **The change is a right of the organisation**, `retention.write`. It is written to the audit with the old and the new value; the route goes into `needOf` (`src/core/permissions.nim`).
- **A shorter term acts on the old runs too.** The next pass deletes all that is now older than the new term, and this cannot be undone. So the API says how many runs and archives will be deleted, and the UI asks to confirm.
- A run under a legal hold is not deleted whatever the term.

**Size at 2 000 runs a day** [estimate; about 0.5 KB a row, 20 steps and 40 journal records for a run]:
- in rqlite for 7 days: 14 000 runs, about 280 000 rows of steps and about 560 000 rows of the journal, together about 0.5 GB;
- the rows of `runs` for 90 days: about 90 MB;
- the database of the shard: less than 1 GB.

At the ceiling of NFR-006 the same rule gives about 20 GB for 7 days (700 000 runs, about 30 KB of rows each) [estimate]. There a term shorter than 7 days, or a measurement of its own, is needed.

### 5.6 Artifacts, caches, legal hold, logs under a hold

`artifacts`, `caches`, `held_logs`: the same in meaning, with a `tenant_id` and the terms that exist already (DAT-006, `artifactsweep`).

### 5.7 One outbox

`outbox(id, tenant_id, topic, key, payload, created_at, next_at, attempts, sent_at, last_error)`, `UNIQUE(topic, key)`.
- The topics: `webhook`, `pr_status`, `audit_export`, and later `sse`.
- The event is written **in the same transaction** as the transition of state, and is not found by a look at the table `runs`, as `syncWebhooks` does now [code: the head of `src/core/webhooks.nim`].
- The sender takes the rows by `(sent_at = 0, next_at)`. Rows that were sent are deleted after 7 days.

It is the transactional outbox with polling [external: microservices.io]. Delivery is "at least once": the receiver tells a repeat by `X-CiNim-Delivery`.

The change data capture of rqlite 9 and later [external] can hand the changes of tables to a webhook from the leader. It is not advised as the main path: the event is born in the application, not in a row of a table, and CiNim would depend on a feature of rqlite. It is worth a note for a future stream in the UI.

### 5.8 The audit with a chain of hashes (decided by the owner, 2026-12-12)

The chain is needed. The requirements are in the specification already (AUD-001 to AUD-006); here they are brought to the database.

**Tables.**
- `audit_events(seq PK, at, tenant_id, actor, action, resource, before, after, ip, prev_hash, hash)`. `hash` is the SHA-256 of `prev_hash`, `seq` and the canonical JSON of the other fields, as for the journal of a run (AUD-002, SEC-008). The values of secrets do not go into a record (SEC-005).
- `audit_anchors(chain, from_seq, to_seq, head_hash, at, exported_at)`: an anchor every 1 000 events or 10 s (AUD-003). A copy of the anchor goes to a store with object lock, when one is set up (WORM).
- This table replaces `audit_log`. The present `audit_log` also counts wrong passwords for the limit on logins [code: `src/core/audit.nim`]; a chain with one writer and a hash for each record does not suit that (every failed login would pass through the lock of the chain). So **the counters of the limit on logins move to the memory of the core**, as the state of a login (section 5.2): the core is one replica, a restart resets the counters, as it resets the tickets of the second step. The event "login refused" is still written to the audit, but as an event, not as a counter. **Confirmed by the owner on 2026-12-12.**

**Writing.**
- One writer: the core (one replica) keeps `seq` and `head` in memory and gives them under a lock (AUD-003). Protection from a second core: `seq` is the primary key, and `core_epoch` is in the condition of the batch (section 6.7).
- Events are collected in a queue and written as one batch every 20 to 50 ms, so the price of one write to Raft is shared by the whole batch.
- At the start the core reads the last record and compares its `hash` and `seq` with the last anchor. A difference is the alert `audit_chain_broken`, and writing does not begin (AUD-005).
- **An audit that is not available (decided by the owner, 2026-12-12).**
  - **The mode `rqlite`:** no rule of its own is needed. If the database is not available, an operation that changes something cannot be written itself, and the refusal comes by itself. A rule `deny` adds nothing here.
  - **An external audit** (`audit_store = victorialogs`, AUD-005): operations that change something (rights, roles, secrets, approvals, deletions) are refused with the code `audit_unavailable` while the audit circuit is not available (`audit.on_unavailable = deny`, the default). Reads, steps and the creation of runs go on. Whether the event is written before or after the operation is a detail of stage 3; for now the second, as today, with a check that the circuit is available before the operation.
  - **What stays not atomic.** The change and its audit event are written by two requests, as today: if the core breaks between them, the event is lost. The only way to close this is to write the event in one batch with the change, but there are about a hundred calls that write an audit record in the core (by `grep` of `.record(`), and every function that changes something would have to be changed. It is not in schema v1; if it is needed for the mode `rqlite`, it is done later, one function at a time, with no change of the tables.

**Term and check.**
- Keeping: 90 days in rqlite (the same as today). Events older than the term are deleted in batches, but only when an anchor covers them and the anchor is exported (WORM or SIEM, D-97). The check of the chain begins with the anchor before the oldest record that is kept, so deleting the tail does not break it.
- Check: every `verify_interval` the chain between anchors is computed again and compared with the anchors; a gap in `seq` or another hash raises `audit_chain_broken` and is shown on the Audit screen (`GET /api/v1/audit-chain`).
- The export to syslog and HTTP (D-97, `src/core/auditexport.nim`) reads events by `seq`: the cursor `audit_sinks.cursor` is built so already.

**Volume** [estimate]: events are logins, changes of rights, secrets and settings, approvals; on a small installation tens to hundreds a day; at 0.5 KB and 90 days that is a few MB. The load on Raft is negligible.

**The mode `audit_store = victorialogs`** (AUD-001, for big installations) stays as in the specification: only the anchors are in rqlite. This document describes the mode `rqlite`, the default.

### 5.9 What is deleted from the schema

`leases`, `job_controllers`, `log_streams` (it becomes `step_attempts`), `group_settings` (into `group_policy`), the three tables of variables (into `variables`), `runs.bundle_id`, the unused columns of `execution_profiles`, `organizations.settings`, `organizations.plan`. From section 8.2 of the specification, the tables that do not exist are removed or given a term: `environments`, `deployments`, `credentials`, `log_nodes`, `run_storage`, `backups`, `backup_policies` (rqlite makes the backup itself, section 9).

### 5.10 The tables of schema v1 and of the steps after it: owner, class and term

A test (`tests/unit/tschemav1.nim`) fails when a table of `src/core/schemav1.nim` or of a step after it (`src/core/schemav2.nim`, the writer epoch; `src/core/schemav3.nim`, the guard of the journal) has no row here, or a row names a table that is not there. The owner is the module that writes the table (a module marked *stage N* does not exist yet). The class says how the table is kept: *configuration* and *access* with no term; *live* only while what it describes lives; *history* by the terms of 5.5; *content* by the terms that exist (DAT-006, `artifactsweep`); *hold* until it is released; *bundle*, *outbox* and *audit* as 5.4, 5.7 and 5.8 say. `schema_migrations` is made by `migrate` before any step and is not in this list.

| Table | Owner | Class | Term |
|:---|:---|:---|:---|
| `api_tokens` | core/apiauth.nim | access | an expired or revoked token is deleted after 30 days (stage 4) |
| `artifacts` | core/objectstore.nim, core/artifactsweep.nim | content | by the retention of the organisation (`artifact_retention_days`), and not under a hold |
| `audit_anchors` | core/audit.nim | audit | 90 days, with the events they cover |
| `restore_drills` | core/restoredrill.nim | state | 90 days (the drill deletes the older rows) |
| `core_epoch` | core/coreepoch.nim | state | kept: one row, which each core that starts raises by one (6.7; migration 2) |
| `epoch_fence` | core/schemav2.nim, common/rqlite.nim | state | no row ever stays: the trigger refuses or ignores each insert (6.7; migration 2) |
| `journal_guard` | core/schemav3.nim, core/journaldb.nim | state | no row ever stays: the trigger refuses or ignores each insert (6.2; migration 3) |
| `audit_events` | core/audit.nim | audit | 90 days, and only what an exported anchor covers (5.8) |
| `audit_sinks` | core/auditexport.nim | configuration | kept |
| `bundles` | core/bundles.nim (stage 3) | bundle | deleted by a collector when no run refers to it |
| `caches` | core/cachestore.nim | content | by the retention and the quota of the group, the organisation and the shard |
| `controller_credentials` | core/schema.nim, core/orgprovision.nim | access | kept; deleted with its namespace |
| `deploy_profiles` | core/deployprofiles.nim | configuration | kept |
| `execution_profiles` | core/schema.nim, core/orgprovision.nim | configuration | kept |
| `group_policy` | core/projectpolicy.nim, core/groups.nim, core/cachestore.nim | configuration | kept |
| `groups` | core/groups.nim | configuration | kept |
| `held_logs` | core/heldlogs.nim | hold | until the hold is released |
| `jobs` | core/scheduler.nim | history | archived with the run, then deleted |
| `ldap_group_map` | core/ldapauth.nim | access | kept |
| `ldap_servers` | core/ldapauth.nim | access | kept |
| `lock_waiters` | core/joblocks.nim | live | deleted when the waiter takes the lock or the run ends |
| `oidc_group_map` | core/oidc.nim | access | kept |
| `oidc_providers` | core/oidc.nim | access | kept |
| `org_keys` | core/secretvault.nim | configuration | kept |
| `org_retention` | core/retention (stage 4) | configuration | kept |
| `org_storage` | core/objectstore.nim | configuration | kept |
| `organizations` | core/schema.nim (organizations) | configuration | kept; deleted with the organisation (not built) |
| `outbox` | core/outbox.nim (stage 3) | outbox | a sent event is deleted after 7 days |
| `registries` | core/registries.nim | configuration | kept |
| `role_bindings` | core/apiauth.nim, core/teams.nim, core/accesscode.nim | access | kept; a binding with `expires_at` is deleted by its term |
| `role_permissions` | core/apiauth.nim | access | kept |
| `roles` | core/apiauth.nim | access | kept |
| `run_approvals` | core/approvals.nim | history | archived with the run, then deleted |
| `run_holds` | core/holds.nim | hold | until the hold is released |
| `run_journal` | core/journaldb.nim | history | archived 7 days after the end of the run, then deleted |
| `run_live` | core/scheduler.nim | live | deleted in the batch that ends the run |
| `run_locks` | core/joblocks.nim | live | deleted when the lock is released or the run ends |
| `runs` | core/scheduler.nim, core/runlist.nim | history | the row is kept 90 days (`run_retention_days`); its journal, steps and attempts go to the archive after 7 days |
| `scope_holds` | core/holds.nim | hold | until the hold is released |
| `secrets` | core/stepsecrets.nim, core/secretvault.nim | configuration | kept |
| `step_attempts` | core/scheduler.nim, core/shimrecord.nim | history | archived with the run, then deleted |
| `step_drains` | core/drains.nim | live | deleted when the run's volume is released |
| `steps` | core/scheduler.nim | history | archived with the run, then deleted |
| `team_members` | core/teams.nim, core/ldapauth.nim | access | kept |
| `teams` | core/teams.nim | access | kept |
| `triggers` | core/triggers.nim | configuration | kept |
| `user_mfa` | core/mfa.nim | access | kept |
| `users` | core/apiauth.nim, core/ldapauth.nim | access | kept |
| `variables` | core/orgvars.nim, core/groups.nim | configuration | kept |
| `vault_meta` | core/secretvault.nim | configuration | kept |
| `vcs_identities` | core/vcsapprove.nim | access | kept |
| `webauthn_credentials` | core/mfa.nim | access | kept |
| `webhooks` | core/webhooks.nim | configuration | kept |

**What the DDL changed against the lists above, found while writing it** (each is a column or a rule that the old code reads, which sections 5.1 and 5.3 did not name):
- `runs` keeps `profile_id` and `storage_released` (the polls of the controllers ask for runs that ended and whose volume is not released, after `run_live` is gone), `verified` (`ci.verified()`, D-112), `updated_at` and `journal_tip` (the tip of the chain when the run ended: what the archive is checked against, 5.5).
- `run_journal` keeps `fingerprint` (the replay compares it) and has a `tenant_id`; its `UNIQUE (run_id, call_key)` is a partial index, `WHERE call_key != ''`, because some records have no key. The row `seq = -1` is gone.
- `steps` keeps `type`, `wait_reason`, `claimed_at` and `retries`, which are read now. The fields of an attempt (`controller_id`, `pod_name`, `exit_code`, `termination`, `pod_*`, `started_at`) and the state of the shim are in `step_attempts`; the columns `shim_n`, `shim_json`, `shim_seen_at` and `shim_source` are not in v1, and stage 3 (the state of the shim in memory, 5.3) decides what `shimrecord.nim` does without them.
- `audit_events` has `outcome` and `detail`, which the old `audit_log` had and the audit screens show.
- A binding of a role, a token, a team member, an approval, a lock and every other row of an organisation has a `tenant_id`, for the deletion of an organisation and its move (principle 7); `role_bindings.tenant_id` and `api_tokens.tenant_id` are `''` for the shard's.
- The tables of the shard itself have none: `organizations` (its `id` is the tenant), `users`, `roles`, `role_permissions`, `vault_meta`, `audit_sinks`, `user_mfa`, `webauthn_credentials`, `bundles`, `audit_anchors`, `restore_drills`, `core_epoch`, `epoch_fence` and `journal_guard`; `tests/unit/tschemav1.nim` names them.
- The flags are `INTEGER` with a `CHECK (x IN (0, 1))`; `json_valid` is checked on `bundles.module_digests` and `outbox.payload` only, where the content is surely JSON.
- **The core runs this schema since stage 3 (branch `schema-v1-cutover`).** The old tables had the same names with other columns, so the code moved all at once, not table by table: `migrate(c)` of `core/schema.nim` runs `migrationsV1`, and a database of the old schema is refused at the start (`SchemaError`: the step 1 on it is not the one that ran); the old database is not migrated, the TESTING cluster moves as section 12.1 says.

## 6. Writes: how each becomes one request

### 6.1 Creating a run

One batch: `INSERT OR IGNORE INTO bundles`, `INSERT INTO runs`, `INSERT INTO run_live`, `INSERT INTO outbox` (`run.created`). The core gives the id of the run before the request. If the answer is lost, the core reads `runs` by this id (`linearizable`).

### 6.2 Writing the journal

The core keeps `journal_seq` and `journal_tip` of every live run in memory: it is the one writing process. A record is one batch:
- `INSERT INTO run_journal (run_id, seq, call_key, ..., hash) VALUES (?, ?, ?, ..., ?)`;
- `UPDATE run_live SET journal_seq = ?, journal_tip = ? WHERE run_id = ? AND journal_seq = ?`;
- the side effect of the call (`alongside`, as now).

A duplicate call key that raises a constraint error rolls back a transactional batch. An UPDATE that matches zero rows succeeds in SQL. The sequence above therefore needs the transaction guard described in section 12.2 before it is safe to retry. The whole journal is read only by the check of the chain and when the journal is given to the executor at a lease.

**Built (step M3, branch `m3-journal-cas`, 2026-12-19; migration 3 in `src/core/schemav3.nim`, `src/core/journaldb.nim`).**
- **The guard.** A record is one transaction: `INSERT INTO journal_guard (run_id, seq, tip)`, then the side effect of the call (`alongside`), the record, and `UPDATE run_live SET journal_tip, journal_seq`. The trigger of `journal_guard` refuses the insert, and the whole batch with it, unless the row of the run in `run_live` holds that `journal_seq` and that tip; a run that has no row there (it has ended) is refused too; it leaves no row behind (the same device as the fence of the writer epoch, 6.7). The words of the error are `journalStaleMessage`.
- **The copy in memory.** The position and the tip of a live run are kept in the core in fixed-size slots (2048; a full table takes the place of the oldest run), under the one lock of the journal. A record costs **one call**; the first record of a run, two (the position is read, not the journal: `appendRow` used to read every row of the run, with a query for the key of the call before it). A refusal of the guard drops the copy and reads the position again, once; an answer that may have been lost (an error of the transport, a 500) drops it too, and the call made again finds its record by the key: its unique index refuses the batch, `appendRow` says `false`, and the side effect was done once.
- **What `appendRow` says:** `true` the record is written; `false` it was not written because the call has its record already, or the run is not live. Everything else is raised.
- **The writer epoch** (6.7) is not repeated here: it fences every write of the core, this one included.

### 6.3 Claiming a step

With the option `step_queue` (section 5.3) the table holds only the steps that are ready. Without it a claim is the same compare-and-swap on `steps.version` as now. The core picks candidates from memory or by a `weak` query and claims each with one batch and a check of `rows_affected`. There is one core, so a race is possible only between its threads, and the compare-and-swap on `version` settles it.

### 6.4 The lease of a run by a conductor

It works only with `run_live`: `UPDATE run_live SET lease_owner = ?, lease_attempt = lease_attempt + 1, lease_until = ? WHERE run_id = ? AND (lease_until < ? OR lease_owner = ?)`. Renewing a lease is the same compare-and-swap.

### 6.5 Locks of jobs

As built in `src/core/joblocks.nim` (pull request 9), with no change of the protocol of the journal.
- **The depth of a hold** is the number of `lock` records minus the number of `unlock` records of this name in the journal of the run. It is written as that number (`UPDATE run_locks SET depth = <the number from the journal>`), so a repeat of a call, a lost answer or a request applied twice change nothing.
- **The journal record** (`lock` or `unlock`) goes first; an error of rqlite counts as success when the record is in the journal already.
- **Taking a free lock** has two steps: take the row of `run_locks` (`INSERT OR IGNORE`) and write `lock` to the journal. A claim that was cut short is healed by a repeat of the call (the row is there, the record is not), and the hand-over of the queue is finished by the pass `settle`.
- The subquery on the journal goes by the prefix of the key `(run_id, ...)` and only for runs that take a lock.

**What is not here, and why.** Another variant was considered and refused: change the depth by one in the same batch as the journal record, and take a lock with one batch with a condition in SQL. It does not suit taking a lock: the hash of a journal record is computed in Nim from its content, including the result, and the result ("taken" or "queued") would be decided inside the SQL, that is after the hash is already needed. It would need a change of the protocol of the journal and of the executor. For nested `lock` and `unlock` it would only make the SQL simpler.

### 6.6 Approvals, recovery codes of MFA, the firing of a schedule

**Built in stage 11** (`src/core/scheduler.nim`, `src/core/mfa.nim`, `src/core/triggers.nim`). The rule of all three: the claim and what it is for are one transaction, so that no crash and no lost answer leaves one without the other; and an error of rqlite that may have been applied (`RqError`/`RqTransportError` with `outcome == roUnknown`, `ambiguous` in `common/rqlite.nim`) is settled by reading the row that the call was to write, not by asking the caller to try again blind.

- **An approval** (`answerApproval`). One batch in one transaction: `INSERT OR IGNORE INTO run_approvals ... WHERE the run is WAITING`, then `UPDATE runs SET state = 'ABORTED' ... WHERE state = 'WAITING' AND EXISTS (a rejection)`, then `UPDATE runs SET state = 'QUEUED' ... WHERE state = 'WAITING' AND (SELECT count(*) ... 'approve') >= approval_required`. The move of the run is decided by the rows inside the batch, so the last approval always moves it (it used to be a call of its own: a core that stopped, or an answer that was lost, left a run that waited for ever with all its approvals). The outcome is told by reading the run's state and the person's own row afterwards: no row of theirs is "not waiting" (the run moved on first), a row with the other decision is "already answered" (the first answer stands), a row with the asked decision and a run still waiting is "given" or, when the insert is known to have changed nothing, "already answered". A repeat after the run has moved is "not waiting" with the true state.
- **A recovery code of MFA.** The schema v1 that is built keeps the hashes in `user_mfa.recovery`, not in a table of their own (`user_mfa_recovery` with `used_by_ticket` of the first text of this section was not built: it would be migration 2 and a move of the rows). Spending a code is still the compare-and-swap of the whole list (`WHERE recovery = <the list read>`), and so is the move of the counter of a code of the app. **An error that may have been applied is settled by reading the row: if it holds exactly the list (or the counter) this call wrote, the call was applied and the person is let in.** The one gap that remains: two logins with the same code, both of whose answers are lost, can both be let in (a ticket of the login in the table would close it; the code is the person's own and it is two lost answers at the same moment). The first confirmation of the app is `UPDATE ... WHERE enabled = 0` and settled the same way, so the person is given the codes that were written; a second one at the same time makes no other codes. **The first key** (`finishKey`) writes the key and the codes as one transaction: the codes only for a key that was new (`changes() > 0` of the insert before) and only for a person who has none; the person is given the ones written, and after an error that may have been applied the list is read and compared with the hashes of this call (it was: the codes are shown; it was not: the person had codes already).
- **A schedule** (`fireSchedules`, `fire`, `createRun` with a `ScheduleClaim`). The claim of the minute is the first statement of the transaction that makes the run: `UPDATE triggers SET last_fired_at = <the minute>, last_run_id = <the new id>, last_result = ... WHERE id = ? AND last_fired_at = <the value read>`, and the run, its live row and nothing else are written `WHERE EXISTS (the trigger's last_run_id is this id)`, so they are there where the claim was made and are not where it was not (the answer of `createRun` is then empty, `fire` says `claimed_by_another`). The script is read before the batch, as it was. A firing that comes to no run (the organisation is switched off, the script cannot be read, the queue is full) moves the clock on its own, by the same value, so that it may be made again. A manual start of a schedule claims nothing and moves no clock. An error that may have been applied needs no settling: the next look reads the clock, which has moved if the claim was made (and then the run is there too) and has not if it was not. `fireSchedules` catches an error of rqlite for each trigger, so that one that fails does not stop the others and the rest of the loop.

### 6.7 One core is one writer: protection

`core_epoch(id = 1, epoch, holder, started_at)`. At the start the core does `UPDATE core_epoch SET epoch = epoch + 1, holder = ? ... RETURNING epoch` (one statement, so two cores that start together get two numbers) and remembers the new value. A core that thinks it is alive after a new one has appeared (a pause of the process, a split of the network, a rolling update) is refused and exits. This is a fencing token [external: the same idea as the Lease of Kubernetes].

**Built (step M2, branch `m2-core-epoch`, 2026-12-19; migration 2 in `src/core/schemav2.nim`, `src/core/coreepoch.nim`, the client in `src/common/rqlite.nim`).** The owner's frame: Kubernetes runs one core and kills it when its health check fails, so this is a safeguard for the moment two cores overlap, not an election: the new core takes the epoch over and nothing waits for the old one.
- **Every write of the core is fenced, not only the three named at first.** A client that has an epoch (its own, or the process's: `setProcessEpoch`, set once in `main`) sends each batch with `INSERT INTO epoch_fence (epoch) VALUES (?)` in front of it, **as one transaction whatever the caller asked** (a batch that fails half way raised an error to its caller anyway). The trigger `epoch_fence_check` raises `fenced: another core holds the epoch` unless the epoch is the one `core_epoch` holds, and the whole transaction goes with it; when it is the holder, the trigger ignores the insert, so the table is always empty and the fence adds no row to the Raft log (a batch is one entry, as before; it is one statement more). The answer the caller gets has only the results of its own statements.
- **The core that was replaced learns it in two ways:** its next write is refused (`RqFencedError`, after the hook `setFencedHook` ended the process: `core: FATAL: another core holds the writer epoch`, exit 1, `_exit`), and the watchdog asks `epochIsCurrent` every beat, so a core that writes seldom does not live on. Kubernetes starts a core again, which takes the epoch over.
- **Not fenced:** reads (a fenced core may read until it ends), and the processes that are not the core's writer: `/core admin-password-reset`, `/core rekey`, the restore drill and the tools have no epoch and write as they did.
- **A migration is not a fence:** the old core, started next to a new one that ran migration 2, refuses to start ("schema 2 is newer than this build"), which is what `migrate` is for.

### 6.8 The client `RqClient`

- **Levels.** `query(..., level)` has the level as a required argument. Separate functions `readForDecision` (`linearizable`) and `readForView` (`weak`) make the choice visible.
- **Retries.** A read may be repeated always. A write is repeated only when it certainly was not applied: a refused connection or a 503 `leader not found` [code of rqlite 10.9.1: `http/service.go`]. The budget is about 10 s, which is enough for an election (1.5 to 3.6 s in our tests). A timeout and a break after the request was sent go to the caller as `RqAmbiguous`, and the caller finds out what came of it by the key of the operation.
- **Grouping (an option by measurement).** Modules that write many small things (transitions of steps, `step_attempts`) put the operations into a buffer of the thread and send them as one batch every 20 to 50 ms. This is the advice of rqlite, "more statements in one request" [external]. The caller gets the answer after the batch is committed. The queued writes of rqlite are not used: they are acknowledged before the commit [external].
- **Metrics.** The duration of a request, the number of statements in a batch, repeats by reason, ambiguous outcomes.

**Built (stage 1).** `src/common/rqlite.nim`:
- `query(..., level)` takes a `ReadLevel` (`rlNone`, `rlWeak`, `rlLinearizable`; there is no `strong`) and the default is `rlLinearizable`; `readForDecision` and `readForView` name the two uses. A repository test refuses `"strong"` in `src/`.
- A failed call raises `RqError` (rqlite answered with an error: as before) or `RqTransportError` (no answer: the connection, the time), and both carry `outcome`: `roNotApplied` (no connection, or rqlite said it has no leader or is not ready), `roUnknown` (a timeout, a connection lost after the request went out, an error of rqlite's own) or `roRefused` (HTTP 4xx, an error of a statement). `RqAmbiguous` of the text above is `outcome == roUnknown`.
- A read is sent again after any failure but a refusal; a write only after `roNotApplied`; the pause grows from 100 ms to 1 s and the budget is `retryBudgetMs`, 10 s by default (`newRq(url, retryBudgetMs = ...)`; 0 for none). The error that is raised in the end says how many tries there were. `retry = false` on a call is for a probe (the readiness of the core, the watchdog), which says what is now.
- `rqStats()` counts the calls, the repeats, the outcomes and the calls given up with the budget spent for the whole process. **Not built:** the metrics are not on the `/metrics` page yet; the grouping of writes into batches.
- **A cost to know:** while rqlite is down every call waits for its budget (10 s) before it fails, where it failed at once before. A loop of many calls is slowed by that many times 10 s; a shared breaker, which would fail the calls that follow one that was given up, is a later option. The probes do not wait.
- **Not changed:** `RqError` is still what the handlers catch. Several of them (`addOrganization` in the API, the opening of a log stream, the insert of a job) take any `RqError` for "already there"; a refusal that is not a duplicate is read the same way. Narrowing them to a duplicate is a later change.

## 7. Migrations

- **Record.** `schema_migrations(version PK, name, checksum, applied_at)`. A migration is a numbered constant (`Migration` in `src/core/schema.nim`; the steps of schema v1 are in `src/core/schemav1.nim`); each is one batch with `?transaction`, together with a row in `schema_migrations`.
- **Start.** The core migrates at its start (it is one), before it takes requests. A core that sees a newer version in the database does not start (`core: FATAL: schema N is newer than this build`).
- **A step of a migration survives a repeat.** If the answer to a step is lost (any version of rqlite) or the step is applied twice (rqlite 10.0.0 to 10.6.6), the second time it must not fail. It happened to blobgate: the start of its program failed with `duplicate column name` because a node of rqlite applied an `ALTER TABLE` twice; blobgate 0.17.1 (2026-12-11) goes on when the column is there [release notes of blobgate 0.17.1]. Two rules follow:
  - `ALTER TABLE ADD COLUMN` and `CREATE ...` are done only after a check against `sqlite_schema` or `pragma_table_info`, in the same batch as the row in `schema_migrations`, and the row of the version is written with `INSERT OR IGNORE`;
  - the test of a migration applies each step twice in a row (the relay modes `rmTwice` and `rmLostAnswer` of `tests/support/rqrelay.nim`) and compares the schema with the reference.
- **The base version.** v1 is the new schema of section 5. The old database is not migrated (backward compatibility is not needed); the move is in section 12.1.
- **After v1** changes go as expand and contract (NFR-010): first a new column or table, and the code writes to both; one release later the old one is removed. A hard change of a table is the 12 steps of SQLite (`CREATE new`, `INSERT ... SELECT`, `DROP`, `ALTER ... RENAME`) inside one batch.
- **Built (stage 1).** `migrate` of `src/core/schema.nim` takes a list of `Migration` (a version, a name, statements that are safe to run again, and `addColumns` for `ALTER TABLE ... ADD COLUMN`, which looks at the table first and forgives a `duplicate column name` when the column is there). It keeps `schema_migrations` (version, name, checksum, time), refuses with `SchemaError` a database that holds a newer version or a step whose checksum differs, and writes the version in the same batch as the statements. The one step now is the baseline: the schema of 2026-12-12 as it is (the old `ddl`), whose checksum `tests/unit/tmigrations.nim` pins, so a change of the old text fails there and is made as a new step. Schema v1 of section 5 is `src/core/schemav1.nim` (stage 2, section 5.10); the core runs it since stage 3 (`migrate(c)` gives `migrationsV1`).
- **Tests.**
  - The schema of a fresh database equals the schema made by all the migrations from v1, by `sqlite_schema`.
  - Every table is `STRICT`, has a `tenant_id` (except the tables of the shard), has its time in `INTEGER`, and has a row in this document.
  - No migration is changed after it was released: the checksum is checked.

Temporal does so: a base `schema.sql` and migrations by version [external]. The migrations of Woodpecker run by themselves and can be long on big tables of logs [external]. The tables here are bounded by terms, so this will not happen.

## 8. rqlite and Raft: known problems and what is done

| Problem | Source | What is done |
|:---|:---|:---|
| A strong read is a write to the Raft log | [external: rqlite documentation] | `linearizable` for decisions, `weak` for display (section 6.8) |
| Linearizable reads are not reliable with read-only replicas (a fault of HashiCorp Raft) | [external: the rqlite 8.32 post] | no read-only replicas |
| All writes go through one leader, writes do not scale out | [external: rqlite FAQ] | fewer operations (section 3), batches; growth is new shards (D-02) |
| A snapshot blocks writes; the size of the database makes a snapshot and a restart longer | [external: performance guide; rqlite 8.0 and 9.0] | a small database (archive, terms, section 5.5); the flags `-raft-snap`, `-raft-snap-int`, `-raft-snap-wal-size`; a metric of the duration of a snapshot |
| A write forwarded to the leader sent again by rqlite (applied twice) in 10.0.0 to 10.6.6 | rqlite/rqlite#3000 | rqlite 10.9.1 or later; the tests on the same version as production (one Renovate group) |
| A lost answer after the write was applied, in any version | code of rqlite 10.9.1, `cluster/client.go` | a key of the operation and a read by the key (section 6) |
| An election of 1.5 to 3.6 s when the leader is lost | our tests `trqleader` | repeat what certainly was not applied (section 6.8); hand over the leadership before a planned stop (section 9) |
| Queued writes are acknowledged before the commit | [external: rqlite documentation] | not used |
| Non-deterministic functions of SQL | [external: rqlite 10.9.0] | forbidden by principle 9, checked by a test of the repository |
| Lack of memory can end rqlite | [external: performance guide] | a memory limit with room for a snapshot and a VACUUM (1 GiB now; to be checked on a database of 5 GB) |
| blobgate shares the Raft log and the file of the database with the core | [code: the chart `cinim-storage`] | removed: separate rqlite clusters (section 10) |

## 9. Operation

- **Version. Built (stage 5, branch `operations-rqlite`, 2026-12-14).** The chart of rqlite (2.0.0, the newest there is, `appVersion: 9.1.3`) is given the image **10.9.1 by digest** (`rqlite.image.tag` in `cinim-shard/values.yaml`, the digest of the tests' image; a `# renovate:` comment moves it in the same group as the tests, and `tests/unit/trepository.nim` fails when the chart, `tools/test/run.sh` and `tools/image/Dockerfile.test` name different versions, or a version below 10.7.0). Checked: the flags the subchart passes (`-disco-mode`, `-disco-config`, `-bootstrap-expect`, `-join-interval`, `-join-attempts`, `-raft-shutdown-stepdown`, `-fk`) are all in `rqlited -h` of 10.9.1. **Not run:** the chart with 10.9.1 in a cluster.
- **Backup. Built (stage 5, part 3, branch `rqlite-backup`, 2026-12-14); the text below is the design it was built from, and what was found while building it comes first.**
  - **What the chart does.** The rqlite chart already knows `config.backup` (`autoBackup`, `autoRestore`, `storage`), so the backup is configured in `rqlite.config.backup` of `cinim-shard/values.yaml`, not in a block of our own: the default is the S3 door of the storage service (`http://cinim-storage:18093`, the bucket `garage-main`: the name of a store of the service, the path `rqlite/db.sqlite.gz`), every 5 minutes, and a node that starts with no data restores the newest backup (`autoRestore`, `continueOnFailure: true` so a first start with no backup goes on). Any other S3 is the same block with another endpoint, region, bucket and `forcePathStyle`; the target `gcs` is not built (the subchart writes only the S3 fields); `off` is `autoBackup.enabled: false` **with `backup.acknowledgeNoBackup: true`**, else the chart refuses to render. The keys are never in the values: they are `$NAME` in the file, which rqlite reads from the environment, and `rqlite.extraEnv` fills it from a Secret (`cinim-rqlite-backup`); the chart refuses a literal key. `cinim-storage` opens the door (`blobgate.config.s3Port: 18093`) to the nodes of the shard's rqlite and to the Pod of the drill only (`networkPolicy.s3From`).
  - **The Secret is made once, by hand** (`docs/deployment.md`, "The backup of rqlite"): `accessKeyId` is the tenant of the shard (`001`) and `secretAccessKey` is what `blobgate s3-key 001 <secret of the shard>` prints. A Job that makes it is not built (the image of blobgate has no shell or `kubectl`, and the chart would need the right to write Secrets).
  - **Found, 2026-12-14** (rqlite 10.9.1, blobgate 0.18.0, a store that is a directory; `tests/integration/tbackupdoor.nim` keeps it): the endpoint must carry its scheme (`http://...`; without it rqlite speaks https to the door and every upload fails with a transport error); an upload reaches the store as one object; **three empty nodes that start with `-auto-restore` and `-bootstrap-expect=3` come up with the rows, and only the node that becomes the leader restores** (the others log `different node became leader, not performing auto-restore` and take it from the cluster), so the setting is safe on every node and is what recovers a cluster whose volumes were lost; with `continue_on_failure: false` a node with no backup does not come up (this is what the drill wants), with `true` it does. The upload is skipped when nothing changed, so a counter of uploads is not an age of the backup (hence the marker of the drill).
  - **Where the backup lives.** The default bucket is the Garage of the same release: the backup is then on the same volume as the artifacts, and a loss of that volume loses both. Register a store of its own (an external S3 in another failure domain: `stores.external` of `cinim-storage`) and point `bucket` at its name; that is the recommended production setting. **Not run:** a store that is an S3 of a cloud, the door over TLS, a backup of a database of gigabytes (the upload of a big database is one object read whole, and a part of a multipart upload is at most 8 MiB).
  - **The restore drill. Built** (`core/restoredrill.nim`, `templates/restore-drill.yaml`, below).
- **Backup, the design** (BKP-005, NFR-007). A backup is needed exactly when the database of the shard is gone (all nodes lost; on a small installation the only node, NFR-012). So its copy must be readable without this database. The ways, seen from that side:
  - **(a) `-auto-backup` of rqlite of CiNim into the S3 door of blobgate (the default).** blobgate gives an S3 interface whatever the backend of the store is (`BLOBGATE_S3_PORT`; the access key is the name of a tenant, the bucket is the name of a store, path-style addresses, parts of at most 8 MiB) [documentation of blobgate, page s3.md]. For rqlite it is a plain S3 with `endpoint` and `force_path_style`, and the backend behind the door can change without a change of the settings of the backup. blobgate keeps the list of its stores in its own database, not in the database of CiNim, so the loss of the database of CiNim does not hide the backup. While the database was shared this was impossible: the loss of the one database took the list of stores with it.
  - **(b) `-auto-backup` of rqlite straight into the S3 of the backend** (a bucket of Garage from the chart `cinim-storage`). The metadata of Garage lives in Garage, not in rqlite, so restoring after a total loss works. Only the leader makes the backup, and only when something changed; NFR-007 requires an RPO of at most 5 min, measured from the latest recoverable state (section 12.2). The cost: the backup is tied to a backend and not to the door of blobgate.
  - **Decided by the owner on 2026-12-12: the backup is configurable, and by default it goes to blobgate** (variant (a)). The settings in the chart `cinim-shard`:
    - `rqlite.backup.target`: `blobgate` (the default), `s3` (any S3 by `endpoint`, `region`, `bucket`, `path`; this is variant (b) and an outside S3) or `gcs` [external: rqlite 10.7.0 can write to S3 and to Google Cloud Storage]. The value `off` is allowed only together with `rqlite.backup.acknowledgeNoBackup: true`: on one node (NFR-012) the backup is the only copy of the database and of the master secret.
    - `rqlite.backup.interval`: 5 minutes by default, subject to the recovery measurements in section 12.2.
    - The access keys come from a Secret; in the settings file of rqlite they are put in from the environment (`$NAME`) [external: the rqlite documentation on backup], and `values.yaml` does not hold them.
    - rqlite has one target of backup at a time. It does not give two targets at once (for example blobgate and an outside S3); a second copy needs a mechanism of its own, which this document does not cover.
    - **The dependency with the default value.** The backups of CiNim are kept in a service that blobgate answers for. They can be read while blobgate is alive and knows its store. The backup of the database of blobgate itself is a matter of its project.
    - **What the chart does for the value `blobgate`:** `cinim-storage` registers the store `rqlite-state` and a tenant for the backup (the name of the tenant is the access key; the secret key is made from the secret of the tenant by the command `blobgate s3-key`, and a registering Job puts it into a Secret of the core of the shard). How to arrange this without secrets in the values is a task of stage 5.
  - The `-auto-backup` of rqlite into S3 works with no known problems (the owner, 2026-12-12). This was not checked here. The check of restoring (below) reads the backup as a real restorer does, and works with any target.
  - On one node (NFR-012) the backup is the only copy of the database and of the master secret: the RPO of NFR-007 (5 min) is kept there by the backup alone.
  - **Check of restoring** (restore-drill), once a day. **Built as follows** (`core restore-drill`, the CronJob `rqlite-restore-drill`, `backup.restoreDrill` in the values): a Pod of three containers. `marker` makes a row in the live database (`restore_drills`, table 50 of the schema), waits until the leader has uploaded a backup, changes the row, and waits for the next upload: the second is not skipped, and holds the marker with its last value (a counter of uploads, `/debug/vars` `uploader.num_uploads_ok`, is not an age: the upload is skipped when nothing changed). `rqlite`, a native sidecar, starts with no data and restores that backup from the same place with the same keys, with `continue_on_failure: false`; it listens on 127.0.0.1 only. `verify` waits for it, then checks: `PRAGMA integrity_check` is `ok`; every key table is there and none that the live database lacks; the restored migration is not newer than the live one; the marker is there with its last value (so the backup is the live one and no older than the drill); `vault_meta` (the sealed master secret) has the rows the live one has; the chain of the audit is whole (`audit.verifyChain`, every hash computed again). The verdict, the time from the marker to the upload and the checks are written into the marker row, and the core shows them: `cinim_rqlite_restore_drill_last_ok`, `_last_success_timestamp_seconds`, `_backup_lag_seconds` (`docs/metrics.md`), with alerts for a failed drill, none for two days, none ever, and a lag over 15 minutes. The counts of rows of the key tables are written down and not judged (the live database moves on while the drill runs). A door that does not answer fails the drill with the error of rqlite in the log of the sidecar, which is how a lost door is told from a damaged backup. **Run 2026-12-14:** both steps against a live node that backs up through the door of blobgate and a node that restores, in Docker and with `rqlited` processes (`tests/integration/tbackupdoor.nim`); every check, and what must fail (no marker, a missing table, a table the live database lacks, a changed audit record, a missing master secret, a newer migration, no second upload) against two scratch databases (`tests/integration/trestoredrill.nim`); the CronJob rendered, linted and checked for who may reach what (`tests/unit/tcharts.nim`); the alert expressions with `promtool`. **Not run:** the CronJob in a cluster (a native sidecar needs Kubernetes 1.29 or later), a drill on a database of gigabytes, a drill after a real loss of the volumes.
  - Alert: no good backup for more than two intervals.
  - The bucket for the backup of CiNim and its rights (a tenant of blobgate of its own, with access only to this bucket) are in the chart `cinim-storage`.
- **A planned change of the leader. Nothing to build: it is rqlite's own** (checked 2026-12-14). The subchart passes `-raft-shutdown-stepdown` (the default of 10.9.1), and a node that gets SIGTERM says `stepping down as Leader before shutdown`, transfers the leadership and makes a snapshot before it exits. A scratch cluster of three nodes (rqlite 10.9.1 in Docker, a writer of one write every 20 ms through the two nodes that stay): `docker stop` of the leader failed 1 write of 612 (the one in flight, 30 ms after the stop, no write was slow), and a SIGKILL of the leader failed 3 of 487 in 70 ms. So the `preStop` and the `POST /leader` this section planned are not needed; what the stop needs is time for the snapshot, so the chart sets `terminationGracePeriodSeconds: 60` (the subchart's 15 s is short for a big database) and keeps the subchart's PodDisruptionBudget (`maxUnavailable` so that a majority stays). **Not run:** a node stop in a cluster with a database of gigabytes, a drain of a real node.
- **VACUUM. Built: `-auto-vacuum-int=24h` in the chart** (checked 2026-12-14). After a mass deletion (section 5.5) free pages stay in the file: SQLite reuses them for new rows, so the file stops growing when the load is steady, but it does not shrink. rqlite 10.9.1 has `-auto-vacuum-int` ("Period between automatic VACUUMs", off unless set) and counts them (`store.num_auto_vacuums` of `/debug/vars`); `VACUUM` is accepted through `/db/execute`; `PRAGMA auto_vacuum = INCREMENTAL` through `/db/execute` does **not** change the mode (it reads 0 after it, also after a `VACUUM`), so `incremental_vacuum` is not an option. **Measured** (one node of rqlite 10.9.1 in Docker, no replication): a database of 308 MB (300 000 rows of 1 KB) with 90 % of it deleted, then `VACUUM` while a writer wrote every 20 ms: `VACUUM` took 0.09 s, the file went down to 31 MB, and the worst write took 0.77 s (before: p50 3 ms, max 4 ms). The cost goes with what is kept, not with what was freed; the specification's 1.1 to 2.6 s on 20 MB under continuous writes (A.2) was another disk. The chart runs it once a day. **Not run:** a database of gigabytes, a cluster with replication (each node does its own `VACUUM`), real disks.
- **Monitoring. Built (stage 5).** rqlite 9.1.3 and 10.9.1 have no Prometheus endpoint (`/metrics` and `/debug/prom` answer 404, checked 2026-12-14); they have `/status`, `/nodes` and the expvar of `/debug/vars`. The core is the one thing that is scraped, so on each scrape it asks the Service for `/nodes`, reads `/status` and `/debug/vars` of every node (a second each at most) and writes `cinim_rqlite_*` (`core/rqmonitor.nim`, `docs/metrics.md`): the nodes and the reachable ones, whether there is a leader, per node whether it answers, whether it leads, the size of the file and its free pages, the lag of applying the Raft log, the snapshots and the duration of the last one, the elections, the writes that found no leader, the uploads of the backup and the automatic VACUUMs. The rules are in `templates/alerts.yaml` (`metrics.alerts.enabled`): no leader, no answer, a node down, nodes that cannot reach each other, the lag of applying, elections, no leader found, a failed backup, a slow snapshot, a file that is mostly free, a failed VACUUM, the archive that is late and a chain that is broken. The expressions were checked with `promtool check rules` (v3.1.0); **not run:** the rules firing on a real fault, a scrape in a cluster. From the core, besides: the metrics of section 6.8 (not built).
- **Resources.** A disk with a small delay of fsync (the main factor of write speed [external]); a CPU request of 1 (as now); memory by measurement on a database of 5 GB.

## 10. Separate rqlite clusters: CiNim has its own, blobgate has its own (decided 2026-12-12)

**The decision of the owner.** The shared mode goes: a shard of CiNim has one rqlite cluster, and blobgate has another.

**What it gives.**
- The writes of blobgate do not take the Raft log of the core, and elections, snapshots and a restore of one database do not stop the other.
- The backup and the restore of each database are independent. This removes the circular dependency of section 9: the backup of CiNim can be written to the S3 door of blobgate, and the loss of the database of the core does not destroy the list of stores of blobgate.
- The migrations of the two projects do not share a file.
- One blobgate can serve several shards without depending on the database of one of them.

**What it costs** [estimate]: three more Pods of rqlite (about 33 MiB of memory in total for three nodes by the measurement of A.2, at idle; the CPU request 1 of the subchart default is for each node) and one more volume. For a small installation of NFR-012 (8 vCPU / 10 GiB, one rqlite node) the second rqlite is one more Pod with the smallest requests. The chart needs a mode "one rqlite node for each" for it.

**What changes in the charts. Built (stage 5, part 2, branch `storage-rqlite`, 2026-12-14):**
- `cinim-storage` has the rqlite chart as a dependency (`Chart.yaml`, its archive in `charts/` like blobgate's), under the names `storage-rqlite` (`nameOverride` too: the chart names the pods by the release, so without it they would carry the service's own labels). `blobgate.rqliteUrl` is `http://storage-rqlite`, and the chart refuses `http://rqlite` (the shard's), and an address that is not the database it installs unless `rqlite.enabled` is `false`. The same image by digest as the shard's, the same flags (`-fk=true`, the daily VACUUM, 60 s to stop); smaller requests (200m CPU, 256Mi) and a volume of 5Gi; `rqlite.replicaCount: 1` is the small installation (one more Pod).
- The policies: the service reaches port 4001 of `storage-rqlite` and nothing else does, the nodes reach each other on 4001 and 4002 (`templates/networkpolicy.yaml`). The shard chart's own policy (`templates/rqlite-networkpolicy.yaml`, `rqliteAccess`) lets the core and the nodes reach the shard's rqlite and nothing else: the subchart's policy opens port 4001 to every Pod, and policies add up, so it is off in both charts and replaced.
- `tests/unit/tcharts.nim` (with `tests/support/chartcheck.py`) renders both charts, works out from the labels and the policies who may reach port 4001 and 4002 of each rqlite, and checks each rule against a chart made to break it. It needs `helm`, `python3` and PyYAML, so it runs on the workstation; elsewhere it says it did not run (`CINIM_REQUIRE_HELM=1` fails instead). **Not run:** the charts in a cluster, a CNI that enforces the policies (the rules are read from the manifests), blobgate against the new database, a network test of the policies. Not built: the metrics and the alerts of the second database (blobgate's own `/metrics` is the way, `blobgate.config.metricsPort`), and the move of the data below.
- The version of rqlite and the pin of its image are the same for both (one Renovate group, and `tests/unit/trepository.nim` compares the chart of the shard, the chart of the storage, the tests and the image of the tests).
- The chart `cinim-shard` with `storage.url` pointing to an outside blobgate (several shards on one blobgate) goes on working.

**What is needed for the move of the TESTING cluster.** Today the tables `storage_*` lie in the database of the shard with the tables of the core. The move is by steps, with a one-off tool:
1. Start the new rqlite cluster of `cinim-storage`; blobgate still looks at the old one.
2. Stop blobgate (`replicas: 0`). The store is not available, the uploads of shims wait and repeat; the downtime is minutes.
3. Take the database of the shard (`GET /db/backup`), load it into the new cluster, keep only `storage_*` in the new one; compare the number of rows of each table `storage_*` in both clusters.
4. Start blobgate with the new address, run `:check` of each store.
5. Only then delete `storage_*` from the database of the shard. For the combined TESTING move, retain the original database until the owner authorises deletion (section 12.1). Switching the address back is sufficient only while the new catalogue has accepted no changes.
6. Switch on the backup of the new cluster (section 9).

For the TESTING cluster (section 12.1) the two moves are done together: CiNim gets the new schema and a new rqlite cluster with the configuration carried over, and blobgate moves to its own cluster with this tool, so the objects in the stores stay known to blobgate.

**Done at stage 9 (the move tool, deleted since):** step 3 copied the tables through the HTTP API (the definitions from `sqlite_schema`, the rows in pages, the indexes after them) instead of `/db/backup` and `/db/load`, so the question below was never needed. **[not checked]** Whether `/db/load` of rqlite 10.x takes a SQLite file into a cluster with another number of nodes; the version of blobgate must be the same through the move. The code of blobgate does not change; only its address does.

## 11. Tests of the database

- **Cluster.** All integration tests run on a cluster of 2 or more nodes behind `tools/test/rqproxy.nim` (as now), never on one node. The version of rqlite in the tests equals the version in production.
- **What one node in production means, and how to test it without a test on one node.** One node has no forwarding and no election, but its restart means that writes are not available for the time of the restart. A test stops all the nodes of a two-node cluster for 30 s and starts them again under the load of the core. It checks that:
  - a core that is running waits and does not fall;
  - what was acknowledged is not lost;
  - what was not acknowledged was applied whole or not applied;
  - a core that starts while the database is not available ends with `core: FATAL`, as now.

  This failure is wider than the failure of one node, and the test covers it.
- **Killing the leader.** `tests/integration/trqleader.nim` is extended to all the operations of section 6. It checks that what was acknowledged is not lost and no write is applied twice.
- **Tests with the relay** (`tests/support/rqrelay.nim`): for each operation of section 6, "a lost answer", "a refusal" and "a repeat by the caller".
- **Schema:** section 7.
- **Load** (stage 7): a profile of a small cluster and a step towards the ceiling of NFR-006, with the Raft operations a second, p95 of writes and reads, the size of the database and the duration of a snapshot measured, and the leader killed under load.
- **Restoring:** the restore-drill (section 9) as a test of CI once a day.

## 12. The plan

The stages go in order, and each ends with green tests and this document brought up to date. No dates are set: the owner sets them.

0. **Decisions of the owner** (section 15). Done, except the load target.
1. **The base. Built.**
   - `RqClient`: levels of reading, a classification of failures (`RqOutcome`), a repeat of what certainly was not applied, metrics. The buffer of batches is an option by measurement (section 6.8) and is not built.
   - The mechanism of migrations: `schema_migrations`, a check of the version at the start.
   - A test of the repository that forbids `strong` and non-deterministic functions.
2. **Schema v1. Built.** The DDL of section 5 as migration 1 of its own, `migrationsV1` in `src/core/schemav1.nim` (50 tables, all `STRICT`, time in milliseconds); the reference of this document (section 5.10: a table, its owner, class and term); the tests of the schema: `tests/unit/tschemav1.nim` (SQLite in memory: the rules of section 4 and the rows of 5.10) and `tests/integration/tschemav1.nim` (rqlite of its own, two nodes: the step, applied twice and with a lost answer, makes one schema). The core runs it since stage 3. What the DDL changed against sections 5.1 and 5.3 is listed at the end of 5.10.
3. **The write paths** by section 6, one module at a time: `createRun` and the bundle; the journal (compare-and-swap); `step_attempts`; the lease of a run (`run_live`); locks; approvals; MFA; the schedule; the outbox and the move of webhooks, statuses of pull requests and the export of the audit onto it; `core_epoch`.
   **Built (branch `schema-v1-cutover`, 2026-12-13): the move of the core onto schema v1 (section 12.3).** Built in stage 11: the atomic claim of an approval, of the recovery codes of MFA and of a schedule (section 6.6). Not built yet: the compare-and-swap of the journal, `run_live` deleted when a run ends, the outbox for the statuses of pull requests and the export of the audit. (`core_epoch` was built at step M2 of 12.4, 2026-12-19.)
4. **Archive and terms of keeping. Built (branch `archive-retention`, 2026-12-14; `docs/archive.md` is the reference):**
   - `src/core/archive.nim`: the export of finished runs after `archive_after_days` (the order of 5.5, one object for each version of a run), reading with the check of the SHA-256 and of the chain against `runs.journal_tip` (`GET /api/v1/runs/{id}`, the log of a step), deletion in batches, the term `run_retention_days`, legal hold (a held run is exported and never deleted), the collector of bundles, the deletion of the runs of an organisation that is purged (`502 history_purge_failed` when a store does not answer), and a pass of the watchdog every 5 minutes (`core/main.nim`).
   - The terms: `CINIM_ARCHIVE_AFTER_DAYS`, `CINIM_RUN_RETENTION_DAYS` (Helm `history.*`), `org_retention` and `GET|PUT /api/v1/organizations/{slug}/retention` with `retention.read` and `retention.write`, the check that an organisation never lengthens a term, the count of what a shorter term deletes and `409 confirmation_required`, the audit event `retention.set`.
   - A retry of an archived run is refused (`409 run_archived`), and the trigger `runs_archived_stays_ended` is in migration 1 (its checksum is pinned again: schema v1 has not been released).
   - The alert: `cinim_archive_overdue_runs` (runs not exported a day after their term) and four counters (`docs/metrics.md`). The purpose `history` is one of those an organisation may choose a store for.
   - Built later, in stage 5: the daily `VACUUM` and the alert rules of the chart (section 9).
   - **Not built:** the UI page for the terms, a retry of an archived run as a new run that refers to the old one, `run_live` deleted in the batch that ends a run (stage 3: the export deletes the row of an archived run, the row of a run that is never archived stays until its retention), the archive of the audit and of the outbox.
   - **Not run:** a core with a real blobgate in a cluster, an archive of megabytes (the multipart path is tested against a store in memory), the pipeline's Pod, a sanitizer run.
5. **Operation and the split of rqlite** (decided by the owner on 2026-12-14: three pull requests, checked with `helm template`, lint and a real rqlite in Docker, not in the TESTING cluster):
   1. **Built (branch `operations-rqlite`): rqlite 10.9.1 in the chart, the handover of the leadership, the daily VACUUM, monitoring and alerts** (section 9: what was found and measured).
   2. **Built (branch `storage-rqlite`): a rqlite of its own for `cinim-storage` with the network policies** (section 10; the move of the data of a running shard is the tool of stage 9, not built).
   3. **Built (branch `rqlite-backup`): the backup (blobgate by default, configurable) and the daily check of restoring** (section 9). Not built: the target `gcs`, a Job that makes the Secret of the keys, a store of its own for the backup registered by the chart, the backup of the storage service's own database (blobgate's `BLOBGATE_BACKUP_*`, its project's), the CronJob run in a cluster.
6. **The state of a login in memory** (section 5.2).
7. **Load on a small cluster. Built (branch `db-load`, 2026-12-14; `docs/load.md` is the reference):** `tools/bench/dbload.nim` loads a cluster with the core's own write paths at a rate that is asked for (conductors, a controller, shims; `--micro` for the writes alone; `--prefill-runs` for the history of a week) and reports each call's p50, p95 and p99, the entries the Raft log took, the size of the database, the snapshots, the elections; `tests/integration/tdbload.nim` keeps it building. **Measured** on a workstation: 267 Raft entries and 551 statements for a run of 20 steps; the average of NFR-006 (100 000 runs a day) with room to spare, a sustained ceiling of about 4 runs a second (350 000 a day), the peak of NFR-006 not reached; one node is faster than three; a week of history (185 MB) changes nothing. **Found and fixed:** every call of the client took 43 ms more than it had to (Nagle's algorithm: `TCP_NODELAY` in `RqClient`, `tests/integration/trqlitelatency.nim`; a write is 0.9 ms now); a poll with nothing to do wrote an entry (`dueDrains`); the proxy of the tests had the same 40 ms. **The options, decided on the numbers:** `step_queue` not built, the state of the shim in memory stays (built at stage 3), grouping into batches not built (section 3.1). **Not run:** a real core, a cluster, real disks and a network between the nodes, hours of load, the work of the core that the tool does not do (webhooks, the export of the audit, statuses, the archive); the other `std/httpclient` clients of the core are not changed (a task is open).
8. **The options that stage 7 showed to be needed, and only those.** None: the three of section 3.1 were decided on the numbers of stage 7. What the numbers point at instead is the reads (670 to 830 requests for a run) and the serial order of one poll (`handlePoll` applies the reports of a poll one after another: a single organisation took 2.7 to 3 runs a second); neither is built.
9. **The move of the TESTING cluster with the configuration carried over. Done (2026-12-14), and the tool is deleted (2026-12-15, branch `drop-move-tool`; `git log -- tools/move` has it).** Decided by the owner on 2026-12-12 (section 12.1); the history of runs was not carried over. The tool was cfgmove with `storage` (the tables `storage_*` of blobgate from the database of the shard into the rqlite of `cinim-storage`, the rows counted on both sides), `export` (read the old database over rqlite's HTTP API, one JSON file, mode 0600) and `import` (into an empty database: the steps of schema v1, the rows table by table, the counts checked against the file, one audit record `config.import`). It kept the old schema word for word (oldschema, with the checksum the old release wrote) and looked at the database before it read it, which found on the live database what no test had: it has no `schema_migrations`, because the core of before 2026-12-12 wrote none. **Done in the TESTING cluster on 2026-12-14:** the shard moved in place, 157 rows of configuration and 35 rows of `storage_*` carried, the core opened the master secret with the same key, the first backup reached the store and the restore drill passed; it found two faults of the drill's Pod that only a cluster showed (an argument that the image's entrypoint refuses, a read-only `/tmp`), mended with a rule in `tests/support/chartcheck.py` for each. **What the move taught, for the next one:** `helm upgrade` of a release with user values is `--reset-then-reuse-values` (`--reuse-values` fails on a new chart key that is nil); a blobgate that must not read an empty catalogue cannot be held at 0 replicas (the chart refuses), so it was held with a `nodeSelector` that no node answers, released with `--set blobgate.nodeSelector=null`; a new rqlite StatefulSet name (`rqlite.fullnameOverride`) gives new volumes while the old ones stay. **Not run:** `helm rollback`, a run that decrypts a secret.
10. **Clean-up. Built (branch `cleanup`, 2026-12-14):** `src/core/schema.nim` had lost its old DDL at stage 3 and holds what the shard still needs from a module of that name (`migrate`, the organisations, the identity of a controller, the log bookkeeping of an attempt, the default profile); the comments that still named the old tables are corrected (`log_streams`, `webhook_deliveries`, `steps.shim_*`, in `src`). Section 8.2 of the specification no longer lists tables of its own: it points at section 5.10 of this document, which a test keeps true. `docs/compat.md` was checked against the code (a search of `src` for "legacy", "from before" and the old table names found comments only) and had one line, the move tool of stage 9, which was struck when the tool was deleted (2026-12-15); the table is empty now. `CLAUDE.md` is brought up to date (the schema, the stages, what the load measurement showed). Section 2 of this document says that it describes the start. **Found:** `tests/integration/tm1skeleton.nim` (a test that `run.sh` leaves out because it needs a cluster) still read the columns `steps.shim_*` that schema v1 removed; it reads `step_attempts` now (not run: it needs the TESTING cluster).
11. **The atomic claims. Built (branch `atomic-claims`, 2026-12-15):** the three writes that the audit of 2026-12-09 found able to lose or to double a decision, in the form of section 6.6: **an answer to an approval and the move of the run** are one transaction; **a recovery code of MFA, the counter of a code of the app, the first confirmation and the first key** are settled by reading the row after an error that may have been applied, and the first key and its codes are one transaction; **the claim of a schedule's minute and the run** are one transaction (`ScheduleClaim` of `createRun`). `RqClient` has `ambiguous` for the error that may have been applied. Tests, each red on the code before and green now: `tests/integration/tapprovalsrelay.nim` (7), the suite "NFR-001 the second factor" of `tests/integration/tmfa.nim` (6), `tests/integration/tschedulerelay.nim` (7), with the relay of `tests/support/rqrelay.nim` (the lost answer, the refusal, the call applied twice). **Not built, and left for the stages that follow:** the compare-and-swap of the journal (6.2; `core_epoch` is built since step M2 of 12.4), `run_live` deleted in the batch that ends a run, the outbox for the statuses of pull requests and the export of the audit, a table of recovery codes with the ticket of the login (it would close the gap named in 6.6). **Not run:** a leader killed under load against these paths (`tests/integration/trqleader.nim` does not call them yet), a sanitizer run.

12. **The end of the migration (opened 2026-12-19): section 12.4.** What stages 3, 4, 7 and 11 left as "not built" and "not run", in the order the dependencies ask for, with the test of each written first. The migration is complete when section 12.4 says so.

Already in `main`: the tests of clusters (`tools/test/rqproxy.nim`, `tests/support/rqcluster.nim`), the relay (`tests/support/rqrelay.nim`), the test that kills the leader (`tests/integration/trqleader.nim`), `createRun` as one transaction, the locks of section 6.5. At stage 3 there remain the claim of a schedule, `answerApproval` and the recovery codes of MFA, in the new form of section 6. The tests of clusters and the relay are the base of section 11.

### 12.1 Carrying the configuration over on the TESTING cluster (decided 2026-12-12)

The new schema v1 does not agree with the old one in the names of tables (`runs`, `steps` and others are in both), so the new shard gets **a new rqlite cluster** (new volumes), and the old database stays untouched until the check. The way back is to start the old release on the old database.

**What is carried over** (the configuration and everything that cannot be made again): the organisations; the groups and their policy (`groups` and `group_settings` are merged into `groups` and `group_policy`); the variables of the three levels (into one table `variables`); the secrets of steps and the keys of organisations (`step_secrets`, `org_keys`) and `vault_meta` (the sealed master secret of the core; without it the core does not know the controllers and the conductors, and they have to be enrolled again); users, roles, the rights of roles, role bindings, teams and their members; the directories of LDAP and the maps of their groups, the providers of OIDC and their maps; the MFA and the security keys of users; the map of the logins of a git host (`vcs_identities`); API tokens; registries, deploy profiles, execution profiles; triggers; webhooks and the sinks of the audit; `org_storage`; holds on a scope (`scope_holds`); `controller_credentials`.

**What is not carried over:** runs, journals, steps, attempts, jobs, approvals, locks and their queue, holds on runs (`run_holds`), logs (they are in VictoriaLogs), artifacts and caches (the rows; the objects stay in the store, but nothing refers to them), deliveries of webhooks, the audit (the old chain does not start again: the first record of the new chain carries the hash of the last old record, as when `audit_store` is changed in AUD-006), a login that is under way (OIDC, security keys, tickets), the old `leases` and `job_controllers`.

**How.**
1. Export: a subcommand of the core of the old release reads the old database and writes one JSON file with the version of the format, a section for each table. Secrets in the file stay sealed with the keys of the organisations, hashes of passwords and tokens stay hashes; the file is still secret (it can be read only with the same key service) and is kept as a secret.
2. The new release starts with an empty database v1 and migration 1. A subcommand of the core of the new release reads the file and writes one batch for each table, checking the number of rows. The ids of organisations and groups are kept as they are, so the references (secrets, roles, triggers) stay right.
3. The core starts; the controllers, the conductors and the Pods of the organisations are made again (D-62). The check: a login of the old users, the decryption of a secret, the start of a run, `:check` of a store.
4. The old rqlite cluster lives until the owner says to delete it.

**Done on 2026-12-14** (stage 9, the tool is deleted now): the live TESTING shard was moved in place by it. The old volumes of the shard's rqlite (three claims, not mounted by any Pod; blobgate uses the rqlite of `cinim-storage`, checked) were deleted on 2026-12-15 at the owner's word, with the old `storage_*` tables in them: there is no way back to the old schema now.

### 12.2 Audit recommendations and acceptance criteria

These proposals refine the implementation plan. The choice of which core keeps write authority at startup still needs an owner decision.

**Fix first on the current schema**

- **Approvals (section 6.6).** In `src/core/scheduler.nim`, commit the vote and the resulting transition together. Return the committed state, including when a concurrent answer or timeout has already moved the run. Use the relay to drop the reply to the deciding vote, then repeat it. Check that the vote is counted once and that the caller sees the stored outcome. Also submit an approval and a rejection concurrently and check both replies against the committed order.
- **Schedules (section 6.6).** Make the trigger ID and scheduled minute identify one firing. Commit the claim together with its run or a durable reason for skipping it. Restart the core at the boundary between the current claim and run creation, then repeat the poll after a lost reply. Each due minute must resolve to one run or one recorded skip.

**Resolve before freezing schema v1**

- **Journal (section 6.2).** Make the expected sequence, hash tip and writer epoch preconditions of the entire transaction. A stale precondition must roll back or suppress every write, including the journal insert and the caller's side effect. Exercise each stale value independently and verify that the row, tip and side effect are unchanged. After a lost successful reply, repeating the call must return the recorded outcome and apply the side effect only once.
- **Writer epoch (sections 1 and 6.7).** Decide whether a second core must refuse startup or may take over from a live writer. Specify how the successful claimant obtains its epoch atomically and how a writer distinguishes a stale run version from loss of its epoch. Start two cores together, pause the active core across a handover and resume it. Only the authorised writer may commit. An ordinary run-version conflict should leave that writer operational.
- **Archive and retry (section 5.5).** Give each exported run version an immutable object key. Publish the pointer only if the run is still terminal and its version and journal tip still match the export. Make publication and retry mutually exclusive in the database. Delete source rows only for the published version. Pause export after upload, retry the run and resume export. The old export must leave the resumed run and its history intact.

**Verify before switching TESTING**

- **Recovery (section 9).** Under sustained writes, measure the age of the latest state recoverable from a completed backup. Include upload time and a failed upload when choosing the interval and alert threshold. Restore a clean shard, verify the audit chain, decrypt a test secret and complete a control run. Record the observed data loss against the five-minute RPO and the time to service against the thirty-minute RTO.
- **Cutover and rollback (sections 10 and 12.1).** Use one runbook for both database moves. Mark the last point at which switching addresses back preserves all accepted writes. Specify when writes reopen and how to reconcile later catalogue changes before rollback. Rehearse uploading an object after cutover and reading it after rollback. Keep the original databases until the owner accepts the result.

**Measurement and test coverage**

- **Journal contention (sections 3 and 11).** Run short pipelines alongside one long journal on representative storage. Measure p95 append latency for the short runs and time spent waiting for the journal lock. Repeat with the revised append path under the same workload before choosing batching or a separate ready queue.
- **Integration tests (section 11).** Give local development and CI one entry point for the rqlite suites. Today `nimble testint` lists individual files while `tools/test/run.sh` discovers integration tests, including `trqleader`. Verify that both entry points select the leader-change and lost-reply checks. Keep the Kubernetes scenario explicitly selectable.

### 12.3 The move of the core onto schema v1 (stage 3, branch `schema-v1-cutover`, 2026-12-13)

The owner decided on 2026-12-13: the code moves onto schema v1 all at once on a long branch (the old and the new tables have the same names with other columns, so there is no table-by-table move), and the state of the shim goes to memory. What was done:

- **The mechanism.** `core/migrate.nim` has `Migration` and `migrate`; `core/schema.nim` gives them `migrationsV1` (`migrate(c)`); the old `ddl` is deleted. A database of the old schema is refused at the start (its step 1 has another checksum).
- **Time.** The database holds milliseconds (`common/clock.nim`: `nowMs`); the code keeps unix seconds and converts at the SQL (`now * 1000` on a write, `/ 1000` or `div 1000` on a read), so that the API and the logic of leases and terms did not change. A new statement that compares a time column with `now` multiplies it (a test of the repository for it is not written: a comparison with seconds is wrong by a thousand and says nothing).
- **Tables.** `variables` in place of three tables; `group_policy` (a row is made with each group) for the settings of a group that the groups below inherit and for the cache limits; `secrets` in place of `step_secrets`; `run_live` holds the lease, `dirty`, `script_pending`, `status_sent` and the tip of the journal of a run (it is made with the run and not yet deleted when the run ends: that is the open part below); `step_attempts` holds what belongs to an attempt (the Pod, the exit code, the time, the log) and replaces `log_streams`; the script of a run is its bundle (`core/bundles.nim`, `fillScripts` makes it for a script that is read later); the events of webhooks are rows of `outbox` with the topic `webhook`; the audit is `audit_events`, a chain of hashes written under a lock with the head kept in memory (`core/audit.nim`).
- **In the memory of the core** (one replica; a restart empties them): the logins that are under way, the challenges of security keys and the tickets of the second factor (`core/loginmem.nim`), the wrong passwords that the limit on logins counts (`core/loginthrottle.nim`), and the last state of the shim of each attempt (`core/shimmem.nim`; only a change of phase is written, to `step_attempts` and `steps.state`; after a restart the liveness check waits for the next heartbeat, as `coreStartedAt` already allowed).
- **Tests.** The suite (195 files) runs on schema v1; `tests/unit/tmemstate.nim` tests the three memory stores and the digest of a bundle.
- **Not built, in the order of section 12:** the compare-and-swap of the journal (the writer epoch, `core_epoch`, was built at step M2 of 12.4); `run_live` deleted in the batch that ends a run, and `runs.steps_total`/`journal_tip` written there (they are written by `handleFinish` now, not by every way a run ends); the outbox for the statuses of pull requests and the export of the audit (they still read `runs` and `audit_events` by a poll); `role_bindings.tenant_id` and the other `tenant_id` of access tables are not filled (they are `''`); the heartbeat of the shim in `/metrics`. (The move of the TESTING cluster, which this line used to list, was done on 2026-12-14: stage 9.) The list of what remains, in order, is section 12.4.

### 12.4 The end of the migration: what remains, in order (2026-12-19)

The data and the code are on schema v1, and the old tables, the old DDL and the move tool are gone (stages 3, 9 and 10; `docs/compat.md` is empty). What is left is the design of sections 5 and 6 that was not built, and the checks that were never run. Schema v1 has run in the TESTING shard since 2026-12-14, so a change of a table is a **new numbered migration** (migration 2 and later; a step that ran is never changed, its checksum is pinned), not an edit of `migrationsV1`.

Each step is its own branch and its own pull request, in this order. The test of a step is written first and is red on the code of today; the name of a test holds the ID of the requirement it checks (the rule of `CLAUDE.md`). A step ends with green tests and this section brought up to date (and `docs-tr`). The commit, the push and the pull request are made when the owner says so.

| Step | What | Where it is now | The test, written first | Needs |
|:---|:---|:---|:---|:---|
| **M0** | **The text is true.** Lines of this document that still say what is no longer so: the status (line 3), stage 10 (`docs/compat.md`), the last bullet of 12.3. Done in the change that adds this section | `docs/database.md` | `tests/unit/trepository.nim` already keeps the paths named in documents; no new test | nothing |
| **M1** | **The decisions of the owner**, in section 15, items 10 to 13: the authority of the writer, the foreign keys, the export of the audit, the tenant of the access tables. **All four are decided (2026-12-19), M1 is done**; M2 to M7 may start | section 15 | none: a decision | done |
| **M2** | **`core_epoch` (6.7). Built (branch `m2-core-epoch`, 2026-12-19).** Migration 2 (`core/schemav2.nim`) makes the table and the fence; the core takes the epoch over at its start (`core/coreepoch.nim`, `main`); **every** write of the core goes with the fence in front (the client, `common/rqlite.nim`), which is simpler and safer than naming the batches that must not be done twice; a fenced core exits at its next write or at the next beat of the watchdog. A safeguard for an overlap of two cores, nothing more | built: see 6.7 | `tests/unit/tcoreepoch.nim` (migration 2 and the fence on SQLite; the batch the client builds), `tests/integration/tcoreepoch.nim` (a cluster of two nodes: the epoch counts up, two cores that start together get two numbers, the old core's batch is refused whole in every form and nothing of it is applied, a refusal is not sent again, a read still works, no epoch means no change). **Not run:** two real cores of the program against one database, a rolling update in a cluster, a leader killed during a fenced write | nothing (M1 (a) is decided) |
| **M3** | **The journal as a compare-and-swap (6.2). Built (branch `m3-journal-cas`, 2026-12-19).** Migration 3 (`core/schemav3.nim`) makes the guard `journal_guard`; a record goes with it in front, as one transaction with its side effect; the position and the tip of a live run are kept in the core's memory, so an append no longer reads the journal of the run (`appendRow` of `core/journaldb.nim` used to call `readRows` on every append, and its `UPDATE run_live` had no precondition) | built: see 6.2 | `tests/unit/tjournalcas.nim` (migration 3 and the guard on SQLite), `tests/integration/tjournalcas.nim` (a cluster of two nodes): a record is one call once the position is known; a stale copy is read again once and the record is chained to what is there; a stale position, a stale tip and a run that is not live each refuse the whole batch with no row, no tip and no side effect; the same call twice is one record and one side effect; a lost answer and a call applied twice (`tests/support/rqrelay.nim`) leave one record and one side effect; four threads write one chain. **Measured (2026-12-19, `tools/bench/dbload.nim`, 1.2 runs a second for 90 s, 20 steps, 3 nodes, one run of each, `main` against this branch):** the Raft entries a run are the same, **267**; the statements a run 551 -> 572 (**+21**, the guard of each of the 21 records of a run); **the reads rqlite counted fall from 850 to 799 a run (-6 %, 91 840 -> 86 297 in all)**; no failed run and no error in either; the means and the 95th percentiles of the calls are the same within what one run says (`handlePoll` 13.9 -> 13.5 ms, `job_sh` 3.7 -> 3.7 ms). One run each, so the difference in time is not claimed. **Not run:** two real cores against one database, a leader killed during a record | M2 |
| **M4** | **`run_live` ends with its run (5.3).** One batch, for every way a run ends (finish, cancel, timeout, the purge of an organisation, a failed lease), writes `steps_total`, `steps_failed` and `journal_tip` into `runs` and deletes the row of `run_live`; the archive then reads the tip from `runs` (`core/archive.nim`) and its guards on `run_live` go | `handleFinish` only; the export deletes the row of an archived run, a run that is never archived keeps it until its retention | for each way a run ends: no row in `run_live`, the row of `runs` complete, the chain of the journal checks against `runs.journal_tip` | M3 |
| **M5** | **The outbox for the statuses of pull requests (5.7).** The event is written in the batch of the transition it tells about; `core/prstatus.nim` stops reading `runs JOIN run_live` with `status_sent` by a poll and takes rows of the topic `pr_status`; then `run_live.status_sent` is dropped (migration). **The export of the audit goes onto the outbox too (topic `audit_export`, decided 2026-12-19; 5.7 stays as it is)**: every event of the audit is written **also as one more row of the outbox**, in the same transaction (the owner, 2026-12-19: that is what suits sending outside; the cost is one more row an event, which the step measures with `tools/bench/dbload.nim`); one row an event, **not one for each sink**: each sink keeps a cursor over the rows of the topic, so an event is sent to every sink once and in order, and a row is deleted after 7 days (5.7) and never before the slowest enabled sink has passed it | `core/prstatus.nim`: a poll; the topic `webhook` is on the outbox already (`core/webhooks.nim`) | the transition and its event are one transaction (a kill between the two leaves both or neither); a repeated send is one delivery (`X-CiNim-Delivery`); a refusal of the host is tried again | M4 |
| **M5a** | **The sinks of the audit export (asked 2026-12-19, the owner: after M5, TLS at once).** The kinds of a sink: **`stdout`** (one line of JSON an event, with a field that tells it from the core's own log; for Fluent Bit and the like, taken from the node); **`file`** (the same lines in a file with rotation by size and by the number of files kept, in a volume of the chart, which a collector reads: the image is `FROM scratch`, so the core rotates it itself); **`syslog+tcp`** (RFC 5424 with the octet-counting framing of RFC 6587; the line-per-event framing of today stays as an option); **`syslog+tls`** (the same over TLS, RFC 5425: a CA, a name check, an optional client certificate; the context is made by `newTlsContext` of `common/tlsctx.nim`); **`syslog+udp`** (RFC 5424 over RFC 5426; **the API answer, the docs and the UI say that a datagram can be lost, reordered or cut, and that it is the user's responsibility**); `http(s)` as it is. The cursor of a sink moves when the receiver took the event (TCP, TLS, HTTP), when the line was written (`stdout`, `file`) or when it was sent (UDP): each kind says which in the docs. **Not checked, to be checked in the step:** whether the syslog listener of Wazuh reads RFC 5424 (it reads the RFC 3164 of today); until it is shown, `format=rfc3164` stays for a sink | `core/auditexport.nim`: `syslog+udp`, `syslog+tcp` (RFC 3164, a line to an event), `http(s)`; `docs/audit-export.md`; no `stdout`, `file`, TLS | the lines are parsed with a parser of RFC 5424 (fields, not substrings) and of the octet-counting frames; a real TLS handshake against a server with the certificates of `tests/support/mkcerts.sh` (a wrong name and an expired certificate are refused); a file rotates at the size and keeps the number of files, and no event is lost or doubled across a rotation or a restart of the core; an event longer than a datagram is cut and says so; the audit chain (`audit_events`) is untouched; each kind of the table of `docs/audit-export.md` has a line (the test of the docs of the repository) | M5 |
| **M6** | **The tenant of the access tables (decided by the owner, 2026-12-19).** `role_bindings`, `api_tokens`, `controller_credentials` (and `audit_events`, which may stay `''` for the shard) have `tenant_id ''` in every row today, also for an organisation's: the deletion or the move of an organisation cannot find them by it (principle 7) | no `INSERT` of `apiauth.nim` fills it | after the creation of a binding, a token and a credential in an organisation, each has the tenant; the purge of an organisation leaves none of them; the shard's rows stay `''` | nothing (M1 (d) is decided) |
| **M7** | **The foreign keys, with the index (decided by the owner, 2026-12-19).** The shard's rqlite runs with `-fk=true` (`deploy/charts/cinim-shard/values.yaml`) but the 50 tables have no `REFERENCES`: the flag checks nothing. Measured on 2026-12-17 on a worker of the TESTING cluster (rqlite 10.5.1, 6 repetitions of the load, 5 of the deletion of 200 runs out of 2000): no cost for the speed of the load; deleting finished runs is 2 to 4 times slower with `REFERENCES` and no index on `steps(job_id)`, and +2 % (`deleteRows`) and +7 % (the retention) against the flag alone with the index. **Migration 2** adds: `run_id` of the tables the code deletes together with a run (`run_live`, `run_journal`, `jobs`, `steps`, `step_attempts`, `step_drains`, `run_approvals`, `held_logs`, `lock_waiters`) to `runs(id)`; `steps.job_id` to `jobs(id)`; `(run_id, ordinal)` of `step_attempts` to `steps` (its unique index exists), and **the new index `steps_job` on `steps (job_id)`**. Left out on purpose, decided in the step: `artifacts`, `run_locks` and `run_holds` (they may outlive the run), and every column that holds `''` for "none" (`runs.group_id` and the like): a key cannot hold it. SQLite cannot add a key to a table, so each of those tables is **rebuilt** (new table, copy, drop, rename, the indexes and the triggers made again) in one migration step; the step first counts the rows that have no parent and **stops with the count** if there are any (the copy would fail under `-fk`, and nothing is deleted behind the owner's back); the order of the deletions of the archive and the retention (`core/archive.nim`) already goes children first | `schemav1.nim`: 0 of `REFERENCES`; `steps` has `steps_run_ordinal` and no index on `job_id`; `jobs`, `run_journal`, `step_attempts` and `lock_waiters` have an index that starts with `run_id` | a database of schema v1 with the history of a week (`dbload --prefill-runs`) migrates to 2 with the same counts of rows in every table; one with an orphan row stops with its count and is unchanged; after it a row with no parent is refused and the deletion of a run leaves no child; a test lists every key (`pragma_foreign_key_list`) and fails for a key whose child has no index that starts with its columns (`pragma_index_list`); the time of the deletion in `tools/bench/dbload.nim` is not more than the 10 % of today's that the measurement showed (an index costs 4 % more bytes a run) | nothing (M1 (b) is decided); after M6 so that the tables are rebuilt once |
| **M8** | **The rest of stages 4 and 3**, each its own small branch, in this order of value: the heartbeat of the shim in `/metrics`; the UI page for the terms of keeping; the retry of an archived run as a new run that refers to the old one; the archive of the audit and of the outbox; a table of recovery codes of MFA with the ticket of the login (closes the gap of 6.6). The owner may strike any of them | each is named "not built" in stage 4 or 12.3 | one per item | nothing, but after M5 |
| **M9** | **The checks that never ran** (every "Not run" of this section): a leader killed under the load of the write paths of stage 11 and of M3 and M4 (`tests/integration/trqleader.nim` does not call them); a run of AddressSanitizer and ThreadSanitizer on the files that change; `tests/integration/tm1skeleton.nim` in the TESTING cluster; the recovery of 12.2 (the age of the newest state a backup can restore under writes, the restore of a clean shard, the audit chain, a secret decrypted, a control run, the result against the RPO of 5 minutes and the RTO of 30); `helm rollback`; one entry for the rqlite suites (`nimble testint` and `tools/test/run.sh` select the same files); journal contention with short runs next to a long one (12.2) | listed in stages 4, 5, 7, 9, 11 and 12.2 | the checks themselves; each says what ran, where and when, and what did not | M2 to M5 for the paths they change |
| **M10** | **Closing.** Sections 5.10, 6, 12 and 15 say what is built; `CLAUDE.md` and the specification (D-xx of the database) follow; the line "the migration is complete" is written here with the date and with the list of what was struck by a decision | this document | `tests/unit/tschemav1.nim` keeps 5.10 true | all |

What the plan does **not** contain, on purpose: a separate hot queue of steps, grouping of the writes into batches, and the serial order of `handlePoll` (section 3.1 and stage 8 decided on the numbers that nothing of them is needed).

## 13. What to learn from others and what to avoid

**Taken over:**
- **Temporal:** the live state apart from the immutable history; the archive of history in an object store; a base schema and migrations by version [external].
- **GitLab (CI data decay, tables under 100 GB):** the tables of CI need terms from the first day, or they have to be partitioned later, at several billion rows. `ci_builds` grew to 1.5 TB and 31 indexes and was partitioned only in 2023 [external].
- **Kubernetes (Lease for the heartbeat):** frequent signals of "alive" are not written into a big object and do not go through the common consensus [external]. Events in a store of their own (Gardener, a separate etcd for events) [external] are done here already by VictoriaLogs.
- **Solid Queue:** a small hot table of tasks that are ready, apart from the records of tasks [external].
- **Stripe and brandur:** a key of idempotency and "recovery points" for operations of several phases [external].
- **Transactional outbox:** the event in the same transaction as the change [external].
- **Notion and GitLab:** the key of the shard (the organisation) in every row; no queries across shards [external].
- **rqlite:** batches, `linearizable`, a built-in backup and restore [external].

**Avoided:**
- **Logs and big objects in the database.** At Woodpecker logs are the main growth of the database, and there is no archive at all [external].
- **Tables without terms** (GitLab).
- **Polling a big table** in place of a queue or an outbox.
- **Writing a heartbeat into the consensus** (Kubernetes before Lease).
- **Strong reads** (rqlite).
- **Queued writes for state** (rqlite).
- **One database cluster for different systems.** blobgate and CiNim each get their own rqlite (section 10); the shared mode goes.
- **A schema with no versions** (this project since 2026-11-10).
- **Overwriting the history of attempts** (`steps` now).

## 14. Sources

- rqlite: [Read Consistency](https://rqlite.io/docs/api/read-consistency), [Linearizable reads in 8.32](https://philipotoole.com/faster-reads-same-guarantees-linearizable-consistency-in-rqlite-8-32/), [Performance guide](https://rqlite.io/docs/guides/performance/), [Queued Writes](https://rqlite.io/docs/api/queued-writes/), [Bulk Writes](https://rqlite.io/docs/api/bulk-api/), [Design](https://rqlite.io/docs/design), [rqlite 8.0: large datasets](https://philipotoole.com/rqlite-8-0-large-dataset-support-and-core-feature-upgrades/), [rqlite 9.0: disk usage](https://philipotoole.com/building-rqlite-9-0-cutting-disk-usage-by-half/), [Backup and Restore](https://rqlite.io/docs/guides/backup), [Automatic S3 backups](https://www.philipotoole.com/adding-automatic-s3-backups-to-rqlite/), [CDC](https://rqlite.io/docs/guides/cdc/), [rqlite 9.0 CDC](https://philipotoole.com/rqlite-9-0-real-time-change-data-capture-for-distributed-sqlite/), [FAQ](https://rqlite.io/docs/faq), [rqlite 10.0](https://philipotoole.com/rqlite-10-0-better-clustering-and-better-management/), [Releases](https://github.com/rqlite/rqlite/releases), [issue #3000](https://github.com/rqlite/rqlite/issues/3000), [Jepsen tests of rqlite (third party)](https://github.com/wildarch/jepsen.rqlite/blob/main/doc/blog.md), [Testing read consistency](https://philipotoole.com/testing-rqlite-read-consistency/).
- SQLite: [STRICT tables](https://sqlite.org/stricttables.html), [WITHOUT ROWID](https://www.sqlite.org/withoutrowid.html).
- GitLab: [Pipeline data partitioning](https://handbook.gitlab.com/handbook/engineering/architecture/design-documents/ci_data_decay/pipeline_partitioning), [CI/CD data time decay](https://handbook.gitlab.com/handbook/engineering/architecture/design-documents/ci_data_decay/), [Table size limits](https://handbook.gitlab.com/handbook/engineering/architecture/design-documents/database_size_limits), [Sharding by top-level namespace](https://handbook.gitlab.com/handbook/engineering/data-engineering/database-excellence/database-frameworks/doc/root-namespace-sharding/).
- Temporal: [Persistence](https://docs.temporal.io/temporal-service/persistence), [Archival](https://docs.temporal.io/temporal-service/archival), [History service](https://github.com/temporalio/temporal/blob/v1.23.1/docs/history-service.md).
- Kubernetes: [KEP-589 Efficient Node Heartbeat](https://www.kubernetes.dev/resources/keps/589/), [Leases](https://www.kubernetes.io/docs/concepts/architecture/leases/), [Gardener etcd](https://gardener.cloud/docs/gardener/concepts/etcd).
- Queues and idempotency: [Introducing Solid Queue](https://dev.37signals.com/introducing-solid-queue/), [Solid Queue](https://github.com/rails/solid_queue), [Idempotency keys (brandur)](https://brandur.org/idempotency-keys), [Stripe: idempotency](https://stripe.com/blog/idempotency), [Polling publisher](https://microservices.io/patterns/data/polling-publisher.html).
- Sharding: [Notion: Herding elephants](https://notion.com/blog/sharding-postgres-at-notion), [Buildkite: database migration](https://buildkite.com/docs/pipelines/announcements/database-migration), [Citus: schema sharding lessons](https://www.citusdata.com/blog/2016/12/18/schema-sharding-lessons/).
- Woodpecker: [Database](https://woodpecker-ci.org/docs/administration/database), [3.18 and the migration of logs](https://linuxiac.com/woodpecker-ci-3-18-0-improves-pipeline-logs-and-security/).

## 15. Decisions of the owner, and what is still open

The owner decided on 2026-12-11 and 2026-12-12:

0. **Open:** the load target of a small cluster is postponed (the figures of section 3 stay an estimate).
1. The principles of section 4 are accepted.
2. The bundle is in rqlite (section 5.4).
3. The terms: the archive after 7 days, a run and its archive kept 90 days, an organisation may shorten both (section 5.5).
4. The state of a login is in the memory of the core (section 5.2).
5. The chain of hashes of the audit is needed (section 5.8); `audit_unavailable` only for an outside audit; the counters of the limit on logins move to the memory of the core.
6. Locks stay as in `src/core/joblocks.nim`, with no change of the protocol (section 6.5).
7. The backup is configurable and goes to blobgate by default (section 9). The backup of the database of blobgate is outside this document.
8. The TESTING cluster moves with the configuration carried over (section 12.1).
9. This document is `docs/database.md`, with a Russian mirror in `docs-tr`.

**Open for stage 12 (asked 2026-12-19, the answer unblocks M2 to M7 of section 12.4):**

10. **(a) The authority of the writer. Decided by the owner, 2026-12-19: the new core takes the epoch over; the fenced one exits.** The owner's reminder: Kubernetes runs one replica and kills a core that fails its health check, so the epoch is **only a safeguard for the moment two cores overlap** (a rolling update, a Pod that is cut off but not yet gone), not a mechanism of election or of handover. So it stays small: one row, raised at the start, a condition in the batches that must not be done twice, a fenced core exits (6.7). No lease with a heartbeat, no waiting for the old core, no refusal to start.
11. **(b) The foreign keys. Decided by the owner, 2026-12-19: add them, with the index `steps(job_id)`, in migration 2** (the keys of M7: the children of `runs`, `steps.job_id`, `step_attempts`; not the columns that hold `''`, and not `artifacts`, `run_locks`, `run_holds` unless the step shows they must go with the run). The other way, "the integrity is the code's, remove `-fk`", is not taken.
12. **(c) The export of the audit. Decided by the owner, 2026-12-19: the outbox stays** (the topic `audit_export` of 5.7 is made, and the statuses of pull requests move onto it: M5). The kinds of sinks are M5a: `stdout`, `file` with rotation, `syslog+tcp`, `syslog+tls`, `syslog+udp` (with the warning), `http(s)`.
13. **(d) The tenant of the access tables. Decided by the owner, 2026-12-19: fill it for the rows of an organisation; `''` stays for the rows of the shard** (the deletion and the move of an organisation need it; `deleteOrganization` of `core/schema.nim` then removes the bindings, tokens and credentials of the organisation by it).

