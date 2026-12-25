# Automation scripts

[← Vaultwarden overview](../README.md)

Repo-side, the scripts are split by lifecycle and target user. On the VM, **`root_scripts/` and `setups_scripts/` deploy as they are under `/root/vault/`** (`/root/vault/root_scripts/`, `/root/vault/setups_scripts/`, root-owned, mode 700), with the backup-crypto material directly in `/root/vault/` next to them. `poduser_scripts/` deploys to `poduser`'s home. The TrueNAS script that pulls the backups has its own folder, [`truenas/`](../../truenas/README.md).

## **Recurring (root, nightly via cron)**

| Script | Purpose |
|--------|---------|
| **`main.sh`** | Orchestrator. The **only script cron invokes**. Acquires a flock to prevent overlapping runs, then calls each phase in order and narrates failures with `explain_exit_code`. Final `STATUS:` line summarises what succeeded. Also emits a machine-readable JSON `run` summary (rolled up from each phase's status line via `emit_run_summary`, needs `jq`; falls back to overall-status-only without it) **before** the reboot, which the Wazuh agent ships to the manager → a nightly #maintenance Discord report (green OK, or an @ on degraded/fail and whenever a container image was updated, listing old → new versions). |
| **`backup.sh`** | (1) Stops containers via `podman-compose down` (sqlite must be at rest before tar) → (2) `tar /srv/vw-data` into a root-only work folder (`/root/vault/.backup-work`, deleted however the script ends; only the finished, encrypted bundle goes to `/srv/backups`, which `fetcher` can read) → (3) age-encrypt with the recipient public key → (4) minisign-sign the encrypted archive → (5) bundles encrypted archive + age binaries (Linux+Windows) + minisign binaries (Linux+Windows) + manifest (no instructions: restores follow [`RESTORE.md`](../RESTORE.md)) → (6) cleans intermediates → (7) 30-day retention. **Failure aborts the whole orchestrator run**, no point updating a host whose data couldn't be captured. Exit codes 10–14. |
| **`docker-update.sh`** | Per-service podman image pulls with 3× retry, removes obsolete image IDs. Pull failures are logged but **non-fatal** (exit 0 so orchestrator continues). Exit code 20 only on compose-dir / stop-containers failure. |
| **`system-update.sh`** | `apt-get update / upgrade / dist-upgrade / autoremove`, ensures `unattended-upgrades` is installed + enabled, preserves `sshd_config` via `UCF_FORCE_CONFFOLD=1` on openssh-server upgrades (unattended reconfig could lock us out of the VM), and runs every upgrade with `--force-confdef --force-confold` so a locally edited config file is kept instead of stalling on dpkg's keep-or-replace prompt (the package's new version lands as `<file>.dpkg-dist`). Skips held packages and reports a newer `wazuh-agent` in the nightly report instead of installing it. Failures log-and-continue. Exit codes 30–33. |
| **`reboot.sh`** | **Always reboots** after safety gates pass (containers stopped + apt/dpkg lock free). The Debian `/var/run/reboot-required` flag misses reasons like "container image was updated", so the cycle unconditionally reboots instead. Exit code 40 if a safety gate blocks the reboot. |
| **`lib.sh`** | Shared library. Sourced by every phase script; never executed. Defines all readonly paths (auto-derived from where lib.sh sits), the `EXIT_CODE_DESC` associative array (single source of truth for non-zero codes), and helpers (`log`, `fail`, `warn`, `require_root`, `require_cmd`, `stop_containers`, `verify_age_prereqs`, `verify_minisign_prereqs`, `deadman_ping`, `explain_exit_code`, plus the maintenance-status helpers `emit_status` / `status_init` that append one JSON line per phase to `/srv/logs/status/`, printf-built so emitting never depends on `jq`). |

## **One-time (root, during VM rebuild + version bumps)**

| Script | Purpose |
|--------|---------|
| **`setup-age.sh`** | Pins [age](https://github.com/FiloSottile/age) binaries (Linux + Windows) from GitHub releases into `/srv/tools/age/<version>/`. `lib.sh` references the pinned path via `AGE_VERSION`. After running, bump the constant to activate. |
| **`setup-minisign.sh`** | Mirror of `setup-age.sh` for [minisign](https://github.com/jedisct1/minisign). Pins binaries into `/srv/tools/minisign/<version>/`. `lib.sh` references via `MINISIGN_VERSION`. |

**Note:** neither `age` nor `minisign` is added to `PATH`, callers must use the full `${AGE_BINARY}` / `${MINISIGN_BINARY}` paths (which `lib.sh` builds from `AGE_VERSION` / `MINISIGN_VERSION`). All scripts in `root_scripts/` already do this; humans running either tool by hand need to remember (e.g., `/srv/tools/age/v1.4.0/age -d ...`, `/srv/tools/minisign/2.0.1/minisign -V ...`).

Upstream signature verification of these downloads is **not yet implemented**, see `ideas.md` #8 for the planned approach (`gh attestation verify` is the leaning option).

## **Boot (poduser, via @reboot)**

| Script | Purpose |
|--------|---------|
| **`start-containers.sh`** | poduser's `@reboot` cron target. Waits for a default route + DNS resolution, then runs `podman-compose up -d --force-recreate`. Not called by `main.sh`; only by the poduser crontab. This is how containers come back up after the reboot triggered by `reboot.sh`. |

## **Shutdown (systemd unit)**

| File | Purpose |
|------|---------|
| **`vault-shutdown.service`** | The other half of `start-containers.sh`: a systemd unit (installed to `/etc/systemd/system/`) that runs `podman-compose down` as poduser on **every shutdown or reboot** of the VM (the Proxmox Shutdown button via the QEMU guest agent, `sudo reboot`, `reboot.sh`). Ordered to stop before poduser's systemd manager, while the containers still have somewhere to be stopped from. Without it, nothing owns the cron-started containers and a shutdown SIGTERMs them all at once. On the nightly reboot `backup.sh` has already stopped the stack. Logs to the journal, not to the maintenance logs. The `down` output is filed under podman's own scopes rather than the unit, so view the whole sequence with `journalctl -b -1 | grep -E "vault-shutdown|podman-compose\[|Stopping user@1001"`. Install steps in [`REBUILD.md`](../REBUILD.md) Phase 14. |

## **Off-site replication (TrueNAS, via cron)**

| Script | Purpose |
|--------|---------|
| **[`truenas-script.sh`](../../truenas/README.md)** | Runs on TrueNAS (not the VM). Pulls daily encrypted bundles + all four phase logs from the VM via `scp`, then pushes a copy to the **Hetzner Storage Box** via rclone. Local backups on TrueNAS + cloud backups on Hetzner. It also pulls the other hosts' logs, see its README. |

**Why a dedicated `fetcher` user on the VM (and not just root):** the scp source is a purpose-built unprivileged account called `fetcher`. The backup bundle directory (`/srv/backups/`) and the four phase-log directories (`/srv/logs/{main,backup,docker,system}/`) have their ownership / group set so `fetcher` can read exactly those paths, nothing else on the VM is reachable to that user. Credential hardening mirrors the [`poduser`](deployment.md#-container-startup-and-podman-user-configuration) pattern:

- **Not in the `sudo` group**, even with the SSH key, `fetcher` cannot escalate. No root-level commands, no service control, no package install.
- **SSH key auth only, passwords disabled at the daemon level.** `sshd_config` enforces `PasswordAuthentication no` globally, and `fetcher`'s password is locked anyway (`passwd -l`, since 2026-12-10; key logins still work because with `UsePAM yes` sshd leaves the lock check to PAM, which only checks expiry). `fetcher` is also explicitly listed under `AllowUsers` in sshd, so the daemon doesn't reject the connection on principle. The matching private key (`/root/.ssh/fetcher_vault_ecdsa521`, ECDSA P-521 since 2026-12-10) lives on TrueNAS, root-readable only.
- **The key only works from TrueNAS, and only for file copies.** Its `authorized_keys` line is `from="<truenas_ip>",restrict ecdsa-sha2-nistp521 <key> ...`: `from=` refuses the key from any other source address, `restrict` turns off port / agent / X11 forwarding, the PTY and `~/.ssh/rc` for it.
- **SFTP only, no shell.** The very end of `/etc/ssh/sshd_config` has `Match User fetcher` with `ForceCommand internal-sftp` (+ `AllowTcpForwarding no`, `X11Forwarding no`), so whatever the client asks for, sshd runs its built-in SFTP server. A shell login gets "This service allows sftp connections only." and is closed. Full block in [REBUILD.md](../REBUILD.md) Phase 2.
- **`scp` keeps working because it runs over SFTP.** OpenSSH 9.0+ `scp` uses the SFTP protocol by default, which is exactly what `internal-sftp` serves; `truenas-script.sh` uses plain `scp` for that reason. **Never add `-O`** to those scp calls: `-O` switches back to the legacy scp protocol, which runs `scp` as a remote command, and the ForceCommand refuses that.
- **Read-only on the data it serves**, `fetcher` can read `/srv/backups/` and `/srv/logs/`, but cannot write to them, modify them, or reach `/srv/vw-data/`, `/srv/vw-logs/`, the compose files, or anything under `/root/`.
- **Still a standard `/bin/bash` shell in `/etc/passwd`.** It's never reached: ForceCommand runs before the login shell would. Forcing `/usr/sbin/nologin` instead gains nothing on top and breaks things on some setups, the lockdown is at the SSH daemon (no password auth, AllowUsers, ForceCommand) and at the filesystem (no sudo, read-only data scope), not at the shell.

So if the TrueNAS-side private key is ever stolen, it's useless from anywhere but TrueNAS's address, and even there the blast radius is "an attacker can pull the same encrypted bundles + logs the legitimate process pulls." They get nothing they couldn't already get by stealing the bundles directly off TrueNAS or Hetzner, and crucially, they cannot use the foothold to pivot anywhere else on the Vaultwarden VM.

## **Policy summary**

* **Backup failure aborts the whole nightly run**, no point updating a host you couldn't snapshot
* **Image-update + system-update failures log-and-continue**, retry tomorrow
* **Reboot is unconditional** if both safety gates pass (containers stopped + apt/dpkg lock free)
* The `STATUS:` line at the end of each `main.sh` run summarises what succeeded (`OK` / `DOCKER_UPDATE_FAILED_BACKUP_OK` / etc.)
* Human-readable logs land at `/srv/logs/{main,backup,docker,system}/` with 30-day retention; a machine-readable JSON status log lands at `/srv/logs/status/vault-maint-status.jsonl` (a single file, rotated host-side by logrotate copytruncate), which Wazuh tails for the nightly #maintenance Discord report. `DEADMAN_URL` stays as the independent external "did it run at all" net (the Discord summary fires when a run completes; it can't catch a run that never happened)

Only `main.sh` goes in cron, never schedule phase scripts independently. They depend on the orchestrator's locking and ordering.
