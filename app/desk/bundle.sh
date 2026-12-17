#!/bin/sh
# Assembles the app bundle of SE Sign Desk from a built binary. It does not sign the bundle.
#   app/desk/bundle.sh <binary> <out-dir> [version] [build] [team-id] [update-repo]
# It creates <out-dir>/SE Sign Desk.app with the binary, Info.plist, and the icons. With no
# version, build, or team ID, the bundle keeps the values of the template app/desk/Info.plist
# (0.0.0, 0, and an empty team ID: a source build, which does not update itself).
# update-repo (owner/name, or the env SESIGN_UPDATE_REPO) sets SESignUpdateRepo, the GitHub repo
# that the updater reads releases from. With neither, the template value stays.
# install.sh calls it and signs ad hoc. The release job (desk-release.yml) calls it and signs
# with Developer ID.
set -eu
[ $# -ge 2 ] && [ $# -le 6 ] || {
  echo "usage: $0 <binary> <out-dir> [version] [build] [team-id] [update-repo]" >&2
  exit 2
}
binary=$1
out=$2
version=${3:-}
build=${4:-}
team=${5:-}
repo=${6:-${SESIGN_UPDATE_REPO:-}}
if [ -n "$repo" ] && ! printf '%s\n' "$repo" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'; then
  echo "the update repo must be owner/name. Got: $repo" >&2
  exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
app="$out/SE Sign Desk.app"
[ -f "$binary" ] || { echo "no binary at $binary" >&2; exit 1; }

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# LSUIElement in Info.plist keeps the app out of the Dock.
install -m 0755 "$binary" "$app/Contents/MacOS/se-sign-desk"
install -m 0644 "$here/Info.plist" "$app/Contents/Info.plist"
install -m 0644 "$here/SESign.icns" "$here/MenuBarIcon.png" "$here/MenuBarIcon@2x.png" \
  "$app/Contents/Resources/"

# Stamps one string key in the copy of Info.plist. PlistBuddy is on every Mac. Elsewhere
# (a Linux test run), python3 plistlib does the same.
set_key() {
  if [ -x /usr/libexec/PlistBuddy ]; then
    /usr/libexec/PlistBuddy -c "Set :$1 $2" "$app/Contents/Info.plist"
  else
    python3 -I -c 'import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    d = plistlib.load(f)
d[sys.argv[2]] = sys.argv[3]
with open(p, "wb") as f:
    plistlib.dump(d, f)' "$app/Contents/Info.plist" "$1" "$2"
  fi
}
[ -z "$version" ] || set_key CFBundleShortVersionString "$version"
[ -z "$build" ] || set_key CFBundleVersion "$build"
[ -z "$team" ] || set_key SESignTeamID "$team"
[ -z "$repo" ] || set_key SESignUpdateRepo "$repo"
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$app/Contents/Info.plist" >/dev/null
fi
echo "bundled: $app"
