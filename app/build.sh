#!/bin/bash
# Builds the Agent Sign iOS app with the per-developer settings from one dotfile.
#   app/build.sh [build]         signed build for a generic iOS device (default)
#   app/build.sh install         signed build for $AGENT_SIGN_DEVICE, then install it on that iPhone
#   app/build.sh sim             unsigned build for the iOS Simulator (CI). With no dotfile, it uses
#                                the values in build.env.example.
#   app/build.sh ui              the UI tests, on the simulator $AGENT_SIGN_SIMULATOR (default: iPhone 17).
#                                $AGENT_SIGN_UI_RESULT is the path of the result bundle. GALLERY_ONLY,
#                                GALLERY_LOOKS, GALLERY_SIZE, and GALLERY_STRICT: see app/UITests.
#   app/build.sh ui-build        only builds the UI tests
#   app/build.sh package <dir>   signed build of the tree that this script is in, at low priority.
#                                It writes <dir>/AgentSign.app. The desk's updater uses it.
#   app/build.sh deploy <app>    install a built AgentSign.app on $AGENT_SIGN_DEVICE
# For TestFlight and the App Store:
#   app/build.sh archive <dir>   signed for the App Store. It writes <dir>/AgentSign.ipa and
#                                <dir>/build.json when the app passes check-app.sh. It uploads nothing.
#   app/build.sh archive-check   the same build, unsigned, with the values in build.env.example (CI)
#   app/build.sh check <app or ipa> [--unsigned]   run check-app.sh with the settings
#   app/build.sh upload <ipa>    check the package, then send it to App Store Connect. A person types
#                                the build number at a terminal, or $AGENT_SIGN_UPLOAD_SHA256 has the hash
#                                of the file. The key: $AGENT_SIGN_ASC_KEY_ID, $AGENT_SIGN_ASC_ISSUER, and
#                                AuthKey_<key ID>.p8 in $API_PRIVATE_KEYS_DIR. It prints {"delivery_id":"..."}.
# The build number is <commits>.<rebuild>. $AGENT_SIGN_BUILD sets it for a tree with no history, and
# $AGENT_SIGN_REBUILD sets the part after the period.
# Extra arguments of build, install, sim, ui, ui-build, and package go to xcodebuild, for example:
#   app/build.sh build -configuration Release
# Settings: ~/.config/agent-sign/build.env, or the file in $AGENT_SIGN_BUILD_ENV. See build.env.example.
# Only an upload at a terminal asks a question. After a failure, the last line of stderr is "build.sh: <reason>". Exit codes:
#   2   wrong arguments                   20  the build failed
#   10  no full Xcode                     21  the app is not an Agent Sign app with a good signature
#   11  no XcodeGen                       30  the iPhone is away
#   12  no build.env, or a bad value      31  the iPhone is locked
#   13  build.env names no iPhone         32  Developer Mode is off on the iPhone
#   14  no identity to sign with          33  the install on the iPhone failed
#   15  no Apple Distribution identity    40  no consent for the upload, or no upload key
#   16  a profile is missing or bad       41  Apple refused the key
#   17  Xcode is older than 26            42  Apple already has this build number
#   18  no release version, or no         43  Apple refused the package
#       build number                      44  no answer from Apple. Try again with the same file
#   22  the app failed its check          45  an agreement in App Store Connect waits for the owner
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
die() { local code=$1; shift; echo "build.sh: $*" >&2; exit "$code"; }
cmd=${1:-build}
[ $# -gt 0 ] && shift
target=""
case "$cmd" in
  build|install|sim|ui|ui-build|archive-check) ;;
  package|deploy|archive|check|upload)
    [ -n "${1:-}" ] || die 2 "$cmd needs a path"
    target=$1
    shift
    case "$target" in /*) ;; *) target=$PWD/$target ;; esac ;;
  -h|--help|help) sed -n '2,41p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die 2 "unknown command '$cmd' (use build, install, sim, ui, ui-build, package, deploy, archive, archive-check, check, or upload)" ;;
esac
case "$cmd" in
  deploy) [ $# = 0 ] || die 2 "deploy takes one app" ;;
  archive|upload) [ $# = 0 ] || die 2 "$cmd takes one path" ;;
  archive-check) [ $# = 0 ] || die 2 "archive-check takes no arguments" ;;
  check) [ $# = 0 ] || [ "$*" = --unsigned ] || die 2 "check takes one path and --unsigned" ;;
esac
# An upload needs a person or the desk, so it never runs in CI.
[ "$cmd" != upload ] || [ -z "${CI+x}" ] || die 40 "no upload in CI"

tmp=""
trap '[ -z "$tmp" ] || rm -rf "$tmp"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

envfile=${AGENT_SIGN_BUILD_ENV:-$HOME/.config/agent-sign/build.env}
[ "$cmd" != archive-check ] || envfile="$here/build.env.example"
if [ ! -f "$envfile" ]; then
  if [ "$cmd" = sim ] || [ "$cmd" = ui ] || [ "$cmd" = ui-build ]; then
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
profiles="AGENT_SIGN_PROFILE_APP AGENT_SIGN_PROFILE_SERVICE AGENT_SIGN_PROFILE_CONTENT"
unset AGENT_SIGN_TEAM_ID AGENT_SIGN_BUNDLE_ID AGENT_SIGN_APP_GROUP AGENT_SIGN_KEY_PREFIX AGENT_SIGN_URL_SCHEME AGENT_SIGN_DEVICE
# XcodeGen leaves ${NAME} in the project when NAME is not set, so these are at least empty.
for v in AGENT_SIGN_APPLE_ID $profiles; do export "$v="; done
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
    AGENT_SIGN_APPLE_ID|AGENT_SIGN_PROFILE_APP|AGENT_SIGN_PROFILE_SERVICE|AGENT_SIGN_PROFILE_CONTENT) ;;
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

# check_app <app or ipa> [--unsigned]: stops when it fails. Then $info has the versions, as JSON.
check_app() {
  if ! info=$("$here/check-app.sh" "$@" 2>"$tmp/problems"); then
    cat "$tmp/problems" >&2
    die 22 "the check failed: $(sed -n '1s/^check-app.sh: //p' "$tmp/problems")"
  fi
}
case "$cmd" in archive|archive-check|check|upload) tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-sign.XXXXXX") ;; esac
if [ "$cmd" = check ]; then
  check_app "$target" "$@"
  echo "$info"
  exit 0
fi

# --- Preconditions, the same for each command that needs them.
case "$(xcode-select -p 2>/dev/null || true)" in
  ''|*CommandLineTools*) die 10 "no full Xcode is selected. Install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app" ;;
esac
xcode=$(xcodebuild -version 2>/dev/null) || die 10 "xcodebuild does not run. Open Xcode one time"
xcode=$(sed -n -e '1s/^Xcode //p' -e 's/^Build version \(.*\)/(\1)/p' <<<"$xcode" | tr '\n' ' ' | sed 's/ $//')

if [ "$cmd" = upload ]; then
  key_id=${AGENT_SIGN_ASC_KEY_ID:-} issuer=${AGENT_SIGN_ASC_ISSUER:-} want=${AGENT_SIGN_UPLOAD_SHA256:-}
  [ -n "$want" ] || { [ -t 0 ] && [ -t 2 ]; } || die 40 "no consent. Run the upload at a terminal, or from Agent Sign Desk"
  [[ "$key_id" =~ ^[A-Za-z0-9]+$ && "$issuer" =~ ^[A-Fa-f0-9-]+$ && "${API_PRIVATE_KEYS_DIR:-}" == /* ]] ||
    die 40 "no upload key. Set AGENT_SIGN_ASC_KEY_ID, AGENT_SIGN_ASC_ISSUER, and API_PRIVATE_KEYS_DIR"
  [ -r "$API_PRIVATE_KEYS_DIR/AuthKey_$key_id.p8" ] || die 40 "no upload key for the key ID"
  [[ "$AGENT_SIGN_APPLE_ID" =~ ^[0-9]+$ ]] || die 12 "AGENT_SIGN_APPLE_ID in $envfile must be the number of the app in App Store Connect"
  # Everything from here on is about this copy, so nobody can change the file after the check.
  ipa=$tmp/AgentSign.ipa
  cp "$target" "$ipa" || die 22 "cannot read $target"
  hash=$(shasum -a 256 "$ipa" | cut -d ' ' -f 1)
  [ -z "$want" ] || [ "$want" = "$hash" ] || die 40 "the package is not the one that has consent"
  check_app "$ipa"
  fields=$(python3 -I -c 'import json, sys
d = json.loads(sys.argv[1])
print(d["version"], d["build"], d["commit"])' "$info")
  read -r version build commit <<<"$fields"
  if [ -z "$want" ]; then
    printf 'Agent Sign %s (%s), commit %s\nThis sends the app to Apple. Type the build number to go on: ' "$version" "$build" "$commit" >&2
    read -r answer || answer=""
    [ "$answer" = "$build" ] || die 40 "no consent. Nothing was sent"
  fi
  echo "build.sh: sends Agent Sign $version ($build) to App Store Connect" >&2
  # altool looks for a key in the current folder first.
  cd "$tmp"
  export API_PRIVATE_KEYS_DIR
  xcrun altool --upload-package "$ipa" --platform ios --apple-id "$AGENT_SIGN_APPLE_ID" --bundle-id "$AGENT_SIGN_BUNDLE_ID" \
    --bundle-version "$build" --bundle-short-version-string "$version" \
    --api-key "$key_id" --api-issuer "$issuer" --output-format json </dev/null >"$tmp/altool" 2>&1 || true
  # altool can exit with 0 after a failure, so only its JSON counts. The first line of the result is
  # the exit code. The second is the delivery ID or the reason, without the key, its folder, or the issuer.
  python3 -I - "$tmp/altool" "$API_PRIVATE_KEYS_DIR" "$key_id" "$issuer" >"$tmp/result" <<'PY' || printf '43\naltool gave no answer that build.sh can read\n' >"$tmp/result"
import json, re, sys
path, folder, key_id, issuer = sys.argv[1:]
text = open(path, errors="replace").read()
answer = {}
for m in re.finditer(r"^\{", text, re.M):  # log lines can stand before the JSON
    try:
        d = json.JSONDecoder().raw_decode(text, m.start())[0]
    except ValueError:
        continue
    if "product-errors" in d or "success-message" in d:
        answer = d
# Apple does not document the shapes, so each value can be of another type.
errors = answer.get("product-errors") or []
if not isinstance(errors, list):
    errors = [errors]
if answer.get("success-message") and not errors:
    details = answer.get("details")
    delivery = details.get("delivery-uuid") if isinstance(details, dict) else details
    print(0)
    print(delivery if isinstance(delivery, str) and re.fullmatch(r"[0-9A-Za-z-]+", delivery) else "")
    sys.exit()

def fields(e):
    if not isinstance(e, dict):
        e = {"message": e}
    info = e.get("user-info") or e.get("userInfo") or {}
    return e, info if isinstance(info, dict) else {"NSLocalizedFailureReason": info}

def flat(e):
    e, info = fields(e)
    own = ["code=%s" % e.get("code"), e.get("message"), info.get("NSLocalizedFailureReason"), info.get("NSUnderlyingError")]
    own += ["%s=%s" % (k, info.get(k)) for k in ("code", "iris-code", "status")]
    below = e.get("underlying-errors") or []
    return " ".join([str(s) for s in own if s] + [flat(u) for u in (below if isinstance(below, list) else [below])])

rules = [
    (45, r"AGREEMENTS_MISSING|CONTRACT_NOT_VALID|required contracts"),
    (42, r"ATTRIBUTE\.INVALID\.DUPLICATE.*bundle version|bundle version.*ATTRIBUTE\.INVALID\.DUPLICATE|Redundant Binary Upload"),
    (41, r"-19209\b|[Uu]nable to authenticate|NOT_AUTHORIZED|status=40[13]\b|FORBIDDEN"
         r"|Failed to load AuthKey|Could not locate the private key file|AuthKey_\w+\.p8\W+(could not be found|has no authentication key)"),
    (44, r"NSURLErrorDomain|code=-(1001|1003|1004|1005|1009|1200)\b|(code=|status=|status code: )(429|5\d\d)\b"
         r"|timed out|appears to be offline|connection was lost|[Cc]ould not connect to the server|SSL error"),
]
whole = " ".join((" ".join(flat(e) for e in errors) or text).split())
print(next((code for code, rule in rules if re.search(rule, whole)), 43))
first, info = fields((errors or ["altool gave no answer"])[0])
reason = " ".join(("%s. %s" % (first.get("message") or "No message", info.get("NSLocalizedFailureReason") or "")).split())
try:
    secrets = open("%s/AuthKey_%s.p8" % (folder, key_id)).read().split("\n")
except OSError:
    secrets = []
for s in secrets + [folder, issuer, key_id]:
    if s:
        reason = reason.replace(s, "...")
print(reason[:400])
PY
  { read -r code; read -r text; } <"$tmp/result"
  case "$code" in
    0) echo "{\"delivery_id\":\"$text\"}"; exit 0 ;;
    41) die 41 "Apple refused the key: $text" ;;
    42) die 42 "Apple already has the build number $build: $text" ;;
    44) die 44 "Apple could not be reached. Try again with the same file: $text" ;;
    45) die 45 "an agreement in App Store Connect waits for the owner: $text" ;;
    *)
      case "$text" in "altool gave no answer"*) die 43 "$text" ;; esac
      die 43 "Apple refused the package: $text" ;;
  esac
fi

case "$cmd" in
  archive|archive-check)
    echo "build.sh: Xcode $xcode"
    major=${xcode%%[!0-9]*}
    if [ "${major:-0}" -lt 26 ]; then
      [ "$cmd" = archive-check ] || die 17 "Apple takes no app from Xcode $xcode. Install Xcode 26 or later"
      echo "build.sh: warning: Apple takes no app from this Xcode. An upload needs Xcode 26 or later"
    fi ;;
esac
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
if [ "$cmd" = archive ]; then
  security find-identity -v -p codesigning 2>/dev/null | grep -F '"Apple Distribution: ' | grep -F "($AGENT_SIGN_TEAM_ID)" >/dev/null ||
    die 15 "this Mac has no Apple Distribution identity for the team $AGENT_SIGN_TEAM_ID"
  "$here/check-app.sh" --profiles 2>"$tmp/problems" || {
    cat "$tmp/problems" >&2
    die 16 "$(sed -n '1s/^check-app.sh: //p' "$tmp/problems")"
  }
fi
echo "build.sh: team $AGENT_SIGN_TEAM_ID, bundle $AGENT_SIGN_BUNDLE_ID, group $AGENT_SIGN_APP_GROUP, key prefix $AGENT_SIGN_KEY_PREFIX"
version=$("$here/../relay/deploy/version.sh")
{ read -r release; read -r commit; read -r number; } <<<"$version"
# The build number: the count of commits, and the number of the rebuild. A shallow clone has no count.
root=$(cd "$here/.." && pwd -P)
[ "$(git -C "$root" rev-parse --show-toplevel 2>/dev/null || true)" = "$root" ] && checkout=1 || checkout=""
build=${AGENT_SIGN_BUILD:-}
if [ -z "$build" ] && [ -n "$checkout" ] && [ "$(git -C "$root" rev-parse --is-shallow-repository)" = false ]; then
  build=$(git -C "$root" rev-list --count HEAD).0
fi
[ -z "$build" ] || [ -z "${AGENT_SIGN_REBUILD:-}" ] || build=${build%.*}.$AGENT_SIGN_REBUILD
[[ -z "$build" || "$build" =~ ^[1-9][0-9]{0,8}\.[0-9]{1,4}$ ]] || die 18 "the build number '$build' is not <commits>.<rebuild>"
if [ "$cmd" = archive ]; then
  [ "$number" != 0.0.0 ] || die 18 "the release '$release' is not a version for the App Store"
  [ "$commit" != dev ] || die 18 "the source has changes, or its commit is not known"
  # version.sh does not look at new files, but XcodeGen adds them to the app.
  if [ -n "$checkout" ] && { [ "$commit" != "$(git -C "$root" rev-parse HEAD)" ] || [ -n "$(git -C "$root" status --porcelain)" ]; }; then
    die 18 "the source has changes or new files (git status)"
  fi
  [ -n "$build" ] || die 18 "this source has no history for a build number. Use a full clone, or set AGENT_SIGN_BUILD"
fi
build=${build:-1}
built=$(date +%s)
echo "build.sh: release $release, build $build, commit $commit"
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
settings=(MARKETING_VERSION="$number" CURRENT_PROJECT_VERSION="$build" AGENT_SIGN_RELEASE="$release"
  AGENT_SIGN_COMMIT="$commit" AGENT_SIGN_BUILT="$built")
# xcb <destination> [arguments]: one build, with the version of this tree.
scheme=AgentSign action=build
xcb() {
  local destination=$1
  shift
  "${low[@]}" xcodebuild -project AgentSign.xcodeproj -scheme "$scheme" -derivedDataPath "$dd" -destination "$destination" \
    "${settings[@]}" "$@" "$action" </dev/null ||
    die 20 "the $action failed"
}
# make_archive [arguments]: the archive for the App Store, from a clean build. It never changes the
# developer account, so it has no -allowProvisioningUpdates.
make_archive() {
  "${low[@]}" xcodebuild archive -project AgentSign.xcodeproj -scheme AgentSign -configuration Store -derivedDataPath "$tmp/dd" \
    -destination 'generic/platform=iOS' -archivePath "$tmp/AgentSign.xcarchive" "${settings[@]}" "$@" </dev/null ||
    die 20 "the build failed"
}
low=(env)
case "$cmd" in
  sim)
    xcb 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO "$@"
    echo "built: $dd/Build/Products/$conf-iphonesimulator/AgentSign.app"
    ;;
  ui|ui-build)
    # A signature with no identity: the simulator runs a test only from a signed app.
    scheme=AgentSignUITests action=build-for-testing destination='generic/platform=iOS Simulator'
    more=()
    if [ "$cmd" = ui ]; then
      action=test destination="platform=iOS Simulator,name=${AGENT_SIGN_SIMULATOR:-iPhone 17}"
      # Not parallel: Xcode then uses a copy of the simulator.
      more=(-parallel-testing-enabled NO)
      if [ -n "${AGENT_SIGN_UI_RESULT:-}" ]; then
        rm -rf "$AGENT_SIGN_UI_RESULT"
        more+=(-resultBundlePath "$AGENT_SIGN_UI_RESULT")
      fi
      for v in GALLERY_ONLY GALLERY_LOOKS GALLERY_SIZE GALLERY_STRICT; do
        # xcodebuild gives the test each variable with this prefix.
        [ -z "${!v:-}" ] || export "TEST_RUNNER_$v=${!v}"
      done
    fi
    xcb "$destination" ${more[@]+"${more[@]}"} CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= "$@"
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
  archive-check)
    make_archive CODE_SIGNING_ALLOWED=NO
    check_app "$tmp/AgentSign.xcarchive/Products/Applications/AgentSign.app" --unsigned
    echo "$info"
    ;;
  archive)
    low=(nice -n 10)
    make_archive
    python3 -I -c 'import os, plistlib, sys
bundle = os.environ["AGENT_SIGN_BUNDLE_ID"]
profiles = {bundle + end: os.environ["AGENT_SIGN_PROFILE_" + name] for end, name in (("", "APP"), (".service", "SERVICE"), (".content", "CONTENT"))}
with open(sys.argv[1], "wb") as f:
    plistlib.dump({"method": "app-store-connect", "destination": "export", "teamID": os.environ["AGENT_SIGN_TEAM_ID"],
                   "signingStyle": "manual", "signingCertificate": "Apple Distribution", "provisioningProfiles": profiles,
                   "manageAppVersionAndBuildNumber": False, "uploadSymbols": True, "testFlightInternalTestingOnly": False}, f)' "$tmp/export.plist"
    "${low[@]}" xcodebuild -exportArchive -archivePath "$tmp/AgentSign.xcarchive" -exportOptionsPlist "$tmp/export.plist" \
      -exportPath "$tmp/out" </dev/null || die 20 "the export failed"
    ipa=$tmp/out/AgentSign.ipa
    [ -f "$ipa" ] || die 20 "the export wrote no AgentSign.ipa"
    check_app "$ipa"
    python3 -I -c 'import hashlib, json, sys
info, ipa, built, xcode, out = sys.argv[1:]
digest = hashlib.sha256()
with open(ipa, "rb") as f:
    for part in iter(lambda: f.read(1 << 20), b""):
        digest.update(part)
with open(out, "w") as f:
    json.dump(dict(json.loads(info), sha256=digest.hexdigest(), built=int(built), xcode=xcode), f)
    f.write("\n")' "$info" "$ipa" "$built" "$xcode" "$tmp/build.json"
    # build.json goes last: when it is there, it is about the package beside it.
    if ! mkdir -p "$target" || ! rm -f "$target/build.json" || ! cp "$ipa" "$target/AgentSign.ipa.new" ||
      ! mv "$target/AgentSign.ipa.new" "$target/AgentSign.ipa" || ! cp "$tmp/build.json" "$target/build.json.new" ||
      ! mv "$target/build.json.new" "$target/build.json"; then
      die 20 "could not write $target/AgentSign.ipa"
    fi
    echo "built: $target/AgentSign.ipa"
    ;;
  install)
    xcb "platform=iOS,id=$AGENT_SIGN_DEVICE" -allowProvisioningUpdates "$@"
    put_on_phone "$app"
    ;;
esac
