# nids-home: passive Suricata IDS sensor

**Raspberry Pi 5 (8 GB)** running **Suricata 7.0** (Debian's 7.0 LTS line)
with the Emerging Threats Open ruleset, as a dedicated network intrusion
detection sensor. It gets a **mirror (SPAN) copy** of the OPNsense trunk and
writes structured events (`eve.json`, VLAN-tagged) that are:

- shipped to the **Wazuh** SIEM (wazuh-home) by the Wazuh agent
- browsable locally in **EveBox** (`https://nids-home:5636`)

It is **passive**: it only sees a copy of the traffic and can never block or
break the network. Blocking stays the job of OPNsense, BunkerWeb and CrowdSec.

Why a separate box:
- Detection is independent of the firewall: if OPNsense reboots, the sensor
  keeps watching; if the sensor reboots, nothing on the network is affected.
- A passive sensor can be rebooted, rebuilt or broken at any time with zero
  impact.
- Suricata over Zeek because its EVE JSON drops straight into Wazuh with
  native decoders. Zeek stays a possible phase two on a spare Pi 4.

Its main job from now on: watch everything **to and from the Vault VM** (the
only internet-facing VM), in both directions, and nothing else (see "suricata.yaml" below).

## Hardware

| Component | Part | Notes |
|---|---|---|
| Board | Raspberry Pi 5 Model B, 8 GB | 4x Cortex-A76 @ 2.4 GHz |
| HAT | ZDE ZP593 | RTL8125 2.5 GbE + M.2 Key-M NVMe on one board |
| Storage | 500 GB NVMe (M.2 2280) | OS + logs |
| Cooling | active fan + thermal pads | SoC and RAM (big pads), RP1 and PMIC (small pads); the wireless module is skipped |
| Boot fallback | the original microSD | still bootable through the boot order |

The HAT's 2.5G NIC and the NVMe share the Pi 5's **single external PCIe
lane** (a switch chip on the HAT fans it out). The onboard Ethernet sits on
the **RP1 southbridge**, a separate bus. That decides which NIC captures
(below). NVMe write test: 405 MB/s with `conv=fdatasync`, normal for PCIe
Gen 2 x1. PCIe stays at Gen 2 on purpose: Gen 3 is uncertified on the Pi 5
and the lane only carries log writes.

## Network position

```
Internet
   |
OPNsense (router/firewall, VLAN routing)
   |  trunk, all VLANs
S1 MS308E (2.5G, first hop)  <-- port mirror: source port 8 -> destination port 3
                                                                      |
                                                         eth0 (capture) nids-home
                                                         eth1 (management) -> S1 port 4 (VLAN SIEM)
```

| Mirror setting | Value |
|---|---|
| Source port | **8**, the OPNsense trunk (member of every VLAN) |
| Destination port | **3**, cabled to the Pi's eth0 |
| Direction | Tx and Rx (no toggle in the switch UI, both by default, verified) |
| Port 3's own VLAN | **999** (`dead`): only member, untagged, PVID 999; out of every other VLAN |

**Port 3 is a dead end on its own.** The MS308E has no switch to stop a mirror destination from accepting traffic ("allow ingress" doesn't exist on it). So port 3 sits alone in VLAN 999, a VLAN no other port and no OPNsense interface has: a frame sent into port 3 can't reach any host, any VLAN or the firewall. If eth0 ever got an address back (a config mistake, or an attacker on the Pi), it still couldn't reach the network through that cable. Mirroring is unaffected: the copied frames still come out of port 3 (checked 2026-11-28, `eve.json` kept growing).

**Why port 8:** everything that reaches OPNsense crosses its trunk,
inter-VLAN traffic included (it hairpins up to the router and back), so one
mirror there sees both internet and routed east-west traffic. The first
mirror used a port that was only in two VLANs and produced broadcast-only
capture that looked like a one-way mirror; the switch's VLAN table showed the
real trunk ports.

Blind spots, by design:
- **Same-VLAN, same-switch** traffic between two devices never reaches the trunk.
- **VM-to-VM traffic on the same Proxmox host and VLAN** never leaves `vmbr0`.
  No physical mirror sees it; that would need a sensor on the Proxmox bridge.
  The Vault VM is alone in its VLAN, so none of its traffic is in this blind spot.

## Network interfaces

| Interface | Role | Config |
|---|---|---|
| **eth0** (onboard GbE) | capture | no IPv4, no IPv6, promiscuous (set by Suricata), cabled to the mirror port |
| **eth1** (HAT 2.5 GbE) | management | MAC pinned, DHCP static lease |
| wlan0 | unused | down |

**Capture on the onboard NIC, not the faster 2.5G port:** the mirrored stream
is written to disk as logs. On the HAT port, the mirror stream and the NVMe
writes would compete for the same PCIe lane; onboard eth0 keeps them on
separate buses. The trade-off is a 1G capture ceiling, which home traffic
rarely sustains, and what a burst loses is bulk transfer, not the
low-bandwidth traffic detections care about.

**eth1 MAC pinned:** the RTL8125 on this HAT has no burned-in MAC
(`ethtool -P eth1` says `Permanent address: not set`), so the kernel made a
random one at every boot, and the DHCP lease changed with it. A fixed
locally administered MAC (first byte with the local bit set, so it can never
clash with a vendor MAC) on the NetworkManager profile:

```bash
# 1. Pin a fixed locally administered MAC on the eth1 profile
sudo nmcli connection modify "Wired connection 2" ethernet.cloned-mac-address <locally-administered-mac>
sudo nmcli connection up "Wired connection 2"
```

**eth0 as a capture-only interface:**

```bash
# 1. Remove all addressing from the eth0 profile
sudo nmcli connection modify "Wired connection 1" ipv4.method disabled ipv6.method disabled
sudo nmcli connection down "Wired connection 1"
sudo nmcli connection up "Wired connection 1"
```

A capture NIC should answer to nothing and reach nothing. With the switch
side (port 3 alone in the dead VLAN 999, see above), eth0 is a one-way tap
even if its addressing came back. Done only after checking the two ways back in: the HDMI console
(Pi OS Lite still gives a text login there, no network needed) and SSH on
eth1. (Tailscale was the second way in until 2026-11-26, now removed.)

Security model, two interfaces with opposite properties:
- **Capture (eth0):** one-way, can't pivot, nothing to isolate.
- **Management (eth1):** a normal host with an IP. This is the real attack
  surface and the only way data could leave if the box were compromised. It
  sits in the SIEM VLAN next to wazuh-home (S1 port 4, untagged + PVID 30,
  since 2026-11-28), where OPNsense only lets it reach the Pi-hole, NTP and
  the internet on 80/443.

**Time from the DHCP lease (since 2026-12-02).** The Pi has no clock battery,
so it depends fully on NTP. OPNsense offers its own address in the lease
(`ntp_servers = 192.168.30.1`, chrony with NTS), but NetworkManager doesn't
pass that on to `systemd-timesyncd`, which then asked the Debian pool, blocked
by the SIEM VLAN rules: the clock ran about 6 minutes behind, and so did every
Suricata event in Wazuh. [`nm-dispatcher-dhcp-ntp.sh`](nm-dispatcher-dhcp-ntp.sh)
(`/etc/NetworkManager/dispatcher.d/50-dhcp-ntp`, 755 root:root) copies the
lease's NTP servers into `/run/systemd/timesyncd.conf.d/nm-eth1.dhcp.conf` at
every lease, the same way dhcpcd does it on wazuh-home. Check:

```bash
timedatectl | grep synchronized
systemctl status systemd-timesyncd | grep Status   # Contacted time server 192.168.30.1
```

## Boot from NVMe

The NVMe sits on the HAT, so it shows up as `/dev/nvme0n1` on the running
system and can be written in place, no M.2 reader needed:

```bash
# 1. Update the bootloader first
sudo apt update && sudo apt full-upgrade -y
sudo rpi-eeprom-update -a

# 2. Install rpi-clone (the geerlingguy fork, the original is abandoned)
curl https://raw.githubusercontent.com/geerlingguy/rpi-clone/master/install | sudo bash

# 3. Clone the running SD system to the NVMe
sudo rpi-clone nvme0n1

# 4. Tell the bootloader to boot the NVMe first (see the config below), then reboot
sudo rpi-eeprom-config --edit
sudo reboot

# 5. Root must now be on the NVMe
findmnt /
```

rpi-clone rewrote the clone's `cmdline.txt` and `fstab` to its own PARTUUID,
so the two disks can't collide. EEPROM config ([`eeprom-config.txt`](eeprom-config.txt), what `sudo rpi-eeprom-config` prints):

```
[all]
BOOT_UART=1
BOOT_ORDER=0xf416
PCIE_PROBE=1
```

- `BOOT_ORDER=0xf416`, read right to left: `6` NVMe, then `1` SD, then `4`
  USB, `f` loop. Without the NVMe, a bootable SD boots with no config change.
- `PCIE_PROBE=1` is **required**: the ZP593 isn't a HAT+ board (no ID
  EEPROM), so without it the bootloader ignores the NVMe at boot even though
  the kernel sees it.
- `NET_INSTALL_AT_POWER_ON=1` (there by default) **removed**: no reason for
  network-install mode on a sensor that boots from local disk.
- `dtparam=pciex1` / `dtparam=nvme` in `config.txt` weren't needed: current
  firmware finds the NVMe on its own.

## Suricata

```bash
sudo apt install suricata ethtool -y
sudo systemctl stop suricata
```

Debian main's 7.0 line; 8.x exists in backports, no reason to trade
stability for it.

### NIC offloads off on eth0

[`suricata-offload-eth0.service`](suricata-offload-eth0.service), deployed as `/etc/systemd/system/suricata-offload-eth0.service`:

```ini
[Unit]
Description=Disable NIC offload on eth0 (Suricata capture)
After=NetworkManager.service
Before=suricata.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c '/usr/sbin/ethtool -K eth0 gro off lro off tso off gso off rxvlan off txvlan off || true'

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now suricata-offload-eth0.service
```

- GRO/LRO/TSO/GSO merge packets into large pseudo-frames; Suricata needs the
  real packet boundaries.
- `rxvlan` off keeps the 802.1Q tags inline, so Suricata records which VLAN
  each flow belongs to. On this NIC LRO and rx-vlan-offload are `off [fixed]`
  in hardware anyway.
- `|| true` stops the hardware-fixed features from failing the unit.

### suricata.yaml: Vault VM traffic only

**This sensor only monitors the Vault VM** (since 2026-11-27): every frame to
or from the Vault VM is analysed, nothing else on the network. The stock
file (kept as `/etc/suricata/suricata.yaml.old`) has four changes:

```yaml
# 1. vars.address-groups: the Vault VM is the only "inside"
    HOME_NET: "[<vault-vm-ip>]"

# 2. af-packet (eth0): only frames to or from the Vault VM's MAC
    bpf-filter: "ether host <vault-vm-mac>"
    checksum-checks: no

# 3. stream: (standard for SPAN, harmless)
  checksum-validation: no       # mirror: NIC-offloaded csums look invalid; don't reject
```

The filter is on the MAC (from `net0` in the Vault VM's Proxmox config), not
the IP, because a routed packet crosses the mirrored trunk twice, once per
VLAN, and only the leg in the Vault VM's own VLAN carries its MAC: each
packet is analysed once. With `HOME_NET` = the Vault VM, everything it talks
to, LAN hosts included, counts as outside. Check after a change: only the
Vault VM's VLAN shows up in new events:

```bash
sudo tail -n 2000 /var/log/suricata/eve.json | jq -r '.vlan // "none" | tostring' | sort | uniq -c
```

**Why `checksum-checks: no`:** the monitored hosts offload checksums to
their NICs, so the copies the mirror delivers often carry checksums that look
invalid. With validation on, Suricata flags them `invalid_checksum` and skips
them: capture everything, analyse almost nothing. Confirmed:
`invalid_checksum: 0`.

Everything else is stock on purpose: rule paths already match
`suricata-update`, EVE output already had the right event types,
`vlan.use-for-tracking: true` was already set, and threading / ring settings
stay default because drops are near zero (about 0.001%).

### Rules

```bash
sudo suricata-update
sudo suricata -T -c /etc/suricata/suricata.yaml -v
sudo systemctl enable --now suricata
```

ET Open: about 52,000 enabled rules, 0 failed. Validation:

| Test | Result |
|---|---|
| `capture.kernel_drops` | 0 at start |
| `invalid_checksum` | 0 |
| VLAN tags in events | present for every mirrored VLAN |
| `curl http://testmyids.com/` from a LAN client | `GPL ATTACK_RESPONSE id check returned root` (SID 2100498) on the **return path**, so capture is bidirectional |
| `curl -A "BlackSun" http://example.com/` | `ET USER_AGENTS Suspicious User Agent (BlackSun)` (SID 2008983) |

Test curls must run from a LAN client, not the Pi: its own eth1 traffic
doesn't cross the mirrored trunk.

## Log rotation

Debian ships `/etc/logrotate.d/suricata` with `copytruncate` and no time
trigger, so the logs never rotated (`eve.json` reached 954 MB in 22 h), and
`copytruncate` can lose events between the copy and the truncate. Replaced
with rename + reopen ([`logrotate-suricata`](logrotate-suricata)):

```
/var/log/suricata/*.log /var/log/suricata/*.json {
    daily
    rotate 14
    dateext
    missingok
    notifempty
    compress
    delaycompress
    create 0640 root evebox
    sharedscripts
    postrotate
        suricatasc -c reopen-log-files >/dev/null 2>&1 || kill -HUP "$(cat /run/suricata.pid 2>/dev/null)" 2>/dev/null || true
    endscript
}
```

The reopen is the critical part: logrotate renames `eve.json`, but Suricata
keeps writing to the renamed file until told to reopen. `create 0640 root
evebox` lets EveBox still read the new file after each rotation. 14 days
kept, gzip about 10x.

## Noise reduction

First 22 h: `eve.json` grew about **908 MB/day**, nearly all of it SPAN
artifacts:

| Count | Signature | Verdict |
|---|---|---|
| 440k | SURICATA STREAM Packet with invalid ack | SPAN artifact |
| 440k | SURICATA STREAM ESTABLISHED invalid ack | SPAN artifact |
| 123k | SURICATA STREAM ESTABLISHED packet out of window | SPAN artifact |
| 60k | ET INFO STUN Binding Request/Response | Tailscale NAT traversal |
| 187 | ET DOS Possible SSDP Amplification | a Windows PC's UPnP discovery, false positive |
| 5 | ET REMOTE_ACCESS AnyDesk relay | own AnyDesk use, **rule kept** |

**Why STREAM events happen on a mirror:** Suricata watches a copy of a
conversation it isn't part of. The mirror occasionally delivers packets with
skew or loss, so the stream engine sees ACKs for data it never saw. It's
correctly reporting an incomplete view, but at that volume it bloats the
logs and costs CPU.

- `stream.checksum-validation: no` alone didn't change it (kept anyway).
- What worked: disabling the STREAM SIDs seen in real events, through
  `/etc/suricata/disable.conf`, which survives rule updates:

```bash
# 1. Every STREAM signature ID seen in real events, into disable.conf
echo "# Silence stream-anomaly events - pure artifacts on a passive SPAN mirror" | sudo tee /etc/suricata/disable.conf
sudo jq -r 'select(.event_type=="alert" and (.alert.signature|test("STREAM"))) | .alert.signature_id' /var/log/suricata/eve.json | sort -un | sudo tee -a /etc/suricata/disable.conf

# 2. Rebuild the ruleset and restart
sudo suricata-update
sudo systemctl restart suricata
```

Only the anomaly **alerts** are silenced; **stream reassembly stays on**, so
attacks split across packets are still detected. Later SID 2210010 (`3way
handshake wrong seq wrong ack`, 55k a day, mostly one game-download flow) was
added. Current list ([`disable.conf`](disable.conf)):

```
# Silence stream-anomaly events - pure artifacts on a passive SPAN mirror
2210016
2210020
2210023
2210026
2210029
2210030
2210038
2210044
2210045
2210046
2210054
2210010
```

Result: about **908 MB/day down to 230 MB/day**. The STREAM cleanup was done
before eve.json went to Wazuh, so the SIEM never got the artifact flood.

**Measuring gotcha:** `logrotate -f` refuses to rotate when a file for the
same date already exists, so `eve.json` isn't reset and a whole-file `jq`
count just re-reads the day's old events (an identical number is the tell).
Measure with `tail -n N` or a time filter.

**STUN (left as is):** Tailscale's NAT traversal (UDP 41641 to DERP servers on
3478) gives about 33k informational alerts a day. Options weighed: a `pass`
rule on those ports (skips inspection there), suppressing by each Tailscale
node's IP with `track by_either` (one line per node), disabling SIDs
2016149/2016150 (rejected: blinds all STUN, and one LAN host does
non-Tailscale STUN), or a list of DERP server IPs (rejected: matches the
unstable thing instead of the stable one). Gone since the sensor only
watches the Vault VM (2026-11-27).

**Tuning principle:** prune high-volume, low-signal events (STREAM
artifacts, SSDP); keep low-volume, high-signal ones (AnyDesk, suspicious user
agents) even when they're "just me" today. Suppress at Suricata so noise
never reaches the SIEM, and never prune a SID without checking what it
carries: `HTTP request field missing colon` looks like noise but holds the
real client IP of every probe against the Vault VM (below).

## Wazuh

- Agent installed from the dashboard's "Deploy new agent" wizard (DEB
  aarch64), apt-held like on every host.
- `eve.json` wired in with a separate `<ossec_config>` block at the bottom of
  `/var/ossec/etc/ossec.conf` (Wazuh merges blocks, so it stays
  self-contained and easy to remove), [`agent-localfile.xml`](agent-localfile.xml).
- fail2ban's ban log too, with the shared
  [`fail2ban-agent.localfile.xml`](../Vaultwarden/wazuh-home/fail2ban/fail2ban-agent.localfile.xml)
  block (since 2026-11-29): every SSH ban posts to #fail2ban.

The `eve.json` block:

```xml
<ossec_config>
  <localfile>
    <log_format>json</log_format>
    <location>/var/log/suricata/eve.json</location>
    <ignore type="PCRE2">"event_type":"stats"</ignore>
  </localfile>
</ossec_config>
```

The `ignore` line (since 2026-12-02) keeps Suricata's `stats` lines out of
Wazuh. Suricata writes one every 8 s with about 456 fields, and Wazuh's JSON
decoder takes 256, so each one logged 200 "Too many fields for JSON decoder"
errors in the manager's `ossec.log` (about 2.1 million a day, since at
least 2026-11-26) and was dropped anyway. EveBox reads `eve.json` directly, so it still
gets them, and `stats.log` (used for the drop checks above) is a separate
output.

Check: `ossec.log` shows `Analyzing file: '/var/log/suricata/eve.json'`, and
Threat Hunting with `rule.groups: suricata` shows the events. Wazuh applies
its own levels on top of Suricata's severity; most ET INFO events land low.

## EveBox (local GUI)

Alert inbox (archive, escalate), event search and dashboards (events over
time, protocols, top alerts, DNS, TLS SNI, QUIC SNI, talkers, ports).

```bash
sudo mkdir -p /etc/apt/keyrings
sudo curl -fsSL https://evebox.org/files/evebox.asc -o /etc/apt/keyrings/evebox.asc
echo "deb [signed-by=/etc/apt/keyrings/evebox.asc] https://evebox.org/files/debian stable main" | sudo tee /etc/apt/sources.list.d/evebox.list
sudo apt-get update
sudo apt-get install evebox -y
```

The apt package, not the `curl | sh` installer: the package gives the
`evebox` user, `/var/lib/evebox`, a systemd unit and apt-managed updates.

EveBox runs as `evebox`, so `eve.json` must be readable by it (fails silently
otherwise):

```bash
sudo chgrp evebox /var/log/suricata/eve.json
sudo chmod 640 /var/log/suricata/eve.json
sudo sed -i 's|create 0640 root root|create 0640 root evebox|' /etc/logrotate.d/suricata
```

`/etc/evebox/evebox.yaml` ([`evebox.yaml`](evebox.yaml); the shipped file kept as `evebox.yaml.orig`):

```yaml
defaults:
  time-range: 24h
http:
  host: "0.0.0.0"
  tls:
    enabled: true
    certificate: /etc/evebox/cert.pem
    key: /etc/evebox/key.pem
database:
  type: sqlite
  retention:
    days: 7
    size: "10 GB"
input:
  enabled: true
  paths:
    - "/var/log/suricata/eve.json"
authentication:
  required: true
  type: usernamepassword
```

- The shipped config had `authentication: false`; removed, so auth is on.
- With auth on and no users, the first start creates `admin` and prints its
  password in the journal, so change it right away:
  `sudo -u evebox evebox config users passwd admin`.
- There is no session timeout setting: sessions last until logout.
- TLS: a leaf certificate from the homelab's internal CA
  ([`../HTTPS Generator/generate_cert.sh`](../HTTPS%20Generator/generate_cert.sh),
  `generate_cert.sh nids-home --ip <management-ip> --ip <tailscale-ip>`), SANs
  for the name, `.localdomain`, the tailnet name and both IPs. Tailscale is
  gone now, so the certificate gets reissued without the tailnet name and IP
  at the move to the SIEM VLAN (new management IP). `cert.pem` 0644,
  `key.pem` 0640, owned `evebox:evebox`.

## What it found

- **WPAD hijack surface closed:** EveBox's top DNS showed `wpad.localdomain`
  at about 13,800 lookups a day (Windows asking whether a proxy config
  exists). Nobody owned the name, so any LAN device could answer it
  (LLMNR/NBT-NS poisoning) and become every Windows client's proxy. Fixed in
  Pi-hole with `wpad.localdomain` A `0.0.0.0` **and** AAAA `::` (the A record
  alone still sent the AAAA query upstream and timed out).
- **Public-facing traffic is visible with the real client IP:** the VPS
  forwards raw TCP over WireGuard to BunkerWeb with a PROXY protocol header,
  and that tunnel leg crosses the mirrored trunk. Suricata mis-parses the
  header as HTTP (method `PROXY`, url `TCP4`), and `http.protocol` then holds
  `<client-ip> <vps-ip> <client-port> <vps-port>`: the real attacker IP for
  every probe. Seen: React2Shell (CVE-2025-55182), prototype-pollution and
  sandbox-escape payloads, header injection, `.env` fishing, Masscan, WinRM
  probes. Every request with a status was 301, 403 or 400, no 200. One WinRM
  probe was only flagged by Suricata: BunkerWeb answered 301, ModSecurity and
  CrowdSec saw nothing worth acting on.

## Resilience

After an unplanned power outage everything came back with no intervention:
NVMe boot (EEPROM order held), the pinned eth1 MAC, eth0 without an address,
Suricata and the Wazuh agent active, capture counters climbing, drops about
0.0009%, nightly log rotation continuous.

## Nightly maintenance (`main.sh`)

Same pattern as the other hosts' scripts:

1. Waits for the apt/dpkg lock. Logs go to the local, world-readable
   `/srv/logs/system/`; the Pi mounts nothing.
2. `apt-get update`, then `openssh-server` and a `full-upgrade`, keeping
   locally edited config files (`suricata.yaml`, `sshd_config`, ...). The new
   defaults are saved as `<file>.dpkg-dist`.
3. Checks the bootloader EEPROM. **Check only, never flashed:** an EEPROM
   update rewrites the firmware that makes NVMe boot work and applies at the
   next reboot, so an unattended overnight flash is the one failure that could
   leave the sensor unbootable with nobody watching. When the report shows an
   update: `sudo rpi-eeprom-update -a && sudo reboot`.
4. Reboots only when the update needs it: `/var/run/reboot-required`, or a
   newer kernel of the running flavor is installed (the newest
   `/boot/vmlinuz-*+rpt-rpi-2712` isn't the running one). Not `needrestart -k`:
   Raspberry Pi OS installs the `rpi-2712` and `rpi-v8` kernels side by side,
   needrestart takes the "newest" of both (`rpi-v8`), so it always reported a
   newer kernel and the Pi rebooted every night (fixed 2026-11-28).
5. Writes one JSON status line to `/var/log/maint-status.jsonl` (role `nids`).
   The Wazuh agent ships it and Discord gets the nightly report in
   **#maintenance of the NIDS category** (webhook key `maintenance-nids`), with
   the Pi EEPROM field. The `nids` title, that field and the key are part of
   the normal
   [`../Vaultwarden/wazuh-home/integrations/custom-discord.py`](../Vaultwarden/wazuh-home/integrations/custom-discord.py).

`needrestart` checks x86 CPU microcode, meaningless on the Pi's ARM CPU, so
`$nrconf{ucodehints} = 0;` in `/etc/needrestart/needrestart.conf` silences its
`Failed to check for processor microcode upgrades` line.

`wazuh-agent` is apt-held, so it's never upgraded here. A newer version shows
in the report and is upgraded by hand with
[`../Vaultwarden/wazuh-home/UPGRADE.md`](../Vaultwarden/wazuh-home/UPGRADE.md).

Logs: `/srv/logs/system/system-autoupdate-YYYY-MM-DD.log`, 30-day retention.
TrueNAS pulls each day's log at 05:45 as the SFTP-only `fetcher`
([`../Vaultwarden/scripts/truenas_scripts/truenas-script.sh`](../Vaultwarden/scripts/truenas_scripts/truenas-script.sh),
`NIDS_*` block) into its own `nids/system` folder.

| File | Deployed to |
|---|---|
| [`main.sh`](main.sh) | `/root/nids/main.sh` (root-owned, mode 700) |
| [`root_crontab.txt`](root_crontab.txt) | root's crontab (`sudo crontab -e`), 04:45 |
| [`nids-shutdown.service`](nids-shutdown.service) | not deployed yet: a placeholder for a clean, ordered stop of Suricata on shutdown |

Install:

```bash
sudo mkdir -p /root/nids
sudo install -m 700 -o root -g root main.sh /root/nids/main.sh
sudo apt install needrestart     # restarts services on old libraries after apt
sudo touch /var/log/maint-status.jsonl
```

Then add the `<localfile>` from
[`../Vaultwarden/wazuh-home/maintenance/host-maint.localfile.xml`](../Vaultwarden/wazuh-home/maintenance/host-maint.localfile.xml)
to `/var/ossec/etc/ossec.conf` and restart the agent, install
[`../Vaultwarden/wazuh-home/maintenance/logrotate-maint-status`](../Vaultwarden/wazuh-home/maintenance/logrotate-maint-status)
as `/etc/logrotate.d/maint-status`, and put the cron line from
`root_crontab.txt` in root's crontab. A script that root runs must never sit
where a normal user can edit it.

## Operations cheat sheet

```bash
# 1. Health
sudo systemctl is-active suricata wazuh-agent evebox
sudo grep -E 'capture.kernel_packets|capture.kernel_drops' /var/log/suricata/stats.log | tail -2
ip -br a

# 2. Alerts, live, without INFO noise
sudo tail -f /var/log/suricata/fast.log | grep -v "ET INFO"

# 3. Only the serious tiers
sudo tail -f /var/log/suricata/fast.log | grep -E "MALWARE|TROJAN|CNC|EXPLOIT|ATTACK_RESPONSE|ET SCAN"

# 4. Top alert signatures in recent data (with SIDs)
sudo tail -n 50000 /var/log/suricata/eve.json | jq -r 'select(.event_type=="alert") | "\(.alert.signature_id)  \(.alert.signature)"' | sort | uniq -c | sort -rn | head -20

# 5. Top talkers, domains, TLS SNI
sudo jq -r 'select(.event_type=="flow") | .dest_ip' /var/log/suricata/eve.json | sort | uniq -c | sort -rn | head -20
sudo jq -r 'select(.event_type=="dns" and .dns.type=="query") | .dns.rrname' /var/log/suricata/eve.json | sort | uniq -c | sort -rn | head -20
sudo jq -r 'select(.event_type=="tls") | .tls.sni' /var/log/suricata/eve.json | grep -v null | sort | uniq -c | sort -rn | head -20

# 6. Real client IP + status for every alert against the Vault VM
sudo jq -r 'select(.event_type=="alert" and .dest_ip=="<vault-vm-ip>" and .http.protocol) | "\(.timestamp) | \(.http.status) | \(.http.protocol) | \(.alert.signature)"' /var/log/suricata/eve.json

# 7. Older days are rotated and compressed
sudo zcat /var/log/suricata/eve.json-YYYYMMDD.gz | jq ...

# 8. Disable a noisy SID
echo "<SID>" | sudo tee -a /etc/suricata/disable.conf
sudo suricata-update
sudo systemctl restart suricata

# 9. Config test after any edit
sudo suricata -T -c /etc/suricata/suricata.yaml -v

# 10. Smoke test (from a LAN client, not the Pi)
curl http://testmyids.com/

# 11. Wazuh agent tailing eve.json
sudo grep -i "eve.json" /var/ossec/logs/ossec.log | tail -3

# 12. EveBox users
sudo -u evebox evebox config users passwd admin

# 13. Firmware
sudo rpi-eeprom-update
```

## Host hardening

The same set as the VMs (Vault, wazuh-home, Pi-hole, dmz-gw), plus two Pi
items. Every file has its own copy in [`host-hardening/`](host-hardening/), as deployed:

| Machine path | Repo copy | What |
|---|---|---|
| `/etc/ssh/sshd_config` | [`sshd_config-nids`](host-hardening/sshd_config-nids) | the Vault VM's file with `AllowUsers main fetcher`: port 2222, keys only, no root login, SHA-2 MACs, no forwarding, `UsePAM yes`, `fetcher` SFTP-only |
| `/etc/fail2ban/jail.local` | [`jail-nids.local`](host-hardening/jail-nids.local) | `sshd` jail on the real port (2222) |
| `/etc/modprobe.d/` (five files) | `disable-algif.conf`, `dirtyfrag.conf`, `pintheft.conf`, `disable-sctp.conf`, `attack-surface.conf` | unused kernel modules blocked (80 `install` lines, Bluetooth included), then `sudo update-initramfs -u`; the four per-vulnerability files are deployed plain (their comments are repo-only), `attack-surface.conf` as the full file. Nothing the sensor needs is in them: NVMe is PCIe (not `usb-storage`), root is ext4, boot is vfat |
| `/etc/sysctl.d/90-attack-surface.conf` | [`sysctl-nids.conf`](host-hardening/sysctl-nids.conf) | io_uring off (Suricata captures with AF_PACKET, EveBox and the agent use epoll) |
| `/etc/sudoers.d/50-hardening` | [`sudoers-hardening`](host-hardening/sudoers-hardening) | sudo's own log in `/var/log/sudo.log`, password valid 5 minutes, per terminal again (Raspberry Pi OS's `010_global-tty` makes it global) |
| `/etc/logrotate.d/sudo-log` | [`logrotate-sudo-log`](host-hardening/logrotate-sudo-log) | rotates `sudo.log` monthly, 12 kept |
| end of `/boot/firmware/config.txt` | [`config-txt-append.txt`](host-hardening/config-txt-append.txt) | Wi-Fi and Bluetooth off at the firmware level (`disable-wifi`, `disable-bt` under `[all]`); `bluetooth` and `wpa_supplicant` disabled |

Also:
- `sudo` asks for the password: cloud-init's `/etc/sudoers.d/90-cloud-init-users` (`main ALL=(ALL) NOPASSWD:ALL`) is removed (`main` keeps sudo through the `sudo` group), and cloud-init is switched off (`/etc/cloud/cloud-init.disabled`) so it can't write it back.
- `/dev/shm` mounted `noexec,nosuid,nodev` (fstab line `tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0`).
- `libpam-tmpdir`, `debsums`, `debsecan` installed (debsecan pulls in exim4, local delivery only); `avahi-daemon` removed (no mDNS on a sensor).
- `fetcher` (no password, not in the `users` group, key line `from="<truenas-ip>",restrict`, SFTP-only) for the TrueNAS log pull.
- Tailscale removed (2026-11-26, like wazuh-home): one way in, through the firewall. In the SIEM VLAN it would have answered through `tailscale0` instead of the firewall.

UFW, default deny in. No rule for the Wazuh agent (it only connects out to
the manager) and none for Suricata (eth0 has no IP; capture happens before
the firewall):

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 2222/tcp comment 'SSH'
sudo ufw allow 5636/tcp comment 'EveBox'
sudo ufw --force enable
```

## Repo copies

Every config above is also a file in this folder, as it is on the Pi:

| File | Machine path |
|---|---|
| [`suricata-offload-eth0.service`](suricata-offload-eth0.service) | `/etc/systemd/system/suricata-offload-eth0.service` |
| [`disable.conf`](disable.conf) | `/etc/suricata/disable.conf` |
| [`logrotate-suricata`](logrotate-suricata) | `/etc/logrotate.d/suricata` |
| [`agent-localfile.xml`](agent-localfile.xml) | the Suricata block at the end of `/var/ossec/etc/ossec.conf` |
| [`nm-dispatcher-dhcp-ntp.sh`](nm-dispatcher-dhcp-ntp.sh) | `/etc/NetworkManager/dispatcher.d/50-dhcp-ntp` (755 root:root) |
| [`evebox.yaml`](evebox.yaml) | `/etc/evebox/evebox.yaml` |
| [`eeprom-config.txt`](eeprom-config.txt) | output of `sudo rpi-eeprom-config` |
| [`main.sh`](main.sh), [`root_crontab.txt`](root_crontab.txt) | `/root/nids/main.sh`, root's crontab |

## Key files on nids-home

| Path | Purpose |
|---|---|
| `/etc/suricata/suricata.yaml` | main config: Vault VM traffic only |
| `/etc/suricata/suricata.yaml.old` | stock backup |
| `/etc/NetworkManager/dispatcher.d/50-dhcp-ntp` | NTP server from the DHCP lease into timesyncd |
| `/etc/suricata/disable.conf` | disabled SIDs |
| `/var/lib/suricata/rules/suricata.rules` | merged ET Open ruleset |
| `/var/log/suricata/eve.json`, `fast.log`, `stats.log` | events, one-line alerts, engine counters |
| `/etc/systemd/system/suricata-offload-eth0.service` | offloads off on the capture NIC |
| `/etc/logrotate.d/suricata` | rotation (rename + reopen) |
| `/var/ossec/etc/ossec.conf` | Wazuh agent (eve.json block at the bottom) |
| `/etc/evebox/evebox.yaml`, `cert.pem`, `key.pem` | EveBox config and TLS |
| `/var/lib/evebox/` | EveBox SQLite + config DB |
| `/etc/needrestart/needrestart.conf` | `ucodehints = 0` |
| `/root/nids/main.sh` | nightly update + EEPROM check |

## To do

- [x] **Vault VM only** (done 2026-11-27): see "suricata.yaml: Vault VM traffic only" above.
- [x] Mirror port can't send into the network (done 2026-11-28): the MS308E has no "allow ingress" switch, so port 3 is alone in the dead VLAN 999 instead.
- [x] Management NIC in the SIEM VLAN (done 2026-11-28), next to wazuh-home: the agent reaches the manager without crossing the firewall, and no LAN device can reach the sensor. Own egress rule for apt (Raspberry Pi OS uses port 80); `suricata-update` uses 443.
- [x] Host hardening, the same set as the VMs (the Wazuh CIS Debian 13 benchmark gave 43%): done: modules, io_uring, sudo, `/dev/shm`, radios, tools, sshd on 2222 + fail2ban, `fetcher`, logs to `/srv/logs` + the TrueNAS pull, UFW, Tailscale removed.
- [x] After the next reboot: check that `/run/systemd/timesyncd.conf.d/nm-eth1.dhcp.conf` came back by itself (checked 2026-12-08, after a Pi firmware update reboot: the file was there and timesyncd synced to 192.168.30.1).
- [ ] Weekly `suricata-update` timer (plus a reload): rules have only been updated by hand.
- [ ] Discord threshold for Suricata alerts: only level 12 and up.
- [ ] SSDP false positive (SID 2019102, a Windows PC's UPnP discovery), low volume.
- [ ] `nids-shutdown.service`: decide what must stop in which order, then write it.
- [ ] Optional: a sensor on the Proxmox bridge for VM-to-VM traffic; Zeek on the Pi 4.
