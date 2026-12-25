# shellcheck shell=bash
# For build_test.sh and check_app_test.sh: a stand-in for codesign, and an app that passes the check.
# Source it when $T is a temporary folder and $T/stub is first in PATH.

stub() { { echo '#!/bin/bash'; cat; } > "$T/stub/$1"; chmod 755 "$T/stub/$1"; }

# The stand-in for a signature: the files "signature" and "entitlements" of fake_app. "bad" spoils it.
stub codesign <<'S'
bundle=${*: -1}
case "$1" in
  --verify) [ ! -e "$bundle/bad" ] || { echo "$bundle: a sealed resource is missing" >&2; exit 1; } ;;
  -dvv) cat "$bundle/signature" >&2 ;;
  -d) cat "$bundle/entitlements" ;;
esac
S

# fake_app <app> [version] [build] [commit] [release] [built]
fake_app() {
  python3 -I - "$@" <<'PY'
import datetime, os, plistlib, sys
app = sys.argv[1]
version, build, commit, release, built = (sys.argv[2:] + ["1.4.0", "1234.0", "0123456789abcdef0123456789abcdef01234567", "1.4.0", "1797465600"][len(sys.argv) - 2:])
team, bundle, group = "ABCDE12345", "com.example.agentsign", "group.com.example.agentsign"
reason = lambda name, *r: {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategory" + name, "NSPrivacyAccessedAPITypeReasons": list(r)}
def write(path, value):
    with open(path, "wb") as f:
        plistlib.dump(value, f)
for path, end in ((app, ""), (app + "/PlugIns/AgentSignService.appex", ".service"), (app + "/PlugIns/AgentSignContent.appex", ".content")):
    os.makedirs(path)
    info = {"CFBundleIdentifier": bundle + end, "CFBundleShortVersionString": version, "CFBundleVersion": build, "AgentSignCommit": commit,
            "AgentSignRelease": release, "UIDeviceFamily": [1], "AgentSignAppGroup": group, "AgentSignKeychainGroup": team + "." + bundle,
            "AgentSignKeyPrefix": bundle, "CFBundleExecutable": os.path.basename(path).split(".")[0]}
    rights = {"application-identifier": team + "." + bundle + end, "get-task-allow": False,
              "keychain-access-groups": [team + "." + bundle], "com.apple.security.application-groups": [group]}
    if end != ".service":
        info["NSFaceIDUsageDescription"] = "Approve."
    if end:
        info["NSExtension"] = {"NSExtensionPointIdentifier": "com.apple.usernotifications." + {".service": "service", ".content": "content-extension"}[end]}
    else:
        info.update({"ITSAppUsesNonExemptEncryption": False, "NSLocalNetworkUsageDescription": "Your relay.", "NSCameraUsageDescription": "Your code.",
                     "AgentSignAPNSEnv": "production", "AgentSignBuilt": built,
                     "UILaunchScreen": {}, "UIBackgroundModes": ["remote-notification"], "CFBundleURLTypes": [{"CFBundleURLSchemes": ["agentsign"]}],
                     "CFBundleIcons": {"CFBundlePrimaryIcon": {"CFBundleIconName": "AppIcon"}}})
        rights.update({"aps-environment": "production", "com.apple.developer.usernotifications.time-sensitive": True})
        open(app + "/Assets.car", "w").close()
    write(path + "/Info.plist", info)
    write(path + "/entitlements", rights)
    open(path + "/" + info["CFBundleExecutable"], "w").close()
    write(path + "/PrivacyInfo.xcprivacy", {"NSPrivacyAccessedAPITypes": [reason("UserDefaults", "1C8F.1", "CA92.1"), reason("SystemBootTime", "35F9.1"), reason("FileTimestamp", "C617.1")]})
    with open(path + "/signature", "w") as f:
        f.write("Authority=Apple Distribution: A Name (%s)\nAuthority=Apple Root CA\nTeamIdentifier=%s\n" % (team, team))
    # A profile is a signed message around a property list.
    profile = plistlib.dumps({"Name": "Store" + end, "UUID": "0000" + end, "TeamIdentifier": [team], "ApplicationIdentifierPrefix": [team], "Entitlements": rights,
                              "DeveloperCertificates": [b"certificate"], "ExpirationDate": datetime.datetime.now() + datetime.timedelta(days=300)})
    with open(path + "/embedded.mobileprovision", "wb") as f:
        f.write(b"0\x82\x01" + profile + b"\x00\xff")
PY
}

# set_key <plist> <key>[/<key>...] <value as JSON, or nothing to remove the key>
set_key() {
  python3 -I - "$@" <<'PY'
import json, plistlib, sys
path, keys, value = sys.argv[1], sys.argv[2].split("/"), sys.argv[3]
data = open(path, "rb").read()
start, end = data.find(b"<?xml"), data.find(b"</plist>") + 8
top = d = plistlib.loads(data[start:end])
for k in keys[:-1]:
    d = d[k]
d.pop(keys[-1], None)
if value.startswith("days:"):
    import datetime
    d[keys[-1]] = datetime.datetime.now() + datetime.timedelta(days=int(value[5:]))
elif value:
    d[keys[-1]] = json.loads(value)
open(path, "wb").write(data[:start] + plistlib.dumps(top) + data[end:])
PY
}

# pack <app> <ipa>
pack() {
  rm -rf "$T/pack" "$2"
  mkdir -p "$T/pack/Payload"
  cp -R "$1" "$T/pack/Payload/AgentSign.app"
  (cd "$T/pack" && python3 -m zipfile -c "$2" Payload)
}
