#!/bin/sh
#
# 09-vowifi-persist.sh - make the VoWiFi IPv6 setup survive a gateway reboot
#
# Usage (on the gateway, as root, AFTER 07-vowifi-ipv6-setup.sh):
#   sh 09-vowifi-persist.sh
#
# Why this is needed
# ------------------
# On the Nokia AAP321NK, / is an overlayfs whose upperdir is a tmpfs
# (/tmp/root/upper). Everything written to /etc lives in RAM and is lost on
# reboot. The vendor only persists a whitelist of paths in /configs/overlay
# (see /etc/HB_Config.json -> OverlayParams.OverlayPersistentFileList).
#
# This script persists the setup in two independent places:
#
#   1. The ePDG override goes into UCI: /etc/config/dhcp is a symlink to
#      /configs/overlay/etc/config/dhcp, so it survives a reboot. The dnsmasq
#      init script turns dhcp.ndk.address into --address= lines when it
#      generates /var/etc/dnsmasq.conf.ndk at S19. The phone therefore gets
#      the NAT64 ePDG answer on its very first query after a reboot, before
#      the watchdog even starts.
#
#   2. The watchdog scripts and the runtime rules go into /configs/vowifi.
#      /configs/pre_app_boot.sh (a vendor hook called directly with `sh` by
#      /etc/init.d/commit_image at S99) restores them into /etc and starts
#      the watchdog. The watchdog then follows WAN prefix rotation, rebuilds
#      proxy-NDP / /128 routes, re-adds the firewall rule and re-asserts the
#      DNS64 resolver.
#
# Note: /configs/mount_post_script.sh (the post_script.sh mount hook) is NOT
# used. On this firmware /usr/exe/post_script.sh runs it through /sbin/saferun,
# and saferun fails here (`/sbin/customer_logset` is missing, rc=11/28). The
# pre_app_boot.sh hook is called with a plain `sh` and is reliable.
#
# It does NOT change Wi-Fi, SSIDs, channels or transmit power.
# Rollback: 08-vowifi-ipv6-rollback.sh (removes the hook, UCI list and payload).

set -eu

[ "$(id -u)" = "0" ] || { echo "Run as root on the router." >&2; exit 1; }

PERSIST=/configs/vowifi
HOOK=/configs/pre_app_boot.sh
LOG=/tmp/vowifi-persist.log

for f in /etc/vowifi-ipv6.conf /etc/vowifi-ipv6-rules.sh \
         /etc/vowifi-ipv6.sh /etc/init.d/vowifi-ipv6; do
  [ -f "$f" ] || {
    echo "Missing $f." >&2
    echo "Run 07-vowifi-ipv6-setup.sh first." >&2
    exit 1
  }
done

if [ ! -d /configs ] || ! mount 2>/dev/null | grep -q ' /configs '; then
  echo "/configs is not mounted; cannot persist." >&2
  exit 1
fi

mkdir -p "$PERSIST"

echo "Saving payload to $PERSIST ..."
cp -f /etc/vowifi-ipv6.conf        "$PERSIST/vowifi-ipv6.conf"
cp -f /etc/vowifi-ipv6-rules.sh    "$PERSIST/vowifi-ipv6-rules.sh"
cp -f /etc/vowifi-ipv6.sh          "$PERSIST/vowifi-ipv6.sh"
cp -f /etc/init.d/vowifi-ipv6      "$PERSIST/init.d-vowifi-ipv6"

# ePDG managed block, including the BEGIN/END markers (kept as a fallback).
if grep -q '^# BEGIN vowifi-epdg$' /etc/dnsmasq.ndk.conf 2>/dev/null; then
  sed -n '/^# BEGIN vowifi-epdg$/,/^# END vowifi-epdg$/p' \
    /etc/dnsmasq.ndk.conf > "$PERSIST/dnsmasq-epdg.conf"
else
  : > "$PERSIST/dnsmasq-epdg.conf"
fi

# forwarding / proxy-NDP sysctl block only (marker + net.ipv6.* lines).
awk '
  /^# VoWiFi IPv6 passthrough$/ { print; inblock = 1; next }
  inblock && /^net\.ipv6\./     { print; next }
  inblock                       { exit }
' /etc/sysctl.conf > "$PERSIST/sysctl.conf" 2>/dev/null || : > "$PERSIST/sysctl.conf"

# firewall.user hook.
awk '
  /^# VoWiFi IPv6 passthrough \(dynamic prefix; idempotent\)$/ { p = 1 }
  p { print }
' /etc/firewall.user > "$PERSIST/firewall.user.hook" 2>/dev/null || : > "$PERSIST/firewall.user.hook"

cat > "$PERSIST/restore.sh" <<'RESTORE_EOF'
#!/bin/sh
# /configs/vowifi/restore.sh
# Restore the VoWiFi IPv6-passthrough payload into the tmpfs /etc, make sure
# the persistent UCI ePDG override is present, and start the watchdog.
# Runs on every boot from /configs/pre_app_boot.sh (S99).
P=/configs/vowifi
LOG=/tmp/vowifi-persist.log
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
[ -d "$P" ] || exit 0

# 1. scripts and config
cp -f "$P/vowifi-ipv6.conf"     /etc/vowifi-ipv6.conf 2>/dev/null
cp -f "$P/vowifi-ipv6-rules.sh" /etc/vowifi-ipv6-rules.sh 2>/dev/null
cp -f "$P/vowifi-ipv6.sh"       /etc/vowifi-ipv6.sh 2>/dev/null
cp -f "$P/init.d-vowifi-ipv6"   /etc/init.d/vowifi-ipv6 2>/dev/null
chmod +x /etc/vowifi-ipv6-rules.sh /etc/vowifi-ipv6.sh /etc/init.d/vowifi-ipv6 2>/dev/null

# 2. persistent UCI ePDG override (dnsmasq reads it at start, S19)
[ -f /etc/vowifi-ipv6.conf ] && . /etc/vowifi-ipv6.conf
EPDG_MCC="${EPDG_MCC:-405}"
if [ -n "${EPDG_OVERRIDES:-}" ] && command -v uci >/dev/null 2>&1; then
  CHANGED=0
  OLDIFS=$IFS; IFS=';'
  for pair in $EPDG_OVERRIDES; do
    key=${pair%%=*}; addr=${pair#*=}
    [ -n "$key" ] && [ -n "$addr" ] || continue
    case "$key" in
      *:*) mcc=${key%%:*}; mnc=${key#*:} ;;
      *)   mcc=$EPDG_MCC;   mnc=$key ;;
    esac
    case "$mcc$mnc" in *[!0-9]*) continue ;; esac
    val="/epdg.epc.mnc${mnc}.mcc${mcc}.pub.3gppnetwork.org/${addr}"
    if ! uci -q get dhcp.ndk.address 2>/dev/null | tr ' ' '\n' | grep -Fqx "$val"; then
      uci add_list dhcp.ndk.address="$val" 2>/dev/null && CHANGED=1
    fi
  done
  IFS=$OLDIFS
  if [ "$CHANGED" -eq 1 ]; then
    uci commit dhcp 2>/dev/null || true
    log "UCI ePDG address list updated"
    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
  fi
fi

# 3. forwarding / proxy-NDP sysctls
if [ -s "$P/sysctl.conf" ] && ! grep -q '^# VoWiFi IPv6 passthrough$' /etc/sysctl.conf 2>/dev/null; then
  cat "$P/sysctl.conf" >> /etc/sysctl.conf
  log "sysctl block restored"
fi

# 4. firewall.user hook (re-applies rules after fw3 reload)
if [ -s "$P/firewall.user.hook" ] && ! grep -q 'vowifi-ipv6-rules' /etc/firewall.user 2>/dev/null; then
  cat "$P/firewall.user.hook" >> /etc/firewall.user
  log "firewall.user hook restored"
fi

# 5. start the watchdog
if ! ps w 2>/dev/null | grep -q '[v]owifi-ipv6\.sh'; then
  /etc/init.d/vowifi-ipv6 enable >/dev/null 2>&1 || true
  if ! /etc/init.d/vowifi-ipv6 start >/dev/null 2>&1; then
    /bin/sh /etc/vowifi-ipv6.sh >/dev/null 2>&1 &
    log "watchdog started directly"
  else
    log "watchdog started via procd"
  fi
fi

# 6. apply once now (network is up by S99; the watchdog retries anyway)
sh /etc/vowifi-ipv6-rules.sh >/dev/null 2>&1 || true
log "restore complete"
RESTORE_EOF
chmod +x "$PERSIST/restore.sh"

# Remove the old, broken mount_post_script.sh hook if we created it.
if [ -f /configs/mount_post_script.sh ] && \
   grep -q 'VoWiFi IPv6 passthrough' /configs/mount_post_script.sh 2>/dev/null; then
  rm -f /configs/mount_post_script.sh
fi

# Install /configs/pre_app_boot.sh (append if a vendor copy already exists).
if [ -f "$HOOK" ] && ! grep -q 'VoWiFi IPv6 passthrough' "$HOOK" 2>/dev/null; then
  cp -f "$HOOK" "$HOOK.pre-vowifi"
  cat >> "$HOOK" <<'HOOK_EOF'

# VoWiFi IPv6 passthrough: restore payload on every boot.
[ -x /configs/vowifi/restore.sh ] && /configs/vowifi/restore.sh
HOOK_EOF
elif [ ! -f "$HOOK" ]; then
  cat > "$HOOK" <<'HOOK_EOF'
#!/bin/sh
# VoWiFi IPv6 passthrough: restore payload on every boot.
# Called directly with `sh` by /etc/init.d/commit_image (S99).
[ -x /configs/vowifi/restore.sh ] && /configs/vowifi/restore.sh
HOOK_EOF
fi
chmod +x "$HOOK"

echo "Running restore once to verify ..."
sh "$PERSIST/restore.sh"

echo
echo "=== persistent payload ==="
ls -l "$PERSIST"
echo "=== boot hook ==="
ls -l "$HOOK"
echo "=== UCI ePDG override ==="
uci show dhcp.ndk 2>/dev/null | grep address || echo "not present"
echo "=== generated dnsmasq config ==="
grep -n 'address=' /var/etc/dnsmasq.conf.ndk 2>/dev/null || echo "not generated yet"
echo "=== watchdog ==="
ps w | grep '[v]owifi-ipv6\.sh' || echo "not running"
echo "=== log ==="
tail -10 "$LOG" 2>/dev/null || true
echo
echo "Reboot the gateway, then verify:"
echo "  uci show dhcp.ndk | grep address"
echo "  nslookup -type=AAAA epdg.epc.mnc070.mcc405.pub.3gppnetwork.org 127.0.0.1"
echo "  ps w | grep '[v]owifi-ipv6.sh'"
echo "  conntrack -L -f ipv6 | grep -E 'dport=4500|proto=50'"
