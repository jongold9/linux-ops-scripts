# linux-ops-scripts

Five scripts for Ubuntu web servers, built around safe change: validate the input, keep the old state, change only what differs, check the result, roll back on failure.

| Script | What it does | The failure it is designed to survive |
|---|---|---|
| `cf-realip-update.sh` | Keeps nginx's trusted proxy ranges equal to Cloudflare's published lists | A failed download, a damaged list, or a file that nginx rejects |
| `cf-ufw-sync.sh` | Opens ports 80 and 443 only to those ranges | A damaged list, or ufw failing half-way: visitors are never locked out |
| `release-upgrade.sh` | Upgrades 22.04 to 24.04 in stages | Losing SSH while packages are replaced, or a dropped connection |
| `exposure-survey.sh` | Reports what the host exposes to the network. Read-only | Missing tools or rights: they are reported, never skipped in silence |
| `wp-integrity.py` | Compares WordPress core and plugins with the wordpress.org checksums. Read-only | A failed checksum download being mistaken for a clean site |

Each script is one self-contained file, so nothing has to be installed on the server:

```bash
ssh root@host 'bash -s' < scripts/exposure-survey.sh
```

## Run the tests

Needs only Docker. The first run also builds two Ubuntu images.

```bash
make test           # linters, then all scripts on 22.04 and 24.04
make upgrade-test   # a genuine 22.04 to 24.04 upgrade, about 5 minutes
make clean          # removes the test images
```

## Usage

### cf-realip-update.sh

```bash
ssh root@host 'bash -s' < scripts/cf-realip-update.sh
```

Writes `/etc/nginx/conf.d/cloudflare-realip.conf` and reloads nginx only if the list has changed. Exit code 0 means up to date, 1 means failed with the previous file in place. Messages go to syslog, errors also to stderr, so cron sends mail only when something is wrong:

```
17 4 * * * root /usr/local/sbin/cf-realip-update.sh >/dev/null
```

### cf-ufw-sync.sh

```bash
ssh root@host 'bash -s -- --dry-run' < scripts/cf-ufw-sync.sh
ssh root@host 'bash -s'              < scripts/cf-ufw-sync.sh
```

Changes only rules with the comment `cf-ufw-sync`. It never enables ufw, and it warns if another rule, such as `Nginx Full`, still opens the ports to everyone.

### release-upgrade.sh

```bash
ssh root@host 'URLS="https://example.com/ https://example.com/login" bash -s -- prep' < scripts/release-upgrade.sh
# Take a disk snapshot now. The upgrade itself cannot be undone.
ssh -p 1022 root@host true         # proves that the rescue port is open from outside
ssh root@host 'bash -s -- run'     < scripts/release-upgrade.sh
ssh root@host reboot
ssh root@host 'bash -s -- verify'  < scripts/release-upgrade.sh
ssh root@host 'bash -s -- cleanup' < scripts/release-upgrade.sh
```

| Stage | What happens |
|---|---|
| `prep` | Checks release, held and pending packages, disk space, and simulates the upgrade to see whether it removes a package that runs a service. Backs up `/etc` and the package list, records services, ports and HTTP codes, starts a second sshd on port 1022 |
| `run` | Refuses to start until somebody has logged in from another host on port 1022 since the last `prep`. Runs the upgrade in its own systemd unit; if the connection drops, repeat the command to follow it again. After a failure, start again with `prep`. Never reboots |
| `verify` | Compares services, ports and HTTP codes with the record. Exit code 1 and a list if anything is gone or different, or if a new port is open to the network. Accept intended ones with `ALLOW_PORTS="8080/tcp"`. New local ports are only mentioned |
| `cleanup` | Removes the second sshd, but only if the main one answers. Also the way back after `prep` |

Everything is kept in `/var/backups/release-upgrade`. The settings are described at the top of the script.

### exposure-survey.sh

```bash
ssh root@host 'bash -s' < scripts/exposure-survey.sh
```

Lists non-loopback listeners with process, user and unit, incoming firewall rules including those that ufw does not know, ports published by Docker and the effective sshd settings. Exit code 3 means that part of the report is missing.

### wp-integrity.py

```bash
ssh root@host 'python3 - /var/www/site' < scripts/wp-integrity.py
```

Lists modified, missing, replaced and unexpected files, PHP in `uploads`, and suspicious code in files without an official checksum. All other PHP that could not be verified, such as themes and `wp-config.php`, is named at the end and does not change the exit code. It never starts PHP.

| Exit code | Meaning |
|---|---|
| 0 | Everything with official checksums was compared, nothing found |
| 1 | Findings |
| 2 | Wrong arguments |
| 3 | No findings, but something could not be checked |

## How it is tested

Each test runs in a fresh systemd container with real nginx, ufw, sshd and Docker. Scripts are piped to `bash -s`, as over SSH. A local HTTP server replaces Cloudflare and wordpress.org.

The tests check effects, not only messages. For example, nginx must believe the client address sent by a listed proxy and ignore it from a stranger, and a client in another network namespace must be blocked by ufw but still reach a port published by Docker.

`make upgrade-test` runs all four stages over SSH while a second container tries to log in on both ports about once a second. The test also cuts the connection during `run` and follows the upgrade again. Measured in four upgrades on arm64:

| | Port 22 | Port 1022 |
|---|---|---|
| Longest time without a successful login | 168 to 178 s | 0 to 2 s |

Port 22 is down that long because the openssh-server package stops the service when it is unpacked and starts it only when it is configured, minutes later. Port 1022 is not perfect either: in three of the four upgrades it refused between one and three logins while the watchdog was reacting. The test fails if that lasts more than 10 seconds.

**Not exercised by any test:** kernel, bootloader and `/boot`; a real reboot (the container is restarted instead); netplan and cloud networking; snaps; databases and PHP during an upgrade; third-party repositories; power loss or a full disk in the middle of an upgrade. Rehearse on a clone of the real server first.

## Design decisions

- **No shared library.** The two Cloudflare scripts repeat about 40 lines. In return each file works through a pipe, without installation.
- **All code is in functions, called on the last line.** If the connection breaks while the script is being sent, bash runs nothing instead of the first half.
- **A strict list check.** At least 10 different IPv4 and 4 IPv6 ranges, and none wider than /8 or /16. If Cloudflare ever publishes fewer, the scripts stop and `MIN_V4` or `MIN_V6` must be lowered by hand.
- **Rules made by people win.** ufw silently overwrites the action, logging and comment of a rule for the same addresses and ports. The scripts leave such a rule alone and say so.
- **The watchdog restarts the rescue sshd when its libraries are replaced,** and only after `sshd -t` succeeds. A process that still uses the old libraries may not be able to load the new PAM modules. Open sessions are kept.
- **Files with a correct checksum are not scanned for suspicious code.** WordPress core contains code that looks odd, and false alarms teach people to ignore the report.

## Known limits

- The rescue sshd does not survive the reboot. `run` checks that the main one is valid and enabled, but keep the provider's console at hand.
- The upgrade runs unattended: every question of Ubuntu's upgrade tool is answered with yes, including the removal of obsolete packages. Locally changed configuration files are kept, so new defaults have to be merged by hand.
- `prep` finds the package behind a service through its unit, init script or program. If none of them belongs to a package, it says so and goes on.
- `verify` compares names. A service whose name contains a version, such as `php8.1-fpm`, is reported as gone.
- `cf-ufw-sync.sh` does not cover ports published by Docker, because they bypass ufw.
- wordpress.org has no checksums for themes and commercial plugins. Themes are only scanned for patterns, which a careful attacker can avoid; commercial plugins lead to exit code 3.
- `wp-integrity.py` expects `wp-content` in its standard place and does not follow symbolic links; it reports them as not checked.
