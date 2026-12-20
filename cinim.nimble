# Package

version       = "0.0.1"
author        = "CiNim"
description   = "Self-hosted Kubernetes-only CI/CD platform in Nim (see docs/specification.md)"
license       = "MIT"
srcDir        = "src"

# Dependencies

requires "nim >= 2.0.0"
requires "checksums >= 0.2.1"
# The unreleased master of protobuf_serialization (17 commits after 0.6.2, 2026-08-24), pinned by commit: with Nim 2.4 the macro `import_proto3` of 0.6.2 leaves out some messages of
# `all.proto` (LogChunk, LogBatch, ShimStatus; tests/contract/tproto_v0.nim does not compile), and master does not. Back to a release as soon as one has it (a version after 0.6.2).
requires "https://github.com/status-im/nim-protobuf-serialization#7f0715a033026d20d378161df60c08d78f20306c"
requires "crunchy >= 0.1.11"  # crc32c (DAT-001/logs.proto's LogChunk.crc32c) - no stdlib/checksums CRC32
requires "db_connector >= 0.1.0"  # sqlite state of the job-controller (adoption after a restart, D-33)
requires "zippy >= 0.10.0"  # compression of log blocks (src/shim/logspool.nim)
requires "nimja >= 0.10.0"  # server-side HTML templates of the UI (src/ui/render.nim)
# HTTP layer (D-25). 9.0.1 has our two fixes (the ~200 ms delay of a chunked response, olliNiinivaara/GuildenStern#35, and the delivered-byte
# count under backpressure, #36), which were a local patch on 9.0.0.
requires "guildenstern >= 9.0.2"
# gRPC (nghttp2 + BearSSL) for every channel of the platform: shim, controllers, conductors (docs/shim-grpc.md). It links a static nghttp2 1.61 or later from /opt/nghttp2 (Dockerfile.deps; `-d:nghttp2Prefix=<dir>` for another place).
# 0.9.0 or later: 0.8.0 closed a hole where a TLS peer that does not read took hundreds of MB of memory (GHSA-6p4v-6g7c-g9hv). 0.3.1 and later have `TlsConfig.share` and the atomic count on the configuration, which `clientTls` (src/common/corechannel.nim) needs: without them the soak died with SIGSEGV in BearSSL within minutes.
requires "nimgrpc >= 0.10.0"
# The client of the Kubernetes API (github.com/zystem/nim-kubeclient): the job controller (src/jobcontroller/k8s.nim) and the core (src/core/kubeapi.nim) use it, in place of the C client and of the core's own copy.
# 0.2.0 has `replace`, the log of a Pod, `remove` with a grace period and the `reason` of a Status, which the controller needs; 0.2.1 destroys the TLS context of a client with it and turns
# the IndexDefect of a cut-short answer into a failed call (before it, the platform had a transport of its own for both). 0.3.0 (2026-12-10) speaks TLS with BearSSL (`bearssl_tls`, compiled in: no
# OpenSSL for the Kubernetes API) and has its own HTTP/1.1 transport; it needs the same `bearssl_tls` commit as nimgrpc 0.10.0 and 0.10.1 (one program cannot hold two commits of one package), so the two move together.
requires "kubeclient == 0.3.0"

import std/os

# Tasks

task test, "Run unit tests":
  for f in listFiles("tests/unit"):
    if f.endsWith(".nim") and f.extractFilename.startsWith("t"):
      exec "nim c -r --hints:off --outdir:build/tests " & f

task testcontract, "Run protocol contract tests (need buf and the Python protoc venv for regenerating vectors)":
  exec "tools/proto/nim_flatten.sh build/nimproto"
  exec "nim c -r --hints:off --warnings:off --outdir:build/tests tests/contract/tproto_v0.nim"
  exec "nim c -r --hints:off --warnings:off --outdir:build/tests tests/contract/tproto_compat.nim"

task testint, "Run the integration tests: tools/test/run.sh -i, the entry point of CI too (a scratch rqlite cluster of two nodes for each worker: Docker or CINIM_RQLITE_BIN; the Kubernetes scenario is `nimble testk8s`)":
  exec "tools/test/run.sh -i"

task testk8s, "Run the end-to-end suite in a cluster (needs CINIM_RQLITE_URL and the command in CINIM_KUBECTL that names the cluster; see README)":
  # The end-to-end suite builds and runs core, job-controller and executor-service itself (see the header of
  # tests/integration/tm1skeleton.nim); the job-controller reaches the API server through a `kubectl proxy` that the test starts. The channels (gRPC with mutual TLS; the tests make their own keys, tools/grpc/gen_tls.sh) need a static
  # nghttp2 in /opt/nghttp2 (or -d:nghttp2Prefix); the HTTP layer (GuildenStern, D-25) needs no build-time prefix.
  exec "nim c -r --hints:off --warnings:off --outdir:build/tests tests/integration/tm1skeleton.nim"

task testsan, "Run unit tests under AddressSanitizer/LeakSanitizer (E-004)":
  exec "sh tools/test/check-mmap-rnd.sh"        # fails with the cure when ASan binaries would crash at start (vm.mmap_rnd_bits above 28)
  for f in listFiles("tests/unit"):
    if f.endsWith(".nim") and f.extractFilename.startsWith("t"):
      exec "nim c -r --hints:off --outdir:build/tests-san -d:sanitize " &
           "--passC:-fsanitize=address --passL:-fsanitize=address " &
           "--passC:-fno-omit-frame-pointer " & f
