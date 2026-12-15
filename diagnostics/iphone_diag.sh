#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
echo "== $(cat /configs/map_role 2>/dev/null) =="
for v in ath11 ath1; do
  echo "-- $v"
  wlanconfig $v list 2>/dev/null | awk '/^[0-9a-f]{2}:/{m="?";for(i=1;i<=NF;i++)if($i~/^IEEE80211_MODE_/)m=$i;print "  "$1,"tx="$4,"rx="$5,"rssi="$6,m}'
done
echo "-- backhaul"
iw dev ath16 link 2>/dev/null | grep -E 'Connected|signal|bitrate'
echo "-- roam hits for iphone/this hour"
grep -E '<CLIENT_MAC_PREFIX>' /logs/roam_steer.log 2>/dev/null | tail -5
echo "-- channel"
iw dev ath11 info 2>/dev/null | grep channel
