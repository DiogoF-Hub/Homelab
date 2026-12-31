# Wazuh visibility + alerting for the Vaultwarden stack

This folder holds the Wazuh-side configuration for the Vaultwarden stack: structured log pipelines into the Wazuh manager (`wazuh-home`), plus per-source Discord notifications via one integrator. It started as DNS-only visibility and has grown to eight sources.

## Pipelines at a glance

| Source | Surfaces | Manager rules | Discord (channel / when) |
|--------|----------|---------------|--------------------------|
| **DNS** (dmz-gw's Pi-hole FTL sidecar) | every Vault VM DNS query; allowlist denials | 100250-100253 | #dns, `status=blocked-regex` |
| **ModSecurity** (BunkerWeb WAF) | CRS matches, tiered by anomaly score, named from `known-attacks.json`; the full audit record rides along | 100300-100305 | #modsec, @ every time, only: a blocked real Bitwarden client (100305), a flagged response (100304), or any modsec event the table can't name yet, at any score (100301-100303) |
| **BunkerWeb denials** (same sidecar, `error.log`) | every request a BunkerWeb plugin denied (dnsbl, crowdsec, country, rdns, ...) | 100320-100321 | none |
| **fail2ban** (every host) | SSH brute-force bans | 100400-100401 | #fail2ban (General), every ban |
| **Squid** (dmz-gw) | every Vault VM egress request: denials (built-in rules) and allowed requests (100800, so they reach the alerts index too) | built-in `squid` group + 100800 (`squid_allowed`) | #squid, `action=TCP_DENIED` |
| **host maintenance** (LAN Pi-hole VM, wazuh-home, dmz-gw, nids-home, unifi-home, VPS, Proxmox `main.sh`; OPNsense's `opnsense-monitor.py`) | nightly run summary per host (apt, reboot, Pi-hole / Podman images; Proxmox and OPNsense: updates waiting, check only) | 100510-100512 | #maintenance of each host's Discord category, @ on degraded/fail, updated Pi-hole images or an nginx update on the VPS |
| **maintenance** (Vault VM `main.sh`) | nightly run summary (backup / docker / apt / reboot) | 100500-100502 | #maintenance, every run (green OK; @ on degraded/fail or updated images) |
| **dpkg config files** (all hosts) | an upgrade kept a locally edited config file | 100600-100601 | #config-files, @ on every `keep` |
| **Agent health** (all agents) | an agent has had no contact for 15 min | built-in 504 | #agents, @ every time |
| **OPNsense firewall** (syslog) | blocked traffic from / to the Vault VM | 100700-100701 (on built-in 87701) | #firewall, once per connection per 3 min |
| **OPNsense health** (`opnsense/opnsense-monitor.py`, every 5 min, syslog) | the firewall box itself | 100710-100712 | #opnsense-health, only problems (100712) |
| **pve-home health** (`proxmox/pve-health.py`, every 5 min) | ZFS rpool, every disk's SMART (the rpool NVMe + the TrueNAS HDDs), temperatures, the NIC, PCIe errors, ECC, kernel events (NVMe resets, OOM-killed / crashed VMs), unclean reboots | 100900-100902 | #pve-health, only what's broken or about to break, always @ (the script decides: new problem, threshold crossed, or a daily reminder) |
| **UniFi controller** (CEF syslog) | admin logins, config changes, devices, PoE, Wi-Fi clients | ph0tacular/unifi-wazuh 100102-100210, ours 100950-100951 | #unifi, six rules only (UniFi OS event, AP underpowered, device offline, device back online, failed update, disconnect storms); all @ except the UniFi OS event. AP firmware updates: @ in the UniFi #maintenance |
| **UniFi access points** (syslog) | wrong Wi-Fi passwords, with Wi-Fi name, band, AP and device | ours 100961-100962 | #unifi with an @, at 3 attempts in 10 min by one device |

One integrator, `integrations/custom-discord.py`, fans these out to per-channel Discord webhooks (the data-field filter lives in the script + a `discord-webhooks.json` side-file on the manager holds the real URLs; `integrations/manager-discord-integration.xml` has the `<integration>` blocks that decide which alerts reach it). Rule-ID map: DNS 100250-100253, ModSecurity 100300-100305, BunkerWeb denials 100320-100321 (100310 is reserved by a sketch in [`vaultwarden/ideas.md`](../vaultwarden/ideas.md)), fail2ban 100400-100401, maintenance 100500-100502, host maintenance 100510-100512, dpkg config files 100600-100601, OPNsense firewall 100700-100701, OPNsense health 100710-100712, Squid allowed requests 100800, pve-home health 100900-100902, UniFi override (device back online, new firmware) 100950-100951, wrong Wi-Fi passwords 100961-100962, UniFi (ph0tacular/unifi-wazuh) 100102-100210. The retired text-log DNS pipeline used 100190-100210; the UniFi set overlaps it, which is fine because nothing live uses those IDs any more (checked in the manager's rules on 2026-12-02). Keep our own new pipelines at 100250 and up.

Squid needs no agent-side file: the Wazuh agent installer auto-discovers `/var/log/squid/access.log` on dmz-gw (as long as Squid is installed before the agent), and the squid decoder is built into Wazuh. The built-in rules only alert on error codes, so allowed requests would stay at level 0 (archives only, 30 days, no `rule.*` fields); [`squid/manager-squid-rules.xml`](squid/manager-squid-rules.xml) lifts them to level 3 (rule 100800) so every request is in the alerts index for 180 days.

The **DNS pipeline is documented in full below** (it's the most involved, with a sidecar daemon). ModSecurity, fail2ban, maintenance, and Discord each get a short section further down pointing at their snippet files, whose header comments carry the detailed rationale.

## Folder layout

Snippets are grouped one folder per pipeline, plus a shared `manager/` +
`integrations/`, and the per-host `sidecar/` daemons:

```
wazuh/
├── dns/           manager-rules.xml + pihole-agent.localfile.xml
├── modsec/        manager-modsec-rules.xml + vault-modsec-agent.localfile.xml
├── fail2ban/      manager-fail2ban-decoder.xml + manager-fail2ban-rules.xml + fail2ban-agent.localfile.xml
├── maintenance/   manager-maint-rules.xml + vault-maint-agent.localfile.xml (Vault VM); manager-host-maint-rules.xml + host-maint.localfile.xml + logrotate-maint-status (every other host)
├── dpkg/          manager-dpkg-decoder.xml + manager-dpkg-rules.xml   (no agent file: /var/log/dpkg.log is a default localfile)
├── squid/        manager-squid-rules.xml   (no agent file: the agent installer finds Squid's access.log)
├── opnsense/      README.md + rsyslog-opnsense.conf + logrotate-opnsense + manager-opnsense-localfile.xml + manager-opnsense-rules.xml + manager-opnsense-health-rules.xml   (no agent: OPNsense sends syslog)
├── pve-health/    pve-health.localfile.xml (pve-home agent) + manager-pve-health-rules.xml   (the script, timer and logrotate are in ../proxmox/)
├── unifi/         README.md + rsyslog-unifi.conf + logrotate-unifi + manager-unifi-localfile.xml + unifi_decoders.xml + unifi_rules.xml + unifi_rules_override.xml + unifi-wifi-names.json.example   (the controller sends CEF syslog, the access points plain syslog; decoders + rules by ph0tacular/unifi-wazuh, plus our own rules)
├── manager/       manager-global.snippet.xml (logall_json) + vulnerability-detection.snippet.xml (CVE feed once a day)   (manager-wide, not pipeline-specific)
├── integrations/  custom-discord.py + manager-discord-integration.xml + discord-webhooks.json.example
├── retention/     ism-delete-30d.json + ism-delete-180d.json + wazuh-log-cleanup.{sh,service,timer}   (manager host)
├── scripts/       main.sh + root_crontab.txt   (manager host: nightly apt full-upgrade, logs to TrueNAS, reboot only if required); upgrade-wazuh.sh (Wazuh upgrade in one run: server, then the agents remotely, see UPGRADE.md)
├── shutdown/      after-indexer.conf   (manager host: systemd drop-in, indexer starts first and stops last)
├── UPGRADE.md     step-by-step Wazuh upgrade: manager host first, then the agents (all packages are apt-held)
└── sidecar/
    ├── pihole/    pihole-ftl-tail.py + .service        (installs on dmz-gw)
    └── vault/     modsec-tail.py + .service + known-attacks.json   (installs on the Vault VM)
```

Convention: `manager-*.xml` append to the **manager**'s `local_rules.xml` /
`local_decoder.xml` / `ossec.conf`; `*-agent.localfile.xml` append to the
relevant **agent**'s `ossec.conf`; `sidecar/<host>/` files install under
`/usr/local/sbin/` + `/etc/systemd/system/` on that host. None of the XML
files are drop-in replacements, they're snippets to merge into stock Wazuh
config.

---

## DNS visibility (Pi-hole FTL)

This routes the Vault VM's DNS through dmz-gw's Pi-hole (a Pi-hole of its own, in its own VLAN, see [`../dmz-gw/README.md`](../dmz-gw/README.md)), tails Pi-hole's FTL SQLite database with a small sidecar daemon, and ships structured per-query events into Wazuh. Until 2026-11-28 the same setup ran on the LAN Pi-hole VM.

It is the successor to two earlier iterations:

1. The original "dnsproxy on the proxy-home VM" setup (the former Squid VM, since merged into the LAN Pi-hole VM, whose Squid then moved to dmz-gw), retired when DNS visibility moved up the stack into Wazuh.
2. The first "Wazuh on Pi-hole's text log" iteration, retired because Pi-hole's dnsmasq text log emits four-plus different syntactic patterns for "this query was blocked" depending on the source (gravity adlist, manual exact-deny, regex, blocked-upstream-NULL, externally-blocked NXDOMAIN, ...). Building decoder regex that catches them all and stays correct across Pi-hole versions was whack-a-mole. The current FTL-DB approach reads Pi-hole's normalized `status` integer column instead.

## Why this exists

Two things the Vault VM gets out of this:

1. **Visibility**: every DNS query the VM makes (Let's Encrypt endpoints, Cloudflare tunnel, CrowdSec hub, apt mirrors, the Vaultwarden domain itself, Wazuh feeds) shows up as a Wazuh alert in the dashboard, scoped to the Vault VM's source IP, with full per-query metadata (qtype, query, status, blocked-or-not). If the host gets compromised and starts phoning home, the resolution attempt is captured before egress even tries.
2. **DoH-encrypted upstream**, through Pi-hole's `adguard/dnsproxy` sidecar to Quad9 (which also refuses known-malicious domains). Same upstream encryption story as the old dedicated-DoH-gateway setup, no plaintext DNS leaves the house.

Unexpected-domain alerting is already handled: the Vault VM resolves through dmz-gw's Pi-hole, whose Default group (the Vault VM is its only client) has a `.*` deny-regex + allowlist, so any non-allowlisted lookup comes back `status=blocked-regex`, fires rule 100252, and pings #dns. That subsumes the "allowlist-anomaly" feature originally sketched for a Wazuh integrator; see `vaultwarden/ideas.md` idea #7 Phase C.

## Architecture

```
Vaultwarden VM (192.168.50.3, VLAN-DMZ)
  /etc/resolv.conf -> 192.168.55.2 (from the VLAN-DMZ DHCP)
              │
              │  UDP/53 (VLAN-DMZ -> DMZGW; OPNsense pass rule)
              ▼
dmz-gw VM (192.168.55.2, VLAN-DMZGW)
  ├─ pihole-FTL (dnsmasq, rootless Podman as poduser)
  │     writes /etc/pihole/pihole-FTL.db (SQLite, host bind mount via dmz-gw/docker-compose.yml)
  │
  ├─ adguard/dnsproxy (sidecar, DoH upstream to Quad9)
  │
  ├─ pihole-ftl-tail.py (this folder's sidecar daemon, systemd-managed)
  │     polls FTL DB every 10s, filters to Vault VM client
  │     emits one JSON line per query to /var/log/vault-dns/events.log
  │     fields: srcip, qtype, query, status (label), status_code (int), blocked (bool), forward
  │     /etc/logrotate.d/vault-dns rotates daily, keeps 14 compressed
  │
  └─ wazuh-agent
        tails /var/log/vault-dns/events.log (structured JSON, per-query)
              │
              │  encrypted to manager
              ▼
wazuh-home (manager)
  ├─ built-in JSON decoder auto-extracts every key from the JSON lines into data.*
  ├─ rule 100250 level 0  (every Vault DNS event, archived; discriminated by event_type=vault_dns)
  ├─ rule 100251 level 3  (resolved query: forwarded / cached / etc)
  ├─ rule 100252 level 6  (Pi-hole's allowlist policy denied: gravity, regex, exact deny, CNAME variants)
  └─ rule 100253 level 4  (upstream returned non-answer: NULL / NXDOMAIN / NODATA, e.g. a domain Quad9 blocks as malicious, or one with no A record)
```

## Files in this folder

| File | Where it goes | What it does |
|------|---------------|--------------|
| `sidecar/pihole/pihole-ftl-tail.py` | Install at **dmz-gw** `/usr/local/sbin/pihole-ftl-tail.py` | The daemon. Reads Pi-hole's FTL DB, emits structured JSON events. ~360 lines, stdlib only |
| `sidecar/pihole/pihole-ftl-tail.service` | Install at **dmz-gw** `/etc/systemd/system/pihole-ftl-tail.service` | Systemd unit running the daemon as root with hardening (`ProtectSystem`, `RestrictAddressFamilies=AF_UNIX`, etc.) |
| `dns/pihole-agent.localfile.xml` (dmz-gw's deployed copy: [`../dmz-gw/agent-localfile.xml`](../dmz-gw/agent-localfile.xml)) | Append to a `<ossec_config>` block in **dmz-gw** `/var/ossec/etc/ossec.conf` | Tells the Wazuh agent to tail the sidecar's `/var/log/vault-dns/events.log` (JSON format) |
| `manager/manager-global.snippet.xml` | One-line addition inside the `<global>` block in **wazuh-home** `/var/ossec/etc/ossec.conf` | Enables `logall_json` so level-0 events (rule 100250 base) land in `archives.json` and are searchable. Optionally pair with `archives.enabled: true` in `/etc/filebeat/filebeat.yml` to also expose them as `wazuh-archives-4.x-*` in the dashboard (deploy step 5; off on `wazuh-home` since 2026-12-13) |
| `manager/vulnerability-detection.snippet.xml` | Replaces the `<vulnerability-detection>` block in **wazuh-home** `/var/ossec/etc/ossec.conf` | CVE feed update every 24h instead of the 60m default, see [Vulnerability detection: feed once a day](#vulnerability-detection-feed-once-a-day-manager-host) |
| `dns/manager-rules.xml` | Append inside **wazuh-home** `/var/ossec/etc/rules/local_rules.xml` | Four-rule chain: 100250 (archive base) + 100251 (resolved) + 100252 (Pi-hole policy block) + 100253 (upstream no-answer) |

These are reference snippets, not deployable files. The actual files on each VM (`ossec.conf`, `local_rules.xml`) carry stock Wazuh content that we don't replace; we only append our additions. Exception: the sidecar script + systemd unit get installed verbatim under `/usr/local/sbin/` and `/etc/systemd/system/` respectively.

The Pi-hole regex allowlist that pairs with this stack lives at [`dmz-gw/vault_domains_allow_dns.txt`](../dmz-gw/vault_domains_allow_dns.txt), next to the Pi-hole that uses it. It's not in this folder because it isn't really Wazuh config; Wazuh just observes the result. See `vaultwarden/docs/egress.md` § "DNS-layer allowlist for the Vault VM (Pi-hole Default group)" for the deploy procedure.

There is **no** `manager-decoder.xml` in this folder. The previous text-log pipeline used a custom dnsmasq decoder; the current FTL-DB pipeline uses Wazuh's built-in JSON decoder, which auto-extracts every JSON key into `data.*` fields. No custom decoder needed.

## Apply order

### 1. Confirm the Pi-hole compose has the FTL DB bind mount

The sidecar reads the DB on the **host** at `/home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db`, which is the bind-mount target of the container's `/etc/pihole` in [`../dmz-gw/docker-compose.yml`](../dmz-gw/docker-compose.yml). If your compose uses a different path, update `FTL_DB` near the top of `pihole-ftl-tail.py`.

Quick check:

```bash
sudo ls -la /home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db
sudo sqlite3 -readonly /home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db \
  "SELECT count(*) FROM queries WHERE timestamp > strftime('%s','now','-1 hour')"
```

If the count returns a positive number, the DB is reachable and writing (`sudo apt install sqlite3` first if the command is missing).

### 2. Install the sidecar on dmz-gw

```bash
# create the log + state dirs (the script creates them too, but doing
# it explicitly lets logrotate's `create` directive find correct
# parents on day one)
sudo mkdir -p /var/log/vault-dns /var/lib/pihole-ftl-tail
sudo chown root:root /var/log/vault-dns /var/lib/pihole-ftl-tail
sudo chmod 0750      /var/log/vault-dns /var/lib/pihole-ftl-tail

# from the repo working copy on dmz-gw (or scp the two files
# over)
sudo install -m 0755 sidecar/pihole/pihole-ftl-tail.py     /usr/local/sbin/pihole-ftl-tail.py
sudo install -m 0644 sidecar/pihole/pihole-ftl-tail.service /etc/systemd/system/pihole-ftl-tail.service

sudo systemctl daemon-reload
sudo systemctl enable --now pihole-ftl-tail

# verify the daemon is running and emitting
sudo systemctl status pihole-ftl-tail
sudo journalctl -u pihole-ftl-tail -n 20
sudo tail -f /var/log/vault-dns/events.log
```

Set up logrotate (repo copy: [`../dmz-gw/logrotate-vault-dns`](../dmz-gw/logrotate-vault-dns)):

```bash
sudo apt install -y logrotate    # if not already installed
sudo nano /etc/logrotate.d/vault-dns
# paste dmz-gw/logrotate-vault-dns

# verify it parses cleanly (dry-run, no actual rotation)
sudo logrotate -d /etc/logrotate.d/vault-dns
```

The daily run is invoked automatically by Debian's `/etc/cron.daily/logrotate` or systemd's `logrotate.timer`; nothing extra to schedule.

If you do an `nslookup github.com` from the Vault VM, a JSON line should appear in `/var/log/vault-dns/events.log` within 10 seconds. Each line looks like:

```json
{"event_type":"vault_dns","ts":"2026-05-01T20:27:04+02:00","pi_id":1234567,"srcip":"192.168.50.3","qtype":"A","qtype_code":1,"query":"github.com","status":"forwarded","status_code":2,"blocked":false,"forward":"127.0.0.1#5335"}
```

### 3. Wire the Wazuh agent on dmz-gw

Append the `<ossec_config>` block from `dns/pihole-agent.localfile.xml` to `/var/ossec/etc/ossec.conf` (the agent merges multiple `<ossec_config>` blocks at the top level). Restart:

```bash
sudo systemctl restart wazuh-agent
sudo grep "vault-dns-events" /var/ossec/logs/ossec.log | tail
# expect: Analyzing file: '/var/log/vault-dns/events.log'
```

### 4. Apply the manager-side rules

On `wazuh-home`:

```bash
# enable archive logging on the manager (only if you haven't already; check first)
sudo grep logall_json /var/ossec/etc/ossec.conf
# if missing, add <logall_json>yes</logall_json> inside <global>; see manager/manager-global.snippet.xml

# install the rules
sudo nano /var/ossec/etc/rules/local_rules.xml
# append the contents of dns/manager-rules.xml (the <group name="dns,pihole,vaultwarden"> block)

# validate before reloading; analysisd -t parses without starting the daemon
sudo /var/ossec/bin/wazuh-analysisd -t

# if clean, restart the manager
sudo systemctl restart wazuh-manager
```

### 5. Archives ingestion in filebeat (optional, off on wazuh-home)

The `<logall_json>yes</logall_json>` setting from step 4 only writes to `/var/ossec/logs/archives/archives.json` on disk. To also see archives in the Wazuh dashboard's `wazuh-archives-4.x-*` index (so you can pivot to rule 100250 events without `grep`-ing the file by hand), filebeat's wazuh archives module needs enabling.

**Off on `wazuh-home` since 2026-12-13.** It was on from the start, then turned out to be the indexer's biggest disk writer while hunting down the Proxmox NVMe wear: on 2026-12-12 the archives index took 54k of the 128k events indexed in one afternoon and got rewritten 816 MB by segment merges to hold 141 MB. And nothing in daily use read it: the Discord links open the alert in `wazuh-alerts-*`, and the ModSecurity lookup commands grep BunkerWeb's own logs on the Vault VM. `logall_json` stays on, so every event is still in the daily files (30 days, see [Retention](#retention-and-indexer-sizing-manager-host)); search them with `zgrep` instead, e.g. the rule 100250 catch-all events:

```bash
sudo zgrep -h '"id":"100250"' /var/ossec/logs/archives/*/*/ossec-archive-*.json{,.gz} | jq -c '{timestamp, agent: .agent.name, data}'
```

To turn it on (or back on):

```bash
sudo nano /etc/filebeat/filebeat.yml
```

Find the `filebeat.modules:` section and flip `archives.enabled` from `false` to `true`:

```yaml
filebeat.modules:
  - module: wazuh
    alerts:
      enabled: true
    archives:
      enabled: true     # was false
```

```bash
sudo systemctl restart filebeat
```

Within ~10s the `wazuh-archives-4.x-*` index pattern appears in the dashboard's data-source picker. Filter `rule.id : "100250"` to find catch-all events.

**Trade-off**: enabling this roughly doubles the indexer's write rate (every decoded event now also lands in `wazuh-archives-*`, on top of `wazuh-alerts-*`). Worth it for the visibility on rule 100250 plus general manager-side observability (agent disconnect events, FIM scans, internal Wazuh chatter that doesn't normally trip a rule). Plan to set up ILM or manual index pruning so the indexer doesn't fill up over time.

If you'd rather skip this step, the alternative is to bump rule 100250's level from 0 to ~5 in `dns/manager-rules.xml`. Then catch-all events fire alerts directly into `wazuh-alerts-*`, no archives ingestion needed. Less infrastructure but only DNS-event visibility, not the broader Wazuh stream.

### 6. Network plumbing

- **OPNsense rule**: pass the Vault VM -> `DMZGW` (`192.168.55.2`) on TCP+UDP port 53 (on VLAN-DMZ), and dmz-gw's UFW allows 53 from the Vault VM. Without these the Vault VM's queries never reach Pi-hole and the alerts will be empty.
- **Vault VM DNS**: `192.168.55.2` as the only DNS server in the VLAN-DMZ DHCP scope, so `/etc/resolv.conf` gets it on every lease (or set it statically on the VM).

### 7. Verify end-to-end

```bash
# from the Vault VM
nslookup github.com 192.168.55.2      # on the allowlist, resolves normally -> rule 100251
nslookup example.com 192.168.55.2     # not on the allowlist, the .* deny regex -> rule 100252
# rule 100253 (upstream no-answer) only fires for an allowlisted name Quad9 doesn't answer: no easy test

# on wazuh-home
sudo tail -f /var/ossec/logs/alerts/alerts.json \
  | jq -r 'select(.rule.id=="100251" or .rule.id=="100252" or .rule.id=="100253") | "\(.timestamp) [\(.rule.id)] \(.data.qtype) \(.data.query) \(.data.status)"'
```

Within a couple of seconds you should see one alert per qtype (most domains query both A and AAAA in parallel) with the right rule.id depending on whether the query resolved or was blocked.

If you enabled archives ingestion in step 5, you can also pivot in the Wazuh dashboard:

- `wazuh-alerts-4.x-*` index, filter `rule.id : "100251" or rule.id : "100252" or rule.id : "100253"`: per-query alerts.
- `wazuh-archives-4.x-*` index, filter `rule.id : "100250"`: catch-all events (uncategorized status codes, malformed events, etc.). Should normally be empty; non-empty = something needs investigating.

## Migration from the previous text-log pipeline

If you previously deployed the text-log decoder + rule chain (`pihole-dnsmasq-query`, `pihole-dnsmasq-blocked`, rules 100190 / 100195 / 100200 / 100210), retire them after verifying the new pipeline works.

**Steps to clean up:**

On the **host that runs the Pi-hole** (historical: the LAN Pi-hole VM), edit `/var/ossec/etc/ossec.conf` and remove any old `<localfile>` blocks for `/var/log/pihole/pihole.log` and `/var/log/pihole/FTL.log` (both are gone now since the host bind mount of `/var/log/pihole` was dropped from `pihole/docker-compose.yml` along with the text-log pipeline). Restart the agent.

On **wazuh-home**, edit `/var/ossec/etc/decoders/local_decoder.xml` and remove the two custom decoders:

```
<decoder name="pihole-dnsmasq-query">...
<decoder name="pihole-dnsmasq-blocked">...
```

Then edit `/var/ossec/etc/rules/local_rules.xml` and remove the four old rules:

```
<rule id="100190" ...>  (DNS query base, level 0)
<rule id="100195" ...>  (gravity blocked base, level 0)
<rule id="100200" ...>  (Vault VM query, level 3)   <-- repurposed below
<rule id="100210" ...>  (Vault VM blocked correlation, level 6)
```

If you want to keep rule ID 100200 for backward compatibility (e.g. saved dashboards), the new rule chain uses 100250 / 100251 / 100252 / 100253 instead, so 100200 is free to retire.

Validate + restart the manager:

```bash
sudo /var/ossec/bin/wazuh-analysisd -t
sudo systemctl restart wazuh-manager
```

## Operational notes

- **Start-from-now on first run**: the sidecar's first invocation skips the FTL DB's historical backlog (could be weeks of queries) by starting from `MAX(id)`. Subsequent runs use the persisted `last_seen_id` from `/var/lib/pihole-ftl-tail/last_seen_id`. If you ever want to backfill a chunk of history, stop the daemon, edit the state file to a lower id, restart.
- **logall_json disk usage**: `archives.json` grows fast (one line per decoded event, all clients on the LAN if you have other localfiles tailing). The default `/etc/logrotate.d/wazuh` config handles it, but worth a `du -sh /var/ossec/logs/archives/` after the first week to confirm.
- **wazuh-archives-* index growth**: with archives ingestion enabled (step 5), the indexer also accumulates a parallel index for every decoded event. Wazuh deletes nothing by default; the retention policies in [Retention and indexer sizing](#retention-and-indexer-sizing-manager-host) cap archives at 30 days.
- **Vault VM IP is hardcoded** in two places: `CLIENT_FILTER` near the top of `pihole-ftl-tail.py` (filters at SQL level so non-Vault events don't even hit the JSON log), and `<srcip>` in rules 100251 / 100252 / 100253 (defense-in-depth; catches a misconfiguration where the SQL filter got changed). Pin a static lease in DHCP or set a static IP on the VM to avoid drift.
- **Pi-hole policy**: dmz-gw's Pi-hole serves only the Vault VM, so the allowlist + `.*` deny live on its **Default group** with **no adlists** (the default adlist removed). See `vaultwarden/docs/egress.md` § "DNS-layer allowlist for the Vault VM (Pi-hole Default group)".
- **Status code → label drift**: Pi-hole's FTL enum (`STATUS_LABELS` in the script) can shift across major versions. If you see events with `status=status-N` (raw integer fallback), Pi-hole emitted a code we don't have a label for; add it to the dict and restart the sidecar. The data is never lost: `status_code` is always the raw integer.
- **logrotate**: handled by `/etc/logrotate.d/vault-dns` on dmz-gw, repo copy [`../dmz-gw/logrotate-vault-dns`](../dmz-gw/logrotate-vault-dns) (also in `vaultwarden/docs/logging.md` § "Log Rotation → dmz-gw VM"). Daily rotation, keep 14 compressed, `copytruncate` so the Wazuh agent's open fd stays valid across rotations. Picked up automatically by Debian's daily `logrotate` cron / systemd timer; nothing extra to schedule.

## ModSecurity events (BunkerWeb WAF)

BunkerWeb's `modsec_audit.log` is JSON, but Wazuh's JSON decoder collapses its `messages[]` array (where the matched rule IDs / severities live) into one opaque string. So a sidecar on the **Vault VM** flattens each transaction into one clean line first.

- `sidecar/vault/modsec-tail.py` , tails `/srv/bw-logs/modsec_audit.log` and `/srv/bw-logs/error.log`, emits flat events (`srcip`, `method`, `path`, `http_code`, `engine`, `rule_ids`, `anomaly_score`, `band`, `hostname`, `attacks`, `rule_msgs`, `matched_in`, `unique_id`, `blocked`, `client_name`, `client_version`, `user_agent`, plus the full record, see below) to `/var/log/modsec-events/events.log`. Runs as a dedicated unprivileged **`modsectail`** user (least privilege on the crown-jewels VM; the Pi-hole sidecar runs as root only because it reads a DB owned by poduser's container user on a less-sensitive box). Byte-offset state for gap-free resume, IPv4/IPv6, stdlib only, no shell-out.
- `sidecar/vault/modsec-tail.service` , hardened systemd unit.
- `modsec/vault-modsec-agent.localfile.xml` , agent tails the events log.
- `modsec/manager-modsec-rules.xml` , rules 100300 (base, L0) / 100301 (band=none, L3) / 100302 (band=low|mid, L7) / 100303 (band=high, L11) / 100304 (response flagged, `outbound_score` > 0, L12) / 100305 (a real Bitwarden client blocked, L12); and for `bw_deny` events 100320 (base, L0) / 100321 (every plugin denial, L3, no Discord).

Tiering is by **CRS anomaly score** (rule 949110's "Total Score: N"), NOT http_code, which is backwards here: the heaviest multi-vector attacks hit `POST /` and return 404 while harmless missing-UA scans return 403. Discord gets exactly three kinds of message, all with an @ (see **Only what needs you** below). **100304**: CRS's response-side rules (95x) flagged what Vaultwarden or the apex site **sent back** as a possible leak (SQL error, stack trace, directory listing), and rule 959100 blocked that response. `SecResponseBodyAccess` is On in BunkerWeb, and none had fired in the kept audit logs as of 2026-10-17, so one is either a real leak or a false positive breaking a real client. The message gets its own 🔥 title and an **Outbound score**. **100305**: a blocked request from an official Bitwarden client. The sidecar sets `blocked=yes` only when the engine is On and a verdict rule fired (949110 / 959100 / 200002), and copies the `Bitwarden-Client-Name` / `-Version` headers every official client sends on API calls (scanners don't) into `client_name` / `client_version`. Both together = a real user's save / sync / login just failed, almost always a false positive (the 2026-10-21 `932125` one was only found because someone said so). Posted with an @, at most once an hour per source IP + request (item UUIDs collapsed) + rules, so a client stuck retrying can't flood the channel. The header is spoofable, but the worst a spoofer gets is a ping. On the dashboard, `data.client_name:* and data.blocked:yes` lists every real-client block, and `data.client_name` / `data.user_agent` filter any modsec event by client. Below `high`, other blocked requests stay off Discord on purpose: two weeks of data (2026-10) had ~1,000 low/mid blocks, all scanners, and not one false positive on Vaultwarden's own `/api/` paths. Works identically before and after the engine flip (`DetectionOnly` -> `On`); the `engine` field rides along so the alert reads "would block" vs "blocked". Full rationale in the file headers.

**Only what needs you (since 2026-11).** The three ModSecurity messages, all to the `modsec` webhook, all with an @:
1. 🛑 **100305**, a real Bitwarden client was blocked: probably a false positive to fix.
2. 🔥 **100304**, a response looked like a leak.
3. 🆕 **any modsec event nobody has named yet** (100301-100303, any score since 2026-11-18; it was score ≥ 30 only before): `known_attack` is empty. So the modsec integration block takes level 3+, not 11+. Send it over and add it to the table below; from then on that attack stays in Wazuh only. One ping per new attack, not per request: the same set of detection rules is muted for 6 hours (`MODSEC_NEW_MUTE_SECONDS`), so a campaign from 50 IPs is one message.

A named attack posts nothing, whatever its score. Seven days of real traffic (2026-11-11..18) explain why: everything was blocked, nearly all of it was bots scanning for software this server doesn't run (Next.js, Vite, WordPress, PHP), and the only family that even reached score 30 was React2Shell, a Next.js exploit with nothing to hit here. Those messages had nothing to act on. Everything stays in Wazuh: `data.known_attack:*` for the named ones, `data.known_cve:*` for the ones with a CVE.

**Known attacks.** `sidecar/vault/known-attacks.json`, installed at `/etc/modsec-tail/known-attacks.json` on the Vault VM, is the table of attacks already seen and named. The sidecar checks every modsec event against it (the body with `\uXXXX` / `\xNN` escapes undone, since attackers escape `__proto__` and friends to dodge exactly this kind of match) and sets `known_attack` (e.g. `React2Shell probe`, `Next.js middleware bypass`, `Secret-file scan`) and `known_cve`. It re-reads the file whenever it changes, so adding an entry needs no restart (the journal says `N known attacks loaded`; a broken edit is logged and keeps the previous table). An entry is a name, an optional CVE, and substring / regex conditions on the method, path, query, body, headers or matched rules; the file's own `_readme` has the format. First match wins, so specific exploits sit above the generic scan categories, and those generic ones refuse to match when the request carries an RCE / SQLi / XSS-type attack, so a real attack on a `.php` path still counts as new. The table was built from that week of traffic: four React2Shell variants (the `safe_check` and `$((41*271))` probes, a secret dump via `/proc/self/environ`, an obfuscated `eval` dropper), the Next.js middleware bypass (CVE-2025-29927, `x-middleware-subrequest`), the Vite dev-server file read (CVE-2025-30208, `/@fs/...?raw??`), the Vite RSC source-map read, a Dolibarr file read, WordPress XML-RPC, AI-agent config scans (`/.claude/`, `/.cursor/`), secret-file scans (`.env`, `.git`, cloud keys) and PHP webshell scans, plus a few well-known ones marked "not seen yet" (Log4Shell, Shellshock, Spring4Shell, PHPUnit, ThinkPHP, the Apache traversal). Added from the first day of 🆕 pings (2026-11-18): React2Shell with escaped JSON keys and with a gzip-compressed body (both WAF evasion, same campaign), a WordPress REST batch SQLi, a Go-client binary POST probe that rotates content types, and the RootEvidence research scanner. Each event also gets `via_cf_worker`: some scanners come through Cloudflare Workers (`cf-worker: <name>.workers.dev`), so their `srcip` is Cloudflare's, not theirs.

**Unusual requests** are never named, so they always ping, with their own mute: more than 100 characters of `../` in a row (`ODD_CHAIN` in `modsec-tail.py`, normal scans use a few dozen). The message has a second line that says so. Patterns in `known-attacks.json` need an upper limit for the same reason (`[./]{0,40}`, not `[./]*`): without one, a long enough request keeps the script busy for hours.

**What the attacker tried.** Under the title, one line says who stopped the request: `✅ Blocked by ModSecurity`, `✅ Denied by dnsbl: ...` (a BunkerWeb plugin got there first, from the sidecar's `denied_by`), or `⚠️ NOT blocked (DetectionOnly)`. Below the request:
- **Attack types**, in words, from the CRS `attack-*` tags (e.g. *Path traversal / file access · Remote command execution*).
- **Payload** (100303 / 100304), in a code block, two parts:
  - **flagged**: each fragment a rule caught next to what that rule means (`__proto__ → JavaScript Prototype Pollution`), at most 4 lines. The SQL-injection rules (942xxx) mostly react to quoting in JSON bodies, so when other families fired too they collapse to one `+ N SQL-injection heuristics` line.
  - **sent**: the variable most rules matched in, with its content (150 chars).

  ModSecurity's own `\"` escaping is undone, backticks and control characters are neutralised, `MATCHED_VARS:*` / `TX:*` are left out (CRS bookkeeping). "sent" picks its variable by vote, because ModSecurity's "found within VAR: value" can print a chained rule's value next to the wrong variable name.
- **Rule** (100305, a real client blocked): `932125 in ARGS:path`, the rule and variable only. The values there are a real user's request, which stays out of Discord. That's enough to write the exclusion.

The Audit ID and the rule count are in the footer, and the title links to the alert with everything else. Alerts from before the sidecar shipped `matches` fall back to a **Where** list of variable names. When the attack has a name (only possible on 100304 / 100305), a second line under the title says so: `Known attack: React2Shell probe (CVE-2025-55182)`.

**The full record is in Wazuh (since 2026-11).** Every modsec event carries the whole audit record, unredacted. Wazuh counts as a trusted store here: on a real-client false positive that includes the bearer token, cookies and login body, which is accepted.
- **Request:** `uri` / `query`, `http_version`, `client_port`, `host_port` / `listener` (https / http), `interrupted`.
- **Headers:** `header_names` (in the order sent, a good tool fingerprint), the common headers as their own fields (`accept`, `accept_encoding`, `accept_language`, `referer`, `origin`, `content_type`, `content_length`, `connection`), and all of them in `req_headers`.
- **Body:** `req_body` (capped at 16 KB) and `req_body_len`.
- **Response:** `resp_headers` (empty values dropped), `resp_content_type`, `resp_content_length`.
- **Rules:** `severities` / `max_severity`, `paranoia_levels`, `capec`, `rule_files`, `matched_data` (the full text), `matches` (one readable line per rule).
- **Versions:** `modsec_version`, `crs_version`.
- **`raw`:** the whole transaction as one JSON string.

Headers are one string, never one field per header name: names are attacker-chosen, and one field per name would blow the indexer's field limit. The finished alert has to stay under 64 KB, or wazuh-integratord skips it (`Overlong JSON alert` in `ossec.log`) and nothing reaches Discord. Every event is in the alert twice (`data` and `full_log`), so a line may only be about half of that. If a record is bigger, the sidecar drops `raw` first, then trims the body and headers; `raw_bytes` keeps the original size.

**Who actually denied it.** The sidecar also tails `error.log` for BunkerWeb's `[ACCESS] denied access from <plugin> : <reason>` lines. A modsec event whose request a plugin denied gets `denied_by` / `deny_reason` (e.g. a `/.env` probe with `blocked=no` but a 403: CRS only scored it, `dnsbl` denied it). The audit record doesn't carry nginx's connection id, so the match is on IP + method + URI within 5 s. Each denial is also its own `bw_deny` event (rules 100320 / 100321, level 3, no Discord), including denials of requests that never tripped a CRS rule. `data.denied_by:*` on the dashboard shows what each layer catches.

**Seeing it on the VM.** Every event has `lookup` and `lookup_safe`: one-line shell commands that print this request's lines from `modsec_audit.log` (through `jq`), `error.log` (one `[field]` per line) and `access.log` (same IP, same minute), each in its own section. Copy the value from the event and paste it on the Vault VM. `lookup_safe` masks IPs, strips query strings, and hides auth / cookie headers, bodies and matched data, for when the output gets pasted somewhere. Both only find something while the logs exist (BunkerWeb rotates bw-logs daily and keeps 14 days). The ids and the IP spliced in are checked against strict patterns first, so an odd value can't turn into shell syntax. (Until 2026-12-24 that wasn't true for `bw_deny` events: a crafted `Referer` could put shell code where the IP goes. Don't paste a `lookup` from a `bw_deny` event older than that.) By hand:

```bash
sudo zgrep -hF '<Audit ID>' /srv/bw-logs/modsec_audit.log* | jq .
sudo zgrep -hF '<Audit ID>' /srv/bw-logs/modsec_audit.log* | jq '.transaction.messages[] | {message, data: .details.data}'   # just what matched
```

## fail2ban bans (all hosts)

Every host runs an sshd jail on its real SSH port (the Proxmox host too, since 2026-11-29, and the UniFi controller since 2026-11-30, both with rsyslog for `/var/log/auth.log`), and every agent tails its own `/var/log/fail2ban.log` (the manager in its own `ossec.conf`). The manager decodes it and rule 100401 fires on a ban. One channel, #fail2ban in the General category, for all of them; the message's Agent field says which host banned.

Test without locking anyone out: on any host, `sudo fail2ban-client set sshd banip 192.0.2.1` (a documentation address) → one #fail2ban message; then `sudo fail2ban-client set sshd unbanip 192.0.2.1`. A real one: three SSH logins as a user that doesn't exist (`ssh -o PubkeyAuthentication=no -o BatchMode=yes testuser@<host>`) within 10 minutes, from an address you can afford to have banned for an hour (a VPN).

- `fail2ban/fail2ban-agent.localfile.xml` , the `<localfile>` (add to every agent).
- `fail2ban/manager-fail2ban-decoder.xml` , custom `fail2ban-file` decoder. The **built-in** fail2ban decoder only handles syslog-delivered fail2ban (`program_name=fail2ban`); this stack tails the dedicated log, whose lines the built-in doesn't match (confirmed via `wazuh-logtest`). The prematch anchors on the `[pid]: LEVEL [jail]` structure, NOT the word "fail2ban", which the syslog pre-decoder strips as the program token. Captures jail / `f2b_action` / srcip (IPv4 + IPv6). It's `f2b_action` not `action` because `action` is a reserved Wazuh static field that a rule can't match with `<field>`.
- `fail2ban/manager-fail2ban-rules.xml` , 100400 (base, L0) / 100401 (ban, L10).

Discord fires on every ban (100401).

## Config files kept by upgrades (dpkg, all hosts)

The nightly update scripts (every host except the Proxmox host, which only checks) upgrade with dpkg's `--force-confdef --force-confold`: when a package ships a new version of a config file that was edited locally (`squid.conf`, `sudoers`, ...), dpkg keeps ours and saves the package's version next to it as `<file>.dpkg-dist`, instead of stopping at its keep-or-replace prompt. dpkg logs each such decision to `/var/log/dpkg.log`:

```
2026-10-10 04:20:01 conffile /etc/squid/squid.conf keep
```

Every agent already tails `/var/log/dpkg.log` (the agent installer adds it), so only manager config is needed:

- `dpkg/manager-dpkg-decoder.xml` , `dpkg-conffile`, a child of Wazuh's built-in `windows-date-format` decoder (which only recognises the timestamp), extracting `dpkg_conffile` and `dpkg_decision`.
- `dpkg/manager-dpkg-rules.xml` , 100600 (base, L0, any decision) + 100601 (`keep`, L7).
- `integrations/manager-discord-integration.xml` , the `rule_id 100601` block; `custom-discord.py` posts "📝 Upgrade kept a local config file" with host, file and the `diff` command to compare, to #config-files with an @ (webhook key `conffile`; until that key is in `discord-webhooks.json` it falls back to #maintenance).

Test before restarting: `sudo /var/ossec/bin/wazuh-logtest`, paste the sample line above, expect phase 2 `dpkg_conffile: '/etc/squid/squid.conf'`, `dpkg_decision: 'keep'` and phase 3 rule `100601`.

## Firewall blocks (OPNsense, syslog)

OPNsense has no Wazuh agent; it sends its packet-filter log (`filterlog`) to wazuh-home over syslog, UDP 514. **rsyslog** on wazuh-home receives it, not Wazuh: it keeps only the lines with the Vault VM as source or destination and drops the rest of the network's traffic before Wazuh sees it (every syslog line `wazuh-remoted` receives would land in the archive whatever the rules say, so the filter has to sit in front). The manager then tails rsyslog's file. Wazuh's built-in `pf` decoder parses OPNsense's filterlog CSV (`action`, `srcip`, `dstip`, `srcport`, `dstport`, `protocol`), and built-in rule **87701** ("pfSense firewall drop event") fires on every block. Two child rules keep the ones involving the Vault VM:

- `opnsense/rsyslog-opnsense.conf` , `/etc/rsyslog.d/10-opnsense.conf`: UDP 514 listener, only OPNsense's IP, only `filterlog` lines containing `,192.168.50.3,`, written to `/var/log/opnsense/vault-filter.log`. Its header has the install commands and the OPNsense-side settings: System → Settings → Logging → Remote, UDP(4), application **filter (filterlog)** only, RFC5424 off; Firewall → Settings → Advanced → log the default block rules.
- `opnsense/logrotate-opnsense` , `/etc/logrotate.d/opnsense`, daily, 7 kept.
- `opnsense/manager-opnsense-localfile.xml` , the manager's `<localfile>` for that file.
- `opnsense/manager-opnsense-rules.xml` , 100700 (blocked **from** 192.168.50.3, L8: the VM tried to reach something its DMZ rules don't allow, such as the internet directly instead of through Squid) and 100701 (blocked **to** 192.168.50.3, L8).
- `integrations/manager-discord-integration.xml` , the `rule_id 100700,100701` block. `custom-discord.py` posts to #firewall: from / to / protocol / interface, with the remote side's country.

One blocked TCP connect logs several lines (SYN retries) and a scan logs hundreds, so the script posts **once per src → dst:port/proto per 3 minutes** (state in `/var/ossec/logs/custom-discord-fw-seen.json`; if it can't write there it posts every line) and skips broadcast / multicast destinations and out-of-state TCP (FIN / RST / ACK leftovers of a connection the firewall already closed, e.g. when containers are killed mid-connection). The dashboard keeps every line.

Test: from the Vault VM, `curl --noproxy '*' -m 5 http://1.1.1.1` (times out) → one #firewall message, and a second run within 3 minutes stays quiet. Full setup (OPNsense side included), tests and gotchas: [`opnsense/README.md`](opnsense/README.md).

## UniFi controller (CEF syslog)

The UniFi controller sends its activity log (Settings → CyberSecure → Traffic Logging → SIEM Server) to wazuh-home on **UDP 5140**, its own rsyslog input next to OPNsense's 514. rsyslog writes the controller's lines to `/var/log/unifi/unifi.log`, which the manager tails. Decoding and rules are the community ruleset by ph0tacular, [ph0tacular/unifi-wazuh](https://github.com/ph0tacular/unifi-wazuh), copied unchanged from commit `ba2fbb2` into `unifi/` (each file starts with a link to its upstream file). Our additions, rules 100950 (a device back online, with how long it was gone) and 100951 (new firmware, posted to the UniFi #maintenance), live in `unifi/unifi_rules_override.xml`, so the upstream copies stay unchanged. `custom-discord.py` posts only the rules in its `UNIFI_ALERTS` to **#unifi** (webhook key `unifi`), all with an @ except a UniFi OS event (console logins not posted); logins, config changes and adoptions stay in the dashboard. The access points send to the same port, and only their wrong Wi-Fi passwords are kept, as JSON in `/var/log/unifi/wifi-wrong-password.jsonl` (rules 100961-100962, #unifi at the 3rd attempt). Setup, the rule table and the test: [`unifi/README.md`](unifi/README.md).

## Agent disconnected (built-in rule 504)

Wazuh's own rule **504** fires when the manager hasn't heard from an agent for `agents_disconnection_time` (15 min in the manager's `ossec.conf`, alert immediately after: `agents_disconnection_alert_time` 0). `custom-discord.py` posts it to **#agents** with an @: the VM is down or hung, the agent is stopped, or the network / firewall cuts it off from `wazuh-home`, and either way its logs aren't arriving.

Rules **506** (agent stopped) and **503** (agent started) are deliberately **not** posted: every reboot produces that clean pair (the Vault VM's nightly one at 05:35, for example), which would ping every night for nothing. A stopped agent that doesn't come back still trips 504 fifteen minutes later. Nothing custom on the rule side, only the `rule_id 504` block in `integrations/manager-discord-integration.xml` and the `"agents"` webhook key.

Test: on any agent VM, `sudo systemctl stop wazuh-agent`, wait about 16 minutes → one message in #agents; then `sudo systemctl start wazuh-agent`.

## Maintenance report of the other hosts (LAN Pi-hole VM, wazuh-home, dmz-gw, nids-home, VPS, Proxmox)

The nightly `main.sh` on the LAN Pi-hole VM, `wazuh-home`, dmz-gw, nids-home, the edge VPS, the Proxmox host and the UniFi controller ends every run with **one JSON line** in `/var/log/maint-status.jsonl` (`event_type=host_maint`, `role` = `pihole` / `wazuh` / `dmzgw` / `nids` / `vps` / `pve` / `unifi`). The same small block of shell sits near the top of every one of these scripts, together with the same root check, script lock and apt-lock wait. Every one of them logs locally to `/srv/logs` and TrueNAS pulls the files over SFTP as `fetcher` (since 2026-11-26 no host mounts the TrueNAS share any more, so a TrueNAS outage can't affect a run). It's simpler than the Vault VM's multi-phase pipeline below because each of these runs is one script:

| Field | Meaning |
|---|---|
| `status` / `maint_sev` | `ok` (info), `degraded` (a step failed, the run went on) or `fail` (the run stopped early, or Pi-hole was left down); `maint_sev` is what the rules match, `status` being a static Wazuh field |
| `errors` | `;`-separated list of what went wrong; an unexpected exit is reported as "run stopped early (exit N) during: <step>" by an EXIT trap |
| `fail_detail` | on degraded / fail only: the real error lines from the end of the run's logs (apt/dpkg `E:` / `W:` lines, `dpkg:` errors, whole-word error / failed), `" | "`-joined, max 6 lines; shown on Discord as **Details from the log** |
| `apt_count` / `apt_upgraded` | packages about to be upgraded, captured right after `apt-get update` (held ones left out) |
| `held_updates` | held packages with a newer version waiting, e.g. `wazuh-manager → 4.14.9-1` on wazuh-home: the cue for [`UPGRADE.md`](UPGRADE.md) |
| `reboot` | `not needed` or `rebooting (<reason>)`; on Proxmox `not needed (running <kernel>)` or `needed: running <kernel>, installed <kernel>` |
| `images_updated`, `images_detail`, `pull_failures`, `containers`, `gravity` | LAN Pi-hole VM and dmz-gw only; `images_detail` is old → new version per image, from the image labels (short image ID when there's no label) |
| `listbugs_pins` | VPS and dmz-gw (the Vault VM has its own pipeline with the same field): packages apt-listbugs holds back over an open critical/grave Debian bug, as `pkg (#bug: title)`. Shown as **📌 Held back by apt-listbugs**. The night apt-listbugs stops an upgrade, the script retries once without the pinned package and the run is degraded; on later nights the pin is only listed |
| `nginx_updated` | VPS only, when nginx was upgraded: old → new version. Shown as **nginx updated**, with an @. Every night the VPS script also checks `nginx -t` and that nginx is running; a failure makes the run degraded |
| `logs` | no longer written: it reported the TrueNAS-share fallback of the old share-mounting scripts. `custom-discord.py` still shows it if a line carries it |
| `geoip` | wazuh-home only |
| `mode`, `apt_pending` | Proxmox only: `mode=check`, the host is never upgraded by the script, so `apt_count` / `apt_pending` are the packages **waiting** for a manual upgrade in the GUI |

On a reboot the line is written first and the script waits 10 s (15 s on `wazuh-home`, which has to process its own line and post it) before rebooting, so it's shipped before the agent stops.

- `maintenance/host-maint.localfile.xml` , the `<localfile>` (json) for `/var/log/maint-status.jsonl`, on each of those hosts (on `wazuh-home` in the manager's own `ossec.conf`).
- `maintenance/logrotate-maint-status` , `/etc/logrotate.d/maint-status` on each host (monthly, `copytruncate`).
- `maintenance/manager-host-maint-rules.xml` , 100510 (base, L0) / 100511 (ok, L3) / 100512 (degraded or fail, L11).
- `integrations/manager-discord-integration.xml` , the `rule_id 100511,100512` block. `custom-discord.py` posts to the `#maintenance` channel of the host's Discord category (webhook keys `maintenance-pihole`, `maintenance-wazuh`, `maintenance-vps`, `maintenance-dmzgw`, `maintenance-nids`, `maintenance-pve`, `maintenance-unifi`; nids-home's report also has a Pi EEPROM field, the UniFi controller's the controller check and the UniFi OS Server / UniFi Network versions; until a key is set, that host's report goes to the Vault VM's #maintenance). Same look as the Vault VM's report: 🟢 ok, 🔵 ok with updated container images (Pi-hole VM, dmz-gw), a new nginx on the VPS, a new Squid on dmz-gw or an automatic UniFi update on the UniFi controller, 🟠 degraded, 🔴 fail; @ on degraded / fail, on updated images and on an nginx, Squid or UniFi update.

Every one of these hosts has its agent and the localfile now (the Proxmox host since 2026-11-28, the VPS since 2026-11-29, the UniFi controller since 2026-11-30), so every report reaches Discord.

Each script also sets the `wazuh-agent` apt hold again right before `apt-get update` when it's missing: a remote (WPK) agent upgrade from `wazuh-home` installs the package with `dpkg`, which drops the hold (see [`UPGRADE.md`](UPGRADE.md)). It's idempotent and silent when the hold is there; a failure to set it is a run error.

## Maintenance run summary (Vault VM `main.sh`)

The nightly maintenance run (`main.sh` → backup / docker-update / system-update / reboot) emits a structured JSON status log; the Vault VM agent ships it, and the manager turns the run rollup into one nightly #maintenance Discord report (a green OK heartbeat, or an @ on degraded/fail). It also @s you on a clean run when a container image was updated (🔵, with old → new version and a release-notes link per image), since the new release goes live at the reboot that follows. This is the Phase A work from `vaultwarden/ideas.md` idea #7. The external `DEADMAN_URL` stays as the independent "did it run at all" net, a completed-run summary can't catch a run that never happened.

- `vaultwarden/scripts/root_scripts/lib.sh` `emit_status` , printf-built JSON (no jq dep to emit), one line per phase to `/srv/logs/status/vault-maint-status.jsonl` (`event_type=vault_maint`, `phase`, `status`, `rc`, + detail). `status_init` arms an EXIT trap so every phase reports even on an unexpected exit.
- `vaultwarden/scripts/root_scripts/main.sh` `emit_run_summary` , rolls the per-phase lines into a final `phase=run` event (jq-aggregated: overall status, backup size, image names updated, pull failures, apt package names, a newer held `wazuh-agent` version if one is out, ...). **Emitted BEFORE the reboot phase, not from an exit trap**: an immediate `reboot -h now` races the shutdown and the agent is stopped before it can ship the summary, so it's emitted while the VM is fully up (reboot reads "scheduled"). A blocked-reboot branch fires a separate 🔴 alert (gate blocked the reboot → containers left stopped → Vaultwarden down).
- `maintenance/vault-maint-agent.localfile.xml` , the Vault VM agent `<localfile>`. It points at the single file `/srv/logs/status/vault-maint-status.jsonl` (NOT dated): the agent keeps a persistent tail position there and ships the nightly line even though the run reboots ~5s after writing it. A dated, new-each-day file isn't picked up in that window and the line is lost (the first cron night produced no Discord because of exactly that). Retention is host-side logrotate copytruncate.
- `maintenance/manager-maint-rules.xml` , 100500 (base, L0) / 100501 (run ok, L3) / 100502 (run degraded|fail, L11).

The run rules match a **derived `vw_sev`** field (`info`/`warn`), NOT `status`: Wazuh reserves `status` as a static field a rule can't match with `<field>` (same trap as fail2ban's `f2b_action`; `analysisd -t` errors "Field 'status' is static" and the manager won't start). `emit_run_summary` sets `vw_sev=info` when the overall is ok, else `warn`. `status` still rides along (read as `data.status` for the embed + `$(status)` in the description). `main.sh` needs `jq` for the rollup; the per-phase emit does not.

## Discord notifications (custom-discord integrator)

`integrations/custom-discord.py` is one Wazuh integrator all eight sources route through. It holds a **per-channel webhook map** (placeholders in the repo; the real URLs live in a gitignored `discord-webhooks.json` side-file on the manager, mode `0640 root:wazuh`, whose keys override the placeholders at startup, so re-installing the script never clobbers them, fill them once; an optional `"mention": "<@your-user-id>"` key in the same file is the @ the pinging messages use, and an optional `"modsec_targets"` map labels the hostnames BunkerWeb serves for the ModSecurity message's **Target** field, e.g. `{"vault.example.com": "🔐 Vaultwarden", "example.com": "🌐 Apex site"}`; a bare IP shows as ⚠️ Direct IP and any other name as ⚠️ Unknown host) and applies the final data-field filter each source needs (dns: `status=blocked-regex`; squid: `action=TCP_DENIED`; modsec: a blocked real Bitwarden client (100305, once an hour per src + request), a flagged response (100304) and any attack `known-attacks.json` can't name (100301-100303, once per rule set per 6 h), all with an @; fail2ban: rule 100401; maintenance: rules 100501/100502, @ when `status != ok` or an image was updated; host maintenance: rules 100511/100512, to `maintenance-<role>`, same @ rule; conffile: rule 100601, always @; firewall: rules 100700/100701, new connections only (no broadcast/multicast or out-of-state TCP), once per src -> dst:port/proto per 3 min). It posts native Discord embeds (GeoIP-enriched for public source IPs), stdlib-only (urllib). **Every message's title links to its alert on the dashboard**: a Discover search on the alert's Wazuh `id` (always searchable, unlike our own `data.*` fields), an hour either side of it so old links keep working, built from the `"dashboard_url"` in the side-file (e.g. `"https://192.0.2.10"`; kept there so the address isn't in the repo, and with no value there are no links). Discord rejects a link whose host has **no dot**, so `https://wazuh-home` can't be used: the whole message comes back `400` (tested 2026-10-17); an IP, `wazuh-home.localdomain` or the Tailscale name (`wazuh-home.<tailnet>.ts.net`) all work. The link only opens where that address is reachable: the IP on the LAN, the Tailscale name anywhere Tailscale is on. If Discord ever rejects the link, the message is resent without it rather than lost. An alert that never reached the indexer (e.g. while it refused events at the shard limit, see Retention below) has nothing to show, so its link comes up empty.

- `integrations/custom-discord.py` , install at manager `/var/ossec/integrations/custom-discord` (mode 0750, `root:wazuh`; note: no `.py`, that's the name integratord calls).
- `integrations/manager-discord-integration.xml` , the `<integration>` blocks (one per source, scoped by group / rule_id / level) for the manager's `ossec.conf`.
- `integrations/discord-webhooks.json.example` , template for `/var/ossec/integrations/discord-webhooks.json`: every webhook key plus `mention`. Copy it there, fill in the real URLs, `sudo chown root:wazuh` and `sudo chmod 0640` it, then check it with `sudo python3 -m json.tool <file> >/dev/null && echo JSON OK`. A key left on its placeholder just stays quiet.

Gotcha baked into the script: Discord's API is Cloudflare-fronted and **403s the default `Python-urllib` User-Agent**, so `send_discord` sets a `DiscordBot (...)` UA. The manager needs egress to `discord.com:443`. It also has to resolve `discord.com` **without the Pi-hole**: on 2026-10-17 the Pi-hole VM's nightly reboot took DNS down for the LAN right as its own report fired, and the post died with `Temporary failure in name resolution` (in `/var/ossec/logs/ossec.log`, `wazuh-integratord`). Any alert raised while Pi-hole is down, the #agents one about the Pi-hole VM included, would be lost the same way. So `wazuh-home` never uses the Pi-hole:

- Its **DHCP static mapping in OPNsense** (VLAN 30) hands out Quad9 (`9.9.9.9`) and Cloudflare (`1.1.1.3`) as its DNS servers, so dhcpcd writes those into `/etc/resolv.conf` on every lease.
- An OPNsense rule lets `WAZUH` reach the `DNS_Providers` alias on port 53, and nothing else on port 53.

Until the move to VLAN 30 (2026-11-28) it was done on the VM instead: `/etc/resolv.conf` pinned to `1.1.1.3` with `nohook resolv.conf` in `/etc/dhcpcd.conf`, so DHCP couldn't put the Pi-hole back. That line is now commented out (`#nohook resolv.conf`), so the mapping above is the one place to change. Lesson from that time, still true for any dhcpcd change: dhcpcd only reads its config at start, so restart it (or reboot) after editing `/etc/dhcpcd.conf`, and check `resolv.conf` once more after a reboot. On 2026-10-17 a dhcpcd that was still running with the old config rewrote `resolv.conf` with no nameserver at all at the next shutdown, and every Discord post failed until the file was fixed.

Check: `cat /etc/resolv.conf` shows the two public resolvers, and `getent hosts discord.com` answers.

## Host hardening (same set as the Vault VM)

Repo copies in [`host-hardening/`](host-hardening/), as deployed:

| Machine path | Repo copy | What |
|---|---|---|
| `/etc/ssh/sshd_config` | [`host-hardening/sshd_config-wazuh`](host-hardening/sshd_config-wazuh) | the Vault VM's file with `AllowUsers siem fetcher`: port 2222, keys only, no root login, SHA-2 MACs, no forwarding, `fetcher` SFTP-only |
| `/etc/fail2ban/jail.local` | [`host-hardening/jail-wazuh.local`](host-hardening/jail-wazuh.local) | `sshd` jail on the real port (2222) |
| `/etc/modprobe.d/` (five files) | [`host-hardening/`](host-hardening/) | the same five module files as the Vault VM, VPS and dmz-gw (80 `install` lines); the four per-vulnerability files plain (their comments are repo-only), `attack-surface.conf` as the full file |
| `/etc/sysctl.d/90-attack-surface.conf` | [`host-hardening/sysctl-wazuh.conf`](host-hardening/sysctl-wazuh.conf) | io_uring off |
| `/etc/sudoers.d/50-hardening` | [`host-hardening/sudoers-hardening`](host-hardening/sudoers-hardening) | sudo's own log in `/var/log/sudo.log`, password valid 5 minutes (installed through `visudo -cf` on a temp copy, mode 0440) |
| `/etc/logrotate.d/sudo-log` | [`host-hardening/logrotate-sudo-log`](host-hardening/logrotate-sudo-log) | rotates `sudo.log` monthly, 12 kept |

Also as on the Vault VM: `/dev/shm` mounted `noexec,nosuid,nodev` (fstab line `tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0`, the installer's cdrom line commented out, `findmnt --verify` clean), and `libpam-tmpdir`, `debsums`, `debsecan` installed (debsecan pulls in exim4). `apt-listbugs` comes once `scripts/main.sh` retries around it like the Vault VM's update script.

### UFW

Default deny in, allow out. The Wazuh API (55000) gets no rule on purpose:
it listens on all addresses, but only the dashboard uses it, through
`https://127.0.0.1` (`url` in `wazuh.yml`), and loopback is always allowed.
Syslog has no login, so 514 only accepts OPNsense:

```bash
sudo apt install -y ufw
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 2222/tcp comment 'SSH'
sudo ufw allow 443/tcp comment 'Wazuh dashboard'
sudo ufw allow 1514/tcp comment 'Wazuh agents'
sudo ufw allow 1515/tcp comment 'Wazuh agent enrollment'
sudo ufw allow from <opnsense-ip> to any port 514 proto udp comment 'OPNsense syslog'
sudo ufw allow from <unifi-controller-ip> to any port 5140 proto udp comment 'UniFi syslog'
sudo ufw allow from <ap1-ip> to any port 5140 proto udp comment 'UniFi AP syslog'
sudo ufw allow from <ap2-ip> to any port 5140 proto udp comment 'UniFi AP syslog'
sudo ufw --force enable
```

Checks: `sudo ufw status verbose`; `curl -sk -o /dev/null -w '%{http_code}\n' https://127.0.0.1:55000/`
gives `401` (API up locally); `sudo /var/ossec/bin/agent_control -l` shows
every agent `Active`; `sudo journalctl -k --since "-5min" | grep 'UFW BLOCK'`
shows nothing legitimate. `<opnsense-ip>` is OPNsense's address on this host's
network, the same one `rsyslog-opnsense.conf` accepts; `<unifi-controller-ip>`,
`<ap1-ip>` and `<ap2-ip>` are the ones `unifi/rsyslog-unifi.conf` accepts.

### Agent enrolment password

authd (1515) only enrols an agent that gives the enrolment password,
so a machine that reaches 1515 can't register a fake agent and push
made-up events (set 2026-11-27; before that anything reaching 1515
could enrol). The password lives only in Bitwarden and on the
manager, never in the repo:

```bash
openssl rand -base64 24          # save it in Bitwarden first
sudo -v
read -rsp 'Password: ' P && echo "$P" | sudo tee /var/ossec/etc/authd.pass > /dev/null && unset P; echo
sudo chown root:wazuh /var/ossec/etc/authd.pass && sudo chmod 640 /var/ossec/etc/authd.pass
sudo sed -i 's#<use_password>no</use_password>#<use_password>yes</use_password>#' /var/ossec/etc/ossec.conf
sudo systemctl restart wazuh-manager
sudo grep -i 'authd.pass' /var/ossec/logs/ossec.log | tail -1   # "Using password specified on file: etc/authd.pass"
```

The `<ciphers>` line in the same `<auth>` block has `!kRSA` since
2026-12-31, so an enrolment never uses static-RSA key exchange. New installs
have it since 4.14.12, an upgrade keeps the old line:

```
<ciphers>HIGH:!ADH:!EXP:!MD5:!RC4:!3DES:!CAMELLIA:!kRSA:@STRENGTH</ciphers>
```

Agents already enrolled keep working: the password is only checked
at enrolment, after that an agent uses its key over 1514. A new agent
(or one whose key was removed on the manager) enrols with the password:
the install command from the dashboard's Deploy new agent page needs
`WAZUH_REGISTRATION_PASSWORD='<password>'` next to `WAZUH_MANAGER`
(add it if the generated command doesn't have it). Two traps seen on the
real installs: `sudo` drops an **exported** variable (the VPS, 2026-11-29:
enrolment failed with "Invalid password"), so put it on the same command
line after `sudo`; and type it with `read -rsp 'Password: ' WAZUH_REGISTRATION_PASSWORD`
first so it never lands in the shell history. If the agent is already
installed, the other way: write the password into the agent's
`/var/ossec/etc/authd.pass` (`640 root:wazuh`), restart the agent once,
check it's Active, then delete the file.
Because of the password, the OPNsense agent rules keep 1514 and 1515
open together (`Wazuh_Agent_Ports`).

`fetcher` (no password, no `users` group, its key line with
`from="<truenas-ip>",restrict`, SFTP-only through the `Match` block) is in place
since 2026-11-25: TrueNAS pulls this host's nightly logs from `/srv/logs`,
like every other host's (it pushed them to the TrueNAS share over SMB until
the move to VLAN 30, 2026-11-28).

Tailscale was removed from this host on 2026-11-25: it answered through
`tailscale0`, so Discord alert links to the dashboard's LAN IP hung on
Tailscale devices. Remote admin now goes through OPNsense's subnet route.

## OS updates (manager host)

`scripts/main.sh` keeps `wazuh-home` itself patched, deployed as `/root/wazuh/main.sh` and run by root's cron at **03:30** (`scripts/root_crontab.txt`), first of the nightly runs so the manager is back before the other hosts' events arrive. It waits for the apt/dpkg lock, then runs `dpkg --configure -a`, `apt-get update`, openssh-server first, `full-upgrade`, `autoremove --purge` and `clean`, logging to `/srv/logs/system/system-autoupdate-<date>.log` (30 days kept, world-readable). TrueNAS's `truenas-script.sh` pulls that file every night as `fetcher` over SFTP (port 2222) into `Logs/wazuh/system/`; wazuh-home mounts nothing (it pushed to an SMB share until 2026-11-26). It reboots only when the update needs it: a package wrote `/var/run/reboot-required`, or `needrestart -b -k` reports a newer kernel installed than the one running. On Debian a kernel update doesn't reliably write the flag file, so **install `needrestart`** (`sudo apt install needrestart`); it also restarts services still running old libraries right after each apt run (`NEEDRESTART_MODE=a`), which is what makes skipping the reboot safe. Without it the script falls back to the flag file only.

- **The Wazuh packages are held** (`wazuh-manager`, `wazuh-indexer`, `wazuh-dashboard`, `filebeat`), so `full-upgrade` lists them as kept back and skips them. Upgrade them by hand with [`UPGRADE.md`](UPGRADE.md).
- **Edited config files are kept** (`--force-confdef --force-confold`, same as the other hosts' scripts), so an edited file never stops the run at dpkg's prompt. The new default lands next to it as `.dpkg-dist`, and since the manager reads its own `/var/log/dpkg.log`, that also posts the 📝 #config-files message (rule 100601).
- **It refreshes the indexer's GeoIP database** (`geoipupdate` into `/var/lib/GeoIP`, copied into the indexer when it differs, then an indexer restart only if there's no reboot), see [GeoIP database](#geoip-database-manager-host).
- Each run ends with one status line that becomes the nightly report in **#maintenance of the Wazuh category** (see [Maintenance report of the other hosts](#maintenance-report-of-the-other-hosts-lan-pi-hole-vm-wazuh-home-dmz-gw-nids-home-vps-proxmox)); the full log stays on TrueNAS.

Deploy:

```bash
sudo mkdir -p /root/wazuh
sudo install -m 700 -o root -g root main.sh /root/wazuh/main.sh
sudo apt install needrestart
sudo crontab -e        # paste the line from scripts/root_crontab.txt
```

## Clean shutdown from the Proxmox Shutdown button (manager host)

The Wazuh components on `wazuh-home` are native systemd services, so a shutdown already stops each one cleanly; there is no compose stack to take down and no script to write. What a shutdown doesn't do is stop them **in order**: the stock units don't order themselves against each other, so the indexer can go down while the manager, filebeat and the dashboard are still writing to it. `shutdown/after-indexer.conf` is a drop-in that fixes that, `After=wazuh-indexer.service` on the three units that talk to the indexer, so it starts first and stops last. The same order [`UPGRADE.md`](UPGRADE.md) uses by hand. It applies to every shutdown or reboot: the Proxmox Shutdown button, `sudo reboot`, and `main.sh`'s reboot.

```bash
# Proxmox: VM -> Options -> QEMU Guest Agent -> Enabled. Then, on wazuh-home:
sudo apt install qemu-guest-agent
for u in wazuh-manager filebeat wazuh-dashboard; do
    sudo install -D -m 0644 shutdown/after-indexer.conf \
        /etc/systemd/system/$u.service.d/after-indexer.conf
done
sudo systemctl daemon-reload
systemctl show -p After wazuh-manager filebeat wazuh-dashboard   # each includes wazuh-indexer.service
```

Then **Shutdown + Start** the VM from Proxmox, not a reboot from inside: the guest agent's virtio-serial port is only added at a cold start (`qm agent <vmid> ping` on the Proxmox host answers silently with exit 0 once it works). The agent only asks the guest to shut down; the ordering above is what makes that shutdown tidy. Ordering only, no `Requires=`, so an indexer that fails to start doesn't block the others. The drop-ins live under `/etc/systemd/system/`, outside the held packages, so upgrades leave them alone.

The indexer is the slow one to stop (it flushes to disk). If the Proxmox host itself shuts down, it gives each VM its *Start/Shutdown order* timeout (VM → Options, 180 s by default) before stopping it hard; raise it for this VM if a shutdown ever runs over.

## GeoIP database (manager host)

The **Country** in a Discord message and the **GeoLocation** on the dashboard come from two different places. The integrator runs on the manager, before an alert reaches the indexer, so it never sees `GeoLocation`; it used to look every IP up live on ip-api.com, which is current. (It now reads the same database file as the indexer, see the end of this section.) The dashboard's `GeoLocation` is added later, when filebeat's Wazuh ingest pipeline stores the alert, by the indexer's `geoip` processor and the GeoLite2-City database `wazuh-indexer` ships in its `ingest-geoip` module. That copy is never refreshed, so IP ranges that changed country since it was built keep the old one. Noticed 2026-10-16 only because the two disagreed: a ModSecurity attacker's IP, in a cloud range that changed country after the bundled database was built, showed the right country on Discord and United States on the dashboard, at MaxMind's "somewhere in the US" placeholder location.

The fix keeps MaxMind's current copy in `/var/lib/GeoIP/` (`geoipupdate`) and copies it **over the indexer's file**, `/usr/share/wazuh-indexer/modules/ingest-geoip/GeoLite2-City.mmdb`. The copy in `/var/lib/GeoIP/` is also what Discord reads (below): the `wazuh` user that runs the integrator can't get into the indexer's folders. A copy in `/etc/wazuh-indexer/ingest-geoip/`, which looks like the cleaner override, does **not** work: the indexer refuses to start when a database there has the same name as a bundled one (`expected database [GeoLite2-City.mmdb] to not exist in [/etc/wazuh-indexer/ingest-geoip]`, tried 2026-10-17). The other supported route, a differently named file there plus `database_file` on the `geoip` steps of Wazuh's ingest pipeline, isn't used either: that pipeline belongs to Wazuh's filebeat module and is replaced on upgrades, which would silently switch back to the stale file. Overwriting the bundled file leaves one thing to redo after an upgrade, copying the file back in, and the nightly run does it anyway. It needs a free MaxMind account and license key, and `geoipupdate`, which on Debian 13 is in **contrib**.

```bash
# 1. Enable contrib: add `contrib` after `main` on every `deb` line of
#    /etc/apt/sources.list (a netinst install, like wazuh-home's), or on every
#    `Components:` line of /etc/apt/sources.list.d/debian.sources, whichever exists
sudo nano /etc/apt/sources.list
sudo apt update && sudo apt install geoipupdate

# 2. /etc/GeoIP.conf, replacing its contents (it holds the license key, so 600).
#    A brand-new license key takes up to 5 minutes to activate; before that
#    geoipupdate fails with 401 AUTHORIZATION_INVALID.
#      AccountID <your account id>
#      LicenseKey <your license key>
#      EditionIDs GeoLite2-City
#      DatabaseDirectory /var/lib/GeoIP
sudo nano /etc/GeoIP.conf && sudo chmod 600 /etc/GeoIP.conf

# 3. Download, keep the bundled file, copy the current one over it (cp onto
#    the existing file keeps the indexer's owner and mode), restart the
#    indexer (dashboard is down ~1 min). It only reads the database at startup.
sudo mkdir -p /var/lib/GeoIP
sudo geoipupdate -v
sudo cp -p /usr/share/wazuh-indexer/modules/ingest-geoip/GeoLite2-City.mmdb /root/GeoLite2-City.mmdb.bundled
sudo cp /var/lib/GeoIP/GeoLite2-City.mmdb /usr/share/wazuh-indexer/modules/ingest-geoip/GeoLite2-City.mmdb
sudo systemctl restart wazuh-indexer
```

Check it by asking the indexer where an IP is, without storing anything, and compare with ip-api.com. Use an IP the two disagreed on, e.g. one from a Discord alert whose country the dashboard got wrong:

```bash
CERT="--cert /etc/wazuh-indexer/certs/admin.pem --key /etc/wazuh-indexer/certs/admin-key.pem"
sudo curl -sk $CERT -X POST "https://127.0.0.1:9200/_ingest/pipeline/_simulate" -H 'Content-Type: application/json' \
  -d '{"pipeline":{"processors":[{"geoip":{"field":"ip","target_field":"geo"}}]},"docs":[{"_source":{"ip":"<IP>"}}]}'
curl -s "http://ip-api.com/json/<IP>?fields=country,countryCode"     # both should match
```

If the indexer doesn't come back: `sudo cp /root/GeoLite2-City.mmdb.bundled /usr/share/wazuh-indexer/modules/ingest-geoip/GeoLite2-City.mmdb && sudo systemctl start wazuh-indexer`. Only alerts stored **after** the restart get the new location; older ones keep what they were stored with.

**Keeping it current:** `scripts/main.sh` runs `geoipupdate` every night (MaxMind publishes about twice a week, and the GeoLite2 license expects you to keep up), then copies `/var/lib/GeoIP`'s file over the indexer's whenever the two differ: after a new release, or after an indexer upgrade put the old file back. A changed file is loaded by the night's reboot, or, with no reboot, by an indexer restart, and the previous file goes back if the indexer won't start on the new one. The #maintenance report shows it as **GeoIP database**: `unchanged`, `updated, indexer restarted`, `updated, loaded by the reboot`, or 🟠 `update failed` / `rolled back`. A `wazuh-indexer` upgrade puts the old bundled file back, so [`UPGRADE.md`](UPGRADE.md) copies the current one in before starting the indexer (the nightly run would catch it a night later anyway).

**Discord uses the same file.** `custom-discord.py` looks the IP up in `/var/lib/GeoIP/GeoLite2-City.mmdb` (`geoip_local()`), the same data the indexer gets, so the Country in a Discord message and on the dashboard always agree, and attacker IPs are no longer sent to a third party. It needs one package, from Debian main:

```bash
sudo apt install python3-maxminddb
sudo -u wazuh python3 -c "import maxminddb; print(maxminddb.open_database('/var/lib/GeoIP/GeoLite2-City.mmdb').get('8.8.8.8')['country']['names']['en'])"   # United States
```

The second line checks that the `wazuh` user, which runs the integrator, can read the file. An IP the database doesn't know shows as Unknown, with no outside lookup. ip-api.com is only the fallback for when the local lookup can't run at all (package missing or file unreadable), so a half-set-up manager still gets countries.

## Vulnerability detection: feed once a day (manager host)

The vulnerability detector (`wazuh-modulesd`) pulls a new CVE feed every **60 minutes** by default. Each update rewrites the CVE database under `/var/ossec/queue/vd` (about 15 GB) and then re-scans every agent's package list. Found on 2026-12-18 while chasing the Proxmox NVMe wear: modulesd alone was writing about **38 GiB a day** into the VM's disk, and `queue/vd` had about 8 GiB rewritten in 24 h.

So on `wazuh-home` the feed updates **once a day** (`<feed-update-interval>24h</feed-update-interval>`, snippet: [`manager/vulnerability-detection.snippet.xml`](manager/vulnerability-detection.snippet.xml)). Measured over the next 25 h (2026-12-18 21:09 to 2026-12-19 22:30):

| | before | after |
|---|---|---|
| `wazuh-modulesd` writes | ~38 GiB/day | 9.4 GiB/day |
| Wazuh VM disk (`vm-105-disk-0`) | 30.6 GiB/day | 19.9 GiB/day |
| each Proxmox NVMe | 120 GiB/day | 114 GiB/day (about 13 years to the 600 TBW rating) |

The price: a new CVE shows up in the dashboard up to a day later. Fine here, since for the Debian hosts `debsecan` is the real source of truth anyway (Wazuh doesn't know about Debian's backported fixes, see [`../vaultwarden/docs/hardening.md`](../vaultwarden/docs/hardening.md)). 60m is the minimum, 24h is a choice; `<enabled>no</enabled>` would stop the module entirely (not done).

To check what modulesd writes (bytes since it started):

```bash
sudo sh -c 'p=$(pgrep -x wazuh-modulesd); ps -o lstart= -p $p; awk "/^write_bytes/{print \$2}" /proc/$p/io'
```

## Retention and indexer sizing (manager host)

**Why this exists.** Out of the box Wazuh keeps everything forever. Each daily index costs 3 shards, so on 2026-10-10 the single-node indexer sat at OpenSearch's hard limit of **1000/1000 shards** and its 2 GB heap was full. Two symptoms followed, both misleading:

- **Dashboard login said "Invalid username or password"** with the right password. Logins are checked by the security plugin inside the indexer, and the full heap refused them (`circuit_breaking_exception ... Data too large` in the dashboard log).
- **The dashboard showed 0 new alerts.** Filebeat couldn't create the next daily index (`this action would add [3] total shards, but this cluster currently has [1000]/[1000] maximum shards open`). The manager keeps writing its own dated files under `/var/ossec/logs/alerts/` regardless, so those stay the source to re-ingest from if the indexer ever refuses events again.

A restart only helps for minutes, since the shards that fill the heap are still on disk. The fix was retention plus a bigger heap.

**What's in place on `wazuh-home`** (10 GiB RAM, all-in-one manager + indexer + dashboard):

| Piece | Setting | Where |
|---|---|---|
| Indexer heap | `-Xms3g` / `-Xmx3g` (was 2g, originally 1g; keep both equal, at most about half of RAM) | `/etc/wazuh-indexer/jvm.options` (previous versions kept as `jvm.options.bak` = 1g, `jvm.options.2g.bak`) |
| Archive indices `wazuh-archives-*` | deleted after **30 days** (none new since archives ingestion went off on 2026-12-13, the policy stays for the old ones) | ISM policy `wazuh-delete-30d`, [`retention/ism-delete-30d.json`](retention/ism-delete-30d.json) |
| Alert, monitoring, statistics indices | deleted after **180 days** | ISM policy `wazuh-delete-180d`, [`retention/ism-delete-180d.json`](retention/ism-delete-180d.json) |
| Manager files `/var/ossec/logs/archives/` | deleted after **30 days** | daily timer, [`retention/wazuh-log-cleanup.sh`](retention/wazuh-log-cleanup.sh) |
| Manager files `/var/ossec/logs/alerts/` | deleted after **180 days** | same timer |
| ISM check interval | every **60 minutes** (default 5) | persistent cluster setting `plugins.index_state_management.job_interval` |

The `ism_template` in each policy makes it apply to every **future** index automatically. `wazuh-states-*` (vulnerability and inventory) have no policy on purpose, they always show the current state. At steady state this was roughly 31 archive + 180 alert indices, about 650 shards, under the 1000 limit with room to spare; with archives ingestion off it drops by about 90 once the last archive index is gone (2027-01-12). Deletion is permanent; the only way back is a Proxmox backup of the VM.

**Apply** (on `wazuh-home`, from the `wazuh/` folder of a repo copy; the indexer listens on `127.0.0.1:9200` only, and the admin certificate works even when logins are broken):

```bash
CERT="--cert /etc/wazuh-indexer/certs/admin.pem --key /etc/wazuh-indexer/certs/admin-key.pem"
IDX="https://127.0.0.1:9200"

# 1. Heap: stop dashboard, manager, indexer; set -Xms3g/-Xmx3g in /etc/wazuh-indexer/jvm.options;
#    start the indexer alone, wait ~90s, then dashboard + manager. Agents queue events meanwhile.

# 2. Create the two policies (also cover all future indices)
sudo curl -sk $CERT -X PUT "$IDX/_plugins/_ism/policies/wazuh-delete-30d"  -H "Content-Type: application/json" -d @retention/ism-delete-30d.json
sudo curl -sk $CERT -X PUT "$IDX/_plugins/_ism/policies/wazuh-delete-180d" -H "Content-Type: application/json" -d @retention/ism-delete-180d.json

# 3. Attach them to the indices that already exist
sudo curl -sk $CERT -X POST "$IDX/_plugins/_ism/add/wazuh-archives-*" -H "Content-Type: application/json" -d '{"policy_id":"wazuh-delete-30d"}'
for p in wazuh-alerts-* wazuh-monitoring-* wazuh-statistics-*; do
  sudo curl -sk $CERT -X POST "$IDX/_plugins/_ism/add/$p" -H "Content-Type: application/json" -d '{"policy_id":"wazuh-delete-180d"}'
done

# 4. Manager file cleanup
sudo install -m 0755 retention/wazuh-log-cleanup.sh      /usr/local/bin/wazuh-log-cleanup.sh
sudo install -m 0644 retention/wazuh-log-cleanup.service /etc/systemd/system/wazuh-log-cleanup.service
sudo install -m 0644 retention/wazuh-log-cleanup.timer   /etc/systemd/system/wazuh-log-cleanup.timer
sudo systemctl daemon-reload && sudo systemctl enable --now wazuh-log-cleanup.timer

# 5. ISM checks each index once an hour instead of every 5 minutes (fewer disk writes, see below)
sudo curl -sk $CERT -X PUT "$IDX/_cluster/settings" -H "Content-Type: application/json" -d '{"persistent":{"plugins.index_state_management.job_interval":60}}'
```

**Why 60 minutes.** Every index under a policy gets its own ISM job, and every run of a job writes a lock to `.opendistro-job-scheduler-lock`, delete or no delete. With 190 managed indices on the default 5 minutes that was about 75 writes a minute, all day, around a third of everything the indexer wrote (measured 2026-12-12, while tracking down the Proxmox NVMe wear). At 60 minutes it's about 6. The only cost: an index past its 30 or 180 days is deleted up to an hour later. Existing jobs pick up the new interval by themselves (all 190 had switched within 15 minutes); `null` instead of `60` puts the default back.

ISM checks each index once an hour (step 5) and needs two cycles before it deletes, so after a fresh setup expect up to about 2 hours before the shard count drops. In a hurry (shard limit hit): run step 5 only once the count is down. A policy can't be edited in place for indices already using it: to change a retention period, create a new policy (higher `priority`), move the indices with `_plugins/_ism/change_policy/<pattern>`, then delete the old policy. That's how the alerts went from 90 to 180 days.

**Monthly check** (read-only):

```bash
sudo curl -sk $CERT "$IDX/_cat/nodes?v&h=heap.percent,heap.current,heap.max"            # heap.percent under ~75
sudo curl -sk $CERT "$IDX/_cluster/health?pretty" | grep active_shards                   # under ~700
sudo curl -sk $CERT "$IDX/_cat/indices/wazuh-alerts-*?s=index:desc&h=index" | head -n 1  # today's date
sudo curl -sk $CERT "$IDX/_plugins/_ism/policies?pretty" | grep policy_id               # both policies exist
sudo curl -sk $CERT "$IDX/_cluster/settings?pretty" | grep job_interval                 # "60"
systemctl list-timers | grep wazuh-log                                                   # next run at 00:00
sudo grep -c "maximum shards open" /var/log/filebeat/filebeat                            # 0
df -h /
```

Cluster health shows **yellow**, not green: three `.opendistro-*` system indices want a replica, and a single node has nowhere to put one. Harmless (optionally set their replicas to 0). Proxmox showing memory above 100% for this VM is page cache, not pressure: judge by `free -m` (available), `vmstat` (`si`/`so` at 0) and the kernel log (no OOM kills).

| Symptom | Likely cause | Fix |
|---|---|---|
| "Invalid username or password" with the right password | Indexer heap full (`circuit_breaking_exception` in `journalctl -u wazuh-dashboard`) | Restart indexer, wait, restart dashboard; then check shards and that both policies exist |
| 0 new alerts, Filebeat log says "maximum shards open" | 1000-shard limit | Check the policies exist and are attached; delete old indices |
| `curl 192.168.30.2:9200` returns HTTP 000 | Indexer bound to loopback | Use `https://127.0.0.1:9200` |

Leave `/var/ossec/queue/vd` alone (about 15 GB): it's the CVE database for vulnerability detection, refreshed once a day (see [Vulnerability detection](#vulnerability-detection-feed-once-a-day-manager-host)). If more than 180 days of alerts are ever wanted, change the Wazuh index template from 3 shards to 1 per index first; not done yet.

## What's still ahead

The DNS allowlist-anomaly alerting once sketched here is done (Pi-hole regex + rule 100252, above), and the Vault VM maintenance-status pipeline is now live (JSON status log → rules 100500-100502 → #maintenance, see above). Remaining Wazuh build-out, tracked in `vaultwarden/ideas.md` idea #7:

- The **no-run-in-25h** deadman-equivalent rule (alert when no `phase=run` event arrives within 25h). NOT built, and awkward in Wazuh (rules fire on an event, not on its absence; and if the VM is dead the agent is too, so an on-box rule can't fire for the case that matters most). `DEADMAN_URL` stays as the external net for "the run never happened" rather than being replaced.
- Shipping the Vault VM's own `vw-logs/` + `bw-logs/` and FIM on `/srv/vw-data`, compose files, etc.
