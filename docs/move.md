# Moving the configuration of a shard to schema v1

A how-to for one task: take the configuration of a shard that runs on the old database schema and put it into a new, empty database of schema v1, and take the tables of the storage service (blobgate) to the rqlite of its own (stage 9 of [database.md](database.md), sections 10 and 12.1). The tool is `tools/move/cfgmove.nim`; what it does to each table of the configuration is `moves` in `tools/move/moveconfig.nim`.

**Run on 2026-12-14** against a scratch cluster of two rqlite 10.9.1 nodes (Docker) that held the old schema with a row in every carried table (`tests/integration/tmoveconfig.nim`, and by hand with the commands below). **Also run on 2026-12-14, read-only, on the live TESTING database** (a core of 2026-11-29, through a port-forward to its rqlite): `export` took it (157 rows: 131 API tokens, 4 secrets, 2 users, 3 triggers, one organisation), its file was imported into a scratch cluster of two nodes, and `storage` copied its 35 rows of `storage_*` into the same scratch cluster. Nothing was written to the live database. That database has **no `schema_migrations`** (the core of that day did not write one), which is why `export` looks at the tables and columns and not only at that record. **The move itself was then done in the TESTING cluster** the same day (the section on Helm below). **Not run:** `helm rollback` to the old release, a run of the self-build that decrypts a secret.

## What is carried over, and what is not

Carried over: the organisations; the groups and their policy; the variables of the shard, of an organisation and of a group; the secrets and the keys of organisations, and the sealed master secret (`vault_meta`); users, roles, bindings, teams; directories (LDAP) and providers (OIDC) with their maps; second factors; the logins of a git host; API tokens; registries, deploy profiles, execution profiles; triggers, webhooks, the sinks of the audit; the choice of stores; holds on a scope; the identities of controllers. The list is exact in section 12.1 of [database.md](database.md), and `tests/unit/tmoveconfig.nim` fails when a table of schema v1 is neither in it nor in the list of what is left out.

Not carried over: runs, journals, steps, logs, artifacts and caches (the rows; the objects stay in their stores), deliveries of webhooks, the old audit log, logins under way. The old audit log has no chain of hashes; the new chain starts with one record, `config.import`, which names the last record of the old log (its number and the SHA-256 of its fields).

Secrets are not opened: they stay sealed with the keys of their organisations, and the master secret stays sealed with the master key. The new core must therefore use **the same key service and key** as the old one, or it cannot read them (`/core rekey` moves a vault to another key afterwards).

The file holds sealed secrets and the hashes of passwords and tokens. It is made with mode 0600, and it is deleted when the move is checked.

## What you need

- The old shard's rqlite, reachable by a URL of its HTTP API (a port-forward is a process to start and to stop: stop that one by its PID). The old database must be of the old schema (the schema of 2026-11-29 and of 2026-12-12 are the same): `export` looks at the tables and the columns it reads, and at the record of schema steps, which is either not there (the core of before 2026-12-12 wrote none) or step 1 with the checksum the old release wrote; it says what is wrong if not.
- A new rqlite cluster of schema v1's release, **empty and with new volumes**, and the core of the new release **not started yet**: a core that starts first makes the first administrator and the default profile, and then the import finds rows and refuses. In the chart the core has one replica; scale it to 0 as soon as the release is installed (`kubectl --context <cluster> -n <namespace> scale deploy/cinim-core --replicas=0`), and if it ran, delete the new rqlite's volumes and start it again.
- The tool: `nim c -d:ssl -p:src --outdir:build tools/move/cfgmove.nim`.

## Steps

1. **Stop the changes.** Scale the old core to 0, so that nothing is written to its configuration between the export and the switch. The old rqlite stays up and is not changed by anything below.

2. **Export.**

   ```bash
   build/cfgmove export --rqlite=http://127.0.0.1:4001 --out=config-move.json
   ```

   It prints one line for each table of schema v1 that it fills, with the rows it wrote and the rows the old table had; the output is cut here after four lines:

   ```text
   organizations: 2 rows (organizations has 2)
   groups: 2 rows (groups has 2)
   group_policy: 2 rows (groups has 2)
   variables: 1 rows (shard_variables has 1)
   ...
   written config-move.json (mode 0600; it holds sealed secrets and hashes: keep it secret)
   ```

   Where the two numbers differ, the old table had rows that belong to nothing carried (a variable of a group that is gone): the line says it again at the import. The command refuses to overwrite a file.

3. **Start the new rqlite and import.**

   ```bash
   build/cfgmove import --rqlite=http://127.0.0.1:4002 --in=config-move.json
   ```

   It makes schema v1 (the same steps as the core's start), writes the rows table by table, counts them against the file, and writes one audit record. The output ends:

   ```text
   variables: 1 rows from group_variables, 1 of its rows left out (they belong to nothing that is carried: a group that is gone)
   ...
   done: 36 rows; the audit log has one record, config.import
   ```

   (the 36 is the fixture's; yours is the sum of the rows of the export). A failure in the middle deletes what was written and says so; the database is then as it was, and the command can be run again.

4. **Start the new core** (`kubectl ... scale deploy/cinim-core --replicas=1`). The controllers, the conductors and the Pods of the organisations are made again by the core (D-62).

5. **Check:** a login of an old user; the decryption of a secret (a run that uses one); the start of a run; `:check` of a store; `GET /api/v1/audit` shows `config.import` first. The old rqlite lives until you say to delete it; the way back is to scale the old core up again.

6. **Delete `config-move.json`.**

## The tables of the storage service

blobgate wrote its tables (`storage_*`) into the database of the shard; since stage 5 it has a rqlite of its own (section 10 of [database.md](database.md)). `cfgmove storage` copies them. It runs once, in the same window as the move above, and the same blobgate version must run before and after (the definitions are copied as the old database holds them).

1. Start the new rqlite of `cinim-storage`. blobgate still looks at the old one.
2. **Stop blobgate** (`replicas: 0`). Its uploads wait and repeat; the downtime is minutes.
3. Copy:

   ```bash
   build/cfgmove storage --from=http://127.0.0.1:4001 --to=http://127.0.0.1:4003
   ```

   It makes each table in the target from the definition in the old database, copies the rows in pages of 500, makes the indexes, and compares the number of rows of each table in the two databases. The output ends:

   ```text
   storage_objects: 1200 rows
   storage_sets: 1 rows
   storage_stores: 1 rows
   index storage_sets_free
   done: 1202 rows; the tables stay in the source until you delete them
   ```

   (a fixture's numbers). The tables stay in the old database. A target table that has rows stops the copy before it writes anything; a failure deletes what was written and drops the tables the copy made.
4. Start blobgate with the new address and run `:check` of each store.
5. Only when the owner says: delete `storage_*` from the old database. Until then switching the address back is the way back, and it is enough only while the new tables have accepted no change.
6. Switch on the backup of the new cluster ([database.md](database.md), section 9).

The table `storage_stores` holds the sealed secrets of the stores: blobgate must run with the same module key after the move.

## On a cluster with Helm: what was done in the TESTING cluster on 2026-12-14

The shard was moved **in place**: the same releases (`cinim-shard` and `cinim-storage`), the same namespace, host and organisations; the new rqlite got new volumes, and the old volumes were left as they were. The window was about 25 minutes. The commands, with the names of the cluster and the namespace left out:

```bash
# 0. images of main, pushed to the registry the nodes pull from (build-local.sh; the release of docs/deployment.md is the build Pod)
REGISTRY=<registry>/<owner> tools/image/build-local.sh <tag> core conductor controller ui
# 1. the Secret of the backup, once (docs/deployment.md, "The backup of rqlite"): cinim-rqlite-backup
# 2. stop what writes
kubectl -n <ns> scale deploy/cinim-core deploy/cinim-storage --replicas=0
# 3. the storage release: its own rqlite is made; blobgate is held (see below) so that it does not read an empty catalogue
helm -n <ns> upgrade cinim-storage deploy/charts/cinim-storage --reset-then-reuse-values -f hold.yaml
# 4. export and the copy of the tables of blobgate (port-forwards to the pods of the two rqlites; stop only those processes afterwards)
build/cfgmove export  --rqlite=http://127.0.0.1:<old> --out=config-move.json
build/cfgmove storage --from=http://127.0.0.1:<old> --to=http://127.0.0.1:<storage>
# 5. the shard release on the new images and on a rqlite with a new name, so with new volumes; the core is stopped at once
helm -n <ns> upgrade <shard release> deploy/charts/cinim-shard --reset-then-reuse-values -f new.yaml
kubectl -n <ns> scale deploy/cinim-core --replicas=0
build/cfgmove import --rqlite=http://127.0.0.1:<new> --in=config-move.json
# 6. blobgate is let go, then the core
helm -n <ns> upgrade cinim-storage deploy/charts/cinim-storage --reset-then-reuse-values --set blobgate.nodeSelector=null
kubectl -n <ns> scale deploy/cinim-core --replicas=1
```

`hold.yaml` is `blobgate.nodeSelector` with a label that no node has, and `new.yaml` is `image.tag`, `rqlite.fullnameOverride: rqlite-v1` and `rqliteUrl: http://rqlite-v1`.

What it showed, and what to do the same way:
- **`--reset-then-reuse-values`, not `--reuse-values`.** `--reuse-values` keeps the old values and does not add the defaults of keys that the new chart has (`backup` here), so the chart fails with a nil pointer. `--reset-then-reuse-values` (Helm 3.14 and later) takes the defaults of the new chart and puts the values you gave over them. A `helm upgrade --dry-run=server` and a comparison of the rendered manifests with `helm get manifest` showed what would change before anything did.
- **blobgate is held, not stopped.** The chart refuses `blobgate.replicas: 0` (the schema says at least 1), and blobgate 0.18.0 on an empty catalogue could remove the blocks of objects it does not know. A `nodeSelector` that no node satisfies keeps its Pod Pending until the catalogue is copied. The new blobgate (0.18.0 over the catalogue of 0.14.0) added its columns at start, and `:check` of the store passed with its 33 objects.
- **The core starts the moment the release is applied** (one replica, fixed in the chart), and a core that reaches an empty database makes the first administrator, after which the import refuses it. It was stopped within seconds of the upgrade and never ran (its Pod was Terminating before its container had started); if one does run, delete the volumes of the new rqlite and start it again.
- **The new rqlite name makes new volumes** (`storage-rqlite-v1-N`); the old ones (`storage-rqlite-N`) stay with their data for the way back (`helm rollback` to the revision before; not tried) until you say to delete them. The old rqlite is stopped by the upgrade itself.
- **A transient error in the Raft log of the new cluster.** For about two minutes after the import the leader logged `failed to appendEntries ... i/o timeout` to one follower, which then applied the entries and caught up (all three nodes at index 63). It was not seen again. Not understood: it may be the first large entries (the import is written in requests of 100 rows) on a slow volume.
- **The restore drill had two faults that only a cluster showed, now fixed:** its restoring node was given the data directory as an argument, and the image adds its own (`arguments after data directory are not accepted`); and its root filesystem is read-only while rqlite writes the downloaded backup into `/tmp` (`read-only file system`). `tests/support/chartcheck.py` sees both now.
- **A change reached the backup 591, 524 and 544 seconds after it was made** (the drill's marker; the interval is 300 s), so more than one interval, which the drill allows for (it waits up to 25 minutes in all, two uploads). Why it is more than one interval is not known (rqlite uploads when it sees a change, and the leader does it; not looked into). The third drill, after the two faults above were mended, **passed**: integrity ok, 51 tables, step 1 restored and live, the marker, the two rows of `vault_meta`, the chain of the audit.

Checked after the start: the core opened the master secret with the same key (`the master secret is kept in the database, sealed by the key ...`); the administrator's token worked (the tokens were carried); the organisation, its four secrets (names), its three triggers and the audit record `config.import` were there; the controller and the conductor of the organisation were made again by the core; the first backup of the new rqlite (41 kB) reached the store through the S3 door. **Not checked:** the decryption of a secret by a run (no run was started by hand: a script is read from a repository now, and the poll trigger starts the self-build when it looks), and the way back (`helm rollback`).

## When it refuses

| Message (start) | Meaning | What to do |
|---|---|---|
| `this database is not of the old schema (the table X is missing` or `has no column Y)` | the URL is another database, or the core that wrote it is older than the schema of 2026-11-29 | check the URL; run the last release of the old core on it first |
| `this database has a record of schema steps that is not the old release's` | its `schema_migrations` has a step 1 with another checksum, or more steps | run the last release of the old core, so that it brings the schema there; or this is already schema v1 |
| `the file was made for another schema v1` | the file was exported by a build with another schema v1 | export again with the build you import with |
| `the table X of the new database already has N rows` | the target is not empty (the core started on it, or a move already ran) | delete the volumes of the new rqlite and start it again |
| `the move failed and what it had written was deleted` | a write was refused (the rest of the message says why) | read the message; the database is empty again; run it again |
| `<file> exists: not overwritten` | `export` does not overwrite | remove the file or pick another name |
| `the database has no storage_ tables` | the `--from` URL is not the database blobgate wrote into, or the tables were deleted | check the URL |
| `the table X of the target already has N rows` | the copy of the storage tables goes into empty tables | blobgate wrote to the target already, or a copy ran: look at what the target holds before deleting anything |
| `the table X has a BLOB column` | the copy carries rows through JSON, which has no bytes | this is a change to the tool, not to the data: ask for it |
| `the copy failed and what it had written was taken back` | a write was refused (the rest of the message says why) | read the message; run it again |
