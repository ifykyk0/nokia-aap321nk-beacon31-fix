#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
echo "== $(cat /configs/map_role) =="
for v in ath11 ath1 ath0
do
  w=$(wlanconfig $v list 2>/dev/null | grep "^[0-9a-f][0-9a-f]:")
  if [ -n "$w" ]; then
    echo "-- $v"
    echo "$w" | awk "{m=\"?\";for(i=1;i<=NF;i++)if(\$i~/^IEEE80211_MODE_/)m=\$i; print \"  \"\$1, \"tx=\"\$4, \"rx=\"\$5, \"rssi=\"\$6, m}"
  fi
done
