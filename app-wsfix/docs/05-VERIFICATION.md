# Verification

Two levels: **runtime state** on the router, and an optional **packet capture**
proving the app actually receives active devices.

## 1. Runtime state

```sh
# daemons
ps w | grep -E '/usr/bin/ddm|websocket' | grep -v grep

# listener + socket owner
netstat -tln | grep 8099
ls -la /tmp/wsappl
cat /proc/net/unix | grep wsappl

# SSID table (needs the ABI patch)
ddmcli show config info | grep -aE "total_ssids|ssidName"

# client rows
ddmcli get btree dump | grep -aiE "InterfaTy|OperSt|L2State" | head

# daemon logs
tail -n 20 /tmp/websocket.log
tail -n 20 /tmp/ws_appl.log
tail -n 20 /logs/ws_app_boot.log
```

Expected:

```text
ddm ... appService
websocket ... appService
tcp 0 0 0.0.0.0:8099 0.0.0.0:* LISTEN
srw-r----- 1 appService appService /tmp/wsappl
SSID Info  total_ssids: 8
  ssidIndex:1  ssidName:<MAIN_SSID>
  ...
InterfaTy=802.11g  OperSt=L2C  Active=true  L2State=Authorized
Websocket is authenticated !!!
```

`scripts/verify.sh` runs the read-only subset of the above.

## 2. First-open cache (discovery probes)

Run these **from a LAN host**, not from the router itself (the fast path
intentionally only applies to non-loopback clients):

```sh
# four parallel probes, like the app's cold start
for i in 1 2 3 4; do
  curl -s -o /dev/null -w '%{time_total}s\n' \
    'http://<ROUTER_IP>/login_app.cgi?chk' &
done
wait

curl -s -o /dev/null -w '%{time_total}s\n' \
  'http://<ROUTER_IP>/get_devmap_cap_status_app.cgi'

# cache marker
curl -s -D - -o /dev/null 'http://<ROUTER_IP>/login_app.cgi?chk' | grep -i x-ws-cache
```

Expected:

```text
0.01-0.04 s   (each chk, even in parallel)
0.006-0.02 s  (devmap)
X-WS-Cache: hit
```

On the router:

```sh
ls -la /webs/appcache
head -c 40 /webs/appcache/login_chk.html      # {"result":0,...
head -c 40 /webs/appcache/devmap.html         # { "devapp_cap_info":...

# the body served by the cache must match the real CGI
curl -s 'http://127.0.0.1/login_app.cgi?chk' > /tmp/a
curl -s -H 'X-WS-Refresh: 1' 'http://127.0.0.1/login_app.cgi?chk' > /tmp/b
md5sum /tmp/a /tmp/b                            # same hash, 268 B

# refresher is alive and updating the files
cat /tmp/appcache_refresh.lock/pid
stat -c '%n %Y %s' /webs/appcache/login_chk.html
```

Fallback sanity (must behave like stock):

```sh
curl -s -o /dev/null -w '%{http_code}\n' 'http://<ROUTER_IP>/login_app.cgi?other'
curl -s -o /dev/null -w '%{http_code}\n' -X POST 'http://<ROUTER_IP>/login_app.cgi'
```

## 3. WebSocket payload capture (optional, end-to-end)

The app's traffic is plaintext WebSocket on LAN. You can capture it on the
bridge:

```sh
tcpdump -i br-lan -s0 -A -U -c 20000 "tcp port 8099" > /tmp/ws_cap.txt
# open the app, browse Devices → Connected, then Ctrl-C
```

Note: BusyBox `tcpdump` works, but there is **no `od`** on this firmware. Use
`grep -a`/`hexdump`, not `od`.

### What a good payload looks like

Before the patch, clients were present but inactive:

```json
{"event":"AllDeviceInfo","payload":[
  {"mac":"AA:BB:CC:DD:EE:FF","host":"phone","interface":"","active":"0","ssid":""}
]}
```

After the patch, active clients carry a real interface and SSID:

```json
{"event":"AllDeviceInfo","payload":[
  {"mac":"AA:BB:CC:DD:EE:FF","host":"phone","interface":"802.11g","active":"1","band":"5","ssid":"<MAIN_SSID>"},
  {"mac":"AA:BB:CC:DD:EE:01","host":"laptop","interface":"802.11g","active":"1","band":"2.4","ssid":"<OTHER_SSID>"}
]}
```

Useful greps:

```sh
grep -ac '"event":"AllDeviceInfo"'        /tmp/ws_cap.txt
grep -ac '"active":"1"'                   /tmp/ws_cap.txt
grep -ac '"interface":"'                  /tmp/ws_cap.txt
grep -aoE '"active":"[01]"[^}]{0,120}'    /tmp/ws_cap.txt | head
```

> The `AllDeviceInfo` JSON can be split across TCP segments. `grep -o
> '.{0,700}AllDeviceInfo.{0,700}'` may return nothing on BusyBox even when the
> frame is present — use `grep -a -A 12 AllDeviceInfo` instead.

## 4. App-side confirmation

Open the Nokia WiFi app:

- **Home:** Devices → `N Connected` (non-zero), Wi-Fi points online/offline.
- **Devices → Connected:** lists phone/tablet/laptop with signal bars.
- **Network → Map:** `Internet → <GATEWAY> → mesh nodes`.

If the router state is good but the app still shows nothing, force-quit the app
(so it reconnects and re-subscribes) and retry.

## 5. Inactive duplicates

iOS/Android rotate **private Wi-Fi addresses**, so the same phone/tablet can
appear as two btree rows (one live, one stale/disassociated). The app only
shows `active:"1"` rows, so the Connected list is correct; the stale row stays
in the btree until it ages out. Not a bug in this fix.

## One-shot verification script

```sh
sh scripts/verify.sh
```

It prints PASS/FAIL for: daemons running, 8099 listening, socket owner, SSID
count, at least one active client, and the two bridge-filter exceptions
(gateway Wi-Fi app ports, mesh node SSH).

### Bridge-filter rules must be *above* the vendor DROPs

The vendor bridge filter is rebuilt on `wifi reload`/boot and its `-j DROP`
rules can end up in front of our `-j ACCEPT` rules. ebtables is first-match, so
a rule that merely *exists* is not enough — position decides.

Symptom: the gateway pings and the app works over Ethernet, but from every
SSID the router web UI/SSH times out and mesh nodes look "offline" (ping still
works because ICMP is not dropped). From the router itself the nodes are
reachable, so it looks like the nodes crashed.

Check rule order:

```sh
ebtables -L INPUT   | head -12     # ACCEPTs must be above the DROPs
ebtables -L FORWARD | head -16     # node 192.168.1.x ACCEPTs above "-i ath0 -o ! eth0+ -j DROP"
```

`ws_app_boot.sh` now deletes any existing copy and re-inserts the ACCEPT at
position 1 (`ebtables -I ... 1`) on every hook run and every 60 s watchdog
tick. `verify.sh` fails if a rule is missing *or* sits below the matching
DROP (`below-drop` in the output). It never changes anything.
