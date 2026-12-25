#!/bin/bash
# Checks an Agent Sign app before it can go to App Store Connect. app/build.sh runs it.
#   app/check-app.sh <app or ipa>              the signed app, with its profiles and entitlements
#   app/check-app.sh <app or ipa> --unsigned   the same without the checks of the signature
#   app/check-app.sh --profiles                the three profiles that build.env names, on this Mac
#   app/check-app.sh --source                  the source: each API that needs a reason has one
# The first two forms run the source check too. The settings come from the environment, as build.sh
# exports them. A good app gives one line of JSON on stdout: version, build, commit, release, bundle.
# Each failure is one line on stderr, and the exit code is then 22. 2: wrong arguments.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
mode=app target=""
case "${1:-}" in
  --source|--profiles) mode=${1#--}; [ $# = 1 ] || mode="" ;;
  ''|-*) mode="" ;;
  *)
    target=$1
    [ "${2:-}" != --unsigned ] || mode=unsigned
    [ $# = 1 ] || { [ $# = 2 ] && [ $mode = unsigned ]; } || mode="" ;;
esac
[ -n "$mode" ] || { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

exec python3 -I - "$here" "$mode" "$target" <<'PY'
import datetime, glob, hashlib, json, os, plistlib, re, signal, subprocess, sys, tempfile

here, mode, target = sys.argv[1:]
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))  # so that the temporary folder goes
problems = []
bad = problems.append
bundle = os.environ.get("AGENT_SIGN_BUNDLE_ID", "")
team = os.environ.get("AGENT_SIGN_TEAM_ID", "")
group = os.environ.get("AGENT_SIGN_APP_GROUP", "")
# The folder of the source, the bundle ID, and the setting with the name of the profile.
parts = [("App", bundle, "AGENT_SIGN_PROFILE_APP"), ("Service", bundle + ".service", "AGENT_SIGN_PROFILE_SERVICE"),
         ("Content", bundle + ".content", "AGENT_SIGN_PROFILE_CONTENT")]


def plist(data):
    try:
        d = plistlib.loads(data)
    except Exception:  # plistlib has no one error for a broken file
        return {}
    return d if isinstance(d, dict) else {}


def read(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return b""


def run(*command):
    r = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return r.returncode, r.stdout, r.stderr.decode(errors="replace")


# --- The source: Apple's list of APIs that need a reason in the privacy manifest.
API = {
    "UserDefaults": r"UserDefaults|AppStorage",
    "SystemBootTime": r"systemUptime|mach_absolute_time",
    "FileTimestamp": r"\.(creation|modification|fileModification|contentModification)Date|\b[fl]?stat(at)?\(|getattrlist",
    "DiskSpace": r"volumeAvailableCapacity|volumeTotalCapacity|systemFreeSize|\.systemSize|\bf?statv?fs\(",
    "ActiveKeyboards": r"activeInputModes",
}
# The reasons that Apple takes from an app. It refuses a package with any other text.
REASONS = {
    "UserDefaults": {"CA92.1", "1C8F.1", "AC6B.1"},
    "SystemBootTime": {"35F9.1", "8FFB.1", "3D61.1"},
    "FileTimestamp": {"DDA9.1", "C617.1", "3B52.1"},
    "DiskSpace": {"85F4.1", "E174.1", "7D9E.1", "B728.1"},
    "ActiveKeyboards": {"3EC4.1", "54BD.1"},
}
PREFIX = "NSPrivacyAccessedAPICategory"


def reasons(manifest):
    found = set()
    for d in plist(read(manifest)).get("NSPrivacyAccessedAPITypes", []):
        name, given = d.get("NSPrivacyAccessedAPIType", "").replace(PREFIX, ""), d.get("NSPrivacyAccessedAPITypeReasons")
        if given and set(given) <= REASONS.get(name, set()):
            found.add(name)
    return found


def check_source():
    core = os.path.join(here, "AgentSignCore/Sources/AgentSignCore")
    for folder, _, _ in parts:
        declared = reasons(os.path.join(here, folder, "PrivacyInfo.xcprivacy"))
        files = [f for d in (core, os.path.join(here, folder)) for f in glob.glob(d + "/**/*.swift", recursive=True)]
        if not files:
            bad("no Swift files for " + folder)
        for f in sorted(files):
            blocks = []  # one entry for each open #if. True: only the Mac compiles it.
            for n, line in enumerate(read(f).decode(errors="replace").splitlines(), 1):
                word = line.split()
                if word[:1] == ["#if"]:
                    blocks.append(word[1:] == ["os(macOS)"])
                elif word[:1] in (["#else"], ["#elseif"]) and blocks:
                    blocks[-1] = False
                elif word[:1] == ["#endif"] and blocks:
                    blocks.pop()
                if any(blocks):
                    continue
                for name, pattern in API.items():
                    if name not in declared and re.search(pattern, line):
                        bad("%s:%d uses %s, and %s/PrivacyInfo.xcprivacy gives no reason" % (os.path.relpath(f, here), n, name, folder))


# --- The profiles.
TIME_SENSITIVE = "com.apple.developer.usernotifications.time-sensitive"


def profile(path):
    data = read(path)  # a signed message around a property list
    start, end = data.find(b"<?xml"), data.find(b"</plist>")
    return plist(data[start:end + 8]) if 0 <= start < end else {}


def check_profile(p, bid):
    """The reasons why the profile does not fit, as one text, or an empty text."""
    e = p.get("Entitlements", {})
    prefix = (p.get("ApplicationIdentifierPrefix") or [""])[0]
    why = []
    if team not in p.get("TeamIdentifier", []):
        why.append("it is not of the team " + team)
    if e.get("application-identifier") != prefix + "." + bid:
        why.append("it is not for " + bid)
    if "ProvisionedDevices" in p or p.get("ProvisionsAllDevices"):
        why.append("it is not an App Store profile")
    if group not in e.get("com.apple.security.application-groups", []):
        why.append("it does not have the app group " + group)
    if bid == bundle and e.get("aps-environment") != "production":
        why.append("it does not have production push")
    if bid == bundle and not e.get(TIME_SENSITIVE):
        why.append("it does not have time-sensitive notifications")
    ends = p.get("ExpirationDate")
    if not isinstance(ends, datetime.datetime) or ends < datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) + datetime.timedelta(days=7):
        why.append("it ends on %s" % (ends or "no date"))
    return ", ".join(why)


def check_profiles():
    home = os.path.expanduser("~/Library/")
    paths = [f for d in ("Developer/Xcode/UserData", "MobileDevice") for f in glob.glob(home + d + "/Provisioning Profiles/*.mobileprovision")]
    known = [profile(f) for f in paths]
    identities = run("security", "find-identity", "-v", "-p", "codesigning")[1].decode(errors="replace").upper()
    for _, bid, setting in parts:
        name = os.environ.get(setting, "")
        if not name:
            bad("build.env does not set " + setting)
            continue
        why = 'this Mac has no profile "%s"' % name
        for p in known:
            if name in (p.get("Name"), p.get("UUID")):
                why = check_profile(p, bid)
                if not why and not any(hashlib.sha1(c).hexdigest().upper() in identities for c in p.get("DeveloperCertificates", [])):
                    why = "this Mac does not have its certificate"
                if not why:
                    break
                why = 'the profile "%s" does not fit: %s' % (name, why)
        if why:
            bad(why)


# --- The app.
def check_signature(path, name, bid, info):
    code, _, text = run("codesign", "--verify", "--strict", path)
    if code:
        bad(name + " has no good signature: " + " ".join(text.split()))
    text = run("codesign", "-dvv", path)[2]
    first = re.search(r"^Authority=(.*)$", text, re.M)
    if not first or not first.group(1).startswith("Apple Distribution"):
        bad("%s is signed by %s, not by Apple Distribution" % (name, first.group(1) if first else "nobody"))
    if not re.search("^TeamIdentifier=%s$" % re.escape(team), text, re.M):
        bad("%s is not signed by the team %s" % (name, team))
    e = plist(run("codesign", "-d", "--entitlements", "-", "--xml", path)[1])
    p = profile(os.path.join(path, "embedded.mobileprovision"))
    keychain = "%s.%s" % ((p.get("ApplicationIdentifierPrefix") or [""])[0], bundle)
    if e.get("get-task-allow"):
        bad(name + " lets a debugger in (get-task-allow)")
    if bid == bundle and e.get("aps-environment") != "production":
        bad("%s has the push environment %s, not production" % (name, e.get("aps-environment")))
    if bid == bundle and not e.get(TIME_SENSITIVE):
        bad(name + " does not have time-sensitive notifications")
    if e.get("keychain-access-groups") != [keychain] or info.get("AgentSignKeychainGroup") != keychain:
        bad("%s does not have the keychain group %s" % (name, keychain))
    if e.get("com.apple.security.application-groups") != [group]:
        bad("%s does not have the app group %s" % (name, group))
    why = check_profile(p, bid) if p else "it is missing"
    if why:
        bad("%s has a bad profile: %s" % (name, why))


POINTS = {"App": None, "Service": "com.apple.usernotifications.service", "Content": "com.apple.usernotifications.content-extension"}


def check_app(app, package):
    expect = {bid: os.path.join(app, "PlugIns", "AgentSign%s.appex" % f) if bid != bundle else app for f, bid, _ in parts}
    found = {app} | set(glob.glob(app + "/**/*.appex", recursive=True))
    for path in sorted(found - set(expect.values())):
        bad("%s is not a part of Agent Sign" % os.path.basename(path))
    keys = {"version": "CFBundleShortVersionString", "build": "CFBundleVersion", "commit": "AgentSignCommit", "release": "AgentSignRelease"}
    main = plist(read(os.path.join(app, "Info.plist")))
    result = {k: str(main.get(v, "")) for k, v in keys.items()}
    for folder, bid, _ in parts:
        path = expect[bid]
        name = os.path.basename(path)
        info = plist(read(os.path.join(path, "Info.plist")))
        if info.get("CFBundleIdentifier") != bid:
            bad("%s has the bundle ID %s, not %s" % (name, info.get("CFBundleIdentifier"), bid))
        for k, v in keys.items():
            if not info.get(v) or info.get(v) != result[k]:
                bad("%s has the %s %s, and the app has %s" % (name, k, info.get(v), result[k] or "none"))
        if info.get("UIDeviceFamily") != [1]:
            bad(name + " is not for iPhone only (UIDeviceFamily)")
        if info.get("AgentSignAppGroup") != group:
            bad("%s has the app group %s, not %s" % (name, info.get("AgentSignAppGroup"), group))
        if re.search(r"\$[{(]", str(info)):
            bad(name + " has a setting with no value in its Info.plist")
        elif info.get("AgentSignKeyPrefix") != main.get("AgentSignKeyPrefix"):
            bad("%s has the key prefix %s, and the app has %s" % (name, info.get("AgentSignKeyPrefix"), main.get("AgentSignKeyPrefix")))
        if not os.path.isfile(os.path.join(path, str(info.get("CFBundleExecutable")))):
            bad(name + " has no program (CFBundleExecutable)")
        point = info.get("NSExtension", {}).get("NSExtensionPointIdentifier")
        if point != POINTS[folder]:
            bad("%s has the extension point %s, not %s" % (name, point, POINTS[folder]))
        if folder != "Service" and not info.get("NSFaceIDUsageDescription"):
            bad(name + " has no text for Face ID (NSFaceIDUsageDescription)")
        if reasons(os.path.join(path, "PrivacyInfo.xcprivacy")) != {"UserDefaults", "SystemBootTime", "FileTimestamp"}:
            bad(name + " has no good PrivacyInfo.xcprivacy")
        if mode == "app":
            check_signature(path, name, bid, info)
    if main.get("ITSAppUsesNonExemptEncryption") is not False:
        bad("the app does not answer the encryption question (ITSAppUsesNonExemptEncryption)")
    if not main.get("NSCameraUsageDescription"):
        bad("the app has no text for the camera (NSCameraUsageDescription)")
    if not main.get("NSLocalNetworkUsageDescription"):
        bad("the app has no text for the local network (NSLocalNetworkUsageDescription)")
    if "UILaunchScreen" not in main:  # Apple refuses an app from the iOS 27 SDK without it (ITMS-90870)
        bad("the app has no launch screen (UILaunchScreen)")
    icon = main.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {}).get("CFBundleIconName")
    if not icon or not os.path.isfile(os.path.join(app, "Assets.car")):
        bad("the app has no icon (CFBundleIconName, Assets.car)")
    if "remote-notification" not in main.get("UIBackgroundModes", []):
        bad("the app gets no pushes in the background (UIBackgroundModes)")
    if not any(t.get("CFBundleURLSchemes") for t in main.get("CFBundleURLTypes", [])):
        bad("the app does not open pairing links (CFBundleURLTypes)")
    if main.get("AgentSignAPNSEnv") != "production":
        bad("the app asks for %s push, not production" % main.get("AgentSignAPNSEnv"))
    if not re.match(r"[1-9][0-9]*$", str(main.get("AgentSignBuilt"))):
        bad("the app does not know the time of its build (AgentSignBuilt)")
    if mode == "app":
        if not re.match(r"[0-9]+(\.[0-9]+){0,2}$", result["version"]) or result["version"] == "0.0.0":
            bad("the version %s is not a release" % result["version"])
        if not re.match(r"[1-9][0-9]{0,8}\.[0-9]{1,4}$", result["build"]):
            bad("the build number %s is not <commits>.<rebuild>" % result["build"])
        if not re.match(r"[0-9a-f]{40}$", result["commit"]):
            bad("the commit %s is not a commit ID" % result["commit"])
    # The app links its own code into its programs, so other code is from a debug build or a test.
    for folder, folders, files in os.walk(app):
        for f in folders + files:
            if f.endswith((".dylib", ".framework", ".xctest", ".dSYM")):
                bad("the app has the extra code " + f)
    for folder, _, files in os.walk(package):
        for f in files:
            if f.endswith(".p8") or f.startswith("build.env"):
                bad("the package has the file " + f)
            elif b"SAMPLE_ONLY_MARK" in read(os.path.join(folder, f)):
                bad("%s has sample code" % f)
    return dict(result, bundle=bundle)


def check_target():
    if not target.endswith(".ipa"):
        path = target.rstrip("/")
        return check_app(path, path) if os.path.isfile(path + "/Info.plist") else bad("%s is not an app" % target)
    with tempfile.TemporaryDirectory() as tmp:
        code, _, _ = run("unzip", "-q", target, "-d", tmp)
        apps = glob.glob(tmp + "/Payload/*")
        if code or len(apps) != 1 or not apps[0].endswith(".app"):
            return bad("%s is not a package with one app" % target)
        return check_app(apps[0], tmp)


if mode == "profiles":
    check_profiles()
else:
    check_source()
    if mode != "source":
        if bundle and team and group:
            answer = check_target()
        else:
            bad("the settings of build.env are missing. Run app/build.sh check")
for line in problems:
    print("check-app.sh: " + line, file=sys.stderr)
if problems:
    sys.exit(22)
if mode in ("app", "unsigned"):
    print(json.dumps(answer))
PY
