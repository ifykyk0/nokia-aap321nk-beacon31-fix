# Changes: what was changed and why

Applied on 2026-12-04 to 2026-12-05 to an AAP321NK gateway + two mesh nodes. Every change is reversible; see [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md) and `scripts/99-rollback.sh`.

> Values like `ath0`, `ath1`, `ath03`, `ath01`, `wifi0`, `wifi1` are examples from the test device. Confirm yours first.

---

## Summary

| # | Change | Scope | Risk |
|---|---|---|---|
| 1 | Enable band steering | Gateway `ssid-steering` | Low |
| 2 | 2.4 GHz channel 1 -> 11 | Gateway `wifi0` | Low |
| 3 | Disable test SSID | Gateway `ath03` | Low |
| 4 | Disable test SSID (live BSS) | Node `ath01` | Low |
| 5 | Keep 5 GHz ch52 / 160 MHz | Gateway + nodes | None (no change) |
| 6 | Keep main SSID and default Nokia SSID | All | None (no change) |
| 7 | No SQM, no MU-MIMO, no TWT | All | None (intentional) |
| 8 | Wi-Fi Calling over IPv6 (proxy NDP + DNS DNAT) | Gateway | Medium |
| 9 | Enable DNS cache (`cachesize 0 -> 1000`) | Gateway `dhcp` | Low |
| 10 | Re-apply saved Wi-Fi config + disable test SSID | Gateway `wireless` | Low |

---

## 1. Band steering

### Why

The test client was connecting on 2.4 GHz even when 5 GHz was much stronger and faster. Nokia ships `ssid-steering` but it was disabled.

### Command

```sh
uci set ssid-steering.global.enable='1'
uci set ssid-steering.global.private_vaps='ath0'
uci set ssid-steering.global.public_vaps='ath1'
uci commit ssid-steering
/etc/init.d/ssid_steering restart
```

`private_vaps` = 2.4 GHz VAP, `public_vaps` = 5 GHz VAP in the test device. Confirm with `uci show wireless`.

### Verify

```sh
ps w | grep -i ssidsteer | grep -v grep
cat /etc/config/ssid-steering
```

Expected: the `ssidsteering` process is running and `private=ath0`, `public=ath1`.

### Rollback

```sh
uci set ssid-steering.global.enable='0'
uci commit ssid-steering
/etc/init.d/ssid_steering stop
```

---

## 2. 2.4 GHz channel 1 -> 11

### Why

The gateway was configured for channel 6 but was actually running on channel 1, and both mesh nodes were also on channel 1. Moving the gateway to 11 gives separation from neighbouring 2.4 GHz networks and from the nodes if the controller keeps them on 1/6.

### Command

```sh
uci set wireless.wifi0.channel='11'
uci set wireless.wifi0.default_channel='11/20'
uci set wireless.wifi0.previous_channel='11/20'
uci commit wireless
wifi reload
```

`wifi reload` takes **60-120 seconds** and reloads all radios. The 5 GHz backhaul drops briefly; SSH may time out and then reconnect.

### Verify

```sh
iw dev ath0 info
```

Expected: `channel 11`, width 20 MHz.

On each node:

```sh
iw dev ath0 info
```

The mesh controller may move nodes to follow the gateway. Check before relying on a staggered plan.

### Rollback

```sh
uci set wireless.wifi0.channel='6'
uci set wireless.wifi0.default_channel='6/20'
uci set wireless.wifi0.previous_channel='6/20'
uci commit wireless
wifi reload
```

---

## 3. Disable the test SSID on the gateway

### Why

A test SSID with a weak password was broadcasting. It was not needed and it adds beacons/airtime and an attack surface.

### Command

```sh
uci set wireless.ath03.disabled='1'
uci commit wireless
wifi reload
```

### Verify

```sh
uci get wireless.ath03.disabled
hostapd_cli -p /var/run/hostapd-wifi0 -i ath03 status
```

Expected: `1` and `state=DISABLED` (or the BSS no longer listed).

### Rollback

```sh
uci set wireless.ath03.disabled='0'
uci commit wireless
wifi reload
```

---

## 4. Disable the test SSID on a node without a full reload

### Why

A full `wifi reload` on a mesh node can drop the backhaul and the whole mesh. Disabling the BSS directly through hostapd avoids that.

### Command

```sh
uci set wireless.ath01.disabled='1'
uci commit wireless
hostapd_cli -p /var/run/hostapd-wifi0 -i ath01 disable
```

### Verify

```sh
hostapd_cli -p /var/run/hostapd-wifi0 -i ath01 status
```

Expected: `state=DISABLED`.

If the socket path is different:

```sh
find /var/run -maxdepth 2 -name "ath01"
```

Then pass that directory to `-p`.

### Rollback

```sh
uci set wireless.ath01.disabled='0'
uci commit wireless
hostapd_cli -p /var/run/hostapd-wifi0 -i ath01 enable
```

> A node without SSH access cannot be changed remotely. In the test device the third node was left with the test SSID enabled because its SSH was intentionally left alone.

---

## 5. 5 GHz kept at ch52 / 160 MHz

### Why

The backhaul negotiated 2x2 HE160 at 864/864 Mbps (node A) and 576/432 Mbps (node B). That is the best available peak throughput, and 160 MHz on ch52 gave the fastest client link (1170/1733 Mbps).

### Decision

No change. Keep it unless DFS radar events cause drops.

### Fallback if DFS is a problem

```sh
uci set wireless.wifi1.channel='149'
uci set wireless.wifi1.htmode='HT80'
uci set wireless.wifi1.default_channel='149/80'
uci set wireless.wifi1.previous_channel='149/80'
uci commit wireless
wifi reload
```

> Changing the 5 GHz channel on the gateway can break the wireless backhaul if the nodes do not follow. Have physical access or a rollback path ready.

---

## 6. Main SSID and default Nokia SSID kept

Per user choice:

- The main SSID stays enabled on both bands.
- The default Nokia SSID (`NOKIA-XXXX-X`) stays enabled on all three devices.
- Only the test SSID was disabled.

If you want to reduce airtime further, disable the default Nokia SSID everywhere once you no longer need it:

```sh
uci set wireless.<default_ssid_vap>.disabled='1'
uci commit wireless
wifi reload
```

---

## 7. Features intentionally left off

### MU-MIMO

Hardware reports only `SU Beamformer` / `SU Beamformee` and `Full Bandwidth UL MU-MIMO`; there is no `MU Beamformer`. The backhaul peer reports `MU capable: No`. Enabling `he_mubfer` / `vhtmubfer` would add sounding overhead without benefit.

### TWT

Supported, but it is a battery/power-saving feature, not a speed feature, and can add latency for always-on clients. Left off.

### SQM / QoS

Bufferbloat was already A+ (idle 42 ms, loaded 41 ms). `nsshtb` was present with rate 0. Adding SQM on top of vendor offload can reduce throughput. No change.

### BSS color

`ap_bss_color_collision_detection='1'` was already on. Left to the driver.

### OFDMA

Already enabled at the radio level by the driver. No per-VAP change needed.

---

## 8. Wi-Fi Calling (VoWiFi) over IPv6

### Why

The phone could associate to Wi-Fi but Wi-Fi Calling did not register. The
carrier ePDG did not answer IKEv2 over IPv4, and the LAN had no global IPv6
address. Nokia's `FORWARD_IPV6_PREFIX` chain also rejected every LAN-to-WAN
global IPv6 packet with `icmp6-policy-fail`.

The working path is IPv6 passthrough: advertise the WAN `/64` on the LAN,
answer upstream NDP with proxy NDP, keep a `/128` return route per client, add
one scoped `ACCEPT` rule to `FORWARD_IPV6_PREFIX`, and redirect client DNS to
the router so it receives DNS64/NAT64 AAAA records.

### Command

```sh
sh scripts/07-vowifi-ipv6-setup.sh
```

The installer is idempotent and starts a procd watchdog. It also hooks the
rules into `/etc/firewall.user`, so a `fw3 reload` does not remove them.

### Verify

```sh
ip6tables -S FORWARD_IPV6_PREFIX | head
ip -6 neigh show proxy
conntrack -L | grep -E 'dport=4500|proto=50'
```

Expected: the prefix `ACCEPT` rule is above the vendor `REJECT`, the phone's
global address is in the proxy table, and the IPsec flow is `[ASSURED]`.

### Rollback

```sh
sh scripts/08-vowifi-ipv6-rollback.sh
```

Full root cause, packet captures, commands and troubleshooting:
[`VOWIFI-IPV6.md`](VOWIFI-IPV6.md).

---

## 9. Post-rollback lag fixes: DNS cache and Wi-Fi config drift

### Why

After the VoWiFi IPv6 setup was applied and then rolled back, every client felt
laggy: slow page start, video buffering and high ping, while a speed test still
showed a healthy WAN. Two independent problems were found.

1. **DNS cache was disabled.** Nokia ships `option cachesize '0'`, so every
   lookup was forwarded upstream. Secure DNS (AdGuard `94.140.14.14` /
   `94.140.15.15`) measured ~105 ms RTT. A page that resolves 20 new domains
   spent ~2 s in DNS alone before the first byte.
2. **The Wi-Fi tuning had drifted after a reboot.** `/etc/config/wireless` was
   regenerated at boot and came back with 2.4 GHz on ch6 (instead of ch11),
   the `SYNCTEST` test SSID enabled, and 5 GHz saved as `HT80` (the live radio
   was still 160 MHz, so a reboot would have halved the channel width).

Neither problem came from leftover VoWiFi scripts, routes or firewall rules:
those were verified gone.

### Command 1 - enable the DNS cache (persistent)

```sh
uci set dhcp.ndk.cachesize='1000'
uci commit dhcp
/etc/init.d/dnsmasq restart
```

### Verify 1

```sh
grep cache-size /var/etc/dnsmasq.conf.ndk        # cache-size=1000
time nslookup example.com 127.0.0.1              # first ~0.10 s
time nslookup example.com 127.0.0.1              # second ~0.01 s
```

Measured here: uncached ~0.09-0.13 s, cached ~0.01 s.

### Rollback 1

```sh
uci set dhcp.ndk.cachesize='0'
uci commit dhcp
/etc/init.d/dnsmasq restart
```

### Command 2 - re-apply the saved Wi-Fi config without a radio reload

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
```

### Verify 2

```sh
uci show wireless.wifi0 | grep -E 'channel|htmode'   # channel=11, HT20
uci show wireless.wifi1 | grep -E 'channel|htmode'   # channel=52, HT160
uci show wireless.ath03 | grep disabled              # disabled=1
hostapd_cli -p /var/run/hostapd-wifi0 -i ath03 status  # state=DISABLED
iw dev ath0 info | grep channel                       # still ch6 until reload
```

The saved 2.4 GHz channel only applies on the next `wifi reload` or reboot.
Do **not** run `wifi reload` over the wireless backhaul without a second path
to the gateway.

### Rollback 2

```sh
uci set wireless.wifi0.channel='6'
uci set wireless.wifi0.default_channel='6/20'
uci set wireless.wifi0.previous_channel='6/20'
uci set wireless.wifi1.htmode='HT80'
uci set wireless.wifi1.default_channel='40/80'
uci set wireless.wifi1.previous_channel='52/80'
uci set wireless.ath03.disabled='0'
uci commit wireless
hostapd_cli -p /var/run/hostapd-wifi0 -i ath03 enable
```

### What this does not fix

- **Weak 5 GHz clients.** A tablet at -74 dBm on 160 MHz is usable but slow.
  Move the client or node closer, or fall back to 80 MHz (`ch149/HT80`).
- **Two-hop wireless backhaul.** Gateway -> node A -> node B halves airtime.
  Ethernet backhaul is the real fix.
- **Stale Wi-Fi Calling IKE retries.** A phone retrying a dead IPv4 ePDG shows
  as `UNREPLIED` in `conntrack -L | grep 'dport=500'`. Toggle Wi-Fi Calling or
  reboot the phone to clear it.

---

## 10. VoWiFi: prefix rotation, mesh clients and DNS64 persistence

### Why

After the IPv6 passthrough was working, Wi-Fi Calling still failed after a
while. Three separate regressions were found:

1. **The WAN `/64` rotated.** The ISP replaced the delegated prefix. `radvd`
   still advertised the old prefix, clients kept old addresses, and the
   upstream router could no longer route replies to them.
2. **Phones behind a mesh node were invisible to the neighbour scan.** The
   watchdog built proxy-NDP entries and `/128` return routes from
   `ip -6 neigh show dev br-lan`. A phone associated to a mesh node often
   never appears there, so its global address had no proxy entry and no
   return route; every reply from the ePDG was dropped upstream.
3. **Nokia rewrote the resolver files on the WAN event.** `/etc/dns_resolv_ipv4*.conf`,
   `/etc/resolv.conf`, the secure-DNS file and the global proxy file were
   replaced with the old plain resolver. That resolver does **not** synthesise
   AAAA records, so the phone stopped seeing the ePDG's IPv6/NAT64 address and
   fell back to the dead IPv4 path.

The IPsec tunnel itself was never the problem: once DNS64 was restored, a
full IKEv2 + ESP exchange completed over NAT64.

### What changed in `scripts/07-vowifi-ipv6-setup.sh`

- Prefix detection only accepts a global on-link `/64` (never `fe80::`/ULA),
  and keeps the previous `radvd` config if the prefix is briefly missing.
- Recent-but-stale prefixes are re-advertised with preferred lifetime 0, so
  clients stop using them.
- Proxy NDP and `/128` return routes are built from **both** the neighbour
  table and `conntrack -L -f ipv6` sources in the current prefix.
- On every pass the watchdog re-asserts the upstream DNS64 resolver from
  `/tmp/resolv.conf.auto` (only if that server actually answers
  `ipv4only.arpa` with a `64:ff9b::` address). Vendor files are backed up once
  to `/etc/vowifi-ipv6.dns.bak/`.
- `scripts/08-vowifi-ipv6-rollback.sh` restores those resolver files.

### Commands

```sh
# on the gateway, with the updated scripts
sh scripts/07-vowifi-ipv6-setup.sh

# watch the watchdog adapt to a new prefix / restored DNS64
tail -f /tmp/vowifi-ipv6.log
```

### Verify

```sh
# current prefix and radvd
ip -6 addr show dev eth0 scope global
grep -E 'prefix|AdvPreferredLifetime' /etc/radvd.conf

# mesh client got a proxy entry and return route
ip -6 neigh show proxy
ip -6 route show dev br-lan | grep '/128'

# DNS64 is back
nslookup -type=AAAA ipv4only.arpa 127.0.0.1
nslookup -type=AAAA <EPDG_FQDN> 127.0.0.1

# tunnel is real
conntrack -L -f ipv6 | grep -E 'dport=4500|proto=50'
tcpdump -i eth0 -n 'udp port 500 or udp port 4500 or proto 50'
```

Expected after a phone toggle:

```text
<PHONE_IPV6>.500 > <EPDG_NAT64_IPV6>.500: isakmp: parent_sa ikev2_init[I]
<EPDG_NAT64_IPV6>.500 > <PHONE_IPV6>.500: isakmp: parent_sa ikev2_init[R]
<PHONE_IPV6>.4500 > <EPDG_NAT64_IPV6>.4500: NONESP-encap: isakmp: child_sa ikev2_auth[I]
<EPDG_NAT64_IPV6>.4500 > <PHONE_IPV6>.4500: NONESP-encap: isakmp: child_sa ikev2_auth[R]
<PHONE_IPV6>.4500 > <EPDG_NAT64_IPV6>.4500: UDP-encap: ESP(spi=...)
<EPDG_NAT64_IPV6>.4500 > <PHONE_IPV6>.4500: UDP-encap: ESP(spi=...)
```

`conntrack` must show the UDP 4500 flow without `[UNREPLIED]`. A raw `proto 50`
flow can stay `[UNREPLIED]` when NAT-T is in use; the 4500 flow is the one that
matters.

### Rollback

```sh
sh scripts/08-vowifi-ipv6-rollback.sh
```

The rollback restores the resolver files from `/etc/vowifi-ipv6.dns.bak/` and
restarts `dnsmasq`.

### Trade-off: ad filtering is off while DNS64 is active

Nokia's `dnsmasq` ignores explicit `server=` lines, so the only reliable way
to get DNS64 AAAA answers is to point the router's resolver at the upstream
ISP resolver (`<UPSTREAM_DNS>`). That resolver does not do ad filtering.
Keep this in mind if you also rely on AdGuard/NextDNS filtering: VoWiFi and
DNS-based ad blocking currently share the same resolver.

### What this still does not fix

- **IMS registration / the Wi-Fi Calling icon.** The IPsec tunnel can be up
  and `[ASSURED]` while the phone still shows no icon, because the carrier's
  IMS core can reject the registration. Check the phone's Wi-Fi Calling
  setting, carrier provisioning and the ePDG hostname the phone resolves.
- **Weak 5 GHz / two-hop mesh.** A flapping tunnel is often a radio problem,
  not a routing problem. Ethernet backhaul and a better 5 GHz link are the
  real fixes.
- **Dead IPv4 ePDG.** IPv4 IKEv2 to the carrier ePDG still gets no reply. The
  working path is IPv6/NAT64.

---

## 11. Reboot-proof VoWiFi: ePDG AAAA override and persistence

### Why the icon came back after a reboot

After the ISP outdoor unit (ODU) was rebooted, the WAN `/64` rotated again
(`<OLD_WAN_PREFIX>` -> `<NEW_WAN_PREFIX>`) and the icon disappeared.
Three things were true at the same time:

1. The phone's home ePDG (`epdg.epc.mnc070.mcc405...`) resolves to a
   **native-IPv6** address (`2402:3a80:1060::3/4`). From this ISP the IKE
   exchange gets replies but **ESP never comes back**, so the tunnel cannot
   carry IMS traffic.
2. The upstream CPE's DNS64 started returning **SERVFAIL** for the
   fallback ePDGs (`mnc840/855/856`). Without an AAAA the phone falls back to
   the dead IPv4 ePDG.
3. The phone kept its old DNS answers, so it kept dialling IPv4 even after
   the router was healthy again.

The router side was already self-healing (prefix, proxy NDP, DNS64), but it
could not change which address the phone dialled.

### The fix: pin the ePDG hostname to a working NAT64 address

The NAT64 ePDG (`64:ff9b::312c:befd`, i.e. `49.44.190.253`) works over IPv6.
Pin every Jio ePDG hostname the phone may use to that address with a
`dnsmasq` `address=` record. This also suppresses the dead IPv4 `A` record,
so the phone cannot fall back to IPv4.

Configure it once in `/etc/vowifi-ipv6.conf`:

```sh
EPDG_OVERRIDES='070=64:ff9b::312c:befd;840=64:ff9b::312c:befd;855=64:ff9b::312c:befd;856=64:ff9b::312c:befd;861=64:ff9b::312c:befd;870=64:ff9b::312c:befd'
EPDG_MCC='405'
```

Then re-run the installer:

```sh
sh scripts/07-vowifi-ipv6-setup.sh
```

`scripts/07` writes the override at runtime to two places:

- `/tmp/dnsmasq.ndk.d/zz-vowifi-epdg.conf` — active immediately;
- a managed `# BEGIN vowifi-epdg` block in `/etc/dnsmasq.ndk.conf` — survives
  `dnsmasq` restarts and `fw3 reload`.

The watchdog re-asserts both every 5 s, so a vendor rewrite of the config
does not stick. `dnsmasq` is restarted only when the content changes.

`/etc` is **not** persistent on this device (see below), so `scripts/09`
moves the override into UCI, where it is re-read at boot.

### Verify

```sh
# every hostname the phone may use returns the NAT64 address
for m in 070 840 855 856 861 870; do
  nslookup -type=AAAA epdg.epc.mnc$m.mcc405.pub.3gppnetwork.org 127.0.0.1
done

# the A record is gone (phone cannot fall back to IPv4)
nslookup -type=A epdg.epc.mnc070.mcc405.pub.3gppnetwork.org 127.0.0.1

# override is in persistent UCI and in the generated config
uci show dhcp.ndk | grep address
grep address= /var/etc/dnsmasq.conf.ndk

# tunnel is real
conntrack -L -f ipv6 | grep 'dport=4500'
```

After a phone airplane-mode toggle the tunnel should show `[ASSURED]` on the
UDP 4500 flow and the Wi-Fi Calling icon should appear.

### Other carriers: Vi (Vodafone Idea)

Vi has the same disease as Jio's home ePDG, but the working address is
different. Every Vi ePDG name publishes a **native-IPv6** AAAA in the
`2402:3a80:1060::/...` range, whose ESP never comes back from this ISP:

| MCC | MNCs seen |
|---|---|
| 404 | 011, 013, 015, 020, 027, 030, 043, 046, 060, 084, 086, 088 |
| 405 | 066, 067, 751, 752, 753, 755, 756, 799 |

Their IPv4 (`203.88.5.80/81/84/85`, `203.88.4.88`, `203.88.11.33`) does not
answer either. The **NAT64 form of Vi's own IPv4 does answer**: replaying a
real IKE_SA_INIT to `64:ff9b::cb58:551`, `64:ff9b::cb58:554` and
`64:ff9b::cb58:458` returned a valid `ikev2_init[R]` within milliseconds.
Pinning Vi names to those addresses makes the network path ready.

Never point one carrier's ePDG name at another carrier's ePDG: the IMS
authentication is tied to the SIM's IMSI. Use each carrier's own IPv4 through
NAT64.

The override format accepts an explicit MCC, so both carriers live in one
list:

```sh
EPDG_OVERRIDES='070=64:ff9b::312c:befd;840=64:ff9b::312c:befd;855=64:ff9b::312c:befd;856=64:ff9b::312c:befd;861=64:ff9b::312c:befd;870=64:ff9b::312c:befd;404:020=64:ff9b::cb58:554;404:046=64:ff9b::cb58:458;405:751=64:ff9b::cb58:458'
```

`scripts/07` and `scripts/09` understand both `mnc=addr` (uses `EPDG_MCC`)
and `mcc:mnc=addr`.

To prove a carrier's ePDG is reachable without touching a phone, replay a
captured IKE_SA_INIT at it:

```sh
# grab one IKE_SA_INIT from the WAN
tcpdump -i eth0 -w /tmp/ike.pcap -c 1 'udp port 500'
# send the UDP payload to the NAT64 address and watch for a reply
# (a small UDP client on a laptop works; source port can be anything)
```

A reply means the network path is fine and any remaining failure is on the
phone side (Wi-Fi Calling not enabled for that SIM, or carrier provisioning).

### When the phone never sends a packet

If the router is healthy but a phone still does not register, check whether
the phone even tries:

```sh
tcpdump -i br-lan -n 'udp port 53 or udp port 500 or udp port 4500'
```

Toggle Wi-Fi Calling off/on while this runs. You should see:

1. an `A`/`AAAA` query for `epdg.epc.mnc<mnc>.mcc<mcc>.pub.3gppnetwork.org`;
2. UDP 500 IKE_SA_INIT to the answer, and a reply.

No DNS query at all means the phone's IMS stack is not starting ePDG
discovery. That is not a router problem: the SIM needs Wi-Fi Calling / VoWiFi
provisioning, the per-SIM toggle must be on, and the phone may need a reboot
or a carrier-settings update. Some tablets are Wi-Fi-only and have no VoWiFi
at all.

### When the phone sends IKE to a stale ePDG address (Samsung)

Some Samsung devices cache the ePDG server pool inside `com.sec.epdg` and keep
using it even when DNS returns a different, working address. The router looks
healthy: the FQDN resolves to `64:ff9b::312c:befd`, but the phone keeps sending
`IKE_SA_INIT` to an old address such as `49.44.190.242`, gets no reply, and
retransmits until `ERIS_NO_IKE_SA_INIT_RESPONSE`.

This was reproduced on a Galaxy Tab S9 FE (SM-X516B, CSC INS). The logs showed:

```
[ServerSelection] getEpdgServerIp, currentEpdgIpCounter=-1 reset with cached IP ...
[IKE] initiating IKE_SA ims[8] to 64:ff9b::312c:bef2   # 49.44.190.242
[IKE] giving up after 3 retransmits
[ErisClient] ... error = ERIS_NO_IKE_SA_INIT_RESPONSE
```

A phone reboot did not clear it, because the pool is persisted under
`/data/data/com.sec.epdg`. Carrier config had no static address
(`iwlan.epdg_static_address_string` was empty), so it was purely a stale cache.

Fix (device side, one time):

```sh
adb shell pm clear com.sec.epdg
adb shell am force-stop com.sec.epdg
# Settings -> Connections -> Wi-Fi Calling -> toggle OFF, then ON
```

The same steps are wrapped in `scripts/10-fix-samsung-epdg-cache.sh` (run it on
the PC with `adb`, not on the router).

`pm clear` also turns the Wi-Fi Calling toggle off, so re-enable it. On the next
attempt the log showed `resetEpdgServerIpAddressAndPool, reason=RESET_ALL`,
`Setting epdg server ip address from FQDN`, then:

```
[IKE] initiating IKE_SA ims[1] to 64:ff9b::312c:befd
[IKE] sending packet ... to 64:ff9b::312c:befd[500]
[NONESP-encap] ikev2_auth[I] / [R] on 4500
[ESP] UDP-encap both directions
[PdnController] EpdgEvent onEpdgConnected: apnType=ims connected=true EpdgConnected=true
[ImsRegStateUtil] onRegistered[0]: VoWifi is connected
```

Router-side proof after the fix:

```
# tcpdump -i br-lan 'udp port 500 or udp port 4500'
ikev2_init[I] -> ikev2_init[R]
ikev2_auth[I] -> ikev2_auth[R]
UDP-encap: ESP(spi=...) both ways
# conntrack -L | grep dport=4500
... [ASSURED]
```

The persistent DNS override is unchanged; once the cache holds the correct
address it survives later reboots. If a device is later seen sending IKE to an
unreachable ePDG, repeat the `pm clear` step rather than changing the router.

### Where the state actually lives on this firmware

The important discovery: `/` is an overlayfs whose upper layer is a **tmpfs**
(`upperdir=/tmp/root/upper`). Anything written to `/etc` is RAM and disappears
on reboot. Only these partitions are real flash:

| Mount | Device | Persistent |
|---|---|---|
| `/configs` | ubi15 | yes |
| `/backup` | ubi16 | yes |
| `/logs` | ubi20 | yes |
| `/opt` | ubi22 | yes |
| `/` (and `/etc`, `/tmp`) | overlayfs on tmpfs | no |

The vendor persists only a whitelist of paths from `/configs/overlay`
(`/etc/HB_Config.json` -> `OverlayParams.OverlayPersistentFileList`):
`/etc/config`, `/lib/wifi/wifi_nss_*`, `/home`, `/etc/dropbear`. On boot,
`/usr/exe/link.sh` symlinks each of those back from `/configs/overlay`.

Two vendor boot hooks exist:

| Hook | When | Works here? |
|---|---|---|
| `/configs/mount_post_script.sh` (via `/etc/init.d/startup` -> `/usr/exe/post_script.sh mount` -> `/sbin/saferun`) | S00 | **no** — `saferun` is broken on this build (`/sbin/customer_logset` missing, rc=11/28) |
| `/configs/pre_app_boot.sh` (via `/etc/init.d/commit_image`, plain `sh`) | S99 | yes |

`factory_back_default` only wipes `/configs` when a factory-reset flag is set,
so our files are safe across normal reboots.

### Two-layer persistence (`scripts/09`)

`scripts/09-vowifi-persist.sh` makes the setup reboot-proof in two independent
layers:

1. **ePDG override in UCI.** `/etc/config/dhcp` is a symlink to
   `/configs/overlay/etc/config/dhcp`, so `list address` entries survive.
   `dnsmasq`'s init script expands `dhcp.ndk.address` into `--address=` lines
   while it generates `/var/etc/dnsmasq.conf.ndk` at **S19**. The phone
   therefore gets the NAT64 answer on its first query after a reboot, before
   any watchdog runs. `ndk_rgwstack` resets `cachesize`/`port` but never
   touches `address`.
2. **Payload on `/configs`.** Scripts are copied to `/configs/vowifi/`, and
   `/configs/pre_app_boot.sh` runs `/configs/vowifi/restore.sh` at S99. That
   restores the scripts into `/etc`, re-ensures the UCI list, appends the
   sysctl and `firewall.user` hooks if missing, and starts the watchdog.

### Reboot persistence checklist

| Piece | Where | Survives gateway reboot |
|---|---|---|
| ePDG override | UCI `dhcp.ndk.address` -> `/var/etc/dnsmasq.conf.ndk` at S19 | yes |
| ePDG override (fast path) | `/tmp/dnsmasq.ndk.d/zz-vowifi-epdg.conf` | recreated by watchdog |
| Watchdog scripts | `/configs/vowifi/` -> restored to `/etc` at S99 | yes |
| Watchdog process | procd `/etc/init.d/vowifi-ipv6`, plus direct `sh` fallback | yes |
| Interfaces + ePDG list | `/configs/vowifi/vowifi-ipv6.conf` | yes |
| Resolver (DNS64) | `/etc/dns_resolv_ipv4*.conf`, `/etc/resolv.conf`, secure-DNS files | re-asserted by watchdog |
| radvd prefix | `/etc/radvd.conf` | rewritten by watchdog |
| Firewall prefix rule | `FORWARD_IPV6_PREFIX` via `/etc/firewall.user` | re-added on `fw3 reload` |
| sysctls | `/etc/sysctl.conf` (restored at S99) | yes |

An **ODU reboot** only rotates the prefix; the watchdog follows it within a
few seconds. A **gateway reboot** wipes `/etc` and `/tmp`, but UCI + the S99
hook restore everything automatically.

Verified on hardware after a full gateway reboot (no manual step):

- `uci show dhcp.ndk` still listed all six ePDG addresses, and
  `/var/etc/dnsmasq.conf.ndk` had them as `address=` lines 12-17.
- `/tmp/vowifi-persist.log` showed `sysctl block restored`,
  `firewall.user hook restored`, `watchdog started via procd`,
  `restore complete`.
- Exactly one watchdog and one `ndk_radvd` were running, the new WAN `/64`
  (`<WAN_PREFIX>::/64`) was in `radvd.conf` and in
  `FORWARD_IPV6_PREFIX`, and proxy-NDP entries followed the new prefix.
- All six ePDG names resolved to `64:ff9b::312c:befd`, the `A` record was
  empty, `ipv4only.arpa` returned `64:ff9b::c000:ab` / `64:ff9b::c000:aa`.
- The phone re-registered by itself: UDP 500 and UDP 4500 flows to
  `64:ff9b::312c:befd` came back `[ASSURED]`.

### Verify after a reboot

```sh
uci show dhcp.ndk | grep address            # persistent override
grep address= /var/etc/dnsmasq.conf.ndk     # generated at dnsmasq start
cat /tmp/vowifi-persist.log                 # S99 restore ran
ps w | grep '[v]owifi-ipv6.sh'              # exactly one watchdog
ip -6 neigh show proxy                      # proxy NDP re-added
ip6tables -S FORWARD_IPV6_PREFIX            # prefix rule re-added
conntrack -L -f ipv6 | grep -E 'dport=4500|proto=50'
```

### Rollback

```sh
sh scripts/08-vowifi-ipv6-rollback.sh
```

The rollback removes the UCI `dhcp.ndk.address` entries, restores or removes
`/configs/pre_app_boot.sh` (a vendor copy is kept as `.pre-vowifi`), deletes
`/configs/vowifi`, removes the managed block from `/etc/dnsmasq.ndk.conf` and
the conf-dir file, restores the resolver backups and restarts `dnsmasq`.

---

## 12. Wi-Fi 6 + 802.11r on every node (2026-12-14/15)

### Why

The earlier rounds enabled `rrm`/band steering only on the gateway and one
node. The third node was not SSH-accessible and all nodes were still
802.11ac-only in the vendor data model. The default VAP was also inconsistent:
the gateway was WPA3-only while the nodes were WPA2/WPA3 mixed.

### What changed

- **Wi-Fi 6 (802.11ax)** enabled through the TR-069 data model:
  `cfgcli -s ...WLANConfiguration.N.Standard b,g,n,ax` (WLAN1-4) and
  `a,n,ac,ax` (WLAN5-10). UCI-only `hwmode` was not enough because
  `/etc/config/wireless` is regenerated from the DM database at boot.
- **802.11r/11v/11k** on the client VAPs only (`ath0`, `ath1`, `ath11`):
  `ieee80211r=1`, `mobility_domain=a1b2`, `ft_over_ds=1`,
  `ft_psk_generate_local=1`, `bss_transition=1`, `wnm_sleep_mode=1`,
  `rrm=1`, `nasid=<VAP_MAC_UPPERCASE>`. The backhaul VAPs (`ath14`/`ath15`)
  were not touched.
- **Security consistency:** gateway `WLAN6.BeaconType` changed from `WPA3`
  to `11iandWPA3`; `wireless.ath11.encryption` changed from `ccmp` to
  `psk2+ccmp` with `sae=1`. This produces the same live hostapd mode as the
  nodes: `WPA-PSK FT-PSK FT-SAE SAE` with `ieee80211w=1`.
- Empty `macfilter_enable=1` / `macfilter=deny` pairs were set back to
  `0`/`allow` where they were reachable.
- 2.4 GHz channel was restored to 11 where the vendor resync left it on 1/6.

### Live verification

Final state, 2026-12-15, after a full gateway reboot and a node reboot: the
gateway and all three nodes report the same live configuration.

```sh
# gateway and every node
for f in /var/run/hostapd-ath0.conf /var/run/hostapd-ath1.conf /var/run/hostapd-ath11.conf; do
  echo "== $f"
  grep -E '^(ieee80211ax|ieee80211w|wpa_key_mgmt|mobility_domain|ft_over_ds|ft_psk_generate_local|bss_transition|sae_require_mfp)=' "$f"
done
```

Expected on a mixed network:

```text
ath0:  ieee80211ax=1  ieee80211w=0  wpa_key_mgmt=WPA-PSK FT-PSK
ath1:  ieee80211ax=1  ieee80211w=0  wpa_key_mgmt=WPA-PSK FT-PSK
ath11: ieee80211ax=1  ieee80211w=1  wpa_key_mgmt=WPA-PSK FT-PSK FT-SAE SAE
```

`FT-PSK`/`FT-SAE` plus `mobility_domain=a1b2` is the real proof; there is no
separate `ieee80211r=1` line in the generated hostapd file.

### Persistence findings

| Setting | Survives reboot? | Notes |
|---|---|---|
| `ieee80211r`, `mobility_domain`, FT options | yes | `/etc/config/wireless` -> `/configs/overlay` |
| `rrm`, `ssid-steering.enable` | yes | UCI |
| `hwmode=11axg/11axa` | yes, but not sufficient | the DM DB `Standard` is the real source |
| `WLAN6.BeaconType` on a node | **drifts** | controller/TR-069 can rewrite it to the node default (`11iandWPA3`) |
| `macfilter_enable=1` / `macfilter=deny` | **drifts** | vendor re-adds the empty deny pair on nodes; empty list is harmless, but set `0`/`allow` again if you want a clean config |
| 2.4 GHz channel | **drifts** | `cfgcli` regeneration and the controller can move it; restore channel 11 after any `cfgcli` `Standard`/`BeaconType` change |
| 5 GHz channel/width | controller-driven | after an early reboot the controller settled every unit on the same channel (52, 160 MHz) and the nodes followed automatically; aligning it by hand is not needed |

The gateway's persistent `/etc/config/wireless` and DM database carry the
mixed security and FT settings. `/etc` is tmpfs, so a UCI change is only
persistent because `/etc/config` is symlinked to `/configs/overlay/etc/config`;
the TR-069 DM database lives in `/configs/dmdb_encryption.cfg`.

### Rollback

```sh
# security only
cfgcli -s InternetGatewayDevice.LANDevice.1.WLANConfiguration.6.BeaconType WPA3
uci set wireless.ath11.encryption='ccmp'
uci commit wireless
wifi reload

# FT only
for s in ath0 ath1 ath11; do
  uci delete wireless.$s.ieee80211r
  uci delete wireless.$s.mobility_domain
  uci delete wireless.$s.ft_over_ds
  uci delete wireless.$s.ft_psk_generate_local
  uci delete wireless.$s.bss_transition
  uci delete wireless.$s.wnm_sleep_mode
  uci delete wireless.$s.rrm
  uci delete wireless.$s.nasid
done
uci commit wireless
wifi reload
```

Keep backups of `/etc/config/wireless`, `/etc/config/ssid-steering` and
`/configs/dmdb_encryption.cfg` before changing security. Never publish a
backup: it contains SSIDs, PSKs and MAC addresses.

---

## 13. Client steering: 802.11v BTM on every unit (2026-12-15)

### Why

FT/11k/11v were live, yet a phone walking past a node stayed on the old AP.
Roaming is a client decision: 11r only makes the handoff fast, 11k only hands
the client a neighbour list. Nothing asked the client to leave. A client at
-78 dBm with a fresh AP at -45 dBm one room away is the classic sticky client.

### What changed

| Unit | Script + config | Cron |
|---|---|---|
| gateway | `/configs/wsfix/roam_steer.sh`, `roam.conf`, `roam_skip` | `/configs/wifi/root` |
| every node | same | same |

`scripts/roam_steer.sh` (repo copy) runs once a minute, is rate limited to one
pass per 50 s, and:

1. reads the RSSI and connected time of every station from
   `hostapd_cli all_sta` on `ath0`, `ath1`, `ath11` (backhaul `ath14`-`ath16`
   are skipped),
2. ignores clients connected for less than `ROAM_MIN_CONN` seconds,
3. after `ROAM_SAMPLES` weak samples at/below `ROAM_THRESH`, sends
   `bss_tm_req <mac> disassoc_imminent=1 bss_termination_delay=8`,
4. if the client comes straight back to the same AP, bans it for
   `ROAM_BAN` seconds instead of fighting it.

Defaults: `-78 dBm`, 3 samples (~3 minutes), 300 s cooldown, no hard kick.
(Originally `-72 dBm` / 2 samples / 180 s; that steered phones that were still
usable and every BTM request forces a reassociation, which showed up as lag.)
`ROAM_HARD_KICK=1` adds a `deauthenticate` for phones that ignore BTM.

### Verify

```sh
sh /configs/wsfix/roam_steer.sh -n -v       # who is weak, what it would do
tail -20 /logs/roam_steer.log               # btm / moved / kick / stay
```

A forced pass (`ROAM_THRESH=0`, `ROAM_SAMPLES=1`) sent a request to a laptop
and it re-associated to a node 2 m away in about one second:

```text
[2026-12-15 06:04:31] btm   ath1 aa:bb:cc:dd:ee:ff -38dBm rc=0
```

### Persistence

- `/configs/wifi` is UBIFS and `crond` already runs with `-c /configs/wifi`, so
  the one-line crontab survives a reboot.
- Adding the line to a *running* unit needs one directory nudge, otherwise
  crond keeps its cached (empty) crontab:
  `: > /configs/wifi/.reload && rm -f /configs/wifi/.reload`
- Saving a Wi-Fi schedule from the app rewrites `/configs/wifi/root`. The
  gateway `ws_app_boot.sh` hook re-adds the line on every firewall reload.
- Nothing here changes SSID, channel, security, band steering or the backhaul.

### Rollback

```sh
sed -i '/roam_steer/d' /configs/wifi/root
kill $(cat /tmp/roam_steer/*.pid 2>/dev/null) 2>/dev/null   # nothing is long running
rm -rf /tmp/roam_steer
```

`roam_steer.sh` is a one-shot cron job, so removing the crontab line is enough.

---

## 14. 5 GHz 160 MHz on ch100 for Apple clients - tried, then rolled back to ch36 (2026-12-15)

### Why

Both Apple clients (iPhone 15 Pro Max, iPad Pro) advertise 2401 Mbps / HE160
but negotiated only 1201 Mbps (HE80) on the same VAP where a Windows/Intel
laptop got VHT160. The AP was already running 160 MHz (ch52, then ch36).

Root cause: India caps 5.15-5.35 GHz at **80 MHz**. iOS/iPadOS honour that
limit, Windows/Intel does not. A 160 MHz channel (center 5250) that spans
ch36-64 is therefore still "80 MHz only" to Apple. India's only legal 160 MHz
block is **5470-5725 MHz** (ch100-140).

`iwlist ath11 channel` on the gateway lists ch100-144, and the driver's
self-managed reg domain (`iw reg get`, phy#2/phy#3) shows:

```text
country IN: DFS-FCC
    (5170 - 5330 @ 160), ...
    (5490 - 5730 @ 160), ...
```

so the hardware can do it, and the driver treats the block as non-DFS
(`dmesg`: `wlan: ... Skip CAC on NON-DFS chan`), i.e. no 60 s CAC.

### What changed

- Gateway `cfgcli` WLAN 5,6,7,8,9,10 `Channel=100`
  (`InternetGatewayDevice.LANDevice.1.WLANConfiguration`).
- `uci wireless.wifi1.channel=100`, `htmode=HT160`.
- Result: `channel 100 (5500 MHz), width: 160 MHz, center1: 5570 MHz`
  (HE/VHT center index 114).
- Nodes follow the controller over the air; their local `cfgcli` was synced to
  100 as well. `uci wireless.wifi1.channel` is regenerated at boot on nodes, so
  the `cfgcli` value is the one that matters. `scripts/12` writes both.

### Verify

```sh
iw dev ath11 info | grep channel          # ch100, width 160, center1 5570
grep -E '^(channel|he_oper_centr_freq_seg0_idx)=' /var/run/hostapd-ath11.conf
wlanconfig ath11 list | awk '/^[0-9a-f]{2}:/{m="?";for(i=1;i<=NF;i++)if($i~/^IEEE80211_MODE_/)m=$i;print $1,$4,$5,$6,m}'
```

Live result: iPhone and iPad both `IEEE80211_MODE_11AXA_HE160`
(tx/rx 1201 Mbps at HE160 MCS5), laptop `IEEE80211_MODE_11AC_VHT160`
(1733 Mbps), Galaxy Tab S9 FE `11AXA_HE80` (its hardware is 80 MHz only).

### Persistence

- `cfgcli -s ...Channel` writes the vendor DB (survives reboot). All four units
  read back `Channel=52` and the nodes regenerate their `uci` from it.
- Reboot test after the ch52 move: `.22` came back on **ch52 / 160 MHz /
  24 dBm** in about 3 minutes, `cfgcli ...WLANConfiguration.5.Channel=52`,
  re-joined the mesh at -70 dBm / 1273 Mbps, `roam_steer` crontab intact.
- A `.22` (node) reboot on ch100 had also come back on ch100/160 earlier.

### Checking the real width later

The dashboard's width for mesh clients is a guess. On any unit:

```sh
sh /configs/wsfix/check-width.sh      # WIDTH column from apstats "Band Width"
```

Windows helper: `scripts/check-160.cmd` (ask for the SSH key that is already
installed). It prints every client with Unit / VAP / Width / Mode / Rate / RSSI.

### Rollback

```sh
B=InternetGatewayDevice.LANDevice.1.WLANConfiguration
for n in 5 6 7 8 9 10; do cfgcli -s $B.$n.Channel 36; done
uci set wireless.wifi1.channel='36'; uci commit wireless
```

`scripts/12-5g-ch100-160.sh` already does this automatically if the radio does
not come up as ch100/160 within 35 s.

### Outcome: reverted, final state is ch52 / 160 MHz / 24 dBm

ch100 did what it was supposed to do (both Apple clients reported
`IEEE80211_MODE_11AXA_HE160`), but latency and perceived speed got worse:
5.6 GHz has a smaller cell and the mesh re-formed into a deeper chain. It was
rolled back first to ch36 and then to **ch52**, the original state.

The last step mattered: on ch36 the driver runs the radio at **30 dBm**, on ch52
(DFS) the regulatory domain caps it at **24 dBm**. Four APs at 30 dBm in one
house overlap heavily, which showed up as extra ping and phones hopping between
APs. ch52/24 dBm was the state that measured best.

Measured after restoring ch52/160/24 (all four units):

```text
laptop -> gateway     0% loss  min 3  avg 8    max 49 ms   (Wi-Fi)
laptop -> node .6     0% loss  min 5  avg 7.1  max 16 ms
laptop -> node .7     0% loss  min 1  avg 4.2  max 40 ms
laptop -> 8.8.8.8     0% loss  min 49 avg 60.1 max 77 ms   (ISP)
laptop link           160 MHz, 866/1560 Mbps, -23 dBm
```

The remaining ~55-60 ms to 8.8.8.8 is the ISP path: the gateway itself sees the
same, and its first hop answers in ~1.2 ms. The LAN adds ~5 ms. If Apple 160 MHz
is worth more than that, re-apply with `scripts/12-5g-ch100-160.sh`.

### Trade-off

ch52 is DFS: a radar event can force a channel move. That was also true in the
original setup and no radar events were seen in the logs. If drops appear, move
to ch36/ch149 at 80 MHz (Apple clients stay at 80 MHz either way on ch36).

---


## Net effect

- 2.4 GHz: ch1 -> ch11
- Band steering: off -> on
- Test SSID: off on gateway and one node; still on the node without SSH access
- 5 GHz: **ch52 / 160 MHz / 24 dBm** (unchanged from the original best state; ch36 runs at 30 dBm and ch100 experiment both reverted)
- Backhaul: mesh-controlled, not fixed. First round looked like a star; a later reboot re-formed a chain (gateway -> node A -> node B). Verify per node with `wlanconfig ath15 list` and `iw dev ath16 link`.
- Client: 5 GHz ch52, ~80-100 Mbps on the WAN; LAN/backhaul peaks much higher
- VoWiFi: registers over IPv6/NAT64 and survives both ODU (prefix rotation) and gateway (tmpfs wipe) reboots; the phone re-establishes the IPsec tunnel by itself
