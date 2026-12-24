#!/usr/bin/env bash
# Run every test in a fresh systemd container, on both Ubuntu releases.
#   tests/run.sh [RELEASE [TEST]]     for example: tests/run.sh 24.04 cf-ufw-sync
set -euo pipefail
cd "$(dirname "$0")"

container=linux-ops-scripts-test
failed=0
trap 'docker rm -fv "$container" >/dev/null 2>&1' EXIT

for release in ${1:-22.04 24.04}; do
  ./build-image.sh "$release"
  for test in ${2:-cf-realip-update cf-ufw-sync exposure-survey release-upgrade wp-integrity}; do
    echo "== $test on Ubuntu $release"
    docker rm -fv "$container" >/dev/null 2>&1 || true
    # Privileged: systemd, ufw and a nested Docker daemon need it. The volumes let that daemon use overlayfs.
    docker run -d --name "$container" --privileged --cgroupns private --tmpfs /run --tmpfs /tmp:exec \
      -v /var/lib/docker -v /var/lib/containerd -v "$PWD/..:/repo:ro" "linux-ops-scripts-test:$release" >/dev/null
    # "degraded" is fine, so the exit code does not matter; early on the bus is not there yet.
    for _ in {1..30}; do
      state=$(docker exec "$container" systemctl is-system-running 2>/dev/null || true)
      [[ $state != running && $state != degraded ]] || break
      sleep 1
    done
    if [[ $test == wp-integrity ]]; then
      command=(python3 -B /repo/tests/test_wp_integrity.py)
    else
      command=(bash "/repo/tests/$test.sh")
    fi
    docker exec "$container" "${command[@]}" || failed=1
  done
done

if ((failed)); then
  echo "Some tests FAILED."
  exit 1
fi
echo "All tests passed."
