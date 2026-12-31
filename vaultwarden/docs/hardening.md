# Hardening: containers, Vaultwarden and the host

[← Vaultwarden overview](../README.md)

The protections underneath the proxy: how the containers are locked down, the Vaultwarden settings that shrink its attack surface, and the Lynis-guided hardening of the VM itself.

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

## 🔐 Vaultwarden Configuration

The compose file enforces a tight access policy and a hardened icon-fetch path:

### **Access policy**

| Variable | Value | Purpose |
|----------|-------|---------|
| `SIGNUPS_ALLOWED` | `false` | Prevents unauthorized account creation. |
| `INVITATIONS_ALLOWED` | `false` | Disables user-to-user invites. |
| `SENDS_ALLOWED` | `false` | Disables the file/note-sharing feature. Reduces attack surface; not needed in this setup. |
| `USER_ATTACHMENT_LIMIT`, `ORG_ATTACHMENT_LIMIT` | `0` | No attachments. Vaultwarden refuses before the upload with a clear message; without it only the WAF did, and its 403 logged the app out and got the home IP banned. |
| `PASSWORD_HINTS_ALLOWED` | `false` | Disables the "forgot master password hint" flow. The hint itself leaks information about master-password patterns to anyone who knows the email. |
| `EMERGENCY_ACCESS_ALLOWED` | `false` | Disables the "emergency access contacts" feature. The delayed-takeover flow is an attack path if a contact account is ever compromised or configured by mistake. |
| `REQUIRE_DEVICE_EMAIL` | `true` | First login from a new device fingerprint sends an *informational* email (not a code-entry verification, that's `_enable_email_2fa`, opt-in per-user). With this `true`, the login *fails* if SMTP delivery fails, useful as an alarm + hard gate against silent unknown-device logins. Existing devices keep working regardless. |

### **Icon fetching**

The previous setup disabled icon download entirely. The new setup uses Bitwarden's central icon CDN as a middle ground:

| Variable | Value | Purpose |
|----------|-------|---------|
| `ICON_SERVICE` | `bitwarden` | Tells clients to fetch favicons from `icons.bitwarden.net` directly (client-side, never through this server), so the server itself needs no way out for icons at all. |
| `DISABLE_ICON_DOWNLOAD` | `true` | Belt-and-suspenders: kills VW's server-side icon fetcher entirely. Guards against (a) misbehaving clients hitting `/icons/<host>/icon.png`, (b) SSRF where `/icons/<attacker-host>/...` would otherwise trigger arbitrary outbound HTTP, (c) accidental future flip of `ICON_SERVICE` back to `internal`. |
| `ICON_CACHE_NEGTTL` | `0` | Disables negative icon caching (default 3-day NEGTTL would otherwise remember failed lookups for 72h). Inert today thanks to `DISABLE_ICON_DOWNLOAD`, but kept for clarity. |

Trade-off: with `ICON_SERVICE: bitwarden`, Bitwarden Inc. sees the domains your clients look up icons for (just the domain, no credentials). For most homelab setups that's an acceptable privacy cost vs. a chatty allowlist and SSRF surface.

### **Real client IP**

| Variable | Value (all three flavors) |
|----------|---------------------------|
| `IP_HEADER` | `X-Real-IP` (Vaultwarden's default, written out) |

BunkerWeb's realip module first sets `$remote_addr` to the real client (from the PROXY protocol header in `public-*`, from `CF-Connecting-IP` in `cf-tunnel`), then its reverse proxy sends `X-Real-IP $remote_addr` upstream (checked in its generated nginx config). Nothing in front can inject that header. Not `X-Forwarded-For`: a client can send its own, so the logged IP could be faked. Until 2026-12-14 the compose files said `CLIENT_IP_HEADER`, which isn't a Vaultwarden setting, so Vaultwarden was already on its `X-Real-IP` default.

Either way, Vaultwarden logs the actual visitor IP, which is what the CrowdSec parser needs for ban decisions.

---

## 📁 Folder permissions (and the one ACL)

Since 2026-12-25 no folder with vault data or complete requests is open to every user on the VM. Before that, `fetcher` (the SFTP account TrueNAS logs in with) could read all the WAF and Vaultwarden logs, so a stolen TrueNAS key would have been enough to download them.

| Folder | Mode | Who gets in |
|---|---|---|
| `/srv/vw-data`, `/srv/vw-logs` | `750 poduser:poduser` | `poduser` (the containers), root |
| `/srv/backups` | `750 root:fetcher` | root, `fetcher` (read) |
| `/var/log/modsec-events` | `750 modsectail:modsectail` | `modsectail`, root (the Wazuh agent) |
| `/srv/bw-logs` | **ACL** | `poduser`, BunkerWeb, `modsectail` (read), root |

**Why `/srv/bw-logs` needs an ACL.** Normal permissions have room for one owner and one group. This folder has three users besides root, with different rights:

| Who | Needs | Why |
|---|---|---|
| `poduser` | read, write | the owner; CrowdSec's container reads the logs as this user |
| `165636` | read, write | `nginx` inside the rootless BunkerWeb container, it writes the logs |
| `modsectail` | read | the WAF sidecar that sends flagged requests to Wazuh |

Until then the last two only got in because the folder was open to everyone. An ACL is a guest list on top of the normal permissions:

```bash
sudo setfacl -m u:165636:rwx,u:modsectail:rx,g::rx,o::- /srv/bw-logs
getfacl /srv/bw-logs      # shows the list; ls -ld shows a + at the end
```

What breaks without it: without `modsectail` the WAF alerts stop, without any error on Discord. Without `165636`, BunkerWeb can't open its `error.log` and doesn't start (seen in a Docker test). On the VM there's a second safety net for that one: `DAC_OVERRIDE` from the compose file is active in the container (`CapEff: 4c3`), so BunkerWeb gets in even if its number changes.

* **The number** is `poduser`'s first one in `/etc/subuid` + 101 (nginx in the image) - 1, so 165536 + 101 - 1. Check it after a rebuild: `stat -c %u /srv/bw-logs/error.log`.
* **No `chmod` on this folder afterwards.** With an ACL, the group part of the mode is the limit for every guest, so a `chmod 750` takes away BunkerWeb's right to write. Run the `setfacl` line again if it happens.
* **Copying it:** plain `rsync -a` and `cp -r` drop ACLs, use `rsync -aA` or set it again.
* Only the folder has an ACL. The files in it are `0644`, but nobody gets to them without getting into the folder first.

## 🛡️ Host hardening (Lynis, work in progress)

Periodically auditing the VM with [Lynis](https://cisofy.com/lynis/) and tracking the hardening index over time. Lynis catches OS-layer drift the container-level hardening doesn't touch: kernel sysctls, PAM, SSH config, package integrity, filesystem perms, etc. Run with `sudo lynis audit system` (`apt install lynis` from Debian's repo).

**Current baseline: 76 / 100** on this single-purpose Debian 13 VM running rootless Podman + BunkerWeb + CrowdSec + Vaultwarden.

### Base hardening pass (done)

* `/etc/sudoers.d` permissions tightened to mode 750
* Docker daemon removed entirely (was leftover from earlier debugging; on Debian 13's podman 5.x, `podman-compose config --services` produces clean output so docker is no longer needed for compose parsing)
* SSH already hardened in `sshd_config`: `AllowUsers` restriction, tightened `MaxAuthTries`, `ClientAliveInterval` / `ClientAliveCountMax` for stale-session timeout, `LoginGraceTime`, `PermitRootLogin`, `X11Forwarding off`, `PrintLastLog yes` (Lynis SSH-7408), etc. Everything lives in the one main file; the `Include` of `sshd_config.d/` stays commented on purpose. Full reference copy in [REBUILD.md](../REBUILD.md) (port left as a placeholder); the file exactly as deployed: [`host-hardening/sshd_config-vault`](../host-hardening/sshd_config-vault). The keys are ECDSA P-521, see the post-quantum point below.
* SSH, CIS items from the Wazuh SCA scan (2026-11-19): `UsePAM yes` (was `no`: PAM's session modules, so `libpam-tmpdir` and the logind session, now apply to SSH logins; adds no login method since password and keyboard-interactive auth stay off), `DisableForwarding yes`, `MACs` limited to SHA-2, `MaxStartups 10:30:60`. Backup of the pre-change file at `/root/sshd_config.bak`. The edge VPS got the same SSH lines, sudo files and `/dev/shm` line the same day, by hand (it had no Wazuh agent yet), see [`vps/README.md` § SSH hardening](../../vps/README.md#ssh-hardening).
* SSH, post-quantum (2026-12-10): key exchange limited to ML-KEM / sntrup761, a P-384 host key as the only one offered, ECDSA P-521 login keys only (admin and fetcher), same as every host: see the root README, *SSH on every host*.
* sudo, same scan: `/etc/sudoers.d/50-hardening` ([`host-hardening/sudoers-hardening`](../host-hardening/sudoers-hardening), mode 0440) gives sudo its own log, `/var/log/sudo.log` (who, terminal, directory, target user, exact command, failed attempts too), and cuts the password cache to 5 minutes per terminal (default 15). Rotated monthly, 12 kept, by `/etc/logrotate.d/sudo-log` ([`host-hardening/logrotate-sudo-log`](../host-hardening/logrotate-sudo-log)). Never edit sudoers.d in place: write to `/tmp`, `sudo visudo -cf` it, then `sudo install -m 0440` it, since a syntax error there breaks sudo for everyone.
* `/dev/shm` mounted `noexec` (plus the existing `nosuid,nodev`) via an `/etc/fstab` line, `tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0`. Shared memory is world-writable and a common place for malware to drop and run a binary; now nothing there can be executed. Containers have their own `/dev/shm`. Check: `findmnt -kn /dev/shm` shows `noexec`.
* Left alone from that scan on purpose: `su` restriction, `ENCRYPT_METHOD` in `login.defs` and `nullok` removal. Each means editing a package-owned file, and an edited one keeps our old version at every `util-linux` / `login` / PAM update until someone merges it by hand. Debian already hashes with yescrypt, no account has an empty password, and `su` isn't used (sudo is). Also accepted: separate partitions, bootloader password, chrony (timesyncd passes), journal-remote and AIDE (Wazuh ships logs and does FIM), password aging (SSH is key-only). Host firewall and auditd are possible later projects.
* **fail2ban** for SSH bruteforce protection (`/etc/fail2ban/jail.local`, repo copy [`host-hardening/jail-vault.local`](../host-hardening/jail-vault.local), enables the `sshd` jail with `maxretry=3 / findtime=10m / bantime=1h`, reading `/var/log/auth.log`). Belt-and-suspenders on top of the key-only auth + `AllowUsers` posture above. Requires `rsyslog` to populate `/var/log/auth.log` (Debian 13 is journald-only by default; `sudo apt install rsyslog -y` ships the package config that splits authpriv events into that file). The same fail2ban + rsyslog setup runs on the edge VPS; see [`vps/README.md` § "fail2ban for SSH"](../../vps/README.md). Separate from CrowdSec, which handles application-layer scenarios (Vaultwarden bruteforce, community blocklists, etc.) at BunkerWeb + the VPS firewall bouncer.
* `libpam-tmpdir` for per-session `$TMPDIR` isolation (mitigates `/tmp` symlink and info-leak attacks)
* **Kernel modules blocked from loading**, one `/etc/modprobe.d/` file per vulnerability, each line `install <module> /bin/false`. An unprivileged process can otherwise get a module auto-loaded just by opening the matching socket type, which is how these local-root bugs get reached. Nothing on this VM uses any of them. Same set on the edge VPS ([`../vps/README.md`](../../vps/README.md) § Kernel modules blocked) and on dmz-gw. Repo copies of all five files: [`host-hardening/`](../host-hardening/) (`disable-algif.conf`, `dirtyfrag.conf`, `pintheft.conf`, `disable-sctp.conf`, `attack-surface.conf`).

  | File | Blocks | Added | Why |
  |---|---|---|---|
  | `disable-algif.conf` | `algif_aead` | 2026-04-30 | **Copy Fail**, CVE-2026-31431 (disclosed 2026-04-29): bug in the AF_ALG AEAD userspace-crypto socket lets any local user write to any file they can read, so root, and a container escape. CERT-EU / Ubuntu's interim mitigation was exactly this line |
  | `dirtyfrag.conf` | `esp4`, `esp6`, `rxrpc` | 2026-05-09 | **Dirty Frag**, CVE-2026-43284 (IPsec ESP) + CVE-2026-43500 (RxRPC), disclosed 2026-05-07 with a public PoC: Copy Fail's successor, page-cache writes to root on every major distro, and it works even with `algif_aead` blocked. ESP is IPsec (not used, WireGuard doesn't need it), RxRPC is AFS (not used) |
  | `pintheft.conf` | `rds`, `rds_tcp`, `rds_rdma` | 2026-05-21 | **PinTheft**, CVE-2026-43494 (public PoC 2026-05-21): double page release in RDS (Reliable Datagram Sockets) zerocopy send, chained with io_uring into a page-cache write of a SUID-root binary |
  | `disable-sctp.conf` | `sctp` | 2026-11-18 | **nginx2root** (CVE-2026-123007 et al.): its root step is an SCTP kernel bug (no CVE yet), turning an nginx worker RCE into host root, including out of a container |
  | `attack-surface.conf` | ~70 modules: rare network protocols (dccp, tipc, can, ax25, l2tp, ...), tunnel devices (ipip, sit, gre, vxlan, ...), filesystems nothing here mounts (cramfs, hfs, udf, squashfs, ...), hardware a VM doesn't have (usb-storage, firewire, thunderbolt, floppy) | 2026-11-19 | Ahead of time instead of after the next disclosure: all four bugs above lived in code like this. Checked against `lsmod` first, nothing in use is in it. Repo copy with the full list and what's deliberately left alone: [`host-hardening/attack-surface.conf`](../host-hardening/attack-surface.conf) |

  Each of the four per-vulnerability files says the same in its header comment: the bug and CVE, what the module is, when it was added on each machine, and the `debsecan` line to check the kernel fix.

  All four per-vulnerability files were interim mitigations until patched kernels shipped. They stay anyway: nothing here uses those modules, so the block costs nothing and keeps the next bug in the same code unreachable too. Whether the installed kernel has the actual fixes: `sudo debsecan --suite trixie | grep -E "CVE-2026-(31431|43284|43500|43494)"` (no output = fixed or not affected).

  Only works because Debian builds these as modules, not into the kernel (`grep CONFIG_IP_SCTP= /boot/config-$(uname -r)` shows `=m`; `=y` would make the file useless). A block doesn't unload a module that's already loaded: when adding one, check `lsmod | grep -w <module>` and `rmmod` it (or reboot). **After every change in `/etc/modprobe.d/`, run `sudo update-initramfs -u`**: the initramfs carries its own copy of that directory, and modules loaded in early boot (e.g. `floppy`) ignore a block it doesn't have yet. Found 2026-11-19: `floppy` was still loaded after a reboot until the initramfs was rebuilt. Check with `lsinitramfs /boot/initrd.img-$(uname -r) | grep modprobe.d/`. Check the effective set with `sudo modprobe -c | grep -E "^install \S+ /bin/false"`. The two other files in there, `fbdev-blacklist.conf` and `intel-microcode-blacklist.conf`, come with packages; leave them alone. If something stops working after a reboot, `sudo journalctl -b | grep -i modprobe` names the module that got refused.
* **io_uring disabled**: `/etc/sysctl.d/90-attack-surface.conf` with `kernel.io_uring_disabled = 2` (2026-11-19, repo copy [`host-hardening/sysctl-vault.conf`](../host-hardening/sysctl-vault.conf)). Long run of kernel local-root bugs, PinTheft used it, nothing here needs it. Unprivileged user namespaces deliberately stay on (`kernel.unprivileged_userns_clone = 1`): rootless podman runs on them. Check: `cat /proc/sys/kernel/io_uring_disabled` shows `2`.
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
