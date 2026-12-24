#!/usr/bin/env bash
# Allow ports 80 and 443 only from the ranges Cloudflare publishes, using ufw.
#
#   ssh root@host 'bash -s -- --dry-run' < cf-ufw-sync.sh
#   ssh root@host 'bash -s'              < cf-ufw-sync.sh
#
# Only rules with the comment "cf-ufw-sync" are ever changed or deleted. ufw is never switched on or off.
# Exit codes: 0 in step (or dry run finished), 1 failed.
# Settings (environment): CF_V4_URL, CF_V6_URL, MIN_V4, MIN_V6.
set -euo pipefail
# cron does not search the sbin directories.
PATH=$PATH:/usr/sbin:/sbin

CF_V4_URL=${CF_V4_URL:-https://www.cloudflare.com/ips-v4}
CF_V6_URL=${CF_V6_URL:-https://www.cloudflare.com/ips-v6}
# Cloudflare publishes 15 and 7 ranges. Far fewer means a damaged list, not a smaller network.
MIN_V4=${MIN_V4:-10}
MIN_V6=${MIN_V6:-4}
readonly TAG=cf-ufw-sync PORTS=80,443

log() {
  echo "$*"
  logger -t cf-ufw-sync -p daemon.info -- "$*" || true
}

die() {
  echo "ERROR: $*" >&2
  logger -t cf-ufw-sync -p daemon.err -- "$*" || true
  exit 1
}

# A range wider than any real Cloudflare block would open the ports to strangers.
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

# Source ranges of the rules for our ports: "own" carry the tag, "foreign" were made by somebody else.
# "ufw show added" also works while ufw is inactive.
ranges() {
  # Somebody may have switched logging on for one of our rules. It is still ours.
  local own="^ufw allow (log |log-all )?from ([^ ]+) to any port $PORTS proto tcp comment '$TAG'\$"
  local any="^ufw [a-z]+ (log |log-all )?from ([^ ]+) to any port $PORTS proto tcp( |\$)"
  local line rules
  rules=$(ufw show added) || return 1
  while IFS= read -r line; do
    if [[ $line =~ $own ]]; then
      [[ $1 != own ]] || echo "${BASH_REMATCH[2]}"
    elif [[ $line =~ $any ]]; then
      [[ $1 != foreign ]] || echo "${BASH_REMATCH[2]}"
    fi
  done <<<"$rules" | LC_ALL=C sort -u
}

rule() { # rule add|delete RANGE
  local logging
  if [[ $1 == add ]]; then
    ufw allow proto tcp from "$2" to any port "$PORTS" comment "$TAG"
  else
    # ufw deletes a rule only if the logging option matches too.
    logging=$(ufw show added | sed -nE "s#^ufw allow (log|log-all) from $2 to any port $PORTS proto tcp .*#\1#p")
    ufw delete allow ${logging:+"$logging"} proto tcp from "$2" to any port "$PORTS"
  fi
}

on_exit() {
  local range
  # Not empty only if adding stopped half-way. Stale rules are still in place at that point.
  for range in "${added[@]}"; do
    rule delete "$range" >/dev/null || echo "could not undo the rule for $range" >&2
  done
  rm -rf "$work"
}

main() {
  local dry_run='' range
  case ${1:-} in
    --dry-run) dry_run=1 ;;
    '') ;;
    *) die "unknown argument: $1" ;;
  esac
  ((EUID == 0)) || die "run as root"
  command -v ufw >/dev/null || die "ufw is not installed"
  exec 9>/run/lock/cf-ufw-sync.lock
  flock -n 9 || die "another run is in progress"

  added=()
  work=$(mktemp -d)
  trap on_exit EXIT
  trap 'exit 1' INT TERM HUP

  fetch "$CF_V4_URL" valid_v4 "$MIN_V4" >"$work/v4" 2>"$work/err" || die "$(<"$work/err"); no rule was changed"
  fetch "$CF_V6_URL" valid_v6 "$MIN_V6" >"$work/v6" 2>"$work/err" || die "$(<"$work/err"); no rule was changed"
  if grep -qi '^IPV6=no' /etc/default/ufw; then
    log "IPv6 is off in /etc/default/ufw, skipping IPv6 ranges"
    : >"$work/v6"
  fi
  LC_ALL=C sort "$work/v4" "$work/v6" >"$work/published"

  ranges foreign >"$work/foreign" || die "cannot read ufw rules"
  ranges own >"$work/before" || die "cannot read ufw rules"
  # Adding a rule that exists with another comment, action or logging option would silently overwrite it.
  LC_ALL=C comm -12 "$work/published" "$work/foreign" >"$work/kept"
  while IFS= read -r range; do
    log "leaving the existing rule for $range alone, it is not ours"
  done <"$work/kept"
  LC_ALL=C comm -23 "$work/published" "$work/foreign" >"$work/wanted"
  LC_ALL=C comm -13 "$work/before" "$work/wanted" >"$work/add"
  LC_ALL=C comm -23 "$work/before" "$work/wanted" >"$work/remove"

  if grep -qE "^ufw (allow|limit) (log |log-all )?('(Nginx|Apache|WWW)[^']*'|(80|443|80,443)(/tcp)?)( |\$)" < <(ufw show added); then
    log "WARNING: another rule opens port 80 or 443 to everyone, so these rules restrict nothing"
  fi

  if [[ -n $dry_run ]]; then
    sed 's/^/would add    /' "$work/add"
    sed 's/^/would remove /' "$work/remove"
    [[ -s $work/add || -s $work/remove ]] || echo "no change"
    return
  fi
  if [[ ! -s $work/add && ! -s $work/remove ]]; then
    log "no change"
    return
  fi

  # Add first: traffic from a new range must not be dropped while old rules go away.
  while IFS= read -r range; do
    # Recorded before the call, so that a signal in between cannot leave a rule behind.
    added+=("$range")
    rule add "$range" >"$work/err" 2>&1 || die "ufw refused $range, undoing: $(<"$work/err")"
  done <"$work/add"
  ranges own >"$work/after" || die "cannot read ufw rules, undoing"
  [[ -z $(LC_ALL=C comm -13 "$work/after" "$work/wanted") ]] || die "ufw does not list all new rules, undoing"
  added=()

  while IFS= read -r range; do
    rule delete "$range" >"$work/err" 2>&1 ||
      die "new ranges are in place, but the stale rule for $range was not removed: $(<"$work/err")"
  done <"$work/remove"
  ranges own >"$work/after" || die "cannot read ufw rules"
  cmp -s "$work/after" "$work/wanted" || die "rules still differ from the published list"

  log "added $(wc -l <"$work/add"), removed $(wc -l <"$work/remove") ranges"
  grep -q '^Status: active' < <(LC_ALL=C ufw status) || log "WARNING: ufw is inactive, the rules have no effect yet"
}

# The whole script is parsed before anything runs, so a dropped connection cannot execute half of it.
# With "bash -s" stdin is the script itself: commands must not read from it.
main "$@" </dev/null
