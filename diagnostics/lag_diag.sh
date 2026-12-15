#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
echo "== $(cat /configs/map_role 2>/dev/null) =="
echo "-- first hop (ISP router 192.0.0.1)"
ping -c 20 -W 2 192.0.0.1 2>&1 | tail -2
echo "-- internet"
ping -c 20 -W 2 8.8.8.8 2>&1 | tail -2
echo "-- path"
(command -v traceroute >/dev/null && traceroute -n -q 1 -w 2 -m 6 8.8.8.8) 2>&1 | head -10
echo "-- dns via dnsmasq (3x)"
for i in 1 2 3; do
  s=$(date +%s%N)
  nslookup www.flipkart.com 127.0.0.1 >/dev/null 2>&1
  e=$(date +%s%N)
  echo "  $(( (e-s)/1000000 )) ms"
done
echo "-- dns direct 8.8.8.8"
s=$(date +%s%N); nslookup www.flipkart.com 8.8.8.8 >/dev/null 2>&1; e=$(date +%s%N); echo "  $(( (e-s)/1000000 )) ms"
echo "-- conntrack"
wc -l < /proc/net/nf_conntrack 2>/dev/null
echo "-- wan errors"
grep -E 'eth0' /proc/net/dev
echo "-- 5g survey"
iw dev ath11 survey 2>/dev/null | head -12
echo "-- wifi retries"
wlanconfig ath11 list 2>/dev/null | awk '/^[0-9a-f]{2}:/{m="?";for(i=1;i<=NF;i++)if($i~/^IEEE80211_MODE_/)m=$i;print $1,$4,$5,$6,m}' | head -12
