#!/usr/bin/env python3
"""One-click Nokia AAP321NK app-sync fix.

Fixes the three local backend problems behind the Nokia WiFi app's

  * "Can't find your Nokia WiFi device" on the first open,
  * empty **Devices -> Connected**, and
  * empty **Network -> Map / Wi-Fi points**

by installing the same backend this project was verified with:

  1. a ddm SSID-table ABI patch (downloaded from your router, patched on this
     PC, MD5-verified, then uploaded),
  2. a boot hook on the persistent /configs partition that starts ddm +
     websocket and re-applies the patch after every reboot,
  3. a mod_magnet fast path for the app's first-open discovery probes,
  4. the optional local dashboard at http://<router>/wsfix/.

Two front ends:

  * GUI  - double-click ``wsfix-oneclick.exe`` (or run this file)
  * CLI  - ``python wsfix_oneclick.py auto --host 192.168.1.1 --password ...``

Requirements: root SSH access to the router (password or private key), and a
way back in (physical/serial) in case you need to roll back.  The patch is
build-specific: the tool refuses to touch an unknown ``ddm`` MD5.

Nothing here changes Wi-Fi, steering, channels or SSIDs.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import queue
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import ddm_patch  # noqa: E402

APP_NAME = "wsfix-oneclick"
VERSION = "1.1.0"

DEFAULT_HOST = "192.168.1.1"
REMOTE_TMP = "/tmp/wsfix_oneclick"
REMOTE_CONFIG = "/configs/wsfix"
FLAG_STOP_SERVICES = REMOTE_CONFIG + "/stop_optional_services"

PAYLOAD_FILES = [
    "scripts/ws_app_boot.sh",
    "scripts/install-hook.sh",
    "scripts/verify.sh",
    "scripts/99-rollback.sh",
    "scripts/appcache/appcache.lua",
    "scripts/appcache/appcache_refresh.sh",
    "scripts/appcache/install_appcache.sh",
    "scripts/dashboard/api.cgi",
    "scripts/dashboard/index.html",
    "scripts/dashboard/install_dashboard.sh",
    "scripts/dashboard/node_temp_poll.sh",
    "scripts/dashboard/dashboard_auth.sh",
]


class FixError(Exception):
    pass


class Cancelled(Exception):
    pass


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def payload_dir() -> str:
    base = getattr(sys, "_MEIPASS", HERE)
    return os.path.join(base, "payload")


def read_payload(rel: str) -> bytes:
    with open(os.path.join(payload_dir(), rel), "rb") as f:
        return f.read()


def md5_bytes(data: bytes) -> str:
    return hashlib.md5(data).hexdigest()


def run_dir() -> str:
    base = os.environ.get("LOCALAPPDATA") or os.environ.get("XDG_STATE_HOME")
    if not base:
        base = os.path.join(os.path.expanduser("~"), ".local", "state")
    path = os.path.join(base, APP_NAME, "runs")
    os.makedirs(path, exist_ok=True)
    return path


class Logger:
    """Writes every line to a support log and forwards it to the UI/CLI."""

    def __init__(self, sink=None):
        self.sink = sink
        self.path = os.path.join(
            run_dir(), time.strftime("%Y%m%d-%H%M%S") + ".log")
        self.fh = open(self.path, "a", encoding="utf-8")
        self.lock = threading.Lock()

    def __call__(self, message: str) -> None:
        line = "[%s] %s" % (time.strftime("%H:%M:%S"), message)
        with self.lock:
            self.fh.write(line + "\n")
            self.fh.flush()
        if self.sink:
            self.sink(line)

    def close(self) -> None:
        try:
            self.fh.close()
        except Exception:
            pass


@dataclass
class Options:
    host: str = DEFAULT_HOST
    port: int = 22
    user: str = "root"
    password: str = ""
    key: str = ""
    dashboard: bool = True
    stop_services: bool = True
    force: bool = False
    rollback: bool = False
    timeout: int = 240


# ---------------------------------------------------------------------------
# SSH transport (dropbear on the router has no SFTP; use cat over exec)
# ---------------------------------------------------------------------------

class Router:
    def __init__(self, opts: Options, log):
        self.opts = opts
        self.log = log
        self.client = None

    # -- connection ------------------------------------------------------
    def connect(self) -> None:
        try:
            import paramiko
        except Exception as exc:  # pragma: no cover - build issue only
            raise FixError("paramiko is not available: %s" % exc)

        attempts = []
        if self.opts.key:
            attempts.append(("key", {
                "key_filename": os.path.expanduser(self.opts.key),
                "passphrase": self.opts.password or None,
            }))
        if self.opts.password:
            attempts.append(("password", {"password": self.opts.password}))
        if not attempts:
            attempts.append(("default keys", {
                "look_for_keys": True,
                "allow_agent": True,
            }))

        last = None
        self.log("Connecting to %s@%s:%d ..."
                 % (self.opts.user, self.opts.host, self.opts.port))
        for label, kwargs in attempts:
            client = paramiko.SSHClient()
            client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
            try:
                client.connect(
                    self.opts.host, port=self.opts.port,
                    username=self.opts.user, timeout=10,
                    banner_timeout=20, auth_timeout=20, **kwargs)
                self.client = client
                self.log("Connected (%s authentication)." % label)
                return
            except paramiko.AuthenticationException as exc:
                last = exc
                self.log("%s authentication rejected." % label)
            except Exception as exc:
                last = exc
                self.log("%s failed: %s" % (label, exc))
            finally:
                if self.client is not client:
                    try:
                        client.close()
                    except Exception:
                        pass
        raise FixError(
            "SSH connection failed: %s\n\n"
            "Check the router IP, port, user and password/key. This tool "
            "needs root SSH access; it cannot unlock a locked router." % last)

    def close(self) -> None:
        if self.client is not None:
            try:
                self.client.close()
            except Exception:
                pass
            self.client = None

    def _open(self):
        if self.client is None:
            raise FixError("not connected")
        return self.client.get_transport().open_session()

    # -- commands --------------------------------------------------------
    def run(self, command: str, timeout: int = 60):
        """Run a command, returning (rc, stdout, stderr) as text."""
        chan = self._open()
        chan.settimeout(10)
        chan.exec_command(command)
        out = bytearray()
        err = bytearray()
        deadline = time.monotonic() + timeout
        while True:
            if chan.recv_ready():
                out += chan.recv(65536)
                continue
            if chan.recv_stderr_ready():
                err += chan.recv_stderr(65536)
                continue
            if chan.exit_status_ready():
                while chan.recv_ready():
                    out += chan.recv(65536)
                while chan.recv_stderr_ready():
                    err += chan.recv_stderr(65536)
                break
            if time.monotonic() > deadline:
                chan.close()
                raise FixError("command timed out after %ss: %s"
                               % (timeout, command))
            time.sleep(0.02)
        rc = chan.recv_exit_status()
        chan.close()
        return (rc, out.decode("utf-8", "replace"),
                err.decode("utf-8", "replace"))

    def md5(self, remote: str) -> str:
        rc, out, _ = self.run("md5sum '%s' 2>/dev/null" % remote, timeout=30)
        parts = out.split()
        return parts[0] if rc == 0 and parts else ""

    def exists(self, remote: str) -> bool:
        rc, _, _ = self.run("test -e '%s'" % remote, timeout=15)
        return rc == 0

    def mkdir(self, remote: str) -> None:
        rc, _, err = self.run("mkdir -p '%s'" % remote, timeout=15)
        if rc != 0:
            raise FixError("mkdir %s failed: %s" % (remote, err.strip()))

    # -- transfer --------------------------------------------------------
    def put_bytes(self, data: bytes, remote: str, mode: str | None = None,
                  timeout: int = 180) -> None:
        chan = self._open()
        chan.settimeout(10)
        chan.exec_command("cat > '%s'" % remote)
        view = memoryview(data)
        sent = 0
        deadline = time.monotonic() + timeout
        while sent < len(data):
            if time.monotonic() > deadline:
                chan.close()
                raise FixError("upload timed out: %s" % remote)
            try:
                n = chan.send(view[sent:sent + 32768])
            except Exception as exc:
                chan.close()
                raise FixError("upload failed (%s): %s" % (remote, exc))
            if n <= 0:
                time.sleep(0.01)
                continue
            sent += n
        try:
            chan.shutdown_write()
        except Exception:
            pass
        err = bytearray()
        while not chan.exit_status_ready():
            if chan.recv_stderr_ready():
                err += chan.recv_stderr(65536)
            time.sleep(0.02)
        if chan.recv_stderr_ready():
            err += chan.recv_stderr(65536)
        rc = chan.recv_exit_status()
        chan.close()
        if rc != 0:
            raise FixError("upload failed (%s): %s"
                           % (remote, err.decode("utf-8", "replace").strip()))
        if mode:
            rc2, _, err2 = self.run("chmod %s '%s'" % (mode, remote),
                                    timeout=15)
            if rc2 != 0:
                raise FixError("chmod %s %s failed: %s"
                               % (mode, remote, err2.strip()))

    def get_bytes(self, remote: str, timeout: int = 180) -> bytes:
        chan = self._open()
        chan.settimeout(10)
        chan.exec_command("cat '%s'" % remote)
        data = bytearray()
        err = bytearray()
        deadline = time.monotonic() + timeout
        while True:
            if chan.recv_ready():
                data += chan.recv(65536)
                continue
            if chan.recv_stderr_ready():
                err += chan.recv_stderr(65536)
                continue
            if chan.exit_status_ready():
                while chan.recv_ready():
                    data += chan.recv(65536)
                while chan.recv_stderr_ready():
                    err += chan.recv_stderr(65536)
                break
            if time.monotonic() > deadline:
                chan.close()
                raise FixError("download timed out: %s" % remote)
            time.sleep(0.02)
        rc = chan.recv_exit_status()
        chan.close()
        if rc != 0:
            raise FixError("download failed (%s): %s"
                           % (remote, err.decode("utf-8", "replace").strip()))
        return bytes(data)


# ---------------------------------------------------------------------------
# Installer
# ---------------------------------------------------------------------------

class Installer:
    def __init__(self, opts: Options, log, status, cancel=None):
        self.opts = opts
        self.log = log
        self.status = status
        self.cancel = cancel or threading.Event()
        self.need_patch = False

    def _check_cancel(self) -> None:
        if self.cancel.is_set():
            raise Cancelled()

    def execute(self) -> dict:
        router = Router(self.opts, self.log)
        router.connect()
        try:
            if self.opts.rollback:
                return self._rollback(router)
            return self._install(router)
        finally:
            router.close()

    # -- preflight -------------------------------------------------------
    def _preflight(self, r: Router) -> None:
        self.status("Checking router ...")
        rc, out, _ = r.run(
            "cat /proc/sys/kernel/hostname 2>/dev/null; echo; "
            "cat /tmp/.meshGwInfo.txt 2>/dev/null; echo; "
            "uname -m 2>/dev/null; uname -r 2>/dev/null", timeout=20)
        summary = " | ".join(x.strip() for x in out.splitlines() if x.strip())
        self.log("Router: %s" % (summary or "unknown"))
        if "AAP321NK" not in out:
            self.log("WARNING: this router did not identify itself as AAP321NK.")
            if not self.opts.force:
                raise FixError(
                    "This does not look like a Nokia AAP321NK. Tick 'Force' "
                    "only if you are sure the firmware is the tested build.")

        rc, out, _ = r.run("md5sum /usr/bin/ddm 2>/dev/null", timeout=20)
        digest = out.split()[0] if out.split() else ""
        self.log("ddm md5: %s" % (digest or "not found"))
        if not digest:
            raise FixError("/usr/bin/ddm was not found; unsupported firmware.")
        if ddm_patch.is_original(digest):
            self.need_patch = True
            self.log("Stock ddm detected; the ABI patch will be applied.")
        elif ddm_patch.is_patched(digest):
            self.need_patch = False
            self.log("ddm is already patched; the existing copy will be kept.")
        else:
            raise FixError(
                "Unknown ddm build (%s).\n\n"
                "The ABI patch is verified only for these AAP321NK builds:\n"
                "  %s\n\n"
                "Refusing to overwrite an unknown binary. Nothing was changed."
                % (digest, ddm_patch.describe_supported().replace(", ", "\n  ")))

        rc, out, _ = r.run("mount | grep ' /configs ' || true", timeout=20)
        if "ubifs" not in out:
            self.log("WARNING: /configs does not look like the persistent ubifs "
                     "partition; changes may not survive a reboot.")

        rc, out, _ = r.run("df -k /configs 2>/dev/null | tail -1", timeout=20)
        self.log("configs space: %s" % out.strip())

    # -- install ---------------------------------------------------------
    def _install(self, r: Router) -> dict:
        self._preflight(r)
        self._check_cancel()

        # Back up an existing install first (persistent, easy manual restore).
        if r.exists(REMOTE_CONFIG):
            self.status("Backing up the existing wsfix install ...")
            stamp = time.strftime("%Y%m%d-%H%M%S")
            backup = "/configs/wsfix-backup-%s.tar.gz" % stamp
            rc, _, err = r.run(
                "tar -czf '%s' -C /configs wsfix 2>&1" % backup, timeout=120)
            if rc == 0:
                self.log("Backup: %s" % backup)
                # Keep the three newest backups; /configs is only ~26 MB.
                r.run(
                    "ls -1t /configs/wsfix-backup-*.tar.gz 2>/dev/null | "
                    "tail -n +4 | while read f; do rm -f \"$f\"; done",
                    timeout=30)
            else:
                self.log("WARNING: backup failed: %s" % err.strip())

        self.status("Preparing directories ...")
        r.mkdir(REMOTE_CONFIG)
        r.mkdir(REMOTE_TMP + "/scripts/appcache")
        r.mkdir(REMOTE_TMP + "/scripts/dashboard")

        # ddm: patch on the PC, verify, upload.
        if self.need_patch:
            self.status("Downloading and patching ddm ...")
            original = r.get_bytes("/usr/bin/ddm")
            if not ddm_patch.is_original(md5_bytes(original)):
                raise FixError(
                    "The downloaded ddm is not one of the supported stock MD5s "
                    "(transfer problem or the router changed mid-run). "
                    "Nothing was changed.")
            try:
                patched, how = ddm_patch.patch_bytes(original)
            except ddm_patch.PatchError as exc:
                raise FixError("ddm patch failed: %s" % exc)
            self.log("ddm patch: %s (%s)" % (how, md5_bytes(patched)))
            if how == "patched-ssid":
                self.log("Note: this build has no verified Beacon model-name "
                         "patch; Connected/Map get the SSID fix only.")
            r.put_bytes(original, REMOTE_CONFIG + "/ddm.orig", mode="644")
            r.put_bytes(patched, REMOTE_CONFIG + "/ddm.patched", mode="755")
            if r.md5(REMOTE_CONFIG + "/ddm.patched") != md5_bytes(patched):
                raise FixError("Uploaded ddm.patched failed MD5 verification.")
        else:
            self.status("Keeping the already-patched ddm ...")
            if not r.exists(REMOTE_CONFIG + "/ddm.patched"):
                data = r.get_bytes("/usr/bin/ddm")
                r.put_bytes(data, REMOTE_CONFIG + "/ddm.patched", mode="755")
            if not r.exists(REMOTE_CONFIG + "/ddm.orig"):
                self.log("WARNING: /configs/wsfix/ddm.orig is missing; rollback "
                         "will not be able to restore the stock ddm.")

        # Payload.
        self.status("Uploading fix files ...")
        for rel in PAYLOAD_FILES:
            self._check_cancel()
            data = read_payload(rel)
            remote = REMOTE_TMP + "/" + rel
            mode = "755" if (rel.endswith(".sh") or rel.endswith(".cgi")) else "644"
            r.put_bytes(data, remote, mode=mode)
            got = r.md5(remote)
            if got != md5_bytes(data):
                raise FixError("Upload verification failed for %s (got %s)"
                               % (rel, got or "no md5"))
        self.log("Uploaded %d files and verified every MD5." % len(PAYLOAD_FILES))

        # Optional service cleanup is opt-in via a flag file.
        if self.opts.stop_services:
            r.run("touch '%s'" % FLAG_STOP_SERVICES, timeout=15)
            self.log("Optional telnet/quagga cleanup: enabled.")
        else:
            r.run("rm -f '%s'" % FLAG_STOP_SERVICES, timeout=15)
            self.log("Optional telnet/quagga cleanup: left as-is.")

        # Dashboard preference is also a flag file read by the boot hook; set it
        # before install-hook.sh reloads the firewall.
        if self.opts.dashboard:
            r.run("rm -f '%s/no_dashboard'" % REMOTE_CONFIG, timeout=15)
            self.log("Local dashboard: enabled.")
        else:
            r.run("touch '%s/no_dashboard'" % REMOTE_CONFIG, timeout=15)
            r.run("rm -rf /webs/wsfix /webs/wsfix_api.cgi", timeout=30)
            self.log("Local dashboard: disabled.")

        # Install (hook + firewall include + appcache + dashboard).
        self.status("Installing the boot hook ...")
        rc, out, err = r.run(
            "sh %s/scripts/install-hook.sh 2>&1" % REMOTE_TMP,
            timeout=self.opts.timeout)
        for line in (out + err).splitlines():
            if line.strip():
                self.log(line)
        if rc != 0:
            self.log("install-hook.sh exited %s; continuing to verification."
                     % rc)

        result = self._verify(r)
        r.run("rm -rf '%s'" % REMOTE_TMP, timeout=30)
        return result

    def _verify(self, r: Router) -> dict:
        self.status("Verifying the backend ...")
        deadline = time.time() + 60
        ddm = ws = listen = ""
        while time.time() < deadline:
            self._check_cancel()
            ddm = r.run("pidof ddm 2>/dev/null", timeout=15)[1].strip()
            ws = r.run("pidof websocket 2>/dev/null", timeout=15)[1].strip()
            listen = r.run(
                "netstat -tln 2>/dev/null | grep -c ':8099 '", timeout=15
            )[1].strip()
            if ddm and ws and listen not in ("", "0"):
                break
            time.sleep(3)

        digest = r.md5("/usr/bin/ddm")
        rc, ssid_out, _ = r.run(
            "ddmcli show config info 2>/dev/null | grep -a total_ssids | head -1",
            timeout=20)

        # The client table can take a little while to repopulate after ddm
        # restarts; poll briefly so the summary is not misleading.
        active_out = "0"
        active_deadline = time.time() + 45
        while time.time() < active_deadline:
            self._check_cancel()
            rc, active_out, _ = r.run(
                "ddmcli get btree dump 2>/dev/null | "
                "awk -F'|' 'NR>3 && $9 ~ /true/ {c++} END {print c+0}'",
                timeout=30)
            if active_out.strip() not in ("", "0"):
                break
            time.sleep(3)

        self.log("ddm: %s" % (("running, pid " + ddm) if ddm else "NOT running"))
        self.log("websocket: %s" % (("running, pid " + ws) if ws else "NOT running"))
        self.log("8099 listener: %s" % ("yes" if listen not in ("", "0") else "NO"))
        self.log("installed ddm md5: %s" % (digest or "unknown"))
        self.log(ssid_out.strip() or "total_ssids: unavailable")
        self.log("active clients in ddm: %s" % (active_out.strip() or "0"))

        latency = self._discovery_test()
        ok = bool(ddm and ws and listen not in ("", "0")
                  and ddm_patch.is_patched(digest))
        if ok:
            self.log("Backend is healthy.")
        else:
            self.log("Backend verification did not fully pass; see above.")

        return {
            "ok": ok,
            "ddm_md5": digest,
            "ddm_pid": ddm,
            "websocket_pid": ws,
            "listening": listen not in ("", "0"),
            "ssid_line": ssid_out.strip(),
            "active": active_out.strip(),
            "latency": latency,
            "dashboard": "http://%s/wsfix/" % self.opts.host,
        }

    def _discovery_test(self):
        """Measure the app's first-open probe from this PC (best effort)."""
        url = "http://%s/login_app.cgi?chk" % self.opts.host
        times = []
        cache = ""
        for _ in range(3):
            self._check_cancel()
            started = time.monotonic()
            try:
                req = urllib.request.Request(
                    url, headers={"User-Agent": "wsfix-oneclick/%s" % VERSION})
                with urllib.request.urlopen(req, timeout=8) as resp:
                    resp.read()
                    cache = resp.headers.get("X-WS-Cache", cache) or cache
            except Exception as exc:
                self.log("First-open probe failed: %s" % exc)
                break
            times.append(time.monotonic() - started)
            time.sleep(0.2)
        if not times:
            return {"avg": None, "cache": ""}
        avg = sum(times) / len(times)
        self.log("First-open probe: avg %.3f s (X-WS-Cache: %s)"
                 % (avg, cache or "not reported"))
        return {"avg": round(avg, 3), "cache": cache}

    # -- rollback --------------------------------------------------------
    def _rollback(self, r: Router) -> dict:
        self.log("Rolling back the wsfix install ...")
        data = read_payload("scripts/99-rollback.sh")
        r.mkdir(REMOTE_TMP + "/scripts")
        r.put_bytes(data, REMOTE_TMP + "/scripts/99-rollback.sh", mode="755")
        rc, out, err = r.run(
            "sh %s/scripts/99-rollback.sh 2>&1" % REMOTE_TMP,
            timeout=self.opts.timeout)
        for line in (out + err).splitlines():
            if line.strip():
                self.log(line)
        r.run("rm -rf '%s'" % REMOTE_TMP, timeout=30)
        digest = r.md5("/usr/bin/ddm")
        restored = ddm_patch.is_original(digest)
        self.log("ddm after rollback: %s (%s)"
                 % (digest or "unknown",
                    "stock" if restored else "NOT stock"))
        return {
            "ok": rc == 0 and restored,
            "ddm_md5": digest,
            "restored": restored,
        }


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def cli_auto(argv) -> int:
    parser = argparse.ArgumentParser(
        prog="wsfix_oneclick auto",
        description="One-click install (or roll back) the AAP321NK app-sync fix")
    parser.add_argument("--host", default=DEFAULT_HOST)
    parser.add_argument("--port", type=int, default=22)
    parser.add_argument("--user", default="root")
    parser.add_argument("--password", default="",
                        help="SSH password, or passphrase for --key")
    parser.add_argument("--key", default="", help="private key file")
    parser.add_argument("--no-stop-services", action="store_true",
                        help="leave telnet/quagga running")
    parser.add_argument("--no-dashboard", action="store_true",
                        help="do not install the local /wsfix/ dashboard")
    parser.add_argument("--force", action="store_true",
                        help="continue even if the model is not AAP321NK")
    parser.add_argument("--rollback", action="store_true")
    parser.add_argument("--timeout", type=int, default=240)
    args = parser.parse_args(argv)

    opts = Options(
        host=args.host, port=args.port, user=args.user,
        password=args.password, key=args.key,
        dashboard=not args.no_dashboard,
        stop_services=not args.no_stop_services,
        force=args.force, rollback=args.rollback, timeout=args.timeout)

    logger = Logger(sink=lambda m: print(m, flush=True))
    try:
        result = Installer(
            opts, logger, lambda m: print(">> " + m, flush=True)).execute()
    except (FixError, Cancelled) as exc:
        print("\nERROR: %s" % exc, file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("Cancelled", file=sys.stderr)
        return 130
    finally:
        logger.close()

    if opts.rollback:
        print("\n%s" % ("Rollback complete." if result.get("ok")
                        else "Rollback finished with warnings."))
        return 0 if result.get("ok") else 1
    print("\n%s" % ("Fix installed and verified." if result.get("ok")
                    else "Fix installed, but verification reported warnings."))
    print("Dashboard: %s" % result.get("dashboard", ""))
    print("Support log: %s" % logger.path)
    return 0 if result.get("ok") else 1


# ---------------------------------------------------------------------------
# GUI
# ---------------------------------------------------------------------------

def gui_main(argv=None) -> int:
    import tkinter as tk
    from tkinter import filedialog, messagebox, ttk

    try:
        from ctypes import windll
        windll.shcore.SetProcessDpiAwareness(1)
    except Exception:
        pass

    root = tk.Tk()
    root.title("Nokia AAP321NK — App Sync Fix (One-Click)")
    root.minsize(820, 700)

    style = ttk.Style(root)
    try:
        style.theme_use("vista")
    except tk.TclError:
        pass
    style.configure("Go.TButton", font=("Segoe UI", 11, "bold"), padding=8)

    outer = ttk.Frame(root, padding=12)
    outer.pack(fill="both", expand=True)

    conn = ttk.LabelFrame(outer, text=" Router SSH ", padding=10)
    conn.pack(fill="x")

    host = tk.StringVar(value=DEFAULT_HOST)
    port = tk.StringVar(value="22")
    user = tk.StringVar(value="root")
    password = tk.StringVar()
    key = tk.StringVar()

    ttk.Label(conn, text="Router IP").grid(row=0, column=0, sticky="w", pady=3)
    ttk.Entry(conn, textvariable=host, width=18).grid(
        row=0, column=1, sticky="w", padx=(6, 16))
    ttk.Label(conn, text="SSH port").grid(row=0, column=2, sticky="w")
    ttk.Entry(conn, textvariable=port, width=8).grid(
        row=0, column=3, sticky="w", padx=(6, 0))

    ttk.Label(conn, text="User").grid(row=1, column=0, sticky="w", pady=3)
    ttk.Entry(conn, textvariable=user, width=18).grid(
        row=1, column=1, sticky="w", padx=(6, 16))
    ttk.Label(conn, text="Password / key passphrase").grid(
        row=1, column=2, sticky="w")
    ttk.Entry(conn, textvariable=password, width=20, show="*").grid(
        row=1, column=3, sticky="w", padx=(6, 0))

    ttk.Label(conn, text="Private key (optional)").grid(
        row=2, column=0, sticky="w", pady=3)

    key_row = ttk.Frame(conn)
    key_row.grid(row=2, column=1, columnspan=3, sticky="we", padx=(6, 0))

    def browse_key():
        path = filedialog.askopenfilename(
            title="Select SSH private key",
            filetypes=[("All files", "*.*")])
        if path:
            key.set(path)

    ttk.Entry(key_row, textvariable=key).pack(
        side="left", fill="x", expand=True)
    ttk.Button(key_row, text="Browse", command=browse_key).pack(
        side="left", padx=(6, 0))

    opts = ttk.LabelFrame(outer, text=" Options ", padding=10)
    opts.pack(fill="x", pady=(10, 0))

    dashboard = tk.BooleanVar(value=True)
    stop_services = tk.BooleanVar(value=True)
    force = tk.BooleanVar(value=False)
    agree = tk.BooleanVar(value=False)

    ttk.Checkbutton(
        opts, text="Install the local dashboard (http://router/wsfix/)",
        variable=dashboard).grid(row=0, column=0, sticky="w")
    ttk.Checkbutton(
        opts, text="Disable unused telnet + quagga (recommended)",
        variable=stop_services).grid(row=1, column=0, sticky="w", pady=(4, 0))
    ttk.Checkbutton(
        opts, text="Force even if the model is not detected",
        variable=force).grid(row=2, column=0, sticky="w", pady=(4, 0))
    ttk.Checkbutton(
        opts,
        text="I have a way back in (physical/serial) and understand this "
             "patches ddm",
        variable=agree,
        command=lambda: update_go()).grid(
        row=3, column=0, sticky="w", pady=(8, 0))

    actions = ttk.Frame(outer)
    actions.pack(fill="x", pady=(10, 0))

    go_btn = ttk.Button(actions, text="Fix my Nokia app", style="Go.TButton")
    go_btn.pack(side="left")
    rb_btn = ttk.Button(actions, text="Rollback")
    rb_btn.pack(side="left", padx=(8, 0))
    stop_btn = ttk.Button(actions, text="Stop", state="disabled")
    stop_btn.pack(side="left", padx=(8, 0))
    open_btn = ttk.Button(actions, text="Open dashboard", state="disabled")
    open_btn.pack(side="left", padx=(8, 0))

    status_var = tk.StringVar(value="Ready")
    ttk.Label(actions, textvariable=status_var).pack(side="left", padx=(16, 0))
    progress = ttk.Progressbar(actions, mode="indeterminate", length=150)
    progress.pack(side="right")

    logframe = ttk.LabelFrame(outer, text=" Activity log ", padding=6)
    logframe.pack(fill="both", expand=True, pady=(10, 0))
    log_text = tk.Text(logframe, height=18, wrap="none", font=("Consolas", 9))
    ys = ttk.Scrollbar(logframe, orient="vertical", command=log_text.yview)
    xs = ttk.Scrollbar(logframe, orient="horizontal", command=log_text.xview)
    log_text.configure(yscrollcommand=ys.set, xscrollcommand=xs.set)
    log_text.grid(row=0, column=0, sticky="nsew")
    ys.grid(row=0, column=1, sticky="ns")
    xs.grid(row=1, column=0, sticky="ew")
    logframe.rowconfigure(0, weight=1)
    logframe.columnconfigure(0, weight=1)

    ttk.Label(
        outer,
        text="Needs root SSH access to the router. Nothing here changes "
             "Wi-Fi, channels, SSIDs or steering. Logs: %LOCALAPPDATA%\\"
             + APP_NAME + "\\runs",
        foreground="#555").pack(fill="x", pady=(6, 0))

    ui_queue = queue.Queue()
    busy = {"value": False}
    cancel = threading.Event()

    def set_busy(value):
        busy["value"] = value
        state = "disabled" if value else "normal"
        go_btn.configure(state=state)
        rb_btn.configure(state=state)
        stop_btn.configure(state="normal" if value else "disabled")
        if value:
            progress.start(12)
        else:
            progress.stop()

    def update_go():
        if busy["value"]:
            return
        state = "normal" if agree.get() else "disabled"
        go_btn.configure(state=state)
        rb_btn.configure(state=state)

    def poll_queue():
        try:
            while True:
                kind, value = ui_queue.get_nowait()
                if kind == "log":
                    log_text.insert("end", value + "\n")
                    log_text.see("end")
                elif kind == "status":
                    status_var.set(value)
                elif kind == "done":
                    set_busy(False)
                    update_go()
                    rollback, result = value
                    if rollback:
                        status_var.set("Rollback complete")
                        messagebox.showinfo(
                            "Rollback complete",
                            "The stock ddm is restored and the wsfix install "
                            "was removed.\n\nThe app will lose Connected/mesh "
                            "data until the fix is installed again.")
                    else:
                        status_var.set("Done")
                        open_btn.configure(
                            state="normal" if result.get("ok") else "disabled")
                        if result.get("ok"):
                            messagebox.showinfo(
                                "Fix installed",
                                "The Nokia app backend is running and verified."
                                "\n\nOpen the app -> Devices -> Connected."
                                "\nDashboard: %s"
                                % result.get("dashboard", ""))
                        else:
                            messagebox.showwarning(
                                "Installed with warnings",
                                "Files are installed, but verification did not "
                                "fully pass. Check the activity log.")
                elif kind == "error":
                    set_busy(False)
                    update_go()
                    status_var.set("Failed")
                    messagebox.showerror("One-click failed", str(value))
        except queue.Empty:
            pass
        root.after(120, poll_queue)

    def start(rollback_run):
        if busy["value"]:
            return
        if not rollback_run and not agree.get():
            messagebox.showinfo(
                "Confirm",
                "Tick the safety checkbox first. Keep physical/serial access "
                "to the router in case you need to roll back.")
            return
        try:
            port_num = int(port.get())
        except ValueError:
            messagebox.showerror("Invalid port", "SSH port must be a number.")
            return
        if not host.get().strip():
            messagebox.showerror("Missing value", "Router IP is required.")
            return
        if not user.get().strip():
            messagebox.showerror("Missing value", "SSH user is required.")
            return

        run_opts = Options(
            host=host.get().strip(),
            port=port_num,
            user=user.get().strip(),
            password=password.get(),
            key=key.get().strip(),
            dashboard=bool(dashboard.get()),
            stop_services=bool(stop_services.get()),
            force=bool(force.get()),
            rollback=rollback_run)

        log_text.delete("1.0", "end")
        cancel.clear()
        set_busy(True)
        status_var.set("Starting...")

        def worker():
            logger = Logger(sink=lambda m: ui_queue.put(("log", m)))
            try:
                result = Installer(
                    run_opts, logger,
                    lambda m: ui_queue.put(("status", m)),
                    cancel).execute()
                ui_queue.put(("done", (rollback_run, result)))
            except Cancelled:
                ui_queue.put(("error", "Cancelled."))
            except FixError as exc:
                ui_queue.put(("error", str(exc)))
            except Exception as exc:  # keep the UI alive
                ui_queue.put(("error", "%s: %s" % (type(exc).__name__, exc)))
            finally:
                logger.close()

        threading.Thread(target=worker, daemon=True).start()

    def stop_run():
        cancel.set()
        status_var.set("Stopping after the current step...")

    def open_dashboard():
        import webbrowser
        webbrowser.open("http://%s/wsfix/" % host.get().strip())

    go_btn.configure(command=lambda: start(False))
    rb_btn.configure(command=lambda: start(True))
    stop_btn.configure(command=stop_run)
    open_btn.configure(command=open_dashboard)

    def on_close():
        if busy["value"] and not messagebox.askyesno(
                "Run in progress", "Stop the current run and quit?"):
            return
        cancel.set()
        root.destroy()

    root.protocol("WM_DELETE_WINDOW", on_close)
    update_go()
    poll_queue()

    if argv and "--self-test" in argv:
        root.update_idletasks()
        root.update()
        root.after(300, root.destroy)
        root.mainloop()
        return 0

    root.mainloop()
    return 0


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def selftest() -> int:
    """Headless check used by the build: payload present, paramiko importable."""
    lines = ["version=%s" % VERSION]
    lines.append("supported_ddm=%s" % ",".join(ddm_patch.SUPPORTED_ORIGINALS))
    try:
        import paramiko
        lines.append("paramiko=%s" % paramiko.__version__)
    except Exception as exc:
        lines.append("paramiko=ERROR %s" % exc)
    pdir = payload_dir()
    lines.append("payload_dir=%s" % pdir)
    for rel in PAYLOAD_FILES:
        path = os.path.join(pdir, rel)
        if os.path.exists(path):
            with open(path, "rb") as f:
                data = f.read()
            lines.append("ok %s %s %d"
                         % (rel, hashlib.md5(data).hexdigest(), len(data)))
        else:
            lines.append("MISSING %s" % rel)
    try:
        ddm_patch.patch_bytes(b"\x00" * 32)
        lines.append("patch=UNEXPECTED")
    except ddm_patch.PatchError:
        lines.append("patch=refuses-unknown (expected)")
    path = os.path.join(tempfile.gettempdir(), "wsfix-oneclick-selftest.txt")
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    return 0


def patch_check(path: str) -> int:
    """Patch a local ddm copy and print the result (support / diagnostics)."""
    with open(path, "rb") as f:
        data = f.read()
    digest = hashlib.md5(data).hexdigest()
    print("input_md5=%s" % digest)
    print("supported_original=%s" % ddm_patch.is_original(digest))
    print("already_patched=%s" % ddm_patch.is_patched(digest))
    try:
        out, how = ddm_patch.patch_bytes(data)
    except ddm_patch.PatchError as exc:
        print("patch=refused (%s)" % exc)
        return 2
    print("patch=%s" % how)
    print("output_md5=%s" % hashlib.md5(out).hexdigest())
    out_path = path + ".patched"
    with open(out_path, "wb") as f:
        f.write(out)
    print("output_file=%s" % out_path)
    return 0


def main(argv=None) -> int:
    # PyInstaller --windowed builds have no stdout/stderr; keep print() safe and
    # attach to the caller's console when the exe is used from cmd/PowerShell.
    class _Null:
        def write(self, *args):
            pass

        def flush(self):
            pass

    argv = list(sys.argv[1:] if argv is None else argv)
    if sys.stdout is None or sys.stderr is None:
        attached = False
        if argv and sys.platform == "win32":
            try:
                import ctypes
                if ctypes.windll.kernel32.AttachConsole(-1):  # parent process
                    sys.stdout = open("CONOUT$", "w", buffering=1,
                                      encoding="utf-8", errors="replace")
                    sys.stderr = open("CONOUT$", "w", buffering=1,
                                      encoding="utf-8", errors="replace")
                    attached = True
            except Exception:
                attached = False
        if not attached:
            if sys.stdout is None:
                sys.stdout = _Null()
            if sys.stderr is None:
                sys.stderr = _Null()

    if not argv:
        return gui_main(argv)
    if argv[0] == "auto":
        return cli_auto(argv[1:])
    if argv[0] in ("-h", "--help", "help"):
        print(__doc__)
        return 0
    if argv[0] in ("--version", "-V"):
        print("%s %s" % (APP_NAME, VERSION))
        return 0
    if argv[0] == "--selftest":
        return selftest()
    if argv[0] == "--patch-check" and len(argv) >= 2:
        return patch_check(argv[1])
    if argv[0] in ("gui", "--gui"):
        return gui_main(argv[1:])
    print("Unknown argument: %s\n" % argv[0], file=sys.stderr)
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
