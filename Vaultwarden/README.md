# Vaultwarden Setup

**This is my Vaultwarden setup, where I try to put every security control I reasonably can in front of one small password vault.** It's not paranoia, the threat model doesn't strictly need all of it; I just love the hustle of stacking defense-in-depth and watching the layers work together. The rest of this README is the detailed how and why behind each piece.

This folder contains my **Vaultwarden configuration and automation scripts**, running on **rootless [Podman](https://podman.io/)** with a dedicated non-privileged user (`poduser`).

The reverse proxy / WAF / bouncer layer was previously **Caddy + Certbot + Cloudflare Workers bouncer (host-installed CrowdSec)**, and is now a single **[BunkerWeb](https://www.bunkerweb.io/) all-in-one container** that handles ACME (Let's Encrypt), TLS termination, security headers, country blacklist, user-agent blacklist, rate limiting, ModSecurity/CRS WAF, and the CrowdSec bouncer in one place. CrowdSec itself is also now containerized.

All container orchestration runs through `podman-compose` under `poduser`; no docker daemon is installed or needed. (Earlier iterations of this stack on Ubuntu Server kept docker installed as a fallback parser because `podman-compose config --services` produced noisy output on older podman releases; on Debian 13 with podman 5.x the output is clean and the docker dependency was dropped.)

`poduser` has **no sudo privileges** and is not in any privileged group. To touch containers manually, drop into a poduser login shell with `sudo su - poduser` and run `podman-compose ...` directly. The non-interactive maintenance scripts use the equivalent `sudo -u poduser podman-compose ...` form. Either way, root-mediated user-switching is the only path in.

The setup is designed for **secure self-hosted password management**, with:

* **Edge VPS doing TCP passthrough back home via WireGuard** as the public-facing edge today (CGNAT at home, plus a hard "no third-party TLS termination for a password manager" stance). A small Hetzner Cloud VPS runs nginx as a raw TCP stream proxy with PROXY protocol, forwarding ports 80/443 through an encrypted WG tunnel to the home BunkerWeb VM. **TLS terminates at home, not on the VPS**, the Let's Encrypt private key never leaves the BunkerWeb container. Full provisioning runbook in [`vps/README.md`](vps/README.md). Two other compose flavors (`cf-tunnel.yml` for Cloudflare Tunnel, `public-http01.yml` for direct exposure with HTTP-01 ACME) are kept in the repo as reference for anyone evaluating different deployment options for their own setup, but I'm not running them.
* **[BunkerWeb reverse proxy + WAF](#%EF%B8%8F-bunkerweb-reverse-proxy--waf)** for HTTPS, security headers, ACME via DNS-01, CRS-based WAF, country/UA blacklists, rate limits, and the CrowdSec bouncer
* **[Containerized CrowdSec](#%EF%B8%8F-crowdsec-integration)** with custom Vaultwarden parsers, scenarios, and whitelists; bans enforced at **two layers**, inline at BunkerWeb (HTTP 403) and at the edge VPS via `crowdsec-firewall-bouncer-nftables` (TCP drop), both pulling from the same home LAPI
* **Outbound HTTP/HTTPS via [Squid on dmz-gw](#-outbound-httphttps-proxy-squid-on-dmz-gw)** (domain allowlist–enforced) and **[outbound DNS via dmz-gw's Pi-hole](#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility)**, a small gateway VM in its own VLAN, with every Vault VM query shipped into Wazuh as a level-3 alert via a custom decoder + rule chain (see `wazuh-home/`)
* **[Daily automated maintenance](#-automation-scripts)** via `main.sh`: [age](https://github.com/FiloSottile/age)-encrypted backups [minisign](https://jedisct1.github.io/minisign/)-signed for tamper detection, image updates, full system update, and reboot
* **[Automated off-site replication](#-automation-scripts)** to TrueNAS and Hetzner Storage Box
* **Cloudflare DNS-side hardening** (CAA records, HSTS Preload, DNSSEC). Cloudflare is **DNS-only (grey cloud)** in this deployment, no proxying. The previous edge-side policies (Full SSL, Cloudflare Access on `/admin`, geo-blocking at edge, etc.) are kept in the [Cloudflare section](#cloudflare) for reference but aren't in use today. See that section for the full breakdown of what's currently active vs. reference-only
* **Full network isolation** by running on a dedicated VLAN with [strict firewall rules in OPNsense](#-dmz-firewall-rules)
* **Hosted on a dedicated Debian 13 VM in Proxmox**, tagged onto the DMZ VLAN via a VLAN-aware Proxmox bridge, with full system backup capabilities
* **[Self-contained backup encryption](#-backup-and-redundancy)** using pinned [age](https://github.com/FiloSottile/age) binaries with version-controlled, reproducible, public-key-only encryption, and pinned [minisign](https://jedisct1.github.io/minisign/) binaries for cryptographic signing of every bundle


Everything here is public for transparency and to help others learn, but you **must adapt the configuration to your own environment** before using it.

---

## 📂 Structure

```
vaultwarden/
├── .env.template                              # Template showing which vars to set
├── RESTORE.md                                 # Trusted restore runbook (verify, decrypt, extract); a copy lives with the keys
├── README.md                                  # This documentation
├── ideas.md                                   # Numbered list of pending hardening / improvement ideas
│
├── docker-compose.public-dns01.yml            # >>> WHAT I RUN TODAY <<< direct host-port exposure (80+443) + ACME via DNS-01, paired with the edge VPS in vps/ doing TCP passthrough + PROXY protocol
├── docker-compose.public-http01.yml           # Reference only (I do not run this): direct host-port exposure (80+443) + ACME via HTTP-01. Kept in the repo so others evaluating their own setup can see a working HTTP-01 example
├── docker-compose.cf-tunnel.yml               # Reference only (I do not run this): behind Cloudflare Tunnel + ACME via DNS-01. Kept for others; not used here because Cloudflare's edge TLS termination would see plaintext password-manager traffic, see the Three Compose Flavors table below for the full comparison
│
├── poduser_crontab.txt                        # Crontab entries for poduser (container @reboot startup)
├── root_crontab.txt                           # Crontab entries for root automation (nightly main.sh)
├── vault-shutdown.service                     # systemd unit: podman-compose down on every shutdown/reboot (REBUILD.md Phase 14)
│
├── host-config/                               # Vault VM config files as deployed: proxy env (5 files), logrotate (3), poduser's registries.conf, pcup/pcdown
├── host-hardening/                            # Vault VM hardening files as deployed: sshd, fail2ban, sudo + its log, the five modprobe files, sysctl (several shared with the VPS and dmz-gw)
│
├── bunkerweb/                                 # Mounted into the BunkerWeb container
│   ├── security.txt                           # Vulnerability-reporting contact (served at /.well-known/security.txt)
│   ├── robots.txt                             # Disallows bots from indexing
│   ├── apex-dispatch.conf                     # Included inside the proxy `location /` (REVERSE_PROXY_INCLUDES): apex -> loopback JSON backend
│   └── custom-configs/                        # Mounted into BunkerWeb at /data/configs/ (its native ingest path)
│       ├── http/
│       │   ├── headers-upstream-passthrough.conf  # http-scope map for upstream XFO/CSP passthrough
│       │   ├── apex.conf                          # Bare-apex detection map + loopback JSON server (HSTS preload)
│       │   └── crowdsec-web-ui.conf               # HTTPS server on :7001 in front of the CrowdSec Web UI (LAN admin only)
│       ├── server-http/
│       │   ├── headers-passthrough-apply.conf     # Owns ALL outbound security headers (HSTS, CSP, COOP, ...)
│       │   ├── security-txt-lang.conf             # Per-path overrides for /robots.txt, /security.txt
│       │   └── ipcheck.conf                       # /__ipcheck debug endpoint (caller's real IP as JSON)
│       ├── modsec/
│       │   └── exclusions-after-crs.conf          # Phase-3 (response-side) exclusions
│       └── modsec-crs/
│           ├── paranoia.conf                      # CRS detection / blocking paranoia level
│           └── exclusions-before-crs.conf         # Phase-1 (request-side) exclusions
│
├── crowdsec/                                  # Mounted into the CrowdSec container at the right stages
│   ├── config.yaml.local                      # Merged over CrowdSec's config.yaml: trusted_ips for the Web UI + Prometheus metrics
│   ├── acquis.d/                              # Per-source log acquisition definitions
│   │   ├── bunkerweb.yaml                     # Tails BunkerWeb access/error/modsec_audit logs
│   │   └── vaultwarden.yaml                   # Tails Vaultwarden's vaultwarden.log
│   ├── parsers/
│   │   └── vaultwarden-logs.yaml              # Custom parser (based on Dominic-Wagner's hub collection)
│   ├── scenarios/
│   │   ├── vaultwarden-bf.yaml                # Custom bf + user-enum scenarios (tightened thresholds)
│   │   └── modsec-high-anomaly.yaml           # Bans on CRS anomaly score >= 10 (ModSecurity attacks)
│   └── whitelists/
│       └── admin-diagnostics.yaml             # Drops Vaultwarden's intentional /admin/diagnostics 4xx probes
│
├── dmz-gw/                                    # Targets the DMZ gateway VM (dmzgw-home), the Vault VM's DNS + HTTP/HTTPS egress in its own VLAN (since 2026-11-28); see dmz-gw/README.md
│   ├── README.md
│   ├── host-hardening/                        # sshd_config, jail.local and sysctl files for this VM (the shared ones are in host-hardening/)
│   └── squid/                                 # Squid block + allowlist, as deployed on dmz-gw
│       ├── squid.conf                         # Block for the top of the VM's squid.conf: Vault VM only, allowlisted domains only
│       └── vault_domains_allow_proxy.txt      # List of domains allowed for the Squid proxy
│
├── vps/                                       # Targets the public-facing edge VPS (Hetzner CX23, Falkenstein/fsn1) doing TCP passthrough back to the home BunkerWeb VM via WireGuard, with PROXY protocol so the real client IP survives the chain
│   ├── README.md                              # Full VPS provisioning + operations doc; architecture, hardening, OPNsense WG setup, PROXY-protocol setup
│   ├── nginx/
│   │   ├── nginx.conf.snippet                 # The stream {} block to append to the VPS's /etc/nginx/nginx.conf
│   │   └── streams.d/
│   │       └── passthrough.conf               # Per-port server blocks (80 + 443 TCP, raw passthrough to 192.168.50.3 with `proxy_protocol on;` for real-IP preservation; HTTP/3 over UDP/443 deliberately not exposed since PROXY protocol is TCP-only)
│   └── wireguard/
│       └── wg0.conf.template                  # WG tunnel config template (10.10.10.0/30, point-to-point with OPNsense)
│
├── wazuh-home/                                # Targets the wazuh-home VM (Wazuh manager) + sidecars on the Vault VM and dmz-gw. Visibility + per-source Discord alerting across 8 pipelines (DNS / ModSecurity / fail2ban / Squid / maintenance / host maintenance / dpkg config files / OPNsense firewall); see wazuh-home/README.md. Snippets grouped one folder per pipeline
│   ├── README.md                              # Architecture, apply order, verification for all eight pipelines + the Discord integrator
│   ├── dns/                                   # DNS pipeline (Pi-hole FTL)
│   │   ├── manager-rules.xml                  # DNS rules 100250-100253 (base / resolved L3 / Pi-hole-policy block L6 / upstream no-answer L4)
│   │   └── pihole-agent.localfile.xml         # <localfile> for the agent next to the sidecar (dmz-gw; tails vault-dns/events.log)
│   ├── modsec/                                # ModSecurity pipeline (BunkerWeb WAF)
│   │   ├── manager-modsec-rules.xml           # rules 100300-100305 (base / band none L3 / low|mid L7 / high L11 / response flagged L12 / real client blocked L12) + 100320-100321 (bw_deny, L3)
│   │   └── vault-modsec-agent.localfile.xml   # Vault VM agent tails the modsec-tail sidecar's events.log
│   ├── fail2ban/                              # fail2ban pipeline (SSH bans, all home VMs)
│   │   ├── manager-fail2ban-decoder.xml       # custom fail2ban-file decoder for the dedicated /var/log/fail2ban.log format
│   │   ├── manager-fail2ban-rules.xml         # rules 100400 (base) + 100401 (ban, L10)
│   │   └── fail2ban-agent.localfile.xml       # <localfile> for /var/log/fail2ban.log (every host running the sshd jail)
│   ├── maintenance/                           # maintenance pipeline (nightly main.sh run summary)
│   │   ├── manager-maint-rules.xml            # rules 100500 (base) + 100501 (run ok, L3) + 100502 (run degraded|fail, L11); match the derived vw_sev field, not the static status
│   │   └── vault-maint-agent.localfile.xml    # Vault VM agent tails the JSON status log (single stable path)
│   ├── squid/                                 # Squid pipeline: the built-in rules alert on denials only
│   │   └── manager-squid-rules.xml            # rule 100800 (L3, group squid_allowed): every allowed request reaches the alerts index too
│   ├── manager/                               # manager-wide config (not pipeline-specific)
│   │   └── manager-global.snippet.xml         # logall_json toggle for the wazuh-home <global> block
│   ├── integrations/                          # the Discord integrator + its routing blocks
│   │   ├── custom-discord.py                  # Manager-side Discord integrator: per-channel webhooks (placeholders in repo, real URLs in a gitignored discord-webhooks.json side-file on the manager), GeoIP embeds, stdlib-only
│   │   ├── manager-discord-integration.xml    # <integration> blocks (one per source) routing alerts to the integrator
│   │   └── discord-webhooks.json.example      # template for the manager's discord-webhooks.json (every webhook key + mention)
│   └── sidecar/                               # log-flattening daemons, one dir per host
│       ├── pihole/                            # runs on dmz-gw (on the LAN Pi-hole VM until 2026-11-28)
│       │   ├── pihole-ftl-tail.py             # polls FTL SQLite DB, emits one JSON event per query
│       │   └── pihole-ftl-tail.service        # systemd unit (root, hardened, 10s polling tick)
│       └── vault/                             # runs on the Vault VM
│           ├── modsec-tail.py                 # flattens modsec_audit.log JSON into clean events
│           └── modsec-tail.service            # systemd unit (dedicated modsectail user, hardened)
│
├── vault_domains_allow_dns.txt                # Pi-hole allowlist for the Vault VM (dmz-gw Pi-hole, Default group; mirror of dmz-gw/squid/vault_domains_allow_proxy.txt in gravity/ABP syntax)
│
├── scripts/                                   # Repo-side split by lifecycle / target user; root_scripts/ + setups_scripts/ deploy as they are under /root/vault/ on the VM
    ├── root_scripts/                          # Recurring scripts run by root nightly via cron
    │   ├── lib.sh                             # Shared constants + helpers (sourced; never executed)
    │   ├── main.sh                            # Orchestrator (the only script cron invokes)
    │   ├── backup.sh                          # tar → age-encrypt → minisign-sign → bundle → retention
    │   ├── docker-update.sh                   # Per-service podman image pulls (3× retry)
    │   ├── system-update.sh                   # apt update/upgrade/dist-upgrade/autoremove
    │   ├── reboot.sh                          # Always reboots after safety gates pass
    │   └── modsec-archive.sh                  # Own cron line (03:15), NOT main.sh: copies rotated modsec_audit .gz into a 60-day archive + weekly rule-count snapshot
    ├── setups_scripts/                        # One-time installers run by root during VM rebuild + on version bumps
    │   ├── setup-age.sh                       # Pins age binaries (Linux + Windows) into /srv/tools/age/<ver>/
    │   └── setup-minisign.sh                  # Pins minisign binaries (Linux + Windows) into /srv/tools/minisign/<ver>/
    ├── poduser_scripts/                       # Deploys to poduser's home
    │   └── start-containers.sh                # @reboot cron target, waits for net+DNS, then podman-compose up -d
    └── truenas_scripts/                       # Runs on the TrueNAS host, not the VM
        ├── truenas-script.sh                  # Pulls backups + logs from VM, then pushes to Hetzner Storage Box
        └── truenas-script.env.example         # Template for its host values (hosts, ports, keys, Storage Box), the real one stays on TrueNAS

```

---

## 🖥️ Infrastructure Setup

The stack lives on four machines. Two sit on the inbound request path, in this order:

1. **Edge VPS** (Hetzner Cloud, Falkenstein): the public-facing entry point doing TCP passthrough back home over WireGuard
2. **Home BunkerWeb VM** (Proxmox, VLAN-tagged onto VLAN-DMZ): where TLS actually terminates and the Vaultwarden + BunkerWeb + CrowdSec containers run

Two more, each in its own VLAN, support it:

3. **`dmz-gw` VM** (`dmzgw-home`, Proxmox, `192.168.55.2` in VLAN 55): the Vault VM's **two egress chokepoints**: Pi-hole for DNS and Squid for HTTP/HTTPS, both locked to the Vault VM's allowlists (the only other ways out are SMTP to Mailjet and NTP, see the firewall table). Until 2026-11-28 both ran on the LAN Pi-hole VM (and before October 2026 on two separate Ubuntu VMs, Pi-hole and `proxy-home`); moving them to their own VLAN left the Vault VM with no path to the LAN at all. Details in [`dmz-gw/README.md`](dmz-gw/README.md)
4. **`wazuh-home` VM** (Proxmox, `192.168.30.2` in VLAN 30, Debian 13, 10 GB RAM): the Wazuh manager + indexer + dashboard that receives the agents of every host (Vault VM, dmz-gw, the LAN Pi-hole VM, the Suricata sensor, the Proxmox host, the edge VPS) and posts the Discord alerts. Alerts are kept 180 days and archives 30 days ([retention setup](wazuh-home/README.md#retention-and-indexer-sizing-manager-host)). **Own resolvers**: Quad9 and Cloudflare (`1.1.1.3`) from its DHCP mapping, not the Pi-hole, so the Discord alerts still go out while the Pi-hole is down; see [`wazuh-home/README.md`](wazuh-home/README.md#discord-notifications-custom-discord-integrator)

### **Edge VPS (Hetzner Cloud CX23, Falkenstein)**

The public-facing edge today, sitting between the internet and the home connection (which is CGNAT'd, so home-side direct exposure isn't possible).

#### **VPS Configuration**

* **Provider**: [Hetzner Cloud](https://www.hetzner.com/cloud)
* **Instance type**: **CX23** (current AMD generation; 2 vCPU, 4 GB RAM, 40 GB NVMe SSD, 20 TB traffic)
* **Datacenter**: **Falkenstein, Germany (`fsn1`)**, chosen for low latency to the home network in central Europe
* **OS**: Debian 13 Trixie
* **Workload**: nginx as a raw TCP **stream proxy** with PROXY protocol; **no TLS termination** (the Let's Encrypt private key never leaves the home BunkerWeb container)
* **Tunnel back home**: WireGuard, point-to-point `/30` to OPNsense (`10.10.10.0/30`)
* **DNS**: `A` + `AAAA` records at the registrar (Cloudflare) point at the VPS's IPv4 + IPv6 with the Cloudflare proxy explicitly **OFF (grey cloud)**. Putting CF back in the proxy path would re-introduce TLS termination at a third party, the exact failure mode this whole topology exists to avoid for a password manager
* **PTR records**: set in the Hetzner Cloud Console for both IPv4 and IPv6 to the public hostname (good hygiene; required for some downstream consumers like SMTP RDNS checks if SMTP egress ever moves through the VPS, currently it doesn't, but the alignment is cheap)

CX23 is the smallest current Hetzner tier that comfortably handles the workload; the actual CPU/memory load on a TCP passthrough proxy serving 5-6 users is essentially zero; the spec's there for headroom and for the inclusive 20 TB traffic allowance, not because the workload demands it.

Full provisioning runbook (SSH hardening, UFW, WireGuard generation, nginx stream config with PROXY protocol, OPNsense WG instance + peer + interface assignment + firewall pass rules into the DMZ VLAN, Cloudflare DNS + Hetzner PTR setup) lives in [`vps/README.md`](vps/README.md). The architecture decisions and security trade-offs (why TLS terminates at home, why Cloudflare is grey-cloud, why HTTP/3 was dropped to enable PROXY protocol uniformly) are also documented there.

### **Proxmox VM on VLAN-DMZ**

The Vaultwarden service has been migrated from a Raspberry Pi to a **dedicated Debian 13 VM running on Proxmox**. This infrastructure change was implemented to enable **full system backups** while maintaining strict network isolation.

#### **VM Configuration**
* Runs a clean **Debian 13** installation
* The Proxmox bridge is **VLAN-aware**, and the VM's virtual NIC carries a **VLAN tag of 50** set in the VM's network-device settings. Proxmox tags every frame leaving this VM with VLAN 50 (VLAN-DMZ) before it goes out on the host's trunked uplink, so the VM lands on the DMZ VLAN without a physical NIC dedicated to it.
* This replaces the earlier arrangement, which dedicated a separate physical NIC on the Proxmox host (cabled to a DMZ-access switch port) to this VM. The VLAN-aware bridge plus a per-VM VLAN tag is the standard Proxmox approach and gives the same isolation with one trunked uplink instead of a NIC per VLAN.

#### **CPU isolation on the host**
* This VM has **one physical core of the Proxmox host to itself** (CPU affinity `17,35`, both threads of the last core), and every other VM is pinned away from it (`0-16,18-34`). The host keeps SMT on, and the CPU leaks data between the two threads of one core (L1TF, MDS, MMIO Stale Data), so the only internet-facing VM never shares a core with another VM. Details and commands: [`proxmox/cpu-affinity.md`](../proxmox/cpu-affinity.md).

#### **Benefits of This Migration**
* **Full system backups**: The VM-based approach enables complete system snapshots, ensuring full recovery capability beyond just data backups
* **Hardware independence**: Decouples Vaultwarden from bare-metal hardware constraints and provides more flexibility for maintenance and scaling
* **Proxmox integration**: Leverages Proxmox's management tools, monitoring, and resource controls
* **Network isolation preserved**: the VM sits on VLAN-DMZ (VLAN 50) through the VLAN tag on its virtual NIC, with the same strict OPNsense firewall rules applied. Isolation is enforced by the VLAN assignment plus the OPNsense rules, not by which physical NIC carries the traffic.

#### **Host Tuning**

##### Unprivileged port binding for rootless Podman (required for `public-*` flavors)

The `public-dns01` and `public-http01` flavors publish ports 80/443 from the BunkerWeb container to the host. Rootless Podman runs as `poduser`, which by default cannot bind to ports below 1024; Linux's `net.ipv4.ip_unprivileged_port_start` defaults to `1024`. Lower the threshold so `poduser` can publish 80 and 443:

```bash
# Apply now (no reboot needed)
sudo sysctl -w net.ipv4.ip_unprivileged_port_start=80

# Persist across reboots
echo 'net.ipv4.ip_unprivileged_port_start=80' | sudo tee /etc/sysctl.d/99-rootless-podman.conf
```

Repo copy as deployed: [`host-hardening/rootless-podman.conf`](host-hardening/rootless-podman.conf).

Verify:

```bash
cat /proc/sys/net/ipv4/ip_unprivileged_port_start
# expected: 80
```

Notes:
- This is a system-wide setting, not per-user. Any unprivileged process can bind 80 and above. On a single-purpose VM running just the Vaultwarden stack with one human user, this is acceptable.
- The setting controls both IPv4 and IPv6 binding despite the IPv4 name.
- The `CAP_NET_BIND_SERVICE` capability granted to the BunkerWeb container in compose only governs the *container's internal* listener; it doesn't grant the host-side port bind that Podman performs as `poduser`.
- Not needed for 80/443 on the `cf-tunnel` flavor (those go through the cloudflared outbound tunnel). The admin ports `7000` (BunkerWeb UI) and `7001` (CrowdSec Web UI) ARE host-published on all three flavors (on `cf-tunnel` they're the only host ports opened), but being >1024 they don't need this sysctl, only 80/443 do.
- If you set the threshold to `443` instead of `80`, port 443 works but port 80 does not. Fine if you've dropped port 80 from the compose, otherwise use `80`.

##### QUIC UDP receive buffer (only relevant for `cf-tunnel` flavor)

Optional, **only relevant if running the `cf-tunnel` flavor**. The QUIC UDP receive buffer must be increased on the VM for cloudflared tunnel performance, otherwise cloudflared logs a warning about insufficient buffer size and QUIC connections may drop packets under load. See [quic-go UDP Buffer Sizes](https://github.com/quic-go/quic-go/wiki/UDP-Buffer-Sizes) for details. Not needed for the production `public-dns01` flavor: the VPS-side topology only uses TCP (HTTP/3 over UDP/443 is intentionally not exposed since PROXY protocol is TCP-only).

```bash
sysctl -w net.core.rmem_max=7500000
sysctl -w net.core.wmem_max=7500000

# Persist across reboots
echo "net.core.rmem_max=7500000" | tee -a /etc/sysctl.d/99-udp-buffer.conf
echo "net.core.wmem_max=7500000" | tee -a /etc/sysctl.d/99-udp-buffer.conf
```

Repo copy as deployed: [`host-hardening/udp-buffer.conf`](host-hardening/udp-buffer.conf).

This is a host-level kernel setting, it applies to all containers running on the VM.

### **dmz-gw VM (Pi-hole + Squid, own VLAN)**

Both of the Vault VM's outbound chokepoints run on this one small VM, alone in its own VLAN (DMZGW). It replaced the LAN Pi-hole VM in that role on 2026-11-28: the Vault VM, the only internet-facing VM, now has no path to the home LAN at all, and the LAN Pi-hole only serves the LAN again. The trade-off is unchanged: both egress gates sit on one box, so its hardening and its Wazuh agent matter twice. Full build notes: [`dmz-gw/README.md`](dmz-gw/README.md).

#### **VM Configuration**
* **OS**: Debian 13, 2 vCPU, 2 GB RAM, 32 GB disk, VLAN tag 55 on the VLAN-aware bridge
* **Address**: `192.168.55.2` by DHCP, pinned through a static mapping in OPNsense; no Tailscale
* **Own resolvers**: Quad9 and Cloudflare (`1.1.1.3`) from the VLAN's DHCP, not its own Pi-hole, so the host, apt and Squid keep resolving while the Pi-hole container is down. Its Pi-hole only serves the Vault VM

#### **What runs on it**
| Component | Role for the Vault VM | Config |
|---|---|---|
| **Pi-hole** + `dnsproxy` (rootless Podman, `poduser`, host network) | DNS chokepoint: the Vault allowlist on Pi-hole's Default group (the Vault VM is its only client), DoH upstream to Quad9 | [`dmz-gw/docker-compose.yml`](dmz-gw/docker-compose.yml), [`vault_domains_allow_dns.txt`](vault_domains_allow_dns.txt) |
| **Squid** (`apt install squid`, port 3128, hardened systemd drop-in + AppArmor) | HTTP/HTTPS chokepoint: domain allowlist, and only `192.168.50.3` may use it | [`dmz-gw/squid/`](dmz-gw/squid/) |
| **`pihole-ftl-tail`** sidecar (systemd) | Turns every Vault VM DNS query into a JSON event for Wazuh | [`wazuh-home/sidecar/pihole/`](wazuh-home/sidecar/pihole/) |
| **Wazuh agent** (`dmzgw-home`) | Ships the sidecar's events, Squid's `access.log` and the nightly status line to `wazuh-home` | [`wazuh-home/`](wazuh-home/) |
| **fail2ban**, **UFW** | Host protection; UFW only lets the Vault VM reach 53 and 3128 | [`dmz-gw/host-hardening/`](dmz-gw/host-hardening/) |

The nightly `main.sh` (gravity update, image + system update, reboot only when needed) runs at 04:30, before the Vault VM's 05:35 run that needs it. The details for each piece are in [Outbound HTTP/HTTPS proxy](#-outbound-httphttps-proxy-squid-on-dmz-gw) and [Outbound DNS](#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility) below.

---

## ⚙️ Configuration Overview

### **Environment (`.env`)**

Defines the core variables for the setup. A template is provided at `.env.template`. Variables are grouped by domain:

```bash
# --- Infra ---
TZ=''
SERVER_NAME=''                 # The hostname/SNI served (e.g. vault.example.com)

# --- ACME / Cloudflare ---
EMAIL_LETS_ENCRYPT=''          # Used as the ACME contact email
CLOUDFLARE_API_TOKEN=''        # Scoped Cloudflare token for DNS-01 challenges (used by public-dns01 and cf-tunnel; not needed for public-http01)
CLOUD_TOKEN=''                 # cloudflared tunnel token (cf-tunnel reference flavor only; not used today)

# --- BunkerWeb Web UI ---
UI_ADMIN_USERNAME=''           # Admin login for BunkerWeb's Web UI (port 7000); seeds the account on boot, skips the setup wizard
UI_ADMIN_PASSWORD=''           # 8+ chars, lower+upper+digit+special; mapped to BW's ADMIN_PASSWORD (UI_* namespaced so it doesn't clash with ADMIN_TOKEN). Avoid # and $ in .env

# --- CrowdSec ---
CROWDSEC_BOUNCER_KEY=''        # API key shared between CrowdSec LAPI and BunkerWeb's bouncer plugin (generate with `openssl rand -base64 48`)
CROWDSEC_ENROLL_KEY=''         # Console-enrollment key for app.crowdsec.net (one-time)
CROWDSEC_WEBUI_PASSWORD=''     # Password of the `crowdsec-web-ui` watcher machine (generate with `openssl rand -hex 32`; register once, see CrowdSec Web UI)

# --- Vaultwarden ---
ADMIN_TOKEN=''                 # Admin panel token (Argon2 hash; generate inside the container)
DOMAIN=''                      # Public URL Vaultwarden advertises (e.g., https://vault.example.com)

# --- SMTP ---
SMTP_HOST=''
SMTP_PORT=''
SMTP_SECURITY=''               # starttls / ssl
SMTP_USERNAME=''
SMTP_PASSWORD=''
SMTP_FROM=''
SMTP_FROM_NAME=''
SMTP_TIMEOUT=''
```

I personally use [Mailjet](https://www.mailjet.com) for SMTP.

---

### **BunkerWeb Admin Web UI**

BunkerWeb's all-in-one image bundles a web UI (`SERVICE_UI=yes` by default); this stack exposes it on **port 7000**, served over HTTPS directly on the UI's own listener (no reverse-proxy vhost).

- **TLS via an internal-CA cert.** `UI_SSL_ENABLED=yes` + `UI_SSL_CERTFILE`/`UI_SSL_KEYFILE` point at an internal-CA-signed leaf (SANs for the VM hostname + LAN IP) bind-mounted read-only from `/srv/bw-ui-tls`, a host dir kept **outside** the git tree since it holds the private key. The UI does **not** auto-generate a cert. Devices that trust the homelab root CA get a clean padlock. The key on the VM is `0600`, owned by the container's mapped uid (the one that owns `ui.log`) so the rootless container can read it, a `root:root 0600` key bind-mounted into a rootless container is NOT readable (host root isn't mapped into the container userns).
- **Admin seeded from `.env`.** `UI_ADMIN_USERNAME`/`UI_ADMIN_PASSWORD` create the admin account on boot and skip the first-run setup wizard (reproducible across restarts/rebuilds). They're namespaced `UI_*` so they don't clash with Vaultwarden's `ADMIN_TOKEN`; the compose maps them to BunkerWeb's own `ADMIN_USERNAME`/`ADMIN_PASSWORD`. Enable TOTP 2FA on the account once you're in.
- **Never public.** 7000 is host-published but deliberately kept out of the VPS_TUNNEL firewall rules, so it's unreachable from the edge. Restrict it to your admin device at OPNsense (see [DMZ Firewall Rules](#-dmz-firewall-rules)).

---

### **Three Compose Flavors**

Three `docker-compose.*.yml` files are provided. They are **mutually exclusive**, only one runs at a time, all three define the same service / volume / network names so a switchover is non-destructive. **I'm only running `public-dns01.yml`** (paired with the edge VPS in `vps/`); the other two are kept in the repo as fully-working references so anyone reading this evaluating their own setup can see what each option looks like.

| File | What I do with it | Public exposure | ACME challenge | When you'd pick it |
|------|-------------------|-----------------|----------------|--------------------|
| **`docker-compose.public-dns01.yml`** | **Running this in production** | Direct host ports 80 + 443 (TCP) | DNS-01 via Cloudflare API token | Used here in combination with an edge VPS doing TCP passthrough + PROXY protocol (see [`vps/README.md`](vps/README.md)) since the home connection is CGNAT'd and Cloudflare-at-edge isn't acceptable for a password manager. Port 80 kept open for the http→https redirect convenience, NOT used for ACME (DNS-01 handles cert validation; no `/.well-known/acme-challenge/` exposed). Comment the `80:8080/tcp` line to close port 80 entirely if you don't want the redirect. UDP/443 (HTTP/3) deliberately not exposed because PROXY protocol is TCP-only. Requires DNS on Cloudflare for the API token. |
| **`docker-compose.public-http01.yml`** | Reference only (not running it) | Direct host ports 80/443 (TCP+UDP) | HTTP-01 | Direct exposure when home has a routable public IP. Simplest direct setup; origin IP is public. Port 80 MUST stay open for ACME validation. The PROXY-protocol env vars are present in this file too because the same VPS topology could in principle front this flavor; **remove them if you're running with TRUE direct exposure** (no upstream proxy), or BunkerWeb will reject every connection waiting for a PROXY header that never arrives. |
| **`docker-compose.cf-tunnel.yml`** | Reference only (not running it) | Cloudflare Tunnel (no public host ports; admin UIs on 7000/7001 are host-published, LAN-only) | DNS-01 via Cloudflare API token | Outbound-only firewall, hidden origin IP, edge filtering at Cloudflare. **Reason I don't use this here**: Cloudflare terminates TLS at its edge and sees plaintext request bodies (admin token POSTs, master-password hashes), unacceptable for a password manager once you understand the threat model. Genuinely fine for non-sensitive services. Preserved as a working compose flavor; switching to it would be `podman-compose down` of the current flavor + `up -d` of this one (Podman networks + volumes carry state across cleanly). |

All three run the same four services: `bunkerweb` (proxy/WAF), `crowdsec` (LAPI + parsers), `vaultwarden`, and, in the `cf-tunnel` flavor only, `cloudflared` (tunnel client).

The two `public-*` flavors share most of their configuration; the only meaningful differences are the ACME settings and the optional port-80 binding. Both omit the `tunnel` network and the `cloudflared` service.

#### Why we're on `public-dns01` today

The home ISP applies CGNAT, no routable public IPv4 reaches this network directly, so neither `public-*` flavor would work as-is from home. The current production deployment fronts the home BunkerWeb VM with a small Hetzner Cloud VPS (CX23, Falkenstein) running nginx as a raw TCP **stream proxy** with **PROXY protocol**: it receives external traffic on ports 80/443, prepends a PROXY header containing the real client IP+port, and forwards every byte over an encrypted WireGuard tunnel back to OPNsense, which routes the inner connection to BunkerWeb on the DMZ VLAN. **TLS terminates at home, not at the VPS**, the Let's Encrypt private key never leaves the home BunkerWeb container, so a compromise of the VPS yields encrypted streams only, no key material. PROXY protocol preservation means BunkerWeb sees the real visitor IP for every connection, so CrowdSec / rate-limiting / country blacklist all operate correctly.

Full setup (Hetzner provisioning, PTR records, DNS records, UFW + WireGuard + nginx stream config with `proxy_protocol on;`, OPNsense firewall rules, BunkerWeb's matching PROXY-receiver env vars) is documented in [`vps/README.md`](vps/README.md). The DNS records (`A` + `AAAA` for the public hostname) point at the VPS's IPs with Cloudflare proxying explicitly DISABLED (grey cloud); putting CF back in the proxy path would re-introduce the same TLS-termination problem the architecture exists to avoid.

The connection layering, in one diagram (helps if you want to picture what's actually happening per request):

```
              TCP conn #1                         TCP conn #2
              (over the public internet)          (over the WG tunnel)

  client  <─────────────────────>   VPS   <─────────────────────>   BunkerWeb (home)
                                     |
                                     |  acts as a TCP byte forwarder:
                                     |  copies bytes between conn #1 and conn #2.
                                     |  adds a PROXY protocol header at the very
                                     |  start of conn #2 so BunkerWeb learns the
                                     |  original client IP.

  ─────────────────────────────────────────────────────────────────────────────
                         ↑  ONE TLS session end-to-end  ↑
             The TLS handshake (and all encrypted application data after it)
             is negotiated directly between the client and BunkerWeb. The VPS
             never holds the session keys, so it can't decrypt request /
             response bodies, HTTP headers, etc. It just shovels opaque
             encrypted bytes back and forth.
  ─────────────────────────────────────────────────────────────────────────────
```

Per request: **2 TCP connections, 1 end-to-end TLS session**. The VPS is TCP-aware (knows the client's real IP, can add a PROXY header) but TLS-blind (no session keys, no plaintext visibility). That's the property that makes it safe to put VPS infrastructure in the path of a password-manager service: even a compromised VPS can't read the actual HTTP payloads.

#### **Network segmentation (cf-tunnel flavor)**

The `cf-tunnel` flavor splits services across three Podman bridge networks with pinned subnets:

| Network | Subnet | Members | Purpose |
|---------|--------|---------|---------|
| `tunnel` | `10.89.0.0/24` | `cloudflared` ↔ `bunkerweb` | Edge ingress |
| `security` | `10.89.1.0/24` | `bunkerweb` ↔ `crowdsec` | Bouncer ↔ LAPI |
| `backend` | `10.89.2.0/24` | `bunkerweb` ↔ `vaultwarden` | Reverse-proxy upstream |

`cloudflared` cannot reach `vaultwarden` directly; `crowdsec` cannot reach `vaultwarden`; `vaultwarden` cannot reach `cloudflared` or `crowdsec`. Defense in depth, a compromise of any single container has limited blast radius.

The two `public-*` flavors omit the `tunnel` network (no `cloudflared` to wire) but keep `security` and `backend` identical, so switching from `cf-tunnel` to either public flavor reuses the existing Podman networks cleanly.

Subnets are pinned in the compose file so the aardvark-dns gateway IPs (`10.89.0.1`, `10.89.1.1`, `10.89.2.1`) referenced in `DNS_RESOLVERS` stay contractual across `down`/`up` cycles.

---

### **Container runtime**

* **Podman** runs all containers, rootless, under the dedicated `poduser` account.
* **crun** is the OCI runtime Podman delegates to, the default on Debian with nothing configured to select it. It is the low-level C program that actually creates the namespaces and cgroups and execs the container process once Podman has done the higher-level orchestration. crun is preferred over the Go-based `runc` alternative for being lighter (faster startup, smaller memory footprint) and for solid cgroup v2 support, which is what makes the compose resource limits behave correctly under rootless Podman. Its build ships the relevant security features compiled in (`+SECCOMP +APPARMOR +CAP +EBPF`); the `+EBPF` in particular is what lets `oci-seccomp-bpf-hook` trace syscalls for custom seccomp profiles (see `ideas.md` #11). The choice between crun and runc is purely the low-level execution mechanism: the stack's security properties come from rootless Podman, user namespaces, capability dropping, and seccomp, not from which of the two runtimes executes the container.
* **`podman-compose`** handles compose-file orchestration: parsing (`config --services` to enumerate services in `docker-update.sh`), `up`/`down`/`restart` for lifecycle, and image pulls.
* For interactive use, drop into a poduser login shell first (`sudo su - poduser`) then run `podman-compose ...` directly. The maintenance scripts use the non-interactive `sudo -u poduser podman-compose ...` form because they can't open a shell from within a script.
* `poduser` has **no sudo privileges** and is not in any privileged group, so the only way to touch containers is through root user-switching. Clean privilege boundary between the orchestrator (root scripts) and the runtime (poduser).
* No docker daemon installed on this VM. Earlier Ubuntu-based versions of this stack kept docker installed only because `podman-compose config --services` produced noisy header output on older podman; the Debian 13 + podman 5.x combination outputs cleanly and docker is no longer a dependency. (The PiHole VM, now on Debian 13 too, still uses `docker compose` because that's what its scripts were written against, separate stack, separate decision.)

---

## 🛡️ BunkerWeb Reverse Proxy + WAF

[BunkerWeb](https://www.bunkerweb.io/) is an nginx-based all-in-one reverse proxy that bundles ACME, security headers, country/UA blacklists, rate limiting, ModSecurity (CRS), and CrowdSec bouncer plugins behind a single configuration surface. It replaces the previous Caddy + Certbot + Cloudflare Worker bouncer combination.

The image used in all three compose flavors is the **`bunkerity/bunkerweb-all-in-one`** flavor (single container; no separate scheduler/UI/db), tracking **`:latest`**.

#### Why `:latest`, and what it costs

Deliberate: security fixes land without a manual version bump, which for an internet-facing WAF matters more here than reproducibility does. Currently resolves to **BunkerWeb 1.6.13** (image built 2026-07-16), shipping **OWASP CRS 4.27.0**. Two consequences worth having written down:

* **CRS can change version on any pull, with no changelog gate.** `paranoia.conf` depends on the CRS **v4** variable names `tx.blocking_paranoia_level` and `tx.detection_paranoia_level`. Those were already renamed once, from `tx.paranoia_level` / `tx.executing_paranoia_level` in CRS 3.3.x, with no back-compatibility mapping in either direction. If a future CRS renames them again, `paranoia.conf` silently becomes a no-op: detection drops to PL1, every PL2 exclusion becomes dead weight, and nothing errors. The audit log simply goes quiet, which under the promotion gate below reads as success. This is the single most important reason the post-pull check exists.
* **`:latest` only moves when you pull.** `podman-compose down` followed by `up -d` reuses the local image, so the tag by itself guarantees nothing about freshness. The nightly `docker-update.sh` is what actually advances it.

Post-pull verification commands (BunkerWeb version, CRS version, and proof that paranoia is genuinely at PL2) are in `MONITORING.local.md` § "Post-pull image check". Run it after any image bump.

### **Built-in features used**

| Feature | Configuration | What it does |
|---------|---------------|--------------|
| **ACME** | `AUTO_LETS_ENCRYPT: yes`, `LETS_ENCRYPT_CHALLENGE: dns` (or `http`), `LETS_ENCRYPT_DNS_PROVIDER: cloudflare` | Issues + renews Let's Encrypt certs. DNS-01 in `cf-tunnel` and `public-dns01`; HTTP-01 in `public-http01`. |
| **Reverse proxy** | `USE_REVERSE_PROXY: yes`, `REVERSE_PROXY_HOST: http://vaultwarden:8080`, `REVERSE_PROXY_WS: yes` | Proxies all traffic to Vaultwarden. WS support is required for `/notifications/hub`. |
| **TLS hardening** | `SSL_PROTOCOLS: TLSv1.3`, `SSL_CIPHERS_LEVEL: modern` | TLS 1.3 only (since 2026-12-08; TLS 1.2 had no post-quantum key exchange, so it was dropped, along with the `SSL_CIPHERS_CUSTOM` TLS 1.2 suite order); PQC hybrid key exchange (`SSL_ECDH_CURVE` defaults to `auto`, which selects X25519MLKEM768 on OpenSSL 3.5+). SSL Labs: **A** since this change (re-scan 2026-12-08), down from A+ with TLS 1.2 on; dropping TLS 1.2 was the only change. Kept on purpose: post-quantum key exchange for every client matters more than the grade, all the more after the Dec 2026 NSA post-quantum advisory. |
| **Real client IP** | `USE_REAL_IP: yes`, `REAL_IP_HEADER: CF-Connecting-IP`, `REAL_IP_FROM: 172.16.0.0/12 10.0.0.0/8 192.168.0.0/16` | `cf-tunnel` only: trusts Cloudflare's `CF-Connecting-IP` from the `cloudflared` hop. The two `public-*` flavors don't set this; BunkerWeb sees the real socket IP and forwards as `X-Forwarded-For`. |
| **Country blacklist** | `BLACKLIST_COUNTRY: CN RU KP IR SY CU VE BY` | Geo-blocks at the proxy. |
| **UA blacklist** | `BLACKLIST_USER_AGENT: python-requests python-urllib python-httpx httpx wget go-http-client libwww-perl masscan` (plus BW's own auto-fetched list) | Blocks scripted clients and known bad UAs. |
| **DNSBL** | `USE_DNSBL: yes`, `DNSBL_LIST: bl.blocklist.de dnsbl.dronebl.org` | Checks source IPs against public abuse lists. |
| **BunkerNet** | `USE_BUNKERNET: "no"` | **Disabled** (October 2026). BunkerNet is BunkerWeb's community threat sharing: it pulled ~100 shared bad IPs and reported this instance's attackers upstream. The list download and the reports go through the scheduler (Python, uses the proxy, so Squid), but each nginx worker also pings `api.bunkerweb.io` on every start/reload straight from Lua (`resty.http`, which has no proxy option), so that ping skipped Squid, got dropped by OPNsense and logged `bunkernet:init_worker() ... timeout`. Earlier this was put down to slowness on bunkerity's side; the firewall log (#firewall alerts, `212.47.236.2` = `api.bunkerweb.io`) showed it never left the DMZ. Nothing was lost by turning it off: CrowdSec's community blocklist is far larger and already covers the same ground. |
| **Rate limit** | `USE_LIMIT_REQ: yes`, `LIMIT_REQ_RATE: 5r/s`; `LIMIT_REQ_URL_1: ^/api/config$` at `LIMIT_REQ_RATE_1: 30r/s`; `LIMIT_REQ_URL_2: ^/icons/` at `LIMIT_REQ_RATE_2: 50r/s` | Per-IP throttle, no burst (BunkerWeb 1.6.x dropped `LIMIT_REQ_BURST`). Two routes get higher rates because the Bitwarden iOS app bursts them: ~20 parallel `/api/config` calls on unlock, and one `/icons/<domain>/icon.png` per entry while scrolling. Both are unauthenticated and cheap (icons are a redirect to the Bitwarden icon service). |
| **bad_behavior** | `USE_BAD_BEHAVIOR: no` | **Disabled**, naive non-200 counter false-positives on Vaultwarden's `/admin/diagnostics`. CrowdSec's scenario-based detection covers this surface instead. |
| **ModSecurity / CRS** | `USE_MODSECURITY: yes`, `USE_MODSECURITY_CRS: yes`, `MODSECURITY_SEC_RULE_ENGINE: On` | Engine is **On** (actively blocking) as of 2026-06-16; a request crossing the CRS blocking threshold is rejected (403). Every rule match is still written to `modsec_audit.log`. Exclusions for Vaultwarden's API were tuned + verified against live traffic before the flip; rollback to `DetectionOnly` is trivial if a false positive surfaces. Full detail in the [ModSecurity / OWASP CRS section](#-modsecurity--owasp-crs-blocking-tuned). |
| **CrowdSec bouncer** | `USE_CROWDSEC: yes`, `CROWDSEC_API: http://crowdsec:8080`, `CROWDSEC_MODE: live`, `CROWDSEC_CACHE_EXPIRATION: 60` | Looks up each client IP in CrowdSec LAPI on demand (verdict cached 60s); enforces bans inline (returns 403). Not `stream`: that mode re-downloaded the full ~115k-IP decision list on every 15s poll (~70 MB/min, memory spikes in the 192M crowdsec container). |
| **Server header suppression** | `REMOVE_HEADERS: Server Via X-Powered-By X-AspNet-Version X-AspNetMvc-Version` | Removes server-identification headers. |
| **Error-body passthrough** | `INTERCEPTED_ERROR_CODES: ""` | Empty override, BW does NOT replace upstream 4xx/5xx responses with branded HTML pages. Required so Vaultwarden's API JSON error bodies pass through to Bitwarden clients. |
| **Allowed HTTP methods** | `ALLOWED_METHODS: "GET\|POST\|HEAD\|PUT\|PATCH\|DELETE\|OPTIONS"` | Override BW's default (`GET\|POST\|HEAD`). Vaultwarden's API uses PUT (cipher edit + soft-delete to trash via `/api/ciphers/<id>/delete`), PATCH, DELETE, and OPTIONS (CORS preflight from web vault + browser extensions). Without this override, every vault edit 405s at the nginx layer before ModSec or Vaultwarden ever sees the request. Pipe-separated (regex alternation, not commas/spaces). |

### **Custom configs (`bunkerweb/custom-configs/`)**

Mounted at `/data/configs/` inside the container, BunkerWeb's native ingest path. The scheduler scans `/data/configs/<type>/`, writes into its DB, and renders to `/etc/bunkerweb/configs/` (which is internal and writable). Mount is `rw` (not `ro`) because BW's entrypoint creates per-type subdirs on boot.

| File | Type / scope | Purpose |
|------|--------------|---------|
| `server-http/headers-passthrough-apply.conf` | server-http | **Owns all outbound security headers** (HSTS, COOP, Referrer-Policy, Permissions-Policy, X-Content-Type-Options) using `more_set_headers`. Bypasses BW's env-var headers plugin to insulate against version-to-version drift in BW's emission rules. |
| `http/headers-upstream-passthrough.conf` | http | http-scope `map` directives that capture Vaultwarden's `X-Frame-Options` and `Content-Security-Policy` from upstream so the apply file can pass them through (preserving Vaultwarden's per-endpoint control, e.g., the Duo iframe on `/2fa-connector.html`). |
| `server-http/security-txt-lang.conf` | server-http | nginx `location` blocks for `/.well-known/security.txt` and `/robots.txt`; redirects `/security.txt` to the canonical path; re-applies headers (nginx `add_header` in a `location` replaces parent headers, so they must be repeated). |
| `server-http/ipcheck.conf` | server-http | `/__ipcheck` debug endpoint returning the caller's `$remote_addr` as JSON. Bookmark it to verify the PROXY-protocol → realip chain end to end; an RFC1918 address in the response means `REAL_IP_FROM` has stopped covering the bridge podman is SNAT'ing from. |
| `http/crowdsec-web-ui.conf` | http | Plain nginx `server` on `:7001` (TLS with the `/ui-tls` cert) proxying to the CrowdSec Web UI at `10.89.1.50:3000`, with its own log files. Not a BunkerWeb service, so none of BW's checks run there; LAN admin only. See [CrowdSec Web UI](#crowdsec-web-ui). |
| `http/apex.conf` | http | Bare-apex support: `map $host $bw_apex_backend` (the apex is the only served name with exactly one dot) plus a loopback-only `server` on `127.0.0.1:18080` returning `{"status": "ok"}` on `/` and a JSON 404 elsewhere. See [Apex domain](#apex-domain-hsts-preload) below. |

`bunkerweb/apex-dispatch.conf` sits **outside** `custom-configs/` on purpose: it is mounted on its own and included **inside** BunkerWeb's generated `location /` through `REVERSE_PROXY_INCLUDES`. Anything in `custom-configs/server-http/` lands at server level, where it must not run.

#### Apex domain (HSTS preload)

The domain is submitted to [hstspreload.org](https://hstspreload.org/), which requires the **bare apex** (not just the vault subdomain) to redirect HTTP to HTTPS on the same host and to answer on HTTPS with a valid cert and `Strict-Transport-Security` with `max-age>=31536000; includeSubDomains; preload`. If the apex doesn't resolve or doesn't answer, the check fails with `domain.tls.cannot_connect` and the entry is dropped from the list.

The real domain appears **nowhere in the repo**, only in `.env`:

* **`SERVER_NAME` lists both names**, e.g. `SERVER_NAME="vault.example.com example.com"`. BunkerWeb turns each name into its own service, with its own server block and its own Let's Encrypt cert (two certs via DNS-01, each covering one name and renewing on its own schedule; the scheduler logs "2 service(s)"). Every setting is global, so both services get the same controls and every apex request goes through exactly the same pipeline as a vault request: HTTP→HTTPS redirect, country / UA / rDNS blacklists, DNSBL, CrowdSec bouncer, ModSecurity, rate limiting, and the headers from `headers-passthrough-apply.conf`.
* **Only the proxy backend differs.** `http/apex.conf` maps `$host` to a backend by shape, not by name: exactly one dot means the apex. Only names in `SERVER_NAME` reach these server blocks (`DISABLE_DEFAULT_SERVER`), so that can only be the apex; the vault must therefore stay on a subdomain. `apex-dispatch.conf`, included inside the proxy `location /`, then does `set $backend0 …` so `proxy_pass` goes to `127.0.0.1:18080` instead of Vaultwarden.
* **The backend** is a loopback-only `server` in the same file: `/` returns `{"status": "ok"}`, anything else a JSON 404, and any method but GET / HEAD a JSON 405 (since 2026-11-18: the shared server block has to allow PUT / PATCH / DELETE / OPTIONS for Vaultwarden, so before that a POST to the apex got 200). It has `access_log off` and `modsecurity off` because the front server already logged and inspected the request; otherwise every apex hit would also be logged as coming from `127.0.0.1`.
* **Why not a `rewrite` to a dedicated location** (the first attempt): `rewrite … last` marks the request *internal*, and BunkerWeb's `access_by_lua` skips internal requests entirely. On 2026-09-27 that let `http://` on the apex serve 200 instead of 301, and a blacklisted `python-requests` UA got 200 on the apex versus 403 on the vault. Swapping only the backend keeps it an ordinary proxied request.
* **Coupling to watch:** `$backend0` is the variable BunkerWeb's reverse-proxy template uses (`set $backend0 …; proxy_pass $backend0;`). If an upgrade renames it, the apex silently falls through to Vaultwarden; the first curl below catches that.
* Explicit locations that match before `location /` (`/robots.txt`, `/.well-known/security.txt`, `/__ipcheck`, BunkerWeb's ACME challenge path) are served on the apex too, which is harmless and keeps HTTP-01 working on the `public-http01` flavor. `/__ipcheck` and the `/security.txt` redirect answer GET / HEAD only (405 otherwise, checked in their Lua content handlers); the two file-served ones already get that from nginx's static handler.
* **DNS:** `A` + `AAAA` for the apex point at the edge VPS, grey cloud, same as the vault hostname. Nothing changes on the VPS or OPNsense: the stream proxy forwards 80/443 without reading SNI. On the `cf-tunnel` flavor the apex would also need its own Public Hostname in the tunnel config.

Verify after deploying (substitute your domain):

```bash
curl -sI https://example.com/ | grep -i strict-transport         # HSTS present
curl -s  https://example.com/                                     # {"status": "ok"}
curl -s -o /dev/null -w '%{http_code}\n' https://example.com/x   # 404
curl -s -o /dev/null -w '%{http_code}\n' http://example.com/     # 301 to https
curl -s -o /dev/null -w '%{http_code}\n' -A python-requests/2 https://example.com/   # 403 (blacklists apply)
curl -s 'https://hstspreload.org/api/v2/preloadable?domain=example.com'  # no errors
```

#### Phase gotcha: never serve a `location` with a bare `return`

nginx runs each request through ordered phases, and **`return` fires in the `REWRITE` phase**, which finalizes the request and skips everything after it:

```
POST_READ      <- realip (PROXY protocol -> $remote_addr)
SERVER_REWRITE
FIND_CONFIG
REWRITE        <- `return` finalizes HERE, all later phases skipped
POST_REWRITE
PREACCESS      <- limit_req (LIMIT_REQ_RATE)
ACCESS         <- access_by_lua: ALL of BunkerWeb's blocking
POST_ACCESS
PRECONTENT
CONTENT        <- alias / proxy_pass / content_by_lua_block serve HERE
LOG
```

So a location whose body is `return 200 '...'` or `return 301 /elsewhere` bypasses the country / user-agent / rDNS blacklists, the in-stack CrowdSec bouncer, ModSecurity/CRS, DNSBL, `ALLOWED_METHODS`, **and** `limit_req` — it answers 200 to clients every other route denies.

Found on 2026-08-09 while confirming a new `BLACKLIST_COUNTRY` entry: the same blocked client got 403 on `/robots.txt` and 200 on `/__ipcheck`. Both `/__ipcheck` and the `/security.txt` redirect now use `content_by_lua_block` (a **content**-phase handler) so they inherit every control. Routes served by `alias` or `proxy_pass` are content-phase already and were never affected.

The edge CrowdSec firewall bouncer on the VPS was never bypassed either way — it drops banned IPs in nftables before the packets reach nginx at all. The country blacklist has no such edge equivalent, which is why geo-blocked clients were the ones reaching `/__ipcheck`.

ModSecurity-specific custom configs (`modsec-crs/paranoia.conf`, `modsec-crs/exclusions-before-crs.conf`, `modsec/exclusions-after-crs.conf`) are documented in the dedicated [ModSecurity / OWASP CRS section](#-modsecurity--owasp-crs-blocking-tuned) below.

---

## 🧪 ModSecurity / OWASP CRS (blocking, tuned)

> **Current state: the WAF is actively blocking.** As of 2026-06-16 the engine is set to `MODSECURITY_SEC_RULE_ENGINE: On` in all three compose files, so a request that crosses the CRS blocking threshold is now rejected (403), not just logged. Every rule match is still written to `/srv/bw-logs/modsec_audit.log` for review.
>
> How it got here: the engine ran in `DetectionOnly` for nearly two months while the Vaultwarden API exclusions were tuned. `modsec_audit.log` only retains 7 days (logrotate keeps the live file plus 7 rotated `.gz`), and that window showed only external scanners crossing the CRS blocking verdict (rule 949110), no legitimate traffic. The Vaultwarden API exclusions (below) were verified active against real live traffic, a genuine `/api/ciphers` sync and an `/admin/config` save, both returned HTTP 200 and both stayed sub-threshold. Only then was the engine flipped from `DetectionOnly` to `On`.
>
> Rollback is trivial if a legitimate false positive ever surfaces: set `MODSECURITY_SEC_RULE_ENGINE` back to `DetectionOnly` in the compose file and recreate the container. ModSecurity now sits alongside CrowdSec (scenario-driven IP bans) and BunkerWeb's other plugins (country / UA / DNSBL / rate limit) as an active defence layer, not just a logging tripwire.

### Configuration files

Three custom configs in `bunkerweb/custom-configs/` carry the CRS tuning:

| File | Type / scope | Purpose |
|------|--------------|---------|
| `modsec-crs/paranoia.conf` | modsec-crs | Sets CRS's `tx.detection_paranoia_level` and `tx.blocking_paranoia_level`. Detection and blocking both at **PL2** since 2026-11-20 (see [Paranoia levels](#paranoia-levels-detection-pl2-blocking-pl2) for how the flip was gated and how to roll back). |
| `modsec-crs/exclusions-before-crs.conf` | modsec-crs (phase 1) | **Preferred location** for request-side exclusions (rule IDs <950). Sets `tx.allowed_methods` to include PUT/PATCH/DELETE; a layered fallback at the ModSec layer. The actual upstream method gate is BunkerWeb's own `ALLOWED_METHODS` env-var (set in compose); this exclusion ensures that once `MODSECURITY_SEC_RULE_ENGINE` flips from `DetectionOnly` to `On`, CRS rule 911100 doesn't re-introduce a block on Vaultwarden's PUT/PATCH/DELETE traffic. |
| `modsec/exclusions-after-crs.conf` | modsec (phase 3) | Response-side exclusions (rule IDs 95x / 98x). Files ship with commented templates for the common Vaultwarden false positives, uncomment them only after the matching rule actually fires in `modsec_audit.log`. |

### Tuning workflow

1. Exercise real traffic against the stack (login, vault edit, attachment upload, send create, admin panel browse, etc.).
2. Tail `/srv/bw-logs/modsec_audit.log` and look for entries logging rule matches against legitimate requests. Capture the rule ID.
3. Add (or uncomment) an exclusion in the matching phase file:
    * Request-side rule (rule ID <950) → `exclusions-before-crs.conf`
    * Response-side rule (rule ID 95x / 98x) → `exclusions-after-crs.conf`
4. Restart the proxy:
    ```bash
    podman-compose -f docker-compose.public-dns01.yml restart bunkerweb
    ```
5. Repeat the action that triggered the false positive. Confirm the rule no longer fires.
6. **Done (2026-06-16):** after nearly two months in `DetectionOnly` (with `modsec_audit.log`'s 7-day retention window consistently showing only external scanners crossing the blocking threshold) and the exclusions verified against live `/api/ciphers` + `/admin/config` traffic, `MODSECURITY_SEC_RULE_ENGINE` was flipped from `DetectionOnly` to `On` in all three compose files. Rollback to `DetectionOnly` + recreate stays available if a legit FP surfaces.

### Paranoia levels: detection PL2, blocking PL2

`paranoia.conf` sets `tx.detection_paranoia_level=2` and `tx.blocking_paranoia_level=2`: every PL1 and PL2 rule that fires counts toward the inbound score, and 5 blocks. Blocking was raised from PL1 on **2026-11-20**. PL3 is not planned.

**What PL2 blocking adds:** 90 rules on top of PL1's 214, concentrated in exactly the two categories that produce every false positive in this stack, SQLi (31 of the 90) and RCE (19). Those are the rules that trip on encrypted blobs, base64 `==` padding, JWTs and argon2id hashes, which is to say on ordinary Vaultwarden traffic. CPU was never the concern: detection already ran at PL2, and upstream CRS documents that raising detection costs the same as raising blocking.

**How it was held, then flipped.** From 2026-06 to 2026-11 blocking stayed at PL1 while detection ran at PL2, so PL2 rules logged without blocking and exclusions could be tuned without breaking clients. The flip was gated on a **PL2 dry run** instead of a blind try:

* It works because detection is already PL2: every request that *could* score at PL2 has a PL2 rule firing on it and is therefore in `modsec_audit.log` (requests that trip nothing aren't logged, and can't be blocked by the flip either). Re-scoring each logged request as if blocking were 2 (PL1 + PL2 rules, CRITICAL 5 / ERROR 4 / WARNING 3 / NOTICE 2) shows exactly what the flip would have blocked. An exclusion whose scope is too narrow shows up there (its rule still fired); a correct one doesn't.
* Run over the 60-day archive (`/srv/logs/modsec-archive/`, kept by [`scripts/root_scripts/modsec-archive.sh`](scripts/root_scripts/modsec-archive.sh)), restricted to the vault host and Vaultwarden paths: **27 requests would have been newly blocked, none would have reached CrowdSec's ban score of 10**. 25 were the Accept-Charset scanner (920451, blocking those is the point). 2 were real logins: `POST /identity/connect/token`, `grant_type=refresh_token`, 942120 on the `==` padding of an opaque refresh token and 942450 on `0xAf8` inside a JWT one. Both excluded first, value-gated (`100069`).
* Then flipped, and checked live: an Accept-Charset request to `/alive` gets 403 (PL2 now scores), a token-shaped `refresh_token` reaches Vaultwarden (400, invalid token), and one with a quote in it gets 403 and posts the 🛑 "blocked a Bitwarden client" Discord alert (rule 100305) with `942120 in ARGS:refresh_token`.

**Rolling back** is one line: `tx.blocking_paranoia_level=1` in `paranoia.conf`, then `podman-compose restart bunkerweb`. A real client blocked from now on posts the 🛑 alert (rule 100305, with the rule + variable to exclude); a blocked request without a Bitwarden header (admin panel) posts as an unnamed modsec event. Either way it pings.

### Known exclusions list

This section will grow as false positives are identified and exclusions land. Each entry should explain **what triggered it**, **what client behaviour the rule mistook for an attack**, and **the rule ID + phase**.

Every rule below is **actively excluded** today. Sorted by rule ID. All of them live in `exclusions-before-crs.conf` unless noted.

| Rule ID | Phase | Trigger | Reason kept |
|---------|-------|---------|-------------|
| 911100 | 1 (request) | Vaultwarden API uses `PUT` / `PATCH` / `DELETE` for vault edits and item deletes; CRS default `tx.allowed_methods` is `GET HEAD POST OPTIONS`. | Preemptive: BW's `ALLOWED_METHODS` plugin is today's upstream method gate (set in compose, returns 405 if violated). This ModSec-layer exclusion ensures that once the engine flips from `DetectionOnly` to `On`, rule 911100 doesn't re-introduce a 403 block on PUT/PATCH/DELETE. |
| 920230 | 2 (request args) | **Two separate scopes, two root causes.** On `POST /admin/config`: the log format string at `ARGS:json.log_timestamp_format` (default `%Y-%m-%d %H:%M:%S.%3f%z`) has strftime tokens that match CRS's `%[0-9a-fA-F]{2}` multi-encoding heuristic. On `/icons/change-password-uri?uri=<url>`: a saved login URL that already contains a percent escape arrives double-encoded (`%253A`). | Both kept as separate exclusion IDs (100056 / 100058) so each rationale is independently documented and revertible. Checked by the 2026-11-20 PL2 dry run: no 920230 hit on either path would have blocked, so both scopes hold. The icon-path one is target-scoped (`ARGS:uri`) rather than a whole-rule removal, so 920230 stays armed on every other argument. |
| 930130 (+930140) | 1 (request URI) | `@pmFromFile restricted-files.data` is an unanchored substring match against `REQUEST_FILENAME` with no path-boundary awareness, and Vaultwarden's only icon route puts a saved login's **domain** straight into the URL path (`/icons/<host>/icon.png`). Real TLDs collide with the dot-directory entries (`.tools/`, `.wine/`, `.aws/`, `.azure/`, `.java/`), and the entries with no trailing slash collide *mid-label*, which is worse: `api.envoy.com` hits `.env`, `www.cvs.com` hits `.cvs`. | Verified 2026-07-22: a `.tools` icon lookup from a legitimate client returned **403**. PL1 + CRITICAL is +5 on its own and the threshold is 5, so this rule blocks single-handedly with nothing else contributing. Scoped to a fully-anchored icon-route regex whose first label can't start with a dot, so `/icons/.git/icon.png` and `/icons/.env/icon.png` still score; `/` and `%` are outside the character class, so traversal and double-encoded probes don't get the exclusion either. 930100 / 930110 (path traversal) untouched. 930140 is folded in because it's the same rule shape on the same variable against a newer, still-growing data file (`.crush` matches `www.crush.com`). |
| 931100 / 931130 | 2 (request args) | `/icons/change-password-uri?uri=<url>` takes a URL as a lookup **key**. 931130 (off-domain reference) and 931100 (RFI URL pattern) both fire because there's a URL in a param. | No remote inclusion happens: the endpoint has no route in Vaultwarden at all (it 404s), and `DISABLE_ICON_DOWNLOAD=true` kills the server-side fetcher regardless. Other 931xxx rules still apply on other paths. |
| 932200 | 2 (request body) | Same argon2id admin_token as 932240; the rule's whitespace-class operator runs over the `$argon2id$...` hash content. Confirmed in the audit log matching `ARGS:json.admin_token`. | Scoped to `/admin/config`, same as 932240. |
| 932240 | 2 (request body) | Argon2id-hashed admin_token (`$argon2id$v=19$m=...$<base64>$<base64>`) trips the rule's digit/quote/digit pattern on `POST /admin/config`. | Verified from `modsec_audit.log` (4 hits / 4 days). Scoped narrowly to `/admin/config`; other 932xxx RCE rules still apply on the same endpoint. |
| 942120 | 2 (request body) | Base64 padding `==` in encrypted cipher fields (`ARGS:json.login.password`, `json.login.username`, `json.login.fido2Credentials.*.counter`, etc.) on `POST/PUT /api/ciphers[/<uuid>]` is matched as a SQL operator. | Verified from `modsec_audit.log` (7 hits / 4 days). Without this, every cipher add/edit emits an `SQL Injection Attack: SQL Operator Detected` warning. Scoped to `/api/ciphers`, `/api/folders`, `/api/accounts/password` (the master-password change POSTs the same `==`-padded re-encrypted key blob), `/api/sends`, `/api/organizations` (`100050`). Second, separate scope since 2026-11-20 (`100069`, with 942450 below): `ARGS:refresh_token` on `POST /identity/connect/token`, an opaque refresh token ending in `==` padding. Value-gated: only when there's exactly one `refresh_token` and it's token-shaped (base64 / base64url chars, up to 3 JWT segments, at most `==` at the end); a quote, space or anything else and the rule scores as usual. |
| 942450 | 2 (request body) | "SQL hex encoding": `0xAf8`, five random characters inside a 668-char JWT refresh token (desktop app), read as a hex literal. Found by the 2026-11-20 PL2 dry run. | Same value-gated `100069` as the refresh-token scope of 942120 above, same field, same path. CRS 4.29 tags it PL2 (an old comment in the exclusions file said PL3, corrected). |
| 942210 | 2 (request body) | "Chained SQL injection": `0And8-`, random base64url characters inside a 668-char JWT refresh token (web vault) that happen to spell `And`. Live block on 2026-11-24, caught by the 🛑 rule-100305 alert. | Same value-gated `100069` as 942120 / 942450 above, same field, same path. The token fit the gate; only the rule list grew. |
| 942131 | 2 (request args) | The `/admin` login form submits `ARGS:token=<plaintext>`; complex passwords containing `$`, `%`, `^` etc. trip the SQL operator detector. | The token is only compared against the argon2id hash in `ADMIN_TOKEN`, never used in a SQL query, so the rule is structurally an FP here. Scoped to the bare `/admin` endpoint (`^/admin/?$`); other 942xxx rules still apply. |
| 942200 | 2 (request body) | Login / token / credential payloads on `/identity/connect/*`, `/identity/accounts/*` and `/api/accounts/*` trip the SQL-injection detector. Observed firing 2026-05-17 during a master-password-change + re-login wave. | Path regex is deliberately `^/(identity/connect\|identity/accounts\|api/accounts)(/\|\?\|$)`. An earlier draft used `(identity\|api\|connect)(/\|$)`, which both covered a non-existent `/connect/*` and was far too broad. The `(/\|\?\|$)` trailing match (rather than a bare `/`) is load-bearing: `DELETE /api/accounts` is a real route on the bare path carrying the same `masterPasswordHash` body as the covered `POST /api/accounts/delete`, and `\?` is needed because `REQUEST_URI` includes the query string. Removal is deliberately wholesale rather than target-scoped, because the audit-log review recorded the rule ID but not which of 942200's eight targets matched. |
| 942340 | 2 (request body) | "SQL authentication bypass 3/3" on a long encrypted field: `ARGS:json.sshKey.privateKey` (628-char encrypted string) when saving a new SSH key item from the desktop app, `POST /api/ciphers`. The rule's `t:urlDecodeUni` turns the base64 `+` into spaces, so random chars read as `or <word>...`. Live block on 2026-11-25. | Whole-rule removal (`100070`) on the same encrypted-blob API paths as 932380 / 932125 (`/api/ciphers`, `/folders`, `/accounts`, `/sends`, `/organizations`): any long encrypted field can get unlucky, so there's no fixed field to target. Those endpoints only take encrypted JSON from logged-in clients; every other 942xxx rule stays armed there. |
| 942430 | 2 (request body) | Special-char-heavy payloads exceed the rule's 12-character threshold: the JWT `access_token` query arg on `/notifications/hub` (Bitwarden WebSocket live-sync), the OAuth-style `/identity/connect/token` login + refresh, and the whole-URL param on `/icons/change-password-uri`. | Verified from `modsec_audit.log` (10 hits / 4 days). Fires on every client connect/refresh. The PL3/PL4 siblings 942431 / 942432 are pre-staged commented in the same file with the same three-path scope. |
| 953101 | 4 (response body) | Vaultwarden's English `/locales/<lang>/messages.json` legitimately contains the literal phrase "file size is" in i18n error messages, which 953101 looks for as a PHP error-string signature. | Verified from `modsec_audit.log` (4 hits / 4 days). Vaultwarden is Rust, not PHP, so the rule is structurally an FP for this app. Scoped to `/locales/`. Lives in **`exclusions-after-crs.conf`**. |

Both exclusion files also carry a set of **commented pre-stage stubs** for false positives that are either community-reported but unobserved here, or that only start scoring at PL3/PL4. Uncomment when the matching rule ID actually shows up in `modsec_audit.log`, never preemptively.

### When the audit log is too noisy

If too many rules fire to triage one at a time, the right move is **not** to mass-disable rules, drop the detection paranoia level temporarily (`tx.detection_paranoia_level` from PL2 to PL1 in `paranoia.conf`), get blocking running clean at PL1 first, then raise detection back to PL2 and work through the next batch. Permanent disables go in the exclusion files with a comment explaining why.

---

## 🛡️ CrowdSec Integration

CrowdSec is integrated to provide active protection against brute-force, enumeration, and probing attacks by **automatically banning malicious IPs**. Vaultwarden writes structured logs to `/srv/vw-logs/vaultwarden.log` using extended logging; BunkerWeb writes access/error/modsec_audit logs to `/srv/bw-logs/`. CrowdSec parses both in real time via the parsers we ship in `crowdsec/parsers/` plus its own hub-installed parsers.

This setup builds on the [Vaultwarden collection by Dominic-Wagner](https://app.crowdsec.net/hub/author/Dominic-Wagner/collections/vaultwarden), with our own parser/scenario customizations and a custom whitelist for Vaultwarden's `/admin/diagnostics` page.

**References**:
- [Dominic-Wagner's Vaultwarden Collection](https://app.crowdsec.net/hub/author/Dominic-Wagner/collections/vaultwarden)
- [BunkerWeb CrowdSec plugin docs](https://docs.bunkerweb.io/) (proxy-side bouncer)
- [Dominic-Wagner on GitHub](https://github.com/Dominic-Wagner)

### **Vaultwarden Logging Configuration**

Vaultwarden is configured in the compose file with:

* `/srv/vw-logs:/logs` as the dedicated log volume
* `EXTENDED_LOGGING=true`, `LOG_LEVEL=error`, and a consistent timestamp format (`%Y-%m-%d %H:%M:%S.%3f%z`)
* Custom rate limits designed to complement CrowdSec, three independent layers:

```bash
# Most strict, admin token bruteforce
ADMIN_RATELIMIT_MAX_BURST=10
ADMIN_RATELIMIT_SECONDS=300

# Tightened from VW default (10/60s), master-password attempts
LOGIN_RATELIMIT_MAX_BURST=3
LOGIN_RATELIMIT_SECONDS=60

# Generous, general API
RATELIMIT_MAX_BURST=100
RATELIMIT_SECONDS=60
```

This stack-orders the throttles from cheapest to most-targeted. CrowdSec then evaluates the resulting log lines against scenarios with longer-window logic and issues real bans on top of these per-request throttles.

### **Containerized CrowdSec**

CrowdSec runs as its own container alongside BunkerWeb (replaces the previous host-installed setup). Two named volumes hold its persistent state:

* `crowdsec-db` → `/var/lib/crowdsec/data`, bouncer keys, console enrollment state, decisions database, community blocklist
* `crowdsec-config` → `/etc/crowdsec`, hub-installed collections + auto-generated config files

Three bind mounts deliver our custom config into the right CrowdSec stages:

* `./crowdsec/parsers:/etc/crowdsec/parsers/s01-parse/vaultwarden:ro`
* `./crowdsec/scenarios:/etc/crowdsec/scenarios/vaultwarden:ro`
* `./crowdsec/whitelists:/etc/crowdsec/parsers/s02-enrich/vaultwarden:ro`

Each mounts into a `vaultwarden/` subdir so the hub can keep ownership of the parent dir for its own symlinks. The acquisition files (`crowdsec/acquis.d/*.yaml`) are mounted **per-file** for the same reason, overlaying the whole `acquis.d` directory `:ro` would block CrowdSec from writing sibling files (e.g., from auto-installed acquisitions).

`crowdsec/config.yaml.local` is mounted per-file too, at `/etc/crowdsec/config.yaml.local`. CrowdSec merges it over the volume's `config.yaml` at startup, so our two changes (the Web UI's `trusted_ips` entry and the Prometheus listener) stay in git while `config.yaml` itself stays the image's own. Memory limit: 256M (was 192M, raised with the Web UI).

### **Custom Parsers, Scenarios, and Whitelists**

#### **Parser**, `crowdsec/parsers/vaultwarden-logs.yaml`

Adapted from Dominic-Wagner's hub parser. Tags log events with `evt.Meta.log_type` values:

* `vaultwarden_failed_auth`, wrong master password
* `vaultwarden_failed_admin_auth`, wrong admin token
* `vaultwarden_failed_2fa_totp`, TOTP failure
* `vaultwarden_failed_2fa_email`, Email-2FA failure

#### **Scenarios**, `crowdsec/scenarios/vaultwarden-bf.yaml`

Two leaky-bucket scenarios, **tightened** from the hub defaults to suit a small homelab:

| Scenario | Filter | Capacity | Leakspeed | Blackhole | What it catches |
|----------|--------|----------|-----------|-----------|-----------------|
| `Dominic-Wagner/vaultwarden-bf` | All `vaultwarden_failed_*` log_types | 5 (was 20) | 5m (was 3m) | 4h | Repeated auth failures from one IP. ~6 attempts to overflow when paired with the 3/60s VW login throttle. |
| `Dominic-Wagner/vaultwarden-bf_user-enum` | `vaultwarden_failed_auth`, distinct usernames | 5 (was 20) | 30m | 4h | Multiple distinct emails from one IP, enumeration pattern. |

Legit user impact: 1–2 typos drains within minutes; never trips a ban.

#### **Scenario**, `crowdsec/scenarios/modsec-high-anomaly.yaml`

A custom `type: trigger` scenario: bans an IP the instant ModSecurity scores a request as an attack. It keys on CRS rule **949110** (the inbound anomaly-score verdict) and fires at score **≥ 10** (read from the rule's operator-match `Value`, since the `[msg]` field is empty once the engine is blocking). One hit = a 4h ban enforced by both bouncers.

Used **instead of** the upstream `crowdsecurity/modsecurity` collection, whose scenario bans on a single CRITICAL-severity rule (too aggressive). We install only the parser (`PARSERS: "crowdsecurity/modsecurity"` on the crowdsec service); `error.log` reaches it via the second `type: modsecurity` document in `acquis.d/bunkerweb.yaml`. The threshold of 10 is data-driven: with the engine `On`, legitimate traffic never reaches score 5, so 10 keeps a 2x margin while still catching lower-scoring / future "quiet" attacks.

#### **Whitelist**, `crowdsec/whitelists/admin-diagnostics.yaml`

Drops Vaultwarden's intentional `/admin/diagnostics/*` and `/admin/does-not-exist` 4xx probes before the `crowdsecurity/http-admin-interface-probing` scenario sees them. Without this, opening the admin diagnostics page once self-locks you with a 4h ban.

### **Blocklists**

On top of the bans from the scenarios above, the engine pulls ready-made blocklists through its console enrolment (`ENROLL_KEY`). The subscriptions live **only in the console** ([app.crowdsec.net](https://app.crowdsec.net) → Blocklists, free tier: the community list plus 3 more), not in any file here, so this table is the record of what's subscribed. A re-enrolled engine (lost `crowdsec-db` volume) has to be subscribed again.

| Blocklist | ~IPs | Category | Why it's here |
|---|---|---|---|
| CrowdSec Community Blocklist | 22k | Community | Automatic with enrolment; does most of the blocking (~14k packets dropped at the VPS in its first measured week). |
| Firehol greensnow.co list | 4.6k | General | IPs caught brute-forcing and scanning; the console's top suggestion for this engine (-30% alerts). |
| TOR Blocklist | 2.3k | Actors | Tor exit nodes. Nobody legitimately reaches this vault over Tor, but credential stuffers hide behind it, so it can't lock out a real user. |
| Firehol cruzit.com list | 13.6k | Behaviors | Compromised hosts scanning for vulnerabilities. Weakest of the set (21 packets dropped in its first week); first candidate to swap. |

**Why the list is kept small:** every IP is a row in CrowdSec's SQLite DB. BunkerWeb's live lookups (see Bouncers below) and the import after every start and blocklist refresh get slower as rows are added, so a list has to earn its slot. Keep the total around 40k and prefer lists aimed at what actually hits a login endpoint (brute force, scanners, anonymizers nobody here uses). Skip proxy/VPN lists: they never matched, and broad ones risk locking out family devices on hotel or work networks.

**Re-evaluate** every few months, or before adding a list. The `dropped` column per origin shows what each list actually blocked at the VPS edge (counters reset when the VPS bouncer restarts, so compare lists over the same window):

```bash
sudo su - poduser
podman exec crowdsec cscli metrics show bouncers
podman exec crowdsec cscli decisions list -a --limit 0 -o raw | wc -l   # total rows, aim for ~40k
exit
```

### **Bouncers**

CrowdSec bans are enforced at **two layers**, both fed by the single home CrowdSec engine:

1. **In-stack at BunkerWeb** (always on): the built-in CrowdSec plugin (`USE_CROWDSEC: yes`, `CROWDSEC_API: http://crowdsec:8080`, `CROWDSEC_MODE: live`, `CROWDSEC_CACHE_EXPIRATION: 60`) asks LAPI about each client IP on demand (verdict cached 60s) and returns `403 Forbidden` at the nginx level for any matching IP, before the request reaches Vaultwarden. This is the inline / application-layer bouncer.

2. **At the edge VPS** (when the `public-dns01` + VPS topology is in use): `crowdsec-firewall-bouncer-nftables` on the VPS polls the same LAPI over the WG tunnel every 10s (auto-registered as `VPS_FW_BOUNCER` via the `BOUNCER_KEY_VPS_FW_BOUNCER` env var on the home crowdsec service in [`docker-compose.public-dns01.yml`](docker-compose.public-dns01.yml), keyed off `CROWDSEC_VPS_BOUNCER_KEY` in `.env`). It programs nftables drop rules on the VPS, so banned IPs get dropped at the network edge before crossing the WG tunnel into home at all. Configured with `set-only: false` so the drop applies on every destination port, not just 80/443. Full install + config: [`vps/README.md` § "CrowdSec bouncer (block banned IPs at the VPS edge)"](vps/README.md).

The VPS layer is purely additive defense-in-depth on top of BunkerWeb's plugin: same engine making the decisions, two enforcement layers consuming them. If the VPS bouncer is ever down or absent, BunkerWeb still 403s; if BunkerWeb glitches mid-request, the VPS edge has already dropped most known-bad IPs. A new decision applies at the VPS edge within ~10s (its stream poll) and at BunkerWeb within 60s (live lookup cache).

This whole stack replaces the previous Cloudflare Workers bouncer (which enforced bans at Cloudflare's edge). The trade-off: bans now happen one hop later than the CF edge would, but the architecture works identically with or without Cloudflare in front, the engine + bouncers are operator-controlled, and there's no extra Worker to maintain or pay for.

### **CrowdSec Web UI**

[CrowdSec Web UI](https://github.com/TheDuffman85/crowdsec-web-ui) is a dashboard for the home CrowdSec engine: alerts with IP / AS / country details, active and expired decisions, manual bans and unbans, and a metrics page (parsers, bouncers, LAPI latency). It replaces `cscli` for day-to-day looking around; `cscli` keeps working as before.

```
admin workstation ──HTTPS :7001──▶ BunkerWeb's nginx (crowdsec-web-ui.conf, /ui-tls cert)
                                     └──HTTP, security network──▶ crowdsec-web-ui 10.89.1.50:3000
                                                                    ├──▶ crowdsec:8080 (LAPI, watcher login)
                                                                    └──▶ crowdsec:6060 (Prometheus metrics)
```

**Where and how it's reached**

* A `crowdsec-web-ui` service in all three compose files, on the `security` network only, with the fixed address `10.89.1.50`. It publishes no host port.
* `https://vaultwarden-home:7001`, served by a plain nginx `server` block in [`bunkerweb/custom-configs/http/crowdsec-web-ui.conf`](bunkerweb/custom-configs/http/crowdsec-web-ui.conf) with the same internal-CA cert as the 7000 UI. `bunkerweb` publishes `7001:7001`.
* Not a BunkerWeb service on 443: that listener only takes PROXY-protocol connections from the edge VPS, so a vhost there would be reachable from the internet and never from the LAN. 7001 is in no VPS_TUNNEL rule, and OPNsense lets only the admin device in (see [Admin Web UI access](#admin-web-ui-access-ports-7000-and-7001)).
* The server block proxies to the **IP**, not the container name. nginx resolves names once at startup and refuses to start if one doesn't resolve, so a stopped Web UI would otherwise take nginx, and the vault, down with it. With the IP, a stopped Web UI is just a 502 on 7001.
* Same nginx as the vault: a syntax error in that file stops nginx from loading. Check the vault still answers after any change to it.
* Own log files, `/srv/bw-logs/crowdsec-ui-access.log` and `crowdsec-ui-error.log`, so the UI's API polling stays out of the `access.log` / `error.log` that CrowdSec parses. Rotated with the rest of `/srv/bw-logs/*.log` by BunkerWeb's own logrotate (see [Log Rotation](#-log-rotation)).

**Login and permissions**

* Local admin account with password + TOTP, created on the first visit (the UI has no account until then, so create it right after the first start). No passkeys.
* The UI logs into LAPI as the watcher machine `crowdsec-web-ui`, password `CROWDSEC_WEBUI_PASSWORD` in `.env`. CrowdSec has no env var to pre-register a machine (unlike the `BOUNCER_KEY_*` bouncers), so it's registered once by hand and lives in the `crowdsec-db` volume; re-run it if that volume is ever rebuilt:
  ```bash
  podman exec crowdsec cscli machines add crowdsec-web-ui --password '<CROWDSEC_WEBUI_PASSWORD>' -f /dev/null
  ```
  `-f /dev/null` matters: without it, `cscli` overwrites the container's own credentials file.
* Full admin (bans, unbans, alert deletion). Deleting alerts needs more than the login: LAPI only allows it from an address in `api.server.trusted_ips`. [`crowdsec/config.yaml.local`](crowdsec/config.yaml.local) adds exactly `10.89.1.50` next to loopback, not the whole `security` network, so BunkerWeb doesn't get that permission.

**What it shows**

* 30 days of history (`CONFIG_CROWDSEC_SYNC_LOOKBACK`). CrowdSec flushes its own alerts after 7 days by default, so days 8-30 only exist in the UI's cache.
* Only local alerts and bans: the default feed leaves out the community blocklist (CAPI) and subscribed lists. Those are ~115k IPs that would bury the handful of local bans and load the CrowdSec container on every sync; they keep being enforced either way.
* Metrics page from `http://crowdsec:6060/metrics` (`level: full`, set in `config.yaml.local`). 6060 isn't host-published, so it's reachable on the `security` network only.
* `Europe/Luxembourg` (`TZ`), 24h clock, `dd/mm/yyyy`.

**Off on purpose**

* Update check (`CONFIG_UPDATES_ENABLED: "false"`): it would call `api.github.com`; the image is updated by the nightly `docker-update.sh` like the others, with a release-notes link in the #maintenance report.
* Notifications: no destinations configured. CrowdSec bans may get a Wazuh pipeline later instead.
* With both off and the GeoNames data inside the image, the UI needs no egress at all. Anything it still tried would be refused by Squid or OPNsense and show up in #squid or #firewall.

**Container**

* `ghcr.io/theduffman85/crowdsec-web-ui:latest`. Pulling from ghcr.io needs `ghcr.io` and `pkg-containers.githubusercontent.com` (where the layers download from) in both allowlists.
* Runs as the image's `node` user (`user: "1000:1000"`), `cap_drop: ALL`, `no-new-privileges`, read-only root filesystem with a `/tmp` tmpfs, 256M / 0.5 CPU.
* State in the `crowdsec-web-ui-data` volume (SQLite cache, admin account, settings). **Not backed up**: losing it means re-creating the admin and re-importing the last 7 days; bans themselves live in CrowdSec, never in the UI.

**Undo**: remove the service, its volume, the `7001` port and `crowdsec-web-ui.conf`, drop `10.89.1.50` from `config.yaml.local` (or the whole file), and `podman exec crowdsec cscli machines delete crowdsec-web-ui`. Nothing else depends on it.

---

## 🌐 Cloudflare Tunnel (reference only, not what I run)

> **Status**: this section describes the `docker-compose.cf-tunnel.yml` flavor. **I'm not running this**, it's preserved in the repo as a fully-working reference for anyone evaluating their own setup. Production here runs `docker-compose.public-dns01.yml` paired with the edge VPS in `vps/`; see [`vps/README.md`](vps/README.md) for that stack.
>
> Why I don't use cf-tunnel here: Cloudflare's TLS termination at edge sees plaintext request bodies (admin token POSTs, master-password hashes, login flow data), which is unacceptable in a password-manager threat model. Documentation kept below so the alternative is fully understood and so the comparison in [`vps/README.md`](vps/README.md) "Why a VPS" has a working baseline to point at.

When it WAS the active edge, `cloudflared` established an outbound-initiated tunnel to Cloudflare's edge, registered with the `CLOUD_TOKEN` from the dashboard. All inbound traffic for the public hostname (`SERVER_NAME`) arrived via this tunnel, with no host ports exposed on the VM.

* **Hidden origin IP**, the VM's public IP is never advertised in DNS or seen by clients
* **No inbound firewall rules required**, the tunnel is initiated outbound by `cloudflared`
* **DDoS absorption at Cloudflare**, attacks hit the edge, not the home network
* **Real client IP forwarded as `CF-Connecting-IP`**, BunkerWeb's `USE_REAL_IP` + `REAL_IP_HEADER` config trusts this and rewrites nginx's `$remote_addr` so logs and CrowdSec see actual visitor IPs

Limits when this was the active flavor: cloudflared added latency (~50–100ms tunnel hop) and an extra failure dependency (Cloudflare service health). For a personal vault accessed by ~5 users, both were acceptable.

---

## 🔄 Automation Scripts

Repo-side, the scripts are split by lifecycle and target user. On the VM, **`root_scripts/` and `setups_scripts/` deploy as they are under `/root/vault/`** (`/root/vault/root_scripts/`, `/root/vault/setups_scripts/`, root-owned, mode 700), with the backup-crypto material directly in `/root/vault/` next to them. `poduser_scripts/` deploys to `poduser`'s home; `truenas_scripts/` runs on the TrueNAS host.

### **Recurring (root, nightly via cron)**

| Script | Purpose |
|--------|---------|
| **`main.sh`** | Orchestrator. The **only script cron invokes**. Acquires a flock to prevent overlapping runs, then calls each phase in order and narrates failures with `explain_exit_code`. Final `STATUS:` line summarises what succeeded. Also emits a machine-readable JSON `run` summary (rolled up from each phase's status line via `emit_run_summary`, needs `jq`; falls back to overall-status-only without it) **before** the reboot, which the Wazuh agent ships to the manager → a nightly #maintenance Discord report (green OK, or an @ on degraded/fail and whenever a container image was updated, listing old → new versions). |
| **`backup.sh`** | (1) Stops containers via `podman-compose down` (sqlite must be at rest before tar) → (2) `tar /srv/vw-data` → (3) age-encrypt with the recipient public key → (4) minisign-sign the encrypted archive → (5) bundles encrypted archive + age binaries (Linux+Windows) + minisign binaries (Linux+Windows) + manifest (no instructions: restores follow [`RESTORE.md`](RESTORE.md)) → (6) cleans intermediates → (7) 30-day retention. **Failure aborts the whole orchestrator run**, no point updating a host whose data couldn't be captured. Exit codes 10–14. |
| **`docker-update.sh`** | Per-service podman image pulls with 3× retry, removes obsolete image IDs. Pull failures are logged but **non-fatal** (exit 0 so orchestrator continues). Exit code 20 only on compose-dir / stop-containers failure. |
| **`system-update.sh`** | `apt-get update / upgrade / dist-upgrade / autoremove`, ensures `unattended-upgrades` is installed + enabled, preserves `sshd_config` via `UCF_FORCE_CONFFOLD=1` on openssh-server upgrades (unattended reconfig could lock us out of the VM), and runs every upgrade with `--force-confdef --force-confold` so a locally edited config file is kept instead of stalling on dpkg's keep-or-replace prompt (the package's new version lands as `<file>.dpkg-dist`). Skips held packages and reports a newer `wazuh-agent` in the nightly report instead of installing it. Failures log-and-continue. Exit codes 30–33. |
| **`reboot.sh`** | **Always reboots** after safety gates pass (containers stopped + apt/dpkg lock free). The Debian `/var/run/reboot-required` flag misses reasons like "container image was updated", so the cycle unconditionally reboots instead. Exit code 40 if a safety gate blocks the reboot. |
| **`lib.sh`** | Shared library. Sourced by every phase script; never executed. Defines all readonly paths (auto-derived from where lib.sh sits), the `EXIT_CODE_DESC` associative array (single source of truth for non-zero codes), and helpers (`log`, `fail`, `warn`, `require_root`, `require_cmd`, `stop_containers`, `verify_age_prereqs`, `verify_minisign_prereqs`, `deadman_ping`, `explain_exit_code`, plus the maintenance-status helpers `emit_status` / `status_init` that append one JSON line per phase to `/srv/logs/status/`, printf-built so emitting never depends on `jq`). |

### **One-time (root, during VM rebuild + version bumps)**

| Script | Purpose |
|--------|---------|
| **`setup-age.sh`** | Pins [age](https://github.com/FiloSottile/age) binaries (Linux + Windows) from GitHub releases into `/srv/tools/age/<version>/`. `lib.sh` references the pinned path via `AGE_VERSION`. After running, bump the constant to activate. |
| **`setup-minisign.sh`** | Mirror of `setup-age.sh` for [minisign](https://github.com/jedisct1/minisign). Pins binaries into `/srv/tools/minisign/<version>/`. `lib.sh` references via `MINISIGN_VERSION`. |

**Note:** neither `age` nor `minisign` is added to `PATH`, callers must use the full `${AGE_BINARY}` / `${MINISIGN_BINARY}` paths (which `lib.sh` builds from `AGE_VERSION` / `MINISIGN_VERSION`). All scripts in `root_scripts/` already do this; humans running either tool by hand need to remember (e.g., `/srv/tools/age/v1.4.0/age -d ...`, `/srv/tools/minisign/2.0.1/minisign -V ...`).

Upstream signature verification of these downloads is **not yet implemented**, see `ideas.md` #8 for the planned approach (`gh attestation verify` is the leaning option).

### **Boot (poduser, via @reboot)**

| Script | Purpose |
|--------|---------|
| **`start-containers.sh`** | poduser's `@reboot` cron target. Waits for a default route + DNS resolution, then runs `podman-compose up -d --force-recreate`. Not called by `main.sh`; only by the poduser crontab. This is how containers come back up after the reboot triggered by `reboot.sh`. |

### **Shutdown (systemd unit)**

| File | Purpose |
|------|---------|
| **`vault-shutdown.service`** | The other half of `start-containers.sh`: a systemd unit (installed to `/etc/systemd/system/`) that runs `podman-compose down` as poduser on **every shutdown or reboot** of the VM (the Proxmox Shutdown button via the QEMU guest agent, `sudo reboot`, `reboot.sh`). Ordered to stop before poduser's systemd manager, while the containers still have somewhere to be stopped from. Without it, nothing owns the cron-started containers and a shutdown SIGTERMs them all at once. On the nightly reboot `backup.sh` has already stopped the stack. Logs to the journal, not to the maintenance logs. The `down` output is filed under podman's own scopes rather than the unit, so view the whole sequence with `journalctl -b -1 | grep -E "vault-shutdown|podman-compose\[|Stopping user@1001"`. Install steps in [`REBUILD.md`](REBUILD.md) Phase 14. |

### **Off-site replication (TrueNAS, via cron)**

| Script | Purpose |
|--------|---------|
| **`truenas-script.sh`** | Runs on TrueNAS (not the VM). Pulls daily encrypted bundles + all four phase logs from the VM via `scp`, then pushes a copy to the **Hetzner Storage Box** via rclone. Local backups on TrueNAS + cloud backups on Hetzner. |

**Why a dedicated `fetcher` user on the VM (and not just root):** the scp source is a purpose-built unprivileged account called `fetcher`. The backup bundle directory (`/srv/backups/`) and the four phase-log directories (`/srv/logs/{main,backup,docker,system}/`) have their ownership / group set so `fetcher` can read exactly those paths, nothing else on the VM is reachable to that user. Credential hardening mirrors the [`poduser`](#-container-startup-and-podman-user-configuration) pattern:

- **Not in the `sudo` group**, even with the SSH key, `fetcher` cannot escalate. No root-level commands, no service control, no package install.
- **SSH key auth only, passwords disabled at the daemon level.** `sshd_config` enforces `PasswordAuthentication no` globally, and `fetcher`'s password is locked anyway (`passwd -l`, since 2026-12-10; key logins still work because with `UsePAM yes` sshd leaves the lock check to PAM, which only checks expiry). `fetcher` is also explicitly listed under `AllowUsers` in sshd, so the daemon doesn't reject the connection on principle. The matching private key (`/root/.ssh/fetcher_vault_ecdsa521`, ECDSA P-521 since 2026-12-10) lives on TrueNAS, root-readable only.
- **The key only works from TrueNAS, and only for file copies.** Its `authorized_keys` line is `from="<truenas_ip>",restrict ecdsa-sha2-nistp521 <key> ...`: `from=` refuses the key from any other source address, `restrict` turns off port / agent / X11 forwarding, the PTY and `~/.ssh/rc` for it.
- **SFTP only, no shell.** The very end of `/etc/ssh/sshd_config` has `Match User fetcher` with `ForceCommand internal-sftp` (+ `AllowTcpForwarding no`, `X11Forwarding no`), so whatever the client asks for, sshd runs its built-in SFTP server. A shell login gets "This service allows sftp connections only." and is closed. Full block in [REBUILD.md](REBUILD.md) Phase 2.
- **`scp` keeps working because it runs over SFTP.** OpenSSH 9.0+ `scp` uses the SFTP protocol by default, which is exactly what `internal-sftp` serves; `truenas-script.sh` uses plain `scp` for that reason. **Never add `-O`** to those scp calls: `-O` switches back to the legacy scp protocol, which runs `scp` as a remote command, and the ForceCommand refuses that.
- **Read-only on the data it serves**, `fetcher` can read `/srv/backups/` and `/srv/logs/`, but cannot write to them, modify them, or reach `/srv/vw-data/`, `/srv/vw-logs/`, the compose files, or anything under `/root/`.
- **Still a standard `/bin/bash` shell in `/etc/passwd`.** It's never reached: ForceCommand runs before the login shell would. Forcing `/usr/sbin/nologin` instead gains nothing on top and breaks things on some setups, the lockdown is at the SSH daemon (no password auth, AllowUsers, ForceCommand) and at the filesystem (no sudo, read-only data scope), not at the shell.

So if the TrueNAS-side private key is ever stolen, it's useless from anywhere but TrueNAS's address, and even there the blast radius is "an attacker can pull the same encrypted bundles + logs the legitimate process pulls." They get nothing they couldn't already get by stealing the bundles directly off TrueNAS or Hetzner, and crucially, they cannot use the foothold to pivot anywhere else on the Vaultwarden VM.

### **Policy summary**

* **Backup failure aborts the whole nightly run**, no point updating a host you couldn't snapshot
* **Image-update + system-update failures log-and-continue**, retry tomorrow
* **Reboot is unconditional** if both safety gates pass (containers stopped + apt/dpkg lock free)
* The `STATUS:` line at the end of each `main.sh` run summarises what succeeded (`OK` / `DOCKER_UPDATE_FAILED_BACKUP_OK` / etc.)
* Human-readable logs land at `/srv/logs/{main,backup,docker,system}/` with 30-day retention; a machine-readable JSON status log lands at `/srv/logs/status/vault-maint-status.jsonl` (a single file, rotated host-side by logrotate copytruncate), which Wazuh tails for the nightly #maintenance Discord report. `DEADMAN_URL` stays as the independent external "did it run at all" net (the Discord summary fires when a run completes; it can't catch a run that never happened)

Only `main.sh` goes in cron, never schedule phase scripts independently. They depend on the orchestrator's locking and ordering.

---

## 🧱 DMZ Firewall Rules

The Vaultwarden service is isolated on its **own VLAN (VLAN-DMZ)** behind strict ingress and egress rules to ensure only **essential traffic** is allowed, minimizing the attack surface.

| # | Action | Protocol  | Source     | Destination                                                                                 | Port     | Description                        | Log |
|---|--------|-----------|-----------|---------------------------------------------------------------------------------------------|----------|-------------------------------------|-----|
| 1 | Pass   | TCP       | VLAN-DMZ  | DMZGW (`192.168.55.2`, dmz-gw's Squid)                                                     | 3128     | Allow HTTP/HTTPS egress via Squid  | Yes |
| 2 | Pass   | TCP/UDP   | VLAN-DMZ  | DMZGW (`192.168.55.2`, dmz-gw's Pi-hole)                                                   | 53       | Allow DNS via Pi-hole              | Yes |
| 3 | Block  | Any       | VLAN-DMZ  | (Any other VLANs)                                                                           | Any      | Block DMZ to other VLANs           | Yes |
| 4 | Pass   | UDP       | VLAN-DMZ  | This Firewall                                                                              | 123      | Allow NTP                          | Yes |
| 5 | Pass   | UDP       | VLAN-DMZ  | [Cloudflare_IPs](https://www.cloudflare.com/ips/)                                          | 7844 | Allow QUIC from Cloudflare (cf-tunnel reference flavor only; disabled today) | Yes |
| 6 | Pass   | TCP       | VLAN-DMZ  | Mailjet_SMTP (`in-v3.mailjet.com`)                                                          | 587      | Allow SMTP                         | Yes |
| 7 | Pass   | TCP       | VLAN-DMZ  | WAZUH (`192.168.30.2`, wazuh-home)                                                          | 1514, 1515 (`Wazuh_Agent_Ports`) | Allow the Wazuh agent (events 1514, enrolment 1515) | Yes |

Rule 7 sits first in OPNsense, above rule 1; it's listed last so the rule numbers used elsewhere in these docs stay the same. It's the only way the Vault VM reaches the home network: its Wazuh agent talking to the manager in VLAN 30.

Rules 1 and 2 are the two outbound chokepoints, both on dmz-gw (`DMZGW` is an OPNsense alias for its address). Rule 1 points at its Squid (HTTP/HTTPS); rule 2 points at its Pi-hole (DNS, with logging shipped into Wazuh, see [Outbound DNS via the dmz-gw Pi-hole + Wazuh visibility](#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility)). dmz-gw's own VLAN has the mirror rules (only the Vault VM may reach 53 and 3128, and dmz-gw itself reaches only the internet), so neither side has a path to the home LAN. Both allows sit **above** the catch-all VLAN block (rule 3), so DMZ → chokepoint traffic is permitted before the catch-all denies everything else cross-VLAN.

Every block from or to the Vault VM (rule 3, and OPNsense's logged default deny for everything else, e.g. the VM trying the internet directly instead of Squid) reaches Wazuh over syslog and pings #firewall on Discord, see [`wazuh-home/README.md` § Firewall blocks](wazuh-home/README.md#firewall-blocks-opnsense-syslog).

Rule 5 (UDP/7844 to Cloudflare IPs) is only meaningful when running the `cf-tunnel` reference flavor: that's how `cloudflared` reaches Cloudflare's edge to establish the outbound tunnel. The current `public-dns01` + edge VPS setup doesn't need it, so the rule and its `Cloudflare_IPs` alias are kept but **disabled** (a disabled alias stops downloading Cloudflare's list every hour). Going back to the tunnel means enabling both.

📄 **References**:
- `dmz-gw/squid/vault_domains_allow_proxy.txt` contains all domain allowlists configured in the Squid proxy
- [Cloudflare IP Ranges](https://www.cloudflare.com/ips/) are used to allow QUIC traffic when the `cf-tunnel` reference flavor is in use (rule 5 above)

### **Inbound from the edge VPS via WireGuard**

Public traffic enters the home network through a WireGuard tunnel from the edge VPS (see [`vps/README.md`](vps/README.md)). On the OPNsense **VPS_TUNNEL** interface, the rules below permit only the VPS's tunnel IP to reach the BunkerWeb VM, and only on the application ports we actually serve plus the CrowdSec LAPI:

| # | Action | Protocol | Source     | Destination    | Port | Description                  | Log |
|---|--------|----------|------------|----------------|------|------------------------------|-----|
| 1 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 443  | VPS to Vault on 443          | Yes |
| 2 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 80   | VPS to Vault on 80           | Yes |
| 3 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 8080 | VPS bouncer to CrowdSec LAPI | Yes |

All three rules are TCP-only. HTTP/3 / QUIC over UDP/443 is intentionally NOT exposed in this stack because PROXY protocol (used to preserve real client IPs through the VPS → WG → BunkerWeb chain) is TCP-only; see [`vps/README.md` § "Real client IP preservation"](vps/README.md). Clients negotiate down to HTTP/2 over TCP automatically; the trade-off favours real-IP visibility everywhere over the marginal HTTP/3 latency benefit.

Port 80 exists only for the BunkerWeb-side http→https 301 redirect, not for ACME validation (DNS-01 handles that). Drop rule 2 (and the matching nginx/UFW pieces on the VPS) if you want the narrowest surface; only valid on the `public-dns01` flavor since `public-http01` requires port 80 for ACME challenges.

Rule 3 carries CrowdSec ban-decision pulls from the VPS-side bouncer to the home LAPI. The VPS runs `crowdsec-firewall-bouncer-nftables`, which polls every 10s and programs nftables drop rules for any IP banned by the home engine (BunkerWeb bruteforce scenarios, community blocklists, CTI, manual `cscli decisions add`). Result: known-bad IPs get dropped at the VPS edge before crossing the WG tunnel, in addition to BunkerWeb's in-stack bouncer plugin still 403-ing inline at home (two enforcement layers, same engine making the decisions). See [`vps/README.md` § "CrowdSec bouncer (block banned IPs at the VPS edge)"](vps/README.md) for install and config. Omit rule 3 if you're not running the VPS-side bouncer.

> **Note on Rule 5 (QUIC):** Cloudflare publishes their IP ranges as a single aggregated list covering all of their services, they do not provide separate ranges per product (e.g., Tunnels, CDN, Workers). Because of this, the firewall rule must allow the entire [Cloudflare IP list](https://www.cloudflare.com/ips/) on UDP port 7844 so the `cloudflared` tunnel can be established. While this is broader than ideal, the rule is scoped to a single port (QUIC 7844) and only permits outbound UDP from the DMZ, limiting the effective exposure.

### **Admin Web UI access (ports 7000 and 7001)**

The BunkerWeb admin Web UI listens on `192.168.50.3:7000` and the [CrowdSec Web UI](#crowdsec-web-ui) on `192.168.50.3:7001` (both HTTPS, same internal-CA cert). Both are **deliberately absent from the VPS_TUNNEL rules above**, so they are never reachable from the public edge. To reach them from an admin workstation, add a pass rule on that workstation's interface scoped to its source → `192.168.50.3:7000/tcp` and `:7001/tcp`, and let the DMZ catch-all deny everything else. Anything sharing **VLAN-DMZ** with the VM reaches both ports directly without traversing OPNsense, so keep that VLAN to this one host. TLS / cert details are in [BunkerWeb Admin Web UI](#bunkerweb-admin-web-ui); after renewing the cert in `/srv/bw-ui-tls`, restart the `bunkerweb` container so 7001 picks it up too.

---

## 🌐 Outbound HTTP/HTTPS proxy, Squid on dmz-gw

> The Vaultwarden VM has **two outbound chokepoints**, both on the dmz-gw VM:
> - **HTTP/HTTPS** → Squid, `192.168.55.2:3128` (this section)
> - **DNS** → Pi-hole, `192.168.55.2:53` ([next section](#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility))
>
> The Vault VM doesn't reach the public internet directly for either protocol. HTTP/HTTPS goes through Squid's domain allowlist; DNS goes through Pi-hole, which logs every query, ships the log to Wazuh, and forwards upstream over DoH to Quad9. Each chokepoint is configured independently.
>
> One important nuance: when an app on the Vault VM uses the system's `http_proxy` env vars (apt, etc.), **Squid does the DNS lookup**, not the Vault VM. So those specific queries don't appear in Pi-hole's Vault-VM-scoped stream; Squid's allowlist is the gate for that path. The split between what each layer covers is documented in detail under [Which DNS queries Pi-hole actually sees from the Vault VM](#which-dns-queries-pi-hole-actually-sees-from-the-vault-vm).

Previously, domain access was restricted using firewall rules with domain allowlisting, but this approach was not reliable. I replaced it with a **Squid proxy**. Until October 2026 that ran on its own Ubuntu `proxy-home` VM, next to a separate Ubuntu Pi-hole VM; the two were then merged into **one Debian 13 VM** that runs both Pi-hole and Squid (one VM less on the Proxmox host). On 2026-11-28 both moved again, to the dedicated **dmz-gw** VM in its own VLAN, so the Vault VM no longer reaches the home LAN at all (see [`dmz-gw/README.md`](dmz-gw/README.md)). The trade-off is the same as with the merged VM: both egress gates live on one VM, so that VM's hardening and its Wazuh agent matter twice.

### **Proxy Architecture**

* Squid runs on dmz-gw (Debian 13, plain `apt install squid` from the distro, hardened to run without root), in its **own VLAN**, not the Vaultwarden VM's
* The Vaultwarden VM communicates through Squid (`192.168.55.2:3128`) for outbound traffic
* Only the Vault VM may use it: `acl vault_vm src 192.168.50.3` sits in both allow lines, so any other host gets a 403 (and UFW and OPNsense only let the Vault VM reach port 3128 at all)
* The rules in `dmz-gw/squid/squid.conf` go at the **very top** of the distro's default `/etc/squid/squid.conf` (above the `acl localnet` lines), so they decide before any default rule; the rest of the file stays stock
* Domain allowlisting is managed via `dmz-gw/squid/vault_domains_allow_proxy.txt` and enforced by `dmz-gw/squid/squid.conf`
* `dmz-gw/squid/squid.conf` implements a **whitelist-only** approach: allows access to listed domains, blocks everything else

The allowlist covers Debian apt + container registries + Cloudflare + GitHub (for binary pinning) + BunkerWeb's blacklist feeds + DB-IP (country MMDB) + CrowdSec's hub & community blocklist + `icons.bitwarden.net` (Vaultwarden's icon redirect target) + Mailjet SMTP + Wazuh agent feeds. See `dmz-gw/squid/vault_domains_allow_proxy.txt` for the canonical list with rationale per entry.

### **System-Wide Proxy Configuration**

To route all outbound traffic through the Squid proxy, five configuration files must be created/edited on the VM. Each serves a specific purpose to ensure proxy variables are available in different contexts:

#### **1. `/etc/environment`**
Repo copy as deployed: [`host-config/environment`](host-config/environment).
Sets proxy variables for the entire system so all programs launched normally inherit them. Applies to both root and regular users, but **not** to systemd services.

```bash
http_proxy="http://192.168.55.2:3128"
https_proxy="http://192.168.55.2:3128"
HTTP_PROXY="http://192.168.55.2:3128"
HTTPS_PROXY="http://192.168.55.2:3128"
NO_PROXY="localhost,127.0.0.1,0.0.0.0,::1,192.168.50.3,vaultwarden-home,crowdsec,bunkerweb,vaultwarden"
no_proxy="localhost,127.0.0.1,0.0.0.0,::1,192.168.50.3,vaultwarden-home,crowdsec,bunkerweb,vaultwarden"
```

#### **2. `/etc/systemd/system.conf.d/proxy.conf`**
Repo copy as deployed: [`host-config/systemd-proxy.conf`](host-config/systemd-proxy.conf).
Systemd does not read `/etc/environment`, so this file forces all systemd services to inherit the proxy variables.

```ini
[Manager]
DefaultEnvironment="HTTP_PROXY=http://192.168.55.2:3128"
DefaultEnvironment="http_proxy=http://192.168.55.2:3128"

DefaultEnvironment="HTTPS_PROXY=http://192.168.55.2:3128"
DefaultEnvironment="https_proxy=http://192.168.55.2:3128"

DefaultEnvironment="NO_PROXY=localhost,127.0.0.1,0.0.0.0,::1,192.168.50.3,vaultwarden-home,crowdsec,bunkerweb,vaultwarden"
DefaultEnvironment="no_proxy=localhost,127.0.0.1,0.0.0.0,::1,192.168.50.3,vaultwarden-home,crowdsec,bunkerweb,vaultwarden"
```

#### **3. `/etc/profile.d/proxy.sh`**
Repo copy as deployed: [`host-config/profile-proxy.sh`](host-config/profile-proxy.sh).
Loads the proxy variables for interactive shells (SSH sessions). Ensures proxy variables exist when a user opens a shell and runs commands manually.

```bash
# System-wide proxy settings for interactive shells

export http_proxy="http://192.168.55.2:3128"
export https_proxy="http://192.168.55.2:3128"

export HTTP_PROXY="$http_proxy"
export HTTPS_PROXY="$https_proxy"

export no_proxy="localhost,127.0.0.1,0.0.0.0,::1,192.168.50.3,vaultwarden-home,crowdsec,bunkerweb,vaultwarden"
export NO_PROXY="$no_proxy"
```

#### **4. Preserving Proxy Variables Through `sudo`**

When `main.sh` runs maintenance tasks, it uses `sudo -u poduser` to pull container images. This was failing with timeout errors because `sudo` strips environment variables by default, including the proxy configuration.

**Solution**: Configure `sudo` to preserve proxy variables with a drop-in, `/etc/sudoers.d/40-proxy-env` (repo copy: [`host-config/sudoers-proxy-env`](host-config/sudoers-proxy-env), mode 0440; it lived in `/etc/sudoers` itself until 2026-11-25). Never edit sudoers.d in place: write it to `/tmp`, check it with `sudo visudo -cf /tmp/40-proxy-env`, then `sudo install -m 0440 /tmp/40-proxy-env /etc/sudoers.d/40-proxy-env`. The line that matters:

```text
Defaults env_keep += "HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy"
```

This ensures Podman receives the proxy configuration even when invoked through `sudo`, allowing image pulls to work correctly through the Squid proxy.

#### **5. apt: `/etc/apt/apt.conf.d/01proxy`**
Repo copy as deployed: [`host-config/apt-proxy`](host-config/apt-proxy).
apt's own proxy setting, so every apt run uses Squid whatever environment it starts in (cron, systemd units, `sudo` without `env_keep`):

```text
Acquire::http::Proxy "http://192.168.55.2:3128";
Acquire::https::Proxy "http://192.168.55.2:3128";
```

**Containers keep the proxy they were created with.** Podman copies the proxy variables into each container when it is created (they end up in its `userdata/config.json`), so after changing the proxy address in these files a reboot is not enough: recreate the stack (`pcdown`, then `pcup`, as `poduser`). Check that none is left on the old address: `sudo grep -l '<old proxy ip>' /home/poduser/.local/share/containers/storage/overlay-containers/*/userdata/config.json` prints nothing.

#### **Critical: `no_proxy` Configuration**

Container service names (`crowdsec`, `bunkerweb`, `vaultwarden`; add `cloudflared` when running the `cf-tunnel` flavor), the VM's own address and name (`192.168.50.3`, `vaultwarden-home`), plus `0.0.0.0`, `localhost`, and the loopback addresses are all in the `no_proxy` list. This ensures:

* Container-to-container traffic stays inside Podman's network, never goes to Squid
* CrowdSec's LAPI (binds to `0.0.0.0:8080`) is reached directly when its own clients (the bouncer plugin in BunkerWeb) talk to it, without `0.0.0.0` in `no_proxy`, those calls would be misdirected through Squid and DENIED
* DNS for service names is resolved by Podman's aardvark-dns, not by an upstream resolver via Squid
* Calls to the VM itself (its own IP or name, e.g. the BunkerWeb UI on `:7000`) stay local: before the own address was added, Wazuh caught a `CONNECT 192.168.50.3:7000` going to Squid (denied); added at the dmz-gw cutover

Without these entries, container startup would fail with cryptic Squid `407` / `403` errors.

---

## 🌐 Outbound DNS via the dmz-gw Pi-hole + Wazuh visibility

> Second outbound chokepoint, on the same dmz-gw VM as Squid: the Vault VM's DNS server (handed out by the VLAN-DMZ DHCP) is dmz-gw's own **Pi-hole** (`192.168.55.2`), which serves only the Vault VM. Its `adguard/dnsproxy` sidecar forwards over DoH to Quad9, and full visibility comes from a small sidecar daemon on dmz-gw that tails Pi-hole's FTL SQLite database and ships one structured event per Vault-VM DNS query into Wazuh.

### Why Pi-hole instead of a plain dnsproxy

The earlier iteration ran `adguard/dnsproxy` directly on the `proxy-home` VM (the former Squid VM), with the Vault VM's `/etc/resolv.conf` pointing there. That worked, but had two costs: a second DoH stack to maintain just for one client, and DNS visibility limited to a `tail -f /srv/dnsproxy-logs/queries.log` on the proxy-home host (no SIEM integration at the time).

Moving the Vault VM onto the LAN Pi-hole (until 2026-11-28) dropped the duplicate stack and bolted the visibility piece directly onto Wazuh: every Vault VM query becomes an alert in the dashboard, scoped to the Vault VM's source IP, with full per-query metadata (qtype, query, status, blocked-or-not, upstream). dmz-gw keeps that design (same compose upstream, same allowlist file, same sidecar) but on a VM of its own, so the Vault VM's DNS no longer touches the LAN.

The encrypted upstream is unchanged: Pi-hole forwards to Quad9 over DoH via its dnsproxy sidecar, so no plaintext DNS for the Vault VM leaves the house.

### Why the FTL SQLite DB instead of Pi-hole's text log

Pi-hole's dnsmasq text log (`/var/log/pihole/pihole.log`) emits four-plus different syntactic patterns for "this query was blocked" depending on the source: `gravity blocked` (adlist), `exactly denied` (manual), `regex denied`, `blocked upstream with NULL address`, `reply X is blocked due to upstream response (answer)` followed by `<not set> X is 0.0.0.0`. Pi-hole versions reword these and add new flavors over time. Building a Wazuh decoder regex that catches every variant and stays correct across upgrades was whack-a-mole.

The FTL SQLite DB at `/etc/pihole/pihole-FTL.db` (host bind mount on dmz-gw: `/home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db`) has a normalized **status** integer column that knows authoritatively what happened, regardless of how the dnsmasq text log phrased it. The sidecar reads it directly and emits one merged JSON event per query, with the block source as a stable enum (`blocked-gravity`, `blocked-deny-exact`, `blocked-upstream-null`, `blocked-external-null-reply`, ...) plus a single boolean `blocked` field for dashboard filtering.

### Architecture

```
[ Vaultwarden VM, 192.168.50.3 ]
  /etc/resolv.conf -> 192.168.55.2 (from the VLAN-DMZ DHCP)
            │
            │  UDP/53 (VLAN-DMZ -> DMZGW; OPNsense pass rule 2)
            ▼
[ dmz-gw VM, 192.168.55.2 ]
   ├─ pihole-FTL (dnsmasq, rootless Podman as poduser)
   │     └─ writes /etc/pihole/pihole-FTL.db (SQLite; on the host: /home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db)
   ├─ adguard/dnsproxy (sidecar, DoH upstream to Quad9)
   ├─ pihole-ftl-tail.py (sidecar daemon, systemd-managed, polls FTL DB every 10s)
   │     filters to Vault VM client, emits JSON events
   │     -> /var/log/vault-dns/events.log
   └─ wazuh-agent
         │  tails /var/log/vault-dns/events.log (JSON)
         ▼
[ wazuh-home (Wazuh manager) ]
   ├─ built-in JSON decoder auto-extracts data.* fields
   ├─ rule 100250 (level 0): every Vault DNS event, archived
   ├─ rule 100251 (level 3): resolved query (forwarded / cached / etc)
   ├─ rule 100252 (level 6): Pi-hole's allowlist policy denied (gravity / regex / exact / CNAME variants)
   └─ rule 100253 (level 4): upstream returned non-answer (NULL / NXDOMAIN / NODATA, e.g. a domain Quad9 blocks as malicious, or one with no A record)
```

### What's where in this repo

The dmz-gw Pi-hole stack lives in [`dmz-gw/`](dmz-gw/) (the LAN Pi-hole, which no longer serves the Vault VM, is in [`PiHole/`](../PiHole/) at the root of this repo). Everything Wazuh-related (the sidecar daemon + manager-side rules + agent localfile snippet) lives in [`wazuh-home/`](./wazuh-home/), see its README for the architecture diagram, file mapping (which snippet goes on which VM), apply order, verification steps, and migration notes if you're upgrading from the previous text-log pipeline.

Quick summary of what's in `wazuh-home/`:

| File | Where it goes | What it does |
|------|---------------|--------------|
| `wazuh-home/sidecar/pihole/pihole-ftl-tail.py` | Install at **dmz-gw** `/usr/local/sbin/pihole-ftl-tail.py` | Daemon: polls Pi-hole's FTL SQLite DB, emits one JSON event per Vault VM query |
| `wazuh-home/sidecar/pihole/pihole-ftl-tail.service` | Install at **dmz-gw** `/etc/systemd/system/` | systemd unit (root, hardened, 10s polling tick) |
| `wazuh-home/dns/pihole-agent.localfile.xml` (dmz-gw's copy: `dmz-gw/agent-localfile.xml`) | Append to `<ossec_config>` in **dmz-gw** `/var/ossec/etc/ossec.conf` | Tells the agent to tail the sidecar's `/var/log/vault-dns/events.log` (JSON format) |
| `wazuh-home/manager/manager-global.snippet.xml` | One line inside `<global>` in **wazuh-home** `/var/ossec/etc/ossec.conf` | Enables `logall_json` so level-0 events land in `archives.json` (paired with `archives.enabled: true` in `/etc/filebeat/filebeat.yml` to also expose them as the `wazuh-archives-4.x-*` index in the dashboard) |
| `wazuh-home/dns/manager-rules.xml` | Append inside **wazuh-home** `/var/ossec/etc/rules/local_rules.xml` | Four-rule chain: 100250 (archive base) + 100251 (resolved) + 100252 (Pi-hole policy block) + 100253 (upstream no-answer) |

### Which DNS queries Pi-hole actually sees from the Vault VM

The diagram above shows `/etc/resolv.conf -> 192.168.55.2`, but that's only half the story. The Vault VM uses **explicit proxy mode** for HTTP/HTTPS via Squid, which means a lot of name resolution doesn't happen on the Vault VM at all.

When something on the Vault VM uses the system's `http_proxy` / `https_proxy` env vars (apt, BunkerWeb's blacklist downloads, CrowdSec hub fetches, Vaultwarden's icon redirects, etc.), the actual DNS lookup is done by **Squid on dmz-gw**, not by the Vault VM:

1. The app sends `CONNECT example.com:443 HTTP/1.1` (or `GET http://example.com/...` for plain HTTP) to Squid.
2. Squid receives the request, calls its own resolver to turn `example.com` into an IP, checks `example.com` against `vault_domains_allow_proxy.txt`, and either proxies the connection or returns 403.
3. The Vault VM never issued a DNS query for `example.com`. Pi-hole's per-Vault-VM allowlist never sees it.

So Pi-hole's strict allowlist for the Vault VM doesn't cover everything. It covers the queries the **Vault VM does itself**, which excludes anything proxied through Squid. The two layers are complementary, not redundant.

#### Coverage by egress path

| Egress path | DNS gate | Connection gate |
|---|---|---|
| HTTP/HTTPS via `http_proxy` (apt, app SDKs, etc.) | dmz-gw's own resolvers (Quad9, `1.1.1.3`), NOT Pi-hole-filtered | **Squid** allowlist |
| Direct UDP/QUIC (e.g. `cloudflared` to Cloudflare edge, `cf-tunnel` reference flavor only; not used today) | **Pi-hole** (Vault allowlist) | OPNsense rule 5 (UDP/7844 to Cloudflare IPs only) |
| Direct TCP outside Squid (e.g. SMTP to Mailjet `:587`) | **Pi-hole** (Vault allowlist) | OPNsense (specific allows; default-deny otherwise) |
| DNS itself (potential exfiltration channel) | **Pi-hole** (Vault allowlist) | n/a |
| Reverse DNS (`*.in-addr.arpa`, `*.ip6.arpa`) | **Pi-hole** (Vault allowlist) | n/a |

Each row has at least one chokepoint enforcing the allowlist. No single layer is solely responsible for any path.

A malicious process on the Vault VM trying to phone home:

- **Via HTTP/HTTPS proxy**: Squid's allowlist denies the CONNECT, even though Squid's resolver looked up the destination. The TCP connection to the C2 IP never opens.
- **Via raw TCP/UDP not through Squid**: Pi-hole's allowlist denies the DNS lookup, so the process can't get an IP. Even if it had a hardcoded IP, OPNsense default-denies the egress at L3/L4.
- **Via DNS-tunneling exfiltration** (encoding data in subdomain names): Pi-hole's allowlist denies the lookup. This is the failure mode Squid alone wouldn't catch, which is why Pi-hole's role isn't redundant.

#### Squid's own DNS, deliberately not strict

Squid doesn't resolve through Pi-hole at all. It uses dmz-gw's own resolvers, Quad9 (`9.9.9.9`) and Cloudflare (`1.1.1.3`) from the DMZGW VLAN's DHCP, so the host and Squid keep resolving even while the Pi-hole container is down or restarting (and at boot, before it starts). Those lookups aren't subject to the Vault-VM strict allowlist, and that's intentional: Squid only resolves domains it's about to proxy traffic to, and its allowlist gates that traffic. Squid is essentially a "resolve + connect on behalf of the Vault VM" service whose actual policy gate is the allowlist. If dmz-gw itself is compromised the entire egress story falls apart, but that's a higher-trust component protected by its own Wazuh agent and host hardening, not by adding more DNS-layer rules.

### DNS-layer allowlist for the Vault VM (Pi-hole Default group)

**Pi-hole acts as a strict allowlist enforcer for the Vault VM**, on top of also being the visibility layer. The Vault VM can resolve only domains explicitly allowlisted; every other lookup is denied at the DNS layer (returns `0.0.0.0`) and surfaces as a Wazuh alert. The Vault VM is this Pi-hole's only client (UFW and OPNsense let nothing else reach dmz-gw's port 53), so the policy sits on Pi-hole's **Default group**; on the LAN Pi-hole it needed a separate `vaultwarden-vm` group so the LAN clients stayed unaffected.

This is **defense-in-depth on top of Squid**. Squid (`dmz-gw/squid/squid.conf` + `vault_domains_allow_proxy.txt`) is the actual content gate for HTTP/HTTPS egress. The Pi-hole DNS allowlist gives a second enforcement layer, plus catches DNS-only reconnaissance (a compromised host resolving names to enumerate services without ever opening a connection). Both lists must stay in sync; see [`vault_domains_allow_dns.txt`](./vault_domains_allow_dns.txt) for the Pi-hole-format mirror of the Squid allowlist, and `ideas.md` for the planned single-source-of-truth automation.

`vault_domains_allow_dns.txt` is split into two sections: a **bulk** section of bare-domain exact-match entries (consumed by Pi-hole's "Add allowlist" URL feature) and an **apex** section listing regex entries for apex+subdomain matches that have to be added by hand. The apex section is necessary because Pi-hole 6's allowlist URL parser doesn't accept ABP syntax (`||apex^`), even though the same parser does accept it for blocklist URLs.

How to wire it in dmz-gw's Pi-hole web UI (everything on the **Default** group):

1. **Lists**: remove the default adlist. The Squid allowlist + this allowlist replace adlist filtering for this client.
2. **Lists → Add allowlist** (green button): paste the **raw GitHub URL** of the file as the address, Default group:
   ```
   https://raw.githubusercontent.com/DiogoF-Hub/Homelab/main/Vaultwarden/vault_domains_allow_dns.txt
   ```
   Pi-hole parses the bare-domain lines as exact-match allows. Lines starting with `#` are comments and ignored; the regex lines in the "APEX (manual regex)" section at the bottom of the file are also `#`-prefixed so gravity skips them.
3. **Domains**: for each line in the **APEX section** at the bottom of `vault_domains_allow_dns.txt`, add an Allow Regex entry, Default group, **except** `cloudfront.net` and `r2.cloudflarestorage.com` (only Squid needs those, see [`dmz-gw/README.md`](dmz-gw/README.md)). One-time setup.
4. **Domains**: add **one** Deny Regex entry, value `.*`, Default group. This is the default-deny that catches everything not allowed by steps 2 + 3. Pi-hole evaluates Allow before Deny, so `.*` only applies to lookups that didn't match.
5. **Tools → Update Gravity** to fetch and apply.

Net effect: full resolution for allowlisted domains via Pi-hole's DoH upstream; every other domain returns `0.0.0.0` at DNS time. Each blocked attempt becomes a level-6 Wazuh alert (rule 100252, `status=blocked-regex`) so misconfigurations and unknown unknowns are immediately visible. Upstream-driven non-answers (a domain Quad9 blocks as malicious, domains with no A record, etc.) fire rule 100253 at level 4 instead, visible but distinct from "your allowlist policy hit."

#### Updating the allowlist later

- **Bulk section (step 2)**: edit the file in the repo, push, then **Tools → Update Gravity** in Pi-hole (or wait for the next scheduled gravity run, default daily). Pi-hole re-fetches the URL and reconciles the gravity DB; entries are added or removed to match the updated file. No need to re-add the list or restart anything.
- **Apex section (step 3)**: add or remove via the UI by hand. Mirror the change in the file's APEX section so the source of truth stays in the repo. The apex section being commented out means it doesn't break gravity but stays diff-able.
- **Squid mirror**: when you add a new outbound destination, also mirror in `dmz-gw/squid/vault_domains_allow_proxy.txt` and redeploy Squid.

#### Bootstrap / refinement workflow

After deploying the allowlist + deny, expect a flurry of `100252` alerts during the first few days as edge cases (rDNS / `*.in-addr.arpa`, search-list expansions, glibc opportunistic lookups, missed apex domains) hit the deny. Each one is either:

- **Legit Vault VM activity that's missing from the allowlist**: add the domain to both `dmz-gw/squid/vault_domains_allow_proxy.txt` and `vault_domains_allow_dns.txt`, push, redeploy Squid, run Update Gravity in Pi-hole.
- **DNS noise** (rDNS, search-list, etc.): for PTR queries on `*.in-addr.arpa` you'd need a wildcard match Pi-hole's gravity-format can't quite express, so add it as a manual Allow Regex like `(^|\.)in-addr\.arpa$` on the Default group, OR accept the failure (most apps degrade gracefully when rDNS fails).
- **Genuinely unexpected**: that's the alert earning its keep.

The noise floor settles to "real signal only" within a week or two.

### Operations cheat sheet

```bash
# === On dmz-gw ===

# Confirm the FTL DB is reachable on the host
sudo sqlite3 -readonly /home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db \
  "SELECT count(*) FROM queries WHERE timestamp > strftime('%s','now','-1 hour')"

# Sidecar status + recent events
sudo systemctl status pihole-ftl-tail
sudo journalctl -u pihole-ftl-tail -n 20
sudo tail -f /var/log/vault-dns/events.log

# Confirm the wazuh-agent is tailing the merged log
sudo grep "vault-dns-events" /var/ossec/logs/ossec.log | tail
# expect: Analyzing file: '/var/log/vault-dns/events.log'

# === On wazuh-home ===

# Watch Vault-VM alerts arrive in real time
sudo tail -f /var/ossec/logs/alerts/alerts.json \
  | jq -r 'select(.rule.id=="100251" or .rule.id=="100252" or .rule.id=="100253") | "\(.timestamp) [\(.rule.id)] \(.data.qtype) \(.data.query) \(.data.status)"'

# Validate manager config after editing local_rules.xml
sudo /var/ossec/bin/wazuh-analysisd -t
```

### Unexpected-domain alerting

Already covered without extra code: the Vault VM resolves through dmz-gw's Pi-hole, whose Default group has a `.*` deny-regex plus an allowlist, so any lookup that isn't on the allowlist comes back `status=blocked-regex`, fires rule 100252 and pings #dns. That replaces the allowlist-anomaly sidecar idea sketched in [ideas.md](ideas.md) #7 Phase C.

---

## 📋 Log Pipeline

A map of every log this stack writes, what each one captures, and what consumes it. Two VMs, two perspectives: the Vault VM itself and dmz-gw, its egress gateway.

### Vaultwarden VM

| Log file | What it captures | Currently consumed by | Future consumers |
|----------|------------------|------------------------|------------------|
| `/srv/vw-logs/vaultwarden.log` | Vaultwarden app log: failed logins, failed admin auth, failed 2FA (TOTP + email), app errors. Enabled via `EXTENDED_LOGGING=true` + `LOG_FILE` in compose. | CrowdSec (custom parsers in `crowdsec/parsers/vaultwarden-logs.yaml`, scenarios in `crowdsec/scenarios/vaultwarden-bf.yaml`) | Wazuh (planned, see [ideas.md](ideas.md) #7 Phase B) |
| `/srv/bw-logs/access.log` | Every BunkerWeb HTTP request, 200s, 4xx, 5xx, all of it. The full request log. | CrowdSec (hub-installed parsers for nginx access patterns) | Wazuh (planned) |
| `/srv/bw-logs/error.log` | Nginx errors at the proxy layer (upstream timeouts, config issues, etc.), inline ModSecurity warnings, and BunkerWeb's `[ACCESS] denied access from <plugin>` lines. | CrowdSec (hub-installed parsers), **`modsec-tail.py` sidecar** (only the `[ACCESS] denied` lines: `denied_by` on modsec events + `bw_deny` events) | Wazuh (planned) |
| `/srv/bw-logs/modsec_audit.log` | **Only WAF-triggered events** (`SecAuditLogParts ABCFHJKZ` with `RelevantOnly` selector): every CRS rule match with full request context. Engine is `On`/blocking as of 2026-06-16, see [ModSecurity / OWASP CRS](#-modsecurity--owasp-crs-blocking-tuned). | Operator (manual review during exclusion tuning), CrowdSec (via error.log inline), **`modsec-tail.py` sidecar** (flattens each transaction to `/var/log/modsec-events/events.log` for Wazuh) | , |
| `/var/log/modsec-events/events.log` | Flattened ModSecurity events from the `modsec-tail.py` sidecar: one JSON line per CRS-matched transaction (`event_type=bw_modsec`: the tiering fields `srcip / method / path / http_code / engine / rule_ids / anomaly_score / band / hostname / attacks / rule_msgs / matched_in / unique_id / blocked / client_name`, plus the full record unredacted: uri + query, headers, body, per-rule matched data, `raw`, `denied_by`, `lookup` / `lookup_safe`), and one per BunkerWeb plugin denial (`event_type=bw_deny`). Sidecar runs as the dedicated `modsectail` user. | Wazuh agent (tails as JSON; manager rules 100300-100305 + 100320-100321 in [`wazuh-home/modsec/manager-modsec-rules.xml`](./wazuh-home/modsec/manager-modsec-rules.xml); `band=high` → #modsec Discord) | n/a |
| `/var/log/fail2ban.log` | fail2ban's own log: sshd-jail bans / unbans / jail lifecycle. Present on every host running the jail. | fail2ban itself, Wazuh agent (tails as syslog; manager `fail2ban-file` decoder + rule 100401; ban → #fail2ban Discord) | n/a |
| `/srv/bw-logs/crowdsec-ui-access.log`, `crowdsec-ui-error.log` | Requests to / errors of the CrowdSec Web UI's 7001 server block. Client address is the podman bridge (rootless port forwarding SNATs), not the admin device. Kept separate so CrowdSec doesn't parse admin traffic. | Operator (debugging) |, |
| `/srv/bw-logs/bunkerweb.log`, `redis.log`, `scheduler.log`, `ui.log` | BW's own internal logs: scheduler runs, Redis state, web UI activity, top-level container output. | Operator (debugging) |, |
| `/srv/bw-logs/letsencrypt/*` | certbot logs from BW's bundled ACME flow. **Rotated internally by BW**, not in scope for the host logrotate config. | Operator (cert renewal debugging) |, |
| `/srv/logs/{main,backup,docker,system}/*.log` | Maintenance script logs, one file per phase per day. `main-YYYY-MM-DD.log` (orchestrator), `vault-backup-YYYY-MM-DD.log`, `update-YYYY-MM-DD.log` (docker), `system-autoupdate-YYYY-MM-DD.log`. 30-day retention enforced by `find -mtime +30 -delete` at the end of each phase script (NOT logrotate). | Operator, TrueNAS (pulled nightly via `truenas-script.sh`) | , (human-readable; the machine-readable summary is the JSONL row below) |
| `/srv/logs/status/vault-maint-status.jsonl` | Machine-readable maintenance status: one JSON line per phase (`emit_status` in `lib.sh`) plus a final `phase=run` rollup (`emit_run_summary` in `main.sh`), with `event_type=vault_maint`, `status`, the derived `vw_sev`, and detail (backup bundle size, images updated, apt package names, etc.). Single file; rotated host-side by logrotate (copytruncate). | Wazuh agent (tails as `log_format=json` via a single-file localfile; manager rules 100500-100502; the `phase=run` line → #maintenance Discord, green OK or @ on degraded/fail / updated images) | n/a |

### dmz-gw VM

| Log file | What it captures | Currently consumed by | Future consumers |
|----------|------------------|------------------------|------------------|
| `/etc/pihole/pihole-FTL.db` (host bind: `/home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db`) | Pi-hole FTL's SQLite database: one row per resolved query in the `queries` view, with normalized columns for timestamp / qtype / status / domain / client / forward. Authoritative source of "what happened to this query." | Sidecar daemon `pihole-ftl-tail.py` (polls every 10s, filters to Vault VM, emits one JSON line per query to `/var/log/vault-dns/events.log`). See [`wazuh-home/`](./wazuh-home/) | Allowlist-anomaly extension to the sidecar (planned, see [ideas.md](ideas.md) #7) |
| `/var/log/vault-dns/events.log` | Sidecar output: one JSON line per Vault VM DNS query with `srcip / qtype / query / status / status_code / blocked / forward`. | Wazuh agent (tails the file as `log_format=json`; manager auto-decodes with built-in JSON decoder; rules 100250 / 100251 / 100252 / 100253 in [`wazuh-home/dns/manager-rules.xml`](./wazuh-home/dns/manager-rules.xml) fire per event) | n/a |
| `/var/log/squid/access.log` | Every request the Vault VM sends to Squid, allowed or denied. | Wazuh agent (localfile added by the agent installer; built-in squid decoder; denials → #squid, allowed requests → rule 100800) | n/a |

### Wazuh agent (current state)

Every Linux host in the homelab runs a Wazuh agent (all on the same version, all held, see below); OPNsense has no agent and sends syslog instead. The ones that matter for this stack:

| Host | Agent state | What's actually shipping |
|----|-------------|--------------------------|
| Vaultwarden VM | Installed, enrolled, **custom localfiles + sidecar** | `modsec-tail.py` sidecar (dedicated `modsectail` user) flattens BunkerWeb's `modsec_audit.log` (plus the `[ACCESS] denied` lines of `error.log`) to `/var/log/modsec-events/events.log`; agent ships it; manager rules 100300-100305 tier by CRS anomaly score (`band=high` → #modsec Discord). Plus the nightly `main.sh` JSON status log (`/srv/logs/status/*.jsonl`, single-file localfile) → manager rules 100500-100502 → #maintenance Discord. Still stock for `vw-logs/` / `bw-logs/` and FIM (see [ideas.md](ideas.md) #7). |
| dmz-gw (agent `dmzgw-home`) | Installed, enrolled, **custom localfiles + sidecar daemon + installer-auto-discovered localfile** | DNS: `pihole-ftl-tail.py` daemon polls Pi-hole's FTL SQLite DB and emits structured JSON events to `/var/log/vault-dns/events.log`; agent ships those ([`dmz-gw/agent-localfile.xml`](dmz-gw/agent-localfile.xml)); manager rules 100250-100253 produce per-query alerts (resolved L3, Pi-hole-policy block L6, upstream no-answer L4) using the built-in JSON decoder. Squid: the agent installer auto-detected Squid (installed first) and added the `/var/log/squid/access.log` localfile itself; Wazuh's built-in squid decoder handles it, `action=TCP_DENIED` → #squid Discord. Plus its nightly status line ([`dmz-gw/host-maint.localfile.xml`](dmz-gw/host-maint.localfile.xml)) → #maintenance of the dmz-gw category. |
| LAN Pi-hole VM (agent `pihole-home`), `nids-home`, the Proxmox host (`pve-home`), the UniFi controller (`unifi-home`), the edge VPS (`vault-deb13-fsn1`), and `wazuh-home` itself (the manager reads its own file) | Installed, enrolled | Each host's nightly status line (`/var/log/maint-status.jsonl`) → rules 100510-100512 → #maintenance of its Discord category. `nids-home` also ships Suricata's `eve.json` ([`../nids/agent-localfile.xml`](../nids/agent-localfile.xml)). The LAN Pi-hole no longer carries anything of the Vault VM's since the dmz-gw cutover. |
| Every host (Vault VM, dmz-gw, LAN Pi-hole VM, `wazuh-home`, `nids-home`, the Proxmox host, the UniFi controller, the edge VPS) | fail2ban localfile ([`wazuh-home/fail2ban/fail2ban-agent.localfile.xml`](wazuh-home/fail2ban/fail2ban-agent.localfile.xml)) | Each runs an sshd jail on its real SSH port and tails `/var/log/fail2ban.log`; manager `fail2ban-file` decoder + rule 100401 fire on a ban (→ #fail2ban Discord, the Agent field says which host). |
| OPNsense (no agent) | Syslog to `wazuh-home` | `filterlog` over UDP 514 to rsyslog on `wazuh-home`, which keeps only the lines with the Vault VM as source or destination (`/var/log/opnsense/vault-filter.log`) and drops the rest; the manager tails that file, built-in pf decoder + rule 87701, rules 100700-100701 (→ #firewall Discord). Config in [`wazuh-home/opnsense/`](./wazuh-home/opnsense/). |

The Wazuh apt repo (`packages.wazuh.com`) is configured on each VM, but **`wazuh-agent` is held** (`apt-mark hold wazuh-agent`; on `wazuh-home` the same goes for `wazuh-manager`, `wazuh-indexer`, `wazuh-dashboard` and `filebeat`), so the nightly updates never install a new agent by themselves. A remote (WPK) agent upgrade from the manager installs the package with `dpkg` and drops that hold, so every host's nightly script sets it again before `apt-get update` (and logs it). Two reasons: an agent must never be newer than the manager (the manager rejects it), and an unattended agent upgrade once stalled on a config-file prompt and took every agent down at once. Instead, the nightly scripts compare the installed and available versions and each #maintenance report shows **"wazuh-agent → x.y.z"** when a new one is out. All agents run the same version from the same repo, so the Vault VM's notice alone already covers every VM. `packages.wazuh.com` stays on the Vault VM's Squid allowlist (`dmz-gw/squid/vault_domains_allow_proxy.txt`) so the check (and the manual upgrade) works.

**Upgrading Wazuh** when the notice shows up: follow [`wazuh-home/UPGRADE.md`](wazuh-home/UPGRADE.md). In short: Proxmox snapshot of `wazuh-home`, one `apt-get install --allow-change-held-packages` of its four packages (then check the indexer heap is still 3g), then the agents, remotely from the manager (`upgrade-wazuh.sh` does both in one run). The next nightly run of each host sets the agent hold again.

### Discord notifications

One `custom-discord` integrator on the manager posts every notification, one Discord channel per source, grouped by category (General, Vaultwarden, dmz-gw, Pi-Hole, Wazuh, VPS, PVE, NIDS). How the whole chain works, in plain words: [main README § Monitoring and Discord alerts](../README.md#-monitoring-and-discord-alerts). The webhook URLs and the @ mention live in `/var/ossec/integrations/discord-webhooks.json` on the manager (`0640 root:wazuh`, not in the repo; the script only carries placeholders), so re-installing the script never resets them. Decoders, rules, the integrator and the `<integration>` blocks are all in [`wazuh-home/`](./wazuh-home/).

| Channel | You get a message when | @ mention | Source → rules |
|---------|------------------------|-----------|----------------|
| Vaultwarden → #modsecurity-blocks | BunkerWeb's WAF sees a **new** attack: any modsec event, at any score, that's not in `known-attacks.json` yet. Once per attack (same rules muted 6 h); add it to the table and it goes quiet. Known ones (React2Shell, ...) stay in Wazuh only | yes | Vault VM `modsec-tail` sidecar → 100303 |
| Vaultwarden → #modsecurity-blocks | ModSecurity blocked an official **Bitwarden client** (a likely false positive: someone's save / sync / login just failed). Once an hour per source + request | yes | Vault VM `modsec-tail` sidecar → 100305 |
| Vaultwarden → #modsecurity-blocks | A **response** looked like a leak (SQL error, stack trace, ...; CRS outbound score, rule 959100) and was blocked: a real leak, or a false positive breaking a client | yes | Vault VM `modsec-tail` sidecar → 100304 |
| Vaultwarden → #dns-block | the Vault VM tries to resolve a domain that isn't on its Pi-hole allowlist (`blocked-regex`) | yes | dmz-gw's Pi-hole FTL sidecar → 100252 |
| Vaultwarden → #squid-block | Squid refuses an outbound request from the Vault VM (`TCP_DENIED`, domain not allowlisted) | yes | dmz-gw's Squid `access.log` → built-in squid rules |
| Vaultwarden → #firewall | OPNsense blocks traffic from or to the Vault VM (new connection attempts only, once per source → destination:port per 3 min; broadcast / multicast and leftover packets of already-closed connections skipped) | yes | OPNsense syslog → 100700 (from the VM) / 100701 (to the VM) |
| General → #fail2ban | fail2ban bans an IP for SSH brute force on any host (the edge VPS and the Proxmox host included); the Agent field says which | yes | every agent's `fail2ban.log` → 100401 |
| Vaultwarden → #maintenance | every night, the Vault VM maintenance summary: 🟢 OK, 🔵 OK with updated images (old → new version + release notes), 🟠 degraded, 🔴 failed; also lists APT upgrades and a newer held `wazuh-agent` | only on degraded / failed or updated images | Vault VM `main.sh` status log → 100501 / 100502 |
| Pi-Hole → #maintenance | every night, the Pi-hole VM's update run: gravity, Docker images (🔵 when one was updated, each with a link to its release notes), apt, reboot or containers restarted, and any held package with an update (`wazuh-agent`) | only on degraded / failed or updated images | Pi-hole VM `main.sh` → 100511 / 100512 |
| Wazuh → #maintenance | every night, wazuh-home's update run: apt, reboot, and **a newer Wazuh version** for the held manager / indexer / dashboard / filebeat (the cue for `UPGRADE.md`) | only on degraded / failed | wazuh-home `main.sh` → 100511 / 100512 |
| VPS → #maintenance | every night, the edge VPS's update run: apt, reboot | only on degraded / failed | VPS `main.sh` → 100511 / 100512 |
| dmz-gw → #maintenance | every night, dmz-gw's update run: gravity, Podman images (🔵 when one was updated), apt, the Squid checks, reboot or containers restarted | only on degraded / failed or updated images | dmz-gw `main.sh` → 100511 / 100512 |
| NIDS → #maintenance | every night, the Suricata sensor's update run: apt, reboot | only on degraded / failed | nids-home `main.sh` → 100511 / 100512 |
| PVE → #maintenance | every night, the Proxmox host's **check** (no upgrade): which packages wait for a manual upgrade in the GUI, and whether a new kernel needs a reboot | only on degraded / failed | Proxmox `main.sh` → 100511 / 100512 |
| UniFi → #maintenance | every night, the UniFi controller's update run: apt, reboot, controller check, UniFi versions (+ `old → new` after an automatic UniFi update) | on degraded / failed and on a UniFi update | unifi-home `main.sh` → 100511 / 100512 |
| General → #config-files | an upgrade kept a locally edited config file and saved the new default as `.dpkg-dist` (any VM) | yes | every agent's `dpkg.log` → 100601 |
| General → #agents | a Wazuh agent has had no contact with the manager for 15 min (VM down or hung, agent stopped, network cut). The clean stop/start of a normal reboot isn't posted. | yes | built-in rule 504 |

Planned, not built yet:

| Notification | Status |
|--------------|--------|
| **CrowdSec** decisions (an IP banned by a BunkerWeb scenario or a blocklist hit) | Planned. CrowdSec doesn't ship anything to Wazuh in this stack today (it feeds the BunkerWeb bouncer and the VPS firewall bouncer directly), so this needs its own pipeline, not just a Discord formatter. |
| **Maintenance run missing** (no summary in 25 h: VM dead, cron broken) | Not built. `DEADMAN_URL` is the external net for this today; the nightly summary only fires when a run completes. |

Also still ahead, tracked in [ideas.md](ideas.md) #7: shipping the Vault VM's own `bw-logs/` + `vw-logs/`, and FIM.

### Where logs do NOT go

- **`stdout` for the application containers**, Vaultwarden's own log goes to `/srv/vw-logs/vaultwarden.log` (file mode), not container stdout. BW's logs likewise go to `/srv/bw-logs/`. Container stdout is bounded at 30 MB per container (`json-file` driver, 10m × 3 files) and only carries startup messages and unhandled errors. Don't `podman logs` for application-level events, read the files.
- **Off-box, in real time, for the Vaultwarden VM's raw `vw-logs/` + `bw-logs/`**, not yet shipped to Wazuh (see [ideas.md](ideas.md) #7). The Vault VM agent **does** now ship the flattened ModSecurity events (`/var/log/modsec-events/events.log`) and `/var/log/fail2ban.log`, but the raw `vaultwarden.log` / `access.log` / `error.log` are still only pulled to TrueNAS nightly, not streamed live.

### Consumer summary

- **CrowdSec**, tails `vaultwarden.log` + `access.log` + `error.log` + `modsec_audit.log` in real time, parses them, applies bouncer decisions back at BunkerWeb. The parser/scenario/whitelist files in `crowdsec/` are the contract between log format and detection rules.
- **TrueNAS**, pulls the encrypted backup bundle + the four `/srv/logs/{main,backup,docker,system}/` phase logs via scp using the `fetcher` user (see [Off-site replication](#off-site-replication-truenas-via-cron)).
- **Wazuh**, eight live pipelines into `wazuh-home`, each with per-channel Discord via the `custom-discord` integrator: DNS (dmz-gw's Pi-hole FTL sidecar → rules 100250-100253), ModSecurity (Vault VM `modsec-tail` sidecar → 100300-100305 + bw_deny 100320-100321, `band=high` pings), Squid (dmz-gw's access.log → built-in squid decoder, `TCP_DENIED` pings), fail2ban (every host → custom `fail2ban-file` decoder + 100401), maintenance (Vault VM `main.sh` JSON status log → 100500-100502, nightly #maintenance report), host maintenance (the `main.sh` status line of the LAN Pi-hole VM, dmz-gw, wazuh-home, nids-home, the Proxmox host and the VPS → 100510-100512, #maintenance of each host's Discord category), dpkg config files (every host's `dpkg.log` → custom `dpkg-conffile` decoder + 100601, #config-files), and OPNsense firewall blocks from / to the Vault VM (syslog → rsyslog keeps only the Vault VM's lines → built-in pf decoder + 100700-100701, #firewall). The Vault VM's own raw `vw-logs/` + `bw-logs/` are still not shipped (see [ideas.md](ideas.md) #7).
- **Operator**, `tail -f` for live debugging; log files are the source of truth for everything except the BW internal scheduler/UI/Redis logs (those are debug-only).

---

## 🔁 Log Rotation

Vaultwarden, the modsec-tail sidecar's output, and the FTL-DB sidecar's output all append indefinitely and don't rotate themselves. BunkerWeb is the exception: it rotates its own logs from inside the container (see below), so there's deliberately no host config for `/srv/bw-logs`. Three host-side configs cover the rest across two VMs (two on the Vault VM, one on dmz-gw). They live in `/etc/logrotate.d/<name>` and are NOT checked into this repo (created by hand from the snippets below). Pi-hole's own `pihole.log` is rotated by Pi-hole's bundled logrotate setup, no extra config needed for that. On `wazuh-home`, the OPNsense firewall lines (`/var/log/opnsense/vault-filter.log`) rotate with `/etc/logrotate.d/opnsense`, which is in the repo at [`wazuh-home/opnsense/logrotate-opnsense`](./wazuh-home/opnsense/logrotate-opnsense) (rsyslog reopens the file itself, so no `copytruncate` there).

`copytruncate` is **load-bearing** in every config below: the standard logrotate mode (rename + create new file) changes the file's inode, and CrowdSec tails by file descriptor, it would keep reading the renamed (eventually compressed-and-deleted) file forever and miss new entries. `copytruncate` keeps the same inode and truncates in place, so its open fd keeps seeing fresh writes uninterrupted.

### Vaultwarden VM

#### `/etc/logrotate.d/vaultwarden`

Repo copy as deployed: [`host-config/logrotate-vaultwarden`](host-config/logrotate-vaultwarden).

```
/srv/vw-logs/vaultwarden.log {
    daily
    rotate 3
    compress
    missingok
    notifempty
    copytruncate
}
```

#### BunkerWeb logs (`/srv/bw-logs`): rotated by BunkerWeb itself, NO host config

The BunkerWeb image ships its own `/etc/logrotate.d/bunkerweb`. There's no crond running in the container: the all-in-one entrypoint starts a loop instead, `while :; do logrotate -s /var/tmp/bunkerweb/logrotate.status /etc/logrotate.d/bunkerweb; sleep 3600; done`, so it checks every hour and `daily` fires on the first check after midnight (about 00:36 here, since the container is recreated at ~05:36 every morning). Its state file sits in `/var/tmp` inside the container and starts fresh at every recreate; that's harmless, rotations are still observed once a night. `/var/log/bunkerweb` inside the container is the `/srv/bw-logs` bind mount, so it rotates exactly these files. As of 2026-11 the config reads:

```
/var/log/bunkerweb/*.log
{
    su nginx nginx
    daily
    maxsize 100M
    rotate 14
    copytruncate
    compress
    delaycompress
    missingok
    notifempty
    create 0640 nginx nginx
}
```

So: 14 days, `copytruncate` (what CrowdSec and the modsec-tail sidecar need), yesterday's file stays plain as `.1`, older ones are `.2.gz`..`.14.gz`, and a log over 100 MB rotates early.

**Don't add a host `/etc/logrotate.d/bunkerweb` on top.** There used to be one (daily, `rotate 7`, `compress`), and two rotators on the same files fight: every night the container rotated at ~00:36 and left a plain `.1` (`delaycompress`), the host's logrotate timer came along a minute later, found that `.1` in its way, renamed it to `<log>.1-<date>.backup` and moved on, and logrotate never deletes `.backup` files. Seven weeks of that left ~115 of them in `/srv/bw-logs` and holes in the `.N.gz` numbering. The host config was retired on 2026-11-18. After a BunkerWeb image update, `podman exec bunkerweb cat /etc/logrotate.d/bunkerweb` shows whether the vendor config changed.

The `letsencrypt/` subdir under `/srv/bw-logs/` is rotated internally by BunkerWeb's bundled certbot. Leave it alone.

#### `/etc/logrotate.d/modsec-events`

Bounds the `modsec-tail.py` sidecar's output log (the flattened ModSecurity events the Wazuh agent ships). Repo copy as deployed: [`host-config/logrotate-modsec-events`](host-config/logrotate-modsec-events). `copytruncate` so both the sidecar's append handle and the Wazuh agent's read handle stay valid across rotation.

```
/var/log/modsec-events/events.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
```

### dmz-gw VM

#### `/etc/logrotate.d/vault-dns`

Bounds the FTL-DB sidecar's output log. Repo copy: [`dmz-gw/logrotate-vault-dns`](dmz-gw/logrotate-vault-dns) (the same block plus a one-line header). It moved with the sidecar from the LAN Pi-hole VM, whose copy was removed at the Vault VM's cutover. Install logrotate first if it isn't there (`sudo apt install logrotate`), then `sudo nano /etc/logrotate.d/vault-dns` and paste:

```
/var/log/vault-dns/events.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    create 0640 root root
}
```

`delaycompress` keeps yesterday's rotated file uncompressed so a quick `grep` works without `zgrep`. `notifempty` skips rotation when the sidecar hasn't emitted anything (e.g. Vault VM idle for a day). `create 0640 root root` is mostly redundant with `copytruncate` but pins the perms explicitly. Verify with `sudo logrotate -d /etc/logrotate.d/vault-dns` (dry-run); the daily run is invoked automatically by Debian's `/etc/cron.daily/logrotate` or systemd's `logrotate.timer`.


### Maintenance script logs (Vaultwarden VM)

The human-readable maintenance logs at `/srv/logs/{main,backup,docker,system}/` are NOT rotated by logrotate, each phase script handles its own 30-day retention via `find -mtime +30 -delete` at the end of the run.

The machine-readable JSON status log is the exception: it's a **single file** (`/srv/logs/status/vault-maint-status.jsonl`) the Wazuh agent tails continuously, so it needs `copytruncate` rotation (same reason as `vault-dns` / `bunkerweb` above, keep the agent's open fd valid). Host-side `/etc/logrotate.d/vault-maint-status` (repo copy as deployed: [`host-config/logrotate-vault-maint-status`](host-config/logrotate-vault-maint-status)):

```
/srv/logs/status/vault-maint-status.jsonl {
    monthly
    rotate 12
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
```

It's a single file (not dated-per-day) on purpose: that keeps the agent's tail position persistent across the nightly reboot. A dated, new-each-day file isn't picked up by the agent before the run reboots, so the nightly line never ships (which is exactly what happened the first cron night). Volume is tiny (~one run/day), so `monthly` / `rotate 12` is plenty.

---

## 🐳 Container Startup and Podman User Configuration

Containers are started by the dedicated Podman user (`poduser`) instead of root to prevent environment variable exposure during startup.

### **Container Launch Configuration**

* Containers are launched at boot using the `poduser` crontab with:
  ```bash
  @reboot /bin/bash -lc '/home/poduser/vault/start-containers.sh'
  ```
* The `start-containers.sh` script performs system checks before starting `podman-compose`:
  - waits for a default network route to be present
  - waits until `/etc/resolv.conf` contains at least one `nameserver`
  - optionally waits for DNS resolution (e.g., `cloudflare.com`) to succeed
  After these checks, it runs `podman-compose up -d --force-recreate` from `/home/poduser/vault/`.
* These checks ensure the containers start safely by verifying network and DNS availability before bringing the stack up.

### **Global Podman Compose Aliases**

To simplify container management while keeping output suppressed globally (the compose file lists every env var on startup, including secrets), two helper functions are defined system-wide. Drop them into `/etc/profile.d/podman_compose_aliases.sh` (repo copy: [`host-config/podman_compose_aliases.sh`](host-config/podman_compose_aliases.sh), the same file on dmz-gw):

```bash
pcup() {
    podman-compose up -d >/dev/null 2>&1
}

pcdown() {
    podman-compose down >/dev/null 2>&1
}
```

Sourcing this system-wide means any user managing Podman containers can call `pcup` / `pcdown` without exposing sensitive output.

---

## 🔒 Security Features

* Running containers with **a dedicated Podman user** (not root)
* **No docker daemon installed**, podman-compose (under `poduser`) handles all compose parsing and lifecycle
* All certificate issuance + renewal happens **inside the BunkerWeb container** (no host-level Certbot exposure)
* Strong separation between privileged and unprivileged operations
* **Resource limits** on every container (memory + CPU caps via `deploy.resources.limits`)
* **Capability dropping**: every container starts with `cap_drop: ALL` and explicitly adds back only what it needs (typically `NET_BIND_SERVICE`, `CHOWN`, `DAC_OVERRIDE`, `SETGID`, `SETUID` for nginx; just `DAC_OVERRIDE` + `SETGID` + `SETUID` for CrowdSec)
* **`security_opt: no-new-privileges`** on every container, child processes can never gain privileges via setuid binaries
* **Read-only rootfs** on `vaultwarden` (and on `cloudflared` when running the `cf-tunnel` reference flavor). BunkerWeb and CrowdSec need writable rootfs for their internal ops; named volumes still isolate writable state
* **Backup signing** via [minisign](https://jedisct1.github.io/minisign/), every backup bundle is cryptographically signed; restore-time verification detects tampering at the storage layer

---

## 🛡️ Host hardening (Lynis, work in progress)

Periodically auditing the VM with [Lynis](https://cisofy.com/lynis/) and tracking the hardening index over time. Lynis catches OS-layer drift the container-level hardening doesn't touch: kernel sysctls, PAM, SSH config, package integrity, filesystem perms, etc. Run with `sudo lynis audit system` (`apt install lynis` from Debian's repo).

**Current baseline: 76 / 100** on this single-purpose Debian 13 VM running rootless Podman + BunkerWeb + CrowdSec + Vaultwarden.

### Base hardening pass (done)

* `/etc/sudoers.d` permissions tightened to mode 750
* Docker daemon removed entirely (was leftover from earlier debugging; on Debian 13's podman 5.x, `podman-compose config --services` produces clean output so docker is no longer needed for compose parsing)
* SSH already hardened in `sshd_config`: `AllowUsers` restriction, tightened `MaxAuthTries`, `ClientAliveInterval` / `ClientAliveCountMax` for stale-session timeout, `LoginGraceTime`, `PermitRootLogin`, `X11Forwarding off`, `PrintLastLog yes` (Lynis SSH-7408), etc. Everything lives in the one main file; the `Include` of `sshd_config.d/` stays commented on purpose. Full reference copy in [REBUILD.md](REBUILD.md) (port left as a placeholder); the file exactly as deployed: [`host-hardening/sshd_config-vault`](host-hardening/sshd_config-vault). Every SSH key in this setup is ED25519: admin logins and the TrueNAS fetch keys alike.
* SSH, CIS items from the Wazuh SCA scan (2026-11-19): `UsePAM yes` (was `no`: PAM's session modules, so `libpam-tmpdir` and the logind session, now apply to SSH logins; adds no login method since password and keyboard-interactive auth stay off), `DisableForwarding yes`, `MACs` limited to SHA-2, `MaxStartups 10:30:60`. Backup of the pre-change file at `/root/sshd_config.bak`. The edge VPS got the same SSH lines, sudo files and `/dev/shm` line the same day, by hand (no Wazuh agent there), see [`vps/README.md` § SSH hardening](vps/README.md#ssh-hardening).
* SSH, post-quantum (2026-12-10): key exchange limited to ML-KEM / sntrup761, a P-384 host key as the only one offered, ECDSA P-521 login keys only (admin and fetcher), same as every host: see the root README, *SSH on every host*.
* sudo, same scan: `/etc/sudoers.d/50-hardening` ([`host-hardening/sudoers-hardening`](host-hardening/sudoers-hardening), mode 0440) gives sudo its own log, `/var/log/sudo.log` (who, terminal, directory, target user, exact command, failed attempts too), and cuts the password cache to 5 minutes per terminal (default 15). Rotated monthly, 12 kept, by `/etc/logrotate.d/sudo-log` ([`host-hardening/logrotate-sudo-log`](host-hardening/logrotate-sudo-log)). Never edit sudoers.d in place: write to `/tmp`, `sudo visudo -cf` it, then `sudo install -m 0440` it, since a syntax error there breaks sudo for everyone.
* `/dev/shm` mounted `noexec` (plus the existing `nosuid,nodev`) via an `/etc/fstab` line, `tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0`. Shared memory is world-writable and a common place for malware to drop and run a binary; now nothing there can be executed. Containers have their own `/dev/shm`. Check: `findmnt -kn /dev/shm` shows `noexec`.
* Left alone from that scan on purpose: `su` restriction, `ENCRYPT_METHOD` in `login.defs` and `nullok` removal. Each means editing a package-owned file, and `system-update.sh` holds back packages whose config files were edited, so it would quietly stop `util-linux` / `login` / PAM updates. Debian already hashes with yescrypt, no account has an empty password, and `su` isn't used (sudo is). Also accepted: separate partitions, bootloader password, chrony (timesyncd passes), journal-remote and AIDE (Wazuh ships logs and does FIM), password aging (SSH is key-only). Host firewall and auditd are possible later projects.
* **fail2ban** for SSH bruteforce protection (`/etc/fail2ban/jail.local`, repo copy [`host-hardening/jail-vault.local`](host-hardening/jail-vault.local), enables the `sshd` jail with `maxretry=3 / findtime=10m / bantime=1h`, reading `/var/log/auth.log`). Belt-and-suspenders on top of the key-only auth + `AllowUsers` posture above. Requires `rsyslog` to populate `/var/log/auth.log` (Debian 13 is journald-only by default; `sudo apt install rsyslog -y` ships the package config that splits authpriv events into that file). The same fail2ban + rsyslog setup runs on the edge VPS; see [`vps/README.md` § "fail2ban for SSH"](vps/README.md). Separate from CrowdSec, which handles application-layer scenarios (Vaultwarden bruteforce, community blocklists, etc.) at BunkerWeb + the VPS firewall bouncer.
* `libpam-tmpdir` for per-session `$TMPDIR` isolation (mitigates `/tmp` symlink and info-leak attacks)
* **Kernel modules blocked from loading**, one `/etc/modprobe.d/` file per vulnerability, each line `install <module> /bin/false`. An unprivileged process can otherwise get a module auto-loaded just by opening the matching socket type, which is how these local-root bugs get reached. Nothing on this VM uses any of them. Same set on the edge VPS ([`vps/README.md`](vps/README.md) § Kernel modules blocked) and on dmz-gw. Repo copies of all five files: [`host-hardening/`](host-hardening/) (`disable-algif.conf`, `dirtyfrag.conf`, `pintheft.conf`, `disable-sctp.conf`, `attack-surface.conf`).

  | File | Blocks | Added | Why |
  |---|---|---|---|
  | `disable-algif.conf` | `algif_aead` | 2026-04-30 | **Copy Fail**, CVE-2026-31431 (disclosed 2026-04-29): bug in the AF_ALG AEAD userspace-crypto socket lets any local user write to any file they can read, so root, and a container escape. CERT-EU / Ubuntu's interim mitigation was exactly this line |
  | `dirtyfrag.conf` | `esp4`, `esp6`, `rxrpc` | 2026-05-09 | **Dirty Frag**, CVE-2026-43284 (IPsec ESP) + CVE-2026-43500 (RxRPC), disclosed 2026-05-07 with a public PoC: Copy Fail's successor, page-cache writes to root on every major distro, and it works even with `algif_aead` blocked. ESP is IPsec (not used, WireGuard doesn't need it), RxRPC is AFS (not used) |
  | `pintheft.conf` | `rds`, `rds_tcp`, `rds_rdma` | 2026-05-21 | **PinTheft**, CVE-2026-43494 (public PoC 2026-05-21): double page release in RDS (Reliable Datagram Sockets) zerocopy send, chained with io_uring into a page-cache write of a SUID-root binary |
  | `disable-sctp.conf` | `sctp` | 2026-11-18 | **nginx2root** (CVE-2026-123007 et al.): its root step is an SCTP kernel bug (no CVE yet), turning an nginx worker RCE into host root, including out of a container |
  | `attack-surface.conf` | ~70 modules: rare network protocols (dccp, tipc, can, ax25, l2tp, ...), tunnel devices (ipip, sit, gre, vxlan, ...), filesystems nothing here mounts (cramfs, hfs, udf, squashfs, ...), hardware a VM doesn't have (usb-storage, firewire, thunderbolt, floppy) | 2026-11-19 | Ahead of time instead of after the next disclosure: all four bugs above lived in code like this. Checked against `lsmod` first, nothing in use is in it. Repo copy with the full list and what's deliberately left alone: [`host-hardening/attack-surface.conf`](host-hardening/attack-surface.conf) |

  Each of the four per-vulnerability files says the same in its header comment: the bug and CVE, what the module is, when it was added on each machine, and the `debsecan` line to check the kernel fix.

  All four per-vulnerability files were interim mitigations until patched kernels shipped. They stay anyway: nothing here uses those modules, so the block costs nothing and keeps the next bug in the same code unreachable too. Whether the installed kernel has the actual fixes: `sudo debsecan --suite trixie | grep -E "CVE-2026-(31431|43284|43500|43494)"` (no output = fixed or not affected).

  Only works because Debian builds these as modules, not into the kernel (`grep CONFIG_IP_SCTP= /boot/config-$(uname -r)` shows `=m`; `=y` would make the file useless). A block doesn't unload a module that's already loaded: when adding one, check `lsmod | grep -w <module>` and `rmmod` it (or reboot). **After every change in `/etc/modprobe.d/`, run `sudo update-initramfs -u`**: the initramfs carries its own copy of that directory, and modules loaded in early boot (e.g. `floppy`) ignore a block it doesn't have yet. Found 2026-11-19: `floppy` was still loaded after a reboot until the initramfs was rebuilt. Check with `lsinitramfs /boot/initrd.img-$(uname -r) | grep modprobe.d/`. Check the effective set with `sudo modprobe -c | grep -E "^install \S+ /bin/false"`. The two other files in there, `fbdev-blacklist.conf` and `intel-microcode-blacklist.conf`, come with packages; leave them alone. If something stops working after a reboot, `sudo journalctl -b | grep -i modprobe` names the module that got refused.
* **io_uring disabled**: `/etc/sysctl.d/90-attack-surface.conf` with `kernel.io_uring_disabled = 2` (2026-11-19, repo copy [`host-hardening/sysctl-vault.conf`](host-hardening/sysctl-vault.conf)). Long run of kernel local-root bugs, PinTheft used it, nothing here needs it. Unprivileged user namespaces deliberately stay on (`kernel.unprivileged_userns_clone = 1`): rootless podman runs on them. Check: `cat /proc/sys/kernel/io_uring_disabled` shows `2`.
* `apt-listbugs` installed to warn on critical/grave bugs in packages before each apt install
* `debsums` installed (the tool only; run on demand with `sudo debsums -c` to verify installed package files against their recorded checksums). The weekly automated run + matching ignore file are pending, see the next-pass list and the dedicated note below.
* `debsecan` installed (the tool only; run on demand with `sudo debsecan --suite trixie --format report --only-fixed` to cross-check installed packages against the authoritative [Debian Security Tracker](https://security-tracker.debian.org)). Sibling of `debsums`: `debsums` verifies file integrity, `debsecan` verifies vulnerability status. Drop the `--only-fixed` flag to also see CVEs without a Debian fix available yet ("waiting on upstream"). Required because Wazuh's vulnerability-detection module compares **upstream version strings** and doesn't know about Debian's backported security patches, so it reports heavy false positives on packages where Debian has already backported the fix into a version that still carries the upstream version label (e.g. krb5 1.21.3 flagged as vulnerable while Debian's `1.21.3-5+deb13u*` already includes the patch). `debsecan` is the real source of truth; treat any three-digit Wazuh CVE count as noise-dominated and re-check with `debsecan --only-fixed` to get the actually-actionable list. Requires `security-tracker.debian.org` in the Squid + Pi-hole allowlists (already present).

### Next pass (pending)

* Sysctl hardening (`kptr_restrict`, `bpf_jit_harden`, `rp_filter`, `log_martians`, `accept_redirects`, etc.) via `/etc/sysctl.d/99-hardening.conf` (KRNL-6000)
* Default umask `027` in `/etc/login.defs` (AUTH-9328)
* Legal banners on `/etc/issue` and `/etc/issue.net` (BANN-7126, BANN-7130)
* Weekly `debsums` cron via `/etc/default/debsums` (`CRON_CHECK=weekly`), plus an `/etc/debsums-ignore` file to filter wazuh-agent's installer-staging noise so the weekly run surfaces only genuine anomalies (see note below for the filter contents)

### Deliberate skips

A handful of Lynis suggestions are intentionally not acted on:

* **Single nameserver** (NETW-2705): dmz-gw's Pi-hole is the trusted DNS chokepoint (DoH-encrypted upstream + queries logged into Wazuh); adding a fallback resolver would route around both, making it pointless.
* **Separate /home, /var partitions** (FILE-6310): overkill for a single-purpose 30 GB VM.
* **GRUB password** (BOOT-5122): low value when only the Proxmox console can boot the VM.
* **Remote logging** (LOGG-2154) and **malware scanner** (HRDN-7230): the Wazuh agent + syscheck cover both layers.
* **auditd / sysstat / process accounting** (ACCT-9622-9628): heavy maintenance burden for marginal value beyond what Wazuh already provides.
* **Locked accounts** (AUTH-9284): the one locked human-style account on this VM is `poduser`, intentionally locked since it's a service account that should never log in interactively (only `sudo su - poduser` from root). All other "locked" accounts in `/etc/shadow` are stock Debian system accounts (`systemd-network`, `dhcpcd`, `messagebus`, `sshd`, etc.) which is normal.
* **Password aging / hashing rounds** (AUTH-9286 / AUTH-9230): bureaucratic for a single-admin VM.

### Note on `debsums` noise from the Wazuh agent

When `debsums` checks installed packages, it flags ~150 "missing" files under `/var/ossec/packages_files/`. These aren't real anomalies. The wazuh-agent `.deb` package ships installer-staging files (templates for every distro Wazuh supports, CIS benchmark YAMLs, init scripts, etc.) that the installer uses during the agent setup and then cleans up because they're irrelevant once the agent is running on this specific distro. The package's recorded file list still references them, so `debsums` reports them as missing.

When the weekly `debsums` cron lands (in the pending list above), it'll be paired with an `/etc/debsums-ignore` file (one path per line, glob patterns OK) to suppress that noise so each run surfaces only genuine package-integrity issues. Planned contents:

```
/var/ossec/packages_files/*
/etc/init.d/wazuh-agent
/etc/systemd/system/wazuh-agent.service
```

Not yet created on this VM; tracked alongside the cron-scheduling task above.

---

## 🔐 Additional Security Layers

### **Security Headers**

The BunkerWeb proxy implements comprehensive HTTP security headers, achieving an **A+ rating** on [securityheaders.com](https://securityheaders.com).

#### **Why two custom config files instead of just env vars in the compose**

BunkerWeb ships its own headers plugin configurable via env vars (`CUSTOM_HEADER`, `STRICT_TRANSPORT_SECURITY`, `CONTENT_SECURITY_POLICY`, etc.). It would be tempting to just set those in the compose `environment:` block and call it done. We **deliberately don't**, for three reasons:

1. **Plugin-layer drift between BunkerWeb versions.** The env-var → emitted-header pipeline is BW's own logic: which headers get set, how they merge with upstream values, what defaults apply when an env is absent, what priority a setting has when a path-specific rule conflicts with a global one. Those internals shift between BW releases, env names get renamed, defaults change, the order of precedence between BW's plugin and upstream-supplied headers gets reworked. For a stack chasing an A+ headers grade, **silently losing a header on a BW image bump because a plugin default flipped** is a real outage risk that's invisible until someone re-runs `securityheaders.com`.
   - We use nginx's `more_set_headers` directive (from the `headers-more` module bundled with BW's nginx) instead. That's a stable nginx primitive, its behavior depends on nginx, not on BW's plugin layer. BW can rev across major versions and our header emission stays bit-identical.
2. **Vaultwarden owns CSP and X-Frame-Options per-endpoint.** Vaultwarden sets a different `Content-Security-Policy` on `/2fa-connector.html` (the Duo iframe) than on the rest of the app, and emits its own `X-Frame-Options` accordingly. If BW's plugin overwrites those with a single global value from an env var, **Duo 2FA breaks**. The right fix is to capture Vaultwarden's per-endpoint values from the upstream response and re-emit them downstream, which is what the http-scope `map` does. This isn't easily expressible as a compose env var; it requires nginx config.
3. **Two files because they operate at two different nginx scopes.** nginx requires `map` directives to live in the `http` block (top-level config), while the actual `more_set_headers` emission has to live in a `server` (or `location`) block. Splitting them isn't an aesthetic choice, it's the language structure:
    - **`http/headers-upstream-passthrough.conf`** declares two http-scope variables: `$bw_csp_out` and `$bw_xfo_out`. Each is a `map` that captures the upstream response's `Content-Security-Policy` / `X-Frame-Options` if Vaultwarden set one, falling back to a safe default otherwise.
    - **`server-http/headers-passthrough-apply.conf`** is the server-scope file that actually calls `more_set_headers ...` for every header in the table below. It references `$bw_csp_out` / `$bw_xfo_out` for the two pass-through headers, and hardcodes literal values for the rest (HSTS, Referrer-Policy, Permissions-Policy, etc.).

#### **What `REMOVE_HEADERS` env var stays for**

The `REMOVE_HEADERS: Server Via X-Powered-By X-AspNet-Version X-AspNetMvc-Version` line in compose is **not** an inconsistency with the above. It's a different mechanism, **suppression**, not injection. Stripping a header is a one-shot operation with no nuance about when/how/which value, so the version-drift concern doesn't apply. BW's plugin handles suppression cleanly across versions; reinventing that in nginx config would be busywork without a payoff.

#### **The closed loop: smoke-test on every BW image bump**

The two custom configs are only useful if we actually catch the moment they stop matching reality. Every time the BW image is bumped (manually, or via the `docker-update.sh` cycle that pulls latest tags), run:

```bash
curl -sI https://vault.example.com/
```

and diff the response headers against the table below. Any unexpected drop, addition, or value change → investigate before considering the upgrade clean. This is the only thing standing between "we own header emission" and "we own header emission **on paper**."

#### **Implemented Headers**

| Header | Value | Source | Purpose |
|--------|-------|--------|---------|
| **`Strict-Transport-Security`** | `max-age=31536000; includeSubDomains; preload` (HTTPS responses only) | BW custom config | Enforces HTTPS for 1 year, including all subdomains. Domain is [HSTS preloaded](https://hstspreload.org/) in browsers. Sent only over HTTPS via the `$bw_hsts` map on `$scheme` (browsers ignore it over HTTP, and hstspreload.org warns about it on the port-80 redirect). |
| **`Content-Security-Policy`** | Passes through Vaultwarden's per-endpoint CSP via the http-scope `$bw_csp_out` map | Vaultwarden upstream → BW passthrough | Vaultwarden sets a comprehensive CSP that varies per endpoint (e.g., the Duo iframe on `/2fa-connector.html` needs different rules). The map captures the upstream value and re-emits it. |
| **`X-Frame-Options`** | Passes through Vaultwarden's value via `$bw_xfo_out` map | Vaultwarden upstream → BW passthrough | Same passthrough mechanism as CSP. |
| **`X-Content-Type-Options`** | `nosniff` | BW custom config | Prevents MIME type sniffing. |
| **`Referrer-Policy`** | `same-origin` | BW custom config | Limits referrer info to same-origin requests. |
| **`Permissions-Policy`** | `accelerometer=(), ambient-light-sensor=(), autoplay=(), battery=(), camera=(), display-capture=(), document-domain=(), encrypted-media=(), execution-while-not-rendered=(), execution-while-out-of-viewport=(), fullscreen=(), geolocation=(), gyroscope=(), interest-cohort=(), magnetometer=(), microphone=(), midi=(), payment=(), picture-in-picture=(), screen-wake-lock=(), sync-xhr=(), usb=(), web-share=(), xr-spatial-tracking=()` | BW custom config | Disables 24 browser features unnecessary for a password manager. Notable: blocks FLoC tracking, sensor APIs, media capture, geolocation. Clipboard and WebAuthn remain enabled. |
| **`Cross-Origin-Opener-Policy`** | `same-origin` | BW custom config | Isolates the browsing context. Protects against Spectre-like attacks and cross-origin information leaks. |

Per-path overrides for `/robots.txt`, `/.well-known/security.txt`, and `/security.txt` (the latter redirects to the canonical path) are applied in `bunkerweb/custom-configs/server-http/security-txt-lang.conf`, which re-emits strict values inside `location` blocks. This hand-written config is deliberate, not a pending migration: BunkerWeb 1.6 ships `robotstxt` and `securitytxt` plugins that could generate both files from env vars (and `securitytxt` would auto-fill the RFC 9116 `Expires` field), but a plugin owns the entire response for its path, so the per-path security headers re-applied in those `location` blocks would be lost. Keeping per-path header control is why the manual config stays.

#### **Removed Headers**

| Header | Removed by | Purpose |
|--------|------------|---------|
| **`Server`** | `REMOVE_HEADERS` env var | Removes server identification to prevent fingerprinting. |
| **`Via`** | `REMOVE_HEADERS` env var | Removes proxy hop information. |
| **`X-Powered-By`** / **`X-AspNet-Version`** / **`X-AspNetMvc-Version`** | `REMOVE_HEADERS` env var | Removes framework identification headers (defense-in-depth even if Vaultwarden never emits them). |

#### **Why These Matter for Vaultwarden**

Password managers are high-value targets. These headers provide defense-in-depth:

- **HSTS + Preload**: Ensures connections are always encrypted, even before the first request
- **CSP + X-Frame-Options**: Prevents UI redressing attacks that could trick users into revealing passwords
- **Permissions-Policy**: Blocks unnecessary browser APIs that could be exploited (camera, microphone, sensors)
- **COOP + Referrer-Policy**: Prevents cross-origin data leaks, including sensitive vault URLs
- **Server/Via removal**: Reduces information disclosure for potential attackers

---

### **Cloudflare**

> **Status today**: Cloudflare is used as **DNS only (grey cloud, NOT proxied)**. The A and AAAA records for the public hostname point directly at the edge VPS's IPs (see [`vps/README.md`](vps/README.md)); Cloudflare's edge does not see HTTPS traffic. The Cloudflare API token is also used by BunkerWeb for **DNS-01 ACME challenges** (LE cert issuance / renewal via the Cloudflare DNS API). Everything else CF-side is configured to be a no-op since the orange-cloud is off.
>
> Two sub-lists below: the first is what's actually active today; the second is reference-only configuration that was in use when the deployment ran the `cf-tunnel` flavor (Cloudflare as the active edge). Kept in the doc so anyone replicating that flavor has the full edge-side checklist.

#### Active today (DNS-side, works regardless of proxy mode)

* **DNS CAA records enforced** to restrict certificate issuance to only trusted Certificate Authorities, preventing unauthorized SSL/TLS certificates for the domain
* **HSTS Preload enabled**: submitted the domain to [hstspreload.org](https://hstspreload.org/) so browsers enforce HSTS-by-default on first visit. The HSTS response header itself is now set by **BunkerWeb at home** (see `bunkerweb/custom-configs/server-http/headers-passthrough-apply.conf`); Cloudflare doesn't add it any more since it's grey-cloud. Preload also requires the bare apex to serve HTTPS, which BunkerWeb handles as a second service (see [Apex domain](#apex-domain-hsts-preload))
* **DNSSEC enabled**: the domain uses DNSSEC (Domain Name System Security Extensions) to cryptographically sign DNS records, protecting against DNS spoofing and ensuring the authenticity of DNS responses
* **Certificate Transparency Monitoring** at Cloudflare to receive alerts on new certificate issuance for the zone (works regardless of proxy mode)
* **Cloudflare API token (DNS-01 ACME)**: scoped token with `Zone:Read` + `DNS:Edit` permissions on the zone, consumed by BunkerWeb for Let's Encrypt cert issuance/renewal via DNS-01

#### Reference only (was active when running the `cf-tunnel` flavor; not in use today)

These are CF dashboard settings that only have an effect when Cloudflare is the active edge (orange cloud / Cloudflare Tunnel). Documented here so the [`docker-compose.cf-tunnel.yml`](#-three-compose-flavors) reference flavor in the repo has a complete edge-side companion. Skip this whole sub-list unless you're running cf-tunnel:

* TLS **1.3 enforced** as the minimum version (CF edge setting; today BunkerWeb at home enforces the same, `SSL_PROTOCOLS: TLSv1.3`)
* **Automatic HTTP → HTTPS redirection** (CF edge; today the redirect is served by BunkerWeb at home, see the `public-dns01` flavor's port-80 mapping)
* **HSTS at CF edge** (max-age 12 months, include subdomains, preload). Today HSTS is set by BunkerWeb instead (same effective header reaching the browser)
* **Full (strict) SSL/TLS** for CF-to-origin connection ([Cloudflare docs](https://developers.cloudflare.com/ssl/origin-configuration/ssl-modes/full-strict/)). Irrelevant when CF is grey-cloud since CF doesn't make an origin connection
* **Opportunistic Encryption disabled** to avoid unintended HTTP requests via the CF edge
* **Geo-blocking** for specific countries at CF (but `robots.txt` remained globally accessible). Today the country blacklist is enforced by BunkerWeb at home (`BLACKLIST_COUNTRY` env var), which works on the real client IP via PROXY protocol
* **RUM script disabled** to prevent Cloudflare analytics injection ([Cloudflare docs](https://developers.cloudflare.com/speed/speed-test/rum-beacon/)). N/A when CF isn't injecting anything (grey cloud)
* **Zero-trust admin access via Cloudflare Access** on `/admin/*`: required GitHub-account auth before any request reached BunkerWeb. Only relevant when CF was the edge. Today, when running cf-tunnel was on the table, this gated the admin panel; on the current VPS topology there's no equivalent because the request never traverses CF
* **Cloudflare Tunnel (`cloudflared`)** carrying all inbound traffic to BunkerWeb with no host ports opened on the VM. The defining feature of the cf-tunnel flavor

---

### **Vaultwarden Configuration**

The compose file enforces a tight access policy and a hardened icon-fetch path:

#### **Access policy**

| Variable | Value | Purpose |
|----------|-------|---------|
| `SIGNUPS_ALLOWED` | `false` | Prevents unauthorized account creation. |
| `INVITATIONS_ALLOWED` | `false` | Disables user-to-user invites. |
| `SENDS_ALLOWED` | `false` | Disables the file/note-sharing feature. Reduces attack surface; not needed in this setup. |
| `PASSWORD_HINTS_ALLOWED` | `false` | Disables the "forgot master password hint" flow. The hint itself leaks information about master-password patterns to anyone who knows the email. |
| `EMERGENCY_ACCESS_ALLOWED` | `false` | Disables the "emergency access contacts" feature. The delayed-takeover flow is an attack path if a contact account is ever compromised or configured by mistake. |
| `REQUIRE_DEVICE_EMAIL` | `true` | First login from a new device fingerprint sends an *informational* email (not a code-entry verification, that's `_enable_email_2fa`, opt-in per-user). With this `true`, the login *fails* if SMTP delivery fails, useful as an alarm + hard gate against silent unknown-device logins. Existing devices keep working regardless. |

#### **Icon fetching**

The previous setup disabled icon download entirely. The new setup uses Bitwarden's central icon CDN as a middle ground:

| Variable | Value | Purpose |
|----------|-------|---------|
| `ICON_SERVICE` | `bitwarden` | Tells clients to fetch favicons from `icons.bitwarden.net` directly (client-side, never through this server). Squid only needs to allow that one host instead of every domain a user saves. |
| `DISABLE_ICON_DOWNLOAD` | `true` | Belt-and-suspenders: kills VW's server-side icon fetcher entirely. Guards against (a) misbehaving clients hitting `/icons/<host>/icon.png`, (b) SSRF where `/icons/<attacker-host>/...` would otherwise trigger arbitrary outbound HTTP, (c) accidental future flip of `ICON_SERVICE` back to `internal`. |
| `ICON_CACHE_NEGTTL` | `0` | Disables negative icon caching (default 3-day NEGTTL would otherwise remember failed lookups for 72h). Inert today thanks to `DISABLE_ICON_DOWNLOAD`, but kept for clarity. |

Trade-off: with `ICON_SERVICE: bitwarden`, Bitwarden Inc. sees the domains your clients look up icons for (just the domain, no credentials). For most homelab setups that's an acceptable privacy cost vs. a chatty allowlist and SSRF surface.

#### **Real client IP**

| Variable | Value (`cf-tunnel`) | Value (`public-http01` / `public-dns01`) |
|----------|---------------------|------------------------------------------|
| `CLIENT_IP_HEADER` | `CF-Connecting-IP` | `X-Forwarded-For` |

`cf-tunnel`: BunkerWeb's `USE_REAL_IP` rewrites `$remote_addr` from `CF-Connecting-IP` (set by Cloudflare's edge, forwarded by `cloudflared`); Vaultwarden then reads it from the same header.
`public-*` flavors: BunkerWeb sees the real socket IP directly and forwards it as `X-Forwarded-For` upstream.

Either way, Vaultwarden logs the actual visitor IP, which is what the CrowdSec parser needs for ban decisions.

---

## 💾 Backup and Redundancy

Backups are encrypted using [age](https://github.com/FiloSottile/age) (modern public-key encryption) and signed using [minisign](https://jedisct1.github.io/minisign/). Both are post-quantum since 2026-12-10: age with a hybrid ML-KEM-768 recipient (`age1pq1...`, age v1.4.0) and minisign with an SLH-DSA key (minisign 2.0.1, signatures in `.minisig2`), after the December 2026 NSA post-quantum advisory and age's own warning that the old X25519 keys are no longer adequate ("harvest now, decrypt later": a backup copied today could be decrypted by a future quantum computer). See **Key rotation 2026-12-10** below for the older bundles. The pair was chosen because:

* age replaces the previous OpenSSL-based hybrid encryption, system updates can silently change OpenSSL behavior and defaults, making old backups difficult to decrypt
* minisign was added so a stolen / corrupted backup at the storage layer (TrueNAS / Hetzner) is detectable at restore time, encryption alone proves "an attacker can't read it", not "an attacker hasn't replaced it"

The backup system is designed to be **reproducible**, **self-contained**, **future-proof**, and **tamper-evident**.

### **Design Principles**

* **Self-contained bundles**: Every bundle includes the exact age + minisign binaries (Linux + Windows) used for encryption / signing, and a manifest with checksums. You only need the private key to decrypt and the public minisign key to verify. **No instructions inside** (since 2026-12-11): whoever can change a bundle could change its instructions too, so restores follow [`RESTORE.md`](RESTORE.md), kept in the repo and with the keys.
* **Public key NOT bundled**: The minisign public key is **deliberately excluded** from each bundle, verifying a signature against a pubkey extracted from the same bundle proves nothing. Verifiers must use an externally-stored, trusted copy. The manifest records the pubkey *string* as a lookup hint for key-rotation scenarios.
* **Pinned binaries**: age and minisign are not installed via `apt`. Specific versions are downloaded from GitHub releases and stored at `/srv/tools/{age,minisign}/<version>/`. System updates cannot silently change the encryption / signing tools.
* **Version control**: Old binaries are never removed. `lib.sh` references specific `AGE_VERSION` and `MINISIGN_VERSION` constants that you update manually after running the corresponding `setup-*.sh`.
* **Public-key only on the server**: The VM only has the recipient public age key (`age1...`) and the minisign **private** key (for signing only, its corresponding public key for verification is stored on every external verifier instead). The age private key is generated and stored on a separate machine, never on the backup server.
* **Update awareness**: Each backup run checks GitHub for newer age + minisign releases and logs a warning, but never auto-updates.

### **Backup Bundle Structure**

Each daily backup produces a self-contained bundle (on the VM as below; TrueNAS and the Storage Box keep it as `vaultwarden-backup-bundle-YYYY-MM-DD-HHMMSS.tar.gz`, the time being the bundle's own, so a second bundle of the same day never replaces the first):

```
vaultwarden-backup-bundle-YYYY-MM-DD.tar.gz
├── vw-data-backup-YYYY-MM-DD.tar.gz.age            # age-encrypted backup archive
├── vw-data-backup-YYYY-MM-DD.tar.gz.age.minisig2   # minisign SLH-DSA signature (.minisig = Ed25519, before 2026-12-10)
├── age                                              # age binary (Linux amd64)
├── age.exe                                          # age binary (Windows amd64)
├── minisign                                         # minisign binary (Linux amd64)
├── minisign.exe                                     # minisign binary (Windows amd64)
└── manifest-YYYY-MM-DD.txt                          # checksums + metadata (information only)
```

The manifest records:
* `timestamp`, backup creation time (UTC)
* `age_version`, pinned age version used (e.g., `v1.4.0`)
* `archive_sha256`, SHA-256 of the encrypted archive
* `age_binary_sha256` / `age_binary_win_sha256`, SHA-256 of the included age binaries
* `recipient_public_key`, the full recipient pubkey (`age1pq1...` since 2026-12-10, `age1...` before)
* `minisign_version`, pinned minisign version used
* `signature_sha256`, SHA-256 of the signature file (`.minisig2`, `.minisig` before 2026-12-10)
* `minisign_binary_sha256` / `minisign_binary_win_sha256`, SHA-256 of the included minisign binaries
* `minisign_pubkey`, the minisign pubkey (RW...) for cross-reference (NOT for verification, see "Design Principles")

### **Replication**

* Daily replication to **TrueNAS (local)** and **Hetzner Storage Box (cloud)** via `truenas-script.sh`
* Restricted SSH user for backup access, limiting exposure
* 90-day retention on TrueNAS and Hetzner; 30-day retention on the source VM

### **Failure modes and recovery**

* **Source VM dies entirely** → restore from any TrueNAS or Hetzner bundle. Need: age private key + minisign pubkey.
* **TrueNAS bundle is corrupt** → use the Hetzner copy (or vice versa). Verify via minisign before trusting.
* **TrueNAS bundle was tampered with** → minisign verification fails at restore, you don't decrypt with a poisoned bundle.
* **age private key lost** → no recovery. The backups are unrecoverable. (This is the core of the threat model: the private key MUST live somewhere off-site and survive the loss of the VM, TrueNAS, AND Hetzner simultaneously. A USB stick in a drawer is the standard answer.)
* **minisign private key (on the VM) lost** → existing backups still verify with the pubkey. New backups can't be signed until you generate a new keypair and update the verifier copy. Old backups remain trustworthy.

### **Key rotation 2026-12-10 (post-quantum)**

* **What changed**: age v1.3.2 → v1.4.0 with a new post-quantum key pair (identity `AGE-SECRET-KEY-PQ-1...`, made on a separate machine, recipient `age1pq1...` in `age-recipient.txt`), minisign 0.12 → 2.0.1 with a new SLH-DSA key pair in `minisign.key` / `minisign.pub` (same file names on the VM, so nothing else had to change; signatures now `.minisig2`).
* **Older bundles** (before 2026-12-10) still need the old X25519 identity and the old Ed25519 public key. Keep both offline until the last old bundle is gone (90 days on TrueNAS and the Storage Box). The manifest's `recipient_public_key=` / `minisign_pubkey=` lines say which keys a bundle needs.
* **Check**: `lib.sh` warns in the backup log when `age-recipient.txt` isn't post-quantum (`age1pq1...`).

---

### 🔑 **Age Key Pair Generation**

The age key pair must be generated on a **separate machine** (not the Vaultwarden VM). The private key should **never** be on the backup server. Use age **v1.4.0 or newer**: from that version `age-keygen` makes a post-quantum key pair by default (identity `AGE-SECRET-KEY-PQ-1...`, recipient `age1pq1...`; on v1.3.x add `-pq`).

1. Download age for your OS from [GitHub releases](https://github.com/FiloSottile/age/releases):
   * **Windows**: `age-v1.4.0-windows-amd64.zip`
   * **macOS**: `age-v1.4.0-darwin-amd64.tar.gz` (or `darwin-arm64` for Apple Silicon)
   * **Linux**: `age-v1.4.0-linux-amd64.tar.gz`

2. Extract and open a terminal in the extracted directory

3. Generate a key pair:

   **Windows**:
   ```
   .\age-keygen.exe -o identity.txt
   ```

   **Linux / macOS**:
   ```bash
   ./age-keygen -o identity.txt
   ```

   This prints the public key (starting with `age1pq1...`, a long line) and saves the full key pair to `identity.txt`. `age-keygen -y identity.txt` prints the public key again later.

4. Copy **only the public key line** (`age1pq1...`) into a file called `age-recipient.txt`

5. Transfer `age-recipient.txt` to the Vaultwarden VM, into `${ROOT_VAULT_DIR}` (which is `/root/vault/`):
   ```
   scp -P <ssh_port> age-recipient.txt user@vm-host:/tmp/
   # then on the VM:
   sudo install -m 600 -o root -g root /tmp/age-recipient.txt /root/vault/age-recipient.txt
   ```

6. Store `identity.txt` securely **offline** (USB drive, encrypted storage, or a separate secure machine). This is the **only** file that can decrypt your backups.

---

### 🔑 **Minisign Key Pair Generation**

Unlike the age key pair, the minisign **private** key must live ON the Vaultwarden VM (so `backup.sh` can sign each bundle unattended). The **public** key should be distributed to every verifier host (workstation, TrueNAS, restore-test machine).

**Since 2026-12-10 (SLH-DSA, minisign 2.0.1)** the key pair is made on the VM itself with the pinned binary, so the private key never travels; losing it only means a new key pair (see the failure modes above). minisign 2.x makes an SLH-DSA pair by default (`-E` would make an Ed25519 one):

```bash
sudo /srv/tools/minisign/2.0.1/minisign -G -W -p /root/vault/minisign.pub -s /root/vault/minisign.key
sudo chmod 600 /root/vault/minisign.key
sudo cat /root/vault/minisign.pub
```

Copy the printed public key to every verifier as the trusted copy (it's not secret). The original procedure below (made on a separate machine, Ed25519, minisign 0.12) still works for an Ed25519 pair:

1. On a clean machine (Windows / macOS / Linux), download minisign for your OS from [GitHub releases](https://github.com/jedisct1/minisign/releases) and extract to a folder NOT in any cloud-synced directory (USB stick is best).

2. Generate a passwordless keypair:

   ```bash
   ./minisign -G -W -p vw-backup.pub -s vw-backup.key
   ```

   The `-W` flag is **load-bearing**, it generates a keypair without a passphrase, required for unattended signing in `backup.sh`. Without `-W`, minisign 0.12+ will prompt for a passphrase and reject empty input.

3. Back up `vw-backup.key` offline (USB stick, paper printout in a safe). Losing it means you can't sign new bundles until you rotate keys; existing signed bundles remain verifiable as long as their pubkey is preserved.

4. Transfer to the VM at `/root/vault/minisign.key` and `/root/vault/minisign.pub`, mode `600 root:root`:

   ```bash
   scp vw-backup.{key,pub} user@vm-host:/tmp/
   # then on the VM:
   sudo mv /tmp/vw-backup.key /root/vault/minisign.key
   sudo mv /tmp/vw-backup.pub /root/vault/minisign.pub
   sudo chown root:root /root/vault/minisign.{key,pub}
   sudo chmod 600 /root/vault/minisign.{key,pub}
   ```

5. Distribute `vw-backup.pub` to every verifier (Windows workstation, TrueNAS, etc). The pubkey is not sensitive; the manifest in each backup bundle records its `RW...` string for cross-reference.

6. Wipe the temporary working directory once both keys are safely placed.

---

### 📦 **`setup-age.sh` Usage**

This script downloads and pins age binaries (Linux + Windows) from GitHub releases into versioned directories. It is used for the initial setup and for downloading newer versions when you choose to update. Old versions are **never** removed.

#### **Commands**

```bash
# Download the latest release from GitHub
sudo /root/vault/setups_scripts/setup-age.sh

# Download a specific version
sudo /root/vault/setups_scripts/setup-age.sh v1.4.0
```

If no version is specified, the script queries the [GitHub API](https://api.github.com/repos/FiloSottile/age/releases/latest) to determine the latest release automatically.

#### **What It Does**

1. Resolves the target version (from argument or GitHub API)
2. Checks if that version is already downloaded, skips if so
3. Downloads `age-{version}-linux-amd64.tar.gz` and `age-{version}-windows-amd64.zip` from GitHub releases
4. Uses `find` to locate the binaries inside the extracted archives (resilient to upstream changing the internal directory layout)
5. Installs `age`, `age-keygen`, `age.exe`, and `age-keygen.exe` into `/srv/tools/age/{version}/`
6. Computes and stores SHA-256 checksums for all binaries
7. Prints a summary with checksums and a reminder to update `AGE_VERSION` in `lib.sh`

#### **Directory Layout**

After running `./setup-age.sh v1.4.0`:

```
/srv/tools/age/
└── v1.4.0/
    ├── age                        # Linux amd64 binary
    ├── age.sha256
    ├── age-keygen
    ├── age-keygen.sha256
    ├── age.exe                    # Windows amd64 binary
    ├── age.exe.sha256
    ├── age-keygen.exe
    └── age-keygen.exe.sha256
```

Multiple versions can coexist side by side, old versions are kept in place so previous backups (which include their exact binary) remain verifiable / decryptable.

#### **After Downloading a New Version**

The script only downloads, it does **not** activate the new version automatically. To start using it for backups, manually update the version constant in `lib.sh`:

```bash
AGE_VERSION="v1.4.0"
```

This deliberate step ensures you are always in control of which version encrypts your backups.

---

### 📦 **`setup-minisign.sh` Usage**

Mirror of `setup-age.sh` for minisign. Same flow, same versioned directory layout, same "manually update the constant" finishing step.

```bash
# Download the latest release from GitHub
sudo /root/vault/setups_scripts/setup-minisign.sh

# Download a specific version
sudo /root/vault/setups_scripts/setup-minisign.sh 2.0.1
```

After running, update `MINISIGN_VERSION` in `lib.sh`:

```bash
MINISIGN_VERSION="2.0.1"
```

> **Note**: neither `age` nor `minisign` is added to `PATH`. Callers must use the full `${AGE_BINARY}` / `${MINISIGN_BINARY}` paths (which `lib.sh` builds from `AGE_VERSION` / `MINISIGN_VERSION`). All scripts in `root_scripts/` already do this; humans running either tool by hand need to remember (e.g., `/srv/tools/age/v1.4.0/age -d ...`, `/srv/tools/minisign/2.0.1/minisign -V ...`).

> **Upstream signature verification**: `setup-age.sh` and `setup-minisign.sh` currently trust GitHub's HTTPS only, they do not verify upstream signatures of the downloaded binaries. This is tracked as `ideas.md` #8, the planned approach is `gh attestation verify` (one unified verifier for any GitHub-released artifact, including future tooling we add).

---

### 🔓 **Decrypting a Backup**

**Follow [`RESTORE.md`](RESTORE.md)**, the trusted runbook (a copy lives with the keys in the VeraCrypt container). Bundles up to 2026-12-10 still carry a `DECRYPT.txt`: don't run commands from it, it came with the bundle. High-level flow:

1. **Extract the outer bundle**, `tar xzf vaultwarden-backup-bundle-YYYY-MM-DD-HHMMSS.tar.gz` (the copy from TrueNAS or the Storage Box; on the VM itself it has no `-HHMMSS`)
2. **Check the bundled age and minisign against the official release**: `RESTORE.md` has commands (PowerShell and Linux) that download the exact same versions from GitHub and compare them byte for byte with the bundled binaries, printing `OK` or `MISMATCH`. The checksums inside the bundle can't do this (a swapped binary comes with swapped checksums). `MISMATCH`, or no internet: use your own trusted copies.
3. **Verify the signature** (CRITICAL, do not skip):
   ```bash
   ./minisign -V -p /path/to/your-trusted-minisign.pub -m vw-data-backup-YYYY-MM-DD.tar.gz.age -x vw-data-backup-YYYY-MM-DD.tar.gz.age.minisig2
   ```
   The bundled minisign once step 2 said `OK`, or your own trusted one (SLH-DSA needs 2.0+). Bundles from before 2026-12-10: the old Ed25519 public key and `.minisig`. Expected output: `Signature and comment signature verified`. **Anything else → STOP**, the bundle is compromised or corrupt at the backup destination. Don't decrypt.
4. **(Optional) Verify checksums**, compare against `manifest-YYYY-MM-DD.txt`. Redundant if step 3 passed (the signature covers the encrypted archive cryptographically); useful for older unsigned bundles only.
5. **Decrypt** (the bundled age once step 2 said `OK`, or your own):
   ```bash
   ./age -d -i /path/to/identity.txt -o vw-data-backup-YYYY-MM-DD.tar.gz vw-data-backup-YYYY-MM-DD.tar.gz.age
   ```
6. **Extract the decrypted archive into a fresh sub-directory** so it doesn't dump 60+ files into wherever you're sitting:
   ```bash
   mkdir vw-data-restore-YYYY-MM-DD
   tar xzf vw-data-backup-YYYY-MM-DD.tar.gz -C vw-data-restore-YYYY-MM-DD
   ```

The restored directory contents are what should be placed at `/srv/vw-data/` on a fresh VM (with `vaultwarden:vaultwarden` ownership, mode `750`). Restart the stack with `podman-compose up -d`.

---

### 🔄 **Updating age / minisign**

To update either tool:

1. On the Vaultwarden VM, run the corresponding setup script with no args (downloads latest) or a specific version:
   ```bash
   sudo /root/vault/setups_scripts/setup-age.sh
   sudo /root/vault/setups_scripts/setup-minisign.sh
   ```

2. Update `AGE_VERSION` or `MINISIGN_VERSION` in `lib.sh`.

3. The next nightly `main.sh` run picks up the new version automatically.

The old version remains at `/srv/tools/{age,minisign}/{old-version}/` and is never deleted. Previous backups still include the exact binaries they were encrypted/signed with, so they remain verifiable and decryptable indefinitely.

---

## 📚 Further Reading

* **`ideas.md`**, numbered list of pending hardening / improvement ideas (gh-attestation supply-chain verification, Wazuh-native alerting to replace the deadman switch, etc, more to come)
* **`REBUILD.md`**, step-by-step VM rebuild procedure
