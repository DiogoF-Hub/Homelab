#! /bin/bash

# Runs @reboot from root's crontab, and main.sh calls it after the nightly update when no reboot is needed

set -eu

cd /home/pi/pihole || exit 1

# 1. Wait for a default route (network up)
for i in $(seq 1 60); do
    if /usr/sbin/ip route | /bin/grep -q '^default '; then
        break
    fi
    /bin/sleep 1
done

# 2. Wait for resolv.conf to contain at least one nameserver
for i in $(seq 1 60); do
    if /bin/grep -qE '^\s*nameserver\s+[0-9.]+' /etc/resolv.conf; then
        break
    fi
    /bin/sleep 1
done

# 3. Optional: wait until DNS actually resolves (the VM itself uses a public resolver, not its own Pi-hole)
for i in $(seq 1 60); do
    if /usr/bin/getent hosts cloudflare.com >/dev/null 2>&1; then
        break
    fi
    /bin/sleep 1
done

/usr/bin/docker compose up -d --force-recreate
