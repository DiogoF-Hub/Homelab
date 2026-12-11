#!/bin/bash
#
# main.sh: nightly OS update for nids-home (Raspberry Pi 5, Suricata IDS
# sensor). Run by root's cron. apt update / full-upgrade / autoremove /
# clean, check the Pi's bootloader EEPROM, log locally to /srv/logs (TrueNAS
# pulls the logs over SFTP as `fetcher`, nids-home mounts nothing), and
# reboot only when the update needs it (a package wrote
# /var/run/reboot-required, or a newer kernel of the running flavor is
# installed).
#
# Same pattern as wazuh-home's and the Pi-hole VM's main.sh: same locks,
# same local log folder, same status line, so the nightly Discord report
# looks the same for every host.
#
# The Wazuh agent (wazuh-agent) is apt-held, so this never upgrades it; a
# newer version shows in the report (held_updates) and is upgraded by hand
# with wazuh-home/UPGRADE.md, manager first, then the agents.
#
# Every upgrade keeps locally edited config files (dpkg --force-confold)
# instead of stopping at dpkg's keep-or-replace prompt (suricata.yaml,
# sshd_config, ...). dpkg logs each kept file to /var/log/dpkg.log, which
# the agent ships, so it shows up in #config-files on Discord (rule 100601).
#
# The EEPROM is only checked, never flashed here: an available update is
# reported (eeprom=update available) and applied by hand with
# `sudo rpi-eeprom-update -a` and a reboot.
#
# Each run ends with one JSON status line for Wazuh -> Discord: the agent
# reads /var/log/maint-status.jsonl (localfile in
# wazuh-home/maintenance/host-maint.localfile.xml), rules 100510-100512,
# #maintenance in the NIDS category.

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
MAINT_ROLE="nids"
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
# which held packages have a newer version waiting (wazuh-agent, upgraded
# by hand with wazuh-home/UPGRADE.md).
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
# right after each apt run, without asking (suricata, sshd, ...).
export NEEDRESTART_MODE=a

# Keep locally edited config files (suricata.yaml, sshd_config, ...)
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

# A remote (WPK) agent upgrade from wazuh-home installs the package with
# dpkg, which drops the apt hold. Set it again before apt runs, so this host
# never installs a newer agent than the manager. Idempotent: does nothing
# when the hold is already there.
if dpkg -s wazuh-agent >/dev/null 2>&1 && [ -z "$(apt-mark showhold wazuh-agent)" ]; then
    if apt-mark hold wazuh-agent; then
        echo "[!] wazuh-agent was not held (reset by a WPK upgrade), held again"
    else
        MAINT_ERRORS+=("could not hold wazuh-agent")
    fi
fi

echo -e "\n[->] Updating package lists..."
if ! apt-get update -y; then
    echo "[✗] apt-get update failed. Aborting upgrades."
    MAINT_FATAL="apt-get update failed, nothing was upgraded"
    exit 1
fi
maint_apt_snapshot

# Upgrade openssh-server first, keeping existing config
echo -e "\n[->] Upgrading openssh-server (keeping config)..."
UCF_FORCE_CONFFOLD=1 apt-get install --only-upgrade "${APT_CONF_OPTS[@]}" openssh-server -y \
    || MAINT_ERRORS+=("openssh-server upgrade failed")

# Held packages (wazuh-agent) are listed as "kept back" and skipped;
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
# 2. PI BOOTLOADER EEPROM (check only)
# ======================
# rpi-eeprom-update without -a only reports. Its "BOOTLOADER:" line says
# "up to date" or "update available".
MAINT_STEP="EEPROM check"
EEPROM_STATUS="not checked"
if command -v rpi-eeprom-update > /dev/null 2>&1; then
    echo -e "\n[->] Checking Pi EEPROM firmware..."
    EEPROM_OUT=$(rpi-eeprom-update 2>&1)
    echo "$EEPROM_OUT"
    if grep -q "BOOTLOADER: up to date" <<< "$EEPROM_OUT"; then
        EEPROM_STATUS="up to date"
    elif grep -q "BOOTLOADER: update available" <<< "$EEPROM_OUT"; then
        EEPROM_STATUS="update available (sudo rpi-eeprom-update -a, then reboot)"
    else
        EEPROM_STATUS="unknown, see the log"
    fi
fi

# ======================
# 3. CONDITIONAL REBOOT
# ======================
# stdout is already redirected to $SYSTEM_LOG, so a plain echo is enough.
# Do NOT pipe through `tee -a "$SYSTEM_LOG"` here: tee would write to the file
# once via its own fd and once via its stdout (also the file) = duplicate line.
# On Debian the flag file alone isn't enough, a kernel update doesn't always
# write it, so also check whether a newer kernel is installed.
# Not with needrestart here: Raspberry Pi OS installs two kernel flavors
# side by side (rpi-2712 for the Pi 5, rpi-v8 for older Pis), and
# needrestart takes the "newest" of all of them, which sorts as rpi-v8, so
# it reported a newer kernel (KSTA 3) every night and the Pi rebooted for
# nothing. Instead: the newest installed kernel of the running flavor
# (the part after the "+" in uname -r, e.g. rpt-rpi-2712) must be the
# running one.
REBOOT_REASON=""
RUNNING_KERNEL="$(uname -r)"
KERNEL_FLAVOR="${RUNNING_KERNEL#*+}"
NEWEST_KERNEL=""
if [ "$KERNEL_FLAVOR" != "$RUNNING_KERNEL" ]; then
    # 1. Newest /boot/vmlinuz-<version>+<flavor>, by version
    NEWEST_KERNEL="$(find /boot -maxdepth 1 -name "vmlinuz-*+${KERNEL_FLAVOR}" -printf '%f\n' 2>/dev/null \
        | sed 's/^vmlinuz-//' | sort -V | tail -n 1)"
fi

if [ -f /var/run/reboot-required ]; then
    REBOOT_REASON="reboot-required flag"
elif [ -n "$NEWEST_KERNEL" ] && [ "$NEWEST_KERNEL" != "$RUNNING_KERNEL" ]; then
    REBOOT_REASON="newer kernel installed: $NEWEST_KERNEL"
fi
echo "[i] Kernel: running $RUNNING_KERNEL, newest installed of this flavor ${NEWEST_KERNEL:-unknown}"

MAINT_STEP="reboot check"
if [ -n "$REBOOT_REASON" ]; then
    echo "[->] Reboot required ($REBOOT_REASON). Rebooting..."
    # Report first, and give the Wazuh agent a few seconds to ship the
    # line before the reboot stops it.
    maint_emit "reboot=rebooting ($REBOOT_REASON)" "eeprom=$EEPROM_STATUS"
    sleep 10
    # Flush everything to disk before the reboot.
    sync
    reboot -h now
else
    echo "[->] No reboot required."
    maint_emit "reboot=not needed" "eeprom=$EEPROM_STATUS"
fi
