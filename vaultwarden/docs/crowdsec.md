# CrowdSec

[← Vaultwarden overview](../README.md)

CrowdSec is integrated to provide active protection against brute-force, enumeration, and probing attacks by **automatically banning malicious IPs**. Vaultwarden writes structured logs to `/srv/vw-logs/vaultwarden.log` using extended logging; BunkerWeb writes access/error/modsec_audit logs to `/srv/bw-logs/`. CrowdSec parses both in real time via the parsers we ship in `crowdsec/parsers/` plus its own hub-installed parsers.

This setup builds on the [Vaultwarden collection by Dominic-Wagner](https://app.crowdsec.net/hub/author/Dominic-Wagner/collections/vaultwarden), with our own parser/scenario customizations and a custom whitelist for Vaultwarden's `/admin/diagnostics` page.

**References**:
- [Dominic-Wagner's Vaultwarden Collection](https://app.crowdsec.net/hub/author/Dominic-Wagner/collections/vaultwarden)
- [BunkerWeb CrowdSec plugin docs](https://docs.bunkerweb.io/) (proxy-side bouncer)
- [Dominic-Wagner on GitHub](https://github.com/Dominic-Wagner)

## **Vaultwarden Logging Configuration**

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

# Smaller burst than the VW default (50/60s), everything that works without being logged in.
# 5s because a phone waiting in "log in with device" asks every 4s, for up to 5 minutes
UNAUTHENTICATED_RATELIMIT_MAX_BURST=20
UNAUTHENTICATED_RATELIMIT_SECONDS=5
```

This stack-orders the throttles from cheapest to most-targeted. CrowdSec then evaluates the resulting log lines against scenarios with longer-window logic and issues real bans on top of these per-request throttles.

## **Containerized CrowdSec**

CrowdSec runs as its own container alongside BunkerWeb (replaces the previous host-installed setup). Two named volumes hold its persistent state:

* `crowdsec-db` → `/var/lib/crowdsec/data`, bouncer keys, console enrollment state, decisions database, community blocklist
* `crowdsec-config` → `/etc/crowdsec`, hub-installed collections + auto-generated config files

Three bind mounts deliver our custom config into the right CrowdSec stages:

* `./crowdsec/parsers:/etc/crowdsec/parsers/s01-parse/vaultwarden:ro`
* `./crowdsec/scenarios:/etc/crowdsec/scenarios/vaultwarden:ro`
* `./crowdsec/whitelists:/etc/crowdsec/parsers/s02-enrich/vaultwarden:ro`

Each mounts into a `vaultwarden/` subdir so the hub can keep ownership of the parent dir for its own symlinks. The acquisition files (`crowdsec/acquis.d/*.yaml`) are mounted **per-file** for the same reason, overlaying the whole `acquis.d` directory `:ro` would block CrowdSec from writing sibling files (e.g., from auto-installed acquisitions).

`crowdsec/config.yaml.local` is mounted per-file too, at `/etc/crowdsec/config.yaml.local`. CrowdSec merges it over the volume's `config.yaml` at startup, so our two changes (the Web UI's `trusted_ips` entry and the Prometheus listener) stay in git while `config.yaml` itself stays the image's own. Memory limit: 256M (was 192M, raised with the Web UI).

## **Custom Parsers, Scenarios, and Whitelists**

### **Parser**, `crowdsec/parsers/vaultwarden-logs.yaml`

Adapted from Dominic-Wagner's hub parser. Tags log events with `evt.Meta.log_type` values:

* `vaultwarden_failed_auth`, wrong master password, on the normal login and on `/api/two-factor/send-email-login` (checks the password too, the hub parser misses it)
* `vaultwarden_failed_admin_auth`, wrong admin token
* `vaultwarden_failed_2fa_totp`, TOTP failure
* `vaultwarden_failed_2fa_email`, Email-2FA failure

### **Parser**, `crowdsec/parsers/modsec-verdict.yaml`

Reads ModSecurity's block verdict (CRS rule 949110) out of BunkerWeb's `error.log` and sets the client IP, rule id and score for the `modsec-high-anomaly` scenario below.

Replaces the hub's `crowdsecurity/modsecurity` parser since 2026-12-24 (`DISABLE_PARSERS` on the crowdsec service uninstalls it at every start). That one also parses the raw request at the end of the log line, which caused two problems:

* **Missed bans**: a `\` anywhere in the URL, or a `[` in the path, and the whole line was dropped. The WAF still answered 403, but no ban followed. Found with a NemesIIS scan (CVE-2026-142748).
* **Fake IPs**: it took the client IP from after the URL, and ModSecurity 3.0.17 writes the decoded URL without escaping its quotes. A crafted URL could get an IP of the attacker's choice banned.

The hub's `bunkerity/bunkerweb-logs` parser has the same fake-IP problem on `error.log`, through the `Referer` header, so since the same day it only gets `access.log` (first document in `acquis.d/bunkerweb.yaml`).

Ours only reads the start of the line, before any text the attacker controls. That doesn't help against a whole fake line, which a line break (`%0A`) in the address could write through BunkerWeb's rate limiter; `server-http/uri-control-chars.conf` drops those requests first (see [bunkerweb.md](bunkerweb.md)). It needs the engine `On`: in `DetectionOnly` the verdict line has no client IP at the start, so nothing gets banned.

### **Scenarios**, `crowdsec/scenarios/vaultwarden-bf.yaml`

Two leaky-bucket scenarios, **tightened** from the hub defaults to suit a small homelab:

| Scenario | Filter | Capacity | Leakspeed | Blackhole | What it catches |
|----------|--------|----------|-----------|-----------|-----------------|
| `Dominic-Wagner/vaultwarden-bf` | All `vaultwarden_failed_*` log_types | 5 (was 20) | 5m (was 3m) | 4h | Repeated auth failures from one IP. ~6 attempts to overflow when paired with the 3/60s VW login throttle. |
| `Dominic-Wagner/vaultwarden-bf_user-enum` | `vaultwarden_failed_auth`, distinct usernames | 5 (was 20) | 30m | 4h | Multiple distinct emails from one IP, enumeration pattern. |

Legit user impact: 1–2 typos drains within minutes; never trips a ban.

### **Scenario**, `crowdsec/scenarios/modsec-high-anomaly.yaml`

A custom `type: trigger` scenario: bans an IP the instant ModSecurity scores a request as an attack. It keys on CRS rule **949110** (the inbound anomaly-score verdict) and fires at score **≥ 10** (read from the rule's operator-match `Value`, since the `[msg]` field is empty once the engine is blocking). One hit = a 4h ban enforced by both bouncers.

Used **instead of** the upstream `crowdsecurity/modsecurity` collection, whose scenario bans on a single CRITICAL-severity rule (too aggressive). The fields come from our own `modsec-verdict` parser above; `error.log` reaches it via the second `type: modsecurity` document in `acquis.d/bunkerweb.yaml`. The threshold of 10 is data-driven: with the engine `On`, legitimate traffic never reaches score 5, so 10 keeps a 2x margin while still catching lower-scoring / future "quiet" attacks.

### **Whitelist**, `crowdsec/whitelists/admin-diagnostics.yaml`

Drops Vaultwarden's intentional `/admin/diagnostics/*` and `/admin/does-not-exist` 4xx probes before the `crowdsecurity/http-admin-interface-probing` scenario sees them. Without this, opening the admin diagnostics page once self-locks you with a 4h ban. Since 2026-12-13 the panel lives on the LAN-only port 7002, whose log CrowdSec doesn't read, so diagnostics there can't ban anyway; the whitelist stays on as a safety net for a slip onto the public `/admin` (which now 404s). It was briefly unmounted that day and put back after a self-ban.

## **Blocklists**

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

## **Bouncers**

CrowdSec bans are enforced at **two layers**, both fed by the single home CrowdSec engine:

1. **In-stack at BunkerWeb** (always on): the built-in CrowdSec plugin (`USE_CROWDSEC: yes`, `CROWDSEC_API: http://10.89.1.60:8080`, `CROWDSEC_MODE: live`, `CROWDSEC_CACHE_EXPIRATION: 60`) asks LAPI about each client IP on demand (verdict cached 60s) and returns `403 Forbidden` at the nginx level for any matching IP, before the request reaches Vaultwarden. This is the inline / application-layer bouncer.

2. **At the edge VPS** (when the `public-dns01` + VPS topology is in use): `crowdsec-firewall-bouncer-nftables` on the VPS polls the same LAPI over the WG tunnel every 10s (auto-registered as `VPS_FW_BOUNCER` via the `BOUNCER_KEY_VPS_FW_BOUNCER` env var on the home crowdsec service in [`docker-compose.public-dns01.yml`](../docker-compose.public-dns01.yml), keyed off `CROWDSEC_VPS_BOUNCER_KEY` in `.env`). It programs nftables drop rules on the VPS, so banned IPs get dropped at the network edge before crossing the WG tunnel into home at all. Configured with `set-only: false` so the drop applies on every destination port, not just 80/443. Full install + config: [`vps/README.md` § "CrowdSec bouncer (block banned IPs at the VPS edge)"](../../vps/README.md).

The VPS layer is purely additive defense-in-depth on top of BunkerWeb's plugin: same engine making the decisions, two enforcement layers consuming them. If the VPS bouncer is ever down or absent, BunkerWeb still 403s; if BunkerWeb glitches mid-request, the VPS edge has already dropped most known-bad IPs. A new decision applies at the VPS edge within ~10s (its stream poll) and at BunkerWeb within 60s (live lookup cache). The VPS drops a banned IP on every port except WireGuard 51820/udp (since 2026-12-13, [`vps/crowdsec/crowdsec-nftables.nft`](../../vps/crowdsec/crowdsec-nftables.nft)): the home side of the tunnel connects from the home's shared public IP, and a ban on it used to kill the tunnel, the vault for everyone and the unban path with it.

This whole stack replaces the previous Cloudflare Workers bouncer (which enforced bans at Cloudflare's edge). The trade-off: bans now happen one hop later than the CF edge would, but the architecture works identically with or without Cloudflare in front, the engine + bouncers are operator-controlled, and there's no extra Worker to maintain or pay for.

## **CrowdSec Web UI**

[CrowdSec Web UI](https://github.com/TheDuffman85/crowdsec-web-ui) is a dashboard for the home CrowdSec engine: alerts with IP / AS / country details, active and expired decisions, manual bans and unbans, and a metrics page (parsers, bouncers, LAPI latency). It replaces `cscli` for day-to-day looking around; `cscli` keeps working as before.

```
admin workstation ──HTTPS :7001──▶ BunkerWeb's nginx (crowdsec-web-ui.conf, /ui-tls cert)
                                     └──HTTP, security network──▶ crowdsec-web-ui 10.89.1.50:3000
                                                                    ├──▶ crowdsec 10.89.1.60:8080 (LAPI, watcher login)
                                                                    └──▶ crowdsec 10.89.1.60:6060 (Prometheus metrics)
```

**Where and how it's reached**

* A `crowdsec-web-ui` service in all three compose files, on the `security` network only, with the fixed address `10.89.1.50`. It publishes no host port.
* `https://vaultwarden-home:7001`, served by a plain nginx `server` block in [`bunkerweb/custom-configs/http/crowdsec-web-ui.conf`](../bunkerweb/custom-configs/http/crowdsec-web-ui.conf) with the same internal-CA cert as the 7000 UI. `bunkerweb` publishes `7001:7001`.
* Not a BunkerWeb service on 443: that listener only takes PROXY-protocol connections from the edge VPS, so a vhost there would be reachable from the internet and never from the LAN. 7001 is in no VPS_TUNNEL rule, and OPNsense lets only the admin device in (see [Admin Web UI access](infrastructure.md#admin-web-ui-access-ports-7000-7001-and-7002)).
* CrowdSec has a fixed address too (`10.89.1.60`), and the bouncer and the web UI use it instead of the name. While the containers get recreated, podman doesn't know the name for a moment and asks the Pi-hole on dmz-gw, which blocks it and pings #dns-block.
* The server block proxies to the **IP**, not the container name. nginx resolves names once at startup and refuses to start if one doesn't resolve, so a stopped Web UI would otherwise take nginx, and the vault, down with it. With the IP, a stopped Web UI is just a 502 on 7001.
* Same nginx as the vault: a syntax error in that file stops nginx from loading. Check the vault still answers after any change to it.
* Own log files, `/srv/bw-logs/crowdsec-ui-access.log` and `crowdsec-ui-error.log`, so the UI's API polling stays out of the `access.log` / `error.log` that CrowdSec parses. Rotated with the rest of `/srv/bw-logs/*.log` by BunkerWeb's own logrotate (see [Log Rotation](logging.md#-log-rotation)).

**Login and permissions**

* Local admin account with password + TOTP, created on the first visit (the UI has no account until then, so create it right after the first start). No passkeys.
* The UI logs into LAPI as the watcher machine `crowdsec-web-ui`, password `CROWDSEC_WEBUI_PASSWORD` in `.env`. CrowdSec has no env var to pre-register a machine (unlike the `BOUNCER_KEY_*` bouncers), so it's registered once by hand and lives in the `crowdsec-db` volume; re-run it if that volume is ever rebuilt:
  ```bash
  podman exec crowdsec cscli machines add crowdsec-web-ui --password '<CROWDSEC_WEBUI_PASSWORD>' -f /dev/null
  ```
  `-f /dev/null` matters: without it, `cscli` overwrites the container's own credentials file.
* Full admin (bans, unbans, alert deletion). Deleting alerts needs more than the login: LAPI only allows it from an address in `api.server.trusted_ips`. [`crowdsec/config.yaml.local`](../crowdsec/config.yaml.local) adds exactly `10.89.1.50` next to loopback, not the whole `security` network, so BunkerWeb doesn't get that permission.

**What it shows**

* 30 days of history (`CONFIG_CROWDSEC_SYNC_LOOKBACK`). CrowdSec flushes its own alerts after 7 days by default, so days 8-30 only exist in the UI's cache.
* Only local alerts and bans: the default feed leaves out the community blocklist (CAPI) and subscribed lists. Those are ~115k IPs that would bury the handful of local bans and load the CrowdSec container on every sync; they keep being enforced either way.
* Metrics page from `http://10.89.1.60:6060/metrics` (`level: full`, set in `config.yaml.local`). 6060 isn't host-published, so it's reachable on the `security` network only.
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
