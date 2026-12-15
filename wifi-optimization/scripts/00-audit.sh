#!/bin/sh
#
# 00-audit.sh - read-only audit for Nokia AAP321NK (OpenWrt 19.07 + qcawifi)
#
# Usage:
#   sh 00-audit.sh            # print to stdout
#   sh 00-audit.sh > audit.txt
#
# This script changes nothing. It masks obvious secrets in UCI output, but
# station lists still contain MAC addresses. Redact before publishing.
#
# Tested VAP names (yours may differ):
#   ath0  2.4 GHz AP    ath1  5 GHz AP
#   ath01 2.4 test VAP  ath15 5 GHz backhaul
#   phy3  5 GHz PHY

set -u

mask_uci() {
  sed -E "s/(key|password|passphrase|psk|sae_password|wpa_psk)='[^']*'/\1='***'/g"
}

section() {
  echo
  echo "##### $1 #####"
}

section "system"
uname -a
cat /etc/openwrt_release 2>/dev/null
echo
free
echo
uptime
echo
grep -E "^(processor|model name)" /proc/cpuinfo 2>/dev/null | head -4

section "interfaces"
iw dev 2>/dev/null
echo
iwinfo 2>/dev/null
echo
ip -br addr 2>/dev/null
echo
ip route show default 2>/dev/null

section "wireless UCI (secrets masked)"
uci show wireless 2>/dev/null | mask_uci

section "ssid-steering UCI"
uci show ssid-steering 2>/dev/null

section "live hostapd configs (secrets masked)"
for f in /var/run/hostapd-*.conf; do
  [ -f "$f" ] || continue
  echo "===== $f ====="
  grep -vE "^(wpa_passphrase|sae_password|wpa_psk|wpa_psk_file)=" "$f"
done

section "5 GHz HE capabilities"
if iw phy phy3 info >/dev/null 2>&1; then
  iw phy phy3 info | sed -n '/HE PHY Capabilities/,/HE RX MCS/p'
  echo
  iw phy phy3 info | grep -iE "beamform|MU-MIMO|OFDMA|TWT|BSS color|HE160|HE80"
else
  echo "phy3 not found; list PHYs with: iw phy"
fi

section "regulatory"
iw reg get 2>/dev/null

section "backhaul peers (ath15)"
wlanconfig ath15 list 2>/dev/null

section "5 GHz clients (ath1)"
wlanconfig ath1 list 2>/dev/null

section "2.4 GHz clients (ath0)"
wlanconfig ath0 list 2>/dev/null

section "bridge / backhaul VLAN"
bridge fdb show 2>/dev/null | grep ath15
brctl showmacs br-lan 2>/dev/null

section "WAN / offload / QoS"
ip link show eth0 2>/dev/null
echo
tc qdisc show 2>/dev/null
echo
tc class show dev eth0 2>/dev/null
echo
lsmod 2>/dev/null | grep -Ei "nss|ecm|nf_flow"
echo
opkg list-installed 2>/dev/null | grep -Ei "sqm|iperf|cake"
echo
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc 2>/dev/null

section "DNS"
cat /tmp/resolv.conf.d/resolv.conf.auto 2>/dev/null

section "idle latency"
ping -c 10 1.1.1.1 2>/dev/null

section "recent wifi/hostapd log lines"
logread 2>/dev/null | grep -iE "hostapd|wifi|dfs|radar" | tail -30

echo
echo "##### done #####"
echo "Redact SSIDs, MACs, serials and public IPs before sharing this output."
