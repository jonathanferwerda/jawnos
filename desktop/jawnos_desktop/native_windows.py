"""Native Sway windows as JawnOS windows.

Sway owns the native top-level windows on the JawnOS desktop. The session bar
(``jawnos-shell``), the desktop bridge and the GTK shell all need the same
answer to "which windows are open, and which one has focus", and the bridge
needs to focus, float, fullscreen or close one so the page's own taskbar and
dock can treat a native app the same as a JawnOS window.

    sway_windows(tree, skip_apps=...)  -- pure selection from a get_tree answer
    windows(runner=None)               -- the current rows, via swaymsg
    action(con_id, name, runner=None)  -- one whitelisted window action
    switch_desk(desk_id, runner=None)  -- make one JawnOS desk the Sway workspace

Sway workspaces are an implementation detail for native windows: each JawnOS
desk owns one (`jawnos-<desk id>`), the JawnOS page moves to it, and native
windows stay on the desk workspace they were opened on. JawnOS's in-page desks
are the user-visible workspaces.

The selection helper lives here (not in ``shell.py``) so importing the bridge
on a GTK or headless desktop never pulls in PySide6.
"""

import re

from . import compositor_ipc, usage

# The bar itself and the floating Jawn widget are not taskbar windows.
# Everything else visible on the current workspace gets a tile.
TASKBAR_SKIP_APPS = ("jawnos-session", "jawnos-voice-widget")

# The JawnOS page is the desktop's own surface, not a window in its taskbar.
PAGE_APPS = ("jawnos", "jawnos-desktop")

# Each JawnOS desk owns one Sway workspace; the name is internal and is never
# shown as a Sway desktop (the page's desk switcher is the workspace UI).
DESK_PREFIX = "jawnos-"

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


def page_window_rows(windows):
    """Shape the page's .wind snapshot into compositor page-window rows."""
    out = []
    for row in windows or []:
        if not isinstance(row, dict):
            continue
        ident = str(row.get("id") or "").strip()
        app = str(row.get("app") or "").strip()
        if not ident or not app:
            continue
        try:
            desk = int(row.get("desk") or 0)
            x = int(row.get("x") or 0)
            y = int(row.get("y") or 0)
            w = int(row.get("w", row.get("width", 0)) or 0)
            h = int(row.get("h", row.get("height", 0)) or 0)
            stack = int(row.get("stack", row.get("z", 0)) or 0)
        except (TypeError, ValueError):
            continue
        out.append({
            "id": ident,
            "app": app,
            "title": str(row.get("title") or row.get("name") or app),
            "desk": max(0, desk),
            "x": x,
            "y": y,
            "width": max(0, w),
            "height": max(0, h),
            "stack": max(0, stack),
            "visible": bool(row.get("visible", row.get("mapped", True))),
            "fullscreen": bool(row.get("fullscreen", False)),
        })
    return out


def report_page_windows(windows, active_desk=None, path=None):
    """Send one page-window snapshot to the JawnOS compositor."""
    if not compositor_ipc.available(path):
        return {"ok": True, "reported": 0, "skipped": True}
    try:
        desk = int(active_desk or 0)
    except (TypeError, ValueError):
        desk = 0
    if desk > 0:
        switched = compositor_ipc.request("desk %d" % desk, path=path)
        if not switched.get("ok"):
            return {"ok": False,
                    "error": switched.get("error") or "could not switch desk"}
    cleared = compositor_ipc.page_windows_clear(path=path)
    if not cleared.get("ok"):
        return {"ok": False,
                "error": cleared.get("error") or "could not clear page windows"}
    reported = 0
    for row in page_window_rows(windows):
        answer = compositor_ipc.page_window_set(
            row["id"], row["app"], row["desk"], row["x"], row["y"],
            row["width"], row["height"], row["stack"], row["visible"],
            row["title"], path=path)
        if not answer.get("ok"):
            return {"ok": False,
                    "error": answer.get("error") or "could not report page window"}
        state = compositor_ipc.page_window_fullscreen(
            row["id"], row["fullscreen"], path=path)
        if not state.get("ok"):
            return {"ok": False,
                    "error": state.get("error")
                    or "could not report page fullscreen"}
        reported += 1
    return {"ok": True, "reported": reported,
            "actions": compositor_ipc.page_actions(path=path)}


def windows(runner=None, skip_apps=TASKBAR_SKIP_APPS + PAGE_APPS):
    """The visible native windows for the page, the page surface left out."""
    if runner is not None:
        tree = runner(["-t", "get_tree"])
    elif compositor_ipc.available():
        skip = set(skip_apps or ())
        return [row for row in compositor_ipc.windows()
                if row.get("app") not in skip]
    else:
        if not usage.swaymsg_available():
            return []
        tree = usage.swaymsg(["-t", "get_tree"])
    return sway_windows(tree, skip_apps=skip_apps)


def _reply_ok(reply):
    if isinstance(reply, list):
        return any(isinstance(row, dict) and row.get("success")
                   for row in reply)
    return bool(reply)


def _run(args, runner=None):
    if runner is not None:
        reply = runner(list(args))
    else:
        if not usage.swaymsg_available():
            return False
        reply = usage.swaymsg(list(args))
    return _reply_ok(reply)


def action(con_id, name, runner=None):
    """Focus, float, fullscreen, minimize, restore or close one window."""
    try:
        cid = int(con_id)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad window"}
    if cid <= 0:
        return {"ok": False, "error": "bad window"}
    action = str(name or "").strip().lower()
    if runner is None and compositor_ipc.available() and action in (
            "minimize", "restore"):
        minimized = action == "minimize"
        command = "minimize %d" % cid
        if not minimized:
            command += " 0"
        res = compositor_ipc.request(command)
        if not res.get("ok"):
            return {"ok": False,
                    "error": res.get("error") or "could not reach the window"}
        if not minimized:
            compositor_ipc.request("focus %d" % cid)
        return {"ok": True, "id": cid, "minimized": minimized}
    command = ACTIONS.get(action)
    if not command:
        return {"ok": False, "error": "unknown action"}
    if runner is None and compositor_ipc.available():
        return compositor_ipc.action(cid, name)
    ok = _run(["-t", "command", "[con_id=%d] %s" % (cid, command)],
              runner=runner)
    if not ok:
        return {"ok": False, "error": "could not reach the window"}
    return {"ok": True}


def desk_workspace_name(desk_id):
    """The internal Sway workspace name for one JawnOS desk."""
    raw = str(desk_id if desk_id is not None else "").strip()
    clean = re.sub(r"[^A-Za-z0-9_.-]+", "-", raw).strip("-")
    if not clean:
        clean = "main"
    return DESK_PREFIX + clean[:60]


def desk_switch_commands(current, target, target_exists=False):
    """Sway commands to make one JawnOS desk the visible workspace.

    On the first sync the focused workspace is not a JawnOS desk workspace yet
    (Sway starts on "1"): rename it so the page and its visible native windows
    carry over together. On a later desk switch move the JawnOS page to the
    target desk workspace and focus it; the native windows stay on the desk
    workspace they were opened on.
    """
    current = str(current or "")
    target = str(target or "")
    if not target or current == target:
        return []
    if not target_exists and current and not current.startswith(DESK_PREFIX):
        old = current.replace('"', '')
        return ['rename workspace "%s" to "%s"' % (old, target)]
    return [
        '[app_id="^(jawnos|jawnos-desktop)$"] move container to workspace "%s"'
        % target,
        'workspace "%s"' % target,
    ]


def switch_desk(desk_id, runner=None):
    """Make one JawnOS desk visible: switch its Sway workspace, keep the page."""
    if runner is None and compositor_ipc.available():
        return compositor_ipc.switch_desk(desk_id)
    name = desk_workspace_name(desk_id)
    if not name:
        return {"ok": False, "error": "bad desk"}
    if runner is not None:
        workspaces = runner(["-t", "get_workspaces"])
    else:
        if not usage.swaymsg_available():
            return {"ok": False, "error": "unavailable"}
        workspaces = usage.swaymsg(["-t", "get_workspaces"])
    if not isinstance(workspaces, list):
        return {"ok": False, "error": "could not read the workspaces"}
    current = ""
    exists = False
    for ws in workspaces:
        if not isinstance(ws, dict):
            continue
        label = str(ws.get("name") or "")
        if label == name:
            exists = True
        if ws.get("focused"):
            current = label
    commands = desk_switch_commands(current, name, exists)
    for command in commands:
        if runner is not None:
            ok = _reply_ok(runner(["-t", "command", command]))
        else:
            ok = _run(["-t", "command", command])
        if not ok:
            return {"ok": False, "error": "could not switch the workspace",
                    "workspace": name}
    return {"ok": True, "workspace": name, "commands": commands,
            "switched": bool(commands)}
