#!/bin/bash
# Tests app/check-app.sh: each rule with an app that breaks it, and the source rule on this repo.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
for tool in python3 unzip; do
  command -v $tool >/dev/null || { echo "SKIP: no $tool here"; exit 0; }
done
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export T HOME="$T/my home" TMPDIR="$T/tmp" PATH="$T/stub:$PATH"
mkdir -p "$T/stub" "$HOME" "$TMPDIR"
# shellcheck source=app/tests/stand-ins.sh
. "$here/tests/stand-ins.sh"
export AGENT_SIGN_TEAM_ID=ABCDE12345 AGENT_SIGN_BUNDLE_ID=com.example.agentsign AGENT_SIGN_APP_GROUP=group.com.example.agentsign

fails=0
# want <exit code> <text of the output> <name> <arguments...>
want() {
  local code=$1 text=$2 name=$3 got=0 out
  shift 3
  out=$("$check" "$@" 2>&1 </dev/null) || got=$?
  if [ "$got" = "$code" ] && [[ "$out" == *"$text"* ]]; then echo "ok: $name"; return; fi
  echo "FAIL: $name: exit $got, want $code with '$text'"; echo "$out"; fails=$((fails + 1))
}
check=$here/check-app.sh
app="$T/my app/AgentSign.app"
service=$app/PlugIns/AgentSignService.appex
content=$app/PlugIns/AgentSignContent.appex
fresh() { rm -rf "$T/my app"; fake_app "$app"; }
# broken <text> <name> <function or command...>: a good app fails after this change, with one line.
broken() {
  local text=$1 name=$2 n
  shift 2
  fresh
  "$@"
  want 22 "$text" "$name" "$app"
  n=$({ "$check" "$app" 2>&1 || true; } | wc -l)
  [ "$n" -eq 1 ] || { echo "FAIL: $name: $n lines, not one"; "$check" "$app" || true; fails=$((fails + 1)); }
}

want 0 "" "the source of this repo has a reason for each API" --source
fresh
want 0 '{"version": "1.4.0", "build": "1234.0", "commit": "0123456789abcdef0123456789abcdef01234567", "release": "1.4.0", "bundle": "com.example.agentsign"}' "a good app" "$app"
pack "$app" "$T/a.ipa"
want 0 '"build": "1234.0"' "a good package" "$T/a.ipa"
[ -z "$(ls -A "$TMPDIR")" ] || { echo "FAIL: temporary files stay"; fails=$((fails + 1)); }
want 2 "check-app.sh <app or ipa>" "no arguments"
want 2 "" "an unknown option" "$app" --fast
want 22 "is not an app" "no app" "$T/none.app"
echo text > "$T/b.ipa"; want 22 "is not a package with one app" "a broken package" "$T/b.ipa"
AGENT_SIGN_TEAM_ID="" want 22 "settings of build.env" "no settings" "$app"

# 1. The versions and the bundle IDs.
broken "AgentSign.app has the bundle ID com.example.other" "another bundle ID" set_key "$app/Info.plist" CFBundleIdentifier '"com.example.other"'
broken "AgentSignService.appex has the bundle ID" "another ID of an extension" set_key "$service/Info.plist" CFBundleIdentifier '"com.example.agentsign.other"'
broken "AgentSignContent.appex has the build 1233.0, and the app has 1234.0" "another build number" set_key "$content/Info.plist" CFBundleVersion '"1233.0"'
broken "has the version 1.3.0" "another version" set_key "$content/Info.plist" CFBundleShortVersionString '"1.3.0"'
broken "has the commit dev" "another commit" set_key "$service/Info.plist" AgentSignCommit '"dev"'
broken "has the release None" "no release" set_key "$service/Info.plist" AgentSignRelease ''
extra() { mkdir "$app/PlugIns/Other.appex"; }
broken "Other.appex is not a part" "one more extension" extra
fresh; rm -r "$service"; want 22 "AgentSignService.appex has the bundle ID None" "an extension is missing" "$app"
# 2. iPhone only, and the privacy manifest.
broken "AgentSignContent.appex is not for iPhone only" "iPad" set_key "$content/Info.plist" UIDeviceFamily '[1, 2]'
broken "AgentSign.app has no good PrivacyInfo" "one reason is missing" set_key "$app/PrivacyInfo.xcprivacy" NSPrivacyAccessedAPITypes '[]'
broken "AgentSign.app has no good PrivacyInfo" "a reason that Apple does not list" set_key "$app/PrivacyInfo.xcprivacy" NSPrivacyAccessedAPITypes \
  '[{"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults", "NSPrivacyAccessedAPITypeReasons": ["CA92.1", "1C8F"]},
    {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategorySystemBootTime", "NSPrivacyAccessedAPITypeReasons": ["35F9.1"]}]'
garbage() { echo no > "$service/PrivacyInfo.xcprivacy"; }
broken "AgentSignService.appex has no good PrivacyInfo" "a broken manifest" garbage
# 3. The settings of the app.
broken "encryption question" "no answer about encryption" set_key "$app/Info.plist" ITSAppUsesNonExemptEncryption ''
broken "encryption question" "the other answer about encryption" set_key "$app/Info.plist" ITSAppUsesNonExemptEncryption true
broken "camera" "no text for the camera" set_key "$app/Info.plist" NSCameraUsageDescription ''
broken "local network" "no text for the local network" set_key "$app/Info.plist" NSLocalNetworkUsageDescription ''
# shellcheck disable=SC2016
broken "has a setting with no value" "a setting that XcodeGen left" set_key "$service/Info.plist" AgentSignKeyPrefix '"${AGENT_SIGN_KEY_PREFIX}"'
broken "asks for development push" "development push" set_key "$app/Info.plist" AgentSignAPNSEnv '"development"'
broken "time of its build" "no build time" set_key "$app/Info.plist" AgentSignBuilt '"0"'
broken "has the app group group.other" "another app group in Info.plist" set_key "$app/Info.plist" AgentSignAppGroup '"group.other"'
# shellcheck disable=SC2016
broken "has a setting with no value" "a setting that Xcode left" set_key "$content/Info.plist" AgentSignRights '"$(AGENT_SIGN_RIGHTS)"'
broken "AgentSignContent.appex has the key prefix com.example.other, and the app has com.example.agentsign" "another key prefix" set_key "$content/Info.plist" AgentSignKeyPrefix '"com.example.other"'
broken "AgentSignService.appex has the extension point com.apple.widgetkit-extension" "another extension point" set_key "$service/Info.plist" NSExtension/NSExtensionPointIdentifier '"com.apple.widgetkit-extension"'
broken "AgentSign.app has no text for Face ID" "no text for Face ID" set_key "$app/Info.plist" NSFaceIDUsageDescription ''
broken "AgentSignContent.appex has no text for Face ID" "no text for Face ID in the extension" set_key "$content/Info.plist" NSFaceIDUsageDescription ''
broken "no launch screen" "no launch screen" set_key "$app/Info.plist" UILaunchScreen ''
broken "no icon" "no name of the icon" set_key "$app/Info.plist" CFBundleIcons/CFBundlePrimaryIcon/CFBundleIconName ''
broken "no icon" "no Assets.car" rm "$app/Assets.car"
broken "no pushes in the background" "no background push" set_key "$app/Info.plist" UIBackgroundModes ''
broken "does not open pairing links" "no URL scheme" set_key "$app/Info.plist" CFBundleURLTypes ''
broken "AgentSignService.appex has no program" "no program" rm "$service/AgentSignService"
# 4. Files that must not leave the Mac.
sample() { printf 'aSAMPLE_ONLY_MARKb' > "$content/AgentSignContent"; }
broken "AgentSignContent has sample code" "sample code" sample
key() { echo x > "$app/AuthKey_1.p8"; }
broken "the package has the file AuthKey_1.p8" "a key" key
settings() { echo x > "$service/build.env"; }
broken "the package has the file build.env" "build.env" settings
broken "the app has the extra code AgentSign.debug.dylib" "the library of a debug build" touch "$app/AgentSign.debug.dylib"
broken "the app has the extra code Tests.xctest" "a test bundle" mkdir "$app/PlugIns/Tests.xctest"
fresh; pack "$app" "$T/a.ipa"; (cd "$T/pack" && echo x > a.p8 && python3 -m zipfile -c "$T/a.ipa" Payload a.p8)
want 22 "the package has the file a.p8" "a key beside the app" "$T/a.ipa"
# 5. The signature.
spoil() { touch "$service/bad"; }
broken "AgentSignService.appex has no good signature" "a bad signature" spoil
signer() { sed -i.bak 's/Apple Distribution/Apple Development/' "$app/signature"; rm "$app/signature.bak"; }
broken "is signed by Apple Development" "a development signature" signer
team() { sed -i.bak 's/^Team.*/TeamIdentifier=ZZZZZ12345/' "$content/signature"; rm "$content/signature.bak"; }
broken "AgentSignContent.appex is not signed by the team" "another team" team
broken "get-task-allow" "a debug right" set_key "$service/entitlements" get-task-allow true
broken "push environment development" "development push in the signature" set_key "$app/entitlements" aps-environment '"development"'
broken "AgentSign.app does not have time-sensitive notifications" "no time-sensitive right" set_key "$app/entitlements" com.apple.developer.usernotifications.time-sensitive ''
broken "bad profile: it does not have time-sensitive notifications" "a profile with no time-sensitive right" set_key "$app/embedded.mobileprovision" Entitlements/com.apple.developer.usernotifications.time-sensitive ''
broken "does not have the keychain group ABCDE12345.com.example.agentsign" "another keychain group" set_key "$content/entitlements" keychain-access-groups '["ABCDE12345.other"]'
broken "does not have the app group" "another app group" set_key "$service/entitlements" com.apple.security.application-groups '["group.other"]'
broken "bad profile: it is not an App Store profile" "a profile with devices" set_key "$app/embedded.mobileprovision" ProvisionedDevices '["0"]'
broken "bad profile: it ends on" "a profile that ends in 6 days" set_key "$service/embedded.mobileprovision" ExpirationDate days:6
broken "bad profile: it is not for com.example.agentsign.content" "the profile of another app" set_key "$content/embedded.mobileprovision" Entitlements/application-identifier '"ABCDE12345.*"'
lost() { rm "$service/embedded.mobileprovision"; }
fresh; lost; want 22 "bad profile: it is missing" "no profile" "$app"
# A release only, and with --unsigned any version and no signature.
rm -rf "$T/my app"; fake_app "$app" 0.0.0 1 dev dev
rm "$app/embedded.mobileprovision" "$service/signature" "$content/entitlements"
want 0 '"version": "0.0.0"' "an unsigned app that is no release" "$app" --unsigned
rm -rf "$T/my app"; fake_app "$app" 0.0.0 1 dev dev
for text in "the version 0.0.0 is not a release" "the build number 1 is not" "the commit dev is not"; do want 22 "$text" "$text" "$app"; done

# 6. The source rule, on a small tree.
tree=$T/tree
core=$tree/AgentSignCore/Sources/AgentSignCore
mkdir -p "$core"
cp "$check" "$tree/"
for d in App Service Content; do mkdir "$tree/$d"; cp "$here/$d/PrivacyInfo.xcprivacy" "$tree/$d/"; echo "import UIKit" > "$tree/$d/A.swift"; done
check=$tree/check-app.sh
echo 'let d = UserDefaults.standard; let t = ProcessInfo.processInfo.systemUptime' > "$core/A.swift"
want 0 "" "the two APIs with a reason" --source
printf '#if os(macOS)\n#if DEBUG\nvar s = stat()\n#endif\nfstat(0, &s)\n#endif\n' > "$core/B.swift"
want 0 "" "code for the Mac only" --source
# With a manifest that names only those two, each other API is a fault.
two='[{"NSPrivacyAccessedAPIType":"NSPrivacyAccessedAPICategoryUserDefaults","NSPrivacyAccessedAPITypeReasons":["CA92.1"]},{"NSPrivacyAccessedAPIType":"NSPrivacyAccessedAPICategorySystemBootTime","NSPrivacyAccessedAPITypeReasons":["35F9.1"]}]'
for d in App Service Content; do set_key "$tree/$d/PrivacyInfo.xcprivacy" NSPrivacyAccessedAPITypes "$two"; done
for line in 'var s = stat()' 'fstat(0, &s)' 'let d = a[.creationDate]' 'let d = a[.modificationDate]' 'r.volumeAvailableCapacity' 'UITextInputMode.activeInputModes' \
  'try u.resourceValues(forKeys: [.contentModificationDateKey])' 'a[.systemFreeSize]'; do
  printf '#if os(macOS)\n#else\n%s\n#endif\n' "$line" > "$core/B.swift"
  want 22 "Sources/AgentSignCore/B.swift:3 uses" "$line" --source
done
rm "$core/B.swift"
set_key "$tree/Service/PrivacyInfo.xcprivacy" NSPrivacyAccessedAPITypes '[]'
want 22 "uses SystemBootTime, and Service/PrivacyInfo.xcprivacy gives no reason" "an extension with no reason" --source
rm "$tree/Content/A.swift" "$core/A.swift"
want 22 "no Swift files for Content" "a source that moved" --source

[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo PASS
