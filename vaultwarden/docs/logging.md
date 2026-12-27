# Logs, alerts and log rotation

[← Vaultwarden overview](../README.md)

Every log the stack writes, what reads it (CrowdSec, the Wazuh agents), which Discord channel it ends up in, and how each one is rotated.

## 📋 Log Pipeline

A map of every log this stack writes, what each one captures, and what consumes it. Two VMs, two perspectives: the Vault VM itself and dmz-gw, its egress gateway.

### Vaultwarden VM

| Log file | What it captures | Currently consumed by | Future consumers |
|----------|------------------|------------------------|------------------|
| `/srv/vw-logs/vaultwarden.log` | Vaultwarden app log: failed logins, failed admin auth, failed 2FA (TOTP + email), app errors. Enabled via `EXTENDED_LOGGING=true` + `LOG_FILE` in compose. | CrowdSec (custom parsers in `crowdsec/parsers/vaultwarden-logs.yaml`, scenarios in `crowdsec/scenarios/vaultwarden-bf.yaml`) | Wazuh (planned, see [ideas.md](../ideas.md) #7 Phase B) |
| `/srv/bw-logs/access.log` | Every BunkerWeb HTTP request, 200s, 4xx, 5xx, all of it. The full request log. | CrowdSec (hub-installed parsers for nginx access patterns) | Wazuh (planned) |
| `/srv/bw-logs/error.log` | Nginx errors at the proxy layer (upstream timeouts, config issues, etc.), inline ModSecurity warnings, and BunkerWeb's `[ACCESS] denied access from <plugin>` lines. | CrowdSec (only our `modsec-verdict` parser: the ModSecurity verdicts), **`modsec-tail.py` sidecar** (only the `[ACCESS] denied` lines: `denied_by` on modsec events + `bw_deny` events) | Wazuh (planned) |
| `/srv/bw-logs/modsec_audit.log` | **Only WAF-triggered events** (`SecAuditLogParts ABCFHJKZ` with `RelevantOnly` selector): every CRS rule match with full request context. Engine is `On`/blocking as of 2026-06-16, see [ModSecurity / OWASP CRS](bunkerweb.md#-modsecurity--owasp-crs-blocking-tuned). | Operator (manual review during exclusion tuning), CrowdSec (via error.log inline), **`modsec-tail.py` sidecar** (flattens each transaction to `/var/log/modsec-events/events.log` for Wazuh) | , |
| `/var/log/modsec-events/events.log` | Flattened ModSecurity events from the `modsec-tail.py` sidecar: one JSON line per CRS-matched transaction (`event_type=bw_modsec`: the tiering fields `srcip / method / path / http_code / engine / rule_ids / anomaly_score / band / hostname / attacks / rule_msgs / matched_in / unique_id / blocked / client_name`, plus the full record unredacted: uri + query, headers, body, per-rule matched data, `raw`, `denied_by`, `lookup` / `lookup_safe`), and one per BunkerWeb plugin denial (`event_type=bw_deny`). Sidecar runs as the dedicated `modsectail` user. | Wazuh agent (tails as JSON; manager rules 100300-100305 + 100320-100321 in [`wazuh/modsec/manager-modsec-rules.xml`](../../wazuh/modsec/manager-modsec-rules.xml); `band=high` → #modsec Discord) | n/a |
| `/var/log/fail2ban.log` | fail2ban's own log: sshd-jail bans / unbans / jail lifecycle. Present on every host running the jail. | fail2ban itself, Wazuh agent (tails as syslog; manager `fail2ban-file` decoder + rule 100401; ban → #fail2ban Discord) | n/a |
| `/srv/bw-logs/vw-admin-access.log`, `vw-admin-error.log` | Requests to / errors of the Vaultwarden admin panel's 7002 server block (since 2026-12-13). Client address is the podman bridge, not the admin device (same reason as 7001 below). Kept separate so CrowdSec doesn't parse your own admin use (the diagnostics page fires 4xx tests on purpose). Rotated with the rest of `/srv/bw-logs/*.log`. | Operator (debugging) |, |
| `/srv/bw-logs/crowdsec-ui-access.log`, `crowdsec-ui-error.log` | Requests to / errors of the CrowdSec Web UI's 7001 server block. Client address is the podman bridge (rootless port forwarding SNATs), not the admin device. Kept separate so CrowdSec doesn't parse admin traffic. | Operator (debugging) |, |
| `/srv/bw-logs/bunkerweb.log`, `redis.log`, `scheduler.log`, `ui.log` | BW's own internal logs: scheduler runs, Redis state, web UI activity, top-level container output. | Operator (debugging) |, |
| `/srv/bw-logs/letsencrypt/*` | certbot logs from BW's bundled ACME flow. **Rotated internally by BW**, not in scope for the host logrotate config. | Operator (cert renewal debugging) |, |
| `/srv/logs/{main,backup,docker,system}/*.log` | Maintenance script logs, one file per phase per day. `main-YYYY-MM-DD.log` (orchestrator), `vault-backup-YYYY-MM-DD.log`, `update-YYYY-MM-DD.log` (docker), `system-autoupdate-YYYY-MM-DD.log`. 30-day retention enforced by `find -mtime +30 -delete` at the end of each phase script (NOT logrotate). | Operator, TrueNAS (pulled nightly via `truenas-script.sh`) | , (human-readable; the machine-readable summary is the JSONL row below) |
| `/srv/logs/status/vault-maint-status.jsonl` | Machine-readable maintenance status: one JSON line per phase (`emit_status` in `lib.sh`) plus a final `phase=run` rollup (`emit_run_summary` in `main.sh`), with `event_type=vault_maint`, `status`, the derived `vw_sev`, and detail (backup bundle size, images updated, apt package names, etc.). Single file; rotated host-side by logrotate (copytruncate). | Wazuh agent (tails as `log_format=json` via a single-file localfile; manager rules 100500-100502; the `phase=run` line → #maintenance Discord, green OK or @ on degraded/fail / updated images) | n/a |

### dmz-gw VM

| Log file | What it captures | Currently consumed by | Future consumers |
|----------|------------------|------------------------|------------------|
| `/etc/pihole/pihole-FTL.db` (host bind: `/home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db`) | Pi-hole FTL's SQLite database: one row per resolved query in the `queries` view, with normalized columns for timestamp / qtype / status / domain / client / forward. Authoritative source of "what happened to this query." | Sidecar daemon `pihole-ftl-tail.py` (polls every 10s, filters to Vault VM, emits one JSON line per query to `/var/log/vault-dns/events.log`). See [`wazuh/`](../../wazuh/) | Allowlist-anomaly extension to the sidecar (planned, see [ideas.md](../ideas.md) #7) |
| `/var/log/vault-dns/events.log` | Sidecar output: one JSON line per Vault VM DNS query with `srcip / qtype / query / status / status_code / blocked / forward`. | Wazuh agent (tails the file as `log_format=json`; manager auto-decodes with built-in JSON decoder; rules 100250 / 100251 / 100252 / 100253 in [`wazuh/dns/manager-rules.xml`](../../wazuh/dns/manager-rules.xml) fire per event) | n/a |
| `/var/log/squid/access.log` | Every request the Vault VM sends to Squid, allowed or denied. | Wazuh agent (localfile added by the agent installer; built-in squid decoder; denials → #squid, allowed requests → rule 100800) | n/a |

### Wazuh agent (current state)

Every Linux host in the homelab runs a Wazuh agent (all on the same version, all held, see below); OPNsense has no agent and sends syslog instead. The ones that matter for this stack:

| Host | Agent state | What's actually shipping |
|----|-------------|--------------------------|
| Vaultwarden VM | Installed, enrolled, **custom localfiles + sidecar** | `modsec-tail.py` sidecar (dedicated `modsectail` user) flattens BunkerWeb's `modsec_audit.log` (plus the `[ACCESS] denied` lines of `error.log`) to `/var/log/modsec-events/events.log`; agent ships it; manager rules 100300-100305 tier by CRS anomaly score (`band=high` → #modsec Discord). Plus the nightly `main.sh` JSON status log (`/srv/logs/status/*.jsonl`, single-file localfile) → manager rules 100500-100502 → #maintenance Discord. Still stock for `vw-logs/` / `bw-logs/` and FIM (see [ideas.md](../ideas.md) #7). |
| dmz-gw (agent `dmzgw-home`) | Installed, enrolled, **custom localfiles + sidecar daemon + installer-auto-discovered localfile** | DNS: `pihole-ftl-tail.py` daemon polls Pi-hole's FTL SQLite DB and emits structured JSON events to `/var/log/vault-dns/events.log`; agent ships those ([`../dmz-gw/agent-localfile.xml`](../../dmz-gw/agent-localfile.xml)); manager rules 100250-100253 produce per-query alerts (resolved L3, Pi-hole-policy block L6, upstream no-answer L4) using the built-in JSON decoder. Squid: the agent installer auto-detected Squid (installed first) and added the `/var/log/squid/access.log` localfile itself; Wazuh's built-in squid decoder handles it, `action=TCP_DENIED` → #squid Discord. Plus its nightly status line ([`../dmz-gw/host-maint.localfile.xml`](../../dmz-gw/host-maint.localfile.xml)) → #maintenance of the dmz-gw category. |
| LAN Pi-hole VM (agent `pihole-home`), `nids-home`, the Proxmox host (`pve-home`), the UniFi controller (`unifi-home`), the edge VPS (`vault-deb13-fsn1`), and `wazuh-home` itself (the manager reads its own file) | Installed, enrolled | Each host's nightly status line (`/var/log/maint-status.jsonl`) → rules 100510-100512 → #maintenance of its Discord category. `nids-home` also ships Suricata's `eve.json` ([`../nids/agent-localfile.xml`](../../nids/agent-localfile.xml)). The LAN Pi-hole no longer carries anything of the Vault VM's since the dmz-gw cutover. |
| Every host (Vault VM, dmz-gw, LAN Pi-hole VM, `wazuh-home`, `nids-home`, the Proxmox host, the UniFi controller, the edge VPS) | fail2ban localfile ([`../wazuh/fail2ban/fail2ban-agent.localfile.xml`](../../wazuh/fail2ban/fail2ban-agent.localfile.xml)) | Each runs an sshd jail on its real SSH port and tails `/var/log/fail2ban.log`; manager `fail2ban-file` decoder + rule 100401 fire on a ban (→ #fail2ban Discord, the Agent field says which host). |
| OPNsense (no agent) | Syslog to `wazuh-home` | `filterlog` over UDP 514 to rsyslog on `wazuh-home`, which keeps only the lines with the Vault VM as source or destination (`/var/log/opnsense/vault-filter.log`) and drops the rest; the manager tails that file, built-in pf decoder + rule 87701, rules 100700-100701 (→ #firewall Discord). Config in [`wazuh/opnsense/`](../../wazuh/opnsense/). |

The Wazuh apt repo (`packages.wazuh.com`) is configured on each VM, but **`wazuh-agent` is held** (`apt-mark hold wazuh-agent`; on `wazuh-home` the same goes for `wazuh-manager`, `wazuh-indexer`, `wazuh-dashboard` and `filebeat`), so the nightly updates never install a new agent by themselves. A remote (WPK) agent upgrade from the manager installs the package with `dpkg` and drops that hold, so every host's nightly script sets it again before `apt-get update` (and logs it). Two reasons: an agent must never be newer than the manager (the manager rejects it), and an unattended agent upgrade once stalled on a config-file prompt and took every agent down at once. Instead, the nightly scripts compare the installed and available versions and each #maintenance report shows **"wazuh-agent → x.y.z"** when a new one is out. All agents run the same version from the same repo, so the Vault VM's notice alone already covers every VM. `packages.wazuh.com` stays on the Vault VM's Squid allowlist (`dmz-gw/squid/vault_domains_allow_proxy.txt`) so the check (and the manual upgrade) works.

**Upgrading Wazuh** when the notice shows up: follow [`../wazuh/UPGRADE.md`](../../wazuh/UPGRADE.md). In short: Proxmox snapshot of `wazuh-home`, one `apt-get install --allow-change-held-packages` of its four packages (then check the indexer heap is still 3g), then the agents, remotely from the manager (`upgrade-wazuh.sh` does both in one run). The next nightly run of each host sets the agent hold again.

### Discord notifications

One `custom-discord` integrator on the manager posts every notification, one Discord channel per source, grouped by category (General, Vaultwarden, dmz-gw, Pi-Hole, Wazuh, VPS, PVE, NIDS). How the whole chain works, in plain words: [main README § Monitoring and Discord alerts](../../README.md#-monitoring-and-discord-alerts). The webhook URLs and the @ mention live in `/var/ossec/integrations/discord-webhooks.json` on the manager (`0640 root:wazuh`, not in the repo; the script only carries placeholders), so re-installing the script never resets them. Decoders, rules, the integrator and the `<integration>` blocks are all in [`wazuh/`](../../wazuh/).

| Channel | You get a message when | @ mention | Source → rules |
|---------|------------------------|-----------|----------------|
| Vaultwarden → #modsecurity-blocks | BunkerWeb's WAF sees a **new** attack: any modsec event, at any score, that's not in `known-attacks.json` yet. Once per attack (same rules muted 6 h); add it to the table and it goes quiet. Known ones (React2Shell, ...) stay in Wazuh only | yes | Vault VM `modsec-tail` sidecar → 100301-100303 |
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
| PVE → #pve-health | the Proxmox host's health check (every 5 min): ZFS, every disk's SMART (the TrueNAS HDDs included), SSD life left, temperatures, NIC, PCIe / ECC errors, VMs killed or crashed, unclean reboots. Only what is broken or about to break; a lasting problem reminds once a day | yes, always | `proxmox/pve-health.py` → 100902 (100901 = Wazuh-only notes) |
| UniFi → #maintenance | every night, the UniFi controller's update run: apt, reboot, controller check, UniFi versions (+ `old → new` after an automatic UniFi update) | on degraded / failed and on a UniFi update | unifi-home `main.sh` → 100511 / 100512 |
| General → #config-files | an upgrade kept a locally edited config file and saved the new default as `.dpkg-dist` (any VM) | yes | every agent's `dpkg.log` → 100601 |
| General → #agents | a Wazuh agent has had no contact with the manager for 15 min (VM down or hung, agent stopped, network cut). The clean stop/start of a normal reboot isn't posted. | yes | built-in rule 504 |

Planned, not built yet:

| Notification | Status |
|--------------|--------|
| **CrowdSec** decisions (an IP banned by a BunkerWeb scenario or a blocklist hit) | Planned. CrowdSec doesn't ship anything to Wazuh in this stack today (it feeds the BunkerWeb bouncer and the VPS firewall bouncer directly), so this needs its own pipeline, not just a Discord formatter. |
| **Maintenance run missing** (no summary in 25 h: VM dead, cron broken) | Not built. `DEADMAN_URL` is the external net for this today; the nightly summary only fires when a run completes. |

Also still ahead, tracked in [ideas.md](../ideas.md) #7: shipping the Vault VM's own `bw-logs/` + `vw-logs/`, and FIM.

### Where logs do NOT go

- **`stdout` for the application containers**, Vaultwarden's own log goes to `/srv/vw-logs/vaultwarden.log` (file mode), not container stdout. BW's logs likewise go to `/srv/bw-logs/`. Container stdout goes to one file per container, capped at 50 MB (`k8s-file` driver, poduser's [`containers.conf`](../host-config/containers.conf), since 2026-12-14; before that podman's default `journald`, which kept the journal at its 3 GB cap and made it the Vault VM's biggest SSD writer). Not in the journal, so not in Wazuh either. The file is deleted with its container, so after the nightly recreate `podman logs` only reaches back to that morning. Don't `podman logs` for application-level events, read the files.
- **Off-box, in real time, for the Vaultwarden VM's raw `vw-logs/` + `bw-logs/`**, not yet shipped to Wazuh (see [ideas.md](../ideas.md) #7). The Vault VM agent **does** now ship the flattened ModSecurity events (`/var/log/modsec-events/events.log`) and `/var/log/fail2ban.log`, but the raw `vaultwarden.log` / `access.log` / `error.log` are still only pulled to TrueNAS nightly, not streamed live.

### Consumer summary

- **CrowdSec**, tails `vaultwarden.log` + `access.log` + `error.log` (ModSecurity verdicts only) in real time, parses them, applies bouncer decisions back at BunkerWeb. The parser/scenario/whitelist files in `crowdsec/` are the contract between log format and detection rules.
- **TrueNAS**, pulls the encrypted backup bundle + the four `/srv/logs/{main,backup,docker,system}/` phase logs via scp using the `fetcher` user (see [Off-site replication](automation.md#off-site-replication-truenas-via-cron)).
- **Wazuh**, eight live pipelines into `wazuh-home`, each with per-channel Discord via the `custom-discord` integrator: DNS (dmz-gw's Pi-hole FTL sidecar → rules 100250-100253), ModSecurity (Vault VM `modsec-tail` sidecar → 100300-100305 + bw_deny 100320-100321, `band=high` pings), Squid (dmz-gw's access.log → built-in squid decoder, `TCP_DENIED` pings), fail2ban (every host → custom `fail2ban-file` decoder + 100401), maintenance (Vault VM `main.sh` JSON status log → 100500-100502, nightly #maintenance report), host maintenance (the `main.sh` status line of the LAN Pi-hole VM, dmz-gw, wazuh-home, nids-home, the Proxmox host and the VPS → 100510-100512, #maintenance of each host's Discord category), dpkg config files (every host's `dpkg.log` → custom `dpkg-conffile` decoder + 100601, #config-files), and OPNsense firewall blocks from / to the Vault VM (syslog → rsyslog keeps only the Vault VM's lines → built-in pf decoder + 100700-100701, #firewall). The Vault VM's own raw `vw-logs/` + `bw-logs/` are still not shipped (see [ideas.md](../ideas.md) #7).
- **Operator**, `tail -f` for live debugging; log files are the source of truth for everything except the BW internal scheduler/UI/Redis logs (those are debug-only).

---

## 🔁 Log Rotation

Vaultwarden, the modsec-tail sidecar's output, and the FTL-DB sidecar's output all append indefinitely and don't rotate themselves. BunkerWeb is the exception: it rotates its own logs from inside the container (see below), so there's deliberately no host config for `/srv/bw-logs`. Three host-side configs cover the rest across two VMs (two on the Vault VM, one on dmz-gw). They live in `/etc/logrotate.d/<name>`; the copies as deployed are in [`host-config/`](../host-config/) and [`dmz-gw/`](../../dmz-gw/), linked at each one below. Pi-hole's own `pihole.log` is rotated by Pi-hole's bundled logrotate setup, no extra config needed for that. On `wazuh-home`, the OPNsense firewall lines (`/var/log/opnsense/vault-filter.log`) rotate with `/etc/logrotate.d/opnsense`, which is in the repo at [`wazuh/opnsense/logrotate-opnsense`](../../wazuh/opnsense/logrotate-opnsense) (rsyslog reopens the file itself, so no `copytruncate` there).

`copytruncate` is **load-bearing** in every config below: the standard logrotate mode (rename + create new file) changes the file's inode, and CrowdSec tails by file descriptor, it would keep reading the renamed (eventually compressed-and-deleted) file forever and miss new entries. `copytruncate` keeps the same inode and truncates in place, so its open fd keeps seeing fresh writes uninterrupted.

### Vaultwarden VM

#### `/etc/logrotate.d/vaultwarden`

Repo copy as deployed: [`host-config/logrotate-vaultwarden`](../host-config/logrotate-vaultwarden).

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

Bounds the `modsec-tail.py` sidecar's output log (the flattened ModSecurity events the Wazuh agent ships). Repo copy as deployed: [`host-config/logrotate-modsec-events`](../host-config/logrotate-modsec-events). `copytruncate` so both the sidecar's append handle and the Wazuh agent's read handle stay valid across rotation.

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

Bounds the FTL-DB sidecar's output log. Repo copy: [`../dmz-gw/logrotate-vault-dns`](../../dmz-gw/logrotate-vault-dns) (the same block plus a one-line header). It moved with the sidecar from the LAN Pi-hole VM, whose copy was removed at the Vault VM's cutover. Install logrotate first if it isn't there (`sudo apt install logrotate`), then `sudo nano /etc/logrotate.d/vault-dns` and paste:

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

The machine-readable JSON status log is the exception: it's a **single file** (`/srv/logs/status/vault-maint-status.jsonl`) the Wazuh agent tails continuously, so it needs `copytruncate` rotation (same reason as `vault-dns` / `bunkerweb` above, keep the agent's open fd valid). Host-side `/etc/logrotate.d/vault-maint-status` (repo copy as deployed: [`host-config/logrotate-vault-maint-status`](../host-config/logrotate-vault-maint-status)):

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
