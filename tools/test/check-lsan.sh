#!/bin/sh
# Says whether LeakSanitizer can look for leaks on this machine (NFR-013): exit 0 when a program that leaks is reported, exit 1 with the reason when it is not. It stops the threads of its own process
# with ptrace, which a Pod without CAP_SYS_PTRACE on a node with kernel.yama.ptrace_scope=2 refuses ("LeakSanitizer has encountered a fatal error"). tools/test/run.sh asks before an ASan run and says,
# where it cannot, that the leaks are not looked for. With arguments, they are run as the probe instead of the program built here (the test of this script does that).
d=$(mktemp -d) || exit 1
trap 'rm -rf "$d"' EXIT
if [ $# -eq 0 ]; then
  cc=$(command -v cc || command -v gcc || command -v clang)
  [ -n "$cc" ] || { echo "check-lsan: there is no C compiler to probe with: cannot tell" >&2; exit 1; }
  printf '#include <stdlib.h>\nvoid *volatile p;\nint main(void) { p = malloc(100); p = 0; return 0; }\n' > "$d/p.c"
  "$cc" -fsanitize=address -g -o "$d/p" "$d/p.c" 2>"$d/err" || { echo "check-lsan: a program with -fsanitize=address cannot be built here: $(head -3 "$d/err")" >&2; exit 1; }
  set -- "$d/p"
fi
ASAN_OPTIONS=detect_leaks=1 LSAN_OPTIONS=exitcode=23 "$@" >"$d/out" 2>&1
if grep -q "LeakSanitizer has encountered a fatal error" "$d/out"; then
  echo "check-lsan: LeakSanitizer cannot run here (no ptrace: CAP_SYS_PTRACE, kernel.yama.ptrace_scope)" >&2
  exit 1
fi
if grep -q "ERROR: LeakSanitizer: detected memory leaks" "$d/out"; then
  echo "check-lsan: a leak of a test program is reported: ok"
  exit 0
fi
echo "check-lsan: a program that leaks was not reported; its output:" >&2
head -c 1500 "$d/out" >&2
exit 1
