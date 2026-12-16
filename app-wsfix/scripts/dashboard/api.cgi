#!/bin/sh
# wsfix dashboard API.
#
# Served by the stock lighttpd from /webs/wsfix/api.cgi.  The vendor CGI
# wrapper runs .cgi files with euid 0, so this script can call cfgcli and
# wlanconfig.  It never changes configuration unless the request is an
# authenticated block/unblock AND /configs/wsfix/dashboard.block_enable exists.
#
# GET api.cgi?action=clients
# GET api.cgi?action=auth
# GET api.cgi?action=block&mac=aa:bb:cc:dd:ee:ff
# GET api.cgi?action=unblock&mac=aa:bb:cc:dd:ee:ff

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

BASE_CFG="InternetGatewayDevice.LANDevice.1"
WLAN_BASE="$BASE_CFG.WLANConfiguration"
HOST_BASE="$BASE_CFG.Hosts"

WLANS_CACHE=/tmp/wsfix_wlans.tsv
WLANS_TS=/tmp/wsfix_wlans.ts
HOSTS_CACHE=/tmp/wsfix_hosts.tsv
HOSTS_TS=/tmp/wsfix_hosts.ts
IFACE_CACHE=/tmp/wsfix_ifaces.tsv
IFACE_TS=/tmp/wsfix_ifaces.ts
MESH_CACHE=/tmp/wsfix_mesh.tsv
MESH_TS=/tmp/wsfix_mesh.ts
MESH_BH=/tmp/wsfix_mesh_bh.tsv
MESH_AP=/tmp/wsfix_mesh_ap.tsv
MESH_BAND=/tmp/wsfix_mesh_band.tsv
MESH_BSS=/tmp/wsfix_mesh_bss.tsv
NODES_CACHE=/tmp/wsfix_nodes.tsv
NODE_TEMP=/tmp/wsfix_node_temp.tsv
NODE_STATS=/tmp/wsfix_node_stats.tsv
STA_CACHE=/tmp/wsfix_sta.tsv
STA_TS=/tmp/wsfix_sta.ts
STA_JSON=/tmp/wsfix_ecd_aps.json
ROWS=/tmp/wsfix_rows.$$
SEEN=/tmp/wsfix_seen.$$
BLOCKED=/tmp/wsfix_blocked.$$

cleanup() {
    rm -f "$ROWS" "$SEEN" "$BLOCKED" "$MESH_CACHE.$$" "$MESH_BH.$$" "$MESH_AP.$$" "$MESH_BAND.$$" "$MESH_BSS.$$" "$NODES_CACHE.$$" "$STA_CACHE.$$" "$STA_JSON.$$"
}
trap cleanup EXIT

# CGI response header.  lighttpd rejects script output without headers (500),
# so emit the JSON content type before any body is produced.
printf 'Content-Type: application/json\r\nCache-Control: no-store\r\nX-Robots-Tag: noindex, nofollow, noarchive\r\n\r\n'

json_escape() {
    case "$1" in
        *'"'*|*\\*)
            printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
            ;;
        *)
            printf '%s' "$1"
            ;;
    esac
}

url_decode() {
    printf '%s' "$1" | sed 's/%3A/:/g; s/%3a/:/g; s/%2F/\//g; s/%20/ /g'
}

param() {
    printf '%s' "$QUERY_STRING" | tr '&' '\n' | sed -n "s/^$1=//p" | head -n 1
}

cfgval() {
    cfgcli -g "$1" 2>/dev/null | sed 's/^[^=]*=//' | head -n 1
}

stale() {
    # stale <timestamp-file> <ttl-seconds> -> 0 when it must be rebuilt
    [ -f "$1" ] || return 0
    now=$(date +%s)
    then=$(cat "$1" 2>/dev/null)
    case "$then" in ''|*[!0-9]*) return 0 ;; esac
    [ $((now - then)) -ge "$2" ]
}

build_wlans() {
    tmp="$WLANS_CACHE.$$"
    : > "$tmp"
    n=$(cfgval "$BASE_CFG.LANWLANConfigurationNumberOfEntries")
    case "$n" in ''|*[!0-9]*) n=8 ;; esac
    i=1
    while [ "$i" -le "$n" ]; do
        out=$(cfgcli -G "$WLAN_BASE.$i." 2>/dev/null)
        ssid=$(printf '%s\n' "$out" | sed -n 's/^ *SSID = //p' | head -n 1)
        ch=$(printf '%s\n' "$out" | sed -n 's/^ *Channel = //p' | head -n 1)
        std=$(printf '%s\n' "$out" | sed -n 's/^ *Standard = //p' | head -n 1)
        en=$(printf '%s\n' "$out" | sed -n 's/^ *MACAddressControlEnabled = //p' | head -n 1)
        mode=$(printf '%s\n' "$out" | sed -n 's/^ *X_ALU-COM_MACAddressControlMode = //p' | head -n 1)
        den=$(printf '%s\n' "$out" | sed -n 's/^ *X_ALU-COM_DeniedMACAddresses = //p' | head -n 1)
        allowed=$(printf '%s\n' "$out" | sed -n 's/^ *AllowedMACAddresses = //p' | head -n 1)
        band=$(printf '%s\n' "$out" | sed -n 's/^ *X_ASB_COM_OperatingFrequencyBand = //p' | head -n 1)
        [ -n "$ssid" ] || ssid="-"
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$i" "$ssid" "$ch" "$std" "$en" "$mode" "$den" "$allowed" "$band" >> "$tmp"
        i=$((i + 1))
    done
    mv -f "$tmp" "$WLANS_CACHE"
    date +%s > "$WLANS_TS"
}

build_hosts() {
    tmp="$HOSTS_CACHE.$$"
    : > "$tmp"
    n=$(cfgval "$HOST_BASE.HostNumberOfEntries")
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    i=1
    while [ "$i" -le "$n" ]; do
        out=$(cfgcli -G "$HOST_BASE.Host.$i." 2>/dev/null)
        active=$(printf '%s\n' "$out" | sed -n 's/^ *Active = //p' | head -n 1)
        host=$(printf '%s\n' "$out" | sed -n 's/^ *HostName = //p' | head -n 1)
        ip=$(printf '%s\n' "$out" | sed -n 's/^ *IPAddress = //p' | head -n 1)
        mac=$(printf '%s\n' "$out" | sed -n 's/^ *MACAddress = //p' | head -n 1)
        itype=$(printf '%s\n' "$out" | sed -n 's/^ *InterfaceType = //p' | head -n 1)
        l2=$(printf '%s\n' "$out" | sed -n 's/^ *Layer2Interface = //p' | head -n 1)
        wlid=""
        case "$l2" in
            *WLANConfiguration.*) wlid=${l2##*.} ;;
        esac
        if [ -n "$mac" ]; then
            mac=$(printf '%s' "$mac" | tr 'A-F' 'a-f')
            [ -n "$host" ] || host="-"
            [ -n "$ip" ] || ip="-"
            [ -n "$active" ] || active="false"
            host=$(printf '%s' "$host" | tr '|' '/')
            printf '%s|%s|%s|%s|%s|%s\n' "$mac" "$host" "$ip" "$active" "$wlid" "$itype" >> "$tmp"
        fi
        i=$((i + 1))
    done
    mv -f "$tmp" "$HOSTS_CACHE"
    date +%s > "$HOSTS_TS"
}

build_ifaces() {
    tmp="$IFACE_CACHE.$$"
    : > "$tmp"
    iw dev 2>/dev/null | awk '
        /^[[:space:]]*Interface / {
            if (iface != "") print iface "|" ssid "|" ch "|" width
            iface=$2; ssid="-"; ch=""; width=""
        }
        /^[[:space:]]*ssid / { ssid=$2 }
        /^[[:space:]]*channel / {
            ch=$2
            for (i=1; i<=NF; i++) if ($i == "width:") width=$(i+1)
        }
        END { if (iface != "") print iface "|" ssid "|" ch "|" width }
    ' >> "$tmp"
    mv -f "$tmp" "$IFACE_CACHE"
    date +%s > "$IFACE_TS"
}

# Aggregate per-client data.  The primary source is the EasyMesh controller's
# /debug/aps (already fetched by build_sta into $STA_JSON): it lists every
# agent's BSSes, the STA MACs on each BSS, and per-STA metrics.  That data is
# live, whereas /tmp/mesh_nwa_info.json is only refreshed by the vendor mesh
# stack on some events and can be hours old - and then it still carries the old
# MAC of a phone that rotated its private address.  The nwa snapshot is kept as
# a fallback and for the mesh-node identities.
#
# Output columns: mac|rssi|ssid|bssid|txkbps|rxkbps|txbytes|rxbytes|fastft|seen
build_mesh() {
    tmp="$MESH_CACHE.$$"
    bhtmp="$MESH_BH.$$"
    aptmp="$MESH_AP.$$"
    bandtmp="$MESH_BAND.$$"
    bssclients="$MESH_BSS.$$"
    : > "$tmp"
    : > "$bhtmp"
    : > "$aptmp"
    : > "$bandtmp"
    : > "$bssclients"

    # --- live path: EasyMesh controller -------------------------------------
    if [ -r "$STA_JSON" ] && [ -r "$STA_CACHE" ]; then
        # bssid -> band, from the radio that owns each BSS
        jsonfilter -i "$STA_JSON" -e '@.aps[*].radios[*]' 2>/dev/null |
        while IFS= read -r rline; do
            b6=$(printf '%s\n' "$rline" | sed -n 's/.*"band-type-6g"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
            b5=$(printf '%s\n' "$rline" | sed -n 's/.*"band-type-5g"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
            cbw=$(printf '%s\n' "$rline" | sed -n 's/.*"current-bw"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
            if [ -n "$b6" ]; then band="6 GHz"
            elif [ -n "$b5" ]; then band="5 GHz"
            else band="2.4 GHz"
            fi
            printf '%s\n' "$rline" | tr ',' '\n' |
                sed -n 's/.*"bssid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
                tr 'A-F' 'a-f' | tr '-' ':' |
                awk -v B="$band" -v W="$cbw" '{ print $0 "|" B "|" W }'
        done | sort -u > "$bandtmp"

        # mac -> ssid/bssid membership, from each BSS's sta-list
        jsonfilter -i "$STA_JSON" -e '@.aps[*].radios[*]["bss-list"][*]' 2>/dev/null |
        while IFS= read -r bline; do
            ssid=$(printf '%s\n' "$bline" | sed -n 's/.*"ssid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
            bssid=$(printf '%s\n' "$bline" | sed -n 's/.*"bssid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 | tr 'A-F' 'a-f' | tr '-' ':')
            printf '%s\n' "$bline" |
                sed -n 's/.*"sta-list"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p' |
                tr ',' '\n' | tr -d ' "' | tr 'A-F' 'a-f' | tr '-' ':' |
                grep -E '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$' |
                awk -v S="$ssid" -v B="$bssid" '{ print $0 "|" S "|" B }'
        done > "$bssclients"

        # join the per-STA metrics with the BSS membership
        awk -F'|' '
            NR==FNR {
                mbw[$1] = 1
                mtb[$1] = $6; mrb[$1] = $7; mdl[$1] = $8; mul[$1] = $9; mrssi[$1] = $10
                if ($5 == "true") bh[$1] = 1
                next
            }
            {
                mac = $1
                if (!(mac in mbw)) next
                print mac "|" mrssi[mac] "|" $2 "|" $3 "|" mdl[mac] "|" mul[mac] "|" mtb[mac] "|" mrb[mac] "|false|0"
            }' "$STA_CACHE" "$bssclients" |
        sort -u | awk -F'|' '!seen[$1]++' > "$tmp"

        awk -F'|' '$5 == "true" { print $1 }' "$STA_CACHE" >> "$bhtmp"
    fi

    # --- fallback + mesh-node identities: nwa snapshot ---------------------
    if [ -r /tmp/mesh_nwa_info.json ]; then
        if [ ! -s "$tmp" ]; then
            if [ ! -s "$bandtmp" ]; then
                jsonfilter -i /tmp/mesh_nwa_info.json \
                    -e '@.aps[*][*].radios[*]' 2>/dev/null |
                while IFS= read -r rline; do
                    medium=$(printf '%s\n' "$rline" | sed -n 's/.*"medium"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
                    case "$medium" in
                        wifi-24*|*24g*) band="2.4 GHz" ;;
                        wifi-5*|*5g*)   band="5 GHz" ;;
                        wifi-6*|*6g*)   band="6 GHz" ;;
                        *)              band="" ;;
                    esac
                    [ -n "$band" ] || continue
                    printf '%s\n' "$rline" | sed 's/[[:space:]]//g' | awk -v BAND="$band" '{
                        n = split($0, a, "\"bssid\":\"")
                        for (i = 2; i <= n; i++) {
                            x = a[i]
                            sub(/".*/, "", x)
                            if (x != "") {
                                gsub(/-/, ":", x)
                                print tolower(x) "|" BAND "|"
                            }
                        }
                    }'
                done > "$bandtmp"
            fi

            jsonfilter -i /tmp/mesh_nwa_info.json \
                -e '@.aps[*][*].radios[*].ssids[*]' 2>/dev/null |
            while IFS= read -r line; do
                ssid=$(printf '%s\n' "$line" | sed -n 's/.*"ssid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
                bssid=$(printf '%s\n' "$line" | sed -n 's/.*"bssid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 | tr 'A-F' 'a-f' | tr '-' ':')
                printf '%s\n' "$line" | sed 's/[[:space:]]//g' | awk -v S="$ssid" -v B="$bssid" '
                    function grab(s, key,   re, v) {
                        re = "\"" key "\":"
                        if (match(s, re "(-?[0-9]+|true|false|\"[^\"]*\")")) {
                            v = substr(s, RSTART + length(re), RLENGTH - length(re))
                            return v
                        }
                        return ""
                    }
                    {
                        n = split($0, a, "\"mac-address\":\"")
                        for (i = 2; i <= n; i++) {
                            mac = a[i]
                            sub(/".*/, "", mac)
                            if (mac == "") continue
                            r = grab(a[i], "rssi-dbm")
                            if (r == "") continue
                            gsub(/-/, ":", mac)
                            printf "%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n", tolower(mac), r, S, B,
                                grab(a[i], "data-rate-tx-kbps"), grab(a[i], "data-rate-rx-kbps"),
                                grab(a[i], "total-tx-bytes"), grab(a[i], "total-rx-bytes"),
                                grab(a[i], "capable-fast-bss-transition"), grab(a[i], "seconds-since-seen")
                        }
                    }'
            done > "$tmp"
        fi

        {
            jsonfilter -i /tmp/mesh_nwa_info.json -e '@.aps[*][*].links[*]["bssid"]' 2>/dev/null
            jsonfilter -i /tmp/mesh_nwa_info.json -e '@.aps[*][*].links[*]["remote-bssid"]' 2>/dev/null
            jsonfilter -i /tmp/mesh_nwa_info.json -e '@.aps[*][*]["backhaul-mac-address"]' 2>/dev/null
        } | tr 'A-F' 'a-f' | tr '-' ':' | grep -E '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$' | sort -u >> "$bhtmp"

        jsonfilter -i /tmp/mesh_nwa_info.json -e '@.aps[*][*]["mac-address"]' 2>/dev/null |
            tr 'A-F' 'a-f' | tr '-' ':' | grep -E '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$' | sort -u > "$aptmp"
    fi

    # --- mesh nodes themselves --------------------------------------------
    # The controller snapshot (MESH_CLIENT_DATA.json) is refresh-on-event by
    # the vendor mesh stack, so a node that is onboarded now shows up after the
    # next event without any config change here.  One line per AP:
    # mac|ip|hostname|online|backhaul-quality|uptime-sec
    nodetmp="$NODES_CACHE.$$"
    : > "$nodetmp"
    if [ -r /tmp/MESH_CLIENT_DATA.json ]; then
        jsonfilter -i /tmp/MESH_CLIENT_DATA.json -e '@.aps[*][*]' 2>/dev/null |
        awk '
            function grab(s, key,   re, v) {
                re = "\"" key "\":"
                if (match(s, re "(-?[0-9]+|true|false|\"[^\"]*\")")) {
                    v = substr(s, RSTART + length(re), RLENGTH - length(re))
                    gsub(/"/, "", v)
                    return v
                }
                return ""
            }
            {
                s = $0
                gsub(/[[:space:]]/, "", s)
                mac = grab(s, "mac-address")
                if (mac == "") next
                if (grab(s, "gateway") == "true") next
                gsub(/-/, ":", mac)
                mac = tolower(mac)
                if (mac !~ /^[0-9a-f][0-9a-f](:[0-9a-f][0-9a-f]){5}$/) next
                printf "%s|%s|%s|%s|%s|%s\n", mac, grab(s, "ip-address"),
                    grab(s, "hostname"), grab(s, "online"),
                    grab(s, "backhaul-quality"), grab(s, "uptime-sec")
            }' > "$nodetmp"
    fi

    # Union with the live controller AP list.  The snapshot above is the only
    # place with IP + online state, but /debug/aps is refreshed every 20 s and
    # already lists each agent's serial, so use it so an agent that has *just*
    # joined is visible even before the vendor snapshot catches up.  Pseudo APs
    # have no serial; the gateway shares the br-lan MAC.
    if [ -r "$STA_JSON" ]; then
        gwmac=$(tr 'A-F' 'a-f' < /sys/class/net/br-lan/address 2>/dev/null)
        jsonfilter -i "$STA_JSON" -e '@.aps[*]' 2>/dev/null |
        awk '
            function grab(s, key,   re, v) {
                re = "\"" key "\":"
                if (match(s, re "(-?[0-9]+|true|false|\"[^\"]*\")")) {
                    v = substr(s, RSTART + length(re), RLENGTH - length(re))
                    gsub(/"/, "", v)
                    return v
                }
                return ""
            }
            {
                s = $0
                gsub(/[[:space:]]/, "", s)
                mac = grab(s, "mac")
                if (mac == "") next
                if (grab(s, "serial-number") == "") next
                gsub(/-/, ":", mac)
                print tolower(mac)
            }' |
        while IFS= read -r nmac; do
            [ -n "$nmac" ] || continue
            [ "$nmac" = "$gwmac" ] && continue
            grep -q "^$nmac|" "$nodetmp" 2>/dev/null && continue
            printf '%s|%s|%s|%s|%s|%s\n' "$nmac" "-" "mesh node" "true" "-" "-" >> "$nodetmp"
        done
    fi

    sort -u "$bhtmp" > "$bhtmp.s" && mv -f "$bhtmp.s" "$bhtmp"
    mv -f "$tmp" "$MESH_CACHE"
    mv -f "$bhtmp" "$MESH_BH"
    mv -f "$aptmp" "$MESH_AP"
    mv -f "$bandtmp" "$MESH_BAND"
    mv -f "$nodetmp" "$NODES_CACHE"
    date +%s > "$MESH_TS"
}

mesh_lookup() {
    awk -F'|' -v m="$1" '$1 == m { print; exit }' "$MESH_CACHE" 2>/dev/null
}

mesh_band() {
    awk -F'|' -v b="$1" '$1 == b { print $2; exit }' "$MESH_BAND" 2>/dev/null
}

# Serving radio's operating bandwidth, from the same bssid -> radio map.
# Third column is the EasyMesh current-bw enum (1=20, 2=40, 3=80, 4=160).
mesh_width() {
    awk -F'|' -v b="$1" '$1 == b { print $3; exit }' "$MESH_BAND" 2>/dev/null
}

bw_mhz() {
    case "$1" in
        1) echo 20 ;;
        2) echo 40 ;;
        3) echo 80 ;;
        4) echo 160 ;;
        *) echo "" ;;
    esac
}

# kbps -> the same shape wlanconfig uses for TXRATE/RXRATE ("6M", "360M").
mesh_rate() {
    case "$1" in
        ''|*[!0-9]*|0) echo "-" ;;
        *)
            if [ "$1" -ge 1000 ]; then
                echo "$((($1 + 500) / 1000))M"
            else
                echo "${1}k"
            fi ;;
    esac
}

# Per-station metrics from the EasyMesh controller.  The local ecd daemon
# (127.0.0.1:18090) aggregates what every agent reports, so this is the only
# gateway-local source that knows a *mesh* client's bytes/rate/RSSI.  Note that
# its `max-bandwidth` field is NOT trustworthy for 11ax stations: an iPad Pro
# that the driver reports as HE160 still shows 80 here, so the dashboard does
# not use it for the width of mesh clients (it uses the serving radio width).
#
# /debug/aps is ~120 KB, so it is refreshed on a 20 s TTL and kept on tmpfs.
# Output columns: mac|bw|gen|streams|backhaul|txbytes|rxbytes|dl|ul|rssi|std
build_sta() {
    tmp="$STA_CACHE.$$"
    : > "$tmp"
    if wget -q -T 8 -O "$STA_JSON.$$" http://127.0.0.1:18090/debug/aps 2>/dev/null &&
       [ -s "$STA_JSON.$$" ]; then
        mv -f "$STA_JSON.$$" "$STA_JSON"
    fi
    rm -f "$STA_JSON.$$"
    if [ -r "$STA_JSON" ]; then
        jsonfilter -i "$STA_JSON" -e '@.sta[*]' 2>/dev/null |
        awk '
            function grab(s, key,   re, v) {
                re = "\"" key "\":"
                if (match(s, re "(-?[0-9]+|true|false|\"[^\"]*\")")) {
                    v = substr(s, RSTART + length(re), RLENGTH - length(re))
                    gsub(/"/, "", v)
                    return v
                }
                return ""
            }
            {
                s = $0
                gsub(/[[:space:]]/, "", s)
                n = split(s, a, "\"sta-mac\":\"")
                for (i = 2; i <= n; i++) {
                    mac = a[i]
                    sub(/".*/, "", mac)
                    if (mac == "") continue
                    gsub(/-/, ":", mac)
                    bw = grab(a[i], "max-bandwidth")
                    ax5 = grab(a[i], "dot11ax_5g_support")
                    ax24 = grab(a[i], "dot11ax_24g_support")
                    std = grab(a[i], "supported-standard")
                    txss = grab(a[i], "max-tx-spatial-streams")
                    rxss = grab(a[i], "max-rx-spatial-streams")
                    gen = ""
                    if (ax5 == "true" || ax24 == "true") gen = "11ax"
                    else if (std == "7") gen = "11ax"
                    else if (std == "4") gen = "11ac"
                    else if (std == "3") gen = "11n"
                    ss = txss
                    if (rxss + 0 > ss + 0) ss = rxss
                    printf "%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n", tolower(mac), bw, gen, ss,
                        grab(a[i], "backhaul-sta"), grab(a[i], "tx-bytes"), grab(a[i], "rx-bytes"),
                        grab(a[i], "last-dl-mac-datarate"), grab(a[i], "last-ul-mac-datarate"),
                        grab(a[i], "rssi"), std
                }
            }' > "$tmp"
    fi
    mv -f "$tmp" "$STA_CACHE"
    date +%s > "$STA_TS"
}

sta_lookup() {
    awk -F'|' -v m="$1" '$1 == m { print; exit }' "$STA_CACHE" 2>/dev/null
}

sta_width() {
    awk -F'|' -v m="$1" '$1 == m && $2 != "" { print $2; exit }' "$STA_CACHE" 2>/dev/null
}

sta_gen() {
    awk -F'|' -v m="$1" '$1 == m && $3 != "" { print $3; exit }' "$STA_CACHE" 2>/dev/null
}

# "11ax HE80" / "11ac VHT160" / "11n HT40" - the same shape the IDU/LuCI
# Associated Stations page uses.
sta_mode() {
    case "$1" in
        11ax) phy=HE ;;
        11ac) phy=VHT ;;
        11n)  phy=HT ;;
        *) return ;;
    esac
    case "$2" in
        ''|*[!0-9]*) return ;;
    esac
    printf '%s %s%s' "$1" "$phy" "$2"
}

# Width and mode for a client that is associated to a mesh point (so there is
# no local wlanconfig row for it).  The controller's per-STA max-bandwidth is
# wrong for 11ax Apple stations, and the firmware exposes no other per-STA
# width for mesh clients, so use the serving radio's operating width and cap it
# by the station's PHY generation (11n tops out at 40 MHz).  This mirrors the
# AP mode that LuCI shows in its wireless overview.
# $1 = sta mac, $2 = serving bssid -> prints "width|mode"
mesh_width_mode() {
    sw=$(sta_width "$1")
    sg=$(sta_gen "$1")
    rw=$(bw_mhz "$(mesh_width "$2")")
    width=""
    if [ -n "$rw" ]; then
        width=$rw
        case "$sg" in
            11n) [ "$width" -gt 40 ] 2>/dev/null && width=40 ;;
        esac
    elif [ -n "$sw" ]; then
        width=$sw
    fi
    mode=""
    if [ -n "$width" ] && [ -n "$sg" ]; then
        mode=$(sta_mode "$sg" "$width")
    fi
    printf '%s|%s' "$width" "$mode"
}

is_backhaul() {
    grep -qxF "$1" "$MESH_BH" 2>/dev/null
}

is_meshpoint() {
    grep -qxF "$1" "$MESH_AP" 2>/dev/null
}

# Per-node temperature is not exposed by the stock agents, so it is optional:
# a small poller can write "mac|temp-c|unix-ts" lines to $NODE_TEMP once SSH
# access to the nodes exists.  Rows whose sample is older than 3 minutes are
# ignored so a stale reading is never shown as live.
node_temp() {
    [ -r "$NODE_TEMP" ] || return 0
    now=$(date +%s)
    awk -F'|' -v m="$1" -v now="$now" '
        $1 == m && $2 ~ /^[0-9]+$/ && (now - $3) >= 0 && (now - $3) < 180 {
            print $2; exit
        }' "$NODE_TEMP" 2>/dev/null
}

# Node CPU temperature, RAM and load.  EasyMesh does not carry these counters,
# so node_temp_poll.sh asks each agent over SSH and writes
#   mac|cpu-c|mem-pct|mem-avail-mb|load1|unix-ts
# to $NODE_STATS.  A sample older than three minutes is ignored, so a node that
# dropped off the mesh shows "-" instead of a stale number.
# Prints: temp|mem_pct|load1|avail_mb  (empty fields when unknown)
node_stats() {
    now=$(date +%s)
    if [ -r "$NODE_STATS" ]; then
        s=$(awk -F'|' -v m="$1" -v now="$now" '
            $1 == m && $2 ~ /^[0-9]+$/ && (now - $6) >= 0 && (now - $6) < 180 {
                printf "%s|%s|%s|%s", $2, $3, $5, $4; exit
            }' "$NODE_STATS" 2>/dev/null)
        if [ -n "$s" ]; then
            printf '%s' "$s"
            return 0
        fi
    fi
    t=$(node_temp "$1")
    [ -n "$t" ] && printf '%s|||' "$t"
    return 0
}

# Live reachability from the kernel neighbour table.  Prints 0x2 (reachable),
# 0x0 (stale/incomplete) or nothing when the node is not in the table.
arp_state() {
    awk -v ip="$1" '$1 == ip { print $3; exit }' /proc/net/arp 2>/dev/null
}

arp_ip() {
    awk -v m="$1" 'tolower($4) == m { print $1; exit }' /proc/net/arp 2>/dev/null
}

json_system() {
    temp_c=0
    for z in /sys/class/thermal/thermal_zone*/temp; do
        [ -r "$z" ] || continue
        v=$(cat "$z" 2>/dev/null)
        case "$v" in ''|*[!0-9]*) continue ;; esac
        c=$((v / 1000))
        [ "$c" -gt "$temp_c" ] && temp_c=$c
    done

    mem_total=0
    mem_free=0
    mem_buffers=0
    mem_cached=0
    mem_sreclaim=0
    mem_avail=0
    while read -r key val _; do
        case "$key" in
            MemTotal:)      mem_total=$val ;;
            MemFree:)       mem_free=$val ;;
            Buffers:)       mem_buffers=$val ;;
            Cached:)        mem_cached=$val ;;
            SReclaimable:)  mem_sreclaim=$val ;;
            MemAvailable:)  mem_avail=$val ;;
        esac
    done < /proc/meminfo

    # Standard `free` accounting: used = total - free - buffers - cached -
    # reclaimable slab.  The dashboard used to subtract MemAvailable only,
    # which counts ~95 MB of unreclaimable kernel network slab as "used" and
    # made the number look like a constant 70%.
    mem_used=$((mem_total - mem_free - mem_buffers - mem_cached - mem_sreclaim))
    [ "$mem_used" -lt 0 ] && mem_used=0
    [ "$mem_avail" -gt 0 ] || mem_avail=$((mem_total - mem_used))
    if [ "$mem_total" -gt 0 ]; then
        mem_pct=$((mem_used * 100 / mem_total))
    else
        mem_pct=0
    fi

    set -- $(cat /proc/loadavg 2>/dev/null)
    load1=${1:-0}
    case "$load1" in ''|*[!0-9.]*) load1=0 ;; esac

    up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
    case "$up" in ''|*[!0-9]*) up=0 ;; esac

    printf '"system":{"temp_c":%d,"mem_total_kb":%d,"mem_free_kb":%d,"mem_avail_kb":%d,"mem_used_kb":%d,"mem_used_pct":%d,"mem_buffers_kb":%d,"mem_cached_kb":%d,"load1":%s,"uptime_s":%d}' \
        "$temp_c" "$mem_total" "$mem_free" "$mem_avail" "$mem_used" "$mem_pct" \
        "$mem_buffers" "$mem_cached" "$load1" "$up"
}

iface_info() {
    awk -F'|' -v i="$1" '$1 == i { print $2 "|" $3 "|" $4; exit }' "$IFACE_CACHE" 2>/dev/null
}

host_lookup() {
    awk -F'|' -v m="$1" '$1 == m { print $2 "|" $3 "|" $4 "|" $5; exit }' "$HOSTS_CACHE" 2>/dev/null
}

is_blocked() {
    grep -qxF "$1" "$BLOCKED" 2>/dev/null
}

mode_width() {
    case "$1" in
        *HE160*|*VHT160*|*160*) echo 160 ;;
        *HE80*|*VHT80*|*80*)    echo 80 ;;
        *HE40*|*VHT40*|*HT40*|*40*) echo 40 ;;
        *HE20*|*VHT20*|*HT20*|*20*) echo 20 ;;
        *) echo "" ;;
    esac
}

# Turn the driver's MODE token into the same label the mesh rows use, e.g.
# IEEE80211_MODE_11AXA_HE160 -> "11ax HE160".  This token is per-station, so the
# gateway radio can serve one client at HE160 and another at HE80.
mode_label() {
    t=${1#IEEE80211_MODE_}
    case "$t" in
        *HE160*)  echo "11ax HE160" ;;
        *HE80*)   echo "11ax HE80" ;;
        *HE40*)   echo "11ax HE40" ;;
        *HE20*)   echo "11ax HE20" ;;
        *VHT160*) echo "11ac VHT160" ;;
        *VHT80*)  echo "11ac VHT80" ;;
        *VHT40*)  echo "11ac VHT40" ;;
        *VHT20*)  echo "11ac VHT20" ;;
        *HT40*)   echo "11n HT40" ;;
        *HT20*)   echo "11n HT20" ;;
        *)        echo "$t" ;;
    esac
}

norm_band() {
    case "$1" in
        2.4*) echo "2.4 GHz" ;;
        5*)   echo "5 GHz" ;;
        *)
            case "$2" in
                ''|*[!0-9]*) echo "" ;;
                *) if [ "$2" -le 14 ]; then echo "2.4 GHz"; else echo "5 GHz"; fi ;;
            esac
            ;;
    esac
}

auth_ok() {
    case "$REMOTE_ADDR" in
        127.0.0.1|::1) return 0 ;;
    esac
    [ -n "$HTTP_COOKIE" ] || return 1
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
        -H "Cookie: $HTTP_COOKIE" \
        "http://127.0.0.1/macfilter_status_web_app.cgi")
    [ "$code" = "200" ]
}

ACTION=$(param action)
[ -n "$ACTION" ] || ACTION=clients
MAC=$(url_decode "$(param mac)")

stale "$HOSTS_TS" 30 && build_hosts
stale "$IFACE_TS" 60 && build_ifaces
# build_sta fetches /debug/aps and fills STA_CACHE; build_mesh joins that data
# with the live BSS membership, so it has to run second.
stale "$STA_TS" 20 && build_sta
stale "$MESH_TS" 10 && build_mesh

if [ "$ACTION" = "auth" ]; then
    if auth_ok; then printf '{"auth":true}\n'; else printf '{"auth":false}\n'; fi
    exit 0
fi

if [ "$ACTION" = "block" ] || [ "$ACTION" = "unblock" ]; then
    if ! auth_ok; then
        printf '{"ok":false,"reason":"auth"}\n'
        exit 0
    fi
    if [ ! -f /configs/wsfix/dashboard.block_enable ]; then
        printf '{"ok":false,"reason":"disabled"}\n'
        exit 0
    fi
    MAC=$(printf '%s' "$MAC" | tr 'A-F' 'a-f')
    case "$MAC" in
        [0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]) ;;
        *) printf '{"ok":false,"reason":"bad_mac"}\n'; exit 0 ;;
    esac

    ok=1
    n=$(cfgval "$BASE_CFG.LANWLANConfigurationNumberOfEntries")
    case "$n" in ''|*[!0-9]*) n=8 ;; esac
    i=1
    while [ "$i" -le "$n" ]; do
        base="$WLAN_BASE.$i"
        den=$(cfgval "$base.X_ALU-COM_DeniedMACAddresses")
        allowed=$(cfgval "$base.AllowedMACAddresses")
        mode=$(cfgval "$base.X_ALU-COM_MACAddressControlMode")

        # Do not destroy an existing allow-list policy.
        if [ "$mode" = "Allow" ] && [ -n "$allowed" ]; then
            i=$((i + 1))
            continue
        fi

        if [ "$ACTION" = "block" ]; then
            case ",$(printf '%s' "$den" | tr -d ' ')," in
                *",$MAC,"*) newden="$den" ;;
                *) if [ -n "$den" ]; then newden="$den,$MAC"; else newden="$MAC"; fi ;;
            esac
            cfgcli --from-web -s "$base." \
                "X_ALU-COM_DeniedMACAddresses=$newden;X_ALU-COM_MACAddressControlMode=Deny;MACAddressControlEnabled=true" \
                >/dev/null 2>&1 || ok=0
        else
            newden=$(printf '%s' "$den" | tr ',' '\n' | sed 's/^ *//; s/ *$//' \
                | grep -vi "^$MAC$" | tr '\n' ',' | sed 's/,$//')
            if [ -n "$newden" ]; then
                cfgcli --from-web -s "$base." \
                    "X_ALU-COM_DeniedMACAddresses=$newden;X_ALU-COM_MACAddressControlMode=Deny;MACAddressControlEnabled=true" \
                    >/dev/null 2>&1 || ok=0
            else
                cfgcli --from-web -s "$base." \
                    "X_ALU-COM_DeniedMACAddresses=;X_ALU-COM_MACAddressControlMode=Allow;MACAddressControlEnabled=false" \
                    >/dev/null 2>&1 || ok=0
            fi
        fi
        i=$((i + 1))
    done

    cfgcli -c >/dev/null 2>&1 || ok=0
    rm -f "$WLANS_CACHE" "$WLANS_TS" "$HOSTS_CACHE" "$HOSTS_TS"

    if [ "$ok" = "1" ]; then
        printf '{"ok":true,"action":"%s","mac":"%s"}\n' "$ACTION" "$MAC"
    else
        printf '{"ok":false,"reason":"apply_failed"}\n'
    fi
    exit 0
fi

# --- clients ---------------------------------------------------------------

auth=false
if auth_ok; then auth=true; fi
block_enabled=false
[ -f /configs/wsfix/dashboard.block_enable ] && block_enabled=true

: > "$ROWS"
: > "$SEEN"

# The WLAN map costs eight slow cfgcli calls (~0.4-1 s each on this CPU) and is
# only needed to show blocked state or to apply a block.  Skip it entirely while
# the block feature is disabled, which is the default.
if [ "$block_enabled" = "true" ]; then
    stale "$WLANS_TS" 60 && build_wlans
    awk -F'|' '{ print $7 }' "$WLANS_CACHE" 2>/dev/null \
        | tr ',' '\n' \
        | sed 's/^ *//; s/ *$//' \
        | grep -E '^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$' \
        | tr 'A-F' 'a-f' \
        | sort -u > "$BLOCKED"
else
    : > "$BLOCKED"
fi

# Wi-Fi clients, one row per associated station.
for iface in $(ls /sys/class/net 2>/dev/null | grep '^ath'); do
    wlanconfig "$iface" list 2>/dev/null | while IFS= read -r line; do
        case "$line" in
            [0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:*) ;;
            *) continue ;;
        esac
        set -- $line
        mac=$(printf '%s' "$1" | tr 'A-F' 'a-f')

        # Mesh backhaul radios show up as stations on hidden VAPs.  They are
        # infrastructure links between APs, not user devices.
        if is_backhaul "$mac"; then
            continue
        fi

        chan=$3
        tx=$4
        rx=$5
        rssi=$6
        minrssi=$7
        maxrssi=$8
        mode=""
        assoc=""
        maxrate=""
        for f in $line; do
            case "$f" in
                IEEE80211_MODE_*) mode=$f ;;
                [0-9][0-9]:[0-9][0-9]:[0-9][0-9]) assoc=$f ;;
                [0-9][0-9][0-9][0-9][0-9][0-9]|[0-9][0-9][0-9][0-9][0-9][0-9][0-9]|[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
                    [ -n "$maxrate" ] || maxrate=$f ;;
            esac
        done

        h=$(host_lookup "$mac")
        hostname=""; ip=""; active=""; wlid=""
        if [ -n "$h" ]; then
            oldifs=$IFS; IFS='|'
            set -- $h
            hostname=$1; ip=$2; active=$3; wlid=$4
            IFS=$oldifs
        fi
        [ -n "$hostname" ] || hostname="$mac"
        [ -n "$ip" ] || ip="-"
        [ -n "$active" ] || active="true"

        info=$(iface_info "$iface")
        ssid=""; ich=""
        if [ -n "$info" ]; then
            oldifs=$IFS; IFS='|'
            set -- $info
            ssid=$1; ich=$2
            IFS=$oldifs
        fi
        band=$(norm_band "" "$chan")
        [ -n "$chan" ] || chan=$ich
        [ -n "$ssid" ] || ssid="-"
        [ -n "$band" ] || band="5 GHz"

        width=$(mode_width "$mode")
        if [ -z "$width" ] && [ "$band" = "2.4 GHz" ]; then
            width=20
        fi
        mode=$(mode_label "$mode")

        # Prefer the mesh stack's RSSI: it is the same source the Nokia app
        # uses and covers clients that roam to a mesh point.  Fall back to the
        # wlanconfig value when the client is not in the mesh snapshot.
        source="gateway"
        meshpoint=false
        is_meshpoint "$mac" && meshpoint=true
        m=$(mesh_lookup "$mac")
        if [ -n "$m" ]; then
            oldifs=$IFS; IFS='|'
            set -- $m
            mrssi=$2; mssid=$3
            IFS=$oldifs
            [ -n "$mrssi" ] && [ "$mrssi" != "-" ] && rssi=$mrssi
            [ -n "$mssid" ] && [ "$mssid" != "-" ] && ssid=$mssid
        fi

        blocked=false
        if [ "$block_enabled" = "true" ] && is_blocked "$mac"; then blocked=true; fi

        hostname=$(printf '%s' "$hostname" | tr '|' '/')
        ssid=$(printf '%s' "$ssid" | tr '|' '/')

        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$mac" "$hostname" "$ip" "$active" "$iface" "$ssid" "$band" "$chan" \
            "$width" "${mode#IEEE80211_MODE_}" "$maxrate" "$tx" "$rx" "$rssi" "$minrssi" "$maxrssi" "$assoc" "$blocked" "true" "$source" "$meshpoint" "-" "-" \
            "false" "-" "-" "-" "-" "-" "-" >> "$ROWS"
        printf '%s\n' "$mac" >> "$SEEN"
    done
done

# Mesh nodes themselves.  They are not clients (no Wi-Fi association of their
# own) but the user wants every node visible, including one that has just been
# added.  build_mesh refreshes this list from the controller snapshot every
# 10 s, so a new node appears without a dashboard or config change.  This runs
# before the lease loop so a node lease does not turn into a "wired" card.
if [ -r "$NODES_CACHE" ]; then
    while IFS='|' read -r nmac nip nhost nonline nbh nuptime; do
        [ -n "$nmac" ] || continue
        if grep -qx "$nmac" "$SEEN" 2>/dev/null; then
            continue
        fi
        active="$nonline"
        [ "$active" = "true" ] || active="false"
        ip="$nip"; [ -n "$ip" ] || ip="-"
        hostname="$nhost"
        case "$hostname" in ''|'-'|'mesh node') hostname="" ;; esac
        # The event-driven vendor snapshot is not always present (the Nokia app
        # creates it on demand).  The live controller gives the MAC but not the
        # address, so fill IP/hostname from the DHCP map and the neighbour table.
        if [ -z "$hostname" ] || [ "$ip" = "-" ]; then
            h=$(host_lookup "$nmac")
            if [ -n "$h" ]; then
                oldifs=$IFS; IFS='|'
                set -- $h
                hh=$1; hi=$2
                IFS=$oldifs
                [ -n "$hostname" ] || hostname="$hh"
                if [ "$ip" = "-" ] && [ -n "$hi" ] && [ "$hi" != "-" ]; then
                    ip="$hi"
                fi
            fi
        fi
        if [ "$ip" = "-" ]; then
            ip=$(arp_ip "$nmac")
            [ -n "$ip" ] || ip="-"
        fi
        [ -n "$hostname" ] || hostname="mesh node"
        case "$hostname" in *[!A-Za-z0-9._-]*) hostname="mesh node" ;; esac
        # The neighbour table is live and catches a node that the event-driven
        # snapshot still lists as online after it dropped off.
        as=$(arp_state "$ip")
        case "$as" in
            0x2) active="true" ;;
            0x0) active="false" ;;
        esac
        temp=$(node_temp "$nmac")
        [ -n "$temp" ] || temp="-"
        st=$(node_stats "$nmac")
        nmemp="-"; nload="-"; nmavail="-"
        if [ -n "$st" ]; then
            oldifs=$IFS; IFS='|'
            set -- $st
            [ -n "$2" ] && nmemp="$2"
            [ -n "$3" ] && nload="$3"
            [ -n "$4" ] && nmavail="$4"
            IFS=$oldifs
        fi
        bhq="$nbh"; [ -n "$bhq" ] || bhq="-"
        uptime="$nuptime"
        case "$uptime" in ''|*[!0-9]*) uptime="-" ;; esac
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$nmac" "$hostname" "$ip" "$active" "node" "-" "-" "-" \
            "-" "-" "-" "-" "-" "-" "-" "-" "-" "false" "$active" "node" "true" "-" "-" \
            "true" "$temp" "$bhq" "$uptime" "$nmemp" "$nload" "$nmavail" >> "$ROWS"
        printf '%s\n' "$nmac" >> "$SEEN"
    done < "$NODES_CACHE"
fi

# Hosts that are not associated to the gateway right now: wired devices, stale
# leases, the mesh nodes themselves, and clients that are associated to one of
# the mesh points instead of the gateway.  The mesh snapshot tells the last
# group apart from plain stale leases.
while IFS='|' read -r mac hostname ip active wlid itype; do
    [ -n "$mac" ] || continue
    if grep -qx "$mac" "$SEEN" 2>/dev/null; then
        continue
    fi
    if is_backhaul "$mac"; then
        continue
    fi

    mode="-"; maxrate="-"; tx="-"; rx="-"; txb="-"; rxb="-"
    rssi="-"; minrssi="-"; maxrssi="-"; assoc="-"
    associated=false
    source="lease"
    meshpoint=false
    is_meshpoint "$mac" && meshpoint=true

    m=$(mesh_lookup "$mac")
    if [ -n "$m" ]; then
        oldifs=$IFS; IFS='|'
        set -- $m
        mrssi=$2; mssid=$3; mbssid=$4; mtxk=$5; mrxk=$6; mtxb=$7; mrxb=$8
        IFS=$oldifs
        # Associated to a mesh point, so the gateway itself has no wlanconfig
        # row for it.  Show it as active with the rate, byte counters and RSSI
        # the agent reported for it.
        associated=true
        source="mesh"
        iface="mesh"
        ssid="-"; band="-"; chan="-"; width="-"
        [ -n "$mssid" ] && [ "$mssid" != "-" ] && ssid=$mssid
        [ -n "$mrssi" ] && [ "$mrssi" != "-" ] && rssi=$mrssi
        tx=$(mesh_rate "$mtxk")
        rx=$(mesh_rate "$mrxk")
        case "$mtxb" in ''|*[!0-9]*) ;; *) txb=$mtxb ;; esac
        case "$mrxb" in ''|*[!0-9]*) ;; *) rxb=$mrxb ;; esac
        band=$(mesh_band "$mbssid")
        [ -n "$band" ] || band="-"
        mm=$(mesh_width_mode "$mac" "$mbssid")
        width=${mm%%|*}
        [ -n "$width" ] || width="-"
        sm=${mm#*|}
        [ -n "$sm" ] && mode=$sm
    elif [ -n "$wlid" ]; then
        # Lease-only entry: the device is not associated to any VAP right now,
        # so the last-known SSID/band would be misleading.  Show it as an
        # inactive lease until it shows up in `wlanconfig`.
        ssid="-"
        band="-"
        chan="-"
        iface="-"
        width="-"
    else
        ssid="Wired"
        band="-"
        chan="-"
        iface="eth"
        width="-"
        itype="Ethernet"
        source="wired"
    fi
    [ -n "$ssid" ] || ssid="-"
    [ -n "$band" ] || band="-"
    [ -n "$hostname" ] || hostname="$mac"
    [ -n "$ip" ] || ip="-"
    [ -n "$active" ] || active="false"
    blocked=false
    if [ "$block_enabled" = "true" ] && is_blocked "$mac"; then blocked=true; fi
    hostname=$(printf '%s' "$hostname" | tr '|' '/')
    ssid=$(printf '%s' "$ssid" | tr '|' '/')
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$mac" "$hostname" "$ip" "$active" "$iface" "$ssid" "$band" "$chan" \
        "$width" "$mode" "$maxrate" "$tx" "$rx" "$rssi" "$minrssi" "$maxrssi" \
        "$assoc" "$blocked" "$associated" "$source" "$meshpoint" "$txb" "$rxb" \
        "false" "-" "-" "-" "-" "-" "-" >> "$ROWS"
    printf '%s\n' "$mac" >> "$SEEN"
done < "$HOSTS_CACHE"

# Mesh clients that have no DHCP lease on the gateway at all (static address or
# a lease that has not been mirrored yet).  Add them so the list matches the
# Nokia app instead of silently dropping them.
if [ -r "$MESH_CACHE" ]; then
    while IFS='|' read -r mac mrssi mssid mbssid mtxk mrxk mtxb mrxb mft mseen; do
        [ -n "$mac" ] || continue
        if grep -qx "$mac" "$SEEN" 2>/dev/null; then
            continue
        fi
        if is_backhaul "$mac"; then
            continue
        fi
        hostname="$mac"; ip="-"; active="true"
        iface="mesh"; ssid="$mssid"; [ -n "$ssid" ] || ssid="-"
        band="-"; chan="-"; width="-"; mode="-"; maxrate="-"
        tx=$(mesh_rate "$mtxk"); rx=$(mesh_rate "$mrxk")
        txb="-"; rxb="-"
        case "$mtxb" in ''|*[!0-9]*) ;; *) txb=$mtxb ;; esac
        case "$mrxb" in ''|*[!0-9]*) ;; *) rxb=$mrxb ;; esac
        band=$(mesh_band "$mbssid")
        [ -n "$band" ] || band="-"
        mm=$(mesh_width_mode "$mac" "$mbssid")
        width=${mm%%|*}
        [ -n "$width" ] || width="-"
        sm=${mm#*|}
        [ -n "$sm" ] && mode=$sm
        rssi="$mrssi"; [ -n "$rssi" ] || rssi="-"
        minrssi="-"; maxrssi="-"; assoc="-"
        blocked=false
        meshpoint=false
        is_meshpoint "$mac" && meshpoint=true
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$mac" "$hostname" "$ip" "$active" "$iface" "$ssid" "$band" "$chan" \
            "$width" "$mode" "$maxrate" "$tx" "$rx" "$rssi" "$minrssi" "$maxrssi" \
            "$assoc" "$blocked" "true" "mesh" "$meshpoint" "$txb" "$rxb" \
            "false" "-" "-" "-" "-" "-" "-" >> "$ROWS"
        printf '%s\n' "$mac" >> "$SEEN"
    done < "$MESH_CACHE"
fi

# Unique blocked MACs from all SSID deny-lists.
printf '{"updated":%s,"auth":%s,"block_enabled":%s,"clients":[' \
    "$(date +%s)" "$auth" "$block_enabled"

first=1
while IFS='|' read -r mac hostname ip active iface ssid band chan width mode maxrate tx rx rssi minrssi maxrssi assoc blocked associated source meshpoint txb rxb node temp bhq uptime mempct load1 memavail; do
    [ -n "$mac" ] || continue
    if [ "$first" = "1" ]; then
        first=0
    else
        printf ','
    fi
    printf '{"mac":"%s","hostname":"%s","ip":"%s","active":%s,"iface":"%s","ssid":"%s","band":"%s","channel":"%s","width":"%s","mode":"%s","maxrate":"%s","tx":"%s","rx":"%s","rssi":"%s","minrssi":"%s","maxrssi":"%s","assoc":"%s","blocked":%s,"associated":%s,"source":"%s","meshpoint":%s,"txb":"%s","rxb":"%s","node":%s,"temp":"%s","bhq":"%s","uptime":"%s","mempct":"%s","load1":"%s","memavail":"%s"}' \
        "$mac" \
        "$(json_escape "$hostname")" \
        "$(json_escape "$ip")" \
        "$active" \
        "$(json_escape "$iface")" \
        "$(json_escape "$ssid")" \
        "$(json_escape "$band")" \
        "$(json_escape "$chan")" \
        "$(json_escape "$width")" \
        "$(json_escape "$mode")" \
        "$(json_escape "$maxrate")" \
        "$(json_escape "$tx")" \
        "$(json_escape "$rx")" \
        "$(json_escape "$rssi")" \
        "$(json_escape "$minrssi")" \
        "$(json_escape "$maxrssi")" \
        "$(json_escape "$assoc")" \
        "$blocked" \
        "$associated" \
        "$(json_escape "$source")" \
        "$meshpoint" \
        "$(json_escape "$txb")" \
        "$(json_escape "$rxb")" \
        "$node" \
        "$(json_escape "$temp")" \
        "$(json_escape "$bhq")" \
        "$(json_escape "$uptime")" \
        "$(json_escape "$mempct")" \
        "$(json_escape "$load1")" \
        "$(json_escape "$memavail")"
done < "$ROWS"

printf '],"blocked":['
first=1
while IFS= read -r mac; do
    [ -n "$mac" ] || continue
    if [ "$first" = "1" ]; then
        first=0
    else
        printf ','
    fi
    printf '{"mac":"%s"}' "$mac"
done < "$BLOCKED"
printf '],'
json_system
printf '}\n'
