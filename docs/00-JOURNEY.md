# 00 — The full sequence

This is the long version: 14 phases, each with the problem, the actual cause,
the commands that were run, and what came back. It is written in the order the
work happened, because several problems only became visible after the previous
one was fixed.

```text
Hardware   Nokia Beacon 3.1 / AAP321NK, 1 gateway + 3 mesh nodes
Firmware   OpenWrt 19.07-SNAPSHOT, kernel 5.4, vendor layer (ddm, websocket,
           cfgcli, wlanconfig, EasyMesh controller)
Backhaul   wireless, 5 GHz, ath16 (mesh point)
Clients    iPhone, iPad, laptop, Android phone, Android tablet, TV
LAN        192.168.1.0/24, gateway 192.168.1.1, nodes .6 .7 .22
```

Placeholders used below: `<MAIN_SSID>`, `<DEFAULT_NOKIA_SSID>`, `<WIFI_PASSWORD>`,
`<SERIAL>`, `AA:BB:CC:DD:EE:FF`, `192.168.1.x`. See `SANITIZATION.md`.

---

## Phase 0 — Symptoms and baseline

**Problem.** Four different complaints, which turned out to be three unrelated
faults:

1. The Nokia WiFi app says **"Can't find your Nokia WiFi device"** on the first
   open; the second or third open works.
2. The app logs in and shows the SSID, but **Devices → Connected** is empty and
   **Network → Map** shows only "Internet" and the gateway — the mesh nodes
   never appear.
3. The Wi-Fi works, but it is slow and phones do not move between nodes.
4. After some hours everything feels laggy, on several devices at once.

**First rule: change nothing until you have a baseline.** Everything below is
read-only.

```sh
# who am I, what firmware
cat /etc/openwrt_release; uname -a
cat /configs/map_role          # Controller / Agent

# radios
iw dev | grep -E 'Interface|channel|ssid'
iw dev ath11 info
iwconfig ath11 | grep -i tx-power

# is anything of the app layer even running?
netstat -lntp | grep -E ':8099|:80'
ps w | grep -E '[d]dm|[w]ebsocket'

# wireless config (mask the keys!)
uci show wireless | grep -vE 'key|password|psk'

# backhaul
iw dev ath16 link
```

**Result.**

```text
netstat: no line for 8099
ps w   : no ddm, no websocket
ath11  : channel 52 (5260 MHz), width: 160 MHz
txpower: 30 dBm
```

So the radios were fine; the **app backend simply did not exist**. That is why
symptom 1 and 2 are one problem, and symptom 3/4 are another.

---

## Phase 1 — Access: SSH key, no password, no telnet

**Problem.** Everything else needs root SSH on four units, and it must survive a
reboot. `/etc` on these units is an **overlay on tmpfs**: only `/configs`,
`/logs`, `/opt` and `/backup` survive. Any key or config written to `/etc` is
gone after a reboot.

**Cause.** The vendor restores `/etc/dropbear` and `/etc/config/dropbear` at boot
from the list in `/rom/etc/HB_Config.json`
(`OverlayParams.OverlayPersistentFileList` → `/configs/overlay/...`). So the key
has to live in `/configs/overlay/etc/dropbear/`, not in `/etc/dropbear/`.

**Commands.**

```sh
mkdir -p /configs/overlay/etc/dropbear
echo "ssh-ed25519 AAAA... your-comment" > /configs/overlay/etc/dropbear/authorized_keys
chmod 700 /configs/overlay/etc/dropbear
chmod 600 /configs/overlay/etc/dropbear/authorized_keys

cat > /configs/overlay/etc/config/dropbear <<'EOF'
config dropbear
	option PasswordAuth 'off'
	option RootPasswordAuth 'off'
	option Port '22'
	option IdleTimeout '300'
EOF
sync
```

Two traps, both hit for real:

- The vendor dropbear init has **no `AuthorizedKeysFile` option**; dropbear
  always reads `/etc/dropbear/authorized_keys` and the boot process fills it
  from `/configs/overlay`. Writing the option does nothing.
- `uci set dropbear.@dropbear[0]...` on a board that has **no section** produces
  an empty config and **dropbear never starts** (port 22 closed). Write the
  whole `config dropbear` block instead.

Then close the vendor telnet fallback. `/etc/init.d/telnet` and
`/etc/rc.d/S50telnet` are recreated at every boot, and the vendor `crond`
instances did **not** execute a job appended to `/configs/wifi/root` in testing,
so cron is not a reliable guard. Use the firewall, which *is* in the vendor's
persistent list:

```sh
cat > /configs/wssh/fw_block_telnet.sh <<'EOF'
#!/bin/sh
iptables -C INPUT -p tcp --dport 23 -j DROP 2>/dev/null || \
    iptables -I INPUT 1 -p tcp --dport 23 -j DROP 2>/dev/null
exit 0
EOF
chmod 755 /configs/wssh/fw_block_telnet.sh

uci add firewall include
uci set firewall.@include[-1].path='/configs/wssh/fw_block_telnet.sh'
uci set firewall.@include[-1].type='script'
uci set firewall.@include[-1].reload='1'
uci commit firewall
/etc/init.d/firewall reload
```

The DROP is inserted **above** the vendor rule
`INPUT_LAN_ACCESS ... --dport 23 -j ACCEPT`, so telnetd may still listen but
nothing can connect. Verified from a LAN PC: `tcp22=True`, `tcp23=False`,
still true after a reboot on three nodes.

**Result.** Key-only SSH on all four units, `ps w | grep [d]ropbear` shows the
`-s -g` flags (key-only), port 23 dropped. Verified across a reboot — that is
the only test that counts on this firmware.

**One more access trap.** The gateway's own bridge filter isolates its client
VAPs from the rest of the bridge
(`ebtables -L FORWARD`: `-i ath0 -o ! eth0+ -j DROP`), so a PC on the gateway
SSID cannot reach a mesh node on TCP 22 even when the gateway can. The boot hook
inserts ACCEPT rules above those DROPs for the IPs listed in
`/configs/wsfix/mesh_node_ssh_ips`. It never deletes a vendor rule.

---

## Phase 2 — First open: "Can't find your Nokia WiFi device"

**Problem.** The app times out on discovery when it is cold.

**Cause.** The app fires four parallel `GET /login_app.cgi?chk` probes and waits
for all of them. On this build each probe costs 1.7–2.6 s and they serialise, so
the first open waits 5–9 s and gives up. On the second open the app is warm
enough.

Measured before:

```sh
time curl -s -o /dev/null 'http://192.168.1.1/login_app.cgi?chk'
# real 0m 2.1s
```

**Fix.** A `mod_magnet` Lua cache in front of lighttpd (`appcache.lua`), plus a
background refresher that re-validates the cached responses so a stale cache can
never answer with `403`.

```sh
sh /configs/wsfix/install_appcache.sh
```

The installer adds a marked block to `/webs/config/lighttpd.conf`:

```text
# wsfix appcache begin
magnet.attract-physical-path-to = ( "/webs/appcache/appcache.lua" )
# wsfix appcache end
```

and reloads lighttpd with `kill -USR1` (no config rewrite, no downtime).

**Result.**

```sh
curl -s -o /dev/null -w '%{time_total}s\n' 'http://192.168.1.1/login_app.cgi?chk'
# 0.012s
curl -s -D - -o /dev/null 'http://192.168.1.1/login_app.cgi?chk' | grep -i x-ws-cache
# X-WS-Cache: hit
```

First open now resolves immediately. If discovery ever answers
`{"result":-1,"reason":403}`, the cache was poisoned by a failed refresh:
delete `/webs/appcache/*.html` and run `appcache_refresh.sh --once`. (Real
cause: `/tmp/cgi_app_session_nor1` was root-owned and must be `appService`.)

---

## Phase 3 — 8099: make `ddm` and `websocket` run

**Problem.** Even with discovery fixed, the app shows **0 Connected**.

**Cause.** The app's live data comes from a local WebSocket server on **TCP
8099**, which is spawned by `/usr/bin/ddm` over the UNIX socket `/tmp/wsappl`.
Nothing starts `ddm`:

- no init script references it,
- the `pcd` rule that should launch it runs a helper that only copies JSON,
- so `websocket` is never spawned and 8099 answers with a TCP reset.

Second trap: **it must run as `appService`**. Started as root, the credential
socket `/tmp/wsappl` is `root:root 0640`; the login CGI (`appService`) cannot
push credentials, every client is rejected and then IP-blocked for 30 minutes.

**Commands.**

```sh
# what is there
ls -l /usr/bin/ddm /usr/bin/websocket
su appService -s /bin/sh -c 'id'      # must work

# start it correctly (runtime only; phase 5 makes it permanent)
sh /app-wsfix/scripts/01-start-services.sh

# check
netstat -lntp | grep 8099
ps w | grep -E '[d]dm|[w]ebsocket'
ls -l /tmp/wsappl
```

**Result.**

```text
tcp  0  0 0.0.0.0:8099 0.0.0.0:*  LISTEN  1234/websocket
1233 appService  /usr/bin/ddm
1234 appService  /usr/bin/websocket
srw-r----- 1 appService appService /tmp/wsappl
```

The app now connects, but **Connected is still empty**. That is phase 4.

---

## Phase 4 — The SSID-table ABI mismatch (the actual empty list)

**Problem.** `websocket` is up, the app logs in, the list is empty.

**Cause.** `ddm` was built against a **12-entry** SSID table and reads the count
at `buffer+0x3FC`; the `libnal.so` shipped on this firmware fills **8 entries**
and writes the count at `buffer+0x2A8`. `ddm` reads 0, gives every Wi-Fi client
interface type `0`, marks it inactive, and the app filters it out.

Evidence in the ddm log:

```text
SSID Info  total_ssids: 0
opermode update ,unable to get root node
```

Patching `libnal.so` would affect every process that links it, so only `ddm` is
patched: four load instructions are retargeted from `[fp,#-0x14]` to
`[fp,#-0x168]`.

| Offset | Original | Patched | Instruction |
|---|---|---|---|
| `0x225e4` | `E51B5014` | `E51B5168` | `ldr r5,[fp,#-0x14]` → `[fp,#-0x168]` |
| `0x22600` | `E51B3014` | `E51B3168` | `ldr r3,...` |
| `0x227a0` | `E51B3014` | `E51B3168` | `ldr r3,...` |
| `0x227b0` | `E51B2014` | `E51B2168` | `ldr r2,...` |

**Commands.**

```sh
# 1. take a copy of the unit's own ddm (never download one)
scp -O root@192.168.1.1:/usr/bin/ddm ./ddm.orig

# 2. patch it on the PC; it refuses if the original words are not there
python app-wsfix/scripts/apply-ddm-patch.py ddm.orig ddm.patched
# original ddm        : eecae9adc8185a86e0b291b68253c305
# patched  ddm (ssid) : 6a522bd39000d8640d0d88da7ed2ecf8
# patched  ddm (default): cb8c9de269b5557ada155ad8d1daa3ae

# 3. upload and swap, keep the original next to it
scp -O ddm.patched root@192.168.1.1:/configs/wsfix/ddm.patched
ssh root@192.168.1.1 'cp /usr/bin/ddm /configs/wsfix/ddm.orig.stock;
                      cp /configs/wsfix/ddm.patched /usr/bin/ddm;
                      md5sum /usr/bin/ddm'

# 4. restart the chain, never just one of them
for p in $(pidof websocket); do kill "$p"; done
for p in $(pidof ddm); do kill "$p"; done
rm -f /tmp/wsappl
start-stop-daemon -S -b -x /usr/bin/ddm
```

**Result.**

```text
SSID Info  total_ssids: 8
... "active":"1"  "L2State":"Authorized"  "interface":"802.11g"
```

and the app's **Devices → Connected** is populated; **Network → Map** shows the
mesh nodes. This was confirmed with a WebSocket capture
(`app-wsfix/docs/05-VERIFICATION.md`), not just by looking at the phone.

> A second firmware build existed in the field
> (`353a36d8f1e9662be8800bea7bf72598`) where the same function sits `+0x40`
> later. The patcher accepts it and applies the SSID fix only. Unknown hashes
> are refused — that is deliberate.

---

## Phase 5 — Persistence: survive a reboot

**Problem.** All of phase 2–4 lives in RAM. One reboot and the app is broken
again.

**Cause.** rootfs is an overlay on tmpfs. Only `/configs` survives.

**Fix.** Everything is stored under `/configs/wsfix/` and hooked into `fw3`,
which sources script includes at boot:

```sh
sh app-wsfix/scripts/install-hook.sh
```

The hook (`ws_app_boot.sh`) runs, in order:

1. re-apply `ddm.patched` if `/usr/bin/ddm` does not match its md5,
2. recreate `/tmp/ws_cfg.conf` and `/flash/ws_settings.dat` as `appService`,
3. start `ddm` (which spawns `websocket` on 8099),
4. re-add the `mod_magnet` fast path and start the cache refresher,
5. copy the dashboard into tmpfs,
6. re-add the 802.11v roaming cron line if `roam_steer.sh` is installed
   (phase 11) — the vendor rewrites `/configs/wifi/root` on some events,
7. run one watchdog that restarts `ddm` if it dies or 8099 stops listening.

Verify the hook is registered, then reboot and verify again:

```sh
uci show firewall | grep ws_app_boot
# firewall.ws_app_boot=include
# firewall.ws_app_boot.type='script'
# firewall.ws_app_boot.path='/configs/wsfix/ws_app_boot.sh'
```

**Result after a real reboot** (the only meaningful test):

```text
netstat -lntp | grep 8099        -> LISTEN
md5sum /usr/bin/ddm              -> cb8c9de269b5557ada155ad8d1daa3ae
ps w | grep ddm                  -> appService
curl login_app.cgi?chk           -> 0.011s, X-WS-Cache: hit
app                              -> devices visible on first open
```

`verify.sh` reports 10/10 PASS after the reboot.

---

## Phase 6 — Cosmetics: the Beacon 3.1 icon and device categories

**Problem.** The app draws a generic box for the gateway and every mesh point,
and every device is categorised **Other**.

**Cause.** The unit reports its model as `AAP321NK` (`"gwmodel"` in
`/login_app.cgi?chk`, `"modelName"` in the WebSocket `MeshNetwork` /
`MeshNodeAdded` frames). The router's own web UI maps `AAP321NK` to the Beacon
tower icon; the mobile app does not, so it falls back to a generic icon.
Categories are `OTHER` in the vendor device map until something sets them.

**Commands.**

```sh
# 1. the string the app sees on discovery
scripts/appcache/appcache_refresh.sh rewrites "gwmodel":"AAP321NK"
                                   -> "gwmodel":"Beacon 3.1"

# 2. the string ddm sends over WebSocket
#    default mode of apply-ddm-patch.py stores "Beacon 3.1\0" in an unused
#    .rodata gap (0x0a2be8) and patches meshctl_getModelName (0x77324)
#    so AAP*/empty/offline extenders report "Beacon 3.1" and other models
#    are preserved. --ssid-only skips this.

# 3. categories
for i in $(seq 1 60); do
  m=$(cfgcli -g "InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.$i.MACAddress" 2>/dev/null | cut -d= -f2)
  [ -n "$m" ] || continue
  h=$(cfgcli -g "InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.$i.HostName" 2>/dev/null | cut -d= -f2)
  c=$(cfgcli -g "InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.$i.DeviceCategory" 2>/dev/null | cut -d= -f2)
  echo "$i|$m|$h|$c"
done

cfgcli -s InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.5.DeviceCategory LAPTOP
cfgcli -s InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.6.DeviceCategory PHONE
cfgcli -s InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.4.DeviceCategory TABLET
cfgcli -s InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.20.DeviceCategory WEARABLE

# reload the map into ddm's btree
for p in $(pidof websocket); do kill "$p"; done
for p in $(pidof ddm); do kill "$p"; done
rm -f /tmp/wsappl
start-stop-daemon -S -b -x /usr/bin/ddm
```

Valid category keys are a fixed uppercase set: `LAPTOP`, `PHONE`, `TABLET`,
`WEARABLE`, `PC`, `TV`, `AUDIO`, `CAMERA`, `CONSOLE`, `PRINTER_SCANNER`,
`SMART_HOME`, `STREAMING_DEVICE`, `VOICE_ASSISTANT`, `NETWORK`, `APPLIANCE`,
`OTHER`. There is no `IPHONE` or `WATCH` key — unknown strings silently fall
back to `Other`.

Note: `cfgcli -s` takes the value **without** a `v` token, and it writes flash,
so it persists. A phone that rotates its private Wi-Fi MAC creates a new
`DeviceMap` entry that starts as `OTHER` again.

**Result.** The map shows the Beacon tower icon for the gateway and all nodes;
Connected shows phone/tablet/laptop instead of `Other`. Force-quit the app once
so it starts a fresh session — it only rebuilds the list on a new session.

---

## Phase 7 — A local dashboard, because the app has no width data

**Problem.** The app payload carries **no per-client channel width**, and the
app only rebuilds the Connected list when a new session starts. So "is my iPhone
on 160 MHz?" cannot be answered from the app at all.

**Fix.** A small read-only page served by the stock lighttpd:

```text
http://192.168.1.1/wsfix/
```

It shows hostname/IP/MAC, SSID, band, channel, **width (160/80/40/20)**, PHY mode
(`11ax HE160`, `11ac VHT160`, `11n HT20`), TX/RX rate, RSSI, associated time and
blocked state, refreshing every 10 s. Mesh nodes are listed from the controller
snapshot, so a newly onboarded node appears within one refresh.

Two details that matter for correctness:

- For gateway clients, width and mode come from the driver's per-station
  `MODE` token — two clients on the same HE160 radio are labelled by what each
  one actually negotiated.
- For clients on a mesh node, RSSI/rate/band come from the mesh stack, but the
  width is taken **from that node's serving radio**, because the controller's
  per-STA `max-bandwidth` under-reports 11ax Apple devices on this firmware.
  If you need one number that is always right, use `apstats -s -m <mac>` and
  read `Band Width` (see phase 13).

**Performance.** The page was initially slow because every asset was re-fetched.
CSS/JS under `/web_whw` now get long-lived cache headers (hashed files are
immutable; `index.html` and the CGIs are `no-store`), and `install_appcache.sh`
seeds the discovery cache.

**Result.** Repeat load ~**122 ms**; per-client width visible without touching
the phone. Read-only, LAN only.

---

## Phase 8 — Wi-Fi round 1: steering, 2.4 GHz, dead SSID, 160 MHz

**Problem.** The Wi-Fi "works" but is unmanaged: one unused test SSID is still
beaconing, 2.4 GHz is on a channel every unit shares, and there is no band
steering.

### 8.1 Band steering

The gateway had Nokia `ssid-steering` installed but disabled.

```sh
uci set ssid-steering.global.enable='1'
uci set ssid-steering.global.private_vaps='ath0'
uci set ssid-steering.global.public_vaps='ath1'
uci commit ssid-steering
/etc/init.d/ssid_steering restart
ps w | grep -i ssidsteer | grep -v grep
```

Result: `private=ath0 public=ath1`, daemon running
(`/etc/config/ssid-steering.conf`).

### 8.2 2.4 GHz channel

Configured for ch6, actually running on ch1, with the nodes also on ch1.

```sh
uci set wireless.wifi0.channel='11'
uci set wireless.wifi0.default_channel='11/20'
uci set wireless.wifi0.previous_channel='11/20'
uci commit wireless
wifi reload
```

On the gateway the vendor DB wins at boot, so it also has to be set there:

```sh
for n in 1 2 3 4; do
  cfgcli -s InternetGatewayDevice.LANDevice.1.WLANConfiguration.$n.Channel 11
done
```

Result: 2.4 GHz on ch11 on every unit, no two neighbours on the same
non-overlapping channel.

### 8.3 The test SSID

Gateway, full reload is fine:

```sh
uci set wireless.ath03.disabled='1'
uci commit wireless
wifi reload
uci get wireless.ath03.disabled          # 1
hostapd_cli -p /var/run/hostapd-wifi0 -i ath03 status   # state=DISABLED
```

Node, **do not reload** (it drops the backhaul for the whole mesh). Disable the
BSS directly in hostapd:

```sh
uci set wireless.ath01.disabled='1'
uci commit wireless
hostapd_cli -p /var/run/hostapd-wifi0 -i ath01 disable
hostapd_cli -p /var/run/hostapd-wifi0 -i ath01 status     # state=DISABLED
```

### 8.4 5 GHz: 160 MHz

The backhaul had already negotiated 2x2 HE160 at 864/864 and 576/432 Mbps, and
160 MHz gave the fastest client link (1170/1733 Mbps), so the width stayed. Only
the channel was moved — twice, see phase 12, which is where the real lesson is.

**Result.** Clean 2.4 GHz plan, one dead SSID gone, steering on, 5 GHz at
160 MHz.

---

## Phase 9 — The lag: DNS cache and config drift

**Problem.** "Everything is laggy" — but not always, and not on every device.

Two boring causes were found and fixed before blaming the radios:

**9.1 DNS.** Every lookup went upstream; a cold lookup cost 40–120 ms on top of
the connection setup.

```sh
uci set dhcp.@dnsmasq[0].cachesize='2000'
uci set dhcp.@dnsmasq[0].min_cache_ttl='120'
uci commit dhcp
/etc/init.d/dnsmasq restart
```

Result: cache hits answer in **~0 ms** (`nslookup` from the router), and the
second page load of any site is visibly faster.

**9.2 Config drift.** `uci` and the live hostapd configs disagreed after several
`wifi reload`s: on-disk `/var/run/hostapd-ath11.conf` said `channel=52` while the
radio was on another channel, and node `uci` still had the old channel. The
drift checker diffs the three sources that matter:

```sh
sh wifi-optimization/scripts/06-check-drift.sh
```

It compares `uci` -> generated hostapd config -> live `iw` state and prints what
disagrees. On nodes the `uci` channel is regenerated at boot from the vendor DB,
so **`cfgcli` is the value that counts**, not `uci`.

**Still laggy?** After 9.1/9.2 the remaining latency was the ISP itself: the
gateway saw ~55 ms to 8.8.8.8 with 0% loss, first hop 1.2 ms. That is the
baseline, not the Wi-Fi. Which led to phase 10–12.

---

## Phase 10 — Wi-Fi 6 and 802.11r/k/v on all four units

**Problem.** The radios were not actually running 802.11ax, and there was no fast
transition or roaming assistance.

**Cause (important).** Setting `uci wireless.wifi1.hwmode='11axa'` looks right
and even survives in `uci`, but the vendor DM DB regenerates the radio config at
boot. The only value that sticks is
`InternetGatewayDevice.LANDevice.1.WLANConfiguration.N.Standard`.

**What was changed** (`scripts/11-ft-ax-apply.sh`, idempotent):

| Item | Value |
|---|---|
| 2.4 GHz standard | `WLAN1..4.Standard = b,g,n,ax` |
| 5 GHz standard | `WLAN5..10.Standard = a,n,ac,ax` |
| FT on client VAPs | `ieee80211r=1`, `mobility_domain=a1b2`, `ft_over_ds=1`, `ft_psk_generate_local=1` |
| 11v / 11k | `bss_transition=1`, `wnm_sleep_mode=1`, `rrm=1` |
| NAS ID | `nasid=<VAP MAC, uppercase>` |
| Security | mixed everywhere: `11iandWPA3`; `ath11` = `psk2+ccmp` + `sae=1` |
| MAC filter | empty deny list -> `macfilter_enable=0`, `macfilter=allow` |
| Backhaul VAPs | `ath14`/`ath15` untouched |

```sh
sh wifi-optimization/scripts/11-ft-ax-apply.sh --yes
```

**Warning that was learned the hard way:** `wifi reload` drops every radio, the
5 GHz backhaul stays down 60–120 s and each node disappears from the LAN for
2–3 minutes. Do not "fix" a node that looks dead during that window. If a unit
must be changed, change it with `--no-reload` and reboot that unit instead.

**Result (live hostapd, all four units).**

```text
ath0/ath1   ieee80211ax=1  ieee80211w=0  wpa_key_mgmt=WPA-PSK FT-PSK
ath11       ieee80211ax=1  ieee80211w=1  wpa_key_mgmt=WPA-PSK FT-PSK FT-SAE SAE
            sae_require_mfp=1
```

`05-verify.sh` → **10/10 PASS**.

---

## Phase 11 — Roaming: 802.11v BTM, and why the first thresholds were wrong

**Problem.** Phones are sticky. 802.11r makes the *handoff* fast and 802.11k
gives neighbour reports, but nothing tells the client "move now", so it stays on
the AP it first joined even when another node is 30 dB stronger.

**Fix.** `roam_steer.sh`: a cron job, once a minute, on every unit. It reads
`wlanconfig`, finds clients below the threshold, asks hostapd to send a **BSS
Transition Management Request** for the best neighbour, and logs the result.
Clients that do not support 11v ignore it (no disconnect). It never changes
Wi-Fi, SSID or channel.

```sh
# config
cp roam.conf /configs/wsfix/roam.conf

# run it once by hand
sh /configs/wsfix/roam_steer.sh -v

# make it recurring (no nohup on this firmware; the vendor cron is the
# only one that actually runs on these units)
crond -c /configs/wifi
echo '* * * * * /configs/wsfix/roam_steer.sh' >> /configs/wifi/root
```

**Result of the live test.** Forcing the laptop to a weak AP: it moved
`.6 → .7` in about **1 second** after the BTM request.

**Then the phone looked laggy — because the assistant was too aggressive.**
With `ROAM_THRESH=-72`, `ROAM_SAMPLES=2`, `ROAM_COOLDOWN=180` the iPhone was
kicked at **-73 dBm** and again at **-79 dBm** while it was still perfectly
usable; every BTM forces a reassociation, which the user feels as a stutter.
Thresholds were relaxed on all four units:

```text
ROAM_THRESH  -72 -> -78      only act when the link is genuinely bad
ROAM_SAMPLES   2 -> 3        three consecutive minutes
ROAM_COOLDOWN 180 -> 300     5 minutes between requests per client
ROAM_MIN_CONN  120           ignore just-connected clients
ROAM_BAN      1800           client came straight back -> leave it alone
ROAM_HARD_KICK 0             BTM only, the phone decides
```

**Lesson:** steering is not free. Kicking a client that is fine creates exactly
the lag you were trying to remove.

---

## Phase 12 — The 160 MHz saga (and what actually fixed the lag)

**Problem.** iPhone and iPad would not show 160 MHz. The laptop did (Intel
ignores the Apple rule).

**Why.** India allows 160 MHz only in one block:

| Range | 20 MHz channels | Max width |
|---|---|---|
| 5150–5250 | 36–48 | 80 MHz |
| 5250–5350 | 52–64 | 80 MHz |
| 5470–5725 | 100–140 | **160 MHz** |
| 5725–5875 | 149–165 | 80 MHz |

Because 5.15–5.35 GHz is capped at 80 MHz, an AP running **160 MHz on ch36 or
ch52** still makes Apple clients negotiate **80 MHz**. Only ch100–140 gives them
HE160.

### Attempt 1 — ch100 + 160 MHz

```sh
start-stop-daemon -S -b -m -p /tmp/5g.pid -x /bin/sh -- /configs/wsfix/12-5g-ch100-160.sh
```

Confirmed: iPhone and iPad both reported `IEEE80211_MODE_11AXA_HE160`.

But it was worse in practice: 5.6 GHz has a smaller cell, the mesh re-formed into
a deeper chain, and ping went up. Reverted.

### Attempt 2 — ch36 + 160 MHz (non-DFS)

Same 160 MHz block, non-DFS primary. Laptop `VHT160`, Apple back to HE80, and
the lag got **worse**, not better:

```text
laptop -> node .6   2/30 loss, max 991 ms
Samsung tablet      avg 584 ms, max 2038 ms
iPhone              avg 47-72 ms
```

### The actual cause: TX power

```sh
iwconfig ath11 | grep -i tx-power
# ch36 -> 30 dBm
# ch52 -> 24 dBm   (DFS bands are capped by the regulatory domain)
```

Four APs at **30 dBm** in one house overlap heavily: the phone sees 2–3 APs at
almost the same level, does not know which to stay on, retries go up, and the
link becomes asymmetric (the AP shouts, the phone's small antenna cannot answer
as loudly). ch52 keeps the same 160 MHz block and drops to 24 dBm by itself.

**Final state, restored and verified on all four units:**

```sh
B=InternetGatewayDevice.LANDevice.1.WLANConfiguration
for n in 5 6 7 8 9 10; do cfgcli -s $B.$n.Channel 52; done
uci set wireless.wifi1.channel='52'
uci set wireless.wifi1.htmode='HT160'
uci commit wireless
```

```text
Controller  live: channel 52 (5260 MHz), width: 160 MHz   txp: 24 dBm
Node .6     live: channel 52 (5260 MHz), width: 160 MHz   txp: 24 dBm
Node .7     live: channel 52 (5260 MHz), width: 160 MHz   txp: 24 dBm
Node .22    live: channel 52 (5260 MHz), width: 160 MHz   txp: 24 dBm
```

Latency after the change (laptop, 5 GHz, -23 dBm):

```text
laptop -> gateway   0% loss  min 3    avg 8     max 49 ms
laptop -> .6        0% loss  min 5    avg 7.1   max 16 ms
laptop -> .7        0% loss  min 1    avg 4.2   max 40 ms
laptop -> 8.8.8.8   0% loss  min 49   avg 60.1  max 77 ms   (ISP)
```

**Takeaway:** in a dense mesh, 24 dBm beats 30 dBm. Coverage comes from having
four APs, not from each one shouting.

Observed but not actionable: `athstats` showed high `coex_abort_mpdu_cnt`
(gateway 623k, .7 224k, .6 139k, .22 62k) and `mpdus_ack_failed` (65k/17k/2.2k/
3.4k). These track the number of clients and a busy 2.4 GHz band; they dropped
along with the retries once the 5 GHz power was corrected.

---

## Phase 13 — Verification, and proof that it survives a reboot

**Per unit.** The authoritative per-client width is `apstats`, not the
controller's `max-bandwidth`:

```sh
apstats -s -m AA:BB:CC:DD:EE:FF | grep -E 'Band Width|Average (Tx|Rx) Rate|chainmask'
# Band Width = 160
# Average Tx Rate (kbps) = 1201000
# Average Rx Rate (kbps) =  286800
# chainmask (NSS) tx(2) rx(2)
```

**Whole network from a PC.**

```powershell
.\wifi-optimization\scripts\check-160.cmd
```

```text
Device               Unit     VAP   Width Mode                       Rate        RSSI
Laptop             Node .6  ath1  160   IEEE80211_MODE_11AC_VHT160 526M/1733M  -36
iPad                 Node .7  ath11 160   IEEE80211_MODE_11AXA_HE160 6M/864M     -52
iPhone               Node .6  ath11 160   IEEE80211_MODE_11AXA_HE160 1080M/960M  -51
Tablet     Node .22 ath0  20    IEEE80211_MODE_11AXG_HE20  229M/1M     -62
Redmi-phone        Gateway  ath0  20    IEEE80211_MODE_11NG_HT20   96M/96M     -60
3 of 5 clients on 160 MHz.
```

The two 20 MHz rows are 2.4 GHz devices — 20 MHz is correct for them.

**Backhaul health** (`diagnostics/topo2.sh`), which is what actually decides
whether a node feels slow:

```text
.6   peer gateway  -64 dBm  3878/3878 Mbps
.7   peer gateway  -67 dBm  1273/1273 Mbps
.22  peer gateway  -79 dBm   600/3918 Mbps     <- weakest link, reposition it
```

**Reboot proof.** `.22` rebooted:

```text
~3 min later:  5 GHz  : channel 52 (5260 MHz), width: 160 MHz
               5 GHz tx: 24 dBm
               cfgcli WLANConfiguration.5.Channel = 52
               backhaul: -70 dBm, 1273/1273 Mbps
               roam cron: 1 line
```

All four units read back `cfgcli ...Channel=52`, so a gateway or node reboot
comes back on ch52/160 at 24 dBm without any manual step.

---

## Phase 14 — Dashboard hardening: noindex, password, per-node sensors

**Problem.** After phase 7 the dashboard was useful but open: any phone on the
main SSID could open `http://<ROUTER_IP>/wsfix/` and read every hostname, IP,
MAC, RSSI and width. There was no `noindex` either. And the status strip only
knew about the gateway, so a node that was cooking or out of RAM looked fine.

### 14.1 `noindex` (no restart, no risk)

Two lines, because the page and the JSON API have separate headers:

```html
<!-- index.html -->
<meta name="robots" content="noindex, nofollow, noarchive, nosnippet">
<meta name="referrer" content="no-referrer">
```

```sh
# api.cgi: add to the response headers
printf 'Content-Type: application/json\r\nCache-Control: no-store\r\nX-Robots-Tag: noindex, nofollow, noarchive\r\n\r\n'
```

This only stops a crawler that is already inside the LAN. The WAN was never
exposed: the zone WAN `input` policy is `REJECT` and the uplink address is
private, so no search engine can reach the page in the first place.

### 14.2 Password without restarting lighttpd

The obvious fix — `mod_auth` + an `auth.require` block in `lighttpd.conf` — was
rejected after checking how this firmware starts its web server:

```text
/webs/config/lighttpd.conf   is on tmpfs -> the block has to be re-added on every boot
/webs/config/modules.conf    has mod_auth commented out -> same
lighttpd                     runs as appService; a bad config or a restart
                             takes down the Nokia app's own UI too
```

But `lighttpd.conf` already loads **mod_magnet** for the discovery cache
(phase 2), and magnet runs `/configs/wsfix/appcache.lua` on every request. So
the password check went into that script instead. `/configs` is UBIFS, magnet
re-reads the script per request, and none of the daemons, radios or firewall
rules are touched:

```lua
-- appcache.lua (only for /wsfix*)
local AUTH_FILE = "/configs/wsfix/dashboard_auth.lua"
...
if path:sub(1, 6) == "/wsfix" then
    local need_auth, cfg = auth_config()
    if need_auth and (cfg == nil or not authorized(cfg)) then
        lighty.header["WWW-Authenticate"] = 'Basic realm="Nokia WiFi - Live Clients", charset="UTF-8"'
        lighty.header["X-Robots-Tag"] = "noindex, nofollow, noarchive"
        return 401
    end
end
```

`dashboard_auth.sh` writes that file and then **tests itself**:

```sh
sh /configs/wsfix/dashboard_auth.sh set admin '<password>'
# enabled (user: admin) anonymous=401 authenticated=200

sh /configs/wsfix/dashboard_auth.sh status
sh /configs/wsfix/dashboard_auth.sh off
```

**Gotcha that cost one round.** The first attempt wrote the credentials file as
`0600 root`. lighttpd runs as `appService`, so `io.open()` returned `nil`,
magnet concluded "no password configured", and the dashboard stayed open —
while the enable command printed success. Fixed by handing the file to the group
that owns the web server and keeping it non-world-readable:

```sh
chgrp appService /configs/wsfix/dashboard_auth.lua
chmod 640        /configs/wsfix/dashboard_auth.lua
```

The script now writes that mode, and its self-test (`401` anonymous, `200` with
credentials) is what decides success, not the write. Verified:

```text
anon  /wsfix/                     -> 401
auth  /wsfix/                     -> 200
anon  /wsfix_api.cgi?action=clients -> 401
auth  /wsfix_api.cgi?action=clients -> 200
app root  (Nokia UI)              -> 200
/login_app.cgi?chk (app probe)    -> 200
WWW-Authenticate: Basic realm="Nokia WiFi - Live Clients"
```

Note: the password is stored in clear in that one file on the router. `/configs`
is root-only and the router already holds the Wi-Fi keys, so this protects the
dashboard from other LAN users, not from someone who has root. The password
itself is never written to this repository.

### 14.3 Why an IP allowlist was not used

An allowlist (`allow 192.168.1.23`) breaks the moment DHCP hands the laptop a
different address, and the person locked out is you. Pinning a lease fixes that
but then every new phone needs a router change. The password is one prompt per
browser, survives address changes, and covers the iPhone and the laptop with
the same rule.

### 14.4 Per-node CPU temperature, RAM and load

EasyMesh/`ecd` carries no thermal or memory counters for an agent, so the
gateway asks each agent directly. One ed25519 key on the gateway, its public
half in each agent's persistent `authorized_keys`:

```sh
dropbearkey -t ed25519 -f /configs/wsfix/id_node
dropbearkey -y -f /configs/wsfix/id_node | grep '^ssh-'
# append that line to /configs/overlay/etc/dropbear/authorized_keys on every agent
```

```sh
# cron, every two minutes (same vendor crontab as the roaming assistant)
*/2 * * * * /configs/wsfix/node_temp_poll.sh >/dev/null 2>&1
```

The poller writes two tmpfs files and changes nothing on the agents:

```text
/tmp/wsfix_node_temp.tsv    mac|celsius|unix-ts
/tmp/wsfix_node_stats.tsv   mac|celsius|mem-pct|mem-avail-mb|load1|unix-ts
```

`api.cgi` ignores samples older than three minutes, so an offline node shows
`-` instead of a stale number. Live sample:

```text
gateway  temp 69 °C   RAM  52 %   129 MB free   load 3.62
.6       temp 60 °C   RAM  45 %   167 MB free   load 2.56
.22      temp 52 °C   RAM  43 %   178 MB free   load 0.55
```

### 14.5 There is no separate 2.4 GHz / 5 GHz temperature

Checked before promising it, and the firmware does not expose one:

```sh
for z in /sys/class/thermal/thermal_zone*; do
    echo "$(basename $z) $(cat $z/type) $(cat $z/temp)"
done
# thermal_zone0 tsens_tz_sensor1 65000
# thermal_zone1 tsens_tz_sensor2 68000
# thermal_zone2 tsens_tz_sensor3 65000
# thermal_zone3 tsens_tz_sensor4 69000

iwpriv wifi0 get_temperature     # no private ioctls
find /sys/kernel/debug -iname '*temp*'   # nothing
```

Those four zones are the SoC's CPU/tsens sensors (their trip points are
`cpu-config-hi` / `cpu-critical-hi`). Both radios are inside the same IPQ8072
SoC, so the hottest zone is the honest number for "the radios are at X °C".
Reporting a made-up per-radio value would be worse than saying n/a.

### 14.6 What "RAM 52 %" actually means

The dashboard uses standard `free` accounting, not "100 − MemAvailable":

```text
MemTotal 430832 kB   MemFree 32308 kB   Buffers 21260 kB
Cached 133860 kB     SReclaimable 15540 kB   MemAvailable 129400 kB
used = total - free - buffers - cached - reclaimable = 227788 kB (52 %)
```

The remaining ~104 MB is `SUnreclaim` — kernel network buffers owned by the
Wi-Fi driver, not a leak and not freeable. On 430 MB total that is normal, and
`MemAvailable` (~126–137 MB) is the number that matters. Nothing was "tuned"
here: dropping caches would only slow the mesh down, and the node numbers
(`43–45 %`, `167–178 MB` free) confirm there is no pressure.

---

## Appendix A — Command cheat sheet

```sh
# ---- health, read only --------------------------------------------------
cat /configs/map_role
iw dev ath11 info | grep -E 'channel|width'
iwconfig ath11 | grep -o 'Tx-Power:[0-9]* dBm'
iw dev ath16 link | grep -E 'Connected|signal|bitrate'
wlanconfig ath11 list
apstats -s -m <mac> | grep -E 'Band Width|Average (Tx|Rx) Rate'
cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.5.Channel
cat /proc/loadavg

# ---- app layer ----------------------------------------------------------
netstat -lntp | grep 8099
ps w | grep -E '[d]dm|[w]ebsocket'
ls -l /tmp/wsappl
md5sum /usr/bin/ddm
curl -s -o /dev/null -w '%{time_total}s\n' 'http://192.168.1.1/login_app.cgi?chk'
sh /app-wsfix/scripts/verify.sh

# ---- radios -------------------------------------------------------------
grep -E '^(ieee80211ax|ieee80211w|wpa_key_mgmt|mobility_domain|bss_transition)' \
     /var/run/hostapd-ath11.conf
hostapd_cli -p /var/run/hostapd-wifi1 -i ath11 status
sh /configs/wsfix/check-width.sh
sh /configs/wsfix/roam_steer.sh -n -v        # dry run
tail -20 /logs/roam_steer.log
```

## Appendix B — BusyBox traps that cost time

| Trap | Reality |
|---|---|
| `nohup` | absent. Use `start-stop-daemon -S -b -m -p <pidfile> -x <script>` |
| `timeout` | absent |
| `ping -i 0.2`, `ping -f` | unsupported |
| `start-stop-daemon -K -t` | **actually kills**; never use it as a probe |
| `od` | absent |
| `/etc` is persistent | **false** — overlay on tmpfs; only `/configs`, `/logs`, `/opt`, `/backup` survive |
| `uci commit` persists on a node | only because `/etc/config` is a symlink to `/configs/overlay//etc/config` |
| vendor `crond -c /tmp/...` runs jobs | only `-c /configs/wifi` was reliable |
| `hostapd_cli all_sta` on a node | not available there; use `wlanconfig athX list` |
| dashboard width for a mesh client | a guess; `apstats` `Band Width` is the truth |

## Appendix C — Rollback

```sh
# app backend: ddm, cache, dashboard, boot hook, firewall include
sh app-wsfix/scripts/99-rollback.sh

# radios: FT/11v/11k, 11ax, steering, 5 GHz
sh wifi-optimization/scripts/99-rollback.sh
```

Backups live in `/configs/wssh/backup-*` (wireless + DM DB) and
`/configs/wsfix/ddm.orig`. A manual minimum:

```sh
cp /configs/wsfix/ddm.orig /usr/bin/ddm
uci delete firewall.ws_app_boot && uci commit firewall
kill $(pidof websocket) 2>/dev/null; kill $(pidof ddm) 2>/dev/null
rm -rf /configs/wsfix
```

## Appendix D — Sanitization

Every serial, MAC, SSID, password, public/LAN address and hostname in this
repository was replaced with a placeholder. See `SANITIZATION.md`.
