#!/usr/bin/env bash
# Build the test image for one Ubuntu release: build-image.sh 22.04|24.04
set -euo pipefail
case $1 in
  22.04) base=ubuntu:jammy-20261214.1 ;;
  24.04) base=ubuntu:noble-20261214 ;;
  *) echo "unknown release: $1" >&2; exit 1 ;;
esac
docker build -q --build-arg "BASE=$base" -t "linux-ops-scripts-test:$1" "$(dirname "$0")" >/dev/null
