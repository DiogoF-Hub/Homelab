#!/bin/bash

# This script automates retrieval of backup + log files from the Vault VM, the
# edge VPS, dmz-gw, wazuh-home, the LAN Pi-hole VM, nids-home, pve-home and unifi-home to this TrueNAS server, then uploads the Vault VM's encrypted
# backup bundle to a Hetzner Storage Box in the cloud.
#
# On every host `fetcher` is SFTP-only (sshd `Match User fetcher` +
# `ForceCommand internal-sftp`, see vaultwarden/REBUILD.md Phase 2).
#
# Deploy to: /root/truenas-script.sh on TrueNAS (mode 700, root), run by a
# TrueNAS cron job (System > Advanced Settings > Cron Jobs).

# === CONFIGURATION ===
# Hosts, ports, key paths and the Storage Box account are this setup's own
# values. They live next to the script in truenas-script.env (mode 600,
# never in the repo; template: truenas-script.env.example), so this file is
# the same on TrueNAS and in the repo:
#   VM_USER, VM_HOST, VM_PORT, VM_SSH_KEY       the Vault VM
#   VPS_USER, VPS_HOST, VPS_PORT, VPS_SSH_KEY   the edge VPS, which only
#     gives its daily auto-update log (no backup bundle, no docker log, no
#     main log: it has no Vaultwarden data and runs a single-script
#     maintenance flow)
#   DMZGW_USER, DMZGW_HOST, DMZGW_PORT, DMZGW_SSH_KEY   dmz-gw, the Vault
#     VM's DNS + proxy VM, which also gives only its daily auto-update log
#   WAZUH_USER, WAZUH_HOST, WAZUH_PORT, WAZUH_SSH_KEY   wazuh-home, its daily
#     auto-update log
#   PIHOLE_USER, PIHOLE_HOST, PIHOLE_PORT, PIHOLE_SSH_KEY   the LAN Pi-hole VM,
#     its three daily logs (system update, docker, gravity)
#   NIDS_USER, NIDS_HOST, NIDS_PORT, NIDS_SSH_KEY   nids-home (the Suricata
#     Pi), its daily auto-update log
#   PVE_USER, PVE_HOST, PVE_PORT, PVE_SSH_KEY   pve-home (the Proxmox host),
#     its daily update-check log
#   UNIFI_USER, UNIFI_HOST, UNIFI_PORT, UNIFI_SSH_KEY   unifi-home (the UniFi
#     controller VM), its daily auto-update log and its nightly UniFi
#     System Backup (.unifi, kept root-only: it holds Wi-Fi passwords and
#     the device SSH login)
#   HETZNER_USER, HETZNER_HOST, HETZNER_PORT, HETZNER_KEY   the Storage Box
CONFIG_FILE="$(dirname "$(readlink -f "$0")")/truenas-script.env"
if [[ ! -r "$CONFIG_FILE" ]]; then
    echo "truenas-script.sh: $CONFIG_FILE not found, nothing fetched" >&2
    exit 1
fi
# shellcheck source=truenas-script.env.example
source "$CONFIG_FILE"

RETENTION_DAYS=90
TODAY=$(date +"%Y-%m-%d")

# === Remote paths ===
REMOTE_BASE_LOG="/srv/logs"
REMOTE_BASE_BACKUP="/srv/backups"
# Vault VM
REMOTE_BACKUP_LOG="${REMOTE_BASE_LOG}/backup/vault-backup-${TODAY}.log"
REMOTE_DOCKER_LOG="${REMOTE_BASE_LOG}/docker/update-${TODAY}.log"
REMOTE_SYSTEM_LOG="${REMOTE_BASE_LOG}/system/system-autoupdate-${TODAY}.log"
REMOTE_MAIN_LOG="${REMOTE_BASE_LOG}/main/main-${TODAY}.log"
REMOTE_BACKUP_FILE="${REMOTE_BASE_BACKUP}/vaultwarden-backup-bundle-${TODAY}.tar.gz"
# VPS (same layout, just the system log)
REMOTE_VPS_SYSTEM_LOG="${REMOTE_BASE_LOG}/system/system-autoupdate-${TODAY}.log"
# dmz-gw (same layout, just the system log)
REMOTE_DMZGW_SYSTEM_LOG="${REMOTE_BASE_LOG}/system/system-autoupdate-${TODAY}.log"
# wazuh-home (same layout, just the system log)
REMOTE_WAZUH_SYSTEM_LOG="${REMOTE_BASE_LOG}/system/system-autoupdate-${TODAY}.log"
# LAN Pi-hole VM (system, docker and gravity logs)
REMOTE_PIHOLE_SYSTEM_LOG="${REMOTE_BASE_LOG}/system/system-autoupdate-${TODAY}.log"
REMOTE_PIHOLE_DOCKER_LOG="${REMOTE_BASE_LOG}/docker/update-${TODAY}.log"
REMOTE_PIHOLE_GRAVITY_LOG="${REMOTE_BASE_LOG}/gravity/gravity-update-${TODAY}.log"
# nids-home (same layout, just the system log)
REMOTE_NIDS_SYSTEM_LOG="${REMOTE_BASE_LOG}/system/system-autoupdate-${TODAY}.log"
# pve-home (check only, so its log has its own name)
REMOTE_PVE_SYSTEM_LOG="${REMOTE_BASE_LOG}/system/pve-apt-check-${TODAY}.log"
# unifi-home (same layout for the system log, plus its UniFi System Backup)
REMOTE_UNIFI_SYSTEM_LOG="${REMOTE_BASE_LOG}/system/system-autoupdate-${TODAY}.log"
REMOTE_UNIFI_OS_BACKUP="${REMOTE_BASE_BACKUP}/unifi/unifi-os-backup-${TODAY}.unifi"

# === Destination paths on TrueNAS ===
DEST_MAIN="/mnt/Main"
# Vault VM logs and backup
DEST_BACKUP_FILE="${DEST_MAIN}/Backups/vaultwarden"
DEST_DOCKER_LOG="${DEST_MAIN}/Logs/vaultwarden/docker"
DEST_BACKUP_LOG="${DEST_MAIN}/Logs/vaultwarden/backup"
DEST_SYSTEM_LOG="${DEST_MAIN}/Logs/vaultwarden/system"
DEST_MAIN_LOG="${DEST_MAIN}/Logs/vaultwarden/main"
# VPS log, nested under the same vaultwarden tree as the Vault VM logs
# so everything related to the password-manager stack lives together
DEST_VPS_SYSTEM_LOG="${DEST_MAIN}/Logs/vaultwarden/vps/system"
# dmz-gw log, next to the VPS one (dmz-gw only exists for the Vault VM)
DEST_DMZGW_SYSTEM_LOG="${DEST_MAIN}/Logs/vaultwarden/dmz-gw/system"
# wazuh-home log, in its own folder (where its SMB push used to write)
DEST_WAZUH_SYSTEM_LOG="${DEST_MAIN}/Logs/wazuh/system"
# LAN Pi-hole VM logs, in its own folders (where its SMB push used to write)
DEST_PIHOLE_SYSTEM_LOG="${DEST_MAIN}/Logs/pihole/system"
DEST_PIHOLE_DOCKER_LOG="${DEST_MAIN}/Logs/pihole/docker"
DEST_PIHOLE_GRAVITY_LOG="${DEST_MAIN}/Logs/pihole/gravity"
# nids-home log, in its own folder (where its SMB push used to write)
DEST_NIDS_SYSTEM_LOG="${DEST_MAIN}/Logs/nids/system"
# pve-home log, in its own folder (where its SMB push used to write)
DEST_PVE_SYSTEM_LOG="${DEST_MAIN}/Logs/pve/system"
# unifi-home log, in its own folder, and its backups (root only)
DEST_UNIFI_SYSTEM_LOG="${DEST_MAIN}/Logs/unifi/system"
DEST_UNIFI_BACKUP="${DEST_MAIN}/Backups/unifi"

DEST_HETZNER_LOG_DIR="${DEST_MAIN}/Logs/vaultwarden/Hetzner"
LOG_FILE="${DEST_HETZNER_LOG_DIR}/hetzner-upload-${TODAY}.log"

# === HETZNER UPLOAD CONFIGURATION ===
# (account, host, port and key: truenas-script.env)
HETZNER_DEST_DIR="/home/vaultwarden_backups"

rclone_config="/root/.config/rclone/rclone.conf"
RCLONE_PATH="hetzner_box"

# === LOGGING SETUP ===
mkdir -p "$DEST_HETZNER_LOG_DIR"

# === MAIN SCRIPT WITH LOGGING ===
{
    echo "-----------------------------------------------------------"
    echo "Hetzner Upload Script started at: $(date)"
    echo -e "-----------------------------------------------------------\n"

    # fix_permissions DIR FILE [OWNER] [MODE]: OWNER defaults to
    # root:vms_group, the same owner as every other host's files (the old
    # TrueNAS user vaultwarden_user was deleted on 2026-11-26); MODE to 644.
    fix_permissions() {
        local target_dir="$1"
        local filename="$2"
        local owner="${3:-root:vms_group}"
        local mode="${4:-644}"
        local full_path="${target_dir}/${filename}"

        if [[ -f "$full_path" ]]; then
            chown "$owner" "$full_path"
            chmod "$mode" "$full_path"
            echo "[OK] Permissions fixed for $full_path"
        else
            echo "[SKIP] File not found to fix permissions: $full_path"
        fi
    }

    # copy_file: pull one remote file over scp into a local dest dir, then
    # fix its permissions. Takes the ssh-side identity as args so the same
    # function works for every host. It never loses what is already here:
    #   - a log that already exists here (a second run of this script, or a
    #     host that ran twice that day):
    #       identical, or already appended    -> left as it is
    #       the new copy starts with the old  -> replaced (the host appended
    #                                            to its log, nothing lost)
    #       it grew since it was appended     -> that appended part replaced
    #       anything else                     -> the new copy is appended
    #                                            below the old one, after a
    #                                            separator line
    #   - a backup bundle (.tar.gz) is saved as <name>-HHMMSS.tar.gz, HHMMSS
    #     being the bundle's own time on the VM (scp -p keeps it): a second
    #     bundle of the same day gets its own file, and the same bundle
    #     fetched twice is recognised and kept once
    #   - a UniFi backup (.unifi) replaces one of the same name: the
    #     host makes one per day, and a manual second run of its main.sh
    #     that day makes the newer one
    # Sets FETCHED_PATH to the local file ("" when nothing was fetched).
    #
    # Usage: copy_file USER HOST PORT KEY REMOTE_PATH DEST_DIR [OWNER] [MODE]
    # (OWNER, MODE: see fix_permissions)
    copy_file() {
        local ssh_user="$1"
        local ssh_host="$2"
        local ssh_port="$3"
        local ssh_key="$4"
        local remote_path="$5"
        local dest_dir="$6"
        local owner="${7:-}"
        local mode="${8:-}"
        local filename tmp_dir tmp final old_size new_size marker start
        filename=$(basename "$remote_path")
        FETCHED_PATH=""

        mkdir -p "$dest_dir"
        # 1. Fetch into a temporary folder next to the destination (same
        #    dataset, so the final mv is instant)
        tmp_dir=$(mktemp -d "${dest_dir}/.fetch.XXXXXX")
        tmp="${tmp_dir}/${filename}"
        # Plain scp on purpose: OpenSSH 9.0+ scp talks the SFTP protocol,
        # the only thing fetcher's ForceCommand internal-sftp allows. NEVER
        # add -O: that's the legacy scp protocol (runs `scp` as a remote
        # command), refused on every host, and every fetch would fail.
        # -p keeps the file's time from the host.
        if ! scp -p -i "$ssh_key" -P "$ssh_port" "${ssh_user}@${ssh_host}:${remote_path}" "$tmp_dir/"; then
            echo -e "\n[SKIP] File not found on ${ssh_host}: $filename"
            rm -rf "$tmp_dir"
            return 0
        fi

        case "$filename" in
            *.tar.gz)
                # 2. Bundle: its own time in the name
                final="${dest_dir}/${filename%.tar.gz}-$(date -r "$tmp" +%H%M%S).tar.gz"
                if [[ -f "$final" ]] && cmp -s "$tmp" "$final"; then
                    rm -f "$tmp"
                    echo -e "\n[OK] $(basename "$final") is already here, unchanged"
                else
                    mv -f "$tmp" "$final"
                    echo -e "\n[OK] Fetched $filename from ${ssh_host} to $dest_dir as $(basename "$final")"
                fi
                ;;
            *.unifi)
                # 3. UniFi backup: one per day, the newest wins
                final="${dest_dir}/${filename}"
                if [[ -f "$final" ]] && cmp -s "$tmp" "$final"; then
                    rm -f "$tmp"
                    echo -e "\n[OK] $filename from ${ssh_host} is already here, unchanged"
                else
                    mv -f "$tmp" "$final"
                    echo -e "\n[OK] Fetched $filename from ${ssh_host} to $dest_dir"
                fi
                ;;
            *)
                # 4. Log: keep everything that was already here
                final="${dest_dir}/${filename}"
                if [[ ! -f "$final" ]]; then
                    mv "$tmp" "$final"
                    echo -e "\n[OK] Fetched $filename from ${ssh_host} to $dest_dir"
                elif cmp -s "$tmp" "$final"; then
                    rm -f "$tmp"
                    echo -e "\n[OK] $filename from ${ssh_host} is already here, unchanged"
                else
                    old_size=$(stat -c%s "$final")
                    new_size=$(stat -c%s "$tmp")
                    # the last copy appended below a separator, if any:
                    # where it starts (byte offset of the separator line,
                    # plus that line and the blank line after it)
                    start=""
                    marker=$(LC_ALL=C grep -b -o '^===== fetched again from .* =====$' "$final" | tail -n 1)
                    if [[ -n "$marker" ]]; then
                        # "offset:line" -> offset + the line + its newline +
                        # the blank line written after it
                        start="${marker#*:}"
                        start=$(( ${marker%%:*} + ${#start} + 2 ))
                    fi
                    if cmp -s -n "$old_size" "$final" "$tmp"; then
                        mv -f "$tmp" "$final"
                        echo -e "\n[OK] Fetched $filename from ${ssh_host} again, it grew on the host: replaced"
                    elif (( new_size <= old_size )) && tail -c "$new_size" "$final" | cmp -s - "$tmp"; then
                        rm -f "$tmp"
                        echo -e "\n[OK] $filename from ${ssh_host} is already appended here, unchanged"
                    elif [[ -n "$start" ]] && tail -c +"$(( start + 1 ))" "$final" | cmp -s -n "$(( old_size - start ))" - "$tmp"; then
                        truncate -s "$start" "$final"
                        cat "$tmp" >> "$final"
                        rm -f "$tmp"
                        echo -e "\n[OK] Fetched $filename from ${ssh_host} again, its appended copy grew on the host: that part replaced"
                    else
                        {
                            printf '\n\n'
                            echo "===== fetched again from ${ssh_host} at $(date '+%Y-%m-%d %H:%M:%S'): this copy did not contain the one above, so it is appended ====="
                            printf '\n'
                            cat "$tmp"
                        } >> "$final"
                        rm -f "$tmp"
                        echo -e "\n[OK] Fetched $filename from ${ssh_host} again, different content: appended to the existing file"
                    fi
                fi
                ;;
        esac
        rmdir "$tmp_dir"
        fix_permissions "$dest_dir" "$(basename "$final")" "$owner" "$mode"
        FETCHED_PATH="$final"
    }

    cleanup_old_files() {
        echo -e "\n[→] Cleaning up old local log & backup files..."
        find "$DEST_BACKUP_LOG"     -type f -name "*.log"    -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_BACKUP_FILE"    -type f -name "*.tar.gz" -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_DOCKER_LOG"     -type f -name "*.log"    -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_SYSTEM_LOG"     -type f -name "*.log"    -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_MAIN_LOG"       -type f -name "*.log"    -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_VPS_SYSTEM_LOG" -type f -name "*.log"    -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_DMZGW_SYSTEM_LOG" -type f -name "*.log"  -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_WAZUH_SYSTEM_LOG" -type f -name "*.log"  -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_PIHOLE_SYSTEM_LOG"  -type f -name "*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_PIHOLE_DOCKER_LOG"  -type f -name "*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_PIHOLE_GRAVITY_LOG" -type f -name "*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_NIDS_SYSTEM_LOG"    -type f -name "*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_PVE_SYSTEM_LOG"     -type f -name "*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_UNIFI_SYSTEM_LOG"   -type f -name "*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;
        find "$DEST_UNIFI_BACKUP" -type f -name "*.unifi" -mtime +$RETENTION_DAYS -exec rm -f {} \;

        find "$DEST_HETZNER_LOG_DIR" -type f -name "*.log" -mtime +$RETENTION_DAYS -exec rm -f {} \;
    }

    echo -e "\n[→] Fetching Vault VM backup + log files..."
    copy_file "$VM_USER" "$VM_HOST" "$VM_PORT" "$VM_SSH_KEY" "$REMOTE_BACKUP_LOG"  "$DEST_BACKUP_LOG"
    copy_file "$VM_USER" "$VM_HOST" "$VM_PORT" "$VM_SSH_KEY" "$REMOTE_BACKUP_FILE" "$DEST_BACKUP_FILE"
    BUNDLE_PATH="$FETCHED_PATH"
    copy_file "$VM_USER" "$VM_HOST" "$VM_PORT" "$VM_SSH_KEY" "$REMOTE_DOCKER_LOG"  "$DEST_DOCKER_LOG"
    copy_file "$VM_USER" "$VM_HOST" "$VM_PORT" "$VM_SSH_KEY" "$REMOTE_SYSTEM_LOG"  "$DEST_SYSTEM_LOG"
    copy_file "$VM_USER" "$VM_HOST" "$VM_PORT" "$VM_SSH_KEY" "$REMOTE_MAIN_LOG"    "$DEST_MAIN_LOG"

    echo -e "\n[→] Fetching VPS log files..."
    copy_file "$VPS_USER" "$VPS_HOST" "$VPS_PORT" "$VPS_SSH_KEY" "$REMOTE_VPS_SYSTEM_LOG" "$DEST_VPS_SYSTEM_LOG"

    echo -e "\n[→] Fetching dmz-gw log files..."
    copy_file "$DMZGW_USER" "$DMZGW_HOST" "$DMZGW_PORT" "$DMZGW_SSH_KEY" "$REMOTE_DMZGW_SYSTEM_LOG" "$DEST_DMZGW_SYSTEM_LOG"

    echo -e "\n[→] Fetching wazuh-home log files..."
    copy_file "$WAZUH_USER" "$WAZUH_HOST" "$WAZUH_PORT" "$WAZUH_SSH_KEY" "$REMOTE_WAZUH_SYSTEM_LOG" "$DEST_WAZUH_SYSTEM_LOG" "root:vms_group"

    echo -e "\n[→] Fetching Pi-hole VM log files..."
    copy_file "$PIHOLE_USER" "$PIHOLE_HOST" "$PIHOLE_PORT" "$PIHOLE_SSH_KEY" "$REMOTE_PIHOLE_SYSTEM_LOG"  "$DEST_PIHOLE_SYSTEM_LOG"  "root:vms_group"
    copy_file "$PIHOLE_USER" "$PIHOLE_HOST" "$PIHOLE_PORT" "$PIHOLE_SSH_KEY" "$REMOTE_PIHOLE_DOCKER_LOG"  "$DEST_PIHOLE_DOCKER_LOG"  "root:vms_group"
    copy_file "$PIHOLE_USER" "$PIHOLE_HOST" "$PIHOLE_PORT" "$PIHOLE_SSH_KEY" "$REMOTE_PIHOLE_GRAVITY_LOG" "$DEST_PIHOLE_GRAVITY_LOG" "root:vms_group"

    echo -e "\n[→] Fetching nids-home log files..."
    copy_file "$NIDS_USER" "$NIDS_HOST" "$NIDS_PORT" "$NIDS_SSH_KEY" "$REMOTE_NIDS_SYSTEM_LOG" "$DEST_NIDS_SYSTEM_LOG" "root:vms_group"

    echo -e "\n[→] Fetching pve-home log files..."
    copy_file "$PVE_USER" "$PVE_HOST" "$PVE_PORT" "$PVE_SSH_KEY" "$REMOTE_PVE_SYSTEM_LOG" "$DEST_PVE_SYSTEM_LOG" "root:vms_group"

    echo -e "\n[→] Fetching unifi-home log files..."
    copy_file "$UNIFI_USER" "$UNIFI_HOST" "$UNIFI_PORT" "$UNIFI_SSH_KEY" "$REMOTE_UNIFI_SYSTEM_LOG" "$DEST_UNIFI_SYSTEM_LOG" "root:vms_group"
    # UniFi System Backup: root only (the folder 700, the file 600)
    install -d -m 700 -o root -g root "$DEST_UNIFI_BACKUP"
    copy_file "$UNIFI_USER" "$UNIFI_HOST" "$UNIFI_PORT" "$UNIFI_SSH_KEY" "$REMOTE_UNIFI_OS_BACKUP" "$DEST_UNIFI_BACKUP" "root:root" "600"

    # The bundle copy_file just saved (vaultwarden-backup-bundle-DATE-HHMMSS.tar.gz)
    local_file_path="$BUNDLE_PATH"

    echo -e "\n[→] Preparing to upload backup to Hetzner Storage Box..."
    if [[ -z "$local_file_path" ]]; then
        echo -e "\n[ERROR] No backup bundle fetched today, nothing to upload. Skipping the upload and the cleanup."
    else

        echo -e "\n[→] Checking available space on Hetzner Storage Box..."
        remote_free_output=$(ssh -p $HETZNER_PORT -i "$HETZNER_KEY" ${HETZNER_USER}@${HETZNER_HOST} "df /")
        remote_free_kb=$(echo "$remote_free_output" | awk 'NR==2 {print $4}')

        local_file_bytes=$(stat -c%s "$local_file_path")
        local_file_kb=$(( (local_file_bytes + 1023) / 1024 ))

        echo "[DEBUG] Local file size: ${local_file_kb} KB"
        echo "[DEBUG] Remote free space: ${remote_free_kb} KB"

        if [[ $remote_free_kb -lt $local_file_kb ]]; then
            echo -e "\n[ERROR] Not enough space on Hetzner Storage Box. Skipping upload."
        else
            echo -e "\n[→] Uploading backup to Hetzner Storage Box..."
            rclone copy $local_file_path $RCLONE_PATH:$HETZNER_DEST_DIR --config "$rclone_config" --progress
            if [[ $? -eq 0 ]]; then
                echo "[OK] Uploaded backup to Hetzner: ${HETZNER_DEST_DIR}/$(basename "$local_file_path")"

                echo -e "\n[→] Cleaning up old backups on Hetzner (keeping latest $RETENTION_DAYS days)..."
                rclone delete --min-age ${RETENTION_DAYS}d $RCLONE_PATH:$HETZNER_DEST_DIR

                echo -e "\n[→] Cleaning up older files than $RETENTION_DAYS days..."
                cleanup_old_files
            else
                echo -e "\n[ERROR] Failed to upload backup to Hetzner, not deleting older backups in remote."
            fi
        fi
    fi

    echo -e "\n-----------------------------------------------------------"
    echo "Hetzner Upload Script finished at: $(date)"
    echo -e "-----------------------------------------------------------\n"

} >> "$LOG_FILE" 2>&1

# Set permissions on the log file
chown root:vms_group "$LOG_FILE"
chmod 644 "$LOG_FILE"
