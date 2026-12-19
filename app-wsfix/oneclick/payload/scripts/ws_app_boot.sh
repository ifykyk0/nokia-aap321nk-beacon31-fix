#!/bin/sh
# Nokia WiFi app local WebSocket backend bootstrap.
#
# Install at: /configs/wsfix/ws_app_boot.sh   (root:root 0755)
# Invoked as : firewall "script" include (fw3 *sources* this file at boot and
#              on firewall reload).  Also safe to run manually:
#                 sh /configs/wsfix/ws_app_boot.sh
#
# Purpose:
#   Start /usr/bin/ddm, which spawns and supervises /usr/bin/websocket
#   (the WebSocket server on TCP 8099) as appService.  The Nokia WiFi app
#   reads connected-device / mesh data from that WebSocket.
#
#   It also re-applies the ddm SSID-table ABI patch on every boot, because
#   / is an overlay on tmpfs and /usr/bin/ddm resets to the original binary.
#
# Rules (because fw3 SOURCES this file):
#   - POSIX sh only, no bashisms
#   - do not call `exit`
#   - do not use `uci`
#   - do the work in a background subshell so boot is not blocked

(
    set +e
    LOG="/logs/ws_app_boot.log"

    echo "[$(/bin/date)] hook: start" >> "$LOG" 2>/dev/null

    # Wait for the vendor config stage (pcd/cfgmgr/HAFORDDM), max ~4 minutes.
    i=0
    while [ ! -f /tmp/nwf-mobileapp-cfg.json ] && [ "$i" -lt 240 ]; do
        /bin/sleep 2
        i=$((i + 2))
    done

    # Runtime files expected by /usr/bin/websocket.
    [ -f /tmp/ws_cfg.conf ] || /bin/cp /usr/bin/ws_cfg.conf /tmp/ws_cfg.conf 2>/dev/null
    /bin/mkdir -p /flash 2>/dev/null
    [ -f /flash/ws_settings.dat ] || /bin/cp /usr/bin/ws_settings.dat /flash/ws_settings.dat 2>/dev/null
    /bin/chown appService:appService /tmp/ws_cfg.conf /flash/ws_settings.dat 2>/dev/null

    # Gateway Wi-Fi management / app-discovery fix.
    # The vendor bridge filter (ebtables INPUT) drops TCP 80/443 to
    # 192.168.1.1 and the admin ports (20/21/22/23/2122) from the gateway's
    # own client VAPs ath0/ath1.  Clients on a mesh node enter via nva0/ecd0 and
    # are not matched, so the app only discovered the gateway on a mesh node and
    # SSH/web timed out on the root SSID.  Insert ACCEPT rules above the vendor
    # DROPs for the ports the app needs (80/443) and for SSH (22).
    # Idempotent; re-applied on every firewall reload and by the watchdog.
    wifix_allow_ap_mgmt() {
        [ -x /usr/sbin/ebtables ] || return 0
        for ifc in ath0 ath1; do
            for port in 80 443 22; do
                # Delete any existing copy first: the vendor re-creates its
                # bridge rules on wifi reload and can end up *above* ours.
                # Existence is not enough, the ACCEPT must be at the top.
                while /usr/sbin/ebtables -D INPUT -p IPv4 -i "$ifc" \
                        --ip-dst 192.168.1.1 --ip-proto tcp --ip-dport "$port" \
                        -j ACCEPT 2>/dev/null; do :; done
                /usr/sbin/ebtables -I INPUT 1 -p IPv4 -i "$ifc" \
                    --ip-dst 192.168.1.1 --ip-proto tcp --ip-dport "$port" \
                    -j ACCEPT 2>/dev/null
            done
        done
    }
    wifix_allow_ap_mgmt

    # Mesh node SSH from the gateway's own Wi-Fi VAPs.
    # The same vendor bridge filter also isolates the root VAPs from the rest
    # of the bridge (ebtables FORWARD):
    #   -i ath0 -o ! eth0+ -j DROP      -i ! eth0+ -o ath0 -j DROP   (and ath1)
    # so a laptop on the gateway SSID cannot reach a mesh node's TCP 22, even
    # though the gateway itself can (locally generated traffic skips FORWARD).
    # Insert ARP + TCP/22 ACCEPTs above those DROPs for the node IPs listed in
    # /configs/wsfix/mesh_node_ssh_ips (one IPv4 per line, default 192.168.1.7).
    wifix_allow_mesh_node_ssh() {
        [ -x /usr/sbin/ebtables ] || return 0
        list="/configs/wsfix/mesh_node_ssh_ips"
        if [ ! -s "$list" ]; then
            /bin/echo "192.168.1.7" > "$list" 2>/dev/null
        fi
        while read -r ip; do
            case "$ip" in
                192.168.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) ;;
                *) continue ;;
            esac
            # Delete-then-insert: after a wifi reload the vendor rules can be
            # re-added above ours, so a plain "already exists" check leaves the
            # node unreachable until the next reboot. Always keep them at the top.
            while /usr/sbin/ebtables -D FORWARD -p IPv4 --ip-dst "$ip" --ip-proto tcp --ip-dport 22 -j ACCEPT 2>/dev/null; do :; done
            while /usr/sbin/ebtables -D FORWARD -p IPv4 --ip-src "$ip" --ip-proto tcp --ip-sport 22 -j ACCEPT 2>/dev/null; do :; done
            while /usr/sbin/ebtables -D FORWARD -p ARP --arp-ip-dst "$ip" -j ACCEPT 2>/dev/null; do :; done
            while /usr/sbin/ebtables -D FORWARD -p ARP --arp-ip-src "$ip" -j ACCEPT 2>/dev/null; do :; done
            /usr/sbin/ebtables -I FORWARD 1 -p IPv4 --ip-dst "$ip" --ip-proto tcp --ip-dport 22 -j ACCEPT 2>/dev/null
            /usr/sbin/ebtables -I FORWARD 1 -p IPv4 --ip-src "$ip" --ip-proto tcp --ip-sport 22 -j ACCEPT 2>/dev/null
            /usr/sbin/ebtables -I FORWARD 1 -p ARP --arp-ip-dst "$ip" -j ACCEPT 2>/dev/null
            /usr/sbin/ebtables -I FORWARD 1 -p ARP --arp-ip-src "$ip" -j ACCEPT 2>/dev/null
        done < "$list"
    }
    wifix_allow_mesh_node_ssh

    # SSID-list ABI fix:
    #   /lib/libnal.so writes the SSID count at +0x2A8 (8-entry table) while
    #   this ddm build reads it at +0x3FC (12-entry table).  ddm therefore saw
    #   0 SSIDs and marked every Wi-Fi client inactive.  /configs/wsfix/ddm.patched
    #   is patched to read +0x2A8.
    if [ -f /configs/wsfix/ddm.patched ]; then
        set -- $(/usr/bin/md5sum /usr/bin/ddm 2>/dev/null)
        cur="$1"
        set -- $(/usr/bin/md5sum /configs/wsfix/ddm.patched 2>/dev/null)
        want="$1"
        if [ -n "$want" ] && [ "$cur" != "$want" ]; then
            /bin/cp /configs/wsfix/ddm.patched /usr/bin/ddm
            /bin/chmod 755 /usr/bin/ddm
            echo "[$(/bin/date)] hook: ddm SSID ABI patch applied" >> "$LOG" 2>/dev/null
        fi
    fi

    # ddm runs as appService and starts/supervises the 8099 WebSocket server.
    # fw3 sources this hook on every firewall reload, so only start ddm if it
    # is not already running (avoids a second instance / bind races).
    if ! /bin/pidof ddm >/dev/null 2>&1; then
        /sbin/start-stop-daemon -S -b -x /usr/bin/ddm
        echo "[$(/bin/date)] hook: ddm start rc=$?" >> "$LOG" 2>/dev/null
    fi

    # First-open fix: /webs/login_app.cgi?chk and the devmap CGI were taking
    # 1.7-4.7 s each and serialising, so the app timed out on first launch.
    # install_appcache.sh preserves the stock CGIs in /configs, installs the
    # cache wrappers into /webs and starts the refresher.  /webs is tmpfs, so
    # this must run on every boot.
    if [ -f /configs/wsfix/install_appcache.sh ]; then
        /bin/sh /configs/wsfix/install_appcache.sh >>"$LOG" 2>&1
    fi

    # Local login-page theme: looping muted video on the login page and a
    # faded hands-heart backdrop after login.  Lives on /configs and is
    # re-applied on every boot; opt out with /configs/wsfix/ambient/disabled
    # or by removing /configs/wsfix/ambient.
    [ ! -f /configs/wsfix/ambient/apply.sh ] || /bin/sh /configs/wsfix/ambient/apply.sh || true

    # Local dashboard (live clients, per-client width, block/unblock) lives on
    # /configs/wsfix/www and is copied to /webs/wsfix on every boot.  Opt out
    # with /configs/wsfix/no_dashboard (the one-click tool's unticked box).
    if [ -f /configs/wsfix/install_dashboard.sh ] && [ ! -f /configs/wsfix/no_dashboard ]; then
        /bin/sh /configs/wsfix/install_dashboard.sh >>"$LOG" 2>&1
    fi

    # 802.11v roaming assistant (roam_steer.sh).  cron(8) already runs with
    # -c /configs/wifi, which is on UBIFS, so a one-line crontab there survives
    # a reboot.  Saving a Wi-Fi schedule from the app rewrites that file, so
    # put the line back on every hook pass.  The script itself is rate limited.
    if [ -x /configs/wsfix/roam_steer.sh ]; then
        CRONF=/configs/wifi/root
        /bin/mkdir -p /configs/wifi 2>/dev/null
        [ -f "$CRONF" ] || : > "$CRONF"
        if ! /bin/grep -q roam_steer "$CRONF" 2>/dev/null; then
            echo '* * * * * /configs/wsfix/roam_steer.sh >/dev/null 2>&1' >> "$CRONF"
            echo "[$(/bin/date)] hook: roam_steer cron line re-added" >> "$LOG" 2>/dev/null
        fi
    fi

    # Mesh-node stats poller (temperature, RAM, load).  Same crontab as above,
    # every two minutes: the dashboard refreshes every 10 s but these counters
    # move slowly and each poll costs one SSH round-trip per agent.
    if [ -x /configs/wsfix/node_temp_poll.sh ]; then
        CRONF=/configs/wifi/root
        /bin/mkdir -p /configs/wifi 2>/dev/null
        [ -f "$CRONF" ] || : > "$CRONF"
        if ! /bin/grep -q node_temp_poll "$CRONF" 2>/dev/null; then
            echo '*/2 * * * * /configs/wsfix/node_temp_poll.sh >/dev/null 2>&1' >> "$CRONF"
            echo "[$(/bin/date)] hook: node_temp_poll cron line re-added" >> "$LOG" 2>/dev/null
        fi
    fi

    # Optional services this home gateway does not need.  Opt-in so a shared
    # installer never changes services on someone else's router without
    # consent: only run when this flag file exists (created by the one-click
    # tool when "disable telnet/quagga" is ticked).
    #   - telnetd listens on 23 with no authentication; SSH (dropbear) stays.
    #   - quagga runs ripd/watchquagga for dynamic routing; this gateway has a
    #     single static uplink, so it is dead weight.  lldpd, mcsd and the Nokia
    #     UPnP daemon are intentionally left running for topology/mesh features.
    # /etc is an overlay on tmpfs, so the stock S50telnet / S90quagga links come
    # back on every boot even after `disable`; remove them again on every pass.
    # This hook is sourced on every firewall reload, so the block is idempotent.
    if [ -f /configs/wsfix/stop_optional_services ]; then
        if /bin/pidof telnetd >/dev/null 2>&1; then
            /etc/init.d/telnet stop >>"$LOG" 2>&1
        fi
        /etc/init.d/telnet disable >>"$LOG" 2>&1
        if /bin/pidof ripd >/dev/null 2>&1 || /bin/pidof watchquagga >/dev/null 2>&1; then
            /etc/init.d/quagga stop >>"$LOG" 2>&1
        fi
        /etc/init.d/quagga disable >>"$LOG" 2>&1
        /bin/rm -f /etc/rc.d/S50telnet /etc/rc.d/S90quagga 2>/dev/null
        if /bin/pidof telnetd >/dev/null 2>&1 || /bin/pidof ripd >/dev/null 2>&1; then
            for p in $(/bin/pidof telnetd 2>/dev/null) $(/bin/pidof watchquagga 2>/dev/null) $(/bin/pidof ripd 2>/dev/null); do
                /bin/kill "$p" 2>/dev/null
            done
            echo "[$(/bin/date)] hook: optional services (telnet/quagga) stopped" >> "$LOG" 2>/dev/null
        fi
    fi

    # One watchdog per boot (lock lives on tmpfs, cleared on reboot).
    # Restarts ddm if ddm dies, or if websocket stops listening on 8099
    # (ddm alive but the server hung).  8099 = 0x1FA3 in /proc/net/tcp; the
    # state field 0A means LISTEN, so TIME_WAIT sockets do not count.
    if /bin/mkdir /tmp/ws_app_wd.lock 2>/dev/null; then
        /bin/echo "$$" > /tmp/ws_app_wd.lock/pid
        while :; do
            /bin/sleep 60
            need_restart=0
            reason=""
            # Belt and braces: this hook can run before S50telnet/S90quagga in
            # the boot order, and the vendor stack can restart them later.  Drop
            # them again whenever they reappear (no effect once they stay off).
            if [ -f /configs/wsfix/stop_optional_services ]; then
                if /bin/pidof telnetd >/dev/null 2>&1 || /bin/pidof ripd >/dev/null 2>&1 || /bin/pidof watchquagga >/dev/null 2>&1; then
                    /etc/init.d/telnet stop  >/dev/null 2>&1
                    /etc/init.d/quagga stop >/dev/null 2>&1
                    /bin/rm -f /etc/rc.d/S50telnet /etc/rc.d/S90quagga 2>/dev/null
                    for p in $(/bin/pidof telnetd 2>/dev/null) $(/bin/pidof watchquagga 2>/dev/null) $(/bin/pidof ripd 2>/dev/null); do
                        /bin/kill "$p" 2>/dev/null
                    done
                    echo "[$(/bin/date)] watchdog: optional services stopped" >> "$LOG" 2>/dev/null
                fi
            fi
            wifix_allow_ap_mgmt
            wifix_allow_mesh_node_ssh
            if ! /bin/pidof ddm >/dev/null 2>&1; then
                need_restart=1
                reason="ddm not running"
            elif ! /bin/grep -q ':1FA3 .* 0A ' /proc/net/tcp 2>/dev/null; then
                need_restart=1
                reason="8099 not listening"
            fi
            if [ "$need_restart" -eq 1 ]; then
                for p in $(/bin/pidof websocket 2>/dev/null); do
                    /bin/kill "$p" 2>/dev/null
                done
                for p in $(/bin/pidof ddm 2>/dev/null); do
                    /bin/kill "$p" 2>/dev/null
                done
                /bin/rm -f /tmp/wsappl
                /sbin/start-stop-daemon -S -b -x /usr/bin/ddm
                echo "[$(/bin/date)] watchdog: $reason, ddm restarted" >> "$LOG" 2>/dev/null
            fi
        done
    fi
) >>/dev/null 2>&1 &
