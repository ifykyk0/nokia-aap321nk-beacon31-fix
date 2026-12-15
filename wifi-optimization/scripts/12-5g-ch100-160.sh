#!/bin/sh
# Move the 5 GHz radio to ch100 + 160 MHz (the only 160 MHz block India allows)
# so iOS/iPadOS clients stop falling back to 80 MHz.
#
# The radio can drop for ~30 s, so run it detached:
#   start-stop-daemon -S -b -m -p /tmp/5g-ch100.pid -x /bin/sh -- /configs/wsfix/12-5g-ch100-160.sh
#
# Revert to ch36 (Apple clients then go back to 80 MHz):
#   sh /configs/wsfix/12-5g-ch100-160.sh revert
#
# Watchdog: if the radio does not come up as ch100/160 within 35 s, it reverts
# to ch36 by itself.
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

TARGET=100
REVERT=36
LOG=/logs/5g-ch100.log
CONF=/configs/wsfix/5g-ch100.conf
[ -f "$CONF" ] && . "$CONF"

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

width() {
    iw dev ath11 info 2>/dev/null | grep -o 'channel [0-9]* ([0-9]* MHz), width: [0-9]* MHz'
}

{
    echo "[$(date)] start target=$TARGET revert=$REVERT"
    if [ "$1" = "revert" ]; then
        set_ch "$REVERT"
        sleep 25
        echo "[$(date)] reverted: $(width)"
        echo "[$(date)] done"
        exit 0
    fi

    set_ch "$TARGET"
    sleep 35
    LIVE=$(width)
    echo "[$(date)] live: $LIVE"
    case "$LIVE" in
        *"channel $TARGET "*"160 MHz"*)
            echo "[$(date)] OK $TARGET 160"
            echo "[$(date)] done"
            exit 0
            ;;
    esac

    echo "[$(date)] FAILED, reverting to $REVERT"
    set_ch "$REVERT"
    sleep 25
    echo "[$(date)] after revert: $(width)"
    echo "[$(date)] done"
} >>"$LOG" 2>&1
