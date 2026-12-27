#!/usr/bin/env python3
"""Read the X display's user-idle time and DPMS power state for JawnOS Power.

Prints one JSON object. XScreenSaverQueryInfo gives the idle milliseconds and
the DPMS extension gives the monitor state. A display that cannot be opened or
does not expose DPMS answers supported: false rather than failing.
"""
import ctypes
import ctypes.util
import json
import os
import sys


def _lib(name):
    try:
        return ctypes.CDLL(ctypes.util.find_library(name) or name)
    except OSError:
        return None


class XScreenSaverInfo(ctypes.Structure):
    _fields_ = [
        ("window", ctypes.c_ulong),
        ("state", ctypes.c_int),
        ("kind", ctypes.c_int),
        ("since", ctypes.c_ulong),
        ("idle", ctypes.c_ulong),
        ("eventMask", ctypes.c_ulong),
    ]


def probe(display_name=None):
    display_name = display_name if display_name is not None else os.environ.get("DISPLAY", "")
    if not display_name:
        return {"ok": True, "supported": False, "method": "x11",
                "reason": "no X display was found"}
    x11 = _lib("X11")
    xss = _lib("Xss")
    xext = _lib("Xext")
    if x11 is None or xss is None:
        return {"ok": True, "supported": False, "method": "x11",
                "reason": "libX11 or libXss is not available"}
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
    x11.XDefaultRootWindow.restype = ctypes.c_ulong
    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
    x11.XCloseDisplay.restype = ctypes.c_int
    display = x11.XOpenDisplay(display_name.encode())
    if not display:
        return {"ok": True, "supported": False, "method": "x11",
                "display": display_name,
                "reason": "the X display could not be opened"}
    try:
        root = x11.XDefaultRootWindow(display)
        xss.XScreenSaverAllocInfo.restype = ctypes.POINTER(XScreenSaverInfo)
        xss.XScreenSaverQueryInfo.argtypes = [
            ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(XScreenSaverInfo)
        ]
        xss.XScreenSaverQueryInfo.restype = ctypes.c_int
        info = xss.XScreenSaverAllocInfo()
        if not info or not xss.XScreenSaverQueryInfo(display, root, info):
            return {"ok": True, "supported": False, "method": "x11",
                    "display": display_name,
                    "reason": "the X screen saver extension did not answer"}
        idle_ms = int(info.contents.idle)
        dpms_on = None
        screen_off = 0
        dpms_enabled = 0
        dpms_level = None
        if xext is not None:
            try:
                xext.DPMSQueryExtension.argtypes = [
                    ctypes.c_void_p, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int)
                ]
                xext.DPMSQueryExtension.restype = ctypes.c_int
                xext.DPMSInfo.argtypes = [
                    ctypes.c_void_p, ctypes.POINTER(ctypes.c_ushort), ctypes.POINTER(ctypes.c_int)
                ]
                xext.DPMSInfo.restype = ctypes.c_int
                event = ctypes.c_int(0)
                error = ctypes.c_int(0)
                if xext.DPMSQueryExtension(display, ctypes.byref(event), ctypes.byref(error)):
                    level = ctypes.c_ushort(0)
                    state = ctypes.c_int(0)
                    if xext.DPMSInfo(display, ctypes.byref(level), ctypes.byref(state)):
                        dpms_enabled = 1 if state.value else 0
                        dpms_level = int(level.value)
                        # 0 on, 1 standby, 2 suspend, 3 off
                        screen_off = 1 if (dpms_enabled and dpms_level >= 1) else 0
                        dpms_on = 0 if screen_off else 1
            except Exception:
                pass
        if dpms_on is None:
            return {"ok": True, "supported": False, "method": "x11",
                    "display": display_name, "idle_ms": idle_ms,
                    "reason": "the DPMS extension did not answer"}
        return {
            "ok": True,
            "supported": True,
            "method": "x11",
            "display": display_name,
            "idle_ms": idle_ms,
            "dpms_enabled": dpms_enabled,
            "dpms_level": dpms_level,
            "dpms_on": dpms_on,
            "screen_off": screen_off,
        }
    finally:
        try:
            x11.XCloseDisplay(display)
        except Exception:
            pass


if __name__ == "__main__":
    try:
        out = probe()
    except Exception as exc:
        out = {"ok": True, "supported": False, "method": "x11",
               "reason": "the X probe failed: %s" % exc}
    sys.stdout.write(json.dumps(out, sort_keys=True) + "\n")
