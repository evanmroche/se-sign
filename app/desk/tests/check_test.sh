#!/bin/sh
# Tests app/desk/check.sh with stand-ins for swift, xcodegen, and build.sh, in a temporary folder.
# SH names the shell that runs the script (default sh).
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d /tmp/agent-sign.XXXXXX)
trap 'rm -rf "$T"' EXIT
export HOME="$T/my home" TMPDIR="$T/my tmp" PATH="$T/stub:$PATH"
unset AGENT_SIGN_DESK_HOME
mkdir -p "$T/stub" "$T/app/desk" "$HOME" "$TMPDIR"
cp "$here/check.sh" "$T/app/desk/"
stub() { cat >"$1"; chmod 0755 "$1"; }
printf '#!/bin/sh\necho Darwin\n' | stub "$T/stub/uname"
printf '#!/bin/sh\nexit 0\n' | stub "$T/stub/xcodegen"
# "swift run ... preview DIR" makes the state folder, as the desk does. $T/no-cards: it draws nothing.
stub "$T/stub/swift" <<J
#!/bin/sh
echo "\$1" >>"$T/calls"
[ "\$1" = run ] || exit 0
state=\${AGENT_SIGN_DESK_HOME:-\$HOME/.config/agent-sign/desk}
mkdir -p "\$state" && echo x >"\$state/state.json"
for out; do :; done
[ -e "$T/no-cards" ] || echo png >"\$out/desk-card-git.png"
J
stub "$T/app/build.sh" <<J
#!/bin/sh
echo "\$1" >>"$T/calls"
echo "the build log"
[ ! -e "$T/bad-build" ]
J

fails=0
eq() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
check() { "${SH:-sh}" "$T/app/desk/check.sh" >"$T/out" 2>&1; }

check; eq "exit status" "$?" 0
eq "every step runs" "$(tr '\n' ' ' <"$T/calls")" "build test run sim "
eq "it makes no file in HOME" "$(ls -A "$HOME")" ""
eq "it leaves only the folder with the cards" "$(ls -A "$TMPDIR")" agent-sign-cards
eq "the build log is in that folder" "$(cat "$TMPDIR/agent-sign-cards/sim-build.log")" "the build log"
: >"$T/bad-build"; check; eq "a bad iOS build: exit status" "$?" 1
eq "it prints the log and the step" "$(tail -n 2 "$T/out")" "the build log
FAIL: iOS simulator build"
rm "$T/bad-build"
: >"$T/no-cards"; check; eq "no cards, but old ones from an earlier run: exit status" "$?" 1

[ "$fails" = 0 ] || { cat "$T/out"; echo "$fails check(s) failed"; exit 1; }
echo PASS
