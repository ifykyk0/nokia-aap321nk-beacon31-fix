# Local dashboard: live clients, channel width, system status, block/unblock

The official Nokia WiFi app cannot show per-client channel width, and its
Connected list only refreshes when the app starts a new session. This dashboard
fills both gaps from the router itself:

```text
http://<ROUTER_IP>/wsfix/
```

It is a single static page plus one CGI. No extra daemon, no extra port, no app
change. The page auto-refreshes every 10 s, so pull-to-refresh is not needed.

---

## What it shows

| Field | Source |
|---|---|
| hostname, IP | `InternetGatewayDevice.LANDevice.1.Hosts.Host.N.*` via `cfgcli` |
| MAC | `wlanconfig athX list` |
| interface / SSID | `wlanconfig` + `iw dev` |
| band, channel | client `CHAN` + `iw dev` channel |
| **channel width** | gateway clients: per-station `MODE` token from `wlanconfig athX list` (`IEEE80211_MODE_11AXA_HE160` → 160 MHz); mesh clients: the serving radio's `current-bw` from the EasyMesh controller (1/2/3/4 → 20/40/80/160 MHz), capped by the station's PHY generation |
| **PHY mode** | gateway clients: the same `MODE` token → `11ax HE160`, `11ac VHT160`, `11n HT20`; mesh clients: controller `dot11ax_5g_support` / `dot11ax_24g_support` / `supported-standard` plus the radio width |
| max PHY rate | client `MAXRATE(DOT11)` token (`2401900` → 2402M on 160 MHz, `1201000` → 1201M on 80 MHz); gateway clients only |
| TX / RX rate | gateway clients: `wlanconfig` `TXRATE` / `RXRATE`; mesh clients: `sensing-data.data-rate-tx-kbps` / `data-rate-rx-kbps` |
| data volume | mesh clients: `stats.total-tx-bytes` (AP → client, shown as ↓) and `stats.total-rx-bytes` (client → AP, shown as ↑), totals for the current association |
| RSSI | mesh agent snapshot `sensing-data.rssi-dbm` (same source family as the Nokia app), merged by MAC; falls back to `wlanconfig` `RSSI` |
| associated time | `wlanconfig` `ASSOCTIME` |
| blocked | union of `X_ALU-COM_DeniedMACAddresses` on all SSIDs |
| CPU temp, RAM, load, uptime | `/sys/class/thermal`, `/proc/meminfo`, `/proc/loadavg`, `/proc/uptime` |

Connected clients are listed first. Clients associated to a **mesh point** are
merged in from the mesh agent snapshot even though the gateway's `wlanconfig`
does not list them; they show `via mesh point` / `via mesh` plus the rate and
byte counters the agent reported for them (`TX`, `RX`, `↓`, `↑`). DHCP leases
that are not associated anywhere right now are shown muted as **lease only ·
not associated**; their last SSID is not displayed because it would be stale.

A mesh client's band is taken from the radio that owns its BSSID. The gateway
does not run `wlanconfig` for stations that sit behind an agent, and the
controller's per-STA `max-bandwidth` field is **not** trustworthy on this
firmware: it reports 80 MHz even for an iPad Pro that the driver reports as
`IEEE80211_MODE_11AXA_HE160` (verified with `apstats -s -m` and
`iw dev ath11 station get`, 2402 Mbit/s). So mesh rows use the serving radio's
operating width (`current-bw`: 1/2/3/4 → 20/40/80/160 MHz), capped to 40 MHz for
an 11n station, and combine it with the controller's PHY generation. This is the
AP-side width (the same mode LuCI prints in its wireless overview), not a
per-station renegotiation. Channel and max PHY rate stay gateway-only, so those
badges are absent for `via mesh point` cards.
The `TX` / `RX` cell on a mesh card has a tooltip saying the numbers came from
the mesh agent, not from the gateway radio.

The two mesh backhaul radios (MACs redacted here) broadcast a hidden mesh SSID.
They are infrastructure links, not phones or tablets. They are identified from
the mesh link `bssid` / `remote-bssid` / `backhaul-mac-address` fields and kept
out of the client list.

The mesh **nodes themselves** are listed automatically: `api.cgi` reads the
EasyMesh controller snapshot (`MESH_CLIENT_DATA.json`), drops the entry whose
`gateway` flag is true, and emits one `source: "node"` card per remaining AP on
the same 10 s cache refresh. It also unions the live `/debug/aps` AP list (20 s
refresh) so a node that has just joined appears even if the event-driven
snapshot has not updated yet. A node that is onboarded later therefore appears
without editing the page or restarting anything. The card shows the node IP,
`mesh node` (or `node offline`), backhaul quality, uptime, and its MAC. Online
state comes from the snapshot and is corrected by the kernel neighbour table
(`/proc/net/arp`), so a node that dropped off does not stay green. Node cards
sort to the top of the list.

Node **CPU temperature, RAM and load** are not carried over EasyMesh, so the
gateway asks each agent directly. `node_temp_poll.sh` runs from the vendor cron
every two minutes, opens one SSH session per agent with the gateway key
`/configs/wsfix/id_node`, and writes:

```text
/tmp/wsfix_node_stats.tsv   mac|celsius|mem-pct|mem-avail-mb|load1|unix-ts
/tmp/wsfix_node_temp.tsv    mac|celsius|unix-ts          (older layout, kept)
```

The public half of that key has to be in each agent's persistent
`/configs/overlay/etc/dropbear/authorized_keys`. A node without the key, or one
that is unplugged, is skipped; samples older than three minutes are ignored, so
the card shows `-` rather than stale numbers. The poller is read-only: it only
reads `/proc/meminfo`, `/proc/loadavg` and `/sys/class/thermal`. A node card now
shows e.g. `60 °C`, `RAM 45 % · 167M free` and `load 2.56` beside the backhaul
badge.

There is **no separate 2.4 GHz / 5 GHz temperature** on this firmware. The only
sensors are four `tsens_tz_sensorN` zones whose trip points are
`cpu-config-hi`/`cpu-critical-hi`, i.e. SoC CPU sensors; `iwpriv wifi0
get_temperature` answers "no private ioctls" and there is nothing under
`/sys/kernel/debug`. Both radios live inside the same IPQ8072 SoC, so the
gateway's hottest zone is the honest "radio temperature" — inventing a per-radio
value would be worse than `n/a`.

Gateway clients use the driver's per-station `MODE` token, so an HE160 radio can
show one client at `HE160` and another at `HE80` — that is the actual negotiated
width from the station entry, not the VAP default. The EasyMesh controller's
`max-bandwidth` was tried as a cross-check and rejected: on this firmware it
under-reports 11ax Apple devices (the iPad Pro was labelled 80 MHz by
`max-bandwidth` while the driver, `apstats` and the 2402 Mbit/s PHY rate all said
160 MHz).

`mode`, `width` and `maxrate` are shown together because they are independent
proofs of the same negotiation:

| `mode` / `width` | `maxrate` | meaning |
|---|---|---|
| `11ax HE160` / `160 MHz` | `2401900` (max 2402M) | contiguous 160 MHz (2×2, HE MCS11) |
| `11ax HE80` / `80 MHz` | `1201000` (max 1201M) | contiguous 80 MHz |
| `11ac VHT160` / `160 MHz` | — | 802.11ac client at 160 MHz (2×2, VHT MCS9) |
| `11n HT20` / `20 MHz` | — | 2.4 GHz 802.11n client |

The driver still reports `IEEE80211_MODE_11AXA_HE80_80` as a distinct token for
80+80, so a split client is never labelled `HE160`. Gateway rows use the `MODE`
token directly; mesh rows use the serving radio width as described above.

## Reading the signal (RSSI)

The dashboard prefers the mesh agent's per-client `sensing-data.rssi-dbm` from
`/tmp/mesh_nwa_info.json`. That snapshot covers **all** APs, so a client that
roamed to a mesh point keeps a real RSSI instead of dropping to "lease only".
When a MAC is not in the snapshot it falls back to the driver's per-station
`RSSI` from `wlanconfig`:

```text
ADDR               AID CHAN TXRATE RXRATE RSSI MINRSSI MAXRSSI ...
02:00:00:00:00:01    2   36   6M    360M  -76    -77     -67   ...
```

- `rssi-dbm` / `RSSI` is the **signal measured at the AP**, not on the phone.
- The dashboard also shows the `MINRSSI…MAXRSSI` range when it comes from
  `wlanconfig`, so a single low sample is not mistaken for the whole link.
- Values are not a percentage and not clamped: `-76` means 2.4× weaker than
  `-49` (20 dB ≈ 100× in power). A phone that is one or two rooms away really
  does report `-70…-85` on 5 GHz, and its TX rate falls at the same time.
- The vendor web UI shows the same number under **Status → STA information** as
  `RSSI (dBm)` (`SignalStrength` from the same driver path). Use that page to
  cross-check a suspicious value.

Four bars map to: ≥ −55 excellent, ≥ −65 good, ≥ −75 fair, below that weak.

---

## System status

A small panel above the client list shows four read-only values from the
router's own kernel interfaces. `CPU temp` is the hottest thermal zone in
millidegrees (`/sys/class/thermal/thermal_zone*/temp`, usually ~64–69 °C idle
and ~75 °C under load). `Memory used` uses the standard `free` accounting:
`MemTotal - MemFree - Buffers - Cached - SReclaimable`, and shows both the
percentage and `MemAvailable` (`52 % · 228 / 431 MB · 129 MB free`). The older
page subtracted `MemAvailable` only, which counted ~95–104 MB of unreclaimable
kernel network slab as "used" and made the panel sit at a misleading ~70 %.
The remaining slab is `SUnreclaim` owned by the Wi-Fi driver: normal on a
430 MB box, not a leak, and not freeable — `MemAvailable` is the number that
matters for stability. `Load 1m` comes from `/proc/loadavg` and `Uptime` from
`/proc/uptime`. The glow turns amber at 75 °C / 80 % RAM and red at 85 °C / 92 %
RAM. Nothing here writes to the router.

---

## Authentication and exposure

- The page and the client list are **read-only**.
- By default any LAN client can open it. `dashboard_auth.sh set <user>
  <password>` turns on HTTP Basic auth for `/wsfix/` **and**
  `/wsfix_api.cgi` without restarting lighttpd, Wi-Fi or the firewall; `off`
  removes it again. Verified: anonymous `401`, credentials `200`, while the
  Nokia app UI (`/`) and its discovery probe (`/login_app.cgi?chk`) stay `200`.
- It is implemented in the mod_magnet script that already serves the discovery
  cache, so `/webs/config/lighttpd.conf` and `modules.conf` are never edited and
  no daemon has to restart. The credentials file is
  `/configs/wsfix/dashboard_auth.lua`, mode `0640 root:appService` because
  lighttpd runs as `appService` — `0600 root` makes it unreadable and silently
  disables the check. The file survives reboots (`/configs` is UBIFS) and is
  never committed to this repository.
- Both the page (`<meta name="robots" content="noindex, nofollow, noarchive">`)
  and the API (`X-Robots-Tag`) say noindex. That only matters for something
  already inside the LAN; the WAN zone rejects input and the uplink address is
  private, so the page is not reachable from the internet.
- An **IP allowlist was deliberately not used**: a DHCP lease change locks the
  owner out, and pinning leases makes every new device a router change. A
  password survives address changes and covers phone and laptop with one rule.
- Block/unblock still needs a router web login. The API forwards the browser's
  `Cookie` header to `macfilter_status_web_app.cgi`; HTTP 200 means the session
  is valid. Loopback requests bypass this check for local testing.

---

## CGI placement (important)

The vendor lighttpd runs `.cgi` files with `euid=0`, but it **only executes
CGIs that live directly in `/webs`**. A CGI in a subdirectory returns HTTP 500,
even when it is an untouched stock CGI copied there. Verified with
`command_no_refresh_web_app.cgi`.

Therefore the layout is:

```text
/webs/wsfix/index.html     page      -> /wsfix/
/webs/wsfix_api.cgi        API       -> /wsfix_api.cgi
```

`/webs/wsfix/api.cgi` is deliberately removed by the installer.

---

## Persistence

`/webs` is tmpfs, so the dashboard is copied from `/configs/wsfix/www` on every
boot by `install_dashboard.sh`, which the boot hook calls after the appcache
installer:

```text
/configs/wsfix/www/index.html
/configs/wsfix/www/api.cgi
/configs/wsfix/install_dashboard.sh
```

The installer compares MD5 sums and only replaces changed files, so repeated
firewall reloads are cheap. A simulated tmpfs reset (delete `/webs/wsfix*`, run
the hook) restores both files and the API answers 200.

The one-click tool (`oneclick/`) installs the dashboard by default. Untick its
box (or use `--no-dashboard`) and it writes `/configs/wsfix/no_dashboard`;
the boot hook then skips `install_dashboard.sh` and removes `/webs/wsfix*`.
Delete that flag file or re-run the tool with the box ticked to bring it back.

---

## Block / unblock status: experimental, disabled by default

The API has `action=block` and `action=unblock`, but they are **off** unless
`/configs/wsfix/dashboard.block_enable` exists. With the flag absent the page
shows no buttons and the API refuses the action.

Why it is disabled:

- The block path writes
  `MACAddressControlEnabled=true`, `X_ALU-COM_MACAddressControlMode=Deny` and
  `X_ALU-COM_DeniedMACAddresses` for all eight `WLANConfiguration` objects, then
  commits with `cfgcli -c`.
- On this firmware `cfgcli -c` **reconfigures the radios**. A dummy-MAC test
  applied correctly and reverted cleanly, but the Wi-Fi link dropped for about
  60 s while the radios came back. That is too disruptive for a one-tap button.
- Current MAC-filter state on the unit: all eight SSIDs disabled, mode `Allow`,
  deny and allow lists empty. No policy is lost by leaving the feature off.

The vendor web UI (`Security → MAC Filter`, or `/security/mac-filter`) applies
the same policy through `libnal` and does not need a radio restart. If block is
wanted later, route the action through `macfilter_web_app.cgi` with the user's
session instead of `cfgcli -c`, or accept the reload.

To experiment anyway (root, at your own risk):

```sh
touch /configs/wsfix/dashboard.block_enable
# use the button, then:
rm -f /configs/wsfix/dashboard.block_enable
```

Verify and revert manually if needed:

```sh
cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.1.MACAddressControlEnabled
cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.1.X_ALU-COM_DeniedMACAddresses
```

---

## API

| Request | Result |
|---|---|
| `GET /wsfix_api.cgi?action=clients` | JSON: `updated`, `auth`, `block_enabled`, `clients[]`, `blocked[]`, `system` |
| `GET /wsfix_api.cgi?action=auth` | `{"auth":true|false}` |
| `GET /wsfix_api.cgi?action=block&mac=AA:BB:CC:DD:EE:FF` | gated by flag + login |
| `GET /wsfix_api.cgi?action=unblock&mac=AA:BB:CC:DD:EE:FF` | gated by flag + login |

Each client object also carries `source` (`gateway`, `mesh`, `lease`, `wired`,
`node`) and `meshpoint` (true for the mesh nodes themselves), so the page can
label mesh-associated devices correctly. Mesh rows also carry `txb` / `rxb` (the
association byte counters, `-` when the agent did not report them) and a real
`band` derived from the BSSID's radio. `width` and `mode` for mesh rows come
from the serving radio's operating width plus the controller's PHY generation,
so `via mesh point` cards show e.g. `160 MHz` / `11ax HE160` instead of leaving
those badges blank. Node rows add `node: true`, `temp` (whole °C or `-`),
`bhq` (backhaul quality), `uptime` (seconds), `mempct` (whole percent of
`total - free - buffers - cached - reclaimable`), `load1` and `memavail` (MB
from `MemAvailable`), all `-` until the poller has a fresh sample. `system`
carries `temp_c`, `mem_total_kb`, `mem_free_kb`, `mem_avail_kb`, `mem_used_kb`,
`mem_used_pct`, `mem_buffers_kb`, `mem_cached_kb`, `load1` and `uptime_s`.

Cache TTLs: DHCP host map 30 s, `iw` interface map 60 s, mesh snapshot 10 s
(also rebuilds the node list), EasyMesh STA metrics 20 s, deny-list map 60 s
(only built while block is enabled). With block disabled — the default — the API skips the eight slow
`cfgcli -G WLANConfiguration.N` calls completely, so a cold request is ~4 s on
a loaded router (mostly DHCP host queries) and a warm one is 0-1 s. The page
tolerates this with a 20 s timeout
and keeps the last good render on failure.

---

## Files

```text
scripts/dashboard/index.html            responsive page, 10 s refresh
scripts/dashboard/api.cgi               JSON API + gated block/unblock
scripts/dashboard/node_temp_poll.sh     per-node CPU/RAM/load sampler (cron)
scripts/dashboard/dashboard_auth.sh     enable/disable the dashboard password
scripts/dashboard/install_dashboard.sh  tmpfs installer (boot)
```

`scripts/install-hook.sh` copies them to `/configs/wsfix` and the boot hook runs
the installer. `scripts/99-rollback.sh` removes `/webs/wsfix` and
`/webs/wsfix_api.cgi`.
