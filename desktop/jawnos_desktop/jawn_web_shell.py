#!/usr/bin/env python3
"""jawn-web in a standalone Wayland view -- the own engine's desktop shell adapter.

The launcher (``desktop/jawnos-desktop --engine jawn-web``) dispatches here
(``main``) after the registry accepted the engine in ``engine.py``.  The staged
``perl/web/jawn-web host`` binary is the view: it opens one Wayland toplevel,
parses the HTML file it is given and runs the page under the first-party engine
policy.  This adapter is the shell around it:

* **login session:** the Manager page is fetched through the desktop's own
  ticket session (``qt_shell.ticket_candidates``/``manager_url``, the same
  ticket the Qt and WebKit shells use) and served to the engine through a
  loopback HTTP proxy.  The proxy adds the session cookie, ``Origin``,
  ``Referer`` and ``X-Requested-With`` on the way to the Manager and rewrites
  relative ``Location`` back, so the page's XHR, fetch and WebSocket are
  authenticated without handing the session cookie to page script.
* **house bridge:** an injected shim turns ``window.webkit.messageHandlers.jawnos``
  and ``jawnos_browse`` into same-origin POSTs to the proxy's bridge endpoint.
  ``BridgeActions`` answers them with the same Python helpers the Qt and GTK
  shells use (``bridge.py``, ``native_windows.py``, ``native_apps.py``):
  ``app_pubkey``/``app_sign`` (the app login), ``browse``, ``rtc_sidecar``,
  ``media_state`` and the native window/app actions.
* **capabilities:** the page gets the declared floor through
  ``engine.caps_js("jawn-web")``; the RTC/mediaDevices shims the first-party
  engine policy installs are withdrawn where that floor is false, so the page's
  own feature detection agrees with the record and takes the
  ``docs/webengine-interface.md`` section 4 degradations (calls open the Qt
  sidecar, no Screen source).

Embedding path: a separate window process, because the engine opens a
Wayland toplevel when a Wayland session is present and an X11 window on an
X11 session (the laptop's XFCE) when the host is built with the `x11` feature.
The Qt control panel and tray (`jawn_web_panel.py`) run around the view, so
the engine gets the same panel as the Qt and GTK engines. The default engine
stays Qt WebEngine.
"""

import argparse
import base64
import http.cookiejar
import http.server
import json
import os
import re
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from . import DESKTOP_DIR, bridge, core, engine, native_windows, single_instance
from .core_paths import state_dir

DEFAULT_WIDTH = 1100
DEFAULT_HEIGHT = 820
BRIDGE_PREFIX = "/__jawn_bridge/"
WS_TUNNEL_PREFIX = "/__jawn_ws/"
# The Wayland app_id of the desktop jawn-web toplevel: the compositor lists it as
# a native window with this app, and the shell places it at the saved geometry.
DESKTOP_WINDOW_APP_ID = "jawnos-desktop"

# Request/response headers the proxy never forwards; Host and Content-Length
# are rewritten for the upstream request, Content-Length for the reply.
_HOP_BY_HOP = frozenset({
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailer", "transfer-encoding", "upgrade", "content-length",
})


# --------------------------------------------------------------------------
# the login session (the desktop ticket the other shells use)
# --------------------------------------------------------------------------

def manager_base(jawn_dir=None, ticket=None):
    """The Manager origin (``https://host:port``) the ticket belongs to."""
    from . import qt_shell
    parts = urllib.parse.urlsplit(qt_shell.manager_url(jawn_dir, ticket))
    return "%s://%s" % (parts.scheme, parts.netloc)


def manager_page_url(jawn_dir=None, ticket=None):
    return manager_base(jawn_dir, ticket) + "/manager"


def login_ticket(jawn_dir=None):
    """The best stored login ticket, or None."""
    try:
        from . import qt_shell
        candidates = qt_shell.ticket_candidates(jawn_dir)
    except Exception:
        candidates = []
    return candidates[0] if candidates else None


LOCKED_STATUS = 423


def manager_session_ok(opener, base, timeout):
    """True when the jar holds a session the Manager accepts.

    ``/manager`` answers the Gate page with HTTP 200 to a cookieless or
    lapsed request, so the check asks the way the page's own XHR does: with
    ``X-Requested-With: XMLHttpRequest`` a lapsed session gets 401 JSON and the
    real Manager page gets 200. A 423 Locked answer is the house padlock's
    locked page: the session is a live login (the Qt shell treats the same 423
    as a served page in ``errorpage.answered_by_server``).
    """
    try:
        request = urllib.request.Request(
            base + "/manager", headers={"X-Requested-With": "XMLHttpRequest"})
        with opener.open(request, timeout=timeout) as response:
            response.read(200000)
            return response.getcode() == 200
    except urllib.error.HTTPError as error:
        if error.code == LOCKED_STATUS:
            try:
                error.read(200000)
            except Exception:
                pass
            return True
        return False
    except Exception:
        return False


def login_session(jawn_dir=None, timeout=6.0):
    """Mint the Manager session cookie from the stored ticket.

    Returns ``(opener, jar, base)``: a urllib opener whose cookie jar holds the
    session, and the https Manager origin.  Each ticket candidate is tried (and
    its loopback address), exactly like ``usage.ManagerClient``; a candidate
    only wins when the Manager answers its ``/manager`` page 200 to an XHR
    request from that session (a rotated or installed ticket still sets a
    cookie, so a cookie alone is not a login).  A missing or refused ticket
    falls back to loopback for a live boot and the caller sees an empty jar.
    """
    from . import qt_shell
    try:
        candidates = list(qt_shell.ticket_candidates(jawn_dir))
    except Exception:
        candidates = []
    port = core.jawn_working_port(jawn_dir)
    urls = []
    for ticket in candidates:
        urls.append(ticket)
        try:
            parts = urllib.parse.urlsplit(ticket)
            host = parts.hostname or ""
            if host and host not in ("127.0.0.1", "localhost", "::1"):
                urls.append(urllib.parse.urlunsplit(parts._replace(
                    netloc="127.0.0.1:%d" % (parts.port or port))))
        except ValueError:
            pass
    for url in urls:
        jar = http.cookiejar.CookieJar()
        opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(jar),
            urllib.request.HTTPSHandler(
                context=ssl._create_unverified_context()),
        )
        try:
            request = urllib.request.Request(
                url, headers={"X-Requested-With": "jawnos-usage"})
            with opener.open(request, timeout=timeout) as response:
                response.read(200000)
        except Exception:
            continue
        if not len(jar):
            continue
        parts = urllib.parse.urlsplit(url)
        host = parts.hostname or "127.0.0.1"
        if host in ("localhost", "::1"):
            host = "127.0.0.1"
        scheme = parts.scheme or "https"
        base = "%s://%s:%d" % (scheme, host, port)
        if manager_session_ok(opener, base, timeout):
            return opener, jar, base
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(jar),
        urllib.request.HTTPSHandler(context=ssl._create_unverified_context()),
    )
    return opener, jar, "https://%s:%d" % ("127.0.0.1", port)


# --------------------------------------------------------------------------
# the document-start record and the house bridge shim
# --------------------------------------------------------------------------

def capability_js():
    """The marker, capability floor and bridge detection the page starts with."""
    caps = engine.declared_capabilities("jawn-web")
    try:
        from . import video_wayland
        native_video = video_wayland.available()
    except Exception:
        native_video = False
    lines = [
        bridge.DESKTOP_MARKER_JS,
        engine.caps_js("jawn-web", caps),
        degrade_js(caps),
        bridge.BROWSE_BRIDGE_JS,
        bridge.MEDIA_MONITOR_JS,
        # Advertise this engine and its native video picture host so Music (and
        # any other page) feature-detects the jawn-web way, not a plain browser.
        bridge.video_host_js(True, False, native=native_video, captions=False,
                             kind="jawn-web"),
    ]
    return "\n".join(lines)


def degrade_js(caps):
    """Withdraw engine RTC/capture shims where the declared floor is false.

    The first-party engine policy installs ``RTCPeerConnection`` and
    ``navigator.mediaDevices`` shims even though the shell declares no native
    transport; withdrawing them here makes the page's own feature detection
    agree with the record, so docs/webengine-interface.md section 4 applies
    (calls open the Qt sidecar, the Screen source is hidden).
    """
    caps = caps or {}
    lines = ["(function () {", "  try {"]
    if not caps.get("rtc"):
        lines.append("    try { globalThis.RTCPeerConnection = undefined; } catch (e) {}")
    if not caps.get("getUserMedia"):
        lines.append("    if (navigator.mediaDevices) { try { "
                     "navigator.mediaDevices.getUserMedia = undefined; } catch (e) {} }")
    if not caps.get("displayCapture"):
        lines.append("    if (navigator.mediaDevices) { try { "
                     "navigator.mediaDevices.getDisplayMedia = undefined; } catch (e) {} }")
    lines += ["  } catch (e) {}", "})();"]
    return "\n".join(lines)


def bridge_shim_js(token):
    """Turn the page's ``window.webkit.messageHandlers`` into bridge POSTs."""
    endpoint = BRIDGE_PREFIX + token
    return r"""
(function () {
  var ENDPOINT = %s;
  function post(raw) {
    try {
      var text = String(raw === undefined || raw === null ? '' : raw);
      var id = '';
      try {
        var msg = JSON.parse(text);
        if (msg && msg.id) { id = String(msg.id); }
      } catch (e) {}
      var xhr = new XMLHttpRequest();
      xhr.open('POST', ENDPOINT, true);
      xhr.setRequestHeader('Content-Type', 'application/json');
      xhr.onreadystatechange = function () {
        if (xhr.readyState !== 4) { return; }
        var reply = { ok: false, error: 'bridge' };
        try { reply = JSON.parse(String(xhr.responseText || '{}')); } catch (e) {}
        if (id && typeof window.__jawnAppResult === 'function') {
          try { window.__jawnAppResult(id, reply); } catch (e) {}
        }
      };
      xhr.send(text);
    } catch (e) {}
  }
  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  window.webkit.messageHandlers.jawnos = { postMessage: post };
  window.webkit.messageHandlers.jawnos_browse = { postMessage: post };
  window.JawnDesktop = window.JawnDesktop || {};
})();
""" % json.dumps(endpoint)


def proxy_ws_url(local_origin, absolute_url):
    """A plain-ws local URL the proxy tunnels to the absolute upstream socket."""
    token = base64.urlsafe_b64encode(
        absolute_url.encode("utf-8")).decode("ascii").rstrip("=")
    ws_origin = "ws://" + urllib.parse.urlsplit(local_origin).netloc
    return ws_origin + WS_TUNNEL_PREFIX + token


def _ws_tunnel_target_ok(target, upstream):
    """A decoded tunnel token may only name the upstream origin.

    The token is unsigned base64 of an absolute URL, and this proxy is
    reachable by any local process, so without this check a crafted
    token turns the proxy into an unauthenticated SSRF/connect-and-
    splice oracle (and the Manager cookie computed for the target
    would ride along). Legitimate tokens are the page's own absolute
    Manager socket URLs, which are same-origin with the upstream.
    Control/space characters are refused so the target cannot inject
    into the forwarded request line or headers. The port is not compared:
    Manager sockets run on their own ws port (PORT_MSG), distinct from
    the http upstream port. Exact-target allowlisting happens in the
    caller against the URLs this shell actually rewrote into the page.
    """
    try:
        tparts = urllib.parse.urlsplit(target)
        uparts = urllib.parse.urlsplit(upstream)
        tparts.port
    except ValueError:
        return False
    if tparts.scheme not in ("ws", "wss"):
        return False
    if tparts.username or tparts.password:
        return False
    if (tparts.hostname or "").lower() != (uparts.hostname or "").lower():
        return False
    for field in (tparts.path, tparts.query, tparts.netloc):
        if any(ord(char) <= 0x20 or ord(char) == 0x7F for char in field):
            return False
    return True


# Every page websocket URL variable: ws_url (the Manager socket), mail_ws_url
# (/mail/ws) and paperboy_url (/observer/ws). The swap still only rewrites a
# ws:// or wss:// value, so any other *_url global is left alone.
_WS_URL_RE = re.compile(r"(var\s+[A-Za-z_$][\w$]*_url\s*=\s*')([^']*)(')")


def rewrite_ws_url(html, local_origin, targets=None):
    """Point the page's absolute Manager WebSocket at the local proxy.

    When `targets` (a set) is given, every absolute URL rewritten into
    the page is recorded in it; the proxy later only tunnels targets in
    that set, so a crafted token cannot name an arbitrary socket.
    """
    if not local_origin:
        return html or ""
    local_netloc = urllib.parse.urlsplit(local_origin).netloc

    def swap(match):
        value = match.group(2)
        if value.startswith(("ws://", "wss://")):
            netloc = urllib.parse.urlsplit(value).netloc
            if netloc and netloc != local_netloc:
                if targets is not None:
                    targets.add(value)
                return (match.group(1)
                        + proxy_ws_url(local_origin, value)
                        + match.group(3))
        return match.group(0)

    return _WS_URL_RE.sub(swap, html or "")


def inject_head(html, script):
    """Insert a document-start script right after the page's opening tag."""
    block = "\n<script>\n" + script + "\n</script>\n"
    text = html or ""
    lowered = text.lower()
    for marker in ("<head>", "<head ", "<html>", "<html ", "<!doctype"):
        index = lowered.find(marker)
        if index == -1:
            continue
        end = lowered.find(">", index)
        if end == -1:
            continue
        return text[:end + 1] + block + text[end + 1:]
    return block + text


# --------------------------------------------------------------------------
# the house bridge actions (the same helpers the Qt and GTK shells use)
# --------------------------------------------------------------------------

def _spawn(argv, log_name="jawn-web-bridge.log"):
    """Spawn a sibling desktop process, detached (like the other shells)."""
    try:
        log = os.path.join(state_dir() or tempfile.gettempdir(), log_name)
        core.spawn_detached(list(argv), DESKTOP_DIR, log)
        return True
    except Exception:
        return False


def place_desktop_window(settings, app_id=DESKTOP_WINDOW_APP_ID, request=None,
                         timeout=3.0, sleep=time.sleep, now=time.monotonic):
    """Place the desktop jawn-web window at the saved desktop.json geometry.

    The host opens a native toplevel with ``--window-id <app_id>``; the
    compositor lists it as a native row whose ``app`` is that id. This finds the
    row once it maps and asks the compositor to move/size it to the saved
    window_x/window_y/window_width/window_height inside the usable area (or
    fullscreen/maximised when the settings say so). Returns the placement
    record without raising.
    """
    from . import compositor_ipc
    req = request if request is not None else compositor_ipc.request
    settings = settings if isinstance(settings, dict) else {}
    deadline = now() + float(timeout or 0)
    data = None
    row = None
    while True:
        reply = req("list")
        data = reply if isinstance(reply, dict) else None
        for candidate in (data or {}).get("windows") or []:
            if not isinstance(candidate, dict):
                continue
            if str(candidate.get("kind") or "") != "native":
                continue
            if str(candidate.get("app") or "") == app_id:
                row = candidate
                break
        if row is not None or now() >= deadline:
            break
        sleep(0.08)
    if row is None or row.get("id") is None:
        return {"ok": False, "error": "no desktop window row"}
    row_id = row["id"]
    if settings.get("fullscreen"):
        req("fullscreen %s" % row_id)
        return {"ok": True, "window": row_id, "fullscreen": True}
    try:
        usable = list((data or {}).get("usable") or [])
        ux = int(usable[0] or 0) if len(usable) > 0 else 0
        uy = int(usable[1] or 0) if len(usable) > 1 else 0
        uw = int(usable[2] or 0) if len(usable) > 2 else 0
        uh = int(usable[3] or 0) if len(usable) > 3 else 0
    except (TypeError, ValueError):
        ux = uy = uw = uh = 0
    try:
        wx = int(settings.get("window_x") or 0)
        wy = int(settings.get("window_y") or 0)
        ww = int(settings.get("window_width") or 0)
        wh = int(settings.get("window_height") or 0)
    except (TypeError, ValueError):
        wx = wy = ww = wh = 0
    if ww <= 0 or wh <= 0:
        return {"ok": False, "error": "no saved window geometry", "window": row_id}
    if settings.get("maximized") and uw > 0 and uh > 0:
        wx, wy, ww, wh = 0, 0, uw, uh
    if uw > 0 and ww > uw:
        ww = uw
    if uh > 0 and wh > uh:
        wh = uh
    x = ux + max(0, wx)
    y = uy + max(0, wy)
    if uw > 0 and x + ww > ux + uw:
        x = max(ux, ux + uw - ww)
    if uh > 0 and y + wh > uy + uh:
        y = max(uy, uy + uh - wh)
    reply = req("move %s %d %d %d %d" % (row_id, x, y, ww, wh))
    ok = bool(reply.get("ok")) if isinstance(reply, dict) else True
    return {"ok": ok, "window": row_id, "rect": [x, y, ww, wh]}


class BridgeActions:
    """Answers to the page's house bridge messages (``BridgeActions.handle``).

    The spawning, launcher, signing and native-window lookups are injectable so
    the pure tests need no live key, window manager or child process.
    """

    def __init__(self, manager_url="", spawn=None, launcher=None, pubkey=None,
                 sign=None, sidecar=None, native=None, apps=None,
                 inhibitor=None, video_host=None, view_size=None,
                 window_app=DESKTOP_WINDOW_APP_ID, request=None):
        self.manager_url = manager_url
        self.spawn = spawn or _spawn
        self.launcher = launcher or bridge.browse_launcher
        self.pubkey = pubkey or bridge.app_public_pem
        self.sign = sign or bridge.app_sign_b64
        self.sidecar = sidecar or bridge.sidecar_argv
        self.native = native or native_windows
        self.apps = apps
        self.inhibitor = inhibitor
        self.media = {"audio": False, "video": False}
        self.video_host_factory = video_host or self._default_video_host
        self.video_state = {}
        self.view_size = view_size
        self.window_app = window_app
        self.request = request
        self.admin = None

    def _apps_module(self):
        if self.apps is not None:
            return self.apps
        from . import native_apps
        return native_apps

    def handle(self, message):
        """Return the JSON-able reply for one bridge message."""
        if not isinstance(message, dict):
            return {"ok": False, "error": "bad message"}
        action = message.get("action")
        args = message.get("args") if isinstance(message.get("args"), dict) else {}
        try:
            if action == "app_pubkey":
                return {"ok": True, "pubkey": self.pubkey(), "kind": "ed25519"}
            if action == "app_sign":
                return {"ok": True, "signature": self.sign(str(args.get("message") or ""))}
            if action == "browse":
                return self._browse(message)
            if action == "media_state":
                self.media = {"audio": bool(message.get("audio")),
                              "video": bool(message.get("video"))}
                self._reconcile_inhibitor()
                return {"ok": True}
            if action == "rtc_sidecar":
                argv = self.sidecar(str(message.get("call") or ""))
                return {"ok": bool(argv and self.spawn(argv, "sidecar.log"))}
            if action in ("screen_list", "screen_want", "screen_cancel",
                          "gaze_overlay"):
                return {"ok": True}
            if action in ("native_apps", "native_launch", "sway_windows",
                          "sway_window_action", "sway_desk", "page_windows"):
                return self._native(action, args)
            if action == "video_native":
                return self._video_native(message)
            if action == "video_embed":
                return {"ok": False, "error": "unavailable"}
            if action == "open_manager":
                return {"ok": False, "error": "unavailable"}
            if action in ("admin_console", "admin-console", "jawn_admin_open"):
                callback = getattr(self, "admin", None)
                if callable(callback):
                    callback()
                return {"ok": True}
        except Exception:
            return {"ok": False, "error": "unavailable"}
        return {"ok": False, "error": "unknown action"}

    def _reconcile_inhibitor(self):
        """Hold the screensaver off while the page reports media playing."""
        try:
            if self.inhibitor is None:
                from . import keepawake
                self.inhibitor = keepawake.ScreensaverInhibitor()
            media = self.media or {}
            if media.get("audio") or media.get("video"):
                self.inhibitor.inhibit("media playing")
            else:
                self.inhibitor.uninhibit()
        except Exception:
            pass

    def shutdown(self):
        """Release the media inhibitor and any native picture when the view ends."""
        try:
            host = (self.video_state or {}).get("host")
            if host is not None:
                host.hide()
            self.video_state.clear()
        except Exception:
            pass
        try:
            if self.inhibitor is not None:
                self.inhibitor.uninhibit()
        except Exception:
            pass

    # ------------------------------------------------------------------
    # video engine native picture (Music's video_native bridge contract)
    # ------------------------------------------------------------------

    def _default_video_host(self):
        from . import video_wayland
        return video_wayland.WaylandVideoHost(request=self.request)

    def _video_rect(self, message):
        """The page's picture rect (viewport CSS px) in compositor layout px."""
        from . import video_wayland
        rect = message.get("rect")
        dpr = message.get("dpr") or 1.0
        view = self.view_size() if callable(self.view_size) else self.view_size
        view = view or (0, 0)
        row = None
        if self.window_app:
            row = video_wayland.window_row(self.window_app, self.request)
        if row is None:
            return None
        return video_wayland.page_to_screen_rect(rect, dpr, view, row)

    def _video_native(self, message):
        from . import video_native
        state = self.video_state if isinstance(self.video_state, dict) else {}
        request, refusal = video_native.authorize_native_request(message, state)
        if refusal is not None:
            return refusal
        op = request["op"]
        host = state.get("host")
        if op == "hide":
            if host is not None:
                host.hide()
            video_native.unpin_native_state(state)
            return {"ok": True}
        if op in ("pause", "resume"):
            if host is None or not host.set_paused(op == "pause"):
                return {"ok": False, "error": "not showing"}
            return {"ok": True}
        if op == "caption":
            return {"ok": False, "error": "unavailable"}
        if op == "behind":
            if host is None:
                return {"ok": False, "error": "not showing"}
            if not host.set_behind(bool(message.get("behind"))):
                return {"ok": False,
                        "error": "behind is not supported on the Wayland compositor"}
            return {"ok": True}
        if op == "rect":
            if host is None:
                return {"ok": False, "error": "not showing"}
            rect = self._video_rect(message)
            if rect is None:
                return {"ok": False, "error": "bad rect"}
            host.move(rect)
            return {"ok": True}
        if op == "show":
            if bool(message.get("behind")):
                return {"ok": False,
                        "error": "behind is not supported on the Wayland compositor"}
            rect = self._video_rect(message)
            if rect is None:
                return {"ok": False, "error": "bad rect"}
            if host is None:
                host = self.video_host_factory()
                state["host"] = host
            if request.get("rebuild"):
                host.hide()
            video_native.unpin_native_state(state)
            try:
                result = host.show(request["port"], rect, False,
                                   start_test=bool(request.get("test")))
            except Exception as error:  # noqa: BLE001 - the bridge answers one line
                return {"ok": False, "error": str(error)}
            if result.get("ok"):
                if request.get("test"):
                    state["native_test"] = True
                elif request.get("record"):
                    video_native.pin_native_state(state, request["record"])
            return result
        return {"ok": False, "error": "bad op"}

    def _browse(self, message):
        url = str(message.get("url") or "")
        parsed = urllib.parse.urlsplit(url)
        if parsed.scheme not in ("http", "https") or not parsed.netloc:
            return {"ok": False, "error": "bad url"}
        launcher = self.launcher()
        if not launcher:
            return {"ok": False, "error": "unavailable"}
        argv = list(launcher) + [
            "--manager", self.manager_url,
            "--url", url,
            "--mode", "measure" if message.get("mode") == "measure" else "browse",
            "--app", str(message.get("app") or "")[:200],
            "--uuid", str(message.get("uuid") or "")[:200],
        ]
        return {"ok": bool(self.spawn(argv, "browse.log"))}

    def _native(self, action, args):
        if action == "native_apps":
            return {"ok": True, "apps": self._apps_module().catalog(None)}
        if action == "native_launch":
            return self._apps_module().launch(str(args.get("id") or ""))
        if action == "sway_windows":
            return {"ok": True, "windows": self.native.windows()}
        if action == "sway_desk":
            return self.native.switch_desk(args.get("id"))
        if action == "page_windows":
            return self.native.report_page_windows(
                args.get("windows"), args.get("active_desk"))
        return self.native.action(args.get("id"), args.get("action"))


# --------------------------------------------------------------------------
# the loopback proxy (authenticated Manager + the bridge endpoint)
# --------------------------------------------------------------------------

def upstream_headers(client_headers, upstream_origin, body_length=None):
    """Rewrite the browser's request headers for the authenticated Manager."""
    parts = urllib.parse.urlsplit(upstream_origin)
    out = {}
    for key, value in (client_headers.items() if client_headers else []):
        low = key.lower()
        if low in _HOP_BY_HOP or low in (
                "cookie", "origin", "referer", "accept-encoding"):
            continue
        out[key] = value
    out["Host"] = parts.netloc
    out["Origin"] = upstream_origin
    out["Referer"] = upstream_origin + "/manager"
    out["X-Requested-With"] = "XMLHttpRequest"
    out["Accept-Encoding"] = "identity"
    if body_length is not None:
        out["Content-Length"] = str(body_length)
    return out


def rewrite_location(value, upstream_origin, local_origin):
    """Point an upstream redirect at the local proxy origin."""
    if value and value.startswith(upstream_origin):
        return local_origin + value[len(upstream_origin):]
    return value


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Keep an upstream 3xx reply so the proxy can rewrite its Location."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class _ProxyHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        return

    @property
    def shell(self):
        return self.server.shell

    def do_GET(self):
        if (self.headers.get("Upgrade") or "").lower() == "websocket":
            return self._websocket()
        return self._forward("GET")

    def do_HEAD(self):
        return self._forward("HEAD")

    def do_POST(self):
        if self._bridge_path():
            return self._bridge()
        return self._forward("POST")

    def do_PUT(self):
        return self._forward("PUT")

    def do_PATCH(self):
        return self._forward("PATCH")

    def do_DELETE(self):
        return self._forward("DELETE")

    def _bridge_path(self):
        path = urllib.parse.urlsplit(self.path).path
        return path == BRIDGE_PREFIX + self.shell.token

    def _bridge(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        raw = self.rfile.read(min(max(length, 0), 1 << 20)) if length else b""
        try:
            message = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            message = None
        reply = self.shell.actions.handle(message)
        body = json.dumps(reply).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _forward(self, method):
        shell = self.shell
        parsed = urllib.parse.urlsplit(self.path)
        target = shell.upstream + parsed.path + (
            ("?" + parsed.query) if parsed.query else "")
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        body = self.rfile.read(length) if length else None
        headers = upstream_headers(self.headers, shell.upstream,
                                   len(body) if body is not None else None)
        refreshed = False
        while True:
            request = urllib.request.Request(target, data=body, headers=headers,
                                             method=method)
            opener = shell.no_redirect_opener()
            if opener is None:
                self._fail(502, b"jawn-web proxy: no Manager session\n")
                return
            try:
                with opener.open(request, timeout=30) as response:
                    payload = response.read(64 * 1024 * 1024)
                    status = int(getattr(response, "status", 200) or 200)
                    resp_headers = list(response.headers.items())
            except urllib.error.HTTPError as error:
                payload = error.read(64 * 1024 * 1024)
                status = int(error.code or 500)
                resp_headers = list(error.headers.items()) if error.headers else []
            except Exception as exc:  # noqa: BLE001
                self._fail(502, ("jawn-web proxy: %s\n" % exc).encode("utf-8"))
                return
            # A long-lived view can outlive its session cookie; re-mint the
            # session from the stored ticket once and retry the request
            # (job 00000966).
            if status == 401 and not refreshed and shell.refresh_session():
                refreshed = True
                target = shell.upstream + parsed.path + (
                    ("?" + parsed.query) if parsed.query else "")
                continue
            break
        self.send_response(status)
        for key, value in resp_headers:
            low = key.lower()
            if low in _HOP_BY_HOP or low in (
                    "set-cookie", "set-cookie2", "content-encoding"):
                continue
            if low == "location":
                value = rewrite_location(value, shell.upstream,
                                         shell.local_origin)
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if method != "HEAD" and payload:
            self.wfile.write(payload)

    def _fail(self, status, body):
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _websocket(self):
        shell = self.shell
        parsed = urllib.parse.urlsplit(self.path)
        target = ""
        if parsed.path.startswith(WS_TUNNEL_PREFIX):
            token = parsed.path[len(WS_TUNNEL_PREFIX):]
            try:
                padded = token + "=" * (-len(token) % 4)
                target = base64.urlsafe_b64decode(
                    padded.encode("ascii")).decode("utf-8")
            except Exception:
                target = ""
        if parsed.path.startswith(WS_TUNNEL_PREFIX) and (
                target not in getattr(shell, "_ws_tunnel_targets", ())
                or not _ws_tunnel_target_ok(target, shell.upstream)):
            self._fail(400, b"jawn-web proxy websocket: bad tunnel target\n")
            return
        if target:
            tparts = urllib.parse.urlsplit(target)
            secure = tparts.scheme == "wss"
            host = tparts.hostname or "127.0.0.1"
            port = tparts.port or (443 if secure else 80)
            path = tparts.path or "/"
            netloc = tparts.netloc
            origin = "%s://%s" % ("https" if secure else "http", netloc)
            query = "&".join(part for part in (tparts.query, parsed.query) if part)
            cookie = shell.cookie_header(origin + path)
        else:
            parts = urllib.parse.urlsplit(shell.upstream)
            secure = parts.scheme == "https"
            host = parts.hostname or "127.0.0.1"
            port = parts.port or (443 if secure else 80)
            path = parsed.path or "/"
            query = parsed.query
            netloc = parts.netloc
            origin = shell.upstream
            cookie = shell.cookie_header(shell.upstream)
        if any(ord(char) <= 0x20 or ord(char) == 0x7F
               for char in (path + "?" + query + netloc)):
            self._fail(400, b"jawn-web proxy websocket: bad request target\n")
            return
        lines = [
            "GET %s%s HTTP/1.1" % (path, ("?" + query) if query else ""),
            "Host: %s" % netloc,
            "Upgrade: websocket",
            "Connection: Upgrade",
        ]
        for key in ("Sec-WebSocket-Key", "Sec-WebSocket-Version",
                    "Sec-WebSocket-Protocol", "Sec-WebSocket-Extensions"):
            value = self.headers.get(key)
            if value and "\r" not in value and "\n" not in value:
                lines.append("%s: %s" % (key, value))
        if cookie:
            lines.append("Cookie: %s" % cookie)
        lines.append("Origin: %s" % origin)
        lines.append("Referer: %s/manager" % origin)
        lines += ["", ""]
        try:
            raw = socket.create_connection((host, port), timeout=15)
            if secure:
                raw = ssl._create_unverified_context().wrap_socket(
                    raw, server_hostname=host)
        except Exception as exc:  # noqa: BLE001
            body = ("jawn-web proxy websocket: %s\n" % exc).encode("utf-8")
            self.send_response(502)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        try:
            raw.sendall("\r\n".join(lines).encode("utf-8"))
            head = b""
            while b"\r\n\r\n" not in head and len(head) < 65536:
                chunk = raw.recv(4096)
                if not chunk:
                    break
                head += chunk
        except Exception:
            raw.close()
            return
        if not head.lower().startswith(b"http/1.1 101"):
            self.wfile.write(head)
            raw.close()
            return
        self.wfile.write(head)
        self.wfile.flush()
        try:
            self._splice(self.connection, raw)
        finally:
            try:
                raw.close()
            except Exception:
                pass
            self.close_connection = True

    @staticmethod
    def _splice(a, b):
        def pump(src, dst):
            try:
                while True:
                    data = src.recv(65536)
                    if not data:
                        break
                    dst.sendall(data)
            except Exception:
                pass
            try:
                dst.shutdown(socket.SHUT_WR)
            except Exception:
                pass
        threads = [threading.Thread(target=pump, args=(a, b), daemon=True),
                   threading.Thread(target=pump, args=(b, a), daemon=True)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()


class _ProxyServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, shell):
        self.shell = shell
        super().__init__(("127.0.0.1", 0), _ProxyHandler)


def url_is_manager(url, manager_origin):
    """Whether `url` is the Manager page's own first-party origin.

    First-party only when the scheme and host:port match the Manager origin
    (`manager_base`), its loopback proxy or the stored manager URL; an
    external, malformed or origin-less URL is untrusted.
    """
    try:
        u = urllib.parse.urlsplit((url or "").strip())
        m = urllib.parse.urlsplit((manager_origin or "").strip())
    except ValueError:
        return False
    if not (u.scheme and u.netloc and m.scheme and m.netloc):
        return False
    return (u.scheme.lower() == m.scheme.lower()
            and u.netloc.lower() == m.netloc.lower())


def untrusted_host_argv(host, url, runtime, title="JawnOS",
                        width=DEFAULT_WIDTH, height=DEFAULT_HEIGHT, app_id=""):
    """The staged host argv for an untrusted page (A6).

    The page runs in the sandboxed content process: never `--first-party` and
    never `--route-bridge`. With `app_id` the view is bound to its compositor
    row (`--content-view --app-id`) so a hidden row freezes its pump.
    """
    argv = [
        host, "host",
        "--url", url,
        "--runtime", runtime,
        "--title", title,
        "--width", str(int(width)),
        "--height", str(int(height)),
    ]
    if app_id:
        argv += ["--content-view", "--app-id", app_id]
    return argv


def fetch_untrusted_page(url, limit=4 * 1024 * 1024, timeout=15):
    """Fetch an untrusted page's HTML with plain urllib: no Manager session,
    ticket or cookie jar is involved."""
    request = urllib.request.Request(url, headers={"User-Agent": "JawnOS-jawn-web"})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return response.read(limit).decode("utf-8", "replace")


def run_untrusted_view(host, runtime, url, html=None, title="JawnOS",
                       width=DEFAULT_WIDTH, height=DEFAULT_HEIGHT, timeout=None,
                       app_id="", jawn_dir="", fetch=None):
    """Run an untrusted URL in the isolated sandboxed jawn-web host.

    No Manager proxy or login session is started. The page HTML is fetched with
    plain urllib (when not supplied) and handed to the host, which parses and
    runs it under the untrusted policy in a content process. Returns the host
    process exit status.
    """
    if html is None:
        html = (fetch or fetch_untrusted_page)(url)
    directory = state_dir() or tempfile.gettempdir()
    try:
        os.makedirs(directory, exist_ok=True)
    except OSError:
        directory = tempfile.gettempdir()
    handle, path = tempfile.mkstemp(prefix="jawn-web-untrusted-", suffix=".html",
                                    dir=directory)
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as fh:
            fh.write(html)
    except Exception:
        try:
            os.unlink(path)
        except OSError:
            pass
        raise
    env = dict(os.environ)
    if jawn_dir:
        env.setdefault("JAWNOS_ROOT", jawn_dir)
    argv = untrusted_host_argv(host, url, runtime, title=title, width=width,
                               height=height, app_id=app_id) + [path]
    proc = subprocess.Popen(argv, env=env)
    try:
        return proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            return proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            return proc.wait()
    except KeyboardInterrupt:
        proc.terminate()
        try:
            return proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            return proc.wait()
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


class Shell:
    """One jawn-web view: the authenticated proxy plus the staged host process."""

    def __init__(self, host, runtime, manager_url, opener=None, jar=None,
                 upstream="", width=DEFAULT_WIDTH, height=DEFAULT_HEIGHT,
                 title="JawnOS", jawn_dir="", actions=None, token=None):
        self.host = host
        self.runtime = runtime
        self.manager_url = manager_url
        parts = urllib.parse.urlsplit(manager_url or "")
        origin = ("%s://%s" % (parts.scheme, parts.netloc)
                  if parts.scheme and parts.netloc else "")
        self.upstream = (upstream or origin).rstrip("/")
        self.opener = opener
        self.jar = jar
        self.width = int(width)
        self.height = int(height)
        self.title = title
        self.jawn_dir = jawn_dir
        self.token = token or secrets.token_urlsafe(18)
        self.actions = actions or BridgeActions(
            manager_url=manager_url,
            view_size=lambda: (self.width, self.height),
            window_app=DESKTOP_WINDOW_APP_ID)
        try:
            self.actions.window_app = getattr(self.actions, "window_app", "") or DESKTOP_WINDOW_APP_ID
            self.actions.view_size = (getattr(self.actions, "view_size", None)
                                      or (lambda: (self.width, self.height)))
        except Exception:
            pass
        self.settings = None
        self.place_window = True
        self._ws_tunnel_targets = set()
        self.local_origin = ""
        self._server = None
        self._thread = None
        self._no_redirect = None
        self._session_lock = threading.Lock()

    def no_redirect_opener(self):
        """The session opener with redirects disabled (for proxy replies)."""
        if self._no_redirect is None and self.opener is not None:
            handlers = [h for h in getattr(self.opener, "handlers", [])
                        if not isinstance(h, urllib.request.HTTPRedirectHandler)]
            handlers.append(_NoRedirect())
            self._no_redirect = urllib.request.build_opener(*handlers)
        return self._no_redirect

    def refresh_session(self):
        """Re-mint the Manager session from the stored ticket after a 401.

        A long-lived jawn-web view can outlive its session cookie while the
        stored login ticket is still valid (job 00000966). login_session()
        mints a fresh cookie jar and only returns a live session (its /manager
        XHR check passed); an unchanged or expired ticket leaves the current
        opener in place. Returns True when the session was replaced.
        """
        with self._session_lock:
            try:
                opener, jar, base = login_session(self.jawn_dir)
            except Exception:
                return False
            if not opener or not len(jar):
                return False
            try:
                if not manager_session_ok(opener, base.rstrip("/"), 6.0):
                    return False
            except Exception:
                return False
            self.opener = opener
            self.jar = jar
            if base:
                self.upstream = base.rstrip("/")
            self._no_redirect = None
            return True

    def start_proxy(self):
        self._server = _ProxyServer(self)
        self.local_origin = "http://127.0.0.1:%d" % self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever,
                                        name="jawn-web-proxy", daemon=True)
        self._thread.start()
        return self.local_origin

    def stop_proxy(self):
        if self._server is not None:
            try:
                self._server.shutdown()
            except Exception:
                pass
            try:
                self._server.server_close()
            except Exception:
                pass
            self._server = None

    def cookie_header(self, url):
        if not self.jar:
            return ""
        try:
            request = urllib.request.Request(url)
            self.jar.add_cookie_header(request)
            return request.get_header("Cookie") or ""
        except Exception:
            return ""

    def fetch_page(self, limit=8 * 1024 * 1024):
        """Fetch the authenticated Manager page (the login session).

        A 423 Locked answer is the house padlock's locked page: its body is the
        real page (the locked screen with the ways in) and the view runs it
        behind the lock surface instead of exiting before the view opens. The
        XHR header makes the padlock gate answer JSON, so a 423 JSON body is
        re-read without the header to get the page itself.
        """
        if self.opener is None:
            raise RuntimeError("no Manager session")
        url = self.manager_url or (self.upstream + "/manager")
        request = urllib.request.Request(
            url, headers={"X-Requested-With": "XMLHttpRequest"})
        try:
            with self.opener.open(request, timeout=15) as response:
                return response.read(limit).decode("utf-8", "replace")
        except urllib.error.HTTPError as error:
            if error.code != LOCKED_STATUS:
                raise
            body = error.read(limit).decode("utf-8", "replace")
            if body.lstrip().startswith("{"):
                plain = urllib.request.Request(url)
                try:
                    with self.opener.open(plain, timeout=15) as response:
                        return response.read(limit).decode("utf-8", "replace")
                except urllib.error.HTTPError as locked:
                    if locked.code != LOCKED_STATUS:
                        raise
                    return locked.read(limit).decode("utf-8", "replace")
            return body

    def injected_page(self, html=None):
        if html is None:
            html = self.fetch_page()
        if self.local_origin:
            html = rewrite_ws_url(html, self.local_origin,
                                  self._ws_tunnel_targets)
        script = capability_js() + "\n" + bridge_shim_js(self.token)
        return inject_head(html, script)

    def view_path(self, directory=None):
        directory = directory or state_dir() or tempfile.gettempdir()
        try:
            os.makedirs(directory, exist_ok=True)
        except OSError:
            directory = tempfile.gettempdir()
        handle, path = tempfile.mkstemp(prefix="jawn-web-view-", suffix=".html",
                                        dir=directory)
        os.close(handle)
        return path

    def host_argv(self, page_url=None):
        url = page_url or (self.local_origin + "/manager")
        return [
            self.host, "host",
            "--url", url,
            "--runtime", self.runtime,
            "--first-party",
            "--route-bridge",
            "--window-id", DESKTOP_WINDOW_APP_ID,
            "--title", self.title,
            "--width", str(self.width),
            "--height", str(self.height),
        ]

    def run(self, html=None, timeout=None):
        """Start the proxy, write the injected page, run the host, stop.

        With no timeout (the long-lived view), an abnormal host exit
        respawns the view instead of returning to a dead session shell
        (job 00000625); clean exits and KeyboardInterrupt return as
        before, and five abnormal exits within a minute stop the loop
        instead of crash-spinning against a broken host build.
        """
        self.start_proxy()
        path = self.view_path()
        try:
            crashes = []
            while True:
                try:
                    with open(path, "w", encoding="utf-8") as handle:
                        handle.write(self.injected_page(html))
                except Exception:
                    if crashes:
                        pass  # keep the last good page on a respawn
                    else:
                        raise
                env = dict(os.environ)
                if self.jawn_dir:
                    env.setdefault("JAWNOS_ROOT", self.jawn_dir)
                proc = subprocess.Popen(self.host_argv() + [path], env=env)
                if getattr(self, "place_window", True):
                    try:
                        from . import compositor_ipc
                        if compositor_ipc.available():
                            settings = (self.settings if isinstance(self.settings, dict)
                                        else core.load_settings())
                            threading.Thread(
                                target=place_desktop_window, args=(settings,),
                                name="jawn-web-window-place", daemon=True).start()
                    except Exception:
                        pass
                try:
                    rc = proc.wait(timeout=timeout)
                except subprocess.TimeoutExpired:
                    proc.terminate()
                    try:
                        rc = proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        rc = proc.wait()
                except KeyboardInterrupt:
                    proc.terminate()
                    try:
                        rc = proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        rc = proc.wait()
                    return rc
                if timeout is not None or rc == 0:
                    return rc
                now = time.monotonic()
                crashes = [t for t in crashes if now - t < 60]
                crashes.append(now)
                if len(crashes) >= 5:
                    return rc
        finally:
            try:
                os.unlink(path)
            except OSError:
                pass
            try:
                self.actions.shutdown()
            except Exception:
                pass
            self.stop_proxy()


# --------------------------------------------------------------------------
# launcher entry
# --------------------------------------------------------------------------

def probe_facts(host=None, requested="auto"):
    """The availability, JS backend and capability facts for --probe.

    The capability floor comes from the staged host's own report (engine.py
    jawn_web_feature_report), so a partial build (no jawnjs, no console or
    threads feature) is visible here with its named reason instead of a
    hardcoded floor.
    """
    record = engine.probe_jawn_web(host=host)
    status = engine.js_runtime_status(
        record.get("jsBackends") or ["none"], requested)
    caps = engine.declared_capabilities("jawn-web", record)
    return {
        "engine": "jawn-web",
        "host": record.get("path") or "",
        "available": bool(record.get("available")),
        "jsBackends": record.get("jsBackends") or ["none"],
        "runtime": status,
        "features": record.get("features") or [],
        "capabilities": caps,
        "degradation": engine.degradation_report(caps),
        "wayland": bool(os.environ.get("WAYLAND_DISPLAY")),
    }


def failure(text):
    sys.stderr.write("jawnos-desktop (jawn-web): %s\n" % text)


# --------------------------------------------------------------------------
# A11.2 live host measurement
# --------------------------------------------------------------------------

# Roadmap targets for an idle live view (docs/compositor-backed-engine.md §1).
ROADMAP_TARGETS = {"idle_cpu_pct": 3.0, "pss_mb": 800.0}


def _read_proc_stat_ticks(proc_root, pid):
    """The process's user+system CPU ticks from `<proc_root>/<pid>/stat`."""
    with open(os.path.join(proc_root, str(pid), "stat"), "r", encoding="utf-8") as handle:
        data = handle.read()
    tail = data.rsplit(")", 1)[1].split()
    return int(tail[11]) + int(tail[12])


def _read_proc_status(proc_root, pid):
    """(rss_kb, context-switch wakeups) from `<proc_root>/<pid>/status`."""
    rss_kb = 0
    wakeups = 0
    path = os.path.join(proc_root, str(pid), "status")
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if line.startswith("VmRSS:"):
                rss_kb = int(line.split()[1])
            elif line.startswith(("voluntary_ctxt_switches:", "nonvoluntary_ctxt_switches:")):
                wakeups += int(line.split()[1])
    return rss_kb, wakeups


def _read_proc_pss_kb(proc_root, pid):
    """PSS in kB from `<proc_root>/<pid>/smaps_rollup` (0 when unavailable)."""
    path = os.path.join(proc_root, str(pid), "smaps_rollup")
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.startswith("Pss:"):
                    return int(line.split()[1])
    except OSError:
        pass
    return 0


def sample_host(pid, seconds=4.0, proc_root="/proc", clock_ticks=100,
                sleep_fn=time.sleep, now_fn=time.monotonic):
    """Sample a live jawn-web host process's idle cost (A11.2).

    Reads CPU ticks, RSS/PSS and context-switch wakeups from `<proc_root>/<pid>`
    over `seconds` and returns a JSON-safe dict with CPU % of one core,
    PSS/RSS in MB, wakeups/s and whether the roadmap targets (<3% idle CPU,
    <800 MB PSS) hold.
    """
    pid = int(pid)
    try:
        started = now_fn()
        ticks_before = _read_proc_stat_ticks(proc_root, pid)
        rss_before, wake_before = _read_proc_status(proc_root, pid)
        pss_before = _read_proc_pss_kb(proc_root, pid)
        sleep_fn(seconds)
        ticks_after = _read_proc_stat_ticks(proc_root, pid)
        rss_after, wake_after = _read_proc_status(proc_root, pid)
        pss_after = _read_proc_pss_kb(proc_root, pid)
    except (OSError, ValueError, IndexError) as exc:
        return {"ok": False, "pid": pid, "error": str(exc)}
    elapsed = max(now_fn() - started, 0.001)
    cpu_pct = (ticks_after - ticks_before) / float(clock_ticks) / elapsed * 100.0
    wakeups_per_s = (wake_after - wake_before) / elapsed
    pss_kb = pss_after or pss_before
    sample = {
        "ok": True,
        "pid": pid,
        "seconds": round(elapsed, 2),
        "cpu_pct": round(cpu_pct, 2),
        "rss_mb": round((rss_before + rss_after) / 2.0 / 1024.0, 1),
        "pss_mb": round(pss_kb / 1024.0, 1),
        "wakeups_per_s": round(wakeups_per_s, 1),
        "targets": dict(ROADMAP_TARGETS),
    }
    sample["meets_targets"] = {
        "idle_cpu": sample["cpu_pct"] < ROADMAP_TARGETS["idle_cpu_pct"],
        "pss": sample["pss_mb"] < ROADMAP_TARGETS["pss_mb"],
    }
    return sample


# --------------------------------------------------------------------------
# progress capture (--capture): the real Manager page through jawn-web render
# --------------------------------------------------------------------------

# The Manager layouts --mode can pick (public/js/manager/manager/08_handbook.js,
# graphicalize()).
CAPTURE_MODES = ("desk", "leaderboard", "clockface", "calendar", "narrator",
                 "timeline", "continent")

CAPTURE_DEFAULT_WIDTH = 1280
CAPTURE_DEFAULT_HEIGHT = 800
DEFAULT_CAPTURE_SETTLE_MS = 2500
# A canvas layout loads its printers lazily (/js/manager/displaypaint then
# layout.js) and then asks appointment_viewer; that first draw takes seconds in
# jawnjs, so --mode gives it a longer settle unless --settle-ms says otherwise.
CAPTURE_LAYOUT_SETTLE_MS = 12000
# The app windows a --capture can open (each mounts from its prefetched
# /manager/<app>?window_maker=yes window HTML).
CAPTURE_APPS = ("music", "gallery", "folders")
CAPTURE_APP_SETTLE_MS = 8000
CAPTURE_APP_MOUNT_DELAY_MS = 1500


def capture_mode_script(mode):
    """The settle script that switches the Manager to one layout mode.

    ``graphicalize`` is the page's own layout switch: it hides the other
    layouts' canvases and calls the matching printer (``deskShow`` for the
    desk).  The script saves the layout and retries until the first real
    response payload has been drawn.  No mode returns an empty string.
    """
    if not mode:
        return ""
    if mode not in CAPTURE_MODES:
        raise ValueError("unknown Manager layout mode: %s" % mode)
    printer = {
        "leaderboard": "leaderboardPrinter",
        "clockface": "clockfacePrinter",
        "timeline": "timelinePrinter",
        "calendar": "calendarPrinter",
        "continent": "continentPrinter",
        "narrator": "narratorPrinter",
    }.get(mode)
    ready = ("typeof graphicalize === 'function'"
             " && typeof headerPrinter === 'function'")
    if printer:
        ready += " && typeof %s === 'function'" % printer
    return (
        "<script>\n(function(){\n"
        "  var mode = %s;\n"
        "  try { if (!window.jawnos_app_scripts && typeof jawnos_app_scripts !== 'undefined') { window.jawnos_app_scripts = jawnos_app_scripts; } } catch (e) {}\n"
        "  try { if (!window.jawnos_app_entry && typeof jawnos_app_entry !== 'undefined') { window.jawnos_app_entry = jawnos_app_entry; } } catch (e) {}\n"
        "  try { if (!window.jawnos_chunk_apps && typeof jawnos_chunk_apps !== 'undefined') { window.jawnos_chunk_apps = jawnos_chunk_apps; } } catch (e) {}\n"
        "  try { if (!window.jawnos_page_parts && typeof jawnos_page_parts !== 'undefined') { window.jawnos_page_parts = jawnos_page_parts; } } catch (e) {}\n"
        "  try { if (!window.jawnos_toggle_apps && typeof jawnos_toggle_apps !== 'undefined') { window.jawnos_toggle_apps = jawnos_toggle_apps; } } catch (e) {}\n"
        "  function arcToShim(ctx) {\n"
        "    if (!ctx || typeof ctx.arcTo === 'function') { return ctx; }\n"
        "    function cap(name, fx, fy) {\n"
        "      if (typeof ctx[name] !== 'function') { return; }\n"
        "      var orig = ctx[name];\n"
        "      ctx[name] = function () {\n"
        "        try { var a = arguments; ctx._capX = fx(a); ctx._capY = fy(a); } catch (e) {}\n"
        "        return orig.apply(this, arguments);\n"
        "      };\n"
        "    }\n"
        "    cap('moveTo', function(a){ return Number(a[0]); }, function(a){ return Number(a[1]); });\n"
        "    cap('lineTo', function(a){ return Number(a[0]); }, function(a){ return Number(a[1]); });\n"
        "    cap('quadraticCurveTo', function(a){ return Number(a[2]); }, function(a){ return Number(a[3]); });\n"
        "    cap('bezierCurveTo', function(a){ return Number(a[4]); }, function(a){ return Number(a[5]); });\n"
        "    cap('closePath', function(){ return undefined; }, function(){ return undefined; });\n"
        "    ctx.arcTo = function (x1, y1, x2, y2, r) {\n"
        "      x1 = Number(x1); y1 = Number(y1); x2 = Number(x2); y2 = Number(y2); r = Number(r) || 0;\n"
        "      var x0 = (typeof ctx._capX === 'number') ? ctx._capX : x1;\n"
        "      var y0 = (typeof ctx._capY === 'number') ? ctx._capY : y1;\n"
        "      var v1x = x0 - x1, v1y = y0 - y1, v2x = x2 - x1, v2y = y2 - y1;\n"
        "      var l1 = Math.sqrt(v1x * v1x + v1y * v1y), l2 = Math.sqrt(v2x * v2x + v2y * v2y);\n"
        "      if (!l1 || !l2 || r < 0) {\n"
        "        if (l1) { ctx.lineTo(x1, y1); }\n"
        "        ctx.lineTo(x2, y2); ctx._capX = x2; ctx._capY = y2; return;\n"
        "      }\n"
        "      var u1x = v1x / l1, u1y = v1y / l1, u2x = v2x / l2, u2y = v2y / l2;\n"
        "      var cosA = u1x * u2x + u1y * u2y;\n"
        "      if (cosA <= -0.999) {\n"
        "        ctx.lineTo(x1, y1); ctx.lineTo(x2, y2); ctx._capX = x2; ctx._capY = y2; return;\n"
        "      }\n"
        "      var sinHalf = Math.sqrt(Math.max(0, (1 - cosA) / 2));\n"
        "      var cosHalf = Math.sqrt(Math.max(0, (1 + cosA) / 2));\n"
        "      var d = (sinHalf > 0.0001) ? Math.min(r * cosHalf / sinHalf, l1, l2) : 0;\n"
        "      var t1x = x1 + u1x * d, t1y = y1 + u1y * d;\n"
        "      var t2x = x1 + u2x * d, t2y = y1 + u2y * d;\n"
        "      ctx.lineTo(t1x, t1y);\n"
        "      if (typeof ctx.quadraticCurveTo === 'function') { ctx.quadraticCurveTo(x1, y1, t2x, t2y); }\n"
        "      else { ctx.lineTo(x1, y1); ctx.lineTo(t2x, t2y); }\n"
        "      ctx._capX = t2x; ctx._capY = t2y;\n"
        "    };\n"
        "    return ctx;\n"
        "  }\n"
        "  try {\n"
        "    var jc = globalThis.jawnosCanvas;\n"
        "    if (jc && typeof jc.create === 'function' && !jc.create.__arcToShim) {\n"
        "      var origCreate = jc.create;\n"
        "      var wrappedCreate = function () {\n"
        "        var backing = origCreate.apply(this, arguments);\n"
        "        try {\n"
        "          if (backing && typeof backing.getContext === 'function' && !backing.getContext.__arcToShim) {\n"
        "            var origGet = backing.getContext;\n"
        "            var wrappedGet = function (type) { return arcToShim(origGet.apply(this, arguments)); };\n"
        "            wrappedGet.__arcToShim = true;\n"
        "            backing.getContext = wrappedGet;\n"
        "          }\n"
        "        } catch (e) {}\n"
        "        return backing;\n"
        "      };\n"
        "      wrappedCreate.__arcToShim = true;\n"
        "      jc.create = wrappedCreate;\n"
        "    }\n"
        "  } catch (e) {}\n"
        "  try {\n"
        "    var cids = ['background','leaderboard','clockface','timeline','calendar','continent','narrator','desk'];\n"
        "    for (var ci = 0; ci < cids.length; ci++) {\n"
        "      var cel = document.getElementById(cids[ci]);\n"
        "      if (!cel) { continue; }\n"
        "      if (cel._ctx) { arcToShim(cel._ctx); }\n"
        "      if (typeof cel.getContext === 'function' && !cel.getContext.__arcToShim) {\n"
        "        var origElGet = cel.getContext;\n"
        "        var wrappedElGet = function (type) { return arcToShim(origElGet.apply(this, arguments)); };\n"
        "        wrappedElGet.__arcToShim = true;\n"
        "        cel.getContext = wrappedElGet;\n"
        "      }\n"
        "    }\n"
        "  } catch (e) {}\n"
        "  function saved() {\n"
        "    try { localStorage.setItem('layout', mode); } catch (e) {}\n"
        "  }\n"
        "  saved();\n"
        "  var asked = 0;\n"
        "  function apply() {\n"
        "    try {\n"
        "      saved();\n"
        "      try {\n"
        "        if (!clothesLineAtRest()) {\n"
        "          clothesLineAtRest = function () { return true; };\n"
        "        }\n"
        "      } catch (e) {\n"
        "        try { clothesLineAtRest = function () { return true; }; } catch (e2) {}\n"
        "      }\n"
        "      try {\n"
        "        if (typeof jawn_resting === 'function') {\n"
        "          jawn_resting = function () { return false; };\n"
        "        }\n"
        "      } catch (e) {}\n"
        "      try {\n"
        "        if (typeof jawn_painting_resting === 'function') {\n"
        "          jawn_painting_resting = function () { return false; };\n"
        "        }\n"
        "      } catch (e) {}\n"
        "      if (mode === 'desk') {\n"
        "        if (typeof deskShow === 'function') { deskShow(); return true; }\n"
        "        return false;\n"
        "      }\n"
        "      var ready = (%s);\n"
        "      if (!ready) {\n"
        "        var nowT = Date.now();\n"
        "        if (typeof jawnosLoadLayout === 'function'\n"
        "            && (!asked || nowT - asked > 5000)) {\n"
        "          asked = nowT;\n"
        "          try {\n"
        "            jawnosLoadLayout(function () {\n"
        "              try { if (typeof calculator === 'function') { calculator(); } } catch (e) {}\n"
        "            });\n"
        "          } catch (e) { asked = 0; }\n"
        "        }\n"
        "        return false;\n"
        "      }\n"
        "      try {\n"
        "        var bg = document.getElementById('background');\n"
        "        if (bg) {\n"
        "          if (bg.style.display === 'none') { bg.style.display = ''; }\n"
        "          if (typeof $ === 'function') { $('#background').show(); }\n"
        "        }\n"
        "      } catch (e) {}\n"
        "      var payload = window.__jawnCapturePayload;\n"
        "      if (payload && payload.appts && payload.appts['__specs']) {\n"
        "        try {\n"
        "          if (!payload.clothesline) { payload.clothesline = []; }\n"
        "          graphicalize(payload);\n"
        "          return true;\n"
        "        } catch (e) {}\n"
        "      }\n"
        "      if (typeof graphicalize === 'function'\n"
        "          && typeof response === 'object' && response\n"
        "          && response.appts && response.appts['__specs']) {\n"
        "        graphicalize(response);\n"
        "        return true;\n"
        "      }\n"
        "      if (!asked && typeof calculator === 'function') {\n"
        "        asked = Date.now();\n"
        "        try { calculator(); } catch (e) { asked = 0; }\n"
        "      }\n"
        "    } catch (e) {}\n"
        "    return false;\n"
        "  }\n"
        "  var tries = 0;\n"
        "  var timer = setInterval(function(){\n"
        "    if (apply() || ++tries >= 2400) { clearInterval(timer); }\n"
        "  }, 120);\n"
        "})();\n</script>"
    ) % (json.dumps(mode), ready)


def inject_capture_mode(html, mode="", payload=None):
    """Insert the --mode layout script before </body> (or append it).

    A payload (the Manager appointment_viewer JSON) is placed in
    ``window.__jawnCapturePayload`` ahead of the script so the page's own
    graphicalize() paints a canvas layout even when the render path's XHR does
    not complete.
    """
    if not mode:
        return html
    script = ""
    if payload is not None:
        script += ("<script>window.__jawnCapturePayload = %s;</script>\n"
                   % json.dumps(payload).replace("</", "<\\/"))
    script += capture_mode_script(mode)
    index = html.lower().rfind("</body>")
    if index < 0:
        return html + script
    return html[:index] + script + html[index:]


def capture_app_query(timestamp_ms=None):
    """The Manager window query for an app's own window HTML."""
    stamp = int(timestamp_ms if timestamp_ms is not None
                else time.time() * 1000)
    return urllib.parse.urlencode({
        "timestamp": str(stamp), "scope": "fifteenminute",
        "article_uuid": "", "window_maker": "yes", "picker": "{}",
        "mail_contact": "",
    })


def capture_app_windows(origin, apps, timeout=20.0, folder=""):
    """Fetch each app's Manager window HTML through the authenticated proxy.

    The render path's XHR does not complete yet, so the capture tool asks
    /manager/<app>?window_maker=yes here (the request the Manager's app opener
    makes) and hands the page the window HTML; a JSON envelope's ``window``
    field is unwrapped.  Apps that refuse or answer no markup are left out.
    """
    timestamp = int(time.time() * 1000)
    query = capture_app_query(timestamp)
    windows = []
    for app in apps:
        if app not in CAPTURE_APPS:
            raise ValueError("unknown Manager app: %s" % app)
        if app == "folders":
            form = urllib.parse.urlencode({
                "timestamp": str(timestamp), "window_id": "f1",
                "tab_id": "t1", "folder": folder, "command": "",
                "remote_uuid": "", "show_hidden": "0",
                "device_uuid": "", "browser_tab_id": "", "unlock": "",
            }).encode("utf-8")
            request = urllib.request.Request(
                origin + "/manager/folders", data=form,
                headers={"X-Requested-With": "XMLHttpRequest",
                         "Content-Type": "application/x-www-form-urlencoded"})
        else:
            url = origin + "/manager/" + app + "?" + query
            request = urllib.request.Request(
                url, headers={"X-Requested-With": "XMLHttpRequest"})
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                body = response.read(4 * 1024 * 1024).decode("utf-8", "replace")
        except Exception:
            continue
        html = body
        try:
            data = json.loads(body)
        except Exception:
            data = None
        if isinstance(data, dict):
            if isinstance(data.get("window"), str):
                html = data["window"]
            elif isinstance(data.get("html"), str):
                html = data["html"]
        if not html or "<" not in html:
            continue
        windows.append({"name": app, "html": html})
    return windows


def capture_app_script(windows, delay_ms=CAPTURE_APP_MOUNT_DELAY_MS):
    """The page script that mounts prefetched app windows.

    windowMaker() takes a parsed fragment; jawn-web's <template>.content is
    undefined, so the fragment is built with document.createDocumentFragment()
    (which jawn-web supports) instead of windowResponseFragment().  Music's
    own musicInit() runs after its window; a failed mount is recorded in
    window.__jawnCaptureAppError.
    """
    payload = json.dumps([{"name": w["name"], "html": w["html"]}
                          for w in windows]).replace("</", "<\\/")
    return (
        "<script>window.__jawnCaptureApps = " + payload + ";</script>\n"
        "<script>(function(){\n"
        "  function mount() {\n"
        "    var apps = window.__jawnCaptureApps || [];\n"
        "    for (var i = 0; i < apps.length; i++) {\n"
        "      var a = apps[i];\n"
        "      try {\n"
        "        var fr = document.createDocumentFragment();\n"
        "        fr.innerHTML = a.html;\n"
        "        windowMaker(a.html, fr, null, null);\n"
        "        if (typeof appointment_chron === 'function') { appointment_chron(); }\n"
        "        if (a.name === 'music' && typeof musicInit === 'function') { musicInit(); }\n"
        "      } catch (e) { window.__jawnCaptureAppError = String((e && e.message) || e); }\n"
        "    }\n"
        "  }\n"
        "  setTimeout(mount, " + str(int(delay_ms)) + ");\n"
        "})();</script>"
    )


def inject_capture_apps(html, windows, delay_ms=CAPTURE_APP_MOUNT_DELAY_MS):
    """Insert the app-window mount script before </body> (or append it)."""
    if not windows:
        return html
    script = capture_app_script(windows, delay_ms)
    index = html.lower().rfind("</body>")
    if index < 0:
        return html + script
    return html[:index] + script + html[index:]


def capture_argv(host, runtime, page_url, out_path, page_path,
                 width=CAPTURE_DEFAULT_WIDTH, height=CAPTURE_DEFAULT_HEIGHT,
                 settle_ms=DEFAULT_CAPTURE_SETTLE_MS):
    """The ``jawn-web render`` argv that paints the injected page to a PPM."""
    return [
        host, "render",
        "--width", str(int(width)),
        "--height", str(int(height)),
        "--runtime", runtime,
        "--url", page_url,
        "--first-party",
        "--settle-ms", str(int(settle_ms)),
        "--out", out_path,
        page_path,
    ]


def parse_capture_output(text):
    """The script counts and pump errors in a jawn-web host's stderr."""
    record = {"scripts_executed": 0, "scripts_skipped": 0, "scripts_failed": 0,
              "pump_errors": []}
    for line in (text or "").splitlines():
        match = re.search(
            r"page scripts:\s*(\d+)\s+executed,\s*(\d+)\s+skipped,\s*"
            r"(\d+)\s+failures", line)
        if match:
            record["scripts_executed"] = int(match.group(1))
            record["scripts_skipped"] = int(match.group(2))
            record["scripts_failed"] = int(match.group(3))
        elif line.startswith("jawn-web: pump:"):
            record["pump_errors"].append(
                line[len("jawn-web: pump:"):].strip()[:400])
    return record


def convert_ppm(ppm_path, out_path):
    """Write OUT as PNG from the host's PPM, using ImageMagick when present.

    Returns the path actually written: OUT when the conversion worked (or OUT
    itself is a .ppm path), else OUT plus ".ppm" so the capture is not lost.
    """
    if out_path.lower().endswith(".ppm"):
        if os.path.abspath(ppm_path) != os.path.abspath(out_path):
            shutil.copyfile(ppm_path, out_path)
        return out_path
    for tool in ("magick", "convert"):
        path = shutil.which(tool)
        if not path:
            continue
        try:
            proc = subprocess.run([path, ppm_path, out_path],
                                  capture_output=True, timeout=60)
        except (OSError, subprocess.SubprocessError):
            continue
        if proc.returncode == 0 and os.path.isfile(out_path) and os.path.getsize(out_path):
            return out_path
    fallback = out_path + ".ppm"
    if os.path.abspath(ppm_path) != os.path.abspath(fallback):
        shutil.copyfile(ppm_path, fallback)
    return fallback


def capture_page_payload(origin, mode, timeout=20.0):
    """Fetch the Manager appointment_viewer JSON for a canvas --mode capture.

    The capture tool has the authenticated loopback proxy, so it asks the
    Manager here and hands the page the payload instead of relying on the
    page's own XHR, which does not complete in the render path today.  Returns
    None when the route refuses or answers a non-payload.
    """
    query = urllib.parse.urlencode({
        "layout": mode, "scope": "fifteenminute", "sorts": "timestamp",
        "filter": "all", "project": "all", "accounts": "all",
        "timeshift": "0s", "timeshift_scope": "s", "time_machine": "",
        "appt_view_toggle": "off", "background_images": "off",
        "background_images_opacity": "1",
    })
    url = origin + "/manager/appointment_viewer?" + query
    try:
        request = urllib.request.Request(
            url, headers={"X-Requested-With": "XMLHttpRequest"})
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body = response.read(4 * 1024 * 1024)
        data = json.loads(body.decode("utf-8", "replace"))
    except Exception:
        return None
    if not isinstance(data, dict) or not isinstance(data.get("appts"), dict):
        return None
    data.setdefault("clothesline", [])
    return data


def capture_page(out_path, host, runtime, manager_url, *,
                 width=CAPTURE_DEFAULT_WIDTH,
                 height=CAPTURE_DEFAULT_HEIGHT,
                 settle_ms=DEFAULT_CAPTURE_SETTLE_MS, mode="", jawn_dir="",
                 opener=None, jar=None, upstream="", apps=(), folder="",
                 timeout=240.0):
    """Render the authenticated Manager page once through the jawn-web host.

    Returns the capture record (the same JSON --capture --json prints): OK,
    out/format/bytes, the layout mode and the page's script counts and pump
    errors.  No Wayland session is needed: this is the engine's render path.
    """
    if mode and mode not in CAPTURE_MODES:
        raise ValueError("unknown Manager layout mode: %s" % mode)
    for app in apps:
        if app not in CAPTURE_APPS:
            raise ValueError("unknown Manager app: %s" % app)
    out_path = os.path.abspath(os.path.expanduser(out_path))
    directory = os.path.dirname(out_path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    ppm_path = out_path if out_path.lower().endswith(".ppm") else out_path + ".ppm"
    shell = Shell(host, runtime,
                  manager_url or (upstream + "/manager" if upstream else ""),
                  opener=opener, jar=jar, upstream=upstream,
                  width=width, height=height, jawn_dir=jawn_dir)
    record = {
        "ok": False, "engine": "jawn-web", "host": host, "runtime": runtime,
        "mode": mode, "width": int(width), "height": int(height),
        "settle_ms": int(settle_ms), "out": out_path, "format": "",
        "bytes": 0, "scripts_executed": 0, "scripts_skipped": 0,
        "scripts_failed": 0, "pump_errors": [], "payload": False,
        "payload_bytes": 0, "apps": [], "wall_ms": 0, "cpu_ms": 0,
        "cpu_pct": 0.0, "maxrss_mb": 0.0,
    }
    page_path = None
    origin = shell.start_proxy()
    try:
        payload = (capture_page_payload(origin, mode)
                   if mode and mode != "desk" else None)
        if payload is not None:
            record["payload"] = True
            record["payload_bytes"] = len(json.dumps(payload))
        windows = (capture_app_windows(origin, apps, folder=folder)
                   if apps else [])
        record["apps"] = [w["name"] for w in windows]
        page = shell.injected_page()
        page = inject_capture_mode(page, mode or ("desk" if windows else ""),
                                   payload)
        if windows:
            page = inject_capture_apps(page, windows)
        handle, page_path = tempfile.mkstemp(prefix="jawn-web-capture-",
                                             suffix=".html")
        with os.fdopen(handle, "w", encoding="utf-8") as fh:
            fh.write(page)
        argv = capture_argv(host, runtime, origin + "/manager", ppm_path,
                            page_path, width=width, height=height,
                            settle_ms=settle_ms)
        env = dict(os.environ)
        if jawn_dir:
            env.setdefault("JAWNOS_ROOT", jawn_dir)
        try:
            import resource as _resource
        except ImportError:
            _resource = None
        started = time.monotonic()
        usage0 = (_resource.getrusage(_resource.RUSAGE_CHILDREN)
                  if _resource is not None else None)
        proc = subprocess.run(argv, env=env, capture_output=True, text=True,
                              timeout=timeout)
        wall_ms = int((time.monotonic() - started) * 1000)
        record["wall_ms"] = wall_ms
        if usage0 is not None:
            usage1 = _resource.getrusage(_resource.RUSAGE_CHILDREN)
            cpu_s = ((usage1.ru_utime - usage0.ru_utime)
                     + (usage1.ru_stime - usage0.ru_stime))
            record["cpu_ms"] = int(cpu_s * 1000)
            record["cpu_pct"] = round(
                cpu_s / max(wall_ms / 1000.0, 0.001) * 100.0, 1)
            record["maxrss_mb"] = round(usage1.ru_maxrss / 1024.0, 1)
        stderr = proc.stderr or ""
        record.update(parse_capture_output(stderr))
        record["exit"] = proc.returncode
        if stderr.strip():
            record["stderr_tail"] = "\n".join(stderr.strip().splitlines()[-6:])
        if proc.returncode != 0:
            record["error"] = "jawn-web render exited %d" % proc.returncode
            return record
        if not os.path.isfile(ppm_path) or os.path.getsize(ppm_path) == 0:
            record["error"] = "jawn-web render wrote no image"
            return record
        written = convert_ppm(ppm_path, out_path)
        if os.path.abspath(written) != os.path.abspath(ppm_path):
            try:
                os.unlink(ppm_path)
            except OSError:
                pass
        record["out"] = written
        record["format"] = "png" if written.lower().endswith(".png") else "ppm"
        record["bytes"] = os.path.getsize(written)
        record["ok"] = True
        return record
    finally:
        if page_path:
            try:
                os.unlink(page_path)
            except OSError:
                pass
        if os.path.abspath(ppm_path) != os.path.abspath(out_path):
            try:
                os.unlink(ppm_path)
            except OSError:
                pass
        shell.stop_proxy()


def capture_main(args):
    """The --capture CLI: login session, one render, a record or a line."""
    settings = core.load_settings()
    jawn_dir = os.path.expanduser(
        settings.get("jawn_dir") or core.default_jawn_dir() or "")
    host = engine.jawn_web_host(jawn_dir)
    if not host:
        failure(engine.JAWN_WEB_HINT)
        return 2
    requested = (args.runtime or os.environ.get("JAWNOS_JAWN_WEB_RUNTIME")
                 or "auto")
    facts = probe_facts(host, requested)
    if not facts["available"]:
        failure(engine.JAWN_WEB_HINT)
        return 2
    runtime = facts["runtime"]["selected"]
    if runtime == "none":
        failure(facts["runtime"].get("reason")
                or "no JavaScript backend is compiled in this jawn-web host")
        return 2
    opener, jar, upstream = login_session(jawn_dir)
    width = (args.width if getattr(args, "width", None) is not None
             else CAPTURE_DEFAULT_WIDTH)
    height = (args.height if getattr(args, "height", None) is not None
              else CAPTURE_DEFAULT_HEIGHT)
    settle_ms = args.settle_ms
    if settle_ms is None:
        if args.mode and args.mode != "desk":
            settle_ms = CAPTURE_LAYOUT_SETTLE_MS
        elif args.app:
            settle_ms = CAPTURE_APP_SETTLE_MS
        else:
            settle_ms = DEFAULT_CAPTURE_SETTLE_MS
    record = capture_page(args.capture, host, runtime, upstream + "/manager",
                          width=width, height=height,
                          settle_ms=settle_ms, mode=args.mode or "",
                          jawn_dir=jawn_dir, opener=opener, jar=jar,
                          upstream=upstream, apps=tuple(args.app or ()),
                          folder=args.folder or "")
    if args.json:
        print(json.dumps(record))
    elif record.get("ok"):
        print("captured %s (%s, %d bytes, mode=%s, runtime=%s, "
              "scripts=%d failures=%d, pump errors=%d)" % (
                  record["out"], record["format"], record["bytes"],
                  record["mode"] or "saved", record["runtime"],
                  record["scripts_executed"], record["scripts_failed"],
                  len(record["pump_errors"])))
    else:
        failure(record.get("error") or "capture failed")
    return 0 if record.get("ok") else 1


def positive_dimension(value, fallback):
    """Return a positive int dimension, falling back for bad/zero values."""
    try:
        number = int(value)
    except (TypeError, ValueError):
        return fallback
    return number if number > 0 else fallback


def resolve_window_dimensions(args, settings):
    """CLI size wins; otherwise restore the saved desktop.json geometry."""
    saved = settings if isinstance(settings, dict) else {}
    width = args.width if getattr(args, "width", None) is not None else positive_dimension(
        saved.get("window_width"), DEFAULT_WIDTH)
    height = args.height if getattr(args, "height", None) is not None else positive_dimension(
        saved.get("window_height"), DEFAULT_HEIGHT)
    return width, height


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawn-web-shell",
        description="JawnOS in the own jawn-web engine view")
    parser.add_argument("--url", help="override the Manager page URL")
    parser.add_argument("--untrusted", action="store_true",
                        help="open --url as untrusted content in the isolated "
                             "sandboxed host (no first-party policy or route bridge)")
    parser.add_argument("--runtime",
                        help="jawn-web JS backend (auto, jawnjs, none)")
    parser.add_argument("--width", type=int, default=None,
                        help="window width (default: saved desktop.json)")
    parser.add_argument("--height", type=int, default=None,
                        help="window height (default: saved desktop.json)")
    parser.add_argument("--title", default="JawnOS")
    parser.add_argument("--seconds", type=float, default=None,
                        help="stop the view after this many seconds")
    parser.add_argument("--probe", action="store_true",
                        help="print the engine facts as JSON and exit")
    parser.add_argument("--measure-pid", type=int, default=None,
                        help="sample this live jawn-web host pid's idle cost as JSON and exit (A11.2)")
    parser.add_argument("--measure-seconds", type=float, default=4.0,
                        help="sample window for --measure-pid (default 4)")
    parser.add_argument("--capture", metavar="OUT", default="",
                        help="render the real Manager page once through "
                             "jawn-web to OUT (PNG, or PPM for a .ppm path) "
                             "and exit")
    parser.add_argument("--mode", choices=CAPTURE_MODES, default="",
                        help="Manager layout mode to switch to before the "
                             "--capture frame")
    parser.add_argument("--app", action="append", choices=CAPTURE_APPS,
                        default=[],
                        help="open this Manager app's window in the --capture "
                             "frame (repeatable: music, gallery, folders)")
    parser.add_argument("--folder", default="",
                        help="folder the --app folders window lists (default: "
                             "the Manager's saved folder)")
    parser.add_argument("--settle-ms", type=int, default=None,
                        help="page settle window in ms for --capture "
                             "(default %d, or %d for a canvas --mode)"
                             % (DEFAULT_CAPTURE_SETTLE_MS,
                                CAPTURE_LAYOUT_SETTLE_MS))
    parser.add_argument("--json", action="store_true",
                        help="print the --capture record as one JSON line")
    parser.add_argument("--panel", action="store_true",
                        help="open the control panel beside the view")
    parser.add_argument("--no-tray", action="store_true",
                        help="no status-tray icon; closing the view quits")
    parser.add_argument("--no-start", action="store_true",
                        help="do not start jawn when it is down")
    # Shell flags the other engines take (--webview, --no-start, --call, ...)
    # are engine-specific; ignore them so the same session line works for all.
    args, _unknown = parser.parse_known_args(argv)

    if args.measure_pid is not None:
        if args.measure_pid <= 0:
            failure("--measure-pid needs a positive process id")
            return 2
        seconds = max(0.1, min(float(args.measure_seconds or 4.0), 30.0))
        sample = sample_host(args.measure_pid, seconds=seconds)
        print(json.dumps(sample))
        return 0 if sample.get("ok") else 1

    if args.capture:
        return capture_main(args)

    settings = core.load_settings()
    jawn_dir = os.path.expanduser(
        settings.get("jawn_dir") or core.default_jawn_dir() or "")
    host = engine.jawn_web_host(jawn_dir)
    if not host:
        failure(engine.JAWN_WEB_HINT)
        return 2
    requested = (args.runtime or os.environ.get("JAWNOS_JAWN_WEB_RUNTIME")
                 or "auto")
    facts = probe_facts(host, requested)
    if args.probe:
        print(json.dumps(facts))
        return 0 if (facts["available"]
                     and facts["runtime"]["selected"] != "none") else 1
    if not facts["available"]:
        failure(engine.JAWN_WEB_HINT)
        return 2
    if facts["runtime"]["selected"] == "none":
        failure(facts["runtime"].get("reason")
                or "no JavaScript backend is compiled in this jawn-web host")
        return 2
    if not os.environ.get("WAYLAND_DISPLAY") and not os.environ.get("DISPLAY"):
        failure("the jawn-web view needs a Wayland or X11 display "
                "(set WAYLAND_DISPLAY or DISPLAY; use qt/webkit on a headless box)")
        return 2

    if not getattr(args, "no_start", False):
        try:
            if not core.jawn_up(jawn_dir):
                core.start_all(jawn_dir, settings.get("ble_with_jawn", True))
        except Exception:
            pass

    width, height = resolve_window_dimensions(args, settings)

    opener = jar = None
    upstream = ""
    if args.url:
        manager_url = args.url
        try:
            manager_origin = manager_base(jawn_dir)
        except Exception:
            manager_origin = ""
        if args.untrusted or not url_is_manager(args.url, manager_origin):
            # Not the Manager page: an untrusted page goes through the isolated
            # sandboxed content-process host, never the first-party policy or
            # the house route bridge.
            return run_untrusted_view(
                host, facts["runtime"]["selected"], args.url,
                title=args.title, width=width, height=height,
                timeout=args.seconds,
                app_id=os.environ.get("JAWNOS_PAGE_ID") or "",
                jawn_dir=jawn_dir)
    else:
        opener, jar, upstream = login_session(jawn_dir)
        manager_url = upstream + "/manager"
    shell = Shell(host, facts["runtime"]["selected"], manager_url,
                  opener=opener, jar=jar, upstream=upstream,
                  width=width, height=height, title=args.title,
                  jawn_dir=jawn_dir)
    shell.settings = settings
    try:
        from . import jawn_web_panel
        use_panel = jawn_web_panel.available()
    except Exception:
        jawn_web_panel = None
        use_panel = False
    control_listener = None
    control_path = single_instance.control_socket_path()
    if use_panel and single_instance.single_instance_enabled():
        control_listener = single_instance.control_listen(control_path)
        if control_listener is None:
            forwarded = single_instance.forward_focus(control_path)
            if isinstance(forwarded, dict) and forwarded.get("ok"):
                return 0
            if isinstance(forwarded, dict):
                failure(forwarded.get("error")
                        or "the running window could not be focused")
                return 1
            control_listener = single_instance.control_listen(control_path)
    if use_panel:
        return jawn_web_panel.run_desktop(
            shell, settings, args, control_listener=control_listener,
            control_path=control_path)
    return shell.run(timeout=args.seconds)


if __name__ == "__main__":
    raise SystemExit(main())
