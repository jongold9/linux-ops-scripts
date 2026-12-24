#!/usr/bin/env bash
# Keep nginx's trusted proxy ranges in step with the lists Cloudflare publishes.
#
#   ssh root@host 'bash -s' < cf-realip-update.sh
#
# Exit codes: 0 up to date or updated, 1 failed and the previous state was kept.
# Settings (environment): TARGET, CF_V4_URL, CF_V6_URL, MIN_V4, MIN_V6.
set -euo pipefail
# cron does not search the sbin directories.
PATH=$PATH:/usr/sbin:/sbin

TARGET=${TARGET:-/etc/nginx/conf.d/cloudflare-realip.conf}
CF_V4_URL=${CF_V4_URL:-https://www.cloudflare.com/ips-v4}
CF_V6_URL=${CF_V6_URL:-https://www.cloudflare.com/ips-v6}
# Cloudflare publishes 15 and 7 ranges. Far fewer means a damaged list, not a smaller network.
MIN_V4=${MIN_V4:-10}
MIN_V6=${MIN_V6:-4}

log() {
  echo "$*"
  logger -t cf-realip-update -p daemon.info -- "$*" || true
}

die() {
  echo "ERROR: $*" >&2
  logger -t cf-realip-update -p daemon.err -- "$*" || true
  exit 1
}

# A range wider than any real Cloudflare block would let strangers forge their address.
valid_v4() {
  local a b c d len ip
  # No leading zeros: the same range could be written twice, and some programs read them as octal.
  local n='(0|[1-9][0-9]{0,2})'
  [[ $1 =~ ^$n\.$n\.$n\.$n/$n$ ]] || return 1
  a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]} d=${BASH_REMATCH[4]} len=${BASH_REMATCH[5]}
  ((a <= 255 && b <= 255 && c <= 255 && d <= 255 && len >= 8 && len <= 32)) || return 1
  ip=$((a << 24 | b << 16 | c << 8 | d))
  ((ip % (1 << (32 - len)) == 0))
}

valid_v6() {
  [[ $1 =~ ^[0-9a-f:]*:[0-9a-f:]*/([0-9]{1,3})$ ]] && ((10#${BASH_REMATCH[1]} >= 16 && 10#${BASH_REMATCH[1]} <= 128))
}

# fetch URL VALIDATOR MINIMUM: prints the sorted ranges, or fails without printing a partial list.
fetch() {
  local body line ranges=()
  body=$(curl -fsSL --proto-redir '=https' --retry 2 --connect-timeout 10 --max-time 30 "$1") ||
    { echo "cannot download $1" >&2; return 1; }
  while IFS= read -r line; do
    line=${line%$'\r'}
    [[ -n $line ]] || continue
    "$2" "$line" || { printf 'not a plausible range in %s: %.60q\n' "$1" "$line" >&2; return 1; }
    ranges+=("$line")
  done <<<"$body"
  # Sorted, so a list published in a different order is not a change. Counted without duplicates.
  mapfile -t ranges < <(((${#ranges[@]} == 0)) || printf '%s\n' "${ranges[@]}" | LC_ALL=C sort -u)
  ((${#ranges[@]} >= $3)) || { echo "only ${#ranges[@]} different ranges in $1, expected at least $3" >&2; return 1; }
  printf '%s\n' "${ranges[@]}"
}

rollback() {
  if [[ -e $work/previous ]]; then
    install -m 0644 "$work/previous" "$TARGET.new" && mv -f "$TARGET.new" "$TARGET"
  else
    rm -f "$TARGET"
  fi
}

on_exit() {
  # Reached with "installed" set only if the new file was never confirmed.
  [[ -z $installed ]] || rollback
  rm -rf "$work"
  rm -f "$TARGET.new"
}

main() {
  ((EUID == 0)) || die "run as root"
  command -v nginx >/dev/null || die "nginx is not installed"
  exec 9>/run/lock/cf-realip-update.lock
  flock -n 9 || die "another run is in progress"

  local v4 v6
  installed=
  work=$(mktemp -d)
  trap on_exit EXIT
  trap 'exit 1' INT TERM HUP

  v4=$(fetch "$CF_V4_URL" valid_v4 "$MIN_V4" 2>"$work/err") || die "$(<"$work/err"); keeping the current file"
  v6=$(fetch "$CF_V6_URL" valid_v6 "$MIN_V6" 2>"$work/err") || die "$(<"$work/err"); keeping the current file"
  {
    echo "# Managed by cf-realip-update.sh. Manual changes are overwritten."
    printf '%s\n' "$v4" "$v6" | sed 's/.*/set_real_ip_from &;/'
    echo "real_ip_header CF-Connecting-IP;"
  } >"$work/new"

  if cmp -s "$work/new" "$TARGET"; then
    log "no change"
    return
  fi

  nginx -t 2>"$work/err" || die "nginx config is already broken, not touching it: $(<"$work/err")"

  [[ ! -e $TARGET ]] || cp -p "$TARGET" "$work/previous"
  # Written next to the target, then renamed: nginx never sees half a file.
  # The .new suffix keeps it out of the conf.d/*.conf include.
  install -m 0644 "$work/new" "$TARGET.new"
  installed=1
  mv -f "$TARGET.new" "$TARGET"

  nginx -t 2>"$work/err" || die "nginx rejected the new file, restoring the previous state: $(<"$work/err")"
  if systemctl is-active --quiet nginx; then
    systemctl reload nginx || die "reload failed, restoring the previous state"
    log "updated $TARGET and reloaded nginx"
  else
    log "updated $TARGET; nginx is not running"
  fi
  installed=
}

# The whole script is parsed before anything runs, so a dropped connection cannot execute half of it.
# With "bash -s" stdin is the script itself: commands must not read from it.
main "$@" </dev/null
