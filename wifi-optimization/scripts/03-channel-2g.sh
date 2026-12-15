#!/bin/sh
#
# 03-channel-2g.sh - set the gateway 2.4 GHz channel (default 11)
#
# Usage:
#   sh 03-channel-2g.sh [--yes] [channel] [radio]
#
# Defaults: channel 11 on radio wifi0.
#
# WARNING: this runs `wifi reload`, which reloads every radio. The 5 GHz
# wireless backhaul drops for 60-120 seconds. SSH may time out and reconnect.
# Have physical access or a known-good rollback.

set -eu

ASSUME_YES=0
if [ "${1:-}" = "--yes" ]; then
  ASSUME_YES=1
  shift
fi

CHANNEL="${1:-11}"
RADIO="${2:-wifi0}"
WIDTH="20"

if ! command -v uci >/dev/null 2>&1; then
  echo "ERROR: uci not found. Run this on the router." >&2
  exit 1
fi

CURRENT_CH="$(uci -q get wireless.$RADIO.channel || echo 'unknown')"
CURRENT_DEF="$(uci -q get wireless.$RADIO.default_channel || echo 'unknown')"

# Only a plain number is safe to write back during rollback.
case "$CURRENT_CH" in
  ''|*[!0-9]*) CURRENT_CH_SAFE="6" ;;
  *) CURRENT_CH_SAFE="$CURRENT_CH" ;;
esac

echo "Radio:   $RADIO"
echo "Before:  channel=$CURRENT_CH default_channel=$CURRENT_DEF"
echo "After:   channel=$CHANNEL default_channel=$CHANNEL/$WIDTH"
echo

if [ "$ASSUME_YES" -ne 1 ]; then
  printf "This will run 'wifi reload' and drop all radios. Continue? [y/N] "
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) echo "Aborted."; exit 0 ;;
  esac
fi

cat > /tmp/channel-2g-rollback.env <<EOF
CHANNEL_2G_OLD_CHANNEL=$CURRENT_CH_SAFE
CHANNEL_2G_OLD_DEFAULT=$CURRENT_DEF
CHANNEL_2G_RADIO=$RADIO
EOF

uci set wireless.$RADIO.channel="$CHANNEL"
uci set wireless.$RADIO.default_channel="$CHANNEL/$WIDTH"
uci set wireless.$RADIO.previous_channel="$CHANNEL/$WIDTH"
uci commit wireless

echo "Reloading radios. This can take 60-120 seconds..."
wifi reload

# Wait for the interface to come back before verifying.
sleep 20

echo
echo "=== verify ==="
VAP="ath0"
if ! iw dev "$VAP" info >/dev/null 2>&1; then
  echo "ath0 not found; listing interfaces:"
  iw dev
else
  iw dev "$VAP" info
fi

echo
echo "Check the mesh nodes too. They often follow the gateway automatically:"
echo "  ssh root@<node> 'iw dev ath0 info'"
