"""JawnOS in a Qt WebEngine (Chromium) view -- the desktop shell.

The desktop engine is Qt WebEngine: Chromium, with the reference WebRTC
implementation, which the chat and the screening's Connect me need. Browse and
the session bar are Qt WebEngine too. WebKitGTK is an opt-in second engine
behind the launcher (``jawnos_desktop/gtk_shell.py``); this shell remains the
default, and it is also the RTC sidecar a no-RTC engine spawns for a call
(``--call``).

    ./desktop/jawnos-qt --url https://house.example:3000/manager
    ./desktop/jawnos-qt --probe     # WebRTC, media and bridge support, then exit

The login is the same ticket the desktop has always used: loading the ticket URL
mints the cookie and redirects to the Manager, and the profile keeps that
cookie across launches. A launch tries the Manager first - a profile that still
holds the cookie opens straight in - and any finished load that is the Gate
hands over to the ticket, not only the first one: a lapsed session reloads the
page mid-run (public/js/universal/02_settings_ajax_hidden.js), so the view
signs itself back in. A refused ticket gives way to the tree's .shots ticket
(a rotation writes the new one there) and the winner is stored back, so a
stale keyring ticket heals itself; after a few tries it stops rather than
looping. The first run also copies the old WebKit shell's page layout out of
its per-origin SQLite store, and the window geometry comes from
``~/.config/jawnos/desktop.json``, saved back on close. A certificate error is
accepted only for this install's own certificates (the leaf in
``server/fullchain.pem`` and, on a joined machine, ``server/house-ca.pem``); an
unrelated certificate stays rejected.

The page bridge is the same contract the old shell exposed: a shim turns
``window.webkit.messageHandlers.jawnos`` into QWebChannel messages, so app
signing, peer Manager windows, Browse and media keep-awake keep working.
Downloads come through the shared profile's handler (the engine cancels one
nothing accepts), and a page may open a window: a same-origin Manager URL gets
a new top-level view on the same profile and its session cookie, an outside
address goes to Browse, and a ``mailto:``/``tel:`` link goes to the desktop.
Supervision (start/stop/restart, the version restart, the desktop self-update)
and the tray menu live here too, because a default launch opens only this
window.
"""

import argparse
import glob
import json
import math
import os
import sqlite3
import sys
import threading
import time
from urllib.parse import urljoin, urlparse

from . import bridge, companion, compositor_ipc, content_views, core, engine, errorpage, gps, gpu, native_apps, native_coordinator, native_windows, single_instance, theme, trust, video_native, webauthn
from .core_paths import config_dir, data_dir, state_dir
from .core_process import spawn_detached
from .core_secrets import manager_host

# desktop/, resolved the same way the other entry scripts do it.
DESKTOP_DIR = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
ROOT_DIR = os.path.dirname(DESKTOP_DIR)


def _qurl_host(url):
    """The lower-case host of a QUrl, or ''; QUrl spells it host(), not hostname()."""
    try:
        return (url.host() or "").strip("[]").lower()
    except Exception:
        return ""


# Non-http schemes the shell hands to the desktop's own handler. A page may
# link to anything; only these well-known schemes are delegated, so a file: or
# javascript: link can never reach an external program. Keep this list equal to
# browser.py's EXTERNAL_SCHEMES: one rule for both windows.
EXTERNAL_SCHEMES = frozenset({
    "mailto", "tel", "sms", "geo", "magnet", "bitcoin", "webcal",
    "irc", "ircs", "xmpp", "spotify", "steam",
})

# The shell's own origin: the Manager may always open a window on loopback.
LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})


def url_origin(url):
    """The exact http(s) origin of ``url``: scheme://host[:port], or ''.

    Scheme, host and port all take part, and a missing port is the scheme's
    default, so ``https://host`` and ``https://host:443`` are one origin while
    another port (or http instead of https) is not. Path, query, fragment and
    user info are dropped. Pure and Qt-free, so the bridge's exact-origin gate
    is testable without a display.
    """
    try:
        parsed = urlparse(str(url or "").strip())
    except ValueError:
        return ""
    scheme = (parsed.scheme or "").lower()
    if scheme not in ("http", "https"):
        return ""
    host = (parsed.hostname or "").lower()
    if not host:
        return ""
    try:
        port = parsed.port
    except ValueError:
        return ""
    if port is None:
        port = 443 if scheme == "https" else 80
    if ":" in host and not host.startswith("["):
        host = "[%s]" % host
    return "%s://%s:%d" % (scheme, host, port)


def native_origin_allowed(page_url, expected_origin, native_local):
    """True when a page may use the local-only native video capability.

    The page must be the local primary Manager's exact origin -- not merely
    another loopback address or the same host on a different port -- and the
    window itself must be the local primary Manager. A peer/remote window
    (``native_local`` false) is always refused, whatever origin it carries.
    """
    if not native_local:
        return False
    expected = url_origin(expected_origin)
    if not expected:
        return False
    return url_origin(page_url) == expected


def local_manager_url(url, local_host=""):
    """True when ``url`` belongs to this machine's primary Manager.

    The native picture is a local-only capability: its engine socket, window
    handle and page failure callback all live on this box. A loopback URL, or
    the main view's own Manager host, qualifies; a peer machine's Manager does
    not. Pure so the peer rule is testable without Qt.
    """
    try:
        host = (urlparse(str(url or "")).hostname or "").lower()
    except ValueError:
        return False
    if not host:
        return False
    if host in LOOPBACK_HOSTS:
        return True
    local = str(local_host or "").strip().lower()
    return bool(local) and host == local


def caption_screen_rect(rect, dpr, bounds, zoom, origin):
    """Map a caption's viewport CSS rect to screen pixels, or None.

    The caption rect follows the same zoom/bounds validation as the picture;
    the view's top-left origin then turns widget coordinates into the screen
    coordinates a top-level window uses.
    """
    mapped = bridge.video_embed_rect(rect, dpr, bounds, zoom)
    if mapped is None:
        return None
    try:
        left, top = int(origin[0]), int(origin[1])
    except (TypeError, ValueError, IndexError):
        return None
    return (left + mapped[0], top + mapped[1], mapped[2], mapped[3])


# A renderer is a separate Chromium process. earlyoom can SIGTERM it under
# memory pressure and a Blink CHECK can trap it (int3/SIGTRAP); the browser
# process and the window survive, but the view keeps its black ground until
# the page is reloaded. Reload after a short pause; if the page kills several
# renderers in a row, back off so a deterministic crash is not a tight loop.
RENDER_RESTART_DELAY_MS = 1500
RENDER_RESTART_WINDOW_S = 120
RENDER_RESTART_MAX = 3
RENDER_RESTART_BACKOFF_MS = 15000


def classify_new_window(url, manager_host="", allowed_hosts=()):
    """Where a ``window.open``/``target=_blank`` URL belongs.

    ``manager`` -- a same-origin Manager URL: loopback, the local Manager's
    host, or a peer Manager's host. These open in a new top-level view on the
    shared profile, so the session cookie comes with them.
    ``browse`` -- any other http(s) address: the native Browse window, which
    has its own profile and no session, so it must not be sent a Manager page.
    ``external`` -- a scheme the desktop owns (``mailto:`` and friends).
    ``deny`` -- everything else: ``file:``, ``javascript:``, ``about:blank``,
    an empty request, or a bare relative URL (the engine has already resolved
    those against the page that asked, so a schemeless value cannot be placed).

    Pure and Qt-free, so the rules are testable without a display.
    """
    text = str(url or "").strip()
    if not text:
        return "deny"
    try:
        parsed = urlparse(text)
        scheme = (parsed.scheme or "").lower()
    except ValueError:
        return "deny"
    if scheme in ("http", "https"):
        host = (parsed.hostname or "").lower()
        if not host:
            return "deny"
        if host in LOOPBACK_HOSTS:
            return "manager"
        if manager_host and host == str(manager_host).strip().lower():
            return "manager"
        for allowed in allowed_hosts or ():
            if host == str(allowed or "").strip().lower():
                return "manager"
        return "browse"
    if scheme in EXTERNAL_SCHEMES:
        return "external"
    return "deny"


_TRAY_ICONS = {}


def tray_icon(icon_path, rgb):
    """The jawnos mark with a state dot in its corner, cached per colour.

    The old GTK tray badge drew the same dot (green running, amber
    starting/restarting, red stopped) because a tray icon has no room for a
    separate label; a dark rim keeps it readable on a light or dark panel.

    PySide6 is imported here, not at module level, so the rest of this module
    (the localStorage reader) stays importable without the Qt bindings.
    """
    from PySide6.QtCore import QPointF, Qt
    from PySide6.QtGui import QColor, QIcon, QPainter, QPixmap

    key = (icon_path, tuple(rgb))
    cached = _TRAY_ICONS.get(key)
    if cached is not None:
        return cached
    pixmap = QPixmap(icon_path) if icon_path and os.path.exists(icon_path) else QPixmap()
    if pixmap.isNull():
        pixmap = QIcon.fromTheme("jawnos").pixmap(64, 64)
    if pixmap.isNull():
        pixmap = QPixmap(64, 64)
        pixmap.fill(Qt.GlobalColor.transparent)
    pixmap = pixmap.scaled(
        64, 64,
        Qt.AspectRatioMode.KeepAspectRatio,
        Qt.TransformationMode.SmoothTransformation)
    painter = QPainter(pixmap)
    painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)
    radius = max(3.0, pixmap.width() * 0.19)
    centre = QPointF(pixmap.width() - radius - 1.0,
                     pixmap.height() - radius - 1.0)
    painter.setPen(Qt.PenStyle.NoPen)
    painter.setBrush(QColor(0, 0, 0, 217))
    painter.drawEllipse(centre, radius + 1.5, radius + 1.5)
    painter.setBrush(QColor(*rgb))
    painter.drawEllipse(centre, radius, radius)
    painter.end()
    icon = QIcon(pixmap)
    _TRAY_ICONS[key] = icon
    return icon


def black_page(page_obj, view_obj):
    """Paint the engine's empty page black instead of Chromium's white.

    Until the Manager's first frame -- and on ``about:blank``, or after a
    failed load -- the view shows the page's base colour. Chromium's default
    is white: a flash on every launch, and a white window whenever there is
    nothing to display. The page colour is what the engine composites; the
    view's own palette and stylesheet cover the widget around it.

    The engine's own dialogs -- ``confirm()``, ``alert()`` and ``prompt()`` --
    are QWidgets parented to this view, so they inherit its palette and
    stylesheet. A black ground alone leaves their default black text
    unreadable, so the ground and the text colour are always set together.

    PySide6 is imported here for the same reason as in ``tray_icon``.
    """
    from PySide6.QtGui import QColor, QPalette

    black = QColor(0, 0, 0)
    white = QColor(255, 255, 255)
    try:
        page_obj.setBackgroundColor(black)
    except Exception:
        pass
    try:
        palette = view_obj.palette()
        palette.setColor(QPalette.ColorRole.Window, black)
        palette.setColor(QPalette.ColorRole.WindowText, white)
        palette.setColor(QPalette.ColorRole.ButtonText, white)
        view_obj.setPalette(palette)
        view_obj.setAutoFillBackground(True)
        view_obj.setStyleSheet("background-color: #000000; color: #ffffff;")
    except Exception:
        pass


def transparent_page(page_obj, view_obj):
    """Let the compositor background show through the main page surface.

    Used only when the JawnOS compositor owns the backdrop: the page's
    #background canvas is left empty and its document background is
    transparent, while windows, panels and canvases keep their own paint.
    """
    from PySide6.QtCore import Qt
    from PySide6.QtGui import QColor

    try:
        page_obj.setBackgroundColor(QColor(0, 0, 0, 0))
    except Exception:
        pass
    try:
        view_obj.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
        view_obj.setAutoFillBackground(False)
        view_obj.setStyleSheet("background: transparent; color: #ffffff;")
    except Exception:
        pass


def prepare_wayland_env():
    """Point Qt and Chromium at Wayland when the session is Wayland.

    Qt 6 may still choose xcb; a Sway session has no X server unless XWayland
    is running, and Chromium's Ozone platform should follow the same choice.
    An explicit QT_QPA_PLATFORM (or ozone flag) always wins, and X11 sessions
    are untouched.

    Chromium gets the *hint*, not `--ozone-platform=wayland`: Arch's
    qt6-webengine is not built with the Wayland Ozone platform, and the
    explicit platform aborts with "Invalid ozone platform: wayland" before the
    window exists. The hint lets the build use Wayland when it has it and fall
    back otherwise.
    """
    if not os.environ.get("WAYLAND_DISPLAY"):
        return
    if not os.environ.get("QT_QPA_PLATFORM"):
        os.environ["QT_QPA_PLATFORM"] = "wayland"
    flags = os.environ.get("QTWEBENGINE_CHROMIUM_FLAGS", "")
    if "--ozone-platform" not in flags and "--ozone-platform-hint" not in flags:
        os.environ["QTWEBENGINE_CHROMIUM_FLAGS"] = (
            flags + " --ozone-platform-hint=auto").strip()


# --------------------------------------------------------------------------
# the same login the WebKit shell uses, without importing GTK
# --------------------------------------------------------------------------

def _ticket_from(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read().strip() or None
    except OSError:
        return None


def stored_ticket():
    """The ticket this desktop keeps in its own store (keyring or Fernet)."""
    try:
        from . import secrets
        return secrets.load() or None
    except Exception:
        return None


def tree_tickets(jawn_dir=None):
    """The tickets a running tree wrote to .shots, newest file first.

    Two copies can exist: the installed desktop's own ROOT_DIR (~/.local/
    share/jawnos), which is what the packaged shell reads, and the working
    tree's .shots, which is where app_ticket.pl --save writes. A rotation
    refreshes the working tree's copy, so checking both means an old installed
    copy cannot hide the new ticket.
    """
    paths = [os.path.join(ROOT_DIR, ".shots", "ticket.txt")]
    if jawn_dir:
        paths.append(os.path.join(jawn_dir, ".shots", "ticket.txt"))
    found = []
    for path in paths:
        ticket = _ticket_from(path)
        if not ticket:
            continue
        try:
            stamp = os.path.getmtime(path)
        except OSError:
            stamp = 0
        found.append((stamp, ticket))
    found.sort(key=lambda pair: pair[0], reverse=True)
    return [ticket for _stamp, ticket in found]


def tree_ticket(jawn_dir=None):
    """The newest ticket a running tree wrote to .shots, if any."""
    tickets = tree_tickets(jawn_dir)
    return tickets[0] if tickets else None


def ticket_url(jawn_dir=None):
    """The stored login ticket, if any (keyring, Fernet file, or .shots)."""
    return stored_ticket() or tree_ticket(jawn_dir)


def ticket_candidates(jawn_dir=None):
    """The tickets one launch may try, best first, without duplicates.

    ``app_ticket.pl`` rotates the old row and writes the new URL into the
    tree's .shots; a desktop that still holds the rotated one in its keyring
    would show the denial page on every launch. Keeping the tree's ticket as a
    second candidate lets the view heal itself when the first is refused.
    """
    candidates = []
    for ticket in [stored_ticket()] + tree_tickets(jawn_dir):
        if ticket and ticket not in candidates:
            candidates.append(ticket)
    return candidates


def store_ticket(url):
    """Persist a ticket that just proved itself, so the next launch is clean."""
    try:
        from . import secrets
        return secrets.store(url)
    except Exception as exc:
        return False, str(exc)


def manager_url(jawn_dir, ticket=None):
    """Where the manager lives, on the host the login happened on.

    Same rule the old WebKit shell used: the cookie is scoped to the ticket's
    host, so the Manager must be loaded from that host; loopback is only the
    fallback for a plain local launch.
    """
    port = core.jawn_working_port(jawn_dir)
    host = "127.0.0.1"
    if ticket:
        try:
            host = urlparse(ticket).hostname or host
        except ValueError:
            pass
    else:
        host = manager_host() or host
    return "https://%s:%d/manager" % (host, port)


def landed_on_gate(url, title, manager):
    """True when a Manager navigation landed on the Gate instead.

    Only the Gate is titled "Gate", and only on the Manager's own host: a
    ticket page (whether it redirects or not) must not be mistaken for it.
    """
    try:
        current = urlparse(str(url or ""))
        expect = urlparse(str(manager or ""))
    except ValueError:
        return False
    if not expect.hostname or (current.hostname or "").lower() != expect.hostname.lower():
        return False
    path = (current.path or "").rstrip("/")
    base = (expect.path or "").rstrip("/")
    if base and not (path == base or path.startswith(base + "/")):
        return False
    return str(title or "").strip().lower() == "gate"


# How many times one Gate episode may hand over to the saved ticket. A ticket
# that is refused must leave the Gate in view instead of loading the ticket
# page forever, and a relaunch would start the same count at zero.
GATE_RETRY_LIMIT = 3


def gate_ticket_due(attempts, ticket, gate, login_pending):
    """Whether this finished load should load the saved login ticket.

    The Gate can appear long after launch - a repeated 401 reloads the page
    (public/js/universal/02_settings_ajax_hidden.js) - so the hand-over is
    asked on every load, not once per launch. ``attempts`` counts one Gate
    episode; a Manager page that loads clears it for the next lapse.
    """
    return (bool(ticket) and bool(gate) and not login_pending
            and int(attempts) < GATE_RETRY_LIMIT)


def gate_ticket_choice(attempts, candidates):
    """The ticket the next Gate hand-over should load, or None when spent.

    The first hand-over loads the first candidate; if the Gate comes back that
    ticket was refused, so the next candidate is tried. ``GATE_RETRY_LIMIT``
    still bounds one episode, so a refused set cannot loop the view.
    """
    candidates = [ticket for ticket in (candidates or []) if ticket]
    if not candidates or int(attempts) >= GATE_RETRY_LIMIT:
        return None
    return candidates[min(int(attempts), len(candidates) - 1)]


# The Supervisor's deep health check is a fresh TLS request: 43 ms per call on
# `table` (2026-12-16), and it ran on the two-second tray tick. The cheap
# listener check covers the ticks between, and a manager that is not up is
# still asked on every tick so a starting tree is noticed at once.
HEALTH_EVERY = 10.0


def health_due(now, last, ttl=HEALTH_EVERY):
    """Whether the deep health request is due on this tick."""
    return (now - last) >= ttl


def profile_dir():
    return os.path.join(config_dir(), "qt-webengine")


# --------------------------------------------------------------------------
# the old GTK shell's layout, moved into the Qt profile
# --------------------------------------------------------------------------

# Keys that belong to a live session, not the layout: a copied tab id makes
# two windows claim one tab. device_uuid is kept: it is this machine's own
# device identity (the same one the app key is paired with), and the
# app-required page needs it to sign in. The session timestamps stay behind.
_SKIP_KEYS = frozenset((
    "browser_tab", "jawnos_media_lock", "jawn_app_until",
    "lastSearchTime",
))


def webkit_localstorage(host, port, base=None):
    """The legacy WebKitGTK localStorage for one origin, as ``{key: value}``.

    The removed GTK shell kept the page's layout in WebKit's per-origin SQLite
    store (``~/.local/share/<app>/localstorage/https_<host>_<port>.localstorage``):
    ``layout``, ``background_images``, ``background_images_opacity``, the
    ``dock_apps`` family, the soft-keyboard layout. Qt WebEngine uses
    Chromium's LevelDB store, so the keys have to be copied once.

    ``base`` exists so the reader can be tested against a fixture; the default
    is the XDG data directory the installed desktop app writes to.
    """
    base = base or data_dir()
    name = "https_%s_%s.localstorage" % (host, port)
    candidates = []
    for pattern in ("*/localstorage/" + name, "*/*/localstorage/" + name):
        candidates.extend(glob.glob(os.path.join(base, pattern)))
    files = []
    for path in candidates:
        try:
            files.append((os.path.getmtime(path), path))
        except OSError:
            pass
    for _mtime, path in sorted(files, reverse=True):
        try:
            con = sqlite3.connect("file:%s?mode=ro" % path, uri=True)
            tables = [row[0] for row in con.execute(
                "select name from sqlite_master where type='table'")]
            table = "ItemTable" if "ItemTable" in tables else (tables[0] if tables else "")
            rows = con.execute("select key, value from %s" % table).fetchall() if table else []
            con.close()
        except sqlite3.Error:
            continue
        out = {}
        for key, value in rows:
            if str(key) in _SKIP_KEYS:
                continue
            if isinstance(value, bytes):
                try:
                    text = value.decode("utf-16-le")
                except UnicodeDecodeError:
                    text = value.decode("utf-8", "replace")
            else:
                text = str(value)
            out[str(key)] = text
        if out:
            return path, out
    return None, {}


# A Qt profile that was created by the old migration has the marker but no
# device_uuid (the old skip list dropped it), so the app-required page had no
# device to sign for. The seed below runs at document start, before the page's
# scripts: it writes the WebKit desktop's identity once, then leaves it alone.
# A profile that already has a device_uuid is overwritten once on purpose --
# that value is this machine's device identity, the one the app key was paired
# under.
def device_seed_js(host, port, base=None):
    """A document-start script that seeds the WebKit desktop's device_uuid.

    Older Qt profiles were migrated without it (see _SKIP_KEYS); the app-key
    login then has no device to name and lands on the app-required page. Only
    run once per profile (the marker), and only when there is a value to use.
    """
    _path, data = webkit_localstorage(host, port, base=base)
    value = data.get("device_uuid")
    if not value:
        return ""
    return ("(function(){try{"
            "if(localStorage.getItem('__jawn_device_seeded')){return;}"
            "localStorage.setItem('device_uuid', %s);"
            "localStorage.setItem('__jawn_device_seeded','1');"
            "}catch(e){}})()" % json.dumps(value))


# The desktop app takes updates through the press-to-update pill, never by
# reloading a hidden page: a background reload can take the glass from another
# window. The marker is read by jawnosUpdateAutoReload() in the page.
_DESKTOP_POLICY_JS = (
    "try { window.jawnos_desktop_app = true; } catch (e) {}")

# Sets every migrated key, once, then marks the profile so a later Qt run does
# not overwrite what the person changed here.
_MIGRATE_JS = """(function () {
  try {
    if (localStorage.getItem('__jawn_qt_migrated')) { return 'already'; }
    var data = %s;
    for (var k in data) {
      if (Object.prototype.hasOwnProperty.call(data, k)) {
        try { localStorage.setItem(k, data[k]); } catch (e) {}
      }
    }
    localStorage.setItem('__jawn_qt_migrated', '1');
    return 'migrated';
  } catch (e) { return 'error: ' + e; }
})()
"""


# --------------------------------------------------------------------------
# the page <-> app bridge
# --------------------------------------------------------------------------

# Installed at document creation, after Qt's qwebchannel.js. It gives the page
# the legacy ``window.webkit.messageHandlers`` names, forwards them through
# QWebChannel, and marks the page as running inside the desktop app
# (universal.js keys its app login off that marker). Messages that arrive before
# the channel is ready are queued, not dropped.
_BRIDGE_SHIM_JS = r"""
(function () {
  if (window.__jawnQtShim) { return; }
  window.__jawnQtShim = true;
  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  window.__jawnQtQueue = [];
  window.__jawnQtPost = function (name, raw) {
    if (window.__jawnQtBridge) {
      try { window.__jawnQtBridge.postMessage(name, String(raw)); } catch (e) {}
    } else {
      window.__jawnQtQueue.push([name, String(raw)]);
    }
  };
  ['jawnos', 'jawnos_browse'].forEach(function (name) {
    window.webkit.messageHandlers[name] = {
      postMessage: function (raw) { window.__jawnQtPost(name, raw); }
    };
  });
  if (typeof QWebChannel !== 'function' || !window.qt ||
      !window.qt.webChannelTransport) { return; }
  try {
    new QWebChannel(window.qt.webChannelTransport, function (channel) {
      window.__jawnQtBridge = channel.objects.jawnos;
      var queued = window.__jawnQtQueue || [];
      window.__jawnQtQueue = [];
      for (var i = 0; i < queued.length; i++) {
        try {
          window.__jawnQtBridge.postMessage(queued[i][0], queued[i][1]);
        } catch (e) {}
      }
    });
  } catch (e) {}
})();
"""


# Coasting after a trackpad flick. Chromium's scroll animator smooths the
# deltas it is handed, and stops as soon as they stop; the laptop's touchpad is
# libinput, which has no coasting of its own either. WebKitGTK's view animated a
# wheel burst for longer, and that is the feel that went missing with the port.
# So: keep a short velocity from the burst and, once the wheel goes quiet, keep
# scrolling the container under the pointer with a per-millisecond decay.
#
# It is a page script, not a Qt one, because only the page knows which element
# scrolls (a window's inner div, not the document). The wardrobe's canvases are
# left alone: clotheslineScroller already glides them ~32x their distance and a
# second glide would overshoot. A wheel the app handled itself (defaultPrevented
# at the window, where this listener runs last) is left alone too. JAWNOS_MOMENTUM=0
# in qt.env turns the whole thing off.
_MOMENTUM_JS = r"""
(function () {
  if (window.__jawnMomentum) { return; }
  window.__jawnMomentum = true;

  var FRICTION = 0.996;   // share of the velocity kept per millisecond
  var QUIET = 60;         // ms of no wheel events: the flick has ended
  var WINDOW = 120;       // ms of history the velocity is read from
  var MIN_SAMPLES = 3;    // a mouse wheel notch is one or two events
  var MIN_SPAN = 40;      // ms; a notch is shorter than a flick
  var MIN_SPEED = 0.06;   // px/ms; a slow drag does not coast
  var MAX_SPEED = 6;      // px/ms; a sanity cap
  var MIN_STEP = 0.02;    // px/ms; below this the tail is invisible

  var history = [];
  var target = null;
  var quiet = null;
  var coast = null;       // {el, v, last}
  var frame = null;

  function scrollerFor(node) {
    var el = node && node.nodeType === 1 ? node : (node && node.parentElement);
    while (el && el !== document.body && el !== document.documentElement) {
      var overflow = window.getComputedStyle(el).overflowY;
      if (/(auto|scroll|overlay)/.test(overflow) &&
          el.scrollHeight > el.clientHeight + 1) {
        return el;
      }
      el = el.parentElement;
    }
    return document.scrollingElement || document.documentElement;
  }

  function stop() {
    if (frame) { cancelAnimationFrame(frame); frame = null; }
    coast = null;
  }

  function step(now) {
    if (!coast) { return; }
    var dt = now - coast.last;
    if (dt <= 0) {
      // The frame's timestamp is its start, which can precede the release.
      frame = requestAnimationFrame(step);
      return;
    }
    dt = Math.min(dt, 32);
    coast.last = now;
    var el = coast.el;
    var was = el.scrollTop;
    el.scrollTop = was + coast.v * dt;
    if (el.scrollTop === was) { stop(); return; }   // the end of the list
    coast.v *= Math.pow(FRICTION, dt);
    if (Math.abs(coast.v) < MIN_STEP) { stop(); return; }
    frame = requestAnimationFrame(step);
  }

  function release() {
    quiet = null;
    var burst = history;
    history = [];
    // Same node for every event of a burst unless the pointer moved to
    // another window mid-flick; the last one is the one being read.
    target = burst.length ? burst[burst.length - 1][2] : target;
    if (burst.length < MIN_SAMPLES) { return; }
    var span = burst[burst.length - 1][0] - burst[0][0];
    if (span < MIN_SPAN) { return; }
    var travel = 0;
    for (var i = 0; i < burst.length; i++) { travel += burst[i][1]; }
    var v = travel / span;
    if (!isFinite(v) || Math.abs(v) < MIN_SPEED) { return; }
    v = Math.max(-MAX_SPEED, Math.min(MAX_SPEED, v));
    coast = { el: scrollerFor(target), v: v, last: performance.now() };
    frame = requestAnimationFrame(step);
  }

  window.addEventListener('wheel', function (e) {
    var wasCoasting = coast !== null;
    stop();
    if (wasCoasting) { history = []; }
    if (e.ctrlKey || e.defaultPrevented) { history = []; return; }
    if (e.target && e.target.closest && e.target.closest('.background')) {
      history = [];
      return;
    }
    var now = performance.now();
    history.push([now, e.deltaY, e.target]);
    while (history.length && now - history[0][0] > WINDOW) { history.shift(); }
    if (quiet !== null) { clearTimeout(quiet); }
    quiet = setTimeout(release, QUIET);
  }, { passive: true });

  // Any other input takes the scroll back from the coast, the way a finger on
  // the pad would.
  ['mousedown', 'keydown', 'touchstart', 'blur'].forEach(function (name) {
    window.addEventListener(name, function () {
      stop();
      history = [];
    }, { passive: true });
  });
})();
"""


def momentum_enabled():
    """False when JAWNOS_MOMENTUM=0 (qt.env is read into the environment)."""
    value = str(os.environ.get("JAWNOS_MOMENTUM", "1")).strip().lower()
    return value not in ("0", "false", "no", "off")


# The host view ships in this build but is OFF by default. The effective
# capability is the operator's opt-in (JAWN_VIDEO_EMBED=1 read at shell start),
# so a machine that has not asked for it keeps the in-page <video> and canEmbed
# stays honest. See docs/video-engine-embed.md.
VIDEO_EMBED_SUPPORTED = False


def video_embed_enabled():
    """The effective embed capability for this process.

    ``JAWN_VIDEO_EMBED`` overrides the build floor: 1/true/yes/on turns the
    child view on, 0/false/no/off pins it off, and an absent value keeps
    ``VIDEO_EMBED_SUPPORTED`` (false here). Read once, when the shell starts and
    installs the bridge, so the marker and the handler always agree.
    """
    value = str(os.environ.get("JAWN_VIDEO_EMBED", "")).strip().lower()
    if value in ("1", "true", "yes", "on"):
        return True
    if value in ("0", "false", "no", "off"):
        return False
    return bool(VIDEO_EMBED_SUPPORTED)


def view_zoom_factor(view_obj):
    """The view's WebEngine zoom factor, or 1.0 when it cannot be read.

    A page rect is in CSS pixels; Qt widget/screen geometry is in DIP. At zoom
    z one CSS pixel is z DIP, so the rect must be scaled before it is placed.
    """
    try:
        zoom = float(view_obj.zoomFactor())
    except Exception:
        return 1.0
    return zoom if zoom > 0 else 1.0


def _webchannel_js():
    """Qt's QWebChannel JavaScript, read from the resource the library ships."""
    try:
        from PySide6.QtCore import QFile, QIODevice
    except Exception:
        return ""
    handle = QFile(":/qtwebchannel/qwebchannel.js")
    if not handle.open(QIODevice.ReadOnly):
        return ""
    try:
        return bytes(handle.readAll()).decode("utf-8")
    finally:
        handle.close()


# --------------------------------------------------------------------------
# the WebRTC probe
# --------------------------------------------------------------------------

# Sets window.__jawn_qt_probe to a JSON string. The synchronous part answers
# whether the engine has the APIs; the offer proves the stack itself works.
_PROBE_JS = r"""
(function () {
  var out = {
    rtc: typeof RTCPeerConnection,
    media: !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia),
    secure: !!window.isSecureContext,
    sheets: document.styleSheets.length,
    links: document.querySelectorAll('link[rel="stylesheet"]').length,
    title: document.title,
    taskbar: !!document.getElementById('taskbar'),
    bridge: !!window.__jawnQtBridge,
    ping: false,
    desktop: !!window.JawnDesktop,
    layout: (function () {
      try { return localStorage.getItem('layout') || ''; } catch (e) { return ''; }
    })(),
    // Which renderer is actually painting: software (SwiftShader/llvmpipe)
    // means the blocklist or the driver, not the page. The GTK fixes were
    // about this; here the answer should name the Intel card.
    gpu: (function () {
      try {
        var canvas = document.createElement('canvas');
        var gl = canvas.getContext('webgl') || canvas.getContext('experimental-webgl');
        if (!gl) { return 'none'; }
        var info = gl.getExtension('WEBGL_debug_renderer_info');
        var renderer = info ? gl.getParameter(info.UNMASKED_RENDERER_WEBGL)
                            : gl.getParameter(gl.RENDERER);
        var vendor = info ? gl.getParameter(info.UNMASKED_VENDOR_WEBGL)
                          : gl.getParameter(gl.VENDOR);
        return String(vendor) + ' / ' + String(renderer);
      } catch (e) { return 'error: ' + e; }
    })(),
    url: location.href
  };
  window.__jawn_qt_probe = JSON.stringify(out);
  if (out.bridge) {
    // Prove the page -> app -> page path, not only that an object exists.
    window.__jawnAppResult = function (id, res) {
      if (id !== 'probe-ping') { return; }
      try {
        var r = JSON.parse(window.__jawn_qt_probe);
        r.ping = !!(res && res.ok && res.pong);
        window.__jawn_qt_probe = JSON.stringify(r);
      } catch (e) {}
    };
    try {
      window.__jawnQtBridge.postMessage('jawnos', JSON.stringify({
        action: 'ping', id: 'probe-ping'
      }));
    } catch (e) {}
    try {
      // Also exercise the origin-checked path (no reply): a handler that
      // references a name it cannot see raises here, on any real page.
      window.__jawnQtBridge.postMessage('jawnos', JSON.stringify({
        action: 'media_state', audio: false, video: false
      }));
    } catch (e) {}
  }
  if (out.rtc !== 'function') { return; }
  try {
    var pc = new RTCPeerConnection({ iceServers: [] });
    pc.createDataChannel('probe');
    pc.createOffer()
      .then(function (offer) { return pc.setLocalDescription(offer); })
      .then(function () {
        var r = JSON.parse(window.__jawn_qt_probe);
        r.offer = (pc.localDescription && pc.localDescription.type) || 'none';
        window.__jawn_qt_probe = JSON.stringify(r);
        pc.close();
      })
      .catch(function (err) {
        var r = JSON.parse(window.__jawn_qt_probe);
        r.offer = 'error: ' + err;
        window.__jawn_qt_probe = JSON.stringify(r);
      });
  } catch (err) {
    var r = JSON.parse(window.__jawn_qt_probe);
    r.offer = 'error: ' + err;
    window.__jawn_qt_probe = JSON.stringify(r);
  }
})();
"""

_BLANK = "data:text/html,<html><body style='font-family:sans-serif'>JawnOS Qt probe</body></html>"

# The RTC sidecar's entry into the page (--call): poll briefly for the
# screening hook, which the Manager bundle defines as it loads, then ask it
# to join. The poll is the page's own timer so a slow bundle still lands.
_CALL_JOIN_JS = r"""
(function () {
  var tries = 0;
  var spec = %s;
  if (typeof spec === 'string' && spec.charAt(0) === '{') {
    try { spec = JSON.parse(spec); } catch (e) { }
  }
  var timer = setInterval(function () {
    tries++;
    if (spec && typeof spec === 'object' && window.jawnosJoinCall) {
      clearInterval(timer);
      try { window.jawnosJoinCall(spec); } catch (e) { }
    } else if (window.jawnosConnectMe) {
      clearInterval(timer);
      try { window.jawnosConnectMe(typeof spec === 'object' ? '' : spec); } catch (e) { }
    } else if (tries > 40) {
      clearInterval(timer);
    }
  }, 250);
})();
"""


def _probe_url():
    """A file:// page for --probe: the bridge needs a real origin.

    A data: URL is an opaque origin, so QWebChannel's transport is absent:
    bridge/ping report false even on a healthy engine (seen on Arch's Qt 6.12).
    A tiny local file gives the probe a normal origin and the full result.
    """
    import tempfile
    path = os.path.join(tempfile.gettempdir(), "jawnos-qt-probe.html")
    try:
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("<!doctype html><html><body>JawnOS Qt probe</body></html>")
        return "file://" + path
    except OSError:
        return _BLANK


def _probe(page, app, qt):
    """Print the probe JSON and exit 0 when the engine has WebRTC."""
    QTimer = qt["QTimer"]
    state = {"tries": 0}

    def finish(value):
        text = str(value or "")
        if not text:
            state["tries"] += 1
            if state["tries"] < 20:
                QTimer.singleShot(250, read)
                return
            print("qt-probe " + json.dumps({"error": "no result"}))
            app.exit(1)
            return
        try:
            data = json.loads(text)
        except Exception:
            data = {}
        # Let the asynchronous bridge ping land before reading the result.
        if data.get("bridge") and not data.get("ping") and state["tries"] < 20:
            state["tries"] += 1
            QTimer.singleShot(250, read)
            return
        # The ticket page mints the cookie and then redirects; probe the page
        # after it, not the ticket itself.
        if "/box_office/" in str(data.get("url") or ""):
            QTimer.singleShot(500, kick)
            return
        print("qt-probe " + text)
        # A data: URL is not a secure context, so getUserMedia is absent there
        # by design; WebRTC itself is the engine's property.
        ok = data.get("rtc") == "function"
        app.exit(0 if ok else 1)

    def read():
        page.runJavaScript("window.__jawn_qt_probe || ''", finish)

    def kick():
        page.runJavaScript(_PROBE_JS, lambda _value: QTimer.singleShot(250, read))

    return kick


# --------------------------------------------------------------------------
# the shell
# --------------------------------------------------------------------------

# The features Qt WebEngine asks a page for, and the house will grant. Only
# these names are allowed; everything else, and every other origin, is denied.
# The WebKitGTK view granted every feature type to the same hosts.
_HOUSE_PERMISSIONS = (
    # Microphone, camera, or both (the chat and the screening's Connect me).
    "MediaAudioCapture",
    "MediaVideoCapture",
    "MediaAudioVideoCapture",
    # Screen share (getDisplayMedia) in the Wardrobe, Jp and Studio apps.
    "DesktopVideoCapture",
    "DesktopAudioVideoCapture",
    # requestPointerLock in the remote control.
    "MouseLock",
    # navigator.clipboard and execCommand('copy') in the remote control,
    # folders, box office and chat apps.
    "ClipboardReadWrite",
    # new Notification(...) in the chat.
    "Notifications",
)

# Offered only on a machine with a real receiver; see gps.has_gps.
_GPS_PERMISSION = "Geolocation"


def _permission_host(origin):
    """The lower-case host of a request's origin (a QUrl, or a URL string)."""
    host = _qurl_host(origin)
    if host:
        return host
    try:
        return (urlparse(str(origin or "")).hostname or "").lower()
    except ValueError:
        return ""


def _feature_permission(page, qt, allowed_hosts, gps_on=False):
    """Grant this page the house's features, and only to the house's origins.

    Qt 6.8 moved web permissions from ``QWebEnginePage`` to
    ``QWebEnginePermission``; newer builds (Arch ships 6.12) have only the new
    signal. Keep the old path for a PySide6 older than that.

    ``allowed_hosts`` is the live set of loopback hosts plus the Manager's
    origin and each peer window's: the Manager view can also show a public
    page, which must not inherit the camera, the screen, the clipboard or a
    notification. A feature outside ``_HOUSE_PERMISSIONS`` is always denied.
    Geolocation is added only where ``gps.has_gps`` found a real receiver.
    """
    names = list(_HOUSE_PERMISSIONS)
    if gps_on:
        names.append(_GPS_PERMISSION)

    Permission = qt.get("QWebEnginePermission")
    if Permission is not None and hasattr(page, "permissionRequested"):
        enum = getattr(Permission, "PermissionType", None)
        if enum is None:
            enum = getattr(Permission, "Feature", Permission)
        granted = set()
        for name in names:
            value = getattr(enum, name, None)
            if value is not None:
                granted.add(value)

        def decide(permission):
            try:
                feature = permission.permissionType()
                if feature in granted and _permission_host(
                        permission.origin()) in allowed_hosts:
                    permission.grant()
                else:
                    permission.deny()
            except Exception:
                pass

        page.permissionRequested.connect(decide)
        return

    QWebEnginePage = qt["QWebEnginePage"]
    granted = set()
    for name in names:
        value = getattr(QWebEnginePage.Feature, name, None)
        if value is not None:
            granted.add(value)

    def decide_legacy(origin, feature):
        allow = feature in granted and _permission_host(origin) in allowed_hosts
        policy = (QWebEnginePage.PermissionPolicy.PermissionGrantedByUser
                  if allow else
                  QWebEnginePage.PermissionPolicy.PermissionDeniedByUser)
        page.setFeaturePermission(origin, feature, policy)

    page.featurePermissionRequested.connect(decide_legacy)


def _allow_screen_capture(page, qt, allowed_hosts):
    """Answer a page's ``getDisplayMedia`` with a screen or window.

    Qt keeps screen capture switched off until ``ScreenCaptureEnabled`` is set,
    and then hands the request to the app. ``QWebEngineDesktopMediaRequest``
    has no accept(): there is only a screen/window model to choose from. A page
    that sent ``screen_list`` first gets those rows instead of a selection, so
    its own select can name one; ``screen_want`` then selects that row for the
    next request. Without either message the first screen is chosen, so every
    existing caller keeps working. The request does not expose its origin, so
    the page's committed URI is checked against the same host allowlist as the
    permission handler.
    """
    try:
        page.settings().setAttribute(
            qt["QWebEngineSettings"].WebAttribute.ScreenCaptureEnabled, True)
    except Exception:
        pass

    try:
        from PySide6.QtCore import Qt
    except Exception:
        Qt = None

    def rows(model, kind):
        found = []
        try:
            for index in range(model.rowCount()):
                item = model.index(index, 0)
                label = model.data(item, Qt.ItemDataRole.DisplayRole)
                if isinstance(label, bytes):
                    label = label.decode('utf-8', 'replace')
                label = str(label).strip() if label is not None else ''
                if not label:
                    label = ('Screen ' if kind == 'screen' else 'Window ') + str(index + 1)
                found.append({
                    "id": (kind + ':' + str(index)),
                    "kind": kind,
                    "index": index,
                    "label": label,
                    "name": label,
                })
        except Exception:
            pass
        return found

    def send_list(request):
        payload = {"sources": rows(request.screensModel(), "screen")
                              + rows(request.windowsModel(), "window")}
        try:
            page.runJavaScript(
                "window.jawnosScreenSources && window.jawnosScreenSources(%s);"
                % json.dumps(payload))
        except Exception:
            pass

    def choose(model, select):
        if model is None or model.rowCount() < 1:
            return False
        select(model.index(0, 0))
        return True

    def choose_named(request, wanted, wanted_name=''):
        wanted = str(wanted or '')
        wanted_name = str(wanted_name or '').strip()
        # A remote recorder has a different list: the name the person chose is
        # the one thing both machines can agree on, so it wins over the index.
        if wanted_name:
            for kind, model, select in (
                    ("screen", request.screensModel(), request.selectScreen),
                    ("window", request.windowsModel(), request.selectWindow)):
                try:
                    for index in range(model.rowCount()):
                        item = model.index(index, 0)
                        label = model.data(item, Qt.ItemDataRole.DisplayRole)
                        if label is not None and str(label).strip() == wanted_name:
                            select(item)
                            return True
                except Exception:
                    pass
        kind, _, index = wanted.partition(':')
        if kind in ("screen", "window") and index.isdigit():
            model = (request.screensModel() if kind == "screen"
                     else request.windowsModel())
            select = (request.selectScreen if kind == "screen"
                      else request.selectWindow)
            try:
                if int(index) < model.rowCount():
                    select(model.index(int(index), 0))
                    return True
            except Exception:
                pass
        # The model has display names only, so a page that kept the name
        # across a request can still find its row.
        for kind, model, select in (
                ("screen", request.screensModel(), request.selectScreen),
                ("window", request.windowsModel(), request.selectWindow)):
            try:
                for index in range(model.rowCount()):
                    item = model.index(index, 0)
                    label = model.data(item, Qt.ItemDataRole.DisplayRole)
                    if label is not None and str(label).strip() == wanted:
                        select(item)
                        return True
            except Exception:
                pass
        return False

    def handle(request):
        try:
            if _permission_host(page.url()) not in allowed_hosts:
                request.cancel()
                return
            # Every request can name its rows: a page that sent screen_list
            # gets them and waits, and a page that did not still has the list
            # if its message arrived late.
            send_list(request)
            mode = getattr(page, "_jawn_screen_mode", "")
            page._jawn_screen_mode = ""
            if mode == "list":
                # The page asked for the choices; hold the request open until
                # it cancels or names one.
                page._jawn_screen_request = request
                return
            if mode == "capture":
                wanted = getattr(page, "_jawn_screen_want", "")
                wanted_name = getattr(page, "_jawn_screen_want_name", "")
                page._jawn_screen_want = ""
                page._jawn_screen_want_name = ""
                if choose_named(request, wanted, wanted_name):
                    page._jawn_screen_request = None
                    return
            if choose(request.screensModel(), request.selectScreen):
                return
            # A session with no screen output may still offer windows; take
            # the first of those instead of failing the share outright.
            if not choose(request.windowsModel(), request.selectWindow):
                request.cancel()
        except Exception:
            try:
                request.cancel()
            except Exception:
                pass

    try:
        page.desktopMediaRequested.connect(handle)
    except Exception:
        pass


_native_icon_cache = {}


def _native_icon_data(name):
    """One desktop entry's icon, rendered through Qt's theme as a data URI."""
    if not name:
        return ""
    if name in _native_icon_cache:
        return _native_icon_cache[name]
    data = ""
    try:
        from PySide6.QtCore import QBuffer, QByteArray, QIODevice
        from PySide6.QtGui import QIcon
        kind, value = native_apps.icon_lookup_kind(name)
        if kind == "file":
            icon = QIcon(value)
        elif kind == "theme":
            icon = QIcon.fromTheme(value)
        else:
            icon = QIcon()
        if not icon.isNull():
            pixmap = icon.pixmap(32, 32)
            if not pixmap.isNull():
                blob = QByteArray()
                buf = QBuffer(blob)
                buf.open(QIODevice.OpenModeFlag.WriteOnly)
                pixmap.save(buf, "PNG")
                buf.close()
                data = "data:image/png;base64," + bytes(blob.toBase64()).decode("ascii")
    except Exception:
        data = ""
    _native_icon_cache[name] = data
    return data


def _allow_clipboard(page, qt):
    """Turn on the clipboard attribute the Manager's apps use.

    ``JavascriptCanAccessClipboard`` is off by default. It is not the origin
    check: a page's read/write still goes through the permission handler's
    ``ClipboardReadWrite`` grant, which is limited to the house's hosts.
    """
    try:
        page.settings().setAttribute(
            qt["QWebEngineSettings"].WebAttribute.JavascriptCanAccessClipboard,
            True)
    except Exception:
        pass


def open_external(uri):
    """Hand a known desktop scheme to the OS; never file: or javascript:.

    The Manager links to ``mailto:``, ``tel:`` and friends. Qt WebEngine asks
    no one about a scheme it cannot render, so the page's request is answered
    here; the allowlist is the same one Browse uses.
    """
    try:
        scheme = (urlparse(str(uri or "")).scheme or "").lower()
    except ValueError:
        return False
    if scheme not in EXTERNAL_SCHEMES:
        return False
    from PySide6.QtCore import QUrl
    from PySide6.QtGui import QDesktopServices

    try:
        return bool(QDesktopServices.openUrl(QUrl(uri)))
    except Exception:
        return False


def _install_downloads(profile, parent, tray_holder):
    """Ask where to save a download, accept it, and report it through the tray.

    Qt cancels a download when nothing answers the profile's
    ``downloadRequested``, and the Manager downloads things (an email
    attachment, a file, a store receipt). The handler is connected once to the
    shared named profile, so the Manager view and every peer Manager window
    opened from it inherit it. Browse keeps its own handler and profile.

    There is no progress bar in the Manager view, so the tray reports the
    start, the end and a failure; ``active`` holds the item until it finishes,
    as Qt does not keep the Python object alive across the signals.
    """
    from PySide6.QtCore import QStandardPaths
    from PySide6.QtWidgets import QFileDialog, QSystemTrayIcon

    try:
        from PySide6.QtWebEngineCore import QWebEngineDownloadRequest as Download
    except Exception:  # Qt 5's name for the same object
        try:
            from PySide6.QtWebEngineCore import QWebEngineDownloadItem as Download
        except Exception:
            Download = None
    enum = getattr(Download, "DownloadState", None) if Download is not None else None
    completed = getattr(enum, "DownloadCompleted", None) if enum is not None else None
    active = set()

    def note(title, body):
        tray = tray_holder.get("tray")
        if tray is None:
            return
        try:
            tray.showMessage(title, body,
                             QSystemTrayIcon.MessageIcon.Information, 6000)
        except Exception:
            pass

    def changed(item, state):
        if completed is not None and state == completed:
            name = "the file"
            try:
                name = item.downloadFileName() or name
            except Exception:
                pass
            note("Downloaded", name)
        else:
            reason = "the download did not finish"
            try:
                reason = item.interruptReasonString() or reason
            except Exception:
                pass
            note("Download failed", reason)
        active.discard(item)

    def started(item):
        suggested = (item.suggestedFileName() or "download").strip() or "download"
        folder = QStandardPaths.writableLocation(
            QStandardPaths.StandardLocation.DownloadLocation)
        if not folder:
            folder = os.path.expanduser("~")
        path, _selected = QFileDialog.getSaveFileName(
            parent, "Save download", os.path.join(folder, suggested))
        if not path:
            try:
                item.cancel()
            except Exception:
                pass
            return
        try:
            item.setDownloadDirectory(os.path.dirname(path) or folder)
            item.setDownloadFileName(os.path.basename(path))
            item.stateChanged.connect(lambda state: changed(item, state))
            item.accept()
        except Exception:
            return
        active.add(item)
        note("Downloading", os.path.basename(path))

    try:
        profile.downloadRequested.connect(started)
    except Exception:
        pass


def _install_notifications(profile, qt, allowed_hosts, tray):
    """Show a page's ``new Notification`` through the tray.

    Qt WebEngine has no default notification presenter -- without one the
    Manager's chat notifications are dropped silently -- and the engine only
    reports them through ``QWebEngineProfile.setNotificationPresenter``. The
    tray icon the shell already keeps is the presenter; when the shell was
    asked to run without one (or the desktop has no tray), a small one is
    created on demand, because a message needs an icon to come from.

    ``tray`` is a one-slot holder: main() creates the real tray after the
    profile, so the presenter reads it when a notification arrives.
    """
    from PySide6.QtGui import QIcon
    from PySide6.QtWidgets import QSystemTrayIcon

    hidden = {"tray": None}

    def presenter(notification):
        try:
            if _permission_host(notification.origin()) not in allowed_hosts:
                return
            title = notification.title() or "JawnOS"
            body = notification.message() or ""
        except Exception:
            return
        icon = tray.get("tray")
        if icon is None:
            icon = hidden["tray"]
            if icon is None:
                path = os.path.join(DESKTOP_DIR, "icons", "jawnos.png")
                mark = (QIcon(path) if os.path.exists(path)
                        else QIcon.fromTheme("jawnos"))
                icon = QSystemTrayIcon(mark, profile)
                icon.setToolTip("JawnOS")
                icon.show()
                hidden["tray"] = icon
        try:
            icon.showMessage(title, body,
                             QSystemTrayIcon.MessageIcon.Information, 8000)
        except Exception:
            pass
        # Tell the engine it was presented, and let it forget the notification
        # once the message's lifetime is over.
        try:
            notification.show()
        except Exception:
            pass
        try:
            qt["QTimer"].singleShot(8000, notification.close)
        except Exception:
            pass

    try:
        profile.setNotificationPresenter(presenter)
    except Exception:
        pass


def _allow_fullscreen(page, window, qt, restore=None):
    """Let a page's video fill the screen.

    Qt WebEngine keeps the Fullscreen API switched off until
    ``FullScreenSupportEnabled`` is set, and then drops a request the app does
    not accept. The WebKitGTK view this shell replaced did both, so a player's
    fullscreen worked; without the attribute ``fullScreenRequested`` never
    fires and the picture stays inside its box.

    ``restore`` puts the window back the way it was when the video leaves
    fullscreen; without one it returns to a normal window.
    """
    try:
        page.settings().setAttribute(
            qt["QWebEngineSettings"].WebAttribute.FullScreenSupportEnabled,
            True)
    except Exception:
        pass

    was_maximized = {"on": False}

    def handle(request):
        try:
            on = bool(request.toggleOn())
            request.accept()
        except Exception:
            return
        if on:
            was_maximized["on"] = bool(window.isMaximized())
            window.showFullScreen()
        elif restore is not None:
            restore()
        elif was_maximized["on"]:
            window.showMaximized()
        else:
            window.showNormal()

    try:
        page.fullScreenRequested.connect(handle)
    except Exception:
        pass


def _launch_browse(url, manager_base, mode="browse", app="", uuid=""):
    """Start the native Browse window for a URL the Manager does not own.

    One launcher invocation for both callers: the page's ``browse`` bridge
    action and an outside link opened by ``window.open``/``target=_blank``.
    Browse has its own profile and no session, which is exactly why a
    same-origin Manager URL must never come through here.

    ``spawn_detached`` returns at once, so the GUI thread keeps painting. A
    missing launcher raises for the bridge action's reply.
    """
    launcher = bridge.browse_launcher()
    if not launcher:
        raise ValueError("no browse launcher")
    argv = launcher + [
        "--manager", manager_base or "",
        "--url", url,
        "--mode", mode,
        "--app", app,
        "--uuid", uuid,
    ]
    spawn_detached(
        argv, DESKTOP_DIR,
        os.path.join(state_dir(), "browse.log"))


def _fill_screen(app, view):
    """Size the window to the screen before asking for fullscreen.

    Nothing on the controller's panel is a window manager, so the fullscreen
    request is addressed to nobody and the window keeps whatever size it was
    given - the 1100x820 fallback, which lays the launcher's four columns 1.25x
    wider than the 854x480 glass and shows three tiles and the top of a second
    row. Size it ourselves; a window manager that does honour the request
    overrides this.
    """
    try:
        screen = app.primaryScreen()
    except Exception:
        screen = None
    if screen is not None:
        view.resize(screen.size())
    view.showFullScreen()


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawnos-qt",
        description="JawnOS in a Qt WebEngine (Chromium) view")
    parser.add_argument("--url", help="load this URL instead of the stored ticket/manager")
    parser.add_argument("--probe", action="store_true",
                        help="print WebRTC/media/bridge support and exit")
    parser.add_argument("--webview", action="store_true",
                        help="(default) open the JawnOS view")
    parser.add_argument("--tray", action="store_true",
                        help="(default) keep a status-tray icon")
    parser.add_argument("--no-tray", action="store_true",
                        help="no status-tray icon; closing the window quits")
    parser.add_argument("--no-start", action="store_true",
                        help="do not start jawn when the view opens")
    parser.add_argument("--panel", action="store_true",
                        help="open the control panel")
    parser.add_argument("--call", metavar="HANDLE",
                        help="after loading, ask the page to join the call "
                             "(the RTC sidecar's entry; see bridge.sidecar_argv)")
    args = parser.parse_args(argv)

    # One desktop window per user: claim the control socket before Qt starts
    # (the listening socket is the mutex). A second launch hands the running
    # window a focus request over it and exits, instead of putting up a
    # duplicate Manager view on the same profile. --probe and the --call
    # sidecar are one-off windows and never join it (see single_instance).
    control_listener = None
    control_path = single_instance.control_socket_path()
    if not args.probe and not args.call and single_instance.single_instance_enabled():
        control_listener = single_instance.control_listen(control_path)
        if control_listener is None:
            forwarded = single_instance.forward_focus(control_path)
            if isinstance(forwarded, dict) and forwarded.get("ok"):
                return 0
            if isinstance(forwarded, dict):
                sys.stderr.write(
                    "jawnos-qt: %s\n" % (forwarded.get("error")
                                           or "the running window could not be focused"))
                return 1
            # No answer: the winner may still be starting (its socket is
            # bound but its GUI pump is not up yet), or it died leaving the
            # socket stale. Try the claim once more; only a process that
            # still cannot claim proceeds, so a wedged winner cannot brick
            # every later launch.
            control_listener = single_instance.control_listen(control_path)

    # Before QApplication: Qt WebEngine reads the VA-API driver and the Chromium
    # flags when it initialises. The GPU flags go first so the Wayland ozone hint
    # is appended to the same string. remote_ice turns off Chromium's mDNS hiding
    # of host ICE candidates: the remote screen's agent rejects a `.local`
    # candidate, so the viewer could not connect from this view without it.
    gpu.prepare_env(remote_ice=True)
    prepare_wayland_env()
    # The GTK companion reads AT-SPI to avoid clickable controls; force Qt's
    # accessibility bridge on Linux so buttons and tabs expose their bounds.
    if sys.platform.startswith("linux"):
        os.environ.setdefault("QT_LINUX_ACCESSIBILITY_ALWAYS_ON", "1")

    try:
        from PySide6.QtCore import (
            QEvent,
            QObject,
            QPoint,
            QPointF,
            QTimer,
            QUrl,
            Qt,
            Signal,
            Slot,
        )
        from PySide6.QtGui import QGuiApplication, QIcon, QMouseEvent
        from PySide6.QtGui import QColor, QPainter, QPen
        from PySide6.QtWidgets import (
            QApplication,
            QDialog,
            QMenu,
            QPlainTextEdit,
            QSystemTrayIcon,
            QVBoxLayout,
            QWidget,
        )
        from PySide6.QtWebEngineCore import (
            QWebEnginePage,
            QWebEngineProfile,
            QWebEngineScript,
            QWebEngineSettings,
        )
        from PySide6.QtWebEngineWidgets import QWebEngineView
        try:
            from PySide6.QtWebEngineCore import QWebEnginePermission
        except Exception:
            QWebEnginePermission = None
        try:
            from PySide6.QtWebChannel import QWebChannel
        except Exception:
            QWebChannel = None
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write(
            "jawnos-qt needs PySide6 with Qt WebEngine "
            "(Arch: pyside6 qt6-webengine; Debian: python3-pyside6.qtwebenginewidgets): %s\n"
            % exc)
        return 2

    qt = {
        "QTimer": QTimer,
        "QWebEnginePage": QWebEnginePage,
        "QWebEngineProfile": QWebEngineProfile,
        "QWebEngineSettings": QWebEngineSettings,
        "QWebEngineView": QWebEngineView,
        "QWebEnginePermission": QWebEnginePermission,
    }

    try:
        from .qt_panel import ControlPanel
    except Exception:
        ControlPanel = None

    app = QApplication([sys.argv[0]])
    app.setApplicationName("JawnOS")
    app.setApplicationDisplayName("JawnOS")
    app.setOrganizationName("JawnOS")
    # Wayland derives app_id from the executable name unless the desktop file is
    # named. Running through `python3 jawnos-desktop` would otherwise present as
    # "python3": Sway's fullscreen rule and the taskbar/icon no longer match.
    # `jawnos` is the installed desktop entry (jawnos.desktop); the live image's
    # window rule accepts both spellings.
    try:
        app.setDesktopFileName("jawnos")
    except Exception:
        pass

    store = profile_dir()
    os.makedirs(os.path.join(store, "storage"), exist_ok=True)
    os.makedirs(os.path.join(store, "cache"), exist_ok=True)
    profile = QWebEngineProfile("jawnos", app)
    profile.setPersistentStoragePath(os.path.join(store, "storage"))
    profile.setCachePath(os.path.join(store, "cache"))
    profile.setPersistentCookiesPolicy(
        QWebEngineProfile.PersistentCookiesPolicy.ForcePersistentCookies)

    # Chromium's scroll animator is off unless it is asked for, so a wheel or
    # trackpad scroll steps instead of gliding, and a flick stops dead rather
    # than coasting. This is Qt's counterpart of the old WebKitGTK
    # ``enable-smooth-scrolling``. Profile settings are the ones every page
    # created from this profile starts with, so the Manager view and each peer
    # machine window opened from it get the same feel; Browse sets the same
    # attribute on each of its own views.
    try:
        profile.settings().setAttribute(
            QWebEngineSettings.WebAttribute.ScrollAnimatorEnabled, True)
    except Exception:
        pass

    settings = core.load_settings()
    # The floating Jawn belongs to this app session: he goes away when the
    # window does. A probe or the RTC sidecar is not a desktop session.
    if not args.probe and not args.call:
        companion.session_start(os.getpid())
    # The certificate anchors live under this tree; record it before any
    # page exists so every certificate signal can consult them.
    trust.set_tree(settings.get("jawn_dir"))

    # The origins the house's permissions and screen sharing are granted to:
    # loopback, plus the Manager's host (added once the ticket gives it) and
    # every peer window's. One live set is shared by each page's permission
    # handler, its screen-capture handler and the notification presenter.
    allowed_hosts = set(LOOPBACK_HOSTS)
    gps_on = gps.has_gps(settings.get("jawn_dir"))
    # The real tray is made later in main(); the presenter reads this slot
    # when a notification arrives.
    tray_holder = {"tray": None}
    _install_notifications(profile, qt, allowed_hosts, tray_holder)
    # Filled once the Manager's window plumbing below exists; a page only asks
    # for a new window after it has loaded something, which is later still.
    new_window_handler = {"open": None}
    # Live native video children, one per window. They are child widgets, so the
    # top-level sweep in _close_shell_pages cannot see them; each window
    # registers a teardown here so the child is forgotten before the profile is
    # released (a QWebEnginePage must not outlive its QWebEngineProfile).
    video_embeds = {"teardowns": []}
    # Native GStreamer picture windows for the composite experiment. They are
    # top-level widgets, so the top-level sweep cannot see them; the same
    # registry drains them before the profile and the pages are released.
    video_native_hosts = {"teardowns": []}
    # Set just before the shell tears its pages down. A renderer that exits
    # during the sweep must not schedule a reload against a page being deleted.
    closing = {"now": False}

    class JawnView(QWebEngineView):
        """The view, and the window state also kept in desktop.json."""

        def __init__(self, shell_settings, save_state):
            super().__init__()
            self._shell_settings = shell_settings
            self._save_state_enabled = save_state
            self._tray = None
            self._geometry_timer = None
            # Native update poll (see _poll_for_update): the page's own
            # sockets are the usual revision path, but a hidden page may
            # not run them.
            self._update_poll = QTimer(self)
            self._update_poll.timeout.connect(self._poll_for_update)
            self._update_poll.start(30000)

        def _poll_for_update(self):
            """Ask the page to check /manager/health for a new build.

            Native timer, so it fires even when the view is hidden and the
            page's own timers are asleep; the page reuses
            jawnosRevisionArrived, which on this shell (jawnos_desktop_app)
            can only raise the pill -- never a background reload that
            takes the glass. No-ops on pages without the manager bundle.
            """
            try:
                self.page().runJavaScript(
                    "(window.jawnosNativeHealthCheck||function(){})();")
            except Exception:
                pass

        def _shell_geometry_changed(self):
            """Tell the page its window moved or resized, at most every 80 ms.

            Super+Left/Right is the window manager moving this whole window;
            the page gets no DOM move event, so the floating Jawn's layout
            would wait for its heartbeat. This is the missing notification.
            """
            if self._geometry_timer is None:
                self._geometry_timer = QTimer(self)
                self._geometry_timer.setSingleShot(True)
                self._geometry_timer.timeout.connect(self._notify_geometry)
            self._geometry_timer.start(80)

        def _notify_geometry(self):
            try:
                self.page().runJavaScript(
                    "(window.jawnosShellGeometryChanged||function(){})();")
            except Exception:
                pass

        def moveEvent(self, event):
            super().moveEvent(event)
            self._shell_geometry_changed()

        def resizeEvent(self, event):
            super().resizeEvent(event)
            self._shell_geometry_changed()

        def _save_state(self):
            if not self._save_state_enabled:
                return
            state = dict(self._shell_settings)
            state["fullscreen"] = bool(self.isFullScreen())
            state["maximized"] = bool(self.isMaximized())
            if not state["fullscreen"] and not state["maximized"]:
                state["window_width"] = self.width()
                state["window_height"] = self.height()
                state["window_x"] = self.x()
                state["window_y"] = self.y()
            try:
                core.save_settings(state)
            except Exception:
                pass

        def closeEvent(self, event):
            self._save_state()
            # With a tray, closing hides the window and leaves the app (and
            # jawn) running; the tray's Quit items are the way out.
            if self._tray is not None and self._tray.isVisible():
                self.hide()
                event.ignore()
                return
            # Closing the last window is a quit: take the floating Jawn with
            # it now, even if a hidden engine window keeps the event loop up
            # for a moment longer.
            companion.session_stop()
            super().closeEvent(event)

        def keyPressEvent(self, event):
            if event.key() == Qt.Key.Key_F11:
                # The way out of a remote-control hold. The page handles the same
                # combo when it can see it; this catches the case where the page
                # is wedged (or the shell swallowed the key) and still gives the
                # pointer and keyboard back. Only the unmodified F11 toggles
                # fullscreen.
                modifiers = event.modifiers()
                if (modifiers & Qt.KeyboardModifier.ControlModifier) and (modifiers & Qt.KeyboardModifier.MetaModifier):
                    self.page().runJavaScript("(window.jawnosRemoteInputForceRelease || function () {})();")
                    return
                self._toggle_fullscreen()
                return
            if event.key() == Qt.Key.Key_F5:
                # a page left wedged by a reload mid-action (an update restarts
                # jawn and the shell reloads the view) comes back with F5; the
                # only other way out was quitting the app and starting again
                self.reload()
                return
            super().keyPressEvent(event)

        def _toggle_fullscreen(self):
            if self.isFullScreen():
                if self._shell_settings.get("maximized"):
                    self.showMaximized()
                else:
                    self.showNormal()
            else:
                self.showFullScreen()

    class JawnPage(QWebEnginePage):
        """A Manager page: it opens windows and hands outside links away.

        Qt drops a ``window.open``/``target=_blank`` whose page returns no
        window, and the WebKitGTK view this shell replaced opened one by
        default. ``on_new_window`` decides: a same-origin Manager URL opens a
        new top-level view on the shared profile (the session cookie comes
        along), an outside http(s) address goes to Browse, a desktop scheme
        goes to the OS, and anything else is dropped.

        Qt 6.2+ reports the popup through ``newWindowRequested`` with its URL
        in hand, so nothing is loaded here -- the callback loads a Manager
        URL itself and the engine's request is simply not accepted. An older
        binding calls ``createWindow`` first and only then loads the URL into
        the page it returned; that page is marked ``popup`` and classifies its
        first navigation in ``acceptNavigationRequest``.
        """

        def __init__(self, profile_obj, parent=None, on_new_window=None,
                     popup=False):
            super().__init__(profile_obj, parent)
            self._on_new_window = on_new_window
            self._popup = bool(popup)
            self._popup_spent = False
            self._signal_ok = False
            if on_new_window is not None and hasattr(self, "newWindowRequested"):
                try:
                    self.newWindowRequested.connect(self._requested_window)
                    self._signal_ok = True
                except Exception:
                    self._signal_ok = False
            self._renderer_deaths = []
            if hasattr(self, "renderProcessTerminated"):
                try:
                    self.renderProcessTerminated.connect(
                        self._renderer_terminated)
                except Exception:
                    pass

        def javaScriptConsoleMessage(self, level, message, line_number, source_id):
            """Route the Music overlay's ``jawnos-mse:`` lines to the state log.

            Qt WebEngine's console otherwise only reaches the app's stderr, which
            is a noisy place to read a night's bounds audit. The Music overlay
            writes the buffered span, queue depth/bytes and reset/drop counters
            under this prefix; keep those lines in ``mse.log`` beside the other
            state logs and leave every other console message to Qt.
            """
            text = str(message or "")
            if text.startswith("jawnos-mse:"):
                try:
                    path = os.path.join(state_dir(), "mse.log")
                    with open(path, "a", encoding="utf-8") as fh:
                        fh.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), text))
                except Exception:
                    pass
                try:
                    sys.stderr.write(text + "\n")
                except Exception:
                    pass
                return
            try:
                super().javaScriptConsoleMessage(
                    level, message, line_number, source_id)
            except Exception:
                pass

        def _requested_window(self, request):
            try:
                url = request.requestedUrl().toString()
            except Exception:
                return
            try:
                self._on_new_window(url)
            except Exception:
                pass

        def _close_native_video(self):
            """Tear the native picture down on the renderer-reload path.

            A dead renderer has no page to move or hide the overlay; waiting
            for loadStarted leaves a black top-level window over the shell
            until the reload navigates. Close it before scheduling the reload.
            """
            teardown = getattr(self, "_jawn_video_native_teardown", None)
            if teardown is None:
                return
            try:
                teardown()
            except Exception:
                pass

        def _renderer_terminated(self, status, exit_code):
            """Reload after the page's renderer is killed or traps.

            The renderer is its own Chromium process: earlyoom can SIGTERM it
            under memory pressure and a Blink CHECK can trap it (int3/SIGTRAP).
            The page and this process survive, but the view keeps its black
            ground until a navigation asks for a new renderer (2026-12-11).
            A page that kills every renderer must not reload in a tight loop,
            so more than RENDER_RESTART_MAX deaths inside
            RENDER_RESTART_WINDOW_S back off to RENDER_RESTART_BACKOFF_MS.
            """
            if closing.get("now"):
                return
            try:
                if (status == QWebEnginePage.RenderProcessTerminationStatus
                        .NormalTerminationStatus):
                    return
            except Exception:
                pass
            self._close_native_video()
            now = time.monotonic()
            self._renderer_deaths = [
                at for at in self._renderer_deaths
                if now - at < RENDER_RESTART_WINDOW_S]
            self._renderer_deaths.append(now)
            delay = RENDER_RESTART_DELAY_MS
            if len(self._renderer_deaths) > RENDER_RESTART_MAX:
                delay = RENDER_RESTART_BACKOFF_MS
            try:
                sys.stderr.write(
                    "jawnos-qt: renderer terminated (status=%s, exit=%s); "
                    "reloading in %d ms\n" % (status, exit_code, delay))
            except Exception:
                pass
            QTimer.singleShot(delay, self._reload_after_termination)

        def _reload_after_termination(self):
            if closing.get("now"):
                return
            try:
                # QWebEnginePage has no reload() in this PySide6 binding (the
                # view does); the page's own action is the spelling that also
                # works for a popup whose parent is not a view.
                self.triggerAction(QWebEnginePage.WebAction.Reload)
            except Exception as exc:  # the page went between signal and timer
                sys.stderr.write(
                    "jawnos-qt: reload after renderer termination failed: %s\n"
                    % exc)

        def createWindow(self, window_type):
            # Old bindings only: the engine loads the URL into the page this
            # returns, so give it an empty one that classifies its first load.
            if self._on_new_window is None or self._signal_ok:
                return None
            try:
                return self._on_new_window(None, self)
            except Exception:
                return None

        def acceptNavigationRequest(self, url, nav_type, is_main_frame):
            try:
                uri = url.toString()
                scheme = (url.scheme() or "").lower()
            except Exception:
                return True
            # A mailto:/tel: link is not a page: hand it to the desktop and
            # cancel the navigation. http(s) is left alone -- the Manager is a
            # single-page app and must keep navigating its own routes.
            if is_main_frame and scheme in EXTERNAL_SCHEMES:
                open_external(uri)
                if self._popup:
                    self._popup_spent = True
                    win = self.parent()
                    try:
                        if win is not None:
                            win.close()
                    except Exception:
                        pass
                return False
            if self._popup and not self._popup_spent and is_main_frame:
                self._popup_spent = True
                if self._on_new_window is None:
                    return True
                try:
                    return self._on_new_window(uri, self) is self
                except Exception:
                    return True
            return True

    def dispatch_new_window(url, pending=None):
        # The main page exists before the Manager's own window plumbing is
        # defined; the slot is filled as soon as it is (before any load).
        handler = new_window_handler.get("open")
        if handler is None:
            return None
        return handler(url, pending)

    view = JawnView(settings, not args.probe)
    page = JawnPage(profile, view, on_new_window=dispatch_new_window)
    host_backdrop = (not args.probe) and bool(compositor_ipc.available())
    # The Qt-shell half of the native coordinator handoff (B1 step 3): when the
    # compositor session will run the native coordinator bar (session-services
    # launches it under the same native_coordinator.evaluate gate), the
    # coordinator page withdraws its HTML taskbar so the native bar is the only
    # coordinator chrome. The page stays alive for the socket, app key and
    # page_windows reporting; Slice 5/6 kills the WebEngine page.
    host_native_coordinator = False
    if host_backdrop:
        try:
            host_native_coordinator = bool(native_coordinator.evaluate(
                os.environ,
                compositor_available=True,
                page_surfaces=bool(compositor_ipc.supports_page_surfaces()),
            ).get("enabled"))
        except Exception:
            host_native_coordinator = False
    view.setPage(page)
    black_page(page, view)
    if host_backdrop:
        transparent_page(page, view)
    view.setWindowTitle("JawnOS")
    icon_path = os.path.join(DESKTOP_DIR, "icons", "jawnos.png")
    if os.path.exists(icon_path):
        view.setWindowIcon(QIcon(icon_path))
    width = int(settings.get("window_width") or 0)
    height = int(settings.get("window_height") or 0)
    if width >= 400 and height >= 300:
        view.resize(width, height)
    else:
        view.resize(1100, 820)
    left, top = settings.get("window_x"), settings.get("window_y")
    if isinstance(left, int) and isinstance(top, int):
        view.move(left, top)

    page.certificateError.connect(trust.accept_certificate)
    _feature_permission(page, qt, allowed_hosts, gps_on)
    _allow_screen_capture(page, qt, allowed_hosts)
    _allow_clipboard(page, qt)
    # Qt renders no passkey UX by itself (Qt 6.8+ hands the request over); a
    # binding without the signal simply keeps the old behaviour.
    try:
        webauthn.install_webauthn(page, view)
    except Exception:
        pass
    _install_downloads(profile, view, tray_holder)

    page_settings = page.settings()
    page_settings.setAttribute(
        QWebEngineSettings.WebAttribute.PlaybackRequiresUserGesture, False)
    # Qt's own error page is white; errorpage.py supplies a dark one instead.
    try:
        page_settings.setAttribute(
            QWebEngineSettings.WebAttribute.ErrorPageEnabled, False)
    except Exception:
        pass

    # ---- keep the screen awake while media plays ---------------------------
    media = {"audio": False, "video": False}
    engine_audio = {"on": False}
    try:
        from . import keepawake
        inhibitor = keepawake.ScreensaverInhibitor()
    except Exception:
        inhibitor = None

    def reconcile_media():
        if inhibitor is None:
            return
        if media["audio"] or media["video"] or engine_audio["on"]:
            inhibitor.inhibit("media playing")
        else:
            inhibitor.uninhibit()

    try:
        page.recentlyAudibleChanged.connect(
            lambda on: (engine_audio.__setitem__("on", bool(on)),
                        reconcile_media()))
    except Exception:
        pass
    app.aboutToQuit.connect(lambda: inhibitor and inhibitor.uninhibit())

    # ---- the page <-> app bridge ------------------------------------------
    windows = []
    channel_js = _webchannel_js()
    admin_opener = {"open": None}

    def manager_window(win, page_obj, manager_override, title):
        """Wire a view and page as a Manager window on the shared profile.

        The one wiring for a peer machine's window and for a same-origin
        ``window.open``: black page, dark error page, the video's fullscreen,
        the house's permissions and screen share, and the app bridge. Nothing
        is loaded here, so the caller can either set the URL itself (the
        engine's own popup request is then dropped) or return the page to an
        older binding's ``createWindow``.
        """
        black_page(page_obj, win)
        _allow_fullscreen(page_obj, win, qt)
        try:
            page_obj.settings().setAttribute(
                QWebEngineSettings.WebAttribute.ErrorPageEnabled, False)
        except Exception:
            pass
        errorpage.watch(page_obj)
        win.setWindowTitle(title or "JawnOS Machine")
        win.resize(900, 700)
        page_obj.certificateError.connect(trust.accept_certificate)
        peer_host = (urlparse(manager_override).hostname or "").lower()
        # A peer's Manager is a house origin too, so its host joins the shared
        # allowlist before this page loads anything.
        if peer_host:
            allowed_hosts.add(peer_host)
        _feature_permission(page_obj, qt, allowed_hosts, gps_on)
        _allow_screen_capture(page_obj, qt, allowed_hosts)
        _allow_clipboard(page_obj, qt)
        try:
            webauthn.install_webauthn(page_obj, win)
        except Exception:
            pass
        install_bridge(
            page_obj, win,
            peer_host,
            manager_override,
            # Only this box's primary Manager origin is allowed to reach the
            # local native picture; a window opened on another loopback port
            # carries that other origin and the gate refuses it.
            native_origin=url_origin(manager_base),
            native_local=bool(manager) and local_manager_url(manager_override, host))

    def open_manager_window(url, manager_override, title):
        win = JawnView(settings, save_state=False)
        other = JawnPage(profile, win, on_new_window=open_new_window)
        win.setPage(other)
        manager_window(win, other, manager_override, title)
        win.setUrl(QUrl(url))
        win.show()
        windows.append(win)

        def _forget(*_):
            try:
                windows.remove(win)
            except ValueError:
                pass

        win.destroyed.connect(_forget)
        return other

    def manager_origin(url):
        """The scheme://host[:port] a Manager URL belongs to, for its bridge."""
        parsed = urlparse(url)
        if parsed.scheme in ("http", "https") and parsed.netloc:
            return "%s://%s" % (parsed.scheme, parsed.netloc)
        return manager_base

    def make_popup_page():
        """A hidden Manager window for an older binding's createWindow.

        The engine loads the requested URL into this page after returning; its
        first main-frame navigation is classified in ``JawnPage``, which shows
        the window for a Manager URL and closes it for anything else.
        """
        win = JawnView(settings, save_state=False)
        other = JawnPage(profile, win, on_new_window=open_new_window, popup=True)
        win.setPage(other)
        black_page(other, win)
        win.setWindowTitle("JawnOS")
        win.resize(900, 700)
        return other

    def open_new_window(url, pending=None):
        """Place a ``window.open``/``target=_blank`` URL, or drop it.

        ``pending`` is the page an older binding's ``createWindow`` already
        created (and is about to load ``url`` into); it is adopted for a
        Manager URL and closed otherwise. With the newer signal there is no
        pending page: a Manager URL gets a window of its own here, and the
        engine request that carried it is not accepted (it never loads), so a
        popup cannot load twice. Returns the page the engine may load into, or
        None once Browse or the desktop took the URL.
        """
        if url is None:
            return make_popup_page()
        kind = classify_new_window(url, host or "", allowed_hosts)
        if os.environ.get("JAWNOS_QT_DEBUG"):
            sys.stderr.write("qt-new-window kind=%s url=%s\n" % (kind, url))
        win = pending.parent() if pending is not None else None
        if kind == "manager":
            if pending is not None:
                if win is not None:
                    manager_window(win, pending, manager_origin(url), "JawnOS")
                    win.show()
                return pending
            open_manager_window(url, manager_origin(url), "JawnOS")
            return None
        if kind == "browse":
            try:
                _launch_browse(url, manager_base)
            except Exception:
                pass
        elif kind == "external":
            open_external(url)
        if win is not None:
            try:
                win.close()
            except Exception:
                pass
        return None

    # ---- the native video child -------------------------------------------
    # One QWebEngineView child per window, on the SAME `jawnos` profile (the
    # session cookie must ride along), showing one <video> loaded from /play.
    # The page sends getBoundingClientRect(); the child is positioned in the
    # main view's own widget coordinates, which is where a child widget's
    # geometry lives. bridge.video_embed_rect maps CSS px to DIP using the
    # view's zoom factor (dpr does not scale: DIP already carries the ratio).
    def _video_embed_hide(state):
        """Forget and destroy the child, page first, before anything else."""
        child = state.get("view")
        child_page = state.get("page")
        state["view"] = None
        state["page"] = None
        if child is None and child_page is None:
            return
        if child is not None:
            try:
                child.hide()
            except Exception:
                pass
        if child_page is not None:
            try:
                child_page.deleteLater()
            except Exception:
                pass
        if child is not None:
            try:
                child.deleteLater()
            except Exception:
                pass

    def _video_embed_place(state, view_obj, rect):
        """Put the child on the rect, in the main view's widget coordinates."""
        child = state.get("view")
        if child is None:
            return False
        x, y, width, height = rect
        try:
            child.setGeometry(x, y, width, height)
            child.raise_()
        except Exception:
            return False
        return True

    def _video_embed_show(state, view_obj, src, rect):
        """Create (or replace) the single child view and load its tiny page."""
        _video_embed_hide(state)
        page_html = bridge.video_embed_html(src)
        if not page_html:
            return {"ok": False, "error": "bad src"}
        child = None
        child_page = None
        try:
            # A plain QWebEnginePage, not JawnPage: the child opens no windows
            # and gets no app bridge. It shares the one profile.
            child = QWebEngineView(view_obj)
            child_page = QWebEnginePage(profile, child)
            child.setPage(child_page)
            try:
                child_page.settings().setAttribute(
                    QWebEngineSettings.WebAttribute
                    .PlaybackRequiresUserGesture, False)
            except Exception:
                pass
            child_page.setHtml(page_html, QUrl(state.get("base") or ""))
        except Exception:
            _video_embed_hide({"view": child, "page": child_page})
            return {"ok": False, "error": "unavailable"}
        state["view"] = child
        state["page"] = child_page
        if not _video_embed_place(state, view_obj, rect):
            _video_embed_hide(state)
            return {"ok": False, "error": "unavailable"}
        try:
            child.show()
            child.raise_()
        except Exception:
            _video_embed_hide(state)
            return {"ok": False, "error": "unavailable"}
        return {"ok": True}

    gaze_overlay = {"widget": None, "screen": None}

    class GazeOverlay(QWidget):
        """A frameless, click-through ring drawn above every window."""

        SIZE = 48

        def __init__(self, screen):
            flags = (Qt.WindowType.FramelessWindowHint
                     | Qt.WindowType.WindowStaysOnTopHint
                     | Qt.WindowType.WindowTransparentForInput
                     | Qt.WindowType.WindowDoesNotAcceptFocus
                     | Qt.WindowType.Tool)
            super().__init__(None, flags)
            self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
            self.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating, True)
            self.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents, True)
            self.setFocusPolicy(Qt.FocusPolicy.NoFocus)
            self._screen = screen
            self._locked = False
            self._dwell = 0.0
            self._drag = False
            self._edge = ""
            self.resize(self.SIZE, self.SIZE)

        def set_gaze(self, nx, ny, locked=False, dwell=0.0, edge="", drag=False):
            geo = self._screen.geometry()
            x = geo.x() + int(round(nx * geo.width()))
            y = geo.y() + int(round(ny * geo.height()))
            self._locked = bool(locked)
            try:
                self._dwell = max(0.0, min(1.0, float(dwell or 0.0)))
            except (TypeError, ValueError):
                self._dwell = 0.0
            self._drag = bool(drag)
            self._edge = str(edge or "")
            self.move(x - self.SIZE // 2, y - self.SIZE // 2)
            self.update()

        def paintEvent(self, event):
            p = QPainter(self)
            try:
                p.setRenderHint(QPainter.RenderHint.Antialiasing, True)
                cx = self.width() / 2.0
                cy = self.height() / 2.0
                radius = min(self.width(), self.height()) / 2.0 - 4
                if self._dwell > 0 and not self._locked:
                    p.setBrush(QColor(255, 204, 0, int(26 + 90 * self._dwell)))
                    p.setPen(Qt.PenStyle.NoPen)
                    p.drawEllipse(QPointF(cx, cy), radius, radius)
                p.setBrush(Qt.BrushStyle.NoBrush)
                p.setPen(QPen(QColor(0, 0, 0, 150), 4))
                p.drawEllipse(QPointF(cx, cy), radius, radius)
                color = QColor(154, 154, 154) if self._locked else QColor(255, 204, 0)
                pen = QPen(color, 2)
                if self._locked:
                    pen.setStyle(Qt.PenStyle.DashLine)
                p.setPen(pen)
                p.drawEllipse(QPointF(cx, cy), radius, radius)
                if self._drag:
                    p.setBrush(color)
                    p.setPen(Qt.PenStyle.NoPen)
                    p.drawEllipse(QPointF(cx, cy), 3.0, 3.0)
            finally:
                p.end()

    def gaze_overlay_command(message, view_obj):
        """Show, move or hide the native gaze ring over other windows.

        The page posts full-display fractions, the same frame the pointer uses.
        The ring is a small transparent, click-through, non-focusable window on
        the screen that owns the Manager view, so it stays above them all.
        """
        op = str(message.get("op") or "")
        state = gaze_overlay
        if op == "hide":
            widget = state.get("widget")
            if widget is not None:
                try:
                    widget.hide()
                except Exception:
                    pass
            return {"ok": True}
        if op != "show":
            return {"ok": False, "error": "bad op"}
        try:
            nx = float(message.get("nx"))
            ny = float(message.get("ny"))
        except (TypeError, ValueError):
            return {"ok": False, "error": "bad point"}
        if not (math.isfinite(nx) and math.isfinite(ny)):
            return {"ok": False, "error": "bad point"}
        nx = max(0.0, min(1.0, nx))
        ny = max(0.0, min(1.0, ny))
        screen = None
        if view_obj is not None:
            try:
                screen = view_obj.screen()
            except Exception:
                screen = None
        if screen is None:
            try:
                screen = app.primaryScreen()
            except Exception:
                screen = None
        if screen is None:
            return {"ok": False, "error": "no screen"}
        widget = state.get("widget")
        if widget is None:
            widget = GazeOverlay(screen)
            state["widget"] = widget
            state["screen"] = screen
        elif state.get("screen") is not screen:
            widget._screen = screen
            state["screen"] = screen
        widget.set_gaze(nx, ny,
                        locked=bool(message.get("locked")),
                        dwell=message.get("dwell"),
                        edge=message.get("edge"),
                        drag=bool(message.get("drag")))
        if not widget.isVisible():
            widget.show()
        try:
            widget.raise_()
        except Exception:
            pass
        return {"ok": True}

    def video_embed_command(message, view_obj):
        """One allowlisted video_embed op; the caller answers the page."""
        if not video_embed_enabled():
            return {"ok": False, "error": "disabled"}
        state = getattr(view_obj, "_jawn_video_embed", None)
        if state is None:
            return {"ok": False, "error": "unavailable"}
        op = message.get("op")
        if op not in bridge.VIDEO_EMBED_OPS:
            return {"ok": False, "error": "bad op"}
        if op == "hide":
            _video_embed_hide(state)
            return {"ok": True}
        bounds = (view_obj.width(), view_obj.height())
        if op == "show":
            src = bridge.video_embed_src(message.get("src"))
            if not src:
                return {"ok": False, "error": "bad src"}
            rect = bridge.video_embed_rect(
                message.get("rect"), message.get("dpr"), bounds,
                view_zoom_factor(view_obj))
            if rect is None:
                return {"ok": False, "error": "bad rect"}
            return _video_embed_show(state, view_obj, src, rect)
        if op == "rect":
            if state.get("view") is None:
                return {"ok": False, "error": "not showing"}
            rect = bridge.video_embed_rect(
                message.get("rect"), message.get("dpr"), bounds,
                view_zoom_factor(view_obj))
            if rect is None:
                return {"ok": False, "error": "bad rect"}
            if not _video_embed_place(state, view_obj, rect):
                return {"ok": False, "error": "unavailable"}
            return {"ok": True}
        if op == "control":
            if state.get("view") is None:
                return {"ok": False, "error": "not showing"}
            script = bridge.video_embed_control_js(message)
            if script is None:
                return {"ok": False, "error": "bad control"}
            try:
                state["page"].runJavaScript(script)
            except Exception:
                return {"ok": False, "error": "unavailable"}
            return {"ok": True}
        return {"ok": False, "error": "bad op"}

    def video_native_command(message, view_obj):
        """One allowlisted video_native op: the composite experiment's window.

        The page's port is only a request. Before a window is created or a
        sink is dialled, the shell reads the Music route's record for the run
        token and uses *that* port and stream. A missing, malformed, expired or
        unpinned token is refused without touching a host. Only the separate
        ``JAWNOS_VIDEO_NATIVE_TEST`` debug switch may start a tokenless test
        pattern, and even that still sits behind the exact-origin gate above.
        """
        if not video_native.available():
            return {"ok": False, "error": "disabled"}
        state = getattr(view_obj, "_jawn_video_native", None)
        if state is None:
            return {"ok": False, "error": "unavailable"}
        request, refusal = video_native.authorize_native_request(message, state)
        if refusal is not None:
            return refusal
        op = request["op"]
        test_mode = request["test"]
        host = state.get("host")
        if op == "hide":
            if host is not None:
                host.hide()
            video_native.unpin_native_state(state)
            return {"ok": True}
        if op in ("pause", "resume"):
            # Hold the last frame as a still instead of hiding: the pipeline
            # pauses in place and the window stays up over #video. The token
            # stays pinned, so the matching resume (or a later hide) owns it.
            if host is None or not host.set_paused(op == "pause"):
                return {"ok": False, "error": "not showing"}
            return {"ok": True}
        if op == "caption":
            if host is None:
                return {"ok": False, "error": "not showing"}
            text = video_native.caption_text(message.get("text"))
            if text is None:
                return {"ok": False, "error": "bad text"}
            if not text:
                host.hide_caption()
                return {"ok": True}
            bounds = (view_obj.width(), view_obj.height())
            try:
                from PySide6.QtCore import QPoint
                origin = view_obj.mapToGlobal(QPoint(0, 0))
            except Exception:
                return {"ok": False, "error": "unavailable"}
            rect = caption_screen_rect(
                message.get("rect"), message.get("dpr"), bounds,
                view_zoom_factor(view_obj), (origin.x(), origin.y()))
            if rect is None:
                return {"ok": False, "error": "bad rect"}
            font_px = video_native.caption_font_px(message.get("font_px"), rect[3])
            return host.set_caption(text, rect, font_px)
        if op in ("behind", "rect"):
            if host is None:
                return {"ok": False, "error": "not showing"}
            if op == "behind":
                if not host.set_behind(bool(message.get("behind"))):
                    return {"ok": False, "error": "not showing"}
                return {"ok": True}
            bounds = (view_obj.width(), view_obj.height())
            rect = bridge.video_embed_rect(
                message.get("rect"), message.get("dpr"), bounds,
                view_zoom_factor(view_obj))
            if rect is None:
                return {"ok": False, "error": "bad rect"}
            # The page rect is viewport CSS pixels; a top-level window is in
            # screen pixels. The view's content origin carries the difference.
            try:
                from PySide6.QtCore import QPoint
                origin = view_obj.mapToGlobal(QPoint(0, 0))
                rect = (origin.x() + rect[0], origin.y() + rect[1], rect[2], rect[3])
            except Exception:
                return {"ok": False, "error": "unavailable"}
            host.move(rect)
            return {"ok": True}
        if op == "show":
            bounds = (view_obj.width(), view_obj.height())
            rect = bridge.video_embed_rect(
                message.get("rect"), message.get("dpr"), bounds,
                view_zoom_factor(view_obj))
            if rect is None:
                return {"ok": False, "error": "bad rect"}
            try:
                from PySide6.QtCore import QPoint
                origin = view_obj.mapToGlobal(QPoint(0, 0))
                rect = (origin.x() + rect[0], origin.y() + rect[1], rect[2], rect[3])
            except Exception:
                return {"ok": False, "error": "unavailable"}
            if host is None:
                host = video_native.NativeVideoHost(view_obj)
                state["host"] = host
            # A new token, port or stream is a new run even when the engine
            # reused its sink port. Rebuild instead of restacking the old
            # pipeline (and never keep the old capability pinned).
            if request["rebuild"]:
                host.hide()
            video_native.unpin_native_state(state)
            try:
                result = host.show(request["port"], rect, bool(message.get("behind")),
                                   start_test=test_mode)
            except Exception as error:  # noqa: BLE001 - the bridge answers one line
                return {"ok": False, "error": str(error)}
            if result.get("ok"):
                if test_mode:
                    state["native_test"] = True
                else:
                    video_native.pin_native_state(state, request["record"])
            return result
        return {"ok": False, "error": "bad op"}

    def install_bridge(page_obj, view_obj, allowed_host, manager_base,
                       extra_js="", native_origin="", native_local=False,
                       host_backdrop=False, host_native_coordinator=False):
        # The one local-only action (video_native) must compare the page with
        # the primary Manager's exact origin, not with the shell-wide loopback
        # allowlist. Keep that origin and the locality on the view so the
        # handler never has to guess them from a global set.
        try:
            view_obj._jawn_native_origin = str(native_origin or "")
            view_obj._jawn_native_local = bool(native_local)
        except Exception:
            pass
        if QWebChannel is not None:
            channel = QWebChannel(page_obj)

            class PageBridge(QObject):
                @Slot(str, str)
                def postMessage(self, name, raw):
                    handle_message(name, raw, page_obj, view_obj, allowed_host,
                                   manager_base)

            handler = PageBridge(page_obj)
            channel.registerObject("jawnos", handler)
            page_obj.setWebChannel(channel)
            page_obj._jawn_channel = channel
            page_obj._jawn_handler = handler

        source = ""
        if extra_js:
            source = extra_js + "\n"
        if channel_js:
            source += channel_js + "\n"
        source += (_BRIDGE_SHIM_JS + "\n" + bridge.DESKTOP_MARKER_JS + "\n" +
                   bridge.GAZE_OVERLAY_JS + "\n" +
                   engine.caps_js("qt") + "\n" +
                   bridge.BROWSE_BRIDGE_JS + "\n" + bridge.MEDIA_MONITOR_JS + "\n" +
                   bridge.video_host_js(True, video_embed_enabled()))
        if host_backdrop:
            source += "\n" + bridge.HOST_BACKDROP_JS
        if host_native_coordinator:
            source += "\n" + native_coordinator.HOST_MARKER_JS
        if video_native.available() and native_local:
            source += ("\nif (window.JawnDesktop && window.JawnDesktop.videoHost) "
                       "{ window.JawnDesktop.videoHost.native = true; "
                       "window.JawnDesktop.videoHost.captions = true; }\n")
        if momentum_enabled():
            source += "\n" + _MOMENTUM_JS
        script = QWebEngineScript()
        script.setName("jawnos-bridge")
        script.setSourceCode(source)
        try:
            script.setInjectionPoint(
                QWebEngineScript.InjectionPoint.DocumentCreation)
            script.setWorldId(QWebEngineScript.ScriptWorldId.MainWorld)
        except Exception:
            script.setInjectionPoint(QWebEngineScript.DocumentCreation)
            script.setWorldId(QWebEngineScript.MainWorld)
        script.setRunsOnSubFrames(False)
        page_obj.scripts().insert(script)

        # A reload or a closed Manager window must not leave the native gaze
        # ring on the glass; the page sends hide on pagehide too, this covers a
        # renderer death or a navigation that never fires it.
        def _hide_gaze_overlay(*_args):
            try:
                gaze_overlay_command({"op": "hide"}, None)
            except Exception:
                pass

        try:
            page_obj.loadStarted.connect(_hide_gaze_overlay)
        except Exception:
            pass
        try:
            view_obj.destroyed.connect(_hide_gaze_overlay)
        except Exception:
            pass

        if video_embed_enabled():
            # One child per window. `page_obj.loadStarted` is a main-frame
            # navigation: the old child must not sit over the new page.
            state = {"view": None, "page": None, "base": manager_base}
            view_obj._jawn_video_embed = state

            def _forget_video_embed(*_args):
                _video_embed_hide(state)

            video_embeds["teardowns"].append(_forget_video_embed)
            try:
                page_obj.loadStarted.connect(_forget_video_embed)
            except Exception:
                pass

        if video_native.available():
            # The composite experiment's native picture. It is a top-level
            # window, not a child, so it can be stacked behind the page (a
            # fullscreen's transparent hole) or above it (thumbnail/theatre).
            state = {"host": None}
            view_obj._jawn_video_native = state

            def _forget_video_native(*_args):
                host = state.get("host")
                if host is not None:
                    host.close()
                state["host"] = None

            video_native_hosts["teardowns"].append(_forget_video_native)

            def _drop_video_native(*_args):
                """Close the host and drop this window's own teardown."""
                _forget_video_native()
                try:
                    video_native_hosts["teardowns"].remove(_forget_video_native)
                except ValueError:
                    pass

            # The renderer-death path (not just loadStarted) must close this
            # host before it schedules the reload.
            try:
                page_obj._jawn_video_native_teardown = _forget_video_native
            except Exception:
                pass
            try:
                page_obj.loadStarted.connect(_forget_video_native)
            except Exception:
                pass
            # A closed peer/window page dies for good: remove its closure from
            # the shared exit drain instead of only clearing it at shell exit.
            try:
                page_obj.destroyed.connect(_drop_video_native)
            except Exception:
                pass

    def synthetic_click(view, x=8, y=None):
        """Deliver a trusted click to the page in a WebEngine view.

        A page cannot grant itself user activation, so a reload cannot put the
        Music player back in fullscreen on its own. Input the embedder delivers
        is trusted: a press and release on the view's focus proxy is a real
        click to Chromium and satisfies requestFullscreen's gesture check. The
        page keeps a 16x16 target in its bottom-left corner, so the click lands
        on nothing else.
        """
        try:
            proxy = view.focusProxy()
        except Exception:
            proxy = None
        if proxy is None:
            return False
        try:
            px = max(4, min(int(x), max(4, proxy.width() - 4)))
            py = max(4, min(int(proxy.height() - 8) if y is None else int(y),
                           max(4, proxy.height() - 4)))
            pt = QPoint(px, py)
            for kind in (QEvent.Type.MouseButtonPress,
                         QEvent.Type.MouseButtonRelease):
                event = QMouseEvent(kind, QPointF(pt), proxy.mapToGlobal(pt),
                                    Qt.MouseButton.LeftButton,
                                    Qt.MouseButton.LeftButton,
                                    Qt.KeyboardModifier.NoModifier)
                QApplication.sendEvent(proxy, event)
            return True
        except Exception:
            return False

    def handle_message(name, raw, page_obj, view_obj, allowed_host, manager_base):
        """Handle one page message; allowed_host is this window's manager host.

        It is the host the window's Manager belongs to (the primary's, or a
        peer's), not the URL of whatever page is loaded: a public page has a
        different origin and must not borrow the app key. ``manager_base`` is
        the window's Manager URL, which Browse opens with.
        """
        # The start menu's admin icon asks for the control panel. The panel is
        # defined later; until then (or on a machine without it) raise the view.
        if "admin" in raw:
            opener = admin_opener.get("open")
            if opener:
                opener()
            else:
                view_obj.showNormal()
                view_obj.raise_()
                view_obj.activateWindow()
            return
        try:
            message = json.loads(raw)
        except (ValueError, TypeError):
            return
        if not isinstance(message, dict):
            return
        action = message.get("action")
        if action == "ping":
            # A health check for --probe: no secret, so any origin may ask.
            msg_id = message.get("id") or ""
            if msg_id:
                page_obj.runJavaScript(
                    "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                    % (json.dumps(msg_id),
                       json.dumps({"ok": True, "pong": True})))
            return
        if action not in ("app_pubkey", "app_sign", "media_state",
                          "open_manager", "browse", "screen_list",
                          "screen_want", "screen_cancel", "gaze_overlay",
                          "page_windows", "resume_fullscreen",
                          "video_embed", "video_native", "rtc_sidecar",
                          "native_apps", "native_launch",
                          "sway_windows", "sway_window_action",
                          "sway_desk"):
            return
        # Only the manager's own origin may use the bridge. A public page
        # loaded in this view must not be able to borrow the app's key.
        page_url = ""
        try:
            page_url = page_obj.url().toString()
        except Exception:
            page_url = ""
        try:
            host = _qurl_host(page_obj.url())
        except Exception:
            host = ""
        if not host:
            # During a redirect/reload QWebEnginePage.url() can be empty while
            # the view already knows the committed origin.
            try:
                page_url = view_obj.url().toString()
                host = _qurl_host(view_obj.url())
            except Exception:
                pass
        allowed = set(LOOPBACK_HOSTS)
        if allowed_host:
            allowed.add(allowed_host)
        if host not in allowed:
            if os.environ.get("JAWNOS_QT_DEBUG"):
                sys.stderr.write("qt-bridge reject %s host=%r allowed=%r\n" % (
                    action, host, sorted(allowed)))
            # Answer a rejected caller so the page's app-login promise settles;
            # silence here left the gate on "Checking this app..." forever.
            msg_id = message.get("id") or ""
            if msg_id:
                page_obj.runJavaScript(
                    "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                    % (json.dumps(msg_id),
                       json.dumps({"ok": False, "error": "unavailable"})))
            return
        if os.environ.get("JAWNOS_QT_DEBUG"):
            sys.stderr.write("qt-bridge %s host=%r allowed_host=%r\n" % (
                action, host, allowed_host))
        if action == "video_embed":
            # The native child, off by default (JAWN_VIDEO_EMBED=1). Geometry
            # and the /play path are validated in video_embed_command; the page
            # is answered through __jawnAppResult like the other actions.
            msg_id = message.get("id") or ""
            try:
                reply = video_embed_command(message, view_obj)
            except Exception:
                reply = {"ok": False, "error": "unavailable"}
            if msg_id:
                try:
                    page_obj.runJavaScript(
                        "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                        % (json.dumps(msg_id), json.dumps(reply)))
                except Exception:
                    pass
            if os.environ.get("JAWNOS_QT_DEBUG"):
                sys.stderr.write("qt-embed %s ok=%s error=%r\n" % (
                    message.get("op"), reply.get("ok"), reply.get("error")))
            return
        if action == "video_native":
            # The composite experiment's native picture (JAWN_VIDEO_NATIVE=1).
            # It is a local-only capability: the page must be this local
            # primary Manager's exact origin (scheme + host + port), not just
            # any page on a loopback host, and a peer/remote window is always
            # refused. Answer before video_native_command is ever reached.
            msg_id = message.get("id") or ""
            native_origin = getattr(view_obj, "_jawn_native_origin", "")
            native_local = bool(getattr(view_obj, "_jawn_native_local", False))
            if not native_origin_allowed(page_url, native_origin, native_local):
                reply = {"ok": False, "error": "not authorized"}
                if os.environ.get("JAWNOS_QT_DEBUG"):
                    sys.stderr.write(
                        "qt-native reject origin=%r expected=%r local=%r\n" % (
                            url_origin(page_url) or page_url,
                            native_origin, native_local))
            else:
                try:
                    reply = video_native_command(message, view_obj)
                except Exception:
                    reply = {"ok": False, "error": "unavailable"}
            if msg_id:
                try:
                    page_obj.runJavaScript(
                        "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                        % (json.dumps(msg_id), json.dumps(reply)))
                except Exception:
                    pass
            if os.environ.get("JAWNOS_QT_DEBUG"):
                sys.stderr.write("qt-native %s ok=%s error=%r\n" % (
                    message.get("op"), reply.get("ok"), reply.get("error")))
            return
        if action == "gaze_overlay":
            # The camera gaze ring, drawn natively so it stays above other
            # windows. Fire-and-forget: 10 Hz updates do not need a reply.
            try:
                gaze_overlay_command(message, view_obj)
            except Exception:
                pass
            if os.environ.get("JAWNOS_QT_DEBUG"):
                sys.stderr.write("qt-gaze %s\n" % (message.get("op"),))
            return
        if action in ("native_apps", "native_launch",
                      "sway_windows", "sway_window_action", "sway_desk",
                      "page_windows"):
            msg_id = message.get("id") or ""
            args = message.get("args") or {}
            try:
                if action == "native_apps":
                    reply = {"ok": True,
                             "apps": native_apps.catalog(_native_icon_data)}
                elif action == "native_launch":
                    reply = native_apps.launch(str(args.get("id") or ""))
                elif action == "sway_windows":
                    reply = {"ok": True, "windows": native_windows.windows()}
                elif action == "sway_desk":
                    reply = native_windows.switch_desk(args.get("id"))
                elif action == "page_windows":
                    rows = args.get("windows") or []
                    active_desk = args.get("active_desk")
                    solo_ident = content_views.view_ident_for(
                        content_view_state.get("views"), view_obj)
                    if solo_ident:
                        reports = content_view_state.setdefault("reports", {})
                        reports[solo_ident] = rows
                        sources = []
                        if not content_view_state.get("coordinator_retired"):
                            sources.append(content_view_state.get("coordinator_rows")
                                           or [])
                        sources.extend(reports.values())
                        merged = content_views.merge_rows(*sources)
                        reply = native_windows.report_page_windows(merged,
                                                                   active_desk)
                        try:
                            content_views_sync(merged, active_desk)
                        except Exception:
                            pass
                        _maybe_retire_coordinator_page(merged)
                    else:
                        content_view_state["coordinator_rows"] = rows
                        if view_obj is view:
                            reply = _report_page_rows(active_desk)
                        else:
                            reply = native_windows.report_page_windows(rows,
                                                                       active_desk)
                else:
                    reply = native_windows.action(args.get("id"),
                                                  args.get("action"))
            except Exception:
                reply = {"ok": False, "error": "unavailable"}
            if msg_id:
                try:
                    page_obj.runJavaScript(
                        "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                        % (json.dumps(msg_id), json.dumps(reply)))
                except Exception:
                    pass
            return
        if action == "media_state":
            media["audio"] = bool(message.get("audio"))
            media["video"] = bool(message.get("video"))
            reconcile_media()
            return
        if action == "rtc_sidecar":
            # This engine has RTC, so the sidecar is normally unreachable --
            # a page under WebKitGTK asks its own shell. Answer here too so a
            # stale page or a peer window gets a spawn, not silence.
            msg_id = message.get("id") or ""
            argv = bridge.sidecar_argv(message.get("call") or "")
            ok = False
            if argv:
                try:
                    spawn_detached(argv, DESKTOP_DIR,
                                   os.path.join(state_dir(), "sidecar.log"))
                    ok = True
                except Exception:
                    ok = False
            if msg_id:
                try:
                    page_obj.runJavaScript(
                        "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                        % (json.dumps(msg_id),
                           json.dumps({"ok": ok})))
                except Exception:
                    pass
            return
        if action == "screen_list":
            # The page is about to ask getDisplayMedia for the choices; the
            # next request is held open and answered with the model's rows.
            page_obj._jawn_screen_mode = "list"
            try:
                page_obj.runJavaScript(
                    "window.jawnosScreenReady && window.jawnosScreenReady();")
            except Exception:
                pass
            return
        if action == "screen_want":
            # The page named the row its next capture should use.
            page_obj._jawn_screen_mode = "capture"
            page_obj._jawn_screen_want = str(message.get("id") or "")
            page_obj._jawn_screen_want_name = str(message.get("name") or "")[:300]
            try:
                page_obj.runJavaScript(
                    "window.jawnosScreenReady && window.jawnosScreenReady();")
            except Exception:
                pass
            return
        if action == "screen_cancel":
            pending = getattr(page_obj, "_jawn_screen_request", None)
            page_obj._jawn_screen_request = None
            page_obj._jawn_screen_mode = ""
            page_obj._jawn_screen_want = ""
            page_obj._jawn_screen_want_name = ""
            if pending is not None:
                try:
                    pending.cancel()
                except Exception:
                    pass
            return
        msg_id = message.get("id") or ""
        try:
            if action == "app_pubkey":
                reply = {"ok": True, "pubkey": bridge.app_public_pem(),
                         "kind": "ed25519"}
            elif action == "app_sign":
                reply = {"ok": True,
                         "signature": bridge.app_sign_b64(
                             (message.get("args") or {}).get("message"))}
            elif action == "open_manager":
                args = message.get("args") or {}
                url = args.get("url") or ""
                manager = args.get("manager") or url
                if url.startswith("/"):
                    base = manager if urlparse(manager).scheme in ("http", "https") else (manager_base or url)
                    url = urljoin(base, url)
                parsed = urlparse(url)
                if parsed.scheme not in ("https", "http") or not parsed.netloc:
                    raise ValueError("not a manager url")
                mparsed = urlparse(manager)
                if mparsed.scheme not in ("https", "http") or not mparsed.netloc:
                    manager = url
                open_manager_window(url, manager,
                                    args.get("name") or "JawnOS Machine")
                reply = {"ok": True}
            elif action == "resume_fullscreen":
                # The Music page restored its full-screen view after a reload
                # and has no press to show the browser. This trusted click is
                # that press; the page's corner target checks the dress itself,
                # so a click that arrives after the person left does nothing.
                args = message.get("args") or {}
                try:
                    px = int(args.get("x")) if args.get("x") is not None else 8
                    py = int(args.get("y")) if args.get("y") is not None else None
                except (TypeError, ValueError):
                    px, py = 8, None
                reply = {"ok": synthetic_click(view_obj, px, py)}
            else:
                args = message.get("args") or {}
                url = args.get("url") or ""
                parsed = urlparse(url)
                if parsed.scheme not in ("http", "https") or not parsed.netloc:
                    raise ValueError("not a browse url")
                _launch_browse(
                    url, manager_base,
                    "measure" if args.get("mode") == "measure" else "browse",
                    str(args.get("app") or "")[:200],
                    str(args.get("uuid") or "")[:200])
                reply = {"ok": True}
        except Exception:
            # No cryptography on this machine, an unreadable key file, or a
            # bad URL. The page falls back to its open-in-the-app explanation.
            reply = {"ok": False, "error": "unavailable"}
        if msg_id:
            try:
                page_obj.runJavaScript(
                    "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                    % (json.dumps(msg_id), json.dumps(reply)))
            except Exception:
                pass
        if os.environ.get("JAWNOS_QT_DEBUG"):
            sys.stderr.write("qt-bridge reply %s ok=%s error=%r\n" % (
                action, reply.get("ok"), reply.get("error")))

    # ---- fullscreen asked for by the page (a video) ------------------------
    def restore_window():
        if settings.get("maximized"):
            view.showMaximized()
        elif settings.get("fullscreen"):
            _fill_screen(app, view)
        else:
            view.showNormal()

    _allow_fullscreen(page, view, qt, restore_window)

    # ---- the launcher URL, and the bridge installation --------------------
    # A rotation leaves the old ticket in the keyring and writes the new one
    # into the tree's .shots. Keep both: the Gate hand-over tries the stored
    # ticket first, then the tree's, and stores whichever actually signs in.
    ticket = None if (args.url or args.probe) else ticket_url(settings["jawn_dir"])
    candidate_tickets = [] if (args.url or args.probe) else ticket_candidates(settings["jawn_dir"])
    if candidate_tickets:
        ticket = candidate_tickets[0]
    ticket_used = None
    stored_ticket_now = None if (args.url or args.probe) else stored_ticket()
    manager = None if (args.url or args.probe) else manager_url(settings["jawn_dir"], ticket)
    manager_base = manager or args.url or ""
    # A profile that still holds the session cookie opens the Manager directly;
    # the ticket is loaded whenever a finished load is the Gate - at launch, or
    # when a lapse mid-run reloads the page - so the view signs itself back in.
    login_pending = False
    # Only a ticket page that proves it is not the denial drawing may be
    # written back over the keyring. The probe is the proof; no answer is no
    # proof, so the default is "not won".
    ticket_won = {"ok": False}
    gate_retry = {"attempts": 0}
    kick = None
    host = port = None
    if manager:
        parsed = urlparse(manager)
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or 443
        allowed_hosts.add(host.lower())
    migration_pending = bool(manager)
    reloaded = {"done": False}

    # The pages are all built by now; from here on a window.open can place
    # itself (nothing loads before the view's setUrl at the end of main).
    new_window_handler["open"] = open_new_window

    desktop_js = device_seed_js(host, port) if manager else ""
    if desktop_js:
        desktop_js += "\n"
    desktop_js += _DESKTOP_POLICY_JS

    install_bridge(page, view, host or "", manager_base,
                   desktop_js,
                   native_origin=url_origin(manager) if manager else "",
                   native_local=bool(manager), host_backdrop=host_backdrop,
                   host_native_coordinator=host_native_coordinator)

    # ---- per-window content views -----------------------------------------
    # On the compositor session the coordinator page reports its .wind rows;
    # each row gets its own top-level Manager view in solo mode. The compositor
    # binds that view's surface to the row by the jawnos-window: title prefix,
    # places/stacks it, and the coordinator stops painting the DOM window.
    content_view_state = {"views": {}, "enabled": None, "timer": None,
                          "reports": {}, "coordinator_rows": [],
                          "coordinator_retired": False,
                          # Rows the coordinator still wants, by ident: kept
                          # across report retirement so a crashed host view
                          # can respawn (job 00000400).
                          "wanted_rows": {}, "respawn_times": {}}

    def content_views_enabled():
        cached = content_view_state.get("enabled")
        if cached is not None:
            return cached
        ok = (bool(host_backdrop) and bool(manager) and not args.probe
              and compositor_ipc.available()
              and compositor_ipc.supports_page_surfaces())
        content_view_state["enabled"] = ok
        return ok

    def _merged_page_rows():
        sources = []
        if not content_view_state.get("coordinator_retired"):
            sources.append(content_view_state.get("coordinator_rows") or [])
        sources.extend((content_view_state.get("reports") or {}).values())
        return content_views.merge_rows(*sources)

    def _maybe_retire_now(rows):
        if content_view_state.get("coordinator_retired"):
            return False
        if not host_native_coordinator or not content_views_enabled():
            return False
        if not native_coordinator.page_retirable(
                os.environ, enabled=host_native_coordinator,
                content_views_enabled=True,
                rows_covered=content_views.rows_covered(
                    rows, content_view_state.get("reports") or {})):
            return False
        content_view_state["coordinator_retired"] = True
        try:
            page.runJavaScript("window.jawnosCoordinatorRetired = true;")
        except Exception:
            pass
        try:
            view.hide()
        except Exception:
            pass
        try:
            page.setHtml("<html><body></body></html>")
        except Exception:
            pass
        try:
            nav_guard.stop()
            retry_timer.stop()
        except Exception:
            pass
        try:
            app.setQuitOnLastWindowClosed(False)
        except Exception:
            pass
        retire_profile = True
        for entry in content_view_state.get("views", {}).values():
            if entry.get("view") is not None:
                retire_profile = False
                break
        if retire_profile:
            try:
                for widget in QApplication.topLevelWidgets():
                    if widget is view:
                        continue
                    if isinstance(widget, QWebEngineView):
                        retire_profile = False
                        break
            except Exception:
                retire_profile = False
        try:
            page.deleteLater()
        except Exception:
            pass
        try:
            view.deleteLater()
        except Exception:
            pass
        if retire_profile:
            try:
                profile.deleteLater()
            except Exception:
                pass
        try:
            QApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
        except Exception:
            pass
        return True

    class _CoordinatorRetireRelay(QObject):
        requested = Signal(object)

        def __init__(self, handler):
            super().__init__()
            self._handler = handler
            self.requested.connect(self._deliver)

        @Slot(object)
        def _deliver(self, rows):
            try:
                self._handler(rows)
            except Exception:
                pass

    retire_relay = _CoordinatorRetireRelay(_maybe_retire_now)

    def _maybe_retire_coordinator_page(rows):
        if threading.current_thread() is not threading.main_thread():
            try:
                retire_relay.requested.emit(rows)
            except Exception:
                pass
            return False
        return _maybe_retire_now(rows)

    def _coordinator_surface_js(ident, bound):
        if content_view_state.get("coordinator_retired"):
            return
        try:
            page.runJavaScript(
                "window.jawnosHostSurfaceSet && window.jawnosHostSurfaceSet(%s, %s);"
                % (json.dumps(ident), "true" if bound else "false"))
        except Exception:
            pass

    def _content_view_show(entry, show):
        show = bool(show)
        if bool(entry.get("shown")) == show:
            return
        view_obj = entry.get("view")
        if view_obj is None:
            return
        entry["shown"] = show
        try:
            if show:
                view_obj.show()
                view_obj.raise_()
            else:
                view_obj.hide()
        except Exception:
            pass

    def _content_view_close_jawn_web(entry):
        proc = entry.get("proc")
        if proc is not None:
            try:
                proc.terminate()
            except Exception:
                pass
            try:
                proc.wait(timeout=3)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
        shell_obj = entry.get("shell")
        if shell_obj is not None:
            try:
                shell_obj.actions.shutdown()
            except Exception:
                pass
            try:
                shell_obj.stop_proxy()
            except Exception:
                pass
        path = entry.get("path")
        if path:
            try:
                os.unlink(path)
            except OSError:
                pass

    def _content_view_close(ident):
        entry = content_view_state["views"].pop(ident, None)
        if entry is None:
            return
        content_view_state.get("reports", {}).pop(ident, None)
        _coordinator_surface_js(ident, False)
        if entry.get("engine") == "jawn-web":
            _content_view_close_jawn_web(entry)
            return
        view_obj = entry.get("view")
        page_obj = entry.get("page")
        if view_obj is not None:
            try:
                view_obj.hide()
            except Exception:
                pass
        if page_obj is not None:
            try:
                page_obj.deleteLater()
            except Exception:
                pass
        if view_obj is not None:
            try:
                view_obj.deleteLater()
            except Exception:
                pass

    def _content_view_open_jawn_web(row, ident, url):
        import subprocess
        shell_obj = None
        path = None
        try:
            from . import jawn_web_shell
            jawn_dir = os.path.expanduser(str(settings.get("jawn_dir") or ""))
            host = engine.jawn_web_host(jawn_dir)
            if not host or not os.environ.get("WAYLAND_DISPLAY"):
                return None
            requested = os.environ.get("JAWNOS_JAWN_WEB_RUNTIME") or "auto"
            facts = jawn_web_shell.probe_facts(host, requested)
            runtime = (facts.get("runtime") or {}).get("selected") or "none"
            if not facts.get("available") or runtime == "none":
                return None
            opener, jar, upstream = jawn_web_shell.login_session(jawn_dir)
            if not upstream:
                return None
            solo_upstream = content_views.solo_url(upstream, row)
            if not solo_upstream:
                return None
            width, height = content_views.row_size(row)
            title = content_views.surface_title(row)

            class _SoloNative:
                def __init__(self, view_ident):
                    self._ident = view_ident

                def report_page_windows(self, windows, active_desk=None,
                                         path=None):
                    reports = content_view_state.setdefault("reports", {})
                    reports[self._ident] = [
                        dict(r) for r in (windows or [])
                        if isinstance(r, dict)
                    ]
                    return _report_page_rows(active_desk)

                def __getattr__(self, name):
                    return getattr(native_windows, name)

            shell_obj = jawn_web_shell.Shell(
                host, runtime, solo_upstream, opener=opener, jar=jar,
                upstream=upstream, width=width, height=height,
                title=title, jawn_dir=jawn_dir,
                actions=jawn_web_shell.BridgeActions(
                    manager_url=solo_upstream,
                    native=_SoloNative(ident)))
            local_origin = shell_obj.start_proxy()
            parsed = urlparse(url)
            page_url = local_origin + (parsed.path or "/manager")
            if parsed.query:
                page_url += "?" + parsed.query
            path = shell_obj.view_path()
            injected = shell_obj.injected_page()
            injected = jawn_web_shell.inject_head(
                injected, content_views.self_report_js())
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(injected)
            env = dict(os.environ)
            if jawn_dir:
                env.setdefault("JAWNOS_ROOT", jawn_dir)
            argv = content_views.jawn_web_host_argv(
                host, runtime, page_url, row, title=title,
                width=width, height=height) + [path]
            log_path = os.path.join(state_dir(), "jawn-web-content-view.log")
            try:
                os.makedirs(os.path.dirname(log_path), exist_ok=True)
            except OSError:
                pass
            with open(log_path, "ab") as log:
                proc = subprocess.Popen(
                    argv, env=env, stdout=log, stderr=log,
                    start_new_session=True, close_fds=True)
            return {"view": None, "page": None, "row": dict(row),
                    "shown": True, "engine": "jawn-web", "shell": shell_obj,
                    "proc": proc, "path": path, "argv": argv}
        except Exception as exc:
            if os.environ.get("JAWNOS_QT_DEBUG"):
                sys.stderr.write("qt-content-view open %s jawn-web failed: %s\n"
                                 % (ident, exc))
            if shell_obj is not None:
                try:
                    shell_obj.stop_proxy()
                except Exception:
                    pass
            if path:
                try:
                    os.unlink(path)
                except OSError:
                    pass
            return None

    def _content_view_open(row):
        ident = str(row.get("id") or "").strip()
        url = content_views.solo_url(manager or manager_base, row)
        if not ident or not url:
            return None
        if content_views.jawn_web_enabled(settings, os.environ):
            entry = _content_view_open_jawn_web(row, ident, url)
            if entry is not None:
                content_view_state["views"][ident] = entry
                _coordinator_surface_js(ident, True)
                if os.environ.get("JAWNOS_QT_DEBUG"):
                    sys.stderr.write(
                        "qt-content-view open %s engine=jawn-web url=%s\n"
                        % (ident, url))
                return entry.get("view")
        try:
            solo = JawnView(settings, save_state=False)
            solo_page = JawnPage(profile, solo,
                                 on_new_window=dispatch_new_window)
            solo.setPage(solo_page)
            black_page(solo_page, solo)
            _allow_fullscreen(solo_page, solo, qt)
            try:
                solo_page.settings().setAttribute(
                    QWebEngineSettings.WebAttribute.ErrorPageEnabled, False)
                solo_page.settings().setAttribute(
                    QWebEngineSettings.WebAttribute
                    .PlaybackRequiresUserGesture, False)
            except Exception:
                pass
            errorpage.watch(solo_page)
            solo_page.certificateError.connect(trust.accept_certificate)
            _feature_permission(solo_page, qt, allowed_hosts, gps_on)
            _allow_screen_capture(solo_page, qt, allowed_hosts)
            _allow_clipboard(solo_page, qt)
            try:
                webauthn.install_webauthn(solo_page, solo)
            except Exception:
                pass
            install_bridge(solo_page, solo, host or "", manager_base,
                           desktop_js,
                           extra_js=content_views.self_report_js(),
                           native_origin=url_origin(manager) if manager else "",
                           native_local=bool(manager), host_backdrop=False)
            solo.setWindowTitle(content_views.surface_title(row))
            script = QWebEngineScript()
            script.setName("jawnos-solo")
            script.setSourceCode("window.jawnos_solo_view = 1;")
            try:
                script.setInjectionPoint(
                    QWebEngineScript.InjectionPoint.DocumentCreation)
                script.setWorldId(QWebEngineScript.ScriptWorldId.MainWorld)
            except Exception:
                pass
            solo_page.scripts().insert(script)
            try:
                width = int(row.get("w", row.get("width", 0)) or 0)
                height = int(row.get("h", row.get("height", 0)) or 0)
            except (TypeError, ValueError):
                width = height = 0
            solo.resize(max(240, width or 480), max(160, height or 320))
            solo.setUrl(QUrl(url))
            content_view_state["views"][ident] = {
                "view": solo, "page": solo_page, "row": dict(row),
                "shown": None,
            }
            _coordinator_surface_js(ident, True)
            _content_view_show(content_view_state["views"][ident],
                               content_views.should_show(row))
            if os.environ.get("JAWNOS_QT_DEBUG"):
                sys.stderr.write("qt-content-view open %s url=%s\n"
                                 % (ident, url))
            return solo
        except Exception as exc:
            if os.environ.get("JAWNOS_QT_DEBUG"):
                sys.stderr.write("qt-content-view open %s failed: %s\n"
                                 % (ident, exc))
            return None

    def _content_view_title(entry, row):
        title = content_views.surface_title(row)
        if not title:
            return
        view_obj = entry.get("view")
        if view_obj is None:
            return
        try:
            view_obj.setWindowTitle(title)
        except Exception:
            pass

    def content_views_refresh():
        if not content_views_enabled():
            return
        closed_any = False
        for ident, entry in list(content_view_state["views"].items()):
            proc = entry.get("proc")
            if proc is not None:
                try:
                    rc = proc.poll()
                except Exception:
                    rc = None
                if rc is not None:
                    # Capture row/rc before close pops the report: an
                    # abnormal host exit respawns the wanted row instead of
                    # leaving the compositor with a dead surface that no
                    # later sync reopens (job 00000400). Clean exits close.
                    row = (content_view_state.get("wanted_rows") or {}).get(ident)
                    if row is None:
                        row = entry.get("row")
                    engine_kind = entry.get("engine")
                    _content_view_close(ident)
                    closed_any = True
                    if (rc != 0 and engine_kind == "jawn-web"
                            and isinstance(row, dict)):
                        now = time.monotonic()
                        times = [t for t in (content_view_state.get("respawn_times") or {}).get(ident, [])
                                 if now - t < 60]
                        times.append(now)
                        content_view_state.setdefault("respawn_times", {})[ident] = times
                        if len(times) < 5:
                            _content_view_open(row)
        if closed_any:
            try:
                merged = _merged_page_rows()
                native_windows.report_page_windows(merged)
                _maybe_retire_coordinator_page(merged)
            except Exception:
                pass
        if not content_view_state["views"]:
            return
        try:
            comp_rows = compositor_ipc.page_rows()
        except Exception:
            return
        by_id = {str(r.get("id") or ""): r for r in comp_rows}
        for ident, entry in list(content_view_state["views"].items()):
            comp = by_id.get(ident)
            if comp is None:
                _content_view_show(entry, False)
                if (content_view_state.get("coordinator_retired")
                        and entry.get("comp") is not None):
                    _content_view_close(ident)
                    closed_any = True
                continue
            entry["comp"] = comp
            _content_view_title(entry, comp)
            _content_view_show(entry, content_views.should_show(comp))
        if closed_any:
            try:
                merged = _merged_page_rows()
                native_windows.report_page_windows(merged)
                _maybe_retire_coordinator_page(merged)
            except Exception:
                pass

    def content_views_sync(rows, active_desk=None):
        if not content_views_enabled():
            return
        plan = content_views.plan(rows,
                                  list(content_view_state["views"].keys()))
        wanted = content_view_state.setdefault("wanted_rows", {})
        for ident in plan["close"]:
            wanted.pop(ident, None)
            _content_view_close(ident)
        for row in plan["open"]:
            ident = str(row.get("id") or "").strip()
            if ident:
                wanted[ident] = dict(row)
            _content_view_open(row)
        for row in plan["update"]:
            ident = str(row.get("id") or "").strip()
            if ident:
                wanted[ident] = dict(row)
            entry = content_view_state["views"].get(ident)
            if entry is None:
                _content_view_open(row)
                continue
            entry["row"] = dict(row)
            _content_view_title(entry, row)
            _content_view_show(entry, content_views.should_show(row))
        content_views_refresh()

    def _report_page_rows(active_desk=None, sync=True):
        merged = _merged_page_rows()
        reply = native_windows.report_page_windows(merged, active_desk)
        if sync:
            try:
                content_views_sync(merged, active_desk)
            except Exception:
                pass
        _maybe_retire_coordinator_page(merged)
        return reply

    def _set_view_url(target):
        if content_view_state.get("coordinator_retired"):
            return
        try:
            view.setUrl(QUrl(target))
        except Exception:
            pass

    if host_backdrop and manager and not args.probe:
        content_timer = QTimer()
        content_timer.timeout.connect(content_views_refresh)
        content_timer.start(500)
        content_view_state["timer"] = content_timer

    if args.probe:
        def _timeout():
            print("qt-probe " + json.dumps({"error": "timeout"}))
            app.exit(1)
        QTimer.singleShot(25000, _timeout)
        kick = _probe(page, app, qt)

    # ---- supervision and the tray -----------------------------------------

    def restart_self():
        try:
            if not content_view_state.get("coordinator_retired"):
                view._save_state()
            os.execv(sys.executable,
                     [sys.executable, os.path.realpath(sys.argv[0])]
                     + engine.relaunch_argv(sys.argv[1:]))
        except Exception as exc:
            sys.stderr.write(
                "jawnos-qt: updated - close and reopen to run it (%s)\n" % exc)

    def show_window():
        if content_view_state.get("coordinator_retired"):
            return
        if view.isMinimized():
            view.showNormal()
        else:
            view.show()
        view.raise_()
        view.activateWindow()

    def call_core(fn):
        def runner():
            try:
                ok, message = fn()
                if not ok:
                    sys.stderr.write("jawnos-qt: %s\n" % message)
            except Exception as exc:
                sys.stderr.write("jawnos-qt: %s\n" % exc)

        threading.Thread(target=runner, daemon=True).start()

    class Quitter(QObject):
        done = Signal()

    quitter = Quitter()
    quitter.done.connect(app.quit)

    def quit_only():
        if not content_view_state.get("coordinator_retired"):
            try:
                view._save_state()
            except Exception:
                pass
        # The floating Jawn leaves with the app; stop it before asking Qt to
        # quit so a lingering engine window cannot keep him on the glass.
        companion.session_stop()
        app.quit()

    def quit_and_stop():
        if not content_view_state.get("coordinator_retired"):
            try:
                view._save_state()
                view.hide()
            except Exception:
                pass
        companion.session_stop()
        with_ble = bool(settings.get("ble_with_jawn", True))

        def runner():
            try:
                core.stop_all(settings["jawn_dir"], with_ble)
            except Exception:
                pass
            quitter.done.emit()

        threading.Thread(target=runner, daemon=True).start()

    log_windows = []

    def show_log():
        win = LogWindow(core.jawn_log_path(settings["jawn_dir"]))
        log_windows.append(win)

        def _forget(*_):
            try:
                log_windows.remove(win)
            except ValueError:
                pass

        win.destroyed.connect(_forget)
        win.show()

    panel_holder = {"panel": None}

    def show_panel():
        if ControlPanel is None:
            show_window()
            return
        if panel_holder["panel"] is None:
            panel_holder["panel"] = ControlPanel(
                settings,
                {
                    "show_view": show_window,
                    "show_log": show_log,
                    "restart": restart_self,
                    "engine": "qt",
                },
                parent=view,
            )
        panel_holder["panel"].show()
        panel_holder["panel"].raise_()
        panel_holder["panel"].activateWindow()

    admin_opener["open"] = show_panel
    if args.panel:
        QTimer.singleShot(0, show_panel)

    icon_path = os.path.join(DESKTOP_DIR, "icons", "jawnos.png")

    def reload_view():
        """Bring the Manager page back in place.

        The view can be left wedged or on the dark "did not answer" page: the
        shell restarts jawn when an update lands, and a navigation that landed
        while the tree was down is a data:/about: page. A plain reload would
        reload that error, not the Manager, so navigate to the Manager (or the
        ticket that resolves it) when the current page is not it.
        """
        try:
            if content_view_state.get("coordinator_retired"):
                return
            target = manager or url
            current = page.url().toString()
            if target and (not current or current.startswith("data:")
                           or current.startswith("about:")):
                view.setUrl(QUrl(target))
            else:
                view.reload()
        except Exception as exc:
            sys.stderr.write("jawnos-qt: reload failed: %s\n" % exc)

    def tray_menu_entries():
        return [
            ("Control panel", show_panel),
            ("Show JawnOS", show_window),
            ("Reload view", reload_view),
            ("Start jawn", lambda: call_core(lambda: core.start_all(
                settings["jawn_dir"], settings.get("ble_with_jawn", True)))),
            ("Stop jawn", lambda: call_core(lambda: core.stop_all(
                settings["jawn_dir"], settings.get("ble_with_jawn", True)))),
            ("Restart jawn", lambda: call_core(lambda: core.restart_all(
                settings["jawn_dir"], settings.get("ble_with_jawn", True)))),
            ("Log", show_log),
            ("Quit and stop jawn", quit_and_stop),
            ("Quit", quit_only),
        ]

    def make_layer_tray():
        """The tray dot + menu as self-hosted layer-shell surfaces.

        No external SNI host is used on Wayland: the dot is a layer surface at
        the top-right under the bar and the menu is its own layer surface over
        a fullscreen backdrop.
        """
        try:
            from .shell import (
                _LAYER_SHELL, LayerTrayIcon, _LayerMenu, _LayerMenuBackdrop)
        except Exception:
            return None
        if not _LAYER_SHELL.available():
            return None
        icon = QIcon(icon_path) if os.path.exists(icon_path) else QIcon.fromTheme("jawnos")
        tray = LayerTrayIcon(icon, on_activate=show_window)
        if not getattr(tray, "using_layer_shell", False):
            try:
                tray.deleteLater()
            except Exception:
                pass
            return None
        menu_state = {"menu": None, "backdrop": None}

        def close_menu():
            for key in ("menu", "backdrop"):
                win = menu_state.get(key)
                menu_state[key] = None
                if win is not None:
                    try:
                        win.hide()
                        win.deleteLater()
                    except Exception:
                        pass

        def open_menu():
            close_menu()
            backdrop = _LayerMenuBackdrop(close_menu)
            menu = _LayerMenu(tray_menu_entries(), close_menu)
            screen = None
            try:
                screen = QGuiApplication.primaryScreen()
            except Exception:
                screen = None
            geo = screen.availableGeometry() if screen is not None else None
            hint = menu.sizeHint()
            width = max(150, int(hint.width()))
            height = max(36, int(hint.height()))
            if geo is not None:
                left = geo.x() + geo.width() - width - 8
                top = geo.y() + 36
            else:
                left, top = 100, 40
            menu.setFixedSize(width, height)
            bg_ok = _LAYER_SHELL.claim(
                backdrop, 0,
                anchors=(_LAYER_SHELL.ANCHOR_TOP
                         | _LAYER_SHELL.ANCHOR_BOTTOM
                         | _LAYER_SHELL.ANCHOR_LEFT
                         | _LAYER_SHELL.ANCHOR_RIGHT),
                zone=-1, layer=_LAYER_SHELL.LAYER_TOP,
                keyboard=_LAYER_SHELL.KEYBOARD_NONE)
            menu_ok = _LAYER_SHELL.claim(
                menu, 0,
                anchors=(_LAYER_SHELL.ANCHOR_TOP
                         | _LAYER_SHELL.ANCHOR_LEFT),
                zone=-1, layer=_LAYER_SHELL.LAYER_OVERLAY,
                keyboard=_LAYER_SHELL.KEYBOARD_EXCLUSIVE,
                margins=(left, top, 0, 0))
            if not bg_ok and geo is not None:
                backdrop.setGeometry(geo)
            backdrop.show()
            backdrop.raise_()
            if not menu_ok:
                menu.move(left, top)
            menu.show()
            menu.raise_()
            try:
                menu.activateWindow()
                menu.setFocus()
            except Exception:
                pass
            menu_state["menu"] = menu
            menu_state["backdrop"] = backdrop

        tray._on_menu = open_menu
        tray.show()
        tray.raise_()
        return tray

    def make_tray():
        if (QGuiApplication is not None
                and QGuiApplication.platformName().startswith("wayland")):
            return make_layer_tray()
        try:
            if not QSystemTrayIcon.isSystemTrayAvailable():
                return None
        except Exception:
            return None
        icon = QIcon(icon_path) if os.path.exists(icon_path) else QIcon.fromTheme("jawnos")
        tray = QSystemTrayIcon(icon, app)
        tray.setToolTip("JawnOS")
        menu = QMenu()
        for label, callback in tray_menu_entries():
            action = menu.addAction(label)
            action.triggered.connect(callback)
        tray.setContextMenu(menu)
        try:
            trigger = QSystemTrayIcon.ActivationReason.Trigger
        except AttributeError:
            trigger = QSystemTrayIcon.Trigger
        tray.activated.connect(
            lambda reason: show_window() if reason == trigger else None)
        tray._menu = menu  # QSystemTrayIcon does not own the menu
        tray.show()
        return tray

    def tray_status(jawn_up, ble_up):
        if tray is None:
            return
        if os.name == "nt":
            tray.setToolTip("JawnOS - jawn %s" % (
                "running" if jawn_up else "stopped"))
        else:
            tray.setToolTip("JawnOS - jawn %s, BLE %s" % (
                "running" if jawn_up else "stopped",
                "running" if ble_up else "stopped"))
        _label, tone = core.jawn_status(jawn_up)
        try:
            tray.setIcon(tray_icon(icon_path, theme.TONES[tone]))
        except Exception:
            pass

    class LogWindow(QDialog):
        """A small tail of jawn's manager.log, refreshing every two seconds."""

        def __init__(self, path):
            super().__init__()
            self.path = path
            self.setWindowTitle("JawnOS log")
            self.resize(900, 600)
            self.text = QPlainTextEdit(self)
            self.text.setReadOnly(True)
            layout = QVBoxLayout(self)
            layout.addWidget(self.text)
            self.timer = QTimer(self)
            self.timer.timeout.connect(self.reload)
            self.timer.start(2000)
            self.reload()

        def reload(self):
            try:
                self.text.setPlainText(core.tail_log(self.path, 200))
                bar = self.text.verticalScrollBar()
                bar.setValue(bar.maximum())
            except Exception:
                pass

    class Supervisor(QObject):
        """The desktop tick: liveness, restart, update, reload."""

        status = Signal(bool, bool)
        note = Signal(str)
        reload = Signal()
        updated = Signal(str)

        def __init__(self, shell_settings, start_now):
            super().__init__()
            self._settings = shell_settings
            self._start_now = start_now
            self._busy = False
            self._check_at = 0.0
            self._restart_at = 0.0
            self._update_pending = None
            self._update_at = 0.0
            self._unanswered = 0
            self._jawn_checked_at = 0.0
            self._jawn_up = False
            self._ble_checked_at = 0.0
            self._ble_up = False
            self._version = self._manager_version()
            self._timer = QTimer(self)
            self._timer.timeout.connect(self.tick)

        def start(self):
            self._timer.start(2000)
            QTimer.singleShot(800, self.tick)

        def _manager_version(self):
            try:
                with open(os.path.join(self._settings["jawn_dir"], "VERSION"),
                          encoding="utf-8") as fh:
                    return fh.read().strip()
            except OSError:
                return ""

        def tick(self):
            if self._busy:
                return
            self._busy = True
            threading.Thread(target=self._work, daemon=True).start()

        def _work(self):
            try:
                shell_settings = self._settings
                jawn_dir = shell_settings["jawn_dir"]
                with_ble = bool(shell_settings.get("ble_with_jawn", True))
                if self._start_now:
                    self._start_now = False
                    if not core.jawn_up(jawn_dir):
                        core.start_all(jawn_dir, with_ble)
                        self.note.emit("started jawn")
                        # The ticket/Manager load can have run before the port
                        # answered; load it again once the tree is up.
                        self.reload.emit()
                now = time.monotonic()
                if health_due(now, self._jawn_checked_at) or not self._jawn_up:
                    self._jawn_checked_at = now
                    jawn = core.jawn_up(jawn_dir)
                elif not core.jawn_listening(jawn_dir):
                    jawn = False
                    self._jawn_checked_at = 0.0
                else:
                    jawn = True
                self._jawn_up = jawn
                if not jawn:
                    # A restart another process began was not marked here.
                    core.jawn_booting()
                if health_due(now, self._ble_checked_at):
                    self._ble_checked_at = now
                    self._ble_up = core.ble_up()
                self.status.emit(jawn, self._ble_up)
                now = time.monotonic()
                if now - self._check_at >= 60:
                    self._check_at = now
                    # A wedged master leaves the workers holding the port:
                    # port_open says "up" while every page hangs, so ask the
                    # house's own health route. Two silent checks in a row is
                    # a restart - unless a game holds the panel, where a slow
                    # answer is just llvmpipe.
                    if core.jawn_health(jawn_dir, timeout=3.0) is not None or not jawn:
                        self._unanswered = 0
                    elif not core.game_running():
                        self._unanswered += 1
                    if (self._unanswered >= 2
                            and now - self._restart_at >= 300):
                        self._unanswered = 0
                        self._restart_at = now
                        core.mark_start_requested()
                        self.status.emit(False, ble)
                        ok, message = core.restart_all(jawn_dir, with_ble)
                        self.note.emit(
                            "restarted a manager that stopped answering"
                            if ok else ("restart failed: %s" % message))
                        if ok:
                            self.reload.emit()
                        jawn = core.jawn_up(jawn_dir)
                    if jawn and now - self._restart_at >= 300:
                        stale = core.version_mismatch(jawn_dir)
                        if stale:
                            running, disk = stale
                            self._restart_at = now
                            # This tick blocks until the tree answers again, so
                            # tell the tray now: amber for the restart, not the
                            # green it last saw.
                            core.mark_start_requested()
                            self.status.emit(False, ble)
                            ok, message = core.restart_all(jawn_dir, with_ble)
                            self.note.emit(
                                ("restarted %s -> %s" % (running, disk))
                                if ok else ("restart failed: %s" % message))
                            jawn = core.jawn_up(jawn_dir)
                    newer = core.auto_update_available(shell_settings)
                    if newer:
                        if (self._update_pending == newer
                                and now - self._update_at >= 55):
                            self._update_pending = None
                            ok, name, _code = core.apply_update(shell_settings)
                            if ok:
                                self.updated.emit(name or "")
                            else:
                                self.note.emit("app update could not be applied")
                        else:
                            self._update_pending = newer
                            self._update_at = now
                    else:
                        self._update_pending = None
                    # A completed update is the page's own to take: after the
                    # restart its socket reconnects and the revision handler
                    # offers the press-to-update note (Auto-reload moves it to a
                    # hidden tab only when the person chose that in Configure).
                    # Reloading the view from here took the page away mid-show,
                    # so this records that the manager moved and leaves the
                    # choice with the person.
                    running = core.running_version(jawn_dir)
                    if running and running != self._version:
                        self._version = running
                        self.note.emit("running %s" % running)
            finally:
                self._busy = False

    class UiRelay(QObject):
        """A main-thread landing point for signals emitted by the tick thread."""

        @Slot(bool, bool)
        def status(self, jawn_up, ble_up):
            tray_status(jawn_up, ble_up)

        @Slot(str)
        def note(self, text):
            sys.stderr.write("jawnos-qt: %s\n" % text)

        @Slot(str)
        def updated(self, _name):
            restart_self()

        @Slot()
        def reload(self):
            QTimer.singleShot(6000, reload_view)

    tray = None
    tray = None
    if not args.probe and not args.no_tray:
        tray = make_tray()
    tray_holder["tray"] = tray
    app.setQuitOnLastWindowClosed(tray is None)
    view._tray = tray

    if not args.probe:
        supervisor = Supervisor(
            settings,
            start_now=(not args.url and not args.no_start))
        relay = UiRelay()
        supervisor.reload.connect(relay.reload)
        supervisor.updated.connect(relay.updated)
        supervisor.note.connect(relay.note)
        if tray is not None:
            supervisor.status.connect(relay.status)
        supervisor.start()

    load_failures = {"n": 0}
    # A navigation that never completes is the worst state this view can be
    # in: the last page stays on screen and every press goes nowhere. When the
    # Manager's socket accepts but no worker answers, Chromium can wait for
    # minutes, so the shell sets its own deadline: stop the load, say so on
    # the dark page, and keep retrying until the Manager answers again.
    LOAD_TIMEOUT_MS = 20000
    RETRY_MS = 10000
    nav = {"stalled": False, "retry": None, "drawing_error": False, "answered_error": False}
    nav_guard = QTimer()
    nav_guard.setSingleShot(True)
    retry_timer = QTimer()
    retry_timer.setSingleShot(True)

    def retry_navigation(target):
        nav["retry"] = target
        retry_timer.start(RETRY_MS)

    def retry_fire():
        if content_view_state.get("coordinator_retired"):
            return
        if nav["retry"]:
            _set_view_url(nav["retry"])

    retry_timer.timeout.connect(retry_fire)

    def show_unanswered(target):
        if content_view_state.get("coordinator_retired"):
            return
        if args.probe or not target:
            return
        # Drawing the dark page is a load of its own, and a successful
        # loadFinished clears nav["retry"] and stops the retry timer. Left
        # unmarked, that cancelled the very retry the hint promises, and the
        # window sat on "The Manager did not answer" until someone pressed
        # Try again. Mark this one load so on_load leaves the retry armed.
        nav["drawing_error"] = True
        try:
            page.setHtml(errorpage.dark_page(
                "The Manager did not answer.",
                target,
                hint="It may be starting or restarting. Press Try again, or "
                     "wait: this page retries by itself."))
        except Exception:
            nav["drawing_error"] = False
        retry_navigation(target)

    def on_stall():
        if content_view_state.get("coordinator_retired"):
            return
        nav["stalled"] = True
        try:
            view.stop()
        except Exception:
            pass
        load_failures["n"] += 1
        show_unanswered(manager or url)

    nav_guard.timeout.connect(on_stall)

    def load_begun():
        if content_view_state.get("coordinator_retired"):
            return
        # Each navigation starts clean: an HTTP answer from the last load must
        # not excuse a real failure in this one.
        nav["answered_error"] = False
        nav_guard.start(LOAD_TIMEOUT_MS)

    def on_loading(info):
        if content_view_state.get("coordinator_retired"):
            return
        # Qt reports a document served under an HTTP error status as a failed
        # load. The locked screen answers 423 with the page the person needs to
        # see, so remember that this failure was the server's answer rather than
        # a Manager that never spoke.
        try:
            if errorpage.answered_by_server(info.status(), info.isErrorPage(), info.errorDomain()):
                nav["answered_error"] = True
        except Exception:
            pass

    page.loadStarted.connect(load_begun)
    if hasattr(page, "loadingChanged"):
        page.loadingChanged.connect(on_loading)

    def settle(_ok):
        nonlocal login_pending, migration_pending
        nonlocal ticket, ticket_used, candidate_tickets, stored_ticket_now
        if content_view_state.get("coordinator_retired"):
            return
        if not _ok and nav.pop("answered_error", False):
            # The server answered with a page under an error status (the locked
            # screen's 423, a 404 document): the Manager did answer, and its own
            # page stays on screen instead of the dark "did not answer" page.
            _ok = True
        if os.environ.get("JAWNOS_QT_DEBUG"):
            sys.stderr.write("qt-load ok=%s title=%r manager=%s pending=%s\n" % (
                _ok, view.title(), view.url().toString().endswith("/manager"), login_pending))
        if not _ok:
            # jawn may still be starting (the supervisor's first tick starts
            # it). Retry the same URL instead of leaving the window empty;
            # after the retries are spent, say so on the dark error page.
            load_failures["n"] += 1
            current = view.url().toString()
            retry = current if current.startswith(("http://", "https://")) else url
            if load_failures["n"] <= 6 and not args.probe:
                QTimer.singleShot(1500, lambda: _set_view_url(retry))
                return
            show_unanswered(retry)
            return
        nav["retry"] = None
        retry_timer.stop()
        load_failures["n"] = 0
        gate = landed_on_gate(view.url().toString(), view.title(), manager)
        if gate_ticket_due(gate_retry["attempts"], ticket, gate, login_pending):
            # The Manager answered with the Gate: the saved ticket mints a
            # session, so open it and land back on the Manager. This is not a
            # launch-only step - a lapsed session reloads the page mid-run too
            # - and the count keeps a refused ticket from looping.
            # A Gate that comes back after a ticket means that ticket was
            # refused (a rotated app ticket still in the keyring). Try the
            # tree's ticket next, and persist whichever one works.
            gate_retry["attempts"] += 1
            ticket = gate_ticket_choice(gate_retry["attempts"] - 1, candidate_tickets) or ticket
            ticket_used = ticket
            ticket_won["ok"] = False
            login_pending = True
            _set_view_url(ticket)
            return
        if login_pending:
            # The ticket page mints the session cookie; give it a moment, the
            # same 1.5 s the WebKit shell allows, then load the Manager on the
            # ticket's own host (where the cookie is scoped). A rotated ticket
            # is answered with the denial drawing instead of the Box Office
            # splash, so ask the page: only a page without it counts as won
            # and may be written back over the keyring.
            login_pending = False
            ticket_won["ok"] = False

            def ticket_page_loaded(refused):
                ticket_won["ok"] = not refused

            try:
                view.page().runJavaScript(
                    "!!document.querySelector('.denial_image')",
                    ticket_page_loaded)
            except Exception:
                pass
            QTimer.singleShot(1500, lambda: _set_view_url(manager))
            return
        current = urlparse(view.url().toString())
        on_manager = (manager and current.hostname == host
                      and (current.port or 443) == port)
        if on_manager and not gate:
            # A Manager page that loaded proves the session was minted again,
            # so the next lapse starts a fresh Gate episode. If the session was
            # won by a ticket - and that ticket is not the one already stored -
            # keep it: the next launch then starts clean instead of meeting the
            # rotated ticket again.
            if ticket_won["ok"] and ticket_used and ticket_used != stored_ticket_now:
                stored_ticket_now = ticket_used
                candidate_tickets = [ticket_used] + [
                    t for t in candidate_tickets if t != ticket_used]
                ticket = ticket_used
                call_core(lambda t=ticket_used: store_ticket(t))
            ticket_won["ok"] = False
            gate_retry["attempts"] = 0
            # The RTC sidecar (--call): this window exists because the
            # engine the person chose has no RTCPeerConnection, so join the
            # call from here once the Manager page is really up.
            if getattr(args, "call", None) is not None and not getattr(
                    page, "_jawn_call_fired", False):
                page._jawn_call_fired = True
                try:
                    page.runJavaScript(_CALL_JOIN_JS % json.dumps(args.call))
                except Exception:
                    pass
        if migration_pending and on_manager:
            migration_pending = False
            _path, data = webkit_localstorage(host, port)
            if data:
                def migrated(result):
                    if str(result) == "migrated" and not reloaded["done"]:
                        reloaded["done"] = True
                        QTimer.singleShot(250, view.reload)
                page.runJavaScript(_MIGRATE_JS % json.dumps(data), migrated)
            return
        if kick is not None:
            QTimer.singleShot(1200, kick)

    def on_load(_ok):
        nav_guard.stop()
        if nav.pop("drawing_error", False):
            # the dark page finished drawing: the retry armed beside it is the
            # only thing that brings the Manager back, so it must survive this
            # load. The hint on that page says so.
            nav["stalled"] = False
            return
        if not _ok and nav["stalled"]:
            # view.stop() from the deadline: the dark page is already drawn
            nav["stalled"] = False
            return
        nav["stalled"] = False
        if not _ok:
            # loadingChanged names the failure's domain just after loadFinished,
            # so give it that one turn before deciding the Manager is silent.
            QTimer.singleShot(0, lambda: settle(_ok))
            return
        settle(_ok)

    page.loadFinished.connect(on_load)

    if args.url:
        url = args.url
    elif ticket:
        # The Manager, on the ticket's host; the Gate check above hands over to
        # the ticket if this profile no longer holds the session.
        url = manager or ticket
    elif args.probe:
        url = _probe_url()
    else:
        url = manager
    view.setUrl(QUrl(url))
    if args.probe:
        view.resize(800, 600)
        view.show()
    elif settings.get("fullscreen"):
        _fill_screen(app, view)
    elif settings.get("maximized"):
        view.showMaximized()
    else:
        view.show()

    # Serve the single-instance socket now the window is showing: a second
    # launch's focus request is pumped onto this GUI thread, where touching
    # the window is safe.
    control_server = None
    control_timer = None
    if control_listener is not None:
        def _focus_window():
            show_window()
            return True
        control_server = single_instance.FocusServer.start_listener(
            control_listener, control_path, _focus_window)
        control_timer = QTimer()
        control_timer.setInterval(25)
        control_timer.timeout.connect(control_server.pump)
        control_timer.start()

    def _close_shell_pages():
        """Destroy every page before the application releases the profile.

        A ``QWebEnginePage`` must never outlive its ``QWebEngineProfile``. The
        profile is a child of the application (one per process, created above),
        but the pages are children of windows, so their destruction order at
        exit is not guaranteed. Qt aborts the renderer when a profile goes with
        a page still alive ("Release of profile requested but WebEnginePage
        still not deleted"), leaving a black window. Delete every JawnOS view
        and its page here, flush the queued deletions, then let the profile go.
        """
        if gaze_overlay.get("widget") is not None:
            try:
                gaze_overlay["widget"].close()
                gaze_overlay["widget"].deleteLater()
            except Exception:
                pass
            gaze_overlay["widget"] = None
            gaze_overlay["screen"] = None
        # The native video children are child widgets, not top-level ones, so
        # the sweep below cannot see them. Forget each before any page or the
        # profile is released, the same ordering as the views themselves.
        for teardown in list(video_embeds["teardowns"]):
            try:
                teardown()
            except Exception:
                pass
        # Native picture windows are top-level widgets too: close them after
        # the page children and before the profile is released.
        for teardown in list(video_native_hosts["teardowns"]):
            try:
                teardown()
            except Exception:
                pass
        for widget in QApplication.topLevelWidgets():
            if not isinstance(widget, QWebEngineView):
                continue
            try:
                widget.close()
            except Exception:
                pass
            try:
                owned = widget.page()
                if owned is not None:
                    owned.deleteLater()
            except Exception:
                pass
            try:
                widget.deleteLater()
            except Exception:
                pass
        try:
            QApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
            profile.deleteLater()
            QApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
        except Exception:
            pass

    code = app.exec()
    closing["now"] = True
    if control_server is not None:
        control_server.stop()
    _close_shell_pages()
    companion.session_stop()
    return code


if __name__ == "__main__":
    raise SystemExit(main())
