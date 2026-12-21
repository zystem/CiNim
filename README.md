# CiNim

A self-hosted CI/CD platform for Kubernetes, written in Nim. The full specification is in [`docs/specification.md`](docs/specification.md): requirements, the decision log (D-xx) and, in Appendix A, the measurements behind the decisions.

Working today, through the REST API and a read-only UI (`/ui`: the login, the runs, a run with its steps and logs, the components; docs/ui.md): Lua pipelines with a replay journal (`ci.pipeline`, `ci.job`, `Job:sh`, `ci.now`, `ci.random`,
`ci.sleep`), typed launch parameters (`ci.string`, `ci.number`, `ci.bool`, `ci.choice`) that reach the steps as environment variables, a Pod per step,
the log pipeline (shim in the Pod, spool, core, vlagent, VictoriaLogs), the launch gate (RUN-015), component liveness, step metrics, diagnostics of a Pod's end
(reason, message, events, node), organisations with a namespace and a job controller each (SHD-001 to SHD-009: create, switch off, delete, the reconciliation with
their Kubernetes objects and the retention of a switched-off one, the router in the `multi` mode), API tokens with scopes (IAM-003), users with the roles admin, rw, dev, ro (basic RBAC, IAM-001), step secrets sealed in the
database under a master key that can live in a hardware token (D-45, `docs/hardware-key.md`), triggers (schedule, webhook, manual), artifacts that go through the core
to the storage service (blobgate, D-116: a project of its own, a dependency of the chart `cinim-storage`) with Garage or a mirror of any servers that rclone can talk to behind it (D-46) and a choice of store per organisation (D-59), image builds as build Pods under an admission policy (D-42, Kaniko, rootless BuildKit and Buildah) and the simple network modes
(SHD-009). CiNim builds, tests and rolls itself out that way (`.ci/pipeline.lua`, read from the repository by a conductor at the commit a webhook names, D-63; its deploy step runs with the token of its own Pod, and the rights of that account are `deploy/examples/self-build/deployer.yaml`). The steps of a run share a volume (STO-001: a claim per run, `/cicd/workspace` and `/cicd/state`). Steps run in parallel: `ci.parallel` (with `max_parallel`, `fail_fast`, nesting) and `ci.matrix` (`docs/parallel.md`). Not built yet: the UI (apart from the router page), `j.checkout`,
caches, `ci.input`, `ci.spawn`, the cleanup of a cancelled run, plugins, plain variables of the four levels, OIDC/RBAC, the audit log and backups. The delivery plan is
section 17 of the specification; the sections of the specification describe the target, and the status above is the one that holds.

## Structure

| Component | Directory | Role |
|---|---|---|
| core | `src/core` | scheduler, log collector (a proxy to vlagent), launch gate, REST API, `/metrics`; state in rqlite |
| storage service | `deploy/charts/cinim-storage` (blobgate, github.com/zystem/blobgate, as a dependency) | the object stores of a shard behind one HTTP API (D-116): Garage (S3), or a mirror of WebDAV, FTP, SFTP, S3 and other servers through rclone, the inventory, the repair; state in rqlite, no volume |
| job controller | `src/jobcontroller` | creates and tracks step Pods (logic is separate from Kubernetes: `logic.nim` and `backend.nim`), state in sqlite |
| conductor | `src/conductor`, `src/executor` | Supervisor and run processes; Lua sandbox, journal, replay |
| shim | `src/shim` | runs the step's command in the Pod: secret masking, log spool, metrics, timeout, events in the Pod log |
| router | `src/router`, `deploy/charts/cinim-router` | the `multi` mode (SHD-006): a registry of organisations that the cores register with, a page with their availability and a JSON list; proxies nothing |
| contracts | `proto/` | Protobuf, `buf lint`, compatibility tests |

Transport between services: gRPC with mutual TLS (D-104; nimgrpc). HTTP layer: GuildenStern (D-25). Kubernetes client: nim-kubeclient (D-118).

## Documentation

- `docs/specification.md` — the specification, decision log and measurements;
- `docs/deployment.md` — installing a shard, organisations, image builds, the network modes;
- `docs/settings.md` — execution profile settings (retries, log limit, spool, timeouts) and cluster requirements;
- `docs/metrics.md` — step metrics, `metrics = {...}` in Lua, `/metrics`;
- `docs/secrets-masking.md` — secret masking, `$CICD_MASK`, step secrets;
- `docs/variables.md` — the plain variables of an organisation, their precedence under the launch parameters;
- `docs/hardware-key.md` — the master key of the step secrets in a hardware token (SmartCard-HSM), the key service and its emulator;
- `docs/triggers.md` — launch parameters and triggers;
- `docs/artifacts.md` — artifacts, the object store, the spool fallback;
- `docs/storage-module.md` — the storage service (`cinim-storage`, blobgate): what the core relies on, the chart, the stores, the choice per organisation, the direct transfer from the shim, the room in the store;
- `docs/database.md` — the design of the rqlite database (design, not built yet): the schema, the writes, the terms of keeping history, the backup, the plan;
- `docs/ci-pitfalls.md` — known pitfalls of other CI systems and how this platform handles them;
- `docs/state-machines.md` — state machines (generated: `nim c -r tools/gen_state_docs.nim`);
- `docs/threat-model.md` — the threat model;
- `docs/evidence/` — raw outputs of the log-store comparison (A.7).

To contribute or report a problem:

- `CONTRIBUTING.md` — how to build, test and send a change; `DCO.md` — the sign-off every commit carries; `CODE_OF_CONDUCT.md`; `GOVERNANCE.md` — who runs the project and what is not met;
- `SECURITY.md` — how to report a vulnerability (privately, through GitHub), the times, the supported versions;
- `CHANGELOG.md` — what changed (no release has been made yet).

## Build and tests

Working rules: tests first; the name of a test contains the ID of the requirement it verifies.

```bash
nimble test          # unit tests (need a static nghttp2 in /opt/nghttp2, see below; the tests make their own TLS keys)
nimble testsan       # the same under ASan/LSan
nimble testcontract  # Protobuf contracts (tools/test/run.sh runs them with the unit tests; the compatibility one needs buf, the test image has it)
```

Dependencies that are not plain nimble packages:

- `nimgrpc` (`requires "nimgrpc >= 0.10.0"`, github.com/zystem/nimgrpc): gRPC on nghttp2 and BearSSL. It links a **static nghttp2 1.61 or later** from `/opt/nghttp2` (`include/`, `lib/libnghttp2.a`; `-d:nghttp2Prefix=<dir>` or `NGHTTP2_PREFIX` for `config.nims` for another place; the recipe is in `tools/image/Dockerfile.deps`) and zlib.
- `guildenstern`: upstream 9.0.1 or later (it carries the fixes that were a local patch on 9.0.0).
- libsodium (the sealing of the secrets): the distribution package.
- libpcre (`libpcre3` on Debian and Ubuntu): the UI templates load it at run time (`tests/unit/ttemplates.nim` fails with `could not load: libpcre.so` without it).
- The client of the Kubernetes API is the nimble package `kubeclient` (it comes with `nimble install -d --lockFile=cinim.lock`; its TLS is BearSSL and needs no `-d:ssl`; the core is built with `-d:ssl` for its other TLS, which `tests/nim.cfg` sets for the tests).

`tools/test/run.sh` runs all unit tests and the integration tests that need only rqlite, in parallel (about 2 minutes; rqlite runs in Docker containers, one per worker, removed when the run ends (kept when an integration test failed)). 
The tests in the repository need only rqlite. What a whole cluster adds (the core, the job controller, the conductor and the shim in real step Pods) is tested on a **deployed shard**: a test cluster is brought up with the chart `deploy/charts/cinim-shard`, which brings rqlite, VictoriaLogs and vlagent as subcharts (docs/deployment.md), and the pipeline of this repository (`.ci/pipeline.lua`) is run by it on every push, the tests of this repository among its steps. The suite that started a core on a developer's machine and `kubectl proxy` for it was removed on 2026-12-21: it had not run since the key service became required (D-106).

Every test file writes its results as XML in the JUnit format, `build/test-results/<kind>-<name>.xml`; what failed, and why, is `build/testresults failures build/test-results/*.xml` (the runner prints it at the end). A file fails on its exit code, on a failed test and when its XML is not complete. The `nimble` tasks do not write the XML.

Only the shim and the CLI are required to be static; the other services may carry libraries in images no larger than Alpine (the core needs OpenSSL, `-d:ssl`, to reach a router over https). Static binaries for Pods and for the test host (nghttp2 and libsodium linked in, UPX for the shim) are built in an Alpine container:

```bash
tools/shim/build_static.sh build/cicd-shim-logging-static src/shim/shim.nim -d:shimLogging 1
tools/shim/build_static.sh build/core-static src/core/main.nim "-d:ssl" 0
```

The two images of the platform need no Docker daemon: `tools/image/kaniko-build.sh` builds them in the cluster with Kaniko, as a build Pod (D-42), from
`tools/image/Dockerfile.<component>` (each from the image of the libraries, `Dockerfile.deps`); `tools/image/build-local.sh` builds them on a workstation with a local Docker (seconds after a change).

Long runs (the soak test of NFR-013) use `tools/soak/run72.sh`. `tools/bench/state_store_bench.py` is the state-store benchmark behind A.2 (rqlite, PXC, PostgreSQL); `tools/bench/postgres.helmfile.yaml` deploys the PostgreSQL cluster it uses.

## License

MIT, see `LICENSE`; third-party notices in `THIRD_PARTY_NOTICES`.
