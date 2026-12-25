# Vaultwarden Setup

**This is my Vaultwarden setup, where I try to put every security control I reasonably can in front of one small password vault.** It's not paranoia, the threat model doesn't strictly need all of it; I just love the hustle of stacking defense-in-depth and watching the layers work together.

[Vaultwarden](https://github.com/dani-garcia/vaultwarden), the lightweight Bitwarden-compatible server, runs on a dedicated Debian 13 VM in Proxmox, alone in a DMZ VLAN, as rootless [Podman](https://podman.io/) containers owned by an unprivileged user with no sudo. [BunkerWeb](https://www.bunkerweb.io/) sits in front of it and [CrowdSec](https://www.crowdsec.net/) watches its logs. An edge VPS takes the public traffic, and two more VMs handle its egress (dmz-gw) and its monitoring (Wazuh). This page is the overview; the [docs](#-documentation) have the detailed how and why behind each piece.

Everything here is public for transparency and to help others learn, but you **must adapt the configuration to your own environment** before using it.

---

## 🧭 How it fits together

```
 client
   │  TCP 80/443 only
   ▼
 edge VPS (Hetzner) ───── nginx stream proxy: forwards the bytes + a PROXY header (real client IP)
   │                      CrowdSec firewall bouncer: banned IPs dropped in nftables
   │  WireGuard to OPNsense, the TLS inside is never opened
   ▼
 Vault VM (VLAN-DMZ) ──── BunkerWeb: TLS 1.3 + X25519MLKEM768, blacklists, rate limits,
   │                      ModSecurity + OWASP CRS (blocking), CrowdSec bouncer
   │                        └─▶ Vaultwarden
   │                      CrowdSec engine: one set of bans for both bouncers
   │
   ├── DNS ──────────▶ dmz-gw (own VLAN): Pi-hole, allowlist, every other name refused
   ├── HTTP/HTTPS ───▶ dmz-gw: Squid, domain allowlist
   ├── events ───────▶ wazuh-home (VLAN 30) ──▶ Discord
   └── backups ──────▶ pulled by TrueNAS ──▶ Hetzner Storage Box
```

**Each piece in the docs:** [edge VPS](docs/infrastructure.md#edge-vps-hetzner-cloud-cx23-falkenstein) · [one TLS session, end to end](docs/deployment.md#why-were-on-public-dns01-today) · [Vault VM](docs/infrastructure.md#proxmox-vm-on-vlan-dmz) · [BunkerWeb](docs/bunkerweb.md#%EF%B8%8F-bunkerweb-reverse-proxy--waf) · [ModSecurity / CRS](docs/bunkerweb.md#-modsecurity--owasp-crs-blocking-tuned) · [CrowdSec](docs/crowdsec.md#bouncers) · [Pi-hole](docs/egress.md#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility) · [Squid](docs/egress.md#-outbound-httphttps-proxy-squid-on-dmz-gw) · [Wazuh and Discord](docs/logging.md#discord-notifications) · [backups](docs/backups.md#replication)

---

## ⭐ Highlights

- **TLS ends at home, never at the edge.** The home line is behind CGNAT, so a small Hetzner VPS takes the public traffic, but it only forwards TCP over WireGuard, with the PROXY protocol carrying the real client IP. Each request is one TLS session from the client to BunkerWeb, so even a compromised VPS sees nothing but ciphertext. Cloudflare stays DNS-only for the same reason.\
  → [`deployment.md`](docs/deployment.md): [Why we're on `public-dns01` today](docs/deployment.md#why-were-on-public-dns01-today) · [`infrastructure.md`](docs/infrastructure.md): [Edge VPS](docs/infrastructure.md#edge-vps-hetzner-cloud-cx23-falkenstein)
- **Post-quantum key exchange and backups.** TLS 1.3 only, with the X25519MLKEM768 hybrid key exchange. Since 2026-12-10 the backups are encrypted to a hybrid ML-KEM-768 age key and signed with an SLH-DSA minisign key, so a copy stolen today can't be decrypted later ("harvest now, decrypt later").\
  → [`bunkerweb.md`](docs/bunkerweb.md): [Built-in features used](docs/bunkerweb.md#built-in-features-used) · [`backups.md`](docs/backups.md): [Key rotation 2026-12-10](docs/backups.md#key-rotation-2026-12-10-post-quantum)
- **A WAF that actually blocks.** ModSecurity with the OWASP Core Rule Set rejects attacks at paranoia level 2. It ran in detection-only mode for nearly two months before it was allowed to block, and the step up to PL2 blocking was gated on re-scoring 60 days of archived requests first. Every exclusion is documented with what triggered it and why it stays.\
  → [`bunkerweb.md`](docs/bunkerweb.md): [Paranoia levels](docs/bunkerweb.md#paranoia-levels-detection-pl2-blocking-pl2) · [Known exclusions list](docs/bunkerweb.md#known-exclusions-list) · [Tuning workflow](docs/bunkerweb.md#tuning-workflow)
- **One ban engine, two enforcement points.** CrowdSec reads the Vaultwarden and BunkerWeb logs with custom parsers and scenarios (failed logins, user enumeration, WAF anomaly scores), plus a few curated blocklists. Its bans are enforced inline by BunkerWeb and, on the VPS, as nftables drops before the traffic even enters the tunnel.\
  → [`crowdsec.md`](docs/crowdsec.md): [Parsers, scenarios, whitelist](docs/crowdsec.md#custom-parsers-scenarios-and-whitelists) · [Blocklists](docs/crowdsec.md#blocklists) · [Bouncers](docs/crowdsec.md#bouncers)
- **Two allowlists are the only way out.** Apart from mail (Mailjet), NTP and its Wazuh agent, the Vault VM reaches nothing directly, not even the home LAN. DNS goes through a Pi-hole that refuses every name not on its allowlist, HTTP/HTTPS through Squid's domain allowlist, both on a gateway VM in its own VLAN. Every DNS query the vault makes lands in Wazuh, and a refused one pings Discord.\
  → [`egress.md`](docs/egress.md): [Squid](docs/egress.md#-outbound-httphttps-proxy-squid-on-dmz-gw) · [DNS allowlist](docs/egress.md#dns-layer-allowlist-for-the-vault-vm-pi-hole-default-group) · [Unexpected-domain alerting](docs/egress.md#unexpected-domain-alerting) · [`infrastructure.md`](docs/infrastructure.md): [DMZ firewall rules](docs/infrastructure.md#-dmz-firewall-rules)
- **Isolated on the network and on the CPU.** The VM is alone in its DMZ VLAN. Inbound, OPNsense only lets the VPS's tunnel address in, on 80 and 443 (plus the CrowdSec API for the VPS bouncer); the two admin UIs are never reachable from outside. On the Proxmox host it has a physical core to itself, so it never shares one with another VM (SMT side channels).\
  → [`infrastructure.md`](docs/infrastructure.md): [Inbound from the edge VPS](docs/infrastructure.md#inbound-from-the-edge-vps-via-wireguard) · [Admin UI access](docs/infrastructure.md#admin-web-ui-access-ports-7000-7001-and-7002) · [CPU isolation](docs/infrastructure.md#cpu-isolation-on-the-host)
- **Everything is watched.** WAF events, every DNS query, every Squid request, firewall blocks, fail2ban bans and the nightly maintenance results reach the Wazuh manager through custom sidecars, decoders and rules, and each source posts to its own Discord channel.\
  → [`logging.md`](docs/logging.md): [Log pipeline](docs/logging.md#-log-pipeline) · [Discord notifications](docs/logging.md#discord-notifications)
- **Hardened from the app down to the host.** Every container drops all capabilities and adds back only what it needs, can't gain new privileges and has resource limits; Vaultwarden's root filesystem is read-only. Sign-ups, invitations, Sends, password hints and emergency access are off, and a login from an unknown device fails if its notification email can't be sent. The VM itself is audited with Lynis.\
  → [`hardening.md`](docs/hardening.md): [Container hardening](docs/hardening.md#-security-features) · [Vaultwarden settings](docs/hardening.md#-vaultwarden-configuration) · [Lynis pass](docs/hardening.md#%EF%B8%8F-host-hardening-lynis-work-in-progress)
- **Backups that restore anywhere.** Each night the stack stops so the SQLite database is at rest, then the data is encrypted, signed and bundled with the exact age and minisign binaries (Linux and Windows) needed to open it. The decryption key never touches the VM: it's kept offline on three USB sticks, one with me and two with other people who use the vault. TrueNAS pulls the bundle through an SFTP-only account whose key works from nowhere else, and copies it off-site to a Hetzner Storage Box; a tampered bundle fails verification before anything gets decrypted.\
  → [`backups.md`](docs/backups.md): [Bundle structure](docs/backups.md#backup-bundle-structure) · [Replication](docs/backups.md#replication) · [Failure modes](docs/backups.md#failure-modes-and-recovery) · [Decrypting a backup](docs/backups.md#-decrypting-a-backup) · [`automation.md`](docs/automation.md): [TrueNAS pull](docs/automation.md#off-site-replication-truenas-via-cron)
- **Maintenance that fails safe.** One nightly cron job backs up first (if that fails, nothing else runs), then updates the images and the system, and reboots once its safety checks pass. Its status becomes the nightly Discord report, and an external dead man's switch catches a night it didn't run at all.\
  → [`automation.md`](docs/automation.md): [Nightly run](docs/automation.md#recurring-root-nightly-via-cron) · [Policy summary](docs/automation.md#policy-summary)

---

## 📚 Documentation

| Doc | Jump to |
|---|---|
| [Infrastructure and network](docs/infrastructure.md) | [Edge VPS](docs/infrastructure.md#edge-vps-hetzner-cloud-cx23-falkenstein) · [Vault VM](docs/infrastructure.md#proxmox-vm-on-vlan-dmz) · [CPU isolation](docs/infrastructure.md#cpu-isolation-on-the-host) · [Host tuning](docs/infrastructure.md#host-tuning) · [dmz-gw VM](docs/infrastructure.md#dmz-gw-vm-pi-hole--squid-own-vlan) · [DMZ firewall rules](docs/infrastructure.md#-dmz-firewall-rules) · [Inbound from the VPS](docs/infrastructure.md#inbound-from-the-edge-vps-via-wireguard) · [Admin UI access](docs/infrastructure.md#admin-web-ui-access-ports-7000-7001-and-7002) · [Cloudflare](docs/infrastructure.md#-cloudflare) |
| [Configuration and deployment](docs/deployment.md) | [The `.env`](docs/deployment.md#environment-env) · [BunkerWeb admin UI](docs/deployment.md#bunkerweb-admin-web-ui) · [Three compose flavors](docs/deployment.md#three-compose-flavors) · [Why `public-dns01`](docs/deployment.md#why-were-on-public-dns01-today) · [Container runtime](docs/deployment.md#container-runtime) · [Startup as `poduser`](docs/deployment.md#-container-startup-and-podman-user-configuration) · [Podman aliases](docs/deployment.md#global-podman-compose-aliases) · [Cloudflare Tunnel (reference)](docs/deployment.md#-cloudflare-tunnel-reference-only-not-what-i-run) |
| [BunkerWeb](docs/bunkerweb.md) | [Why `:latest`](docs/bunkerweb.md#why-latest-and-what-it-costs) · [Built-in features](docs/bunkerweb.md#built-in-features-used) · [Custom configs](docs/bunkerweb.md#custom-configs-bunkerwebcustom-configs) · [Apex domain (HSTS preload)](docs/bunkerweb.md#apex-domain-hsts-preload) · [ModSecurity / CRS](docs/bunkerweb.md#-modsecurity--owasp-crs-blocking-tuned) · [Tuning workflow](docs/bunkerweb.md#tuning-workflow) · [Paranoia levels](docs/bunkerweb.md#paranoia-levels-detection-pl2-blocking-pl2) · [Known exclusions](docs/bunkerweb.md#known-exclusions-list) · [Security headers](docs/bunkerweb.md#-security-headers) |
| [CrowdSec](docs/crowdsec.md) | [Vaultwarden logging](docs/crowdsec.md#vaultwarden-logging-configuration) · [Containerized CrowdSec](docs/crowdsec.md#containerized-crowdsec) · [Parsers, scenarios, whitelist](docs/crowdsec.md#custom-parsers-scenarios-and-whitelists) · [Blocklists](docs/crowdsec.md#blocklists) · [Bouncers](docs/crowdsec.md#bouncers) · [Web UI](docs/crowdsec.md#crowdsec-web-ui) |
| [Egress](docs/egress.md) | [Squid](docs/egress.md#-outbound-httphttps-proxy-squid-on-dmz-gw) · [System-wide proxy settings](docs/egress.md#system-wide-proxy-configuration) · [`no_proxy`](docs/egress.md#critical-no_proxy-configuration) · [Pi-hole DNS](docs/egress.md#-outbound-dns-via-the-dmz-gw-pi-hole--wazuh-visibility) · [What Pi-hole sees](docs/egress.md#which-dns-queries-pi-hole-actually-sees-from-the-vault-vm) · [DNS allowlist](docs/egress.md#dns-layer-allowlist-for-the-vault-vm-pi-hole-default-group) · [Operations cheat sheet](docs/egress.md#operations-cheat-sheet) · [Unexpected-domain alerting](docs/egress.md#unexpected-domain-alerting) |
| [Hardening](docs/hardening.md) | [Container hardening](docs/hardening.md#-security-features) · [Vaultwarden settings](docs/hardening.md#-vaultwarden-configuration) · [Folder permissions and the ACL](docs/hardening.md#-folder-permissions-and-the-one-acl) · [Host hardening (Lynis)](docs/hardening.md#%EF%B8%8F-host-hardening-lynis-work-in-progress) · [Base pass](docs/hardening.md#base-hardening-pass-done) · [Next pass](docs/hardening.md#next-pass-pending) · [Deliberate skips](docs/hardening.md#deliberate-skips) |
| [Logs and alerts](docs/logging.md) | [Vault VM logs](docs/logging.md#vaultwarden-vm) · [dmz-gw logs](docs/logging.md#dmz-gw-vm) · [Wazuh agents](docs/logging.md#wazuh-agent-current-state) · [Discord notifications](docs/logging.md#discord-notifications) · [Where logs do NOT go](docs/logging.md#where-logs-do-not-go) · [Consumer summary](docs/logging.md#consumer-summary) · [Log rotation](docs/logging.md#-log-rotation) |
| [Automation](docs/automation.md) | [Nightly run](docs/automation.md#recurring-root-nightly-via-cron) · [One-time setup](docs/automation.md#one-time-root-during-vm-rebuild--version-bumps) · [Boot](docs/automation.md#boot-poduser-via-reboot) · [Shutdown](docs/automation.md#shutdown-systemd-unit) · [TrueNAS pull](docs/automation.md#off-site-replication-truenas-via-cron) · [Policy summary](docs/automation.md#policy-summary) |
| [Backups](docs/backups.md) | [Design principles](docs/backups.md#design-principles) · [Bundle structure](docs/backups.md#backup-bundle-structure) · [Replication](docs/backups.md#replication) · [Failure modes](docs/backups.md#failure-modes-and-recovery) · [Post-quantum key rotation](docs/backups.md#key-rotation-2026-12-10-post-quantum) · [age keys](docs/backups.md#-age-key-pair-generation) · [minisign keys](docs/backups.md#-minisign-key-pair-generation) · [Decrypting a backup](docs/backups.md#-decrypting-a-backup) · [Updating age / minisign](docs/backups.md#-updating-age--minisign) |

Runbooks: [`REBUILD.md`](REBUILD.md) rebuilds the VM from scratch, [`RESTORE.md`](RESTORE.md) restores a backup (a copy lives with the keys). Pending hardening and improvement ideas: [`ideas.md`](ideas.md).

The machines around the Vault VM have their own folders at the repo root (until 2026-12-11 they sat in this one): [`dmz-gw/`](../dmz-gw/README.md) (the Vault VM's DNS + HTTP/HTTPS egress gateway, with both allowlists), [`vps/`](../vps/README.md) (the edge VPS), [`wazuh/`](../wazuh/README.md) (the Wazuh manager, plus the sidecars that run on the Vault VM and dmz-gw) and [`truenas/`](../truenas/README.md) (the TrueNAS storage VM: the script that pulls the backups and logs, and copies the backups off-site).

---

## 📂 Structure

<details>
<summary>Folder tree</summary>

```
vaultwarden/
├── .env.template                              # Template showing which vars to set
├── REBUILD.md                                 # Step-by-step VM rebuild runbook
├── RESTORE.md                                 # Trusted restore runbook (verify, decrypt, extract); a copy lives with the keys
├── README.md                                  # This overview
├── ideas.md                                   # Numbered list of pending hardening / improvement ideas
├── docs/                                      # The topic docs listed in Documentation above
│
├── docker-compose.public-dns01.yml            # >>> WHAT I RUN TODAY <<< direct host-port exposure (80+443) + ACME via DNS-01, paired with the edge VPS in ../vps/ doing TCP passthrough + PROXY protocol
├── docker-compose.public-http01.yml           # Reference only (I do not run this): direct host-port exposure (80+443) + ACME via HTTP-01. Kept in the repo so others evaluating their own setup can see a working HTTP-01 example
├── docker-compose.cf-tunnel.yml               # Reference only (I do not run this): behind Cloudflare Tunnel + ACME via DNS-01. Kept for others; not used here because Cloudflare's edge TLS termination would see plaintext password-manager traffic, see the Three Compose Flavors table in docs/deployment.md for the full comparison
│
├── poduser_crontab.txt                        # Crontab entries for poduser (container @reboot startup)
├── root_crontab.txt                           # Crontab entries for root automation (nightly main.sh)
├── vault-shutdown.service                     # systemd unit: podman-compose down on every shutdown/reboot (REBUILD.md Phase 14)
│
├── host-config/                               # Vault VM config files as deployed: proxy env (5 files), logrotate (3), poduser's registries.conf + containers.conf, pcup/pcdown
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
│       │   ├── crowdsec-web-ui.conf               # HTTPS server on :7001 in front of the CrowdSec Web UI (LAN admin only)
│       │   └── vaultwarden-admin.conf             # HTTPS server on :7002 in front of Vaultwarden's /admin panel (LAN admin only)
│       ├── server-http/
│       │   ├── headers-passthrough-apply.conf     # Owns ALL outbound security headers (HSTS, CSP, COOP, ...)
│       │   ├── security-txt-lang.conf             # Per-path overrides for /robots.txt, /security.txt
│       │   ├── ipcheck.conf                       # /__ipcheck debug endpoint (caller's real IP as JSON)
│       │   ├── admin-block.conf                   # /admin answers 404 on the public vhost (panel is on :7002)
│       │   └── uri-control-chars.conf             # Drops addresses with a line break / control character (fake log lines)
│       ├── modsec/
│       │   └── exclusions-after-crs.conf          # Phase-3 (response-side) exclusions
│       └── modsec-crs/
│           ├── paranoia.conf                      # CRS detection / blocking paranoia level
│           └── exclusions-before-crs.conf         # Phase-1 (request-side) exclusions
│
├── crowdsec/                                  # Mounted into the CrowdSec container at the right stages
│   ├── config.yaml.local                      # Merged over CrowdSec's config.yaml: trusted_ips for the Web UI + Prometheus metrics
│   ├── acquis.d/                              # Per-source log acquisition definitions
│   │   ├── bunkerweb.yaml                     # BunkerWeb access.log + ModSecurity verdicts from error.log
│   │   └── vaultwarden.yaml                   # Tails Vaultwarden's vaultwarden.log
│   ├── parsers/
│   │   ├── vaultwarden-logs.yaml              # Custom parser (based on Dominic-Wagner's hub collection)
│   │   └── modsec-verdict.yaml                # ModSecurity block verdicts from error.log (replaces the hub's modsecurity parser)
│   ├── scenarios/
│   │   ├── vaultwarden-bf.yaml                # Custom bf + user-enum scenarios (tightened thresholds)
│   │   └── modsec-high-anomaly.yaml           # Bans on CRS anomaly score >= 10 (ModSecurity attacks)
│   └── whitelists/
│       └── admin-diagnostics.yaml             # Drops Vaultwarden's intentional /admin/diagnostics 4xx probes
│
└── scripts/                                   # Repo-side split by lifecycle / target user; root_scripts/ + setups_scripts/ deploy as they are under /root/vault/ on the VM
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
    └── poduser_scripts/                       # Deploys to poduser's home
        └── start-containers.sh                # @reboot cron target, waits for net+DNS, then podman-compose up -d

```

</details>
