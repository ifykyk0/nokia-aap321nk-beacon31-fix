#!/bin/sh
#
# 05-verify.sh - read-only verification of the optimization
#
# Usage:
#   sh 05-verify.sh
#
# Changes nothing. Prints the state you want to confirm after applying:
#   - 2.4 GHz channel and width
#   - 5 GHz channel, width and DFS state
#   - band steering process and config
#   - test SSID disabled state
#   - backhaul topology and PHY rates
#   - client bands and RSSI
#   - WAN / offload / QoS

set -u

ok()   { echo "  [ok]   $1"; }
warn() { echo "  [warn] $1"; }
info() { echo "  [info] $1"; }

echo "=== radios ==="
for v in ath0 ath1; do
  if iw dev "$v" info >/dev/null 2>&1; then
    echo "--- $v ---"
    iw dev "$v" info | sed -n '1,12p'
  else
    warn "$v not present"
  fi
done

echo
echo "=== band steering ==="
if ps w 2>/dev/null | grep -qi ssidsteer; then
  ok "ssidsteering process running"
else
  warn "ssidsteering process not found"
fi
if uci -q get ssid-steering.global.enable >/dev/null 2>&1; then
  info "enable       = $(uci -q get ssid-steering.global.enable)"
  info "private_vaps = $(uci -q get ssid-steering.global.private_vaps)"
  info "public_vaps  = $(uci -q get ssid-steering.global.public_vaps)"
else
  warn "ssid-steering config not present"
fi

echo
echo "=== SSIDs (disabled flags) ==="
uci show wireless 2>/dev/null | grep -E "\.(ssid|disabled|device|mode)=" | sed -E "s/(ssid)='[^']*'/\1='<redacted>'/"

echo
echo "=== backhaul peers (ath15) ==="
wlanconfig ath15 list 2>/dev/null || warn "wlanconfig ath15 list failed"

echo
echo "=== 5 GHz clients (ath1) ==="
wlanconfig ath1 list 2>/dev/null || warn "wlanconfig ath1 list failed"

echo
echo "=== 2.4 GHz clients (ath0) ==="
wlanconfig ath0 list 2>/dev/null || warn "wlanconfig ath0 list failed"

echo
echo "=== WAN / offload / QoS ==="
ip link show eth0 2>/dev/null | head -2
tc qdisc show 2>/dev/null
lsmod 2>/dev/null | grep -Ei "nss|ecm|nf_flow" || info "no NSS/ECM/flow modules listed"

echo
echo "=== log sanity ==="
logread 2>/dev/null | grep -iE "hostapd|wifi.*(fail|error)|dfs|radar" | tail -15

echo
echo "=== what to look for ==="
cat <<'EOF'
  - 2.4 GHz on your chosen channel (11 in this guide), 20 MHz
  - 5 GHz on ch52, 160 MHz, if you kept the DFS plan
  - ssidsteering running
  - test SSID disabled on every node you can reach
  - backhaul peers at 11AXA_HE160, RSSI better than about -75 dBm
  - dual-band clients on 5 GHz
  - no SQM unless you deliberately added it
EOF
echo
echo "Verify from the client too:"
echo "  Windows: netsh wlan show interfaces"
echo "  Linux:   iw dev wlan0 link"
