# Nokia Beacon 3.1 (AAP321NK) — the complete fix, in the order it was done

One chronological field log for a **Nokia Beacon 3.1 / AAP321NK** mesh
(1 gateway + 3 nodes, wireless backhaul): the Nokia WiFi app that showed
**0 connected devices** and an empty **Network map**, the lag that appeared
afterwards, phones that stayed on the wrong node, and the 160 MHz question.

Every phase below follows the same shape:

```text
Problem  ->  what was actually wrong  ->  the exact command  ->  the result
```

Nothing here is theoretical: every command was run on the device, and the
"result" blocks are copies of what came back.

> **Status:** working. Gateway + 3 nodes: 802.11ax on both bands, 802.11r
> fast transition, 802.11k/v roaming, 5 GHz ch52 / 160 MHz / 24 dBm,
> app shows all clients and all mesh nodes, everything survives a reboot.
>
> **Not affiliated with Nokia.** Root access, a binary patch of one vendor
> daemon and firewall changes are involved. Keep a way back in (Ethernet or
> UART) before you start.

---

## Contents

| | |
|---|---|
| **[The story in one page](#the-story-in-one-page)** | what broke, in order |
| **[Results](#results)** | before / after per symptom |
| **[Repo map](#repo-map)** | where every script and document lives |
| **[Quick start](#quick-start)** | the 6 commands that reproduce it |
| **[The two halves](#the-two-halves)** | app backend vs. Wi-Fi |
| **[Full walkthrough](docs/00-JOURNEY.md)** | **the detailed sequence: phase by phase, command by command** |
| **[Troubleshooting](#troubleshooting-index)** | symptom -> document |
| **[Safety and rollback](#safety-and-rollback)** | how to undo everything |
| **[Sanitization](docs/SANITIZATION.md)** | what was replaced with placeholders |

---

## The story in one page

The unit runs OpenWrt 19.07-SNAPSHOT with a vendor layer (`ddm`, `websocket`,
`cfgcli`, EasyMesh controller, `wlanconfig`). Three separate problems were
stacked on top of each other, which is why the symptoms looked random:

**1. The app had no backend.** The Nokia WiFi app talks to a local WebSocket
server on **TCP 8099**. Nothing on this firmware starts it at boot: `ddm` is not
referenced by any init script, and the `pcd` rule that should launch it runs a
helper that only copies JSON. So 8099 answers with a TCP reset and the app shows
"0 Connected" and only "Internet" on the map.

**2. Even after starting it, the list stayed empty.** `ddm` was built for a
**12-entry SSID table** and reads the SSID count at `buffer+0x3FC`; the shipped
`libnal.so` fills an **8-entry table** and writes the count at `buffer+0x2A8`.
`ddm` therefore sees 0 SSIDs, tags every Wi-Fi client with interface type 0,
marks it inactive, and the app filters it out. Four load instructions are
retargeted to fix it (`docs/03-DDM-SSID-ABI-PATCH.md` in `app-wsfix/`).

**3. The first open timed out before it got that far.** The app fires four
parallel `GET /login_app.cgi?chk` probes; the stock CGI takes 1.7–2.6 s each and
they serialise to 5–9 s. A `mod_magnet` cache in front of lighttpd answers them
in ~10 ms.

With the app fixed, the next layer showed up: the **Wi-Fi itself** was
un-tuned. 2.4 GHz was on the same channel as every node, one unused test SSID
was still beaconing, Wi-Fi 6 was configured in UCI (`hwmode`) but the vendor DB
regenerated it at boot so the radios were still 11ac/11n, there was no
802.11r/k/v, and phones were sticky. That is the second half of the repo.

Finally, the **160 MHz investigation**: Apple clients stay at 80 MHz on
ch36/ch52 because India caps 5.15–5.35 GHz at 80 MHz. ch100+160 does give Apple
HE160, but it raised latency and shrank the mesh cell, so the final state is the
original **ch52 / 160 MHz**, which also happens to cap the radio at **24 dBm**
instead of 30 dBm — the single biggest reason the lag went away.

Last, a small hardening pass: the local dashboard built earlier was readable by
anyone on the Wi-Fi, so it got `noindex`, an optional password implemented
inside the existing mod_magnet script (**no lighttpd restart**), and per-node
CPU temperature, RAM and load. The firmware has no separate 2.4/5 GHz sensor —
only four SoC `tsens` zones, which is what the page shows.

---

## Results

Measured on the real units (`laptop` = Wi-Fi client, `gateway` = 192.168.1.1).

| Symptom | Before | After |
|---|---|---|
| App cold start | "Can't find your Nokia WiFi device", works on 2nd/3rd try | resolves on the first open (~10 ms probe) |
| Home screen | "Devices — 0 Connected", Wi-Fi points 0 | "Devices — N Connected", nodes online |
| Network map | only Internet + gateway | gateway + all 3 mesh nodes |
| Wi-Fi 6 | 11ac/11n (UCI said 11ax, vendor DB regenerated it) | `ieee80211ax=1` on ath0/ath1/ath11, all 4 units |
| Fast transition | none | `WPA-PSK FT-PSK` (+ `FT-SAE SAE` on the default VAP) |
| Roaming | phone sticks to the old AP | 802.11v BTM request, moves by itself in ~1 s |
| 5 GHz | ch52 / 160 MHz, unmanaged | **ch52 / 160 MHz / 24 dBm**, same on all 4 units |
| Node reboot | config drift, sometimes no rejoin | back in ~3 min on ch52/160, cron intact |
| Latency (laptop) | 991 ms spikes, 2/30 loss during the ch36 test | 0% loss, avg 4–8 ms to any unit |
| WAN latency | — | 0% loss, avg ~60 ms (ISP baseline; first hop 1.2 ms) |
| Wi-Fi throughput | — | 1733 Mbps PHY laptop, ~100 Mbps WAN (plan limit) |
| Dashboard access | open to every LAN client, no noindex | optional password (401/200 verified), `noindex` on page + API |
| Node health | invisible | per-node CPU °C, RAM %, MB free, load every 2 min |

Live proof of the last state, from `diagnostics/widths.sh` + `apstats`:

```text
Device               Unit     VAP   Width Mode                       Rate        RSSI
Laptop             Node .6  ath1  160   IEEE80211_MODE_11AC_VHT160 526M/1733M  -36
iPad                 Node .7  ath11 160   IEEE80211_MODE_11AXA_HE160 6M/864M     -52
iPhone               Node .6  ath11 160   IEEE80211_MODE_11AXA_HE160 1080M/960M  -51
Tablet     Node .22 ath0  20    IEEE80211_MODE_11AXG_HE20  229M/1M     -62
Redmi-phone        Gateway  ath0  20    IEEE80211_MODE_11NG_HT20   96M/96M     -60
```

---

## Repo map

```text
.
├── README.md                   <- you are here
├── docs/
│   ├── 00-JOURNEY.md           <- THE detailed sequence (read this next)
│   ├── SANITIZATION.md         <- what was replaced with placeholders
│   └── DIAGNOSTICS.md          <- the one-shot scripts in diagnostics/
├── diagnostics/                <- read-only health scripts used during the work
│   ├── lag_diag.sh             latency / DNS / retry snapshot of one unit
│   ├── iphone_diag.sh          one client: VAP, rate, RSSI, BTM hits
│   ├── widths.sh               every client + negotiated PHY mode
│   ├── st52.sh                 channel / width / txpower / cfgcli / backhaul
│   ├── topo2.sh                backhaul peer, signal, rate, load
│   ├── ch52_final.sh           apply ch52 + wait for 160 MHz (with fallback)
│   ├── dhcp_check.sh           leases, pool, radvd, IPv6 routes
│   └── v6.sh                   IPv6 prefix / neighbour sanity check
├── app-wsfix/                  <- half 1: the mobile app backend
│   ├── README.md               the four failure layers, quick start
│   ├── docs/                   01-architecture .. 08-dashboard
│   ├── scripts/                00-audit, 01-start, verify, patch, boot hook, rollback
│   ├── theme/                  login-page video + post-login hands backdrop
│   └── oneclick/               Windows GUI/CLI installer for other owners
└── wifi-optimization/          <- half 2: radios, roaming, VoWiFi
    ├── README.md               step 0 .. step 8, channel guide
    ├── docs/                   AUDIT, CHANGES, TROUBLESHOOTING, TUNING-ROUND2, VOWIFI-IPV6
    └── scripts/                00-audit .. 12-5g-ch100-160, roam_steer, check-width
```

---

## Quick start

Reproducing the whole thing takes three commands per half. Read the walkthrough
first; these are the entry points, not a substitute for it.

```sh
# ---------- half 1: the app ----------
sh app-wsfix/scripts/00-audit.sh        # read-only, safe
sh app-wsfix/scripts/01-start-services.sh   # start ddm + websocket as appService
sh app-wsfix/scripts/verify.sh          # expect: 8099 LISTEN, ddm as appService
# still empty Connected list -> patch ddm (see 00-JOURNEY.md phase 4)
# then, to survive reboots:
sh app-wsfix/scripts/install-hook.sh

# ---------- half 2: the radios ----------
sh wifi-optimization/scripts/00-audit.sh           # read-only, safe
sh wifi-optimization/scripts/11-ft-ax-apply.sh --yes   # ax + FT/k/v on all VAPs
sh wifi-optimization/scripts/05-verify.sh             # 10/10 checks
```

Then, per unit, the two things that made the phones actually roam and stop
lagging:

```sh
# ch52 / 160 MHz on every unit (24 dBm is the regulatory cap on DFS, and the
# 24 dBm is what actually removed the lag -- see phase 12)
B=InternetGatewayDevice.LANDevice.1.WLANConfiguration
for n in 5 6 7 8 9 10; do cfgcli -s $B.$n.Channel 52; done
uci set wireless.wifi1.channel='52'; uci set wireless.wifi1.htmode='HT160'
uci commit wireless

# 802.11v roaming assistant, once a minute, from the vendor cron
sh /configs/wsfix/roam_steer.sh -n -v          # dry run first
```

---

## The two halves

**`app-wsfix/`** — *the app cannot see the network.* Architecture, root cause,
the binary patch, persistence, the local dashboard, the one-click installer for
other owners. Read this first if **Devices → Connected** is empty.

**`wifi-optimization/`** — *the network is slow, sticky or weird.* Band
steering, channel planning, Wi-Fi 6, 802.11r/11v/11k, 160 MHz, DFS notes,
VoWiFi over IPv6, and a troubleshooting document with the failure modes that
were actually hit. Read this first if the app is fine but the Wi-Fi is not.

They share one boot hook (`app-wsfix/scripts/ws_app_boot.sh`), which is also
where the roaming cron line is re-added after the vendor rewrites
`/configs/wifi/root`.

---

## Full walkthrough

[`docs/00-JOURNEY.md`](docs/00-JOURNEY.md) is the long version:

| Phase | What it covers | Key result |
|---|---|---|
| 0 | Baseline and symptoms | 0 connected devices, empty map |
| 1 | Access: SSH, key, telnet off | key-only SSH on all 4 units |
| 2 | First open: discovery cache | ~10 ms probes, `X-WS-Cache: hit` |
| 3 | 8099: ddm + websocket as appService | 8099 LISTEN, socket owned correctly |
| 4 | SSID ABI patch | `total_ssids: 8`, clients active |
| 5 | Persistence: firewall hook + watchdog | survives reboot (tested) |
| 6 | Cosmetics: Beacon 3.1 icon, categories | app shows the tower icon, PHY types |
| 7 | Local dashboard + cache headers | `/wsfix/` in ~122 ms |
| 8 | Wi-Fi round 1: steering, ch11, ch52/160 | clean 2.4 GHz, 160 MHz 5 GHz |
| 9 | DNS cache + drift repair | DNS ~0 ms, config aligned |
| 10 | Wi-Fi 6 + 802.11r/k/v on 4 units | `FT-PSK`, 11ax everywhere |
| 11 | Roaming assistant, thresholds | BTM, then relaxed to -78/3/300 |
| 12 | 160 MHz saga: ch100 -> ch36 -> ch52 | 24 dBm is the real fix |
| 13 | Verification + reboot proof | all 4 units, cron intact |
| A–D | Cheat sheet, BusyBox traps, rollback, sanitization | |

---

## Relation to the two earlier repos

This repository is the umbrella: it contains both earlier projects unchanged
(apart from the sanitization pass) plus the chronological walkthrough that ties
them together.

- [`nokia-aap321nk-wifi-optimization`](https://github.com/ifykyk0/nokia-aap321nk-wifi-optimization)
  — the radio/VoWiFi work, same content as `wifi-optimization/` here.
- `nokia-aap321nk-app-wsfix` — the app backend work, same content as
  `app-wsfix/` here.

Use the subfolders here; they are the maintained copies.

---

## Troubleshooting index

| Symptom | Document |
|---|---|
| "Can't find your Nokia WiFi device" on first open | `app-wsfix/docs/07-STARTUP-BEHAVIOUR.md` |
| Connected list empty, map empty | `app-wsfix/docs/02-ROOT-CAUSE.md`, phase 4 |
| App offline after reboot | `app-wsfix/docs/04-PERSISTENCE.md` |
| 30-minute auth block | `app-wsfix/docs/06-TROUBLESHOOTING.md` |
| Dashboard shows wrong width for a mesh client | `app-wsfix/docs/08-DASHBOARD.md` |
| A node is unreachable / blinking | `wifi-optimization/docs/TROUBLESHOOTING.md` §wired node |
| iPhone/iPad stuck at 80 MHz | `wifi-optimization/docs/TROUBLESHOOTING.md` §Apple |
| Phone does not move between nodes | `wifi-optimization/docs/TROUBLESHOOTING.md` §roaming |
| Random channel moves | `wifi-optimization/docs/TROUBLESHOOTING.md` §DFS |
| VoWiFi icon comes and goes | `wifi-optimization/docs/VOWIFI-IPV6.md` |

---

## Safety and rollback

- **Read `app-wsfix/docs/03-DDM-SSID-ABI-PATCH.md` before patching `ddm`.** The
  tool refuses unknown builds; it never patches a different binary blind.
- **Do not run `firstboot` on a working unit.** It erases the node and forces a
  re-onboard. It is only for a node that is already bricked.
- **Never run `wifi reload` casually.** On this firmware it restarts every radio
  and the wireless backhaul stays down for 60–120 s; every node disappears from
  the LAN for 2–3 minutes. A reboot is gentler.
- **Do not delete vendor firewall rules.** The boot hook *inserts* ACCEPT rules
  above the vendor DROPs; it never removes anything.

```sh
sh app-wsfix/scripts/99-rollback.sh            # app backend, ddm, cache, dashboard
sh wifi-optimization/scripts/99-rollback.sh    # radios, FT, steering, 5 GHz
```

Backups are written to `/configs/wssh/backup-*` (wireless, DM DB) and
`/configs/wsfix/ddm.orig` (original daemon). Keep them; never publish them.

---

## Sanitization

Every serial, MAC, SSID, password and real LAN address in this repo is a
placeholder. See [`docs/SANITIZATION.md`](docs/SANITIZATION.md). If you are
adapting this to your own unit, replace the placeholders with your values and
**do not commit them back**.

---

## License

MIT. See `LICENSE` in each half. Not affiliated with, endorsed by or supported
by Nokia or Alcatel-Lucent.
