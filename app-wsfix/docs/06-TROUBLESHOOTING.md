# Troubleshooting

## App shows "offline" or connection reset

1. Are the daemons running?

   ```sh
   ps w | grep -E '/usr/bin/ddm|websocket' | grep -v grep
   ```

   `websocket`'s parent must be `ddm`. If `ddm` is missing, the boot hook did
   not run — check `/logs/ws_app_boot.log`.

2. Is 8099 listening?

   ```sh
   netstat -tln | grep 8099
   ```

3. Is `websocket` running as **root**?

   ```sh
   ps w | grep websocket | grep -v grep
   ```

   If it shows `root`, kill it and let `ddm` start it instead:

   ```sh
   kill $(pidof websocket) 2>/dev/null
   rm -f /tmp/wsappl /tmp/websocket.log /tmp/ws_appl.log
   kill $(pidof ddm) 2>/dev/null
   start-stop-daemon -S -b -x /usr/bin/ddm
   ```

## Auth failure after 3 tries / 30-minute block

```text
[IP] Unauthorized client is blocked for [~1800 seconds]
```

The block is in memory. Restart the daemon to clear it:

```sh
kill $(pidof websocket) 2>/dev/null
kill $(pidof ddm) 2>/dev/null
rm -f /tmp/wsappl
start-stop-daemon -S -b -x /usr/bin/ddm
```

Also make sure `/tmp/wsappl` is not root-owned:

```sh
ls -la /tmp/wsappl    # must be appService:appService
```

## Daemons run but Connected is still empty

1. Check the patch:

   ```sh
   md5sum /usr/bin/ddm     # expect 6a522bd39000d8640d0d88da7ed2ecf8
   ```

2. Check the SSID count:

   ```sh
   ddmcli show config info | grep -a total_ssids   # expect 8
   ```

3. If it is not 8, the ABI patch is missing or was overwritten by a reboot.
   Re-apply:

   ```sh
   cp /configs/wsfix/ddm.patched /usr/bin/ddm
   chmod 755 /usr/bin/ddm
   kill $(pidof ddm); start-stop-daemon -S -b -x /usr/bin/ddm
   ```

4. Force-quit and reopen the app so it re-subscribes.

## `SSID name is null` / `opermode update ,unable to get root node`

These come from `ddm_getAllWifiDevices` and can appear for stale or non-Wi-Fi
rows. They are **cosmetic** if client entries still carry a real `interface` and
`ssid` (check the WS capture or `ddmcli get btree dump`). They do not by
themselves keep the Connected list empty.

## `pcd` logs `exited with result code 6` every boot

That is the missing legacy `/usr/bin/ha_board` launcher, unrelated to this fix.
The boot hook starts `ddm` directly, so it does not matter.

## First open says "Can't find your Nokia WiFi device"

The discovery cache is not active. Check, on the router:

```sh
grep -n -A3 'wsfix appcache begin' /webs/config/lighttpd.conf
ls -la /webs/appcache
curl -s -o /dev/null -w '%{time_total}s\n' 'http://127.0.0.1/login_app.cgi?chk'
```

- Block missing → `sh /configs/wsfix/install_appcache.sh`
- Cache missing/empty → `sh /configs/wsfix/appcache_refresh.sh --once`
- Refresher dead → see `/tmp/appcache_refresh.lock/pid`, then re-run the
  installer
- Config test failed during install → the installer reverted the block; check
  `/tmp/lighttpd.conf.wsfix.tt`

From a LAN host the cached probe must return `X-WS-Cache: hit` and take
milliseconds. Loopback (`127.0.0.1`) intentionally bypasses the cache.

## Discovery returns 200 but the body is `{"result":-1,"reason":403}`

Two separate causes were seen:

1. **Poisoned cache.** A failed refresh wrote an error body into the cache.
   Delete `/webs/appcache/*.html` and run
   `sh /configs/wsfix/appcache_refresh.sh --once`. Current refresher versions
   validate `"result":0` / `devapp_cap_info` before replacing the cache.
2. **`/tmp/cgi_app_session_nor1` owned by root.** The CGI runs as `appService`
   (uid 1100) and cannot update the session file, so it answers 403. Fix the
   owner and retry:

   ```sh
   chown 1100:1100 /tmp/cgi_app_session_nor1
   chmod 644 /tmp/cgi_app_session_nor1
   ```

   Do not copy this file around with `cp` as root; that is what changes the
   owner.

## lighttpd is down after a config edit

`pcd` (`/etc/pcd/web.pcd`, `FAILURE_ACTION = RESTART`) restarts lighttpd within
seconds. If it does not:

```sh
# always validate in place (conf.d is relative to the config directory)
/webs/config/lighttpd -tt -f /webs/config/lighttpd.conf -m /webs/config/lib

# if the test fails, restore the vendor copy and reload
cp /configs/wsfix/lighttpd.conf.orig /webs/config/lighttpd.conf
kill -USR1 $(pidof lighttpd)
```

To start it manually:

```sh
/sbin/start-stop-daemon -S -b -x /webs/config/start_lighttpd.sh
```

## `ddm` restarts every 60 seconds

The watchdog checks `/proc/net/tcp` for 8099. 8099 is **0x1FA3**, not
`0x1F9B` (8091). The hook requires state `0A` (LISTEN), so TIME_WAIT does not
count. Verify manually:

```sh
grep -q ':1FA3 .* 0A ' /proc/net/tcp && echo listening || echo dead
netstat -tln | grep 8099
```

If the watchdog is running an old copy, replace `/configs/wsfix/ws_app_boot.sh`
from the repo, kill the old watchdog shell, remove `/tmp/ws_app_wd.lock`, and
run `sh /configs/wsfix/ws_app_boot.sh` once.

## BusyBox quirks on this firmware

- `nohup` is **not available** → use `start-stop-daemon -b` or a background
  subshell.
- `timeout` is **not available**.
- `od` is **not available** → use `hexdump` or `grep -a`.
- `start-stop-daemon -K -t` is **not** a safe match-only test on this build — it
  can kill the process. Use `pidof`.
- `tcpdump -i lo` can look empty if the writer is killed; use `-U`/`-c`, or
  capture on `br-lan`.

## Reboot looks like it "failed"

The router can take several minutes to return SSH after `reboot` (observed ~10
minutes in one case). Do not assume failure too early; poll for up to ~10
minutes.

## Factory reset / firmware upgrade

- A factory reset may wipe `/configs` and therefore `/configs/wsfix`. Reinstall.
- A firmware upgrade may replace `/usr/bin/ddm` or the boot hook. Re-check
  `md5sum /usr/bin/ddm`, the `firewall` include, and the hook log.
- If `libnal.so` changed, the patch offsets must be re-derived. See
  [`03-DDM-SSID-ABI-PATCH.md`](03-DDM-SSID-ABI-PATCH.md#re-deriving-the-patch-different-firmware).

## App still shows duplicates

That is MAC randomisation on iOS/Android (private Wi-Fi address). The live row
is `active:"1"`, the stale one is `active:"0"` and hidden. Optionally disable
"Private Wi-Fi Address" on the device for a stable single entry.
