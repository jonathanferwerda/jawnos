"""Embed the JawnOS web UI using WebKitGTK -- the opt-in second engine.

The default shell is ``qt_shell`` (Qt WebEngine / Chromium), which has WebRTC.
This view is the engine a person picks in either control panel
(``--engine webkit``), and the fallback when PySide6/Qt WebEngine is absent.
Browse and the session bar remain Qt; this is the manager view only.

WebRTC here is build-dependent and probed, never assumed: Debian's
WebKitGTK build has no ``RTCPeerConnection`` at all (measured 2026-12), so
calls in this view open the Qt sidecar (``bridge.sidecar_argv``) instead of
opening a peer connection that cannot exist. See
``docs/webengine-interface.md`` for the measured matrix.
Why not the other embedded options:

* **Chromium DevTools Protocol** (the "endpoint framework") does not embed a
  browser -- it drives a *separate* Chrome process over a socket. You can fake
  an embedded look by positioning a borderless window, but it is not inside
  our app, and it drags a full Chromium around.
* **CEF** (Chromium Embedded Framework) is a real embedded Chromium and is the
  most faithful, but it is a large bundled dependency and there is no binding
  for this Python (3.14) on this machine. Qt WebEngine gets the same engine
  through a maintained Python binding.
* **WebKitGTK** is the embeddable view that ships with GTK on Linux, and the
  one this module uses.

Camera, microphone and location all work in WebKitGTK, with two caveats: the
features must be enabled and each origin must be granted permission (both done
here), and capture depends on the distro's GStreamer capture plugins while
location depends on GeoClue. Geolocation is granted only on a machine that
really carries a GPS receiver (see :func:`_has_gps`): with none, GeoClue answers
with the ISP's coarse position, which the house disregards, so it is denied.
If a site asks for something we do not recognise, we deny it by default.
"""

import glob
import json
import math
import os
import sys
import time
from urllib.parse import urljoin, urlparse

from . import DESKTOP_DIR, bridge, core, trust  # noqa: E402
from . import engine as engines  # noqa: E402
from .bridge import (  # noqa: E402
    BROWSE_BRIDGE_JS as _BROWSE_BRIDGE_JS,
    DESKTOP_MARKER_JS,
    MEDIA_MONITOR_JS as _MEDIA_MONITOR_JS,
    app_public_pem as _app_public_pem,
    app_sign_b64 as _app_sign_b64,
    browse_launcher,
)

# One shared context so the session cookie survives window closes and reloads.
_context = None

# Intel Gen9 (Skylake) display IDs. WebKitGTK 2.52 marks
# hardware-acceleration-policy deprecated and ignores it, so the view is always
# GPU-composited. On these GPUs under X11/Xfwm the accelerated backing store
# corrupts the window as soon as another program forces a redraw (the table's
# HD 530 does it), and the corruption stays until the app is restarted. Default
# those machines to the software path; JAWNOS_GPU=1 (environment or
# webkit.env) opts back in.
_SKYLAKE_IDS = frozenset({
    "0x1902", "0x1906", "0x190b", "0x190e",
    "0x1912", "0x1916", "0x191b", "0x191d", "0x191e",
    "0x1921", "0x1923", "0x1926", "0x1927", "0x192a", "0x192b",
    "0x1932", "0x193a", "0x193b", "0x193d",
})

# WebKitGTK 2.52's complete set of software-renderer switches, read by
# libwebkit2gtk when it initialises. The live image sets all three in
# ~/.config/jawnos/webkit.env; treating them as one group is what lets
# JAWNOS_GPU=1 opt back out of the file's defaults (see _apply_webkit_env).
_SOFTWARE_RENDERER_KEYS = (
    "WEBKIT_DISABLE_COMPOSITING_MODE",
    "WEBKIT_DISABLE_DMABUF_RENDERER",
    "WEBKIT_SKIA_ENABLE_CPU_RENDERING",
)

# GPU-path workarounds copied in from webkit.env that JAWNOS_GPU=1 should also
# drop. Forcing WebKit's DMABUF renderer onto shared memory is the virtio-gpu
# fix; a real GPU can take the plain path.
_GPU_WORKAROUND_KEYS = (
    "WEBKIT_DMABUF_RENDERER_FORCE_SHM",
)


def _is_skylake_x11():
    """True on an X11 session whose display is an Intel Skylake GPU.

    Wayland is excluded: its compositor path does not share the X11 backing
    store that corrupts, and the machines that work today use newer Intel GPUs
    or Wayland."""
    if os.environ.get("WAYLAND_DISPLAY"):
        return False
    session = (os.environ.get("XDG_SESSION_TYPE") or "").strip().lower()
    if session and session != "x11":
        return False
    if not os.environ.get("DISPLAY"):
        return False
    for path in glob.glob("/sys/class/drm/card*/device"):
        name = os.path.basename(os.path.dirname(path))
        if not name.startswith("card") or not name[4:].isdigit():
            continue
        try:
            with open(os.path.join(path, "vendor"), "r", encoding="ascii") as fh:
                vendor = fh.read().strip().lower()
            if vendor != "0x8086":
                continue
            with open(os.path.join(path, "device"), "r", encoding="ascii") as fh:
                device = fh.read().strip().lower()
        except OSError:
            continue
        if device in _SKYLAKE_IDS:
            return True
    return False


def _is_intel_x11():
    """True on an X11 session whose display is any Intel GPU."""
    if os.environ.get("WAYLAND_DISPLAY"):
        return False
    session = (os.environ.get("XDG_SESSION_TYPE") or "").strip().lower()
    if session and session != "x11":
        return False
    if not os.environ.get("DISPLAY"):
        return False
    for path in glob.glob("/sys/class/drm/card*/device"):
        name = os.path.basename(os.path.dirname(path))
        if not name.startswith("card") or not name[4:].isdigit():
            continue
        try:
            with open(os.path.join(path, "vendor"), "r", encoding="ascii") as fh:
                if fh.read().strip().lower() == "0x8086":
                    return True
        except OSError:
            continue
    return False


def _truthy(value):
    """A shell-style boolean: unset, empty, 0/false/no/off are false."""
    return bool(value) and value.strip().lower() not in ("0", "false", "no", "off")


def _apply_webkit_env():
    """Apply WebKit environment overrides from webkit.env and safe defaults.

    WebKit reads these when it initialises, so they have to be in the
    environment before the WebKit typelib is imported (the import sits below
    this call on purpose). The file (one KEY=VALUE per line, '#' comments) is
    an escape hatch for rendering and video tuning without editing code -- e.g.
    WEBKIT_DISABLE_COMPOSITING_MODE=1 on an X11/Intel driver that corrupts the
    window when another program forces a redraw, or
    WEBKIT_DISABLE_DMABUF_RENDERER=1 on a driver that mishandles the DMA-BUF
    renderer. Existing environment variables always win over the file.

    JAWNOS_GPU=1 (environment or file) asks for the GPU path. It suppresses the
    automatic Skylake/X11 fallback and drops the file's three software-renderer
    switches, so a machine that shares the live image's webkit.env can opt back
    in. A switch set in the real environment is never dropped: only values this
    function copied in from the file are removed.

    On Intel X11 the VA-API H.264 decoder (vah264dec) corrupts the decoded
    picture; only the decoder is demoted to software, so compositing stays on
    the GPU and the Music picture keeps its rate and resolution."""
    values = {}
    path = os.path.join(core.config_dir(), "webkit.env")
    try:
        with open(path, "r", encoding="utf-8") as fh:
            lines = fh.readlines()
    except OSError:
        lines = []
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        values[key.strip()] = value.strip()
    real = set(os.environ)
    for key, value in values.items():
        if key not in real:
            os.environ[key] = value
    if _truthy(os.environ.get("JAWNOS_GPU")):
        for key in _SOFTWARE_RENDERER_KEYS + _GPU_WORKAROUND_KEYS:
            if key not in real:
                os.environ.pop(key, None)
        return
    if _is_skylake_x11():
        os.environ.setdefault("WEBKIT_DISABLE_COMPOSITING_MODE", "1")
        os.environ.setdefault("WEBKIT_SKIA_ENABLE_CPU_RENDERING", "1")
    # The VA-API H.264 decoder (vah264dec) corrupts the Music picture on Intel
    # X11 (measured on Alder Lake Iris Xe, 2026-12-14: the engine stream and its
    # timestamps were clean and VLC played the source smoothly, yet WebKit's
    # decoded picture broke up). Keep GPU compositing and demote only the
    # decoder to software avdec_h264, which is cheap at Music's sizes.
    if "GST_PLUGIN_FEATURE_RANK" not in os.environ and _is_intel_x11():
        os.environ["GST_PLUGIN_FEATURE_RANK"] = "vah264dec:0"


# Apply before importing WebKit: loading the typelib is when libwebkit2gtk
# reads the renderer switches. Do not move this call below the gi imports.
_apply_webkit_env()


def _software_rendering():
    """Whether the view is on WebKit's software path (see _apply_webkit_env).

    Read after _apply_webkit_env has run, so the answer includes the live
    image's webkit.env and the Skylake/X11 fallback. Only the software path
    needs WebViewPanel's extra resize repaint: the GPU path presents whole
    frames through the compositor."""
    return any(_truthy(os.environ.get(key)) for key in _SOFTWARE_RENDERER_KEYS)


import gi  # noqa: E402

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
gi.require_version("WebKit2", "4.1")
from gi.repository import Gdk, GdkPixbuf, GLib, Gtk, WebKit2  # noqa: E402
try:
    import cairo  # noqa: E402
except Exception:  # pragma: no cover - GTK3 needs pycairo for drawing
    cairo = None

from . import gps, keepawake, native_apps, native_windows  # noqa: E402


_native_icon_cache = {}


def _native_icon_data(name):
    """One desktop entry's icon, rendered through the GTK icon theme as a data URI."""
    kind, value = native_apps.icon_lookup_kind(name)
    if not value:
        return ""
    if value in _native_icon_cache:
        return _native_icon_cache[value]
    data = ""
    try:
        import base64
        pixbuf = None
        if kind == "file":
            pixbuf = GdkPixbuf.Pixbuf.new_from_file_at_scale(value, 32, 32, True)
        else:
            theme = Gtk.IconTheme.get_default()
            info = theme.lookup_icon(value, 32, 0) if theme is not None else None
            if info is not None:
                pixbuf = info.load_icon()
        if pixbuf is not None:
            ok, blob = pixbuf.save_to_bufferv("png", [], [])
            if ok and blob:
                data = ("data:image/png;base64,"
                        + base64.b64encode(bytes(blob)).decode("ascii"))
    except Exception:
        data = ""
    _native_icon_cache[value] = data
    return data


def _context_get():
    global _context
    if _context is None:
        _context = WebKit2.WebContext.get_default()
        # Cache like a desktop browser, not a viewer (the default is the minimal
        # document-viewer model). A heavy page -- the music library fires a
        # thumbnail request per song -- then comes mostly from disk on the next
        # visit instead of being fetched again.
        try:
            _context.set_cache_model(WebKit2.CacheModel.DOCUMENT_BROWSER)
        except Exception:
            pass
    return _context


def manager_url(jawn_dir, ticket=None):
    """Where the manager lives -- on the host the login happened on.

    jawn mints a ticket for the machine's ``domain`` (e.g.
    ``https://oldtop.example.com:3000/box_office/..``), and its ``/box_office``
    route redirects to ``https://<that host>:<working port>/manager``. The
    session cookie is scoped to that host, so the manager must be loaded from it
    too: navigating on to the loopback address is a *different origin* with no
    cookie, which shows the login gate. Fall back to loopback when there is no
    ticket to read a host from (a plain local launch)."""
    port = core.jawn_working_port(jawn_dir)
    if ticket:
        try:
            host = urlparse(ticket).hostname or "127.0.0.1"
        except ValueError:
            host = "127.0.0.1"
    else:
        host = core.manager_host()
    # A live image opens its own desktop without the gate: the manager trusts
    # its loopback while "live" is set, and an installed disk (the flag
    # removed) gets the gate back.
    return "https://%s:%d/manager" % (host, port)


def _has_gps(jawn_dir):
    """Whether this machine really carries a GPS receiver (see gps.py)."""
    return gps.has_gps(jawn_dir)


def _js_string(result):
    """The JS value a script-message handler received, as text.

    WebKit2's signal passes a WebKitJavascriptResult (<= 2.39) or a JSCValue
    (>= 2.40); accept either."""
    for getter in ("get_js_value", "get_value"):
        try:
            return getattr(result, getter)().to_string()
        except Exception:
            continue
    try:
        return result.to_string()
    except Exception:
        return ""


def ticket_url():
    """The stored login ticket, if any.

    Prefers the encrypted store (keyring, else a Fernet file); falls back to the
    gitignored live token a checkout may keep in .shots/ticket.txt."""
    try:
        from . import secrets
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


def _ticket_candidates(jawn_dir):
    """Every login ticket this launch may try, best first (Qt's list)."""
    try:
        from .qt_shell import ticket_candidates
        return ticket_candidates(jawn_dir)
    except Exception:
        ticket = ticket_url()
        return [ticket] if ticket else []


def _store_ticket(url):
    """Persist a ticket that just proved itself (Qt's store-back)."""
    try:
        from .qt_shell import store_ticket
        return store_ticket(url)
    except Exception:
        try:
            from . import secrets
            return secrets.store(url)
        except Exception:
            return False, ""


class GazeOverlay:
    """A frameless, click-through ring drawn above every window (GTK)."""

    SIZE = 48

    def __init__(self, screen, monitor=0):
        self._screen = screen
        self._monitor = monitor
        self._locked = False
        self._dwell = 0.0
        self._drag = False
        self._edge = ""
        self.window = Gtk.Window(type=Gtk.WindowType.TOPLEVEL)
        win = self.window
        win.set_decorated(False)
        win.set_resizable(False)
        win.set_accept_focus(False)
        win.set_focus_on_map(False)
        win.set_skip_taskbar_hint(True)
        win.set_skip_pager_hint(True)
        win.set_keep_above(True)
        try:
            win.set_type_hint(Gdk.WindowTypeHint.NOTIFICATION)
        except Exception:
            pass
        try:
            visual = screen.get_rgba_visual()
            if visual is not None:
                win.set_visual(visual)
            win.set_app_paintable(True)
        except Exception:
            pass
        self.area = Gtk.DrawingArea()
        self.area.set_size_request(self.SIZE, self.SIZE)
        self.area.connect("draw", self._draw)
        win.add(self.area)
        win.connect("realize", self._realize)
        win.resize(self.SIZE, self.SIZE)

    def _realize(self, *_args):
        try:
            gdkwin = self.window.get_window()
            if gdkwin is not None and cairo is not None:
                gdkwin.input_shape_combine_region(cairo.Region(), 0, 0)
        except Exception:
            pass

    def set_gaze(self, nx, ny, locked=False, dwell=0.0, edge="", drag=False):
        try:
            geo = self._screen.get_monitor_geometry(self._monitor)
            if geo is None:
                raise ValueError("no monitor geometry")
        except Exception:
            geo = Gdk.Rectangle()
            geo.x = geo.y = 0
            geo.width = max(1, self._screen.get_width())
            geo.height = max(1, self._screen.get_height())
        x = geo.x + int(round(nx * geo.width))
        y = geo.y + int(round(ny * geo.height))
        self._locked = bool(locked)
        try:
            self._dwell = max(0.0, min(1.0, float(dwell or 0.0)))
        except (TypeError, ValueError):
            self._dwell = 0.0
        self._drag = bool(drag)
        self._edge = str(edge or "")
        self.window.move(x - self.SIZE // 2, y - self.SIZE // 2)
        self.area.queue_draw()

    def _draw(self, widget, cr):
        if cairo is not None:
            cr.set_operator(cairo.OPERATOR_SOURCE)
            cr.set_source_rgba(0, 0, 0, 0)
            cr.paint()
            cr.set_operator(cairo.OPERATOR_OVER)
        else:
            cr.set_source_rgba(0, 0, 0, 0)
            cr.paint()
        w = widget.get_allocated_width()
        h = widget.get_allocated_height()
        cx, cy = w / 2.0, h / 2.0
        radius = min(w, h) / 2.0 - 4
        if self._dwell > 0 and not self._locked:
            cr.set_source_rgba(1.0, 0.8, 0.0, 0.10 + 0.35 * self._dwell)
            cr.arc(cx, cy, radius, 0, 2 * math.pi)
            cr.fill()
        cr.set_source_rgba(0, 0, 0, 0.59)
        cr.set_line_width(4)
        cr.arc(cx, cy, radius, 0, 2 * math.pi)
        cr.stroke()
        if self._locked:
            cr.set_source_rgba(0.604, 0.604, 0.604, 1.0)
            cr.set_dash([4, 3])
        else:
            cr.set_source_rgba(1.0, 0.8, 0.0, 1.0)
            cr.set_dash([])
        cr.set_line_width(2)
        cr.arc(cx, cy, radius, 0, 2 * math.pi)
        cr.stroke()
        if self._drag:
            cr.set_source_rgba(1.0, 0.8, 0.0, 1.0)
            cr.arc(cx, cy, 3, 0, 2 * math.pi)
            cr.fill()
        return False


_gaze_overlay = {"overlay": None}


def _gaze_overlay_command(message, panel):
    """Show, move or hide the native gaze ring over other windows (GTK)."""
    op = message.get("op")
    holder = _gaze_overlay
    overlay = holder.get("overlay")
    if op == "hide":
        if overlay is not None:
            try:
                overlay.window.hide()
            except Exception:
                pass
        return True
    if op != "show":
        return False
    try:
        nx = float(message.get("nx"))
        ny = float(message.get("ny"))
    except (TypeError, ValueError):
        return False
    if not (math.isfinite(nx) and math.isfinite(ny)):
        return False
    nx = max(0.0, min(1.0, nx))
    ny = max(0.0, min(1.0, ny))
    screen = None
    monitor = 0
    try:
        screen = panel.get_screen() if panel is not None else None
    except Exception:
        screen = None
    if screen is None:
        try:
            screen = Gdk.Screen.get_default()
        except Exception:
            screen = None
    if screen is None:
        return False
    try:
        top = panel.get_toplevel() if panel is not None else None
        gdkwin = top.get_window() if isinstance(top, Gtk.Window) else None
        if gdkwin is not None:
            monitor = screen.get_monitor_at_window(gdkwin)
        else:
            monitor = screen.get_primary_monitor()
    except Exception:
        monitor = 0
    try:
        if overlay is None:
            overlay = GazeOverlay(screen, monitor)
            holder["overlay"] = overlay
        else:
            overlay._screen = screen
            overlay._monitor = monitor
        overlay.set_gaze(nx, ny,
                         locked=bool(message.get("locked")),
                         dwell=message.get("dwell"),
                         edge=message.get("edge"),
                         drag=bool(message.get("drag")))
        if not overlay.window.get_visible():
            overlay.window.show_all()
    except Exception:
        return False
    return True


class WebViewPanel(Gtk.Box):
    """The embedded JawnOS view: a compact nav strip over the WebView.

    A Gtk.Box, not a window, so it can be the main area of the dashboard (the
    "one app": Dashboard and JawnOS tabs) as well as a window of its own. There
    is deliberately no address bar -- the session comes from the stored ticket,
    so there is no URL for the user to type or read.
    """

    def __init__(self, settings, start_url=None, manager_url_override=None, seed_device_uuid=None):
        super().__init__(orientation=Gtk.Orientation.VERTICAL)
        self.settings_data = settings
        # A peer's Manager opens in a window of its own: the URL is already the
        # manager, so it is not rebuilt from the local working port, and the
        # device id is seeded into the peer's own localStorage so its app gate
        # can sign this install in.
        self._manager_url_override = manager_url_override
        self._seed_device_uuid = seed_device_uuid
        self._remote_windows = []
        # A JawnOS manager window may ask the app to open another machine's
        # window. The page-origin check in _on_message keeps a public page from
        # doing it; a peer's manager is still a JawnOS manager, so Go inside a
        # peer window is a legitimate use.
        self._can_open_windows = True
        self._fullscreen = False
        # True when the window's fullscreen was asked for by the page (a video),
        # so leaving the video restores it -- but an F11 fullscreen survives.
        self._page_fullscreen = False
        # Set by the dashboard: the page's admin-console icon calls it to come
        # back to the control panel.
        self.on_admin = None
        # Holds the screensaver off while this view is playing media.
        self._inhibitor = keepawake.ScreensaverInhibitor()
        # Media state from the page's own monitor and from WebKit's audio
        # property; either one holds the screen awake.
        self._js_media = {}
        self._webkit_audio = False
        # The pending full-repaint timeout (see _schedule_full_repaint).
        self._repaint_source = 0
        # Native update poll (see _poll_for_update): the page's own sockets
        # are the usual revision path, but a hidden page may not run them.
        self._update_poll_source = 0
        # Engine capabilities: the declared floor until the first finished
        # load probes the page (see _probe_caps).
        self._caps = engines.declared_capabilities("webkit")
        self._caps_probed = False
        self.connect("destroy", self._on_destroy)

        self.view = WebKit2.WebView.new_with_context(
            self._window_context(manager_url_override))
        self._configure(self.view)
        self.pack_start(self.view, True, True, 0)

        # The software path (no compositor) presents through GTK damage
        # regions. A virtual display (QEMU/virtio, no GPU) can leave a stale
        # horizontal band after a resize or a tab reveal because the newly
        # exposed area was never marked damaged. Ask for a whole-widget
        # repaint whenever the size settles, and again when the monitor layout
        # changes. On the GPU path the compositor presents whole frames, so
        # _software_rendering keeps this off there (see _apply_webkit_env).
        self.view.connect("size-allocate", self._on_view_size_allocate)
        self.view.connect("map", self._on_view_map)
        try:
            screen = self.get_screen() or Gdk.Screen.get_default()
            if screen is not None:
                screen.connect("monitors-changed", self._on_monitors_changed)
        except Exception:
            pass

        # The ticket URL logs in and redirects; loading it and then heading to
        # /manager guarantees the session cookie is set even if the ticket page
        # does not redirect on its own. The manager is addressed on the ticket's
        # own host, where that cookie is scoped (see manager_url). The ticket URL
        # is kept so a gated landing can go through it again for a fresh session.
        # Ticket candidates, best first (stored, then the tree's .shots):
        # a rotation leaves the stored ticket refused while the tree's is
        # fresh, and reusing the dead one loops the Gate forever. The Qt
        # shell heals the same way (ticket_candidates + store-back).
        self._ticket_candidates = [] if start_url else _ticket_candidates(
            settings.get("jawn_dir"))
        self._ticket_index = 0
        self._ticket_stored = False
        login = self._ticket_candidates[0] if self._ticket_candidates else None
        self._login_url = login
        self._manager_url = manager_url_override or manager_url(settings["jawn_dir"], start_url or login)
        self._manager_host = urlparse(self._manager_url).hostname or "127.0.0.1"
        # Geolocation is offered only where there is a real receiver (see _has_gps).
        self._gps = _has_gps(settings.get("jawn_dir"))
        # The certificate anchors live under this tree; record it before any
        # page exists so a TLS error can consult them (qt_shell does the same).
        trust.set_tree(settings.get("jawn_dir"))
        self._login_pending = bool(login)
        self._gate_retries = 0
        # A reload that lands while the tree is restarting (an update, or a
        # restart) hits a closed port; count the retries so it cannot loop.
        self._load_retries = 0
        self.load(start_url or login or self._manager_url)
        self._update_poll_source = GLib.timeout_add(30000, self._poll_for_update)

    # ---- navigation (no toolbar: the start menu's admin icon comes back here,
    # and the notebook's own tabs are always present) ----

    def view_go_back(self):
        if self.view.can_go_back():
            self.view.go_back()

    def view_reload(self):
        # Bypass the HTTP cache: WebKitGTK happily serves a stale bundle
        # on a soft reload (the Manager bundle URL is unversioned), which
        # left a session running pre-fix page code across version bumps.
        try:
            self.view.reload_bypass_cache()
        except Exception:
            self.view.reload()

    def view_home(self):
        self.load(self._manager_url)

    def _poll_for_update(self):
        """Ask the page to check /manager/health for a new build.

        Native timer, so it fires even when the page is hidden and its own
        timers/sockets are asleep; the page reuses jawnosRevisionArrived,
        which on this shell (jawnos_desktop_app) can only raise the pill --
        never a background reload that takes the glass. No-ops on pages
        without the manager bundle (gate, public sites)."""
        try:
            self.view.evaluate_javascript(
                "window.jawnosNativeHealthCheck && window.jawnosNativeHealthCheck();",
                -1, None, None, None, None, None)
        except Exception:
            pass
        return True

    # ---- fullscreen (drives whichever top-level window holds us) ----

    def _set_fullscreen(self, on):
        top = self.get_toplevel()
        if not isinstance(top, Gtk.Window):
            return
        if on:
            top.fullscreen()
        else:
            top.unfullscreen()

    def _toggle_fullscreen(self):
        self._fullscreen = not self._fullscreen
        self._page_fullscreen = False
        self._set_fullscreen(self._fullscreen)

    def attach_keys(self, window):
        """Handle F11 and the reload keys wherever the focus is."""
        window.connect("key-press-event", self._on_key)
        # The WebView has its own focus and consumes keys before the window
        # handler sees them, so bind the same handler to it as well (F11 and
        # F5/Ctrl+R must work while the page is focused).
        try:
            self.view.connect("key-press-event", self._on_key)
        except Exception:
            pass

    def _on_key(self, _widget, event):
        # F11 is the only way out of the app's fullscreen. Esc must not drop it:
        # Esc belongs to the page (it leaves a video's own fullscreen), and
        # while a video is fullscreen, Esc was taking the whole app with it.
        if event.keyval == Gdk.KEY_F11:
            self._toggle_fullscreen()
            return True
        # Reload the embedded manager without restarting the whole app. The
        # page keeps the bundle it loaded until it is reloaded, so a manager
        # update (a .pl restart does not touch this view) needs this key.
        if event.keyval == Gdk.KEY_F5 or (
            event.keyval in (Gdk.KEY_r, Gdk.KEY_R)
            and (event.state & Gdk.ModifierType.CONTROL_MASK)
        ):
            self.view_reload()
            return True
        return False

    def _on_enter_fullscreen(self, _view):
        # A page (a video) asked for fullscreen. Escalate the window only if the
        # app is not already fullscreen, and remember who did it.
        if not self._fullscreen:
            self._page_fullscreen = True
            self._fullscreen = True
            self._set_fullscreen(True)
        return False

    def _on_leave_fullscreen(self, _view):
        # Only undo the window's fullscreen if the page put it there -- leaving a
        # video must not close an F11 fullscreen.
        if self._page_fullscreen:
            self._page_fullscreen = False
            self._fullscreen = False
            self._set_fullscreen(False)
        return False

    def load(self, url):
        self.view.load_uri(url)

    # ---- webkit wiring ----

    @staticmethod
    def _window_context(manager_url_override):
        """The WebKit context this panel's view runs in.

        The local manager shares the app's default context, where TLS errors
        fail (external sites in the Internet app stay strict too). A peer's
        Manager is a paired machine opened by a signed Go, and its default
        certificate is CN=localhost, which does not name the peer: WebKit's
        per-host allowance cannot rescue that, so the peer window gets its own
        context with TLS errors ignored. The peer rail already trusts the
        pinned key (insecure(1)), and the ticket is the session.
        """
        if not manager_url_override:
            return _context_get()
        try:
            context = WebKit2.WebContext.new()
            context.set_tls_errors_policy(WebKit2.TLSErrorsPolicy.IGNORE)
            return context
        except Exception:
            return _context_get()

    def _configure(self, view):
        s = view.get_settings()
        # Keep the documented default for older WebKitGTK releases. 2.52 marks
        # this property deprecated and ignores it (the view is always GPU
        # composited); _apply_webkit_env's Skylake/X11 fallback is what handles
        # the corruption there. Video and canvas still get an accelerated layer
        # where the policy is honoured, but the whole view is not forced onto
        # the GPU.
        try:
            s.set_property("hardware-acceleration-policy",
                           WebKit2.HardwareAccelerationPolicy.ON_DEMAND)
        except Exception:
            pass
        for prop, value in (
            ("enable-media-stream", True),        # getUserMedia: camera + mic
            ("enable-webrtc", True),
            ("enable-media", True),               # HTML5 <audio>/<video>
            ("media-playback-requires-user-gesture", False),  # allow autoplay
            ("enable-geolocation", True),
            ("enable-developer-extras", True),
            ("enable-html5-local-storage", True),
            ("javascript-can-open-windows-automatically", True),
            # Closer to a desktop browser's feel: momentum scroll, a GPU 2d
            # canvas and speculative DNS. The back/forward page cache is left
            # OFF on purpose: it keeps a whole rendered document alive per
            # history entry, and the manager opens its apps as in-page windows
            # rather than navigating, so there is little to gain and a live DOM
            # to lose. A back press that has to reload is cheap against a
            # permanent copy of the heaviest page.
            #
            # Accelerated 2D canvas stays on: the Skylake/X11 fallback above
            # disables the GPU path there, and other machines benefit from it.
            ("enable-smooth-scrolling", True),
            ("enable-accelerated-2d-canvas", True),
            ("enable-dns-prefetching", True),
            ("enable-page-cache", False),
            ("enable-mediasource", True),
            ("enable-webaudio", True),
        ):
            try:
                s.set_property(prop, value)
            except Exception:
                pass
        # A channel for the page: this view exposes a `jawnos` script-message
        # handler, which the manager's start menu uses to offer a way back to
        # the dashboard. A plain browser has no such handler, so the page hides
        # its icon there.
        try:
            content = view.get_user_content_manager()
            content.register_script_message_handler("jawnos")
            content.connect("script-message-received::jawnos", self._on_message)
            # At document start the page can see that it is running inside the
            # desktop app. universal.js keys its app login off this, the same
            # way the phone keys off the Android bridge.
            content.add_script(WebKit2.UserScript.new(
                DESKTOP_MARKER_JS,
                WebKit2.UserContentInjectedFrames.TOP_FRAME,
                WebKit2.UserScriptInjectionTime.START,
                None, None,
            ))
            # The native gaze overlay is available on this shell; the page
            # draws its ring there instead of only inside the view.
            content.add_script(WebKit2.UserScript.new(
                bridge.GAZE_OVERLAY_JS,
                WebKit2.UserContentInjectedFrames.TOP_FRAME,
                WebKit2.UserScriptInjectionTime.START,
                None, None,
            ))
            # The engine record the page branches on (rtc especially): the
            # declared floor at document start, corrected by _probe_caps
            # after the first load on builds whose WebRTC stack differs.
            content.add_script(WebKit2.UserScript.new(
                engines.caps_js("webkit", self._caps),
                WebKit2.UserContentInjectedFrames.TOP_FRAME,
                WebKit2.UserScriptInjectionTime.START,
                None, None,
            ))
            # The app takes updates through the pill, not by reloading a hidden
            # page: a background reload can take the glass from another window.
            content.add_script(WebKit2.UserScript.new(
                "try { window.jawnos_desktop_app = true; } catch (e) {}",
                WebKit2.UserContentInjectedFrames.TOP_FRAME,
                WebKit2.UserScriptInjectionTime.START,
                None, None,
            ))
            # A peer Manager's page has its own origin and therefore its own
            # localStorage. Seed this install's device id there, so the peer's
            # app-required page can ask this app to sign its login instead of
            # sitting there with no device to name. This window is on this
            # desktop, so this desktop is the client device, even when the
            # Manager it shows belongs to a peer.
            if self._seed_device_uuid:
                content.add_script(WebKit2.UserScript.new(
                    "try { localStorage.setItem('device_uuid', %s); } catch (e) {}"
                    % json.dumps(self._seed_device_uuid),
                    WebKit2.UserContentInjectedFrames.TOP_FRAME,
                    WebKit2.UserScriptInjectionTime.START,
                    None, None,
                ))
            # Tell the app when a video plays, not only when it makes sound.
            content.add_script(WebKit2.UserScript.new(
                _MEDIA_MONITOR_JS,
                WebKit2.UserContentInjectedFrames.TOP_FRAME,
                WebKit2.UserScriptInjectionTime.END,
                None, None,
            ))
        except Exception:
            pass
        # The page -> app channel for "open a native Browse window". A failure
        # here must not disturb the view's other handlers, so it has its own
        # guard.
        try:
            content = view.get_user_content_manager()
            content.register_script_message_handler("jawnos_browse")
            content.connect("script-message-received::jawnos_browse",
                            self._on_browse_message)
            content.add_script(WebKit2.UserScript.new(
                _BROWSE_BRIDGE_JS,
                WebKit2.UserContentInjectedFrames.TOP_FRAME,
                WebKit2.UserScriptInjectionTime.START,
                None, None,
            ))
        except Exception:
            pass
        # WebKitGTK >= 2.52 removed the console-message signal entirely;
        # telemetry is best-effort and must never stop the shell starting
        # (an unguarded connect here crashed every launch on the laptop).
        try:
            view.connect("console-message", self._on_console_message)
        except Exception:
            pass
        view.connect("load-changed", self._on_load_changed)
        view.connect("load-failed", self._on_load_failed)
        view.connect("load-failed-with-tls-errors", self._on_tls_error)
        view.connect("permission-request", self._on_permission)
        # A page (e.g. a video element) asking for fullscreen drives the window.
        view.connect("enter-fullscreen", self._on_enter_fullscreen)
        view.connect("leave-fullscreen", self._on_leave_fullscreen)
        # Hold the screen awake while this view is playing audio or video.
        try:
            view.connect("notify::is-playing-audio", self._on_playing_audio)
        except Exception:
            pass

    # ---- a full repaint after a resize or display change (software path) ----

    def _on_view_size_allocate(self, _view, _allocation):
        if _software_rendering():
            self._schedule_full_repaint()
        return False

    def _on_view_map(self, _view):
        # A notebook tab reveal maps the view again; give it a clean frame.
        if _software_rendering():
            self._schedule_full_repaint()
        return False

    def _on_monitors_changed(self, _screen):
        # A mode, resolution or scale change reallocates every window. The
        # compositor needs a moment to settle before the final size is known.
        if self._software_rendering():
            self._schedule_full_repaint(delay=150)
        return False

    def _schedule_full_repaint(self, delay=50):
        """Coalesce the burst of allocations a resize produces into one draw."""
        if self._repaint_source:
            return
        self._repaint_source = GLib.timeout_add(delay, self._full_repaint)

    def _full_repaint(self):
        self._repaint_source = 0
        try:
            # No area: invalidate the whole widget, so WebKit repaints every
            # tile rather than trusting a damage region that no longer matches
            # the new allocation.
            self.view.queue_draw()
        except Exception:
            pass
        return False

    def _on_destroy(self, *_args):
        if self._repaint_source:
            GLib.source_remove(self._repaint_source)
            self._repaint_source = 0
        if self._update_poll_source:
            GLib.source_remove(self._update_poll_source)
            self._update_poll_source = 0
        self._inhibitor.uninhibit()
        try:
            _gaze_overlay_command({"op": "hide"}, self)
        except Exception:
            pass

    def _on_playing_audio(self, view, _param):
        try:
            self._webkit_audio = bool(view.get_property("is-playing-audio"))
        except Exception:
            self._webkit_audio = False
        self._reconcile_inhibitor()

    def _reconcile_inhibitor(self):
        """Hold the screen awake while either the page or WebKit says media plays."""
        media = self._js_media or {}
        if self._webkit_audio or media.get("audio") or media.get("video"):
            self._inhibitor.inhibit("media playing")
        else:
            self._inhibitor.uninhibit()

    def _probe_caps(self):
        """Ask the loaded page what this build actually carries, once."""
        if self._caps_probed:
            return
        self._caps_probed = True
        probe = (
            "(function () {"
            " var md = navigator.mediaDevices || {};"
            " return JSON.stringify({"
            "  rtc: typeof RTCPeerConnection === 'function',"
            "  getUserMedia: !!md.getUserMedia,"
            "  displayCapture: !!md.getDisplayMedia,"
            "  serviceWorkers: 'serviceWorker' in navigator,"
            "  secure: !!window.isSecureContext"
            " });"
            "})()"
        )
        try:
            self.view.evaluate_javascript(
                probe, -1, None, None, None, self._on_caps_probed, None)
        except Exception:
            pass

    def _on_caps_probed(self, view, result, _data):
        try:
            value = view.evaluate_javascript_finish(result)
        except Exception:
            return
        text = ""
        for getter in ("to_json", "to_string"):
            try:
                text = getattr(value, getter)(0) if getter == "to_json" \
                    else getattr(value, getter)()
                break
            except Exception:
                continue
        try:
            probed = json.loads(text)
            if isinstance(probed, str):
                probed = json.loads(probed)
        except Exception:
            return
        if not isinstance(probed, dict):
            return
        for key in ("rtc", "getUserMedia", "displayCapture", "serviceWorkers"):
            if key not in probed:
                continue
            # Media APIs are absent by design outside a secure context
            # (about:blank, file://): that says nothing about the build,
            # so only the rtc typeof is trusted from an insecure page.
            if key != "rtc" and not probed.get("secure"):
                continue
            self._caps[key] = bool(probed[key])
        try:
            self.view.evaluate_javascript(
                engines.caps_js("webkit", self._caps),
                -1, None, None, None, None, None)
        except Exception:
            pass
        if os.environ.get("JAWNOS_DESKTOP_DEBUG"):
            import sys
            sys.stderr.write("webkit-caps %s\n" % json.dumps(self._caps))

    def _on_console_message(self, _view, message):
        """Route the Music overlay's ``jawnos-mse:`` lines to the state log.

        The Qt shell does the same in ``JawnPage.javaScriptConsoleMessage``;
        without it the bounds audit is invisible in this engine (a black
        video window left no trace on the laptop, 2026-12-12). Other
        console lines keep WebKit's own handling.
        """
        try:
            text = message.get_text() or ""
        except Exception:
            return False
        if text.startswith("jawnos-mse:"):
            try:
                with open(os.path.join(core.state_dir(), "mse.log"), "a",
                          encoding="utf-8") as fh:
                    fh.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), text))
            except OSError:
                pass
            try:
                sys.stderr.write(text + "\n")
            except Exception:
                pass
        return False

    def _on_load_changed(self, view, event):
        if event == WebKit2.LoadEvent.STARTED:
            # A new document starts from the declared floor again (the
            # injected script is fixed at configure time), so let the
            # finished load re-probe and correct it.
            self._caps_probed = False
            return
        if event != WebKit2.LoadEvent.FINISHED:
            return
        self._probe_caps()
        # a load that reached FINISHED is a good one: let a later drop retry again
        self._load_retries = 0
        # The first software-rendered frame can be assembled before the final
        # layout settles; one whole-widget draw after the load clears a band
        # left by an earlier partial frame.
        if _software_rendering():
            self._schedule_full_repaint(delay=200)
        if self._login_pending:
            # WebKit needs a moment to commit the session cookie the ticket set,
            # or the /manager navigation races ahead of it and lands on the
            # login gate ('Gate').
            self._login_pending = False
            GLib.timeout_add(1500, self._after_login)
            return
        # Landing on the gate means the session cookie did not take. Go through
        # the ticket again (which mints a fresh session) rather than re-asking for
        # the manager, which would only gate again. A Manager restart mid-run
        # lands here too (its session secret rotates under the view), and three
        # quick retries can expire inside that window, leaving the Gate up
        # forever (seen on the laptop, 2026-12-12): keep retrying at a slow
        # cadence while the Gate persists, and reset the count on any load
        # that proves the session again.
        if (view.get_title() or "").strip().lower() == "gate":
            self._gate_retries += 1
            delay = 2000 if self._gate_retries <= 3 else 10000
            GLib.timeout_add(delay, self._retry_login)
        else:
            self._gate_retries = 0
            # This load proved the session: persist whichever ticket won,
            # so the next launch (and the next restart's Gate) starts
            # from a live one, as the Qt shell does.
            if self._login_url and not self._ticket_stored:
                self._ticket_stored = True
                _store_ticket(self._login_url)

    def _after_login(self):
        self.load(self._manager_url)
        return False

    def _retry_login(self):
        # Walk the candidates before repeating one: a rotated-out ticket
        # will gate forever, the tree's fresh one mints at once.
        if self._ticket_index + 1 < len(self._ticket_candidates):
            self._ticket_index += 1
            self._login_url = self._ticket_candidates[self._ticket_index]
        if self._login_url:
            self._login_pending = True
        self.load(self._login_url or self._manager_url)
        return False

    def _on_load_failed(self, view, event, uri, error):
        # jawn closes its port for a moment on every restart, and a tab that
        # reloads on an update (or the app's own restart) can land in exactly
        # that window. Rather than strand the view on a network error page - the
        # state that forced a trip out to the dashboard and back - wait for the
        # tree to answer and ask for the manager again, a few times, for our own
        # host only. Return True so WebKit does not paint its error page over it.
        #
        # A load we replaced ourselves (a newer navigation cancelled this one)
        # reports as cancelled - WebKitNetworkError 402 - and is not a failure to
        # recover from: retrying it would fight the newer navigation.
        if getattr(error, "code", None) == 402:
            return False
        host = ""
        try:
            host = urlparse(uri).hostname or ""
        except Exception:
            host = ""
        if host and host == self._manager_host and self._load_retries < 6:
            self._load_retries += 1
            GLib.timeout_add(1500, self._retry_load)
            return True
        return False

    def _retry_load(self):
        self.load(self._manager_url)
        return False

    # ---- the page -> app channel ----

    def _on_message(self, _content, result):
        raw = _js_string(result) or ""
        if "admin" in raw and self.on_admin:
            self.on_admin()
            return False
        try:
            message = json.loads(raw)
        except (ValueError, TypeError):
            message = None
        if not isinstance(message, dict):
            return False
        action = message.get("action")
        if action not in ("app_pubkey", "app_sign", "media_state", "open_manager",
                          "rtc_sidecar", "screen_list", "screen_want",
                          "screen_cancel", "gaze_overlay", "native_apps",
                          "native_launch", "sway_windows",
                          "sway_window_action", "sway_desk", "page_windows"):
            return False
        if action == "open_manager" and not self._can_open_windows:
            return False
        # Only answer our own origin. A link opened in this view (the public
        # homepage) must not be able to borrow the app's key.
        try:
            host = urlparse(self.view.get_uri() or "").hostname or ""
        except ValueError:
            host = ""
        if host not in (self._manager_host, "127.0.0.1", "localhost", "::1"):
            return False
        if action == "gaze_overlay":
            _gaze_overlay_command(message, self)
            return False
        if action in ("native_apps", "native_launch",
                      "sway_windows", "sway_window_action", "sway_desk",
                      "page_windows"):
            msg_id = message.get("id") or ""
            args = message.get("args") or {}
            try:
                if action == "native_apps":
                    reply = {"ok": True, "apps": native_apps.catalog(_native_icon_data)}
                elif action == "native_launch":
                    reply = native_apps.launch(str(args.get("id") or ""))
                elif action == "sway_windows":
                    reply = {"ok": True, "windows": native_windows.windows()}
                elif action == "sway_desk":
                    reply = native_windows.switch_desk(args.get("id"))
                elif action == "page_windows":
                    reply = native_windows.report_page_windows(
                        args.get("windows"), args.get("active_desk"))
                else:
                    reply = native_windows.action(args.get("id"),
                                                  args.get("action"))
            except Exception:
                reply = {"ok": False, "error": "unavailable"}
            try:
                self.view.evaluate_javascript(
                    "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                    % (json.dumps(msg_id), json.dumps(reply)),
                    -1, None, None, None, None, None)
            except Exception:
                pass
            return False
        if action == "media_state":
            self._js_media = {
                "audio": bool(message.get("audio")),
                "video": bool(message.get("video")),
            }
            self._reconcile_inhibitor()
            return False
        if action in ("screen_list", "screen_want", "screen_cancel"):
            # WebKitGTK shows its own display picker for getDisplayMedia;
            # there is no embedder model to offer rows from (Qt has one).
            # Release the page's preflight at once so its native picker is
            # the only one that appears.
            try:
                self.view.evaluate_javascript(
                    "window.jawnosScreenReady && window.jawnosScreenReady();",
                    -1, None, None, None, None, None)
            except Exception:
                pass
            return False
        if action == "rtc_sidecar":
            # No RTCPeerConnection in this build (or the page thinks so):
            # a call belongs in a Qt window. Spawn this install's Qt entry
            # with --call; its page hook joins (see bridge.sidecar_argv).
            msg_id = message.get("id") or ""
            ok = False
            argv = bridge.sidecar_argv(message.get("call") or "")
            if argv:
                try:
                    core.spawn_detached(
                        argv, DESKTOP_DIR,
                        os.path.join(core.state_dir(), "sidecar.log"))
                    ok = True
                except Exception:
                    ok = False
            try:
                self.view.evaluate_javascript(
                    "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                    % (json.dumps(msg_id), json.dumps({"ok": ok})),
                    -1, None, None, None, None, None)
            except Exception:
                pass
            return False
        msg_id = message.get("id") or ""
        try:
            if action == "app_pubkey":
                reply = {"ok": True, "pubkey": _app_public_pem(), "kind": "ed25519"}
            elif action == "open_manager":
                args = message.get("args") or {}
                url = args.get("url") or ""
                manager = args.get("manager") or url
                # A ticket can arrive as a path; resolve it against the peer's
                # manager before the new window is given it.
                if url.startswith("/"):
                    base = manager if urlparse(manager).scheme in ("http", "https") else self._manager_url
                    url = urljoin(base, url)
                parsed = urlparse(url)
                if parsed.scheme not in ("https", "http") or not parsed.netloc:
                    raise ValueError("not a manager url")
                mparsed = urlparse(manager)
                if mparsed.scheme not in ("https", "http") or not mparsed.netloc:
                    manager = url
                win = WebViewWindow(
                    self.settings_data,
                    start_url=url,
                    manager_url_override=manager,
                    seed_device_uuid=args.get("device_uuid") or "",
                    title=args.get("name") or "JawnOS Machine",
                )
                self._remote_windows.append(win)
                win.connect("destroy", self._remote_window_closed)
                win.present()
                reply = {"ok": True}
            else:
                args = message.get("args") or {}
                reply = {"ok": True, "signature": _app_sign_b64(args.get("message"))}
        except Exception:
            # No cryptography on this machine, or an unreadable key file. The
            # page then falls back to the open-in-the-app explanation.
            reply = {"ok": False, "error": "unavailable"}
        if action == "open_manager" and not reply.get("ok"):
            reply = {"ok": False, "error": "could not open"}
        try:
            self.view.evaluate_javascript(
                "window.__jawnAppResult && window.__jawnAppResult(%s, %s);"
                % (json.dumps(msg_id), json.dumps(reply)),
                -1, None, None, None, None, None)
        except Exception:
            pass
        return False

    def _on_browse_message(self, _content, result):
        raw = _js_string(result) or ""
        try:
            message = json.loads(raw)
        except (ValueError, TypeError):
            return False
        if not isinstance(message, dict) or message.get("action") != "browse":
            return False
        # Only the manager's own origin may start a native window. The shim is
        # injected into the top frame, but a public page loaded in this view
        # must not be able to borrow it.
        try:
            host = urlparse(self.view.get_uri() or "").hostname or ""
        except ValueError:
            host = ""
        if host not in (self._manager_host, "127.0.0.1", "localhost", "::1"):
            return False
        url = message.get("url") or ""
        parsed = urlparse(url)
        if parsed.scheme not in ("http", "https") or not parsed.netloc:
            return False
        mode = "measure" if message.get("mode") == "measure" else "browse"
        app = str(message.get("app") or "")[:200]
        uuid = str(message.get("uuid") or "")[:200]
        launcher = browse_launcher()
        if not launcher:
            return False
        argv = launcher + [
            "--manager", self._manager_url,
            "--url", url,
            "--mode", mode,
            "--app", app,
            "--uuid", uuid,
        ]
        try:
            core.spawn_detached(argv, DESKTOP_DIR,
                                os.path.join(core.state_dir(), "browse.log"))
        except OSError:
            pass
        return False

    def _remote_window_closed(self, win):
        try:
            if win in self._remote_windows:
                self._remote_windows.remove(win)
        except Exception:
            pass

    def _on_tls_error(self, view, failing_uri, certificate, errors):
        # Accept only this install's own certificates (trust.py, the same
        # anchors the Qt shell uses), then retry this host. Anything else
        # keeps WebKit's error page: a house view must not learn to trust
        # whatever certificate a network presents. Peer windows keep their
        # own context above, whose policy is IGNORE for the signed-Go rail.
        # GTlsCertificate carries "certificate-pem" (text) and
        # "certificate" (DER bytes) -- there is no "pem" property; asking
        # for one silently trusted nothing and blanked every load.
        pem = ""
        for attr in ("certificate-pem", "pem"):
            try:
                pem = getattr(certificate, attr) or ""
            except Exception:
                pem = ""
            if not pem:
                try:
                    pem = certificate.get_property(attr) or ""
                except Exception:
                    pem = ""
            if pem:
                break
        der = b""
        try:
            raw = certificate.get_property("certificate")
            der = raw.get_data() if hasattr(raw, "get_data") else bytes(raw)
        except Exception:
            der = b""
        if not trust.pem_trusted(pem) and not trust.der_trusted(der):
            return False
        host = "127.0.0.1"
        try:
            host = failing_uri.split("/")[2].split(":")[0] or host
        except Exception:
            pass
        try:
            view.get_context().allow_tls_certificate_for_host(certificate, host)
        except Exception:
            pass
        view.load_uri(failing_uri)
        return True

    def _on_permission(self, view, request):
        # Granted only for our own manager origin (loopback, or the ticket's
        # host) and nothing else. The origin is taken from the view's current
        # URI: the request objects do not all expose get_origin()
        # (UserMediaPermissionRequest does not), and reading it there raised and
        # silently denied the camera/mic.
        uri = ""
        try:
            uri = view.get_uri() or ""
        except Exception:
            pass
        if not uri:
            for attr in ("get_origin", "get_uri"):
                try:
                    value = getattr(request, attr)()
                    uri = value.to_string() if hasattr(value, "to_string") else str(value)
                    break
                except Exception:
                    continue
        try:
            host = urlparse(uri).hostname or ""
        except ValueError:
            host = ""
        allowed = {"127.0.0.1", "localhost", "::1", self._manager_host}
        geo = "geolocation" in type(request).__name__.lower()
        if host in allowed and (not geo or self._gps):
            request.allow()
        else:
            request.deny()
        return True


class WebViewWindow(Gtk.Window):
    """The embedded view on its own, for a one-off or a debug launch."""

    def __init__(self, settings, start_url=None, manager_url_override=None, seed_device_uuid=None, title=None):
        super().__init__(title=title or "JawnOS")
        self.set_default_size(1100, 820)
        self.panel = WebViewPanel(settings, start_url=start_url,
                                   manager_url_override=manager_url_override,
                                   seed_device_uuid=seed_device_uuid)
        self.add(self.panel)
        self.panel.attach_keys(self)
        self.show_all()


def run_webview(settings=None, start_url=None):
    settings = settings or core.load_settings()
    window = WebViewWindow(settings, start_url=start_url)
    window.present()
    return window


_PROBE_JS = r"""
(function () {
  var md = navigator.mediaDevices || {};
  return JSON.stringify({
    rtc: typeof RTCPeerConnection,
    media: !!md.getUserMedia,
    display: !!md.getDisplayMedia,
    serviceWorkers: 'serviceWorker' in navigator,
    mse: typeof MediaSource,
    secure: !!window.isSecureContext,
    ua: navigator.userAgent
  });
})()
"""


def probe_main(argv=None):
    """Print this build's WebRTC/media facts as JSON, then exit.

    Exit 0 when the build carries RTCPeerConnection, 1 when it does not --
    the same contract as ``jawnos-qt --probe``, so a machine can be measured
    before anyone chooses the engine in a panel.
    """
    import sys
    import tempfile
    state = {"code": 1, "done": False}

    def finish(code, text=None):
        if state["done"]:
            return
        state["done"] = True
        state["code"] = code
        if text:
            print("webkit-probe " + text)
        Gtk.main_quit()

    def on_js(view, result, _data):
        try:
            value = view.evaluate_javascript_finish(result)
        except Exception as exc:  # noqa: BLE001
            finish(1, json.dumps({"error": str(exc)}))
            return
        text = ""
        for getter in ("to_json", "to_string"):
            try:
                text = getattr(value, getter)(0) if getter == "to_json" \
                    else getattr(value, getter)()
                break
            except Exception:
                continue
        try:
            data = json.loads(text)
            if isinstance(data, str):
                data = json.loads(data)
        except Exception:
            data = {}
        finish(0 if data.get("rtc") == "function" else 1,
               json.dumps(data if isinstance(data, dict) else {}))

    def on_load(view, event):
        if event == WebKit2.LoadEvent.FINISHED:
            try:
                view.evaluate_javascript(
                    _PROBE_JS, -1, None, None, None, on_js, None)
            except Exception as exc:  # noqa: BLE001
                finish(1, json.dumps({"error": str(exc)}))

    directory = tempfile.mkdtemp(prefix="jawn-webkit-probe-")
    page = os.path.join(directory, "probe.html")
    with open(page, "w", encoding="utf-8") as fh:
        fh.write("<!doctype html><html><body>JawnOS WebKitGTK probe</body></html>")
    view = WebKit2.WebView.new_with_context(_context_get())
    settings = view.get_settings()
    for prop in ("enable-media-stream", "enable-webrtc"):
        try:
            settings.set_property(prop, True)
        except Exception:
            pass
    window = Gtk.Window(title="JawnOS WebKitGTK probe")
    window.set_default_size(800, 600)
    window.add(view)
    view.connect("load-changed", on_load)
    GLib.timeout_add_seconds(25, lambda: (finish(1, json.dumps({"error": "timeout"})), False)[1])
    window.show_all()
    view.load_uri("file://" + page)
    Gtk.main()
    return state["code"]


def main(argv=None):
    import argparse
    parser = argparse.ArgumentParser(prog="jawnos-webview",
                                     description="JawnOS UI in an embedded WebKitGTK view")
    parser.add_argument("--url", help="override the start URL")
    args = parser.parse_args(argv)
    run_webview(start_url=args.url)
    Gtk.main()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
