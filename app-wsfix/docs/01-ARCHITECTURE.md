# Architecture — how the Nokia WiFi app gets its data

The app is a thin client. Almost everything you see on **Home**, **Devices**
and **Network** is pushed from the router over a **local WebSocket**, not fetched
from the HTTP CGIs. That is the key to the whole bug.

## Two channels, two purposes

```text
┌────────────────────┐
│  Nokia WiFi app    │
└─────────┬──────────┘
          │
   ┌──────┴─────────────────────────────────────────────┐
   │                                                    │
   ▼ HTTP :80                                           ▼ WebSocket :8099
login_app.cgi                                       live state pushes
wlan_list_app.cgi                                   ┌──────────────────┐
websoc_session_app.cgi  ── pushes credentials ──►   │ AllDeviceInfo    │
   (runs as appService)                             │ Wifi_Associated_ │
                                                    │   Devices_Update │
                                                    │ SSIDInfo         │
                                                    │ DeviceStatus ... │
                                                    └────────┬─────────┘
                                                             │
                                                    UNIX socket /tmp/wsappl
                                                             │
                                      ┌──────────────────────┴───────────┐
                                      │ /usr/bin/websocket (appService)  │
                                      │ listens 0.0.0.0:8099             │
                                      └──────────────────────▲───────────┘
                                                             │ spawned + supervised
                                      ┌──────────────────────┴───────────┐
                                      │ /usr/bin/ddm        (appService) │
                                      │ device/mesh data model + pusher  │
                                      └──────────────────────▲───────────┘
                                                             │ reads btree / config
                                                   vendor services (pcd, cfgmgr)
```

## HTTP is also the discovery path

Before the WebSocket is opened, the app has to find the gateway over HTTP. A
cold start sends four parallel `GET /login_app.cgi?chk` probes plus one
`GET /get_devmap_cap_status_app.cgi`. On this firmware the stock CGIs take
1.7–4.7 s each and serialise, so the first open times out with “Can't find your
Nokia WiFi device”. This is failure layer 0; the fix is the `mod_magnet`
discovery cache described in
[`07-STARTUP-BEHAVIOUR.md`](07-STARTUP-BEHAVIOUR.md). The WebSocket path is
unchanged.

## Processes and files

| Component | Path | Role |
|---|---|---|
| WebSocket server | `/usr/bin/websocket` | listens on TCP 8099, auth, JSON frames |
| Server library | `/usr/lib/libwebsocket.so` | handshake + `101 Switching Protocols` |
| Client library | `/usr/lib/libws_client.so` | used by `ddm` and the CGIs to talk to `/tmp/wsappl` |
| Data model daemon | `/usr/bin/ddm` | collects devices/mesh/status, spawns `websocket`, pushes frames |
| SSID helper | `/lib/libnal.so` | fills the SSID table that `ddm` reads |
| App session CGI | `/webs/websoc_session_app.cgi` | login as `appService`, pushes app credentials to `/tmp/wsappl` |
| Credential socket | `/tmp/wsappl` | UNIX socket, must be `appService:appService 0640` |
| Daemon config | `/tmp/ws_cfg.conf` | runtime copy of `/usr/bin/ws_cfg.conf` |
| Host/origin setting | `/flash/ws_settings.dat` | runtime copy of `/usr/bin/ws_settings.dat` |
| Logs | `/tmp/websocket.log`, `/tmp/ws_appl.log` | daemon + credential logs |

## Why ownership matters

`websoc_session_app.cgi` runs under lighttpd as **`appService`**. It connects to
`/tmp/wsappl` and writes the app's account credentials there. The daemon reads
those credentials to authenticate the phone.

- If `websocket` is started as **root**, it creates `/tmp/wsappl` as
  `root:root 0640`. `appService` cannot write to it → the daemon has **zero**
  credentials → it rejects every client → after 3 failures the client IP is
  blocked for `MAX_BLOCK_TIME` (1800 s).
- If it is started **by `ddm`** (or explicitly as `appService`) the socket is
  `appService:appService` and auth succeeds.

```
[phone] New Client Connected. Authenticating Client..
Websocket is authenticated !!!
```

## Runtime config

`/tmp/ws_cfg.conf` (copied from `/usr/bin/ws_cfg.conf`):

```text
TIMEOUT=30
MAX_CONNECTIONS=5
MAX_FAILURE_COUNT=3
MAX_BLOCK_TIME=1800
```

`/flash/ws_settings.dat` contains `Host & Origin Validation : false`, which lets
the app connect from the LAN.

## What "Connected" needs in the payload

The app filters the device list. A device shows under **Devices → Connected** only
when the pushed JSON has, at minimum:

- `"active":"1"` (device is associated and considered online), and
- a non-empty `"interface"` (e.g. `"802.11g"` / `"802.11ax"`), and
- a populated `"ssid"` (the SSID name).

If `ddm` cannot read the SSID table, it emits `"active":"0"` and an empty
`"interface"`, so every Wi-Fi client is hidden. That is failure layer 3 — see
[`02-ROOT-CAUSE.md`](02-ROOT-CAUSE.md) and
[`03-DDM-SSID-ABI-PATCH.md`](03-DDM-SSID-ABI-PATCH.md).
