#!/bin/bash
# Runs every test of this folder against the sshd of Debian 13 (OpenSSH 10) and Ubuntu 24.04
# (OpenSSH 9.6), as root in a throwaway container without a network. It needs Docker.
#   contrib/tests/containers.sh           DOCKER="sudo docker" and SLOW=1 are optional
set -euo pipefail
contrib=$(cd "$(dirname "$0")/.." && pwd)
read -ra docker <<<"${DOCKER:-docker}"
for base in debian:trixie-slim ubuntu:24.04; do
  tag=agentsign-shell-test:${base%%:*}
  "${docker[@]}" build -q -t "$tag" - >/dev/null <<DOCKERFILE
FROM $base
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
  openssh-server openssh-client iproute2 procps systemd util-linux >/dev/null 2>&1
DOCKERFILE
  for t in "$contrib"/tests/*_test.sh; do
    echo "=== $base: $(basename "$t")"
    "${docker[@]}" run --rm --network none --name "agentsign-shell-test-${base%%:*}" -e SLOW="${SLOW:-0}" \
      -v "$contrib:/contrib:ro" "$tag" bash "/contrib/tests/$(basename "$t")"
  done
done
