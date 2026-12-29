"""JawnOS desktop: the Linux port of the JawnOS Android app.

The Android app is two things -- a supervisor that starts and stops the jawn
Perl tree, and a Bluetooth LE bridge for the watches. This package is the same
two things on a desktop:

    jawnos_desktop.core   the supervisor (start/stop/restart, ports, settings)
    jawnos_desktop.bridge the toolkit-neutral page bridge (app key, scripts)
    jawnos_desktop.ble    the BLE bridge (BlueZ over D-Bus)
    jawnos_desktop.voice  the desktop wake-word listener (opt-in)
    jawnos_desktop.cli    the ``jawnosctl`` command line
    jawnos_desktop.companion  start/stop the floating Jawn with the app
    jawnos_desktop.voice_service  start/stop the wake listener with the app
    jawnos_desktop.session  the desktop-app pid marker the listener watches
    jawnos_desktop.qt_shell  the default ``jawnos-desktop`` view (Qt WebEngine)
    jawnos_desktop.qt_panel  the Qt control panel (the admin window)
    jawnos_desktop.engine    the engine registry (availability + capabilities)
    jawnos_desktop.gtk_shell the opt-in WebKitGTK view
    jawnos_desktop.gtk_panel the GTK control panel for that engine
    jawnos_desktop.jawn_web_shell the own jawn-web engine view (Wayland)
    jawnos_desktop.shell  the Qt session bar
    jawnos_desktop.lock   the padlock session lock driver (jawnos-lock)
    jawnos_desktop.single_instance  one desktop window per user (focus socket)

The supervisor, ticket storage, shell command and GPU seam have Windows
branches; ``ble`` and the Wayland session bar remain Linux-only.
"""

import os
import sys

# Qt auto-selects its GTK platform theme on XFCE/GNOME, which maps libgtk-3
# into every Qt process. The desktop is Qt only now, so ask for a non-GTK
# theme on Linux; an explicit choice from the user still wins.
#
# This is deliberately Linux-only. The generic platform-theme plugin is not in
# the Windows Qt build, and asking for it there crashes qwindows.dll with an
# access violation before the first window (VM200, 2026-11-21).
if sys.platform.startswith("linux"):
    os.environ.setdefault("QT_QPA_PLATFORMTHEME", "generic")
    # The X11/XFCE desktop session does not export the ibus IM variables and
    # does not autostart ibus-daemon; give this shell and its engine/perl
    # children XMODIFIERS/GTK_IM/QT_IM defaults so jawn-ui XOpenIM reaches the
    # ibus XIM bridge. Env-only at import (no spawn); ibus autostart is the
    # explicit ensure_linux_ime() launcher hook (job #770). Existing values win.
    from .ime_setup import apply_ime_env
    apply_ime_env(os.environ)

__version__ = "0.1.0"

# .../desktop/jawnos_desktop/
PKG_DIR = os.path.dirname(os.path.abspath(__file__))
# .../desktop/
DESKTOP_DIR = os.path.dirname(PKG_DIR)

__all__ = ["core", "bridge", "ble", "cli", "companion", "session", "voice_service",
           "engine", "gtk_shell", "gtk_panel", "jawn_web_shell", "qt_shell", "qt_panel", "shell",
           "lock", "compositor_ipc", "compositor_ctl", "voice", "usage",
           "__version__", "PKG_DIR", "DESKTOP_DIR"]
