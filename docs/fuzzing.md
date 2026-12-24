# Fuzz runs on CiNim

How-to: put a repository that has the one fuzz entry point on CiNim, so that it is fuzzed for hours with a corpus that grows from run to run. The pipeline is `.ci/fuzz.lua`; it is the same for every repository, and the repository is a launch parameter.

## What a repository needs

A `fuzz.py` in the folder `tools` of the repository, with the contract `python3 -I tools/fuzz.py --seconds N --corpus DIR --crashes DIR --cache DIR --junit FILE` (the owner's rule, one entry point for every runner). It exits 0 only when no target failed and each target ran at least 90 % of its seconds, and it writes the JUnit file itself: **CiNim does not read the JUnit file**, the exit code is the verdict and the file is an artifact for a person. Nothing is changed in the repository for CiNim.

## What a run does

1. The worker image `fuzz-go:<hash of tools/image/Dockerfile.fuzzgo>` (Go of the version in `go.mod` and Python 3) is looked for in the registry and made when it is missing. Looking needs the registry's login, which only a run on a protected ref may use (`REGISTRY_LOGIN`); a run on another ref names an image that exists in `IMAGE`.
2. The repository is checked out into `src` (the mirror of the repository is a cache of the organisation, as for the self-build).
3. The corpus of the last run is restored from the cache `fuzz-<name>-corpus-*` (the latest entry) into `corpus/`.
4. `fuzz.py` of the repository runs with `FUZZ_SECONDS` = the parameter `SECONDS`; its results go to `out/junit.xml` and `out/crashes/<Target>/`. The step does not fail the run by itself (`ignore_failure`).
5. The corpus is saved under a **new key** `fuzz-<name>-corpus-<date>-<commit>-<time>`: a cache key is never replaced (docs/cache.md), and `run.tag` is the same for two runs of one commit on one day.
6. `out/**` is uploaded as the artifacts of the run, also when the fuzzing failed (an artifact is taken after a step that succeeded, so the upload is a step of its own).
7. Only then does the run end `FAILED`, with the code of `fuzz.py` of the repository in its message, when that code was not 0.

No token and no write access to the repository is in the Pod. What a run found is an artifact that a person takes (`GET /api/v1/runs/<id>/artifacts`) and turns into a pull request.

## Start one by hand

The parameters: `REPO` (required, https), `REF` (`main`), `NAME` (the name of the corpus cache, empty: the last part of `REPO`), `SECONDS` (all targets together, 600), `REGISTRY`, `PULL_REGISTRY`, `REGISTRY_INSECURE`, `REGISTRY_LOGIN`, `IMAGE`. The project must allow the profile `build` (`allowed_profiles`) and, for more than a day, `max_step_timeout_seconds`; the step's timeout is `SECONDS` and 1500 more.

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

Not run: a Nim repository (no image with clang 18, LeakSanitizer or AddressSanitizer: a step Pod has no `CAP_SYS_PTRACE`), several repositories side by side on the three nodes, a run of hours, the weekly trigger, a corpus that came from the volume of another runner, the quota with all the repositories (the corpus of one is 0.02 MiB after four runs; the organisation's quota is 5 GiB and its other caches hold about 700 MB).
