#!/bin/bash
# Builds the Agent Sign iOS app with the per-developer settings from one dotfile.
#   app/build.sh [build]         signed build for a generic iOS device (default)
#   app/build.sh install         signed build for $AGENT_SIGN_DEVICE, then install it on that iPhone
#   app/build.sh sim             unsigned build for the iOS Simulator (CI). With no dotfile, it uses
#                                the values in build.env.example.
#   app/build.sh package <dir>   signed build of the tree that this script is in, at low priority.
#                                It writes <dir>/AgentSign.app. The desk's updater uses it.
#   app/build.sh deploy <app>    install a built AgentSign.app on $AGENT_SIGN_DEVICE
# Extra arguments go to xcodebuild, for example: app/build.sh build -configuration Release
# Settings: ~/.config/agent-sign/build.env, or the file in $AGENT_SIGN_BUILD_ENV. See build.env.example.
# It asks no questions. After a failure, the last line of stderr is "build.sh: <reason>". Exit codes:
#   2   wrong arguments                   20  the build failed
#   10  no full Xcode                     21  the app is not an Agent Sign app with a good signature
#   11  no XcodeGen                       30  the iPhone is away
#   12  no build.env, or a bad value      31  the iPhone is locked
#   13  build.env names no iPhone         32  Developer Mode is off on the iPhone
#   14  no identity to sign with          33  the install on the iPhone failed
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
die() { local code=$1; shift; echo "build.sh: $*" >&2; exit "$code"; }
cmd=${1:-build}
[ $# -gt 0 ] && shift
target=""
case "$cmd" in
  build|install|sim) ;;
  package|deploy)
    [ -n "${1:-}" ] || die 2 "$cmd needs a path"
    target=$1
    shift
    case "$target" in /*) ;; *) target=$PWD/$target ;; esac ;;
  -h|--help|help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die 2 "unknown command '$cmd' (use build, install, sim, package, or deploy)" ;;
esac
[ "$cmd" != deploy ] || [ $# = 0 ] || die 2 "deploy takes one app"

envfile=${AGENT_SIGN_BUILD_ENV:-$HOME/.config/agent-sign/build.env}
if [ ! -f "$envfile" ]; then
  if [ "$cmd" = sim ]; then
    echo "build.sh: no $envfile, so the simulator build uses build.env.example"
    envfile="$here/build.env.example"
  else
    cat >&2 <<MSG
Make $envfile from the example, then put in your team ID and bundle ID:
  mkdir -p ~/.config/agent-sign
  cp '$here/build.env.example' ~/.config/agent-sign/build.env
MSG
    die 12 "no settings file at $envfile"
  fi
fi

# Read KEY=value lines. The file is parsed, not sourced, and only AGENT_SIGN_* keys count.
unset AGENT_SIGN_TEAM_ID AGENT_SIGN_BUNDLE_ID AGENT_SIGN_APP_GROUP AGENT_SIGN_KEY_PREFIX AGENT_SIGN_URL_SCHEME AGENT_SIGN_DEVICE
n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  line=${line%$'\r'}
  case "$line" in ''|\#*) continue ;; esac
  key=${line%%=*}
  val=${line#*=}
  key=$(printf '%s' "$key" | tr -d '[:space:]')
  case "$key" in
    AGENT_SIGN_TEAM_ID|AGENT_SIGN_BUNDLE_ID|AGENT_SIGN_APP_GROUP|AGENT_SIGN_KEY_PREFIX|AGENT_SIGN_URL_SCHEME|AGENT_SIGN_DEVICE) ;;
    *) die 12 "$envfile line $n: unknown key '$key'" ;;
  esac
  [ "$line" != "$key" ] || die 12 "$envfile line $n: expected KEY=value"
  # Remove spaces at the ends and one pair of quotes.
  val=$(printf '%s' "$val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")
  printf -v "$key" '%s' "$val"
done < "$envfile"

missing=""
[ -n "${AGENT_SIGN_TEAM_ID:-}" ] || missing="$missing AGENT_SIGN_TEAM_ID"
[ -n "${AGENT_SIGN_BUNDLE_ID:-}" ] || missing="$missing AGENT_SIGN_BUNDLE_ID"
if [ -n "$missing" ]; then
  die 12 "$envfile does not set:$missing (see $here/build.env.example)"
fi
AGENT_SIGN_APP_GROUP=${AGENT_SIGN_APP_GROUP:-group.$AGENT_SIGN_BUNDLE_ID}
AGENT_SIGN_KEY_PREFIX=${AGENT_SIGN_KEY_PREFIX:-$AGENT_SIGN_BUNDLE_ID}
AGENT_SIGN_URL_SCHEME=${AGENT_SIGN_URL_SCHEME:-agentsign}

[[ "$AGENT_SIGN_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || die 12 "AGENT_SIGN_TEAM_ID must be 10 letters or digits"
for v in AGENT_SIGN_BUNDLE_ID AGENT_SIGN_APP_GROUP AGENT_SIGN_KEY_PREFIX; do
  [[ "${!v}" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die 12 "$v '${!v}' is not a reverse-DNS name"
done
[[ "$AGENT_SIGN_APP_GROUP" == group.* ]] || die 12 "AGENT_SIGN_APP_GROUP must start with group."
[[ "$AGENT_SIGN_URL_SCHEME" =~ ^[a-z][a-z0-9+.-]*$ ]] || die 12 "AGENT_SIGN_URL_SCHEME '$AGENT_SIGN_URL_SCHEME' is not a URL scheme"
export AGENT_SIGN_TEAM_ID AGENT_SIGN_BUNDLE_ID AGENT_SIGN_APP_GROUP AGENT_SIGN_KEY_PREFIX AGENT_SIGN_URL_SCHEME

# --- Preconditions, the same for each command that needs them.
case "$(xcode-select -p 2>/dev/null || true)" in
  ''|*CommandLineTools*) die 10 "no full Xcode is selected. Install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app" ;;
esac
xcodebuild -version >/dev/null 2>&1 || die 10 "xcodebuild does not run. Open Xcode one time"
case "$cmd" in
  install|package|deploy) [ -n "${AGENT_SIGN_DEVICE:-}" ] || die 13 "set AGENT_SIGN_DEVICE in $envfile (xcrun devicectl list devices)" ;;
esac

# find_phone: stops when devicectl cannot reach the iPhone, or when Developer Mode is off.
find_phone() {
  local json state
  json=$(mktemp)
  xcrun devicectl list devices --timeout 20 --json-output "$json" </dev/null >/dev/null 2>&1 || true
  state=$(python3 -I -c 'import json, sys
try:
    devices = json.load(open(sys.argv[1]))["result"]["devices"]
except (OSError, ValueError, KeyError, TypeError):
    devices = []
for d in devices:
    ids = [d.get("identifier"), (d.get("hardwareProperties") or {}).get("udid")]
    if sys.argv[2].lower() in [str(i).lower() for i in ids if i]:
        if (d.get("connectionProperties") or {}).get("tunnelState") == "unavailable":
            print("away")
        else:
            print("dev-off" if (d.get("deviceProperties") or {}).get("developerModeStatus") == "disabled" else "ok")
        break' "$json" "$AGENT_SIGN_DEVICE" || true)
  rm -f "$json"
  case "$state" in
    ok) ;;
    dev-off) die 32 "Developer Mode is off on the iPhone (Settings, Privacy & Security)" ;;
    *) die 30 "the iPhone is away. Connect it, or unlock it on the same Wi-Fi" ;;
  esac
}

# put_on_phone <app>: installs the app, and names the cause of a failure.
put_on_phone() {
  local app=$1 out
  [ "$(plist_value "$app" CFBundleIdentifier)" = "$AGENT_SIGN_BUNDLE_ID" ] ||
    die 21 "$app is not the app $AGENT_SIGN_BUNDLE_ID"
  codesign --verify --strict "$app" || die 21 "$app has no good signature"
  find_phone
  if out=$(xcrun devicectl device install app --device "$AGENT_SIGN_DEVICE" --timeout 300 "$app" </dev/null 2>&1); then
    echo "$out"
    echo "installed: $app"
    return
  fi
  echo "$out" >&2
  case "$out" in
    *[Dd]"eveloper Mode"*) die 32 "Developer Mode is off on the iPhone (Settings, Privacy & Security)" ;;
    *"is locked"*|*DeviceLocked*|*"be unlocked"*|*"could not be, unlocked"*) die 31 "the iPhone is locked. Unlock it" ;;
    *"not connected"*|*"disconnected"*|*"timed out"*|*"not found"*|*"unable to locate"*|*"not available"*)
      die 30 "the iPhone is away. Connect it, or unlock it on the same Wi-Fi" ;;
    *) die 33 "the install on the iPhone failed" ;;
  esac
}
plist_value() { plutil -extract "$2" raw -o - "$1/Info.plist" 2>/dev/null || true; }

if [ "$cmd" = deploy ]; then
  put_on_phone "$target"
  exit 0
fi

command -v xcodegen >/dev/null || die 11 "xcodegen is missing (brew install xcodegen)"
if [ "$cmd" = package ]; then
  security find-identity -v -p codesigning 2>/dev/null | grep -E '"(Apple Development|iPhone Developer)' >/dev/null ||
    die 14 "this Mac has no Apple Development identity. Open Xcode, Settings, Accounts, and sign in"
fi
echo "build.sh: team $AGENT_SIGN_TEAM_ID, bundle $AGENT_SIGN_BUNDLE_ID, group $AGENT_SIGN_APP_GROUP, key prefix $AGENT_SIGN_KEY_PREFIX"
version=$("$here/../relay/deploy/version.sh")
{ read -r release; read -r commit; read -r number; } <<<"$version"
echo "build.sh: release $release, commit $commit"
cd "$here"
xcodegen generate --quiet || die 20 "xcodegen failed"

dd="$here/build/dd"
# The configuration decides the products folder (Debug unless the arguments say otherwise).
conf=Debug
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [ "${args[$i]}" = -configuration ] && [ $((i + 1)) -lt ${#args[@]} ] && conf=${args[$((i + 1))]}
done
app="$dd/Build/Products/$conf-iphoneos/AgentSign.app"
# xcb <destination> [arguments]: one build, with the version of this tree.
xcb() {
  local destination=$1
  shift
  "${low[@]}" xcodebuild -project AgentSign.xcodeproj -scheme AgentSign -derivedDataPath "$dd" -destination "$destination" \
    MARKETING_VERSION="$number" AGENT_SIGN_RELEASE="$release" AGENT_SIGN_COMMIT="$commit" "$@" build </dev/null ||
    die 20 "the build failed"
}
low=(env)
case "$cmd" in
  sim)
    xcb 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO "$@"
    echo "built: $dd/Build/Products/$conf-iphonesimulator/AgentSign.app"
    ;;
  build)
    xcb 'generic/platform=iOS' -allowProvisioningUpdates "$@"
    echo "built: $app"
    ;;
  package)
    # A generic device, so the iPhone can be away.
    low=(nice -n 10)
    rm -rf "$app"
    xcb 'generic/platform=iOS' -allowProvisioningUpdates "$@"
    codesign --verify --strict "$app" || die 21 "the build has no good signature"
    new=$target/AgentSign.app.new
    if ! mkdir -p "$target" || ! rm -rf "$new" || ! cp -Rp "$app" "$new" ||
      ! rm -rf "$target/AgentSign.app" || ! mv "$new" "$target/AgentSign.app"; then
      die 20 "could not write $target/AgentSign.app"
    fi
    echo "built: $target/AgentSign.app"
    ;;
  install)
    xcb "platform=iOS,id=$AGENT_SIGN_DEVICE" -allowProvisioningUpdates "$@"
    put_on_phone "$app"
    ;;
esac
