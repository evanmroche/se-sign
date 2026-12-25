#!/bin/sh
# Tests app/desk/install.sh with stand-ins for swift, codesign, and launchctl, in a temporary HOME.
# It changes no real setting. SH names the shell that runs the script (default sh).
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
command -v python3 >/dev/null 2>&1 || { echo "SKIP: no python3 here"; exit 0; }
[ "$(id -u)" != 0 ] || { echo "SKIP: the installer refuses to run as root"; exit 0; }
T=$(mktemp -d /tmp/agent-sign.XXXXXX)
trap 'rm -rf "$T"' EXIT
export HOME="$T/my home" PATH="$T/stub:$PATH"
mkdir -p "$T/stub" "$T/app/desk" "$T/relay/deploy" "$HOME/Library/Logs"
cp "$here"/*.* "$T/app/desk/"
cp "$here/../../relay/deploy/version.sh" "$T/relay/deploy/"
printf 'x\nAgent Sign release: 1.4.0\n' >"$T/relay/deploy/source-version"
sed 's|^lsregister=.*|lsregister=true|' "$here/install.sh" >"$T/app/desk/install.sh"
printf '#!/bin/sh\nmkdir -p "%s/app/AgentSignCore/.build/release"\necho binary >"%s/app/AgentSignCore/.build/release/agent-sign-desk"\n' "$T" "$T" >"$T/stub/swift"
# The LaunchAgent is never loaded, and bootstrap works.
# shellcheck disable=SC2016  # the stand-in expands it
printf '#!/bin/sh\n[ "$1" = bootstrap ]\n' >"$T/stub/launchctl"
for f in codesign plutil pkill sleep; do printf '#!/bin/sh\nexit 0\n' >"$T/stub/$f"; done
chmod 0755 "$T"/stub/*

fails=0
eq() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
desk() { "${SH:-sh}" "$T/app/desk/install.sh" "$@" >"$T/out" 2>&1; }

log=$HOME/Library/Logs/agent-sign-desk.log
awk 'BEGIN { for (i = 0; i < 120000; i++) printf "%049d\n", i }' >"$log"
echo last >>"$log"; ln "$log" "$T/samefile"
desk --dry-run; eq "--dry-run: exit status" "$?" 0
eq "--dry-run installs nothing" "$(ls "$HOME")" Library
desk; eq "install: exit status" "$?" 0
eq "the app is there" "$(cat "$HOME/Applications/Agent Sign Desk.app/Contents/MacOS/agent-sign-desk")" binary
eq "each state of the menu bar icon is there, at 1x and 2x" "$(find "$HOME/.config/agent-sign/desk" -name 'MenuBarIcon*' | wc -l | tr -d ' ')" 10
eq "the command links to it" "$(cat "$HOME/.local/bin/agent-sign-desk")" binary
eq "a log over 5 MB keeps its last 1 MB" "$(($(wc -c <"$log")))" 1000000
eq "with its end, in the same file" "$(tail -n 1 "$T/samefile")" last
# info APP: the version keys of the app.
info() {
  python3 -I -c 'import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb"))
print(*[d[k] for k in ("CFBundleShortVersionString", "CFBundleVersion", "AgentSignRelease", "AgentSignCommit")])' "$1/Contents/Info.plist"
}
eq "the version, no commit is known" "$(info "$HOME/Applications/Agent Sign Desk.app")" "1.4.0 0 1.4.0 dev"
commit=0123456789abcdef0123456789abcdef01234567
desk --stage "$T/stage" --commit "$commit"; eq "--stage: exit status" "$?" 0
eq "the version of the staged app" "$(info "$T/stage/Agent Sign Desk.app")" "1.4.0 0 1.4.0 $commit"
desk --stage "$T/stage" --commit abc1234; eq "a short commit: exit status" "$?" 2
printf 'x\nAgent Sign release: 1.4.0-rc1\n' >"$T/relay/deploy/source-version"
desk --stage "$T/stage"; eq "a release that is not a number" "$(info "$T/stage/Agent Sign Desk.app")" "0.0.0 0 1.4.0-rc1 dev"
if command -v git >/dev/null 2>&1; then
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  g() { git -C "$T" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
  g init -q; g add app/desk relay; g commit -q -m "Agent Sign release: 1.5.0"
  desk --stage "$T/stage"; eq "a checkout" "$(info "$T/stage/Agent Sign Desk.app")" "1.5.0 1 1.5.0 $(g rev-parse HEAD)"
  # A Mac takes both paths for the same folder.
  if [ -e "$T/APP" ]; then
    "$T/APP/desk/bundle.sh" "$T/app/AgentSignCore/.build/release/agent-sign-desk" "$T/stage" >/dev/null
    eq "a checkout, by a path in capital letters" "$(info "$T/stage/Agent Sign Desk.app")" "1.5.0 1 1.5.0 $(g rev-parse HEAD)"
  fi
fi
desk --remove; eq "remove: exit status" "$?" 0
eq "the app is gone" "$(ls "$HOME/Applications")" ""

[ "$fails" = 0 ] || { cat "$T/out"; echo "$fails check(s) failed"; exit 1; }
echo PASS
