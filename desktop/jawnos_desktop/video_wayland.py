#!/usr/bin/env python3
"""Wayland native video picture host for jawn-web on the JawnOS compositor.

The jawn-web desktop shell runs the page in a jawn-web Wayland toplevel; there
is no Qt view or X11 window to host the ``video_native`` picture the Qt shell's
GStreamer/Qt host (``video_native.py``) draws.  This module is the Qt-free
Wayland sibling: it plays the video engine's loopback stream sink with a
GStreamer ``waylandsink`` surface (its own xdg toplevel, identified by its
process name ``jawnos-video-picture``) and places that toplevel with the
jawnos-compositor ``move`` IPC at the page's picture rect.

Fullscreen "behind" mode (the page translucent over the picture) is not
offered: the jawn-web host presents an opaque RGB surface and the compositor
has no lower-than-page video row, so ``show`` with ``behind`` is refused and
the page keeps its own fallback.
"""
from __future__ import annotations

import argparse
import json
import os
import signal
import subprocess
import sys
import time
from typing import Any, Callable, Dict, Optional, Tuple

PRGNAME = "jawnos-video-picture"
SINK = "waylandsink"
DEFAULT_WAIT_MS = 2500
POLL_MS = 40


def _enabled(env: Optional[Dict[str, str]] = None) -> bool:
    env = os.environ if env is None else env
    value = str(env.get("JAWN_VIDEO_NATIVE", "1")).strip().lower()
    return value not in ("0", "false", "no", "off")


def available(env: Optional[Dict[str, str]] = None, find=None) -> bool:
    """True when this machine can play the engine stream on a Wayland sink."""
    if not _enabled(env):
        return False
    try:
        import gi
        gi.require_version("Gst", "1.0")
        gi.require_version("GstVideo", "1.0")
        from gi.repository import Gst  # noqa: F401 - registers GstVideo

        Gst.init(None)
        lookup = find if find is not None else Gst.ElementFactory.find
        for name in (SINK, "h264parse", "qtdemux", "videoconvert"):
            if lookup(name) is None:
                return False
        return any(lookup(name) is not None
                   for name in ("vah264dec", "vaapih264dec", "qsvh264dec",
                                "nvh264dec", "avdec_h264"))
    except Exception:
        return False


def page_to_screen_rect(rect: Any, dpr: float = 1.0,
                        view_size: Tuple[int, int] = (0, 0),
                        window_row: Optional[Dict[str, Any]] = None
                        ) -> Optional[Tuple[int, int, int, int]]:
    """Map a page picture rect (viewport CSS px) to a compositor layout rect.

    ``window_row`` is the desktop view's compositor row (``x``, ``y``, ``w``,
    ``h``); the page viewport is the row's content, so a CSS pixel scales by
    the row/view ratio.  Returns ``(x, y, w, h)`` integers or ``None`` for an
    unusable rect.
    """
    if not isinstance(rect, dict) or not isinstance(window_row, dict):
        return None
    try:
        rx = float(rect.get("x", 0))
        ry = float(rect.get("y", 0))
        rw = float(rect.get("width", rect.get("w", 0)))
        rh = float(rect.get("height", rect.get("h", 0)))
    except (TypeError, ValueError):
        return None
    if rw <= 0 or rh <= 0:
        return None
    try:
        wx = int(window_row.get("x", 0))
        wy = int(window_row.get("y", 0))
        ww = int(window_row.get("w", window_row.get("width", 0)) or 0)
        wh = int(window_row.get("h", window_row.get("height", 0)) or 0)
        vw = float(view_size[0] or 0)
        vh = float(view_size[1] or 0)
    except (TypeError, ValueError):
        return None
    if ww <= 0 or wh <= 0 or vw <= 0 or vh <= 0:
        return None
    sx = ww / vw
    sy = wh / vh
    x = int(round(wx + rx * sx))
    y = int(round(wy + ry * sy))
    w = max(1, int(round(rw * sx)))
    h = max(1, int(round(rh * sy)))
    return (x, y, w, h)


def _list_response(request: Optional[Callable[[str], Any]] = None) -> Optional[Dict[str, Any]]:
    from . import compositor_ipc
    req = request if request is not None else compositor_ipc.request
    reply = req("list")
    if isinstance(reply, str):
        try:
            reply = json.loads(reply)
        except ValueError:
            return None
    return reply if isinstance(reply, dict) else None


def window_row(app_id: str, request: Optional[Callable[[str], Any]] = None,
               last_id: Optional[int] = None) -> Optional[Dict[str, Any]]:
    """Find the compositor native row for one app identity."""
    data = _list_response(request)
    if not data:
        return None
    for row in data.get("windows") or []:
        if not isinstance(row, dict):
            continue
        if str(row.get("kind") or "") != "native":
            continue
        if str(row.get("app") or "") != app_id and str(row.get("name") or "") != app_id:
            continue
        if last_id is not None and row.get("id") != last_id:
            continue
        return row
    return None


def place_window(row_id: Any, rect: Tuple[int, int, int, int],
                 request: Optional[Callable[[str], Any]] = None) -> bool:
    """Move and size one native compositor window to ``rect``."""
    from . import compositor_ipc
    req = request if request is not None else compositor_ipc.request
    x, y, w, h = rect
    reply = req("move %s %d %d %d %d" % (row_id, x, y, w, h))
    return bool(reply.get("ok")) if isinstance(reply, dict) else False


def _play_helper(port: int) -> int:
    """The picture subprocess: decode the engine stream onto waylandsink."""
    from gi.repository import GLib, Gst
    try:
        GLib.set_prgname(PRGNAME)
    except Exception:
        pass
    from . import video_native
    pipe, _sink, decoder = video_native.pipeline(int(port), None, SINK)
    print("video_wayland: decoding H.264 with %s onto %s" % (decoder, SINK),
          file=sys.stderr)
    loop = GLib.MainLoop()
    state = {"changed": False}

    def _quit(*_args):
        if not state["changed"]:
            state["changed"] = True
            loop.quit()

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, sig, _quit)
        except Exception:
            try:
                signal.signal(sig, lambda *_a: _quit())
            except Exception:
                pass
    bus = pipe.get_bus()

    def _on_message(_bus, message):
        if message.type in (Gst.MessageType.EOS, Gst.MessageType.ERROR):
            _quit()
        return True

    bus.add_signal_watch()
    bus.connect("message", _on_message)
    pipe.set_state(Gst.State.PLAYING)
    try:
        loop.run()
    finally:
        try:
            pipe.set_state(Gst.State.NULL)
        except Exception:
            pass
    return 0


class WaylandVideoHost:
    """One Wayland picture window (a waylandsink helper) for a shell view."""

    def __init__(self, spawn: Optional[Callable[[int], Any]] = None,
                 request: Optional[Callable[[str], Any]] = None,
                 sleep: Callable[[float], None] = time.sleep,
                 now: Callable[[], float] = time.monotonic,
                 wait_ms: int = DEFAULT_WAIT_MS):
        self.spawn = spawn if spawn is not None else self._spawn
        self.request = request
        self.sleep = sleep
        self.now = now
        self.wait_ms = wait_ms
        self.proc = None
        self.window_id = None
        self.rect = None
        self.paused = False
        self.port = 0
        self.decoder = ""

    def _spawn(self, port: int):
        env = dict(os.environ)
        root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        env.setdefault("JAWNOS_ROOT", root)
        argv = [sys.executable, "-m", "jawnos_desktop.video_wayland",
                "--play", "--port", str(int(port))]
        return subprocess.Popen(argv, env=env)

    def show(self, port: int, rect: Tuple[int, int, int, int],
             behind: bool = False, start_test: bool = False) -> Dict[str, Any]:
        if behind:
            return {"ok": False,
                    "error": "behind is not supported on the Wayland compositor"}
        if int(port or 0) <= 0:
            return {"ok": False, "error": "missing port"}
        self.hide()
        try:
            self.proc = self.spawn(int(port))
        except Exception as error:  # noqa: BLE001 - the bridge answers one line
            return {"ok": False, "error": "the picture process did not start (%s)" % error}
        self.port = int(port)
        self.rect = tuple(rect)
        row = None
        deadline = self.now() + self.wait_ms / 1000.0
        while self.now() < deadline:
            if self.proc is not None and self.proc.poll() is not None:
                code = self.proc.returncode
                self.proc = None
                return {"ok": False, "error": "the picture process exited (%s)" % code}
            row = window_row(PRGNAME, self.request)
            if row is not None:
                break
            self.sleep(POLL_MS / 1000.0)
        if row is None:
            self.hide()
            return {"ok": False, "error": "the picture window did not map"}
        self.window_id = row.get("id")
        place_window(self.window_id, self.rect, self.request)
        return {"ok": True, "sink": SINK, "window": self.window_id,
                "decoder": self.decoder or "gst"}

    def move(self, rect: Tuple[int, int, int, int]) -> bool:
        if self.window_id is None:
            return False
        self.rect = tuple(rect)
        return place_window(self.window_id, self.rect, self.request)

    def set_behind(self, behind: bool) -> bool:
        # Windowed/theatre go on; fullscreen behind is refused (see module doc).
        return not bool(behind)

    def set_paused(self, paused: bool) -> bool:
        if self.proc is None or self.proc.poll() is not None:
            return False
        try:
            self.proc.send_signal(signal.SIGSTOP if paused else signal.SIGCONT)
            self.paused = bool(paused)
            return True
        except Exception:
            return False

    def caption(self, text: Any, rect: Any = None, font_px: Any = None) -> Dict[str, Any]:
        return {"ok": False, "error": "caption is not supported on the Wayland sink"}

    def hide(self) -> None:
        proc = self.proc
        self.proc = None
        self.window_id = None
        self.paused = False
        if proc is None:
            return
        try:
            if proc.poll() is None:
                proc.send_signal(signal.SIGCONT)
                proc.terminate()
                try:
                    proc.wait(timeout=2)
                except Exception:
                    proc.kill()
                    try:
                        proc.wait(timeout=1)
                    except Exception:
                        pass
        except Exception:
            pass


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="jawnos-video-picture")
    parser.add_argument("--play", action="store_true")
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args(argv)
    if args.play and args.port > 0:
        return _play_helper(args.port)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
