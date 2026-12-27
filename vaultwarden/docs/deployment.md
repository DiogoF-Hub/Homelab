# Configuration and deployment

[← Vaultwarden overview](../README.md)

How the stack is configured and started: the `.env` variables, the three compose flavors (only `public-dns01` runs, the other two are kept as references), the container runtime, the BunkerWeb admin UI, and how the containers start as `poduser`.

## ⚙️ Configuration Overview

### **Environment (`.env`)**

Defines the core variables for the setup. A template is provided at `.env.template`. Variables are grouped by domain:

```bash
# --- Infra ---
TZ=''
SERVER_NAME=''                 # The vault's hostname and the bare domain, separated by a space (e.g. vault.example.com example.com)

# --- ACME / Cloudflare ---
EMAIL_LETS_ENCRYPT=''          # Used as the ACME contact email
CLOUDFLARE_API_TOKEN=''        # Scoped Cloudflare token for DNS-01 challenges (used by public-dns01 and cf-tunnel; not needed for public-http01)
CLOUD_TOKEN=''                 # cloudflared tunnel token (cf-tunnel reference flavor only; not used today)

# --- BunkerWeb Web UI ---
UI_ADMIN_USERNAME=''           # Admin login for BunkerWeb's Web UI (port 7000); seeds the account on boot, skips the setup wizard
UI_ADMIN_PASSWORD=''           # 8+ chars, lower+upper+digit+special; mapped to BW's ADMIN_PASSWORD (UI_* namespaced so it doesn't clash with ADMIN_TOKEN). Avoid # and $ in .env

# --- CrowdSec ---
CROWDSEC_BOUNCER_KEY=''        # API key shared between CrowdSec LAPI and BunkerWeb's bouncer plugin (generate with `openssl rand -base64 48`)
CROWDSEC_VPS_BOUNCER_KEY=''    # API key of the firewall bouncer on the VPS (same value in its config there)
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
- **Never public.** 7000 is host-published but deliberately kept out of the VPS_TUNNEL firewall rules, so it's unreachable from the edge. Restrict it to your admin device at OPNsense (see [DMZ Firewall Rules](infrastructure.md#-dmz-firewall-rules)).

---

### **Three Compose Flavors**

Three `docker-compose.*.yml` files are provided. They are **mutually exclusive**, only one runs at a time, all three define the same service / volume / network names so a switchover is non-destructive. **I'm only running `public-dns01.yml`** (paired with the edge VPS in `vps/`); the other two are kept in the repo as fully-working references so anyone reading this evaluating their own setup can see what each option looks like.

| File | What I do with it | Public exposure | ACME challenge | When you'd pick it |
|------|-------------------|-----------------|----------------|--------------------|
| **`docker-compose.public-dns01.yml`** | **Running this in production** | Direct host ports 80 + 443 (TCP) | DNS-01 via Cloudflare API token | Used here in combination with an edge VPS doing TCP passthrough + PROXY protocol (see [`../vps/README.md`](../../vps/README.md)) since the home connection is CGNAT'd and Cloudflare-at-edge isn't acceptable for a password manager. Port 80 kept open for the http→https redirect convenience, NOT used for ACME (DNS-01 handles cert validation; no `/.well-known/acme-challenge/` exposed). Comment the `80:8080/tcp` line to close port 80 entirely if you don't want the redirect. UDP/443 (HTTP/3) deliberately not exposed because PROXY protocol is TCP-only. Requires DNS on Cloudflare for the API token. |
| **`docker-compose.public-http01.yml`** | Reference only (not running it) | Direct host ports 80/443 (TCP+UDP) | HTTP-01 | Direct exposure when home has a routable public IP. Simplest direct setup; origin IP is public. Port 80 MUST stay open for ACME validation. The PROXY-protocol env vars are present in this file too because the same VPS topology could in principle front this flavor; **remove them if you're running with TRUE direct exposure** (no upstream proxy), or BunkerWeb will reject every connection waiting for a PROXY header that never arrives. |
| **`docker-compose.cf-tunnel.yml`** | Reference only (not running it) | Cloudflare Tunnel (no public host ports; admin UIs on 7000/7001/7002 are host-published, LAN-only) | DNS-01 via Cloudflare API token | Outbound-only firewall, hidden origin IP, edge filtering at Cloudflare. **Reason I don't use this here**: Cloudflare terminates TLS at its edge and sees plaintext request bodies (admin token POSTs, master-password hashes), unacceptable for a password manager once you understand the threat model. Genuinely fine for non-sensitive services. Preserved as a working compose flavor; switching to it would be `podman-compose down` of the current flavor + `up -d` of this one (Podman networks + volumes carry state across cleanly). |

All three run the same four services: `bunkerweb` (proxy/WAF), `crowdsec` (LAPI + parsers), `crowdsec-web-ui` and `vaultwarden`. The `cf-tunnel` flavor adds a fifth, `cloudflared` (tunnel client).

On the VM the chosen file is saved as `docker-compose.yml`: the scripts and the shutdown unit call `podman-compose` without a file name.

The two `public-*` flavors share most of their configuration; the only meaningful differences are the ACME settings and the optional port-80 binding. Both omit the `tunnel` network and the `cloudflared` service.

#### Why we're on `public-dns01` today

The home ISP applies CGNAT, no routable public IPv4 reaches this network directly, so neither `public-*` flavor would work as-is from home. The current production deployment fronts the home BunkerWeb VM with a small Hetzner Cloud VPS (CX23, Falkenstein) running nginx as a raw TCP **stream proxy** with **PROXY protocol**: it receives external traffic on ports 80/443, prepends a PROXY header containing the real client IP+port, and forwards every byte over an encrypted WireGuard tunnel back to OPNsense, which routes the inner connection to BunkerWeb on the DMZ VLAN. **TLS terminates at home, not at the VPS**, the Let's Encrypt private key never leaves the home BunkerWeb container, so a compromise of the VPS yields encrypted streams only, no key material. PROXY protocol preservation means BunkerWeb sees the real visitor IP for every connection, so CrowdSec / rate-limiting / country blacklist all operate correctly.

Full setup (Hetzner provisioning, PTR records, DNS records, UFW + WireGuard + nginx stream config with `proxy_protocol on;`, OPNsense firewall rules, BunkerWeb's matching PROXY-receiver env vars) is documented in [`../vps/README.md`](../../vps/README.md). The DNS records (`A` only, no `AAAA`, for the public hostname) point at the VPS's IPv4 with Cloudflare proxying explicitly DISABLED (grey cloud); putting CF back in the proxy path would re-introduce the same TLS-termination problem the architecture exists to avoid.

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

To simplify container management while keeping output suppressed globally (the compose file lists every env var on startup, including secrets), two helper functions are defined system-wide. Drop them into `/etc/profile.d/podman_compose_aliases.sh` (repo copy: [`host-config/podman_compose_aliases.sh`](../host-config/podman_compose_aliases.sh), the same file on dmz-gw):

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

## 🌐 Cloudflare Tunnel (reference only, not what I run)

> **Status**: this section describes the `docker-compose.cf-tunnel.yml` flavor. **I'm not running this**, it's preserved in the repo as a fully-working reference for anyone evaluating their own setup. Production here runs `docker-compose.public-dns01.yml` paired with the edge VPS in `vps/`; see [`../vps/README.md`](../../vps/README.md) for that stack.
>
> Why I don't use cf-tunnel here: Cloudflare's TLS termination at edge sees plaintext request bodies (admin token POSTs, master-password hashes, login flow data), which is unacceptable in a password-manager threat model. Documentation kept below so the alternative is fully understood and so the comparison in [`../vps/README.md`](../../vps/README.md) "Why a VPS" has a working baseline to point at.

When it WAS the active edge, `cloudflared` established an outbound-initiated tunnel to Cloudflare's edge, registered with the `CLOUD_TOKEN` from the dashboard. All inbound traffic for the public hostname (`SERVER_NAME`) arrived via this tunnel, with no host ports exposed on the VM.

* **Hidden origin IP**, the VM's public IP is never advertised in DNS or seen by clients
* **No inbound firewall rules required**, the tunnel is initiated outbound by `cloudflared`
* **DDoS absorption at Cloudflare**, attacks hit the edge, not the home network
* **Real client IP forwarded as `CF-Connecting-IP`**, BunkerWeb's `USE_REAL_IP` + `REAL_IP_HEADER` config trusts this and rewrites nginx's `$remote_addr` so logs and CrowdSec see actual visitor IPs

Limits when this was the active flavor: cloudflared added latency (~50–100ms tunnel hop) and an extra failure dependency (Cloudflare service health). For a personal vault accessed by ~5 users, both were acceptable.
