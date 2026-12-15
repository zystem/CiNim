# Moving the configuration of a shard to schema v1

A how-to for one task: take the configuration of a shard that runs on the old database schema and put it into a new, empty database of schema v1, and take the tables of the storage service (blobgate) to the rqlite of its own (stage 9 of [database.md](database.md), sections 10 and 12.1). The tool is `tools/move/cfgmove.nim`; what it does to each table of the configuration is `moves` in `tools/move/moveconfig.nim`.

**Run on 2026-12-14** against a scratch cluster of two rqlite 10.9.1 nodes (Docker) that held the old schema with a row in every carried table (`tests/integration/tmoveconfig.nim`, and by hand with the commands below). **Also run on 2026-12-14, read-only, on the live TESTING database** (a core of 2026-11-29, through a port-forward to its rqlite): `export` took it (157 rows: 131 API tokens, 4 secrets, 2 users, 3 triggers, one organisation), its file was imported into a scratch cluster of two nodes, and `storage` copied its 35 rows of `storage_*` into the same scratch cluster. Nothing was written to the live database. That database has **no `schema_migrations`** (the core of that day did not write one), which is why `export` looks at the tables and columns and not only at that record. **Not run:** the move itself in the TESTING cluster (the new release, the new volumes, the switch), a core or blobgate started on the result, the Helm steps.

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
