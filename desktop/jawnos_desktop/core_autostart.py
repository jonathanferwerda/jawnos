"""Login autostart for the BLE bridge and X11 app/site time.

Linux writes XDG ``.desktop`` files under ``$XDG_CONFIG_HOME/autostart``, the
desktop analogue of the Android boot receiver. The BLE bridge is one; the
Sway/X11 app-time watcher is the other, and it is skipped under Sway because
``sway.conf`` already starts it there. Windows has no BLE bridge yet (it is a
BlueZ D-Bus central), so the functions are a no-op there; the Windows installer
owns the house's own login item instead. macOS (P2) will use a LaunchAgent
plist.
"""

import os
import sys

from .core_paths import _xdg, ble_log_path, daemon_path, usage_path

IS_WINDOWS = os.name == "nt"
IS_LINUX = sys.platform.startswith("linux")


def autostart_path():
    if IS_WINDOWS:
        base = os.environ.get("APPDATA")
        if not base:
            base = os.path.join(os.path.expanduser("~"), "AppData", "Roaming")
        return os.path.join(base, "Microsoft", "Windows", "Start Menu",
                            "Programs", "Startup", "JawnOS BLE bridge.lnk")
    return os.path.join(_xdg("XDG_CONFIG_HOME", ".config"), "autostart", "jawnos-bt.desktop")


def autostart_enabled():
    if IS_WINDOWS:
        return False
    return os.path.exists(autostart_path())


def usage_autostart_path():
    """The XDG unit for the Sway/X11 app-time watcher, or None off Linux."""
    if IS_WINDOWS or not IS_LINUX:
        return None
    return os.path.join(_xdg("XDG_CONFIG_HOME", ".config"), "autostart",
                        "jawnos-usage.desktop")


def usage_systemd_unit_path():
    """The systemd --user unit for the watcher, or None off Linux."""
    if IS_WINDOWS or not IS_LINUX:
        return None
    return os.path.join(_xdg("XDG_CONFIG_HOME", ".config"), "systemd", "user",
                        "jawnos-usage.service")


def usage_systemd_enabled():
    """True when ``systemctl --user enable`` has linked the unit in."""
    unit = usage_systemd_unit_path()
    if not unit:
        return False
    wants = os.path.join(os.path.dirname(unit), "default.target.wants",
                         "jawnos-usage.service")
    return os.path.exists(wants)


def usage_autostart_enabled():
    path = usage_autostart_path()
    return usage_systemd_enabled() or (bool(path) and os.path.exists(path))


def set_usage_autostart(enabled):
    """Write or remove the app-time watcher's login entry.

    The XDG unit is skipped under Sway (its ``sway.conf`` already starts the
    watcher), and it is not written when the systemd --user unit is enabled:
    the unit is the supervisor in that case, and two starters would race for
    the single-instance lock. Off Linux there is no X11 or Sway to watch, so
    this is a no-op.
    """
    path = usage_autostart_path()
    if not path:
        return True
    if not enabled:
        try:
            os.remove(path)
        except OSError:
            pass
        return not usage_autostart_enabled()
    if usage_systemd_enabled():
        try:
            os.remove(path)
        except OSError:
            pass
        return True
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(_USAGE_AUTOSTART_UNIT.format(
            python=sys.executable,
            usage=usage_path(),
        ))
    return True


def set_autostart(enabled):
    if IS_WINDOWS:
        # Nothing to write: the Windows package has no BLE daemon, and the
        # installer's startup entry is the house's own login item.
        return True
    path = autostart_path()
    if not enabled:
        for candidate in (path, path.replace("jawnos-bt.desktop", "jawnos-desktop.desktop")):
            try:
                os.remove(candidate)
            except OSError:
                pass
        set_usage_autostart(False)
        return not autostart_enabled()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(_AUTOSTART_UNIT.format(
            daemon=daemon_path(),
            log=ble_log_path(),
            python=sys.executable,
        ))
    set_usage_autostart(True)
    return True


_AUTOSTART_UNIT = """[Desktop Entry]
Type=Application
Name=JawnOS BLE bridge
Comment=Start the JawnOS Bluetooth LE bridge at login
Exec={python} "{daemon}"
Icon=jawnos
Terminal=false
Hidden=false
X-GNOME-Autostart-enabled=true
"""

_USAGE_AUTOSTART_UNIT = """[Desktop Entry]
Type=Application
Name=JawnOS app and site time
Comment=Record the focused app and outside-browser site time
Exec={python} "{usage}" --source auto
Icon=jawnos
Terminal=false
Hidden=false
X-GNOME-Autostart-enabled=true
NotShowIn=sway;Sway;
"""
