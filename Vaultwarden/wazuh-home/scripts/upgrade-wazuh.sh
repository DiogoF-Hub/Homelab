#!/bin/bash
#
# upgrade-wazuh.sh: one command for a Wazuh upgrade on wazuh-home.
# Run by hand as root when the nightly #maintenance report shows a new
# Wazuh version:
#
#   sudo /root/wazuh/upgrade-wazuh.sh
#
# What it does, in order (it stops at the first failure and asks before
# each phase):
#   1. Checks what apt offers. Normal releases only (4.14.x -> 4.14.y): a
#      bigger jump (4.15, 5.x) stops here, follow Wazuh's upgrade guide
#      for those (see ../UPGRADE.md).
#   2. Pre-checks: the four services running, every agent Active, disk.
#   3. The server, as in ../UPGRADE.md: stop, upgrade the four packages
#      (every locally edited config file kept, the package's version saved
#      next to it as .dpkg-dist), heap checked at 3 GB, GeoIP database
#      back, holds back on, start (indexer first).
#   4. The agents, remotely: the manager downloads the signed WPK package
#      from packages.wazuh.com (443) and pushes it to each outdated agent
#      over 1514, so the agents need no internet and no SSH from here.
#   5. Checks: every agent Active on the manager's version.
#
# Take a Proxmox snapshot of wazuh-home first (since 4.12 an indexer
# upgrade can't be undone by downgrading); the script asks for it.

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -o pipefail

# === ROOT CHECK ===
if [ "$(id -u)" -ne 0 ]; then
    echo "Must be run as root: sudo $0" >&2
    exit 1
fi

# === CONFIG ===
SERVER_PACKAGES=(wazuh-indexer wazuh-manager wazuh-dashboard filebeat)
SERVER_SERVICES=(wazuh-indexer wazuh-manager filebeat wazuh-dashboard)
JVM_OPTIONS="/etc/wazuh-indexer/jvm.options"
HEAP="3g"
GEOIP_SOURCE="/var/lib/GeoIP/GeoLite2-City.mmdb"
GEOIP_TARGET="/usr/share/wazuh-indexer/modules/ingest-geoip/GeoLite2-City.mmdb"
MIN_FREE_GB=5
AGENT_WAIT_SECONDS=300
LOG_FILE="/var/log/wazuh-upgrade-$(date '+%Y-%m-%d-%H%M%S').log"

# No dpkg / needrestart prompts in the middle of the upgrade
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

# === LOCKS ===
# 1. Never two upgrades at once
exec 8>/var/run/wazuh-upgrade.lock
if ! flock -n 8; then
    echo "Another upgrade is already running." >&2
    exit 1
fi

# 2. Never during the nightly main.sh (same lock file as main.sh)
exec 9>/var/run/autoupdate.lock
if ! flock -n 9; then
    echo "The nightly update (main.sh) is running, try again when it's done." >&2
    exit 1
fi

# === LOG ===
# Everything on screen also goes to the log file
exec > >(tee -a "$LOG_FILE") 2>&1
echo "Wazuh upgrade, $(date '+%Y-%m-%d %H:%M:%S'), log: $LOG_FILE"

# === HELPERS ===

# fail MESSAGE: print the reason and stop
fail() {
    echo
    echo "STOPPED: $1"
    echo "Nothing after this point was done. Log: $LOG_FILE"
    exit 1
}

# ask QUESTION: yes/no question, default no
ask() {
    local answer
    read -r -p "$1 [y/N] " answer < /dev/tty
    [ "$answer" = "y" ] || [ "$answer" = "Y" ]
}

# step TITLE: a visible header for each phase
step() {
    echo
    echo "=== $1 ==="
}

# installed_version PACKAGE: e.g. 4.14.10-1, empty if not installed
installed_version() {
    dpkg-query -W -f='${Version}' "$1" 2>/dev/null
}

# candidate_version PACKAGE: the version apt would install
candidate_version() {
    apt-cache policy "$1" | awk '/Candidate:/ { print $2 }'
}

# major_minor VERSION: 4.14.10-1 -> 4.14
major_minor() {
    echo "$1" | cut -d. -f1-2
}

# manager_version: the running manager's version, e.g. v4.14.11
manager_version() {
    /var/ossec/bin/wazuh-control info -v 2>/dev/null
}

# agent_ids: the IDs of every agent except the manager itself (000)
agent_ids() {
    /var/ossec/bin/agent_control -l 2>/dev/null \
        | awk -F'[ ,]+' '/ID: / && $3 != "000" { print $3 }'
}

# count_active_agents: how many agents (not 000) are Active
count_active_agents() {
    /var/ossec/bin/agent_control -l 2>/dev/null \
        | grep 'ID: ' | grep -v 'ID: 000' | grep -c ', Active$'
}

# agent_version ID: the agent's version, e.g. Wazuh v4.14.11
agent_version() {
    /var/ossec/bin/agent_control -i "$1" 2>/dev/null \
        | awk -F': *' '/Client version/ { print $2 }'
}

# === 1. WHAT IS THERE TO UPGRADE ===
step "1. Versions"

apt-get update -qq || fail "apt-get update failed."

INSTALLED="$(installed_version wazuh-manager)"
CANDIDATE="$(candidate_version wazuh-manager)"
[ -n "$INSTALLED" ] || fail "wazuh-manager is not installed on this host."

echo "wazuh-manager installed: $INSTALLED, available: $CANDIDATE"

SERVER_UPGRADE="no"
if [ "$INSTALLED" != "$CANDIDATE" ]; then
    # 1. Only normal releases inside the same major.minor
    if [ "$(major_minor "$INSTALLED")" != "$(major_minor "$CANDIDATE")" ]; then
        fail "$INSTALLED -> $CANDIDATE is a bigger jump than a normal release. Read the release notes and follow Wazuh's upgrade guide instead (see UPGRADE.md)."
    fi
    SERVER_UPGRADE="yes"
    echo "The server will be upgraded to $CANDIDATE."
else
    echo "The server is already on the newest version; only outdated agents (if any) will be upgraded."
fi

# === 2. PRE-CHECKS ===
step "2. Pre-checks"

# 1. The four services must be running before we touch anything
for service in "${SERVER_SERVICES[@]}"; do
    if ! systemctl is-active --quiet "$service"; then
        fail "$service is not running. Fix that first."
    fi
done
echo "All four services are active."

# 2. Every agent Active (a disconnected agent can't receive its WPK)
TOTAL_AGENTS="$(agent_ids | wc -l)"
ACTIVE_AGENTS="$(count_active_agents)"
echo "Agents active: $ACTIVE_AGENTS of $TOTAL_AGENTS"
if [ "$ACTIVE_AGENTS" -ne "$TOTAL_AGENTS" ]; then
    /var/ossec/bin/agent_control -l | grep 'ID: ' | grep -v ', Active'
    ask "Not every agent is Active (listed above). Continue anyway?" || fail "Stopped by you."
fi

# 3. Disk space for the packages and the indexer
FREE_GB="$(df --output=avail -BG / | tail -n 1 | tr -dc '0-9')"
echo "Free on /: ${FREE_GB} GB"
if [ "$FREE_GB" -lt "$MIN_FREE_GB" ]; then
    fail "Less than ${MIN_FREE_GB} GB free on /."
fi

# === 3. THE SERVER ===
if [ "$SERVER_UPGRADE" = "yes" ]; then
    step "3. Server upgrade to $CANDIDATE"

    ask "Did you take a Proxmox snapshot of wazuh-home?" || fail "Take the snapshot first (Proxmox: wazuh-home > Snapshots > Take Snapshot)."
    ask "Stop Wazuh and upgrade the server now?" || fail "Stopped by you."

    # 1. Stop everything, indexer last
    systemctl stop filebeat wazuh-dashboard wazuh-manager wazuh-indexer || fail "Could not stop the services."
    echo "Services stopped."

    # 2. Keep a copy of the current jvm.options
    cp -p "$JVM_OPTIONS" "${JVM_OPTIONS}.old" || fail "Could not back up $JVM_OPTIONS."

    # 3. Upgrade all four, keeping every locally edited config file
    #    (opensearch.yml, opensearch_dashboards.yml, filebeat.yml,
    #    jvm.options...). The package's version of each is saved next to
    #    it as .dpkg-dist, fine for a normal release.
    apt-get install -y --allow-change-held-packages \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        "${SERVER_PACKAGES[@]}" \
        || fail "Installing the server packages failed."

    # 4. Config files the package wanted to change (kept as they were)
    find /etc/wazuh-indexer /etc/wazuh-dashboard /etc/filebeat /var/ossec/etc \
        -name '*.dpkg-dist' -newer "${JVM_OPTIONS}.old" 2>/dev/null \
        | sed 's/^/Kept yours, new version saved as: /'

    # 5. The install drops the holds, put them back
    apt-mark hold "${SERVER_PACKAGES[@]}" > /dev/null || fail "Could not put the holds back."

    # 6. Heap at 3 GB on both lines (already, since jvm.options was kept)
    sed -i "s/^-Xms.*/-Xms${HEAP}/; s/^-Xmx.*/-Xmx${HEAP}/" "$JVM_OPTIONS" || fail "Could not set the heap."
    grep -E '^-Xm[sx]' "$JVM_OPTIONS"

    # 7. The package put its old bundled GeoIP database back
    if [ -f "$GEOIP_SOURCE" ]; then
        cp "$GEOIP_SOURCE" "$GEOIP_TARGET" || fail "Could not copy the GeoIP database."
        echo "GeoIP database copied back."
    fi

    # 8. Start, indexer first, then wait until it listens on 9200
    systemctl daemon-reload
    systemctl restart wazuh-indexer || fail "wazuh-indexer did not start."
    echo -n "Waiting for the indexer"
    for _ in $(seq 1 36); do
        if ss -ltn | grep -q ':9200 '; then
            break
        fi
        echo -n "."
        sleep 5
    done
    echo
    ss -ltn | grep -q ':9200 ' || fail "The indexer is not listening on 9200 after 3 minutes."
    sleep 15

    systemctl restart wazuh-manager filebeat wazuh-dashboard || fail "Could not start the manager, filebeat or the dashboard."

    # 9. Checks: four services active, four holds, same versions
    for service in "${SERVER_SERVICES[@]}"; do
        systemctl is-active --quiet "$service" || fail "$service is not active after the upgrade."
    done
    echo "All four services are active."

    HELD="$(apt-mark showhold)"
    for package in "${SERVER_PACKAGES[@]}"; do
        echo "$HELD" | grep -qx "$package" || fail "$package is not held any more."
    done
    echo "All four packages are held again."

    for package in wazuh-indexer wazuh-manager wazuh-dashboard; do
        echo "$package: $(installed_version "$package")"
    done
else
    step "3. Server: nothing to do"
fi

# === 4. THE AGENTS ===
step "4. Agents"

# 1. After a manager restart the agents need a moment to reconnect
echo -n "Waiting for the agents to reconnect"
for _ in $(seq 1 24); do
    if [ "$(count_active_agents)" -eq "$TOTAL_AGENTS" ]; then
        break
    fi
    echo -n "."
    sleep 5
done
echo
echo "Agents active: $(count_active_agents) of $TOTAL_AGENTS"

# 2. Which agents are older than the manager
OUTDATED_LIST="$(/var/ossec/bin/agent_upgrade -l 2>&1)"
echo "$OUTDATED_LIST"
OUTDATED_IDS="$(echo "$OUTDATED_LIST" | awk '/^ *[0-9][0-9][0-9] / { print $1 }' | tr '\n' ' ')"

if [ -z "$OUTDATED_IDS" ]; then
    echo "Every agent is already on the manager's version."
else
    ask "Upgrade agents $OUTDATED_IDS remotely now?" || fail "Stopped by you (the server part, if any, is done)."

    # 3. The manager pushes the WPK to each agent; the agent installs it
    #    and restarts itself
    # shellcheck disable=SC2086
    /var/ossec/bin/agent_upgrade -a $OUTDATED_IDS || fail "agent_upgrade reported an error (see above)."
fi

# === 5. FINAL CHECK ===
step "5. Result"

TARGET="$(manager_version)"
echo "Manager: $TARGET"

# 1. Wait until every agent is back and on the manager's version
echo -n "Waiting for every agent on $TARGET"
ALL_GOOD="no"
for _ in $(seq 1 $((AGENT_WAIT_SECONDS / 10))); do
    ALL_GOOD="yes"
    for id in $(agent_ids); do
        if [ "$(agent_version "$id")" != "Wazuh $TARGET" ]; then
            ALL_GOOD="no"
        fi
    done
    [ "$(count_active_agents)" -eq "$TOTAL_AGENTS" ] || ALL_GOOD="no"
    [ "$ALL_GOOD" = "yes" ] && break
    echo -n "."
    sleep 10
done
echo

# 2. One line per agent
for id in $(agent_ids); do
    NAME="$(/var/ossec/bin/agent_control -i "$id" 2>/dev/null | awk -F': *' '/Agent Name/ { print $2 }')"
    STATUS="$(/var/ossec/bin/agent_control -i "$id" 2>/dev/null | awk -F': *' '/^ *Status:/ { print $2 }')"
    echo "$id $NAME: $(agent_version "$id"), $STATUS"
done

echo
if [ "$ALL_GOOD" = "yes" ]; then
    echo "DONE: server and every agent on $TARGET."
    echo "Left by hand: log into the dashboard, and delete the Proxmox snapshot after a few normal days."
else
    echo "NOT DONE: an agent is not Active or not on $TARGET yet (list above)."
    echo "Check it with: sudo /var/ossec/bin/agent_upgrade -l"
    exit 1
fi
