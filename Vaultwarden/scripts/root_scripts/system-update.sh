#!/usr/bin/env bash
#
# system-update.sh: apt update / upgrade / dist-upgrade / autoremove /
# clean on the VM. Ensures unattended-upgrades is installed + enabled so
# security patches still land between manual runs. Preserves sshd_config
# on openssh-server upgrades (UCF_FORCE_CONFFOLD=1) so an unattended run
# cannot lock us out of the VM by overwriting hardened sshd settings.
# Every upgrade keeps locally edited config files (dpkg --force-confold)
# instead of stopping at dpkg's keep-or-replace prompt. Held packages
# (wazuh-agent) are skipped; a newer wazuh-agent is reported instead, so
# the agents can be upgraded by hand after the manager.
#
# Runnable standalone:   sudo /root/vault/root_scripts/system-update.sh
# Called from main.sh:   /root/vault/root_scripts/system-update.sh
#
# Exit codes (see EXIT_CODE_DESC in lib.sh):
#   30: dpkg --configure -a failed
#   31: apt-get update failed
#   32: apt-get upgrade failed
#   33: apt-get dist-upgrade failed

set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/lib.sh"

PHASE_LOG="$SYSTEM_LOG"
status_init "system-update"

require_root
require_cmd apt-get
require_cmd dpkg

ensure_log_dirs

{
    echo
    echo "================================================"
    echo "System update started at: $(date)"
    echo "================================================"
} >> "$PHASE_LOG"

log "system-update starting"

export DEBIAN_FRONTEND=noninteractive

# Never stop at dpkg's "keep or replace this config file?" prompt. With no
# terminal the prompt fails the package mid-install and leaves dpkg half
# configured. confdef takes the maintainer's version only for files we never
# edited; confold keeps ours for the rest (sudoers env_keep, etc.), and the
# maintainer's new version is saved next to it as <file>.dpkg-dist.
APT_CONF_OPTS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# --- dpkg state sanity ----------------------------------------------------

log "fixing any pending dpkg state (dpkg --configure -a)"
dpkg --configure -a >> "$PHASE_LOG" 2>&1 \
    || fail "dpkg --configure -a failed" 30

# A remote (WPK) agent upgrade from wazuh-home installs the package with
# dpkg, which drops the apt hold. Set it again before apt runs, so this host
# never installs a newer agent than the manager. Idempotent: does nothing
# when the hold is already there.
if dpkg -s wazuh-agent >/dev/null 2>&1 && [ -z "$(apt-mark showhold wazuh-agent)" ]; then
    if apt-mark hold wazuh-agent >> "$PHASE_LOG" 2>&1; then
        log "wazuh-agent was not held (reset by a WPK upgrade), held again"
    else
        warn "could not hold wazuh-agent"
    fi
fi

# --- apt update -----------------------------------------------------------

log "apt-get update"
apt-get update -y >> "$PHASE_LOG" 2>&1 \
    || fail "apt-get update failed" 31

# Snapshot what's about to be upgraded, names only (e.g. "libldb2"), for
# the nightly status report. Captured now, right after the package lists
# refreshed and before any upgrade runs; on a successful run these are the
# packages that get upgraded. grep '/' keeps only "name/repo …" lines and
# drops apt's "Listing…" header.
# Held packages are listed as upgradable too but never upgraded, so they're
# filtered out here.
# Packages apt-listbugs pinned (see apt_with_listbugs_retry) aren't listed:
# the pin makes the installed version the candidate.
snapshot_upgradable() {
    local __held __upgradable
    mapfile -t __held < <(apt-mark showhold 2>/dev/null)
    mapfile -t __upgradable < <(apt list --upgradable 2>/dev/null | grep '/' | cut -d/ -f1 \
        | grep -vxF -f <(printf '%s\n' "${__held[@]}") || true)
    APT_UPGRADED_LIST=$(IFS=,; echo "${__upgradable[*]}")
    APT_UPGRADED_COUNT=${#__upgradable[@]}
}
snapshot_upgradable

# wazuh-agent is held (apt-mark hold) on every VM: an agent must never be
# newer than the manager, and an unattended agent upgrade once took every
# agent down. Report a newer version instead; the agents all run the same
# version from the same repo, so this one VM's notice covers all of them.
# Upgrade order: wazuh-home first, then each agent with
#   apt-get install --allow-change-held-packages wazuh-agent
#   apt-mark hold wazuh-agent    (the install drops the hold)
if dpkg -s wazuh-agent >/dev/null 2>&1; then
    __wz_inst=$(dpkg-query -W -f='${Version}' wazuh-agent)
    __wz_cand=$(apt-cache policy wazuh-agent 2>/dev/null | awk '/Candidate:/ {print $2}')
    if [[ -n "$__wz_cand" && "$__wz_cand" != "(none)" ]] \
        && dpkg --compare-versions "$__wz_cand" gt "$__wz_inst"; then
        log "wazuh-agent $__wz_cand available (installed $__wz_inst, held)"
        PHASE_KV+=("wazuh_agent_update=$__wz_cand")
    fi
fi

# --- openssh-server special case (DO THIS FIRST) --------------------------
# Upgrade openssh-server while keeping the existing hardened sshd_config.
# UCF_FORCE_CONFFOLD=1: if the maintainer's new default conflicts with our
# local hardened config, KEEP the local copy. Losing our sshd_config on an
# unattended run would lock us out of the VM.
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
    || warn "openssh-server upgrade had issues, review log"

# --- unattended-upgrades --------------------------------------------------

log "ensuring unattended-upgrades is installed + enabled"
if ! dpkg -s unattended-upgrades >/dev/null 2>&1; then
    apt-get install -y unattended-upgrades >> "$PHASE_LOG" 2>&1 \
        || warn "failed to install unattended-upgrades, continuing"
fi
dpkg-reconfigure -f noninteractive unattended-upgrades >> "$PHASE_LOG" 2>&1 || true
systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer \
    >> "$PHASE_LOG" 2>&1 || true

# --- main upgrades --------------------------------------------------------

# apt_with_listbugs_retry ACTION EXIT_CODE, run `apt-get ACTION`, retrying
# once when apt-listbugs is what stopped it. apt-listbugs (installed in the
# Lynis pass) checks Debian's bug tracker before every install; on an open
# critical/grave bug in a new version it pins that package at the installed
# version and aborts the WHOLE install (error code 10), so without a retry
# one buggy package would hold back every update, security fixes included,
# for a night. The pin only takes effect in a new apt session, so the retry
# upgrades everything else and leaves the buggy package where it is. The
# run then reports degraded with the pinned package + bug.
apt_with_listbugs_retry() {
    local action="$1" code="$2" mark
    log "apt-get $action"
    mark=$(wc -l < "$PHASE_LOG")
    apt-get "${APT_CONF_OPTS[@]}" "$action" -y >> "$PHASE_LOG" 2>&1 && return 0
    # process substitution, not a pipe: with pipefail, grep -q quitting early
    # can SIGPIPE tail and turn a match into "false"
    if grep -q 'apt-listbugs apt returned an error code' < <(tail -n +"$((mark + 1))" "$PHASE_LOG"); then
        warn "apt-listbugs stopped apt-get $action and pinned the buggy package(s): $(listbugs_pins), retrying once without them"
        PHASE_STATUS="degraded"
        snapshot_upgradable
        apt-get "${APT_CONF_OPTS[@]}" "$action" -y >> "$PHASE_LOG" 2>&1 && return 0
    fi
    fail "apt-get $action failed" "$code"
}

apt_with_listbugs_retry upgrade 32
apt_with_listbugs_retry dist-upgrade 33

# Record the upgraded package names for the status report. Only reached on
# a successful upgrade; a failure above fail()s and the trap reports
# status=fail instead.
PHASE_KV+=("apt_upgraded=$APT_UPGRADED_LIST" "apt_upgraded_count=$APT_UPGRADED_COUNT")

# Packages apt-listbugs holds back (tonight or an earlier night), with the
# bug, so the report says why they aren't upgrading. Empty = none held.
__pins=$(listbugs_pins)
[[ -n "$__pins" ]] && PHASE_KV+=("listbugs_pins=$__pins")

# --- cleanup --------------------------------------------------------------

log "apt autoremove + clean"
apt-get autoremove --purge -y >> "$PHASE_LOG" 2>&1 || true
apt-get clean >> "$PHASE_LOG" 2>&1 || true

# --- retention -------------------------------------------------------------

log "applying retention (${RETENTION_DAYS} days)"
find "$SYSTEM_LOG_DIR" -name "system-autoupdate-*.log" -mtime +"$RETENTION_DAYS" -print -delete >> "$PHASE_LOG" 2>&1 || true

{
    echo "================================================"
    echo "System update finished at: $(date)"
    echo "================================================"
} >> "$PHASE_LOG"

log "system-update complete"
exit 0
