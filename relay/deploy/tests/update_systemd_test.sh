#!/bin/bash
# Runs the real updater, units, install.sh, and relay under systemd in a throwaway container.
# It needs Docker, Go, and the network for the image, so it runs only when you name the Docker command:
#   AGENT_SIGN_TEST_DOCKER=docker relay/deploy/tests/update_systemd_test.sh
#   AGENT_SIGN_TEST_DOCKER="sudo docker" AGENT_SIGN_TEST_IMAGE=debian:bookworm ...
# The container is privileged, because systemd needs its own cgroups. It has throwaway keys only.
set -euo pipefail
[ -n "${AGENT_SIGN_TEST_DOCKER:-}" ] || { echo "SKIP: set AGENT_SIGN_TEST_DOCKER to run the container test"; exit 0; }
read -ra docker <<< "$AGENT_SIGN_TEST_DOCKER"
image=${AGENT_SIGN_TEST_IMAGE:-debian:trixie}
deploy=$(cd "$(dirname "$0")/.." && pwd)
top=$(cd "$deploy/../.." && pwd)
name=agent-sign-updater-test-$$
unset SSH_AUTH_SOCK
umask 022
tmp=$(mktemp -d)
cleanup() {
  "${docker[@]}" rm -f "$name" >/dev/null 2>&1 || true
  "${docker[@]}" rmi "$name" >/dev/null 2>&1 || true
  # The files in a Go module cache are read-only.
  chmod -R u+w "$tmp" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT
fail() {
  echo "FAIL: $*" >&2
  in_c 'journalctl --no-pager -o cat -n 80 -u agent-sign-update -u agent-sign; agent-sign-update status' >&2 || true
  exit 1
}
in_c() { "${docker[@]}" exec "$name" bash -c "$1"; }
eq() { [ "$1" = "$2" ] || fail "$3: got '$1', want '$2'"; }

# --- A repo with throwaway keys.
export HOME=$tmp GIT_CONFIG_GLOBAL=$tmp/gitconfig GIT_CONFIG_NOSYSTEM=1
goroot=$(cd "$top/relay" && go env GOROOT)
modcache=$(cd "$top/relay" && go env GOMODCACHE)
export GOMODCACHE=$modcache
git config --global user.name Test
git config --global user.email test@example.com
git config --global gpg.format ssh
git config --global user.signingkey "$tmp/key"
git config --global init.defaultBranch main
ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"
w=$tmp/work
git init -q --bare "$tmp/repo.git"
git init -q "$w"
mkdir "$w/relay"
(cd "$top/relay" && cp -R cmd internal deploy go.mod go.sum "$w/relay/")
echo "owner namespaces=\"git\" $(cut -d' ' -f1,2 "$tmp/key.pub") test" > "$w/allowed_signers"
main=$w/relay/cmd/agent-sign/main.go
commit() {
  git -C "$w" add -A
  git -C "$w" commit -q -S --allow-empty -m "$1"
  git -C "$w" push -q -f "$tmp/repo.git" HEAD:main
  git -C "$w" rev-parse HEAD
}
ends_on() { sed -i 's/^\tcase "serve":$/&\n\t\tos.Exit(0)/' "$main"; }
crash_on() { sed -i 's/^\tcase "serve":$/&\n\t\tos.Exit(1)/' "$main"; }
clean=$(cat "$main")
A=$(commit "The first commit")
AGENT_SIGN_GO=local "$w/relay/deploy/build.sh" "$tmp/bundle" >/dev/null
# The updater gets the modules from the module cache of this machine, not from the network.
(cd "$w/relay" && go mod download)
mkdir -p "$tmp/modproxy/golang.org"
cp -R "$modcache/cache/download/golang.org/x" "$tmp/modproxy/golang.org/"
chmod -R a+rX "$tmp/modproxy"
chmod 755 "$tmp"
cat > "$tmp/proxy.conf" <<'CONF'
[Service]
Environment=GOPROXY=file:///t/modproxy AGENT_SIGN_UPDATE_GOPROXY=file:///t/modproxy
CONF

# --- The container
cat > "$tmp/Dockerfile" <<DOCKER
FROM $image
RUN apt-get update -qq && apt-get install -y -qq systemd systemd-sysv dbus git openssh-client ca-certificates procps >/dev/null
RUN useradd -m agent
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
DOCKER
"${docker[@]}" build -q -t "$name" - < "$tmp/Dockerfile" >/dev/null
"${docker[@]}" run -d --name "$name" --privileged --cgroupns=private --tmpfs /run --tmpfs /tmp \
  -v "$tmp:/t:ro" "$name" >/dev/null
# A copy, because the updater's users must be able to read it.
tar -C "$goroot" -c . | "${docker[@]}" exec -i "$name" sh -c \
  'mkdir -p /usr/local/go && tar -x --no-same-owner -C /usr/local/go && chmod -R a+rX /usr/local/go'
boot() {
  for _ in $(seq 60); do
    case $(in_c 'systemctl is-system-running' 2>/dev/null || true) in running | degraded) break ;; esac
    sleep 1
  done
  # As on a real host. Without it the relay does not see its credentials in the container.
  in_c 'mount --make-rshared /'
  in_c 'git daemon --base-path=/t --export-all --detach --reuseaddr --listen=127.0.0.1 /t/repo.git' ||
    fail "git daemon"
}
# The daemon reads a repo of another user.
"${docker[@]}" exec "$name" git config --system --add safe.directory '*'
boot
installed() { in_c 'agent-sign version' | sed 's/.*+//'; }
answers() { in_c 'agent-sign status' | head -n 1; }
json_has() { grep -qF -- "$1" <<< "$(in_c 'cat /run/agent-sign-update/status.json')" || fail "status.json has no '$1'"; }
status_has() { grep -qF -- "$1" <<< "$(in_c 'agent-sign-update status')" || fail "the status has no '$1'"; }

in_c '/t/bundle/install.sh vm https://x.example 10.0.0.2 agent' >/dev/null || fail "install.sh"
eq "$(answers)" "pending 0" "the first relay"
in_c 'install -D -m 644 /t/proxy.conf /etc/systemd/system/agent-sign-update.service.d/proxy.conf && systemctl daemon-reload'
in_c 'ls /usr/local/sbin/agent-sign-update /etc/systemd/system/agent-sign-update.timer' >/dev/null || fail "install.sh left out the updater"
echo "ok: install.sh from a real bundle ($("${docker[@]}" exec "$name" systemctl --version | head -n 1))"

in_c "agent-sign-update enable $A --repo git://127.0.0.1/repo.git" >/dev/null || fail "enable"

# The desk shows this command, with no source.
in_c "agent-sign-update enable $A" >/dev/null || fail "enable again, with no --repo"
status_has "Source: main of git://127.0.0.1/repo.git"

commit "Not a release" >/dev/null
in_c 'agent-sign-update now' >/dev/null || fail "a commit that is not a release made the service fail"
eq "$(installed)" "$A" installed
status_has "it is not a release"
json_has '"mode":"on","state":"not_release"'
echo "ok: not a release"

C=$(commit "Agent Sign release: 1.4.0")
in_c 'agent-sign-update now' >/dev/null || fail "a good release"
eq "$(installed)" "$C" installed; eq "$(answers)" "pending 0" relay
status_has "ok: installed $C"
eq "$(in_c 'agent-sign version')" "agent-sign 1.4.0+$C" version
eq "$(in_c 'runuser -u agent-sign -- cat /run/agent-sign-update/status.json' | sed 's/,"checked.*//')" '{"mode":"on","state":"idle","target":"","error":""' "the state for the relay"
# shellcheck disable=SC2016 # the shell in the container expands it
in_c '[ -z "$(find /var/lib/private/agent-sign-update -mindepth 1)" ] && [ ! -e /var/lib/private/agent-sign-update-check ]' || fail "files stay"
echo "ok: good release"

crash_on
D=$(commit "Agent Sign release: crashes")
if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
eq "$(installed)" "$C" installed; eq "$(answers)" "pending 0" relay
status_has "Skipped (failed): $D"
echo "ok: roll back"

# A relay that ends with exit code 0 leaves the unit "inactive", as a stopped relay does.
printf '%s\n' "$clean" > "$main"; ends_on
D=$(commit "Agent Sign release: ends")
if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that ends passed"; fi
eq "$(installed)" "$C" installed; eq "$(answers)" "pending 0" relay
status_has "Skipped (failed): $D"
echo "ok: roll back of a relay that ends"

# wait_for_swap: starts an update and returns while it checks the new relay.
wait_for_swap() {
  in_c 'systemctl start --no-block agent-sign-update'
  for _ in $(seq 600); do
    if in_c '[ -e /etc/agent-sign/update/installing ]'; then sleep 4; return 0; fi
    sleep 0.3
  done
  fail "the update did not start to install"
}
# The owner stops the relay while the updater checks the new one.
printf '%s\n' "$clean" > "$main"
commit "Agent Sign release: good, but stopped" >/dev/null
wait_for_swap
in_c 'systemctl stop agent-sign'
for _ in $(seq 60); do
  [ "$(in_c 'systemctl show -p ActiveState --value agent-sign-update')" = activating ] || break
  sleep 1
done
eq "$(in_c 'systemctl is-active agent-sign' || true)" inactive "the stopped relay"
eq "$(installed)" "$C" "installed after a stop"
status_has "you stopped the relay"
in_c 'systemctl start agent-sign'
echo "ok: relay stopped in the check"

crash_on
E=$(commit "Agent Sign release: crashes, and the updater is killed")
# Some kernels kill "finish" too. The second round does that on each kernel. The third round also kills
# the first try of agent-sign-update-recover.service.
# shellcheck disable=SC2016 # the shell in the container expands it
kill_finish='[Service]\nExecStopPost=\nExecStopPost=+/bin/sh -c "kill -KILL $$$$"\n'
# shellcheck disable=SC2016
kill_recover='[Service]\nRestartSec=5\nExecStartPre=/bin/sh -c "[ -e /run/killed ] || { touch /run/killed; kill -KILL $$$$; }"\n'
conf_d=/etc/systemd/system/agent-sign-update
for round in "killed install" "killed install, and a killed finish" "killed install, finish, and recovery"; do
  in_c 'rm /etc/agent-sign/update/last-check'
  wait_for_swap
  in_c 'systemctl kill -s KILL agent-sign-update'
  # "finish" or agent-sign-update-recover.service rolls back, and then the relay starts.
  for _ in $(seq 60); do
    if [ "$(in_c 'systemctl show -p ActiveState --value agent-sign-update')" = failed ] &&
      in_c "grep -qs 'the install of $E was interrupted' /etc/agent-sign/update/last-check" &&
      [ "$(answers)" = "pending 0" ]; then break; fi
    sleep 1
  done
  eq "$(installed)" "$C" "$round: installed"; eq "$(answers)" "pending 0" "$round: relay"
  status_has "the install of $E was interrupted"
  echo "ok: $round"
  case $round in
    "killed install") in_c "printf '$kill_finish' > $conf_d.service.d/kill.conf" ;;
    *finish) in_c "mkdir -p $conf_d-recover.service.d && printf '$kill_recover' > $conf_d-recover.service.d/kill.conf" ;;
    *) in_c "[ -e /run/killed ] && rm $conf_d.service.d/kill.conf $conf_d-recover.service.d/kill.conf" || fail "the recovery was not killed" ;;
  esac
  in_c 'systemctl daemon-reload'
done

wait_for_swap
"${docker[@]}" kill "$name" >/dev/null
"${docker[@]}" start "$name" >/dev/null
boot
# The boot put back the relay. No check ran.
eq "$(installed)" "$C" "installed after a power loss"; eq "$(answers)" "pending 0" "relay after a power loss"
status_has "the install of $E was interrupted"
json_has '"state":"failed","target":"'"$E"'"'
if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
eq "$(installed)" "$C" "installed after the next check"; eq "$(answers)" "pending 0" "relay after the next check"
echo "ok: power loss in an install"

# A relay in a crash loop, at the start limit of systemd, gets the fix.
in_c 'cp /usr/local/bin/agent-sign /root/good; printf "#!/bin/sh\nexit 1\n" > /usr/local/bin/x; chmod 755 /usr/local/bin/x; mv /usr/local/bin/x /usr/local/bin/agent-sign; systemctl restart agent-sign; sleep 15'
printf '%s\n' "$clean" > "$main"
F=$(commit "Agent Sign release: repaired")
in_c 'systemctl start agent-sign-update.service' || fail "the fix for a crash loop"
eq "$(installed)" "$F" installed; eq "$(answers)" "pending 0" relay
echo "ok: fix for a crash loop"

in_c 'systemctl stop agent-sign'
G=$(commit "Agent Sign release: for a stopped relay")
in_c 'agent-sign-update now' >/dev/null || fail "an update of a stopped relay"
eq "$(installed)" "$G" installed
eq "$(in_c 'systemctl is-active agent-sign' || true)" inactive relay
in_c 'systemctl start agent-sign'
echo "ok: a stopped relay stays stopped"

in_c 'agent-sign-update rollback' >/dev/null || fail rollback
eq "$(installed)" "$F" "installed after rollback"; eq "$(answers)" "pending 0" relay
in_c 'agent-sign-update now' >/dev/null; eq "$(installed)" "$F" "installed after rollback and a check"
echo "ok: rollback"

# A second APNs key, and a relay from before apns.sandbox: it does not start with that field.
config=/etc/agent-sign/config.json cred=/run/credentials/agent-sign.service
# shellcheck disable=SC2016 # the backticks are Go
sed -i 's/`json:"sandbox"`/`json:"later"`/' "$w/relay/internal/server/config.go"
! grep -q '"sandbox"' "$w/relay/internal/server/config.go" || fail "the older relay knows the field"
J=$(commit "Agent Sign release: does not know the sandbox key")
in_c 'agent-sign-update now' >/dev/null || fail "the older relay"
eq "$(installed)" "$J" installed
for k in apns apns-sandbox; do openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$tmp/$k.p8" 2>/dev/null; done
chmod 644 "$tmp"/*.p8
printf '[Service]\nLoadCredential=apns-sandbox.p8:/etc/agent-sign/apns-sandbox.p8\n' > "$tmp/apns-sandbox.conf"
in_c 'install -m 600 /t/apns.p8 /t/apns-sandbox.p8 /etc/agent-sign/
  install -D -m 644 /t/work/relay/deploy/agent-sign-apns.conf /etc/systemd/system/agent-sign.service.d/apns.conf
  install -m 644 /t/apns-sandbox.conf /etc/systemd/system/agent-sign.service.d/ && systemctl daemon-reload'
in_c "cp $config /root/config"
sandbox_on() { in_c "sed '1a \"apns\":{\"key_file\":\"$cred/apns.p8\",\"key_id\":\"K\",\"team_id\":\"T\",\"topic\":\"com.example.agentsign\",\"sandbox\":{\"key_file\":\"$cred/apns-sandbox.p8\",\"key_id\":\"S\"}},' /root/config > $config"; }
sandbox_off() { in_c "cat /root/config > $config; systemctl reset-failed agent-sign; systemctl restart agent-sign; sleep 2"; }

# Too early: the update fails, and then the older relay does not start either.
sandbox_on
git -C "$w" checkout -q "$G" -- relay && crash_on
K=$(commit "Agent Sign release: knows the sandbox key, and crashes")
if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
eq "$(installed)" "$J" installed
status_has "The roll back had a problem too."; status_has "Skipped (failed): $K"
grep -qF 'unknown field "sandbox"' <<< "$(in_c 'journalctl --no-pager -o cat -n 20 -u agent-sign')" || fail "the journal does not name the field"
sandbox_off
eq "$(answers)" "pending 0" "the older relay without the field"

# In the right order: the relay reads both root-only keys, and a roll back keeps the field.
printf '%s\n' "$clean" > "$main"
L=$(commit "Agent Sign release: knows the sandbox key")
in_c 'agent-sign-update now' >/dev/null || fail "the relay that knows the field"
sandbox_on
in_c 'systemctl restart agent-sign && sleep 2'
eq "$(answers)" "pending 0" "the relay with the field"
in_c 'agent-sign health' >/dev/null || fail "a key did not load"
if in_c "runuser -u agent-sign -- cat /etc/agent-sign/apns-sandbox.p8" >/dev/null 2>&1; then fail "the sandbox key is not root-only"; fi
crash_on
commit "Agent Sign release: crashes with the sandbox key" >/dev/null
if in_c 'agent-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
eq "$(installed)" "$L" installed; eq "$(answers)" "pending 0" "relay after the roll back with the field"
printf '%s\n' "$clean" > "$main"
sandbox_off
echo "ok: a config with a sandbox key"

# A paired device asks for a check. The relay's user can put anything in its folder.
in_c 'mkdir -p /etc/systemd/system/agent-sign-update-request.service.d && printf "[Service]\nEnvironment=AGENT_SIGN_UPDATE_REQUEST_GAP=20\n" > /etc/systemd/system/agent-sign-update-request.service.d/gap.conf && systemctl daemon-reload'
# request <command>: runs it as the relay's user in /run/agent-sign, and waits for the end of the check.
request() {
  in_c "echo 1 > /etc/agent-sign/update/last-check; cd /run/agent-sign && runuser -u agent-sign -- sh -c '$1'"
  for _ in $(seq 120); do
    # shellcheck disable=SC2016
    if in_c '[ "$(cat /etc/agent-sign/update/last-check)" != 1 ] && ! ls -d /run/agent-sign/update-request' >/dev/null 2>&1; then return 0; fi
    sleep 0.5
  done
  fail "no check after: $1"
}
in_c 'echo keep > /root/keep; mkdir -m 777 /srv/keep; echo keep > /srv/keep/keep; chown -R agent-sign /srv/keep'
request 'echo 5 > update-request'
in_c 'runuser -u agent-sign -- touch /run/agent-sign/update-request'; sleep 3
in_c '[ -e /run/agent-sign/update-request ]' || fail "a second request did not wait"
request 'true'
request 'ln -s /root/keep update-request'
request 'ln -s /srv/keep update-request'
request 'mkdir -p update-request/a/b && ln -s /srv/keep update-request/c && mkfifo update-request/d'
request 'mkfifo update-request'
eq "$(in_c 'cat /root/keep /srv/keep/keep' | tr '\n' ' ')" "keep keep " "the files behind the links"
in_c 'systemctl is-active --quiet agent-sign-update-request.path' || fail "the path unit stopped"
# Many requests give one start in each gap.
n() { in_c 'journalctl -u agent-sign-update-request -o cat | grep -c "asked for a check"'; }
sleep 20; before=$(n)
# shellcheck disable=SC2016
in_c 'for _ in $(seq 100); do runuser -u agent-sign -- touch /run/agent-sign/update-request; sleep 0.05; done; sleep 12'
eq "$(n)" $((before + 1)) "starts after 100 requests"
# A request during a check gives one more check after it. A drop-in makes the first one slow.
echo "ok: requests of a paired device"
sleep 20
I=$(commit "Agent Sign release: asked for during a check")
in_c 'printf "[Service]\nExecStartPre=/bin/sleep 12\n" > /etc/systemd/system/agent-sign-update.service.d/slow.conf && systemctl daemon-reload'
in_c 'systemctl start --no-block agent-sign-update; sleep 4; runuser -u agent-sign -- touch /run/agent-sign/update-request; rm /etc/systemd/system/agent-sign-update.service.d/slow.conf; systemctl daemon-reload'
checks() { in_c "journalctl -u agent-sign-update -o cat | grep -c '^update: up to date at $I'" || true; }
for _ in $(seq 300); do
  if [ "$(checks)" = 1 ] && [ "$(in_c 'systemctl show -p ActiveState --value agent-sign-update')" = inactive ]; then break; fi
  sleep 0.5
done
eq "$(installed)" "$I" "installed by the check that ran"
eq "$(checks)" 1 "checks after the one that ran"
# An update restarts the relay. A request that waits must stay.
in_c 'cd /run/agent-sign && runuser -u agent-sign -- touch marker && systemctl restart agent-sign && sleep 1 && ls marker' >/dev/null || fail "a restart removed the request"
eq "$(answers)" "pending 0" "the relay after a restart"
echo "ok: a request during a check"

in_c 'agent-sign-update disable' >/dev/null; json_has '"mode":"off"'
eq "$(in_c 'systemctl is-active agent-sign-update-request.path' || true)" inactive "the path unit when updates are off"

in_c 'rm -r /srv/keep /etc/systemd/system/agent-sign-update*.d; /t/bundle/install.sh --uninstall --purge' >/dev/null || fail uninstall
eq "$(in_c 'find / -xdev -name "*agent-sign*" -not -path "/proc/*" -not -path "/usr/local/go/*" -not -path "/var/log/*" -not -path "/sys/*" -not -path "/tmp/*" -not -path "/run/*" -not -path "/var/tmp/*"')" "" "files after the uninstall"
if in_c 'id agent-sign' >/dev/null 2>&1; then fail "the user stays"; fi
echo "ok: uninstall"
echo PASS
