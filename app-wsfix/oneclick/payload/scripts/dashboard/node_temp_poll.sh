#!/bin/sh
# Publish per-agent CPU temperature, RAM and load for the wsfix dashboard.
#
# EasyMesh/ecd does not carry an agent's thermal or memory counters, so the
# gateway asks each agent directly over SSH.  The installer creates the gateway
# key /configs/wsfix/id_node and appends its public half to each agent's
# /configs/overlay/etc/dropbear/authorized_keys (see the --key mode of
# dashboard_auth.sh).  A node without the key or without a route is skipped and
# the dashboard shows "-" for it.
#
# Output on tmpfs, rewritten every two minutes from cron:
#   /tmp/wsfix_node_temp.tsv    mac|celsius|unix-ts
#   /tmp/wsfix_node_stats.tsv   mac|celsius|mem-pct|mem-avail-mb|load1|unix-ts
#
# api.cgi ignores samples older than three minutes, so stale numbers never show.
# Read-only: only /proc and /sys are read on the agents; nothing is changed.

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

KEY=/configs/wsfix/id_node
OUT=/tmp/wsfix_node_stats.tsv
OUT_TEMP=/tmp/wsfix_node_temp.tsv
NOW=$(date +%s)
TMP="$OUT.$$"
TMP_TEMP="$OUT_TEMP.$$"
TMP_SSH="$OUT.$$.ssh"

[ -r "$KEY" ] || exit 0

: > "$TMP"
: > "$TMP_TEMP"

# MAC and address of every online agent.  The EasyMesh snapshot is the accurate
# source; the IP list plus the neighbour table covers the first minutes after a
# reboot, before api.cgi has rebuilt that snapshot.
nodes() {
    if [ -s /tmp/MESH_CLIENT_DATA.json ]; then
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
                if (grab(s, "online") != "true") next
                gsub(/-/, ":", mac)
                printf "%s|%s\n", tolower(mac), grab(s, "ip-address")
            }'
    fi
    if [ -r /configs/wsfix/mesh_node_ssh_ips ]; then
        while read -r ip; do
            [ -n "$ip" ] || continue
            mac=$(awk -v ip="$ip" '$1 == ip { print tolower($4); exit }' /proc/net/arp 2>/dev/null)
            [ -n "$mac" ] && printf '%s|%s\n' "$mac" "$ip"
        done < /configs/wsfix/mesh_node_ssh_ips
    fi
}

nodes | sort -u | while IFS='|' read -r mac ip; do
    [ -n "$mac" ] && [ -n "$ip" ] || continue

    # dropbear's ssh has no ConnectTimeout option, so use a watchdog instead of
    # letting an unplugged node stall the poll until the kernel gives up.
    rm -f "$TMP_SSH"
    ssh -y -i "$KEY" "root@$ip" \
        'cat /sys/class/thermal/thermal_zone*/temp 2>/dev/null; echo "@"; grep -E "^(MemTotal|MemFree|Buffers|Cached|SReclaimable|MemAvailable):" /proc/meminfo; echo "@"; cat /proc/loadavg' \
        > "$TMP_SSH" 2>/dev/null &
    spid=$!
    ( sleep 6; kill "$spid" 2>/dev/null ) >/dev/null 2>&1 &
    wpid=$!
    wait "$spid" 2>/dev/null
    kill "$wpid" 2>/dev/null

    awk -v mac="$mac" -v now="$NOW" '
        /^@$/ { part++; next }
        part == 0 {
            if ($1 ~ /^[0-9]+$/) { c = int($1 / 1000); if (c > t) t = c }
            next
        }
        part == 1 { if (NF >= 2) mem[$1] = $2; next }
        part == 2 { load = $1 }
        END {
            if (t <= 0 || !("MemTotal:" in mem)) exit 0
            tot = mem["MemTotal:"]; fre = mem["MemFree:"]
            buf = mem["Buffers:"]; cac = mem["Cached:"]
            sre = mem["SReclaimable:"]; ava = mem["MemAvailable:"]
            used = tot - fre - buf - cac - sre
            if (used < 0) used = 0
            pct = (tot > 0) ? int(used * 100 / tot) : 0
            printf "%s|%d|%d|%d|%s|%d\n", mac, t, pct, int(ava / 1024), (load == "" ? "-" : load), now
        }' "$TMP_SSH" >> "$TMP"
done

rm -f "$TMP_SSH"

if [ -s "$TMP" ]; then
    mv -f "$TMP" "$OUT"
    awk -F'|' '{ print $1 "|" $2 "|" $6 }' "$OUT" > "$TMP_TEMP"
    mv -f "$TMP_TEMP" "$OUT_TEMP"
else
    rm -f "$TMP"
    rm -f "$TMP_TEMP"
fi
