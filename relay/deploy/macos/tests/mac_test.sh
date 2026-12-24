#!/bin/sh
# Tests agent-sign-mac and the macOS relay installer, with stand-ins for launchctl and the other
# macOS tools, in a temporary HOME. It runs on Linux and macOS and changes no real setting.
# SH names the shell that runs the scripts (default sh).
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
for t in git ssh-agent ssh-add ssh-keygen; do
  command -v "$t" >/dev/null 2>&1 || { echo "SKIP: no $t here"; exit 0; }
done
[ "$(id -u)" != 0 ] || { echo "SKIP: the installer refuses to run as root"; exit 0; }
T=$(mktemp -d /tmp/agent-sign.XXXXXX)   # a short path: a socket path has a limit
trap 'kill "${SSH_AGENT_PID:-}" "${AGENT2:-}" 2>/dev/null; rm -rf "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1 PATH="$T/stub:$PATH"
unset GIT_CONFIG_GLOBAL XDG_CONFIG_HOME SSH_AUTH_SOCK SSH_AGENT_PID GIT_CONFIG_COUNT \
  AGENT_SIGN_SOCK AGENT_SIGN_GIT AGENT_SIGN_PREFER AGENT_SIGN_BIN AGENT_SIGN_NAME AGENT_SIGN_PORT
bin=$HOME/.local/bin state=$HOME/.local/state/agent-sign cfg=$HOME/.config/agent-sign
mkdir -p "$bin" "$state/run" "$T/stub" "$T/private/var/run" "$T/private/tmp"

fails=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; printf '%s\n' "$2" | sed 's/^/    /'; fails=$((fails + 1)); }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', want '$3'"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (no: $3)" "$2" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1 (has: $3)" "$2" ;; *) ok "$1" ;; esac; }

stub() { cat >"$T/stub/$1"; chmod 0755 "$T/stub/$1"; }
# launchd: its SSH_AUTH_SOCK is in $T/env, and a loaded job is a file in $T/jobs.
mkdir "$T/jobs"
stub launchctl <<J
#!/bin/sh
echo "\$*" >>"$T/calls"
case "\$1" in
  getenv) cat "$T/env" 2>/dev/null ;;
  setenv) echo "\$3" >"$T/env" ;;
  unsetenv) rm -f "$T/env" ;;
  print) [ -e "$T/jobs/\${2##*/}" ] ;;
  bootout) rm "$T/jobs/\${2##*/}" 2>/dev/null ;;
  bootstrap) j=\${3##*/}; : >"$T/jobs/\${j%.plist}" ;;
esac
J
echo 'echo Darwin' | { echo '#!/bin/sh'; cat; } | stub uname
printf '#!/bin/sh\nexit 0\n' | stub plutil
printf '#!/bin/sh\nexit 0\n' | stub sleep
stub stat <<'J'
#!/bin/sh
# stat -f %u FILE, as on macOS. A path in $T/foreign belongs to another user.
if grep -qxF "$3" "${0%/stub/stat}/foreign" 2>/dev/null; then echo 4242; exit; fi
ls -ldn "$3" | awk '{print $3}'
J
printf '#!/bin/sh\nexit 0\n' >"$bin/agent-sign-git"; chmod 0755 "$bin/agent-sign-git"
eval "$(ssh-agent -a "$state/run/agent.sock")" >/dev/null
unset SSH_AUTH_SOCK
relay=$state/run/agent.sock
# sock PATH makes a socket there. One more ssh-agent is enough: the others are hard links.
AGENT2=$(ssh-agent -a "$T/sock" | sed -n 's/^SSH_AGENT_PID=\([0-9]*\).*/\1/p')
sock() { mkdir -p "$(dirname "$1")"; ln "$T/sock" "$1"; }

sed "s|/private/|$T/private/|g" "$here/agent-sign-mac" >"$T/agent-sign-mac"
mac() { "${SH:-sh}" "$T/agent-sign-mac" "$@" 2>&1; }

echo "== real-sock"
mac real-sock >/dev/null; eq "none: exit status" "$?" 1
sock "$T/private/tmp/com.apple.launchd.AAA/Listeners"
eq "macOS before 26.4" "$(mac real-sock)" "$T/private/tmp/com.apple.launchd.AAA/Listeners"
sock "$T/private/var/run/com.apple.launchd.BBB/Listeners"
eq "macOS 26.4 and later" "$(mac real-sock)" "$T/private/var/run/com.apple.launchd.BBB/Listeners"
rm -rf "$T"/private/*/com.apple* "$T"/private/var/run/com.apple*
mkdir "$T/private/tmp/com.apple.launchd.CCC"; ln -s "$T/sock" "$T/private/tmp/com.apple.launchd.CCC/Listeners"
eq "a link does not count" "$(mac real-sock)" ""
rm -rf "$T/private/tmp/com.apple.launchd.CCC"
sock "$T/elsewhere/Listeners"; ln -s "$T/elsewhere" "$T/private/tmp/com.apple.launchd.CCC"
eq "a linked folder does not count" "$(mac real-sock)" ""
rm "$T/private/tmp/com.apple.launchd.CCC"
s=$T/private/tmp/com.apple.launchd.CCC/Listeners
sock "$s"
echo "${s%/*}" >"$T/foreign"
eq "another user's folder does not count" "$(mac real-sock)" ""
echo "$s" >"$T/foreign"
eq "another user's socket does not count" "$(mac real-sock)" ""
sock "$T/private/tmp/com.apple.launchd.DDD/Listeners"
eq "the search goes on after it" "$(mac real-sock)" "$T/private/tmp/com.apple.launchd.DDD/Listeners"
rm -rf "$T/foreign" "$T"/private/tmp/com.apple*

echo "== off with the route never on"
echo /my/own.sock >"$T/env"
has "says so" "$(mac off)" "Nothing changed"
eq "SSH_AUTH_SOCK stays" "$(cat "$T/env")" /my/own.sock

echo "== on and off"
real=$T/private/tmp/com.apple.launchd.DDD/Listeners
sock "$real"; echo "$real" >"$T/env"
git config --global gpg.ssh.program /opt/op-ssh-sign
out=$(mac on)
eq "launchd names the relay" "$(cat "$T/env")" "$relay"
has "no gpg.format: says that git does not sign through Agent Sign" "$out" "gpg.format is not ssh"
has "status says it too" "$(mac status)" "gpg.format is not ssh"
git config --global gpg.format ssh
hasnt "gpg.format=ssh: no note" "$(mac status)" "gpg.format is not ssh"
mac on >/dev/null
out=$(mac off)
eq "off puts back SSH_AUTH_SOCK" "$(cat "$T/env")" "$real"
eq "off puts back the program" "$(git config --global gpg.ssh.program)" /opt/op-ssh-sign
eq "off removes the route's files" "$(ls "$state")" run

echo "== another agent's socket"
sock "$T/other.sock"; echo "$T/other.sock" >"$T/env"
mac on >/dev/null; mac off >/dev/null
eq "off puts it back" "$(cat "$T/env")" "$T/other.sock"

echo "== a new login while the route is on"
echo "$real" >"$T/env"; mac on >/dev/null
rm -rf "$T/private/tmp/com.apple.launchd.DDD"
real=$T/private/tmp/com.apple.launchd.EEE/Listeners
sock "$real"; echo "$real" >"$T/env"
mac login >/dev/null
eq "login names the relay" "$(cat "$T/env")" "$relay"
git config --global gpg.ssh.program /opt/changed
mac off >/dev/null
eq "off puts back the new socket" "$(cat "$T/env")" "$real"
eq "a program set by hand stays" "$(git config --global gpg.ssh.program)" /opt/changed

echo "== the route and agent-sign-git-setup, in each order"
ssh-keygen -q -t ecdsa -N '' -C iphone-agent-sign-git -f "$T/git"
ssh-keygen -q -t ecdsa -N '' -C yubikey-yk-git -f "$T/yk"
SSH_AUTH_SOCK=$relay ssh-add -q "$T/git" "$T/yk" 2>/dev/null
gitsetup() { AGENT_SIGN_GIT="$bin/agent-sign-git" "${SH:-sh}" "$here/../agent-sign-git-setup" "$@" 2>&1; }
config() { git config --global --list | LC_ALL=C sort; }
start() {   # start [PROGRAM] [PREFER]
  rm -f "$HOME/.gitconfig"
  git config --global gpg.format ssh; git config --global user.signingkey kk
  [ -z "${1-}" ] || git config --global gpg.ssh.program "$1"
  [ -z "${2-}" ] || git config --global agent-sign.prefer "$2"
}
for old in "/opt/op" "/opt/op mine" ""; do
  for order in "on setup off undo" "on setup undo off" "setup on off undo" "setup on undo off" \
    "on setup setup off setup undo" "on setup off on undo off"; do
    # shellcheck disable=SC2086  # one or two words
    start $old; before=$(config)
    for step in $order; do
      case "$step" in on|off) mac "$step" ;; setup) gitsetup ;; undo) gitsetup --undo ;; esac >/dev/null
    done
    eq "$order, from '$old'" "$(config)" "$before"
    eq "$order: no saved file is left" "$(ls "$state")" run
  done
done
start /opt/op
mac on >/dev/null; gitsetup >/dev/null; mac off >/dev/null
eq "off keeps the program that the git setup needs" "$(git config --global gpg.ssh.program)" "$bin/agent-sign-git"
gitsetup --undo >/dev/null
mac on >/dev/null; gitsetup >/dev/null; gitsetup --undo >/dev/null
eq "undo keeps the program that the route needs" "$(git config --global gpg.ssh.program)" "$bin/agent-sign-git"
mac off >/dev/null

echo "== the installer"
rm -rf "$bin" "$state" "$T/env"
# go builds stand-in binaries. GOOD in $T/good says whether the new relay answers.
stub go <<J
#!/bin/sh
[ "\$1" = build ] || exit 0
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && out=\$2; shift; done
v=\$(cat "$T/version")
printf '#!/bin/sh\ncase "\$1" in version) echo %s ;; status) echo "\$3" >"$T/rundir"; [ -e "$T/runs-%s" ] ;; esac\n' "\$v" "\$v" >"\$out/agent-sign"
printf '#!/bin/sh\necho %s\n' "\$v" >"\$out/agent-sign-git"
chmod 0755 "\$out/agent-sign" "\$out/agent-sign-git"
J
install_relay() { "${SH:-sh}" "$here/install.sh" "$@" https://mac.example.ts.net:8443 2>&1; }
(AGENT_SIGN_NAME=My_Mac; export AGENT_SIGN_NAME; install_relay) >/dev/null; eq "a name that the phone refuses: exit status" "$?" 2
echo v1 >"$T/version"
out=$(install_relay); eq "the relay does not start: exit status" "$?" 1
has "says so" "$out" "does not start"
hasnt "prints no next steps" "$out" "Next steps"
: >"$T/runs-v1"
out=$(install_relay); eq "the relay starts: exit status" "$?" 0
has "prints the next steps" "$out" "Next steps"
has "the --env step cannot empty the file" "$out" "agent.env.new && mv"
has "the removal takes the route back first" "$out" "agent-sign-mac off"
eq "asks the relay in its own run folder" "$(cat "$T/rundir")" "$state/run"
echo v2 >"$T/version"
out=$(install_relay); eq "a bad update: exit status" "$?" 1
has "says that the old relay runs" "$out" "old relay runs again"
eq "the old binary is back" "$("$bin/agent-sign" version)" v1
eq "the old wrapper is back" "$("$bin/agent-sign-git")" v1
eq "the job is loaded" "$(ls "$T/jobs")" agent-sign.relay
: >"$T/runs-v2"
install_relay >/dev/null; eq "a good update: exit status" "$?" 0
eq "the new binary" "$("$bin/agent-sign" version)" v2

: >"$cfg/agent.env"; install_relay >/dev/null
has "an empty agent.env is written again" "$(cat "$cfg/agent.env")" "SSH_AUTH_SOCK="
echo "# mine" >"$cfg/agent.env"
has "another agent.env gets a warning" "$(install_relay)" "does not set SSH_AUTH_SOCK"
eq "and stays" "$(cat "$cfg/agent.env")" "# mine"

log=$HOME/Library/Logs/agent-sign.log
awk 'BEGIN { for (i = 0; i < 120000; i++) printf "%049d\n", i }' >"$log"
echo last >>"$log"; ln "$log" "$T/samefile"
install_relay >/dev/null
eq "a log over 5 MB keeps its last 1 MB" "$(($(wc -c <"$log")))" 1000000
eq "with its end" "$(tail -n 1 "$T/samefile")" last

rm "$T/calls"; before=$(cd "$HOME" && find . -type f -exec cksum {} + | sort)
out=$(install_relay --dry-run); eq "--dry-run: exit status" "$?" 0
eq "--dry-run changes no file" "$(cd "$HOME" && find . -type f -exec cksum {} + | sort)" "$before"
hasnt "--dry-run loads nothing" "$(cat "$T/calls")" boot

[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo PASS
