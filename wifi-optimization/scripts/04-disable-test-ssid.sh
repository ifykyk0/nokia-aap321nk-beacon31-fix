#!/bin/sh
#
# 04-disable-test-ssid.sh - disable one SSID/VAP, safely
#
# Usage:
#   sh 04-disable-test-ssid.sh [--yes] [--live|--reload] <vap>
#
#   --live     persist the UCI change AND disable the BSS through hostapd.
#              No radio reload. Safe on a mesh node. (default)
#   --reload   persist the UCI change and run `wifi reload`.
#              Use on the gateway or when --live does not take effect.
#
# Example:
#   sh 04-disable-test-ssid.sh --live ath01
#
# Safety: refuses ath0 and ath1 (the main 2.4/5 GHz AP VAPs) unless --force.
#
# Rollback: sh 99-rollback.sh --test-ssid <vap>

set -eu

ASSUME_YES=0
MODE="live"
FORCE=0
VAP=""

for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=1 ;;
    --live) MODE="live" ;;
    --reload) MODE="reload" ;;
    --force) FORCE=1 ;;
    -*) echo "Unknown option: $arg" >&2; exit 2 ;;
    *) VAP="$arg" ;;
  esac
done

if [ -z "$VAP" ]; then
  echo "Usage: sh 04-disable-test-ssid.sh [--yes] [--live|--reload] <vap>" >&2
  echo "Find VAPs with: uci show wireless | grep -E 'ssid=|disabled='" >&2
  exit 2
fi

if [ "$FORCE" -ne 1 ] && { [ "$VAP" = "ath0" ] || [ "$VAP" = "ath1" ]; }; then
  echo "REFUSING: $VAP looks like a main AP VAP." >&2
  echo "This script exists to disable an unused/test SSID." >&2
  echo "If you really mean it, re-run with --force." >&2
  exit 1
fi

if ! uci -q show wireless.$VAP >/dev/null 2>&1; then
  echo "ERROR: wireless.$VAP not found." >&2
  echo "Available sections:" >&2
  uci show wireless | grep -E "^wireless\.[^.]+=" >&2
  exit 1
fi

SSID="$(uci -q get wireless.$VAP.ssid || echo '')"
CURRENT="$(uci -q get wireless.$VAP.disabled || echo 0)"

echo "VAP:     $VAP"
echo "SSID:    $SSID"
echo "Before:  disabled=$CURRENT"
echo "Mode:    $MODE"
echo

if [ "$ASSUME_YES" -ne 1 ]; then
  printf "Disable this SSID? [y/N] "
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) echo "Aborted."; exit 0 ;;
  esac
fi

echo "VAP_OLD_DISABLED=$CURRENT" > /tmp/test-ssid-rollback.env
echo "VAP_NAME=$VAP" >> /tmp/test-ssid-rollback.env
echo "VAP_MODE=$MODE" >> /tmp/test-ssid-rollback.env

uci set wireless.$VAP.disabled='1'
uci commit wireless

if [ "$MODE" = "reload" ]; then
  echo "Running wifi reload (60-120 seconds)..."
  wifi reload
  sleep 15
else
  # Find the hostapd control socket directory for this VAP.
  SOCK_DIR=""
  for d in /var/run/hostapd-wifi0 /var/run/hostapd-wifi1 /var/run/hostapd; do
    [ -S "$d/$VAP" ] && SOCK_DIR="$d" && break
  done
  if [ -z "$SOCK_DIR" ]; then
    SOCK_PATH="$(find /var/run -maxdepth 2 -name "$VAP" 2>/dev/null | head -n1)"
    [ -n "$SOCK_PATH" ] && SOCK_DIR="${SOCK_PATH%/*}"
  fi

  if [ -n "$SOCK_DIR" ]; then
    echo "Disabling $VAP via hostapd ($SOCK_DIR)..."
    hostapd_cli -p "$SOCK_DIR" -i "$VAP" disable || true
  else
    echo "WARN: hostapd socket for $VAP not found; UCI is updated but the live BSS may still be up." >&2
    echo "Re-run with --reload, or reboot later." >&2
  fi
fi

echo
echo "=== verify ==="
echo "uci disabled = $(uci -q get wireless.$VAP.disabled)"
if [ -n "${SOCK_DIR:-}" ]; then
  hostapd_cli -p "$SOCK_DIR" -i "$VAP" status 2>/dev/null | head -5 || true
fi
echo
echo "If the SSID is still visible, it is enabled on another node."
echo "Check each node separately; a node without SSH cannot be changed remotely."
