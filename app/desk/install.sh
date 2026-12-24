#!/bin/sh
# Builds and installs SE Sign Desk for the current user: the menu bar app
# ~/Applications/SE Sign Desk.app, the command ~/.local/bin/se-sign-desk (a link to the app's
# binary), and a LaunchAgent that runs the app. Run without sudo, from anywhere.
#   app/desk/install.sh            build, install, and start
#   app/desk/install.sh --dry-run  print the steps, change nothing
#   app/desk/install.sh --remove   stop and remove the LaunchAgent, the app, the command, and
#                                  the files of a failed install
#   (--dry-run works with --remove too, in either order)
#   app/desk/install.sh --stage <dir> [--commit <sha>]
#                                  build, then write only <dir>/SE Sign Desk.app (signed ad hoc).
#                                  No LaunchAgent, no link, no state. The desk's updater uses it.
#                                  --commit sets the app's commit (SESignCommit). Without it,
#                                  bundle.sh reads the short commit from git.
# The root ./install.sh --mac calls this script. Use that one.
# The desk keeps its pairing state in ~/.config/se-sign/desk. On its first run it moves the
# state of an older install from ~/Library/Application Support/SE Sign Desk there.
# Pairing is separate: on the relay host run `sudo se-sign pair`, then here
#   ~/.local/bin/se-sign-desk pair '<link>'
set -eu
DRY=0
REMOVE=0
usage() { echo "usage: $0 [--dry-run] [--remove] [--stage <dir>] [--commit <sha>]" >&2; exit 2; }
stage=""
commit=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --remove) REMOVE=1 ;;
    --stage)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "--stage needs a folder" >&2; exit 2; }
      stage=$2
      shift ;;
    --commit)
      [ $# -ge 2 ] || { echo "--commit needs a commit" >&2; exit 2; }
      case "$2" in
        ''|*[!0-9a-f]*) echo "--commit takes a hex commit, not: $2" >&2; exit 2 ;;
      esac
      commit=$2
      shift ;;
    *) usage ;;
  esac
  shift
done
[ -z "$stage" ] || [ "$REMOVE" = 0 ] || { echo "--stage and --remove do not go together" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
bin="$HOME/.local/bin"
label="se-sign.desk"
app="$HOME/Applications/SE Sign Desk.app"
new="$app.new"
staging="$HOME/Applications/.se-sign-desk-build"
plist="$HOME/Library/LaunchAgents/$label.plist"
state="$HOME/.config/se-sign/desk"
uid=$(id -u)
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# step runs its command with eval, and the commands quote paths in single quotes. A path with a
# single quote breaks out of the quotes, so refuse such a path before any step runs.
no_quote() {
  case "$2" in
    *"'"*) echo "$1 contains a single quote, which this script does not support: $2" >&2; exit 1 ;;
  esac
}
no_quote "the home folder" "$HOME"
no_quote "the script folder" "$here"
step() { echo "+ $*"; [ "$DRY" = 1 ] || eval "$*"; }
if [ "$REMOVE" = 1 ]; then
  step "launchctl bootout 'gui/$uid/$label' 2>/dev/null || true"
  step "pkill -x se-sign-desk || true"
  step "$lsregister -u '$app' || true"
  step "rm -f '$plist' '$bin/se-sign-desk'"
  step "rm -rf '$app' '$new' '$app.old' '$staging'"
  echo "removed. The pairing files stay in $state."
  exit 0
fi
[ "$(id -u)" != 0 ] || { echo "do not run as root" >&2; exit 1; }
# Build the binary, bundle it into the folder $1, and seal the bundle with an ad hoc signature,
# so its Info.plist and resources belong to the binary. The bundle gets version 0.0.0 and the
# short git commit (or --commit) in SESignCommit.
build_app() {
  step "swift build -c release --package-path '$here/../SESignCore' --product se-sign-desk"
  step "mkdir -p '$1'"
  step "rm -rf '$1/SE Sign Desk.app'"
  step "'$here/bundle.sh' '$here/../SESignCore/.build/release/se-sign-desk' '$1' $commit"
  step "codesign --force --sign - '$1/SE Sign Desk.app'"
}
if [ -n "$stage" ]; then
  case "$stage" in
    /*) ;;
    *) stage="$(pwd)/$stage" ;;
  esac
  no_quote "the stage folder" "$stage"
  build_app "$stage"
  echo "staged: $stage/SE Sign Desk.app"
  exit 0
fi
step "mkdir -p '$bin' '$HOME/Library/LaunchAgents' '$HOME/Library/Logs'"
# Build the new bundle next to the old one, as $new. A failure before the swap leaves the old
# app as it was.
# A failure before the swap removes the half-built bundle. A dry run changes nothing, so it
# sets no trap.
if [ "$DRY" = 0 ]; then
  trap 'rm -rf "$staging" "$new"' EXIT
fi
build_app "$staging"
step "rm -rf '$new'"
step "mv '$staging/SE Sign Desk.app' '$new'"
step "rmdir '$staging' 2>/dev/null || true"
step "plutil -lint '$new/Contents/Info.plist' >/dev/null"
step "mkdir -p '$state'"
step "chmod 0700 '$HOME/.config/se-sign' '$state'"
# Copies in the state folder, for a binary that runs outside the app bundle.
step "install -m 0644 '$here/SESign.icns' '$here/MenuBarIcon.png' '$here/MenuBarIcon@2x.png' '$state/'"
step "sed 's#HOME_DIR#$HOME#g' '$here/$label.plist' > '$plist'"
step "plutil -lint '$plist' >/dev/null"
# Swap the new bundle in, just before the LaunchAgent restarts.
step "rm -rf '$app.old'"
step "[ ! -e '$app' ] || mv '$app' '$app.old'"
# If the new bundle does not move in, put the old app back.
step "mv '$new' '$app' || { [ ! -e '$app.old' ] || mv '$app.old' '$app'; exit 1; }"
[ "$DRY" = 1 ] || trap - EXIT
step "rm -rf '$app.old'"
# Register the app, so Spotlight and Finder find it at once (the only way back with the icon off).
step "$lsregister -f '$app'"
# The command line tool is the app's binary. A link replaces the copy of an older install.
step "ln -sfn '$app/Contents/MacOS/se-sign-desk' '$bin/se-sign-desk'"
step "launchctl bootout 'gui/$uid/$label' 2>/dev/null || true"
# bootout returns before the old copy is gone, and a bootstrap in that gap fails. Wait, then
# retry once.
step "for i in 1 2 3 4 5 6 7 8 9 10; do launchctl print 'gui/$uid/$label' >/dev/null 2>&1 || break; sleep 0.5; done"
# Keep the end of a log over 5 MB while the desk is stopped. The file stays the same one, because
# launchd can hold it open.
log="$HOME/Library/Logs/se-sign-desk.log"
if [ "$DRY" = 0 ] && [ -f "$log" ] && [ "$(wc -c < "$log")" -gt 5000000 ]; then
  tail -c 1000000 "$log" > "$log.tail" && cat "$log.tail" > "$log"
  rm -f "$log.tail"
fi
step "launchctl bootstrap 'gui/$uid' '$plist' || { sleep 2; launchctl bootstrap 'gui/$uid' '$plist'; }"
echo "installed: $app (menu bar). State: $state. Logs: ~/Library/Logs/se-sign-desk.log"
echo "Pair: on the relay host 'sudo se-sign pair', then: $bin/se-sign-desk pair '<link>'"
