"""OS-level obstacles for the floating desktop Jawn.

The companion used to know only about the in-page windows the manager page
reported. On the desktop surface it could sit over another application's
window, button or paragraph and never notice when that window moved. This
module reads the desktop itself:

* X11 top-level windows through libX11 (geometry, frame extents, WM_CLASS,
  hidden state, active window), with pure parsers for the xprop/xwininfo/xdotool
  answers used by tests and any subprocess fallback;
* Sway containers through the same tree the usage watcher already reads;
* visible accessible controls and text through AT-SPI2 when python3-gi/Atspi
  is installed (geometry and role only - never names or text content).

The live readers run on a daemon thread and expose one immutable snapshot, so
the GTK main loop only reads a list and never waits on the X server or the
accessibility bus.
"""

import ctypes
import ctypes.util
import json
import logging
import os
import re
import shutil
import subprocess
import threading
import time
from collections import deque

from . import placement

try:
    from . import usage
except ImportError:  # pragma: no cover - direct module import in tests
    import usage  # type: ignore

try:
    from . import compositor_ipc
except ImportError:  # pragma: no cover - direct module import in tests
    compositor_ipc = None  # type: ignore

# Layer-shell / session helpers that are never obstacles to the companion.
COMPOSITOR_SKIP_APPS = ("jawnos-session", "jawnos-voice-widget", "jawnos-voice")

LOG = logging.getLogger("jawnos.desktop.obstacles")

# Relative importance when there is no fully clear cell left: a clickable is
# worse to cover than a window edge, and text is the soft layer he may fall
# back to when the desk is full.
WINDOW_WEIGHT = 2
CONTROL_WEIGHT = 4
TEXT_WEIGHT = 1

OBSTACLE_POLL_SECONDS = 0.35
ELEMENTS_POLL_SECONDS = 1.6

_PROP_RE = re.compile(r"^([A-Za-z0-9_]+)(?:\([^)]*\))?\s*=\s*(.*)$")
_QUOTED_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')


# --- pure X11 / Sway parsers ------------------------------------------------

def parse_client_list(text):
    """Window ids from ``xprop -root _NET_CLIENT_LIST_STACKING`` (or plain list)."""
    value = str(text or "")
    if "=" in value:
        value = value.split("=", 1)[1]
    ids = []
    for token in re.findall(r"0x[0-9a-fA-F]+|\d+", value):
        try:
            wid = int(token, 0)
        except ValueError:
            continue
        if wid > 0:
            ids.append(wid)
    return ids


def parse_x11_geometry(text):
    """One window's inner geometry from xwininfo or ``xdotool --shell`` text."""
    value = str(text or "")
    fields = {}
    for line in value.splitlines():
        line = line.strip()
        if not line:
            continue
        if ":" in line:
            key, _, raw = line.partition(":")
            fields[key.strip().lower()] = raw.strip()
        elif "=" in line:
            key, _, raw = line.partition("=")
            fields[key.strip().lower()] = raw.strip()
    aliases = {
        "left": ("absolute upper-left x", "x", "left"),
        "top": ("absolute upper-left y", "y", "top"),
        "width": ("width", "w"),
        "height": ("height", "h"),
    }
    out = {}
    for name, keys in aliases.items():
        for key in keys:
            if key in fields:
                try:
                    out[name] = int(fields[key])
                except (TypeError, ValueError):
                    pass
                break
    if not all(name in out for name in ("left", "top", "width", "height")):
        return None
    if out["width"] <= 0 or out["height"] <= 0:
        return None
    return out


def parse_x11_props(text):
    """The handful of xprop properties the obstacle reader uses."""
    props = {"state": [], "types": [], "frame_extents": None}
    for line in str(text or "").splitlines():
        match = _PROP_RE.match(line.strip())
        if not match:
            continue
        name, raw = match.group(1), match.group(2).strip()
        if name == "WM_CLASS":
            quoted = _QUOTED_RE.findall(raw)
            names = [item.replace('\\"', '"').replace("\\\\", "\\")
                     for item in quoted]
            props["app"] = names[-1] if names else raw
        elif name in ("_NET_WM_NAME", "WM_NAME"):
            quoted = _QUOTED_RE.findall(raw)
            if "title" not in props:
                props["title"] = quoted[0] if quoted else raw
        elif name == "_NET_WM_PID":
            try:
                props["pid"] = int(raw.split(",", 1)[0].strip())
            except ValueError:
                pass
        elif name == "_NET_WM_STATE":
            props["state"] = [part.strip() for part in raw.split(",") if part.strip()]
        elif name == "_NET_WM_WINDOW_TYPE":
            props["types"] = [part.strip() for part in raw.split(",") if part.strip()]
        elif name == "_NET_FRAME_EXTENTS":
            values = []
            for part in raw.split(","):
                try:
                    values.append(max(0, int(part.strip())))
                except ValueError:
                    pass
            if len(values) == 4:
                props["frame_extents"] = tuple(values)
    return props


def window_box(geometry, frame_extents=None):
    """The outer window box, adding EWMH frame extents when present."""
    if not isinstance(geometry, dict):
        return None
    try:
        left = float(geometry["left"])
        top = float(geometry["top"])
        width = float(geometry["width"])
        height = float(geometry["height"])
    except (KeyError, TypeError, ValueError):
        return None
    if width <= 0 or height <= 0:
        return None
    ext = frame_extents if isinstance(frame_extents, (tuple, list)) else (0, 0, 0, 0)
    if len(ext) != 4:
        ext = (0, 0, 0, 0)
    left_ext = max(0.0, float(ext[0] or 0))
    right_ext = max(0.0, float(ext[1] or 0))
    top_ext = max(0.0, float(ext[2] or 0))
    bottom_ext = max(0.0, float(ext[3] or 0))
    return {
        "left": left - left_ext,
        "top": top - top_ext,
        "right": left + width + right_ext,
        "bottom": top + height + bottom_ext,
    }


def make_window_obstacle(box, app="", active=False, kind="window", weight=None):
    if not isinstance(box, dict):
        return None
    try:
        left = float(box["left"])
        top = float(box["top"])
        right = float(box["right"])
        bottom = float(box["bottom"])
    except (KeyError, TypeError, ValueError):
        return None
    if right <= left or bottom <= top:
        return None
    return {
        "left": left,
        "top": top,
        "right": right,
        "bottom": bottom,
        "weight": float(weight if weight is not None else WINDOW_WEIGHT),
        "active": bool(active),
        "app": str(app or kind or "window"),
        "kind": kind,
    }


# Accessibility roles: controls are never stood on; text is soft and stepped
# off when a clear cell exists. Container/document roles are omitted because
# their boxes cover whole windows. Browser chrome adds tab strips and column
# headers (sortable tables) to the clickable tier; an element exposing an
# Action interface is promoted to a control even when its role is generic or
# an icon, which catches custom-drawn buttons that have no button role.
_CONTROL_ROLES = frozenset({
    "button", "push button", "toggle button", "check box", "radio button",
    "checkbox", "radio", "switch", "link", "menu item", "check menu item",
    "radio menu item", "menu item check", "menu item radio", "combo box",
    "combo", "list item", "tree item", "tab", "page tab", "page tab list",
    "tab list", "entry", "text entry", "password text", "spin button",
    "slider", "scroll bar", "menu", "menu bar", "tool bar",
    "tool bar item", "check menu", "radio menu", "column header",
    "row header", "table column header", "table row header",
    "color chooser", "date editor", "dial", "font chooser",
})
_TEXT_ROLES = frozenset({
    "label", "text", "paragraph", "heading", "caption", "static",
    "static text", "status bar", "tool tip", "table cell", "tree cell",
    "list cell", "image", "icon",
})
# A whole document or container may technically carry an action, but its box
# covers the desk; only leaf-ish roles are promoted through the Action check.
_ACTION_ROLES = frozenset({
    "label", "icon", "image", "heading", "table cell", "tree cell",
    "list cell", "panel", "section", "filler", "grouping", "unknown", "",
})


def _clean_role(role):
    name = re.sub(r"[_-]+", " ", str(role or "").strip().lower())
    return re.sub(r"\s+", " ", name)


def element_kind(role, clickable=False):
    """Classify an accessible role as ``control``, ``text`` or ``''``.

    ``clickable`` is true when the element exposes an accessible action; a
    generic/custom surface or an icon with an action is a control, never a
    soft image he may stand on.
    """
    name = _clean_role(role)
    if name in _CONTROL_ROLES:
        return "control"
    if clickable and name in _ACTION_ROLES:
        return "control"
    if name in _TEXT_ROLES:
        return "text"
    return ""


def make_element_obstacle(rect, role, app="", clickable=False):
    """One accessible element as an obstacle, using only role and bounds."""
    kind = element_kind(role, clickable)
    if not kind:
        return None
    if not isinstance(rect, dict):
        return None
    try:
        left = float(rect["left"])
        top = float(rect["top"])
        right = float(rect["right"])
        bottom = float(rect["bottom"])
    except (KeyError, TypeError, ValueError):
        return None
    if right - left < 4 or bottom - top < 4:
        return None
    label = (str(app or "").strip() + " " + kind).strip()
    return {
        "left": left,
        "top": top,
        "right": right,
        "bottom": bottom,
        "weight": float(CONTROL_WEIGHT if kind == "control" else TEXT_WEIGHT),
        "active": False,
        "app": label,
        "kind": kind,
    }


def app_excluded(name, excluded_apps):
    """True when an AT-SPI application is one the companion should ignore.

    The desktop's own manager page is excluded because the page reports its
    in-app obstacles itself, but the separate JawnOS Browse window is another
    application: its back button and tab close controls must stay in the
    obstacle list so the companion never parks on browser chrome.
    """
    lname = str(name or "").strip().lower()
    if "jawnos" in lname and "browse" in lname:
        return False
    return any(str(token).strip().lower() in lname
               for token in excluded_apps or ()
               if str(token).strip())


def dedupe_obstacles(obstacles):
    """Drop exact repeats (the same box and kind from two readers)."""
    seen = set()
    out = []
    for item in obstacles or []:
        if not isinstance(item, dict):
            continue
        try:
            key = (
                round(float(item.get("left", 0))),
                round(float(item.get("top", 0))),
                round(float(item.get("right", 0))),
                round(float(item.get("bottom", 0))),
                str(item.get("kind") or ""),
                str(item.get("app") or ""),
            )
            float(item["left"])
            float(item["right"])
        except (KeyError, TypeError, ValueError):
            continue
        if key in seen:
            continue
        seen.add(key)
        out.append(item)
    return out


def sway_windows(tree, own_pid=0, exclude_pids=None):
    """Visible Sway leaf windows as obstacles ({left,top,right,bottom,...})."""
    if not isinstance(tree, dict):
        return []
    exclude = {int(own_pid or 0)}
    for pid in exclude_pids or ():
        try:
            exclude.add(int(pid))
        except (TypeError, ValueError):
            continue
    exclude.discard(0)
    focused = None
    try:
        focused = usage.focused_container(tree)
    except Exception:
        focused = None
    out = []
    try:
        nodes = list(usage.walk_tree(tree))
    except Exception:
        return []
    for node in nodes:
        if not isinstance(node, dict):
            continue
        rect = node.get("rect")
        if not isinstance(rect, dict):
            continue
        try:
            pid = int(node.get("pid") or 0)
        except (TypeError, ValueError):
            pid = 0
        app = ""
        try:
            app = usage.container_app_key(node)
        except Exception:
            app = ""
        if not pid and not app:
            continue
        if pid and pid in exclude:
            continue
        if node.get("visible") is False:
            continue
        if node.get("scratchpad_state") not in (None, "", "none"):
            continue
        try:
            left = float(rect.get("x", 0))
            top = float(rect.get("y", 0))
            width = float(rect.get("width", 0))
            height = float(rect.get("height", 0))
        except (TypeError, ValueError):
            continue
        if width <= 1 or height <= 1:
            continue
        obstacle = make_window_obstacle(
            {"left": left, "top": top,
             "right": left + width, "bottom": top + height},
            app=app or "window",
            active=(focused is not None and node is focused) or bool(node.get("focused")),
            kind="window")
        if obstacle:
            out.append(obstacle)
    return out


def compositor_windows(response=None, own_pid=0, exclude_pids=None,
                       skip_apps=COMPOSITOR_SKIP_APPS):
    """Visible JawnOS compositor rows as obstacles ({left,top,right,bottom,...}).

    Native toplevels and page-window content surfaces on the active desk are
    obstacles; a page row with no bound surface is DOM inside the page and is
    already reported by the in-page layout obstacles. Rows are filtered like
    ``sway_windows``: hidden, minimized, occluded and off-desk rows are skipped.
    """
    if response is None:
        if compositor_ipc is None or not compositor_ipc.available():
            return []
        response = compositor_ipc.request("list")
    if not isinstance(response, dict) or not response.get("ok"):
        return []
    try:
        active = int(response.get("active_desk") or 0)
    except (TypeError, ValueError):
        active = 0
    skip = {str(app) for app in (skip_apps or ())}
    out = []
    for row in response.get("windows") or []:
        if not isinstance(row, dict):
            continue
        kind = str(row.get("kind") or "native")
        is_page = kind == "page"
        app = str(row.get("app") or "")
        if app in skip:
            continue
        try:
            desk = int(row.get("desk") or active or 0)
        except (TypeError, ValueError):
            desk = active
        if active and desk and desk != active:
            continue
        if row.get("minimized"):
            continue
        if row.get("mapped") is False:
            continue
        if row.get("visible") is False:
            continue
        if row.get("occluded"):
            continue
        if is_page and not row.get("surface"):
            continue
        try:
            left = float(row.get("x") or 0)
            top = float(row.get("y") or 0)
            width = float(row.get("w") or 0)
            height = float(row.get("h") or 0)
        except (TypeError, ValueError):
            continue
        if width <= 1 or height <= 1:
            continue
        obstacle = make_window_obstacle(
            {"left": left, "top": top,
             "right": left + width, "bottom": top + height},
            app=app or str(row.get("name") or "window"),
            active=bool(row.get("focused")),
            kind="window")
        if obstacle:
            out.append(obstacle)
    return out


# --- X11 ctypes reader ------------------------------------------------------

_X11_ERROR_HANDLER = None


def _install_x11_error_handler(lib):
    global _X11_ERROR_HANDLER
    if _X11_ERROR_HANDLER is None:
        handler_type = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)
        _X11_ERROR_HANDLER = handler_type(lambda _display, _event: 0)
    try:
        lib.XSetErrorHandler.argtypes = [type(_X11_ERROR_HANDLER)]
        lib.XSetErrorHandler.restype = ctypes.c_void_p
        lib.XSetErrorHandler(_X11_ERROR_HANDLER)
    except Exception:
        pass


class X11WindowReader:
    """Read EWMH top-level windows through libX11 without spawning tools."""

    def __init__(self, logger=None):
        self.log = logger or LOG
        self.lib = None
        self.display = None
        self.root = 0
        self._atoms = {}
        name = ctypes.util.find_library("X11") or "libX11.so.6"
        try:
            lib = ctypes.CDLL(name)
            lib.XOpenDisplay.argtypes = [ctypes.c_char_p]
            lib.XOpenDisplay.restype = ctypes.c_void_p
            lib.XCloseDisplay.argtypes = [ctypes.c_void_p]
            lib.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
            lib.XDefaultRootWindow.restype = ctypes.c_ulong
            lib.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
            lib.XInternAtom.restype = ctypes.c_ulong
            lib.XGetWindowProperty.argtypes = [
                ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong,
                ctypes.c_long, ctypes.c_long, ctypes.c_int, ctypes.c_ulong,
                ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_int),
                ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_ulong),
                ctypes.POINTER(ctypes.c_void_p),
            ]
            lib.XGetWindowProperty.restype = ctypes.c_int
            lib.XFree.argtypes = [ctypes.c_void_p]
            lib.XFree.restype = ctypes.c_int
            lib.XGetGeometry.argtypes = [
                ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong),
                ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
                ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint),
                ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint),
            ]
            lib.XGetGeometry.restype = ctypes.c_int
            lib.XTranslateCoordinates.argtypes = [
                ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong,
                ctypes.c_int, ctypes.c_int,
                ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
                ctypes.POINTER(ctypes.c_ulong),
            ]
            lib.XTranslateCoordinates.restype = ctypes.c_int
            lib.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
            lib.XSync.restype = ctypes.c_int
            _install_x11_error_handler(lib)
            display = lib.XOpenDisplay(None)
            if not display:
                return
            self.lib = lib
            self.display = display
            self.root = int(lib.XDefaultRootWindow(display))
        except Exception as exc:
            self.log.info("X11 window reader unavailable: %s", exc)
            self.lib = None
            self.display = None

    @property
    def available(self):
        return bool(self.lib is not None and self.display)

    def close(self):
        if self.lib is not None and self.display:
            try:
                self.lib.XCloseDisplay(self.display)
            except Exception:
                pass
        self.display = None

    def _atom(self, name):
        if name not in self._atoms:
            self._atoms[name] = int(self.lib.XInternAtom(
                self.display, name.encode("utf-8"), 0))
        return self._atoms[name]

    def _prop(self, wid, name, max_items=8192):
        if not self.available:
            return None, []
        atom = self._atom(name)
        actual = ctypes.c_ulong(0)
        fmt = ctypes.c_int(0)
        nitems = ctypes.c_ulong(0)
        after = ctypes.c_ulong(0)
        data = ctypes.c_void_p()
        try:
            rc = self.lib.XGetWindowProperty(
                self.display, int(wid), atom, 0, int(max_items), 0, 0,
                ctypes.byref(actual), ctypes.byref(fmt),
                ctypes.byref(nitems), ctypes.byref(after),
                ctypes.byref(data))
        except Exception:
            return None, []
        if rc != 0 or not data.value or not actual.value:
            if data.value:
                try:
                    self.lib.XFree(data)
                except Exception:
                    pass
            return None, []
        try:
            count = int(nitems.value)
            if fmt.value == 32:
                arr = ctypes.cast(data, ctypes.POINTER(ctypes.c_ulong))
                return int(fmt.value), [int(arr[i]) for i in range(count)]
            if fmt.value == 8:
                raw = ctypes.string_at(data.value, count)
                return int(fmt.value), raw
            if fmt.value == 16:
                arr = ctypes.cast(data, ctypes.POINTER(ctypes.c_ushort))
                return int(fmt.value), [int(arr[i]) for i in range(count)]
        except Exception:
            pass
        finally:
            try:
                self.lib.XFree(data)
            except Exception:
                pass
        return None, []

    def _geometry(self, wid):
        root = ctypes.c_ulong(0)
        x = ctypes.c_int(0)
        y = ctypes.c_int(0)
        width = ctypes.c_uint(0)
        height = ctypes.c_uint(0)
        border = ctypes.c_uint(0)
        depth = ctypes.c_uint(0)
        try:
            ok = self.lib.XGetGeometry(
                self.display, int(wid), ctypes.byref(root),
                ctypes.byref(x), ctypes.byref(y),
                ctypes.byref(width), ctypes.byref(height),
                ctypes.byref(border), ctypes.byref(depth))
        except Exception:
            return None
        if not ok or width.value <= 1 or height.value <= 1:
            return None
        dest_x = ctypes.c_int(0)
        dest_y = ctypes.c_int(0)
        child = ctypes.c_ulong(0)
        try:
            self.lib.XTranslateCoordinates(
                self.display, int(wid), self.root, 0, 0,
                ctypes.byref(dest_x), ctypes.byref(dest_y), ctypes.byref(child))
        except Exception:
            return None
        return {
            "left": dest_x.value,
            "top": dest_y.value,
            "width": width.value,
            "height": height.value,
        }

    def read(self, own_pid=0, own_xid=0, exclude_pids=None):
        if not self.available:
            return []
        exclude = {int(own_pid or 0)}
        for pid in exclude_pids or ():
            try:
                exclude.add(int(pid))
            except (TypeError, ValueError):
                continue
        exclude.discard(0)
        own_xid = int(own_xid or 0)
        list_prop = self._prop(self.root, "_NET_CLIENT_LIST_STACKING", 8192)[1]
        if not list_prop:
            list_prop = self._prop(self.root, "_NET_CLIENT_LIST", 8192)[1]
        if not list_prop:
            return []
        active_prop = self._prop(self.root, "_NET_ACTIVE_WINDOW", 1)[1]
        active_wid = int(active_prop[0]) if active_prop else 0
        hidden_atom = self._atom("_NET_WM_STATE_HIDDEN")
        skip_types = {
            self._atom("_NET_WM_WINDOW_TYPE_DESKTOP"),
            self._atom("_NET_WM_WINDOW_TYPE_NOTIFICATION"),
            self._atom("_NET_WM_WINDOW_TYPE_POPUP_MENU"),
            self._atom("_NET_WM_WINDOW_TYPE_DROPDOWN_MENU"),
            self._atom("_NET_WM_WINDOW_TYPE_TOOLTIP"),
        }
        out = []
        for wid in list_prop:
            wid = int(wid)
            if not wid or wid == own_xid:
                continue
            state = self._prop(wid, "_NET_WM_STATE", 64)[1]
            if hidden_atom in state:
                continue
            types = self._prop(wid, "_NET_WM_WINDOW_TYPE", 32)[1]
            if any(atom in skip_types for atom in types):
                continue
            pid_prop = self._prop(wid, "_NET_WM_PID", 1)[1]
            pid = int(pid_prop[0]) if pid_prop else 0
            if pid and pid in exclude:
                continue
            geometry = self._geometry(wid)
            if not geometry:
                continue
            ext = self._prop(wid, "_NET_FRAME_EXTENTS", 4)[1]
            frame_extents = tuple(int(v) for v in ext[:4]) if len(ext) >= 4 else None
            app = ""
            fmt, raw = self._prop(wid, "WM_CLASS", 64)
            if fmt == 8 and isinstance(raw, (bytes, bytearray)):
                names = [part.decode("utf-8", "replace")
                         for part in raw.split(b"\0") if part]
                if names:
                    app = names[-1]
            if not app:
                fmt, raw = self._prop(wid, "_NET_WM_NAME", 256)
                if fmt == 8 and isinstance(raw, (bytes, bytearray)):
                    app = raw.decode("utf-8", "replace").strip()
            box = window_box(geometry, frame_extents)
            obstacle = make_window_obstacle(
                box, app=app or "window",
                active=(active_wid and wid == active_wid), kind="window")
            if obstacle:
                out.append(obstacle)
        return dedupe_obstacles(out)


# --- optional AT-SPI element reader ----------------------------------------

class DesktopElementReader:
    """Visible accessible controls/text boxes, geometry and role only.

    Uses gi.repository.Atspi in process when its typelib is installed, else the
    existing Perl helper's ``--obstacles`` mode (which walks the bus with gdbus
    without reading names or text). The helper honours the machine's
    accessibility enabled/paused settings.
    """

    def __init__(self, logger=None, script=None):
        self.log = logger or LOG
        self.Atspi = None
        self.CoordType = None
        self.StateType = None
        self.Action = None
        self.script = str(script or "")
        self.perl = shutil.which("perl") or ""
        try:
            import gi
            gi.require_version("Atspi", "2.0")
            from gi.repository import Atspi
            self.Atspi = Atspi
            self.CoordType = getattr(Atspi, "CoordType", None)
            self.StateType = getattr(Atspi, "StateType", None)
            self.Action = getattr(Atspi, "Action", None)
        except Exception as exc:
            self.log.debug("AT-SPI2 element reader unavailable in process: %s", exc)

    @property
    def available(self):
        if self.Atspi is not None:
            return True
        return bool(self.perl and self.script and os.path.isfile(self.script))

    @property
    def poll_seconds(self):
        return ELEMENTS_POLL_SECONDS if self.Atspi is not None else 2.8

    def _read_helper(self):
        if not (self.perl and self.script and os.path.isfile(self.script)):
            return []
        try:
            done = subprocess.run(
                [self.perl, self.script, "--obstacles", "--timeout", "2"],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                timeout=5, text=True)
        except (OSError, subprocess.SubprocessError):
            return []
        if done.returncode != 0:
            return []
        try:
            data = json.loads(done.stdout or "{}")
        except ValueError:
            return []
        out = []
        for item in data.get("obstacles") or []:
            if not isinstance(item, dict):
                continue
            app = str(item.get("app") or "")
            role = str(item.get("role") or "")
            obstacle = make_element_obstacle(item, role, app)
            if obstacle:
                out.append(obstacle)
        return dedupe_obstacles(out)

    def _showing(self, acc):
        try:
            states = acc.get_state_set()
            if states is None:
                return True
            state = getattr(self.StateType, "SHOWING", None) if self.StateType else None
            if state is None:
                return True
            return bool(states.contains(state))
        except Exception:
            return False

    def _extents(self, acc):
        try:
            rect = self.Atspi.Component.get_extents(acc, self.CoordType.SCREEN)
        except Exception:
            try:
                rect = acc.get_extents(self.CoordType.SCREEN)
            except Exception:
                return None
        if rect is None:
            return None
        try:
            if isinstance(rect, (tuple, list)):
                x, y, width, height = rect[:4]
            else:
                x = getattr(rect, "x", None)
                y = getattr(rect, "y", None)
                width = getattr(rect, "width", getattr(rect, "w", None))
                height = getattr(rect, "height", getattr(rect, "h", None))
            return {
                "left": float(x), "top": float(y),
                "right": float(x) + float(width),
                "bottom": float(y) + float(height),
            }
        except (TypeError, ValueError):
            return None

    def _children(self, acc, limit=96):
        out = []
        try:
            count = int(acc.get_child_count())
        except Exception:
            return out
        for index in range(min(count, limit)):
            try:
                child = acc.get_child(index)
            except Exception:
                child = None
            if child is not None:
                out.append(child)
        return out

    def _action_count(self, acc):
        """How many accessible actions this node exposes (0 when none)."""
        try:
            if self.Action is not None and hasattr(self.Action, "get_n_actions"):
                return max(0, int(self.Action.get_n_actions(acc)))
        except Exception:
            pass
        try:
            fn = getattr(acc, "get_n_actions", None)
            if callable(fn):
                return max(0, int(fn()))
        except Exception:
            pass
        return 0

    def read(self, excluded_apps=(), max_nodes=4800, max_depth=22,
             per_window=600):
        if not self.available:
            return []
        if self.Atspi is None:
            return self._read_helper()
        obstacles = []
        used = 0
        try:
            desktop = self.Atspi.get_desktop(0)
        except Exception:
            return []
        if desktop is None:
            return []
        for app in self._children(desktop, 64):
            try:
                app_name = str(app.get_name() or "")
            except Exception:
                app_name = ""
            if app_excluded(app_name, excluded_apps):
                continue
            for window in self._children(app, 32):
                if used >= max_nodes:
                    break
                if not self._showing(window):
                    continue
                branches = self._children(window)
                # Walk each direct child branch breadth-first with a fair share
                # of the window budget: a Chromium/Qt WebEngine document subtree
                # can hold thousands of text nodes, and a plain depth-first walk
                # let it starve the shallow toolbar/tab-strip branch where the
                # back button and tab close controls live.
                window_used = 0
                for index, branch in enumerate(branches):
                    if used >= max_nodes or window_used >= per_window:
                        break
                    remaining = per_window - window_used
                    left = max(1, len(branches) - index)
                    budget = min(remaining, max(1, remaining // left))
                    queue = deque([(branch, 1)])
                    local = 0
                    while queue and local < budget and used < max_nodes:
                        node, depth = queue.popleft()
                        used += 1
                        window_used += 1
                        local += 1
                        try:
                            role = str(node.get_role_name() or "")
                        except Exception:
                            role = ""
                        clickable = False
                        if _clean_role(role) in _ACTION_ROLES:
                            clickable = self._action_count(node) > 0
                        kind = element_kind(role, clickable)
                        if kind and self._showing(node):
                            rect = self._extents(node)
                            obstacle = make_element_obstacle(
                                rect, role, app_name, clickable)
                            if obstacle:
                                obstacles.append(obstacle)
                        if depth < max_depth and local < budget and used < max_nodes:
                            for child in self._children(node):
                                queue.append((child, depth + 1))
        return dedupe_obstacles(obstacles)


# --- the background watcher ------------------------------------------------

class DesktopObstacleWatcher:
    """Poll desktop windows (and accessible elements) on a daemon thread."""

    def __init__(self, logger=None, own_pid=None, own_xid=0,
                 exclude_pids=None, exclude_apps=("jawnos",),
                 interval=OBSTACLE_POLL_SECONDS,
                 elements=None, elements_interval=ELEMENTS_POLL_SECONDS,
                 on_change=None, reader=None, clock=time.time):
        self.log = logger or LOG
        self.own_pid = int(own_pid if own_pid is not None else os.getpid())
        self.own_xid = int(own_xid or 0)
        self.exclude_pids = []
        for pid in exclude_pids or ():
            try:
                value = int(pid)
            except (TypeError, ValueError):
                continue
            if value > 0 and value != self.own_pid:
                self.exclude_pids.append(value)
        self.exclude_apps = tuple(str(app) for app in (exclude_apps or ()))
        self.interval = max(0.1, float(interval or OBSTACLE_POLL_SECONDS))
        self.elements = elements
        if elements is not None and getattr(elements, "poll_seconds", None):
            elements_interval = elements.poll_seconds
        self.elements_interval = max(0.5, float(elements_interval or ELEMENTS_POLL_SECONDS))
        self.on_change = on_change
        self.reader = reader
        self.clock = clock
        self._lock = threading.Lock()
        self._obstacles = []
        self._at = 0.0
        self._elements = []
        self._elements_at = 0.0
        self._signature = None
        self._stop = threading.Event()
        self._thread = None
        self._x11 = None
        self._paused = False

    def snapshot(self):
        """The last obstacle list and the wall-clock time it was read."""
        with self._lock:
            return [dict(item) for item in self._obstacles], self._at

    def _windows_once(self):
        if self.reader is not None:
            try:
                return list(self.reader(self.own_pid, self.own_xid))
            except Exception as exc:
                self.log.debug("obstacle reader failed: %s", exc)
                return []
        try:
            source = usage.resolve_source("auto")
        except Exception:
            source = ""
        if not source:
            source = "x11" if os.environ.get("DISPLAY") else ""
        if source == "sway":
            try:
                return sway_windows(usage.get_tree(), own_pid=self.own_pid,
                                    exclude_pids=self.exclude_pids)
            except Exception as exc:
                self.log.debug("sway obstacle read failed: %s", exc)
                return []
        if source == "compositor":
            try:
                return compositor_windows(own_pid=self.own_pid,
                                          exclude_pids=self.exclude_pids)
            except Exception as exc:
                self.log.debug("compositor obstacle read failed: %s", exc)
                return []
        if source == "x11":
            if self._x11 is None:
                self._x11 = X11WindowReader(self.log)
            if self._x11.available:
                try:
                    return self._x11.read(self.own_pid, self.own_xid,
                                          exclude_pids=self.exclude_pids)
                except Exception as exc:
                    self.log.debug("X11 obstacle read failed: %s", exc)
            return []
        return []

    def _elements_once(self):
        if self.elements is None:
            return []
        try:
            try:
                return list(self.elements.read(excluded_apps=self.exclude_apps))
            except TypeError:
                return list(self.elements.read())
        except Exception as exc:
            self.log.debug("accessibility obstacle read failed: %s", exc)
            return []

    def _read_once(self):
        windows = self._windows_once()
        now = self.clock()
        if self.elements is not None and now - self._elements_at >= self.elements_interval:
            self._elements = self._elements_once()
            self._elements_at = now
        combined = dedupe_obstacles(list(windows) + list(self._elements))
        signature = placement.obstacle_signature(combined)
        with self._lock:
            self._obstacles = combined
            self._at = now
        if signature != self._signature:
            self._signature = signature
            if callable(self.on_change):
                try:
                    self.on_change()
                except Exception:
                    pass
        return combined

    def _run(self):
        try:
            while not self._stop.is_set():
                with self._lock:
                    paused = self._paused
                if paused:
                    self._stop.wait(self.interval)
                    continue
                started = self.clock()
                try:
                    self._read_once()
                except Exception as exc:
                    self.log.debug("desktop obstacle pass failed: %s", exc)
                elapsed = max(0.0, self.clock() - started)
                self._stop.wait(max(0.05, self.interval - elapsed))
        finally:
            if self._x11 is not None:
                self._x11.close()
                self._x11 = None

    def set_paused(self, paused):
        """Stop polling while the overlay is hidden (fullscreen/adaptive page)."""
        with self._lock:
            self._paused = bool(paused)

    def start(self):
        if self._thread is not None and self._thread.is_alive():
            return True
        self._stop.clear()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        return True

    def stop(self, wait=1.0):
        self._stop.set()
        thread = self._thread
        if thread is not None and thread.is_alive():
            thread.join(timeout=wait)
        self._thread = None

    def poll_now(self):
        """One synchronous pass, for tests and the first paint."""
        return self._read_once()
