#!/bin/sh
# Installs SE Sign on this Mac from this checkout. Every part builds from source here.
#   ./install.sh [--mac] [--phone] [--relay] [--all] [--dry-run]
#     --mac      SE Sign Desk, the menu bar app (app/desk/install.sh)
#     --phone    the iOS app, on the iPhone in SESIGN_DEVICE (app/build.sh install)
#     --relay    the local relay for this Mac (relay/deploy/macos/install.sh)
#     --all      all three
#     --dry-run  print the steps, change nothing
#   ./install.sh --mac --stage <dir> [--commit <sha>]
#     build SE Sign Desk from this tree into <dir>/SE Sign Desk.app and change nothing else.
#     --commit sets the app's commit.
# With no part on a terminal, it asks for each part. With no part and no terminal, it stops.
# The relay needs its phone URL: SESIGN_RELAY_URL, or the url in ~/.config/se-sign/config.json.
set -eu

usage() { sed -n 3,13p "$0" | sed 's/^# \{0,1\}//'; }

mac=0 phone=0 relay=0 dry=0 stage="" stage_commit="" asked=0
while [ $# -gt 0 ]; do
  case "$1" in
    --mac) mac=1; asked=1 ;;
    --phone) phone=1; asked=1 ;;
    --relay) relay=1; asked=1 ;;
    --all) mac=1; phone=1; relay=1; asked=1 ;;
    --dry-run) dry=1 ;;
    --stage)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "--stage needs a folder" >&2; exit 2; }
      stage=$2
      shift ;;
    --commit)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "--commit needs a commit" >&2; exit 2; }
      stage_commit=$2
      shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# Find the repo root through a symlink to this script. realpath is on macOS 13 and later.
if command -v realpath >/dev/null 2>&1; then
  root=$(cd "$(dirname "$(realpath "$0")")" && pwd -P)
else
  root=$(cd "$(dirname "$0")" && pwd -P)
fi
cfg=${HOME}/.config/se-sign
desk_state=$cfg/desk
buildenv=${SESIGN_BUILD_ENV:-$cfg/build.env}

if [ -n "$stage" ]; then
  [ "$mac" = 1 ] && [ "$phone" = 0 ] && [ "$relay" = 0 ] || {
    echo "--stage goes with --mac only" >&2
    exit 2
  }
fi
[ -z "$stage_commit" ] || [ -n "$stage" ] || { echo "--commit goes with --stage" >&2; exit 2; }

if [ "$asked" = 0 ]; then
  if [ ! -t 0 ]; then
    usage >&2
    exit 2
  fi
  ask() {
    printf '%s [y/N] ' "$1"
    read -r ans || ans=""
    case "$ans" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
  }
  if ask "Install SE Sign Desk, the menu bar app for this Mac?"; then mac=1; fi
  if ask "Build and install the iOS app on your iPhone?"; then phone=1; fi
  if ask "Install the local relay for this Mac?"; then relay=1; fi
  if [ "$mac" = 0 ] && [ "$phone" = 0 ] && [ "$relay" = 0 ]; then
    echo "Nothing to install."
    exit 0
  fi
fi

# --- Preflight. Collect every problem, then stop once with all of them.
problems=""
problem() { problems="$problems
- $*"; }
has() { command -v "$1" >/dev/null 2>&1; }
# env_set KEY: true when the build settings set KEY to a value that is not empty.
env_set() {
  grep -Eq "^[[:space:]]*$1[[:space:]]*=[[:space:]]*[^[:space:]\"']" "$buildenv" 2>/dev/null ||
    grep -Eq "^[[:space:]]*$1[[:space:]]*=[[:space:]]*[\"'][^\"']" "$buildenv" 2>/dev/null
}

os=$(uname -s)
if [ "$os" != Darwin ]; then
  echo "SE Sign installs on macOS only. This machine runs $os." >&2
  echo "Run ./install.sh on your Mac, from a clone of this repo." >&2
  exit 1
fi
[ "$(id -u)" != 0 ] || { echo "Run ./install.sh as yourself, not with sudo." >&2; exit 1; }

if [ "$mac" = 1 ] || [ "$phone" = 1 ]; then
  xcode-select -p >/dev/null 2>&1 ||
    problem "No Xcode tools. Run: xcode-select --install"
  has swift || problem "No swift. Install Xcode or the Command Line Tools: xcode-select --install"
fi
if [ "$phone" = 1 ]; then
  has xcodegen || problem "No xcodegen. Run: brew install xcodegen"
  devdir=$(xcode-select -p 2>/dev/null || true)
  case "$devdir" in
    *CommandLineTools*)
      problem "The iOS build needs the full Xcode, not the Command Line Tools. Install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app" ;;
    *)
      xcodebuild -version >/dev/null 2>&1 ||
        problem "xcodebuild does not run. Install Xcode from the App Store and open it once." ;;
  esac
  if [ ! -f "$buildenv" ]; then
    problem "No build settings at $buildenv. Run: mkdir -p '$cfg' && cp '$root/app/build.env.example' '$buildenv', then set your values."
  else
    for key in SESIGN_TEAM_ID SESIGN_BUNDLE_ID SESIGN_DEVICE; do
      env_set "$key" || problem "$buildenv does not set $key. See $root/app/build.env.example."
    done
  fi
fi
if [ "$relay" = 1 ]; then
  has go || problem "No go. Run: brew install go"
  url=${SESIGN_RELAY_URL:-}
  if [ -z "$url" ] && [ -f "$cfg/config.json" ] && has python3; then
    url=$(python3 -I -c 'import json, sys
try:
    print(json.load(open(sys.argv[1])).get("url", ""))
except Exception:
    pass' "$cfg/config.json" 2>/dev/null || true)
  fi
  [ -n "$url" ] ||
    problem "The relay needs its phone URL: set SESIGN_RELAY_URL=https://<mac>.<tailnet>.ts.net:8443"
fi
has git || problem "No git. Run: xcode-select --install"
if [ -n "$problems" ]; then
  echo "Fix these first, then run ./install.sh again:$problems" >&2
  exit 1
fi

dryflag=""
[ "$dry" = 0 ] || dryflag="--dry-run"

# --- The stage build: the app bundle in <dir>, nothing else.
if [ -n "$stage" ]; then
  # shellcheck disable=SC2086
  exec "$root/app/desk/install.sh" $dryflag --stage "$stage" ${stage_commit:+--commit "$stage_commit"}
fi

# run prints a command, and runs it unless this is a dry run. The desk and relay scripts take
# --dry-run themselves, so they always run, and print their own steps.
run() {
  echo "+ $*"
  [ "$dry" = 1 ] || "$@"
}

done_parts=""
next=""

if [ "$mac" = 1 ]; then
  echo "== SE Sign Desk"
  echo "+ $root/app/desk/install.sh $dryflag"
  # shellcheck disable=SC2086
  "$root/app/desk/install.sh" $dryflag
  done_parts="$done_parts
- SE Sign Desk: ~/Applications/SE Sign Desk.app, the command ~/.local/bin/se-sign-desk, and its state in $desk_state"
  if [ "$relay" = 1 ]; then
    next="$next
- Pair the desk: run ~/.local/bin/se-sign pair here, then: ~/.local/bin/se-sign-desk pair '<link>'"
  else
    next="$next
- Pair the desk: run 'sudo se-sign pair' on the relay host, then: ~/.local/bin/se-sign-desk pair '<link>'"
  fi
fi

if [ "$phone" = 1 ]; then
  echo "== The iOS app"
  run "$root/app/build.sh" install
  done_parts="$done_parts
- The iOS app: on the iPhone in SESIGN_DEVICE"
  next="$next
- On the iPhone: open SE Sign, allow notifications, and create the keys."
fi

if [ "$relay" = 1 ]; then
  echo "== The relay"
  echo "+ $root/relay/deploy/macos/install.sh $dryflag $url"
  # shellcheck disable=SC2086
  "$root/relay/deploy/macos/install.sh" $dryflag "$url"
  done_parts="$done_parts
- The relay: ~/.local/bin/se-sign, the LaunchAgent se-sign.relay, and its config in $cfg"
  next="$next
- Pair the phone: ~/.local/bin/se-sign pair, then open the link in SE Sign on the iPhone."
fi

echo
if [ "$dry" = 1 ]; then
  echo "Dry run. Nothing changed."
else
  echo "Installed:${done_parts:- nothing}"
fi
if [ -n "$next" ]; then
  echo "Next:$next"
fi
