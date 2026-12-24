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
mkdir -p "$T/stub" "$T/app/desk" "$HOME/Library/Logs"
cp "$here"/*.* "$T/app/desk/"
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
eq "the command links to it" "$(cat "$HOME/.local/bin/agent-sign-desk")" binary
eq "a log over 5 MB keeps its last 1 MB" "$(($(wc -c <"$log")))" 1000000
eq "with its end, in the same file" "$(tail -n 1 "$T/samefile")" last
desk --remove; eq "remove: exit status" "$?" 0
eq "the app is gone" "$(ls "$HOME/Applications")" ""

[ "$fails" = 0 ] || { cat "$T/out"; echo "$fails check(s) failed"; exit 1; }
echo PASS
