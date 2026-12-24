#!/bin/sh
# Builds and tests Agent Sign Desk and the iOS app on a Mac. An agent or a person can run it.
#   app/desk/check.sh            build, test, render the card previews, build the iOS app
#   app/desk/check.sh --install  also install the desk app and check that it runs
# It stops at the first failure and prints the step that failed.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
pkg="$here/../AgentSignCore"
out="${TMPDIR:-/tmp}/agent-sign-cards"
step() { echo; echo "== $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

[ "$(uname)" = Darwin ] || fail "run this on a Mac"

step "1. Build the Swift package"
swift build --package-path "$pkg" || fail "swift build"

step "2. Run the package tests"
swift test --package-path "$pkg" || fail "swift test"

step "3. Render the approval card previews to $out"
mkdir -p "$out"
rm -f "$out"/desk-card-*.png
# The desk makes its state folder at each start. This one must not make the real one.
state=$(mktemp -d "${TMPDIR:-/tmp}/agent-sign.XXXXXX")
trap 'rm -rf "$state"' EXIT
AGENT_SIGN_DESK_HOME="$state" swift run --package-path "$pkg" agent-sign-desk preview "$out" || fail "preview"
ls "$out"/desk-card-*.png >/dev/null 2>&1 || fail "no preview PNG files in $out"
echo "Open the PNG files in $out and check the cards."

step "4. Build the iOS app for the simulator"
if command -v xcodegen >/dev/null 2>&1; then
  log="$out/sim-build.log"
  "$here/../build.sh" sim >"$log" 2>&1 || { tail -n 40 "$log"; fail "iOS simulator build"; }
  echo "iOS build: pass"
else
  echo "SKIP: xcodegen is not installed (brew install xcodegen)"
fi

if [ "${1:-}" = "--install" ]; then
  step "5. Install Agent Sign Desk"
  "$here/install.sh" || fail "install.sh"
  app="$HOME/Applications/Agent Sign Desk.app"
  [ -x "$app/Contents/MacOS/agent-sign-desk" ] || fail "no binary in $app"
  /usr/libexec/PlistBuddy -c "Print :LSUIElement" "$app/Contents/Info.plist" | grep -qi true || fail "LSUIElement is not true"
  sleep 3
  launchctl print "gui/$(id -u)/agent-sign.desk" | grep -q "state = running" || fail "the LaunchAgent is not running"
  echo "Desk app: installed and running, with no Dock icon (LSUIElement)."
  echo "Check by eye: the white icon is in the menu bar, and its menu opens."
fi

echo
echo "ALL CHECKS PASS"
