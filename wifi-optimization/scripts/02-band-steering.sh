#!/bin/sh
#
# 02-band-steering.sh - enable Nokia ssid-steering
#
# Usage:
#   sh 02-band-steering.sh [--yes] [2.4GHz_VAP] [5GHz_VAP]
#
# Defaults: private (2.4 GHz) = ath0, public (5 GHz) = ath1
#
# Verify the VAPs first:
#   iw dev
#   uci show wireless | grep -E "mode|band|ssid"
#
# Rollback: sh 99-rollback.sh --band-steering

set -eu

ASSUME_YES=0
if [ "${1:-}" = "--yes" ]; then
  ASSUME_YES=1
  shift
fi

PRIVATE_VAP="${1:-ath0}"
PUBLIC_VAP="${2:-ath1}"

if ! command -v uci >/dev/null 2>&1; then
  echo "ERROR: uci not found. Run this on the router." >&2
  exit 1
fi

if ! uci -q show ssid-steering >/dev/null 2>&1; then
  echo "ERROR: ssid-steering config not present on this device." >&2
  echo "Check: uci show | grep -i steer" >&2
  exit 1
fi

CURRENT_ENABLE="$(uci -q get ssid-steering.global.enable || echo 0)"
CURRENT_PRIVATE="$(uci -q get ssid-steering.global.private_vaps || echo '')"
CURRENT_PUBLIC="$(uci -q get ssid-steering.global.public_vaps || echo '')"

echo "Current settings:"
echo "  enable       = $CURRENT_ENABLE"
echo "  private_vaps = $CURRENT_PRIVATE"
echo "  public_vaps  = $CURRENT_PUBLIC"
echo
echo "Planned settings:"
echo "  enable       = 1"
echo "  private_vaps = $PRIVATE_VAP   (should be 2.4 GHz)"
echo "  public_vaps  = $PUBLIC_VAP    (should be 5 GHz)"
echo

if [ "$ASSUME_YES" -ne 1 ]; then
  printf "Apply? [y/N] "
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) echo "Aborted."; exit 0 ;;
  esac
fi

# Remember old values for rollback.
{
  echo "SSID_STEERING_OLD_ENABLE=$CURRENT_ENABLE"
  echo "SSID_STEERING_OLD_PRIVATE=$CURRENT_PRIVATE"
  echo "SSID_STEERING_OLD_PUBLIC=$CURRENT_PUBLIC"
} > /tmp/ssid-steering-rollback.env

uci set ssid-steering.global.enable='1'
uci set ssid-steering.global.private_vaps="$PRIVATE_VAP"
uci set ssid-steering.global.public_vaps="$PUBLIC_VAP"
uci commit ssid-steering

if [ -x /etc/init.d/ssid_steering ]; then
  /etc/init.d/ssid_steering restart
else
  echo "WARN: /etc/init.d/ssid_steering not found; trying service name variants" >&2
  for svc in ssid-steering ssidsteering; do
    [ -x "/etc/init.d/$svc" ] && "/etc/init.d/$svc" restart && break
  done
fi

sleep 5

echo
echo "=== verify ==="
ps w 2>/dev/null | grep -i ssidsteer | grep -v grep || echo "WARN: ssidsteering process not found"
echo
uci show ssid-steering

echo
echo "If a dual-band client still sticks to 2.4 GHz, see docs/TROUBLESHOOTING.md."
