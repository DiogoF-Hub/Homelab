#!/usr/local/bin/python3
"""
opnsense-monitor.py: health check (every 5 min) and nightly update check
for OPNsense. Two modes, one file:

  opnsense-monitor.py health    every 5 min, from OPNsense's cron
  opnsense-monitor.py report    once a night (05:00), same cron

Run as root by configd (actions_homelab.conf), so both show up in
System > Settings > Cron. OPNsense has no Wazuh agent: each run sends ONE
syslog line (UDP) straight to rsyslog on wazuh-home, the same road
OPNsense's own firewall log already takes. rsyslog sorts the line by its
program name into its own file, the manager reads that file, and
custom-discord posts what needs you:

  health  program opnsense-health -> /var/log/opnsense/health.jsonl
          rules 100710-100712 -> #opnsense-health (only problems, with an @)
  report  program opnsense-maint  -> /var/log/opnsense/maint-status.jsonl
          rules 100510-100512 (host_maint, role=opnsense) -> #maintenance
          (green every night, @ the first night a new update shows up)

What the health check looks at, and when it pings vs only notes:

  WAN           ping: 9.9.9.9 AND 1.1.1.1 both unanswered (OPNsense's own
                      gateway monitoring is off). While the WAN is down
                      Discord can't be reached, so when it comes back it
                      pings once more: "WAN was down from .. to .. (N min)"
  WireGuard     ping: a tunnel's last handshake older than 5 min (the VPS
                      polls CrowdSec through it every 10 s, so it's never
                      idle: old = the tunnel is down = the vault is down
                      from outside)
  Tailscale     ping: not Running
  services      ping: one of SERVICES not running, 2 runs in a row (a
                      config change restarts some for a few seconds)
  pf            ping: the firewall is disabled, the state table above 80%
  NICs          ping: a link down, or slower than 1000 Mb/s
  SSD (NVMe)    ping: SMART says failing, critical warning, spare below its
                      threshold, media errors up, minutes above its own
                      warning/critical temperature up, life left crossing
                      85%, 75%, then every 5%, a self-test failed
                note: unsafe shutdowns up, error-log entries up
                Self-tests: short every Wednesday 20:00, long on the first
                Sunday of the month 21:00 (same as pve-home); os-smart has
                no schedule of its own.
  disk          ping: / above 85% full
  CPU           ping: TjMax - 8 C, 2 runs in a row (TjMax from coretemp)
  memory        ping: under 10% available, 2 runs in a row
  mbufs         ping: "requests for mbufs denied" went up (network buffers
                      ran out)
  GUI cert      ping: expires in under 30 days
  boot          ping: a reboot where the SSD counted an unsafe shutdown
                      (power loss, crash, hard reset)
                note: any other reboot

A lasting problem pings when it starts and then once a day while it lasts;
when it clears, that's noted (Wazuh only). A counter going up pings once.
A part of the check that keeps failing (3 runs in a row) pings too.

The report runs `configctl firmware probe` (what "Check for updates" in
the GUI does: refreshes the package lists, installs NOTHING) and reads
`configctl firmware product`. It never runs update / upgrade.

State: /var/db/opnsense-monitor/{health,report}.json. Delete one to start
over (the first run after that records counters, no comparisons).

Test without sending or saving:  opnsense-monitor.py health --dry-run
Stdlib only (OPNsense's own Python 3).
"""

import calendar
import json
import os
import re
import socket
import subprocess
import sys
import time
from datetime import datetime

WAZUH = ("192.168.30.2", 514)       # rsyslog on wazuh-home
STATE_DIR = "/var/db/opnsense-monitor"
PING_HOSTS = ["9.9.9.9", "1.1.1.1"]
SERVICES = ["chronyd", "configd", "cron", "dhcpd", "hostwatch", "openssh",
            "syslog-ng", "tailscale", "unbound", "webgui", "wireguard"]
NICS = {"em0": "WAN", "igb0": "LAN"}
NIC_MIN_MBPS = 1000
SSD = "/dev/nvme0"
WG_MAX_AGE = 300                    # seconds since a tunnel's last handshake
DISK_FULL_PCT = 85
STATES_FULL_PCT = 80
MEM_MIN_AVAIL_PCT = 10
CPU_CRIT_MARGIN = 8                 # ping at TjMax - 8
CERT_DAYS = 30
WEAR_STEPS = [85, 75] + list(range(70, 0, -5))
REMIND_SECONDS = 24 * 3600
CHECK_FAIL_RUNS = 3
NVME_TEST_FAILED = {5, 6, 7}

ARGS = sys.argv[1:]
MODE = ARGS[0] if ARGS and ARGS[0] in ("health", "report") else ""
DRY_RUN = "--dry-run" in ARGS
NOW = time.time()
HOST = socket.gethostname().split(".")[0]
os.environ["PATH"] = "/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin"


# ---------------------------------------------------------------------------
# small helpers
# ---------------------------------------------------------------------------

def run(cmd, timeout=60):
    """(returncode, stdout) of a command, never raises for a non-zero exit."""
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                       errors="replace")
    return p.returncode, p.stdout


def sysctl(name, default=None):
    rc, out = run(["sysctl", "-n", name], timeout=10)
    return out.strip() if rc == 0 and out.strip() else default


def load_state(name):
    try:
        with open(os.path.join(STATE_DIR, name + ".json")) as f:
            s = json.load(f)
        return s if isinstance(s, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(name, state):
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    path = os.path.join(STATE_DIR, name + ".json")
    with open(path + ".tmp", "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(path + ".tmp", path)


def send(tag, line):
    """One RFC 3164 syslog line over UDP to wazuh-home (facility local0,
    info). ASCII only, so rsyslog never escapes anything in it."""
    text = json.dumps(line, ensure_ascii=True)
    if DRY_RUN:
        print(json.dumps(line, indent=1, ensure_ascii=False))
        return
    stamp = time.strftime("%b %e %H:%M:%S")
    msg = f"<134>{stamp} {HOST} {tag}: {text}".encode()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.sendto(msg, WAZUH)


def hhmm(t):
    return datetime.fromtimestamp(t).strftime("%H:%M")


class Report:
    """What this run found: lasting conditions, one-off events, notes."""

    def __init__(self):
        self.conditions = {}    # key -> text, a problem true right now
        self.pings = []         # events to ping
        self.notes = []         # Wazuh only
        self.readings = {}      # summary fields for the line
        self.check_errors = {}

    def condition(self, key, text):
        self.conditions[key] = text

    def ping(self, text):
        self.pings.append(text)

    def note(self, text):
        self.notes.append(text)


def streak(state, key, bad):
    """Runs in a row `key` was bad (0 when it's fine)."""
    s = state.setdefault("streaks", {})
    s[key] = s.get(key, 0) + 1 if bad else 0
    if not bad:
        s.pop(key, None)
    return s.get(key, 0)


# ---------------------------------------------------------------------------
# health checks
# ---------------------------------------------------------------------------

def check_wan(rep, state):
    up = []
    for h in PING_HOSTS:
        rc, _ = run(["ping", "-q", "-c", "3", "-t", "6", h], timeout=15)
        if rc == 0:
            up.append(h)
    down_since = state.get("wan_down_since")
    if up:
        if down_since:
            mins = max(1, round((NOW - down_since) / 60))
            rep.ping(f"WAN was down from {hhmm(down_since)} to about {hhmm(NOW)} ({mins} min)")
            state.pop("wan_down_since", None)
        rep.readings["wan"] = "up"
    else:
        if not down_since:
            state["wan_down_since"] = NOW
        rep.condition("wan", f"WAN down: no answer from {' or '.join(PING_HOSTS)}")
        rep.readings["wan"] = "down"


def check_wireguard(rep, state):
    rc, out = run(["wg", "show", "all", "latest-handshakes"], timeout=10)
    if rc != 0:
        raise RuntimeError(f"wg show failed (exit {rc})")
    summary = []
    for ln in out.splitlines():
        parts = ln.split()
        if len(parts) != 3:
            continue
        iface, peer, ts = parts[0], parts[1], int(parts[2])
        age = max(0, time.time() - ts) if ts else None   # a handshake can land after NOW
        summary.append(f"{iface} {int(age)}s" if age is not None else f"{iface} never")
        if age is None or age > WG_MAX_AGE:
            seen = "never" if age is None else f"{int(age // 60)} min ago"
            rep.condition(f"wg:{iface}:{peer[:8]}",
                          f"WireGuard {iface}: last handshake {seen} (tunnel to the VPS down = the vault is down from outside)")
    rep.readings["wireguard"] = summary


def check_tailscale(rep, state):
    rc, out = run(["tailscale", "status", "--json"], timeout=20)
    try:
        st = json.loads(out).get("BackendState", "?")
    except ValueError:
        st = f"no answer (exit {rc})"
    rep.readings["tailscale"] = st
    if st != "Running":
        rep.condition("tailscale", f"Tailscale is {st}, not Running")


def check_services(rep, state):
    down = []
    for name in SERVICES:
        rc, out = run(["pluginctl", "-s", name, "status"], timeout=30)
        ok = "is running" in out and "not running" not in out
        if streak(state, f"svc:{name}", not ok) >= 2:
            rep.condition(f"svc:{name}", f"service {name} is not running ({out.strip()[:80] or 'no output'})")
        if not ok:
            down.append(name)
    rep.readings["services"] = "all running" if not down else "down: " + ", ".join(down)


def check_pf(rep, state):
    rc, info = run(["pfctl", "-si"], timeout=10)
    if "Status: Enabled" not in info:
        rep.condition("pf", "pf (the firewall) is NOT enabled")
    m = re.search(r"current entries\s+(\d+)", info)
    rc, mem = run(["pfctl", "-sm"], timeout=10)
    lim = re.search(r"states\s+hard limit\s+(\d+)", mem)
    if m and lim:
        cur, cap = int(m.group(1)), int(lim.group(1))
        pct = 100 * cur / cap if cap else 0
        rep.readings["pf_states"] = f"{cur} of {cap}"
        if pct > STATES_FULL_PCT:
            rep.condition("pf:states", f"pf state table {pct:.0f}% full ({cur} of {cap})")


def check_nics(rep, state):
    summary = []
    for nic, role in NICS.items():
        rc, out = run(["ifconfig", nic], timeout=10)
        status = re.search(r"status: (\S+)", out)
        media = re.search(r"media: .*?\((\d+)base", out)
        speed = int(media.group(1)) if media else None
        st = status.group(1) if status else "?"
        summary.append(f"{nic} {st} {speed or '?'}")
        if st != "active":
            rep.condition(f"nic:{nic}", f"{role} port {nic}: link {st}")
        elif speed is not None and speed < NIC_MIN_MBPS:
            rep.condition(f"nic:{nic}:speed", f"{role} port {nic}: link at {speed} Mb/s, not {NIC_MIN_MBPS}")
    rep.readings["nics"] = summary


def check_ssd(rep, state):
    rc, out = run(["smartctl", "-j", "-H", "-i", "-A", "-l", "selftest", SSD])
    try:
        data = json.loads(out)
    except ValueError:
        raise RuntimeError(f"smartctl {SSD}: no JSON (exit {rc})")
    if rc & 0b11:
        raise RuntimeError(f"smartctl {SSD}: could not read the disk (exit {rc})")
    ds = state.setdefault("ssd", {})
    cnt = ds.setdefault("counters", {})
    label = f"SSD ({data.get('model_name', '?')})"

    def counter(name, value, text_up, ping=True):
        old = cnt.get(name)
        cnt[name] = value
        if value is not None and old is not None and value > old:
            (rep.ping if ping else rep.note)(f"{label}: {text_up} ({old} -> {value})")

    if data.get("smart_status", {}).get("passed") is False:
        rep.condition("ssd:failing", f"{label}: SMART says the disk is FAILING")
    nv = data.get("nvme_smart_health_information_log") or {}
    if nv.get("critical_warning"):
        rep.condition("ssd:critwarn", f"{label}: NVMe critical warning 0x{nv['critical_warning']:02x}")
    sp, spt = nv.get("available_spare"), nv.get("available_spare_threshold")
    if sp is not None and spt is not None and sp < spt:
        rep.condition("ssd:spare", f"{label}: spare {sp}% below its threshold {spt}%")
    counter("media_errors", nv.get("media_errors"), "media errors went up")
    counter("warning_temp_time", nv.get("warning_temp_time"), "minutes above its WARNING temperature went up")
    counter("critical_comp_time", nv.get("critical_comp_time"), "minutes above its CRITICAL temperature went up")
    counter("num_err_log_entries", nv.get("num_err_log_entries"), "error-log entries went up", ping=False)
    old_unsafe = cnt.get("unsafe_shutdowns")
    counter("unsafe_shutdowns", nv.get("unsafe_shutdowns"), "unsafe shutdowns went up", ping=False)
    state["unsafe_went_up"] = (old_unsafe is not None and nv.get("unsafe_shutdowns") is not None
                               and nv["unsafe_shutdowns"] > old_unsafe)
    used = nv.get("percentage_used")
    left = None if used is None else max(0, 100 - used)
    if left is not None:
        step = ds.get("wear_step", 100)
        crossed = [s for s in WEAR_STEPS if left <= s < step]
        if crossed:
            ds["wear_step"] = min(crossed)
            rep.ping(f"{label}: life left {left}% (crossed {min(crossed)}%)")
    tests = (data.get("nvme_self_test_log") or {}).get("table") or []
    if tests:
        t = tests[0]
        res = t.get("self_test_result", {})
        hours = t.get("power_on_hours")
        if res.get("value") in NVME_TEST_FAILED and hours != ds.get("failed_test_hours"):
            ds["failed_test_hours"] = hours
            rep.ping(f"{label}: {t.get('self_test_code', {}).get('string', '?')} self-test FAILED: {res.get('string', '?')}")
    temp = (data.get("temperature") or {}).get("current")
    rep.readings["ssd"] = f"{left if left is not None else '?'}% left, {temp} C"

    # self-test schedule (same as pve-home's smartd): short Wed 20:00, long
    # first Sunday of the month 21:00; once per slot
    now = datetime.now()
    kind = None
    if now.weekday() == 2 and now.hour == 20:
        kind = "short"
    elif now.weekday() == 6 and now.day <= 7 and now.hour == 21:
        kind = "long"
    slot = f"{now:%Y-%m-%d} {kind}"
    if kind and ds.get("last_test_slot") != slot and not DRY_RUN:
        ds["last_test_slot"] = slot
        rc, out = run(["smartctl", "-t", kind, SSD], timeout=30)
        rep.note(f"{label}: {kind} self-test started" if rc == 0 else
                 f"{label}: {kind} self-test could not start (exit {rc})")


def check_disk(rep, state):
    # same as df's Capacity: UFS keeps 8% for root, which counts as neither
    st = os.statvfs("/")
    taken = st.f_blocks - st.f_bfree
    used = 100 * taken / (taken + st.f_bavail) if taken + st.f_bavail else 0
    rep.readings["disk"] = f"{used:.0f}%"
    if used > DISK_FULL_PCT:
        rep.condition("disk", f"/ is {used:.0f}% full")


def check_cpu(rep, state):
    ncpu = int(sysctl("hw.ncpu", "1"))
    temps = []
    for i in range(ncpu):
        t = sysctl(f"dev.cpu.{i}.temperature")
        if t:
            temps.append(float(t.rstrip("C")))
    if not temps:
        raise RuntimeError("no dev.cpu.N.temperature (coretemp not loaded?)")
    tjmax = float((sysctl("dev.cpu.0.coretemp.tjmax", "100C")).rstrip("C"))
    hot = max(temps)
    rep.readings["cpu"] = f"{hot:.0f} C (TjMax {tjmax:.0f})"
    if streak(state, "cpu_hot", hot >= tjmax - CPU_CRIT_MARGIN) >= 2:
        rep.condition("cpu", f"CPU at {hot:.0f} C (TjMax {tjmax:.0f}) for 10 min")


def check_memory(rep, state):
    page = lambda n: int(sysctl(f"vm.stats.vm.{n}", "0"))
    total = page("v_page_count")
    avail = page("v_free_count") + page("v_inactive_count") + page("v_laundry_count")
    pct = 100 * avail / total if total else 100
    rep.readings["memory"] = f"{100 - pct:.0f}% used"
    if streak(state, "mem_low", pct < MEM_MIN_AVAIL_PCT) >= 2:
        rep.condition("memory", f"memory low: only {pct:.0f}% available")
    rc, out = run(["netstat", "-m"], timeout=10)
    m = re.search(r"(\d+)/(\d+)/(\d+) requests for mbufs denied", out)
    if m:
        denied = sum(int(x) for x in m.groups())
        old = state.get("mbufs_denied")
        state["mbufs_denied"] = denied
        if old is not None and denied > old:
            rep.ping(f"network buffers (mbufs) ran out: denied requests {old} -> {denied}")


GUI_CONF = "/usr/local/etc/lighttpd_webgui/lighttpd.conf"


def gui_cert_path():
    """the GUI's certificate, read from its lighttpd config (ssl.pemfile)"""
    with open(GUI_CONF) as f:
        m = re.search(r'ssl\.pemfile\s*=\s*"([^"]+)"', f.read())
    if not m:
        raise RuntimeError(f"no ssl.pemfile in {GUI_CONF}")
    return m.group(1)


def check_cert(rep, state):
    path = gui_cert_path()
    rc, out = run(["openssl", "x509", "-noout", "-enddate", "-in", path], timeout=10)
    m = re.search(r"notAfter=(.+)", out)
    if not m:
        raise RuntimeError(f"can't read the GUI certificate {path}")
    end = calendar.timegm(time.strptime(m.group(1).strip(), "%b %d %H:%M:%S %Y %Z"))
    days = int((end - NOW) // 86400)
    rep.readings["gui_cert"] = f"{days} days left"
    if days < CERT_DAYS:
        rep.condition("cert", f"the GUI certificate expires in {days} days")


def check_boot(rep, state):
    m = re.search(r"sec = (\d+)", sysctl("kern.boottime", ""))
    boot = int(m.group(1)) if m else None
    old = state.get("boot")
    state["boot"] = boot
    if not old or boot == old:
        return
    when = datetime.fromtimestamp(boot).strftime("%Y-%m-%d %H:%M")
    if state.get("unsafe_went_up"):
        rep.ping(f"OPNsense restarted at {when} WITHOUT a clean shutdown (the SSD counted an unsafe shutdown)")
    else:
        rep.note(f"OPNsense was rebooted at {when}")


# check_ssd before check_boot: boot reads unsafe_went_up
HEALTH_CHECKS = [("wan", check_wan), ("wireguard", check_wireguard),
                 ("tailscale", check_tailscale), ("services", check_services),
                 ("pf", check_pf), ("nics", check_nics), ("ssd", check_ssd),
                 ("disk", check_disk), ("cpu", check_cpu),
                 ("memory", check_memory), ("cert", check_cert),
                 ("boot", check_boot)]


def health():
    state = load_state("health")
    first_run = not state
    rep = Report()
    fails = state.setdefault("check_fails", {})
    for name, fn in HEALTH_CHECKS:
        try:
            fn(rep, state)
            fails[name] = 0
        except Exception as e:      # one broken part must not stop the rest
            fails[name] = fails.get(name, 0) + 1
            rep.check_errors[name] = f"{type(e).__name__}: {e}"[:200]
            if fails[name] >= CHECK_FAIL_RUNS:
                rep.condition(f"check:{name}", f"the {name} part of the health check failed {fails[name]} runs in a row: {rep.check_errors[name]}")

    conds = state.setdefault("conditions", {})
    alerts = list(rep.pings)
    for key, text in rep.conditions.items():
        c = conds.get(key)
        if c is None:
            conds[key] = {"since": NOW, "pinged": NOW, "text": text}
            alerts.append(text)
        elif NOW - c.get("pinged", 0) >= REMIND_SECONDS:
            c["pinged"] = NOW
            days = int((NOW - c.get("since", NOW)) // 86400)
            alerts.append(f"{text} (still, for {days} day{'s' if days != 1 else ''})")
        else:
            c["text"] = text
    for key in [k for k in conds if k not in rep.conditions]:
        rep.note(f"cleared: {conds.pop(key).get('text', key)}")
    if first_run:
        rep.note("first run: counters recorded, no comparisons yet")

    sev = "alert" if alerts else ("notice" if rep.notes or rep.check_errors else "info")
    line = {
        "event_type": "opnsense_health",
        "host": HOST,
        "ts": datetime.now().astimezone().isoformat(timespec="seconds"),
        "health_sev": sev,
        "alerts": "; ".join(alerts),
        "alert_count": str(len(alerts)),
        "active": "; ".join(c["text"] for c in conds.values()),
        "active_count": str(len(conds)),
        "notes": "; ".join(rep.notes)[:1500],
        "check_errors": "; ".join(f"{k}: {v}" for k, v in rep.check_errors.items())[:1000],
    }
    for k, v in rep.readings.items():
        line[k] = "; ".join(v) if isinstance(v, list) else str(v)
    send("opnsense-health", line)
    if not DRY_RUN:
        save_state("health", state)


# ---------------------------------------------------------------------------
# nightly update check
# ---------------------------------------------------------------------------

def pkg_line(p):
    if isinstance(p, dict):
        name = p.get("name", "?")
        cur, new = p.get("current_version", ""), p.get("new_version", "")
        return f"{name} {cur} -> {new}" if cur and new else f"{name} {new or cur}".strip()
    return str(p)


def report():
    state = load_state("report")
    errors = []
    kv = {"mode": "check"}
    rc, out = run(["configctl", "firmware", "probe"], timeout=600)
    if rc != 0 or "OK" not in out:
        errors.append(f"firmware probe failed (exit {rc}): {out.strip()[:120]}")
    rc, out = run(["configctl", "firmware", "product"], timeout=60)
    try:
        prod = json.loads(out)
    except ValueError:
        prod = {}
        errors.append(f"firmware product: no JSON (exit {rc})")
    chk = prod.get("product_check") or {}
    if prod and not chk:
        errors.append("firmware product: no update check result")
    for k in ("connection", "repository"):
        if chk and chk.get(k) != "ok":
            errors.append(f"update check: {k} is {chk.get(k)!r}")

    pending = [pkg_line(p) for p in chk.get("upgrade_packages") or []]
    pending += [f"{pkg_line(p)} (new)" for p in chk.get("new_packages") or []]
    pending += [f"{pkg_line(p)} (reinstall)" for p in chk.get("reinstall_packages") or []]
    pending += [f"{pkg_line(p)} (remove)" for p in chk.get("remove_packages") or []]
    sets = [pkg_line(p) for p in chk.get("upgrade_sets") or []]
    major = chk.get("upgrade_major_version") or ""

    installed = chk.get("product_version") or prod.get("product_version", "?")
    kv["opn_version"] = f"{installed} ({chk.get('os_version', '?')})"
    # only with an update waiting: product_latest drops the patch letter
    # (26.7.11 while 26.7.11p3 is installed), which reads like a downgrade
    kv["opn_latest"] = prod.get("product_latest", "") if pending else ""
    kv["opn_major"] = f"{major} is out (a major upgrade, read its release notes first)" if major else ""
    kv["opn_sets"] = ", ".join(sets)
    kv["apt_count"] = str(len(pending))
    kv["apt_pending"] = ",".join(p.split(" ")[0] for p in pending)
    kv["apt_pending_detail"] = ";".join(pending)
    if chk.get("needs_reboot") == "1":
        kv["reboot"] = "needed: an installed update waits for a reboot"
    elif pending and chk.get("upgrade_needs_reboot") == "1":
        kv["reboot"] = "not yet: the waiting update will need one"
    else:
        kv["reboot"] = "not needed"


    # @ only the first night something new is waiting, not every night
    fingerprint = "|".join(sorted(pending + sets + [major]))
    kv["update_new"] = "yes" if fingerprint.strip("|") and fingerprint != state.get("fingerprint") else ""
    state["fingerprint"] = fingerprint

    status = "degraded" if errors else "ok"
    line = {
        "event_type": "host_maint",
        "role": "opnsense",
        "host": HOST,
        "ts": datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z"),
        "status": status,
        "maint_sev": "warn" if errors else "info",
        "errors": ";".join(errors),
    }
    line.update(kv)
    send("opnsense-maint", line)
    if not DRY_RUN:
        save_state("report", state)


if __name__ == "__main__":
    if MODE == "health":
        health()
    elif MODE == "report":
        report()
    else:
        sys.exit("usage: opnsense-monitor.py health|report [--dry-run]")
