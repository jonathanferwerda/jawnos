"""The desktop engines: what each view can do, and whether it is installed.

One registry for the launcher (``desktop/jawnos-desktop``) and both control
panels, so the choice a person is offered, takes effect and can be undone all
read the same facts. ``docs/webengine-interface.md`` is the design note this
implements in its small slice: engine facts in, house policy (the page bridge,
the ticket login, the supervisor) stays in ``bridge.py`` and the shells.

Qt WebEngine is the default and the only engine with a full house matrix
(RTC, display capture, bridge). WebKitGTK is the opt-in second engine: its
media stack is build-dependent -- Debian's build has no ``RTCPeerConnection``
at all (measured 2026-12, see the interface note), other distros ship it --
so its RTC answer comes from a runtime probe in the page, never from this
table. The table here is the *declared* floor the panels show before launch;
the shells replace it with the probed answer in ``window.JawnDesktop.engine``
the moment a page loads.

Ladybird is deliberately absent: it is not embeddable (its LibWebView is a
C++ application framework, not a widget), it is not packaged by the distros
we ship on, and hosting it as an external window is deferred. The registry
keeps the name reserved so the launcher can refuse it by name.
"""

import os
import shutil
import sys

# The engines the launcher will dispatch to, in panel order. ``auto`` is a
# launcher-only spelling, never a stored setting.
ENGINES = ("qt", "webkit")
DEFERRED = ("ladybird",)

QT_HINT = (
    "PySide6 with Qt WebEngine is not installed.\n"
    "  Arch:   sudo pacman -S pyside6 qt6-webengine qt6-wayland\n"
    "  Debian: sudo apt install python3-pyside6.qtwebenginewidgets\n"
    "  Fedora: sudo dnf install python3-pyside6 qt6-qtwebengine qt6-qtwayland")

WEBKIT_HINT = (
    "WebKitGTK 4.1 (PyGObject) is not installed.\n"
    "  Arch:   sudo pacman -S python-gobject webkit2gtk-4.1\n"
    "  Debian: sudo apt install python3-gi gir1.2-webkit2-4.1 gir1.2-gtk-3.0\n"
    "  Fedora: sudo dnf install python3-gobject webkit2gtk4.1")


def normalize(name):
    """The canonical engine name for a spelling, or '' for auto/unknown."""
    name = (name or "").strip().lower()
    if name in ("", "auto", "default"):
        return "auto"
    if name in ENGINES:
        return name
    if name in ("chromium", "webengine", "qtwebengine"):
        return "qt"
    if name in ("gtk", "webkitgtk"):
        return "webkit"
    return name


def qt_available():
    """True when PySide6 and its Qt WebEngine bindings actually import.

    find_spec() is too optimistic: the PySide6 module file can be present
    while the matching Qt WebEngine library is not installed (Arch splits
    the binding from qt6-webengine). Importing is safe without a display --
    no QApplication is created here -- and it is the same probe the
    dependency checker uses.
    """
    try:
        import PySide6.QtWebEngineWidgets  # noqa: F401
        return True
    except Exception:
        return False


def webkit_available():
    """True when PyGObject can load the WebKitGTK 4.1 typelib."""
    try:
        import gi
        gi.require_version("Gtk", "3.0")
        gi.require_version("WebKit2", "4.1")
        from gi.repository import WebKit2  # noqa: F401
        return True
    except Exception:
        return False


def available(name):
    """(ok, reason) for an engine: ok to offer it, else why it is greyed out."""
    name = normalize(name)
    if name == "qt":
        return (True, "") if qt_available() else (False, QT_HINT)
    if name == "webkit":
        if os.name == "nt":
            return False, "WebKitGTK is Linux-only; Windows uses Qt WebEngine."
        return (True, "") if webkit_available() else (False, WEBKIT_HINT)
    if name == "auto":
        return available("qt" if qt_available() else "webkit")
    if name in DEFERRED:
        return False, "%s is deferred: it cannot be embedded yet." % name
    return False, "unknown engine %r" % name


def declared_capabilities(name):
    """The capability floor a panel may promise before any page is probed.

    Keys are the house names the page branches on. ``rtc`` for WebKitGTK is
    False here because the measured Debian build lacks it entirely; the GTK
    shell probes the real page and corrects the record (see CAPS_PROBE_JS).
    """
    name = normalize(name)
    if name == "webkit":
        return {
            "kind": "webkitgtk",
            "rtc": False,
            "getUserMedia": True,
            "displayCapture": True,
            "bridge": True,
            "profiles": True,
            "downloads": True,
            "serviceWorkers": True,
            "virtualScreen": False,
        }
    return {
        "kind": "qwebengine",
        "rtc": True,
        "getUserMedia": True,
        "displayCapture": True,
        "bridge": True,
        "profiles": True,
        "downloads": True,
        "serviceWorkers": True,
        "virtualScreen": False,
    }


# Asked of a loaded page for the probed answer; sets
# window.__jawnosEngineCaps to a JSON string. The GTK shell runs this on its
# first finished load and then injects the corrected caps record.
CAPS_PROBE_JS = r"""
(function () {
  var md = navigator.mediaDevices || {};
  window.__jawnosEngineCaps = JSON.stringify({
    rtc: typeof RTCPeerConnection === 'function',
    getUserMedia: !!md.getUserMedia,
    displayCapture: !!md.getDisplayMedia,
    serviceWorkers: 'serviceWorker' in navigator
  });
})();
"""


def caps_js(name, caps=None):
    """The document-start script that publishes the engine record to the page.

    Two globals, both absent in a plain browser (the feature detection the
    page already uses for the bridge):

        window.JawnDesktop.engine        == {kind, rtc, ...}
        window.__jawnosEngineCapsRecord  == the same record

    ``rtc`` is the probed truth where the shell has probed, else the declared
    floor. A page that needs RTC checks ``engine.rtc`` and offers the
    sidecar instead of opening a peer connection that cannot exist.
    """
    import json
    record = dict(caps or declared_capabilities(name))
    record["name"] = normalize(name)
    return (
        "(function () {\n"
        "  window.JawnDesktop = window.JawnDesktop || {};\n"
        "  window.JawnDesktop.engine = " + json.dumps(record) + ";\n"
        "  window.__jawnosEngineCapsRecord = window.JawnDesktop.engine;\n"
        "})();\n"
    )


def relaunch_argv(argv, engine=None):
    """argv for an execv restart after an engine change.

    A ``--engine`` flag on the original command line would win over the
    saved setting at the next launch, silently undoing the panel's choice,
    so it is dropped (and its value with it). Everything else rides along.
    """
    args = list(argv)
    out = []
    skip = False
    for index, arg in enumerate(args):
        if skip:
            skip = False
            continue
        if arg == "--engine":
            skip = index + 1 < len(args)
            continue
        if arg.startswith("--engine="):
            continue
        out.append(arg)
    if engine:
        out.append("--engine")
        out.append(engine)
    return out


def desktop_launcher():
    """The jawnos-desktop entry beside this package, or one on PATH.

    The sibling a running shell spawns for the Qt RTC sidecar: it must be
    this install's entry, not a copy looked up in the tree the user may
    have moved. Mirrors ``bridge.browse_launcher``.
    """
    from . import DESKTOP_DIR
    candidates = [
        os.path.join(DESKTOP_DIR, "jawnos-desktop"),
        shutil.which("jawnos-desktop"),
    ]
    for candidate in candidates:
        if candidate and os.path.isfile(candidate) and (
                os.name == "nt" or os.access(candidate, os.X_OK)):
            return [candidate]
    for candidate in candidates:
        if candidate and os.path.isfile(candidate):
            return [sys.executable or "python3", candidate]
    return None
