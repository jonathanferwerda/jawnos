"""Linux input-method (ibus/XIM) environment and session autostart.

Why this module exists
----------------------
The jawn-ui X11 host (``engine/crates/jawn-ui/src/x11.rs``) opens its XIM with
``XSetLocaleModifiers("")``, which honors the session's ``XMODIFIERS``. On the
house XFCE/LightDM laptops the ``jawnos_desktop`` shell is autostarted directly
and neither exports the ibus IM variables nor starts ``ibus-daemon``, so
``XOpenIM`` falls back to Xlib's built-in local XIM and never reaches the ibus
bridge (``ibus-x11`` registers the XIM server as ``@server=ibus``).

Remote verification on the laptop ``vivotop`` (2026-12-29, job #770) showed
ibus installed but not running and an empty session ``XMODIFIERS``; sourcing the
desktop env (``DISPLAY``/``XAUTHORITY``/``XDG_RUNTIME_DIR``/``DBUS`` plus the
ibus IM vars) and running ``ibus-daemon -drxR`` brought ``ibus-x11`` and the
libpinyin engine up and registered the XIM server on display ``:0``.

The desktop shell is the common launcher for the Qt/WebKit/jawn-web views and
builds every child environment from ``os.environ`` (``core_process._perl_env``
starts from ``dict(os.environ)``), so the defaults set here reach the engine
and the Perl services, and the best-effort autostart makes the IM survive
reboots without distro ``im-config``/Xsession wiring.

Importing this module has no side effects: :func:`apply_ime_env` only mutates
the mapping it is given, and :func:`ibus_autostart_argv` takes injectable
``which``/``is_running`` callables. :func:`ensure_linux_ime` is the explicit
startup hook (env + detached spawn) and is only called from the real launcher,
never at package import, so ``desktop/tests`` and headless servers never spawn.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from typing import Callable, Mapping, Optional, Sequence

IBUS_DAEMON = "ibus-daemon"

# Xlib/XIM modifier naming the ibus XIM bridge; also the GTK/Qt IM module name.
DEFAULT_XMODIFIERS = "@im=ibus"
DEFAULT_IM_MODULE = "ibus"

_TRUE = {"1", "true", "yes", "on"}
_FALSE = {"0", "false", "no", "off"}

# Opt-out switches:
#   JAWNOS_NO_IBUS=1        disable ALL house IM handling (env defaults + spawn)
#   JAWNOS_IME_AUTOSTART=0  disable only the ibus-daemon spawn; env defaults stay
ENV_DISABLE_ALL = "JAWNOS_NO_IBUS"
ENV_AUTOSTART = "JAWNOS_IME_AUTOSTART"


def _is_true(value: Optional[str]) -> bool:
    return (value or "").strip().lower() in _TRUE


def _is_false(value: Optional[str]) -> bool:
    # An unset value is NOT false here: callers distinguish None (default on)
    # from an explicit 0/false/no/off.
    return (value or "").strip().lower() in _FALSE


def _env_disabled(environ: Mapping[str, str]) -> bool:
    """True when the operator fully opted out of house ibus handling."""
    return _is_true(environ.get(ENV_DISABLE_ALL))


def _autostart_disabled(environ: Mapping[str, str]) -> bool:
    """True when the ibus-daemon spawn should be skipped.

    Full opt-out (``JAWNOS_NO_IBUS``) also disables the spawn. With
    ``JAWNOS_IME_AUTOSTART`` unset the spawn is allowed (default); an explicit
    falsey value (``0``/``false``/``no``/``off``) disables just the spawn while
    leaving the IM env defaults in place.
    """
    if _env_disabled(environ):
        return True
    raw = environ.get(ENV_AUTOSTART)
    if raw is None:
        return False
    return _is_false(raw)


def is_graphical_linux(environ: Mapping[str, str], platform: str = sys.platform) -> bool:
    """A Linux graphical session (X11 or Wayland) is the IM/autostart scope."""
    if not str(platform).startswith("linux"):
        return False
    return bool((environ.get("DISPLAY") or "").strip()
                or (environ.get("WAYLAND_DISPLAY") or "").strip())


def apply_ime_env(environ: Mapping[str, str], *, platform: str = sys.platform) -> Mapping[str, str]:
    """Setdefault the ibus IM variables for a graphical Linux session.

    Mutates and returns ``environ``. Existing per-variable values always win
    (so a custom ``XMODIFIERS``/``GTK_IM_MODULE`` or an explicit operator choice
    is preserved). No-ops off Linux, on a headless session, or under
    ``JAWNOS_NO_IBUS``.
    """
    if _env_disabled(environ):
        return environ
    if not is_graphical_linux(environ, platform):
        return environ
    environ.setdefault("XMODIFIERS", DEFAULT_XMODIFIERS)
    environ.setdefault("GTK_IM_MODULE", DEFAULT_IM_MODULE)
    environ.setdefault("QT_IM_MODULE", DEFAULT_IM_MODULE)
    return environ


def ibus_autostart_argv(
    environ: Mapping[str, str],
    *,
    which: Callable[[str], Optional[str]],
    is_running: Callable[[], bool],
    platform: str = sys.platform,
) -> Optional[Sequence[str]]:
    """Decide the detached ibus-daemon argv, or ``None`` when it should not start.

    All I/O is injected: ``which`` resolves an executable name to a path and
    ``is_running`` reports whether ibus-daemon is already alive. Production
    callers pass :data:`shutil.which` and :func:`_real_ibus_daemon_running`;
    tests pass fakes so the decision is covered without a display or process.
    """
    if _autostart_disabled(environ):
        return None
    if not is_graphical_linux(environ, platform):
        return None
    try:
        if is_running():
            return None
    except Exception:
        # If the running-check fails, fall through to the safe replace-start
        # rather than skipping a needed IM; ibus-daemon -r replaces an existing one.
        pass
    if which is not None and which(IBUS_DAEMON) is None:
        return None
    # -d daemonize, -r replace an existing instance, -x enable the XIM bridge,
    # -R restart/replace the IM context as needed; this is the distro autostart line.
    return [IBUS_DAEMON, "-drxR"]


def _real_ibus_daemon_running() -> bool:
    """Best-effort ``pgrep -x ibus-daemon``; False when pgrep/ibus is absent."""
    try:
        result = subprocess.run(
            ["pgrep", "-x", IBUS_DAEMON],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        return result.returncode == 0
    except Exception:
        return False


def _real_spawn_detached(argv: Sequence[str], env: Mapping[str, str]) -> None:
    """Start ibus-daemon in its own session, detached from the launcher."""
    subprocess.Popen(  # noqa: S603 - argv is the fixed ibus-daemon command above
        list(argv),
        env=dict(env),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        close_fds=True,
    )


def ensure_linux_ime(
    environ: Optional[dict] = None,
    *,
    spawn: Optional[Callable[[Sequence[str], Mapping[str, str]], None]] = None,
    which: Optional[Callable[[str], Optional[str]]] = None,
    is_running: Optional[Callable[[], bool]] = None,
    platform: str = sys.platform,
) -> Optional[Sequence[str]]:
    """Real launcher startup hook: IM env defaults + best-effort ibus autostart.

    Never raises: input method setup must not break a desktop launch. Returns
    the spawned argv, or ``None`` when nothing was started. Tests inject
    ``spawn``/``which``/``is_running``; production defaults to the real
    ``shutil.which``, ``pgrep`` and detached :class:`subprocess.Popen` spawn.
    """
    try:
        env = os.environ if environ is None else environ
        apply_ime_env(env, platform=platform)

        if which is None:
            which = shutil.which
        if is_running is None:
            is_running = _real_ibus_daemon_running
        if spawn is None:
            spawn = _real_spawn_detached

        argv = ibus_autostart_argv(
            env, which=which, is_running=is_running, platform=platform
        )
        if not argv:
            return None
        spawn(argv, env)
        return argv
    except Exception as exc:  # pragma: no cover - defensive launch boundary
        try:
            sys.stderr.write("jawnos_desktop.ime_setup: Linux IME setup skipped: %s\n" % exc)
        except Exception:
            pass
        return None
