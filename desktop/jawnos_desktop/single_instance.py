"""``jawnos-desktop`` is one window per user.

A second launch -- the desktop icon, a ``jawnos-desktop`` (or ``jawnos-qt``)
start from a terminal, an autostart entry firing twice -- would otherwise put
up a second Manager window on the same profile, with the same tray, the same
floating-Jawn session and two supervisors ticking. Instead the first window
binds a user-only local socket (the single-instance mutex, as Browse does with
its own socket) and a later launch hands it a ``focus`` request over that
socket and exits, so the running window is raised and focused in its place.

The socket belongs to the house user only (mode 0600, under the XDG state dir
or ``$JAWNOS_DESKTOP_SOCKET``) and is out of band: no page ever sees it, and
the closed request set is just ``focus`` and ``ping``, one validated JSON line
each. The accept loop runs on a daemon thread; a ``focus`` is marshalled onto
the GUI thread (the shell pumps :meth:`FocusServer.pump` from its own timer)
because a toolkit window must never be touched from the socket thread.

One-shot launches never join this: ``--probe`` measures a build and exits, and
the ``--call`` RTC sidecar is its own window beside a running shell. Both are
excluded by the shells and by the launcher's early check. A person who really
wants a second window can say so with ``JAWNOS_DESKTOP_SINGLE_INSTANCE=0``.

This module is toolkit-free on purpose: the launcher, the Qt shell and the
GTK panel all share it, and a stale socket file left by a dead process is
replaced while a live listener's file is never unlinked.
"""

import json
import logging
import os
import queue
import socket
import stat
import threading

LOG = logging.getLogger(__name__)

CONTROL_SOCKET_ENV = "JAWNOS_DESKTOP_SOCKET"
CONTROL_SOCKET_NAME = "desktop-control.sock"
CONTROL_MAX_REQUEST = 65536
CONTROL_MAX_RESPONSE = 65536
CONTROL_ACCEPT_TIMEOUT = 0.5
CONTROL_HANDLER_WAIT = 10.0
ENABLE_ENV = "JAWNOS_DESKTOP_SINGLE_INSTANCE"

# Flags whose launch is a one-off window, never a second desktop window: the
# probe measures and exits, and --call joins a call from its own sidecar page.
ONE_OFF_FLAGS = ("--probe", "--call", "--capture", "--measure-pid")


def control_socket_path():
    """The per-user socket the running desktop window listens on."""
    override = (os.environ.get(CONTROL_SOCKET_ENV) or "").strip()
    if override:
        return override
    from . import core_paths
    return os.path.join(core_paths.state_dir(), CONTROL_SOCKET_NAME)


def single_instance_enabled():
    """False only when the person opted out with ``..._SINGLE_INSTANCE=0``."""
    raw = (os.environ.get(ENABLE_ENV) or "").strip().lower()
    return raw not in ("0", "false", "no", "off")


def is_one_off(argv):
    """True for a ``--probe`` / ``--call`` launch, which never forwards."""
    for arg in argv or ():
        if arg in ONE_OFF_FLAGS or any(
                arg.startswith(flag + "=") for flag in ONE_OFF_FLAGS):
            return True
    return False


def should_forward(argv):
    """Whether this launch should ask a running window to focus itself."""
    return single_instance_enabled() and not is_one_off(argv)


def control_parse_request(raw):
    """Validate one request line; returns ``(request, error)``."""
    if not isinstance(raw, str) or not raw.strip():
        return None, "empty request"
    if len(raw.encode("utf-8", "replace")) > CONTROL_MAX_REQUEST:
        return None, "request too large"
    try:
        payload = json.loads(raw)
    except ValueError:
        return None, "not json"
    if not isinstance(payload, dict):
        return None, "request must be an object"
    cmd = payload.get("cmd")
    if cmd not in ("focus", "ping"):
        return None, "unknown command"
    return {"cmd": cmd}, None


def _control_connect(path, timeout):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(path)
    except OSError:
        sock.close()
        raise
    return sock


def control_request(payload, socket_path=None, timeout=4.0):
    """Send one JSON request to the running desktop window.

    Returns the answer dict, or None when no window is listening (or none
    answered in time -- the caller then starts its own window).
    """
    path = socket_path or control_socket_path()
    try:
        data = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
    except (TypeError, ValueError):
        return {"ok": False, "error": "the request could not be encoded"}
    if len(data) > CONTROL_MAX_REQUEST:
        return {"ok": False, "error": "request too large"}
    try:
        sock = _control_connect(path, timeout)
    except OSError:
        return None
    try:
        sock.sendall(data)
        raw = b""
        while b"\n" not in raw and len(raw) < CONTROL_MAX_RESPONSE:
            chunk = sock.recv(65536)
            if not chunk:
                break
            raw += chunk
    except OSError:
        return None
    finally:
        try:
            sock.close()
        except OSError:
            pass
    first = raw.split(b"\n", 1)[0]
    try:
        answer = json.loads(first.decode("utf-8", "replace"))
    except ValueError:
        answer = None
    if not isinstance(answer, dict):
        return {"ok": False,
                "error": "the running window returned an unreadable answer"}
    return answer


def forward_focus(socket_path=None, timeout=CONTROL_HANDLER_WAIT):
    """Ask the running desktop window to raise and focus itself.

    Returns its answer dict when it was listening, or None so the caller
    starts a window of its own.
    """
    return control_request({"cmd": "focus"}, socket_path=socket_path,
                           timeout=timeout)


def _control_listening(path):
    try:
        sock = _control_connect(path, 0.3)
    except OSError:
        return False
    try:
        sock.close()
    except OSError:
        pass
    return True


def control_listen(path=None, logger=None):
    """Bind and listen on the control socket, or None when a window owns it.

    A socket file left by a dead process is replaced; a live listener's file
    is never unlinked. The socket is user-only (0600).
    """
    path = path or control_socket_path()
    log = logger or LOG
    parent = os.path.dirname(path) or "."
    try:
        os.makedirs(parent, mode=0o700, exist_ok=True)
    except OSError as exc:
        log.warning("could not create the desktop control directory: %s", exc)
        return None
    for attempt in (0, 1):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            sock.bind(path)
        except OSError:
            sock.close()
            if attempt == 0 and not _control_listening(path):
                try:
                    mode = os.lstat(path).st_mode
                except OSError:
                    mode = None
                if mode is not None and stat.S_ISSOCK(mode):
                    try:
                        os.unlink(path)
                        continue
                    except OSError:
                        return None
            return None
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
        try:
            sock.listen(8)
            sock.settimeout(CONTROL_ACCEPT_TIMEOUT)
        except OSError:
            try:
                sock.close()
            except OSError:
                pass
            try:
                os.unlink(path)
            except OSError:
                pass
            return None
        return sock
    return None


class FocusServer:
    """Serve the control socket, marshalling ``focus`` onto the GUI thread.

    The accept loop runs on a daemon thread. ``ping`` is answered there at
    once; ``focus`` is queued for :meth:`pump`, which the shell calls from its
    GUI timer, and the socket thread waits (bounded) for the answer so the
    second launch exits only once the window has actually been raised.
    """

    def __init__(self, listener, path, focus, logger=None):
        self._listen = listener
        self.path = path
        self._focus = focus
        self._log = logger or LOG
        self._stop = threading.Event()
        self._thread = None
        self._queue = queue.Queue()

    @classmethod
    def start_listener(cls, listener, path, focus, logger=None):
        server = cls(listener, path, focus, logger=logger)
        server._thread = threading.Thread(
            target=server._serve, name="desktop-control", daemon=True)
        server._thread.start()
        return server

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._listen.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            if self._stop.is_set():
                try:
                    conn.close()
                except OSError:
                    pass
                break
            try:
                self._handle_connection(conn)
            except Exception:
                self._log.exception("desktop control request failed")
                try:
                    conn.close()
                except OSError:
                    pass

    def _handle_connection(self, conn):
        with conn:
            try:
                conn.settimeout(4.0)
                raw = b""
                while b"\n" not in raw and len(raw) <= CONTROL_MAX_REQUEST:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    raw += chunk
            except OSError:
                return
            text = raw.split(b"\n", 1)[0].decode("utf-8", "replace")
            request, error = control_parse_request(text)
            if error:
                answer = {"ok": False, "error": error}
            elif request["cmd"] == "ping":
                answer = {"ok": True, "app": "jawnos-desktop",
                          "pid": os.getpid()}
            else:
                answer = self._dispatch_focus()
            try:
                line = (json.dumps(answer, separators=(",", ":"))
                        + "\n").encode("utf-8")
            except (TypeError, ValueError):
                line = b'{"ok":false,"error":"the window could not answer"}\n'
            if len(line) > CONTROL_MAX_RESPONSE:
                line = b'{"ok":false,"error":"the answer is too large"}\n'
            try:
                conn.sendall(line)
            except OSError:
                pass

    def _dispatch_focus(self):
        box = {"event": threading.Event(), "value": None}
        self._queue.put(box)
        if not box["event"].wait(CONTROL_HANDLER_WAIT):
            return {"ok": False, "error": "the window did not answer"}
        return box["value"] or {"ok": False,
                                "error": "the window did not answer"}

    def pump(self):
        """Run queued ``focus`` requests on the GUI thread. Returns True to
        keep the caller's timer armed (both shells ignore it; it is the
        GTK timeout convention)."""
        while True:
            try:
                box = self._queue.get_nowait()
            except queue.Empty:
                break
            try:
                focused = bool(self._focus())
            except Exception:
                self._log.exception("desktop focus request failed")
                focused = False
            box["value"] = (
                {"ok": True, "app": "jawnos-desktop", "pid": os.getpid()}
                if focused else
                {"ok": False, "error": "the window could not be focused"})
            box["event"].set()
        return True

    def stop(self):
        self._stop.set()
        try:
            self._listen.close()
        except OSError:
            pass
        if self._thread is not None and self._thread is not threading.current_thread():
            self._thread.join(timeout=2.0)
        try:
            if os.path.exists(self.path):
                os.unlink(self.path)
        except OSError:
            pass
