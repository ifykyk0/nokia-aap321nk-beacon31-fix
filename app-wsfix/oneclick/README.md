# wsfix-oneclick

One-click fix for the **Nokia WiFi app** on the **Nokia AAP321NK** (Beacon 6.4)
home gateway.

If the app cannot find your gateway on first open, or **Devices → Connected**
and **Network → Map / Wi-Fi points** stay empty, this tool installs the same
local backend that this project was verified with — without touching Wi-Fi,
SSIDs, channels or steering.

- GUI: double-click `wsfix-oneclick.exe`
- CLI: `wsfix-oneclick-cli.exe auto --host 192.168.1.1 --password ...`
- Full source: `wsfix-oneclick-src.zip`

## What it does

1. **Patches the router's own `ddm`.** It downloads `/usr/bin/ddm` from *your*
   router, applies the SSID-table ABI fix (plus the Beacon 3.1 model-name fix
   where that build has verified offsets) on your PC, checks the result against
   the known MD5, and only then uploads it. Nothing is redistributed and an
   unknown firmware build is refused.
2. **Installs a boot hook** on the persistent `/configs` partition. It starts
   `ddm` + `websocket`, re-applies the patch after every reboot, and keeps the
   app backend healthy with a 60 s watchdog.
3. **Adds the discovery cache fast path** (`mod_magnet`) so the app's first
   "find my gateway" probe answers immediately instead of timing out.
4. **Optionally installs a local dashboard** at `http://<router>/wsfix/` with
   live clients, mesh nodes, memory and per-client signal history.
5. **Optionally disables telnet + quagga** (unused here; SSH stays enabled).

It backs up an existing install to `/configs/wsfix-backup-*.tar.gz` before
changing anything, keeps the three newest backups, and has a **Rollback**
button that restores the stock `ddm` and removes every file it added.

## Requirements

- Nokia **AAP321NK** gateway running the tested Beacon 6.4 firmware.
- **Root SSH access** to the router (password or private key).
  This tool does **not** unlock the router. If SSH is not enabled yet, use the
  unlock kit first (see the repository's `README.txt` / unlock instructions).
- A way back in if something goes wrong — physical access, or serial/SSH.
  A rollback is one click, but you should always keep a recovery path.
- `ddm` MD5 must be one of:
  - stock `eecae9adc8185a86e0b291b68253c305` → patched (SSID + Beacon name)
  - patched `6a522bd39000d8640d0d88da7ed2ecf8` (SSID-only) → kept
  - patched `cb8c9de269b5557ada155ad8d1daa3ae` (full) → kept
  - stock `353a36d8f1e9662be8800bea7bf72598` → patched (SSID-only)
  - patched `8d31ad2a0a481bd007c77901f571bd17` → kept

Any other build is refused with a clear message and **nothing is changed**.

## GUI usage

1. Run `wsfix-oneclick.exe`.
2. Enter the router IP (default `192.168.1.1`), user (`root`) and either the
   SSH password or a private key.
3. Tick the safety checkbox ("I have a way back in ...").
4. Click **Fix my Nokia app**.
5. Wait for `Backend is healthy.` Open the app → Devices → Connected.

Use **Rollback** to remove everything and restore the stock `ddm`.
**Open dashboard** opens `http://<router>/wsfix/` after a successful install.

## CLI usage

```text
wsfix-oneclick-cli.exe auto --host 192.168.1.1 --password 'your-ssh-password'
wsfix-oneclick-cli.exe auto --host 192.168.1.1 --key %USERPROFILE%\.ssh\id_rsa
wsfix-oneclick-cli.exe auto --host 192.168.1.1 --key id_ed25519 --rollback
wsfix-oneclick-cli.exe --selftest          # payload/paramiko/patch self-check
wsfix-oneclick-cli.exe --version
```

The console build is the same program with a CLI attached; use
`python wsfix_oneclick.py auto ...` if you prefer running from source.

Useful flags: `--no-stop-services` (leave telnet/quagga running),
`--no-dashboard` (skip the local `/wsfix/` dashboard),
`--force` (skip the model-name check), `--timeout <seconds>`.

Every run writes a support log to
`%LOCALAPPDATA%\wsfix-oneclick\runs\YYYYmmdd-HHMMSS.log`. It contains router
output only — no passwords or keys.

## Verification

After installing, the tool checks:

- `ddm` running and `websocket` running as its child,
- port `8099` listening,
- installed `ddm` MD5 is a known patched value,
- `total_ssids >= 1` and at least one active client in the `ddm` table,
- first-open probe latency from the PC.

The same checks are available on the router as
`/configs/wsfix/verify.sh`.

## Troubleshooting

- **"SSH connection failed"** — SSH must already be enabled and reachable. A
  stock, locked AAP321NK needs the unlock kit first; this tool cannot enable
  SSH by itself.
- **"Unknown ddm build"** — your firmware differs from the tested Beacon 6.4
  build. The tool refuses on purpose. Nothing was changed; use the manual
  scripts in the repository only after re-deriving the patch offsets.
- **Windows SmartScreen / antivirus** — the exe is unsigned and PyInstaller
  packed, so SmartScreen may ask for confirmation ("More info → Run anyway").
  Build it yourself with `build.ps1` if you prefer.
- **App still shows old data** — close the app completely (remove from recent
  apps), make sure the phone is on the router's Wi-Fi, then reopen. If needed,
  clear the app's cache/data and log in again.
- **Verification warnings** — open the support log
  (`%LOCALAPPDATA%\wsfix-oneclick\runs\`) and the activity log in the GUI.
  `Rollback` always restores the stock `ddm`.

## Safety notes

- No Wi-Fi, SSID, channel, band-steering or mesh configuration is changed.
- The stock `ddm` is preserved as `/configs/wsfix/ddm.orig`.
- An unknown `ddm` build stops the tool before any change.
- `/configs` is the persistent ubifs partition; `/` and `/etc` are tmpfs and
  reset on reboot, which is why the boot hook is registered through the
  firewall include instead of `/etc/rc.d`.
- The tool needs `paramiko`; the released exe bundles it. Running from source:
  `pip install paramiko`.

## Building

```powershell
cd oneclick
pip install paramiko pyinstaller
powershell -ExecutionPolicy Bypass -File build.ps1
```

`build.ps1` re-syncs `payload/` from `../scripts`, runs the self-test, builds
`dist\wsfix-oneclick.exe` (GUI) plus `dist\wsfix-oneclick-cli.exe` (console),
and writes both to `release\` together with `wsfix-oneclick-src.zip`.

## License

MIT — see `LICENSE`.
