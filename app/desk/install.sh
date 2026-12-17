#!/bin/sh
# Builds and installs SE Sign Desk for the current user: the menu bar app
# ~/Applications/SE Sign Desk.app, the command ~/.local/bin/se-sign-desk (a link to the app's
# binary), and a LaunchAgent that runs the app. Run without sudo, from anywhere.
#   app/desk/install.sh            build, install, and start
#   app/desk/install.sh --dry-run  print the steps, change nothing
#   app/desk/install.sh --remove   stop and remove the LaunchAgent, the app, and the command
# The desk keeps its pairing state in ~/.config/se-sign/desk. On its first run it moves the
# state of an older install from ~/Library/Application Support/SE Sign Desk there.
# Pairing is separate: on the relay host run `sudo se-sign pair`, then here
#   ~/.local/bin/se-sign-desk pair '<link>'
set -eu
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1
here=$(cd "$(dirname "$0")" && pwd)
bin="$HOME/.local/bin"
label="se-sign.desk"
app="$HOME/Applications/SE Sign Desk.app"
plist="$HOME/Library/LaunchAgents/$label.plist"
state="$HOME/.config/se-sign/desk"
uid=$(id -u)
step() { echo "+ $*"; [ "$DRY" = 1 ] || eval "$@"; }
if [ "${1:-}" = "--remove" ]; then
  launchctl bootout "gui/$uid/$label" 2>/dev/null || true
  rm -f "$plist" "$bin/se-sign-desk"
  rm -rf "$app"
  echo "removed. The pairing files stay in $state."
  exit 0
fi
[ "$(id -u)" != 0 ] || { echo "do not run as root" >&2; exit 1; }
step "swift build -c release --package-path '$here/../SESignCore' --product se-sign-desk"
step "mkdir -p '$bin' '$HOME/Library/LaunchAgents' '$HOME/Library/Logs' '$app/Contents/MacOS' '$app/Contents/Resources'"
# The app bundle: LSUIElement in Info.plist keeps it out of the Dock.
step "install -m 0755 '$here/../SESignCore/.build/release/se-sign-desk' '$app/Contents/MacOS/se-sign-desk'"
step "install -m 0644 '$here/Info.plist' '$app/Contents/Info.plist'"
step "install -m 0644 '$here/SESign.icns' '$here/MenuBarIcon.png' '$here/MenuBarIcon@2x.png' '$app/Contents/Resources/'"
step "plutil -lint '$app/Contents/Info.plist' >/dev/null"
# Seal the bundle with an ad hoc signature, so its Info.plist and resources belong to the binary.
step "codesign --force --sign - '$app'"
# Register the app, so Spotlight and Finder find it at once (the only way back with the icon off).
step "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f '$app'"
# The command line tool is the app's binary. A link replaces the copy of an older install.
step "ln -sfn '$app/Contents/MacOS/se-sign-desk' '$bin/se-sign-desk'"
step "mkdir -p '$state'"
step "chmod 0700 '$HOME/.config/se-sign' '$state'"
# Copies in the state folder, for a binary that runs outside the app bundle.
step "install -m 0644 '$here/SESign.icns' '$here/MenuBarIcon.png' '$here/MenuBarIcon@2x.png' '$state/'"
step "sed 's#HOME_DIR#$HOME#g' '$here/$label.plist' > '$plist'"
step "plutil -lint '$plist' >/dev/null"
step "launchctl bootout 'gui/$uid/$label' 2>/dev/null || true"
# bootout returns before the old copy is gone, and a bootstrap in that gap fails. Wait, then
# retry once.
step "for i in 1 2 3 4 5 6 7 8 9 10; do launchctl print 'gui/$uid/$label' >/dev/null 2>&1 || break; sleep 0.5; done"
step "launchctl bootstrap 'gui/$uid' '$plist' || { sleep 2; launchctl bootstrap 'gui/$uid' '$plist'; }"
echo "installed: $app (menu bar). State: $state. Logs: ~/Library/Logs/se-sign-desk.log"
echo "Pair: on the relay host 'sudo se-sign pair', then: $bin/se-sign-desk pair '<link>'"
