# Egress: Squid and Pi-hole on dmz-gw

[← Vaultwarden overview](../README.md)

The Vault VM never reaches the internet directly. HTTP/HTTPS goes through Squid and DNS through Pi-hole, both on the dmz-gw VM in its own VLAN and both enforcing an allowlist; every DNS query also lands in Wazuh.

## 🌐 Outbound HTTP/HTTPS proxy, Squid on dmz-gw

> The Vaultwarden VM has **two outbound chokepoints**, both on the dmz-gw VM:
> - **HTTP/HTTPS** → Squid, `192.168.55.2:3128` (this section)
> - **DNS** → Pi-hole, `192.168.55.2:53` ([next section](#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility))
>
> The Vault VM doesn't reach the public internet directly for either protocol. HTTP/HTTPS goes through Squid's domain allowlist; DNS goes through Pi-hole, which logs every query, ships the log to Wazuh, and forwards upstream over DoH to Quad9. Each chokepoint is configured independently.
>
> One important nuance: when an app on the Vault VM uses the system's `http_proxy` env vars (apt, etc.), **Squid does the DNS lookup**, not the Vault VM. So those specific queries don't appear in Pi-hole's Vault-VM-scoped stream; Squid's allowlist is the gate for that path. The split between what each layer covers is documented in detail under [Which DNS queries Pi-hole actually sees from the Vault VM](#which-dns-queries-pi-hole-actually-sees-from-the-vault-vm).

Previously, domain access was restricted using firewall rules with domain allowlisting, but this approach was not reliable. I replaced it with a **Squid proxy**. Until October 2026 that ran on its own Ubuntu `proxy-home` VM, next to a separate Ubuntu Pi-hole VM; the two were then merged into **one Debian 13 VM** that runs both Pi-hole and Squid (one VM less on the Proxmox host). On 2026-11-28 both moved again, to the dedicated **dmz-gw** VM in its own VLAN, so the Vault VM no longer reaches the home LAN at all (see [`../dmz-gw/README.md`](../../dmz-gw/README.md)). The trade-off is the same as with the merged VM: both egress gates live on one VM, so that VM's hardening and its Wazuh agent matter twice.

### **Proxy Architecture**

* Squid runs on dmz-gw (Debian 13, plain `apt install squid` from the distro, hardened to run without root), in its **own VLAN**, not the Vaultwarden VM's
* The Vaultwarden VM communicates through Squid (`192.168.55.2:3128`) for outbound traffic
* Only the Vault VM may use it: `acl vault_vm src 192.168.50.3` sits in both allow lines, so any other host gets a 403 (and UFW and OPNsense only let the Vault VM reach port 3128 at all)
* The rules in `dmz-gw/squid/squid.conf` go at the **very top** of the distro's default `/etc/squid/squid.conf` (above the `acl localnet` lines), so they decide before any default rule; the rest of the file stays stock
* Domain allowlisting is managed via `dmz-gw/squid/vault_domains_allow_proxy.txt` and enforced by `dmz-gw/squid/squid.conf`
* `dmz-gw/squid/squid.conf` implements a **whitelist-only** approach: allows access to listed domains, blocks everything else

The allowlist covers Debian apt + container registries + Cloudflare + GitHub (for binary pinning) + BunkerWeb's blacklist feeds + DB-IP (country MMDB) + CrowdSec's hub & community blocklist + Mailjet SMTP + Wazuh agent feeds. 21 names nobody used in a month are no longer allowed since 2026-12-25; both lists keep them commented out at the end, as a record, with the section they came from. See `dmz-gw/squid/vault_domains_allow_proxy.txt` for the canonical list with rationale per entry.

### **System-Wide Proxy Configuration**

To route all outbound traffic through the Squid proxy, five configuration files must be created/edited on the VM. Each serves a specific purpose to ensure proxy variables are available in different contexts:

#### **1. `/etc/environment`**
Repo copy as deployed: [`host-config/environment`](../host-config/environment).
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
Repo copy as deployed: [`host-config/systemd-proxy.conf`](../host-config/systemd-proxy.conf).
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
Repo copy as deployed: [`host-config/profile-proxy.sh`](../host-config/profile-proxy.sh).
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

**Solution**: Configure `sudo` to preserve proxy variables with a drop-in, `/etc/sudoers.d/40-proxy-env` (repo copy: [`host-config/sudoers-proxy-env`](../host-config/sudoers-proxy-env), mode 0440; it lived in `/etc/sudoers` itself until 2026-11-25). Never edit sudoers.d in place: write it to `/tmp`, check it with `sudo visudo -cf /tmp/40-proxy-env`, then `sudo install -m 0440 /tmp/40-proxy-env /etc/sudoers.d/40-proxy-env`. The line that matters:

```text
Defaults env_keep += "HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy"
```

This ensures Podman receives the proxy configuration even when invoked through `sudo`, allowing image pulls to work correctly through the Squid proxy.

#### **5. apt: `/etc/apt/apt.conf.d/01proxy`**
Repo copy as deployed: [`host-config/apt-proxy`](../host-config/apt-proxy).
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

The dmz-gw Pi-hole stack lives in [`../dmz-gw/`](../../dmz-gw/) (the LAN Pi-hole, which no longer serves the Vault VM, is in [`pihole/`](../../pihole/) at the root of this repo). Everything Wazuh-related (the sidecar daemon + manager-side rules + agent localfile snippet) lives in [`wazuh/`](../../wazuh/), see its README for the architecture diagram, file mapping (which snippet goes on which VM), apply order, verification steps, and migration notes if you're upgrading from the previous text-log pipeline.

Quick summary of what's in `wazuh/`:

| File | Where it goes | What it does |
|------|---------------|--------------|
| `wazuh/sidecar/pihole/pihole-ftl-tail.py` | Install at **dmz-gw** `/usr/local/sbin/pihole-ftl-tail.py` | Daemon: polls Pi-hole's FTL SQLite DB, emits one JSON event per Vault VM query |
| `wazuh/sidecar/pihole/pihole-ftl-tail.service` | Install at **dmz-gw** `/etc/systemd/system/` | systemd unit (root, hardened, 10s polling tick) |
| `wazuh/dns/pihole-agent.localfile.xml` (dmz-gw's copy: `dmz-gw/agent-localfile.xml`) | Append to `<ossec_config>` in **dmz-gw** `/var/ossec/etc/ossec.conf` | Tells the agent to tail the sidecar's `/var/log/vault-dns/events.log` (JSON format) |
| `wazuh/manager/manager-global.snippet.xml` | One line inside `<global>` in **wazuh-home** `/var/ossec/etc/ossec.conf` | Enables `logall_json` so level-0 events land in `archives.json` (paired with `archives.enabled: true` in `/etc/filebeat/filebeat.yml` to also expose them as the `wazuh-archives-4.x-*` index in the dashboard) |
| `wazuh/dns/manager-rules.xml` | Append inside **wazuh-home** `/var/ossec/etc/rules/local_rules.xml` | Four-rule chain: 100250 (archive base) + 100251 (resolved) + 100252 (Pi-hole policy block) + 100253 (upstream no-answer) |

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

This is **defense-in-depth on top of Squid**. Squid (`dmz-gw/squid/squid.conf` + `vault_domains_allow_proxy.txt`) is the actual content gate for HTTP/HTTPS egress. The Pi-hole DNS allowlist gives a second enforcement layer, plus catches DNS-only reconnaissance (a compromised host resolving names to enumerate services without ever opening a connection). Both lists must stay in sync; see [`vault_domains_allow_dns.txt`](../../dmz-gw/vault_domains_allow_dns.txt) for the Pi-hole-format mirror of the Squid allowlist, and `ideas.md` for the planned single-source-of-truth automation.

`vault_domains_allow_dns.txt` is split into two sections: a **bulk** section of bare-domain exact-match entries (consumed by Pi-hole's "Add allowlist" URL feature) and an **apex** section listing regex entries for apex+subdomain matches that have to be added by hand. The apex section is necessary because Pi-hole 6's allowlist URL parser doesn't accept ABP syntax (`||apex^`), even though the same parser does accept it for blocklist URLs.

How to wire it in dmz-gw's Pi-hole web UI (everything on the **Default** group):

1. **Lists**: remove the default adlist. The Squid allowlist + this allowlist replace adlist filtering for this client.
2. **Lists → Add allowlist** (green button): paste the **raw GitHub URL** of the file as the address, Default group:
   ```
   https://raw.githubusercontent.com/DiogoF-Hub/Homelab/main/dmz-gw/vault_domains_allow_dns.txt
   ```
   Pi-hole parses the bare-domain lines as exact-match allows. Lines starting with `#` are comments and ignored; the regex lines in the "APEX (manual regex)" section at the bottom of the file are also `#`-prefixed so gravity skips them.
3. **Domains**: for each line in the **APEX section** at the bottom of `vault_domains_allow_dns.txt`, add an Allow Regex entry, Default group, **except** `cloudfront.net` and `r2.cloudflarestorage.com` (only Squid needs those, see [`../dmz-gw/README.md`](../../dmz-gw/README.md)). One-time setup.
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

Already covered without extra code: the Vault VM resolves through dmz-gw's Pi-hole, whose Default group has a `.*` deny-regex plus an allowlist, so any lookup that isn't on the allowlist comes back `status=blocked-regex`, fires rule 100252 and pings #dns. That replaces the allowlist-anomaly sidecar idea sketched in [ideas.md](../ideas.md) #7 Phase C.
