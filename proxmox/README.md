# Proxmox host

The Proxmox VE node the VMs in this repo run on: a single node with the OS and all VM disks on a ZFS mirror of two NVMe SSDs. The firewall (OPNsense) is not on it, it runs on its own separate box.

Clean shutdown of the VMs (guest agent, shutdown hooks) is in the top-level [README](../README.md), section "Proxmox: clean shutdown and start order"; the start order itself is [below](#vm-start-and-shutdown-order).

---

## Hardware

| Part | What's in it |
| --- | --- |
| **Machine** | Lenovo ThinkStation P500 |
| **CPU** | 1× Intel Xeon E5-2699 v3, 18 cores / 36 threads (2.3 GHz base, 3.6 GHz turbo), SMT on |
| **RAM** | 64 GB DDR4-2133 ECC registered (SK Hynix), running at 2133 MT/s: 2× 16 GB + 4× 8 GB, 16 GB on each of the 4 channels (DIMM_1-4, DIMM_6, DIMM_7; DIMM_5 and DIMM_8 free) |
| **Boot / VM storage** | 2× Crucial T500 1 TB NVMe (`CT1000T500SSD8`), ZFS mirror `rpool`. The P500 has no M.2 slot, so each SSD sits on its own Sabrent `EC-PCIE` adapter card (M.2 to PCIe, with heatsink), in Slot 1 and Slot 2; both run at PCIe 3.0 x4 (the drives can do 4.0, the slots stop at 3.0) |
| **Bulk storage** | 2× Seagate IronWolf 4 TB SATA HDD (`ST4000VN006`), passed through to the TrueNAS VM |
| **Network** | 2.5 GbE: ULANSeN PCIe card with an Intel I225-V (rev 03) in Slot 6, running at PCIe 2.0 x1 (enough for 2.5 Gb/s). It carries `vmbr0`, the VLAN-aware bridge for the host and every VM. The onboard Intel I218-LM (1 GbE) sits on `vmbr1`, unused and unplugged |
| **GPU** | NVIDIA NVS 510 (display output only), in Slot 4 |

**ECC memory.** The kernel's EDAC driver (`sb_edac`) counts corrected and uncorrected errors per stick, so a weak stick shows up long before it crashes anything:

```bash
for dimm in /sys/devices/system/edac/mc/mc*/dimm*; do
    echo "$(cat "$dimm/dimm_label"): $(cat "$dimm/size") MB, corrected $(cat "$dimm/dimm_ce_count"), uncorrected $(cat "$dimm/dimm_ue_count")"
done
```

The labels map to the slots in order: `Ha#0_Chan#0` and `Ha#0_Chan#1` are channels A and B, `Ha#1_Chan#0` and `Ha#1_Chan#1` are C and D, and `DIMM#0` / `DIMM#1` are the channel's first (white) and second (black) slot, the same as the `Bank Locator` in `dmidecode -t memory` (`CPU1_B1` = `Ha#0_Chan#1_DIMM#1` = DIMM_7). For a full test, memtest86+ is in the boot menu: `proxmox-boot-tool` puts it on both boot partitions when the `memtest86+` package is installed. Checked at the 64 GB upgrade (2026-12-11): one full pass with 0 errors, all counters at 0, and no ECC error in the kernel log as far back as the journal goes (May 2026).

---

## Storage layout

```
rpool (ZFS mirror, 2× 1 TB NVMe)
  mirror-0
    nvme0n1p3
    nvme1n1p3
```

- **`rpool`** holds the Proxmox OS (`/`) and every VM disk. Mirror = either SSD can die and the host keeps running; replace the dead one and resilver.
- **Both NVMe drives are bootable.** The PVE installer puts an EFI partition on each mirror disk and `proxmox-boot-tool` keeps them in sync, so the host still boots (UEFI) if the first SSD is the one that died.
- **Swap is off.** Normal for a ZFS root: swap on a zvol can deadlock under memory pressure.
- **The HDDs never touch `rpool`.** They belong to TrueNAS, which runs its own pool on them.

Proxmox storage entries:

| Name | Type | Used for |
| --- | --- | --- |
| `local` | dir (on `rpool`) | ISO images, container templates |
| `local-zfs` | zfspool (on `rpool`) | VM disks (zvols) |

### ZFS ARC limit

ZFS uses spare RAM as a read cache (the ARC), and by default it can grow to half the RAM. On a VM host that RAM is better spent on the VMs, so the ARC is capped at **3 GiB**:

```bash
# /etc/modprobe.d/zfs.conf
options zfs zfs_arc_max=3221225472
```

Repo copy as deployed: [`zfs.conf`](zfs.conf).

After changing it: `update-initramfs -u -k all` and reboot (or write the value to `/sys/module/zfs/parameters/zfs_arc_max` to apply it live). Check with `pve-overview` (ZFS ARC line) or `arc_summary`.

### Time (chrony)

The host takes its time from OPNsense, preferred over any other source in `/etc/chrony/chrony.conf` (`prefer`):

```bash
# /etc/chrony/sources.d/local-opnsense.sources
server 192.168.20.1 iburst prefer
```

Repo copy as deployed: [`chrony-local-opnsense.sources`](chrony-local-opnsense.sources). OPNsense serves NTS-secured time from public servers through chrony (see [`../opnsense/README.md`](../opnsense/README.md)); the host itself talks plain NTP to it. The address is OPNsense on the host's management VLAN: when the management interface moves to another VLAN, this line moves with it (OPNsense's address in the new VLAN), because the firewall only answers NTP on the VLAN the host is in. After changing it: `chronyc reload sources`, then `chronyc sources` shows it with `^*`.

### Disk self-tests (smartd)

`smartd` (on by default in Proxmox) watches all four disks: the two `rpool` NVMe and the two IronWolf HDDs that TrueNAS uses. Since 2026-12-15 it also runs SMART self-tests on them:

- **Short**, every Wednesday at 20:00 (about 1 min).
- **Long**, the first Wednesday of the month at 21:00. It reads every sector: about 7.5 h on the HDDs, so it's done before the 05:00 nightly runs and far from TrueNAS's Sunday scrub.

The host has to do it: TrueNAS gets the HDDs as QEMU disks (`scsi1`/`scsi2` by-id), SMART doesn't pass through, so SMART is off for them in TrueNAS. Repo copy as deployed: [`smartd.conf`](smartd.conf) (the Debian default line plus `-a` and the `-s` schedule). After changing it: `systemctl restart smartmontools`. Check the schedule with `smartd -q showtests`, results with `smartctl -l selftest /dev/<disk>`.

---

## Network (management VLAN 20)

Since 2026-11-28 the host's management address is in the management VLAN (VLAN 20), not the LAN. `vmbr0` stays the VLAN-aware bridge for the VMs; the host's own address sits on its VLAN 20 sub-interface:

```text
# /etc/network/interfaces (the host's part)
auto vmbr0.20
iface vmbr0.20 inet static
        address 192.168.20.10/24
        gateway 192.168.20.1
```

`/etc/hosts` has `192.168.20.10 pve-home.localdomain pve-home` (the cluster service doesn't start if the hostname doesn't resolve to the host's own address).

**Static, not DHCP.** The first move kept `inet dhcp`, and the host lost its address about an hour later: after `ifreload -a`, dhclient took the lease but didn't stay running (AppArmor also blocks its logging), so nothing renewed the 2-hour lease. A hypervisor shouldn't depend on a DHCP client anyway. The DHCP static mapping for 192.168.20.10 stays in OPNsense: it reserves the address and gives Unbound the `pve-home` name.

**DNS**, written by hand in `/etc/resolv.conf` (with a static address nothing rewrites it):

```text
search localdomain
nameserver 192.168.25.2
nameserver 9.9.9.9
nameserver 1.1.1.3
```

The Pi-hole first, then Quad9 and Cloudflare as a fallback, so the host still resolves when the Pi-hole VM is down (host upgrades are done with every VM stopped). An OPNsense rule on VLAN 20 lets `PVE` reach the `DNS_Providers` alias on port 53 for that.

**Changing the network from a remote session**: apply it with an automatic rollback, so a mistake undoes itself instead of locking you out. Back up `/etc/network/interfaces` first, edit it, then:

```bash
systemd-run --unit=netchange bash -c 'ifreload -a; sleep 120; ping -c 3 -W 2 9.9.9.9 >/dev/null || { cp /root/interfaces.bak /etc/network/interfaces; ifreload -a; }'
```

Check the result within the two minutes; the unit restores the backup when the check fails. The check pings an internet address, **not the gateway**: VLAN 20's block rule for private ranges also drops pings to 192.168.20.1, so a gateway ping fails on a working network (that made the first try roll back for nothing).

**GUI certificate**: signed by the homelab root CA, made on TrueNAS with `generate_cert2.sh pve-home --ip 192.168.20.10 --ip <pve tailscale ip>` ([`../https-generator/`](../https-generator/)), uploaded in **pve-home > System > Certificates**. The host keeps its own Tailscale, so it's reachable by name from the admin devices too.

---

## VM start and shutdown order

Proxmox starts the VMs set to *Start at boot* in ascending order and shuts them down in reverse. Set on 2026-11-29:

| Order | VM | Wait before the next | Why here |
| --- | --- | --- | --- |
| 1 | TrueNAS | 60 s | first up, last down: it hosts Forgejo and the storage, and the delay lets it finish starting |
| 2 | Pi-hole VM | 30 s | DNS for the LAN and the other internal VLANs |
| 3 | dmz-gw | 30 s | the Vault VM's DNS and Squid, so it must be up before the Vault VM |
| 4 | wazuh-home | 60 s | the SIEM is up before the Vault VM, so the Vault VM's boot events arrive right away |
| 5 | Vault VM | 30 s | needs dmz-gw; on shutdown it stops first of these five, while its DNS and proxy are still up |
| 6 | UniFi controller | none | nothing depends on it, so last up and first down (set 2026-11-30) |

Every VM keeps the default shutdown timeout (180 s) before Proxmox forces it off. VMs that don't start at boot have no order. A new VM that starts at boot gets its own place in this table.

Set it in the GUI (*VM > Options > Start/Shutdown order*, double-click to edit) or from the host shell, for example:

```bash
qm set <vmid> --startup order=3,up=30
```

Check every VM's value at once (the plain `grep` on `/etc/pve/qemu-server/*.conf` also prints each snapshot's old copy):

```bash
for id in $(qm list | awk 'NR>1 {print $1}'); do echo "$id $(qm config $id | grep -E '^(name|startup):' | tr '\n' ' ')"; done
```

The order only matters when the whole host boots or shuts down.

---

## CPU affinity (SMT side channels)

SMT stays on, and the CPU leaks data between the two threads of one core (L1TF, MDS, MMIO Stale Data). So the internet-facing VM (Vaultwarden) gets one physical core to itself, and every other VM is pinned to the rest. Why (with the CVEs and the kernel's notes on each), the CPU layout, the `qm set` commands and the rule for new VMs: [`cpu-affinity.md`](cpu-affinity.md).

---

## Nightly update check

The hypervisor is never upgraded automatically: updates are done by hand in the GUI (**pve-home > Updates > Refresh**, then **Upgrade**, which runs `apt dist-upgrade`). Old kernels are cleaned about once a month with `apt autoremove --purge`.

[`main.sh`](main.sh) runs every night and only **checks**, the same pattern and the same status line as the other hosts' nightly scripts:

1. Waits for the apt/dpkg lock. Logs go to the local, world-readable `/srv/logs/system/`; the host mounts nothing.
2. Logs `pveversion`, sets the `wazuh-agent` apt hold again if a remote agent upgrade dropped it, runs `apt-get update` and lists every package waiting for an upgrade. The report shows each one as `name installed -> new` (for example `krb5-locales 1.21.3-5+deb13u1 -> 1.21.3-5+deb13u2`), split over up to three Discord fields; anything past that is counted, the full list is in the log. **Held packages are not in that list**: the GUI upgrade skips them, so a newer `wazuh-agent` shows under "Held packages with an update" instead (the cue for [`UPGRADE.md`](../wazuh/UPGRADE.md)), like on the other hosts.
3. Says whether a reboot is pending: the newest installed `/boot/vmlinuz-*-pve` isn't the running kernel (an upgrade was done but not rebooted yet).
4. Writes one JSON status line to `/var/log/maint-status.jsonl` with `role=pve` and `mode=check`, so the Discord report shows **updates waiting** instead of "upgraded". The host's Wazuh agent ships it to Discord (#maintenance of the Proxmox category).

Logs: `/srv/logs/system/pve-apt-check-YYYY-MM-DD.log`, 30-day retention. TrueNAS pulls each day's log at 05:45 as the SFTP-only `fetcher` ([`../truenas/truenas-script.sh`](../truenas/truenas-script.sh), `PVE_*` block) into its own `pve/system` folder.

Install on the host (as root):

```bash
mkdir -p /root/pve
install -m 700 -o root -g root main.sh /root/pve/main.sh
touch /var/log/maint-status.jsonl
install -m 644 ../wazuh/maintenance/logrotate-maint-status /etc/logrotate.d/maint-status
```

Then replace the cron line with the one in [`root_crontab.txt`](root_crontab.txt), and add the `<localfile>` from [`host-maint.localfile.xml`](../wazuh/maintenance/host-maint.localfile.xml) to the Wazuh agent (below).

---

## Health check (every 5 min, `#pve-health`)

Its own script and timer, separate from the nightly update check above: [`pve-health.py`](pve-health.py), run every 5 minutes by [`pve-health.timer`](pve-health.timer) (and 2 minutes after boot). Each run appends one JSON line to `/var/log/pve-health/health.jsonl`; the host's Wazuh agent ships it, rules 100900-100902 sort it, and `custom-discord` posts what needs you to **#pve-health**, always with an @. Discord only gets what is broken or about to break; everything else stays in Wazuh.

| Part | Pings (Discord) | Wazuh only |
| --- | --- | --- |
| ZFS `rpool` | not ONLINE, read/write/checksum or data errors, the last scrub found errors, above 85% full | last scrub older than 40 days |
| Every disk (both NVMe + the 2 TrueNAS HDDs, the host is the only one that can read their SMART) | SMART failing, a disk gone, a failed self-test, NVMe critical warning / spare low / media errors up, the drive's own warning or critical temperature-time counters up, **life left** at 85%, 75%, then every 5%; HDD reallocated / pending / uncorrectable sectors up, cable (CRC) errors up, HDD at its own temperature limit (60 C) | unsafe shutdowns up (this platform adds one per reboot) |
| CPU | the kernel says it's throttling, or the package at 80 C (its crit 88 minus 8) for 10 min | above its own "high" (70 C) |
| GPU (NVS 510, display only) | at its own max (95 C) | |
| NIC (I225-V, `igc`) | link down, below 2500 Mb/s, PCIe link lost, resets / tx hangs repeated (3 in 10 min) | a single reset |
| PCIe (AER) | an uncorrectable error count up | a corrected error count up |
| ECC RAM | an uncorrected error, or the corrected count up (at most once a day) | |
| Kernel log | NVMe resets / timeouts repeated (3 in 10 min) or a drive dropped, an uncorrected machine-check error, a VM's QEMU OOM-killed or crashed | a single NVMe reset, another process OOM-killed |
| Boot | the previous boot ended without a clean shutdown (power loss, crash, hard reset) | a clean reboot |

A lasting problem pings when it starts and then once a day while it lasts (not every 5 minutes); when it clears, that's a Wazuh note. A part of the check that fails 3 runs in a row pings too. If the NIC dies completely nothing can reach Wazuh: that's the "agent disconnected" ping (rule 504) in #agents.

State: `/var/lib/pve-health/state.json` (what the last run saw, the journal cursor, when each problem last pinged). A replaced disk stays "gone" until you delete its entry there (or the whole file: the first run after that only records, no pings about counters).

Install on the host (as root):

```bash
install -m 755 -o root -g root pve-health.py /usr/local/sbin/pve-health.py
install -m 644 pve-health.service pve-health.timer /etc/systemd/system/
install -m 644 logrotate-pve-health /etc/logrotate.d/pve-health
install -d -m 755 /var/log/pve-health /var/lib/pve-health
touch /var/log/pve-health/health.jsonl
pve-health.py --dry-run          # prints the line, writes nothing
systemctl daemon-reload && systemctl enable --now pve-health.timer
```

Then add the `<localfile>` from [`pve-health.localfile.xml`](../wazuh/pve-health/pve-health.localfile.xml) to the agent's `ossec.conf`, and on wazuh-home the rules ([`manager-pve-health-rules.xml`](../wazuh/pve-health/manager-pve-health-rules.xml)), the `rule_id 100902` integration block and a `pve-health` webhook in `discord-webhooks.json` (until it's there, alerts go to #maintenance-pve).

---

## Wazuh agent

Agent `pve-home` (installed 2026-11-28, after the manager moved to its own VLAN), same steps as every other host:

1. In the GUI shell (**pve-home > Shell**), run the install command from the Wazuh dashboard (*Agents > Deploy new agent*: Linux DEB amd64, the manager's address, the agent name). Install `lsb-release` first (`apt install lsb-release`): the agent's install script needs it and Proxmox doesn't ship it. If the first attempt failed half-way, `dpkg --purge wazuh-agent` before trying again.
2. Keep the enrolment password out of the shell history: type it with `read -rsp` into a variable, or start the line with a space (`HISTCONTROL=ignoreboth`). Remove a line that slipped in with `history -d <n>`. If the agent is already installed, the password can also go into `/var/ossec/etc/authd.pass` (`640 root:wazuh`) for one restart; delete that file afterwards.
3. Add the Wazuh apt repository (so the nightly check sees new agent versions), then `apt-mark hold wazuh-agent`.
4. Append [`host-maint.localfile.xml`](../wazuh/maintenance/host-maint.localfile.xml) to `/var/ossec/etc/ossec.conf`, `systemctl restart wazuh-agent`.

OPNsense lets `PVE` reach wazuh-home on 1514 and 1515 (`Wazuh_Agent_Ports`). Check on wazuh-home: `/var/ossec/bin/agent_control -l` lists `pve-home` as Active. Upgrades come from the manager like for every agent ([`UPGRADE.md`](../wazuh/UPGRADE.md)).

---

## TrueNAS log pull (`fetcher`)

pve-home mounts nothing: TrueNAS pulls the nightly log from `/srv/logs` as
`fetcher`, the same way as from every VM.

- `fetcher`: password locked, not in the `users` group, key line
  `from="<truenas-ip>",restrict ecdsa-sha2-nistp521 ...` in
  `/home/fetcher/.ssh/authorized_keys`.
- [`sshd_config-pve`](sshd_config-pve) is `/etc/ssh/sshd_config`: Proxmox's
  own file edited in place: port 2222 like every other host, root by key
  only (`PermitRootLogin prohibit-password`, `PasswordAuthentication no`),
  no X11 forwarding, the (empty) `sshd_config.d` include off, and the
  `Match User fetcher` block at the end (SFTP only, no forwarding).
  `/root/.ssh/authorized_keys` holds the admin key plus Proxmox's own
  `root@pve-home` RSA key (the host's key for SSH to itself; keep it).
  It's a link into `/etc/pve/priv/`: edit it with `cat > /root/.ssh/authorized_keys`
  (writes through the link), never `sed -i`, which would replace the link
  with a plain file.
- Post-quantum since 2026-12-10, like every host (root README, *SSH on every
  host*): ML-KEM / sntrup761 key exchange only, P-384 host key only, ECDSA
  P-521 login keys only. Checked first that nothing Proxmox needs uses SSH
  here: single node (no `corosync.conf`), storage only `dir` + `zfspool`, no
  replication jobs. So the `root@pve-home` RSA key is refused now; it only
  matters if this ever becomes a cluster, then allow `rsa-sha2-512` again.
- At the move to the management VLAN (2026-11-28) only `PVE_HOST` in
  TrueNAS's `truenas-script.env` (and its known host key) changed; the
  firewall rule for TrueNAS to the host (2222) uses the `PVE` alias.

## fail2ban

Like every other host since 2026-11-29: an sshd jail on the real port, its bans shipped to Wazuh (#fail2ban on Discord).

```bash
apt install fail2ban rsyslog
```

rsyslog is there for `/var/log/auth.log`, the file the jail reads (Proxmox only logs to the journal by default). `/etc/fail2ban/jail.local` = [`jail-pve.local`](jail-pve.local) (port 2222, 3 tries in 10 minutes, banned for 1 hour), then `systemctl enable fail2ban && systemctl restart fail2ban`. The Wazuh agent tails `/var/log/fail2ban.log` with the block from [`fail2ban-agent.localfile.xml`](../wazuh/fail2ban/fail2ban-agent.localfile.xml) appended to `/var/ossec/etc/ossec.conf`.

Checks: `fail2ban-client status sshd` lists `/var/log/auth.log`; `fail2ban-client set sshd banip 192.0.2.1` posts to #fail2ban and shows up in `nft list ruleset | grep f2b`; then `fail2ban-client set sshd unbanip 192.0.2.1`. Bans block the SSH port only, so a ban never takes the GUI or the VMs with it.

## pve-overview

[`pve-overview`](pve-overview): one command that prints the whole host + VM resource picture, so there's no clicking through the GUI per VM.

What it shows, top to bottom:

- **Host CPU**: model, sockets, physical cores, threads, SMT on/off.
- **Host memory**: total / used / available, with the ZFS ARC split out (the ARC counts as "used" RAM, which makes the host look fuller than it is).
- **Load, uptime, kernel, PVE version.**
- **One row per VM**: vCPUs, CPU % (5-minute average of the VM's own vCPUs, same source as the GUI graphs), CPU type, core affinity, RAM, RAM actually used, balloon setting.
- **ZFS pools** and their health, plus the room left for new VM disks on each Proxmox ZFS storage: what ZFS really lets you use (the raw `zpool` FREE is a bit higher, ZFS keeps a reserve), how much you can use while keeping the pool under 80% full (ZFS slows down when fuller), and the size given to VM disks vs what they really use (the disks are thin).
- **CPU vulnerabilities**: each kernel mitigation flagged ok / mitig / partial / VULN.
- **Totals and ratios**: vCPUs allocated vs threads and physical cores, RAM allocated vs host total.
- **RAM budget** (worst case, every running VM uses all of its RAM): what's left for Proxmox itself after the ARC limit, marked OK / LOW / OVER, and which stopped VMs could be started right now without eating the reserve.

Install on the host (as root):

```bash
install -m 0755 pve-overview /usr/local/bin/pve-overview
pve-overview
```

Needs root (`pvesh` does) plus `python3`, `lscpu` and `free`, all on a stock PVE install. Read-only: it changes nothing on the host.

Settings at the top of the script:

| Setting | Default | Meaning |
| --- | --- | --- |
| `HOST_RESERVE_MIB` | `2048` | RAM Proxmox itself should always keep free; below it the budget says LOW |
| `ARCSTATS` | `/proc/spl/kstat/zfs/arcstats` | where the ARC numbers come from (env override) |
| `CONF_DIR` | `/etc/pve/qemu-server` | where the VM configs are read from (env override) |
