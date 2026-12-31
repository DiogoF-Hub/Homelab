#!/usr/bin/env bash
#
# main.sh: nightly maintenance for dmz-gw (dmzgw-home), the Vault VM's only
# DNS (Pi-hole + dnsproxy, rootless Podman as poduser) and HTTP/HTTPS egress
# (Squid, the Debian package). Reboots only when the update needs it. Run as
# root via cron.
#
# Phases (all in this one file, same pattern as the edge VPS's main.sh):
#   - wait up to 5 min for the apt/dpkg lock
#   - gravity update (pihole -g inside the running Pi-hole container)
#   - pull new container images while Pi-hole keeps answering
#   - dpkg --configure -a, apt-get update
#   - openssh-server first, with UCF_FORCE_CONFFOLD=1, so a maintainer
#     postinst can't overwrite the hardened /etc/ssh/sshd_config
#   - apt-get upgrade + dist-upgrade (both retried once if apt-listbugs
#     stopped them, see apt_with_listbugs_retry; every upgrade keeps locally
#     edited config files, dpkg --force-confdef --force-confold, instead of
#     stopping at dpkg's keep-or-replace prompt; the new default lands as
#     <file>.dpkg-dist)
#   - apt-get autoremove --purge + apt-get clean
#   - Squid check: old -> new version in the report when it was updated
#     (Discord @s on it), and a problem when `squid -k parse` fails, Squid
#     isn't running, its AppArmor profile is no longer enforced or it isn't
#     writing to access.log (Wazuh reads that)
#   - 30-day log retention
#   - reboot only if needed; otherwise recreate the containers when an image
#     changed (start-containers.sh, as at boot), then check both are running
#
# The containers are NOT stopped for the system update. Rootless Podman has
# no daemon: an upgrade of podman, conmon, netavark or pasta leaves running
# containers alone (on the LAN Pi-hole VM, a Docker upgrade restarts dockerd
# and kills them, hence its stop/start). So the Vault VM keeps its DNS and
# proxy for the whole run, apart from the reboot or the recreate.
#
# Reboot policy (same as the Pi-hole VM, wazuh-home and the VPS): only when
# a package wrote /var/run/reboot-required, or needrestart reports a newer
# kernel than the running one (a Debian kernel update doesn't reliably write
# the flag file). needrestart (NEEDRESTART_MODE=a) also restarts services
# still running old libraries right after each apt run (openssl updated ->
# squid, sshd, fail2ban), which is what makes skipping the reboot safe.
# Install it once: apt install needrestart. Without it, only the flag file
# counts.
#
# Logs land at /srv/logs/system/system-autoupdate-YYYY-MM-DD.log, 30-day
# retention. The directory is world-readable so the unprivileged `fetcher`
# user can pull the files over SFTP (truenas-script.sh).
#
# Each run ends with one JSON status line in /var/log/maint-status.jsonl,
# the same as the other hosts (role dmzgw). The Wazuh agent ships it
# (host-maint.localfile.xml) and custom-discord posts it to #maintenance in
# the dmz-gw Discord category (webhook key maintenance-dmzgw).
#
# Deploy to: /root/dmzgw/main.sh on dmz-gw (mode 700, root).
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
# edited; confold keeps ours for the rest (squid.conf, sshd_config,
# fail2ban's jail.local, ...), and the maintainer's new version is saved next
# to it as <file>.dpkg-dist.
readonly APT_CONF_OPTS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# ---- paths / retention ---------------------------------------------------

TODAY="$(date '+%Y-%m-%d')"
readonly TODAY
readonly RETENTION_DAYS=30

readonly LOG_ROOT="/srv/logs"
readonly SYSTEM_LOG_DIR="${LOG_ROOT}/system"
readonly PHASE_LOG="${SYSTEM_LOG_DIR}/system-autoupdate-${TODAY}.log"

readonly LOCK_FILE="/var/run/dmzgw-auto-update.lock"

# The rootless Podman stack (same user and layout as at boot, see
# poduser_crontab.txt and start-containers.sh).
readonly POD_USER="poduser"
readonly COMPOSE_DIR="/home/${POD_USER}/dmzgw"
readonly START_SCRIPT="${COMPOSE_DIR}/start-containers.sh"
readonly CONTAINERS=(pihole dnsproxy)

# ---- helpers -------------------------------------------------------------

log() {
    printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$PHASE_LOG"
}

fail() {
    log "FATAL: $*"
    MAINT_FATAL="$*"
    exit 1
}

# as_pod CMD...: run CMD as poduser, in the compose directory, with its
# runtime directory. sudo doesn't pass XDG_RUNTIME_DIR, and without it
# rootless podman looks for its state in the wrong place and sees no
# containers.
POD_UID=""
as_pod() {
    (cd "$COMPOSE_DIR" && sudo -u "$POD_USER" -H env XDG_RUNTIME_DIR="/run/user/${POD_UID}" "$@")
}

# === NIGHTLY STATUS (Wazuh -> Discord) ===
# One JSON line per run in /var/log/maint-status.jsonl. The Wazuh agent
# ships it (a single, non-dated file, so the agent keeps its read position
# across the reboot), rules 100510-100512 fire on it, and custom-discord
# posts it to the #maintenance channel of this host's Discord category.
# status: ok | degraded (a step failed, the run went on) | fail (the run
# stopped early, or the host is left in a bad state).
MAINT_ROLE="dmzgw"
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
# by hand with wazuh/UPGRADE.md).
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

# image_version REF: best-effort release version of a local image, read from
# the usual OCI / label-schema labels; empty when the image carries none
# (the report then falls back to the short image ID).
image_version() {
    local ref="$1" key v
    for key in org.opencontainers.image.version version org.label-schema.version; do
        v=$(as_pod podman image inspect "$ref" --format "{{index .Labels \"$key\"}}" 2>/dev/null || true)
        if [[ -n "$v" && "$v" != "<no value>" ]]; then
            printf '%s' "$v"
            return 0
        fi
    done
}

# containers_down: the names of the expected containers that are not
# running, space-separated (empty = all up).
containers_down() {
    local running name down=""
    running=$(as_pod podman ps --format '{{.Names}}' 2>/dev/null || true)
    for name in "${CONTAINERS[@]}"; do
        grep -qxF "$name" <<< "$running" || down+="${down:+ }$name"
    done
    printf '%s' "$down"
}

# ---- preflight -----------------------------------------------------------

[[ $EUID -eq 0 ]] || { echo "main.sh must run as root" >&2; exit 1; }

command -v flock         >/dev/null 2>&1 || fail "flock not found (apt install util-linux)"
command -v apt-get       >/dev/null 2>&1 || fail "apt-get not found"
command -v dpkg          >/dev/null 2>&1 || fail "dpkg not found"
command -v podman        >/dev/null 2>&1 || fail "podman not found"
command -v podman-compose >/dev/null 2>&1 || fail "podman-compose not found"

# World-readable logs, so fetcher can pull them.
umask 022
mkdir -p "$SYSTEM_LOG_DIR"
chmod 755 "$LOG_ROOT" "$SYSTEM_LOG_DIR"

POD_UID=$(id -u "$POD_USER" 2>/dev/null) || fail "user $POD_USER not found, the containers can't be managed"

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
    echo "dmz-gw auto-update started at: $(date)"
    echo "Host: $(hostname)   PID: $$"
    echo "================================================"
} >> "$PHASE_LOG"

log "auto-update starting"

# ---- gravity update ------------------------------------------------------
# Runs inside the running Pi-hole container. A failure is reported but
# doesn't stop the run: the lists stay as they were and the security
# updates below still happen.

MAINT_STEP="gravity update"
GRAVITY_STATUS="updated"
log "gravity update (pihole -g)"
if ! as_pod podman exec pihole pihole -g >> "$PHASE_LOG" 2>&1; then
    log "ERROR: gravity update failed, continuing with the rest of the maintenance"
    GRAVITY_STATUS="failed"
    MAINT_ERRORS+=("gravity update (pihole -g) failed, lists not refreshed")
fi

# ---- pull new container images (stack still running) ---------------------
# Pulling doesn't touch the running containers, so Pi-hole keeps answering
# here. New images only go live when the containers are recreated
# (start-containers.sh, below or at boot).

MAINT_STEP="podman image pull"
UPDATED_NAMES=()
UPDATED_DETAIL=()
PULL_FAILED=()

# Old images replaced by the previous run, now unused.
log "removing unused old images"
as_pod podman image prune -f >> "$PHASE_LOG" 2>&1 || log "WARN: podman image prune failed"

# container name -> image, from the running containers (container_name =
# service name in docker-compose.yml)
CONTAINER_IMAGES=$(as_pod podman ps --format '{{.Names}}{{"\t"}}{{.Image}}' 2>/dev/null || true)
if [[ -z "$CONTAINER_IMAGES" ]]; then
    log "ERROR: no running containers found, no image was checked"
    MAINT_ERRORS+=("no running containers found, no image was checked")
fi

while IFS=$'\t' read -r -u 3 name image; do
    [[ -n "$name" && -n "$image" ]] || continue
    log "[$name] checking $image"
    local_id=$(as_pod podman image inspect "$image" --format '{{.Id}}' 2>/dev/null || true)
    pulled=false
    for attempt in 1 2 3; do
        if as_pod podman pull "$image" >> "$PHASE_LOG" 2>&1; then
            pulled=true
            break
        fi
        log "WARN: [$name] podman pull failed (attempt $attempt)"
        sleep 2
    done
    $pulled || PULL_FAILED+=("$name")
    latest_id=$(as_pod podman image inspect "$image" --format '{{.Id}}' 2>/dev/null || true)

    if [[ -n "$latest_id" && "$local_id" != "$latest_id" ]]; then
        # "old -> new" for the report, from the image labels (falls back to
        # the short image ID when an image has no version label).
        old_short="${local_id#sha256:}"
        old_short="${old_short:0:12}"
        new_short="${latest_id#sha256:}"
        new_short="${new_short:0:12}"
        old_ver=""
        [[ -n "$local_id" ]] && old_ver=$(image_version "$local_id")
        new_ver=$(image_version "$latest_id")
        if [[ -z "$local_id" ]]; then
            UPDATED_DETAIL+=("$name: first pull, ${new_ver:-$new_short}")
        elif [[ -n "$new_ver" && "$old_ver" == "$new_ver" ]]; then
            UPDATED_DETAIL+=("$name: $new_ver (same version, rebuilt image)")
        else
            UPDATED_DETAIL+=("$name: ${old_ver:-$old_short} → ${new_ver:-$new_short}")
        fi
        log "[$name] new image (${old_ver:-$old_short} -> ${new_ver:-$new_short}), it goes live when the containers are recreated"
        UPDATED_NAMES+=("$name")
    else
        log "[$name] up to date"
    fi
done 3<<< "$CONTAINER_IMAGES"

(( ${#PULL_FAILED[@]} )) && MAINT_ERRORS+=("podman pull failed: $(IFS=,; echo "${PULL_FAILED[*]}")")
MAINT_KV+=("images_updated=$(IFS=,; echo "${UPDATED_NAMES[*]}")"
           "images_detail=$(IFS=';'; echo "${UPDATED_DETAIL[*]}")"
           "pull_failures=$(IFS=,; echo "${PULL_FAILED[*]}")"
           "gravity=$GRAVITY_STATUS")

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

# Squid version before the upgrades, to report an update (the Vault VM's
# whole egress goes through it, so a new version gets an @ on Discord).
SQUID_BEFORE=$(dpkg-query -W -f='${Version}' squid 2>/dev/null || true)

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

# ---- Squid check ---------------------------------------------------------
# Updated: report old -> new. Every night: the config must still parse,
# Squid must be running, and its AppArmor profile must still be enforced
# (an update or a needrestart restart that left it down cuts the Vault VM's
# egress; a profile that fell back to complain mode no longer confines it).

MAINT_STEP="Squid check"
SQUID_AFTER=$(dpkg-query -W -f='${Version}' squid 2>/dev/null || true)
if [[ -n "$SQUID_BEFORE" && -n "$SQUID_AFTER" && "$SQUID_BEFORE" != "$SQUID_AFTER" ]]; then
    log "Squid updated: $SQUID_BEFORE -> $SQUID_AFTER"
    MAINT_KV+=("squid_updated=$SQUID_BEFORE → $SQUID_AFTER")
fi
log "Squid config test (squid -k parse)"
if ! SQUID_TEST=$(squid -k parse 2>&1); then
    printf '%s\n' "$SQUID_TEST" >> "$PHASE_LOG"
    log "ERROR: Squid config test failed: $(grep -m 1 -i -E 'FATAL|ERROR' <<< "$SQUID_TEST" || true)"
    MAINT_ERRORS+=("Squid config test failed (squid -k parse)")
fi
if ! systemctl is-active --quiet squid; then
    log "ERROR: Squid is not running"
    MAINT_ERRORS+=("Squid is not running, the Vault VM has no HTTP/HTTPS egress")
fi
if ! grep -qxF '/usr/sbin/squid (enforce)' /sys/kernel/security/apparmor/profiles 2>/dev/null; then
    log "ERROR: Squid's AppArmor profile is not enforced"
    MAINT_ERRORS+=("Squid's AppArmor profile is not enforced (aa-status)")
fi
# After the log rotation Squid has to start a new access.log. If it doesn't
# (PID path in /etc/logrotate.d/squid), it keeps writing into the renamed
# one, and the Wazuh agent stops seeing Squid at its next restart.
SQUID_LOG="/var/log/squid/access.log"
if [[ ! -f "$SQUID_LOG" || "$SQUID_LOG.1" -nt "$SQUID_LOG" ]]; then
    log "ERROR: Squid isn't writing to $SQUID_LOG"
    MAINT_ERRORS+=("Squid isn't writing to access.log, so its denials don't reach Wazuh (check /etc/logrotate.d/squid)")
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
if [[ -n "$REBOOT_REASON" ]]; then
    log "all phases done, REBOOT ($REBOOT_REASON) being issued in 10 seconds"
    {
        echo "================================================"
        echo "dmz-gw auto-update finished at: $(date)"
        echo "STATUS: OK (rebooting: $REBOOT_REASON)"
        echo "================================================"
    } >> "$PHASE_LOG"
    # Report before the reboot; the 10 s give the Wazuh agent time to ship
    # the line before it gets stopped. The containers come back at boot
    # (poduser's @reboot start-containers.sh), on the new images.
    maint_emit "reboot=rebooting ($REBOOT_REASON)" "containers=back at boot (start-containers.sh)"
    sync
    sleep 10
    exec /sbin/reboot -h now
fi

# ---- no reboot: put new images live, check the containers ----------------

MAINT_STEP="containers"
CONTAINERS_STATUS="running"
if (( ${#UPDATED_NAMES[@]} )); then
    # Same script as at boot: its --force-recreate puts the new images live.
    # DNS for the Vault VM is down for the few seconds this takes.
    log "recreating the containers for the new images (start-containers.sh)"
    if as_pod /bin/bash -lc "$START_SCRIPT" >> "$PHASE_LOG" 2>&1; then
        CONTAINERS_STATUS="recreated (new images)"
    else
        log "ERROR: start-containers.sh failed"
        MAINT_ERRORS+=("start-containers.sh failed after the image update")
    fi
    sleep 15
fi

DOWN=$(containers_down)
if [[ -n "$DOWN" ]]; then
    log "ERROR: container(s) not running: $DOWN"
    MAINT_FATAL="container(s) not running: $DOWN, the Vault VM may have no DNS"
    CONTAINERS_STATUS="DOWN: $DOWN"
fi

log "all phases done, no reboot needed"
{
    echo "================================================"
    echo "dmz-gw auto-update finished at: $(date)"
    echo "STATUS: ${MAINT_FATAL:+FAIL ($MAINT_FATAL)}${MAINT_FATAL:-OK (no reboot needed)}"
    echo "================================================"
} >> "$PHASE_LOG"
maint_emit "reboot=not needed" "containers=$CONTAINERS_STATUS"
[[ -z "$MAINT_FATAL" ]] || exit 1
exit 0
