# Troubleshooting

## SSH drops during `wifi reload`

**Symptom:** the SSH session freezes or disconnects right after `wifi reload`.

**Cause:** `wifi reload` tears down and rebuilds every radio, including the 5 GHz backhaul. On this device it takes 60-120 seconds.

**Fix:** wait, then reconnect. Do not power-cycle during the reload. If you are connected over Wi-Fi, connect over Ethernet or the gateway's LAN port first.

---

## Backhaul does not come back after a channel change

**Symptom:** nodes show as offline, clients lose connectivity, `wlanconfig ath15 list` is empty.

**Cause:** the gateway's 5 GHz channel changed and the nodes did not follow, or DFS moved the channel.

**Fix:**

1. Wait 2 minutes. The mesh controller may re-form the backhaul.
2. If not, revert the 5 GHz change:

   ```sh
   uci set wireless.wifi1.channel='52'
   uci set wireless.wifi1.htmode='HT160'
   uci set wireless.wifi1.default_channel='52/160'
   uci set wireless.wifi1.previous_channel='52/160'
   uci commit wireless
   wifi reload
   ```

3. If still down, reboot the gateway, then the nodes.
4. Worst case, restore the config backup:

   ```sh
   tar xzf /tmp/gw-backup-YYYYMMDD-HHMMSS.tar.gz -C /
   reboot
   ```

---

## Test SSID is still visible

**Cause:** it is enabled on a node you did not change. In the test device the third node had SSH intentionally disabled.

**Fix:** disable it from the vendor app, or after gaining SSH access:

```sh
uci set wireless.<vap>.disabled='1'
uci commit wireless
hostapd_cli -p /var/run/hostapd-wifi0 -i <vap> disable
```

Find the VAP name with:

```sh
uci show wireless | grep -B2 -A6 "ssid="
```

---

## hostapd fails to start

**Symptom:** `hostapd_cli` says `Could not connect to hostapd`, or a radio is missing from `iw dev`.

**Fix:**

```sh
logread | tail -100
cat /tmp/hostapd.txt 2>/dev/null
```

Common causes:

- Invalid channel/width for the regulatory domain
- A VAP referencing a missing radio
- A malformed UCI value

Restore the backup and reboot:

```sh
tar xzf /tmp/gw-backup-YYYYMMDD-HHMMSS.tar.gz -C /
reboot
```

---

## Weak 2.4 GHz after moving to channel 11

**Cause:** channel 11 may be more congested than 1 or 6 in your area.

**Fix:** run a scan and pick the cleanest of 1, 6, 11:

```sh
iw dev ath0 scan | grep -E "DS Parameter set|signal:" | head -60
```

Then set the cleanest channel. Remember to update `default_channel` and `previous_channel` too.

---

## Clients stay on 2.4 GHz despite band steering

**Cause:** band steering is a hint, not a mandate. Some clients ignore it, and some IoT devices only support 2.4 GHz.

**Fix:**

- Check the client actually supports 5 GHz.
- Check RSSI on both bands:

  ```sh
  wlanconfig ath0 list
  wlanconfig ath1 list
  ```

- Move closer to the node for the initial association, then walk away.
- Do not force 5 GHz-only for IoT VAPs.

---

## 5 GHz keeps dropping (DFS radar)

**Symptom:** channel changes by itself, brief disconnects, `logread` shows `DFS` / `radar`.

**Cause:** ch52 is a DFS channel. Radar detection forces a channel move.

**Fix:** move to ch100 + 160 MHz (the only 160 MHz block India allows), or fall back to a non-DFS 80 MHz channel such as ch36/ch149:

```sh
sh /configs/wsfix/12-5g-ch100-160.sh       # ch100 / 160 MHz, auto-revert to ch36
# or, manually, 80 MHz non-DFS:
uci set wireless.wifi1.channel='149'
uci set wireless.wifi1.htmode='HT80'
uci commit wireless
```

You lose peak 160 MHz throughput on ch36/ch149 but gain stability. On ch100 the
driver reports `wlan: ... Skip CAC on NON-DFS chan`, so there is no 60 s CAC
delay, but 5.6 GHz weather radar can still be present.

---

## An iPhone/iPad stays at 80 MHz even though the AP is 160

**Symptom:** the dashboard / `iw dev ath11 info` says 160 MHz, a Windows laptop
gets VHT160, but the iPhone or iPad shows `HE80` and 1201 Mbps.

**Cause:** India caps 5.15-5.35 GHz at 80 MHz. iOS/iPadOS enforce that, Windows
does not. A 160 MHz channel centred on 5250 (ch36-64 or ch52-64) is therefore
still 80 MHz for Apple. India's only legal 160 MHz block is **5470-5725 MHz**
(ch100-140).

**Check the real width**, not the dashboard:

```sh
wlanconfig ath11 list | awk '/^[0-9a-f]{2}:/{m="?";for(i=1;i<=NF;i++)if($i~/^IEEE80211_MODE_/)m=$i;print $1,$4,$5,$6,m}'
```

`IEEE80211_MODE_11AXA_HE160` = 160 MHz, `..._HE80` = 80 MHz.

**Fix:** move the radio to ch100 (see Step 5 in the README and
`scripts/12-5g-ch100-160.sh`). Both Apple devices then report HE160. The device
hardware matters too: iPhone 15 Pro/Pro Max, iPhone 16/17, M2+ iPad Pro and
Wi-Fi 6E Macs support 160 on 5 GHz; iPhone 15/15 Plus, iPhone 14 and older,
iPhone 16e/17e and the 2020 iPad Pro (4th gen, A12Z) are 80 MHz only.

---

## Wi-Fi Calling does not register

**Symptom:** the phone connects to Wi-Fi, but Wi-Fi Calling is missing or fails to register. Other clients may also lack a global IPv6 address.

**Cause:** several independent problems can each break it:

1. the carrier ePDG is not reachable over IPv4;
2. the LAN has no global IPv6 prefix, or the ISP rotated the prefix and clients kept old addresses;
3. Nokia's `FORWARD_IPV6_PREFIX` chain rejects LAN-to-WAN IPv6 with `icmp6-policy-fail`;
4. the resolver does not return DNS64/NAT64 AAAA records for the ePDG — Nokia rewrites the resolver files on every WAN event, which silently removes DNS64;
5. a phone behind a mesh node has no proxy-NDP entry or `/128` return route, so the ePDG's replies are dropped upstream;
6. the phone picks a **native-IPv6** ePDG that this ISP cannot route back — IKE gets replies but ESP never returns, so IMS registration cannot complete.

**Quick check:**

```sh
ip -6 addr show dev eth0 scope global
grep -E 'prefix|AdvPreferredLifetime' /etc/radvd.conf
ip6tables -S FORWARD_IPV6_PREFIX | head
ip -6 neigh show proxy
ip -6 route show dev br-lan | grep '/128'
nslookup -type=AAAA ipv4only.arpa 127.0.0.1
nslookup -type=AAAA <EPDG_FQDN> 127.0.0.1
nslookup -type=A    <EPDG_FQDN> 127.0.0.1
conntrack -L -f ipv6 | grep -E 'dport=4500|proto=50'
sed -n '/^# BEGIN vowifi-epdg$/,/^# END vowifi-epdg$/p' /etc/dnsmasq.ndk.conf
uci show dhcp.ndk | grep address
grep address= /var/etc/dnsmasq.conf.ndk
cat /tmp/vowifi-persist.log
tail -20 /tmp/vowifi-ipv6.log
```

A working setup shows: the current `/64` in `radvd.conf`, the phone's address
in the proxy table, a `/128` route to `br-lan`, a `64:ff9b::...` AAAA for the
ePDG, and a UDP 4500 flow without `[UNREPLIED]`.

**If it worked and then stopped:** check whether the WAN prefix rotated
(`ip -6 addr show dev eth0 scope global`) and whether the resolver files went
back to a non-DNS64 server (`cat /etc/dns_resolv_ipv4.conf`). The watchdog log
should show `radvd updated prefix=...` and `resolver -> ... (DNS64)`. Re-run
the installer if the watchdog is not enabled.

**If `conntrack -L -f ipv6 | grep 'proto=50'` shows outbound ESP with 0 reply
packets:** the phone is using a native-IPv6 ePDG that this ISP cannot route
back. Pin the hostname to a working NAT64 address in
`/etc/vowifi-ipv6.conf` (see `VOWIFI-IPV6.md` 6.8) and re-run the installer:

```sh
EPDG_OVERRIDES='070=64:ff9b::312c:befd;840=64:ff9b::312c:befd;855=64:ff9b::312c:befd;856=64:ff9b::312c:befd;861=64:ff9b::312c:befd;870=64:ff9b::312c:befd'
```

**After an ODU or gateway reboot the icon dies again:** the WAN prefix rotated
and the phone cached the old ePDG answer. After an **ODU** reboot the router
self-heals and the phone may need one airplane-mode toggle. After a **gateway**
reboot it should come back on its own; if it does not, check:

```sh
uci show dhcp.ndk | grep address     # persistent override present?
grep address= /var/etc/dnsmasq.conf.ndk
cat /tmp/vowifi-persist.log          # S99 hook ran?
ps w | grep '[v]owifi-ipv6.sh'       # exactly one watchdog?
```

If the UCI list is empty, re-run `sh scripts/09-vowifi-persist.sh`.

**If the tunnel is `[ASSURED]` but the icon is still missing:** the IPsec path
is fine; the carrier's IMS core is rejecting the registration. Check the
phone's Wi-Fi Calling setting, carrier provisioning and the ePDG hostname the
phone resolves. A weak 5 GHz link or a two-hop mesh backhaul can also make the
tunnel flap, so the icon never stays.

**Fix:** follow [`VOWIFI-IPV6.md`](VOWIFI-IPV6.md), or run the installers:

```sh
sh scripts/07-vowifi-ipv6-setup.sh
sh scripts/09-vowifi-persist.sh
```

**Rollback:**

```sh
sh scripts/08-vowifi-ipv6-rollback.sh
```

> Do not disable the IPv6 firewall or add broad `ACCEPT` rules. The fix adds one prefix-scoped rule and keeps the vendor `REJECT` in place.

**Phone never even tries (Android, a second SIM, or a tablet):** if the router
is healthy and Jio works on one phone, but another phone/SIM never registers,
check whether it sends an ePDG query at all:

```sh
tcpdump -i br-lan -n 'udp port 53 or udp port 500 or udp port 4500'
```

Toggle Wi-Fi Calling off/on during the capture. You should see a DNS query for
`epdg.epc.mnc<mnc>.mcc<mcc>.pub.3gppnetwork.org`, then UDP 500 IKE. **No DNS
query means the phone's IMS is not starting discovery** — that is not a router
problem. Check the per-SIM Wi-Fi Calling toggle (dual-SIM phones have one per
SIM), reboot the phone, install any carrier-settings update, and confirm the
carrier has provisioned VoWiFi for that number. A Wi-Fi-only tablet cannot do
VoWiFi.

If the query happens but the answer is a native `2402:...` address, the ePDG
pin for that carrier is missing (see `VOWIFI-IPV6.md` 6.8; Vi uses `mcc404`).
If the query happens and the answer is `64:ff9b::...` but there is no IKE, the
phone is not starting the IPsec tunnel; if IKE goes out with no reply, the
NAT64 target for that carrier is wrong.

**IKE goes out but the phone keeps retransmitting and never gets a reply
(Samsung / One UI):** the phone is using a **stale ePDG address cached inside
`com.sec.epdg`**. The router answer is correct, but Samsung's IMS stack ignores
the fresh DNS answer and reuses an old server pool. This was seen on a Galaxy
Tab S9 FE (SM-X516B, CSC INS): the cache held `49.44.190.242` while DNS and the
live ePDG were `49.44.190.253`, so every `IKE_SA_INIT` timed out with
`ERIS_NO_IKE_SA_INIT_RESPONSE`, and the service then throttled itself
(`ThrottleManager: TIMEOUT_ERROR`).

Confirm from the device over ADB:

```sh
adb shell logcat -d -v time | grep -E 'initiating IKE_SA|ERIS_NO_IKE_SA_INIT_RESPONSE|resetEpdgServerIpAddressAndPool'
adb shell dumpsys carrier_config | grep -E 'epdg_static_address|epdg_address'
```

If the log shows `initiating IKE_SA ... to <wrong IP>` while
`nslookup -type=AAAA <EPDG_FQDN> 127.0.0.1` on the router returns the correct
`64:ff9b::...`, clear the cached pool and force a fresh lookup:

```sh
adb shell pm clear com.sec.epdg          # clears the stale ePDG server pool
adb shell am force-stop com.sec.epdg
```

Then on the tablet: **Settings -> Connections -> Wi-Fi Calling -> toggle OFF,
then ON**. `pm clear` also resets the Wi-Fi Calling toggle to **off**, so you
must turn it back on.

On the next attempt the log should show
`resetEpdgServerIpAddressAndPool, reason=RESET_ALL`,
`Setting epdg server ip address from FQDN`, then
`initiating IKE_SA ... to 64:ff9b::312c:befd`. A full `IKE_AUTH` + ESP exchange
plus `EpdgEvent onEpdgConnected ... EpdgConnected=true` and
`onRegistered[0]: VoWifi is connected` means the tunnel is up.

A tablet reboot alone does **not** clear this cache (it lives in
`/data/data/com.sec.epdg`), which is why it looks like a carrier or router
problem. The cache is a one-time device issue, not a router setting: the
persistent DNS override already returns the correct address, so once the cache
holds the right IP it survives later reboots.

**Airplane-mode test (forces a fresh Wi-Fi-only registration):** to tell a
handover failure apart from a discovery failure, put the phone in **airplane
mode with Wi-Fi on**, then capture on the router:

```sh
tcpdump -i br-lan -n 'ether host AA:BB:CC:DD:EE:FF and (udp port 53 or udp port 500 or udp port 4500 or proto 50)'
```

A fresh WLAN registration sends `IKE_SA_INIT` directly, without the
LTE-to-Wi-Fi handover logic (`getHandoverThresholdMet: false`,
`HandoverConnectingState ... IPSEC_CONN_FAIL`). If IKE appears here but not
during normal use, the problem is handover policy on the phone, not the
network.

---

## Internet feels laggy after the VoWiFi work (slow page load, buffering, high ping)

**Symptom:** after applying and then rolling back the VoWiFi IPv6 setup, every
client feels slow: pages take long to start, video buffers, ping looks high.
A speed test still shows a healthy WAN.

**What to check (read-only):**

```sh
# 1. Is the WAN actually healthy?
ping -c 20 8.8.8.8
ping -c 10 1.1.1.1

# 2. Is DNS slow or uncached?
grep -E 'cache-size' /var/etc/dnsmasq.conf.ndk
grep -E 'cachesize' /etc/config/dhcp
time nslookup example.com 127.0.0.1
time nslookup example.com 127.0.0.1   # second run should be ~0.00s

# 3. Did the Wi-Fi tuning survive a reboot?
uci show wireless.wifi0 | grep -E 'channel|htmode'
uci show wireless.wifi1 | grep -E 'channel|htmode'
uci show wireless.ath03 | grep -E 'ssid|disabled'
iw dev ath0 info | grep -E 'channel|width'
iw dev ath1 info | grep -E 'channel|width'
```

**Root causes seen in this environment:**

1. **DNS cache disabled.** Nokia ships `option cachesize '0'`, so every lookup
   goes to the upstream resolver. With Secure DNS (AdGuard, `94.140.14.14`)
   at ~105 ms RTT, a page with 20 new domains spends ~2 s in DNS alone.
2. **Wi-Fi tuning drifted after a reboot.** `/etc/config/wireless` was
   regenerated at boot and came back with 2.4 GHz on ch6 (instead of ch11),
   `SYNCTEST` enabled, and 5 GHz saved as `HT80` (live was still 160 MHz).
   A reboot would have dropped 5 GHz to 80 MHz.
3. **Idle-phone ping is not the problem.** Pinging an idle phone from the
   router shows 60-120 ms because of Wi-Fi power save (`dtim_period=1`,
   `bintval=100`). It is not packet loss. Check `tx_xretry` instead: if it is
   not growing, the radio is clean.

**Fix 1 - enable the DNS cache (persistent):**

```sh
uci set dhcp.ndk.cachesize='1000'
uci commit dhcp
/etc/init.d/dnsmasq restart
grep cache-size /var/etc/dnsmasq.conf.ndk    # cache-size=1000
time nslookup example.com 127.0.0.1          # first ~0.1 s
time nslookup example.com 127.0.0.1          # second ~0.01 s
```

Rollback:

```sh
uci set dhcp.ndk.cachesize='0'
uci commit dhcp
/etc/init.d/dnsmasq restart
```

**Fix 2 - re-apply the saved Wi-Fi config (no radio reload):**

```sh
uci set wireless.wifi0.channel='11'
uci set wireless.wifi0.default_channel='11/20'
uci set wireless.wifi0.previous_channel='11/20'
uci set wireless.wifi0.htmode='HT20'
uci set wireless.wifi1.htmode='HT160'
uci set wireless.wifi1.channel='52'
uci set wireless.wifi1.default_channel='52/160'
uci set wireless.wifi1.previous_channel='52/160'
uci set wireless.ath03.disabled='1'
uci commit wireless

# disable the live test BSS without dropping the 5 GHz backhaul
hostapd_cli -p /var/run/hostapd-wifi0 -i ath03 disable
hostapd_cli -p /var/run/hostapd-wifi0 -i ath03 status   # state=DISABLED
```

The saved 2.4 GHz channel only takes effect on the next `wifi reload` or
reboot. Do **not** run `wifi reload` over the wireless backhaul unless you
have a second path to the gateway.

**If it is still slow:**

- Check the client RSSI. `-74 dBm` on 160 MHz is usable but weak; move the
  client or node closer, or fall back to 80 MHz.
- Check the backhaul: `wlanconfig ath15 list` and `iw dev ath16 link` on the
  node. A two-hop chain halves the airtime. Ethernet backhaul is the real fix.
- Check `conntrack -L | grep -E 'dport=(500|4500)'`. An `UNREPLIED` IKE flow
  means a phone is retrying a dead IPv4 ePDG. Toggle Wi-Fi Calling or reboot
  the phone to clear it.

---

## Wi-Fi is fast, Ethernet is slow

**Symptom:** ~80-100 Mbps over Wi-Fi, ~20-24 Mbps over Ethernet.

**Cause:** the client's Ethernet adapter. In the test device a USB Ethernet adapter negotiated 100 Mbps but delivered only ~24 Mbps.

**Fix:**

1. Test the adapter on another machine.
2. Try a different USB port (USB 2 vs USB 3).
3. Replace the adapter or use the built-in Ethernet port.
4. Confirm the link speed:

   ```powershell
   Get-NetAdapter | Select-Object Name, LinkSpeed, Status
   ```

Do not blame the mesh until the adapter is ruled out.

---

## Low throughput but strong signal

Check in this order:

1. **Band and width** on the client:

   ```sh
   iw dev wlan0 link
   ```

   Look for 5 GHz, 80/160 MHz, 2x2, HE/VHT.

2. **Backhaul rate**:

   ```sh
   wlanconfig ath15 list
   ```

   If the peer is at a low PHY rate or high retries, the mesh hop is the bottleneck.

3. **Airtime** — are legacy 2.4 GHz clients busy? `wlanconfig ath0 list`.

4. **CPU** — `top`, `uptime`. NSS offload should keep CPU low for forwarding.

5. **WAN** — test with a LAN `iperf3` server to separate Wi-Fi from ISP.

---

## Bufferbloat got worse after enabling something

SQM was intentionally not enabled because bufferbloat was already A+. If you added SQM or a shaper, remove it:

```sh
opkg remove sqm-scripts luci-app-sqm
/etc/init.d/sqm stop
/etc/init.d/sqm disable
```

Then re-test idle and loaded latency.

---

## Nothing works / need a full reset

1. Restore the config backup.
2. Reboot.
3. If the web UI is unreachable, use failsafe mode and `firstboot`, then restore the backup.

Never publish a backup tar: it contains SSIDs, PSKs and MAC addresses.

---

## Wi-Fi 6 is enabled in UCI but `ieee80211ax=0` after a reboot

`hwmode='11axg'`/`'11axa'` in `/etc/config/wireless` is not the real source of
truth on this firmware. `/etc/config/wireless` is regenerated from the vendor
TR-069 data model at boot, so if `WLANConfiguration.N.Standard` lacks `ax`
the radio drops back to 802.11ac/n.

Check both layers:

```sh
uci -q get wireless.wifi0.hwmode          # 11axg
cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.1.Standard
grep '^ieee80211ax=' /var/run/hostapd-ath0.conf
```

If UCI says `11axg` but the DM DB returns `b,g,n`, fix the DM DB:

```sh
for i in 1 2 3 4;   do cfgcli -s InternetGatewayDevice.LANDevice.1.WLANConfiguration.$i.Standard b,g,n,ax; done
for i in 5 6 7 8 9 10; do cfgcli -s InternetGatewayDevice.LANDevice.1.WLANConfiguration.$i.Standard a,n,ac,ax; done
```

`cfgcli -s` writes the DM database and (re)starts the radios. Expect a short
outage. Re-check `ieee80211ax=1` afterwards.

## 802.11r looks configured but `wpa_key_mgmt` has no `FT-PSK`

There is **no** `ieee80211r=1` line in the generated hostapd config. FT is
proven by `FT-PSK`/`FT-SAE` in `wpa_key_mgmt` plus a mobility domain:

```sh
grep -E '^(wpa_key_mgmt|mobility_domain|ft_over_ds|ft_psk_generate_local|bss_transition)=' \
  /var/run/hostapd-ath0.conf /var/run/hostapd-ath1.conf /var/run/hostapd-ath11.conf
```

Missing FT usually means one of:

- the UCI change was made but `wifi reload`/`reboot` never ran;
- the VAP is a backhaul VAP (`ath14`/`ath15`) — do not add FT there;
- `ieee80211r` was set without a `mobility_domain`;
- `ft_psk_generate_local=1` is missing and there are no `r0kh`/`r1kh` lines.

`mobility_domain` must be identical on every AP, otherwise a client will not
roam with FT.

## Default SSID is WPA3-only on one AP and mixed on another

Live hostapd mapping on this firmware:

| `WLAN6.BeaconType` | `wpa_key_mgmt` | `ieee80211w` |
|---|---|---|
| `WPA3` | `FT-SAE SAE` | `2` (required) |
| `11iandWPA3` | `WPA-PSK FT-PSK FT-SAE SAE` | `1` (optional) |
| `11i` | `WPA-PSK FT-PSK` | `0` |

WPA2-only clients silently fail on the `WPA3` AP. Run the same mode
everywhere; `11iandWPA3` is the safe default. The UCI side matters too:
`wireless.ath11.encryption` must be `psk2+ccmp` with `sae='1'` (not `ccmp`).

## Channel and MAC-filter drift after a node reboot

On mesh nodes the local controller/TR-069 path can rewrite these at boot:

- `WLANConfiguration.1..N.Channel` (node comes back on ch1 or ch6);
- `WLAN6.BeaconType` (node may go back to `11iandWPA3` or `WPA3`);
- an empty `macfilter_enable='1'` + `macfilter='deny'` pair on `ath0`/`ath1`.

An empty deny list is harmless — clients still associate — but it is noise.
After any reboot compare all layers:

```sh
iw dev ath0 info | grep channel
cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.1.Channel
uci -q get wireless.wifi0.channel
uci -q get wireless.ath0.macfilter_enable
```

Re-apply with `cfgcli -s ...Channel 11` (2.4 GHz) and
`uci set wireless.ath0.macfilter_enable='0'; uci set wireless.ath0.macfilter='allow'; uci commit wireless`.
`/etc/config` is persisted via `/configs/overlay`, but `/etc` itself is
tmpfs, so anything written elsewhere in `/etc` does not survive.

If the drift keeps coming back, re-apply it from a persistent boot hook
rather than fighting the controller.

## A node blinks and drops off the mesh after a reboot

Symptom: one node's LED keeps blinking, its IP does not answer (or answers with
heavy loss), while the other nodes are fine. On the gateway it looks partly
attached: the node's LAN MAC may appear in `br-lan`/ARP, and its DHCP DISCOVER
shows up in the kernel log as `DOS_DROP IN=nva1 ... DPT=67`.

Things that cause this on this firmware, in order of likelihood:

1. **Too many radio restarts.** Every `cfgcli -s ...Channel/Standard/BeaconType`
   and every `wifi reload` tears the backhaul down. A node that is mid-onboard
   stays half-joined. Wait 2-3 minutes without touching anything; if it is still
   blinking, power-cycle that node only.
2. **Weak backhaul.** A node that is far from its parent shows up in
   `wlanconfig ath15 list` but pings with loss. Move it closer, or let it hop
   through another node.
3. **DFS channel.** The controller can move the 5 GHz backhaul to a DFS channel
   (e.g. 52 at 160 MHz). Radar detection then drops the link at random.
   `logread | grep -i dfs` shows `Skip CAC on NON-DFS chan` when CAC is skipped;
   a real radar hit logs a channel switch. If you see repeated drops, pin the
   5 GHz to a non-DFS 80 MHz channel (36 or 149) on the gateway and let the
   nodes follow.
4. **Management rules above the vendor DROPs** (see the ebtables note in the
   app-wsfix repo). The node is fine but unreachable from the SSIDs.

Do not run `firstboot` to "fix" a blinking node. Power-cycle it, and re-onboard
it from the Nokia app only if it stays in pairing mode.

### A node that "does not connect wirelessly"

A node with an Ethernet cable plugged in is a **wired** node by design: the mesh
agent keeps the wireless uplink (`ath16`) disabled so the two paths cannot form
a loop. That is correct, not a fault - but it means "wireless" tests on that node
are meaningless. Check the wired state first:

```sh
cat /sys/class/net/eth0/carrier          # 1 = cable with link
uci -q get wireless.ath16.disabled       # 1 = wireless uplink intentionally off
uci -q get wireless.ath16.network        # 'lan' when wired, 'backhaul' when wireless
iw dev ath16 link                        # only exists when the uplink is on
```

To turn a wired node into a wireless one, unplug the cable and enable the uplink:

```sh
uci set wireless.ath16.disabled='0'
uci set wireless.ath16.network='backhaul'
uci commit wireless
wifi reload
```

`/etc/config` is a symlink into `/configs/overlay`, so this survives a reboot.
After the reload `iw dev ath16 link` must name the parent's `ath15` BSSID and a
5 GHz frequency; the parent's `wlanconfig ath15 list` then shows the node's
`ath16` MAC. Keep the cable out - re-plugging it makes the agent go back to the
wired backhaul.

## A phone does not switch to the node you are standing next to

Symptom: you walk from one IDU to the next and the phone stays on the old one:
signal drops to one bar, a video call stutters, but the phone only moves when
you toggle Wi-Fi. This is a *client* decision - 802.11r/11k/11v being on does
not force it.

Check first that the AP side is right:

```sh
# every unit: FT + 11k + 11v live
for v in ath0 ath1 ath11; do
  printf '%s: ' "$v"
  grep -E '^(wpa_key_mgmt|mobility_domain|bss_transition|rrm_neighbor_report)=' /var/run/hostapd-$v.conf | tr '\n' ' '
  echo
done
```

If those are fine, install the roaming assistant (`scripts/roam_steer.sh`,
see Step 7.5 in the README). It watches each client's RSSI and, when a client
stays below -78 dBm for three minutes, sends an 802.11v BSS Transition
Management request. Android 11+ and iOS 14+ honour it and move; older clients
ignore it, so nothing breaks.

Things to verify when it still does not move:

1. `sh /configs/wsfix/roam_steer.sh -n -v` lists the client with its current
   RSSI. A client that is *not* listed is on another unit - that unit steers it.
2. `cat /logs/roam_steer.log` shows `btm ... rc=0`. `rc` other than 0 means
   hostapd_cli could not reach the control socket (check the `-p` directory
   with `grep ctrl_interface /var/run/hostapd-ath1.conf`).
3. The phone is on the **same SSID** as the other units. A phone on a 5 GHz-only
   SSID cannot move to a unit whose 5 GHz radio is down, and a phone on a 2.4
   GHz SSID with 30 dBm coverage has little reason to leave.
4. 2.4 GHz at 100 % (30 dBm) covers the whole house, so 5 GHz never wins.
   Lower it with `cfgcli -s ...WLANConfiguration.1.TransmitPower 50` (and the
   same for the other 2.4 GHz entries) if 5 GHz coverage is good everywhere.
5. A phone that comes back to the same AP right after a request is left alone
   for 30 minutes (`ROAM_BAN`). That is intentional: at the edge of the house
   there may be no better AP.

Never steer the mesh itself: the backhaul VAPs (`ath14`-`ath16`) are skipped by
the script, and node MACs should go into `/configs/wsfix/roam_skip`.

## Diagnostic commands worth saving

```sh
# One-shot snapshot
{
  date
  uname -a
  iw dev
  iwinfo
  ip -br addr
  ip route
  uci show wireless | sed -E "s/(key|password|passphrase|psk|sae_password)='[^']*'/\1='***'/g"
  wlanconfig ath15 list
  wlanconfig ath1 list
  wlanconfig ath0 list
  logread | tail -50
} > /tmp/snapshot.txt
```

Redact `/tmp/snapshot.txt` before sharing it.
