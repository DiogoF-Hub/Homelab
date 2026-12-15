#!/usr/bin/env python3
"""
pve-health.py: health check for pve-home (the Proxmox host), every 5 min.

Run by pve-health.timer (pve-health.service, oneshot, as root). Each run
reads the host's state, compares it with what the last run saw, and
appends ONE JSON line to /var/log/pve-health/health.jsonl. pve-home's
Wazuh agent ships that file; rules 100900-100902 on wazuh-home fire on it
and custom-discord posts the lines that need you to #pve-health (with an @).

What it checks, and when it pings (Discord) vs only notes (Wazuh):

  ZFS rpool     ping: not ONLINE, read/write/checksum errors, data errors,
                      the last scrub found errors, above 85% full
                note: last scrub older than 40 days
  every disk    found with smartctl --scan (both rpool NVMe + the 2 IronWolf
                HDDs TrueNAS uses: TrueNAS can't read their SMART, they're
                QEMU disks to it)
                ping: SMART says failing, a disk that was there is gone, a
                      self-test failed, NVMe critical warning, spare below
                      its threshold, media errors up, the drive's own
                      warning/critical temperature-time counters up, life
                      left crossing 85%, 75%, then every 5% (70, 65, ...),
                      HDD reallocated / pending / uncorrectable sectors up,
                      cable (CRC) errors up, HDD at its own temperature
                      limit (Seagate: 100 - attribute 190's threshold = 60 C)
                note: unsafe shutdowns up (this platform adds one per reboot)
  CPU           ping: the kernel says it's throttling, or the package stays
                      at crit - 8 (80 C on this Xeon, crit 88) two runs in a row
                note: above its own "high" (70 C)
  GPU (NVS 510) ping: at its own max (95 C). display only, so nothing else
  NIC (igc)     ping: link down, speed below 2500 Mb/s, PCIe link lost,
                      adapter resets / tx hangs repeated (3 in 10 min)
                note: a single reset
  PCIe (AER)    ping: an uncorrectable (non-fatal or fatal) error count up
                note: a corrected error count up
  ECC RAM       ping: an uncorrected error, or the corrected count up (at
                      most once a day)
  kernel        ping: NVMe resets/timeouts repeated (3 in 10 min) or a drive
                      dropped, uncorrected machine-check error, a VM's QEMU
                      killed by the OOM killer or crashed
                note: a single NVMe reset, another process OOM-killed
  boot          ping: the previous boot ended without a clean shutdown
                      (power loss, crash, hard reset). normal reboots never

A lasting problem (a "condition") pings when it starts and then once a day
while it lasts, not every 5 min; when it clears, that's noted (Wazuh only).
An "event" (from the kernel log, or a counter going up) pings once.
A part of the check that keeps failing (3 runs in a row) pings too: a blind
check is a problem.

The line's health_sev: alert (something to ping, rule 100902 -> Discord),
notice (something only for Wazuh, rule 100901) or info (all fine, 100900,
level 0, not indexed). Its own script and timer, separate from
proxmox/main.sh (the nightly update check).

State: /var/lib/pve-health/state.json (what the last run saw, the journal
cursor, when each problem last pinged). Delete it to start over: the first
run after that only records, it doesn't ping about counters.

Test without writing anything:  pve-health.py --dry-run
Stdlib only.
"""

import glob
import json
import os
import re
import socket
import subprocess
import sys
import time
from datetime import datetime

LOG_FILE = "/var/log/pve-health/health.jsonl"
STATE_FILE = "/var/lib/pve-health/state.json"

POOL_FULL_PCT = 85              # rpool above this: ping
SCRUB_MAX_AGE_DAYS = 40         # older last scrub: note
WEAR_STEPS = [85, 75] + list(range(70, 0, -5))   # life left, ping once at each
HDD_TEMP_LIMIT_DEFAULT = 60     # if attribute 190 doesn't give one
CPU_CRIT_MARGIN = 8             # ping at crit - 8 (88 -> 80)
CPU_HOT_RUNS = 2                # ... for this many runs in a row (about 10 min)
NIC_DRIVER = "igc"
NIC_EXPECTED_MBPS = 2500
REPEAT_WINDOW = 600             # "repeated": REPEAT_COUNT events in 10 min
REPEAT_COUNT = 3
REPEAT_MUTE = 3600              # then at most one ping an hour per kind
REMIND_SECONDS = 24 * 3600      # a lasting problem pings again once a day
CHECK_FAIL_RUNS = 3             # a check failing this many runs in a row pings

DRY_RUN = "--dry-run" in sys.argv[1:]
NOW = time.time()


# ---------------------------------------------------------------------------
# small helpers
# ---------------------------------------------------------------------------

def run(cmd, timeout=60):
    """(returncode, stdout) of a command, never raises for a non-zero exit."""
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                       errors="replace")
    return p.returncode, p.stdout


def read(path, default=None):
    try:
        with open(path, errors="replace") as f:
            return f.read().strip()
    except OSError:
        return default


def read_int(path, default=None):
    v = read(path)
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


def load_state():
    try:
        with open(STATE_FILE) as f:
            s = json.load(f)
        return s if isinstance(s, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(state):
    os.makedirs(os.path.dirname(STATE_FILE), exist_ok=True)
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(tmp, STATE_FILE)


class Report:
    """What this run found: lasting conditions, one-off events, notes."""

    def __init__(self):
        self.conditions = {}    # key -> text, a problem that is true right now
        self.pings = []         # events to ping (already decided)
        self.notes = []         # Wazuh only
        self.readings = {}      # summary fields for the line
        self.check_errors = {}  # check name -> error text

    def condition(self, key, text):
        self.conditions[key] = text

    def ping(self, text):
        self.pings.append(text)

    def note(self, text):
        self.notes.append(text)


def went_up(old, new):
    return old is not None and new is not None and new > old


# ---------------------------------------------------------------------------
# checks
# ---------------------------------------------------------------------------

SCRUB_RE = re.compile(r"scrub repaired \S+ in \S+ with (\d+) errors on (.+)$")


def check_zfs(rep, state):
    rc, out = run(["zpool", "list", "-H", "-p", "-o", "name,health,capacity"])
    if rc != 0:
        raise RuntimeError(f"zpool list exit {rc}")
    pools = []
    for line in out.splitlines():
        name, health, cap = (line.split("\t") + ["", "", ""])[:3]
        pools.append(name)
        cap = int(cap) if cap.isdigit() else None
        if health != "ONLINE":
            rep.condition(f"zfs:{name}:health", f"ZFS pool {name} is {health}")
        if cap is not None and cap > POOL_FULL_PCT:
            rep.condition(f"zfs:{name}:full", f"ZFS pool {name} is {cap}% full (limit {POOL_FULL_PCT}%)")

        rc, st = run(["zpool", "status", "-p", name])
        errors = []     # rows with errors: "name read/write/cksum"
        in_config = False
        scrub = "never"
        for sl in st.splitlines():
            s = sl.strip()
            if s.startswith("config:"):
                in_config = True
                continue
            if s.startswith("errors:"):
                in_config = False
                if "No known data errors" not in s:
                    rep.condition(f"zfs:{name}:data", f"ZFS pool {name}: {s}")
                continue
            if in_config:
                parts = s.split()
                if (len(parts) >= 5 and all(p.isdigit() for p in parts[2:5])
                        and any(int(p) for p in parts[2:5])):
                    errors.append(f"{parts[0]} {'/'.join(parts[2:5])}")
            m = SCRUB_RE.search(s)
            if s.startswith("scan:") and m:
                found, when = int(m.group(1)), m.group(2).strip()
                try:
                    age = (NOW - datetime.strptime(when, "%a %b %d %H:%M:%S %Y").timestamp()) / 86400
                    scrub = datetime.strptime(when, "%a %b %d %H:%M:%S %Y").strftime("%Y-%m-%d")
                except ValueError:
                    age = None
                    scrub = when
                scrub += f" {found} errors"
                if found:
                    rep.condition(f"zfs:{name}:scrub", f"ZFS pool {name}: the last scrub ({scrub}) found errors")
                if age is not None and age > SCRUB_MAX_AGE_DAYS:
                    rep.note(f"ZFS pool {name}: last scrub {int(age)} days ago")
            elif s.startswith("scan:") and "in progress" in s:
                scrub = "running now"
        if errors:
            rep.condition(f"zfs:{name}:errors", f"ZFS pool {name} has read/write/checksum errors: {', '.join(errors)} (zpool status {name})")
        rep.readings.setdefault("pool", [])
        rep.readings["pool"].append(f"{name} {health} {cap}% used, scrub {scrub}")
    if "rpool" not in pools:
        rep.condition("zfs:rpool:missing", "ZFS pool rpool not found")


def smart(dev, dtype):
    rc, out = run(["smartctl", "-j", "-H", "-i", "-A", "-l", "selftest", "-d", dtype, dev])
    try:
        data = json.loads(out)
    except ValueError:
        raise RuntimeError(f"smartctl {dev}: no JSON (exit {rc})")
    if rc & 0b11:       # bits 0-1: bad command line / device open failed
        raise RuntimeError(f"smartctl {dev}: could not read the disk (exit {rc})")
    return data


NVME_TEST_FAILED = {5, 6, 7}    # fatal error, failed segment unknown, failed segment(s)


def check_disks(rep, state):
    # --scan-open, not --scan: --scan names the SATA disks "-d scsi" (no
    # attributes, temperature 0 through that path); opening them finds the
    # real type ("sat"), the same one smartd uses
    rc, out = run(["smartctl", "-j", "--scan-open"])
    devices = json.loads(out).get("devices", []) if out.strip() else []
    seen = {}
    disks_state = state.setdefault("disks", {})
    summary = []
    for d in devices:
        dev, dtype = d.get("name"), d.get("type", "auto")
        try:
            data = smart(dev, dtype)
        except (RuntimeError, ValueError) as e:
            rep.note(str(e))
            continue
        serial = data.get("serial_number") or dev
        model = data.get("model_name", "?")
        short = dev.rsplit("/", 1)[-1]
        label = f"{short} ({model} {serial})"
        seen[serial] = short
        ds = disks_state.setdefault(serial, {})
        first = not ds.get("seen")
        ds.update({"seen": True, "dev": short, "model": model})
        cnt = ds.setdefault("counters", {})

        def counter(name, value, text_up, ping=True):
            """an increase-only counter; on first sight only record it."""
            old = cnt.get(name)
            cnt[name] = value
            if value is None:
                return
            if old is None:
                if not first or value <= 0 or not ping:
                    return
                (rep.ping if ping else rep.note)(f"{label}: {text_up} ({value} already, first look)")
            elif value > old:
                (rep.ping if ping else rep.note)(f"{label}: {text_up} ({old} -> {value})")

        if data.get("smart_status", {}).get("passed") is False:
            rep.condition(f"disk:{serial}:failing", f"{label}: SMART says the disk is FAILING")

        temp = data.get("temperature", {}).get("current")
        nv = data.get("nvme_smart_health_information_log")
        if nv:
            used = nv.get("percentage_used")
            left = None if used is None else max(0, 100 - used)
            if nv.get("critical_warning"):
                rep.condition(f"disk:{serial}:critwarn", f"{label}: NVMe critical warning 0x{nv['critical_warning']:02x}")
            sp, spt = nv.get("available_spare"), nv.get("available_spare_threshold")
            if sp is not None and spt is not None and sp < spt:
                rep.condition(f"disk:{serial}:spare", f"{label}: spare {sp}% below its threshold {spt}%")
            counter("media_errors", nv.get("media_errors"), "media errors went up")
            counter("warning_temp_time", nv.get("warning_temp_time"), "minutes above its WARNING temperature went up")
            counter("critical_comp_time", nv.get("critical_comp_time"), "minutes above its CRITICAL temperature went up")
            counter("unsafe_shutdowns", nv.get("unsafe_shutdowns"), "unsafe shutdowns went up", ping=False)
            if left is not None:
                step = ds.get("wear_step", 100)
                crossed = [s for s in WEAR_STEPS if left <= s < step]
                if crossed:
                    ds["wear_step"] = min(crossed)
                    rep.ping(f"{label}: life left {left}% (crossed {min(crossed)}%)")
            tests = data.get("nvme_self_test_log", {}).get("table") or []
            if tests:
                t = tests[0]
                res = t.get("self_test_result", {})
                hours = t.get("power_on_hours")
                if res.get("value") in NVME_TEST_FAILED and hours != ds.get("failed_test_hours"):
                    ds["failed_test_hours"] = hours
                    rep.ping(f"{label}: {t.get('self_test_code', {}).get('string', '?')} self-test FAILED: {res.get('string', '?')}")
            summary.append(f"{short} {left if left is not None else '?'}% left {temp}C")
        else:
            attrs = {a.get("id"): a for a in data.get("ata_smart_attributes", {}).get("table", [])}
            raw = lambda i: (attrs.get(i) or {}).get("raw", {}).get("value")
            if not attrs:
                rep.note(f"{label}: no SMART attributes read (type {dtype})")
            if not temp and raw(194):
                temp = raw(194) & 0xFF      # low byte = current, the rest is min/max
            counter("reallocated", raw(5), "reallocated sectors went up")
            counter("reported_uncorrect", raw(187), "uncorrectable errors went up")
            counter("pending", raw(197), "pending (unreadable) sectors went up")
            counter("offline_uncorrectable", raw(198), "offline uncorrectable sectors went up")
            counter("crc", raw(199), "cable (UDMA CRC) errors went up: check the SATA cable")
            a190 = attrs.get(190) or {}
            limit = (100 - a190["thresh"]) if a190.get("thresh") else HDD_TEMP_LIMIT_DEFAULT
            if temp is not None and temp >= limit:
                rep.condition(f"disk:{serial}:hot", f"{label}: {temp} C, at its limit {limit} C")
            log = data.get("ata_smart_self_test_log", {}).get("standard", {})
            tests = log.get("table") or []
            if tests:
                t = tests[0]
                st = t.get("status", {})
                hours = t.get("lifetime_hours")
                if st.get("passed") is False and hours != ds.get("failed_test_hours"):
                    ds["failed_test_hours"] = hours
                    rep.ping(f"{label}: {t.get('type', {}).get('string', '?')} self-test FAILED: {st.get('string', '?')}")
            summary.append(f"{short} {temp}C")

    for serial, ds in disks_state.items():
        if ds.get("seen") and serial not in seen:
            rep.condition(f"disk:{serial}:gone", f"disk {ds.get('dev', '?')} ({ds.get('model', '?')} {serial}) is GONE: smartctl doesn't see it")
    rep.readings["disks"] = summary


def hwmon(name):
    """[(label, temp_c, max_c, crit_c)] of the hwmon devices called name."""
    out = []
    for h in glob.glob("/sys/class/hwmon/hwmon*"):
        if read(f"{h}/name") != name:
            continue
        for inp in sorted(glob.glob(f"{h}/temp*_input")):
            b = inp[:-len("_input")]
            t = read_int(inp)
            if t is None:
                continue
            mx, cr = read_int(f"{b}_max"), read_int(f"{b}_crit")
            out.append((read(f"{b}_label", os.path.basename(b)), t // 1000,
                        mx // 1000 if mx else None, cr // 1000 if cr else None))
    return out


def check_temps(rep, state):
    pkgs = [x for x in hwmon("coretemp") if x[0].startswith("Package")]
    if pkgs:
        t = max(x[1] for x in pkgs)
        hi = pkgs[0][2]
        crit = pkgs[0][3]
        rep.readings["cpu"] = f"{t}C (high {hi}, crit {crit})"
        if crit:
            limit = crit - CPU_CRIT_MARGIN
            runs = state.get("cpu_hot_runs", 0) + 1 if t >= limit else 0
            state["cpu_hot_runs"] = runs
            if runs >= CPU_HOT_RUNS:
                rep.condition("cpu:hot", f"CPU package {t} C for {runs * 5} min (ping at {limit}, crit {crit})")
        if hi and t > hi:
            rep.note(f"CPU package {t} C, above its high {hi} C")
    gpu = hwmon("nouveau")
    if gpu:
        lbl, t, mx, cr = gpu[0]
        rep.readings["gpu"] = f"{t}C (max {mx})"
        if mx and t >= mx:
            rep.condition("gpu:hot", f"GPU (NVS 510) {t} C, at its max {mx} C: check the case airflow")


def check_nic(rep, state):
    nic = None
    for p in glob.glob("/sys/class/net/*"):
        drv = os.path.realpath(f"{p}/device/driver") if os.path.exists(f"{p}/device/driver") else ""
        if os.path.basename(drv) == NIC_DRIVER:
            nic = os.path.basename(p)
            break
    if not nic:
        rep.condition("nic:missing", f"no {NIC_DRIVER} network card found (the I225-V that carries vmbr0)")
        return
    oper = read(f"/sys/class/net/{nic}/operstate", "?")
    speed = read_int(f"/sys/class/net/{nic}/speed")
    rep.readings["nic"] = f"{nic} {oper} {speed} Mb/s"
    if oper != "up":
        rep.condition("nic:down", f"{nic} link is {oper}")
    elif speed is not None and 0 < speed < NIC_EXPECTED_MBPS:
        rep.condition("nic:slow", f"{nic} link at {speed} Mb/s, expected {NIC_EXPECTED_MBPS}: cable or switch port")


AER_FILES = {"aer_dev_correctable": "TOTAL_ERR_COR",
             "aer_dev_nonfatal": "TOTAL_ERR_NONFATAL",
             "aer_dev_fatal": "TOTAL_ERR_FATAL"}


def check_aer(rep, state):
    aer = state.setdefault("aer", {})
    for dev in glob.glob("/sys/bus/pci/devices/*"):
        addr = os.path.basename(dev)
        drv = os.path.basename(os.path.realpath(f"{dev}/driver")) if os.path.exists(f"{dev}/driver") else "?"
        for fname, key in AER_FILES.items():
            txt = read(f"{dev}/{fname}")
            if txt is None:
                continue
            m = re.search(rf"^{key} (\d+)$", txt, re.M)
            if not m:
                continue
            val = int(m.group(1))
            k = f"{addr}:{fname}"
            old = aer.get(k)
            aer[k] = val
            if went_up(old, val):
                text = f"PCIe {addr} ({drv}): {key} {old} -> {val}"
                if fname == "aer_dev_correctable":
                    rep.note(text)
                else:
                    rep.ping(text + " (uncorrectable PCIe error)")


def check_ecc(rep, state):
    ce = ue = 0
    found = False
    for mc in glob.glob("/sys/devices/system/edac/mc/mc*"):
        c, u = read_int(f"{mc}/ce_count"), read_int(f"{mc}/ue_count")
        if c is None and u is None:
            continue
        found = True
        ce += c or 0
        ue += u or 0
    if not found:
        rep.readings["ecc"] = "no EDAC counters"
        return
    rep.readings["ecc"] = f"corrected {ce}, uncorrected {ue}"
    ecc = state.setdefault("ecc", {})
    if went_up(ecc.get("ue"), ue):
        rep.ping(f"ECC RAM: UNCORRECTED errors {ecc['ue']} -> {ue}")
    if went_up(ecc.get("ce_pinged"), ce) and NOW - ecc.get("ce_ping_at", 0) >= REMIND_SECONDS:
        rep.ping(f"ECC RAM: corrected errors {ecc['ce_pinged']} -> {ce} (a stick may be getting weak)")
        ecc["ce_pinged"], ecc["ce_ping_at"] = ce, NOW
    ecc.setdefault("ce_pinged", ce)
    ecc["ue"] = ue


# kernel log lines, kind -> regex. "repeat" kinds ping only when repeated.
KERNEL_PATTERNS = [
    ("nvme_gone",   re.compile(r"^nvme nvme\d+: .*(Removing after probe failure|controller is down; will reset.*failed|Disabling device after reset failure)", re.I)),
    ("nvme_reset",  re.compile(r"^nvme nvme\d+: .*(timeout|resetting controller|reset controller|controller is down|Abort status)", re.I)),
    ("nic_lost",    re.compile(r"^igc \S+ \S+: PCIe link lost", re.I)),
    ("nic_down",    re.compile(r"^igc \S+ \S+: NIC Link is Down", re.I)),
    ("nic_reset",   re.compile(r"^igc \S+ \S+: (Reset adapter|Detected Tx Unit Hang)", re.I)),
    ("mce_fatal",   re.compile(r"(mce|Hardware Error|EDAC).*(uncorrect|fatal)", re.I)),
    ("throttle",    re.compile(r"temperature (is )?above threshold, cpu clock (is )?throttled", re.I)),
    ("oom",         re.compile(r"Out of memory: Killed process (\d+) \(([^)]+)\)", re.I)),
    ("segfault",    re.compile(r"^(kvm|qemu[\w.-]*)\[(\d+)\]: segfault", re.I)),
]
REPEAT_KINDS = {"nvme_reset": "NVMe reset/timeout", "nic_reset": "network card reset/tx hang"}


def vm_of_pid(pid):
    for f in glob.glob("/run/qemu-server/*.pid"):
        if read(f) == str(pid):
            return os.path.basename(f)[:-4]
    return None


def journal_since(state):
    """kernel messages since the last run's cursor (first run: last 6 min)."""
    base = ["journalctl", "-k", "-o", "json", "--no-pager"]
    cur = state.get("journal_cursor")
    rc, out = run(base + [f"--after-cursor={cur}"]) if cur else (1, "")
    if rc != 0:     # no cursor yet, or the journal it pointed into is gone
        rc, out = run(base + ["--since", "-6min"])
        if rc != 0:
            raise RuntimeError(f"journalctl exit {rc}")
    msgs = []
    for line in out.splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        state["journal_cursor"] = e.get("__CURSOR", state.get("journal_cursor"))
        m = e.get("MESSAGE", "")
        if isinstance(m, list):     # non-UTF-8 message comes as bytes
            m = bytes(m).decode("utf-8", "replace")
        ts = int(e.get("__REALTIME_TIMESTAMP", NOW * 1e6)) / 1e6
        msgs.append((ts, str(m)))
    return msgs


def check_kernel(rep, state):
    events = state.setdefault("events", {})
    last_ping = state.setdefault("event_ping", {})
    for ts, msg in journal_since(state):
        for kind, rx in KERNEL_PATTERNS:
            m = rx.search(msg)
            if not m:
                continue
            short = msg[:200]
            if kind in REPEAT_KINDS:
                events.setdefault(kind, []).append(ts)
                rep.note(short)
            elif kind == "oom":
                vm = vm_of_pid(m.group(1))
                if m.group(2) in ("kvm",) or m.group(2).startswith("qemu") or vm:
                    rep.ping(f"VM {vm or '?'} killed by the OOM killer (host out of memory): {short}")
                else:
                    rep.note(f"OOM killer: {short}")
            elif kind == "segfault":
                vm = vm_of_pid(m.group(2))
                rep.ping(f"VM {vm or '?'}: QEMU crashed: {short}")
            elif kind == "nic_down":
                rep.ping(f"network card link went down: {short}")
            elif kind == "throttle":
                if NOW - last_ping.get(kind, 0) >= REPEAT_MUTE:
                    last_ping[kind] = NOW
                    rep.ping(f"CPU throttled by temperature: {short}")
                else:
                    rep.note(short)
            else:
                rep.ping(short)
            break
    for kind, label in REPEAT_KINDS.items():
        recent = [t for t in events.get(kind, []) if NOW - t <= REPEAT_WINDOW]
        events[kind] = recent
        if len(recent) >= REPEAT_COUNT and NOW - last_ping.get(kind, 0) >= REPEAT_MUTE:
            last_ping[kind] = NOW
            rep.ping(f"{label}: {len(recent)} in the last {REPEAT_WINDOW // 60} min")


CLEAN_END = re.compile(r"Journal stopped|Reached target .*(System Reboot|System Power Off|System Halt|Shutdown)|systemd-shutdown", re.I)


def check_boot(rep, state):
    boot_id = read("/proc/sys/kernel/random/boot_id", "")
    old = state.get("boot_id")
    state["boot_id"] = boot_id
    if not old or old == boot_id:
        return
    rc, out = run(["journalctl", "-b", "-1", "-n", "300", "-o", "cat", "--no-pager"])
    if rc != 0 or not out.strip():
        rep.note("new boot, the previous boot's journal can't be read")
    elif not CLEAN_END.search(out):
        rep.ping("pve-home restarted WITHOUT a clean shutdown (power loss, crash or hard reset)")
    else:
        rep.note("pve-home was rebooted (clean shutdown)")


CHECKS = [("zfs", check_zfs), ("disks", check_disks), ("temps", check_temps),
          ("nic", check_nic), ("aer", check_aer), ("ecc", check_ecc),
          ("boot", check_boot), ("kernel", check_kernel)]


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

def main():
    state = load_state()
    first_run = not state
    rep = Report()
    fails = state.setdefault("check_fails", {})
    for name, fn in CHECKS:
        try:
            fn(rep, state)
            fails[name] = 0
        except Exception as e:      # one broken part must not stop the rest
            fails[name] = fails.get(name, 0) + 1
            rep.check_errors[name] = f"{type(e).__name__}: {e}"[:200]
            if fails[name] >= CHECK_FAIL_RUNS:
                rep.condition(f"check:{name}", f"the {name} part of the health check failed {fails[name]} runs in a row: {rep.check_errors[name]}")

    # lasting conditions: ping when new, then once a day; note when cleared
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
        "event_type": "pve_health",
        "host": socket.gethostname(),
        "ts": datetime.now().astimezone().isoformat(timespec="seconds"),
        "health_sev": sev,
        "alerts": "; ".join(alerts),
        "alert_count": str(len(alerts)),
        "active": "; ".join(c["text"] for c in conds.values()),
        "active_count": str(len(conds)),
        "notes": "; ".join(rep.notes)[:2000],
        "check_errors": "; ".join(f"{k}: {v}" for k, v in rep.check_errors.items()),
    }
    for k, v in rep.readings.items():
        line[k] = "; ".join(v) if isinstance(v, list) else str(v)
    state["last_run"] = NOW

    text = json.dumps(line, ensure_ascii=False)
    if DRY_RUN:
        print(json.dumps(line, indent=1, ensure_ascii=False))
        return
    os.makedirs(os.path.dirname(LOG_FILE), exist_ok=True)
    with open(LOG_FILE, "a") as f:
        f.write(text + "\n")
    save_state(state)


if __name__ == "__main__":
    main()
