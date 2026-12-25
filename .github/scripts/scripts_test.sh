#!/bin/bash
# Tests the scripts in this folder in throwaway repos with throwaway keys.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in git ssh-keygen; do
  command -v $tool >/dev/null || { echo "SKIP: no $tool here"; exit 0; }
done
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
unset SSH_AUTH_SOCK
home=$HOME
export HOME=$T GIT_CONFIG_GLOBAL=$T/gitconfig GIT_CONFIG_NOSYSTEM=1
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
fails=0
# want <exit code> <text in the output> <name> <command...>
want() {
  local code=$1 text=$2 name=$3 got=0 out
  shift 3
  out=$("$@" 2>&1) || got=$?
  [ "$got" = 0 ] || got=1
  if [ "$got" = "$code" ] && [[ "$out" == *"$text"* ]]; then echo "ok: $name"; return; fi
  echo "FAIL: $name: exit $got, want $code with '$text'"; echo "$out"; fails=$((fails + 1))
}
repo() { rm -rf "$T/repo"; git init -q "$T/repo"; cd "$T/repo"; }

if command -v shellcheck >/dev/null; then
  repo
  printf '#!/bin/sh\necho ok\n' > good.sh
  want 0 "1 scripts pass" "shellcheck.sh passes a clean script" "$here/shellcheck.sh"
  mkdir 'a dir'
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\necho $1\n' > 'a dir/tool'
  want 1 SC2086 "shellcheck.sh finds a script by its first line" "$here/shellcheck.sh"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env python3\nprint("$1")\n' > 'a dir/tool'
  want 0 "1 scripts pass" "shellcheck.sh leaves other languages alone" "$here/shellcheck.sh"
fi

repo
want 1 "found no tests" "shell-tests.sh fails with no tests" "$here/shell-tests.sh"
printf '#!/bin/sh\necho PASS\n' > a_test.sh
printf '#!/bin/sh\necho "SKIP: not here"\n' > b_test.sh
chmod +x ./*_test.sh
want 0 "1 passed, 1 with skips" "shell-tests.sh counts skips" "$here/shell-tests.sh"
printf '#!/bin/sh\necho "the reason"; exit 3\n' > a_test.sh
want 1 "the reason" "shell-tests.sh prints a failure" "$here/shell-tests.sh"
# The bash of a Mac has no BASHPID, so a child sends each signal to its parent.
# shellcheck disable=SC2016
printf '#!/bin/bash\nfor s in HUP INT TERM; do (trap "exit 7" $s; sh -c "kill -$s \\$PPID"; exit 0); [ $? = 7 ] || { echo "no trap for $s"; exit 1; }; done\n' > a_test.sh
want 0 "1 passed" "shell-tests.sh gives a test its signals back" \
  bash -c 'trap "" HUP INT TERM; exec "$1"' sh "$here/shell-tests.sh"
printf '#!/bin/sh\n' > a_test.sh
chmod -x a_test.sh
want 1 "not executable" "shell-tests.sh refuses a test that it cannot run" "$here/shell-tests.sh"

if command -v go >/dev/null; then
  # Go gets the real HOME. In a new one it downloads modules in the background, also after the test
  # ends. Those files are read-only, so the rm at the end fails.
  repo
  HOME=$home want 1 "found no Fuzz tests" "fuzz.sh fails with no tests" "$here/fuzz.sh" 1x
  mkdir m
  # Each Go takes this old version. For a newer one, Go can download a toolchain.
  printf 'module example.com/m\n\ngo 1.18\n' > m/go.mod
  printf 'package m\nimport "testing"\nfunc FuzzOne(f *testing.F) { f.Fuzz(func(t *testing.T, b []byte) {}) }\nfunc FuzzOneMore(f *testing.F) { f.Fuzz(func(t *testing.T, b []byte) { t.Fatal("found") }) }\n' > m/m_test.go
  HOME=$home want 1 "FAIL: FuzzOneMore." "fuzz.sh runs each test and names the one that fails" "$here/fuzz.sh" 1x
fi

repo
ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/key"
ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/other"
signed() { git -c gpg.format=ssh -c user.signingkey="$T/key" commit -q --allow-empty -S -m "$1"; }
echo "owner namespaces=\"git\" $(cat "$T/key.pub")" > allowed_signers
git add . && signed one
want 0 "signed by a key in allowed_signers" "allowed-signers.sh accepts a signed tip" "$here/allowed-signers.sh" --tip
signed "Agent Sign release: 1.4.0 clearer cards"
want 0 "1.4.0 clearer cards" "allowed-signers.sh --tip accepts a release with a version" "$here/allowed-signers.sh" --tip
for subject in "clearer cards" "v1.4.0" "1.4.0-rc1"; do
  signed "Agent Sign release: $subject"
  want 1 "the release has no version" "allowed-signers.sh --tip refuses the release '$subject'" "$here/allowed-signers.sh" --tip
done
signed one
git commit -q --allow-empty -m two
want 0 " one" "allowed-signers.sh accepts a signed commit in the history" "$here/allowed-signers.sh"
want 1 "the newest commit has no signature" "allowed-signers.sh --tip refuses an unsigned tip" "$here/allowed-signers.sh" --tip
echo "owner namespaces=\"git\" $(cat "$T/other.pub")" > allowed_signers
want 1 "no commit in the history" "allowed-signers.sh refuses a file without the signing key" "$here/allowed-signers.sh"
echo 'owner namespaces="git" ssh-ed25519 AAAAbroken' > allowed_signers
want 1 "line 1: no key" "allowed-signers.sh refuses a broken line" "$here/allowed-signers.sh"

# The last job of ci.yml must wait for every other job.
jobs=$(sed -n '/^jobs:/,$s/^  \([a-z0-9-]*\):$/\1/p' "$here/../workflows/ci.yml" | grep -vx check | sort | tr '\n' ' ')
needs=$(sed -n 's/^    needs: \[\(.*\)\]$/\1/p' "$here/../workflows/ci.yml" | tr -d ' ' | tr ',' '\n' | sort | tr '\n' ' ')
want 0 "" "the check job needs every job: $jobs" [ -n "$jobs" -a "$jobs" = "$needs" ]

# Every group of iPhone screens has a place in one part of the job "ui".
missing=""
parts=$(sed -n '/^        screens:/,/^    steps:/p' "$here/../workflows/ci.yml")
while IFS= read -r group; do
  [[ "$parts" == *"$group"* ]] || missing="$missing $group"
done < <(sed -nE 's/^ +([a-z]+\.)[a-z0-9.]+ (iphone|both) .*/\1/p' "$here/../../app/AgentSignCore/Sources/AgentSignCore/Samples/SampleState.swift" | sort -u)
want 0 "" "the job ui has every group of screens, without:$missing" [ -z "$missing" ]

# CI builds the app for the App Store unsigned, and it never has a key or an upload.
want 1 "" "no workflow uploads the app or has a secret" \
  grep -nE 'altool|build\.sh upload|\.p8|secrets\.' "$here"/../workflows/*.yml

[ "$fails" = 0 ] || exit 1
echo PASS
