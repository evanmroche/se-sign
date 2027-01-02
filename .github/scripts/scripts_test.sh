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
want 0 "1 passed, 0 with skips" "shell-tests.sh runs the first part" "$here/shell-tests.sh" 1/2
want 0 "0 passed, 1 with skips" "shell-tests.sh runs the last part" "$here/shell-tests.sh" 2/2
want 1 "found no tests" "shell-tests.sh refuses a part with no test" "$here/shell-tests.sh" 3/3
for i in 1 2 3 4 5; do cp a_test.sh "c${i}_test.sh"; done
# shellcheck disable=SC2329 # want calls it
union() { for p in 1/3 2/3 3/3; do "$here/shell-tests.sh" $p 2>/dev/null || return; done | sed -n 's/^=== \(.*\)_test.sh .*/\1/p' | sort | tr -d '\n'; }
want 0 abc1c2c3c4c5 "the parts of shell-tests.sh have each test once" union
rm c?_test.sh
for p in 3/2 0/2 1 ''; do want 1 "is not a part" "shell-tests.sh refuses the part '$p'" "$here/shell-tests.sh" "$p"; done
printf '#!/bin/sh\necho "the reason"; exit 3\n' > a_test.sh
want 1 "the reason" "shell-tests.sh prints a failure" "$here/shell-tests.sh"
# Each test waits for the other one, so this works only when they run at the same time.
for t in a b; do
  # shellcheck disable=SC2016
  printf '#!/bin/sh\ntouch %s.ran; i=0\nuntil [ -e a.ran ] && [ -e b.ran ]; do i=$((i + 1)); [ $i -lt 100 ] || exit 1; sleep 0.2; done\necho "%s: one"; sleep 0.2; echo "%s: two"; exit 3\n' $t $t $t > ${t}_test.sh
done
both() {
  local out
  out=$(SHELL_TEST_JOBS=2 "$here/shell-tests.sh" 2>&1) || true
  echo "$out"
  [[ "$out" == *$'a: one\na: two\n'* && "$out" == *$'b: one\nb: two\n'* && "$out" =~ FAIL:\ (a_test.sh\ b|b_test.sh\ a)_test.sh$ ]]
}
want 0 "0 passed" "shell-tests.sh runs two tests at once, and prints each failure in one piece" both
printf '#!/bin/sh\n[ ! -e running ] || exit 1\ntouch running; sleep 1; rm running\n' > a_test.sh
cp a_test.sh b_test.sh
want 0 "2 passed" "SHELL_TEST_JOBS=1 runs one test after the other" env SHELL_TEST_JOBS=1 "$here/shell-tests.sh"
rm b_test.sh
# shellcheck disable=SC2016
printf '#!/bin/sh\nkill -KILL $PPID\n' > a_test.sh
want 1 "only 0 of 1 tests ended" "shell-tests.sh fails when a test gives no result" "$here/shell-tests.sh"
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
  HOME=$home want 0 "FuzzOne (1x)" "fuzz.sh runs the first part" "$here/fuzz.sh" 1x 1/2
  HOME=$home want 1 "FAIL: FuzzOneMore." "fuzz.sh runs the last part" "$here/fuzz.sh" 1x 2/2
  HOME=$home want 1 "only 2 Fuzz tests" "fuzz.sh refuses a part with no test" "$here/fuzz.sh" 1x 3/3
  # Each test is in one part only, also in uneven parts.
  printf 'package m\nimport "testing"\n' > m/m_test.go
  for i in 1 2 3 4 5 6 7; do echo "func Fuzz$i(f *testing.F) { f.Fuzz(func(t *testing.T, b []byte) {}) }" >> m/m_test.go; done
  # shellcheck disable=SC2329 # want calls it
  union() { for p in 1/3 2/3 3/3; do HOME=$home "$here/fuzz.sh" 1x $p || return; done | sed -n 's/^=== .* Fuzz\([0-9]\) .*/\1/p' | tr -d '\n'; }
  want 0 1234567 "the parts of fuzz.sh have each test once" union
  for p in 3/2 0/2 1 ''; do HOME=$home want 1 "is not a part" "fuzz.sh refuses the part '$p'" "$here/fuzz.sh" 1x "$p"; done
fi


repo
ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/key"
ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/other"
signed() { git -c gpg.format=ssh -c user.signingkey="$T/key" commit -q --allow-empty -S -m "$1"; }
echo "owner namespaces=\"git\" $(cat "$T/key.pub")" > allowed_signers
git add . && signed one
want 0 "signed by a key in allowed_signers" "allowed-signers.sh accepts a signed tip" "$here/allowed-signers.sh" --tip
# Git 3.0 makes new repos with SHA-256 and reftable, and does not use a bare repo that it finds by itself.
for d in GIT_DEFAULT_HASH=sha256 GIT_DEFAULT_REF_FORMAT=reftable \
  "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=explicit"; do
  # shellcheck disable=SC2086 # a list of names with values
  want 0 "signed by a key in allowed_signers" "allowed-signers.sh works with ${d%%=*} of Git 3.0" env $d "$here/allowed-signers.sh" --tip
done
# damaged <a line for the header> <date of the committer>: a merged side branch has such a commit.
damaged() {
  local side who="T <t@example.com>" at
  at=$(git rev-parse HEAD)
  side=$({ printf 'tree %s\nparent %s\nauthor %s 1700000000 +0000\ncommitter %s %s +0000\n' \
    "$(git rev-parse 'HEAD^{tree}')" "$at" "$who" "$who" "$2"; [ -z "$1" ] || echo "$1"; printf '\nSide\n'; } |
    git hash-object -t commit -w --stdin --literally)
  git reset -q --hard "$(git commit-tree -p "$at" -p "$side" -m "Merge" 'HEAD^{tree}')"
  signed "A good commit on top"
  want "$3" "$4" "allowed-signers.sh $5" "$here/allowed-signers.sh" --tip
  git reset -q --hard "$at"
}
damaged "" 1700000000 0 "signed by a key" "takes a merge of an unsigned commit"
damaged "gpgsig garbage" 1700000000 1 "git cannot check the signature of" "refuses a merged commit with a broken signature"
damaged "gpgsig $(printf '\033[31m')red" 1700000000 1 "signature '?[31mred" "shows no escape codes of a commit"
git config --global fetch.fsckObjects false
git config --global fetch.fsck.badDateOverflow ignore
damaged "" 99999999999999999999999 1 "cannot copy the history of HEAD" "refuses a merged commit that a relay does not fetch, with any git config"
git config --global --unset fetch.fsckObjects
git config --global --remove-section fetch.fsck 2>/dev/null || git config --global --unset fetch.fsck.badDateOverflow
git clone -q --depth 1 "file://$PWD" ../shallow
want 1 "git fetch --unshallow" "allowed-signers.sh wants the whole history" bash -c 'cd ../shallow && exec "$1"' sh "$here/allowed-signers.sh"
rm -rf ../shallow
signed "Agent Sign release: 1.4.0 clearer cards"
want 0 "1.4.0 clearer cards" "allowed-signers.sh --tip accepts a release with a version" "$here/allowed-signers.sh" --tip
for subject in "clearer cards" "v1.4.0" "1.4.0-rc1"; do
  signed "Agent Sign release: $subject"
  want 1 "the release has no version" "allowed-signers.sh --tip refuses the release '$subject'" "$here/allowed-signers.sh" --tip
done
# main must stay on the line of first parents, or release-verify.sh misses its releases.
signed one
git update-ref refs/remotes/origin/main HEAD
want 0 "" "allowed-signers.sh --tip accepts main itself" "$here/allowed-signers.sh" --tip
git checkout -q -b work HEAD~1
signed "on a branch"
want 1 "git merge --no-ff -S work" "allowed-signers.sh --tip refuses a branch without main, and says what to do" "$here/allowed-signers.sh" --tip
git -c gpg.format=ssh -c user.signingkey="$T/key" merge -q --no-ff -S -m "merge main" main
want 1 "line of first parents" "allowed-signers.sh --tip refuses a branch that merged main" "$here/allowed-signers.sh" --tip
git checkout -q main
git -c gpg.format=ssh -c user.signingkey="$T/key" merge -q --no-ff -S -m "land" work
want 0 "" "allowed-signers.sh --tip accepts main with a merge on top" "$here/allowed-signers.sh" --tip
git update-ref refs/remotes/origin/main HEAD
git checkout -q --detach HEAD~1
want 0 "" "allowed-signers.sh --tip accepts a commit that main has already" "$here/allowed-signers.sh" --tip
git checkout -q main
# A commit brings its own key, and signs itself with it.
want 0 "" "allowed-signers.sh --land accepts a key of main" "$here/allowed-signers.sh" --land
cp allowed_signers "$T/before"
echo "owner namespaces=\"git\" $(cat "$T/other.pub")" >> allowed_signers
git add . && git -c gpg.format=ssh -c user.signingkey="$T/other" commit -q -S -m "my own key"
want 0 "" "allowed-signers.sh --tip alone takes a key that the commit brings" "$here/allowed-signers.sh" --tip
want 1 "no key in the allowed_signers of origin/main" "allowed-signers.sh --land refuses it" "$here/allowed-signers.sh" --land
git reset -q --soft HEAD~1 && signed "the old key brings the new one"
want 0 "" "allowed-signers.sh --land accepts a new key that an old one brings" "$here/allowed-signers.sh" --land
git reset -q --hard HEAD~1
cmp -s allowed_signers "$T/before"
git update-ref -d refs/remotes/origin/main
want 1 "no origin/main" "allowed-signers.sh --land needs origin/main" "$here/allowed-signers.sh" --land
chmod +x allowed_signers && git add . && signed "a mode"
want 1 "must be a plain file with the mode 100644" "allowed-signers.sh --tip refuses another file mode" "$here/allowed-signers.sh" --tip
git reset -q --hard HEAD~1
signed one
git commit -q --allow-empty -m two
want 0 " one" "allowed-signers.sh accepts a signed commit in the history" "$here/allowed-signers.sh"
want 1 "the newest commit has no signature" "allowed-signers.sh --tip refuses an unsigned tip" "$here/allowed-signers.sh" --tip
echo "owner namespaces=\"git\" $(cat "$T/other.pub")" > allowed_signers
want 1 "no commit in the history" "allowed-signers.sh refuses a file without the signing key" "$here/allowed-signers.sh"
echo 'owner namespaces="git" ssh-ed25519 AAAAbroken' > allowed_signers
want 1 "line 1: no key" "allowed-signers.sh refuses a broken line" "$here/allowed-signers.sh"

# What a release installs. The owner runs this before the release commit.
since() { "$here/allowed-signers.sh" --since-release; }
# lacks <text>: the output of --since-release does not have the text.
lacks() { local out; out=$(since 2>&1) && [[ "$out" != *"$1"* ]]; }
as() { git -c gpg.format=ssh -c user.signingkey="$T/$1" commit -q --allow-empty -S -m "$2"; }
repo
echo "owner namespaces=\"git\" $(cat "$T/key.pub")" > allowed_signers
git add . && as key one
git commit -q --allow-empty -m stranger
want 0 "There is no earlier release. Nothing checked these commits:" "--since-release says that there is no release" since
want 0 "  stranger" "--since-release lists all commits without a release" since
as key "Agent Sign release: 1.4.0"
want 0 "It is the first release" "--since-release says that nothing vouches for the first release" since
want 0 $'then and now:\n  none' "--since-release has nothing to list right after a release" since
want 0 "" "--since-release leaves out what is below the last release" lacks stranger
want 0 "" "--since-release is quiet about the same keys" lacks "allowed_signers CHANGED"
as key "signed by the owner"
echo x > new.txt && git add . && git commit -q -m "$(printf 'odd \033[2Ksubject')" --author="$(printf 'Ev\033il <e@example.com>')"
want 0 "Ev?il  $(git log -1 --format=%ad --date=short)  odd ?[2Ksubject" "--since-release lists an unsigned commit and prints no escape codes" since
want 0 "" "--since-release leaves out a commit with the signature" lacks "signed by the owner"
want 0 " new.txt | 1 +" "--since-release lists the changed files" since
want 0 "installs all of this, as root on each relay" "--since-release says what the release does" since
# A stranger adds a key and then makes a release with it.
echo "owner namespaces=\"git\" $(cat "$T/other.pub")" >> allowed_signers
printf 'allowed_signers -diff\n' > .gitattributes
git add . && as other "Agent Sign release: 1.5.0"
want 0 "WARNING: allowed_signers CHANGED" "--since-release says that the keys changed" since
want 0 "  +owner namespaces=\"git\" $(cat "$T/other.pub")" "--since-release shows the new key" since
want 0 "WARNING: this does not count as a release" "--since-release does not take a release with a new key only" since
want 0 "?[2Ksubject" "--since-release still lists what is below such a release" since
as key "Agent Sign release: 1.5.1"
want 0 "" "--since-release starts at the next release of the owner" lacks "?[2Ksubject"
want 0 "" "--since-release calls only one release the first" lacks "It is the first release"
as other "with the new key"
want 0 $'then and now:\n  none' "--since-release takes a key of the last release" since
# The owner deletes a stolen key. What the thief signed before that is in the list.
as other "signed by the thief"
echo "owner namespaces=\"git\" $(cat "$T/key.pub")" > allowed_signers
git add . && as key "revoke"
want 0 "  signed by the thief" "--since-release lists what a deleted key signed" since
# The form in CONTRIBUTING.md: the script of a trusted commit.
from_stdin() { bash -s -- --since-release <"$here/allowed-signers.sh"; }
want 0 "  signed by the thief" "--since-release works from the stdin" from_stdin

want 0 "" "--since-release has no warning when a key of now signed the release" lacks "no key that is in allowed_signers now"
# The thief makes a release with the stolen key, before the owner deletes it.
git reset -q --hard HEAD~1
as other "Agent Sign release: 1.6.0"
echo "owner namespaces=\"git\" $(cat "$T/key.pub")" > allowed_signers
git add . && as key "revoke"
want 0 "WARNING: no key that is in allowed_signers now signed this release" "--since-release warns about a release by a deleted key" since

# A merged branch from before the first release has a release of a stranger.
repo
echo "owner namespaces=\"git\" $(cat "$T/key.pub")" > allowed_signers
git add . && as key one
git checkout -q -b pr
echo "owner namespaces=\"git\" $(cat "$T/other.pub")" > allowed_signers
git add . && as other "Agent Sign release: 0.1"
echo "owner namespaces=\"git\" $(cat "$T/key.pub")" > allowed_signers
git add . && git commit -q -m restore
git checkout -q main && as key "Agent Sign release: 1.0"
real=$(git log -1 --format=%h)
git checkout -q pr && git merge -q -m "merge main" main
git checkout -q main && git merge -q --no-ff -m land pr
want 0 $'The last release:\n  '"$real" "--since-release takes no release of a merged branch" since
want 0 "Agent Sign release: 0.1" "--since-release still lists that release as a commit" since
want 0 "  restore" "--since-release lists the other commits of that branch" since

# The updaters see no keys in a file with another mode, so such a release does not count.
chmod +x allowed_signers && git add . && as key "Agent Sign release: 1.1"
want 0 $'The last release:\n  '"$real" "--since-release takes no release with another file mode" since

# The last job of ci.yml must wait for every other job.
jobs=$(sed -n '/^jobs:/,$s/^  \([a-z0-9-]*\):$/\1/p' "$here/../workflows/ci.yml" | grep -vx check | sort | tr '\n' ' ')
needs=$(sed -n '/^  check:$/,$s/^    needs: \[\(.*\)\]$/\1/p' "$here/../workflows/ci.yml" | tr -d ' ' | tr ',' '\n' | sort | tr '\n' ' ')
want 0 "" "the check job needs every job: $jobs" [ -n "$jobs" -a "$jobs" = "$needs" ]

# The rule of the job "check": which jobs may be absent, and when.
if command -v jq >/dev/null; then
  rule=$(sed -n "/^          jq -e '/,/' \\\\\$/p" "$here/../workflows/ci.yml" | sed -e "1s/^ *jq -e '//" -e "\$s/' \\\\\$//")
  # check <lands> [jq change of a run where every job passed]
  # shellcheck disable=SC2086
  check() {
    jq -n '[$ARGS.positional[] | {key: ., value: {result: "success", outputs: {}}}] | from_entries | '"${2:-.}" --args $jobs |
      jq -e --argjson lands "$1" "$rule"
  }
  skip='with_entries(if .key == "landed" or .key == "changes" then . else .value.result = "skipped" end)'
  ui='."ui-build".result = "skipped" | .ui.result = "skipped"'
  want 0 true "check: a pull request where every job passed" check false '.landed.result = "skipped" | .changes.outputs.ui = "changed"'
  want 0 true "check: a pull request with no change for the UI tests" check false ".landed.result = \"skipped\" | .changes.outputs.ui = \"same\" | $ui"
  want 0 true "check: a landing whose files a run tested" check true ".landed.outputs.tested = \"true\" | $skip"
  want 0 true "check: main, whose commit a run tested" check true ".landed.outputs.tested = \"true\" | .changes.result = \"skipped\" | $skip"
  want 0 true "check: the weekly run" check false '.landed.result = "skipped" | .changes.result = "skipped"'
  want 1 false "check: no UI tests, and no reason" check false ".changes.outputs.ui = \"changed\" | $ui"
  want 1 false "check: no UI tests, and changes failed" check false ".changes.result = \"failure\" | .changes.outputs.ui = \"same\" | $ui"
  want 0 true "check: a pull request with no change for any job" check false ".landed.result = \"skipped\" | .changes.outputs = ([\"go\", \"lint\", \"fuzz\", \"shell\", \"e2e\", \"updater\", \"containers\", \"macos\", \"apps\", \"ui\"] | map({key: ., value: \"same\"}) | from_entries) | $skip"
  want 1 false "check: one job is absent with no reason" check false ".changes.outputs = ([\"go\", \"lint\", \"fuzz\", \"shell\", \"e2e\", \"updater\", \"containers\", \"apps\", \"ui\"] | map({key: ., value: \"same\"}) | from_entries) | $skip"
  want 1 false "check: a job with the same files failed" check false '.changes.outputs.go = "same" | .go.result = "failure"'
  want 1 false "check: another job is absent" check false '.changes.outputs.ui = "same" | .macos.result = "skipped"'
  for j in lint updater fuzz shell; do
    want 1 false "check: $j is absent, and only the other jobs have the same files" check false ".changes.outputs = ({\"go\": \"same\", \"containers\": \"same\", \"$j\": \"changed\"}) | .\"$j\".result = \"skipped\""
    want 1 false "check: a part of $j failed, and the files are the same" check false ".changes.outputs = {\"$j\": \"same\"} | .\"$j\".result = \"failure\""
  done
  want 1 false "check: a landing with no tested run, and no jobs" check true ".landed.outputs.tested = \"false\" | $skip"
  want 1 false "check: a landing with a bad signature" check true ".landed.result = \"failure\" | .landed.outputs.tested = \"true\" | $skip"
  want 1 false "check: a landing without the job landed" check true '.landed.result = "skipped"'
  want 1 false "check: the UI tests failed" check false '.changes.outputs.ui = "same" | .ui.result = "failure"'
  want 1 false "check: a cancelled job" check true '.landed.outputs.tested = "true" | .go.result = "cancelled"'
fi

# Every group of iPhone screens has a place in one part of the job "ui".
# $each: one line for each part. Two parts share a Mac.
each=$(sed -n '/^        screens:/,/^    steps:/p' "$here/../workflows/ci.yml" | sed -nE 's/^ +- "(.*)"$/\1/p' |
  awk '{gsub("-with-", "\n"); print}')
words=$(tr , '\n' <<<"$each")
missing=""
while IFS= read -r group; do
  grep -qxF "$group" <<<"$words" || missing="$missing $group"
done < <(sed -nE 's/^ +([a-z]+\.)[a-z0-9.]+ (iphone|both) .*/\1/p' "$here/../../app/AgentSignCore/Sources/AgentSignCore/Samples/SampleState.swift" | sort -u)
want 0 "" "the job ui has every group of screens, without:$missing" [ -z "$missing" ]
twice=$(sort <<<"$words" | uniq -d | tr '\n' ' ')
want 0 "" "no screens run in two parts of the job ui: $twice" [ -z "$twice" ]
# app/ui/parts.sh runs the tests besides the walk through the screens only for these two.
for tests in rest rooms; do
  want 0 "" "one part of the job ui has the tests \"$tests\"" [ "$(grep -c "^$tests," <<<"$each")" = 1 ]
done
# The states of "motion." are recordings, and a part with no still screen fails.
want 1 "" "no part of the job ui has only recordings" grep -xE '((rest|rooms),)?motion\.' <<<"$each"

# CONTRIBUTING.md waits for the job "check" on these branches, and they have no pull request.
want 0 "" "a push of a release branch starts the CI" \
  grep -qF 'branches: [main, "land-pr-*", release-next]' "$here/../workflows/ci.yml"

# CI builds the app for the App Store unsigned. Only app-store.yml has keys and an upload, in a job that waits for the owner.
want 1 "" "no other workflow uploads the app or has a secret" \
  grep -rnE --exclude=app-store.yml 'altool|build\.sh upload|\.p8|secrets\.' "$here/../workflows"

[ "$fails" = 0 ] || exit 1
echo PASS
