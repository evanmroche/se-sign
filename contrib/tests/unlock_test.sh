#!/bin/bash
# Tests agent-sign-unlock, agent-sign-lock, and the host stanza against a real sshd, with the server's
# cap beside them. A stand-in for `agent-sign cert` plays the phone.
# shellcheck disable=SC1091,SC2154  # lib.sh, and the names that it sets
. "$(dirname "$0")/lib.sh"

copy "$contrib/vm/agent-sign-unlock"
copy "$contrib/vm/agent-sign-lock"
sed -i "s|^AGENT_SIGN=.*|AGENT_SIGN=$T/stub/agent-sign|" "$T/bin/agent-sign-unlock"
# No user timer of this machine may start.
stub systemd-run <<J
#!/bin/sh
echo "\$*" >>"$T/timers"
J
printf '#!/bin/sh\nexit 0\n' | stub systemctl
# The phone. DUR is the picked time, WAIT the delay, AFTER text at the end of the key ID.
stub agent-sign <<J
#!/bin/bash
echo asked >>"$T/asked"
while [ \$# -gt 0 ]; do case "\$1" in -in) in=\$2 ;; -out) out=\$2 ;; esac; shift; done
sleep "\${WAIT:-0}"
[ -z "\${DENY:-}" ] || { echo "agent-sign: certificate refused or timed out" >&2; exit 1; }
until=\$((\$(date +%s) + \${DUR:-900}))
ssh-keygen -q -s "$T/ca" -I "agent-sign build-vm req=r\$\$ until=\$until\${AFTER:-}" -n agent-sign-build-vm \
  -V "-60s:+\${DUR:-900}s" -O clear -O permit-pty "\$in"
[ "\$out" = "\${in%.pub}-cert.pub" ]
J

start_sshd
sed -e 's/HostName .*/HostName 127.0.0.1/' -e "s/  User .*/  User $me/" -e "s/  Port .*/  Port $port/" \
  -e "s|/run/user/|$T/run/|" -e "s|GlobalKnownHostsFile .*|GlobalKnownHostsFile $T/known_hosts|" \
  "$contrib/vm/50-agent-sign.conf" >"$T/ssh_config"
# The socket only has to exist: the stand-in does not use it.
ssh-agent -a "$T/agent.sock" >"$T/agent.env"
trap 'SSH_AGENT_PID=$(sed -n "s/^SSH_AGENT_PID=\([0-9]*\).*/\1/p" "$T/agent.env") ssh-agent -k >/dev/null 2>&1; cleanup' EXIT
export AGENT_SIGN_SSH_CONFIG=$T/ssh_config AGENT_SIGN_SOCK=$T/agent.sock AGENT_SIGN_UNLOCK_CONF=$T/none
unset XDG_RUNTIME_DIR
uid=$(id -u)
unlock() { "$T/bin/agent-sign-unlock" 2>&1; }
lock() { "$T/bin/agent-sign-lock" 2>&1; }
asked() { [ ! -e "$T/asked" ] || grep -c asked "$T/asked"; rm -f "$T/asked"; }
masters() { pgrep -f "ssh.*$T/ssh_config|ssh: $T/run" | wc -l; }
logins() { grep -c ': Accepted ' "$T/sshd.log"; }
on_server() { ssh -F "$T/ssh_config" server "$@" 2>&1 </dev/null; }

echo "== the host stanza"
opts=$(ssh -F "$T/ssh_config" -T -G server)
eq "no default key files" "$(grep '^identityfile ' <<<"$opts")" "identityfile none"
has "no prompt" "$opts" "^batchmode yes"
has "no password login" "$opts" "^passwordauthentication no"
has "no keyboard login" "$opts" "^kbdinteractiveauthentication no"

echo "== no folder for the control socket"
out=$(unlock); rc=$?
eq "exit status" "$rc" 1
has "names the fix" "$out" "loginctl enable-linger $me"
eq "the phone was not asked" "$(asked)" ""
mkdir -m 0700 "$T/run/$uid"

echo "== a denial"
out=$(DENY=1 unlock); rc=$?
eq "exit status" "$rc" 1
eq "no connection" "$(logins)" 0
has "with no master, ssh fails without a prompt" "$(on_server true)" "Permission denied"
asked >/dev/null

echo "== a key ID with more text after the end time"
out=$(AFTER=" more" unlock); rc=$?
eq "exit status" "$rc" 1
has "says why" "$out" "the certificate has no usable end time"
eq "no connection" "$(logins)" 0
eq "no master" "$(masters)" 0
eq "the key is gone" "$(find /tmp -maxdepth 1 -name 'agent-sign-unlock.*' -user "$me" | wc -l)" 0
asked >/dev/null

echo "== two unlocks at once"
DUR=28800 WAIT=2 unlock >"$T/one" & a=$!
sleep 0.5
DUR=900 unlock >"$T/two" & b=$!
wait $a; rc1=$?; wait $b; rc2=$?
eq "both succeed" "$rc1 $rc2" "0 0"
has "the first opens the window" "$(cat "$T/one")" "^Unlocked until"
has "the second says so" "$(cat "$T/two")" "^Already unlocked"
eq "the phone was asked once" "$(asked)" 1
eq "one connection" "$(logins)" 1
if flock -n "$T/run/$uid"/*.lock true; then ok "the master does not hold the lock"; else bad "the lock is still held"; fi
eq "the key is gone" "$(find /tmp -maxdepth 1 -name 'agent-sign-unlock.*' -user "$me" | wc -l)" 0
eq "ssh server works" "$(on_server echo hi)" hi
has "lock closes it" "$(lock)" "^Locked"
sleep 0.5
eq "no ssh is left" "$(masters)" 0

echo "== something else opens a master during the approval"
before=$(logins)
rm -f "$T/timers"
ssh-keygen -q -t ed25519 -N '' -C '' -f "$T/other"; cert "$T/other" 60 reqOther
WAIT=3 unlock >"$T/one" & a=$!
for _ in {1..50}; do [ -e "$T/asked" ] && break; sleep 0.1; done
ssh -F "$T/ssh_config" -o ControlMaster=yes -o ControlPersist=60 -i "$T/other" -fN server 2>/dev/null
wait $a; rc=$?
eq "exit status" "$rc" 0
has "says so" "$(cat "$T/one")" "^Something else opened a connection"
eq "the phone was asked" "$(asked)" 1
eq "no second login" "$(($(logins) - before))" 1
if [ -e "$T/timers" ]; then bad "a lock timer started for the other window"; else ok "no lock timer"; fi
has "lock closes the master" "$(lock)" "^Locked"

echo "== one master, many sessions, and the server's cap"
copy "$contrib/host/agent-sign-session-cap"
printf '#!/bin/sh\ncat "%s"\n' "$T/sshd.log" | stub journalctl
echo "$CA_FP" >"$T/ca.fp"
printf '%s\n' SRC=127.0.0.1 RELAY_NAME=build-vm "CA_FP_FILE=$T/ca.fp" "USER=$me" "PORT=$port" >"$T/cap.conf"
before=$(logins)
rm -f "$T/timers"
out=$(DUR=900 unlock); rc=$?
eq "exit status" "$rc" 0
has "says how long" "$out" "^Unlocked until"
has "the timer ends with the certificate" "$(cat "$T/timers")" "--on-active=(900|89[0-9])s"
for i in 1 2 3; do eq "session $i" "$(on_server echo "s$i")" "s$i"; done
(on_server 'sleep 2; echo long' >"$T/long") & c=$!
eq "a session beside another" "$(on_server echo beside)" beside
capout=$("$T/bin/agent-sign-session-cap" -c "$T/cap.conf" 2>&1)
has "the cap keeps the connection" "$capout" "^keep: .* until "
hasnt "the cap ends nothing" "$capout" "^ending"
wait $c
eq "the long session finished" "$(cat "$T/long")" long
eq "all over one connection" "$(($(logins) - before))" 1
lock >/dev/null
finish
