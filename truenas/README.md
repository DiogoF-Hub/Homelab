# TrueNAS

`truenas-home` is the homelab's storage: a TrueNAS SCALE VM (the Linux-based edition, called TrueNAS Community Edition since 25.04; not CORE, the FreeBSD-based one) on the [Proxmox host](../proxmox/README.md) with 16 GB RAM, and two 4 TB HDDs (Seagate IronWolf) in a ZFS mirror (RAID1). The disks are passed through to the VM ([how to pass physical disks through to a Proxmox VM](https://dannyda.com/2020/08/26/how-to-passthrough-hdd-ssd-physical-disks-to-vm-on-proxmox-vepve/)), so ZFS sees them directly and they never touch the host's own pool. Proxmox starts it first and stops it last, because it holds the storage and Forgejo.

It's my NAS in general, not only the homelab's backup target: besides the homelab shares below, it holds my own SMB shares, which stay private and aren't described here.

## What runs on it

| What | Notes |
|---|---|
| **SMB shares `Logs` and `Backups`** | Where every host's nightly logs and the backups land (pulled by the script below). I open them from Windows with my own user, a member of `vms_group`: the files are `root:vms_group`, `644`. SMB encryption is required for every client, and the `Logs` share keeps deleted files in a recycle bin. No host mounts a share any more: TrueNAS pulls everything. |
| **Forgejo** (TrueNAS app) | A private git server. OPNsense's `os-git-backup` plugin pushes every config change to a private repo there ([`opnsense/README.md`](../opnsense/README.md)); it stays off GitHub because `config.xml` holds secrets (VPN keys). |
| **Tailscale** | Remote access. Tagged `tag:nas` in the tailnet policy, so only my personal devices can reach it, and it can't open connections to anything itself. |
| **Homelab root CA** | The web UI certificates of the homelab are made here, with the [HTTPS Generator](../https-generator/README.md). |
| **The pull script** | `truenas-script.sh`, see [below](#the-pull-script). |

## Its own SSH

The Linux hosts all run the same three SSH lines (see [SSH on every host](../README.md#-ssh-on-every-host-post-quantum-since-2026-12-10)). TrueNAS can't take them as files: it rebuilds its `sshd_config` and writes its host keys from its own database at every start, so everything is set in the web UI (**System > Services > SSH**, **Credentials > Users > root**), never in the files.

Set up on 2026-12-10, on TrueNAS 25.04.2.6, which ships OpenSSH 9.2. The choices below follow from what that OpenSSH version supports, so look at them again when a TrueNAS update brings a newer one:

| Setting | Value | Why |
|---|---|---|
| TCP Port | `2222` | the same port as every host |
| Password Login Groups | empty | with `root` in it, root could log in with a password (a `Match Group` block), even with password authentication off |
| Allow Password Authentication | off | |
| Weak Ciphers | empty | it had `NONE` (no encryption for bulk data) and `AES128-CBC`. The GUI shows a stored `NONE` as "None", which looks like an empty field: check with `midclt call ssh.config`, clear with `midclt call ssh.update '{"weak_ciphers": []}'` |
| Auxiliary Parameters | see below | appended to the generated file (no `Match` block left, so they apply to everything) |
| root > Authorized Keys | the Termius ECDSA P-521 key | TrueNAS writes `/root/.ssh/authorized_keys` from this field, so Termius's *Export to host* would be overwritten |

```
KexAlgorithms sntrup761x25519-sha512@openssh.com,ecdh-sha2-nistp521,ecdh-sha2-nistp384
HostKeyAlgorithms rsa-sha2-512,rsa-sha2-256
PubkeyAcceptedAlgorithms ecdsa-sha2-nistp521
```

* **Key exchange:** OpenSSH 9.2 has no ML-KEM, and Termius has no sntrup761 (with only sntrup761 its handshake fails with "Unable to exchange encryption keys"). So sntrup761 stays for OpenSSH clients and Termius falls back to ECDH on P-521 / P-384, the curves the advisory accepts. Not post-quantum for Termius until a TrueNAS update brings OpenSSH 9.9 or newer: then swap the line for the hosts' `mlkem768x25519-sha256,...`.
* **Host key:** RSA-3072 (`SHA256:PIOJvhEh...`), not flagged by the advisory. A hand-made P-384 key would be overwritten from the database at the next start, and a separate file in `/etc` doesn't survive a TrueNAS update (sshd would then have no host key and not start).
* **Check** (TrueNAS shell): `sshd -T | grep -E '^(kexalgorithms|hostkeyalgorithms|pubkeyacceptedalgorithms|ciphers) '`
* **As a client** (the pull script): its OpenSSH 9.2 only knows the post-quantum key exchange under the name `sntrup761x25519-sha512@openssh.com`, which is why every host's `KexAlgorithms` keeps that name. It learns each host key by hand, never by a blind accept: see [SSH on every host](../README.md#-ssh-on-every-host-post-quantum-since-2026-12-10), which also has a one-line check of every pull.

## The pull script

[`truenas-script.sh`](truenas-script.sh) runs every morning. It pulls each host's nightly logs (and the backups) as the SFTP-only `fetcher` user, then copies the Vault VM's encrypted backup bundle to a Hetzner Storage Box.

| Host | What it pulls | Lands in |
|---|---|---|
| Vault VM | the encrypted backup bundle, and its four nightly logs (main, backup, docker, system) | `Backups/vaultwarden`, `Logs/vaultwarden/{main,backup,docker,system}` |
| edge VPS | its nightly update log | `Logs/vaultwarden/vps/system` |
| dmz-gw | its nightly update log | `Logs/vaultwarden/dmz-gw/system` |
| wazuh-home | its nightly update log | `Logs/wazuh/system` |
| LAN Pi-hole VM | its system, docker and gravity logs | `Logs/pihole/{system,docker,gravity}` |
| nids-home | its nightly update log | `Logs/nids/system` |
| pve-home | its nightly update-check log | `Logs/pve/system` |
| unifi-home | its nightly update log, and the UniFi System Backup | `Logs/unifi/system`, `Backups/unifi` (root only, `700`/`600`: it holds the Wi-Fi passwords) |

* **Never loses what is already there.** A log that's already on TrueNAS is kept when it's the same, replaced when the new copy starts with it (the host appended to it), and otherwise the new copy goes below the old one after a separator line. A backup bundle is saved with its own time in the name (`vaultwarden-backup-bundle-YYYY-MM-DD-HHMMSS.tar.gz`), so a second bundle on the same day gets its own file. A missing file is skipped (`[SKIP]`), not an error.
* **Off-site:** the day's bundle goes to the Storage Box with rclone (remote `hetzner_box`), after a free-space check; the upload log is in `Logs/vaultwarden/Hetzner`. No bundle that day: no upload.
* **Retention:** 90 days, on TrueNAS and on the Storage Box. Old files are only deleted after a successful upload.
* **Snapshots of the Storage Box** (since 2026-12-25): that cleanup means TrueNAS may delete on the Storage Box, so a hacked TrueNAS could wipe the off-site copy too. Automatic snapshots are on in the Hetzner Console (Storage Box > Snapshots): weekly, Sunday 10:00 UTC (after the upload), the newest 10 are kept, so about 10 weeks to notice. Weekly instead of daily on purpose: 10 daily ones only go back 10 days, and the Vault VM has the last 30 bundles itself. The Storage Box login can read them (`/home/.zfs/snapshot`) but not change them, tested from TrueNAS (`Permission denied`). To get one file back, copy it out of there; restoring a whole snapshot in the Console deletes everything newer, newer snapshots included.
* **Plain `scp`, never `scp -O`:** OpenSSH 9.0+ `scp` talks SFTP, the only thing `fetcher` may use. Why `fetcher` can't do anything else (SFTP only, the key only works from TrueNAS, read-only on what it serves) is explained for the Vault VM in [`vaultwarden/docs/automation.md`](../vaultwarden/docs/automation.md#off-site-replication-truenas-via-cron); every host has the same setup, described in its own README.

### Files

| Repo file | On TrueNAS |
|---|---|
| [`truenas-script.sh`](truenas-script.sh) | `/root/truenas-script.sh`, `700`, root |
| [`truenas-script.env.example`](truenas-script.env.example) | `/root/truenas-script.env`, `600`, filled in with the hosts, ports, key files and the Storage Box account. Never in the repo (`.gitignore`), so the script itself is the same on TrueNAS and in the repo |

It runs as a TrueNAS cron job (**System > Advanced Settings > Cron Jobs**) at 05:45, after the Vault VM's 05:35 backup run.
