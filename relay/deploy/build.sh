#!/bin/sh
# Builds the Linux relay bundle that install.sh installs: agent-sign, agent-sign-git, the units,
# agent-sign-git-setup, the updater (agent-sign-update), install.sh, VERSION, and SHA256SUMS over all of them.
#   relay/deploy/build.sh [out dir]              (default: ./dist/agent-sign-<version>-linux-<arch>)
# Settings from the environment:
#   GOARCH            amd64 (default) or arm64
#   AGENT_SIGN_GO        the Go toolchain that builds it (default: go1.26.12, fetched if missing)
#   AGENT_SIGN_VERSION   the version string (default: git describe of this checkout, with
#                     "-dirty" when the tree has changes). Set it to the public commit when
#                     you build from the public repo's history.
# It refuses a dirty tree unless AGENT_SIGN_ALLOW_DIRTY=1, so every bundle names one commit.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
relay=$(cd "$here/.." && pwd)
GOARCH=${GOARCH:-amd64}
AGENT_SIGN_GO=${AGENT_SIGN_GO:-go1.26.12}
case "$GOARCH" in amd64|arm64) ;; *) echo "GOARCH must be amd64 or arm64" >&2; exit 2 ;; esac

if [ -z "${AGENT_SIGN_VERSION:-}" ]; then
  AGENT_SIGN_VERSION=$(git -C "$relay" describe --always --dirty --abbrev=7)
fi
case "$AGENT_SIGN_VERSION" in
  *-dirty) [ "${AGENT_SIGN_ALLOW_DIRTY:-0}" = 1 ] || { echo "the tree has changes: commit first, or set AGENT_SIGN_ALLOW_DIRTY=1" >&2; exit 1; } ;;
esac
case "$AGENT_SIGN_VERSION" in ''|*[!A-Za-z0-9._-]*) echo "bad version: $AGENT_SIGN_VERSION" >&2; exit 2 ;; esac

out=${1:-$relay/dist/agent-sign-$AGENT_SIGN_VERSION-linux-$GOARCH}
rm -rf "$out"
mkdir -p "$out"
cd "$relay"
for c in agent-sign agent-sign-git; do
  GOTOOLCHAIN=$AGENT_SIGN_GO CGO_ENABLED=0 GOOS=linux GOARCH=$GOARCH \
    go build -trimpath -ldflags "-X main.version=$AGENT_SIGN_VERSION" -o "$out/$c" "./cmd/$c"
done
scripts="install.sh agent-sign-git-setup agent-sign-update"
units="agent-sign.service agent-sign-apns.conf agent-sign-update.service agent-sign-update.timer agent-sign-update-recover.service"
for f in $scripts $units; do cp "deploy/$f" "$out/"; done
(
  cd "$out"
  printf '%s\n' "$AGENT_SIGN_VERSION" >VERSION
  # shellcheck disable=SC2086 # lists of plain file names
  chmod 0755 agent-sign agent-sign-git $scripts
  # shellcheck disable=SC2086
  chmod 0644 VERSION $units
  sum=sha256sum
  command -v sha256sum >/dev/null 2>&1 || sum="shasum -a 256"
  # shellcheck disable=SC2086
  $sum agent-sign agent-sign-git $scripts $units VERSION >SHA256SUMS
)
echo "built $out ($(GOTOOLCHAIN=$AGENT_SIGN_GO go version | cut -d' ' -f3))"
