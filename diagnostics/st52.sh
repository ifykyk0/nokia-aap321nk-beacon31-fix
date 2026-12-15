#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
echo "== $(cat /configs/map_role) =="
for v in ath11 ath1; do echo "$v: $(iw dev $v info 2>/dev/null | grep -o 'channel [0-9]* ([0-9]* MHz), width: [0-9]* MHz')"; done
echo "txp: $(iwconfig ath11 2>/dev/null | grep -o 'Tx-Power:[0-9]* dBm')"
echo "backhaul: $(iw dev ath16 link 2>/dev/null | grep -o 'signal: .*')"
echo "cfgcli5: $(cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.5.Channel 2>/dev/null | sed -e s/.*=//)"
