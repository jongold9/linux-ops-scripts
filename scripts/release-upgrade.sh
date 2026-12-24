#!/usr/bin/env bash
# Upgrade Ubuntu 22.04 to 24.04 in stages, without losing SSH access on the way.
#
#   ssh root@host 'URLS="https://example.com/" bash -s -- prep' < release-upgrade.sh
#   ssh -p 1022 root@host true        # proves that the rescue port is reachable from outside
#   ssh root@host 'bash -s -- run'     < release-upgrade.sh
#   ssh root@host reboot
#   ssh root@host 'bash -s -- verify'  < release-upgrade.sh
#   ssh root@host 'bash -s -- cleanup' < release-upgrade.sh
#
# prep     checks the host, backs up /etc and the package list, records services, ports and HTTP
#          codes, starts a second sshd and opens its port in ufw. Changes nothing else. Can be repeated.
# run      starts the upgrade in its own systemd unit and follows it. If the connection drops, the
#          upgrade goes on; repeat the command to follow it again. Never reboots.
# verify   compares the upgraded host with the record made by prep.
# cleanup  removes the second sshd. Also the way to back out after prep. Backups are kept.
#
# A release upgrade cannot be undone from inside the system. Take a disk snapshot first.
#
# Exit codes: 0 stage succeeded, 1 it did not.
# Settings for prep (environment):
#   URLS          addresses to compare before and after, separated by spaces
#   RESCUE_PORT   port of the second sshd, default 1022
#   ALLOW_REMOVE  packages that may disappear, separated by spaces
#   MIN_FREE_MB   free space needed for /usr and /var, default 5120
# Setting for run: RESCUE_CONFIRMED=1 skips the check that somebody has logged in on the rescue port.
# Setting for verify: ALLOW_PORTS, new public ports that are intended, for example "8080/tcp 53/udp".
set -euo pipefail
export LC_ALL=C
umask 077

readonly FROM=22.04 TO=24.04 FROM_NAME=jammy TO_NAME=noble
readonly STATE=/var/backups/release-upgrade LOG=/var/log/release-upgrade.log
readonly UNIT=release-upgrade

log() {
  echo "$*"
  logger -t release-upgrade -- "$*" || true
}

die() {
  echo "ERROR: $*" >&2
  logger -t release-upgrade -p user.err -- "$*" || true
  exit 1
}

release() { sed -n 's/^VERSION_ID="\(.*\)"/\1/p' /etc/os-release; }

# Does an sshd complete a key exchange on this port? A listening socket alone proves nothing.
answers() {
  local address
  address=$(ss -Hltn "sport = :$1" | awk 'NR == 1 { print $4 }')
  address=${address%:*}
  case $address in
    '') return 1 ;;
    0.0.0.0 | '*') address=127.0.0.1 ;;
    '[::]') address=::1 ;; # sshd listens there for IPv6 only
  esac
  address=${address#[}
  [[ -n $(ssh-keyscan -T 5 -t ed25519,ecdsa,rsa -p "$1" "${address%]}" 2>/dev/null) ]]
}

# --- prep -------------------------------------------------------------------------------------

problems=0
problem() {
  echo "PROBLEM: $*"
  problems=$((problems + 1))
}

check_disk() {
  local path free
  for path in /usr /var; do
    free=$(df --output=avail -m "$path" | tail -1)
    ((free >= MIN_FREE_MB)) || problem "only $((free)) MB free for $path, need $MIN_FREE_MB"
  done
  # A full /boot leaves the new kernel without an initramfs.
  if mountpoint -q /boot; then
    free=$(df --output=avail -m /boot | tail -1)
    ((free >= 400)) || problem "only $((free)) MB free for /boot, need 400"
  fi
}

# Prints the package that installed a file. dpkg knows it as /lib/... or /usr/lib/..., systemd may say the other.
owner() {
  local path found
  for path in "$1" "/usr$1" "${1#/usr}"; do
    found=$(dpkg -S "$path" 2>/dev/null | grep -v '^diversion ' | head -1 | cut -d: -f1 | tr -d ,) || continue
    [[ -z $found ]] || { echo "$found"; return; }
  done
  return 1
}

# Prints the package behind a running service: from its unit, or from the vendor's unit or init script that the
# local one replaces, or else from the program that is running.
service_owner() {
  local unit=$1 fragment source pid path
  fragment=$(systemctl show -p FragmentPath --value "$unit")
  source=$(systemctl show -p SourcePath --value "$unit")
  pid=$(systemctl show -p MainPID --value "$unit")
  for path in "$fragment" "/lib/systemd/system/${fragment##*/}" "$source" "$(readlink "/proc/$pid/exe" || true)"; do
    [[ $path != /* ]] || ! owner "$path" || return 0
  done
  return 1
}

# Packages this host cannot do without: SSH and network basics, and the owner of every running service.
critical_packages() {
  local unit
  {
    dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' openssh-server sudo systemd netplan.io ufw 2>/dev/null |
      awk '$1 == "ii" { print $2 }'
    systemctl list-units --type=service --state=running --plain --no-legend | while read -r unit _; do
      service_owner "$unit" || echo "Not checked: no package owns the service $unit" >&2
    done
  } | sort -u
}

# Ask apt what it would do with the archive of the next release, in a scratch directory.
check_removals() {
  local dir=$work/apt package removed
  mkdir -p "$dir/lists/partial" "$dir/cache/archives/partial"
  sed -nE "/^deb .* $FROM_NAME(-updates|-security)? .*(main|universe)/s/ $FROM_NAME/ $TO_NAME/p" \
    /etc/apt/sources.list >"$dir/sources.list"
  if [[ ! -s $dir/sources.list ]]; then
    problem "no Ubuntu archive found in /etc/apt/sources.list, cannot simulate the upgrade"
    return
  fi
  local options=(
    -o "Dir::Etc::SourceList=$dir/sources.list" -o Dir::Etc::SourceParts=/dev/null
    -o "Dir::State::Lists=$dir/lists" -o "Dir::Cache=$dir/cache" -o APT::Sandbox::User=root
  )
  if ! apt-get "${options[@]}" -qq update >"$dir/out" 2>&1 ||
    ! apt-get "${options[@]}" -s dist-upgrade >"$dir/plan" 2>"$dir/out"; then
    problem "cannot simulate the upgrade: $(tail -3 "$dir/out")"
    return
  fi
  removed=$(awk '$1 == "Remv" { print $2 }' "$dir/plan" | tr '\n' ' ')
  for package in $(critical_packages); do
    [[ " $ALLOW_REMOVE " != *" $package "* ]] || continue
    if [[ " $removed" == *" $package "* ]]; then
      problem "the upgrade would remove $package (accept with ALLOW_REMOVE)"
    elif [[ -z $(apt-cache "${options[@]}" madison "$package" 2>/dev/null) ]]; then
      # The upgrade tool purges packages that left the archive. Third-party ones stay, but without updates.
      problem "$package is not in the $TO archive: it would be removed or left behind (accept with ALLOW_REMOVE)"
    fi
  done
  echo "Simulation: $(grep -c '^Inst' "$dir/plan") packages to install or upgrade, removed: ${removed:-none}"
}

preflight() {
  local held pending
  [[ $(release) == "$FROM" ]] || die "this is Ubuntu $(release), expected $FROM"
  [[ -d /run/systemd/system ]] || die "systemd is not running"
  command -v do-release-upgrade >/dev/null || die "install update-manager-core first"
  [[ $(unit_state) != running ]] || die "the upgrade is already running"

  held=$(apt-mark showhold | tr '\n' ' ')
  [[ -z $held ]] || problem "held packages: $held"
  [[ -z $(dpkg --audit) ]] || problem "half-installed packages, see dpkg --audit"
  [[ ! -e /run/reboot-required ]] || problem "a reboot is pending"
  sshd -t 2>/dev/null || problem "the sshd configuration is invalid, see sshd -t"
  # The upgrade tool is unpacked and started there.
  [[ $(findmnt -no OPTIONS -T /tmp) != *noexec* ]] || problem "/tmp is mounted noexec"
  check_disk

  apt-get -qq update || problem "apt-get update failed"
  pending=$(apt-get -s dist-upgrade | grep -c '^Inst' || true)
  ((pending == 0)) || problem "$pending updates are pending, install them first"
  grep -q "'$TO" < <(do-release-upgrade -c 2>&1) ||
    problem "do-release-upgrade does not offer $TO, see Prompt= in /etc/update-manager/release-upgrades"
  check_removals
}

backup() {
  local status=0
  # Exit code 1 means a file changed while it was read, which is normal on a live host.
  tar -C / -czpf "$STATE/etc.tar.gz" etc 2>"$work/tar" || status=$?
  ((status <= 1)) || die "backup of /etc failed: $(<"$work/tar")"
  tar -tzf "$STATE/etc.tar.gz" >/dev/null || die "the backup of /etc cannot be read back"
  dpkg-query -W >"$STATE/packages.txt"
  apt-mark showmanual >"$STATE/packages-manual.txt"
}

# snapshot DIRECTORY URL...
snapshot() {
  local dir=$1 url
  shift
  mkdir -p "$dir"
  # Without units that come and go on demand.
  systemctl list-units --type=service --state=running --plain --no-legend |
    awk '$1 !~ /^((getty|serial-getty|user)@|apt-|fwupd|packagekit|polkit|udisks2|release-upgrade)/ { print $1 }' |
    sort -u >"$dir/services" || die "cannot list the running services"
  # Addresses are reduced to public or loopback: releases differ in how they write "any address".
  # High loopback ports are picked at random by programs such as containerd.
  ss -Hltun | awk -v rescue="$RESCUE_PORT" '{
    port = $5; sub(/.*:/, "", port); port += 0 # a number, or 3306 would sort after 32768
    scope = ($5 ~ /^(127\.|\[::1\]|\[::ffff:127\.)/) ? "loopback" : "public"
    if (port != rescue && !(scope == "loopback" && port >= 32768)) print $1, scope, port
  }' | sort -u >"$dir/ports" || die "cannot list the listening ports"
  for url in "$@"; do
    printf '%s %s\n' "$(curl -ks -o /dev/null --max-time 15 -w '%{http_code}' "$url")" "$url"
  done >"$dir/http"
}

# Runs from a file, because this script may exist only on the standard input of a shell.
write_watchdog() {
  {
    echo '#!/usr/bin/env bash'
    declare -f answers
    cat <<'WATCHDOG'
port=$1 config=$2 unit=$3
while sleep 2; do
  # Stopping the main ssh service deletes this directory, and then no sshd accepts connections.
  install -d -m 0755 /run/sshd
  pid=$(systemctl show -p MainPID --value "$unit")
  # An sshd that still runs on replaced libraries cannot load the new PAM modules.
  if grep -q ' /\(usr\|lib\).*(deleted)$' "/proc/$pid/maps" 2>/dev/null || ! answers "$port"; then
    # Half-way through the upgrade sshd may be unable to start. Then the old process is the better one.
    if /usr/sbin/sshd -t -f "$config"; then
      logger -t release-upgrade "watchdog: restarting the rescue sshd"
      systemctl restart "$unit"
    fi
  fi
done
WATCHDOG
  } >"$STATE/watchdog.sh"
}

start_rescue() {
  local config=$STATE/ssh/sshd_config
  # A private copy: the upgrade may change or break the files in /etc/ssh.
  rm -rf "$STATE/ssh"
  cp -a /etc/ssh "$STATE/ssh"
  sed -i "s#/etc/ssh/sshd_config\.d#$STATE/ssh/sshd_config.d#" "$config"
  # Also while ufw is inactive, because it may be enabled before the upgrade is over.
  if command -v ufw >/dev/null; then
    # ufw would silently overwrite the action, logging and comment of an existing rule for the port.
    if grep -qE "^ufw [a-z]+ (log |log-all )?$RESCUE_PORT(/tcp)?( |$)" < <(ufw show added); then
      log "ufw already has a rule for port $RESCUE_PORT, leaving it alone"
    else
      ufw allow "$RESCUE_PORT/tcp" comment "$UNIT" >/dev/null
    fi
  fi
  # KillMode=process: a restart by the watchdog must not end the sessions that are already open.
  systemd-run --quiet --unit="$UNIT-sshd" -p Restart=always -p RestartSec=1 -p StartLimitIntervalSec=0 \
    -p KillMode=process -p "ExecStartPre=/usr/bin/install -d -m 0755 /run/sshd" \
    /usr/sbin/sshd -D -e -f "$config" -p "$RESCUE_PORT" -o PidFile=none -o LogLevel=VERBOSE
  write_watchdog
  systemd-run --quiet --unit="$UNIT-watchdog" -p Restart=always -p StartLimitIntervalSec=0 \
    /usr/bin/bash "$STATE/watchdog.sh" "$RESCUE_PORT" "$config" "$UNIT-sshd"
  for _ in {1..10}; do
    ! answers "$RESCUE_PORT" || return 0
    sleep 1
  done
  return 1
}

stop_rescue() {
  local unit port
  for unit in "$UNIT-watchdog" "$UNIT-sshd"; do
    systemctl stop "$unit" 2>/dev/null || true
    systemctl reset-failed "$unit" 2>/dev/null || true
  done
  # Found by the comment, not by the port: an earlier prep may have used another one.
  if command -v ufw >/dev/null; then
    for port in $(ufw show added | sed -nE "s#^ufw allow ([0-9]+/tcp) comment '$UNIT'\$#\1#p"); do
      ufw delete allow "$port" >/dev/null
    done
  fi
  # Holds a copy of the private host keys.
  rm -rf "$STATE/ssh"
}

prep() {
  RESCUE_PORT=${RESCUE_PORT:-1022}
  URLS=${URLS:-http://127.0.0.1/}
  ALLOW_REMOVE=${ALLOW_REMOVE:-}
  MIN_FREE_MB=${MIN_FREE_MB:-5120}
  local urls line
  read -ra urls <<<"$URLS"

  preflight
  ((problems == 0)) || die "$problems problems found, nothing was changed"

  mkdir -p "$STATE"
  rm -f "$STATE/ready"
  stop_rescue # from an earlier prep
  reset_upgrade_unit
  [[ -z $(ss -Hltn "sport = :$RESCUE_PORT") ]] || die "port $RESCUE_PORT is in use, choose another RESCUE_PORT"
  backup
  snapshot "$STATE/before" "${urls[@]}"
  while read -r line; do
    [[ $line != "000 "* ]] || log "WARNING: ${line#* } does not answer now, so it proves nothing later"
  done <"$STATE/before/http"
  # Logins before this point in the journal were on an earlier rescue sshd. Unlike a time stamp, a cursor is
  # not confused by a clock that is set back.
  journalctl --sync
  journalctl -n 1 -o cat --show-cursor | sed -n 's/^-- cursor: //p' >"$STATE/journal-cursor"
  start_rescue || { stop_rescue; die "the rescue sshd does not answer on port $RESCUE_PORT, removed it again"; }
  echo "$RESCUE_PORT" >"$STATE/ready"
  log "Ready. Backups and the record of the current state are in $STATE."
  echo "Next: take a disk snapshot, log in once on port $RESCUE_PORT from outside, then use the stage 'run'."
}

# --- run --------------------------------------------------------------------------------------

unit_state() { systemctl show -p SubState --value "$UNIT"; }

# A finished unit keeps its result, so that "run" can still report it after a dropped connection.
reset_upgrade_unit() {
  systemctl stop "$UNIT" 2>/dev/null || true
  systemctl reset-failed "$UNIT" 2>/dev/null || true
}

# Has anybody logged in on the current rescue sshd from another host? A connection from this host to one of its
# own addresses does not pass the provider's firewall.
rescue_was_used() {
  journalctl --sync
  journalctl -u "$UNIT-sshd" --after-cursor="$(<"$STATE/journal-cursor")" --no-pager -o cat |
    awk -v own=" $(hostname -I) " '
      /^Accepted [a-z\/-]+ for / {
        for (i = NF; i > 1 && $(i - 1) != "from"; i--);
        if ($i !~ /^(127\.|::1$|::ffff:127\.)/ && !index(own, " " $i " ")) used = 1
      }
      END { exit !used }'
}

run() {
  [[ -e $STATE/ready ]] || die "use the stage 'prep' first"
  RESCUE_PORT=$(<"$STATE/ready")
  if [[ $(unit_state) == dead ]]; then
    [[ $(release) == "$FROM" ]] || die "this is Ubuntu $(release), expected $FROM"
    answers "$RESCUE_PORT" || die "the rescue sshd is not running (rebooted since prep?), repeat 'prep'"
    # A rescue port behind a closed cloud firewall is no rescue.
    [[ -n ${RESCUE_CONFIRMED:-} ]] ||
      rescue_was_used ||
      die "nobody has logged in on port $RESCUE_PORT from outside yet, test it first"
    # needrestart would restart services at random moments; the reboot takes care of all of them.
    systemd-run --quiet --unit="$UNIT" -p RemainAfterExit=yes \
      -p "StandardOutput=append:$LOG" -p "StandardError=append:$LOG" \
      --setenv=DEBIAN_FRONTEND=noninteractive --setenv=NEEDRESTART_SUSPEND=1 \
      "$(command -v do-release-upgrade)" -f DistUpgradeViewNonInteractive
    log "Upgrade started, full log in $LOG"
  else
    echo "Following the upgrade that is already there"
  fi

  local seconds=0
  while [[ $(unit_state) == running ]]; do
    sleep 5
    seconds=$((seconds + 5))
    ((seconds % 60)) || echo "$((seconds / 60)) min: $(tail -c 300 "$LOG" | tr '\r' '\n' | grep . | tail -1 | cut -c1-120)"
  done

  # The exit code of the upgrade tool alone is not enough: it is 0 for some aborted upgrades.
  if [[ $(systemctl show -p Result --value "$UNIT") != success || $(release) != "$TO" ]]; then
    tail -n 5 "$LOG" >&2
    die "the upgrade failed, this is Ubuntu $(release). See $LOG and /var/log/dist-upgrade/. Do NOT reboot; the rescue sshd stays on port $RESCUE_PORT. To try again, start with 'prep'"
  fi
  [[ -z $(dpkg --audit) ]] || die "some packages are not configured, see dpkg --audit. Do NOT reboot yet"
  if ! sshd -t || ! { systemctl is-enabled --quiet ssh.service || systemctl is-enabled --quiet ssh.socket; }; then
    die "sshd would not come back after a reboot. Do NOT reboot, use port $RESCUE_PORT to repair it"
  fi
  log "Upgraded to $TO. Next: reboot, then use the stage 'verify'."
  echo "The rescue sshd does not survive the reboot. Have the provider's console at hand."
}

# --- verify -----------------------------------------------------------------------------------

# Prints what was there before and is gone or different now, and new ports that are open to the network.
differences() {
  local after=$STATE/after
  # 24.04 starts sshd on demand through ssh.socket.
  ! systemctl is-active --quiet ssh.socket || echo ssh.service >>"$after/services"
  sort -u -o "$after/services" "$after/services"
  comm -23 "$STATE/before/services" "$after/services" | sed 's/^/service not running: /'
  comm -23 "$STATE/before/ports" "$after/ports" | sed 's/^/port not listening: /'
  comm -13 "$STATE/before/ports" "$after/ports" | awk -v allowed=" ${ALLOW_PORTS:-} " '
    $2 == "public" && !index(allowed, " " $3 "/" $1 " ") { print "new public port: " $3 "/" $1 " (accept with ALLOW_PORTS)" }'
  { diff "$STATE/before/http" "$after/http" || true; } | sed -n 's/^</HTTP before:/p; s/^>/HTTP now:   /p'
}

verify() {
  [[ -e $STATE/ready ]] || die "there is no record of the state before the upgrade"
  [[ $(release) == "$TO" ]] || die "this is Ubuntu $(release), expected $TO"
  RESCUE_PORT=$(<"$STATE/ready")
  local urls found
  mapfile -t urls < <(cut -d' ' -f2- "$STATE/before/http")
  # Services may still be starting after the reboot.
  for _ in {1..12}; do
    snapshot "$STATE/after" "${urls[@]}"
    found=$(differences)
    [[ -n $found ]] || break
    sleep 5
  done
  comm -13 "$STATE/before/ports" "$STATE/after/ports" | awk '$2 == "loopback" { print "new local port: " $3 "/" $1 }'
  [[ -z $(dpkg --audit) ]] || found+=$'\nsome packages are not configured, see dpkg --audit'
  if [[ -n $found ]]; then
    printf '%s\n' "$found"
    die "the host differs from its state before the upgrade"
  fi
  log "Verified, nothing is missing: $(wc -l <"$STATE/before/services") services, $(wc -l <"$STATE/before/ports") ports and $(wc -l <"$STATE/before/http") URLs."
}

# --- cleanup ----------------------------------------------------------------------------------

cleanup() {
  # Works without the "ready" file too: a prep that was interrupted leaves none.
  [[ -d $STATE ]] || die "nothing to clean up"
  [[ $(unit_state) != running ]] || die "the upgrade is still running"
  answers "$(sshd -T | awk '$1 == "port" { print $2; exit }')" ||
    die "the main sshd does not answer, keeping the rescue sshd"
  stop_rescue
  reset_upgrade_unit
  rm -f "$STATE/ready" "$STATE/watchdog.sh" "$STATE/journal-cursor"
  log "Removed the rescue sshd. Backups stay in $STATE."
}

main() {
  ((EUID == 0)) || die "run as root"
  case ${1:-} in
    prep | run | verify | cleanup) ;;
    *) die "usage: release-upgrade.sh prep|run|verify|cleanup" ;;
  esac
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  "$1"
}

# The whole script is parsed before anything runs, so a dropped connection cannot execute half of it.
# With "bash -s" stdin is the script itself: commands must not read from it.
main "$@" </dev/null
