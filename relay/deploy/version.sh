#!/bin/sh
# Prints the version of this source tree, for every build script, in three lines:
#   <release>   the text after "Agent Sign release: " of the newest release, for example 1.4.0, or "dev"
#   <commit>    the full commit ID, or "dev" when the tree has changes or its commit is not known
#   <number>    the release when an Info.plist can take it as a version number, or else 0.0.0
# It reads git in a checkout. "git archive" writes the commit and its subject in source-version, so an
# extracted tree knows its version too. AGENT_SIGN_RELEASE and AGENT_SIGN_COMMIT set a value by hand.
set -eu
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)

commit="" subjects=""
if [ "$(git -C "$here" rev-parse --show-prefix 2>/dev/null || true)" = relay/deploy/ ]; then
  # Only when this repo is the git tree. A copy of the source in another repo is not at its commit.
  # Do not compare full paths: on a Mac, one folder has many (/tmp, and capital or small letters).
  commit=$(git -C "$root" rev-parse --verify -q HEAD || true)
  [ -z "$(git -C "$root" status --porcelain --untracked-files=no)" ] || commit=dev
  subjects=$(git -C "$root" log --format=%s 2>/dev/null || true)
elif [ -f "$here/source-version" ]; then
  commit=$(sed -n 1p "$here/source-version")
  subjects=$(sed -n 2p "$here/source-version")
fi
commit=${AGENT_SIGN_COMMIT:-$commit}
release=${AGENT_SIGN_RELEASE:-$(printf '%s\n' "$subjects" | awk '/^Agent Sign release: / && !n++ { print $4 }')}

# The version goes in linker flags, Info.plist, and an HTTP header of at most 80 characters.
case $release in [0-9]*) ;; *) release=dev ;; esac
case $release in *[!A-Za-z0-9.-]*) release=dev ;; esac
[ ${#release} -le 32 ] || release=dev
case $commit in *[!0-9a-f]*) commit=dev ;; esac
[ ${#commit} = 40 ] || commit=dev
number=$(echo "$release" | grep -Ex '[0-9]+(\.[0-9]+){0,2}' || echo 0.0.0)
printf '%s\n' "$release" "$commit" "$number"
