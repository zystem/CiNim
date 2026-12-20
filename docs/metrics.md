# Step metrics

Every step (build Pod) has three sources of metrics. The first one is always on, the others are switched on in Lua.

| Level | What | What the image and the application must provide | How to enable |
|---|---|---|---|
| 1. Container | CPU, throttling, memory (current and peak), limit, OOM kills, processes, threads, descriptors, disk | nothing | always |
| 2. Runtime | JVM: heap, GC, threads (read from `hsperfdata`) | a JVM with PerfData enabled (the default) | `metrics = {runtime = "jvm"}` |
| 3. Application | any metrics the application serves over HTTP itself | the application listens on a loopback port | `metrics = {scrape = {...}}` |

The shim does not link or contain language runtimes (JVM, Go, Python, Node): it reads only kernel files and HTTP responses. Whatever
is needed for metrics inside the application is added to the application itself (see "What the application needs").

## Lua syntax

```lua
ci.single["a"] {
  image   = "maven:3.9-eclipse-temurin-21",
  metrics = { runtime = "jvm" },                             -- default for all steps of the job
  steps   = {
    step.sh["1"] { cmd = "mvn -B verify" },                  -- inherits the job's declaration
    step.sh["2"] {                                           -- replaces it entirely
      cmd = "java -jar target/it.jar",
      metrics = {
        runtime = "jvm",
        scrape = {
          { url = "http://127.0.0.1:9404/metrics", name = "exporter", interval = "10s",
            include = { "jvm_*", "http_server_requests_*" } },
          { url = "http://127.0.0.1:8080/debug/vars", name = "gopprof", format = "expvar" },
        },
      },
    },
    step.sh["3"] { cmd = "make lint", metrics = false },     -- this step has level 1 only
  },
}
```

Fields of `ScrapeSpec`:

| Field | Meaning |
|---|---|
| `url` | only `http://127.0.0.1:<port>/...`, `http://localhost...` or `http://[::1]...`: the shim polls the Pod it runs in and nothing else |
| `name` | name of the source, `[a-z][a-z0-9_]*`, up to 32 characters; `app1`, `app2`... by default |
| `format` | `prometheus` (default) or `expvar` (Go `/debug/vars`) |
| `interval` | `1s`..`5m`, seconds or a string (`"10s"`, `"2m"`); 15 s by default |
| `timeout` | `1s`..`interval`; the smaller of `interval` and 5 s by default |
| `include` | metric names, `*` as a wildcard; empty = all |

Limits (checked in the sandbox before the step starts; a violation is a script error): at most 4 sources per step, at most 32 `include`
patterns, a pattern of up to 128 characters. The shim takes at most 200 series from a source and reads at most 1 MiB of a response.
Labels (`{area="heap"}`) are dropped, values of one metric with different labels are summed, `NaN`/`Inf` are ignored. The declaration is
written to the run journal (PIP-003) in canonical form, so the same script always gives the same bytes.

If a declaration is broken or a source does not answer, the step's command still runs: metrics cannot stop it. An unavailable source
shows in the metric `cinim_step_scrape_up{source="..."}` (0/1).

## What the application needs

The platform adds nothing to the image and does not change the application. If level 2 and 3 metrics are needed, they are enabled in the
image or the application, **not in the shim**:

**JVM (level 2, `runtime = "jvm"`).** The shim reads `/tmp/hsperfdata_<user>/<pid>`, the same file `jstat` reads. Nothing has to be
installed, but:
- PerfData counters must be on (they are by default; `-XX:-UsePerfData` turns them off);
- the JVM must run as the same user as the shim (`runAsUser: 1000` in the Pod) and they must share `/tmp`;
- the metrics are only what PerfData provides (heap/GC/classes/threads). For everything else (connection pools, custom metrics) add a
  JMX exporter or Micrometer and a `scrape` (level 3).

**JVM, level 3.** Any option that opens a loopback port:
- the [Prometheus JMX exporter](https://github.com/prometheus/jmx_exporter) as `-javaagent:jmx_prometheus_javaagent.jar=127.0.0.1:9404:config.yaml`
  (the jar goes into the image);
- Micrometer / Spring Boot Actuator `/actuator/prometheus` (listen on loopback in the test profile).

**Go.** Nothing can be read from inside the process without the application's help, so there are two ways:
- `format = "expvar"`: the application imports `_ "expvar"` and listens on loopback (`http.ListenAndServe("127.0.0.1:8080", nil)`);
  the shim converts `memstats` and numbers into `go_*`;
- [client_golang](https://github.com/prometheus/client_golang) with its own `/metrics` and `format = "prometheus"`.

**Python, Node.js, .NET, Rust and others.** Their Prometheus client library is needed (`prometheus_client`, `prom-client`,
`prometheus-net`, `metrics-exporter-prometheus`...); the application opens a loopback port and the step declares a `scrape`.

If the application needs a library, it is installed in its own image. Runtimes are **not linked statically into the shim** and no agents
are injected into foreign processes: this keeps the shim at about 0.5 MiB and creates no dependency on the JVM/Go version.

## What is visible from outside

Prometheus polls **only the core**: `GET /metrics` (Prometheus format 0.0.4). Step Pods are short-lived and are not polled, so there are
no per-Pod series, only aggregates. The shim sends its numbers to the core with its heartbeat (every 5 s and on every event).

The endpoint can be turned off in Helm (`metrics.enabled: false`, on by default; it sets `CINIM_METRICS=false` for the core): the route is then a 404. The router has the same switch (`ROUTER_METRICS`). The charts create the scrape objects of the Prometheus or the VictoriaMetrics operator with `metrics.monitor.enabled` (docs/deployment.md).

| Metric | What |
|---|---|
| `cinim_component_up{kind,id}`, `cinim_component_last_seen_seconds` | state of the components (controller, executor, shim, rqlite, log circuit) |
| `cinim_shim_states`, `cinim_shim_heartbeat_oldest_seconds`, `cinim_shim_silent` | the heartbeats of the shims, as numbers and not as a series for each Pod: how many steps the core holds a shim state for (the steps running now), how many seconds ago the oldest of their last heartbeats was (0 when there is none), and how many of them are older than the limit of the component check (30 s: a step that has gone quiet; the liveness check of the profile may allow longer). The state lives in the memory of the core (`core/shimmem.nim`), so a restart empties it and the numbers climb back with the next heartbeats (5 s) |
| `cinim_journal_lock_acquisitions_total`, `cinim_journal_lock_wait_seconds_total`, `cinim_journal_lock_held_seconds_total` | the locks of the run journal in the core (docs/database.md 6.2; one of 1024 for each run, summed): how often one was taken, how long callers waited for it and how long it was held (the whole call to the database is made under it). The wait divided by the acquisitions is what one append costs in queueing: near 0 when runs do not share a lock; a rise means a long journal and other runs on one lock, or a slow database (the held time rises with it) |
| `cinim_steps{state}`, `cinim_runs{state}` | number of steps and runs by state |
| `cinim_unread_pods{namespace}` | finished step Pods kept 14 days because core could not read their result or log (an alert in `GET /api/v1/alerts`) |
| `cinim_launch_gate_open` | 1 if the launch gate is open (RUN-015) |
| `cinim_rqlite_nodes`, `cinim_rqlite_nodes_reachable`, `cinim_rqlite_has_leader` | the nodes of the shard's rqlite as `/nodes` lists them, those it says are reachable, and 1 when a reachable node leads. The core reads the nodes itself on each scrape (rqlite has no Prometheus endpoint, `docs/database.md` section 9): `cinim_rqlite_nodes 0` means the cluster could not be asked |
| `cinim_rqlite_node_up{node}`, `cinim_rqlite_node_leader{node}` | 1 when the core read the node's `/status` and `/debug/vars`; 1 when the node says it is the Raft leader |
| `cinim_rqlite_db_size_bytes{node}`, `cinim_rqlite_db_pages{node}`, `cinim_rqlite_db_freelist_pages{node}` | the SQLite file of the node and what a `VACUUM` would give back |
| `cinim_rqlite_raft_apply_lag{node}`, `cinim_rqlite_raft_commit_index{node}` | Raft entries committed and not yet applied to the node's database; the commit index |
| `cinim_rqlite_snapshots_total{node}`, `cinim_rqlite_last_snapshot_create_ms{node}` | snapshots since the node started, and how long the last took to create (writes wait while it is made) |
| `cinim_rqlite_leader_changes_total{node}`, `cinim_rqlite_leader_not_found_total{node}` | elections the node has seen, and requests it refused for lack of a leader |
| `cinim_rqlite_backup_uploads_ok_total{node}`, `cinim_rqlite_backup_uploads_failed_total{node}`, `cinim_rqlite_backup_last_upload_bytes{node}` | the uploads of the backup (the leader makes them, and only when something changed) |
| `cinim_rqlite_restore_drill_last_ok`, `cinim_rqlite_restore_drill_last_success_timestamp_seconds`, `cinim_rqlite_restore_drill_backup_lag_seconds` | the daily check that the backup can be restored (`docs/database.md` section 9): 1 or 0 for the last drill that ended (absent until one has), when the last good one ended (0: none yet), and the seconds from its marker to the upload that held it |
| `cinim_rqlite_auto_vacuums_total{node}`, `cinim_rqlite_auto_vacuums_failed_total{node}` | the automatic `VACUUM`s (`-auto-vacuum-int`, once a day in the chart) |
| `cinim_archive_overdue_runs` | finished runs that were not written to the store of the history more than a day after their term (`archive_after_days`): the store does not answer, the organisation has none, or the chain of a journal does not check. **An alert: a value above 0 for more than an hour** (`docs/archive.md`, "What to do") |
| `cinim_archive_exported_total`, `cinim_archive_export_failed_total`, `cinim_archive_chain_broken_total` | counters since the core started: runs written to the store; exports that did not end (the store did not answer, or the object did not read back); runs not exported because the chain of their journal does not check |
| `cinim_runs_deleted_total`, `cinim_archives_deleted_total` | counters since the core started: runs deleted at the end of their term, and the archive objects among them |
| `cinim_audit_overdue_events` | events of the audit that were not written to a store more than a day after they were due (a week short of their term): the shard has no store for the purpose `audit`, or it does not answer; the term deletes them in a week (docs/archive.md, "The archive of the audit") |
| `cinim_audit_segments_written_total`, `cinim_audit_segments_failed_total`, `cinim_audit_chain_broken_total`, `cinim_audit_pruned_unarchived_total` | counters since the core started: segments of the audit written; segments the store did not take or that did not read back as written; segments not written because the chain of their events does not check; events deleted at the end of their term with no exported copy in a store |
| `cinim_inflight_steps` | steps whose shim is currently reporting |
| `cinim_inflight_<name>_sum` / `_max` | over the steps in flight: `cpu_throttled_seconds`, `memory_bytes`, `memory_peak_bytes`, `process_rss_bytes`, `pids`, `io_read_bytes`... |
| `cinim_finished_steps_total`, `cinim_step_cpu_seconds_total`, `cinim_step_oom_kills_total` | counters over finished steps |
| `cinim_inflight_app_metric_sum{source,metric}` | application metrics (`metrics.scrape`) and JVM (`source="jvm"`), summed over the steps in flight |
| `cinim_inflight_scrape_up{source}` | 1 if the endpoint answers for every step in flight |
| `cinim_stream_peers`, `cinim_stream_unacked_frames` | the push channel (docs/conductors.md section 12): controllers connected, numbered frames sent and not yet acknowledged (summed over the workers) |
| `cinim_stream_workers`, `cinim_stream_queued_messages` | the workers of the hub; messages waiting in their queues (near zero when the pool keeps up) |
| `cinim_stream_frame_wait_seconds` | histogram: from a frame being read from the socket to a worker starting on it - the queue of the pool |
| `cinim_stream_frames_total{direction,kind}` | frames of the channel by direction (`in`, `out`) and kind (`report`, `ping`, `work`, `resync`, and the conductors' `hello`, `call`, `lease`, `reply`, `other`) |
| `cinim_stream_report_seconds`, `cinim_stream_push_seconds` | histograms: the time to take in a report and answer it; the time to look at one controller for work |
| `cinim_stream_kick_wait_seconds` | histogram: from a kick (a step made, a limit changed) to the worker of the organisation looking at it - the delay a pushed step meets inside the core |
| `cinim_stream_busy_seconds_total` | time the workers spent handling frames and kicks, summed; its rate divided by `cinim_stream_workers` is the share of the time the pool is busy (near 1: it is the bottleneck) |
| `cinim_stream_conductors` (conductors connected), `cinim_stream_pushed_runs_total` (runs leased to conductors by push), `cinim_stream_pushed_steps_total`, `cinim_stream_resent_frames_total`, `cinim_stream_requeued_steps_total`, `cinim_stream_send_failures_total`, `cinim_stream_dropped_peers_total{reason}` | steps pushed; frames sent again; steps taken back from a controller that went away; refusals of the socket; controllers dropped (`replaced` by a newer session, or `silent`) |
| `cicd_process_rss_bytes{service="core"}` | memory of the core itself |

Details per component: `GET /api/v1/components`. The totals of a step (peak memory, CPU seconds, number of OOM kills) are written to its
state in the memory of the core (`core/shimmem.nim`, field `res`) and to the last line of the Pod log, so they survive the end of the step. An OOM kill is
the step's own failure, reason `oom_killed` (no retry). A Pod evicted by the kubelet because it used more ephemeral storage than its own limit is
the step's own failure too (reason `ephemeral_storage_exceeded`, no retry); an eviction because the node ran short of resources ("The node was low
on resource: ephemeral-storage") is the cluster's doing and is handled as an infrastructure loss (D-28). The text that Kubernetes gave is kept
(`steps.pod_reason`, `steps.pod_message`, shown in the run's steps). Modern Kubernetes (1.28 and later, cgroup v2) kills the whole container at once on
memory exhaustion, together with the shim: the verdict then comes from the Pod status (`OOMKilled`, exit code 137), not from the shim. If
the shim is alive (older nodes, cgroup v1), it sees the OOM counter rise in the cgroup itself and reports the same reason.

### JVM metrics (`runtime = "jvm"`)

The shim reads HotSpot counters from the file `/tmp/hsperfdata_<user>/<pid>` (the `jstat` format), without an agent or JMX:
`jvm_threads_current`, `jvm_threads_daemon`, `jvm_classes_loaded`, `jvm_heap_used_bytes`, `jvm_heap_capacity_bytes`,
`jvm_gc_collections_total`, `jvm_gc_time_seconds_total`, `jvm_metaspace_used_bytes`, `jvm_safepoints_total`, `jvm_up`.
If the file is missing (`-XX:-UsePerfData`, another user, another `/tmp`): `cinim_inflight_scrape_up{source="jvm"} 0` with
`runtime = "jvm"`, silence with `"auto"`.
