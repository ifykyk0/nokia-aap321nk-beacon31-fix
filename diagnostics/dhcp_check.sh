#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
echo "-- leases count"
wc -l < /tmp/dhcp.leases 2>/dev/null
cat /tmp/dhcp.leases 2>/dev/null | awk '{print $3, $4}' | sort -k2 | head -30
echo "-- dhcp pool"
grep -iE 'start=|limit=|leasetime' /var/etc/dnsmasq.conf* /etc/config/dhcp 2>/dev/null | head -8
echo "-- radvd"
cat /etc/radvd.conf 2>/dev/null
echo "-- ipv6 route"
ip -6 route 2>/dev/null | head -10
echo "-- 2.4 clients per unit not possible here"
