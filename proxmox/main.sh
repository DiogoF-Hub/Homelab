#!/bin/bash
#
# main.sh: nightly update CHECK for pve-home (the Proxmox host). Run by
# root's cron. It never upgrades anything: the hypervisor is updated by
# hand through the GUI (pve-home > Updates > Refresh, then Upgrade). This
# only refreshes the package lists, lists what is waiting, and says whether
# a newer kernel is installed than the one running (an upgrade done but not
# rebooted yet). Logs locally to /srv/logs (TrueNAS pulls them over SFTP as
# `fetcher`, pve-home mounts nothing).
#
# Same pattern as the other hosts' main.sh: same locks, same local log
# folder, same status line, so the nightly Discord report looks the same. The line
# carries mode=check, so the report shows "updates waiting" instead of
# "upgraded". pve-home's Wazuh agent ships it to Discord (#maintenance in
# the Proxmox category). Held packages (wazuh-agent) are not counted as
# waiting: the GUI upgrade skips them, so they're reported as held_updates.

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# === ROOT CHECK ===
if [ "$(id -u)" -ne 0 ]; then
    echo "Must be run as root." >&2
    exit 1
fi

# === GLOBAL CONFIG ===
TODAY_DATE="$(date '+%Y-%m-%d')"

# Retention
# Logs older than this number of days will be deleted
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
# One JSON line per run in /var/log/maint-status.jsonl, the same as the
# other hosts. rules 100510-100512 fire on it when the Wazuh agent ships it.
# status: ok | degraded (a step failed, the run went on) | fail (the run
# stopped early). Updates waiting are not a problem by themselves, so they
# don't make the run degraded.
MAINT_ROLE="pve"
MAINT_STATUS_FILE="/var/log/maint-status.jsonl"
MAINT_STEP="start"
MAINT_ERRORS=()
MAINT_FATAL=""
MAINT_EMITTED=""
MAINT_LOGS=()        # this run's log files, set once their paths are known
MAINT_KV=("mode=check")
MAINT_PENDING=()
MAINT_PENDING_DETAIL=()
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

# Set after the lock, so a second copy that just exits doesn't report.
trap maint_on_exit EXIT

# === WAIT FOR APT/DPKG LOCK ===
# The GUI's Upgrade button also takes this lock; don't run alongside it.
APT_LOCK_TIMEOUT=300
MAINT_STEP="waiting for the apt/dpkg lock"
echo "Waiting for apt/dpkg lock (up to ${APT_LOCK_TIMEOUT}s)..." >&2
if ! apt-get -o DPkg::Lock::Timeout="$APT_LOCK_TIMEOUT" -s check > /dev/null 2>&1; then
    echo "Could not acquire apt/dpkg lock after ${APT_LOCK_TIMEOUT}s. Aborting." >&2
    MAINT_FATAL="apt/dpkg lock still held after ${APT_LOCK_TIMEOUT}s, nothing was checked"
    exit 1
fi

# === LOG LOCATION ===
# Local folders, world-readable (755 / 644), so fetcher can read them.
SYSTEM_LOG_DIR="${LOG_DIR}/system"
SYSTEM_LOG="${SYSTEM_LOG_DIR}/pve-apt-check-${TODAY_DATE}.log"

# Logs the report's Details are read from on a problem
MAINT_LOGS=("$SYSTEM_LOG")

umask 022
mkdir -p "$SYSTEM_LOG_DIR"
chmod 755 "$LOG_DIR" "$SYSTEM_LOG_DIR"

# Add spacing if appending to an existing log
if [ -s "$SYSTEM_LOG" ]; then
    echo -e "\n\n" >> "$SYSTEM_LOG"
fi

# From here on, stdout and stderr go to the log file
exec >> "$SYSTEM_LOG" 2>&1

echo "-----------------------------------------------------------"
echo "APT update check started at: $(date)"
echo "-----------------------------------------------------------"

# ======================
# 1. VERSIONS
# ======================
echo -e "\n[INFO] Proxmox version:"
pveversion

# ======================
# 2. PACKAGE LISTS AND WHAT IS WAITING
# ======================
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

MAINT_STEP="apt-get update"
echo -e "\n[->] Updating APT package lists..."
if apt-get update; then
    # The full list, held packages included, goes to the log.
    echo -e "\n[->] Packages that can be upgraded:"
    apt list --upgradable 2>/dev/null | grep '/'

    # 1. Held packages (wazuh-agent) are left out of the waiting list: the
    #    GUI upgrade skips them too, so listing them as "waiting" would be
    #    wrong. They go into held_updates instead, like on the other hosts,
    #    and the report shows them under "Held packages with an update".
    #    HELD_LIST is the held names, space-separated, for awk below.
    mapfile -t HELD < <(apt-mark showhold 2>/dev/null)
    HELD_LIST="${HELD[*]}"

    # 2. Name and installed -> new version of each waiting package.
    #    An apt line looks like:
    #    krb5-locales/stable-security 1.21.3-5+deb13u2 all [upgradable from: 1.21.3-5+deb13u1]
    #    and becomes: krb5-locales 1.21.3-5+deb13u1 -> 1.21.3-5+deb13u2
    #    A package whose name is in HELD_LIST (exact match) is skipped.
    mapfile -t MAINT_PENDING_DETAIL < <(apt list --upgradable 2>/dev/null | awk -v held="$HELD_LIST" '
        BEGIN {
            n = split(held, list, " ")
            for (i = 1; i <= n; i++) is_held[list[i]] = 1
        }
        /\// {
            split($1, name, "/")
            if (name[1] in is_held) next
            installed = $NF
            sub(/\]$/, "", installed)
            print name[1] " " installed " -> " $2
        }' || true)

    # 3. Names only, for the report: the first word of each line above.
    MAINT_PENDING=()
    for line in "${MAINT_PENDING_DETAIL[@]}"; do
        MAINT_PENDING+=("${line%% *}")
    done

    # 4. Held packages with a newer version waiting, e.g. "wazuh-agent → 4.14.12-1"
    #    (the cue for wazuh-home/UPGRADE.md).
    for p in "${HELD[@]}"; do
        inst=$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null) || continue
        cand=$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/ {print $2}')
        if [[ -n "$cand" && "$cand" != "(none)" ]] && dpkg --compare-versions "$cand" gt "$inst"; then
            MAINT_HELD_UPDATES+=("$p → $cand")
        fi
    done
    if (( ${#MAINT_HELD_UPDATES[@]} )); then
        echo -e "\n[INFO] Held packages with an update: ${MAINT_HELD_UPDATES[*]}"
    fi

    MAINT_KV+=("apt_count=${#MAINT_PENDING[@]}"
               "apt_pending=$(IFS=,; echo "${MAINT_PENDING[*]}")"
               "apt_pending_detail=$(IFS=';'; echo "${MAINT_PENDING_DETAIL[*]}")"
               "held_updates=$(IFS=,; echo "${MAINT_HELD_UPDATES[*]}")")
else
    echo "[✗] apt-get update failed, the list of waiting updates is unknown."
    MAINT_ERRORS+=("apt-get update failed, could not check for updates")
fi

# ======================
# 3. KERNEL: upgraded but not rebooted yet?
# ======================
# Proxmox kernels are /boot/vmlinuz-<version>-pve. If the newest one isn't
# the running one, an upgrade installed a kernel and the host still needs a
# reboot to use it.
MAINT_STEP="kernel check"
RUNNING_KERNEL="$(uname -r)"
NEWEST_KERNEL=$(find /boot -maxdepth 1 -name 'vmlinuz-*-pve' -printf '%f\n' 2>/dev/null \
    | sed 's/^vmlinuz-//' | sort -V | tail -n 1)
if [ -n "$NEWEST_KERNEL" ] && [ "$NEWEST_KERNEL" != "$RUNNING_KERNEL" ]; then
    REBOOT_STATUS="needed: running $RUNNING_KERNEL, installed $NEWEST_KERNEL"
else
    REBOOT_STATUS="not needed (running $RUNNING_KERNEL)"
fi
echo -e "\n[INFO] Reboot: $REBOOT_STATUS"

# ======================
# 4. RETENTION
# ======================
# Also clears the old system-autoupdate-*.log files from before this host
# switched to check-only.
echo -e "\n[->] Cleaning logs older than $RETENTION_DAYS days..."
find "$SYSTEM_LOG_DIR" -type f \( -name "pve-apt-check-*.log" -o -name "system-autoupdate-*.log" \) \
    -mtime +$RETENTION_DAYS -delete

echo -e "\n-----------------------------------------------------------"
echo "APT update check finished at: $(date)"
echo "-----------------------------------------------------------"

MAINT_STEP="report"
maint_emit "reboot=$REBOOT_STATUS"
