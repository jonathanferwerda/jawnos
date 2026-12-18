"""The desktop app's session marker.

The floating Jawn and the wake listener both belong to one desktop-app session.
The app writes its pid here on the way up and removes it on the way down; a
crash leaves it behind, and the listener's watchdog sees a dead pid and stops
itself. A listener started by hand (no marker) is a standalone run and keeps
its old behaviour.

The check reads the app's command line too, so a recycled pid cannot keep the
microphone open for a session that is gone.
"""

import os

from . import core_paths


def desktop_pid_path():
    return os.path.join(core_paths.state_dir(), "desktop-app.pid")


def surface_path():
    return os.path.join(core_paths.state_dir(), "thejawn-companion-surface")


def surface():
    """Where this machine shows Jawn: the page, the overlay, or adaptive."""
    try:
        with open(surface_path(), "r", encoding="utf-8") as fh:
            value = fh.read().strip().lower()
    except OSError:
        return "desktop"
    return value if value in ("webui", "adaptive") else "desktop"


def set_surface(value):
    path = surface_path()
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write((value if value in ("webui", "adaptive") else "desktop") + "\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError:
        return False
    return True


def _cmdline(pid):
    try:
        with open("/proc/%d/cmdline" % int(pid), "rb") as fh:
            return fh.read().decode("utf-8", "replace")
    except (OSError, TypeError, ValueError):
        return ""


def pid_alive(pid):
    """True for a live process; a zombie is already gone."""
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return False
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    try:
        with open("/proc/%d/stat" % pid, "r", encoding="utf-8") as fh:
            state = fh.read().rsplit(")", 1)[-1].split()
        if state and state[0] == "Z":
            return False
    except (OSError, IndexError):
        pass
    return True


def read_pid():
    try:
        with open(desktop_pid_path(), "r", encoding="utf-8") as fh:
            return int(fh.read().strip() or 0)
    except (OSError, ValueError):
        return 0


def app_alive():
    """True when the marker names a live desktop app."""
    pid = read_pid()
    if not pid_alive(pid):
        return False
    cmdline = _cmdline(pid)
    if not cmdline:
        return True
    return ("jawnos-desktop" in cmdline
            or "jawnos_desktop.qt_shell" in cmdline
            or "jawnos_desktop.gtk_panel" in cmdline)


def app_left():
    """True when a marker exists and the app it names is gone.

    No marker means a standalone listener (started from a shell or the CLI),
    which is not tied to any app session.
    """
    if not os.path.exists(desktop_pid_path()):
        return False
    return not app_alive()


def mark(pid=None):
    """Record this desktop-app session before its child processes start."""
    if pid is None:
        pid = os.getpid()
    path = desktop_pid_path()
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(str(int(pid)) + "\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError:
        return False
    return True


def clear():
    try:
        os.unlink(desktop_pid_path())
    except OSError:
        pass
