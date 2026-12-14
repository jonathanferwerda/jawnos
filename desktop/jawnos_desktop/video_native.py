"""A native GStreamer picture window for the desktop shell.

The existing ``video_embed`` path puts a child QWebEngineView over ``#video``.
That child is above the page, so it cannot sit under the Music chrome in a
fullscreen. This module is the second half of the composite experiment: a native
video window that the shell can put *behind* the main view (the page leaves a
transparent hole where the picture belongs) or *above* it (thumbnail and
theatre, where the chrome does not overlap the picture).

It is opt-in: ``JAWN_VIDEO_NATIVE=1`` (and the GStreamer PyGObject bindings) is
the build/operator switch. Every failure is an ``{ok: false, error: ...}`` reply,
never an exception into the bridge. The engine control socket is the same
owner-only socket ``JawnOS::Video::Engine`` uses.
"""

from __future__ import annotations

import json
import os
import socket
from typing import Any, Dict, Optional, Tuple


# --------------------------------------------------------------------------
# Pure helpers (testable without Qt or GStreamer)
# --------------------------------------------------------------------------

def engine_socket_path(env: Optional[Dict[str, str]] = None) -> str:
    env = os.environ if env is None else env
    explicit = env.get("JAWNOS_VIDEO_SOCKET")
    if explicit:
        return explicit
    xdg = env.get("XDG_STATE_HOME")
    if xdg:
        return os.path.join(xdg, "jawnos", "video", "video.sock")
    home = env.get("HOME")
    if home:
        return os.path.join(home, ".local", "state", "jawnos", "video", "video.sock")
    return os.path.join(".president", "video.sock")


def engine_command(request: Dict[str, Any], path: Optional[str] = None,
                   timeout: float = 5.0) -> Dict[str, Any]:
    path = path or engine_socket_path()
    try:
        stream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stream.settimeout(timeout)
        stream.connect(path)
    except OSError as error:
        return {"ok": False, "error": "the video engine is not running (%s)" % error}
    try:
        stream.sendall((json.dumps(request, separators=(",", ":")) + "\n").encode("utf-8"))
        chunks = []
        while True:
            chunk = stream.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
            if b"\n" in chunk:
                break
    except OSError as error:
        return {"ok": False, "error": "the video engine did not answer (%s)" % error}
    finally:
        try:
            stream.close()
        except OSError:
            pass
    line = b"".join(chunks).split(b"\n", 1)[0]
    if not line:
        return {"ok": False, "error": "the video engine answered nothing"}
    try:
        reply = json.loads(line.decode("utf-8"))
    except ValueError:
        return {"ok": False, "error": "the video engine answered a non-JSON line"}
    return reply if isinstance(reply, dict) else {"ok": False, "error": "the video engine answered a non-object"}


def stream_port(status: Dict[str, Any]) -> int:
    sinks = status.get("sinks") if isinstance(status, dict) else None
    if not isinstance(sinks, list):
        return 0
    for sink in sinks:
        if not isinstance(sink, dict) or sink.get("name") != "stream":
            continue
        try:
            port = int(sink.get("port") or 0)
        except (TypeError, ValueError):
            port = 0
        if 0 < port < 65536:
            return port
    return 0


def test_plan() -> Dict[str, Any]:
    return {
        "source": {"kind": "test", "width": 1280, "height": 720, "fps": 24, "frames": 1000000},
        "mux_audio": False,
        "sinks": [{"kind": "stream", "port": 0, "format": "fmp4"}],
    }


def start_test_pattern(path: Optional[str] = None) -> Dict[str, Any]:
    planned = engine_command({"cmd": "video", "action": "plan", "plan": test_plan()}, path)
    if not planned.get("ok"):
        return {"ok": False, "error": "the test plan was refused: %s" % planned.get("error", "unknown")}
    started = engine_command({"cmd": "video", "action": "start"}, path)
    if not started.get("ok"):
        return {"ok": False, "error": "the test pattern did not start: %s" % started.get("error", "unknown")}
    for _attempt in range(100):
        status = engine_command({"cmd": "video", "action": "status"}, path)
        port = stream_port(status)
        if port:
            return {"ok": True, "port": port}
        import time
        time.sleep(0.1)
    return {"ok": False, "error": "the test pattern never bound a stream sink"}


def pipeline(port: int):
    """Return (pipeline, sink) for the engine's H.264 fMP4 loopback stream."""
    import gi
    gi.require_version("Gst", "1.0")
    gi.require_version("GstVideo", "1.0")
    from gi.repository import Gst, GstVideo  # noqa: F401 - registers the overlay
    Gst.init(None)
    pipe = Gst.Pipeline.new("native-video")
    src = Gst.ElementFactory.make("tcpclientsrc", "source")
    demux = Gst.ElementFactory.make("qtdemux", "demux")
    queue = Gst.ElementFactory.make("queue", "video-queue")
    parser = Gst.ElementFactory.make("h264parse", "parser")
    decoder = Gst.ElementFactory.make("avdec_h264", "decoder")
    convert = Gst.ElementFactory.make("videoconvert", "convert")
    sink = Gst.ElementFactory.make("xvimagesink", "sink")
    for element in (src, demux, queue, parser, decoder, convert, sink):
        if element is None:
            raise RuntimeError("GStreamer is missing an element")
        pipe.add(element)
    src.set_property("host", "127.0.0.1")
    src.set_property("port", int(port))
    sink.set_property("force-aspect-ratio", True)
    sink.set_property("handle-events", False)
    sink.set_property("handle-expose", True)
    sink.set_property("sync", False)
    src.link(demux)
    queue.link(parser)
    parser.link(decoder)
    decoder.link(convert)
    convert.link(sink)

    def on_pad_added(_demux, pad):
        name = pad.get_name() or ""
        caps = pad.get_current_caps() or pad.query_caps(None)
        structure = caps.get_structure(0) if caps and caps.get_size() else None
        cap_name = structure.get_name() if structure else ""
        if name.startswith("video") or cap_name.startswith("video/"):
            pad.link(queue.get_static_pad("sink"))

    demux.connect("pad-added", on_pad_added)
    return pipe, sink


def available() -> bool:
    """True when this shell can host a native picture on this display."""
    if os.environ.get("JAWN_VIDEO_NATIVE", "").strip().lower() not in ("1", "true", "yes", "on"):
        return False
    if (os.environ.get("XDG_SESSION_TYPE") or "").strip().lower() == "wayland":
        # xvimagesink is X11; a Wayland sink is a later step.
        return False
    try:
        import gi
        gi.require_version("Gst", "1.0")
        gi.require_version("GstVideo", "1.0")
        from gi.repository import Gst  # noqa: F401
        import PySide6.QtWidgets  # noqa: F401
        return True
    except Exception:
        return False


# --------------------------------------------------------------------------
# The window
# --------------------------------------------------------------------------

class NativeVideoHost:
    """One native picture window for one shell view."""

    def __init__(self, view: Any):
        self.view = view
        self.window = None
        self.pipeline = None
        self.sink = None
        self.port = 0
        self.rect: Tuple[int, int, int, int] = (0, 0, 1, 1)
        self.behind = False
        self.timer = None
        self.page_translucent = False

    def _ensure_window(self):
        if self.window is not None:
            return
        from PySide6.QtCore import Qt
        from PySide6.QtWidgets import QWidget

        window = QWidget()
        window.setWindowFlags(Qt.WindowType.Window | Qt.WindowType.FramelessWindowHint
                              | Qt.WindowType.WindowDoesNotAcceptFocus)
        window.setAttribute(Qt.WidgetAttribute.WA_NativeWindow)
        window.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
        window.setAttribute(Qt.WidgetAttribute.WA_NoSystemBackground)
        window.setStyleSheet("background: #000;")
        self.window = window

    def _set_page_translucent(self, on: bool):
        if not self.view or self.page_translucent == on:
            return
        try:
            from PySide6.QtCore import Qt
            from PySide6.QtGui import QColor
            self.view.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, on)
            self.view.page().setBackgroundColor(QColor(0, 0, 0, 0) if on else QColor(255, 255, 255))
            self.page_translucent = on
        except Exception:
            pass

    def _stack(self):
        if self.window is None:
            return
        try:
            if self.behind:
                self.window.stackUnder(self.view)
            else:
                self.window.raise_()
        except Exception:
            pass

    def move(self, rect: Tuple[int, int, int, int]):
        self.rect = rect
        if self.window is not None:
            self.window.setGeometry(*rect)

    def show(self, port: int, rect: Tuple[int, int, int, int], behind: bool,
             start_test: bool = False) -> Dict[str, Any]:
        self._ensure_window()
        if start_test or not port:
            started = start_test_pattern()
            if not started.get("ok"):
                return started
            port = int(started["port"])
        self.move(rect)
        self.behind = bool(behind)
        self._set_page_translucent(self.behind)
        if port != self.port or self.pipeline is None:
            self.stop_pipeline()
            try:
                pipe, sink = pipeline(int(port))
            except Exception as error:  # noqa: BLE001 - the bridge answers one line
                return {"ok": False, "error": "the native pipeline did not build (%s)" % error}
            self.pipeline = pipe
            self.sink = sink
            self.port = int(port)
            self.window.show()
            try:
                from PySide6.QtWidgets import QApplication
                QApplication.processEvents()
            except Exception:
                pass
            self._set_handle()
            self.pipeline.set_state(_gst_state("PLAYING"))
            self._start_timer()
        self._stack()
        return {"ok": True, "port": self.port, "behind": self.behind}

    def _set_handle(self):
        try:
            gi = __import__("gi")
            gi.require_version("GstVideo", "1.0")
            from gi.repository import GstVideo
            try:
                GstVideo.VideoOverlay.set_window_handle(self.sink, int(self.window.winId()))
            except AttributeError:
                # Some PyGObject builds expose the interface method only on the
                # element instance, not the type object.
                self.sink.set_window_handle(int(self.window.winId()))
        except Exception as error:  # noqa: BLE001
            raise RuntimeError("the GStreamer sink could not take the window: %s" % error)

    def _start_timer(self):
        if self.timer is not None or self.pipeline is None:
            return
        from PySide6.QtCore import QTimer
        self.timer = QTimer(self.window)
        self.timer.timeout.connect(self._poll_bus)
        self.timer.start(250)

    def _poll_bus(self):
        if self.pipeline is None:
            return
        try:
            bus = self.pipeline.get_bus()
            message = bus.pop_filtered(_gst_message_errors())
            while message is not None:
                if message.type == _gst_message_error():
                    error, _debug = message.parse_error()
                    self.stop_pipeline()
                    break
                message = bus.pop_filtered(_gst_message_errors())
        except Exception:
            pass

    def set_behind(self, behind: bool):
        self.behind = bool(behind)
        self._set_page_translucent(self.behind)
        self._stack()

    def hide(self):
        self.stop_pipeline()
        if self.window is not None:
            self.window.hide()
        self._set_page_translucent(False)

    def stop_pipeline(self):
        if self.timer is not None:
            try:
                self.timer.stop()
            except Exception:
                pass
            self.timer = None
        if self.pipeline is not None:
            try:
                self.pipeline.set_state(_gst_state("NULL"))
            except Exception:
                pass
        self.pipeline = None
        self.sink = None
        self.port = 0

    def close(self):
        self.hide()
        if self.window is not None:
            try:
                self.window.deleteLater()
            except Exception:
                pass
            self.window = None


def _gst_state(name):
    from gi.repository import Gst
    return getattr(Gst.State, name)


def _gst_message_errors():
    from gi.repository import Gst
    return Gst.MessageType.ERROR | Gst.MessageType.EOS


def _gst_message_error():
    from gi.repository import Gst
    return Gst.MessageType.ERROR
