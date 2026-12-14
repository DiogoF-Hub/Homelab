#!/bin/bash

# This script is used to do the maintenance tasks for a PiHole instance running on a Debian 13 VM in my Proxmox.
# It updates the gravity database (Tue/Thu/Sat only), pulls new docker images while Pi-hole keeps answering, then stops the
# containers only for the system update (so a docker package upgrade can't break running containers),
# and logs everything to 3 different log files under /srv/logs (TrueNAS pulls them over SFTP as `fetcher`,
# the VM mounts nothing).
# Then it reboots only if the update needs it (start-containers.sh brings the stack back @reboot, on the new
# images); otherwise it starts the containers again itself. Either way the stack comes back.
# Each run ends with one JSON status line for Wazuh -> Discord (#maintenance in the Pi-Hole category).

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

# Paths
COMPOSE_DIR="/home/pi/pihole"
# Logs: local, world-readable, so TrueNAS's truenas-script.sh can pull
# them as the unprivileged `fetcher` user (SFTP only).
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
MAINT_ROLE="pihole"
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
# Local folders, world-readable (755 / 644), so the unprivileged fetcher
# user can read them.
GRAVITY_LOG_DIR="${LOG_DIR}/gravity"
DOCKER_LOG_DIR="${LOG_DIR}/docker"
SYSTEM_LOG_DIR="${LOG_DIR}/system"

GRAVITY_LOG="${GRAVITY_LOG_DIR}/gravity-update-${TODAY_DATE}.log"
DOCKER_LOG="${DOCKER_LOG_DIR}/update-${TODAY_DATE}.log"
SYSTEM_LOG="${SYSTEM_LOG_DIR}/system-autoupdate-${TODAY_DATE}.log"

# Logs the report's Details are read from on a problem
MAINT_LOGS=("$SYSTEM_LOG" "$DOCKER_LOG" "$GRAVITY_LOG")

# Ensure all log directories exist, readable by fetcher
umask 022
mkdir -p "$GRAVITY_LOG_DIR"
mkdir -p "$DOCKER_LOG_DIR"
mkdir -p "$SYSTEM_LOG_DIR"
chmod 755 "$LOG_DIR" "$GRAVITY_LOG_DIR" "$DOCKER_LOG_DIR" "$SYSTEM_LOG_DIR"

cd "$COMPOSE_DIR" || { MAINT_FATAL="cannot access $COMPOSE_DIR, nothing was updated"; echo "[ERROR] Cannot access compose directory." | tee -a "$GRAVITY_LOG" "$DOCKER_LOG" "$SYSTEM_LOG"; exit 1; }

# start_stack: bring the containers back (same command as @reboot; its
# --force-recreate puts freshly pulled images live). Returns non-zero if
# that failed, so the caller can report Pi-hole as DOWN.
start_stack() {
    "$COMPOSE_DIR/start-containers.sh" >> "$DOCKER_LOG" 2>&1
}

# ======================
# 1. GRAVITY UPDATE
# ======================
# Runs while Pi-hole is up (it needs the running container). A failure is
# reported but doesn't stop the run: the blocklists stay as they were and
# the security updates below still happen.
#
# Only on Tue/Thu/Sat (since 2026-12-14). A rebuild rewrites the whole
# gravity DB, which made this VM the third-biggest SSD writer on pve-home
# (about 10 GiB/day with a nightly rebuild). Sunday is covered by
# Pi-hole's own weekly gravity job inside the container, so the lists are
# never more than 2 days old. No catch-up when a day is missed. Run
# `docker compose exec pihole pihole -g` by hand for an urgent list change.
MAINT_STEP="gravity update"
GRAVITY_DAYS="2 4 6"    # date +%u: 1 = Monday ... 7 = Sunday
{
echo "---------------------------------------------------------"
echo "Gravity Update started at: $(date)"
echo -e "---------------------------------------------------------\n"

if [[ " $GRAVITY_DAYS " == *" $(date +%u) "* ]]; then
    GRAVITY_STATUS="updated"
    echo "[-->] Starting Gravity update..."
    if docker compose exec pihole pihole -g; then
        echo -e "[OK] Gravity list update completed successfully.\n"
    else
        echo -e "[ERROR] Gravity update failed, continuing with the rest of the maintenance.\n"
        # { ... } >> file runs in this shell (not a subshell), so these stick.
        GRAVITY_STATUS="failed"
        MAINT_ERRORS+=("gravity update (pihole -g) failed, blocklists not refreshed")
    fi
else
    GRAVITY_STATUS="skipped (Tue/Thu/Sat only)"
    echo -e "[--] Not a gravity day (Tue/Thu/Sat only, Sunday is Pi-hole's own weekly run), skipped.\n"
fi

echo -e "[-->] Cleaning up logs older than $RETENTION_DAYS days...\n"
find "$GRAVITY_LOG_DIR" -type f -name "gravity-update-*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;

echo "---------------------------------------------------------"
echo "Gravity Update finished at: $(date)"
echo "---------------------------------------------------------"
} >> "$GRAVITY_LOG" 2>&1


# ======================
# 2. PULL NEW DOCKER IMAGES (stack still running)
# ======================
# Pulling doesn't touch the running containers, so Pi-hole keeps answering
# DNS here. The new images only go live when the containers are recreated
# (start-containers.sh, after the system update or at boot).
MAINT_STEP="docker image pull"
UPDATED_NAMES=()
UPDATED_DETAIL=()
PULL_FAILED=()

# image_version REF: best-effort release version of a local image, read from
# the usual OCI / label-schema labels; empty when the image carries none
# (the report then falls back to the short image ID).
image_version() {
    local ref="$1" key v
    for key in org.opencontainers.image.version version org.label-schema.version; do
        v=$(docker image inspect "$ref" --format "{{index .Config.Labels \"$key\"}}" 2>/dev/null || true)
        if [[ -n "$v" && "$v" != "<no value>" ]]; then
            printf '%s' "$v"
            return 0
        fi
    done
}

# Service -> image map from the rendered compose config, read as JSON with
# Python. Not awk on the YAML: awk has no idea of nesting, so a nested key
# with a service's name (pihole's depends_on: dnsproxy) can make it return
# another service's image. One "service<TAB>image" line per service.
SERVICE_IMAGES=$(docker compose config --format json 2>/dev/null | python3 -c '
import json, sys
try:
    services = json.load(sys.stdin).get("services", {})
except Exception:
    sys.exit(0)
for name in sorted(services):
    print(name + "\t" + (services[name].get("image") or ""))
')
{
    echo -e "\n---------------------------------------------------------"
    echo "Docker Container Update started at: $(date)"
    echo "---------------------------------------------------------"

    # Old images left behind by the previous run (replaced, now unused).
    echo -e "\n[-->] Removing unused old images..."
    docker image prune -f || echo "[WARN] docker image prune failed"

    UPDATED=0

    if [ -z "$SERVICE_IMAGES" ]; then
        echo "[ERROR] Could not read the services from the compose config, no image was checked."
        MAINT_ERRORS+=("could not read the compose services, no image was checked")
    fi

    while IFS=$'\t' read -r -u 3 service IMAGE; do
        [ -z "$service" ] && continue
        echo -e "\n[----- $service -----]"

        if [ -z "$IMAGE" ]; then
            echo "[WARN] Could not determine image for service $service."
            continue
        fi

        LOCAL_ID=$(docker image inspect "$IMAGE" --format '{{.Id}}' 2>/dev/null)
        PULLED=false
        for attempt in {1..3}; do
            if docker pull "$IMAGE"; then
                PULLED=true
                break
            else
                echo -e "\n[WARN] docker pull failed for $IMAGE (attempt $attempt)." >&2
                sleep 2
            fi
        done
        $PULLED || PULL_FAILED+=("$service")
        LATEST_ID=$(docker image inspect "$IMAGE" --format '{{.Id}}' 2>/dev/null)

        if [ "$LOCAL_ID" != "$LATEST_ID" ]; then
            # "old -> new" for the report, from the image labels (falls back
            # to the short image ID when an image has no version label).
            OLD_SHORT="${LOCAL_ID#sha256:}"
            OLD_SHORT="${OLD_SHORT:0:12}"
            NEW_SHORT="${LATEST_ID#sha256:}"
            NEW_SHORT="${NEW_SHORT:0:12}"
            OLD_VER=""
            [ -n "$LOCAL_ID" ] && OLD_VER=$(image_version "$LOCAL_ID")
            NEW_VER=$(image_version "$LATEST_ID")
            if [ -z "$LOCAL_ID" ]; then
                UPDATED_DETAIL+=("$service: first pull, ${NEW_VER:-$NEW_SHORT}")
            elif [ -n "$NEW_VER" ] && [ "$OLD_VER" = "$NEW_VER" ]; then
                UPDATED_DETAIL+=("$service: $NEW_VER (same version, rebuilt image)")
            else
                UPDATED_DETAIL+=("$service: ${OLD_VER:-$OLD_SHORT} → ${NEW_VER:-$NEW_SHORT}")
            fi

            # The old image is still used by the running container, so it
            # is removed by the prune at the start of the next run.
            echo -e "\n[!!!] $service has a new image (${OLD_VER:-$OLD_SHORT} -> ${NEW_VER:-$NEW_SHORT}), it goes live when the containers are recreated."
            UPDATED=1
            UPDATED_NAMES+=("$service")
        else
            echo -e "\n[OK] $service is up-to-date."
        fi

        echo -e "[----- $service -----]"
    done 3<<< "$SERVICE_IMAGES"

    if [ "$UPDATED" -eq 0 ]; then
        echo -e "\n[OK] No updates needed."
    fi

    echo -e "\n[-->] Cleaning old logs..."
    find "$DOCKER_LOG_DIR" -name "*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;

    echo -e "\n---------------------------------------------------------"
    echo "Docker Container Update finished at: $(date)"
    echo "---------------------------------------------------------"
} >> "$DOCKER_LOG" 2>&1

(( ${#PULL_FAILED[@]} )) && MAINT_ERRORS+=("docker pull failed: $(IFS=,; echo "${PULL_FAILED[*]}")")
MAINT_KV+=("images_updated=$(IFS=,; echo "${UPDATED_NAMES[*]}")"
           "images_detail=$(IFS=';'; echo "${UPDATED_DETAIL[*]}")"
           "pull_failures=$(IFS=,; echo "${PULL_FAILED[*]}")"
           "gravity=$GRAVITY_STATUS")


# ======================
# 3. STOP CONTAINERS (only for the system update)
# ======================
# Stopped on purpose before apt runs: if docker itself gets upgraded while
# containers are running, they get killed mid-run. LAN DNS is down from
# here until step 5 (or the reboot).
MAINT_STEP="stopping the containers"
echo "[-->] Stopping Pi-hole containers for the system update..." | tee -a "$DOCKER_LOG" "$SYSTEM_LOG"
docker compose down 2>&1 | tee -a "$DOCKER_LOG" "$SYSTEM_LOG"

# Wait for all services to stop
WAITED=0
MAX_WAIT=30
SERVICES=$(docker compose config --services)
while true; do
    ALL_STOPPED=true
    for service in $SERVICES; do
        CONTAINER_ID=$(docker ps -aqf "name=${service}")
        if [ -n "$CONTAINER_ID" ] && [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_ID" 2>/dev/null)" == "true" ]; then
            ALL_STOPPED=false
            break
        fi
    done
    if $ALL_STOPPED; then
        echo "[OK] All containers are stopped." | tee -a "$DOCKER_LOG" "$SYSTEM_LOG"
        break
    fi
    sleep 1
    WAITED=$((WAITED + 1))
    if [ $WAITED -ge $MAX_WAIT ]; then
        echo "[ERROR] Timeout: Not all containers stopped after ${MAX_WAIT}s. Skipping the system update and starting the stack again." | tee -a "$DOCKER_LOG" "$SYSTEM_LOG"
        if start_stack; then
            MAINT_FATAL="containers didn't stop within ${MAX_WAIT}s, system update skipped, stack started again"
            maint_emit "reboot=not needed" "containers=started (system update skipped)"
        else
            MAINT_FATAL="containers didn't stop within ${MAX_WAIT}s and start-containers.sh failed, Pi-hole may be DOWN (no LAN DNS)"
            maint_emit "reboot=not needed" "containers=start FAILED"
        fi
        exit 1
    fi
done


# ======================
# 4. SYSTEM UPDATE
# ======================
MAINT_STEP="system update"
{
echo -e "\n-----------------------------------------------------------"
echo "System Update started at: $(date)"
echo "-----------------------------------------------------------"

export DEBIAN_FRONTEND=noninteractive
# needrestart (if installed) restarts services still running old libraries
# right after each apt run, without asking.
export NEEDRESTART_MODE=a

# Keep locally edited config files (squid.conf, ...) instead of stopping at
# dpkg's keep-or-replace prompt, which fails the package when nobody can
# answer. The maintainer's new version is saved as <file>.dpkg-dist.
APT_CONF_OPTS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

echo -e "\n[-->] Fixing broken packages..."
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

echo -e "\n[-->] Updating package lists..."
if apt-get update -y; then
    maint_apt_snapshot

    # upgrade openssh-server while keeping existing configuration
    echo -e "\n[-->] Upgrading openssh-server (keeping config)..."
    UCF_FORCE_CONFFOLD=1 apt-get "${APT_CONF_OPTS[@]}" install --only-upgrade openssh-server -y \
        || MAINT_ERRORS+=("openssh-server upgrade failed")

    # full-upgrade covers everything a plain upgrade would do, plus
    # packages that need new dependencies or removals.
    echo -e "\n[-->] Full upgrade..."
    apt_full_upgrade

    # Packages apt-listbugs holds back (tonight or an earlier night), with the
    # bug, so the report says why they aren't upgrading. Empty = none held.
    LISTBUGS_PINS=$(listbugs_pins)
    if [[ -n "$LISTBUGS_PINS" ]]; then
        MAINT_KV+=("listbugs_pins=$LISTBUGS_PINS")
    fi

    echo -e "\n[-->] Cleaning up..."
    apt-get autoremove --purge -y
    apt-get clean
else
    echo "[ERROR] apt-get update failed, skipping the upgrades (the containers still come back below)."
    MAINT_ERRORS+=("apt-get update failed, nothing was upgraded")
fi

echo -e "\n[-->] Cleaning old system logs..."
find "$SYSTEM_LOG_DIR" -type f -name "system-autoupdate-*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;

echo -e "\n-----------------------------------------------------------"
echo "System Update finished at: $(date)"
echo "-----------------------------------------------------------"
} >> "$SYSTEM_LOG" 2>&1

# ======================
# 5. REBOOT OR RESTART THE STACK
# ======================
MAINT_STEP="reboot / restart"

# Reboot only when the update needs it: a package flagged it
# (/var/run/reboot-required), or needrestart sees that the newest installed
# kernel isn't the running one (KSTA 2/3). On Debian the flag file alone
# isn't enough, a kernel update doesn't always write it.
REBOOT_REASON=""
if [ -f /var/run/reboot-required ]; then
    REBOOT_REASON="reboot-required flag"
elif command -v needrestart > /dev/null 2>&1; then
    KSTA=$(needrestart -b -k 2>/dev/null | awk -F': ' '/^NEEDRESTART-KSTA/ {print $2}')
    if [ "$KSTA" = "2" ] || [ "$KSTA" = "3" ]; then
        REBOOT_REASON="newer kernel installed"
    fi
fi

if [ -n "$REBOOT_REASON" ]; then
    # start-containers.sh brings the stack back @reboot, on the new images.
    echo "[-->] Maintenance complete. Rebooting ($REBOOT_REASON)..." | tee -a "$SYSTEM_LOG"
    # Report before the reboot, and give the Wazuh agent a few seconds to
    # ship the line before it gets stopped.
    maint_emit "reboot=rebooting ($REBOOT_REASON)" "containers=back at boot (start-containers.sh)"
    sleep 10
    # Flush everything to disk before the reboot.
    sync
    reboot -h now
else
    # Same command as @reboot: --force-recreate puts the freshly pulled images live.
    echo "[-->] Maintenance complete. No reboot needed, starting containers..." | tee -a "$SYSTEM_LOG" "$DOCKER_LOG"
    if start_stack; then
        maint_emit "reboot=not needed" "containers=started"
    else
        echo "[ERROR] start-containers.sh failed, Pi-hole is DOWN." | tee -a "$SYSTEM_LOG" "$DOCKER_LOG"
        MAINT_FATAL="start-containers.sh failed, Pi-hole is DOWN (no LAN DNS)"
        maint_emit "reboot=not needed" "containers=start FAILED"
    fi
fi
