#!/usr/bin/env bash
# Runs inside the test container. Covers every stage except the upgrade itself, see full-upgrade.sh.
source "$(dirname "$0")/lib.sh"
script=release-upgrade.sh
state=/var/backups/release-upgrade

if ! grep -q 'VERSION_ID="22.04"' /etc/os-release; then
  run $script prep
  expect "refuses to upgrade another release" 1 "expected 22.04"
  finish
fi

ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
cp ~/.ssh/id_ed25519.pub ~/.ssh/authorized_keys
address=$(hostname -I | cut -d' ' -f1)
# "Outside" is a client in its own network namespace.
ip netns add client
ip link add veth0 type veth peer name veth1 netns client
ip addr add 192.0.2.1/24 dev veth0
ip link set veth0 up
ip -n client addr add 192.0.2.2/24 dev veth1
ip -n client link set veth1 up
options=(-o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=5)
# shellcheck disable=SC2329 # called through check
login() { ip netns exec client ssh "${options[@]}" -p "$1" root@192.0.2.1 true; }

# Packages with a running service that the next release does not have. They differ in how systemd and dpkg
# know the service: legacy NAME FILE, with the content of the file on stdin.
legacy() {
  local dir=/tmp/legacy/$1
  mkdir -p "$dir/DEBIAN" "$(dirname "$dir$2")"
  printf 'Package: %s\nVersion: 1\nArchitecture: all\nMaintainer: Test <test@example.com>\nDescription: test\n' "$1" \
    >"$dir/DEBIAN/control"
  cat >"$dir$2"
  chmod 755 "$dir$2"
  dpkg-deb -b "$dir" "$dir.deb" >/dev/null
  dpkg -i "$dir.deb" >/dev/null
}
unit=$'[Service]\nExecStart=/bin/sleep infinity'
legacy legacy-lib /lib/systemd/system/legacy-lib.service <<<"$unit"
legacy legacy-usr /usr/lib/systemd/system/legacy-usr.service <<<"$unit"
legacy legacy-edited /lib/systemd/system/legacy-edited.service <<<"$unit"
cp /lib/systemd/system/legacy-edited.service /etc/systemd/system/ # as "systemctl edit --full" does
# shellcheck disable=SC2016 # expands in the init script
legacy legacy-init /etc/init.d/legacy-init <<<'#!/bin/sh
### BEGIN INIT INFO
# Provides: legacy-init
# Required-Start:
# Required-Stop:
# Default-Start: 2 3 4 5
# Default-Stop:
# Short-Description: test
### END INIT INFO
[ "$1" != start ] || sleep infinity >/dev/null 2>&1 &'
legacy legacy-program /opt/legacy/program </bin/sleep
printf '[Service]\nExecStart=/opt/legacy/program infinity\n' >/etc/systemd/system/homemade.service
systemctl daemon-reload
legacy_packages="legacy-lib legacy-usr legacy-edited legacy-init legacy-program"
systemctl start legacy-lib legacy-usr legacy-edited legacy-init homemade
apt-get -qq update
apt-get -qq -y dist-upgrade >/dev/null 2>&1

run $script run
expect "run without prep is refused" 1 "use the stage 'prep' first"

apt-mark hold curl >/dev/null
touch /run/reboot-required
mount -o remount,noexec /tmp
MIN_FREE_MB=99999999 run $script prep
expect "prep refuses, and lists all problems at once" 1 "nothing was changed"
expect "  held package" 1 "held packages: curl"
expect "  pending reboot" 1 "a reboot is pending"
expect "  /tmp without exec" 1 "/tmp is mounted noexec"
expect "  too little disk space" 1 "MB free for /var"
for package in $legacy_packages; do
  expect "  running service whose package is not in 24.04: $package" 1 "$package is not in the 24.04 archive"
done
refute "  no backup or second sshd left behind" test -e $state
apt-mark unhold curl >/dev/null
rm /run/reboot-required
mount -o remount,exec /tmp

ufw allow 22/tcp >/dev/null
ufw allow 80/tcp >/dev/null
ufw --force enable >/dev/null
export ALLOW_REMOVE=$legacy_packages
python3 -c 'import socket,time; s=socket.create_server(("", 1022)); time.sleep(600)' &
sleep 1
run $script prep
expect "prep refuses an occupied rescue port" 1 "port 1022 is in use"
kill %1
wait %1 2>/dev/null

echo "ListenAddress 127.0.0.1:22" >/etc/ssh/sshd_config.d/address.conf
run $script prep
expect "rescue sshd cannot start: removed again" 1 "removed it again"
refute "  no rescue unit" systemctl is-active release-upgrade-sshd
refute "  no firewall rule" grep -q 1022 <(ufw show added)
rm /etc/ssh/sshd_config.d/address.conf

# listen ADDRESS PORT: returns when the port is open. IPv4 inside IPv6 is how Java programs listen.
listen() {
  python3 -c '
import socket, sys, time
s = socket.socket(socket.AF_INET6)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
s.bind(("::ffff:" + sys.argv[1], int(sys.argv[2])))
s.listen()
time.sleep(3600)' "$1" "$2" &
  until [[ -n $(ss -Hltn "sport = :$2") ]]; do sleep 0.2; done
}
listen 127.0.0.1 3306
database=$!
export URLS="http://127.0.0.1/ http://127.0.0.1/missing"
run $script prep
expect "prep succeeds" 0 "Ready."
check "  backup of /etc is readable and complete" grep -qx etc/nginx/nginx.conf <(tar -tzf $state/etc.tar.gz)
check "  backup is private" test "$(stat -c %a $state/etc.tar.gz)" = 600
check "  package list saved" grep -q ^nginx $state/packages.txt
check "  a local port such as that of a database is recorded" grep -qx "tcp loopback 3306" $state/before/ports
check "  HTTP codes recorded" grep -qx "404 http://127.0.0.1/missing" $state/before/http

run $script run
expect "run is refused until somebody has used the rescue port" 1 "nobody has logged in"
check "login on the rescue port, through ufw" login 1022

ufw allow log 1023/tcp comment 'made by hand' >/dev/null
RESCUE_PORT=1023 run $script prep
expect "prep repeated with another port" 0 "Ready."
refute "  the firewall rule for the first port is gone" grep -q 1022 <(ufw show added)
check "  a person's rule for the new port is not overwritten" \
  grep -qx "ufw allow log 1023/tcp comment 'made by hand'" <(ufw show added)
run $script run
expect "  the login on the earlier rescue sshd does not count" 1 "nobody has logged in"
ssh "${options[@]}" -p 1023 "root@$address" true 2>/dev/null
run $script run
expect "  nor does a login from the host itself" 1 "nobody has logged in"
ip netns exec client ssh "${options[@]}" -p 1023 -l 'Accepted publickey for root' 192.0.2.1 true 2>/dev/null
run $script run
expect "  nor a refused login with a misleading user name" 1 "nobody has logged in"
run $script prep
expect "prep repeated with the first port" 0 "Ready."
check "  the person's rule is still there" grep -qx "ufw allow log 1023/tcp comment 'made by hand'" <(ufw show added)
check "  login" login 1022

systemctl stop ssh
sleep 3
refute "main ssh service stopped: port 22 is dead" login 22
check "  the rescue port still works" login 1022
run $script cleanup
expect "  cleanup refuses to remove the last way in" 1 "main sshd does not answer"
echo "Broken yes" >/etc/ssh/sshd_config.d/broken.conf
systemctl kill -s KILL release-upgrade-sshd
sleep 4
check "  rescue sshd comes back after a kill, even with a broken /etc/ssh" login 1022
rm /etc/ssh/sshd_config.d/broken.conf

before=$(systemctl show -p MainPID --value release-upgrade-sshd)
mv /usr/sbin/sshd /usr/sbin/sshd.old && cp -p /usr/sbin/sshd.old /usr/sbin/sshd && rm /usr/sbin/sshd.old
sleep 6
refute "watchdog restarts the rescue sshd when its files were replaced" \
  test "$before" = "$(systemctl show -p MainPID --value release-upgrade-sshd)"
check "  login still works" login 1022
systemctl start ssh

# upgrade_tool COMMAND: replaces the real tool, except for the question which release is available.
upgrade_tool() {
  # shellcheck disable=SC2016 # expands in the wrapper
  printf '#!/bin/sh\n[ "$1" != -c ] || exec /usr/bin/do-release-upgrade -c\n%s\n' "$1" >/usr/local/sbin/do-release-upgrade
}
upgrade_tool 'echo "simulated failure"; exit 1'
chmod +x /usr/local/sbin/do-release-upgrade
hash -r
run $script run
expect "upgrade tool fails: clear message" 1 "Do NOT reboot"
check "  rescue sshd is kept" login 1022
run $script run
expect "  asked again, for example after a dropped connection: same answer" 1 "Following the upgrade"
upgrade_tool 'exit 0'
run $script prep
expect "  prep makes a new attempt possible" 0 "Ready."
login 1022
run $script run
expect "upgrade tool gives up with exit code 0: still a failure" 1 "this is Ubuntu 22.04"
expect "  this was a new attempt" 1 "Upgrade started"

run $script verify
expect "verify on the old release is refused" 1 "expected 24.04"
# Pretend that the upgrade happens, to test the comparison.
# shellcheck disable=SC2016 # expands in the wrapper
upgrade_tool 'sed -i "s/22\.04/24.04/" "$(readlink -f /etc/os-release)"'
run $script prep
expect "prep after giving up with exit code 0" 0 "Ready."
login 1022
run $script run
expect "  the next attempt succeeds" 0 "Upgraded to 24.04"
listen 127.0.0.1 8124
local_port=$!
run $script verify
expect "verify passes when nothing is missing" 0 "Verified"
expect "  and mentions a new local port" 0 "new local port: 8124/tcp"
listen 0.0.0.0 8123
public_port=$!
run $script verify
expect "verify fails when a new port is open to the network" 1 "new public port: 8123/tcp"
ALLOW_PORTS="53/udp 8123/tcp" run $script verify
expect "  unless it is intended" 0 "Verified"
kill "$local_port" "$public_port"
wait "$local_port" "$public_port" 2>/dev/null
printf '#!/bin/sh\nexit 1\n' >/usr/local/sbin/ss
chmod +x /usr/local/sbin/ss
hash -r
run $script verify
expect "verify fails when ports cannot be listed" 1 "cannot list the listening ports"
rm /usr/local/sbin/ss
hash -r
systemctl stop nginx
kill "$database"
run $script verify
expect "verify reports a service that is gone" 1 "service not running: nginx.service"
expect "  its port" 1 "port not listening: tcp public 80"
expect "  the port of a local database" 1 "port not listening: tcp loopback 3306"
expect "  and its HTTP status" 1 "HTTP now:    000 http://127.0.0.1/"
systemctl start nginx

ufw disable >/dev/null
echo "AddressFamily inet6" >/etc/ssh/sshd_config.d/address.conf
systemctl restart ssh
sleep 1
run $script cleanup
expect "cleanup, with ufw off and a main sshd on IPv6 only" 0 "Removed the rescue sshd"
refute "  rescue port is closed" login 1022
refute "  firewall rule is gone" grep -q 1022 <(ufw show added)
check "  other firewall rules are kept" grep -q 'allow 22/tcp' <(ufw show added)
check "  backups are kept" test -s $state/etc.tar.gz
check "  no copy of the host keys is left" test ! -e $state/ssh
finish
