# UniFi controller (unifi-home)

A Debian 13 VM in the management VLAN (20) running **UniFi OS Server**, Ubiquiti's self-hosted controller, for the U7 access points. Adopted APs keep working when the controller is down; it's needed for changes, stats and adoption. Its activity log goes to Wazuh as CEF syslog (UDP 5140), see [Wazuh: agent and syslog](#wazuh-agent-and-syslog).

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
| DNS, NTP | the VLANMGMT rules every VLAN 20 host uses |
| Wazuh agent | `MGMT_Wazuh_Agents` (`PVE`, `UNIFI`) is the source of the VLANMGMT agent rule |
| Syslog to Wazuh | VLANMGMT rule `UNIFI` → `WAZUH` UDP 5140, above the block rule: the controller's activity log (CEF), see [Wazuh: agent and syslog](#wazuh-agent-and-syslog) |
| TrueNAS log pull | `UNIFI` is in `Fetch_Hosts` |

The APs sit in VLAN 20 too, so inform, STUN and discovery never cross the firewall.

## UniFi OS Server

Installed with Ubiquiti's Linux installer (UniFi OS Server 5.1.42):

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

`main.sh` never touches UniFi. It reports both versions every night, and `old → new` (with an @) the night after an automatic update, so the Discord report shows whether they happen. It also checks that `uosserver` is running and the UI answers. A controller that's down is degraded, not a fail.

**Reboot after every upgrade** (stricter than the other hosts, decided 2026-12-01): the container keeps running on the podman, conmon, crun and pasta it started with, and nothing restarts it after those are upgraded (rootless Podman has no daemon, needrestart doesn't look inside). So `main.sh` reboots whenever it upgraded at least one package; nights with nothing to install don't reboot. The APs keep working while the controller is down, and the stop-order drop-in makes the shutdown clean. Logs in `/srv/logs/system` (30 days), status line in `/var/log/maint-status.jsonl`, report in the UniFi category's #maintenance (webhook key `maintenance-unifi`).

## UniFi settings

Set before the APs arrived (2026-12-02), so adopting them is enough:

| Where | Setting |
|---|---|
| Control Plane > Console | Remote Access off, Analytics off, Email Services off; local Super Admin under People; certificate uploaded (see Certificate) |
| System | Country Luxembourg, Network Discovery on, device NTP `192.168.20.1` (OPNsense, the only server), device SSH credentials (own user, password in Bitwarden, an RSA-4096 key from Termius since 2026-12-10: UniFi only takes `ssh-rsa` or `ssh-ed25519`, and Ed25519 is flagged by the NSA post-quantum advisory) |
| Networks | `Default` (VLAN 1 = untagged = VLAN 20 on the AP ports), `Home` VLAN 10, `Guest` VLAN 80; all Third-party Gateway (OPNsense does IPs and DHCP). DHCP Guarding on, trusted server `192.168.173.1` (Home) / `192.168.80.1` (Guest), so a client can't act as a DHCP server |
| WiFi, Home SSID | network Home, WPA3 (PMF required), 2.4 + 5 GHz, Fast Roaming, Band Steering, BSS Transition |
| WiFi, Guest SSID | network Guest, WPA2/WPA3 (PMF optional, for any guest device), 2.4 + 5 GHz, Client Device Isolation |
| WiFi, global | Channel Plan: 2.4 GHz only 1, 6, 11 (the rest excluded), 5 GHz 36-112 and 132-140: 116-128 excluded (weather radar, see [5 GHz channels and weather radar](#5-ghz-channels-and-weather-radar)), 144 and up not allowed in LU. Default WiFi Speeds Custom: 2.4 GHz 20 MHz, 5 GHz 80 MHz, 6 GHz 160 MHz; Extended 5 GHz Spectrum (DFS) on; Wireless Meshing off (both APs wired); UniFi Auto-Link off |
| SafeOps | Channel AI Optimization on (2.4 + 5 GHz, nightly at 3 AM, picks the AP channels); Device Auto-Recovery on (heartbeat 1 min, silence threshold 15 min); Auto STP Edge off (the switches are third-party) |
| CyberSecure > Traffic Logging | Activity Logging (Syslog) = SIEM Server `192.168.30.2:5140`, all categories: the activity log goes to Wazuh, important events to #unifi (field by field: [`../wazuh/unifi/`](../wazuh/unifi/README.md#1-unifi-send-the-activity-log)) |

### 5 GHz channels and weather radar

![5 GHz channel plan: 116-128 excluded because they touch the 5600-5650 MHz weather radar band](channel-plan.svg)

A wide channel is several 20 MHz channels side by side: 40 MHz is two, 80 MHz is four. If any part of it touches **5600-5650 MHz** (weather radar), the AP must listen for **10 minutes** before it can transmit, instead of 1 minute on the other radar (DFS) channels. Its 5 GHz radio is off meanwhile (2.4 GHz stays up), after every reboot, firmware update or channel change. Real weather radars transmit there too, so an AP on those channels is also more likely to detect one and have to move.

So **116, 120, 124 and 128** are excluded in the Channel Plan. 116 alone doesn't touch the band, but every 40 or 80 MHz block that contains it also contains 120, and the UI only marks a wide block as excluded once all its 20 MHz channels are. At 80 MHz, Channel AI picks from **36-48** (no radar check), **52-64** and **100-112** (1-minute check). 132-140 is only usable at 20 or 40 MHz, because 144 and up are not allowed in LU.

## U7 install day

1. MACs from the boxes → static mappings `192.168.20.31` (AP1, living room) / `.32` (AP2, room 2) on VLANMGMT, before plugging in.
2. Injectors: **LAN** side to the switch, **PoE** side to the AP.
3. S2 port 3 (the Deco port): U 20, PVID 20, T 10, 80. S3 port 2 is already set.
4. The APs show up in UniFi (same VLAN, L2 discovery): **Adopt** AP1, then AP2; update their firmware.
5. Home SSID: tick **6 GHz** (only selectable once a 6 GHz AP is adopted).
6. Radios: leave the channels on **Auto**, Channel AI Optimization picks them every night at 3 AM. After a few nights, check that AP1 and AP2 are on different 5 GHz channels. Before mounting AP1, test wall vs ceiling (WiFiman, room 3 corner, R1, sofa).
7. Decos off; every device joins the Home SSID again (new password; "forget network" first if the name is the same). Devices without a keyboard (TV, printer, plugs) need their own screen or app: UniFi has no WPS.
8. Test: Guest gets internet but no LAN; TV + IPTV through S2.
9. S3 to room 2, in-wall cable from S2 port 2 to S3 port 1.
10. Snapshot of VM 110 + a System Backup download.

## Clean shutdown

[`uosserver-stop-order.conf`](uosserver-stop-order.conf) → `/etc/systemd/system/uosserver.service.d/stop-order.conf`, then `sudo systemctl daemon-reload`.

Ubiquiti's unit only orders itself after `user-runtime-dir@1001`, so on a shutdown systemd stopped `uosserver.service` and the uosserver user's systemd (`user@1001.service`) at the same time: `uosserver-service` started a clean `podman stop`, and 10 s later the user manager SIGKILLed the whole container, MongoDB included. The drop-in adds `After=user@1001.service`, so uosserver stops first. Tested 2026-11-30: the container stops by itself in about 14 s, MongoDB logs `shutting down with code:0`, no SIGKILL lines.

Check after a shutdown:

```bash
sudo journalctl -b -1 --no-pager | grep -i -E "timed out|SIGKILL"
```

## Certificate

The web UI uses an **RSA** certificate from the Homelab Root CA: SAN `unifi-home`, `unifi-home.localdomain`, `192.168.20.11`, valid to 2029-03-04. It's uploaded in the UI, so UniFi manages it itself and it should survive updates.

1. Make it on TrueNAS with [`../https-generator/generate_cert.sh`](../https-generator/generate_cert.sh) and `--key rsa`:

   ```bash
   ./generate_cert.sh unifi-home --no-tailnet --ip 192.168.20.11 --key rsa
   ```

2. `unifi-home` tab > Settings > Control Plane > **Console** > Certificates > **Add New** > **Upload**: name `Main`, Certificate `cert.pem`, Private Key `key.pem`, then **Add Certificate**. It must show a green dot and **Deactivate** (= active); otherwise click **Activate**.
3. Check on unifi-home that the issuer is the Homelab Root CA:

   ```bash
   echo | openssl s_client -connect 127.0.0.1:11443 2>/dev/null | openssl x509 -noout -subject -issuer -enddate
   ```

Why RSA: the first try, an ECDSA pair written straight into unifi-core's own files (`unifi-core.crt` / `.key` in the `uosserver_data` volume), was thrown away at start ("Self signed certificate needs regenerated" in `http.log`) and replaced by UniFi's self-signed `unifi.local` cert. RSA worked there, and the same RSA pair is the one uploaded. Whether the UI upload would also take ECDSA wasn't tested. The files in the volume still hold the same RSA pair (the backup of UniFi's original self-signed pair was deleted on 2026-12-02).

Since it's uploaded through the UI, UniFi keeps it across updates, so `main.sh` doesn't check it (it did until 2026-12-11, from the days of the hand-written files). Renew before 2029-03-04 the same way: make a new cert, upload it, activate it, delete the old one. After a UniFi update you can check it with the command in step 3.

## Backups

`main.sh` makes a backup every night, before it upgrades anything, into `/srv/backups/unifi` (root:fetcher 750, files 640, the newest 7 kept there). TrueNAS pulls it into `/mnt/Main/Backups/unifi` (root only, 700/600, 90 days): it holds the Wi-Fi passwords and the device SSH login.

| File | What | How |
|---|---|---|
| `unifi-os-backup-DATE.unifi` | Full System Backup: UniFi OS + Network, users, settings. Encrypted, opens only in UniFi | Local API as `svc-backup`: `POST /api/auth/login`, then `GET /api/backup/download` (the same call as Control Plane > Backups > Download) |

A failed or missing backup makes the run degraded, so the report pings.

**Network's own `.unf` autobackup: dropped (2026-12-08).** From 2026-12-02 to 2026-12-08 `main.sh` also copied UniFi Network's automatic `.unf` backup, with its schedule changed in Network's database from monthly to daily (Network 10.1.84 removed that setting from the UI). The new schedule never ran, not even after controller restarts, so the daily copy was always stale. The schedule is back to Ubiquiti's default (`30 0 1 * *`, monthly, keeps 7), nothing in Network's database is changed any more, and the System Backup above is the only backup. It already contains Network.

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

Agent `unifi-home` (4.14.11, the manager's version), installed with the dashboard's `dpkg -i` command, enrolled with the password in `/var/ossec/etc/authd.pass` (640 root:wazuh, deleted after), Wazuh apt repo added and `apt-mark hold wazuh-agent`. [`agent-localfile.xml`](agent-localfile.xml) appended to `ossec.conf`: `fail2ban.log` and `maint-status.jsonl`.

UniFi's own events don't go through the agent: the controller sends them as CEF syslog straight to wazuh-home (UDP 5140, VLANMGMT rule `UNIFI` → `WAZUH`), see [`../wazuh/unifi/README.md`](../wazuh/unifi/README.md).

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

## To do

- [ ] U7 install day (see above). Optional: Inform Host override `192.168.20.11`.
- [ ] A Proxmox backup of the whole VM off this pool (PBS), once it's set up.
- [ ] Later, optional: narrow the APs' internet to TCP 443 (firmware) instead of `MGMT_Internet_Hosts`.
