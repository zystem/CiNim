# The load on the database of a shard

How much of the database one shard uses for a run, how many runs a day it takes, and what was changed because of it. A reference and a how-to for the tool `tools/bench/dbload.nim`; the plan and the decisions are in [database.md](database.md), sections 3 and 12.

**Run on 2026-12-14**, on a workstation (32 cores that other work shared, 31 GiB), rqlite 10.9.1 in Docker with its data in RAM, three nodes behind `tools/test/rqproxy.nim` (or one), the tool on the same machine. **Not run:** a real core process, a cluster, real disks, a network between the nodes, hours of load (the soak of NFR-013 is another tool), and the work of a core that the tool does not do (webhooks, the audit export, the statuses of pull requests, the archive of section 5.5). The numbers say what this machine did; a cluster with a disk that fsyncs and a network will be slower for each write, and by how much is not known.

## What the tool does

```bash
nim c -d:ssl -p:src --outdir:build tools/bench/dbload.nim
build/dbload --rate=1.2 --duration=120 --steps=20 --nodes=3 --json=build/dbload.json
```

It makes runs arrive at `--rate` runs a second (an open loop: a run that finds every conductor busy waits, and the wait is measured) and takes each through its life with **the calls of the core itself**, not a model of its SQL: `createRun`, `grantLease`, the host calls of an executor (`params`, `job_sh`, `park`), `handlePoll` of a controller that claims the steps and reports them running and ended, `recordShimState` and the log bookkeeping of the shims, `handleFinish`. Three kinds of thread, as in a shard: *conductors* (`--workers`), each leading one run at a time (it leases the run for every step, makes the step, parks, waits for its end, leases again and takes the result); *shims* (`--shims`) that write what the Pods write; *controllers* (`--orgs`, one for each organisation) that poll, claim and report. A step takes no time of its own (`--step-ms` adds some), so what is measured is the database and the code over it.

| Option | Default | Meaning |
|---|---|---|
| `--rate` | 1.0 | runs a second |
| `--duration` | 60 | seconds of arrivals; the runs that came are then finished (for up to 120 s) |
| `--steps` | 20 | steps in a run |
| `--workers`, `--shims` | 32, 16 | conductors, and threads that act as shims |
| `--orgs` | 1 | organisations, each with a controller of its own and a profile |
| `--nodes` | 3 | nodes of the scratch cluster that the tool starts (Docker, or `rqlited` through `CINIM_RQLITE_BIN`); `--url` loads a database that is there already |
| `--poll-ms` | 100 | how long a controller sleeps after a poll that had nothing (the core's controller polls every second, and the push channel makes it wake for work) |
| `--prefill-runs` | 0 | finished runs with their steps, attempts and journal, written first: the history that 7 days leave |
| `--micro` | off | no runs: the cluster is only written to, by 1 to 128 clients that send 1, 20 or 200 `INSERT`s in a request, 5 s each (`--duration`) |
| `--json` | none | the report as JSON |

The report has, for each call, how many were made, how many failed, and the mean, p50, p95, p99 and maximum in milliseconds; the runs a second that were done; **the entries the Raft log took** (the commit index of the leader, before and after), the requests and the statements rqlite counted (`/debug/vars`), the size of the database, the snapshots and the longest one, the changes of the leader. `tests/integration/tdbload.nim` builds the tool and runs a small load, so that it does not rot.

## What a run costs

Of a run of 20 steps, the same at every rate (the writes are the core's own, nothing in them depends on the load):

| What | Per run | Per step |
|---|---|---|
| Entries of the Raft log (write requests) | **267** | 13.4 |
| Statements in them | 551 | 27.6 |
| Requests to read | 670 to 830 (at 3 and at 1.2 runs a second) | 34 to 41 |
| Rows in rqlite before the archive | 11.7 KB | 0.6 KB |

An idle controller writes nothing (a poll that has nothing to give up is a read; see "What was found").

## What the cluster takes

Three nodes, 20 steps a run, one organisation unless it says more:

| Asked | In a day | Done | `grantLease` p95 | `job_sh` p95 | `handlePoll` mean / p95 | Raft entries a second |
|---|---|---|---|---|---|---|
| 0.023 runs/s | 2 000 | 0.02 | 8.7 ms | 5.2 ms | 6.1 / 12 ms | 6 |
| 1.2 | 100 000 (the average of NFR-006) | 1.17 | 14.6 ms | 5.4 ms | 13.6 / 30 ms | 312 |
| 3 | 260 000 | 2.68 | 32 ms | 8.9 ms | 112 / 168 ms | 716 |
| 6, 8 organisations | 520 000 | 3.6 | 253 ms | 30 ms | 235 / 1 114 ms | 960 |
| 12, 8 organisations | 1 million | **4.0** | 278 ms | 26 ms | 187 / 1 131 ms | 1 068 |

(The last row is of an earlier set of measurements with a controller that polled every 2 ms when it had nothing to do; the others have the poll interval of 100 ms.) **The ceiling of this machine is 3.6 to 4 runs a second, about 350 000 runs a day**: the average of NFR-006 (100 000 a day, 1.2 runs a second) is done with room to spare, and **the peak of NFR-006, ten times the average, is not reached**. At the ceiling the nodes use their CPU (read with `docker stats` and `top` while a load with the 2 ms poll ran, so a little more than the poll of 100 ms takes: one node alone took 3.4 cores for 4 runs a second; at 1.2 runs a second the leader took about 1.1 cores and each follower about 0.5; at 3 runs a second the leader about 2; each node under 90 MiB of memory); the Raft log is not what stops it (the writes alone below). A single organisation reached about 2.7 to 3 runs a second: its controller applies the reports of a poll one after another, and eight organisations did better, not eight times better.

Other profiles at 3 runs a second:
- **One node** (the smallest installation, NFR-012): 2.97 runs a second done, `handlePoll` 10.8 / 20 ms, `job_sh` p95 3.9 ms: faster than three nodes, which pay for the replication and for the forwarding of a write to the leader.
- **With the history of a week** (14 000 runs of 20 steps, 185 MB, written first): 2.60 done, `handlePoll` 121 / 256 ms, the same as without it (121 / 227 ms); the longest snapshot 126 ms against 40 ms. The claim does not get slower with 280 000 rows of steps in the table.

### The writes alone (`--micro`)

What the cluster takes when it is only written to, after the change to the client below (a request of N statements is one transaction, one Raft entry). Three nodes; one node is faster (one client: 0.4 ms, 2 277 requests a second; 32 clients: 13 197).

| Clients x statements a request | Requests/s | Statements/s | p50 | p95 |
|---|---|---|---|---|
| 1 x 1 | 1 098 | 1 098 | 0.9 ms | 1.2 ms |
| 8 x 1 | 7 274 | 7 274 | 1.0 ms | 1.6 ms |
| 32 x 1 | 11 444 | 11 444 | 2.3 ms | 3.2 ms |
| 128 x 1 | 5 061 | 5 061 | 10.2 ms | 13.2 ms |
| 1 x 20 | 702 | 14 037 | 1.3 ms | 1.8 ms |
| 8 x 200 | 558 | 111 551 | 11.0 ms | 18.6 ms |

At about 270 entries a run the Raft log alone would take 40 runs a second. It does not, because the CPU of the nodes goes before it.

## What was found, and changed

1. **Every call to rqlite took 43 ms more than it had to.** `std/httpclient` writes the head of a request and its body in two calls; with Nagle's algorithm the second waits for the acknowledgement of the first, and rqlite, which wants the body before it answers, makes the other side wait 40 ms for it. A single write took 42.9 ms to one node on the same machine (23 a second for a client, 660 with 32 clients) and 1.4 ms when it was written in one piece. `RqClient` sets `TCP_NODELAY` after each request now (`src/common/rqlite.nim`; the `level` of `setSockOpt` must be `IPPROTO_TCP`: with the default level the call fails with "Permission denied" on a socket that was not asked for it). A write is 0.9 ms (1 098 a second for a client), 11 444 a second for 32 clients. `tests/integration/trqlitelatency.nim` fails without it. The fault needs a connection that is kept and a body in the request (the kernel acknowledges the first segments of a new connection at once: a POST on a new connection 0.1 ms, on a kept one 41 ms, measured the same day), so of the other clients of `std/httpclient` only the shim's `DirectClient` (the parts of an upload, `src/shim/directclient.nim`) had it; the rest make a new connection for each call or send no body. The setting is `src/common/httpnodelay.nim` now, used by both, and `tests/unit/thttpnodelay.nim` fails without it.
2. **A poll that had nothing to do wrote.** `dueDrains` ran its `UPDATE` that gives up old drains on every poll, and a write that changes nothing is still an entry of the Raft log: one for each poll of each controller. It looks for such a drain first now (`src/core/drains.nim`), and `tests/integration/tdrains.nim` counts the requests to execute.
3. **The proxy of the tests added the same 40 ms** (`tools/test/rqproxy.nim` did not set `TCP_NODELAY` on either leg) and `tests/unit/trqproxy.nim` fails without it. The calls of every integration test were slower by that.

## The cost of deleting a run: `tools/bench/fkarchive.nim`

The tool writes `--runs` finished runs of `--steps` steps (as `--prefill-runs` of `dbload` does) into a cluster of its own and deletes the oldest `--delete` of them with the code of the core, in the two ways of the archive: `deleteRows` (the rows after an export) and then the run row, and the retention in one transaction (the 10 statements of `deleteRun`). It reports the mean, p50, p95, p99 and maximum of the time of each, and how many keys the schema has.

```bash
nim c -d:ssl -d:release -p:src --outdir:build tools/bench/fkarchive.nim
build/fkarchive --runs=3000 --delete=300 --steps=20 --nodes=3 --json=build/fkarchive.json
```

It was made to measure what the foreign keys of step M7 cost (database.md 12.4); the numbers are in the row of M7 there.

## Journal contention: `tools/bench/journalcontention.nim`

**What it asks** (database.md 12.2, "Journal contention"): the core has one lock for the run journal (`journalLock` in `core/journaldb.nim`), held for the whole call to the database. Does one run that appends a lot slow the short runs next to it? The tool starts a cluster of its own (three nodes, as `trqleader` does) and runs two scenarios one after the other: 4 threads of short runs (`createRun`, then 20 records of 200 B with `appendRow`, then the next run), alone, and with one more thread that appends 2000 B records to one run with no pause.

```
nim c -d:ssl -p:src --outdir:build tools/bench/journalcontention.nim
build/journalcontention --seconds=15 --json=build/journalcontention.json
```

**What was measured** (2026-12-21, this workstation, 15 s a scenario, rqlite 10.9.1 in containers with the data in RAM (`/dev/shm`), so no `fsync` is waited for):

| Tree | Scenario | Appends of the short runs | p50 | p95 | p99 | max | Appends of the long journal |
|---|---|---|---|---|---|---|---|
| before step M3 (`27e7739`, the whole journal read for each record) | short runs alone | 438 /s | 2.3 ms | 50 ms | 151 ms | 285 ms | |
| | with one long journal | **4 /s** | 2.3 ms | **7 738 ms** | 14 955 ms | 14 955 ms | 51 /s |
| now (step M3, a record costs one call) | short runs alone | 890, 873, 885 /s | 1.1 ms | 25 to 28 ms | 79 to 81 ms | 144 to 170 ms | |
| | with one long journal | **119, 79, 191 /s** | 1.1 ms | 22 ms | 227 to 2 445 ms | 5 063 to 9 162 ms | 650 to 689 /s |

The lock of the core, read on `/metrics` (`cinim_journal_lock_*`, built at step M9): a caller waited **3.3 ms** for it on average with the short runs alone and **5.1 ms** with the long journal, and it was held 1.1 to 1.3 ms for each record.

**What it says.** Step M3 doubled what the short runs append (438 to about 880 a second) and took the long journal from a stall (the short runs' p95 of 7.7 s) to a delay, but **one long journal still cuts the appends of the short runs by 4.5 to 11 times** and gives some of them a wait of 5 to 9 seconds: the lock is not fair, the long thread takes it again as soon as it lets it go. The median does not move (1.1 ms): most appends are not delayed, a few wait very long. So the p50 of a short run's journal is as good as it was, and the **tail** is what suffers. The lock is held for the call to the database, whose own time (1 ms) is the floor.

**What was built** (the owner said yes, 2026-12-21): **a lock for each run.** The order of the records matters inside one run and nowhere else, so `appendRow` takes one of 1024 locks chosen by the hash of the id of its run (`journalShard`, `withRunLock` in `core/journaldb.nim`), and the table of positions has a small lock of its own that is never held across a call to the database. What the database guards (the compare-and-swap of step M3) does not depend on the lock. First with 64 locks: the p99 fell to 3.5 ms but a run that shared the long journal's lock still waited up to 3 s (the lock is not fair, the long thread takes it again as soon as it lets it go); with 1024 a given run shares it once in a thousand.

| Tree | Scenario | Appends of the short runs | p50 | p95 | p99 | max | Appends of the long journal | Wait for the lock |
|---|---|---|---|---|---|---|---|---|
| now, one lock | short runs alone | 873 to 890 /s | 1.1 ms | 25 to 28 ms | 79 to 81 ms | 144 to 170 ms | | 3.3 ms |
| | with one long journal | 79 to 191 /s | 1.1 ms | 22 ms | 227 to 2 445 ms | 5 063 to 9 162 ms | 650 to 689 /s | 5.1 ms |
| a lock for each run (1024) | short runs alone | 2 164 to 2 245 /s | 1.6 ms | 2.4 to 2.6 ms | 3.0 to 3.4 ms | 147 to 241 ms | | 0.000 to 0.007 ms |
| | with one long journal | **1 780, 1 871, 973 /s** | 1.8 to 2.2 ms | 2.7 to 3.3 ms (10 ms once) | 3.3 to 4.2 ms (16 ms once) | 301 to 1 947 ms | 269 to 536 /s | 0.011 to 0.112 ms |

The run with 973 appends a second had the same lock waits and a held time per call of 3.8 ms against 1.9 ms: the database was slower for that minute, not the lock. What is left in the tail (a maximum of 0.3 to 1.9 s with the long journal, 0.15 to 0.24 s alone) is the database itself. The short runs alone write 2.4 times more than with one lock for the core, since four runs no longer queue behind each other. The long journal writes 269 to 536 a second here against 650 to 689 before: it shares the one leader's Raft log with the short runs now, which it did not do while they waited for the lock.

**What it does not say.** One machine, 15 seconds, one run of the "before" tree and three of each of the others (a first run with a lock for each run, with 64 locks and a machine that was slower for that minute, wrote 627 and 517 appends a second and is not in the table); storage in RAM, which is **not representative** (a disk that is waited on, `fsync` of a Raft log, makes each call longer and the wait for the lock longer with it, so the effect is likely larger there, not smaller; not run); one core process (the threads share the lock; two cores would not, and only one writes). A long journal of 650 records a second is more than any real pipeline writes: it is the worst case, and the test of the question, not a forecast of a load.

## What is decided about the options of section 3.1 of database.md

- **The state of the shim in memory** (4): built at stage 3 (`core/shimmem.nim`); stays.
- **A separate queue of steps `step_queue`** (5): **not built.** A claim does not get slower with the history of a week in the tables (the numbers above), and the queue is a table more to keep right. Revisit it when `handlePoll` p95 grows with the number of steps in the table, which it did not do up to 280 000 steps.
- **Grouping of the writes into batches** (6): **not built.** A request of 20 statements costs 1.3 ms against 0.9 ms for one, so a batch would pay, but the Raft log takes 40 runs a second and the nodes' CPU stops the shard at 4. What would pay is fewer reads: 670 to 830 requests to read for a run (34 to 41 a step) are most of the work, and which of them are needed has not been looked at. The reports of one poll applied together in one batch would take the serial order out of the controller (a single organisation 2.7 to 3 runs a second); that is a change of `handlePoll`, not of the client, and not done.

## What it does not say

The load is of a core's writes and reads with steps that take no time; a real step of seconds or minutes needs more runs at the same time (more conductors, more places in `pod_limit`), which the tool does by `--workers` and `--step-ms`, not measured here. The peak of NFR-006 needs more than this machine gave: a bigger leader (CPU), the reads cut, or more shards (D-02). The soak of 72 hours (NFR-013) runs the real core against a cluster and is the place to look for what a long load shows (memory, the snapshot of a database of gigabytes).
