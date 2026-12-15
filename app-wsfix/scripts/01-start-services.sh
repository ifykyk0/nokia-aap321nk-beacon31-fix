#!/bin/sh
# Start the Nokia WiFi app backend at runtime (lost on reboot).
# For persistence use install-hook.sh instead.
#
# Usage:  sh scripts/01-start-services.sh
#
# Note: run as root, but ddm drops to appService and spawns websocket there.
#       Do NOT start /usr/bin/websocket directly as root.

LOG=/logs/ws_app_boot.log

# Clean stale state left by a killed daemon.
kill $(pidof websocket) 2>/dev/null
kill $(pidof ddm) 2>/dev/null
rm -f /tmp/wsappl /tmp/websocket.log /tmp/ws_appl.log

# Runtime files the daemon expects.
cp /usr/bin/ws_cfg.conf /tmp/ws_cfg.conf 2>/dev/null
mkdir -p /flash
cp /usr/bin/ws_settings.dat /flash/ws_settings.dat 2>/dev/null
chown appService:appService /tmp/ws_cfg.conf /flash/ws_settings.dat 2>/dev/null

# Start ddm; it supervises websocket on 8099.
start-stop-daemon -S -b -x /usr/bin/ddm
echo "[$(date)] manual: ddm started rc=$?" >> "$LOG" 2>/dev/null

sleep 5
echo "=== processes ==="
ps w | grep -E '/usr/bin/ddm|websocket' | grep -v grep
echo "=== listener ==="
netstat -tln | grep 8099
