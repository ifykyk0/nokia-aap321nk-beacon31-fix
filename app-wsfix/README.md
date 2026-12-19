# Nokia WiFi app: first-open discovery + empty **Devices → Connected** / **Network map** — local backend fixes

Field notes for repairing the **Nokia WiFi mobile app** (Nokia / Alcatel-Lucent
`AAP321NK` gateway) when:

- the **first** open after the app is cold shows **“Can't find your Nokia WiFi
  device”**, and only the 2nd or 3rd attempt works,
- the app logs in and shows the SSID, but **Devices → Connected** is empty, and
- the **Network map / Wi-Fi points** never shows the mesh nodes.

The fix is **not** in the app and **not** in the Wi-Fi configuration. There are
two local backend problems:

1. **Discovery latency.** The app fires four parallel `GET /login_app.cgi?chk`
   probes. The stock CGI takes 1.7–2.6 s per probe and they serialise, so the
   first open waits 5–9 s and times out. Fixed with a small `mod_magnet` cache
   in front of lighttpd.
2. **Missing/incomplete WebSocket data.** The app talks to a **local WebSocket
   server on TCP 8099** that was not running, and even after it was running,
   `ddm` and `libnal.so` disagreed about the layout of the SSID table, so every
   client was serialised as *inactive* and filtered out.

This repo is the full recipe: what breaks, why, the exact commands, how to make
it survive a reboot, and how to roll it back.

> **Tested on:** Nokia `AAP321NK` running OpenWrt 19.07-SNAPSHOT, kernel 5.4,
> with the shipped `/usr/bin/ddm`, `/usr/bin/websocket` and `/lib/libnal.so`.
>
> **Advanced / at your own risk.** You will run root commands and patch a
> binary. This is not affiliated with or supported by Nokia. Read
> [`docs/03-DDM-SSID-ABI-PATCH.md`](docs/03-DDM-SSID-ABI-PATCH.md) before you
> touch anything. Keep a rollback path (physical access) ready.

---

## What the app actually needs

The Nokia WiFi app uses **two separate channels**:

```text
Nokia WiFi app
  ├── HTTP 80         login, SSID list, config       (works out of the box)
  └── WebSocket 8099  live devices + mesh + status    (this is what breaks)
                        ▲
                        │  UNIX socket /tmp/wsappl
              /usr/bin/websocket  (must run as appService)
                        ▲
                        │  spawned + supervised
              /usr/bin/ddm       (must run, must run as appService)
```

Nothing on this firmware starts `ddm` or `websocket` at boot, so 8099 has no
listener and the app shows "no connected devices". Even after starting them,
a **binary ABI mismatch** keeps the Connected list empty. Both are fixed here.

Full background:
[`docs/01-ARCHITECTURE.md`](docs/01-ARCHITECTURE.md) and
[`docs/02-ROOT-CAUSE.md`](docs/02-ROOT-CAUSE.md).

---

## Symptoms

| Screen | Before | After |
|---|---|---|
| App cold start | “Can't find your Nokia WiFi device” (works on 2nd/3rd open) | resolves on the first open |
| Home | "Devices — 0 Connected", Wi-Fi points 0 | "Devices — N Connected", Wi-Fi points online/offline |
| Devices → Connected | empty list | phone, tablet, laptop, TV … |
| Network → Map | only "Internet" and the gateway | gateway + mesh nodes |
| App login | works | works |
| Wi-Fi itself | works | works |

Expected result screens are described in
[`docs/EXPECTED-RESULTS.md`](docs/EXPECTED-RESULTS.md).

---

## The four failure layers

1. **Discovery probes are too slow on first open.** Four parallel
   `GET /login_app.cgi?chk` requests cost 1.7–2.6 s each and serialise to
   5–9 s; the app times out with “Can't find your Nokia WiFi device”. The
   `mod_magnet` cache answers them in milliseconds. See
   [`docs/07-STARTUP-BEHAVIOUR.md`](docs/07-STARTUP-BEHAVIOUR.md).
2. **No listener on 8099.** `ddm` is not referenced by any boot script, and the
   `pcd` rule that should launch it runs a helper that only copies JSON. So
   `ddm` never starts, `websocket` is never spawned, 8099 → TCP RST.
3. **Wrong user / socket permission.** If you start `websocket` as `root`, the
   credential socket `/tmp/wsappl` is `root:root 0640`; the login CGI runs as
   `appService` and cannot push credentials, so every client is rejected and
   then IP-blocked for 30 minutes. It must run as `appService`.
4. **SSID-table ABI mismatch.** `ddm` reads the SSID count at `buffer+0x3FC`
   (12-entry layout) while the shipped `libnal.so` writes it at `buffer+0x2A8`
   (8-entry table). `ddm` therefore sees **0 SSIDs**, gives every Wi-Fi client
   interface type `0`, marks it inactive, and the app hides it from Connected.

Details and evidence: [`docs/02-ROOT-CAUSE.md`](docs/02-ROOT-CAUSE.md).

---

## One-click installer (for other AAP321NK owners)

If you just want the app working and do not want to run the steps below by
hand, [`oneclick/`](oneclick/) builds a Windows GUI/CLI tool:

- download your router's own `ddm`, patch it on the PC, verify the MD5, then
  upload — unknown firmware builds are refused and nothing is changed;
- install the boot hook, first-open cache and optional dashboard;
- optional telnet/quagga cleanup, safe rollback to the stock `ddm`.

```text
wsfix-oneclick.exe                                        # GUI, double-click
wsfix-oneclick-cli.exe auto --host 192.168.1.1 --password ...
```

It needs **root SSH** already enabled on the router (it cannot unlock one) and
a way back in. See [`oneclick/README.md`](oneclick/README.md) for usage,
safety notes and the CLI flags.

---

## Quick start

Run everything **on the router over SSH as root**. You need a way back in
(serial or physical access) before you start.

```sh
# 0. Read-only health check (safe)
sh scripts/00-audit.sh

# 1. Start the daemons correctly (runtime only, lost on reboot)
sh scripts/01-start-services.sh

# 2. Verify: 8099 listening, credentials loaded, SSIDs visible
sh scripts/verify.sh
```

If step 1 works but **Connected is still empty**, apply the ABI patch:

```sh
# On your PC: patch a copy of the router's /usr/bin/ddm
python scripts/apply-ddm-patch.py ddm.orig ddm.patched     # prints hashes

# Copy it to the router's persistent partition
scp ddm.patched root@<ROUTER_IP>:/configs/wsfix/ddm.patched
```

Then install the boot hook so the daemons, the ABI patch **and** the first-open
cache all come back after every reboot:

```sh
# On the router
sh scripts/install-hook.sh
```

Persistence model and why `/configs` matters:
[`docs/04-PERSISTENCE.md`](docs/04-PERSISTENCE.md).

---

## Verification

```sh
sh scripts/verify.sh
```

Expect:

```text
8099 LISTEN                     <- websocket running as appService
ddm ... appService              <- data pusher running
SSID Info  total_ssids: 8       <- SSID table readable (patched ddm)
... Active=true  L2State=Authorized   <- clients active and authorised
```

First-open cache (run from a LAN host, not the router itself):

```sh
curl -s -o /dev/null -w '%{time_total}s\n' 'http://<ROUTER_IP>/login_app.cgi?chk'
# expect ~0.01-0.04 s, not 2 s

curl -s -D - -o /dev/null 'http://<ROUTER_IP>/login_app.cgi?chk' | grep -i x-ws-cache
# expect: X-WS-Cache: hit

curl -s -o /dev/null -w '%{time_total}s\n' 'http://<ROUTER_IP>/get_devmap_cap_status_app.cgi'
# expect ~0.01 s
```

Then open the app → **Devices → Connected**. The devices should appear, and
**Network → Map** should show the mesh nodes.

End-to-end proof with a packet capture is in
[`docs/05-VERIFICATION.md`](docs/05-VERIFICATION.md) (shows the `AllDeviceInfo`
WebSocket frame with `"interface":"802.11g"` and `"active":"1"`).

---

## Local dashboard (per-client width, live refresh)

The app payload has **no per-client channel width**, and the app only rebuilds
the Connected list when a new session starts. For that, this repo ships a small
local page served by the stock lighttpd:

```text
http://<ROUTER_IP>/wsfix/
```

It shows hostname/IP/MAC, SSID, band, channel, **channel width
(160/80/40/20 MHz)**, PHY mode (`11ax HE160`, `11ac VHT160`, `11n HT20`),
TX/RX rate, RSSI, associated time and blocked state, and refreshes every 10 s —
no pull-to-refresh. Gateway clients take width and mode from the driver's
per-station `MODE` token, so two clients on the same HE160 radio are labelled by
what each one actually negotiated. RSSI, TX/RX rate, band, byte counters, width
and mode for clients that roam to a mesh point are merged from the mesh stack
and the EasyMesh controller, with the width taken from that node's serving radio
(the controller's per-STA `max-bandwidth` under-reports 11ax Apple devices on
this firmware). Mesh backhaul radios are filtered out, while the mesh **nodes
themselves are listed automatically** from the controller snapshot, so a newly
onboarded node appears within one 10 s refresh (marked `mesh node`, with IP,
backhaul quality and uptime). A status strip shows CPU temperature, RAM use,
1-minute load and uptime; RAM uses the standard `free` accounting
(`total - free - buffers - cached - reclaimable slab`), and the panel also shows
`MemAvailable` in MB. Node temperature, RAM and load are fetched from each agent
over SSH every two minutes (`scripts/dashboard/node_temp_poll.sh`), so a node
card shows `60 °C`, `RAM 45 % · 167M free` and `load 2.56`. The firmware has no
separate 2.4/5 GHz sensor: the only sensors are the SoC `tsens` zones, and both
radios sit inside that SoC.

The page is read-only and LAN only. `noindex` is set on the page and the API.
If you do not want every phone on the Wi-Fi to read the client list,
`scripts/dashboard/dashboard_auth.sh set <user> <password>` turns on HTTP Basic
auth for `/wsfix/` and `/wsfix_api.cgi` **without restarting lighttpd**; `off`
reverts it. The password lives only on the router (`/configs/wsfix/dashboard_auth.lua`,
`0640 root:appService`), never in this repo.

The block/unblock button exists but is **disabled by default** and experimental:
the `cfgcli -c` apply path reconfigures the radios (~60 s Wi-Fi drop). Use the
router's own **Security → MAC Filter** page for blocking. Details and the API:
[`docs/08-DASHBOARD.md`](docs/08-DASHBOARD.md).

## Login-page theme

`theme/` adds a small cosmetic overlay on top of the stock web UI: a muted,
looping video on the login page (beside the card on desktop, above it on
mobile) and a faint hands-heart backdrop behind `#main-content` after login.
It is only DOM/CSS served from `/webs/web_whw/ambient/` by the existing
lighttpd — no extra daemon, port or lighttpd config change. The boot hook
re-applies it on every pass; `sh /configs/wsfix/ambient/apply.sh off` removes
the injected tags. See [`theme/README.md`](theme/README.md).

---

## Why a binary patch, and what it changes

`ddm` was built for a **12-entry** SSID table; the `libnal.so` shipped on this
unit fills **8 entries** and writes the count at a different offset. Patching
the shared library would affect other processes, so we patch **`ddm` only**:
four load instructions are retargeted from `[fp,#-0x14]` (= `buffer+0x3FC`) to
`[fp,#-0x168]` (= `buffer+0x2A8`).

| Offset | Original | Patched | Instruction |
|---|---|---|---|
| `0x225e4` | `E51B5014` | `E51B5168` | `ldr r5,[fp,#-0x14]` → `[fp,#-0x168]` |
| `0x22600` | `E51B3014` | `E51B3168` | `ldr r3,[fp,#-0x14]` → `[fp,#-0x168]` |
| `0x227a0` | `E51B3014` | `E51B3168` | `ldr r3,[fp,#-0x14]` → `[fp,#-0x168]` |
| `0x227b0` | `E51B2014` | `E51B2168` | `ldr r2,[fp,#-0x14]` → `[fp,#-0x168]` |

Hashes (this build only):

```text
original ddm           : eecae9adc8185a86e0b291b68253c305
patched  ddm (ssid)    : 6a522bd39000d8640d0d88da7ed2ecf8
patched  ddm (default) : cb8c9de269b5557ada155ad8d1daa3ae
```

A second AAP321NK 6.4 build (`353a36d8f1e9662be8800bea7bf72598`) has the same
function shifted by `+0x40`; the one-click tool and `apply-ddm-patch.py` accept
it and apply the SSID fix only (`8d31ad2a0a481bd007c77901f571bd17`), because no
model-name offsets were derived for it.

`scripts/apply-ddm-patch.py` refuses to patch if the original words are not
present, so it will not corrupt a different `ddm`. Full derivation, disassembly
and struct layout: [`docs/03-DDM-SSID-ABI-PATCH.md`](docs/03-DDM-SSID-ABI-PATCH.md).

---

## App cosmetics: Beacon 3.1 icons & device categories

Two optional polish fixes live in the same toolchain and `DeviceMap` config:

### 1. Beacon 3.1 icon on Network → Map

By default the router reports `AAP321NK` as its model (`"gwmodel"` in
`/login_app.cgi?chk` and `"modelName"` in WebSocket `MeshNetwork` /
`MeshNodeAdded` frames from `ddm`). The router Web UI maps `AAP321NK` to its
Beacon tower icon, but the Nokia WiFi mobile app does not recognize `AAP321NK`
and renders a generic laptop/box fallback icon for the gateway and mesh points.

- `scripts/appcache/appcache_refresh.sh` rewrites `"gwmodel":"AAP321NK"` →
  `"gwmodel":"Beacon 3.1"` in the cached `login_chk.html`.
- `scripts/apply-ddm-patch.py` (default mode, MD5
  `cb8c9de269b5557ada155ad8d1daa3ae`) stores `"Beacon 3.1\0"` in an unused
  `.rodata` gap (`0x0a2be8`) and patches `meshctl_getModelName` (`0x77324`) in
  `ddm` so the gateway and any `AAP*`/empty/offline extenders report
  `"Beacon 3.1"` while preserving non-AAP models (use `--ssid-only` to skip
  this).

### 2. Device categories in Devices → Connected (instead of `Other`)

Devices show `"Other"` when `DeviceCategory` is `"OTHER"` in
`InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.<N>.` (or when a
phone/tablet rotates its private Wi-Fi MAC and gets a new entry). Nokia's UI
accepts a fixed set of uppercase category keys (unknown strings fall back to
`Other`):

- Supported keys include `LAPTOP`, `PHONE`, `TABLET`, `WEARABLE`, `PC`, `TV`,
  `AUDIO`, `CAMERA`, `CONSOLE`, `PRINTER_SCANNER`, `SMART_HOME`,
  `STREAMING_DEVICE`, `VOICE_ASSISTANT`, `NETWORK`, `APPLIANCE`, `OTHER`.
  (There is no separate `IPHONE` or `WATCH` key — use `PHONE` and `WEARABLE`.)

Set categories via `cfgcli -s` (persists to flash; note: pass the value
directly without a `v` token), then restart `ddm` so `ddm_devInfoInit` reloads
`DeviceMap`:

```sh
# List DeviceMap indices, MACs and hostnames
for i in $(seq 1 60); do
  m=$(cfgcli -g "InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.$i.MACAddress" 2>/dev/null | cut -d= -f2)
  [ -n "$m" ] || continue
  h=$(cfgcli -g "InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.$i.HostName" 2>/dev/null | cut -d= -f2)
  c=$(cfgcli -g "InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.$i.DeviceCategory" 2>/dev/null | cut -d= -f2)
  echo "$i|$m|$h|$c"
done

# Example assignments (laptop / phone / tablet / watch)
cfgcli -s InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.5.DeviceCategory LAPTOP
cfgcli -s InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.6.DeviceCategory PHONE
cfgcli -s InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.4.DeviceCategory TABLET
cfgcli -s InternetGatewayDevice.X_ASB_LAN_DEVICE_MAP.DeviceMap.20.DeviceCategory WEARABLE

# Restart ddm to reload DeviceMap into btree (the watchdog also restarts ddm)
for p in $(pidof websocket 2>/dev/null); do kill "$p" 2>/dev/null; done
for p in $(pidof ddm 2>/dev/null); do kill "$p" 2>/dev/null; done
rm -f /tmp/wsappl
start-stop-daemon -S -b -x /usr/bin/ddm
```

> Force-quit and reopen the Nokia WiFi app after updating `ddm` or `DeviceMap`
> so it starts a fresh session. Devices that rotate private Wi-Fi MAC addresses
> create new `DeviceMap` entries defaulting to `OTHER`.

---

## Persistence (survives reboot)

On this firmware the root filesystem is an **overlay on tmpfs** — anything
written outside the UBIFS partitions is lost on reboot. Only `/configs`,
`/logs`, `/opt` and `/backup` survive.

The fix stores everything on `/configs/wsfix/` and hooks the OpenWrt firewall
(`fw3`, which sources script includes at boot) to:

1. re-apply `ddm.patched` if `/usr/bin/ddm` does not match its hash,
2. recreate `/tmp/ws_cfg.conf` and `/flash/ws_settings.dat` as `appService`,
3. start `ddm` (which spawns `websocket` on 8099),
4. re-add the `mod_magnet` fast path, seed the discovery cache and start its
   refresher (`/configs/wsfix/install_appcache.sh`),
5. copy the local dashboard into tmpfs (`/configs/wsfix/install_dashboard.sh`),
6. put the 802.11v roaming helper back on the cron line when
   `/configs/wsfix/roam_steer.sh` is installed (see the Wi-Fi repo, Step 7.5),
7. run a single watchdog that restarts `ddm` if it dies or if 8099 stops
   listening.

Full explanation and a real-reboot test log:
[`docs/04-PERSISTENCE.md`](docs/04-PERSISTENCE.md).

---

## Rollback

```sh
sh scripts/99-rollback.sh
```

It restores the original `ddm`, removes the firewall include and
`/configs/wsfix`, strips the `mod_magnet` block from `lighttpd.conf`, removes
`/webs/appcache`, `/webs/wsfix`, `/webs/wsfix_api.cgi` and stops the refresher.

Or manually:

```sh
cp /configs/wsfix/ddm.orig /usr/bin/ddm      # undo ABI patch
uci delete firewall.ws_app_boot
uci commit firewall
kill $(cat /tmp/appcache_refresh.lock/pid) 2>/dev/null
rm -rf /tmp/appcache /tmp/appcache_refresh.lock /webs/appcache
sed -i '/# wsfix appcache begin/,/# wsfix appcache end/d' /webs/config/lighttpd.conf
kill -USR1 $(pidof lighttpd)
kill $(pidof websocket) 2>/dev/null
kill $(pidof ddm) 2>/dev/null
rm -rf /configs/wsfix
```

---

## Troubleshooting

See [`docs/06-TROUBLESHOOTING.md`](docs/06-TROUBLESHOOTING.md). The most common
ones:

- **Connection reset / app offline** → `ddm`/`websocket` not running, or
  `websocket` running as `root`. It must be `appService`.
- **30-minute auth block** → 3 bad credentials; restart the daemon to clear the
  in-memory block list, and make sure `/tmp/wsappl` is owned by `appService`.
- **Connected still empty after the daemons run** → ABI patch not applied
  (`md5sum /usr/bin/ddm`).
- **`SSID name is null` / `opermode update ,unable to get root node`** → mostly
  cosmetic on this firmware; the client entries still carry a real `ssid`.
- **App needs 2-3 opens to show devices** → the app opens several parallel
  sockets and closes the extras; auth is normally 0-1 s and data is built in
  ~1 s. See [`docs/07-STARTUP-BEHAVIOUR.md`](docs/07-STARTUP-BEHAVIOUR.md).
- **“Can't find your Nokia WiFi device” on the first open** → the discovery
  cache is not active. Check
  `grep 'wsfix appcache begin' /webs/config/lighttpd.conf` and
  `ls -la /webs/appcache`; re-run `sh /configs/wsfix/install_appcache.sh`.
- **Discovery responds 200 but with `{"result":-1,"reason":403}`** → the cache
  was poisoned by a failed refresh. Delete `/webs/appcache/*.html` and run
  `sh /configs/wsfix/appcache_refresh.sh --once`. If the real CGI still returns
  403, `/tmp/cgi_app_session_nor1` is probably root-owned; it must be
  `appServi` (uid 1100).
- BusyBox quirks: no `nohup`, no `timeout`, no `od`; `start-stop-daemon -K -t`
  actually kills.

---

## Repo layout

```text
README.md
docs/
  01-ARCHITECTURE.md          how the app gets data
  02-ROOT-CAUSE.md            the failure layers, with evidence
  03-DDM-SSID-ABI-PATCH.md    the binary patch, offsets, struct layout
  04-PERSISTENCE.md           /configs + firewall hook + reboot test
  05-VERIFICATION.md          runtime checks and WS capture
  06-TROUBLESHOOTING.md       failure modes and fixes
  07-STARTUP-BEHAVIOUR.md     first-open discovery fix + socket churn
  08-DASHBOARD.md             local live-clients page + width + block status
  EXPECTED-RESULTS.md         what each app screen should show
  SANITIZATION.md             what is masked in this repo
scripts/
  00-audit.sh                 read-only checks
  01-start-services.sh        start ddm/websocket at runtime
  verify.sh                   post-fix verification
  apply-ddm-patch.py          patch a local copy of ddm
  ws_app_boot.sh              persistent boot hook / watchdog
  install-hook.sh             install hook + appcache + firewall include
  99-rollback.sh              undo everything
  appcache/
    appcache.lua              mod_magnet fast path (Lua)
    appcache_refresh.sh       validated background refresher
    install_appcache.sh       boot installer for the fast path
  dashboard/
    index.html                live client page (10 s refresh)
    api.cgi                   JSON API (read-only + gated block)
    node_temp_poll.sh         per-node CPU/RAM/load sampler (cron)
    dashboard_auth.sh         enable/disable the dashboard password
    install_dashboard.sh      boot installer for the page/API
theme/
  ambient.js                  mounts the login video / removes it after login
  ambient.css                 login video layout + post-login faded backdrop
  loop.mp4 / hands.png        theme assets (~0.52 MB, no audio)
  apply.sh / install.sh       apply, persist and disable the theme
  README.md                   install, persistence and rollback notes
oneclick/
  wsfix_oneclick.py           GUI + CLI one-click installer
  ddm_patch.py                in-memory ddm patch/verification
  payload/                    scripts copied into the exe
  build.ps1                   PyInstaller build (GUI + console exe)
  README.md                   end-user instructions
```

---

## Sanitization

No real credentials, MAC addresses, serials or SSIDs are in this repo. See
[`docs/SANITIZATION.md`](docs/SANITIZATION.md). All examples use placeholders
such as `<ROUTER_IP>`, `<MAIN_SSID>`, `AA:BB:CC:DD:EE:FF`.

---

## Related

- **[nokia-aap321nk-wifi-optimization](https://github.com/ifykyk0/nokia-aap321nk-wifi-optimization)**
  — Wi-Fi 6 channel/roaming/QoS tuning and VoWiFi-over-IPv6 on the same
  hardware. Use that repo to tune the radios; use this one when the **app**
  cannot see devices or mesh nodes.

---

## License

MIT. See [`LICENSE`](LICENSE).
