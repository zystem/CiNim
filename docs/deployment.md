# Deploying CiNim

A shard is one Helm release of the chart `deploy/charts/cinim-shard`. The chart installs the core, the rights for
creating organisations (SHD-007) and the Ingress of the shard, and brings rqlite and the log circuit (two VictoriaLogs nodes and vlagent) as
subcharts from their official charts: one `helm install`, no helmfile. In the `multi` mode the router of the cluster
(`deploy/charts/cinim-router`) is a second, separate release, installed once per cluster.

## Before the first install

```bash
helm repo add rqlite https://rqlite.github.io/helm-charts
helm repo add vm https://victoriametrics.github.io/helm-charts
helm dependency build deploy/charts/cinim-shard     # downloads the subcharts into charts/
```

The transport keys (D-104: gRPC with mutual TLS) are issued by **cert-manager** (D-105; `tls.certManager.enabled`, on by default). The chart makes a CA of the shard (a self-signed root and an Issuer on it),
the certificate of the core (it carries the name `cinim-core`, which the clients check instead of the address they dial) and the one client certificate of the controllers, the conductors and the shims
(EC P-256 in PKCS#8, two years, renewed 30 days before the end). The core mounts both and gives the organisations only the client pair and the CA (`ca.pem`, `client.pem`, `client.key`), never its own key.
cert-manager has to be in the cluster (its CRDs): install it once per cluster, as you do for anything else that needs it, or set `cert-manager.enabled=true` to have the release install it (the subchart
`cert-manager` of the chart; its cluster-wide objects collide with a second release, so only for a cluster of one shard). To sign with an issuer of your own instead of the CA of the chart, name it:
`--set tls.certManager.issuerRef.name=corp-ca --set tls.certManager.issuerRef.kind=ClusterIssuer` (a CA kind whose Secret carries `ca.crt`, which the clients trust).

**The key of the step secrets** (D-106: **there is no mode without one**) is in exactly one of two places, and the chart refuses to render with none or with two:

* **hsmgate with a software token, in the release** (`hsmgate.enabled`, the default; the chart `deploy/charts/hsmgate`). One Pod, a key of 32 bytes that its init container makes at the first start on a volume of its own (`hsmgate-key`, kept when the release is
  deleted) and never makes again; the Transit face for the core, over mutual TLS with a certificate that cert-manager issues for the core (`cinim-core-keyservice`, the CN that hsmgate's policy names). **The key is on that volume:** whoever has it opens every secret of the shard,
  and a shard that loses it cannot read its secrets, so back the volume up (a snapshot of the claim) apart from the database. This is the mode for a cluster with no card and no Vault.
* **A key service of your own** (`hsmgate.enabled=false`, `secrets.keyService`): a hsmgate on a SmartCard-HSM (docs/hardware-key.md), a Vault or an OpenBao Transit engine. The service holds the only secret that is not in the database. A Vault or an OpenBao needs a Transit key made with `derived=true` (a plain key ignores the context, and the core refuses it at its start) and a token that lasts (`secrets.keyService.tokenSecret`; the core does not renew it): a minimal installation of one OpenBao Pod, with the steps, is in `deploy/examples/openbao`, and the same unsealed by itself with a cloud KMS (AWS, Google Cloud, Azure; OpenBao and Vault) in `deploy/examples/openbao/autounseal`.

**The master secret** is the core's own (the controllers' identities are made under it). **You do not make it and no Secret holds it:** the core of a new shard makes it at its first start and keeps it in its database **sealed by the key of the secrets** (`vault_meta`,
moved with the rest by `/core rekey`), so a backup of the database is the only backup of it and a restore needs nothing else (the key of the secrets, as for the secrets themselves). It is not a TLS key, so renewing a certificate changes nothing in it. The key's policy has to
allow the context `cinim/master-secret/v1` (the bundled hsmgate does; docs/hardware-key.md for a service of yours).

**A shard of the earlier versions** (CURVE, D-24, or a master secret in a file with the key of the secrets derived from it) is not brought over: both modes are gone, and the core reads no key file and brings no master secret in
from a file (`CINIM_SECRETS_KEY_FILE`, `master.key` and `tls.masterKeySecret` were removed). The secrets of a database that a derived key sealed cannot be opened by this version: move them to a key service with the version that
still has the way (`/core rekey` with no key given) before you take this one. A database that holds identities of controllers and no master secret gets a new one: the old credentials stop working, the core replaces each controller
it no longer hears from (about two minutes) and the new one enrols. The controllers, the conductors and the shims
are given the new keys by the core when it provisions the organisations again (the Secret `cinim-controller-tls`). A release has to be taken up by the core, the controllers, the conductors and the shims together:
a step that runs while the core is replaced loses its channel until it ends.

**A renewed certificate is taken up without a restart.** The core looks at the files of its keys every `tls.reloadSeconds` (60; `CINIM_CERT_RELOAD_SECONDS`, 0: never; the Secret volumes are updated by the kubelet in a minute or two).
When they have changed and can be used (a half-written or a wrong set is told and the old one stays), the five channels of the core start again with the new ones; the clients connect again and, reading their files at every connection,
have the new pair. The core also puts the new client pair and CA in the Secret `cinim-controller-tls` of each organisation (the next provisioning pass; the core may not read a Secret, T-45, so it remembers the pair it put there, in memory, and makes the Secret again when the pair it has differs from it, and once after each start of the core), the kubelet updates the files of the controller and the conductors, the controller makes
the Secret of the shims again for the steps that start from then on, and every one of them connects with the new pair at its next connection. A CA that is renewed must be trusted in both the old and the new form for a while; that is by hand.

```bash
kubectl create namespace cinim-001
```

Without cert-manager (`--set tls.certManager.enabled=false`) the keys are a Secret of yours, named by `tls.secretName`, with five files: `ca.pem`, `core.pem`, `core.key`, `client.pem` and `client.key`.
`tools/grpc/gen_tls.sh DIR [DAYS]` makes a set in `DIR/tls` (EC P-256, two years by default; the certificate of the core must carry the name `cinim-core`):

```bash
sh tools/grpc/gen_tls.sh ./keys            # or your own: ca.pem core.pem core.key client.pem client.key in ./keys/tls
kubectl -n cinim-001 create secret generic cinim-tls \
  --from-file=keys/tls/ca.pem --from-file=keys/tls/core.pem --from-file=keys/tls/core.key \
  --from-file=keys/tls/client.pem --from-file=keys/tls/client.key
```

## One shard (`single` mode)

The release is installed into the namespace `<namespacePrefix>-<shard>`; the chart refuses any other namespace, because the subcharts put
their objects into the namespace of the release and the rights of the core are built on that name.

```bash
helm install cinim-001 deploy/charts/cinim-shard -n cinim-001 \
  --set-string shard=001 \
  --set image.repository=registry.example.com/cinim --set image.tag=1.0.0 \
  --set domain=ci.example.com
```

Quote the shard name (`--set-string`, `"001"` in a values file): YAML reads an unquoted `001` as a number and the chart rejects it. The same
shard released twice in a cluster is refused: in `single` mode the chart creates a cluster-scoped marker named
`<namespacePrefix>-<shard>-single-mode-marker`, and a second release of that shard fails with a conflict of ownership (and its Ingress for the
same host and path is rejected by a validating ingress controller).

**Two independent installations in one cluster** (for example a stable one and one for development; SHD-006, 2026-12-22): give the second release another shard
(`--set-string shard=002`, namespace `cinim-002`) or another namespace prefix (`--set-string namespacePrefix=cinim-stable`, namespace `cinim-stable-001`), and a `domain` of its own. Every
cluster-wide object of a release carries the name of its namespace, so the two share none; they share the cluster's cert-manager (install it once per cluster, not as the subchart
`cert-manager.enabled`, whose objects do collide) and its ingress controller. `tests/unit/tchartcoexist.nim` checks the names. Not run: two releases installed side by side in a cluster.

The persistent volumes of the subcharts use the cluster's default StorageClass. Without a default one set the classes:

```bash
  --set rqlite.persistence.storageClassName=fast \
  --set victorialogs-0.server.persistentVolume.storageClassName=fast \
  --set victorialogs-1.server.persistentVolume.storageClassName=fast \
  --set vlagent.persistentVolume.storageClassName=fast
```

## Many shards (`multi` mode)

Once per cluster, with a key of at least 16 characters shared by the router and every core:

```bash
helm install cinim-router deploy/charts/cinim-router -n cinim --create-namespace \
  --set image.repository=registry.example.com/cinim-router --set domain=ci.example.com --set routerKey=...
```

Every shard, in this or another cluster, is then a release with `mode=multi` and the router's address and key. The shard name differs in
every cluster:

```bash
helm install cinim-002 deploy/charts/cinim-shard -n cinim-002 --create-namespace \
  --set-string shard=002 --set mode=multi \
  --set routerUrl=http://cinim-router.cinim.svc --set routerKey=... \
  --set image.repository=registry.example.com/cinim --set domain=ci.example.com
```

`routerUrl` is the in-cluster address of the router for a shard in the same cluster, or its public `https://<domain><basePath>` for a shard in
another one (the core must then be built with `-d:ssl`, see settings.md).

## Your own database or log nodes

**The backup of rqlite** (`docs/database.md` section 9; run 2026-12-14 against blobgate 0.18.0 and rqlite 10.9.1 in Docker and with processes, **not run in a cluster**). The nodes of the shard's rqlite upload their database every 5 minutes (only when something changed) to a store of the storage service through its S3 door, and a node that starts with no data restores the newest backup. It is on by default, so a release needs the Secret of the keys before the nodes can start, and the chart `cinim-storage` with its S3 door (`blobgate.config.s3Port`, 18093 by default). Make the Secret once. The access key is the tenant of the shard; the secret key is made from the shard's secret by `blobgate s3-key`:

```bash
SECRET=$(kubectl -n cinim-001 get secret cinim-storage -o jsonpath='{.data.shard-001}' | base64 -d)
KEY=$(docker run --rm ghcr.io/zystem/blobgate:0.18.0 s3-key 001 "$SECRET" | sed -n 's/^secret key: //p')
kubectl -n cinim-001 create secret generic cinim-rqlite-backup --from-literal=accessKeyId=001 --from-literal=secretAccessKey="$KEY"
```

```text
secret/cinim-rqlite-backup created
```

(`s3-key 001 <secret>` prints `access key: 001` and `secret key: <64 hexadecimal characters>`; run by hand, the `kubectl` lines not run.) The values are under `rqlite.config.backup`: `autoBackup.interval`, `storage.bucket` (the name of a store of the service: the default `garage-main` is the Garage of the same release, so the backup is on the same volume as the artifacts: **register a store of your own in another failure domain** with `stores.external` of `cinim-storage` and name it here), `storage.path`, and for another S3 the `endpoint` (with `http://` or `https://`: without a scheme rqlite speaks https), `region` and `forcePathStyle`. **No backup** is `rqlite.config.backup.autoBackup.enabled=false` and `rqlite.config.backup.autoRestore.enabled=false` together with `backup.acknowledgeNoBackup=true`; the chart refuses to render without the last, and refuses a key written into the values.

*After the loss of every node* (the volumes are gone): install the release again with the same values and the Secret; the nodes start with no data, the one that becomes the leader restores the newest backup, and the others take it from it. A first start with no backup goes on (`continueOnFailure`). Nothing else is needed, and nothing was done by hand in the test (three empty nodes came up with the rows and took a write). The core then starts as after any restart: it needs the key service that sealed the master secret (`docs/hardware-key.md`), which the backup does not hold.

*The restore drill* (`backup.restoreDrill`, on by default when the backup is): the CronJob `rqlite-restore-drill`, every day at 03:30, proves that the newest backup can be restored (`docs/database.md` section 9 says what it checks). The Pod needs Kubernetes 1.29 or later (a sidecar that is an init container with `restartPolicy: Always`). Run one now and read the answer:

```bash
kubectl -n cinim-001 create job drill-now --from=cronjob/rqlite-restore-drill
kubectl -n cinim-001 logs job/drill-now -c verify
```

```text
  ok     integrity_check: ok
  ok     tables: 51 tables
  ok     migrations: restored step 1, live step 1
  ok     marker: {"step": "marker, changed"}
  ok     vault_meta: restored 1 rows, live 1
  ok     audit_chain: 3 records
restore-drill verify: the backup was restored and checks out
```

(This output is of the two steps run against real nodes; the Job itself was not run. The first step waits for two uploads, so a drill takes about two intervals; a failed one says which check failed, here and in the row of `restore_drills`, and `cinim_rqlite_restore_drill_last_ok` is 0.)

**Two databases.** The shard's rqlite is reached by the core and by its own nodes only (`rqliteAccess`, `templates/rqlite-networkpolicy.yaml`; `rqliteAccess.extraFrom` adds a tool of yours, `rqliteAccess.enabled=false` leaves it open as the subchart made it), and the storage service's rqlite (`storage-rqlite`, the chart `cinim-storage`) by the service only, so neither can reach the other's. **Upgrading a shard whose storage service still uses the shard's rqlite cuts the service off from its database:** move the service first (`docs/database.md` section 10, a tool that is not built yet), or set `rqliteAccess.enabled=false` until it has moved. `tests/unit/tcharts.nim` renders both charts and works out who may reach what.

`rqlite.enabled=false` and `logs.enabled=false` turn the subcharts off; `rqliteUrl`, `logs.victoriaLogsUrls` (in the order of vlagent's
remoteWrite list) and `logs.vlagentUrl` then point at what you run. Production runs two independent VictoriaLogs nodes (DAT-010).

**Which rqlite.** The chart of rqlite (2.0.0, the newest there is) runs 9.1.3 by itself; the shard chart sets the image to **rqlite 10.9.1 by digest** (`rqlite.image.tag` of `cinim-shard/values.yaml`; Renovate moves it with the rqlite of the tests, and `tests/unit/trepository.nim` fails when the two differ). rqlite 10.0.0 to 10.6.6 must not be used: a node that forwarded a write to the leader sent it again by itself when it read no answer, so the write could be applied twice (fixed in 10.7.0, [rqlite/rqlite#3000](https://github.com/rqlite/rqlite/issues/3000)). 9.1.3 and 10.7.0 or later are fine. The tests run 10.9.1. **Not run:** the chart with 10.9.1 in a cluster (rendered and linted only; the flags the subchart passes were checked against `rqlited -h` of 10.9.1, and a three-node cluster with the same flags was stopped and killed in Docker, section 9 of `docs/database.md`). An upgrade of a running shard from 9.1.3 is a rolling one with the new image; going back after the new version has written is not tested. With any version a write whose answer is lost is an error although it may have been applied.

## Monitoring

`metrics.enabled=false` turns `/metrics` of the core off (and `metrics.enabled` of the router chart that of the router). With
`metrics.monitor.enabled=true` the charts create the scrape objects of a monitoring operator whose CRDs must be installed:
`metrics.monitor.operator` is `prometheus` (a ServiceMonitor) or `victoriametrics` (a VMServiceScrape). They are made for the core and the
router, which have a Service with the port, and a Service lists only ready Pods. rqlite gets none: 9.1.3 and 10.9.1 have no Prometheus endpoint
(`/metrics` and `/debug/prom` answer 404; they have `/status`, `/nodes` and the expvar of `/debug/vars`); the core reads the nodes on every scrape and
writes `cinim_rqlite_*` (`docs/metrics.md`), and `cinim_component_up{kind="rqlite"}` says whether it answers. `metrics.alerts.enabled=true` makes a PrometheusRule or a VMRule (`templates/alerts.yaml`) with the alerts of the database and of the archive. The VictoriaLogs and vlagent subcharts have their own switches
(`victorialogs-0.server.serviceMonitor.enabled`, `vlagent.serviceMonitor.enabled`, ...), which create Prometheus ServiceMonitors only.

The objects do nothing by themselves: an operator reads them. What was run on the TESTING cluster on 2026-11-28 (VictoriaMetrics 1.157.0;
the output is not shown): the chart `vm/victoria-metrics-single` 0.52.0 (a 4Gi volume, `server.retentionPeriod: "1"`; it has no limit of
the disk used, `retention.maxDiskSpaceUsageBytes` is a flag of VictoriaLogs only), the chart `vm/victoria-metrics-operator` 0.69.0, and a
`VMAgent` with `selectAllByDefault: true` that writes to the former:

```yaml
apiVersion: operator.victoriametrics.com/v1beta1
kind: VMAgent
metadata: {name: vmagent, namespace: victoriametrics}
spec:
  selectAllByDefault: true
  scrapeInterval: 10s
  remoteWrite:
    - url: http://victoriametrics.victoriametrics.svc:8428/api/v1/write
```

The shard was set to the same interval with `metrics.monitor.interval=10s` (the default of the chart is 30s).

The memory, CPU, descriptors, sockets, network and disk of every container come from the cadvisor that is inside the kubelet, read by the
same `VMAgent` (nothing else to install). Only the names below are kept: all of them were 38 594 series on 6 nodes (2026-11-28), these
about 9 440. `insecureSkipVerify` is there because the kubelet of that cluster signs its own certificate: the token of vmagent goes to a
server it did not check, so leave it out where the certificates are signed by the cluster. `container_memory_kernel_usage` was always 0
there and is not kept; working set less RSS is what shows the memory of the kernel (sockets among it) and the active page cache.

Of the machine as a whole (`id="/"`, `machine_*`) the same scrape keeps: CPU, memory and network (they are in the names above), the size
and the use of the filesystems of block devices (on Talos one, `/dev/sda6`; the tmpfs and overlay mounts are left out), the
pressure stall times of CPU, IO and memory, and the number of cores and the memory of the node. The IO time of a disk is not kept:
`container_fs_io_time_seconds_total` was wrong there (3 million writes in 0.0035 s of IO time, 2026-11-29). No node_exporter or other agent runs
(the owner, 2026-11-29): there is no load average, no `MemAvailable`, no CPU time by mode, and nothing of the volumes of DirectPV.

```yaml
apiVersion: operator.victoriametrics.com/v1beta1
kind: VMNodeScrape
metadata:
  name: cadvisor
  namespace: victoriametrics
spec:
  scheme: https
  path: /metrics/cadvisor
  interval: 10s
  bearerTokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token
  tlsConfig:
    insecureSkipVerify: true      # the kubelet of Talos signs its own certificate
  honorTimestamps: false
  relabelConfigs:
    - sourceLabels: [__meta_kubernetes_node_name]
      targetLabel: node
  metricRelabelConfigs:
    # one rule over "name;id;device": the containers, then what is wanted of the whole machine only (id="/")
    - action: keep
      sourceLabels: [__name__, id, device]
      regex: >-
        (container_(memory_(working_set_bytes|rss|usage_bytes|cache)|spec_memory_limit_bytes|cpu_usage_seconds_total|cpu_cfs_throttled_periods_total|cpu_cfs_periods_total|oom_events_total|file_descriptors|sockets|threads|network_(receive|transmit)_bytes_total|fs_(reads|writes)_bytes_total|start_time_seconds);.*;.*)|(container_fs_(usage_bytes|limit_bytes);/;/dev/(sd|vd|xvd|nvme).*)|(container_pressure_.*;/;.*)|(machine_(cpu_cores|memory_bytes);;.*)
```

## A second test cluster, in place of the main one

A single-node k3s cluster (or any other) can stand in for the main test cluster when that one is not available. What it needs, and what was measured
on one (k3s 1.36, containerd 2.3, kernel 6.17, one node of 8 CPUs and 32 GiB):

1. **Access.** `deploy/examples/test-cluster/claude-access.yaml` makes a ServiceAccount and a ClusterRole for building and testing CiNim (it is as good as an
   administrator of the cluster: a test cluster only). Its token, in a kubeconfig that holds no CA when the API is published through a tunnel with a
   public certificate, goes into the environment as a single line.
2. **A registry.** `deploy/registry/values-single-node.yaml`: a NodePort, no Ingress. Build Pods push to `registry-docker-registry.registry.svc:5000`; the
   node pulls `localhost:30500/<image>` over plain HTTP, which containerd allows for `localhost` without any change to the node.
3. **The images**, built in the cluster: `REGISTRY=registry-docker-registry.registry.svc:5000 TAG=<tag> tools/image/kaniko-build.sh` (about 6 minutes cold).
4. **The shard**: the chart with `image.repository=localhost:30500/cinim`, `build.enabled=true`,
   a `build.egress` rule for the namespace `registry` port 5000 and `rqlite.replicaCount=1`; the default StorageClass (`local-path`) is enough.

Checked end to end there: an organisation, an ordinary step, a step of the build profile (Kaniko built an image and pushed it), the log API. User namespaces
(`hostUsers: false`) work, and `seccompDefault` is off. **What differs from the main cluster:** the NetworkPolicy controller of k3s (kube-router) blocks a step's way to
the internet (`default-deny` works) but **not its way to other Pods of the cluster**: a step of a closed organisation reached the core, and rqlite, by their Pod
addresses and through the Service. A test of the isolation between an organisation and the shard therefore does not hold there (it holds on Cilium, as measured on
the main cluster); run it on a cluster with a network plugin that enforces it. The rootless classes (`build.seccompProfile=Localhost`) need the file `profiles/cinim-userns.json` on the node,
which cannot be put there through the API.

### The 72 h soak in a cluster

The soak (NFR-013, `tools/soak/run72.sh`: the release harness continuously and the ASan/LSan harness in hourly runs) runs in a cluster **apart from CiNim**, so that a rollout of CiNim does not end a run. Since 2026-11-22 the runner is a **Buildbot** that is kept in a separate private repository of the owner (the chart, the master's configuration, the worker image and the notes), not in this one. It starts the soak on Mondays 06:00 UTC or by hand (the hours of a run can be set for a try), and it sends a message to a chat when a run starts, ends or breaks. The earlier runner was Woodpecker (2026-11-14 to 2026-11-22); it was removed because it told nobody when a run failed: the failed soak of 2026-11-19 was found by looking.

What the runner takes from this repository: the build of the two harnesses (`nimble install --depsOnly --lockFile=cinim.lock`, `tools/grpc/gen_tls.sh`, the two `nim c` lines of `tools/soak/Dockerfile`) and the call `tools/soak/job.sh <dir> <hours>`. A change to any of them is a change in that repository too, and the toolchain of `tools/soak/Dockerfile` is copied into its worker image.

`tools/soak/job.sh` runs `run72.sh` in a directory of its own, prints the summary, one row an hour of the release run (and, for an ASan hour that ended badly, its report) and one line an hour while the soak runs, and **ends with the verdict of `tools/soak/verdict.sh` as its exit code**: the release run ended with `SOAK OK`, every ASan hour ended with exit 0, all the hours were run and the launcher said `finished`. A run that failed is a soak that went bad, and its log says why. The release run is what NFR-013 measures (RSS growth within 2 % after the warm-up); the ASan hours are checked for leaks once, at their exit (a check in the middle of the run lists the live connections as leaks: 110-195 KB each time, not growing, 2026-11-15).

What a runner needs:

- **`CAP_SYS_PTRACE` for the soak's Pod**: LeakSanitizer stops the threads of its own process with ptrace, which needs it where `kernel.yama.ptrace_scope` is 2 (the Talos nodes); without it every ASan hour ends with `LeakSanitizer has encountered a fatal error` and no leak report. The Buildbot's worker has that capability and nothing else privileged; the namespace allows it by the Pod Security label `pod-security.kubernetes.io/enforce=privileged`.
- A node with `vm.mmap_rnd_bits` at 28 or less (the ASan hours) and about two CPUs for the three days; a restart of the node, of the worker or of the master ends the run (a soak that starts again from zero is not a 72 h soak).
- A step that may be silent: the soak prints a line an hour, so the limit of silence of the runner must be longer than that, and the total limit longer than the run.

Runs (what was run, when, and what it showed):

- 2026-11-15, Woodpecker, a one hour try (commit `436e94b`): passed. The release run 2 466 484 transport requests and 38 799 Lua calls with no failure, RSS growth 0.00 %, the ASan hour exit 0.
- 2026-11-16 06:00 to 2026-11-19 06:06 UTC, Woodpecker, the first soak of 72 hours (commit `e89275d`): ended after 72 h 5 min with the step failed (exit 1), and **the reason is not known**: Woodpecker kept three lines of its log, all of the first second, and the volume with the report was deleted with the pipeline.
- 2026-11-20 17:01 to 2026-11-21 17:02 UTC, Buildbot, 24 hours (commit `bd8c1cf`): **failed by its verdict, and the log was whole** (23 hourly lines and the summary). The release run had no failed call (20 756 837 transport requests, 557 921 Lua calls) but RSS growth of **6.72 %** after the warm-up (18.04 MB to 19.25 MB) against the limit of 2 %; the growth is in the first 12 hours and flat after (19.19 MB at 12 h, 19.25 MB at 24 h). The 24 ASan/LSan hours all ended with exit 0 and no report. Whether it is a slow leak or a warm-up that is too short for the run (`SOAK_WARMUP_SECONDS`) is not known; the failed run of 72 hours of 2026-11-19 may have ended on the same verdict (not proved). Not run: 72 hours on the Buildbot, a longer warm-up.

**Weekly, in CI (the other way; a soak that a rollout of CiNim can end).** The pipeline of the repository (`.ci/pipeline.lua`) runs the same soak as one step with the parameter `SOAK=true`: it builds the image of `tools/soak/Dockerfile` for the commit, then runs
`tools/soak/run72.sh` in it for `SOAK_HOURS` (72) hours; the log of the step is the report (the summary of `summarize.sh`, one row of the release CSV an hour), and the step fails on the same verdict (`tools/soak/verdict.sh`). A step may be a week long at most, and the shard's default is 24 hours (the soak needs 80): the project must allow it first (the settings page of the UI, "Longest step", or
`PUT /api/v1/organizations/<org>/projects/<path>/settings {"max_step_timeout_seconds": 288000}`; permission `limits.configure`). A schedule trigger makes it weekly, and `abort_newest` keeps a second one from starting while the first still runs. **Where it runs (the owner, 2026-12-25): on CiNim**, every week from Monday 06:00 UTC to Thursday (`0 6 * * 1`, the trigger `soak-weekly` of the project `cinim`), since the Buildbot that ran it is switched off. The step is of the profile `sanitize` (D-121: the ASan hours run LeakSanitizer, which needs `ptrace`), so the project must allow that profile (`allowed_profiles`) as well as the longest step. **A rollout of the shard during those three days can end the run** (a restart of the core or of the controller; not checked what a step Pod does then): roll out outside Monday to Thursday, or wait for the soak to end.

```json
{"name": "soak-weekly", "kind": "schedule", "schedule": "0 6 * * 1", "project": "<path>", "concurrency": "abort_newest",
 "params": {"REGISTRY": "<host:port>", "SOAK": "true", "BUILD": "false", "TEST": "false", "LINT": "false", "ASAN": "false", "DEPLOY": "false"}}
```

The node needs `vm.mmap_rnd_bits` at 28 or less (the ASan hours), the Pod about two CPUs, and the node must stay up for the three days (a restart ends the run, as it does for the Buildbot one). Not checked yet: that LeakSanitizer works in the soak's Pod (the profile `sanitize` of the build section gives a step Pod `ptrace`, D-121, and the soak step uses it since 2026-12-25; the probe Pod and the fuzz runs showed it works, a whole soak has not run), and that the Pod's limits (4 cores, 4 GiB of memory, 10 GiB of ephemeral storage by default) are enough for three days of the two harnesses.

## The registry of the MVP stand

Until the images are released to ghcr by the CI, the stand uses the plain Docker registry (the image `registry`) from the chart
`twuni/docker-registry`, with the values in `deploy/registry/values.yaml`: a release in the namespace `registry` and an Ingress for
a host of your own (an A record to the ingress controller; `registry.example.com` below). It has no authentication and speaks plain HTTP, so it is for the LAN test
cluster only, and the node's containerd and the workstation's Docker must accept it as an insecure registry.

```bash
helm repo add twuni https://twuni.github.io/docker-registry.helm
helm install registry twuni/docker-registry -n registry --create-namespace -f deploy/registry/values.yaml \
  --set 'ingress.hosts[0]=registry.example.com'
REGISTRY=registry.example.com tools/image/build-local.sh dev core
```

**A registry that is already there: Gitea's own.** A Gitea (1.25 was tried) serves container images itself, at `<host>/<owner>/<image>:<tag>`, so a
separate registry is not needed. Make an owner for the images (a user or an organisation) and tokens: `write:package` for the builds, and a separate
`read:package` one for the nodes. Then `skopeo login --tls-verify=false <host>` on the workstation and `REGISTRY=<host>/<owner> tools/image/build-local.sh <tag> core ...`
(the scripts push `<REGISTRY>/<image>:<tag>`). The name of the host must be the one in Gitea's `ROOT_URL`: the token endpoint that the client is sent to is built from it.
With `REQUIRE_SIGNIN_VIEW` on, nothing is pulled without a login, so the nodes need the credentials. In Talos, one place for every Pod, those of the
organisations' namespaces too (no `imagePullSecrets`): in `machine.registries`, a mirror `<host>: {endpoints: [http://<host>]}` and `config.<host>.auth` with the user and the
`read:package` token; applied with `talosctl patch machineconfig --mode=no-reboot`, it took effect at once on all the nodes. It is plain HTTP like the registry above, so the token goes over
the LAN in the clear.

The images are built from `tools/image/Dockerfile.<component>` on the image of the libraries (`Dockerfile.deps`): in the cluster by `tools/image/kaniko-build.sh`, on a workstation by `tools/image/build-local.sh` (`REGISTRY=<host> tools/image/build-local.sh <tag> core controller ...` pushes `<host>/<image>:<tag>`). The core is a static binary (with TLS) in a `scratch` image with the CA certificates, so the image needs no libraries; the image of the job controller holds the static controller (OpenSSL, nghttp2 and SQLite linked in) and the static shim that it hands to every step Pod.

## Dependency updates

`renovate.json` configures [Renovate](https://docs.renovatebot.com): the bot opens a pull request for a new version of what the repository pins, once a week (Monday morning), and a person merges it after the pipeline has built and tested it; nothing is merged by the bot. It looks at the `FROM` lines of the Dockerfiles (the golang image keeps its digest), the images the pipeline runs steps in (`local GIT = "alpine/git:v2.47.2"` and the others in `.ci/pipeline.lua`), the subcharts of `deploy/charts/*/Chart.yaml` (and `Chart.lock`), the images in the charts' values, and the pins that carry their source in a comment, the line above them: `# renovate: datasource=github-releases depName=owner/repo [extractVersion=...]` and then `ARG NAME=value` (nghttp2, rqlite, buf, hsmgate, blobgate in `tools/image/Dockerfile.*`, nghttp2 in `tools/shim/build_static.sh`); blobgate is also a dependency of `deploy/charts/cinim-storage` (the bot updates its `Chart.yaml` and the archive in `charts/`). The Nim images are one pull request (the version is the same everywhere, CLAUDE.md); `deploy/examples` and the nimble packages are left to people: the packages are fixed by `cinim.lock` (`tools/deps/lock.sh` makes it again after a change of `cinim.nimble`, `tools/deps/lock.sh --refresh` moves every package to the newest version the bounds allow; the Dockerfiles install with `nimble install --depsOnly --lockFile=cinim.lock`; on a workstation `nimble install -d --lockFile=cinim.lock`; the file is not called `nimble.lock` because that name makes plain `nim c` fail to find the packages). A base image carries its digest (`image:tag@sha256:...`; Renovate keeps an existing digest up to date), and a source that a script clones is fetched by its commit (libsodium in `tools/image/Dockerfile.deps`; moved by hand: `git ls-remote <url> <tag>`, the line that ends with `^{}` is the commit of an annotated tag); `tests/unit/trepository.nim` refuses a `FROM` with no digest and a `git clone` (the examples excepted). The tarballs of nghttp2 and rqlite are checked against a SHA-256 kept next to the version (`NGHTTP2_SHA256`, `RQLITE_SHA256`; `sha256sum -c` before the unpacking), so a version that Renovate moves **fails the build until its sum is changed by hand**: take it from the release asset (GitHub shows the `digest` of each one, `gh api repos/<owner>/<repo>/releases/tags/<tag> --jq '.assets[] | {name, digest}'`) and compare it with a download of your own, in all the files that name the archive (nghttp2: `tools/image/Dockerfile.deps`, `Dockerfile.test`, `tools/soak/Dockerfile`, `tools/shim/build_static.sh`; `tests/unit/trepository.nim` fails when an archive is unpacked unchecked or when the four sums differ). A new pin goes in with its `# renovate:` comment, and `tests/unit/trepository.nim` fails when a comment does not describe the line below it. The bot is a service: install the GitHub App on the repository (or run the image `renovate/renovate` on a schedule trigger of the self-build with a token as a step secret); the pipeline of the repository builds `main` only (the poll trigger), so a branch of the bot is not built until a trigger names it.

## Runs and organisations

`POST /api/v1/runs` takes the slug of an organisation (`organization`): the run belongs to it, and its steps run in the namespace of the
organisation, through the controller that the core made for it. A controller says which namespace it serves in every poll, and the core
gives it the steps of that namespace only; a controller proves the namespace it serves with the credential below (IAM-003, T-46); the transport key itself is still shared (T-08).
An organisation that does not exist is a 404 and a switched-off one a 409. The controller proves which namespace it serves: the core starts its Pod with a one-time token in its environment (`CINIM_BOOTSTRAP_TOKEN`, no Secret), the controller exchanges it for a credential that it keeps in memory and sends in every poll, and a poll without it is refused. A refusal says why (`PollResponse.refusal`, also in the log of the core). The core looks after the rest (D-62): a controller that has not enrolled, or has not been heard from, or has an identity that is not the current one, is deleted and another is started with a new token, so nothing is done by hand; To lock out a credential that leaked, delete the controller's Pod: the core makes another, with a new generation of the identity, and the old credential stops working. Without `organization` a run belongs to the shard's default
tenant and profile (single-tenant setups). The settings of docs/settings.md are per organisation: `GET/PUT /api/v1/profile?organization=<slug>`.

## Image builds (the build profile)

With `build.enabled=true` the namespace of every organisation is Pod Security `baseline` by label, and the chart's ValidatingAdmissionPolicy
(`<prefix>-<shard>-build-pods`, D-42) gives every Pod in it but a build Pod what `restricted` has over `baseline`: so the organisation's ordinary
steps and its controller stay as strict as before, and there is one namespace, one controller and one identity per organisation. A job asks for a
build with `profile = "build"`; the controller of the organisation then makes that step a **build Pod**: label `cinim.io/profile=build`, a user
namespace of its own (`hostUsers: false`, root is not root on the node), and one of two classes, chosen for the shard with `build.seccompProfile`:

- `RuntimeDefault` (Kaniko): root in the container, the default seccomp profile, every capability dropped but those in `build.capabilities`. The
  image of the job is the `-debug` image of the maintained Kaniko fork, `ghcr.io/osscontainertools/kaniko:v1.28.5-debug@sha256:d6d74217dc077acfd3094992e917c357080a2d3fdd1042a49e34e29a7e57c572`
  (D-43; Google archived the original in June 2025), which has the shell that the shim needs. It needs nothing on the nodes. Pin the image by digest.
- `Localhost` (rootless BuildKit and Buildah): user 1000 under the seccomp profile `profiles/cinim-userns.json`, which must exist on every node
  (below). It needs the images' own `subuid`/`subgid` files adjusted for a user namespace of a Pod (`deploy/examples/build-pods`).

The policy lets a build Pod through only when the job controller of the namespace made it, with `hostUsers: false`, one of those two seccomp
profiles and none of the capabilities beyond the six. A build downloads packages all the time (npm, deb, maven, go modules, git), so build Pods
(and only they) may reach the public internet on ports 80, 443 and 22 (`build.internet`) and nothing inside: the cluster's pods and services, the
LAN and the metadata address stay closed (`build.internet.except`), as does everything else of the organisation's network rules (DNS and the log
collector are open). It needs Kubernetes 1.30 or later (admission policies).

**The `sanitize` profile (D-121)** is a build Pod with `SYS_PTRACE` added and the label `cinim.io/sanitize=on`, for a run under LeakSanitizer (a fuzz run of a Nim repository, docs/fuzzing.md): the policy lets that capability through only to a build Pod with the label, and the profile is granted to a project (`allowed_profiles`) as `build` is. `baseline` refuses `SYS_PTRACE`, so the cluster must exempt the job controller of each organisation from Pod Security by its exact user name (`system:serviceaccount:<namespace>:cinim-job-controller` in the `exemptions.usernames` of the API server's `PodSecurityConfiguration`; on Talos a `KubeAdmissionControlConfig` document of the control planes). The policy then also holds every Pod of the namespace to what `baseline` forbids (host namespaces, `privileged`, `hostPort`, `procMount`, `hostPath`). Without the exemption a sanitize Pod is refused by Pod Security.

It needs `user.max_user_namespaces` raised on the nodes (Talos: `machine.sysctls`). A registry or a package proxy at a private address, which
`build.internet` keeps closed, is opened with `build.egress`, a list of NetworkPolicy egress rules. For a registry in the cluster:

```yaml
build:
  enabled: true
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: registry}}
      ports: [{protocol: TCP, port: 5000}]
```

```lua
ci.single['01']{ image = "ghcr.io/osscontainertools/kaniko:v1.28.5-debug@sha256:d6d74217dc077acfd3094992e917c357080a2d3fdd1042a49e34e29a7e57c572", profile = "build", body = function(j)
  j:run(step.sh['1']{ cmd = "/kaniko/executor --dockerfile=Dockerfile --context=dir:///cicd/workspace --destination=registry.example.com/team/app:1.0" })
 end }
```

A step may publish to several sinks at the same time, for example an image to a registry and a package to a Nexus: `build.egress` is a list, and
every rule in it (a registry in the cluster, a Nexus at a private address, a package proxy) is open to build Pods together, on their ports. The
rules apply to **build Pods only** (`profile = "build"`): an ordinary step has DNS and the log collector and nothing else, so a step that
publishes has to be a build step, or the organisation has no way to reach the sink (a rule for ordinary steps is not built, Q-18).

What a build needs beyond the six capabilities (installing packages, setting file capabilities) is not measured (A.13, Q-17). A registry on a
public address needs no rule; one on a private address (in the cluster, in the LAN) needs a `build.egress` rule, and `build.internet.enabled=false`
closed every address but those. The internet rule is an `ipBlock` over all addresses minus the private ranges: with a network plugin that does
not count pods and nodes as private addresses (Cilium does not) keep the cluster's own ranges in `build.internet.except`.

## Deploying from a pipeline (the deploy profile)

A job asks for it with `profile = "deploy"` (D-48). Its steps are ordinary Pods in every respect of security (non-root, `restricted`, no user namespace), and differ from the other
steps of the organisation by a label, `cinim.io/profile=deploy`, which selects the network policies below. By default every step is closed (SEC-003): DNS and the platform's collector
and nothing else, and a build Pod additionally reaches the internet and `build.egress`. A deploy Pod reaches only what the operator lists, so that a step that publishes or rolls out has a way
to its target and an ordinary step has none. What the step may *do* there is not decided by the platform but by the credential it is given, as a step secret (docs/secrets-masking.md):
a token of a ServiceAccount, a kubeconfig, an API key of a registry.

```yaml
deploy:
  enabled: true
  kubeApiServer: true      # the Kubernetes API server of this cluster, with a CiliumNetworkPolicy
  egress:                  # NetworkPolicy egress rules for the rest: another cluster, a registry, an artifact store (or the string `all`)
    - to: [{ipBlock: {cidr: 203.0.113.0/24}}]
      ports: [{protocol: TCP, port: 6443}]
```

**The API server under Cilium.** From a Pod of the organisation the cluster's own API server (`kubernetes.default.svc`) cannot be reached through the default-deny policy, and a NetworkPolicy
cannot open it. Measured on the TESTING cluster (Cilium, `kubeProxyReplacement`): `helm` and `kubectl` from a build step timed out (`dial tcp 100.80.0.1:443: i/o timeout`); an `ipBlock` rule on the addresses of the three
control-plane nodes, port 6443, changed nothing, because Cilium sees the API server at the addresses of the nodes and gives them an identity of their own that `ipBlock` does not select; a
`CiliumNetworkPolicy` with the entity `kube-apiserver` for the Pods of the profile let `kubectl get deployments` list them and `helm` reach the API (it was then refused only for a right the token did not have).
With `deploy.kubeApiServer: true` the core makes that policy in the namespace of every organisation (`allow-deploy-kube-apiserver`); it needs the right to make `ciliumnetworkpolicies` there
(the chart adds it to the core's ClusterRole and to its admission policy only then, T-45). On a cluster without Cilium leave the flag off and list the API server's address in `deploy.egress`. The Pods of the
other profiles stay closed: the policy selects the label.

**Deploy profiles of an organisation (D-115).** `profile = "deploy"` is the local profile: an ordinary Pod that may reach what the shard lists and has no token of the cluster, so what it deploys with is a step secret (D-45; for a deployment to another cluster, the token and the CA of that cluster, which the step writes into a kubeconfig). An organisation may add profiles of its own with `PUT /api/v1/organizations/<slug>/deploy-profiles/<name>` (`deploy_profile.write`, the administrators'; `deploy_profile.read` for the others): `{"service_account": "deploy-test1", "namespace": "test1", "description": "..."}`. The account is made by the core in the namespace of the organisation (at its next reconciliation pass, a few minutes at most), the controller runs the Pods of a step that asks for the profile (`profile = "test1"`) as that account **with its token mounted**, and `helm` and `kubectl` read it as the in-cluster configuration; no other step has a token of the cluster. A profile that leaves `service_account` out has one named `deploy-<name>`, so that the token of `test1` is not the token of `test2`; `"service_account": ""` is a profile with no token. The rights of the account are the operator's: a RoleBinding of that account **in the namespace** (the core may not touch a namespace outside its shard), a ClusterRoleBinding for all of them. The profile's `namespace` says where it deploys, as the binding does: a name (`test1`), a prefix with a `*` at the end (`test*`) or `*` for every namespace; the step is told it as `CINIM_DEPLOY_NAMESPACES`, and a plain name also as `CINIM_DEPLOY_NAMESPACE` (what `kubectl -n` takes), and the profile's name as `CINIM_DEPLOY_PROFILE`. Who may use a profile is what a project lists in `allowed_profiles` (a group's list holds for what is under it, D-86): an organisation with the profiles `test1` and `test2` gives one group `["test1"]`, another `["test2"]` and a third both; a name the organisation has not is refused, and the run must be on a protected ref, as for `deploy`. Not built: an egress of a profile of its own (every deploy Pod follows `deploy.egress`), the UI page.

The pipeline of the repository is `.ci/pipeline.lua`, and its rollout is such a profile: the organisation that builds the platform has `platform` (account `cinim-deployer`, namespace `cinim-001`, the parameter `DEPLOY_PROFILE`), and its rights are `deploy/examples/self-build/deployer.yaml`: a Role and a ClusterRole bound to that account, **extended rights**, which is what this profile is for. They may change everything the shard chart and the storage chart own in the namespace of the shard (the Deployments, the StatefulSet of rqlite, the Services, the Secrets that hold the Helm releases) and the cluster-wide objects of the shard chart (its ClusterRoles and the admission policy), `escalate` and `bind` included: bind them in the one organisation that builds the platform, where the platform's own gate is what keeps them (a deploy step runs only for a project that lists the profile in `allowed_profiles` and only on a protected ref, D-86). The last step of the pipeline (`DEPLOY=true`) uses them to run `helm upgrade --atomic --wait` of the storage service (the chart as it is at that commit; blobgate is not built here, its version is the chart's) and of the shard at the new tag (`--reset-then-reuse-values --set image.repository --set image.tag`: the values the release was made with, over the defaults of the chart as it is at that commit; the repository is set from `PULL_REGISTRY` because the stored values can name a registry that is gone), then looks at the Deployments (the image and a ready replica) and, if anything failed, brings **both** releases back to the revisions they had (`helm rollback`). The controllers and the conductors follow the core by themselves: the next pass of the reconciliation sees that a controller Pod carries another fingerprint and replaces it (D-62), and a conductor of another image is drained when it is idle and made again.

**The rollout into another installation (2026-12-22).** The organisation that builds the platform need not live in the shard it rolls out: a stable installation builds, and its pipeline rolls out the development one (two independent installations of the chart in one cluster, SHD-006). The deploy profile names the namespace of the target (`PUT .../deploy-profiles/platform` with `{"service_account": "cinim-deployer", "namespace": "cinim-002"}`), the project lists the profile in `allowed_profiles`, the run says where to (`DEPLOY=true`, `NAMESPACE=cinim-002`, `RELEASE=<the Helm release of the target>`, and `STORAGE_RELEASE=` **empty** when the storage service is a blobgate of its own: nothing of it is upgraded, rolled back or waited for), and `deploy/examples/self-build/deployer.yaml` is applied in the namespace of the target with the names changed: the ClusterRole and its binding are named after the target's shard (`cinim-002-deployer`), and the subject is still the account `cinim-deployer` in the namespace of the building organisation (`cinim-001-selfci`). The target release keeps the values it was installed with (`--reset-then-reuse-values`), so what a rollout sets (the image tag) is no longer what a helmfile's state file says: do not `sync` that release from the old file. Tested: `tests/unit/tpipelinerollout.nim` runs the script of the rollout with stand-ins for `helm`, `kubectl` and `jq` (the default, and an empty `STORAGE_RELEASE`, and a failed upgrade in both). The profile, the permission and the rights were made on the TESTING cluster on 2026-12-22; a rollout into the second installation was not run when this was written.

Checked on the TESTING cluster, through the API alone: with `deploy.enabled` and `deploy.kubeApiServer` the core made `allow-deploy-kube-apiserver` in the namespace of a new organisation; a run of the pipeline with `BUILD=false`,
`DEPLOY=true` and the tag of the previous build ran the fourth step as an ordinary Pod (non-root), the step (then with the step secrets `DEPLOY_TOKEN` and `DEPLOY_CA`; since 2026-11-09 with the token of its Pod) patched the core, and the cluster ran the other image a few seconds
later (the core's `CINIM_CONTROLLER_IMAGE` and `CINIM_CONDUCTOR_IMAGE` too). The run was then ended by the older executor, which replayed the script and did not know the profile: a rollout to a version that does not know what the script uses ends the run, so a pipeline that
rolls out its own platform should not be replayed by an older executor. The whole chain, in one run (`BUILD` and `DEPLOY` both true): the clone of the repository's main branch, the two Kaniko builds (the second from the cache of the first) and the deploy step took about five minutes with warm caches; all four steps succeeded, the core and the executor were then running the images that the run had built, and a pipeline of four steps (an ordinary step, a build step, an ordinary step) ran on them. The deploy step of the first attempt did not start: the init container of the volume refused a directory that a build step had made (the shim now leaves a directory that is already open). Not checked: a cluster without Cilium.

## CiNim builds itself

The pipeline of the repository, `.ci/pipeline.lua`, builds the images of the platform side by side, runs the tests, and rolls the result out (it is described in its header): a job `prep` keeps a bare mirror of the repository as a cache of the
organisation (`git-<commit>`) and finds the commit, a job makes the image of the libraries once (`cinim-deps:<hash>`, `tools/image/Dockerfile.deps`, pushed to the registry
and found there by the next run), and the images of the components are built by `ci.matrix` with `fail_fast`, each build in a volume of its own (`workspace = "isolated"`) that it clones the commit
into from the mirror, and each from `DEPS_IMAGE` so that none makes the libraries. (This replaces the three build steps in a row that shared the run's volume; the text that follows is of the first form.)
The registry address and the tag are launch parameters (`REGISTRY`, `TAG`, also `REPO` and `REF`): `POST /api/v1/runs` with `"params": {"REGISTRY": "<host:port>", "TAG": "dev-1"}`. The clone is a build step
too, because only build Pods reach the internet. Checked on the TESTING cluster through the API alone: an organisation, a run of that script; the images `cinim` and `cinim-controller` appeared in the registry
(the second build read the cache of the first), and an earlier run of the same kind had been upgraded to run on its images. Kaniko needs one step per build, since it works on one Dockerfile and target at a time. A step that exits
with a non-zero code fails the job and the run (`ignore_failure = true` returns the code to the script instead, PIP-018). The registry here is the plain
in-cluster one of `deploy/registry`: its address is the one the Pods reach it at, which is not always the name the nodes pull from.

### Where the images go: any registry, with a login, and several of them

The pipeline pushes the images of the platform to `$REGISTRY/<image>` with **`j:image{...}`**, a helper of the platform (D-110) that a pipeline of yours calls the same way: `j:image{ name = "app", registry = "ghcr.io/acme", dockerfile = "Dockerfile", login = true }` after `j:checkout()`
(`tag` is `run.tag`, `<date>-<commit>`, unless given; `skip_if_present`, `reuse = { suffix = "-<short commit>" }` for the image of the last good commit, `also = { ... }` for other registries, `insecure` for plain HTTP; the options are in `lua/stdlib/cicd.d.lua`). Kaniko builds and pushes, and `crane` (the image `gcr.io/go-containerregistry/crane`, pinned by its digest in the helper) asks whether an image is
there and tags it; both read the **Docker config** (`config.json`) of the registry, and both answer the registry's own challenge, so a registry that hands out a token against the login (Docker Hub, GitHub, GitLab, Quay,
Harbor and Gitea do) works as well as one that takes a password, which a password put in a header by hand could not do. The images are `$REGISTRY/<image>`, so a registry that wants an owner or a project in the path has it in `REGISTRY`.

`j:image` returns the table `{ action, ref, tag, name, registry, digest, ref_digest }`. **`digest`** (`sha256:` and 64 hexadecimal digits) is that of the image the tag names when the call returns: what Kaniko pushed (it writes it with `--digest-file`, and the step says it to the job), or what `crane digest` says of
the image that was there (`skip_if_present`) or was tagged from an earlier commit (`reuse`); **`ref_digest`** is `<registry>/<name>@<digest>`. A tag can move and a digest cannot: a signature, a deployment and a record of what was built should name the image by `ref_digest`. A step that cannot say the digest fails the job; it is never guessed.
The copies of `also` keep it (`crane copy` copies the manifest as it is). Checked by `tests/unit/timage.nim`, which runs the steps' shell with stand-ins for Kaniko and crane (Kaniko writes the digest with no line end, which `read` takes as a failure under `set -e`: the first version of the step would have failed every build); not run: a real Kaniko, in a cluster.

| the registry | `REGISTRY` | `REGISTRY_INSECURE` | `REGISTRY_LOGIN` |
|:--|:--|:--|:--|
| the one of the cluster (`deploy/registry`), the default | `registry-docker-registry.registry.svc:5000` | `true` (plain HTTP) | `false` |
| Gitea | `gitea.example.org/<owner>` | `true` if it speaks plain HTTP, else `false` | `true` |
| GitHub | `ghcr.io/<owner>` | `false` | `true` |
| GitLab, Docker Hub, Quay, Harbor, ... | `registry.example.org/<project>`, `docker.io/<user>`, ... | `false` | `true` |

The login is the organisation's secret **`REGISTRY_DOCKER_CONFIG`**: the text of a Docker config that holds the login of every registry the project pushes to (`docker login <registry>` writes one, or make it by hand: `{"auths":{"ghcr.io":{"auth":"<base64 of user:token>"}}}`):

```bash
curl -X PUT .../api/v1/organizations/<slug>/secrets/REGISTRY_DOCKER_CONFIG -H "Authorization: Bearer $ADMIN" -d "$(jq -n --rawfile v config.json '{value: $v}')"
```

Only the steps that talk to the registry are given it. **Different projects, different registries:** the secret can be set on a group or a project (`PUT .../projects/<path>/secrets/REGISTRY_DOCKER_CONFIG`, the nearest one wins, D-86), and the
trigger of each project holds its own `REGISTRY`. **Several registries for one project:** `PUSH_ALSO` is a list of other registries (`ghcr.io/acme,quay.io/acme`, separated by commas); after the images are built (or tagged from the images of the base) one step
copies each of the five to each of them under the same tag with `crane copy`, and the one Docker config holds all the logins. The libraries image and the cache stay in `REGISTRY`. The build Pods reach only what `build.egress` of the chart lists (the
network policy of the organisation): every registry here has to be there, with its port, or the step is cut off. **The nodes** pull the images (the test image, and the rollout) with their own logins, which the pipeline does not set
(`machine.registries` of Talos, the `config.json` of containerd, an `imagePullSecret` by hand): `PULL_REGISTRY` is the name they pull from. **Registries as objects (D-114):** an organisation keeps its registries by name (`GET|PUT|DELETE /api/v1/organizations/<slug>/registries/<name>`, and the page `/ui/orgs/<slug>/registries`): the `address` (`host[:port][/path]`, no scheme), `insecure` (plain HTTP), the login (`username` and a `password` or a token, sealed with the organisation's data key and never shown again) and a description. Roles `ro`, `dev`, `rw` and `admin` read them, `rw` and `admin` change them.

**A pipeline that names the registry (D-114):** `j:image{ name = "app", dockerfile = "Dockerfile", registry = { name = "gh" } }` takes the address and the plain HTTP flag of the object `gh` and logs in with it, with no `REGISTRY`, no `REGISTRY_LOGIN` and no secret of the pipeline; `also = { { name = "hub" }, "quay.io/acme" }` copies to other registries, by name or by address (their logins, those of the objects, are in the one Docker config the steps get; if any registry named is plain HTTP, the helper's `--insecure` is job-wide as before). `login` is refused beside a registry by name. Moving to another registry is an edit of the object: **the next run** uses it (a run keeps the answer it had when the script asked, as every host call: the journal). A registry that has no login (the one of the cluster) gives the steps no config at all. The same login is available to any step: `step.sh["id"]{ cmd = "...", registries = { "gh" } }` gives the step the text of one Docker `config.json` with the logins of the named registries in the variable `CINIM_REGISTRY_CONFIG` (write it to `$DOCKER_CONFIG/config.json`); the core makes it when the step starts, the Pod's specification holds a placeholder, the shim masks it in the log. The names are checked when the step is made: a registry the organisation has not stops it with a message. **Trust:** a registry with a login goes to runs on a protected ref of the project only (D-86, as the profile `deploy` does): a step that names one from another run is refused when it is made, with the reason, and a registry without a login is for every run. **Which registries a group uses:** the organisation has them all and a group narrows the set (`allowed_registries` in the settings of a group or a project, `registry.grant`; a name that the groups above do not allow is refused, an empty list inherits; docs/inheritance.md). **Not built yet:** the egress rule of the build Pods and the pull secret of the step Pods.

### By the clock, every night

The same script as a **schedule trigger** of the organisation (docs/triggers.md): the platform then builds its own images every night without anyone starting it. The trigger names the
repository (the conductor reads `.ci/pipeline.lua` at the `ref` at every firing) and holds the parameters (the registry; no `TAG`), `"schedule": "0 2 * * *"` (UTC) and `"concurrency": "abort_newest"`, so that a night is skipped while the last one is still running:

```bash
curl -X POST .../api/v1/organizations/<slug>/triggers -H "Authorization: Bearer $ADMIN" -d '{"name": "self-build-nightly", "kind": "schedule", "schedule": "0 2 * * *",
  "concurrency": "abort_newest", "project": "cinim", "ref": "main", "params": {"REGISTRY": "<host:port the Pods push to>", "PULL_REGISTRY": "<the name the nodes pull from>"}}'
```

With no `TAG` the images are tagged `<date>-<commit>` (`20261009-eefb939`): the clone step writes `IMAGE_TAG` to `$CICD_ENV` and the later steps of the run read it, so a night's images are not the last night's.
`DEPLOY` stays false for a nightly build: the images are built and pushed, and rolling the shard out to them is a decision (set `DEPLOY` true and give the organisation the secrets of the deploy step to roll out every night). Checked on the
TESTING cluster: a trigger set for two minutes ahead fired by itself (`last_result: started`, the run carries `trigger_id`), the run took about five minutes with warm caches, all three steps succeeded and both images appeared under the
tag of that day and the head of `main`; the trigger was then replaced by the nightly one.

### On every push: the tests, the rollout, the webhook

A **webhook trigger** with a repository (D-63) is the push: the git server calls `POST /api/v1/hooks/<id>` with the secret of the trigger as the bearer token and `{"commit": "<sha>"}` (a call made by hand, or by a few lines of the server's own hook; GitHub's signature header is not supported, TRG-002). A conductor of the organisation reads `.ci/pipeline.lua` at that commit, and the run:

1. mirrors the repository (a cache of the organisation) and finds the commit, the tag of the images and the hashes of the two images below,
2. makes `cinim-deps:<hash>` (the libraries) and `cinim-test:<hash>` (`tools/image/Dockerfile.test`: those and `rqlited`) once, and finds them in the registry afterwards,
3. side by side, the first failure stopping the other: the four images, and **the tests** (`TEST=true`): `tools/test/run.sh -j $TEST_JOBS` in a Pod of the test image (a build-profile Pod, so root of a user namespace: the nimble packages are in the home of root). The integration tests need a scratch rqlite each; with no Docker, or with `CINIM_RQLITE_BIN=<rqlited>`, `run.sh` starts its own `rqlited` processes, a cluster of two nodes for every worker behind `tools/test/rqproxy.nim` (the address 24600+N, data in `/dev/shm`), and stops them at the end, so the Pod needs nothing but the image. The same works on a workstation without Docker,
4. when `DEPLOY=true`: `helm upgrade --atomic --wait` of both charts at the new tag, a look at what runs, and a rollback of both releases if anything failed (above).

```bash
curl -X POST .../api/v1/organizations/<slug>/triggers -H "Authorization: Bearer $ADMIN" -d '{"name": "main-push", "kind": "webhook", "concurrency": "abort_previous",
  "project": "cinim", "ref": "main",
  "params": {"REGISTRY": "<host:port the Pods push to>", "PULL_REGISTRY": "<the name the nodes pull from>", "DEPLOY": true}}'
curl -X POST .../api/v1/hooks/<id> -H "Authorization: Bearer <the secret>" -d '{"commit": "<sha>"}'
```

`abort_previous` makes the newest commit the one that is built when pushes come quickly. The conductors of the organisation must reach the git server: the chart's `conductor.internet` (default: the public internet on ports 80 and 443, the private ranges closed) and `conductor.egress` (a list of NetworkPolicy rules for a git server inside the cluster or the LAN, or `all`). The registry has no TLS and no login here (the plain in-cluster registry above), and a private repository cannot be read (the conductor has no credentials).

## Examples of build Pods

`deploy/examples/build-pods` has the namespace, the policy (the same text as the chart's) and one Pod per tool, and `test.sh` that builds an image
with each and prints what the policy refuses (A.13). Use it to try a cluster by hand; the core and the chart do the same thing for every organisation.

## A seccomp profile for rootless builders

A rootless builder (BuildKit, Buildah) makes its own user and mount namespaces, which the default seccomp profile of the runtime forbids; the
only way to allow it without `Unconfined` (which `baseline` refuses) is a `Localhost` profile that exists as a file on every node.
`deploy/seccomp/cinim-userns.json` is Docker's default profile (as an unprivileged container with the capabilities of the build profile gets it)
plus `unshare`, `setns`, `clone` without a flag filter, `mount`, `umount`, `umount2`, `pivot_root`, `chroot`, `sethostname`, `setdomainname`, the new
mount calls (`fsopen`, `fsconfig`, `fsmount`, `fspick`, `move_mount`, `open_tree`, `mount_setattr`) and `keyctl`. It still forbids `bpf`,
`perf_event_open`, `quotactl`, `syslog`, `fanotify_init`, the kernel-module, reboot, time and raw-I/O calls. Rootless BuildKit and Buildah built
an image under it, as user 1000 in a `baseline` namespace, with Docker and on the TESTING cluster (A.13). On Talos the profile is a machine config field:

```bash
talosctl -n <node>,<node>,... patch machineconfig --mode=no-reboot --patch @deploy/seccomp/talos-patch.yaml
talosctl -n <node> get seccompprofiles
talosctl -n <node> read /var/lib/kubelet/seccomp/profiles/cinim-userns.json
```

A Pod uses it with `securityContext: {seccompProfile: {type: Localhost, localhostProfile: profiles/cinim-userns.json}}`. Regenerate the files with
`tools/build-test/seccomp-userns.py <Docker's default.json> > deploy/seccomp/cinim-userns.json` after a change of the capability list.

## The master key of the step secrets

The step secrets (docs/secrets-masking.md) are sealed in the database with data keys that a master key wraps; there is no mode without that key (D-106). It is in a key service (the hsmgate of the release, a card behind hsmgate, a Vault or an OpenBao: "The key of the step
secrets" above). **Back the master key up apart from the database**: a database restored without it holds nothing readable. For the bundled hsmgate that means a snapshot of its volume; for
a service of yours, its own backup (a card: docs/hardware-key.md). To keep the master key on a SmartCard-HSM instead of the software token, see docs/hardware-key.md.

## API tokens

Every route of the REST API but `/metrics` and `/healthz` wants `Authorization: Bearer <token>` (IAM-003, D-44; the Helm value `auth.enabled`, on by
default). At the first start the core makes the user `admin` and writes its password and token to its log, once, in a line a script can read; **the password has to be changed
after the first login**, and until then nothing else is allowed:

```bash
kubectl -n cinim-001 logs deploy/cinim-core | grep '^cinim-credentials'
# cinim-credentials user=admin role=admin password=<64 hex> token=cnm_<id>_<64 hex>
curl -X POST .../api/v1/login -d '{"user":"admin","password":"<the password>"}'      # a token for 8 hours; the answer says "password_change_required": true
curl -X PUT .../api/v1/users/admin/password -H "Authorization: Bearer <the token>" -d '{"current_password":"<the generated one>","password":"<a new one, 16 or more characters>"}'
kubectl -n cinim-001 exec deploy/cinim-core -- /core admin-password-reset            # the administrator's lost password: a new line, the old tokens are revoked, to be changed again
```

**Roles and users (IAM-001, D-50).** The roles of the shard, which every organisation inherits: `admin` may do everything, `rw` is almost an administrator (everything but the users, the roles, the API tokens and the object store), `dev` does what a developer does
(reads, starts and stops runs, also by a manual trigger), `ro` reads (the list is in the specification, IAM-001). The administrator makes the other users and deletes them:

```bash
curl -X POST .../api/v1/users -H "Authorization: Bearer $ADMIN" -d '{"name":"ann","role":"dev","password":"<16 or more characters>"}'
curl -X DELETE .../api/v1/users/ann -H "Authorization: Bearer $ADMIN"
curl .../api/v1/roles -H "Authorization: Bearer $ADMIN"
curl -X POST .../api/v1/login -d '{"user":"ann","password":"..."}'                    # a token for 8 hours, with the roles of the user
```

A user changes their own password (with the current one), an administrator anyone's, at least 16 characters:

A new password is refused when it is too simple (a few characters, a repeated group, a run like `1234…` or `qwerty…`, only common words and digits: `weak_password`) or when it
appears in known data breaches (`pwned_password`): the core asks Have I Been Pwned (Pwned Passwords) and sends only the first five digits of the SHA-1 of the password. If the
service cannot be reached from the core's Pod, the simple rules alone decide and the answer says `"breach_check": "local"`; a shard with no way out sets `auth.pwnedCheck: "off"`
(or a mirror in `auth.pwnedUrl`).

```bash
curl -X PUT .../api/v1/users/ann/password -H "Authorization: Bearer <the token of ann>" -d '{"current_password":"<the old one>","password":"<a new one, 16 or more characters>"}'
curl -X PUT .../api/v1/users/ann/password -H "Authorization: Bearer $ADMIN" -d '{"password":"<a new one>"}'      # an administrator needs no current password
```

**Blocking a user** (`user.manage`, the administrators'): `POST /api/v1/users/ann:disable` and `POST /api/v1/users/ann:enable`. A blocked user's tokens and logins stop at once, and work again when the user is let in; nothing of the user (the roles, the tokens, the second factor) is deleted. Blocking one that is blocked changes nothing (`200`, `"changed": false`); `admin` is never blocked (`403`, as it is never deleted) and an administrator does not block themselves (`409`); an account that its directory switched off (`"disabled_by": "directory"` in the list of users) is the directory's to switch on (`409`). A person of a directory that an administrator blocked stays blocked at the next login and sync. The audit says `user.block` and `user.unblock`.

Nothing is generated by the chart, so helmfile and `helm template` render the same every time. If you would rather give a token yourself (from your secret
store), set `auth.adminToken` (or `auth.adminTokenSecret`, a Secret with the key `token`): it cannot be rotated by the API. The tokens
for people and organisations:

```bash
# a token for the CI of one organisation: it may start and read the runs of acme and do nothing else; it expires in 90 days
curl -X POST .../api/v1/tokens -H "Authorization: Bearer $ADMIN" -d '{"name": "acme-ci", "scope": "org:acme", "ttl_seconds": 7776000}'
curl .../api/v1/tokens -H "Authorization: Bearer $ADMIN"          # the list, without secrets and hashes
curl -X DELETE .../api/v1/tokens/<id> -H "Authorization: Bearer $ADMIN"
```

The token is in the answer once and only its hash is kept. The Kubernetes API server proxy (`kubectl proxy`, `/api/v1/namespaces/.../services/.../proxy`)
takes the `Authorization` header for itself, so reach the core through the Ingress or `kubectl port-forward svc/cinim-core 8080:80`. With
`auth.enabled: false` the API is open (development only).

## The simple mode: a small organisation, open egress or ingress

By default the step Pods are closed both ways. For a small organisation or an easy case, `network.egress: open` lets every step Pod reach any
address (including the cluster's own services and the LAN) and `network.ingress: open` lets any address reach them; both are defaults of the shard.
An organisation can ask for its own when it is created, and what it leaves out is the shard's default:

```bash
curl -X POST .../api/v1/organizations -d '{"slug": "acme", "name": "Acme", "network": {"egress": "open", "ingress": "open"}}'
```

For build Pods only there are narrower switches, `build.egress: all` (they may reach any address, private ones too) and `build.ingress: all` (any
address may reach them; by default a build Pod is closed to every inbound connection). Like `build.egress`, `build.ingress` is also a list of rules and takes several peers and ports, and the other steps stay closed. The controller of the organisation keeps its closed ingress in every mode. The simple modes give up the isolation of SEC-003 for
convenience (T-48); keep the default for an organisation that runs untrusted pipelines.

## Building the images in the cluster

`tools/image/kaniko-build.sh` makes a namespace under the build-pod policy (the files of `deploy/examples/build-pods`), sends the working tree to a
Kaniko build Pod and builds the images of the components, each from its own `tools/image/Dockerfile.<component>` and from the image of the libraries (`Dockerfile.deps`, pushed as `cinim-deps:<hash>` and found there by the next build):

```bash
REGISTRY=<registry host:port as the Pods reach it, plain HTTP> TAG=1.0.0 tools/image/kaniko-build.sh
```

A cold build takes about 12 minutes (it builds nghttp2, libsodium and every binary); a rebuild after a change of the sources about 3.

Every component has a Dockerfile of its own (`tools/image/Dockerfile.core`, `.conductor`, `.controller` with the shim, `.ui`) that starts from the image of the libraries, and the binaries are compiled by `tools/image/build-static.sh`, which has the flags they share; a target builds only its own: `TARGETS="core:cinim"` compiles the core and nothing else. The storage service is not built here: it is blobgate, an image of its own project. Do not build Go in a build Pod on a node that also runs rqlite; it starved the node once.

### Building on this machine (the quick way for iterations)

`tools/image/build-local.sh <tag> [target ...]` compiles the binaries in a container of the dependencies image `cinim-deps:local` (`tools/image/Dockerfile.deps`: libsodium, nghttp2, the nimble packages; made once, 3-4 minutes) with the working tree mounted and Nim's C files kept in `build/nimcache/<binary>`, so that the next build recompiles only what changed, then puts the images together from `tools/image/Dockerfile.local`, and with `REGISTRY=<host>` pushes them with `skopeo` (plain HTTP). Measured on a 32-core workstation: the module 3 s after a change of one file, the core 23 s, the controller with the shim and the conductor together 42 s with the push. It builds the working tree as it is, so for a release use the build Pod.

```bash
REGISTRY=registry.example.com tools/image/build-local.sh h84 core storage controller conductor
```

### Memory of the core

Measured on the TESTING cluster (the core's `VmRSS` read through an ephemeral container):

* **At start** 27-31 MiB with 34 threads (8 API threads) or 86 (64).
* **The threads of the API.** Every thread of the HTTP server has a heap of its own that keeps what it has had: about 1 MiB at its first request, more after a big answer. 100 requests spread over 64 threads cost about 60 MiB, over 8 threads 8 MiB. After the same load (100 requests, two runs with a 20 MB artifact, a run with a cache) the core was at 134 MiB with 64 threads and 79 MiB with 8. `core.apiThreads` (`CINIM_API_THREADS`) is 8 by default.
* **The path of the artifacts.** One thread serves all the shims, and it keeps the high-water mark of its heap: a block of 8 MiB lives in four copies at once (the message from the channel, the request decoded from Protobuf with its temporary buffer, the string made of it for the store), 33 MiB at the peak and 41 MiB kept; it appeared once, with the first big upload, and a later one did not add to it. The direct transfer from the shim (docs/storage-module.md, D-61) takes the bytes out of the core: with it on, three 20 MB runs up and down and two cache runs left the core at 34-36 MiB (it was at 71-79 MiB after the first one before), and the memory went to the module (31 MiB after six such runs, the reads streamed).
* The limit of the core's Pod, 512 MiB, is enough with room to spare.

## The storage service (the chart `cinim-storage`)

The object stores of a shard are the storage service's (blobgate, D-116, docs/storage-module.md); the chart `deploy/charts/cinim-storage` installs it into the namespace of the shard, with Garage (D-46), or stores that are already there (`stores.external`), or a mirror of servers that rclone can talk to (`stores.mirrors`). blobgate is a dependency of the chart: its image is `ghcr.io/zystem/blobgate` (the version of its chart, `Chart.yaml`), its chart archive is kept in `deploy/charts/cinim-storage/charts/`, and nothing of it is built here. A new version is a change of `version` under `dependencies` in `Chart.yaml`, `helm dependency update deploy/charts/cinim-storage`, and the same version in the `FROM ghcr.io/zystem/blobgate:<version>` line of `tools/image/Dockerfile.test` (Renovate does all three, `renovate.json`: the helm manager and the Dockerfile manager).

Every secret (of a shard, the admin token, the seal key) **must be random text, not a word or a phrase**: the service checks only the length, and makes the seal key into an AES key with one SHA-256. Make each one with `openssl rand -hex 32`, once, and keep it: give the same values again at an upgrade, because another seal key cannot read what the first one sealed.

```bash
openssl rand -hex 32
```

It prints 64 hexadecimal characters; run it once for each secret and put them where `<random>` stands:

```bash
helm install cinim-storage deploy/charts/cinim-storage -n cinim-001 \
  --set secrets.shards.001=<random> --set secrets.adminToken=<random> --set secrets.sealKey=<random> \
  --set stores.garage.enabled=true
```

Then the shard's chart is pointed at it: `storage.url=http://cinim-storage:18090`, `storage.tokenSecret.name=cinim-storage`, `storage.tokenSecret.key=shard-001`, and `storage.directUrl=http://cinim-storage.<namespace of the shard>.svc:18091` (required with `storage.url`: the shims send their bytes straight to the service, D-61, and there is no other way); the namespaces of organisations that exist already need the new rule of the network policy: delete their `allow-dns-and-collector` and the core makes it again. Garage is one node on one volume (`replication_factor = 1`: the volume is the only copy, so back it up; a production store needs three nodes in three zones, which the chart does not make); its secrets are made on the volume at the first start. Keep `secrets.sealKey` apart from the database and its backups: a database restored without it holds stores whose secrets cannot be opened. A step Pod never reaches a store; only the module does, and the chart's network policies let only the core and the chart's own Pods reach the module. Tried on the TESTING cluster on 2026-10-17 (docs/storage-module.md, "Phase 4 as done"); give the module at least 1 GiB of memory (the default).

## Health of the components

Every long-running component has a probe of the kind that can tell its trouble, and the probe of a component that depends on a database does not restart it for the database's sake.

| Component | Alive (a failure restarts it) | Ready (a failure takes it out of the Service) |
|---|---|---|
| core | `/healthz`: none of the threads that take the log, the reports and the artifacts, or the push channel, the watchdog, the triggers, the reconciler and the log gate has missed its round by more than its limit (`core/health.nim`: 60 s for the push channel, 120-180 s for the ingest servers, 300-900 s for the slow loops); 20 s x 6 | `/readyz`: the database answers a read through the leader in 2 s (`common/dbready.nim`, kept for 2 s); 10 s x 3 |
| job controller | none in Kubernetes: the core is its supervisor (D-62) and deletes it when it has not enrolled within 3 minutes or has not been heard from for 2 minutes; the Pod is `restartPolicy: Never` | none (it has no Service) |
| conductor | `conductor --healthcheck`: the core answered a hello within 90 s (the hello goes every 5 s; the file is in `/tmp`, an `emptyDir`); 20 s x 3 after 30 s | none |
| storage service (blobgate) | `/healthz` | `/readyz`: its database answers |
| Garage | admin API `/health` on 3903, 20 s x 9 | TCP 3900 |
| rqlite | `/readyz?noleader` (the node's API answers; a node without a leader is not restarted), 20 s x 15 after 60 s | `/readyz` |
| VictoriaLogs nodes | the chart's | the chart's |
| vlagent | none (the chart of the agent has no probe) | none |
| key service emulator | TCP 8443 (the example) | TCP 8443 |

A conductor that is cut off from the core is **alive** to Kubernetes in the ordinary sense and useless; the heartbeat makes that visible, and the restart that follows loses nothing (a conductor's runs are replayed from the journal). A controller is not left to Kubernetes at all: the core judges it by the reports it receives and kills it when they stop, and the Pod it makes next carries a new token. A core that is not ready is still alive and still takes what reaches it.

## The volume the steps of a run share

The steps of a run see one `/cicd/workspace` (STO-001, STO-002): the controller of an organisation makes a PersistentVolumeClaim `cicd-run-<run id>` before the first
Pod of the run and mounts it in the Pod of every step, its `workspace/` at `/cicd/workspace` and its `state/` at `/cicd/state` (the env file of `$CICD_ENV`, STO-003). A
file that one step writes is there for the next; so is a variable it writes to `$CICD_ENV`. The step's own files (`$CICD_OUTPUT`, `$CICD_MASK`) are in an `emptyDir` at
`/cicd/run`, so that two steps of a run never write the same one. Artifacts (docs/artifacts.md) are for what must outlive the run or reach people; the volume is for
what the steps of one run hand to each other.

A job may ask for a `/dev/shm` of its own, in memory: `ci.single["a"]{ shm = "1Gi", ... }` (64Mi to 8Gi; a Pod has 64Mi unless asked). It is an `emptyDir` with `medium: Memory` mounted at `/dev/shm`, counted in the Pod's memory limit, and it is for what keeps its data in memory: the scratch databases of the test run of the repository's pipeline, whose fsyncs on the disks of a node took from 1 ms to 160 ms and made the tests time out, a browser. A job's volume and a Pod's CPU: the build Pods have a CPU request and limit (`build.cpuRequest`, `build.cpuLimit`, 500m and 4 cores): a build or a compile that is not stopped takes every core of its node and starves the database of the platform.

A job with `workspace = "isolated"` (STO-002) has a volume of its own, `cicd-job-<job id>`, made at its first step and mounted in its steps only; it is deleted with the run's volume. The
Pods of such a job are kept on one node (ReadWriteOnce), the Pods of different jobs are not tied to each other, so the jobs of one run (the builds of `ci.parallel`) may spread over the nodes: every step Pod asks the scheduler, softly, to spread over the nodes among the step Pods of the namespace (`topologySpreadConstraints`, `ScheduleAnyway`, D-74), because the first Pod of a volume decides where the volume is made and the default scheduler scores nodes by what their Pods request, which the small step Pods do not change, so one node got them all.
It has a `state/` of its own as well: `$CICD_ENV` does not reach other jobs, pass values with `env = {...}` of `ci.single` or `outputs`. A job that clones with one tool and builds with
another runs its steps in different images (`step.sh["a"]{ cmd = ..., image = ... }`). The size is that of the run's volume, so a run of N isolated jobs holds N+1 claims of `runStorage.size`.

```yaml
runStorage:
  size: 5Gi                      # the request of a run's claim
  storageClass: ""               # empty is the cluster's default class
  accessMode: ReadWriteOnce      # ReadWriteMany if the class has it
  retention: {succeeded: 0, failed: 86400}
```

With `ReadWriteOnce`, which most classes of local or block storage give, the volume can be attached to one node, so the Pods of a run are kept on one node (a pod affinity term over
the run label; the first Pod of a run matches its own term, which Kubernetes allows). That limits the steps of one run to the resources of that node; with `ReadWriteMany`
they spread. An init container (`cicd-shim --prepare-volume`, from the step's own image, with the step's own security context) makes the two directories before the step, because
the kubelet would make a missing `subPath` as root and a step that is not root could not write there; the directories are open to every user of the run, since a build Pod is
root of its user namespace while an ordinary step is user 1000.

**`ReadWriteMany` and the build profile.** A class that gives `ReadWriteMany` as an NFS export (LINSTOR's `linstor-rwx` does: the CSI driver exports a replicated volume with NFS-Ganesha,
`deploy/examples/linstor`) works for the ordinary steps of a run and **not for a build step**. A build Pod runs in a user namespace of its own (`hostUsers: false`, D-42), and the container runtime then mounts
every volume as an idmapped mount, which NFS does not support: the Pod stays in `Init:StartError` with `failed to set MOUNT_ATTR_IDMAP ... maybe the filesystem used doesn't support idmapped mounts`, and the run ends
as an infrastructure error. So: **an organisation whose pipelines have build steps (and so the self-build) uses a block, `ReadWriteOnce` class for the run volume**; `ReadWriteMany` fits pipelines that only have ordinary steps, where it is the way
for steps on different nodes to share one workspace (parallel jobs, `ci.parallel`, which is not built yet). The class is a value of the shard (`runStorage.storageClass`), not of a run, so a shard has one of the two; a choice per run or per organisation
is not built.

When the run is over and `retention` seconds have passed, the claim is deleted: the core names the run in the poll of the organisation's controller, again and again, until the controller
answers that the claim is gone (`runs.storage_released`; a run that never had a volume counts as released). So a lost answer or a restarted controller costs nothing, and a claim
is not left behind by a controller that was not there at the end of a run. The namespace's quota counts the claims (50) and their size (500 Gi).

Checked on the TESTING cluster (class `directpv-min-io`, `ReadWriteOnce`), through the API alone: a run of four steps in one organisation. The first step (user 1000) wrote a file, a file in a subdirectory
and a variable to `$CICD_ENV`; the second (user 1000, another Pod) read both files and the variable; a step of the build profile (root of a user namespace, `hostUsers: false`) read what the others wrote and wrote a
file of its own; the last step (user 1000) read the file of the build step. The directories of the volume were `drwxrwxrwx` owned by user 1000, and `$CICD_WORKSPACE` was `/cicd/workspace`. The run succeeded, and the claim was deleted a few seconds
after the controller removed the last Pod. A run whose step exited with 3 kept its claim (the retention for a failed run is a day). The first claim on a node showed one failed provisioning
(`VolumeBinding`) that the scheduler retried by itself; on a cluster whose node disks had no room left for a claim the Pod waited in `Pending` (the scheduler does not know DirectPV's free space) until it chose
a node with room or `start_timeout` ended the attempt and the step was repeated. The same run, with the working directory change of the shim (every step printed `pwd` as `/cicd/workspace` and used relative paths), succeeded on the second test cluster (k3s, `local-path`, `ReadWriteOnce`), build step included. Checked with `ReadWriteMany` (LINSTOR over NFS, two replicas and a tiebreaker): the first two, ordinary, steps of a run shared files and `$CICD_ENV` as on `ReadWriteOnce`, the third, a build step, did not start (above). Not checked: the parallel steps of one run (`ci.parallel` is not built, so the pod affinity of `ReadWriteOnce` was only
checked for being accepted), a class without `fsGroup` support, a controller restarted while a run was going.

A step's command starts in `/cicd/workspace` (the shim changes to it before the command runs; the working directory of the image is not used), so relative paths mean files on the shared volume. If the directory is missing the command starts in the image's own directory.

## Reconciliation and retention

At start and every `organizations.reconcileInterval` seconds (300) the core compares the organisations in its database with their Kubernetes objects
and makes again what is missing, with the same content: a deleted NetworkPolicy, a lost Deployment, the whole namespace after a restore into a new
cluster. A switched-off organisation is expected without its controller and its Ingress. The controller of an organisation is a Pod that the core makes and supervises (D-62): it lists the controller Pods of the namespace and deletes the ones it does not know or that are not healthy, and when none is good it
makes one with the token of the current generation of the identity (a new generation first when the identity was used). Apart from the controller's Pod and a NetworkPolicy that differs from what the core makes now (every policy carries the
fingerprint of the object, `cinim.io/spec-hash`; one with another or none is deleted and made again, `policies_replaced` says which), the reconciliation
deletes nothing: a namespace of this shard that no organisation owns, or whose policy labels differ from what the core would make (Pod Security,
the build-pod policy), is an alert. The core reads only namespaces and the controller Pods, so a Secret or a NetworkPolicy that was
changed by hand is not noticed, only one that is missing.

```bash
GET  /api/v1/organizations:reconcile      # the last pass: what was made again, the alerts, what the retention deleted, the interval and the retention
POST /api/v1/organizations:reconcile      # run a pass now
```

**Upgrading the controller of an existing organisation.** The Pod of the controller carries the fingerprint of what the core makes (`cinim.io/controller-spec`: the SHA-256 of the Pod made with no generation and no token: the image, its environment, its resources; the settings of the shard are not in it, they reach a controller in the answers to its poll). At every pass the core compares it with what it would make now, and a Pod with another one (after `helm upgrade` gave the core a new controller image) is **deleted and made again** with a new token. The state of a controller is on its volume and the Pods of the steps that are running are adopted by the new one (D-29), so a running step does not notice. `GET /api/v1/organizations:reconcile` says which controllers were replaced (`controller_replaced`) and why each Pod was deleted (`controller_removed`). The controller replaces the ConfigMap that carries the shim at every start, so the new image brings its shim to the Pods of the steps that start after that.

A switched-off organisation is kept `organizations.retention` seconds (14 days) from the moment it was switched off, then deleted for good: its namespace
with the volumes and its record. `0` deletes it at once and a negative value never; `DELETE ?purge=true&force=true` deletes it earlier.

## What the core makes for an organisation

`POST /api/v1/organizations` makes the namespace, the controller (its ServiceAccount, RoleBinding, Secret with the transport keys, state
volume and Deployment), the quota, the limit range, the network policies and, in the `multi` mode, the Ingress of the organisation (SHD-007);
`DELETE` switches an organisation off and `DELETE ?purge=true` deletes it. The job controller runs from its own image, `<image.repository>-controller:<image.tag>`, and a conductor from `<image.repository>-conductor:<image.tag>`; neither has a value of its own in the chart.
The chart expects `/core` in `image.repository`, the controller's and the conductor's images next to it; no pipeline publishes the images by itself yet (`tools/image` builds them, see above).
A volume of the controller needs a StorageClass: set `controller.stateStorageClass` when the cluster has no default one.
