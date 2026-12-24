#!/usr/bin/env bash
# Runs inside the test container.
source "$(dirname "$0")/lib.sh"
mock_lists
script=cf-ufw-sync.sh
own() { ufw show added | grep -c "comment 'cf-ufw-sync'"; }

ufw --force reset >/dev/null
ufw allow 22/tcp >/dev/null
ufw allow proto tcp from 203.0.113.0/24 to any port 80,443 comment 'office' >/dev/null
# Same rule as one we would add, but made by a person.
ufw deny proto tcp from 192.0.2.16/28 to any port 80,443 comment 'blocked by hand' >/dev/null
ufw deny log proto tcp from 192.0.2.32/28 to any port 80,443 comment 'blocked and logged' >/dev/null
ufw allow log-all proto tcp from 192.0.2.48/28 to any port 80,443 >/dev/null
ufw show added >/tmp/foreign

run $script --dry-run
expect "dry run lists the changes" 0 "would add    192.0.2.0/28"
check "  and makes none" cmp -s /tmp/foreign <(ufw show added)

run $script
expect "first run adds the ranges" 0 "added 14, removed 0"
expect "  and says that ufw is inactive" 0 "ufw is inactive"
check "  14 own rules" test "$(own)" = 14
expect "  a person's rule for a published range is left alone" 0 "leaving the existing rule for 192.0.2.16/28"
check "  all foreign rules are unchanged" cmp -s /tmp/foreign <(ufw show added | grep -v cf-ufw-sync)

ufw --force enable >/dev/null
run $script
expect "second run: no change" 0 "no change"

out=$(env -i PATH=/usr/bin:/bin CF_V4_URL="$CF_V4_URL" CF_V6_URL="$CF_V6_URL" bash "/repo/scripts/$script" 2>&1)
rc=$?
expect "works with the short PATH of cron" 0 "no change"

# A client in its own network namespace: is port 80 really filtered?
ip netns add client
ip link add veth0 type veth peer name veth1 netns client
ip addr add 192.0.2.1/24 dev veth0
ip link set veth0 up
ip -n client addr add 192.0.2.2/24 dev veth1
ip -n client addr add 192.0.2.200/24 dev veth1
ip -n client link set veth1 up
# shellcheck disable=SC2329 # called through check
from() { ip netns exec client curl -s -o /dev/null --max-time 3 --interface "$1" http://192.0.2.1/; }
check "  a listed address reaches nginx" from 192.0.2.2
refute "  an unlisted address does not" from 192.0.2.200

ufw show added >/tmp/synced
cp "$mock/v4" /tmp/v4
bad_list() {
  run $script
  expect "$1: exit 1" 1 "$2"
  check "  no rule changed" cmp -s /tmp/synced <(ufw show added)
}
rm "$mock/v4"; bad_list "download fails" "cannot download"
head -3 /tmp/v4 >"$mock/v4"; bad_list "truncated list" "only 3 different ranges"
for _ in {1..12}; do echo 192.0.2.0/28; done >"$mock/v4"; bad_list "one range repeated 12 times" "only 1 different ranges"
{ cat /tmp/v4; echo; echo 0.0.0.0/0; } >"$mock/v4"; bad_list "list that opens the ports to everyone" "not a plausible range"

# One range replaced by another. A wrapper records the order of the calls and can make one fail.
{ grep -v '^192.0.2.0/28' /tmp/v4; echo; echo 198.51.100.0/25; echo 198.51.100.128/25; } >"$mock/v4"
cat >/usr/local/sbin/ufw <<'WRAPPER'
#!/bin/sh
case "$*" in allow*|delete*) echo "$*" >>/tmp/calls ;; esac
case "$*" in "allow "*"$FAIL_ON"*) [ -z "$FAIL_ON" ] || exit 1 ;; esac
exec /usr/sbin/ufw "$@"
WRAPPER
chmod +x /usr/local/sbin/ufw
hash -r
export FAIL_ON=198.51.100.128/25
bad_list "ufw fails after the first of two new ranges" "undoing"
export FAIL_ON=
: >/tmp/calls
run $script
expect "a replaced range is swapped" 0 "added 2, removed 1"
check "  new ranges first, stale one last" test "$(cut -d' ' -f1 /tmp/calls | tr '\n' ' ')" = "allow allow delete "
refute "  the stale range is gone" grep -q 'from 192.0.2.0/28 ' <(ufw show added)
check "  foreign rules are still unchanged" cmp -s /tmp/foreign <(ufw show added | grep -v cf-ufw-sync)
rm /usr/local/sbin/ufw
hash -r

ufw allow log proto tcp from 198.51.100.0/25 to any port 80,443 comment 'cf-ufw-sync' >/dev/null
run $script
expect "logging switched on for one of our rules: still ours" 0 "no change"
cp /tmp/v4 "$mock/v4"
run $script
expect "  and removed when its range is stale" 0 "added 1, removed 2"
refute "  it is gone" grep -q 'from 198.51.100.0/25 ' <(ufw show added)

ufw allow log 80/tcp >/dev/null
run $script
expect "warns when a rule with logging opens a port to everyone" 0 "restrict nothing"
ufw delete allow log 80/tcp >/dev/null
ufw allow 'Nginx Full' >/dev/null
run $script
expect "warns when another rule opens the ports to everyone" 0 "restrict nothing"

sed -i 's/^IPV6=yes/IPV6=no/' /etc/default/ufw
run $script
expect "with IPv6 off in ufw, IPv6 ranges are skipped" 0 "skipping IPv6"
run $script --nonsense
expect "unknown argument" 1 "unknown argument"
finish
