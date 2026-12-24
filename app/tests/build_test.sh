#!/bin/bash
# Tests app/build.sh with stand-ins for Xcode, XcodeGen, and devicectl, in a temporary HOME.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
command -v python3 >/dev/null || { echo "SKIP: no python3 here"; exit 0; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export T HOME="$T/my home" PATH="$T/stub:$PATH"
unset AGENT_SIGN_BUILD_ENV AGENT_SIGN_RELEASE AGENT_SIGN_COMMIT
mkdir -p "$T/stub" "$T/tree/app" "$T/tree/relay/deploy" "$T/ctl" "$HOME/.config/agent-sign"
cp "$here/build.sh" "$here/build.env.example" "$T/tree/app/"
cp "$here/../relay/deploy/version.sh" "$T/tree/relay/deploy/"
commit=0123456789abcdef0123456789abcdef01234567
printf '%s\nAgent Sign release: 1.4.0\n' $commit > "$T/tree/relay/deploy/source-version"
phone=00000000-0123456789ABCDEF
env=$HOME/.config/agent-sign/build.env

stub() { { echo '#!/bin/bash'; cat; } > "$T/stub/$1"; chmod 755 "$T/stub/$1"; }
stub xcode-select <<'S'
cat "$T/ctl/xcode"
S
stub xcodegen <<'S'
echo "xcodegen $AGENT_SIGN_BUNDLE_ID" >> "$T/log"
S
stub security <<'S'
cat "$T/ctl/identity"
S
stub nice <<'S'
echo "nice $1 $2" >> "$T/log"; shift 2; exec "$@"
S
stub codesign <<'S'
[ ! -e "${@: -1}/bad" ]
S
# plutil -extract KEY raw -o - FILE: the stand-in for the app's Info.plist has the bundle ID only.
stub plutil <<'S'
cat "${@: -1}"
S
stub xcodebuild <<'S'
[ "$1" != -version ] || exit 0
printf '%s|' "$@" >> "$T/log"; echo >> "$T/log"
[ ! -t 0 ] && [ -z "$(cat)" ] || exit 1
[ ! -e "$T/ctl/build-fails" ] || { echo "error: no"; exit 65; }
while [ $# -gt 0 ]; do
  case $1 in -derivedDataPath) dd=$2 ;; -configuration) conf=$2 ;; esac
  shift
done
app="$dd/Build/Products/${conf:-Debug}-iphoneos/AgentSign.app"
mkdir -p "$app"
echo com.example.agentsign > "$app/Info.plist"
S
stub xcrun <<'S'
echo "xcrun $*" >> "$T/log"
case "$2 $3" in
  "list devices") cp "$T/ctl/devices" "${@: -1}" ;;
  "device install") cat "$T/ctl/install"; [ ! -s "$T/ctl/install" ] ;;
esac
S

fails=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; sed 's/^/    /' "$T/out"; fails=$((fails + 1)); }
# want <exit code> <text of the last line> <name> <arguments...>
want() {
  local code=$1 text=$2 name=$3 got=0
  shift 3
  : > "$T/log"
  "$T/tree/app/build.sh" "$@" > "$T/out" 2>&1 < /dev/null || got=$?
  if [ "$got" = "$code" ] && [[ "$(tail -n 1 "$T/out")" == *"$text"* ]]; then ok "$name"; else bad "$name: exit $got"; fi
}
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }
logged() { if grep -qF -- "$2" "$T/log"; then ok "$1"; else bad "$1: $(cat "$T/log")"; fi; }
good() {
  echo /Applications/Xcode.app/Contents/Developer > "$T/ctl/xcode"
  echo '  1) 0123 "Apple Development: A Name (ABCDE12345)"' > "$T/ctl/identity"
  printf 'AGENT_SIGN_TEAM_ID=ABCDE12345\nAGENT_SIGN_BUNDLE_ID=com.example.agentsign\nAGENT_SIGN_DEVICE="%s"\n' $phone > "$env"
  devices disconnected enabled
  : > "$T/ctl/install"
  rm -f "$T/ctl/build-fails"
}
# devices <tunnel state> <Developer Mode>
devices() {
  echo '{"result":{"devices":[{"identifier":"X"},{"identifier":"Y","hardwareProperties":{"udid":"'$phone'"},"deviceProperties":{"developerModeStatus":"'"$2"'"},"connectionProperties":{"tunnelState":"'"$1"'"}}]}}' > "$T/ctl/devices"
}

good
out="$T/my out"
want 0 "built: $out/AgentSign.app" "package" package "$out"
logged "it builds at low priority" "nice -n 10"
logged "with the version of the tree" "MARKETING_VERSION=1.4.0|AGENT_SIGN_RELEASE=1.4.0|AGENT_SIGN_COMMIT=$commit|"
logged "for any iPhone, so it can be away" "generic/platform=iOS|"
is "only the app is in the folder" "$(ls -A "$out")" AgentSign.app
want 0 "" "package again, with an argument for xcodebuild" package "$out" -configuration Release
logged "the argument" "-configuration|Release|"
want 0 "installed: $out/AgentSign.app" "deploy" deploy "$out/AgentSign.app"
logged "on the iPhone of the settings" "device install app --device $phone"
(cd "$T" && want 0 "" "deploy with a relative path" deploy "my out/AgentSign.app")

want 2 "needs a path" "package with no folder" package
want 2 "one app" "deploy with two apps" deploy a b
want 2 "unknown command" "an unknown command" ship
echo /Library/Developer/CommandLineTools > "$T/ctl/xcode"
want 10 "no full Xcode" "no Xcode: package" package "$out"
want 10 "no full Xcode" "no Xcode: deploy" deploy "$out/AgentSign.app"
good; mv "$T/stub/xcodegen" "$T/xcodegen"
if ! command -v xcodegen >/dev/null; then want 11 "xcodegen is missing" "no XcodeGen" package "$out"; fi
mv "$T/xcodegen" "$T/stub/xcodegen"
rm "$env"; want 12 "no settings file" "no build.env" package "$out"
good; echo "OTHER=1" >> "$env"; want 12 "unknown key 'OTHER'" "an unknown key" package "$out"
good; sed -i.bak /TEAM/d "$env"; want 12 "does not set: AGENT_SIGN_TEAM_ID" "no team" package "$out"
good; sed -i.bak /DEVICE/d "$env"; want 13 "set AGENT_SIGN_DEVICE" "no iPhone in build.env: package" package "$out"
want 13 "set AGENT_SIGN_DEVICE" "no iPhone in build.env: deploy" deploy "$out/AgentSign.app"
good; echo "     0 valid identities found" > "$T/ctl/identity"
want 14 "no Apple Development identity" "no identity" package "$out"
good; touch "$T/ctl/build-fails" "$out/AgentSign.app/old"
want 20 "the build failed" "a failed build" package "$out"
is "it keeps the last good app" "$(ls "$out/AgentSign.app/old")" "$out/AgentSign.app/old"
good
touch "$out/AgentSign.app/bad"; want 21 "no good signature" "a bad signature" deploy "$out/AgentSign.app"
rm "$out/AgentSign.app/bad"
mkdir "$T/other.app"; echo com.example.other > "$T/other.app/Info.plist"
want 21 "is not the app com.example.agentsign" "another app" deploy "$T/other.app"
want 21 "is not the app" "no app" deploy "$T/none.app"
devices unavailable enabled; want 30 "the iPhone is away" "the iPhone is away" deploy "$out/AgentSign.app"
echo '{}' > "$T/ctl/devices"; want 30 "the iPhone is away" "an unknown iPhone" deploy "$out/AgentSign.app"
devices disconnected disabled; want 32 "Developer Mode is off" "Developer Mode is off" deploy "$out/AgentSign.app"
good
echo "ERROR: Unable to launch because the device was not, or could not be, unlocked." > "$T/ctl/install"
want 31 "the iPhone is locked" "the iPhone is locked" deploy "$out/AgentSign.app"
echo "ERROR: The operation timed out." > "$T/ctl/install"
want 30 "the iPhone is away" "the iPhone goes away" deploy "$out/AgentSign.app"
echo "ERROR: something else" > "$T/ctl/install"
want 33 "the install on the iPhone failed" "another failure" deploy "$out/AgentSign.app"
good
want 0 "" "install" install
logged "builds for the iPhone" "platform=iOS,id=$phone"
rm "$env"; want 0 "iphonesimulator/AgentSign.app" "sim with no settings" sim
[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo PASS
