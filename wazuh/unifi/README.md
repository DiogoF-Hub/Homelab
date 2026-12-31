# UniFi controller → Wazuh → Discord

The UniFi controller (`unifi-home`, UniFi OS Server) sends its activity log to wazuh-home as CEF syslog: admin logins, config changes, devices adopted / offline / failed updates, PoE problems, Wi-Fi clients. Wazuh decodes it with the community ruleset **[ph0tacular/unifi-wazuh](https://github.com/ph0tacular/unifi-wazuh/tree/ba2fbb2552fdb1076b2cf6327b11da1fb333f029)** (commit `ba2fbb2`, 2026-09-23), and the few events worth knowing about go to **#unifi** on Discord (decided 2026-12-02: no logins, config changes or adoptions). It replaces the UniFi app's push notifications, which need Remote Access (off here).

The two access points send their own log to the same port. From that, only **wrong Wi-Fi passwords** are kept, because the controller doesn't report those, see [Wrong Wi-Fi passwords](#wrong-wi-fi-passwords).

```
UniFi controller 192.168.20.11 ──CEF, UDP 5140──> rsyslog on wazuh-home
                                                  │ only from 192.168.20.11
                                                  ▼
                                       /var/log/unifi/unifi.log
                                                  │ tailed by the manager (localfile)
                                                  ▼
                 unifi decoders + rules by ph0tacular (100102-100210)
                       + our override rules (100950, 100951)
                                                  ▼
                       custom-discord ──> #unifi (selected rules only)
                                          #maintenance (AP firmware updates)

Access points 192.168.20.31, .32 ──syslog, UDP 5140──> rsyslog on wazuh-home
                                                  │ only wrong passwords, + the Wi-Fi name
                                                  ▼
                              /var/log/unifi/wifi-wrong-password.jsonl
                                                  │ JSON, no decoder needed
                                                  ▼
                 our rules 100961-100962 ──> custom-discord ──> #unifi
```

**Credit:** the decoders and rules are by **ph0tacular**, from [github.com/ph0tacular/unifi-wazuh](https://github.com/ph0tacular/unifi-wazuh). `unifi_decoders.xml` and `unifi_rules.xml` here are copied unchanged from commit `ba2fbb2`; each starts with a comment linking its exact upstream file. Our own changes go in a separate override file, `unifi_rules_override.xml`, so the upstream copies stay untouched and can be swapped for a newer commit (re-add the comment). It holds two rules for events the upstream set leaves to its catch-all, **100950** (a device back online, UniFi event 513) and **100951** (a device got new firmware, event 510), plus the ones for wrong Wi-Fi passwords (100961-100962).

## Files

| File | Goes to (on `wazuh-home`) |
|------|---------------------------|
| `rsyslog-unifi.conf` | `/etc/rsyslog.d/11-unifi.conf`: UDP 5140 listener: everything from the controller, only wrong passwords from the access points |
| `unifi-wifi-names.json.example` | `/etc/rsyslog.d/unifi-wifi-names.json`: which interface is which Wi-Fi. The real one has your real Wi-Fi names, so it stays on wazuh-home |
| `logrotate-unifi` | `/etc/logrotate.d/unifi`: daily rotation of both files, 7 kept |
| `manager-unifi-localfile.xml` | appended to `/var/ossec/etc/ossec.conf`: the manager reads both files |
| `unifi_decoders.xml` | `/var/ossec/etc/decoders/unifi_decoders.xml` (660 wazuh:wazuh); upstream: [unifi_decoders.xml](https://github.com/ph0tacular/unifi-wazuh/blob/ba2fbb2552fdb1076b2cf6327b11da1fb333f029/unifi_decoders.xml) |
| `unifi_rules.xml` | `/var/ossec/etc/rules/unifi_rules.xml` (660 wazuh:wazuh); upstream: [unifi_rules.xml](https://github.com/ph0tacular/unifi-wazuh/blob/ba2fbb2552fdb1076b2cf6327b11da1fb333f029/unifi_rules.xml) |
| `unifi_rules_override.xml` | `/var/ossec/etc/rules/unifi_rules_override.xml` (660 wazuh:wazuh): our own rules: 100950 (device back online), 100951 (new firmware), 100961-100962 (wrong Wi-Fi password). Its name sorts after `unifi_rules.xml`, so the parent rule is already loaded |

The Discord side lives in [`../integrations/`](../integrations/): the UniFi block in `manager-discord-integration.xml` and `UNIFI_ALERTS` / the `format_unifi*` functions in `custom-discord.py`.

Rule IDs: the UniFi set uses 100102-100210; ours are 100250 and up (the override here: 100950-100962) (see the rule-ID map in [`../README.md`](../README.md)), so they don't clash. `unifi_rules.xml` starts with a letter, so it sorts after Wazuh's numbered stock rules (ph0tacular's [RULE_LOAD_ORDER.md](https://github.com/ph0tacular/unifi-wazuh/blob/ba2fbb2552fdb1076b2cf6327b11da1fb333f029/RULE_LOAD_ORDER.md) explains why that matters).

## What reaches Discord

Every UniFi event is stored in Wazuh (dashboard). Only the ones marked **@** or **post** also go to Discord, to **#unifi** unless it says otherwise: #unifi is for problems, updates go to the UniFi **#maintenance** with the nightly report, so each one pings once.

| UniFi event (ID) | Wazuh rule | Discord |
|---|---|---|
| Device Offline (512) | 100116 | **@** |
| Device Reconnected (513) | 100950 (ours, [`unifi_rules_override.xml`](unifi_rules_override.xml)) | **@**, with how long it was down |
| Device Update Failed (511) | 100131 | **@** |
| AP Underpowered (601) | 100126 | **@** |
| Wi-Fi client disconnected 8 times in a minute (401, same client) | 100153 | **@** (possible deauth attack) |
| **Wrong Wi-Fi password**, 3 times in 10 minutes by the same device (from the access points) | 100962 (ours) | **@**, then quiet for 5 minutes for that device and Wi-Fi |
| Wrong Wi-Fi password, the attempts before and after that | 100961 (ours) | dashboard only |
| Device Updated (510), new access point firmware | 100951 (ours) | **@** in **#maintenance**, `old → new` with a link to the release notes |
| Network Updated (578) | 100199 (catch-all) | dashboard only, the nightly report has it |
| UniFi OS event, e.g. `updates` ("Network has been updated to ...") | 100103 | **post**, no @ |
| UniFi OS console login (type `admins`) | 100103 | dashboard only |
| Admin accessed UniFi Network (544) | 100114 | dashboard only |
| Config change, e.g. Config Modified (546) | 100110 | dashboard only |
| Device adopted (200, legacy ID) | 100115 | dashboard only |
| Wi-Fi client connected / disconnected / roamed (400 / 401 / 402) | 100112 / 100113 / 100117 | dashboard only |
| Wired client connected / disconnected (403 / 404, legacy 302 / 303) | 100108 / 100109, 100118 / 100119 | dashboard only |
| Anything else, e.g. New Wi-Fi Client Connected (412), Multiple Device Reconnections (514), AP Channel Change (530) | 100199 (catch-all) | dashboard only |

**Never fire here:**
- **Traffic, IPS, firewall and WAN rules** (100104-100107, 100111, 100121-100124, 100128-100130, 100150-100152): they need a UniFi gateway, and OPNsense is the router. OPNsense and Suricata cover that part.
- **PoE budget rules** (100125, 100127): they need a UniFi switch.

**UniFi OS events (100103):** on a UniFi console they need a second export (Settings → Control Plane → Integrations → Activity Logging), but UniFi OS Server has no separate one (that page redirects to the Network app's Integrations, checked 2026-12-08). None arrives, not even for a UniFi OS Server update, so 100103 stays dormant and the nightly report covers those updates. Their CEF line is malformed, with no usable severity, and Ubiquiti doesn't list their types (seen elsewhere: `admins`, `updates`).

To see which event types land in the catch-all (candidates for a rule of their own):

```bash
sudo zgrep -h '"id":"100199"' /var/ossec/logs/alerts/alerts.json /var/ossec/logs/alerts/*/*/*.json.gz 2>/dev/null | grep -o '|[0-9]\{3\}|[^|]*|' | sort | uniq -c | sort -rn
```

## Wrong Wi-Fi passwords

On **WPA2** (IoT, and older devices on Guest) the access point says it directly, 4 lines per attempt because it retries the handshake every second:

```
Dec 31 12:00:00 AP1 <AP id>,U7-Pro-<version>: hostapd[5231]: wifi0ap6: AP-STA-POSSIBLE-PSK-MISMATCH <mac>
```

On **WPA3** (Home, and newer devices on Guest) there's no such line, the login just stops. Up to 15 seconds after the first failed one comes a summary per band, with the number of failures:

```
Dec 31 12:00:15 AP1 <AP id>,U7-Pro-<version>: stahtd[5218]: [STA-TRACKER].stahtd_dump_event(): {...,"event_type":"failure","mac":"<mac>","vap":"wifi2ap4",...,"auth_failures": "6",...}
```

rsyslog drops everything else the access points send (joins, roaming, driver messages) and writes **one JSON line per attempt**:
- **WPA2:** a line from the same device within 3 seconds of its previous one is a repeat.
- **WPA3:** 2 failures = 1 attempt, so the `6` above is 3 attempts. A device tries every band and both access points, so the same attempts show up in several summaries: those within 10 seconds of each other count once, with the highest number. Failed roaming (`"auth_algo": "ft"`) isn't a password and doesn't count.

The lines go out one every 3 seconds. Wazuh handles lines that arrive together in parallel and then doesn't notice that they're three.

In the dashboard, `rule.groups: unifi_wifi_password` shows every attempt: the first two as 100961, the third as the alert itself (100962). They can be filtered by:

| Field | Example |
|---|---|
| `data.wifi_name` | `IoT`, or `unknown` if the interface isn't in the list |
| `data.wifi_band` | `2.4 GHz`, `5 GHz`, `6 GHz` |
| `data.ap_name` | `AP1` |
| `data.client_mac` | the device. It never got in, so there's no name or IP |
| `data.wifi_interface` | `wifi0ap6` |

**The name list.** The log only has the interface, so `/etc/rsyslog.d/unifi-wifi-names.json` says which Wi-Fi that is. The first number is the radio (`wifi0` = 2.4 GHz, `wifi1` = 5 GHz, `wifi2` = 6 GHz), the numbers are the same on both access points, and channels don't matter. To see them, on each access point:

```bash
iw dev | grep -E 'Interface|ssid'
```

Check it again after **adding, removing or renaming a Wi-Fi**, the numbers can move. After editing the list: `sudo rsyslogd -N1 && sudo systemctl restart rsyslog`. Always `-N1` first: with the file missing or broken, rsyslog reports an error there.

**What it can't tell you:**
- **WPA3 is less exact.** The alert takes up to about 20 seconds, and if the count is off, it comes one attempt late rather than early. The band and access point are those of the summary, the device may have tried others too.
- A device that changes its MAC address for every attempt counts as a new one each time, so it doesn't reach 3. The attempts are still in the dashboard.
- Two devices failing in the same second. rsyslog only remembers the last device, so their lines count as separate attempts and the alert can come early.

## Setup

### 1. UniFi: send the activity log

**Settings → CyberSecure → Traffic Logging**:

| Field | Value |
|---|---|
| Activity Logging (Syslog) | **SIEM Server** |
| Contents | all 12 categories: Admin Activity, Clients, Critical, Devices, Security Detections, Triggers, Updates, VPN, Firewall Default Policy, Access Points, Switches, Gateway |
| Debug Logs | unchecked |
| Server Address | `192.168.30.2` (wazuh-home) |
| Port | `5140` (its own rsyslog input; 514 is OPNsense's) |
| Netconsole | unchecked |
| Data Retention, Logging Levels | Auto (the default) |
| SNMP Monitoring | both versions unchecked |

**Apply**. The page says these settings need a UniFi gateway; the controller's own events are sent anyway (tested 2026-12-02: a UI login gave event 544 "Network Accessed").

### 2. OPNsense and UFW

VLANMGMT rule above the RFC1918 block: pass UDP, `UNIFI` → `WAZUH`, port 5140, "Allow UniFi syslog to Wazuh". A second one for the access points: `APs` → `WAZUH`, port 5140, "Allow APs syslog to Wazuh" (they send to the same SIEM server by themselves, without it the block rule logs every try). On wazuh-home:

```bash
sudo ufw allow from 192.168.20.11 to any port 5140 proto udp comment 'UniFi syslog'
```
```bash
sudo ufw allow from 192.168.20.31 to any port 5140 proto udp comment 'UniFi AP syslog'
```
```bash
sudo ufw allow from 192.168.20.32 to any port 5140 proto udp comment 'UniFi AP syslog'
```

### 3. rsyslog and logrotate

```bash
sudo mkdir -p /var/log/unifi
```
The Wi-Fi names first (from `unifi-wifi-names.json.example`, with the real ones), rsyslog needs the file:
```bash
sudo nano /etc/rsyslog.d/unifi-wifi-names.json
```
```bash
sudo nano /etc/rsyslog.d/11-unifi.conf
```
```bash
sudo rsyslogd -N1 && sudo systemctl restart rsyslog
```
```bash
sudo ss -ulpn | grep ':5140'
```
```bash
sudo nano /etc/logrotate.d/unifi
```

### 4. The decoders and rules

Paste `unifi_decoders.xml` into `/var/ossec/etc/decoders/unifi_decoders.xml`, `unifi_rules.xml` into `/var/ossec/etc/rules/unifi_rules.xml` and `unifi_rules_override.xml` into `/var/ossec/etc/rules/unifi_rules_override.xml` (empty the file, nano, hash check, like every other file), then give them Wazuh's owner and mode:

```bash
sudo chown wazuh:wazuh /var/ossec/etc/decoders/unifi_decoders.xml /var/ossec/etc/rules/unifi_rules.xml /var/ossec/etc/rules/unifi_rules_override.xml
```
```bash
sudo chmod 660 /var/ossec/etc/decoders/unifi_decoders.xml /var/ossec/etc/rules/unifi_rules.xml /var/ossec/etc/rules/unifi_rules_override.xml
```

### 5. Wazuh: localfile, Discord, restart

1. Append `manager-unifi-localfile.xml` and the UniFi `<integration>` block from `../integrations/manager-discord-integration.xml` to `/var/ossec/etc/ossec.conf`.
2. Deploy the updated `custom-discord.py` as `/var/ossec/integrations/custom-discord`, and add the #unifi webhook to `/var/ossec/integrations/discord-webhooks.json` as `"unifi"`.
3. Check, restart, check:

```bash
sudo /var/ossec/bin/wazuh-analysisd -t
```
```bash
sudo systemctl restart wazuh-manager
```
```bash
sudo grep /var/log/unifi/ /var/ossec/logs/ossec.log | tail -2
```

## Test

`sudo /var/ossec/bin/wazuh-logtest`, then paste a line as it lands in `/var/log/unifi/unifi.log`, for example:

```
Dec  2 15:15:34 e5f61f95c57f CEF: 0|Ubiquiti|UniFi Network|10.6.109|544|Network Accessed|4|UNIFIcategory=Audit UNIFIsite=Default UNIFIhost=unifi-home UNIFIaccessMethod=web UNIFIadmin=Admin Name src=100.64.0.10 UNIFIutcTime=2026-12-02T14:15:34.771Z msg=Admin Name accessed UniFi Network using the web. Source IP: 100.64.0.10
```

Expected: decoder `unifi`, rule **100114** "Admin Accessed UniFi via web", and no #unifi message (logins stay in the dashboard).

For the override rule, a device coming back:

```
Dec 18 10:13:10 27c69cb18354 CEF: 0|Ubiquiti|UniFi Network|11.1.61|513|Device Reconnected|3|UNIFIcategory=UniFi Devices UNIFIsite=Default UNIFIhost=unifi-home UNIFIdeviceMac=74:f9:2c:52:0b:68 UNIFIdeviceName=AP1 UNIFIdeviceModel=U7-Pro UNIFIdeviceIp=192.168.20.31 UNIFIdeviceVersion=8.8.16 UNIFIreportedDuration=4m 39s UNIFIutcTime=2026-12-18T09:13:10.946Z msg=AP1 has reconnected.
```

Expected: rule **100950** "UniFi Device Reconnected: AP1" (not the catch-all 100199). The hostname in the lines is the controller's container ID (it changes if the container is recreated); rsyslog filters on the sender's IP, so that doesn't matter.

## To check

- [x] Wrong password alert, tested on all SSIDs.
- [ ] **At the next access point firmware update:** one message in #maintenance per access point. Does #unifi also ping "offline" and "back online" for the restart?
