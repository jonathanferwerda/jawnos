#!/usr/bin/env python3
"""A native window over jawn-video's loopback stream.

This is the measurement spike behind docs/video-engine-embed.md: instead of
relaying the engine's H.264 fMP4 stream through the Manager WebSocket and
decoding it in Qt WebEngine's MSE element, this process dials the engine's own
loopback StreamSink, decodes with GStreamer, and paints the picture in a
borderless GTK window placed on a rectangle.

It is deliberately a separate, opt-in script: it proves the transport, the
decode and the window placement without touching the Music page or the desktop
shell. A production overlay would put the same pipeline behind the shell's
existing videoHost rect handshake.

Usage:
    # start a video-only test pattern and show it over a Music-like rect
    python3 scripts/video_overlay_spike.py --test-pattern --rect 220,120,450,500 --seconds 20

    # follow the stream a running Music engine already publishes
    python3 scripts/video_overlay_spike.py --port 40443 --rect 220,120,450,500

    # play a local file directly: no engine, no relay, one GStreamer decode
    python3 scripts/video_overlay_spike.py --file /path/to/film.mp4 --rect 220,120,450,500

The engine control socket is the same owner-only Unix socket the Manager uses.
`--test-pattern` replaces whatever plan the engine is running; the Music page
starts its own plan again the next time a video is played.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import socket
import sys
from typing import Any, Dict, Optional, Tuple


# --------------------------------------------------------------------------
# Pure helpers (kept importable without GTK/GStreamer so a test can read them)
# --------------------------------------------------------------------------

def engine_socket_path(env: Optional[Dict[str, str]] = None) -> str:
    """The engine's control socket, in the same order jawn-video uses."""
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
    """One JSON line in, one JSON object out. Mirrors JawnOS::Video::Engine."""
    path = path or engine_socket_path()
    try:
        stream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stream.settimeout(timeout)
        stream.connect(path)
    except OSError as error:
        raise RuntimeError("the video engine is not running (%s)" % error) from error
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
        raise RuntimeError("the video engine did not answer (%s)" % error) from error
    finally:
        try:
            stream.close()
        except OSError:
            pass
    line = b"".join(chunks).split(b"\n", 1)[0]
    if not line:
        raise RuntimeError("the video engine answered nothing")
    try:
        reply = json.loads(line.decode("utf-8"))
    except ValueError as error:
        raise RuntimeError("the video engine answered a non-JSON line") from error
    if not isinstance(reply, dict):
        raise RuntimeError("the video engine answered a non-object")
    return reply


def stream_port(status: Dict[str, Any]) -> int:
    """The live StreamSink port, or 0 when no stream sink is bound."""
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


def parse_rect(text: str) -> Tuple[int, int, int, int]:
    """'x,y,w,h' (or 'x y w h') -> four integers, size must be positive."""
    parts = text.replace("x", ",").replace(" ", ",").split(",")
    numbers = [int(part) for part in parts if part.strip()]
    if len(numbers) != 4:
        raise ValueError("a rect needs four numbers: x,y,width,height")
    x, y, width, height = numbers
    if width <= 0 or height <= 0:
        raise ValueError("a rect needs a positive width and height")
    return x, y, width, height


def test_plan(width: int = 1280, height: int = 720, fps: int = 24) -> Dict[str, Any]:
    """A video-only test pattern: no audio pad to link, no file to find."""
    return {
        "source": {
            "kind": "test",
            "width": max(2, int(width)),
            "height": max(2, int(height)),
            "fps": max(1, int(fps)),
            "frames": 1000000,
        },
        "mux_audio": False,
        "sinks": [{"kind": "stream", "port": 0, "format": "fmp4"}],
    }


def pipeline_text(port: int) -> str:
    """The equivalent gst-launch line, for a log or a hand test."""
    return (
        "tcpclientsrc host=127.0.0.1 port=%d ! qtdemux ! h264parse ! "
        "avdec_h264 ! videoconvert ! xvimagesink name=sink"
    ) % int(port)


def file_uri(path: str) -> str:
    """An absolute ``file://`` URI for a local path."""
    return pathlib.Path(path).expanduser().resolve().as_uri()


def file_pipeline_text(path: str) -> str:
    """The direct-file equivalent line: one decode, no engine, no relay."""
    return (
        "uridecodebin uri=%s caps=video/x-raw ! videoconvert ! "
        "xvimagesink name=sink"
    ) % file_uri(path)


def start_test_pattern(path: Optional[str] = None) -> int:
    """Plan and start the test pattern, then return its StreamSink port."""
    plan = test_plan()
    planned = engine_command({"cmd": "video", "action": "plan", "plan": plan}, path)
    if not planned.get("ok"):
        raise RuntimeError("the test plan was refused: %s" % planned.get("error", "unknown"))
    started = engine_command({"cmd": "video", "action": "start"}, path)
    if not started.get("ok"):
        raise RuntimeError("the test pattern did not start: %s" % started.get("error", "unknown"))
    # The sink binds at the first frame; status answers 0 until then.
    for _attempt in range(100):
        status = engine_command({"cmd": "video", "action": "status"}, path)
        port = stream_port(status)
        if port:
            return port
        import time
        time.sleep(0.1)
    raise RuntimeError("the test pattern never bound a stream sink")


# --------------------------------------------------------------------------
# GTK + GStreamer
# --------------------------------------------------------------------------

def run_window(port: int, rect: Tuple[int, int, int, int], seconds: float,
               file_path: Optional[str] = None) -> int:
    import gi

    gi.require_version("Gtk", "3.0")
    gi.require_version("Gst", "1.0")
    gi.require_version("GstVideo", "1.0")
    from gi.repository import GLib, Gst, GstVideo, Gtk  # noqa: E402

    Gst.init(None)
    x, y, width, height = rect

    window = Gtk.Window()
    window.set_decorated(False)
    window.set_keep_above(True)
    window.set_skip_taskbar_hint(True)
    window.set_skip_pager_hint(True)
    window.set_accept_focus(False)
    window.set_resizable(False)
    window.move(x, y)
    window.resize(width, height)
    area = Gtk.DrawingArea()
    area.set_size_request(width, height)
    window.add(area)

    pipeline = Gst.Pipeline.new(
        "video-direct-spike" if file_path else "video-overlay-spike")
    convert = Gst.ElementFactory.make("videoconvert", "convert")
    sink = Gst.ElementFactory.make("xvimagesink", "sink")
    for element in (convert, sink):
        if element is None:
            raise RuntimeError("GStreamer is missing an element")
        pipeline.add(element)
    sink.set_property("force-aspect-ratio", True)
    sink.set_property("handle-events", False)

    if file_path:
        # One decode of the local file: uridecodebin stops at raw video and
        # picks the highest-ranked decoder (VA-API before software). The file
        # is its own clock, so the sink syncs instead of discarding frames.
        src = Gst.ElementFactory.make("uridecodebin", "source")
        if src is None:
            raise RuntimeError("GStreamer is missing uridecodebin")
        pipeline.add(src)
        src.set_property("uri", file_uri(file_path))
        src.set_property("caps", Gst.Caps.from_string("video/x-raw"))
        sink.set_property("sync", True)

        def on_file_pad(_src: Any, pad: Any) -> None:
            caps = pad.get_current_caps() or pad.query_caps(None)
            structure = caps.get_structure(0) if caps and caps.get_size() else None
            name = structure.get_name() if structure else ""
            if name.startswith("video/"):
                pad.link(convert.get_static_pad("sink"))

        def on_deep_element(_bin: Any, _sub: Any, element: Any) -> None:
            try:
                factory = element.get_factory()
                if factory is None:
                    return
                klass = factory.get_metadata("klass") or ""
                if "Decoder" in klass:
                    sys.stderr.write(
                        "video_overlay_spike: decoder %s\n" % factory.get_name())
            except Exception:
                pass

        src.connect("pad-added", on_file_pad)
        src.connect("deep-element-added", on_deep_element)
        convert.link(sink)
    else:
        src = Gst.ElementFactory.make("tcpclientsrc", "source")
        demux = Gst.ElementFactory.make("qtdemux", "demux")
        queue = Gst.ElementFactory.make("queue", "video-queue")
        parser = Gst.ElementFactory.make("h264parse", "parser")
        decoder = Gst.ElementFactory.make("avdec_h264", "decoder")
        for element in (src, demux, queue, parser, decoder):
            if element is None:
                raise RuntimeError("GStreamer is missing an element")
            pipeline.add(element)
        src.set_property("host", "127.0.0.1")
        src.set_property("port", int(port))
        sink.set_property("sync", False)
        src.link(demux)
        queue.link(parser)
        parser.link(decoder)
        decoder.link(convert)
        convert.link(sink)

        def on_pad_added(_demux: Any, pad: Any) -> None:
            caps = pad.get_current_caps() or pad.query_caps(None)
            structure = caps.get_structure(0) if caps and caps.get_size() else None
            name = structure.get_name() if structure else ""
            if name.startswith("video/"):
                pad.link(queue.get_static_pad("sink"))

        demux.connect("pad-added", on_pad_added)

    state = {"handle": None}

    def on_realize(_area: Any) -> None:
        gdk_window = area.get_window()
        if gdk_window is None:
            return
        handle = gdk_window.get_xid()
        state["handle"] = handle
        try:
            GstVideo.VideoOverlay.set_window_handle(sink, handle)
        except Exception as error:  # noqa: BLE001 - the spike must say why
            sys.stderr.write("video_overlay_spike: set_window_handle failed: %s\n" % error)

    area.connect("realize", on_realize)

    loop = GLib.MainLoop()
    bus = pipeline.get_bus()
    bus.add_signal_watch()

    def on_message(_bus: Any, message: Any) -> None:
        kind = message.type
        if kind == Gst.MessageType.ERROR:
            error, debug = message.parse_error()
            sys.stderr.write("video_overlay_spike: %s (%s)\n" % (error, debug or ""))
            loop.quit()
        elif kind == Gst.MessageType.EOS:
            loop.quit()

    bus.connect("message", on_message)

    def stop() -> bool:
        loop.quit()
        return False

    window.connect("destroy", lambda _w: loop.quit())
    window.show_all()
    pipeline.set_state(Gst.State.PLAYING)
    if seconds > 0:
        GLib.timeout_add(int(seconds * 1000), stop)

    try:
        loop.run()
    finally:
        pipeline.set_state(Gst.State.NULL)
        window.destroy()

    return 0


def main(argv: Optional[list] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=0,
                        help="the engine StreamSink port; 0 reads it from status")
    parser.add_argument("--test-pattern", action="store_true",
                        help="plan and start a video-only test pattern on the engine")
    parser.add_argument("--file", default="",
                        help="play this local file directly (no engine, no relay)")
    parser.add_argument("--socket", default="",
                        help="override the engine control socket")
    parser.add_argument("--rect", default="220,120,450,500",
                        help="x,y,width,height in screen pixels")
    parser.add_argument("--seconds", type=float, default=20.0,
                        help="close after this many seconds; 0 keeps it open")
    args = parser.parse_args(argv)

    try:
        rect = parse_rect(args.rect)
    except ValueError as error:
        parser.error(str(error))

    if args.file and (args.port or args.test_pattern):
        parser.error("--file cannot be combined with --port or --test-pattern")
    if not args.file:
        path = args.socket or None
        try:
            port = args.port or (start_test_pattern(path) if args.test_pattern else 0)
            if not port:
                status = engine_command({"cmd": "video", "action": "status"}, path)
                port = stream_port(status)
            if not port:
                raise RuntimeError("the engine has no live stream sink")
        except RuntimeError as error:
            sys.stderr.write("video_overlay_spike: %s\n" % error)
            return 2

        sys.stderr.write("video_overlay_spike: port %d, rect %s\n" % (port, rect))
        sys.stderr.write("video_overlay_spike: %s\n" % pipeline_text(port))
    else:
        if not os.path.isfile(os.path.expanduser(args.file)):
            sys.stderr.write("video_overlay_spike: no such file: %s\n" % args.file)
            return 2
        sys.stderr.write("video_overlay_spike: file %s, rect %s\n"
                         % (args.file, rect))
        sys.stderr.write("video_overlay_spike: %s\n"
                         % file_pipeline_text(args.file))
    try:
        return run_window(port if not args.file else 0, rect, args.seconds,
                          args.file or None)
    except Exception as error:  # noqa: BLE001 - the spike reports one line
        sys.stderr.write("video_overlay_spike: %s\n" % error)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
