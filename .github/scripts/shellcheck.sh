#!/bin/bash
# Runs shellcheck on every shell script in the repo: each file with a sh or bash first line, and
# each *.sh file. No list to keep. Extra arguments go to shellcheck.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
files=()
while IFS= read -r -d '' f; do
  [ -f "$f" ] && [ ! -L "$f" ] || continue
  first=
  IFS= read -r first < "$f" 2>/dev/null || true
  if [[ "$f" == *.sh || "$first" =~ ^#!.*[/[:space:]](ba|da)?sh([[:space:]]|$) ]]; then files+=("$f"); fi
done < <(git ls-files -z --cached --others --exclude-standard)
[ "${#files[@]}" -gt 0 ] || { echo "shellcheck.sh: found no shell scripts" >&2; exit 1; }
printf '%s\n' "${files[@]}"
shellcheck "$@" "${files[@]}"
echo "shellcheck: ${#files[@]} scripts pass"
