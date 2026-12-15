# Mesh Node Access (SSH + Web UI)

This note documents a practical way to access Nokia `AAP321NK` mesh nodes on a
local LAN: SSH access pattern, how to reach the gateway through a node, and how
to enable the node's LuCI web UI when it is installed but not running.

It is written for a lab/LAN setup. Do not expose the node web UI or SSH to the
internet.

## Topology (example)

| Role | Example LAN IP | Notes |
|---|---|---|
| Gateway | `<ROUTER_LAN_IP>` (example `192.168.1.1`) | Main router |
| Node A | `<NODE_A_LAN_IP>` (example `192.168.1.4`) | Mesh extender with SSH reachable |
| Node B | `<NODE_B_LAN_IP>` (example `192.168.1.3`) | Mesh extender; SSH/web UI may be disabled |

Replace placeholders with your own LAN addresses. Do not publish real public
IPs, MAC addresses, serial numbers, or credentials.

## 1. Find the nodes

From the gateway:

```sh
ip neigh show dev br-lan
brctl showmacs br-lan
```

From Windows (same LAN):

```powershell
ping 192.168.1.1
ping 192.168.1.3
ping 192.168.1.4
```

## 2. SSH access patterns

### Direct SSH to a reachable node

```powershell
ssh root@<NODE_A_LAN_IP>
```

### Reach the gateway through a reachable node (ProxyJump)

If direct SSH to the gateway is blocked from your PC, but the node is reachable:

```powershell
ssh -J root@<NODE_A_LAN_IP> root@<ROUTER_LAN_IP>
```

Example:

```powershell
ssh -J root@192.168.1.4 root@192.168.1.1
```

### Notes

- `scp` may need legacy SCP mode on these devices:

  ```powershell
  scp -O -J root@<NODE_A_LAN_IP> .\localfile root@<ROUTER_LAN_IP>:/tmp/localfile
  ```

- Avoid long inline remote shell commands with nested quotes from PowerShell.
  Prefer a small script uploaded with `scp -O`, then run `sh /tmp/script.sh`.
- Do not guess passwords or attempt credentials on a node you do not own/manage.

## 3. Check whether web UI is running on a node

On the node (SSH session):

```sh
netstat -lntp | grep -E ':80|:443|:8080'
uci show uhttpd
ls /etc/init.d/ | grep uhttpd
ps w | grep [u]httpd
```

If `uhttpd` is installed/configured but not listening, the web UI package is
present but the service is not running.

## 4. Enable LuCI/uhttpd web UI on the node

This was tested on an AAP321NK node where `uhttpd` and `/www` were already
present.

### Backup config

```sh
cp /etc/config/uhttpd /etc/config/uhttpd.bak-webui 2>/dev/null
```

### Make it reachable from LAN

```sh
uci set uhttpd.main.rfc1918_filter='0'
uci set uhttpd.main.redirect_https='0'
uci commit uhttpd
```

Why:
- `rfc1918_filter='0'` allows access from RFC1918 LAN clients (for example
  `192.168.x.x`).
- `redirect_https='0'` avoids HTTPS redirect issues when no valid cert/key is
  present.

### Create/init service (if missing)

If `/etc/init.d/uhttpd` does not exist, create it:

```sh
cat > /etc/init.d/uhttpd <<'EOF'
#!/bin/sh /etc/rc.common
START=50
USE_PROCD=1

start_service() {
	procd_open_instance
	procd_set_param command /usr/sbin/uhttpd -f -h /www -p 0.0.0.0:80 -p '[::]:80' -x /cgi-bin -t 60 -T 30 -k 20 -A 1
	procd_set_param respawn
	procd_close_instance
}
EOF
chmod +x /etc/init.d/uhttpd
```

### Enable and start

```sh
/etc/init.d/uhttpd enable
/etc/init.d/uhttpd start
```

### Verify

```sh
netstat -lntp | grep ':80'
```

Expected:

```text
tcp ... 0.0.0.0:80 ... LISTEN ... /usr/sbin/uhttpd
```

From another LAN device/browser:

```text
http://<NODE_LAN_IP>/
```

## 5. Set/reset the web UI password

The LuCI web UI uses the device's local user password (commonly `root`). If the
password is unknown, set a new one over SSH:

```sh
passwd
```

Non-interactive (use with care):

```sh
printf 'root:%s\n' '<NEW_STRONG_PASSWORD>' | chpasswd
```

Do not store plaintext passwords in scripts committed to a public repo.

## 6. If node has no SSH access

If a node is reachable on LAN but SSH/web UI is not available:

- Do **not** guess credentials.
- Check whether the node is managed by the Nokia app/gateway mesh UI.
- If the node was previously configured via TR-069/ACS, the same mechanism may be
  needed to push config changes.
- As a last resort, use vendor recovery/reset procedures (this may erase node
  config).

## 7. Rollback (disable web UI)

```sh
/etc/init.d/uhttpd stop
/etc/init.d/uhttpd disable
rm -f /etc/rc.d/*uhttpd
mv /etc/config/uhttpd.bak-webui /etc/config/uhttpd 2>/dev/null
```

If you only want to keep it installed but LAN-restricted, restore the original
`uhttpd` config backup instead.

## 8. Failsafe (UART) persistent key-only SSH on AAP321NK

Use this only when a node has no working SSH. It needs the UART console and a
power cycle; there is no network trigger for OpenWrt failsafe on this build.

### 8.1 Enter failsafe

At the UART console wait for `Press the [f] key and hit [enter] to enter failsafe mode`,
press `f` then `Enter`, and you land in `root@(none):/#`.

### 8.2 Mount the persistence volumes

```sh
mount_root
mount -o remount,rw /
mknod /dev/nandri c 241 0 2>/dev/null
ubiattach /dev/ubi_ctrl -m 15 -d 15
mount -t ubifs ubi15_0 /configs
```

`/etc/dropbear` and `/etc/config/dropbear` are restored at boot from
`/configs/overlay/...` (vendor `OverlayParams.OverlayPersistentFileList` in
`/rom/etc/HB_Config.json`), so the key must live in `/configs/overlay`.

### 8.3 Install the key and dropbear config

```sh
mkdir -p /configs/overlay/etc/dropbear
echo "ssh-ed25519 AAAA... your-comment" > /configs/overlay/etc/dropbear/authorized_keys
chmod 700 /configs/overlay/etc/dropbear
chmod 600 /configs/overlay/etc/dropbear/authorized_keys

cat > /configs/overlay/etc/config/dropbear <<'EOF'
config dropbear
	option PasswordAuth 'off'
	option RootPasswordAuth 'off'
	option Port '22'
	option IdleTimeout '300'
EOF

sync
```

Notes:

- The vendor dropbear init has **no `AuthorizedKeysFile` option**; an
  `option AuthorizedKeysFile ...` line is ignored. dropbear always reads
  `/etc/dropbear/authorized_keys`, which the boot process fills from
  `/configs/overlay/etc/dropbear/authorized_keys`.
- Write a complete `config dropbear` section. `uci set dropbear.@dropbear[0]...`
  on a board with no section produces an empty config and **dropbear never
  starts** (port 22 closed).
- Optional safety net for the first boot: `passwd` (set a password) and keep
  `PasswordAuth 'on'` / `RootPasswordAuth 'on'`; switch both to `off` after key
  auth is confirmed.

### 8.4 Reboot and verify

```sh
sync
reboot
```

After ~3 minutes:

```powershell
ssh-keygen -R <NODE_LAN_IP>          # host key changes after a factory reset
ssh -i "$env:USERPROFILE\.ssh\id_ed25519" root@<NODE_LAN_IP>
```

Inside the node:

```sh
ps w | grep [d]ropbear          # flags should include -s -g (key-only)
md5sum /etc/dropbear/authorized_keys /configs/overlay/etc/dropbear/authorized_keys
```

Then reboot once more and repeat; the key must still work (this is the real
persistence test).

### 8.5 Close the telnet fallback

The vendor `S50telnet` init starts `telnetd` on 23 whenever the node looks
unprovisioned, and it comes back after every reboot:

- `/etc` is volatile on these nodes (only `/configs` survives a reboot), so
  writing `/etc/wssh_guard.sh`, `/etc/init.d/...` or `/etc/rc.d/...` does not
  stick.
- `/etc/init.d/telnet` and `/etc/rc.d/S50telnet` are recreated at boot.
- The vendor `crond` instances (`-c /configs/wifi`, `-c /tmp/wifiSched`,
  `-c /tmp/syslog-ng/cron`) did **not** execute a job appended to
  `/configs/wifi/root` in testing, so cron is not a reliable guard.

Block it in the firewall instead. `/etc/config/firewall` is in the vendor's
persistent list, and fw3 includes run after the vendor stage:

```sh
mkdir -p /configs/wssh
cat > /configs/wssh/fw_block_telnet.sh <<'EOF'
#!/bin/sh
iptables -C INPUT -p tcp --dport 23 -j DROP 2>/dev/null || \
    iptables -I INPUT 1 -p tcp --dport 23 -j DROP 2>/dev/null
exit 0
EOF
chmod 755 /configs/wssh/fw_block_telnet.sh

uci add firewall include
uci set firewall.@include[-1].path='/configs/wssh/fw_block_telnet.sh'
uci set firewall.@include[-1].type='script'
uci set firewall.@include[-1].reload='1'
uci commit firewall
/etc/init.d/firewall reload
```

Verify after a reboot:

```sh
iptables -S INPUT | grep 'dport 23'    # -A INPUT -p tcp --dport 23 -j DROP
netstat -ltn | grep -E ':22|:23'       # telnetd may still listen, but 23 is dropped
```

From a LAN client: `tcp22=True`, `tcp23=False`. The DROP lands above the
vendor `INPUT_LAN_ACCESS ... --dport 23 -j ACCEPT`, so the vendor ACCEPT does
not matter. Verified on three nodes across reboot.

### 8.6 When the `/configs/overlay` method does not stick

If the key disappears after every reboot and `/etc/config/dropbear` comes back
with vendor defaults, the unit is stuck in a half-onboarded state (gateway
topology shows `isOnline 0` / empty `software-version` while the node pings).
Then a clean re-onboard is required — on that node only, in failsafe:

```sh
fw_setenv factory_reset_flag 2
firstboot
sync
reboot
```

> `firstboot` erases node settings and requires re-onboarding from the Nokia
> app. Never run it on a working gateway or node.

After onboarding completes, repeat 8.2-8.4.

### 8.7 Gateway must allow LAN -> node SSH

The gateway's vendor bridge filter isolates its own client VAPs from the rest
of the bridge (`ebtables -L FORWARD`: `-i ath0 -o ! eth0+ -j DROP`), so a PC on
the gateway SSID cannot reach a mesh node on TCP 22 even when the gateway
itself can. The `wsfix` boot hook inserts ACCEPT rules above those DROPs for
the IPs listed in `/configs/wsfix/mesh_node_ssh_ips`:

```sh
cat /configs/wsfix/mesh_node_ssh_ips   # one IPv4 per line, e.g. 192.168.1.7
```

`sh /configs/wsfix/verify.sh` should report
`PASS  mesh node SSH allowed from gateway Wi-Fi`.

## Security notes

- Keep management access on LAN only.
- Use a strong unique password.
- Prefer HTTPS with a valid certificate if you expose management beyond a
  trusted LAN (not recommended).
- Re-check after firmware updates: custom init scripts/config may be overwritten.
