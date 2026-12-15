#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
echo "== $(cat /configs/map_role) =="
echo "peer: $(iw dev ath16 link 2>/dev/null | head -n 1)"
echo "signal: $(iw dev ath16 link 2>/dev/null | grep -o 'signal: .*')"
echo "rate: $(iw dev ath16 link 2>/dev/null | grep -o 'bitrate: .*')"
echo "load: $(cat /proc/loadavg)"
