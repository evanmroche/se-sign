#!/bin/sh
# Installs or updates the SE Sign relay on a Linux server. Run as root, from a folder that holds se-sign,
# se-sign-git, se-sign.service, se-sign-apns.conf, se-sign-git-setup, and SHA256SUMS (made by the build).
# With se-sign-update, se-sign-update.service, and se-sign-update.timer, it also installs the updater.
#   install.sh <relay name> <phone URL> <allowed source IP> <user to allow>
#   install.sh build-vm https://signer.example.com 10.0.0.2 agent
# It never overwrites an existing /etc/se-sign/config.json or the relay's state.
set -eu
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
[ $# = 4 ] || { sed -n 5,6p "$0" >&2; exit 1; }
name=$1 url=$2 allow=$3 user=$4
cd "$(dirname "$0")"
# Refuse files that do not match the build.
sha256sum -c SHA256SUMS
getent group se-sign >/dev/null || groupadd --system se-sign
id se-sign >/dev/null 2>&1 || useradd --system --gid se-sign --home-dir /var/lib/se-sign --no-create-home --shell /usr/sbin/nologin se-sign
id "$user" >/dev/null 2>&1 || { echo "no user $user" >&2; exit 1; }
usermod -aG se-sign "$user"
install -m 0755 -o root -g root se-sign se-sign-git se-sign-git-setup /usr/local/bin/
install -d -m 0755 -o root -g root /etc/se-sign
if [ ! -e /etc/se-sign/config.json ]; then
  cat > /etc/se-sign/config.json <<CFG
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
  chmod 0644 /etc/se-sign/config.json
  echo "wrote /etc/se-sign/config.json"
else
  echo "kept /etc/se-sign/config.json"
fi
install -m 0644 -o root -g root se-sign.service /etc/systemd/system/se-sign.service
# The updater. Its timer stays off until: se-sign-update enable <commit>
if [ -e se-sign-update ]; then
  install -m 0755 -o root -g root se-sign-update /usr/local/sbin/
  install -m 0644 -o root -g root se-sign-update.service se-sign-update.timer /etc/systemd/system/
fi
# The APNs key, if this VM has one: root-only on disk, handed to the relay by systemd.
if [ -e /etc/se-sign/apns.p8 ]; then
  chown root:root /etc/se-sign/apns.p8 && chmod 0600 /etc/se-sign/apns.p8
  install -d -m 0755 /etc/systemd/system/se-sign.service.d
  install -m 0644 -o root -g root se-sign-apns.conf /etc/systemd/system/se-sign.service.d/apns.conf
  echo "APNs key: root-only, loaded as a credential. Set apns.key_file to /run/credentials/se-sign.service/apns.p8"
fi
systemctl daemon-reload
systemctl enable se-sign >/dev/null 2>&1
systemctl restart se-sign
sleep 2
systemctl is-active se-sign
echo "Next: on the Mac or phone, run 'sudo se-sign pair' here and open the link in SE Sign."
echo "Then, as $user: se-sign-git-setup   (sets git to sign through the phone when asked)"
if [ -e se-sign-update ] && [ ! -e /etc/se-sign/update/source ]; then
  echo "Automatic updates: se-sign-update enable <commit>   (a full commit ID of main that you trust)"
fi
