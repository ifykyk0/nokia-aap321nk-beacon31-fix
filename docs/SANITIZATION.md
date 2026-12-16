# Sanitization

This repository is public. Nothing in it identifies the real network, the real
devices or their owner.

## What was replaced

| Data | Placeholder | Example in this repo |
|---|---|---|
| Wi-Fi SSIDs (main, default, backhaul, test) | `<MAIN_SSID>`, `<DEFAULT_NOKIA_SSID>`, `<BACKHAUL_SSID>`, `<TEST_SSID>` | — |
| Wi-Fi password / PSK / passphrase | `<WIFI_PASSWORD>` | — |
| Root / web password | `<ROOT_PASSWORD>` | — |
| Device serial number | `<SERIAL>` | — |
| MAC addresses | `AA:BB:CC:DD:EE:FF`, or `02:00:00:00:00:NN` when several had to stay distinct | `AA:BB:CC:DD:EE:FF` |
| LAN addresses | `192.168.1.0/24` (documentation range for a home LAN) | `192.168.1.1` |
| Public IPv4 | `<PUBLIC_IP>` | — |
| Global IPv6 prefix | `2001:db8::/64` (documentation prefix) | `2001:db8::/64` |
| Hostnames / device names | `gateway`, `node-a`, `node-b`, `laptop`, `phone`, `tablet` | `laptop` |
| Personal e-mail | not present; commits use a GitHub noreply address | — |

## What is kept on purpose

- Channel numbers, widths, dBm values, PHY rates and timings — they are
  measurements, not identifiers, and they are the whole point of the document.
- Private address ranges (`192.168.1.0/24`, `192.0.0.0/27`) as examples.
- Firmware versions and md5 hashes of the **vendor binaries** (`ddm`,
  `libnal.so`). These identify a firmware build, not a person or a unit. They
  are required for the patcher to decide whether it is safe to touch a binary.
- The name of the hardware model (AAP321NK / Beacon 3.1).

## What is never in this repository

- `/configs/wssh/backup-*` and `/configs/wsfix/ddm.orig` dumps from a real unit
  (they contain SSIDs, PSKs and the vendor DM database).
- `hostapd` configs with real `wpa_passphrase` lines.
- `/etc/shadow`, `/etc/config/dropbear`, SSH private keys.
- The dashboard password and the gateway→node key: both live only on the router
  (`/configs/wsfix/dashboard_auth.lua`, `/configs/wsfix/id_node`). The scripts
  take a password as an argument; no default or example password is baked in.
- DHCP lease tables, conntrack dumps and packet captures from a real network.

## How this was checked

Every text file was scanned for the patterns below before publishing. The same
commands are useful if you fork this and add your own notes:

```sh
# MAC addresses
grep -rnE '\b([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\b' . | grep -v 'AA:BB:CC:DD:EE:FF'

# serials
grep -rn 'ANKAPB' .

# real LAN / WAN addresses
grep -rnE '192\.168\.(?!1\.)' .      # anything that is not the 192.168.1.x example

# global IPv6 (documentation prefix is 2001:db8::/64)
grep -rnE '([0-9a-f]{1,4}:){3,}[0-9a-f]{1,4}' . | grep -v '2001:db8'

# credentials
grep -rnE '(password|passphrase|psk|key)[[:space:]]*=' . | grep -viE '<|xxx|example'

# e-mail addresses
grep -rnE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' .
```

## If you adapt this to your own unit

1. Keep your real values in a file that is **not** in the repository
   (`.env`, `/configs/wsfix/roam.conf`, a local `hosts` file).
2. Add that file to `.gitignore` **before** the first commit.
3. Never commit `/configs/wssh/backup-*` — a wireless backup contains the PSK in
   cleartext.
4. If you already published something by mistake, rotate the PSK and the root
   password; removing the commit is not enough, GitHub keeps the objects
   reachable by SHA for a while.
