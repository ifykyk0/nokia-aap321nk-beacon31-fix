# Diagnostics — the read-only scripts used during the work

All of these are safe: they read state and print it. None of them changes a
radio, an SSID, a channel or a firewall rule. Copy one to `/tmp` on a unit and
run it with `sh`.

```powershell
scp -O .\diagnostics\lag_diag.sh root@192.168.1.1:/tmp/lag_diag.sh
ssh root@192.168.1.1 "sh /tmp/lag_diag.sh"
```

| Script | Answers |
|---|---|
| `lag_diag.sh` | is the lag the WAN, DNS, or the Wi-Fi? One shot per unit. |
| `iphone_diag.sh` | which VAP is one client on, at what rate/RSSI, and was it steered? |
| `widths.sh` | every client on this unit with its negotiated `IEEE80211_MODE_*` |
| `st52.sh` | channel, width, txpower, `cfgcli` channel, backhaul signal |
| `topo2.sh` | backhaul peer, RSSI, negotiated rate, load average |
| `ch52_final.sh` | apply ch52 and wait until 160 MHz is really up (fallback to ch36) |
| `dhcp_check.sh` | leases, pool size, radvd, IPv6 routes |
| `v6.sh` | IPv6 prefix / neighbour sanity after a prefix rotation |

## lag_diag.sh

The first script to run when "the network is laggy". It separates the three
paths that can each add latency:

```text
-- first hop (ISP router)      ping -c 20
-- internet                    ping -c 20 8.8.8.8
-- path                        traceroute -n -q 1 -m 6
-- dns via dnsmasq (3x)        per-lookup ms
-- dns direct 8.8.8.8          per-lookup ms
-- conntrack                   entry count
-- wan errors                  /proc/net/dev for eth0
-- 5g survey                   iw dev ath11 survey
-- wifi retries                wlanconfig ath11 list (rate/RSSI/mode)
```

How to read it: if `first hop` is ~1 ms and `internet` is ~55 ms with 0% loss,
the remaining ping is the ISP. If `dns via dnsmasq` is 40–120 ms while direct is
the same, the cache is not being used. If the wifi rows show low rates at good
RSSI, look at `athstats` retries and at TX power.

## iphone_diag.sh

For a single client (edit `<CLIENT_MAC>` at the top): every VAP it appears on,
TX/RX rate, RSSI, PHY mode, the backhaul state, the last BTM entries for it in
`/logs/roam_steer.log`, and the radio's channel/width. This is the script that
showed an iPhone sitting at `-73` and `-79` dBm being steered twice — the reason
the thresholds were relaxed.

## widths.sh

`wlanconfig athX list` gives rate/RSSI but the width is buried in the mode
token. This prints one row per client per VAP with `tx`, `rx`, `rssi` and the
`IEEE80211_MODE_*` token, which maps directly:

```text
IEEE80211_MODE_11AXA_HE160   -> 160 MHz, 11ax
IEEE80211_MODE_11AXA_HE80    ->  80 MHz, 11ax
IEEE80211_MODE_11AC_VHT160   -> 160 MHz, 11ac
IEEE80211_MODE_11NG_HT20     ->  20 MHz, 11n (2.4 GHz)
```

If you need one number that cannot be argued with, use `apstats -s -m <mac>`
and read `Band Width`.

## st52.sh / topo2.sh

`st52.sh` is the "is the final state still there?" check: channel, width,
txpower, `cfgcli` channel and backhaul RSSI, in five lines. `topo2.sh` adds the
backhaul peer and the load average, which is what tells you whether a node is
slow because of its uplink or because of its CPU.

## ch52_final.sh

Applies ch52 to `WLANConfiguration.5..10` plus `uci`, then polls `iw dev ath11
info` for up to 2 minutes. If ch52 does not come up as 160 MHz it falls back to
ch36 and says so in `/logs/ch52-final.log`. This exists because a DFS channel
change is not instant: the radio restarts and the backhaul has to re-form.

## dhcp_check.sh / v6.sh

Written for the IPv6/NAT64 work (`wifi-optimization/docs/VOWIFI-IPV6.md`).
`dhcp_check.sh` prints the lease table and the radvd config; `v6.sh` counts
neighbours on the old and new prefix and pings a global IPv6 address from the
router. Useful whenever a client "has IPv6" but nothing works.
