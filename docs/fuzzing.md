# Fuzz runs on CiNim

How-to: put a repository that has the one fuzz entry point on CiNim, so that it is fuzzed for hours with a corpus that grows from run to run. The pipeline is `.ci/fuzz.lua`; it is the same for every repository, and the repository is a launch parameter.

## What a repository needs

A `fuzz.py` in the folder `tools` of the repository, with the contract `python3 -I tools/fuzz.py --seconds N --corpus DIR --crashes DIR --cache DIR --junit FILE` (the owner's rule, one entry point for every runner). It exits 0 only when no target failed and each target ran at least 90 % of its seconds, and it writes the JUnit file itself: **CiNim does not read the JUnit file**, the exit code is the verdict and the file is an artifact for a person. Nothing is changed in the repository for CiNim.

## What a run does

1. The worker image is looked for in the registry and made when it is missing: `fuzz-go:<hash of tools/image/Dockerfile.fuzzgo>` (Go 1.26.12, a C compiler for cgo and Python 3) for `LANGUAGE=go`, `fuzz-go127:<hash of tools/image/Dockerfile.fuzzgo127>` (Go 1.27.5, for a program whose `go.mod` asks for it) for `LANGUAGE=go127`, `fuzz-nim:<hash of tools/image/Dockerfile.fuzznim>` (clang 18 with libFuzzer and the sanitizer runtimes, Nim 2.4.0, Python 3, git, curl, cmake and zlib's headers, which the build scripts of nimgrpc need) for `LANGUAGE=nim`. Looking needs the registry's login, which only a run on a protected ref may use (`REGISTRY_LOGIN`); a run on another ref names an image that exists in `IMAGE`.
2. The repository is checked out into `src` (the mirror of the repository is a cache of the organisation, as for the self-build).
3. The corpus of the last run is restored from the cache `fuzz-<name>-corpus-*` (the latest entry) into `corpus/`.
4. `fuzz.py` of the repository runs **from the root of the repository** (`cd src`, as its contract says; the paths of the corpus, the crashes, the cache and the JUnit file are absolute) with `FUZZ_SECONDS` = the parameter `SECONDS`; its results go to `out/junit.xml` and `out/crashes/<Target>/`. The step does not fail the run by itself (`ignore_failure`).
5. The corpus is saved under a **new key** `fuzz-<name>-corpus-<date>-<commit>-<time>`: a cache key is never replaced (docs/cache.md), and `run.tag` is the same for two runs of one commit on one day.
6. `out/**` is uploaded as the artifacts of the run, also when the fuzzing failed (an artifact is taken after a step that succeeded, so the upload is a step of its own).
7. Only then does the run end `FAILED`, with the code of `fuzz.py` of the repository in its message, when that code was not 0.

**One at a time.** The fuzz job holds the lock `fuzz` of the organisation (D-51, `lock` of a job): the fuzz runs of every repository go one after another, in the order they came, also when they were started at the same time (the weekly triggers all fire at one minute). A run that waits is suspended: it holds no Pod and no place of a conductor, and the other work of the organisation is not held back (the lock is only for jobs with that name). So the fuzzing takes one build Pod's share of the cluster at any time: its CPU limit (4 cores by default, `build.cpuLimit`), which is a sixth of the 24 cores of three workers of 8. The lock is let go also when the fuzzing failed. The Pod is not pinned to a node. **Not run:** two fuzz runs at once on the shard, to see the second wait and go on after the first (the lock itself is tested in `tpipeline` and the order of the steps in `tfuzzpipeline`).

No token and no write access to the repository is in the Pod. What a run found is an artifact that a person takes (`GET /api/v1/runs/<id>/artifacts`) and turns into a pull request.

## Start one by hand

The parameters: `REPO` (required, https), `REF` (`main`), `NAME` (the name of the corpus cache, empty: the last part of `REPO`), `LANGUAGE` (`go`, the default, `go127` or `nim`), `SECONDS` (all targets together, 600), `REGISTRY`, `PULL_REGISTRY`, `REGISTRY_INSECURE`, `REGISTRY_LOGIN`, `IMAGE`. The project must allow the profile `build` (`allowed_profiles`) and, for `LANGUAGE=nim`, the profile `sanitize` too, and, for more than a day, `max_step_timeout_seconds`; the step's timeout is `SECONDS` and 1500 more.

```bash
curl -s -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' http://<shard>/api/v1/runs -d '{
  "organization": "<org>", "project": "<project>", "commit": "main", "path": ".ci/fuzz.lua",
  "params": {"REPO": "https://github.com/zystem/esror.git", "SECONDS": "300", "REGISTRY": "<registry>", "PULL_REGISTRY": "<registry>"}}'
```

The same body is a schedule trigger (`docs/triggers.md`): `{"name": "fuzz-esror-weekly", "kind": "schedule", "schedule": "30 7 * * 6", "project": "<project>", "ref": "main", "path": ".ci/fuzz.lua", "concurrency": "abort_newest", "params": {...}}`. `path` is the script's file (a trigger made with `script_path` runs `.ci/pipeline.lua`, the self-build, with no error), and `abort_newest` is the trigger's way to skip a run while the last one still runs (`skip` is refused). A trigger `fuzz-esror-weekly` for `esror` (`30 7 * * 6`, `SECONDS` 3600) was made on the stable installation on 2026-12-23; **not run: it has not fired yet** (the first firing is Saturday 2026-12-26 07:30 UTC), and the weekly cron has never fired on CiNim.

## What was run (2026-12-22, the stable installation, `esror` at its `main`, Go 1.26.12)

| Run | Seconds | Corpus restored | Corpus saved | Verdict |
|---|---|---|---|---|
| 1 | 300 | none (`miss`) | 281 files | OK |
| 2 | 300 | 281 files | not saved: `the key is stored already` (the fault of the key, below) | OK |
| 3 | 120 | 281 files | 383 files | OK |
| 4 | 120 | 383 files | 454 files | OK |
| 5, a fixture with a target that always crashes (`FuzzCrash`), 60 s | 60 | none | 3 files | **FAILED** with `ended with code 1`; `out/junit.xml` (`failures="1"`) and `out/crashes/FuzzCrash/c313035609292c24` were uploaded |

The fault found: the key of the saved corpus was `run.tag` alone, the same for runs 1 and 2 (one commit, one day), so the grown corpus of run 2 was lost; the time of the save is in the key since run 3. The corpus of `FuzzFilebeat` went 113 (run 1), 148 (run 3), 166 (run 4) files. The unit test of the pipeline is `tests/unit/tfuzzpipeline.nim`.

Not run: several repositories side by side on the three nodes, a run of hours, the weekly trigger, a corpus that came from the volume of another runner, the quota with all the repositories (the corpus of one is 0.02 MiB after four runs; the organisation's quota is 5 GiB and its other caches hold about 700 MB).

## A Nim repository: the profile `sanitize` (D-121)

A Nim fuzz run is built with clang and `-fsanitize=fuzzer,address,undefined`. AddressSanitizer brings LeakSanitizer, which stops the threads of its own process with `ptrace`; where `kernel.yama.ptrace_scope` is 2 (the Talos nodes) that needs `CAP_SYS_PTRACE`, and a Pod without it ends every run with `LeakSanitizer has encountered a fatal error` and no leak report. The leak check is never switched off (`detect_leaks=0` is not an answer), so the fuzz job of a Nim repository has the profile `sanitize`: a build Pod (root of a user namespace of its own, `hostUsers: false`, `RuntimeDefault` seccomp, every capability dropped but the build ones) with `SYS_PTRACE` added and the label `cinim.io/sanitize=on`. The capability inside a user namespace reaches the processes of the Pod and nothing of the node.

What the cluster needs, once:

1. **The shard has the build profile** (`build.enabled`), and the project is granted `sanitize` as it is granted `build`: `PUT /api/v1/organizations/<org>/projects/<path>/settings` with `{"allowed_profiles": ["build", "sanitize"]}` (the permission `profile.grant`; a group above the project may hold it for every project under it).
2. **The job controller of the organisation is exempt from Pod Security by its exact user name**, because `baseline` refuses `SYS_PTRACE` for any Pod. In the API server's `PodSecurityConfiguration`:

   ```yaml
   exemptions:
     usernames:
       - system:serviceaccount:<org namespace>:cinim-job-controller
   ```

   (on Talos a `KubeAdmissionControlConfig` document named `PodSecurity` in the patch of the control planes; `kube-system` is added by Talos itself). Names are exact, there is no wildcard: a new organisation is a new line. Nothing but that account is exempt, and the admission policy of the chart still holds every Pod of the namespace: `SYS_PTRACE` only for a build Pod with the sanitize label, and, since the exemption takes the `baseline` floor away, no host namespaces, no `privileged`, no `hostPort`, no `procMount` other than `Default` and no `hostPath` for any Pod.
3. **The policy of the chart is the new one** (`helm upgrade` of the shard): the older text refuses `SYS_PTRACE`. The text to try by hand is `deploy/examples/build-pods/policy.yaml`, and `deploy/examples/build-pods/test.sh` has the cases of the sanitize Pod.

Run on 2026-12-23 on the TESTING cluster (the policy of the example text, dry-run as the job controller's account of a scratch namespace): a sanitize Pod with `CHOWN`, `SETFCAP` and `SYS_PTRACE` was admitted; the same with `SYS_ADMIN`, a build Pod with `SYS_PTRACE` and no label, an ordinary Pod with the label, a sanitize Pod without `hostUsers: false`, a `privileged` one, one with a `hostPath` and one with a `hostPort` were refused, and a sanitize Pod made by another account was refused (`only the job controller of the namespace may make a build Pod`). With the exemption in the API server (applied to the three control planes), the dry-run as the controller's account no longer stopped at Pod Security and was decided by the policy; as an administrator, who is not exempt, `SYS_PTRACE` is still refused by `baseline`. In a probe Pod of a scratch namespace of the privileged level, with `SYS_PTRACE`, LeakSanitizer reported a leak of 77 bytes with its line; without the capability it died with the fatal error above. ### What was run (2026-12-24, the stable installation, 180 s or 300 s for all targets, `main` of each repository)

The controller and the policy were the new ones (`20261224-11e210b`, rolled out the same morning), the group `fuzz` was granted `sanitize`, and `.ci/fuzz.lua` ran with `LANGUAGE=nim` and the profile `sanitize`. The verdicts below are read from `out/junit.xml` of each run with an XML parser, not from the log.

| Repository | Targets | Seconds asked / measured per target | Executions (all targets) | Corpus files saved | Verdict |
|---|---|---|---|---|---|
| nim-posixglob (runs 1 and 2) | 1 | 180 / 181 | 10.1 M each | 61, then 60 (run 2 restored the 61) | OK, OK |
| nim-globmatch | 1 | 180 / 182 | 0.19 M | 997 | OK |
| nim-hsm | 6 | 30 / 31 to 32 | 1.74 M | 1791 | OK |
| nim-kubeclient | 3 | 60 / 62 | 0.76 M | 1275 | OK |
| nim-promlite | 1 | 180 / 182 | 3.5 M | 235 | OK |
| ringstore | 5 | 36 / 37 to 38 | 3.9 M | 1197 | OK |
| kubik | 5 | 36 / 37 | 1.3 M | 4663 | OK |
| imagepin | 4 | 45 / 46 to 47 | 3.8 M | 6800 | OK |
| nim-bearssl-tls | 3 | 60 / 61 | 0.5 M | 534 | OK |
| nimgrpc (300 s) | 11 | 27 / 28 | 1.5 M | 2469 | OK |

No target crashed and no `crashes` folder had a file. Two things were found on the way, both in the image, and mended in `tools/image/Dockerfile.fuzznim`: the nghttp2 build script of nimgrpc needs `curl` (the run ended `curl: not found`, nothing was fuzzed) and its seed maker includes `zlib.h` (`zlib1g-dev`). Both failed runs stopped with exit 1 before any target was fuzzed, and the verdict said so: a run that fuzzed nothing is a failure, as intended. The second run of nim-posixglob restored the corpus of the first from the cache of the organisation (`fuzz-nim-posixglob-corpus-...`, 61 files) and saved 60.

**Not run:** LeakSanitizer finding a planted leak through the `fuzz.py` of the repository in the Pod (it did in a probe Pod, with the leak's line); the check of `vm.mmap_rnd_bits` in the Pod (`fuzz.py` says it cannot read the file there, and the value on the nodes was not read in these runs); which Nim built each repository (the pins differ: nim-posixglob 2.2.4, nimgrpc 2.2.14, nim-globmatch 2.4.2; all of them built and fuzzed, with the image's 2.4.0 or the one their `fuzz.py` fetched, and this was not checked); several repositories side by side; runs of hours; the weekly triggers of the Nim repositories; a second organisation.

## The corpora of the Buildbot (moving them)

The Buildbot kept a corpus for each repository on its worker, and a copy of them is in its S3 store (`corpus-backup/<date>/fuzzall-<repository>.tar`, the tar of the folder of the repository: `<repository>/corpus/<target>/<input>` and `runs`, which is not taken). A fuzz run of CiNim starts from the seed corpus of the repository when the cache of the organisation has none, so a repository that moves would lose what the Buildbot found over the weeks. `.ci/corpus-import.lua` puts the backup into the cache:

* **One run for each repository, in the project of the weekly triggers** (the cache belongs to a project: a corpus saved in `fuzz/blobgate` is not seen from `fuzz/weekly`). The launch parameters are `NAME` (the name of the corpus cache, the `NAME` of the weekly trigger), `DIR` (the folder of the repository in the tar), `URL` (a presigned address of the tar, good for an hour and for one object) and `SHA256` (the digest of the tar, which its manifest in the same store gives).
* **The Pod** reads the tar with `wget`, checks the SHA-256 **before** it unpacks anything, unpacks only `<DIR>/corpus`, fails when there is no input in it, and saves the folder as the cache entry `fuzz-<NAME>-corpus-import-<time>`. The key begins with the prefix that `.ci/fuzz.lua` restores (`fuzz-<NAME>-corpus-`, the latest entry), so the next fuzz run of that name in that project starts from it and then saves its own. No token and no secret is in the Pod; the address is a launch parameter and is seen in the run for the hour that it is good for.
* **The Buildbot's backup is only read**: nothing is written to its bucket and its worker volumes stay (`keep: true`) until the first full weekly run on CiNim has passed.

`tests/unit/tcorpusimport.nim` checks the order (read, check the digest, unpack, save), the key and the refusal of a bad address or digest. **Not run:** the import itself on the cluster, and a fuzz run that restores an imported corpus.

