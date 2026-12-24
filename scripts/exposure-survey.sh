#!/usr/bin/env bash
# Report what this host exposes to the network. Read-only.
#
#   ssh root@host 'bash -s' < exposure-survey.sh
#
# Exit codes: 0 complete report, 3 some part could not be checked (missing tool or not root).
# Problems found do not change the exit code: what is acceptable depends on the host.
set -uo pipefail
export LC_ALL=C

incomplete=0

section() { printf '\n== %s ==\n' "$1"; }
warn() { echo "WARNING: $*"; }
not_checked() {
  echo "NOT CHECKED: $*"
  incomplete=1
}
have() { command -v "$1" >/dev/null 2>&1; }

listeners() {
  section "Listening on non-loopback addresses"
  if ! have ss; then
    not_checked "ss is not installed (package iproute2)"
    return
  fi
  ((EUID == 0)) || not_checked "process names of other users, run as root"
  local sockets proto addr rest first pid name owner unit
  if ! sockets=$(ss -Hltnup); then
    not_checked "ss failed"
    return
  fi
  {
    echo "PROTO ADDRESS PROCESS PID USER UNIT"
    # Columns: netid state recv-q send-q local peer users:(("name",pid=1,fd=2),...)
    while read -r proto _ _ _ addr _ rest; do
      case $addr in 127.* | '[::1]'* | '[::ffff:127.'*) continue ;; esac
      name=- pid=- owner=- unit=-
      # The lowest PID is normally the parent, not one of its workers.
      first=$(grep -oE '"[^"]*",pid=[0-9]+' <<<"$rest" | sort -t= -k2n | head -1)
      if [[ $first =~ ^\"(.*)\",pid=([0-9]+)$ ]]; then
        name=${BASH_REMATCH[1]// /_} pid=${BASH_REMATCH[2]}
        owner=$(ps -o user= -p "$pid" 2>/dev/null)
        unit=$(sed -n 's/^0::.*\/\([^/]*\)$/\1/p' "/proc/$pid/cgroup" 2>/dev/null)
      fi
      echo "$proto $addr $name $pid ${owner:--} ${unit:--}"
    done <<<"$sockets" | sort -u
  } | column_t
}

# "column" is not part of a minimal install.
column_t() {
  awk '{ for (i = 1; i <= NF; i++) { cell[NR, i] = $i; if (length($i) > width[i]) width[i] = length($i) } cols = NF }
    END { for (r = 1; r <= NR; r++) { for (i = 1; i < cols; i++) printf "%-*s  ", width[i], cell[r, i]; print cell[r, cols] } }'
}

firewall() {
  section "Firewall, incoming"
  if ((EUID != 0)); then
    not_checked "firewall rules, run as root"
    return
  fi
  local status ipt rules found='' ufw=''
  if have ufw; then
    if ! status=$(ufw status verbose 2>&1); then
      not_checked "ufw status failed: $status"
    elif [[ $status == *"Status: active"* ]]; then
      printf '%s\n' "$status"
      found=1 ufw=1
      # The rest is what ufw does not know about: rules in front of its own can let traffic in.
      echo "Rules outside ufw:"
    else
      echo "ufw is installed but inactive."
    fi
  fi
  for ipt in iptables ip6tables; do
    have "$ipt" || continue
    if ! rules=$("$ipt" -S INPUT 2>&1); then
      not_checked "$ipt failed: $rules"
      continue
    fi
    found=1
    echo "$ipt:"
    if [[ -n $ufw ]]; then
      grep -vE -- '^-A INPUT -j ufw6?-|^-P INPUT DROP$' <<<"$rules" || echo "none"
    else
      printf '%s\n' "$rules"
    fi | sed 's/^/  /'
    [[ $rules != "-P INPUT ACCEPT" ]] || warn "$ipt lets everything in"
  done
  # Shown as well, because rules made with nft are invisible to iptables.
  if have nft; then
    if rules=$(nft list ruleset 2>&1); then
      found=1
      echo "nftables chains on the input hook:"
      printf '%s\n' "$rules" | awk '/^table/ { table = $0 } /^\tchain/ { chain = $0; body = ""; input = 0; next }
        /hook input/ { input = 1 } /jump ufw6?-/ { input = 0 }
        /^\t}/ { if (input) printf "  %s\n%s\n%s", table, chain, body; input = 0; next } { body = body $0 "\n" }'
    else
      not_checked "nft failed: $rules"
    fi
  fi
  [[ -n $found ]] || not_checked "none of ufw, iptables and nft is usable"
}

docker_ports() {
  section "Ports published by Docker"
  if ! have docker; then
    echo "Docker is not installed."
    return
  fi
  local list
  if ! list=$(docker ps --format '{{.Names}} {{.Ports}}' 2>&1); then
    not_checked "docker ps failed: $list"
    return
  fi
  # Example line: web 0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 127.0.0.1:9000->9000/tcp
  list=$(printf '%s\n' "$list" | awk '{ for (i = 2; i <= NF; i++) if ($i ~ /->/ && $i !~ /^(127\.|\[?::1\]?:)/) { sub(/,$/, "", $i); print $1, $i } }')
  if [[ -z $list ]]; then
    echo "None on non-loopback addresses."
    return
  fi
  printf '%s\n' "$list" | column_t
  warn "these ports are forwarded before ufw sees the traffic, so ufw rules do not protect them"
}

sshd_settings() {
  section "Effective sshd settings"
  local sshd=/usr/sbin/sshd settings
  if [[ ! -x $sshd ]]; then
    echo "sshd is not installed."
    return
  fi
  if ((EUID != 0)); then
    not_checked "sshd settings, run as root"
    return
  fi
  if ! settings=$($sshd -T 2>&1); then
    # On 24.04 this directory exists only after the first SSH connection since boot.
    not_checked "sshd -T failed: $settings"
    return
  fi
  printf '%s\n' "$settings" | grep -E \
    '^(port|listenaddress|permitrootlogin|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|permitemptypasswords|allowusers|allowgroups|maxauthtries|x11forwarding|allowtcpforwarding) '
  ! grep -qx 'passwordauthentication yes' <<<"$settings" || warn "password logins are allowed"
  ! grep -qx 'permitrootlogin yes' <<<"$settings" || warn "root may log in with a password"
  ! grep -qx 'permitemptypasswords yes' <<<"$settings" || warn "empty passwords are allowed"
  if grep -qsiE '^[[:space:]]*Match[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; then
    warn "Match blocks exist and can override these values for some users or addresses"
  fi
}

main() {
  echo "Exposure survey of $(uname -n), $(date -u '+%F %T') UTC"
  listeners
  firewall
  docker_ports
  sshd_settings
  echo
  if ((incomplete)); then
    echo "Incomplete: see NOT CHECKED above."
    return 3
  fi
  echo "Complete."
}

# The whole script is parsed before anything runs, so a dropped connection cannot execute half of it.
# With "bash -s" stdin is the script itself: commands must not read from it.
main "$@" </dev/null
