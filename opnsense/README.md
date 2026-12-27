# OPNsense firewall

The firewall / router box, on its own hardware, separate from the [Proxmox host](../proxmox/README.md). Running bare metal means a Proxmox reboot or crash never takes the network down with it.

This page only covers the box itself: hardware, OS, plugins, its time service, its SSH and its health / update check. How its block log reaches Wazuh and Discord is in [`wazuh/opnsense/`](../wazuh/opnsense/README.md).

---

## Hardware

| Part | What's in it |
| --- | --- |
| **Machine** | Lenovo ThinkCentre M710q Tiny |
| **CPU** | Intel Core i5-7400T, 4 cores / 4 threads (2.4 GHz, 35 W), AES-NI active |
| **RAM** | 16 GB DDR4-2400 (2× 8 GB Crucial SO-DIMM, both channels) |
| **Storage** | 1× Micron 2200 256 GB NVMe (`MTFDHBA256TDV`) |
| **NICs** | 2× gigabit Intel, see the table below |

| Port | Chip | Where | FreeBSD name | Used as |
| --- | --- | --- | --- | --- |
| 1 | Intel I219-V | onboard | `em0` | **WAN** |
| 2 | Intel I210 | M.2 A+E key adapter (KALEA-INFORMATIQUE), in the Wi-Fi card's slot | `igb0` | **LAN** |

AES-NI matters on a firewall: it's what keeps AES-based VPNs (IPsec, OpenVPN) and TLS cheap on a 35 W CPU. WireGuard, and so Tailscale, uses ChaCha20 instead and doesn't need it. OPNsense uses it once the `aesni` module is loaded; the supported modes show up under `sysctl dev.aesni.0.%desc`.

The M710q Tiny has only one Ethernet port and no PCIe slot: the board has the footprint for one, but it's unpopulated (more than just the connector is missing), so it can't be used. The second port comes from the M.2 A+E slot meant for the Wi-Fi card: a small adapter with an Intel I210 on it and its RJ45 port on a short cable. Both NICs are Intel, on purpose: FreeBSD's Intel drivers (`em` for the I219, `igb` for the I210) are the most solid ones, Realtek cards are the usual source of drops and odd link problems on OPNsense.

---

## Software

- **OPNsense** on FreeBSD, installed on UFS (single disk, journaled soft-updates).
- **Single disk, no mirror.** If the NVMe dies the box goes down until it's replaced, so the config is what has to survive: `os-git-backup` pushes every config change to a private repo on a self-hosted Forgejo running on TrueNAS, and a reinstall + config import gets the box back.
- **CPU microcode** comes from `os-cpu-microcode-intel`, loaded at boot, so the i5 gets Intel's security fixes without waiting for a BIOS update.

Installed plugins:

| Plugin | What for |
| --- | --- |
| `os-chrony` | chrony time service with NTS, replaces the built-in ntpd (see [Time](#time-chrony-with-nts)) |
| `os-cpu-microcode-intel` | Intel CPU microcode updates at boot |
| `os-dmidecode` | hardware info (RAM, board) in the GUI |
| `os-git-backup` | config backup on every change, pushed to self-hosted Forgejo on TrueNAS |
| `os-isc-dhcp` | ISC DHCP server |
| `os-smart` | SMART for the NVMe. It brings `smartctl`, which the [health check](#health-check-and-update-check-opnsense-health-maintenance) uses to read the SSD and start its self-tests. Services > SMART shows health, attributes and the error log, and starts a self-test by hand; it also adds a SMART dashboard widget |
| `os-tailscale` | Tailscale |
| `os-wol` | Wake-on-LAN for the desktop PC in VLAN 10 (the Pi-hole used to send it, until it left VLAN 10) |

---

## Time: chrony with NTS

OPNsense is the time source for every VLAN except Guest: each host asks its own VLAN's gateway. The firewall itself takes its time from the internet with **NTS** (Network Time Security, RFC 8915), so a forged or changed answer on the way can't shift the clock. Certificate checks, TOTP codes, log timestamps and the Wazuh correlation all depend on correct time.

The built-in time service (ntpd) can't do NTS, so the `os-chrony` plugin replaces it. chrony keeps the firewall's own clock and answers the VLANs on UDP 123. Inside the network the clients keep using plain NTP to OPNsense; only the firewall talks NTS to the internet.

### How NTS works

1. **Key exchange (NTS-KE), rarely.** chrony opens a TLS connection to each server on TCP 4460, checks the server's certificate like a browser does, agrees on two keys and gets a handful of cookies (sealed so that only the server can open them). The connection is then closed.
2. **Normal NTP, signed.** Time requests stay on UDP 123. Each one carries a cookie and a signature; the server opens the cookie, checks the signature and answers with the time, its own signature and a fresh cookie, so no cookie is used twice. An answer changed on the way fails the check and is dropped.

The time itself isn't encrypted, only protected against changes. The extra cost is a slightly bigger packet and microseconds of crypto; NTP already corrects for the network delay, so accuracy stays the same. Because the certificate check needs a roughly correct clock, NTS only fails if the box boots with a clock that is far off (dead CMOS battery); the box's hardware clock prevents that.

### Settings (Services > Chrony > General)

| Field | Value | Why |
| --- | --- | --- |
| Enable | on | |
| Listen Port | `123` | the default `323` is chrony's command port; clients ask on 123 |
| NTS Client Support | on | every peer below must support NTS |
| NTS Disable Certcheck | off | turning it on would weaken NTS |
| NTP Peers | `nts.teambelgium.net`, `ptbtime1.ptb.de`, `ntppool1.time.nl`, `time.cloudflare.com`, `nts.netnod.se` | nearby public NTS servers (Belgium, the German national time institute, SIDN in the Netherlands, Cloudflare anycast, Netnod in Sweden); five sources so a wrong one is outvoted |
| Fallback Peer | empty | meant for an internal trusted server, there is none |
| Allowed Networks | each VLAN that uses OPNsense for time (not Guest) | if empty, chrony doesn't listen at all and only sets its own clock |

The NTP Pool zones (`*.pool.ntp.org`) don't offer NTS, so they can't be peers here.

In **Services > Network Time > General** all time servers are removed: that stops ntpd and frees port 123, since only one of the two can listen on it. Only pressing the stop button on that page isn't enough: while servers are listed, ntpd starts again on the next boot or WAN address change, binds each VLAN gateway's own address on 123 and answers the clients instead of chrony (`chronyc clients` stays empty). The firewall rules don't change: each VLAN's NTP rule still decides who may ask the firewall. The firewall's own outgoing NTS traffic (TCP 4460, UDP 123) is allowed like all its own traffic.

### Checks (OPNsense shell)

```sh
sockstat -4l | grep ':123'   # only chronyd
chronyc -N authdata          # every peer: Mode NTS, Cook 8, NAK 0
chronyc -N sources           # one ^* (followed), the rest ^+ (combined), Reach 377
chronyc clients              # the hosts asking OPNsense for the time
```

Without `-N`, `chronyc sources` shows each server by the reverse name of its address, e.g. Netnod as `gbg1-ts.nts.netnod.se`. The same data is in the GUI tabs Sources, Source Stats, Tracking and Auth Data.

Clients point at the firewall in their own config or through DHCP, e.g. the Proxmox host in [`proxmox/chrony-local-opnsense.sources`](../proxmox/chrony-local-opnsense.sources).

---

## SSH (post-quantum, since 2026-12-10)

Same standard as every Linux host (root README, *SSH on every host*), set in the GUI because OPNsense rebuilds `/usr/local/etc/ssh/sshd_config` from its own settings. Its OpenSSH is newer than the hosts', so it also offers a post-quantum host key.

### Settings (System > Settings > Administration > Secure Shell)

| Field | Value | Why |
| --- | --- | --- |
| Root Login | on | root is the only SSH user here, key only |
| Authentication Method | password login off | |
| SSH port | `2222` | the same port as every other host; the `OPNsense_Admin_Ports` alias (443, 2222) lets the admin devices in on VLANLAN and Tailscale. 2222 went into the alias **before** the port changed, so the firewall never blocked the new port |
| Listen Interfaces | LAN, Tailscale, VLANMGMT | LAN only as the emergency cable port |
| Key exchange algorithms | `mlkem768x25519-sha256`, `sntrup761x25519-sha512`, `sntrup761x25519-sha512@openssh.com` | post-quantum only. Not `mlkem768nistp256-sha256`: its classical half is P-256, which the advisory flags |
| Host key algorithms | `ssh-mldsa44-ed25519`, `ecdsa-sha2-nistp384` | ML-DSA-44 (hybrid with Ed25519) is a post-quantum signature, offered to clients that know it; Termius doesn't yet (with only that one, its handshake fails with "Unable to exchange encryption keys") and takes P-384 like on every host |
| Public key signature algorithms | `ecdsa-sha2-nistp521` | root's Termius key is ECDSA P-521; an Ed25519 key is refused |
| Ciphers, MACs, Rekey Limit | System defaults | the defaults of its recent OpenSSH are fine |

Root's key lives in **System > Access > Users > root > Authorized keys** (OPNsense writes `authorized_keys` from there, so a hand edit of the file is undone).

### The P-384 host key

OPNsense keeps its host keys in `/conf/sshd/` (`ssh_host_{rsa,ecdsa,ed25519,mldsa44_ed25519}_key`) and its sshd config loads them by name. Picking `ecdsa-sha2-nistp384` in the dropdown only chooses what's *offered*; it creates nothing, and the stock ECDSA key is P-256. So the ECDSA key file was replaced by a P-384 one under the same name. That survives reboots and updates: the openssh plugin (`/usr/local/etc/inc/plugins.inc.d/openssh.inc`) only regenerates a key type when its file or its `.pub` is missing.

```sh
cp -p /conf/sshd/ssh_host_ecdsa_key /root/ssh_host_ecdsa_key.p256.bak
cp -p /conf/sshd/ssh_host_ecdsa_key.pub /root/ssh_host_ecdsa_key.pub.p256.bak
rm /conf/sshd/ssh_host_ecdsa_key /conf/sshd/ssh_host_ecdsa_key.pub
/usr/local/bin/ssh-keygen -t ecdsa -b 384 -N '' -C root@opnsense-home.localdomain -f /conf/sshd/ssh_host_ecdsa_key
chmod 640 /conf/sshd/ssh_host_ecdsa_key.pub     # same mode as the other .pub files there
ssh-keygen -lf /conf/sshd/ssh_host_ecdsa_key.pub # 384 SHA256:... (ECDSA): compare with Termius's prompt
configctl openssh restart
```

On a reinstall, `/conf/sshd/` starts empty again and the plugin makes a P-256 key: repeat the block above, or SSH clients that only know P-384 (Termius) can't connect.

### Checks (OPNsense shell)

```sh
grep -nE '^(Port|HostKey|HostKeyAlgorithms|KexAlgorithms|PubkeyAcceptedAlgorithms)' /usr/local/etc/ssh/sshd_config
ssh-keygen -lf /conf/sshd/ssh_host_ecdsa_key.pub   # 384 ... (ECDSA)
```

---

## Health check and update check (`#opnsense-health`, `#maintenance`)

OPNsense has no Wazuh agent, so [`opnsense-monitor.py`](opnsense-monitor.py) sends its result itself: one syslog line over UDP to rsyslog on wazuh-home, the same road the firewall log already takes (any program can send a syslog packet; rsyslog sorts them by program name). Nothing changes in OPNsense's own logging settings. The wazuh-home side (rsyslog filter, Wazuh rules, Discord) is in [`wazuh/opnsense/`](../wazuh/opnsense/README.md#health-check-and-update-check).

| Mode | When | Goes to |
| --- | --- | --- |
| `health` | every 5 min | **#opnsense-health**, only what's broken, always with an @ |
| `report` | every night at 05:00 | **#maintenance** (OPNsense category), every night: green, blue when an update is waiting, an @ the first night a new one shows up |

**Health**, Discord only gets what's broken or about to break; the rest stays in Wazuh:

| Part | Pings | Wazuh only |
| --- | --- | --- |
| WAN | 9.9.9.9 and 1.1.1.1 both unanswered (OPNsense's own gateway monitoring is off). Discord can't be reached while the WAN is down, so when it's back: "WAN was down from .. to .. (N min)" | |
| WireGuard | a tunnel's last handshake older than 5 min: the VPS polls CrowdSec through it every 10 s, so old = tunnel down = the vault is down from outside | |
| Tailscale | not Running | |
| Services | chronyd, configd, cron, dhcpd, hostwatch, openssh, syslog-ng, tailscale, unbound, webgui, wireguard: one not running 2 runs in a row | |
| pf | disabled, or the state table above 80% | |
| NICs | WAN or LAN link down, or below 1000 Mb/s | |
| SSD | SMART failing, critical warning, spare low, media errors up, minutes above its own warning/critical temperature up, life left at 85%, 75%, then every 5%, a failed self-test | unsafe shutdowns up, error-log entries up |
| Disk / CPU / memory | `/` above 85% full (the box has one disk and one partition, so that's all of it; same limit as the Proxmox pool), CPU at TjMax - 8 (72 C) for 10 min, under 10% memory available for 10 min, network buffers (mbufs) ran out | |
| GUI certificate | expires in under 30 days. It checks the certificate the GUI actually serves (read from lighttpd's config), not the ones stored in System > Trust, so switching certificates in the GUI needs no change here | |
| Boot | a reboot where the SSD counted an unsafe shutdown (power loss, crash, hard reset) | any other reboot |

A lasting problem pings when it starts and then once a day; when it clears, that's a Wazuh note. A part of the check that fails 3 runs in a row pings too. The script also starts the SSD's **self-tests** (os-smart can't schedule them): short every Wednesday at 20:00, long on the first Sunday of the month at 21:00, same as the Proxmox host.

**Report**: `configctl firmware probe` (what **Check for updates** in the GUI does: refreshes the package lists, installs nothing), then `configctl firmware product`. The message shows the installed and latest version, the packages waiting (`old -> new`), whether a reboot is needed, and a new major release (e.g. 27.1). It never updates: that stays a manual click in **System > Firmware > Status**.

State: `/var/db/opnsense-monitor/` (`health.json`, `report.json`). Delete a file to start over; the first run after that only records counters.

### Install (OPNsense shell)

The script goes to `/usr/local/sbin/opnsense-monitor.py`, the configd action to `/usr/local/opnsense/service/conf/actions.d/actions_homelab.conf` (from [`actions_homelab.conf`](actions_homelab.conf)). Both are files of our own, so firmware updates leave them alone.

```sh
chmod 755 /usr/local/sbin/opnsense-monitor.py
opnsense-monitor.py health --dry-run      # prints the line, sends and saves nothing
opnsense-monitor.py report --dry-run      # same; runs the update check (~30 s)
service configd restart
configctl homelab health                  # a real run: the line lands on wazuh-home
```

Then two jobs in **System > Settings > Cron**, **+**:

| Minutes | Hours | Days / Months / Weekdays | Command | Description |
| --- | --- | --- | --- | --- |
| `*/5` | `*` | `*` | Homelab health check (to Wazuh) | health every 5 min |
| `0` | `5` | `*` | Homelab update check (to Wazuh) | nightly update check |

The commands show up in the dropdown once configd has been restarted.
