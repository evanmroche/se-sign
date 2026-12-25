#!/bin/sh
# Tests app/desk/check.sh with stand-ins for swift, xcodegen, build.sh, and the check of the pictures, in a temporary folder.
# SH names the shell that runs the script (default sh).
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d /tmp/agent-sign.XXXXXX)
trap 'rm -rf "$T"' EXIT
export HOME="$T/my home" TMPDIR="$T/my tmp" PATH="$T/stub:$PATH"
unset AGENT_SIGN_DESK_HOME
mkdir -p "$T/stub" "$T/app/desk" "$T/app/ui" "$HOME" "$TMPDIR"
cp "$here/check.sh" "$T/app/desk/"
stub() { cat >"$1"; chmod 0755 "$1"; }
printf '#!/bin/sh\necho Darwin\n' | stub "$T/stub/uname"
printf '#!/bin/sh\nexit 0\n' | stub "$T/stub/xcodegen"
stub "$T/stub/swift" <<J
#!/bin/sh
echo "\$1" >>"$T/calls"
J
# "check.sh quick --out DIR" empties DIR first. $T/no-pictures: it makes none.
stub "$T/app/ui/check.sh" <<J
#!/bin/sh
echo "\$1" >>"$T/calls"
[ "\$2" = --out ] || exit 1
rm -rf "\$3"; mkdir -p "\$3"
[ -e "$T/no-pictures" ] || echo png >"\$3/desk.ready__light.png"
[ ! -e "$T/bad-pictures" ]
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
eq "every step runs" "$(tr '\n' ' ' <"$T/calls")" "build test quick sim "
eq "it makes no file in HOME" "$(ls -A "$HOME")" ""
eq "it leaves only the folder with the pictures" "$(ls -A "$TMPDIR")" agent-sign-pictures
eq "the build log is in that folder" "$(cat "$TMPDIR/agent-sign-pictures/sim-build.log")" "the build log"
: >"$T/bad-build"; check; eq "a bad iOS build: exit status" "$?" 1
eq "it prints the log and the step" "$(tail -n 2 "$T/out")" "the build log
FAIL: iOS simulator build"
rm "$T/bad-build"
: >"$T/bad-pictures"; check; eq "a problem in a picture: exit status" "$?" 1
rm "$T/bad-pictures"
: >"$T/no-pictures"; check; eq "no pictures, but old ones from an earlier run: exit status" "$?" 1

[ "$fails" = 0 ] || { cat "$T/out"; echo "$fails check(s) failed"; exit 1; }
echo PASS
