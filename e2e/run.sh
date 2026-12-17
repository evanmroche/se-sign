#!/bin/bash
# Builds and starts the SE Sign Linux test on a Docker network 10.77.0.0/24:
# - sesign-server (host name "server", Debian 13, OpenSSH 10) at 10.77.0.10, with the session
#   cap from contrib/host.
# - sesign-build-vm (Ubuntu 24.04, OpenSSH 9.6) at 10.77.0.20, running the relay "build-vm" and
#   the unlock helper from contrib/vm, with the agent user "agent".
# The phone is the Swift test on the Mac (app/SESignCore, LinuxE2ETests), which reaches the
# relay on 127.0.0.1:17443.
#   e2e/run.sh up      build and start
#   e2e/run.sh down    remove the containers and the network
set -euo pipefail
cd "$(dirname "$0")"
NET=sesign-e2e
SERVER_IP=10.77.0.10
VM_IP=10.77.0.20
down() {
  docker rm -f sesign-server sesign-build-vm >/dev/null 2>&1 || true
  docker network rm $NET >/dev/null 2>&1 || true
}
if [ "${1:-up}" = down ]; then down; exit 0; fi
arch=$(docker info --format '{{.Architecture}}'); case "$arch" in aarch64|arm64) GOARCH=arm64 ;; *) GOARCH=amd64 ;; esac
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
mkdir "$build/vm" "$build/server"
(cd ../relay && for c in se-sign se-sign-git; do GOTOOLCHAIN=local GOOS=linux GOARCH=$GOARCH CGO_ENABLED=0 go build -o "$build/vm/$c" ./cmd/$c; done)
# The relay machine: the relay, the unlock helper, and the host stanza pointed at the server.
cp Dockerfile.vm start-vm config.json ../contrib/vm/se-sign-unlock ../contrib/vm/se-sign-lock "$build/vm/"
cp ../contrib/vm/unlock.conf.example "$build/vm/unlock.conf"
sed "s/^\([[:space:]]*\)HostName .*/\1HostName $SERVER_IP/" ../contrib/vm/50-se-sign.conf > "$build/vm/50-se-sign.conf"
# The server: the cap, set for this relay machine.
cp Dockerfile.host journalctl-shim ../contrib/host/se-sign-session-cap "$build/server/"
sed -e "s/^SRC=.*/SRC=$VM_IP/" -e "s/^RELAY_NAME=.*/RELAY_NAME=build-vm/" ../contrib/host/session-cap.conf.example > "$build/server/session-cap.conf"
docker build -q -t sesign-e2e-server -f "$build/server/Dockerfile.host" "$build/server" >/dev/null
docker build -q -t sesign-e2e-vm -f "$build/vm/Dockerfile.vm" "$build/vm" >/dev/null
down
docker network create --subnet 10.77.0.0/24 --gateway 10.77.0.254 $NET >/dev/null
docker run -d --name sesign-server --hostname server --network $NET --ip $SERVER_IP sesign-e2e-server >/dev/null
docker run -d --name sesign-build-vm --hostname build-vm --network $NET --ip $VM_IP -p 127.0.0.1:17443:7443 sesign-e2e-vm >/dev/null
sleep 2
# The relay machine pins the server's host key, as contrib/README.md describes.
docker exec sesign-build-vm sh -c "ssh-keyscan -t ed25519,ecdsa $SERVER_IP 2>/dev/null > /etc/ssh/se-sign_known_hosts"
docker exec sesign-build-vm sh -c 'ls -la /run/se-sign; ssh -V'
docker exec sesign-server sh -c 'sshd -V 2>&1 | head -1'
echo "up: relay on 127.0.0.1:17443"
