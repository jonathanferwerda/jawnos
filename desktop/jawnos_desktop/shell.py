"""``jawnos-shell`` -- the JawnOS session bar for Sway, in Qt.

A thin PySide6 panel along the top of the screen. On a Wayland compositor it
claims the wlr-layer-shell "top" layer with an exclusive zone, so windows tile
below it instead of under it; on X11 (or when layer-shell is unavailable) it is
a frameless, always-on-top window placed at the screen edge. Left to right it
shows:

* a launcher (fuzzel, or a Qt command dialog when fuzzel is not installed),
* one button per Sway workspace (click switches; ``swaymsg workspace <name>``),
* the focused app's icon and name (read from Sway's tree),
* a window-list button per visible Sway window (press focuses it),
* today's recorded app time (the manager's usage summary, every minute),
* an optional now-playing line (``playerctl``, when present),
* the clock and date.

The GTK bar used ``gtk-layer-shell``. PySide6 has no layer-shell bindings and
layer-shell-qt ships no C API, only C++ symbols, so :class:`_LayerShell` is a
small ctypes shim over ``libLayerShellQtInterface.so``: it resolves
``LayerShellQt::Window::get`` and the integer setters, hands the library the
QWindow PySide6 created, and then shows the window. That gives the same top
layer, anchors, exclusive zone and keyboard mode the GTK bar had. The package
(``layer-shell-qt``) is optional: without it, or on a compositor that does not
implement wlr-layer-shell, the bar falls back to a frameless always-on-top
window. On Sway the fallback asks ``swaymsg`` to float it at 0,0, size it to the
output and make it sticky -- it then overlays windows rather than reserving an
exclusive zone, and a fullscreen window covers it.

Nothing here blocks the Qt main loop: the Sway event subscription, the periodic
Sway poll, the manager request and playerctl all run on daemon threads and hand
their results back through Qt signals (queued onto the GUI thread). Every
optional tool is probed at startup and simply left out when it is missing, so a
session with no swaymsg, no manager or no playerctl still gets a working bar.
"""

import argparse
import ctypes
import datetime
import json
import logging
import os
import shutil
import signal
import subprocess
import sys
import threading
import time

from . import DESKTOP_DIR
from . import compositor_ipc
from . import usage
from . import native_windows
from .native_windows import TASKBAR_SKIP_APPS, sway_windows

LOG = logging.getLogger("jawnos.shell")

# One row; keep it thin. The exclusive zone asks Sway to keep windows below it.
BAR_HEIGHT = 30
# How often the worker wakes to look for work. This is a 2 Hz check, not a busy
# loop: a Sway event only sets a flag and the next tick does the query.
POLL_SECONDS = 0.5
# A safety-net re-read even when no event arrives, and the slower clocks.
SWAY_POLL_SECONDS = 10.0
USAGE_SECONDS = 60.0
MUSIC_SECONDS = 5.0
# Native notification cards: poll the manager's newest notices, show the new
# ones as a surface anchored top-right, and keep at most four.
NOTIFY_SECONDS = 3.0
NOTICE_TTL_MS = 9000
NOTICE_MAX = 4


def notice_key(notice):
    """A stable identity for one notification row."""
    if not isinstance(notice, dict):
        return ""
    uuid = str(notice.get("uuid") or "")
    if uuid:
        return uuid
    fallback = "%s|%s|%s" % (notice.get("timestamp") or "",
                             notice.get("app") or "",
                             notice.get("title") or "")
    return "" if fallback == "||" else fallback


def unseen_notices(notifications, seen):
    """The notices whose key is not in ``seen`` yet, in the order given."""
    out = []
    if not isinstance(notifications, list):
        return out
    for notice in notifications:
        if not isinstance(notice, dict):
            continue
        key = notice_key(notice)
        if key and key not in seen:
            out.append(notice)
    return out


# The window-selection helper lives in native_windows so the desktop bridge
# can share it without importing Qt; keep the name here for the bar and its
# tests.
# --------------------------------------------------------------------------
# Optional imports
# --------------------------------------------------------------------------

_QT_ERROR = None
try:
    from PySide6.QtCore import QObject, Qt, QTimer, Signal
    from PySide6.QtGui import QFontMetrics, QGuiApplication, QIcon
    from PySide6.QtWidgets import (
        QApplication,
        QFrame,
        QHBoxLayout,
        QInputDialog,
        QLabel,
        QMenu,
        QPushButton,
        QStyle,
        QVBoxLayout,
        QWidget,
    )
except Exception as exc:  # ImportError, or a broken Qt installation
    _QT_ERROR = exc
    # Stand-ins so this module still imports and main() can report the reason.
    QObject = QWidget = object

    def Signal(*_args, **_kwargs):
        return None

    QApplication = QFrame = QHBoxLayout = QInputDialog = QLabel = QMenu = None
    QPushButton = QStyle = QVBoxLayout = None
    QFontMetrics = QGuiApplication = QIcon = None
    Qt = QTimer = None


# --------------------------------------------------------------------------
# layer-shell-qt: a ctypes shim over the C++ interface
# --------------------------------------------------------------------------

class _QMargins(ctypes.Structure):
    """The plain four-int QMargins layout Qt passes by const reference."""

    _fields_ = [("left", ctypes.c_int), ("top", ctypes.c_int),
                ("right", ctypes.c_int), ("bottom", ctypes.c_int)]


class _LayerShell:
    """Attach one QWindow to wlr-layer-shell through layer-shell-qt.

    layer-shell-qt (the ``layer-shell-qt`` package) exposes
    ``LayerShellQt::Window`` as C++ only, with no ``extern "C"`` wrapper. The
    library is designed so that ``Window::get(QWindow *)`` installs an event
    filter and, when the platform surface is created, replaces the window's
    shell integration with a layer surface; the setters below then define the
    layer, anchors, exclusive zone and keyboard mode. We resolve those exact
    symbols and pass the QWindow pointer PySide6 already owns, so the library
    does the Wayland work in-process, exactly as a C++ client would.

    Every entry point is optional: if the library, a symbol or a wayland QWindow
    is missing the caller falls back to an ordinary window. Only the integer
    setters are used, which keeps the ABI simple (``QFlags<Anchor>`` and the
    enums are all a C ``int`` on the wire); the scope keeps its default.
    """

    # LayerShellQt::Window::Anchor
    ANCHOR_TOP = 1
    ANCHOR_BOTTOM = 2
    ANCHOR_LEFT = 4
    ANCHOR_RIGHT = 8
    # LayerShellQt::Window::LayerTop
    LAYER_TOP = 2
    # LayerShellQt::Window::LayerOverlay
    LAYER_OVERLAY = 3
    # LayerShellQt::Window::KeyboardInteractivityNone
    KEYBOARD_NONE = 0
    # LayerShellQt::Window::KeyboardInteractivityExclusive
    KEYBOARD_EXCLUSIVE = 1

    # The mangled names are the stable Qt-style symbols from layer-shell-qt
    # 6.x (checked on the 6.3 and 6.8 libraries).
    _SYMBOLS = {
        "get": "_ZN12LayerShellQt6Window3getEP7QWindow",
        "anchors": "_ZN12LayerShellQt6Window10setAnchorsE6QFlagsINS0_6AnchorEE",
        "zone": "_ZN12LayerShellQt6Window16setExclusiveZoneEi",
        "layer": "_ZN12LayerShellQt6Window8setLayerENS0_5LayerE",
        "keyboard": "_ZN12LayerShellQt6Window24setKeyboardInteractivityENS0_21KeyboardInteractivityE",
        "margins": "_ZN12LayerShellQt6Window10setMarginsERK8QMargins",
    }

    def __init__(self):
        self._lib = None
        self._funcs = {}
        self._tried = False

    def available(self):
        self._load()
        return self._lib is not None

    def _load(self):
        if self._lib is not None or self._tried:
            return self._lib is not None
        self._tried = True
        try:
            from ctypes.util import find_library
            candidates = [
                find_library("LayerShellQtInterface"),
                "libLayerShellQtInterface.so.6",
                "libLayerShellQtInterface.so",
            ]
        except Exception:
            candidates = []

        for name in candidates:
            if not name:
                continue
            try:
                lib = ctypes.CDLL(name)
            except OSError as exc:
                LOG.debug("layer-shell-qt %s would not load: %s", name, exc)
                continue
            funcs = {}
            for key, symbol in self._SYMBOLS.items():
                if key == "margins":
                    continue
                try:
                    funcs[key] = getattr(lib, symbol)
                except AttributeError:
                    funcs = {}
                    break
            if not funcs:
                LOG.debug("layer-shell-qt %s has no expected symbols", name)
                continue
            try:
                funcs["margins"] = getattr(lib, self._SYMBOLS["margins"])
            except AttributeError:
                pass
            funcs["get"].restype = ctypes.c_void_p
            funcs["get"].argtypes = [ctypes.c_void_p]
            for key in ("anchors", "zone", "layer", "keyboard"):
                funcs[key].restype = None
                funcs[key].argtypes = [ctypes.c_void_p, ctypes.c_int]
            if "margins" in funcs:
                funcs["margins"].restype = None
                funcs["margins"].argtypes = [
                    ctypes.c_void_p, ctypes.POINTER(_QMargins)]
            self._lib = lib
            self._funcs = funcs
            LOG.info("using layer-shell-qt (%s)", name)
            return True
        return False

    def claim(self, widget, height, anchors=None, zone=None, layer=None,
              keyboard=None, margins=None):
        """Make ``widget`` a layer surface; False means use the fallback.

        ``height`` is the session bar's exclusive zone. The notification
        surface passes ``anchors=ANCHOR_TOP|ANCHOR_RIGHT`` and ``zone=0`` for
        an overlay in the top-right corner that reserves no workspace space.
        """
        if QGuiApplication is None:
            return False
        if QGuiApplication.platformName() != "wayland":
            return False
        if not self._load():
            return False
        try:
            import shiboken6

            # createWinId() gives us the QWindow but does not map it: the
            # layer surface is created on show(), after the setters below.
            widget.createWinId()
            handle = widget.windowHandle()
            if handle is None:
                return False
            pointer = shiboken6.getCppPointer(handle)
            if isinstance(pointer, (tuple, list)):
                pointer = pointer[0]
            else:
                pointer = int(pointer)

            window = self._funcs["get"](ctypes.c_void_p(pointer))
            if not window:
                return False
            ref = ctypes.c_void_p(window)
            if anchors is None:
                anchors = self.ANCHOR_TOP | self.ANCHOR_LEFT | self.ANCHOR_RIGHT
            self._funcs["anchors"](ref, int(anchors))
            self._funcs["layer"](ref, int(self.LAYER_TOP if layer is None else layer))
            if zone is None:
                self._funcs["zone"](ref, int(height))
            else:
                self._funcs["zone"](ref, int(zone))
            self._funcs["keyboard"](ref, int(self.KEYBOARD_NONE if keyboard is None else keyboard))
            if margins is not None and "margins" in self._funcs:
                box = _QMargins(int(margins[0]), int(margins[1]),
                                int(margins[2]), int(margins[3]))
                self._funcs["margins"](ref, ctypes.byref(box))
            return True
        except Exception as exc:
            LOG.warning("layer-shell-qt could not claim the bar (%s); "
                        "using a normal window", exc)
            return False


_LAYER_SHELL = _LayerShell()


# --------------------------------------------------------------------------
# Presentation helpers
# --------------------------------------------------------------------------

# The bar is the desktop's own chrome, so it uses the same near-black ground and
# jawn yellow as the dashboard. The selectors are scoped to #bar so only the bar
# picks them up (the fallback launcher dialog keeps the desktop theme).
_QSS = """
QWidget#bar { background-color: #0d0d0d; }
QWidget#bar QLabel { color: #ededed; font-size: 12px; }
QWidget#bar QLabel[dim="true"] { color: #8e8e8e; }
QWidget#bar QLabel[offline="true"] { color: #6b6b6b; }
QWidget#bar QLabel#time { font-weight: bold; }
QWidget#bar QLabel#app-name { font-weight: bold; }
QWidget#bar QPushButton {
    background-color: transparent; border: none; padding: 0 7px;
    border-radius: 6px; color: #ededed;
}
QWidget#bar QPushButton:hover { background-color: #262626; }
QWidget#bar QPushButton[ws="true"] {
    color: #8e8e8e; min-width: 18px; padding: 0 5px;
}
QWidget#bar QPushButton[ws="true"][active="true"] {
    background-color: #ffcc00; color: #0a0a0a; font-weight: bold;
}
QWidget#bar QPushButton[ws="true"][urgent="true"] { color: #ff453a; }
QWidget#bar QPushButton#launcher {
    background-color: #ffcc00; color: #0a0a0a; font-weight: bold;
    padding: 0 10px;
}
QWidget#bar QPushButton#launcher:hover { background-color: #e6b800; }
QWidget#bar QPushButton[win="true"] { color: #cfcfcf; padding: 0 6px; }
QWidget#bar QPushButton[win="true"][active="true"] {
    background-color: #262626; color: #ffffff;
}
"""

# Native notification cards: the same near-black ground, a lighter rim and the
# title above the message.
_TOAST_QSS = """
QWidget#toast {
    background-color: #1e2229;
    border: 1px solid #3b4252;
    border-radius: 10px;
}
QWidget#toast QLabel#toast_title { color: #eceff4; font-weight: bold; font-size: 13px; }
QWidget#toast QLabel#toast_body { color: #d8dee9; font-size: 12px; }
QWidget#toast QPushButton#toast_close {
    background: transparent; border: none; color: #d8dee9;
    padding: 0 3px; font-size: 12px;
}
QWidget#toast QPushButton#toast_close:hover { color: #ffffff; }
"""

# Context menus on a layer-shell window cannot be a toolkit popup (Qt/GTK make
# an xdg_popup with no xdg_surface parent); the window menu is a layer surface.
_MENU_QSS = """
QWidget#jawn_menu {
    background-color: #1b1d21;
    border: 1px solid #3a3f47;
    border-radius: 10px;
}
QWidget#jawn_menu QPushButton {
    background-color: transparent; border: none; border-radius: 6px;
    padding: 5px 10px; color: #ededed; font-size: 13px;
    text-align: left;
}
QWidget#jawn_menu QPushButton:hover { background-color: #2b2f36; }
QFrame#jawn_menu_sep { background-color: #3a3f47; max-height: 1px; }
QWidget#jawn_menu_backdrop { background: transparent; }
"""

# Friendly names for the app ids the session actually sees. Anything else falls
# back to the last dotted segment, so an unfamiliar app still reads sensibly.
_PRETTY_APPS = {
    "foot": "Terminal",
    "dev.zed.zed": "Zed",
    "zed": "Zed",
    "org.gnome.nautilus": "Files",
    "org.gnome.console": "Console",
    "org.gnome.texteditor": "Text Editor",
    "org.gnome.calculator": "Calculator",
    "jawnos-desktop": "JawnOS",
    "firefox": "Firefox",
    "org.mozilla.firefox": "Firefox",
    "chromium": "Chromium",
    "org.chromium.chromium": "Chromium",
    "google-chrome": "Chrome",
    "code": "VS Code",
    "org.videolan.vlc": "VLC",
    "mpv": "mpv",
}

# Icon names to try before the raw app id. The theme is asked for each in turn;
# a miss just means the generic executable icon is used.
_APP_ICONS = {
    "foot": "utilities-terminal",
    "org.gnome.console": "utilities-terminal",
    "org.gnome.nautilus": "system-file-manager",
    "dev.zed.zed": "text-editor",
    "zed": "text-editor",
    "org.gnome.texteditor": "accessories-text-editor",
    "org.gnome.calculator": "accessories-calculator",
}


def _pretty_app_name(key):
    low = (key or "").strip().lower()
    if not low:
        return ""
    if low in _PRETTY_APPS:
        return _PRETTY_APPS[low]
    base = key.rsplit(".", 1)[-1].replace("_", " ").replace("-", " ").strip()
    return base[:1].upper() + base[1:] if base else key


def _icon_candidates(key):
    low = (key or "").lower()
    names = []
    mapped = _APP_ICONS.get(low)
    if mapped:
        names.append(mapped)
    names.extend((key, low, low.replace(".", "-"), low.rsplit(".", 1)[-1]))
    unique = []
    for name in names:
        if name and name not in unique:
            unique.append(name)
    return unique


def _sway_quote(text):
    """Quote one Sway command argument (names may contain spaces or quotes)."""
    return '"' + str(text).replace("\\", "\\\\").replace('"', '\\"') + '"'


def bar_windows(rows, skip_apps=TASKBAR_SKIP_APPS):
    """Shape compositor window rows for the session bar's native list."""
    skip = set(skip_apps or ())
    out = []
    for row in rows or []:
        if not isinstance(row, dict):
            continue
        app = str(row.get("app") or "").strip()
        if not app or app in skip:
            continue
        out.append({
            "id": row.get("id"),
            "app": app,
            "name": str(row.get("name") or row.get("title") or app),
            "focused": bool(row.get("focused")),
            "floating": bool(row.get("floating")),
            "minimized": bool(row.get("minimized")),
        })
    return out


def _sway_env():
    """Pass SWAYSOCK through when only I3SOCK was exported (mirrors usage)."""
    env = dict(os.environ)
    if not env.get("SWAYSOCK") and env.get("I3SOCK"):
        env["SWAYSOCK"] = env["I3SOCK"]
    return env


def _desktop_blocks_layer_shell():
    """True on a desktop that does not implement wlr-layer-shell.

    The library can be installed on a GNOME or KDE box where the compositor has
    no such protocol; attempting to map a layer surface there is worse than the
    plain-window fallback. Sway, Hyprland and labwc name themselves in
    XDG_CURRENT_DESKTOP and pass this check.
    """
    desktop = (os.environ.get("XDG_CURRENT_DESKTOP") or "").lower()
    return any(name in desktop for name in (
        "gnome", "kde", "plasma", "unity", "cinnamon", "mate", "xfce"))


def _tree_find_app(node, app_id):
    """The first Sway tree node whose app_id matches, or None."""
    if not isinstance(node, dict):
        return None
    if node.get("app_id") == app_id:
        return node
    for key in ("nodes", "floating_nodes"):
        for child in node.get(key) or []:
            hit = _tree_find_app(child, app_id)
            if hit is not None:
                return hit
    return None


def _prepare_wayland_env():
    """Point Qt at Wayland when the session is Wayland.

    Qt may still choose xcb (Sway exports DISPLAY for XWayland); the layer-shell
    integration needs a QWaylandWindow. An explicit QT_QPA_PLATFORM always wins.
    """
    if not os.environ.get("WAYLAND_DISPLAY"):
        return
    if not os.environ.get("QT_QPA_PLATFORM"):
        os.environ["QT_QPA_PLATFORM"] = "wayland"


# --------------------------------------------------------------------------
# The bar
# --------------------------------------------------------------------------

class _ToastCard(QWidget):
    """One notification card; a press opens its app (when it names one) or
    dismisses it, and its timer dismisses it."""

    def __init__(self, notice, on_close, on_open=None):
        super().__init__()
        self._on_close = on_close
        self._on_open = on_open
        self._notice = notice if isinstance(notice, dict) else {}
        self.setObjectName("toast")
        self.setAttribute(Qt.WidgetAttribute.WA_StyledBackground, True)
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(10, 8, 10, 8)
        lay.setSpacing(2)
        head = QHBoxLayout()
        head.setContentsMargins(0, 0, 0, 0)
        title = QLabel(str(notice.get("title") or "JawnOS"))
        title.setObjectName("toast_title")
        title.setWordWrap(True)
        head.addWidget(title, 1)
        close = QPushButton("\u2715")
        close.setObjectName("toast_close")
        close.setToolTip("Dismiss")
        close.clicked.connect(lambda: self._on_close(self))
        head.addWidget(close, 0)
        lay.addLayout(head)
        body_text = str(notice.get("message") or "")
        if body_text:
            body = QLabel(body_text)
            body.setObjectName("toast_body")
            body.setWordWrap(True)
            lay.addWidget(body)
        timer = QTimer(self)
        timer.setSingleShot(True)
        timer.timeout.connect(lambda: self._on_close(self))
        timer.start(NOTICE_TTL_MS)
        self._timer = timer

    def mouseReleaseEvent(self, event):
        if self._on_open is not None:
            try:
                self._on_open(self._notice)
            except Exception:
                LOG.debug("opening a notice failed", exc_info=True)
        self._on_close(self)
        super().mouseReleaseEvent(event)


class ToastWindow(QWidget):
    """The native JawnOS notification cards, upper right, over native apps.

    A layer-shell surface anchored top+right with no exclusive zone and no
    keyboard focus. Cards stack newest first, at most NOTICE_MAX; each goes
    away after NOTICE_TTL_MS or on a press. The window hides itself while
    empty so it never takes pointer hits from the application underneath.
    """

    def __init__(self, args, on_open=None):
        super().__init__()
        self.args = args
        self.on_open = on_open
        self.using_layer_shell = False
        self._cards = []
        self.setObjectName("toasts")
        self.setWindowTitle("JawnOS notifications")
        self.setWindowFlags(Qt.WindowType.FramelessWindowHint
                            | Qt.WindowType.WindowStaysOnTopHint
                            | Qt.WindowType.Tool)
        self.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating, True)
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
        self.setStyleSheet(_TOAST_QSS)
        self.setFixedWidth(380)
        self._layout = QVBoxLayout(self)
        self._layout.setContentsMargins(6, 6, 6, 6)
        self._layout.setSpacing(6)
        self._layout.setAlignment(Qt.AlignmentFlag.AlignTop)
        self._claim_surface()
        self.hide()

    def _claim_surface(self):
        if not self.args.no_layer_shell and not _desktop_blocks_layer_shell():
            if QGuiApplication.platformName() == "wayland":
                if _LAYER_SHELL.claim(
                        self, 0,
                        anchors=_LAYER_SHELL.ANCHOR_TOP | _LAYER_SHELL.ANCHOR_RIGHT,
                        zone=0, layer=_LAYER_SHELL.LAYER_TOP,
                        keyboard=_LAYER_SHELL.KEYBOARD_NONE):
                    self.using_layer_shell = True
                    LOG.info("notifications are a layer-shell overlay")
                    return
        # A normal frameless window falls back to the top-right corner on X11;
        # on Wayland without layer-shell it floats wherever the compositor puts it.
        QTimer.singleShot(0, self._place)

    def _place(self):
        if self.using_layer_shell or QGuiApplication.platformName().startswith("wayland"):
            return
        screen = QGuiApplication.primaryScreen()
        if screen is None:
            return
        geometry = screen.geometry()
        self.adjustSize()
        self.move(geometry.x() + geometry.width() - self.width() - 8,
                  geometry.y() + 8)
        self.raise_()

    def add_notice(self, notice):
        if not isinstance(notice, dict):
            return
        card = _ToastCard(notice, self.close_card, self.on_open)
        self._cards.append(card)
        self._layout.insertWidget(0, card)
        while len(self._cards) > NOTICE_MAX:
            self._drop(self._cards[0])
        self.adjustSize()
        self.show()
        if not self.using_layer_shell:
            self._place()
        self.raise_()

    def _drop(self, card):
        try:
            self._cards.remove(card)
        except ValueError:
            return
        try:
            card.setParent(None)
            card.deleteLater()
        except Exception:
            pass

    def close_card(self, card):
        self._drop(card)
        if self._cards:
            self.adjustSize()
        else:
            self.hide()


class _LayerMenuBackdrop(QWidget):
    """A fullscreen transparent layer surface: a press outside closes the menu."""

    def __init__(self, on_close):
        super().__init__()
        self._on_close = on_close
        self.setObjectName("jawn_menu_backdrop")
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
        self.setWindowFlags(Qt.WindowType.FramelessWindowHint
                            | Qt.WindowType.WindowStaysOnTopHint
                            | Qt.WindowType.Tool)

    def mousePressEvent(self, event):
        if self._on_close is not None:
            self._on_close()
        event.accept()


class _LayerMenu(QWidget):
    """The right-click window menu, drawn as its own layer-shell surface."""

    def __init__(self, entries, on_close):
        super().__init__()
        self._on_close = on_close
        self.setObjectName("jawn_menu")
        self.setAttribute(Qt.WidgetAttribute.WA_StyledBackground, True)
        self.setStyleSheet(_MENU_QSS)
        self.setWindowFlags(Qt.WindowType.FramelessWindowHint
                            | Qt.WindowType.WindowStaysOnTopHint
                            | Qt.WindowType.Tool)
        self.setFocusPolicy(Qt.FocusPolicy.StrongFocus)
        lay = QVBoxLayout(self)
        lay.setContentsMargins(4, 4, 4, 4)
        lay.setSpacing(2)
        for label, callback in entries or []:
            if label is None:
                sep = QFrame()
                sep.setObjectName("jawn_menu_sep")
                sep.setFixedHeight(1)
                lay.addWidget(sep)
                continue
            row = QPushButton(str(label))
            row.setFlat(True)
            row.setCursor(Qt.CursorShape.PointingHandCursor)
            row.clicked.connect(
                lambda _checked=False, cb=callback: self._choose(cb))
            lay.addWidget(row)

    def _choose(self, callback):
        if self._on_close is not None:
            try:
                self._on_close()
            except Exception:
                pass
        try:
            callback()
        except Exception:
            LOG.debug("menu action failed", exc_info=True)

    def keyPressEvent(self, event):
        try:
            if event.key() == Qt.Key.Key_Escape:
                if self._on_close is not None:
                    self._on_close()
                event.accept()
                return
        except Exception:
            pass
        super().keyPressEvent(event)


class LayerTrayIcon(QWidget):
    """The desktop tray status dot as its own layer-shell surface.

    It sits at the top-right corner under the bar; a left click opens the app
    window and a right click asks ``_on_menu`` to show the tray menu as a layer
    surface (``_LayerMenu``), instead of relying on an external SNI/XEmbed tray
    host.
    """

    def __init__(self, icon, on_activate=None, on_menu=None):
        super().__init__()
        self._icon = icon
        self._on_activate = on_activate
        self._on_menu = on_menu
        self._claimed = False
        self.setObjectName("layer_tray")
        self.setFixedSize(24, 24)
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
        self.setWindowFlags(Qt.WindowType.FramelessWindowHint
                            | Qt.WindowType.WindowStaysOnTopHint
                            | Qt.WindowType.Tool)
        self._label = QLabel(self)
        self._label.setGeometry(2, 2, 20, 20)
        self._label.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
        self._paint_icon()
        try:
            if _LAYER_SHELL.available():
                self._claimed = _LAYER_SHELL.claim(
                    self, 0,
                    anchors=(_LAYER_SHELL.ANCHOR_TOP
                             | _LAYER_SHELL.ANCHOR_RIGHT),
                    zone=-1, layer=_LAYER_SHELL.LAYER_OVERLAY,
                    keyboard=_LAYER_SHELL.KEYBOARD_NONE,
                    margins=(0, 4, 8, 0))
        except Exception:
            self._claimed = False

    @property
    def using_layer_shell(self):
        return self._claimed

    def _paint_icon(self):
        if self._icon is not None and not self._icon.isNull():
            self._label.setPixmap(self._icon.pixmap(20, 20))

    def setIcon(self, icon):
        self._icon = icon
        self._paint_icon()

    def showMessage(self, title, body, *_args, **_kwargs):
        LOG.info("%s: %s", title, body)

    def mouseReleaseEvent(self, event):
        try:
            button = event.button()
            if button == Qt.MouseButton.LeftButton:
                if self._on_activate is not None:
                    self._on_activate()
            elif button == Qt.MouseButton.RightButton:
                if self._on_menu is not None:
                    self._on_menu()
        except Exception:
            LOG.debug("tray press failed", exc_info=True)
        event.accept()


class _Signals(QObject):
    """Worker -> GUI hand-off (Qt queues these onto the GUI thread)."""

    sway = Signal(object, str, str)
    windows = Signal(object)
    usage = Signal(str, bool)
    music = Signal(object)
    notices = Signal(object)
    quit = Signal()


class Shell(QWidget):
    """The bar window and the widgets inside it."""

    def __init__(self, args):
        super().__init__()
        self.args = args
        self.height = max(18, min(64, int(args.height)))
        self.jawn_dir = args.jawn_dir
        self.music_enabled = not args.no_music
        self.worker = None
        self._ws_signature = None
        self._windows_sig = None
        self._last_focus = ("", "")
        self._icon_cache = {}
        self.using_layer_shell = False
        self.clock_timer = None
        self.toasts = None
        self._menu_window = None
        self._menu_backdrop = None
        self._notice_keys = set()
        self._notices_seeded = False

        self.signals = _Signals(self)
        self.setObjectName("bar")
        self.setWindowTitle("JawnOS")
        self.setFixedHeight(self.height)
        self.setStyleSheet(_QSS)

        self._claim_surface()
        self._build()

        self.signals.sway.connect(self.apply_sway)
        self.signals.windows.connect(self.apply_windows)
        self.signals.usage.connect(self.set_usage)
        self.signals.music.connect(self.set_music)
        self.signals.notices.connect(self.apply_notices)
        self.signals.quit.connect(self.quit)

    # ---- window shape ----------------------------------------------------

    def _claim_surface(self):
        """Become a layer-shell panel, or the best ordinary window available."""
        if not self.args.no_layer_shell and not _desktop_blocks_layer_shell():
            if QGuiApplication.platformName() == "wayland":
                if _LAYER_SHELL.claim(self, self.height):
                    self.using_layer_shell = True
                    LOG.info("session bar is a layer-shell panel (%dpx)",
                             self.height)
                    return
                LOG.warning("layer-shell-qt is not available; using a "
                            "frameless window. On Sway the bar will float over "
                            "the workspace rather than reserve an edge.")
            else:
                LOG.info("not a Wayland session; using a frameless window")
        elif self.args.no_layer_shell:
            LOG.info("--no-layer-shell: using a frameless window")
        else:
            LOG.warning("%s does not implement wlr-layer-shell; using a "
                        "frameless window",
                        os.environ.get("XDG_CURRENT_DESKTOP"))

        # A dock on X11; on Wayland Sway treats it as an ordinary toplevel. It
        # never takes focus on show, matching the layer-shell keyboard mode.
        self.setWindowFlags(Qt.WindowType.FramelessWindowHint
                            | Qt.WindowType.WindowStaysOnTopHint
                            | Qt.WindowType.Tool)
        self.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating, True)

    # ---- widgets ---------------------------------------------------------

    def _build(self):
        outer = QHBoxLayout(self)
        outer.setContentsMargins(4, 2, 4, 2)
        outer.setSpacing(6)
        outer.setAlignment(Qt.AlignmentFlag.AlignVCenter)

        left = QWidget()
        left_box = QHBoxLayout(left)
        left_box.setContentsMargins(0, 0, 0, 0)
        left_box.setSpacing(6)
        left_box.setAlignment(Qt.AlignmentFlag.AlignVCenter)

        self.launcher = QPushButton("Jawn")
        self.launcher.setObjectName("launcher")
        self.launcher.setCursor(Qt.CursorShape.PointingHandCursor)
        self.launcher.setToolTip("Open the launcher")
        self.launcher.clicked.connect(self._on_launcher)
        left_box.addWidget(self.launcher)

        self.ws_box = QWidget()
        self.ws_layout = QHBoxLayout(self.ws_box)
        self.ws_layout.setContentsMargins(0, 0, 0, 0)
        self.ws_layout.setSpacing(2)
        self.ws_layout.setAlignment(Qt.AlignmentFlag.AlignVCenter)
        # JawnOS's in-page desks are the user-visible workspaces now; Sway's
        # workspaces are internal per-desk containers and the page switcher
        # owns them. Keep the widget off the bar.
        self.ws_box.setVisible(False)

        self.app_box = QWidget()
        app_layout = QHBoxLayout(self.app_box)
        app_layout.setContentsMargins(0, 0, 0, 0)
        app_layout.setSpacing(5)
        app_layout.setAlignment(Qt.AlignmentFlag.AlignVCenter)
        self.app_icon = QLabel()
        self.app_icon.setFixedSize(16, 16)
        app_layout.addWidget(self.app_icon)
        self.app_label = QLabel("")
        self.app_label.setObjectName("app-name")
        app_layout.addWidget(self.app_label)
        left_box.addWidget(self.app_box)

        self.windows_box = QWidget()
        self.windows_layout = QHBoxLayout(self.windows_box)
        self.windows_layout.setContentsMargins(0, 0, 0, 0)
        self.windows_layout.setSpacing(2)
        self.windows_layout.setAlignment(Qt.AlignmentFlag.AlignVCenter)
        left_box.addWidget(self.windows_box)

        outer.addWidget(left, 0, Qt.AlignmentFlag.AlignVCenter)

        right = QWidget()
        right_box = QHBoxLayout(right)
        right_box.setContentsMargins(0, 0, 0, 0)
        right_box.setSpacing(12)
        right_box.setAlignment(Qt.AlignmentFlag.AlignVCenter)

        self.usage_label = QLabel("Today \u2014")
        self.usage_label.setProperty("dim", True)
        self.usage_label.setToolTip("Recorded app time today")
        right_box.addWidget(self.usage_label)

        self.music_label = QLabel("")
        self.music_label.setProperty("dim", True)
        self.music_label.setVisible(False)
        right_box.addWidget(self.music_label)

        clock = QWidget()
        clock_layout = QVBoxLayout(clock)
        clock_layout.setContentsMargins(0, 0, 0, 0)
        clock_layout.setSpacing(0)
        clock_layout.setAlignment(Qt.AlignmentFlag.AlignVCenter)
        self.time_label = QLabel("")
        self.time_label.setObjectName("time")
        self.date_label = QLabel("")
        self.date_label.setProperty("dim", True)
        clock_layout.addWidget(self.time_label)
        clock_layout.addWidget(self.date_label)
        right_box.addWidget(clock)

        outer.addStretch(1)
        outer.addWidget(right, 0, Qt.AlignmentFlag.AlignVCenter)
        self._tick_clock()

    def _elide(self, label, text, chars=34):
        """Elide like GTK's max-width-chars, keeping the full text as a tooltip."""
        if not text:
            return ""
        metrics = QFontMetrics(label.font())
        width = max(60, metrics.averageCharWidth() * chars)
        return metrics.elidedText(text, Qt.TextElideMode.ElideRight, width)

    def _repolish(self, widget):
        style = widget.style()
        style.unpolish(widget)
        style.polish(widget)
        widget.update()

    # ---- clock -----------------------------------------------------------

    def _tick_clock(self):
        now = datetime.datetime.now()
        self.time_label.setText(now.strftime("%H:%M"))
        self.date_label.setText(now.strftime("%a %d %b"))

    # ---- Sway: workspaces and focus -------------------------------------

    def apply_sway(self, workspaces, key, title):
        """Called on the GUI thread with a completed Sway read."""
        # An empty list is how a failed query looks; keep the last indicators
        # rather than flickering them away (Sway always has one workspace).
        if workspaces:
            self._render_workspaces(workspaces)
        self._render_app(key, title)

    # ---- Sway: window list (taskbar) -------------------------------------

    def apply_windows(self, windows):
        """Render one taskbar button per visible Sway window."""
        if not isinstance(windows, list):
            return
        signature = tuple(
            (w.get("id"), w.get("app"), w.get("name"), bool(w.get("focused")))
            for w in windows if isinstance(w, dict))
        if signature == self._windows_sig:
            return
        self._windows_sig = signature
        while self.windows_layout.count():
            item = self.windows_layout.takeAt(0)
            widget = item.widget()
            if widget is not None:
                widget.deleteLater()
        for win in windows:
            if not isinstance(win, dict):
                continue
            try:
                con_id = int(win.get("id") or 0)
            except (TypeError, ValueError):
                continue
            if not con_id:
                continue
            app = str(win.get("app") or "")
            name = str(win.get("name") or _pretty_app_name(app) or "window")
            button = QPushButton()
            button.setProperty("win", True)
            button.setProperty("active", bool(win.get("focused")))
            button.setCursor(Qt.CursorShape.PointingHandCursor)
            button.setToolTip(name)
            icon = self._icon_for(app)
            if icon is not None and not icon.isNull():
                button.setIcon(icon)
            button.setText(self._elide(button, _pretty_app_name(app) or name, 18))
            button.clicked.connect(
                lambda checked=False, cid=con_id: self._focus_window(cid))
            button.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
            button.customContextMenuRequested.connect(
                lambda pos, cid=con_id, b=button:
                self._window_menu(cid, b.mapToGlobal(pos)))
            self.windows_layout.addWidget(button)

    def _focus_window(self, con_id):
        def focus():
            try:
                native_windows.action(con_id, "focus")
            except Exception as exc:
                LOG.debug("focusing window %s failed: %s", con_id, exc)

        threading.Thread(target=focus, name="jawnos-shell-focus",
                         daemon=True).start()

    def _window_menu(self, con_id, global_pos):
        """Right-click on a window tile: the JawnOS window menu."""
        if (self.using_layer_shell and _LAYER_SHELL.available()
                and QMenu is not None and QWidget is not object):
            self._show_layer_window_menu(con_id, global_pos)
            return
        if QMenu is None:
            return
        menu = QMenu(self)
        focus = menu.addAction("Focus")
        focus.triggered.connect(lambda checked=False, cid=con_id:
                                self._focus_window(cid))
        for label, action in (("Fullscreen", "fullscreen"),
                              ("Float", "floating")):
            item = menu.addAction(label)
            item.triggered.connect(
                lambda checked=False, a=action, cid=con_id:
                self._window_action(cid, a))
        menu.addSeparator()
        close = menu.addAction("Close")
        close.triggered.connect(
            lambda checked=False, cid=con_id:
            self._window_action(cid, "close"))
        menu.exec(global_pos)

    def _close_layer_menu(self):
        for attr in ("_menu_window", "_menu_backdrop"):
            win = getattr(self, attr, None)
            if win is None:
                continue
            setattr(self, attr, None)
            try:
                win.hide()
                win.deleteLater()
            except Exception:
                pass

    def _show_layer_window_menu(self, con_id, global_pos):
        """The window menu as a layer-shell surface (menu OVERLAY, backdrop TOP).

        A QMenu opened from the layer-shell bar would be an xdg_popup without an
        xdg_surface parent; this is its own layer surface positioned by layer
        margins at the pointer, with a fullscreen transparent backdrop for
        click-outside dismissal and Escape to close.
        """
        self._close_layer_menu()
        entries = [
            ("Focus", lambda cid=con_id: self._focus_window(cid)),
            ("Fullscreen",
             lambda cid=con_id: self._window_action(cid, "fullscreen")),
            ("Float", lambda cid=con_id: self._window_action(cid, "floating")),
            (None, None),
            ("Close", lambda cid=con_id: self._window_action(cid, "close")),
        ]
        backdrop = _LayerMenuBackdrop(self._close_layer_menu)
        menu = _LayerMenu(entries, self._close_layer_menu)
        screen = None
        try:
            screen = QGuiApplication.screenAt(global_pos)
        except Exception:
            screen = None
        if screen is None and QGuiApplication is not None:
            try:
                screen = QGuiApplication.primaryScreen()
            except Exception:
                screen = None
        geo = screen.availableGeometry() if screen is not None else None
        hint = menu.sizeHint()
        width = max(150, int(hint.width()))
        height = max(36, int(hint.height()))
        try:
            left, top = int(global_pos.x()), int(global_pos.y())
        except Exception:
            left, top = int(global_pos[0]), int(global_pos[1])
        if geo is not None:
            left = max(geo.x() + 6,
                       min(left, geo.x() + geo.width() - width - 6))
            top = max(geo.y() + 6,
                      min(top, geo.y() + geo.height() - height - 6))
        menu.setFixedSize(width, height)
        bg_ok = _LAYER_SHELL.claim(
            backdrop, 0,
            anchors=(_LAYER_SHELL.ANCHOR_TOP | _LAYER_SHELL.ANCHOR_BOTTOM
                     | _LAYER_SHELL.ANCHOR_LEFT | _LAYER_SHELL.ANCHOR_RIGHT),
            zone=-1, layer=_LAYER_SHELL.LAYER_TOP,
            keyboard=_LAYER_SHELL.KEYBOARD_NONE)
        menu_ok = _LAYER_SHELL.claim(
            menu, 0,
            anchors=_LAYER_SHELL.ANCHOR_TOP | _LAYER_SHELL.ANCHOR_LEFT,
            zone=-1, layer=_LAYER_SHELL.LAYER_OVERLAY,
            keyboard=_LAYER_SHELL.KEYBOARD_EXCLUSIVE,
            margins=(left, top, 0, 0))
        if not bg_ok:
            if geo is not None:
                backdrop.setGeometry(geo)
            else:
                backdrop.resize(width, height)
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
        self._menu_backdrop = backdrop
        self._menu_window = menu

    def _window_action(self, con_id, name):
        def run():
            try:
                native_windows.action(con_id, name)
            except Exception as exc:
                LOG.debug("Sway %s on window %s failed: %s", name, con_id, exc)

        threading.Thread(target=run, name="jawnos-shell-window-action",
                         daemon=True).start()

    def _render_workspaces(self, workspaces):
        clean = [w for w in workspaces if isinstance(w, dict)]
        signature = tuple(
            (str(w.get("name") or w.get("num") or ""),
             bool(w.get("focused")), bool(w.get("urgent")),
             bool(w.get("visible")))
            for w in clean
        )
        if signature == self._ws_signature:
            return
        self._ws_signature = signature

        while self.ws_layout.count():
            item = self.ws_layout.takeAt(0)
            widget = item.widget()
            if widget is not None:
                widget.deleteLater()

        for workspace in clean:
            name = str(workspace.get("name") or workspace.get("num") or "?")
            button = QPushButton(name)
            button.setProperty("ws", True)
            button.setProperty("active", bool(workspace.get("focused")))
            button.setProperty("urgent", bool(workspace.get("urgent"))
                               and not workspace.get("focused"))
            button.setToolTip("Switch to workspace %s" % name)
            button.setCursor(Qt.CursorShape.PointingHandCursor)
            button.clicked.connect(
                lambda _checked=False, n=name: self._on_workspace(n))
            self.ws_layout.addWidget(button)
        self._repolish(self.ws_box)

    def _render_app(self, key, title):
        if not key:
            self.app_label.setText("")
            self.app_icon.clear()
            self.app_icon.setVisible(False)
            self.app_box.setToolTip("")
            return
        self.app_label.setText(self._elide(self.app_label, _pretty_app_name(key)))
        self.app_box.setToolTip(title or key)
        icon = self._icon_for(key)
        if icon is not None and not icon.isNull():
            self.app_icon.setPixmap(icon.pixmap(16, 16))
            self.app_icon.setVisible(True)
        else:
            self.app_icon.clear()
            self.app_icon.setVisible(False)

    def _icon_for(self, key):
        low = (key or "").lower()
        if low in self._icon_cache:
            return self._icon_cache[low]
        icon = None
        if low.startswith("jawnos"):
            path = os.path.join(DESKTOP_DIR, "icons", "jawnos.png")
            if os.path.exists(path):
                icon = QIcon(path)
                if icon.isNull():
                    icon = None
        if icon is None:
            for candidate in _icon_candidates(key):
                icon = QIcon.fromTheme(candidate)
                if not icon.isNull():
                    break
        if icon is None or icon.isNull():
            icon = QIcon.fromTheme("application-x-executable")
        if icon is None or icon.isNull():
            icon = self.style().standardIcon(QStyle.StandardPixmap.SP_FileIcon)
        self._icon_cache[low] = icon
        return icon

    def _on_workspace(self, name):
        def switch():
            try:
                usage.swaymsg(["-t", "command",
                               "workspace " + _sway_quote(name)])
            except Exception as exc:
                LOG.debug("workspace switch to %s failed: %s", name, exc)

        threading.Thread(target=switch, name="jawnos-shell-workspace",
                         daemon=True).start()

    # ---- launcher --------------------------------------------------------

    def _on_launcher(self):
        exe = shutil.which("fuzzel")
        if exe:
            try:
                subprocess.Popen([exe], env=_sway_env())
                return
            except OSError as exc:
                LOG.warning("fuzzel would not start (%s); using the built-in "
                            "prompt", exc)

        # No parent: a layer surface cannot parent an xdg_toplevel. The dialog
        # is its own window and takes the keyboard normally when opened.
        text, ok = QInputDialog.getText(None, "Run", "Command")
        text = (text or "").strip()
        if not ok or not text:
            return
        try:
            subprocess.Popen(["/bin/sh", "-c", text], env=_sway_env())
        except OSError as exc:
            LOG.warning("could not run %r: %s", text, exc)

    # ---- manager: today's app time --------------------------------------

    def set_usage(self, text, ok):
        self.usage_label.setText(text)
        self.usage_label.setProperty("offline", not ok)
        self._repolish(self.usage_label)

    # ---- playerctl: now playing -----------------------------------------

    def set_music(self, text):
        if text:
            elided = self._elide(self.music_label, text)
            self.music_label.setText(elided)
            self.music_label.setToolTip(text)
            self.music_label.setVisible(True)
        else:
            self.music_label.setVisible(False)

    # ---- manager: native notification cards ------------------------------

    def apply_notices(self, rows):
        """Show the notices this session has not shown yet.

        The first batch seeds the seen set from history, so starting the bar
        never replays old notices; later batches show only new ones.
        """
        if not isinstance(rows, list):
            return
        if not self._notices_seeded:
            for row in rows:
                key = notice_key(row)
                if key:
                    self._notice_keys.add(key)
            self._notices_seeded = True
            return
        fresh = unseen_notices(rows, self._notice_keys)
        for row in rows:
            key = notice_key(row)
            if key:
                self._notice_keys.add(key)
        if self.toasts is None:
            return
        for row in reversed(fresh[:NOTICE_MAX]):
            self.toasts.add_notice(row)

    def open_notice(self, notice):
        """A native card press asks the page to open the app the notice names.

        The in-page notice card is a door (jawnosNotificationOpener); the
        native card outside the page asks the Manager to broadcast the same
        console command (`notificationOpen`), so one press opens the
        appointment window wherever the notice was drawn. Never blocks the
        GUI: the request runs on a daemon thread.
        """
        if not isinstance(notice, dict):
            return
        app = str(notice.get("app") or "")
        timestamp = str(notice.get("timestamp") or "")

        def work():
            try:
                client = usage.ManagerClient(jawn_dir=self.jawn_dir,
                                             timeout=4.0)
                client.post_form("/manager/notifications/open",
                                 {"app": app, "timestamp": timestamp})
            except Exception as exc:
                LOG.debug("notification open request failed: %s", exc)

        threading.Thread(target=work, name="jawnos-shell-notice-open",
                         daemon=True).start()

    # ---- lifecycle -------------------------------------------------------

    def start(self):
        self.show()
        if self.toasts is None:
            self.toasts = ToastWindow(self.args, on_open=self.open_notice)
        LOG.debug("bar size hint %s, minimum %s, font height %d",
                  self.sizeHint(), self.minimumSizeHint(),
                  self.fontMetrics().height())
        self._tick_clock()
        self.clock_timer = QTimer(self)
        self.clock_timer.timeout.connect(self._tick_clock)
        self.clock_timer.start(1000)

        self.worker = _Worker(self)
        self.worker.start()

        if not self.using_layer_shell:
            if QGuiApplication.platformName().startswith("wayland"):
                # Wait for Sway to map the window, off the GUI thread.
                threading.Thread(target=self._place_sway_window,
                                 name="jawnos-shell-place", daemon=True).start()
            else:
                QTimer.singleShot(50, self._place_x11)

    def _place_x11(self):
        screen = QGuiApplication.primaryScreen()
        if screen is None:
            return
        geometry = screen.geometry()
        self.setGeometry(geometry.x(), geometry.y(),
                         geometry.width(), self.height)
        self.raise_()

    def _place_sway_window(self):
        """Float the fallback bar at the output's top edge (no layer role).

        A normal Wayland toplevel cannot reserve an exclusive zone, so this asks
        Sway to float it at 0,0, fill the output width, and stick it to every
        workspace. It then overlays windows: a fullscreen window covers it.

        The criteria command only sees windows Sway has already mapped, and
        ``show()`` returns before that commit, so wait (briefly, up to 5 s) for
        the app_id to appear in the tree. Runs on a daemon thread: swaymsg is a
        blocking subprocess and must never stall the bar.
        """
        if not usage.swaymsg_available():
            return
        try:
            outputs = [o for o in (usage.swaymsg(["-t", "get_outputs"]) or [])
                       if isinstance(o, dict)]
            width = 0
            for output in outputs:
                if output.get("focused") or output.get("active"):
                    width = int((output.get("rect") or {}).get("width") or 0)
                    if width:
                        break
            if not width:
                for output in outputs:
                    width = int((output.get("rect") or {}).get("width") or 0)
                    if width:
                        break
            if not width:
                width = 1024
            for _attempt in range(20):
                if _tree_find_app(usage.get_tree(), "jawnos-session"):
                    break
                time.sleep(0.25)
            # Sway refuses to make a floating window shorter than 50px
            # (floating_minimum_size, default 75x50). Lower the height floor --
            # only as far as the bar itself -- so a 30px bar is possible.
            if self.height < 50:
                usage.swaymsg(["-t", "command",
                               "floating_minimum_size 75 x %d" % self.height])
            # Resize before moving: Sway re-centres a floating window when its
            # size changes, so a move first would be undone.
            command = (
                '[app_id="jawnos-session"] floating enable, border none, '
                'resize set width %d px height %d px, move position 0 0, '
                'sticky enable' % (width, self.height))
            usage.swaymsg(["-t", "command", command])
        except Exception as exc:
            LOG.debug("could not place the fallback bar in Sway: %s", exc)

    def stop(self):
        self._close_layer_menu()
        if self.worker is not None:
            self.worker.stop_now()
            self.worker = None
        if self.toasts is not None:
            self.toasts.close()
            self.toasts = None

    def quit(self):
        self.stop()
        if QApplication is not None:
            QApplication.quit()

    def closeEvent(self, event):
        self.stop()
        super().closeEvent(event)
        if QApplication is not None:
            QApplication.quit()


# --------------------------------------------------------------------------
# Background work
# --------------------------------------------------------------------------

class _Worker(threading.Thread):
    """Sway events plus the slow clocks, all off the GUI thread."""

    def __init__(self, shell):
        super().__init__(name="jawnos-shell-worker", daemon=True)
        self.shell = shell
        self.signals = shell.signals
        self.stop = threading.Event()
        self._want_sway = threading.Event()
        self._client = None
        self._last_sway = 0.0
        self._last_usage = 0.0
        self._last_music = 0.0
        self._last_notices = 0.0
        self._sway_warned = False
        self._playerctl = (shutil.which("playerctl")
                           if shell.music_enabled else None)
        self._sway_reader = None
        self._proc = None
        self._proc_lock = threading.Lock()

    def stop_now(self):
        """Stop the loops and end the swaymsg subscription, if one is open."""
        self.stop.set()
        with self._proc_lock:
            proc = self._proc
        if proc is not None:
            try:
                proc.terminate()
            except OSError:
                pass

    def _emit(self, signal, *args):
        try:
            signal.emit(*args)
        except Exception:
            # The window can be gone while a refresh is in flight.
            pass

    # ---- main loop -------------------------------------------------------

    def run(self):
        if not compositor_ipc.available():
            if usage.swaymsg_available():
                self._sway_reader = threading.Thread(
                    target=self._read_sway, name="jawnos-shell-sway",
                    daemon=True)
                self._sway_reader.start()
            else:
                LOG.warning("swaymsg was not found; the workspace and focus "
                            "indicators stay empty")

        self._refresh_sway()
        self._refresh_notices()
        while not self.stop.wait(POLL_SECONDS):
            now = time.monotonic()
            if self._want_sway.is_set() or \
                    now - self._last_sway >= SWAY_POLL_SECONDS:
                self._want_sway.clear()
                self._refresh_sway()
            if now - self._last_usage >= USAGE_SECONDS:
                self._refresh_usage()
            if self._playerctl and now - self._last_music >= MUSIC_SECONDS:
                self._refresh_music()
            if now - self._last_notices >= NOTIFY_SECONDS:
                self._refresh_notices()

    # ---- Sway ------------------------------------------------------------

    def _read_sway(self):
        """Subscribe to window/workspace events; set a flag on each one."""
        while not self.stop.is_set():
            proc = None
            try:
                proc = subprocess.Popen(
                    ["swaymsg", "-t", "subscribe",
                     '["window","workspace","shutdown"]'],
                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    text=True, bufsize=1, env=_sway_env())
                with self._proc_lock:
                    self._proc = proc
                for line in proc.stdout:
                    if self.stop.is_set():
                        break
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        event = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(event, dict):
                        continue
                    if event.get("change") == "exit" and \
                            "container" not in event and \
                            "current" not in event:
                        LOG.info("Sway is exiting; closing the session bar")
                        self._emit(self.signals.quit)
                        self.stop.set()
                        break
                    if "container" in event or "current" in event or \
                            event.get("change") in ("focus", "new", "close",
                                                    "move", "urgent",
                                                    "rename", "reload"):
                        self._want_sway.set()
            except OSError as exc:
                if not self._sway_warned:
                    self._sway_warned = True
                    LOG.warning("could not subscribe to Sway events: %s", exc)
            except Exception as exc:
                LOG.debug("Sway subscription ended: %s", exc)
            finally:
                with self._proc_lock:
                    if self._proc is proc:
                        self._proc = None
                if proc is not None:
                    try:
                        proc.terminate()
                        proc.wait(timeout=2)
                    except Exception:
                        try:
                            proc.kill()
                        except OSError:
                            pass
            if not self.stop.is_set():
                self.stop.wait(5)

    def _refresh_compositor(self):
        key, title, ok = usage.focused_detail_from_compositor()
        if not ok:
            return
        windows = bar_windows(compositor_ipc.windows())
        if key in TASKBAR_SKIP_APPS:
            key, title = self._last_focus
        elif key:
            self._last_focus = (key, title or "")
        else:
            title = ""
        self._emit(self.signals.sway, [], key or "", title)
        self._emit(self.signals.windows, windows)

    def _refresh_sway(self):
        self._last_sway = time.monotonic()
        if compositor_ipc.available():
            self._refresh_compositor()
            return
        if not usage.swaymsg_available():
            return
        try:
            workspaces = usage.get_workspaces()
            tree = usage.get_tree()
            windows = sway_windows(tree)
            key, ok = usage.focused_key_from_tree(tree)
            if not ok:
                # A transient IPC miss must not blank the current indicator.
                return
            focused = next((w for w in windows if w.get("focused")), None)
            if focused:
                key = str(focused.get("app") or "")
                title = str(focused.get("name") or "").strip()
                self._last_focus = (key, title)
            elif key in TASKBAR_SKIP_APPS:
                # The floating widget can hold focus; keep naming the last
                # window the person was in instead of the widget itself.
                key, title = self._last_focus
            else:
                title = ""
                if key:
                    node = usage.focused_container(tree)
                    if isinstance(node, dict):
                        title = (node.get("name") or "").strip()
                self._last_focus = (key or "", title)
            self._emit(self.signals.sway, workspaces, key or "", title)
            self._emit(self.signals.windows, windows)
        except Exception as exc:
            LOG.debug("Sway refresh failed: %s", exc)

    # ---- today's app time ------------------------------------------------

    def _refresh_usage(self):
        self._last_usage = time.monotonic()
        total = None
        try:
            if self._client is None:
                self._client = usage.ManagerClient(
                    jawn_dir=self.shell.jawn_dir, timeout=4.0)
            total = self._client.total_ms_today()
        except Exception as exc:
            LOG.debug("today's app time is unavailable: %s", exc)
            total = None
        if total is None:
            self._emit(self.signals.usage, "Today \u2014", False)
        else:
            self._emit(self.signals.usage,
                       "Today " + usage.format_duration(total), True)

    # ---- native notifications -------------------------------------------

    def _refresh_notices(self):
        self._last_notices = time.monotonic()
        try:
            if self._client is None:
                self._client = usage.ManagerClient(
                    jawn_dir=self.shell.jawn_dir, timeout=4.0)
            answer = self._client.get_json("/manager/notifications/status")
        except Exception as exc:
            LOG.debug("notifications are unavailable: %s", exc)
            return
        if not isinstance(answer, dict):
            return
        rows = answer.get("notifications")
        if isinstance(rows, list):
            self._emit(self.signals.notices, rows)

    # ---- now playing -----------------------------------------------------

    def _refresh_music(self):
        self._last_music = time.monotonic()
        if not self._playerctl:
            return
        try:
            done = subprocess.run(
                [self._playerctl, "metadata", "--format",
                 "{{status}}\t{{artist}}\t{{title}}"],
                capture_output=True, text=True, timeout=2.0, env=_sway_env())
        except (OSError, subprocess.TimeoutExpired):
            return
        text = ""
        if done.returncode == 0:
            parts = done.stdout.rstrip("\n").split("\t")
            status = parts[0] if parts else ""
            artist = parts[1] if len(parts) > 1 else ""
            title = parts[2] if len(parts) > 2 else ""
            if status == "Playing" and (artist or title):
                text = "\u266a " + " \u2014 ".join(
                    piece for piece in (artist, title) if piece)
        self._emit(self.signals.music, text or None)


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawnos-shell",
        description="The JawnOS session bar: launcher, Sway workspaces, focused "
                    "app, today's app time, clock and optional now-playing.")
    parser.add_argument("--height", type=int, default=BAR_HEIGHT,
                        help="bar height in pixels (default: %d)" % BAR_HEIGHT)
    parser.add_argument("--jawn-dir", default=None,
                        help="the jawn tree for the usage summary (default: the "
                             "desktop setting, or $JAWNOS_DIR)")
    parser.add_argument("--no-layer-shell", action="store_true",
                        help="use an ordinary frameless window instead of a "
                             "layer-shell panel (debugging)")
    parser.add_argument("--no-music", action="store_true",
                        help="do not look for playerctl / now-playing")
    parser.add_argument("--verbose", action="store_true",
                        help="log debug detail (Sway IPC and manager errors)")
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s jawnos-shell %(levelname)s %(message)s",
        stream=sys.stderr,
    )

    if _QT_ERROR is not None:
        LOG.error("PySide6 is not available (%s); the session bar cannot "
                  "start", _QT_ERROR)
        return 1
    if not os.environ.get("WAYLAND_DISPLAY") and not os.environ.get("DISPLAY"):
        LOG.error("no Wayland or X display; the session bar cannot start")
        return 1

    _prepare_wayland_env()

    app = QApplication([sys.argv[0]])
    app.setApplicationName("jawnos-session")
    app.setApplicationDisplayName("JawnOS")
    app.setOrganizationName("JawnOS")
    # Wayland derives app_id from this; Sway's fallback rule matches it.
    try:
        app.setDesktopFileName("jawnos-session")
    except Exception:
        pass

    shell = Shell(args)

    def _on_signal(signum, _frame):
        LOG.info("received signal %s; stopping the session bar", signum)
        app.quit()

    # The clock timer calls back into Python every second, which is also what
    # lets a SIGTERM/SIGINT handler run while Qt owns the event loop.
    for signum in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(signum, _on_signal)
        except Exception:
            pass

    shell.start()
    try:
        code = app.exec()
    except KeyboardInterrupt:
        code = 0
    finally:
        shell.stop()
    return code


if __name__ == "__main__":
    sys.exit(main())
