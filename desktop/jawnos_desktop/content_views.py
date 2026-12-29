#!/usr/bin/env python3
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

import json
import os
from urllib.parse import urlencode, urlsplit, urlunsplit

from . import compositor_ipc

PAGE_SURFACE_PREFIX = compositor_ipc.PAGE_SURFACE_PREFIX

# Per-window content-view engine selection. The legacy Qt WebEngine solo view
# is the default; an explicit setting (or JAWNOS_CONTENT_VIEW_ENGINE) selects
# the own jawn-web engine for the compositor session.
ENGINE_ENV = "JAWNOS_CONTENT_VIEW_ENGINE"
ENGINE_SETTING = "content_view_engine"
ENGINE_QT = "qt"
ENGINE_JAWN_WEB = "jawn-web"
ENGINES = (ENGINE_QT, ENGINE_JAWN_WEB)
_ENGINE_ALIASES = {
    "": ENGINE_QT,
    "qt": ENGINE_QT,
    "qtwebengine": ENGINE_QT,
    "webengine": ENGINE_QT,
    "jawn-web": ENGINE_JAWN_WEB,
    "jawn_web": ENGINE_JAWN_WEB,
    "jawnweb": ENGINE_JAWN_WEB,
    "jawnternet": ENGINE_JAWN_WEB,
}


def normalize_engine(value):
    return _ENGINE_ALIASES.get(str(value or "").strip().lower(), ENGINE_QT)


def view_engine(settings=None, env=None):
    """The per-window view engine: jawn-web when explicitly selected, else qt.

    JAWNOS_CONTENT_VIEW_ENGINE overrides the saved ``content_view_engine``
    setting; an absent or unknown value keeps the legacy Qt view.
    """
    env = os.environ if env is None else env
    explicit = str((env or {}).get(ENGINE_ENV) or "").strip()
    if explicit:
        return normalize_engine(explicit)
    saved = None
    if isinstance(settings, dict):
        saved = settings.get(ENGINE_SETTING)
    return normalize_engine(saved)


def jawn_web_enabled(settings=None, env=None):
    return view_engine(settings, env) == ENGINE_JAWN_WEB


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


def solo_query(row):
    """The solo-view query string for one row, or '' if invalid."""
    stamp = row_stamp(row)
    app = _app(row)
    if not stamp or not app:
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
    return urlencode(query)


def solo_url(manager_base, row):
    """The Manager solo-view URL for one page-window row, or '' if invalid."""
    base = str(manager_base or "").strip()
    if not base:
        return ""
    query = solo_query(row)
    if not query:
        return ""
    parts = urlsplit(base)
    if parts.scheme not in ("http", "https") or not parts.netloc:
        return ""
    path = parts.path or "/manager"
    return urlunsplit((parts.scheme, parts.netloc, path, query, ""))


def row_size(row, minimum=(240, 160), default=(480, 320)):
    """The solo view size for one row (width, height), with sane floors."""
    try:
        width = int((row or {}).get("w", (row or {}).get("width", 0)) or 0)
        height = int((row or {}).get("h", (row or {}).get("height", 0)) or 0)
    except (TypeError, ValueError, AttributeError):
        width = height = 0
    min_w, min_h = minimum
    def_w, def_h = default
    return max(min_w, width or def_w), max(min_h, height or def_h)


def jawn_web_host_argv(host, runtime, page_url, row, *, title="",
                       width=0, height=0):
    """The jawn-web host argv for one content-view row."""
    ident = _ident(row)
    if not host or not ident:
        return []
    size_w, size_h = row_size(row)
    if int(width or 0) > 0:
        size_w = int(width)
    if int(height or 0) > 0:
        size_h = int(height)
    return [
        str(host), "host",
        "--url", str(page_url or ""),
        "--runtime", str(runtime or "auto"),
        "--first-party",
        "--route-bridge",
        "--title", str(title or surface_title(row) or ident),
        "--width", str(size_w),
        "--height", str(size_h),
        "--content-view",
        # The compositor binds page surfaces by the jawnos-window: app_id
        # prefix (wm.c); a bare ident only matched via the title fallback
        # (job 00000400). The Rust host strips/re-adds it idempotently.
        "--app-id", PAGE_SURFACE_PREFIX + ident,
    ]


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


SELF_REPORT_JS = """
(function () {
    window.JawnDesktop = window.JawnDesktop || {};
    window.JawnDesktop.hostWindows = true;
    window.JawnDesktop.hostSoloView = true;
})();
"""


def self_report_js():
    """The solo-view marker that lets a content view report its own row."""
    return SELF_REPORT_JS


def normalize_rows(rows):
    """Drop non-rows and duplicate ids from one page-window snapshot."""
    out = []
    seen = set()
    for row in rows or []:
        if not isinstance(row, dict):
            continue
        ident = _ident(row)
        if not ident or ident in seen:
            continue
        seen.add(ident)
        out.append(row)
    return out


def merge_rows(*reports):
    """Merge page-window snapshots (or per-view reports) by row id.

    Rows keep their first-seen order; a later report for the same id replaces
    the earlier row (a self-reporting solo view is the freshest word).
    """
    out = []
    index = {}
    for report in reports:
        if isinstance(report, dict):
            report = report.get("windows") or []
        for row in normalize_rows(report):
            ident = _ident(row)
            if ident in index:
                out[index[ident]] = row
                continue
            index[ident] = len(out)
            out.append(row)
    return out


def rows_covered(rows, reported):
    """True when every wanted row id has a self-reporting solo view.

    A hidden row with no solo query (the coordinator's own hidden assistant
    panel) has no solo view to cover it and is not wanted; a visible row that
    cannot get a solo view stays wanted so the coordinator page is kept.
    """
    wanted = []
    for row in normalize_rows(rows):
        if not solo_query(row) and not should_show(row):
            continue
        wanted.append(_ident(row))
    if not wanted:
        return False
    have = set()
    if isinstance(reported, dict):
        lists = list(reported.values())
    else:
        lists = list(reported or [])
    for report in lists:
        if isinstance(report, dict):
            report = report.get("windows") or []
        for row in normalize_rows(report):
            have.add(_ident(row))
    if not have:
        return False
    return all(ident in have for ident in wanted)


def view_ident_for(views, view_obj):
    """The content-view row id whose open view is view_obj, or ''."""
    if view_obj is None:
        return ""
    for ident, entry in (views or {}).items():
        if isinstance(entry, dict) and entry.get("view") is view_obj:
            return str(ident)
    return ""


def saved_window_rows(raw):
    """Turn the Manager tab's saved window_storage JSON into page-window rows."""
    data = raw
    if isinstance(raw, str):
        try:
            data = json.loads(raw or "{}")
        except ValueError:
            data = {}
    if not isinstance(data, dict):
        return []
    rows = []
    seen = set()
    for value in data.values():
        if not isinstance(value, dict) or value.get("type") != "window":
            continue
        app = str(value.get("app") or "").strip()
        stamp = str(value.get("timestamp") or "").strip()
        if not app or not stamp.isdigit():
            continue
        ident = "window_" + stamp
        if ident in seen:
            continue
        seen.add(ident)

        def _int(field, default=0):
            try:
                return int(float(value.get(field) or 0))
            except (TypeError, ValueError):
                return default

        rows.append({
            "id": ident,
            "app": app,
            "title": str(value.get("title") or app),
            "stamp": stamp,
            "desk": 1,
            "x": _int("left"),
            "y": _int("top"),
            "w": _int("width"),
            "h": _int("height"),
            "z": _int("zindex", 1),
            "visible": str(value.get("ws_visible") or "yes") != "no",
            "occluded": False,
            "fullscreen": 1 if value.get("full") else 0,
            "terminal_id": str(value.get("terminal_id") or ""),
            "window_id": str(value.get("window_id") or ""),
            "workspace": str(value.get("workspace") or ""),
        })
    return rows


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
