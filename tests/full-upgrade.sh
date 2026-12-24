#!/usr/bin/env bash
# A genuine upgrade from 22.04 to 24.04 in a systemd container, driven over SSH from a second container
# that also tries to log in on both ports, about once a second, from start to finish. Needs the internet.
set -euo pipefail
cd "$(dirname "$0")/.."

server=linux-ops-scripts-upgrade
client=linux-ops-scripts-upgrade-client
image=linux-ops-scripts-test:22.04
started=$SECONDS

cleanup() {
  local status=$?
  if ((status != 0)); then
    echo "FAILED. End of the upgrade log:"
    docker exec "$server" tail -n 40 /var/log/release-upgrade.log 2>/dev/null || true
  fi
  docker rm -fv "$server" "$client" >/dev/null 2>&1 || true
  docker network rm "$server" >/dev/null 2>&1 || true
}
trap cleanup EXIT

step() { printf '\n[%d:%02d] %s\n' $(((SECONDS - started) / 60)) $(((SECONDS - started) % 60)) "$*"; }
die() {
  echo "FAIL: $*" >&2
  exit 1
}
on_server() { docker exec -i "$server" "$@"; }
over_ssh() { docker exec -i "$client" ssh -p "$@"; }
stage() { over_ssh 22 "root@$server" "URLS='http://127.0.0.1/ http://127.0.0.1/missing' bash -s -- $1" <scripts/release-upgrade.sh; }
wait_for_ssh() {
  for _ in {1..60}; do
    ! over_ssh 22 "root@$server" true </dev/null 2>/dev/null || return 0
    sleep 1
  done
  die "no login on port 22"
}

step "Start a 22.04 server and a client"
tests/build-image.sh 22.04
docker rm -fv "$server" "$client" >/dev/null 2>&1 || true
docker network rm "$server" >/dev/null 2>&1 || true
docker network create "$server" >/dev/null
docker run -d --name "$server" --hostname "$server" --network "$server" --privileged --cgroupns private \
  --tmpfs /run --tmpfs /tmp:exec "$image" >/dev/null
docker run -d --init --name "$client" --network "$server" "$image" sleep infinity >/dev/null
docker exec "$client" sh -c "ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519 &&
  printf 'BatchMode yes\nStrictHostKeyChecking no\nUserKnownHostsFile /dev/null\nLogLevel ERROR\nConnectTimeout 5\nServerAliveInterval 5\n' >~/.ssh/config"
docker exec "$client" cat /root/.ssh/id_ed25519.pub |
  on_server sh -c 'mkdir -p -m 700 /root/.ssh && cat >/root/.ssh/authorized_keys'
# Local changes to packaged files, as every real server has. The upgrade must keep them.
on_server bash -c '
  sed -i "s/worker_connections 768/worker_connections 1234/" /etc/nginx/nginx.conf
  sed -i "s/^#MaxAuthTries.*/MaxAuthTries 5/" /etc/ssh/sshd_config
  apt-get -qq update && apt-get -qq -y dist-upgrade >/dev/null
  ufw allow 22/tcp && ufw allow 80/tcp && ufw --force enable
  systemctl restart nginx ssh' >/dev/null
wait_for_ssh

step "Stage: prep"
stage prep

step "Start the login probe and one session that stays open"
docker exec "$client" sh -c "ssh -p 1022 root@$server true"
docker exec -d "$client" sh -c "ssh -p 1022 root@$server 'while sleep 1; do date +%s; done' >/tmp/session"
docker exec -d "$client" bash -c '
  while :; do
    line=$(date +%s)
    for port in 22 1022; do
      if ssh -p $port root@'"$server"' true </dev/null 2>/dev/null; then line+=" ok"; else line+=" fail"; fi
    done
    echo "$line" >>/tmp/probe
    sleep 0.5
  done'

step "Stage: run, with the connection cut after 30 seconds"
stage run & first=$!
sleep 30
docker exec "$client" pkill -f 'bash -s -- run' || die "there was no connection to cut"
wait "$first" && die "the first connection was not cut"
step "Stage: run, following the same upgrade again"
output=$(stage run | tee /dev/stderr)
[[ $output == *"Following the upgrade"* ]] || die "did not follow the running upgrade"

step "Results of the probe"
docker exec "$client" pkill -f 'while :; do' || die "the probe has died"
session_age=$(($(docker exec "$client" date +%s) - $(docker exec "$client" tail -n 1 /tmp/session)))
docker exec "$client" cat /tmp/probe | awk '
  function gap(n, port, time) {
    if ($n == "ok") { since[port] = 0; return }
    failures[port]++
    if (!since[port]) since[port] = $1
    time = $1 - since[port] + 1
    if (time > longest[port]) longest[port] = time
  }
  { gap(2, 22); gap(3, 1022) }
  $2 != "ok" && $3 != "ok" { both++ }
  END {
    printf "%d rounds\n", NR
    printf "port 22:   %d failed logins, longest gap %d s\n", failures[22], longest[22]
    printf "port 1022: %d failed logins, longest gap %d s\n", failures[1022], longest[1022]
    printf "no way in at all: %d rounds\n", both
    # The watchdog needs a few seconds to notice replaced libraries and restart the rescue sshd.
    exit !(NR > 60 && longest[1022] <= 10)
  }' || die "the rescue port was unusable for more than 10 seconds"
echo "session opened before the upgrade: last sign of life $session_age s ago"
((session_age < 10)) || die "the open session was lost"
on_server journalctl -t release-upgrade --no-pager -o short-iso | grep watchdog || true

step "Reboot"
docker restart -t 60 "$server" >/dev/null
wait_for_ssh

step "Stage: verify"
stage verify
on_server grep -q 'worker_connections 1234' /etc/nginx/nginx.conf || die "a local change in nginx.conf was lost"
on_server grep -q '^MaxAuthTries 5' /etc/ssh/sshd_config || die "a local change in sshd_config was lost"

step "Stage: cleanup"
stage cleanup
on_server grep PRETTY_NAME /etc/os-release
step "Upgrade test passed"
