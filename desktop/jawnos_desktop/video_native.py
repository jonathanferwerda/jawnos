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
import math
import os
import re
import socket
import stat
import sys
import time
from typing import Any, Dict, Optional, Tuple


# --------------------------------------------------------------------------
# Pure helpers (testable without Qt or GStreamer)
# --------------------------------------------------------------------------

# Hardware H.264 decoders in the order a desktop tries them, then the portable
# software element. ``avdec_h264`` stays last: it is the fallback that plays on
# a machine with no VA-API/QSV/NVENC device, so it is never removed.
H264_DECODERS = ("vah264dec", "vaapih264dec", "qsvh264dec", "nvh264dec", "avdec_h264")
SOFTWARE_DECODER = "avdec_h264"

# The X overlay is the cheapest path. If it will not take the window handle (or
# a driver/build refuses it), try OpenGL, then an appsink painted into the same
# QWidget so the picture still stays outside WebEngine.
SINK_CANDIDATES = ("xvimagesink", "glimagesink", "appsink")
DEFAULT_SINK = "xvimagesink"


def sink_candidates():
    """The video sinks this host tries, cheapest first."""
    return list(SINK_CANDIDATES)


def choose_sink(find=None):
    """Name the first installed video sink, or None when none is installed."""
    if find is None:
        def find(name):
            from gi.repository import Gst
            return Gst.ElementFactory.find(name)
    for name in SINK_CANDIDATES:
        try:
            if find(name) is not None:
                return name
        except Exception:
            continue
    return None


def next_sink(start, find=None):
    """The next installed sink after ``start``, or None at the end."""
    if find is None:
        def find(name):
            from gi.repository import Gst
            return Gst.ElementFactory.find(name)
    try:
        after = SINK_CANDIDATES.index(start) + 1
    except ValueError:
        after = 0
    for name in SINK_CANDIDATES[after:]:
        try:
            if find(name) is not None:
                return name
        except Exception:
            continue
    return None


def sink_name_of(sink):
    """The factory name of a built sink, or '' for a fake/unknown element."""
    try:
        return str(sink.get_factory().get_name() or "")
    except Exception:
        return ""


def native_debug_enabled(env=None):
    """True only when the operator asked for native/handle diagnostics."""
    env = os.environ if env is None else env
    for key in ("JAWNOS_VIDEO_NATIVE_DEBUG", "JAWNOS_QT_DEBUG"):
        if str(env.get(key, "")).strip().lower() in ("1", "true", "yes", "on"):
            return True
    return False


class WindowHandleError(RuntimeError):
    """The sink refused the native X window handle."""

# Opaque ground used when the page's own background cannot be read. Restoring
# this on the way out of behind mode is better than leaving the page
# transparent over whatever Chromium paints next.
DEFAULT_PAGE_BACKGROUND = (0, 0, 0, 255)

# Caption text is a page-provided string, so it is bounded before it reaches a
# QPainter. A missing/nonsense font size falls back to a fraction of the
# supplied rect height, then clamps to a readable range.
CAPTION_TEXT_MAX = 4000
CAPTION_FONT_MIN = 12
CAPTION_FONT_MAX = 96
CAPTION_FONT_RATIO = 0.075
CAPTION_FONT_FALLBACK = 28


def caption_text(value: Any) -> Optional[str]:
    """Validated caption text; ``""`` means hide; ``None`` is a bad shape."""
    if not isinstance(value, str):
        return None
    if len(value) > CAPTION_TEXT_MAX:
        value = value[:CAPTION_TEXT_MAX]
    return value if value.strip() else ""


def caption_font_px(value: Any, height: Any = 0) -> float:
    """A readable pixel size from ``font_px`` or the rect height."""
    try:
        size = float(value)
    except (TypeError, ValueError):
        size = 0.0
    if not math.isfinite(size) or size <= 0:
        try:
            tall = float(height)
        except (TypeError, ValueError):
            tall = 0.0
        size = tall * CAPTION_FONT_RATIO if tall > 0 else float(CAPTION_FONT_FALLBACK)
    return float(max(CAPTION_FONT_MIN, min(CAPTION_FONT_MAX, size)))


def decoder_candidates():
    """The H.264 decoders this shell tries, hardware before software."""
    return list(H264_DECODERS)


def choose_decoder(find=None):
    """Name the first installed H.264 decoder, or None when none is installed.

    ``find`` has the shape of ``Gst.ElementFactory.find`` so the policy is a
    pure function a test can pin without GStreamer. A factory that raises (a
    plugin scan can on a broken install) is treated as absent, not fatal.
    """
    if find is None:
        def find(name):
            from gi.repository import Gst
            return Gst.ElementFactory.find(name)
    for name in H264_DECODERS:
        try:
            if find(name) is not None:
                return name
        except Exception:
            continue
    return None


def fallback_chain(start, find=None):
    """Installed decoders to try after ``start``, in order, ending in software.

    The list is finite and each candidate appears once, so a runtime caller can
    pop one per rebuild and stop at ``avdec_h264``. Candidates whose factory is
    not installed are skipped; an unknown ``start`` yields every installed
    candidate, and a machine with no software element can end the chain early.
    """
    if find is None:
        def find(name):
            from gi.repository import Gst
            return Gst.ElementFactory.find(name)
    try:
        after = H264_DECODERS.index(start) + 1
    except ValueError:
        after = 0
    chain = []
    for name in H264_DECODERS[after:]:
        try:
            if find(name) is not None:
                chain.append(name)
        except Exception:
            continue
    return chain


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


# The native run's capability is a file the Music route owns. The page can name
# any port it likes, but the shell only dials the port in a record whose token
# it was given and whose syntax, path, owner, expiry and route check out.
NATIVE_RECORD_ROUTE = "/manager/music/video/mse"
NATIVE_TOKEN_RE = re.compile(r"\A[A-Za-z0-9_-]{32,64}\Z")


def native_record_dir(home: Optional[str] = None) -> str:
    """The route-owned record directory under the *shell user's* home."""
    base = home if home is not None else os.path.expanduser("~")
    return os.path.join(base, ".president", "music_native")


def native_record_path(token: str, home: Optional[str] = None) -> str:
    return os.path.join(native_record_dir(home), "%s.json" % token)


def test_pattern_allowed(env: Optional[Dict[str, str]] = None) -> bool:
    """Whether ``test:true`` may start an unauthenticated debug pattern."""
    env = os.environ if env is None else env
    value = str(env.get("JAWNOS_VIDEO_NATIVE_TEST", "")).strip().lower()
    return value in ("1", "true", "yes", "on")


def _read_regular_file(path: str) -> Optional[bytes]:
    """Read a regular, non-symlink file; anything else is ``None``."""
    try:
        before = os.lstat(path)
    except OSError:
        return None
    if stat.S_ISLNK(before.st_mode) or not stat.S_ISREG(before.st_mode):
        return None
    flags = os.O_RDONLY
    flags |= getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return None
    try:
        after = os.fstat(fd)
        if not stat.S_ISREG(after.st_mode) or after.st_ino != before.st_ino:
            return None
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)
    except OSError:
        return None
    finally:
        try:
            os.close(fd)
        except OSError:
            pass


def read_native_record(token: Any, now: Optional[float] = None,
                       home: Optional[str] = None) -> Optional[Dict[str, Any]]:
    """Return the validated record for ``token``, or ``None``.

    Fail closed on every malformed shape: a token that is not exactly the
    route's alphabet/length, a traversal attempt, a symlinked directory or
    file, an unreadable or malformed record, a mismatched version or route, an
    invalid port/stream, or an expired ``exp``. The record's ``port`` and
    ``stream`` are the ones the shell must use; the page's are only a request.
    """
    if not isinstance(token, str) or not NATIVE_TOKEN_RE.match(token):
        return None
    if os.path.basename(token) != token or "/" in token or "\\" in token:
        return None
    directory = native_record_dir(home)
    try:
        dst = os.lstat(directory)
    except OSError:
        return None
    if stat.S_ISLNK(dst.st_mode) or not stat.S_ISDIR(dst.st_mode):
        return None
    raw = _read_regular_file(native_record_path(token, home))
    if raw is None:
        return None
    try:
        record = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return None
    if (not isinstance(record, dict) or isinstance(record.get("v"), bool)
            or record.get("v") != 1):
        return None
    if record.get("route") != NATIVE_RECORD_ROUTE:
        return None
    port = record.get("port")
    if isinstance(port, bool) or not isinstance(port, int) or not 0 < port < 65536:
        return None
    stream = record.get("stream")
    if not isinstance(stream, str) or not stream or len(stream) > 256:
        return None
    exp = record.get("exp")
    if isinstance(exp, bool) or not isinstance(exp, (int, float)):
        return None
    when = time.time() if now is None else float(now)
    if float(exp) < when:
        return None
    return {
        "v": 1,
        "port": port,
        "stream": stream,
        "exp": float(exp),
        "route": record["route"],
        "token": token,
    }


def pin_native_state(state: Dict[str, Any], record: Dict[str, Any]) -> None:
    state["native_token"] = record["token"]
    state["native_port"] = record["port"]
    state["native_stream"] = record["stream"]
    state.pop("native_test", None)


def unpin_native_state(state: Dict[str, Any]) -> None:
    for key in ("native_token", "native_port", "native_stream", "native_test"):
        state.pop(key, None)


def authorize_native_request(message: Dict[str, Any], state: Dict[str, Any],
                             now: Optional[float] = None,
                             home: Optional[str] = None,
                             env: Optional[Dict[str, str]] = None
                             ) -> Tuple[Optional[Dict[str, Any]], Optional[Dict[str, Any]]]:
    """Validate one ``video_native`` message without touching a host.

    Returns ``(request, None)`` when the op may proceed, or ``(None, reply)``
    with the bridge-shaped refusal. ``show`` uses the record's port and stream
    and requires the page's request to match them; ``rect``/``behind``/``hide``/
    ``caption`` additionally require the token already pinned for this view.
    A tokenless ``test:true`` is allowed only with the separate debug switch;
    a caption always names the pinned token, so test mode cannot carry one.
    """
    unauthorized = {"ok": False, "error": "not authorized"}
    if not isinstance(message, dict):
        return None, {"ok": False, "error": "bad op"}
    op = message.get("op")
    if op not in ("show", "rect", "behind", "hide", "caption", "pause", "resume"):
        return None, {"ok": False, "error": "bad op"}
    test_mode = bool(message.get("test"))
    if test_mode and not test_pattern_allowed(env):
        return None, unauthorized
    if op == "caption" and test_mode:
        # A caption always names the pinned route token; the debug pattern has
        # no token to pin, so it cannot carry captions.
        return None, unauthorized
    record = None
    if not test_mode:
        record = read_native_record(message.get("token"), now=now, home=home)
        if record is None:
            return None, unauthorized
    token = record["token"] if record else ""
    record_port = record["port"] if record else 0
    record_stream = record["stream"] if record else ""
    if op == "show":
        if not test_mode:
            try:
                requested_port = int(message.get("port") or 0)
            except (TypeError, ValueError):
                requested_port = -1
            requested_stream = str(message.get("stream") or "")
            if requested_port != record_port or requested_stream != record_stream:
                return None, unauthorized
        rebuild = state.get("native_stream") is not None and (
            state.get("native_token") != token
            or state.get("native_port") != record_port
            or state.get("native_stream") != record_stream)
        return {
            "op": op,
            "test": test_mode,
            "record": record,
            "rebuild": bool(rebuild),
            "port": record_port,
            "stream": record_stream,
        }, None
    if test_mode:
        if not state.get("native_test"):
            return None, unauthorized
    else:
        if state.get("native_token") != token:
            return None, unauthorized
        if message.get("port") is not None:
            try:
                stated_port = int(message.get("port") or 0)
            except (TypeError, ValueError):
                stated_port = -1
            if stated_port != record_port:
                return None, unauthorized
        if message.get("stream") is not None:
            if str(message.get("stream") or "") != record_stream:
                return None, unauthorized
    return {
        "op": op,
        "test": test_mode,
        "record": record,
        "rebuild": False,
        "port": record_port,
        "stream": record_stream,
    }, None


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


def _set_property(element, name, value):
    """Set a property only when the element actually has it."""
    try:
        if element.find_property(name) is not None:
            element.set_property(name, value)
    except Exception:
        pass


def pipeline(port: int, decoder_name: Optional[str] = None,
             sink_name: Optional[str] = None):
    """Return (pipeline, sink, decoder) for the engine's H.264 fMP4 stream.

    ``decoder_name`` forces a candidate for a runtime fallback; without it the
    first installed decoder in ``H264_DECODERS`` is chosen. ``sink_name``
    selects the video sink (xvimagesink, glimagesink or appsink); without it the
    first installed candidate is used.
    """
    import gi
    gi.require_version("Gst", "1.0")
    gi.require_version("GstVideo", "1.0")
    from gi.repository import Gst, GstVideo  # noqa: F401 - registers the overlay
    Gst.init(None)
    decoder_name = decoder_name or choose_decoder()
    if decoder_name is None:
        raise RuntimeError(
            "no H.264 decoder is installed (tried %s)" % ", ".join(decoder_candidates()))
    sink_name = sink_name or choose_sink()
    if sink_name is None:
        raise RuntimeError(
            "no video sink is installed (tried %s)" % ", ".join(sink_candidates()))
    print("video_native: decoding H.264 with %s" % decoder_name, file=sys.stderr)
    print("video_native: painting into %s" % sink_name, file=sys.stderr)
    pipe = Gst.Pipeline.new("native-video")
    src = Gst.ElementFactory.make("tcpclientsrc", "source")
    demux = Gst.ElementFactory.make("qtdemux", "demux")
    queue = Gst.ElementFactory.make("queue", "video-queue")
    parser = Gst.ElementFactory.make("h264parse", "parser")
    decoder = Gst.ElementFactory.make(decoder_name, "decoder")
    convert = Gst.ElementFactory.make("videoconvert", "convert")
    sink = Gst.ElementFactory.make(sink_name, "sink")
    for element in (src, demux, queue, parser, decoder, convert, sink):
        if element is None:
            raise RuntimeError("GStreamer is missing an element")
        pipe.add(element)
    src.set_property("host", "127.0.0.1")
    src.set_property("port", int(port))
    if sink_name == "appsink":
        _set_property(sink, "emit-signals", True)
        _set_property(sink, "max-buffers", 2)
        _set_property(sink, "drop", True)
        _set_property(sink, "sync", False)
        try:
            sink.set_property("caps", Gst.Caps.from_string("video/x-raw,format=RGBA"))
        except Exception:
            pass
    else:
        _set_property(sink, "force-aspect-ratio", True)
        _set_property(sink, "handle-events", False)
        _set_property(sink, "handle-expose", True)
        _set_property(sink, "sync", False)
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
    return pipe, sink, decoder_name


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

    # How long a deferred start waits for the compositor to expose the window
    # (10 ms x 50 = 0.5 s) before attaching the handle anyway; an offscreen or
    # slow compositor must not leave the picture black forever.
    EXPOSE_ATTEMPTS = 50
    EXPOSE_INTERVAL_MS = 10
    # show() waits this long for the deferred starter to report a real result.
    # A start that has not reached PLAYING by then is a failure, not a black
    # window the page believes is live.
    START_WAIT_MS = 2000
    # set_state(PLAYING) may return ASYNC. Poll get_state until the pipeline
    # actually reports PLAYING (or the same 2 s show deadline expires).
    PLAY_POLL_MS = 10

    def __init__(self, view: Any):
        self.view = view
        self.window = None
        self.pipeline = None
        self.sink = None
        self.sink_name = ""
        self.decoder = ""
        self.port = 0
        self.rect: Tuple[int, int, int, int] = (0, 0, 1, 1)
        self.behind = False
        self.timer = None
        self.page_translucent = False
        self.playing = False
        # A start is queued one event-loop turn after ``show`` so Qt maps the
        # window before GStreamer takes its X id. ``_generation`` makes a
        # deferred start stale when hide/close/a new port supersedes it.
        self._generation = 0
        self._shown = False
        self._translucent_before = False
        self._page_background_before = None
        # Decoders still available after the one in use, and a guard so one
        # runtime failure cannot start a second fallback pass.
        self.fallback_chain = []
        self._fallback_busy = False
        # The deferred starter writes the real outcome here; show() waits for
        # it (bounded) instead of replying ok before a picture exists. The
        # result is tagged with the show identity so a failure from a
        # superseded start (or a dead page) is never delivered.
        self._start_result: Optional[Dict[str, Any]] = None
        self._start_result_show = None
        self._start_show_id = 0
        # One id per user-visible show. hide() advances it, so a start that was
        # waiting when the page hid (or asked for a new show) returns quietly
        # instead of firing musicNativeVideoFailed at the new state.
        self._show_seq = 0
        self._show_deadline = 0.0
        # The caption is a separate top-level window above both the page and
        # the native picture; it is created only when a live caption arrives.
        self.caption = None
        # The appsink fallback paints into this window on the GUI thread.
        self._frame_signal = None

    def _ensure_window(self):
        if self.window is not None:
            return
        from PySide6.QtCore import QObject, Qt, Signal
        from PySide6.QtGui import QPainter
        from PySide6.QtWidgets import QWidget

        class VideoWindow(QWidget):
            """The black top-level window; appsink paints a frame into it."""

            def paintEvent(self, event):
                image = getattr(self, "frame_image", None)
                if image is not None and not image.isNull():
                    painter = QPainter(self)
                    try:
                        painter.drawImage(self.rect(), image)
                    finally:
                        painter.end()
                    return
                super().paintEvent(event)

        class FrameSignal(QObject):
            ready = Signal()

        window = VideoWindow()
        window.frame_image = None
        window.setWindowFlags(Qt.WindowType.Window | Qt.WindowType.FramelessWindowHint
                              | Qt.WindowType.WindowDoesNotAcceptFocus)
        window.setAttribute(Qt.WidgetAttribute.WA_NativeWindow)
        window.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
        window.setAttribute(Qt.WidgetAttribute.WA_NoSystemBackground)
        window.setStyleSheet("background: #000;")
        self._frame_signal = FrameSignal(window)
        self._frame_signal.ready.connect(window.update)
        self.window = window

    def _set_page_translucent(self, on: bool):
        """Reveal the page's ground behind the picture, then put it back.

        Behind mode needs the page and its widget transparent so the native
        window shows through the hole the page leaves. The page's previous
        background is remembered and restored on the way out: forcing white
        flashed a bright rectangle over the black shell for a frame.
        """
        if self.view is None or self.page_translucent == on:
            return
        try:
            from PySide6.QtCore import Qt
            from PySide6.QtGui import QColor
        except Exception:
            return
        page = None
        try:
            page = self.view.page()
        except Exception:
            page = None
        try:
            if on:
                try:
                    self._translucent_before = bool(
                        self.view.testAttribute(Qt.WidgetAttribute.WA_TranslucentBackground))
                except Exception:
                    self._translucent_before = False
                self._page_background_before = None
                if page is not None:
                    try:
                        self._page_background_before = page.backgroundColor()
                    except Exception:
                        self._page_background_before = None
                if self._page_background_before is None:
                    # The previous ground could not be read; never leave the
                    # page transparent when behind mode ends.
                    self._page_background_before = QColor(*DEFAULT_PAGE_BACKGROUND)
                self.view.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
                self.page_translucent = True
                if page is not None:
                    page.setBackgroundColor(QColor(0, 0, 0, 0))
            else:
                self.view.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground,
                                       bool(self._translucent_before))
                if page is not None and self._page_background_before is not None:
                    page.setBackgroundColor(self._page_background_before)
                self._page_background_before = None
                self.page_translucent = False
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

    def _ensure_caption_window(self):
        if self.caption is not None:
            return self.caption
        from PySide6.QtCore import Qt
        from PySide6.QtGui import QColor, QFont, QPainter, QPen
        from PySide6.QtWidgets import QWidget

        class CaptionWindow(QWidget):
            """A transparent, always-on-top strip that paints wrapped text."""

            def paintEvent(self, _event):
                text = getattr(self, "caption_text", "")
                font_px = getattr(self, "caption_font_px", CAPTION_FONT_FALLBACK)
                painter = QPainter(self)
                try:
                    painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)
                    painter.setRenderHint(QPainter.RenderHint.TextAntialiasing, True)
                    font = QFont()
                    font.setStyleHint(QFont.StyleHint.SansSerif)
                    font.setPixelSize(max(1, int(font_px)))
                    font.setBold(True)
                    painter.setFont(font)
                    flags = (Qt.AlignmentFlag.AlignHCenter
                             | Qt.AlignmentFlag.AlignVCenter
                             | Qt.TextFlag.TextWordWrap)
                    area = self.rect().adjusted(6, 4, -6, -4)
                    painter.setPen(QPen(QColor(0, 0, 0, 235)))
                    for dx, dy in ((-2, 0), (2, 0), (0, -2), (0, 2),
                                   (-1, -1), (1, 1), (-1, 1), (1, -1)):
                        painter.drawText(area.translated(dx, dy), flags, text)
                    painter.setPen(QPen(QColor(255, 255, 255, 255)))
                    painter.drawText(area, flags, text)
                finally:
                    painter.end()

        window = CaptionWindow()
        window.setWindowFlags(
            Qt.WindowType.Window
            | Qt.WindowType.FramelessWindowHint
            | Qt.WindowType.WindowStaysOnTopHint
            | Qt.WindowType.WindowDoesNotAcceptFocus
            | Qt.WindowType.WindowTransparentForInput)
        window.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground)
        window.setAttribute(Qt.WidgetAttribute.WA_NoSystemBackground)
        window.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
        window.setAttribute(Qt.WidgetAttribute.WA_ShowWithoutActivating)
        window.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        window.setStyleSheet("background: transparent;")
        self.caption = window
        return window

    def set_caption(self, text: str, rect: Tuple[int, int, int, int],
                    font_px: float = CAPTION_FONT_FALLBACK) -> Dict[str, Any]:
        """Draw this caption over a live picture; ``""`` hides it."""
        if not (self._shown and self.pipeline is not None and self.port):
            return {"ok": False, "error": "not showing"}
        if not text.strip():
            self.hide_caption()
            return {"ok": True}
        try:
            window = self._ensure_caption_window()
            window.caption_text = text
            window.caption_font_px = float(font_px)
            window.setGeometry(*rect)
            window.show()
            window.raise_()
            window.update()
        except Exception as error:  # noqa: BLE001 - the bridge answers one line
            return {"ok": False,
                    "error": "the caption window did not open (%s)" % error}
        return {"ok": True}

    def hide_caption(self):
        if self.caption is not None:
            try:
                self.caption.hide()
            except Exception:
                pass

    def _destroy_caption(self):
        window = self.caption
        self.caption = None
        if window is not None:
            try:
                window.deleteLater()
            except Exception:
                pass

    def move(self, rect: Tuple[int, int, int, int]):
        self.rect = rect
        if self.window is not None:
            self.window.setGeometry(*rect)

    def show(self, port: int, rect: Tuple[int, int, int, int], behind: bool,
             start_test: bool = False) -> Dict[str, Any]:
        """Show the picture and start decoding once Qt has mapped the window.

        The sink can only take the X window after the top-level window is
        mapped/exposed, so the handle and PLAYING are deferred one event-loop
        turn (and polled briefly if the compositor is slow). show() then waits
        for that starter's real outcome, including a pipeline that only reports
        ASYNC from set_state: a deferred start is never reported as ok before
        the pipeline is actually PLAYING. A repeated show with the same port
        only restacks; a new port rebuilds the pipeline and invalidates any
        start that was still waiting.
        """
        self._ensure_window()
        if start_test:
            started = start_test_pattern()
            if not started.get("ok"):
                return started
            port = int(started["port"])
        elif not port:
            # A missing port is a caller bug, not an invitation to put a test
            # pattern on screen. Only an explicit test:true may do that.
            return {"ok": False, "error": "missing port"}
        try:
            port = int(port)
        except (TypeError, ValueError):
            return {"ok": False, "error": "bad port"}
        self.move(rect)
        self.behind = bool(behind)
        self._set_page_translucent(self.behind)
        show_id = self._show_seq
        if self._shown and self.pipeline is not None and self.port == port:
            self._stack()
            if self.playing:
                return self._reply()
            started = self._await_start(show_id)
            if started.get("superseded"):
                return started
            if not started.get("ok"):
                self.hide()
                return started
            return self._reply()
        self.stop_pipeline()
        # A new user show starts from the preferred sink; a fallback sink is
        # only kept within one run (decoder retry) or across its own rotation.
        self.sink_name = ""
        # This is a new user-visible show. Its identity makes any older
        # waiter a superseded one and gives the page a stale-id to ignore.
        self._show_seq += 1
        show_id = self._show_seq
        self._show_deadline = time.monotonic() + self.START_WAIT_MS / 1000.0
        failure = self._build(port)
        if failure is not None:
            self._set_page_translucent(False)
            self._shown = False
            if self.window is not None:
                try:
                    self.window.hide()
                except Exception:
                    pass
            self._start_result = failure
            self._start_result_show = show_id
            return failure
        started = self._await_start(show_id)
        if started.get("superseded"):
            # A hide or a newer show owns the window/page state now. Do not
            # hide it, restore translucency, or notify the page.
            return started
        if not started.get("ok"):
            # The starter already stopped/hid/restored when it failed; hide is
            # idempotent and makes the invariant hold even for a timed-out or
            # injected result.
            self.hide()
            return started
        return self._reply()

    def _build(self, port: int, decoder_name: Optional[str] = None,
               sink_name: Optional[str] = None):
        """Build, show and start a pipeline, replacing any current one.

        Returns None on success or the bridge-shaped error. It does not move
        the window or change the page translucency, so a runtime fallback keeps
        the rect, stacking and hole exactly as they were. ``sink_name`` keeps a
        decoder fallback on the sink that is already working.
        """
        sink_name = sink_name or self.sink_name or None
        try:
            pipe, sink, decoder = pipeline(port, decoder_name, sink_name)
        except Exception as error:  # noqa: BLE001 - the bridge answers one line
            return {"ok": False, "error": "the native pipeline did not build (%s)" % error}
        self.pipeline = pipe
        self.sink = sink
        self.sink_name = sink_name_of(sink) or sink_name or DEFAULT_SINK
        self.decoder = decoder
        self.fallback_chain = fallback_chain(decoder)
        self.port = int(port)
        if self.sink_name == "appsink":
            try:
                self.sink.connect("new-sample", self._on_appsink_sample)
            except Exception:
                pass
        self._generation += 1
        generation = self._generation
        self._start_show_id = self._show_seq
        self._start_result = None
        self._start_result_show = None
        self._shown = True
        self.window.show()
        self._stack()
        try:
            from PySide6.QtCore import QTimer
            QTimer.singleShot(0, lambda: self._start_when_mapped(generation))
        except Exception:
            # No event loop (a headless probe): attach immediately rather than
            # never, so the failure names the sink instead of hanging.
            self._start_when_mapped(generation)
        return None

    def _on_appsink_sample(self, sink):
        """Copy one appsink RGBA frame into the window and repaint it.

        The callback runs on GStreamer's streaming thread. The QImage is made
        once per frame and handed to the GUI thread through a queued Qt signal;
        no QPainter touches the buffer from here.
        """
        try:
            gi = __import__("gi")
            gi.require_version("Gst", "1.0")
            gi.require_version("GstVideo", "1.0")
            from gi.repository import Gst, GstVideo
            from PySide6.QtGui import QImage
            sample = sink.emit("pull-sample")
            if sample is None:
                return Gst.FlowReturn.OK
            buffer = sample.get_buffer()
            caps = sample.get_caps()
            ok, info = GstVideo.VideoInfo.from_caps(caps)
            if not ok or buffer is None:
                return Gst.FlowReturn.OK
            mapped, mapinfo = buffer.map(Gst.MapFlags.READ)
            if not mapped:
                return Gst.FlowReturn.OK
            try:
                data = bytes(mapinfo.data)
            finally:
                buffer.unmap(mapinfo)
            image = QImage(data, info.width, info.height, info.stride[0],
                           QImage.Format.Format_RGBA8888).copy()
            if self.window is not None:
                self.window.frame_image = image
                if self._frame_signal is not None:
                    self._frame_signal.ready.emit()
            return Gst.FlowReturn.OK
        except Exception:
            return None

    def _result_for(self, show_id):
        if self._start_result is not None and self._start_result_show == show_id:
            return self._start_result
        return None

    def _superseded(self, show_id):
        return {"ok": False, "error": "superseded", "superseded": True,
                "id": show_id}

    def _await_start(self, show_id=None):
        """Wait, bounded, for this show's deferred starter to report itself.

        The starter runs on the next event-loop turn (and may retry exposure or
        wait for ASYNC to resolve), so a plain return from show() would claim a
        picture before GStreamer has taken the window. A nested event loop keeps
        the UI responsive while it waits. A hide or a newer show advances
        ``_show_seq``; this waiter then returns a quiet superseded result
        instead of hiding the new window or notifying the page.
        """
        if show_id is None:
            show_id = self._show_seq
        result = self._result_for(show_id)
        if result is not None:
            return result
        if show_id != self._show_seq:
            return self._superseded(show_id)
        try:
            from PySide6.QtWidgets import QApplication
            app = QApplication.instance()
        except Exception:
            app = None
        if app is None:
            return self._fail_page("the native picture did not start")
        try:
            from PySide6.QtCore import QEventLoop, QTimer
        except Exception:
            return self._fail_page("the native picture did not start")
        loop = QEventLoop()
        deadline = QTimer()
        deadline.setSingleShot(True)
        deadline.timeout.connect(loop.quit)
        poll = QTimer()
        poll.setInterval(10)

        def _done():
            if self._result_for(show_id) is not None or show_id != self._show_seq:
                loop.quit()

        poll.timeout.connect(_done)
        remaining_ms = max(1, int((self._show_deadline - time.monotonic()) * 1000))
        deadline.start(remaining_ms)
        poll.start()
        result = self._result_for(show_id)
        if result is None and show_id == self._show_seq:
            loop.exec()
        poll.stop()
        deadline.stop()
        result = self._result_for(show_id)
        if result is not None:
            return result
        if show_id != self._show_seq:
            return self._superseded(show_id)
        return self._fail_page("the native picture did not start in time")

    def _notify_page_failed(self, reason, show_id=None):
        """Tell the page the native picture is gone, with its show id."""
        try:
            page = self.view.page() if self.view is not None else None
        except Exception:
            page = None
        if page is None:
            return
        payload = {"ok": False, "error": str(reason),
                   "id": self._show_seq if show_id is None else show_id}
        script = ("window.musicNativeVideoFailed && "
                  "window.musicNativeVideoFailed(%s)" % json.dumps(payload))
        try:
            page.runJavaScript(script)
        except Exception:
            pass

    def _fail_page(self, reason):
        """Unrecoverable: stop, hide, restore the page ground, notify it."""
        show_id = self._start_show_id
        if show_id != self._show_seq:
            # A hide/reload/new show superseded this start. Its failure belongs
            # to a page state that no longer exists.
            return self._superseded(show_id)
        message = str(reason or "the native picture stopped")
        port = self.port
        decoder = self.decoder
        self.hide()
        result = {"ok": False, "error": message, "port": port,
                  "decoder": decoder, "id": show_id}
        self._start_result = result
        self._start_result_show = show_id
        self._notify_page_failed(message, show_id)
        return result

    def _runtime_failure(self, reason):
        """Retry the next installed decoder after a live pipeline failure.

        The chain is the finite ``fallback_chain`` built beside the decoder, so
        each candidate is tried at most once and the last one is
        ``avdec_h264``. If software itself fails, or no candidate builds, the
        picture stops and the page is told; the page is never told while a
        decoder remains to try.
        """
        if self._fallback_busy:
            return
        show_id = self._start_show_id
        if show_id != self._show_seq:
            return
        self._fallback_busy = True
        try:
            if self.pipeline is None or not self.port:
                return
            port = self.port
            current = self.decoder
            if current == SOFTWARE_DECODER or not self.fallback_chain:
                print("video_native: %s failed (%s); no fallback decoder left"
                      % (current or "the pipeline", reason), file=sys.stderr)
                self._fail_page(reason)
                return
            while self.fallback_chain and current != SOFTWARE_DECODER:
                if show_id != self._show_seq:
                    # A hide/new show owns the state now; abandon this pass
                    # without touching the new window or notifying the page.
                    return
                next_decoder = self.fallback_chain.pop(0)
                print("video_native: %s failed (%s); trying %s"
                      % (current, reason, next_decoder), file=sys.stderr)
                keep_caption = self._caption_visible()
                self.stop_pipeline()
                failure = self._build(port, next_decoder)
                if failure is None:
                    if keep_caption:
                        self._restore_caption(force=True)
                    print("video_native: now decoding H.264 with %s"
                          % next_decoder, file=sys.stderr)
                    return
                print("video_native: %s did not build (%s)"
                      % (next_decoder, failure.get("error", "unknown")), file=sys.stderr)
                current = next_decoder
                reason = failure.get("error", reason)
            print("video_native: no H.264 decoder could start; the picture is stopped",
                  file=sys.stderr)
            self._fail_page(reason)
        finally:
            self._fallback_busy = False

    def _reply(self) -> Dict[str, Any]:
        return {"ok": True, "port": self.port, "behind": self.behind,
                "decoder": self.decoder, "sink": self.sink_name,
                "playing": self.playing, "id": self._show_seq}

    def _exposed(self) -> bool:
        window = self.window
        if window is None:
            return False
        try:
            handle = window.windowHandle()
        except Exception:
            handle = None
        if handle is not None:
            try:
                return bool(handle.isExposed())
            except Exception:
                pass
        try:
            return bool(window.isVisible())
        except Exception:
            return False

    def _caption_visible(self):
        try:
            return bool(self.caption is not None and self.caption.isVisible())
        except Exception:
            return False

    def _restore_caption(self, force=False):
        if not force and not self._caption_visible():
            return
        if self.caption is None:
            return
        try:
            self.caption.show()
            self.caption.raise_()
            self.caption.update()
        except Exception:
            pass

    def _rotate_sink(self, reason):
        """Rebuild on the next sink after a handle refusal, keeping captions.

        The decoder is not consumed: this is a sink compatibility problem, not
        a codec one. The port, rect, stacking and a visible caption all stay.
        """
        port = self.port
        decoder = self.decoder
        keep_caption = self._caption_visible()
        current = self.sink_name or DEFAULT_SINK
        self.stop_pipeline()
        while True:
            candidate = next_sink(current)
            if candidate is None:
                return False
            print("video_native: %s refused the window (%s); trying %s"
                  % (current, reason, candidate), file=sys.stderr)
            failure = self._build(port, decoder, candidate)
            if failure is None:
                if keep_caption:
                    self._restore_caption(force=True)
                return True
            print("video_native: %s did not build (%s)"
                  % (candidate, failure.get("error", "unknown")), file=sys.stderr)
            current = candidate

    def _start_when_mapped(self, generation, attempt=0):
        """Attach the X window and go to actual PLAYING after Qt exposes it."""
        show_id = self._start_show_id
        if (generation != self._generation or show_id != self._show_seq
                or self.pipeline is None or self.window is None):
            return
        if not self._exposed() and attempt < self.EXPOSE_ATTEMPTS:
            try:
                from PySide6.QtCore import QTimer
                QTimer.singleShot(
                    self.EXPOSE_INTERVAL_MS,
                    lambda: self._start_when_mapped(generation, attempt + 1))
                return
            except Exception:
                pass
        try:
            if self.sink_name != "appsink":
                self._set_handle()
            state = self.pipeline.set_state(_gst_state("PLAYING"))
            if state == _gst_state_failure():
                raise RuntimeError("the pipeline refused PLAYING")
            # ASYNC is not success: PLAYING is proven by get_state below.
            self._watch_playing(generation, show_id)
        except WindowHandleError as error:
            print("video_native: the sink handle was refused (%s)" % error,
                  file=sys.stderr)
            if self._rotate_sink(str(error)):
                return
            self._fail_page(str(error))
            return
        except Exception as error:  # noqa: BLE001 - never raise into the Qt loop
            print("video_native: the picture did not start (%s)" % error, file=sys.stderr)
            self._runtime_failure(str(error))
            return

    def _playing_state(self):
        """'playing', 'pending' or 'failed' from the pipeline's own state."""
        if self.pipeline is None:
            return "failed"
        try:
            state, current, _pending = self.pipeline.get_state(0)
        except Exception:
            return "failed"
        if state == _gst_state_failure():
            return "failed"
        if current == _gst_state("PLAYING"):
            return "playing"
        return "pending"

    def _watch_playing(self, generation, show_id):
        """Poll until PLAYING is real; fail once the show deadline passes."""
        if (generation != self._generation or show_id != self._show_seq
                or self.pipeline is None):
            return
        status = self._playing_state()
        if status == "playing":
            self.playing = True
            self._start_timer()
            self._start_result = self._reply()
            self._start_result_show = show_id
            self._stack()
            return
        if status == "failed" or time.monotonic() >= self._show_deadline:
            print("video_native: the pipeline did not reach PLAYING", file=sys.stderr)
            self._runtime_failure("the pipeline did not reach PLAYING")
            return
        try:
            from PySide6.QtCore import QTimer
            from PySide6.QtWidgets import QApplication
            has_loop = QApplication.instance() is not None
        except Exception:
            has_loop = False
        if not has_loop:
            # No event loop can resolve ASYNC; fail now instead of lying.
            self._runtime_failure("the pipeline did not reach PLAYING")
            return
        QTimer.singleShot(
            self.PLAY_POLL_MS,
            lambda: self._watch_playing(generation, show_id))

    def _set_handle(self, overlay=None):
        """Give an overlay sink the X window, and fail only on a real refusal.

        PyGObject exposes ``GstVideo.VideoOverlay.set_window_handle`` without a
        return annotation: the C gboolean is invisible and the Python call
        returns ``None`` even when the sink accepted the handle. Treating
        ``None`` as false was the table blocker. An explicit ``False``/0 is a
        refusal; ``None`` means "the binding does not carry the result" and is
        accepted. Some builds expose the method only on the element instance,
        hence the AttributeError fallback. ``overlay`` is injectable for tests.
        """
        try:
            handle = int(self.window.winId())
            if handle <= 0:
                raise WindowHandleError("the native window has no X window id")
            if overlay is None:
                gi = __import__("gi")
                gi.require_version("GstVideo", "1.0")
                from gi.repository import GstVideo
                overlay = GstVideo.VideoOverlay
            try:
                accepted = overlay.set_window_handle(self.sink, handle)
            except AttributeError:
                # Some PyGObject builds expose the interface method only on the
                # element instance, not the type object.
                accepted = self.sink.set_window_handle(handle)
            if native_debug_enabled():
                platform = "?"
                try:
                    from PySide6.QtGui import QGuiApplication
                    platform = QGuiApplication.platformName() or "?"
                except Exception:
                    pass
                sys.stderr.write(
                    "video_native: handle sink=%s handle=%s winId=%s "
                    "exposed=%s platform=%s accepted=%r\n"
                    % (self.sink_name or sink_name_of(self.sink),
                       handle, self.window.winId(), self._exposed(),
                       platform, accepted))
            if accepted is not None and not accepted:
                raise WindowHandleError("the GStreamer sink rejected the window handle")
        except WindowHandleError:
            raise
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
                    self._runtime_failure(str(error))
                    break
                message = bus.pop_filtered(_gst_message_errors())
        except Exception:
            pass

    def set_behind(self, behind: bool) -> bool:
        """Stack above/below a live picture; never punch a hole on its own.

        ``behind`` changes the page's translucency only while a port-bearing
        pipeline is actually shown. A bare behind (before any show, or after a
        hide) is refused so the page cannot be left transparent with no native
        window behind it.
        """
        live = bool(self._shown and self.pipeline is not None and self.port)
        if behind and not live:
            self._set_page_translucent(False)
            return False
        self.behind = bool(behind)
        if live:
            self._set_page_translucent(self.behind)
        self._stack()
        return True

    def set_paused(self, paused: bool) -> bool:
        """Hold or release the last frame in place, without tearing down.

        A person's pause idles the engine, but the picture must stay: the
        pipeline goes to PAUSED (PLAYING on resume) and the window stays
        mapped, so the sink's last frame -- the appsink window's painted
        ``frame_image``, or an overlay sink's retained image -- remains the
        still the page sees over the parked ``#video``. Refused when nothing
        is showing, so a bare pause can never punch a hole or raise a window.
        """
        if not (self._shown and self.pipeline is not None and self.port):
            return False
        try:
            state = self.pipeline.set_state(
                _gst_state("PAUSED" if paused else "PLAYING"))
        except Exception:
            return False
        if state == _gst_state_failure():
            return False
        self.playing = not paused
        return True

    def hide(self):
        self.stop_pipeline()
        self._show_seq += 1
        self._shown = False
        if self.window is not None:
            try:
                self.window.hide()
            except Exception:
                pass
        self._set_page_translucent(False)

    def stop_pipeline(self):
        # Any deferred start still waiting for the window is now stale.
        self._generation += 1
        self.playing = False
        # A caption belongs to the run that is being torn down; drop it with
        # the picture so a stale line cannot sit over a new stream.
        self.hide_caption()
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
        self.decoder = ""
        if self.window is not None:
            try:
                self.window.frame_image = None
            except Exception:
                pass

    def close(self):
        self.hide()
        self._destroy_caption()
        window = self.window
        self.window = None
        if window is not None:
            try:
                window.deleteLater()
            except Exception:
                pass


def _gst_state(name):
    from gi.repository import Gst
    return getattr(Gst.State, name)


def _gst_message_errors():
    from gi.repository import Gst
    return Gst.MessageType.ERROR | Gst.MessageType.EOS


def _gst_state_failure():
    from gi.repository import Gst
    return Gst.StateChangeReturn.FAILURE


def _gst_message_error():
    from gi.repository import Gst
    return Gst.MessageType.ERROR
