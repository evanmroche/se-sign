#!/bin/bash
# Runs every *_test.sh in the repo. A test passes with exit 0. A test that cannot run here exits 0
# and prints a line that starts with "SKIP:". It works with bash 3.2 (macOS) too.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# No test may reach a real agent.
unset SSH_AUTH_SOCK
log=$(mktemp)
trap 'rm -f "$log"' EXIT
# A shell cannot trap a signal that its caller ignores, as nohup and a background job do. Some tests
# send signals to scripts, so each test starts with the default signals.
default_signals() {
  perl -e '$SIG{$_} = "DEFAULT" for qw(HUP INT QUIT TERM); exec {$ARGV[0]} @ARGV or die "$ARGV[0]: $!\n"' "$@"
}
pass=0 skip=0 failed=
while IFS= read -r -d '' t; do
  [ -f "$t" ] || continue
  echo "=== $t"
  if [ ! -x "$t" ]; then
    echo "not executable"
    failed="$failed $t"
  elif ! default_signals "./$t" >"$log" 2>&1 </dev/null; then
    cat "$log"
    failed="$failed $t"
  elif grep '^SKIP:' "$log"; then
    skip=$((skip + 1))
  else
    tail -n 1 "$log"
    pass=$((pass + 1))
  fi
done < <(git ls-files -z --cached --others --exclude-standard -- '*_test.sh')
echo "shell tests: $pass passed, $skip with skips"
[ -z "$failed" ] || { echo "FAIL:$failed" >&2; exit 1; }
[ $((pass + skip)) -gt 0 ] || { echo "shell-tests.sh: found no tests" >&2; exit 1; }
