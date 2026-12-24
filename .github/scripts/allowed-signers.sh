#!/bin/bash
# Checks allowed_signers, the file that decides which keys may sign an update: each line has a key
# that ssh-keygen can read, and a key in the file signed a commit in the history of HEAD.
#   .github/scripts/allowed-signers.sh          the checks above
#   .github/scripts/allowed-signers.sh --tip    HEAD itself must have such a signature too, because
#                                               the updaters refuse a newest commit without one
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
keys=0 n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  case "$line" in ''|\#*) continue ;; esac
  # ssh-keygen -l reads the key from "type blob". The options can hold spaces inside quotes.
  key=$(sed -nE 's/.*[[:space:]]((ssh|ecdsa|sk-ssh|sk-ecdsa)-[^[:space:]]+[[:space:]]+AAAA[^[:space:]]*).*/\1/p' <<<"$line")
  if [ -z "$key" ] || ! ssh-keygen -lf - <<<"$key"; then
    echo "allowed_signers line $n: no key that ssh-keygen can read" >&2
    exit 1
  fi
  keys=$((keys + 1))
done <allowed_signers
[ "$keys" -gt 0 ] || { echo "allowed_signers has no keys" >&2; exit 1; }

log() { git -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$PWD/allowed_signers" log --format='%G? %h %s' "$@"; }
good=$(log HEAD | sed -n 's/^G //p')
[ -n "$good" ] || { echo "no commit in the history has a signature by a key in allowed_signers" >&2; exit 1; }
echo "newest commit signed by a key in allowed_signers: ${good%%$'\n'*}"
if [ "${1:-}" = --tip ]; then
  tip=$(log -1 HEAD)
  [ "${tip%% *}" = G ] || { echo "the newest commit has no signature by a key in allowed_signers: ${tip#* }" >&2; exit 1; }
fi
