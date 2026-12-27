#!/usr/bin/env python3
"""The JawnOS desktop supervisor.

This mirrors the Android app's ``JawnLauncher``: it locates the jawn tree, reads
its ``config.json`` for the ports, reports whether jawn and the BLE bridge are
up, and starts / stops / restarts them. Nothing here imports a GUI or the BLE
implementation, so the CLI, the dashboard and the bridge all share one source of
truth.

The start/stop semantics deliberately match the phone:

* ``start`` runs ``perl ./jawn`` in the jawn directory, detached, its output to
  a log file. On Android this is a background Termux task.
* ``stop`` runs ``scripts/manager_killer.pl master`` -- the Android app's Stop
  button does exactly this, because stopping the terminal session alone only
  SIGKILLs the tree and leaves the master answering ``~/.process_watch``. Any
  master still alive after the killer is terminated directly.
* ``restart`` is a real stop-then-start: it kills the master and starts a fresh
  one, then waits for the tree to answer, so it cannot leave a half-boot window
  or a second master.

The platform-shaped pieces live beside this file and are re-exported here so
callers keep one import: ``core_paths`` (paths), ``core_process``
(spawn/kill/supervision), ``core_secrets`` (ticket storage), ``core_autostart``
(login unit) and ``core_shell`` (browser/terminal launch).
"""

import glob
import hashlib
import ipaddress
import json
import os
import re
import socket
import sqlite3
import ssl
import subprocess
import time
import urllib.request

from . import DESKTOP_DIR
from .core_autostart import (
    _AUTOSTART_UNIT, autostart_enabled, autostart_path, set_autostart,
)
from .core_paths import (
    DEFAULT_DIRNAME, IS_WINDOWS, _boot_id, _xdg, ble_log_path, ble_pid_path,
    config_dir, daemon_path, data_dir, default_jawn_dir, held_path, home,
    is_held, jawn_stdout_log_path, set_held, settings_path, state_dir,
)
from .core_process import (
    _detached_children, _jawn_master_pids, _perl, _perl_env, _read_pidfile,
    _remove_stale_pidfile, _wait_port_closed, pid_alive, reap_detached,
    restart_jawn, spawn_detached, start_ble, start_jawn, stop_ble, stop_jawn,
)
from .core_secrets import manager_host
from .core_shell import _TERMINALS, desktop_launcher, open_console, open_ui

# The BLE bridge listens here on both Android and Linux; keep the number so
# scripts/jawn-bt (the shared client) needs no change.
BRIDGE_PORT = 45999
# config.json's "port" (the dock); 3000 is always answered even when the
# working port is something else.
DOCK_PORT = 3000


# --------------------------------------------------------------------------
# paths and settings
# --------------------------------------------------------------------------
# The path helpers live in core_paths.py and are re-exported at the top, so
# callers keep using core.config_dir() and friends.

def jawn_version(jawn_dir):
    """The human version from <jawn_dir>/VERSION, or None if unavailable."""
    try:
        with open(os.path.join(jawn_dir, "VERSION"), "r", encoding="utf-8") as fh:
            value = fh.read().strip()
        return value or None
    except OSError:
        return None


def desktop_version(jawn_dir):
    """This app's version, in the app-store shape: (versionCode, versionName).

    Both ride the tree's VERSION file, so the desktop carries the same version
    the rest of the house does and can compare itself the way the APK's
    versionCode does. code is 0 when the version is unknown."""
    name = jawn_version(jawn_dir) or ""
    code = 0
    parts = name.split(".")
    try:
        if len(parts) >= 3:
            code = int(parts[0]) * 1000000 + int(parts[1]) * 1000 + int(parts[2])
    except ValueError:
        code = 0
    return code, name


def load_settings():
    data = {
        "jawn_dir": default_jawn_dir(),
        "autostart": False,
        # The BLE bridge is BlueZ-only; Windows has no daemon to tie the start
        # or stop to. The panel hides the setting there as well.
        "ble_with_jawn": not IS_WINDOWS,
        # The view engine the next launch uses: empty means the default
        # (jawn-web when its staged host is verified, else Qt then WebKitGTK);
        # "qt", "webkit" or "jawn-web" is a saved choice. The launcher's
        # --engine flag and JAWNOS_DESKTOP_ENGINE env still win over it, and
        # "auto" is launcher-only, never stored here.
        "engine": "",
        # The window's state on the last quit, so the next launch (and the
        # post-update restart) comes back the same way: fullscreen or
        # maximized, otherwise at the last normal size and position. A size of
        # 0 or a position of None means "not recorded yet".
        "fullscreen": False,
        "maximized": False,
        "window_width": 0,
        "window_height": 0,
        "window_x": None,
        "window_y": None,
    }
    try:
        with open(settings_path(), "r", encoding="utf-8") as fh:
            stored = json.load(fh)
        if isinstance(stored, dict):
            data.update({k: v for k, v in stored.items() if k in data})
    except (OSError, ValueError):
        pass
    # The environment always wins, so a service or a one-off can point elsewhere.
    env_dir = os.environ.get("JAWNOS_DIR")
    if env_dir:
        data["jawn_dir"] = os.path.expanduser(env_dir)
    data["jawn_dir"] = os.path.expanduser(data["jawn_dir"] or "")
    return data


def save_settings(settings):
    os.makedirs(config_dir(), exist_ok=True)
    tmp = settings_path() + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(settings, fh, indent=2, sort_keys=True)
        fh.write("\n")
    os.replace(tmp, settings_path())


# --------------------------------------------------------------------------
# update: the installed copy follows the repo's desktop/ tree, on the button
# --------------------------------------------------------------------------

# Build systems and their output live under desktop/ but are not part of the
# app. desktop/mkosi in particular can hold a running image build's 1 GB tree;
# counting or copying it made every build write look like a new desktop, so the
# dashboard reinstalled itself and restarted every couple of minutes (and the
# WebKit teardown aborted in Mesa each time).
_TREE_SKIP_DIRS = {
    "__pycache__",
    ".git",
    ".stage",
    ".venv",
    "mkosi",
    "node_modules",
    "output",
}


def _walk_installable(root):
    """os.walk for the app's own tree, without build systems or caches."""
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in _TREE_SKIP_DIRS)
        yield dirpath, dirnames, filenames


def _tree_stamp(root):
    """A content stamp for the app's own tree.

    A git pull or a peer sync rewrites file mtimes even when the bytes did not
    change. The app's self-update must not restart for that: the stamp hashes
    the paths and contents, so a pure VERSION bump with an unchanged desktop
    tree leaves it alone, while a real edit still moves it.
    """
    digest = hashlib.sha1()
    count = 0
    for dirpath, dirnames, filenames in _walk_installable(root):
        for name in sorted(filenames):
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, root).replace(os.sep, "/")
            try:
                with open(path, "rb") as fh:
                    digest.update(rel.encode("utf-8", "replace"))
                    digest.update(b"\0")
                    while True:
                        chunk = fh.read(65536)
                        if not chunk:
                            break
                        digest.update(chunk)
                    digest.update(b"\0")
            except OSError:
                continue
            count += 1
    return "content-%s-%d" % (digest.hexdigest(), count)


def installed_stamp_path():
    return os.path.join(DESKTOP_DIR, ".installed")


def repo_desktop_dir(settings):
    return os.path.join(settings.get("jawn_dir") or default_jawn_dir(), "desktop")


def installed_info():
    """The stamp and version recorded when this copy was last written."""
    try:
        with open(installed_stamp_path(), "r", encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict):
            return data
    except (OSError, ValueError):
        pass
    return {}


def _write_installed_stamp(stamp, name, code):
    try:
        with open(installed_stamp_path(), "w", encoding="utf-8") as fh:
            json.dump({"stamp": stamp, "versionName": name, "versionCode": code}, fh)
            fh.write("\n")
    except OSError:
        pass


def repo_desktop_ready(settings):
    """True when the repo carries a desktop tree that is not this very copy."""
    repo = repo_desktop_dir(settings)
    if not os.path.isfile(os.path.join(repo, "jawnos_desktop", "qt_shell.py")):
        return False
    try:
        return os.path.realpath(repo) != os.path.realpath(DESKTOP_DIR)
    except OSError:
        return False


def update_available(settings):
    """(versionName, versionCode) of a newer repo desktop tree, or None.

    "Newer" is the tree stamp: any edit under the repo's desktop/ makes the
    installed copy out of date, the way a bumped versionCode makes an APK so."""
    if not repo_desktop_ready(settings):
        return None
    repo = repo_desktop_dir(settings)
    stamp = _tree_stamp(repo)
    if installed_info().get("stamp") == stamp:
        return None
    code, name = desktop_version(settings.get("jawn_dir") or default_jawn_dir())
    return (name or "", code)


def auto_update_available(settings):
    """(versionName, versionCode) when a release makes this copy out of date.

    The automatic path restarts the app (os.execv), so it must not fire for
    every edit under the repo's desktop/ tree. A code sync, or a person writing
    a file, changes the tree stamp without shipping anything; watching the
    stamp alone restarted the app every minute or two while desktop/ was being
    edited. A release is signalled by VERSION, the same app-store shape this
    app already uses. The manual "Update app" button still calls
    update_available(), which follows any edit."""
    if not repo_desktop_ready(settings):
        return _self_update_available(settings)
    info = installed_info()
    code, name = desktop_version(settings.get("jawn_dir") or default_jawn_dir())
    try:
        installed_code = int(info.get("versionCode") or 0)
    except (TypeError, ValueError):
        installed_code = 0
    if not code or code <= installed_code:
        return None
    if _tree_stamp(repo_desktop_dir(settings)) == info.get("stamp"):
        return None
    return (name or "", code)


# Running straight from the repo tree (the house/dev machine): there is no
# separate installed copy to copy over, and repo_desktop_ready() is False by
# construction, so the release check above can never fire and Python edits
# wait for a manual reopen. The in-memory snapshot of (versionCode, tree
# stamp) from this process's first check is the baseline instead: a VERSION
# rise plus a moved stamp offers the same execv restart, with no copy.
# Capturing on first use (the panels' first tick, seconds after launch)
# keeps import/startup free of a tree hash; a landing inside that first
# window is missed once, the next reopen is the manual one.
_startup_snapshot = {}


def _self_update_available(settings):
    """(versionName, versionCode) when this repo-run copy is out of date.

    Only when the repo desktop tree IS this copy; anything else (no tree,
    another tree) is not ours to restart onto."""
    repo = repo_desktop_dir(settings)
    try:
        if os.path.realpath(repo) != os.path.realpath(DESKTOP_DIR):
            return None
    except OSError:
        return None
    code, name = desktop_version(settings.get("jawn_dir") or default_jawn_dir())
    stamp = _tree_stamp(repo)
    snap = _startup_snapshot.get("snap")
    if snap is None:
        _startup_snapshot["snap"] = (code, stamp)
        return None
    base_code, base_stamp = snap
    if code and code > base_code and stamp != base_stamp:
        return (name or "", code)
    return None


def apply_update(settings):
    """Copy the repo's desktop/ over this copy and record the new version.

    Returns (ok, versionName, versionCode). The caller restarts to run the new
    code (a running process cannot swap its own modules). The stored login
    ticket lives in the config dir, not here, so the copy leaves it alone."""
    if not repo_desktop_ready(settings):
        # Repo-run copy: the files are already in place, so applying is
        # moving the snapshot baseline; the caller's execv restart runs
        # the new Python. No stamp file is written into the tree (it would
        # perturb the very stamp being compared, and dirty the checkout).
        if not _self_update_available(settings):
            return (False, "", 0)
        code, vname = desktop_version(settings.get("jawn_dir") or default_jawn_dir())
        _startup_snapshot["snap"] = (code, _tree_stamp(repo_desktop_dir(settings)))
        return (True, vname or "", code)
    repo = repo_desktop_dir(settings)
    import shutil
    for dirpath, dirnames, filenames in _walk_installable(repo):
        rel = os.path.relpath(dirpath, repo)
        dest = DESKTOP_DIR if rel == "." else os.path.join(DESKTOP_DIR, rel)
        try:
            os.makedirs(dest, exist_ok=True)
        except OSError:
            continue
        for name in filenames:
            try:
                shutil.copy2(os.path.join(dirpath, name), os.path.join(dest, name))
            except OSError:
                pass
    for tool in ("jawnosctl", "jawnos-desktop", "jawnos-qt", "jawnos-bt-daemon"):
        path = os.path.join(DESKTOP_DIR, tool)
        if os.path.exists(path):
            try:
                os.chmod(path, 0o755)
            except OSError:
                pass
    code, vname = desktop_version(settings.get("jawn_dir") or default_jawn_dir())
    _write_installed_stamp(_tree_stamp(repo), vname, code)
    return (True, vname, code)


# --------------------------------------------------------------------------
# the jawn tree: config, ports, liveness
# --------------------------------------------------------------------------

def read_app_config(jawn_dir):
    """Parse <jawn_dir>/config.json. It is written with a UTF-8 BOM."""
    try:
        with open(os.path.join(jawn_dir, "config.json"), "r", encoding="utf-8-sig") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _as_port(value, fallback):
    try:
        port = int(str(value).strip())
        return port if 0 < port < 65536 else fallback
    except (TypeError, ValueError):
        return fallback


def jawn_working_port(jawn_dir):
    return _as_port(read_app_config(jawn_dir).get("working_port"), DOCK_PORT)


def local_device_uuid(jawn_dir=None, data_root=None):
    """This machine's paired device id from the desktop's localstorage store.

    The Qt page keeps it in its Chromium profile, but the desktop app also
    leaves the old WebKit per-origin store behind: a plain SQLite table that
    needs no browser to read. Prefer the desktop app's own directory and its
    working-port origin, then the rest of that store, then any leftover store.
    """
    if jawn_dir is None:
        try:
            jawn_dir = default_jawn_dir()
        except Exception:
            jawn_dir = None
    try:
        port = int(jawn_working_port(jawn_dir)) if jawn_dir else 0
    except Exception:
        port = 0
    root = data_root or data_dir()
    patterns = []
    if port:
        patterns.append(os.path.join(
            root, "jawnos-desktop", "localstorage",
            "https_*_%d.localstorage" % port))
        patterns.append(os.path.join(
            root, "*", "localstorage", "https_*_%d.localstorage" % port))
    patterns.append(os.path.join(
        root, "jawnos-desktop", "localstorage", "https_*.localstorage"))
    patterns.append(os.path.join(
        root, "*", "localstorage", "https_*.localstorage"))
    seen = set()
    for pattern in patterns:
        paths = sorted(glob.glob(pattern))
        paths.sort(key=lambda path: (0 if "_127.0.0.1_" in path else 1, path))
        for path in paths:
            if path in seen:
                continue
            seen.add(path)
            try:
                con = sqlite3.connect("file:%s?mode=ro" % path, uri=True)
                row = con.execute(
                    "select value from ItemTable where key = 'device_uuid'"
                ).fetchone()
                con.close()
            except sqlite3.Error:
                continue
            value = row[0] if row else ""
            if isinstance(value, bytes):
                try:
                    value = value.decode("utf-16-le")
                except UnicodeDecodeError:
                    continue
            value = str(value or "").strip()
            if re.match(r"^[A-Za-z0-9]{8,64}$", value):
                return value
    return ""


def jawn_log_path(jawn_dir):
    """Where jawn writes manager.log (config's 'logfile', default ~/manager.log)."""
    raw = read_app_config(jawn_dir).get("logfile") or "~/manager.log"
    return os.path.expanduser(raw)


def jawn_stdout_log_path():
    return os.path.join(state_dir(), "jawn-stdout.log")


DEFAULT_LOG_CAP = 32 * 1024 * 1024


def cap_log(path, cap=DEFAULT_LOG_CAP):
    """Keep a grown console log bounded.

    The tree's stdout is opened append-only here and inherited by ./jawn, so the
    writer's descriptor is O_APPEND: truncating the file makes the next write
    land at offset 0 instead of leaving a hole. The tail is copied to <path>.1
    first, so the last words before the cap survive.
    """
    try:
        size = os.path.getsize(path)
    except OSError:
        return False
    if size <= cap:
        return False
    keep = min(size, cap // 2)
    try:
        with open(path, "rb") as src:
            src.seek(size - keep)
            tail = src.read()
        with open(path + ".1", "wb") as dst:
            dst.write(tail)
        os.chmod(path + ".1", 0o600)
        os.truncate(path, 0)
    except OSError:
        return False
    return True


def ble_log_path():
    return os.path.join(state_dir(), "jawnos-bt.log")


def ble_pid_path():
    return os.path.join(state_dir(), "jawnos-bt.pid")


def port_open(port, host="127.0.0.1", timeout=0.4):
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect((host, port))
        return True
    except OSError:
        return False
    finally:
        sock.close()


def jawn_up(jawn_dir):
    """jawn answers with its own health page, not merely an open socket.

    A listener can outlive its manager. A child that inherited the listening
    socket (a flash run through sudo accepted connections into its backlog for
    18 minutes) made a bare connect report a wedged house as up, so the
    supervisor never restarted the tree (2026-11-15). Only the app's answer
    counts; both the working port and the dock port are asked, as before.
    """
    reap_detached()
    for port in (jawn_working_port(jawn_dir), DOCK_PORT):
        if port_open(port) and jawn_health(jawn_dir, timeout=1.0, port=port) is not None:
            return True
    return False


def jawn_listening(jawn_dir):
    """True while either loopback listener accepts connections.

    The cheap half of `jawn_up`: 0.2 ms against 43 ms for the health request
    (measured on `table`, 2026-12-16). The supervisor runs it every two seconds
    and the full health check on a slower beat.
    """
    return port_open(jawn_working_port(jawn_dir)) or port_open(DOCK_PORT)


def port_held(port, host="127.0.0.1", timeout=0.4):
    """Something is listening on the port, whether or not it answers.

    `ss` names no pid for another user's socket, so the supervisor can report
    that the port is held and by what kind of thing, not which pid.
    """
    return port_open(port, host=host, timeout=timeout)


def game_running():
    """A game holds the panel (the handheld's `gou-games` marker).

    llvmpipe makes a launch the busiest moment on the machine, so the
    supervisor must not read one slow answer as a wedged manager then.
    """
    return os.path.exists(os.path.join(os.path.expanduser("~"),
                                       ".presence", "gou-games"))


# --------------------------------------------------------------------------
# a start request, while the tree is still coming up
# --------------------------------------------------------------------------

# start/restart return as soon as the tree is spawned; the port can take a
# while to answer on a slow disk. The Qt panel, the tray badge and the GTK
# dashboard all want to say "starting..." for that window rather than "not
# running", and they share this clock so they always agree. It describes this
# process's own request, so it is deliberately not persisted.
STARTING_WINDOW = 150.0
_start_requested_at = 0.0


def mark_start_requested(now=None):
    """Remember when a start or restart was asked for (monotonic seconds)."""
    global _start_requested_at
    _start_requested_at = time.monotonic() if now is None else float(now)
    return _start_requested_at


def start_requested_at():
    return _start_requested_at


def clear_start_requested():
    global _start_requested_at
    _start_requested_at = 0.0


def jawn_status(jawn_up, now=None):
    """``(label, tone)`` for jawn's status line, the tray badge and the session bar.

    ``tone`` is green, amber or red. Running is green; a start/restart this
    process asked for (or adopted with :func:`jawn_booting`) and that is younger
    than ``STARTING_WINDOW`` is amber with its age; anything else is red. The Qt
    panel, the tray badge and the GTK dashboard all read this one rule.
    """
    if jawn_up:
        clear_start_requested()
        return "running", "green"
    started = start_requested_at()
    if started:
        age = max(0, int((time.monotonic() if now is None else now) - started))
        if age < STARTING_WINDOW:
            return "starting... (%ds)" % age, "amber"
    return "not running", "red"


def jawn_booting():
    """Adopt a boot/restart this process did not ask for.

    Another process (``jawnosctl``, ``scripts/restart.pl``, an autostart) can
    take the tree down and back up; this process's own start clock is never
    marked, so a port that is down while a jawn master process is alive reads
    as stopped. When no deliberate Stop holds the tree, mark the clock once so
    the shared :func:`jawn_status` paints amber for ``STARTING_WINDOW`` (then
    red if the tree never answers). Callers ask only while the port is down.
    """
    if start_requested_at():
        return True
    if is_held() or not _jawn_master_pids():
        return False
    mark_start_requested()
    return True


def jawn_health(jawn_dir, timeout=2.5, port=None):
    """Ask the app's own /manager/health over loopback. Returns a dict or None.

    The route trusts a loopback caller (no session needed), so status can report
    what the running tree itself says - version, uptime, peers - and not merely
    that a port is open. The cert is self-signed, so it is not verified.
    """
    port = port or jawn_working_port(jawn_dir)
    request = urllib.request.Request(
        "https://127.0.0.1:%d/manager/health" % port,
        headers={"X-Requested-With": "jawnosctl"})
    context = ssl._create_unverified_context()
    try:
        with urllib.request.urlopen(request, timeout=timeout, context=context) as resp:
            return json.loads(resp.read().decode("utf-8", "replace"))
    except Exception:
        return None


def ble_up():
    return port_open(BRIDGE_PORT)


def running_version(jawn_dir):
    """The version the live tree reports, or None when it cannot say."""
    health = jawn_health(jawn_dir)
    if not health:
        return None
    version = str(health.get("version") or "").strip()
    return version or None


def git_update_in_progress(now=None, ttl=180.0):
    """True while the git watcher is restaging a pulled tree.

    The watcher marks the pull in ~/.president/git-updating before it installs
    the desktop copy and rebuilds the JS bundle, and clears it once it asks for
    the restart. A desktop that restarts on the on-disk version in that window
    kills the prebuild, and the first page load then pays the terser build.
    """
    path = os.path.join(home(), ".president", "git-updating")
    try:
        stamp = os.stat(path).st_mtime
    except OSError:
        return False
    return ((time.time() if now is None else now) - stamp) < ttl


def version_mismatch(jawn_dir):
    """(running, on_disk) when the live tree is not running the tree on disk.

    The running version is frozen at boot, while a code sync (git or a peer
    tar) can replace the files and VERSION without restarting the tree - that
    is how a host sat on old code with a current VERSION file. Any difference
    is a reason to restart, not only a newer disk: a rollback needs the same
    treatment. None means the tree is down, the two versions agree, or the
    watcher is still restaging the pull and will ask for the restart itself.
    """
    if git_update_in_progress():
        return None
    if not jawn_up(jawn_dir):
        return None
    disk = jawn_version(jawn_dir)
    running = running_version(jawn_dir)
    if not disk or not running or disk == running:
        return None
    return (running, disk)


def restart_if_stale(jawn_dir, with_ble=True):
    """Keep the tree up, and on the on-disk version.

    Returns (action, message): ``current``, ``started``, ``down``, ``restarted``
    or ``failed``. A tree that is simply down is started, so ``jawnosctl watch``
    is a supervisor and not only a version chaser; a running tree whose version
    is not the on-disk one is restarted whole, as the Restart button is, so no
    half-boot window is left behind.
    """
    mismatch = version_mismatch(jawn_dir)
    if not mismatch:
        if not jawn_up(jawn_dir):
            if is_held():
                return "held", "stopped by request"
            # A port that accepts but never answers is not a tree to start over:
            # the started one could not bind it. Say what is wrong instead of
            # reporting a start that cannot happen.
            port = jawn_working_port(jawn_dir)
            if port_held(port):
                return "blocked", ("port %d is bound but the manager does not answer; "
                                    "a listener the tree did not start holds it" % port)
            ok, message = start_all(jawn_dir, with_ble=with_ble)
            if ok:
                return "started", "jawn was down; started it (%s)" % message
            return "failed", "jawn is down and could not be started (%s)" % message
        return "current", "running the on-disk version"
    running, disk = mismatch
    ok, message = restart_all(jawn_dir, with_ble=with_ble)
    if ok:
        return "restarted", "restarted %s -> %s" % (running, disk)
    return "failed", "restart failed (%s); running %s, disk %s" % (message, running, disk)


# --------------------------------------------------------------------------
# process helpers
# --------------------------------------------------------------------------
# pid_alive, the /proc scans, detached spawn/reap and the jawn/BLE lifecycle
# live in core_process.py and are re-exported at the top.


# --------------------------------------------------------------------------
# the combined lifecycle the Start/Stop/Restart buttons drive
# --------------------------------------------------------------------------
#
# The checkbox says "Start/stop the BLE bridge with jawn", so jawn and the
# bridge move together through one call. The dashboard used to start jawn
# alone, so its Start left the watch with no bridge while the CLI's start did
# not -- the two now share these wrappers.

def start_all(jawn_dir, with_ble=True):
    if IS_WINDOWS:
        with_ble = False
    ok, message = start_jawn(jawn_dir)
    if ok and with_ble:
        _ok, ble_message = start_ble()
        message = "%s; %s" % (message, ble_message)
    return ok, message


def stop_all(jawn_dir, with_ble=True, wait=12.0):
    if IS_WINDOWS:
        with_ble = False
    message = ""
    # A deliberate stop is not a slow start: no amber "starting..." window.
    clear_start_requested()
    if with_ble:
        message = stop_ble()[1]
    ok, jawn_message = stop_jawn(jawn_dir, wait=wait)
    return ok, (message + "; " + jawn_message) if message else jawn_message


def restart_all(jawn_dir, with_ble=True):
    if IS_WINDOWS:
        with_ble = False
    ok, message = restart_jawn(jawn_dir)
    # a real restart takes the bridge down with the tree only if it was tied; if
    # it is actually down afterwards and the checkbox asks for it, bring it back
    if ok and with_ble and not ble_up():
        _ok, ble_message = start_ble()
        message = "%s; %s" % (message, ble_message)
    return ok, message


# --------------------------------------------------------------------------
# autostart (the XDG analogue of the Android boot receiver)
# --------------------------------------------------------------------------

# The XDG autostart unit lives in core_autostart.py and is re-exported at the
# top (autostart_path, autostart_enabled, set_autostart).


# --------------------------------------------------------------------------
# opening things
# --------------------------------------------------------------------------
# manager_host lives in core_secrets.py; desktop_launcher, open_ui, the
# terminal list and open_console live in core_shell.py. Both are re-exported
# at the top.


def tail_log(path, lines=200):
    try:
        with open(path, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            size = fh.tell()
            block = min(size, max(lines * 256, 16384))
            fh.seek(size - block)
            data = fh.read()
        text = data.decode("utf-8", "replace")
        return "\n".join(text.splitlines()[-lines:])
    except OSError:
        return ""


# --------------------------------------------------------------------------
# a one-shot status snapshot
# --------------------------------------------------------------------------

def status(settings=None):
    settings = settings or load_settings()
    jawn_dir = settings["jawn_dir"]
    up = jawn_up(jawn_dir)
    port = jawn_working_port(jawn_dir)
    return {
        "jawn_dir": jawn_dir,
        "jawn_up": up,
        "jawn_port": port,
        "port_held": False if up else port_held(port),
        "health": jawn_health(jawn_dir) if up else None,
        "ble_up": ble_up(),
        "autostart": autostart_enabled(),
        "ble_with_jawn": bool(settings.get("ble_with_jawn", True)),
    }


# --------------------------------------------------------------------------
# tailnet (Tailscale) control
# --------------------------------------------------------------------------
# The phone carries an embedded tailnet client; on the desktop the tailnet is
# the machine's own tailscaled, so "start" and "stop" are `tailscale up` and
# `tailscale down`. The dashboard shows the state and offers both, and a small
# watcher restarts the tunnel after the physical network changes -- the same
# rule the phone needs, because a switch can leave the old route pinned.

# Interfaces that are not the physical network (the tunnel itself, containers,
# bridges and the loopback). Names are matched as prefixes.
_NOT_PHYSICAL = (
    "lo", "tailscale", "tun", "tap", "wg", "docker", "veth",
    "br-", "virbr", "vmnet", "zt",
)

_TAILNET_NET = {"ifaces": None, "changed_at": 0.0, "restarted_for": 0.0}


def tailscale_bin():
    return os.environ.get("TAILSCALE_BIN", "tailscale")


def _tailscale(args, timeout=25):
    """Run the tailscale CLI. Returns (ok, message) -- never raises."""
    try:
        out = subprocess.run(
            [tailscale_bin()] + list(args),
            capture_output=True, text=True, timeout=timeout,
        )
        text = ((out.stdout or "") + (out.stderr or "")).strip()
        ok = out.returncode == 0
        if not text:
            text = "tailscale %s: exit %d" % (args[0], out.returncode)
        return ok, text
    except Exception as exc:  # a missing binary is a normal answer here
        return False, str(exc)


def tailnet_state():
    """The tailnet's backend state, as the dashboard's status line needs it."""
    try:
        out = subprocess.run(
            [tailscale_bin(), "status", "--json"],
            capture_output=True, text=True, timeout=4,
        )
        data = json.loads(out.stdout or "{}")
        state = data.get("BackendState", "")
        return {
            "available": bool(state),
            "state": state,
            "running": state == "Running",
            "login_url": data.get("AuthURL", "") or "",
        }
    except Exception as exc:
        return {"available": False, "state": "", "running": False, "error": str(exc)}


def tailnet_up():
    return _tailscale(["up"])


def tailnet_down():
    return _tailscale(["down"])


def _ipv6_prefix(value):
    """The network an IPv6 address belongs to.

    Privacy extensions rotate the host bits and every temporary address shares
    the /64, so the prefix is the network's identity; the rotating address is
    not. A value the parser cannot read is kept as-is.
    """
    try:
        return str(ipaddress.ip_interface(value).network)
    except ValueError:
        return value


def _default_routes(family):
    """The `(dev, gateway)` of each default route in one address family."""
    args = ["ip", "-6", "route", "show", "default"] if family == 6 \
        else ["ip", "route", "show", "default"]
    try:
        text = subprocess.run(
            args, capture_output=True, text=True, timeout=2,
        ).stdout
    except Exception:
        return []
    routes = []
    for line in text.splitlines():
        fields = line.split()
        if not fields or fields[0] != "default":
            continue
        dev = gateway = ""
        for index, field in enumerate(fields[:-1]):
            if field == "dev":
                dev = fields[index + 1]
            elif field == "via":
                gateway = fields[index + 1]
        if dev:
            routes.append((dev, gateway))
    return routes


def physical_interfaces():
    """The machine's non-tunnel networks, IPv4 and IPv6, as a stable tuple.

    A switch between two Wi-Fi networks often keeps the same interface name, so
    the address (or, for IPv6, the network prefix) and the default gateway are
    part of the signature; the tunnel's own interface is left out so the VPN
    coming up does not look like a switch. An IPv6-only network has no `inet`
    row at all, so the family cannot be pinned to IPv4 - the laptop on an
    IPv6-only router saw only an empty signature and never restarted its
    tunnel (2026-12-17).
    """
    try:
        out = subprocess.run(
            ["ip", "-o", "addr", "show", "up", "scope", "global"],
            capture_output=True, text=True, timeout=2,
        ).stdout
    except Exception:
        return ()
    parts = set()
    for line in out.splitlines():
        fields = line.split()
        if len(fields) < 4:
            continue
        name = fields[1].split("@")[0]
        if any(name.startswith(prefix) for prefix in _NOT_PHYSICAL):
            continue
        family, address = fields[2], fields[3]
        if family == "inet6":
            parts.add(name + "|" + _ipv6_prefix(address))
        elif family == "inet":
            parts.add(name + "|" + address)
    for family in (4, 6):
        for dev, gateway in _default_routes(family):
            if any(dev.startswith(prefix) for prefix in _NOT_PHYSICAL):
                continue
            parts.add("gateway|" + dev + ("|" + gateway if gateway else ""))
    return tuple(sorted(parts))


def tailnet_network_tick(state=None):
    """Restart a running tailnet after the physical network changes.

    The call is cheap and is meant to ride the dashboard's two-second status
    tick. A change is debounced for three seconds (a Wi-Fi switch produces a
    down and an up in quick succession), then a running tunnel is stopped and
    started again so the Go client binds the new default route instead of the
    old one. A stopped tunnel is left stopped.
    """
    state = state if state is not None else {}
    now = time.monotonic()
    ifaces = physical_interfaces()
    if not ifaces:
        return state
    last = _TAILNET_NET.get("ifaces")
    if last is None:
        _TAILNET_NET["ifaces"] = ifaces
        return state
    if ifaces != last:
        _TAILNET_NET["ifaces"] = ifaces
        _TAILNET_NET["changed_at"] = now
        return state
    changed_at = _TAILNET_NET.get("changed_at") or 0.0
    if not changed_at or now - changed_at < 3.0:
        return state
    if _TAILNET_NET.get("restarted_for") == changed_at:
        return state
    _TAILNET_NET["restarted_for"] = changed_at
    if not state.get("running"):
        return state
    _tailscale(["down"])
    time.sleep(1.0)
    ok, message = _tailscale(["up"])
    state["network_restart"] = ("restarted after a network change"
                                if ok else ("network restart failed: " + message))
    return state
