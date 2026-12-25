#!/usr/bin/env bash
#
# main.sh: nightly system update for the edge VPS, rebooting only
# when the update needs it. Run as root via cron.
#
# Phases (all in this one file; the VPS has no containers / no vault
# data to coordinate, so the multi-phase orchestrator pattern from the
# Vault VM doesn't earn its keep here):
#   - wait up to 5 min for the apt/dpkg lock (unattended-upgrades, enabled
#     below, may be running when cron starts us)
#   - dpkg --configure -a       (clear any half-finished package state)
#   - apt-get update
#   - upgrade openssh-server with UCF_FORCE_CONFFOLD=1 so a maintainer
#     postinst can't overwrite the hardened /etc/ssh/sshd_config and
#     lock us out of the VPS. Deliberately done BEFORE the
#     unattended-upgrades setup below, because `systemctl enable --now
#     apt-daily-upgrade.timer` can trigger an immediate catch-up run
#     via Persistent=true if the timer missed its last scheduled fire;
#     doing the explicit openssh-server upgrade first guarantees our
#     UCF_FORCE_CONFFOLD=1 covers that package no matter what.
#   - ensure unattended-upgrades is installed + enabled
#   - apt-get upgrade
#   - apt-get dist-upgrade (both retried once if apt-listbugs stopped them,
#     see apt_with_listbugs_retry; held-back packages are reported)
#     (every upgrade keeps locally edited config files, dpkg
#     --force-confdef --force-confold, instead of stopping at dpkg's
#     keep-or-replace prompt; the new default lands as <file>.dpkg-dist)
#   - apt-get autoremove --purge + apt-get clean
#   - nginx check: old -> new version in the report when it was updated
#     (Discord @s on it), and a problem when nginx isn't running or
#     its config test fails at the end of the run
#   - DNS check: a problem when the encrypted DNS (dnscrypt-proxy) doesn't
#     answer, the VPS is then on the unencrypted backup
#   - 30-day log retention
#   - reboot only if needed: a package wrote /var/run/reboot-required,
#     or needrestart reports a newer kernel than the running one
#
# Reboot policy (same as the Pi-hole VM and wazuh-home): the VPS is the
# public edge, so every reboot takes the vault offline for a minute; it
# only reboots when the update needs it. The flag file alone isn't
# enough on Debian (a kernel update doesn't reliably write it), hence the
# needrestart kernel check. needrestart (NEEDRESTART_MODE=a) also
# restarts services still running old libraries right after each apt run
# (openssl updated -> nginx, fail2ban, crowdsec-firewall-bouncer, sshd),
# which is what makes skipping the reboot safe. Install it once:
# apt install needrestart. Without it, only the flag file counts.
#
# Logs land at /srv/logs/system/system-autoupdate-YYYY-MM-DD.log,
# 30-day retention. The log directory is world-readable so the
# unprivileged `fetcher` user can SCP the files (see vps/README.md
# section "Automated maintenance + log fetcher").
#
# Each run ends with one JSON status line in /var/log/maint-status.jsonl,
# the same as the Pi-hole VM and wazuh-home. It reaches Discord (#maintenance
# in the VPS category) once the VPS has a Wazuh agent; until then it's only
# written locally.
#
# Deploy to: /root/vps/main.sh on the VPS (mode 700, root).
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
# edited; confold keeps ours for the rest (nginx streams.d, fail2ban
# jail.local, the bouncer yaml, ...), and the maintainer's new version is
# saved next to it as <file>.dpkg-dist.
readonly APT_CONF_OPTS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# ---- paths / retention ---------------------------------------------------

readonly TODAY="$(date '+%Y-%m-%d')"
readonly RETENTION_DAYS=30

readonly LOG_ROOT="/srv/logs"
readonly SYSTEM_LOG_DIR="${LOG_ROOT}/system"
readonly PHASE_LOG="${SYSTEM_LOG_DIR}/system-autoupdate-${TODAY}.log"

readonly LOCK_FILE="/var/run/vps-auto-update.lock"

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
MAINT_ROLE="vps"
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
# upgraded by hand with wazuh/UPGRADE.md).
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

# ---- preflight -----------------------------------------------------------

[[ $EUID -eq 0 ]] || { echo "main.sh must run as root" >&2; exit 1; }

command -v flock     >/dev/null 2>&1 || fail "flock not found (apt install util-linux)"
command -v apt-get   >/dev/null 2>&1 || fail "apt-get not found"
command -v dpkg      >/dev/null 2>&1 || fail "dpkg not found"

mkdir -p "$SYSTEM_LOG_DIR"

# ---- single-instance lock ------------------------------------------------

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "[$(date '+%H:%M:%S')] another auto-update run is already in progress, exiting" >&2
    exit 1
fi
# maint_on_exit first: it reads the exit code. Set after the lock, so a
# second copy that just exits doesn't report.
trap 'maint_on_exit; rm -f "$LOCK_FILE"' EXIT

# ---- wait for the apt/dpkg lock -----------------------------------------
# unattended-upgrades (apt-daily / apt-daily-upgrade timers) may hold it
# when cron starts us. Wait for it instead of failing on the first apt call.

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
    echo "VPS auto-update started at: $(date)"
    echo "Host: $(hostname)   PID: $$"
    echo "================================================"
} >> "$PHASE_LOG"

log "auto-update starting"

# ---- dpkg state sanity ---------------------------------------------------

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

MAINT_STEP="system update"
log "apt-get update"
apt-get update -y >> "$PHASE_LOG" 2>&1 \
    || fail "apt-get update failed, nothing was upgraded"
maint_apt_snapshot

# ---- openssh-server special case (DO THIS FIRST) -------------------------
# Keep the hardened /etc/ssh/sshd_config across openssh-server upgrades.
# UCF_FORCE_CONFFOLD=1: if the maintainer's new default conflicts with our
# local hardened config, KEEP the local copy. Losing sshd_config on an
# unattended run could lock us out of the VPS.
#
# Deliberately runs BEFORE the unattended-upgrades enable below: the
# `systemctl enable --now apt-daily-upgrade.timer` line can trigger an
# immediate catch-up run via Persistent=true if the timer missed a
# scheduled fire while disabled, which could quietly pick up the
# openssh-server upgrade before our explicit flagged line. Doing the
# explicit upgrade first guarantees UCF_FORCE_CONFFOLD=1 covers this
# package regardless of any background apt activity that might follow.

log "upgrading openssh-server (keeping existing config)"
UCF_FORCE_CONFFOLD=1 apt-get "${APT_CONF_OPTS[@]}" install --only-upgrade openssh-server -y \
    >> "$PHASE_LOG" 2>&1 \
    || { log "WARN: openssh-server upgrade had issues, review log"; MAINT_ERRORS+=("openssh-server upgrade failed"); }

# ---- unattended-upgrades -------------------------------------------------

log "ensuring unattended-upgrades is installed + enabled"
if ! dpkg -s unattended-upgrades >/dev/null 2>&1; then
    apt-get install -y unattended-upgrades >> "$PHASE_LOG" 2>&1 \
        || { log "WARN: failed to install unattended-upgrades, continuing"; MAINT_ERRORS+=("unattended-upgrades install failed"); }
fi
dpkg-reconfigure -f noninteractive unattended-upgrades >> "$PHASE_LOG" 2>&1 || true
systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer \
    >> "$PHASE_LOG" 2>&1 || true

# ---- main upgrades -------------------------------------------------------

# nginx version before the upgrades, to report an update (the reverse
# proxy is the VPS's whole job, so a new version gets an @ on Discord).
NGINX_BEFORE=$(dpkg-query -W -f='${Version}' nginx 2>/dev/null || true)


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

# ---- nginx check ---------------------------------------------------------
# Updated: report old -> new. Every night: nginx must still be running and
# its config must pass `nginx -t` (an update or a needrestart restart
# that left it down would take the vault offline).

MAINT_STEP="nginx check"
NGINX_AFTER=$(dpkg-query -W -f='${Version}' nginx 2>/dev/null || true)
if [[ -n "$NGINX_BEFORE" && -n "$NGINX_AFTER" && "$NGINX_BEFORE" != "$NGINX_AFTER" ]]; then
    log "nginx updated: $NGINX_BEFORE -> $NGINX_AFTER"
    MAINT_KV+=("nginx_updated=$NGINX_BEFORE → $NGINX_AFTER")
fi
log "nginx config test (nginx -t)"
if ! NGINX_TEST=$(nginx -t 2>&1); then
    printf '%s\n' "$NGINX_TEST" >> "$PHASE_LOG"
    # The [emerg] line says what's wrong (file and line), so it goes into
    # the error message itself.
    log "ERROR: nginx config test failed: $(grep -m 1 -F '[emerg]' <<< "$NGINX_TEST" || true)"
    MAINT_ERRORS+=("nginx config test failed (nginx -t)")
else
    printf '%s\n' "$NGINX_TEST" >> "$PHASE_LOG"
fi
if ! systemctl is-active --quiet nginx; then
    log "ERROR: nginx is not running"
    MAINT_ERRORS+=("nginx is not running, the vault is unreachable")
fi

# ---- encrypted DNS check -------------------------------------------------
# /etc/resolv.conf has dnscrypt-proxy (127.0.2.1) first and plain Quad9 as a
# backup. When dnscrypt-proxy breaks, everything keeps working, just
# unencrypted, so nobody would notice. Ask it directly, with one retry: it
# may only just have been restarted. Its cache is off (dnscrypt-proxy.toml),
# so an answer means the connection to Quad9 really works.

MAINT_STEP="DNS check"
dns_encrypted() {
    local out
    [[ "$(grep -m 1 '^nameserver' /etc/resolv.conf)" == "nameserver 127.0.2.1" ]] || return 1
    out=$(timeout 15 dnscrypt-proxy -config /etc/dnscrypt-proxy/dnscrypt-proxy.toml \
        -resolve dns.quad9.net,127.0.2.1:53 2>&1) || return 1
    [[ "$out" =~ IPv4\ addresses:\ [0-9] ]]
}
log "encrypted DNS test (dnscrypt-proxy)"
if ! dns_encrypted && ! { sleep 5; dns_encrypted; }; then
    log "ERROR: dnscrypt-proxy doesn't answer or isn't first in /etc/resolv.conf"
    MAINT_ERRORS+=("encrypted DNS (dnscrypt-proxy) is not working, lookups go out unencrypted")
fi

# ---- log retention -------------------------------------------------------

log "applying retention (${RETENTION_DAYS} days)"
find "$SYSTEM_LOG_DIR" -name "system-autoupdate-*.log" -mtime +"$RETENTION_DAYS" -print -delete \
    >> "$PHASE_LOG" 2>&1 || true

# ---- reboot (only if needed) --------------------------------------------
# A package flagged it (/var/run/reboot-required), or needrestart sees that
# the newest installed kernel isn't the running one (KSTA 2/3).

REBOOT_REASON=""
if [[ -f /var/run/reboot-required ]]; then
    REBOOT_REASON="reboot-required flag"
elif command -v needrestart >/dev/null 2>&1; then
    KSTA=$(needrestart -b -k 2>/dev/null | awk -F': ' '/^NEEDRESTART-KSTA/ {print $2}' || true)
    if [[ "$KSTA" == "2" || "$KSTA" == "3" ]]; then
        REBOOT_REASON="newer kernel installed"
    fi
fi

MAINT_STEP="reboot check"
if [[ -z "$REBOOT_REASON" ]]; then
    log "all phases done, no reboot needed"
    {
        echo "================================================"
        echo "VPS auto-update finished at: $(date)"
        echo "STATUS: OK (no reboot needed)"
        echo "================================================"
    } >> "$PHASE_LOG"
    maint_emit "reboot=not needed"
    exit 0
fi

log "all phases done, REBOOT ($REBOOT_REASON) being issued in 10 seconds"

{
    echo "================================================"
    echo "VPS auto-update finished at: $(date)"
    echo "STATUS: OK (rebooting: $REBOOT_REASON)"
    echo "================================================"
} >> "$PHASE_LOG"

# Report before the reboot; the 10 s give the Wazuh agent (once installed)
# time to ship the line before it gets stopped.
maint_emit "reboot=rebooting ($REBOOT_REASON)"
sync
sleep 10
exec /sbin/reboot -h now
