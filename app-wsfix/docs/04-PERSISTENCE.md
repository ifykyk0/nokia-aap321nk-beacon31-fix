# Persistence — surviving a reboot

On this unit the root filesystem is an **overlay whose upper layer is tmpfs**.
Editing `/etc/rc.local`, `/etc/init.d/*` or `/etc/pcd/*` is **lost on reboot**.
Only the UBIFS partitions survive.

## Storage reality

| Path | Backing | Persistent? |
|---|---|---|
| `/` (overlay) | overlayfs, upperdir on **tmpfs** (`/tmp/root`) | **NO** |
| `/tmp` | tmpfs | NO |
| `/configs` | ubifs (`/dev/ubi15_0`) | **YES** |
| `/logs` | ubifs (`/dev/ubi20_0`) | YES |
| `/opt` | ubifs (`/dev/ubi22_0`) | YES |
| `/backup` | ubifs (`/dev/ubi16_0`) | YES |

`/etc/config` is a symlink to `/configs/overlay/etc/config`, so UCI changes are
persistent. That is used to add the boot hook.

## The hook

**Persistent file:** `/configs/wsfix/ws_app_boot.sh` (root:root 0755)

OpenWrt's firewall (`fw3`, started at `S19`) **sources** `config include`
scripts. That is the boot hook. Add it with UCI:

```sh
uci set firewall.ws_app_boot='include'
uci set firewall.ws_app_boot.type='script'
uci set firewall.ws_app_boot.path='/configs/wsfix/ws_app_boot.sh'
uci set firewall.ws_app_boot.family='any'
uci set firewall.ws_app_boot.reload='1'
uci commit firewall
```

`reload '1'` makes `fw3 reload` re-run it too. Because `fw3` **sources** the
file, the script:

- must be POSIX `sh` (BusyBox),
- must not call `exit` and must not use `uci`,
- runs its actual work in a backgrounded subshell so boot is not blocked.

### What the hook does

```text
0. Re-apply ddm ABI patch (MD5-compared) if /usr/bin/ddm != ddm.patched
1. Wait (max ~4 min) for /tmp/nwf-mobileapp-cfg.json
   (pcd runs at S98, firewall at S19, so the vendor config stage is later)
2. Create runtime files as appService:
     /tmp/ws_cfg.conf      <- /usr/bin/ws_cfg.conf
     /flash/ws_settings.dat <- /usr/bin/ws_settings.dat
3. Start ddm: start-stop-daemon -S -b -x /usr/bin/ddm
   (only if ddm is not already running; fw3 re-sources the hook on reload)
   (ddm drops to appService and spawns websocket on 8099)
4. Install the first-open fast path (install_appcache.sh):
     append the mod_magnet block to /webs/config/lighttpd.conf,
     validate it with lighttpd -tt, reload with SIGUSR1,
     seed /webs/appcache from /configs/wsfix/appcache,
     start the refresher (lock /tmp/appcache_refresh.lock).
5. Start ONE watchdog (lock /tmp/ws_app_wd.lock, tmpfs):
   every 60 s, if `ddm` is gone **or 8099 is not listening** (websocket hung):
   kill orphan websocket, rm /tmp/wsappl, restart ddm.
   The port is 0x1FA3 in /proc/net/tcp; the check requires state 0A (LISTEN)
   so TIME_WAIT sockets do not hide a dead server.
```

The full script is [`../scripts/ws_app_boot.sh`](../scripts/ws_app_boot.sh).

### Why the patch must be re-applied

`/` is RAM-backed, so `/usr/bin/ddm` resets to the original binary at boot. The
hook stores the patched binary on `/configs/wsfix/ddm.patched` and copies it back
when the MD5 differs:

```sh
if [ -f /configs/wsfix/ddm.patched ]; then
    set -- $(md5sum /usr/bin/ddm 2>/dev/null); cur="$1"
    set -- $(md5sum /configs/wsfix/ddm.patched 2>/dev/null); want="$1"
    if [ -n "$want" ] && [ "$cur" != "$want" ]; then
        cp /configs/wsfix/ddm.patched /usr/bin/ddm
        chmod 755 /usr/bin/ddm
        echo "[$(date)] hook: ddm SSID ABI patch applied" >> /logs/ws_app_boot.log
    fi
fi
```

## Install

```sh
# on the router, after putting ddm.patched in /configs/wsfix/
sh scripts/install-hook.sh
```

`install-hook.sh` copies the hook to `/configs/wsfix/ws_app_boot.sh`, adds the
firewall include if missing, and runs `fw3 reload` to test it immediately.

## Real reboot test (passed)

A full `sync; reboot` was performed. Everything came back with **no manual
commands**:

| Check | Result |
|---|---|
| Hook log | `hook: start` → `hook: ddm SSID ABI patch applied` → `hook: ddm start rc=0` (~40 s) |
| `/usr/bin/ddm` MD5 | `6a522bd39000d8640d0d88da7ed2ecf8` (patched) |
| `ddm` | running as `appService`, one instance |
| `websocket` | running as `appService`, one instance, parent = `ddm` |
| TCP 8099 | `LISTEN` |
| `/tmp/ws_cfg.conf`, `/flash/ws_settings.dat` | recreated, `appService:appService` |
| `/tmp/wsappl` | recreated, `appService:appService` |
| `total_ssids` | `8`, real SSID names |
| Client rows | `Active=true`, `L2State=Authorized` |
| App | auto-reconnected; **Devices → Connected populated**; map/mesh shown |

Second reboot test, after the first-open cache was added:

| Check | Result |
|---|---|
| Hook log | `appcache: magnet block added` → `lighttpd reloaded (USR1)` → `refresher started` |
| `/webs/config/lighttpd.conf` | contains `# wsfix appcache begin … end` |
| `/webs/appcache/login_chk.html` | 268 B, `"result":0` |
| `/webs/appcache/devmap.html` | 1084 B, `devapp_cap_info` |
| 4 × parallel `?chk` from LAN | 0.02–0.03 s |
| devmap from LAN | 0.006 s |
| Cache persisted | `appcache: persisted (cycle 15)` → `/configs/wsfix/appcache/` |
| Watchdog | no restart storm; port check sees `0x1FA3` LISTEN |

The phone may get a new DHCP lease after reboot — that is normal.

## Notes / gotchas

- The hook runs as root but only starts/stops `ddm`/`websocket`, copies two
  config files and applies the binary patch.
- One watchdog per boot: the lock is a directory on tmpfs, gone after reboot.
- `ddm` already restarts its own `websocket` child; the watchdog only handles
  `ddm` itself dying.
- A **factory reset** may wipe `/configs` (and therefore `/configs/wsfix`);
  reinstall if so.
- A **firmware upgrade** may replace the hook or the `ddm` binary; re-check after
  upgrade.
