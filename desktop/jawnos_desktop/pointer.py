"""Event-driven global pointer source for the floating desktop Jawn.

The GTK widget used to poll the pointer every 500ms. That wakes the CPU on an
idle desk and still misses fast flicks between samples. This module asks the X
server to tell us about motion instead: the X RECORD extension delivers a
MotionNotify whenever the pointer actually moves, so an idle desk produces zero
callbacks. When RECORD is unavailable (no DISPLAY, a Wayland-only session, a
missing library, or the server refusing the extension) start() returns False and
the caller keeps its old poll.

Only stdlib, ctypes and (optionally) python-xlib are used. Nothing here touches
GTK, so the listener runs in a daemon thread and can never block the main loop.
"""

import ctypes
import ctypes.util
import logging
import os
import threading

log = logging.getLogger("jawnos.voice.pointer")

RECORD_FROM_SERVER = 0
RECORD_END_OF_DATA = 5

# Core X event codes we care about.
MOTION_NOTIFY = 6

# XRecordAllClients from <X11/extensions/record.h>: the spec that means
# "every client's devices". A NULL spec (0) is a concrete client id the
# server rejects with BadMatch, which is why the listener never started.
XRECORD_ALL_CLIENTS = 3


class _XRange8(ctypes.Structure):
    _fields_ = [("first", ctypes.c_ubyte), ("last", ctypes.c_ubyte)]


class _XRange16(ctypes.Structure):
    _fields_ = [("first", ctypes.c_ushort), ("last", ctypes.c_ushort)]


class _XExtRange(ctypes.Structure):
    """XRecordExtRange: an XRecordRange8 major and an XRecordRange16 minor."""

    _fields_ = [("ext_major", _XRange8), ("ext_minor", _XRange16)]


class _XRecordRange(ctypes.Structure):
    """Mirror of XRecordRange in <X11/extensions/record.h>.

    Only the leading fields up to ``device_events`` matter to us; the trailing
    blocks are given zero-length ranges so they record nothing. Zero-length in
    XRecord means "whole range", so instead the specific block sets a real
    start > end and is disabled via the enclosing client spec.
    """

    _fields_ = [
        ("core_requests", _XRange8),
        ("core_replies", _XRange8),
        ("ext_requests", _XExtRange),
        ("ext_replies", _XExtRange),
        ("delivered_events", _XRange8),
        ("device_events", _XRange8),
        ("errors", _XRange8),
        ("client_started", ctypes.c_int),
        ("client_died", ctypes.c_int),
    ]


class _XRecordInterceptData(ctypes.Structure):
    _fields_ = [
        ("id_base", ctypes.c_ulong),
        ("server_time", ctypes.c_ulong),
        ("client_seq", ctypes.c_ulong),
        ("category", ctypes.c_int),
        # Bool in record.h: the library fills this before the pointer, so a
        # missing field would shift data/data_len on a platform without
        # padding between the int and the pointer.
        ("client_swapped", ctypes.c_int),
        ("data", ctypes.c_void_p),
        ("data_len", ctypes.c_size_t),
    ]


def gaze_for(px, py, wx, wy, face_w, face_h, step=6, slack_x=40,
             slack_y=30):
    """Map a root-window pointer to a gaze offset for a face rectangle.

    ``wx``/``wy`` are the window's own origin on the root window; ``face_w``/
    ``face_h`` are the face's size inside it. Matches the sign convention of
    ``widget.Jawn._pointer_gaze``: the face looks toward the side the pointer
    is on, and rests on (0, 0) while the pointer is inside the slack box.
    Returns ``(gx, gy)`` where each is ``+step``, ``-step`` or ``0``.
    """
    dx = px - (wx + face_w / 2.0)
    dy = py - (wy + face_h / 2.0)
    gx = 0 if abs(dx) < slack_x else (step if dx > 0 else -step)
    gy = 0 if abs(dy) < slack_y else (step if dy > 0 else -step)
    return gx, gy


def _bind(lib, name, argtypes, restype):
    """Bind one library symbol, or None when this build does not export it.

    libXtst on the XFCE laptop exports XRecordFreeContext and XRecordFreeData
    but no bare XRecordFree, and binding a missing symbol raised "undefined
    symbol: XRecordFree" before the record context was ever created - the
    listener died naming a function it never needed.
    """
    try:
        fn = getattr(lib, name)
    except AttributeError:
        log.debug("%s is not exported by this build", name)
        return None
    try:
        fn.argtypes = argtypes
        fn.restype = restype
    except Exception as exc:  # noqa: BLE001 - a wrong signature is worse
        log.debug("could not describe %s: %s", name, exc)
        return None
    return fn


class PointerListener:
    """Deliver root-window pointer moves from a worker thread.

    ``on_move(x, y)`` is called only when the pointer actually moves. Call
    ``start()`` to try to attach a real listener (True when one is running),
    ``stop()`` to release it. ``running`` reports whether the listener is live.
    """

    def __init__(self, on_move):
        self.on_move = on_move
        self._thread = None
        self._stop = threading.Event()
        self._running = False
        self._mode = None
        self._lock = threading.Lock()
        self._free_context = None
        self._free_intercept = None
        self._free_range = None

    @property
    def running(self):
        return self._running

    def start(self):
        """Try to attach a listener; True if one is running, else False."""
        try:
            with self._lock:
                if self._running:
                    return True
                if not os.environ.get("DISPLAY"):
                    log.debug("no DISPLAY; pointer listener unavailable")
                    return False
                try:
                    if self._start_ctypes_record():
                        return True
                except Exception as exc:  # noqa: BLE001
                    log.info("ctypes RECORD failed: %s", exc)
                try:
                    if self._start_xlib_record():
                        return True
                except Exception as exc:  # noqa: BLE001
                    log.info("xlib RECORD failed: %s", exc)
                log.info("no X RECORD available; pointer listener disabled")
                return False
        except Exception as exc:  # noqa: BLE001 - never raise
            log.info("pointer start failed: %s", exc)
            return False

    def stop(self):
        self._stop.set()
        thread = self._thread
        if thread is not None and thread.is_alive():
            thread.join(timeout=1.0)
        self._running = False
        self._thread = None

    # ---- ctypes RECORD path ------------------------------------------------

    def _load_libs(self):
        x11_name = ctypes.util.find_library("X11") or "libX11.so.6"
        xtst_name = ctypes.util.find_library("Xtst") or "libXtst.so.6"
        x11 = ctypes.CDLL(x11_name)
        xtst = ctypes.CDLL(xtst_name)
        return x11, xtst

    def _start_ctypes_record(self):
        try:
            x11, xtst = self._load_libs()
        except OSError as exc:
            log.debug("could not load X libs: %s", exc)
            return False

        display = None
        try:
            x11.XOpenDisplay.restype = ctypes.c_void_p
            x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
            display = x11.XOpenDisplay(None)
            if not display:
                log.debug("XOpenDisplay returned NULL")
                return False

            major = ctypes.c_int(0)
            minor = ctypes.c_int(0)
            xtst.XRecordQueryVersion.argtypes = [
                ctypes.c_void_p, ctypes.POINTER(ctypes.c_int),
                ctypes.POINTER(ctypes.c_int)]
            xtst.XRecordQueryVersion.restype = ctypes.c_int
            if not xtst.XRecordQueryVersion(display, ctypes.byref(major),
                                            ctypes.byref(minor)):
                log.info("X server refused RECORD extension")
                x11.XCloseDisplay(display)
                return False
            log.debug("RECORD %d.%d available", major.value, minor.value)
        except Exception as exc:  # noqa: BLE001 - report and fall through
            log.info("RECORD check failed: %s", exc)
            if display:
                try:
                    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
                    x11.XCloseDisplay(display)
                except Exception:
                    pass
            return False

        self._stop.clear()
        self._mode = "ctypes"
        self._thread = threading.Thread(
            target=self._record_loop, args=(x11, xtst, display),
            name="jawn-pointer", daemon=True)
        self._thread.start()
        self._running = True
        return True

    def _record_loop(self, x11, xtst, display):
        # XRecordInterceptProc(closure, data): closure is first.
        cb_type = ctypes.CFUNCTYPE(
            None, ctypes.c_void_p, ctypes.POINTER(_XRecordInterceptData))
        ctx = None
        range_ptr = None
        try:
            x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
            xtst.XRecordAllocRange.restype = ctypes.POINTER(_XRecordRange)
            xtst.XRecordCreateContext.argtypes = [
                ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_ulong),
                ctypes.c_int, ctypes.POINTER(ctypes.POINTER(_XRecordRange)),
                ctypes.c_int]
            xtst.XRecordCreateContext.restype = ctypes.c_void_p
            xtst.XRecordEnableContext.argtypes = [
                ctypes.c_void_p, ctypes.c_void_p, cb_type,
                ctypes.c_void_p]
            xtst.XRecordEnableContext.restype = ctypes.c_int
            xtst.XRecordDisableContext.argtypes = [ctypes.c_void_p,
                                                   ctypes.c_void_p]
            # Bind by name, and only the names this libXtst actually carries.
            # The context is freed with XRecordFreeContext and the range with
            # XFree (what the C examples do); each intercept's data goes back
            # with XRecordFreeData so a moving pointer cannot leak.
            self._free_context = _bind(
                xtst, "XRecordFreeContext",
                [ctypes.c_void_p, ctypes.c_void_p], ctypes.c_int)
            self._free_intercept = _bind(
                xtst, "XRecordFreeData",
                [ctypes.POINTER(_XRecordInterceptData)], ctypes.c_int)
            self._free_range = _bind(
                x11, "XFree", [ctypes.c_void_p], ctypes.c_int)

            # Only device events, and within them only MotionNotify, plus
            # client-died so a dying client still wakes the record loop.
            range_ptr = xtst.XRecordAllocRange()
            if not range_ptr:
                log.info("XRecordAllocRange returned NULL")
                return
            range_ptr.contents.device_events.first = MOTION_NOTIFY
            range_ptr.contents.device_events.last = MOTION_NOTIFY

            spec_arr = (ctypes.c_ulong * 1)(XRECORD_ALL_CLIENTS)
            ranges = (ctypes.POINTER(_XRecordRange) * 1)(range_ptr)
            ctx = xtst.XRecordCreateContext(display, 0, spec_arr, 1,
                                            ranges, 1)
            if not ctx:
                log.info("XRecordCreateContext failed")
                return

            self._cb = cb_type(self._on_intercept)
            if not xtst.XRecordEnableContext(display, ctx, self._cb, None):
                log.info("XRecordEnableContext failed")
                return
            # XRecordEnableContext blocks in this daemon thread, feeding the
            # callback, until stop() calls XRecordDisableContext (from stop()
            # in another thread) or the display closes.
        except Exception as exc:  # noqa: BLE001
            log.info("record loop error: %s", exc)
        finally:
            self._running = False
            if ctx:
                try:
                    xtst.XRecordDisableContext(display, ctx)
                except Exception:
                    pass
                if self._free_context is not None:
                    try:
                        self._free_context(ctx)
                    except Exception:
                        pass
            if range_ptr and self._free_range is not None:
                try:
                    self._free_range(ctypes.cast(range_ptr,
                                                 ctypes.c_void_p))
                except Exception:
                    pass
            try:
                x11.XCloseDisplay(display)
            except Exception:
                pass

    # XRecordInterceptProc in libXtst is (XPointer closure,
    # XRecordInterceptData *data), not the other way round. Getting this
    # backwards made data_ptr the NULL closure and silently ignored every
    # motion event, so the floating face's eyes never moved.
    def _on_intercept(self, closure, data_ptr):
        try:
            if not data_ptr or self._stop.is_set():
                return
            data = data_ptr.contents
            if data.category != RECORD_FROM_SERVER or not data.data:
                return
            # A core event is a 32-byte XEvent; MotionNotify offsets into it.
            raw = ctypes.string_at(data.data, 32)
            etype = raw[0] & 0x7F
            if etype == MOTION_NOTIFY:
                root_x = int.from_bytes(raw[20:22], "little", signed=True)
                root_y = int.from_bytes(raw[22:24], "little", signed=True)
                try:
                    self.on_move(root_x, root_y)
                except Exception as exc:  # noqa: BLE001
                    log.debug("on_move raised: %s", exc)
        except Exception as exc:  # noqa: BLE001
            log.debug("intercept parse failed: %s", exc)
        finally:
            # Every intercept must be handed back, moved or not, or a busy
            # pointer grows the record queue without bound.
            free = self._free_intercept
            if free is not None and data_ptr:
                try:
                    free(data_ptr)
                except Exception:
                    pass

    # ---- python-xlib path --------------------------------------------------

    def _start_xlib_record(self):
        try:
            from Xlib.ext import record  # noqa: F401
            from Xlib.protocol import rq  # noqa: F401
        except Exception as exc:  # noqa: BLE001
            log.debug("python-xlib record unavailable: %s", exc)
            return False

        self._stop.clear()
        self._mode = "xlib"
        self._thread = threading.Thread(
            target=self._xlib_loop, name="jawn-pointer", daemon=True)
        self._thread.start()
        self._running = True
        return True

    def _xlib_loop(self):
        try:
            from Xlib import X
            from Xlib import display as _xdisplay
            from Xlib.ext import record
            from Xlib.protocol import rq
        except Exception as exc:  # noqa: BLE001
            log.info("xlib import failed: %s", exc)
            self._running = False
            return

        display = None
        try:
            display = _xdisplay.Display()
            if not display.has_extension("RECORD"):
                log.info("xlib: server refuses RECORD")
                return
            ctx = display.record_create_context(0, [record.AllClients], [
                {
                    "core_requests": (0, 0),
                    "core_replies": (0, 0),
                    "ext_requests": (0, 0, 0, 0),
                    "ext_replies": (0, 0, 0, 0),
                    "delivered_events": (0, 0),
                    "device_events": (X.KeyPress, X.MotionNotify),
                    "errors": (0, 0),
                    "client_started": False,
                    "client_died": False,
                }
            ])

            def callback(reply):
                if self._stop.is_set():
                    return
                data = reply.data
                if not data:
                    return
                event = rq.EventField(None).parse_binary_value(
                    data, display.display, None, None)
                if event.type == X.MotionNotify and hasattr(event, "root_x"):
                    try:
                        self.on_move(event.root_x, event.root_y)
                    except Exception as exc:  # noqa: BLE001
                        log.debug("on_move raised: %s", exc)

            display.record_enable_context(ctx, callback)
        except Exception as exc:  # noqa: BLE001
            log.info("xlib record loop ended: %s", exc)
        finally:
            self._running = False
            try:
                if display is not None:
                    display.close()
            except Exception:
                pass
