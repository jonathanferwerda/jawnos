"""Per-window content views for the JawnOS compositor session.

The Manager page (the coordinator) keeps the desktop model, the taskbar and the
app sockets. On the compositor session the Qt shell also keeps one top-level
Manager view per reported page window, loading it in solo mode and advertising
the page-surface binding on its xdg title. This module is the pure decision
half: which views to open or close from one page-window snapshot, the solo URL
for a row, the compositor binding title and whether a row should be shown.

    window_stamp(window_id)        -- the timestamp inside window_<ts>
    row_stamp(row)                 -- the row's stamp, from its id or stamp field
    solo_url(base, row)            -- the Manager solo-view URL for one row
    surface_title(row)             -- "jawnos-window:<id> <title>"
    should_show(row)               -- reported visible and not occluded
    plan(rows, existing_ids)       -- open/update/close rows for a snapshot
"""

from urllib.parse import urlencode, urlsplit, urlunsplit

from . import compositor_ipc

PAGE_SURFACE_PREFIX = compositor_ipc.PAGE_SURFACE_PREFIX


def _ident(row):
    return str((row or {}).get("id") or "").strip()


def _app(row):
    return str((row or {}).get("app") or "").strip()


def window_stamp(window_id):
    """The timestamp in ``window_<timestamp>``; empty for any other id."""
    text = str(window_id or "").strip()
    if not text.startswith("window_"):
        return ""
    stamp = text[len("window_"):]
    return stamp if stamp.isdigit() else ""


def row_stamp(row):
    """The timestamp for a row: its window_<ts> id, else a reported stamp."""
    if not isinstance(row, dict):
        return ""
    stamp = window_stamp(_ident(row))
    if stamp:
        return stamp
    for key in ("stamp", "timestamp"):
        text = str(row.get(key) or "").strip()
        if text.isdigit() and int(text) > 0:
            return text
    return ""


def solo_url(manager_base, row):
    """The Manager solo-view URL for one page-window row, or '' if invalid."""
    base = str(manager_base or "").strip()
    if not base:
        return ""
    stamp = row_stamp(row)
    app = _app(row)
    if not stamp or not app:
        return ""
    parts = urlsplit(base)
    if parts.scheme not in ("http", "https") or not parts.netloc:
        return ""
    query = {
        "solo": "1",
        "app": app,
        "timestamp": stamp,
        "browser_tab_id": "solo_" + stamp,
    }
    for key in ("terminal_id", "window_id", "workspace"):
        value = str((row or {}).get(key) or "").strip()
        if value:
            query[key] = value
    path = parts.path or "/manager"
    return urlunsplit((parts.scheme, parts.netloc, path,
                       urlencode(query), ""))


def surface_title(row):
    """The xdg title that binds a legacy content view to its page-window row."""
    ident = _ident(row)
    if not ident:
        return ""
    title = " ".join(str((row or {}).get("title")
                        or (row or {}).get("name")
                        or (row or {}).get("app") or "").split())
    line = PAGE_SURFACE_PREFIX + ident
    return (line + " " + title) if title else line


def should_show(row):
    """True when the compositor says the row is visible and not occluded."""
    if not isinstance(row, dict):
        return False
    return bool(row.get("visible", True)) and not bool(row.get("occluded", False))


def plan(rows, existing_ids):
    """Split one snapshot into views to open, update and close."""
    existing_list = [str(i) for i in (existing_ids or [])]
    existing = set(existing_list)
    wanted = {}
    ordered = []
    for row in rows or []:
        if not isinstance(row, dict):
            continue
        ident = _ident(row)
        if not ident or not _app(row) or not row_stamp(row):
            continue
        if ident in wanted:
            continue
        wanted[ident] = row
        ordered.append(ident)
    opened = [wanted[i] for i in ordered if i not in existing]
    updated = [wanted[i] for i in ordered if i in existing]
    closed = []
    for ident in existing_list:
        if ident not in wanted and ident not in closed:
            closed.append(ident)
    return {"open": opened, "update": updated, "close": closed}
