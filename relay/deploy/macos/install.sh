#!/bin/sh
# Installs or updates the Agent Sign relay on a Mac, as a LaunchAgent that runs as you. Do not use sudo.
#   install.sh [--dry-run] [--from DIR] <phone URL>
#   install.sh https://my-mac.example-tailnet.ts.net:8443
# Without --from it builds the binaries from this checkout (needs Go). With --from it copies
# agent-sign and agent-sign-git from DIR and checks them against DIR/SHA256SUMS.
# It never overwrites an existing config.json, agent.env, or the relay's state.
# When the new relay does not answer, it puts back the files of the last install and exits 1.
# Environment: AGENT_SIGN_BIN (default ~/.local/bin), AGENT_SIGN_NAME (default mac),
# AGENT_SIGN_PORT (local relay port, default 7443).
set -eu

dry=0 from=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --from) from=$2; shift 2 ;;
    -h|--help) sed -n 2,10p "$0"; exit 0 ;;
    -*) echo "unknown flag $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
[ $# = 1 ] || { sed -n 3,4p "$0" >&2; exit 2; }
url=$1
case "$url" in
  https://*) ;;
  *) echo "the phone URL must start with https://" >&2; exit 2 ;;
esac
[ "$(id -u)" != 0 ] || { echo "run as yourself, not root" >&2; exit 1; }
[ "$(uname -s)" = Darwin ] || [ "$dry" = 1 ] || { echo "this script is for macOS" >&2; exit 1; }

here=$(cd "$(dirname "$0")" && pwd)
relay=$(cd "$here/../.." && pwd)
bin=${AGENT_SIGN_BIN:-$HOME/.local/bin}
name=${AGENT_SIGN_NAME:-mac}
port=${AGENT_SIGN_PORT:-7443}
cfgdir=$HOME/.config/agent-sign
state=$HOME/.local/state/agent-sign
label=agent-sign.relay
plist=$HOME/Library/LaunchAgents/$label.plist
domain=gui/$(id -u)
log=$HOME/Library/Logs/agent-sign.log
previous=$state/previous

# run prints the command in a dry run, and runs it otherwise.
run() {
  if [ "$dry" = 1 ]; then echo "+ $*"; else "$@"; fi
}
# put writes stdin to a file with a mode, or names the file in a dry run.
put() {
  if [ "$dry" = 1 ]; then echo "+ write $1 (mode $2):"; sed 's/^/    /'; return; fi
  tmp=$(mktemp "$1.XXXXXX")
  cat > "$tmp"
  chmod "$2" "$tmp"
  mv -f "$tmp" "$1"
}

# The phone takes only such a name from a pairing link. An existing config.json keeps its name.
if [ ! -e "$cfgdir/config.json" ] && ! printf '%s\n' "$name" | LC_ALL=C grep -Eqx '[a-z0-9-]{1,32}'; then
  echo "AGENT_SIGN_NAME must be 1 to 32 of a-z, 0-9, and -, not '$name'" >&2
  exit 2
fi

# keep_previous copies the installed files, for a rollback. put_previous puts them back.
keep_previous() {
  rm -rf "$previous"
  [ -x "$bin/agent-sign" ] && [ -e "$plist" ] || return 0
  mkdir -p "$previous"
  chmod 0700 "$state" "$previous"
  for f in agent-sign agent-sign-git agent-sign-git-setup agent-sign-mac; do
    [ ! -e "$bin/$f" ] || cp -p "$bin/$f" "$previous/"
  done
  cp -p "$plist" "$previous/"
}
put_previous() {
  for f in agent-sign agent-sign-git agent-sign-git-setup agent-sign-mac; do
    [ ! -e "$previous/$f" ] || install -m 0755 "$previous/$f" "$bin/"
  done
  install -m 0644 "$previous/$label.plist" "$plist"
}

# start loads the LaunchAgent, in place of a loaded copy.
start() {
  if launchctl print "$domain/$label" >/dev/null 2>&1; then
    run launchctl bootout "$domain/$label" || true
  fi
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

# 1. The binaries.
if [ "$dry" = 0 ]; then keep_previous; else echo "+ keep the installed files in $previous"; fi
run mkdir -p "$bin"
if [ -n "$from" ]; then
  if [ "$dry" = 1 ]; then echo "+ (cd $from && shasum -a 256 -c SHA256SUMS)"; else (cd "$from" && shasum -a 256 -c SHA256SUMS); fi
  run install -m 0755 "$from/agent-sign" "$from/agent-sign-git" "$bin/"
else
  ver=$(git -C "$relay" describe --always --dirty 2>/dev/null || echo dev)
  if [ "$dry" = 1 ]; then
    echo "+ (cd $relay && GOTOOLCHAIN=local go build -trimpath -ldflags '-s -w -X main.version=$ver' -o $bin/ ./cmd/agent-sign ./cmd/agent-sign-git)"
  else
    # go.mod names the oldest Go with the security fixes that the relay needs.
    (cd "$relay" && GOTOOLCHAIN=local go list -m >/dev/null) || { echo "Go is missing or too old. Run: brew upgrade go" >&2; exit 1; }
    (cd "$relay" && GOTOOLCHAIN=local go build -trimpath -ldflags "-s -w -X main.version=$ver" -o "$bin/" ./cmd/agent-sign ./cmd/agent-sign-git)
  fi
fi
run install -m 0755 "$relay/deploy/agent-sign-git-setup" "$here/agent-sign-mac" "$bin/"

# 2. The folders. The relay makes relay.key and pairing.json in $state on its first start.
run mkdir -p "$cfgdir" "$state" "$HOME/Library/Logs" "$HOME/Library/LaunchAgents"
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

# 5. The LaunchAgent. Replace a loaded copy, so an update takes effect.
sed -e "s|@BIN@|$bin|g" -e "s|@HOME@|$HOME|g" "$here/$label.plist" | put "$plist" 0644
if [ "$dry" = 0 ]; then plutil -lint "$plist" >/dev/null; fi
started=1
start || started=0
if [ "$dry" = 0 ]; then
  if [ "$started" = 1 ] && answers; then
    echo "The relay runs: $("$bin/agent-sign" version)"
  else
    echo "The relay does not start. The end of $log:" >&2
    tail -n 10 "$log" >&2 || true
    if [ ! -d "$previous" ]; then
      echo "Fix the cause (often $cfgdir/config.json, or a port in use), then run this script again." >&2
      exit 1
    fi
    echo "Putting back the files of the last install." >&2
    put_previous
    started=1
    start || started=0
    if [ "$started" = 1 ] && answers; then
      echo "The old relay runs again. The update is not installed." >&2
    else
      echo "The old relay does not start either. Fix the cause (often $cfgdir/config.json, or a port in use), then run this script again." >&2
    fi
    exit 1
  fi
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
