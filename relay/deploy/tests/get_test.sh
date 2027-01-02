#!/bin/bash
# Tests of get.sh, made from get.sh.in by release-build.sh, with a stand-in for "agent-sign setup".
# It needs no root and no network. PATH has only the tools that get.sh may use, and stand-ins for uname and id.
# The stand-ins and the test functions, which run by name, confuse these checks:
# shellcheck disable=SC2016,SC2317,SC2329
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
[ "$(uname)" = Linux ] || { echo "SKIP: get.sh is for Linux"; exit 0; }
umask 022
top=$(mktemp -d)
trap 'rm -rf "$top"' EXIT
unset AGENT_SIGN_GET_BASE TMPDIR
export T
version=1.5.0 pid=''
bash=$(command -v bash) perl=$(command -v perl)

# --- The release: the same stand-in for both processors, with another name in it.
mkdir "$top/release"
for arch in amd64 arm64; do
  name=agent-sign-$version-linux-$arch
  mkdir "$top/$name"
  printf '#!%s\necho "relay for %s"\n' "$bash" "$arch" >"$top/$name/agent-sign"
  cat >>"$top/$name/agent-sign" <<'RELAY'
printf 'arg <%s>\n' "$@"
if [ -t 0 ]; then echo "a terminal"; read -r line; echo "typed <$line>"; else echo "input <$(cat)>"; fi
if [ -e "$T/wait" ]; then
  [ ! -e "$T/own-trap" ] || trap 'echo stopped; exit 9' INT
  touch "$T/waits"
  while [ -e "$T/own-trap" ]; do sleep 0.05; done
  # The signal must end this process itself. A bash with no trap can miss a SIGINT that comes as its "sleep" ends.
  exec sleep 60
fi
exit "$(cat "$T/code")"
RELAY
  chmod 755 "$top/$name/agent-sign"
  tar -C "$top" -czf "$top/release/$name.tar.gz" "$name"
done
"$root/.github/scripts/release-build.sh" get "$root" "$version" "$top/release" >/dev/null
rendered=$top/release/get.sh

fail() { echo "FAIL: $shell: $test_name: $*" >&2; sed 's/^/    | /' "$T/out" >&2 || true; exit 1; }
has() { grep -qF -- "$1" "$T/out" || fail "the output has no '$1'"; }
hasnt() { ! grep -qF -- "$1" "$T/out" || fail "the output has '$1'"; }
# clean: get.sh left nothing in its folders.
clean() {
  local left
  left=$(find "$T/tmp" "$T/var" -mindepth 1) || fail "cannot look for files"
  [ -z "$left" ] || fail "files are left: $left"
}
untouched() { hasnt "relay for"; clean; }
tool() { printf '#!%s\n%s\n' "$bash" "$2" >"$T/bin/$1.new"; chmod 755 "$T/bin/$1.new"; mv -f "$T/bin/$1.new" "$T/bin/$1"; }

# new: a good server, where root runs get.sh on x86_64. The three fixed paths of get.sh lead below $T.
new() {
  local t
  T=$top/$shell-$test_name
  mkdir -p "$T/bin" "$T/tmp" "$T/var" "$T/systemd"
  for t in cat chmod curl env gzip mktemp rm sed sha256sum sleep tar touch; do ln -s "$(command -v $t)" "$T/bin/$t"; done
  ln -s "$(command -v "$shell")" "$T/bin/sh"
  tool uname 'case $1 in -s) echo Linux ;; -m) echo x86_64 ;; esac'
  tool id 'echo 0'
  echo 0 >"$T/code"
  : >"$T/out"
  sed -e "s,/run/systemd/system,$T/systemd,g" -e "s,:-/tmp},:-$T/tmp},g" -e "s,/var/tmp,$T/var,g" "$rendered" >"$T/get.sh"
  base=file://$top/release
}
# start <arguments>: "curl | sh -s -- <arguments>" in a session of its own, so there is no terminal, and with
# the default signals. The process group is $pid.
start() {
  "$perl" -MPOSIX=setsid -e 'setsid() > 0 or die; $SIG{$_} = "DEFAULT" for qw(HUP INT TERM); exec {$ARGV[0]} @ARGV or die' \
    "$T/bin/env" PATH="$T/bin" ${base:+AGENT_SIGN_GET_BASE="$base"} "$T/bin/sh" -s -- "$@" <"$T/get.sh" >"$T/out" 2>&1 &
  pid=$!
}
# run <exit code> <arguments>
run() {
  local want=$1 got=0
  shift
  start "$@"
  wait "$pid" || got=$?
  [ "$got" = "$want" ] || fail "exit $got, not $want"
}
until_there() {
  local n
  for ((n = 0; n < 200; n++)); do [ ! -e "$1" ] || return 0; sleep 0.05; done
  fail "$1 did not come"
}

test_good() {
  run 0
  has "relay for amd64"
  has "arg <setup>"
  has "input <>"
  clean
}
test_arm() {
  tool uname 'case $1 in -s) echo Linux ;; -m) echo aarch64 ;; esac'
  run 0
  has "relay for arm64"
  clean
}
test_arguments() {
  run 0 --name "build vm" "" "it's \$HOME *" --yes
  has $'arg <setup>\narg <--name>\narg <build vm>\narg <>\narg <it\'s $HOME *>\narg <--yes>'
  [ "$(grep -c '^arg ' "$T/out")" = 6 ] || fail "not 6 arguments"
}
test_exit_code() {
  echo 7 >"$T/code"
  run 7
  has "relay for amd64"
  clean
}
test_the_url() {
  base=''
  tool curl 'printf "%s\n" "$@" >"$T/curl"; exit 22'
  run 1
  has "Cannot download"
  untouched
  grep -qxF "https://github.com/evanmroche/agent-sign/releases/download/v1.5.0/agent-sign-1.5.0-linux-amd64.tar.gz" "$T/curl" || fail "another URL"
}
test_partial_download_of_the_script() {
  local size n
  tool curl 'touch "$T/curl"; exit 1'
  tool mktemp 'touch "$T/curl"; exit 1'
  cp "$T/get.sh" "$T/whole"
  size=$(wc -c <"$T/whole")
  # The end of each line, and each byte of the end.
  for n in $(LC_ALL=C awk '{ n += length($0) + 1; print n - 1; print n }' "$T/whole") $(seq $((size - 90)) $((size - 2))); do
    [ "$n" -lt $((size - 1)) ] || continue
    head -c "$n" "$T/whole" >"$T/get.sh"
    "$bash" -c 'PATH=$T/bin "$T/bin/sh" -s -- --yes <"$T/get.sh"' >"$T/out" 2>&1 || true
    [ ! -e "$T/curl" ] || fail "the first $n of $size bytes do something"
  done
  # The control: the whole script comes that far.
  cp "$T/whole" "$T/get.sh"
  run 1
  [ -e "$T/curl" ] || fail "the whole script does nothing"
}
test_wrong_hash() {
  mkdir "$T/changed"
  cp "$top/release"/*.tar.gz "$T/changed/"
  echo x >>"$T/changed/agent-sign-$version-linux-amd64.tar.gz"
  base=file://$T/changed
  run 1
  has "wrong SHA-256"
  untouched
}
test_hash_of_the_other_processor() {
  mkdir "$T/changed"
  cp "$top/release/agent-sign-$version-linux-arm64.tar.gz" "$T/changed/agent-sign-$version-linux-amd64.tar.gz"
  base=file://$T/changed
  run 1
  has "wrong SHA-256"
  untouched
}
test_sha256sum_that_fails() {
  tool sha256sum 'exit 1'
  run 1
  has "wrong SHA-256"
  untouched
}
test_no_download() {
  base=file://$T/nothing
  run 1
  has "Cannot download file://$T/nothing/agent-sign-$version-linux-amd64.tar.gz"
  untouched
}
test_wrong_processor() {
  tool uname 'case $1 in -s) echo Linux ;; -m) echo armv7l ;; esac'
  run 1
  has "no release for the processor armv7l"
  untouched
}
test_not_linux() {
  tool uname 'echo Darwin'
  run 1
  has "for a Linux server"
  untouched
}
test_not_root() {
  local line='curl -fsSL https://github.com/evanmroche/agent-sign/releases/latest/download/get.sh | sudo sh'
  tool id 'echo 1000'
  run 1
  has "$line"
  hasnt "sh -s"
  untouched
  run 1 --name "it's a vm" --yes
  has "$line -s -- '--name' 'it'\\''s a vm' '--yes'"
  run 1 'a\nb'
  has "'a\\nb'"
}
test_no_systemd() {
  rmdir "$T/systemd"
  run 1
  has "systemd does not run here"
  untouched
}
test_missing_tools() {
  local t
  for t in curl tar gzip sha256sum mktemp; do
    mv "$T/bin/$t" "$T/kept"
    run 1
    has "Missing here: $t."
    case $t in sha256sum | mktemp) has "apt-get install coreutils" ;; *) has "dnf install $t" ;; esac
    untouched
    mv "$T/kept" "$T/bin/$t"
  done
  rm "$T/bin/curl" "$T/bin/tar"
  run 1
  has "Missing here: curl tar."
  has "apt-get install curl tar"
}
# noexec <folder>: no file there gets the right to run, so the kernel gives the same error as for a noexec mount.
noexec() { rm "$T/bin/chmod"; tool chmod "case \"\$2\" in $1/*) ;; *) exec $(command -v chmod) \"\$@\" ;; esac"; }
test_noexec_tmp() {
  noexec "$T/tmp"
  tool curl 'ls() { printf "%s\n" "$T/tmp"/* "$T/var"/*; }; ls >"$T/folders"; exec '"$(command -v curl)"' "$@"'
  run 0
  has "relay for amd64"
  hasnt "denied"
  grep -q "^$T/var/agent-sign\." "$T/folders" || fail "it did not use /var/tmp"
  clean
}
test_noexec_everywhere() {
  noexec "$T"
  run 1
  has "No program can start from $T/tmp or $T/var"
  has "sudo env TMPDIR=/root sh"
  untouched
}
test_no_folder() {
  rmdir "$T/tmp"
  run 0
  has "relay for amd64"
  mkdir "$T/tmp"
  clean
}
test_stop_in_the_download() {
  tool curl 'touch "$T/waits"; exec sleep 60' # see the relay above
  start
  until_there "$T/waits"
  [ -n "$(ls -A "$T/tmp")" ] || fail "no temporary folder"
  kill -INT -- "-$pid"
  local got=0
  wait "$pid" || got=$?
  [ "$got" = 130 ] || fail "exit $got, not 130"
  untouched
}
# stop_setup <exit code> <signal>
stop_setup() {
  local got=0
  touch "$T/wait"
  start
  until_there "$T/waits"
  kill "-$2" -- "-$pid"
  wait "$pid" || got=$?
  [ "$got" = "$1" ] || fail "exit $got, not $1"
  clean
}
test_stop_in_setup() { stop_setup 130 INT; }
test_hangup_in_setup() { stop_setup 129 HUP; }
test_setup_handles_ctrl_c() {
  touch "$T/own-trap"
  stop_setup 9 INT
  has stopped
}
test_terminal() {
  command -v script >/dev/null || { echo "SKIP: no script here, so no test with a terminal"; return 0; }
  # The script comes through a pipe, and a person types in the terminal.
  printf 'hello\n' | base=$base script -qec \
    'cat "$T/get.sh" | PATH="$T/bin" AGENT_SIGN_GET_BASE="$base" "$T/bin/sh" -s -- --yes' /dev/null >"$T/out" 2>&1 || fail "exit $?"
  has "arg <--yes>"
  has "a terminal"
  has "typed <hello>"
  clean
}

tests=$(declare -F | sed -n 's/^declare -f \(test_.*\)/\1/p')
n=0
for shell in dash bash; do
  command -v $shell >/dev/null || { echo "SKIP: no $shell here"; continue; }
  for test_name in $tests; do
    new
    "$test_name"
    n=$((n + 1))
  done
done
echo "PASS: $n tests of get.sh"
