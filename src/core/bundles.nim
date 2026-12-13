## The bundle of a script (PIP-001, docs/database.md, section 5.4): the text of a pipeline, kept once for each content in `bundles` and named by its digest; a run refers to it with
## `runs.bundle_digest`. It was a row of the journal of every run (`seq = -1`), copied into each one. The digest is the SHA-256 of the canonical form: the version of the API of the script, the
## digests of its modules and the runtime, and the text.
import std/[json, strutils]
import crunchy
import ../common/clock

proc bundleDigest*(script: string; apiVersion: int; moduleDigests = "[]"; runtimeVersion = ""): string =
  toHex(sha256("cinim-bundle-v1\n" & $apiVersion & "\n" & runtimeVersion & "\n" & moduleDigests & "\n" & script)).toLowerAscii

proc bundleStatement*(digest, script: string; apiVersion: int; now: int64; moduleDigests = "[]"; runtimeVersion = ""): JsonNode =
  ## the statement that puts a bundle in, if it is not there (a second run of the same script writes nothing)
  %*["INSERT OR IGNORE INTO bundles (digest, source, module_digests, runtime_version, api_version, size, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
     digest, script, moduleDigests, runtimeVersion, apiVersion, script.len, now * 1000]
