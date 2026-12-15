#!/bin/sh
# check-width.sh - show the real negotiated Wi-Fi width of every client on
# this unit.  The AP's "Band Width" field from apstats is the authoritative
# value; the dashboard's width for mesh clients is only a guess.
#
# Run on any unit (gateway or node):
#   sh /configs/wsfix/check-width.sh
#
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

echo "unit      : $(cat /configs/map_role 2>/dev/null)"
echo "5 GHz     : $(iw dev ath11 info 2>/dev/null | sed -n 's/^[[:space:]]*channel /channel /p')"
echo "5 GHz tx  : $(iwconfig ath11 2>/dev/null | sed -n 's/.*Tx-Power:\([0-9]* dBm\).*/\1/p')"
echo ""

printf '%-20s %-6s %-6s %-18s %-13s %s\n' MAC VAP WIDTH MODE TX/RX RSSI

for v in ath11 ath1 ath0; do
    wlanconfig "$v" list 2>/dev/null | grep '^[0-9a-f][0-9a-f]:' | while read -r line; do
        mac=$(echo "$line" | awk '{print $1}')
        tx=$(echo "$line" | awk '{print $4}')
        rx=$(echo "$line" | awk '{print $5}')
        rssi=$(echo "$line" | awk '{print $6}')
        mode=$(echo "$line" | awk '{for(i=1;i<=NF;i++) if($i ~ /^IEEE80211_MODE_/) {print $i; exit}}')
        bw=$(apstats -s -m "$mac" 2>/dev/null | sed -n 's/.*Band Width[[:space:]]*=[[:space:]]*//p' | head -n 1)
        [ -z "$bw" ] && bw="?"
        printf '%-20s %-6s %-6s %-18s %-13s %s\n' "$mac" "$v" "$bw" "$mode" "$tx/$rx" "$rssi"
    done
done

echo ""
echo "160 = 160 MHz, 80 = 80 MHz, 20 = 20 MHz.  Width is negotiated per client;"
echo "the radio itself is $(iw dev ath11 info 2>/dev/null | sed -n 's/.*width: \([0-9]* MHz\).*/\1/p') wide."
