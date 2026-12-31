# dmz-gw (DMZ gateway for the Vault VM)

The Vault VM's only way out. A small Debian 13 VM (`dmzgw-home`) in its own
VLAN that gives the Vault VM exactly two services:

- **DNS** on port 53: a Pi-hole that only resolves the domains on the Vault
  allowlist ([`vault_domains_allow_dns.txt`](vault_domains_allow_dns.txt)),
  forwarding to a local `dnsproxy` (DNS-over-HTTPS upstream).
- **HTTP/HTTPS egress** on port 3128: a Squid allowlist proxy
  ([`squid/`](squid/)).

Until November 2026 the LAN Pi-hole VM did both jobs. Moving them here took
them out of the LAN: the Vault VM, the only internet-facing VM, has no path
to VLAN 10 at all. Every DNS query from the Vault VM is still shipped to
Wazuh (the same `pihole-ftl-tail` sidecar that used to run on the LAN
Pi-hole, [`../wazuh/sidecar/`](../wazuh/sidecar/)).

> **Status: in production since 2026-11-28.** Built 2026-11-23 to 26, moved
> to its own VLAN (DMZGW) on 2026-11-27, Vault VM cutover on 2026-11-28 (its
> DNS through the VLAN DMZ DHCP, its proxy in the four
> [`../vaultwarden/host-config/`](../vaultwarden/host-config/) files). What's still open is at the
> end, under "Still to do".

## Architecture

```
Vault VM (VLAN DMZ) ──53──>  dmzgw-home (VLAN DMZGW) ── Pi-hole ── dnsproxy ──443 DoH──> upstream
                    ──3128─>                          ── Squid ─────────────────80/443──> allowlisted sites
                                                      ── sidecar ── Wazuh agent ──> wazuh-home
TrueNAS ──SSH (SFTP only, fetcher)──> /srv/logs (TrueNAS pulls the logs, dmzgw-home mounts nothing)
```

Design decisions:

- **Alone in its own VLAN.** OPNsense allows the Vault VM to reach it on 53
  and 3128 only, and lets it out on 80/443 (private ranges blocked), plus
  its own DNS to public resolvers, NTP to the firewall and the Wazuh agent.
- **Its own DNS comes from public resolvers** (DHCP), not from its Pi-hole, so
  apt, image pulls and the Wazuh agent keep working while the containers are
  down. Its Pi-hole only serves the Vault VM.
- **No TrueNAS mount.** The DMZGW VLAN has no path to the LAN; TrueNAS pulls
  the logs over SFTP instead (`fetcher`, same as the Vault VM and the VPS).
- **Rootless Podman with podman-compose** for Pi-hole and dnsproxy, the same
  setup as the Vault VM (`poduser`, linger, host networking so the services
  see the Vault VM's real IP).
- **Squid is the Debian package**, not a container, as it was on the LAN
  Pi-hole VM: the nightly apt run patches it, it runs as the unprivileged `proxy`
  user, and there is no image to rebuild.
- **Same hardening as the Vault VM**, file for file, where it applies.

## Phase 1, Proxmox VM (done)

| Setting | Value |
|---|---|
| OS | Debian 13 netinst, guided partitioning (one partition + swap), SSH server + standard system utilities only |
| CPU | 2 cores, affinity `0-16,18-34` (the Vault VM has its own physical core, see [`../proxmox/cpu-affinity.md`](../proxmox/cpu-affinity.md)) |
| RAM | 2 GB, ballooning off |
| Disk | 32 GB on the ZFS pool, Discard + SSD emulation on, cache default (no cache: ZFS already caches in its ARC) |
| Other | QEMU guest agent on, start at boot |
| Hostname | `dmzgw-home` |

## Phase 2, Debian base (done)

- Admin user `gwadmin` (key login, in the `sudo` group; `sudo` installed by
  hand because the installer skips it when root has a password). The root
  password is kept for the Proxmox console only: `PermitRootLogin no`.
- Timezone `Europe/Luxembourg`; `qemu-guest-agent`, `needrestart`,
  `net-tools`, `fastfetch`, `tmux`, `ufw` installed.

## SSH (done)

`/etc/ssh/sshd_config` ([`host-hardening/sshd_config-dmzgw`](host-hardening/sshd_config-dmzgw)) is the Vault VM's file
([`../vaultwarden/host-hardening/sshd_config-vault`](../vaultwarden/host-hardening/sshd_config-vault)) with one change:
`AllowUsers gwadmin fetcher`. Same non-default `<ssh_port>` as the Vault VM,
keys only, SHA-2 MACs, `UsePAM yes` with password and keyboard-interactive
auth off, forwarding off, `Match User fetcher` with `ForceCommand internal-sftp`
as the last block, `Include` of `sshd_config.d/` commented out.

Checks after a change: `sudo sshd -t`, then from a second terminal
`ssh -p <ssh_port> gwadmin@<dmzgw-ip>` logs in and
`ssh -p <ssh_port> -o PubkeyAuthentication=no gwadmin@<dmzgw-ip>` fails with
`Permission denied (publickey)`.

## `fetcher` (done)

Same account as on the Vault VM and the VPS: created with `adduser`, removed
from Debian 13's default `users` group (`sudo gpasswd -d fetcher users`),
empty name field, `chage -l fetcher` shows "never", password locked (`passwd -l`).
Its key (ECDSA P-521, one per target, generated in Termius like the others,
private half on TrueNAS as `fetcher_dmzgw_ecdsa521`) is in
`authorized_keys` with `from="<truenas-ip>",restrict`, see
[`../vaultwarden/REBUILD.md`](../vaultwarden/REBUILD.md) Phase 9. TrueNAS pulls the nightly log with
it over SFTP; a shell login is refused.

## UFW (done)

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow <ssh_port>/tcp comment 'SSH'
sudo ufw allow from <vault-vm-ip> to any port 53 comment 'DNS from Vault VM'
sudo ufw allow from <vault-vm-ip> to any port 3128 proto tcp comment 'Squid from Vault VM'
sudo ufw allow 443/tcp comment 'Pi-hole web UI'
sudo ufw enable
```

SSH and the Pi-hole UI are open to any source here: OPNsense decides who can
reach the VM at all (admin devices only). DNS and Squid only from the Vault VM.

## Rootless Podman (done)

Same as the Vault VM ([`../vaultwarden/REBUILD.md`](../vaultwarden/REBUILD.md) Phase 5):

```bash
sudo adduser --disabled-password --gecos "" poduser
sudo gpasswd -d poduser users
sudo apt install -y podman podman-compose uidmap slirp4netns fuse-overlayfs
sudo loginctl enable-linger poduser
sudo -u poduser mkdir -p /home/poduser/.config/containers
echo 'unqualified-search-registries = ["docker.io"]' | sudo -u poduser tee /home/poduser/.config/containers/registries.conf
printf '[containers]\nlog_driver = "k8s-file"\nlog_size_max = 52428800\n' | sudo -u poduser tee /home/poduser/.config/containers/containers.conf
```

`registries.conf` is the Vault VM's file: [`../vaultwarden/host-config/registries.conf`](../vaultwarden/host-config/registries.conf). [`containers.conf`](containers.conf) (since 2026-12-15) has the same settings as the Vault VM's: container output goes to one file per container, capped at 50 MB, instead of the journal, which the Wazuh agent reads. Here that was only about 10 Pi-hole lines a day, so it's for matching the Vault VM, not for the SSDs. Takes effect when the containers are recreated (reboot, an image update, or by hand).

Plus the `pcup` / `pcdown` helpers in `/etc/profile.d/podman_compose_aliases.sh`
([`../vaultwarden/host-config/podman_compose_aliases.sh`](../vaultwarden/host-config/podman_compose_aliases.sh), shared with the Vault VM). Check:
`sudo su - poduser -c 'podman info --format "{{.Host.Security.Rootless}} {{.Store.GraphDriverName}} {{.Host.RootlessNetworkCmd}}"'`
prints `true overlay pasta`.

Two sysctl files:

| File | Repo copy | What |
|---|---|---|
| `/etc/sysctl.d/90-attack-surface.conf` | [`host-hardening/sysctl-dmzgw.conf`](host-hardening/sysctl-dmzgw.conf) | io_uring off, same as the Vault VM |
| `/etc/sysctl.d/99-rootless-podman.conf` | [`host-hardening/rootless-podman.conf`](host-hardening/rootless-podman.conf) | `ip_unprivileged_port_start=53`, so the rootless containers can bind DNS (53) and the Pi-hole UI (443). The Vault VM uses 80 |

Apply with `sudo sysctl --system`.

## Host hardening (done, same set as the Vault VM)

Every file is in [`host-hardening/`](host-hardening/), the same content as the Vault VM's
copies; the reasons are in [`../vaultwarden/docs/hardening.md`](../vaultwarden/docs/hardening.md) § Host hardening.

- [x] sudo: `/etc/sudoers.d/50-hardening` ([`host-hardening/sudoers-hardening`](host-hardening/sudoers-hardening), through `visudo -cf` on a temp copy, mode 0440) and `/etc/logrotate.d/sudo-log` ([`host-hardening/logrotate-sudo-log`](host-hardening/logrotate-sudo-log))
- [x] `/dev/shm` mounted `noexec,nosuid,nodev` (fstab line)
- [x] Kernel modules blocked: the same five files as the Vault VM and the VPS, from [`host-hardening/`](host-hardening/) (`disable-algif.conf`, `dirtyfrag.conf`, `pintheft.conf`, `disable-sctp.conf`, `attack-surface.conf`), then `sudo update-initramfs -u`
- [x] fail2ban + rsyslog: `/etc/fail2ban/jail.local` = [`host-hardening/jail-dmzgw.local`](host-hardening/jail-dmzgw.local), sshd jail with `port = 2222` (not `port = ssh`, which bans port 22 only). fail2ban reads the SSH failures from `/var/log/auth.log`, which rsyslog writes (Debian 13 only logs to the journal without it); its ban log reaches Wazuh through [`../wazuh/fail2ban/fail2ban-agent.localfile.xml`](../wazuh/fail2ban/fail2ban-agent.localfile.xml) (#fail2ban on Discord)
- [x] `libpam-tmpdir`, `debsums`, `debsecan`
- [x] `apt-listbugs` (installed, the nightly `main.sh` has the retry like the VPS)

## Squid (done)

The Debian package (`apt install squid`), not a container: the
nightly apt run patches it. Hardened so that no part of it runs as root:

| Machine path | Repo copy | What |
|---|---|---|
| `/etc/squid/squid.conf` (very top, rest stock) | [`squid/squid.conf`](squid/squid.conf) | Vault VM only, ports 80/443 only, allowlisted domains only |
| `/etc/squid/vault_domains_allow_proxy.txt` | [`squid/vault_domains_allow_proxy.txt`](squid/vault_domains_allow_proxy.txt) | the domain allowlist |
| `/etc/squid/conf.d/dmzgw-hardening.conf` | [`squid/dmzgw-hardening.conf`](squid/dmzgw-hardening.conf) | pinger off (it carries `cap_net_raw`), pid file in `/run/squid/`, no cache, no `Via` / `X-Forwarded-For`, no version string, 5 s shutdown |
| `/etc/systemd/system/squid.service.d/hardening.conf` | [`squid/systemd-hardening.conf`](squid/systemd-hardening.conf) | runs as `proxy` (no root parent), no capabilities, read-only system except its log and spool, syscall filter, AppArmor profile, IP filter |
| `/etc/apparmor.d/local/usr.sbin.squid` | [`squid/apparmor-local-usr.sbin.squid`](squid/apparmor-local-usr.sbin.squid) | lets the profile run `squid-gnutls`: the parent re-executes itself for its worker (`execvp(argv[0])`), and Debian's profile only allows `/usr/sbin/squid` |

- **Log rotation**: Debian's `/etc/logrotate.d/squid` looks for the pid file in
  its default place and silently skips Squid when it isn't there. Squid then
  never starts a new `access.log`, and Wazuh stops seeing its denials. So it
  has to point to the new path:

  ```bash
  sudo sed -i 's#/run/squid\.pid#/run/squid/squid.pid#' /etc/logrotate.d/squid
  ```

  Check: `sudo logrotate -f /etc/logrotate.d/squid` leaves a new `access.log`.
- **AppArmor**: Debian ships `/etc/apparmor.d/usr.sbin.squid` but disables it
  (symlink in `/etc/apparmor.d/disable/`). Removing the symlink and loading
  the profile turns it on; the drop-in also names it (`AppArmorProfile=`),
  because `/usr/sbin/squid` is an alternatives link to `squid-gnutls`.
- **IP filter** (`IPAddressAllow` / `IPAddressDeny`): Squid's own sockets may
  only talk to the Vault VM, localhost and the internet (its DNS servers are
  the public resolvers the DMZGW VLAN's DHCP hands out); every private range
  is dropped, whatever the allowlist says. While dmz-gw was still on VLAN 10
  the line also allowed `192.168.173.1` (OPNsense Unbound, its DNS there);
  removed at the move to the DMZGW VLAN on 2026-11-27.

Checks (all passed 2026-11-25): `ps -eo user,label,cmd | grep [s]quid` shows only `proxy` and the
profile in enforce mode; `systemd-analyze security squid` drops from 9.8 UNSAFE to 1.7 OK;
a request from dmz-gw itself gets `403` and a `TCP_DENIED/403` line; no
`apparmor="DENIED"` lines for squid. From the Vault VM before the cutover
(2026-11-27): `curl -sI -x http://<dmzgw-ip>:3128 https://deb.debian.org`
gives `200`, `https://example.com` gives `403`, and the Squid-denied alert
reached Discord.

## Pi-hole + dnsproxy (done)

[`docker-compose.yml`](docker-compose.yml), deployed to
`/home/poduser/dmzgw/docker-compose.yml`, rootless as `poduser`, host
networking, `pcup` / `pcdown` from that folder. The password comes from
`/home/poduser/dmzgw/.env` (`FTLCONF_webserver_api_password=...`, mode 600,
never in the repo). Pi-hole data: `/home/poduser/dmzgw/pihole/etc-pihole/`.

Same two-container layout as the LAN Pi-hole ([`../pihole/docker-compose.yml`](../pihole/docker-compose.yml)),
with dnsproxy forwarding over DoH to Quad9, like the LAN Pi-hole. Differences: the Vault VM's own name as the only local record,
no SafeSearch / iCloud / Tailscale settings (one client, no browsing, no
Tailscale), NTP off, no `SYS_TIME` / `SYS_NICE` (useless rootless), images
fully qualified (`docker.io/...`). Pi-hole's default rate limit stays on.

Vault policy on Pi-hole's **Default group** (only the Vault VM can reach
this Pi-hole, so no separate group is needed):

1. Lists: remove the default adlist.
2. Lists: add the allowlist URL (raw GitHub URL of
   [`vault_domains_allow_dns.txt`](vault_domains_allow_dns.txt)), Default group.
3. Domains: every Allow Regex from the file's APEX section, **except**
   `cloudfront.net` and `r2.cloudflarestorage.com` (see Squid above).
4. Domains: one Deny Regex `.*`.
5. Tools > Update Gravity.

Test from the VM: `podman exec pihole dig @127.0.0.1 deb.debian.org +short`
returns an address, `example.com` returns `0.0.0.0`.

Web UI certificate: signed by the homelab root CA (made on TrueNAS with
`generate_cert.sh dmzgw-home --no-tailnet --ip <dmzgw-ip>`; SAN `dmzgw-home`,
`dmzgw-home.localdomain` and the VLAN 55 address), cert + key in one file,
copied into the container as `/etc/pihole/tls.pem` (`podman cp`, then
`chown pihole:pihole`, mode 600). It lives in the data folder, so image
updates keep it. FTL logs `does not match domain pi.hole`, harmless.

Start and stop, the same way as the Vault VM:

| File | Machine path | What |
|---|---|---|
| [`start-containers.sh`](start-containers.sh) | `/home/poduser/dmzgw/start-containers.sh` (700) | waits for the network and DNS, then `podman-compose up -d --force-recreate` |
| [`poduser_crontab.txt`](poduser_crontab.txt) | poduser's crontab | `@reboot` runs the script |
| [`dmzgw-shutdown.service`](dmzgw-shutdown.service) | `/etc/systemd/system/` (with poduser's UID filled in) | `podman-compose down` at every shutdown, before poduser's manager stops |

Pi-hole has `stop_grace_period: 30s` in the compose to close its database.

DNS events to Wazuh: the `pihole-ftl-tail` sidecar
([`../wazuh/sidecar/pihole/`](../wazuh/sidecar/pihole/)), a host
systemd unit that reads Pi-hole's database
(`/home/poduser/dmzgw/pihole/etc-pihole/pihole-FTL.db`) and writes one JSON
line per Vault VM query to `/var/log/vault-dns/events.log`. It moved here
from the LAN Pi-hole VM, whose copy was removed at the cutover (LAN DNS
queries don't go to Wazuh). Plus [`logrotate-vault-dns`](logrotate-vault-dns)
(`/etc/logrotate.d/vault-dns`) and [`agent-localfile.xml`](agent-localfile.xml)
(appended at the end of `/var/ossec/etc/ossec.conf`). Squid's `access.log` was picked
up by the agent installer by itself (Squid was installed first).

## Nightly maintenance (`main.sh`, done)

The standard single-file script of the other hosts, closest to the edge
VPS's ([`../vps/scripts/main.sh`](../vps/scripts/main.sh)), run by root's
cron at **04:30**, well before the Vault VM's 05:35 run that needs this
VM's DNS and Squid:

1. Waits up to 5 minutes for the apt/dpkg lock.
2. Gravity update (`pihole -g` in the running container) and new images
   pulled as `poduser`, while Pi-hole keeps answering.
3. `dpkg --configure -a`, the `wazuh-agent` hold set again if a remote
   (WPK) agent upgrade dropped it, `apt-get update`, openssh-server first
   (keeps the hardened `sshd_config`), `upgrade` + `dist-upgrade` with the apt-listbugs
   retry, `autoremove --purge`, `clean`. Edited config files are kept
   (`--force-confold`).
4. Squid check: a new version is reported (Discord @), and it's a problem
   when `squid -k parse` fails, Squid isn't running, its AppArmor profile
   is no longer enforced or it isn't writing to `access.log`.
5. Reboots only when needed (`/var/run/reboot-required` or a newer kernel,
   via `needrestart`). Without a reboot, new images go live through
   `start-containers.sh` (a few seconds without DNS), and both containers
   must be running at the end.

The containers are not stopped for the system update: rootless Podman has
no daemon, so a podman, conmon, netavark or pasta upgrade leaves running
containers alone. Logs: `/srv/logs/system/system-autoupdate-<date>.log`,
30 days, world-readable for `fetcher`. Each run ends with one JSON line in
`/var/log/maint-status.jsonl` (role `dmzgw`), which the Wazuh agent ships
and `custom-discord` posts to `#maintenance` in the dmz-gw Discord category
(webhook key `maintenance-dmzgw`).

| File | Machine path | What |
|---|---|---|
| [`main.sh`](main.sh) | `/root/dmzgw/main.sh` (700, root) | the nightly run |
| [`root_crontab.txt`](root_crontab.txt) | root's crontab | `30 4 * * *`, the order across the hosts in its header |
| [`host-maint.localfile.xml`](host-maint.localfile.xml) | appended to `/var/ossec/etc/ossec.conf` | the agent reads `/var/log/maint-status.jsonl` |
| [`logrotate-maint-status`](logrotate-maint-status) | `/etc/logrotate.d/maint-status` | monthly, `copytruncate` (the agent keeps its read position) |

Uses `needrestart` (kernel check, restarts services on old libraries) and
`apt-listbugs` (both installed). Root's crontab is the whole
[`root_crontab.txt`](root_crontab.txt), header included.

## Still to do

- [x] The `pihole-ftl-tail` sidecar (host systemd unit, as on the LAN Pi-hole VM)
- [x] Nightly `main.sh` (first run ok, report in the dmz-gw `#maintenance`)
- [x] Wazuh agent (package held like on every host)
- [x] Clean shutdown test (dmzgw-shutdown.service)
- [x] Move to the DMZGW VLAN (2026-11-27), then the Vault VM cutover (2026-11-28)
- [ ] Squid's and the sidecar's logs under `/srv/logs` for the TrueNAS pull (today TrueNAS pulls the nightly system log only; both logs already reach Wazuh through the agent)
- [x] Proxmox start order (after the Pi-hole VM, before the Vault VM), see [`../proxmox/README.md`](../proxmox/README.md#vm-start-and-shutdown-order)
