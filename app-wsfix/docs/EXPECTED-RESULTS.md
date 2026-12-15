# Expected results

What "fixed" looks like in the Nokia WiFi app. Values vary with your clients;
the **structure** is what matters.

## Home

```text
Home network - 2.4 / 5 GHz
  <MAIN_SSID>

[ Devices ]            [ WiFi points ]
   N                      X  Online
 Connected                Y  Offline
```

- **Devices → Connected** is non-zero and matches the clients actually on the
  Wi-Fi.
- **WiFi points** shows the gateway + mesh nodes, split online/offline.

Before the fix this card usually showed `0 Connected` and `0 Online`.

## Devices → Connected

A list of rows, each with an icon, hostname and signal bars:

```text
[icon]  <hostname-1>   <category>   ▂▄▆█   >
[icon]  <hostname-2>   <category>   ▂▄▆█   >
[icon]  <hostname-3>   <category>   ▂▄▆█   >
```

Before the fix the tab was empty even though the devices were associated.

Notes:

- Hostnames come from DHCP/device announcements. Unknown devices may show a
  generic name or MAC-derived label.
- The category (e.g. "Other", "Phone", "Computer") is cosmetic and depends on
  the app's device database.
- Inactive/stale rows (`active:"0"`) are intentionally **not** listed. A phone
  that rotates its private Wi-Fi MAC can leave a stale btree row behind; it is
  hidden and ages out.

## Network → Map

```text
        ( Internet )
             |
        [ <GATEWAY> ]
        /     |     \
  [node-a] [node-b] [node-c]
  Normal    Poor     Not connected
```

- Internet node: **Connected**.
- Gateway node: **Connected**.
- Mesh nodes appear under the gateway with their link quality
  (Normal / Poor / Not connected) and a client count badge.

Before the fix the map showed only Internet/gateway, with no mesh nodes.

## Network → WiFi points

Lists the gateway and each node with an online/offline state and signal/backhaul
quality. Should match the mesh nodes shown on the map.

## Profiles (Family profiles)

Out of scope for this fix. The Profiles tab can show its normal onboarding
screen ("Welcome to Family Profiles") regardless of the Connected fix.

## App cold start

After force-quitting the app, the first open should reach the home screen
without **“Can't find your Nokia WiFi device”**. The discovery probes are
answered locally in milliseconds:

```text
GET /login_app.cgi?chk                    ~0.01-0.04 s   (4 in parallel)
GET /get_devmap_cap_status_app.cgi        ~0.01 s
```

A retry should no longer be needed for discovery. The WebSocket connection can
still take 0–1 s to authenticate and ~1 s to push the device list; that is
normal and independent.

## Quick self-check

If **Home** shows a non-zero device count *and* **Devices → Connected** lists
devices *and* **Network → Map** shows the mesh nodes, the backend fix is
working. If only some of these are true, see
[`06-TROUBLESHOOTING.md`](06-TROUBLESHOOTING.md).
