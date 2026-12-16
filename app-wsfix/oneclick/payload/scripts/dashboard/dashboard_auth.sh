#!/bin/sh
# Enable/disable the password on the live-clients dashboard without touching
# lighttpd, the Nokia app, Wi-Fi or the firewall.
#
#   dashboard_auth.sh set <user> <password>     # enable / change
#   dashboard_auth.sh off                       # back to open on the LAN
#   dashboard_auth.sh status
#
# How it works: /webs/config/lighttpd.conf already loads mod_magnet for the app
# discovery cache (/configs/wsfix/appcache.lua), and that script checks this
# optional credentials file before it serves anything under /wsfix or
# /wsfix_api.cgi:
#
#   /configs/wsfix/dashboard_auth.lua   0600   return { user = "...", pass = "..." }
#
# The file lives on /configs (UBIFS), so it survives reboots, and mod_magnet
# reads it on every request, so there is no daemon restart and no window where
# the rest of the web UI is down.  Removing the file turns the password off.
#
# The password is stored in clear on the router.  /configs is root-only and the
# router already holds the Wi-Fi keys, so this protects the dashboard from other
# LAN users, not from someone who already has root.  The dashboard API is
# read-only unless block/unblock was explicitly enabled.

FILE=/configs/wsfix/dashboard_auth.lua
MAGNET=/configs/wsfix/appcache.lua

lua_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

current_user() {
    sed -n 's/.*user *= *"\([^"]*\)".*/\1/p' "$FILE" 2>/dev/null | head -1
}

probe() {
    # $1 = optional "user:pass"; prints the HTTP status code
    if [ -n "$1" ]; then
        curl -s -o /dev/null -m 5 -w '%{http_code}' -u "$1" http://127.0.0.1/wsfix/ 2>/dev/null
    else
        curl -s -o /dev/null -m 5 -w '%{http_code}' http://127.0.0.1/wsfix/ 2>/dev/null
    fi
}

case "$1" in
set)
    [ $# -eq 3 ] || { echo "usage: $0 set <user> <password>"; exit 2; }
    user=$2
    pass=$3
    case "$user" in
        ''|*[!A-Za-z0-9._@-]*) echo "user: letters, digits and . _ @ - only"; exit 2 ;;
    esac
    [ ${#pass} -ge 6 ] || { echo "password: at least 6 characters"; exit 2; }
    grep -q 'dashboard_auth.lua' "$MAGNET" 2>/dev/null || {
        echo "appcache.lua has no password support; nothing changed"
        exit 1
    }
    umask 077
    {
        echo '-- dashboard credentials, written by dashboard_auth.sh'
        echo "return { user = \"$(lua_escape "$user")\", pass = \"$(lua_escape "$pass")\" }"
    } > "$FILE.tmp" || exit 1
    mv -f "$FILE.tmp" "$FILE"
    # lighttpd runs as appService, so the credentials file must be readable by
    # that user (root-only 0600 would make mod_magnet think auth is disabled).
    if chgrp appService "$FILE" 2>/dev/null; then
        chmod 640 "$FILE"
    else
        chmod 644 "$FILE"
    fi

    anon=$(probe "")
    auth=$(probe "$user:$pass")
    if [ "$anon" != "401" ] || [ "$auth" != "200" ]; then
        rm -f "$FILE"
        echo "FAILED (anonymous=$anon authenticated=$auth) - file removed, dashboard left open"
        exit 1
    fi
    echo "enabled (user: $user) anonymous=$anon authenticated=$auth"
    ;;
off)
    rm -f "$FILE"
    echo "disabled (anonymous=$(probe ''))"
    ;;
status)
    if [ -f "$FILE" ]; then
        echo "enabled (user: $(current_user)) anonymous=$(probe '')"
    else
        echo "disabled (anonymous=$(probe ''))"
    fi
    ;;
*)
    echo "usage: $0 set <user> <password> | off | status"
    exit 2
    ;;
esac
