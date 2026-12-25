# shellcheck shell=bash disable=SC2034  # the tests use what this file sets
# Shared by the tests in this folder. Source it. It starts a private sshd on a free loopback port
# with throwaway keys, and makes copies of the contrib scripts that find test stand-ins first.
# Everything is in $T, which goes at exit. No root and no network are needed: without root, sshd
# lets only the user who started it log in, and that is enough.
set -u
umask 022
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
contrib=$(cd "$here/.." && pwd)

skip() { echo "SKIP: $*"; exit 0; }
SSHD=$(PATH=$PATH:/usr/sbin command -v sshd) || skip "no sshd here"
for tool in ss ssh ssh-keygen ps flock; do
  PATH=$PATH:/usr/sbin command -v "$tool" >/dev/null || skip "no $tool here"
done

T=$(mktemp -d)
me=$(id -un)
unset SSH_AUTH_SOCK
fails=0
cleanup() {
  # shellcheck disable=SC2046
  kill $(jobs -p) 2>/dev/null
  [ ! -s "$T/sshd.pid" ] || kill "$(cat "$T/sshd.pid" 2>/dev/null)" 2>/dev/null
  pkill -f "$T/" 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT

ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; [ $# -lt 2 ] || printf '%s\n' "$2" | sed 's/^/    /'; fails=$((fails + 1)); }
# has NAME TEXT PATTERN and hasnt NAME TEXT PATTERN check TEXT with an extended regex.
has() { if grep -qE -- "$3" <<<"$2"; then ok "$1"; else bad "$1 (no match for: $3)" "$2"; fi; }
hasnt() { if grep -qE -- "$3" <<<"$2"; then bad "$1 (matches: $3)" "$2"; else ok "$1"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: '$2', want '$3'"; fi; }
finish() { [ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }; echo "PASS"; exit 0; }

# stub NAME writes stdin as the stand-in program NAME.
mkdir -p "$T/stub" "$T/bin" "$T/run"
chmod 0700 "$T/run"
stub() { cat >"$T/stub/$1"; chmod 0755 "$T/stub/$1"; }
# copy SCRIPT puts a copy into $T/bin that looks for programs in $T/stub first.
copy() { sed "s|^PATH=/usr/sbin|PATH=$T/stub:/usr/sbin|" "$1" >"$T/bin/$(basename "$1")"; chmod 0755 "$T/bin/$(basename "$1")"; }

ssh-keygen -q -t ed25519 -N '' -f "$T/hostkey"
ssh-keygen -q -t ecdsa -N '' -f "$T/ca"
CA_FP=$(ssh-keygen -lf "$T/ca.pub" | awk '{print $2}')
printf 'cert-authority,principals="agent-sign-build-vm" %s\n' "$(cat "$T/ca.pub")" >"$T/authorized_keys"

# start_sshd starts sshd and sets $port. Its log goes to $T/sshd.log as journalctl -o short-unix
# prints it.
start_sshd() {
  [ "$(id -u)" != 0 ] || mkdir -p /run/sshd
  : >"$T/sshd.log"
  for _ in 1 2 3 4 5; do
    port=$((20000 + RANDOM % 20000))
    cat >"$T/sshd_config" <<CFG
ListenAddress 127.0.0.1
Port $port
HostKey $T/hostkey
PidFile $T/sshd.pid
AuthorizedKeysFile $T/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
MaxStartups 100
LoginGraceTime ${GRACE:-120}
LogLevel INFO
CFG
    "$SSHD" -D -e -f "$T/sshd_config" 2>&1 | while IFS= read -r l; do
      printf '%s host sshd[1]: %s\n' "$EPOCHREALTIME" "$l" >>"$T/sshd.log"
    done &
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      grep -q 'Server listening' "$T/sshd.log" && break 2
      sleep 0.2
    done
  done
  grep -q 'Server listening' "$T/sshd.log" || { cat "$T/sshd.log"; skip "sshd does not start here"; }
  echo "[127.0.0.1]:$port $(cat "$T/hostkey.pub")" >"$T/known_hosts"
}

# cert KEY SECONDS REQ [once] certifies KEY.pub as the phone does.
cert() {
  local until=$(($(date +%s) + $2))
  ssh-keygen -q -s "$T/ca" -I "agent-sign build-vm req=$3 until=$until${4:+ $4}" -n agent-sign-build-vm \
    -V "-60s:+$2s" -z 7 -O clear -O permit-pty "$1.pub"
}
