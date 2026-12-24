#!/bin/bash
# Builds the bundle with build.sh and checks that it holds, and lists in SHA256SUMS, every file
# that install.sh installs. It needs Go and the modules. Without them it skips.
set -euo pipefail
deploy=$(cd "$(dirname "$0")/.." && pwd)
relay=$(cd "$deploy/.." && pwd)
command -v go >/dev/null || { echo "SKIP: no go"; exit 0; }
want=$(sed -n 's/^go //p' "$relay/go.mod")
fail() { echo "FAIL: $*" >&2; exit 1; }
grep -q "AGENT_SIGN_GO:-go$want}" "$deploy/build.sh" || fail "build.sh does not build with the Go $want of go.mod"
# With the right Go on PATH, do not download it again.
gov=go$want
[ "$(cd "$relay" && GOTOOLCHAIN=local go env GOVERSION 2>/dev/null)" != "$gov" ] || gov=local
(cd "$relay" && GOTOOLCHAIN=$gov go mod download 2>/dev/null) || { echo "SKIP: no Go $want or no modules"; exit 0; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
native=$(go env GOARCH)
sha() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
for arch in amd64 arm64; do
  out=$tmp/$arch
  GOARCH=$arch AGENT_SIGN_GO=$gov AGENT_SIGN_VERSION=test-1 "$deploy/build.sh" "$out" >/dev/null
  (cd "$out" && sha -c SHA256SUMS >/dev/null) || fail "$arch: SHA256SUMS does not match"
  got=$(cd "$out" && echo *)
  [ "$got" = "SHA256SUMS VERSION install.sh agent-sign agent-sign-apns.conf agent-sign-git agent-sign-git-setup agent-sign-update agent-sign-update-recover.service agent-sign-update.service agent-sign-update.timer agent-sign.service" ] ||
    fail "$arch: the bundle holds: $got"
  [ "$(wc -l < "$out/SHA256SUMS")" -eq 11 ] || fail "$arch: SHA256SUMS does not list every file"
  for f in agent-sign agent-sign-git agent-sign-git-setup agent-sign-update install.sh; do
    [ -x "$out/$f" ] || fail "$arch: $f is not executable"
  done
  # The rollback commands look for this text in a relay.
  grep -q agent-sign-phone-v2 "$out/agent-sign" || fail "$arch: no text of request auth v2 in agent-sign"
  if [ "$arch" = "$native" ] && [ "$(uname)" = Linux ]; then
    [ "$("$out/agent-sign" version)" = "agent-sign test-1" ] || fail "agent-sign version"
  fi
done
echo "PASS"
