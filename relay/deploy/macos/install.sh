#!/bin/sh
# Installs or updates the Agent Sign relay on a Mac, as a LaunchAgent that runs as you. Do not use sudo.
#   install.sh [--dry-run] [--from DIR] <phone URL>
#   install.sh https://my-mac.example-tailnet.ts.net:8443
#   install.sh --update --from DIR
# DIR is a folder from build.sh: GOOS=darwin relay/deploy/build.sh DIR. Its SHA256SUMS is checked.
# Without --from it builds that folder from this checkout (needs Go).
# It never overwrites an existing config.json, agent.env, or the relay's state.
# When the new relay does not answer, it puts back the files of the last install.
# --update replaces only the files of the relay that is installed, and asks nothing. The desk's
# updater uses it. The last line of stderr is the reason of a failure. Exit codes:
#   0  the new relay runs            5  DIR is not a good build. Nothing changed.
#   2  wrong arguments               6  the relay has pending requests. Nothing changed.
#   3  no relay of yours runs here   7  the new relay did not work. The old one runs again.
#   4  root installed the relay      8  the new relay did not work, and the old one does not run.
#   1  another failure
# After HUP, INT, or TERM it first puts back the old relay, and then the exit code is 1, 7, or 8.
# Environment: AGENT_SIGN_BIN (default ~/.local/bin), AGENT_SIGN_NAME (default mac),
# AGENT_SIGN_PORT (local relay port, default 7443),
# AGENT_SIGN_INSTALL_IDLE_WAIT (how long --update waits for pending requests, default 120 seconds).
set -eu

dry=0 from="" update=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --update) update=1; shift ;;
    --from) [ $# -ge 2 ] || { echo "--from needs a folder" >&2; exit 2; }; from=$2; shift 2 ;;
    -h|--help) sed -n 2,24p "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown flag $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
if [ "$update" = 1 ]; then
  [ $# = 0 ] && [ -n "$from" ] && [ "$dry" = 0 ] || { echo "usage: install.sh --update --from DIR" >&2; exit 2; }
else
  [ $# = 1 ] || { sed -n 3,4p "$0" >&2; exit 2; }
  url=$1
  case "$url" in
    https://*) ;;
    *) echo "the phone URL must start with https://" >&2; exit 2 ;;
  esac
fi
[ "$(id -u)" != 0 ] || { echo "run as yourself, not root" >&2; exit 1; }
[ "$(uname -s)" = Darwin ] || [ "$dry" = 1 ] || { echo "this script is for macOS" >&2; exit 1; }

here=$(cd "$(dirname "$0")" && pwd)
bin=${AGENT_SIGN_BIN:-$HOME/.local/bin}
name=${AGENT_SIGN_NAME:-mac}
port=${AGENT_SIGN_PORT:-7443}
cfgdir=$HOME/.config/agent-sign
state=$HOME/.local/state/agent-sign
# Where root puts a relay for every user.
daemons=/Library/LaunchDaemons
label=agent-sign.relay
plist=$HOME/Library/LaunchAgents/$label.plist
domain=gui/$(id -u)
log=$HOME/Library/Logs/agent-sign.log
previous=$state/previous
# It exists while the installed files can be a mix. Then $previous holds the good ones.
mark=$state/installing
files="agent-sign agent-sign-git agent-sign-git-setup agent-sign-mac"

# run prints the command in a dry run, and runs it otherwise.
run() {
  if [ "$dry" = 1 ]; then echo "+ $*"; else "$@"; fi
}
# put writes stdin to a file with a mode, or names the file in a dry run.
put() {
  if [ "$dry" = 1 ]; then echo "+ write $1 (mode $2):"; sed 's/^/    /'; return; fi
  tmp=$(mktemp "$1.XXXXXX") && cat > "$tmp" && chmod "$2" "$tmp" && mv -f "$tmp" "$1"
}

# The phone takes only such a name from a pairing link. An existing config.json keeps its name.
if [ "$update" = 0 ] && [ ! -e "$cfgdir/config.json" ] && ! printf '%s\n' "$name" | LC_ALL=C grep -Eqx '[a-z0-9-]{1,32}'; then
  echo "AGENT_SIGN_NAME must be 1 to 32 of a-z, 0-9, and -, not '$name'" >&2
  exit 2
fi

# keep_previous copies the installed files, for a rollback. put_previous puts them back.
keep_previous() {
  # An earlier run stopped in the middle: put back its good files first.
  if [ -e "$mark" ] && [ -d "$previous" ]; then put_previous || return 1; fi
  rm -rf "$mark" "$previous" "$previous.new"
  [ -x "$bin/agent-sign" ] && [ -e "$plist" ] || return 0
  mkdir -p "$previous.new" && chmod 0700 "$state" "$previous.new" || return 1
  for f in $files; do
    [ ! -e "$bin/$f" ] || cp -p "$bin/$f" "$previous.new/" || return 1
  done
  cp -p "$plist" "$previous.new/" && mv "$previous.new" "$previous"
}
put_previous() {
  for f in $files; do
    [ ! -e "$previous/$f" ] || put_file "$previous/$f" "$bin/$f" 0755 || return 1
  done
  put_file "$previous/$label.plist" "$plist" 0644
}
# put_file replaces a file in one rename, so a relay that runs keeps its old file.
put_file() { install -m "$3" "$1" "$2.new" && mv -f "$2.new" "$2"; }

# check_build DIR: true when DIR holds a full build with good checksums.
check_build() {
  [ -f "$1/SHA256SUMS" ] || { echo "no SHA256SUMS in $1. Build it: GOOS=darwin relay/deploy/build.sh $1" >&2; return 1; }
  for f in $files "$label.plist"; do
    grep -q "^[0-9a-f]\{64\} [ *]$f\$" "$1/SHA256SUMS" || { echo "$1/SHA256SUMS does not list $f" >&2; return 1; }
  done
  (cd "$1" && shasum -a 256 -c SHA256SUMS >/dev/null) || { echo "a file in $1 does not match SHA256SUMS" >&2; return 1; }
}
# prepare_new writes the files of the build in $from next to the installed ones, as *.new.
prepare_new() {
  for f in $files; do install -m 0755 "$from/$f" "$bin/$f.new" || return 1; done
  sed -e "s|@BIN@|$bin|g" -e "s|@HOME@|$HOME|g" "$from/$label.plist" > "$plist.new" &&
    chmod 0644 "$plist.new" && plutil -lint "$plist.new" >/dev/null
}
clean_new() {
  for f in $files; do rm -f "$bin/$f.new"; done
  rm -f "$plist.new"
}
# replace stops the relay, puts in the prepared files, and starts the new relay. True when it runs.
replace() {
  if [ -d "$previous" ]; then : > "$mark" || return 1; fi
  stop_relay
  for f in $files; do mv -f "$bin/$f.new" "$bin/$f" || return 1; done
  mv -f "$plist.new" "$plist" && start && answers
}

stop_relay() {
  if launchctl print "$domain/$label" >/dev/null 2>&1; then
    run launchctl bootout "$domain/$label" || true
  fi
}
# start loads the LaunchAgent, after stop_relay.
start() {
  # bootout returns before the old copy is gone, and a bootstrap in that gap fails.
  if [ "$dry" = 0 ]; then
    for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "$domain/$label" >/dev/null 2>&1 || break; sleep 0.5; done
    trim_log
  fi
  run launchctl bootstrap "$domain" "$plist" || { sleep 2; run launchctl bootstrap "$domain" "$plist"; }
}
# answers waits up to 15 s until the relay answers on its control socket, and answers again 2 s
# later. launchd starts a relay that stops again and again, so one answer is not enough.
answers() {
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if "$bin/agent-sign" status -run "$state/run" >/dev/null 2>&1; then
      sleep 2
      if "$bin/agent-sign" status -run "$state/run" >/dev/null 2>&1; then return 0; fi
    fi
    sleep 1
  done
  return 1
}
# trim_log keeps the end of a log over 5 MB. The relay is stopped here. The file stays the same
# one, because launchd can hold it open.
trim_log() {
  [ -f "$log" ] && [ "$(wc -c < "$log")" -gt 5000000 ] || return 0
  tail -c 1000000 "$log" > "$log.tail" && cat "$log.tail" > "$log"
  rm -f "$log.tail"
}

# go_back puts back the files of the last install, and starts that relay. True when it runs.
go_back() {
  echo "Putting back the files of the last install." >&2
  put_previous || return 1
  stop_relay
  start || return 1
  rm -f "$mark"
  answers
}

# --- The update for the desk.
if [ "$update" = 1 ]; then
  stop() { code=$1; shift; echo "$*" >&2; exit "$code"; }
  if [ ! -e "$plist" ]; then
    [ ! -e "$daemons/$label.plist" ] || stop 4 "root installed the relay on this Mac. Update it by hand"
    stop 3 "there is no relay of yours on this Mac"
  fi
  # The LaunchAgent names the folder of the installed relay.
  bin=$(sed -n 's|^[[:space:]]*<string>\(/.*\)/agent-sign</string>.*|\1|p' "$plist" | head -n 1)
  [ -n "$bin" ] && [ -x "$bin/agent-sign" ] || stop 3 "$plist names no relay"
  [ -w "$bin" ] && [ -w "$bin/agent-sign" ] || stop 4 "you cannot write $bin/agent-sign. Update the relay by hand"
  # wait_idle waits until no request is pending, because a restart fails them.
  wait_idle() {
    waited=0
    while n=$("$bin/agent-sign" status -run "$state/run" 2>/dev/null | sed -n '1s/^pending \([0-9][0-9]*\)$/\1/p') && [ "${n:-0}" != 0 ]; do
      if [ "$waited" -ge "${AGENT_SIGN_INSTALL_IDLE_WAIT:-120}" ]; then
        clean_new
        stop 6 "the relay has $n pending requests. Nothing changed"
      fi
      sleep 2
      waited=$((waited + 2))
    done
  }
  old_again() {
    clean_new
    go_back || stop 8 "$1, and the old one does not run. Look at $log"
    stop 7 "$1. The old one runs again"
  }
  # The desk or a logout can stop this script. Do not leave the Mac with no relay. The reader of the
  # output can be gone then too, so PIPE must not end the script.
  # shellcheck disable=SC2329 # the trap calls it
  stopped() {
    trap '' HUP INT TERM
    [ ! -e "$mark" ] || old_again "a signal stopped the update"
    clean_new
    stop 1 "a signal stopped the update. Nothing changed"
  }
  trap stopped HUP INT TERM
  trap '' PIPE

  if [ -e "$mark" ] && [ -d "$previous" ]; then
    # An update stopped in the middle, and possibly no relay runs. First start the old one again.
    wait_idle
    if ! go_back; then check_build "$from" || stop 8 "the build is not complete, and the old relay does not run. Look at $log"; fi
  else
    launchctl print "$domain/$label" >/dev/null 2>&1 || stop 3 "the relay is not loaded. Start it: launchctl bootstrap $domain $plist"
  fi
  from=$(cd "$from" 2>/dev/null && pwd) || stop 5 "there is no folder with a build"
  check_build "$from" || stop 5 "the build is not complete. Nothing changed"
  # The slow work comes before the last look at the pending requests.
  if ! keep_previous || ! prepare_new; then
    clean_new
    stop 1 "could not write the files. Nothing changed"
  fi
  wait_idle
  if replace; then
    trap '' HUP INT TERM
    rm -f "$mark"
    echo "The relay runs: $("$bin/agent-sign" version)"
    exit 0
  fi
  tail -n 10 "$log" >&2 || true
  old_again "the new relay did not work"
fi

# 1. The files. $build is the folder that this run builds.
if [ -z "$from" ]; then
  if [ "$dry" = 1 ]; then
    from="<build>"
    echo "+ GOOS=darwin AGENT_SIGN_GO=local $here/../build.sh $from"
  else
    # go.mod names the oldest Go with the security fixes that the relay needs.
    (cd "$here/../.." && GOTOOLCHAIN=local go list -m >/dev/null) || { echo "Go is missing or too old. Run: brew upgrade go" >&2; exit 1; }
    build=$(mktemp -d)
    trap 'rm -rf "$build"' EXIT
    GOOS=darwin AGENT_SIGN_GO=local AGENT_SIGN_ALLOW_DIRTY=1 "$here/../build.sh" "$build/relay"
    from=$build/relay
  fi
elif [ "$dry" = 0 ]; then
  from=$(cd "$from" && pwd)
fi
if [ "$dry" = 1 ]; then
  echo "+ (cd $from && shasum -a 256 -c SHA256SUMS)"
  echo "+ keep the installed files in $previous"
else
  check_build "$from"
  keep_previous
fi

# 2. The folders. The relay makes relay.key and pairing.json in $state on its first start.
run mkdir -p "$bin" "$cfgdir" "$state" "$HOME/Library/Logs" "$HOME/Library/LaunchAgents"
run chmod 0700 "$cfgdir" "$state"

# 3. The config, only if there is none. The APNs block is added when apns.p8 is in place.
if [ -e "$cfgdir/config.json" ]; then
  echo "kept $cfgdir/config.json"
  if ! grep -q '"local_url"' "$cfgdir/config.json"; then
    echo "For the desk app's offline fallback, add \"local_url\": \"http://<the listen address>\" to it,"
    echo "or run on the desk: agent-sign-desk local <relay name> http://<the listen address>"
  fi
else
  apns=""
  if [ -e "$cfgdir/apns.p8" ]; then
    run chmod 0600 "$cfgdir/apns.p8"
    apns="
  \"apns\": {\"key_file\": \"$cfgdir/apns.p8\", \"key_id\": \"SET-ME\", \"team_id\": \"SET-ME\", \"topic\": \"SET-ME\"},"
    echo "Set apns.key_id, team_id, and topic (the app's bundle ID) in $cfgdir/config.json."
  fi
  put "$cfgdir/config.json" 0600 <<CFG
{
  "name": "$name",
  "url": "$url",
  "local_url": "http://127.0.0.1:$port",
  "listen": "127.0.0.1:$port",
  "allow_from": ["127.0.0.1", "::1"],$apns
  "ntfy_url": "",
  "timeout_seconds": 60,
  "rate": {"max": 120, "window_seconds": 600}
}
CFG
fi

# 4. agent.env: what an agent sources to use the relay. agent-sign-git-setup --env adds git later.
# An empty file is what a failed "agent-sign-git-setup --env > agent.env" leaves: write it again.
if [ -s "$cfgdir/agent.env" ]; then
  echo "kept $cfgdir/agent.env"
  grep -q 'SSH_AUTH_SOCK=' "$cfgdir/agent.env" ||
    echo "warning: $cfgdir/agent.env does not set SSH_AUTH_SOCK. An agent that sources it does not use the relay." >&2
else
  printf "export SSH_AUTH_SOCK='%s'\n" "$state/run/agent.sock" | put "$cfgdir/agent.env" 0644
fi

# 5. The files and the LaunchAgent. Replace a loaded copy, so an update takes effect.
if [ "$dry" = 1 ]; then
  echo "+ install $files from $from in $bin"
  echo "+ write $plist"
  stop_relay
  start
elif prepare_new && replace; then
  rm -f "$mark"
  echo "The relay runs: $("$bin/agent-sign" version)"
else
  echo "The relay does not start. The end of $log:" >&2
  tail -n 10 "$log" >&2 || true
  fix="Fix the cause (often $cfgdir/config.json, or a port in use), then run this script again."
  if [ ! -d "$previous" ]; then
    echo "$fix" >&2
  elif go_back; then
    echo "The old relay runs again. The update is not installed." >&2
  else
    echo "The old relay does not start either. $fix" >&2
  fi
  exit 1
fi

cat <<EOF

Next steps:
1. Let the phone reach the relay over the tailnet (one time):
     tailscale serve --bg --https=8443 http://127.0.0.1:$port
   Your tailnet policy must let the phone reach the Mac on tcp:8443.
2. Pair: $bin/agent-sign pair
   Open the link in Agent Sign on the iPhone.
3. Git for agents only (your own git keeps the YubiKey):
     $bin/agent-sign-git-setup --env > $cfgdir/agent.env.new && mv $cfgdir/agent.env.new $cfgdir/agent.env
4. Start an agent with the relay:
     . $cfgdir/agent.env && <your agent command>
   Or route every ssh login and git signature on this Mac, yours included, through
   Agent Sign: $bin/agent-sign-mac on   (undo: $bin/agent-sign-mac off)
Logs: $log
Remove:
     $bin/agent-sign-mac off            (puts back SSH_AUTH_SOCK and git, if the route is on)
     $bin/agent-sign-git-setup --undo   (puts back git, if you ran agent-sign-git-setup)
     launchctl bootout $domain/$label && rm $plist
EOF
