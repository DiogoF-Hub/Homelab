#!/usr/bin/env bash
#
# main.sh: nightly maintenance for the UniFi controller (unifi-home), a
# Debian 13 VM in VLAN 20 running UniFi OS Server (rootless Podman as the
# uosserver user, installed by Ubiquiti's installer). Reboots after every run
# that upgraded something. Run as root via cron.
#
# What it updates: Debian only (kernel, podman, slirp4netns, everything from
# apt). UniFi OS Server itself (the container image + /var/lib/uosserver/bin)
# and the UniFi Network application inside it are NOT apt packages: they
# update themselves from the UniFi UI (Control Plane > Updates, automatic
# updates on: UniFi OS 02:00, Network 03:00, device firmware 05:00, all
# clear of this run at 04:00 and of the Pi-hole's run, the VM's only DNS),
# applied by uosserver-updater.service. This script only reports their
# versions, and an "old -> new" line the night after one changed, so an
# automatic UniFi update shows up in Discord.
#
# Phases (all in this one file, same pattern as dmz-gw's main.sh):
#   - wait up to 5 min for the apt/dpkg lock
#   - UniFi pre-check: versions now vs. the last run (state file), service
#     running, web UI answering
#   - UniFi backups into /srv/backups/unifi (see "Backups" below)
#   - dpkg --configure -a, apt-get update
#   - openssh-server first, with UCF_FORCE_CONFFOLD=1, so a maintainer
#     postinst can't overwrite the hardened /etc/ssh/sshd_config
#   - apt-get upgrade + dist-upgrade (both retried once if apt-listbugs
#     stopped them, see apt_with_listbugs_retry; every upgrade keeps locally
#     edited config files, dpkg --force-confdef --force-confold, instead of
#     stopping at dpkg's keep-or-replace prompt; the new default lands as
#     <file>.dpkg-dist)
#   - apt-get autoremove --purge + apt-get clean
#   - 30-day log retention
#   - reboot if anything was upgraded (or the kernel/flag asks for it);
#     otherwise check that uosserver is still running and the web UI answers
#
# The container is NOT stopped for the system update. Rootless Podman has no
# daemon: an upgrade of podman, conmon or pasta leaves the running container
# alone. Wi-Fi doesn't depend on the controller either (adopted APs keep
# their config), so a controller that is down is reported as degraded, not
# as a fail.
#
# Reboot policy (stricter than the other hosts, decided 2026-12-01): reboot
# after every run that upgraded at least one package, and also when a package
# wrote /var/run/reboot-required or needrestart reports a newer kernel. Why:
# the container runs on whatever podman, conmon, crun and pasta were there
# when it started, and nothing restarts it after they're upgraded (rootless
# Podman has no daemon, needrestart doesn't see inside the container). A
# reboot always brings it back fresh, and costs nothing that matters: the
# APs keep working while the controller is down. Nights with nothing to
# install don't reboot. On a reboot, systemd stops uosserver.service first
# (uosserver-stop-order.conf, so the container stops cleanly) and starts it
# again at boot.
#
# Backup into /srv/backups/unifi (root:fetcher 750, files 640, the newest
# BACKUP_KEEP kept here; TrueNAS pulls it every night):
#   - unifi-os-backup-DATE.unifi: the full System Backup (UniFi OS + Network,
#     users, settings), the same file as Control Plane > Backups > Download.
#     Fetched from the local API (POST /api/auth/login, then GET
#     /api/backup/download) as the local Super Admin `svc-backup`, whose
#     login is in /root/unifi/backup.env (mode 600, never in the repo;
#     template: ./backup.env.example).
# A backup that fails or is missing makes the run degraded, so the report
# pings on Discord. (A copy of UniFi Network's own .unf autobackup was taken
# too until 2026-12-08: dropped, see unifi/README.md, Backups.)
#
# Logs land at /srv/logs/system/system-autoupdate-YYYY-MM-DD.log, 30-day
# retention. The directory is world-readable so the unprivileged `fetcher`
# user can pull the files over SFTP (truenas-script.sh).
#
# Each run ends with one JSON status line in /var/log/maint-status.jsonl,
# the same as the other hosts (role unifi). The Wazuh agent ships it
# (agent-localfile.xml) and custom-discord posts it to #maintenance in the
# UniFi Discord category (webhook key maintenance-unifi).
#
# Deploy to: /root/unifi/main.sh on unifi-home (mode 700, root).
# Cron entry: see ./root_crontab.txt.

set -euo pipefail

# ---- environment ---------------------------------------------------------

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C.UTF-8
export DEBIAN_FRONTEND=noninteractive
# needrestart restarts services still running old libraries after each
# apt run, without asking.
export NEEDRESTART_MODE=a

# Never stop at dpkg's "keep or replace this config file?" prompt. With no
# terminal the prompt fails the package mid-install and leaves dpkg half
# configured. confdef takes the maintainer's version only for files we never
# edited; confold keeps ours for the rest (sshd_config, fail2ban's
# jail.local, ...), and the maintainer's new version is saved next to it as
# <file>.dpkg-dist.
readonly APT_CONF_OPTS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# ---- paths / retention ---------------------------------------------------

TODAY="$(date '+%Y-%m-%d')"
readonly TODAY
readonly RETENTION_DAYS=30

readonly LOG_ROOT="/srv/logs"
readonly SYSTEM_LOG_DIR="${LOG_ROOT}/system"
readonly PHASE_LOG="${SYSTEM_LOG_DIR}/system-autoupdate-${TODAY}.log"

readonly LOCK_FILE="/var/run/unifi-auto-update.lock"

# UniFi OS Server, as the installer set it up.
readonly UOS_CONF="/var/lib/uosserver/server.conf"   # APP_VERSION=...
readonly UOS_UI_URL="https://127.0.0.1:11443/"
# Versions seen by the last run, to report an automatic UniFi update.
readonly STATE_DIR="/var/lib/unifi-maint"
readonly STATE_FILE="${STATE_DIR}/versions"

# Backups (see "Backups" at the top).
readonly BACKUP_ROOT="/srv/backups"
readonly BACKUP_DIR="${BACKUP_ROOT}/unifi"
readonly BACKUP_ENV="/root/unifi/backup.env"   # UOS_BACKUP_USER=, UOS_BACKUP_PASS=
readonly BACKUP_KEEP=7                          # copies kept here
readonly BACKUP_MIN_BYTES=10240                 # smaller = an error page, not a backup
# The local API, on loopback. -k in the curl calls only because the web UI
# certificate is for unifi-home / its IP, not 127.0.0.1.
readonly UOS_API="https://127.0.0.1:11443/api"

# ---- helpers -------------------------------------------------------------

log() {
    printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$PHASE_LOG"
}

fail() {
    log "FATAL: $*"
    MAINT_FATAL="$*"
    exit 1
}

# === NIGHTLY STATUS (Wazuh -> Discord) ===
# One JSON line per run in /var/log/maint-status.jsonl. The Wazuh agent
# ships it (a single, non-dated file, so the agent keeps its read position
# across the reboot), rules 100510-100512 fire on it, and custom-discord
# posts it to the #maintenance channel of this host's Discord category.
# status: ok | degraded (a step failed, the run went on) | fail (the run
# stopped early, or the host is left in a bad state).
MAINT_ROLE="unifi"
MAINT_STATUS_FILE="/var/log/maint-status.jsonl"
MAINT_STEP="start"
MAINT_ERRORS=()
MAINT_FATAL=""
MAINT_EMITTED=""
MAINT_LOGS=("$PHASE_LOG")   # this run's log, read for the report's Details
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
    # Not ok: add the real error lines from the log (the report's Details).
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

# Any exit before the normal end still reports, as a fail. Called from the
# EXIT trap below.
# shellcheck disable=SC2329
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
# Empty when there are none. apt-listbugs writes one block per package to
# /etc/apt/preferences.d/apt-listbugs and its daily timer removes the block
# once the bug is fixed. Same function as the Vault VM's lib.sh.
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

# apt_with_listbugs_retry ACTION: run `apt-get ACTION`, retrying once when
# apt-listbugs is what stopped it. On an open critical/grave bug in a new
# version, apt-listbugs pins that package at the installed version and
# aborts the WHOLE run (error code 10), so without a retry one buggy package
# would hold back every update, security fixes included. The pin only takes
# effect in a new apt session, so the retry upgrades everything else and
# leaves the buggy package where it is; the run reports degraded with the
# pinned package and its bug. Same logic as the Vault VM's system-update.sh.
apt_with_listbugs_retry() {
    local action="$1" mark
    MAINT_STEP="apt-get $action"
    log "apt-get $action"
    mark=$(wc -l < "$PHASE_LOG")
    apt-get "${APT_CONF_OPTS[@]}" "$action" -y >> "$PHASE_LOG" 2>&1 && return 0
    # process substitution, not a pipe: with pipefail, grep -q quitting early
    # can SIGPIPE tail and turn a match into "false"
    if grep -q 'apt-listbugs apt returned an error code' < <(tail -n +"$((mark + 1))" "$PHASE_LOG"); then
        log "WARN: apt-listbugs stopped apt-get $action and pinned: $(listbugs_pins); retrying once without them"
        maint_apt_snapshot
        if apt-get "${APT_CONF_OPTS[@]}" "$action" -y >> "$PHASE_LOG" 2>&1; then
            MAINT_ERRORS+=("apt-listbugs held back $(listbugs_pins) (open critical bug), everything else upgraded")
            return 0
        fi
        fail "apt-get $action failed, also after apt-listbugs pinned $(listbugs_pins)"
    fi
    fail "apt-get $action failed"
}

# uos_version: the installed UniFi OS Server version (APP_VERSION in the
# installer's server.conf, rewritten by every UniFi OS update). Empty when
# unreadable.
uos_version() {
    awk -F= '$1 == "APP_VERSION" {print $2; exit}' "$UOS_CONF" 2>/dev/null || true
}

# network_version: the UniFi Network application's version, best effort.
# `uosserver status` prints the container's unifi.service status, whose
# Status line is JSON starting with "version":"x.y.z". Empty when the
# container is down or the output changed.
network_version() {
    timeout 60 uosserver status 2>/dev/null \
        | grep -o -m 1 '"version":"[^"]*"' | head -n 1 | cut -d'"' -f4 || true
}

# ui_code: the HTTP status of the local web UI (000 = no answer in 15 s).
ui_code() {
    curl -sk -o /dev/null -w '%{http_code}' --max-time 15 "$UOS_UI_URL" 2>/dev/null || true
}

# unifi_check WHEN: uosserver.service running and the web UI answering
# (200 or a redirect). A problem goes into MAINT_ERRORS (degraded) and
# UNIFI_STATUS, the report's Controller field.
UNIFI_STATUS=""
unifi_check() {
    local when="$1" code
    if ! systemctl is-active --quiet uosserver; then
        log "ERROR: uosserver.service is not running ($when)"
        MAINT_ERRORS+=("uosserver.service is not running ($when)")
        UNIFI_STATUS="DOWN: service not running"
        return
    fi
    code=$(ui_code)
    case "$code" in
        200|30[0-9])
            UNIFI_STATUS="running, UI answers ($code)"
            log "UniFi OS Server running, web UI answers ($code)" ;;
        *)
            log "ERROR: web UI does not answer ($when, HTTP ${code:-none})"
            MAINT_ERRORS+=("UniFi web UI does not answer ($when, HTTP ${code:-none})")
            UNIFI_STATUS="service running, UI not answering (HTTP ${code:-none})" ;;
    esac
}

# env_value KEY: the value of KEY=value in BACKUP_ENV, everything after the
# first "=" (a password may contain "="), without a pair of surrounding
# quotes. The file is read, never sourced. Empty when missing.
env_value() {
    local key="$1" value
    value=$(awk -v k="$key" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$BACKUP_ENV")
    value="${value%$'\r'}"
    if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
        value="${value:1:${#value}-2}"
    fi
    printf '%s' "$value"
}

# backup_dirs: /srv/backups/unifi readable by root and the fetcher group only
# (TrueNAS pulls as fetcher). Without that group, root only, and the run says
# TrueNAS can't read them.
BACKUP_GROUP="fetcher"
backup_dirs() {
    if ! getent group fetcher >/dev/null; then
        BACKUP_GROUP="root"
        MAINT_ERRORS+=("group fetcher missing: TrueNAS can't read $BACKUP_DIR")
    fi
    mkdir -p "$BACKUP_DIR"
    chown root:root "$BACKUP_ROOT"
    chmod 755 "$BACKUP_ROOT"
    chown root:"$BACKUP_GROUP" "$BACKUP_DIR"
    chmod 750 "$BACKUP_DIR"
}

# backup_system: download the full System Backup (.unifi) through the local
# API as svc-backup. The password only goes through a pipe (printf is a bash
# builtin), never on a command line; the session cookie lives in a temporary
# folder only root can read, removed at the end (and by the EXIT trap).
BACKUP_SYS=""
UOS_TMP=""
backup_system() {
    local user pass json code csrf size body out
    out="${BACKUP_DIR}/unifi-os-backup-${TODAY}.unifi"

    # 1. The login
    if [[ ! -r "$BACKUP_ENV" ]]; then
        log "ERROR: $BACKUP_ENV not found, no System Backup"
        MAINT_ERRORS+=("System Backup skipped: $BACKUP_ENV not found (unifi/README.md, Backups)")
        BACKUP_SYS="FAILED: no $BACKUP_ENV"
        return
    fi
    chmod 600 "$BACKUP_ENV"
    user=$(env_value UOS_BACKUP_USER)
    pass=$(env_value UOS_BACKUP_PASS)
    if [[ -z "$user" || -z "$pass" ]]; then
        log "ERROR: UOS_BACKUP_USER or UOS_BACKUP_PASS empty in $BACKUP_ENV"
        MAINT_ERRORS+=("System Backup skipped: UOS_BACKUP_USER or UOS_BACKUP_PASS empty in $BACKUP_ENV")
        BACKUP_SYS="FAILED: login details missing"
        return
    fi
    # JSON-escape backslashes and double quotes
    user="${user//\\/\\\\}"; user="${user//\"/\\\"}"
    pass="${pass//\\/\\\\}"; pass="${pass//\"/\\\"}"
    json=$(printf '{"username":"%s","password":"%s"}' "$user" "$pass")
    pass=""

    # 2. Log in: the session cookie goes to the cookie file, the CSRF token
    #    comes back in the X-Csrf-Token response header
    UOS_TMP=$(mktemp -d /root/.uos-backup.XXXXXX)
    code=$(printf '%s' "$json" | curl -sk --max-time 30 \
        -c "$UOS_TMP/cookies" -D "$UOS_TMP/headers" \
        -H 'Content-Type: application/json' --data-binary @- \
        -o /dev/null -w '%{http_code}' "${UOS_API}/auth/login" 2>/dev/null || true)
    json=""
    if [[ "$code" != "200" ]]; then
        log "ERROR: System Backup login as $(env_value UOS_BACKUP_USER) failed (HTTP ${code:-none})"
        MAINT_ERRORS+=("System Backup failed: login failed (HTTP ${code:-none}, 000 = no answer), check $BACKUP_ENV and the svc-backup account")
        BACKUP_SYS="FAILED: login (HTTP ${code:-none})"
        rm -rf "$UOS_TMP"; UOS_TMP=""
        return
    fi
    csrf=$(awk 'tolower($1) == "x-csrf-token:" {print $2}' "$UOS_TMP/headers" | tr -d '\r' | tail -n 1)

    # 3. Download (about 2 s for 70 kB), then log out again
    code=$(curl -sk --max-time 300 -b "$UOS_TMP/cookies" -H "x-csrf-token: $csrf" \
        -o "$UOS_TMP/backup" -w '%{http_code}' "${UOS_API}/backup/download" 2>/dev/null || true)
    curl -sk --max-time 15 -X POST -b "$UOS_TMP/cookies" -H "x-csrf-token: $csrf" \
        -o /dev/null "${UOS_API}/auth/logout" 2>/dev/null || true
    size=$(stat -c %s "$UOS_TMP/backup" 2>/dev/null || echo 0)

    # 4. Check it's a backup: HTTP 200, big enough, not a JSON error message
    #    (a missing right gives 403 {"code":"ACTION_FORBIDDEN",...})
    if [[ "$code" != "200" ]] || (( size < BACKUP_MIN_BYTES )) || [[ "$(head -c 1 "$UOS_TMP/backup" 2>/dev/null)" == "{" ]]; then
        body=$(head -c 200 "$UOS_TMP/backup" 2>/dev/null | tr -d '\000-\037' || true)
        log "ERROR: System Backup download failed (HTTP ${code:-none}, ${size} bytes) ${body}"
        MAINT_ERRORS+=("System Backup failed: HTTP ${code:-none}, ${size} bytes ${body}")
        BACKUP_SYS="FAILED: download (HTTP ${code:-none})"
        rm -rf "$UOS_TMP"; UOS_TMP=""
        return
    fi

    # 5. Keep it, readable by fetcher
    install -m 640 -o root -g "$BACKUP_GROUP" "$UOS_TMP/backup" "$out"
    rm -rf "$UOS_TMP"; UOS_TMP=""
    log "System Backup saved: $out ($(( size / 1024 )) kB)"
    BACKUP_SYS="ok, $(( size / 1024 )) kB"
}

# backup_prune: keep the newest BACKUP_KEEP (the date in the name sorts
# them).
backup_prune() {
    local f
    find "$BACKUP_DIR" -maxdepth 1 -name 'unifi-os-backup-*.unifi' -printf '%f\n' | sort -r \
        | tail -n +"$(( BACKUP_KEEP + 1 ))" \
        | while read -r f; do
            rm -f "${BACKUP_DIR:?}/$f"
            log "old backup removed: $f"
        done
}

# ---- preflight -----------------------------------------------------------

[[ $EUID -eq 0 ]] || { echo "main.sh must run as root" >&2; exit 1; }

command -v flock         >/dev/null 2>&1 || fail "flock not found (apt install util-linux)"
command -v apt-get       >/dev/null 2>&1 || fail "apt-get not found"
command -v dpkg          >/dev/null 2>&1 || fail "dpkg not found"
command -v curl          >/dev/null 2>&1 || fail "curl not found (apt install curl)"
command -v uosserver     >/dev/null 2>&1 || MAINT_ERRORS+=("uosserver command not found, UniFi versions not read")

# World-readable logs, so fetcher can pull them.
umask 022
mkdir -p "$SYSTEM_LOG_DIR"
chmod 755 "$LOG_ROOT" "$SYSTEM_LOG_DIR"

mkdir -p "$STATE_DIR"

# ---- single-instance lock ------------------------------------------------

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "[$(date '+%H:%M:%S')] another auto-update run is already in progress, exiting" >&2
    exit 1
fi
# maint_on_exit first: it reads the exit code. Set after the lock, so a
# second copy that just exits doesn't report.
trap 'maint_on_exit; rm -f "$LOCK_FILE"; [[ -z "$UOS_TMP" ]] || rm -rf "$UOS_TMP"' EXIT

# ---- wait for the apt/dpkg lock -----------------------------------------
# apt's daily timers may hold it when cron starts us. Wait for it instead
# of failing on the first apt call.

readonly APT_LOCK_TIMEOUT=300
MAINT_STEP="waiting for the apt/dpkg lock"
log "waiting for the apt/dpkg lock (up to ${APT_LOCK_TIMEOUT}s)"
if ! apt-get -o DPkg::Lock::Timeout="$APT_LOCK_TIMEOUT" -s check > /dev/null 2>&1; then
    fail "apt/dpkg lock still held after ${APT_LOCK_TIMEOUT}s, nothing was updated"
fi

# ---- header --------------------------------------------------------------

{
    echo
    echo "================================================"
    echo "unifi-home auto-update started at: $(date)"
    echo "Host: $(hostname)   PID: $$"
    echo "================================================"
} >> "$PHASE_LOG"

log "auto-update starting"

# ---- UniFi pre-check -----------------------------------------------------
# Versions now, compared with the last run: a change means an automatic
# update from the UniFi UI happened since (reported as old -> new, with an
# @ on Discord). A version that can't be read tonight (container down)
# keeps its last known value in the state file.

MAINT_STEP="UniFi pre-check"
UOS_VER=$(uos_version)
NET_VER=$(network_version)
log "UniFi OS Server ${UOS_VER:-unknown}, UniFi Network ${NET_VER:-unknown}"
PREV_UOS=""
PREV_NET=""
if [[ -r "$STATE_FILE" ]]; then
    PREV_UOS=$(awk -F= '$1 == "uos" {print $2}' "$STATE_FILE")
    PREV_NET=$(awk -F= '$1 == "network" {print $2}' "$STATE_FILE")
fi
if [[ -n "$PREV_UOS" && -n "$UOS_VER" && "$PREV_UOS" != "$UOS_VER" ]]; then
    log "UniFi OS Server updated since the last run: $PREV_UOS -> $UOS_VER"
    MAINT_KV+=("uos_updated=$PREV_UOS → $UOS_VER")
fi
if [[ -n "$PREV_NET" && -n "$NET_VER" && "$PREV_NET" != "$NET_VER" ]]; then
    log "UniFi Network updated since the last run: $PREV_NET -> $NET_VER"
    MAINT_KV+=("network_updated=$PREV_NET → $NET_VER")
fi
# Keep the last known value of a version that couldn't be read tonight.
printf 'uos=%s\nnetwork=%s\n' "${UOS_VER:-$PREV_UOS}" "${NET_VER:-$PREV_NET}" > "$STATE_FILE"
MAINT_KV+=("uos_version=${UOS_VER:-unknown}" "network_version=${NET_VER:-unknown}")
unifi_check "before the update"

# ---- UniFi backup --------------------------------------------------------
# Before anything is upgraded or rebooted.

MAINT_STEP="UniFi backup"
backup_dirs
backup_system
backup_prune
MAINT_KV+=("backup=System Backup: ${BACKUP_SYS:-not run}")

# ---- dpkg state sanity ---------------------------------------------------

MAINT_STEP="system update"
log "fixing any pending dpkg state (dpkg --configure -a)"
dpkg --configure -a >> "$PHASE_LOG" 2>&1 \
    || fail "dpkg --configure -a failed"

# A remote (WPK) agent upgrade from wazuh-home installs the package with
# dpkg, which drops the apt hold. Set it again before apt runs, so this host
# never installs a newer agent than the manager. Idempotent: does nothing
# when the hold is already there.
if dpkg -s wazuh-agent >/dev/null 2>&1 && [ -z "$(apt-mark showhold wazuh-agent)" ]; then
    if apt-mark hold wazuh-agent >> "$PHASE_LOG" 2>&1; then
        log "wazuh-agent was not held (reset by a WPK upgrade), held again"
    else
        log "WARN: could not hold wazuh-agent"
        MAINT_ERRORS+=("could not hold wazuh-agent")
    fi
fi

# ---- apt update ----------------------------------------------------------

log "apt-get update"
apt-get update -y >> "$PHASE_LOG" 2>&1 \
    || fail "apt-get update failed, nothing was upgraded"
maint_apt_snapshot

# ---- openssh-server special case (DO THIS FIRST) -------------------------
# Keep the hardened /etc/ssh/sshd_config across openssh-server upgrades.
# UCF_FORCE_CONFFOLD=1: if the maintainer's new default conflicts with our
# local hardened config, KEEP the local copy.

log "upgrading openssh-server (keeping existing config)"
UCF_FORCE_CONFFOLD=1 apt-get "${APT_CONF_OPTS[@]}" install --only-upgrade openssh-server -y \
    >> "$PHASE_LOG" 2>&1 \
    || { log "WARN: openssh-server upgrade had issues, review log"; MAINT_ERRORS+=("openssh-server upgrade failed"); }

# ---- main upgrades -------------------------------------------------------

apt_with_listbugs_retry upgrade
apt_with_listbugs_retry dist-upgrade

# Packages apt-listbugs holds back (tonight or an earlier night), with the
# bug, so the report says why they aren't upgrading. Empty = none held.
LISTBUGS_PINS=$(listbugs_pins)
if [[ -n "$LISTBUGS_PINS" ]]; then
    MAINT_KV+=("listbugs_pins=$LISTBUGS_PINS")
fi

# ---- cleanup -------------------------------------------------------------

log "apt autoremove + clean"
apt-get autoremove --purge -y >> "$PHASE_LOG" 2>&1 || true
apt-get clean                 >> "$PHASE_LOG" 2>&1 || true

# ---- log retention -------------------------------------------------------

log "applying retention (${RETENTION_DAYS} days)"
find "$SYSTEM_LOG_DIR" -name "system-autoupdate-*.log" -mtime +"$RETENTION_DAYS" -print -delete \
    >> "$PHASE_LOG" 2>&1 || true

# ---- reboot ----------------------------------------------------------------
# A package flagged it (/var/run/reboot-required), needrestart sees that the
# newest installed kernel isn't the running one (KSTA 2/3), or anything was
# upgraded at all (see "Reboot policy" at the top).

REBOOT_REASON=""
if [[ -f /var/run/reboot-required ]]; then
    REBOOT_REASON="reboot-required flag"
elif command -v needrestart >/dev/null 2>&1; then
    KSTA=$(needrestart -b -k 2>/dev/null | awk -F': ' '/^NEEDRESTART-KSTA/ {print $2}' || true)
    if [[ "$KSTA" == "2" || "$KSTA" == "3" ]]; then
        REBOOT_REASON="newer kernel installed"
    fi
fi
if [[ -z "$REBOOT_REASON" && ${#MAINT_UPGRADABLE[@]} -gt 0 ]]; then
    REBOOT_REASON="${#MAINT_UPGRADABLE[@]} package(s) upgraded"
fi

MAINT_STEP="reboot check"
if [[ -n "$REBOOT_REASON" ]]; then
    log "all phases done, REBOOT ($REBOOT_REASON) being issued in 10 seconds"
    {
        echo "================================================"
        echo "unifi-home auto-update finished at: $(date)"
        echo "STATUS: OK (rebooting: $REBOOT_REASON)"
        echo "================================================"
    } >> "$PHASE_LOG"
    # Report before the reboot; the 10 s give the Wazuh agent time to ship
    # the line before it gets stopped. uosserver.service brings the
    # container back at boot.
    maint_emit "reboot=rebooting ($REBOOT_REASON)" "unifi=${UNIFI_STATUS:-unknown}, back at boot (uosserver.service)"
    sync
    sleep 10
    exec /sbin/reboot -h now
fi

# ---- no reboot: check the controller again --------------------------------
# needrestart may have restarted uosserver.service after an apt run (a
# library it uses was updated); give the container time to come back.

MAINT_STEP="UniFi post-check"
if ! systemctl is-active --quiet uosserver || [[ ! "$(ui_code)" =~ ^(200|30[0-9])$ ]]; then
    log "controller not answering yet, waiting 90 s before the post-check"
    sleep 90
fi
UNIFI_STATUS=""
unifi_check "after the update"

log "all phases done, no reboot needed"
{
    echo "================================================"
    echo "unifi-home auto-update finished at: $(date)"
    echo "STATUS: ${MAINT_FATAL:+FAIL ($MAINT_FATAL)}${MAINT_FATAL:-OK (no reboot needed)}"
    echo "================================================"
} >> "$PHASE_LOG"
maint_emit "reboot=not needed" "unifi=$UNIFI_STATUS"
[[ -z "$MAINT_FATAL" ]] || exit 1
exit 0
