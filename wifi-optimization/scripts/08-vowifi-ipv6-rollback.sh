#!/bin/sh
#
# 08-vowifi-ipv6-rollback.sh - remove the VoWiFi IPv6-passthrough setup
#
# Usage (on the gateway, as root):
#   sh 08-vowifi-ipv6-rollback.sh
#
# Removes:
#   - the procd watchdog service and its rc.d links
#   - the /etc/firewall.user hook
#   - the prefix ACCEPT rule
#   - the DNS DNAT rules
#   - the ePDG AAAA override (dnsmasq conf-dir file)
#   - proxy-NDP entries and /128 return routes
#   - the installed scripts and sysctl block
#
# Restores the original radvd behavior: no prefix, no default route.
# Reboot afterwards to confirm the old state.

set -eu

[ "$(id -u)" = "0" ] || { echo "Run as root on the router." >&2; exit 1; }

[ -f /etc/vowifi-ipv6.conf ] && . /etc/vowifi-ipv6.conf
WAN_DEV="${WAN_DEV:-eth0}"
LAN_DEV="${LAN_DEV:-br-lan}"

echo "Stopping watchdog ..."
/etc/init.d/vowifi-ipv6 stop 2>/dev/null || true
/etc/init.d/vowifi-ipv6 disable 2>/dev/null || true
for p in $(pgrep -f '/etc/vowifi-ipv6.sh' 2>/dev/null); do
  kill "$p" 2>/dev/null || true
done

echo "Removing firewall.user hook ..."
if [ -f /etc/firewall.user ]; then
  sed -i '/^# VoWiFi IPv6 passthrough (dynamic prefix; idempotent)$/d' /etc/firewall.user 2>/dev/null || true
  sed -i '/vowifi-ipv6-rules\.sh/d' /etc/firewall.user 2>/dev/null || true
fi

PREFIX=$(ip -6 route show dev "$WAN_DEV" proto kernel 2>/dev/null \
  | awk '$1 ~ /^[23][0-9a-fA-F]*:/ && $1 ~ /\/64$/ {print $1; exit}')

if [ -n "$PREFIX" ]; then
  echo "Removing prefix ACCEPT rule for $PREFIX ..."
  ip6tables -D FORWARD_IPV6_PREFIX -i "$LAN_DEV" -s "$PREFIX" -j ACCEPT 2>/dev/null || true
fi

LAN_IP=$(ip -4 addr show dev "$LAN_DEV" 2>/dev/null \
  | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)

if [ -n "$LAN_IP" ]; then
  echo "Removing DNS DNAT rules ..."
  for proto in tcp udp; do
    iptables -t nat -D PREROUTING -i "$LAN_DEV" ! -d "$LAN_IP/32" \
      -p "$proto" --dport 53 -j DNAT --to-destination "$LAN_IP" 2>/dev/null || true
  done
fi

echo "Removing proxy NDP entries and /128 routes ..."
ip -6 neigh show proxy dev "$WAN_DEV" 2>/dev/null | while read -r addr rest; do
  case "$addr" in
    fe80:*|fd*|fc*) continue ;;
  esac
  ip -6 neigh del proxy "$addr" dev "$WAN_DEV" 2>/dev/null || true
  ip -6 route del "$addr/128" dev "$LAN_DEV" 2>/dev/null || true
done

echo "Restoring original radvd behavior ..."
cat > /etc/radvd.conf <<EOF
interface $LAN_DEV
{
    AdvSendAdvert on;
    AdvManagedFlag off;
    AdvOtherConfigFlag off;
    AdvDefaultPreference low;
    AdvDefaultLifetime 0;
    MinRtrAdvInterval 200;
    MaxRtrAdvInterval 600;
};
EOF
if pidof ndk_radvd >/dev/null 2>&1; then
  kill -HUP $(pidof ndk_radvd) 2>/dev/null || true
fi

echo "Removing sysctl block ..."
if [ -f /etc/sysctl.conf ] && grep -q '^# VoWiFi IPv6 passthrough$' /etc/sysctl.conf 2>/dev/null; then
  sed -i '/^# VoWiFi IPv6 passthrough$/d' /etc/sysctl.conf
  sed -i '/^net\.ipv6\.conf\.all\.forwarding=1$/d' /etc/sysctl.conf
  sed -i '/^net\.ipv6\.conf\.default\.forwarding=1$/d' /etc/sysctl.conf
  sed -i '/^net\.ipv6\.conf\.eth0\.forwarding=1$/d' /etc/sysctl.conf
  sed -i '/^net\.ipv6\.conf\.all\.proxy_ndp=1$/d' /etc/sysctl.conf
  sed -i '/^net\.ipv6\.conf\.eth0\.proxy_ndp=1$/d' /etc/sysctl.conf
fi

sysctl -w net.ipv6.conf."$WAN_DEV".forwarding=0 >/dev/null 2>&1 || true
sysctl -w net.ipv6.conf."$WAN_DEV".proxy_ndp=0 >/dev/null 2>&1 || true
sysctl -w net.ipv6.conf.all.proxy_ndp=0 >/dev/null 2>&1 || true

echo "Restoring resolver files ..."
if [ -d /etc/vowifi-ipv6.dns.bak ]; then
  for f in /etc/vowifi-ipv6.dns.bak/*; do
    [ -f "$f" ] || continue
    case "$(basename "$f")" in
      dns_resolv_ipv4.conf|dns_resolv_ipv4_hsi.conf|dns_resolv_ipv4_iptv.conf|resolv.conf)
        cp -f "$f" "/etc/$(basename "$f")" 2>/dev/null || true ;;
      securedns_resolv_ipv4.conf)
        cp -f "$f" /etc/configs/securedns_resolv_ipv4.conf 2>/dev/null || true ;;
      resolv_global_v4_proxy.conf)
        cp -f "$f" /configs/etc/resolv_global_v4_proxy.conf 2>/dev/null || true ;;
    esac
  done
  /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
  rm -rf /etc/vowifi-ipv6.dns.bak
fi

echo "Removing ePDG AAAA override ..."
EPDG_REMOVED=0
if [ -f /tmp/dnsmasq.ndk.d/zz-vowifi-epdg.conf ]; then
  rm -f /tmp/dnsmasq.ndk.d/zz-vowifi-epdg.conf
  EPDG_REMOVED=1
fi
if [ -f /etc/dnsmasq.ndk.conf ] && grep -q '^# BEGIN vowifi-epdg$' /etc/dnsmasq.ndk.conf 2>/dev/null; then
  sed -i '/^# BEGIN vowifi-epdg$/,/^# END vowifi-epdg$/d' /etc/dnsmasq.ndk.conf 2>/dev/null || true
  EPDG_REMOVED=1
fi
if [ "$EPDG_REMOVED" -eq 1 ]; then
  /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
fi

echo "Removing installed files ..."
rm -f /etc/vowifi-ipv6-rules.sh
rm -f /etc/vowifi-ipv6.sh
rm -f /etc/init.d/vowifi-ipv6
rm -f /etc/vowifi-ipv6.conf
rm -f /etc/rc.d/K*vowifi-ipv6 /etc/rc.d/S*vowifi-ipv6
rm -f /tmp/vowifi-ipv6.log

echo "Removing persistent boot hook and payload ..."
# Remove the UCI ePDG override (persistent in /etc/config/dhcp).
if command -v uci >/dev/null 2>&1; then
  UCI_CHANGED=0
  for val in $(uci -q get dhcp.ndk.address 2>/dev/null); do
    case "$val" in
      /epdg.epc.mnc070.mcc405.*|/epdg.epc.mnc840.mcc405.*|\
      /epdg.epc.mnc855.mcc405.*|/epdg.epc.mnc856.mcc405.*|\
      /epdg.epc.mnc861.mcc405.*|/epdg.epc.mnc870.mcc405.*|\
      /epdg.epc.mnc011.mcc404.*|/epdg.epc.mnc013.mcc404.*|\
      /epdg.epc.mnc015.mcc404.*|/epdg.epc.mnc020.mcc404.*|\
      /epdg.epc.mnc027.mcc404.*|/epdg.epc.mnc030.mcc404.*|\
      /epdg.epc.mnc043.mcc404.*|/epdg.epc.mnc046.mcc404.*|\
      /epdg.epc.mnc060.mcc404.*|/epdg.epc.mnc084.mcc404.*|\
      /epdg.epc.mnc086.mcc404.*|/epdg.epc.mnc088.mcc404.*|\
      /epdg.epc.mnc066.mcc405.*|/epdg.epc.mnc067.mcc405.*|\
      /epdg.epc.mnc751.mcc405.*|/epdg.epc.mnc752.mcc405.*|\
      /epdg.epc.mnc753.mcc405.*|/epdg.epc.mnc755.mcc405.*|\
      /epdg.epc.mnc756.mcc405.*|/epdg.epc.mnc799.mcc405.*)
        uci del_list dhcp.ndk.address="$val" 2>/dev/null && UCI_CHANGED=1 ;;
    esac
  done
  if [ "$UCI_CHANGED" -eq 1 ]; then
    uci commit dhcp 2>/dev/null || true
    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
  fi
fi

# Restore/remove the pre_app_boot.sh hook, never a vendor/user hook.
if [ -f /configs/pre_app_boot.sh.pre-vowifi ]; then
  mv -f /configs/pre_app_boot.sh.pre-vowifi /configs/pre_app_boot.sh
elif [ -f /configs/pre_app_boot.sh ] && \
     grep -q 'VoWiFi IPv6 passthrough' /configs/pre_app_boot.sh 2>/dev/null; then
  rm -f /configs/pre_app_boot.sh
fi
# Legacy mount_post_script.sh hook, only if it is ours.
if [ -f /configs/mount_post_script.sh ] && \
   grep -q 'VoWiFi IPv6 passthrough' /configs/mount_post_script.sh 2>/dev/null; then
  rm -f /configs/mount_post_script.sh
fi
rm -rf /configs/vowifi
rm -f /tmp/vowifi-persist.log

echo
echo "Rolled back. Reboot recommended."
echo "Note: LAN clients will lose global IPv6 until radvd/forwarding is configured again."
