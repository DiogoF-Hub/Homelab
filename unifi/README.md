# UniFi controller (unifi-home)

A Debian 13 VM in the management VLAN (20) running **UniFi OS Server**, Ubiquiti's self-hosted controller, for the two U7 Pro access points (see [Access points](#access-points)). Adopted APs keep working when the controller is down; it's needed for changes, stats and adoption. Its activity log goes to Wazuh as CEF syslog (UDP 5140), see [Wazuh: agent and syslog](#wazuh-agent-and-syslog).

## VM

| Setting | Value | Why |
|---|---|---|
| Proxmox name | `Unifi-Controller` | |
| CPU | 2 cores, type `x86-64-v3` | UniFi Network runs on MongoDB, which needs AVX. The Proxmox default `x86-64-v2-AES` hides it and the controller wouldn't start. `host` also works; v3 stays portable. A note on the VM says so. |
| Memory | 4096 MB, ballooning left on | minimum = maximum, so nothing is ever reclaimed; the balloon device only reports real usage |
| Disk | 60 GB, Discard + SSD emulation, cache default | |
| Network | `vmbr0`, VLAN tag 20, VirtIO | |
| CPU affinity | `0-16,18-34` | off the Vault VM's core, like every other VM ([`../proxmox/cpu-affinity.md`](../proxmox/cpu-affinity.md)) |
| Start at boot | yes, order 6 | last up, first down; nothing depends on it ([`../proxmox/README.md`](../proxmox/README.md#vm-start-and-shutdown-order)) |

Debian netinst, guided partitioning (one partition + swap), only SSH server and standard utilities, guest agent installed. Apt sources on https.

## Network

`192.168.20.11`, `unifi-home`, from a static mapping on VLANMGMT (DNS field empty, so it gets the scope's Pi-hole). OPNsense:

| What | Alias / rule |
|---|---|
| Admin access from my devices | `UNIFI_Admin_Ports` (11443, 2222), VLANLAN rule `Diogo_Devices` → `UNIFI` above the block rule. Tailscale through `Admin_Nets`. |
| Internet (updates, UniFi) | `UNIFI` is in `MGMT_Internet_Hosts` |
| APs | `U7_PRO_1` / `U7_PRO_2` (`.31` / `.32`), in `MGMT_Internet_Hosts` so they can download firmware; they still can't reach other private ranges (the RFC1918 block comes first) |
| APs ping their gateway | VLANMGMT rule `APs` → VLANMGMT net, ICMP, "Allow UniFi APs to ping", above the block rule: the APs ping `192.168.20.1` and the RFC1918 block stopped that |
| DNS, NTP | the VLANMGMT rules every VLAN 20 host uses |
| Wazuh agent | `MGMT_Wazuh_Agents` (`PVE`, `UNIFI`) is the source of the VLANMGMT agent rule |
| Syslog to Wazuh | VLANMGMT rule `UNIFI` → `WAZUH` UDP 5140, above the block rule: the controller's activity log (CEF), see [Wazuh: agent and syslog](#wazuh-agent-and-syslog) |
| AP syslog to Wazuh | VLANMGMT rule `APs` → `WAZUH` UDP 5140, above the block rule: the APs' own log, only wrong Wi-Fi passwords are kept |
| TrueNAS log pull | `UNIFI` is in `Fetch_Hosts` |

The APs sit in VLAN 20 too, so inform, STUN and discovery never cross the firewall.

## UniFi OS Server

UniFi OS Server, installed with Ubiquiti's Linux installer:

```bash
sudo apt-get install -y podman slirp4netns
```
```bash
chmod +x uos-installer && sudo ./uos-installer
```

It runs as rootless Podman under its own `uosserver` user (linger on), started by `uosserver.service`; `uosserver-updater.service` applies UniFi's own updates. `uniadmin` is in the `uosserver` group, so `uosserver status`, `uosserver -V` and `uosserver shell` work without sudo. The installer adds `/etc/sysctl.d/99-uosserver.conf` (`ping_group_range`); our sysctl file leaves it alone.

Web UI: `https://192.168.20.11:11443`.

| Port | What | UFW |
|---|---|---|
| 11443/tcp | web UI | anywhere (OPNsense limits who gets there) |
| 8080/tcp | device inform | VLAN 20 only |
| 3478/udp | STUN | VLAN 20 only |
| 10001/udp | device discovery | VLAN 20 only |
| 6789, 5514/udp, 8444, 8880-8882, 5671, 9543, 28082, 10003/udp | speed test, device syslog, guest portal, internal services | closed |

Podman's pasta listens on normal host sockets, so (unlike Docker) UFW really filters these ports.

## Updates

| Part | Updated by |
|---|---|
| Debian, kernel, Podman | [`main.sh`](main.sh), nightly at 04:00 |
| UniFi OS Server | automatic update in the UniFi UI (Control Plane), daily 02:00, applied by `uosserver-updater` |
| UniFi Network | automatic update in the UniFi UI, daily 03:00 |
| AP firmware | automatic device updates in UniFi Network, daily 05:00 |

The UniFi times stay clear of `main.sh` at 04:00 (it may reboot the VM) and of the Pi-hole's own run at 04:15-04:30: the Pi-hole is the controller's only DNS server, so a download in that window could fail.

`main.sh` never touches UniFi. It reports both versions every night, and `old → new` (with an @) the night after an automatic update, so the Discord report shows whether they happen. It can't see the AP firmware, so an AP update gets its own message in the same channel, right when it happens (from the controller's log, through Wazuh). It also checks that `uosserver` is running and the UI answers. A controller that's down is degraded, not a fail.

**Reboot after every upgrade** (stricter than the other hosts): the container keeps running on the podman, conmon, crun and pasta it started with, and nothing restarts it after those are upgraded (rootless Podman has no daemon, needrestart doesn't look inside). So `main.sh` reboots whenever it upgraded at least one package; nights with nothing to install don't reboot. The APs keep working while the controller is down, and the stop-order drop-in makes the shutdown clean. Logs in `/srv/logs/system` (30 days), status line in `/var/log/maint-status.jsonl`, report in the UniFi category's #maintenance (webhook key `maintenance-unifi`).

## UniFi settings

| Where | Setting |
|---|---|
| Control Plane > Console | Remote Access off, Analytics off, Email Services off; local Super Admin under People; certificate uploaded (see Certificate) |
| System | Country Luxembourg, Network Discovery on, device NTP `192.168.20.1` (OPNsense, the only server), device SSH credentials (own user, password in Bitwarden, an RSA-4096 key from Termius: UniFi only takes `ssh-rsa` or `ssh-ed25519`, and Ed25519 is flagged by the NSA post-quantum advisory) |
| Networks | `Default` (VLAN 1 = untagged = VLAN 20 on the AP ports), `Home` VLAN 10, `Guest` VLAN 80; all Third-party Gateway (OPNsense does IPs and DHCP). DHCP Guarding on, trusted server `192.168.173.1` (Home) / `192.168.80.1` (Guest), so a client can't act as a DHCP server. Plus one IoT network per IoT device, `IoT 200` to `IoT 209` (VLAN 200-209, `192.168.2xx.0/24`), same setup, each trusting its own OPNsense gateway (`192.168.2xx.1`); only the ones in use exist |
| WiFi, Home SSID | network Home, WPA3 (PMF required), 2.4 + 5 + 6 GHz, Fast Roaming, Band Steering, BSS Transition |
| WiFi, Guest SSID | network Guest, WPA2/WPA3 (PMF optional, for any guest device), 2.4 + 5 + 6 GHz, Client Device Isolation |
| WiFi, IoT SSID | the idea: **every IoT device alone in its own VLAN** (one from 200-209), all on one SSID. **Private Pre-Shared Keys** (PPSK) on: one password per IoT VLAN, and the password a device joins with decides which VLAN it lands in, so it can't see the other IoT devices or anything else. A new device = a new VLAN + a new key. 2.4 GHz only (what most IoT devices support, and it reaches further). PPSK needs WPA2, so PMF is disabled; it works fine with a third-party gateway. Never leave a key on `Native Network`, that's the management VLAN. Fast Roaming off, Client Device Isolation on, "Lock 2.4 GHz to Channel 6" off (it changes the 2.4 GHz radio of every AP, for every SSID) |
| WiFi, global | Channel Plan: 2.4 GHz only 1, 6, 11 (the rest excluded), 5 GHz 36-112 and 132-140: 116-128 excluded (weather radar, see [5 GHz channels and weather radar](#5-ghz-channels-and-weather-radar)), 144 and up not allowed in LU. Default WiFi Speeds Custom: 2.4 GHz 20 MHz, 5 GHz 80 MHz, 6 GHz 160 MHz; Extended 5 GHz Spectrum (DFS) on; Extend 6 GHz non-PSC channel use off (the APs stay on PSC channels, which clients find fastest); Wireless Meshing off (both APs wired); UniFi Auto-Link off |
| SafeOps | Channel AI Optimization on (2.4 + 5 GHz, nightly at 3 AM, picks the AP channels); Device Auto-Recovery on (heartbeat 1 min, silence threshold 15 min); Auto STP Edge off (the switches are third-party) |
| CyberSecure > Traffic Logging | Activity Logging (Syslog) = SIEM Server `192.168.30.2:5140`, all categories: the activity log goes to Wazuh, important events to #unifi (field by field: [`../wazuh/unifi/`](../wazuh/unifi/README.md#1-unifi-send-the-activity-log)) |

### 5 GHz channels and weather radar

![5 GHz channel plan: 116-128 excluded because they touch the 5600-5650 MHz weather radar band](channel-plan.svg)

A wide channel is several 20 MHz channels side by side: 40 MHz is two, 80 MHz is four. If any part of it touches **5600-5650 MHz** (weather radar), the AP must listen for **10 minutes** before it can transmit, instead of 1 minute on the other radar (DFS) channels. Its 5 GHz radio is off meanwhile (2.4 GHz stays up), after every reboot, firmware update or channel change. Real weather radars transmit there too, so an AP on those channels is also more likely to detect one and have to move.

So **116, 120, 124 and 128** are excluded in the Channel Plan. 116 alone doesn't touch the band, but every 40 or 80 MHz block that contains it also contains 120, and the UI only marks a wide block as excluded once all its 20 MHz channels are. At 80 MHz, Channel AI picks from **36-48** (no radar check), **52-64** and **100-112** (1-minute check). 132-140 is only usable at 20 or 40 MHz, because 144 and up are not allowed in LU.

### Windows and 6 GHz

Windows can stay on a good 5 GHz link instead of moving to 6 GHz by itself. On my Windows devices the Wi-Fi driver's **Preferred Band** is set to 6 GHz, with a command like this in an admin PowerShell (the Wi-Fi drops for a few seconds):

```powershell
Set-NetAdapterAdvancedProperty -Name 'Wi-Fi' -DisplayName 'Preferred Band' -DisplayValue '4. Prefer 6GHz band'
```

The names follow the driver and its language (these are Intel's, in English), so list them first with `Get-NetAdapterAdvancedProperty -Name 'Wi-Fi' | Format-List -Property DisplayName, DisplayValue, ValidDisplayValues`. It's a preference, not a lock: where 6 GHz is weak, the driver can still pick 5 GHz.

## Access points

Two **[UniFi U7 Pro](https://eu.store.ui.com/eu/en/category/wifi-flagship/products/u7-pro?variant=u7-pro)** (Wi-Fi 7, 2.4 / 5 / 6 GHz, 2.5 GbE uplink), both wired (no meshing):

- **AP1** on switch 2, `192.168.20.31` (alias `U7_PRO_1`)
- **AP2** on switch 3, `192.168.20.32` (alias `U7_PRO_2`)

Both addresses are static mappings on VLANMGMT. The switches have no PoE, so each AP gets its power from its own **[UniFi 2.5G PoE+ Adapter (30W)](https://eu.store.ui.com/eu/en/category/accessories-poe-power/collections/pro-store-poe-and-power-adapters/products/uacc-poe-plus-2-5g?variant=uacc-poeplus-2dot5g-eu)** between the switch and the AP: the adapter's **LAN** port goes to the switch and its **PoE** port to the AP, so the link stays 2.5 GbE end to end.

The APs' switch ports: untagged + PVID **20** (the AP's own address), tagged **10** (Home SSID), **80** (Guest SSID) and the IoT VLANs in use from 200-209 (IoT SSID). The APs are adopted over L2 (same VLAN as the controller), so no Inform Host override is needed. Each AP has its own name in UniFi, so a "device offline" or "back online" ping in #unifi says which one (see [What reaches Discord](../wazuh/unifi/README.md#what-reaches-discord)).

Radios on Auto: Channel AI picks the 2.4 and 5 GHz channels every night at 3 AM, and the two APs use different channels on every band. Firmware updates itself (see [Updates](#updates)).

## Clean shutdown

[`uosserver-stop-order.conf`](uosserver-stop-order.conf) → `/etc/systemd/system/uosserver.service.d/stop-order.conf`, then `sudo systemctl daemon-reload`.

Ubiquiti's unit only orders itself after `user-runtime-dir@1001`, so on a shutdown systemd stopped `uosserver.service` and the uosserver user's systemd (`user@1001.service`) at the same time: `uosserver-service` started a clean `podman stop`, and 10 s later the user manager SIGKILLed the whole container, MongoDB included. The drop-in adds `After=user@1001.service`, so uosserver stops first. Tested: the container stops by itself in about 14 s, MongoDB logs `shutting down with code:0`, no SIGKILL lines.

Check after a shutdown:

```bash
sudo journalctl -b -1 --no-pager | grep -i -E "timed out|SIGKILL"
```

## Certificate

The web UI certificate is signed by the homelab root CA, made on TrueNAS with `generate_cert.sh unifi-home --no-tailnet --ip 192.168.20.11 --key rsa` ([`../https-generator/`](../https-generator/)), uploaded in **Settings > Control Plane > Console > Certificates**.

## Backups

`main.sh` makes a backup every night, before it upgrades anything, into `/srv/backups/unifi` (root:fetcher 750, files 640, the newest 7 kept there). TrueNAS pulls it into `/mnt/Main/Backups/unifi` (root only, 700/600, 90 days): it holds the Wi-Fi passwords and the device SSH login.

| File | What | How |
|---|---|---|
| `unifi-os-backup-DATE.unifi` | Full System Backup: UniFi OS + Network, users, settings. Encrypted, opens only in UniFi | Local API as `svc-backup`: `POST /api/auth/login`, then `GET /api/backup/download` (the same call as Control Plane > Backups > Download) |

A failed or missing backup makes the run degraded, so the report pings.

**`svc-backup` account** (People > Admins): local access only, **Super Admin** (View Only gets `403 ACTION_FORBIDDEN` on the download), no MFA, password in Bitwarden. Its login is in `/root/unifi/backup.env` (600, root; template [`backup.env.example`](backup.env.example)), read by `main.sh`, never sourced.

```bash
sudo install -m 600 /dev/null /root/unifi/backup.env
```

```bash
sudo nano /root/unifi/backup.env
```

**Restore**: new VM per this README, install UniFi OS Server, then Settings > Control Plane > Backups > **Upload & Restore** with the newest `.unifi`. The APs reconnect by themselves.

## Host hardening

The same set as every other host, files in [`host-hardening/`](host-hardening/), all deployed as full files:

| File | Deployed to |
|---|---|
| `disable-algif.conf`, `dirtyfrag.conf`, `pintheft.conf`, `disable-sctp.conf`, `attack-surface.conf` | `/etc/modprobe.d/` (80 `install` lines), then `sudo update-initramfs -u` |
| `sysctl-unifi.conf` | `/etc/sysctl.d/90-attack-surface.conf` (io_uring off; user namespaces stay on for rootless Podman) |
| `sudoers-hardening` | `/etc/sudoers.d/50-hardening` (0440, checked with `visudo -cf` first) |
| `logrotate-sudo-log` | `/etc/logrotate.d/sudo-log` |
| `sshd_config-unifi` | `/etc/ssh/sshd_config`: port 2222, keys only, `AllowUsers uniadmin fetcher`, fetcher SFTP only |
| `jail-unifi.local` | `/etc/fail2ban/jail.local`: sshd jail on 2222, reads `/var/log/auth.log` (rsyslog installed for it) |

Also: `/dev/shm` mounted `noexec,nosuid,nodev` (fstab line `tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0`, the installer's cdrom line commented out), `libpam-tmpdir`, `debsums`, `debsecan` (pulls in exim4, loopback only), `needrestart`.

UFW: deny in, allow out; 2222 and 11443 from anywhere, 8080, 3478/udp and 10001/udp from `192.168.20.0/24`.

## Wazuh: agent and syslog

Agent `unifi-home` (same version as the manager), installed with the dashboard's `dpkg -i` command, enrolled with the password in `/var/ossec/etc/authd.pass` (640 root:wazuh, deleted after), Wazuh apt repo added and `apt-mark hold wazuh-agent`. [`agent-localfile.xml`](agent-localfile.xml) appended to `ossec.conf`: `fail2ban.log` and `maint-status.jsonl`.

UniFi's own events don't go through the agent: the controller sends them as CEF syslog straight to wazuh-home (UDP 5140, VLANMGMT rule `UNIFI` → `WAZUH`), see [`../wazuh/unifi/README.md`](../wazuh/unifi/README.md). The APs send their own log to the same port (they use the same SIEM setting), where only wrong Wi-Fi passwords are kept.

**Discord notifications:** the important ones are posted to #unifi (device offline and back online, failed update, AP underpowered, a client kicked off over and over, a wrong Wi-Fi password 3 times). AP firmware updates go to #maintenance. The full list, and what stays in the dashboard, is in [What reaches Discord](../wazuh/unifi/README.md#what-reaches-discord).

## TrueNAS pull

`fetcher` (SFTP only, out of the `users` group), key `from="192.168.173.7",restrict`, private key on TrueNAS as `/root/.ssh/fetcher_unifi_ecdsa521` (ECDSA P-521; post-quantum SSH like every host, see the root README). `truenas-script.sh` pulls `system-autoupdate-DATE.log` into `/mnt/Main/Logs/unifi/system` and the System Backup into `/mnt/Main/Backups/unifi` (`UNIFI_*` in `truenas-script.env`).

## Files

| File | Deployed to |
|---|---|
| [`main.sh`](main.sh) | `/root/unifi/main.sh` (700, root) |
| [`channel-plan.svg`](channel-plan.svg) | not deployed: the picture in 5 GHz channels and weather radar |
| [`backup.env.example`](backup.env.example) | template for `/root/unifi/backup.env` (600, root, never committed) |
| [`root_crontab.txt`](root_crontab.txt) | root's crontab (04:00) |
| [`logrotate-maint-status`](logrotate-maint-status) | `/etc/logrotate.d/maint-status` |
| [`agent-localfile.xml`](agent-localfile.xml) | appended to `/var/ossec/etc/ossec.conf` |
| [`uosserver-stop-order.conf`](uosserver-stop-order.conf) | `/etc/systemd/system/uosserver.service.d/stop-order.conf` |
| [`host-hardening/`](host-hardening/) | see Host hardening |
