#!/bin/sh
# Installs or updates the SE Sign relay on a Mac, as a LaunchAgent that runs as you. Do not use sudo.
#   install.sh [--dry-run] [--from DIR] <phone URL>
#   install.sh https://my-mac.example-tailnet.ts.net:8443
# Without --from it builds the binaries from this checkout (needs Go). With --from it copies
# se-sign and se-sign-git from DIR and checks them against DIR/SHA256SUMS.
# It never overwrites an existing config.json, agent.env, or the relay's state.
# Environment: SE_SIGN_BIN (default ~/.local/bin), SE_SIGN_NAME (default mac),
# SE_SIGN_PORT (local relay port, default 7443).
set -eu

dry=0 from=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --from) from=$2; shift 2 ;;
    -h|--help) sed -n 2,9p "$0"; exit 0 ;;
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
bin=${SE_SIGN_BIN:-$HOME/.local/bin}
name=${SE_SIGN_NAME:-mac}
port=${SE_SIGN_PORT:-7443}
cfgdir=$HOME/.config/se-sign
state=$HOME/.local/state/se-sign
label=se-sign.relay
plist=$HOME/Library/LaunchAgents/$label.plist
domain=gui/$(id -u)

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

# 1. The binaries.
run mkdir -p "$bin"
if [ -n "$from" ]; then
  if [ "$dry" = 1 ]; then echo "+ (cd $from && shasum -a 256 -c SHA256SUMS)"; else (cd "$from" && shasum -a 256 -c SHA256SUMS); fi
  run install -m 0755 "$from/se-sign" "$from/se-sign-git" "$bin/"
else
  ver=$(git -C "$relay" describe --always --dirty 2>/dev/null || echo dev)
  if [ "$dry" = 1 ]; then
    echo "+ (cd $relay && GOTOOLCHAIN=local go build -trimpath -ldflags '-s -w -X main.version=$ver' -o $bin/ ./cmd/se-sign ./cmd/se-sign-git)"
  else
    (cd "$relay" && GOTOOLCHAIN=local go build -trimpath -ldflags "-s -w -X main.version=$ver" -o "$bin/" ./cmd/se-sign ./cmd/se-sign-git)
  fi
fi
run install -m 0755 "$relay/deploy/se-sign-git-setup" "$here/se-sign-mac" "$bin/"

# 2. The folders. The relay makes relay.key and pairing.json in $state on its first start.
run mkdir -p "$cfgdir" "$state" "$HOME/Library/Logs" "$HOME/Library/LaunchAgents"
run chmod 0700 "$cfgdir" "$state"

# 3. The config, only if there is none. The APNs block is added when apns.p8 is in place.
if [ -e "$cfgdir/config.json" ]; then
  echo "kept $cfgdir/config.json"
  if ! grep -q '"local_url"' "$cfgdir/config.json"; then
    echo "For the desk app's offline fallback, add \"local_url\": \"http://<the listen address>\" to it,"
    echo "or run on the desk: se-sign-desk local <relay name> http://<the listen address>"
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

# 4. agent.env: what an agent sources to use the relay. se-sign-git-setup --env adds git later.
if [ -e "$cfgdir/agent.env" ]; then
  echo "kept $cfgdir/agent.env"
else
  printf "export SSH_AUTH_SOCK='%s'\n" "$state/run/agent.sock" | put "$cfgdir/agent.env" 0644
fi

# 5. The LaunchAgent. Replace a loaded copy, so an update takes effect.
sed -e "s|@BIN@|$bin|g" -e "s|@HOME@|$HOME|g" "$here/$label.plist" | put "$plist" 0644
if [ "$dry" = 0 ]; then plutil -lint "$plist" >/dev/null; fi
if launchctl print "$domain/$label" >/dev/null 2>&1; then
  run launchctl bootout "$domain/$label" || true
fi
# bootout returns before the old copy is gone, and a bootstrap in that gap fails.
if [ "$dry" = 0 ]; then
  for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "$domain/$label" >/dev/null 2>&1 || break; sleep 0.5; done
fi
run launchctl bootstrap "$domain" "$plist" || { sleep 2; run launchctl bootstrap "$domain" "$plist"; }
if [ "$dry" = 0 ]; then
  sleep 2
  launchctl print "$domain/$label" | grep -E '^\s*state = ' || true
  tail -n 3 "$HOME/Library/Logs/se-sign.log" || true
fi

cat <<EOF

Next steps:
1. Let the phone reach the relay over the tailnet (one time):
     tailscale serve --bg --https=8443 http://127.0.0.1:$port
   Your tailnet policy must let the phone reach the Mac on tcp:8443.
2. Pair: $bin/se-sign pair
   Open the link in SE Sign on the iPhone.
3. Git for agents only (your own git keeps the YubiKey):
     $bin/se-sign-git-setup --env > $cfgdir/agent.env
4. Start an agent with the relay:
     . $cfgdir/agent.env && <your agent command>
   Or route every ssh login and git signature on this Mac, yours included, through
   SE Sign: $bin/se-sign-mac on   (undo: $bin/se-sign-mac off)
Logs: $HOME/Library/Logs/se-sign.log
Remove: launchctl bootout $domain/$label && rm $plist
EOF
