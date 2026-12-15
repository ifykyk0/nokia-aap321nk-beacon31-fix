# Audit: what to check before changing anything

Everything here is **read-only**. Run it first, save the output locally, and redact before sharing.

Test environment: Nokia AAP321NK gateway + two AAP321NK mesh nodes, OpenWrt 19.07-SNAPSHOT r268, kernel 5.4.213, Qualcomm `qcawifi`.

---

## 1. System and firmware

```sh
uname -a
cat /etc/openwrt_release
free
uptime
cat /proc/cpuinfo | grep -E "model name|processor" | head
```

What to note:

- CPU cores and idle percentage
- RAM headroom
- load average

Test device observed: 2 cores, ~430 MB RAM, load ~2.0-2.75 but ~73% idle. High load with high idle is typically I/O wait or a polling driver, not a real CPU ceiling.

---

## 2. Radios and interfaces

```sh
iw dev
iwinfo
ip -br addr
ip route show default
```

Map the names before touching anything:

| Name | Role in test device |
|---|---|
| `wifi0` | 2.4 GHz radio (UCI) |
| `wifi1` | 5 GHz radio (UCI) |
| `ath0` | 2.4 GHz AP VAP |
| `ath1` | 5 GHz AP VAP |
| `ath01` | 2.4 GHz secondary/test VAP |
| `ath03` | gateway test/guest VAP |
| `ath15` | 5 GHz mesh backhaul VAP |
| `phy3` | 5 GHz PHY |

> These are examples. Your VAP numbering can differ. Always confirm with `iw dev` and `uci show wireless`.

---

## 3. Wireless configuration (passwords masked)

```sh
uci show wireless | sed -E "s/(key|password|passphrase|psk|sae_password)='[^']*'/\1='***'/g"
```

Look for:

- Which radio is on which band
- `channel`, `htmode`, `default_channel`
- `disabled` on any VAP
- `rrm` (802.11k) on the AP VAPs
- mesh/backhaul settings on `ath15`

---

## 4. Live hostapd configuration

```sh
for f in /var/run/hostapd-*.conf; do
  echo "===== $f ====="
  grep -vE "^(wpa_passphrase|sae_password|wpa_psk|wpa_psk_file)=" "$f"
done
```

The live config shows what the driver actually received, which can differ from UCI. Especially check:

- `ieee80211ax`
- `ieee80211ac`
- `ht_capab` / `vht_capab` / `he_*`
- `channel` and width
- `rrm_neighbor_report`

---

## 5. 5 GHz HE capabilities

```sh
iw phy phy3 info | sed -n '/HE PHY Capabilities/,/HE RX MCS/p'
iw phy phy3 info | grep -iE "beamform|MU-MIMO|OFDMA|TWT|BSS color|HE160"
```

Test device findings:

- `SU Beamformer`, `SU Beamformee`
- `Full Bandwidth UL MU-MIMO`
- **No** `MU Beamformer` -> no DL MU-MIMO
- `HE160` supported
- `TWT Responder` supported

That means enabling DL MU-MIMO options would be pointless on this hardware.

---

## 6. Regulatory domain

```sh
iw reg get
```

Confirm:

- The 5 GHz channel you want is allowed
- DFS channels are permitted if you use ch52
- Transmit power limits per band

---

## 7. Backhaul and clients (Qualcomm `wlanconfig`)

```sh
wlanconfig ath15 list    # mesh backhaul peers
wlanconfig ath1 list     # 5 GHz clients
wlanconfig ath0 list     # 2.4 GHz clients
```

For each peer, note:

- RSSI
- TX/RX PHY rate
- `IEEE80211_MODE_*` (for example `11AXA_HE160`)
- `MU capable: Yes/No`
- `NSS`

Test device backhaul:

- Node A: -72 dBm, 864/864 Mbps, 2x2 HE160
- Node B: -75 dBm, 576/432 Mbps, 2x2 HE160
- Both reported `MU capable: No`

---

## 8. Bridge and backhaul VLAN

```sh
bridge fdb show | grep ath15.10
brctl showmacs br-lan
```

Use this to prove the topology:

- **Chain:** gateway -> node A -> node B
- **Star:** gateway -> node A and gateway -> node B

The backhaul VLAN (`ath15.10` in the test device) shows which node MAC is learned on which port.

---

## 9. WAN, offload and QoS

```sh
ip link show eth0
tc qdisc show
tc class show dev eth0
lsmod | grep -Ei "nss|ecm|nf_flow"
opkg list-installed | grep -Ei "sqm|iperf|cake"
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
```

Test device findings:

- WAN `192.0.0.2/27` behind `192.0.0.1` -> double NAT
- MTU 1440
- `nsshtb`, `ecm`, `nf_flow_table_hw` loaded -> vendor offload active
- `nsshtb` rate 0 -> no active shaper
- No SQM installed

---

## 10. DNS

```sh
cat /tmp/resolv.conf.d/resolv.conf.auto
nslookup example.com
```

Test device used AdGuard DNS. No change needed.

---

## 11. Idle and loaded latency

```sh
# Idle
ping -c 10 1.1.1.1

# Loaded: start a large download/upload in another terminal, then
ping -c 20 1.1.1.1
```

Test device:

- Idle: 42 ms average
- Loaded: 41 ms average, 51 ms max

That is A+ bufferbloat. SQM was not needed.

---

## 12. Client-side check

Windows:

```powershell
netsh wlan show interfaces
```

Linux:

```sh
iw dev wlan0 link
```

Test client ended on 5 GHz ch52, 1170/1733 Mbps, -26 dBm, ~80-100 Mbps throughput.

> If Ethernet is slow but Wi-Fi is fast, test the client's Ethernet adapter. In the test device the USB Ethernet adapter negotiated 100 Mbps but delivered only ~24 Mbps.

---

## Redaction checklist

Before publishing any audit output, remove:

- [ ] SSIDs
- [ ] Wi-Fi passwords / PSKs
- [ ] MAC addresses
- [ ] Serial numbers
- [ ] Public IP addresses
- [ ] Personal names, emails, phone numbers
- [ ] Any credential or token

Use the placeholders from [`SANITIZATION.md`](SANITIZATION.md).
