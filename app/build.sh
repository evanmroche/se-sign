#!/bin/bash
# Builds the SE Sign iOS app with the per-developer settings from one dotfile.
#   app/build.sh [build]   signed build for a generic iOS device (default)
#   app/build.sh install   signed build for $SESIGN_DEVICE, then install it on that iPhone
#   app/build.sh sim       unsigned build for the iOS Simulator (CI). With no dotfile, it uses
#                          the values in build.env.example.
# Extra arguments go to xcodebuild, for example: app/build.sh build -configuration Release
# Settings: ~/.config/se-sign/build.env, or the file in $SESIGN_BUILD_ENV. See build.env.example.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
cmd=${1:-build}
[ $# -gt 0 ] && shift
case "$cmd" in
  build|install|sim) ;;
  -h|--help|help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "build.sh: unknown command '$cmd' (use build, install, or sim)" >&2; exit 2 ;;
esac

envfile=${SESIGN_BUILD_ENV:-$HOME/.config/se-sign/build.env}
if [ ! -f "$envfile" ]; then
  if [ "$cmd" = sim ]; then
    echo "build.sh: no $envfile, so the simulator build uses build.env.example"
    envfile="$here/build.env.example"
  else
    cat >&2 <<MSG
build.sh: no settings file at $envfile
Make it from the example, then put in your team ID and bundle ID:
  mkdir -p ~/.config/se-sign
  cp '$here/build.env.example' ~/.config/se-sign/build.env
MSG
    exit 1
  fi
fi

# Read KEY=value lines. The file is parsed, not sourced, and only SESIGN_* keys count.
unset SESIGN_TEAM_ID SESIGN_BUNDLE_ID SESIGN_APP_GROUP SESIGN_KEY_PREFIX SESIGN_URL_SCHEME SESIGN_DEVICE
n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  line=${line%$'\r'}
  case "$line" in ''|\#*) continue ;; esac
  key=${line%%=*}
  val=${line#*=}
  key=$(printf '%s' "$key" | tr -d '[:space:]')
  case "$key" in
    SESIGN_TEAM_ID|SESIGN_BUNDLE_ID|SESIGN_APP_GROUP|SESIGN_KEY_PREFIX|SESIGN_URL_SCHEME|SESIGN_DEVICE) ;;
    *) echo "build.sh: $envfile line $n: unknown key '$key'" >&2; exit 1 ;;
  esac
  [ "$line" != "$key" ] || { echo "build.sh: $envfile line $n: expected KEY=value" >&2; exit 1; }
  # Remove spaces at the ends and one pair of quotes.
  val=$(printf '%s' "$val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")
  printf -v "$key" '%s' "$val"
done < "$envfile"

missing=""
[ -n "${SESIGN_TEAM_ID:-}" ] || missing="$missing SESIGN_TEAM_ID"
[ -n "${SESIGN_BUNDLE_ID:-}" ] || missing="$missing SESIGN_BUNDLE_ID"
if [ -n "$missing" ]; then
  echo "build.sh: $envfile does not set:$missing (see $here/build.env.example)" >&2
  exit 1
fi
SESIGN_APP_GROUP=${SESIGN_APP_GROUP:-group.$SESIGN_BUNDLE_ID}
SESIGN_KEY_PREFIX=${SESIGN_KEY_PREFIX:-$SESIGN_BUNDLE_ID}
SESIGN_URL_SCHEME=${SESIGN_URL_SCHEME:-sesign}

[[ "$SESIGN_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || { echo "build.sh: SESIGN_TEAM_ID must be 10 letters or digits" >&2; exit 1; }
for v in SESIGN_BUNDLE_ID SESIGN_APP_GROUP SESIGN_KEY_PREFIX; do
  [[ "${!v}" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || { echo "build.sh: $v '${!v}' is not a reverse-DNS name" >&2; exit 1; }
done
[[ "$SESIGN_APP_GROUP" == group.* ]] || { echo "build.sh: SESIGN_APP_GROUP must start with group." >&2; exit 1; }
[[ "$SESIGN_URL_SCHEME" =~ ^[a-z][a-z0-9+.-]*$ ]] || { echo "build.sh: SESIGN_URL_SCHEME '$SESIGN_URL_SCHEME' is not a URL scheme" >&2; exit 1; }
export SESIGN_TEAM_ID SESIGN_BUNDLE_ID SESIGN_APP_GROUP SESIGN_KEY_PREFIX SESIGN_URL_SCHEME

echo "build.sh: team $SESIGN_TEAM_ID, bundle $SESIGN_BUNDLE_ID, group $SESIGN_APP_GROUP, key prefix $SESIGN_KEY_PREFIX"
command -v xcodegen >/dev/null || { echo "build.sh: xcodegen is missing (brew install xcodegen)" >&2; exit 1; }
cd "$here"
xcodegen generate --quiet

dd="$here/build/dd"
# The configuration decides the products folder (Debug unless the arguments say otherwise).
conf=Debug
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [ "${args[$i]}" = -configuration ] && [ $((i + 1)) -lt ${#args[@]} ] && conf=${args[$((i + 1))]}
done
xb=(xcodebuild -project SESign.xcodeproj -scheme SESign -derivedDataPath "$dd")
case "$cmd" in
  sim)
    "${xb[@]}" -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO "$@" build
    echo "built: $dd/Build/Products/$conf-iphonesimulator/SESign.app"
    ;;
  build)
    "${xb[@]}" -destination 'generic/platform=iOS' -allowProvisioningUpdates "$@" build
    echo "built: $dd/Build/Products/$conf-iphoneos/SESign.app"
    ;;
  install)
    [ -n "${SESIGN_DEVICE:-}" ] || { echo "build.sh: set SESIGN_DEVICE in $envfile (xcrun devicectl list devices)" >&2; exit 1; }
    "${xb[@]}" -destination "platform=iOS,id=$SESIGN_DEVICE" -allowProvisioningUpdates "$@" build
    xcrun devicectl device install app --device "$SESIGN_DEVICE" "$dd/Build/Products/$conf-iphoneos/SESign.app"
    ;;
esac
