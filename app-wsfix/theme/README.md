# Login-page theme

A small cosmetic overlay for the stock Nokia web UI, served by the existing
lighttpd — no daemon, port or lighttpd config change.

- **Before login:** a muted, looping, `playsinline` video (`loop.mp4`) sits beside
  the login card on desktop and above it on mobile. `hands.png` is its poster.
- **After login:** a faint hands-heart backdrop (`hands.png`, opacity `0.115`)
  fills `#main-content` behind the UI.

It only injects one `<link>` + `<script>` line into `/webs/web_whw/index.html`
and copies four static files to `/webs/web_whw/ambient/` (about 0.52 MB live).
The page and script are plain DOM/CSS; no router config, Wi-Fi or firewall state
is touched.

## Files

| File | Purpose |
|---|---|
| `ambient.js` | mounts the video on the login card; removes it after login |
| `ambient.css` | layout for the login video and the post-login faded backdrop |
| `loop.mp4` | looping muted clip (`h264`, ~5.6 s) |
| `hands.png` | video poster + post-login backdrop |
| `apply.sh` | idempotent installer: copies assets and marks `index.html` |
| `install.sh` | copy-and-apply helper, called by the boot hook if present |

## Install on an existing `/configs/wsfix` gateway

Copy these files into `/configs/wsfix/ambient/` (placeholder IP — use your own
gateway), then run the installer **on the gateway**:

```sh
ssh root@<GATEWAY_IP> 'mkdir -p /configs/wsfix/ambient'
scp -O app-wsfix/theme/ambient.css app-wsfix/theme/ambient.js \
       app-wsfix/theme/apply.sh app-wsfix/theme/install.sh \
       app-wsfix/theme/loop.mp4 app-wsfix/theme/hands.png \
       root@<GATEWAY_IP>:/configs/wsfix/ambient/
ssh root@<GATEWAY_IP> 'chmod 755 /configs/wsfix/ambient/apply.sh /configs/wsfix/ambient/install.sh; sh /configs/wsfix/ambient/install.sh'
```

`install.sh` adds the boot-hook line to `/configs/wsfix/ws_app_boot.sh` if it is
not already there (this repo's `ws_app_boot.sh` already ships it), runs
`apply.sh`, and checks the four asset URLs return `200`.

## Persistence and disable

The `ws_app_boot.sh` hook runs `apply.sh` on every firewall/boot pass, so the
theme survives reboots even when `/webs` is repopulated from flash.

```sh
sh /configs/wsfix/ambient/apply.sh off      # strip the injected block, write disabled flag
touch /configs/wsfix/ambient/disabled       # belt-and-braces if called from boot hook
rm /configs/wsfix/ambient/disabled          # re-enable
sh /configs/wsfix/ambient/apply.sh          # re-apply now
```

`apply.sh off` removes the `<link>`/`<script>` block from `index.html`; the
stock page markup is left intact. The four static files stay on disk until
removed, but are not referenced once disabled.

## Notes

- `apply.sh` expects the stock page to contain `<app-root>` and `</head>`; it
  refuses to edit anything else.
- The video never autoplays with sound and is skipped entirely if the login
  element is not on the page.
- No credentials, SSIDs, MACs or router addresses are stored in this directory.
