#!/bin/sh
# Installs Agent Sign on this Mac from this checkout. Every part builds from source here.
#   ./install.sh [--mac] [--phone] [--relay] [--all] [--dry-run] [--repin]
#     --mac      Agent Sign Desk, the menu bar app (app/desk/install.sh)
#     --phone    the iOS app, on the iPhone in AGENT_SIGN_DEVICE (app/build.sh install)
#     --relay    the local relay for this Mac (relay/deploy/macos/install.sh)
#     --all      all three
#     --dry-run  print the steps, change nothing
#     --repin    with --mac: pin the allowed_signers of HEAD, also when the pinned file does
#                not verify HEAD. Use it only for a HEAD that you trust.
#   ./install.sh --mac --stage <dir> [--commit <sha>]
#     build Agent Sign Desk from this tree into <dir>/Agent Sign Desk.app and change nothing else.
#     The desk's updater uses it. --commit sets the app's commit.
# With no part on a terminal, it asks for each part. With no part and no terminal, it stops.
# The relay needs its phone URL: AGENT_SIGN_RELAY_URL, or the url in ~/.config/agent-sign/config.json.
set -eu

usage() { sed -n 3,15p "$0" | sed 's/^# \{0,1\}//'; }

mac=0 phone=0 relay=0 dry=0 repin=0 stage="" stage_commit="" asked=0
while [ $# -gt 0 ]; do
  case "$1" in
    --mac) mac=1; asked=1 ;;
    --phone) phone=1; asked=1 ;;
    --relay) relay=1; asked=1 ;;
    --all) mac=1; phone=1; relay=1; asked=1 ;;
    --dry-run) dry=1 ;;
    --repin) repin=1 ;;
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
cfg=${HOME}/.config/agent-sign
desk_state=$cfg/desk
source_json=$desk_state/source.json
buildenv=${AGENT_SIGN_BUILD_ENV:-$cfg/build.env}

if [ -n "$stage" ]; then
  [ "$mac" = 1 ] && [ "$phone" = 0 ] && [ "$relay" = 0 ] || {
    echo "--stage goes with --mac only" >&2
    exit 2
  }
fi
[ -z "$stage_commit" ] || [ -n "$stage" ] || { echo "--commit goes with --stage" >&2; exit 2; }
[ "$repin" = 0 ] || { [ "$mac" = 1 ] && [ -z "$stage" ]; } || { echo "--repin goes with --mac" >&2; exit 2; }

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
  if ask "Install Agent Sign Desk, the menu bar app for this Mac?"; then mac=1; fi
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
  echo "Agent Sign installs on macOS only. This machine runs $os." >&2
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
    for key in AGENT_SIGN_TEAM_ID AGENT_SIGN_BUNDLE_ID AGENT_SIGN_DEVICE; do
      env_set "$key" || problem "$buildenv does not set $key. See $root/app/build.env.example."
    done
  fi
fi
if [ "$relay" = 1 ]; then
  has go || problem "No go. Run: brew install go"
  url=${AGENT_SIGN_RELAY_URL:-}
  if [ -z "$url" ] && [ -f "$cfg/config.json" ] && has python3; then
    url=$(python3 -I -c 'import json, sys
try:
    print(json.load(open(sys.argv[1])).get("url", ""))
except Exception:
    pass' "$cfg/config.json" 2>/dev/null || true)
  fi
  [ -n "$url" ] ||
    problem "The relay needs its phone URL: set AGENT_SIGN_RELAY_URL=https://<mac>.<tailnet>.ts.net:8443"
fi
has git || problem "No git. Run: xcode-select --install"
if [ "$mac" = 1 ] || [ "$phone" = 1 ]; then
  [ -n "$stage" ] || has python3 || problem "No python3. Run: xcode-select --install"
fi
if [ -n "$problems" ]; then
  echo "Fix these first, then run ./install.sh again:$problems" >&2
  exit 1
fi

dryflag=""
[ "$dry" = 0 ] || dryflag="--dry-run"

# --- The stage build for the updater: the app bundle in <dir>, nothing else.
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

commit=$(git -C "$root" rev-parse HEAD 2>/dev/null || true)

# write_source mac|phone: records in source.json which commit this checkout installed.
# mac sets repo, branch, and commit, and keeps phone_commit. phone sets phone_commit, and adds
# repo and branch only when the file has none.
write_source() {
  if [ "$dry" = 1 ]; then
    echo "+ write $source_json ($1: commit ${commit:-unknown})"
    return
  fi
  mkdir -p "$desk_state"
  chmod 0700 "$cfg" "$desk_state"
  python3 -I -c 'import json, os, sys
path, part, repo, commit = sys.argv[1:5]
d = {}
try:
    with open(path) as f:
        d = json.load(f)
    if not isinstance(d, dict):
        d = {}
except (OSError, ValueError):
    d = {}
if part == "mac":
    d["repo"] = repo
    d["branch"] = "main"
    if commit:
        d["commit"] = commit
    else:
        d.pop("commit", None)
else:
    d.setdefault("repo", repo)
    d.setdefault("branch", "main")
    if commit:
        d["phone_commit"] = commit
out = {k: d[k] for k in ("repo", "branch", "commit", "phone_commit") if k in d}
out.update({k: v for k, v in d.items() if k not in out})
tmp = path + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(out, f, indent=2)
    f.write("\n")
os.replace(tmp, path)' "$source_json" "$1" "$root" "$commit"
}

# warn_base: the desk's updater takes the installed commit as its base. Say so when that commit
# is not the clean origin/main.
warn_base() {
  if [ -n "$(git -C "$root" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    echo "warning: the working tree has changes that are not committed. The build includes them, but the updater records only commit ${commit:-unknown} as its base." >&2
  fi
  main=$(git -C "$root" rev-parse --verify -q origin/main 2>/dev/null || true)
  if [ -z "$main" ]; then
    echo "warning: this checkout has no origin/main. The updater takes commit ${commit:-unknown} as its base." >&2
  elif [ "$main" != "$commit" ]; then
    echo "warning: HEAD ($commit) is not origin/main ($main). The updater takes HEAD as its base." >&2
  fi
}

# pin_verifies_head <file>: true when a key in <file> signed HEAD with SSH. No global or system
# git config, and no replace objects.
pin_verifies_head() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1 \
    git -C "$root" -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=$1" -c gpg.minTrustLevel=fully \
    -c gpg.ssh.program=/usr/bin/ssh-keygen -c gpg.program=/usr/bin/false \
    -c gpg.openpgp.program=/usr/bin/false -c gpg.x509.program=/usr/bin/false \
    verify-commit HEAD >/dev/null 2>&1
}

done_parts=""
next=""

if [ "$mac" = 1 ]; then
  echo "== Agent Sign Desk"
  warn_base
  echo "+ $root/app/desk/install.sh $dryflag"
  # shellcheck disable=SC2086
  "$root/app/desk/install.sh" $dryflag
  # A manual install replaces any update: the kept app, the launch count, and the failed commit go.
  run rm -rf "$HOME/Applications/.agent-sign-desk-previous.app"
  run rm -f "$desk_state/launch-count" "$desk_state/previous-commit" "$desk_state/failed-commit"
  write_source mac
  # Pin the allowed_signers of HEAD, not the working tree file: source.json names HEAD.
  # A pinned file that exists stays, unless it verifies the signature of HEAD (or --repin).
  pin=$desk_state/allowed_signers
  if git -C "$root" cat-file -e HEAD:allowed_signers 2>/dev/null; then
    copy_pin=1
    if [ -f "$pin" ] && [ "$repin" = 0 ]; then
      if pin_verifies_head "$pin"; then
        echo "The pinned allowed_signers verifies HEAD: it becomes the allowed_signers of HEAD."
      else
        copy_pin=0
        echo "warning: the pinned $pin does not verify the signature of HEAD. The pinned file stays. If you trust HEAD, run ./install.sh --mac --repin." >&2
      fi
    elif [ -f "$pin" ]; then
      echo "--repin: the allowed_signers of HEAD replaces the pinned file."
    fi
    if [ "$copy_pin" = 0 ]; then
      :
    elif [ "$dry" = 1 ]; then
      echo "+ git -C '$root' cat-file blob HEAD:allowed_signers > '$pin' (mode 0600)"
    else
      mkdir -p "$desk_state"
      chmod 0700 "$cfg" "$desk_state"
      tmp="$desk_state/allowed_signers.tmp.$$"
      (umask 077 && GIT_NO_REPLACE_OBJECTS=1 git -C "$root" cat-file blob HEAD:allowed_signers > "$tmp") ||
        { rm -f "$tmp"; exit 1; }
      chmod 0600 "$tmp"
      mv -f "$tmp" "$pin"
    fi
  else
    echo "warning: HEAD has no allowed_signers. The updater cannot check commit signatures without it." >&2
  fi
  # The desk started before source.json and the pinned file were in place. Restart it, so it
  # reads them now.
  if [ "$dry" = 1 ]; then
    echo "+ launchctl kickstart -k gui/$(id -u)/agent-sign.desk"
  else
    launchctl kickstart -k "gui/$(id -u)/agent-sign.desk" >/dev/null 2>&1 || true
  fi
  done_parts="$done_parts
- Agent Sign Desk: ~/Applications/Agent Sign Desk.app, the command ~/.local/bin/agent-sign-desk, and its state in $desk_state"
  if [ "$relay" = 1 ]; then
    next="$next
- Pair the desk: run ~/.local/bin/agent-sign pair here, then: ~/.local/bin/agent-sign-desk pair '<link>'"
  else
    next="$next
- Pair the desk: run 'sudo agent-sign pair' on the relay host, then: ~/.local/bin/agent-sign-desk pair '<link>'"
  fi
fi

if [ "$phone" = 1 ]; then
  echo "== The iOS app"
  run "$root/app/build.sh" install
  write_source phone
  done_parts="$done_parts
- The iOS app: on the iPhone in AGENT_SIGN_DEVICE"
  next="$next
- On the iPhone: open Agent Sign, allow notifications, and create the keys."
fi

if [ "$relay" = 1 ]; then
  echo "== The relay"
  echo "+ $root/relay/deploy/macos/install.sh $dryflag $url"
  # shellcheck disable=SC2086
  "$root/relay/deploy/macos/install.sh" $dryflag "$url" || {
    echo "The relay is not installed.${done_parts:+ These parts are:$done_parts}" >&2
    exit 1
  }
  done_parts="$done_parts
- The relay: ~/.local/bin/agent-sign, the LaunchAgent agent-sign.relay, and its config in $cfg"
  next="$next
- Pair the phone: ~/.local/bin/agent-sign pair, then open the link in Agent Sign on the iPhone."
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
