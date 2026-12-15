#!/bin/sh
#
# 01-backup.sh - save the config files needed for rollback
#
# Usage:
#   sh 01-backup.sh [label]
#
# Example:
#   sh 01-backup.sh before
#
# The archive is written to /tmp and contains SSIDs, PSKs and MAC addresses.
# Copy it off the device, then delete it. NEVER commit it to a public repo.

set -eu

LABEL="${1:-backup}"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="/tmp/${LABEL}-${STAMP}.tar.gz"

FILES=""
for f in \
  /etc/config/wireless \
  /etc/config/network \
  /etc/config/firewall \
  /etc/config/dhcp \
  /etc/config/system \
  /etc/config/ssid-steering \
  /etc/config/mcsd
do
  if [ -f "$f" ]; then
    FILES="$FILES ${f#/}"
  fi
done

if [ -z "$FILES" ]; then
  echo "ERROR: no config files found" >&2
  exit 1
fi

echo "Creating archive..."
# shellcheck disable=SC2086
tar czf "$OUT" -C / $FILES

echo
echo "Backup written: $OUT"
echo "Size: $(wc -c < "$OUT") bytes"
echo
echo "Contents:"
tar tzf "$OUT"
echo
echo "Copy it off the device now, for example:"
echo "  scp root@192.168.1.1:$OUT ."
echo
echo "WARNING: this archive contains secrets. Do not publish it."
