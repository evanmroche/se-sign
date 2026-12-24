#!/bin/sh
# Assembles the app bundle of Agent Sign Desk from a built binary. It does not sign the bundle.
#   app/desk/bundle.sh <binary> <out-dir> [commit]
# It creates <out-dir>/Agent Sign Desk.app with the binary, Info.plist, and the icons.
# AgentSignRelease, AgentSignCommit, and CFBundleShortVersionString are the values of
# relay/deploy/version.sh. The commit argument replaces the commit. CFBundleVersion is a number: `git rev-list --count HEAD` in this repo's git tree, or 0.
# install.sh calls it and signs the bundle ad hoc.
set -eu
[ $# -ge 2 ] && [ $# -le 3 ] || {
  echo "usage: $0 <binary> <out-dir> [commit]" >&2
  exit 2
}
binary=$1
out=$2
here=$(cd "$(dirname "$0")" && pwd)
version=$(AGENT_SIGN_COMMIT=${3:-${AGENT_SIGN_COMMIT:-}} "$here/../../relay/deploy/version.sh")
{ read -r release; read -r commit; read -r number; } <<EOF
$version
EOF
count=""
# Use git only when the git tree is this repo. A copy of the source in another git tree (for
# example a folder in a different repo) must not take that repo's count.
repo=$(cd "$here/../.." && pwd -P)
top=$(git -C "$here" rev-parse --show-toplevel 2>/dev/null || true)
if [ -n "$top" ] && [ "$(cd "$top" && pwd -P)" = "$repo" ]; then
  count=$(git -C "$here" rev-list --count HEAD 2>/dev/null || true)
fi
case "$count" in ''|*[!0-9]*) count=0 ;; esac
app="$out/Agent Sign Desk.app"
[ -f "$binary" ] || { echo "no binary at $binary" >&2; exit 1; }

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# LSUIElement in Info.plist keeps the app out of the Dock.
install -m 0755 "$binary" "$app/Contents/MacOS/agent-sign-desk"
install -m 0644 "$here/Info.plist" "$app/Contents/Info.plist"
install -m 0644 "$here/AgentSign.icns" "$here/MenuBarIcon.png" "$here/MenuBarIcon@2x.png" \
  "$app/Contents/Resources/"

# Stamps one string key in the copy of Info.plist. The key must be in Info.plist. PlistBuddy is on every Mac. Elsewhere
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
set_key CFBundleShortVersionString "$number"
set_key CFBundleVersion "$count"
set_key AgentSignRelease "$release"
set_key AgentSignCommit "$commit"
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$app/Contents/Info.plist" >/dev/null
fi
echo "bundled: $app"
