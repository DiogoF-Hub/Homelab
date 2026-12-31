# BunkerWeb: reverse proxy, WAF and security headers

[← Vaultwarden overview](../README.md)

Everything between a client and Vaultwarden: TLS and ACME, the blacklists and rate limits, the custom nginx configs (apex domain, HSTS preload), the blocking ModSecurity / OWASP CRS WAF with every exclusion, and the security headers.

## 🛡️ BunkerWeb Reverse Proxy + WAF

[BunkerWeb](https://www.bunkerweb.io/) is an nginx-based all-in-one reverse proxy that bundles ACME, security headers, country/UA blacklists, rate limiting, ModSecurity (CRS), and CrowdSec bouncer plugins behind a single configuration surface. It replaces the previous Caddy + Certbot + Cloudflare Worker bouncer combination.

The image used in all three compose flavors is the **`bunkerity/bunkerweb-all-in-one`** flavor (single container; no separate scheduler/UI/db), tracking **`:latest`**.

#### Why `:latest`, and what it costs

Deliberate: security fixes land without a manual version bump, which for an internet-facing WAF matters more here than reproducibility does. So this always runs the latest stable BunkerWeb, with whatever OWASP CRS version it ships. Two consequences worth having written down:

* **CRS can change version on any pull, with no changelog gate.** `paranoia.conf` depends on the CRS **v4** variable names `tx.blocking_paranoia_level` and `tx.detection_paranoia_level`. Those were already renamed once, from `tx.paranoia_level` / `tx.executing_paranoia_level` in CRS 3.3.x, with no back-compatibility mapping in either direction. If a future CRS renames them again, `paranoia.conf` silently becomes a no-op: detection drops to PL1, every PL2 exclusion becomes dead weight, and nothing errors. The audit log simply goes quiet, which under the promotion gate below reads as success. This is the single most important reason the post-pull check exists.
* **`:latest` only moves when you pull.** `podman-compose down` followed by `up -d` reuses the local image, so the tag by itself guarantees nothing about freshness. The nightly `docker-update.sh` is what actually advances it.

Post-pull verification commands (BunkerWeb version, CRS version, and proof that paranoia is genuinely at PL2) are in `MONITORING.local.md` § "Post-pull image check". Run it after any image bump.

### **Built-in features used**

| Feature | Configuration | What it does |
|---------|---------------|--------------|
| **ACME** | `AUTO_LETS_ENCRYPT: yes`, `LETS_ENCRYPT_CHALLENGE: dns` (or `http`), `LETS_ENCRYPT_DNS_PROVIDER: cloudflare` | Issues + renews Let's Encrypt certs. DNS-01 in `cf-tunnel` and `public-dns01`; HTTP-01 in `public-http01`. |
| **Reverse proxy** | `USE_REVERSE_PROXY: yes`, `REVERSE_PROXY_HOST: http://vaultwarden:8080`, `REVERSE_PROXY_WS: yes` | Proxies all traffic to Vaultwarden. WS support is required for `/notifications/hub`. |
| **TLS hardening** | `SSL_PROTOCOLS: TLSv1.3`, `SSL_CIPHERS_LEVEL: modern`, `SSL_ECDH_CURVE: X25519MLKEM768:secp384r1:secp521r1` | TLS 1.3 only (since 2026-12-08; TLS 1.2 had no post-quantum key exchange, so it was dropped, along with the `SSL_CIPHERS_CUSTOM` TLS 1.2 suite order); PQC hybrid key exchange (X25519MLKEM768), with P-384 / P-521 for clients that don't have it yet. X25519 and P-256 alone are refused since 2026-12-31 (BunkerWeb's default `auto` still offers them), NIST calls those small curves deprecated. The server picks the group, not the client ([`http/tls-groups.conf`](../bunkerweb/custom-configs/http/tls-groups.conf)), so ML-KEM is used whenever the client has it. SSL Labs: **A** since this change (re-scan 2026-12-08), down from A+ with TLS 1.2 on; dropping TLS 1.2 was the only change. Kept on purpose: post-quantum key exchange for every client matters more than the grade, all the more after the Dec 2026 NSA post-quantum advisory. |
| **Real client IP** | `USE_REAL_IP: yes`, `USE_PROXY_PROTOCOL: yes`, `REAL_IP_HEADER: proxy_protocol`, `REAL_IP_FROM: 10.89.1.0/24 10.89.2.0/24 10.10.10.0/30` | The two `public-*` flavors: the VPS puts the client's IP in a PROXY protocol header, and only the podman networks and the tunnel are trusted to send one. `cf-tunnel` trusts Cloudflare's `CF-Connecting-IP` from the `cloudflared` hop instead. |
| **Country blacklist** | `BLACKLIST_COUNTRY: CN RU KP IR SY CU VE BY` | Geo-blocks at the proxy. |
| **UA blacklist** | `BLACKLIST_USER_AGENT: python-requests python-urllib python-httpx httpx wget go-http-client libwww-perl masscan` (plus BW's own auto-fetched list) | Blocks scripted clients and known bad UAs. |
| **DNSBL** | `USE_DNSBL: yes`, `DNSBL_LIST: bl.blocklist.de dnsbl.dronebl.org` | Checks source IPs against public abuse lists. |
| **BunkerNet** | `USE_BUNKERNET: "no"` | **Disabled** (October 2026). BunkerNet is BunkerWeb's community threat sharing: it pulled ~100 shared bad IPs and reported this instance's attackers upstream. The list download and the reports go through the scheduler (Python, uses the proxy, so Squid), but each nginx worker also pings `api.bunkerweb.io` on every start/reload straight from Lua (`resty.http`, which has no proxy option), so that ping skipped Squid, got dropped by OPNsense and logged `bunkernet:init_worker() ... timeout`. Earlier this was put down to slowness on bunkerity's side; the firewall log (#firewall alerts, `212.47.236.2` = `api.bunkerweb.io`) showed it never left the DMZ. Nothing was lost by turning it off: CrowdSec's community blocklist is far larger and already covers the same ground. |
| **Rate limit** | `USE_LIMIT_REQ: yes`, `LIMIT_REQ_RATE: 5r/s`; `LIMIT_REQ_URL_1: ^/api/config$` at `LIMIT_REQ_RATE_1: 30r/s`; `LIMIT_REQ_URL_2: ^/icons/` at `LIMIT_REQ_RATE_2: 50r/s` | Per-IP throttle, no burst (BunkerWeb 1.6.x dropped `LIMIT_REQ_BURST`). Two routes get higher rates because the Bitwarden iOS app bursts them: ~20 parallel `/api/config` calls on unlock, and one `/icons/<domain>/icon.png` per entry while scrolling. Both are unauthenticated and cheap (icons are a redirect to the Bitwarden icon service). |
| **bad_behavior** | `USE_BAD_BEHAVIOR: no` | **Disabled**, naive non-200 counter false-positives on Vaultwarden's `/admin/diagnostics`. CrowdSec's scenario-based detection covers this surface instead. |
| **ModSecurity / CRS** | `USE_MODSECURITY: yes`, `USE_MODSECURITY_CRS: yes`, `MODSECURITY_SEC_RULE_ENGINE: On` | Engine is **On** (actively blocking) as of 2026-06-16; a request crossing the CRS blocking threshold is rejected (403). Every rule match is still written to `modsec_audit.log`. Exclusions for Vaultwarden's API were tuned + verified against live traffic before the flip; rollback to `DetectionOnly` is trivial if a false positive surfaces. Full detail in the [ModSecurity / OWASP CRS section](#-modsecurity--owasp-crs-blocking-tuned). |
| **CrowdSec bouncer** | `USE_CROWDSEC: yes`, `CROWDSEC_API: http://10.89.1.60:8080`, `CROWDSEC_MODE: live`, `CROWDSEC_CACHE_EXPIRATION: 60` | Looks up each client IP in CrowdSec LAPI on demand (verdict cached 60s); enforces bans inline (returns 403). Not `stream`: that mode re-downloaded the full ~115k-IP decision list on every 15s poll (~70 MB/min, memory spikes in the 192M crowdsec container). |
| **Server header suppression** | `REMOVE_HEADERS: Server Via X-Powered-By X-AspNet-Version X-AspNetMvc-Version` | Removes server-identification headers. |
| **Error-body passthrough** | `INTERCEPTED_ERROR_CODES: ""` | Empty override, BW does NOT replace upstream 4xx/5xx responses with branded HTML pages. Required so Vaultwarden's API JSON error bodies pass through to Bitwarden clients. |
| **Allowed HTTP methods** | `ALLOWED_METHODS: "GET\|POST\|HEAD\|PUT\|PATCH\|DELETE\|OPTIONS"` | Override BW's default (`GET\|POST\|HEAD`). Vaultwarden's API uses PUT (cipher edit + soft-delete to trash via `/api/ciphers/<id>/delete`), PATCH, DELETE, and OPTIONS (CORS preflight from web vault + browser extensions). Without this override, every vault edit 405s at the nginx layer before ModSec or Vaultwarden ever sees the request. Pipe-separated (regex alternation, not commas/spaces). |

### **Custom configs (`bunkerweb/custom-configs/`)**

Mounted at `/data/configs/` inside the container, BunkerWeb's native ingest path. The scheduler scans `/data/configs/<type>/`, writes into its DB, and renders to `/etc/bunkerweb/configs/` (which is internal and writable). Mount is `rw` (not `ro`) because BW's entrypoint creates per-type subdirs on boot.

| File | Type / scope | Purpose |
|------|--------------|---------|
| `server-http/headers-passthrough-apply.conf` | server-http | **Owns all outbound security headers** (HSTS, COOP, Referrer-Policy, Permissions-Policy, X-Content-Type-Options) using `more_set_headers`. Bypasses BW's env-var headers plugin to insulate against version-to-version drift in BW's emission rules. |
| `http/headers-upstream-passthrough.conf` | http | http-scope `map` directives that capture Vaultwarden's `X-Frame-Options` and `Content-Security-Policy` from upstream so the apply file can pass them through (preserving Vaultwarden's per-endpoint control, e.g., the Duo iframe on `/2fa-connector.html`). |
| `server-http/security-txt-lang.conf` | server-http | nginx `location` blocks for `/.well-known/security.txt` and `/robots.txt`; redirects `/security.txt` to the canonical path; re-applies headers (nginx `add_header` in a `location` replaces parent headers, so they must be repeated). |
| `server-http/ipcheck.conf` | server-http | `/__ipcheck` debug endpoint returning the caller's `$remote_addr` as JSON. Bookmark it to verify the PROXY-protocol → realip chain end to end; an RFC1918 address in the response means `REAL_IP_FROM` has stopped covering the bridge podman is SNAT'ing from. |
| `server-http/admin-block.conf` | server-http | `/admin` and `/admin/*` answer **404** on the public vhost (and the apex) since 2026-12-13: the admin panel moved to the LAN-only port 7002. Matched on the normalised URI, so `/%61dmin` or `//admin` land there too; still logged in `access.log`, so CrowdSec's admin-probing scenarios keep counting scanners. |
| `server-http/uri-control-chars.conf` | server-http | Drops requests with a control character in the address (`%0A`, `%09`, ...), before any BunkerWeb check: connection closed, `444` in `access.log`. The limit plugin writes the decoded address to `error.log` unescaped, so a line break in it was a fake log line, enough to get any IP banned by CrowdSec. |
| `http/crowdsec-web-ui.conf` | http | Plain nginx `server` on `:7001` (TLS with the `/ui-tls` cert) proxying to the CrowdSec Web UI at `10.89.1.50:3000`, with its own log files. Not a BunkerWeb service, so none of BW's checks run there; LAN admin only. See [CrowdSec Web UI](crowdsec.md#crowdsec-web-ui). |
| `http/vaultwarden-admin.conf` | http | Plain nginx `server` on `:7002` (TLS with the `/ui-tls` cert) in front of **Vaultwarden's admin panel** (since 2026-12-13): proxies only `/admin`, `/admin/*`, `/vw_static/` and the three Diagnostics probe paths (`/api/config`, `/webauthn-connector.html`, `/notifications/anonymous-hub`) to Vaultwarden's fixed IP `10.89.2.50:8080`, redirects `/` to `/admin`, 404s everything else. Own log files (`vw-admin-access.log` / `vw-admin-error.log`). Not a BunkerWeb service, no BW checks; LAN admin only. See [Admin Web UI access](infrastructure.md#admin-web-ui-access-ports-7000-7001-and-7002). |
| `http/tls-groups.conf` | http | Makes the server pick the TLS key exchange (ML-KEM-768, then P-384, then P-521), BunkerWeb has no setting for that. Has to list the same groups as `SSL_ECDH_CURVE`. |
| `http/apex.conf` | http | Bare-apex support: `map $host $bw_apex_backend` (the apex is the only served name with exactly one dot) plus a loopback-only `server` on `127.0.0.1:18080` returning `{"status": "ok"}` on `/` and a JSON 404 elsewhere. See [Apex domain](#apex-domain-hsts-preload) below. |

`bunkerweb/apex-dispatch.conf` sits **outside** `custom-configs/` on purpose: it is mounted on its own and included **inside** BunkerWeb's generated `location /` through `REVERSE_PROXY_INCLUDES`. Anything in `custom-configs/server-http/` lands at server level, where it must not run.

#### Apex domain (HSTS preload)

The domain is submitted to [hstspreload.org](https://hstspreload.org/), which requires the **bare apex** (not just the vault subdomain) to redirect HTTP to HTTPS on the same host and to answer on HTTPS with a valid cert and `Strict-Transport-Security` with `max-age>=31536000; includeSubDomains; preload`. If the apex doesn't resolve or doesn't answer, the check fails with `domain.tls.cannot_connect` and the entry is dropped from the list.

The real domain appears **nowhere in the repo**, only in `.env`:

* **`SERVER_NAME` lists both names**, e.g. `SERVER_NAME="vault.example.com example.com"`. BunkerWeb turns each name into its own service, with its own server block and its own Let's Encrypt cert (two certs via DNS-01, each covering one name and renewing on its own schedule; the scheduler logs "2 service(s)"). Every setting is global, so both services get the same controls and every apex request goes through exactly the same pipeline as a vault request: HTTP→HTTPS redirect, country / UA / rDNS blacklists, DNSBL, CrowdSec bouncer, ModSecurity, rate limiting, and the headers from `headers-passthrough-apply.conf`.
* **Only the proxy backend differs.** `http/apex.conf` maps `$host` to a backend by shape, not by name: exactly one dot means the apex. Only names in `SERVER_NAME` reach these server blocks (`DISABLE_DEFAULT_SERVER`), so that can only be the apex; the vault must therefore stay on a subdomain. `apex-dispatch.conf`, included inside the proxy `location /`, then does `set $backend0 …` so `proxy_pass` goes to `127.0.0.1:18080` instead of Vaultwarden.
* **The backend** is a loopback-only `server` in the same file: `/` returns `{"status": "ok"}`, anything else a JSON 404, and any method but GET / HEAD a JSON 405 (since 2026-11-18: the shared server block has to allow PUT / PATCH / DELETE / OPTIONS for Vaultwarden, so before that a POST to the apex got 200). It has `access_log off` and `modsecurity off` because the front server already logged and inspected the request; otherwise every apex hit would also be logged as coming from `127.0.0.1`.
* **Why not a `rewrite` to a dedicated location** (the first attempt): `rewrite … last` marks the request *internal*, and BunkerWeb's `access_by_lua` skips internal requests entirely. On 2026-09-27 that let `http://` on the apex serve 200 instead of 301, and a blacklisted `python-requests` UA got 200 on the apex versus 403 on the vault. Swapping only the backend keeps it an ordinary proxied request.
* **Coupling to watch:** `$backend0` is the variable BunkerWeb's reverse-proxy template uses (`set $backend0 …; proxy_pass $backend0;`). If an upgrade renames it, the apex silently falls through to Vaultwarden; the first curl below catches that.
* Explicit locations that match before `location /` (`/robots.txt`, `/.well-known/security.txt`, `/__ipcheck`, BunkerWeb's ACME challenge path) are served on the apex too, which is harmless and keeps HTTP-01 working on the `public-http01` flavor. `/__ipcheck` and the `/security.txt` redirect answer GET / HEAD only (405 otherwise, checked in their Lua content handlers); the two file-served ones already get that from nginx's static handler.
* **DNS:** an `A` record for the apex points at the edge VPS (no `AAAA`, IPv4 only like the vault), grey cloud, same as the vault hostname. Nothing changes on the VPS or OPNsense: the stream proxy forwards 80/443 without reading SNI. On the `cf-tunnel` flavor the apex would also need its own Public Hostname in the tunnel config.

Verify after deploying (substitute your domain):

```bash
curl -sI https://example.com/ | grep -i strict-transport         # HSTS present
curl -s  https://example.com/                                     # {"status": "ok"}
curl -s -o /dev/null -w '%{http_code}\n' https://example.com/x   # 404
curl -s -o /dev/null -w '%{http_code}\n' http://example.com/     # 301 to https
curl -s -o /dev/null -w '%{http_code}\n' -A python-requests/2 https://example.com/   # 403 (blacklists apply)
curl -s 'https://hstspreload.org/api/v2/preloadable?domain=example.com'  # no errors
```

#### Phase gotcha: never serve a `location` with a bare `return`

nginx runs each request through ordered phases, and **`return` fires in the `REWRITE` phase**, which finalizes the request and skips everything after it:

```
POST_READ      <- realip (PROXY protocol -> $remote_addr)
SERVER_REWRITE
FIND_CONFIG
REWRITE        <- `return` finalizes HERE, all later phases skipped
POST_REWRITE
PREACCESS      <- limit_req (LIMIT_REQ_RATE)
ACCESS         <- access_by_lua: ALL of BunkerWeb's blocking
POST_ACCESS
PRECONTENT
CONTENT        <- alias / proxy_pass / content_by_lua_block serve HERE
LOG
```

So a location whose body is `return 200 '...'` or `return 301 /elsewhere` bypasses the country / user-agent / rDNS blacklists, the in-stack CrowdSec bouncer, ModSecurity/CRS, DNSBL, `ALLOWED_METHODS`, **and** `limit_req` — it answers 200 to clients every other route denies.

Found on 2026-08-09 while confirming a new `BLACKLIST_COUNTRY` entry: the same blocked client got 403 on `/robots.txt` and 200 on `/__ipcheck`. Both `/__ipcheck` and the `/security.txt` redirect now use `content_by_lua_block` (a **content**-phase handler) so they inherit every control. Routes served by `alias` or `proxy_pass` are content-phase already and were never affected.

The edge CrowdSec firewall bouncer on the VPS was never bypassed either way — it drops banned IPs in nftables before the packets reach nginx at all. The country blacklist has no such edge equivalent, which is why geo-blocked clients were the ones reaching `/__ipcheck`.

ModSecurity-specific custom configs (`modsec-crs/paranoia.conf`, `modsec-crs/exclusions-before-crs.conf`, `modsec/exclusions-after-crs.conf`) are documented in the dedicated [ModSecurity / OWASP CRS section](#-modsecurity--owasp-crs-blocking-tuned) below.

---

## 🧪 ModSecurity / OWASP CRS (blocking, tuned)

> **Current state: the WAF is actively blocking.** As of 2026-06-16 the engine is set to `MODSECURITY_SEC_RULE_ENGINE: On` in all three compose files, so a request that crosses the CRS blocking threshold is now rejected (403), not just logged. Every rule match is still written to `/srv/bw-logs/modsec_audit.log` for review.
>
> How it got here: the engine ran in `DetectionOnly` for nearly two months while the Vaultwarden API exclusions were tuned. `modsec_audit.log` only kept 7 days back then (14 today), and that window showed only external scanners crossing the CRS blocking verdict (rule 949110), no legitimate traffic. The Vaultwarden API exclusions (below) were verified active against real live traffic, a genuine `/api/ciphers` sync and an `/admin/config` save, both returned HTTP 200 and both stayed sub-threshold. Only then was the engine flipped from `DetectionOnly` to `On`.
>
> Rollback is trivial if a legitimate false positive ever surfaces: set `MODSECURITY_SEC_RULE_ENGINE` back to `DetectionOnly` in the compose file and recreate the container. ModSecurity now sits alongside CrowdSec (scenario-driven IP bans) and BunkerWeb's other plugins (country / UA / DNSBL / rate limit) as an active defence layer, not just a logging tripwire.

### Configuration files

Three custom configs in `bunkerweb/custom-configs/` carry the CRS tuning:

| File | Type / scope | Purpose |
|------|--------------|---------|
| `modsec-crs/paranoia.conf` | modsec-crs | Sets CRS's `tx.detection_paranoia_level` and `tx.blocking_paranoia_level`. Detection and blocking both at **PL2** since 2026-11-20 (see [Paranoia levels](#paranoia-levels-detection-pl2-blocking-pl2) for how the flip was gated and how to roll back). |
| `modsec-crs/exclusions-before-crs.conf` | modsec-crs (phase 1) | **Preferred location** for request-side exclusions (rule IDs <950). Also the limit on values per request and the four routes whose body isn't read, see [Size and number of values](#size-and-number-of-values). |
| `modsec/exclusions-after-crs.conf` | modsec (phase 3) | Response-side exclusions (rule IDs 95x / 98x). Files ship with commented templates for the common Vaultwarden false positives, uncomment them only after the matching rule actually fires in `modsec_audit.log`. |

### Tuning workflow

1. Exercise real traffic against the stack (login, vault edit, attachment upload, send create, admin panel browse, etc.).
2. Tail `/srv/bw-logs/modsec_audit.log` and look for entries logging rule matches against legitimate requests. Capture the rule ID.
3. Add (or uncomment) an exclusion in the matching phase file:
    * Request-side rule (rule ID <950) → `exclusions-before-crs.conf`
    * Response-side rule (rule ID 95x / 98x) → `exclusions-after-crs.conf`
4. Restart the proxy:
    ```bash
    podman-compose restart bunkerweb
    ```
5. Repeat the action that triggered the false positive. Confirm the rule no longer fires.
6. **Done (2026-06-16):** after nearly two months in `DetectionOnly` (with `modsec_audit.log`, 7 days at the time, consistently showing only external scanners crossing the blocking threshold) and the exclusions verified against live `/api/ciphers` + `/admin/config` traffic, `MODSECURITY_SEC_RULE_ENGINE` was flipped from `DetectionOnly` to `On` in all three compose files. Rollback to `DetectionOnly` + recreate stays available if a legit FP surfaces.

### Paranoia levels: detection PL2, blocking PL2

`paranoia.conf` sets `tx.detection_paranoia_level=2` and `tx.blocking_paranoia_level=2`: every PL1 and PL2 rule that fires counts toward the inbound score, and 5 blocks. Blocking was raised from PL1 on **2026-11-20**. PL3 is not planned.

**What PL2 blocking adds:** 90 rules on top of PL1's 214, concentrated in exactly the two categories that produce every false positive in this stack, SQLi (31 of the 90) and RCE (19). Those are the rules that trip on encrypted blobs, base64 `==` padding, JWTs and argon2id hashes, which is to say on ordinary Vaultwarden traffic. CPU was never the concern: detection already ran at PL2, and upstream CRS documents that raising detection costs the same as raising blocking.

**How it was held, then flipped.** From 2026-06 to 2026-11 blocking stayed at PL1 while detection ran at PL2, so PL2 rules logged without blocking and exclusions could be tuned without breaking clients. The flip was gated on a **PL2 dry run** instead of a blind try:

* It works because detection is already PL2: every request that *could* score at PL2 has a PL2 rule firing on it and is therefore in `modsec_audit.log` (requests that trip nothing aren't logged, and can't be blocked by the flip either). Re-scoring each logged request as if blocking were 2 (PL1 + PL2 rules, CRITICAL 5 / ERROR 4 / WARNING 3 / NOTICE 2) shows exactly what the flip would have blocked. An exclusion whose scope is too narrow shows up there (its rule still fired); a correct one doesn't.
* Run over 60 days of archived `modsec_audit.log` (a local archive, dropped 2026-12-25: Wazuh keeps every flagged request complete, field `raw`, for 180 days, so a next dry run can use that), restricted to the vault host and Vaultwarden paths: **27 requests would have been newly blocked, none would have reached CrowdSec's ban score of 10**. 25 were the Accept-Charset scanner (920451, blocking those is the point). 2 were real logins: `POST /identity/connect/token`, `grant_type=refresh_token`, 942120 on the `==` padding of an opaque refresh token and 942450 on `0xAf8` inside a JWT one. Both excluded first, value-gated (`100069`, now `100084`).
* Then flipped, and checked live: an Accept-Charset request to `/alive` gets 403 (PL2 now scores), a token-shaped `refresh_token` reaches Vaultwarden (400, invalid token), and one with a quote in it gets 403 and posts the 🛑 "blocked a Bitwarden client" Discord alert (rule 100305) with `942120 in ARGS:refresh_token`.

**Rolling back** is one line: `tx.blocking_paranoia_level=1` in `paranoia.conf`, then `podman-compose restart bunkerweb`. A real client blocked from now on posts the 🛑 alert (rule 100305, with the rule + variable to exclude); a blocked request without a Bitwarden header (admin panel) posts as an unnamed modsec event. Either way it pings.

### The value gate

Bitwarden encrypts everything before sending it (`2.<iv>|<ciphertext>|<mac>`, all base64), and random base64 now and then spells something a CRS rule looks for: `==`, `0xAf8`, `|fC`, or `Or 9` once CRS reads the `+` as a space. One hit is a 403. More than 15 rules can do it, about 1 save in 100 was blocked, and an app can log itself out over a 403. Excluding rule after rule never ends and leaves the WAF weaker each time.

So since 2026-12-31 the exclusion looks at the **values**, not at the rule (`100080`-`100082` in `exclusions-before-crs.conf`):

1. On `/api/` and `/identity/accounts/`, every value in the body and the query string is compared with a short list of harmless shapes: encrypted string, short word / UUID / number, password hash, public key, date, mail address, phone push token, JWT, and the entry format of newer accounts (V2): a JSON with exactly the fields `format_version`, `wrapped_cek` and `envelope`, only base64 in them.
2. All of them match: the SQLi, RCE, XSS and LFI rules are skipped for the values of this request.
3. A single one doesn't: the whole request is checked in full.

Apart from that fixed JSON, none of the shapes can hold a quote, space, bracket, `;`, `<`, `>` or `$`. Field names, headers, cookies and the path are always checked. **Don't add a shape that allows one of those characters,** and always use `\A` and `\z`: `^` and `$` also match at a line break inside the value.

Where the rest of the request is free text (login, live sync, new organization), the same idea works on single fields:

| ID | Field | Shape |
|---|---|---|
| `100083` | `twoFactorToken` at login | the JSON answer of a security key / passkey. Without it that login never works, and CrowdSec bans the user |
| `100095` | `deviceResponse` at login | the same JSON, for a login with only a passkey |
| `100084` | `refresh_token` at login | JWT, or an opaque string of 64+ characters |
| `100085` | `password` at login | the master password hash |
| `100086` | `access_token` on `/notifications/hub` | JWT |
| `100087`-`100089` | the keys and the collection name of a new organization | encrypted string |
| `100091` | `data` on the security key pages (`/webauthn-connector.html`, also `-fallback-` and `-mobile-`) | base64 |

Each needs exactly one argument with that name, otherwise a clean decoy could hide a dirty twin.

**Blocked on purpose:** attachment uploads (off in Vaultwarden too, `USER_ATTACHMENT_LIMIT: "0"`, so the apps say so before uploading; the stub for 920120 / 920121 is in the file), sign-ups (off too) and account names that look like an attack (`../home`, `R&D <team>`).

The exclusions this replaced (`100014`, `100031`, `100050`, `100051`, `100065`, `100068`, `100069`, `100070`) are still in the file, commented out in their own section.

### Size and number of values

CRS runs every rule on every single value, about 1 ms each, and the nginx worker is blocked meanwhile. Two limits follow from that:

* **At most 1,000 values per request** (`SecArgumentsLimit` + `100094`): more is refused with 400 (JSON) or 413. Without it, three requests of 117 KB, no login needed, took the vault offline for minutes. The biggest normal action, moving 500 entries, has about 520.
* **128 KB per request** is BunkerWeb's default (`MODSECURITY_REQ_BODY_NO_FILES_LIMIT`), about 100 entries. Importing, moving many entries and changing the encryption key send more, so `100093` switches the body check off for exactly those four routes (`/api/ciphers/import`, `import-organization`, `share` and `/api/accounts/key-management/rotate-user-account-keys`). All of them need a login. Without the body, CRS's phase 2 is skipped too, so this only applies when the address has no parameters except `organizationId`. Don't raise the limit instead, 2,000 entries would keep the WAF busy for over a minute.

### Known exclusions list

This section will grow as false positives are identified and exclusions land. Each entry should explain **what triggered it**, **what client behaviour the rule mistook for an attack**, and **the rule ID + phase**.

Every rule below is **actively excluded** today. Sorted by rule ID. All of them live in `exclusions-before-crs.conf` unless noted.

| Rule ID | Phase | Trigger | Reason kept |
|---------|-------|---------|-------------|
| 920230 | 2 (request args) | On `/icons/change-password-uri?uri=<url>`: a saved login URL that already contains a percent escape arrives double-encoded (`%253A`). | Target-scoped (`ARGS:uri`, ID 100058) rather than a whole-rule removal, so 920230 stays armed on every other argument. Checked by the 2026-11-20 PL2 dry run: no 920230 hit there would have blocked. (Its second scope, `POST /admin/config` (100056), is disabled since 2026-12-13, see below.) |
| 920230 | 2 (request args) | The security key pages (`/webauthn-connector.html` and its `-fallback-` / `-mobile-` versions) get their texts and return address encoded twice. | Target-scoped (`parent`, `btnText`, `btnAwaitingInteractionText`, `100090`). Static files, only the browser reads the values. |
| 930130 (+930140) | 1 (request URI) | `@pmFromFile restricted-files.data` is an unanchored substring match against `REQUEST_FILENAME` with no path-boundary awareness, and Vaultwarden's only icon route puts a saved login's **domain** straight into the URL path (`/icons/<host>/icon.png`). Real TLDs collide with the dot-directory entries (`.tools/`, `.wine/`, `.aws/`, `.azure/`, `.java/`), and the entries with no trailing slash collide *mid-label*, which is worse: `api.envoy.com` hits `.env`, `www.cvs.com` hits `.cvs`. | Verified 2026-07-22: a `.tools` icon lookup from a legitimate client returned **403**. PL1 + CRITICAL is +5 on its own and the threshold is 5, so this rule blocks single-handedly with nothing else contributing. Scoped to a fully-anchored icon-route regex whose first label can't start with a dot, so `/icons/.git/icon.png` and `/icons/.env/icon.png` still score; `/` and `%` are outside the character class, so traversal and double-encoded probes don't get the exclusion either. 930100 / 930110 (path traversal) untouched. 930140 is folded in because it's the same rule shape on the same variable against a newer, still-growing data file (`.crush` matches `www.crush.com`). |
| 931100 / 931130 | 2 (request args) | `/icons/change-password-uri?uri=<url>` takes a URL as a lookup **key**. 931130 (off-domain reference) and 931100 (RFI URL pattern) both fire because there's a URL in a param. | No remote inclusion happens: the endpoint has no route in Vaultwarden at all (it 404s), and `DISABLE_ICON_DOWNLOAD=true` kills the server-side fetcher regardless. Other 931xxx rules still apply on other paths. |
| 932200 | 2 (request args) | On `/icons/change-password-uri?uri=<url>`: OAuth login URLs with `scope=openid+profile`, CRS reads the `+` as a space. | Target-scoped (`ARGS:uri`, `100066`). |
| 934110 | 2 (request args) | Same place: a saved login for a local address (`http://localhost:8080`) looks like SSRF. | Target-scoped (`ARGS:uri`, `100067`). Nothing on the server ever fetches the URL. |
| the `attack-sqli` / `-rce` / `-xss` / `-lfi` rules | 2 (request body) | Encrypted text, tokens and hashes that happen to look like an attack. | The value gate and its single-field versions (`100080`-`100089`, `100091`, `100095`), see above. |
| 942430 | 2 (request args) | The whole URL in `/icons/change-password-uri?uri=<url>` has more special characters than the rule allows. | Target-scoped (`ARGS:uri`, `100092`). Only +3, so it takes a second rule to block. The tokens that used to trip it are covered by `100083`-`100086`. The PL3 / PL4 siblings 942431 / 942432 are pre-staged commented in the same file. |
| 953101 | 4 (response body) | Vaultwarden's English `/locales/<lang>/messages.json` legitimately contains the literal phrase "file size is" in i18n error messages, which 953101 looks for as a PHP error-string signature. | Verified from `modsec_audit.log` (4 hits / 4 days). Vaultwarden is Rust, not PHP, so the rule is structurally an FP for this app. Scoped to `/locales/`. Lives in **`exclusions-after-crs.conf`**. |
| 950100 | 3 (response status) | Counts every 5xx as a leak and cuts the connection, so the apps can't tell that Vaultwarden is down or has an error. | Removed everywhere (`SecRuleRemoveById`), the leak rules 951-955 stay on. Lives in **`exclusions-after-crs.conf`**. |

**Disabled since 2026-12-13, kept in the file:** the `/admin` exclusions 100052 (932240), 100055 (932200), 100056 (920230 on `/admin/config`) and 100053 (942131). They existed only because the admin panel was used through the public vhost; it's LAN-only on port 7002 now (plain nginx, no ModSecurity) and the public vhost 404s `/admin`, so they would only keep the WAF weaker on a dead path. They sit commented out in their own section of `exclusions-before-crs.conf`, above the community-reported stubs, with the steps to put `/admin` back on the public vhost.

Both exclusion files also carry a set of **commented pre-stage stubs** for false positives that are either community-reported but unobserved here, or that only start scoring at PL3/PL4. Uncomment when the matching rule ID actually shows up in `modsec_audit.log`, never preemptively.

### When the audit log is too noisy

If too many rules fire to triage one at a time, the right move is **not** to mass-disable rules, drop the detection paranoia level temporarily (`tx.detection_paranoia_level` from PL2 to PL1 in `paranoia.conf`), get blocking running clean at PL1 first, then raise detection back to PL2 and work through the next batch. Permanent disables go in the exclusion files with a comment explaining why.

---

## 🔐 Security Headers

The BunkerWeb proxy implements comprehensive HTTP security headers, achieving an **A+ rating** on [securityheaders.com](https://securityheaders.com).

### **Why two custom config files instead of just env vars in the compose**

BunkerWeb ships its own headers plugin configurable via env vars (`CUSTOM_HEADER`, `STRICT_TRANSPORT_SECURITY`, `CONTENT_SECURITY_POLICY`, etc.). It would be tempting to just set those in the compose `environment:` block and call it done. We **deliberately don't**, for three reasons:

1. **Plugin-layer drift between BunkerWeb versions.** The env-var → emitted-header pipeline is BW's own logic: which headers get set, how they merge with upstream values, what defaults apply when an env is absent, what priority a setting has when a path-specific rule conflicts with a global one. Those internals shift between BW releases, env names get renamed, defaults change, the order of precedence between BW's plugin and upstream-supplied headers gets reworked. For a stack chasing an A+ headers grade, **silently losing a header on a BW image bump because a plugin default flipped** is a real outage risk that's invisible until someone re-runs `securityheaders.com`.
   - We use nginx's `more_set_headers` directive (from the `headers-more` module bundled with BW's nginx) instead. That's a stable nginx primitive, its behavior depends on nginx, not on BW's plugin layer. BW can rev across major versions and our header emission stays bit-identical.
2. **Vaultwarden owns CSP and X-Frame-Options per-endpoint.** Vaultwarden sets a different `Content-Security-Policy` on `/2fa-connector.html` (the Duo iframe) than on the rest of the app, and emits its own `X-Frame-Options` accordingly. If BW's plugin overwrites those with a single global value from an env var, **Duo 2FA breaks**. The right fix is to capture Vaultwarden's per-endpoint values from the upstream response and re-emit them downstream, which is what the http-scope `map` does. This isn't easily expressible as a compose env var; it requires nginx config.
3. **Two files because they operate at two different nginx scopes.** nginx requires `map` directives to live in the `http` block (top-level config), while the actual `more_set_headers` emission has to live in a `server` (or `location`) block. Splitting them isn't an aesthetic choice, it's the language structure:
    - **`http/headers-upstream-passthrough.conf`** declares two http-scope variables: `$bw_csp_out` and `$bw_xfo_out`. Each is a `map` that captures the upstream response's `Content-Security-Policy` / `X-Frame-Options` if Vaultwarden set one, falling back to a safe default otherwise.
    - **`server-http/headers-passthrough-apply.conf`** is the server-scope file that actually calls `more_set_headers ...` for every header in the table below. It references `$bw_csp_out` / `$bw_xfo_out` for the two pass-through headers, and hardcodes literal values for the rest (HSTS, Referrer-Policy, Permissions-Policy, etc.).

### **What `REMOVE_HEADERS` env var stays for**

The `REMOVE_HEADERS: Server Via X-Powered-By X-AspNet-Version X-AspNetMvc-Version` line in compose is **not** an inconsistency with the above. It's a different mechanism, **suppression**, not injection. Stripping a header is a one-shot operation with no nuance about when/how/which value, so the version-drift concern doesn't apply. BW's plugin handles suppression cleanly across versions; reinventing that in nginx config would be busywork without a payoff.

### **The closed loop: smoke-test on every BW image bump**

The two custom configs are only useful if we actually catch the moment they stop matching reality. Every time the BW image is bumped (manually, or via the `docker-update.sh` cycle that pulls latest tags), run:

```bash
curl -sI https://vault.example.com/
```

and diff the response headers against the table below. Any unexpected drop, addition, or value change → investigate before considering the upgrade clean. This is the only thing standing between "we own header emission" and "we own header emission **on paper**."

### **Implemented Headers**

| Header | Value | Source | Purpose |
|--------|-------|--------|---------|
| **`Strict-Transport-Security`** | `max-age=31536000; includeSubDomains; preload` (HTTPS responses only) | BW custom config | Enforces HTTPS for 1 year, including all subdomains. Domain is [HSTS preloaded](https://hstspreload.org/) in browsers. Sent only over HTTPS via the `$bw_hsts` map on `$scheme` (browsers ignore it over HTTP, and hstspreload.org warns about it on the port-80 redirect). |
| **`Content-Security-Policy`** | Passes through Vaultwarden's per-endpoint CSP via the http-scope `$bw_csp_out` map | Vaultwarden upstream → BW passthrough | Vaultwarden sets a comprehensive CSP that varies per endpoint (e.g., the Duo iframe on `/2fa-connector.html` needs different rules). The map captures the upstream value and re-emits it. |
| **`X-Frame-Options`** | Passes through Vaultwarden's value via `$bw_xfo_out` map | Vaultwarden upstream → BW passthrough | Same passthrough mechanism as CSP. |
| **`X-Content-Type-Options`** | `nosniff` | BW custom config | Prevents MIME type sniffing. |
| **`Referrer-Policy`** | `same-origin` | BW custom config | Limits referrer info to same-origin requests. |
| **`Permissions-Policy`** | `accelerometer=(), ambient-light-sensor=(), autoplay=(), battery=(), camera=(), display-capture=(), document-domain=(), encrypted-media=(), execution-while-not-rendered=(), execution-while-out-of-viewport=(), fullscreen=(), geolocation=(), gyroscope=(), interest-cohort=(), magnetometer=(), microphone=(), midi=(), payment=(), picture-in-picture=(), screen-wake-lock=(), sync-xhr=(), usb=(), web-share=(), xr-spatial-tracking=()` | BW custom config | Disables 24 browser features unnecessary for a password manager. Notable: blocks FLoC tracking, sensor APIs, media capture, geolocation. Clipboard and WebAuthn remain enabled. |
| **`Cross-Origin-Opener-Policy`** | `same-origin` | BW custom config | Isolates the browsing context. Protects against Spectre-like attacks and cross-origin information leaks. |

Per-path overrides for `/robots.txt`, `/.well-known/security.txt`, and `/security.txt` (the latter redirects to the canonical path) are applied in `bunkerweb/custom-configs/server-http/security-txt-lang.conf`, which re-emits strict values inside `location` blocks. This hand-written config is deliberate, not a pending migration: BunkerWeb 1.6 ships `robotstxt` and `securitytxt` plugins that could generate both files from env vars (and `securitytxt` would auto-fill the RFC 9116 `Expires` field), but a plugin owns the entire response for its path, so the per-path security headers re-applied in those `location` blocks would be lost. Keeping per-path header control is why the manual config stays.

### **Removed Headers**

| Header | Removed by | Purpose |
|--------|------------|---------|
| **`Server`** | `REMOVE_HEADERS` env var | Removes server identification to prevent fingerprinting. |
| **`Via`** | `REMOVE_HEADERS` env var | Removes proxy hop information. |
| **`X-Powered-By`** / **`X-AspNet-Version`** / **`X-AspNetMvc-Version`** | `REMOVE_HEADERS` env var | Removes framework identification headers (defense-in-depth even if Vaultwarden never emits them). |

### **Why These Matter for Vaultwarden**

Password managers are high-value targets. These headers provide defense-in-depth:

- **HSTS + Preload**: Ensures connections are always encrypted, even before the first request
- **CSP + X-Frame-Options**: Prevents UI redressing attacks that could trick users into revealing passwords
- **Permissions-Policy**: Blocks unnecessary browser APIs that could be exploited (camera, microphone, sensors)
- **COOP + Referrer-Policy**: Prevents cross-origin data leaks, including sensitive vault URLs
- **Server/Via removal**: Reduces information disclosure for potential attackers
