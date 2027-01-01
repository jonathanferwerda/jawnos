#!/usr/bin/env python3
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

The own ``jawn-web`` engine (display name **Jawnternet**, job 649) is the
default when its staged
``perl/web/jawn-web`` host is present and answers ``--capabilities``; without
that host ``auto`` falls back to the legacy chain Qt WebEngine then
WebKitGTK, and a saved choice of ``qt`` or ``webkit`` (or ``--engine qt``)
rolls the flip back. Its declared floor is honest where the engine has no
native transport yet.
"""

import os
import shutil
import sys

# The engines the launcher will dispatch to, in panel order. ``auto`` is a
# launcher-only spelling, never a stored setting.
ENGINES = ("qt", "webkit", "jawn-web")
DEFERRED = ("ladybird",)
# User-facing name (job 649, 2026-12-28): the own engine is presented as
# "Jawnternet" in panel dropdowns, hints and docs. The technical name
# ``jawn-web`` stays the canonical id everywhere a setting, flag, env var,
# crate, binary or path is stored, so saved settings keep working;
# ``jawnternet`` is accepted as an alias spelling of it. Renaming the
# crate/binary/paths is a separate change, not done here.
DISPLAY_NAME = "Jawnternet"
ENGINE_LABELS = {
    "qt": "Qt WebEngine",
    "webkit": "WebKitGTK",
    "jawn-web": DISPLAY_NAME,
}
# A11.3 default flip: the own jawn-web engine is verified for a saved choice
# (the desktop adapter and its live host loop landed); the NOT_READY gate is
# kept empty for any future engine offered before it is verified. Roll the
# flip back by saving qt or webkit (`rollback_default`).
NOT_READY = ()
NOT_READY_MESSAGE = "not ready yet"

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

JAWN_WEB_HINT = (
    "The Jawnternet engine host is not built.\n"
    "  Run: perl scripts/build_web.pl   (stages perl/web/jawn-web)")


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
    if name in ("jawnweb", "jawn_web", "jawnternet"):
        return "jawn-web"
    return name


def engine_label(name):
    """The panel/docs label for an engine id (falls back to the spelling)."""
    return ENGINE_LABELS.get(normalize(name), (name or "").strip())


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


def jawn_web_host(jawn_dir=None):
    """The staged ``perl/web/jawn-web`` host, or None when it is not built.

    ``JAWNOS_JAWN_WEB`` wins so a test or an installer can name the host; else
    the saved ``jawn_dir`` checkout and the tree beside this desktop are asked
    for their staged ``perl/web/jawn-web``.
    """
    override = (os.environ.get("JAWNOS_JAWN_WEB") or "").strip()
    candidates = []
    if override:
        # An explicit override wins: an absent path means unavailable, not a
        # silent fallback to another checkout's staged host.
        candidates.append(override)
    else:
        if not jawn_dir:
            try:
                from . import core
                jawn_dir = (core.load_settings().get("jawn_dir") or "")
            except Exception:
                jawn_dir = ""
        if jawn_dir:
            candidates.append(os.path.join(
                os.path.expanduser(jawn_dir), "perl", "web", "jawn-web"))
        from . import DESKTOP_DIR
        candidates.append(os.path.join(
            os.path.dirname(DESKTOP_DIR), "perl", "web", "jawn-web"))
    for path in candidates:
        if path and os.path.isfile(path) and (
                os.name == "nt" or os.access(path, os.X_OK)):
            return path
    return None


def probe_jawn_web(host=None, timeout=5.0):
    """Probe the staged jawn-web host for availability and its JS backends.

    Runs ``jawn-web --capabilities``; a missing host, a non-zero exit, a
    timeout or invalid JSON degrades to the dependency-free record (host
    False), never an exception.
    """
    import subprocess
    path = host if host is not None else jawn_web_host()
    ready = bool(path) and os.path.isfile(path) and (
        os.name == "nt" or os.access(path, os.X_OK))
    if not ready:
        path = ""
    proc = None
    if path:
        try:
            proc = subprocess.run(
                [path, "--capabilities"], capture_output=True, text=True,
                timeout=timeout)
        except (OSError, ValueError, subprocess.SubprocessError):
            proc = None
    record = jawn_web_capabilities(
        proc.stdout if proc is not None and proc.returncode == 0 else None)
    record["path"] = path
    record["available"] = bool(record.get("host"))
    record["features"] = jawn_web_feature_report(record)
    return record


def jawn_web_available(host=None):
    """True when the staged jawn-web host exists and answers ``--capabilities``."""
    return bool(probe_jawn_web(host).get("available"))


def not_ready(name):
    """True when the engine is offered but must not be saved yet."""
    return normalize(name) in NOT_READY


def revert_engine(previous, running="qt"):
    """The engine to keep when a not-ready choice is refused on save.

    The previously saved engine wins; a missing or also-not-ready value falls
    back to the running engine, then Qt. Never returns a not-ready engine.
    """
    for candidate in (previous, running, "qt"):
        name = normalize(candidate)
        if name in ENGINES and not not_ready(name):
            return name
    return "qt"


# A11.3 default flip ---------------------------------------------------------
# The legacy default chain `auto` resolves through, and the flipped engine a
# machine may save once the own engine is verified there.
LEGACY_DEFAULT_CHAIN = ("qt", "webkit")
FLIPPED_DEFAULT = "jawn-web"


def default_engine():
    """The auto default: the flipped jawn-web when its staged host is verified
    here (A11.3), else the legacy chain Qt WebEngine, then WebKitGTK."""
    if available(FLIPPED_DEFAULT)[0]:
        return FLIPPED_DEFAULT
    return legacy_default_engine()


def legacy_default_engine():
    """The legacy chain only: Qt WebEngine, then WebKitGTK (the rollback)."""
    for name in LEGACY_DEFAULT_CHAIN:
        if name == "qt" and qt_available():
            return name
        if name == "webkit" and webkit_available():
            return name
    return "qt"


def legacy_fallback_order():
    """The legacy engines tried after the flipped default."""
    return list(LEGACY_DEFAULT_CHAIN)


def flip_default(settings, engine_name=FLIPPED_DEFAULT, available_only=False):
    """Return settings with the saved engine flipped to jawn-web (A11.3).

    Refused with ValueError for an unknown engine, or when ``available_only``
    is set and the engine is not available on this machine.
    """
    name = normalize(engine_name)
    if name not in ENGINES or name == "auto":
        raise ValueError("unknown engine %r" % engine_name)
    if not_ready(name):
        raise ValueError("%s is %s" % (name, NOT_READY_MESSAGE))
    if available_only:
        ok, reason = available(name)
        if not ok:
            raise ValueError("%s is not available here: %s" % (name, reason))
    out = dict(settings or {})
    out["engine"] = name
    return out


def rollback_default(settings, previous="qt"):
    """Undo the flip: save the legacy engine (qt by default) in the settings.

    Rolling back to ``auto`` resolves to the legacy chain, never through
    ``default_engine()`` back to the flipped jawn-web engine.
    """
    name = normalize(previous or "qt")
    if name == "auto":
        name = legacy_default_engine()
    if name not in LEGACY_DEFAULT_CHAIN:
        raise ValueError("unknown rollback engine %r" % previous)
    out = dict(settings or {})
    out["engine"] = name
    return out


def engine_for_launch(settings, requested=""):
    """The engine a launch uses: an explicit request, then the saved setting
    (including the A11.3 flip), failing back to the default when the saved
    engine is unavailable here so a missing flipped host rolls back to the
    legacy chain.
    """
    name = normalize(requested) if requested else "auto"
    if name != "auto":
        return legacy_default_engine() if not_ready(name) else name
    saved = normalize((settings or {}).get("engine"))
    if saved != "auto":
        if not_ready(saved) or not available(saved)[0]:
            return legacy_default_engine()
        return saved
    return default_engine()


def available(name):
    """(ok, reason) for an engine: ok to offer it, else why it is greyed out."""
    name = normalize(name)
    if name == "qt":
        return (True, "") if qt_available() else (False, QT_HINT)
    if name == "webkit":
        if os.name == "nt":
            return False, "WebKitGTK is Linux-only; Windows uses Qt WebEngine."
        return (True, "") if webkit_available() else (False, WEBKIT_HINT)
    if name == "jawn-web":
        return (True, "") if jawn_web_available() else (False, JAWN_WEB_HINT)
    if name == "auto":
        return available("qt" if qt_available() else "webkit")
    if name in DEFERRED:
        return False, "%s is deferred: it cannot be embedded yet." % name
    return False, "unknown engine %r" % name


# The own jawn-web engine's JavaScript backends (A4.7). These are the Rust
# `JsRuntime` seam names `jawn-web --capabilities` reports, separate from the
# desktop engine entry: `jawn-web` is an ENGINES choice (off by default,
# offered only when the staged host answers), while its JS backend stays a
# capability record that degrades honestly.
JS_RUNTIME_BACKENDS = ("jawnjs", "v8", "none")
JS_RUNTIME_AUTO = "auto"


def normalize_js_runtime(name):
    """Canonicalize a requested jawn-web JS backend spelling."""
    n = (name or "").strip().lower()
    if n in ("", "default", "auto"):
        return JS_RUNTIME_AUTO
    if n in ("null", "off", "disabled"):
        return "none"
    if n in ("jawn", "own", "js", "jawnjs"):
        return "jawnjs"
    if n in ("v8", "chromium"):
        return "v8"
    return n


def jawn_web_capabilities(host_json=None):
    """Parse the staged `jawn-web --capabilities` host record.

    Missing or invalid host output (no staged binary, older host) degrades to
    the dependency-free record: only the unavailable `none` backend. The pure
    js_runtime_status rule decides what a request selects from this record.
    The host's own feature flags (``console``, ``capabilities`` such as
    ``threads``) are carried through as reported; a missing field stays absent
    and reads False in the feature report, never assumed.
    """
    import json
    if not host_json:
        return {"jsBackends": ["none"], "auto": "none", "host": False}
    try:
        record = json.loads(host_json)
    except (ValueError, TypeError):
        return {"jsBackends": ["none"], "auto": "none", "host": False, "error": "invalid-json"}
    if not isinstance(record, dict):
        return {"jsBackends": ["none"], "auto": "none", "host": False, "error": "invalid-json"}
    backends = list(record.get("jsBackends") or ["none"])
    if "none" not in backends:
        backends.append("none")
    features = [str(name) for name in (record.get("capabilities") or [])]
    out = {
        "jsBackends": backends,
        "auto": record.get("auto", "none"),
        "host": True,
        "reserved": [str(name) for name in (record.get("reserved") or [])],
        "capabilities": features,
        "console": bool(record.get("console", False)),
    }
    return out


def jawn_web_feature_report(host_record):
    """Per-feature availability from a parsed host record, with a reason.

    Each row is ``{"feature", "available", "reason"}``: the engine seam's
    degradation answers come from the staged binary's own report, not a
    hardcoded list. A partial build (no jawnjs, or an older host that reports
    no console/threads field) degrades with a named reason.
    """
    record = host_record or {}
    host = bool(record.get("host"))
    backends = set(record.get("jsBackends") or ["none"])
    has_jawnjs = "jawnjs" in backends
    declared = set(record.get("capabilities") or [])
    if not host:
        missing = "no staged jawn-web host; build it with perl scripts/build_web.pl"
        return [
            {"feature": "host", "available": False, "reason": missing},
            {"feature": "js_runtime", "available": False, "reason": missing},
            {"feature": "console", "available": False, "reason": missing},
            {"feature": "threads", "available": False, "reason": missing},
        ]
    rows = [{"feature": "host", "available": True, "reason": ""}]
    if has_jawnjs:
        rows.append({"feature": "js_runtime", "available": True,
                     "selected": "jawnjs", "reason": ""})
    else:
        rows.append({
            "feature": "js_runtime", "available": False, "selected": "none",
            "reason": "no JavaScript backend compiled; scripts report unavailable",
        })
    if bool(record.get("console")) and has_jawnjs:
        rows.append({"feature": "console", "available": True, "reason": ""})
    else:
        rows.append({
            "feature": "console", "available": False,
            "reason": "console needs the jawnjs backend in this host",
        })
    if "threads" in declared and has_jawnjs:
        rows.append({"feature": "threads", "available": True, "reason": ""})
    else:
        rows.append({
            "feature": "threads", "available": False,
            "reason": "threads need a jawnjs host built with the first-party thread admission",
        })
    return rows


def js_runtime_status(compiled, requested="auto"):
    """Apply webengine-interface.md §4 degradation to a JS backend request.

    `compiled` is the host record's jsBackends. Returns selected/available and
    a clean reason; an unavailable explicit backend degrades to the auto/none
    choice instead of pretending. v8 is reserved but never built.
    """
    available = set(compiled or ["none"])
    name = normalize_js_runtime(requested)
    if name == JS_RUNTIME_AUTO:
        for preferred in ("jawnjs",):
            if preferred in available:
                return {"requested": requested, "selected": preferred,
                        "available": True, "degraded": False, "reason": ""}
        return {"requested": requested, "selected": "none", "available": True,
                "degraded": True,
                "reason": "no JavaScript backend compiled; scripts report unavailable"}
    if name == "v8":
        return {"requested": requested, "selected": "none", "available": False,
                "degraded": True,
                "reason": "v8 backend is not built; use jawnjs or none"}
    if name == "none":
        return {"requested": requested, "selected": "none", "available": True,
                "degraded": False, "reason": ""}
    if name in available:
        return {"requested": requested, "selected": name, "available": True,
                "degraded": False, "reason": ""}
    return {"requested": requested, "selected": "none", "available": False,
            "degraded": True,
            "reason": "%s backend is not compiled in this jawn-web host; rebuild with its feature or select none" % name}


def declared_capabilities(name, host_record=None):
    """The capability floor a panel may promise before any page is probed.

    Keys are the house names the page branches on. ``rtc`` for WebKitGTK is
    False here because the measured Debian build lacks it entirely; the GTK
    shell probes the real page and corrects the record (see CAPS_PROBE_JS).
    ``jawn-web`` declares the honest floor for the own engine today: no native
    RTC/capture transport and no service-worker runtime, so the page applies
    the section 4 degradations (calls open the Qt sidecar, no Screen source).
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
    if name == "jawn-web":
        floor = {
            "kind": "jawn-web",
            "rtc": False,
            "getUserMedia": False,
            "displayCapture": False,
            "bridge": True,
            "profiles": True,
            "downloads": True,
            "serviceWorkers": False,
            "webauthn": True,
            "virtualScreen": False,
            "sendVideoCodecs": [],
            "recvVideoCodecs": [],
            "console": False,
            "threads": False,
        }
        if host_record:
            # The staged host's own report raises the floor where the binary
            # says the feature is compiled in; an absent field stays False.
            if not bool(host_record.get("host")):
                # No staged host answered: drop the host-affordance floor too
                # so the degradation report takes browser mode honestly.
                for key in ("bridge", "downloads", "webauthn", "profiles"):
                    floor[key] = False
            features = {row.get("feature"): row.get("available")
                        for row in (host_record.get("features") or [])}
            floor["console"] = bool(features.get("console", False))
            floor["threads"] = bool(features.get("threads", False))
        return floor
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


def degradation_report(caps):
    """The section 4 degradation rules applied to a capability record.

    Each row is ``{"feature", "capability", "degraded", "action", "reason"}``
    (``service_workers`` also carries ``available``). A rule degrades only
    when its capability is false; ``service_workers`` missing is reported as
    not degraded because registration is already guarded and the app works
    without the worker. Every row names the surface change from
    ``docs/webengine-interface.md`` section 4, so the capability report a
    real jawn-web build answers is also the degradation report.
    """
    record = dict(caps or {})

    def flag(name):
        return bool(record.get(name))

    rows = []
    for feature, key, action, reason in (
        ("display_capture", "displayCapture", "hide_screen_source",
         "no getDisplayMedia; jgSourceKinds omits the Screen source"),
        ("bridge", "bridge", "browser_mode",
         "no host bridge; the view loads as an ordinary page"),
        ("rtc", "rtc", "refuse_calls_and_screening",
         "no RTCPeerConnection; call and screening controls are refused "
         "(the house offers the Qt sidecar)"),
    ):
        present = flag(key)
        rows.append({
            "feature": feature,
            "capability": key,
            "degraded": not present,
            "action": "none" if present else action,
            "reason": "" if present else reason,
        })
    workers = flag("serviceWorkers")
    rows.append({
        "feature": "service_workers",
        "capability": "serviceWorkers",
        "available": workers,
        "degraded": False,
        "action": "none",
        "reason": "" if workers else (
            "guarded registration; the app works without the worker"),
    })
    for feature in ("downloads", "webauthn", "profiles"):
        present = flag(feature)
        rows.append({
            "feature": feature,
            "capability": feature,
            "degraded": not present,
            "action": "none" if present else "hide_%s_affordance" % feature,
            "reason": "" if present else (
                "missing %s disables that host affordance only" % feature),
        })
    return rows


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
