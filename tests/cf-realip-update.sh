#!/usr/bin/env bash
# Runs inside the test container.
source "$(dirname "$0")/lib.sh"
mock_lists
conf=/etc/nginx/conf.d/cloudflare-realip.conf
script=cf-realip-update.sh

# The address nginx believes in, for a request from $1 that claims to be 203.0.113.9.
seen_from() {
  curl -s --interface "$1" -H 'CF-Connecting-IP: 203.0.113.9' "http://$1:8088/"
}
workers() { pgrep -P "$(</run/nginx.pid)" | sort | tr '\n' ' '; }
ip addr add 192.0.2.10/32 dev lo
ip addr add 198.51.100.10/32 dev lo
# shellcheck disable=SC2016 # nginx variable
echo 'server { listen 8088; location / { return 200 "$remote_addr"; } }' >/etc/nginx/conf.d/echo.conf
systemctl restart nginx

echo "real_ip_header X-Real-IP;" >/etc/nginx/conf.d/clash.conf
run $script
expect "existing nginx config is broken by our file on the first run: exit 1" 1 "rejected the new file"
refute "  first run rolled back to no file at all" test -e $conf
check "  nginx config is valid again" nginx -t
rm /etc/nginx/conf.d/clash.conf

run $script
expect "first run installs the file" 0 "reloaded nginx"
check "  all 17 ranges, none glued together by the missing newline" \
  test "$(grep -cE '^set_real_ip_from [0-9a-f.:]+/[0-9]+;$' $conf)" = 17
sleep 1
check "  a trusted proxy's header is believed" test "$(seen_from 192.0.2.10)" = 203.0.113.9
check "  a stranger's header is ignored" test "$(seen_from 198.51.100.10)" = 198.51.100.10
check "  logged to syslog" grep -q reloaded <(journalctl -t cf-realip-update --no-pager)

before=$(workers)
sort -r "$mock/v4" >"$mock/v4.new" && mv "$mock/v4.new" "$mock/v4"
run $script
expect "same ranges in another order: no change" 0 "no change"
sleep 1
check "  nginx was not reloaded" test "$(workers)" = "$before"

out=$(env -i PATH=/usr/bin:/bin CF_V4_URL="$CF_V4_URL" CF_V6_URL="$CF_V6_URL" bash "/repo/scripts/$script" 2>&1)
rc=$?
expect "works with the short PATH of cron" 0 "no change"

cp $conf /tmp/good.conf
cp "$mock/v4" /tmp/v4
bad_list() { # bad_list DESCRIPTION EXPECTED_MESSAGE
  run $script
  expect "$1: exit 1" 1 "$2"
  check "  old file kept" cmp -s $conf /tmp/good.conf
}
rm "$mock/v4"; bad_list "download fails" "cannot download"
: >"$mock/v4"; bad_list "empty list" "only 0 different ranges"
head -3 /tmp/v4 >"$mock/v4"; bad_list "truncated list" "only 3 different ranges"
for _ in {1..12}; do echo 192.0.2.0/28; done >"$mock/v4"; bad_list "one range repeated 12 times" "only 1 different ranges"
{ cat /tmp/v4; echo; echo 192.0.02.0/28; } >"$mock/v4"; bad_list "octet with a leading zero" "not a plausible range"
echo '<html>Just a moment...</html>' >"$mock/v4"; bad_list "HTML instead of a list" "not a plausible range"
{ cat /tmp/v4; echo 0.0.0.0/0; } >"$mock/v4"; bad_list "list that trusts everyone" "not a plausible range"
{ cat /tmp/v4; echo '192.0.2.0/24; include /tmp/x'; } >"$mock/v4"; bad_list "injected directive" "not a plausible range"
{ cat /tmp/v4; echo 192.0.2.1/24; } >"$mock/v4"; bad_list "address that is not a network" "not a plausible range"

{ cat /tmp/v4; echo 198.51.100.0/24; } >"$mock/v4"
echo "nonsense;" >/etc/nginx/conf.d/broken.conf
bad_list "nginx config was already broken" "already broken"
rm /etc/nginx/conf.d/broken.conf
# Accepts the config once, then rejects it: the failure appears only with the new file in place.
# shellcheck disable=SC2016 # expands in the wrapper
printf '#!/bin/sh\n[ "$1" != -t ] || ! grep -qs 198.51.100 %s || { echo rejected >&2; exit 1; }\nexec /usr/sbin/nginx "$@"\n' \
  $conf >/usr/local/sbin/nginx
chmod +x /usr/local/sbin/nginx
hash -r
bad_list "nginx -t rejects an update" "restoring the previous state"
rm /usr/local/sbin/nginx
hash -r
mkdir -p /run/systemd/system/nginx.service.d
printf '[Service]\nExecReload=\nExecReload=/bin/false\n' >/run/systemd/system/nginx.service.d/fail.conf
systemctl daemon-reload
bad_list "reload fails" "reload failed"
rm -r /run/systemd/system/nginx.service.d
systemctl daemon-reload

run $script
expect "a new range is picked up" 0 "reloaded nginx"
sleep 1
check "  and trusted" test "$(seen_from 198.51.100.10)" = 203.0.113.9
check "no temporary files left behind" test "$(ls /etc/nginx/conf.d)" = "$(printf 'cloudflare-realip.conf\necho.conf')"

(
  flock 9
  run $script
  expect "a second copy running at the same time refuses to start" 1 "another run"
  finish
) 9>/run/lock/cf-realip-update.lock || failed=1
finish
