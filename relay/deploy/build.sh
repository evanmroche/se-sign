#!/bin/sh
# Builds the Linux relay bundle that install.sh installs: se-sign, se-sign-git, the units,
# se-sign-git-setup, the updater (se-sign-update), install.sh, VERSION, and SHA256SUMS over all of them.
#   relay/deploy/build.sh [out dir]              (default: ./dist/se-sign-<version>-linux-<arch>)
# Settings from the environment:
#   GOARCH            amd64 (default) or arm64
#   SE_SIGN_GO        the Go toolchain that builds it (default: go1.26.12, fetched if missing)
#   SE_SIGN_VERSION   the version string (default: git describe of this checkout, with
#                     "-dirty" when the tree has changes). Set it to the public commit when
#                     you build from the public repo's history.
# It refuses a dirty tree unless SE_SIGN_ALLOW_DIRTY=1, so every bundle names one commit.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
relay=$(cd "$here/.." && pwd)
GOARCH=${GOARCH:-amd64}
SE_SIGN_GO=${SE_SIGN_GO:-go1.26.12}
case "$GOARCH" in amd64|arm64) ;; *) echo "GOARCH must be amd64 or arm64" >&2; exit 2 ;; esac

if [ -z "${SE_SIGN_VERSION:-}" ]; then
  SE_SIGN_VERSION=$(git -C "$relay" describe --always --dirty --abbrev=7)
fi
case "$SE_SIGN_VERSION" in
  *-dirty) [ "${SE_SIGN_ALLOW_DIRTY:-0}" = 1 ] || { echo "the tree has changes: commit first, or set SE_SIGN_ALLOW_DIRTY=1" >&2; exit 1; } ;;
esac
case "$SE_SIGN_VERSION" in ''|*[!A-Za-z0-9._-]*) echo "bad version: $SE_SIGN_VERSION" >&2; exit 2 ;; esac

out=${1:-$relay/dist/se-sign-$SE_SIGN_VERSION-linux-$GOARCH}
rm -rf "$out"
mkdir -p "$out"
cd "$relay"
for c in se-sign se-sign-git; do
  GOTOOLCHAIN=$SE_SIGN_GO CGO_ENABLED=0 GOOS=linux GOARCH=$GOARCH \
    go build -trimpath -ldflags "-X main.version=$SE_SIGN_VERSION" -o "$out/$c" "./cmd/$c"
done
scripts="install.sh se-sign-git-setup se-sign-update"
units="se-sign.service se-sign-apns.conf se-sign-update.service se-sign-update.timer se-sign-update-recover.service"
for f in $scripts $units; do cp "deploy/$f" "$out/"; done
(
  cd "$out"
  printf '%s\n' "$SE_SIGN_VERSION" >VERSION
  # shellcheck disable=SC2086 # lists of plain file names
  chmod 0755 se-sign se-sign-git $scripts
  # shellcheck disable=SC2086
  chmod 0644 VERSION $units
  sum=sha256sum
  command -v sha256sum >/dev/null 2>&1 || sum="shasum -a 256"
  # shellcheck disable=SC2086
  $sum se-sign se-sign-git $scripts $units VERSION >SHA256SUMS
)
echo "built $out ($(GOTOOLCHAIN=$SE_SIGN_GO go version | cut -d' ' -f3))"
