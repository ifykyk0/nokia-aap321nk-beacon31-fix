#!/bin/sh
# Install the persistent boot hook for the Nokia WiFi app backend.
# Run on the router as root.  Idempotent.
#
# Usage:
#   1. Put the patched binary here first:
#        /configs/wsfix/ddm.patched
#        /configs/wsfix/ddm.orig      (optional, for rollback)
#   2. sh scripts/install-hook.sh
#
# This copies the hook and the first-open cache files to /configs/wsfix and
# adds a firewall include.  The hook itself re-applies everything at boot.

set -e

SRC_DIR=$(cd "$(dirname "$0")" && pwd)
DST_DIR=/configs/wsfix
HOOK="$DST_DIR/ws_app_boot.sh"

mkdir -p "$DST_DIR/appcache" "$DST_DIR/real"

# Back up an existing hook before replacing it.
if [ -f "$HOOK" ]; then
    cp "$HOOK" "$HOOK.bak-$(date +%Y%m%d-%H%M%S)"
fi

# Boot hook + first-open fast path (mod_magnet + refresher).
cp "$SRC_DIR/ws_app_boot.sh" "$HOOK"
cp "$SRC_DIR/appcache/appcache.lua"           "$DST_DIR/appcache.lua"
cp "$SRC_DIR/appcache/appcache_refresh.sh"    "$DST_DIR/appcache_refresh.sh"
cp "$SRC_DIR/appcache/install_appcache.sh"    "$DST_DIR/install_appcache.sh"
chmod 755 "$HOOK" "$DST_DIR/appcache_refresh.sh" "$DST_DIR/install_appcache.sh"
chmod 644 "$DST_DIR/appcache.lua"

# Local dashboard (persistent source; installer copies it into /webs at boot).
mkdir -p "$DST_DIR/www"
cp "$SRC_DIR/dashboard/api.cgi"            "$DST_DIR/www/api.cgi"
cp "$SRC_DIR/dashboard/index.html"         "$DST_DIR/www/index.html"
cp "$SRC_DIR/dashboard/install_dashboard.sh" "$DST_DIR/install_dashboard.sh"
cp "$SRC_DIR/dashboard/node_temp_poll.sh"  "$DST_DIR/node_temp_poll.sh"
cp "$SRC_DIR/dashboard/dashboard_auth.sh"  "$DST_DIR/dashboard_auth.sh"
chmod 755 "$DST_DIR/install_dashboard.sh" "$DST_DIR/www/api.cgi" "$DST_DIR/node_temp_poll.sh" "$DST_DIR/dashboard_auth.sh"
chmod 644 "$DST_DIR/www/index.html"

# Preserve the stock CGI entry points once, before mod_magnet starts
# intercepting them.  These copies are only used for rollback/verification;
# the stock binaries stay at their real paths so behaviour does not change.
for name in login_app.cgi get_devmap_cap_status_app.cgi; do
    if [ ! -f "$DST_DIR/real/$name" ] && [ -f "/webs/$name" ]; then
        cp -f "/webs/$name" "$DST_DIR/real/$name"
        chmod 755 "$DST_DIR/real/$name"
    fi
done

# Add/update a named firewall include (idempotent).
uci set firewall.ws_app_boot='include'
uci set firewall.ws_app_boot.type='script'
uci set firewall.ws_app_boot.path="$HOOK"
uci set firewall.ws_app_boot.family='any'
uci set firewall.ws_app_boot.reload='1'
uci commit firewall
echo "firewall include: ws_app_boot -> $HOOK"

# Run it now (fw3 sources script includes).  The hook installs the cache,
# patches /webs/config/lighttpd.conf and starts the refresher.
fw3 reload 2>/dev/null || /etc/init.d/firewall reload 2>/dev/null || true

echo "--- hook log ---"
sleep 5
tail -n 10 /logs/ws_app_boot.log 2>/dev/null || true

echo "--- verify ---"
# ddm/websocket can take a few seconds to come up after the firewall reload;
# wait for the listener so a manual install does not print misleading FAILs.
i=0
while [ "$i" -lt 30 ]; do
    if pidof ddm >/dev/null 2>&1 && pidof websocket >/dev/null 2>&1 \
       && netstat -tln 2>/dev/null | grep -q ':8099'; then
        break
    fi
    sleep 1
    i=$((i + 1))
done
sh "$SRC_DIR/verify.sh" || true
