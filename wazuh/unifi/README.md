# UniFi controller → Wazuh → Discord

The UniFi controller (`unifi-home`, UniFi OS Server) sends its activity log to wazuh-home as CEF syslog: admin logins, config changes, devices adopted / offline / failed updates, PoE problems, Wi-Fi clients. Wazuh decodes it with the community ruleset **[ph0tacular/unifi-wazuh](https://github.com/ph0tacular/unifi-wazuh/tree/ba2fbb2552fdb1076b2cf6327b11da1fb333f029)** (commit `ba2fbb2`, 2026-09-23), and the few events worth knowing about go to **#unifi** on Discord (decided 2026-12-02: no logins, config changes or adoptions). It replaces the UniFi app's push notifications, which need Remote Access (off here).

```
UniFi controller 192.168.20.11 ──CEF, UDP 5140──> rsyslog on wazuh-home
                                                  │ only from 192.168.20.11
                                                  ▼
                                       /var/log/unifi/unifi.log
                                                  │ tailed by the manager (localfile)
                                                  ▼
                 unifi decoders + rules by ph0tacular (100102-100210)
                         + our override rule (100950)
                                                  ▼
                       custom-discord ──> #unifi (selected rules only)
```

**Credit:** the decoders and rules are by **ph0tacular**, from [github.com/ph0tacular/unifi-wazuh](https://github.com/ph0tacular/unifi-wazuh). `unifi_decoders.xml` and `unifi_rules.xml` here are copied unchanged from commit `ba2fbb2`; each starts with a comment linking its exact upstream file. Our own changes go in a separate override file, `unifi_rules_override.xml`, so the upstream copies stay untouched and can be swapped for a newer commit (re-add the comment). So far it holds one rule: **100950**, a device back online (UniFi event 513, "Device Reconnected"), which the upstream set leaves to its catch-all.

## Files

| File | Goes to (on `wazuh-home`) |
|------|---------------------------|
| `rsyslog-unifi.conf` | `/etc/rsyslog.d/11-unifi.conf`: UDP 5140 listener, only the controller |
| `logrotate-unifi` | `/etc/logrotate.d/unifi`: daily rotation, 7 kept |
| `manager-unifi-localfile.xml` | appended to `/var/ossec/etc/ossec.conf`: the manager reads the file |
| `unifi_decoders.xml` | `/var/ossec/etc/decoders/unifi_decoders.xml` (660 wazuh:wazuh); upstream: [unifi_decoders.xml](https://github.com/ph0tacular/unifi-wazuh/blob/ba2fbb2552fdb1076b2cf6327b11da1fb333f029/unifi_decoders.xml) |
| `unifi_rules.xml` | `/var/ossec/etc/rules/unifi_rules.xml` (660 wazuh:wazuh); upstream: [unifi_rules.xml](https://github.com/ph0tacular/unifi-wazuh/blob/ba2fbb2552fdb1076b2cf6327b11da1fb333f029/unifi_rules.xml) |
| `unifi_rules_override.xml` | `/var/ossec/etc/rules/unifi_rules_override.xml` (660 wazuh:wazuh): our own rule 100950 (device back online). Its name sorts after `unifi_rules.xml`, so its parent rule is already loaded |

The Discord side lives in [`../integrations/`](../integrations/): the UniFi block in `manager-discord-integration.xml` and `UNIFI_ALERTS` / `format_unifi` in `custom-discord.py`.

Rule IDs: the UniFi set uses 100102-100210; ours are 100250 and up (the override here is 100950) (see the rule-ID map in [`../README.md`](../README.md)), so they don't clash. `unifi_rules.xml` starts with a letter, so it sorts after Wazuh's numbered stock rules (ph0tacular's [RULE_LOAD_ORDER.md](https://github.com/ph0tacular/unifi-wazuh/blob/ba2fbb2552fdb1076b2cf6327b11da1fb333f029/RULE_LOAD_ORDER.md) explains why that matters).

## What reaches Discord

Every UniFi event is stored in Wazuh (dashboard). Only the ones marked **@** or **post** also go to **#unifi** on Discord.

| UniFi event (ID) | Wazuh rule | Discord |
|---|---|---|
| Device Offline (512) | 100116 | **@** |
| Device Reconnected (513) | 100950 (ours, [`unifi_rules_override.xml`](unifi_rules_override.xml)) | **@**, with how long it was down |
| Device Update Failed (511) | 100131 | **@** |
| AP Underpowered (601) | 100126 | **@** |
| Wi-Fi client disconnected 8 times in a minute (401, same client) | 100153 | **@** (possible deauth attack) |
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

**UniFi OS events (100103):** on a UniFi console they need a second export (Settings → Control Plane → Integrations → Activity Logging), but UniFi OS Server has no separate one (that page redirects to the Network app's Integrations, checked 2026-12-08). None has arrived so far; whether the one export carries them is to be seen at the next UniFi update. Their CEF line is malformed, with no usable severity, and Ubiquiti doesn't list their types (seen elsewhere: `admins`, `updates`).

To see which event types land in the catch-all (candidates for a rule of their own):

```bash
sudo zgrep -h '"id":"100199"' /var/ossec/logs/alerts/alerts.json /var/ossec/logs/alerts/*/*/*.json.gz 2>/dev/null | grep -o '|[0-9]\{3\}|[^|]*|' | sort | uniq -c | sort -rn
```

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

VLANMGMT rule above the RFC1918 block: pass UDP, `UNIFI` → `WAZUH`, port 5140, "Allow UniFi syslog to Wazuh". On wazuh-home:

```bash
sudo ufw allow from 192.168.20.11 to any port 5140 proto udp comment 'UniFi syslog'
```

### 3. rsyslog and logrotate

```bash
sudo mkdir -p /var/log/unifi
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
sudo grep unifi.log /var/ossec/logs/ossec.log | tail -2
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

- [ ] **At the next UniFi update** (the nightly report shows a new UniFi OS or Network version; updates run at 02:00): do UniFi OS events (100103) come through the one SIEM export? On wazuh-home that morning:

  ```bash
  sudo zgrep -h "UniFi OS" /var/log/unifi/unifi.log /var/log/unifi/unifi.log.1 2>/dev/null | tail -3
  ```

  A line back: it works (a quiet update message in #unifi), note it here. Nothing: UniFi OS Server doesn't send them; 100103 stays dormant, the nightly report still covers updates.
