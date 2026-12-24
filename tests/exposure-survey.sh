#!/usr/bin/env bash
# Runs inside the test container.
source "$(dirname "$0")/lib.sh"
script=exposure-survey.sh
mkdir -p /run/sshd
printf 'PasswordAuthentication yes\nMatch User backup\n  X11Forwarding no\n' >/etc/ssh/sshd_config.d/10-test.conf
python3 -m http.server --bind 127.0.0.1 7001 >/dev/null 2>&1 &
runuser -u nobody -- python3 -m http.server --directory /usr/share --bind 0.0.0.0 7002 >/dev/null 2>&1 &
trap 'kill %1 %2' EXIT
systemctl unmask docker.socket docker.service containerd.service 2>/dev/null
systemctl start docker

ufw --force reset >/dev/null
run $script
expect "unprotected host: complete report" 0 "Complete."
expect "  says that iptables lets everything in" 0 "iptables lets everything in"
check "  public listener with process, user and unit" grep -qE '^tcp +0\.0\.0\.0:80 +nginx +[0-9]+ +root +nginx\.service' <<<"$out"
check "  the user behind a listener" grep -qE '0\.0\.0\.0:7002 +python3 +[0-9]+ +nobody' <<<"$out"
refute "  loopback listener is left out" grep -q ':7001' <<<"$out"
expect "  effective sshd setting from an included file" 0 "WARNING: password logins are allowed"
expect "  Match blocks are mentioned" 0 "WARNING: Match blocks"

nft add table inet custom
nft 'add chain inet custom in { type filter hook input priority 0; }'
nft add rule inet custom in tcp dport 9999 drop
run $script
expect "rules made directly with nft are shown" 0 "tcp dport 9999 drop"
nft delete table inet custom

# Docker and ufw together, checked with real traffic.
ufw allow 80/tcp >/dev/null
ufw --force enable >/dev/null
tar -C / -cf - usr/bin/busybox bin 2>/dev/null | docker import - local/busybox >/dev/null
docker run -d --name web -p 7080:80 -p 127.0.0.1:7081:80 local/busybox /usr/bin/busybox httpd -f -p 80 >/dev/null
ip netns add client
ip link add veth0 type veth peer name veth1 netns client
ip addr add 192.0.2.1/24 dev veth0
ip link set veth0 up
ip -n client addr add 192.0.2.2/24 dev veth1
ip -n client link set veth1 up
ip -n client route add default via 192.0.2.1
sleep 2
# shellcheck disable=SC2329 # called through check
client() { ip netns exec client curl -s -o /dev/null --max-time 3 "$1"; }
iptables -I INPUT -p tcp --dport 3306 -j ACCEPT
nft add table inet custom
nft 'add chain inet custom in { type filter hook input priority 0; }'
nft add rule inet custom in tcp dport 9999 drop
run $script
expect "ufw rules are shown" 0 "Status: active"
expect "  and an iptables rule in front of them, which ufw does not know" 0 "--dport 3306 -j ACCEPT"
expect "  and rules made directly with nft" 0 "tcp dport 9999 drop"
refute "  but not ufw's own chains" grep -q 'ufw-before-input' <<<"$out"
iptables -D INPUT -p tcp --dport 3306 -j ACCEPT
nft delete table inet custom
check "  published port is listed" grep -qE '^web +0\.0\.0\.0:7080->80/tcp' <<<"$out"
refute "  port published on loopback is not" grep -q '7081->' <<<"$out"
expect "  with the warning about ufw" 0 "ufw rules do not protect them"
refute "  the claim holds: ufw blocks port 7002 from outside" client http://192.0.2.1:7002/
check "  the claim holds: Docker's port 7080 answers anyway" client http://192.0.2.1:7080/
# ufw closes IPv6 when its IPv6 support is off, so the report must not raise a false alarm, but it must
# notice when that protection is gone.
sed -i 's/^IPV6=yes/IPV6=no/' /etc/default/ufw
ufw reload >/dev/null
run $script
refute "IPv6 off in ufw: no false alarm" grep -q 'ip6tables lets everything in' <<<"$out"
ip6tables -P INPUT ACCEPT
ip6tables -F INPUT
run $script
expect "  IPv6 really open behind an active ufw" 0 "WARNING: ip6tables lets everything in"
sed -i 's/^IPV6=no/IPV6=yes/' /etc/default/ufw
ufw reload >/dev/null

systemctl stop docker.socket docker
run $script
expect "Docker daemon is down: reported, not skipped" 3 "NOT CHECKED: docker ps failed"

touch /tmp/stamp
run $script
check "read-only: no file in /etc, /var/lib or /run/sshd changed" \
  test -z "$(find /etc /var/lib /run/sshd -cnewer /tmp/stamp)"

rmdir /run/sshd 2>/dev/null
run $script
expect "sshd -T cannot run: reported, not skipped" 3 "NOT CHECKED: sshd -T failed"
mkdir -p /run/sshd

printf '#!/bin/sh\necho "Cannot open netlink socket" >&2\nexit 1\n' >/usr/local/sbin/ss
chmod +x /usr/local/sbin/ss
hash -r
run $script
expect "ss fails: reported, not shown as an empty list" 3 "NOT CHECKED: ss failed"
rm /usr/local/sbin/ss
hash -r

# A PATH with the basics only.
mkdir /tmp/bin
for tool in bash awk sed grep sort uname date ps; do ln -s "$(command -v $tool)" /tmp/bin/; done
out=$(PATH=/tmp/bin /bin/bash -s 2>&1 <"/repo/scripts/$script")
rc=$?
expect "no ss: reported" 3 "NOT CHECKED: ss is not installed"
expect "  no firewall tools: reported" 3 "NOT CHECKED: none of ufw, iptables and nft"
expect "  the other sections still run" 3 "permitrootlogin"
refute "  no shell errors" grep -q 'command not found' <<<"$out"

out=$(runuser -u nobody -- bash -s 2>&1 <"/repo/scripts/$script")
rc=$?
expect "without root: says what is missing" 3 "NOT CHECKED: firewall rules, run as root"
finish
