"""``jawnos-usage`` -- the Sway/X11 app-focus and outside-browser watcher.

The compositor or the X server knows which window a person is actually looking
at. This process subscribes to Sway's IPC under Sway, or reads the X server's
``_NET_ACTIVE_WINDOW``, ``WM_CLASS`` and title with ``xprop`` under X11, and
turns each focus span into a ``usage_sessions`` row with ``kind=app``. When the
focused window is a browser, it also asks
``scripts/accessibility_linux.pl --active`` for the address-bar URL and queues a
second row with ``kind=site`` and ``source=browser``; the manager's existing
domain -> app map then keeps the matching appointment running.

* on a focus change it closes the previous span and queues it,
* every :data:`FLUSH_SECONDS` it posts the queued spans (and rolls the open one
  so a crash cannot lose more than the last half-minute),
* on exit it closes the open span and posts it.

The manager credential is the one the desktop app already holds: the login
ticket in :mod:`jawnos_desktop.secrets` (keyring, else the encrypted file). The
ticket is loaded once to mint a ``president`` session cookie, and every request
then rides that cookie -- no new token is minted and no secret is embedded here.

The helpers at the top (``get_workspaces``, ``get_tree``, ``focused_container``,
...) are also used by the session bar, so both surfaces read Sway the same way.
"""

import argparse
import collections
import datetime
import hashlib
import http.cookiejar
import json
import logging
import os
import re
import shutil
import ssl
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from . import DESKTOP_DIR, compositor_ipc, core, secrets
from .sites import normalise_url, registrable_domain

LOG = logging.getLogger("jawnos.usage")

KIND = "app"
SOURCE = "sway"
COMPOSITOR_SOURCE = "compositor"
COMPOSITOR_POLL_SECONDS = 1.0
SITE_KIND = "site"
SITE_SOURCE = "browser"
MIN_SPAN_MS = 1000
MAX_SPAN_MS = 12 * 60 * 60 * 1000
FLUSH_SECONDS = 30
JSON_REPLY_LIMIT = 2 * 1024 * 1024
MAX_PENDING = 1000
SITE_PROBE_TTL_MS = 60_000
X11_POLL_SECONDS = 1.0
X11_XPROP_TIMEOUT = 2.0
RESTART_EXIT = 2
# Distinct exits a systemd unit must not restart on: another watcher owns the
# single-instance lock, or the login has no focus source yet. A plain failure
# (a crash) stays a failure and is restarted.
LOCKED_EXIT = 3
NO_SOURCE_EXIT = 4

# A browser's focused window is the only outside program whose current page can
# be read reliably: its accessible tree carries the address bar. Keying on the
# compositor's app id keeps the probe off every other window. The list is
# deliberately generous; a miss only means no site span, never a wrong one.
BROWSER_KEYS = frozenset({
    "firefox", "navigator", "librewolf", "waterfox", "tor-browser",
    "mullvad-browser", "chromium", "chrome", "google-chrome",
    "google-chrome-stable", "brave", "brave-browser", "microsoft-edge",
    "msedge", "vivaldi", "vivaldi-stable", "opera", "epiphany",
    "gnome-web", "falkon", "qutebrowser", "webkit2gtk",
})

# Lock screens and private browsing windows are not app time: they are the
# person deliberately not being observed, so the watcher closes the span and
# records nothing while one is focused.
LOCK_APPS = frozenset({
    "swaylock", "swaylock-effects", "gtklock", "hyprlock", "i3lock",
    "xsecurelock", "swayidle", "swaybg", "xscreensaver", "light-locker",
    "xfce4-screensaver", "gnome-screensaver", "mate-screensaver",
    "cinnamon-screensaver",
})
PRIVATE_TITLE = re.compile(
    r"(?i)(private browsing|private window|incognito|inprivate|"
    r"lock screen|screen locked|^locked$)"
)


# --------------------------------------------------------------------------
# Sway IPC (swaymsg)
# --------------------------------------------------------------------------

def swaymsg_available():
    return shutil.which("swaymsg") is not None


def swaymsg(args, timeout=3.0):
    """Run one ``swaymsg`` query and return its JSON, or None.

    ``-t subscribe`` is not run through here: it streams until killed, so the
    watcher owns that process itself.
    """
    exe = shutil.which("swaymsg")
    if not exe:
        return None
    try:
        done = subprocess.run(
            [exe] + list(args), capture_output=True, timeout=timeout,
            env=_sway_env())
    except (OSError, subprocess.TimeoutExpired):
        return None
    if done.returncode != 0:
        return None
    try:
        return json.loads(done.stdout.decode("utf-8", "replace"))
    except ValueError:
        return None


def _sway_env():
    env = dict(os.environ)
    # A session started by greetd/`sway --unsupported-gpu` may not have exported
    # SWAYSOCK to the exec'd children; swaymsg can usually find it beside the
    # Wayland socket, but pass an explicit one through when it is known.
    if not env.get("SWAYSOCK") and env.get("I3SOCK"):
        env["SWAYSOCK"] = env["I3SOCK"]
    return env


def stop_process(proc, timeout=2.0):
    """Stop a child and always reap it, so an exited swaymsg never lingers."""
    if proc is None:
        return
    try:
        proc.terminate()
        proc.wait(timeout=timeout)
        return
    except Exception:
        pass
    try:
        proc.kill()
    except OSError:
        pass
    try:
        proc.wait(timeout=timeout)
    except Exception:
        pass


def get_workspaces():
    value = swaymsg(["-t", "get_workspaces"])
    return value if isinstance(value, list) else []


def get_tree():
    value = swaymsg(["-t", "get_tree"])
    return value if isinstance(value, dict) else {}


def walk_tree(node):
    """Yield a Sway tree node and every child (tiling and floating)."""
    if not isinstance(node, dict):
        return
    yield node
    for child in node.get("nodes") or []:
        yield from walk_tree(child)
    for child in node.get("floating_nodes") or []:
        yield from walk_tree(child)


def container_app_key(node):
    """The app identity of a Sway container: app_id, else the X11 class."""
    if not isinstance(node, dict):
        return ""
    app_id = (node.get("app_id") or "").strip()
    if app_id:
        return app_id
    props = node.get("window_properties") or {}
    if not isinstance(props, dict):
        return ""
    for name in ("class", "instance"):
        value = (props.get(name) or "").strip()
        if value:
            return value
    return ""


def focused_container(tree):
    """The focused leaf window in a ``get_tree`` answer, or None."""
    if not isinstance(tree, dict):
        return None
    for node in walk_tree(tree):
        if not node.get("focused"):
            continue
        if container_app_key(node):
            return node
    return None


def private_app(key, title):
    """True for a lock screen, a private browser window, or no app at all."""
    name = (key or "").strip().lower()
    if not name:
        return True
    if name in LOCK_APPS or name.startswith("swaylock"):
        return True
    return bool(PRIVATE_TITLE.search(title or ""))


def private_window(node):
    """True for a lock screen, a private browser window, or no app at all."""
    title = (node.get("name") or "") if isinstance(node, dict) else ""
    return private_app(container_app_key(node), title)


def focused_detail_from_tree(tree):
    """(key, title, ok): the focused app, its window title, and whether Sway answered.

    ``ok`` is False when the tree query failed, so a transient IPC error never
    ends the session that is currently open.
    """
    if not isinstance(tree, dict) or not tree:
        return None, "", False
    node = focused_container(tree)
    if node is None:
        return "", "", True
    if private_window(node):
        return "", "", True
    title = (node.get("name") or "") if isinstance(node, dict) else ""
    return container_app_key(node), str(title).strip(), True


def focused_row_visible(row):
    """True when a focused compositor row is actually on screen."""
    if not isinstance(row, dict):
        return False
    if str(row.get("kind") or "") == "page":
        return (bool(row.get("visible", True))
                and bool(row.get("mapped", True))
                and bool(row.get("surface", False))
                and not bool(row.get("occluded", False)))
    return bool(row.get("mapped", True)) and not bool(row.get("minimized"))


def focused_detail_from_list(res):
    """(key, title, ok): the focused row in one compositor ``list`` answer."""
    if not isinstance(res, dict) or not res.get("ok"):
        return None, "", False
    try:
        active = int(res.get("active_desk") or 0)
    except (TypeError, ValueError):
        active = 0
    for row in res.get("windows") or []:
        if not isinstance(row, dict):
            continue
        try:
            desk = int(row.get("desk") or active or 0)
        except (TypeError, ValueError):
            desk = active
        if active and desk and desk != active:
            continue
        if not row.get("focused") or not focused_row_visible(row):
            continue
        app = str(row.get("app") or "").strip()
        title = str(row.get("title") or row.get("name") or "").strip()
        if private_app(app, title):
            return "", "", True
        return app, title, True
    return "", "", True


def focused_detail_from_compositor():
    """(key, title, ok): the focused window from the JawnOS compositor IPC."""
    return focused_detail_from_list(compositor_ipc.request("list"))


def focused_key_from_tree(tree):
    """(key, ok): the focused app key, and whether Sway answered at all."""
    key, _title, ok = focused_detail_from_tree(tree)
    return key, ok


def is_browser_app(key):
    """True when a compositor app id names a browser we can read a page from."""
    name = (key or "").strip().lower()
    if not name:
        return False
    return name in BROWSER_KEYS or any(
        token in name for token in ("firefox", "navigator", "chromium",
                                    "chrome", "brave", "vivaldi", "opera",
                                    "webkit"))


_ACTIVE_WINDOW_RE = re.compile(r"window id #\s*(0x[0-9a-fA-F]+|\d+)")
_PROP_RE = re.compile(r"^([A-Za-z0-9_]+)(?:\([^)]*\))?\s*=\s*(.*)$")
_QUOTED_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')


def x11_available():
    """True when an X display and the xprop reader are both present."""
    return bool(os.environ.get("DISPLAY")) and shutil.which("xprop") is not None


def xprop(args, runner=None, timeout=X11_XPROP_TIMEOUT):
    """Run one xprop query and return its text, or None when it cannot answer."""
    if runner is not None:
        return runner(list(args))
    exe = shutil.which("xprop")
    if not exe:
        return None
    try:
        done = subprocess.run([exe] + list(args), capture_output=True,
                              timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if done.returncode != 0:
        return None
    return done.stdout.decode("utf-8", "replace")


def parse_active_window(text):
    """The active window id from ``xprop -root _NET_ACTIVE_WINDOW``, or ''."""
    match = _ACTIVE_WINDOW_RE.search(text or "")
    if not match:
        return ""
    wid = match.group(1)
    return "" if wid in ("0", "0x0", "0X0") else wid


def _unquote(value):
    return value.replace('\\"', '"').replace("\\\\", "\\")


def parse_window_props(text):
    """Read WM_CLASS and the title from one ``xprop -id`` answer."""
    props = {}
    for line in (text or "").splitlines():
        match = _PROP_RE.match(line.strip())
        if not match:
            continue
        name, value = match.group(1), match.group(2).strip()
        if name == "WM_CLASS":
            quoted = _QUOTED_RE.findall(value)
            if quoted:
                props["instance"] = _unquote(quoted[0])
                props["class"] = _unquote(quoted[-1])
            continue
        if name in ("_NET_WM_NAME", "WM_NAME"):
            if name == "WM_NAME" and "title" in props:
                continue
            quoted = _QUOTED_RE.findall(value)
            props["title"] = _unquote(quoted[0]) if quoted else value
    return props


def x11_app_key(instance, klass):
    """The usage key for an X11 window: a browser's lower-case name, else WM_CLASS."""
    for value in (klass, instance):
        if is_browser_app(value):
            return value.strip().lower()
    return (klass or instance or "").strip()


def _xdotool_active_window():
    """A fallback for an X server whose WM does not publish _NET_ACTIVE_WINDOW."""
    exe = shutil.which("xdotool")
    if not exe:
        return ""
    try:
        done = subprocess.run([exe, "getactivewindow"], capture_output=True,
                              timeout=X11_XPROP_TIMEOUT)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    if done.returncode != 0:
        return ""
    return done.stdout.decode("utf-8", "replace").strip()


def focused_detail_from_x11(runner=None):
    """(key, title, ok): the focused X11 window, and whether X answered.

    ``ok`` is False when xprop could not be run or answered for the active
    window, so a transient failure never ends the open span. A missing active
    window is ``("", "", True)``: the person is between windows.
    """
    root = xprop(["-root", "_NET_ACTIVE_WINDOW"], runner)
    if root is None:
        return None, "", False
    wid = parse_active_window(root)
    if not wid and runner is None:
        wid = _xdotool_active_window()
    if not wid:
        return "", "", True
    props_text = xprop(["-id", wid, "WM_CLASS", "_NET_WM_NAME", "WM_NAME"], runner)
    if props_text is None:
        return None, "", False
    props = parse_window_props(props_text)
    key = x11_app_key(props.get("instance", ""), props.get("class", ""))
    title = props.get("title", "")
    if private_app(key, title):
        return "", "", True
    return key, title, True


def resolve_source(requested="auto"):
    """Pick the focus source: explicit, or compositor/Sway/X11 on auto."""
    requested = (requested or "auto").strip().lower()
    if requested in ("sway", "x11", "compositor"):
        return requested
    if requested != "auto":
        return ""
    if compositor_ipc.available():
        return "compositor"
    session = (os.environ.get("XDG_SESSION_TYPE") or "").strip().lower()
    if session == "wayland" and not (os.environ.get("SWAYSOCK")
                                     or os.environ.get("I3SOCK")):
        # GNOME/KDE Wayland has no generic focus API; XWayland would only see
        # the X11 windows, which is a wrong half of the desk.
        return ""
    if (os.environ.get("SWAYSOCK") or os.environ.get("I3SOCK")
            or os.environ.get("WAYLAND_DISPLAY")) and swaymsg_available():
        return "sway"
    if x11_available():
        return "x11"
    if swaymsg_available():
        return "sway"
    return ""


def code_stamp(jawn_dir, files=None):
    """A stamp for the files whose change should restart this watcher.

    The watcher is a long-lived login process, so a pull or a peer sync that
    replaces usage.py, sites.py, the Linux reader or VERSION would otherwise
    leave the old code running until the next login. The contents are hashed,
    not mtimes, so a pure touch or a same-size rewrite still moves the stamp.
    """
    if files is None:
        here = os.path.dirname(os.path.abspath(__file__))
        files = [
            os.path.join(here, "usage.py"),
            os.path.join(here, "sites.py"),
            os.path.join(jawn_dir or "", "VERSION"),
            os.path.join(jawn_dir or "", "scripts", "accessibility_linux.pl"),
        ]
    digest = hashlib.sha1()
    for path in files:
        digest.update(path.encode("utf-8", "replace"))
        digest.update(b"\0")
        try:
            with open(path, "rb") as fh:
                while True:
                    chunk = fh.read(65536)
                    if not chunk:
                        break
                    digest.update(chunk)
        except OSError:
            digest.update(b"missing")
        digest.update(b"\0")
    return "src-" + digest.hexdigest()


def probe_active_site(jawn_dir, key, title, timeout=3.0, runner=None):
    """Read the focused browser's URL through the AT-SPI helper, or None.

    The helper is the same scripts/accessibility_linux.pl the Configure pill
    uses; it honours the machine's paused, blocked and redacted settings. The
    returned URL is normalised to http(s) and never logged here.
    """
    if not is_browser_app(key):
        return None
    jawn_dir = os.path.expanduser(jawn_dir or "")
    script = os.path.join(jawn_dir, "scripts", "accessibility_linux.pl")
    if runner is None:
        if not jawn_dir or not os.path.isfile(script):
            return None
        perl = shutil.which("perl")
        if not perl:
            return None
        runner = lambda: subprocess.run(
            [perl, script, "--active", "--timeout", str(max(1, int(timeout)))],
            capture_output=True, timeout=max(1.0, float(timeout)) + 1.0,
            env=_sway_env())
    try:
        done = runner()
        if done.returncode != 0:
            return None
        data = json.loads(done.stdout.decode("utf-8", "replace"))
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return None
    if not isinstance(data, dict) or not data.get("ok"):
        return None
    if data.get("paused") or data.get("blocked") or data.get("disabled"):
        return None
    url = normalise_url(data.get("url") or "")
    if not url:
        return None
    page_title = str(data.get("window_title") or title or "").strip()
    return {"url": url, "title": page_title, "app": str(data.get("app") or key)}


# --------------------------------------------------------------------------
# The manager credential (the desktop app's stored ticket)
# --------------------------------------------------------------------------

def ticket_url():
    """The login ticket this app already holds, if any.

    Same order as the embedded view: the encrypted store first, then the
    gitignored live token a checkout may keep in ``.shots/ticket.txt``.
    """
    try:
        stored = secrets.load()
        if stored:
            return stored
    except Exception:
        pass
    root = os.path.dirname(DESKTOP_DIR)
    path = os.path.join(root, ".shots", "ticket.txt")
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read().strip() or None
    except OSError:
        return None


def local_midnight_ms(now=None):
    """Epoch milliseconds for local midnight today."""
    stamp = datetime.datetime.fromtimestamp(now if now is not None else time.time())
    start = stamp.replace(hour=0, minute=0, second=0, microsecond=0)
    return int(start.timestamp() * 1000)


def now_ms():
    return int(time.time() * 1000)


class ManagerClient:
    """Minimal authenticated client for the manager's usage routes.

    The manager's app gate accepts the ticket session the desktop already
    stores. Loading the ticket mints the session cookie; the cookie jar then
    carries it on every later request. A self-signed certificate on the box's
    own manager is not verified -- this is the app's own HTTP client, which the
    contract allows (it never applies to a Browse view).
    """

    def __init__(self, jawn_dir=None, timeout=6.0, logger=None):
        self.jawn_dir = os.path.expanduser(jawn_dir or core.load_settings()["jawn_dir"])
        self.timeout = timeout
        self.log = logger or LOG
        self._lock = threading.Lock()
        self._jar = http.cookiejar.CookieJar()
        self._opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self._jar),
            urllib.request.HTTPSHandler(context=ssl._create_unverified_context()),
        )
        self._base = None
        self._last_attempt = 0.0
        self._noted = False

    # ---- login -----------------------------------------------------------

    def _candidate_tickets(self, ticket):
        if not ticket:
            return []
        urls = [ticket]
        try:
            parts = urllib.parse.urlsplit(ticket)
            host = parts.hostname or ""
            if host and host not in ("127.0.0.1", "localhost", "::1"):
                port = parts.port or core.DOCK_PORT
                urls.append(urllib.parse.urlunsplit(
                    parts._replace(netloc="127.0.0.1:%d" % port)))
        except ValueError:
            pass
        return urls

    def _login_locked(self):
        """Mint a session cookie from the stored ticket (or fall back to loopback)."""
        self._last_attempt = time.time()
        ticket = ticket_url()
        for url in self._candidate_tickets(ticket):
            try:
                request = urllib.request.Request(
                    url, headers={"X-Requested-With": "jawnos-usage"})
                with self._opener.open(request, timeout=self.timeout) as response:
                    response.read(200000)
            except Exception as exc:
                self.log.debug("ticket login failed at %s: %s",
                               secrets.mask(url), exc)
                continue
            if len(self._jar):
                parts = urllib.parse.urlsplit(url)
                host = parts.hostname or "127.0.0.1"
                self._base = "https://%s:%d" % (
                    host, core.jawn_working_port(self.jawn_dir))
                self.log.debug("manager session minted from the stored ticket")
                return True
        # No ticket, or none of its addresses answered. Loopback is still worth
        # a try: a live boot trusts it, and `app_access: off` does too.
        self._base = "https://127.0.0.1:%d" % core.jawn_working_port(self.jawn_dir)
        return False

    def _ensure_locked(self):
        if self._base is not None:
            return True
        # A failed login is retried after five minutes, not on every span.
        if self._last_attempt and time.time() - self._last_attempt < 300:
            self._base = "https://127.0.0.1:%d" % core.jawn_working_port(self.jawn_dir)
            return False
        return self._login_locked()

    def _forget_session(self):
        self._base = None
        self._last_attempt = time.time()

    def reset_session(self):
        """Throw away the cookie and mint a fresh one on the next request.

        The manager restarts often while the desktop keeps running; the old
        cookie then answers with the gate page and every voice turn would be
        lost until the process restarted.
        """
        with self._lock:
            self._jar.clear()
            self._base = None
            self._last_attempt = 0.0

    # ---- requests --------------------------------------------------------

    def _fetch(self, path, body=None, content_type=None, limit=65536, timeout=None):
        """One authenticated request -> (raw bytes or None, HTTP status or 0)."""
        with self._lock:
            self._ensure_locked()
            base = self._base or ("https://127.0.0.1:%d"
                                  % core.jawn_working_port(self.jawn_dir))
            url = base + path
            # The manager's CSRF gate recognises an XHR by this exact marker;
            # a cross-origin page cannot set it without a preflight, so it is
            # the app's proof that the POST came from the house's own client.
            headers = {"X-Requested-With": "XMLHttpRequest"}
            if body is not None:
                headers["Content-Type"] = content_type or "application/octet-stream"
            request = urllib.request.Request(url, data=body, headers=headers)
            try:
                with self._opener.open(request, timeout=timeout or self.timeout) as response:
                    return response.read(limit), int(getattr(response, "status", 200) or 0)
            except urllib.error.HTTPError as exc:
                self.log.debug("manager answered %s for %s", exc.code, path)
                return None, int(exc.code or 0)
            except Exception as exc:
                self.log.debug("manager request %s failed: %s", path, exc)
            return None, 0

    def _send(self, path, body=None, content_type=None, limit=65536, timeout=None):
        """One authenticated request. Returns the raw bytes, or None."""
        raw, _status = self._fetch(path, body, content_type, limit, timeout)
        return raw

    @staticmethod
    def _decode_json(raw):
        if raw is None:
            return None, False
        try:
            return json.loads(raw.decode("utf-8", "replace")), True
        except ValueError:
            return None, False

    @staticmethod
    def _session_stale(raw, status):
        """Did the manager answer, but not with this session's JSON?

        A restarted manager answers an old cookie with its denial HTML or an
        unauthorized status (401/403/423); drop the session and retry once so
        a poller such as the lock driver recovers. A transport failure (no
        answer, status 0) is not a stale session and keeps its normal retry.
        """
        return raw is not None or status in (401, 403, 423)

    def _request(self, path, data=None, timeout=None):
        body = urllib.parse.urlencode(data).encode("utf-8") if data else None
        for attempt in (0, 1):
            raw, status = self._fetch(path, body,
                                      "application/x-www-form-urlencoded",
                                      limit=JSON_REPLY_LIMIT, timeout=timeout)
            value, ok = self._decode_json(raw)
            if ok:
                return value
            if self._session_stale(raw, status) and attempt == 0:
                self.reset_session()
            else:
                break
        return None

    def post_form(self, path, data=None, timeout=None):
        """POST urlencoded fields, returning the parsed JSON answer."""
        return self._request(path, data, timeout=timeout)

    def post_bytes(self, path, body, content_type="application/octet-stream",
                   timeout=None):
        """POST a raw body (a clip), returning the parsed JSON answer."""
        raw = self._send(path, body, content_type, timeout=timeout)
        if raw is None:
            return None
        try:
            return json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            return None

    def get_text(self, path, limit=1048576, timeout=None):
        """GET a page as text (the Help window's model list lives in one)."""
        raw = self._send(path, None, None, limit=limit, timeout=timeout)
        return raw.decode("utf-8", "replace") if raw is not None else None

    def get_bytes(self, path, limit=8 * 1024 * 1024, timeout=None):
        """GET raw bytes (a wallpaper picture, a file) with the house session."""
        return self._send(path, None, None, limit=limit, timeout=timeout)

    def get_json(self, path, timeout=None):
        """GET one JSON answer from the manager, or None when it cannot.

        A stale session's HTML answer or unauthorized status drops the session
        and retries once; a dead connection returns None so the caller's next
        poll can try again.
        """
        for attempt in (0, 1):
            raw, status = self._fetch(path, None, None,
                                      limit=JSON_REPLY_LIMIT, timeout=timeout)
            value, ok = self._decode_json(raw)
            if ok:
                return value
            if self._session_stale(raw, status) and attempt == 0:
                self.reset_session()
            else:
                break
        return None

    def post_session(self, record):
        """POST one finished span. Returns True when the manager accepted it."""
        answer = self._request("/manager/usage/session", record)
        if isinstance(answer, dict) and answer.get("ok"):
            self._noted = False
            return True
        # An HTML answer is the app gate or the login screen, not a JSON error:
        # the cookie has gone stale, so let the next flush try the ticket again
        # (after the retry delay, not in a hot loop).
        self._forget_session()
        if not self._noted:
            self._noted = True
            self.log.warning(
                "the manager did not accept the usage session; it is retried "
                "from the stored ticket (app access may be set to Enforce)")
        return False

    def summary_today(self):
        """Rows from /manager/usage/summary for today, or None."""
        now = now_ms()
        query = urllib.parse.urlencode({
            "kind": KIND,
            "from": local_midnight_ms(),
            "to": now,
        })
        answer = self._request("/manager/usage/summary?" + query)
        if not isinstance(answer, dict) or not isinstance(answer.get("rows"), list):
            return None
        return answer["rows"]

    def total_ms_today(self):
        """Today's app time in milliseconds, or None when the manager is silent."""
        rows = self.summary_today()
        if rows is None:
            return None
        total = 0
        for row in rows:
            try:
                total += max(0, int(row.get("total_ms") or 0))
            except (TypeError, ValueError):
                continue
        return total


def format_duration(ms):
    """A compact duration for the bar: 0m, 42m, 1h 05m, 2h."""
    try:
        ms = max(0, int(ms))
    except (TypeError, ValueError):
        return "0m"
    minutes = ms // 60000
    if minutes < 1:
        return "0m"
    hours, minutes = divmod(minutes, 60)
    if hours:
        return "%dh %02dm" % (hours, minutes) if minutes else "%dh" % hours
    return "%dm" % minutes


# --------------------------------------------------------------------------
# The watcher
# --------------------------------------------------------------------------

class FocusWatcher:
    """Turn Sway focus events into app and outside-browser ``usage_sessions``."""

    def __init__(self, client=None, flush_seconds=FLUSH_SECONDS, dry_run=False,
                 logger=None, site_probe=None, site_ttl_ms=SITE_PROBE_TTL_MS,
                 source="sway", code_stamp=None):
        self.client = client
        self.flush_seconds = max(5, int(flush_seconds or FLUSH_SECONDS))
        self.dry_run = dry_run
        self.log = logger or LOG
        self.stop = threading.Event()
        if source == "x11":
            self.source = "x11"
            self.source_name = "x11"
        elif source == "compositor":
            self.source = "compositor"
            self.source_name = COMPOSITOR_SOURCE
        else:
            self.source = "sway"
            self.source_name = SOURCE
        self.code_stamp = code_stamp
        self.restart_requested = False
        self._start_stamp = self._read_code_stamp()
        self._lock = threading.RLock()
        self._queue = collections.deque()
        self._current = None
        self._current_site = None
        self.site_probe = site_probe
        self.site_ttl_ms = max(5000, int(site_ttl_ms or SITE_PROBE_TTL_MS))
        self._probe_cache = {}

    # ---- state ----

    def _read_code_stamp(self):
        if not self.code_stamp:
            return None
        try:
            return self.code_stamp()
        except Exception as exc:
            self.log.debug("could not read the watcher code stamp: %s", exc)
            return None

    def _check_restart(self):
        """Ask for a re-exec when the watcher's own code or VERSION moved."""
        if not self.code_stamp or self._start_stamp is None:
            return False
        if core.git_update_in_progress():
            # The pull is still writing the tree; wait for the marker to clear.
            return False
        current = self._read_code_stamp()
        if current is None or current == self._start_stamp:
            return False
        self.log.info("watcher source changed; restarting with the new tree")
        self.restart_requested = True
        self.stop.set()
        return True

    def _slice_locked(self, emit, current, start, end):
        start = int(start)
        end = int(end)
        if end <= start:
            return
        # The manager rejects a span over 12 h; slice a long sleep/suspend gap
        # instead of losing the whole span to the clamp.
        while end - start > MAX_SPAN_MS:
            emit(current, start, start + MAX_SPAN_MS)
            start += MAX_SPAN_MS
        if end - start >= MIN_SPAN_MS:
            emit(current, start, end)

    def _queued_locked(self, record):
        if len(self._queue) >= MAX_PENDING:
            self._queue.popleft()
            self.log.warning("usage queue full; dropped the oldest span")
        self._queue.append(record)

    def _emit_app_locked(self, current, start, end):
        record = {
            "kind": KIND,
            "key": current["key"],
            "started_at": int(start),
            "ended_at": int(end),
            "idle_ms": 0,
            "source": self.source_name,
        }
        title = current.get("title") or ""
        url = current.get("url") or ""
        if title:
            record["title"] = title
        if url:
            record["url"] = url
        self._queued_locked(record)

    def _emit_site_locked(self, current, start, end):
        self._queued_locked({
            "kind": SITE_KIND,
            "key": current["key"],
            "started_at": int(start),
            "ended_at": int(end),
            "idle_ms": 0,
            "source": SITE_SOURCE,
            "url": current.get("url") or "",
            "title": current.get("title") or "",
        })

    def _set_focus(self, key, title=""):
        if key is None:
            return
        title = (title or "").strip()
        with self._lock:
            if self._current and self._current["key"] == key:
                if title and title != self._current.get("title"):
                    self._current["title"] = title
                    self._sync_site_locked(key, title, now_ms())
                return
            stamp = now_ms()
            self._close_locked(stamp)
            if key:
                self._current = {"key": key, "started_at": stamp, "title": title}
                self.log.info("focus: %s", key)
                self._sync_site_locked(key, title, stamp)

    def _sync_site_locked(self, key, title, stamp):
        """Keep the site span in step with the focused browser page."""
        if not self.site_probe or not is_browser_app(key):
            self._close_site_locked(stamp)
            return
        url = self._probe_url_locked(key, title)
        domain = registrable_domain(url) if url else ""
        if not domain:
            self._close_site_locked(stamp)
            return
        if self._current_site and self._current_site["key"] == domain:
            # A page-to-page move on the same site is the same visit; the
            # native browser keeps its span this way too.
            self._current_site["url"] = url
            if title:
                self._current_site["title"] = title
            if self._current:
                self._current["url"] = url
            return
        self._close_site_locked(stamp)
        self._current_site = {
            "key": domain,
            "url": url,
            "title": title,
            "started_at": stamp,
        }
        if self._current:
            self._current["url"] = url

    def _probe_url_locked(self, key, title):
        cache_key = (key, title)
        now = now_ms()
        cached = self._probe_cache.get(cache_key)
        if cached and now - cached[1] < self.site_ttl_ms:
            return cached[0]
        try:
            result = self.site_probe(key, title)
        except Exception as exc:  # a broken helper is never fatal to app time
            self.log.debug("site probe failed: %s", exc)
            result = None
        url = ""
        if isinstance(result, dict):
            url = normalise_url(result.get("url") or "") or ""
        if len(self._probe_cache) > 64:
            self._probe_cache.clear()
        self._probe_cache[cache_key] = (url, now)
        return url

    def _close_site_locked(self, stamp=None):
        if not self._current_site:
            return
        stamp = stamp if stamp is not None else now_ms()
        self._slice_locked(self._emit_site_locked, self._current_site,
                           self._current_site["started_at"], stamp)
        self._current_site = None

    def _close_locked(self, stamp=None):
        if self._current:
            stamp = stamp if stamp is not None else now_ms()
            self._slice_locked(self._emit_app_locked, self._current,
                               self._current["started_at"], stamp)
            self._current = None
        self._close_site_locked(stamp)

    def poll_state(self):
        """Re-read the focused window. A failed query leaves the span open."""
        if self.source == "x11":
            key, title, ok = focused_detail_from_x11()
        elif self.source == "compositor":
            key, title, ok = focused_detail_from_compositor()
        else:
            key, title, ok = focused_detail_from_tree(get_tree())
        if ok:
            self._set_focus(key, title)

    # ---- posting ----

    def flush(self, roll=False):
        """Post queued spans; with ``roll``, also close and restart the open ones."""
        with self._lock:
            if roll:
                stamp = now_ms()
                if self._current:
                    self._slice_locked(self._emit_app_locked, self._current,
                                       self._current["started_at"], stamp)
                    self._current["started_at"] = stamp
                if self._current_site:
                    self._slice_locked(self._emit_site_locked, self._current_site,
                                       self._current_site["started_at"], stamp)
                    self._current_site["started_at"] = stamp
        while True:
            with self._lock:
                if not self._queue:
                    break
                record = self._queue.popleft()
            if self._post(record):
                continue
            with self._lock:
                self._queue.appendleft(record)
            break

    def _post(self, record):
        if self.dry_run:
            print(json.dumps(record, sort_keys=True), flush=True)
            return True
        if self.client is None:
            return True
        return self.client.post_session(record)

    # ---- Sway events ----

    def _handle_event(self, line):
        try:
            event = json.loads(line)
        except ValueError:
            return
        if not isinstance(event, dict):
            return
        change = event.get("change") or ""
        if "container" in event and change == "focus":
            container = event.get("container")
            if private_window(container):
                self._set_focus("", "")
            else:
                title = container.get("name") if isinstance(container, dict) else ""
                self._set_focus(container_app_key(container), title)
            return
        if "current" in event:
            # workspace events: focus may have moved to an empty workspace
            self.poll_state()
            return
        if change in ("exit", "reload") and "container" not in event:
            self.log.info("Sway is shutting down; closing the session")
            self.stop.set()

    def _subscribe_loop(self):
        exe = shutil.which("swaymsg")
        while not self.stop.is_set():
            proc = None
            try:
                proc = subprocess.Popen(
                    [exe, "-t", "subscribe", '["window","workspace","shutdown"]'],
                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    text=True, bufsize=1, env=_sway_env(),
                )
                for line in proc.stdout:
                    if self.stop.is_set():
                        break
                    line = line.strip()
                    if line:
                        self._handle_event(line)
            except OSError as exc:
                self.log.warning("could not subscribe to Sway: %s", exc)
            finally:
                stop_process(proc)
            if not self.stop.is_set():
                self.stop.wait(5)

    # ---- main ----

    def run(self):
        if self.source == "x11":
            return self._run_x11()
        if self.source == "compositor":
            return self._run_compositor()
        if not swaymsg_available():
            self.log.error("swaymsg was not found; app time is recorded only "
                           "inside a Sway session")
            return 1
        self.log.info("watching Sway focus (kind=%s, source=%s, flush=%ds)",
                      KIND, self.source_name, self.flush_seconds)
        if self.site_probe:
            self.log.info("outside-browser pages are recorded as kind=%s, source=%s",
                          SITE_KIND, SITE_SOURCE)
        self.poll_state()
        subscriber = threading.Thread(
            target=self._subscribe_loop, name="sway-subscribe", daemon=True)
        subscriber.start()
        last_flush = time.monotonic()
        last_poll = time.monotonic()
        try:
            while not self.stop.wait(0.5):
                stamp = time.monotonic()
                if stamp - last_flush >= self.flush_seconds:
                    self.flush(roll=True)
                    last_flush = stamp
                    if self._check_restart():
                        break
                if stamp - last_poll >= 5.0:
                    self.poll_state()
                    last_poll = stamp
        finally:
            with self._lock:
                self._close_locked()
            self.flush()
        return RESTART_EXIT if self.restart_requested else 0

    def _run_compositor(self):
        """Poll the compositor's focus list; its IPC has no focus event stream."""
        if not compositor_ipc.available():
            self.log.error("the JawnOS compositor socket is missing; app time "
                           "is recorded only inside the compositor session")
            return 1
        self.log.info("watching compositor focus (kind=%s, source=%s, flush=%ds)",
                      KIND, self.source_name, self.flush_seconds)
        if self.site_probe:
            self.log.info("outside-browser pages are recorded as kind=%s, source=%s",
                          SITE_KIND, SITE_SOURCE)
        self.poll_state()
        last_flush = time.monotonic()
        last_poll = time.monotonic()
        try:
            while not self.stop.wait(0.5):
                stamp = time.monotonic()
                if stamp - last_flush >= self.flush_seconds:
                    self.flush(roll=True)
                    last_flush = stamp
                    if self._check_restart():
                        break
                if stamp - last_poll >= COMPOSITOR_POLL_SECONDS:
                    self.poll_state()
                    last_poll = stamp
        finally:
            with self._lock:
                self._close_locked()
            self.flush()
        return RESTART_EXIT if self.restart_requested else 0

    def _run_x11(self):
        """Poll the X server's active window; X has no focus event we can hear."""
        if not x11_available():
            self.log.error("xprop or DISPLAY is missing; app time is recorded only "
                           "inside an X11 session")
            return 1
        self.log.info("watching X11 focus (kind=%s, source=%s, flush=%ds)",
                      KIND, self.source_name, self.flush_seconds)
        if self.site_probe:
            self.log.info("outside-browser pages are recorded as kind=%s, source=%s",
                          SITE_KIND, SITE_SOURCE)
        self.poll_state()
        last_flush = time.monotonic()
        last_poll = time.monotonic()
        try:
            while not self.stop.wait(0.5):
                stamp = time.monotonic()
                if stamp - last_flush >= self.flush_seconds:
                    self.flush(roll=True)
                    last_flush = stamp
                    if self._check_restart():
                        break
                if stamp - last_poll >= X11_POLL_SECONDS:
                    self.poll_state()
                    last_poll = stamp
        finally:
            with self._lock:
                self._close_locked()
            self.flush()
        return RESTART_EXIT if self.restart_requested else 0


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def _single_instance():
    """Hold a lock beside the state so two watchers cannot double-count."""
    try:
        import fcntl
    except ImportError:
        return None
    os.makedirs(core.state_dir(), exist_ok=True)
    path = os.path.join(core.state_dir(), "jawnos-usage.lock")
    handle = open(path, "w")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    handle.write(str(os.getpid()))
    handle.flush()
    return handle


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawnos-usage",
        description="Record focused apps and outside-browser pages as JawnOS "
                    "usage sessions.")
    parser.add_argument("--jawn-dir", default=None,
                        help="the jawn tree (default: the desktop setting, "
                             "or $JAWNOS_DIR)")
    parser.add_argument("--flush-seconds", type=int, default=FLUSH_SECONDS,
                        help="how often a span is persisted (default: 30)")
    parser.add_argument("--source",
                        choices=("auto", "sway", "x11", "compositor"),
                        default="auto",
                        help="focus source: JawnOS compositor IPC, Sway IPC, "
                             "X11 _NET_ACTIVE_WINDOW, or auto")
    parser.add_argument("--no-sites", action="store_true",
                        help="do not read browser address bars; record app time only")
    parser.add_argument("--site-timeout", type=float, default=3.0,
                        help="seconds allowed for one browser URL probe (default: 3)")
    parser.add_argument("--dry-run", action="store_true",
                        help="print finished spans as JSON lines; post nothing")
    parser.add_argument("--verbose", action="store_true",
                        help="log debug detail (session minting, IPC errors)")
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s jawnos-usage %(levelname)s %(message)s",
        stream=sys.stderr,
    )

    settings = core.load_settings()
    jawn_dir = os.path.expanduser(args.jawn_dir or settings["jawn_dir"])
    source = resolve_source(args.source)
    if not source:
        LOG.error("no focus source found: start this under the JawnOS "
                  "compositor, Sway, or an X11 session with xprop installed")
        return NO_SOURCE_EXIT

    lock = None
    if not args.dry_run:
        lock = _single_instance()
        if lock is None:
            LOG.info("another jawnos-usage is already watching; nothing to do")
            return LOCKED_EXIT

    client = None if args.dry_run else ManagerClient(jawn_dir)
    site_probe = None
    if not args.no_sites:
        site_probe = lambda key, title: probe_active_site(
            jawn_dir, key, title, timeout=args.site_timeout)
    watcher = FocusWatcher(client, flush_seconds=args.flush_seconds,
                           dry_run=args.dry_run, site_probe=site_probe,
                           source=source,
                           code_stamp=lambda: code_stamp(jawn_dir))

    def _stop(signum=None, frame=None):
        watcher.stop.set()

    try:
        import signal
        signal.signal(signal.SIGTERM, _stop)
        signal.signal(signal.SIGINT, _stop)
    except (ImportError, ValueError):
        pass

    try:
        code = watcher.run()
    finally:
        if lock is not None:
            try:
                lock.close()
            except OSError:
                pass
    if code == RESTART_EXIT:
        # Re-exec after the old process has flushed and released its lock, so
        # the new tree's code runs without waiting for the next login.
        script = os.path.join(DESKTOP_DIR, "jawnos-usage")
        argv = [sys.executable]
        if os.path.exists(script):
            argv.append(script)
            argv.extend(sys.argv[1:])
        else:
            argv.extend(sys.argv)
        try:
            os.execv(sys.executable, argv)
        except OSError as exc:
            LOG.error("could not restart the watcher: %s", exc)
    return code
