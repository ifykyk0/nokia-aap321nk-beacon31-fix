#!/bin/sh
# Optional mesh-node temperature poller for the wsfix dashboard.
#
# The stock Nokia firmware does not expose an agent's thermal sensor over
# EasyMesh/ecd, so the dashboard reads node temperature from this small file:
#
#   /tmp/wsfix_node_temp.tsv     mac|temp-c|unix-timestamp
#
# Run this from the gateway (cron or manually) once the gateway has a root SSH
# key on each node.  Without a key it silently skips that node; the dashboard
# then shows "temp n/a" instead of a stale number.  Samples older than three
# minutes are ignored by api.cgi.
#
# Nothing here changes node configuration; it only reads the kernel thermal
# zones.

OUT=/tmp/wsfix_node_temp.tsv
TMP="$OUT.$$"
NOW=$(date +%s)

: > "$TMP"

# mac|ip|online, from the same snapshot the dashboard uses.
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
    }' |
while IFS='|' read -r mac ip; do
    [ -n "$ip" ] || continue
    # Highest thermal zone value in millidegrees, converted to whole Celsius.
    raw=$(ssh -o BatchMode=yes -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 \
        "root@$ip" 'cat /sys/class/thermal/thermal_zone*/temp 2>/dev/null' 2>/dev/null |
        tr -d '\r' | awk '$1 ~ /^[0-9]+$/ { if ($1 + 0 > m) m = $1 + 0 } END { if (m > 0) print m }')
    case "$raw" in ''|*[!0-9]*) continue ;; esac
    c=$((raw / 1000))
    [ "$c" -gt 0 ] || continue
    printf '%s|%s|%s\n' "$mac" "$c" "$NOW" >> "$TMP"
done

mv -f "$TMP" "$OUT"
