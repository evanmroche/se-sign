#!/bin/sh
# Builds a relay bundle: a folder with agent-sign, agent-sign-git, agent-sign-git-setup, install.sh, the
# files of the service, VERSION, and SHA256SUMS over all of them. Its install.sh installs it.
#   relay/deploy/build.sh [out dir]      (default: relay/dist/agent-sign-<release>-<commit>-<os>-<arch>)
# Settings from the environment:
#   GOOS              linux (default), with the units and the updater (agent-sign-update), or darwin,
#                     with agent-sign-mac and the LaunchAgent
#   GOARCH            amd64 or arm64. Default: amd64 for linux, this machine for darwin
#   AGENT_SIGN_GO        the Go toolchain that builds it (default: go1.26.12, fetched if missing)
#   AGENT_SIGN_RELEASE, AGENT_SIGN_COMMIT   the version, in place of the one from version.sh
# It refuses a tree with changes unless AGENT_SIGN_ALLOW_DIRTY=1, so every bundle names one commit.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
relay=$(cd "$here/.." && pwd)
GOOS=${GOOS:-linux}
AGENT_SIGN_GO=${AGENT_SIGN_GO:-go1.26.12}
case "$GOOS" in
  linux) arch=amd64 ;;
  darwin) arch=$(GOTOOLCHAIN=local GOOS='' GOARCH='' go env GOHOSTARCH) ;;
  *) echo "GOOS must be linux or darwin" >&2; exit 2 ;;
esac
GOARCH=${GOARCH:-$arch}
case "$GOARCH" in amd64|arm64) ;; *) echo "GOARCH must be amd64 or arm64" >&2; exit 2 ;; esac

version=$("$here/version.sh")
{ read -r release; read -r commit; } <<EOF
$version
EOF
[ "$commit" != dev ] || [ "${AGENT_SIGN_ALLOW_DIRTY:-0}" = 1 ] ||
  { echo "the tree has changes, or its commit is not known: commit first, or set AGENT_SIGN_ALLOW_DIRTY=1" >&2; exit 1; }

out=${1:-$relay/dist/agent-sign-$release-$(printf '%.7s' "$commit")-$GOOS-$GOARCH}
rm -rf "$out"
mkdir -p "$out"
out=$(cd "$out" && pwd)
cd "$relay"
for c in agent-sign agent-sign-git; do
  GOTOOLCHAIN=$AGENT_SIGN_GO CGO_ENABLED=0 GOOS=$GOOS GOARCH=$GOARCH \
    go build -trimpath -ldflags "-s -w -X main.version=$release -X main.commit=$commit" -o "$out/$c" "./cmd/$c"
done
scripts="install.sh agent-sign-git-setup"
if [ "$GOOS" = linux ]; then
  cp deploy/install.sh deploy/agent-sign-update "$out/"
  scripts="$scripts agent-sign-update"
  data="agent-sign.service agent-sign-apns.conf agent-sign-update.service agent-sign-update.timer agent-sign-update-recover.service agent-sign-update-request.service agent-sign-update-request.path"
  for f in $data; do cp "deploy/$f" "$out/"; done
else
  cp deploy/macos/install.sh deploy/macos/agent-sign-mac deploy/macos/agent-sign.relay.plist "$out/"
  scripts="$scripts agent-sign-mac"
  data="agent-sign.relay.plist"
fi
cp deploy/agent-sign-git-setup "$out/"
(
  cd "$out"
  printf '%s+%s\n' "$release" "$commit" >VERSION
  # shellcheck disable=SC2086 # lists of plain file names
  chmod 0755 agent-sign agent-sign-git $scripts
  # shellcheck disable=SC2086
  chmod 0644 VERSION $data
  sum=sha256sum
  command -v sha256sum >/dev/null 2>&1 || sum="shasum -a 256"
  # shellcheck disable=SC2086
  $sum agent-sign agent-sign-git $scripts $data VERSION >SHA256SUMS
)
echo "built $out ($(GOTOOLCHAIN=$AGENT_SIGN_GO go version | cut -d' ' -f3))"
