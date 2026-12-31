# Homelab

This repository contains my personal **homelab configurations and scripts**, one folder per machine. At its center is a self-hosted **Vaultwarden**, behind **BunkerWeb** (WAF) and **CrowdSec**, reachable through a small **edge VPS** over WireGuard. Around it: **OPNsense** with one VLAN per role, **Pi-hole**, a **Wazuh** SIEM that collects every host's logs and posts what matters to Discord, a **Suricata** sensor, the **Proxmox** host, the **UniFi** Wi-Fi, and **TrueNAS** pulling logs and encrypted backups. It includes everything from Docker / Podman Compose files to the nightly maintenance and health-check scripts that keep it all updated and watched. A **Minecraft server** and an **HTTPS certificate generator** live here too.

The goal is to **share my setup publicly** so others can learn, adapt, or get inspiration for their own homelab environments. The only thing I kindly ask is that if you find something that could improve security or make the setup better, please let me know so I can learn and improve as well.

The network diagram is on my portfolio: [portfolio.carvalhofer.lu/#network](https://portfolio.carvalhofer.lu/#network).

---

## 📂 Repository Structure

```
Homelab/
├── pihole/
│   ├── .env
│   ├── README.md
│   ├── blocklist.txt
│   ├── cookielist_whitelist.txt
│   ├── docker-compose.yml
│   ├── main.sh
│   ├── manual_domains_block.txt
│   ├── mycustom_list.txt
│   ├── root_crontab.txt
│   ├── pihole-shutdown.service               # systemd hook: docker compose down on every shutdown/reboot
│   ├── start-containers.sh
│   └── host-hardening/                       # Pi-hole VM hardening as deployed: sshd, fail2ban, sudo, modules, sysctl
│
├── vaultwarden/
│   ├── .env.template
│   ├── README.md                             # the overview: highlights, diagram, links to the docs
│   ├── docs/                                 # topic docs: infrastructure, deployment, BunkerWeb, CrowdSec, egress, hardening, logs, automation, backups
│   ├── REBUILD.md
│   ├── RESTORE.md
│   ├── ideas.md
│   ├── docker-compose.public-dns01.yml       # WHAT I RUN: direct host ports 80+443 + ACME DNS-01, paired with the edge VPS in vps/ (TCP passthrough + PROXY protocol)
│   ├── docker-compose.public-http01.yml      # reference only, not running it: direct host ports 80+443 + ACME HTTP-01
│   ├── docker-compose.cf-tunnel.yml          # reference only, not running it: Cloudflare Tunnel + ACME DNS-01 (CF terminates TLS at edge, sees plaintext password-manager traffic, unacceptable for this threat model)
│   ├── poduser_crontab.txt
│   ├── root_crontab.txt
│   ├── vault-shutdown.service                # systemd hook: podman-compose down as poduser on every shutdown/reboot
│   ├── host-config/                          # Vault VM config as deployed: proxy env, logrotate, podman
│   ├── host-hardening/                       # Vault VM hardening as deployed: sshd, fail2ban, sudo, modules, sysctl (every VM keeps its own copies)
│   ├── bunkerweb/                            # mounted into the BunkerWeb container
│   │   ├── robots.txt
│   │   ├── security.txt
│   │   └── custom-configs/                   # http / server-http / modsec / modsec-crs overlays
│   ├── crowdsec/                             # mounted into the CrowdSec container
│   │   ├── acquis.d/                         # log acquisition (BunkerWeb + Vaultwarden)
│   │   ├── parsers/                          # custom Vaultwarden log parser
│   │   ├── scenarios/                        # tightened bruteforce + user-enum scenarios
│   │   └── whitelists/                       # admin-diagnostics false-positive drop
│   └── scripts/
│       ├── root_scripts/                     # nightly orchestrator + phase scripts
│       │   ├── lib.sh
│       │   ├── main.sh
│       │   ├── backup.sh
│       │   ├── docker-update.sh
│       │   ├── system-update.sh
│       │   └── reboot.sh
│       ├── setups_scripts/                   # one-time installers (age + minisign pinning)
│       │   ├── setup-age.sh
│       │   └── setup-minisign.sh
│       └── poduser_scripts/
│           └── start-containers.sh
│
├── dmz-gw/                                   # targets the DMZ gateway VM (dmzgw-home): the Vault VM's only DNS (Pi-hole allowlist + DoH) and HTTP/HTTPS egress (Squid), in its own VLAN (since 2026-11-28)
│   ├── README.md
│   ├── vault_domains_allow_dns.txt           # Pi-hole allowlist for the Vault VM (Default group; the Squid allowlist in Pi-hole's syntax; consumed via Pi-hole's "Add allowlist" URL feature, by its raw GitHub URL)
│   ├── docker-compose.yml, containers.conf   # Pi-hole + dnsproxy (rootless Podman as poduser), container log settings
│   ├── main.sh                               # nightly update: images, gravity, apt, reboot only if needed
│   ├── start-containers.sh, dmzgw-shutdown.service # start at boot, clean stop on every shutdown/reboot
│   ├── root_crontab.txt, poduser_crontab.txt
│   ├── agent-localfile.xml, host-maint.localfile.xml # what its Wazuh agent reads
│   ├── logrotate-maint-status, logrotate-vault-dns
│   ├── host-hardening/                       # dmz-gw hardening as deployed: sshd, fail2ban, sudo, modules, sysctl
│   └── squid/                                # as deployed on dmz-gw
│       ├── squid.conf                        # the rules, go at the top of the stock file
│       ├── vault_domains_allow_proxy.txt     # the allowlist
│       └── dmzgw-hardening.conf, systemd-hardening.conf, apparmor-local-usr.sbin.squid
│
├── vps/                                      # targets the public-facing edge VPS (Hetzner CX23 Falkenstein, TCP passthrough back home via WireGuard with PROXY protocol for real-IP preservation, no TLS termination on the VPS)
│   ├── README.md                             # VPS provisioning + ops doc (Hetzner setup, PTR, DNS, UFW, WireGuard, nginx stream + PROXY, OPNsense WG, CrowdSec firewall bouncer)
│   ├── crowdsec/                             # CrowdSec firewall bouncer config (nftables, pulls bans from home LAPI over the WG tunnel, drops banned IPs at the VPS edge, WireGuard exempt)
│   ├── nginx/                                # nginx stream config (raw TCP passthrough with PROXY protocol)
│   ├── dnscrypt-proxy/                       # the VPS's own DNS: Quad9 over DoH
│   ├── sshd_config-vps, jail-vps.local, sudoers-hardening, ... # hardening files as deployed, directly in the folder
│   ├── scripts/                              # nightly maintenance: main.sh (apt, reboot only if needed) + root_crontab.txt
│   └── wireguard/                            # WG tunnel config template
│
├── wazuh/                                    # Targets the wazuh-home VM (Wazuh manager) + the sidecars on dmz-gw and the Vault VM; full layout in its README
│   ├── README.md
│   ├── UPGRADE.md                            # Wazuh upgrade: manager first, then the agents (all apt-held)
│   ├── dns/ modsec/ fail2ban/ squid/ dpkg/ maintenance/ opnsense/ pve-health/ unifi/   # one folder per pipeline: manager rules + agent localfiles
│   ├── manager/ integrations/ retention/     # manager-wide config, the Discord integrator, index retention
│   ├── scripts/                              # nightly main.sh + upgrade-wazuh.sh (manager host)
│   ├── host-hardening/                       # wazuh-home hardening as deployed: sshd, fail2ban, sudo, modules, sysctl
│   ├── shutdown/after-indexer.conf           # systemd drop-in: wazuh-indexer stops last on shutdown
│   └── sidecar/
│       ├── pihole/                           # pihole-ftl-tail (on dmz-gw): one JSON event per Vault VM DNS query
│       └── vault/                            # modsec-tail (on the Vault VM): one JSON event per WAF match
│
├── minecraft-server/
│   ├── README.md
│   ├── .env.template
│   ├── docker-compose.yml                    # velocity + velocity-lan + minecraft (Fabric)
│   ├── vps-nginx-snippet.conf                # VPS-side nginx stream block (PROXY protocol on)
│   ├── FabricProxy-Lite.toml.example         # backend mod config; deploy to data/config/FabricProxy-Lite.toml
│   ├── backup.sh                             # RCON-warned tar of data/
│   ├── crontab.txt                           # reference crontab entry (user main) for backup.sh
│   ├── velocity/                             # VPS-facing Velocity (PROXY-protocol input, modern forwarding out)
│   │   ├── velocity.toml
│   │   └── forwarding.secret.example
│   └── velocity-lan/                         # LAN-facing Velocity (plain TCP input, modern forwarding out)
│       ├── velocity.toml
│       └── forwarding.secret.example
│
├── https-generator/
│   ├── README.md
│   └── generate_cert.sh
│
├── nids/                                     # nids-home: Raspberry Pi 5 Suricata sensor on the switch's mirror port
│   ├── README.md                             # build record: mirror, NICs, NVMe boot, Suricata, EveBox, tuning, to-do
│   ├── disable.conf                          # silenced SPAN-artifact SIDs
│   ├── suricata-offload-eth0.service         # NIC offloads off on the capture port
│   ├── logrotate-suricata, evebox.yaml       # rename + reopen rotation, EveBox (TLS, auth)
│   ├── agent-localfile.xml, eeprom-config.txt # eve.json to Wazuh (stats lines skipped), NVMe-first boot order
│   ├── nm-dispatcher-dhcp-ntp.sh             # NTP server from the DHCP lease into timesyncd
│   ├── host-hardening/                       # the Pi's own hardening files, as deployed
│   ├── main.sh                               # nightly update (EEPROM check, reboot only if needed)
│   ├── root_crontab.txt
│   └── nids-shutdown.service                 # placeholder: clean stop of Suricata on shutdown
│
├── opnsense/                                 # the firewall box (separate hardware)
│   ├── README.md                             # hardware, OS, plugins, time (chrony with NTS), SSH
│   ├── opnsense-monitor.py                   # health every 5 min -> #opnsense-health, nightly update check -> #maintenance (syslog to Wazuh)
│   └── actions_homelab.conf                  # configd actions, so both show up in OPNsense's Cron GUI
│
├── proxmox/                                  # the Proxmox host the VMs run on
│   ├── README.md                             # hardware, ZFS mirror, ARC limit
│   ├── zfs.conf                              # /etc/modprobe.d/zfs.conf: the 3 GiB ARC limit
│   ├── chrony-local-opnsense.sources         # /etc/chrony/sources.d/: OPNsense as the preferred NTP server
│   ├── smartd.conf                           # /etc/smartd.conf: weekly short + monthly long SMART self-tests
│   ├── cpu-affinity.md                       # the exposed VM on its own physical core
│   ├── main.sh                               # nightly update CHECK (lists waiting packages, never upgrades)
│   ├── pve-health.py                         # health check every 5 min (ZFS, SMART, temps, NIC, ECC, kernel) -> #pve-health
│   ├── pve-health.service / .timer           # its systemd unit + 5-min timer
│   ├── logrotate-pve-health                  # /etc/logrotate.d/pve-health
│   ├── sshd_config-pve                       # Proxmox's sshd_config: 2222, root by key only, fetcher SFTP block
│   ├── jail-pve.local                        # /etc/fail2ban/jail.local
│   ├── root_crontab.txt
│   └── pve-overview                          # one-shot host + VM resource snapshot (run as root on the host)
│
├── truenas/                                  # truenas-home: the storage VM (TrueNAS SCALE); pulls every host's logs + the backups, copies the Vault backups off-site
│   ├── README.md                             # the VM (disks, shares, apps), its own SSH, the pull script
│   ├── truenas-script.sh                     # the daily pull + Storage Box upload (TrueNAS cron job, 05:45)
│   └── truenas-script.env.example            # template for its host values (hosts, ports, keys, Storage Box); the real one stays on TrueNAS
│
└── unifi/                                    # unifi-home: UniFi OS Server VM (controller for the access points)
    ├── README.md                             # VM, ports, updates, clean shutdown, cert, backups, hardening, Wazuh agent + syslog, pull
    ├── channel-plan.svg                      # picture for the README: 5 GHz channels vs the weather radar band
    ├── main.sh                               # nightly update (Debian only; reports the UniFi versions) + UniFi backups
    ├── backup.env.example                    # template: the svc-backup login main.sh downloads the System Backup with
    ├── root_crontab.txt, logrotate-maint-status
    ├── agent-localfile.xml                   # fail2ban.log + the nightly status line to Wazuh
    ├── uosserver-stop-order.conf             # drop-in: the container stops before the uosserver user's systemd
    └── host-hardening/                       # the VM's own hardening files, as deployed
```

---

## 🛠 Services

### **Pi-hole**

Runs on a **dedicated Debian 13 VM in Proxmox**, alone in its own VLAN (VLAN 25), serving the LAN and the other internal VLANs. Until October 2026 it was an Ubuntu Server VM next to a `proxy-home` VM for Squid; the two were merged into one Debian 13 VM, and on 2026-11-28 Squid and the Vault VM's DNS moved on to the dedicated **dmz-gw** VM (see Vaultwarden below), so this is a plain Pi-hole again.

* **Features**

  * Network-wide ad and tracker blocking
  * DNS-over-HTTPS (DoH) to Quad9 via `adguard/dnsproxy`, bound to loopback only so it can't be reached off-box
  * SafeSearch forced on Google, Bing and DuckDuckGo with CNAME records
  * HTTPS-only web interface on port 443
  * Fixed settings as `FTLCONF_*` in the compose (upstream, HTTPS port, NTP off, SafeSearch, the reply-host settings that make `pi.hole` resolve over Tailscale); the ones edited now and then (local DNS records, wpad sinkholing, reverse servers back to OPNsense Unbound, `bogusPriv`) are set in the web UI and listed in the Pi-hole README
  * Custom blocklists, manual domain blocking, and a cookie-consent platform whitelist to prevent banner breakage
* **Scripts**

  * `main.sh` for daily maintenance (gravity update → stop containers → image update → system update → reboot only if the update needs it, otherwise start the containers again), ending with a status line for the nightly Discord report
  * `start-containers.sh` to bring services up at boot
  * `root_crontab.txt` documenting the cron entries

---

### **Vaultwarden**

Self-hosted password manager running on a **dedicated Debian 13 VM in Proxmox**, tagged onto **VLAN-DMZ** via a VLAN-aware Proxmox bridge. Containers run under **rootless Podman** as a non-privileged `poduser`. The reverse-proxy / WAF / bouncer layer was migrated from **Caddy + Certbot + a Cloudflare Workers bouncer (host-installed CrowdSec)** to a single **BunkerWeb** all-in-one container, with CrowdSec also moved into a container.

* **Edge & proxy**

  * **Hetzner Cloud VPS (CX23, Falkenstein)** as the public-facing edge today. Runs nginx as a raw TCP **stream proxy** with **PROXY protocol** for ports 80 / 443 and forwards every byte over an encrypted **WireGuard tunnel** back to OPNsense, which routes the inner connection to BunkerWeb on the DMZ VLAN. Crucially, **TLS terminates at home, not at the VPS**, the Let's Encrypt private key never leaves the home BunkerWeb container, so a VPS compromise yields encrypted streams only. PROXY protocol preserves the real client IP through the chain so CrowdSec / rate-limiting / country blacklist all work on real visitors. Full provisioning runbook in [`vps/README.md`](vps/README.md).
  * **BunkerWeb** at home handles ACME (Let's Encrypt DNS-01 via Cloudflare API), TLS termination, security headers, country / user-agent blacklists, rate limiting, ModSecurity / CRS WAF, and the CrowdSec bouncer in one place
  * Three mutually-exclusive compose flavors. **What I run**: `docker-compose.public-dns01.yml` (direct host ports 80+443 + DNS-01, paired with the edge VPS doing TCP passthrough with PROXY protocol). The other two, `docker-compose.cf-tunnel.yml` (Cloudflare Tunnel + DNS-01) and `docker-compose.public-http01.yml` (direct host ports 80+443 + HTTP-01), are kept in the repo as reference for anyone evaluating different deployment options for their own setup, but I'm not running them
* **Intrusion prevention**

  * **Containerized CrowdSec** with custom Vaultwarden parsers, tightened bruteforce + user-enumeration scenarios, and an admin-diagnostics whitelist
  * Bans enforced **inline at BunkerWeb** (returns 403), no separate Cloudflare Worker
* **Outbound isolation**

  * Egress is default-deny on the VM and routed through two upstream chokepoints, both on the **dmz-gw** VM, a small gateway alone in its own VLAN, so the Vault VM has no path to the home LAN at all ([`dmz-gw/`](dmz-gw/README.md)):

    * **Squid** for HTTP / HTTPS egress (the Debian package, hardened to run without root), enforced against a domain allowlist (`vault_domains_allow_proxy.txt`) and open to the Vault VM only
    * **Its own Pi-hole** for DNS, serving only the Vault VM: a strict allowlist with a `.*` deny, DoH-encrypted upstream to Quad9, and full per-query visibility via Wazuh (a sidecar turns every Vault VM query into an alert, rules in `wazuh/`)
* **Backups & redundancy**

  * Daily encrypted backups via **[age](https://github.com/FiloSottile/age)** (pinned binaries, public-key-only on the VM) and cryptographically signed with **[minisign](https://jedisct1.github.io/minisign/)** for tamper detection
  * Automated off-site replication to **TrueNAS** (local) and a **Hetzner Storage Box** (cloud)
* **Automation**

  * `scripts/root_scripts/main.sh` orchestrates the nightly cycle: stop containers → encrypted + signed backup → image update → full system update → unconditional reboot, with per-phase logs and 30-day retention
  * `scripts/setups_scripts/` pins the `age` and `minisign` binaries during VM rebuild / version bumps
  * `scripts/poduser_scripts/start-containers.sh` runs at `@reboot` to bring the stack back up
  * [`truenas/truenas-script.sh`](truenas/README.md) runs on the TrueNAS host to pull backups + logs and push the backups to Hetzner

See [`vaultwarden/README.md`](./vaultwarden/README.md) for the overview and [`vaultwarden/docs/`](./vaultwarden/docs/) for the full deployment, log-pipeline, and firewall documentation, [`vaultwarden/REBUILD.md`](./vaultwarden/REBUILD.md) for the VM rebuild procedure, and [`vaultwarden/RESTORE.md`](./vaultwarden/RESTORE.md) for backup-restore instructions.

---

### **Minecraft**

Fabric-based Minecraft server with a **Velocity** proxy in front for proper Mojang auth and real-IP forwarding. Same edge pattern as Vaultwarden: TCP passthrough from the public VPS over a WireGuard tunnel, no TLS termination on the edge.

* **Architecture**

  * VPS nginx (stream `proxy_pass` with `proxy_protocol on`) → WireGuard tunnel → `velocity` at home (decodes PROXY header, does the Mojang session check, forwards via Velocity's "modern" handshake) → Fabric backend with **FabricProxy-Lite** (trusts the forwarded online UUID + real client IP). The backend is in `online-mode=false` but operates effectively online via the verified handshake.
  * A second proxy instance, `velocity-lan`, listens on port 25566 for plain TCP so LAN players can connect directly without round-tripping through the VPS. Both proxies converge on the same backend with the same modern-forwarding secret.
* **Auth + whitelist**: pirate / cracked clients are rejected at Velocity (Mojang session check). The backend whitelist gates by real online UUIDs because the modern-forwarding handshake hands those over from Velocity, so `ENFORCE_WHITELIST=true` behaves exactly as on a vanilla `online-mode=true` server.
* **Mods**: not a published CurseForge / Modrinth modpack. Jars drop into `mods/` on the VM, and `itzg/minecraft-server` stages them into `/data/mods` on each boot. FabricProxy-Lite (+ its Fabric API dependency) is auto-installed from Modrinth via the `MODRINTH_PROJECTS` env var, matched to whatever MC + Fabric Loader versions you pinned in compose (the file ships with example values, change to suit your modpack).
* **Backups**: `backup.sh` warns players via RCON, stops the stack, tars `data/` into `backups/`, restarts, and prunes old logs. Cron-driven.

See [`minecraft-server/README.md`](./minecraft-server/README.md) for the full deployment runbook (VM, VPS, OPNsense), mod-add workflow, the CurseForge `AUTO_CURSEFORGE` alternative, and secret rotation.

---

### **HTTPS Generator**

* **Features**

  * Creates a **root CA** (ECDSA P-384, 20-year validity) for signing device certificates
  * Generates **device-specific certificates** (825-day validity for iOS compatibility) with proper SAN support

    * Hostname, `.localdomain`, optional **Tailscale tailnet** entries
    * Optional IP addresses
  * Single self-contained script, no external `openssl.cnf`; the configuration is generated inline at runtime
  * Configuration cached in `generator.conf` (gitignored)
* **Usage**

  * `generate_cert.sh` to create certificates for services or devices
  * Root CA (`rootCA.pem`) can be installed on devices (rename to `.crt` if needed)

---

### **Tailscale Windows VPN On-Demand**

This setup has been **migrated to its own dedicated repository**, which also covers Linux: [DiogoF-Hub/Tailscale-vpn-on-demand](https://github.com/DiogoF-Hub/Tailscale-vpn-on-demand).

---

## 🖥️ Proxmox: clean shutdown and start order

Every VM here can be shut down from the Proxmox **Shutdown** button (or with a plain `sudo poweroff` / `reboot` inside it) and stops its stack cleanly. Three pieces make that work. Redo all three when you rebuild a VM.

### 1. QEMU guest agent on every VM

The Shutdown button asks the guest to shut down through the agent. After that it's a normal OS shutdown: the agent runs no scripts of its own.

- In Proxmox: *VM → Options → QEMU Guest Agent → Enabled*.
- In the VM: Debian 13 and TrueNAS already ship `qemu-guest-agent`. Otherwise `sudo apt install qemu-guest-agent`.
- Shutdown + Start the VM from Proxmox once (a reboot from inside isn't enough, the agent's device only appears at a cold start), then check from the Proxmox host: `qm agent <vmid> ping` (no output = working).

Without the agent, Proxmox falls back to a virtual ACPI power-button press, which Debian also honours, just less reliably.

### 2. A shutdown hook per VM

During a shutdown systemd stops everything, and services with no order between them stop all at once. Each VM gets one small systemd file that puts its stack in the right place in that order:

| VM | Hook | What it does |
| --- | --- | --- |
| **Vaultwarden VM** | [`vaultwarden/vault-shutdown.service`](vaultwarden/vault-shutdown.service) | `podman-compose down` as `poduser`, before poduser's systemd stops (install: [`REBUILD.md`](vaultwarden/REBUILD.md) Phase 14) |
| **Pi-hole VM** | [`pihole/pihole-shutdown.service`](pihole/pihole-shutdown.service) | `docker compose down`, before Docker stops (install: [`pihole/README.md`](pihole/README.md) step 6) |
| **dmz-gw** | [`dmz-gw/dmzgw-shutdown.service`](dmz-gw/dmzgw-shutdown.service) | `podman-compose down` as `poduser`, before poduser's systemd stops (install: [`dmz-gw/README.md`](dmz-gw/README.md)) |
| **wazuh-home** | [`wazuh/shutdown/after-indexer.conf`](wazuh/shutdown/after-indexer.conf) | drop-in: the indexer stops last (install: [`wazuh/README.md`](wazuh/README.md)) |
| **UniFi controller** | [`unifi/uosserver-stop-order.conf`](unifi/uosserver-stop-order.conf) | drop-in: `uosserver.service` (Ubiquiti's) stops the container before the uosserver user's systemd would kill it (install: [`unifi/README.md`](unifi/README.md#clean-shutdown)) |
| **TrueNAS** | none | TrueNAS stops its own services and pool cleanly. Don't add files to its `/etc`, updates wipe them |

They run on every normal shutdown or reboot, the nightly ones included. Never on Proxmox's **Stop** button (that's pulling the plug), and never with a forced `reboot -f`. Never `systemctl stop` or `restart` a hook by hand: that runs its `down`.

### 3. Start/shutdown order on the Proxmox host

Each VM that starts at boot has its place in Proxmox's start order, so a VM only starts once the VMs it needs are up (TrueNAS first, then the Pi-hole VM, dmz-gw, wazuh-home, the Vault VM, and the UniFi controller last), and shutdown runs the other way round. The table, the reasons and the commands are in [`proxmox/README.md`](proxmox/README.md#vm-start-and-shutdown-order).

---

## 🔐 SSH on every host (post-quantum, since 2026-12-10)

After the NSA's December 2026 post-quantum advisory (it flags every elliptic curve except P-384 and P-521, and EdDSA, so Ed25519 too), every Linux host got the same three lines in its `sshd_config` (each host's copy is in its folder, e.g. [`vps/sshd_config-vps`](vps/sshd_config-vps)):

| What | Setting | Why |
|---|---|---|
| Key exchange | `KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com` | Post-quantum only, so a session recorded today can't be decrypted later. Termius uses ML-KEM; TrueNAS (OpenSSH 9.2) only knows sntrup761, under its `@openssh.com` name. |
| Host key | `HostKey /etc/ssh/ssh_host_ecdsa384_key` + `HostKeyAlgorithms ecdsa-sha2-nistp384` | The server proves who it is with a P-384 key only. The stock RSA, P-256 and Ed25519 key files stay in `/etc/ssh` but are never offered. |
| Login keys | `PubkeyAcceptedAlgorithms ecdsa-sha2-nistp521` | Admin and fetcher keys are ECDSA P-521, one pair per host, made in Termius (fetcher keys without a passphrase). An Ed25519 key can't come back by accident. |

* **Admin key:** added with Termius's *Export to host*, before the host's new `sshd_config` goes in (the export logs in with the old key).
* **Fetcher key:** public half in `/home/fetcher/.ssh/authorized_keys` as `from="<truenas-ip>",restrict ecdsa-sha2-nistp521 ...` (the VPS only `restrict`: the home IP behind CGNAT changes), private half on TrueNAS as `/root/.ssh/fetcher_<host>_ecdsa521` (600), named in `truenas-script.env`. `fetcher`'s password is locked on every host (`passwd -l`); key logins keep working because with `UsePAM yes` sshd leaves the lock check to PAM, which only looks at expiry.
* **TrueNAS learns each new host key by hand, never by a blind accept:** `ssh-keygen -R "[<host>]:<port>"`, then the host's `ssh_host_ecdsa384_key.pub` line appended to `/root/.ssh/known_hosts` as `[<host>]:<port> ecdsa-sha2-nistp384 AAAA...`. Termius asks once per device: compare with `ssh-keygen -lf /etc/ssh/ssh_host_ecdsa384_key.pub` on the host.
* **Rebuilding a host:** create the host key before sshd first starts with this config, or it won't start: `sudo ssh-keygen -t ecdsa -b 384 -N '' -C root@<host> -f /etc/ssh/ssh_host_ecdsa384_key`.
* **Check every pull from TrueNAS in one go** (each fetcher with only its own key):
  `bash -c '. /root/truenas-script.env; for p in VM VPS DMZGW WAZUH PIHOLE NIDS PVE UNIFI; do u=${p}_USER h=${p}_HOST o=${p}_PORT k=${p}_SSH_KEY; if echo bye | sftp -o IdentitiesOnly=yes -b - -P "${!o}" -i "${!k}" "${!u}@${!h}" >/dev/null 2>&1; then echo "OK $p"; else echo "FAIL $p"; fi; done'`

Exceptions: Proxmox keeps its own `root@pve-home` RSA key in `authorized_keys` (refused by the setting above; only a cluster would use it). UniFi's device SSH key is RSA-4096, because the controller only takes `ssh-rsa` or `ssh-ed25519`. The Hetzner Storage Box keeps its Ed25519 key: it has no SSH settings to change. OPNsense's own SSH is set in its web UI and also offers a post-quantum ML-DSA-44 host key, see [`opnsense/README.md`](opnsense/README.md#ssh-post-quantum-since-2026-12-10). TrueNAS's own SSH is set in its web UI too, see [`truenas/README.md`](truenas/README.md#its-own-ssh).

## 🔔 Monitoring and Discord alerts

Everything worth knowing about ends up in one private Discord server. **Wazuh** (the `wazuh-home` VM) collects the logs of every VM and decides what's worth a message, and one small script posts it to the right channel.

### How it works

```
log line on a VM ──► Wazuh agent ──► wazuh-home ──► decoder + rule ──► alert ──► custom-discord ──► webhook ──► Discord channel
                                     (manager)                                  (filters, formats,
                                                                                 picks the channel,
                                                                                 decides the @)

OPNsense, UniFi (controller, APs) ──► syslog (UDP 514, 5140) ──► rsyslog on wazuh-home ──► log file ──► manager, then as above
```

1. **Each VM writes what happens to a log file.** Some are standard (`fail2ban.log`, `dpkg.log`, Squid's `access.log`). Others are written for Wazuh on purpose: small sidecars turn Pi-hole's query database and ModSecurity's audit log into clean JSON lines, and every nightly maintenance script ends with one JSON status line. Three sources send syslog straight to wazuh-home instead of going through an agent: OPNsense its firewall log (UDP 514; it has no agent), the UniFi controller its activity log as CEF (UDP 5140; unifi-home's agent only ships its own fail2ban and maintenance lines), and the access points their own log (same port, only wrong Wi-Fi passwords are kept). rsyslog on wazuh-home writes each to a file the manager reads.
2. **The Wazuh agent on each VM ships those lines** to the manager on `wazuh-home`, encrypted, over TCP 1514.
3. **The manager decodes each line and runs it through the rules.** Each pipeline has its own block of rule IDs, and the rule's level says how serious it is. Everything is stored in the Wazuh dashboard (alerts 180 days), whether it reaches Discord or not.
4. **A few rules are wired to the integrator.** The `<integration>` blocks in the manager's `ossec.conf` decide which alerts are handed to `custom-discord`, a single Python script (stdlib only).
5. **`custom-discord` does the last step.** It drops what isn't worth a message (e.g. resolved DNS queries, repeats of the same firewall block within 3 minutes), builds a Discord embed, picks the channel's webhook, and adds an **@** only when something needs a look.

The webhook URLs and the @ live only on the manager, in `/var/ossec/integrations/discord-webhooks.json` (template: [`discord-webhooks.json.example`](wazuh/integrations/discord-webhooks.json.example)). Each Discord category has its own webhook bot (name + logo), so you can tell at a glance which host is talking. A channel whose webhook isn't set stays quiet; a host's maintenance report and #config-files fall back to Vaultwarden's #maintenance until theirs is set.

### The channels

**When you get an @:** every message in an alert channel pings. The nightly maintenance reports only ping when the run was degraded or failed, or when a container image was updated (a new release just went live). A plain 🟢 OK report arrives silently.

| Category | Channel | What posts there |
|----------|---------|------------------|
| General | #agents | a Wazuh agent has had no contact with the manager for 15 min (VM down or hung, agent stopped, network cut). A normal reboot's clean stop/start isn't posted. |
| General | #fail2ban | fail2ban banned an IP for SSH brute force, on any host (the VPS and Proxmox included); the message names the host. |
| General | #config-files | a nightly upgrade on any VM kept a locally edited config file and saved the package's new default as `.dpkg-dist`, so you can compare them. |
| Vaultwarden | #maintenance | the Vault VM's nightly report: backup, container images (old → new version), APT upgrades, reboot, and a newer `wazuh-agent` when one is out. |
| Vaultwarden | #modsecurity-blocks | BunkerWeb's WAF saw something that needs a look, always with an @: an official Bitwarden client was blocked (most likely a false positive), a server **response** looked like a leak (SQL error, stack trace, ...) and was blocked, or an attack that isn't in the list of known ones yet. Known attacks post nothing: they were blocked, and they're in Wazuh. |
| Vaultwarden | #dns-block | the Vault VM asked Pi-hole for a domain that isn't on its allowlist. |
| Vaultwarden | #squid-block | Squid refused an outbound request from the Vault VM (domain not allowlisted). |
| Vaultwarden | #firewall | OPNsense blocked a new connection from or to the Vault VM. |
| Vaultwarden | #crowdsec | planned: CrowdSec doesn't feed Wazuh yet, so nothing posts here for now. |
| Pi-Hole | #maintenance | the Pi-hole VM's nightly report: Docker images, APT, reboot or containers restarted, any problem (e.g. gravity update failed), and a newer `wazuh-agent` when one is out. |
| Wazuh | #maintenance | wazuh-home's nightly report: APT, reboot, and **a newer Wazuh version** for the held packages (the cue for [`UPGRADE.md`](wazuh/UPGRADE.md)). |
| VPS | #maintenance | the edge VPS's nightly report: APT, reboot, and an nginx update. |
| dmz-gw | #maintenance | dmz-gw's nightly report: gravity, Podman images, APT, the Squid checks, reboot or containers restarted. |
| NIDS | #maintenance | the Suricata sensor's nightly report: APT, reboot, the Pi's bootloader EEPROM. |
| PVE | #maintenance | the Proxmox host's nightly **check**: which packages are waiting for a manual upgrade in the GUI, a held `wazuh-agent` with a newer version, and whether an installed kernel still needs a reboot. |
| PVE | #pve-health | the Proxmox host's health check (every 5 min), only what's broken or about to break, always with an @: ZFS pool errors, a failing / gone disk or a failed self-test (the TrueNAS HDDs included), SSD life left at 85%, 75%, then every 5%, temperatures at the hardware's own limits, the NIC slow or down, ECC or PCIe errors, a VM killed or crashed, an unclean reboot. A lasting problem reminds once a day. |
| OPNsense | #maintenance | the firewall's nightly **check**: installed vs latest version, the packages waiting for a manual update in the GUI, a reboot needed, and a new major release. An @ the first night a new update shows up. |
| OPNsense | #opnsense-health | the firewall's health check (every 5 min), only what's broken, always with an @: the WAN down (and how long, once it's back), the WireGuard tunnel to the VPS down, Tailscale or a service stopped, the SSD (SMART, self-tests, life left), disk, CPU temperature, memory, the pf state table, the GUI certificate about to expire, an unclean reboot. |
| UniFi | #maintenance | the UniFi controller's nightly report: APT, reboot, whether the controller answers, the UniFi OS Server and UniFi Network versions, `old → new` with a link to the release notes after one of their automatic updates, and the two nightly UniFi backups (an @ if one failed). Also an access point's firmware update, right when it happens, with an @. |
| UniFi | #unifi | problems from the controller's activity log and the access points: an @ when a device goes offline or comes back, an update fails, an AP is underpowered, a client keeps getting disconnected, or a device gives a wrong Wi-Fi password 3 times in 10 min. |

Maintenance colours: 🟢 OK, 🔵 OK with updated container images, 🟠 degraded (finished, but something went wrong), 🔴 failed (the run stopped early, the message says at which step).

### What it can't tell you

- **wazuh-home itself being down.** It's the one that sends the messages, so if it's down, nothing arrives. Silence on a night with no 🟢 Wazuh report is the hint.
- **pve-home's health check stopping** (its timer disabled or broken). It posts only on a problem, so silence also looks like "all fine". A check that fails 3 runs in a row does ping; a timer that never fires doesn't.
- **A maintenance run that never started** (cron broken, VM off). The report fires when a run finishes. For the Vault VM, an external dead-man's switch (`DEADMAN_URL`) covers this.

Rule IDs, decoders, the integrator and every `<integration>` block are in [`wazuh/`](wazuh/README.md); the per-channel table with the exact rules is in [`vaultwarden/docs/logging.md` § Discord notifications](vaultwarden/docs/logging.md#discord-notifications).

---

## 🚀 Goals

* Keep configurations version-controlled and organized
* Share a reproducible and secure setup for self-hosted services
* Maintain well-documented automation that's easy to manage and evolve as the homelab grows

---

## ⚠️ Disclaimer

These configurations are tailored to my environment.
Before using them, **review and customize** for your own domain, network, and security settings.
