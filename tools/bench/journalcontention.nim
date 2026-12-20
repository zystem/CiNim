## Journal contention (docs/database.md 3 and 12.2, step M9): short runs next to one long journal. The core has one lock for the journal (`journalLock` of core/journaldb.nim), held for the whole call
## to the database, so a run that appends a lot is paid for by every other run. This measures it: the p50, p95 and p99 of the latency of an append of the short runs, alone and with one long
## journal that appends as fast as it can, and (when the core has it) the time the callers waited for the lock.
##
##   nim c -d:ssl -p:src --outdir:build tools/bench/journalcontention.nim
##   build/journalcontention --seconds=20 --short=4 --records=20 --payload=200 --long-payload=2000 --nodes=3 --json=build/journalcontention.json
##
## A cluster of its own (tests/support/rqcluster.nim: Docker, or rqlited with CINIM_RQLITE_BIN) behind tools/test/rqproxy.nim. A short run is what a pipeline of a few steps is: `createRun`, then
## `--records` records (`appendRow`, `--payload` bytes each), then the next run; there are `--short` threads of them. The long journal is one thread that makes one run and appends to it with no pause
## (`--long-payload` bytes each). The scenarios are run one after the other on the same cluster: "short" (no long journal) and "short + long". The same file builds against an older tree (it does
## not use what that tree does not have), so the append path before step M3 can be measured the same way.
import std/[os, strutils, times, atomics, algorithm, monotimes, json, parseopt]
import common/rqlite
import core/[schema, scheduler, journaldb]
import ../../tests/support/rqcluster

const
  maxShort = 16
  maxSamples = 400_000           ## latencies kept for each short thread; a run that makes more stops measuring

type Scenario = object
  name: string
  longJournal: bool

var
  url, profile: string
  recordsPerRun, payloadBytes, longPayloadBytes: int
  stopFlag: Atomic[bool]
  samples: ptr UncheckedArray[int32]           ## microseconds, maxSamples for each short thread
  sampleCount: array[maxShort, int]
  failed: array[maxShort + 1, int]             ## failed calls of each thread (the long one last)
  longAppends: Atomic[int]
  runsMade: Atomic[int]

proc shortLoad(w: int) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(url)
    let co = Core(rqliteUrl: url, profileId: profile, namespace: "cinim-default-ns")
    let payload = repeat('p', payloadBytes)
    var n = 0
    while not stopFlag.load:
      inc n
      var run = ""
      try: run = co.createRun("return " & $w & "." & $n, "t1", profile)
      except CatchableError:
        inc failed[w]
        sleep 50
        continue
      discard runsMade.fetchAdd(1)
      for j in 0 ..< recordsPerRun:
        if stopFlag.load: break
        let t0 = getMonoTime()
        try:
          discard c.appendRow(run, "k" & $j, "bench", payload, "")
          let us = int32((getMonoTime() - t0).inMicroseconds)
          if sampleCount[w] < maxSamples:
            samples[w * maxSamples + sampleCount[w]] = us
            inc sampleCount[w]
        except CatchableError: inc failed[w]

proc longLoad(w: int) {.thread.} =
  defer: GC_fullCollect()
  {.cast(gcsafe).}:
    var c = newRq(url)
    let co = Core(rqliteUrl: url, profileId: profile, namespace: "cinim-default-ns")
    let payload = repeat('L', longPayloadBytes)
    var run = ""
    try: run = co.createRun("return 'long'", "t1", profile)
    except CatchableError: inc failed[maxShort]; return
    var n = 0
    while not stopFlag.load:
      inc n
      try:
        discard c.appendRow(run, "k" & $n, "bench", payload, "")
        discard longAppends.fetchAdd(1)
      except CatchableError: inc failed[maxShort]

proc percentile(sorted: seq[int32]; p: float): float =
  if sorted.len == 0: return 0
  float(sorted[min(sorted.high, int(p / 100 * sorted.len.float))]) / 1000.0         # milliseconds

proc run(sc: Scenario; seconds, shortThreads: int): JsonNode =
  stopFlag.store(false)
  longAppends.store(0)
  runsMade.store(0)
  zeroMem(samples, maxShort * maxSamples * sizeof(int32))
  for i in 0 ..< maxShort: sampleCount[i] = 0
  for i in 0 .. maxShort: failed[i] = 0
  var threads: array[maxShort, Thread[int]]
  var longThread: Thread[int]
  let before = when declared(journalLockStats): journalLockStats() else: (taken: 0, waitMicros: 0, heldMicros: 0)
  let started = epochTime()
  for w in 0 ..< shortThreads: createThread(threads[w], shortLoad, w)
  if sc.longJournal: createThread(longThread, longLoad, 0)
  sleep seconds * 1000
  stopFlag.store(true)
  for w in 0 ..< shortThreads: joinThread(threads[w])
  if sc.longJournal: joinThread(longThread)
  let took = epochTime() - started
  let after = when declared(journalLockStats): journalLockStats() else: (taken: 0, waitMicros: 0, heldMicros: 0)
  var all: seq[int32]
  var failedShort = 0
  for w in 0 ..< shortThreads:
    for i in 0 ..< sampleCount[w]: all.add samples[w * maxSamples + i]
    failedShort += failed[w]
  all.sort()
  let taken = after.taken - before.taken
  result = %*{"scenario": sc.name, "seconds": took, "short_threads": shortThreads, "short_appends": all.len, "short_appends_per_second": all.len.float / took,
              "short_runs": runsMade.load, "short_failed": failedShort,
              "p50_ms": percentile(all, 50), "p95_ms": percentile(all, 95), "p99_ms": percentile(all, 99), "max_ms": percentile(all, 99.999),
              "long_appends": longAppends.load, "long_appends_per_second": longAppends.load.float / took, "long_failed": failed[maxShort],
              "lock_measured": declared(journalLockStats), "lock_taken": taken,
              "lock_wait_ms_per_acquisition": (if taken > 0: (after.waitMicros - before.waitMicros).float / taken.float / 1000.0 else: 0.0),
              "lock_held_ms_per_acquisition": (if taken > 0: (after.heldMicros - before.heldMicros).float / taken.float / 1000.0 else: 0.0),
              "lock_wait_share_of_time": (after.waitMicros - before.waitMicros).float / 1e6 / took}

proc main() =
  var seconds = 20
  var shortThreads = 4
  var nodes = 3
  var jsonFile = ""
  recordsPerRun = 20
  payloadBytes = 200
  longPayloadBytes = 2000
  for kind, key, val in getopt():
    if kind != cmdLongOption: continue
    case key
    of "seconds": seconds = parseInt(val)
    of "short": shortThreads = parseInt(val)
    of "records": recordsPerRun = parseInt(val)
    of "payload": payloadBytes = parseInt(val)
    of "long-payload": longPayloadBytes = parseInt(val)
    of "nodes": nodes = parseInt(val)
    of "json": jsonFile = val
    else: quit "unknown option --" & key
  doAssert shortThreads in 1 .. maxShort, "--short is 1 to " & $maxShort
  let why = available()
  if why.len > 0: quit "no cluster can be started here: " & why
  samples = cast[ptr UncheckedArray[int32]](allocShared0(maxShort * maxSamples * sizeof(int32)))
  let base = 27000 + (getCurrentProcessId() mod 490) * 8
  var cl = startCluster(nodes, base, "jc" & $getCurrentProcessId())
  url = cl.url
  var c0 = newRq(url)
  migrate(c0)
  profile = c0.seedDefaultProfile("cinim-default-ns")
  var report = newJArray()
  for sc in [Scenario(name: "short runs alone", longJournal: false), Scenario(name: "short runs and one long journal", longJournal: true)]:
    let r = run(sc, seconds, shortThreads)
    report.add r
    echo "== ", sc.name, " (", shortThreads, " short threads of ", recordsPerRun, " records of ", payloadBytes, " B", (if sc.longJournal: "; the long journal appends " & $longPayloadBytes & " B each" else: ""), ")"
    echo "   short: ", r["short_appends"].getInt, " appends in ", formatFloat(r["seconds"].getFloat, ffDecimal, 1), " s (", formatFloat(r["short_appends_per_second"].getFloat, ffDecimal, 0), "/s), ",
         r["short_failed"].getInt, " failed; latency p50 ", formatFloat(r["p50_ms"].getFloat, ffDecimal, 2), " ms, p95 ", formatFloat(r["p95_ms"].getFloat, ffDecimal, 2), " ms, p99 ",
         formatFloat(r["p99_ms"].getFloat, ffDecimal, 2), " ms, max ", formatFloat(r["max_ms"].getFloat, ffDecimal, 1), " ms"
    if sc.longJournal: echo "   long: ", r["long_appends"].getInt, " appends (", formatFloat(r["long_appends_per_second"].getFloat, ffDecimal, 0), "/s), ", r["long_failed"].getInt, " failed"
    if r["lock_measured"].getBool:
      echo "   lock: ", r["lock_taken"].getInt, " taken, waited ", formatFloat(r["lock_wait_ms_per_acquisition"].getFloat, ffDecimal, 3), " ms per acquisition (", formatFloat(r["lock_wait_share_of_time"].getFloat * 100, ffDecimal, 0),
           " % of the time summed over callers), held ", formatFloat(r["lock_held_ms_per_acquisition"].getFloat, ffDecimal, 3), " ms each"
    else: echo "   lock: not measured (this tree has no journalLockStats)"
  if jsonFile.len > 0: writeFile(jsonFile, pretty(report))
  cl.close()

main()
