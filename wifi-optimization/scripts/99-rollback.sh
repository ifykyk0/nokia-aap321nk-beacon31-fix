#!/bin/sh
#
# 99-rollback.sh - revert the changes made by this repo
#
# Usage:
#   sh 99-rollback.sh --band-steering
#   sh 99-rollback.sh --channel-2g [channel]
#   sh 99-rollback.sh --test-ssid <vap>
#   sh 99-rollback.sh --restore /tmp/gw-backup-YYYYMMDD-HHMMSS.tar.gz
#   sh 99-rollback.sh --all
#
# Add --yes to skip the confirmation prompt.
#
# --all reverts band steering, channel 2.4 GHz and the test SSID recorded in
# /tmp/*-rollback.env. It does NOT restore a tar archive.

set -eu

ASSUME_YES=0
ACTION=""
ARG=""

for a in "$@"; do
  case "$a" in
    --yes) ASSUME_YES=1 ;;
    --band-steering|--channel-2g|--test-ssid|--restore|--all) ACTION="$a" ;;
    --*) echo "Unknown option: $a" >&2; exit 2 ;;
    *) ARG="$a" ;;
  esac
done

if [ -z "$ACTION" ]; then
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
fi

confirm() {
  desc="$1"
  echo
  echo "About to: $desc"
  if [ "$ASSUME_YES" -eq 1 ]; then
    return 0
  fi
  printf "Continue? [y/N] "
  read -r ans
  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) echo "Aborted."; exit 0 ;;
  esac
}

reload_radios() {
  echo "Reloading radios (60-120 seconds)..."
  wifi reload
  sleep 15
}

rollback_band_steering() {
  confirm "disable band steering"
  if [ -f /tmp/ssid-steering-rollback.env ]; then
    # shellcheck disable=SC1091
    . /tmp/ssid-steering-rollback.env
    uci set ssid-steering.global.enable="${SSID_STEERING_OLD_ENABLE:-0}"
    [ -n "${SSID_STEERING_OLD_PRIVATE:-}" ] && uci set ssid-steering.global.private_vaps="$SSID_STEERING_OLD_PRIVATE"
    [ -n "${SSID_STEERING_OLD_PUBLIC:-}" ] && uci set ssid-steering.global.public_vaps="$SSID_STEERING_OLD_PUBLIC"
  else
    uci set ssid-steering.global.enable='0'
  fi
  uci commit ssid-steering

  if [ -x /etc/init.d/ssid_steering ]; then
    /etc/init.d/ssid_steering stop 2>/dev/null || true
  fi
  echo "Band steering disabled."
}

rollback_channel_2g() {
  CH="${ARG:-}"
  RADIO="wifi0"
  if [ -f /tmp/channel-2g-rollback.env ]; then
    # shellcheck disable=SC1091
    . /tmp/channel-2g-rollback.env
    [ -z "$CH" ] && CH="${CHANNEL_2G_OLD_CHANNEL:-6}"
    [ -n "${CHANNEL_2G_RADIO:-}" ] && RADIO="$CHANNEL_2G_RADIO"
  fi
  [ -z "$CH" ] && CH="6"

  confirm "set $RADIO channel back to $CH and reload radios"
  uci set wireless.$RADIO.channel="$CH"
  uci set wireless.$RADIO.default_channel="$CH/20"
  uci set wireless.$RADIO.previous_channel="$CH/20"
  uci commit wireless
  reload_radios
  iw dev ath0 info 2>/dev/null || true
}

rollback_test_ssid() {
  VAP="$ARG"
  if [ -z "$VAP" ] && [ -f /tmp/test-ssid-rollback.env ]; then
    # shellcheck disable=SC1091
    . /tmp/test-ssid-rollback.env
    VAP="${VAP_NAME:-}"
  fi
  if [ -z "$VAP" ]; then
    echo "ERROR: no VAP given and no /tmp/test-ssid-rollback.env found." >&2
    echo "Usage: sh 99-rollback.sh --test-ssid <vap>" >&2
    exit 1
  fi

  confirm "re-enable SSID on VAP $VAP"
  uci set wireless.$VAP.disabled='0'
  uci commit wireless

  SOCK_DIR=""
  for d in /var/run/hostapd-wifi0 /var/run/hostapd-wifi1 /var/run/hostapd; do
    [ -S "$d/$VAP" ] && SOCK_DIR="$d" && break
  done
  if [ -n "$SOCK_DIR" ]; then
    hostapd_cli -p "$SOCK_DIR" -i "$VAP" enable 2>/dev/null || true
  else
    reload_radios
  fi
  echo "SSID on $VAP re-enabled."
}

restore_archive() {
  FILE="$ARG"
  if [ -z "$FILE" ]; then
    echo "ERROR: give the archive path: --restore /tmp/gw-backup-....tar.gz" >&2
    exit 1
  fi
  if [ ! -f "$FILE" ]; then
    echo "ERROR: $FILE not found." >&2
    exit 1
  fi
  confirm "restore $FILE over /etc and reload radios"

  # Validate before writing.
  tar tzf "$FILE" >/dev/null

  tar xzf "$FILE" -C /
  reload_radios
  echo "Restored from $FILE."
  echo "If the mesh does not recover, reboot the gateway and nodes."
}

case "$ACTION" in
  --band-steering) rollback_band_steering ;;
  --channel-2g)    rollback_channel_2g ;;
  --test-ssid)     rollback_test_ssid ;;
  --restore)       restore_archive ;;
  --all)
    rollback_test_ssid
    rollback_channel_2g
    rollback_band_steering
    echo
    echo "All recorded changes reverted."
    echo "If you also changed the 5 GHz plan, use --restore with your backup."
    ;;
esac

echo
echo "Verify with: sh 05-verify.sh"
