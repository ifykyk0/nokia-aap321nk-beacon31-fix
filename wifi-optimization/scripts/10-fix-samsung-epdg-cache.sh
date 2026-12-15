#!/bin/sh
# Fix a Samsung phone/tablet that keeps sending IKE to a stale ePDG address.
#
# Run this on the PC that has the device connected over USB with USB debugging
# enabled. It is NOT a router script.
#
# Symptom this fixes (see docs/TROUBLESHOOTING.md, "Wi-Fi Calling does not
# register"):
#
#   [IKE] initiating IKE_SA ims[8] to 64:ff9b::312c:bef2   # 49.44.190.242
#   [IKE] giving up after 3 retransmits
#   [ErisClient] ... error = ERIS_NO_IKE_SA_INIT_RESPONSE
#
# while the router resolves the ePDG to a working address. Samsung caches the
# ePDG server pool in com.sec.epdg; a reboot does not clear it. `pm clear`
# does, and the next lookup uses the router's persistent DNS override.
#
# Usage:
#   sh scripts/10-fix-samsung-epdg-cache.sh
#   ADB="/c/platform-tools/platform-tools/adb.exe" sh scripts/10-fix-samsung-epdg-cache.sh
#
# On Windows PowerShell:
#   $env:ADB="C:\platform-tools\platform-tools\adb.exe"
#   sh scripts/10-fix-samsung-epdg-cache.sh
#
# The script clears the ePDG app data and opens the Wi-Fi Calling screen. It
# cannot reliably tap the toggle for you, so it prints the exact step and then
# verifies the result.

set -eu

ADB="${ADB:-adb}"
PKG="com.sec.epdg"
WAIT="${WAIT:-25}"

if ! "$ADB" get-state >/dev/null 2>&1; then
  echo "No ADB device found. Connect the device, enable USB debugging and allow"
  echo "the prompt, then run this again. Set ADB=/path/to/adb if it is not in PATH."
  exit 1
fi

echo "== device =="
"$ADB" shell "getprop ro.product.model; getprop ro.csc.sales_code" 2>/dev/null || true

echo
echo "== current ePDG IKE destination (last attempts) =="
"$ADB" shell "logcat -d -v time 2>/dev/null | grep -E 'initiating IKE_SA|ERIS_NO_IKE_SA_INIT_RESPONSE|resetEpdgServerIpAddressAndPool' | tail -8" || true

echo
echo "== clearing $PKG data (stale ePDG server pool) =="
"$ADB" shell "pm clear $PKG"
"$ADB" shell "am force-stop $PKG"

echo
echo "== opening Wi-Fi Calling settings =="
"$ADB" shell "am start -a android.settings.WIFI_CALLING_SETTINGS" >/dev/null 2>&1 || true

echo
echo "NEXT STEP ON THE DEVICE:"
echo "  Settings -> Connections -> Wi-Fi Calling"
echo "  If the toggle is off, turn it ON (pm clear resets it to off)."
echo "  Make sure the calling preference is 'Call over Wi-Fi'."
echo
echo "Waiting ${WAIT}s, then checking the result..."
sleep "$WAIT"

echo
echo "== new ePDG IKE destination =="
"$ADB" shell "logcat -d -v time 2>/dev/null | grep -E 'initiating IKE_SA|EpdgConnected|onRegistered.*VoWifi|ERIS_NO_IKE' | tail -12" || true

echo
echo "Expected: 'initiating IKE_SA ... to 64:ff9b::...' (the address the router"
echo "returns), followed by IKE_AUTH/ESP and 'EpdgConnected=true'."
echo "If the toggle was still off, turn it on and run:"
echo "  $ADB shell logcat -d -v time | grep -E 'initiating IKE_SA|EpdgConnected'"
