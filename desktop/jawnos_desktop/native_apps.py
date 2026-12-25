"""Native XDG desktop applications for the JawnOS start menu.

The Sway desktop's start menu is the JawnOS page, so a native app (Zed, a
terminal, a browser, …) has to be listed and launched through the desktop
shell. This module scans freedesktop ``.desktop`` entries, maps each to a
JawnOS shelf category, resolves its icon through a supplied loader (the Qt
shell uses the icon theme), and launches a catalogue id — never a command line
from the page.

    catalog(icon_loader=None) -> [ {id, name, icon, category, comment}, … ]
    launch(desktop_id, runner=None) -> {ok: True} or {ok: False, error: …}
"""

import configparser
import os
import shlex
import shutil
import subprocess

# The session names a desktop entry may name in OnlyShowIn/NotShowIn. Sway's
# own desktop file declares sway;wlroots; we add JawnOS for a session entry so
# entries restricted to the JawnOS session still show.
SESSIONS = ("sway", "wlroots", "jawnos")
# The desktop's own entry would launch a second JawnOS window from its own
# start menu; the house apps are already there.
SELF_DESKTOP_IDS = ("jawnos", "jawnos-desktop")


def _truthy(value):
    return str(value or "").strip().lower() in ("1", "true", "yes")


def _list(value):
    return [part.strip() for part in str(value or "").split(";") if part.strip()]


def icon_lookup_kind(name, exists=None):
    """The icon lookup order the shells share: an existing absolute path first,
    else a theme icon name."""
    text = str(name or "").strip()
    if not text:
        return ("", "")
    check = exists if exists is not None else os.path.exists
    if os.path.isabs(text) and check(text):
        return ("file", text)
    return ("theme", text)


def bundled_overrides_dir():
    """The desktop-entry overrides shipped with the checkout/install.

    Kept between the user's applications dir and the system ones, so a user
    entry still wins and a system entry for the same desktop id is replaced.
    """
    return os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                        "applications")


def applications_dirs():
    """The XDG applications directories, highest precedence first."""
    home = os.path.expanduser("~")
    data_home = os.environ.get("XDG_DATA_HOME") or os.path.join(home, ".local", "share")
    data_dirs = os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share"
    out = [os.path.join(data_home, "applications"), bundled_overrides_dir()]
    for entry in data_dirs.split(":"):
        entry = entry.strip()
        if entry:
            out.append(os.path.join(entry, "applications"))
    for extra in (
            os.path.join(home, ".local", "share", "flatpak", "exports", "share", "applications"),
            "/var/lib/flatpak/exports/share/applications",
            os.path.join(home, ".local", "share", "snap", "desktop", "applications")):
        if os.path.isdir(extra) and extra not in out:
            out.append(extra)
    return out


def shelf_category(categories):
    """Map freedesktop Categories to one of the JawnOS start-menu shelves."""
    cats = {str(c).strip().lower() for c in (categories or []) if str(c).strip()}
    if cats & {"game", "games"}:
        return "games"
    if cats & {"graphics", "audio", "audiovideo", "audio video", "video",
               "player", "photography", "imageprocessing", "viewer", "recorder"}:
        return "media"
    if cats & {"office", "finance", "spreadsheet", "wordprocessor",
               "presentation", "database", "calendar", "contactmanagement"}:
        return "business"
    if cats & {"development", "network", "system", "settings", "utility",
               "terminalemulator", "monitor", "filesystem", "security",
               "packagemanager", "package manager"}:
        return "system"
    return "accessories"


def parse_desktop(path, desktop_id, sessions=SESSIONS):
    """One ``.desktop`` file as a catalogue record, or None when not shown."""
    try:
        parser = configparser.ConfigParser(interpolation=None, strict=False)
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            parser.read_file(handle)
        if not parser.has_section("Desktop Entry"):
            return None
        entry = {str(key).lower(): value
                 for key, value in parser.items("Desktop Entry")}
    except Exception:
        return None
    if (entry.get("type") or "Application").strip() != "Application":
        return None
    if _truthy(entry.get("hidden")) or _truthy(entry.get("nodisplay")):
        return None
    name = (entry.get("name") or "").strip()
    exec_line = (entry.get("exec") or "").strip()
    if not name or not exec_line:
        return None
    wanted = {str(s).strip().lower() for s in sessions}
    only = [s.lower() for s in _list(entry.get("onlyshowin"))]
    notin = [s.lower() for s in _list(entry.get("notshowin"))]
    if only and not any(s in wanted for s in only):
        return None
    if any(s in wanted for s in notin):
        return None
    tryexec = (entry.get("tryexec") or "").strip()
    if tryexec and not shutil.which(tryexec):
        return None
    categories = _list(entry.get("categories"))
    return {
        "id": desktop_id,
        "name": name,
        "exec": exec_line,
        "icon": (entry.get("icon") or "").strip(),
        "comment": (entry.get("comment") or "").strip(),
        "categories": categories,
        "category": shelf_category(categories),
        "terminal": _truthy(entry.get("terminal")),
        "wm_class": (entry.get("startupwmclass") or "").strip(),
        "path": path,
    }


def scan(app_dirs=None, sessions=SESSIONS):
    """Every shown native app, deduped by desktop id, sorted by name."""
    bases = list(app_dirs) if app_dirs is not None else applications_dirs()
    found = {}
    seen = set()
    for base in bases:
        if not base or not os.path.isdir(base):
            continue
        for root, dirs, files in os.walk(base):
            dirs[:] = sorted(d for d in dirs if not d.startswith("."))
            for filename in sorted(files):
                if not filename.endswith(".desktop"):
                    continue
                path = os.path.join(root, filename)
                rel = os.path.relpath(path, base)
                desktop_id = rel[:-len(".desktop")].replace(os.sep, "-")
                if (not desktop_id or desktop_id in seen
                        or desktop_id in SELF_DESKTOP_IDS):
                    continue
                seen.add(desktop_id)
                app = parse_desktop(path, desktop_id, sessions=sessions)
                if app:
                    found[desktop_id] = app
    return sorted(found.values(), key=lambda a: (a["name"].lower(), a["id"]))


def catalog(icon_loader=None):
    """The public app rows for the page; no command line leaves the process."""
    rows = []
    for app in scan():
        icon = ""
        if icon_loader is not None and app.get("icon"):
            try:
                icon = icon_loader(app["icon"]) or ""
            except Exception:
                icon = ""
        rows.append({
            "id": app["id"],
            "name": app["name"],
            "icon": icon,
            "category": app["category"],
            "comment": app["comment"],
        })
    return rows


def expand_exec(exec_line, name="", icon="", path=""):
    """An Exec line with its field codes expanded, as an argv list."""
    try:
        tokens = shlex.split(exec_line)
    except (ValueError, TypeError):
        return []
    out = []
    for token in tokens:
        value = []
        i = 0
        while i < len(token):
            ch = token[i]
            if ch == "%" and i + 1 < len(token):
                code = token[i + 1]
                i += 2
                if code == "%":
                    value.append("%")
                elif code in "fFuUdDnNvm":
                    continue
                elif code == "c":
                    value.append(name)
                elif code == "k":
                    value.append(path)
                elif code == "i":
                    continue
                else:
                    value.append("%" + code)
            else:
                value.append(ch)
                i += 1
        text = "".join(value)
        if text:
            out.append(text)
    return out


def build_argv(app, foot=None):
    """The argv for one catalogue record (foot -e for a Terminal=true app)."""
    argv = expand_exec(app.get("exec", ""), app.get("name", ""),
                       app.get("icon", ""), app.get("path", ""))
    if not argv:
        return None
    if app.get("terminal"):
        if foot is None:
            foot = shutil.which("foot")
        if not foot:
            return None
        argv = [foot, "-e"] + argv
    return argv


def launch(desktop_id, runner=None, foot=None, apps=None):
    """Launch one catalogue id; never a raw command from the page."""
    if not isinstance(desktop_id, str) or not desktop_id:
        return {"ok": False, "error": "unknown app"}
    if apps is None:
        apps = scan()
    app = next((a for a in apps if a.get("id") == desktop_id), None)
    if app is None:
        return {"ok": False, "error": "unknown app"}
    argv = build_argv(app, foot=foot)
    if not argv:
        return {"ok": False, "error": "cannot launch"}
    try:
        if runner is None:
            subprocess.Popen(
                argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, start_new_session=True,
                env=dict(os.environ))
        else:
            runner(argv)
    except Exception:
        return {"ok": False, "error": "could not launch"}
    return {"ok": True}
