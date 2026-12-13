"""Start and stop the desktop wake-word listener with the desktop app.

The listener stays opt-in: `voice.json` still decides whether it runs at all.
When it is on, it is part of the same session as the window and the floating
Jawn. The shell starts it after writing the session marker and stops it on the
way out; the daemon watches the marker so a crash takes the microphone with it.

`jawnosctl voice enable` still works from a terminal on a machine with no app:
without a session marker the listener is a standalone run and keeps its old
behaviour.
"""

import os
import shutil
import signal
import subprocess
import sys
import time

from . import DESKTOP_DIR, session, voice

VOICE_UNIT = "jawnos-voice.service"
VOICE_DAEMON = "jawnos-voice-daemon"


def unit_path():
    override = os.environ.get("JAWNOS_VOICE_UNIT")
    if override:
        return os.path.expanduser(override)
    return os.path.join(os.path.expanduser("~/.config/systemd/user"),
                        VOICE_UNIT)


def daemon_script():
    override = os.environ.get("JAWNOS_VOICE_DAEMON")
    if override:
        return os.path.expanduser(override)
    return os.path.join(DESKTOP_DIR, VOICE_DAEMON)


def enabled():
    """The person's own opt-in, from the same voice.json the Sound app writes."""
    return bool(voice.load_settings().get("enabled"))


def helper_ready():
    """A configured listener without its gate is not something to start."""
    path = os.environ.get("JAWNOS_WAKEWORD") or voice.helper_path()
    return os.access(path, os.X_OK)


def running():
    return voice.read_pid() is not None


def _systemctl(*actions):
    if (os.environ.get("JAWNOS_NO_SYSTEMD") or "").strip() in ("1", "true", "yes"):
        return False
    tool = shutil.which("systemctl")
    if not tool:
        return False
    try:
        done = subprocess.run([tool, "--user"] + list(actions) + [VOICE_UNIT],
                              stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return False
    return done.returncode == 0


def start():
    """Start the listener when the person has opted in.

    Returns True when a listener is running afterwards. A machine without the
    gate built, or with the listener off, is a quiet no-op.
    """
    if not enabled() or not helper_ready():
        return False
    if running():
        return True
    if os.path.isfile(unit_path()) and _systemctl("start"):
        return True
    script = daemon_script()
    if not os.path.isfile(script):
        return False
    try:
        subprocess.Popen(
            [sys.executable, script],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True, close_fds=True)
    except OSError:
        return False
    return True


def stop(wait=4.0):
    """Stop the listener, whether the unit or the app started it."""
    if os.path.isfile(unit_path()):
        _systemctl("stop")
    pid = voice.read_pid()
    if not pid or not session.pid_alive(pid):
        return False
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        return False
    deadline = time.time() + max(0.0, float(wait))
    while time.time() < deadline:
        if not session.pid_alive(pid):
            return True
        time.sleep(0.05)
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    return True
