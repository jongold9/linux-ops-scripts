# shellcheck shell=bash
# Helpers for the tests that run inside the container. Scripts are piped to bash, exactly as over SSH.
set -uo pipefail
failed=0

pass() { echo "  ok    $1"; }
fail() {
  echo "  FAIL  $1"
  failed=1
}
check() { # check DESCRIPTION COMMAND...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi
}
refute() {
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then fail "$what"; else pass "$what"; fi
}

# run SCRIPT [ARG...]: sets $out and $rc
run() {
  local script=$1
  shift
  out=$(bash -s -- "$@" 2>&1 <"/repo/scripts/$script")
  rc=$?
}
# expect DESCRIPTION EXIT_CODE [TEXT_IN_OUTPUT]
expect() {
  if [[ $rc == "$2" && $out == *"${3:-}"* ]]; then
    pass "$1"
  else
    fail "$1 (exit code $rc, wanted $2)"
    printf '%s\n' "$out" | sed 's/^/        | /'
  fi
}

# Local stand-in for Cloudflare. Like the real one, the lists have no newline at the end.
mock_lists() {
  mock=$(mktemp -d)
  printf '192.0.2.%s/28\n' 0 16 32 48 64 80 96 112 128 144 160 176 | head -c -1 >"$mock/v4"
  printf '2001:db8:%s::/48\n' 1 2 3 4 5 | head -c -1 >"$mock/v6"
  export CF_V4_URL=http://127.0.0.1:8099/v4 CF_V6_URL=http://127.0.0.1:8099/v6
  python3 -m http.server --bind 127.0.0.1 --directory "$mock" 8099 >/dev/null 2>&1 &
  trap 'kill %1' EXIT
  curl -s --retry 20 --retry-connrefused --retry-delay 1 -o /dev/null "$CF_V4_URL"
}

finish() { exit "$failed"; }
