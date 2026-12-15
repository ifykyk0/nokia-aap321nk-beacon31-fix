# Startup behaviour — first open, and why it sometimes needs 2–3 opens

There are **two independent startup problems** on this unit:

1. **First open after the app is cold: “Can't find your Nokia WiFi device”.**
   The app fires several discovery HTTP probes in parallel; on stock firmware
   they take 1.7–4.7 s each and serialise, so the first attempt exceeds the
   app's timeout. A second or third open succeeds because fewer probes are in
   flight. This is fixed by the `mod_magnet` cache in
   [`../scripts/appcache/`](../scripts/appcache/) — see below.
2. **WebSocket socket churn after the app connects.** The app opens 2–4
   parallel WebSocket connections and closes the duplicates. This is normal and
   is covered in [the second half](#websocket-connection-churn).

The cache fix does not touch the WebSocket path.

## First open: “Can't find your Nokia WiFi device”

### What the app sends

A cold app start issues **four parallel** discovery probes, all
`GET /login_app.cgi?chk` (a successful login later does `POST /login_app.cgi`).
It also asks for `GET /get_devmap_cap_status_app.cgi` once.

Measured on the stock CGI (single client, router otherwise idle):

| Request | Time |
|---|---|
| 1 × `GET /login_app.cgi?chk` | 1.7–2.6 s (three ~0.7 s stalls inside) |
| 2 × parallel `?chk` | ~3.2 s |
| 4 × parallel `?chk` | **5.0–9.7 s** (they serialise) |
| `GET /get_devmap_cap_status_app.cgi` | 2.8–4.7 s |

The app gives up around 4–5 s, hence the “device not found” screen. A retry
sends fewer probes and usually fits inside the budget — the “open it 2–3
times” behaviour.

Cloud, DNS, mDNS, `obuspa`, the VoWiFi watchdog and data sync were all ruled
out; the latency is in the local CGI path itself.

### Why the response can be cached

Both discovery responses are **deterministic** for this firmware:

| Response | Size | Same body across `Host` / cookies? | `Set-Cookie`? |
|---|---|---|---|
| `login_app.cgi?chk` | 268 B | yes | no |
| `get_devmap_cap_status_app.cgi` | 1084 B | yes | no |

`?chk` does **not** create or update the app session. Session creation happens
in `POST /websoc_session_app.cgi` (`Session_START` / `Session_AUTH`). Caching
`?chk` therefore cannot break login or WebSocket auth.

### The fix: lighttpd `mod_magnet` + Lua

The stock CGI binaries decide their behaviour from their own path/argv[0]
(`/webs/login_app.cgi` → 200, a renamed copy → 302, `/configs/...` → 403), so
wrapping or `exec`-ing them from another path does **not** work. Instead the
requests are intercepted **before** they reach the CGI:

```text
app ──GET /login_app.cgi?chk──────────────────────────────► lighttpd
                                                              │
                                        mod_magnet appcache.lua
                                          ├─ GET + exact ?chk ──► /webs/appcache/login_chk.html  (HTTP 200, ~10 ms)
                                          └─ anything else ─────► stock CGI at /webs/login_app.cgi
```

Only plain `GET` with the exact stock query is served from cache. POST, other
query strings, a missing cache file, and refresh probes carrying
`X-WS-Refresh: 1` go to the real CGI. The cached reply mirrors the stock
security/CORS headers (CSP, `X-Frame-Options`, `Access-Control-Allow-Origin:
http://localhost:8080`, …) so WebView-based clients see no difference.

The Lua script is [`../scripts/appcache/appcache.lua`](../scripts/appcache/appcache.lua).
It is wired in by appending this block to `/webs/config/lighttpd.conf`:

```text
server.modules += ( "mod_magnet" )
magnet.attract-raw-url-to = ( "/configs/wsfix/appcache.lua" )
```

`/webs` is tmpfs and the config is regenerated from the vendor copy on reboot,
so the block is re-applied by the boot hook every time.

### Refresh + validation

[`../scripts/appcache/appcache_refresh.sh`](../scripts/appcache/appcache_refresh.sh)
rewrites the cache from the real CGI:

- `?chk` every 30 s; devmap every 10th cycle (~5 min, it is mostly static);
- every request carries `X-WS-Refresh: 1`, so it bypasses the cache;
- while a cache file is missing or invalid it retries every 10 s;
- a response only replaces the cache if it validates:
  - `?chk` must contain `"result":0`,
  - devmap must contain `devapp_cap_info`;
- the last good pair is copied to `/configs/wsfix/appcache/` every 30th cycle
  (~15 min) **only if the content changed**, written through a temp file, and
  re-seeded into tmpfs at boot. This keeps UBIFS writes and log growth tiny.

Validation matters: during development one transient `403` body
(`{"result":-1,"reason":403}`) was cached and served to the app until a
validated refresh replaced it.

### Expected timings after the fix

| Request | Stock | Fixed |
|---|---|---|
| `GET /login_app.cgi?chk` (LAN) | 1.7–2.6 s | **0.01–0.04 s** |
| 4 × parallel `?chk` | 5.0–9.7 s | **0.02–0.09 s** |
| `get_devmap_cap_status_app.cgi` | 2.8–4.7 s | **0.006–0.02 s** |
| Refresh probe (internal) | — | 2–3 s, background |
| POST `/login_app.cgi` | unchanged | unchanged |
| Other query strings | unchanged | unchanged |

Check it yourself:

```sh
curl -s -o /dev/null -w '%{time_total}\n' 'http://<ROUTER_IP>/login_app.cgi?chk'
curl -s -D - -o /dev/null 'http://<ROUTER_IP>/login_app.cgi?chk' | grep -i x-ws-cache
# expect: X-WS-Cache: hit
```

The refresh path still returns the real body:

```sh
curl -s -H 'X-WS-Refresh: 1' 'http://<ROUTER_IP>/login_app.cgi?chk' | head -c 32
```

### Rollback

```sh
sh scripts/99-rollback.sh
```

or manually: remove the `# wsfix appcache begin … end` block from
`/webs/config/lighttpd.conf`, `kill -USR1` lighttpd, remove `/webs/appcache`
and `/tmp/appcache`, and stop the refresher
(`kill $(cat /tmp/appcache_refresh.lock/pid)`).

### Persistence

| File | Backing | Purpose |
|---|---|---|
| `/configs/wsfix/appcache.lua` | UBIFS | magnet script |
| `/configs/wsfix/appcache_refresh.sh` | UBIFS | refresher |
| `/configs/wsfix/install_appcache.sh` | UBIFS | boot installer |
| `/configs/wsfix/appcache/` | UBIFS | last good responses |
| `/configs/wsfix/lighttpd.conf.orig` | UBIFS | vendor config backup |
| `/webs/appcache/` | tmpfs | live cache served by Lua |
| `/webs/config/lighttpd.conf` | tmpfs | patched at boot |

The boot hook runs `install_appcache.sh`, which re-adds the magnet block,
validates the config with `lighttpd -tt`, reloads with `SIGUSR1` and starts the
refresher. A real reboot test passes: block added, cache seeded, refresher up,
`?chk` in ~0.02 s.

## WebSocket connection churn

Short answer: the backend authenticates in **0–1 s** and builds the device list
in **~1 s** after a session starts. Occasional duplicate sockets are the Nokia
app's own cold-start / socket-churn behaviour, not the backend being down.

This section records what the router actually logs, so the behaviour is not
mistaken for a regression.

### What the app does on launch

While you open and move around the app, it opens and closes several WebSocket
connections. A typical burst looks like this (from `/tmp/websocket.log`):

```text
14:41:22 New Client Connected ... Waiting for username and password
14:41:23 Websocket is authenticated !!!
14:41:29 Client reports that he is shutting down.

14:41:34 New Client Connection configured     <- 3 sockets at once
14:41:34 New Client Connected ... Waiting
14:41:34 New Client Connected ... Waiting
14:41:34 Authentication Timeout Shutting client down   (socket closed before auth)
14:41:34 Authentication Timeout Shutting client down   (socket closed before auth)
14:41:35 Websocket is authenticated !!!       <- the one it keeps

14:41:45 New Client Connected ... Websocket is authenticated !!!
14:41:46 Client reports that he is shutting down.
```

- The app opens **2–4 parallel** connections on startup/screen changes.
- It authenticates one and **immediately closes the duplicates**.
- The server logs those closed-before-auth sockets as
  `[Timeout]Authentication Timeout Shutting client down`. They are **benign
  duplicate closes**, not failed logins and not IP blocks.

### Measured auth time

Parsing `New Client Connected` → `Websocket is authenticated` over a long
session gave:

```text
0s, 0s, 0s, 1s, 2s, 0s, 1s, 1s, 1s, 1s, 1s, 1s, 4s, 0s, 1s
```

- Normal: **0–1 s**.
- One outlier: **4 s** during a load spike (the router was at load average
  ~5–8). The app's own connect wait is short, so a 4 s auth can make that one
  attempt close and retry.

### Measured data build

After a successful auth, `ddm` gets a session-start notification and pushes the
device list almost immediately:

```text
15:04:14 New Client Connected / authenticated
15:04:15 DDM:ddm_postSessionData: ddm_handleNotifySessionStart Recived
15:04:15 DDM:ddm_createDeviceInfo ... (all clients)
15:04:20 getAllSSIDInfo total ssid =8
```

So the payload is ready in **~1 s**, not "many seconds of sync".

### Runtime config is generated by `ddm`

`/tmp/ws_cfg.conf` is **not** just a copy of `/usr/bin/ws_cfg.conf`. `ddm`
writes it with `ddm_ws_cfgDefaultInit` / `ddm_ws_generateCfgFile`. On this unit
the live values are:

```text
TIMEOUT=30
MAX_CONNECTIONS=5
MAX_FAILURE_COUNT=3
MAX_BLOCK_TIME=120
MAX_KEEP_ALIVE_TIME=300
SERVER_IP=<ROUTER_IP>
```

Note `MAX_BLOCK_TIME=120`: even a genuine auth block clears in **2 minutes**,
not 30. Changing `TIMEOUT`/`MAX_CONNECTIONS` means patching `ddm`'s defaults;
the file is regenerated, so editing it alone does not persist.

### What to do when it happens

1. Give the first open ~5–10 s before deciding it is empty.
2. If Home is still blank, force-quit the app once and reopen. That forces a
   fresh `Session_START`, which triggers a fresh push.
3. Make sure the phone is on the router's LAN (not cellular / guest / VPN).
4. Check the daemons are healthy instead of reinstalling:

   ```sh
   sh scripts/verify.sh
   ```

5. If auth is consistently slow, check router load (`uptime`). Heavy load
   (mesh churn, logging) makes the occasional 4 s spike more likely.

### Optional hardening

The boot hook's watchdog restarts `ddm` if it dies or if `websocket` stops
listening on 8099 (not just when `ddm` dies). The repo's
[`../scripts/ws_app_boot.sh`](../scripts/ws_app_boot.sh) includes this check.
It only takes effect after the updated hook is installed and the router boots
(or the watchdog is restarted).

> Firmware detail: 8099 is `0x1FA3` in `/proc/net/tcp`. A wrong hex constant
> (`0x1F9B`) makes the watchdog think the port is always down and restart `ddm`
> every 60 s. The hook checks `':1FA3 .* 0A '` (LISTEN) and ignores `TIME_WAIT`.

### How to measure it yourself

```sh
# per-connection auth duration
awk '
  /New Client Connected\. Authenticating Client/ { t=$2; split(t,a,":"); st=a[1]*3600+a[2]*60+a[3]; c=t; p=1; next }
  /Websocket is authenticated/ && p { t=$2; split(t,a,":"); en=a[1]*3600+a[2]*60+a[3]; printf "%s -> %s = %ds\n", c, t, en-st; p=0 }
' /tmp/websocket.log

# counts
grep -ac 'Websocket is authenticated' /tmp/websocket.log
grep -ac 'Authentication Timeout'     /tmp/websocket.log
grep -ac 'blocked'                    /tmp/websocket.log   # expect 0
```
