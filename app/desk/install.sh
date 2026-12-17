#!/bin/sh
# Builds and installs SE Sign Desk for the current user: the menu bar app
# ~/Applications/SE Sign Desk.app, the command ~/.local/bin/se-sign-desk (a link to the app's
# binary), and a LaunchAgent that runs the app. Run without sudo, from anywhere.
#   app/desk/install.sh            build, install, and start
#   app/desk/install.sh --dry-run  print the steps, change nothing
#   app/desk/install.sh --remove   stop and remove the LaunchAgent, the app, and the command
#   app/desk/install.sh --from-zip <SE-Sign-Desk.zip> --team <TEAMID>
#                                  install a release build instead of a source build. It checks
#                                  the Developer ID signature of team TEAMID and the notarization
#                                  first. The env SESIGN_DESK_TEAM can give the team instead. Only a
#                                  release build updates itself (a source build has no team ID).
# The desk keeps its pairing state in ~/.config/se-sign/desk. On its first run it moves the
# state of an older install from ~/Library/Application Support/SE Sign Desk there.
# Pairing is separate: on the relay host run `sudo se-sign pair`, then here
#   ~/.local/bin/se-sign-desk pair '<link>'
set -eu
DRY=0
REMOVE=0
zip=""
team=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --remove) REMOVE=1 ;;
    --from-zip)
      [ $# -ge 2 ] || { echo "--from-zip needs the path of SE-Sign-Desk.zip" >&2; exit 2; }
      zip=$2
      shift ;;
    --team)
      [ $# -ge 2 ] || { echo "--team needs the Apple Developer team ID" >&2; exit 2; }
      team=$2
      shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
here=$(cd "$(dirname "$0")" && pwd)
bin="$HOME/.local/bin"
label="se-sign.desk"
app="$HOME/Applications/SE Sign Desk.app"
plist="$HOME/Library/LaunchAgents/$label.plist"
state="$HOME/.config/se-sign/desk"
uid=$(id -u)
# step runs its command with eval, and the commands quote paths in single quotes. A path with a
# single quote breaks out of the quotes, so refuse such a path before any step runs.
no_quote() {
  case "$2" in
    *"'"*) echo "$1 contains a single quote, which this script does not support: $2" >&2; exit 1 ;;
  esac
}
no_quote "the home folder" "$HOME"
no_quote "the script folder" "$here"
step() { echo "+ $*"; [ "$DRY" = 1 ] || eval "$@"; }
if [ "$REMOVE" = 1 ]; then
  step "launchctl bootout 'gui/$uid/$label' 2>/dev/null || true"
  step "rm -f '$plist' '$bin/se-sign-desk'"
  step "rm -rf '$app'"
  echo "removed. The pairing files stay in $state."
  exit 0
fi
[ "$(id -u)" != 0 ] || { echo "do not run as root" >&2; exit 1; }
if [ -n "$zip" ]; then
  # A release build: Developer ID signed and notarized. Check it before it replaces the app.
  [ -n "$team" ] || team=${SESIGN_DESK_TEAM:-}
  [ -n "$team" ] || {
    echo "--from-zip needs --team <TEAMID> (or SESIGN_DESK_TEAM): the team that signs the releases" >&2
    exit 2
  }
  printf '%s\n' "$team" | grep -Eq '^[A-Z0-9]{10}$' || {
    echo "the team ID must be 10 capital letters or digits. Got: $team" >&2
    exit 2
  }
  [ -f "$zip" ] || { echo "no file at $zip" >&2; exit 1; }
  zip=$(cd "$(dirname "$zip")" && pwd)/$(basename "$zip")
  no_quote "the zip path" "$zip"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  no_quote "the temporary folder" "$tmp"
  step "ditto -x -k '$zip' '$tmp'"
  cand="$tmp/SE Sign Desk.app"
  if [ "$DRY" = 1 ]; then
    echo "+ check: the zip holds exactly one top-level 'SE Sign Desk.app'"
    echo "+ codesign --verify --deep --strict '$cand'"
    echo "+ check: codesign -dv --verbose=2 shows TeamIdentifier=$team"
    echo "+ check: spctl --assess --type execute -vv shows source=Notarized Developer ID"
    echo "+ check: CFBundleIdentifier is $label and SESignTeamID is $team"
  else
    bad() { echo "refused $zip: $*" >&2; exit 1; }
    n=$(ls -A "$tmp" | wc -l | tr -d ' ')
    [ "$n" = 1 ] && [ -d "$cand" ] && [ ! -L "$cand" ] \
      || bad "it must hold exactly one top-level 'SE Sign Desk.app'"
    codesign --verify --deep --strict "$cand" || bad "the signature does not verify"
    tid=$(codesign -dv --verbose=2 "$cand" 2>&1 | sed -n 's/^TeamIdentifier=//p')
    [ "$tid" = "$team" ] || bad "signed by team '${tid:-none}', not $team"
    gate=$(spctl --assess --type execute -vv "$cand" 2>&1) || bad "Gatekeeper rejects it: $gate"
    case "$gate" in
      *"source=Notarized Developer ID"*) ;;
      *) bad "it is not a notarized Developer ID app: $gate" ;;
    esac
    bid=$(plutil -extract CFBundleIdentifier raw -o - "$cand/Contents/Info.plist" 2>/dev/null || true)
    [ "$bid" = "$label" ] || bad "its bundle ID is '$bid', not $label"
    pteam=$(plutil -extract SESignTeamID raw -o - "$cand/Contents/Info.plist" 2>/dev/null || true)
    [ "$pteam" = "$team" ] || bad "its SESignTeamID is '$pteam', not $team"
  fi
  step "mkdir -p '$bin' '$HOME/Library/LaunchAgents' '$HOME/Library/Logs' '$HOME/Applications'"
  step "rm -rf '$app'"
  step "ditto '$cand' '$app'"
else
  step "swift build -c release --package-path '$here/../SESignCore' --product se-sign-desk"
  step "mkdir -p '$bin' '$HOME/Library/LaunchAgents' '$HOME/Library/Logs'"
  # The app bundle, from the template Info.plist: version 0.0.0 and no team ID.
  step "'$here/bundle.sh' '$here/../SESignCore/.build/release/se-sign-desk' '$HOME/Applications'"
  # Seal the bundle with an ad hoc signature, so its Info.plist and resources belong to the binary.
  step "codesign --force --sign - '$app'"
fi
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
