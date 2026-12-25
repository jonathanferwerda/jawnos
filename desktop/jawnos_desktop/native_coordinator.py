"""Native coordinator launch seam for the JawnOS compositor session.

The engine spine has a native coordinator bar: the jawn-ui
``CoordinatorScreen`` rendered by the wayland-gated ``coordinator`` host over
``scripts/engine_coordinator_bridge.pl`` (compositor ``list`` state out,
``page-focus``/``focus``/``desk``/``cycle`` actions back). On the compositor
session that bar is the engine-spine replacement for the visible Qt WebEngine
coordinator chrome.

This is the *pure decision half*, the same shape as ``content_views.py``: it
resolves the host/bridge, builds the launch argv and decides whether the native
coordinator may start. It spawns nothing and imports no Qt, so the whole gate is
unit testable headless. The session services and the Qt shell are the callers
that actually launch the returned argv and withdraw the Qt coordinator chrome;
until every condition below is met the answer is off and the Qt coordinator
runs exactly as before.

Phased handoff: the hidden Qt coordinator page used to stay alive for the
Manager socket, app key, peer/media bridge and the ``page_windows`` reporting
that populates the compositor window list the native bar displays. Now solo
content views report their own page-window rows, so once every row is covered
the coordinator page is no longer required and the shell retires it
(``page_retirable``).

Enable with ``JAWNOS_NATIVE_COORDINATOR=1`` inside a jawnos compositor session
(the session wrapper exports ``JAWNOS_COMPOSITOR_SOCKET``). It is never enabled
on X11/XFCE or a plain Sway/Wayland session, and degrades to off when the
staged coordinator host, the bridge, the compositor socket or the page-surface
capability is missing. The staged ``perl/ui/jawn-ui-coordinator`` host is
produced by the paired build step that stages the wayland ``coordinator``
example; ``JAWNOS_COORDINATOR_HOST`` overrides the path for on-device testing.
"""

import os

ENABLE_ENV = "JAWNOS_NATIVE_COORDINATOR"
HOST_ENV = "JAWNOS_COORDINATOR_HOST"
SOCKET_ENV = "JAWNOS_COMPOSITOR_SOCKET"

# Staged outputs (scripts/build_web.pl). The coordinator host is the
# wayland-gated jawn-ui `coordinator` example staged as its own binary. The
# generic jawn-ui-host is still the demo click-me scene, NOT a coordinator host,
# so it is deliberately not a fallback here.
COORDINATOR_HOST_REL = ("perl", "ui", "jawn-ui-coordinator")
BRIDGE_REL = ("scripts", "engine_coordinator_bridge.pl")

TRUTHY = ("1", "true", "yes", "on")


def repo_root(start_file=__file__, env=None):
    """The checkout root: JAWNOS_ROOT when the session exports it, so the
    installed desktop app (~/.local/share/jawnos/desktop) still finds the
    checkout's scripts/engine_coordinator_bridge.pl and
    perl/ui/jawn-ui-coordinator; otherwise desktop/jawnos_desktop/<this file>
    two levels down."""
    env = os.environ if env is None else env
    root = str(env.get("JAWNOS_ROOT", "")).strip()
    if root:
        return os.path.abspath(root)
    return os.path.abspath(os.path.join(os.path.dirname(start_file), "..", ".."))


def flag_enabled(env):
    """The opt-in flag is on. Default off; 0/false/no/off/unknown are all off."""
    raw = str((env or {}).get(ENABLE_ENV, "")).strip().lower()
    return raw in TRUTHY


def compositor_socket(env):
    """The jawnos compositor socket path, or '' outside the jawnos session.

    The compositor wrapper exports JAWNOS_COMPOSITOR_SOCKET. We require that
    explicit jawnos marker rather than the bridge's XDG_RUNTIME_DIR default so a
    plain Sway/Wayland or X11 session never launches the bar.
    """
    return str((env or {}).get(SOCKET_ENV, "")).strip()


def bridge_path(root):
    return os.path.join(root, *BRIDGE_REL)


def default_host_path(root):
    return os.path.join(root, *COORDINATOR_HOST_REL)


def resolve_host(root, env, path_exists=os.path.exists, executable=os.access):
    """The coordinator host argv[0]: env override first, else the staged binary.

    Returns '' when no usable executable host is present; the gate then stays
    off with reason ``host-missing``.
    """
    override = str((env or {}).get(HOST_ENV, "")).strip()
    candidates = []
    if override:
        candidates.append(override)
    candidates.append(default_host_path(root))
    for candidate in candidates:
        if candidate and path_exists(candidate) and executable(candidate, os.X_OK):
            return candidate
    return ""


def launch_argv(host):
    """argv for one live bridge session, or [] when there is no host.

    The coordinator host defaults to ``perl scripts/engine_coordinator_bridge.pl``
    as its ``--bridge`` command (run with cwd = root); the bridge inherits
    ``JAWNOS_COMPOSITOR_SOCKET`` and ``WAYLAND_DISPLAY`` from the session.
    """
    if not host:
        return []
    return [host, "--bridge"]


# The Qt-web coordinator page's half of the handoff: when the native jawn-ui
# coordinator bar is running on the compositor, the Qt coordinator page
# withdraws its own visible coordinator bar (the HTML taskbar) so the native bar
# is the only one. Solo views self-report their page-window rows, so the
# coordinator page can be retired once they cover every row (page_retirable).
# This mirrors bridge.HOST_BACKDROP_JS: a marker on window.JawnDesktop and a
# class on <html>/<body> that the stylesheet keys off.
HOST_MARKER_JS = """
(function () {
    window.JawnDesktop = window.JawnDesktop || {};
    window.JawnDesktop.hostNativeCoordinator = true;
    function mark() {
        try {
            if (document.documentElement && document.documentElement.classList) {
                document.documentElement.classList.add('host_native_coordinator');
            }
            if (document.body && document.body.classList) {
                document.body.classList.add('host_native_coordinator');
            }
        } catch (e) {}
    }
    mark();
    try {
        if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', mark);
        }
    } catch (e) {}
})();
"""


def handoff_js(enabled):
    """The page script that withdraws the Qt coordinator chrome, or ''."""
    return HOST_MARKER_JS if enabled else ""


def evaluate(env, *, root=None, compositor_available=False, page_surfaces=False,
             exists=None, executable=None):
    """Pure launch gate.

    ``compositor_available`` / ``page_surfaces`` are the probes the Qt shell
    already computes (``compositor_ipc.available()`` and
    ``supports_page_surfaces()``); the session/CLI path probes them lazily.
    ``exists`` / ``executable`` are injectable for headless tests and default to
    the real filesystem checks.

    Returns ``{enabled, reason, host, bridge, socket, argv}``. ``reason`` is
    ``"ok"`` when enabled, otherwise the first failed condition:
    flag-off, not-compositor-session, compositor-unavailable,
    page-surfaces-unsupported, bridge-missing, host-missing.
    """
    env = env or {}
    root = root or repo_root(env=env)
    exists = exists or os.path.exists
    executable = executable or os.access

    socket_path = compositor_socket(env)
    bridge = bridge_path(root)
    bridge_ok = bool(exists(bridge))
    host = resolve_host(root, env, path_exists=exists, executable=executable)

    checks = [
        (flag_enabled(env), "flag-off"),
        (bool(socket_path), "not-compositor-session"),
        (bool(compositor_available), "compositor-unavailable"),
        (bool(page_surfaces), "page-surfaces-unsupported"),
        (bridge_ok, "bridge-missing"),
        (bool(host), "host-missing"),
    ]
    reason = "ok"
    for ok, name in checks:
        if not ok:
            reason = name
            break

    enabled = reason == "ok"
    return {
        "enabled": enabled,
        "reason": reason,
        "host": host,
        "bridge": bridge,
        "socket": socket_path,
        "argv": launch_argv(host) if enabled else [],
    }


def page_retirable(env, *, enabled=None, content_views_enabled=False,
                   rows_covered=False):
    """Whether the coordinator WebEngine page is no longer required.

    True when the native coordinator bar is running, the compositor session
    has content views, and every reported page-window row is covered by a
    self-reporting solo view. The legacy coordinator page stays required in
    every other case.
    """
    env = env or {}
    if enabled is None:
        enabled = flag_enabled(env) and bool(compositor_socket(env))
    return bool(enabled and content_views_enabled and rows_covered)


def _real_probes():
    """Headless real compositor IPC probes for the CLI.

    The compositor client is stdlib-only (socket/json) and imports no Qt; it is
    imported lazily so the pure gate and the unit tests stay dependency-free.
    Bridge/host existence is left to evaluate's real exists/executable checks.
    """
    comp_ok = False
    surfaces = False
    try:
        from . import compositor_ipc
        comp_ok = bool(compositor_ipc.available())
        if comp_ok:
            surfaces = bool(compositor_ipc.supports_page_surfaces())
    except Exception:
        comp_ok = False
        surfaces = False
    return comp_ok, surfaces


def main(argv=None):
    import json
    import sys

    args = list(sys.argv[1:] if argv is None else argv)
    root = repo_root(env=os.environ)
    comp_ok, surfaces = _real_probes()
    plan = evaluate(
        os.environ,
        root=root,
        compositor_available=comp_ok,
        page_surfaces=surfaces,
    )

    if "--json" in args:
        print(json.dumps(plan))
        return 0
    if "--argv" in args:
        if plan["enabled"]:
            print("\0".join(plan["argv"]))
            return 0
        print("# native coordinator off: %s" % plan["reason"], file=sys.stderr)
        return 1

    if plan["enabled"]:
        print("native-coordinator: on")
        print(" ".join(plan["argv"]))
        return 0
    print("native-coordinator: off (%s)" % plan["reason"])
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
