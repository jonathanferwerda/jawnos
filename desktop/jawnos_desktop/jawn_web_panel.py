#!/usr/bin/env python3
"""The Qt control panel and tray for the jawn-web desktop engine.

The Qt and GTK shells each keep a control panel (supervisor status, jawn
start/stop/restart, BLE, tailnet, settings, engine selector) and a tray icon.
The jawn-web shell runs its view in the staged ``perl/web/jawn-web`` host
process; this module gives it the same control panel around that view by
reusing :class:`jawnos_desktop.qt_panel.ControlPanel` and a QSystemTrayIcon.
PySide6's QtWidgets is enough: no Qt WebEngine is needed for the panel, so an
X11 or Wayland session with PySide6 can host it while the own engine paints the
Manager page in the host window.
"""

import os
import subprocess
import sys
import time

from . import DESKTOP_DIR, companion, core, engine, single_instance

LOGO = os.path.join(DESKTOP_DIR, "icons", "jawnos.png")


def available():
    """True when PySide6 QtWidgets and the shared control panel import."""
    try:
        from PySide6 import QtWidgets  # noqa: F401
        from . import qt_panel  # noqa: F401
        return True
    except Exception:
        return False


def focus_view_window():
    """Best-effort raise of the jawn-web host's X11 window."""
    if not os.environ.get("DISPLAY"):
        return False
    tool = None
    for candidate in ("xdotool",):
        try:
            proc = subprocess.run(["sh", "-c", "command -v %s" % candidate],
                                  capture_output=True, text=True, timeout=2)
            if proc.returncode == 0 and proc.stdout.strip():
                tool = proc.stdout.strip().splitlines()[0]
                break
        except Exception:
            continue
    if not tool:
        return False
    try:
        for pattern in (["--class", "jawnos-desktop"], ["--name", "^JawnOS$"]):
            found = subprocess.run(
                [tool, "search"] + pattern, capture_output=True, text=True,
                timeout=2)
            ids = [line.strip() for line in found.stdout.splitlines()
                   if line.strip()]
            if not ids:
                continue
            for wid in ids:
                subprocess.run([tool, "windowmap", wid],
                               stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=2)
                subprocess.run([tool, "windowactivate", wid],
                               stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=2)
            return True
    except Exception:
        return False
    return False


def run_desktop(shell, settings, args, control_listener=None,
                control_path=None):
    """Run the jawn-web view with the Qt control panel and tray.

    Starts the authenticated proxy and the host process, then runs the Qt
    event loop so the control panel, tray and the page's admin/console bridge
    request work while the view is open. Returns the process exit status.
    """
    from PySide6.QtCore import QTimer, Qt
    from PySide6.QtGui import QIcon
    from PySide6.QtWidgets import (
        QApplication,
        QDialog,
        QMenu,
        QPlainTextEdit,
        QSystemTrayIcon,
        QVBoxLayout,
    )
    from .qt_panel import ControlPanel

    app = QApplication.instance() or QApplication([sys.argv[0]])
    app.setApplicationName("JawnOS")
    app.setApplicationDisplayName("JawnOS")
    app.setOrganizationName("JawnOS")
    try:
        app.setDesktopFileName("jawnos")
    except Exception:
        pass

    shell.start_proxy()
    page_path = shell.view_path()
    try:
        with open(page_path, "w", encoding="utf-8") as handle:
            handle.write(shell.injected_page())
    except Exception:
        try:
            os.unlink(page_path)
        except OSError:
            pass
        shell.stop_proxy()
        raise

    state = {
        "proc": None,
        "tray": None,
        "panel": None,
        "log": None,
        "control": None,
        "closing": False,
    }

    def spawn_view():
        proc = state.get("proc")
        if proc is not None and proc.poll() is None:
            focus_view_window()
            return False
        env = dict(os.environ)
        if shell.jawn_dir:
            env.setdefault("JAWNOS_ROOT", shell.jawn_dir)
        state["proc"] = subprocess.Popen(shell.host_argv() + [page_path],
                                         env=env)
        if getattr(shell, "place_window", True):
            try:
                from . import compositor_ipc
                if compositor_ipc.available():
                    import threading
                    from .jawn_web_shell import place_desktop_window
                    threading.Thread(
                        target=place_desktop_window, args=(settings,),
                        name="jawn-web-window-place", daemon=True).start()
            except Exception:
                pass
        return True

    def stop_view():
        proc = state.get("proc")
        state["proc"] = None
        if proc is None or proc.poll() is not None:
            return
        try:
            proc.terminate()
            proc.wait(timeout=5)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass

    def show_view():
        if state.get("proc") is not None and state["proc"].poll() is None:
            focus_view_window()
            return True
        spawn_view()
        return True

    def show_panel():
        panel = state.get("panel")
        if panel is None:
            panel = ControlPanel(
                settings,
                {
                    "show_view": show_view,
                    "show_log": show_log,
                    "restart": restart_self,
                    "engine": "jawn-web",
                },
            )
            state["panel"] = panel
        panel.show()
        panel.raise_()
        panel.activateWindow()
        return True

    class LogDialog(QDialog):
        def __init__(self):
            super().__init__()
            self.setWindowTitle("JawnOS log")
            self.resize(900, 600)
            self.text = QPlainTextEdit(self)
            self.text.setReadOnly(True)
            layout = QVBoxLayout(self)
            layout.addWidget(self.text)
            self.timer = QTimer(self)
            self.timer.timeout.connect(self.reload)
            self.timer.start(2000)
            self.reload()

        def reload(self):
            try:
                self.text.setPlainText(core.tail_log(
                    core.jawn_log_path(settings.get("jawn_dir")
                                       or core.default_jawn_dir()), 200))
                bar = self.text.verticalScrollBar()
                bar.setValue(bar.maximum())
            except Exception:
                pass

    def show_log():
        if state.get("log") is None:
            state["log"] = LogDialog()
        state["log"].show()
        state["log"].raise_()
        state["log"].activateWindow()
        return True

    def cleanup():
        if state.get("closing"):
            return
        state["closing"] = True
        try:
            if state.get("control") is not None:
                state["control"].stop()
        except Exception:
            pass
        stop_view()
        try:
            shell.actions.shutdown()
        except Exception:
            pass
        try:
            shell.stop_proxy()
        except Exception:
            pass
        try:
            os.unlink(page_path)
        except OSError:
            pass
        try:
            companion.session_stop()
        except Exception:
            pass

    def restart_self():
        cleanup()
        launcher = engine.desktop_launcher()
        if launcher:
            argv = list(launcher) + engine.relaunch_argv(sys.argv[1:])
            try:
                os.execv(argv[0], argv)
                return
            except OSError:
                pass
        app.quit()

    def quit_app():
        cleanup()
        app.quit()

    def make_tray():
        icon = QIcon(LOGO) if os.path.exists(LOGO) else QIcon()
        tray = QSystemTrayIcon(icon, app)
        tray.setToolTip("JawnOS")
        menu = QMenu()
        for label, callback in (
            ("Show JawnOS", show_view),
            ("Control panel", show_panel),
            ("Restart JawnOS", restart_self),
            ("Quit", quit_app),
        ):
            action = menu.addAction(label)
            action.triggered.connect(callback)
        tray.setContextMenu(menu)
        try:
            tray.activated.connect(
                lambda reason: show_view()
                if reason in (QSystemTrayIcon.ActivationReason.Trigger,
                              QSystemTrayIcon.ActivationReason.DoubleClick)
                else None)
        except Exception:
            pass
        tray._menu = menu  # QSystemTrayIcon does not own the menu
        tray.show()
        state["tray"] = tray
        return tray

    # The page's admin/console action opens this panel, like the Qt and GTK
    # shells' admin icon does.
    try:
        shell.actions.admin = show_panel
    except Exception:
        pass

    if control_listener is not None:
        state["control"] = single_instance.FocusServer.start_listener(
            control_listener,
            control_path or single_instance.control_socket_path(),
            show_view)
        pump_timer = QTimer(app)
        pump_timer.timeout.connect(state["control"].pump)
        pump_timer.start(25)

    try:
        companion.session_start(os.getpid())
    except Exception:
        pass

    app.aboutToQuit.connect(cleanup)

    tray_on = not getattr(args, "no_tray", False)
    if tray_on:
        make_tray()
    spawn_view()
    if getattr(args, "panel", False) or not tray_on:
        show_panel()

    # If the host window closes with a tray, keep the panel/tray alive (like
    # the Qt and GTK shells); without a tray, quitting the view quits the app.
    # An abnormal host exit (crash/killed) respawns the view instead of
    # leaving the tray app alive with a dead child (job 00000625); repeated
    # rapid deaths hit a crash-loop cap and surface the panel instead.
    def watch_view():
        proc = state.get("proc")
        if proc is None or proc.poll() is None:
            return
        rc = proc.poll()
        state["proc"] = None
        if state.get("closing"):
            return
        if rc == 0:
            # Clean close: preserve the tray/panel semantics above.
            if state.get("tray") is None and not state.get("panel"):
                quit_app()
            elif state.get("tray") is None:
                # No tray: the panel is still the way back.
                show_panel()
            return
        now = time.monotonic()
        crashes = [t for t in state.get("crashes", []) if now - t < 60]
        crashes.append(now)
        state["crashes"] = crashes
        if len(crashes) >= 5:
            show_panel()
            return
        try:
            with open(page_path, "w", encoding="utf-8") as handle:
                handle.write(shell.injected_page())
        except Exception:
            pass
        spawn_view()

    watch_timer = QTimer(app)
    watch_timer.timeout.connect(watch_view)
    watch_timer.start(400)

    seconds = getattr(args, "seconds", None)
    if seconds:
        QTimer.singleShot(int(max(0.0, float(seconds)) * 1000), quit_app)

    try:
        return app.exec()
    finally:
        cleanup()
