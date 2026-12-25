#!/bin/bash
# Tests app/build.sh with stand-ins for Xcode, XcodeGen, and devicectl, in a temporary HOME.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
command -v python3 >/dev/null || { echo "SKIP: no python3 here"; exit 0; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export T HOME="$T/my home" PATH="$T/stub:$PATH"
unset AGENT_SIGN_BUILD_ENV AGENT_SIGN_RELEASE AGENT_SIGN_COMMIT AGENT_SIGN_BUILD AGENT_SIGN_REBUILD CI
unset AGENT_SIGN_UPLOAD_SHA256 AGENT_SIGN_ASC_KEY_ID AGENT_SIGN_ASC_ISSUER API_PRIVATE_KEYS_DIR
export TMPDIR="$T/tmp" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$TMPDIR" "$T/stub" "$T/tree/app" "$T/tree/relay/deploy" "$T/ctl" "$HOME/.config/agent-sign"
cp "$here/build.sh" "$here/check-app.sh" "$here/build.env.example" "$T/tree/app/"
for d in App Service Content; do
  mkdir "$T/tree/app/$d"
  cp "$here/$d/PrivacyInfo.xcprivacy" "$T/tree/app/$d/"
  echo "import UIKit" > "$T/tree/app/$d/A.swift"
done
cp "$here/../relay/deploy/version.sh" "$T/tree/relay/deploy/"
commit=0123456789abcdef0123456789abcdef01234567
printf '%s\nAgent Sign release: 1.4.0\n' $commit > "$T/tree/relay/deploy/source-version"
phone=00000000-0123456789ABCDEF
env=$HOME/.config/agent-sign/build.env

# shellcheck source=app/tests/stand-ins.sh
. "$here/tests/stand-ins.sh"
stub xcode-select <<'S'
cat "$T/ctl/xcode"
S
stub xcodegen <<'S'
echo "xcodegen $AGENT_SIGN_BUNDLE_ID profiles '${AGENT_SIGN_PROFILE_APP-not set}' '${AGENT_SIGN_PROFILE_SERVICE-not set}' '${AGENT_SIGN_PROFILE_CONTENT-not set}'" >> "$T/log"
S
stub security <<'S'
cat "$T/ctl/identity"
S
stub nice <<'S'
echo "nice $1 $2" >> "$T/log"; shift 2; exec "$@"
S
# plutil -extract KEY raw -o - FILE: the stand-in for the app's Info.plist has the bundle ID only.
stub plutil <<'S'
cat "${@: -1}"
S
stub xcodebuild <<'S'
[ "$1" != -version ] || { cat "$T/ctl/xcode-version"; exit 0; }
printf '%s|' "$@" >> "$T/log"; echo >> "$T/log"
[ ! -t 0 ] && [ -z "$(cat)" ] || exit 1
[ ! -e "$T/ctl/build-fails" ] || { echo "error: no"; exit 65; }
while [ $# -gt 0 ]; do
  case $1 in
    archive|-exportArchive) step=$1 ;;
    -derivedDataPath) dd=$2 ;; -configuration) conf=$2 ;;
    -archivePath) archive=$2 ;; -exportPath) out=$2 ;; -exportOptionsPlist) options=$2 ;;
    MARKETING_VERSION=*) version=${1#*=} ;; CURRENT_PROJECT_VERSION=*) build=${1#*=} ;;
    AGENT_SIGN_COMMIT=*) commit=${1#*=} ;; AGENT_SIGN_RELEASE=*) release=${1#*=} ;; AGENT_SIGN_BUILT=*) built=${1#*=} ;;
  esac
  shift
done
. "$T/stand-ins.sh"
if [ "${step:-}" = archive ]; then
  fake_app "$archive/Products/Applications/AgentSign.app" "$version" "$build" "$commit" "$release" "$built"
  touch "$T/started"; sleep "$(cat "$T/ctl/slow" 2>/dev/null || echo 0)"
  exit 0
elif [ "${step:-}" = -exportArchive ]; then
  cp "$options" "$T/export.plist"
  mkdir -p "$out"
  [ ! -e "$T/ctl/bad-export" ] || touch "$archive/Products/Applications/AgentSign.app/bad"
  pack "$archive/Products/Applications/AgentSign.app" "$out/AgentSign.ipa"
  exit 0
fi
app="$dd/Build/Products/${conf:-Debug}-iphoneos/AgentSign.app"
mkdir -p "$app"
echo com.example.agentsign > "$app/Info.plist"
S
stub xcrun <<'S'
echo "xcrun $*" >> "$T/log"
case "$2 $3" in
  "list devices") cp "$T/ctl/devices" "${@: -1}" ;;
  "--upload-package "*)
    [ "$1" = altool ] || exit 1
    cp "$3" "$T/sent.ipa"
    ls "$API_PRIVATE_KEYS_DIR"/AuthKey_KEY123.p8 >/dev/null && cat "$T/ctl/altool"
    # The altool of Xcode 26 exits with 0 after some failures.
    exit 0 ;;
  "device install") cat "$T/ctl/install"; [ ! -s "$T/ctl/install" ] ;;
esac
S

cp "$here/tests/stand-ins.sh" "$T/"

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
  printf 'Xcode 26.1\nBuild version 17B55\n' > "$T/ctl/xcode-version"
  rm -f "$T/ctl/build-fails" "$T/ctl/bad-export" "$T/ctl/slow"
}
# devices <tunnel state> <Developer Mode>
devices() {
  echo '{"result":{"devices":[{"identifier":"X"},{"identifier":"Y","hardwareProperties":{"udid":"'$phone'"},"deviceProperties":{"developerModeStatus":"'"$2"'"},"connectionProperties":{"tunnelState":"'"$1"'"}}]}}' > "$T/ctl/devices"
}

good
out="$T/my out"
want 0 "built: $out/AgentSign.app" "package" package "$out"
logged "it builds at low priority" "nice -n 10"
logged "with the version of the tree" "MARKETING_VERSION=1.4.0|CURRENT_PROJECT_VERSION=1|AGENT_SIGN_RELEASE=1.4.0|AGENT_SIGN_COMMIT=$commit|"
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
logged "with empty settings for XcodeGen" "profiles '' '' ''"

# --- For the App Store.
no_files_left() { is "no temporary files stay after $1" "$(ls -A "$TMPDIR")" ""; }
fake_app "$T/good.app"
store() {
  local name dir="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" old="$HOME/Library/MobileDevice/Provisioning Profiles"
  good
  printf 'AGENT_SIGN_PROFILE_APP=Store\nAGENT_SIGN_PROFILE_SERVICE="0000.service"\nAGENT_SIGN_PROFILE_CONTENT=Store.content\nAGENT_SIGN_APPLE_ID=1234567890\n' >> "$env"
  # The hash is the one of the certificate in the profiles of fake_app.
  printf '  1) %s "Apple Distribution: A Name (ABCDE12345)"\n' "$(printf certificate | shasum | cut -c1-40 | tr a-f A-F)" >> "$T/ctl/identity"
  mkdir -p "$dir" "$old"
  cp "$T/good.app/embedded.mobileprovision" "$dir/1.mobileprovision"
  cp "$T/good.app/PlugIns/AgentSignService.appex/embedded.mobileprovision" "$dir/2.mobileprovision"
  cp "$T/good.app/PlugIns/AgentSignContent.appex/embedded.mobileprovision" "$old/3.mobileprovision"
  profile="$dir/1.mobileprovision"
  export AGENT_SIGN_BUILD=1234.0
}
store
dist="$T/my dist"
want 0 "built: $dist/AgentSign.ipa" "archive" archive "$dist"
logged "with the configuration Store" "archive|-project|AgentSign.xcodeproj|-scheme|AgentSign|-configuration|Store|"
logged "at low priority" "nice -n 10"
logged "with every version" "MARKETING_VERSION=1.4.0|CURRENT_PROJECT_VERSION=1234.0|AGENT_SIGN_RELEASE=1.4.0|AGENT_SIGN_COMMIT=$commit|AGENT_SIGN_BUILT="
logged "with the profiles for XcodeGen" "profiles 'Store' '0000.service' 'Store.content'"
is "it does not change the developer account" "$(grep -c allowProvisioningUpdates "$T/log" || true)" 0
is "it calls no altool" "$(grep -c xcrun "$T/log" || true)" 0
is "only the package and build.json are in the folder" "$(cd "$dist" && echo .[!.]* *)" ".[!.]* AgentSign.ipa build.json"
hash=$(shasum -a 256 "$dist/AgentSign.ipa" | cut -d ' ' -f 1)
is "build.json" "$(python3 -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(*sorted(d)); print(d["version"], d["build"], d["commit"], d["release"], d["bundle"], d["sha256"], type(d["built"]).__name__, d["xcode"])' "$dist/build.json")" \
  "build built bundle commit release sha256 version xcode
1.4.0 1234.0 $commit 1.4.0 com.example.agentsign $hash int 26.1 (17B55)"
is "the export options" "$(python3 -c 'import json, plistlib, sys
print(json.dumps(plistlib.load(open(sys.argv[1], "rb")), sort_keys=True))' "$T/export.plist")" \
  '{"destination": "export", "manageAppVersionAndBuildNumber": false, "method": "app-store-connect", "provisioningProfiles": {"com.example.agentsign": "Store", "com.example.agentsign.content": "Store.content", "com.example.agentsign.service": "0000.service"}, "signingCertificate": "Apple Distribution", "signingStyle": "manual", "teamID": "ABCDE12345", "testFlightInternalTestingOnly": false, "uploadSymbols": true}'
no_files_left "an archive"
want 0 '"build": "1234.0"' "check a package" check "$dist/AgentSign.ipa"
want 22 "the check failed: " "check a bad app" check "$T/other.app" --unsigned

want 2 "needs a path" "archive with no folder" archive
want 2 "takes one path" "archive with an argument for xcodebuild" archive "$dist" -allowProvisioningUpdates
want 2 "takes one path" "upload with two packages" upload a b
want 2 "takes no arguments" "archive-check with an argument" archive-check x
want 2 "check takes" "check with an unknown option" check a --fast
printf 'Xcode 16.4\nBuild version 16F6\n' > "$T/ctl/xcode-version"
want 17 "Xcode 26" "an old Xcode" archive "$dist"
store; echo '  1) 0123 "Apple Distribution: B Name (ZZZZZ12345)"' > "$T/ctl/identity"
want 15 "no Apple Distribution identity" "only the identity of another team" archive "$dist"
store; sed -i.bak /PROFILE_SERVICE/d "$env"
want 16 "does not set AGENT_SIGN_PROFILE_SERVICE" "a profile that build.env does not name" archive "$dist"
store; rm "$profile"; want 16 'no profile "Store"' "a profile is missing" archive "$dist"
store; set_key "$profile" ExpirationDate days:-1
want 16 "does not fit: it ends on" "a profile that has ended" archive "$dist"
store; set_key "$profile" ProvisionedDevices '["0"]'
want 16 "not an App Store profile" "a development profile" archive "$dist"
store; echo '  1) 0123 "Apple Distribution: A Name (ABCDE12345)"' > "$T/ctl/identity"
want 16 "does not have its certificate" "a profile for an old certificate" archive "$dist"
store; touch "$T/ctl/build-fails"; want 20 "the build failed" "a failed archive" archive "$dist"
no_files_left "a failure"
store; touch "$T/ctl/bad-export"; want 22 "the check failed: AgentSign.app has no good signature" "an app that fails its check" archive "$dist"
is "the last good package stays" "$(shasum -a 256 "$dist/AgentSign.ipa" | cut -d ' ' -f 1)" "$hash"

# Build numbers. $T/tree has no history.
store
AGENT_SIGN_REBUILD=2 want 0 "" "a rebuild" archive "$T/rebuild"
logged "the number of the rebuild" "CURRENT_PROJECT_VERSION=1234.2|"
AGENT_SIGN_BUILD="" want 18 "no history for a build number" "no build number" archive "$dist"
for n in 0.1 1234 1.2.3 1234.x 1234567890.0 1.12345; do AGENT_SIGN_BUILD=$n want 18 "is not <commits>.<rebuild>" "the build number $n" archive "$dist"; done
AGENT_SIGN_RELEASE=1.4.0-rc1 want 18 "not a version for the App Store" "a release with a suffix" archive "$dist"
AGENT_SIGN_COMMIT=x want 18 "its commit is not known" "no commit" archive "$dist"
want 0 "" "package has the build number too" package "$out"
logged "the build number" "CURRENT_PROJECT_VERSION=1234.0|"
unset AGENT_SIGN_BUILD
if command -v git >/dev/null; then
  tree=$T/tree
  git init -q "$T/clone"
  (cd "$tree" && tar -cf - app relay) | tar -C "$T/clone" -xf -
  printf 'app/build/\n' > "$T/clone/.gitignore"
  save() { git -C "$T/clone" add -A; git -C "$T/clone" -c user.name=T -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty -m "$1"; }
  save one; save two; save "Agent Sign release: 1.5.0"
  mv "$tree" "$T/extracted"
  ln -s "$T/clone" "$tree"
  tree_of() { rm "$tree"; ln -s "$1" "$tree"; }
  want 0 "" "archive in a checkout" archive "$T/clone-out"
  logged "the count of commits" "MARKETING_VERSION=1.5.0|CURRENT_PROJECT_VERSION=3.0|"
  touch "$T/clone/app/App/New.swift"; want 18 "changes or new files" "a new file" archive "$dist"
  rm "$T/clone/app/App/New.swift"; echo >> "$T/clone/app/App/A.swift"
  want 18 "the source has changes" "a changed file" archive "$dist"
  AGENT_SIGN_COMMIT=$commit want 18 "changes or new files" "a changed file, and a commit by hand" archive "$dist"
  git -C "$T/clone" checkout -q .
  git clone -q --depth 1 "file://$T/clone" "$T/shallow"
  tree_of "$T/shallow"
  want 18 "Use a full clone" "a shallow clone" archive "$dist"
  want 0 "" "archive-check in a shallow clone" archive-check
  logged "the build number 1" "CURRENT_PROJECT_VERSION=1|"
  rm "$tree"; mv "$T/extracted" "$tree"
fi

# archive-check: no settings, no identity, any Xcode.
store; rm "$env"; echo "     0 valid identities found" > "$T/ctl/identity"
want 0 '"bundle": "com.example.agentsign"' "archive-check" archive-check
logged "unsigned" "CODE_SIGNING_ALLOWED=NO|"
printf 'Xcode 16.4\nBuild version 16F6\n' > "$T/ctl/xcode-version"
want 0 "" "archive-check with an old Xcode" archive-check
if grep -q "warning: Apple takes no app from this Xcode" "$T/out"; then ok "it warns"; else bad "it warns"; fi

# --- The upload. altool is a stand-in here, and nothing leaves this machine.
store
keys="$T/my keys"
mkdir "$keys"
printf -- '-----BEGIN PRIVATE KEY-----\nSECRETKEYTEXT\n-----END PRIVATE KEY-----\n' > "$keys/AuthKey_KEY123.p8"
issuer=12345678-1234-1234-1234-123456789012
export AGENT_SIGN_ASC_KEY_ID=KEY123 AGENT_SIGN_ASC_ISSUER=$issuer API_PRIVATE_KEYS_DIR="$keys" AGENT_SIGN_UPLOAD_SHA256="$hash"
ipa="$dist/AgentSign.ipa"
# The shape of the JSON of Xcode 26, with log lines before it.
uploaded='{"details": {"delivery-uuid": "3d0e58d4-3054-4a58-af9a-4bb63c606726"}, "success-message": "No errors uploading archive"}'
# apple_says <JSON>
apple_says() { printf "Running altool at path '/Applications/Xcode.app'...\n\n2026-10-16 09:35:13.129 ERROR: [ContentDelivery.Uploader.6] The file doesn't exist.\n{ \n%s\n" "$1" > "$T/ctl/altool"; }
# refused <code> <message> <reason> <the code or status of the error below it>
refused() {
  apple_says '{"product-errors": [{"code": '"$1"', "message": "'"$2"'", "user-info": {"NSLocalizedFailureReason": "'"$3"'"},
    "underlying-errors": [{"code": -19241, "message": "'"$2"'", "user-info": {'"$4"'}, "underlying-errors": []}]}]}'
}
not_sent() { is "$1: nothing was sent" "$(grep -c altool "$T/log" || true)" 0; }
apple_says "$uploaded"
want 0 '{"delivery_id":"3d0e58d4-3054-4a58-af9a-4bb63c606726"}' "upload" upload "$ipa"
is "the last line is the JSON of stdout" "$("$T/tree/app/build.sh" upload "$ipa" 2>/dev/null </dev/null)" '{"delivery_id":"3d0e58d4-3054-4a58-af9a-4bb63c606726"}'
logged "with the ID and the versions of the package" "--platform ios --apple-id 1234567890 --bundle-id com.example.agentsign --bundle-version 1234.0 --bundle-short-version-string 1.4.0 --api-key KEY123 --api-issuer $issuer --output-format json"
is "one try" "$(grep -c "altool --upload-package $TMPDIR" "$T/log")" 2
is "it sends the file with consent" "$(shasum -a 256 "$T/sent.ipa" | cut -d ' ' -f 1)" "$hash"
is "the key is not in the arguments" "$(grep -c SECRETKEYTEXT "$T/log" || true)" 0
no_files_left "an upload"

CI=true want 40 "no upload in CI" "in CI" upload "$ipa"; not_sent "in CI"
CI="" want 40 "no upload in CI" "in CI, with an empty value" upload "$ipa"
AGENT_SIGN_UPLOAD_SHA256="" want 40 "no consent" "no hash and no terminal" upload "$ipa"; not_sent "no consent"
AGENT_SIGN_UPLOAD_SHA256=0$hash want 40 "not the one that has consent" "another hash" upload "$ipa"; not_sent "another hash"
cp "$ipa" "$T/changed.ipa"; echo >> "$T/changed.ipa"
want 40 "not the one that has consent" "a changed package" upload "$T/changed.ipa"
want 22 "cannot read" "no package" upload "$T/none.ipa"
rm -rf "$T/dev.app"; fake_app "$T/dev.app"; touch "$T/dev.app/bad"; pack "$T/dev.app" "$T/dev.ipa"
AGENT_SIGN_UPLOAD_SHA256=$(shasum -a 256 "$T/dev.ipa" | cut -d ' ' -f 1) want 22 "no good signature" "a package that fails its check" upload "$T/dev.ipa"; not_sent "a bad package"
echo /Library/Developer/CommandLineTools > "$T/ctl/xcode"
want 10 "no full Xcode" "no Xcode: upload" upload "$ipa"; not_sent "no Xcode"
CI=true want 40 "no upload in CI" "in CI with no Xcode" upload "$ipa"
store
AGENT_SIGN_ASC_KEY_ID="" want 40 "no upload key" "no key ID" upload "$ipa"
AGENT_SIGN_ASC_KEY_ID=../x want 40 "no upload key" "a key ID with a path" upload "$ipa"
AGENT_SIGN_ASC_ISSUER="" want 40 "no upload key" "no issuer" upload "$ipa"
API_PRIVATE_KEYS_DIR="" want 40 "no upload key" "no key folder" upload "$ipa"
API_PRIVATE_KEYS_DIR="$T" want 40 "no upload key for the key ID" "no key file" upload "$ipa"
sed -i.bak /APPLE_ID/d "$env"; want 12 "AGENT_SIGN_APPLE_ID" "no app number" upload "$ipa"
store

refused -19209 "Unable to authenticate." "Unable to authenticate." '"status": "401"'
want 41 "Apple refused the key: Unable to authenticate." "41: the key" upload "$ipa"
apple_says '{"product-errors": [{"code": -19209, "message": "Unable to authenticate.", "userInfo": {"NSLocalizedFailureReason": "Unable to authenticate."}}]}'
want 41 "Unable to authenticate" "41: the JSON of an older Xcode" upload "$ipa"
refused -19232 "The provided entity includes an attribute with a value that has already been used" "The bundle version must be higher than the previously uploaded version: 1234.0." '"code": "ENTITY_ERROR.ATTRIBUTE.INVALID.DUPLICATE", "status": "409"'
want 42 "already has the build number 1234.0" "42: the build number" upload "$ipa"
refused 409 "Validation failed" "CFBundleIdentifier Collision." '"code": "STATE_ERROR.VALIDATION_ERROR", "status": "409"'
want 43 "Apple refused the package: Validation failed. CFBundleIdentifier Collision." "43: the package" upload "$ipa"
refused 504 "Failed to upload part number 8." "HTTP response: gateway timed out. HTTP status code: 504" ''
want 44 "Try again with the same file" "44: Apple is down" upload "$ipa"
refused -1009 "The Internet connection appears to be offline." "" ''
want 44 "Try again with the same file" "44: no network" upload "$ipa"
refused 403 "You do not have required contracts to perform an operation" "" '"code": "FORBIDDEN_ERROR.CONTRACT_NOT_VALID", "status": "403"'
want 45 "waits for the owner" "45: an agreement" upload "$ipa"
refused -1011 "Unable to upload archive." "Failed to load AuthKey file. The file 'AuthKey_KEY123.p8' could not be found in any of these locations: './private_keys'." ''
want 41 "Apple refused the key" "41: no key file" upload "$ipa"
refused -18000 "Could not locate the private key file: AuthKey_KEY123.p8" "" ''
want 41 "Apple refused the key" "41: no key file, in an older Xcode" upload "$ipa"
refused -18000 "Invalid value: the file AuthKey is used by another" "It has a private key." ''
want 43 "Apple refused the package: Invalid value" "43: a package with the word AuthKey" upload "$ipa"
refused -1 "Upload failed." "" '"code": "-1004"'
want 44 "Try again with the same file" "44: a network code in the details" upload "$ipa"
apple_says '{"product-errors": [{"code": -1, "message": "Upload failed.", "underlying-errors": [{"code": -1004, "message": "No."}]}]}'
want 44 "Try again with the same file" "44: a network code in an error below" upload "$ipa"
refused -1 "Upload failed." "Could not connect to the server." ''
want 44 "Try again with the same file" "44: no connection" upload "$ipa"
refused -1200 "An error has occurred" "" ''
want 44 "Try again with the same file" "44: a TLS code" upload "$ipa"
refused -1 "An SSL error has occurred" "" ''
want 44 "Try again with the same file" "44: a TLS text" upload "$ipa"
refused 429 "Rate limit exceeded" "" ''
want 44 "Try again with the same file" "44: too many requests" upload "$ipa"
refused 409 "The value 5000 is too high" "Code 1004 is offline content." '"status": "409"'
want 43 "Apple refused the package" "43: numbers and words that look like a network error" upload "$ipa"

# Answers with another shape, or with none.
no_answer() { want 43 "build.sh: altool gave no answer" "43: $1" upload "$ipa"; }
: > "$T/ctl/altool"; no_answer "no answer from altool"
echo 'xcrun: error: unable to find utility "altool", not a developer tool or in PATH' > "$T/ctl/altool"; no_answer "no altool"
apple_says '{"product-errors": []}'; no_answer "no errors and no success"
python3 -c 'print("{\"product-errors\": [" + "{\"underlying-errors\": [" * 100000 + "]}" * 100000 + "]}")' > "$T/ctl/altool"; want 43 "build.sh: altool gave no answer that build.sh can read" "43: an answer that stops the parser" upload "$ipa"
for e in '["text"]' '"text"' '{"message": "text"}' '[{"message": "text", "user-info": "more"}]' '[{"message": "text", "user-info": ["more"]}]' \
  '[{"message": "text", "underlying-errors": ["more"]}]' '[{"message": "text", "underlying-errors": "more"}]' '[{"message": "text", "underlying-errors": [null, 7]}]'; do
  apple_says '{"product-errors": '"$e"'}'
  want 43 "build.sh: Apple refused the package: text." "43: the errors $e" upload "$ipa"
done
apple_says '{"product-errors": [{}]}'
want 43 "Apple refused the package: No message." "43: an error with no message" upload "$ipa"
apple_says '{"product-errors": [{"message": "text", "underlying-errors": ["The request timed out."]}]}'
want 44 "Try again with the same file" "44: a text as the error below" upload "$ipa"
apple_says '{"details": "3d0e58d4-3054", "success-message": "No errors"}'
want 0 '{"delivery_id":"3d0e58d4-3054"}' "a success with a text as details" upload "$ipa"
for d in null 7.5 '["x"]' '{"delivery-uuid": null}' '{"delivery-uuid": {"a": "b"}}' '"a \"quote\""'; do
  apple_says '{"details": '"$d"', "success-message": "No errors"}'
  want 0 '{"delivery_id":""}' "a success with the details $d" upload "$ipa"
done

refused 1 "Failed to load AuthKey file $keys/AuthKey_KEY123.p8 for $issuer: SECRETKEYTEXT" "" ''
want 41 "Apple refused the key: Failed to load AuthKey file .../AuthKey_....p8 for ...: ..." "the key, its folder, and the issuer are not in the output" upload "$ipa"
if grep -E "SECRETKEYTEXT|my keys|$issuer" "$T/out"; then bad "secrets in the output"; else ok "no secrets in the output"; fi
no_files_left "a refused upload"

# A person at a terminal. typed <exit code> <text of the output> <name> <answer>
apple_says "$uploaded"
typed() {
  local got=0
  : > "$T/log"
  AGENT_SIGN_UPLOAD_SHA256="" python3 -c 'import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[2], sys.argv[2:])
seen, answered = b"", False
while True:
    try:
        part = os.read(fd, 4096)
    except OSError:  # Linux: the program has ended
        break
    if not part:
        break
    seen += part
    if not answered and b"to go on: " in seen:
        os.write(fd, sys.argv[1].encode() + b"\n")
        answered = True
sys.stdout.write(seen.decode())
sys.exit(os.WEXITSTATUS(os.waitpid(pid, 0)[1]))' "$4" "$T/tree/app/build.sh" upload "$ipa" > "$T/out" 2>&1 || got=$?
  if [ "$got" = "$1" ] && grep -qF -- "$2" "$T/out" && grep -qF "This sends the app to Apple" "$T/out" && grep -qF "1.4.0 (1234.0), commit $commit" "$T/out"; then ok "$3"; else bad "$3: exit $got"; fi
}
typed 0 '{"delivery_id"' "a person types the build number" 1234.0
typed 40 "Nothing was sent" "a person types something else" yes; not_sent "something else"

# A stop in the middle.
store; echo 5 > "$T/ctl/slow"
for signal in INT TERM; do
  rm -f "$T/started"
  python3 -c 'import os, signal, subprocess, sys, time
p = subprocess.Popen(sys.argv[3:], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
while p.poll() is None and not os.path.exists(sys.argv[2]):
    time.sleep(0.05)
os.killpg(p.pid, getattr(signal, "SIG" + sys.argv[1]))
sys.exit(p.wait())' $signal "$T/started" "$T/tree/app/build.sh" archive "$T/stopped" || true
  if [ -e "$T/started" ] && [ ! -e "$T/stopped" ]; then ok "$signal stops an archive"; else bad "$signal stops an archive"; fi
  no_files_left "$signal"
done
[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo PASS
