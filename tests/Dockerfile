# An Ubuntu server with systemd as PID 1, close enough to a small VM for these scripts.
ARG BASE=ubuntu:noble-20261214
FROM ${BASE}
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get dist-upgrade -y \
    && apt-get install -y --no-install-recommends \
        systemd systemd-sysv dbus libpam-systemd ubuntu-minimal update-manager-core \
        nginx ufw iptables nftables iproute2 curl openssh-server openssh-client python3 ca-certificates \
        busybox-static docker.io \
    && rm -rf /var/lib/apt/lists/* \
    # Docker images forbid package scripts to restart services. A real server does not.
    && rm -f /usr/sbin/policy-rc.d \
    # Docker manages the network and the resolver; the Docker daemon is started only by the test that needs it.
    && systemctl mask systemd-resolved systemd-networkd systemd-networkd-wait-online \
        docker.socket docker.service containerd.service
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
