#!/bin/bash
# Tests app/ui/simulator.sh with a stand-in for xcrun.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
id=0A1B2C3D-0000-1111-2222-333344445555
list=$here/ui/simulator-services-off.txt
names() { grep -vE '^(#|$)' "$list"; }
mkdir "$T/bin"
cat >"$T/bin/xcrun" <<'STUB'
#!/bin/bash
echo "$*" >>"$T/log"
case "$2" in
  create)
    [ ! -s "$T/busy" ] || { sed -i.bak 1d "$T/busy"; exit 1; }
    echo "${ID:-}" ;;
  list) cat "$T/devices" ;;
  boot)
    [ -f "$AGENT_SIGN_SIMULATOR_STATE/com.apple.CoreSimulator.SimDevice.$3/disabled.plist" ] || touch "$T/no-list"
    [ ! -s "$T/no-boot" ] || { sed -i.bak 1d "$T/no-boot"; exit 1; } ;;
  bootstatus) [ ! -e "$T/no-status" ] ;;
  spawn) [ "$3" = "$ID" ] && cat "$T/disabled" ;;
esac
STUB
chmod +x "$T/bin/xcrun"
export T ID=$id PATH="$T/bin:$PATH" AGENT_SIGN_SIMULATOR_STATE=$T/state AGENT_SIGN_SIMULATOR_WAIT=0
echo "    iPhone 17 (FFFFFFFF-0000-1111-2222-333344445555) (Shutdown)" >"$T/devices"
run() { : >"$T/log"; rc=0; "$here/ui/simulator.sh" "$@" >"$T/out" 2>&1 || rc=$?; }

names | sed 's/.*/  "&" => disabled/' >"$T/disabled"
echo '  "com.apple.other" => enabled' >>"$T/disabled"
printf 'x\nx\n' >"$T/busy"
run my-phone
[ "$rc" = 0 ] || fail "exit $rc: $(cat "$T/out")"
! grep -q '^::warning' "$T/out" || fail "a warning with all services off"
[ ! -e "$T/no-list" ] || fail "it writes the list after the boot"
[ "$(grep -c '^simctl create my-phone iPhone 17$' "$T/log")" = 3 ] || fail "it does not try again: $(cat "$T/log")"
for step in "boot $id" "bootstatus $id"; do grep -qx "simctl $step" "$T/log" || fail "no $step"; done
python3 -I - "$T/state/com.apple.CoreSimulator.SimDevice.$id/disabled.plist" <(names) <<'PY' || fail "the list of the simulator"
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    got = plistlib.load(f)
with open(sys.argv[2]) as f:
    want = f.read().split()
sys.exit(not (want and got == {n: True for n in want}))
PY

# The older form of launchctl, and too few services.
names | sed '1d;s/.*/  "&" => true/' >"$T/disabled"
run my-phone "iPhone 17 Pro"
if [ "$rc" != 0 ] || ! grep -q '^::warning' "$T/out"; then fail "no warning when a service is on: $(cat "$T/out")"; fi
grep -qx 'simctl create my-phone iPhone 17 Pro' "$T/log" || fail "the device type"
: >"$T/disabled"
run my-phone
if [ "$rc" != 0 ] || ! grep -q '^::warning.*Only 0 of' "$T/out"; then fail "no warning when the list has no effect"; fi

ID="no device" run my-phone
if [ "$rc" != 1 ] || grep -q "simctl boot" "$T/log"; then fail "it takes a wrong ID"; fi
seq 30 >"$T/busy"
run my-phone
[ "$rc" = 1 ] || fail "a machine with no simulators"
: >"$T/busy"
run
[ "$rc" = 2 ] || fail "no name"

# A boot that fails gets more tries, but not for ever. A boot that does not end is a failure.
printf 'x\nx\n' >"$T/no-boot"
run my-phone
if [ "$rc" != 0 ] || [ "$(grep -c '^simctl boot ' "$T/log")" != 3 ]; then fail "it does not boot again: $(cat "$T/log")"; fi
seq 30 >"$T/no-boot"
run my-phone
[ "$rc" = 1 ] || fail "a simulator that does not boot"
# It counts as booted when simctl says so, whatever the boot said.
echo "    my-phone-2 ($id) (Booted)" >>"$T/devices"
run my-phone
[ "$rc" = 0 ] || fail "a simulator that is booted: $(cat "$T/out")"
: >"$T/no-boot"
touch "$T/no-status"
run my-phone
[ "$rc" != 0 ] || fail "a boot that does not end"
rm "$T/no-status"
echo "    my-phone ($id) (Shutdown)" >>"$T/devices"
run my-phone
if [ "$rc" != 1 ] || grep -q "simctl create" "$T/log"; then fail "a second simulator with the same name"; fi
grep -q '^root=.*:-/private/var/tmp}' "$here/ui/simulator.sh" || fail "the folder that launchd reads"

# The names: each one time, in order, and none of those that the tests need.
names | LC_ALL=C sort -uc || fail "the list is not sorted, or has a name twice"
if names | grep -vE '^com\.apple\.[A-Za-z0-9._-]+$'; then fail "a wrong name"; fi
if names | grep -E '^com\.apple\.(usernotificationsd|gamed|assistantd|sharingd|donotdisturbd|sleepd|nano.*)$'; then fail "a service that must stay on"; fi
echo "PASS"
