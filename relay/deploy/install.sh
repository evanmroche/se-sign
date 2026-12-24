#!/bin/sh
# Installs or updates the SE Sign relay on a Linux server. Run as root, from the folder that build.sh made.
#   install.sh <relay name> <phone URL> <allowed source IP> <user to allow>
#   install.sh build-vm https://signer.example.com 10.0.0.2 agent
#   install.sh --rollback             Put back the files from before the last install.sh run.
#   install.sh --uninstall [--purge]  Remove the relay and the updater. Keep the config, the relay's
#                                     key, and the pairing. --purge deletes them too. Files of
#                                     other SE Sign tools in /etc/se-sign stay.
# It never overwrites an existing /etc/se-sign/config.json or the relay's state.
# When the new relay does not answer, it puts back the old files.
# It installs the updater too (se-sign-update and its units), but does not turn it on.
set -eu
usage() { sed -n 3,8p "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }
die() { echo "$*" >&2; exit 1; }

# SE_SIGN_INSTALL_ROOT puts every path below another folder. The tests use it.
R=${SE_SIGN_INSTALL_ROOT:-}
etc=$R/etc/se-sign
bin=$R/usr/local/bin
sbin=$R/usr/local/sbin
units=$R/etc/systemd/system
lib=$R/usr/local/lib/se-sign
prev=$lib/previous-manual
# How long to wait for the relay to have no pending request, in seconds. 0: do not wait.
idle_wait=${SE_SIGN_INSTALL_IDLE_WAIT:-120}
# How long the relay may take to answer, and then must keep running, in seconds.
answer_wait=${SE_SIGN_INSTALL_ANSWER_WAIT:-30}
settle=${SE_SIGN_INSTALL_SETTLE:-3}

# put <mode> <file> <target file>: installs a root-owned file.
put() {
  if [ -z "$R" ]; then install -m "$1" -o root -g root "$2" "$3"; else install -m "$1" "$2" "$3"; fi
}

# The files that an install replaces.
installed_files() {
  for f in "$bin/se-sign" "$bin/se-sign-git" "$bin/se-sign-git-setup" "$sbin/se-sign-update" \
    "$units/se-sign.service" "$units/se-sign-update.service" "$units/se-sign-update.timer" \
    "$units/se-sign.service.d/apns.conf"; do
    echo "$f"
  done
}

# pending: the number of pending requests. Empty when the relay does not answer.
pending() { "$bin/se-sign" status -run "$R/run/se-sign" 2>/dev/null | sed -n 's/^pending \([0-9][0-9]*\)$/\1/p' | head -n 1; }

# old_relay: true for a relay from before the command "status", when its process runs.
old_relay() {
  out=$("$bin/se-sign" status -run "$R/run/se-sign" 2>&1) && return 1
  case $out in *"unknown command"* | *usage:*) systemctl is-active --quiet se-sign ;; *) return 1 ;; esac
}

# start_relay [old]: true when the relay starts, answers, and keeps running. With "old", a relay
# without the command "status" counts too.
start_relay() {
  systemctl daemon-reload || return 1
  systemctl enable --quiet se-sign || return 1
  # A relay that crashed often can be at the start limit of systemd.
  systemctl reset-failed se-sign 2>/dev/null || true
  systemctl restart se-sign || return 1
  i=0
  while [ -z "$(pending)" ]; do
    if [ "${1:-}" = old ] && old_relay; then break; fi
    [ "$i" -lt "$answer_wait" ] || return 1
    sleep 1
    i=$((i + 1))
  done
  pid=$(systemctl show -p MainPID --value se-sign) || return 1
  sleep "$settle"
  systemctl is-active --quiet se-sign && [ "$(systemctl show -p MainPID --value se-sign)" = "$pid" ]
}

# forget_updates: the updater must not go back to files from before this manual install.
forget_updates() {
  rm -f "$etc/update/installing"
  rm -rf "$lib/backup" "$lib/previous"
}

# put_back: installs the files in $prev again.
put_back() {
  installed_files | while read -r f; do
    b=$prev/$(echo "$f" | tr / _)
    if [ -e "$b" ]; then
      cp -p "$b" "$f.new" || exit 1
      mv -f "$f.new" "$f" || exit 1
    fi
  done
}

note_updates() {
  if systemctl is-enabled --quiet se-sign-update.timer 2>/dev/null; then
    echo "Automatic updates are on: the next check can install the newest release over these files."
    echo "To keep these files: se-sign-update disable"
  fi
}

no_update_now() {
  case $(systemctl show -p ActiveState --value se-sign-update.service 2>/dev/null || true) in
    active | activating | deactivating) die "an automatic update runs now. Try again when it is done." ;;
  esac
}

rollback() {
  no_update_now
  [ -e "$prev/$(echo "$bin/se-sign" | tr / _)" ] || die "there are no earlier files in $prev"
  put_back || die "could not put back the files in $prev"
  start_relay old || die "the earlier relay does not answer. Look at: journalctl -u se-sign"
  forget_updates
  rm -f "$prev.keep"
  "$bin/se-sign" version
  note_updates
}

uninstall() {
  no_update_now
  for u in se-sign-update.timer se-sign.service; do
    if [ -e "$units/$u" ]; then systemctl disable --now "$u"; fi
  done
  installed_files | while read -r f; do rm -f "$f" "$f.new" "$f.update-new"; done
  rmdir "$units/se-sign.service.d" 2>/dev/null || true
  rm -rf "$lib" "$etc/update"
  for d in se-sign-update se-sign-update-check; do
    rm -rf "$R/var/lib/$d" "$R/var/lib/private/$d"
  done
  systemctl daemon-reload
  if [ "$1" = purge ]; then
    # Other SE Sign tools can have their settings in this folder too: unlock.conf, session-cap.conf.
    rm -rf "$etc/config.json" "$etc/apns.p8" "$R/var/lib/se-sign"
    if id se-sign >/dev/null 2>&1; then userdel se-sign; fi
    if getent group se-sign >/dev/null; then groupdel se-sign; fi
    echo "Removed the relay, the updater, the config, the keys, and the pairing. Remove the relay in the app too."
    if [ -d "$etc" ] && ! rmdir "$etc" 2>/dev/null; then
      echo "These files of other tools stay in $etc:"
      find "$etc" -mindepth 1 -maxdepth 1
    fi
  else
    echo "Removed SE Sign. Kept $etc, $R/var/lib/se-sign, and the user se-sign."
    echo "To delete them too: install.sh --uninstall --purge"
  fi
  echo "The git settings from se-sign-git-setup stay with each user. Remove gpg.ssh.program there."
}

[ -n "$R" ] || [ "$(id -u)" = 0 ] || die "run as root"
case "${1:-}" in
  --rollback) [ $# = 1 ] || usage; rollback; exit 0 ;;
  --uninstall)
    case "$#,${2:-}" in
      1,) uninstall keep ;;
      2,--purge) uninstall purge ;;
      *) usage ;;
    esac
    exit 0 ;;
  -*) usage ;;
esac
[ $# = 4 ] || usage
name=$1 url=$2 allow=$3 user=$4
cd "$(dirname "$0")"
[ -e SHA256SUMS ] || die "no SHA256SUMS here. Run build.sh, copy its folder to this server, and run install.sh from it."
# Refuse files that do not match the build, and files that the build does not list.
sha256sum -c SHA256SUMS
files="se-sign se-sign-git se-sign-git-setup se-sign.service se-sign-apns.conf"
updater=0
if [ -e se-sign-update ]; then
  updater=1
  files="$files se-sign-update se-sign-update.service se-sign-update.timer"
fi
for f in $files; do
  grep -q "^[0-9a-f]\{64\} [ *]$f\$" SHA256SUMS || die "SHA256SUMS does not list $f. Build the folder again with build.sh."
done
id "$user" >/dev/null 2>&1 || die "no user $user"
no_update_now

# A restart fails pending requests. Wait until there are none.
waited=0
while [ "$idle_wait" != 0 ]; do
  n=$(pending || true)
  case $n in '' | 0) break ;; esac
  [ "$waited" -lt "$idle_wait" ] ||
    die "the relay still has $n pending requests. Nothing changed. To not wait: SE_SIGN_INSTALL_IDLE_WAIT=0"
  [ "$waited" != 0 ] || echo "waiting for $n pending requests"
  sleep 2
  waited=$((waited + 2))
done

getent group se-sign >/dev/null || groupadd --system se-sign
id se-sign >/dev/null 2>&1 || useradd --system --gid se-sign --home-dir /var/lib/se-sign --no-create-home --shell /usr/sbin/nologin se-sign
usermod -aG se-sign "$user"

# Keep the installed files for a rollback. When an earlier run was interrupted, $prev.keep exists.
# The installed files can then be a mix, and $prev is the good copy.
had=0
if [ -e "$bin/se-sign" ]; then
  had=1
  if [ ! -e "$prev.keep" ]; then
    rm -rf "$prev.new"
    install -d -m 0755 "$lib" "$prev.new"
    installed_files | while read -r f; do
      if [ -e "$f" ]; then cp -p "$f" "$prev.new/$(echo "$f" | tr / _)" || exit 1; fi
    done
    rm -rf "$prev"
    mv "$prev.new" "$prev"
    : > "$prev.keep"
  fi
fi

# put_new: installs the files of the build.
put_new() {
  install -d -m 0755 "$bin" "$sbin" "$units" || return 1
  for f in se-sign se-sign-git se-sign-git-setup; do
    # A rename, so a program that runs keeps its old file.
    put 0755 "$f" "$bin/$f.new" && mv -f "$bin/$f.new" "$bin/$f" || return 1
  done
  put 0644 se-sign.service "$units/se-sign.service" || return 1
  # The updater. Its timer stays off until: se-sign-update enable <commit>
  if [ "$updater" = 1 ]; then
    put 0755 se-sign-update "$sbin/se-sign-update.new" &&
      mv -f "$sbin/se-sign-update.new" "$sbin/se-sign-update" &&
      put 0644 se-sign-update.service "$units/se-sign-update.service" &&
      put 0644 se-sign-update.timer "$units/se-sign-update.timer" || return 1
  fi
  # The APNs key, if this VM has one: root-only on disk, handed to the relay by systemd.
  if [ -e "$etc/apns.p8" ]; then
    if [ -z "$R" ]; then chown root:root "$etc/apns.p8" || return 1; fi
    chmod 0600 "$etc/apns.p8" &&
      install -d -m 0755 "$units/se-sign.service.d" &&
      put 0644 se-sign-apns.conf "$units/se-sign.service.d/apns.conf" || return 1
    echo "APNs key: root-only, loaded as a credential. Set apns.key_file to /run/credentials/se-sign.service/apns.p8"
  fi
}

install -d -m 0755 "$etc"
if [ ! -e "$etc/config.json" ]; then
  cat > "$etc/config.json" <<CFG
{
  "name": "$name",
  "url": "$url",
  "listen": "0.0.0.0:7443",
  "allow_from": ["$allow"],
  "ntfy_url": "",
  "timeout_seconds": 60,
  "rate": {"max": 20, "window_seconds": 600}
}
CFG
  chmod 0644 "$etc/config.json"
  echo "wrote $etc/config.json"
else
  echo "kept $etc/config.json"
fi

if ! put_new || ! start_relay; then
  echo "the new relay does not answer. Look at: journalctl -u se-sign" >&2
  [ "$had" = 1 ] || die "This server had no earlier relay to go back to."
  put_back || die "could not put back the files in $prev"
  start_relay old || die "Put back the earlier files, but that relay does not answer either."
  rm -f "$prev.keep"
  die "Put back the earlier files. The earlier relay runs again."
fi
rm -f "$prev.keep"
forget_updates
"$bin/se-sign" version
[ "$had" = 0 ] || echo "To go back to the earlier files: install.sh --rollback"
note_updates
echo "Next: on the Mac or phone, run 'sudo se-sign pair' here and open the link in SE Sign."
echo "Then, as $user: se-sign-git-setup   (sets git to sign through the phone when asked)"
if [ "$updater" = 0 ]; then
  echo "This folder has no updater (se-sign-update): this server gets no automatic updates from it."
elif [ ! -e "$etc/update/source" ]; then
  echo "Automatic updates: se-sign-update enable <commit>   (a full commit ID of main that you trust)"
fi
