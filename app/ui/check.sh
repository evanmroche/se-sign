#!/bin/bash
# Pictures and checks of the screens, from the samples. It needs a Mac with a person signed in, and
# shows nothing on the screen.
#   app/ui/check.sh quick [ids] [options]     every sample of the Mac, light and dark
#   app/ui/check.sh phase [ids] [options]     the same, then with Increase Contrast, then the iPhone
#                                             samples as UI tests in the simulator (app/build.sh ui)
#   app/ui/check.sh motion [ids] [options]    records each change of a screen of the Mac, and makes one strip of
#                                             it with a picture each 50 ms. --less: with Reduce Motion
#   app/ui/check.sh release                   all of that, strict, and no sample in a release build
#   app/ui/check.sh no-samples <path>...      fails when a program or an app has sample code
# ids: IDs or the start of IDs, with commas between them. No ids: all.
# Options: --look light|dark, --contrast (not for motion), --strict (a listed state with no sample fails), --out <folder>.
# Every problem is one line that starts with PROBLEM. Exit 1: there is one. Look at the pictures too.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pkg=$here/../AgentSignCore
mark=SAMPLE_ONLY_MARK
problem() { echo "PROBLEM $*"; bad=1; }
bad=0

no_samples() {
  local path
  for path; do
    [ -e "$path" ] || { problem "$path is not there"; continue; }
    if grep -rqaF "$mark" "$path"; then problem "$path has sample code"; else echo "no sample code: $path"; fi
  done
}

tier=${1:-quick}
[ $# = 0 ] || shift
case "$tier" in
  quick|phase|motion|release) ;;
  no-samples) [ $# -gt 0 ] || { echo "check.sh: no-samples needs a path" >&2; exit 2; }; no_samples "$@"; exit $bad ;;
  *) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
ids="" out="${TMPDIR:-/tmp}/agent-sign-pictures" options=() strict=""
while [ $# -gt 0 ]; do
  case "$1" in
    --look) options+=(--look "${2:?}"); shift ;;
    --less) options+=(--less) ;;
    --contrast) options+=(--contrast) ;;
    --strict) strict=--strict ;;
    --out) out=${2:?}; shift ;;
    -*) echo "check.sh: unknown option $1" >&2; exit 2 ;;
    *) ids=$1 ;;
  esac
  shift
done
[ "$tier" != release ] || strict=--strict

rm -rf "$out"
mkdir -p "$out"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-sign.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
swift build --package-path "$pkg" --product agent-sign-desk || { echo "PROBLEM swift build"; exit 1; }
desk=$(swift build --package-path "$pkg" --show-bin-path)/agent-sign-desk
uishot=$pkg/.build/uishot source=$here/../tools/uishot/main.swift
[ "$uishot" -nt "$source" ] || swiftc -O "$source" -o "$uishot" || { echo "PROBLEM uishot does not build"; exit 1; }

if [ "$tier" = motion ]; then
  "$desk" motion "$tmp/frames" "$ids" ${options[@]+"${options[@]}"} >"$tmp/log" || problem "the recording"
  "$uishot" strip "$tmp/frames" "$out" 50 420 6 | grep -v '^wrote' || bad=1
  echo "strips: $out"
  exit $bad
fi

# The tools first: they must see a refused card that shows Approve, and the mark in this build.
if "$desk" shots "$tmp/selftest" selftest.badrefusal --look light >"$tmp/log" 2>&1 || ! grep -q "shows Approve, and must not" "$tmp/log"; then
  cat "$tmp/log"
  problem "the self-test did not find the bad refusal, so no other result counts"
fi
grep -qaF "$mark" "$desk" || problem "the debug build has no mark, so the check of a release build proves nothing"

shots() {
  # uishot says each problem of a picture again, with what it reads on the picture.
  "$desk" shots "$out" "$ids" ${strict:+"$strict"} "$@" >"$tmp/log" 2>"$tmp/problems" || {
    bad=1
    grep -v "^PROBLEM [^ ]*__" "$tmp/problems" || true
  }
}
shots ${options[@]+"${options[@]}"}
[ "$tier" = quick ] || shots --contrast
# With no picture at all, the line above it said why.
if ls "$out"/*.json >/dev/null 2>&1; then "$uishot" check "$out" || bad=1; fi

if [ "$tier" != quick ]; then
  export GALLERY_ONLY=$ids GALLERY_LOOKS=light,dark GALLERY_STRICT=${strict:+1} AGENT_SIGN_UI_RESULT=$out/iphone.xcresult
  "$here/../build.sh" ui >"$out/iphone.log" 2>&1 || { tail -n 40 "$out/iphone.log"; problem "the iPhone UI tests, see $out/iphone.log"; }
fi

if [ "$tier" = release ]; then
  swift build --package-path "$pkg" --product agent-sign-desk -c release --scratch-path "$tmp/release" || problem "the release build of the desk"
  no_samples "$(swift build --package-path "$pkg" -c release --scratch-path "$tmp/release" --show-bin-path)/agent-sign-desk"
  # This one looks for the mark itself.
  "$here/../build.sh" archive-check >"$out/archive.log" 2>&1 || { tail -n 20 "$out/archive.log"; problem "the check of the App Store build"; }
  # The daily build for a phone is a Debug build. The project is there from the build above.
  xcodebuild -project "$here/../AgentSign.xcodeproj" -scheme AgentSign -destination 'generic/platform=iOS' -derivedDataPath "$tmp/device" \
    CODE_SIGNING_ALLOWED=NO build >"$out/device.log" 2>&1 </dev/null || { tail -n 20 "$out/device.log"; problem "the Debug build for a phone"; }
  no_samples "$tmp/device/Build/Products/Debug-iphoneos/AgentSign.app"
fi

{ sw_vers; xcodebuild -version; git -C "$here" rev-parse HEAD; } >"$out/ENV.txt" 2>/dev/null || true
echo "pictures: $out"
[ "$bad" = 0 ] || { echo "UI CHECKS FAIL"; exit 1; }
echo "UI CHECKS PASS"
