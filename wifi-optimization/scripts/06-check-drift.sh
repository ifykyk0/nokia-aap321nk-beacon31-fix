#!/bin/sh
#
# 06-check-drift.sh - read-only UCI vs live drift check
#
# Usage:
#   sh 06-check-drift.sh
#
# Compares what is saved in UCI with what the radio is actually doing:
#   - 2.4 / 5 GHz channel and width
#   - default/previous channel recovery values
#   - hidden SSID flag (UCI only; confirm live with a scan from another device)
#   - MAC filter enabled with an empty list
#   - band steering enabled vs process running
#
# Changes nothing. Exit code 1 means at least one drift was found.
#
# Tested VAP names (yours may differ):
#   wifi0/ath0  2.4 GHz    wifi1/ath1  5 GHz

set -u

DRIFT=0

ok()   { echo "  [ok]   $1"; }
warn() { echo "  [warn] $1"; DRIFT=$((DRIFT + 1)); }
info() { echo "  [info] $1"; }

width_from_htmode() {
  case "$1" in
    HT20|VHT20|HE20) echo 20 ;;
    HT40|VHT40|HE40) echo 40 ;;
    HT80|VHT80|HE80) echo 80 ;;
    HT160|VHT160|HE160) echo 160 ;;
    *) echo "" ;;
  esac
}

live_width() {
  iw dev "$1" info 2>/dev/null | sed -n 's/.*width: \([0-9]*\) MHz.*/\1/p' | head -1
}

live_channel() {
  iw dev "$1" info 2>/dev/null | sed -n 's/.*channel \([0-9]*\) (.*/\1/p' | head -1
}

check_radio() {
  dev="$1"      # wifi0 / wifi1
  vap="$2"      # ath0 / ath1
  label="$3"

  echo
  echo "=== $label ($dev / $vap) ==="

  if ! iw dev "$vap" info >/dev/null 2>&1; then
    warn "$vap not present, cannot compare"
    return
  fi

  uci_htmode="$(uci -q get "wireless.$dev.htmode")"
  uci_chan="$(uci -q get "wireless.$dev.channel")"
  uci_def="$(uci -q get "wireless.$dev.default_channel")"
  uci_prev="$(uci -q get "wireless.$dev.previous_channel")"

  l_chan="$(live_channel "$vap")"
  l_width="$(live_width "$vap")"

  info "UCI: htmode=${uci_htmode:-unset} channel=${uci_chan:-unset} default=${uci_def:-unset} previous=${uci_prev:-unset}"
  info "live: channel=${l_chan:-unknown} width=${l_width:-unknown} MHz"

  exp_width="$(width_from_htmode "${uci_htmode:-}")"
  if [ -z "$exp_width" ] && [ -n "$uci_def" ]; then
    exp_width="${uci_def##*/}"
  fi
  if [ -n "$exp_width" ] && [ -n "$l_width" ]; then
    if [ "$exp_width" = "$l_width" ]; then
      ok "width matches UCI (${l_width} MHz)"
    else
      warn "width drift: UCI says ${exp_width} MHz, live is ${l_width} MHz"
    fi
  fi

  if [ -n "$uci_chan" ] && [ -n "$l_chan" ]; then
    if [ "$uci_chan" = "$l_chan" ]; then
      ok "channel matches UCI (ch${l_chan})"
    else
      warn "channel drift: UCI says ch${uci_chan}, live is ch${l_chan}"
    fi
  fi

  # default/previous are the reboot recovery values. They should at least
  # contain the live channel and width.
  check_recovery() {
    key="$1"
    val="$2"
    if [ -z "$val" ]; then
      warn "$key channel is unset (reboot may pick another width)"
      return
    fi
    case "$val" in
      *"$l_chan"*) : ;;
      *) warn "$key channel '$val' does not contain live ch${l_chan}" ;;
    esac
    case "$val" in
      *"$l_width"*) : ;;
      *) warn "$key channel '$val' does not contain live width ${l_width}" ;;
    esac
  }

  check_recovery default "$uci_def"
  check_recovery previous "$uci_prev"
}

check_hidden() {
  vap="$1"
  uci_hidden="$(uci -q get "wireless.$vap.hidden")"
  [ -n "$uci_hidden" ] || return
  # The live value is not reliably queryable on this firmware: hostapd_cli
  # get/get_config return FAIL, and /var/run/hostapd-*.conf is written at boot
  # and can be stale. Report UCI only and verify with a scan from another device.
  info "$vap hidden=$uci_hidden (UCI; confirm live value with a scan)"
}

check_macfilter() {
  vap="$1"
  en="$(uci -q get "wireless.$vap.macfilter_enable")"
  [ "$en" = "1" ] || return

  list="$(uci -q get "wireless.$vap.maclist")"
  if [ -z "$list" ]; then
    warn "$vap macfilter_enable=1 with an empty maclist (deny-all trap if mode=deny)"
  else
    info "$vap macfilter_enable=1 with $(echo "$list" | wc -w) entries"
  fi
}

echo "=== radios ==="
check_radio wifi0 ath0 "2.4 GHz"
check_radio wifi1 ath1 "5 GHz"

echo
echo "=== hidden SSIDs ==="
for v in ath0 ath1; do
  check_hidden "$v"
done

echo
echo "=== MAC filters ==="
for v in ath0 ath1 ath11 ath14 ath15; do
  check_macfilter "$v"
done

echo
echo "=== band steering ==="
en="$(uci -q get ssid-steering.global.enable)"
if [ "$en" = "1" ]; then
  if ps w 2>/dev/null | grep -qi ssidsteer; then
    ok "band steering enabled and process running"
  else
    warn "band steering enabled in UCI but process is not running"
  fi
  info "private_vaps=$(uci -q get ssid-steering.global.private_vaps)"
  info "public_vaps=$(uci -q get ssid-steering.global.public_vaps)"
else
  info "band steering enable=${en:-unset}"
fi

echo
if [ "$DRIFT" -eq 0 ]; then
  echo "RESULT: no drift found"
  exit 0
fi

echo "RESULT: $DRIFT drift item(s) found"
echo "Review with: uci show wireless | grep -E 'htmode|channel|hidden|macfilter'"
echo "Do not run 'wifi reload' on a mesh node unless you have physical access."
exit 1
