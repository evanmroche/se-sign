#!/bin/bash
# Tests app/ui/parts.sh with stand-ins for simulator.sh and build.sh.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$T/app/ui"
cp "$here/ui/parts.sh" "$T/app/ui/"
cat >"$T/app/ui/simulator.sh" <<'STUB'
#!/bin/bash
echo "boots $1"
[ "$1" != "${NO_BOOT:-}" ]
STUB
# Each part waits for the other one, so parts that run one after the other fail.
cat >"$T/app/build.sh" <<'STUB'
#!/bin/bash
echo "$AGENT_SIGN_SIMULATOR|$GALLERY_ONLY|$AGENT_SIGN_UI_RESULT|$*" >"$T/ran.$AGENT_SIGN_SIMULATOR"
for _ in $(seq 100); do
  [ "$(ls "$T"/ran.* | wc -l)" -lt "$WANT" ] || break
  sleep 0.1
done
[ "$(ls "$T"/ran.* | wc -l)" -ge "$WANT" ] || exit 9
seq 300
echo "end of $GALLERY_ONLY"
[ "$AGENT_SIGN_SIMULATOR" != "${BAD:-}" ] || { echo "build.sh: what failed in $GALLERY_ONLY" >&2; exit 20; }
STUB
chmod +x "$T/app/ui/simulator.sh" "$T/app/build.sh"
export T WANT=2 TMPDIR=$T
run() { rm -rf "$T"/ran.* "$T/results"; rc=0; "$T/app/ui/parts.sh" "$T/products" "$T/results" "$@" >"$T/out" 2>"$T/err" || rc=$?; }
ran() { [ "$(cat "$T/ran.agent-sign-ui-$1")" = "agent-sign-ui-$1|$2|$T/results/agent-sign-ui-$1.xcresult|ui-test $T/products $3" ] || fail "part $1 ran with: $(cat "$T/ran.agent-sign-ui-$1")"; }

c=AgentSignUITests/GalleryUITests
room=(testTheButtonsStayInTheRoom testTheButtonsStayInTheRoomInTheLargestSmallText testTheButtonsStayInTheRoomInLargeText testTheButtonsStayInTheRoomInTheLargestText)
run rest,motion.,icons. rooms,pair.
[ "$rc" = 0 ] || fail "exit $rc: $(cat "$T/out" "$T/err")"
ran 1 motion.,icons. "-skip-testing:$c/${room[0]} -skip-testing:$c/${room[1]} -skip-testing:$c/${room[2]} -skip-testing:$c/${room[3]}"
ran 2 pair. "-only-testing:$c/testEverySample -only-testing:$c/${room[0]} -only-testing:$c/${room[1]} -only-testing:$c/${room[2]} -only-testing:$c/${room[3]}"
if ! grep -qx "end of pair\." "$T/out" || grep -qx 50 "$T/out"; then fail "it must show the end of each log"; fi
# One list leaves these out and the other one has them, so they must be the names in the test file.
names=$(sed -nE 's/^ +func (testTheButtonsStayInTheRoom[A-Za-z]*)\(.*/\1/p' "$here/UITests/GalleryUITests.swift" | sort)
[ "$names" = "$(printf '%s\n' "${room[@]}" | sort)" ] || fail "the tests of the room have other names: $names"

# "refused." and "rest" begin with the same letters.
run refused.,phase. card.
ran 1 refused.,phase. "-only-testing:$c/testEverySample"
ran 2 card. "-only-testing:$c/testEverySample"
for bad in agent-sign-ui-1 agent-sign-ui-2; do
  BAD=$bad run card. home.
  if [ "$rc" != 1 ] || ! grep -q "what failed in" "$T/err"; then fail "a failure of $bad: exit $rc"; fi
  if ! grep -qx "end of card\." "$T/out" || ! grep -qx "end of home\." "$T/out"; then fail "a failure of $bad stops the other part"; fi
done
echo "an old fault" >"$T/results/agent-sign-ui-2.errors"
WANT=1 "$T/app/ui/parts.sh" "$T/products" "$T/results" card. >"$T/out" 2>"$T/err" || fail "a second run in the same folder"
! grep -q "an old fault" "$T/err" || fail "it shows a fault of an earlier run"
NO_BOOT=agent-sign-ui-1 run card. home.
if [ "$rc" != 1 ] || ls "$T"/ran.* >/dev/null 2>&1; then fail "it runs tests without a simulator"; fi
WANT=1 run card.
[ "$rc" = 0 ] || fail "one part alone: exit $rc"
for part in "" card "rest," "rooms," all "card.,rest" "card. home." "card.-with-home."; do
  run "$part" home.
  if [ "$rc" != 2 ] || ls "$T"/ran.* >/dev/null 2>&1; then fail "it takes the part '$part'"; fi
done
run
[ "$rc" = 2 ] || fail "it runs with no part"
echo "parts.sh: all checks passed"
