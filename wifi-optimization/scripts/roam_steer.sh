#!/bin/sh
# roam_steer.sh - 802.11v (BSS Transition) roaming assistant
#
# Problem it solves: phones are sticky.  They stay on the AP they first joined
# even when another node is 30 dB stronger.  802.11r makes the *handoff* fast,
# 802.11k gives the client neighbour reports, but nothing tells the client
# "move now".  802.11v BTM does exactly that: hostapd sends a BSS Transition
# Management Request and the phone moves to the best AP on its own.  Clients
# that do not support 11v simply ignore the frame (no disconnect).
#
# Runs from cron(8) once a minute on every unit.  Rate limited so running it
# more than once per minute is harmless.  No Wi-Fi / SSID / channel change.
#
# Options:
#   -n   dry run (log only)
#   -v   verbose (also log strong clients)
#
# Tunables (edit /configs/wsfix/roam.conf to override):
#   ROAM_THRESH   dBm at/below which a client is considered weak   (-72)
#   ROAM_SAMPLES  consecutive weak samples before steering         (2)
#   ROAM_COOLDOWN seconds between two requests for the same client (180)
#   ROAM_MIN_CONN minimum connected seconds before steering        (120)
#   ROAM_HARD_KICK 1 = deauthenticate an 11v client that ignores the
#                  request after 60 s (0 = BTM only)                (0)
#   ROAM_BAN      seconds to leave a client alone if it comes back
#                 to the same AP right after being steered          (1800)

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

CONF=/configs/wsfix/roam.conf
STATE=/tmp/roam_steer
LOG=/logs/roam_steer.log
SKIP=/configs/wsfix/roam_skip

ROAM_THRESH=${ROAM_THRESH:--72}
ROAM_SAMPLES=${ROAM_SAMPLES:-2}
ROAM_COOLDOWN=${ROAM_COOLDOWN:-180}
ROAM_MIN_CONN=${ROAM_MIN_CONN:-120}
ROAM_HARD_KICK=${ROAM_HARD_KICK:-0}
ROAM_BAN=${ROAM_BAN:-1800}

[ -f "$CONF" ] && . "$CONF"

DRY=0
VERBOSE=0
for a in "$@"; do
    case "$a" in
        -n) DRY=1 ;;
        -v) VERBOSE=1 ;;
    esac
done

mkdir -p "$STATE" 2>/dev/null
NOW=$(date +%s)

# --- rate limit (50 s) -----------------------------------------------------
if [ "$DRY" = 0 ] && [ -f "$STATE/last_run" ]; then
    LAST=$(cat "$STATE/last_run" 2>/dev/null)
    case "$LAST" in ''|*[!0-9]*) LAST=0 ;; esac
    [ $((NOW - LAST)) -lt 50 ] && exit 0
fi
[ "$DRY" = 0 ] && echo "$NOW" > "$STATE/last_run"

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"
    [ "$DRY" = 1 ] && printf '%s\n' "$*"
}

# keep the log small
if [ -f "$LOG" ]; then
    SZ=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    if [ "$SZ" -gt 102400 ]; then
        tail -n 400 "$LOG" > "$STATE/log.tmp" 2>/dev/null && cat "$STATE/log.tmp" > "$LOG"
    fi
fi

is_skipped() {
    [ -f "$SKIP" ] || return 1
    grep -qiF "$1" "$SKIP" 2>/dev/null
}

ban_active() {
    f="$STATE/ban_$(echo "$1" | tr -d ':')"
    [ -f "$f" ] || return 1
    until=$(cat "$f" 2>/dev/null)
    case "$until" in ''|*[!0-9]*) rm -f "$f"; return 1 ;; esac
    if [ "$NOW" -lt "$until" ]; then return 0; fi
    rm -f "$f"
    return 1
}

# --- collect current stations ---------------------------------------------
# output: <iface> <mac> <signal> <connected_time>
STATIONS="$STATE/stations.$$"
: > "$STATIONS"

for dir in /var/run/hostapd-wifi*; do
    [ -d "$dir" ] || continue
    for ifc in $(hostapd_cli -p "$dir" interface 2>/dev/null); do
        case "$ifc" in
            ath14|ath15|ath16|ath17|ath18) continue ;;   # mesh backhaul
            ath0|ath1|ath11|ath2|ath12) ;;
            *) continue ;;
        esac
        hostapd_cli -p "$dir" -i "$ifc" all_sta 2>/dev/null | awk -v I="$ifc" '
            /^[0-9a-f][0-9a-f]:/ && length($0) == 17 { if (mac != "" && sig != "") print I, mac, sig, ct; mac=$0; sig=""; ct=0; next }
            /^signal=/         { sig = substr($0, 8) }
            /^connected_time=/ { ct  = substr($0, 16) }
            END { if (mac != "" && sig != "") print I, mac, sig, ct }
        ' >> "$STATIONS"
    done
done

if [ ! -s "$STATIONS" ]; then
    rm -f "$STATIONS"
    exit 0
fi

# --- steer ----------------------------------------------------------------
SEEN="$STATE/seen.$$"
: > "$SEEN"

while read -r ifc mac sig ct; do
    safe=$(echo "$mac" | tr -d ':')
    echo "$mac" >> "$SEEN"

    if is_skipped "$mac"; then continue; fi

    if [ "$sig" -gt "$ROAM_THRESH" ] 2>/dev/null; then
        rm -f "$STATE/streak_$safe"
        [ "$VERBOSE" = 1 ] && log "ok    $ifc $mac ${sig}dBm"
        continue
    fi

    if [ "${ct:-0}" -lt "$ROAM_MIN_CONN" ] 2>/dev/null; then
        [ "$VERBOSE" = 1 ] && log "young $ifc $mac ${sig}dBm ct=${ct}s"
        continue
    fi

    if ban_active "$mac"; then
        [ "$VERBOSE" = 1 ] && log "ban   $ifc $mac ${sig}dBm"
        continue
    fi

    s=0
    [ -f "$STATE/streak_$safe" ] && s=$(cat "$STATE/streak_$safe" 2>/dev/null)
    case "$s" in ''|*[!0-9]*) s=0 ;; esac
    s=$((s + 1))
    echo "$s" > "$STATE/streak_$safe"

    if [ "$s" -lt "$ROAM_SAMPLES" ]; then
        [ "$VERBOSE" = 1 ] && log "weak  $ifc $mac ${sig}dBm ($s/$ROAM_SAMPLES)"
        continue
    fi

    cd_ok=1
    if [ -f "$STATE/lastkick_$safe" ]; then
        lk=$(cat "$STATE/lastkick_$safe" 2>/dev/null)
        case "$lk" in ''|*[!0-9]*) lk=0 ;; esac
        [ $((NOW - lk)) -ge "$ROAM_COOLDOWN" ] || cd_ok=0
    fi
    if [ "$cd_ok" = 0 ]; then
        [ "$VERBOSE" = 1 ] && log "cool  $ifc $mac ${sig}dBm"
        continue
    fi

    # --- act --------------------------------------------------------------
    dir=""
    for d in /var/run/hostapd-wifi*; do
        hostapd_cli -p "$d" interface 2>/dev/null | grep -qx "$ifc" && { dir="$d"; break; }
    done
    [ -n "$dir" ] || continue

    if [ "$DRY" = 1 ]; then
        log "DRY   btm $ifc $mac ${sig}dBm"
        continue
    fi

    hostapd_cli -p "$dir" -i "$ifc" bss_tm_req "$mac" disassoc_imminent=1 bss_termination_delay=8 >/dev/null 2>&1
    rc=$?
    echo "$NOW" > "$STATE/lastkick_$safe"
    echo "$NOW $ifc" > "$STATE/pending_$safe"
    echo 0 > "$STATE/streak_$safe"
    log "btm   $ifc $mac ${sig}dBm rc=$rc"
done < "$STATIONS"

# --- follow up: did the client move? --------------------------------------
for p in "$STATE"/pending_*; do
    [ -f "$p" ] || continue
    safe=${p##*/pending_}
    read -r when oldifc < "$p" 2>/dev/null
    case "$when" in ''|*[!0-9]*) rm -f "$p"; continue ;; esac
    age=$((NOW - when))

    still=$(awk -v s="$(echo "$safe" | sed 's/../&:/g;s/:$//')" '$2 == s {print $1; exit}' "$STATIONS" 2>/dev/null)

    if [ -z "$still" ]; then
        # moved / gone - success, and remove the ban guard
        if [ $age -le 120 ]; then
            log "moved $oldifc ${safe:0:2}.. (steered ${age}s ago)"
        fi
        rm -f "$p"
        continue
    fi

    if [ "$still" = "$oldifc" ]; then
        if [ $age -ge 60 ] && [ "$ROAM_HARD_KICK" = 1 ]; then
            dir=""
            for d in /var/run/hostapd-wifi*; do
                hostapd_cli -p "$d" interface 2>/dev/null | grep -qx "$still" && { dir="$d"; break; }
            done
            if [ -n "$dir" ]; then
                hostapd_cli -p "$dir" -i "$still" deauthenticate "$(echo "$safe" | sed 's/../&:/g;s/:$//')" >/dev/null 2>&1
                log "kick  $still ${safe:0:2}.. (ignored btm)"
            fi
            echo $((NOW + ROAM_BAN)) > "$STATE/ban_$safe"
            rm -f "$p"
        elif [ $age -ge 120 ]; then
            # came back to the same AP: remember and leave it alone for a while
            echo $((NOW + ROAM_BAN)) > "$STATE/ban_$safe"
            log "stay  $oldifc ${safe:0:2}.. (same AP, ban ${ROAM_BAN}s)"
            rm -f "$p"
        fi
    else
        rm -f "$p"
    fi
done

# --- forget stations that left --------------------------------------------
for f in "$STATE"/streak_* "$STATE"/lastkick_*; do
    [ -f "$f" ] || continue
    id=${f##*/}; id=${id#streak_}; id=${id#lastkick_}
    if ! grep -qi "$(echo "$id" | sed 's/../&:/g;s/:$//')" "$SEEN" 2>/dev/null; then
        rm -f "$f"
    fi
done

rm -f "$STATIONS" "$SEEN"
exit 0
