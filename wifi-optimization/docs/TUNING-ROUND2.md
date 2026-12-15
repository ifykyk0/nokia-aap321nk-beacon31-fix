# Tuning round 2 - throughput, topology and config persistence

Second measurement round on the same Nokia `AAP321NK` gateway and two mesh
nodes. This round did **not** change channels or widths. It measured the
current setup, verified that the saved config matches the live state, and
fixed the drift it found.

All values are from one home environment. Treat them as a sanity check, not as
a guarantee. Your airtime, neighbours and client adapter will change the
numbers.

---

## 1. Test setup

| Item | Value |
|---|---|
| Gateway | `AAP321NK`, IPQ50xx, OpenWrt 19.07-SNAPSHOT |
| Nodes | 2 mesh nodes, wireless backhaul |
| Backhaul | 5 GHz, 160 MHz, ch52, `IEEE80211_MODE_11AXA_HE160` |
| Client | Windows laptop, 2x2 Wi-Fi 5 adapter (160 MHz capable) |
| Client link | 5 GHz ch52, 160 MHz, 1733/1404 Mbps, about -27 dBm |
| Tool | `iperf3` 3.7 on the routers, `iperf3` 3.22 on the PC |

`iperf3` was installed by hand on the gateway and on the reachable node
because the `19.07-SNAPSHOT` opkg feeds are gone. The package from the
`19.07.10` archive works:

```sh
# on the PC
curl -LO https://archive.openwrt.org/releases/19.07.10/packages/arm_cortex-a7_neon-vfpv4/base/iperf3_3.7-1_arm_cortex-a7_neon-vfpv4.ipk
scp -O iperf3_3.7-1_arm_cortex-a7_neon-vfpv4.ipk root@<gateway>:/tmp/iperf3.ipk

# on the router
opkg install /tmp/iperf3.ipk
```

> `scp` needs `-O` on this firmware. The router has no `sftp-server`, so the
> default SFTP mode fails with `subsystem request failed`.

The vendor firewall only allows 22/23/80/443 on the LAN. To run a test server
you need a temporary rule, and you must remove it afterwards:

```sh
# temporary, test only
iptables -I INPUT_LAN_ACCESS 1 -i br+ -p tcp --dport 5201 -j ACCEPT

# start the server (IPv4 only, otherwise it may bind to :::5201)
iperf3 -s -D -4 -p 5201

# ... run the tests ...

# cleanup
pkill iperf3
iptables -D INPUT_LAN_ACCESS -i br+ -p tcp --dport 5201 -j ACCEPT
```

If the server binds to `:::5201`, an IPv4 client gets a connection timeout even
though the port looks open. Always start it with `-4`.

---

## 2. Throughput baseline

One stream and four parallel streams, 10 s each, TCP. "Upload" is PC to
router, "download" is router to PC.

### Gateway (one wireless hop)

| Test | Bitrate |
|---|---|
| 1 stream upload | 207-225 Mbps |
| 1 stream download | 159-169 Mbps |
| 4 stream upload | about 271 Mbps |
| 4 stream download | about 206 Mbps |

### Reachable node (two wireless hops, through the other node)

| Test | Bitrate |
|---|---|
| 1 stream upload | about 129 Mbps |
| 1 stream download | 175-200 Mbps |
| 4 stream upload | about 328 Mbps |
| 4 stream download, first 10 s run | about 38 Mbps (collapsed) |
| 4 stream download, 20 s re-test | about 195 Mbps |

The first 4-stream reverse run on the two-hop node collapsed. A longer run was
stable, so this was a slow ramp / queue build-up, not a hard failure. It is
still a warning: a two-hop wireless path has half the airtime of a one-hop
path, and reverse direction is the weaker side.

### CPU during the test

Sampled while a 20 s test was running:

```text
CPU:  10% usr  43% sys  10% idle  30% sirq
iperf3 -s ... 11% CPU
```

The router is **not** CPU-bound here. Most of the cost is softirq from
forwarding. A faster client or wired backhaul would raise throughput before
the CPU saturates.

---

## 3. Topology: the mesh is in control, and it formed a chain

The mesh controller picks the parent. It is not a fixed star.

Gateway side:

```sh
wlanconfig ath15 list
```

Observed one backhaul peer at about -71 dBm, 720/864 Mbps,
`IEEE80211_MODE_11AXA_HE160`.

On the reachable node:

```sh
iw dev ath16 link
```

Observed:

```text
Connected to <PARENT_BSSID> (on ath16)
	freq: 5260
	signal: -61 dBm
	rx bitrate: 3878.8 MBit/s
	tx bitrate: 4329.6 MBit/s
```

The parent BSSID is the **other node**, not the gateway. So the live path was:

```text
Gateway  <-- 5 GHz -->  Node A  <-- 5 GHz -->  Node B
```

That explains the two-hop numbers above. In an earlier round both nodes were
direct to the gateway (star); after a reboot the controller re-formed a chain.

> Do **not** force a parent BSSID on a remote node unless you have physical
> access. If the forced parent disappears, the node drops off the mesh and you
> lose remote management.

Ethernet backhaul is the real fix for a two-hop path. It removes the second
wireless hop and gives the full airtime back to clients.

---

## 4. Config drift found

The live radios were correct, but the saved UCI config was not. After the next
reboot the device could have come up different.

| Device | Setting | Saved (UCI) | Live | Risk |
|---|---|---|---|---|
| Gateway | 5 GHz width | `HT80` | 160 MHz | reboot would drop to 80 MHz |
| Gateway | default/previous channel | not `52/160` | 52 / 160 MHz | recovery path could pick another width |
| Node | default/previous channel | not `52/160` | 52 / 160 MHz | same |
| Node | 2.4 GHz default/previous channel | `6/20` | ch11 / 20 MHz | reboot could move 2.4 GHz back to ch6 |
| Node | main SSID `hidden` | `1` | visible | reboot would hide the main SSID |
| Node | MAC filter | `deny`, enabled, empty list | no filtering | confusing state, possible lockout risk |
| Node | band steering | disabled | no process | clients not steered to 5 GHz |

An empty deny list does not block anyone, but it is a trap: the moment someone
adds a MAC, every other client is denied. It was disabled.

---

## 5. Fixes applied (config only, no radio reload)

### Gateway

```sh
uci set wireless.wifi1.htmode='HT160'
uci set wireless.wifi1.default_channel='52/160'
uci set wireless.wifi1.previous_channel='52/160'
uci commit wireless
```

Verify without touching the radio:

```sh
uci show wireless.wifi1 | grep -E 'channel|htmode'
iw dev ath1 info | grep -E 'channel|width'
```

### Reachable node

```sh
uci set wireless.wifi1.default_channel='52/160'
uci set wireless.wifi1.previous_channel='52/160'
uci set wireless.wifi0.default_channel='11/20'
uci set wireless.wifi0.previous_channel='11/20'
uci set wireless.ath0.hidden='0'
uci set wireless.ath1.hidden='0'
uci set wireless.ath0.macfilter_enable='0'
uci set wireless.ath1.macfilter_enable='0'
uci set wireless.ath11.macfilter_enable='0'
uci commit wireless

uci set ssid-steering.global.enable='1'
uci commit ssid-steering
/etc/init.d/ssid_steering restart
```

Verify:

```sh
uci show wireless.wifi1 | grep -E 'channel|htmode'
uci show wireless.wifi0 | grep -E 'channel|htmode'
uci show wireless.ath0 | grep hidden
uci show wireless.ath1 | grep hidden
uci get ssid-steering.global.enable
ps w | grep -i ssidsteer | grep -v grep
iw dev ath1 info | grep -E 'channel|width'
```

Band steering writes `/etc/config/ssid-steering.conf` on start. Both devices
ended with the same mapping:

```text
private=ath0
public=ath1
```

> `uci commit` only saves the config. It does **not** change the live radio.
> That is deliberate here: `wifi reload` takes 60-120 s and drops the 5 GHz
> backhaul, so the live state was left alone. The saved config is now correct
> for the next boot.

---

## 6. Verification after the fixes

The client link did not regress:

```text
Band: 5 GHz, Channel 52, 160 MHz
Receive/Transmit: 1733/1404 Mbps
RSSI: -27 dBm
```

Throughput after the fixes:

| Test | Bitrate |
|---|---|
| Gateway 1 stream upload | about 225 Mbps |
| Gateway 1 stream download | about 169 Mbps |
| Two-hop node 1 stream download, 20 s | about 200 Mbps |
| Two-hop node 4 stream download, 20 s | about 195 Mbps |

No DFS/radar events in the logs. ch52 stayed clean for the whole round.

The new read-only drift checker reports no drift on both reachable devices:

```sh
sh scripts/06-check-drift.sh
# RESULT: no drift found
```

> The live hidden flag cannot be queried reliably on this firmware.
> `hostapd_cli get` / `get_config` return `FAIL`, and
> `/var/run/hostapd-*.conf` is written at boot and can be stale. Confirm with a
> scan from another device instead. In this round a scan showed both main
> SSIDs visible while the saved config said `hidden=1`, so the UCI value was
> the real problem.

---

## 7. What is still open

1. **Test SSID on the unreachable node.** The third node still broadcasts the
   test SSID on 2.4 GHz ch11. Its SSH was intentionally left alone, so it was
   not changed. Disable it from that node's own UI or with physical access.
2. **Two-hop backhaul.** The chain costs about half the throughput on the far
   node. Run Ethernet to at least one node when the cable is available, then
   re-run the same tests.
3. **4-stream reverse ramp.** A short reverse test on the far node can start
   very low. Use 20 s or longer before judging it.
4. **Default Nokia SSID.** It is still enabled by choice. Disabling it removes
   a little beacon airtime, but it is not a speed fix.
5. **80 MHz vs 160 MHz.** Not tested as a fallback because there were no radar
   events. If DFS starts causing drops, use the fallback in
   [`CHANGES.md`](CHANGES.md) section 5 and measure again.

---

## 8. Reproduce the test

```sh
# 1. client link
netsh wlan show interfaces        # Windows
iw dev wlan0 link                 # Linux

# 2. topology
wlanconfig ath15 list             # on the gateway
iw dev ath16 link                 # on the node

# 3. temporary server + firewall rule, then:
iperf3 -c <gateway> -p 5201 -4 -t 10
iperf3 -c <gateway> -p 5201 -4 -t 10 -R
iperf3 -c <gateway> -p 5201 -4 -t 10 -P 4
iperf3 -c <gateway> -p 5201 -4 -t 10 -P 4 -R

# 4. cleanup
pkill iperf3
iptables -D INPUT_LAN_ACCESS -i br+ -p tcp --dport 5201 -j ACCEPT
```

Run the same set against the node IP to see the two-hop penalty. Keep the
temporary firewall rule only for the duration of the test.
