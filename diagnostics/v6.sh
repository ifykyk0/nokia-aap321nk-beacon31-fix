#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
echo "-- ipv6 neighbours (old prefix 2001:db8:1)"; ip -6 neigh show dev br-lan 2>/dev/null | grep -c '2001:db8:1'
echo "-- ipv6 neighbours (new prefix 2001:db8:2)"; ip -6 neigh show dev br-lan 2>/dev/null | grep -c '2001:db8:2'
echo "-- sample"; ip -6 neigh show dev br-lan 2>/dev/null | head -12
echo "-- WAN ipv6 addr"; ip -6 addr show eth0 2>/dev/null | grep inet6
echo "-- default v6 route"; ip -6 route show default 2>/dev/null
echo "-- ping6 google from router"; ping6 -c 5 2001:4860:4860::8888 2>&1 | tail -2
