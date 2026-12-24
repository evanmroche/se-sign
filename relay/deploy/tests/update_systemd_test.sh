#!/bin/bash
# Runs the real updater, units, install.sh, and relay under systemd in a throwaway container.
# It needs Docker, Go, and the network for the image, so it runs only when you name the Docker command:
#   SE_SIGN_TEST_DOCKER=docker relay/deploy/tests/update_systemd_test.sh
#   SE_SIGN_TEST_DOCKER="sudo docker" SE_SIGN_TEST_IMAGE=debian:bookworm ...
# The container is privileged, because systemd needs its own cgroups. It has throwaway keys only.
set -euo pipefail
[ -n "${SE_SIGN_TEST_DOCKER:-}" ] || { echo "SKIP: set SE_SIGN_TEST_DOCKER to run the container test"; exit 0; }
read -ra docker <<< "$SE_SIGN_TEST_DOCKER"
image=${SE_SIGN_TEST_IMAGE:-debian:trixie}
deploy=$(cd "$(dirname "$0")/.." && pwd)
top=$(cd "$deploy/../.." && pwd)
name=sesign-updater-test-$$
unset SSH_AUTH_SOCK
umask 022
tmp=$(mktemp -d)
cleanup() {
  "${docker[@]}" rm -f "$name" >/dev/null 2>&1 || true
  "${docker[@]}" rmi "$name" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
fail() {
  echo "FAIL: $*" >&2
  in_c 'journalctl --no-pager -o cat -n 80 -u se-sign-update -u se-sign; se-sign-update status' >&2 || true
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
main=$w/relay/cmd/se-sign/main.go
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
SE_SIGN_GO=local SE_SIGN_VERSION=$A "$w/relay/deploy/build.sh" "$tmp/bundle" >/dev/null
# The updater gets the modules from the module cache of this machine, not from the network.
(cd "$w/relay" && go mod download)
mkdir -p "$tmp/modproxy/golang.org"
cp -R "$modcache/cache/download/golang.org/x" "$tmp/modproxy/golang.org/"
chmod -R a+rX "$tmp/modproxy"
chmod 755 "$tmp"
cat > "$tmp/proxy.conf" <<'CONF'
[Service]
Environment=GOPROXY=file:///t/modproxy SE_SIGN_UPDATE_GOPROXY=file:///t/modproxy
CONF
old=0
if git -c safe.directory='*' -C "$top" cat-file -e 'eb6cf25^{commit}' 2>/dev/null; then
  old=1
  mkdir "$tmp/old"
  for f in se-sign-update se-sign-update.service; do
    git -c safe.directory='*' -C "$top" show "eb6cf25:relay/deploy/$f" > "$tmp/old/$f"
  done
fi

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
  in_c 'git daemon --base-path=/t --export-all --detach --reuseaddr --listen=127.0.0.1 /t/repo.git' ||
    fail "git daemon"
}
# The daemon reads a repo of another user.
"${docker[@]}" exec "$name" git config --system --add safe.directory '*'
boot
installed() { in_c 'se-sign version' | cut -d' ' -f2; }
answers() { in_c 'se-sign status' | head -n 1; }
status_has() { grep -qF -- "$1" <<< "$(in_c 'se-sign-update status')" || fail "the status has no '$1'"; }

in_c '/t/bundle/install.sh vm https://x.example 10.0.0.2 agent' >/dev/null || fail "install.sh"
eq "$(answers)" "pending 0" "the first relay"
in_c 'install -D -m 644 /t/proxy.conf /etc/systemd/system/se-sign-update.service.d/proxy.conf && systemctl daemon-reload'
in_c 'ls /usr/local/sbin/se-sign-update /etc/systemd/system/se-sign-update.timer' >/dev/null || fail "install.sh left out the updater"
echo "ok: install.sh from a real bundle ($("${docker[@]}" exec "$name" systemctl --version | head -n 1))"

if [ $old = 1 ]; then
  in_c 'install -m 755 /t/old/se-sign-update /usr/local/sbin/ && install -m 644 /t/old/se-sign-update.service /etc/systemd/system/ && systemctl daemon-reload'
fi
in_c "se-sign-update enable $A --repo git://127.0.0.1/repo.git" >/dev/null || fail "enable"
if [ $old = 1 ]; then
  B=$(commit "SE Sign release: from the old updater")
  in_c 'se-sign-update now' >/dev/null || fail "the old updater"
  eq "$(installed)" "$B" "installed by the old updater"
  in_c 'cmp /usr/local/sbin/se-sign-update /t/work/relay/deploy/se-sign-update' || fail "the old updater kept its script"
  status_has "Last check:"
  echo "ok: update from the updater of eb6cf25"
else
  B=$A
fi

commit "Not a release" >/dev/null
in_c 'se-sign-update now' >/dev/null || fail "a commit that is not a release made the service fail"
eq "$(installed)" "$B" installed
status_has "it is not a release"
echo "ok: not a release"

C=$(commit "SE Sign release: good")
in_c 'se-sign-update now' >/dev/null || fail "a good release"
eq "$(installed)" "$C" installed; eq "$(answers)" "pending 0" relay
status_has "ok: installed $C"
# shellcheck disable=SC2016 # the shell in the container expands it
in_c '[ -z "$(find /var/lib/private/se-sign-update -mindepth 1)" ] && [ ! -e /var/lib/private/se-sign-update-check ]' || fail "files stay"
echo "ok: good release"

crash_on
D=$(commit "SE Sign release: crashes")
if in_c 'se-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
eq "$(installed)" "$C" installed; eq "$(answers)" "pending 0" relay
status_has "Skipped (failed): $D"
echo "ok: roll back"

# A relay that ends with exit code 0 leaves the unit "inactive", as a stopped relay does.
printf '%s\n' "$clean" > "$main"; ends_on
D=$(commit "SE Sign release: ends")
if in_c 'se-sign-update now' >/dev/null; then fail "a relay that ends passed"; fi
eq "$(installed)" "$C" installed; eq "$(answers)" "pending 0" relay
status_has "Skipped (failed): $D"
echo "ok: roll back of a relay that ends"

# wait_for_swap: starts an update and returns while it checks the new relay.
wait_for_swap() {
  in_c 'systemctl start --no-block se-sign-update'
  for _ in $(seq 600); do
    if in_c '[ -e /etc/se-sign/update/installing ]'; then sleep 4; return 0; fi
    sleep 0.3
  done
  fail "the update did not start to install"
}
# The owner stops the relay while the updater checks the new one.
printf '%s\n' "$clean" > "$main"
commit "SE Sign release: good, but stopped" >/dev/null
wait_for_swap
in_c 'systemctl stop se-sign'
for _ in $(seq 60); do
  [ "$(in_c 'systemctl show -p ActiveState --value se-sign-update')" = activating ] || break
  sleep 1
done
eq "$(in_c 'systemctl is-active se-sign' || true)" inactive "the stopped relay"
eq "$(installed)" "$C" "installed after a stop"
status_has "you stopped the relay"
in_c 'systemctl start se-sign'
echo "ok: relay stopped in the check"

crash_on
E=$(commit "SE Sign release: crashes, and the updater is killed")
wait_for_swap
in_c 'systemctl kill -s KILL se-sign-update'
for _ in $(seq 60); do
  [ "$(in_c 'systemctl show -p ActiveState --value se-sign-update')" != failed ] || break
  sleep 1
done
eq "$(installed)" "$C" "installed after a kill"; eq "$(answers)" "pending 0" "relay after a kill"
status_has "the install of $E was interrupted"
echo "ok: killed install"

wait_for_swap
"${docker[@]}" kill "$name" >/dev/null
"${docker[@]}" start "$name" >/dev/null
boot
# The boot put back the relay. No check ran.
eq "$(installed)" "$C" "installed after a power loss"; eq "$(answers)" "pending 0" "relay after a power loss"
status_has "the install of $E was interrupted"
if in_c 'se-sign-update now' >/dev/null; then fail "a relay that crashes passed"; fi
eq "$(installed)" "$C" "installed after the next check"; eq "$(answers)" "pending 0" "relay after the next check"
echo "ok: power loss in an install"

# A relay in a crash loop, at the start limit of systemd, gets the fix.
in_c 'cp /usr/local/bin/se-sign /root/good; printf "#!/bin/sh\nexit 1\n" > /usr/local/bin/x; chmod 755 /usr/local/bin/x; mv /usr/local/bin/x /usr/local/bin/se-sign; systemctl restart se-sign; sleep 15'
printf '%s\n' "$clean" > "$main"
F=$(commit "SE Sign release: repaired")
in_c 'systemctl start se-sign-update.service' || fail "the fix for a crash loop"
eq "$(installed)" "$F" installed; eq "$(answers)" "pending 0" relay
echo "ok: fix for a crash loop"

in_c 'systemctl stop se-sign'
G=$(commit "SE Sign release: for a stopped relay")
in_c 'se-sign-update now' >/dev/null || fail "an update of a stopped relay"
eq "$(installed)" "$G" installed
eq "$(in_c 'systemctl is-active se-sign' || true)" inactive relay
in_c 'systemctl start se-sign'
echo "ok: a stopped relay stays stopped"

in_c 'se-sign-update rollback' >/dev/null || fail rollback
eq "$(installed)" "$F" "installed after rollback"; eq "$(answers)" "pending 0" relay
in_c 'se-sign-update now' >/dev/null; eq "$(installed)" "$F" "installed after rollback and a check"
echo "ok: rollback"

in_c 'rm -r /etc/systemd/system/se-sign-update.service.d; /t/bundle/install.sh --uninstall --purge' >/dev/null || fail uninstall
eq "$(in_c 'find / -xdev -name "*se-sign*" -not -path "/proc/*" -not -path "/usr/local/go/*" -not -path "/var/log/*" -not -path "/sys/*" -not -path "/tmp/*" -not -path "/run/*" -not -path "/var/tmp/*"')" "" "files after the uninstall"
if in_c 'id se-sign' >/dev/null 2>&1; then fail "the user stays"; fi
echo "ok: uninstall"
echo PASS
