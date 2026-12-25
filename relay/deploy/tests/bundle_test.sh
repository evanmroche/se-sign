#!/bin/bash
# Builds the bundles with build.sh and checks that each holds, and lists in SHA256SUMS, every file
# that its install.sh installs. Also tests version.sh. It needs Go and the modules. Without them it skips.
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
# shellcheck disable=SC2034 # ${!os} reads them
linux="SHA256SUMS VERSION agent-sign agent-sign-apns.conf agent-sign-git agent-sign-git-setup agent-sign-update agent-sign-update-recover.service agent-sign-update-request.path agent-sign-update-request.service agent-sign-update.service agent-sign-update.timer agent-sign.service install.sh"
# shellcheck disable=SC2034
darwin="SHA256SUMS VERSION agent-sign agent-sign-git agent-sign-git-setup agent-sign-mac agent-sign.relay.plist install.sh"
commit=0123456789abcdef0123456789abcdef01234567
export AGENT_SIGN_RELEASE=1.4.0 AGENT_SIGN_COMMIT=$commit
for target in linux/amd64 linux/arm64 darwin/arm64; do
  os=${target%/*} arch=${target#*/}
  out=$tmp/$os-$arch
  GOOS=$os GOARCH=$arch AGENT_SIGN_GO=$gov "$deploy/build.sh" "$out" >/dev/null
  (cd "$out" && sha -c SHA256SUMS >/dev/null) || fail "$target: SHA256SUMS does not match"
  got=$(cd "$out" && LC_ALL=C && echo *)
  [ "$got" = "${!os}" ] || fail "$target: the bundle holds: $got"
  [ "$(wc -l < "$out/SHA256SUMS")" -eq $(($(wc -w <<<"$got") - 1)) ] || fail "$target: SHA256SUMS does not list every file"
  for f in "$out"/agent-sign{,-git,-git-setup} "$out/install.sh"; do
    [ -x "$f" ] || fail "$target: $f is not executable"
  done
  [ "$(cat "$out/VERSION")" = "1.4.0+$commit" ] || fail "$target: VERSION is $(cat "$out/VERSION")"
  if [ "$arch" = "$native" ] && [ "$(uname | tr '[:upper:]' '[:lower:]')" = "$os" ]; then
    [ "$("$out/agent-sign" version)" = "agent-sign 1.4.0+$commit" ] || fail "agent-sign version"
  fi
done
unset AGENT_SIGN_RELEASE AGENT_SIGN_COMMIT

# version.sh: a checkout, a checkout with changes, an archive, and a copy in another repo.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
r=$tmp/repo
mkdir -p "$r/relay/deploy"
cp "$deploy"/{version.sh,source-version,.gitattributes} "$r/relay/deploy/"
g() { git -C "$r" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
version() { "$1/relay/deploy/version.sh" | head -n 2 | tr '\n' ' '; }
is() { [ "$(version "$2")" = "$3 " ] || fail "$1: got '$(version "$2")', want '$3'"; }
archive() { rm -rf "$tmp/tree"; mkdir "$tmp/tree"; g archive HEAD | tar -x -C "$tmp/tree"; }
g init -q
is "no commit" "$r" "dev dev"
g add -A; g commit -q -m "Start"
is "no release" "$r" "dev $(g rev-parse HEAD)"
g commit -q --allow-empty -m "Agent Sign release: 1.4.0 with more text"
is "a release" "$r" "1.4.0 $(g rev-parse HEAD)"
eq() { [ "$1" = "$2" ] || fail "$3: got '$1', want '$2'"; }
number() { AGENT_SIGN_RELEASE=$1 "$r/relay/deploy/version.sh" | sed -n 3p; }
for v in 1 1.4 1.4.0; do eq "$(number $v)" $v "number of $v"; done
for v in dev 1.4.0-rc1 1.4.0.1 1.; do eq "$(number $v)" 0.0.0 "number of $v"; done
ln -s "$r" "$tmp/link"
is "a path with a link" "$tmp/link" "1.4.0 $(g rev-parse HEAD)"
# A Mac takes both paths for the same folder.
[ ! -e "$tmp/REPO" ] || is "a path in capital letters" "$tmp/REPO" "1.4.0 $(g rev-parse HEAD)"
archive; is "an archive" "$tmp/tree" "1.4.0 $(g rev-parse HEAD)"
g commit -q --allow-empty -m "Fix a typo"
is "after a release" "$r" "1.4.0 $(g rev-parse HEAD)"
archive; is "an archive of another commit" "$tmp/tree" "dev $(g rev-parse HEAD)"
echo >> "$r/relay/deploy/version.sh"
is "changes" "$r" "1.4.0 dev"
g checkout -q .
mkdir -p "$r/copy/relay/deploy"; cp "$deploy"/{version.sh,source-version} "$r/copy/relay/deploy/"
is "a copy in another repo" "$r/copy" "dev dev"
for bad in 'x" -X main.y=z' 'v1.4' '1.4.0;id' "1$(printf '%040d' 0)"; do
  g commit -q --allow-empty -m "Agent Sign release: $bad"
  case $(version "$r") in "dev "*) ;; *) fail "it took the release text $bad: $(version "$r")" ;; esac
done
echo "PASS"
