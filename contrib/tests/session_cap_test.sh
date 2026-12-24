#!/bin/bash
# Tests agent-sign-session-cap against a real sshd and real SSH connections. journalctl is a
# stand-in that serves sshd's own log with time stamps and honours --since.
# SLOW=1 also holds a login back for two minutes, as a client can when LoginGraceTime allows it.
# shellcheck disable=SC1091,SC2154  # lib.sh, and the names that it and connect() set
. "$(dirname "$0")/lib.sh"

copy "$contrib/host/agent-sign-session-cap"
# The file shift moves the time stamps of the log, no-log empties it, old.log has lines that come
# before it, and age makes each connection older.
stub journalctl <<J
#!/bin/bash
[ ! -e "$T/journal-fails" ] || { echo "journalctl: stand-in failure" >&2; exit 1; }
[ ! -e "$T/no-log" ] || exit 0
since=0; upto=99999999999; unix=0
while [ \$# -gt 0 ]; do
  case "\$1" in --since) since=\${2#@}; shift ;; --until) upto=\${2#@}; shift ;; short-unix) unix=1 ;; esac
  shift
done
shift=\$(cat "$T/shift" 2>/dev/null || echo 0)
while IFS= read -r l; do
  t=\${l%% *}; t=\$((\${t%.*} + shift))
  [ "\$t" -ge "\$since" ] && [ "\$t" -le "\$upto" ] || continue
  if [ "\$unix" = 1 ]; then printf '%s.000000 %s\n' "\$t" "\${l#* }"; else printf '%s\n' "\${l#*: }"; fi
done < <(cat "$T/old.log" 2>/dev/null; cat "$T/sshd.log")
J
stub ps <<J
#!/bin/bash
a=\$(/bin/ps "\$@") || exit
[[ "\$*" != *etimes* ]] || a=\$((a + \$(cat "$T/age" 2>/dev/null || echo 0)))
echo "\$a"
J
stub ss <<J
#!/bin/bash
[ ! -e "$T/ss-fails" ] || exit 1
real=/usr/bin/ss; [ -x "\$real" ] || real=/usr/sbin/ss
if [ -e "$T/no-pids" ]; then "\$real" "\$@" | sed 's/ users:.*//'; exit; fi
if [ -e "$T/mapped" ]; then "\$real" "\$@" | sed 's/127\.0\.0\.1:/[::ffff:127.0.0.1]:/g'; else "\$real" "\$@"; fi
J
stub curl <<J
#!/bin/bash
[ ! -e "$T/curl-slow" ] || sleep 3
printf '%s\n' "\$*" >>"$T/ntfy.log"
J

[ "${SLOW:-0}" = 0 ] || export GRACE=140
start_sshd
echo "$CA_FP" >"$T/ca.fp"
cat >"$T/cap.conf" <<CFG
SRC=127.0.0.1
RELAY_NAME=build-vm
CA_FP_FILE=$T/ca.fp
USER=$me
PORT=$port
NTFY_URL=http://127.0.0.1:1/t
CFG
cap() { "$T/bin/agent-sign-session-cap" -c "${CONF:-$T/cap.conf}" "$@" 2>&1; }

# connect NAME KEY opens a connection that stays busy. Its pid goes to pid_NAME, and its client
# port to port_NAME.
connect() {
  local name=$1 key=$2 before
  before=$(grep -c ': Accepted ' "$T/sshd.log")
  ssh -F none -p "$port" -o UserKnownHostsFile="$T/known_hosts" -o IdentityAgent=none -o IdentitiesOnly=yes \
    -o BatchMode=yes -i "$key" "$me@127.0.0.1" 'exec sleep 300' >"$T/ssh.$name" 2>&1 &
  printf -v "pid_$name" %s $!
  for _ in {1..50}; do [ "$(grep -c ': Accepted ' "$T/sshd.log")" -gt "$before" ] && break; sleep 0.1; done
  printf -v "port_$name" %s "$(grep ': Accepted ' "$T/sshd.log" | tail -n 1 | sed 's/.* port \([0-9]*\) ssh2.*/\1/')"
}
alive() { sleep 0.3; kill -0 "$1" 2>/dev/null; }
closed() { if alive "$2"; then bad "$1"; else ok "$1"; fi; }
open() { if alive "$2"; then ok "$1"; else bad "$1"; fi; }
drop() { kill "$@" 2>/dev/null; wait "$@" 2>/dev/null; sleep 0.5; }
newkey() { ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/$1"; }
for k in window once once2 many busy; do newkey $k; done

echo "== a certificate window"
cert "$T/window" 8 reqWindow
connect w "$T/window"
until_w=$(grep -o 'req=reqWindow until=[0-9]*' "$T/sshd.log" | tail -n 1 | sed 's/.*=//')
out=$(cap)
has "kept inside its window" "$out" "^keep: 127\.0\.0\.1:$port_w .* until [0-9:]+$"
# An earlier login from the same client port, in the lines that the cap reads. Its window is over.
now=$(date +%s)
grep ': Accepted ' "$T/sshd.log" | tail -n 1 |
  sed -e "s/^[0-9]*/$((now - 60))/" -e 's/req=[^ ]*/req=reqEarlier/' -e "s/until=[0-9]*/until=$((now - 30))/" >"$T/old.log"
has "the earlier line is a login from this port" "$(cat "$T/old.log")" "^$((now - 60))\..* port $port_w ssh2: .*req=reqEarlier until=$((now - 30)) "
has "an earlier login from the same port does not count" "$(cap --dry-run)" "^keep: 127\.0\.0\.1:$port_w .* until $(date -d "@$until_w" +%H:%M)$"
rm "$T/old.log"
sleep 8
out=$(cap --dry-run)
has "--dry-run names it" "$out" "^DRY RUN would end: 127\.0\.0\.1:$port_w "
open "--dry-run ends nothing" "$pid_w"
touch "$T/mapped"
has "a dual-stack listener's peer address counts" "$(cap --dry-run)" "would end: 127\.0\.0\.1:$port_w .*certificate window ended"
rm "$T/mapped"
echo 125 >"$T/shift"
has "a login accepted 125 s after the start keeps its window" "$(cap --dry-run)" "would end: .*certificate window ended"
rm "$T/shift"
out=$(cap); rc=$?
has "ended after its window" "$out" "^ending: 127\.0\.0\.1:$port_w .*certificate window ended"
eq "exit status" "$rc" 0
closed "the connection is gone" "$pid_w"
has "one ntfy message" "$(cat "$T/ntfy.log")" "Ended 1 SSH connection"

echo "== a one-time certificate"
cert "$T/once" 120 reqOnce once
connect a "$T/once"; connect b "$T/once"; connect c "$T/once"
out=$(cap)
has "the first login stays" "$out" "^keep: 127\.0\.0\.1:$port_a .* until "
has "the second ends" "$out" "^ending: 127\.0\.0\.1:$port_b .*one-time certificate used again"
has "the third ends" "$out" "^ending: 127\.0\.0\.1:$port_c .*one-time certificate used again"
open "the first is open" "$pid_a"
closed "the second is gone" "$pid_b"
closed "the third is gone" "$pid_c"
echo 890 >"$T/age"
has "kept before ONCE_MAX" "$(cap --dry-run)" "^keep: 127\.0\.0\.1:$port_a "
echo 901 >"$T/age"
echo -901 >"$T/shift"
has "ended at ONCE_MAX, 900 s by default" "$(cap --dry-run)" "would end: 127\.0\.0\.1:$port_a .*certificate window ended"
{ cat "$T/cap.conf"; echo ONCE_MAX=2000; } >"$T/cap2.conf"
has "ONCE_MAX is a setting" "$(CONF=$T/cap2.conf cap --dry-run)" "^keep: 127\.0\.0\.1:$port_a "
rm "$T/age" "$T/shift"
drop "$pid_a"
connect d "$T/once"
has "a later login ends too when the first has closed" "$(cap)" "ending: 127\.0\.0\.1:$port_d .*used again"
closed "it is gone" "$pid_d"
cert "$T/once2" 120 reqOther once
connect e "$T/once2"
has "another one-time certificate is its own" "$(cap)" "^keep: 127\.0\.0\.1:$port_e "
drop "$pid_e"

echo "== a certificate of the pinned CA with another key ID"
newkey odd
ssh-keygen -q -s "$T/ca" -I "agent-sign other-vm req=reqOdd until=$(($(date +%s) + 600))" -n agent-sign-build-vm -V -60s:+600s "$T/odd.pub"
connect f "$T/odd"
has "kept at first, and says why it is short" "$(cap)" "^keep: 127\.0\.0\.1:$port_f .*cannot read the end time.*0h15m.*RELAY_NAME"
echo 901 >"$T/age"
has "ended at ONCE_MAX, not at MAX_AGE" "$(cap --dry-run)" "would end: 127\.0\.0\.1:$port_f .*no readable end time"
sed "s|^CA_FP_FILE=.*|CA_FP_FILE=$T/other.fp|" "$T/cap.conf" >"$T/cap5.conf"
ssh-keygen -lf "$T/hostkey.pub" | awk '{print $2}' >"$T/other.fp"
has "another CA keeps MAX_AGE" "$(CONF=$T/cap5.conf cap --dry-run)" "^keep: 127\.0\.0\.1:$port_f "
rm "$T/age"
drop "$pid_f"

echo "== many expired connections, and a slow ntfy server"
cert "$T/many" 6 reqMany
for i in 1 2 3 4 5 6 7 8; do connect "m$i" "$T/many"; done
sleep 6
: >"$T/ntfy.log"; touch "$T/curl-slow"
t0=$SECONDS
out=$(cap)
took=$((SECONDS - t0))
rm "$T/curl-slow"
eq "all end in one run" "$(grep -c '^ending: ' <<<"$out")" 8
if [ "$took" -lt 12 ]; then ok "in $took s"; else bad "took $took s"; fi
eq "with one message" "$(grep -c 'Ended 8 SSH' "$T/ntfy.log")" 1
closed "the last one is gone" "$pid_m8"

echo "== missing data is not silent"
cert "$T/busy" 600 reqBusy
connect x "$T/busy"
touch "$T/ss-fails"; out=$(cap); rc=$?; rm "$T/ss-fails"
eq "ss fails: exit status" "$rc" 1
has "ss fails: says so" "$out" "ss failed"
touch "$T/no-pids"; out=$(cap); rc=$?; rm "$T/no-pids"
eq "ss shows no process: exit status" "$rc" 1
has "ss shows no process: says so" "$out" "no process for the connection from 127\.0\.0\.1:$port_x,"
touch "$T/journal-fails"
out=$(cap); rc=$?
eq "journalctl fails: exit status" "$rc" 1
has "journalctl fails: says so" "$out" "journalctl failed"
echo 14701 >"$T/age"
has "journalctl fails: MAX_AGE still applies" "$(cap --dry-run)" "would end: .*cap 4h05m"
rm "$T/journal-fails" "$T/age"
sed "s|^CA_FP_FILE=.*|CA_FP_FILE=$T/none|" "$T/cap.conf" >"$T/cap3.conf"
out=$(CONF=$T/cap3.conf cap); rc=$?
eq "no CA fingerprint: exit status" "$rc" 1
has "no CA fingerprint: says so" "$out" "has no CA fingerprint"
touch "$T/no-log"
export RUNTIME_DIRECTORY=$T/run
: >"$T/ntfy.log"
has "no login line, new connection" "$(cap)" "^keep: .*not logged in yet"
echo 200 >"$T/age"
out=$(cap)
has "no login line: says so" "$out" "^keep: .*no Accepted line found"
cap >/dev/null
eq "no login line: one message for two runs" "$(grep -c 'No Accepted line' "$T/ntfy.log")" 1
rm "$T/no-log" "$T/age"
unset RUNTIME_DIRECTORY
open "nothing ended the good connection" "$pid_x"
drop "$pid_x"

if command -v systemd-socket-activate >/dev/null; then
  echo "== a real dual-stack listener"
  first=$port
  port=$((first + 1))
  sed -e '/^ListenAddress/d' -e "s/^Port .*/Port $port/" -e "s|^PidFile.*|PidFile $T/sshd2.pid|" "$T/sshd_config" >"$T/sshd2_config"
  systemd-socket-activate -l "[::]:$port" "$SSHD" -D -e -f "$T/sshd2_config" 2>&1 |
    while IFS= read -r l; do printf '%s host sshd[1]: %s\n' "$EPOCHREALTIME" "$l" >>"$T/sshd.log"; done &
  sleep 1
  echo "[127.0.0.1]:$port $(cat "$T/hostkey.pub")" >>"$T/known_hosts"
  sed "s/^PORT=.*/PORT=$port/" "$T/cap.conf" >"$T/cap4.conf"
  newkey dual; cert "$T/dual" 3 reqDual
  connect z "$T/dual"
  sleep 3
  has "ends its connections" "$(CONF=$T/cap4.conf cap)" "^ending: 127\.0\.0\.1:$port_z "
  closed "it is gone" "$pid_z"
  [ ! -s "$T/sshd2.pid" ] || kill "$(cat "$T/sshd2.pid")" 2>/dev/null
  port=$first
fi

if [ "${SLOW:-0}" = 1 ]; then
  echo "== a login held back past 120 s"
  ssh-keygen -q -t ed25519 -N pw -C '' -f "$T/slow"
  cert "$T/slow" 130 reqSlow
  printf '#!/bin/sh\nsleep 121.5\necho pw\n' >"$T/askpass"; chmod 0755 "$T/askpass"
  for i in 1 2 3 4; do
    SSH_ASKPASS=$T/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=x ssh -F none -p "$port" \
      -o UserKnownHostsFile="$T/known_hosts" -o IdentityAgent=none -o IdentitiesOnly=yes -i "$T/slow" \
      "$me@127.0.0.1" 'exec sleep 300' >/dev/null 2>&1 &
  done
  sleep 125
  n=$(grep -c 'req=reqSlow' "$T/sshd.log")
  eq "the late logins are accepted" "$n" 4
  sleep 8
  eq "all of them end" "$(cap | grep -c '^ending: .*certificate window ended')" "$n"
fi
finish
