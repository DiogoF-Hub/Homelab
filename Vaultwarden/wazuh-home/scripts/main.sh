#!/bin/bash
#
# main.sh: nightly OS update for wazuh-home (manager + indexer + dashboard).
# Run by root's cron. apt update / full-upgrade / autoremove / clean, refresh
# the indexer's GeoIP database, log locally to /srv/logs (TrueNAS pulls the
# logs over SFTP as `fetcher`, wazuh-home mounts nothing), and reboot only
# when the update needs it (a package wrote /var/run/reboot-required, or
# needrestart sees a newer kernel than the running one).
#
# The Wazuh packages (wazuh-manager, wazuh-indexer, wazuh-dashboard,
# filebeat) are apt-held, so this never upgrades them; they're upgraded by
# hand with ../UPGRADE.md, manager host first, then the agents.
#
# Every upgrade keeps locally edited config files (dpkg --force-confold)
# instead of stopping at dpkg's keep-or-replace prompt. dpkg logs each kept
# file to /var/log/dpkg.log, which the manager reads, so it shows up in
# #config-files on Discord (rule 100601).
#
# Each run ends with one JSON status line for Wazuh -> Discord: the manager
# reads it like any agent's (localfile on /var/log/maint-status.jsonl),
# rules 100510-100512, #maintenance in the Wazuh category.

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# === ROOT CHECK ===
if [ "$(id -u)" -ne 0 ]; then
    echo "Must be run as root." >&2
    exit 1
fi

# === GLOBAL CONFIG ===
TODAY_DATE="$(date '+%Y-%m-%d')"

# Retention
# Logs and backups older than this number of days will be deleted
RETENTION_DAYS=30

# Paths: local, world-readable, so TrueNAS's truenas-script.sh can pull the
# logs as the unprivileged `fetcher` user (SFTP only).
LOG_DIR="/srv/logs"

# Lock file to prevent concurrent runs
LOCK_FILE="/var/run/autoupdate.lock"

# === LOCK ===
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "Another instance is already running. Exiting." >&2
    exit 1
fi

# === NIGHTLY STATUS (Wazuh -> Discord) ===
# One JSON line per run in /var/log/maint-status.jsonl. The Wazuh agent
# ships it (a single, non-dated file, so the agent keeps its read position
# across the reboot), rules 100510-100512 fire on it, and custom-discord
# posts it to the #maintenance channel of this host's Discord category.
# status: ok | degraded (a step failed, the run went on) | fail (the run
# stopped early, or the host is left in a bad state).
MAINT_ROLE="wazuh"
MAINT_STATUS_FILE="/var/log/maint-status.jsonl"
MAINT_STEP="start"
MAINT_ERRORS=()
MAINT_FATAL=""
MAINT_EMITTED=""
MAINT_LOGS=()        # this run's log files, set once their paths are known
MAINT_KV=()
MAINT_UPGRADABLE=()
MAINT_HELD_UPDATES=()

# maint_log_errors STATUS: the error-looking lines from the end of this
# run's logs (MAINT_LOGS), joined with " | ", max 6 lines / 600 characters,
# for the report's Details: apt/dpkg "E:"/"W:" lines, dpkg errors and
# anything saying error or failed. For a fail with no such line, the last 3
# log lines instead, so the report never says nothing about a real failure.
maint_log_errors() {
    local status="$1" f tail_lines="" picked
    for f in "${MAINT_LOGS[@]}"; do
        [ -r "$f" ] && tail_lines+="$(tail -n 60 "$f" 2>/dev/null)"$'\n'
    done
    [ -n "$tail_lines" ] || return 0
    tail_lines=$(printf '%s' "$tail_lines" | tr -d '\000-\010\013-\037' \
        | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' \
        | grep -v -E '^$|^(Get|Hit|Ign|Fetched|Reading|Building|Calculating)[: ]' || true)
    # Whole words only, so package names like fail2ban or liberror-perl in
    # apt's normal output don't count as errors.
    picked=$(grep -i -E '^(E|W): |^dpkg: |\[ERROR\]|\[✗\]|\berror\b|\bfailed\b' <<< "$tail_lines" | tail -n 6 || true)
    if [ -z "$picked" ] && [ "$status" = "fail" ]; then
        picked=$(tail -n 3 <<< "$tail_lines")
    fi
    picked=$(paste -sd'|' <<< "$picked" | sed 's/|/ | /g')
    printf '%s' "${picked:0:600}"
}

# maint_emit [key=value ...]: append the run's status line.
maint_emit() {
    local status="ok" sev="info" json kv key val detail
    (( ${#MAINT_ERRORS[@]} )) && status="degraded"
    [[ -n "$MAINT_FATAL" ]] && status="fail" && MAINT_ERRORS=("$MAINT_FATAL" "${MAINT_ERRORS[@]}")
    [[ "$status" != "ok" ]] && sev="warn"
    # Not ok: add the real error lines from the logs (the report's Details).
    if [[ "$status" != "ok" ]]; then
        detail=$(maint_log_errors "$status")
        [[ -n "$detail" ]] && set -- "$@" "fail_detail=$detail"
    fi
    # maint_sev, not status, is what the rules match: Wazuh reserves
    # "status" as a static field a rule can't match with <field>.
    json=$(printf '{"event_type":"host_maint","role":"%s","host":"%s","ts":"%s","status":"%s","maint_sev":"%s"' \
        "$MAINT_ROLE" "$(hostname)" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$status" "$sev")
    for kv in "errors=$(IFS=';'; echo "${MAINT_ERRORS[*]}")" "${MAINT_KV[@]}" "$@"; do
        key="${kv%%=*}"
        val="${kv#*=}"
        val="${val//\\/\\\\}"
        val="${val//\"/\\\"}"
        json+=$(printf ',"%s":"%s"' "$key" "$val")
    done
    printf '%s}\n' "$json" >> "$MAINT_STATUS_FILE"
    MAINT_EMITTED=1
}

# Any exit before the normal end still reports, as a fail.
maint_on_exit() {
    local rc=$?
    if [[ -z "$MAINT_EMITTED" ]]; then
        MAINT_FATAL="${MAINT_FATAL:-run stopped early (exit $rc) during: $MAINT_STEP}"
        maint_emit
    fi
}

# maint_kv_set KEY VALUE: set one key=value of the status line, replacing
# it if it's already there (the apt snapshot runs again after an
# apt-listbugs retry).
maint_kv_set() {
    local key="$1" val="$2" i
    for i in "${!MAINT_KV[@]}"; do
        if [[ "${MAINT_KV[$i]}" == "$key="* ]]; then
            MAINT_KV[i]="$key=$val"
            return
        fi
    done
    MAINT_KV+=("$key=$val")
}

# maint_apt_snapshot: right after apt-get update, record what is about to
# be upgraded (held packages left out, they're never upgraded here) and
# which held packages have a newer version waiting (the Wazuh packages,
# upgraded by hand with wazuh-home/UPGRADE.md).
maint_apt_snapshot() {
    local held p inst cand
    mapfile -t held < <(apt-mark showhold 2>/dev/null)
    mapfile -t MAINT_UPGRADABLE < <(apt list --upgradable 2>/dev/null | grep '/' | cut -d/ -f1 \
        | grep -vxF -f <(printf '%s\n' "${held[@]}") || true)
    MAINT_HELD_UPDATES=()
    for p in "${held[@]}"; do
        inst=$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null) || continue
        cand=$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/ {print $2}')
        if [[ -n "$cand" && "$cand" != "(none)" ]] && dpkg --compare-versions "$cand" gt "$inst"; then
            MAINT_HELD_UPDATES+=("$p → $cand")
        fi
    done
    maint_kv_set apt_count "${#MAINT_UPGRADABLE[@]}"
    maint_kv_set apt_upgraded "$(IFS=,; echo "${MAINT_UPGRADABLE[*]}")"
    maint_kv_set held_updates "$(IFS=,; echo "${MAINT_HELD_UPDATES[*]}")"
}

# listbugs_pins: the packages apt-listbugs has pinned (held back) because of
# an open critical/grave Debian bug, as "pkg (#NNN: title)" joined with ", ".
# Empty when there are none (or apt-listbugs isn't installed). apt-listbugs
# writes one block per package to /etc/apt/preferences.d/apt-listbugs and
# its daily timer removes the block once the bug is fixed. Same function as
# dmz-gw, the VPS and the Vault VM.
listbugs_pins() {
    local f=/etc/apt/preferences.d/apt-listbugs
    [[ -r "$f" ]] || return 0
    awk '
        /^Explanation: +#[0-9]+:/ { sub(/^Explanation: +/, ""); bug = (bug ? bug "; " : "") $0 }
        /^Package:/               { pkg = $2 }
        /^[[:space:]]*$/          { if (pkg) out = out (out ? ", " : "") pkg (bug ? " (" bug ")" : ""); pkg = ""; bug = "" }
        END                       { if (pkg) out = out (out ? ", " : "") pkg (bug ? " (" bug ")" : ""); printf "%s", out }
    ' "$f"
}

# apt_full_upgrade: apt-get full-upgrade, retried once when apt-listbugs is
# what stopped it. On an open critical/grave bug in a new version,
# apt-listbugs pins that package at the installed version and aborts the
# WHOLE run, so without a retry one buggy package would hold back every
# update, security fixes included. The pin only takes effect in a new apt
# session, so the retry upgrades everything else and leaves the buggy
# package where it is; the run reports degraded with the pinned package and
# its bug. Same logic as dmz-gw's apt_with_listbugs_retry. apt's output
# still goes to this run's log (stdout).
apt_full_upgrade() {
    local out rc
    out=$(mktemp)
    apt-get "${APT_CONF_OPTS[@]}" full-upgrade -y 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}
    if (( rc != 0 )) && grep -q 'apt-listbugs apt returned an error code' "$out"; then
        echo "[!] apt-listbugs stopped the full upgrade and pinned: $(listbugs_pins); retrying once without them"
        maint_apt_snapshot
        if apt-get "${APT_CONF_OPTS[@]}" full-upgrade -y; then
            MAINT_ERRORS+=("apt-listbugs held back $(listbugs_pins) (open critical bug), everything else upgraded")
        else
            MAINT_ERRORS+=("apt-get full-upgrade failed, also after apt-listbugs pinned $(listbugs_pins)")
        fi
    elif (( rc != 0 )); then
        MAINT_ERRORS+=("apt-get full-upgrade failed")
    fi
    rm -f "$out"
}

# Set after the lock, so a second copy that just exits doesn't report.
trap maint_on_exit EXIT

# === WAIT FOR APT/DPKG LOCK ===
APT_LOCK_TIMEOUT=300
MAINT_STEP="waiting for the apt/dpkg lock"
echo "Waiting for apt/dpkg lock (up to ${APT_LOCK_TIMEOUT}s)..." >&2
if ! apt-get -o DPkg::Lock::Timeout="$APT_LOCK_TIMEOUT" -s check > /dev/null 2>&1; then
    echo "Could not acquire apt/dpkg lock after ${APT_LOCK_TIMEOUT}s. Aborting." >&2
    MAINT_FATAL="apt/dpkg lock still held after ${APT_LOCK_TIMEOUT}s, nothing was updated"
    exit 1
fi

# === LOG LOCATION ===
# Local folders, world-readable (755 / 644), so fetcher can read them.
SYSTEM_LOG_DIR="${LOG_DIR}/system"
SYSTEM_LOG="${SYSTEM_LOG_DIR}/system-autoupdate-${TODAY_DATE}.log"

# Logs the report's Details are read from on a problem
MAINT_LOGS=("$SYSTEM_LOG")

umask 022
mkdir -p "$SYSTEM_LOG_DIR"
chmod 755 "$LOG_DIR" "$SYSTEM_LOG_DIR"

# ======================
# 1. SYSTEM UPDATE
# ======================
export DEBIAN_FRONTEND=noninteractive
# needrestart (if installed) restarts services still running old libraries
# right after each apt run, without asking.
export NEEDRESTART_MODE=a

# Keep locally edited config files (rsyslog / logrotate drop-ins, sshd, ...)
# instead of stopping at dpkg's keep-or-replace prompt, which fails the
# package when nobody can answer. The maintainer's new version is saved as
# <file>.dpkg-dist.
APT_CONF_OPTS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# Add spacing if appending to an existing log
if [ -s "$SYSTEM_LOG" ]; then
    echo -e "\n\n" >> "$SYSTEM_LOG"
fi

# From here on, stdout and stderr go to the log file
exec >> "$SYSTEM_LOG" 2>&1

echo -e "\n-----------------------------------------------------------"
echo "System Update started at: $(date)"
echo "-----------------------------------------------------------"

MAINT_STEP="system update"
echo -e "\n[->] Fixing broken packages..."
dpkg --configure -a || MAINT_ERRORS+=("dpkg --configure -a failed")

echo -e "\n[->] Updating package lists..."
if ! apt-get update -y; then
    echo "[✗] apt-get update failed. Aborting upgrades."
    MAINT_FATAL="apt-get update failed, nothing was upgraded"
    exit 1
fi
maint_apt_snapshot

# Upgrade openssh-server first, keeping existing config
echo -e "\n[->] Upgrading openssh-server (keeping config)..."
# UCF_FORCE_CONFFOLD=1: sshd_config is managed by ucf, not plain dpkg, so
# --force-confold alone doesn't cover it; this keeps the hardened copy.
UCF_FORCE_CONFFOLD=1 apt-get install --only-upgrade "${APT_CONF_OPTS[@]}" openssh-server -y \
    || MAINT_ERRORS+=("openssh-server upgrade failed")

# Held packages (the Wazuh stack) are listed as "kept back" and skipped;
# a newer version of them shows in the report (held_updates).
echo -e "\n[->] Full upgrade..."
apt_full_upgrade

# Packages apt-listbugs holds back (tonight or an earlier night), with the
# bug, so the report says why they aren't upgrading. Empty = none held.
LISTBUGS_PINS=$(listbugs_pins)
if [[ -n "$LISTBUGS_PINS" ]]; then
    MAINT_KV+=("listbugs_pins=$LISTBUGS_PINS")
fi

echo -e "\n[->] Cleaning up..."
apt-get autoremove --purge -y
apt-get clean

echo -e "\n[->] Cleaning old system logs..."
find "$SYSTEM_LOG_DIR" -type f -name "system-autoupdate-*.log" -mtime +$RETENTION_DAYS -delete

echo -e "\n-----------------------------------------------------------"
echo "System Update finished at: $(date)"
echo "-----------------------------------------------------------"

# ======================
# 2. GEOIP DATABASE
# ======================
# The dashboard's GeoLocation comes from the GeoLite2-City database the
# indexer ships in its ingest-geoip module, which it never refreshes, so IP
# ranges that changed country since the build show the old one.
# geoipupdate (/etc/GeoIP.conf) keeps MaxMind's current copy in
# /var/lib/GeoIP, where custom-discord also reads it (the wazuh user can't
# get into the indexer's folders). When that copy differs from the
# indexer's, it's copied over the indexer's file: after a new MaxMind
# release (about twice a week), or after a wazuh-indexer upgrade put the
# old bundled file back. It has to be that file: the indexer refuses to
# start if a database of the same name sits in
# /etc/wazuh-indexer/ingest-geoip/. The indexer only reads it at startup, so
# a changed file is loaded by the reboot below, or by an indexer restart
# when there's no reboot (step 3). Skipped (geoip=not set up) when
# geoipupdate isn't installed. See ../README.md, "GeoIP database".
GEOIP_SRC="/var/lib/GeoIP/GeoLite2-City.mmdb"
GEOIP_DB="/usr/share/wazuh-indexer/modules/ingest-geoip/GeoLite2-City.mmdb"
GEOIP_PREV="/root/GeoLite2-City.mmdb.prev"
GEOIP_STATUS="not set up"
GEOIP_CHANGED=""
if command -v geoipupdate > /dev/null 2>&1 && [ -f /etc/GeoIP.conf ]; then
    MAINT_STEP="GeoIP database refresh"
    echo -e "\n[->] Refreshing the GeoIP database..."
    GEOIP_STATUS="unchanged"
    if ! geoipupdate -v; then
        GEOIP_STATUS="update failed"
        MAINT_ERRORS+=("geoipupdate failed, the GeoIP database was not refreshed")
    fi
    # Even after a failed download, a current copy from an earlier night
    # still goes in if the indexer's file differs (e.g. after an upgrade).
    if [ -f "$GEOIP_SRC" ] && ! cmp -s "$GEOIP_SRC" "$GEOIP_DB"; then
        cp -p "$GEOIP_DB" "$GEOIP_PREV" 2>/dev/null
        # cp onto the existing file keeps the indexer's owner and mode.
        if cp "$GEOIP_SRC" "$GEOIP_DB"; then
            GEOIP_STATUS="updated"
            GEOIP_CHANGED=1
        else
            MAINT_ERRORS+=("could not copy the GeoIP database into the indexer")
        fi
    fi
fi

# ======================
# 3. CONDITIONAL REBOOT
# ======================
# stdout is already redirected to $SYSTEM_LOG, so a plain echo is enough.
# Do NOT pipe through `tee -a "$SYSTEM_LOG"` here: tee would write to the file
# once via its own fd and once via its stdout (also the file) = duplicate line.
# On Debian the flag file alone isn't enough, a kernel update doesn't always
# write it, so also ask needrestart whether the newest installed kernel is
# the running one (KSTA 2/3 = a newer one is installed).
REBOOT_REASON=""
if [ -f /var/run/reboot-required ]; then
    REBOOT_REASON="reboot-required flag"
elif command -v needrestart > /dev/null 2>&1; then
    KSTA=$(needrestart -b -k 2>/dev/null | awk -F': ' '/^NEEDRESTART-KSTA/ {print $2}')
    if [ "$KSTA" = "2" ] || [ "$KSTA" = "3" ]; then
        REBOOT_REASON="newer kernel installed"
    fi
fi

MAINT_STEP="reboot check"
if [ -n "$REBOOT_REASON" ]; then
    echo "[->] Reboot required ($REBOOT_REASON). Rebooting..."
    # Report first. This host IS the manager: give it time to read the
    # line, match the rule and run custom-discord before the reboot stops
    # Wazuh.
    [ -n "$GEOIP_CHANGED" ] && GEOIP_STATUS="updated, loaded by the reboot"
    maint_emit "reboot=rebooting ($REBOOT_REASON)" "geoip=$GEOIP_STATUS"
    sleep 15
    # Flush everything to disk before the reboot.
    sync
    reboot -h now
else
    echo "[->] No reboot required."
    # No reboot to load a new GeoIP database: restart the indexer. If it
    # won't start on the new file, put the previous one back and restart
    # again, so the dashboard isn't left down until morning.
    if [ -n "$GEOIP_CHANGED" ]; then
        MAINT_STEP="restarting wazuh-indexer for the new GeoIP database"
        echo "[->] Restarting wazuh-indexer to load the new GeoIP database..."
        if systemctl restart wazuh-indexer; then
            GEOIP_STATUS="updated, indexer restarted"
        else
            echo "[✗] wazuh-indexer failed to start, putting the previous GeoIP database back..."
            cp -p "$GEOIP_PREV" "$GEOIP_DB"
            if systemctl restart wazuh-indexer; then
                GEOIP_STATUS="rolled back"
                MAINT_ERRORS+=("wazuh-indexer failed to start on the new GeoIP database, the previous one was put back")
            else
                GEOIP_STATUS="indexer down"
                MAINT_FATAL="wazuh-indexer is DOWN after the GeoIP refresh, even with the previous database put back"
            fi
        fi
    fi
    maint_emit "reboot=not needed" "geoip=$GEOIP_STATUS"
fi
