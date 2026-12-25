#!/bin/bash
# Builds and starts the Agent Sign Linux test on a Docker network of its own:
# - <prefix>-server (host name "server", Debian 13, OpenSSH 10) at <subnet>.10, with the session
#   cap from contrib/host.
# - <prefix>-build-vm (Ubuntu 24.04, OpenSSH 9.6) at <subnet>.20, running the relay "build-vm",
#   stand-ins for its updater and for Apple's push service, and the unlock helper from contrib/vm,
#   with the agent user "agent".
#   e2e/run.sh test    start a new set, run the Go phone (e2e/phone) against it, remove the set.
#                      Names, network, and port are free ones, so it can run next to other sets.
#   e2e/run.sh up      build and start a set for the Swift phone on the Mac (LinuxE2ETests in
#                      app/AgentSignCore), which wants the defaults below. It replaces that set.
#   e2e/run.sh down    remove the containers, the network, and the images
# Settings for up and down, from the environment:
#   AGENT_SIGN_E2E_PREFIX   start of every name    (default: agentsign)
#   AGENT_SIGN_E2E_SUBNET   the first three bytes  (default: 10.77.0)
#   AGENT_SIGN_E2E_PORT     the relay's port on 127.0.0.1 (default: 17443)
# For test: AGENT_SIGN_E2E_USER is the user on the server, root (default) or deploy, the normal user of
# contrib/host/60-agent-sign.conf.
# The base images are not pinned on purpose: a new sshd log format must fail this test.
set -euo pipefail
# The images keep the modes of the files made here. ssh refuses a config that a group can write.
umask 022
cd "$(dirname "$0")"
mode=${1:-up}
case "$mode" in up|down|test) ;; *) echo "usage: e2e/run.sh [up|down|test]" >&2; exit 2 ;; esac
PREFIX=${AGENT_SIGN_E2E_PREFIX:-agentsign}
SUBNET=${AGENT_SIGN_E2E_SUBNET:-10.77.0}
PORT=${AGENT_SIGN_E2E_PORT:-17443}
SSH_USER=${AGENT_SIGN_E2E_USER:-root}
case "$SSH_USER" in root|deploy) ;; *) echo "AGENT_SIGN_E2E_USER must be root or deploy" >&2; exit 2 ;; esac
if [ "$mode" = test ]; then
  PREFIX=agentsign-ci-$$-$RANDOM
  PORT=   # Docker picks a free one
fi
NET=$PREFIX-e2e
down() {
  docker rm -f "$PREFIX-server" "$PREFIX-build-vm" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  docker image rm "$PREFIX-e2e-server" "$PREFIX-e2e-vm" >/dev/null 2>&1 || true
}
if [ "$mode" = down ]; then down; exit 0; fi
build=$(mktemp -d)
keep=0
trap 'rm -rf "$build"; [ "$keep" = 1 ] || down' EXIT
trap 'exit 1' INT TERM
down

network() { docker network create --subnet "$SUBNET.0/24" --gateway "$SUBNET.254" "$NET"; }
if [ "$mode" = test ]; then
  # Another set can hold a subnet, so try some.
  for try in 1 2 3 4 5 6 7 8 9 10; do
    SUBNET=10.77.$((RANDOM % 250 + 1))
    if network >/dev/null 2>"$build/err"; then break; fi
    [ "$try" != 10 ] || { cat "$build/err" >&2; exit 1; }
  done
else
  network >/dev/null
fi
SERVER_IP=$SUBNET.10
VM_IP=$SUBNET.20

arch=$(docker info --format '{{.Architecture}}'); case "$arch" in aarch64|arm64) GOARCH=arm64 ;; *) GOARCH=amd64 ;; esac
mkdir "$build/vm" "$build/server"
# A Go older than the go line in go.mod fetches that version, unless GOTOOLCHAIN=local is set.
# The build scripts set the release and the commit in the same way.
export AGENT_SIGN_E2E_RELEASE=1.0.0-e2e AGENT_SIGN_E2E_COMMIT=0123456789abcdef0123456789abcdef01234567
flags="-X main.version=$AGENT_SIGN_E2E_RELEASE -X main.commit=$AGENT_SIGN_E2E_COMMIT"
(cd ../relay && for c in agent-sign agent-sign-git; do GOOS=linux GOARCH=$GOARCH CGO_ENABLED=0 go build -ldflags "$flags" -o "$build/vm/$c" ./cmd/$c; done)
(cd phone && GOOS=linux GOARCH=$GOARCH CGO_ENABLED=0 go build -o "$build/vm/fakeapns" ./fakeapns)
# The relay machine: the relay, the unlock helper, and the host stanza pointed at the server.
install -m 0755 start-vm fake-updater ../contrib/vm/agent-sign-unlock ../contrib/vm/agent-sign-lock "$build/vm/"
install -m 0644 Dockerfile.vm config.json "$build/vm/"
install -m 0644 ../contrib/vm/unlock.conf.example "$build/vm/unlock.conf"
sed -e "s/^\([[:space:]]*\)HostName .*/\1HostName $SERVER_IP/" -e "s/^\([[:space:]]*\)User .*/\1User $SSH_USER/" ../contrib/vm/50-agent-sign.conf > "$build/vm/50-agent-sign.conf"
# The server: the cap, set for this relay machine.
install -m 0755 start-server journalctl-shim ../contrib/host/agent-sign-session-cap "$build/server/"
install -m 0644 Dockerfile.host ../contrib/host/60-agent-sign.conf "$build/server/"
sed -e "s/^SRC=.*/SRC=$VM_IP/" -e "s/^RELAY_NAME=.*/RELAY_NAME=build-vm/" -e "s/^USER=.*/USER=$SSH_USER/" ../contrib/host/session-cap.conf.example > "$build/server/session-cap.conf"
docker build -q -t "$PREFIX-e2e-server" -f "$build/server/Dockerfile.host" "$build/server" >/dev/null
docker build -q -t "$PREFIX-e2e-vm" -f "$build/vm/Dockerfile.vm" "$build/vm" >/dev/null
# As root on a real server has: the cap must see the processes of a normal user's connection.
docker run -d --name "$PREFIX-server" --cap-add SYS_PTRACE --hostname server --network "$NET" --ip "$SERVER_IP" "$PREFIX-e2e-server" >/dev/null
docker run -d --name "$PREFIX-build-vm" --add-host api.push.apple.com:127.0.0.1 --add-host api.sandbox.push.apple.com:127.0.0.1 --hostname build-vm --network "$NET" --ip "$VM_IP" -p "127.0.0.1:$PORT:7443" "$PREFIX-e2e-vm" >/dev/null
# The relay machine pins the server's host key, as contrib/README.md describes. This also waits
# until sshd and the relay are up.
docker exec "$PREFIX-build-vm" sh -c "
  for i in \$(seq 60); do
    ssh-keyscan -t ed25519,ecdsa $SERVER_IP 2>/dev/null > /etc/ssh/agent-sign_known_hosts
    [ -s /etc/ssh/agent-sign_known_hosts ] && [ -S /run/agent-sign/agent.sock ] && agent-sign status >/dev/null 2>&1 && exit 0
    sleep 0.5
  done
  exit 1" || {
  echo "e2e/run.sh: the relay or sshd did not start" >&2
  docker logs "$PREFIX-build-vm" >&2 || true
  docker logs "$PREFIX-server" >&2 || true
  exit 1
}
docker exec "$PREFIX-build-vm" sh -c 'ls -la /run/agent-sign; ssh -V'
docker exec "$PREFIX-server" sh -c 'sshd -V 2>&1 | head -1'
address=$(docker port "$PREFIX-build-vm" 7443/tcp | head -n 1)
echo "up: relay on $address"
if [ "$mode" = up ]; then keep=1; exit 0; fi

export AGENT_SIGN_E2E_PREFIX=$PREFIX AGENT_SIGN_E2E_SUBNET=$SUBNET AGENT_SIGN_E2E_URL=http://$address
export AGENT_SIGN_E2E_USER=$SSH_USER
if ! (cd phone && go test -tags e2e -count=1 -v -run '^TestE2E$' .); then
  echo "== the relay's log" >&2; docker logs "$PREFIX-build-vm" >&2 || true
  echo "== sshd's log" >&2; docker exec "$PREFIX-server" cat /var/log/sshd.log >&2 || true
  exit 1
fi
