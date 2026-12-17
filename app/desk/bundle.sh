#!/bin/sh
# Assembles the app bundle of SE Sign Desk from a built binary. It does not sign the bundle.
#   app/desk/bundle.sh <binary> <out-dir> [build]
# It creates <out-dir>/SE Sign Desk.app with the binary, Info.plist, and the icons. The version
# is always 0.0.0. The build (CFBundleVersion) is the short git commit: the build argument, or
# `git rev-parse --short HEAD` when this folder is in a git tree, or 0.
# install.sh calls it and signs the bundle ad hoc.
set -eu
[ $# -ge 2 ] && [ $# -le 3 ] || {
  echo "usage: $0 <binary> <out-dir> [build]" >&2
  exit 2
}
binary=$1
out=$2
here=$(cd "$(dirname "$0")" && pwd)
build=${3:-}
[ -n "$build" ] || build=$(git -C "$here" rev-parse --short HEAD 2>/dev/null || true)
[ -n "$build" ] || build=0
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
set_key CFBundleShortVersionString 0.0.0
set_key CFBundleVersion "$build"
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$app/Contents/Info.plist" >/dev/null
fi
echo "bundled: $app"
