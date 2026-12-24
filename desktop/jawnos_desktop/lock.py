"""jawnos-lock -- the JawnOS padlock lock screen for the JawnOS compositor.

The lock screen is two pieces working together:

* ``desktop/compositor/lock_ui.c`` (``jawnos-lock-ui``) owns the
  ext-session-lock-v1 surface and draws the padlock frame with Cairo.
* this module owns the handshake: it locks this screen through the manager
  (``--scope all`` locks the whole house), asks the paired phones/laptops for
  a fingerprint prompt, and waits for the house to be opened. When the state
  says unlocked (a phone's or laptop's fingerprint, the paper code, or an
  explicit unlock), it sends ``unlock`` to the lock surface.

The two talk over the lock surface's stdin/stdout, which keeps the screen up
even when the shell or the page is gone and lets the driver be tested without
a compositor::

    jawnos-lock [--scope screen|all] [--target UUID] [--title TEXT]

The lock screen is the padlock page's look: a black ground with the hand-drawn
padlock and the same ways in. It is intentionally a session lock first; the
manager's own padlock state remains the authority on whether the house is
open.
"""

import argparse
import logging
import os
import queue
import signal
import subprocess
import sys
import threading
import time
import urllib.parse

from . import DESKTOP_DIR, core, usage

LOG = logging.getLogger("jawnos.lock")

ROOT_DIR = os.path.dirname(DESKTOP_DIR)
UI_NAME = "jawnos-lock-ui"
DEFAULT_STATUS = "Waiting for your fingerprint on another device."
ASKED_STATUS = "Sent. Confirm the fingerprint on your phone or laptop."
TITLE_HOUSE = "The house is locked."
TITLE_SCREEN = "This screen is locked."
LOCK_UI_BUILD_TIMEOUT = 120.0


def ui_binary_path(root=None):
    root = root or ROOT_DIR
    return os.path.join(root, "desktop", "compositor", "build", UI_NAME)


def ensure_ui(root=None, build=True, runner=None):
    """The lock-surface binary, building it on a fresh checkout if needed."""
    root = root or ROOT_DIR
    path = ui_binary_path(root)
    if os.path.isfile(path) and os.access(path, os.X_OK):
        return path
    if not build:
        return ""
    script = os.path.join(root, "desktop", "compositor", "build-lock.sh")
    if not os.path.isfile(script):
        return ""
    run = runner or subprocess.run
    try:
        run(["sh", script, path], check=True,
            timeout=LOCK_UI_BUILD_TIMEOUT, stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE)
    except Exception as exc:  # noqa: BLE001 - a missing build tool is a fact
        LOG.warning("could not build %s: %s", UI_NAME, exc)
        return ""
    if os.path.isfile(path) and os.access(path, os.X_OK):
        return path
    return ""


def lock_session(client, scope="screen", device_uuid=""):
    """Ask the manager to lock this screen or the whole house."""
    data = {
        "scope": "all" if (scope or "all") == "all" else "",
        "device_uuid": device_uuid or "",
    }
    try:
        answer = client.post_form("/manager/lock_session", data)
    except Exception as exc:  # noqa: BLE001
        LOG.warning("lock_session failed: %s", exc)
        return {}
    return answer if isinstance(answer, dict) else {}


def ask_for_unlock(client, target="", device_uuid=""):
    """Ask every paired phone/laptop for a fingerprint confirmation."""
    try:
        answer = client.post_form("/manager/security/padlock_phone_show", {
            "mode": "locker",
            "target": target or "",
            "device_uuid": device_uuid or "",
        })
    except Exception as exc:  # noqa: BLE001
        LOG.warning("padlock_phone_show failed: %s", exc)
        return {}
    return answer if isinstance(answer, dict) else {}


def padlock_state(client, device_uuid=""):
    """The manager's padlock state for this screen, or {} when unavailable."""
    query = ""
    if device_uuid:
        query = "?" + urllib.parse.urlencode({"device_uuid": device_uuid})
    try:
        answer = client.get_json("/manager/security/padlock_state" + query)
    except Exception as exc:  # noqa: BLE001
        LOG.debug("padlock_state failed: %s", exc)
        return {}
    return answer if isinstance(answer, dict) else {}


def is_unlocked(state, house=True):
    """True only when the manager explicitly says this lock is open."""
    if not isinstance(state, dict) or not state.get("ok"):
        return False
    if state.get("locked"):
        return False
    if house and state.get("global_locked"):
        return False
    return True


def title_for(scope, explicit=None):
    if explicit:
        return explicit
    return TITLE_HOUSE if (scope or "all") == "all" else TITLE_SCREEN


class LockDriver:
    """Run one lock surface against the manager's padlock state."""

    def __init__(self, ui_path, client=None, scope="screen", target="",
                 title="", jawn_dir=None, device_uuid="",
                 poll_interval=1.0, locked_timeout=10.0, popen=None,
                 stop_event=None, logger=None, now=None, max_relaunches=3):
        self.ui_path = ui_path
        self.client = client
        self.scope = "all" if (scope or "screen") == "all" else "screen"
        self.target = target or ""
        self.title = title_for(self.scope, title)
        self.jawn_dir = jawn_dir
        self.poll_interval = max(0.05, float(poll_interval or 1.0))
        self.locked_timeout = max(0.2, float(locked_timeout or 10.0))
        self.popen = popen or self._popen
        self.stop = stop_event or threading.Event()
        self.log = logger or LOG
        self.now = now or time.monotonic
        self.proc = None
        self.device_uuid = device_uuid or ""
        self.ui_lines = queue.Queue()
        self.max_relaunches = max(0, int(max_relaunches or 0))
        self.relaunches = 0

    def _popen(self, argv):
        return subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, bufsize=1)

    def ui_argv(self):
        return [self.ui_path, "--title", self.title, "--status", DEFAULT_STATUS]

    def _manager(self):
        if self.client is None:
            self.client = usage.ManagerClient(jawn_dir=self.jawn_dir)
        return self.client

    def send(self, line):
        proc = self.proc
        if proc is None or proc.stdin is None:
            return False
        try:
            proc.stdin.write(line + "\n")
            proc.stdin.flush()
            return True
        except Exception:  # noqa: BLE001 - the surface went away
            return False

    def _reader(self, proc, lines=None):
        target = lines if lines is not None else self.ui_lines
        try:
            if proc.stdout is not None:
                for line in proc.stdout:
                    target.put(line.strip())
        except Exception:  # noqa: BLE001
            pass
        target.put(None)

    def _start_ui(self):
        """Start one lock surface and a fresh reader queue for its lines."""
        proc = self.popen(self.ui_argv())
        if proc is None:
            return None
        self.proc = proc
        lines = queue.Queue()
        self.ui_lines = lines
        threading.Thread(target=self._reader, args=(proc, lines),
                         name="jawnos-lock-ui-reader", daemon=True).start()
        return proc

    def _drain(self):
        lines = []
        for _ in range(64):
            try:
                line = self.ui_lines.get_nowait()
            except queue.Empty:
                break
            if line is None:
                lines.append("")
                break
            lines.append(line)
        return lines

    def _wait_locked(self):
        deadline = self.now() + self.locked_timeout
        while not self.stop.is_set():
            try:
                line = self.ui_lines.get(timeout=0.1)
            except queue.Empty:
                if self.proc is not None and self.proc.poll() is not None:
                    return False
                if self.now() >= deadline:
                    return False
                continue
            if line is None:
                return False
            if line == "locked":
                return True
            if line == "finished":
                return False
            if line == "ask":
                # A key before the locked event is harmless; ask once locked.
                continue
        return False

    def _manager_lock_and_ask(self):
        client = self._manager()
        local = self.device_uuid or core.local_device_uuid(self.jawn_dir) or ""
        state = padlock_state(client, local)
        if isinstance(state, dict) and isinstance(state.get("device"), str):
            self.device_uuid = state.get("device") or local
        else:
            self.device_uuid = local
        target = (self.target or self.device_uuid) if self.scope == "screen" else self.target
        self.target = target
        if self.scope == "screen" and not self.device_uuid:
            self.log.warning(
                "no paired device id for this screen; the manager will lock the house")
        answer = lock_session(client, scope=self.scope,
                              device_uuid=self.device_uuid)
        if not answer.get("ok"):
            self.log.warning(
                "the manager did not confirm the session lock; the screen stays locked")
        self.ask(client)
        return target

    def ask(self, client=None):
        client = client or self._manager()
        return ask_for_unlock(client, target=self.target,
                              device_uuid=self.device_uuid)

    def _terminate(self):
        proc = self.proc
        if proc is None:
            return
        try:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=2.0)
                except Exception:  # noqa: BLE001
                    proc.kill()
        except Exception:  # noqa: BLE001
            pass

    def _wait_exit(self, timeout=5.0):
        proc = self.proc
        if proc is None:
            return None
        try:
            return proc.wait(timeout=timeout)
        except Exception:  # noqa: BLE001
            self._terminate()
            return None

    def _relaunch(self):
        """Take over the still-locked session with a replacement lock surface."""
        if self.relaunches >= self.max_relaunches:
            return False
        self.relaunches += 1
        self.log.warning(
            "the lock screen exited before the session was unlocked; "
            "starting a replacement")
        self._terminate()
        if self._start_ui() is None:
            self.log.error("could not start a replacement lock screen")
            return False
        if not self._wait_locked():
            self.log.error(
                "the replacement lock screen did not lock the session")
            self._terminate()
            return False
        self.send("status " + ASKED_STATUS)
        return True

    def run(self):
        if self._start_ui() is None:
            self.log.error("could not start the lock screen")
            return 1
        try:
            if not self._wait_locked():
                if self.stop.is_set():
                    self._terminate()
                    return 1
                self.log.error("the lock screen did not lock the session")
                self._terminate()
                return 1
            self._manager_lock_and_ask()
            client = self._manager()
            house = self.scope == "all"
            while not self.stop.is_set():
                for line in self._drain():
                    if line == "ask":
                        self.ask(client)
                        self.send("status " + ASKED_STATUS)
                    elif line == "finished":
                        return 0
                    elif line == "":
                        break
                state = padlock_state(client, self.device_uuid)
                if is_unlocked(state, house=house):
                    self.send("unlock")
                    self._wait_exit()
                    return 0
                if self.proc.poll() is not None:
                    if not self._relaunch():
                        self.log.error(
                            "the lock screen exited before the session was unlocked")
                        return 1
                    continue
                self.stop.wait(self.poll_interval)
            self._terminate()
            return 1
        finally:
            if self.proc is not None:
                try:
                    if self.proc.poll() is None:
                        self._terminate()
                except Exception:  # noqa: BLE001
                    pass


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawnos-lock",
        description="Lock the JawnOS compositor session with the padlock screen "
                    "and unlock it from a paired phone or laptop's fingerprint.")
    parser.add_argument("--scope", choices=("screen", "all"), default="screen",
                        help="lock only this screen (default) or the whole house")
    parser.add_argument("--target", default="",
                        help="device uuid for a single-screen lock "
                             "(default this screen's paired device)")
    parser.add_argument("--title", default="",
                        help="override the padlock heading")
    parser.add_argument("--jawn-dir", default=None,
                        help="jawn checkout directory (default desktop settings)")
    parser.add_argument("--ui", default="",
                        help="path to jawnos-lock-ui (default the built binary)")
    parser.add_argument("--poll", type=float, default=1.0,
                        help="seconds between padlock state checks")
    parser.add_argument("--no-build", action="store_true",
                        help="do not build jawnos-lock-ui when it is missing")
    parser.add_argument("--verbose", action="store_true",
                        help="log driver details")
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=logging.INFO if args.verbose else logging.WARNING,
        format="jawnos-lock: %(message)s")

    ui_path = args.ui or ensure_ui(build=not args.no_build)
    if not ui_path or not (os.path.isfile(ui_path)
                           and os.access(ui_path, os.X_OK)):
        sys.stderr.write(
            "jawnos-lock: jawnos-lock-ui is not built; run "
            "sh desktop/compositor/build-lock.sh\n")
        return 1

    stop = threading.Event()

    def halt(*_args):
        stop.set()

    try:
        signal.signal(signal.SIGTERM, halt)
        signal.signal(signal.SIGINT, halt)
    except Exception:  # noqa: BLE001
        pass

    driver = LockDriver(
        ui_path, scope=args.scope, target=args.target, title=args.title,
        jawn_dir=args.jawn_dir, poll_interval=args.poll, stop_event=stop,
        logger=logging.getLogger("jawnos.lock"))
    return driver.run()
