# Root cause — the four failure layers

This is the diagnosis as it actually happened, in order. The discovery layer
(layer 0) decides whether the first open finds the gateway at all; layers 1–3
decide whether Connected/map show data once it does. Fixing only one layer
leaves part of the app broken.

---

## Layer 0 — discovery probes time out on first open

Before any WebSocket traffic, the app must discover the gateway over HTTP. On a
cold start it sends **four parallel** `GET /login_app.cgi?chk` probes (plus one
`get_devmap_cap_status_app.cgi`).

Measured on stock firmware:

```text
1 probe                1.7-2.6 s
2 parallel             ~3.2 s
4 parallel             5.0-9.7 s   (serialised)
devmap                 2.8-4.7 s
```

The app's patience is ~4–5 s, so the first launch ends with “Can't find your
Nokia WiFi device”. A retry has fewer probes in flight and succeeds — the
familiar “open it 2–3 times” workaround.

Cloud/MQTT, DNS, mDNS, `obuspa` and the VoWiFi watchdog were ruled out; the
cost is inside the local CGI path. The responses are deterministic
(`?chk` 268 B, devmap 1084 B, no `Set-Cookie`), so they are safe to cache.

Fix: `mod_magnet` + Lua serves those two probes from a validated tmpfs cache in
milliseconds; everything else still reaches the stock CGI. Details and
timings: [`07-STARTUP-BEHAVIOUR.md`](07-STARTUP-BEHAVIOUR.md).

---

## Layer 1 — nothing listens on TCP 8099

The app opens `ws://<ROUTER_IP>:8099`. On a fresh boot that port has **no
listener**, so the connection is reset and the app shows "no connected devices".

Why nothing starts:

- `ddm` (`/usr/bin/ddm`) is the process that starts and supervises
  `/usr/bin/websocket` (websocket's parent is `ddm`).
- `ddm` is **not referenced by any boot script** on this firmware.
- The `pcd` rule meant for it (`/etc/pcd/HAFORDDM.pcd`) actually runs
  `/usr/exe/ha_board.sh`, which only copies JSON configs.
- The legacy launcher `/usr/bin/ha_board` referenced by `HABOARD.pcd` **does
  not exist**, so `pcd` logs `exited with result code 6` every boot.

Result: no `ddm` → no `websocket` → no WebSocket server → no data.

Runtime symptom:

```text
$ netstat -tln | grep 8099
(no output)
```

---

## Layer 2 — wrong owner / socket permission breaks auth

If you start `websocket` as **root**, the handshake succeeds
(`HTTP/1.1 101 Switching Protocols`) but auth fails:

```text
Waiting for username and password from client.
[Authentication]Websocket Server Invalid Account Credentials.
[IP] Client Authentication Failed[Failure Count: 3]
[IP] Unauthorized client is blocked for [~1800 seconds]
```

Cause:

- `websocket` creates `/tmp/wsappl`; as root it is `root:root 0640`.
- `websoc_session_app.cgi` runs as **`appService`** and cannot write to it, so
  the daemon never receives the app credentials.
- With 0 credentials, every client is rejected. After 3 failures the source IP
  is blocked for `MAX_BLOCK_TIME` (1800 s, in-memory only).

Fix: run `ddm`/`websocket` **as `appService`**. `ddm` does this itself when
started normally.

```text
$ ls -la /tmp/wsappl
srw-r----- 1 appService appService ... /tmp/wsappl
```

Also remove stale **root-owned** `/tmp/wsappl` and logs before restarting — in
the sticky `/tmp`, a later `appService` process cannot unlink them.

---

## Layer 3 — `ddm` / `libnal.so` SSID-table ABI mismatch

With layers 1 and 2 fixed, the mesh map renders, but **Connected stays empty**.
Every Wi-Fi client in the push payload looks like this:

```json
{"mac":"AA:BB:CC:DD:EE:FF","host":"phone","interface":"","active":"0","ssid":""}
```

So the app filters them out.

### Why

`ddm` and the shipped `/lib/libnal.so` were built against different versions of
the SSID-table API:

- `ddm`'s `getAllSSIDInfo` (at `0x224cc`) allocates the table and reads the
  **element count** from `buffer+0x3FC` — the "product max SSIDs" layout, sized
  for `ddm_getProductMaxSSIDs()` = **12** entries.
- The shipped `libnal.so` `nal_getSsidList` fills only **8 entries**
  (stride `0x55` bytes) and writes the **element count** at `buffer+0x2A8`.

Therefore `ddm` always read count = **0**:

```text
getAllSSIDInfo:1551: total_ssids = 0
```

With no SSIDs it cannot map a client's radio to an SSID, so
`ddm_getInterfaceType()` returns interface type `0` (invalid), and
`ddm_createDeviceInfo` serialises `"active":"0"` with an empty `"interface"`.

The device is still added to the JSON array (the row count is non-zero), which
is why the **count** can look plausible while the **list** is empty.

### Evidence collected on the unit

```text
# SSID table is empty for ddm, even though the radios have SSIDs
ddmcli show config info
SSID Info  total_ssids: 0

# libnal is the 8-entry variant
md5sum /lib/libnal.so          # c09f8775...

# the client row is present but untyped/inactive
<btree>
  InterfaTy=(none)  OperSt=...  Active=false
```

After the patch (layer 3 fix), the same commands show:

```text
SSID Info  total_ssids: 8
  ssidIndex:1  ssidName:<MAIN_SSID>
  ssidIndex:2  ssidName:<OTHER_SSID>
  ...

<btree>
  InterfaTy=802.11g  OperSt=L2C  Active=true  L2State=Authorized
```

### Two ways to fix it

| Option | Effect | Verdict |
|---|---|---|
| Patch `/lib/libnal.so` to write the count at `+0x3FC` | fixes `ddm` but changes a **shared** library used by other processes | **Rejected** |
| Patch `ddm` to read the count from `+0x2A8` | only `ddm` changes; `libnal.so` stays untouched | **Chosen** |

The patch, its offsets and a safe patcher:
[`03-DDM-SSID-ABI-PATCH.md`](03-DDM-SSID-ABI-PATCH.md).

---

## Layer summary

| Layer | Symptom | Root cause | Fix |
|---|---|---|---|
| 0 | “Can't find your Nokia WiFi device” on first open | 4 parallel `?chk` probes, 1.7–2.6 s each, serialised to 5–9 s | `mod_magnet` cache (layer 0 fix) |
| 1 | 8099 connection reset; no devices/map | `ddm` never started; 8099 has no listener | start `ddm` at boot (hook) |
| 2 | `101` handshake then auth failure; 30-min block | `websocket` as root; `/tmp/wsappl` not writable by `appService` | run as `appService` |
| 3 | daemons up but **Connected** empty | `ddm` reads SSID count at `+0x3FC`, `libnal` writes `+0x2A8` | patch `ddm` (4 words) |

All four must be fixed for a cold start to work end-to-end.
