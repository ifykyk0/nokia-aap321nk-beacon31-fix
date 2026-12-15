#!/bin/sh
#
# 07-vowifi-ipv6-setup.sh - install the VoWiFi IPv6-passthrough watchdog
#
# Usage (on the gateway, as root):
#   sh 07-vowifi-ipv6-setup.sh
#   WAN_DEV=eth0 LAN_DEV=br-lan sh 07-vowifi-ipv6-setup.sh
#
# What it does:
#   - detects the WAN interface and global IPv6 /64
#   - installs /etc/vowifi-ipv6-rules.sh (idempotent one-shot rules)
#   - installs /etc/vowifi-ipv6.sh (watchdog, every 5 s)
#   - installs and enables /etc/init.d/vowifi-ipv6 (procd, S99)
#   - hooks the rules into /etc/firewall.user (survives fw3 reload)
#   - appends forwarding/proxy-NDP sysctls
#
# It does NOT change Wi-Fi, SSIDs, channels or transmit power.
# Tested on Nokia AAP321NK, OpenWrt 19.07-SNAPSHOT, kernel 5.4.
#
# Read docs/VOWIFI-IPV6.md first. Rollback: 08-vowifi-ipv6-rollback.sh

set -eu

[ "$(id -u)" = "0" ] || { echo "Run as root on the router." >&2; exit 1; }

WAN_DEV="${WAN_DEV:-eth0}"
LAN_DEV="${LAN_DEV:-br-lan}"

for c in ip ip6tables iptables sysctl; do
  command -v "$c" >/dev/null 2>&1 || {
    echo "Missing command: $c" >&2
    exit 1
  }
done

if [ ! -x /sbin/ndk_radvd ] && ! pidof ndk_radvd >/dev/null 2>&1; then
  echo "Warning: ndk_radvd not found. Router advertisements will not work." >&2
fi

# Prefer the on-link /64 that contains the address the kernel uses for
# egress. Falls back to the first global on-link /64. Link-local and ULA
# prefixes are never returned: advertising those breaks radvd and clients.
pick_prefix() {
  _src=$(ip -6 route get 2001:4860:4860::8888 2>/dev/null \
    | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')
  _src4=$(echo "$_src" | cut -d: -f1-4)
  _first=""
  for _r in $(ip -6 route show dev "$WAN_DEV" proto kernel 2>/dev/null \
    | awk '$1 ~ /^[23][0-9a-fA-F]*:.*\/64$/ {print $1}'); do
    _r4=$(echo "$_r" | cut -d: -f1-4)
    [ -z "$_first" ] && _first="$_r"
    if [ -n "$_src4" ] && [ "$_r4" = "$_src4" ]; then
      echo "$_r"
      return 0
    fi
  done
  [ -n "$_first" ] && echo "$_first"
}
PREFIX=$(pick_prefix)
case "$PREFIX" in
  [23]*::/64) ;;
  *) PREFIX="" ;;
esac
if [ -z "$PREFIX" ]; then
  echo "Warning: no global /64 on $WAN_DEV yet." >&2
  echo "The watchdog will apply prefix rules when IPv6 appears." >&2
else
  echo "Detected WAN prefix: $PREFIX"
fi

echo "Installing /etc/vowifi-ipv6.conf ..."
# Preserve an existing ePDG override list unless the caller supplies one.
if [ -z "${EPDG_OVERRIDES:-}" ] && [ -f /etc/vowifi-ipv6.conf ]; then
  EPDG_OVERRIDES=$(. /etc/vowifi-ipv6.conf 2>/dev/null; printf '%s' "${EPDG_OVERRIDES:-}")
fi
cat > /etc/vowifi-ipv6.conf <<EOF
# Interfaces used by the VoWiFi IPv6-passthrough helper.
WAN_DEV=$WAN_DEV
LAN_DEV=$LAN_DEV
# Optional: pin carrier ePDG hostnames to a reachable IPv6/NAT64 address.
# Format: "mnc=ipv6[;mnc=ipv6...]"; MCC defaults to EPDG_MCC (405 = India).
# Example: EPDG_OVERRIDES="070=64:ff9b::312c:befd"
EPDG_OVERRIDES='${EPDG_OVERRIDES:-}'
EPDG_MCC='${EPDG_MCC:-405}'
EOF

echo "Installing /etc/vowifi-ipv6-rules.sh ..."
cat > /etc/vowifi-ipv6-rules.sh <<'RULES_EOF'
#!/bin/sh
# /etc/vowifi-ipv6-rules.sh
# Idempotent VoWiFi IPv6-passthrough setup for Nokia AAP321NK (OpenWrt 19.07).
# Safe to run at boot, after `fw3 reload`, and from the watchdog.
# It does not modify Wi-Fi, SSIDs, channels, or transmit power.

[ -f /etc/vowifi-ipv6.conf ] && . /etc/vowifi-ipv6.conf

WAN_DEV="${WAN_DEV:-eth0}"
LAN_DEV="${LAN_DEV:-br-lan}"
RADVD_CONF="/etc/radvd.conf"
LOG="/tmp/vowifi-ipv6.log"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }

# Serialize concurrent runs (watchdog, firewall.user, manual setup).
LOCK="/var/run/vowifi-ipv6.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  OLDPID=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$OLDPID" ] && [ -d "/proc/$OLDPID" ]; then
    exit 0
  fi
  rm -rf "$LOCK" 2>/dev/null || true
  mkdir "$LOCK" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK/pid" 2>/dev/null || true
trap 'rm -rf "$LOCK" 2>/dev/null' EXIT INT TERM HUP

# --- 1. IPv6 forwarding + proxy NDP -------------------------------------
for k in \
  net.ipv6.conf.all.forwarding \
  net.ipv6.conf.default.forwarding \
  net.ipv6.conf.$WAN_DEV.forwarding \
  net.ipv6.conf.all.proxy_ndp \
  net.ipv6.conf.$WAN_DEV.proxy_ndp
do
  sysctl -w "$k=1" >/dev/null 2>&1
done

# --- 2. Detect the upstream global /64 ----------------------------------
# Prefer the on-link /64 that contains the address the kernel uses for
# egress. This avoids picking a stale /64 when two prefixes are briefly
# present during a DHCPv6-PD rotation, and it can never return a
# link-local/ULA prefix (which would break radvd).
pick_prefix() {
  _src=$(ip -6 route get 2001:4860:4860::8888 2>/dev/null \
    | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')
  _src4=$(echo "$_src" | cut -d: -f1-4)
  _first=""
  for _r in $(ip -6 route show dev "$WAN_DEV" proto kernel 2>/dev/null \
    | awk '$1 ~ /^[23][0-9a-fA-F]*:.*\/64$/ {print $1}'); do
    _r4=$(echo "$_r" | cut -d: -f1-4)
    [ -z "$_first" ] && _first="$_r"
    if [ -n "$_src4" ] && [ "$_r4" = "$_src4" ]; then
      echo "$_r"
      return 0
    fi
  done
  [ -n "$_first" ] && echo "$_first"
}

PREFIX=""
for i in 1 2 3 4 5; do
  PREFIX=$(pick_prefix)
  case "$PREFIX" in
    [23]*::/64) ;;
    *) PREFIX="" ;;
  esac
  [ -n "$PREFIX" ] && break
  sleep 1
done

NET=""
if [ -n "$PREFIX" ]; then
  NET="${PREFIX%/64}"
  NET="${NET%::}"
fi

# Keep a short history of delegated prefixes. When the ISP rotates the
# prefix, clients keep the old (now unroutable) address for a while and may
# pick it as the source for new connections, silently breaking them. We
# re-advertise recent-but-stale prefixes with preferred lifetime 0 so RFC
# 6724 source selection stops using them.
PREFIX_STATE="/etc/vowifi-ipv6.prefixes"
PREFIX_RETENTION=172800   # 2 days
NOW=$(date +%s)
if [ -n "$PREFIX" ]; then
  TMPP="$PREFIX_STATE.$$"
  if [ -f "$PREFIX_STATE" ]; then
    awk -v p="$PREFIX" -v now="$NOW" -v keep="$PREFIX_RETENTION" '
      BEGIN { found = 0 }
      {
        # Never keep link-local/ULA or otherwise malformed entries.
        if ($1 !~ /^[23][0-9a-fA-F:]*::\/64$/) next
        if ($1 == p) { print p, now; found = 1; next }
        if (NF >= 2) { if (now - $2 <= keep) print $1, $2 }
        else if (NF == 1) print $1, now
      }
      END { if (!found) print p, now }
    ' "$PREFIX_STATE" > "$TMPP"
  else
    echo "$PREFIX $NOW" > "$TMPP"
  fi
  mv -f "$TMPP" "$PREFIX_STATE" 2>/dev/null || rm -f "$TMPP"
fi

# --- 3. Allow LAN global IPv6 through Nokia prefix policy chain ---------
# Self-healing: keep exactly one ACCEPT rule, even after a race or a manual
# duplicate insert. `-S` normalizes the match to "-s PREFIX -i DEV -j ACCEPT".
if [ -n "$PREFIX" ] && ip6tables -nL FORWARD_IPV6_PREFIX >/dev/null 2>&1; then
  PAT="-s $PREFIX -i $LAN_DEV -j ACCEPT"
  N=$(ip6tables -S FORWARD_IPV6_PREFIX 2>/dev/null | grep -c -e "$PAT")
  if [ "$N" -eq 0 ]; then
    ip6tables -I FORWARD_IPV6_PREFIX 1 -i "$LAN_DEV" -s "$PREFIX" -j ACCEPT 2>/dev/null \
      && log "accepted LAN prefix $PREFIX in FORWARD_IPV6_PREFIX"
  elif [ "$N" -gt 1 ]; then
    i=1
    while [ "$i" -lt "$N" ]; do
      ip6tables -D FORWARD_IPV6_PREFIX -i "$LAN_DEV" -s "$PREFIX" -j ACCEPT 2>/dev/null || break
      i=$((i + 1))
    done
    log "removed $((N - 1)) duplicate prefix ACCEPT rule(s) for $PREFIX"
  fi
fi

# --- 4. Router advertisement for the same /64 ---------------------------
RDNSS=$(ip -6 addr show dev "$LAN_DEV" scope link 2>/dev/null \
  | awk '/inet6 fe80/{print $2}' | cut -d/ -f1 | head -n1)
[ -n "$RDNSS" ] || RDNSS="fe80::1"

start_radvd() {
  [ -n "$(pidof ndk_radvd)" ] && return 0
  [ -x /sbin/ndk_radvd ] || return 0
  # A pidfile left behind by a crashed instance makes the daemon exit.
  if [ -f /var/run/radvd.pid ]; then
    _op=$(cat /var/run/radvd.pid 2>/dev/null)
    [ -n "$_op" ] && [ -d "/proc/$_op" ] || rm -f /var/run/radvd.pid
  fi
  /sbin/ndk_radvd -C "$RADVD_CONF" -m stderr >/dev/null 2>&1 &
  log "started ndk_radvd"
}

TMP="/etc/radvd.conf.vowifi.$$"
{
  echo "interface $LAN_DEV"
  echo "{"
  echo "    AdvSendAdvert on;"
  echo "    AdvManagedFlag off;"
  echo "    AdvOtherConfigFlag on;"
  echo "    AdvDefaultPreference medium;"
  echo "    AdvDefaultLifetime 1800;"
  echo "    MinRtrAdvInterval 30;"
  echo "    MaxRtrAdvInterval 100;"
  if [ -n "$PREFIX" ]; then
    echo ""
    echo "    prefix $PREFIX"
    echo "    {"
    echo "        AdvOnLink on;"
    echo "        AdvAutonomous on;"
    echo "        AdvRouterAddr off;"
    echo "        AdvValidLifetime 86400;"
    echo "        AdvPreferredLifetime 14400;"
    echo "    };"
    # Deprecate recently-seen older prefixes so clients stop sourcing from
    # addresses the ISP no longer routes (preferred lifetime 0 = deprecated).
    if [ -f "$PREFIX_STATE" ]; then
      while read -r OP OTS; do
        [ -n "$OP" ] || continue
        case "$OP" in [23]*::/64) ;; *) continue ;; esac
        [ "$OP" = "$PREFIX" ] && continue
        [ -n "$OTS" ] || OTS=0
        [ $((NOW - OTS)) -gt "$PREFIX_RETENTION" ] && continue
        echo ""
        echo "    prefix $OP"
        echo "    {"
        echo "        AdvOnLink on;"
        echo "        AdvAutonomous on;"
        echo "        AdvRouterAddr off;"
        echo "        AdvValidLifetime 86400;"
        echo "        AdvPreferredLifetime 0;"
        echo "    };"
      done < "$PREFIX_STATE"
    fi
  fi
  echo ""
  echo "    RDNSS $RDNSS"
  echo "    {"
  echo "        AdvRDNSSLifetime 600;"
  echo "    };"
  echo "};"
} > "$TMP"

if [ -z "$PREFIX" ] && grep -q '^[[:space:]]*prefix ' "$RADVD_CONF" 2>/dev/null; then
  # Transient prefix loss (DHCPv6 renewal or rotation). Keep advertising the
  # last known prefix instead of tearing IPv6 down for every client.
  rm -f "$TMP"
  start_radvd
  log "no global prefix yet; keeping existing radvd config"
elif ! cmp -s "$TMP" "$RADVD_CONF"; then
  cp -f "$RADVD_CONF" "$RADVD_CONF.bak" 2>/dev/null || true
  mv -f "$TMP" "$RADVD_CONF"
  if [ -n "$(pidof ndk_radvd)" ]; then
    kill -HUP $(pidof ndk_radvd) 2>/dev/null || true
  else
    start_radvd
  fi
  log "radvd updated prefix=${PREFIX:-none} rdnss=$RDNSS"
else
  rm -f "$TMP"
  start_radvd
fi

# --- 5. Proxy NDP + /128 return routes for LAN global addresses ---------
if [ -n "$NET" ]; then
  OWN=$(ip -6 addr show 2>/dev/null | awk '/inet6/{print $2}' | cut -d/ -f1)
  {
    # Clients present in the neighbour table.
    ip -6 neigh show dev "$LAN_DEV" 2>/dev/null | while read -r addr rest; do
      case "$addr" in ${NET}:*) ;; *) continue ;; esac
      case "$rest" in *lladdr*) ;; *) continue ;; esac
      echo "$addr"
    done
    # Clients that only appear as conntrack sources. Phones behind a mesh
    # node often never enter the gateway's neighbour table, so a neighbour
    # scan alone leaves them without a proxy NDP entry and /128 return
    # route; upstream then drops every reply addressed to them.
    if command -v conntrack >/dev/null 2>&1; then
      conntrack -L -f ipv6 2>/dev/null \
        | grep -oE "src=${NET}:[0-9a-fA-F:]+" | sed 's/^src=//'
    fi
  } | sort -u | while read -r addr; do
    [ -n "$addr" ] || continue
    echo "$OWN" | grep -qx "$addr" && continue
    ip -6 neigh replace proxy "$addr" dev "$WAN_DEV" 2>/dev/null || true
    ip -6 route replace "$addr/128" dev "$LAN_DEV" 2>/dev/null || true
  done

  # prune proxy entries that belong to a previous global prefix
  ip -6 neigh show proxy dev "$WAN_DEV" 2>/dev/null | while read -r addr rest; do
    case "$addr" in fe80:*|fd*|fc*) continue ;; esac
    case "$addr" in ${NET}:*) ;; *)
      ip -6 neigh del proxy "$addr" dev "$WAN_DEV" 2>/dev/null || true
      ip -6 route del "$addr/128" dev "$LAN_DEV" 2>/dev/null || true
      log "pruned stale proxy $addr"
      ;;
    esac
  done

  # prune orphan /128 return routes (host routes print without the /128)
  ip -6 route show dev "$LAN_DEV" 2>/dev/null | while read -r rt rest; do
    case "$rt" in */*) continue ;; esac
    case "$rt" in ${NET}:*) continue ;; esac
    ip -6 route del "$rt" dev "$LAN_DEV" 2>/dev/null \
      && log "pruned stale route $rt"
  done
fi

# --- 6. Force client DNS to the router (DNS64/NAT64 AAAA answers) -------
# Self-healing: keep exactly one tcp and one udp DNAT rule.
LAN_IP=$(ip -4 addr show dev "$LAN_DEV" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)
if [ -n "$LAN_IP" ] && iptables -t nat -nL PREROUTING >/dev/null 2>&1; then
  for proto in tcp udp; do
    PAT="! -d $LAN_IP/32 -i $LAN_DEV -p $proto -m $proto --dport 53 -j DNAT --to-destination $LAN_IP"
    N=$(iptables -t nat -S PREROUTING 2>/dev/null | grep -c -e "$PAT")
    if [ "$N" -eq 0 ]; then
      iptables -t nat -I PREROUTING 1 -i "$LAN_DEV" ! -d "$LAN_IP/32" -p "$proto" --dport 53 -j DNAT --to-destination "$LAN_IP" 2>/dev/null \
        && log "added DNS DNAT $proto -> $LAN_IP"
    elif [ "$N" -gt 1 ]; then
      i=1
      while [ "$i" -lt "$N" ]; do
        iptables -t nat -D PREROUTING -i "$LAN_DEV" ! -d "$LAN_IP/32" -p "$proto" --dport 53 -j DNAT --to-destination "$LAN_IP" 2>/dev/null || break
        i=$((i + 1))
      done
      log "removed $((N - 1)) duplicate DNS DNAT $proto rule(s) -> $LAN_IP"
    fi
  done
fi

# --- 7. Keep the resolver on the upstream DNS64 server ------------------
# Nokia's app daemon rewrites /etc/dns_resolv_ipv4*.conf, /etc/resolv.conf,
# the secure-DNS file and the global proxy file on WAN events (renewal,
# prefix rotation). That silently replaces the DNS64 resolver with a plain
# one, so the phone stops getting AAAA records for the ePDG and falls back
# to the dead IPv4 path. Re-assert the upstream resolver on every pass; it
# is a no-op when the files already match.
DNS64_UPSTREAM=""
if [ -r /tmp/resolv.conf.auto ]; then
  DNS64_UPSTREAM=$(awk '/^[[:space:]]*nameserver[[:space:]]/{print $2; exit}' /tmp/resolv.conf.auto)
fi
case "$DNS64_UPSTREAM" in
  ""|127.*|0.0.0.0|::1) DNS64_UPSTREAM="" ;;
esac
if [ -n "$DNS64_UPSTREAM" ] && command -v nslookup >/dev/null 2>&1; then
  # Switch only when the candidate actually synthesises AAAA (DNS64).
  nslookup -type=AAAA ipv4only.arpa "$DNS64_UPSTREAM" 2>/dev/null \
    | grep -q '64:ff9b::' || DNS64_UPSTREAM=""
fi
if [ -n "$DNS64_UPSTREAM" ]; then
  DNS_BAK="/etc/vowifi-ipv6.dns.bak"
  mkdir -p "$DNS_BAK" 2>/dev/null || true
  DNS_CHANGED=0
  for f in /etc/dns_resolv_ipv4.conf /etc/dns_resolv_ipv4_hsi.conf \
           /etc/dns_resolv_ipv4_iptv.conf /etc/resolv.conf; do
    [ -f "$f" ] || continue
    [ -f "$DNS_BAK/$(basename "$f")" ] || cp -f "$f" "$DNS_BAK/$(basename "$f")" 2>/dev/null || true
    if [ "$(cat "$f" 2>/dev/null)" != "nameserver $DNS64_UPSTREAM" ]; then
      printf 'nameserver %s\n' "$DNS64_UPSTREAM" > "$f" 2>/dev/null && DNS_CHANGED=1
    fi
  done
  f=/etc/configs/securedns_resolv_ipv4.conf
  if [ -f "$f" ]; then
    [ -f "$DNS_BAK/$(basename "$f")" ] || cp -f "$f" "$DNS_BAK/$(basename "$f")" 2>/dev/null || true
    if [ "$(cat "$f" 2>/dev/null)" != "$DNS64_UPSTREAM" ]; then
      printf '%s' "$DNS64_UPSTREAM" > "$f" 2>/dev/null && DNS_CHANGED=1
    fi
  fi
  f=/configs/etc/resolv_global_v4_proxy.conf
  if [ -f "$f" ]; then
    [ -f "$DNS_BAK/$(basename "$f")" ] || cp -f "$f" "$DNS_BAK/$(basename "$f")" 2>/dev/null || true
    if [ "$(cat "$f" 2>/dev/null)" != "$DNS64_UPSTREAM|" ]; then
      printf '%s|\n' "$DNS64_UPSTREAM" > "$f" 2>/dev/null && DNS_CHANGED=1
    fi
  fi
  if [ "$DNS_CHANGED" -eq 1 ]; then
    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
    log "resolver -> $DNS64_UPSTREAM (DNS64)"
  fi
fi

# --- 8. Optional ePDG AAAA override -------------------------------------
# Some carriers publish a native-IPv6 ePDG that is only reachable from their
# own mobile network, while a NAT64 ePDG works from fixed broadband. If the
# phone picks the native address, the IPsec IKE exchange succeeds but ESP
# never returns, so IMS registration fails and the Wi-Fi Calling icon never
# appears. Pin the hostname to the working NAT64 address instead.
#
# Configure in /etc/vowifi-ipv6.conf:
#   EPDG_OVERRIDES="070=64:ff9b::312c:befd;404:020=64:ff9b::cb58:554"
# Key format: "mnc=addr" (uses EPDG_MCC) or "mcc:mnc=addr" (explicit MCC).
# The override is written to dnsmasq's conf-dir and to a managed block in
# /etc/dnsmasq.ndk.conf (persistent, so it is active immediately after a
# reboot, before the watchdog starts). dnsmasq is restarted only when the
# content changes. The block is removed when EPDG_OVERRIDES is empty.
EPDG_MCC="${EPDG_MCC:-405}"
EPDG_DIR=/tmp/dnsmasq.ndk.d
EPDG_FILE="$EPDG_DIR/zz-vowifi-epdg.conf"
EPDG_PERSIST=/etc/dnsmasq.ndk.conf
EPDG_CHANGED=0
EPDG_LINES=""
if [ -n "${EPDG_OVERRIDES:-}" ]; then
  OLDIFS=$IFS
  IFS=';'
  for pair in $EPDG_OVERRIDES; do
    key=${pair%%=*}
    addr=${pair#*=}
    [ -n "$key" ] && [ -n "$addr" ] || continue
    case "$key" in
      *:*) mcc=${key%%:*}; mnc=${key#*:} ;;
      *)   mcc=$EPDG_MCC;   mnc=$key ;;
    esac
    [ -n "$mcc" ] && [ -n "$mnc" ] || continue
    case "$mcc$mnc" in *[!0-9]*) continue ;; esac
    EPDG_LINES="${EPDG_LINES}address=/epdg.epc.mnc${mnc}.mcc${mcc}.pub.3gppnetwork.org/${addr}
"
  done
  IFS=$OLDIFS
fi
if [ -n "$EPDG_LINES" ] && [ -d /var/etc ]; then
  mkdir -p "$EPDG_DIR" 2>/dev/null || true
  TMPE="$EPDG_FILE.$$"
  printf '%s' "$EPDG_LINES" > "$TMPE"
  if ! cmp -s "$TMPE" "$EPDG_FILE" 2>/dev/null; then
    mv -f "$TMPE" "$EPDG_FILE" 2>/dev/null || rm -f "$TMPE"
    EPDG_CHANGED=1
  else
    rm -f "$TMPE"
  fi
  if [ -f "$EPDG_PERSIST" ]; then
    PERSIST_TMP="$EPDG_PERSIST.$$"
    awk '
      /^# BEGIN vowifi-epdg$/ { skip = 1; next }
      /^# END vowifi-epdg$/ { skip = 0; next }
      !skip { print }
    ' "$EPDG_PERSIST" > "$PERSIST_TMP"
    printf '# BEGIN vowifi-epdg\n%s# END vowifi-epdg\n' "$EPDG_LINES" >> "$PERSIST_TMP"
    if ! cmp -s "$PERSIST_TMP" "$EPDG_PERSIST" 2>/dev/null; then
      cp -f "$EPDG_PERSIST" "$EPDG_PERSIST.bak" 2>/dev/null || true
      mv -f "$PERSIST_TMP" "$EPDG_PERSIST" 2>/dev/null || rm -f "$PERSIST_TMP"
      EPDG_CHANGED=1
    else
      rm -f "$PERSIST_TMP"
    fi
  fi
fi
if [ "$EPDG_CHANGED" -eq 1 ]; then
  /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
  log "ePDG override installed ($EPDG_OVERRIDES)"
elif [ -z "${EPDG_OVERRIDES:-}" ]; then
  EPDG_REMOVED=0
  if [ -f "$EPDG_FILE" ]; then
    rm -f "$EPDG_FILE"
    EPDG_REMOVED=1
  fi
  if [ -f "$EPDG_PERSIST" ] && grep -q '^# BEGIN vowifi-epdg$' "$EPDG_PERSIST" 2>/dev/null; then
    sed -i '/^# BEGIN vowifi-epdg$/,/^# END vowifi-epdg$/d' "$EPDG_PERSIST" 2>/dev/null || true
    EPDG_REMOVED=1
  fi
  if [ "$EPDG_REMOVED" -eq 1 ]; then
    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
    log "ePDG override removed (EPDG_OVERRIDES empty)"
  fi
fi

exit 0
RULES_EOF

echo "Installing /etc/vowifi-ipv6.sh ..."
cat > /etc/vowifi-ipv6.sh <<'WATCH_EOF'
#!/bin/sh
# /etc/vowifi-ipv6.sh - watchdog for VoWiFi IPv6 passthrough
LOG="/tmp/vowifi-ipv6.log"
RULES="/etc/vowifi-ipv6-rules.sh"

echo "$(date '+%Y-%m-%d %H:%M:%S') watchdog start (pid $$)" >> "$LOG"
while true; do
  [ -f "$RULES" ] && sh "$RULES" >/dev/null 2>&1
  sleep 5
done
WATCH_EOF

echo "Installing /etc/init.d/vowifi-ipv6 ..."
cat > /etc/init.d/vowifi-ipv6 <<'INIT_EOF'
#!/bin/sh /etc/rc.common
# VoWiFi IPv6 passthrough watchdog (Nokia AAP321NK / OpenWrt 19.07)
START=99
STOP=10
USE_PROCD=1

start_service() {
	procd_open_instance
	procd_set_param command /bin/sh /etc/vowifi-ipv6.sh
	procd_set_param respawn 3600 5 0
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_close_instance
}
INIT_EOF

chmod +x /etc/vowifi-ipv6-rules.sh /etc/vowifi-ipv6.sh /etc/init.d/vowifi-ipv6

if ! grep -q '^# VoWiFi IPv6 passthrough$' /etc/sysctl.conf 2>/dev/null; then
cat >> /etc/sysctl.conf <<'SYSCTL_EOF'

# VoWiFi IPv6 passthrough
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.default.forwarding=1
net.ipv6.conf.eth0.forwarding=1
net.ipv6.conf.all.proxy_ndp=1
net.ipv6.conf.eth0.proxy_ndp=1
SYSCTL_EOF
fi

if ! grep -q 'vowifi-ipv6-rules' /etc/firewall.user 2>/dev/null; then
cat >> /etc/firewall.user <<'FW_EOF'

# VoWiFi IPv6 passthrough (dynamic prefix; idempotent)
if [ -x /etc/vowifi-ipv6-rules.sh ]; then sh /etc/vowifi-ipv6-rules.sh; fi
FW_EOF
fi

echo "Applying rules once ..."
sh /etc/vowifi-ipv6-rules.sh

echo "Enabling service ..."
/etc/init.d/vowifi-ipv6 enable
/etc/init.d/vowifi-ipv6 start

sleep 3
echo
echo "=== state ==="
echo "WAN prefix: ${PREFIX:-not detected}"
echo "--- service ---"
ps w | grep '[v]owifi-ipv6\.sh' || echo "not running (check /tmp/vowifi-ipv6.log)"
echo "--- rc.d ---"
ls -l /etc/rc.d/*vowifi* 2>/dev/null || echo "not enabled"
echo "--- prefix policy ---"
ip6tables -S FORWARD_IPV6_PREFIX 2>/dev/null | head
echo "--- DNS DNAT ---"
iptables -t nat -S PREROUTING 2>/dev/null | grep -- '--dport 53' || echo "not installed"
echo "--- proxy NDP ---"
ip -6 neigh show proxy 2>/dev/null || true
echo "--- log ---"
tail -10 /tmp/vowifi-ipv6.log 2>/dev/null || true

echo
echo "Next: toggle Wi-Fi Calling off/on or airplane mode on/off, then verify:"
echo "  conntrack -L | grep -E 'dport=4500|proto=50'"
echo "Rollback: sh 08-vowifi-ipv6-rollback.sh"
