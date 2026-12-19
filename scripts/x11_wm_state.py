#!/usr/bin/env python3
"""Send an EWMH _NET_WM_STATE client message for an X11 window.

Usage: x11_wm_state.py <window-id> <maximize|unmaximize>

This is the desktop_x11.pl helper for window actions xdotool does not expose
(maximize and unmaximize).  It uses ctypes and the system libX11 directly, so
no python-xlib package is needed.  Exit 0 when XSendEvent accepted the message.
"""

import ctypes
import sys


class _Data(ctypes.Union):
    _fields_ = [
        ("b", ctypes.c_char * 20),
        ("s", ctypes.c_short * 10),
        ("l", ctypes.c_long * 5),
    ]


class _ClientMessage(ctypes.Structure):
    _fields_ = [
        ("type", ctypes.c_int),
        ("serial", ctypes.c_ulong),
        ("send_event", ctypes.c_int),
        ("display", ctypes.c_void_p),
        ("window", ctypes.c_ulong),
        ("message_type", ctypes.c_ulong),
        ("format", ctypes.c_int),
        ("data", _Data),
    ]


class _Event(ctypes.Union):
    _fields_ = [
        ("type", ctypes.c_int),
        ("xclient", _ClientMessage),
        ("pad", ctypes.c_long * 24),
    ]


_CLIENT_MESSAGE = 33
_SUBSTRUCTURE_REDIRECT = 1 << 20
_SUBSTRUCTURE_NOTIFY = 1 << 19


def _load_x11():
    x11 = ctypes.CDLL("libX11.so.6")
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
    x11.XDefaultRootWindow.restype = ctypes.c_ulong
    x11.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
    x11.XInternAtom.restype = ctypes.c_ulong
    x11.XSendEvent.argtypes = [
        ctypes.c_void_p,
        ctypes.c_ulong,
        ctypes.c_int,
        ctypes.c_long,
        ctypes.c_void_p,
    ]
    x11.XSendEvent.restype = ctypes.c_int
    x11.XFlush.argtypes = [ctypes.c_void_p]
    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
    return x11


def main(argv):
    if len(argv) < 3:
        sys.stderr.write("usage: x11_wm_state.py <window-id> <maximize|unmaximize>\n")
        return 2
    try:
        wid = int(argv[1], 0)
    except ValueError:
        sys.stderr.write("x11_wm_state.py: invalid window id\n")
        return 2
    action = argv[2].strip().lower()
    if action in ("maximize", "maximise", "maximized", "maximize_window"):
        mode = 1
    elif action in ("unmaximize", "unmaximise", "unmaximized", "remove_maximized"):
        mode = 0
    else:
        sys.stderr.write("x11_wm_state.py: unknown action %s\n" % action)
        return 2
    try:
        x11 = _load_x11()
    except OSError as exc:
        sys.stderr.write("x11_wm_state.py: %s\n" % exc)
        return 1
    display = x11.XOpenDisplay(None)
    if not display:
        sys.stderr.write("x11_wm_state.py: cannot open the X display\n")
        return 1
    try:
        root = x11.XDefaultRootWindow(display)
        state_atom = x11.XInternAtom(display, b"_NET_WM_STATE", 0)
        vert = x11.XInternAtom(display, b"_NET_WM_STATE_MAXIMIZED_VERT", 0)
        horz = x11.XInternAtom(display, b"_NET_WM_STATE_MAXIMIZED_HORZ", 0)
        event = _Event()
        event.xclient.type = _CLIENT_MESSAGE
        event.xclient.serial = 0
        event.xclient.send_event = 1
        event.xclient.display = display
        event.xclient.window = wid
        event.xclient.message_type = state_atom
        event.xclient.format = 32
        event.xclient.data.l[0] = mode
        event.xclient.data.l[1] = vert
        event.xclient.data.l[2] = horz
        event.xclient.data.l[3] = 2
        event.xclient.data.l[4] = 0
        mask = _SUBSTRUCTURE_REDIRECT | _SUBSTRUCTURE_NOTIFY
        sent = x11.XSendEvent(display, root, 0, mask, ctypes.byref(event))
        x11.XFlush(display)
        if not sent:
            sys.stderr.write("x11_wm_state.py: the window manager did not accept the message\n")
            return 1
        return 0
    finally:
        x11.XCloseDisplay(display)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
