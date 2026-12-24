#!/bin/sh
# Installs or updates the Agent Sign relay on a Linux server. Run as root, from the folder that build.sh made.
#   install.sh <relay name> <phone URL> <allowed source IP> <user to allow>
#   install.sh build-vm https://signer.example.com 10.0.0.2 agent
#   install.sh --rollback [--force]   Put back the files from before the last install.sh run.
#                                     --force: also when the paired devices cannot use that relay.
#   install.sh --uninstall [--purge]  Remove the relay and the updater. Keep the config, the relay's
#                                     key, and the pairing. --purge deletes them too. Files of
#                                     other Agent Sign tools in /etc/agent-sign stay.
# It never overwrites an existing /etc/agent-sign/config.json or the relay's state.
# When the new relay does not answer, it puts back the old files.
# It installs the updater too (agent-sign-update and its units), but does not turn it on.
set -eu
usage() { sed -n 3,9p "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }
die() { echo "$*" >&2; exit 1; }

# AGENT_SIGN_INSTALL_ROOT puts every path below another folder. The tests use it.
R=${AGENT_SIGN_INSTALL_ROOT:-}
etc=$R/etc/agent-sign
bin=$R/usr/local/bin
sbin=$R/usr/local/sbin
units=$R/etc/systemd/system
lib=$R/usr/local/lib/agent-sign
prev=$lib/previous-manual
# How long to wait for the relay to have no pending request, in seconds. 0: do not wait.
idle_wait=${AGENT_SIGN_INSTALL_IDLE_WAIT:-120}
# How long the relay may take to answer, and then must keep running, in seconds.
answer_wait=${AGENT_SIGN_INSTALL_ANSWER_WAIT:-30}
settle=${AGENT_SIGN_INSTALL_SETTLE:-3}

# put <mode> <file> <target file>: installs a root-owned file with a rename. So a program that runs
# keeps its old file, and an interrupted run leaves no half file.
put() {
  if [ -z "$R" ]; then install -m "$1" -o root -g root "$2" "$3.new"; else install -m "$1" "$2" "$3.new"; fi &&
    mv -f "$3.new" "$3"
}

# The files that an install replaces.
installed_files() {
  for f in "$bin/agent-sign" "$bin/agent-sign-git" "$bin/agent-sign-git-setup" "$sbin/agent-sign-update" \
    "$units/agent-sign.service" "$units/agent-sign-update.service" "$units/agent-sign-update.timer" \
    "$units/agent-sign-update-recover.service" \
    "$units/agent-sign.service.d/apns.conf"; do
    echo "$f"
  done
}

# pending: the number of pending requests. Empty when the relay does not answer.
pending() { "$bin/agent-sign" status -run "$R/run/agent-sign" 2>/dev/null | sed -n 's/^pending \([0-9][0-9]*\)$/\1/p' | head -n 1; }

# old_relay: true for a relay from before the command "status", when its process runs.
old_relay() {
  out=$("$bin/agent-sign" status -run "$R/run/agent-sign" 2>&1) && return 1
  case $out in *"unknown command"* | *usage:*) systemctl is-active --quiet agent-sign ;; *) return 1 ;; esac
}

# start_relay [old]: true when the relay starts, answers, and keeps running. With "old", a relay
# without the command "status" counts too.
start_relay() {
  systemctl daemon-reload || return 1
  systemctl enable --quiet agent-sign || return 1
  # A relay that crashed often can be at the start limit of systemd.
  systemctl reset-failed agent-sign 2>/dev/null || true
  systemctl restart agent-sign || return 1
  i=0
  while [ -z "$(pending)" ]; do
    if [ "${1:-}" = old ] && old_relay; then break; fi
    [ "$i" -lt "$answer_wait" ] || return 1
    sleep 1
    i=$((i + 1))
  done
  pid=$(systemctl show -p MainPID --value agent-sign) || return 1
  sleep "$settle"
  systemctl is-active --quiet agent-sign && [ "$(systemctl show -p MainPID --value agent-sign)" = "$pid" ]
}

# forget_updates: the updater must not go back to files from before this manual install.
forget_updates() {
  rm -f "$etc/update/installing"
  rm -rf "$lib/backup" "$lib/previous"
}

# interrupted: true when an earlier run was interrupted and each installed file is from $prev or from
# the build of that run. The installed files can then be a mix, and $prev is the good copy. $prev.keep
# holds the checksums of that build. After a later update, $prev is too old to go back to.
interrupted() {
  [ -e "$prev.keep" ] || return 1
  installed_files | while read -r f; do
    [ -e "$f" ] || continue
    cmp -s "$f" "$prev/$(echo "$f" | tr / _)" ||
      grep -q "^$(sha256sum < "$f" | cut -d' ' -f1) " "$prev.keep" || exit 1
  done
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
  if systemctl is-enabled --quiet agent-sign-update.timer 2>/dev/null; then
    echo "Automatic updates are on: the next check can install the newest release over these files."
    echo "To keep these files: agent-sign-update disable"
  fi
}

no_update_now() {
  case $(systemctl show -p ActiveState --value agent-sign-update.service 2>/dev/null || true) in
    active | activating | deactivating) die "an automatic update runs now. Try again when it is done." ;;
  esac
}

rollback() {
  no_update_now
  old=$prev/$(echo "$bin/agent-sign" | tr / _)
  [ -e "$old" ] || die "there are no earlier files in $prev"
  # The relay notes "auth": 2 for a device that signs its calls with v2. The device then stops v1.
  if [ "$1" = 0 ] && grep -Eqs '"auth": *2' "$R/var/lib/agent-sign/pairing.json" &&
    ! grep -q agent-sign-phone-v2 "$old"; then
    die "The earlier relay is too old for the paired devices. Nothing changed.
After an hour with the newer relay, a device gets only \"unauthorized\" from it, so you cannot approve.
The devices work again after an update to a newer relay. Do not pair them again.
To go back anyway: install.sh --rollback --force"
  fi
  put_back || die "could not put back the files in $prev"
  start_relay old || die "the earlier relay does not answer. Look at: journalctl -u agent-sign"
  forget_updates
  rm -f "$prev.keep"
  "$bin/agent-sign" version
  note_updates
}

uninstall() {
  no_update_now
  for u in agent-sign-update.timer agent-sign-update-recover.service agent-sign.service; do
    if [ -e "$units/$u" ]; then systemctl disable --now "$u"; fi
  done
  installed_files | while read -r f; do rm -f "$f" "$f.new" "$f.update-new"; done
  rmdir "$units/agent-sign.service.d" 2>/dev/null || true
  rm -rf "$lib" "$etc/update"
  for d in agent-sign-update agent-sign-update-check; do
    rm -rf "$R/var/lib/$d" "$R/var/lib/private/$d"
  done
  systemctl daemon-reload
  if [ "$1" = purge ]; then
    # Other Agent Sign tools can have their settings in this folder too: unlock.conf, session-cap.conf.
    rm -rf "$etc/config.json" "$etc/apns.p8" "$R/var/lib/agent-sign"
    if id agent-sign >/dev/null 2>&1; then userdel agent-sign; fi
    if getent group agent-sign >/dev/null; then groupdel agent-sign; fi
    echo "Removed the relay, the updater, the config, the keys, and the pairing. Remove the relay in the app too."
    if [ -d "$etc" ] && ! rmdir "$etc" 2>/dev/null; then
      echo "These files of other tools stay in $etc:"
      find "$etc" -mindepth 1 -maxdepth 1
    fi
  else
    echo "Removed Agent Sign. Kept $etc, $R/var/lib/agent-sign, and the user agent-sign."
    echo "To delete them too: install.sh --uninstall --purge"
  fi
  echo "The git settings from agent-sign-git-setup stay with each user. Remove gpg.ssh.program there."
}

[ -n "$R" ] || [ "$(id -u)" = 0 ] || die "run as root"
case "${1:-}" in
  --rollback)
    case "$#,${2:-}" in
      1,) rollback 0 ;;
      2,--force) rollback 1 ;;
      *) usage ;;
    esac
    exit 0 ;;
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
# fits <value> <pattern>: true when the pattern matches the whole value, as one line.
fits() { printf '%s' "$1" | tr '\n' ' ' | LC_ALL=C grep -Eqx "$2"; }
# A wrong value in a new config.json would stay there. The relay and the app have the same rules.
if [ ! -e "$etc/config.json" ]; then
  fits "$name" '[a-z0-9-]{1,32}' ||
    die "the relay name must be 1 to 32 of a-z, 0-9, and -, not '$name'"
  fits "$url" 'https://([A-Za-z0-9._-]+|\[[0-9a-fA-F:.]+\])(:[0-9]{1,5})?/?' ||
    die "the phone URL must be https://<host> or https://<host>:<port>, with no path, not '$url'"
  byte='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  fits "$allow" "$byte(\.$byte){3}|[0-9a-fA-F:]*:[0-9a-fA-F:.]*" ||
    die "the allowed source must be one IP address, not '$allow'"
fi
cd "$(dirname "$0")"
[ -e SHA256SUMS ] || die "no SHA256SUMS here. Run build.sh, copy its folder to this server, and run install.sh from it."
# Refuse files that do not match the build, and files that the build does not list.
sha256sum -c SHA256SUMS
files="agent-sign agent-sign-git agent-sign-git-setup agent-sign.service agent-sign-apns.conf"
updater=0
if [ -e agent-sign-update ]; then
  updater=1
  files="$files agent-sign-update agent-sign-update.service agent-sign-update.timer agent-sign-update-recover.service"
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
    die "the relay still has $n pending requests. Nothing changed. To not wait: AGENT_SIGN_INSTALL_IDLE_WAIT=0"
  [ "$waited" != 0 ] || echo "waiting for $n pending requests"
  sleep 2
  waited=$((waited + 2))
done

getent group agent-sign >/dev/null || groupadd --system agent-sign
id agent-sign >/dev/null 2>&1 || useradd --system --gid agent-sign --home-dir /var/lib/agent-sign --no-create-home --shell /usr/sbin/nologin agent-sign
usermod -aG agent-sign "$user"

# Keep the installed files for a rollback.
had=0
if [ -e "$bin/agent-sign" ]; then
  had=1
  if ! interrupted; then
    rm -rf "$prev.keep" "$prev.new"
    install -d -m 0755 "$lib" "$prev.new"
    installed_files | while read -r f; do
      if [ -e "$f" ]; then cp -p "$f" "$prev.new/$(echo "$f" | tr / _)" || exit 1; fi
    done
    rm -rf "$prev"
    mv "$prev.new" "$prev"
  fi
  cat SHA256SUMS >> "$prev.keep"
fi

# put_new: installs the files of the build.
put_new() {
  install -d -m 0755 "$bin" "$sbin" "$units" || return 1
  for f in agent-sign agent-sign-git agent-sign-git-setup; do
    put 0755 "$f" "$bin/$f" || return 1
  done
  put 0644 agent-sign.service "$units/agent-sign.service" || return 1
  # The updater. Its timer stays off until: agent-sign-update enable <commit>
  if [ "$updater" = 1 ]; then
    put 0755 agent-sign-update "$sbin/agent-sign-update" &&
      put 0644 agent-sign-update.service "$units/agent-sign-update.service" &&
      put 0644 agent-sign-update.timer "$units/agent-sign-update.timer" &&
      put 0644 agent-sign-update-recover.service "$units/agent-sign-update-recover.service" || return 1
  fi
  # The APNs key, if this VM has one: root-only on disk, handed to the relay by systemd.
  if [ -e "$etc/apns.p8" ]; then
    if [ -z "$R" ]; then chown root:root "$etc/apns.p8" || return 1; fi
    chmod 0600 "$etc/apns.p8" &&
      install -d -m 0755 "$units/agent-sign.service.d" &&
      put 0644 agent-sign-apns.conf "$units/agent-sign.service.d/apns.conf" || return 1
    echo "APNs key: root-only, loaded as a credential. Set apns.key_file to /run/credentials/agent-sign.service/apns.p8"
  fi
}

install -d -m 0755 "$etc"
wrote=0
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
  wrote=1
  echo "wrote $etc/config.json"
else
  echo "kept $etc/config.json"
  config=$(tr -d '[:space:]' < "$etc/config.json")
  for v in "\"name\":\"$name\"" "\"url\":\"$url\"" "\"$allow\""; do
    case $config in
      *"$v"*) ;;
      *) echo "It does not have $v, so that argument has no effect. Edit the file, then: systemctl restart agent-sign" ;;
    esac
  done
fi

if ! put_new || ! start_relay; then
  echo "the new relay does not answer. Look at: journalctl -u agent-sign" >&2
  # The next run must be able to write a config from other arguments.
  if [ "$wrote" = 1 ]; then rm -f "$etc/config.json"; echo "Removed the new $etc/config.json." >&2; fi
  if [ "$wrote" = 1 ] || [ "$had" = 0 ]; then
    # Without this, systemd starts the relay again and again.
    systemctl disable --now agent-sign || true
    die "There is no earlier relay to go back to, so the relay is off now. Run install.sh again after the repair."
  fi
  put_back || die "could not put back the files in $prev"
  start_relay old || die "Put back the earlier files, but that relay does not answer either."
  rm -f "$prev.keep"
  die "Put back the earlier files. The earlier relay runs again."
fi
rm -f "$prev.keep"
forget_updates
if [ "$updater" = 1 ]; then
  systemctl enable --quiet agent-sign-update-recover.service || echo "could not enable agent-sign-update-recover.service" >&2
fi
"$bin/agent-sign" version
[ "$had" = 0 ] || echo "To go back to the earlier files: install.sh --rollback"
note_updates
echo "Next: on the Mac or phone, run 'sudo agent-sign pair' here and open the link in Agent Sign."
echo "Then, as $user: agent-sign-git-setup   (sets git to sign through the phone when asked)"
if [ "$updater" = 0 ]; then
  echo "This folder has no updater (agent-sign-update): this server gets no automatic updates from it."
elif [ ! -e "$etc/update/source" ]; then
  echo "Automatic updates: agent-sign-update enable <commit>   (a full commit ID of main that you trust)"
fi
