#!/bin/sh
# Installs the mod_magnet fast path that serves the app discovery responses
# from /webs/appcache, and starts the refresher.
#
#   /webs         is an overlay on tmpfs -> config + cache must be re-applied
#                 on every boot.
#   /configs      is UBIFS               -> lua script, last-good cache and the
#                 vendor lighttpd.conf copy persist across reboots.
#
# Idempotent and safe to re-run at boot, manually, or from the refresher.
#
# Usage: install_appcache.sh [--no-refresh] [--no-start]

CONF=/webs/config/lighttpd.conf
ORIG=/configs/wsfix/lighttpd.conf.orig
APPROOT=/webs/appcache
PERSIST=/configs/wsfix/appcache
LOG=/logs/ws_app_boot.log
REFRESH=1
START=1

for a in "$@"; do
    case "$a" in
        --no-refresh) REFRESH=0 ;;
        --no-start)   START=0 ;;
    esac
done

/bin/mkdir -p "$APPROOT" "$PERSIST" /configs/wsfix/real 2>/dev/null
/bin/chmod 755 "$APPROOT" /configs/wsfix "$PERSIST" 2>/dev/null

# --- stock CGIs must be at their real paths (mod_magnet sits in front) -----
for name in login_app.cgi get_devmap_cap_status_app.cgi; do
    live="/webs/$name"
    keep="/configs/wsfix/real/$name"
    [ -f "$keep" ] || continue
    if [ -f "$live" ] && /usr/bin/head -1 "$live" 2>/dev/null | /bin/grep -q '^#!'; then
        /bin/cp -f "$keep" "$live"
        /bin/chmod 755 "$live"
        /bin/echo "[$(/bin/date)] appcache: restored stock $name" >> "$LOG" 2>/dev/null
    fi
done

# --- seed the tmpfs cache from the persisted last-good copy ---------------
valid_chk() {
    [ -s "$1" ] && /bin/grep -q '"result":0' "$1" 2>/dev/null
}

valid_devmap() {
    [ -s "$1" ] && /bin/grep -q 'devapp_cap_info' "$1" 2>/dev/null
}

for f in login_chk.html devmap.html; do
    [ -s "$APPROOT/$f" ] && continue
    [ -s "$PERSIST/$f" ] || continue
    case "$f" in
        login_chk.html) valid_chk "$PERSIST/$f" || continue ;;
        devmap.html)    valid_devmap "$PERSIST/$f" || continue ;;
    esac
    /bin/cp -f "$PERSIST/$f" "$APPROOT/$f"
done
/bin/chmod 644 "$APPROOT/login_chk.html" "$APPROOT/devmap.html" 2>/dev/null

# --- refresh once only if a cache file is missing or invalid ---------------
need=0
valid_chk "$APPROOT/login_chk.html" || need=1
valid_devmap "$APPROOT/devmap.html" || need=1
if [ "$REFRESH" -eq 1 ] && [ "$need" -eq 1 ]; then
    /bin/sh /configs/wsfix/appcache_refresh.sh --once >/dev/null 2>&1
fi

# --- keep /configs in sync without a network fetch -------------------------
/bin/sh /configs/wsfix/appcache_refresh.sh --persist-only >/dev/null 2>&1

# --- wire mod_magnet into lighttpd.conf -----------------------------------
if [ -f "$CONF" ] && ! /bin/grep -q 'wsfix appcache begin' "$CONF" 2>/dev/null; then
    [ -f "$ORIG" ] || /bin/cp -f "$CONF" "$ORIG"
    /bin/cp -f "$CONF" /tmp/lighttpd.conf.wsfix.pre
    cat >> "$CONF" <<'EOC'

# wsfix appcache begin (first-open fix; re-applied at boot by install_appcache.sh)
server.modules += ( "mod_magnet" )
magnet.attract-raw-url-to = ( "/configs/wsfix/appcache.lua" )
# wsfix appcache end
EOC
    if ! /webs/config/lighttpd -tt -f "$CONF" -m /webs/config/lib >/tmp/lighttpd.conf.wsfix.tt 2>&1; then
        /bin/cp -f /tmp/lighttpd.conf.wsfix.pre "$CONF"
        /bin/echo "[$(/bin/date)] appcache: config test FAILED, reverted" >> "$LOG" 2>/dev/null
    else
        /bin/echo "[$(/bin/date)] appcache: magnet block added" >> "$LOG" 2>/dev/null
    fi
fi

# --- long-lived cache for the hashed SPA bundles ---------------------------
# /web_whw/*-XXXXXXXX.js|css are content-hashed and never change in place.
# The stock config sends "Cache-Control: no-store" for everything, so the
# browser re-downloaded the 4.9 MB bundle on every open and lighttpd (single
# worker) queued the login CGIs behind it -> 3-5 s "buffering" on the web UI.
if [ -f "$CONF" ] && ! /bin/grep -q 'wsfix static cache begin' "$CONF" 2>/dev/null; then
    /bin/cp -f "$CONF" /tmp/lighttpd.conf.static.pre
    cat >> "$CONF" <<'EOC'

# wsfix static cache begin (hashed SPA assets; re-applied at boot)
$HTTP["url"] =~ "^/web_whw/[^/]+-[A-Z0-9]{8}\.(js|css)$" {
    setenv.set-response-header = ( "Cache-Control" => "public, max-age=31536000, immutable" )
    expire.url = ( "" => "access plus 1 years" )
}
$HTTP["url"] =~ "^/web_whw/(assets|media)/" {
    setenv.set-response-header = ( "Cache-Control" => "public, max-age=2592000" )
    expire.url = ( "" => "access plus 30 days" )
}
# wsfix static cache end
EOC
    if ! /webs/config/lighttpd -tt -f "$CONF" -m /webs/config/lib >/tmp/lighttpd.static.tt 2>&1; then
        /bin/cp -f /tmp/lighttpd.conf.static.pre "$CONF"
        /bin/echo "[$(/bin/date)] static cache: config test FAILED, reverted" >> "$LOG" 2>/dev/null
    else
        /bin/echo "[$(/bin/date)] static cache: headers added" >> "$LOG" 2>/dev/null
    fi
fi

# --- reload lighttpd so the new config is active --------------------------
if /bin/pidof lighttpd >/dev/null 2>&1 && /bin/grep -q 'wsfix appcache begin' "$CONF" 2>/dev/null; then
    /bin/kill -USR1 $(/bin/pidof lighttpd | /usr/bin/awk '{print $1}') 2>/dev/null
    /bin/echo "[$(/bin/date)] appcache: lighttpd reloaded (USR1)" >> "$LOG" 2>/dev/null
fi

# --- start the refresher, one instance per boot ---------------------------
if [ "$START" -eq 1 ]; then
    running=0
    if [ -d /tmp/appcache_refresh.lock ]; then
        pid=$(/bin/cat /tmp/appcache_refresh.lock/pid 2>/dev/null)
        if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
            running=1
        else
            /bin/rm -rf /tmp/appcache_refresh.lock
        fi
    fi
    if [ "$running" -eq 0 ] && /bin/mkdir /tmp/appcache_refresh.lock 2>/dev/null; then
        /bin/sh /configs/wsfix/appcache_refresh.sh >>"$LOG" 2>&1 &
        rp=$!
        /bin/echo "$rp" > /tmp/appcache_refresh.lock/pid
        /bin/echo "[$(/bin/date)] appcache: refresher started (pid $rp)" >> "$LOG" 2>/dev/null
    fi
fi

/bin/echo "[$(/bin/date)] appcache: install done" >> "$LOG" 2>/dev/null
/bin/echo "appcache: install ok"
