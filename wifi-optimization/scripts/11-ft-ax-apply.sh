#!/bin/sh
#
# 11-ft-ax-apply.sh - 802.11r/11v/11k + Wi-Fi 6 + mixed default-VAP security
#
# Run on the gateway or on a mesh node. Idempotent.
#
# Usage:
#   sh 11-ft-ax-apply.sh [--yes] [--no-reload]
#
#   --yes        do not prompt
#   --no-reload  write config only, do not touch the radios
#
# What it does:
#   1. Wi-Fi 6 (802.11ax) through the vendor DM DB, because UCI hwmode is
#      regenerated from it at boot:
#        WLAN1..4   Standard = b,g,n,ax
#        WLAN5..10  Standard = a,n,ac,ax
#   2. FT/11v/11k on the client VAPs only (ath0, ath1, ath11):
#        ieee80211r, mobility_domain, ft_over_ds, ft_psk_generate_local,
#        bss_transition, wnm_sleep_mode, rrm, nasid=<VAP MAC uppercase>
#      The backhaul VAPs (ath14/ath15) are left alone.
#   3. Default SSID (ath11) as WPA2/WPA3 mixed:
#        WLAN6.BeaconType = 11iandWPA3
#        ath11 encryption = psk2+ccmp, sae = 1
#   4. Empty deny MAC filter on the client VAPs -> 0/allow
#   5. 2.4 GHz channel 11 (only if NAS_RADIO_CHANNEL=1, default on)
#
# WARNING: `wifi reload` drops all radios. The 5 GHz backhaul stays down for
# 60-120 seconds and every mesh node disappears from the LAN for minutes.
# Run this with physical access, or reboot instead of reloading.
#
# Backups: /configs/wssh/backup-wireless-<timestamp> and
#          /configs/wssh/backup-dmdb-<timestamp> (never publish them).

set -eu

ASSUME_YES=0
DO_RELOAD=1
while [ $# -gt 0 ]; do
  case "$1" in
    --yes)       ASSUME_YES=1 ;;
    --no-reload) DO_RELOAD=0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

if ! command -v uci >/dev/null 2>&1; then
  echo "ERROR: uci not found. Run this on the router." >&2
  exit 1
fi

MD="${FT_MOBILITY_DOMAIN:-a1b2}"
CH24=11
BACKUP=/configs/wssh/backup-$(date +%Y%m%d-%H%M%S)

echo "Mobility domain: $MD"
echo "Backup prefix:   $BACKUP"
echo
echo "Target:"
echo "  ath0/ath1/ath11  FT-PSK (+FT-SAE on ath11), 11v, 11k"
echo "  ath11            WPA2/WPA3 mixed, 802.11w optional"
echo "  both radios      802.11ax via cfgcli Standard"
echo "  2.4 GHz          channel $CH24"
echo

if [ "$ASSUME_YES" -ne 1 ]; then
  printf "Apply now? [y/N] "
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) echo "Aborted."; exit 0 ;;
  esac
fi

mkdir -p /configs/wssh
cp /etc/config/wireless "$BACKUP-wireless"
[ -f /configs/dmdb_encryption.cfg ] && cp /configs/dmdb_encryption.cfg "$BACKUP-dmdb"
echo "backup written: $BACKUP-*"

# --- 1. Wi-Fi 6 through the DM DB ------------------------------------------
if command -v cfgcli >/dev/null 2>&1; then
  P=InternetGatewayDevice.LANDevice.1.WLANConfiguration
  for i in 1 2 3 4; do
    cfgcli -s "$P.$i.Standard" b,g,n,ax >/dev/null 2>&1 || \
      echo "WARN: cfgcli Standard failed for WLAN$i"
  done
  for i in 5 6 7 8 9 10; do
    cfgcli -s "$P.$i.Standard" a,n,ac,ax >/dev/null 2>&1 || \
      echo "WARN: cfgcli Standard failed for WLAN$i"
  done
  echo "cfgcli Standard: WLAN1=$(cfgcli -g $P.1.Standard 2>&1) WLAN5=$(cfgcli -g $P.5.Standard 2>&1)"
else
  echo "WARN: cfgcli not found; only UCI hwmode will be set (not enough after reboot)"
fi

# --- 2. FT/11v/11k on client VAPs ------------------------------------------
set_ft() {
  s="$1"
  mac="$(uci -q get wireless.$s.vapmac)"
  nas="$(echo "$mac" | tr 'a-f' 'A-F')"
  uci set wireless.$s.ieee80211r='1'
  uci set wireless.$s.mobility_domain="$MD"
  uci set wireless.$s.ft_over_ds='1'
  uci set wireless.$s.ft_psk_generate_local='1'
  uci set wireless.$s.bss_transition='1'
  uci set wireless.$s.wnm_sleep_mode='1'
  uci set wireless.$s.rrm='1'
  [ -n "$nas" ] && uci set wireless.$s.nasid="$nas"
  # empty deny list traps clients on some builds
  uci set wireless.$s.macfilter_enable='0'
  uci set wireless.$s.macfilter='allow'
}

set_ft ath0
uci set wireless.ath0.sae='0'
set_ft ath1
uci set wireless.ath1.sae='0'
set_ft ath11
uci set wireless.ath11.sae='1'
uci set wireless.ath11.encryption='psk2+ccmp'

# --- 3. Default SSID security in the DM DB ---------------------------------
if command -v cfgcli >/dev/null 2>&1; then
  cfgcli -s InternetGatewayDevice.LANDevice.1.WLANConfiguration.6.BeaconType 11iandWPA3 \
    >/dev/null 2>&1 || echo "WARN: cfgcli BeaconType failed"
  echo "cfgcli BeaconType: $(cfgcli -g InternetGatewayDevice.LANDevice.1.WLANConfiguration.6.BeaconType 2>&1)"
fi

# --- 4. Radios --------------------------------------------------------------
uci set wireless.wifi0.hwmode='11axg'
uci set wireless.wifi1.hwmode='11axa'
uci set wireless.wifi0.channel="$CH24"
uci set wireless.wifi0.default_channel="$CH24/20"
uci set wireless.wifi0.previous_channel="$CH24/20"

# Band steering, same on gateway and nodes.
if [ -f /etc/config/ssid-steering ]; then
  uci set ssid-steering.global.enable='1' 2>/dev/null && uci commit ssid-steering
fi

uci commit wireless

echo
echo "=== UCI after apply ==="
for s in ath0 ath1 ath11; do
  echo "$s: enc=$(uci -q get wireless.$s.encryption || echo -) sae=$(uci -q get wireless.$s.sae || echo -) r=$(uci -q get wireless.$s.ieee80211r || echo -) md=$(uci -q get wireless.$s.mobility_domain || echo -) mf=$(uci -q get wireless.$s.macfilter_enable || echo -)/$(uci -q get wireless.$s.macfilter || echo -)"
done
echo "wifi0: hwmode=$(uci -q get wireless.wifi0.hwmode) channel=$(uci -q get wireless.wifi0.channel)"
echo "wifi1: hwmode=$(uci -q get wireless.wifi1.hwmode)"
echo "steering=$(uci -q get ssid-steering.global.enable || echo -)"

if [ "$DO_RELOAD" -ne 1 ]; then
  echo
  echo "Config written. Run 'wifi reload' or reboot when convenient."
  exit 0
fi

echo
echo "Reloading radios. Backhaul drops for 60-120 s; do not power-cycle."
wifi reload || true
sleep 75

echo
echo "=== live hostapd ==="
for f in /var/run/hostapd-ath0.conf /var/run/hostapd-ath1.conf /var/run/hostapd-ath11.conf; do
  [ -f "$f" ] || continue
  echo "--- $f"
  grep -E '^(ieee80211ax|ieee80211w|wpa_key_mgmt|mobility_domain|ft_over_ds|ft_psk_generate_local|bss_transition|sae_require_mfp)=' "$f" || true
done

echo
echo "=== radio ==="
iw dev ath0 info 2>/dev/null | grep -E 'channel|width' || echo "ath0 not up yet"

echo
echo "Expected on a mixed network:"
echo "  ath0/ath1  ieee80211ax=1 ieee80211w=0 wpa_key_mgmt=WPA-PSK FT-PSK"
echo "  ath11      ieee80211ax=1 ieee80211w=1 wpa_key_mgmt=WPA-PSK FT-PSK FT-SAE SAE"
echo
echo "Rollback: restore $BACKUP-wireless to /etc/config/wireless and"
echo "          $BACKUP-dmdb to /configs/dmdb_encryption.cfg, then wifi reload."
