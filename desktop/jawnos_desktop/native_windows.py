"""Native Sway windows as JawnOS windows.

Sway owns the native top-level windows on the JawnOS desktop. The session bar
(``jawnos-shell``), the desktop bridge and the GTK shell all need the same
answer to "which windows are open, and which one has focus", and the bridge
needs to focus, float, fullscreen or close one so the page's own taskbar and
dock can treat a native app the same as a JawnOS window.

    sway_windows(tree, skip_apps=...)  -- pure selection from a get_tree answer
    windows(runner=None)               -- the current rows, via swaymsg
    action(con_id, name, runner=None)  -- one whitelisted window action

The selection helper lives here (not in ``shell.py``) so importing the bridge
on a GTK or headless desktop never pulls in PySide6.
"""

from . import usage

# The bar itself and the floating Jawn widget are not taskbar windows.
# Everything else visible on the current workspace gets a tile.
TASKBAR_SKIP_APPS = ("jawnos-session", "jawnos-voice-widget")

# The JawnOS page is the desktop's own surface, not a window in its taskbar.
PAGE_APPS = ("jawnos", "jawnos-desktop")

# The action names the page may ask for, and the sway criteria command each
# one runs. Never a raw command from the page.
ACTIONS = {
    "focus": "focus",
    "close": "kill",
    "fullscreen": "fullscreen toggle",
    "floating": "floating toggle",
}


def sway_windows(tree, skip_apps=TASKBAR_SKIP_APPS):
    """Visible Sway windows as taskbar rows, in tree order.

    Each row: ``id`` (con_id), ``app`` (Wayland app_id or X11 class), ``name``,
    ``focused`` and ``floating``. Scratchpad and hidden windows are left out.
    """
    if not isinstance(tree, dict):
        return []
    skip = set(skip_apps or ())
    out = []

    def walk(node):
        if not isinstance(node, dict):
            return
        if node.get("type") in ("con", "floating_con"):
            app_id = str(node.get("app_id") or "")
            props = node.get("window_properties") or {}
            klass = str(props.get("class") or props.get("instance") or "")
            key = app_id or klass
            if key and key not in skip \
                    and node.get("scratchpad_state") in (None, "", "none") \
                    and node.get("visible") is not False \
                    and node.get("id"):
                out.append({
                    "id": node.get("id"),
                    "app": key,
                    "name": str(node.get("name") or key),
                    "focused": bool(node.get("focused")),
                    "floating": bool(node.get("type") == "floating_con"
                                     or node.get("floating") in ("auto_on", "user_on")),
                })
        for k in ("nodes", "floating_nodes"):
            for child in node.get(k) or []:
                walk(child)

    walk(tree)
    return out


def windows(runner=None, skip_apps=TASKBAR_SKIP_APPS + PAGE_APPS):
    """The visible native windows for the page, the page surface left out."""
    if runner is not None:
        tree = runner(["-t", "get_tree"])
    else:
        if not usage.swaymsg_available():
            return []
        tree = usage.swaymsg(["-t", "get_tree"])
    return sway_windows(tree, skip_apps=skip_apps)


def _run(args, runner=None):
    if runner is not None:
        reply = runner(list(args))
    else:
        if not usage.swaymsg_available():
            return False
        reply = usage.swaymsg(list(args))
    if isinstance(reply, list):
        return any(isinstance(row, dict) and row.get("success")
                   for row in reply)
    return bool(reply)


def action(con_id, name, runner=None):
    """Focus, float, fullscreen or close one native window by con_id."""
    try:
        cid = int(con_id)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad window"}
    if cid <= 0:
        return {"ok": False, "error": "bad window"}
    command = ACTIONS.get(str(name or "").strip().lower())
    if not command:
        return {"ok": False, "error": "unknown action"}
    ok = _run(["-t", "command", "[con_id=%d] %s" % (cid, command)],
              runner=runner)
    if not ok:
        return {"ok": False, "error": "could not reach the window"}
    return {"ok": True}
