# Sanitization

This repo is published publicly. It must not contain anything that identifies the real network or its owner.

## What was removed

| Data | Placeholder | Notes |
|---|---|---|
| Main Wi-Fi SSID | `<MAIN_SSID>` | The normal user network |
| Test SSID | `<TEST_SSID>` | The unused/test network that was disabled |
| Default Nokia SSID | `<DEFAULT_NOKIA_SSID>` | Format `NOKIA-XXXX-X` |
| Backhaul SSID | `<BACKHAUL_SSID>` | Mesh backhaul network |
| Wi-Fi password | `<WIFI_PASSWORD>` | Any PSK/passphrase |
| Device serial | `<SERIAL>` | Gateway or node serial |
| MAC address | `AA:BB:CC:DD:EE:FF` | Locally administered example |
| Public IP | `<PUBLIC_IP>` | WAN address |
| Personal email | not present | Commits use a GitHub noreply address |
| Real hostnames | `gateway`, `node-a`, `node-b` | Generic role names |

## What is kept

- Private LAN IP ranges such as `192.168.1.0/24` and `192.0.0.0/27` are examples only. They are not secrets, but they are still only examples.
- Channel numbers, widths, dBm values, PHY rates and timings are real measurements and are safe to publish.
- Commands are real and were tested.

## Rules for contributors

1. Never commit a config backup (`*.tar.gz`), `uci export`, or a hostapd dump without redaction.
2. Never commit a screenshot without checking the SSID, MAC and IP in the status bar.
3. Mask secrets in shell output:

   ```sh
   uci show wireless | sed -E "s/(key|password|passphrase|psk|sae_password)='[^']*'/\1='***'/g"
   ```

4. Mask MAC addresses in saved logs:

   ```sh
   sed -E "s/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/AA:BB:CC:DD:EE:FF/g"
   ```

5. Use the GitHub noreply email for commits:

   ```sh
   git config user.email "ifykyk0@users.noreply.github.com"
   ```

6. Run a grep before every push:

   ```sh
   grep -RInE "([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}" .
   grep -RInE "([0-9]{1,3}\.){3}[0-9]{1,3}" .
   grep -RIn "passphrase|password|psk|serial" .
   ```

   Review every hit. Example MACs and LAN ranges are fine; real ones are not.

## Verify the published tree

```sh
git grep -nE "([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}" HEAD
git grep -niE "password|passphrase|psk|ssid|serial" HEAD
```

Then open the rendered page on GitHub and read it once. A renderer or an image can leak what text search misses.

## If something leaks

1. Rotate the credential (change the Wi-Fi password, rotate the token).
2. Rewrite history with `git filter-repo` or delete and recreate the repo.
3. Force-push the cleaned history.
4. Assume the leaked value is public forever. Rotation matters more than deletion.
