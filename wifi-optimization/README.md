# Nokia AAP321NK Wi-Fi 6 Optimization

A tested, step-by-step Wi-Fi 6 optimization for the **Nokia AAP321NK** gateway and mesh nodes running OpenWrt 19.07-SNAPSHOT with Qualcomm `qcawifi`.

This repo is a field guide plus a reproducible command set. It focuses on **real commands**, **verification after every step**, and **rollback**.

> **Tested environment:** AAP321NK gateway + two AAP321NK mesh nodes, OpenWrt 19.07-SNAPSHOT (r268), kernel 5.4.213, 2 CPU cores, 430 MB RAM, wireless backhaul.
>
> **Results are environment-specific.** Your channels, interference, clients and ISP will differ.
>
> **Always back up first.** See [`scripts/01-backup.sh`](scripts/01-backup.sh).

---

## What this covers

- Read-only audit: radios, hostapd, stations, backhaul, CPU, WAN, offload, QoS
- Band steering for dual-band clients
- 2.4 GHz channel planning
- 5 GHz channel/width trade-off (160 MHz DFS vs 80 MHz non-DFS)
- Removing unused/test SSIDs without reloading the whole radio
- Roaming: 802.11k (`rrm`), 802.11v (`bss_transition`), and 802.11r FT-PSK/FT-SAE on the client VAPs
- OFDMA, MU-MIMO, BSS color and TWT: what is actually supported
- SQM/QoS: how to test bufferbloat and when to skip SQM
- WAN side: double NAT, MTU, DNS, NSS/ECM offload
- Wi-Fi Calling (VoWiFi) over IPv6: radvd, proxy NDP, Nokia's IPv6 prefix policy, DNS64/NAT64
- Verification and rollback

---

## Results (example environment)

| Item | Before | After |
|---|---|---|
| 2.4 GHz | ch1, HT20, 30 dBm | **ch11, HT20, 30 dBm** |
| 5 GHz | ch52 DFS, 160 MHz, 24 dBm | **unchanged: ch52, 160 MHz, 24 dBm** (ch36/ch100 experiments reverted) |
| Band steering | off | **on** (`ssidsteering` running) |
| Test SSID | on (gateway + nodes) | **off on gateway + one node**; third node not SSH-accessible |
| Backhaul | chain: gateway -> node A -> node B | **mesh-controlled**; observed chain again after a node reboot (verify per node) |
| PC Wi-Fi | 2.4 GHz | **5 GHz ch52, 1170/1733 Mbps, -26 dBm** |
| PC Wi-Fi speed | ~24 Mbps default path | **~80-100 Mbps** |
| PC Ethernet | ~20-24 Mbps | ~20-24 Mbps (client USB adapter bottleneck) |
| Bufferbloat | idle 42 ms / loaded 41 ms | unchanged (A+) |
| Wi-Fi Calling | not registering on Wi-Fi | **registers over IPv6 ePDG (IPv6 passthrough)** |
| WAN | ~100 Mbps forwarded, double NAT | unchanged |
| OFDMA | on | on |
| MU-MIMO | UL only | not enabled (peer reports `MU capable: No`) |
| BSS color | collision detection on | on |
| TWT | supported | optional, left off |

> The Ethernet result did **not** improve in this test because the client used a USB Ethernet adapter that negotiated 100 Mbps but delivered only ~24 Mbps. The same backhaul delivered ~80-100 Mbps over Wi-Fi. Always test the client adapter separately before blaming the mesh.

> Second-round LAN throughput tests, topology checks and config-persistence fixes: [`docs/TUNING-ROUND2.md`](docs/TUNING-ROUND2.md).

### 2026-12 update: Wi-Fi 6 + FT on every node

The gateway and **all three** mesh nodes now use the same scheme:

| Item | 2026-12 result |
|---|---|
| Wi-Fi 6 (802.11ax) | enabled on both radios of gateway + all nodes |
| 802.11r | FT-PSK on the WPA2 VAPs, FT-PSK + FT-SAE on the mixed default VAP |
| 802.11v / 11k | `bss_transition=1`, `wnm_sleep_mode=1`, `rrm=1` on every client VAP |
| Mobility domain | one domain (`a1b2`) across all APs |
| Default SSID security | WPA2/WPA3 mixed (`11iandWPA3`) on gateway + nodes |
| Backhaul VAPs | untouched (no FT, no security change) |

The two non-obvious parts are in [Step 7](#step-7---roaming-80211r11v11k-and-wi-fi-6-on-every-node):
Wi-Fi 6 must be enabled through the vendor TR-069 data model (`cfgcli`), not
only UCI, and a gateway that is WPA3-only will not match nodes whose default
VAP is mixed.

---

## Topology

The mesh controller chooses the backhaul path. It is not fixed. Two states
were observed on the same hardware:

Star (both nodes direct to the gateway):

```text
                 +-- 5 GHz backhaul --> Node A
Gateway  --------+
                 +-- 5 GHz backhaul --> Node B
```

Chain (after a node reboot, one node re-associated through the other):

```text
Gateway  <-- 5 GHz backhaul -->  Node A  <-- 5 GHz backhaul -->  Node B
```

> Verify the current path with `wlanconfig ath15 list` on the gateway and
> `iw dev ath16 link` on the node. A chain gives the far node roughly half the
> airtime of a star.
>
> Do **not** force a BSSID on a remote node without physical access. If the
> forced parent is unreachable, the node drops off the mesh and you lose
> remote management.

Ethernet backhaul is still recommended when available: it frees airtime and avoids the half-throughput penalty of a wireless mesh hop.

---

## Quick start

1. SSH to the gateway as `root`.
2. Run the read-only audit:

   ```sh
   sh scripts/00-audit.sh
   ```

3. Back up the configs:

   ```sh
   sh scripts/01-backup.sh
   ```

4. Apply changes **one at a time** and verify after each step.
5. If anything breaks, run `scripts/99-rollback.sh` or restore the backup tar.

> `ath0`, `ath1`, `ath03`, `ath01`, `wifi0`, `wifi1` and `phy3` are examples from the test device. Verify your names with `iw dev` and `uci show wireless`.

---

## Step 0 - Read-only audit

Run these before changing anything. Save the output locally; do **not** paste raw output into a public issue without redacting SSIDs, MACs and passwords.

```sh
# System
uname -a
cat /etc/openwrt_release
free
uptime

# Radios and interfaces
iw dev
iwinfo
ip -br addr
ip route show default

# Wireless config (passwords masked)
uci show wireless | sed -E "s/(key|password|passphrase|psk|sae_password)='[^']*'/\1='***'/g"

# Live hostapd configs (passwords masked)
for f in /var/run/hostapd-*.conf; do
  echo "===== $f ====="
  grep -vE "^(wpa_passphrase|sae_password|wpa_psk|wpa_psk_file)=" "$f"
done

# 5 GHz HE capabilities
iw phy phy3 info | sed -n '/HE PHY Capabilities/,/HE RX MCS/p'
iw phy phy3 info | grep -iE "beamform|MU-MIMO|OFDMA|TWT|BSS color|HE160"

# Regulatory
iw reg get

# Backhaul and clients (Qualcomm tool)
wlanconfig ath15 list
wlanconfig ath1 list
wlanconfig ath0 list

# Bridge / backhaul VLAN
bridge fdb show | grep ath15.10
brctl showmacs br-lan

# WAN / offload / QoS
ip link show eth0
tc qdisc show
tc class show dev eth0
lsmod | grep -Ei "nss|ecm|nf_flow"
opkg list-installed | grep -Ei "sqm|iperf|cake"
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc

# DNS
cat /tmp/resolv.conf.d/resolv.conf.auto

# Idle latency
ping -c 10 1.1.1.1
```

Full audit notes: [`docs/AUDIT.md`](docs/AUDIT.md).

---

## Step 1 - Back up

```sh
sh scripts/01-backup.sh
```

This creates a tar in `/tmp`. Copy it off the device before making changes.

Recommended files:

```text
/etc/config/wireless
/etc/config/network
/etc/config/firewall
/etc/config/dhcp
/etc/config/ssid-steering
/etc/config/system
/etc/config/mcsd
```

---

## Step 2 - Band steering

The gateway had Nokia `ssid-steering` installed but disabled.

```sh
uci set ssid-steering.global.enable='1'
uci set ssid-steering.global.private_vaps='ath0'
uci set ssid-steering.global.public_vaps='ath1'
uci commit ssid-steering
/etc/init.d/ssid_steering restart
```

Verify:

```sh
ps w | grep -i ssidsteer | grep -v grep
cat /etc/config/ssid-steering
```

Expected:

```text
private=ath0
public=ath1
```

`private_vaps` is usually the 2.4 GHz VAP and `public_vaps` the 5 GHz VAP. Verify with `uci show wireless` on your device.

Full details: [`docs/CHANGES.md`](docs/CHANGES.md).

---

## Step 3 - 2.4 GHz channel planning

The gateway was configured for channel 6 but was actually running on channel 1, with the mesh nodes also on channel 1.

```sh
uci set wireless.wifi0.channel='11'
uci set wireless.wifi0.default_channel='11/20'
uci set wireless.wifi0.previous_channel='11/20'
uci commit wireless
wifi reload
```

Wait 60-120 seconds. `wifi reload` reloads **all** radios, so the 5 GHz backhaul will drop briefly.

Verify:

```sh
iw dev ath0 info
```

The mesh nodes may follow the gateway's 2.4 GHz channel automatically. Check them too:

```sh
# on each node
iw dev ath0 info
```

> If you want to stagger channels (gateway 11, nodes 1/6), the mesh controller may override it. Verify before relying on it.

---

## Step 4 - Disable an unused/test SSID

A test SSID with a weak password was broadcasting on the gateway and the nodes.

On the gateway (VAP name is an example):

```sh
uci set wireless.ath03.disabled='1'
uci commit wireless
wifi reload
```

On a node, avoid a full radio reload by disabling the BSS through hostapd:

```sh
uci set wireless.ath01.disabled='1'
uci commit wireless
hostapd_cli -p /var/run/hostapd-wifi0 -i ath01 disable
hostapd_cli -p /var/run/hostapd-wifi0 -i ath01 status
```

Expected:

```text
state=DISABLED
```

If the VAP is on a different radio or the socket path differs:

```sh
find /var/run -maxdepth 2 -name "ath01"
```

> Nodes without SSH access cannot be changed remotely. Disable the test SSID there via the vendor app or after gaining access.

---

## Step 5 - 5 GHz: ch52 160 MHz (final), ch36 and ch100 were tried and reverted

The final setup is the original **channel 52 (5260 MHz), 160 MHz, 24 dBm**
(center 5250 MHz). That is what the controller settles on and the state that
measured best for latency and speed.

Why ch52 and not ch36: on ch36 the driver runs the radio at **30 dBm**, while
ch52 (DFS) is capped at **24 dBm** by the regulatory domain. Four APs shouting
at 30 dBm in one house overlap far too much, which showed up as higher ping and
band hopping on phones. On ch52 the same 160 MHz block is used, just at 24 dBm.

India allows 160 MHz only in one block:

| Range | 20 MHz channels | Max allowed width |
|---|---|---|
| 5150-5250 | 36-48 | 80 MHz |
| 5250-5350 | 52-64 | 80 MHz |
| 5470-5725 | 100-140 | **160 MHz** |
| 5725-5875 | 149-165 | 80 MHz |

Because 5.15-5.35 GHz is capped at 80 MHz, an AP running 160 MHz on ch36/ch52
still makes **Apple** clients negotiate 80 MHz (iOS/iPadOS enforce the rule).
Windows/Intel ignores it, which is why a laptop shows VHT160 while an iPhone
shows HE80.

A **ch100 + 160 MHz** run did make iPhone/iPad report HE160, but latency and
mesh range got worse (5.6 GHz weather band), so it was reverted. Use it only if
Apple 160 MHz matters more than latency:

```sh
start-stop-daemon -S -b -m -p /tmp/5g.pid -x /bin/sh -- /configs/wsfix/12-5g-ch100-160.sh
```

`scripts/12` applies ch100, waits 35 s, and reverts to ch36 by itself if the
radio does not come up as ch100/160. `sh /configs/wsfix/12-5g-ch100-160.sh
revert` goes back to ch36 (then set 52 as below for the final state).

Verify the *actual* width (the dashboard can only guess for mesh clients):

```sh
wlanconfig ath11 list | awk '/^[0-9a-f]{2}:/{m="?";for(i=1;i<=NF;i++)if($i~/^IEEE80211_MODE_/)m=$i;print $1,$4,$5,$6,m}'
# IEEE80211_MODE_11AXA_HE160  = 160 MHz
# IEEE80211_MODE_11AXA_HE80   = 80 MHz
```

Apply the final ch52 / 160 MHz (what is running now):

```sh
B=InternetGatewayDevice.LANDevice.1.WLANConfiguration
for n in 5 6 7 8 9 10; do cfgcli -s $B.$n.Channel 52; done
uci set wireless.wifi1.channel='52'
uci set wireless.wifi1.htmode='HT160'
uci commit wireless
```

The controller pushes the channel to the nodes; check `cfgcli -g ...WLANConfiguration.5.Channel`
on each unit and `iw dev ath11 info` for the live width. On ch52 the radio also
drops to 24 dBm by itself (regulatory), which is the part that made phones stop
lagging.

> **Warning:** changing the 5 GHz channel on the gateway can break the wireless backhaul if the nodes do not follow. Have physical access or a rollback path ready. The controller syncs each node's `cfgcli` channel; a node's `uci` value can look stale after a boot, but the live radio and `cfgcli` are what matter. Run `scripts/12` on a node too if you want its `uci` aligned.

---

## Step 6 - OFDMA, MU-MIMO, BSS color, TWT

Do not enable features blindly. Audit first.

### OFDMA

OFDMA is part of 802.11ax and is normally enabled at the radio level by `wifihostd`/`qcawifi`. Check the driver strings/logs:

```sh
strings /usr/bin/wifihostd | grep -i ofdma
logread | grep -i ofdma
```

If OFDMA is already enabled, no per-VAP change is needed.

### MU-MIMO

Check the PHY capabilities:

```sh
iw phy phy3 info | grep -iE "beamform|MU-MIMO"
```

If you only see `SU Beamformer` / `SU Beamformee` and `Full Bandwidth UL MU-MIMO` (no `MU Beamformer`), the radio does not support **DL MU-MIMO**. Also check the peer:

```sh
wlanconfig ath15 list
```

If it reports `MU capable: No`, do **not** enable `he_mubfer` / `vhtmubfer`. It will not help and may add sounding overhead.

If your hardware and clients do support it, the Nokia UCI options are typically:

```sh
uci set wireless.ath1.he_mubfer='1'
uci set wireless.ath1.vhtmubfer='1'
uci set wireless.ath1.he_ulmumimo='1'
uci set wireless.ath1.he_ul_mimo='1'
uci commit wireless
wifi reload
```

Verify the generated hostapd config after reload:

```sh
grep -iE "mu|beamform" /var/run/hostapd-ath1.conf
```

### BSS color

Check:

```sh
uci show wireless.qcawifi | grep -i bss_color
```

If `ap_bss_color_collision_detection='1'`, collision detection is already on. Leave it to the driver unless you have a specific multi-BSS deployment.

### TWT

TWT is a power-saving feature, not a speed feature. It can add latency for always-on clients. The hardware in this test reported `TWT Responder`, but TWT was left off.

If you want to experiment (2.4 GHz IoT devices are the usual target):

```sh
uci set wireless.ath0.he_twt_responder='1'
uci commit wireless
wifi reload
```

Test battery life and latency before keeping it.

---

## Step 7 - Roaming (802.11r/11v/11k) and Wi-Fi 6 on every node

What was already enabled:

```sh
uci get wireless.ath0.rrm
uci get wireless.ath1.rrm
```

Expected: `1` (802.11k radio resource measurement). Nokia's
`ssid-steering` service uses that information to steer dual-band clients.

This step adds two independent things:

0. Optional one-shot: `sh scripts/11-ft-ax-apply.sh` does 7.1-7.3 on the unit
   you run it on (gateway or node), with backups under `/configs/wssh/`.

1. **Wi-Fi 6 (`ax`)** through the vendor TR-069 data model, so it survives the
   vendor rebuilding `/etc/config/wireless` at boot.
2. **802.11r/11v** on the three client VAPs (`ath0`, `ath1`, `ath11`), using
   the same mobility domain on every AP. The backhaul VAPs (`ath14`/`ath15`)
   are deliberately left alone.

### 7.1 Wi-Fi 6: the UCI `hwmode` is not enough

On a mesh node, `hwmode='11axg'/'11axa'` in UCI gets regenerated from the
vendor data model. If `WLANConfiguration.N.Standard` still lacks `ax`,
`ieee80211ax=1` disappears after a reboot.

Read the current values:

```sh
for i in 1 2 3 4 5 6 7 8 9 10; do
  printf 'WLAN%s ' "$i"
  cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.$i.Standard
done
```

Enable `ax` on every radio:

```sh
# 2.4 GHz: WLAN1..4
for i in 1 2 3 4; do
  cfgcli -s InternetGatewayDevice.LANDevice.1.WLANConfiguration.$i.Standard b,g,n,ax
done

# 5 GHz: WLAN5..10 (adjust the range if your model differs)
for i in 5 6 7 8 9 10; do
  cfgcli -s InternetGatewayDevice.LANDevice.1.WLANConfiguration.$i.Standard a,n,ac,ax
done
```

`cfgcli -s` writes the DM database and applies the radio change hot; expect a
brief 15-60 s radio reload. Verify:

```sh
cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.1.Standard
cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.5.Standard
grep '^ieee80211ax=1' /var/run/hostapd-ath0.conf /var/run/hostapd-ath1.conf
```

> **Side effect:** setting `Standard`, `Channel` or `BeaconType` through
> `cfgcli` regenerates UCI from the DM database. It can move the 2.4 GHz
> channel (often back to `1` or `6`). Re-apply your channel afterwards and
> verify with `iw dev ath0 info`.

### 7.2 Enable FT on the client VAPs

Use the VAP MAC as the NAS ID. Do **not** apply this to `ath14`/`ath15`.

```sh
set_ft() {
  s="$1"
  mac="$(uci -q get wireless.$s.vapmac)"
  nas="$(echo "$mac" | tr 'a-f' 'A-F')"
  uci set wireless.$s.ieee80211r='1'
  uci set wireless.$s.mobility_domain='a1b2'
  uci set wireless.$s.ft_over_ds='1'
  uci set wireless.$s.ft_psk_generate_local='1'
  uci set wireless.$s.bss_transition='1'
  uci set wireless.$s.wnm_sleep_mode='1'
  uci set wireless.$s.rrm='1'
  uci set wireless.$s.nasid="$nas"
  uci set wireless.$s.macfilter_enable='0'
  uci set wireless.$s.macfilter='allow'
}

set_ft ath0
uci set wireless.ath0.sae='0'
set_ft ath1
uci set wireless.ath1.sae='0'
set_ft ath11
uci set wireless.ath11.sae='1'
uci set wireless.ath11.encryption='psk2+ccmp'

uci commit wireless
```

`mobility_domain` must be identical on the gateway and every node. A short
value such as `a1b2` is fine on a home network.

Reload or reboot:

```sh
wifi reload
# or, safer for a remote node with no second path:
# reboot
```

`wifi reload` drops the 5 GHz backhaul for 60-120 s. On a node you cannot
reach physically, schedule a reboot only after confirming the UCI is valid.

### 7.3 Make the default SSID security consistent

This is the part that is easy to miss. On this firmware:

| `WLAN6.BeaconType` | Live hostapd on `ath11` | PMF |
|---|---|---|
| `WPA3` | `wpa_key_mgmt=FT-SAE SAE`, `ieee80211w=2` | required |
| `11iandWPA3` | `wpa_key_mgmt=WPA-PSK FT-PSK FT-SAE SAE`, `ieee80211w=1` | optional |
| `11i` | `wpa_key_mgmt=WPA-PSK FT-PSK`, `ieee80211w=0` | off |

A gateway set to `WPA3` will reject WPA2-only clients, while nodes that
default to `11iandWPA3` will not. Pick one mode and apply it everywhere.
**Mixed (`11iandWPA3`) is the safer default**: it keeps WPA2 clients working
and still gives WPA3/FT-SAE clients their stronger mode.

On the gateway:

```sh
cfgcli -s InternetGatewayDevice.LANDevice.1.WLANConfiguration.6.BeaconType 11iandWPA3
uci set wireless.ath11.encryption='psk2+ccmp'
uci set wireless.ath11.sae='1'
uci commit wireless
wifi reload
```

On each node, make the same two changes (the node default is usually already
`11iandWPA3`, but verify it):

```sh
cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.6.BeaconType
uci -q get wireless.ath11.encryption
uci -q get wireless.ath11.sae
```

Expected: `11iandWPA3`, `psk2+ccmp`, `1`.

> **Controller re-sync:** Nokia's local controller/TR-069 path can rewrite
> `WLAN6.BeaconType`, the empty `macfilter_enable=1` / `macfilter=deny` pair,
> and sometimes the 2.4 GHz channel on a node at boot. Re-check these three
> values after a reboot. FT, `ax`, `rrm` and `ssid-steering` were stable across
> reboots in this test; the default-VAP security, MAC-filter flag and channel
> are the values that drifted and had to be re-applied.

### 7.4 Verify the live result

```sh
for f in /var/run/hostapd-ath0.conf /var/run/hostapd-ath1.conf /var/run/hostapd-ath11.conf; do
  echo "===== $f ====="
  grep -E '^(ieee80211ax|ieee80211w|wpa_key_mgmt|mobility_domain|ft_over_ds|ft_psk_generate_local|bss_transition|sae_require_mfp)=' "$f"
done
```

Expected for a mixed network:

```text
ath0:  ieee80211ax=1  ieee80211w=0  wpa_key_mgmt=WPA-PSK FT-PSK
ath1:  ieee80211ax=1  ieee80211w=0  wpa_key_mgmt=WPA-PSK FT-PSK
ath11: ieee80211ax=1  ieee80211w=1  wpa_key_mgmt=WPA-PSK FT-PSK FT-SAE SAE
       sae_require_mfp=1
```

There is no separate `ieee80211r=1` line in the generated hostapd file. The
proof of FT is `FT-PSK`/`FT-SAE` in `wpa_key_mgmt` plus `mobility_domain` and
`ft_over_ds=1`.

Client-side check: the laptop must support FT (most modern Intel/Qualcomm/
MediaTek adapters do). `netsh wlan show interfaces` will not show FT; use a
client that reports 802.11r/FT, or test that a roam between two APs completes
without a full re-authentication.

> If you must use **WPA3-only**, apply `BeaconType=WPA3` and
> `encryption='ccmp'`, `sae='1'` to every AP, and expect `ieee80211w=2`.
> Do not mix WPA3-only on the gateway with mixed nodes: WPA2 clients will
> work on one AP and fail on the other.

### 7.5 Make phones actually move: 802.11v BTM steering

802.11r makes a handoff fast, 802.11k gives the client neighbour reports, but
neither forces a client to leave an AP it is already on. Phones are sticky: a
phone at -78 dBm will happily stay there while the node next to it offers
-45 dBm. This is the "I walk to another node and nothing switches" symptom.

The fix is the 802.11v **BSS Transition Management** request: when a client
stays weak for a while, the AP asks it to move. Clients that support 11v
(Android 11+, iOS 14+) scan, pick the best BSS and re-associate - FT makes
that handoff ~1 s with no re-authentication. Clients without 11v ignore the
frame, so nothing breaks.

`scripts/roam_steer.sh` is a small, config-file driven helper:

```sh
# on every unit (gateway and each node)
mkdir -p /configs/wsfix
scp scripts/roam_steer.sh root@<unit>:/configs/wsfix/roam_steer.sh
scp scripts/roam.conf     root@<unit>:/configs/wsfix/roam.conf
ssh root@<unit> 'chmod 755 /configs/wsfix/roam_steer.sh; \
  mkdir -p /configs/wifi; touch /configs/wifi/root; \
  grep -q roam_steer /configs/wifi/root || \
  echo "* * * * * /configs/wsfix/roam_steer.sh >/dev/null 2>&1" >> /configs/wifi/root'

# dry run: prints what it would do, changes nothing
ssh root@<unit> 'sh /configs/wsfix/roam_steer.sh -n -v'
```

`cron(8)` already runs with `-c /configs/wifi` (UBIFS), so the one-line
crontab survives a reboot. After adding the line to a *running* unit, wake
crond up once, otherwise it keeps its cached (empty) crontab:

```sh
: > /configs/wifi/.reload && rm -f /configs/wifi/.reload
```

Tunables live in `/configs/wsfix/roam.conf` (defaults in brackets):

| Key | Meaning |
|---|---|
| `ROAM_THRESH` | weak RSSI in dBm `[-78]` (was `-72`; too low made phones hop and lag) |
| `ROAM_SAMPLES` | consecutive weak minutes before a request `[2]` |
| `ROAM_COOLDOWN` | seconds before the same client may be steered again `[180]` |
| `ROAM_MIN_CONN` | ignore freshly connected clients for this long `[120]` |
| `ROAM_HARD_KICK` | `1` = also deauthenticate clients that ignore BTM, for old phones `[0]` |
| `ROAM_BAN` | if the client comes straight back, leave it alone this long `[1800]` |

Log: `/logs/roam_steer.log` (`btm`, `moved`, `kick`, `stay`, `ok`).
Exclude a device permanently (printer, camera, IoT) by adding its MAC to
`/configs/wsfix/roam_skip`, one per line.

Live result from the reference network - forcing one pass with
`ROAM_THRESH=0` moved a laptop from one node to a wired node 2 m away in
about one second:

```text
[2026-12-15 06:04:31] btm   ath1 aa:bb:cc:dd:ee:ff -38dBm rc=0
```

On the gateway the `wsfix` boot hook adds the cron line back if a Wi-Fi
schedule saved from the app rewrites `/configs/wifi/root`.

> Power matters as much as steering. If 2.4 GHz runs at 30 dBm (100 % in
> `cfgcli -g ...WLANConfiguration.1.TransmitPower`) it covers the whole house
> and phones never prefer 5 GHz. Lower it (`cfgcli -s ...TransmitPower 50`)
> only if the 5 GHz coverage is good everywhere, and re-check the far corners.

---

## Step 8 - SQM/QoS and bufferbloat

Test bufferbloat before installing anything:

```sh
# Idle
ping -c 10 1.1.1.1

# While a large download is running
ping -c 20 1.1.1.1
```

In the test environment:

- Idle: 42 ms average
- Loaded: 41 ms average, 51 ms max

That is an **A+** result. SQM was not needed and was left off.

If your loaded latency rises significantly:

1. Check whether the gateway already has a shaper:

   ```sh
   tc qdisc show
   tc class show dev eth0
   ```

2. Check for NSS/ECM offload before adding `flow_offloading`:

   ```sh
   lsmod | grep -Ei "nss|ecm|nf_flow"
   ```

3. Only then consider `sqm-scripts` or a `tc`/CAKE shaper. Do not stack SQM on top of an existing NSS shaper without measuring.

---

## Step 9 - WAN side

### Double NAT

Check the default route and WAN address:

```sh
ip route show default
ip -br addr show eth0
```

In the test environment the gateway was `192.0.0.2/27` behind `192.0.0.1` (the upstream router/ODU). This is **double NAT**. It does not reduce throughput, but it can affect port forwarding, UPnP and some games.

You can only remove it if the upstream device supports bridge mode or you can put the gateway in the upstream DMZ. That is usually an ISP/ODU limitation, not an OpenWrt setting.

### MTU

```sh
ip link show eth0
```

The test device used MTU `1440`. Leave it unless you can prove a larger path MTU works. Many upstream FWA/ODU links use a reduced MTU.

Optional path-MTU probe (only if the upstream allows DF/ICMP):

```sh
ping -c 1 -M do -s 1412 1.1.1.1   # 1412 + 28 = 1440
```

### DNS

```sh
cat /tmp/resolv.conf.d/resolv.conf.auto
nslookup example.com
```

The test environment used AdGuard DNS. It was fast and already provides filtering. No change was needed.

### Offload

```sh
tc qdisc show dev eth0
lsmod | grep -Ei "nss|ecm|nf_flow"
```

If `nsshtb`, `ecm` and `nf_flow_table_hw` are present, NSS/ECM offload is already active. Do **not** enable generic `flow_offloading` blindly; it can conflict with the vendor offload path.

---

## Optional - Wi-Fi Calling (VoWiFi) over IPv6

If Wi-Fi Calling does not register and the carrier ePDG is only reachable over IPv6, use the IPv6 passthrough helper. It advertises the WAN `/64` on the LAN, answers proxy NDP upstream, keeps a `/128` return route per client, adds one scoped `ACCEPT` rule in Nokia's `FORWARD_IPV6_PREFIX` chain, and redirects client DNS to the router for DNS64/NAT64 AAAA answers.

The watchdog also handles three things that silently break VoWiFi later:

- **Prefix rotation:** it follows the new WAN `/64`, re-advertises old prefixes with preferred lifetime 0, and rebuilds proxy-NDP/`/128` entries.
- **Resolver drift:** Nokia rewrites the resolver files on WAN events, which removes DNS64. The watchdog re-asserts the upstream DNS64 resolver and backs up the vendor files.
- **Native-IPv6 ePDG that this ISP cannot route back:** IKE gets replies but ESP never returns. Pin the ePDG hostname to a working NAT64 address with `EPDG_OVERRIDES` in `/etc/vowifi-ipv6.conf` (see `docs/VOWIFI-IPV6.md` 6.8). The key format is `mnc=addr` or `mcc:mnc=addr`, so Jio (`mcc405`) and Vi (`mcc404`) can be pinned together. Use each carrier's own IPv4 through NAT64, never another carrier's ePDG.

Phones behind a mesh node often never appear in the gateway's neighbour table, so the watchdog also discovers client addresses from `conntrack`.

```sh
sh scripts/07-vowifi-ipv6-setup.sh
sh scripts/09-vowifi-persist.sh     # make it survive a gateway reboot
```

`09` is required: `/etc` is a tmpfs on this device, so `07` alone is lost on
reboot. `09` puts the ePDG override in persistent UCI (`dhcp.ndk.address`, read
by `dnsmasq` at S19) and stores the scripts in `/configs/vowifi`, restored at
S99 by the vendor hook `/configs/pre_app_boot.sh`.

Verify:

```sh
uci show dhcp.ndk | grep address
grep address= /var/etc/dnsmasq.conf.ndk
cat /tmp/vowifi-persist.log
ip6tables -S FORWARD_IPV6_PREFIX | head
ip -6 neigh show proxy
nslookup -type=AAAA ipv4only.arpa 127.0.0.1
nslookup -type=AAAA <EPDG_FQDN> 127.0.0.1
conntrack -L -f ipv6 | grep -E 'dport=4500|proto=50'
```

Expected: the ePDG resolves to a `64:ff9b::` address, the IPsec flow shows `[ASSURED]`, and the phone displays Wi-Fi Calling. If the tunnel is `[ASSURED]` but the icon is still missing, the IPsec path is fine and the carrier's IMS registration is being rejected.

After an ODU reboot (WAN prefix rotation) the router self-heals; the phone's
cached NAT64 answer stays valid because `64:ff9b::/96` never changes. After a
gateway reboot the UCI override is live before `dnsmasq` finishes starting, the
S99 hook restores the scripts, and the phone re-registers on its own.

### Android / Samsung: stale ePDG cache

The router can be perfect and a Samsung device can still fail, because it
caches the ePDG server pool inside `com.sec.epdg` and keeps using an old
address after the carrier rotates it. The phone then retransmits IKE to a dead
IP and ends with `ERIS_NO_IKE_SA_INIT_RESPONSE`. A phone reboot does not clear
it. Fix it once with the helper (run on the PC with `adb`, not on the router):

```sh
ADB="/c/platform-tools/platform-tools/adb.exe" sh scripts/10-fix-samsung-epdg-cache.sh
```

It runs `pm clear com.sec.epdg`, opens Wi-Fi Calling settings, and verifies the
next IKE goes to the router's NAT64 answer. `pm clear` turns the Wi-Fi Calling
toggle off, so re-enable it. After this the cache holds the correct address and
survives reboots; the router's DNS override is already persistent.

This is a device-side one-time fix. Do not try to redirect the IPv6 NAT64 path
on the gateway: this firmware has no `ip6tables` nat table (NAT64 is offloaded
through NSS/`nat46`), so the address must be corrected on the phone.

Rollback:

```sh
sh scripts/08-vowifi-ipv6-rollback.sh
```

Full root cause, exact commands, verification and troubleshooting: [`docs/VOWIFI-IPV6.md`](docs/VOWIFI-IPV6.md).

> This exposes global IPv6 to LAN clients. The vendor IPv6 firewall stays enabled; only one prefix-scoped `ACCEPT` rule is added. Do not run it on an IPv4-only ISP. While DNS64 is active the router resolver points at the upstream ISP resolver, so DNS-based ad filtering is off.

---

## Step 10 - Verification

```sh
sh scripts/05-verify.sh
sh scripts/06-check-drift.sh   # read-only: UCI vs live, exits 1 on drift
```

Or manually:

```sh
iw dev ath0 info
iw dev ath1 info
ps w | grep -i ssidsteer | grep -v grep
wlanconfig ath15 list
wlanconfig ath1 list
wlanconfig ath0 list
hostapd_cli -p /var/run/hostapd-wifi0 -i ath01 status
logread | grep -iE "hostapd|wifi.*(fail|error)" | tail -20
```

Client-side checks:

```sh
# Windows
netsh wlan show interfaces

# Linux
iw dev wlan0 link
```

Look for:

- 5 GHz band, channel 52 (or your chosen channel)
- 2x2 / HE or VHT rates
- strong RSSI
- no 2.4 GHz clients when dual-band clients are present
- backhaul peers with `IEEE80211_MODE_11AXA_HE160`

---

## Step 11 - Rollback

```sh
sh scripts/99-rollback.sh
```

Or restore the backup:

```sh
tar xzf /tmp/gw-backup-YYYYMMDD-HHMMSS.tar.gz -C /
wifi reload
```

If the mesh does not recover, reboot the gateway and nodes.

---

## Troubleshooting

See [`docs/TROUBLESHOOTING.md`](docs/TROUBLESHOOTING.md).

Common issues:

- `wifi reload` takes 60-120 seconds; SSH may drop. Wait and reconnect.
- A mesh node may not follow a channel change; revert if the backhaul does not recover.
- If hostapd fails to start, check `/tmp/hostapd.txt` and restore the backup.
- If the test SSID is still visible, that node was not changed (no SSH access).
- If Ethernet is slow but Wi-Fi is fast, test the client's Ethernet adapter first.
- If DFS radar causes drops, switch to 80 MHz / channel 149.
- If Wi-Fi Calling does not register, check the IPv6 ePDG path in [`docs/VOWIFI-IPV6.md`](docs/VOWIFI-IPV6.md).

---

## Sanitization

This repo contains **no real credentials**. See [`docs/SANITIZATION.md`](docs/SANITIZATION.md).

- MAC addresses are shown as `AA:BB:CC:DD:EE:FF`
- Serials are shown as `<SERIAL>`
- SSIDs are shown as `<MAIN_SSID>`, `<TEST_SSID>`, `<DEFAULT_NOKIA_SSID>`, `<BACKHAUL_SSID>`
- Passwords are shown as `<WIFI_PASSWORD>`
- Public IPs are shown as `<PUBLIC_IP>`
- Private LAN IPs are examples only; replace them with yours

The audit script prints live values on your device. Do not paste raw output into a public issue.

---

## Related repositories

- **[nokia-wifi6-guide](https://github.com/ifykyk0/nokia-wifi6-guide)** -
  enable 802.11ax (Wi-Fi 6) on a Nokia AAP321NK node stuck in 802.11ac using
  the TR-069 CFG path, with screenshots and verification.
- **[nokia-wifi6-oneclick](https://github.com/ifykyk0/nokia-wifi6-oneclick)** -
  one-command flow for the same TR-069 CFG method.

---

## License

MIT. See [`LICENSE`](LICENSE).
