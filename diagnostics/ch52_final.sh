#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
LOG=/logs/ch52-final.log
B=InternetGatewayDevice.LANDevice.1.WLANConfiguration

set_ch() {
    ch="$1"
    i=5
    while [ "$i" -le 10 ]; do
        cfgcli -s $B.$i.Channel "$ch" >/dev/null 2>&1
        i=$((i + 1))
    done
    uci set wireless.wifi1.channel="$ch"
    uci set wireless.wifi1.htmode='HT160'
    uci commit wireless
}

info() {
    iw dev ath11 info 2>/dev/null | grep -o 'channel [0-9]* ([0-9]* MHz), width: [0-9]* MHz'
}

{
    echo "[$(date)] start -> 52 (160 MHz)"
    set_ch 52
    ok=0
    n=0
    while [ $n -lt 24 ]; do
        sleep 5
        LIVE=$(info)
        echo "[$(date)] t=$((n*5))s live: $LIVE"
        case "$LIVE" in
            *"channel 52 "*"160 MHz"*) ok=1; break ;;
        esac
        n=$((n + 1))
    done
    if [ "$ok" = 1 ]; then
        echo "[$(date)] OK ch52 160"
    else
        echo "[$(date)] ch52 did not come up, fallback 36"
        set_ch 36
        sleep 30
        echo "[$(date)] fallback live: $(info)"
    fi
    echo "[$(date)] done"
} >>"$LOG" 2>&1
