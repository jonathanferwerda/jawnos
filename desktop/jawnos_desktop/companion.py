"""Own the floating Jawn for the lifetime of one desktop-app session.

The native widget used to be a standalone login service, so closing the
desktop app left Jawn (and his process) on the glass. Now the shell starts him
with its own pid and stops him on the way out; the widget also watches that
pid, so a crash takes him with it. A widget a person launches by hand is not
tied to anything and keeps working the way it did.

The systemd --user unit still exists as a manual way to run him alone. When a
shell session starts it is stopped first, so two Janws never fight over the
same pid file.
"""

import os
import shutil
import signal
import subprocess
import sys
import time

from . import DESKTOP_DIR, core_paths, session, voice_service

WIDGET_UNIT = "jawnos-voice-widget.service"
WIDGET_SCRIPT = "jawnos-voice-widget"


def pid_path():
    return os.path.join(core_paths.state_dir(), "voice-widget.pid")


def read_pid():
    try:
        with open(pid_path(), "r", encoding="utf-8") as fh:
            return int(fh.read().strip() or 0)
    except (OSError, ValueError):
        return 0


def widget_script():
    """The widget entry point: an env override first, then the shipped one."""
    override = os.environ.get("JAWNOS_WIDGET")
    if override:
        return os.path.expanduser(override)
    return os.path.join(DESKTOP_DIR, WIDGET_SCRIPT)


def has_display():
    """A floating X11/Wayland window needs one of the two session displays."""
    return bool(os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))


def _cmdline(pid):
    try:
        with open("/proc/%d/cmdline" % int(pid), "rb") as fh:
            return fh.read().decode("utf-8", "replace")
    except (OSError, TypeError, ValueError):
        return ""


def alive(pid):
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
    # A killed child may linger as a zombie until the app reaps it; that is
    # already stopped, not a live widget.
    try:
        with open("/proc/%d/stat" % pid, "r", encoding="utf-8") as fh:
            state = fh.read().rsplit(")", 1)[-1].split()
        if state and state[0] == "Z":
            return False
    except (OSError, IndexError):
        pass
    return True


def running():
    """True when the pid file names a live floating Jawn."""
    pid = read_pid()
    if not alive(pid):
        return False
    cmdline = _cmdline(pid)
    if not cmdline:
        return True
    return WIDGET_SCRIPT in cmdline or "jawnos_desktop.widget" in cmdline


def desktop_owner(pid):
    """The desktop pid a widget watches, or 0 for a standalone/manual run."""
    parts = [part for part in _cmdline(pid).split("\0") if part]
    for index, part in enumerate(parts):
        if part == "--desktop-pid" and index + 1 < len(parts):
            try:
                return int(parts[index + 1])
            except (TypeError, ValueError):
                return 0
    return 0


def _systemctl(*actions):
    if (os.environ.get("JAWNOS_NO_SYSTEMD") or "").strip() in ("1", "true", "yes"):
        return False
    tool = shutil.which("systemctl")
    if not tool:
        return False
    try:
        done = subprocess.run([tool, "--user"] + list(actions) + [WIDGET_UNIT],
                              stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return False
    return done.returncode == 0


def start(desktop_pid=None):
    """Start the floating Jawn tied to this desktop app, unless he is already up.

    Returns True when a widget is (or was already) running. A machine without a
    display, or without the widget installed, is a quiet no-op.
    """
    if not has_display():
        return False
    script = widget_script()
    if not os.path.isfile(script):
        return False
    wanted = int(desktop_pid or os.getpid())
    if running():
        owner = desktop_owner(read_pid())
        # A manual/unit widget has no owner and can serve this session. A
        # widget tied to an older app would quit with that app, so replace it.
        if owner in (0, wanted):
            return True
        stop()
    # A widget started by the login unit does not watch this session; retire it
    # and start one that does.
    _systemctl("stop")
    try:
        subprocess.Popen(
            [sys.executable, script, "--desktop-pid", str(wanted)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True, close_fds=True)
    except OSError:
        return False
    return True


def session_start(desktop_pid=None):
    """Begin one desktop-app session: the marker, the listener, then the face.

    The marker is written first: a listener started by the login unit or by
    `jawnosctl voice enable` reads it and becomes tied to this app. The widget
    gets the pid directly, but the marker is what a crash leaves for the
    listener's watchdog.
    """
    pid = int(desktop_pid or os.getpid())
    session.mark(pid)
    voice_service.start()
    if session.surface() == "webui":
        return False
    return start(pid)


def session_stop():
    """End the session: stop the microphone, then the face, then drop the marker."""
    voice_service.stop()
    stopped = stop()
    session.clear()
    return stopped


def stop(wait=4.0):
    """Stop the floating Jawn, whether the unit or the shell started it."""
    _systemctl("stop")
    pid = read_pid()
    if not alive(pid):
        _clear_pid()
        return False
    cmdline = _cmdline(pid)
    if cmdline and WIDGET_SCRIPT not in cmdline and "jawnos_desktop.widget" not in cmdline:
        # A stale pid file points at an unrelated process now.
        _clear_pid()
        return False
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        _clear_pid()
        return False
    deadline = time.time() + max(0.0, float(wait))
    while time.time() < deadline:
        if not alive(pid):
            _clear_pid()
            return True
        time.sleep(0.05)
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    _clear_pid()
    return True


def _clear_pid():
    try:
        os.unlink(pid_path())
    except OSError:
        pass
