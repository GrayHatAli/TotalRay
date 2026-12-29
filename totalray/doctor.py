"""`totalray doctor` - one command that says what is wrong and what to do.

Checks the things a fresh install most often trips over (services not
running, no subscription yet, empty verified pool, Clash API unreachable,
low disk) and prints each result with a concrete next step. Read-only:
doctor never changes anything.

Exit code 0 = no failures (warnings allowed), 1 = at least one failure.
"""
from __future__ import annotations

import json
import os
import shutil
import sqlite3
import subprocess
import urllib.request

OK, WARN, FAIL = "ok", "warn", "fail"
_ICON = {OK: "✓", WARN: "⚠", FAIL: "✗"}


def _run(cmd, timeout=5):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout or "").strip()
    except (OSError, subprocess.TimeoutExpired):
        return 1, ""


def run_checks(config_path="/opt/totalray/config.yaml",
               db_path="/var/lib/totalray/totalray.db",
               data_dir="/var/lib/totalray",
               clash_listen="127.0.0.1:9090",
               clash_secret="",
               run=_run):
    """Return a list of (status, label, hint) tuples. `run` is injectable
    for tests: run(cmd) -> (returncode, stdout)."""
    results = []

    def add(status, label, hint=""):
        results.append((status, label, hint))

    # Config
    if os.path.isfile(config_path):
        add(OK, f"config found: {config_path}")
    else:
        add(FAIL, f"config missing: {config_path}",
            "run the installer first: sudo bash scripts/install.sh")

    # Binaries
    if shutil.which("sing-box"):
        code, out = run(["sing-box", "version"])
        ver = out.splitlines()[0] if out else "unknown version"
        add(OK, f"sing-box installed ({ver})")
    else:
        add(FAIL, "sing-box binary not found",
            "re-run the installer; it installs the pinned sing-box")

    core = "/usr/local/libexec/totalray/singbox-core"
    if os.access(core, os.X_OK):
        add(OK, "embedded singbox-core installed")
    else:
        add(WARN, "embedded singbox-core missing",
            "re-run the installer or scripts/update.sh to fetch/build it")

    # Services
    for svc in ("totalray", "sing-box"):
        code, out = run(["systemctl", "is-active", svc])
        if code == 0 and out == "active":
            add(OK, f"{svc} service running")
        else:
            add(FAIL, f"{svc} service not running ({out or 'unknown'})",
                f"start it: sudo systemctl start {svc}   "
                f"logs: journalctl -u {svc} -n 50")

    # Clash API
    try:
        req = urllib.request.Request(f"http://{clash_listen}/version")
        if clash_secret:
            req.add_header("Authorization", f"Bearer {clash_secret}")
        with urllib.request.urlopen(req, timeout=3) as resp:
            version = json.load(resp).get("version", "?")
        add(OK, f"Clash API reachable (sing-box {version})")
    except Exception:
        add(FAIL, f"Clash API unreachable at {clash_listen}",
            "sing-box is probably down or still starting; "
            "check: systemctl status sing-box")

    # Database, subscriptions, pool
    if not os.path.isfile(db_path):
        add(WARN, "database not created yet",
            "start the service once: sudo systemctl start totalray")
    else:
        try:
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
            subs = con.execute(
                "SELECT COUNT(*) FROM subscriptions WHERE enabled=1"
            ).fetchone()[0]
            pool_b = con.execute(
                "SELECT COUNT(*) FROM configs WHERE removed=0 AND pool='b'"
            ).fetchone()[0]
            con.close()
            if subs == 0:
                add(FAIL, "no subscription configured",
                    "add one: sudo totalray add-sub '<subscription-url>' --now")
            else:
                add(OK, f"{subs} subscription(s) configured")
            if pool_b == 0:
                add(WARN, "verified pool (pool B) is empty",
                    "give the first test round a few minutes, or run: "
                    "sudo totalray update-subs && sudo totalray test-a")
            else:
                add(OK, f"verified pool has {pool_b} config(s)")
        except sqlite3.Error as exc:
            add(FAIL, f"database unreadable: {exc}",
                "check permissions on /var/lib/totalray")

    # Disk
    try:
        free_mb = shutil.disk_usage(data_dir).free // (1024 * 1024)
        if free_mb < 100:
            add(WARN, f"low disk space: {free_mb}MB free",
                "free some space; logs and the database need room")
        else:
            add(OK, f"disk space fine ({free_mb}MB free)")
    except OSError:
        add(WARN, f"cannot check disk space for {data_dir}")

    return results


def format_report(results):
    lines = ["TotalRay doctor", ""]
    for status, label, hint in results:
        lines.append(f"  {_ICON[status]} {label}")
        if hint and status != OK:
            lines.append(f"      → {hint}")
    fails = sum(1 for s, _, _ in results if s == FAIL)
    warns = sum(1 for s, _, _ in results if s == WARN)
    lines.append("")
    if fails:
        lines.append(f"❌ {fails} problem(s) to fix"
                     + (f", {warns} warning(s)" if warns else "")
                     + ". Start with the first ✗ above.")
    elif warns:
        lines.append(f"⚠️  Working, with {warns} warning(s) worth a look.")
    else:
        lines.append("✅ Everything looks healthy.")
    return "\n".join(lines), (1 if fails else 0)
