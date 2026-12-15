# Wi-Fi Calling (VoWiFi) over IPv6 on the Nokia AAP321NK

This document describes how Wi-Fi Calling was fixed on a Nokia `AAP321NK`
gateway running OpenWrt 19.07-SNAPSHOT. The phone could associate to Wi-Fi,
but the carrier's ePDG (the IPsec gateway used for VoWiFi) was not reachable.
The working path turned out to be **IPv6 passthrough**, not IPv4 NAT.

> This is an advanced, environment-specific fix. It changes IPv6 routing and
> firewall policy for the whole LAN. Read the rollback section before you
> start. Do not apply it if your ISP does not provide a global IPv6 prefix.

---

## 1. Symptom

- The phone connects to Wi-Fi and gets an IPv4 address.
- Wi-Fi Calling does not appear, or it appears and then fails to register.
- IPv4 IKEv2 packets to the carrier ePDG go out but receive **no reply**.
- The same SIM works over the mobile network.
- Other clients may also have no global IPv6 address.

In the test environment, replaying a valid IKEv2 init packet to the ePDG over
IPv4 produced zero responses. Replaying the same packet over IPv6 (both direct
IPv6 and NAT64) produced a real `ikev2_init[R]` response.

---

## 2. Environment

| Item | Value |
|---|---|
| Gateway | Nokia `AAP321NK`, IPQ50xx, OpenWrt 19.07-SNAPSHOT |
| LAN | `<LAN_DEV>` (for example `br-lan`) |
| WAN | `<WAN_DEV>` (for example `eth0`), behind an ISP router/ODU |
| WAN IPv6 | global `<WAN_PREFIX>::/64` learned from the upstream router |
| LAN IPv6 | same `<WAN_PREFIX>::/64`, advertised by `ndk_radvd` |
| Carrier ePDG | `<EPDG_FQDN>` |
| ePDG addresses | `<EPDG_IPV4>`, `<EPDG_IPV6>`, optional NAT64 `<EPDG_NAT64_IPV6>` |
| Phone | `<PHONE_IPV6>` on the LAN |

The upstream router advertises a global `/64` on the WAN link. The Nokia
gateway can use that same `/64` on the LAN if it answers neighbour discovery
for LAN clients (proxy NDP) and keeps a return route for each client.

---

## 3. Root cause

Four separate problems had to be fixed:

1. **The LAN had no global IPv6 address.**
   `/etc/radvd.conf` had `AdvDefaultLifetime 0` and no `prefix` block, so
   clients only received a link-local address. The phone therefore had no IPv6
   source address for the ePDG.

2. **Nokia's IPv6 prefix policy chain rejected LAN traffic.**
   The vendor `ip6tables` chain `FORWARD_IPV6_PREFIX` ended with:

   ```text
   -A FORWARD_IPV6_PREFIX -i br-lan -j REJECT --reject-with icmp6-policy-fail
   ```

   Every LAN-to-WAN global IPv6 packet hit that rule before the normal
   `RELATED,ESTABLISHED` accept. The phone's IPv6 IKE packets never left the
   gateway.

3. **The DHCP resolver did not return DNS64/NAT64 AAAA records.**
   The LAN DHCP server advertised third-party DNS servers. Those resolvers did
   not synthesize AAAA records for IPv4-only ePDG names. The router's own
   resolver, using the ISP DNS, did. Clients had to be redirected to the router
   for DNS.

4. **The IPv4 IPsec path was dead.**
   IKEv2 init packets to the ePDG over IPv4 received no response at all. The
   exact ISP-side reason was not exposed, so the fix uses the working IPv6
   path instead of trying to force IPv4.

> The vendor firewall still applies to IPv6. This fix adds one narrowly scoped
> ACCEPT rule for the LAN prefix; it does not disable the firewall.

---

## 4. Why not NAT66?

NAT66 would have been simpler, but this kernel does not support IPv6 NAT:

```sh
ip6tables -t nat -L
# ip6tables v1.8.3 (legacy): can't initialize ip6tables table `nat':
# Table does not exist (do you need to insmod?)

zcat /proc/config.gz | grep CONFIG_IP6_NF_NAT
# CONFIG_IP6_NF_NAT is not set
```

An `nft` NAT66 test also failed because the kernel has no IPv6 NAT hook.
The working design is therefore **IPv6 passthrough**:

```text
phone <PHONE_IPV6>
   |
   |  LAN: <WAN_PREFIX>::/64
   v
gateway  --- proxy NDP + /128 return route --->  upstream router
   |
   |  WAN: <WAN_PREFIX>::/64
   v
ePDG <EPDG_IPV6> / <EPDG_NAT64_IPV6>
```

The gateway forwards the packets, answers upstream neighbour solicitations on
behalf of the LAN client, and keeps a `/128` route so replies go back to the
LAN interface instead of the WAN interface.

---

## 5. Prerequisites

- Root SSH access to the gateway.
- A global IPv6 `/64` on the WAN interface.
- `ndk_radvd`, `ip6tables`, `iptables`, `conntrack` and `tcpdump` present.
- A phone that supports VoWiFi over IPv6.
- A rollback path. If direct SSH to the gateway is blocked, use a reachable
  LAN peer as a jump host:

  ```sh
  ssh -J root@<REACHABLE_NODE_LAN_IP> root@<ROUTER_LAN_IP>
  ```

  Do not attempt SSH to a mesh node that does not expose it, and do not run
  vendor topology-reset scripts while testing.

---

## 6. Step-by-step fix

### 6.1 Detect the WAN interface and prefix

```sh
WAN_DEV="${WAN_DEV:-eth0}"
LAN_DEV="${LAN_DEV:-br-lan}"

ip -6 route show dev "$WAN_DEV" proto kernel
ip -6 addr show dev "$WAN_DEV" scope global
```

Example output on the test device (sanitized):

```text
<WAN_PREFIX>::/64 dev eth0 proto kernel metric 256 ...
inet6 <GATEWAY_WAN_IPV6>/64 scope global ...
```

Set `PREFIX` to the `/64` route:

```sh
PREFIX=$(ip -6 route show dev "$WAN_DEV" proto kernel \
  | awk '$1 ~ /^[23][0-9a-fA-F]*:/ && $1 ~ /\/64$/ {print $1; exit}')
echo "$PREFIX"
```

### 6.2 Enable forwarding and proxy NDP

```sh
sysctl -w net.ipv6.conf.all.forwarding=1
sysctl -w net.ipv6.conf.default.forwarding=1
sysctl -w net.ipv6.conf."$WAN_DEV".forwarding=1
sysctl -w net.ipv6.conf.all.proxy_ndp=1
sysctl -w net.ipv6.conf."$WAN_DEV".proxy_ndp=1
```

### 6.3 Advertise the WAN /64 on the LAN

Back up the current config first:

```sh
cp /etc/radvd.conf /etc/radvd.conf.bak
```

Write a configuration that advertises the prefix, a default route and the
router's link-local address as DNS:

```sh
RDNSS=$(ip -6 addr show dev "$LAN_DEV" scope link \
  | awk '/inet6 fe80/{print $2}' | cut -d/ -f1 | head -n1)

cat > /etc/radvd.conf <<EOF
interface $LAN_DEV
{
    AdvSendAdvert on;
    AdvManagedFlag off;
    AdvOtherConfigFlag on;
    AdvDefaultPreference medium;
    AdvDefaultLifetime 1800;
    MinRtrAdvInterval 30;
    MaxRtrAdvInterval 100;

    prefix $PREFIX
    {
        AdvOnLink on;
        AdvAutonomous on;
        AdvRouterAddr off;
        AdvValidLifetime 86400;
        AdvPreferredLifetime 14400;
    };

    RDNSS $RDNSS
    {
        AdvRDNSSLifetime 600;
    };
};
EOF

kill -HUP $(pidof ndk_radvd)
```

Verify that the phone receives a global address:

```sh
ip -6 neigh show dev "$LAN_DEV"
ip -6 addr show dev "$LAN_DEV"
```

### 6.4 Allow the LAN prefix through `FORWARD_IPV6_PREFIX`

Inspect the vendor chain first:

```sh
ip6tables -S FORWARD_IPV6_PREFIX
```

Add the narrow ACCEPT rule at the top of the chain:

```sh
ip6tables -I FORWARD_IPV6_PREFIX 1 \
  -i "$LAN_DEV" -s "$PREFIX" -j ACCEPT
```

Verify:

```sh
ip6tables -S FORWARD_IPV6_PREFIX | head
```

Expected: the ACCEPT rule appears before the ICMPv6 accepts and before the
final `REJECT --reject-with icmp6-policy-fail`.

> This is the step that actually unblocked the phone. Without it, the phone
> can have a global IPv6 address and still send nothing to the internet.

### 6.5 Add proxy NDP and a /128 return route per client

For the phone's global address:

```sh
CLIENT_IPV6="<PHONE_IPV6>"

ip -6 neigh replace proxy "$CLIENT_IPV6" dev "$WAN_DEV"
ip -6 route replace "$CLIENT_IPV6/128" dev "$LAN_DEV"
```

Verify:

```sh
ip -6 neigh show proxy
ip -6 route show | grep "$CLIENT_IPV6"
ping6 -c 3 "$CLIENT_IPV6"
```

Why the `/128` route is needed: the same `<WAN_PREFIX>::/64` exists on both
the WAN and LAN interfaces. Without a more specific route, the kernel may send
return traffic out of the WAN interface. The `/128` route pins that client to
the LAN.

Repeat for other LAN clients that need inbound IPv6. The automated watchdog
does this for every global neighbour it sees on the LAN.

### 6.6 Keep client DNS on the router

The router's resolver receives DNS64/NAT64 AAAA records from the ISP DNS.
Redirect client DNS to the router so the phone can resolve the ePDG:

```sh
LAN_IP=$(ip -4 addr show dev "$LAN_DEV" \
  | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)

for proto in tcp udp; do
  iptables -t nat -I PREROUTING 1 \
    -i "$LAN_DEV" ! -d "$LAN_IP/32" -p "$proto" --dport 53 \
    -j DNAT --to-destination "$LAN_IP"
done
```

Verify from a client:

```sh
nslookup -type=AAAA <EPDG_FQDN> <ROUTER_LAN_IP>
```

Expected: a global IPv6 address, or a NAT64 address such as
`64:ff9b::<EPDG_IPV4_HEX>`.

> This rule affects all LAN clients, not only the phone. If you do not want
> that, add a source match for the phone's IPv4 address.

The router's own upstream resolver must also be a DNS64 resolver. On this
device Nokia rewrites the resolver files on every WAN event (renewal, prefix
rotation), which silently replaces the DNS64 resolver with a plain one:

```sh
DNS64_UPSTREAM=$(awk '/^nameserver /{print $2; exit}' /tmp/resolv.conf.auto)
nslookup -type=AAAA ipv4only.arpa "$DNS64_UPSTREAM"   # must return 64:ff9b::...

for f in /etc/dns_resolv_ipv4.conf /etc/dns_resolv_ipv4_hsi.conf \
         /etc/dns_resolv_ipv4_iptv.conf /etc/resolv.conf; do
  printf 'nameserver %s\n' "$DNS64_UPSTREAM" > "$f"
done
/etc/init.d/dnsmasq restart
```

`scripts/07` does this on every watchdog pass and keeps a one-time backup in
`/etc/vowifi-ipv6.dns.bak/`; `scripts/08` restores it. Without this step a WAN
renewal removes DNS64, the ePDG loses its AAAA record, and the phone falls
back to the dead IPv4 path.

> Trade-off: the ISP resolver does not do ad filtering. While DNS64 is active,
> AdGuard/NextDNS filtering is effectively disabled.

### 6.7 Make it persistent

The manual rules above disappear on reboot or `fw3 reload`. The repo includes
an idempotent installer and watchdog:

```sh
# on the gateway, from a copy of this repo
sh scripts/07-vowifi-ipv6-setup.sh
```

It installs:

| Path | Purpose |
|---|---|
| `/etc/vowifi-ipv6-rules.sh` | one-shot, idempotent rules and prefix detection |
| `/etc/vowifi-ipv6.sh` | watchdog loop, re-applies rules every 5 s |
| `/etc/init.d/vowifi-ipv6` | procd service, enabled at boot (`S99`) |
| `/etc/firewall.user` | re-applies rules after every firewall reload |
| `/etc/sysctl.conf` | forwarding/proxy-NDP values at boot |

The watchdog:

- detects the current WAN `/64` on every pass (prefix changes are handled);
- rewrites `/etc/radvd.conf` only when the prefix or RDNSS changes;
- starts `ndk_radvd` if it is not running;
- adds the `FORWARD_IPV6_PREFIX` ACCEPT rule if it is missing;
- adds proxy-NDP and `/128` routes for every global LAN neighbour **and** for
  every IPv6 source seen in `conntrack` in the current prefix (phones behind a
  mesh node often never appear in the gateway's neighbour table);
- re-advertises recent-but-stale prefixes with preferred lifetime 0;
- prunes proxy entries from an old prefix;
- re-adds the DNS DNAT rules if a firewall reload removed them;
- re-asserts the upstream DNS64 resolver if Nokia rewrote the resolver files
  on a WAN event;
- re-asserts the ePDG AAAA override (see 6.8) if the vendor rewrote
  `dnsmasq`'s config.

The rules script is safe to run from several places (boot, `firewall.user`,
the watchdog, a manual setup). It takes an atomic `mkdir` lock on
`/var/run/vowifi-ipv6.lock` and exits if another instance is still running, so
concurrent runs cannot race. Every pass also self-heals: if it finds more than
one prefix ACCEPT rule or more than one DNS DNAT rule per protocol, it removes
the extras and keeps exactly one. This matters because a watchdog pass and a
`firewall.user` pass can overlap during `fw3 reload`.

Start and verify:

```sh
/etc/init.d/vowifi-ipv6 enable
/etc/init.d/vowifi-ipv6 start

ps w | grep vowifi-ipv6 | grep -v grep
ls -l /etc/rc.d/*vowifi*
tail -20 /tmp/vowifi-ipv6.log
```

### 6.8 Pin the ePDG to a working NAT64 address

Some carriers publish a **native-IPv6** ePDG that is only reachable from their
own mobile network. From fixed broadband the IKE exchange may get replies but
**ESP never comes back**, so the tunnel cannot carry IMS traffic and the icon
never appears. The carrier's **NAT64** ePDG often works on the same ISP.

Check what the phone's hostname resolves to:

```sh
# the phone's home ePDG (from the DNS query capture) and the fallbacks
for m in 070 840 855 856 861 870; do
  echo "mnc$m A   : $(nslookup -type=A epdg.epc.mnc$m.mcc405.pub.3gppnetwork.org 127.0.0.1 2>/dev/null | awk '/^Address: /{print $2}' | tr '\n' ' ')"
  echo "mnc$m AAAA: $(nslookup -type=AAAA epdg.epc.mnc$m.mcc405.pub.3gppnetwork.org 127.0.0.1 2>/dev/null | awk '/^Address: /{print $2}' | tr '\n' ' ')"
done
```

If a hostname resolves to a native `2402:...`/`2409:...` address (not
`64:ff9b::...`) and ESP does not return, pin it to a NAT64 address that does
work. Configure it in `/etc/vowifi-ipv6.conf`:

```sh
EPDG_OVERRIDES='070=64:ff9b::312c:befd;840=64:ff9b::312c:befd;855=64:ff9b::312c:befd;856=64:ff9b::312c:befd;861=64:ff9b::312c:befd;870=64:ff9b::312c:befd;404:020=64:ff9b::cb58:554;404:046=64:ff9b::cb58:458;405:751=64:ff9b::cb58:458'
EPDG_MCC='405'
```

The key format is `mnc=addr` (uses `EPDG_MCC`) or `mcc:mnc=addr` for a
different MCC. In India, Jio is `mcc405` and Vi is mostly `mcc404`.

Vi (Vodafone Idea) has the same native-IPv6 problem: its ePDG names publish
`2402:3a80:1060::/...` AAAA records, and its IPv4 (`203.88.x.x`) does not
answer either. The NAT64 form of Vi's own IPv4 does work, for example
`64:ff9b::cb58:551` (`203.88.5.81`), `64:ff9b::cb58:554` (`203.88.5.84`) and
`64:ff9b::cb58:458` (`203.88.4.88`). Never point one carrier's hostname at
another carrier's ePDG: IMS authentication is bound to the SIM's IMSI.

Then re-run the installer. It writes:

- `/tmp/dnsmasq.ndk.d/zz-vowifi-epdg.conf` (active immediately);
- a managed `# BEGIN vowifi-epdg` block in `/etc/dnsmasq.ndk.conf` (persistent,
  read by `dnsmasq` at boot before the watchdog runs).

`address=/<fqdn>/<ipv6>` also suppresses the `A` record, so the phone cannot
fall back to the dead IPv4 ePDG. Verify:

```sh
nslookup -type=AAAA epdg.epc.mnc070.mcc405.pub.3gppnetwork.org 127.0.0.1
nslookup -type=A    epdg.epc.mnc070.mcc405.pub.3gppnetwork.org 127.0.0.1  # empty
sed -n '/^# BEGIN vowifi-epdg$/,/^# END vowifi-epdg$/p' /etc/dnsmasq.ndk.conf
```

> Replace `64:ff9b::312c:befd` with the NAT64 address that actually works on
> your ISP. It is carrier- and ISP-specific.

---

## 7. Verification

### 7.1 Router side

```sh
# Prefix and address
ip -6 route show dev "$WAN_DEV" proto kernel
ip -6 addr show dev "$LAN_DEV" scope global

# Clients and proxy entries
ip -6 neigh show dev "$LAN_DEV"
ip -6 neigh show proxy
ip -6 route show | grep '/128'

# Firewall policy
ip6tables -S FORWARD_IPV6_PREFIX | head

# DNS
nslookup -type=AAAA <EPDG_FQDN> <ROUTER_LAN_IP>
```

Expected:

- the LAN has the same global `/64` as the WAN;
- the phone has a global address in that `/64`;
- its address is in the proxy table;
- a `/128` route points to `$LAN_DEV`;
- the ACCEPT rule is above the REJECT rule;
- DNS returns an IPv6 or NAT64 address for the ePDG.

### 7.2 Packet capture

```sh
tcpdump -i "$WAN_DEV" -n -s 0 \
  'udp port 500 or udp port 4500 or proto 50'
```

Successful VoWiFi setup looks like:

```text
<PHONE_IPV6>.500 > <EPDG_IPV6>.500: isakmp: parent_sa ikev2_init[I]
<EPDG_IPV6>.500 > <PHONE_IPV6>.500: isakmp: parent_sa ikev2_init[R]
<PHONE_IPV6>.4500 > <EPDG_IPV6>.4500: NONESP-encap: isakmp: child_sa ikev2_auth[I]
<EPDG_IPV6>.4500 > <PHONE_IPV6>.4500: NONESP-encap: isakmp: child_sa ikev2_auth[R]
<PHONE_IPV6>.4500 > <EPDG_IPV6>.4500: UDP-encap: ESP(spi=...)
<EPDG_IPV6>.4500 > <PHONE_IPV6>.4500: UDP-encap: ESP(spi=...)
```

### 7.3 Conntrack

```sh
conntrack -L | grep -E 'dport=4500|proto=50'
```

Expected: a UDP 4500 flow with packets in both directions and `[ASSURED]`.
If it stays `[UNREPLIED]`, the return path (proxy NDP or `/128` route) is
missing.

### 7.4 On the phone

- Wi-Fi Calling indicator appears.
- Toggle Wi-Fi Calling off/on, or airplane mode on/off, to force a new ePDG
  registration.
- Place a short test call.

---

## 8. Persistence and reboot behavior

`/etc` on this device is **not** persistent: `/` is an overlayfs whose upper
layer is a tmpfs (`/tmp/root/upper`), so everything written to `/etc` is lost
on reboot. The vendor only persists the paths listed in
`/etc/HB_Config.json` -> `OverlayParams.OverlayPersistentFileList`
(`/etc/config`, `/lib/wifi/wifi_nss_*`, `/home`, `/etc/dropbear`), restored
from `/configs/overlay` by `/usr/exe/link.sh`.

The setup therefore uses two persistent layers:

1. **UCI for the ePDG override.** `/etc/config/dhcp` is a symlink into
   `/configs/overlay/etc/config/dhcp`, so `list address` entries survive.
   `dnsmasq`'s init script turns `dhcp.ndk.address` into `--address=` lines
   when it generates `/var/etc/dnsmasq.conf.ndk` at S19. The phone gets the
   NAT64 answer on its first query after a reboot, before any watchdog starts.
2. **`/configs` for the scripts.** `/configs/vowifi/restore.sh` is called by
   `/configs/pre_app_boot.sh`, which `/etc/init.d/commit_image` (S99) runs
   directly with `sh`. It restores the scripts into `/etc`, re-ensures the UCI
   list, appends the sysctl and `firewall.user` hooks if missing, and starts
   the watchdog.

Do **not** use `/configs/mount_post_script.sh`: on this build
`/usr/exe/post_script.sh` runs it through `/sbin/saferun`, and `saferun` fails
here (`/sbin/customer_logset` is missing, rc=11/28).

Once running, the watchdog re-checks every 5 seconds:

- `/etc/firewall.user` re-applies the rules after every `fw3 reload`.
- A missing rule is restored even if a package or vendor script flushes it.
- The WAN prefix is detected at runtime. If the ISP changes it, radvd is
  rewritten and old proxy/`/128` entries are pruned.

`fw3 reload` briefly drops IPv6 forwarding. The IPsec tunnel usually
re-establishes on its own within a few seconds.

Tested: after `fw3 reload`, the `FORWARD_IPV6_PREFIX` ACCEPT rule and DNS DNAT
rules were present again as exactly one copy each (one prefix rule, one TCP and
one UDP DNAT rule), the watchdog count stayed at one, and the VoWiFi conntrack
flow returned to `[ASSURED]` without a phone reboot. During the reload the flow
showed `[UNREPLIED]` for up to about a minute before recovering.

---

## 9. Rollback

Use the repo script:

```sh
sh scripts/08-vowifi-ipv6-rollback.sh
```

Or do it manually:

```sh
# 1. Stop and disable the watchdog
/etc/init.d/vowifi-ipv6 stop
/etc/init.d/vowifi-ipv6 disable

# 2. Remove the firewall.user hook
sed -i '/^# VoWiFi IPv6 passthrough (dynamic prefix; idempotent)$/d' /etc/firewall.user
sed -i '/vowifi-ipv6-rules.sh/d' /etc/firewall.user

# 3. Remove the prefix ACCEPT rule
PREFIX=$(ip -6 route show dev "${WAN_DEV:-eth0}" proto kernel \
  | awk '$1 ~ /^[23][0-9a-fA-F]*:/ && $1 ~ /\/64$/ {print $1; exit}')
ip6tables -D FORWARD_IPV6_PREFIX -i "${LAN_DEV:-br-lan}" -s "$PREFIX" -j ACCEPT

# 4. Remove DNS DNAT
LAN_IP=$(ip -4 addr show dev "${LAN_DEV:-br-lan}" \
  | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)
iptables -t nat -D PREROUTING -i "${LAN_DEV:-br-lan}" ! -d "$LAN_IP/32" \
  -p tcp --dport 53 -j DNAT --to-destination "$LAN_IP"
iptables -t nat -D PREROUTING -i "${LAN_DEV:-br-lan}" ! -d "$LAN_IP/32" \
  -p udp --dport 53 -j DNAT --to-destination "$LAN_IP"

# 5. Remove proxy NDP and /128 routes
ip -6 neigh show proxy dev "${WAN_DEV:-eth0}" | while read -r addr rest; do
  case "$addr" in fe80:*|fd*|fc*) continue ;; esac
  ip -6 neigh del proxy "$addr" dev "${WAN_DEV:-eth0}"
  ip -6 route del "$addr/128" dev "${LAN_DEV:-br-lan}"
done

# 6. Restore the original radvd behavior (no prefix, no default route)
cat > /etc/radvd.conf <<EOF
interface ${LAN_DEV:-br-lan}
{
    AdvSendAdvert on;
    AdvManagedFlag off;
    AdvOtherConfigFlag off;
    AdvDefaultPreference low;
    AdvDefaultLifetime 0;
    MinRtrAdvInterval 200;
    MaxRtrAdvInterval 600;
};
EOF
kill -HUP $(pidof ndk_radvd)

# 7. Remove the installed files
rm -f /etc/vowifi-ipv6-rules.sh /etc/vowifi-ipv6.sh /etc/init.d/vowifi-ipv6

# 7b. Remove the ePDG AAAA override
rm -f /tmp/dnsmasq.ndk.d/zz-vowifi-epdg.conf
sed -i '/^# BEGIN vowifi-epdg$/,/^# END vowifi-epdg$/d' /etc/dnsmasq.ndk.conf 2>/dev/null || true
/etc/init.d/dnsmasq restart

# 8. Restore the resolver files if the watchdog changed them
if [ -d /etc/vowifi-ipv6.dns.bak ]; then
  for f in dns_resolv_ipv4.conf dns_resolv_ipv4_hsi.conf \
           dns_resolv_ipv4_iptv.conf resolv.conf; do
    cp -f "/etc/vowifi-ipv6.dns.bak/$f" "/etc/$f" 2>/dev/null || true
  done
  cp -f /etc/vowifi-ipv6.dns.bak/securedns_resolv_ipv4.conf /etc/configs/ 2>/dev/null || true
  cp -f /etc/vowifi-ipv6.dns.bak/resolv_global_v4_proxy.conf /configs/etc/ 2>/dev/null || true
  /etc/init.d/dnsmasq restart
  rm -rf /etc/vowifi-ipv6.dns.bak
fi
```

Reboot afterwards to confirm that the old behavior is fully restored.

> Rolling back removes IPv6 connectivity from LAN clients. If you still want
> IPv6 internet but not VoWiFi, keep the radvd and forwarding parts and remove
> only the DNS DNAT.

---

## 10. Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| Phone has no global IPv6 | radvd has no prefix or no default route | `ip -6 neigh show dev br-lan`, `grep prefix /etc/radvd.conf` |
| Phone has IPv6 but no replies | `FORWARD_IPV6_PREFIX` REJECT still wins | `ip6tables -S FORWARD_IPV6_PREFIX` |
| IKE goes out, no reply | proxy NDP or `/128` route missing | `ip -6 neigh show proxy`, `ip -6 route show \| grep /128` |
| DNS returns only A records | client bypasses router DNS | `iptables -t nat -S PREROUTING \| grep 53` |
| Tunnel is `[UNREPLIED]` | return path broken | `conntrack -L \| grep 4500`, packet capture |
| Works until reboot | watchdog not enabled | `ls -l /etc/rc.d/*vowifi*` |
| Works until `fw3 reload` | firewall.user hook missing | `tail -6 /etc/firewall.user` |
| Prefix changed, clients broken | old proxy/route still present | `tail -20 /tmp/vowifi-ipv6.log` |
| ePDG has no AAAA after a WAN event | Nokia rewrote the resolver files; DNS64 lost | `cat /etc/dns_resolv_ipv4.conf`, `nslookup -type=AAAA ipv4only.arpa 127.0.0.1`, `tail /tmp/vowifi-ipv6.log` |
| Phone keeps trying IPv4 ePDG | no DNS64 AAAA for the ePDG, or upstream DNS64 returns SERVFAIL | same checks as above; the log should show `resolver -> <UPSTREAM_DNS> (DNS64)` |
| IKE replies but ESP never returns | phone picked a native-IPv6 ePDG that this ISP cannot route back | `conntrack -L -f ipv6 \| grep 'proto=50'` shows outbound ESP with 0 reply; pin the hostname to a working NAT64 address (6.8) |
| Icon works, then dies after an ODU/gateway reboot | prefix rotated and the phone cached the old ePDG answer | `nslookup -type=AAAA <EPDG_FQDN> 127.0.0.1`, `uci show dhcp.ndk | grep address`; toggle airplane mode to flush the phone cache |
| Tunnel `[ASSURED]` but no Wi-Fi Calling icon | carrier IMS registration rejected | check the phone's Wi-Fi Calling setting, carrier provisioning and the ePDG hostname the phone resolves; the IPsec tunnel itself is up |

Useful logs:

```sh
logread | tail -100
tail -50 /tmp/vowifi-ipv6.log
```

---

## 11. Security notes

- LAN clients receive globally routable IPv6 addresses. That is normal IPv6,
  but it means NAT is no longer hiding them.
- The vendor IPv6 firewall still filters inbound traffic. Do not disable
  `ip6tables`, and do not add broad `ACCEPT` rules for `br-lan`.
- The fix adds exactly one prefix-scoped ACCEPT rule in
  `FORWARD_IPV6_PREFIX`; the final REJECT remains in place for everything else.
- Proxy NDP is added for addresses that appear as LAN neighbours **or** as
  IPv6 sources in `conntrack` within the current prefix. The watchdog prunes
  entries from an old prefix.
- The DNS DNAT redirects all LAN DNS to the router. While DNS64 is active the
  router resolver points at the upstream ISP resolver, so DNS-based ad
  filtering is off. Do not point the resolver at an untrusted server.

---

## 12. Sanitization

This document uses placeholders:

| Placeholder | Meaning |
|---|---|
| `<WAN_DEV>`, `<LAN_DEV>` | interface names, for example `eth0`, `br-lan` |
| `<WAN_PREFIX>` | global IPv6 `/64` prefix |
| `<GATEWAY_WAN_IPV6>` | gateway WAN IPv6 address |
| `<ROUTER_LAN_IP>` | gateway LAN IPv4 address |
| `<PHONE_IPV6>` | phone's global IPv6 address |
| `<EPDG_FQDN>` | carrier ePDG DNS name |
| `<EPDG_IPV4>`, `<EPDG_IPV6>` | ePDG addresses |
| `<EPDG_NAT64_IPV6>` | NAT64 representation of the ePDG |
| `<REACHABLE_NODE_LAN_IP>` | LAN address of a node used as SSH jump host |

Do not publish real prefixes, public addresses, MAC addresses, phone addresses
or packet captures. See [`SANITIZATION.md`](SANITIZATION.md).

---

## 13. FAQ: default behaviour, persistence and other phones

### Why does Wi-Fi Calling not work on this gateway out of the box?

Four independent defaults all break it at the same time:

1. **No global IPv6 on the LAN.** `ndk_radvd` ships `AdvDefaultLifetime 0` and
   no `prefix` block, so clients get only a link-local address and have no IPv6
   source to reach the ePDG with.
2. **The vendor prefix policy rejects it anyway.**
   `FORWARD_IPV6_PREFIX` ends with
   `-i br-lan -j REJECT --reject-with icmp6-policy-fail`, which runs before the
   generic `RELATED,ESTABLISHED` accept.
3. **DHCP hands out third-party DNS** that does not synthesise DNS64/NAT64
   AAAA records for IPv4-only ePDG names.
4. **The carrier side is broken too.** IPv4 IKEv2 to the ePDG gets no reply at
   all, and the phone's home ePDG publishes a native IPv6 address whose **ESP
   replies never come back** from this ISP.

So the default state is: the phone has no usable IPv6 path, falls back to the
dead IPv4 ePDG, and Wi-Fi Calling never registers. Nothing on the phone is
misconfigured; the path is missing end to end.

### Is the fix permanent across reboots?

Yes, with `scripts/09`. It was verified on hardware after a full gateway
reboot: the UCI ePDG override survived, `dnsmasq` generated the `address=`
lines at S19, the S99 hook restored the scripts and started one watchdog, and
the phone re-established its own IPsec flow (`dport=4500`, `[ASSURED]`)
without any manual step.

Two layers make that work: UCI `dhcp.ndk.address` for the DNS answer (live
before `dnsmasq` finishes starting) and `/configs/vowifi` + the vendor hook
`/configs/pre_app_boot.sh` for the scripts and watchdog.

### Does it also work for Android?

Yes. Android and iOS use the same 3GPP ePDG discovery: the FQDN is built from
the SIM's MCC/MNC, then IKEv2 on UDP 500/4500 with ESP. Everything the fix
changes is on the network side, so any phone that supports carrier Wi-Fi
Calling benefits:

- Android needs **Wi-Fi Calling enabled** in Settings and carrier provisioning
  on the SIM (the same requirement as on mobile data).
- Because `address=` also suppresses the ePDG's `A` record, Android cannot fall
  back to the dead IPv4 ePDG; it uses the NAT64 AAAA like the iPhone.
- Android's per-network MAC randomisation does not matter: the watchdog learns
  client addresses from `conntrack`, not from a fixed MAC list.
- If a phone shows "Wi-Fi Calling" but calls fail, check the carrier/IMS side;
  an `[ASSURED]` ESP flow means the network path is fine.
- Samsung devices can cache an old ePDG address inside `com.sec.epdg` and keep
  sending IKE there even when DNS returns the right NAT64 answer. If the phone
  retransmits `IKE_SA_INIT` to an unreachable address and ends with
  `ERIS_NO_IKE_SA_INIT_RESPONSE`, clear the cache once with
  `adb shell pm clear com.sec.epdg`, then toggle Wi-Fi Calling off/on. See
  `TROUBLESHOOTING.md` ("Wi-Fi Calling does not register").

If Android or a tablet never registers, first check whether it even sends an
ePDG query:

```sh
tcpdump -i br-lan -n 'udp port 53 or udp port 500 or udp port 4500'
```

Toggle Wi-Fi Calling off/on while it runs. No DNS query for
`epdg.epc.mnc<mnc>.mcc<mcc>.pub.3gppnetwork.org` means the phone's IMS stack is
not starting discovery. That is a device/SIM issue, not a router issue: enable
Wi-Fi Calling **for that SIM** (dual-SIM phones have a per-SIM toggle), reboot
the phone, check for a carrier-settings update, and confirm the carrier has
provisioned VoWiFi for that number. Wi-Fi-only tablets have no VoWiFi at all.

### What about 464XLAT / CLAT?

Not needed. The phone gets a real global IPv6 address from the passthrough, so
it speaks IPv6 natively. NAT64 is used only for the IPv4-only ePDG, through the
stable `64:ff9b::/96` prefix.
