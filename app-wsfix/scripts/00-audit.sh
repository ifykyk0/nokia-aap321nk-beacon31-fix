#!/bin/sh
# Read-only audit for the Nokia WiFi app backend (AAP321NK).
# Makes no changes. Run on the router as root.
#
# Usage:  sh scripts/00-audit.sh
#
# All output may contain MACs / serials / SSIDs. Redact before pasting publicly.

echo "=== system ==="
uname -a 2>/dev/null
uptime 2>/dev/null

echo "=== processes ==="
ps w 2>/dev/null | grep -E '/usr/bin/ddm|websocket' | grep -v grep
echo "-- ddm pid: $(pidof ddm 2>/dev/null)"
echo "-- websocket pid: $(pidof websocket 2>/dev/null)"

echo "=== websocket parent (should be ddm) ==="
WS_PID=$(pidof websocket 2>/dev/null)
if [ -n "$WS_PID" ]; then
    awk '{print "ppid=" $4}' /proc/"$WS_PID"/stat 2>/dev/null
fi

echo "=== listener 8099 ==="
netstat -tln 2>/dev/null | grep 8099

echo "=== credential socket ==="
ls -la /tmp/wsappl 2>/dev/null
cat /proc/net/unix 2>/dev/null | grep wsappl

echo "=== runtime config ==="
ls -la /tmp/ws_cfg.conf /flash/ws_settings.dat 2>/dev/null
cat /tmp/ws_cfg.conf 2>/dev/null

echo "=== ddm SSID table (total_ssids should match your radio count) ==="
ddmcli show config info 2>/dev/null | grep -aE "total_ssids|ssidName"

echo "=== client rows (InterfaTy / OperSt / L2State) ==="
ddmcli get btree dump 2>/dev/null | grep -aiE "InterfaTy|OperSt|L2State" | head -20

echo "=== ddm binary hash ==="
md5sum /usr/bin/ddm /lib/libnal.so 2>/dev/null

echo "=== boot hook present? ==="
uci show firewall 2>/dev/null | grep ws_app_boot
ls -la /configs/wsfix/ws_app_boot.sh /configs/wsfix/ddm.patched 2>/dev/null

echo "=== recent hook / daemon logs ==="
tail -n 8 /logs/ws_app_boot.log 2>/dev/null
tail -n 8 /tmp/websocket.log 2>/dev/null

echo "=== recent ddm errors (cosmetic unless clients are inactive) ==="
grep -a "DDM" /logs/messages_component 2>/dev/null | grep -aE "SSID name is null|unable to get root node|interface type" | tail -5

echo "=== done ==="
