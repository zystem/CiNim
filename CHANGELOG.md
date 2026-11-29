# Changelog

The format is that of [Keep a Changelog](https://keepachangelog.com). The project has made **no release yet**: everything is in `## [Unreleased]`, from the last weeks, and the history before is in git (`git log`, the first commit is of 2026-10-03). The first release will name its version and list what it holds.

## [Unreleased]

### Added
- **ThreadSanitizer mode of the tests** (`CINIM_TEST_TSAN=1 tools/test/run.sh`) with a classifier of the reports in Nim (`tools/test/tsanreport.nim`: ours, nimgrpc, tests, GuildenStern, other, runtime; only the first three fail a file); the pipeline parameter `TSAN`. It showed three errors of tests, which are fixed.
- **`j:image` returns `digest` and `ref_digest`** of the image it built or found (Kaniko's `--digest-file`, `crane digest`), the input of a signing step.
- **Answers `500` carry a `request_id`** (`src/core/apifailure.nim`); the log of the core has the line for it.
- `tools/deps/lock.sh` and **`cinim.lock`**: the exact versions and commits of the nimble packages.
- `SECURITY.md`, `CONTRIBUTING.md`, `GOVERNANCE.md`, `CODE_OF_CONDUCT.md`, `DCO.md` (a sign-off on every commit of a pull request, checked by the workflow `DCO`) and the templates of issues and pull requests.

- **Fuzzing of the parsers of bytes that another program wrote** (`tests/fuzz/targets.nim`, 21 targets, the archive of a cache among them; `tests/unit/tfuzz.nim` in the suite and in the nightly ASan run, `tools/test/fuzz.sh` with libFuzzer and AddressSanitizer). It found that a filter in the LDAP settings nested a hundred thousand levels deep ended the process (see Fixed).

### Changed
- **The results of the tests are XML in the JUnit format** (`tools/test/run.sh`: `build/test-results/`, read by `tools/test/testresults.nim`; `tsanreport --xml` writes the same form). The runner no longer counts lines of the console text, a test file whose XML is not complete fails even with exit code 0, the failures are printed with their reasons at the end, and the pipeline takes the logs to show from `build/test-logs/failed.txt`. The two test files on `unittest2` use `std/unittest`.
- **nimgrpc 0.9.0** (from 0.6.0). 0.8.0 closes [GHSA-6p4v-6g7c-g9hv](https://github.com/zystem/nimgrpc/security/advisories/GHSA-6p4v-6g7c-g9hv): a TLS peer that did not read could make one connection take hundreds of megabytes of the core's memory. New defaults of its servers, which the core keeps: 4096 connections a port, a connection with no call closed after 15 minutes (the next request dials again), 1024 calls and 256 MiB waiting for a worker (docs/shim-grpc.md).
- **nimgrpc 0.6.0** (`>= 0.6.0`), **nghttp2 1.71.0**, **blobgate 0.14.0** (the chart dependency and the image of the tests; **releases up to 0.13.1 could damage or lose stored objects**; **an upgrade from a release before 0.14.0 is not a rolling one**: scale the storage service to 0 first, then `helm upgrade`, and do not downgrade; it adds columns and a table at its start; the ETag of an object made of parts is the one S3 makes).
- **What a build takes from outside is pinned**: the base images by digest, the sources that scripts cloned by a tag or a head by commit, the archives of nghttp2 and rqlite by SHA-256, the nimble packages by `cinim.lock`; `tests/unit/trepository.nim` refuses what is not.
- `onRequest` of the core, one procedure of 2550 lines, is the dispatch of 50 procedures, one for each group of routes; the text of the bodies is unchanged.
- `-d:QueueSize=20000` for every build: a slow request kept its connection only while fewer than 200 others were handled (GuildenStern 9.0.2; the cure is in the library, the issue is olliNiinivaara/GuildenStern#39).
- The soak (NFR-013) runs from a Buildbot that is kept in a separate repository (the owner, 2026-11-20), not from a CronJob and no more from Woodpecker (removed 2026-11-22, with `.woodpecker/soak.yaml`: it told nobody when a run failed); the worker Pod has `CAP_SYS_PTRACE` only (LeakSanitizer). The first run there (24 h) failed by its verdict: RSS growth 6.72 % against 2 %.

### Fixed
- **The chart `cinim-shard` no longer makes a PodMonitor (VMPodScrape) for rqlite**: rqlite 9.1.3 has no `/debug/prometheus`, and every target of it answered 404.
- **The core no longer leaves a connection to rqlite open for each client it makes** (`src/common/rqlite.nim`: an `RqClient` closes its connection when it goes out of scope; `std/httpclient` closes nothing by itself). On the TESTING cluster the core held 29 976 open connections 14 hours after a start, about 35 new ones a minute, and had restarted 12 times in 11 days (the last time killed at its limit of 512 MiB). The connections did not explain all of its memory: the rest was the leak of the next entry.
- **The core no longer keeps a TLS context for every request it makes over TLS** (`src/common/tlsctx.nim`: a `SslContext` of Nim has no destructor, the new type has one). Each request to the Kubernetes API left about 17 KB, two every 15 s to look at a controller and about two dozen every 300 s to reconcile an organisation: on the TESTING cluster the core grew by 13.5 MiB an hour doing nothing, from 28 to 218 MiB in 12 hours (2026-11-29). The calls of the key service (24 KB each) and the connections to a directory over ldaps (13 KB) did the same.
- **The soak job prints a line an hour** (`tools/soak/job.sh`, `SOAK_HEARTBEAT_SECONDS`): the first soak of 72 hours failed and kept three lines of log, so the reason is not known; the end of the log of a step that is silent for 72 hours never arrived.
- **The archive of a cache is read with a limit** (`src/shim/cachepack.nim`): a chunk of the file is refused when it holds more than 4 MiB once unpacked (before, 400 KiB of gzip took 400 MiB of memory and the unpacker ran out of it: a poisoned cache entry could make every step that restores it fail), and the unpacked files keep their permission bits but not the setuid, setgid and sticky bits of the archive.
- **`encodeFilter` of the LDAP client has no more unlimited recursion**: a filter nested more than 32 levels is refused with an `LdapError` (a filter of a hundred thousand brackets ended the stack: found by the fuzzer).
- A `TlsConfig` shared by several threads was freed early (ORC counts without atomics) and killed the soak with SIGSEGV in BearSSL: every connection has its own object now.
- `tests/integration/tldap.nim` took a port of the kernel's own range and stopped when another test held it; the ports are below 32768.
- `tools/test/run.sh` gave the files of `unit` and `integration` that have one name a single compiler cache, and a parallel run failed to link now and then; every file has its own.
