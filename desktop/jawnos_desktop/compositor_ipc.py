"""Client for the JawnOS compositor's window-control socket.

The compositor serves one newline request per connection and answers one JSON
line (see ``desktop/compositor/ipc.c``). This module gives the page's taskbar,
the session bar and the Guide one shared client when the compositor session is
running; the Sway paths stay in ``native_windows.py`` for the interim session.

    socket_path()          -- $JAWNOS_COMPOSITOR_SOCKET, else XDG_RUNTIME_DIR
    available()            -- the socket exists
    request(command)       -- one command -> parsed JSON dict
    windows(active_only)   -- rows shaped like native_windows.windows()
    action(con_id, name)   -- focus, close, fullscreen or floating
    switch_desk(desk_id)   -- numeric JawnOS desk id -> compositor desk
"""

import json
import os
import re
import socket
import stat

BACKEND = "jawnos-compositor"

# A per-window content surface advertises this xdg app_id prefix followed by
# the page window id; the compositor binds it to that page-window row.
PAGE_SURFACE_PREFIX = "jawnos-window:"

ACTIONS = {
    "focus": "focus",
    "close": "close",
    "fullscreen": "fullscreen",
    "floating": "floating",
}

OUTPUT_TRANSFORMS = (
    "normal",
    "90",
    "180",
    "270",
    "flipped",
    "flipped-90",
    "flipped-180",
    "flipped-270",
)


def socket_path():
    explicit = (os.environ.get("JAWNOS_COMPOSITOR_SOCKET") or "").strip()
    if explicit:
        return explicit
    runtime = (os.environ.get("XDG_RUNTIME_DIR") or "").strip()
    if runtime:
        return os.path.join(runtime, "jawnos-compositor.sock")
    return "/tmp/jawnos-compositor-%d.sock" % os.getuid()


def available(path=None):
    try:
        return stat.S_ISSOCK(os.stat(path or socket_path()).st_mode)
    except OSError:
        return False


def _failure(message):
    return {"ok": False, "error": message or "unavailable"}


def request(command, timeout=2.0, path=None):
    """Send one command line and return the compositor's JSON response.

    Never raises for an unavailable socket or a malformed answer: the caller
    gets ``{ok: false, error: ...}``.
    """
    target = path or socket_path()
    line = str(command if command is not None else "").strip()
    if not line:
        return _failure("empty command")
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(target)
            sock.sendall((line + "\n").encode("utf-8"))
            chunks = []
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                chunks.append(data)
                if b"\n" in data:
                    break
    except OSError as exc:
        return _failure("unavailable" if exc.errno in (2, 111) else str(exc))
    raw = b"".join(chunks).split(b"\n", 1)[0].decode("utf-8", "replace").strip()
    if not raw:
        return _failure("empty response")
    try:
        value = json.loads(raw)
    except ValueError:
        return _failure("bad response")
    if not isinstance(value, dict):
        return _failure("bad response")
    return value


def _int(value, default=0):
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def _bool(value):
    return bool(value)


def _float(value, default=0.0):
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def windows(active_only=True, path=None):
    """Visible windows as rows compatible with native_windows.windows()."""
    res = request("list", path=path)
    if not res.get("ok"):
        return []
    active = _int(res.get("active_desk"), 0)
    out = []
    for row in res.get("windows") or []:
        if not isinstance(row, dict):
            continue
        if str(row.get("kind") or "") == "page":
            continue
        if row.get("id") is None:
            continue
        desk = _int(row.get("desk"), active)
        if active_only and active and desk and desk != active:
            continue
        app = str(row.get("app") or "")
        name = str(row.get("name") or row.get("title") or app or "Window")
        out.append({
            "id": _int(row.get("id"), 0),
            "app": app,
            "name": name,
            "focused": _bool(row.get("focused")),
            "floating": _bool(row.get("floating")),
            "title": str(row.get("title") or name),
            "x": _int(row.get("x"), 0),
            "y": _int(row.get("y"), 0),
            "width": _int(row.get("w"), 0),
            "height": _int(row.get("h"), 0),
            "minimized": _bool(row.get("minimized")),
            "fullscreen": _bool(row.get("fullscreen")),
            "mapped": _bool(row.get("mapped", True)),
            "occluded": _bool(row.get("occluded")),
            "desk": desk,
        })
    return out


def page_rows_from_response(response, active_only=True):
    """Normalize one list response into page-reported window rows."""
    if not isinstance(response, dict) or not response.get("ok"):
        return []
    active = _int(response.get("active_desk"), 0)
    out = []
    for row in response.get("windows") or []:
        if not isinstance(row, dict):
            continue
        if str(row.get("kind") or "") != "page":
            continue
        desk = _int(row.get("desk"), active)
        if active_only and active and desk and desk != active:
            continue
        out.append({
            "id": str(row.get("id") or ""),
            "app": str(row.get("app") or ""),
            "name": str(row.get("name") or row.get("title") or ""),
            "title": str(row.get("title") or ""),
            "x": _int(row.get("x"), 0),
            "y": _int(row.get("y"), 0),
            "width": _int(row.get("w"), 0),
            "height": _int(row.get("h"), 0),
            "desk": desk,
            "stack": _int(row.get("stack"), 0),
            "visible": _bool(row.get("visible")),
            "mapped": _bool(row.get("mapped")),
            "focused": _bool(row.get("focused")),
            "surface": _bool(row.get("surface")),
            "occluded": _bool(row.get("occluded")),
        })
    return out


def page_rows(active_only=True, path=None):
    """The page-reported window rows from the compositor's stack list."""
    return page_rows_from_response(request("list", path=path),
                                   active_only=active_only)


def _page_token(value):
    text = re.sub(r"\s+", "_", str(value or "").strip())
    return text


def _page_title(value):
    return " ".join(str(value or "").split())


def page_surface_app_id(window_id):
    """The xdg app_id a content surface for one page window advertises."""
    ident = _page_token(window_id)
    if not ident:
        return ""
    return PAGE_SURFACE_PREFIX + ident


def page_windows_clear(path=None):
    """Drop every page window row from the compositor's window model."""
    return request("page-windows clear", path=path)


def page_window_set(window_id, app, desk, x, y, width, height, stack,
                    visible, title="", path=None):
    """Add or replace one page window row over the compositor IPC."""
    ident = _page_token(window_id)
    app_name = _page_token(app)
    if not ident or not app_name:
        return {"ok": False, "error": "bad window"}
    try:
        values = (int(desk), int(x), int(y), int(width), int(height),
                  int(stack))
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad geometry"}
    desk_n, x_n, y_n, w_n, h_n, stack_n = values
    if desk_n < 0 or w_n < 0 or h_n < 0 or stack_n < 0:
        return {"ok": False, "error": "bad geometry"}
    command = ("page-window %s %s %d %d %d %d %d %d %d" % (
        ident, app_name, desk_n, x_n, y_n, w_n, h_n, stack_n,
        1 if visible else 0))
    clean_title = _page_title(title)
    if clean_title:
        command += " " + clean_title
    return request(command, path=path)


def page_window_fullscreen(window_id, fullscreen, path=None):
    """Set the reported fullscreen state of one page-window row."""
    ident = _page_token(window_id)
    if not ident:
        return {"ok": False, "error": "bad window"}
    state = bool(fullscreen)
    res = request("page-window-fullscreen %s %d" % (
        ident, 1 if state else 0), path=path)
    if not res.get("ok"):
        return {"ok": False,
                "error": res.get("error") or "could not set page fullscreen"}
    return {"ok": True, "page_window": ident, "fullscreen": state}


def page_action(window_id, action, path=None):
    """Queue one close/minimize/fullscreen action for a page window."""
    ident = _page_token(window_id)
    verb = str(action or "").strip().lower()
    if not ident:
        return {"ok": False, "error": "bad window"}
    if verb not in ("close", "minimize", "fullscreen"):
        return {"ok": False, "error": "bad action"}
    res = request("page-action %s %s" % (ident, verb), path=path)
    if not res.get("ok"):
        return {"ok": False,
                "error": res.get("error") or "could not queue the page action"}
    return {"ok": True, "id": ident, "action": verb}


def page_actions(path=None):
    """Drain the page-window control actions the compositor queued."""
    res = request("page-actions", path=path)
    if not res.get("ok"):
        return []
    out = []
    for row in res.get("actions") or []:
        if not isinstance(row, dict):
            continue
        ident = _page_token(row.get("id") or "")
        action = str(row.get("action") or "").strip().lower()
        if ident and action in ("close", "minimize", "fullscreen"):
            out.append({"id": ident, "action": action})
    return out


def page_focus(window_id, path=None):
    """Focus the compositor surface bound to one page window."""
    ident = _page_token(window_id)
    if not ident:
        return {"ok": False, "error": "bad window"}
    res = request("page-focus " + ident, path=path)
    if not res.get("ok"):
        return {"ok": False,
                "error": res.get("error") or "no such page window"}
    return {"ok": True, "page_window": ident}


def page_snapshot(window_id, output_path=None, scale=1, timeout=5.0,
                  ipc_path=None):
    """Capture one bound page-window surface into a PPM file."""
    ident = _page_token(window_id)
    if not ident:
        return {"ok": False, "error": "bad window"}
    target = str(output_path or "").strip()
    if not target or any(ch.isspace() for ch in target):
        return {"ok": False, "error": "bad path"}
    try:
        factor = int(scale)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad scale"}
    if factor < 1 or factor > 4:
        return {"ok": False, "error": "bad scale"}
    command = "page-snapshot %s %s" % (ident, target)
    if factor != 1:
        command += " %d" % factor
    return request(command, timeout=timeout, path=ipc_path)


def action(con_id, name, path=None):
    try:
        cid = int(con_id)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad window"}
    if cid <= 0:
        return {"ok": False, "error": "bad window"}
    command = ACTIONS.get(str(name or "").strip().lower())
    if not command:
        return {"ok": False, "error": "unknown action"}
    res = request("%s %d" % (command, cid), path=path)
    if not res.get("ok"):
        return {"ok": False, "error": res.get("error") or "could not reach the window"}
    return {"ok": True, "id": cid}


def snapshot(con_id, output_path=None, scale=1, timeout=5.0, ipc_path=None):
    """Capture one window's surface tree into a PPM file via the compositor.

    The capture includes subsurfaces/popups, honours buffer scale and
    transform, and returns the layout origin as ``x``/``y`` beside the pixel
    ``width``/``height``. ``scale`` is 1..4 and multiplies the output pixels.
    """
    try:
        cid = int(con_id)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad window"}
    if cid <= 0:
        return {"ok": False, "error": "bad window"}
    target = str(output_path or "").strip()
    if not target or any(ch.isspace() for ch in target):
        return {"ok": False, "error": "bad path"}
    try:
        factor = int(scale)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad scale"}
    if factor < 1 or factor > 4:
        return {"ok": False, "error": "bad scale"}
    command = "snapshot %d %s" % (cid, target)
    if factor != 1:
        command += " %d" % factor
    return request(command, timeout=timeout, path=ipc_path)


def screenshot(output_path=None, output=None, timeout=5.0, ipc_path=None):
    """Capture a whole composited output into a PPM file via the compositor."""
    target = str(output_path or "").strip()
    if not target or any(ch.isspace() for ch in target):
        return {"ok": False, "error": "bad path"}
    name = str(output or "").strip()
    if any(ch.isspace() for ch in name):
        return {"ok": False, "error": "bad output"}
    command = "screenshot %s" % target
    if name:
        command += " " + name
    return request(command, timeout=timeout, path=ipc_path)


def output_rows(response):
    """Normalize an ``outputs`` IPC response into output dicts."""
    if not isinstance(response, dict) or not response.get("ok"):
        return []
    out = []
    for row in response.get("outputs") or []:
        if not isinstance(row, dict):
            continue
        name = str(row.get("name") or "").strip()
        if not name:
            continue
        mode_w = _int(row.get("mode_width"), 0)
        mode_h = _int(row.get("mode_height"), 0)
        modes = []
        for item in row.get("modes") or []:
            text = str(item or "").strip()
            if text and text not in modes:
                modes.append(text)
        out.append({
            "name": name,
            "x": _int(row.get("x"), 0),
            "y": _int(row.get("y"), 0),
            "width": _int(row.get("w"), 0),
            "height": _int(row.get("h"), 0),
            "mode_width": mode_w,
            "mode_height": mode_h,
            "mode": ("%dx%d" % (mode_w, mode_h)
                     if mode_w > 0 and mode_h > 0 else ""),
            "scale": _float(row.get("scale"), 1.0),
            "transform": str(row.get("transform") or "normal").strip()
            or "normal",
            "enabled": _bool(row.get("enabled", True)),
            "modes": modes,
        })
    return out


def output_enable(name, enabled, path=None, timeout=2.0):
    """Enable or disable one output over the compositor IPC."""
    ident = str(name or "").strip()
    if not ident or any(ch.isspace() for ch in ident):
        return {"ok": False, "error": "bad output"}
    state = bool(enabled)
    res = request("output %s %s" % (ident,
                                    "enable" if state else "disable"),
                  timeout=timeout, path=path)
    if not res.get("ok"):
        return {"ok": False,
                "error": res.get("error")
                or "could not change the output state"}
    return {"ok": True, "name": ident,
            "enabled": bool(res.get("enabled", state))}


def outputs(path=None):
    """The compositor's outputs: layout box, current mode and offered modes."""
    return output_rows(request("outputs", path=path))


def output_mode(name, width, height, path=None, timeout=2.0):
    """Set one output's mode (WxH) over the compositor IPC."""
    ident = str(name or "").strip()
    if not ident or any(ch.isspace() for ch in ident):
        return {"ok": False, "error": "bad output"}
    try:
        w = int(width)
        h = int(height)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad mode"}
    if w < 1 or h < 1:
        return {"ok": False, "error": "bad mode"}
    res = request("output %s mode %dx%d" % (ident, w, h), timeout=timeout,
                  path=path)
    if not res.get("ok"):
        return {"ok": False,
                "error": res.get("error") or "could not set the mode"}
    return {"ok": True, "name": ident,
            "mode": str(res.get("mode") or "%dx%d" % (w, h))}


def output_scale(name, scale, path=None, timeout=2.0):
    """Set one output's scale factor (0.5..4) over the compositor IPC."""
    ident = str(name or "").strip()
    if not ident or any(ch.isspace() for ch in ident):
        return {"ok": False, "error": "bad output"}
    try:
        value = float(scale)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad scale"}
    if not (value >= 0.5 and value <= 4.0):
        return {"ok": False, "error": "bad scale"}
    res = request("output %s scale %g" % (ident, value), timeout=timeout,
                  path=path)
    if not res.get("ok"):
        return {"ok": False,
                "error": res.get("error") or "could not set the scale"}
    return {"ok": True, "name": ident,
            "scale": _float(res.get("scale"), value)}


def output_transform(name, transform, path=None, timeout=2.0):
    """Rotate or flip one output over the compositor IPC."""
    ident = str(name or "").strip()
    if not ident or any(ch.isspace() for ch in ident):
        return {"ok": False, "error": "bad output"}
    value = str(transform or "").strip().lower()
    if value not in OUTPUT_TRANSFORMS:
        return {"ok": False, "error": "bad transform"}
    res = request("output %s transform %s" % (ident, value),
                  timeout=timeout, path=path)
    if not res.get("ok"):
        return {"ok": False,
                "error": res.get("error") or "could not set the transform"}
    return {"ok": True, "name": ident,
            "transform": str(res.get("transform") or value)}


def dpms(on, path=None, timeout=2.0):
    """Turn the compositor's outputs on (True) or off (False)."""
    if not isinstance(on, bool):
        on = bool(on)
    return request("dpms %s" % ("on" if on else "off"), timeout=timeout,
                   path=path)


def background_colour(colour, path=None, timeout=2.0):
    """Set the compositor background to a solid #RRGGBB colour."""
    text = str(colour or "").strip()
    if not text or any(ch.isspace() for ch in text):
        return {"ok": False, "error": "bad colour"}
    return request("background plain %s" % text, timeout=timeout, path=path)


def background_image(image_path, colour=None, path=None, timeout=5.0):
    """Set the compositor background picture to a PPM file."""
    target = str(image_path or "").strip()
    if not target or any(ch.isspace() for ch in target):
        return {"ok": False, "error": "bad path"}
    command = "background image %s" % target
    if colour is not None and str(colour).strip():
        paint = str(colour).strip()
        if any(ch.isspace() for ch in paint):
            return {"ok": False, "error": "bad colour"}
        command += " " + paint
    return request(command, timeout=timeout, path=path)


def switch_desk(desk_id, path=None):
    try:
        desk = int(str(desk_id).strip())
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad desk"}
    if desk <= 0:
        return {"ok": False, "error": "bad desk"}
    res = request("desk %d" % desk, path=path)
    if not res.get("ok"):
        return {"ok": False, "error": res.get("error") or "could not switch desk"}
    return {"ok": True, "desk": desk}


def cycle(direction=1, path=None):
    try:
        value = int(direction)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad direction"}
    direction = 1 if value >= 0 else -1
    return request("cycle %d" % direction, path=path)


def status(path=None):
    return request("status", path=path)


def supports_page_surfaces(path=None):
    """True when the compositor binds per-window content surfaces."""
    res = request("status", path=path)
    return bool(res.get("ok") and res.get("page_surfaces"))
