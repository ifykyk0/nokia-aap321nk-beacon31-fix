#!/bin/sh
# Read-only verification of the Nokia WiFi app backend.
# Prints PASS/FAIL. Changes nothing.
#
# Usage:  sh scripts/verify.sh [expected_ssid_count]
#         default expected SSID count = 8

EXPECT_SSIDS="${1:-8}"
FAIL=0

check() {
    # $1 = label, $2 = ok(0/1), $3 = detail
    if [ "$2" -eq 0 ]; then
        echo "PASS  $1${3:+  ($3)}"
    else
        echo "FAIL  $1${3:+  ($3)}"
        FAIL=1
    fi
}

echo "=== Nokia WiFi app backend verification ==="

# ddm running
pidof ddm >/dev/null 2>&1
check "ddm running" $? "pid=$(pidof ddm 2>/dev/null)"

# websocket running
pidof websocket >/dev/null 2>&1
check "websocket running" $? "pid=$(pidof websocket 2>/dev/null)"

# websocket parent == ddm
DPID=$(pidof ddm 2>/dev/null | awk '{print $1}')
WPID=$(pidof websocket 2>/dev/null | awk '{print $1}')
if [ -n "$DPID" ] && [ -n "$WPID" ]; then
    WPPID=$(awk '{print $4}' /proc/"$WPID"/stat 2>/dev/null)
    [ "$WPPID" = "$DPID" ]
    check "websocket parent is ddm" $? "ppid=$WPPID ddm=$DPID"
else
    check "websocket parent is ddm" 1 "missing pid"
fi

# 8099 listening
netstat -tln 2>/dev/null | grep -q ':8099'
check "8099 listening" $? ""

# App discovery from the gateway's own Wi-Fi VAPs.  The vendor ebtables filter
# drops TCP 80/443/22 to 192.168.1.1 from ath0/ath1; ws_app_boot.sh inserts
# ACCEPT rules above those DROPs.  Mesh clients (nva0/ecd0) are not affected.
if [ -x /usr/sbin/ebtables ]; then
    MISS=""
    for ifc in ath0 ath1; do
        for port in 22 80 443; do
            ACC_LINE=$(/usr/sbin/ebtables -L INPUT 2>/dev/null | \
                grep -n -- "-i $ifc --ip-dst 192.168.1.1 --ip-proto tcp --ip-dport $port -j ACCEPT" | \
                head -1 | cut -d: -f1)
            DRP_LINE=$(/usr/sbin/ebtables -L INPUT 2>/dev/null | \
                grep -n -- "-i $ifc .*--ip-dport $port -j DROP" | \
                head -1 | cut -d: -f1)
            if [ -z "$ACC_LINE" ]; then
                MISS="$MISS $ifc:$port"
            elif [ -n "$DRP_LINE" ] && [ "$ACC_LINE" -gt "$DRP_LINE" ]; then
                MISS="$MISS $ifc:$port(below-drop)"
            fi
        done
    done
    [ -z "$MISS" ]
    check "gateway Wi-Fi app ports allowed" $? "${MISS:-ath0/ath1 22,80,443}"
else
    check "gateway Wi-Fi app ports allowed" 1 "ebtables not found"
fi

# LAN clients on the gateway Wi-Fi VAPs -> mesh node SSH.  The vendor ebtables
# FORWARD isolation (-i ath0 -o ! eth0+ -j DROP) blocks client->node frames;
# ws_app_boot.sh inserts ARP + TCP/22 ACCEPTs above those DROPs for the node
# IPs listed in /configs/wsfix/mesh_node_ssh_ips.
if [ -x /usr/sbin/ebtables ]; then
    if [ -s /configs/wsfix/mesh_node_ssh_ips ]; then
        MISS=""
        ISO_LINE=$(/usr/sbin/ebtables -L FORWARD 2>/dev/null | \
            grep -n -- "-i ath0 -o ! eth0+ -j DROP" | head -1 | cut -d: -f1)
        while read -r ip; do
            [ -n "$ip" ] || continue
            ACC_LINE=$(/usr/sbin/ebtables -L FORWARD 2>/dev/null | \
                grep -n -- "--ip-dst $ip --ip-proto tcp --ip-dport 22 -j ACCEPT" | \
                head -1 | cut -d: -f1)
            if [ -z "$ACC_LINE" ]; then
                MISS="$MISS $ip"
            elif [ -n "$ISO_LINE" ] && [ "$ACC_LINE" -gt "$ISO_LINE" ]; then
                MISS="$MISS $ip(below-drop)"
            fi
        done < /configs/wsfix/mesh_node_ssh_ips
        [ -z "$MISS" ]
        check "mesh node SSH allowed from gateway Wi-Fi" $? "${MISS:-mesh node tcp/22}"
    else
        check "mesh node SSH allowed from gateway Wi-Fi" 1 "no /configs/wsfix/mesh_node_ssh_ips"
    fi
else
    check "mesh node SSH allowed from gateway Wi-Fi" 1 "ebtables not found"
fi

# socket owned by appService (BusyBox ls -l prints numeric ids, so resolve
# the account's uid/gid instead of grepping for the name)
if [ -S /tmp/wsappl ]; then
    OWN=$(ls -ln /tmp/wsappl 2>/dev/null | awk '{print $3":"$4}')
    APP_UID=$(id -u appService 2>/dev/null)
    APP_GID=$(id -g appService 2>/dev/null)
    if [ -n "$APP_UID" ] && [ -n "$APP_GID" ]; then
        [ "$OWN" = "$APP_UID:$APP_GID" ]
    else
        ls -l /tmp/wsappl 2>/dev/null | grep -q appService
    fi
    check "/tmp/wsappl owned by appService" $? "$OWN"
else
    check "/tmp/wsappl exists" 1 "missing"
fi

# patched ddm: 6a52... is the SSID-only patch on the tested build, cb8c...
# adds the Beacon 3.1 model-name patch, and 8d31... is the SSID-only patch on
# build 353a36d8....  All are valid.
HASH=$(md5sum /usr/bin/ddm 2>/dev/null | awk '{print $1}')
case "$HASH" in
    6a522bd39000d8640d0d88da7ed2ecf8|cb8c9de269b5557ada155ad8d1daa3ae|8d31ad2a0a481bd007c77901f571bd17) RC=0 ;;
    *) RC=1 ;;
esac
check "ddm ABI patch applied" "$RC" "$HASH"

# SSID count
TOTAL=$(ddmcli show config info 2>/dev/null | grep -a total_ssids | head -1 | tr -dc '0-9')
[ "$TOTAL" = "$EXPECT_SSIDS" ]
check "total_ssids = $EXPECT_SSIDS" $? "got=${TOTAL:-none}"

# at least one active client (btree column 9 is Active, lowercase true/false)
ACT=$(ddmcli get btree dump 2>/dev/null | awk -F'|' 'NR>3 && $9 ~ /true/ {c++} END {print c+0}')
[ "${ACT:-0}" -gt 0 ]
check "at least one active client" $? "count=$ACT"

echo "=== result: $([ "$FAIL" -eq 0 ] && echo OK || echo 'ISSUES FOUND') ==="
exit "$FAIL"
