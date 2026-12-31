#!/usr/bin/env python3
"""
custom-discord: Wazuh manager -> Discord webhook integrator.

Runs on wazuh-home (the manager). Wazuh's integrator daemon
(wazuh-integratord) invokes it per matching alert as:

    custom-discord  <alert_file>  <api_key>  <hook_url>  [options]

We only use sys.argv[1] (the alert JSON file). The webhook is NOT taken
from ossec.conf's <hook_url>; instead each source routes to its own
channel via the WEBHOOKS map below, because every source (modsec / dns /
squid / ...) posts to a different Discord chat. ossec.conf just decides
WHICH alerts reach this script (one <integration> block per source,
scoped by <group>/<level>/<rule_id>); this script decides the channel,
the final data-field filter, and the embed.

WIRED SOURCES (the main ones; main() has them all):
  - modsec : flattened ModSecurity events from the Vault VM sidecar
             (sidecar/vault/modsec-tail.py), tiered by manager-modsec-rules.xml.
             Posts only what needs a look, always with an @: a blocked
             REAL Bitwarden client (rule 100305, a likely false positive,
             muted per src+request for an hour), a flagged RESPONSE (rule
             100304), and any event known-attacks.json can't name
             (100301-100303, whatever the score, muted per rule set for
             6 h). A named attack posts nothing.
  - dns    : Pi-hole FTL events from the Vault VM (manager-rules.xml).
             Pings only on status=blocked-regex, a domain that isn't on the
             allowlist.
  - squid  : Squid access log on dmz-gw (Wazuh built-in squid
             decoder). Pings on action=TCP_DENIED, an egress-allowlist
             denial from the locked-down Vault VM.
  - unifi  : the UniFi controller's activity log (CEF syslog, rules by
             ph0tacular/unifi-wazuh, see unifi/README.md). Only the rules in
             UNIFI_ALERTS post (plus our 100950, device back online);
             @ on everything except a UniFi OS event. Our 100951 (an access
             point got new firmware) goes to the UniFi #maintenance instead,
             and 100962 is a wrong Wi-Fi password, 3 times in 10 min, from
             the access points' own log.

WEBHOOKS / SECRETS: the committed copy carries PLACEHOLDER URLs. The real
per-channel webhooks live in a side-file on the manager,
/var/ossec/integrations/discord-webhooks.json (JSON, mode 0640 root:wazuh,
not committed), whose keys override the placeholders at startup. So
re-installing this script never clobbers your URLs, and deliver() skips
any channel still on a placeholder (a half-configured manager just stays
quiet instead of erroring).

FUTURE SOURCES (not configured yet; add a WEBHOOKS key + an <integration>
block + un-comment the branch in main(), and verify the real alert shape
first, the way modsec was). Agent-down (504) and fail2ban are wired now.
CrowdSec is a bigger lift, it doesn't ship to Wazuh in this stack at all
(feeds the BunkerWeb plugin + VPS firewall bouncer), so that's a whole
separate pipeline, not just a formatter.

stdlib only (urllib, json, datetime, zoneinfo), no pip, no requests. One
optional Debian package, python3-maxminddb, for the local GeoIP lookup (see
geoip_local); without it the country comes from ip-api.com instead.
"""

import sys
import json
import time
import fcntl
import ipaddress
import re
import urllib.error
import urllib.request
from urllib.parse import quote
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

# Optional Discord mention prepended to every notification (a role or
# user id like "<@&123...>" / "<@123...>"). Empty = no ping. Set it in the
# side-file below ("mention" key), not here.
MENTION = ""

LOCAL_TZ = "Europe/Luxembourg"

# Per-channel webhooks. The committed copy holds PLACEHOLDERS; the real
# URLs live in a side-file on the manager so re-installing this script
# never clobbers them. Fill them once in
# /var/ossec/integrations/discord-webhooks.json (mode 0640 root:wazuh), a
# JSON object like {"modsec": "https://discord.com/api/webhooks/...", ...}.
# Any keys it contains override the placeholders below; that file is not
# in the repo. Add a key here when wiring a new source (plus an
# <integration> block + a branch in main()).
WEBHOOKS = {
    "modsec":      "https://discord.com/api/webhooks/REPLACE_WITH_MODSEC_WEBHOOK",
    "dns":         "https://discord.com/api/webhooks/REPLACE_WITH_DNS_WEBHOOK",
    "squid":       "https://discord.com/api/webhooks/REPLACE_WITH_SQUID_WEBHOOK",
    "fail2ban":    "https://discord.com/api/webhooks/REPLACE_WITH_FAIL2BAN_WEBHOOK",
    "maintenance": "https://discord.com/api/webhooks/REPLACE_WITH_MAINTENANCE_WEBHOOK",
    "firewall":    "https://discord.com/api/webhooks/REPLACE_WITH_FIREWALL_WEBHOOK",
    "conffile":    "https://discord.com/api/webhooks/REPLACE_WITH_CONFFILE_WEBHOOK",
    "agents":      "https://discord.com/api/webhooks/REPLACE_WITH_AGENTS_WEBHOOK",
    # Nightly report of the other hosts, one #maintenance per Discord
    # category (the plain "maintenance" key is the Vault VM's).
    "maintenance-pihole": "https://discord.com/api/webhooks/REPLACE_WITH_PIHOLE_MAINTENANCE_WEBHOOK",
    "maintenance-wazuh":  "https://discord.com/api/webhooks/REPLACE_WITH_WAZUH_MAINTENANCE_WEBHOOK",
    "maintenance-vps":    "https://discord.com/api/webhooks/REPLACE_WITH_VPS_MAINTENANCE_WEBHOOK",
    "maintenance-dmzgw":  "https://discord.com/api/webhooks/REPLACE_WITH_DMZGW_MAINTENANCE_WEBHOOK",
    "maintenance-nids":   "https://discord.com/api/webhooks/REPLACE_WITH_NIDS_MAINTENANCE_WEBHOOK",
    "maintenance-pve":    "https://discord.com/api/webhooks/REPLACE_WITH_PVE_MAINTENANCE_WEBHOOK",
    "maintenance-unifi":  "https://discord.com/api/webhooks/REPLACE_WITH_UNIFI_MAINTENANCE_WEBHOOK",
    "unifi":              "https://discord.com/api/webhooks/REPLACE_WITH_UNIFI_WEBHOOK",
    # pve-home's health check (disks, ZFS, temperatures, NIC, ECC, kernel)
    "pve-health":         "https://discord.com/api/webhooks/REPLACE_WITH_PVE_HEALTH_WEBHOOK",
    # OPNsense (opnsense/opnsense-monitor.py): nightly update check + health
    "maintenance-opnsense": "https://discord.com/api/webhooks/REPLACE_WITH_OPNSENSE_MAINTENANCE_WEBHOOK",
    "opnsense-health":    "https://discord.com/api/webhooks/REPLACE_WITH_OPNSENSE_HEALTH_WEBHOOK",
}
try:
    with open("/var/ossec/integrations/discord-webhooks.json") as _wf:
        WEBHOOKS.update(json.load(_wf))
except (FileNotFoundError, ValueError, OSError):
    pass    # no side-file (or unreadable) -> placeholders stay; deliver() skips them
# The side-file may also hold the mention, e.g. "mention": "<@123456789>",
# so it survives re-installing this script too.
MENTION = WEBHOOKS.pop("mention", MENTION)
# It may also map the hostnames BunkerWeb serves to a label for the modsec
# embed's Target field, kept there so the real domains stay out of the repo:
#   "modsec_targets": {"vault.example.com": "🔐 Vaultwarden",
#                      "example.com": "🌐 Apex site"}
# Every message's title links to its alert on the Wazuh dashboard, at the
# "dashboard_url" from the side-file (kept there so the address isn't in the
# repo); unset or still a placeholder = no links. Discord rejects a link
# whose host has no dot (https://wazuh-home -> HTTP 400, tested 2026-10-17),
# so it has to be an IP or a full name (wazuh-home.localdomain, or the
# Tailscale name to open the links from anywhere).
DASHBOARD_URL = str(WEBHOOKS.pop("dashboard_url", "")).rstrip("/")
ALERT_URL = ""      # set per alert in main(), added to the embed by deliver()
_targets = WEBHOOKS.pop("modsec_targets", {})
MODSEC_TARGETS = ({str(k).lower().rstrip("."): str(v) for k, v in _targets.items()}
                  if isinstance(_targets, dict) else {})


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def country_flag(code):
    if not code or len(code) != 2:
        return ""
    return "".join(chr(0x1F1E6 + ord(c) - ord("A")) for c in code.upper())


def format_timestamp(ts):
    try:
        dt = datetime.fromisoformat(ts.replace("+0000", "+00:00"))
        local = dt.astimezone(ZoneInfo(LOCAL_TZ))
        utc_str = dt.astimezone(ZoneInfo("UTC")).strftime("%Y-%m-%d %H:%M:%S UTC")
        local_str = local.strftime("%Y-%m-%d %H:%M:%S %Z")
        return f"{local_str} ({utc_str})"
    except Exception:
        return ts


def is_private_ip(ip):
    private_prefixes = (
        "10.", "172.16.", "172.17.", "172.18.", "172.19.", "172.20.",
        "172.21.", "172.22.", "172.23.", "172.24.", "172.25.", "172.26.",
        "172.27.", "172.28.", "172.29.", "172.30.", "172.31.", "192.168.",
        "127.", "::1", "fc", "fd", "fe80",
    )
    return ip.startswith(private_prefixes)


# MaxMind's GeoLite2-City as geoipupdate keeps it, the same data
# scripts/main.sh copies into the indexer for the dashboard's GeoLocation
# (the indexer's own copy sits in folders the wazuh user can't enter).
# Looking IPs up here keeps Discord and the dashboard in agreement, and
# keeps attacker IPs on the box.
GEOIP_DB = "/var/lib/GeoIP/GeoLite2-City.mmdb"


def geoip_local(ip):
    """
    Country/city from the local GeoLite2-City file, in ip-api's key names.
    Fields are empty when the IP isn't in the database (then it shows as
    Unknown, no outside lookup). Returns None only when the lookup can't run
    at all: python3-maxminddb missing, or the file unreadable by the wazuh
    user. resolve_geo then falls back to ip-api.com.
    """
    try:
        import maxminddb
        reader = maxminddb.open_database(GEOIP_DB)
    except Exception:
        return None
    try:
        rec = reader.get(ip) or {}
    except ValueError:      # not an IP address
        rec = {}
    finally:
        reader.close()
    country = rec.get("country") or {}
    city = rec.get("city") or {}
    region = (rec.get("subdivisions") or [{}])[0]
    return {
        "country":     country.get("names", {}).get("en", ""),
        "countryCode": country.get("iso_code", ""),
        "city":        city.get("names", {}).get("en", ""),
        "regionName":  region.get("names", {}).get("en", ""),
    }


def geoip_lookup(ip):
    """
    Fallback when geoip_local can't run: best-effort country/city from
    ip-api.com (free tier, HTTP only). Requires manager egress to
    ip-api.com:80. Fails soft to {} so the embed just omits geo if there's
    no egress or the lookup errors.
    """
    url = f"http://ip-api.com/json/{ip}?fields=country,countryCode,city,regionName"
    try:
        with urllib.request.urlopen(url, timeout=3) as r:
            if r.status == 200:
                return json.loads(r.read().decode("utf-8"))
    except Exception:
        pass
    return {}


def resolve_geo(src_ip, geo):
    """
    Build (country_display, location) from Wazuh's GeoLocation block if
    present (it never is for integrations: the indexer adds it after this
    script ran), else the local GeoLite2 file, else ip-api.com when the
    local lookup can't run, else a private/unknown label.
    """
    country = geo.get("country_name", "")
    country_code = geo.get("country_code2", "")
    city = geo.get("city_name", "")
    region = geo.get("region_name", "")

    if not country and src_ip not in ("N/A", "") and not is_private_ip(src_ip):
        fb = geoip_local(src_ip)
        if fb is None:
            fb = geoip_lookup(src_ip)
        country = fb.get("country", "")
        country_code = fb.get("countryCode", "")
        city = fb.get("city", "")
        region = fb.get("regionName", "")

    flag = country_flag(country_code)
    if flag and country and country_code:
        country_display = f"{flag} {country} ({country_code})"
    elif country:
        country_display = country
    elif is_private_ip(src_ip):
        country_display = "Private/Internal IP"
    else:
        country_display = "Unknown"

    if city and region:
        location = f"{city}, {region}"
    elif region:
        location = region
    elif city:
        location = city
    else:
        location = "N/A"

    return country_display, location


def modsec_target(hostname):
    """
    Which site a ModSecurity hit was aimed at, from the event's `hostname`
    (the host the client asked for, so attacker-controlled: shown in a
    code span, backticks stripped, capped at 100 chars). A name listed in
    MODSEC_TARGETS gets its label; a bare IP is called out as such; any
    other name is "Unknown host" once MODSEC_TARGETS is filled in, and
    shown as-is before that.
    """
    raw = str(hostname or "").strip()
    if not raw:
        return "⚠️ No hostname"
    host = raw.lower()
    if host.startswith("["):            # [v6] or [v6]:port
        host = host[1:].split("]", 1)[0]
    elif host.count(":") == 1:          # name:port or v4:port
        host = host.split(":", 1)[0]
    host = host.rstrip(".")
    shown = "`{}`".format(raw.replace("`", "")[:100])

    if host in MODSEC_TARGETS:
        return f"{MODSEC_TARGETS[host]} ({shown})"
    try:
        ipaddress.ip_address(host)
        return f"⚠️ Direct IP ({shown})"
    except ValueError:
        pass
    return f"⚠️ Unknown host ({shown})" if MODSEC_TARGETS else shown


# CRS "attack-*" tag suffixes (the sidecar's `attacks` field) in words.
# An unknown one is shown as-is.
CRS_ATTACK_NAMES = {
    "protocol":          "Protocol violation",
    "lfi":               "Path traversal / file access",
    "rfi":               "Remote file inclusion",
    "rce":               "Remote command execution",
    "injection-php":     "PHP injection",
    "injection-generic": "Code injection",
    "injection-java":    "Java injection",
    "xss":               "Cross-site scripting (XSS)",
    "sqli":              "SQL injection",
    "session-fixation":  "Session fixation",
    "disclosure":        "Information leak",
    "reputation-scanner":   "Known scanner",
    "reputation-scripting": "Scripting tool",
    "generic":           "Generic attack",
}


def _code(text, limit=64):
    """Client-controlled text as an inline code span: no backticks, capped."""
    return "`{}`".format(str(text).replace("`", "")[:limit])


# The sidecar's matches field holds one entry per rule, one per line:
# "<ruleId> <SEVERITY> PL<n> <rule message> :: <details.data>". Split only
# where the next entry starts, so a stray newline inside a payload (or a
# "\n" Wazuh left escaped) doesn't cut an entry in two.
_MATCHES_SPLIT_RE = re.compile(r"(?:\n|\\n)(?=\d{6} )")
_MATCH_LINE_RE = re.compile(r"^(\d{6}) \S+ PL\S* (.*?)(?: :: (.*))?$", re.S)
# details.data: "Matched Data: <text> found within <VAR>: <value>", <value>
# is the whole variable as sent, <text> the part the rule caught.
_MATCHED_RE = re.compile(r"^Matched Data: (.*?) found within ([A-Z_]+(?::[^:\s]{1,64})?): (.*)$", re.S)
_WHERE_RE = re.compile(r"found within ([A-Z_]+(?::[^:\s]{1,64})?):")
# CRS bookkeeping, not where the request put anything: MATCHED_VARS:ARGS
# repeats the ARGS, TX:* are CRS's own variables.
_NOT_A_PAYLOAD = ("MATCHED_VAR", "TX:")
FLAGGED_LINES = 4
SENT_CHARS = 150


def _payload_text(text, limit=SENT_CHARS):
    """Attacker bytes for a code block. ModSecurity's own escaping undone
    (\\" back to ", \\\\ back to \\), then no backticks (they'd close the
    block), no control characters, capped."""
    text = str(text).replace('\\"', '"').replace("\\\\", "\\")
    text = re.sub(r"[\x00-\x1f\x7f]", "·", text).replace("`", "'")
    return text if len(text) <= limit else text[:limit] + "…"


def _attack_types_field(data):
    attacks = [a for a in str(data.get("attacks") or "").split(",") if a]
    if not attacks:
        return []
    return [{"name": "Attack types", "inline": False,
             "value": " · ".join(CRS_ATTACK_NAMES.get(a, a) for a in attacks)[:1024]}]


def _payload_field(data):
    """
    What the attacker sent, in two parts:
      flagged  each fragment a rule caught, next to what that rule means
               ("__proto__ → JavaScript Prototype Pollution"), at most
               FLAGGED_LINES. The SQL-injection rules (942xxx) mostly react
               to quoting in JSON bodies, so when other families fired too
               they collapse to one "+ N SQL-injection heuristics" line.
      sent     the variable most rules matched in, with its content.
    Built from the sidecar's matches field (rule message + data per rule).
    ModSecurity's "found within VAR: value" can print a value from a chained
    rule next to the wrong variable name, so "sent" picks the variable by
    vote rather than trusting any single line. Falls back to the bare
    variable names for events from before the sidecar shipped matches.
    """
    rows, sql_rows, votes, values = [], [], {}, {}
    for entry in _MATCHES_SPLIT_RE.split(str(data.get("matches") or "")):
        line = _MATCH_LINE_RE.match(entry.strip())
        if not line:
            continue
        rule, msg, detail = line.groups()
        if rule.startswith(("949", "959", "980")):
            continue
        found = _MATCHED_RE.match((detail or "").strip())
        hit, var, value = found.groups() if found else ("", "", "")
        row = (_payload_text(hit.strip(), 40), msg.strip()[:70])
        (sql_rows if rule.startswith("942") else rows).append(row)
        if var and not var.startswith(_NOT_A_PAYLOAD):
            votes[var] = votes.get(var, 0) + 1
            values.setdefault(var, value)
    sql = 0
    if rows and sql_rows:
        sql, sql_rows = len(sql_rows), []
    rows = list(dict.fromkeys(r for r in rows + sql_rows if r[0] or r[1]))
    if rows:
        lines = ["flagged"]
        for hit, msg in rows[:FLAGGED_LINES]:
            lines.append(f"  {hit} → {msg}" if hit else f"  {msg}")
        if len(rows) > FLAGGED_LINES:
            lines.append(f"  + {len(rows) - FLAGGED_LINES} more")
        if sql:
            lines.append(f"  + {sql} SQL-injection heuristic{'s' if sql != 1 else ''}")
        if votes:
            var = max(votes, key=votes.get)      # first-seen wins a tie
            lines += ["sent", f"  {var[:40]}: {_payload_text(values[var])}"]
        return [{"name": "Payload", "inline": False,
                 "value": ("```\n" + "\n".join(lines) + "\n```")[:1024]}]
    where = [w for w in str(data.get("matched_in") or "").split(",")
             if w and not w.startswith(_NOT_A_PAYLOAD)]
    if where:
        return [{"name": "Where", "inline": False,
                 "value": ", ".join(_code(w) for w in where)[:1024]}]
    return []


def _fp_rules_field(data):
    """
    For a blocked real client (100305): which rule fired in which variable,
    no values. That's what an exclusion needs, and the values here are a
    real user's request, which doesn't go to Discord.
    """
    rows = []
    for entry in _MATCHES_SPLIT_RE.split(str(data.get("matches") or "")):
        rule = entry.strip().split(" ", 1)[0]
        if not rule.isdigit() or rule.startswith(("949", "959", "980")):
            continue
        where = _WHERE_RE.search(entry)
        rows.append(f"{rule} in {_code(where.group(1))}" if where else rule)
    rows = list(dict.fromkeys(rows))
    if not rows:
        rules = [r for r in str(data.get("rule_ids") or "").split(",") if r]
        where = [w for w in str(data.get("matched_in") or "").split(",") if w]
        if not rules:
            return []
        rows = [", ".join(dict.fromkeys(rules)) + (f" in {', '.join(_code(w) for w in where)}" if where else "")]
    value = "\n".join(rows[:5]) + (f"\n… +{len(rows) - 5} more" if len(rows) > 5 else "")
    return [{"name": "Rule", "value": value[:1024], "inline": False}]


def _known_line(data):
    """Second description line when known-attacks.json named the attack
    (only reaches Discord on a 100304 / 100305, where it's still news)."""
    name = re.sub(r"[`*_~|>\\]", "", str(data.get("known_attack") or ""))[:100]
    if not name:
        return ""
    cve = re.sub(r"[^A-Za-z0-9-]", "", str(data.get("known_cve") or ""))[:30]
    return f"\nKnown attack: {name}" + (f" ({cve})" if cve else "")


def _odd_line(data):
    """Second description line when modsec-tail found the request itself
    unusual (odd_request, e.g. thousands of ../ in a row)."""
    odd = re.sub(r"[`*_~|>\\]", "", str(data.get("odd_request") or ""))[:150]
    return f"\n⚠️ **Unusual request:** {odd}. Have a look at it, it's not one of the usual scans." if odd else ""


def _modsec_outcome(data):
    """
    The line under the title: who stopped the request. ModSecurity itself
    (`blocked` / `interrupted`), a BunkerWeb plugin that got there first
    (`denied_by`: dnsbl, crowdsec, country, ...), or nobody. Events from
    before the sidecar shipped blocked / interrupted read as before
    ("On" = blocked).
    """
    engine = str(data.get("engine") or "")
    plugin = str(data.get("denied_by") or "")
    if str(data.get("blocked")) == "yes" or str(data.get("interrupted")) == "yes":
        return "✅ Blocked by ModSecurity"
    if plugin:
        reason = re.sub(r"[`*_~|>\\]", "", str(data.get("deny_reason") or ""))[:150]
        return f"✅ Denied by {plugin}" + (f": {reason}" if reason else "")
    if engine == "DetectionOnly":
        return "⚠️ **NOT blocked** (DetectionOnly)"
    if engine in ("On", "Enabled"):
        if str(data.get("blocked")) == "no":
            if str(data.get("band") or "none") == "none":
                # under the anomaly threshold: CRS noted it, nothing to
                # block (missing User-Agent, odd header, ...)
                return f"ℹ️ Under the anomaly threshold, not blocked (HTTP {data.get('http_code', '?')})"
            return f"⚠️ **NOT blocked** (no verdict rule fired, HTTP {data.get('http_code', '?')})"
        return "✅ Blocked by ModSecurity"
    return f"Engine: {engine or 'unknown'}"


# ---------------------------------------------------------------------------
# Embed formatters (one per wired source)
# ---------------------------------------------------------------------------

# A client that trips a rule deterministically (an unlucky refresh token
# retried in the background, 2026-09) would otherwise ping on every retry,
# so rule 100305 posts once per src + request + rules per MODSEC_FP_MUTE_SECONDS.
# Same fail-open state file approach as the firewall mute.
MODSEC_FP_SEEN_FILE = "/var/ossec/logs/custom-discord-modsec-fp-seen.json"
MODSEC_FP_MUTE_SECONDS = 3600
_UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")

def _modsec_fp_key(data):
    """Same client IP, same request shape (item UUIDs collapsed), same rules."""
    path = _UUID_RE.sub("<uuid>", str(data.get("path", "")))
    return f"{data.get('srcip', '')}|{data.get('method', '')} {path}|{data.get('rule_ids', '')}"


# A new (unnamed) attack usually arrives as a campaign: many IPs, many
# paths, same payload. Keyed on the set of detection rules it trips, so the
# whole campaign is one ping until it's added to known-attacks.json.
MODSEC_NEW_SEEN_FILE = "/var/ossec/logs/custom-discord-modsec-new-seen.json"
MODSEC_NEW_MUTE_SECONDS = 6 * 3600

def _modsec_new_key(data):
    rules = sorted({r for r in str(data.get("rule_ids") or "").split(",")
                    if r and not r.startswith(("949", "959", "980"))})
    # an unusual request gets its own mute, a normal one with the same rules
    # must not hide it
    return "new|" + ",".join(rules) + ("|odd" if data.get("odd_request") else "")


def format_modsecurity(alert):
    """
    Discord embed from a flattened modsec event: rule 100303 (a band=high
    attack known-attacks.json can't name, i.e. a new one), rule 100304 (the
    response was flagged, outbound_score > 0), or rule 100305 (a real
    Bitwarden client got blocked, a likely false positive). Reads the clean
    fields the sidecar emits; no full_log scraping.
    """
    data = alert.get("data", {})
    geo = alert.get("GeoLocation", {})
    agent = alert.get("agent", {})

    src_ip = data.get("srcip", "N/A")
    method = data.get("method", "N/A")
    path = data.get("path", "N/A")
    score = data.get("anomaly_score", "N/A")
    outbound = str(data.get("outbound_score") or "0")
    response_flagged = outbound not in ("", "0")
    rule_ids = list(dict.fromkeys(r for r in str(data.get("rule_ids") or "").split(",") if r))
    unique_id = data.get("unique_id", "")
    http_code = data.get("http_code", "N/A")
    target = modsec_target(data.get("hostname"))
    agent_name = agent.get("name", "N/A")
    timestamp = alert.get("timestamp", "N/A")
    client = " ".join(str(data.get(k)) for k in ("client_name", "client_version") if data.get(k))
    real_client = str((alert.get("rule") or {}).get("id")) == "100305"

    country_display, location = resolve_geo(src_ip, geo)

    footer = [format_timestamp(timestamp)]
    if unique_id:
        footer.append(f"Audit {unique_id}")
    if rule_ids:
        footer.append(f"{len(rule_ids)} CRS rule{'s' if len(rule_ids) != 1 else ''}")

    if real_client:
        # Rule 100305: an official Bitwarden client got a 403/400 from modsec.
        # Someone's save / sync / login just failed; find the rule and the
        # variable (the Rule field), then grep the Audit ID on the Vault VM.
        title, color = "🛑 ModSecurity , blocked a Bitwarden client (likely false positive)", 10181046  # purple
    elif response_flagged:
        # Rule 100304: what the server SENT BACK looked like a leak, and the
        # response was blocked. Either a real leak or a false positive
        # breaking a real client.
        title, color = "🔥 ModSecurity , suspicious response (blocked)", 15105570  # orange
    else:
        # Rules 100301-100303 only post for an attack known-attacks.json
        # doesn't name (main()), so this is always something new. Once
        # it's added there, the same attack stops posting.
        title, color = "🆕 ModSecurity , new attack (not in known-attacks.json)", 15158332  # red
    extra = [{"name": "Outbound score", "value": outbound, "inline": True}] if response_flagged else []
    if client:
        extra.append({"name": "Client", "value": _code(client), "inline": True})
    if real_client and data.get("user_agent"):
        extra.append({"name": "User-Agent", "value": _code(data.get("user_agent"), 160), "inline": False})

    # Below the request: what they tried, in words, and what they sent. For
    # a real client the "what they sent" is a user's own request, so it's
    # the rule + variable only (enough to write the exclusion). Audit ID and
    # the rule count sit in the footer; the full rule list is one click away
    # (the title links to the alert).
    detail = _attack_types_field(data) + (_fp_rules_field(data) if real_client else _payload_field(data))

    return {
        "title": title,
        "color": color,
        "description": _modsec_outcome(data) + _odd_line(data) + _known_line(data),
        "fields": extra + [
            {"name": "Agent",         "value": agent_name,           "inline": True},
            {"name": "Source IP",     "value": src_ip,               "inline": True},
            {"name": "Country",       "value": country_display,      "inline": True},
            {"name": "Location",      "value": location,             "inline": True},
            {"name": "HTTP code",     "value": str(http_code),       "inline": True},
            {"name": "Anomaly score", "value": str(score),           "inline": True},
            {"name": "Target",        "value": target,               "inline": False},
            {"name": "Request",       "value": f"`{method} {path}`", "inline": False},
        ] + detail,
        "footer": {"text": " · ".join(footer)},
    }


def format_dns(alert):
    """
    Discord embed from a Pi-hole FTL event (rules 100252 / 100253). The
    client is always the Vault VM (internal), so no GeoIP, the signal is
    WHICH domain the locked-down VM tried to resolve and why it was denied.
    """
    data = alert.get("data", {})
    agent = alert.get("agent", {})
    timestamp = alert.get("timestamp", "N/A")

    return {
        "title": "🛑 Vault VM DNS blocked",
        "color": 15844367,  # amber
        "fields": [
            {"name": "Query",  "value": f"`{data.get('query', 'N/A')}`", "inline": False},
            {"name": "Type",   "value": str(data.get("qtype", "N/A")),   "inline": True},
            {"name": "Status", "value": str(data.get("status", "N/A")),  "inline": True},
            {"name": "Client", "value": data.get("srcip", "N/A"),        "inline": True},
            {"name": "Agent",  "value": agent.get("name", "N/A"),        "inline": True},
        ],
        "footer": {"text": format_timestamp(timestamp)},
    }


def format_squid(alert):
    """
    Discord embed from a Squid access-log event (Wazuh built-in squid
    decoder), action=TCP_DENIED, the Vault VM hit an egress-allowlist
    denial. Field names (data.url / data.action / data.id / data.srcip)
    are Wazuh's standard squid-decoder output; VERIFY against a real
    TCP_DENIED alert and adjust if your decoder names them differently.
    """
    data = alert.get("data", {})
    agent = alert.get("agent", {})
    timestamp = alert.get("timestamp", "N/A")

    return {
        "title": "🧱 Squid egress denied",
        "color": 15844367,  # amber
        "fields": [
            {"name": "URL",       "value": f"`{data.get('url', 'N/A')}`", "inline": False},
            {"name": "Action",    "value": str(data.get("action", "N/A")), "inline": True},
            {"name": "HTTP code", "value": str(data.get("id", "N/A")),     "inline": True},
            {"name": "Client",    "value": data.get("srcip", "N/A"),       "inline": True},
            {"name": "Agent",     "value": agent.get("name", "N/A"),       "inline": True},
        ],
        "footer": {"text": format_timestamp(timestamp)},
    }


# --- maintenance: the nightly run summary (rules 100501 / 100502) -----------

def _maint_cap_list(csv, limit=20):
    """Comma-joined names -> readable, capped list (Discord field max 1024c)."""
    if not csv:
        return "none"
    items = csv.split(",")
    if len(items) <= limit:
        return ", ".join(items)
    return ", ".join(items[:limit]) + f"  … (+{len(items) - limit} more)"

def _maint_pending(data, max_fields=3):
    """'APT updates waiting' values (mode=check): one line per package with
    the installed -> new version (apt_pending_detail, ';'-separated), the
    name in bold. Discord caps a field at 1024 characters, so the lines are
    split over up to max_fields fields; anything past that is counted (the
    full list is in the host's log). Returns the list of field values.
    Falls back to the plain name list from older runs."""
    detail = data.get("apt_pending_detail", "")
    if not detail:
        return [_maint_cap_list(data.get("apt_pending", ""))]
    entries = [e.strip() for e in detail.split(";") if e.strip()]
    chunks = []
    current = []
    used = 0
    for i, entry in enumerate(entries):
        name, _, versions = entry.partition(" ")
        line = f"**{name}** {versions}" if versions else f"**{name}**"
        # 1. Field full: start the next one. The last field keeps room for
        #    the "… (+N more)" line.
        limit = 920 if len(chunks) == max_fields - 1 else 980
        if used + len(line) + 1 > limit:
            chunks.append(current)
            current = []
            used = 0
        # 2. No field left: count the rest instead.
        if len(chunks) == max_fields:
            chunks[-1].append(f"… (+{len(entries) - i} more, full list in the host's log)")
            current = []
            break
        current.append(line)
        used += len(line) + 1
    if current:
        chunks.append(current)
    return ["\n".join(c) for c in chunks]

# Release notes per compose service, linked when its image was updated.
RELEASE_NOTES = {
    "vaultwarden":     "https://github.com/dani-garcia/vaultwarden/releases",
    "bunkerweb":       "https://github.com/bunkerity/bunkerweb/releases",
    "crowdsec":        "https://github.com/crowdsecurity/crowdsec/releases",
    "cloudflared":     "https://github.com/cloudflare/cloudflared/releases",
    "crowdsec-web-ui": "https://github.com/TheDuffman85/crowdsec-web-ui/releases",
    # Pi-hole VM (compose service names, as its main.sh reports them).
    # docker-pi-hole, not pi-hole/pi-hole: the pihole/pihole image follows
    # docker-pi-hole's releases, each listing its Core / FTL / Web versions.
    "pihole":          "https://github.com/pi-hole/docker-pi-hole/releases",
    "dnsproxy":        "https://github.com/AdguardTeam/dnsproxy/releases",
}

# Release page of the exact new version, linked from the "Tool update
# available" field like the image release notes above: the Vault VM's pinned
# tools, and the held Wazuh packages of every host.
WAZUH_RELEASE = "https://github.com/wazuh/wazuh/releases/tag/v{v}"
TOOL_RELEASES = {
    "age":             "https://github.com/FiloSottile/age/releases/tag/{v}",
    "minisign":        "https://github.com/jedisct1/minisign/releases/tag/{v}",
    "wazuh-agent":     WAZUH_RELEASE,
    "wazuh-manager":   WAZUH_RELEASE,
    "wazuh-indexer":   WAZUH_RELEASE,
    "wazuh-dashboard": WAZUH_RELEASE,
}

def _tool_update_line(tool, version):
    """One 'Tool update available' line: 'tool → version (release notes)',
    without the link for a package that isn't in TOOL_RELEASES. Only
    characters a tag can hold go into the link; Wazuh's version is the apt
    one (4.14.12-1), its tag has no -1."""
    line = f"{tool} → {version}"
    if tool == "wazuh-agent":
        line += " (manager first, then all agents)"
    tag = re.sub(r"[^A-Za-z0-9._-]", "", version)
    if tool.startswith("wazuh-"):
        tag = tag.split("-", 1)[0]
    if tag and tool in TOOL_RELEASES:
        line += f" ([release notes]({TOOL_RELEASES[tool].format(v=tag)}))"
    return line

# Ubiquiti's release notes, one short address per product and version.
UNIFI_RELEASE = "https://community.ui.com/releases/r/{product}/{v}"

def _unifi_update(product, change):
    """'old → new' of a UniFi update plus a link to the new version's release
    notes. product: uosserver (UniFi OS Server), network (UniFi Network) or
    uap (access points). No link if the new version isn't a plain number."""
    new = re.match(r"\d+(?:\.\d+)+", change.rsplit("→", 1)[-1].strip())
    if not new:
        return change
    return f"{change} ([release notes]({UNIFI_RELEASE.format(product=product, v=new.group())}))"

def _maint_images(data):
    """'Docker images updated' value: one line per image with old -> new
    version (images_detail, ';'-separated) and a release-notes link; falls
    back to the plain name list from older runs."""
    detail = data.get("images_detail", "")
    names = data.get("images_updated", "")
    if not detail and not names:
        return "none"
    lines = []
    # No versions (the Pi-hole VM, older Vault runs): one line per name.
    for entry in (detail.split(";") if detail else names.split(",")):
        service = entry.split(":", 1)[0].strip()
        link = RELEASE_NOTES.get(service)
        lines.append(f"{entry.strip()} ([release notes]({link}))" if link else entry.strip())
    return "\n".join(lines)[:1024]

def images_were_updated(alert):
    return bool(alert.get("data", {}).get("images_updated"))

def format_maintenance(alert):
    """
    Discord embed from the nightly `run` summary event. main.sh rolls the
    per-phase status lines into one event with these data.* fields. Color +
    icon track the overall status; the @ is decided by the caller (on
    degraded/fail, or when a container image was updated), not here.
    """
    data = alert.get("data", {})
    ts = alert.get("timestamp", "N/A")
    status = data.get("status", "unknown")
    images_updated = images_were_updated(alert)

    color = {"ok": 3066993, "degraded": 15844367, "fail": 15158332}.get(status, 10070709)
    icon = {"ok": "🟢", "degraded": "🟠", "fail": "🔴"}.get(status, "⚪")
    if status == "ok" and images_updated:
        color, icon = 3447003, "🔵"    # clean run, but new images go live at this reboot

    backup = data.get("backup_status", "N/A")
    size = data.get("backup_size", "")
    backup_val = f"{backup} ({size})" if size else backup
    images = data.get("images_updated", "")

    fields = [
        {"name": "Backup", "value": backup_val, "inline": True},
        {"name": "Reboot", "value": data.get("reboot_status") or "scheduled", "inline": True},
    ]

    # What failed and why, right under the headline: main.sh carries the
    # failed phase, its exit-code reason and the error lines from that
    # phase's log (joined with " | ", one per line here).
    failed = data.get("failed_phase", "")
    if failed:
        reason = data.get("fail_reason", "") or "no reason recorded"
        detail = data.get("fail_detail", "")
        value = reason
        if detail:
            lines = "\n".join(p.strip() for p in detail.split(" | ") if p.strip())
            value += "\n```\n" + lines.replace("```", "'''")[:850] + "\n```"
        fields.append({"name": f"❌ Failed: {failed.replace(',', ', ')}", "value": value[:1024], "inline": False})

    fields.append({"name": "Docker images updated", "value": _maint_images(data), "inline": False})
    if images:
        fields.append({
            "name": "🐳 New images start at this reboot",
            "value": "Check the vault loads and logins/sync work once the VM is back.",
            "inline": False,
        })

    pulls = data.get("pull_failures", "")
    if pulls:
        fields.append({"name": "⚠️ Docker pull FAILED", "value": pulls.replace(",", ", "), "inline": False})

    fields.append({
        "name": f"APT upgraded ({data.get('apt_count', '0')})",
        "value": _maint_cap_list(data.get("apt_upgraded", "")),
        "inline": False,
    })

    # packages apt-listbugs holds back over an open critical/grave Debian
    # bug; its daily cron job releases them once the bug is fixed
    pins = data.get("listbugs_pins", "")
    if pins:
        fields.append({"name": "📌 Held back by apt-listbugs (open critical bug)",
                       "value": pins[:1024], "inline": False})

    # pinned / held software: only shown when a bump is available. age and
    # minisign are pinned binaries; wazuh-agent is apt-held on every VM and
    # upgraded by hand (manager first, then the agents).
    upd = []
    if data.get("age_update"):
        upd.append(_tool_update_line("age", data["age_update"]))
    if data.get("minisign_update"):
        upd.append(_tool_update_line("minisign", data["minisign_update"]))
    if data.get("wazuh_agent_update"):
        upd.append(_tool_update_line("wazuh-agent", data["wazuh_agent_update"]))
    if upd:
        fields.append({"name": "🔧 Tool update available", "value": "\n".join(upd)[:1024], "inline": False})

    title = f"{icon} Vault maintenance: {status.upper()}"
    if images_updated:
        title += " · images updated"
    return {
        "title": title,
        "color": color,
        "fields": fields,
        "footer": {"text": format_timestamp(ts)},
    }


# --- host maintenance: Pi-hole VM / wazuh-home / VPS / dmz-gw / nids-home / Proxmox /
#     UniFi controller (rules 100511/100512) ----------------------------------

MAINT_HOST_TITLES = {"pihole": "Pi-hole VM", "wazuh": "wazuh-home", "vps": "Edge VPS", "dmzgw": "dmz-gw",
                     "nids": "nids-home (Suricata)", "pve": "Proxmox host", "unifi": "UniFi controller",
                     "opnsense": "OPNsense"}

def format_host_maintenance(alert):
    """
    Embed for the one-line nightly status a host's main.sh writes
    (event_type=host_maint). Same colours as the Vault VM's report; the @
    is decided by the caller (degraded/fail, updated container images, an
    nginx update on the VPS, a Squid update on dmz-gw, or an automatic
    UniFi OS Server / UniFi Network update on the UniFi controller).
    mode=check (the Proxmox host) only lists what is waiting: it never
    upgrades, so the APT field says "waiting" and reads apt_pending_detail
    (name installed -> new), or apt_pending from older runs.
    """
    data = alert.get("data", {})
    role = data.get("role", "")
    status = data.get("status", "unknown")
    images = data.get("images_updated", "")
    nginx = data.get("nginx_updated", "")
    squid = data.get("squid_updated", "")
    unifi_upd = data.get("uos_updated", "") or data.get("network_updated", "")

    color = {"ok": 3066993, "degraded": 15844367, "fail": 15158332}.get(status, 10070709)
    icon = {"ok": "🟢", "degraded": "🟠", "fail": "🔴"}.get(status, "⚪")
    if status == "ok" and (images or nginx or squid or unifi_upd):
        color, icon = 3447003, "🔵"    # clean run, new images / nginx / Squid / UniFi went live
    if status == "ok" and role == "opnsense" and data.get("apt_count", "0") != "0":
        color, icon = 3447003, "🔵"    # OPNsense: an update is waiting for you

    fields = [
        {"name": "Host", "value": data.get("host") or "N/A", "inline": True},
        {"name": "Reboot", "value": data.get("reboot") or "N/A", "inline": True},
    ]
    if role in ("pihole", "dmzgw"):
        fields.append({"name": "Containers", "value": data.get("containers") or "N/A", "inline": True})
        if data.get("gravity"):
            fields.append({"name": "Gravity", "value": data["gravity"], "inline": True})
        fields.append({"name": "Podman images updated" if role == "dmzgw" else "Docker images updated",
                       "value": _maint_images(data), "inline": False})
    if role == "unifi":
        # main.sh only updates Debian; UniFi OS Server and UniFi Network
        # update themselves from the UniFi UI, so the report shows their
        # versions and an "old -> new" line the night after one changed.
        fields.append({"name": "Controller", "value": data.get("unifi") or "N/A", "inline": False})
        fields.append({"name": "UniFi OS Server", "value": data.get("uos_version") or "N/A", "inline": True})
        fields.append({"name": "UniFi Network", "value": data.get("network_version") or "N/A", "inline": True})
        if data.get("backup"):
            # The System Backup, pulled by TrueNAS; a failed or missing one
            # makes the run degraded (so the report pings)
            fields.append({"name": "Backups", "value": data["backup"][:1024], "inline": False})
        if data.get("uos_updated"):
            fields.append({"name": "📡 UniFi OS Server updated", "value": _unifi_update("uosserver", data["uos_updated"]), "inline": False})
        if data.get("network_updated"):
            fields.append({"name": "📡 UniFi Network updated", "value": _unifi_update("network", data["network_updated"]), "inline": False})
    if role == "opnsense":
        # opnsense-monitor.py report: only checks (configctl firmware probe),
        # you update by hand in the GUI. A major release (e.g. 27.1) is its
        # own upgrade under System > Firmware > Status.
        fields.append({"name": "Version", "value": data.get("opn_version") or "N/A", "inline": True})
        if data.get("opn_latest"):
            fields.append({"name": "Latest", "value": data["opn_latest"], "inline": True})
        if data.get("opn_major"):
            fields.append({"name": "🆕 Major release", "value": data["opn_major"][:1024], "inline": False})
        if data.get("opn_sets"):
            fields.append({"name": "Base / kernel sets", "value": data["opn_sets"][:1024], "inline": False})
    if nginx:
        fields.append({"name": "🌐 nginx updated", "value": nginx, "inline": False})
    if squid:
        fields.append({"name": "🦑 Squid updated", "value": squid, "inline": False})
    if data.get("geoip"):
        fields.append({"name": "GeoIP database", "value": data["geoip"], "inline": True})
    if data.get("eeprom"):
        fields.append({"name": "Pi EEPROM", "value": data["eeprom"], "inline": True})
    if data.get("logs"):
        # Only set when the logs didn't simply go to the TrueNAS share:
        # kept locally tonight, or moved there from an earlier night.
        fields.append({"name": "Logs", "value": data["logs"], "inline": False})

    errors = data.get("errors", "")
    if errors:
        fields.append({"name": "⚠️ Problems",
                       "value": "\n".join(f"• {e}" for e in errors.split(";") if e)[:1024],
                       "inline": False})
    # The real error lines from the host's logs (main.sh's fail_detail,
    # " | "-joined), one per line, like the Vault VM's report.
    detail = data.get("fail_detail", "")
    if detail:
        lines = "\n".join(p.strip() for p in detail.split(" | ") if p.strip())
        fields.append({"name": "🔎 Details from the log",
                       "value": ("```\n" + lines.replace("```", "'''")[:950] + "\n```"),
                       "inline": False})

    if "apt_count" in data:
        if data.get("mode") == "check":
            for n, value in enumerate(_maint_pending(data)):
                what = "Updates" if role == "opnsense" else "APT updates"
                title = f"{what} waiting ({data.get('apt_count', '0')})" if n == 0 else f"{what} waiting (continued)"
                fields.append({"name": title, "value": value, "inline": False})
        else:
            fields.append({"name": f"APT upgraded ({data.get('apt_count', '0')})",
                           "value": _maint_cap_list(data.get("apt_upgraded", "")), "inline": False})

    # Held packages with a newer version, "name → version" each, in the same
    # look as the Vault VM's report
    held = [h.split(" → ", 1) for h in data.get("held_updates", "").split(",") if " → " in h]
    if held:
        upd = [_tool_update_line(name.strip(), version.strip()) for name, version in held]
        if role == "wazuh":
            upd.append("How to: wazuh/UPGRADE.md")
        fields.append({"name": "🔧 Tool update available", "value": "\n".join(upd)[:1024], "inline": False})

    # packages apt-listbugs holds back over an open critical/grave Debian
    # bug (every host but pve); its daily timer releases them once the bug
    # is fixed
    pins = data.get("listbugs_pins", "")
    if pins:
        fields.append({"name": "📌 Held back by apt-listbugs (open critical bug)",
                       "value": pins[:1024], "inline": False})

    kind = "update check" if data.get("mode") == "check" else "maintenance"
    title = f"{icon} {MAINT_HOST_TITLES.get(role, role or 'Host')} {kind}: {status.upper()}"
    if images:
        title += " · images updated"
    if nginx:
        title += " · nginx updated"
    if squid:
        title += " · Squid updated"
    if unifi_upd:
        title += " · UniFi updated"
    if role == "opnsense" and data.get("apt_count", "0") != "0":
        title += f" · {data['apt_count']} update(s) waiting"
    if data.get("opn_major"):
        title += " · new major release"
    return {
        "title": title,
        "color": color,
        "fields": fields,
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }


# --- conffile: an upgrade kept a locally edited config file (rule 100601) ---

def format_conffile(alert):
    """
    Embed for dpkg's 'conffile <file> keep' decision: the nightly upgrade
    (force-confold) kept our edited file and saved the package's new
    version next to it as <file>.dpkg-dist. Nothing is broken; it's a
    nudge to look at what the new default changed.
    """
    data = alert.get("data", {})
    path = data.get("dpkg_conffile", "N/A")
    host = alert.get("agent", {}).get("name", "N/A")
    return {
        "title": "📝 Upgrade kept a local config file",
        "color": 3447003,
        "fields": [
            {"name": "Host", "value": host, "inline": True},
            {"name": "File", "value": f"`{path}`", "inline": True},
            {"name": "New default saved as", "value": f"`{path}.dpkg-dist`", "inline": False},
            {"name": "What to do",
             "value": f"Compare: `sudo diff {path} {path}.dpkg-dist`. Merge anything you "
                      "want into your file, then delete the `.dpkg-dist`.",
             "inline": False},
        ],
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }


# --- firewall: OPNsense blocked traffic to/from the Vault VM (100700/100701)

# One blocked TCP connect logs several lines (SYN retries) and a scan logs
# hundreds, so each src -> dst:port/proto posts once per FW_MUTE_SECONDS.
# The state file sits in a dir wazuh-integratord can write; any error with
# it fails open (the message is posted, just not deduplicated).
FW_SEEN_FILE = "/var/ossec/logs/custom-discord-fw-seen.json"
FW_MUTE_SECONDS = 180

def _fw_key(data):
    return (f"{data.get('srcip', '')}>{data.get('dstip', '')}:"
            f"{data.get('dstport', '')}/{data.get('protocol', '')}")

def _first_in_window(key, seen_file, mute_seconds):
    """True if `key` wasn't posted in the last mute_seconds; records it in
    seen_file. Shared by the firewall and modsec-FP mutes."""
    now = time.time()
    try:
        with open(seen_file, "a+") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            f.seek(0)
            try:
                seen = json.load(f)
            except ValueError:
                seen = {}
            if not isinstance(seen, dict):
                seen = {}
            seen = {k: t for k, t in seen.items() if now - t < mute_seconds}
            if key in seen:
                return False
            seen[key] = now
            f.seek(0)
            f.truncate()
            json.dump(seen, f)
        return True
    except OSError:
        return True

def _fw_is_noise(ip):
    """Broadcast / multicast destinations (DHCP, mDNS, SSDP, ...): the
    default block rule logs them, but they're not a connection attempt."""
    try:
        a = ipaddress.ip_address(ip)
    except ValueError:
        return False
    return a.is_multicast or (a.version == 4 and str(a).endswith(".255"))

def _fw_is_out_of_state(full_log):
    """A TCP block that isn't a new connection (no SYN, or SYN+ACK): the
    tail of a connection the firewall already forgot, e.g. FIN/RST/ACK
    packets when containers are killed mid-connection. The default deny
    logs those, but nothing was actually refused. IPv4 filterlog CSV:
    field 9 = IP version, 17 = protocol, 24 = TCP flags."""
    try:
        f = full_log.split("]: ", 1)[1].split(",")
        if f[8] != "4" or f[16] != "tcp":
            return False
        flags = f[23]
    except (IndexError, AttributeError):
        return False
    return "S" not in flags or "A" in flags

def _filterlog_iface_dir(full_log):
    """Interface + direction from filterlog's CSV (fields 5 and 8), which
    the built-in pf decoder doesn't extract."""
    try:
        f = full_log.split("]: ", 1)[1].split(",")
        return f[4], f[7]
    except (IndexError, AttributeError):
        return "N/A", "N/A"

def format_firewall(alert):
    """
    Embed for an OPNsense block involving the Vault VM. 100700 = the VM
    tried to reach something its DMZ rules don't allow (e.g. the internet
    directly instead of through Squid); 100701 = something tried to reach
    the VM on a port nothing passes.
    """
    data = alert.get("data", {})
    rule_id = alert.get("rule", {}).get("id", "")
    src = data.get("srcip", "N/A")
    dst = data.get("dstip", "N/A")
    proto = data.get("protocol", "N/A")
    iface, direction = _filterlog_iface_dir(alert.get("full_log", ""))

    outbound = rule_id == "100700"
    remote = dst if outbound else src
    country, _ = resolve_geo(remote, {})
    title = ("🧱 Firewall blocked the Vault VM" if outbound
             else "🛡️ Firewall blocked traffic to the Vault VM")

    return {
        "title": title,
        "color": 15844367,  # amber
        "fields": [
            {"name": "From", "value": f"`{src}:{data.get('srcport', '?')}`", "inline": True},
            {"name": "To", "value": f"`{dst}:{data.get('dstport', '?')}`", "inline": True},
            {"name": "Protocol", "value": proto, "inline": True},
            {"name": "Remote side", "value": country, "inline": True},
            {"name": "Interface", "value": f"{iface} ({direction})", "inline": True},
            {"name": "Repeats", "value": f"same connection muted for {FW_MUTE_SECONDS // 60} min",
             "inline": True},
        ],
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }


# --- unifi: the UniFi controller's activity log -------------------------
#
# Rule IDs are ph0tacular/unifi-wazuh's (unifi/README.md), plus our own
# 100950 (device back online) and 100962 (wrong Wi-Fi password), both in
# unifi/unifi_rules_override.xml. Only these post to #unifi, which is for
# problems: updates go to #maintenance (100951, format_unifi_update). The rest,
# logins, config changes, adoptions and client connects / roams stay
# in the dashboard. There's no UniFi switch, so the PoE budget rules
# (100125, 100127) aren't here either. Each entry: (title, embed color,
# @ or not).
UNIFI_ALERTS = {
    "100103": ("ℹ️ UniFi OS event",            3447003,  False),  # blue
    "100126": ("🔌 AP underpowered",            16753920, True),   # orange
    "100116": ("🔴 UniFi device offline",       15158332, True),   # red
    "100950": ("🟢 UniFi device back online",   3066993,  True),   # green
    "100131": ("⚠️ UniFi device update failed", 15158332, True),
    "100153": ("📶 Frequent Wi-Fi disconnects", 15158332, True),
    "100962": ("🔑 Wrong Wi-Fi password",       16753920, True),
}

# A device with an old saved password retries forever, so 100962 posts once
# per device and Wi-Fi in this time. Every attempt is in Wazuh (100961).
UNIFI_WIFI_SEEN_FILE = "/var/ossec/logs/custom-discord-unifi-wifi-seen.json"
UNIFI_WIFI_MUTE_SECONDS = 300

# A UniFi OS event (100103) is anything from the console layer, e.g.
# "Network has been updated to ...". Its CEF line is malformed, so there's
# no usable severity; it posts without an @. Console logins (type "admins")
# stay in the dashboard, like the Network logins (100114).
UNIFI_OS_SKIP_TYPES = {"admins"}

# A "Device Reconnected" event (513) carries how long the device was gone
# as UNIFIreportedDuration=4m 39s. The decoder doesn't extract it, so it's
# read from the raw line: the value runs up to the next " UNIFIxxx=" key,
# " msg=" or the end of the line.
UNIFI_DURATION_RE = re.compile(r"UNIFIreportedDuration=(.+?)(?=\s(?:UNIFI\w+=|msg=)|$)")

def unifi_reported_duration(alert):
    match = UNIFI_DURATION_RE.search(alert.get("full_log", ""))
    if match:
        return match.group(1).strip()
    return ""

def format_unifi(alert):
    """
    Embed for a UniFi CEF event. Field names are the unifi decoder's
    (uni_* plus srcip / type / event_id / message); every field is
    optional, so only those the event carries are shown.
    """
    data = alert.get("data", {})
    rule = alert.get("rule", {})
    title, color, _ = UNIFI_ALERTS.get(str(rule.get("id")), ("UniFi event", 3447003, False))

    fields = []
    def add(name, value, inline=True):
        if value:
            fields.append({"name": name, "value": str(value)[:1024], "inline": inline})

    add("Event", f"{data.get('type', 'N/A')} (id {data.get('event_id', '?')})")
    add("Admin", data.get("uni_changeagent"))
    add("From", data.get("srcip"))
    add("Via", data.get("uni_accessway"))
    add("Section", data.get("uni_changedsection"))
    add("Setting", data.get("uni_changedentry"))
    device = " · ".join(v for v in (data.get("uni_devname"), data.get("uni_devmodel"),
                                    data.get("uni_devip")) if v)
    add("Device", device)
    add("Down for", unifi_reported_duration(alert))
    client = " · ".join(v for v in (data.get("uni_clientdev"), data.get("uni_clientmac")) if v)
    add("Client", client)
    add("Wi-Fi", data.get("uni_ssid"))
    add("Details", data.get("message"), inline=False)

    return {
        "title": title,
        "color": color,
        "fields": fields,
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }


# A "Device Updated" event (510) has the new firmware in UNIFIdeviceVersion
# and the old one in UNIFIdevicePriorVersion. The decoder extracts neither,
# so both are read from the raw line, like the duration above.
def unifi_versions(alert):
    line = alert.get("full_log", "")
    old = re.search(r"UNIFIdevicePriorVersion=(\S+)", line)
    new = re.search(r"UNIFIdeviceVersion=(\S+)", line)
    return (old.group(1) if old else "?", new.group(1) if new else "?")

def format_unifi_update(alert):
    """
    Embed for rule 100951: an access point updated its firmware. main.sh on
    unifi-home reports the UniFi OS and Network versions but can't see the
    access points', and they update an hour after its run.
    """
    data = alert.get("data", {})
    old, new = unifi_versions(alert)
    device = " · ".join(v for v in (data.get("uni_devname"), data.get("uni_devmodel"),
                                    data.get("uni_devip")) if v)
    return {
        "title": "📡 UniFi device updated",
        "color": 3447003,  # blue, like a report with an update in it
        "fields": [
            {"name": "Device",   "value": (device or "N/A")[:1024], "inline": True},
            {"name": "Firmware", "value": _unifi_update("uap", f"{old} → {new}")[:1024], "inline": True},
        ],
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }

def format_unifi_wifi_password(alert):
    """
    Embed for rule 100962: the same device gave a wrong password for the
    same Wi-Fi 3 times in 10 min. The fields are the JSON rsyslog builds
    from the access point's log line (unifi/rsyslog-unifi.conf). Only the
    MAC is known, the device never got in.
    """
    data = alert.get("data", {})
    title, color, _ = UNIFI_ALERTS["100962"]
    wifi = data.get("wifi_name") or "unknown"
    if wifi == "unknown":       # not in unifi-wifi-names.json
        wifi = f"unknown ({data.get('wifi_interface', '?')})"
    return {
        "title": title,
        "color": color,
        "fields": [
            {"name": "Wi-Fi",        "value": wifi,                          "inline": True},
            {"name": "Band",         "value": data.get("wifi_band", "N/A"),  "inline": True},
            {"name": "Access point", "value": data.get("ap_name", "N/A"),    "inline": True},
            {"name": "Device",       "value": data.get("client_mac", "N/A"), "inline": True},
            {"name": "Attempts",     "value": "3 or more in 10 min",         "inline": True},
        ],
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }


# --- DORMANT templates for future sources. Not wired in main() yet; add a
#     WEBHOOKS key + an <integration> block + un-comment the branch, and
#     verify the real alert shape first (the way modsec was). ---

def format_fail2ban(alert):
    data = alert.get("data", {})
    rule = alert.get("rule", {})
    timestamp = alert.get("timestamp", "N/A")
    src_ip = data.get("srcip", "N/A")
    country_display, _ = resolve_geo(src_ip, alert.get("GeoLocation", {}))
    return {
        "title": "🔒 Fail2ban ban",
        "color": 16744272,
        "fields": [
            {"name": "Banned IP", "value": src_ip,                "inline": True},
            {"name": "Country",   "value": country_display,       "inline": True},
            {"name": "Jail",      "value": data.get("jail", "N/A"), "inline": True},
            {"name": "Agent",     "value": alert.get("agent", {}).get("name", "N/A"), "inline": True},
            {"name": "Rule",      "value": rule.get("description", "N/A"), "inline": False},
        ],
        "footer": {"text": format_timestamp(timestamp)},
    }


# --- agents: a Wazuh agent went quiet (rule 504) -----------------------------

def format_agent_down(alert):
    """
    Embed for rule 504: the manager hasn't heard from this agent for
    agents_disconnection_time (15 min). A normal reboot comes back well
    within that (506 stopped + 503 started, neither is posted), so this
    means the VM is down, hung, or cut off from the manager.
    """
    agent = alert.get("agent", {})
    return {
        "title": "🔴 Wazuh agent disconnected",
        "color": 15158332,  # red
        "fields": [
            {"name": "Agent",    "value": agent.get("name", "N/A"), "inline": True},
            {"name": "ID",       "value": agent.get("id", "N/A"),   "inline": True},
            {"name": "IP",       "value": agent.get("ip", "N/A"),   "inline": True},
            {"name": "Meaning",
             "value": "No contact for 15 min: VM down or hung, agent stopped, or network / "
                      "firewall cutting it off from wazuh-home. Its logs aren't reaching Wazuh.",
             "inline": False},
            {"name": "Check",
             "value": "Is the VM up in Proxmox? Then on it: `systemctl status wazuh-agent` and "
                      "`tail /var/ossec/logs/ossec.log`.",
             "inline": False},
        ],
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }


# --- pve-health: pve-home's health check needs you (rule 100902) ------------

def _bullets(text, limit=1024):
    items = [t.strip() for t in text.split("; ") if t.strip()]
    out = ""
    for t in items:
        line = f"• {t}\n"
        if len(out) + len(line) > limit - 20:
            out += f"• ... and {len(items) - out.count(chr(8226))} more (see Wazuh)"
            break
        out += line
    return out.rstrip() or "N/A"


def format_pve_health(alert):
    """
    Embed for a pve-health line with health_sev=alert: something on the
    Proxmox host is broken or about to break (pool, disk, temperature, NIC,
    ECC, a VM killed or crashed, an unclean reboot). The script already
    decided it's worth a ping (new, a threshold crossed, or the daily
    reminder of a lasting problem), so every one of these gets the @.
    """
    data = alert.get("data", {})
    alerts = data.get("alerts", "")
    n = data.get("alert_count", "?")
    first = alerts.split("; ")[0] if alerts else "problem"
    fields = [{"name": "🚨 Needs a look", "value": _bullets(alerts), "inline": False}]
    # other lasting problems, not already in this message (a daily reminder
    # carries " (still, for N days)" after the same text)
    listed = alerts.split("; ")
    rest = [a for a in data.get("active", "").split("; ")
            if a.strip() and not any(x.startswith(a) for x in listed)]
    if rest:
        fields.append({"name": f"Also still active ({len(rest)})",
                       "value": _bullets("; ".join(rest), 600), "inline": False})
    for key, name in (("pool", "ZFS"), ("disks", "Disks"), ("cpu", "CPU"), ("gpu", "GPU"),
                      ("nic", "NIC"), ("ecc", "ECC")):
        if data.get(key):
            fields.append({"name": name, "value": str(data[key])[:1024],
                           "inline": key not in ("pool", "disks")})
    title = f"🔴 pve-home: {first}" if n == "1" else f"🔴 pve-home: {n} problems"
    return {
        "title": title[:256],
        "color": 15158332,  # red
        "fields": fields,
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }


# --- opnsense-health: OPNsense's health check needs you (rule 100712) -------

def format_opnsense_health(alert):
    """
    Embed for an opnsense-health line with health_sev=alert: the WAN, a
    tunnel, a service, the SSD, ... on the firewall (or "WAN was down from
    .. to .."). The script already decided it's worth a ping.
    """
    data = alert.get("data", {})
    alerts = data.get("alerts", "")
    n = data.get("alert_count", "?")
    first = alerts.split("; ")[0] if alerts else "problem"
    fields = [{"name": "🚨 Needs a look", "value": _bullets(alerts), "inline": False}]
    listed = alerts.split("; ")
    rest = [a for a in data.get("active", "").split("; ")
            if a.strip() and not any(x.startswith(a) for x in listed)]
    if rest:
        fields.append({"name": f"Also still active ({len(rest)})",
                       "value": _bullets("; ".join(rest), 600), "inline": False})
    for key, name in (("wan", "WAN"), ("wireguard", "WireGuard"), ("services", "Services"),
                      ("ssd", "SSD"), ("cpu", "CPU"), ("memory", "Memory"), ("disk", "Disk"),
                      ("pf_states", "pf states")):
        if data.get(key):
            fields.append({"name": name, "value": str(data[key])[:1024],
                           "inline": key != "services"})
    title = f"🔴 OPNsense: {first}" if n == "1" else f"🔴 OPNsense: {n} problems"
    return {
        "title": title[:256],
        "color": 15158332,  # red
        "fields": fields,
        "footer": {"text": format_timestamp(alert.get("timestamp", "N/A"))},
    }


# ---------------------------------------------------------------------------
# Discord sender
# ---------------------------------------------------------------------------

def send_discord(webhook_url, embed, mention=None, retries=3, delay=5):
    payload = {"embeds": [embed]}
    if mention:
        payload["content"] = mention
    body = json.dumps(payload).encode("utf-8")
    # Discord's API is Cloudflare-fronted and 403s the default
    # "Python-urllib/x.y" User-Agent as a bot. Discord documents the UA
    # format as "DiscordBot ($url, $version)"; any descriptive UA clears it.
    req = urllib.request.Request(
        webhook_url, data=body,
        headers={
            "Content-Type": "application/json",
            "User-Agent": "DiscordBot (https://github.com/DiogoF-Hub/Homelab, 1.0)",
        },
        method="POST",
    )
    for attempt in range(retries):
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                resp.read()
            return
        except Exception:
            if attempt < retries - 1:
                time.sleep(delay)
            else:
                raise


def dashboard_link(alert):
    """
    Discover link to exactly this alert: a search on its Wazuh alert `id`
    (always indexed; our own data.* fields aren't searchable), in a fixed
    window of an hour either side of it, so the link still works weeks
    later. Same URL shape the dashboard itself produces. "" if there's no
    dashboard_url, or the alert has no usable id or timestamp.
    """
    alert_id = str(alert.get("id") or "")
    host = DASHBOARD_URL.split("://", 1)[-1].split("/", 1)[0]
    if "." not in host or "REPLACE_WITH" in host or not alert_id.replace(".", "").isdigit():
        return ""       # no dot: Discord would reject the whole message
    try:
        t = datetime.strptime(alert.get("timestamp", ""), "%Y-%m-%dT%H:%M:%S.%f%z")
    except ValueError:
        return ""
    t = t.astimezone(timezone.utc)
    span = lambda d: (t + d).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
    query = quote(f'id:"{alert_id}"', safe=":")
    return (f"{DASHBOARD_URL}/app/data-explorer/discover#?"
            "_a=(discover:(columns:!(_source),isDirty:!f,sort:!()),"
            "metadata:(indexPattern:'wazuh-alerts-*',view:discover))"
            "&_g=(filters:!(),refreshInterval:(pause:!t,value:0),"
            f"time:(from:'{span(timedelta(hours=-1))}',to:'{span(timedelta(hours=1))}'))"
            f"&_q=(filters:!(),query:(language:kuery,query:'{query}'))")


def deliver(channel, embed, mention=MENTION):
    """
    Post to the channel's webhook. Skips silently if that channel's URL is
    still a placeholder, so a freshly-deployed (un-filled) manager stays
    quiet instead of erroring. `mention` defaults to the global MENTION;
    pass "" to post without a ping (e.g. the all-OK maintenance heartbeat).
    """
    url = WEBHOOKS.get(channel, "")
    if not url or "REPLACE_WITH" in url:
        return
    if ALERT_URL and "url" not in embed:
        embed["url"] = ALERT_URL       # makes the title a link to the alert
    try:
        send_discord(url, embed, mention=(mention or None))
    except urllib.error.HTTPError as e:
        # Discord answers 400 to an embed it doesn't like; if the link is
        # the cause, the alert still goes out, just without it.
        if e.code == 400 and embed.pop("url", None):
            send_discord(url, embed, mention=(mention or None))
        else:
            raise


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def main():
    # Wazuh calls: custom-discord <alert_file> <api_key> <hook_url> [opts].
    # We only need the alert file; the webhook comes from WEBHOOKS, not argv.
    if len(sys.argv) < 2:
        sys.exit(1)

    with open(sys.argv[1]) as f:
        alert = json.load(f)

    global ALERT_URL
    ALERT_URL = dashboard_link(alert)

    data = alert.get("data", {})
    rule = alert.get("rule", {})
    groups = rule.get("groups", [])
    level = int(rule.get("level", 0))
    location = alert.get("location", "")

    # --- modsec: only what needs you, all three with the @:
    #     100305  a real Bitwarden client got blocked (likely a false
    #             positive), muted per src + request + rules for an hour
    #     100304  a response was flagged as a possible leak
    #     100301-100303  ANY modsec event, whatever its score, that
    #             known-attacks.json can't name (empty known_attack):
    #             something new, so look at it and add an entry. Muted per
    #             rule set for MODSEC_NEW_MUTE_SECONDS so a campaign is one
    #             ping, not fifty. Needs the integration block at level 3
    #             (manager-discord-integration.xml), not 11.
    #     A NAMED attack (React2Shell, secret-file scan, ...) posts
    #     nothing: it was blocked, CrowdSec banned the IP, and it's in
    #     Wazuh. ---
    if "modsecurity" in groups:
        flagged = str(data.get("outbound_score") or "0") not in ("", "0")
        if str(rule.get("id")) == "100305":
            if _first_in_window(_modsec_fp_key(data), MODSEC_FP_SEEN_FILE, MODSEC_FP_MUTE_SECONDS):
                deliver("modsec", format_modsecurity(alert))
        elif flagged:
            deliver("modsec", format_modsecurity(alert))
        elif data.get("event_type") == "bw_modsec" and not data.get("known_attack"):
            if _first_in_window(_modsec_new_key(data), MODSEC_NEW_SEEN_FILE, MODSEC_NEW_MUTE_SECONDS):
                deliver("modsec", format_modsecurity(alert))

    # --- dns: only Pi-hole allowlist denials (status=blocked-regex), i.e.
    #     the Vault VM tried to resolve a domain that isn't on its allowlist.
    #     Resolved queries and upstream non-answers (NXDOMAIN / null /
    #     Cloudflare Family filtering) never ping. ---
    elif "pihole" in groups or "vault-dns/events.log" in location:
        if data.get("status") == "blocked-regex":
            deliver("dns", format_dns(alert))

    # --- squid: egress-allowlist denials only ---
    elif "squid" in groups or "squid/access.log" in location:
        if data.get("action") == "TCP_DENIED":
            deliver("squid", format_squid(alert))

    # --- fail2ban: a host was banned. Rule 100401 (custom fail2ban-file
    #     decoder) already filters to f2b_action=Ban, so key on the rule. ---
    elif rule.get("id") == "100401":
        deliver("fail2ban", format_fail2ban(alert))

    # --- firewall: OPNsense blocks to/from the Vault VM (100700 / 100701),
    #     minus broadcast/multicast and out-of-state TCP leftovers, once
    #     per connection per 3 min. ---
    elif rule.get("id") in ("100700", "100701"):
        if (not _fw_is_noise(data.get("dstip", ""))
                and not _fw_is_out_of_state(alert.get("full_log", ""))
                and _first_in_window(_fw_key(data), FW_SEEN_FILE, FW_MUTE_SECONDS)):
            deliver("firewall", format_firewall(alert))

    # --- maintenance: nightly run summary. 100501 = ok (quiet heartbeat),
    #     100502 = degraded|fail. @ you when it's not ok, and also when a
    #     container image was updated: a new release goes live at the reboot
    #     that follows, which is when something is most likely to break. ---
    elif rule.get("id") in ("100501", "100502"):
        ping = data.get("status") != "ok" or images_were_updated(alert)
        deliver("maintenance", format_maintenance(alert),
                mention=(MENTION if ping else ""))

    # --- host maintenance: nightly report of the Pi-hole VM, wazuh-home,
    #     the VPS, dmz-gw, nids-home, the Proxmox host (check only) and the
    #     UniFi controller, to the #maintenance of the host's Discord
    #     category (falls back to the Vault VM's #maintenance while that
    #     webhook isn't configured). @ on degraded/fail, when container
    #     images were updated (Pi-hole VM, dmz-gw), on an nginx (VPS) or
    #     Squid (dmz-gw) update, and on an automatic UniFi update (UniFi
    #     controller), like the Vault VM's report. ---
    elif rule.get("id") in ("100511", "100512"):
        channel = f"maintenance-{data.get('role', '')}"
        if "REPLACE_WITH" in WEBHOOKS.get(channel, "REPLACE_WITH"):
            channel = "maintenance"
        ping = (data.get("status") != "ok" or bool(data.get("images_updated"))
                or bool(data.get("nginx_updated")) or bool(data.get("squid_updated"))
                or bool(data.get("uos_updated")) or bool(data.get("network_updated"))
                or bool(data.get("update_new")))
        deliver(channel, format_host_maintenance(alert),
                mention=(MENTION if ping else ""))

    # --- conffile: an upgrade kept a locally edited config file (any
    #     agent). Own channel with an @, it wants a look; falls back to
    #     #maintenance while no "conffile" webhook is configured. ---
    elif rule.get("id") == "100601":
        channel = "conffile"
        if "REPLACE_WITH" in WEBHOOKS.get(channel, "REPLACE_WITH"):
            channel = "maintenance"
        deliver(channel, format_conffile(alert))

    # --- unifi: an access point updated its firmware (100951). An update
    #     like the ones in the nightly report, so same channel (and same
    #     fallback) and an @; #unifi stays for problems. ---
    elif str(rule.get("id")) == "100951":
        channel = "maintenance-unifi"
        if "REPLACE_WITH" in WEBHOOKS.get(channel, "REPLACE_WITH"):
            channel = "maintenance"
        deliver(channel, format_unifi_update(alert))

    # --- unifi: wrong Wi-Fi password, 3 attempts by one device (100962). ---
    elif str(rule.get("id")) == "100962":
        key = f"{data.get('client_mac')}|{data.get('wifi_name')}"
        if _first_in_window(key, UNIFI_WIFI_SEEN_FILE, UNIFI_WIFI_MUTE_SECONDS):
            deliver("unifi", format_unifi_wifi_password(alert))

    # --- unifi: only the rules in UNIFI_ALERTS; @ per UNIFI_ALERTS. A UniFi
    #     OS console login (type "admins") isn't posted. ---
    elif str(rule.get("id")) in UNIFI_ALERTS:
        rule_id = str(rule.get("id"))
        if rule_id == "100103" and data.get("type", "") in UNIFI_OS_SKIP_TYPES:
            return
        ping = UNIFI_ALERTS[rule_id][2]
        deliver("unifi", format_unifi(alert), mention=(MENTION if ping else ""))

    # --- agents: no contact for agents_disconnection_time (rule 504). The
    #     nightly reboots' clean stop/start (506/503) are deliberately not
    #     posted, they'd ping every night for nothing. ---
    elif rule.get("id") == "504":
        deliver("agents", format_agent_down(alert))

    # --- pve-health: pve-home's health check found something that needs
    #     you (rule 100902 = health_sev alert). The script only marks a line
    #     alert for a new problem, a threshold crossed or the daily reminder
    #     of a lasting one, so every message gets the @. Falls back to
    #     #maintenance-pve (then #maintenance) while no "pve-health" webhook
    #     is configured. ---
    elif rule.get("id") == "100902":
        channel = "pve-health"
        for fallback in ("maintenance-pve", "maintenance"):
            if "REPLACE_WITH" not in WEBHOOKS.get(channel, "REPLACE_WITH"):
                break
            channel = fallback
        deliver(channel, format_pve_health(alert))

    # --- opnsense-health: OPNsense's health check found something that
    #     needs you (rule 100712 = health_sev alert). Same idea as
    #     pve-health, always an @. Falls back to #maintenance-opnsense (then
    #     #maintenance) while no "opnsense-health" webhook is configured. ---
    elif rule.get("id") == "100712":
        channel = "opnsense-health"
        for fallback in ("maintenance-opnsense", "maintenance"):
            if "REPLACE_WITH" not in WEBHOOKS.get(channel, "REPLACE_WITH"):
                break
            channel = fallback
        deliver(channel, format_opnsense_health(alert))


if __name__ == "__main__":
    main()
