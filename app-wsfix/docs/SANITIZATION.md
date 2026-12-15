# Sanitization

This repo is published publicly. It must not contain anything that identifies
the real network or its owner.

## What was removed

| Data | Placeholder | Notes |
|---|---|---|
| Main Wi-Fi SSID | `<MAIN_SSID>` | normal user network |
| Other/test SSID | `<OTHER_SSID>` | secondary network |
| Default Nokia SSID | `<DEFAULT_NOKIA_SSID>` | format `NOKIA-XXXX-X` |
| Wi-Fi password | `<WIFI_PASSWORD>` | any PSK/passphrase |
| Device serial | `<SERIAL>` | gateway or node |
| MAC address | `AA:BB:CC:DD:EE:FF` | locally administered example |
| Router LAN IP | `<ROUTER_IP>` | e.g. `192.168.1.1` |
| Public IP | `<PUBLIC_IP>` | WAN address |
| Real hostnames | `phone`, `tablet`, `laptop` | generic role names |
| Gateway name | `<GATEWAY>` | generic |

## What is kept

- Private LAN ranges such as `192.168.1.0/24` are **examples only**.
- Binary offsets, instruction words and MD5 hashes are real and safe to publish
  (they are not secrets).
- Commands are real and were tested.

## Rules for contributors

1. Never commit a config backup (`*.tar.gz`), `uci export`, `ddmcli` dumps, or a
   hostapd dump without redaction.
2. Never commit a screenshot without checking the SSID, MAC and IP in the status
   bar and in the app.
3. Never commit raw `tcpdump` captures; they contain MACs, IPs and hostnames.
4. Mask secrets in shell output:

   ```sh
   uci show wireless | sed -E "s/(key|password|passphrase|psk|sae_password)='[^']*'/\1='***'/g"
   ```

5. Mask MAC addresses in saved logs:

   ```sh
   sed -E "s/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/AA:BB:CC:DD:EE:FF/g"
   ```

6. Use the GitHub noreply email for commits:

   ```sh
   git config user.email "ifykyk0@users.noreply.github.com"
   ```

7. Run a grep before every push:

   ```sh
   grep -RInE "([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}" .
   grep -RInE "([0-9]{1,3}\.){3}[0-9]{1,3}" .
   grep -RIni "passphrase|password|psk|serial|ssid" .
   ```

   Review every hit. Example MACs/ranges are fine; real ones are not.

## Verify the published tree

```sh
git grep -nE "([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}" HEAD
git grep -niE "password|passphrase|psk|ssid|serial" HEAD
```

Then open the rendered page on GitHub and read it once. A renderer or an image
can leak what text search misses.

## If something leaks

1. Rotate the credential (change the Wi-Fi password, rotate the token).
2. Rewrite history with `git filter-repo`, or delete and recreate the repo.
3. Force-push the cleaned history.
4. Assume the leaked value is public forever. Rotation matters more than
   deletion.
