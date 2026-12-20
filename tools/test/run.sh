#!/bin/bash
# Runs the unit and integration test files in parallel: tools/test/run.sh [-j N] [-u|-i] [file.nim ...]
#   -j N   workers (default 8); every worker has its own scratch rqlite cluster (2 nodes, RAM-backed), so the suites do not meet in one database
#   -u|-i  only the unit tests (and the protocol contract tests, tests/contract) / only the integration tests (default: both)
#   --list print the files that would run, one on a line, and stop (nothing is built or started): `nimble testint` and the pipeline are asked what they select by this (tests/unit/ttestentry.nim)
# The integration tests need a scratch rqlite each: a cluster of two nodes behind an address that hands each connection to the next ready node (below, at CINIM_TEST_RQLITE_NODES). With Docker the
# nodes are containers (cinim-rqlite-N-K, the host's network), made new at every run and removed when it ends (an interrupted run too; a test that was running then goes on until it ends by itself: `timeout` gives it a process
# group of its own). They are LEFT RUNNING when an integration test failed, for a look into the database, or with CINIM_TEST_KEEP_DB=1; the run then says the command that removes them (tests/unit/trunsh.nim).
# CINIM_TEST_NICE=<n> runs the compilers and the tests at that nice value, so that the databases (not niced) answer first on a busy machine.
# CINIM_TEST_FILE_TIMEOUT=<seconds> (default 900) is what a file may take, compiling it included: a file that hangs is killed and reported as failed ("TIMED OUT"), and the run goes on, instead of one
# file holding the pool until the whole run is killed by its own limit (a run of the pipeline once lost two hours to one file, with no word of which).
# Without Docker, or with CINIM_RQLITE_BIN=<path of rqlited>, they are rqlited processes of this script (data in /dev/shm when it has room, else in the temporary directory), stopped when it ends:
# this is how the pipeline of the repository runs the tests in a Pod (.ci/pipeline.lua; tools/image/Dockerfile.test has rqlited).
# CINIM_TEST_DBPROBE=1 measures the databases while the tests run: every second a trivial query and a one-row write to each worker's rqlite, with the load average, into build/test-logs/dbprobe.txt
# (time, worker, query s, write s, load); at the end the percentiles are printed, and the samples above one second (a test waits 8 s for a frame of a hub that waits for a query: tconductorhub).
# The write goes to the table zz_probe of the worker's database. The pipeline sets it.
# CINIM_TEST_ASAN=1 builds every file with AddressSanitizer on the system allocator (-d:useMalloc, a nimcache of its own under build/nimcache-asan, the binary in build/tests-asan) and runs it:
# a use after free or an overflow is a FAIL with the report in the log, and so is a leak (LeakSanitizer; NFR-013): tools/test/lsanreport.nim reads its report, and only two kinds of memory that a
# library keeps for its threads do not fail a file, said with their bytes on its line (tests/unit/tlsanreport.nim). Where LeakSanitizer cannot run (tools/test/check-lsan.sh: no ptrace, as in the
# Pods of the pipeline) the run says at its start and its end that the leaks were NOT LOOKED FOR. It first runs tools/test/check-mmap-rnd.sh and stops with its error
# when an ASan binary would crash at start (vm.mmap_rnd_bits above 28); a start that crashed all the same (`DEADLYSIGNAL`, nothing else) is repeated, up to 3 times, and the output of a test is cut at
# 20 MB (that crash prints for ever). Meant for the files that start threads: .ci/pipeline.lua passes those (parameter ASAN, a schedule trigger makes the nightly run).
# CINIM_TEST_TSAN=1 does the same with ThreadSanitizer (build/nimcache-tsan, build/tests-tsan): a data race with a frame of ours (src/, a test, nimgrpc) is a FAIL with the report in the log; the races
# of the HTTP library (GuildenStern, a known error, CLAUDE.md) and of the runtime are counted on the line of the file and do not fail it (tools/test/tsanreport.nim, tested by tests/unit/ttsanreport.nim).
# With ORC a `ref` that two threads copy shows as a race in nimIncRef/nimDecRef (the count is not atomic), which is the error it is for.
# The results of every file are XML in the JUnit format, build/test-results/<kind>-<name>.xml (and <...>.tsan.xml, the reports of ThreadSanitizer): the module tests/support/xmlresults.nim is put into
# every test with `--import`, and tools/test/testresults.nim reads the files; nothing is decided by a search of the console text, except the two lines of AddressSanitizer, which writes no other form.
# A file fails on its exit code, on a failed test in its XML, and when the XML is not complete (a test that left the process early ends with 0).
# The log of a file that failed is build/test-logs/<name>.log (build/test-logs/failed.txt lists them). Exit code: the number of failed files (capped at 100).
cd "$(dirname "$0")/../.." || exit 2
jobs=8; unit=1; integ=1; listonly=0; files=()
while [ $# -gt 0 ]; do
  case $1 in
    -j) jobs=$2; shift 2;;
    -u) integ=0; shift;;
    -i) unit=0; shift;;
    --list) listonly=1; shift;;
    *) files+=("$1"); shift;;
  esac
done
if [ ${#files[@]} -eq 0 ]; then
  [ $integ = 1 ] && for f in tests/integration/t*.nim; do
    case $f in *tm1skeleton*) continue;; esac     # needs a cluster (CINIM_KUBECTL names it) and kubectl: name it on the command line
    files+=("$f")
  done
  [ $unit = 1 ] && for f in tests/unit/t*.nim tests/contract/t*.nim; do        # the protocol contract tests need nothing but the compiler (and buf, which tproto_compat finds in PATH)
    case $f in *thsperf*) continue;; esac     # the performance test is a benchmark
    files+=("$f")
  done
fi
if [ $listonly = 1 ]; then printf '%s\n' "${files[@]}"; exit 0; fi
mkdir -p build/tests build/test-logs build/test-results
rm -f build/test-results/*.xml
: > build/test-logs/passed.txt; : > build/test-logs/failed.txt
nim c --hints:off --warnings:off -d:release --nimcache:build/nimcache-testresults -o:build/testresults tools/test/testresults.nim >/dev/null 2>&1 || { echo "run.sh: tools/test/testresults.nim does not compile" >&2; exit 2; }
asan=${CINIM_TEST_ASAN:-0}
san=address; sandir=asan
if [ "${CINIM_TEST_TSAN:-0}" = 1 ]; then asan=1; san=thread; sandir=tsan; fi      # the same way of building and running, with the other sanitizer
if [ "$asan" = 1 ]; then
  sh tools/test/check-mmap-rnd.sh || exit 2
  leaks_unchecked=""
  if [ "$san" = address ]; then
    if why=$(sh tools/test/check-lsan.sh 2>&1); then
      export ASAN_OPTIONS=${ASAN_OPTIONS:-detect_leaks=1:halt_on_error=1:malloc_context_size=60}
      # the exit code stays the program's own: with the sanitizer's, a test that failed and also leaked could not be told from one that only leaked. The reports are read from the log.
      export LSAN_OPTIONS=${LSAN_OPTIONS:-exitcode=0}
      nim c --hints:off --warnings:off -d:release --nimcache:build/nimcache-lsanreport -o:build/lsanreport tools/test/lsanreport.nim >/dev/null 2>&1 || { echo "run.sh: tools/test/lsanreport.nim does not compile" >&2; exit 2; }
    else
      leaks_unchecked="LEAKS NOT LOOKED FOR in this run: $why. Where they are: a machine where tools/test/check-lsan.sh says ok (a workstation; a Pod with CAP_SYS_PTRACE)"
      echo "$leaks_unchecked"
      export ASAN_OPTIONS=${ASAN_OPTIONS:-detect_leaks=0:halt_on_error=1}
    fi
  fi
  export TSAN_OPTIONS=${TSAN_OPTIONS:-halt_on_error=0:exitcode=66:history_size=7:second_deadlock_stack=1}
  mkdir -p build/tests-$sandir build/nimcache-$sandir
  # the classifier of the reports of ThreadSanitizer (tools/test/tsanreport.nim): a race of an HTTP library is told and does not fail a file, one with a frame of ours does
  [ "$san" = thread ] && { nim c --hints:off --warnings:off -d:release --nimcache:build/nimcache-tsanreport -o:build/tsanreport tools/test/tsanreport.nim >/dev/null 2>&1 || { echo "run.sh: tools/test/tsanreport.nim does not compile" >&2; exit 2; }; }
fi
export leaks_unchecked
need_db=0; for f in "${files[@]}"; do case $f in tests/integration/*) need_db=1;; esac; done
native=${CINIM_RQLITE_BIN:-}
[ -z "$native" ] && ! command -v docker >/dev/null && native=$(command -v rqlited || true)
# The rqlite of a worker is a cluster of CINIM_TEST_RQLITE_NODES nodes (2, or 3; never one: the owner's rule of 2026-12-09, a single node has no forwarding to a leader, no election and no change of
# leader) behind tools/test/rqproxy.nim, which hands each connection to the next ready node, as the Service of the shard's rqlite does: the tests' calls reach followers and go through the forwarding.
# Ports, from CINIM_TEST_PORT_BASE (24600; tests/unit/trunsh.nim runs this script on another base): the address of worker N is base+N, node K of it listens on base+200+200K+N (HTTP) and
# base+300+200K+N (Raft). All are below 32768 (the kernel's own range starts there; the owner's rule of 2026-11-18).
rqnodes=${CINIM_TEST_RQLITE_NODES:-2}
pbase=${CINIM_TEST_PORT_BASE:-24600}
# the image of the nodes in the Docker way, a version and its digest (Renovate moves both: renovate.json; the same version as RQLITE_VERSION of tools/image/Dockerfile.test, which the pipeline runs)
rqimage=rqlite/rqlite:10.9.1@sha256:44a5a30937f89f0ce2738b644bd1a2c813a57fc667e742f1b7f4b7ba554e62eb
rqpids=()
containers=()          # what this run started in Docker
keepdb=${CINIM_TEST_KEEP_DB:-0}
probe_pid=""
rqdir=""
slotdir=""
if [ $need_db = 1 ]; then
  case $rqnodes in 2|3) ;; *) echo "CINIM_TEST_RQLITE_NODES is $rqnodes: the tests' rqlite is a cluster of 2 or 3 nodes, never one"; exit 2;; esac
  [ "$jobs" -le 100 ] || { echo "at most 100 workers: their ports would meet ($jobs asked for)"; exit 2; }
  [ $((pbase + 300 + 200 * (rqnodes - 1) + jobs - 1)) -lt 32768 ] || { echo "CINIM_TEST_PORT_BASE $pbase: the ports would reach the kernel's own range (32768 and above)"; exit 2; }
fi
node_http() { echo $((pbase + 200 + 200 * $2 + $1)); }       # worker node
node_raft() { echo $((pbase + 300 + 200 * $2 + $1)); }
node_args() {   # worker node datadir: the command line of a node of the cluster of a worker
  local w=$1 k=$2 join="" j
  for ((j = 0; j < rqnodes; j++)); do join="$join${join:+,}127.0.0.1:$(node_raft "$w" $j)"; done
  echo "-node-id n$w-$k -http-addr 127.0.0.1:$(node_http "$w" "$k") -raft-addr 127.0.0.1:$(node_raft "$w" "$k") -bootstrap-expect $rqnodes -join $join -fk -disco-mode= $3"
}
cleanup() {
  local p
  [ -z "$probe_pid" ] || kill "$probe_pid" 2>/dev/null
  for p in "${rqpids[@]}"; do kill "$p" 2>/dev/null; done
  wait
  if [ ${#containers[@]} -gt 0 ]; then
    if [ "$keepdb" = 1 ]; then echo "the databases are left running; remove them with: docker rm -f ${containers[*]}"
    else docker rm -f "${containers[@]}" >/dev/null 2>&1; fi
  fi
  rm -rf "$slotdir" "$rqdir"
}
trap cleanup EXIT
if [ $need_db = 1 ]; then
  [ -n "$native" ] || command -v docker >/dev/null || { echo "docker (or rqlited: CINIM_RQLITE_BIN) is needed for the integration tests"; exit 2; }
  # a port that something already listens on is another database (an rqlite of an earlier run, a scratch container): the tests would talk to ITS data, which has the schema of another day, and fail
  # or pass for no reason of their own (a container left on 24601 did, for weeks)
  for ((i = 0; i < jobs; i++)); do
    ports="$((pbase + i))"
    for ((k = 0; k < rqnodes; k++)); do ports="$ports $(node_http $i $k) $(node_raft $i $k)"; done
    for port in $ports; do
      if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
        echo "port $port is in use: another database (an rqlite of an earlier run, or a scratch container) would be talked to instead of a fresh one; stop it first (docker ps, ss -ltnp)"
        exit 2
      fi
    done
  done
  nim c --hints:off --warnings:off -d:release --nimcache:build/nimcache-rqproxy -o:build/rqproxy tools/test/rqproxy.nim >/dev/null 2>&1 || { echo "run.sh: tools/test/rqproxy.nim does not compile" >&2; exit 2; }
  # RAM (faster, and no fsync to wait for) when /dev/shm has 150 MB for every node (a container has 64 MiB of it by default; a job of the pipeline asks for more with `shm`), else the temporary directory;
  # the log of every node and of every address is here too
  shm=""; [ -d /dev/shm ] && [ "$(df -Pk /dev/shm | awk 'NR==2 {print $4}')" -gt $((jobs * rqnodes * 150000)) ] && shm=/dev/shm
  rqdir=$(mktemp -d "${shm:-${TMPDIR:-/tmp}}/cinim-rqlite.XXXXXX")
  nodepids=(); proxypids=()
  for ((i = 0; i < jobs; i++)); do
    for ((k = 0; k < rqnodes; k++)); do
      if [ -n "$native" ]; then
        # shellcheck disable=SC2046  # the arguments of a node are words
        "$native" $(node_args $i $k "$rqdir/$i-$k") >"$rqdir/$i-$k.log" 2>&1 &
        rqpids+=($!); nodepids+=($!)
      else
        name=cinim-rqlite-$i-$k
        docker rm -f "$name" >/dev/null 2>&1     # always a fresh, empty database: what an earlier run left in it must not matter
        containers+=("$name")                    # before it is started: a run stopped here still removes it
        # the host's network: the nodes find each other at the addresses they give, as the processes do
        # shellcheck disable=SC2046  # the arguments of a node are words
        docker run -d --name "$name" --network host --entrypoint /bin/rqlited --tmpfs /rqlite/file:rw,size=512m,mode=1777 "$rqimage" $(node_args $i $k /rqlite/file/data) >/dev/null || exit 2
      fi
    done
  done
  for ((i = 0; i < jobs; i++)); do
    for ((k = 0; k < rqnodes; k++)); do
      n=0
      until curl -sf "127.0.0.1:$(node_http $i $k)/readyz" >/dev/null; do
        if [ -n "$native" ]; then kill -0 "${nodepids[$((i * rqnodes + k))]}" 2>/dev/null || { echo "rqlited $i-$k did not start:"; cat "$rqdir/$i-$k.log"; exit 2; }; fi
        n=$((n + 1)); [ $n -lt 240 ] || { echo "rqlite node $i-$k is not ready after 120 s"; [ -n "$native" ] && cat "$rqdir/$i-$k.log"; exit 2; }
        sleep 0.5
      done
    done
    nodes_of=""; for ((k = 0; k < rqnodes; k++)); do nodes_of="$nodes_of $(node_http $i $k)"; done
    # shellcheck disable=SC2086  # the ports are words
    build/rqproxy $((pbase + i)) $nodes_of >"build/test-logs/rqproxy-$i.log" 2>&1 &
    rqpids+=($!); proxypids+=($!)
  done
  for ((i = 0; i < jobs; i++)); do
    until curl -sf "127.0.0.1:$((pbase + i))/readyz" >/dev/null; do
      kill -0 "${proxypids[$i]}" 2>/dev/null || { echo "the address of worker $i did not start:"; cat "build/test-logs/rqproxy-$i.log"; exit 2; }
      sleep 0.2
    done
  done
  echo "rqlite: $jobs clusters of $rqnodes nodes ($([ -n "$native" ] && echo "rqlited processes" || echo "containers of $rqimage")), worker N at 127.0.0.1:$((pbase))+N (build/test-logs/rqproxy-N.log says which node was ready when)"
fi
export jobs asan san sandir pbase
# for a test that starts a cluster of its own (tests/support/rqcluster.nim): the same image, the same rqlited, the proxy already built
export CINIM_RQLITE_IMAGE=$rqimage CINIM_RQPROXY_BIN=$PWD/build/rqproxy
[ -z "$native" ] || export CINIM_RQLITE_BIN=$native
if [ $need_db = 1 ] && [ "${CINIM_TEST_DBPROBE:-0}" = 1 ]; then
  : > build/test-logs/dbprobe.txt
  probe() {
    local i base q w
    for ((i = 0; i < jobs; i++)); do
      curl -s -o /dev/null --max-time 30 -XPOST "127.0.0.1:$((pbase + i))/db/execute" -H 'Content-Type: application/json' -d '[["CREATE TABLE IF NOT EXISTS zz_probe (t INTEGER)"]]'
    done
    while :; do
      for ((i = 0; i < jobs; i++)); do
        base="127.0.0.1:$((pbase + i))"
        q=$(LC_ALL=C curl -s -o /dev/null -w '%{time_total}' --max-time 60 "$base/db/query?q=SELECT%201")
        w=$(LC_ALL=C curl -s -o /dev/null -w '%{time_total}' --max-time 60 -XPOST "$base/db/execute" -H 'Content-Type: application/json' -d '[["INSERT INTO zz_probe VALUES (1)"]]')
        echo "$(date +%T) $i $q $w $(cut -d' ' -f1 /proc/loadavg)" >> build/test-logs/dbprobe.txt
      done
      sleep 1
    done
  }
  probe & probe_pid=$!
fi
one() {   # file slot
  f=$1; slot=$2; kind=$(basename "$(dirname "$f")"); name=$(basename "$f" .nim); log=build/test-logs/$kind-$name.log
  mkdir -p build/tests/$kind     # unit and integration files may share a name (tstream): their binaries, their logs and their caches of the compiler must not meet (two compiles into one cache failed at the link, now and then)
  case $f in tests/integration/*) export CINIM_RQLITE_URL=http://127.0.0.1:$((pbase + slot));; *) unset CINIM_RQLITE_URL;; esac
  start=$(date +%s); san_note=""
  res=build/test-results/$kind-$name.xml
  export CINIM_TEST_XML="$PWD/$res"
  inject=--import:$PWD/tests/support/xmlresults.nim
  # ThreadSanitizer of gcc 13 dies now and then with SIGSEGV, in the middle of a test, when the kernel randomizes the addresses with many bits (vm.mmap_rnd_bits 32 here): 6 runs of 24 with the
  # randomization and none of 24 without it (2026-11-17, tests/unit/tjournal). `setarch -R` switches it off for the test when the machine lets it (a container's seccomp profile may not).
  noaslr=""; [ "$san" = thread ] && setarch -R true 2>/dev/null && noaslr="setarch -R"
  limit=${CINIM_TEST_FILE_TIMEOUT:-900}
  if [ "$asan" = 1 ]; then
    mkdir -p build/tests-$sandir/$kind
    bin=build/tests-$sandir/$kind/$name
    attempt=0
    timeout -k 10 "$limit" ${CINIM_TEST_NICE:+nice -n $CINIM_TEST_NICE} nim c --hints:off --warnings:off -p:src "$inject" -d:useMalloc -d:cinimSanitized --debugger:native --passC:-fsanitize=$san \
      --passC:-fno-omit-frame-pointer --passL:-fsanitize=$san --nimcache:build/nimcache-$sandir/$kind-$name --outdir:build/tests-$sandir/$kind "$f" >"$log" 2>&1
    rc=$?
    while [ $rc -eq 0 ]; do
      ( ulimit -f 20000; timeout -k 10 "$limit" ${CINIM_TEST_NICE:+nice -n $CINIM_TEST_NICE} ${noaslr} "$bin" >"$log" 2>&1 )
      rc=$?
      if grep -q DEADLYSIGNAL "$log" && ! grep -q "ERROR: AddressSanitizer" "$log" && [ $attempt -lt 3 ]; then attempt=$((attempt + 1)); : >"$log"; rc=0; continue; fi
      break
    done
    # ThreadSanitizer ends a file with exitcode 66 when it reported anything: the file fails only when a report is of ours, of nimgrpc or of a test (tsanreport exits 1); the rest is said on the line
    if [ "$san" = thread ] && [ $rc -eq 66 ]; then
      if build/tsanreport --xml="build/test-results/$kind-$name.tsan.xml" "$log" >"$log.reports" 2>&1; then rc=0; san_note=$(build/testresults note "build/test-results/$kind-$name.tsan.xml"); else cat "$log.reports" >>"$log"; fi
      rm -f "$log.reports"
    fi
    # LeakSanitizer writes its report into the log and leaves the exit code alone (exitcode=0 above): the classifier says whether anything there fails the file
    if [ "$san" = address ] && grep -qE "ERROR: LeakSanitizer|LeakSanitizer has encountered a fatal error" "$log"; then
      if build/lsanreport --xml="build/test-results/$kind-$name.lsan.xml" "$log" >"$log.reports" 2>&1; then san_note=$(build/testresults note "build/test-results/$kind-$name.lsan.xml")
      else [ $rc -ne 0 ] || rc=1; cat "$log.reports" >>"$log"; fi
      rm -f "$log.reports"
    fi
  else
    timeout -k 10 "$limit" ${CINIM_TEST_NICE:+nice -n $CINIM_TEST_NICE} nim c -r --hints:off --warnings:off -p:src "$inject" --nimcache:"${XDG_CACHE_HOME:-$HOME/.cache}/nim/${kind}_${name}_d" --outdir:build/tests/$kind "$f" >"$log" 2>&1
    rc=$?
  fi
  grep -q "ERROR: AddressSanitizer" "$log" && [ $rc -eq 0 ] && rc=1
  read -r ok bad _ complete < <(build/testresults count "$res")
  if [ $rc -eq 0 ] && [ "$bad" = 0 ] && [ "$complete" = 1 ]; then
    printf 'ok    %-34s %3d tests %4ds%s\n' "$kind/$name" "$ok" $(( $(date +%s) - start )) "${san_note:+  (reports, none of ours: $san_note)}"; rm -f "$log"; echo "$log" >>build/test-logs/passed.txt
  else
    why=""
    [ $rc -ne 0 ] || [ "$complete" = 1 ] || why=" RESULTS NOT COMPLETE"
    [ $rc -ne 124 ] || { why=" TIMED OUT"; echo "TIMED OUT: no answer within ${limit} s, killed" >>"$log"; echo "$name: TIMED OUT after ${limit} s" >&2; }
    printf 'FAIL  %-34s %3d ok, %d failed, exit %d%s [%s-%s]  (%s)\n' "$kind/$name" "$ok" "$bad" $rc "$why" "$(date -d "@$start" +%T 2>/dev/null)" "$(date +%T)" "$log"
    echo "$log" >>build/test-logs/failed.txt
  fi
}
export -f one
# a free slot number for every job: xargs -P gives no slot, so a slot is a lock directory
slotdir=$(mktemp -d)
export slotdir
run() {
  for ((s = 0; s < jobs; s++)); do
    if mkdir "$slotdir/$s" 2>/dev/null; then one "$1" $s; rmdir "$slotdir/$s"; return; fi
  done
  sleep 1; run "$1"
}
export -f run
printf '%s\n' "${files[@]}" | xargs -P "$jobs" -I{} bash -c 'run {}' | tee build/test-logs/summary.txt
if [ -n "$probe_pid" ]; then
  kill "$probe_pid" 2>/dev/null; wait "$probe_pid" 2>/dev/null
  probe_pid=""
  for col in 3 4; do
    awk -v c=$col '{print $c}' build/test-logs/dbprobe.txt | LC_ALL=C sort -n | LC_ALL=C awk -v n="$([ $col = 3 ] && echo query || echo write)" \
      '{a[NR]=$1} END {if (NR) {i95 = int(NR * 0.95); if (i95 < 1) i95 = 1; printf "dbprobe %s: %d samples, p50 %.3f s, p95 %.3f s, max %.3f s\n", n, NR, a[int((NR + 1) / 2)], a[i95], a[NR]}}'
  done
  LC_ALL=C awk '$3 > 1 || $4 > 1 {print "dbprobe slow: " $0 "  (time worker query write load)"}' build/test-logs/dbprobe.txt | head -30
fi
fails=$(wc -l <build/test-logs/failed.txt)
! grep -q "/integration-" build/test-logs/failed.txt || keepdb=1
if [ "$fails" -gt 0 ]; then
  echo "== what failed, from the XML of the results (a file that did not compile has none: see its log)"
  ( shopt -s nullglob; xml=(build/test-results/*.xml); [ ${#xml[@]} -eq 0 ] || build/testresults failures "${xml[@]}" )
fi
[ -z "${leaks_unchecked:-}" ] || echo "$leaks_unchecked"
echo "$(( $(wc -l <build/test-logs/passed.txt) )) files ok, $fails failed"
exit $(( fails > 100 ? 100 : fails ))
