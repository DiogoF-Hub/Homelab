# Edge VPS (TCP passthrough to home BunkerWeb)

The "front door" of the public-facing Vaultwarden stack. A small
Hetzner Cloud VPS in Falkenstein runs nginx as a raw TCP stream
proxy and forwards every byte of port 80 / 443 traffic over an
encrypted WireGuard tunnel back to the home BunkerWeb VM, which is
where TLS actually terminates.

## Why a VPS (and not the simpler `cf-tunnel` flavor)

> **What I'm running today**: `docker-compose.public-dns01.yml` paired
> with this VPS topology. The other compose flavors in the repo
> (`cf-tunnel.yml`, `public-http01.yml`) are kept as fully-working
> references for anyone reading this who's evaluating different
> deployment options for their own setup; I'm not actively running
> them. The comparison below is to explain WHY I picked the VPS path
> over the cf-tunnel path I considered first.

The cf-tunnel flavor (`docker-compose.cf-tunnel.yml`) runs a
`cloudflared` container that opens an outbound tunnel to Cloudflare
and exposes the site via Cloudflare's edge. No VPS to provision, no
WireGuard tunnel to maintain, no new inbound OPNsense pass rules to
add (cloudflared opens an outbound connection that goes out through
the existing outbound-allow rules, so the existing OPNsense firewall
posture is enough), no public IP rotation to worry about. Easier in
every way except one: **Cloudflare terminates TLS at its edge**. They see the plaintext request body of every HTTPS request
on its way to BunkerWeb, including `/admin` POST bodies (admin token in
plaintext), `/identity/connect/token` POST bodies (master-password
hash + refresh tokens), and every API call. For a generic web app this
is fine. For a password manager, having a third party in the cleartext
path of auth-credential traffic is an unacceptable threat-model
position.

The VPS topology trades operational simplicity for keeping TLS
termination on infrastructure I control, end-to-end. Concretely, what
the VPS approach delivers that cf-tunnel can't:

- **TLS terminates at home, not at any third party**: the VPS does
  raw TCP passthrough only. The Let's Encrypt private key lives in
  the home BunkerWeb container and is the only thing on the planet
  that can decrypt the TLS streams to plaintext. A VPS compromise
  yields ciphertext + traffic metadata, nothing decryptable. That needs
  the CAA record below: without it, a hacked VPS could pass Let's
  Encrypt's HTTP check and get its own valid certificate.
- **No third-party visibility into request bodies**: even the
  hosting provider (Hetzner) only sees encrypted bytes flowing
  through their network. There is no plaintext interception layer
  anywhere between the client and home.
- **Public IP fully under my control**: the VPS IP can be rotated
  (re-deploy on a new instance, update DNS) without touching the
  home network or trusting a third-party edge to honor the change.
  No long-term pinning of the home IP to a password-manager
  hostname either.

The VPS path also incidentally **bypasses CGNAT** at home (which
would block any direct-exposure flavor like `public-http01` or
`public-dns01` from working on its own), but that's a side benefit;
even with a routable home IP, the no-third-party-TLS argument
above would still favour the VPS topology over `cf-tunnel`.

Things `cf-tunnel` does better (acknowledging the trade-off):

- One less machine to provision and patch
- Cloudflare's DDoS scrubbing at the edge (the VPS gets the raw
  attack traffic if anyone bothers to direct one)
- No WireGuard tunnel to monitor or re-establish on an outage
- Hidden origin IP (`cf-tunnel` doesn't advertise the VM's public
  IP anywhere; the VPS topology does, by definition)

Net assessment: for a password manager specifically, the VPS approach
wins because the alternative leaks plaintext credentials to a third
party. For other self-hosted services where TLS-at-edge isn't a
threat-model deal-breaker, `cf-tunnel` is genuinely easier.

## Architecture

```
External client (browser / Bitwarden client / scanner)
   |
   |  443/tcp, 80/tcp
   v
[Hetzner VPS - CX23, Falkenstein/fsn1]
  Public IPv4 (PTR set to vault.example.com)
  Debian 13 Trixie
  nginx stream { } - raw TCP passthrough with PROXY protocol, NO TLS termination
  crowdsec-firewall-bouncer-nftables - pulls bans from home LAPI, drops at the edge
   |
   |  WireGuard tunnel (UDP 51820, encrypted, point-to-point /30)
   |  VPS: 10.10.10.1   <->   OPNsense: 10.10.10.2
   v
[OPNsense]
  WireGuard endpoint
  Pass rules: 10.10.10.1 -> 192.168.50.3 on tcp/80 + tcp/443 (passthrough),
  plus tcp/8080 (VPS bouncer to home CrowdSec LAPI). All TCP only;
  UDP/443 deliberately not exposed since PROXY protocol is TCP-only.
  Routes traffic into the DMZ VLAN (vlan050, 192.168.50.0/24)
   |
   v
[BunkerWeb VM - 192.168.50.3 - DMZ VLAN]
  Terminates TLS (Let's Encrypt, DNS-01 ACME via Cloudflare API)
  WAF (ModSecurity + CrowdSec bouncer)
  Reverse-proxies to Vaultwarden container (backend Podman network)
   |
   v
[Vaultwarden]
```

**Compose flavor used**: `docker-compose.public-dns01.yml` on the
home BunkerWeb VM. The `cf-tunnel` flavor is incompatible with this
topology (cloudflared would replace the WG tunnel with its own
edge-routed one); the `public-http01` flavor would also work but
DNS-01 ACME is the natural fit since Cloudflare is already in the
DNS provider role.

### Key design decisions

- **Cloudflare = DNS only (grey cloud, NOT proxied)**. The A record
  for the public hostname points at the VPS's IPv4, with
  CF's orange-cloud proxying explicitly disabled. Enabling it would
  put Cloudflare back in the TLS-termination path with cleartext
  visibility into admin tokens, login hashes, and every byte of
  request bodies, the exact failure mode this whole architecture
  exists to avoid for a password manager.
- **IPv4 only** (since 2026-12-25). No AAAA records, nginx doesn't
  listen on IPv6, and the server has no IPv6 address at all (see
  "No IPv6, Quad9 DNS" below), so a ban at the edge covers SSH too:
  there's no second address to come back from. Every limit and ban
  behind the VPS counts single addresses, and one IPv6 customer gets a
  whole /64: a password guesser could switch address every few tries and
  never get banned. Clients that prefer IPv6 fall back to IPv4 on their own. The
  trade-off: a home line behind CGNAT shares its IPv4, so a neighbour's
  bad behaviour can get it banned too.
- **DNS-01 ACME, not HTTP-01**. The ACME challenge runs out-of-band
  via the Cloudflare API; port 80 isn't required for cert issuance.
  Port 80 is still exposed (see compose comments) for the
  http -> https 301 redirect convenience, not for ACME.
- **Raw TCP passthrough, no application-layer awareness**. The VPS
  doesn't know it's serving Vaultwarden. Adding more services later
  is a per-port nginx stream block + matching UFW + OPNsense rule,
  no shared application state.

---

## Hetzner Cloud setup

### Instance

- **Type**: CX23 (current generation, AMD; specs visible at
  [hetzner.com/cloud](https://hetzner.com/cloud))
- **Location**: Falkenstein (fsn1), chosen for low latency to the
  home network in central Europe; pick the closest DC for your case
- **OS**: Debian 13 Trixie
- **Hostname**: `vault-deb13-fsn1` (convention: role-os-location)

### One-time Hetzner Console steps

1. **Set the PTR record** for the IPv4 to your public
   hostname (e.g. `vault.example.com`). In the Cloud Console:
   open the server, go to the "Networking" tab, click the gear icon
   next to the IP and set the rDNS to your hostname. Leave the IPv6 on
   Hetzner's default: the vault is IPv4 only, a PTR there would just
   link that address to it. Required for:
   - Mailjet's reverse-DNS check on outbound SMTP from BunkerWeb
     (if SMTP egress goes through the VPS; in this stack it does
     not, but the PTR alignment is good hygiene either way)
   - TLS clients that do reverse-lookup verification (rare but
     they exist)
   - Looking professional rather than `static.X.Y.Z.clients.your-isp.de`

2. **Optional: attach a Hetzner Cloud Firewall**. Either skip the
   cloud-level firewall entirely (UFW on the VPS does the same job)
   or attach one with the same allow rules as UFW below. If you
   attach one and forget to allow a port, troubleshooting is
   confusing because it operates above the OS layer (won't show
   in `nft list ruleset`). The OS-level UFW is sufficient for this
   setup.

### DNS records (in your registrar's NS, Cloudflare in this stack)

Two records, both proxied OFF (grey cloud). No AAAA on purpose, see
"IPv4 only" under Key design decisions:

| Type | Name | Value | Proxy | TTL |
|------|------|-------|-------|-----|
| A | `vault.example.com` | `<vps_public_ipv4>` | DNS only | Auto |
| A | `example.com` (apex, `@`) | `<vps_public_ipv4>` | DNS only | Auto |

Plus the CAA records on the apex (the vault hostname inherits them):

| Tag | Value |
|-----|-------|
| `issue` ("Only allow specific hostnames") | `letsencrypt.org; validationmethods=dns-01` |
| `issuewild` ("Only allow wildcards") | `letsencrypt.org` |
| `iodef` | `mailto:<your contact address>` |

`validationmethods=dns-01` is the important part (since 2026-12-25). All
web traffic for the domain lands on the VPS, so whoever controls it could
answer an HTTP-01 or TLS-ALPN-01 challenge and get a valid certificate.
DNS-01 needs the Cloudflare zone, which the VPS has no access to, and
it's what BunkerWeb uses for the renewals anyway. Keep a single `issue`
record: a second plain `letsencrypt.org` one would allow every method
again. Wildcards are DNS-01 only at Let's Encrypt, so `issuewild` doesn't
need it. Check: `dig +short CAA example.com @1.1.1.1`.

The apex records exist only for HSTS preload: hstspreload.org requires
the bare domain itself to serve HTTPS with the HSTS header, and drops
the entry if it can't connect. BunkerWeb answers the apex with a tiny
JSON status on `/` and 404 everywhere else (see `vaultwarden/docs/bunkerweb.md`,
§ Apex domain). The VPS needs no change for it: the stream proxy
forwards 80/443 without looking at SNI, and BunkerWeb picks the vhost.

The grey cloud is critical. See the "Cloudflare = DNS only" decision
above; the password-manager threat model rejects any third-party TLS
termination.

---

## Initial VPS setup (Debian 13)

### No IPv6, Quad9 DNS

New server: just untick the public IPv6 when creating it. Existing one:
the server has to be powered off to remove the address (Console ->
server -> Networking). **Don't touch the IPv4**, DNS and the WireGuard
endpoint point at it.

Do the OS side first. Hetzner's image puts the IPv6 address AND two IPv6
DNS servers in `/etc/network/interfaces.d/50-cloud-init`; leave them in
and every lookup waits for two dead servers.

1. Delete the whole `iface eth0 inet6 static` block from that file.
2. Stop cloud-init from writing it back:
   `/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg` with
   `network: {config: disabled}`.
3. DNS: add this line to `/etc/dhcpcd.conf`. It replaces the servers that
   come with the DHCP lease (Hetzner's) with Quad9, same service as the
   Pi-hole upstream at home. Plain DNS on port 53; with the next section
   it's only the backup:

   ```
   static domain_name_servers=9.9.9.9 149.112.112.112
   ```

After the reboot `/etc/resolv.conf` lists only those two and
`ip -6 addr show scope global` is empty.

### Encrypted DNS (DoH)

`dnscrypt-proxy` from Debian's own repo sends the lookups to Quad9 over
HTTPS, so Hetzner can't read or change them. It only listens on
`127.0.2.1:53`. `/etc/resolv.conf` has it first and plain Quad9 after it,
so if it breaks the VPS still has DNS.

1. Keep the backup servers. By default `resolvconf` drops every server
   listed after a local one, and the VPS would have no DNS at all when
   `dnscrypt-proxy` is down. The timeout makes the switch take 2 s
   instead of 5:

   ```bash
   echo 'TRUNCATE_NAMESERVER_LIST_AFTER_LOOPBACK_ADDRESS=no' | sudo tee /etc/default/resolvconf
   echo 'options timeout:2' | sudo tee /etc/resolvconf/resolv.conf.d/base
   ```

2. `sudo apt install dnscrypt-proxy` (not `dnsproxy`, that's an old,
   unrelated program).
3. [`dnscrypt-proxy/dnscrypt-proxy.toml`](dnscrypt-proxy/dnscrypt-proxy.toml)
   -> `/etc/dnscrypt-proxy/dnscrypt-proxy.toml` (the package default uses
   Cloudflare and logs every lookup), then
   `sudo systemctl restart dnscrypt-proxy && sudo resolvconf -u`.
4. Check:

   ```bash
   grep -v '^#' /etc/resolv.conf   # 127.0.2.1, then the two Quad9 addresses
   sudo journalctl -u dnscrypt-proxy -n 20 --no-pager | grep 'OK (DoH)'
   ```

When it breaks, everything keeps working on the unencrypted backup, so
`scripts/main.sh` asks it directly every night and the Discord report
goes to degraded when it doesn't answer.

### SSH hardening

Hardened on first boot, before anything else is reachable. Standard
public-VPS posture: SSH on a non-default port, key-based authentication
only (ECDSA P-521 login keys since 2026-12-10, see the root README's *SSH on every host*), root login disabled,
only the operational user permitted, short failure window. Everything lives in `/etc/ssh/sshd_config` itself: the
`Include /etc/ssh/sshd_config.d/*.conf` line stays commented and
`sshd_config.d/` is empty, one file to read. The file exactly as deployed: [`sshd_config-vps`](sshd_config-vps). `main.sh` keeps the
local file on openssh-server upgrades (`UCF_FORCE_CONFFOLD`).

The exact port number doesn't matter much (it's not a security control,
just noise reduction against drive-by scanners), but it does need to
match the UFW allow rule below.

Four more lines on 2026-11-19, the same CIS Debian 13 items the home
VM's Wazuh SCA scan flagged there (the VPS had no agent yet, so they
were checked by hand with `sudo sshd -T`; its own agent runs the same
scan since 2026-11-29):

* `UsePAM yes` (was `no`). PAM's account + session modules now run for
  SSH logins (logind session, `libpam-tmpdir` if installed). Adds no
  login method: `PasswordAuthentication` and
  `KbdInteractiveAuthentication` stay `no`. Side effect: PAM checks
  password / account expiry too, so before flipping it check
  `sudo chage -l <user>` shows "never" (or a future date) for `admin`
  and `fetcher`, or the next login gets refused or forced into a
  password change (fatal for the unattended `fetcher`). `fetcher`'s own
  password is locked since 2026-12-10, which `UsePAM yes` allows, see
  [The `fetcher` user](#the-fetcher-user).
* `DisableForwarding yes`. Every kind of forwarding off (TCP, agent,
  X11, unix sockets) in one line; the VPS is an edge box, not a jump host.
* `MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,hmac-sha2-512,hmac-sha2-256`.
  SHA-2 only, drops `hmac-sha1` and the 64-bit `umac-64`. Every current
  client picks SHA-2 on its own. Check:
  `ssh -o Ciphers=aes256-ctr -o MACs=hmac-sha1 -p <ssh_port> admin@<vps>`
  says `no matching MAC found` (the server's offer lists only the 4
  SHA-2 ones), same line with `MACs=hmac-sha2-256-etm@openssh.com`
  logs in. The `Ciphers` flag is load-bearing: the default
  chacha20-poly1305 / aes-gcm ciphers carry their own MAC, so the MAC
  list isn't negotiated at all and a bare `-o MACs=hmac-sha1` just
  connects, proving nothing.
* Post-quantum (2026-12-10), three more lines, the same on every host: `KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com`, `HostKey /etc/ssh/ssh_host_ecdsa384_key` + `HostKeyAlgorithms ecdsa-sha2-nistp384` (key made first with `ssh-keygen -t ecdsa -b 384`), `PubkeyAcceptedAlgorithms ecdsa-sha2-nistp521`. TrueNAS got the new host key by hand in its `known_hosts`; details in the root README, *SSH on every host*.
* `MaxStartups 10:30:60` (default `10:30:100`). Unauthenticated
  connections start getting dropped at 10, all of them at 60, so a
  connection flood can't pile up 100 half-open handshakes.

Applied as exact edits, backup first:

```bash
sudo cp -a /etc/ssh/sshd_config /root/sshd_config.bak
sudo sed -i -e '/^#RekeyLimit default none$/a MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,hmac-sha2-512,hmac-sha2-256' -e 's/^UsePAM no$/UsePAM yes/' -e '/^AllowTcpForwarding no$/a DisableForwarding yes' -e 's/^#MaxStartups 10:30:100$/MaxStartups 10:30:60/' /etc/ssh/sshd_config
sudo diff /root/sshd_config.bak /etc/ssh/sshd_config   # exactly 4 changes
sudo sshd -t && sudo systemctl reload ssh
sudo sshd -T | grep -E '^(usepam|disableforwarding|macs|maxstartups) '
```

Keep the current session open until a fresh login works (and the
TrueNAS fetcher, which connects by hostname: its `known_hosts` entry
is keyed on the name, so testing by raw IP fails host-key verification
for an unrelated reason). Hetzner web console is the way back in if not:
`sudo cp /root/sshd_config.bak /etc/ssh/sshd_config && sudo systemctl reload ssh`.

### sudo and `/dev/shm`

Same as the home VM (2026-11-19), same content; this folder has its own copies:

* `/etc/sudoers.d/50-hardening` ([`sudoers-hardening`](sudoers-hardening), mode `0440`): sudo keeps its own log of every command at `/var/log/sudo.log`, and the password stays valid 5 minutes instead of 15. Installed through `visudo -cf` on a temp copy first, a broken sudoers file locks out sudo:
  `sudo visudo -cf /tmp/50-hardening && sudo install -m 0440 -o root -g root /tmp/50-hardening /etc/sudoers.d/50-hardening`.
  Sits next to cloud-init's `90-cloud-init-users`, leave that one alone.
* `/etc/logrotate.d/sudo-log` ([`logrotate-sudo-log`](logrotate-sudo-log)): monthly, 12 kept, compressed. Nothing else rotates `sudo.log`.
* `/dev/shm` mounted `noexec` (plus `nosuid,nodev`) via an `/etc/fstab` line, `tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0`, then `sudo systemctl daemon-reload && sudo mount -o remount /dev/shm`. World-writable shared memory is a classic drop-and-run spot for malware; nothing on the VPS runs programs from it. The Debian installer's `/dev/sr0 /media/cdrom0` line is commented out in the same file (no CD drive on a cloud VM, `findmnt --verify` warned about it). Check: `findmnt -kn /dev/shm` shows `noexec`, `sudo findmnt --verify` is clean.

### Kernel modules blocked

One `/etc/modprobe.d/` file per vulnerability, each line `install <module> /bin/false`, same set as the home VM (`vaultwarden/docs/hardening.md` § Base hardening pass has the reasons). An unprivileged process could otherwise get these modules auto-loaded just by opening the matching socket type, which is how those local-root bugs get reached. Nothing on the VPS uses any of them (WireGuard doesn't need IPsec's `esp4` / `esp6`).

| File | Blocks | Added | Why |
|---|---|---|---|
| `disable-algif.conf` | `algif_aead` | 2026-05-09 | Copy Fail, CVE-2026-31431 |
| `dirtyfrag.conf` | `esp4`, `esp6`, `rxrpc` | 2026-05-11 | Dirty Frag, CVE-2026-43284 + CVE-2026-43500 |
| `pintheft.conf` | `rds`, `rds_tcp`, `rds_rdma` | 2026-05-21 | PinTheft, CVE-2026-43494 |
| `disable-sctp.conf` | `sctp` | 2026-11-19 | nginx2root's root step (SCTP bug, no CVE yet) |
| `attack-surface.conf` | ~70 unused protocols, tunnels, filesystems, hardware | 2026-11-19 | Ahead of time; same file as the home VM, [`attack-surface.conf`](attack-surface.conf) |

All five files are identical on the Vault VM, the VPS and dmz-gw; the VPS's repo copies are in this folder. Each per-vulnerability file has a header comment with the bug, the CVE, when it was added on each machine and the `debsecan` check.

Plus `/etc/sysctl.d/90-attack-surface.conf` ([`sysctl-hardening.conf`](sysctl-hardening.conf)): io_uring off (`kernel.io_uring_disabled = 2`) and, unlike the home VM, unprivileged user namespaces off (`kernel.unprivileged_userns_clone = 0`). The VPS runs no containers, and most container-escape / local-root exploits start by creating a user namespace. Check: `cat /proc/sys/kernel/io_uring_disabled /proc/sys/kernel/unprivileged_userns_clone` shows `2` and `0`.

The four per-vulnerability files were interim mitigations until patched kernels shipped, and stay as cheap defense in depth since nothing here uses those modules. Kernel fix status: `sudo debsecan --suite trixie | grep -E "CVE-2026-(31431|43284|43500|43494)"` (no output = fixed or not affected).

Adding one, e.g. SCTP:

```bash
echo "install sctp /bin/false" | sudo tee /etc/modprobe.d/disable-sctp.conf
```

It only works because Debian builds these as modules (`grep CONFIG_IP_SCTP= /boot/config-$(uname -r)` shows `=m`; a built-in `=y` would ignore the file), and it doesn't unload a module that's already loaded (`lsmod | grep -w <module>`, then `rmmod` or reboot). After every change in `/etc/modprobe.d/`, run `sudo update-initramfs -u`: the initramfs carries its own copy of the directory, and early-boot modules ignore blocks it doesn't have (`lsinitramfs /boot/initrd.img-$(uname -r) | grep modprobe.d/` to check). Effective set: `sudo modprobe -c | grep -E "^install \S+ /bin/false"`. `mdadm.conf` in the same dir comes with the mdadm package; leave it alone.

The VPS nginx itself isn't reachable by those nginx bugs: it's a pure `stream` passthrough (no `http` server, no TLS, no `resolver`, no `ssl_preread`), and the fixes ride in through the nightly `main.sh` as Debian ships them.

### Audit tools and libpam-tmpdir

Same set as the Vault VM (`vaultwarden/docs/hardening.md` § Base hardening pass has
what each one does), added 2026-11-24:

```bash
sudo apt install -y libpam-tmpdir apt-listbugs debsums debsecan
```

* `libpam-tmpdir`: a private `$TMPDIR` per login session.
* `apt-listbugs`: warns about, and holds back, packages with an open
  critical/grave Debian bug. The nightly `main.sh` handles it (see
  Automated maintenance below).
* `debsums` (`sudo debsums -c`) and `debsecan`
  (`sudo debsecan --suite trixie --format report --only-fixed`): run by hand.
  `debsecan` pulls in `exim4` for local mail; Debian sets it to listen on
  127.0.0.1 / ::1 only (`sudo ss -tlnp | grep ':25 '`), and UFW blocks 25
  anyway.

### fail2ban for SSH

Belt-and-suspenders on top of key-only auth: ban any IP that fails
SSH auth too many times in a row, even though password auth is off
and `MaxAuthTries` is tight. The CrowdSec firewall bouncer further
below covers application-layer scanners (Vaultwarden bruteforce,
community blocklists, etc.); fail2ban specifically catches noisy
SSH scanners earlier and independently. On the VPS this is a
"second opinion" layer; the home VM runs the same setup.

**Prerequisite, rsyslog.** Debian 13 ships with journald-only
logging by default; `/var/log/auth.log` doesn't exist out of the
box. The jail config below points fail2ban at that file, so we
need rsyslog to populate it:

```bash
sudo apt install rsyslog -y
```

Once installed, sshd auth events start landing in `/var/log/auth.log`
(rsyslog's package default ships a rule that splits authpriv there).

**Install + configure fail2ban:**

```bash
sudo apt install fail2ban -y
sudo nano /etc/fail2ban/jail.local
```

Contents of `/etc/fail2ban/jail.local` (repo copy as deployed: [`jail-vps.local`](jail-vps.local)):

```ini
[sshd]
enabled = true
backend = auto
port = <ssh_port>
filter = sshd
logpath = /var/log/auth.log
maxretry = 3
findtime = 10m
bantime = 1h
```

Three failed SSH auth attempts within 10 minutes earn a 1-hour ban.
`port` must be the real SSH port (the same `<ssh_port>` as in
`sshd_config`): fail2ban bans only the ports listed here, and
`port = ssh` means 22, where nothing listens, so a banned IP could
keep trying on the real port (found and fixed 2026-11-24).
`backend = auto` paired with an explicit `logpath` forces fail2ban
to file-poll `/var/log/auth.log` (which is why rsyslog matters; the
alternative `backend = systemd` reads journald directly and skips
the auth.log dependency, but the file-poll path is what's deployed
here).

Enable + start:

```bash
sudo systemctl enable --now fail2ban
sudo systemctl status fail2ban --no-pager
sudo fail2ban-client status sshd
```

The last command should print the jail's current state (currently
banned IPs, total bans since fail2ban started, etc.) and confirms
the sshd jail is loaded.

### UFW firewall

Default deny inbound, explicit allow per service port:

```bash
sudo apt install ufw -y
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow <ssh_port>/tcp   # the SSH port chosen above
sudo ufw allow 51820/udp        # WireGuard
sudo ufw allow 80/tcp           # HTTP (passthrough; redirect-only, NOT ACME)
sudo ufw allow 443/tcp          # HTTPS passthrough (TCP only; HTTP/3 over UDP/443 is intentionally not exposed, see nginx/streams.d/passthrough.conf header)
sudo ufw enable
```

**Closing port 80 entirely is only an option with the
`docker-compose.public-dns01.yml` flavor on the home BunkerWeb VM**,
because DNS-01 ACME validates via the Cloudflare API and doesn't
need port 80. The `docker-compose.public-http01.yml` flavor
absolutely requires port 80 open for ACME HTTP-01 challenges, so
you can't drop it there.

If you're on `public-dns01` and want the narrowest surface (cost:
no http→https redirect, bare-hostname browser visits get connection
refused, external HTTP-probing tools can't reach you), omit the
`80/tcp` UFW rule, drop the matching OPNsense pass rule, drop the
port-80 server block from `nginx/streams.d/passthrough.conf`, and
comment the `- "80:8080/tcp"` line in
[`docker-compose.public-dns01.yml`](../vaultwarden/docker-compose.public-dns01.yml)
on the BunkerWeb VM.

Verify after enabling:

```bash
sudo ufw status verbose
# should list <ssh_port>/tcp, 51820/udp, 80/tcp, 443/tcp ALLOW IN
```

### WireGuard (the home-tunnel side)

```bash
sudo apt install wireguard -y

# Generate keypair on the VPS
wg genkey | sudo tee /etc/wireguard/private.key \
  | wg pubkey | sudo tee /etc/wireguard/public.key
sudo chmod 600 /etc/wireguard/private.key

# Note the public key (output of the second command); you'll paste
# it into OPNsense when configuring the peer there.
sudo cat /etc/wireguard/public.key
```

Tunnel config: see [`wireguard/wg0.conf.template`](wireguard/wg0.conf.template).

Copy that template to `/etc/wireguard/wg0.conf` on the VPS, fill in
the `<vps_private_key>` (paste the contents of
`/etc/wireguard/private.key`) and `<opnsense_public_key>` (the public
key OPNsense generated for its end of the tunnel; see the OPNsense
section below for how to get it). Then:

```bash
sudo systemctl enable --now wg-quick@wg0
sudo wg show     # verify the peer is listed and a handshake occurred
```

A successful handshake shows `latest handshake: <a few seconds ago>`
and `transfer:` counters that increase over time.

The tunnel also has a **pre-shared key** (since 2026-12-08). WireGuard's
key exchange is X25519 only, which a future quantum computer could break
on recorded traffic ("harvest now, decrypt later"). The PSK is a second,
symmetric secret mixed into every handshake, so recorded tunnel traffic
stays safe as long as the PSK stays secret. Same key on both ends:

```bash
# 1. Generate it, root-only
sudo sh -c 'umask 077; wg genpsk > /etc/wireguard/preshared.key'

# 2. Add it under the peer's PublicKey line, without printing it
sudo sed -i "/^PublicKey = /a PresharedKey = $(sudo cat /etc/wireguard/preshared.key)" /etc/wireguard/wg0.conf
sudo grep -c '^PresharedKey = ' /etc/wireguard/wg0.conf   # 1
sudo chmod 600 /etc/wireguard/wg0.conf                    # sed -i keeps the old mode

# 3. Apply live, no restart
sudo bash -c 'wg syncconf wg0 <(wg-quick strip wg0)'

# 4. Show it once to paste into OPNsense (peer table below), then delete the file
sudo cat /etc/wireguard/preshared.key
sudo rm /etc/wireguard/preshared.key
```

The tunnel keeps running on its current session for up to about 3
minutes, so OPNsense has to get the key within that time (or the tunnel
drops until it does). Check a few minutes later: `sudo wg show wg0`
lists `preshared key: (hidden)` and a `latest handshake` under 2 minutes
old.

### nginx (raw TCP stream proxy with PROXY protocol)

```bash
sudo apt install nginx libnginx-mod-stream -y
sudo mkdir -p /etc/nginx/streams.d
```

Two files to deploy from this folder:

1. [`nginx/streams.d/passthrough.conf`](nginx/streams.d/passthrough.conf)
   -> `/etc/nginx/streams.d/passthrough.conf` on the VPS.
2. [`nginx/nginx.conf.snippet`](nginx/nginx.conf.snippet) -> append
   to the bottom of `/etc/nginx/nginx.conf` on the VPS, OUTSIDE
   the existing `http {}` block.

Then give nginx more slots. Debian's 768 per worker are gone with about
768 visitors in total (two workers, two slots per visitor), the limit of
50 connections per IP in `passthrough.conf` is the other half:

```bash
sudo sed -i -e 's/worker_connections 768;/worker_connections 8192;/' -e 's/^worker_processes auto;/worker_processes auto;\nworker_rlimit_nofile 20000;/' /etc/nginx/nginx.conf
grep -nE 'worker_(connections|rlimit_nofile)' /etc/nginx/nginx.conf   # 20000 and 8192
```

Then **remove the Debian default site** so the http {} block doesn't
race the stream block for port 80:

```bash
sudo rm /etc/nginx/sites-enabled/default
sudo nginx -t && sudo systemctl enable --now nginx
sudo systemctl reload nginx
```

Critical: `sites-enabled/default` ships with `listen 80 default_server;`.
If left enabled, nginx's http context wins port 80 and your stream
block silently does nothing; port 443 still works (no http
contender), but port 80 serves nginx's default welcome page instead
of forwarding to BunkerWeb. The only obvious symptom is that
`http://vault.example.com/` returns the welcome page instead of a
301 redirect to https.

Verify port 80 + 443 are now claimed by nginx and that the stream
config is the source:

```bash
sudo ss -tlnp | grep -E ':(80|443) '
sudo grep -rn 'listen 80' /etc/nginx/
# expected: ONLY /etc/nginx/streams.d/passthrough.conf:N
```

End-to-end smoke test (run from any external machine):

```bash
curl -sI -L http://vault.example.com/
```

You should see two responses: a `301 Moved Permanently` from
BunkerWeb (auto-configured because `AUTO_LETS_ENCRYPT: yes` implies
HTTPS-only enforcement), then a `200` after the curl follows the
redirect. The `Server:` header should NOT just be `nginx`. That
would mean the VPS's default page is responding (means the
`sites-enabled/default` removal step was missed).

---

## OPNsense setup (home end of the WG tunnel)

### Create the WireGuard instance

**VPN -> WireGuard -> Instances -> Add**:

| Field | Value |
|-------|-------|
| Name | `vps-tunnel` |
| Tunnel address | `10.10.10.2/30` |
| Listen port | (empty: OPNsense initiates outbound, so no listener) |
| MTU | (default, 1420 typically) |

Click the gear/key icon to generate a keypair. Note the **public
key**: it goes into the VPS's `/etc/wireguard/wg0.conf` as
`<opnsense_public_key>`.

### Add the VPS as a peer

**VPN -> WireGuard -> Peers -> Add**:

| Field | Value |
|-------|-------|
| Name | `vps` |
| Public key | (paste the VPS's public key, from `cat /etc/wireguard/public.key`) |
| Endpoint address | `<vps_public_ipv4>` |
| Endpoint port | `51820` |
| Allowed IPs | `10.10.10.1/32` |
| Keepalive | `25` |
| Pre-shared key | (the same key as the VPS's `PresharedKey`, see the WireGuard section above) |
| Instances | `vps-tunnel` |

On this side, Allowed IPs are the addresses the VPS may send *from*.
The VPS always sends from its tunnel IP (nginx and the bouncer
re-originate every connection), so `10.10.10.1/32` is all it needs.
A home subnet here would also let packets out of the tunnel that
claim to come from that subnet. Which home hosts the VPS may send
*to* is set on the VPS side, in `wg0.conf`'s AllowedIPs (one /32 per
host), and by the VPS_TUNNEL rules below.

### Assign the WG interface

**Interfaces -> Assignments**: assign `wg0` (or whatever the WG
device is named) to a friendly name like `VPS_TUNNEL`.

**Interfaces -> [VPS_TUNNEL]**:

- Enable: checked
- IPv4/IPv6 Configuration Type: **None** (the address comes from
  the WireGuard instance, not from the OS interface)
- Block private/bogon networks: **unchecked** (the WG tunnel uses
  RFC1918, would be falsely classified as bogon)

### Firewall rules on the WG interface

**Firewall -> Rules -> VPS_TUNNEL -> Add**, one rule per port we
expose at the VPS. All have the same source (the VPS's WG IP) and
destination (the BunkerWeb VM). All three are TCP-only because
HTTP/3 / QUIC over UDP/443 is intentionally not exposed (PROXY
protocol is TCP-only and we need PROXY protocol for real-IP
preservation; see "Real client IP preservation" section below):

| # | Action | Protocol | Source     | Destination    | Port | Description                  | Log |
|---|--------|----------|------------|----------------|------|------------------------------|-----|
| 1 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 443  | VPS to Vault on 443          | Yes |
| 2 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 80   | VPS to Vault on 80           | Yes |
| 3 | Pass   | TCP      | 10.10.10.1 | 192.168.50.3   | 8080 | VPS bouncer to CrowdSec LAPI | Yes |
| 4 | Pass   | TCP      | 10.10.10.1 | wazuh-home     | 1514, 1515 | VPS Wazuh agent        | Yes |

Rule #4 is for the VPS's Wazuh agent (wazuh-home is the Wazuh
manager VM, see [`../wazuh/`](../wazuh/)): 1514 for events,
1515 for enrolment, one port alias (`Wazuh_Agent_Ports`). Leaving
1515 open is fine because the manager only enrols agents that give
its enrolment password (see "Agent enrolment password" in the
`wazuh/` README). The Minecraft VM's rule lives in
[`minecraft-server/README.md`](../minecraft-server/README.md).

Rule #3 is for the VPS-side CrowdSec firewall bouncer to pull ban
decisions from the home LAPI; see "CrowdSec bouncer (block banned
IPs at the VPS edge)" section below. Omit it if you're not running
that bouncer (the home BunkerWeb plugin still enforces bans inline
at home, just not at the VPS edge).

If you've dropped port 80 (only an option on `public-dns01`, see UFW
section above), omit rule #2 along with the matching UFW + nginx
pieces on the VPS.

When adding new services later, append matching pass rules above any
default deny on this interface and add the matching nginx stream
block + UFW rule on the VPS. A new home host also needs its /32 in
the VPS's `AllowedIPs` (see the template header).

### Sanity check

From the VPS, confirm the home-side reachability over the tunnel:

```bash
nc -zv 192.168.50.3 443       # TLS port reachable
nc -zv 192.168.50.3 80        # HTTP port reachable (if you exposed 80)
```

(Both TCP only; HTTP/3 over UDP/443 isn't exposed in this stack.)

(Don't bother with `ping`: ICMP doesn't have an explicit pass rule
on the VPS_TUNNEL interface, so it'll get default-denied by OPNsense
even when the actual TCP services are reachable. The `nc` checks
above target the actual service ports that the firewall rules
permit, which is the meaningful test.)

Both should succeed. If they don't, walk back through:
1. `sudo wg show` on the VPS: handshake recent? transfer counters
   incrementing?
2. OPNsense WireGuard status (VPN -> WireGuard -> Status): peer
   handshake recent there too?
3. OPNsense firewall log (Firewall -> Log Files -> Live View)
   filtered on source `10.10.10.1`. See if your `nc` attempts
   show as `block` (rule order wrong, default deny winning) or
   `pass`.

---

## Adding new services later

For each new TCP service to expose through this VPS:

1. **VPS nginx**: add a server block in
   `/etc/nginx/streams.d/passthrough.conf` (or a sibling file in
   `streams.d/`):

   ```nginx
   server {
       listen <port>;
       proxy_pass <backend_lan_ip>:<port>;
       # Add `proxy_protocol on;` here ONLY if the upstream service
       # speaks PROXY protocol. The Vaultwarden BunkerWeb upstream
       # does (and requires it for IP preservation); most non-HTTP
       # services don't.
   }
   ```

2. **VPS UFW**: open the port. `sudo ufw allow <port>/tcp`.

3. **OPNsense**: add a pass rule on the VPS_TUNNEL interface for
   `10.10.10.1 -> <backend>:<port>`.

4. Reload nginx: `sudo nginx -t && sudo systemctl reload nginx`.

UDP services are technically possible (just `listen <port> udp;` in the
server block) but PROXY protocol doesn't carry over UDP, so any UDP
service added through this VPS would have no real-IP preservation.
Acceptable for protocols where source-IP visibility doesn't matter
operationally; rule it out for anything where you want CrowdSec /
country-blacklist / per-IP rate limit to work.

---

## Real client IP preservation (PROXY protocol)

Raw TCP passthrough has a side effect: BunkerWeb at home would see the
WireGuard tunnel IP as the source of every external connection,
because the original client IP is at the TCP-socket layer that doesn't
survive the WG hop + Podman SNAT. This breaks every IP-based defense
on the home side (CrowdSec bans the wrong IP, rate limits become a
shared bucket, country blacklist can't geolocate an internal IP, access
logs are useless).

Fix: **PROXY protocol** between VPS nginx and BunkerWeb. PROXY is a
small TCP-layer header prepended to each upstream connection that
carries the original client IP+port through SNAT and tunnels.

The setup is on both ends:

- **VPS** sends PROXY: `proxy_protocol on;` on each `server` block in
  [`nginx/streams.d/passthrough.conf`](nginx/streams.d/passthrough.conf).
- **BunkerWeb** receives + uses it via four env vars in
  [`../vaultwarden/docker-compose.public-dns01.yml`](../vaultwarden/docker-compose.public-dns01.yml)
  (`USE_PROXY_PROTOCOL`, `USE_REAL_IP`, `REAL_IP_HEADER`, `REAL_IP_FROM`).
  Each var is documented inline in the compose file. Both
  `USE_PROXY_PROTOCOL` AND `USE_REAL_IP` are required; the first
  enables PARSING the header, the second enables USING the parsed IP.

**Trade-off**: HTTP/3 over UDP/443 is deliberately not exposed because
PROXY protocol is TCP-only. Clients negotiate down to HTTP/2 over TCP.
Minor extra RTT on first connect, no functional difference, in
exchange for IP preservation working uniformly across every byte that
reaches the home stack.

If you need to verify the chain is working, check `$remote_addr` in
recent BunkerWeb access-log entries; it should show real public IPs
rather than internal addresses. Same goes for `cscli alerts list`
on CrowdSec.

### How TCP, PROXY, and TLS layer together in the path

A useful mental model for what's happening on each request:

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

So per request: **2 TCP connections, 1 end-to-end TLS session**. The VPS is
TCP-aware (knows the client's real IP, can add a PROXY header) but TLS-blind
(no session keys, no plaintext visibility). The PROXY header itself is in
plaintext on conn #2 because it sits BEFORE the TLS handshake starts, but
conn #2 travels through the encrypted WG tunnel so the header is effectively
encrypted on the public-internet portion of its path anyway.

---

## CrowdSec bouncer (block banned IPs at the VPS edge)

The VPS also runs a CrowdSec firewall bouncer
(`crowdsec-firewall-bouncer-nftables`) that pulls ban decisions from
the home CrowdSec LAPI every 10s over the WG tunnel and programs
nftables drop rules. Result: any IP that the home engine has banned
(BunkerWeb bruteforce scenarios, community blocklists, CrowdSec CTI,
manual `cscli decisions add`) gets dropped at the VPS network edge,
before the SYN ever crosses the WG tunnel or reaches BunkerWeb.

This is the second of two enforcement layers (the first is BunkerWeb's
in-stack CrowdSec plugin still 403-ing inline at home). Same engine
makes the decisions; both bouncers consume them. The VPS layer is
purely additive: if it ever stops working, BunkerWeb at home still
enforces; if BunkerWeb glitches mid-request, the VPS layer has
already dropped most known-bad IPs upstream.

### Why edge-drop on top of the in-stack bouncer

- **Banned IPs never enter the WG tunnel.** Saves bandwidth on both
  ends when a noisy scanner is hammering. With PROXY-protocol-preserved
  real IPs from the previous section, CrowdSec is already producing
  genuinely-actionable bans on real client IPs; they just only got
  enforced at home until this layer existed.
- **Defense in depth.** Two enforcement layers. If BunkerWeb's plugin
  ever has a bug, restarts mid-attack, or the home stack is briefly
  recreated, the VPS layer is still up and dropping.
- **Faster reaction at the edge.** Once the bouncer's 10s poll catches
  a new ban, the source IP is dead at the VPS for any further
  connection attempts; no per-request processing on the home side.
- **Scales to additional services.** If the VPS ever fronts more
  services beyond Vaultwarden via additional `streams.d/*.conf`
  blocks, all of them benefit from the same VPS-level CrowdSec layer
  without each needing its own in-stack bouncer.

### Install

The bouncer package isn't in default Debian repos. Add CrowdSec's
apt repo first:

```bash
curl -s https://install.crowdsec.net | sudo sh
sudo apt update
sudo apt install crowdsec-firewall-bouncer-nftables -y
```

That installs the bouncer (NOT the CrowdSec engine, which stays at
home; the VPS is a bouncer-only deployment). The package creates a
systemd unit `crowdsec-firewall-bouncer.service` enabled by default,
and a default config at
`/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml` that points
at a non-existent local LAPI; that has to be edited to point at home.

### Configure

Replace the package's default config with the template in
[`crowdsec/crowdsec-firewall-bouncer.yaml`](crowdsec/crowdsec-firewall-bouncer.yaml),
or apply the three deltas inline:

1. `api_url: http://192.168.50.3:8080/` (was `http://127.0.0.1:8080/`)
2. `api_key:` paste the value of `CROWDSEC_VPS_BOUNCER_KEY` from the
   home VM's `.env`. The home CrowdSec container auto-registers a
   bouncer named `VPS_FW_BOUNCER` with this key on first start, via
   the `BOUNCER_KEY_VPS_FW_BOUNCER` env var on the crowdsec service
   in [`../vaultwarden/docker-compose.public-dns01.yml`](../vaultwarden/docker-compose.public-dns01.yml).
   No manual `cscli bouncers add` step needed.
3. `set-only: true` in both the ipv4 and ipv6 `nftables` blocks
   (since 2026-12-13; the package default is `false`). The bouncer then
   only fills the ban sets, and the tables and chains come from our own
   [`crowdsec/crowdsec-nftables.nft`](crowdsec/crowdsec-nftables.nft):
   banned IPs are dropped on EVERY destination port at the VPS (SSH
   included, the stricter posture: an IP that earned a ban can't fall
   back to probing SSH), **except WireGuard 51820/udp**.

   Why the exception: the managed chain (`set-only: false`) drops a
   banned IP on every port with no way to exempt one, WireGuard
   included. The home end of the tunnel connects from the home's public
   IP, which is shared (CGNAT) and changes. On 2026-12-13 a ban on it
   killed the tunnel: the vault went offline for everyone, and the unban
   couldn't reach the VPS because the bouncer pulls decisions through
   that same tunnel. Only a bouncer restart fixed it.

Put the two extra files in place (copy-paste like every other file:
truncate, nano, hash check):

- [`crowdsec/crowdsec-nftables.nft`](crowdsec/crowdsec-nftables.nft)
  -> `/etc/crowdsec/bouncers/crowdsec-nftables.nft`
- [`crowdsec/crowdsec-firewall-bouncer.override.conf`](crowdsec/crowdsec-firewall-bouncer.override.conf)
  -> `/etc/systemd/system/crowdsec-firewall-bouncer.service.d/override.conf`
  (`sudo install -d /etc/systemd/system/crowdsec-firewall-bouncer.service.d`
  first). It loads the `.nft` file before every bouncer start. Not
  Debian's `nftables.service`: its default config starts with
  `flush ruleset`, which would wipe UFW's rules too.

Check the `.nft` file parses before using it (changes nothing):

```bash
sudo nft -c -f /etc/crowdsec/bouncers/crowdsec-nftables.nft && echo PARSES
```

Reload and start:

```bash
sudo systemctl daemon-reload
sudo systemctl restart crowdsec-firewall-bouncer
sudo systemctl status crowdsec-firewall-bouncer --no-pager
```

Want `active (running)` and no errors about connecting to the LAPI.

### Verify

On the VPS, the override loads two nftables tables before the
bouncer starts:

```bash
sudo nft list table ip crowdsec
sudo nft list table ip6 crowdsec6
```

Each has a `crowdsec(6)-chain-input` and a `crowdsec(6)-chain-forward`
chain hooked at priority `-10`. The input chain starts with
`udp dport 51820 counter accept`, then `ip saddr @crowdsec-blacklists
counter drop`; the forward chain only has the drop. The set
`crowdsec-blacklists` (`crowdsec6-blacklists` for v6) holds the banned
IPs: one set for all origins in set-only mode.

On the home VM (vaultwarden):

```bash
podman exec crowdsec cscli bouncers list
```

Expect a row for `VPS_FW_BOUNCER` with a recent "Last API pull"
timestamp. The IP column shows a Podman-bridge address (10.89.x.x),
not the WG tunnel IP, because rootless Podman SNATs inbound
connections to its bridge gateway. The API key auth still works
fine; the IP shown is purely informational.

That address can change when the containers are recreated (nightly
reboot). CrowdSec then registers the same key again as
`VPS_FW_BOUNCER@10.89.x.y` (likewise `PROXY@...` for BunkerWeb's
bouncer), and the old row stops pulling but stays in the list and in
the CrowdSec console. Harmless: those rows never pull again and change
nothing for the live bouncers, so they're left alone.

They can't be deleted on their own (`cscli bouncers delete
'VPS_FW_BOUNCER@10.89.1.46'` refuses: "auto-created and cannot be
deleted, delete parent bouncer instead"). Deleting the parent
`VPS_FW_BOUNCER` / `PROXY` row removes its `@` rows too, but also its
key, so both bouncers stay locked out until the crowdsec container is
recreated and re-registers the keys from the compose env vars; not
worth it for a tidier list. CrowdSec's `bouncers_autodelete` isn't
used for the same reason: it would also delete the parent rows if a
bouncer were offline for a while.

### End-to-end test

From the home VM, push a fake ban:

```bash
podman exec crowdsec cscli decisions add --ip 1.2.3.4 --duration 10m --type ban
```

Wait ~10s, then on the VPS:

```bash
sudo nft list table ip crowdsec | grep 1.2.3.4
```

The IP should appear in the `crowdsec-blacklists` set. Clean up:

```bash
podman exec crowdsec cscli decisions delete --ip 1.2.3.4
```

Within 10s the VPS bouncer pulls the deletion and the set empties.

---

## Automated maintenance + log fetcher

Nightly cycle on the VPS: `apt update / upgrade / dist-upgrade /
autoremove`, then a reboot **only if the update needs it**. Logs land in a
world-readable directory so an unprivileged `fetcher` account can SCP
them off to the home TrueNAS daily (same pattern as the Vault VM's
[`fetcher` setup](../vaultwarden/REBUILD.md), but minus the backup-bundle pull,
the VPS has no Vaultwarden data to ship).

Every upgrade runs with `--force-confdef --force-confold`, like the
home VMs' update scripts: a locally edited config file (nginx
`streams.d`, fail2ban `jail.local`, the bouncer yaml) is kept instead of
failing the package at dpkg's keep-or-replace prompt, and the package's
new default lands next to it as `<file>.dpkg-dist`.

**apt-listbugs** (installed like on the Vault VM, see the audit tools
below) checks Debian's bug tracker before every upgrade. When a new
version has an open critical/grave bug, it pins that package at the
installed version and stops the whole apt run. The script then retries
once, so everything else still gets upgraded, and the run reports
degraded with the held-back package and its bug (`listbugs_pins`, shown on
Discord as **📌 Held back by apt-listbugs**). Same logic as the Vault VM's
`system-update.sh`. apt-listbugs' daily timer removes the pin once the bug
is fixed.

Single script, no orchestrator. The VPS has no containers and no
data to coordinate, so the multi-phase pattern from
[`scripts/root_scripts/`](../vaultwarden/scripts/root_scripts/) on the Vault VM
doesn't earn its keep.

**Reboot only when needed.** The VPS is the public edge, so every
reboot takes the vault offline for about a minute. The script reboots
when a package wrote `/var/run/reboot-required`, or when `needrestart
-b -k` reports a newer kernel installed than the one running
(`NEEDRESTART-KSTA` 2 or 3); on Debian a kernel update doesn't reliably
write the flag file, so the flag alone isn't enough. **needrestart must
be installed** (`sudo apt install needrestart`): with
`NEEDRESTART_MODE=a` it also restarts, right after each apt run, every
service still running an old library (an OpenSSL update → nginx,
fail2ban, the CrowdSec bouncer, sshd), which is what makes skipping the
reboot safe. Without it the script falls back to the flag file only.
Same policy as the Pi-hole VM and `wazuh-home`.

Like those two, every run ends with one JSON status line in
`/var/log/maint-status.jsonl` (ok / degraded / fail, what failed, apt
packages, reboot). The VPS's Wazuh agent ships it (see
[Wazuh agent](#wazuh-agent) below:
[`host-maint.localfile.xml`](../wazuh/maintenance/host-maint.localfile.xml)
appended to its `ossec.conf`,
[`logrotate-maint-status`](../wazuh/maintenance/logrotate-maint-status)
as `/etc/logrotate.d/maint-status`), and the report shows up in
**#maintenance of the VPS category**.

Before `apt-get update` the script also sets the `wazuh-agent` apt hold
again if it's missing: a remote (WPK) agent upgrade from wazuh-home
installs the package with `dpkg`, which drops the hold, and the agent
must never get ahead of the manager.

### Deploying the script

```bash
sudo mkdir -p /root/vps
sudo cp /path/to/repo/vps/scripts/main.sh /root/vps/main.sh
sudo chmod 700 /root/vps/main.sh
```

Install needrestart, then sanity check it runs (it reboots at the end
if a reboot is pending, so do this once you are ready for one):

```bash
sudo apt install needrestart
sudo needrestart -b -k        # NEEDRESTART-KSTA: 1 = running the newest kernel
sudo /root/vps/main.sh
```

The script is self-contained: env vars, paths, helpers, lock, apt
flow, retention, reboot, all in one file. See header comment in
[`scripts/main.sh`](scripts/main.sh) for the full
phase list and policy notes.

### Cron entry

Install in root's crontab (`sudo crontab -e`), pasting the line from
[`scripts/root_crontab.txt`](scripts/root_crontab.txt):

```
0 5 * * * /bin/bash -lc '/root/vps/main.sh' > /dev/null 2>&1
```

Time choice: 5:00 AM, 35 min before the Vault VM's nightly run at
5:35 AM. VPS is the lighter cycle (apt + reboot if needed, ~2-3 min), it
finishes well before the home stack starts its longer cycle. If the
VPS run fails for any reason there's a 30 min window to notice
before the home cycle compounds.

Verify with:

```bash
sudo crontab -l
```

### The `fetcher` user

A second unprivileged account, mirroring the Vault VM's `fetcher`
pattern (no sudo, SSH-key auth only, read-only on logs, SFTP only, no
shell). Used by TrueNAS to SCP the daily auto-update log home.

```bash
# Create the account
sudo useradd -m -s /bin/bash fetcher

# Lock its password (2026-12-10; it used to get a random one, from the
# days of UsePAM no, when sshd itself refused locked accounts). With
# UsePAM yes sshd leaves the lock check to PAM, which only looks at
# expiry, so the key login works. Same on every host.
sudo passwd -l fetcher

# Set up the SSH dir + the public key TrueNAS will authenticate with.
# Paste the PUBLIC half of the VPS fetch key (ECDSA P-521, its own
# keypair; private half on TrueNAS as /root/.ssh/fetcher_vps_ecdsa521,
# VPS_SSH_KEY in truenas-script.env; see the line format below).
sudo install -d -m 700 -o fetcher -g fetcher /home/fetcher/.ssh
sudo nano /home/fetcher/.ssh/authorized_keys
sudo chmod 600 /home/fetcher/.ssh/authorized_keys
sudo chown fetcher:fetcher /home/fetcher/.ssh/authorized_keys
```

The `authorized_keys` line, with the `restrict` option in front (no
port / agent / X11 forwarding, no PTY, no `~/.ssh/rc` for this key):

```
restrict ecdsa-sha2-nistp521 AAAA... <comment>
```

**No `from=` here, on purpose** (the Vault VM's line has
`from="<truenas_ip>"`): TrueNAS reaches the VPS over the internet from
the home connection, which is behind CGNAT, so its public source address
can change and a `from=` would lock the fetch out. *Planned:* fetching
over the WireGuard tunnel instead would give a fixed source address and
allow a `from=` here too.

Update `/etc/ssh/sshd_config` to allow `fetcher` to log in (the
hardened config from the "SSH hardening" section above starts with
`AllowUsers admin` only, fetcher has to be added explicitly):

```
AllowUsers admin fetcher
```

And make `fetcher` SFTP-only with a `Match` block at the **very end** of
`/etc/ssh/sshd_config` (same block as the Vault VM, see
[REBUILD.md](../vaultwarden/REBUILD.md) Phase 2; the whole file as deployed:
[`sshd_config-vps`](sshd_config-vps)). It must stay last: every line after
a `Match` belongs to it.

```
Match User fetcher
    ForceCommand internal-sftp
    AllowTcpForwarding no
    X11Forwarding no
```

A shell login then gets "This service allows sftp connections only."
TrueNAS's plain `scp` keeps working, since OpenSSH 9.0+ `scp` uses the
SFTP protocol. **Never add `-O`** to the scp calls in
`truenas-script.sh`: that's the legacy scp protocol, which runs `scp` as
a remote command, and the ForceCommand refuses it.

Apply:

```bash
sudo sshd -t                              # syntax check before restart
sudo systemctl restart ssh
```

### Log permissions

`/srv/logs/system/` is created by `main.sh` on first run via
`mkdir -p`. Default umask (022) makes it world-readable, which is
fine on the VPS, the only real users are `admin` and `fetcher` and
the log contents are non-secret apt output. The fetcher account can
read it as-is, no group-membership tricks needed.

If the directory does not exist yet (you haven't run the script
manually before the first cron firing), the cron run will create it
on its first invocation. Until then, `scp` from TrueNAS just gets
"no such file or directory", harmless.

### Verifying

After the first scheduled (or manual) run:

```bash
ls -la /srv/logs/system/                              # daily file present?
sudo tail -50 /srv/logs/system/system-autoupdate-*.log
```

And from the TrueNAS side, dry-run the pull as the user that owns
the SSH key. Use the same host name `truenas-script.sh` uses
(`VPS_HOST` in its `truenas-script.env`): TrueNAS's `known_hosts` entry is keyed on it, so a
different spelling (raw IP vs name) fails host-key verification for an
unrelated reason.

```bash
# A shell must be REFUSED (SFTP-only account):
ssh -i /root/.ssh/fetcher_vps_ecdsa521 -p <ssh_port> fetcher@<vps_ip>
#   expect: "This service allows sftp connections only." and the connection closes

# A file copy must work (plain scp = SFTP protocol; never add -O):
mkdir -p /tmp/test-pull
scp -i /root/.ssh/fetcher_vps_ecdsa521 -P <ssh_port> \
    "fetcher@<vps_ip>:/srv/logs/system/system-autoupdate-$(date +%F).log" /tmp/test-pull/
#   expect: the file lands in /tmp/test-pull/
```

If both succeed, wire the actual pull into the TrueNAS-side script
that already pulls from the Vault VM (or stand up a sibling script
pointing at the VPS).

---

## Wazuh agent

Agent `vault-deb13-fsn1` (installed 2026-11-29), enrolled with
`wazuh-home` over the WireGuard tunnel: `wg0.conf`'s `AllowedIPs` has a
/32 for wazuh-home, and OPNsense rule #4 above lets the VPS's tunnel IP
reach it on 1514 (events) and 1515 (enrolment). Same steps as every
other host:

1. Install it with the command from the Wazuh dashboard (*Agents →
   Deploy new agent*: Linux DEB amd64, the manager's address, the agent
   name), then `sudo systemctl daemon-reload` and
   `sudo systemctl enable --now wazuh-agent`.
2. **Enrolment password**: `sudo` drops an exported
   `WAZUH_REGISTRATION_PASSWORD`, which gave "Invalid password" here. What
   worked: write the password into `/var/ossec/etc/authd.pass` (owner
   `root:wazuh`, mode 640), restart the agent once, check it's Active
   on the manager, then delete the file. Never type it on a command line
   that lands in the shell history.
3. Add the Wazuh apt repository from the official docs (GPG key into
   `/usr/share/keyrings`, the sources entry), so the nightly run sees new
   agent versions, then `sudo apt-mark hold wazuh-agent` (check with
   `apt-mark showhold`).
4. Append [`host-maint.localfile.xml`](../wazuh/maintenance/host-maint.localfile.xml)
   to `/var/ossec/etc/ossec.conf`, install
   [`logrotate-maint-status`](../wazuh/maintenance/logrotate-maint-status)
   as `/etc/logrotate.d/maint-status`, restart the agent.

Checks: on wazuh-home `sudo /var/ossec/bin/agent_control -l` lists the
agent as Active; on the VPS
`sudo grep maint-status /var/ossec/logs/ossec.log | tail -2` shows
`Analyzing file: '/var/log/maint-status.jsonl'`.

It ships the nightly status line, `dpkg.log` (a default localfile, for
#config-files), `fail2ban.log`
([`fail2ban-agent.localfile.xml`](../wazuh/fail2ban/fail2ban-agent.localfile.xml),
appended the same way: every SSH ban posts to #fail2ban; tested
2026-11-29 from a VPN with three logins as a non-existent user) and the
stock checks (SCA, rootcheck). Still to add: nginx and the CrowdSec
bouncer.

Upgrades come from the manager like for every agent
([`../wazuh/UPGRADE.md`](../wazuh/UPGRADE.md)).

---

## Operational notes

### When the VPS reboots

The systemd units (`wg-quick@wg0`, `nginx`, `ssh`) are all enabled,
so a reboot brings everything back automatically. Verify on first
boot after any maintenance:

```bash
sudo wg show                  # tunnel handshake recent?
sudo systemctl status nginx --no-pager | head -8
sudo ufw status verbose
```

### When the home internet drops

The WG tunnel will sit in "no recent handshake" until the home end
becomes reachable again. Once OPNsense is back online and reachable
from the VPS, the `PersistentKeepalive = 25` on the VPS side will
re-establish the handshake within ~25 seconds.

External clients hitting the VPS during the home outage get a TCP
RST after a brief connect timeout (nginx has nothing to forward to;
the upstream is unreachable). This is expected and correct
behavior; they retry, they get connected once home is back.

The CrowdSec firewall bouncer on the VPS side can't poll the home
LAPI during the outage. Default behavior is fail-open on stale
cache: previously-pulled decisions keep being enforced until they
expire, after which the VPS edge stops dropping banned IPs until
home is back. Acceptable trade-off, the BunkerWeb in-stack bouncer
is dead too during a home outage by definition, so "no enforcement"
during a home outage is consistent across both layers.

### If you ban your own IP

The VPS drops banned IPs on every port except WireGuard's (our own chains
in `crowdsec-nftables.nft`, the bouncer only fills the sets), so a
self-inflicted ban locks you out of SSH at the VPS public IP too, not just
HTTPS to Vaultwarden. The rescue path works regardless:

1. SSH into the home Vault VM (`192.168.50.3`) from any LAN client.
   The home VM is on a private LAN; it doesn't go through the VPS,
   so the VPS bouncer can't see or affect that connection.
2. Delete the decision on the home LAPI:
   ```bash
   podman exec crowdsec cscli decisions delete --ip <your_banned_ip>
   ```
3. Within ~10s the VPS bouncer pulls the deletion and your IP comes
   back out of the nftables set. SSH from the previously-banned IP
   now works again.
4. Still blocked after a minute? Then the bouncer isn't getting the
   deletion. Get onto the VPS from another IP (VPN, phone on mobile
   data) and restart it, which rebuilds the tables and refills the set
   from the current decision list:
   ```bash
   sudo systemctl restart crowdsec-firewall-bouncer
   sudo nft list ruleset | grep -c '<your_banned_ip>'   # want 0
   ```
   Before 2026-12-13 this was the ONLY way out when the banned IP was
   the home's own public IP: the ban dropped the WireGuard packets, so
   the bouncer couldn't pull anything. The WireGuard exemption in
   `crowdsec-nftables.nft` fixes that; step 4 stays as the fallback.

If you don't have LAN access (e.g., you're traveling and the VPN IP
you usually use got banned), Hetzner's rescue console at
[robot.hetzner.com](https://robot.hetzner.com) is the fallback:
attach a rescue system, mount the disk, and either edit the bouncer
config to disable it temporarily or `systemctl mask
crowdsec-firewall-bouncer` from inside the chroot. More involved,
but always available.

CrowdSec's default `crowdsecurity/whitelists` parser auto-whitelists
RFC1918 + WG private addresses at the engine layer, so the tunnel's
INSIDE addresses (`10.10.10.0/30`) never get banned. The packets that
carry the tunnel are a different story: they come from the home's
public IP, which can be banned like any other (and is shared, CGNAT).
That's what the WireGuard exemption in
[`crowdsec/crowdsec-nftables.nft`](crowdsec/crowdsec-nftables.nft) is
for: a banned home IP still can't reach SSH / 80 / 443 at the VPS, but
the tunnel, and so the vault for everyone else and the unban path,
stays up.

### When the VPS is replaced (re-provisioned)

If you spin up a new VPS instance (e.g., to rotate the IP after
suspecting a compromise, or to upgrade plans), re-run this whole
runbook. The home OPNsense side stays put; only the VPS public
key, IPs, and PTR record change. Update the A records in
DNS, update the OPNsense WG peer's "Public key" + "Endpoint
address" fields, and the tunnel re-establishes.

The CrowdSec bouncer needs to be re-installed too (it's a stateless
puller, so nothing precious lives on the old VPS): run the install
+ configure steps under "CrowdSec bouncer (block banned IPs at the
VPS edge)" again. The pre-registered `VPS_FW_BOUNCER` entry on the
home LAPI is keyed by the API key value, not by VPS identity, so
the same key keeps working on the new VPS, no `cscli` cleanup
needed on the home side.

### Updating nginx stream config

Edit `/etc/nginx/streams.d/passthrough.conf` directly on the VPS,
then:

```bash
sudo nginx -t && sudo systemctl reload nginx
```

If you commit changes to this folder in the repo, copy the updated
template back to the VPS as part of the deploy. There's no
auto-sync; the in-repo files are documentation-of-record, not
config-management push.

---

## Cross-references

- [`../vaultwarden/README.md`](../vaultwarden/README.md): the Vaultwarden overview; its
  [`docs/`](../vaultwarden/docs/) have the broader architecture context, log pipeline,
  and operational sections
- [`../vaultwarden/REBUILD.md`](../vaultwarden/REBUILD.md): full-stack rebuild runbook;
  the VPS is provisioned as part of a phase that references this
  folder
- [`../vaultwarden/docker-compose.public-dns01.yml`](../vaultwarden/docker-compose.public-dns01.yml):
  the home-side compose flavor that pairs with this VPS topology
  (port 80 + 443 exposure, DNS-01 ACME via Cloudflare API). Also
  defines the `BOUNCER_KEY_VPS_FW_BOUNCER` env var on the crowdsec
  service that pre-registers the VPS bouncer on container start
- [`crowdsec/crowdsec-firewall-bouncer.yaml`](crowdsec/crowdsec-firewall-bouncer.yaml):
  bouncer config to deploy at `/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml`
  on the VPS (only `api_url` + `api_key` need editing from this template;
  `set-only: true`)
- [`crowdsec/crowdsec-nftables.nft`](crowdsec/crowdsec-nftables.nft) +
  [`crowdsec/crowdsec-firewall-bouncer.override.conf`](crowdsec/crowdsec-firewall-bouncer.override.conf):
  the bouncer's nftables tables (ban drop on every port except WireGuard
  51820/udp) and the systemd drop-in that loads them before every start
- [`dnscrypt-proxy/dnscrypt-proxy.toml`](dnscrypt-proxy/dnscrypt-proxy.toml):
  encrypted DNS (DoH to Quad9), plain Quad9 is the backup
- [`scripts/main.sh`](scripts/main.sh) +
  [`scripts/root_crontab.txt`](scripts/root_crontab.txt): nightly
  apt cycle + reboot only when needed, see "Automated maintenance + log
  fetcher" above for deploy procedure + the `fetcher` user setup
- [`../dmz-gw/squid/`](../dmz-gw/squid/): for comparison, the outbound-side
  proxy in the same stack (Squid for Vault VM egress, running on
  dmz-gw)
- [`../wazuh/`](../wazuh/): same convention for the
  Wazuh manager VM
