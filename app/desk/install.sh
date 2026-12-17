#!/bin/sh
# Builds and installs SE Sign Desk for the current user: the menu bar app
# ~/Applications/SE Sign Desk.app, the command ~/.local/bin/se-sign-desk (a link to the app's
# binary), and a LaunchAgent that runs the app. Run without sudo, from anywhere.
#   app/desk/install.sh            build, install, and start
#   app/desk/install.sh --dry-run  print the steps, change nothing
#   app/desk/install.sh --remove   stop and remove the LaunchAgent, the app, and the command
#   (--dry-run works with --remove too, in either order)
# The desk keeps its pairing state in ~/.config/se-sign/desk. On its first run it moves the
# state of an older install from ~/Library/Application Support/SE Sign Desk there.
# Pairing is separate: on the relay host run `sudo se-sign pair`, then here
#   ~/.local/bin/se-sign-desk pair '<link>'
set -eu
DRY=0
REMOVE=0
usage() { echo "usage: $0 [--dry-run] [--remove]" >&2; exit 2; }
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    --remove) REMOVE=1 ;;
    *) usage ;;
  esac
done
here=$(cd "$(dirname "$0")" && pwd)
bin="$HOME/.local/bin"
label="se-sign.desk"
app="$HOME/Applications/SE Sign Desk.app"
new="$app.new"
plist="$HOME/Library/LaunchAgents/$label.plist"
state="$HOME/.config/se-sign/desk"
uid=$(id -u)
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
step() { echo "+ $*"; [ "$DRY" = 1 ] || eval "$@"; }
if [ "$REMOVE" = 1 ]; then
  step "launchctl bootout 'gui/$uid/$label' 2>/dev/null || true"
  step "pkill -x se-sign-desk || true"
  step "$lsregister -u '$app' || true"
  step "rm -f '$plist' '$bin/se-sign-desk'"
  step "rm -rf '$app'"
  echo "removed. The pairing files stay in $state."
  exit 0
fi
[ "$(id -u)" != 0 ] || { echo "do not run as root" >&2; exit 1; }
step "swift build -c release --package-path '$here/../SESignCore' --product se-sign-desk"
# Build the new bundle next to the old one. A failure before the swap leaves the old app as it was.
step "rm -rf '$new'"
step "mkdir -p '$bin' '$HOME/Library/LaunchAgents' '$HOME/Library/Logs' '$new/Contents/MacOS' '$new/Contents/Resources'"
# The app bundle: LSUIElement in Info.plist keeps it out of the Dock.
step "install -m 0755 '$here/../SESignCore/.build/release/se-sign-desk' '$new/Contents/MacOS/se-sign-desk'"
step "install -m 0644 '$here/Info.plist' '$new/Contents/Info.plist'"
step "install -m 0644 '$here/SESign.icns' '$here/MenuBarIcon.png' '$here/MenuBarIcon@2x.png' '$new/Contents/Resources/'"
step "plutil -lint '$new/Contents/Info.plist' >/dev/null"
# Seal the bundle with an ad hoc signature, so its Info.plist and resources belong to the binary.
step "codesign --force --sign - '$new'"
step "mkdir -p '$state'"
step "chmod 0700 '$HOME/.config/se-sign' '$state'"
# Copies in the state folder, for a binary that runs outside the app bundle.
step "install -m 0644 '$here/SESign.icns' '$here/MenuBarIcon.png' '$here/MenuBarIcon@2x.png' '$state/'"
step "sed 's#HOME_DIR#$HOME#g' '$here/$label.plist' > '$plist'"
step "plutil -lint '$plist' >/dev/null"
# Swap the new bundle in, just before the LaunchAgent restarts.
step "rm -rf '$app.old'"
step "[ ! -e '$app' ] || mv '$app' '$app.old'"
step "mv '$new' '$app'"
step "rm -rf '$app.old'"
# Register the app, so Spotlight and Finder find it at once (the only way back with the icon off).
step "$lsregister -f '$app'"
# The command line tool is the app's binary. A link replaces the copy of an older install.
step "ln -sfn '$app/Contents/MacOS/se-sign-desk' '$bin/se-sign-desk'"
step "launchctl bootout 'gui/$uid/$label' 2>/dev/null || true"
# bootout returns before the old copy is gone, and a bootstrap in that gap fails. Wait, then
# retry once.
step "for i in 1 2 3 4 5 6 7 8 9 10; do launchctl print 'gui/$uid/$label' >/dev/null 2>&1 || break; sleep 0.5; done"
step "launchctl bootstrap 'gui/$uid' '$plist' || { sleep 2; launchctl bootstrap 'gui/$uid' '$plist'; }"
echo "installed: $app (menu bar). State: $state. Logs: ~/Library/Logs/se-sign-desk.log"
echo "Pair: on the relay host 'sudo se-sign pair', then: $bin/se-sign-desk pair '<link>'"
