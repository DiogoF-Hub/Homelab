# Pi-hole Setup

This folder contains my **Docker-based Pi-hole configuration and automation scripts**, running on a dedicated **Debian 13 VM in Proxmox**, alone in its own VLAN (VLAN 25, `192.168.25.2` since 2026-11-28), serving the LAN and the other internal VLANs.

Until October 2026 this was an Ubuntu Server VM, and Squid ran on a second Ubuntu VM (`proxy-home`). Both were merged into this one Debian 13 VM to save RAM on the Proxmox host; the Pi-hole configuration in this folder carried over unchanged. On 2026-11-28 Squid and the Vault VM's DNS moved off this VM to the dedicated `dmz-gw` VM (see below), so this is a plain Pi-hole again.

It is a **two-container stack**, not just Pi-hole:

* **`pihole`** does the blocking, the local DNS records, and the HTTPS-only web interface
* **`dnsproxy`** ([`adguard/dnsproxy`](https://github.com/AdguardTeam/dnsproxy)) sits behind it as a **DNS-over-HTTPS forwarder** to Quad9, bound to loopback only

Both run with `network_mode: host`, so nothing leaves the box as plaintext DNS except the two bootstrap lookups that resolve the DoH endpoint itself.

Until 2026-11-28 this Pi-hole was also the **DNS chokepoint for the Vaultwarden VM**, and the same VM ran **Squid**, its HTTP/HTTPS egress chokepoint, plus the DNS sidecar that ships every Vault VM query into Wazuh. All three moved to the `dmz-gw` VM, a second Pi-hole in its own VLAN that only serves the Vault VM (see [`../dmz-gw/README.md`](../dmz-gw/README.md)), so the Vault VM has no path to the LAN at all. This VM keeps its own Wazuh agent (`pihole-home`): fail2ban, `dpkg.log` and the nightly report.

Everything here is public for transparency and to help others learn, but you **must adapt the configuration to your own environment** before using it. The IPs, hostnames, and tailnet name in `docker-compose.yml` are **example values**.

---

## 📂 Structure

```
pihole/
├── .env                      # FTLCONF_webserver_api_password (committed EMPTY, see warning below)
├── docker-compose.yml        # The whole stack: dnsproxy + pihole, the fixed settings as env vars
├── blocklist.txt             # 79 adlist URLs, paste into Adlists
├── cookielist_whitelist.txt  # 223 cookie-consent (CMP) domains to allowlist
├── manual_domains_block.txt  # REGEX blacklist entries (not exact domains)
├── mycustom_list.txt         # 27 exact domains to block
├── main.sh                   # Nightly maintenance, deployed to /root/pihole/main.sh. Reboots only if needed
├── start-containers.sh       # @reboot bring-up, also what deploys freshly pulled images
├── pihole-shutdown.service   # systemd hook: `docker compose down` on every shutdown/reboot
├── root_crontab.txt          # The two root crontab entries
├── host-hardening/           # The VM's own hardening files, as deployed (see Host hardening)
└── README.md                 # This documentation
```

Two paths live on the **host**, not in the repo, and both have to exist:

| Host path | What it is |
| --------- | ---------- |
| `/home/pi/pihole/` | Where the compose stack and `start-containers.sh` are deployed. Hardcoded in both scripts, so don't move it. |
| `/root/pihole/main.sh` | Where `main.sh` is deployed (root-owned, mode 700): root's cron runs it, and it holds no secrets but runs apt and reboots, so it lives with root like the other hosts' nightly scripts (`/root/wazuh/main.sh`, `/root/vps/main.sh`). |
| `/home/pi/pihole/data/etc-pihole/` | Bind mount for `/etc/pihole` (gravity DB, FTL DB, TLS cert). **Create it before the first `up`.** |
| `/srv/logs/` | Where `main.sh` writes its three logs (`system/`, `docker/`, `gravity/`), world-readable. TrueNAS pulls them every night as the SFTP-only `fetcher` user; the VM mounts nothing. |

---

## 🌐 DNS Flow

```
LAN + internal VLANs ────────────┐
                                 ├──> Pi-hole :53  (192.168.25.2)
guest wifi ──> OPNsense Unbound ─┘        │  blocking, local records, query log
               (guest VLAN gateway)       │
                                          │  upstream = 127.0.0.1#5335
                                          ▼
                                     dnsproxy :5335  (loopback only)
                                          │
                                          │  DoH
                                          ▼
                          https://dns.quad9.net/dns-query
```

Most clients point **straight at Pi-hole** (each VLAN's DHCP hands out `192.168.25.2`). The guest wifi is the exception: those devices resolve through OPNsense Unbound, which forwards to Pi-hole. That one indirect path is what drives the rate-limiting choice further down.

`9.9.9.9` / `149.112.112.112` appear in the compose as **bootstrap only**. They resolve the hostname `dns.quad9.net` at startup, they are not used to answer client queries. Actual resolution is **Quad9** (drops known malicious domains), encrypted end to end. Quad9 has no adult-content filter, so SafeSearch is forced on the big search engines with CNAME records instead (see below). Earlier the upstream was Cloudflare Family (`family.cloudflare-dns.com`, malware + adult filtering).

---

## ⚙️ Configuration Overview

### **Environment (`.env`)**

Only one variable:

```bash
FTLCONF_webserver_api_password=YourStrongPassword
```

> ⚠️ **`pihole/.env` is tracked by git and is NOT in `.gitignore`.** It is committed with an empty value on purpose. Fill it in on the VM, but don't commit the filled-in version.

---

### **`dnsproxy` service**

```yaml
command: >
  -l 127.0.0.1
  -p 5335
  -u https://dns.quad9.net/dns-query
  -b 9.9.9.9:53
  -b 149.112.112.112:53
  --cache
```

| Flag | Why |
| ---- | --- |
| `-l 127.0.0.1` | Loopback only. With host networking this is what keeps it off the LAN. |
| `-p 5335` | Non-standard port, stays clear of Pi-hole on 53. |
| `-u` | Upstream DoH endpoint. |
| `-b` | Plain-DNS bootstrap, used once to resolve the DoH hostname. |
| `--cache` | Local cache, cuts repeat round trips to Quad9. |

---

### **`pihole` service**

Settings are split in two on purpose:

* **In the compose** (`FTLCONF_*` environment variables): the ones that are part of how the stack works and never change from the UI: upstream, listening mode, web port, NTP off, SafeSearch, iCloud Private Relay.
* **In the web UI**: the ones that get edited now and then (local records, conditional forwarding, ...).

The reason: any setting supplied via `FTLCONF_*` becomes **read-only in the web UI and CLI**, and it is applied again at every container start. A setting you'd like to tweak in the UI therefore can't live in the compose. The compose has a comment block listing the UI ones, so nobody adds them back as variables.

#### In the compose

| Variable | Purpose |
| -------- | ------- |
| `FTLCONF_dns_specialDomains_iCloudPrivateRelay` | `false`, so iCloud Private Relay is not blocked. Mostly to kill the persistent dashboard warning. |
| `FTLCONF_dns_cnameRecords` | Forces SafeSearch: `google.com` and the Google country domains in use point at `forcesafesearch.google.com`, `www.bing.com` at `strict.bing.com`, `duckduckgo.com` at `safe.duckduckgo.com` (YouTube left alone). Format: `<domain>,<target>` pairs separated by `;`. Needed because Quad9 doesn't filter adult content. |

`TZ`, NTP, the upstream, the web port and the reachability settings are below.

#### Set in the web UI

Not in the compose (see above). Each one can be found under **Settings > All settings** (switch on Expert mode) by its `pihole.toml` key; most also have their own page.

| Setting (`pihole.toml` key) | Where / value | Why |
| --------------------------- | ------------- | --- |
| `dns.domain.name` | `localdomain` | Local DNS domain, the same one OPNsense's DHCP hands out. |
| `dns.hosts` | **Settings > Local DNS Records**. `0.0.0.0` and `::` for `wpad` and `wpad.localdomain`, plus any record Unbound doesn't already know | Sinkholes Web Proxy Auto-Discovery, so a hostile network can't serve a PAC file that silently reroutes traffic. Generic hardening, keep it. Hosts with a DHCP lease don't need a record here: Unbound knows their names, and a stale copy here would shadow the lease. |
| `dns.revServers` | **Settings > DNS > Conditional forwarding**, one line per VLAN: `true,192.168.173.0/24,192.168.25.1,localdomain` (same for each `/24`), plus `true,100.64.0.0/10,100.100.100.100,<your-tailnet>.ts.net` | Reverse lookups (PTR) for a range go to the server that knows the names: OPNsense Unbound on the Pi-hole VLAN's gateway, because OPNsense is also the DHCP server. The Tailscale CGNAT range goes to MagicDNS. Format: `<enabled>,<range>,<server>[#port][,<domain>]`. |
| `dns.bogusPriv` | **Settings > DNS**, "Never forward reverse lookups for private IP ranges": on | Private-range PTR lookups are answered locally (NXDOMAIN) instead of going upstream, so the internal layout never leaks. `revServers` still wins for the ranges it covers. |
| `webserver.api.excludeDomains` | `^wpad\.` and `\._dns-sd\._udp\.`, one per line | Hides wpad noise and Bonjour `_dns-sd._udp` service discovery chatter from Top Domains and the Query Log **without blocking them**. |
| `dns.rateLimit.count`, `dns.rateLimit.interval` | **Settings > DNS > Rate-limiting**: both `0` (off) | See Rate limiting below. |

> **Backslash gotcha:** the escaping rule differs by where you write a regex.
> * **Web UI textarea:** single backslash, e.g. `^wpad\.`.
> * **Env var / compose:** single backslash too. FTL does no unescaping on env values, it stores the raw bytes.
> * **`pihole.toml`:** doubled, e.g. `^wpad\\.`, because TOML basic strings process escapes.
>
> A doubled backslash in the UI or an env var still compiles as a valid regex (escaped literal backslash + any-char), so FTL logs no error, it just silently never matches anything.

#### Rate limiting

Set in the UI to `0` / `0`, which disables rate limiting.

This is deliberate and it is a real tradeoff. Pi-hole rate limits **per source IP**. Direct clients each get their own budget, which is fine, but everything from the **guest wifi arrives via OPNsense Unbound as a single source IP**. The whole guest network's aggregate volume lands in one bucket and trips the default 1000/60s limit, which would blackhole guest DNS entirely.

Disabling it is the blunt fix. If nothing in your network reaches Pi-hole through a forwarder, leave the defaults alone.

#### Reachability

`FTLCONF_dns_listeningMode: 'all'` with `network_mode: host` makes Pi-hole answer on every interface, LAN and Tailscale. `FTLCONF_dns_reply_host_force4: 'false'` (no fixed `FTLCONF_dns_reply_host_IPv4`) makes `pi.hole` resolve to the address of the interface the query came in on: the LAN address on the LAN, the Pi-hole's own Tailscale address (100.x) over Tailscale.

Forcing the LAN address used to work while Proxmox was the Tailscale subnet router, because Proxmox rewrote the source address of tailnet traffic. With OPNsense as the subnet router (no source rewrite), a tailnet device reaching `pi.hole` on the LAN address gets its reply from the Pi-hole VM through `tailscale0` (the VM runs Tailscale itself) instead of back through OPNsense, and the connection hangs. Answering with the Tailscale address keeps the whole connection on Tailscale.

Tailscale admin console > DNS: global nameserver = the Pi-hole's Tailscale address, **Override DNS servers** on, and **search domain `localdomain`** (added 2026-12-02). Without the search domain, short names (`opnsense-home`, `unifi-home`) failed away from home: the device only appended the tailnet's own `ts.net` domain, so the Pi-hole never got `<name>.localdomain` to forward to Unbound. At home it worked because DHCP hands out `localdomain`. A device with "Use Tailscale DNS" off gets none of this.

After changing any `FTLCONF_*` value, apply it with `docker compose up -d`: `docker compose restart` keeps the old environment.

#### Other

| Variable | Purpose |
| -------- | ------- |
| `TZ` | `Europe/Luxembourg`, so the query log timestamps make sense. |
| `FTLCONF_ntp_ipv4_active`, `FTLCONF_ntp_ipv6_active`, `FTLCONF_ntp_sync_active` | All `false`: no NTP server on 123 and FTL leaves the clock alone. The router serves NTP to the LAN, and the host keeps its own time with `systemd-timesyncd`. |
| `FTLCONF_dns_upstreams` | `127.0.0.1#5335`, the dnsproxy listener. |
| `FTLCONF_webserver_port` | `443s`. HTTPS only, no port 80 listener. Note there's no `o` (optional) flag, so failing to bind 443 is a hard startup error rather than something FTL shrugs off. |

#### Capabilities

| Capability | Why |
| ---------- | --- |
| `CHOWN` | Fixes ownership on `/etc/pihole` at startup. |
| `NET_BIND_SERVICE` | Binds privileged ports 53 and 443. |
| `SYS_NICE` | Raises FTL scheduling priority. |

#### Ports

There is **no `ports:` block**. `network_mode: host` means the containers bind host ports directly:

* **53** tcp+udp, DNS
* **443** tcp, web interface
* **5335** tcp+udp on loopback, dnsproxy

Because of that, the VM must have nothing else on 53 or 443, or the Pi-hole container will fail to bind. Debian 13 doesn't run `systemd-resolved`, so 53 is free out of the box; on distros that do (Ubuntu), **disable its stub listener** before the first `up`.

---

### **Custom User Files**

| File | Contents | Where it goes in Pi-hole |
| ---- | -------- | ------------------------ |
| **`blocklist.txt`** | 79 adlist URLs, one per line, no comments. | Adlists. Paste-ready, except the two abuse.ch exports (URLhaus, ThreatFox): swap `YOUR-AUTH-KEY` for your abuse.ch Auth-Key first. The old keyless `urlhaus.abuse.ch/downloads/hostfile/` stopped working in 2026-12. |
| **`cookielist_whitelist.txt`** | 223 unique cookie-consent platform (CMP) domains, grouped by vendor. Prevents consent banners from hanging or hiding page content. | Allowlist (exact). **Strip the inline `# ...` comments and `# ----` dividers first.** |
| **`manual_domains_block.txt`** | A **regex**, `(^|\.)xn--`, blocking IDN / punycode domains. | **Regex** blacklist, not the exact-domain one. |
| **`mycustom_list.txt`** | 27 exact domains (ad networks, analytics, telemetry), with `#` section headers. | Blacklist (exact). Strip the headers. |

> Known conflict: `pagead2.googlesyndication.com` is in **both** `mycustom_list.txt` (block) and `cookielist_whitelist.txt` (allow, needed for banner display). Allowlist wins in Pi-hole, so the block entry is dead by design.

---

## 🛠 Scripts

| Script | Purpose |
| ------ | ------- |
| **`start-containers.sh`** | Waits for the network (default route, a nameserver in resolv.conf, DNS resolving; up to 60 s each, like the Vault VM's script), then `docker compose up -d --force-recreate` from `/home/pi/pihole`. Runs `@reboot` via root cron, and `main.sh` calls it directly when no reboot is needed. The `--force-recreate` is what actually **deploys the images `main.sh` pulled**, so it's the second half of the update cycle, not just a boot script. |
| **`main.sh`** | Nightly maintenance, deployed as `/root/pihole/main.sh`, run by root cron at **04:15**. |
| **`pihole-shutdown.service`** | systemd unit, installed to `/etc/systemd/system/`. Runs `docker compose down` from `/home/pi/pihole` on every shutdown or reboot (the Proxmox Shutdown button, `sudo reboot`, `main.sh`'s reboot), before `docker.service` stops. Step 6 below. |

### What `main.sh` actually does

0. **Checks first**: root, a script lock (no two runs at once), and waits up to 5 min for the apt/dpkg lock.
1. **Gravity update, Tue/Thu/Sat only** (`date +%u` 2/4/6, since 2026-12-14): `docker compose exec pihole pihole -g`, while Pi-hole runs. A rebuild rewrites the whole gravity DB, about 10 GiB of SSD writes a day when it ran every night; Sunday is Pi-hole's own weekly gravity job, so the lists are never more than 2 days old. Other days the report says `gravity=skipped (Tue/Thu/Sat only)`. If it fails, the run carries on (the report shows `degraded` and `gravity=failed`): stale blocklists are no reason to skip the security updates.
2. **Image pull, stack still running**: first `docker image prune -f` removes the images the previous run replaced, then for each service (read from `docker compose config --format json` with Python, not `awk` on the YAML, which can pick another service's image through a nested `depends_on` key) it compares the local vs pulled image ID (3 pull retries) and records the old → new version from the image labels for the report. Pulling doesn't touch the running containers, so DNS keeps working here; the new images only go live when the containers are recreated in step 5.
3. **Stop the stack, only for the system update**: `docker compose down`, then polls up to 30s for every service to actually be stopped. Stopped on purpose: if the docker packages get upgraded while containers run, they get killed mid-run. If they don't stop in time, the system update is skipped and the stack is started again.
4. **System update**: `dpkg --configure -a`, `apt-get update`, `openssh-server` upgraded with `UCF_FORCE_CONFFOLD=1` (keeps existing config), `full-upgrade` (with `--force-confdef --force-confold`, so an edited config like `sshd_config` is kept instead of stalling on dpkg's prompt; the new default lands as `<file>.dpkg-dist`; held packages such as `wazuh-agent` are skipped; the `wazuh-agent` hold is set again first if a remote agent upgrade from wazuh-home dropped it), `autoremove --purge`, `clean`. If `apt-get update` fails, the upgrades are skipped but the stack still comes back.
5. **Reboot only if needed**: when a package wrote `/var/run/reboot-required`, or `needrestart -b -k` reports that a newer kernel is installed than the one running (`NEEDRESTART-KSTA` 2 or 3), it reboots and `start-containers.sh` brings the stack back `@reboot`, on the new images. Otherwise it runs `start-containers.sh` itself straight away.

The kernel check matters on Debian: `/var/run/reboot-required` is an Ubuntu habit, and on Debian a kernel update doesn't reliably write it, so the flag alone would skip reboots after kernel updates. **Install `needrestart`** (`sudo apt install needrestart`) for that check. It also restarts, right after each apt run, any service still running an old library (sshd, fail2ban, ...; `NEEDRESTART_MODE=a`, no prompt), which is what makes skipping the reboot safe. Without it the script falls back to the flag file only.

> ⚠️ **DNS is down from step 3 until the stack is back up** (end of the script, or after the reboot): only for the system update, the gravity update and the image pulls happen while Pi-hole answers. Have a second resolver configured on your clients or DHCP. The VM itself resolves through public resolvers (see `/etc/resolv.conf` under Deployment Steps), so it can still update while Pi-hole is down. Hosts whose alerts must never wait on the Pi-hole (`wazuh-home`, dmz-gw) don't use it at all.

6. **Report**: one JSON status line in `/var/log/maint-status.jsonl` (ok / degraded / fail, what failed, apt packages, images updated (on Discord, each with a link to its release notes: `docker-pi-hole` for `pihole`, `dnsproxy` for `dnsproxy`), reboot or containers restarted, held packages with a newer version). The Wazuh agent ships it and Discord gets the nightly report in **#maintenance of the Pi-Hole category**: 🟢 ok, 🔵 ok with an updated image, 🟠 degraded, 🔴 fail, with an @ on anything but a plain 🟢. If the script stops early (apt lock held, the containers don't stop), an EXIT trap still writes a `fail` line saying where. Setup on the Wazuh side: [`../wazuh/README.md`](../wazuh/README.md), "Maintenance report of the other hosts".

Logs, each with 30-day retention pruning:

```
/srv/logs/gravity/gravity-update-YYYY-MM-DD.log
/srv/logs/docker/update-YYYY-MM-DD.log
/srv/logs/system/system-autoupdate-YYYY-MM-DD.log
```

`root_crontab.txt`:

```cron
@reboot /bin/bash -lc '/home/pi/pihole/start-containers.sh' > /dev/null 2>&1
15 4 * * * /bin/bash -lc '/root/pihole/main.sh' > /dev/null 2>&1
```

Same cron line format as the other hosts' nightly scripts (wazuh-home 03:30, Pi-hole 04:15, dmz-gw 04:30, VPS 05:00, Vault VM 05:35); the file's header has the full order.

Both entries must be in **root's** crontab. `main.sh` runs `apt-get` and `reboot` with no `sudo`, so it fails as a normal user.

---

## 🚀 Deployment Steps

1. **Prepare the host**

   ```bash
   sudo mkdir -p /home/pi/pihole/data/etc-pihole
   ```

   Make sure nothing holds port 53 or 443 (see Ports above). Logs go to `/srv/logs` (edit `LOG_DIR` in `main.sh` to change it).

   The **VM's own resolvers** are public ones, not its own Pi-hole, so the host (apt, Docker pulls, the Wazuh agent) keeps resolving while the container is down or restarting. They come from DHCP: the VM's static mapping in OPNsense (VLAN 25) hands out Quad9 (`9.9.9.9`) and Cloudflare (`1.1.1.3`), and dhcpcd writes them into `/etc/resolv.conf`. Check:

   ```bash
   cat /etc/resolv.conf     # nameserver 9.9.9.9 and 1.1.1.3, "Generated by dhcpcd"
   ```

   Until 2026-11-29 the file was pinned by hand to `1.1.1.3`, with `nohook resolv.conf` in `/etc/dhcpcd.conf` so DHCP couldn't rewrite it. That line is now commented out (`#nohook resolv.conf`), so the DHCP mapping is the one place to change. dhcpcd only reads its config at start: after editing `/etc/dhcpcd.conf`, reboot (or restart dhcpcd) and check the file again.

2. **Adapt `docker-compose.yml` to your network**

   At minimum `TZ`, and the Google country domains in `FTLCONF_dns_cnameRecords`. The local records, conditional forwarding and the rest are set in the web UI after the first start (step 4).

3. **Set your password**

   ```bash
   # pihole/.env
   FTLCONF_webserver_api_password=YourStrongPassword
   ```

4. **Start the stack (first run only)**

   ```bash
   docker compose up -d
   ```

   Sanity check that FTL consumed every variable:

   ```bash
   docker logs pihole 2>&1 | grep FTLCONF
   ```

   It prints an `N FTLCONF environment variables found (X used, Y invalid, Z ignored)` line, plus "did you mean" suggestions for anything it didn't recognize.

   Then log in to the web UI and set everything in [Set in the web UI](#set-in-the-web-ui).

5. **Install `main.sh` and load the crontab entries**

   ```bash
   sudo mkdir -p /root/pihole
   sudo install -m 700 -o root -g root main.sh /root/pihole/main.sh
   sudo apt install needrestart     # kernel check for the reboot decision, see above
   sudo crontab -e
   ```

   For the nightly Discord report: `sudo touch /var/log/maint-status.jsonl`, add [`host-maint.localfile.xml`](../wazuh/maintenance/host-maint.localfile.xml) to the Wazuh agent's `ossec.conf` (then `sudo systemctl restart wazuh-agent`), and install [`logrotate-maint-status`](../wazuh/maintenance/logrotate-maint-status) as `/etc/logrotate.d/maint-status`.

   Paste the contents of `root_crontab.txt`.

6. **Clean shutdown from the Proxmox Shutdown button**

   In Proxmox: *VM → Options → QEMU Guest Agent → Enabled*. In the VM:

   ```bash
   sudo apt install qemu-guest-agent
   sudo install -m 0644 pihole-shutdown.service /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo systemctl enable --now pihole-shutdown.service
   systemctl is-active pihole-shutdown       # "active" (exited, by design)
   ```

   Then **Shutdown + Start** the VM from Proxmox, not a reboot from inside: the agent's virtio-serial port is only added at a cold start. `qm agent <vmid> ping` on the Proxmox host answers silently with exit 0 once it works.

   The agent only asks the guest to shut down; it's the unit that runs `docker compose down` during that shutdown. dockerd would stop the containers on its own anyway, so this is belt and braces: an explicit, ordered `down` (pihole before dnsproxy) that leaves the same state `main.sh` leaves before its reboot. Stopping or restarting the unit by hand also runs the `down`, which takes LAN DNS with it. After a Proxmox Shutdown + Start, `journalctl -b -1 -u pihole-shutdown` shows the previous boot's `down`.

7. **Access the web interface**

   * URL: `https://pi.hole/admin`
   * Password: the one from `.env`
   * The cert is **self-signed**, so expect a browser warning. Import Pi-hole's cert, or issue one from your own CA (see [`../https-generator/`](../https-generator/)).

7. **Add blocklists, domains, and the allowlist**

   * Adlists from `blocklist.txt`
   * Exact blocks from `mycustom_list.txt`
   * The regex from `manual_domains_block.txt` into the **regex** blacklist
   * Allowlist from `cookielist_whitelist.txt`

   Local DNS records are **not** part of this step, they're set under *Settings > Local DNS Records*, see [Set in the web UI](#set-in-the-web-ui).

---

## 🧱 Host hardening

The same set as the Vault VM, wazuh-home and dmz-gw. Every file this VM uses has its own copy in [`host-hardening/`](host-hardening/), as deployed:

| Machine path | Repo copy | What |
| ------------ | --------- | ---- |
| `/etc/ssh/sshd_config` | [`sshd_config-pihole`](host-hardening/sshd_config-pihole) | the Vault VM's file with `AllowUsers pi fetcher`: port 2222, keys only, no root login, SHA-2 MACs, no forwarding, `UsePAM yes`, `fetcher` SFTP-only |
| `/etc/fail2ban/jail.local` | [`jail-pihole.local`](host-hardening/jail-pihole.local) | `sshd` jail on the real port (2222) |
| `/etc/modprobe.d/` (five files) | `disable-algif.conf`, `dirtyfrag.conf`, `pintheft.conf`, `disable-sctp.conf`, `attack-surface.conf` | unused kernel modules blocked (80 `install` lines), then `sudo update-initramfs -u`; the four per-vulnerability files are deployed plain (their comments are repo-only), `attack-surface.conf` as the full file |
| `/etc/sysctl.d/90-attack-surface.conf` | [`sysctl-pihole.conf`](host-hardening/sysctl-pihole.conf) | io_uring off |
| `/etc/sudoers.d/50-hardening` | [`sudoers-hardening`](host-hardening/sudoers-hardening) | sudo's own log in `/var/log/sudo.log`, password valid 5 minutes (installed through `visudo -cf` on a temp copy, mode 0440) |
| `/etc/logrotate.d/sudo-log` | [`logrotate-sudo-log`](host-hardening/logrotate-sudo-log) | rotates `sudo.log` monthly, 12 kept |

Also: `/dev/shm` mounted `noexec,nosuid,nodev` (fstab line `tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0`, the installer's cdrom line commented out), `libpam-tmpdir`, `debsums`, `debsecan` installed (debsecan pulls in exim4, local delivery only), and `avahi-daemon` removed (mDNS has no job on a DNS server).

`fetcher` (no password, not in the `users` group, key line `from="<truenas-ip>",restrict`, SFTP-only): TrueNAS pulls this VM's nightly logs from `/srv/logs` with it.

UFW, default deny in:

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 2222/tcp comment 'SSH'
sudo ufw allow 53 comment 'DNS'
sudo ufw allow 443/tcp comment 'Pi-hole web UI'
sudo ufw allow 41641/udp comment 'Tailscale direct'
sudo ufw --force enable
```

The kernel log shows `UFW BLOCK` lines from devices that answer UPnP discovery (a smart TV here): Tailscale on this VM looks for a UPnP router, the answers come back to a port UFW can't link to that multicast query, and they're dropped. Harmless.

---

## 🔒 Security Features

* **Encrypted upstream.** All resolution goes out over DoH to Quad9. No plaintext DNS leaves the box apart from the two bootstrap lookups.
* **Resolver bound to loopback.** `dnsproxy` listens on `127.0.0.1:5335` only, so nothing off-box can use it as an open resolver even under host networking.
* **HTTPS-only web interface** on 443, no port-80 listener. Self-signed by default, so treat it as transport encryption rather than authenticated identity until you install a proper cert.
* **wpad sinkholed** at the DNS layer, blocking hostile PAC-file delivery.
* **`bogusPriv`**, so private-range reverse lookups are never forwarded upstream and the internal network layout stays internal.
* **Filtering upstream**, known malicious domains dropped by Quad9 before Pi-hole's own blocklists even come into play; SafeSearch forced on Google, Bing and DuckDuckGo by CNAME records.
* **Unattended patching** with a nightly full system upgrade, and a reboot when one is needed.

Honest caveats:

* **Rate limiting is off** (see above), because the guest network reaches Pi-hole through OPNsense Unbound and would otherwise trip the per-IP limit as one oversized client.
* **Nightly DNS outage** during the maintenance window, for the LAN only (the Vault VM resolves through dmz-gw).
* **`.env` is tracked in git.** Keep the committed value empty.

---

## 🔗 Related

* [`../dmz-gw/README.md`](../dmz-gw/README.md), the Vault VM's own Pi-hole + Squid in its own VLAN (allowlist `vault_domains_allow_dns.txt`, full per-query Wazuh visibility), which took over that role from this VM on 2026-11-28
* [`../https-generator/README.md`](../https-generator/README.md), for issuing an internal-CA cert for the web interface
