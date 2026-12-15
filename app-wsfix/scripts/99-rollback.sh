#!/bin/sh
# Roll back everything this repo installed.  Run on the router as root.
#
# Usage:  sh scripts/99-rollback.sh

echo "=== stop the boot watchdog ==="
if [ -f /tmp/ws_app_wd.lock/pid ]; then
    kill "$(cat /tmp/ws_app_wd.lock/pid)" 2>/dev/null
fi
for p in $(ps w 2>/dev/null | grep -a '/configs/wsfix/ws_app_boot.sh' | grep -v grep | awk '{print $1}'); do
    kill "$p" 2>/dev/null
done
rm -rf /tmp/ws_app_wd.lock

echo "=== stop appcache refresher ==="
if [ -f /tmp/appcache_refresh.lock/pid ]; then
    kill "$(cat /tmp/appcache_refresh.lock/pid)" 2>/dev/null
fi
rm -rf /tmp/appcache_refresh.lock /tmp/appcache

echo "=== restore stock CGI entry points ==="
for name in login_app.cgi get_devmap_cap_status_app.cgi; do
    if [ -f "/configs/wsfix/real/$name" ]; then
        cp -f "/configs/wsfix/real/$name" "/webs/$name"
        chmod 755 "/webs/$name"
        echo "restored /webs/$name"
    fi
done

echo "=== remove the mod_magnet fast path ==="
CONF=/webs/config/lighttpd.conf
if grep -q 'wsfix appcache begin' "$CONF" 2>/dev/null; then
    sed -i '/# wsfix appcache begin/,/# wsfix appcache end/d' "$CONF"
    rm -rf /webs/appcache
    if /webs/config/lighttpd -tt -f "$CONF" -m /webs/config/lib >/dev/null 2>&1; then
        kill -USR1 "$(pidof lighttpd | awk '{print $1}')" 2>/dev/null
        echo "lighttpd config restored and reloaded"
    else
        echo "WARNING: lighttpd config test failed; restore manually from"
        echo "         /configs/wsfix/lighttpd.conf.orig"
    fi
else
    echo "no wsfix appcache block found"
fi

echo "=== remove the local dashboard ==="
rm -rf /webs/wsfix
rm -f /webs/wsfix_api.cgi
echo "removed /webs/wsfix and /webs/wsfix_api.cgi"

echo "=== stop daemons ==="
kill $(pidof websocket) 2>/dev/null
kill $(pidof ddm) 2>/dev/null
rm -f /tmp/wsappl

echo "=== restore original ddm (undo ABI patch) ==="
if [ -f /configs/wsfix/ddm.orig ]; then
    cp /configs/wsfix/ddm.orig /usr/bin/ddm
    chmod 755 /usr/bin/ddm
    md5sum /usr/bin/ddm    # expect the stock hash recorded in ddm.orig
else
    echo "no /configs/wsfix/ddm.orig; leaving /usr/bin/ddm as is"
fi

echo "=== remove firewall include ==="
if uci get firewall.ws_app_boot >/dev/null 2>&1; then
    uci delete firewall.ws_app_boot
    uci commit firewall
    echo "removed firewall include ws_app_boot"
else
    echo "no firewall include found"
fi

echo "=== remove persistent files ==="
rm -rf /configs/wsfix

echo "=== reload firewall ==="
fw3 reload 2>/dev/null || /etc/init.d/firewall reload 2>/dev/null || true

echo "=== done ==="
echo "The original ddm is back and the discovery cache is gone; the app will"
echo "lose Connected/mesh data and the first open may be slow again.  This is"
echo "expected."
