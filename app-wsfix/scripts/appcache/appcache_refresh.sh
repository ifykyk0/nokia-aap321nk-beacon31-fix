#!/bin/sh
# wsfix appcache refresher.
#
# Regenerates the two discovery responses that the Nokia WiFi app requests
# while opening its first screen.  mod_magnet (/configs/wsfix/appcache.lua)
# serves them from /webs/appcache in milliseconds, so the app no longer waits
# 5-9 s and times out with "Can't find your Nokia WiFi device".
#
# Refresh probes carry X-WS-Refresh: 1, which makes appcache.lua return 0 and
# lets the request reach the real CGI.  Answers are validated before they
# replace the cache, so a transient error can never poison it.
#
# Cadence (kept gentle on the router):
#   - ?chk            every 30 s
#   - devmap CGI      every 10th cycle (~5 min; it is mostly static)
#   - persist         every 30th cycle (~15 min) and only if content changed
#   - recovery        while a cache file is missing/invalid, retry every 10 s
#
# Usage:
#   appcache_refresh.sh               # daemon
#   appcache_refresh.sh --once        # refresh both once, then exit
#   appcache_refresh.sh --chk-once    # refresh only /login_app.cgi?chk
#   appcache_refresh.sh --devmap-once # refresh only the devmap CGI
#   appcache_refresh.sh --persist-only# copy live cache to /configs if changed

APPROOT=/webs/appcache
PERSIST=/configs/wsfix/appcache
LOG=/logs/ws_app_boot.log

/bin/mkdir -p "$APPROOT" "$PERSIST" 2>/dev/null
/bin/chmod 755 "$APPROOT" 2>/dev/null

valid_chk() {
    [ -s "$1" ] && /bin/grep -q '"result":0' "$1" 2>/dev/null
}

valid_devmap() {
    [ -s "$1" ] && /bin/grep -q 'devapp_cap_info' "$1" 2>/dev/null
}

cache_ok() {
    valid_chk "$APPROOT/login_chk.html" &&
    valid_devmap "$APPROOT/devmap.html"
}

fetch_chk() {
    /usr/bin/curl -s --max-time 30 -H 'X-WS-Refresh: 1' \
        'http://127.0.0.1/login_app.cgi?chk' -o "$APPROOT/.login_chk.tmp" 2>/dev/null
    if valid_chk "$APPROOT/.login_chk.tmp"; then
        # Map AAP321NK -> Beacon 3.1 so the Nokia WiFi mobile app shows the
        # Beacon 3.1 hardware icon instead of the generic fallback icon.
        /bin/sed -i 's/"gwmodel":"AAP321NK"/"gwmodel":"Beacon 3.1"/g' "$APPROOT/.login_chk.tmp" 2>/dev/null
        /bin/mv -f "$APPROOT/.login_chk.tmp" "$APPROOT/login_chk.html"
        /bin/chmod 644 "$APPROOT/login_chk.html" 2>/dev/null
    else
        /bin/rm -f "$APPROOT/.login_chk.tmp" 2>/dev/null
    fi
}

fetch_devmap() {
    /usr/bin/curl -s --max-time 30 -H 'X-WS-Refresh: 1' \
        'http://127.0.0.1/get_devmap_cap_status_app.cgi' -o "$APPROOT/.devmap.tmp" 2>/dev/null
    if valid_devmap "$APPROOT/.devmap.tmp"; then
        /bin/mv -f "$APPROOT/.devmap.tmp" "$APPROOT/devmap.html"
        /bin/chmod 644 "$APPROOT/devmap.html" 2>/dev/null
    else
        /bin/rm -f "$APPROOT/.devmap.tmp" 2>/dev/null
    fi
}

# Copy to /configs only when the content actually changed.  Write through a
# temporary file so a power loss cannot leave a truncated cache behind.
persist() {
    changed=0
    for f in login_chk.html devmap.html; do
        live="$APPROOT/$f"
        keep="$PERSIST/$f"
        [ -s "$live" ] || continue
        case "$f" in
            login_chk.html) valid_chk "$live" || continue ;;
            devmap.html)    valid_devmap "$live" || continue ;;
        esac
        set -- $(/usr/bin/md5sum "$live" 2>/dev/null)
        a="$1"
        set -- $(/usr/bin/md5sum "$keep" 2>/dev/null)
        b="$1"
        if [ -n "$a" ] && [ "$a" != "$b" ]; then
            /bin/cp -f "$live" "$PERSIST/.$f.tmp" 2>/dev/null &&
                /bin/mv -f "$PERSIST/.$f.tmp" "$keep" 2>/dev/null &&
                /bin/chmod 644 "$keep" 2>/dev/null
            changed=1
        fi
    done
    [ "$changed" -eq 1 ]
}

case "$1" in
    --chk-once)
        fetch_chk
        exit 0
        ;;
    --devmap-once)
        fetch_devmap
        exit 0
        ;;
    --persist-only)
        persist
        exit 0
        ;;
    --once)
        fetch_chk
        fetch_devmap
        persist
        exit 0
        ;;
esac

# Best effort at startup; if lighttpd is not up yet the loop recovers below.
fetch_chk
fetch_devmap
cycle=1

while :; do
    if ! cache_ok; then
        # Recover quickly while the cache is incomplete, and do not advance
        # the steady-state cycle counter.
        fetch_chk
        valid_devmap "$APPROOT/devmap.html" || fetch_devmap
        /bin/sleep 10
        continue
    fi

    /bin/sleep 30
    fetch_chk

    if [ $((cycle % 10)) -eq 0 ]; then
        fetch_devmap
    fi

    if [ $((cycle % 30)) -eq 0 ]; then
        if persist; then
            /bin/echo "[$(/bin/date)] appcache: persisted (cycle $cycle)" >> "$LOG" 2>/dev/null
        fi
    fi

    cycle=$((cycle + 1))
done
