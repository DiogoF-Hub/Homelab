# Infrastructure and network

[← Vaultwarden overview](../README.md)

Where the stack runs and how it's fenced in: the four machines it lives on, the Vault VM's VLAN and CPU isolation, the OPNsense rules in and out of its VLAN, and what Cloudflare does (DNS only).

## 🖥️ Infrastructure Setup

The stack lives on four machines. Two sit on the inbound request path, in this order:

1. **Edge VPS** (Hetzner Cloud, Falkenstein): the public-facing entry point doing TCP passthrough back home over WireGuard
2. **Home BunkerWeb VM** (Proxmox, VLAN-tagged onto VLAN-DMZ): where TLS actually terminates and the Vaultwarden + BunkerWeb + CrowdSec containers run

Two more, each in its own VLAN, support it:

3. **`dmz-gw` VM** (`dmzgw-home`, Proxmox, `192.168.55.2` in VLAN 55): the Vault VM's **two egress chokepoints**: Pi-hole for DNS and Squid for HTTP/HTTPS, both locked to the Vault VM's allowlists (the only other ways out are SMTP to Mailjet and NTP, see the firewall table). Until 2026-11-28 both ran on the LAN Pi-hole VM (and before October 2026 on two separate Ubuntu VMs, Pi-hole and `proxy-home`); moving them to their own VLAN left the Vault VM with no path to the LAN at all. Details in [`../dmz-gw/README.md`](../../dmz-gw/README.md)
4. **`wazuh-home` VM** (Proxmox, `192.168.30.2` in VLAN 30, Debian 13, 10 GB RAM): the Wazuh manager + indexer + dashboard that receives the agents of every host (Vault VM, dmz-gw, the LAN Pi-hole VM, the Suricata sensor, the Proxmox host, the edge VPS) and posts the Discord alerts. Alerts are kept 180 days and archives 30 days ([retention setup](../../wazuh/README.md#retention-and-indexer-sizing-manager-host)). **Own resolvers**: Quad9 and Cloudflare (`1.1.1.3`) from its DHCP mapping, not the Pi-hole, so the Discord alerts still go out while the Pi-hole is down; see [`../wazuh/README.md`](../../wazuh/README.md#discord-notifications-custom-discord-integrator)

### **Edge VPS (Hetzner Cloud CX23, Falkenstein)**

The public-facing edge today, sitting between the internet and the home connection (which is CGNAT'd, so home-side direct exposure isn't possible).

#### **VPS Configuration**

* **Provider**: [Hetzner Cloud](https://www.hetzner.com/cloud)
* **Instance type**: **CX23** (current AMD generation; 2 vCPU, 4 GB RAM, 40 GB NVMe SSD, 20 TB traffic)
* **Datacenter**: **Falkenstein, Germany (`fsn1`)**, chosen for low latency to the home network in central Europe
* **OS**: Debian 13 Trixie
* **Workload**: nginx as a raw TCP **stream proxy** with PROXY protocol; **no TLS termination** (the Let's Encrypt private key never leaves the home BunkerWeb container)
* **Tunnel back home**: WireGuard, point-to-point `/30` to OPNsense (`10.10.10.0/30`)
* **DNS**: `A` records at the registrar (Cloudflare) point at the VPS's IPv4 (no `AAAA`: the vault is IPv4 only since 2026-12-25, see [`../../vps/README.md`](../../vps/README.md) § Key design decisions) with the Cloudflare proxy explicitly **OFF (grey cloud)**. Putting CF back in the proxy path would re-introduce TLS termination at a third party, the exact failure mode this whole topology exists to avoid for a password manager
* **PTR record**: set in the Hetzner Cloud Console for the IPv4 to the public hostname, the IPv6 stays on Hetzner's default (good hygiene; required for some downstream consumers like SMTP RDNS checks if SMTP egress ever moves through the VPS, currently it doesn't, but the alignment is cheap)

CX23 is the smallest current Hetzner tier that comfortably handles the workload; the actual CPU/memory load on a TCP passthrough proxy serving 5-6 users is essentially zero; the spec's there for headroom and for the inclusive 20 TB traffic allowance, not because the workload demands it.

Full provisioning runbook (SSH hardening, UFW, WireGuard generation, nginx stream config with PROXY protocol, OPNsense WG instance + peer + interface assignment + firewall pass rules into the DMZ VLAN, Cloudflare DNS + Hetzner PTR setup) lives in [`../vps/README.md`](../../vps/README.md). The architecture decisions and security trade-offs (why TLS terminates at home, why Cloudflare is grey-cloud, why HTTP/3 was dropped to enable PROXY protocol uniformly) are also documented there.

### **Proxmox VM on VLAN-DMZ**

The Vaultwarden service has been migrated from a Raspberry Pi to a **dedicated Debian 13 VM running on Proxmox**. This infrastructure change was implemented to enable **full system backups** while maintaining strict network isolation.

#### **VM Configuration**
* Runs a clean **Debian 13** installation
* The Proxmox bridge is **VLAN-aware**, and the VM's virtual NIC carries a **VLAN tag of 50** set in the VM's network-device settings. Proxmox tags every frame leaving this VM with VLAN 50 (VLAN-DMZ) before it goes out on the host's trunked uplink, so the VM lands on the DMZ VLAN without a physical NIC dedicated to it.
* This replaces the earlier arrangement, which dedicated a separate physical NIC on the Proxmox host (cabled to a DMZ-access switch port) to this VM. The VLAN-aware bridge plus a per-VM VLAN tag is the standard Proxmox approach and gives the same isolation with one trunked uplink instead of a NIC per VLAN.

#### **CPU isolation on the host**
* This VM has **one physical core of the Proxmox host to itself** (CPU affinity `17,35`, both threads of the last core), and every other VM is pinned away from it (`0-16,18-34`). The host keeps SMT on, and the CPU leaks data between the two threads of one core (L1TF, MDS, MMIO Stale Data), so the only internet-facing VM never shares a core with another VM. Details and commands: [`proxmox/cpu-affinity.md`](../../proxmox/cpu-affinity.md).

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

Repo copy as deployed: [`host-hardening/rootless-podman.conf`](../host-hardening/rootless-podman.conf).

Verify:

```bash
cat /proc/sys/net/ipv4/ip_unprivileged_port_start
# expected: 80
```

Notes:
- This is a system-wide setting, not per-user. Any unprivileged process can bind 80 and above. On a single-purpose VM running just the Vaultwarden stack with one human user, this is acceptable.
- The setting controls both IPv4 and IPv6 binding despite the IPv4 name.
- The `CAP_NET_BIND_SERVICE` capability granted to the BunkerWeb container in compose only governs the *container's internal* listener; it doesn't grant the host-side port bind that Podman performs as `poduser`.
- Not needed for 80/443 on the `cf-tunnel` flavor (those go through the cloudflared outbound tunnel). The admin ports `7000` (BunkerWeb UI), `7001` (CrowdSec Web UI) and `7002` (Vaultwarden admin panel) ARE host-published on all three flavors (on `cf-tunnel` they're the only host ports opened), but being >1024 they don't need this sysctl, only 80/443 do.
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

Repo copy as deployed: [`host-hardening/udp-buffer.conf`](../host-hardening/udp-buffer.conf).

This is a host-level kernel setting, it applies to all containers running on the VM.

### **dmz-gw VM (Pi-hole + Squid, own VLAN)**

Both of the Vault VM's outbound chokepoints run on this one small VM, alone in its own VLAN (DMZGW). It replaced the LAN Pi-hole VM in that role on 2026-11-28: the Vault VM, the only internet-facing VM, now has no path to the home LAN at all, and the LAN Pi-hole only serves the LAN again. The trade-off is unchanged: both egress gates sit on one box, so its hardening and its Wazuh agent matter twice. Full build notes: [`../dmz-gw/README.md`](../../dmz-gw/README.md).

#### **VM Configuration**
* **OS**: Debian 13, 2 vCPU, 2 GB RAM, 32 GB disk, VLAN tag 55 on the VLAN-aware bridge
* **Address**: `192.168.55.2` by DHCP, pinned through a static mapping in OPNsense; no Tailscale
* **Own resolvers**: Quad9 and Cloudflare (`1.1.1.3`) from the VLAN's DHCP, not its own Pi-hole, so the host, apt and Squid keep resolving while the Pi-hole container is down. Its Pi-hole only serves the Vault VM

#### **What runs on it**
| Component | Role for the Vault VM | Config |
|---|---|---|
| **Pi-hole** + `dnsproxy` (rootless Podman, `poduser`, host network) | DNS chokepoint: the Vault allowlist on Pi-hole's Default group (the Vault VM is its only client), DoH upstream to Quad9 | [`../dmz-gw/docker-compose.yml`](../../dmz-gw/docker-compose.yml), [`../dmz-gw/vault_domains_allow_dns.txt`](../../dmz-gw/vault_domains_allow_dns.txt) |
| **Squid** (`apt install squid`, port 3128, hardened systemd drop-in + AppArmor) | HTTP/HTTPS chokepoint: domain allowlist, and only `192.168.50.3` may use it | [`../dmz-gw/squid/`](../../dmz-gw/squid/) |
| **`pihole-ftl-tail`** sidecar (systemd) | Turns every Vault VM DNS query into a JSON event for Wazuh | [`../wazuh/sidecar/pihole/`](../../wazuh/sidecar/pihole/) |
| **Wazuh agent** (`dmzgw-home`) | Ships the sidecar's events, Squid's `access.log` and the nightly status line to `wazuh-home` | [`../wazuh/`](../../wazuh/) |
| **fail2ban**, **UFW** | Host protection; UFW only lets the Vault VM reach 53 and 3128 | [`../dmz-gw/host-hardening/`](../../dmz-gw/host-hardening/) |

The nightly `main.sh` (gravity update, image + system update, reboot only when needed) runs at 04:30, before the Vault VM's 05:35 run that needs it. The details for each piece are in [Outbound HTTP/HTTPS proxy](egress.md#-outbound-httphttps-proxy-squid-on-dmz-gw) and [Outbound DNS](egress.md#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility).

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

Rules 1 and 2 are the two outbound chokepoints, both on dmz-gw (`DMZGW` is an OPNsense alias for its address). Rule 1 points at its Squid (HTTP/HTTPS); rule 2 points at its Pi-hole (DNS, with logging shipped into Wazuh, see [Outbound DNS via the dmz-gw Pi-hole + Wazuh visibility](egress.md#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility)). dmz-gw's own VLAN has the mirror rules (only the Vault VM may reach 53 and 3128, and dmz-gw itself reaches only the internet), so neither side has a path to the home LAN. Both allows sit **above** the catch-all VLAN block (rule 3), so DMZ → chokepoint traffic is permitted before the catch-all denies everything else cross-VLAN.

Every block from or to the Vault VM (rule 3, and OPNsense's logged default deny for everything else, e.g. the VM trying the internet directly instead of Squid) reaches Wazuh over syslog and pings #firewall on Discord, see [`wazuh/README.md` § Firewall blocks](../../wazuh/README.md#firewall-blocks-opnsense-syslog).

Rule 5 (UDP/7844 to Cloudflare IPs) is only meaningful when running the `cf-tunnel` reference flavor: that's how `cloudflared` reaches Cloudflare's edge to establish the outbound tunnel. The current `public-dns01` + edge VPS setup doesn't need it, so the rule and its `Cloudflare_IPs` alias are kept but **disabled** (a disabled alias stops downloading Cloudflare's list every hour). Going back to the tunnel means enabling both.

📄 **References**:
- `dmz-gw/squid/vault_domains_allow_proxy.txt` contains all domain allowlists configured in the Squid proxy
- [Cloudflare IP Ranges](https://www.cloudflare.com/ips/) are used to allow QUIC traffic when the `cf-tunnel` reference flavor is in use (rule 5 above)

### **Inbound from the edge VPS via WireGuard**

Public traffic enters the home network through a WireGuard tunnel from the edge VPS (see [`../vps/README.md`](../../vps/README.md)). On the OPNsense **VPS_TUNNEL** interface, the rules below permit only the VPS's tunnel IP to reach the BunkerWeb VM, and only on the application ports we actually serve plus the CrowdSec LAPI:

| # | Action | Protocol | Source     | Destination    | Port | Description                  | Log |
|---|--------|----------|------------|----------------|------|------------------------------|-----|
| 1 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 443  | VPS to Vault on 443          | Yes |
| 2 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 80   | VPS to Vault on 80           | Yes |
| 3 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 8080 | VPS bouncer to CrowdSec LAPI | Yes |

All three rules are TCP-only. HTTP/3 / QUIC over UDP/443 is intentionally NOT exposed in this stack because PROXY protocol (used to preserve real client IPs through the VPS → WG → BunkerWeb chain) is TCP-only; see [`vps/README.md` § "Real client IP preservation"](../../vps/README.md). Clients negotiate down to HTTP/2 over TCP automatically; the trade-off favours real-IP visibility everywhere over the marginal HTTP/3 latency benefit.

Port 80 exists only for the BunkerWeb-side http→https 301 redirect, not for ACME validation (DNS-01 handles that). Drop rule 2 (and the matching nginx/UFW pieces on the VPS) if you want the narrowest surface; only valid on the `public-dns01` flavor since `public-http01` requires port 80 for ACME challenges.

Rule 3 carries CrowdSec ban-decision pulls from the VPS-side bouncer to the home LAPI. The VPS runs `crowdsec-firewall-bouncer-nftables`, which polls every 10s and programs nftables drop rules for any IP banned by the home engine (BunkerWeb bruteforce scenarios, community blocklists, CTI, manual `cscli decisions add`). Result: known-bad IPs get dropped at the VPS edge before crossing the WG tunnel, in addition to BunkerWeb's in-stack bouncer plugin still 403-ing inline at home (two enforcement layers, same engine making the decisions). See [`vps/README.md` § "CrowdSec bouncer (block banned IPs at the VPS edge)"](../../vps/README.md) for install and config. Omit rule 3 if you're not running the VPS-side bouncer.

> **Note on Rule 5 (QUIC):** Cloudflare publishes their IP ranges as a single aggregated list covering all of their services, they do not provide separate ranges per product (e.g., Tunnels, CDN, Workers). Because of this, the firewall rule must allow the entire [Cloudflare IP list](https://www.cloudflare.com/ips/) on UDP port 7844 so the `cloudflared` tunnel can be established. While this is broader than ideal, the rule is scoped to a single port (QUIC 7844) and only permits outbound UDP from the DMZ, limiting the effective exposure.

### **Admin Web UI access (ports 7000, 7001 and 7002)**

The BunkerWeb admin Web UI listens on `192.168.50.3:7000`, the [CrowdSec Web UI](crowdsec.md#crowdsec-web-ui) on `192.168.50.3:7001` and **Vaultwarden's admin panel** on `192.168.50.3:7002` (all HTTPS, same internal-CA cert). All three are **deliberately absent from the VPS_TUNNEL rules above**, so they are never reachable from the public edge. To reach them from an admin workstation, add a pass rule on that workstation's interface scoped to its source → `192.168.50.3:7000/tcp`, `:7001/tcp` and `:7002/tcp` (on this homelab: the alias `Vault_Admin_Ports`, used by the LAN and Tailscale rules), and let the DMZ catch-all deny everything else. Anything sharing **VLAN-DMZ** with the VM reaches the ports directly without traversing OPNsense, so keep that VLAN to this one host. TLS / cert details are in [BunkerWeb Admin Web UI](deployment.md#bunkerweb-admin-web-ui); after renewing the cert in `/srv/bw-ui-tls`, restart the `bunkerweb` container so 7001 and 7002 pick it up too.

**Vaultwarden's admin panel (7002), since 2026-12-13.** Before, `/admin` went through the public vhost like the rest of the vault, so anyone could load the login page (a scanner got a 200 on it on 2026-12-06), with `ADMIN_TOKEN` as the only real gate. Now:

- The public vhost (and the apex) answer **404** on `/admin` and everything under it ([`server-http/admin-block.conf`](../bunkerweb/custom-configs/server-http/admin-block.conf)).
- `https://vaultwarden-home:7002` is a plain nginx server block in BunkerWeb's nginx ([`http/vaultwarden-admin.conf`](../bunkerweb/custom-configs/http/vaultwarden-admin.conf)), same pattern as 7001: it passes only `/admin`, `/admin/*` and `/vw_static/` (the panel's CSS / JS), plus the three paths the Diagnostics page tests (`/api/config`, `/webauthn-connector.html`, the `/notifications/anonymous-hub` websocket; all public on the vault anyway), to Vaultwarden's fixed IP `10.89.2.50`, redirects the bare root to `/admin`, and 404s everything else, so 7002 doesn't expose the vault itself. `ADMIN_TOKEN` and `ADMIN_RATELIMIT_*` still guard it.
- Own logs, `/srv/bw-logs/vw-admin-access.log` / `vw-admin-error.log`, rotated with the rest of `/srv/bw-logs` and kept out of the files CrowdSec reads.
- The client IP logged there, and the one Vaultwarden logs for a wrong admin token, is the **podman bridge**, not the admin device: `rootlessport` accepts the connection on the host and opens a new one into the container, and nothing adds a PROXY header on LAN ports. OPNsense sees the real device; log its pass rule for 7002 to tie a time to a device.
- The `/admin` ModSecurity exclusions only existed for the public path: disabled, kept for reference (see [ModSecurity exclusions](bunkerweb.md)). The CrowdSec [`admin-diagnostics` whitelist](../crowdsec/whitelists/admin-diagnostics.yaml) stays on as a safety net: a few public `/admin` 404s from your own IP would otherwise get your whole home banned for 4h, VPS edge included.
- The diagnostics page tests against the page's own origin, so 7002 also passes the three probe paths above. One check stays red and always will: **Domain configuration: No Match**. It compares the browser's full URL (port included) with `DOMAIN` + `/admin/diagnostics`, and Vaultwarden has no setting for an admin host or port of its own. Cosmetic: the panel works the same, and `DOMAIN` still drives the links in mails and clients. Before 2026-12-13's follow-up, Websocket and HTTP Response validation were red too (their probes got 7002's 404).

---

## 🌐 Cloudflare

> **Status today**: Cloudflare is used as **DNS only (grey cloud, NOT proxied)**. The A record for the public hostname points directly at the edge VPS's IPv4 (see [`../vps/README.md`](../../vps/README.md)); Cloudflare's edge does not see HTTPS traffic. The Cloudflare API token is also used by BunkerWeb for **DNS-01 ACME challenges** (LE cert issuance / renewal via the Cloudflare DNS API). Everything else CF-side is configured to be a no-op since the orange-cloud is off.
>
> Two sub-lists below: the first is what's actually active today; the second is reference-only configuration that was in use when the deployment ran the `cf-tunnel` flavor (Cloudflare as the active edge). Kept in the doc so anyone replicating that flavor has the full edge-side checklist.

### Active today (DNS-side, works regardless of proxy mode)

* **DNS CAA records enforced**: only Let's Encrypt may issue for the domain, and only through DNS-01 (`validationmethods=dns-01`, since 2026-12-25), so a compromised VPS can't get its own certificate over HTTP. Values in [`../../vps/README.md`](../../vps/README.md) § DNS records
* **HSTS Preload enabled**: submitted the domain to [hstspreload.org](https://hstspreload.org/) so browsers enforce HSTS-by-default on first visit. The HSTS response header itself is now set by **BunkerWeb at home** (see `bunkerweb/custom-configs/server-http/headers-passthrough-apply.conf`); Cloudflare doesn't add it any more since it's grey-cloud. Preload also requires the bare apex to serve HTTPS, which BunkerWeb handles as a second service (see [Apex domain](bunkerweb.md#apex-domain-hsts-preload))
* **DNSSEC enabled**: the domain uses DNSSEC (Domain Name System Security Extensions) to cryptographically sign DNS records, protecting against DNS spoofing and ensuring the authenticity of DNS responses
* **Certificate Transparency Monitoring** at Cloudflare to receive alerts on new certificate issuance for the zone (works regardless of proxy mode)
* **Cloudflare API token (DNS-01 ACME)**: scoped token with `Zone:Read` + `DNS:Edit` permissions on the zone, consumed by BunkerWeb for Let's Encrypt cert issuance/renewal via DNS-01

### Reference only (was active when running the `cf-tunnel` flavor; not in use today)

These are CF dashboard settings that only have an effect when Cloudflare is the active edge (orange cloud / Cloudflare Tunnel). Documented here so the [`docker-compose.cf-tunnel.yml`](deployment.md#three-compose-flavors) reference flavor in the repo has a complete edge-side companion. Skip this whole sub-list unless you're running cf-tunnel:

* TLS **1.3 enforced** as the minimum version (CF edge setting; today BunkerWeb at home enforces the same, `SSL_PROTOCOLS: TLSv1.3`)
* **Automatic HTTP → HTTPS redirection** (CF edge; today the redirect is served by BunkerWeb at home, see the `public-dns01` flavor's port-80 mapping)
* **HSTS at CF edge** (max-age 12 months, include subdomains, preload). Today HSTS is set by BunkerWeb instead (same effective header reaching the browser)
* **Full (strict) SSL/TLS** for CF-to-origin connection ([Cloudflare docs](https://developers.cloudflare.com/ssl/origin-configuration/ssl-modes/full-strict/)). Irrelevant when CF is grey-cloud since CF doesn't make an origin connection
* **Opportunistic Encryption disabled** to avoid unintended HTTP requests via the CF edge
* **Geo-blocking** for specific countries at CF (but `robots.txt` remained globally accessible). Today the country blacklist is enforced by BunkerWeb at home (`BLACKLIST_COUNTRY` env var), which works on the real client IP via PROXY protocol
* **RUM script disabled** to prevent Cloudflare analytics injection ([Cloudflare docs](https://developers.cloudflare.com/speed/speed-test/rum-beacon/)). N/A when CF isn't injecting anything (grey cloud)
* **Zero-trust admin access via Cloudflare Access** on `/admin/*`: required GitHub-account auth before any request reached BunkerWeb. Only relevant when CF was the edge. Today, when running cf-tunnel was on the table, this gated the admin panel; on the current VPS topology there's no equivalent because the request never traverses CF
* **Cloudflare Tunnel (`cloudflared`)** carrying all inbound traffic to BunkerWeb with no host ports opened on the VM. The defining feature of the cf-tunnel flavor
