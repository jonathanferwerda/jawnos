#!/usr/bin/env python3
"""The floating Jawn on an XFCE (or any X11) desktop.

This is the native half of the wake listener. The manager page's companion
cannot leave the JawnOS window, so this process owns a small always-on-top,
frameless GTK window: Jawn's face, a listening ring, and a speech bubble for
what he heard and the answer. It is draggable, remembers where it was left,
and posts the listener's own disable action when its close button is pressed.
The web page hides its companion while this process is running (a pid file the
manager reads), so there is only one Jawn on the desktop.

The face is the same `persona/face` SVG the manager renders, fetched over the
authenticated manager client and rasterized with the native cairo rig
(`face_cairo.py`), falling back to librsvg if that renderer fails. The state is
the same `/manager/sound/wake` reading the Sound app and taskbar use.
"""

import base64
import cairo
import datetime
import gi
import glob
import json
import logging
import math
import os
import random
import re
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("Rsvg", "2.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Gtk, Rsvg  # noqa: E402

try:  # wlr-layer-shell on Wayland: overlay layer, no focus steal, margins
    gi.require_version("GtkLayerShell", "0.1")
    from gi.repository import GtkLayerShell  # noqa: E402
except Exception:  # X11 session (or gtk-layer-shell not installed)
    GtkLayerShell = None

from . import core, core_paths, placement, usage  # noqa: E402

try:  # native cairo face rig; librsvg face_pixbuf stays the fallback
    from . import face_cairo  # noqa: E402
except Exception:  # pragma: no cover - only when pycairo is missing
    try:
        from jawnos_desktop import face_cairo  # noqa: E402
    except Exception:
        face_cairo = None

FACE_W = 104
FACE_H = 125
MARGIN = 18

# The Intelligence Guide pill's sizes, in its words; the menu rows and the
# page companion read the same setting. The boxes themselves arrive on the
# wake reading (`Voice.pm` voice_companion_sizes); SIZE_DIMS is the pre-fetch
# copy and t/1631 keeps it in step.
SIZE_LABELS = {
    "small": "Small",
    "medium": "Medium",
    "large": "Large",
    "xl": "Extra large",
    "gigantic": "Gigantic",
    "humungous": "Humungous",
}

# The desktop box for each size, the companion reading's non-mobile table;
# the server owns it now (SIZE_DIMS is the pre-fetch copy, t/1631 keeps it in
# step). The widget re-renders his pixbufs at these dimensions when the size
# the house holds changes (Guide pill, page menu or this menu).
SIZE_DIMS = {
    "small": (56, 67),
    "medium": (72, 86),
    "large": (96, 115),
    "xl": (128, 154),
    "gigantic": (192, 230),
    "humungous": (256, 307),
}

# Same order as persona_face.js and Voice.pm voice_companion_outfits; one
# outfit a day, like the web companion. The wake reading replaces it, and
# this is the pre-fetch fallback (t/1631 keeps the copies in step).
OUTFITS = ["plain", "sweater", "doctor", "cap", "scarf", "suit", "jeans",
           "leather_jacket", "top_hat", "ballcap", "toque", "cowboy_hat",
           "hoodie"]

# Canned openers for the chat bubble, by hour of day. The server owns the
# pools (Voice.pm voice_companion_greetings) and the wake reading replaces
# these; this is the pre-fetch fallback (t/1631 keeps the copies in step).
GREETINGS = {
    "tired": ["Hey.", "Hey. Quiet out.", "Hey. Still here."],
    "morning": ["Morning!", "Morning. Good to see you.",
                "Morning! What are we doing today?", "Hey, morning."],
    "day": ["Hey there.", "Hey. What is on your mind?", "Hello!",
            "Hey there. I am here.", "Hi - what is on your mind?"],
    "evening": ["Evening!", "Evening. Good to see you.", "Hey, evening."],
}

GAZE = 2.5
GAZE_OFFSETS = [(0, 0), (-GAZE, 0), (GAZE, 0), (0, -GAZE), (0, GAZE),
                (-GAZE, -GAZE), (GAZE, -GAZE), (-GAZE, GAZE), (GAZE, GAZE)]

# The WebUI companion's palette and metrics (templates/manager.html.ep). The
# bubble chrome, tail and listening ring/dot are drawn in Cairo with the same
# geometry; these rules dress the native controls inside them.
PANEL = "#1b1d21"
PANEL_2 = "#272a30"
LINE = "#3a3f47"
INK = "#e9e6dc"
CHAT_ME = "#2b4a33"
CHAT_THEM = "#24394f"
BUBBLE_W = 320
BUBBLE_R = 12
MENU_WIDTH = 232
MENU_MAX_HEIGHT = 468
VOICE_YELLOW = (255, 212, 0)
VOICE_BLUE = (110, 203, 255)
VOICE_GREEN = (53, 212, 97)
VOICE_RED = (255, 59, 48)

# The GTK widget paints a static SVG rather than persona_face.js's theatre;
# a relocation transition is a fade out at the old spot, a jump, and a fade
# in at the new one, paced per effect to match the JS durations.
RELOCATE_TRANSITION_EFFECTS = (
    "poof", "door", "shrink", "features", "twirl", "bubbles", "transporter")
RELOCATE_TRANSITION_MS = {
    "poof": 0.38,
    "door": 0.52,
    "shrink": 0.42,
    "features": 0.46,
    "twirl": 0.38,
    "bubbles": 0.46,
    "transporter": 0.56,
}
# The listening ring's pulse is 1.8 s (0.55 s while hearing): redrawing at
# 30 fps cost a measurable idle core while the face sat still. 10 fps for the
# calm ring and 15 fps while capturing/speaking is smooth enough; a hidden
# window does not animate at all. Only Active mode pulses the ring; Calm and
# Idle keep it a solid ring that still changes colour as he listens.
PULSE_IDLE_MS = 100
PULSE_ACTIVE_MS = 70

_CSS = """
window { background-color: transparent; }
#jawn_portrait { padding: 3px; border-radius: 52px; border: 3px solid transparent; }
#jawn_bubble_text { color: #e9e6dc; font-size: 13px; }
#jawn_bubble_open, #jawn_bubble_close, #jawn_bubble_mute {
    min-width: 22px; min-height: 22px; padding: 0;
    border-radius: 7px; border: 1px solid #3a3f47;
    background-color: #272a30; background-image: none; box-shadow: none;
    color: #e9e6dc; font-size: 14px;
}
#jawn_bubble_mute {
    padding: 0 5px; font-size: 11px;
}
#jawn_bubble_input {
    background-color: #272a30; background-image: none; color: #e9e6dc;
    border: 1px solid #3a3f47; border-radius: 8px;
    padding: 4px 8px; font-size: 13px; min-height: 20px; box-shadow: none;
}
#jawn_bubble_ask, #jawn_bubble_more, #jawn_bubble_less, #jawn_bubble_up, #jawn_bubble_down {
    padding: 3px 8px; min-height: 0; min-width: 0;
    border-radius: 999px; border: 1px solid #3a3f47;
    background-color: #272a30; background-image: none; box-shadow: none;
    color: #e9e6dc; font-size: 12px;
}
#jawn_bubble_you, #jawn_bubble_reply, #jawn_bubble_you_prev, #jawn_bubble_reply_prev {
    padding: 4px 8px; border-radius: 9px; border: 1px solid #3a3f47;
    color: #e9e6dc; font-size: 13px;
}
#jawn_bubble_you, #jawn_bubble_you_prev { background-color: #2b4a33; }
#jawn_panel_window { background-color: #1b1d21; }
#jawn_panel_header { background-color: #272a30; }
#jawn_panel_title { color: #e9e6dc; font-weight: bold; font-size: 14px; }
#jawn_panel_close, #jawn_panel_send {
    min-width: 24px; min-height: 24px; padding: 0 7px;
    border-radius: 7px; border: 1px solid #3a3f47;
    background-color: #272a30; background-image: none; box-shadow: none;
    color: #e9e6dc; font-size: 13px;
}
#jawn_panel_chat { background-color: #1b1d21; }
#jawn_panel_you, #jawn_panel_reply {
    padding: 6px 9px; border-radius: 9px; border: 1px solid #3a3f47;
    color: #e9e6dc; font-size: 13px;
}
#jawn_panel_you { background-color: #2b4a33; }
#jawn_panel_reply { background-color: #24394f; }
#jawn_panel_input {
    background-color: #272a30; background-image: none; color: #e9e6dc;
    border: 1px solid #3a3f47; border-radius: 8px;
    padding: 4px 8px; font-size: 13px; min-height: 20px; box-shadow: none;
}
#jawn_panel_status { color: #8a94a6; font-size: 12px; }
#jawn_menu_window { background-color: #1b1d21; border: 1px solid #3a3f47; border-radius: 10px; }
#jawn_menu_outer, #jawn_menu_scroll, #jawn_menu_box { background-color: #1b1d21; }
.jawn_menu_head { color: #8a94a6; font-size: 11px; padding: 6px 10px 2px 10px; }
.jawn_menu_row {
    padding: 5px 10px; min-height: 0; border: none; border-radius: 6px;
    background-color: transparent; background-image: none; box-shadow: none;
    color: #e9e6dc; font-size: 13px;
}
.jawn_menu_row:hover { background-color: #2b2f36; }
"""


def hex_rgb(value):
    value = str(value or "").lstrip("#")
    if len(value) != 6:
        return (0.0, 0.0, 0.0)
    return tuple(int(value[i:i + 2], 16) / 255.0 for i in (0, 2, 4))


def rounded_path(cr, x, y, w, h, radius):
    r = max(0.0, min(radius, w / 2.0, h / 2.0))
    cr.new_sub_path()
    cr.arc(x + w - r, y + r, r, -math.pi / 2, 0)
    cr.arc(x + w - r, y + h - r, r, 0, math.pi / 2)
    cr.arc(x + r, y + h - r, r, math.pi / 2, math.pi)
    cr.arc(x + r, y + r, r, math.pi, 3 * math.pi / 2)
    cr.close_path()


def ellipse_path(cr, cx, cy, rx, ry):
    cr.save()
    cr.translate(cx, cy)
    cr.scale(max(0.001, rx), max(0.001, ry))
    cr.arc(0, 0, 1, 0, 2 * math.pi)
    cr.restore()
    cr.close_path()


def _keyframe(t, start, peak):
    t = t - math.floor(t)
    if t < 0.5:
        u = t / 0.5
        e = (1.0 - math.cos(math.pi * u)) / 2.0
        return start + (peak - start) * e
    u = (t - 0.5) / 0.5
    e = (1.0 - math.cos(math.pi * u)) / 2.0
    return peak + (start - peak) * e

_SVG_VARS = {
    "thejawn-yellow": "#fbea00",
    "thejawn-ink": "#141414",
    "thejawn-white": "#ffffff",
    "accent": "#2a7fa0",
    "line": "#3a3f47",
}


def public_asset_root():
    """The public web root the painted raster face layers live under."""
    root = os.path.join(core_paths.default_jawn_dir(), "public")
    return root if os.path.isdir(root) else ""


def plain_svg(svg):
    """Resolve the face's CSS variables for librsvg.

    librsvg's CSS support is uneven for custom properties; the template's
    fallbacks are the house colours, so substituting them keeps the face right
    in the native widget.
    """
    text = str(svg or "")
    for name, value in _SVG_VARS.items():
        text = re.sub(r"var\(--%s(?:\s*,[^)]*)?\)" % re.escape(name),
                      value, text)
    return text


def day_index():
    now = datetime.datetime.now()
    return int(datetime.datetime(now.year, now.month, now.day,
                                 tzinfo=datetime.timezone.utc).timestamp() // 86400)


def svg_outfits(svg, fallback=None):
    """The wardrobe the face itself names; Jawn's template omits data-outfits.

    ``fallback`` is the server's wardrobe order (the wake reading) when it has
    landed; the module constant is the pre-fetch copy.
    """
    match = re.search(r'<svg[^>]*\bdata-outfits="([^"]*)"', str(svg or ""))
    if match:
        names = [name.strip() for name in match.group(1).split(",") if name.strip()]
        if names:
            return names
    if fallback:
        return list(fallback)
    return OUTFITS


def outfit_today(svg=None):
    outfits = svg_outfits(svg) if svg else OUTFITS
    return outfits[day_index() % len(outfits)]


def outfit_svg(svg, outfit):
    """Show one wardrobe group and hide the rest, as persona_face.js does."""
    outfits = svg_outfits(svg)
    chosen = outfit if outfit in outfits else (outfits[0] if outfits else "plain")

    def one(match):
        name = match.group(1)
        rest = re.sub(r"\s*style=\"[^\"]*\"", "", match.group(2) or "")
        if name != chosen:
            rest += ' style="display:none"'
        return "<g data-outfit=\"%s\"%s>" % (name, rest)

    return re.sub(r'<g data-outfit="([^"]+)"([^>]*)>', one, str(svg or ""))


def blink_svg(svg):
    return str(svg or "").replace('transform="translate(0 -34)"',
                                  'transform="translate(0 0)"')


def gaze_svg(svg, dx, dy):
    """Slide both pupils in the same direction, as the web rig's gaze does."""
    if not dx and not dy:
        return str(svg or "")
    shift = ' transform="translate(%s %s)"' % (dx, dy)
    text = str(svg or "")
    for name in ("thejawn-pupil-left", "thejawn-pupil-right"):
        text = text.replace('<g id="%s">' % name,
                            '<g id="%s"%s>' % (name, shift))
    return text


def hearing_svg(svg):
    # Wide pupils and raised brows: the "I heard you" pose.
    text = str(svg or "").replace('r="4.5"', 'r="5.8"')
    text = text.replace('d="M 79 88 Q 86 84 93 88"', 'd="M 79 86 Q 86 81 93 86"')
    text = text.replace('d="M 97 88 Q 104 84 111 88"', 'd="M 97 86 Q 104 81 111 86"')
    return text


def face_pixbuf(svg, width=FACE_W, height=FACE_H):
    text = plain_svg(svg)
    # Painted raster layers use web-root hrefs; librsvg reads files, so point
    # them at the public tree for the fallback renderer.
    root = public_asset_root()
    if root:
        text = re.sub(r'href="(/images/[^"]+)"',
                      lambda m: 'href="file://' + os.path.join(root, m.group(1).lstrip("/")) + '"',
                      text)
    handle = Rsvg.Handle.new_from_data(text.encode("utf-8"))
    surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, width, height)
    ctx = cairo.Context(surface)
    ctx.scale(width / 200.0, height / 240.0)
    handle.render_cairo(ctx)
    surface.flush()
    return Gdk.pixbuf_get_from_surface(surface, 0, 0, width, height)


def face_cairo_pixbuf(svg, state=None, width=FACE_W, height=FACE_H):
    """Render one face pose with the native cairo rig as a GdkPixbuf."""
    if face_cairo is None:
        raise RuntimeError("face_cairo is unavailable")
    merged = dict(state or {})
    root = public_asset_root()
    if root and not merged.get("asset_root"):
        merged["asset_root"] = root
    surface = face_cairo.render_surface(svg, merged, width, height)
    surface.flush()
    pixbuf = Gdk.pixbuf_get_from_surface(surface, 0, 0, width, height)
    if pixbuf is None:
        raise RuntimeError("could not copy the cairo face to a pixbuf")
    return pixbuf


def pixbuf_frame_inset(pixbuf):
    """The transparent padding inside a rendered face, in pixels per side.

    The listening ring and every edge clamp used to treat the whole
    FACE_W x FACE_H box as the character, so the painted figure (often a
    quarter narrower than the box) could not reach a screen edge. Scanning
    the rendered pixbuf's alpha gives the figure's own frame on any
    character or outfit; no alpha (or no pixbuf yet) is no padding.
    """
    zero = {"left": 0, "top": 0, "right": 0, "bottom": 0}
    try:
        if pixbuf is None or not pixbuf.get_has_alpha():
            return zero
        width, height = pixbuf.get_width(), pixbuf.get_height()
        if width <= 0 or height <= 0:
            return zero
        pixels = pixbuf.get_pixels()
        stride = pixbuf.get_rowstride()
        channels = pixbuf.get_n_channels()
        alpha_at = channels - 1
        left, top, right, bottom = width, height, -1, -1
        for y in range(height):
            row = y * stride
            for x in range(width):
                if pixels[row + x * channels + alpha_at] > 8:
                    if x < left:
                        left = x
                    if x > right:
                        right = x
                    if y < top:
                        top = y
                    if y > bottom:
                        bottom = y
        if right < 0:
            return zero
        return {"left": left, "top": top,
                "right": width - 1 - right, "bottom": height - 1 - bottom}
    except Exception:
        return zero


try:  # a real global pointer listener turns gazing into an event
    try:
        from .pointer import PointerListener, gaze_for
    except ImportError:
        from jawnos_desktop.pointer import PointerListener, gaze_for
except ImportError:  # a copy of this file without the listener still runs
    PointerListener = None
    gaze_for = None

try:  # OS-level windows and accessible controls/text under the overlay
    try:
        from .desktop_obstacles import DesktopElementReader, DesktopObstacleWatcher
    except ImportError:
        from jawnos_desktop.desktop_obstacles import (
            DesktopElementReader, DesktopObstacleWatcher)
except ImportError:  # a copy without the reader still runs
    DesktopElementReader = None
    DesktopObstacleWatcher = None


def position_path():
    return os.path.join(core_paths.config_dir(), "voice-widget.json")


def pid_path():
    return os.path.join(core_paths.state_dir(), "voice-widget.pid")


def mute_paths():
    """Every directory the desktop voice listener may read voice-mute from."""
    dirs = [core_paths.state_dir(),
            os.path.join(core_paths.home(), ".local", "state", "jawnos")]
    seen = []
    for directory in dirs:
        if directory and directory not in seen:
            seen.append(directory)
    return seen


def signal_speech_mute():
    """Write the token the desktop voice listener polls for its own Piper
    playback. The manager route also stops server and page speech; this local
    token keeps the widget's Mute working even when that request cannot land."""
    token = "%d-%s\n" % (int(time.time()), os.urandom(6).hex())
    for directory in mute_paths():
        try:
            os.makedirs(directory, exist_ok=True)
            path = os.path.join(directory, "voice-mute")
            tmp = path + ".tmp.%d" % os.getpid()
            with open(tmp, "w", encoding="utf-8") as fh:
                fh.write(token)
            os.replace(tmp, path)
        except OSError:
            pass


def log_path():
    return os.path.join(core_paths.state_dir(), "voice-widget.log")


def face_slug(character):
    """A filesystem-safe name for one character's cached face."""
    slug = re.sub(r"[^a-z0-9]+", "-", str(character or "").lower())
    return slug.strip("-") or "face"


def face_cache_path(character=""):
    """Per-character face cache; the house face keeps the old file name."""
    character = str(character or "")
    if not character:
        return os.path.join(core_paths.state_dir(), "voice-widget-face.svg")
    return os.path.join(core_paths.state_dir(),
                        "voice-widget-face-%s.svg" % face_slug(character))


def layout_content(layout):
    """The layout facts the widget draws, without the report's own `at` clock.

    A heartbeat that only bumps `at` must not wake the widget or move it, so
    both the manager's write guard and the inotify handler compare this.
    """
    if not isinstance(layout, dict):
        return None
    content = dict(layout)
    content.pop("at", None)
    return content


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read()
    except OSError:
        return ""


def write_text(path, text):
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(str(text))
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError:
        pass


def svg_character(svg):
    match = re.search(r'<svg[^>]*\bdata-character="([^"]+)"', str(svg or ""))
    return match.group(1) if match else ""


def pid_alive(pid):
    """True when the pid names a process that is still alive."""
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return False
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    try:
        with open("/proc/%d/stat" % pid, "r", encoding="utf-8") as fh:
            state = fh.read().rsplit(")", 1)[-1].split()
        if state and state[0] == "Z":
            return False
    except (OSError, IndexError):
        pass
    return True


def pid_is_widget(pid):
    """True when the pid is a floating Jawn, not a recycled pid."""
    if not pid_alive(pid):
        return False
    try:
        with open("/proc/%d/cmdline" % int(pid), "rb") as fh:
            cmdline = fh.read().decode("utf-8", "replace")
    except OSError:
        return True
    return ("jawnos-voice-widget" in cmdline
            or "jawnos_desktop.widget" in cmdline)


def write_pid():
    os.makedirs(os.path.dirname(pid_path()), exist_ok=True)
    with open(pid_path(), "w", encoding="utf-8") as fh:
        fh.write(str(os.getpid()) + "\n")
    os.chmod(pid_path(), 0o600)


def clear_pid():
    try:
        os.unlink(pid_path())
    except OSError:
        pass


def read_layout():
    try:
        with open(position_path(), "r", encoding="utf-8") as fh:
            data = json.load(fh)
        left = int(data.get("left"))
        top = int(data.get("top"))
        spots = data.get("spots") if isinstance(data.get("spots"), list) else []
        return left, top, spots, bool(data.get("manual"))
    except (OSError, ValueError, TypeError):
        return None, None, [], False


def save_layout(left, top, spots=None, manual=False, at=None):
    try:
        os.makedirs(os.path.dirname(position_path()), exist_ok=True)
        tmp = position_path() + ".tmp"
        try:
            stamp = int(at) if at is not None else int(time.time() * 1000)
        except (TypeError, ValueError):
            stamp = int(time.time() * 1000)
        payload = {
            "left": int(left),
            "top": int(top),
            "spots": list(spots or []),
            "manual": bool(manual),
            # When this spot was taken, so adaptive can order it against the
            # page's own drop (the page stamps its copy in milliseconds too).
            "at": stamp,
        }
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(payload, fh)
        os.chmod(tmp, 0o600)
        os.replace(tmp, position_path())
    except OSError:
        pass


def read_layout_stamp():
    """When the saved spot was taken, on the page's millisecond clock."""
    try:
        with open(position_path(), "r", encoding="utf-8") as fh:
            data = json.load(fh)
        return int(data.get("at") or 0)
    except (OSError, ValueError, TypeError, AttributeError):
        return 0


# --- the circled-area gesture ---------------------------------------------
# While the face is dragged, the pointer trail is watched for a circle: the
# cumulative heading change is the sweep. At 90 degrees the fitted circle
# starts being drawn; at 330 degrees net sweep the circle is complete and
# the bounding box of the trail is the area he looks at. This mirrors
# thejawnCompanionCircle* in the WebUI companion and the Android overlay's
# native drag tracker; keep the thresholds in step.
CIRCLE_START_DEG = 90.0
CIRCLE_COMPLETE_DEG = 330.0
# Closing the loop counts too: a coarse trail undershoots the heading
# sweep, so returning near the start after this much sweep completes it.
CIRCLE_CLOSE_DEG = 270.0
# Backtracking cancels: once green, unwinding this much sweep against the
# peak turns the circle yellow again and the release is a plain drop.
CIRCLE_CANCEL_DEG = 45.0
CIRCLE_MIN_STEP = 4.0
# Both box sides must reach this before a circle counts as readable.
CIRCLE_MIN_SPAN = 100.0


def circle_new(step=CIRCLE_MIN_STEP):
    return {"points": [], "sweep": 0.0, "heading": None,
            "started": False, "complete": False, "step": float(step),
            "dir": 0, "peak": 0.0, "cancelled": False, "shape": None}


def circle_classify(points):
    """'circle', 'ellipse', 'square' or 'rectangle' for a closed trail, else None.

    Mirrors thejawnCompanionShapeClassify in the WebUI companion: mean
    distance to the ideal rectangle perimeter versus the ideal ellipse,
    closer ideal wins, so a wobbly hand-drawn rectangle still reads as one."""
    pts = [(float(pt[0]), float(pt[1])) for pt in (points or [])]
    if len(pts) < 12:
        return None
    xs = [pt[0] for pt in pts]
    ys = [pt[1] for pt in pts]
    x0, x1, y0, y1 = min(xs), max(xs), min(ys), max(ys)
    w, h = x1 - x0, y1 - y0
    if w < 1 or h < 1:
        return None
    cx, cy, rx, ry = (x0 + x1) / 2.0, (y0 + y1) / 2.0, w / 2.0, h / 2.0
    edges = ((x0, y0, x1, y0), (x1, y0, x1, y1),
             (x1, y1, x0, y1), (x0, y1, x0, y0))

    def seg_dist(px, py, ax, ay, bx, by):
        vx, vy = bx - ax, by - ay
        len_sq = vx * vx + vy * vy
        t = 0.0 if len_sq == 0 else ((px - ax) * vx + (py - ay) * vy) / len_sq
        t = max(0.0, min(1.0, t))
        return math.hypot(px - (ax + t * vx), py - (ay + t * vy))

    d_rect = 0.0
    d_ellipse = 0.0
    for px, py in pts:
        d_rect += min(seg_dist(px, py, *edge) for edge in edges)
        nx, ny = (px - cx) / rx, (py - cy) / ry
        s = math.hypot(nx, ny)
        if s > 1e-9:
            d_ellipse += math.hypot(px - (cx + (px - cx) / s),
                                    py - (cy + (py - cy) / s))
    d_rect /= len(pts)
    d_ellipse /= len(pts)
    squareish = 0.82 <= w / h <= 1.22
    if d_rect <= d_ellipse:
        return "square" if squareish else "rectangle"
    return "circle" if squareish else "ellipse"


def circle_box(state):
    pts = (state or {}).get("points") or []
    if not pts:
        return None
    xs = [pt[0] for pt in pts]
    ys = [pt[1] for pt in pts]
    return (min(xs), min(ys), max(xs), max(ys))


def circle_add(state, x, y):
    if not state:
        return state
    pts = state["points"]
    if pts:
        lx, ly = pts[-1]
        dx, dy = float(x) - lx, float(y) - ly
        if math.hypot(dx, dy) < state["step"]:
            return state
        heading = math.atan2(dy, dx)
        if state["heading"] is not None:
            delta = heading - state["heading"]
            while delta > math.pi:
                delta -= 2 * math.pi
            while delta < -math.pi:
                delta += 2 * math.pi
            state["sweep"] += math.degrees(delta)
        state["heading"] = heading
    pts.append((float(x), float(y)))
    box = circle_box(state)
    span = max(box[2] - box[0], box[3] - box[1]) if box else 0.0
    if abs(state["sweep"]) >= CIRCLE_START_DEG and span >= CIRCLE_MIN_SPAN:
        state["started"] = True
    if state["started"]:
        if not state.get("dir"):
            state["dir"] = 1 if state["sweep"] >= 0 else -1
        signed = state["sweep"] * state["dir"]
        if signed > state.get("peak", 0.0):
            state["peak"] = signed
        if state["complete"] and state["peak"] - signed >= CIRCLE_CANCEL_DEG:
            state["complete"] = False
            state["cancelled"] = True
    if state["started"] and not state.get("cancelled") and box \
            and box[2] - box[0] >= CIRCLE_MIN_SPAN \
            and box[3] - box[1] >= CIRCLE_MIN_SPAN:
        sweep = abs(state["sweep"])
        fx, fy = pts[0]
        closed = sweep >= CIRCLE_CLOSE_DEG - 5.0 and math.hypot(float(x) - fx, float(y) - fy) \
            <= max(30.0, min(box[2] - box[0], box[3] - box[1]) * 0.25)
        if sweep >= CIRCLE_COMPLETE_DEG or closed:
            state["complete"] = True
            state["shape"] = circle_classify(pts)
    return state


def circle_fit(points):
    """Algebraic (Kasa) circle fit: (cx, cy, r) or None when degenerate."""
    pts = list(points or [])
    n = len(pts)
    if n < 8:
        return None
    sx = sum(pt[0] for pt in pts)
    sy = sum(pt[1] for pt in pts)
    sxx = sum(pt[0] ** 2 for pt in pts)
    syy = sum(pt[1] ** 2 for pt in pts)
    sxy = sum(pt[0] * pt[1] for pt in pts)
    sz = sum(pt[0] ** 2 + pt[1] ** 2 for pt in pts)
    sxz = sum(pt[0] * (pt[0] ** 2 + pt[1] ** 2) for pt in pts)
    syz = sum(pt[1] * (pt[0] ** 2 + pt[1] ** 2) for pt in pts)
    a = [[sxx, sxy, sx, sxz], [sxy, syy, sy, syz], [sx, sy, float(n), sz]]
    for i in range(3):
        piv = max(range(i, 3), key=lambda r: abs(a[r][i]))
        if abs(a[piv][i]) < 1e-9:
            return None
        a[i], a[piv] = a[piv], a[i]
        div = a[i][i]
        a[i] = [v / div for v in a[i]]
        for r in range(3):
            if r != i:
                factor = a[r][i]
                a[r] = [v - factor * w for v, w in zip(a[r], a[i])]
    cx, cy = a[0][3] / 2.0, a[1][3] / 2.0
    rad_sq = a[2][3] + (a[0][3] ** 2 + a[1][3] ** 2) / 4.0
    if rad_sq <= 0:
        return None
    return (cx, cy, math.sqrt(rad_sq))


def capture_form(capture, op):
    """The look route fields for one action on a held capture."""
    capture = capture if isinstance(capture, dict) else {}
    form = {"op": op}
    kind = str(capture.get("kind") or "")
    text = str(capture.get("text") or "").strip()
    if kind == "text" and text:
        form["text"] = text
        return form
    image = str(capture.get("image") or "")
    if image:
        form["image"] = image
    shape = str(capture.get("shape") or "")
    if shape in ("circle", "ellipse", "square", "rectangle"):
        form["shape"] = shape
    return form


def image_bytes(image):
    """Decode a base64 picture, with or without a data: URI prefix."""
    text = str(image or "")
    if text.startswith("data:") and "," in text:
        text = text.split(",", 1)[1]
    try:
        return base64.b64decode(text)
    except Exception:
        return b""


def context_payload(front_app, layout, character="", device_uuid=""):
    """The tap context for /manager/thejawn/context from the layout push."""
    layout = layout if isinstance(layout, dict) else {}
    app = str(front_app or layout.get("front") or "").strip()
    title = str(layout.get("title") or "").strip()
    url = str(layout.get("url") or "").strip()
    if not title or not url:
        for window in layout.get("windows") or []:
            if not isinstance(window, dict):
                continue
            key = str(window.get("app") or window.get("key")
                      or window.get("id") or "")
            if app and key and key != app:
                continue
            if not title:
                title = str(window.get("title") or "").strip()
            if not url:
                url = str(window.get("url") or window.get("src") or "").strip()
            if title or url:
                break
    payload = {}
    if app:
        payload["app"] = app
    if title:
        payload["title"] = title
    if url:
        payload["url"] = url
    if character:
        payload["character"] = str(character)
    if device_uuid:
        payload["device_uuid"] = str(device_uuid)
    return payload


def thread_exchanges(turns, limit=2):
    """Pair a thread's oldest->newest turns into (you, reply) exchanges."""
    pairs = []
    pending = None
    for turn in turns if isinstance(turns, list) else []:
        if not isinstance(turn, dict):
            continue
        role = str(turn.get("role") or "")
        content = str(turn.get("content") or "").strip()
        if not content:
            continue
        if role == "user":
            if pending is not None:
                pairs.append((pending, ""))
            pending = content
        elif role in ("assistant", "guide"):
            if pending is not None:
                pairs.append((pending, content))
                pending = None
            else:
                pairs.append(("", content))
    if pending is not None:
        pairs.append((pending, ""))
    if limit and len(pairs) > limit:
        pairs = pairs[-limit:]
    return pairs


def panel_action_sig(action):
    """A stable signature of a proposed action for the loop repeat guard."""
    if not isinstance(action, dict):
        return ""
    skip = {"expect", "thinking", "model", "final", "raw"}

    def clean(value):
        if isinstance(value, dict):
            return {k: clean(v) for k, v in sorted(value.items()) if k not in skip}
        if isinstance(value, list):
            return [clean(v) for v in value]
        return value

    try:
        return json.dumps(clean(action), sort_keys=True, separators=(",", ":"))
    except Exception:
        return str(action.get("action") or "")


def panel_turns(turns, limit=24):
    """The floating chat panel's clean conversation turns, oldest first."""
    out = []
    for turn in turns if isinstance(turns, list) else []:
        if not isinstance(turn, dict):
            continue
        role = str(turn.get("role") or "")
        content = str(turn.get("content") or "").strip()
        if role not in ("user", "assistant") or not content:
            continue
        if role == "assistant" and content[:1] in ("{", "["):
            continue
        out.append({"role": role, "content": content})
    if limit and len(out) > limit:
        out = out[-limit:]
    return out



class FloatingJawn:
    def __init__(self, log, desktop_pid=0):
        self.log = log
        self.desktop_pid = int(desktop_pid or 0)
        self.desktop_timer = 0
        # A shell that just forked us may not have written its pid marker yet;
        # give it a moment before deciding it is gone.
        self.desktop_grace = time.time() + 4.0
        self.client = usage.ManagerClient(logger=log)
        self.face_client = usage.ManagerClient(logger=log)
        # The spot report has its own client and a lock: it is posted from a
        # thread on a drag, and it must never queue behind (or delay) the poll
        # loop's own requests.
        self.spot_client = usage.ManagerClient(logger=log)
        self.spot_lock = threading.Lock()
        self.spot_sent = None
        # When this window last took a new spot, on the same millisecond clock
        # the page stamps its own drops with.
        self.spot_at = 0
        self.window = None
        # Wayland: the face is a wlr-layer-shell overlay positioned by margins;
        # win_pos tracks what window.move() would have held on X11.
        self.layer_shell = False
        self.win_pos = (0, 0)
        self.drag_press_local = None
        # The face's spot on the glass, remembered while the window is hidden.
        self.face_pos = None
        self.face = None
        self.portrait = None
        self.bubble = None
        self.listening = False
        self.was_listening = False
        self.status = "active"
        self.size = "medium"
        self.face_w = FACE_W
        self.face_h = FACE_H
        self.surface = "desktop"
        self.fullscreen_hidden = False
        self.adaptive_hidden = False
        # The last blocked/soft verdict, so the movement log records a state
        # change instead of every 500ms avoidance tick.
        self.avoid_blocked = False
        self.avoid_soft = False
        self.mode_label = "Hey Jawn"
        self.last_heard = ""
        self.last_reply = ""
        self.last_error = ""
        self.state_loaded = False
        self.bubble_timer = 0
        self.bubble_voice = False
        self._bubble_typing = False
        # Bubble Ask turns: a generation per typed question (a late reply
        # to a superseded one is dropped, never painted), its watchdog,
        # the last settled exchange for follow-up context, and the
        # one-shot voice ask (empty entry) waiting on the wake listener.
        self.bubble_generation = 0
        self.bubble_watchdog = 0
        self.bubble_last_you = ""
        self.bubble_last_reply = ""
        self.bubble_oneshot = False
        self.bubble_oneshot_timer = 0
        # The held circle capture (masked PNG kept locally) and the bubble's
        # action rows: capture actions, screenshot app chooser, context chips.
        self.capture = None
        self.bubble_capture = None
        self.capture_actions = None
        self.capture_buttons = {}
        self.capture_shot = None
        self.capture_shot_entry = None
        self.capture_suggest_box = None
        self.capture_suggest_timer = 0
        self.capture_suggest_gen = 0
        self.bubble_context_data = None
        self.bubble_context = None
        self.bubble_context_label = None
        self.bubble_context_actions = None
        self.bubble_context_gen = 0
        self.bubble_thread_gen = 0
        self.panel_window = None
        self.panel_list = None
        self.panel_scroll = None
        self.panel_entry = None
        self.panel_status = None
        self.panel_turns = []
        self.panel_generation = 0
        self.panel_thread_gen = 0
        self.panel_loading = False
        # The unsolicited server line on show, for verdict acks: its id while
        # verdicts ride it, its text, the first-fetch baseline stamp, and the
        # id last closed by hand so a poll does not resurrect it.
        self.bubble_verdict_id = ""
        # The server line id on show, verdict or notice: the cross settles it
        # everywhere and a tap-close hides that id, not just verdict lines.
        self.bubble_shown_id = ""
        self.bubble_line_text = ""
        self.bubble_line_kind = ""
        self.bubble_line_id = ""
        self.bubble_line_ts = 0
        self.bubble_baseline_seen = False
        self.bubble_baseline_id = ""
        self.bubble_dismissed_id = ""
        self.bubble_exchange_at = 0
        self.tap_timer = 0
        self.last_tap_at = 0.0
        self.dot = None
        self.canvas = None
        self.voice_started = 0.0
        self.drag = None
        self.drag_moved = False
        self.drag_speed = 0.0
        self.drag_distance = 0.0
        self.drag_started_at = 0.0
        self.drag_last_at = 0.0
        self.drag_last_x = 0.0
        self.drag_last_y = 0.0
        self.drag_left = 0
        self.drag_top = 0
        self.circle = None
        self.circle_window = None
        self.circle_area = None
        self.menu_window = None
        self.menu_box = None
        self.menu_scroll = None
        self.menu_backdrop = None
        self.stop_event = threading.Event()
        self.layout_lock = threading.Lock()
        self.layout = {}
        self.layout_at = 0.0
        self.layout_monitor = None
        self.obstacle_watcher = None
        self.spots = []
        self.manual_spot = None
        self.manual_obstacles = None
        self.bubble_anchor = None
        self.bubble_anchor_gen = 0
        # Face position (face coords) an escape pushed him off, or None when
        # he stands on a spot of his own choosing. The avoid pass checks it
        # on every layout: the first ranked spot (#1-#3) to clear is home.
        self.displaced_from = None
        self.displaced_manual = False
        # Rapid hover over the face is a "not here" hint: the meter fills on
        # fast pointer samples while over him and the hinted spot is shunned
        # for a while so an escape or a return does not come straight back.
        self.tickle_heat = 0.0
        self.tickle_at = 0.0
        self.tickle_last = None
        self.hint_spot = None
        self.greeting_count = 0
        self.greeting_last = ""
        # The shared companion spec arrives on the wake reading; until the
        # first one lands these stay None and the module fallbacks below are
        # used, so a tap or a redraw never waits on a fetch.
        self.greetings = None
        self.outfits = None
        self.sizes = None
        self.avoid_timer = 0
        self.raise_timer = 0
        self.blocked_since = 0.0
        self.avoid_last_move = 0.0
        self.fling_until = 0.0
        self.glide_timer = 0
        self.glide_from = None
        self.glide_to = None
        self.glide_started = 0.0
        self.transition_timer = 0
        self.transition_to = None
        self.transition_jumped = False
        self.transition_started = 0.0
        self.transition_duration = 0.38
        self.relocate_transition_count = 0
        self.quitting = False
        self.face_loaded = False
        self.svg_text = ""
        self.face_character = ""
        self.character_choice = "jawn"
        self.face_requested = ""
        self.front_app = ""
        self.app_character = ""
        self.outfit = ""
        self.pix_normal = None
        self.pix_blink = None
        self.pix_hearing = None
        self.pix_gaze = {}
        self.gaze_x = 0
        self.gaze_y = 0
        self.blinking = False
        self.speaking = False
        self.speak_timer = 0
        self.speak_started = 0.0
        self.pointer_timer = 0
        self.pointer_listener = 0
        self.pointer_last_at = 0.0
        self.capturing = False
        self.understood = False
        self.failed = False
        self.poll_event = threading.Event()
        self.was_capturing = False
        self.was_busy = False
        self.blink_timer = 0
        self.pulse_timer = 0
        self.pulse_on = False

    # ---- Wayland layer-shell / window placement --------------------------

    def _display_is_wayland(self):
        try:
            return str(Gdk.Display.get_default().get_name() or "").startswith("wayland")
        except Exception:
            return False

    def _init_layer_shell(self, window, namespace, keyboard=False, edges=None):
        """Attach a GTK window to wlr-layer-shell on Wayland.

        The face used X11's NOTIFICATION type hint, keep-above, stick and
        window.move() for its stacking and its spot on the glass; Wayland has
        none of those. gtk-layer-shell puts it in the overlay layer (above
        native windows), keeps it from taking focus, and positions it with
        margins. Returns True when attached; X11 keeps the old path.
        """
        if GtkLayerShell is None or not self._display_is_wayland():
            return False
        try:
            GtkLayerShell.init_for_window(window)
            GtkLayerShell.set_namespace(window, namespace)
            GtkLayerShell.set_layer(window, GtkLayerShell.Layer.OVERLAY)
            GtkLayerShell.set_exclusive_zone(window, -1)
            GtkLayerShell.set_keyboard_mode(
                window,
                GtkLayerShell.KeyboardMode.ON_DEMAND if keyboard
                else GtkLayerShell.KeyboardMode.NONE)
            edges = edges or (GtkLayerShell.Edge.LEFT, GtkLayerShell.Edge.TOP)
            for edge in edges:
                GtkLayerShell.set_anchor(window, edge, True)
            return True
        except Exception as exc:
            self.log.warning("layer-shell unavailable: %s", exc)
            return False

    def _window_origin(self):
        """The window's top-left on the glass: tracked margins on Wayland."""
        if self.layer_shell:
            return self.win_pos
        try:
            return self.window.get_position()
        except Exception:
            return self.win_pos

    def _move_window(self, left, top):
        """Move the window origin: layer margins on Wayland, move() on X11."""
        left, top = int(round(left)), int(round(top))
        self.win_pos = (left, top)
        if not self.window:
            return
        if self.layer_shell:
            try:
                GtkLayerShell.set_margin(
                    self.window, GtkLayerShell.Edge.LEFT, left)
                GtkLayerShell.set_margin(
                    self.window, GtkLayerShell.Edge.TOP, top)
            except Exception:
                pass
            return
        self.window.move(left, top)

    # ---- construction ----------------------------------------------------

    def build(self):
        window = Gtk.Window(type=Gtk.WindowType.TOPLEVEL)
        window.set_title("Jawn")
        window.set_decorated(False)
        window.set_resizable(False)
        self.layer_shell = self._init_layer_shell(window, "jawnos-voice")
        if not self.layer_shell:
            window.set_keep_above(True)
            window.set_skip_taskbar_hint(True)
            window.set_skip_pager_hint(True)
            # The notification layer stays above a focused, maximized desktop page
            # and an active terminal without taking focus. A dock layer was still
            # buried under the active terminal on XFCE; this layer is the one that
            # keeps a desktop ornament on the glass.
            window.set_type_hint(Gdk.WindowTypeHint.NOTIFICATION)
            window.stick()
        # A desk ornament, not a dialog: mapping him, or rebuilding him on a
        # page reload, must never take the keyboard away from another window.
        # _set_bubble_typing_focus lifts this only while the Ask entry is
        # wanted, and _hide_bubble puts it back.
        window.set_accept_focus(False)
        window.set_focus_on_map(False)
        window.set_can_focus(False)
        window.set_app_paintable(True)
        if not self.layer_shell:
            window.stick()
        screen = window.get_screen()
        visual = screen.get_rgba_visual()
        if visual and screen.is_composited():
            window.set_visual(visual)
        window.connect("destroy", self._on_destroy)
        window.connect("button-press-event", self._on_window_press)
        window.add_events(Gdk.EventMask.ENTER_NOTIFY_MASK
                          | Gdk.EventMask.LEAVE_NOTIFY_MASK
                          | Gdk.EventMask.POINTER_MOTION_MASK
                          | Gdk.EventMask.BUTTON1_MOTION_MASK)
        window.connect("enter-notify-event", self._bubble_interacted)
        window.connect("motion-notify-event", self._bubble_interacted)
        window.connect("motion-notify-event", self._on_local_pointer_motion)
        window.connect("leave-notify-event", self._on_local_pointer_leave)

        provider = Gtk.CssProvider()
        provider.load_from_data(_CSS.encode("utf-8"))
        Gtk.StyleContext.add_provider_for_screen(
            screen, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

        # One transparent Cairo surface under the whole widget draws the
        # WebUI's bubble chrome/tail and the listening ring/dot; the native
        # widgets ride above it as the bubble's controls. The outer box stays
        # the full window so the ring/glow/shadow have room in its margins.
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.canvas = outer
        outer.connect("draw", self._draw_companion)
        window.add(outer)
        # The bubble and the face stand side by side. A bubble packed underneath
        # grows the window downward, off the bottom of the glass; one that opens
        # to the left or the right only uses room the screen already has.
        self.row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        self.row.set_margin_start(16)
        self.row.set_margin_end(16)
        self.row.set_margin_top(16)
        self.row.set_margin_bottom(16)
        outer.pack_start(self.row, False, False, 0)

        # The exact WebUI bubble: top-right open/close, text or the last pair
        # of chat bubbles, the full-width composer and the Ask/More/Less row.
        # The card, border, shadow and tail are painted by _draw_companion.
        self.bubble = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self.bubble.set_name("jawn_bubble")
        self.bubble.set_size_request(BUBBLE_W, -1)
        self.bubble.set_valign(Gtk.Align.CENTER)
        self.bubble.set_no_show_all(True)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        content.set_margin_start(13)
        content.set_margin_end(13)
        content.set_margin_top(11)
        content.set_margin_bottom(11)
        self.bubble_content = content
        self.bubble.pack_start(content, True, True, 0)

        self.bubble_top = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        self.bubble_top.set_halign(Gtk.Align.END)
        self.bubble_top.set_margin_bottom(5)
        self.bubble_open = Gtk.Button(label="\u2922")
        self.bubble_open.set_name("jawn_bubble_open")
        self.bubble_open.set_relief(Gtk.ReliefStyle.NONE)
        self.bubble_open.set_size_request(24, 24)
        self.bubble_open.set_tooltip_text("Open the Guide chat")
        self.bubble_open.connect("clicked", self._bubble_open)
        self.bubble_mute = Gtk.Button(label="Mute")
        self.bubble_mute.set_name("jawn_bubble_mute")
        self.bubble_mute.set_relief(Gtk.ReliefStyle.NONE)
        self.bubble_mute.set_size_request(24, 24)
        self.bubble_mute.set_tooltip_text("Mute the reply that is speaking")
        self.bubble_mute.connect("clicked", self._bubble_mute)
        self.bubble_close = Gtk.Button(label="\u00d7")
        self.bubble_close.set_name("jawn_bubble_close")
        self.bubble_close.set_relief(Gtk.ReliefStyle.NONE)
        self.bubble_close.set_size_request(24, 24)
        self.bubble_close.connect("clicked", self._bubble_close)
        self.bubble_top.pack_start(self.bubble_open, False, False, 0)
        self.bubble_top.pack_start(self.bubble_mute, False, False, 0)
        self.bubble_top.pack_start(self.bubble_close, False, False, 0)
        content.pack_start(self.bubble_top, False, False, 0)

        self.bubble_text = Gtk.Label()
        self.bubble_text.set_name("jawn_bubble_text")
        self.bubble_text.set_line_wrap(True)
        self.bubble_text.set_max_width_chars(34)
        self.bubble_text.set_xalign(0)
        content.pack_start(self.bubble_text, False, False, 0)

        # Circle capture actions (Read / Copy / Screenshot / Translate / Detect)
        # and the Screenshot app chooser. Hidden until a capture is held.
        self.bubble_capture = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self.bubble_capture.set_name("jawn_bubble_capture")
        self.bubble_capture.set_margin_top(6)
        self.capture_actions = Gtk.FlowBox()
        self.capture_actions.set_name("jawn_bubble_capture_actions")
        self.capture_actions.set_selection_mode(Gtk.SelectionMode.NONE)
        self.capture_actions.set_max_children_per_line(3)
        self.capture_actions.set_column_spacing(4)
        self.capture_actions.set_row_spacing(4)
        for action, label in (
                ("read", "Read"), ("copy", "Copy"),
                ("screenshot", "Screenshot"), ("translate", "Translate"),
                ("detect", "Detect")):
            button = Gtk.Button(label=label)
            button.set_name("jawn_bubble_capture_" + action)
            button.set_relief(Gtk.ReliefStyle.NONE)
            button.connect("clicked",
                           lambda _b, op=action: self._capture_action(op))
            self.capture_buttons[action] = button
            self.capture_actions.add(button)
        self.bubble_capture.pack_start(
            self.capture_actions, False, False, 0)
        self.capture_shot = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self.capture_shot.set_name("jawn_bubble_capture_shot")
        self.capture_shot_entry = Gtk.Entry()
        self.capture_shot_entry.set_name("jawn_bubble_capture_app")
        self.capture_shot_entry.set_placeholder_text(
            "App name (leave empty for Camera)")
        self.capture_shot_entry.connect("changed", self._capture_suggest_changed)
        self.capture_shot_entry.connect(
            "activate", lambda _e: self._capture_save_app())
        self.capture_suggest_box = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL, spacing=2)
        self.capture_suggest_box.set_name("jawn_bubble_capture_suggest")
        shot_buttons = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        shot_save = Gtk.Button(label="Save")
        shot_save.set_name("jawn_bubble_capture_save")
        shot_save.set_relief(Gtk.ReliefStyle.NONE)
        shot_save.connect("clicked", lambda *_a: self._capture_save_app())
        shot_cancel = Gtk.Button(label="Cancel")
        shot_cancel.set_name("jawn_bubble_capture_cancel")
        shot_cancel.set_relief(Gtk.ReliefStyle.NONE)
        shot_cancel.connect("clicked", lambda *_a: self._capture_shot_close())
        shot_buttons.pack_start(shot_save, False, False, 0)
        shot_buttons.pack_start(shot_cancel, False, False, 0)
        self.capture_shot.pack_start(
            self.capture_shot_entry, False, False, 0)
        self.capture_shot.pack_start(
            self.capture_suggest_box, False, False, 0)
        self.capture_shot.pack_start(shot_buttons, False, False, 0)
        self.bubble_capture.pack_start(self.capture_shot, False, False, 0)
        content.pack_start(self.bubble_capture, False, False, 0)

        self.bubble_chat = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self.bubble_chat.set_margin_bottom(6)
        self.bubble_you = Gtk.Label()
        self.bubble_you.set_name("jawn_bubble_you")
        self.bubble_you.set_line_wrap(True)
        self.bubble_you.set_max_width_chars(32)
        self.bubble_you.set_xalign(1)
        self.bubble_you.set_halign(Gtk.Align.END)
        self.bubble_reply = Gtk.Label()
        self.bubble_reply.set_name("jawn_bubble_reply")
        self.bubble_reply.set_line_wrap(True)
        self.bubble_reply.set_max_width_chars(32)
        self.bubble_reply.set_xalign(0)
        self.bubble_reply.set_halign(Gtk.Align.START)
        # The exchange before the last pair, above it (like the WebUI).
        self.bubble_you_prev = Gtk.Label()
        self.bubble_you_prev.set_name("jawn_bubble_you_prev")
        self.bubble_you_prev.set_line_wrap(True)
        self.bubble_you_prev.set_max_width_chars(32)
        self.bubble_you_prev.set_xalign(1)
        self.bubble_you_prev.set_halign(Gtk.Align.END)
        self.bubble_reply_prev = Gtk.Label()
        self.bubble_reply_prev.set_name("jawn_bubble_reply_prev")
        self.bubble_reply_prev.set_line_wrap(True)
        self.bubble_reply_prev.set_max_width_chars(32)
        self.bubble_reply_prev.set_xalign(0)
        self.bubble_reply_prev.set_halign(Gtk.Align.START)
        self.bubble_chat.pack_start(self.bubble_you_prev, False, False, 0)
        self.bubble_chat.pack_start(self.bubble_reply_prev, False, False, 0)
        self.bubble_chat.pack_start(self.bubble_you, False, False, 0)
        self.bubble_chat.pack_start(self.bubble_reply, False, False, 0)
        content.pack_start(self.bubble_chat, False, False, 0)

        # Tap context: the server's label/detail and action chips, only on a
        # tap-opened bubble.
        self.bubble_context = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self.bubble_context.set_name("jawn_bubble_context")
        self.bubble_context.set_margin_top(6)
        self.bubble_context.set_margin_bottom(4)
        self.bubble_context_label = Gtk.Label()
        self.bubble_context_label.set_name("jawn_bubble_context_label")
        self.bubble_context_label.set_line_wrap(True)
        self.bubble_context_label.set_max_width_chars(34)
        self.bubble_context_label.set_xalign(0)
        self.bubble_context_label.set_halign(Gtk.Align.START)
        self.bubble_context_actions = Gtk.FlowBox()
        self.bubble_context_actions.set_name("jawn_bubble_context_actions")
        self.bubble_context_actions.set_selection_mode(Gtk.SelectionMode.NONE)
        self.bubble_context_actions.set_max_children_per_line(2)
        self.bubble_context_actions.set_column_spacing(4)
        self.bubble_context_actions.set_row_spacing(4)
        self.bubble_context.pack_start(
            self.bubble_context_label, False, False, 0)
        self.bubble_context.pack_start(
            self.bubble_context_actions, False, False, 0)
        content.pack_start(self.bubble_context, False, False, 0)

        self.bubble_input = Gtk.Entry()
        self.bubble_input.set_name("jawn_bubble_input")
        self.bubble_input.set_placeholder_text("Ask Jawn\u2026")
        self.bubble_input.set_margin_top(6)
        self.bubble_input.connect("activate", lambda _e: self._bubble_ask(None))
        self.bubble_input.connect("button-press-event",
                                  lambda *_a: self._bubble_entry_pressed())
        self.bubble_input.connect("focus-in-event", lambda *a: self._bubble_interacted())

        # Ask sits beside the entry, not under it; verdicts stay below.
        self.bubble_ask = Gtk.Button(label="Ask")
        self.bubble_ask.set_name("jawn_bubble_ask")
        self.bubble_ask.set_relief(Gtk.ReliefStyle.NONE)
        self.bubble_ask.set_tooltip_text("Ask by voice, or send what is typed")
        self.bubble_ask.connect("clicked", self._bubble_ask)
        self.bubble_input_row = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        self.bubble_input_row.set_margin_top(6)
        self.bubble_input_row.pack_start(self.bubble_input, True, True, 0)
        self.bubble_input_row.pack_start(self.bubble_ask, False, False, 0)
        content.pack_start(self.bubble_input_row, False, False, 0)

        self.bubble_actions = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        self.bubble_actions.set_margin_top(6)
        self.bubble_more = Gtk.Button(label="More like this")
        self.bubble_more.set_name("jawn_bubble_more")
        self.bubble_more.set_relief(Gtk.ReliefStyle.NONE)
        self.bubble_more.set_no_show_all(True)
        self.bubble_less = Gtk.Button(label="Less often")
        self.bubble_less.set_name("jawn_bubble_less")
        self.bubble_less.set_relief(Gtk.ReliefStyle.NONE)
        self.bubble_less.set_no_show_all(True)
        # Thumbs mirror More/Less like the WebUI (hidden with them here).
        self.bubble_up = Gtk.Button(label="👍")
        self.bubble_up.set_name("jawn_bubble_up")
        self.bubble_up.set_relief(Gtk.ReliefStyle.NONE)
        self.bubble_up.set_no_show_all(True)
        self.bubble_down = Gtk.Button(label="👎")
        self.bubble_down.set_name("jawn_bubble_down")
        self.bubble_down.set_relief(Gtk.ReliefStyle.NONE)
        self.bubble_down.set_no_show_all(True)
        self.bubble_actions.pack_start(self.bubble_more, False, False, 0)
        self.bubble_actions.pack_start(self.bubble_less, False, False, 0)
        self.bubble_actions.pack_start(self.bubble_up, False, False, 0)
        self.bubble_actions.pack_start(self.bubble_down, False, False, 0)
        # Thumbs are the More/Less verdicts in short form, same ack endpoint.
        self.bubble_more.connect("clicked", lambda *_: self._bubble_verdict("accept"))
        self.bubble_up.connect("clicked", lambda *_: self._bubble_verdict("accept"))
        self.bubble_less.connect("clicked", lambda *_: self._bubble_verdict("dismiss"))
        self.bubble_down.connect("clicked", lambda *_: self._bubble_verdict("dismiss"))
        content.pack_start(self.bubble_actions, False, False, 0)

        content.show_all()
        self.bubble_chat.hide()
        self.bubble_capture.hide()
        self.capture_shot.hide()
        self.bubble_context.hide()
        self.bubble_more.hide()
        self.bubble_less.hide()
        self.bubble_up.hide()
        self.bubble_down.hide()
        self.bubble.hide()

        overlay = Gtk.Overlay()
        self.overlay = overlay
        overlay.set_valign(Gtk.Align.CENTER)
        self.row.pack_start(overlay, False, False, 0)

        self.portrait = Gtk.EventBox()
        self.portrait.set_visible_window(False)
        self.portrait.set_name("jawn_portrait")
        self.portrait.set_size_request(self.face_w + 6, self.face_h + 6)
        self.portrait.add_events(
            Gdk.EventMask.BUTTON_PRESS_MASK
            | Gdk.EventMask.BUTTON_RELEASE_MASK
            | Gdk.EventMask.POINTER_MOTION_MASK
            | Gdk.EventMask.BUTTON1_MOTION_MASK)
        self.portrait.connect("button-press-event", self._on_face_press)
        self.portrait.connect("button-release-event", self._on_face_release)
        self.portrait.connect("motion-notify-event", self._on_face_motion)
        self.face = Gtk.Image()
        self.face.set_size_request(self.face_w, self.face_h)
        self.portrait.add(self.face)
        overlay.add(self.portrait)

        # The bubble sits beside the face, on whichever side has room; showing
        # it grows the window sideways and `_anchor_face` keeps him still.
        self.row.pack_start(self.bubble, False, False, 0)
        self.row.connect("size-allocate", self._on_row_allocate)
        self.bubble.connect("size-allocate", lambda *_: self._queue_canvas())
        window.connect("size-allocate", lambda *_: self._queue_canvas())

        self.window = window
        left, top, self.spots, manual = read_layout()
        # The saved spot's age: adaptive keeps whichever surface moved him
        # most recently, and a restart must not make this one look brand new.
        self.spot_at = read_layout_stamp()
        self.manual_spot = (left, top) if manual and left is not None else None
        self._place()
        window.show_all()
        GLib.idle_add(self._place)
        self._watch_layout_file()
        self._start_obstacle_watcher()
        self.bubble.hide()
        self._load_face_async()
        self.avoid_timer = GLib.timeout_add(500, self._avoid_tick)
        self.raise_timer = GLib.timeout_add(1500, self._keep_above)
        if self.desktop_pid:
            self.desktop_timer = GLib.timeout_add(2000, self._watch_desktop)
        threading.Thread(target=self._poll_loop, daemon=True).start()

    # ---- the WebUI's bubble and listening view in Cairo ------------------

    def _queue_canvas(self):
        if self.canvas is not None:
            self.canvas.queue_draw()

    def _widget_rect(self, widget):
        if widget is None or self.canvas is None:
            return None
        alloc = widget.get_allocation()
        if alloc.width <= 0 or alloc.height <= 0:
            return None
        try:
            pos = widget.translate_coordinates(self.canvas, 0, 0)
        except Exception:
            return None
        if not pos:
            return None
        if len(pos) == 3:
            ok, x, y = pos
            if not ok:
                return None
        else:
            x, y = pos[0], pos[1]
        return float(x), float(y), float(alloc.width), float(alloc.height)

    def _draw_companion(self, _widget, cr):
        self._draw_bubble_chrome(cr)
        self._draw_voice_view(cr)
        return False

    @staticmethod
    def _triangle(cr, points):
        cr.move_to(points[0][0], points[0][1])
        cr.line_to(points[1][0], points[1][1])
        cr.line_to(points[2][0], points[2][1])
        cr.close_path()

    def _draw_bubble_chrome(self, cr):
        if not self.bubble or not self.bubble.get_visible():
            return
        rect = self._widget_rect(self.bubble)
        if rect is None:
            return
        x, y, w, h = rect
        # WebUI box-shadow: 0 6px 18px rgba(0,0,0,.3), drawn as soft layers.
        for spread, alpha in ((12, 0.035), (9, 0.045), (6, 0.06), (3, 0.075)):
            rounded_path(cr, x - spread, y + 6 - spread,
                         w + spread * 2, h + spread * 2, BUBBLE_R + spread)
            cr.set_source_rgba(0, 0, 0, alpha)
            cr.fill()
        # border: 2px solid --line, radius 12, background --panel.
        rounded_path(cr, x + 1, y + 1, w - 2, h - 2, BUBBLE_R - 1)
        cr.set_source_rgb(*hex_rgb(PANEL))
        cr.fill_preserve()
        cr.set_source_rgb(*hex_rgb(LINE))
        cr.set_line_width(2)
        cr.stroke()

        side = getattr(self, "bubble_side", "right") or "right"
        face = self._widget_rect(self.portrait)
        if side in ("right", "left"):
            ay = (face[1] + face[3] * 0.62) if face else (y + h / 2.0)
            ay = max(y + 18, min(y + h - 18, ay))
            if side == "right":
                # Bubble right of the face: tail on the left, pointing at him.
                border = ((x - 14, ay), (x, ay - 10), (x, ay + 10))
                fill = ((x - 12, ay), (x + 2, ay - 10), (x + 2, ay + 10))
            else:
                border = ((x + w + 14, ay), (x + w, ay - 10), (x + w, ay + 10))
                fill = ((x + w + 12, ay), (x + w - 2, ay - 10),
                        (x + w - 2, ay + 10))
        else:
            ax = (face[0] + face[2] / 2.0) if face else (x + w / 2.0)
            ax = max(x + 18, min(x + w - 18, ax))
            if side == "above":
                border = ((ax, y + h + 14), (ax - 10, y + h), (ax + 10, y + h))
                fill = ((ax, y + h + 12), (ax - 10, y + h - 2),
                        (ax + 10, y + h - 2))
            else:
                border = ((ax, y - 14), (ax - 10, y), (ax + 10, y))
                fill = ((ax, y - 12), (ax - 10, y + 2), (ax + 10, y + 2))
        self._triangle(cr, border)
        cr.set_source_rgb(*hex_rgb(LINE))
        cr.fill()
        self._triangle(cr, fill)
        cr.set_source_rgb(*hex_rgb(PANEL))
        cr.fill()

    def _draw_voice_view(self, cr):
        if not (self.listening or self.failed) or self.portrait is None:
            return
        rect = self._widget_rect(self.portrait)
        if rect is None:
            return
        px, py, pw, ph = rect
        elapsed = max(0.0, time.monotonic() - (self.voice_started or 0.0))
        failed = bool(self.failed)
        hearing = bool(self.capturing) and not failed
        understood = bool(self.understood) and not hearing and not failed
        active = self.status == "active"
        # Ring (::after): inset -4px, 2px solid, 50% radius, pulse 1.8s (.55s
        # while hearing), opacity .4 -> 1, scale .98 -> 1.04. Calm and Idle
        # keep it solid: full opacity, no scale pulse, colour still follows
        # listening (yellow, light blue while hearing, green once understood,
        # red when he heard nothing or hit an error).
        rdur = 0.55 if hearing else 1.8
        if active:
            r_alpha = _keyframe(elapsed / rdur, 0.4, 1.0)
            r_scale = _keyframe(elapsed / rdur, 0.98, 1.04)
        else:
            r_alpha = 1.0
            r_scale = 1.0
        rcol = (VOICE_RED if failed
                else (VOICE_GREEN if understood
                      else (VOICE_BLUE if hearing else VOICE_YELLOW)))
        rr, rg, rb = (rcol[0] / 255.0, rcol[1] / 255.0, rcol[2] / 255.0)
        cx, cy = px + pw / 2.0, py + ph / 2.0
        rx, ry = pw / 2.0 + 4.0, ph / 2.0 + 4.0
        cr.save()
        cr.translate(cx, cy)
        cr.scale(r_scale, r_scale)
        cr.translate(-cx, -cy)
        layers = ((20, 0.12), (12, 0.17), (6, 0.24)) if hearing else (
            (16, 0.08), (10, 0.13), (5, 0.20))
        for lw, factor in layers:
            ellipse_path(cr, cx, cy, rx, ry)
            cr.set_source_rgba(rr, rg, rb, r_alpha * factor)
            cr.set_line_width(lw)
            cr.stroke()
        ellipse_path(cr, cx, cy, rx, ry)
        cr.set_source_rgba(rr, rg, rb, r_alpha)
        cr.set_line_width(2)
        cr.stroke()
        cr.restore()

        # Dot (::before): 12px outer at top -2px/right -2px, yellow (light blue
        # while hearing, green once understood, red on failure), pulse 1.8s in Active mode,
        # opacity .65 -> 1, scale .9 -> 1.1; solid in Calm and Idle.
        if active:
            d_alpha = _keyframe(elapsed / 1.8, 0.65, 1.0)
            d_scale = _keyframe(elapsed / 1.8, 0.9, 1.1)
        else:
            d_alpha = 1.0
            d_scale = 1.0
        dcol = rcol
        dr, dg, db = (dcol[0] / 255.0, dcol[1] / 255.0, dcol[2] / 255.0)
        dcx, dcy = px + pw - 4.0, py + 4.0
        cr.save()
        cr.translate(dcx, dcy)
        cr.scale(d_scale, d_scale)
        cr.translate(-dcx, -dcy)
        ellipse_path(cr, dcx, dcy, 8, 8)
        cr.set_source_rgba(dr, dg, db, 0.28 * d_alpha)
        cr.fill()
        ellipse_path(cr, dcx, dcy, 6, 6)
        cr.set_source_rgb(20 / 255.0, 20 / 255.0, 20 / 255.0)
        cr.fill()
        ellipse_path(cr, dcx, dcy, 5, 5)
        cr.set_source_rgba(dr, dg, db, d_alpha)
        cr.fill()
        cr.restore()

    def _frame_over(self):
        """This face's transparent padding in pixels, cached per pixbuf."""
        pixbuf = getattr(self, "pix_normal", None)
        cached = getattr(self, "_frame_over_cache", None)
        if cached is not None and cached[0] is pixbuf:
            return cached[1]
        over = pixbuf_frame_inset(pixbuf)
        self._frame_over_cache = (pixbuf, over)
        return over

    def _place(self):
        screen = self.window.get_screen()
        width = screen.get_width()
        height = screen.get_height()
        saved, saved_top, _spots, _manual = read_layout()
        if saved is None:
            left = max(0, width - self.face_w - MARGIN)
            top = max(0, height - self.face_h - 90)
        else:
            left, top = saved, saved_top
        try:
            # Layouts are remembered as the face on the glass, so a bubble on
            # the left does not shift where he is restored to.
            alloc = self.portrait.get_allocation()
            ax, ay = alloc.x, alloc.y
        except Exception:
            ax, ay = 0, 0
        left, top = placement.origin_for_spot(
            left, top, ax, ay, width, height,
            self.face_w, self.face_h, over=self._frame_over())
        self._log_move("initial", left, top)
        self._move_window(left, top)

    def _hide_window(self):
        """Hide the window, remembering where his face stood on the glass.

        Adaptive hides him on every switch to the page; a withdrawn
        notification window is placed anew by the window manager when it is
        mapped, so the spot has to come from before the hide.
        """
        self._log_event("hide", extra={
            "adaptive_hidden": int(bool(self.adaptive_hidden)),
            "fullscreen_hidden": int(bool(self.fullscreen_hidden)),
        })
        pos = self._face_screen_pos()
        if pos is not None:
            self.face_pos = (int(round(pos[0])), int(round(pos[1])))
        if self.obstacle_watcher is not None:
            try:
                self.obstacle_watcher.set_paused(True)
            except Exception:
                pass
        self._cancel_pulse()
        try:
            self.window.hide()
        except Exception:
            pass

    def _show_window(self):
        """Show the window back at the spot it was hiding in.

        Adaptive alternates the two surfaces, so the page may have moved his
        face while this window was off the glass (its layout report carries
        the spot and when it was saved). The newest position wins, the same
        rule the page applies to the spot this window reports.

        The spot is asked for before the map, and the move is repeated on the
        next idle and a late timeout: the window manager places a newly mapped
        (withdrawn) window on its own, and that placement can land after this
        callback. Showing him at the WM's default first (often the screen
        centre) is the wrong-position frame an enabled relocate/glide
        transition then plays from, hence the pre-map placement below.
        """
        self._log_event("show", extra={
            "adaptive_hidden": int(bool(self.adaptive_hidden)),
            "fullscreen_hidden": int(bool(self.fullscreen_hidden)),
        })
        if self.surface == "adaptive":
            self._adopt_page_spot()
        if self.obstacle_watcher is not None:
            try:
                self.obstacle_watcher.set_paused(False)
            except Exception:
                pass
        self._preposition_before_map()
        try:
            self.window.show()
        except Exception:
            return
        if self.listening:
            self._start_pulse()
        self._restore_window_pos()
        GLib.idle_add(self._restore_window_pos)
        # A window manager may place the withdrawn window after the map event
        # has been handled; one late move settles that placement too.
        GLib.timeout_add(150, self._restore_window_pos)

    def _face_window_origin(self):
        """Window origin that puts his remembered face spot on the glass.

        The same geometry before map and after it: face_pos is the face's
        top-left on screen, and the portrait allocation offsets the window
        origin to that box. None when there is no spot or window yet.
        """
        pos = self.face_pos
        if pos is None or not self.window:
            return None
        try:
            screen = self.window.get_screen()
            alloc = self.portrait.get_allocation()
            return placement.origin_for_spot(
                pos[0], pos[1], alloc.x, alloc.y,
                screen.get_width(), screen.get_height(),
                self.face_w, self.face_h, over=self._frame_over())
        except Exception:
            return None

    def _preposition_before_map(self):
        """Ask for his spot while the re-shown window is still withdrawn.

        A window manager places a re-mapped notification window on its own,
        often at the screen centre; moving only after show() let that wrong
        position paint for a frame, and an enabled relocate/glide transition
        then animated out from there. Set layer-shell margins or the requested
        geometry before the map so the first painted frame is already at his
        spot. The post-show idle/timeout restores remain the fallback for a WM
        that re-places after map.
        """
        if self.drag or not self.window or self.face_pos is None:
            return
        target = self._face_window_origin()
        if target is None:
            return
        try:
            self._move_window(target[0], target[1])
        except Exception:
            pass

    def _restore_window_pos(self):
        if (self.face_pos is None or self.drag or not self.window
                or not self.window.get_visible()):
            return False
        target = self._face_window_origin()
        if target is None:
            return False
        left, top = target
        try:
            try:
                current = self._window_origin()
            except Exception:
                current = None
            if current != (left, top):
                self._log_move("restore", left, top)
                self._move_window(left, top)
        except Exception:
            pass
        return False

    def _publish_spot(self):
        """Report where his face stands so the page can take the same place.

        Adaptive alternates the two surfaces, and the page keeps its own copy
        of the spot in the browser. This file is how a drag on the desktop
        reaches it: the page adopts the newest report when it takes the face
        back. He may be hidden right now (the page has the glass), so fall
        back to the spot remembered at the last hide, then the saved layout.
        """
        pos = None
        if self.window and self.window.get_visible():
            pos = self._face_screen_pos()
        if pos is None:
            pos = self.face_pos
        if pos is None:
            left, top, _spots, _manual = read_layout()
            if left is not None and top is not None:
                pos = (left, top)
        if pos is not None:
            # The saved stamp, not the clock: a restart re-reporting the spot
            # has not moved him, so the page's own newer drop still wins.
            self._publish_spot_at(pos[0], pos[1], advance=False)
        return False

    def _publish_spot_at(self, left, top, advance=True, manual=None):
        """Publish a known face spot, off the UI thread.

        A real move takes a new stamp; a re-report of the saved spot keeps
        the old one, so "most recently moved" survives a restart. The manual
        flag travels too: an avoidance step must not become the page's pin.
        """
        if self.surface != "adaptive":
            return
        try:
            spot = (int(round(float(left))), int(round(float(top))))
        except (TypeError, ValueError):
            return
        if advance:
            self.spot_at = max(int(time.time() * 1000),
                               int(self.spot_at or 0) + 1)
        stamp = int(self.spot_at or 0)
        if manual is None:
            manual = 1 if (self.manual_spot
                           and abs(self.manual_spot[0] - spot[0]) <= 2
                           and abs(self.manual_spot[1] - spot[1]) <= 2) else 0
        manual = 1 if manual else 0
        key = (spot, stamp, manual)
        if key == self.spot_sent:
            return
        self.spot_sent = key
        surface = self.surface

        def work():
            try:
                with self.spot_lock:
                    # A newer move queued behind this one makes this report
                    # stale; only the newest position is worth sending.
                    if self.spot_sent != key:
                        return
                    self.spot_client.post_form(
                        "/manager/sound/wake/spot",
                        {"left": spot[0], "top": spot[1],
                         "surface": surface, "at": stamp,
                         "manual": manual},
                        timeout=5)
            except Exception:
                # A manager restart must not cost the next move its report.
                if self.spot_sent == key:
                    self.spot_sent = None

        threading.Thread(target=work, daemon=True).start()

    def _load_face_async(self, character=""):
        character = str(character or "")
        cached = read_text(face_cache_path(character))
        if cached and "<svg" in cached[:300].lower():
            # A per-character cache makes a switch a pixbuf swap, not a fetch.
            self.svg_text = cached
            self.face_character = character or svg_character(cached)
            self.outfit = ""
            GLib.idle_add(self._render_variants)
        if not self.svg_text:
            cached = read_text(face_cache_path())
            if not cached:
                cached = read_text(os.path.join(os.path.dirname(__file__),
                                                "face.svg"))
            if cached:
                self.svg_text = cached
                self.face_character = svg_character(cached)
                GLib.idle_add(self._render_variants)

        def work():
            path = "/manager/sound/wake/face"
            if character:
                path += "?character=" + urllib.parse.quote(character, safe="")
            for _ in range(20):
                svg = None
                try:
                    svg = self.face_client.get_text(path, timeout=8, limit=2000000)
                except Exception:
                    self.face_client.reset_session()
                    svg = None
                if svg and "<svg" not in svg[:300].lower():
                    svg = None
                if svg:
                    self.log.info("wearing the %s face", character or "house")
                    self.svg_text = svg
                    self.face_character = character or svg_character(svg)
                    write_text(face_cache_path(character), svg)
                    self.outfit = ""
                    self.face_requested = ""
                    GLib.idle_add(self._render_variants)
                    return
                time.sleep(2)
            # A fetch that never lands must not wedge the guard in
            # _apply_layout_character: release it so a later layout write for
            # the same character can ask again.
            self.face_requested = ""
        threading.Thread(target=work, daemon=True).start()

    def _render_variants_cairo(self):
        """Pre-render the poses with the native cairo rig (one shot each)."""
        svg = self.svg_text
        base = {"outfit": self.outfit, "reduced_motion": True}

        def pose(**extra):
            state = dict(base)
            state.update(extra)
            return face_cairo_pixbuf(svg, state, self.face_w, self.face_h)

        pix_normal = pose()
        pix_blink = pose(blink=1)
        pix_hearing = pose(hearing=True)
        pix_gaze = {
            (dx, dy): pose(gaze=(dx, dy))
            for dx, dy in GAZE_OFFSETS
        }
        self.pix_normal = pix_normal
        self.pix_blink = pix_blink
        self.pix_hearing = pix_hearing
        self.pix_gaze = pix_gaze

    def _render_variants_rsvg(self):
        """The librsvg fallback: regex-patched SVG poses."""
        svg = outfit_svg(self.svg_text, self.outfit)
        self.pix_normal = face_pixbuf(svg, self.face_w, self.face_h)
        self.pix_blink = face_pixbuf(blink_svg(svg), self.face_w, self.face_h)
        self.pix_hearing = face_pixbuf(hearing_svg(svg), self.face_w, self.face_h)
        self.pix_gaze = {
            (dx, dy): face_pixbuf(gaze_svg(svg, dx, dy), self.face_w, self.face_h)
            for dx, dy in GAZE_OFFSETS
        }

    def _render_variants(self):
        if not self.svg_text:
            return False
        try:
            outfits = svg_outfits(self.svg_text, self.outfits)
            if self.outfit not in outfits:
                self.outfit = outfits[day_index() % len(outfits)]
            if face_cairo is not None:
                try:
                    self._render_variants_cairo()
                except Exception as exc:
                    self.log.warning(
                        "native face render failed, using librsvg: %s", exc)
                    self._render_variants_rsvg()
            else:
                self._render_variants_rsvg()
            self.face_loaded = True
            self.log.info("dressed as %s in %s",
                          self.face_character or "jawn", self.outfit)
            self._apply_face()
            self._stop_animation_timers()
            self._start_animation_timers()
            # No greeting bubble on (re)start or re-render: the bubble waits
            # for a tap, like the WebUI after a page load.
        except Exception as exc:
            self.log.warning("could not render the face: %s", exc)
        return False

    def _apply_face(self):
        if self.speaking and face_cairo is not None and self.svg_text:
            try:
                pix = face_cairo_pixbuf(self.svg_text, {
                    "outfit": self.outfit,
                    "reduced_motion": True,
                    "speaking": 1,
                    "seconds": time.monotonic() - self.speak_started,
                }, self.face_w, self.face_h)
                if pix is not None:
                    self.face.set_from_pixbuf(pix)
                    return
            except Exception as exc:
                self.log.warning("could not draw the speaking mouth: %s", exc)
        if self.capturing:
            pix = self.pix_hearing
        elif self.blinking:
            pix = self.pix_blink
        else:
            pix = self.pix_gaze.get((self.gaze_x, self.gaze_y), self.pix_normal)
        if pix is not None:
            self.face.set_from_pixbuf(pix)

    def _apply_size(self, size):
        """Draw him at the house size: re-render the poses at the new box,
        keep the spot, and clamp him back inside the glass."""
        # The wake reading carries the server's six boxes; SIZE_DIMS is the
        # pre-fetch copy (t/1631 keeps the two in step).
        dims = dict(SIZE_DIMS)
        if isinstance(self.sizes, dict):
            for key, value in self.sizes.items():
                if isinstance(value, (list, tuple)) and len(value) >= 2:
                    try:
                        dims[str(key)] = (int(value[0]), int(value[1]))
                    except (TypeError, ValueError):
                        continue
        if size not in dims:
            return
        self.size = size
        width, height = dims[size]
        if (width, height) == (self.face_w, self.face_h):
            return
        self.face_w, self.face_h = width, height
        if self.portrait is not None:
            self.portrait.set_size_request(width + 6, height + 6)
        if self.face is not None:
            self.face.set_size_request(width, height)
        if self.svg_text:
            self._render_variants()
        else:
            self._apply_face()
        if self.window is not None:
            try:
                x, y = self._window_origin()
                alloc = self.portrait.get_allocation() if self.portrait else None
                over = self._frame_over()
                screen = self.window.get_screen()
                left = max(-over["left"],
                           min(x + (alloc.x if alloc else 0),
                               max(0, screen.get_width() - width + over["right"])))
                top = max(-over["top"],
                          min(y + (alloc.y if alloc else 0),
                              max(0, screen.get_height() - height + over["bottom"])))
                target_left = int(left - (alloc.x if alloc else 0))
                target_top = int(top - (alloc.y if alloc else 0))
                if (target_left, target_top) != (x, y):
                    self._log_move("size", target_left, target_top,
                                   extra={"size": size})
                self._move_window(target_left, target_top)
            except Exception:
                pass
        self._queue_canvas()

    def _set_speaking(self, speaking):
        speaking = bool(speaking)
        if speaking == self.speaking:
            return False
        self.speaking = speaking
        if speaking:
            self.speak_started = time.monotonic()
            if face_cairo is not None and not self.speak_timer:
                self.speak_timer = GLib.timeout_add(65, self._speak_tick)
        elif self.speak_timer:
            GLib.source_remove(self.speak_timer)
            self.speak_timer = 0
        self._apply_face()
        return False

    def _speak_tick(self):
        if not self.speaking or self.stop_event.is_set():
            self.speak_timer = 0
            return False
        self._apply_face()
        return True

    def _pointer_gaze(self, px, py, wx, wy):
        """The gaze cell for a global pointer at (px, py), window at (wx, wy)."""
        if gaze_for is not None:
            try:
                # step=GAZE: the listener must speak the units of GAZE_OFFSETS,
                # the cells _render_variants pre-renders into pix_gaze. Its own
                # default (6) misses every key and the face never turns.
                return gaze_for(px, py, wx, wy, self.face_w, self.face_h, step=GAZE)
            except Exception as exc:
                self.log.warning("pointer gaze failed: %s", exc)
        dx = px - (wx + self.face_w / 2.0)
        dy = py - (wy + self.face_h / 2.0)
        gx = 0 if abs(dx) < 40 else (GAZE if dx > 0 else -GAZE)
        gy = 0 if abs(dy) < 30 else (GAZE if dy > 0 else -GAZE)
        return gx, gy

    def _on_pointer_at(self, px, py, now=None):
        """Look toward a pointer event; called on the GTK thread only."""
        if self.stop_event.is_set() or not self.window or self.status == "idle":
            return False
        if self.capturing or self.blinking:
            return False
        try:
            wx, wy = self._window_origin()
        except Exception:
            return False
        gx, gy = self._pointer_gaze(px, py, wx, wy)
        if (gx, gy) != (self.gaze_x, self.gaze_y):
            self.gaze_x, self.gaze_y = gx, gy
            self._apply_face()
        self._tickle_at(px, py, now)
        return False

    def _on_local_pointer_motion(self, _widget, event):
        """Wayland: the client only sees the pointer while it is over us."""
        if not self.layer_shell:
            return False
        wx, wy = self._window_origin()
        self._on_pointer_at(wx + event.x, wy + event.y, time.monotonic())
        return False

    def _on_local_pointer_leave(self, *_args):
        if not self.layer_shell:
            return False
        if getattr(self, "_bubble_typing", False):
            # Sway does not implement the on-demand keyboard mode (protocol
            # v4); the typing window holds an exclusive layer keyboard, so a
            # pointer leaving us hands the keys back to other windows.
            self._set_bubble_typing_focus(False)
        if self.gaze_x or self.gaze_y:
            self.gaze_x = 0
            self.gaze_y = 0
            if not self.blinking and not self.capturing:
                self._apply_face()
        return False

    def _reset_tickle(self):
        self.tickle_heat = 0.0
        self.tickle_at = 0.0
        self.tickle_last = None

    def _tickle_at(self, px, py, now=None):
        """Fill the rapid-hover meter and step away when the person is done."""
        if self.status == "idle" or self.drag:
            return False
        pos = self._face_screen_pos()
        if pos is None:
            return False
        wx, wy = pos
        over = (wx - 8 <= px <= wx + self.face_w + 8
                and wy - 8 <= py <= wy + self.face_h + 8)
        now_ms = (time.monotonic() if now is None else float(now)) * 1000.0
        last = self.tickle_last
        speed = 0.0
        if last is not None and now_ms > last[2]:
            speed = math.hypot(px - last[0], py - last[1]) / (now_ms - last[2])
        self.tickle_last = (float(px), float(py), now_ms)
        step = placement.tickle_step(
            {"heat": self.tickle_heat, "at": self.tickle_at},
            {"now": now_ms, "speed": speed, "over": over})
        self.tickle_heat = step["heat"]
        self.tickle_at = step["at"]
        if step["triggered"]:
            return self._tickle_away()
        return False

    def _tickle_away(self):
        """Move off a tickled spot and mark it "not here" for a while."""
        self._reset_tickle()
        if (self.stop_event.is_set() or self.drag or not self.window
                or not self.portrait):
            return False
        pos = self._face_screen_pos()
        if pos is None:
            return False
        try:
            alloc = self.portrait.get_allocation()
            width = max(1, alloc.width)
            height = max(1, alloc.height)
            screen = self.window.get_screen()
            vw, vh = screen.get_width(), screen.get_height()
        except Exception:
            return False
        face_left, face_top = float(pos[0]), float(pos[1])
        now = time.time()
        self.hint_spot = {"left": face_left, "top": face_top,
                          "until": now + placement.HINT_TTL}
        # The tickle says "not here": drop a pin on this spot and any earned
        # spot near it so a later escape cannot return straight onto it.
        self.manual_spot = None
        self.manual_obstacles = None
        self.displaced_from = None
        self.displaced_manual = False
        self.spots = [
            spot for spot in self.spots
            if not placement.spot_hinted(spot, self.hint_spot, now)
        ]
        geometry = self._layout_geometry()
        sx, sy, obstacles = geometry if geometry is not None else (0.0, 0.0, [])
        signature = placement.obstacle_signature(obstacles)
        avoid = placement.box(face_left - 8, face_top - 8,
                              width + 16, height + 16)
        choose_obstacles = list(obstacles) + [{
            "left": avoid["left"], "top": avoid["top"],
            "right": avoid["right"], "bottom": avoid["bottom"],
            "weight": 4.0, "active": False, "app": "not here",
            "kind": "control",
        }]
        spots = self._layout_spots(sx, sy, vw, vh, width, height)
        current = {"left": face_left, "top": face_top}
        over = self._frame_over()
        plan = placement.choose_spot(
            current, spots, choose_obstacles, vw, vh, width, height,
            top=placement.DEFAULT_TOP, bottom=placement.DEFAULT_BOTTOM,
            step=placement.DEFAULT_STEP, margin=placement.DEFAULT_MARGIN,
            over=over)
        if not plan:
            return False
        target_left = int(round(plan["left"] - alloc.x))
        target_top = int(round(plan["top"] - alloc.y))
        target_left = max(-over["left"] - alloc.x,
                          min(target_left,
                              vw - self.face_w + over["right"] - alloc.x))
        target_top = max(-over["top"] - alloc.y,
                         min(target_top,
                             vh - self.face_h + over["bottom"] - alloc.y))
        try:
            wx, wy = self._window_origin()
        except Exception:
            wx, wy = target_left, target_top
        if abs(target_left - wx) < 4 and abs(target_top - wy) < 4:
            return False
        self._log_move("tickle", target_left, target_top,
                    obstacles=obstacles,
                    extra={"source": plan.get("source")})
        self._glide_to(target_left, target_top)
        self.avoid_last_move = now
        self.blocked_since = 0.0
        self.manual_obstacles = signature
        save_layout(int(round(plan["left"])), int(round(plan["top"])),
                    self.spots, manual=False)
        self._publish_spot_at(plan["left"], plan["top"])
        return True

    def _apply_layout_character(self, layout):
        """Take the character the webui chose, without waiting for a poll."""
        front = str(layout.get("front") or "")
        character = str(layout.get("character") or "")
        if not front:
            self.front_app = ""
            self.app_character = ""
        self.front_app = front
        # The pushed payload is the only authority for which character is up.
        # Asking /manager/wellness for the front app here was a second opinion
        # that disagreed with the page mid-swap, and the two writers swapped
        # the face back and forth with no app change at all.
        if (character and character != self.face_character
                and character != self.face_requested):
            self.face_requested = character
            self._load_face_async(character)

    def _track_pointer(self):
        if self.stop_event.is_set() or not self.window or self.status == "idle":
            self.pointer_timer = 0
            return False
        try:
            _screen, px, py, _mask = self.window.get_display().get_pointer()
            wx, wy = self._window_origin()
        except Exception:
            return True
        dx = px - (wx + self.face_w / 2.0)
        dy = py - (wy + self.face_h / 2.0)
        gx = 0 if abs(dx) < 40 else (GAZE if dx > 0 else -GAZE)
        gy = 0 if abs(dy) < 30 else (GAZE if dy > 0 else -GAZE)
        if (gx, gy) != (self.gaze_x, self.gaze_y):
            self.gaze_x, self.gaze_y = gx, gy
            if not self.blinking and not self.capturing:
                self._apply_face()
        return True

    def _pointer_ms(self):
        """The poll interval, only used when no pointer listener is running."""
        if self.status == "calm":
            return 3000
        if self.status == "idle":
            return 0
        return 2000

    def _blink_range(self):
        if self.status == "calm":
            return 12000, 24000
        if self.status == "idle":
            return 0, 0
        return 5000, 10000

    def _start_animation_timers(self):
        if self.listening or self.failed:
            self._start_pulse()
        if self.status == "idle":
            return
        self._schedule_blink()
        self._start_pointer_listener()

    def _start_pointer_listener(self):
        """Prefer a real pointer listener; fall back to a slow poll."""
        if self.layer_shell:
            # Wayland hides the global pointer from clients; the local motion
            # events on our own surface are the gaze source (see build).
            self.log.info("looking at local pointer events, not a timer")
            return False
        if not self.pointer_listener and PointerListener is not None:
            try:
                listener = PointerListener(
                    lambda x, y: GLib.idle_add(
                        self._on_pointer_at, x, y, time.monotonic()))
                if listener.start():
                    self.pointer_listener = listener
                    self.log.info("looking at the pointer events, not a timer")
                    return True
                listener.stop()
            except Exception as exc:
                self.log.warning("could not start the pointer listener: %s", exc)
        ms = self._pointer_ms()
        if ms and not self.pointer_timer:
            self.pointer_timer = GLib.timeout_add(ms, self._track_pointer)
            self.log.info("no pointer listener; polling the pointer every %dms",
                          ms)
        return False

    def _stop_animation_timers(self):
        if self.pointer_listener:
            try:
                self.pointer_listener.stop()
            except Exception:
                pass
            self.pointer_listener = 0
        if self.blink_timer:
            GLib.source_remove(self.blink_timer)
            self.blink_timer = 0
        if self.pointer_timer:
            GLib.source_remove(self.pointer_timer)
            self.pointer_timer = 0
        self._stop_pulse()
        self.blinking = False

    def _apply_status(self, status):
        status = status if status in ("active", "calm", "idle") else "active"
        if status == self.status:
            return False
        self.status = status
        self._stop_animation_timers()
        self._apply_face()
        self._start_animation_timers()
        return False

    def _schedule_blink(self):
        if self.stop_event.is_set() or self.status == "idle":
            return False
        low, high = self._blink_range()
        if high <= 0:
            return False
        self.blink_timer = GLib.timeout_add(
            random.randint(low, high), self._blink)
        return False

    def _blink(self):
        self.blink_timer = 0
        if (self.pix_blink is not None and not self.capturing
                and not self.speaking and self.status != "idle"):
            self.blinking = True
            self.face.set_from_pixbuf(self.pix_blink)
            GLib.timeout_add(140, self._blink_open)
        self._schedule_blink()
        return False

    def _blink_open(self):
        self.blinking = False
        if not self.capturing:
            self._apply_face()
        return False

    def _pulse_visible(self):
        if not self.window or self.adaptive_hidden or self.fullscreen_hidden:
            return False
        try:
            return bool(self.window.get_visible())
        except Exception:
            return False

    def _pulse_interval_ms(self):
        return (PULSE_ACTIVE_MS if (self.capturing or self.speaking or self.failed)
                else PULSE_IDLE_MS)

    def _pulse(self):
        self.pulse_timer = 0
        if (not (self.listening or self.failed) or self.stop_event.is_set()
                or not self._pulse_visible()):
            return False
        self._queue_canvas()
        self.pulse_timer = GLib.timeout_add(self._pulse_interval_ms(),
                                            self._pulse)
        return False

    def _start_pulse(self):
        if not self.window:
            return
        if not self.pulse_timer:
            if not self.voice_started:
                self.voice_started = time.monotonic()
            if self._pulse_visible():
                self.pulse_timer = GLib.timeout_add(
                    self._pulse_interval_ms(), self._pulse)
        self._queue_canvas()

    def _cancel_pulse(self):
        if self.pulse_timer:
            GLib.source_remove(self.pulse_timer)
            self.pulse_timer = 0
        self.pulse_on = False

    def _stop_pulse(self):
        self._cancel_pulse()
        self._queue_canvas()

    # ---- drag and clicks -------------------------------------------------

    def _drag_target(self, x_root, y_root):
        """Where the face goes for a pointer at (x_root, y_root).

        The window manager acknowledges moves asynchronously, so asking the
        window for its position during a drag can return the spot the press
        started from. The pointer delta is the truth, clamped to the glass.
        """
        sx, sy, ox, oy = self.drag
        screen = self.window.get_screen()
        over = self._frame_over()
        left = max(-over["left"], min(int(ox + (x_root - sx)),
                           max(0, screen.get_width() - self.face_w + over["right"])))
        top = max(-over["top"], min(int(oy + (y_root - sy)),
                          max(0, screen.get_height() - self.face_h + over["bottom"])))
        return left, top

    def _current_obstacle_signature(self):
        """The windows as they stand now, for holding a manual drop."""
        geometry = self._layout_geometry()
        if geometry is None:
            return None
        return placement.obstacle_signature(geometry[2])

    def _on_face_press(self, _widget, event):
        self._bubble_interacted()
        self.bubble_anchor = None
        self.bubble_anchor_gen += 1
        if event.button == 3:
            self._menu(event)
            return True
        self._menu_close()
        if event.button != 1:
            return False
        self._stop_glide()
        self._reset_tickle()
        x, y = self._window_origin()
        try:
            alloc = self.portrait.get_allocation()
        except Exception:
            alloc = None
        # The drag lives in face coordinates: the bubble may sit on either
        # side of the face, so the window's origin is not where his face is.
        face_x = x + (alloc.x if alloc is not None else 0)
        face_y = y + (alloc.y if alloc is not None else 0)
        # Wayland has no global pointer coordinates; the drag follows the
        # pointer's movement inside the surface instead (see _on_face_motion).
        self.drag_press_local = (event.x, event.y) if self.layer_shell else None
        start_x = event.x if self.layer_shell else event.x_root
        start_y = event.y if self.layer_shell else event.y_root
        self.drag = (start_x, start_y, face_x, face_y)
        self.drag_moved = False
        self.drag_speed = 0.0
        self.drag_distance = 0.0
        self.drag_started_at = time.time()
        self.drag_last_at = self.drag_started_at
        self.drag_last_x = start_x
        self.drag_last_y = start_y
        self.drag_left = x
        self.drag_top = y
        self.circle = circle_new()
        return True

    def _on_face_motion(self, _widget, event):
        self._bubble_interacted()
        if not self.drag:
            return False
        sx, sy, ox, oy = self.drag
        try:
            alloc = self.portrait.get_allocation()
            ax, ay = alloc.x, alloc.y
        except Exception:
            ax, ay = 0, 0
        if self.layer_shell:
            l0x, l0y = self.drag_press_local or (event.x, event.y)
            wx, wy = self._window_origin()
            px = wx + ax + event.x
            py = wy + ay + event.y
            raw_left = wx + ax + (event.x - l0x)
            raw_top = wy + ay + (event.y - l0y)
            screen = self.window.get_screen()
            over = self._frame_over()
            left = max(-over["left"], min(int(raw_left),
                       max(0, screen.get_width() - self.face_w + over["right"])))
            top = max(-over["top"], min(int(raw_top),
                      max(0, screen.get_height() - self.face_h + over["bottom"])))
            dx = int(left - ox)
            dy = int(top - oy)
            step = math.hypot(px - self.drag_last_x, py - self.drag_last_y)
            self.drag_last_x = px
            self.drag_last_y = py
        else:
            px, py = event.x_root, event.y_root
            dx = int(px - sx)
            dy = int(py - sy)
            step = math.hypot(px - self.drag_last_x, py - self.drag_last_y)
            self.drag_last_x = px
            self.drag_last_y = py
            left, top = self._drag_target(px, py)
        if abs(dx) + abs(dy) > 3:
            self.drag_moved = True
        now = time.time()
        dt = max(0.001, now - self.drag_last_at)
        speed = step / dt
        self.drag_speed = (self.drag_speed * 0.65 + speed * 0.35
                           if self.drag_speed else speed)
        self.drag_distance = (dx * dx + dy * dy) ** 0.5
        self.drag_last_at = now
        self.drag_left = left
        self.drag_top = top
        circle_add(self.circle, px, py)
        if self.circle and self.circle["started"]:
            self._circle_draw()
        if self.bubble.get_visible():
            # An open bubble must still fit beside him while he is dragged,
            # so it flips to the side of him that has room. Flip first, then
            # move: the allocation the target is converted with is this one.
            self._bubble_side()
        self._move_window(int(left - ax), int(top - ay))
        return True

    def _on_face_release(self, _widget, _event):
        # The right press that opened (or the press that chose from) the
        # context menu is never a tap on him.
        if getattr(_event, "button", 1) == 3:
            self.drag = None
            self.circle = None
            return True
        circled = self.circle if (self.circle and self.circle["complete"]) else None
        if circled and self.drag and self.drag_moved:
            # Hold the green circle a beat so the completion reads, then look.
            self._circle_draw()
            self.drag = None
            GLib.timeout_add(650, self._circle_look_later, circled)
            return True
        if self.circle and self.circle["started"]:
            self._circle_hide()
        if self.drag and self.drag_moved:
            _sx, _sy, ox, oy = self.drag
            duration = max(0.001, time.time() - self.drag_started_at)
            # A throw is a quick gesture, not a slow placement: 250 ms is the
            # line. Real travel still separates a throw from a small nudge;
            # the clock alone decides, so a long, fast drag stays a drag.
            flung = self.drag_distance > 80 and duration < 0.25
            if flung:
                # A fling is a gesture, not a placement: put him back where
                # the throw began. Otherwise the chat can leave him at the
                # screen edge, which is how he goes missing.
                screen = self.window.get_screen()
                over = self._frame_over()
                left = max(-over["left"], min(int(ox),
                                  max(0, screen.get_width() - self.face_w + over["right"])))
                top = max(-over["top"], min(int(oy),
                                 max(0, screen.get_height() - self.face_h + over["bottom"])))
                self.drag = None
                self.fling_until = time.time() + 3.0
                try:
                    alloc = self.portrait.get_allocation()
                    wx, wy = int(left - alloc.x), int(top - alloc.y)
                except Exception:
                    wx, wy = int(left), int(top)
                self._log_move("fling-return", wx, wy)
                self._glide_to(wx, wy)
                self._open_chat(toggle=True, bubble_delay=300)
                return True
            if self.layer_shell:
                left, top = self.drag_left, self.drag_top
            else:
                x_root = getattr(_event, "x_root", self.drag_last_x)
                y_root = getattr(_event, "y_root", self.drag_last_y)
                left, top = self._drag_target(x_root, y_root)
            if self.bubble.get_visible():
                # He moved: an open bubble must still fit beside him.
                self._bubble_side()
            try:
                alloc = self.portrait.get_allocation()
                ax, ay = alloc.x, alloc.y
            except Exception:
                ax, ay = 0, 0
            self._log_move("drop", int(left - ax), int(top - ay),
                            extra={"manual": 1})
            self._move_window(int(left - ax), int(top - ay))
            self.spots = placement.remember_spot(
                self.spots, left, top, time.time())
            self.manual_spot = (left, top)
            self.manual_obstacles = self._current_obstacle_signature()
            # A deliberate drop is a new home: no return is pending.
            self.displaced_from = None
            self.displaced_manual = False
            self.hint_spot = None
            save_layout(left, top, self.spots, manual=True)
            self._publish_spot_at(left, top)
        elif self.drag:
            self._tap()
        self.drag = None
        self.circle = None
        if self.bubble.get_visible():
            face = self._face_screen_pos()
            if face:
                self._schedule_bubble_anchor(face)
        return True

    # ---- the circled-area look -------------------------------------------

    def _circle_draw(self):
        """Show/refresh the glass-wide drawing of the circle being drawn."""
        try:
            if self.circle_window is None:
                win = Gtk.Window(type=Gtk.WindowType.POPUP)
                win.set_title("circle")
                win.set_decorated(False)
                win.set_resizable(False)
                win.set_accept_focus(False)
                win.set_focus_on_map(False)
                win.set_can_focus(False)
                if not self.layer_shell:
                    win.set_keep_above(True)
                    win.set_type_hint(Gdk.WindowTypeHint.NOTIFICATION)
                win.set_app_paintable(True)
                visual = win.get_screen().get_rgba_visual()
                if visual and win.get_screen().is_composited():
                    win.set_visual(visual)
                area = Gtk.DrawingArea()
                area.set_app_paintable(True)
                area.connect("draw", self._draw_circle)
                win.add(area)
                screen = win.get_screen()
                if self.layer_shell and GtkLayerShell is not None:
                    GtkLayerShell.init_for_window(win)
                    GtkLayerShell.set_namespace(win, "jawnos-voice-circle")
                    GtkLayerShell.set_layer(win, GtkLayerShell.Layer.OVERLAY)
                    GtkLayerShell.set_exclusive_zone(win, -1)
                    GtkLayerShell.set_keyboard_mode(
                        win, GtkLayerShell.KeyboardMode.NONE)
                    for edge in (GtkLayerShell.Edge.LEFT, GtkLayerShell.Edge.RIGHT,
                                 GtkLayerShell.Edge.TOP, GtkLayerShell.Edge.BOTTOM):
                        GtkLayerShell.set_anchor(win, edge, True)
                else:
                    win.move(0, 0)
                    win.resize(screen.get_width(), screen.get_height())
                self.circle_window = win
                self.circle_area = area
                win.show_all()
            self.circle_window.show()
            if self.circle_area is not None:
                self.circle_area.queue_draw()
        except Exception:
            self.log.exception("circle overlay failed")

    def _draw_circle(self, _area, cr):
        state = self.circle
        if not state:
            return False
        # Truly transparent where nothing is drawn: the popup must never
        # hide the desktop behind an opaque fullscreen rectangle.
        cr.set_operator(cairo.OPERATOR_CLEAR)
        cr.paint()
        cr.set_operator(cairo.OPERATOR_OVER)
        if state.get("complete"):
            cr.set_source_rgba(0.21, 0.83, 0.38, 1.0)
        else:
            cr.set_source_rgba(0.92, 0.96, 0.0, 1.0)
        cr.set_line_width(3)
        pts = state["points"]
        if len(pts) >= 2:
            cr.move_to(pts[0][0], pts[0][1])
            for pt in pts[1:]:
                cr.line_to(pt[0], pt[1])
            cr.stroke()
        shape = state.get("shape") if state.get("complete") else None
        if shape is None and state.get("complete"):
            shape = circle_classify(pts)
        box = circle_box(state)
        cr.set_dash([10, 7])
        if shape in ("square", "rectangle") and box:
            cr.rectangle(box[0], box[1], box[2] - box[0], box[3] - box[1])
            cr.stroke()
        elif shape in ("circle", "ellipse") and box:
            cr.save()
            cr.translate((box[0] + box[2]) / 2.0, (box[1] + box[3]) / 2.0)
            cr.scale((box[2] - box[0]) / 2.0, (box[3] - box[1]) / 2.0)
            cr.arc(0, 0, 1.0, 0, 2 * math.pi)
            cr.restore()
            cr.stroke()
        else:
            fit = circle_fit(pts)
            if fit:
                cx, cy, radius = fit
                cr.arc(cx, cy, radius, 0, 2 * math.pi)
                cr.stroke()
        cr.set_dash([])
        return False

    def _circle_hide(self):
        try:
            if self.circle_window is not None:
                self.circle_window.hide()
        except Exception:
            pass

    def _circle_look_later(self, state):
        self._circle_look(state)
        return False

    def _circle_look(self, state):
        """A completed circle: snapshot its box and capture it, off-thread.

        The drawing and the face window hide only for the grab itself, so
        neither is in the picture and neither stays hidden while the capture
        lands; the face is back before the capture envelope is posted."""
        self._circle_hide()
        box = circle_box(state)
        if box is None:
            return
        self._clear_context()
        self.capture = None
        self.show_bubble("Looking\u2026", seconds=30)
        self._hide_window()
        threading.Thread(target=self._circle_look_thread,
                         args=(box, list(state.get("points") or []),
                               state.get("shape") or circle_classify(state.get("points"))),
                         daemon=True).start()

    def _circle_reshow(self):
        if self.window and not self.stop_event.is_set():
            self._show_window()
        return False

    def _circle_look_thread(self, box, points=None, shape=None):
        text = "I could not look at that just now."
        capture = None
        try:
            image = self._circle_capture(box, points, shape)
            GLib.idle_add(self._circle_reshow)
            if image:
                form = {"op": "capture", "image": image}
                if shape in ("circle", "ellipse", "square", "rectangle"):
                    form["shape"] = shape
                answer = self.client.post_form(
                    "/manager/sound/wake/look", form, timeout=90)
                if isinstance(answer, dict) and not answer.get("error"):
                    kind = str(answer.get("kind") or "")
                    if answer.get("ok") and kind in ("image", "text"):
                        capture = {
                            "kind": kind,
                            "image": image,
                            "shape": str(answer.get("shape") or shape or ""),
                            "speak": bool(answer.get("speak")),
                        }
                        if kind == "text":
                            capture["text"] = str(answer.get("text") or "")
                        elif isinstance(answer.get("image"), dict):
                            # Keep the local masked PNG for Copy/Screenshot;
                            # the envelope only names its mime type.
                            capture["mime"] = str(
                                answer["image"].get("mime") or "image/png")
                    elif answer.get("text"):
                        text = str(answer.get("text"))
                elif isinstance(answer, dict) and answer.get("error"):
                    text = str(answer.get("error"))
        except Exception:
            self.log.exception("circle look failed")
        if capture is not None:
            GLib.idle_add(self._circle_capture_ready, capture)
        else:
            GLib.idle_add(self._circle_answer, text)

    def _circle_capture_ready(self, capture):
        self._circle_reshow()
        self.capture = capture
        self._clear_context()
        self.show_bubble("Captured.", seconds=60)
        return False

    def _circle_answer(self, text):
        self._circle_reshow()
        self.capture = None
        self.show_bubble(text, seconds=60)
        return False

    def _circle_capture(self, box, points=None, shape=None):
        """Grab this display, crop to the drawn shape's box and mask
        everything outside the drawn outline to black (base64 PNG).

        The same tool ladder as the manager's own screen grab: ImageMagick
        import, scrot, gnome-screenshot, or grim under Wayland. No converter
        or a failed mask means no snapshot at all: the full-screen grab is
        never sent in place of the circled area."""
        x0, y0, x1, y1 = (int(round(v)) for v in box)
        width = max(1, x1 - x0)
        height = max(1, y1 - y0)
        tmpdir = tempfile.mkdtemp(prefix="jawnos-circle-")
        png = os.path.join(tmpdir, "screen.png")
        cmds = []
        imp = shutil.which("import")
        scrot = shutil.which("scrot")
        gnome = shutil.which("gnome-screenshot")
        grim = shutil.which("grim")
        if imp:
            cmds.append([imp, "-window", "root", png])
        if scrot:
            cmds.append([scrot, "-o", png])
        if gnome:
            cmds.append([gnome, "-f", png])
        if grim and os.environ.get("WAYLAND_DISPLAY"):
            cmds.append([grim, png])
        grabbed = False
        for cmd in cmds:
            try:
                subprocess.run(cmd, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=20, check=False)
            except Exception:
                continue
            if os.path.exists(png) and os.path.getsize(png) > 0:
                grabbed = True
                break
        if not grabbed:
            return None
        conv = shutil.which("magick") or shutil.which("convert")
        if not conv:
            return None
        cropped = os.path.join(tmpdir, "crop.png")
        try:
            subprocess.run([conv, png, "-crop", "%dx%d+%d+%d" % (width, height, x0, y0),
                            "+repage", cropped],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=20, check=False)
        except Exception:
            return None
        if not (os.path.exists(cropped) and os.path.getsize(cropped) > 0):
            return None
        out = cropped
        # Mask outside the drawn outline (the trail itself, down-sampled):
        # for a circle/ellipse this blacks the box corners, for a square or
        # rectangle it keeps the drawn box and trims hand-rounded corners.
        trail = [(float(pt[0]) - x0, float(pt[1]) - y0)
                 for pt in (points or [])]
        if len(trail) >= 3:
            step = max(1, int(math.ceil(len(trail) / 64.0)))
            outline = trail[::step]
            draw = "polygon " + " ".join(
                "%d,%d" % (round(px), round(py)) for px, py in outline)
            mask = os.path.join(tmpdir, "mask.png")
            masked = os.path.join(tmpdir, "masked.png")
            try:
                subprocess.run([conv, "-size", "%dx%d" % (width, height),
                                "xc:black", "-fill", "white", "-draw", draw, mask],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=20, check=False)
                subprocess.run([conv, cropped, mask, "-compose", "CopyOpacity",
                                "-composite", "-background", "black",
                                "-alpha", "remove", "-alpha", "off", masked],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=20, check=False)
            except Exception:
                return None
            if not (os.path.exists(masked) and os.path.getsize(masked) > 0):
                return None
            out = masked
        elif shape in ("circle", "ellipse"):
            return None
        resized = os.path.join(tmpdir, "resized.png")
        try:
            subprocess.run([conv, out, "-resize", "1024x1024>", resized],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=20, check=False)
        except Exception:
            pass
        if os.path.exists(resized) and os.path.getsize(resized) > 0:
            out = resized
        try:
            with open(out, "rb") as fh:
                return base64.b64encode(fh.read()).decode("ascii")
        except OSError:
            return None

    # ---- circle capture actions -----------------------------------------

    def _capture_action(self, action):
        """Run one bubble action on the held circle capture."""
        if action == "copy":
            self._capture_copy()
            return
        if action == "screenshot":
            self._capture_shot_open()
            return
        capture = self.capture if isinstance(self.capture, dict) else None
        if not capture or action not in ("read", "translate", "detect"):
            return
        fields = capture_form(capture, action)
        self.show_bubble("Working\u2026", seconds=60)

        def work():
            try:
                answer = self.client.post_form(
                    "/manager/sound/wake/look", fields, timeout=90)
            except Exception:
                self.log.exception("capture %s failed", action)
                answer = None
            GLib.idle_add(self._capture_action_done, action, answer)
        threading.Thread(target=work, daemon=True).start()

    def _capture_action_done(self, action, answer):
        text = ""
        if isinstance(answer, dict):
            if answer.get("error"):
                text = str(answer.get("error"))
            elif action == "read":
                text = str(answer.get("text") or "")
                if answer.get("speak") and text:
                    self._speak_answer(text)
            elif action == "translate":
                text = str(answer.get("translation") or answer.get("text") or "")
            elif action == "detect":
                text = str(answer.get("text") or "")
        if not text:
            text = "I could not do that just now."
        self.show_bubble(text, seconds=60)
        return False

    def _speak_answer(self, text):
        """Speak through the house voice route the page uses."""
        said = str(text or "").strip()
        if not said:
            return

        def work():
            try:
                self.client.post_form(
                    "/manager/assistant/say",
                    {"text": said[:800], "kind": "answer"}, timeout=20)
            except Exception as exc:
                self.log.warning("speak request failed: %s", exc)
        threading.Thread(target=work, daemon=True).start()

    def _capture_copy(self):
        capture = self.capture if isinstance(self.capture, dict) else None
        if not capture:
            return
        text = str(capture.get("text") or "").strip()
        image = str(capture.get("image") or "")
        try:
            clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
            if text:
                clipboard.set_text(text, -1)
                clipboard.store()
                self.show_bubble("Copied.", seconds=20)
                return
            if image:
                data = image_bytes(image)
                if not data:
                    raise ValueError("empty image")
                loader = GdkPixbuf.PixbufLoader()
                loader.write(data)
                loader.close()
                pixbuf = loader.get_pixbuf()
                if pixbuf is None:
                    raise ValueError("unreadable picture")
                clipboard.set_image(pixbuf)
                clipboard.store()
                self.show_bubble("Copied.", seconds=20)
                return
        except Exception as exc:
            self.log.warning("copy failed: %s", exc)
            self.show_bubble("I could not copy that.", seconds=20)
            return
        self.show_bubble("Nothing to copy.", seconds=20)

    def _capture_shot_open(self):
        if not isinstance(self.capture, dict):
            return
        if not self.capture.get("image"):
            self.show_bubble("No picture to save.", seconds=20)
            return
        self.capture_shot_entry.set_text("")
        self._capture_suggest_clear()
        self.capture_shot.show()
        self._sync_bubble_parts()
        self.bubble_capture.show()
        self._set_bubble_typing_focus(True)
        GLib.idle_add(self._grab_capture_entry)

    def _grab_capture_entry(self):
        if self.stop_event.is_set() or not self.window:
            return False
        try:
            if self.capture_shot_entry.get_visible():
                self.window.present()
                self.capture_shot_entry.grab_focus()
        except Exception:
            pass
        return False

    def _capture_shot_close(self):
        if self.capture_suggest_timer:
            GLib.source_remove(self.capture_suggest_timer)
            self.capture_suggest_timer = 0
        self.capture_suggest_gen += 1
        if getattr(self, "capture_shot", None) is not None:
            self.capture_shot.hide()
            self._capture_suggest_clear()
        return False

    def _capture_suggest_clear(self):
        try:
            for child in self.capture_suggest_box.get_children():
                child.destroy()
        except Exception:
            pass

    def _capture_suggest_changed(self, *_args):
        if self.capture_suggest_timer:
            GLib.source_remove(self.capture_suggest_timer)
        self.capture_suggest_timer = GLib.timeout_add(
            250, self._capture_suggest_fire)
        return False

    def _capture_suggest_fire(self):
        self.capture_suggest_timer = 0
        try:
            query = str(self.capture_shot_entry.get_text() or "").strip()
        except Exception:
            query = ""
        self.capture_suggest_gen += 1
        gen = self.capture_suggest_gen

        def work():
            try:
                path = ("/manager/thejawn/apps/suggest?q="
                        + urllib.parse.quote(query))
                raw = self.client.get_text(path, timeout=6)
                data = json.loads(raw) if raw else None
            except Exception:
                data = None
            apps = data.get("apps") if isinstance(data, dict) else None
            GLib.idle_add(self._capture_suggest_show, gen, query, apps)
        threading.Thread(target=work, daemon=True).start()
        return False

    def _capture_suggest_show(self, gen, query, apps):
        if gen != self.capture_suggest_gen or not isinstance(apps, list):
            return False
        if not self.capture_shot.get_visible():
            return False
        try:
            current = str(self.capture_shot_entry.get_text() or "").strip()
        except Exception:
            current = ""
        if current != query:
            return False
        self._capture_suggest_clear()
        for entry in apps[:6]:
            if not isinstance(entry, dict):
                continue
            app = str(entry.get("app") or "").strip()
            if not app:
                continue
            title = str(entry.get("title") or app).strip()
            label = (title if title and title.lower() != app.lower()
                     else app.replace("_", " ").title())
            button = Gtk.Button(label=label)
            safe = re.sub(r"[^A-Za-z0-9_-]", "-", app)
            button.set_name("jawn_bubble_capture_app_" + safe)
            button.set_relief(Gtk.ReliefStyle.NONE)
            button.connect("clicked",
                           lambda _b, value=app: self._capture_suggest_pick(value))
            button.show()
            self.capture_suggest_box.pack_start(button, False, False, 0)
        if self.capture_suggest_box.get_children():
            self.capture_suggest_box.show_all()
        return False

    def _capture_suggest_pick(self, app):
        try:
            self.capture_shot_entry.set_text(str(app or ""))
        except Exception:
            pass
        self._capture_suggest_clear()
        return False

    def _capture_save_app(self):
        capture = self.capture if isinstance(self.capture, dict) else None
        if not capture or not capture.get("image"):
            self.show_bubble("No picture to save.", seconds=20)
            return
        try:
            app = str(self.capture_shot_entry.get_text() or "").strip()
        except Exception:
            app = ""
        form = {"image": str(capture.get("image") or "")}
        if app:
            form["app"] = app
        shape = str(capture.get("shape") or "")
        if shape in ("circle", "ellipse", "square", "rectangle"):
            form["shape"] = shape
        self._capture_shot_close()
        self.show_bubble("Saving\u2026", seconds=60)

        def work():
            try:
                answer = self.client.post_form(
                    "/manager/thejawn/capture/save", form, timeout=30)
            except Exception:
                self.log.exception("capture save failed")
                answer = None
            GLib.idle_add(self._capture_save_done, answer)
        threading.Thread(target=work, daemon=True).start()

    def _capture_save_done(self, answer):
        if isinstance(answer, dict) and answer.get("ok"):
            app_name = str(answer.get("app_name") or answer.get("app") or "Camera")
            self.show_bubble("Saved to " + app_name, seconds=30)
        elif isinstance(answer, dict) and answer.get("error"):
            self.show_bubble(str(answer.get("error")), seconds=30)
        else:
            self.show_bubble("I could not save that picture.", seconds=30)
        return False

    def _tap(self):
        """A single tap shows the status; a second inside the beat listens.

        The single-tap bubble waits out the double-tap beat so a double tap
        never flashes a status line before it arms the listener."""
        now = time.time()
        if now - self.last_tap_at <= 0.32:
            self.last_tap_at = 0.0
            if self.tap_timer:
                GLib.source_remove(self.tap_timer)
                self.tap_timer = 0
            self._listen_from_tap()
            return
        self.last_tap_at = now
        if self.tap_timer:
            GLib.source_remove(self.tap_timer)
        self.tap_timer = GLib.timeout_add(320, self._single_tap)

    def _show_tapped_line(self):
        """A tap shows the last Guide line when it is newer than the last
        exchange (the at-load baseline line counts), sticky like the
        WebUI's tap-opened bubble. False when there is nothing to show."""
        text = str(getattr(self, "bubble_line_text", "") or "").strip()
        if not text:
            return False
        line_ts = getattr(self, "bubble_line_ts", 0) or 0
        exchange_at = getattr(self, "bubble_exchange_at", 0) or 0
        if line_ts and exchange_at and line_ts < exchange_at:
            return False
        kind = str(getattr(self, "bubble_line_kind", "") or "")
        line_id = str(getattr(self, "bubble_line_id", "") or "")
        self.bubble_verdict_id = line_id if kind in ("rest", "agenda") else ""
        self.bubble_shown_id = line_id
        self.show_bubble(text, sticky=True)
        self._set_bubble_typing_focus(True)
        GLib.idle_add(self._grab_bubble_input)
        return True

    def _single_tap(self):
        # A tap toggles the bubble, like the webui's: a bubble already up is
        # put away, else the last thing said when there is one, else the chat.
        self.tap_timer = 0
        if self.bubble.get_visible():
            self._hide_bubble()
            return False
        if self._show_tapped_line():
            self._tap_open_extras()
            return False
        self.show_chat_bubble()
        self._tap_open_extras()
        return False

    def _tap_open_extras(self):
        """A tap-opened bubble: shared thread and context-aware actions."""
        self.capture = None
        self._clear_context()
        self._sync_bubble_parts()
        self._load_bubble_context()
        self._load_bubble_thread()

    def _clear_context(self):
        self.bubble_context_gen += 1
        self.bubble_context_data = None
        if getattr(self, "bubble_context", None) is not None:
            self._context_actions_clear()
            self.bubble_context.hide()
        return False

    def _context_actions_clear(self):
        try:
            self.bubble_context_label.set_text("")
            for child in self.bubble_context_actions.get_children():
                child.destroy()
        except Exception:
            pass

    def _load_bubble_context(self):
        self.bubble_context_gen += 1
        gen = self.bubble_context_gen
        payload = context_payload(
            self.front_app, self.layout, self.face_character,
            self._device_uuid())
        form = {"context": json.dumps(payload)}
        for key, value in payload.items():
            form[key] = str(value)

        def work():
            try:
                answer = self.client.post_form(
                    "/manager/thejawn/context", form, timeout=10)
            except Exception:
                answer = None
            GLib.idle_add(self._apply_bubble_context, gen, answer)
        threading.Thread(target=work, daemon=True).start()

    def _apply_bubble_context(self, gen, answer):
        if gen != self.bubble_context_gen:
            return False
        if not isinstance(answer, dict) or not answer.get("ok"):
            return False
        if (not self.bubble.get_visible() or self.bubble_voice
                or self.capture is not None):
            return False
        actions = [item for item in (answer.get("actions") or [])
                   if isinstance(item, dict)][:4]
        label = str(answer.get("label") or "").strip()
        detail = str(answer.get("detail") or "").strip()
        if not label and not detail and not actions:
            return False
        self.bubble_context_data = {
            "label": label,
            "detail": detail,
            "actions": actions,
            "app": str(answer.get("app") or ""),
            "package": str(answer.get("package") or ""),
        }
        self._render_context()
        self._sync_bubble_parts()
        if self.bubble.get_visible():
            face = self._face_screen_pos()
            if face:
                self._schedule_bubble_anchor(face)
            self._queue_canvas()
        return False

    def _render_context(self):
        ctx = (self.bubble_context_data
               if isinstance(self.bubble_context_data, dict) else {})
        label = str(ctx.get("label") or "").strip()
        detail = str(ctx.get("detail") or "").strip()
        text = label
        if detail and detail != label:
            text = (label + " \u2014 " + detail) if label else detail
        self.bubble_context_label.set_text(text)
        self.bubble_context_label.set_visible(bool(text))
        self._context_actions_clear()
        for action in ctx.get("actions") or []:
            if not isinstance(action, dict):
                continue
            title = str(action.get("label") or action.get("id")
                        or action.get("op") or "").strip()
            if not title:
                continue
            button = Gtk.Button(label=title)
            ident = str(action.get("id") or action.get("op") or "act")
            button.set_name("jawn_bubble_context_"
                            + re.sub(r"[^A-Za-z0-9_-]", "-", ident))
            button.set_relief(Gtk.ReliefStyle.NONE)
            button.connect("clicked",
                           lambda _b, payload=dict(action):
                           self._context_action(payload))
            button.show()
            self.bubble_context_actions.pack_start(button, False, False, 0)
        if self.bubble_context_actions.get_children():
            self.bubble_context_actions.show_all()

    def _context_action(self, action):
        if not isinstance(action, dict):
            return
        op = str(action.get("op") or "").strip()
        if not op:
            return
        if op == "web_measure":
            self.show_bubble(
                "Bring the web window forward and use its measure tool.",
                seconds=30)
            self._open_desktop()
            return
        if op == "web_save":
            self.show_bubble(
                "Select the text on the page, then tap Jawn to save it.",
                seconds=30)
            return
        form = {"op": op}
        for key in ("package", "app", "text", "to", "account"):
            value = action.get(key)
            if value is not None and str(value) != "":
                form[key] = str(value)

        def work():
            try:
                answer = self.client.post_form(
                    "/manager/thejawn/context/act", form, timeout=20)
            except Exception:
                self.log.exception("context action %s failed", op)
                answer = None
            GLib.idle_add(self._context_action_done, op, answer)
        threading.Thread(target=work, daemon=True).start()

    def _context_action_done(self, op, answer):
        text = ""
        if isinstance(answer, dict):
            if answer.get("error") and not answer.get("ok"):
                text = str(answer.get("error"))
            else:
                text = str(answer.get("text") or "")
                if not text:
                    if op == "reconcile":
                        text = "The ledger is reconciled."
                    elif op == "save_transcript":
                        text = "Saved the conversation."
                    elif op == "save_selection":
                        text = "Saved the selection."
                    elif op == "translate_selection":
                        text = str(answer.get("translation") or "")
                    elif op == "read_selection":
                        text = str(answer.get("selection") or "")
                    if not text and answer.get("error"):
                        text = str(answer.get("error"))
        if not text:
            text = "I could not do that just now."
        self.show_bubble(text, seconds=30)
        return False

    def _load_bubble_thread(self):
        self.bubble_thread_gen += 1
        gen = self.bubble_thread_gen
        character = str(self.face_character or self.character_choice or "").strip()
        path = "/manager/thejawn/thread?limit=6"
        if character:
            path += "&character=" + urllib.parse.quote(character)

        def work():
            try:
                raw = self.client.get_text(path, timeout=6)
                data = json.loads(raw) if raw else None
            except Exception:
                data = None
            turns = data.get("turns") if isinstance(data, dict) else None
            if isinstance(turns, list):
                GLib.idle_add(self._apply_bubble_thread, gen, turns)
        threading.Thread(target=work, daemon=True).start()

    def _apply_bubble_thread(self, gen, turns):
        if gen != self.bubble_thread_gen:
            return False
        if not self.bubble.get_visible() or self.capture is not None:
            return False
        if getattr(self, "bubble_watchdog", 0):
            return False
        if str(self.bubble_you.get_text() or "").strip() == "Thinking\u2026":
            return False
        pairs = thread_exchanges(turns, limit=2)
        if not pairs:
            return False
        last = pairs[-1]
        prev = pairs[-2] if len(pairs) >= 2 else ("", "")
        self.bubble_you_prev.set_text(str(prev[0] or "").strip())
        self.bubble_reply_prev.set_text(str(prev[1] or "").strip())
        self.bubble_you.set_text(str(last[0] or "").strip())
        self.bubble_reply.set_text(str(last[1] or "").strip())
        if last[0] and last[1]:
            self.bubble_last_you = str(last[0]).strip()
            self.bubble_last_reply = str(last[1]).strip()
        self._sync_chat_labels()
        self._queue_canvas()
        return False

    def _listen_from_tap(self):
        # The double tap is a listening toggle, as on the page companion: the
        # first one arms the listener, a second one puts it down again. The
        # ring carries the state; any speech bubble is put away so only the
        # ring stays on the glass.
        self._hide_bubble()
        self._toggle_listening()

    def _status_bubble(self):
        if not self.listening:
            self.show_bubble("I am not listening.")
        elif self.capturing:
            self.show_bubble("I heard you\u2026", voice=True)
        elif self.last_reply:
            self.show_bubble(self.last_reply, voice=True)
        else:
            self.show_bubble('Listening for \u201c%s\u201d.' % self.mode_label,
                             voice=True)

    def _menu_spec(self):
        """The shared menu the page companion reads too.

        The manager owns the rows (labels, order, radio vs command) so the
        native widget and the in-page Jawn cannot drift apart. If the manager
        is asleep, a local copy keeps the menu usable while it wakes.
        """
        spec = None
        try:
            raw = self.client.get_text("/manager/sound/wake/menu",
                                       timeout=3, limit=120000)
            spec = json.loads(raw) if raw else None
        except Exception:
            spec = None
        if (isinstance(spec, dict) and isinstance(spec.get("groups"), list)
                and spec.get("groups")):
            choice = spec.get("character")
            if isinstance(choice, str) and choice:
                self.character_choice = choice
            return spec
        return self._menu_fallback()

    def _menu_fallback(self):
        return {
            "listening": 1 if self.listening else 0,
            "groups": [
                {"head": "Activity", "submenu": True, "items": [
                    {"id": "status:active", "label": "Active", "kind": "radio"},
                    {"id": "status:calm", "label": "Calm", "kind": "radio"},
                    {"id": "status:idle", "label": "Idle", "kind": "radio"},
                ]},
                {"head": "Size", "submenu": True, "items": [
                    {"id": "size:small", "label": "Small", "kind": "radio"},
                    {"id": "size:medium", "label": "Medium", "kind": "radio"},
                    {"id": "size:large", "label": "Large", "kind": "radio"},
                    {"id": "size:xl", "label": "Extra large", "kind": "radio"},
                    {"id": "size:gigantic", "label": "Gigantic", "kind": "radio"},
                    {"id": "size:humungous", "label": "Humungous", "kind": "radio"},
                ]},
                {"head": "Jawn", "items": [
                    {"id": "surface:webui", "label": "WebUI Jawn",
                     "kind": "radio"},
                    {"id": "surface:desktop", "label": "Desktop overlay",
                     "kind": "radio"},
                    {"id": "surface:adaptive", "label": "Adaptive",
                     "kind": "radio"},
                ]},
                {"head": "Position", "items": [
                    {"id": "position:pin",
                     "label": "Set as number 1 position", "kind": "radio"},
                ]},
                {"head": None, "items": [
                    {"id": "chat:open", "label": "Chat", "kind": "item"},
                    {"id": "outfit:next", "label": "Change outfit", "kind": "item"},
                    {"id": "listen:toggle",
                     "label": "Stop listening" if self.listening else "Start listening",
                     "kind": "item"},
                    {"id": "open:webui", "label": "Open WebUI", "kind": "item"},
                    {"id": "open:desktop", "label": "Open Desktop",
                     "kind": "item"},
                    {"id": "quit:jawn", "label": "Quit the floating Jawn",
                     "kind": "item"},
                ]},
            ],
        }

    def _menu_checked(self, row_id):
        if row_id.startswith("status:"):
            return row_id.split(":", 1)[1] == self.status
        if row_id.startswith("size:"):
            return row_id.split(":", 1)[1] == self.size
        if row_id.startswith("character:"):
            return row_id.split(":", 1)[1] == self.character_choice
        if row_id == "position:pin":
            return self._pin_active()
        if row_id == "surface:webui":
            return self.surface == "webui"
        if row_id == "surface:desktop":
            return self.surface == "desktop"
        if row_id == "surface:adaptive":
            return self.surface == "adaptive"
        return False

    def _companion_reading(self):
        try:
            raw = self.client.get_text("/manager/sound/wake/companion?state=1",
                                       timeout=3, limit=120000)
            reading = json.loads(raw) if raw else None
        except Exception:
            reading = None
        return reading if isinstance(reading, dict) else None

    def _refresh_size(self):
        """The house size setting, so the Size submenu ticks the Guide pill's
        choice even when it was changed from the page, not from this menu;
        he is redrawn at that size too."""
        reading = self._companion_reading()
        if reading is not None:
            self._apply_size(str(reading.get("size") or ""))

    def _menu_group_head(self, group):
        head = str(group.get("head") or "Activity")
        if head in ("Status", "Activity"):
            head = "Activity: " + self.status.capitalize()
        elif head == "Size":
            head += ": " + SIZE_LABELS.get(self.size, "Medium")
        elif head == "Character":
            current = "character:" + self.character_choice
            for item in group.get("items") or []:
                if (isinstance(item, dict)
                        and item.get("id") == current):
                    head += ": " + str(item.get("label")
                                        or self.character_choice)
                    break
        return head

    def _menu_add_items(self, box, items):
        for item in items or []:
            item = item if isinstance(item, dict) else {}
            row_id = str(item.get("id") or "")
            if not row_id:
                continue
            text = str(item.get("label") or row_id)
            if item.get("kind") == "radio":
                text = ("\u25cf " if self._menu_checked(row_id) else "   ") + text
            row = Gtk.Button(label=text)
            row.set_relief(Gtk.ReliefStyle.NONE)
            row.set_halign(Gtk.Align.FILL)
            row.get_style_context().add_class("jawn_menu_row")
            child = row.get_child()
            if isinstance(child, Gtk.Label):
                child.set_xalign(0)
            row.connect("clicked",
                        lambda _b, action=row_id: self._menu_choose(action))
            box.pack_start(row, False, False, 0)

    def _menu_choose(self, row_id):
        self._menu_close()
        self._menu_act(row_id)
        return True

    def _menu_close(self):
        if self.menu_window is None:
            return
        try:
            if self.layer_shell and GtkLayerShell is not None:
                GtkLayerShell.set_keyboard_mode(
                    self.menu_window, GtkLayerShell.KeyboardMode.NONE)
            self.menu_window.hide()
            if self.menu_backdrop is not None:
                self.menu_backdrop.hide()
        except Exception:
            pass

    def _menu_backdrop_press(self, *_args):
        self._menu_close()
        return True

    def _menu_key(self, _widget, event):
        try:
            if event.keyval == Gdk.KEY_Escape:
                self._menu_close()
                return True
        except Exception:
            pass
        return False

    def _menu_height(self, spec):
        rows = 0
        for group in spec.get("groups") or []:
            group = group if isinstance(group, dict) else {}
            rows += len(group.get("items") or [])
            if group.get("submenu") or group.get("head"):
                rows += 1
        groups = len(spec.get("groups") or [])
        return min(MENU_MAX_HEIGHT,
                   max(80, 8 + rows * 29 + max(0, groups - 1) * 9))

    def _build_menu_window(self):
        """The companion menu is its own layer-shell surface, not a Gtk.Menu

        GTK's menu popup from a layer-shell window is an xdg_popup with no
        xdg_surface parent; the JawnOS compositor rejected it (and older
        builds crashed). An overlay layer surface with margins and the layer
        keyboard while it is open is a proper Wayland surface on both Sway
        and the JawnOS compositor.
        """
        if self.menu_window is not None:
            return self.menu_window
        win = Gtk.Window(type=Gtk.WindowType.POPUP)
        win.set_name("jawn_menu_window")
        win.set_title("JawnOS menu")
        win.set_decorated(False)
        win.set_resizable(False)
        win.set_app_paintable(True)
        screen = win.get_screen()
        visual = screen.get_rgba_visual()
        if visual and screen.is_composited():
            win.set_visual(visual)
        win.connect("key-press-event", self._menu_key)
        if self.layer_shell and GtkLayerShell is not None:
            try:
                GtkLayerShell.init_for_window(win)
                GtkLayerShell.set_namespace(win, "jawnos-voice-menu")
                GtkLayerShell.set_layer(win, GtkLayerShell.Layer.OVERLAY)
                GtkLayerShell.set_exclusive_zone(win, -1)
                GtkLayerShell.set_keyboard_mode(
                    win, GtkLayerShell.KeyboardMode.NONE)
                for edge in (GtkLayerShell.Edge.LEFT,
                             GtkLayerShell.Edge.TOP):
                    GtkLayerShell.set_anchor(win, edge, True)
            except Exception as exc:
                self.log.warning("menu layer-shell unavailable: %s", exc)
        else:
            win.set_keep_above(True)
            win.set_skip_taskbar_hint(True)
            win.set_skip_pager_hint(True)
            win.set_type_hint(Gdk.WindowTypeHint.NOTIFICATION)
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        outer.set_name("jawn_menu_outer")
        outer.set_size_request(MENU_WIDTH, -1)
        scroller = Gtk.ScrolledWindow()
        scroller.set_name("jawn_menu_scroll")
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroller.set_max_content_height(MENU_MAX_HEIGHT)
        scroller.set_propagate_natural_height(True)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        box.set_name("jawn_menu_box")
        scroller.add(box)
        outer.pack_start(scroller, True, True, 0)
        win.add(outer)
        self.menu_window = win
        self.menu_box = box
        self.menu_scroll = scroller
        return win

    def _build_menu_backdrop(self):
        """A full-output transparent layer surface behind the menu.

        A press anywhere outside the menu hits this surface and closes it; the
        menu itself is on the OVERLAY layer above this TOP-layer backdrop.
        """
        if self.menu_backdrop is not None:
            return self.menu_backdrop
        win = Gtk.Window(type=Gtk.WindowType.POPUP)
        win.set_name("jawn_menu_backdrop")
        win.set_title("JawnOS menu backdrop")
        win.set_decorated(False)
        win.set_resizable(False)
        win.set_accept_focus(False)
        win.set_focus_on_map(False)
        win.set_can_focus(False)
        win.set_app_paintable(True)
        screen = win.get_screen()
        visual = screen.get_rgba_visual()
        if visual and screen.is_composited():
            win.set_visual(visual)
        win.add_events(Gdk.EventMask.BUTTON_PRESS_MASK
                       | Gdk.EventMask.BUTTON_RELEASE_MASK)
        win.connect("button-press-event", self._menu_backdrop_press)
        if self.layer_shell and GtkLayerShell is not None:
            try:
                GtkLayerShell.init_for_window(win)
                GtkLayerShell.set_namespace(
                    win, "jawnos-voice-menu-backdrop")
                GtkLayerShell.set_layer(win, GtkLayerShell.Layer.TOP)
                GtkLayerShell.set_exclusive_zone(win, -1)
                GtkLayerShell.set_keyboard_mode(
                    win, GtkLayerShell.KeyboardMode.NONE)
                for edge in (GtkLayerShell.Edge.LEFT,
                             GtkLayerShell.Edge.RIGHT,
                             GtkLayerShell.Edge.TOP,
                             GtkLayerShell.Edge.BOTTOM):
                    GtkLayerShell.set_anchor(win, edge, True)
            except Exception as exc:
                self.log.warning(
                    "menu backdrop layer-shell unavailable: %s", exc)
        else:
            win.set_keep_above(True)
            win.set_skip_taskbar_hint(True)
            win.set_skip_pager_hint(True)
            win.set_type_hint(Gdk.WindowTypeHint.NOTIFICATION)
        self.menu_backdrop = win
        return win

    def _menu(self, event):
        # Opening the menu is not a tap: a single tap still waiting out its
        # double-tap beat must not pop the bubble under the menu.
        if self.tap_timer:
            GLib.source_remove(self.tap_timer)
            self.tap_timer = 0
        self.last_tap_at = 0.0
        self._refresh_size()
        spec = self._menu_spec()
        self.surface = str(spec.get("surface") or self.surface or "desktop")
        win = self._build_menu_window()
        box = self.menu_box
        for child in list(box.get_children()):
            box.remove(child)
        groups = spec.get("groups") or []
        for index, group in enumerate(groups):
            group = group if isinstance(group, dict) else {}
            head = (self._menu_group_head(group) if group.get("submenu")
                    else group.get("head"))
            if head:
                title = Gtk.Label(label=str(head))
                title.set_xalign(0)
                title.get_style_context().add_class("jawn_menu_head")
                box.pack_start(title, False, False, 0)
            self._menu_add_items(box, group.get("items") or [])
            if index < len(groups) - 1:
                sep = Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL)
                sep.set_margin_top(3)
                sep.set_margin_bottom(3)
                box.pack_start(sep, False, False, 0)
        box.show_all()
        backdrop = self._build_menu_backdrop()
        backdrop.show_all()
        win.show_all()
        height = self._menu_height(spec)
        screen = win.get_screen()
        sw, sh = screen.get_width(), screen.get_height()
        wx, wy = self._window_origin()
        px = wx + float(getattr(event, "x", 0) or 0)
        py = wy + float(getattr(event, "y", 0) or 0)
        if not self.layer_shell:
            px = float(getattr(event, "x_root", px) or px)
            py = float(getattr(event, "y_root", py) or py)
            try:
                backdrop.move(0, 0)
                backdrop.resize(sw, sh)
            except Exception:
                pass
        left = int(min(max(8, px + 4), max(8, sw - MENU_WIDTH - 8)))
        top = int(min(max(8, py + 4), max(8, sh - height - 8)))
        if self.layer_shell and GtkLayerShell is not None:
            try:
                GtkLayerShell.set_margin(win, GtkLayerShell.Edge.LEFT, left)
                GtkLayerShell.set_margin(win, GtkLayerShell.Edge.TOP, top)
                GtkLayerShell.set_keyboard_mode(
                    win, GtkLayerShell.KeyboardMode.EXCLUSIVE)
                win.present()
            except Exception:
                pass
        else:
            try:
                win.resize(MENU_WIDTH, height)
                win.move(left, top)
                win.present()
            except Exception:
                pass
        return True

    def _menu_act(self, row_id):
        if not row_id:
            return
        if row_id.startswith("status:"):
            self._set_status(row_id.split(":", 1)[1])
            return
        if row_id.startswith("size:"):
            self._set_size(row_id.split(":", 1)[1])
            return
        if row_id.startswith("character:"):
            self._set_character(row_id.split(":", 1)[1])
            return
        if row_id == "chat:open":
            self._open_chat()
            return
        if row_id == "position:pin":
            self._pin_position()
            return
        if row_id == "outfit:next":
            self._next_outfit()
            return
        if row_id == "listen:toggle":
            self._toggle_listening()
            return
        if row_id == "open:webui":
            self._open_webui()
            return
        if row_id == "open:desktop":
            self._open_desktop()
            return
        if row_id == "surface:webui":
            self._set_surface("webui")
            return
        if row_id == "surface:desktop":
            self._set_surface("desktop")
            return
        if row_id == "surface:adaptive":
            self._set_surface("adaptive")
            return
        if row_id == "quit:jawn":
            self._quit()

    def _set_surface(self, surface):
        surface = surface if surface in ("webui", "desktop", "adaptive") else "desktop"
        previous = self.surface
        self.surface = surface
        if previous != surface:
            self._log_event("surface", extra={"from": previous, "to": surface})
        result = None
        try:
            result = self.client.post_form("/manager/sound/wake/surface",
                                           {"surface": surface})
        except Exception:
            result = None
        if surface == "webui":
            # The route has stopped this process (or is about to); the page
            # takes the companion over and the setting keeps it there.
            if self.window and not self.stop_event.is_set():
                self._quit()
            return
        if surface == "adaptive":
            # Stay alive: the page draws while it is in front and this window
            # takes the glass back whenever the layout says it is not. Seed the
            # shared spot at once: _apply sees the surface already local.
            self.show_bubble("I will stay on the page while it is in front.")
            GLib.idle_add(self._publish_spot)
            return
        if isinstance(result, dict) and result.get("widget_running"):
            self.show_bubble("I am on the desktop.")
        else:
            self.show_bubble("The desktop overlay is already here.")

    def _set_status(self, status):
        self._apply_status(status)
        # The page companion reads the same house setting, so the choice made
        # here survives a quit and a reload.
        try:
            self.client.post_form("/manager/setting_setter", {
                "app": "health",
                "setting": "thejawn_companion_status",
                "value": status,
                "timestamp": int(time.time() * 1000),
            })
        except Exception:
            pass
        # No bubble: a menu choice is not a tap on him (the page and phone
        # surfaces answer these rows silently too).

    def _set_size(self, size):
        if size not in SIZE_LABELS:
            size = "medium"
        self._apply_size(size)
        # The same house setting the Guide pill and the page companion write,
        # so the choice holds wherever he is drawn.
        try:
            self.client.post_form("/manager/setting_setter", {
                "app": "health",
                "setting": "thejawn_companion_size",
                "value": size,
                "timestamp": int(time.time() * 1000),
            })
        except Exception:
            pass
        # No bubble, for the same reason as the status rows above.

    def _set_character(self, character):
        """Write the house-wide Guide character and mount it at once.

        The same setting the Intelligence pill writes. Shuffle is a choice:
        the reply's `id` is this slot's character, and the widget draws that
        one until the layout pushes a new slot."""
        character = str(character or "jawn")
        result = None
        try:
            result = self.client.post_form("/manager/intelligence/guide", {
                "op": "guide_character",
                "value": character,
            })
        except Exception:
            result = None
        self.character_choice = character
        resolved = ""
        if isinstance(result, dict):
            resolved = str(result.get("id") or "")
        self._load_face_async(resolved or character)

    def _pin_active(self):
        if not self.manual_spot or not self.window:
            return False
        pos = self._face_screen_pos()
        if pos is None:
            return False
        return (abs(self.manual_spot[0] - pos[0]) <= 2
                and abs(self.manual_spot[1] - pos[1]) <= 2)

    def _pin_position(self):
        if not self.window:
            return
        pos = self._face_screen_pos()
        if pos is None:
            return
        # The spot is the face on the glass, not the window's origin: which
        # side the bubble is on must not change where he is remembered.
        left, top = pos
        self.manual_spot = (left, top)
        self.manual_obstacles = self._current_obstacle_signature()
        self.displaced_from = None
        self.displaced_manual = False
        self.hint_spot = None
        spots = []
        for spot in self.spots:
            try:
                if (abs(float(spot.get("left")) - left) <= 2
                        and abs(float(spot.get("top")) - top) <= 2):
                    continue
            except (TypeError, ValueError, AttributeError):
                pass
            spots.append(spot)
        spots.insert(0, {"left": left, "top": top, "count": 999,
                         "last": time.time()})
        self.spots = spots[:3]
        save_layout(left, top, self.spots, manual=True)
        self._publish_spot_at(left, top)
        self.show_bubble("This is the number 1 position.")

    def _toggle_listening(self):
        # Off the UI thread: the wake post can take seconds on a waking
        # manager, and a double tap must not freeze the widget meanwhile.
        action = "disable" if self.listening else "enable"

        def work():
            try:
                result = self.client.post_form("/manager/sound/wake",
                                               {"action": action})
            except Exception:
                result = None
            result = result if isinstance(result, dict) else {}

            def write():
                if result.get("ok"):
                    wake = result.get("wake") if isinstance(result.get("wake"), dict) else {}
                    listening = bool(wake.get("listening"))
                    self.set_state(listening, bool(wake.get("capturing")),
                                   bool(wake.get("busy")),
                                   bool(wake.get("failed")))
                    if not listening:
                        self.bubble_oneshot = False
                else:
                    self.bubble_oneshot = False
                    self.show_bubble(str(result.get("error")
                                         or "I could not change the listener."))
                return False
            GLib.idle_add(write)
        threading.Thread(target=work, daemon=True).start()

    def _manager_url(self):
        try:
            port = core.jawn_working_port(self.client.jawn_dir)
        except Exception:
            port = 45545
        return "https://127.0.0.1:%d/manager" % port

    def _open_webui(self):
        os.system("xdg-open '%s' >/dev/null 2>&1 &" % self._manager_url())

    def _raise_above(self):
        """Keep the ornament above the desktop window it just brought forward.

        A maximized desktop page can be activated over an always-on-top utility
        window even though it asks for ABOVE. Re-assert the layer after the
        window manager has finished the activation. GDK's raise_ is the same
        restack request in-process: the old per-tick helper fork was an idle
        process spawn every 1.5 s, and neither form takes keyboard focus, so
        the Guide's composer keeps the caret.
        """
        if not self.window or self.layer_shell:
            return False
        try:
            self.window.set_keep_above(True)
            gdk_window = self.window.get_window()
            if gdk_window:
                gdk_window.raise_()
        except Exception:
            pass
        return False

    def _keep_above(self):
        """Re-assert the layer while he is on the glass.

        Some window managers raise the focused, maximized app over an ABOVE
        dock once more after the chat opens. A light restack (no focus) keeps
        the ornament visible through those raises without pulling the caret
        out of the Guide.
        """
        if not self.window or self.fullscreen_hidden or self.adaptive_hidden:
            return True
        if self.layer_shell:
            # wlr-layer-shell keeps the overlay above normal windows itself.
            return True
        try:
            if self.window.get_visible():
                self._raise_above()
        except Exception:
            pass
        return True

    def _raise_above_soon(self):
        # The activation is asynchronous and XFCE may re-raise the focused app
        # once more after the page has taken the caret; cover that settling
        # window rather than only the first frame.
        for delay in (200, 700, 1500, 2600):
            GLib.timeout_add(delay, self._raise_above)

    def _desktop_windows(self):
        """The app's real top-level windows, not the Qt helpers.

        `xdotool search --name` is a case-insensitive substring match, so a
        terminal whose title merely contains `~/jawnos` used to be mapped and
        activated with the app for an instant. Require the exact app title and
        skip the 1x1/3x3 helper windows that share it.
        """
        found = subprocess.run(
            ["xdotool", "search", "--pid", str(self.desktop_pid),
             "--name", "^JawnOS"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=2, text=True)
        usable = []
        for wid in [w for w in (found.stdout or "").split() if w]:
            geo = subprocess.run(
                ["xdotool", "getwindowgeometry", "--shell", wid],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                timeout=2, text=True)
            width = height = 0
            for line in (geo.stdout or "").splitlines():
                if line.startswith("WIDTH="):
                    try:
                        width = int(line.split("=", 1)[1])
                    except ValueError:
                        width = 0
                elif line.startswith("HEIGHT="):
                    try:
                        height = int(line.split("=", 1)[1])
                    except ValueError:
                        height = 0
            if width >= 100 and height >= 100:
                usable.append(wid)
        return usable

    def _open_desktop(self):
        """Bring the running desktop app forward (its control panel is there)."""
        self._raise_above_soon()
        if self.desktop_pid:
            try:
                windows = self._desktop_windows()
                for wid in windows:
                    subprocess.run(["xdotool", "windowmap", wid],
                                   stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, timeout=2)
                    subprocess.run(["xdotool", "windowactivate", wid],
                                   stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, timeout=2)
                if windows:
                    return
            except (OSError, subprocess.SubprocessError):
                pass
        if shutil.which("gtk-launch"):
            os.system("gtk-launch jawnos >/dev/null 2>&1 &")
        else:
            os.system("xdg-open '%s' >/dev/null 2>&1 &" % self._manager_url())

    def _device_uuid(self):
        """This machine's paired device id, as the page's localStorage wears it."""
        return core.local_device_uuid(self.client.jawn_dir)

    def _greeting_line(self):
        """A canned opener for the chat bubble, chosen locally by the hour.

        Opening the bubble never asks the model for these words. The server
        owns the pools (Voice.pm voice_companion_greetings) and this uses the
        last wake reading; GREETINGS is the pre-fetch fallback (t/1631 keeps
        the two in step). No repeat back to back.
        """
        import datetime
        hour = datetime.datetime.now().hour
        key = ("tired" if hour < 5 else "morning" if hour < 12
               else "day" if hour < 18 else "evening")
        pools = self.greetings if isinstance(self.greetings, dict) else {}
        pool = pools.get(key)
        if not isinstance(pool, list) or not pool:
            pool = GREETINGS[key]
        self.greeting_count += 1
        text = pool[(hour + self.greeting_count) % len(pool)]
        if text == self.greeting_last and len(pool) > 1:
            text = pool[(hour + self.greeting_count + 1) % len(pool)]
        self.greeting_last = text
        return text

    def _chat_bubble(self, toggle):
        self.show_bubble(self._greeting_line())

    def _open_chat(self, toggle=False, bubble_delay=0):
        # The floating Jawn's own panel, not a trip to the WebUI: the fling,
        # bubble open icon and Chat menu row all toggle one native window on
        # the shared thejawn_bubble conversation.
        if self.panel_window is not None and self.panel_window.get_visible() and toggle:
            self._hide_panel()
            return
        self._hide_bubble()
        self._show_panel()

    def _panel_character(self):
        return str(self.face_character or self.character_choice or "").strip()

    def _build_panel(self):
        if self.panel_window is not None:
            return self.panel_window
        win = Gtk.Window(type=Gtk.WindowType.TOPLEVEL)
        win.set_name("jawn_panel_window")
        win.set_title("Jawn \u2014 Guide")
        win.set_decorated(False)
        win.set_resizable(True)
        win.set_keep_above(True)
        win.set_skip_taskbar_hint(True)
        win.set_skip_pager_hint(True)
        win.set_default_size(390, 520)
        win.connect("delete-event", self._panel_delete_event)
        win.connect("key-press-event", self._panel_key)

        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        header = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        header.set_name("jawn_panel_header")
        header.set_margin_start(10)
        header.set_margin_end(10)
        header.set_margin_top(8)
        header.set_margin_bottom(8)
        title = Gtk.Label(label="Guide")
        title.set_name("jawn_panel_title")
        title.set_xalign(0)
        close = Gtk.Button(label="\u00d7")
        close.set_name("jawn_panel_close")
        close.set_relief(Gtk.ReliefStyle.NONE)
        close.set_size_request(24, 24)
        close.set_tooltip_text("Close the Guide panel")
        close.connect("clicked", lambda *_: self._hide_panel())
        header.pack_start(title, True, True, 0)
        header.pack_end(close, False, False, 0)
        outer.pack_start(header, False, False, 0)

        scroller = Gtk.ScrolledWindow()
        scroller.set_name("jawn_panel_scroll")
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroller.set_vexpand(True)
        chat = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        chat.set_name("jawn_panel_chat")
        chat.set_margin_start(10)
        chat.set_margin_end(10)
        chat.set_margin_top(8)
        chat.set_margin_bottom(8)
        chat.set_valign(Gtk.Align.START)
        scroller.add(chat)
        outer.pack_start(scroller, True, True, 0)

        status = Gtk.Label()
        status.set_name("jawn_panel_status")
        status.set_xalign(0)
        status.set_margin_start(10)
        status.set_margin_end(10)
        status.set_no_show_all(True)
        outer.pack_start(status, False, False, 0)

        composer = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=5)
        composer.set_margin_start(10)
        composer.set_margin_end(10)
        composer.set_margin_top(6)
        composer.set_margin_bottom(10)
        entry = Gtk.Entry()
        entry.set_name("jawn_panel_input")
        entry.set_placeholder_text("Ask Jawn\u2026")
        entry.connect("activate", lambda _e: self._panel_send(None))
        send = Gtk.Button(label="Send")
        send.set_name("jawn_panel_send")
        send.set_relief(Gtk.ReliefStyle.NONE)
        send.connect("clicked", self._panel_send)
        composer.pack_start(entry, True, True, 0)
        composer.pack_start(send, False, False, 0)
        outer.pack_start(composer, False, False, 0)

        win.add(outer)
        self.panel_window = win
        self.panel_list = chat
        self.panel_scroll = scroller
        self.panel_entry = entry
        self.panel_status = status
        win.show_all()
        status.hide()
        win.hide()
        return win

    def _panel_delete_event(self, *_args):
        self._hide_panel()
        return True

    def _panel_key(self, _widget, event):
        try:
            if event.keyval == Gdk.KEY_Escape:
                self._hide_panel()
                return True
        except Exception:
            pass
        return False

    def _show_panel(self):
        win = self._build_panel()
        win.show_all()
        if self.panel_status is not None and not self.panel_status.get_text().strip():
            self.panel_status.hide()
        try:
            width, height = win.get_size()
            face = self._face_screen_pos()
            screen = win.get_screen()
            sw, sh = screen.get_width(), screen.get_height()
            if face:
                x = min(face[0], max(0, sw - width - 12))
                y = min(face[1], max(0, sh - height - 12))
            else:
                x = max(0, (sw - width) // 2)
                y = max(0, (sh - height) // 2)
            win.move(int(x), int(y))
        except Exception:
            pass
        win.present()
        if self.panel_entry is not None:
            self.panel_entry.grab_focus()
        self._load_panel_thread()

    def _hide_panel(self):
        if self.panel_window is not None:
            try:
                self.panel_window.hide()
            except Exception:
                pass

    def _load_panel_thread(self):
        self.panel_thread_gen += 1
        gen = self.panel_thread_gen
        character = self._panel_character()
        path = "/manager/thejawn/thread?limit=20"
        if character:
            path += "&character=" + urllib.parse.quote(character)

        def work():
            try:
                raw = self.client.get_text(path, timeout=8)
                data = json.loads(raw) if raw else None
            except Exception:
                data = None
            turns = data.get("turns") if isinstance(data, dict) else None
            if isinstance(turns, list):
                GLib.idle_add(self._apply_panel_thread, gen, turns)
        threading.Thread(target=work, daemon=True).start()

    def _apply_panel_thread(self, gen, turns):
        if gen != self.panel_thread_gen or self.panel_window is None:
            return False
        if self.panel_loading:
            return False
        self.panel_turns = panel_turns(turns, limit=40)
        self._render_panel_turns()
        return False

    def _panel_add_line(self, role, text):
        if self.panel_list is None:
            return None
        label = Gtk.Label()
        label.set_line_wrap(True)
        label.set_max_width_chars(44)
        label.set_selectable(True)
        label.set_text(str(text or "").strip())
        if role == "user":
            label.set_name("jawn_panel_you")
            label.set_xalign(1)
            label.set_halign(Gtk.Align.END)
        else:
            label.set_name("jawn_panel_reply")
            label.set_xalign(0)
            label.set_halign(Gtk.Align.START)
        self.panel_list.pack_start(label, False, False, 0)
        label.show()
        return label

    def _panel_scroll_bottom(self):
        if self.panel_scroll is None:
            return False
        try:
            adj = self.panel_scroll.get_vadjustment()
            if adj is not None:
                adj.set_value(adj.get_upper())
        except Exception:
            pass
        return False

    def _render_panel_turns(self):
        if self.panel_list is None:
            return
        for child in list(self.panel_list.get_children()):
            self.panel_list.remove(child)
        if not self.panel_turns:
            self._panel_add_line("assistant", "Hi \u2014 ask me anything.")
        else:
            for turn in self.panel_turns:
                self._panel_add_line(turn.get("role"), turn.get("content"))
        GLib.idle_add(self._panel_scroll_bottom)

    def _panel_status_set(self, text):
        if self.panel_status is None:
            return
        text = str(text or "").strip()
        self.panel_status.set_text(text)
        if text:
            self.panel_status.show()
        else:
            self.panel_status.hide()

    def _panel_page_action(self, action):
        """Run one Guide action in the open WebUI page, via the page bridge."""
        form = {"action": json.dumps(action)}
        try:
            device = self._device_uuid() or ""
        except Exception:
            device = ""
        if device:
            form["device_uuid"] = device
        try:
            sent = self.client.post_form("/manager/help/page_action", form, timeout=10)
        except Exception as exc:
            self.log.warning("panel page_action failed: %s", exc)
            sent = None
        rid = str(sent.get("id") or "") if isinstance(sent, dict) else ""
        if not rid:
            return None
        deadline = time.time() + 8.0
        while time.time() < deadline:
            try:
                raw = self.client.get_text(
                    "/manager/help/page_result?id=" + urllib.parse.quote(rid),
                    timeout=5,
                )
                data = json.loads(raw) if raw else None
            except Exception:
                data = None
            if isinstance(data, dict) and data.get("done"):
                result = data.get("result") if isinstance(data.get("result"), dict) else {}
                return {
                    "observation": str(data.get("observation") or ""),
                    "friendly": str(data.get("friendly") or ""),
                    "result": result,
                }
            time.sleep(0.25)
        return None

    def _panel_verb_action(self, action, turn):
        form = {
            "action": json.dumps(action),
            "turn": str(turn or ""),
            "app": str(action.get("app") or ""),
        }
        try:
            r = self.client.post_form("/manager/help/verb", form, timeout=30)
        except Exception as exc:
            self.log.warning("panel action failed: %s", exc)
            r = None
        if not isinstance(r, dict):
            return {
                "observation": "The Guide could not run that action.",
                "friendly": "",
                "result": {"ok": False, "outcome": "failed"},
            }
        obs = str(r.get("observation") or r.get("speech") or r.get("error") or "").strip()
        ok = not (r.get("ok") == 0 or r.get("error")
                  or obs.lower().startswith("no such command")
                  or obs == "That action did not run.")
        outcome = str(r.get("outcome") or ("ran" if ok else "failed"))
        result = {
            "ok": ok,
            "outcome": outcome,
            "verified": bool(r.get("verified")),
            "staged": bool(r.get("staged") or outcome == "staged" or r.get("confirm")),
            "terminal": bool(r.get("terminal")),
            "ephemeral": bool(r.get("ephemeral")),
            "needs_fingerprint": bool(r.get("needs_fingerprint")),
        }
        if r.get("verified"):
            result["changed"] = True
        return {
            "observation": obs or ("done" if ok else "That action did not run."),
            "friendly": "",
            "result": result,
        }

    def _panel_run_action(self, action, turn):
        # A running WebUI page owns the DOM, window and page actions: delegate
        # there first, then fall back to the server-side verb route.
        bridged = self._panel_page_action(action)
        if bridged is not None:
            res = bridged.get("result") if isinstance(bridged.get("result"), dict) else {}
            if not res:
                res = {"ok": bool(bridged.get("observation") or bridged.get("friendly"))}
            bridged["result"] = res
            return bridged
        return self._panel_verb_action(action, turn)

    def _panel_send(self, _button):
        if self.panel_entry is None:
            return
        said = str(self.panel_entry.get_text() or "").strip()
        if not said:
            return
        self.panel_entry.set_text("")
        self.panel_loading = True
        self.panel_generation += 1
        gen = self.panel_generation
        self.panel_turns.append({"role": "user", "content": said})
        self._panel_add_line("user", said)
        pending = self._panel_add_line("assistant", "Thinking\u2026")
        self._panel_status_set("Thinking\u2026")
        GLib.idle_add(self._panel_scroll_bottom)
        previous = [dict(t) for t in self.panel_turns[:-1]]
        messages = panel_turns(previous, limit=12) + [
            {"role": "user", "content": said}
        ]
        character = self._panel_character()
        context = {"character": character} if character else {}

        def work():
            seen = {}
            last_ok = None
            obs = ""
            reply = ""
            for step in range(6):
                since = int(time.time() * 1000)
                try:
                    data = self.client.post_form(
                        "/manager/help/act",
                        {
                            "question": said,
                            "transcript": json.dumps(messages),
                            "conversation": "thejawn_bubble",
                            "context": json.dumps(context),
                            "topic": "",
                            "source": "companion",
                            "since": str(since),
                        },
                        timeout=35,
                    )
                except Exception as exc:
                    self.log.warning("panel ask failed: %s", exc)
                    data = None
                if not isinstance(data, dict):
                    reply = self._guide_followup(since, said)
                    if not reply:
                        reply = "I could not answer that just now."
                    break
                if data.get("error"):
                    reply = str(data.get("error"))
                    break
                action = data.get("action") if isinstance(data.get("action"), dict) else {}
                verb = str(action.get("action") or "")
                if not action or verb in ("say", "ask", "done"):
                    reply = str(action.get("text") or data.get("text")
                                or data.get("error") or "").strip()
                    if not reply:
                        reply = "I could not answer that just now."
                    break
                sig = panel_action_sig(action)
                if sig in seen:
                    won = last_ok
                    reply = str((won or {}).get("obs") or obs or "I already tried that.")
                    break
                seen[sig] = 1
                step_out = self._panel_run_action(action, data.get("turn") or "")
                obs = str(step_out.get("observation") or "").strip()
                friendly = str(step_out.get("friendly") or "").strip()
                result = step_out.get("result") if isinstance(step_out.get("result"), dict) else {"ok": False}
                messages.append({"role": "assistant", "content": json.dumps(action)})
                messages.append({"role": "tool", "content": obs})
                if friendly:
                    reply = friendly
                    break
                if (result.get("staged") or result.get("verified")
                        or (verb == "page" and action.get("expect")
                            and result.get("ok") and result.get("changed") is not False)):
                    reply = obs or friendly or "Done."
                    break
                if result.get("terminal") and result.get("ok"):
                    reply = obs or "Done."
                    break
                if data.get("final") and result.get("ok"):
                    reply = obs or "Done."
                    break
                if result.get("ok") and result.get("outcome") != "unverified" and obs:
                    last_ok = {"obs": obs}
                if step == 5:
                    reply = str((last_ok or {}).get("obs") or obs
                                or "I did not finish that in a few steps.")
                    break
            if not reply:
                reply = "I could not answer that just now."

            def write():
                if gen != self.panel_generation:
                    return False
                self.panel_loading = False
                if pending is not None:
                    pending.set_text(reply)
                elif self.panel_list is not None:
                    self._panel_add_line("assistant", reply)
                self.panel_turns.append({"role": "assistant", "content": reply})
                self.last_reply = reply
                self._panel_status_set("")
                GLib.idle_add(self._panel_scroll_bottom)
                if self.panel_entry is not None:
                    self.panel_entry.grab_focus()
                return False
            GLib.idle_add(write)
        threading.Thread(target=work, daemon=True).start()

    def _on_window_press(self, _widget, event):
        self._bubble_interacted()
        if event.button == 3:
            self._menu(event)
            return True
        self._menu_close()
        return False

    def _next_outfit(self):
        outfits = svg_outfits(self.svg_text, self.outfits) or OUTFITS
        if self.outfit in outfits:
            index = (outfits.index(self.outfit) + 1) % len(outfits)
        else:
            index = 0
        self.outfit = outfits[index]
        self._render_variants()
        self.show_bubble("Wearing the " + self.outfit.replace("_", " ") + ".")

    def _on_close(self, *_args):
        # The × is gone: the context menu's Quit row is the way off the glass.
        self._quit()

    def _quit(self):
        self.quitting = True
        self._stop_glide()
        if self.menu_window is not None:
            try:
                self.menu_window.destroy()
            except Exception:
                pass
            self.menu_window = None
            self.menu_box = None
            self.menu_scroll = None
        if self.menu_backdrop is not None:
            try:
                self.menu_backdrop.destroy()
            except Exception:
                pass
            self.menu_backdrop = None
        if self.panel_window is not None:
            try:
                self.panel_window.destroy()
            except Exception:
                pass
            self.panel_window = None
        self.window.destroy()

    # ---- state -----------------------------------------------------------

    def set_state(self, listening, capturing, busy, failed=False):
        was_listening = self.listening
        self.listening = bool(listening)
        self.capturing = bool(capturing) if self.listening else False
        self.failed = bool(failed)
        self.understood = bool(busy and self.listening and not self.capturing
                               and not self.speaking and not self.failed)
        self._apply_face()
        if not self.listening and not self.failed:
            self._stop_pulse()
            self.voice_started = 0.0
            self._queue_canvas()
            return
        if not was_listening or not self.voice_started:
            self.voice_started = time.monotonic()
        self._start_pulse()
        self._queue_canvas()

    def _bubble_fits(self, side, face_x, width):
        """Does the bubble have room on this side of the face right now?

        The row's margins count: a side that fits only without them would put
        the edge of the window on the glass but the bubble past it.
        """
        if not width:
            return True
        return placement.bubble_side(
            face_x, self.face_w, BUBBLE_W, width) == side

    def _bubble_side(self):
        """Open the bubble on the side of the face that has room, preferring
        the right, then the left.

        When he has been dragged to a spot where the side the bubble was on no
        longer fits, the other side wins; if neither side fits the wider edge
        wins. The face itself never moves: a side change re-anchors the window
        to the face.
        """
        width = 0
        try:
            width = self.window.get_screen().get_width()
        except Exception:
            width = 0
        pos = self._face_screen_pos()
        face_x = pos[0] if pos else 0
        right = self._bubble_fits("right", face_x, width)
        left = self._bubble_fits("left", face_x, width)
        was_visible = self.bubble.get_visible()
        was = getattr(self, "bubble_side", None)
        if right:
            side = "right"
        elif left:
            side = "left"
        elif width:
            side = placement.bubble_side(
                face_x, self.face_w, BUBBLE_W, width)
        else:
            side = "right"
        try:
            if side == "right":
                self.row.reorder_child(self.overlay, 0)
                self.row.reorder_child(self.bubble, 1)
            else:
                self.row.reorder_child(self.bubble, 0)
                self.row.reorder_child(self.overlay, 1)
        except Exception:
            pass
        self.bubble_side = side
        self._queue_canvas()
        if was_visible and was and was != side and pos and not self.drag:
            # Mid-drag the motion handler anchors the face itself; a second
            # correction here would move it twice, a bubble width off.
            self._schedule_bubble_anchor(pos)
        return side

    def _face_screen_pos(self):
        """Where the face's top-left sits on the screen right now."""
        try:
            wx, wy = self._window_origin()
            alloc = self.portrait.get_allocation()
        except Exception:
            return None
        return wx + alloc.x, wy + alloc.y

    def _on_row_allocate(self, *_args):
        self._queue_canvas()
        if self.bubble_anchor and not self.drag:
            GLib.idle_add(self._anchor_bubble)
        return False

    def _schedule_bubble_anchor(self, face):
        """Keep the face pinned through the bubble's reflow, then settle."""
        self.bubble_anchor_gen += 1
        gen = self.bubble_anchor_gen
        self.bubble_anchor = face
        if not face:
            return
        self._anchor_bubble()
        GLib.idle_add(self._anchor_bubble_gen, gen)
        GLib.timeout_add(30, self._anchor_bubble_gen, gen)
        GLib.timeout_add(150, self._anchor_bubble_gen, gen)
        if not self.bubble.get_visible():
            GLib.timeout_add(220, self._clear_bubble_anchor, gen)

    def _anchor_bubble_gen(self, gen):
        if gen != self.bubble_anchor_gen:
            return False
        return self._anchor_bubble()

    def _clear_bubble_anchor(self, gen):
        if gen == self.bubble_anchor_gen and not self.bubble.get_visible():
            self.bubble_anchor = None
        return False

    def _anchor_bubble(self):
        pos = self.bubble_anchor
        if not pos or self.drag or not self.window or self.stop_event.is_set():
            return False
        return self._anchor_face(pos[0], pos[1])

    def _anchor_face(self, face_x, face_y):
        """Move the window so the face stays where it was before a resize.

        The bubble lives beside the face in a horizontal row. Showing, hiding
        or flipping it changes the window size; the window is moved so the
        face stays put, and the whole window is clamped onto the screen so
        neither the face nor the bubble can be pushed past an edge.
        """
        if not self.window or self.stop_event.is_set():
            return False
        try:
            alloc = self.portrait.get_allocation()
            screen = self.window.get_screen()
            ww, wh = self.window.get_size()
            left, top = placement.anchor_window_origin(
                face_x, face_y, alloc.x, alloc.y, ww, wh,
                screen.get_width(), screen.get_height())
            current = self._window_origin()
            if abs(current[0] - left) < 1 and abs(current[1] - top) < 1:
                return False
            self._log_move("bubble-anchor", left, top)
            self._move_window(left, top)
        except Exception:
            pass
        return False

    def _set_bubble_typing_focus(self, want):
        """Let the Ask entry take the keyboard, or take that right away.

        The face is a desk ornament: built with accept-focus off and a
        NOTIFICATION hint so mapping him never pulls the caret out of another
        window. That same setup made the bubble's entry untypeable -- a
        notification window will not accept focus, so grab_focus() on the
        entry silently went nowhere. While (and only while) the person has
        asked to type -- a tap opens chat mode, or a press lands in a status
        bubble's entry -- the window becomes a focusable UTILITY window;
        hiding the bubble puts the no-focus ornament back. The hint only
        takes effect on a re-map, so a visible window is hidden and re-shown
        in the same tick, keeping its place on the glass.
        """
        want = bool(want)
        if getattr(self, "_bubble_typing", False) == want and self.window:
            return False
        self._bubble_typing = want
        if not self.window:
            return False
        if self.layer_shell and GtkLayerShell is not None:
            # Layer-shell keyboard mode replaces the X11 window hint: NONE is
            # the desk ornament; EXCLUSIVE lets the Ask entry take the keys
            # while someone is typing. Sway does not honour ON_DEMAND (that is
            # layer-shell v4), so _on_local_pointer_leave and _hide_bubble
            # hand the keyboard back when the interaction is over.
            try:
                GtkLayerShell.set_keyboard_mode(
                    self.window,
                    GtkLayerShell.KeyboardMode.EXCLUSIVE if want
                    else GtkLayerShell.KeyboardMode.NONE)
                if want:
                    self.window.present()
            except Exception:
                pass
            return False
        try:
            visible = self.window.get_visible()
            pos = self._window_origin() if visible else None
            if visible:
                self.window.hide()
            self.window.set_accept_focus(want)
            self.window.set_focus_on_map(want)
            self.window.set_can_focus(want)
            self.window.set_type_hint(
                Gdk.WindowTypeHint.UTILITY if want
                else Gdk.WindowTypeHint.NOTIFICATION)
            if visible:
                self.window.show()
                if pos:
                    self.window.move(int(pos[0]), int(pos[1]))
        except Exception:
            pass
        return False

    def _grab_bubble_input(self):
        """Put the caret in the Ask entry once the window can hold focus."""
        if self.stop_event.is_set() or not self.window:
            return False
        try:
            if not self.bubble_input.get_visible():
                return False
            self.window.present()
            self.bubble_input.grab_focus()
        except Exception:
            pass
        return False

    def _bubble_entry_pressed(self):
        """A press in the Ask entry is asking to type there: take focus."""
        self._set_bubble_typing_focus(True)
        GLib.idle_add(self._grab_bubble_input)
        self._bubble_interacted()
        return False

    def _bubble_interacted(self, *_args):
        """A pointer or press on the bubble resets its ten-second idle clock."""
        if self.bubble_timer and self.bubble.get_visible():
            GLib.source_remove(self.bubble_timer)
            self.bubble_timer = GLib.timeout_add_seconds(10, self._bubble_timeout)
        return False

    def _bubble_timeout(self):
        self.bubble_timer = 0
        self._hide_bubble()
        return False

    def _sync_bubble_parts(self):
        """Show the same controls the WebUI bubble shows in this mode."""
        self.bubble_top.show()
        self.bubble_open.show()
        self.bubble_mute.show()
        self.bubble_close.show()
        self.bubble_ask.show()
        # Verdicts (More/Less and thumbs) ride only a live unsolicited line
        # in text mode, like the WebUI; chat and voice modes hide them.
        verdicts = bool(getattr(self, "bubble_verdict_id", "")
                        and not self.bubble_voice
                        and self.bubble_text.get_visible())
        for verdict in (self.bubble_more, self.bubble_less,
                        self.bubble_up, self.bubble_down):
            if verdicts:
                verdict.show()
            else:
                verdict.hide()
        if self.bubble_voice:
            self.bubble_input_row.hide()
            self.bubble_actions.hide()
        else:
            self.bubble_input_row.show()
            self.bubble_actions.show()
        capture = self.capture if isinstance(self.capture, dict) else None
        show_capture = bool(capture and not self.bubble_voice
                            and self.bubble_text.get_visible())
        if show_capture:
            self.bubble_capture.show()
        else:
            self.bubble_capture.hide()
            self.capture_shot.hide()
        context = (self.bubble_context_data
                   if isinstance(self.bubble_context_data, dict) else None)
        if context and not self.bubble_voice and not show_capture:
            self.bubble_context.show()
        else:
            self.bubble_context.hide()

    def _sync_chat_labels(self):
        self.bubble_you_prev.set_visible(bool(self.bubble_you_prev.get_text().strip()))
        self.bubble_reply_prev.set_visible(bool(self.bubble_reply_prev.get_text().strip()))
        self.bubble_you.set_visible(bool(self.bubble_you.get_text().strip()))
        self.bubble_reply.set_visible(bool(self.bubble_reply.get_text().strip()))

    def show_bubble(self, text, seconds=10, voice=False, sticky=False):
        text = str(text or "").strip()
        if not text:
            self._hide_bubble()
            return
        # A status/reply line replacing the unsolicited one ends its verdicts.
        if text != getattr(self, "bubble_line_text", ""):
            self.bubble_verdict_id = ""
            self.bubble_shown_id = ""
        face = self._face_screen_pos()
        self._bubble_side()
        self.bubble_voice = bool(voice)
        self.bubble_text.set_text(text)
        self.bubble_text.show()
        self.bubble_chat.hide()
        self._sync_bubble_parts()
        self.bubble.show()
        self._queue_canvas()
        if face:
            self._schedule_bubble_anchor(face)
        if self.bubble_timer:
            GLib.source_remove(self.bubble_timer)
            self.bubble_timer = 0
        # Sticky (tap-opened): no idle clock. Otherwise the unsolicited
        # line times out after `seconds` like the WebUI.
        if not sticky:
            self.bubble_timer = GLib.timeout_add_seconds(
                max(1, int(seconds or 10)), self._bubble_timeout)

    def show_chat_bubble(self):
        """Open the bubble in chat mode: last pair, the entry, actions, close.

        This is the webui's .thejawn_bubble_chat in brief, and it is what a
        single tap on the face now opens instead of a status line. The idle
        clock is not armed while it is up, so the person can type without it
        vanishing under them.
        """
        # Opened by tapping him: sticky. Any idle clock an unsolicited line
        # armed is cancelled, so the bubble stays until closed by hand.
        if self.bubble_timer:
            GLib.source_remove(self.bubble_timer)
            self.bubble_timer = 0
        self.bubble_shown_id = ""
        self.bubble_verdict_id = ""
        face = self._face_screen_pos()
        self._bubble_side()
        self.bubble_voice = False
        self.bubble_text.set_text("")
        self.bubble_text.hide()
        self._sync_chat_labels()
        self.bubble_chat.show()
        self._sync_bubble_parts()
        self.bubble.show()
        self._queue_canvas()
        if face:
            self._schedule_bubble_anchor(face)
        # A tap on the face is an explicit ask to type: become focusable
        # first (the ornament window otherwise refuses the caret), then grab.
        self._set_bubble_typing_focus(True)
        GLib.idle_add(self._grab_bubble_input)

    def set_chat_turns(self, you="", reply="", new_turn=False):
        """The last two exchanges: each person's line and his answer, as webui.

        A new ask (new_turn) shifts the showing pair up into the previous
        slot first; an answer landing does not."""
        if new_turn and self.bubble_you.get_text().strip():
            self.bubble_you_prev.set_text(self.bubble_you.get_text())
            self.bubble_reply_prev.set_text(self.bubble_reply.get_text())
        self.bubble_you.set_text(str(you or "").strip())
        self.bubble_reply.set_text(str(reply or "").strip())
        self._sync_chat_labels()
        self._queue_canvas()

    def _bubble_ask(self, _button):
        """Ask takes the entry text and posts it to the guide, like the webui."""
        said = ""
        try:
            said = str(self.bubble_input.get_text() or "").strip()
        except Exception:
            said = ""
        if not said:
            self._bubble_ask_voice()
            return
        self.bubble_input.set_text("")
        # Engaged in chat now: the unsolicited idle clock must not fire.
        if self.bubble_timer:
            GLib.source_remove(self.bubble_timer)
            self.bubble_timer = 0
        self.bubble_voice = False
        self.bubble_text.hide()
        self.bubble_exchange_at = time.time() * 1000
        self.set_chat_turns(you=said, reply="Thinking\u2026", new_turn=True)
        self.bubble_chat.show()
        self._sync_bubble_parts()
        self.bubble.show()
        self._queue_canvas()
        # Keep the caret here for the next line; Ask was a button press, so
        # focus may be sitting on the button rather than the entry.
        self._set_bubble_typing_focus(True)
        GLib.idle_add(self._grab_bubble_input)
        self._ask_guide(said)

    def _bubble_ask_voice(self):
        """Ask with the entry empty: a one-shot listen, like the panel's.

        Arms the wake listener for a single question (say the wake word,
        then ask); the reply lands in the chat bubble and the listener
        goes back down. While already listening, Ask stops it. The
        double tap remains the conversational form that stays armed."""
        if self.listening:
            self.bubble_oneshot = False
            if self.bubble_oneshot_timer:
                GLib.source_remove(self.bubble_oneshot_timer)
                self.bubble_oneshot_timer = 0
            self._toggle_listening()
            return
        self.bubble_oneshot = True
        self._toggle_listening()
        if self.bubble_oneshot_timer:
            GLib.source_remove(self.bubble_oneshot_timer)
        self.bubble_oneshot_timer = GLib.timeout_add_seconds(
            45, self._bubble_oneshot_timeout)

    def _bubble_oneshot_timeout(self):
        self.bubble_oneshot_timer = 0
        if not self.bubble_oneshot:
            return False
        self.bubble_oneshot = False
        if self.listening:
            self._toggle_listening()
        self.show_bubble("I did not hear a question.")
        return False

    def _bubble_guide_watchdog(self, generation):
        self.bubble_watchdog = 0
        if generation != self.bubble_generation:
            return False
        # The reply never landed (the write path cancels this timer):
        # end the turn in words instead of leaving Thinking… standing.
        self.set_chat_turns(
            you=self.bubble_you.get_text(),
            reply="The Guide is taking too long. Ask again, or tap \u2922 "
                  "to open the conversation.")
        self.bubble_chat.show()
        self.bubble_voice = False
        self._sync_bubble_parts()
        if self.bubble.get_visible():
            self._queue_canvas()
        return False

    @staticmethod
    def _guide_action_text(data):
        """The words a /manager/help/act answer carries, or ''."""
        if not isinstance(data, dict):
            return ""
        action = data.get("action") if isinstance(data.get("action"), dict) else {}
        text = str(action.get("text") or data.get("text") or data.get("reply") or "")
        if not text and data.get("error"):
            text = str(data.get("error"))
        verb = str(action.get("action") or "")
        if not text and verb and verb not in ("say", "ask", "done"):
            text = "I can do that in the Guide chat \u2014 tap \u2922 to open it."
        return text

    def _guide_followup(self, since, said, tries=4):
        """Ask the turn ledger for a turn the request outlived."""
        character = self._panel_character()
        context = {"character": character} if character else {}
        for attempt in range(tries):
            if attempt:
                time.sleep(2.5)
            try:
                data = self.client.post_form(
                    "/manager/help/act",
                    {"followup": 1, "since": str(since), "question": said,
                     "conversation": "thejawn_bubble",
                     "context": json.dumps(context)},
                    timeout=10)
            except Exception:
                continue
            if isinstance(data, dict):
                action = data.get("action") if isinstance(data.get("action"), dict) else {}
                text = str(action.get("text") or "")
                if text:
                    return text
        return ""

    def _ask_guide(self, said):
        # A new question supersedes the thinking one: the generation makes
        # the old reply drop instead of painting over this question (and
        # the old watchdog go quiet with it).
        self.bubble_generation += 1
        generation = self.bubble_generation
        if self.bubble_watchdog:
            GLib.source_remove(self.bubble_watchdog)
        self.bubble_watchdog = GLib.timeout_add_seconds(
            45, self._bubble_guide_watchdog, generation)
        messages = []
        prev_you = getattr(self, "bubble_last_you", "") or ""
        prev_reply = getattr(self, "bubble_last_reply", "") or ""
        if prev_you and prev_reply and "Thinking" not in prev_reply:
            messages.append({"role": "user", "content": prev_you})
            messages.append({"role": "assistant", "content": prev_reply})
        messages.append({"role": "user", "content": said})
        since = int(time.time() * 1000)
        character = self._panel_character()
        context = {"character": character} if character else {}

        def work():
            try:
                data = self.client.post_form(
                    "/manager/help/act",
                    {"question": said,
                     "transcript": json.dumps(messages),
                     "conversation": "thejawn_bubble",
                     "context": json.dumps(context),
                     "since": str(since)},
                    timeout=20)
            except Exception as exc:
                self.last_error = str(exc)
                data = None
            text = self._guide_action_text(data)
            if not text:
                # The turn outlived the request (a manager restart, a slow
                # model): ask the ledger what the house finished instead of
                # reporting a turn that may have run as lost.
                text = self._guide_followup(since, said)
            if not text:
                text = "I could not answer that just now."

            def write():
                if generation != self.bubble_generation:
                    return False
                if self.bubble_watchdog:
                    GLib.source_remove(self.bubble_watchdog)
                    self.bubble_watchdog = 0
                self.bubble_last_you = said
                self.bubble_last_reply = text
                self.last_reply = text
                self.set_chat_turns(you=said, reply=text)
                self.bubble_chat.show()
                if self.bubble.get_visible():
                    face = self._face_screen_pos()
                    if face:
                        self._schedule_bubble_anchor(face)
                    self._queue_canvas()
                return False
            GLib.idle_add(write)
        threading.Thread(target=work, daemon=True).start()

    def _bubble_open(self, *_args):
        """The open icon hands off to the Guide chat, like the WebUI's ⤢."""
        self._hide_bubble()
        self._open_chat()

    def _bubble_mute(self, *_args):
        """Mute the reply speaking now: the manager route stops server and
        page speech, and the local token stops the desktop listener's Piper
        playback even if that request cannot be answered."""
        signal_speech_mute()
        def work():
            try:
                self.client.post_form("/manager/say/mute", {}, timeout=5)
            except Exception as exc:
                self.log.warning("mute request failed: %s", exc)
        threading.Thread(target=work, daemon=True).start()
        self._set_speaking(False)

    def _bubble_close(self, *_args):
        """The cross puts the bubble away and settles a server line. It never
        stops the listener: the ring stays on and the microphone keeps
        listening while the bubble is closed."""
        bid = str(getattr(self, "bubble_shown_id", "") or "")
        self._hide_bubble()
        if bid:
            self._bubble_seen(bid)

    def _bubble_seen(self, bid):
        """Settle the closed line house-wide, so another surface does not re-show it."""
        def work():
            try:
                self.client.post_form(
                    "/manager/thejawn/bubble/ack", {"op": "seen", "id": bid})
            except Exception as exc:
                self.log.warning("bubble seen failed: %s", exc)
        threading.Thread(target=work, daemon=True).start()

    def _hide_bubble(self):
        if self.bubble_timer:
            try:
                GLib.source_remove(self.bubble_timer)
            except Exception:
                pass
            self.bubble_timer = 0
        # Closing the bubble ends a one-shot voice ask's claim on it; the
        # listener itself keeps running, since the cross is only a dismiss.
        self.bubble_oneshot = False
        if getattr(self, "bubble_oneshot_timer", 0):
            GLib.source_remove(self.bubble_oneshot_timer)
            self.bubble_oneshot_timer = 0
        self.capture = None
        self._capture_shot_close()
        self._clear_context()
        # The line closed by hand (or timed out) is not resurrected by the poll;
        # a notice has no verdict id, so the shown id is what remembers it.
        shown = getattr(self, "bubble_shown_id", "")
        if shown:
            self.bubble_dismissed_id = shown
        self.bubble_shown_id = ""
        # Back to a no-focus ornament: the caret belongs to other windows now.
        self._set_bubble_typing_focus(False)
        if not self.bubble.get_visible():
            return False
        face = self._face_screen_pos()
        self.bubble.hide()
        self._queue_canvas()
        if face:
            self._schedule_bubble_anchor(face)
        return False

    def _bubble_verdict(self, op):
        """Post a verdict (accept/dismiss) for the line on show, like the WebUI."""
        bid = str(getattr(self, "bubble_verdict_id", "") or "")
        if not bid:
            return

        def work():
            try:
                data = self.client.post_form(
                    "/manager/thejawn/bubble/ack", {"op": op, "id": bid})
            except Exception as exc:
                self.log.warning("bubble verdict failed: %s", exc)
                data = None

            def write():
                if isinstance(data, dict) and data.get("ok"):
                    if self.bubble_verdict_id == bid:
                        self.bubble_verdict_id = ""
                        self.bubble_line_text = ""
                    self._hide_bubble()
                return False
            GLib.idle_add(write)
        threading.Thread(target=work, daemon=True).start()

    def _apply_server_bubble(self, bubble):
        """A polled unsolicited line: first fetch is the at-load baseline
        (tracked, not popped up), later arrivals show with verdicts."""
        if not getattr(self, "bubble_baseline_seen", False):
            self.bubble_baseline_seen = True
            if isinstance(bubble, dict):
                self.bubble_baseline_id = str(bubble.get("id") or "")
                self.bubble_line_id = self.bubble_baseline_id
                self.bubble_line_text = str(bubble.get("text") or "").strip()
                self.bubble_line_kind = str(bubble.get("kind") or "")
                try:
                    self.bubble_line_ts = float(bubble.get("ts") or 0)
                except (TypeError, ValueError):
                    self.bubble_line_ts = 0
            return False
        if not isinstance(bubble, dict):
            self.bubble_verdict_id = ""
            return False
        bid = str(bubble.get("id") or "")
        text = str(bubble.get("text") or "").strip()
        kind = str(bubble.get("kind") or "agenda")
        if not bid or not text or bid == getattr(self, "bubble_dismissed_id", ""):
            return False
        # The at-load baseline stays down until tapped, however often polled.
        if bid == getattr(self, "bubble_baseline_id", ""):
            return False
        if self.bubble_verdict_id == bid and self.bubble.get_visible():
            return False
        self.bubble_line_id = bid
        self.bubble_line_text = text
        self.bubble_line_kind = kind
        try:
            self.bubble_line_ts = float(bubble.get("ts") or 0)
        except (TypeError, ValueError):
            self.bubble_line_ts = 0
        self.bubble_verdict_id = bid if kind in ("rest", "agenda") else ""
        self.bubble_shown_id = bid
        self._clear_context()
        self.show_bubble(text, seconds=10, voice=False)
        return False

    def _apply(self, data):
        if not isinstance(data, dict):
            return False
        surface = str(data.get("surface") or "")
        if surface in ("webui", "desktop", "adaptive"):
            previous_surface = self.surface
            became_adaptive = surface == "adaptive" and self.surface != "adaptive"
            self.surface = surface
            if previous_surface != surface:
                self._log_event("surface", extra={
                    "from": previous_surface, "to": surface})
            if surface == "webui":
                # The page owns the face: a widget that missed the menu route
                # (started by hand or a unit) must not stay on the glass beside
                # the WebUI companion.
                self.log.info(
                    "the WebUI surface took the face; closing the floating Jawn")
                self._quit()
                return False
            if became_adaptive:
                # The page needs a spot even if he has not moved this run.
                GLib.idle_add(self._publish_spot)
        # The server owns the shared companion spec (greetings, wardrobe,
        # size boxes); keep the last reading so a greeting or a resize never
        # waits on a fetch. The module constants stay the pre-fetch fallback.
        if isinstance(data.get("greetings"), dict):
            self.greetings = data["greetings"]
        if isinstance(data.get("outfits"), list) and data["outfits"]:
            self.outfits = [str(n) for n in data["outfits"] if str(n)]
        if isinstance(data.get("sizes"), dict):
            self.sizes = data["sizes"]
        listening = bool(data.get("listening"))
        capturing = bool(data.get("capturing"))
        busy = bool(data.get("busy"))
        failed = bool(data.get("failed"))
        if bool(data.get("speaking")) != self.speaking:
            self._set_speaking(bool(data.get("speaking")))
        self.mode_label = str(data.get("mode_label") or self.mode_label or "Hey Jawn")
        self.set_state(listening, capturing, busy, failed)
        # Listening and capturing are carried by the ring; no status bubble
        # pops up on their own. A heard line or reply still lands in the
        # bubble below.
        self.was_listening = listening
        self.was_capturing = capturing
        self.was_busy = busy
        heard = str(data.get("last_heard") or "")
        reply = str(data.get("last_reply") or "")
        error = str(data.get("error") or "")
        text = ""
        if reply and reply != self.last_reply:
            text = reply
        elif heard and heard != self.last_heard:
            text = "Heard: " + heard
        elif error and error != self.last_error:
            text = error
        if (text and reply and reply != self.last_reply
                and getattr(self, "bubble_oneshot", False)
                and not capturing and self.state_loaded):
            # The one-shot voice ask landed: paint the pair in the chat
            # bubble and put the listener back down.
            self.bubble_oneshot = False
            if self.bubble_oneshot_timer:
                GLib.source_remove(self.bubble_oneshot_timer)
                self.bubble_oneshot_timer = 0
            self.bubble_voice = False
            self.bubble_text.hide()
            self.set_chat_turns(you=heard, reply=reply, new_turn=True)
            self.bubble_chat.show()
            self._sync_bubble_parts()
            self.bubble.show()
            self._queue_canvas()
            if listening:
                self._toggle_listening()
            text = ""
        if text and not capturing and self.state_loaded:
            self._clear_context()
            self.show_bubble(text, voice=bool(listening))
        self.last_heard = heard
        self.last_reply = reply
        self.last_error = error
        self.state_loaded = True
        return False

    def _poll_loop(self):
        ticks = 0
        failures = 0
        while not self.stop_event.is_set():
            data = None
            try:
                raw = self.client.get_text("/manager/sound/wake", timeout=5,
                                           limit=200000)
                data = json.loads(raw) if raw else None
            except Exception:
                data = None
            if data is None:
                # A locked house or a manager restart is not a reason to mint a
                # fresh ticket every second. Back off, and retry the session
                # only a few times, so the widget sleeps through a lock.
                failures += 1
                if failures in (1, 3, 10):
                    self.client.reset_session()
                time.sleep(min(30, 2 ** min(failures, 5)))
                continue
            failures = 0
            GLib.idle_add(self._apply, data)
            ticks += 1
            if self.status == "idle":
                every, pause = 10, 5.0
            elif self.status == "calm":
                every, pause = 6, 3.0
            else:
                every, pause = 3, 2.0
            # Keep the layout heartbeat inside the freshness window even in
            # Idle: 6 ticks is 6s/18s/30s for Active/Calm/Idle, all under the
            # page's 30s heartbeat and placement.LAYOUT_FRESH_SECONDS.
            layout_every = min(every, 6)
            if ticks % layout_every == 0:
                try:
                    raw = self.client.get_text("/manager/sound/wake/layout",
                                               timeout=5, limit=500000)
                    layout = json.loads(raw) if raw else {}
                except Exception:
                    layout = None
                if isinstance(layout, dict):
                    # The page's own report clock, when the manager provides it:
                    # a persisted layout whose page closed must let its freshness
                    # expire, not be refreshed by every poll that reads the file.
                    try:
                        beat_at = float(layout.pop("_beat_at", 0) or 0)
                    except (TypeError, ValueError):
                        beat_at = 0.0
                    with self.layout_lock:
                        changed = (layout_content(self.layout)
                                   != layout_content(layout))
                        self.layout = layout
                        self.layout_at = (min(beat_at, time.time())
                                           if beat_at > 0 else time.time())
                    if changed:
                        self._log_layout("poll", layout)
                        GLib.idle_add(
                            self._apply_status,
                            str(layout.get("status") or "active"))
                        # The house size rides the same slow beat as the status:
                        # a Guide-pill or page-menu change redraws him here too.
                        reading = self._companion_reading()
                        if reading is not None and reading.get("size"):
                            GLib.idle_add(self._apply_size, str(reading.get("size")))
                        elif layout.get("size"):
                            GLib.idle_add(self._apply_size, str(layout.get("size")))
                        # The page resolves app -> character and pushes it here;
                        # a second lookup of /manager/wellness disagreed mid-swap
                        # and the two writers swapped the face back and forth.
                        self._apply_layout_character(layout)
                # The unsolicited bubble row, for verdict acks (see
                # _apply_server_bubble); every other layout beat, only after a
                # successful fetch can clear the showing line.
                if ticks % (every * 2) == 0:
                    try:
                        raw = self.client.get_text("/manager/thejawn/bubble",
                                                   timeout=5, limit=200000)
                        fetched = json.loads(raw) if raw else None
                        server_bubble = fetched.get("bubble") if isinstance(fetched, dict) else None
                    except Exception:
                        server_bubble = None
                        fetched = None
                    if fetched is not None:
                        GLib.idle_add(self._apply_server_bubble, server_bubble)
            self.poll_event.wait(pause)
            self.poll_event.clear()

    def _layout_file_path(self):
        return os.path.join(core_paths.state_dir(), "voice-widget-layout.json")

    def _read_layout_file(self):
        try:
            with open(self._layout_file_path(), "r", encoding="utf-8") as fh:
                layout = json.load(fh)
        except (OSError, ValueError):
            return None
        return layout if isinstance(layout, dict) else None

    def _watch_layout_file(self):
        """React the moment the page writes a moved window or fullscreen change.

        The manager writes `voice-widget-layout.json` on the same machine; a
        directory monitor wakes this process without a polling loop. The HTTP
        poll stays as a slow fallback for a manager on another machine.
        """
        try:
            directory = Gio.File.new_for_path(core_paths.state_dir())
            self.layout_monitor = directory.monitor_directory(
                Gio.FileMonitorFlags.NONE, None)
            self.layout_monitor.connect("changed", self._on_layout_file_changed)
            self.log.info("watching the layout and voice state files for changes")
        except Exception as exc:
            self.layout_monitor = None
            self.log.warning("could not watch the layout file: %s", exc)

    def _on_layout_file_changed(self, _monitor, file, _other_file, _event):
        try:
            name = file.get_basename() if file is not None else ""
        except Exception:
            return
        if name == "voice-state.json":
            # The listener wrote its state (wake, hearing, failure): refresh
            # the ring on the next beat instead of waiting out the poll sleep.
            self.poll_event.set()
            return
        if name == "voice-widget-layout.beat":
            # The page's layout heartbeat: the report is alive, even when its
            # content did not change, so keep the layout fresh without waking
            # the avoidance pass.
            beat = placement.layout_beat_read(core_paths.state_dir())
            if beat > 0:
                with self.layout_lock:
                    self.layout_at = min(beat, time.time())
            return
        if name != "voice-widget-layout.json":
            return
        layout = self._read_layout_file()
        if not isinstance(layout, dict):
            return
        with self.layout_lock:
            if layout_content(self.layout) == layout_content(layout):
                return
            self.layout = layout
            self.layout_at = time.time()
        self._log_layout("file", layout)
        GLib.idle_add(self._apply_status,
                      str(layout.get("status") or "active"))
        self._apply_layout_character(layout)
        # The house size rides the layout the page reports: he carries the
        # same setting the page drew at, and this file watch is the path
        # that actually fires (the poll's changed gate rarely does once
        # the file has updated the layout). Without this the startup face
        # stayed at the FACE_W x FACE_H pre-fetch box until the menu opened.
        if layout.get("size"):
            GLib.idle_add(self._apply_size, str(layout.get("size")))
        GLib.idle_add(self._apply_layout_change)

    def _apply_layout_change(self):
        self._avoid_tick(force=True)
        return False

    def _log_move(self, reason, left, top, obstacles=None, extra=None):
        """Log a relocation with its cause, endpoints and driving obstacles."""
        before = None
        try:
            if self.window is not None:
                before = self._window_origin()
        except Exception:
            before = None
        self.log.info(placement.movement_line(
            reason, before, (left, top), obstacles=obstacles,
            surface=self.surface, extra=extra))

    def _log_event(self, reason, obstacles=None, extra=None):
        """Log a decision or visibility change that is not itself a move."""
        self.log.info(placement.movement_line(
            reason, obstacles=obstacles, surface=self.surface, extra=extra))

    def _log_layout(self, source, layout):
        """Log the compact facts of a layout report that woke the avoidance pass."""
        layout = layout if isinstance(layout, dict) else {}
        def count(field):
            value = layout.get(field)
            return len(value) if isinstance(value, (list, tuple)) else 0
        self.log.info(
            "thejawn layout %s: front=%s focused=%s visible=%s "
            "fullscreen=%s windows=%d controls=%d soft=%d spots=%s",
            source, str(layout.get("front") or "-"),
            layout.get("focused"), layout.get("visible"),
            bool(layout.get("fullscreen")), count("windows"),
            count("controls"), count("soft"),
            "yes" if layout.get("spots") else "no")

    def _note_blocked(self, blocked, obstacles=None):
        """Log a blocked/clear transition, not every unchanged avoidance tick."""
        blocked = bool(blocked)
        if blocked == getattr(self, "avoid_blocked", False):
            return
        self.avoid_blocked = blocked
        self._log_event("blocked" if blocked else "clear", obstacles=obstacles)

    def _note_soft(self, soft, obstacles=None):
        """Log a soft-covered transition (text/pictures under the face)."""
        soft = bool(soft)
        if soft == getattr(self, "avoid_soft", False):
            return
        self.avoid_soft = soft
        self._log_event("soft" if soft else "clear-soft", obstacles=obstacles)

    def _relocate_transition_on(self):
        """Whether the house asks automatic moves to play a transition."""
        layout = self.layout if isinstance(self.layout, dict) else {}
        value = layout.get("relocate_transition")
        if isinstance(value, str):
            return value.strip().lower() in ("1", "true", "on", "yes")
        return bool(value)

    def _relocate_transition_effect(self):
        """The chosen effect, resolved the way persona_face.js resolves it.

        GTK paints a static SVG rather than the JS theatre, so each named
        effect gets its own fade length; Shuffle rotates the effects by move.
        """
        layout = self.layout if isinstance(self.layout, dict) else {}
        choice = str(layout.get("character_transition") or "shuffle").strip().lower()
        if choice in ("none", "off"):
            return "none"
        effects = RELOCATE_TRANSITION_EFFECTS
        if choice in ("", "shuffle"):
            self.relocate_transition_count = getattr(
                self, "relocate_transition_count", 0) + 1
            return effects[self.relocate_transition_count % len(effects)]
        return choice if choice in effects else effects[0]

    def _set_face_opacity(self, value):
        try:
            if self.face is not None and hasattr(self.face, "set_opacity"):
                self.face.set_opacity(max(0.0, min(1.0, float(value))))
        except Exception:
            pass

    def _stop_relocate_transition(self):
        if self.transition_timer:
            try:
                GLib.source_remove(self.transition_timer)
            except Exception:
                pass
            self.transition_timer = 0
        self.transition_to = None
        self.transition_jumped = False
        self._set_face_opacity(1.0)

    def _relocate_with_transition(self, left, top, effect):
        """Fade out at the old spot, jump at mid-swap, fade in at the new."""
        if not self.window or self.stop_event.is_set():
            return
        self._stop_glide()
        self._stop_relocate_transition()
        duration = RELOCATE_TRANSITION_MS.get(effect, 0.38)
        self.transition_to = (int(left), int(top))
        self.transition_jumped = False
        self.transition_started = time.time()
        self.transition_duration = max(0.12, duration)
        self.transition_timer = GLib.timeout_add(
            16, self._relocate_transition_step)

    def _relocate_transition_step(self):
        if (not self.window or self.stop_event.is_set() or self.drag
                or self.transition_to is None):
            self.transition_timer = 0
            self.transition_to = None
            self.transition_jumped = False
            self._set_face_opacity(1.0)
            return False
        now = time.time()
        total = max(0.12, self.transition_duration)
        elapsed = now - self.transition_started
        t = min(1.0, max(0.0, elapsed / total))
        if t < 0.5:
            k = min(1.0, elapsed / (total * 0.45))
            self._set_face_opacity(1.0 - k * k)
            return True
        if not self.transition_jumped:
            self.transition_jumped = True
            left, top = self.transition_to
            try:
                self._move_window(left, top)
            except Exception:
                pass
        k = min(1.0, max(0.0, (t - 0.5) / 0.5))
        self._set_face_opacity(k * (2.0 - k))
        if t >= 1.0:
            self.transition_timer = 0
            self.transition_to = None
            self.transition_jumped = False
            self._set_face_opacity(1.0)
            return False
        return True

    def _stop_glide(self):
        if self.glide_timer:
            GLib.source_remove(self.glide_timer)
            self.glide_timer = 0
        self.glide_from = None
        self.glide_to = None
        self._stop_relocate_transition()

    def _glide_to(self, left, top):
        """Walk the face to a new spot, or play the chosen transition there."""
        if not self.window or self.stop_event.is_set():
            return
        # An automatic step is a new place for the face; a pending bubble
        # reflow anchor must not pull it back to where it used to stand.
        self.bubble_anchor = None
        self.bubble_anchor_gen += 1
        try:
            current = self._window_origin()
        except Exception:
            return
        if abs(current[0] - left) < 1 and abs(current[1] - top) < 1:
            return
        if self._relocate_transition_on():
            effect = self._relocate_transition_effect()
            if effect == "none":
                self._stop_glide()
                try:
                    self._move_window(int(left), int(top))
                except Exception:
                    pass
                return
            self._relocate_with_transition(left, top, effect)
            return
        self._stop_relocate_transition()
        self._stop_glide()
        self.glide_from = current
        self.glide_to = (int(left), int(top))
        self.glide_started = time.time()
        self.glide_timer = GLib.timeout_add(16, self._glide_step)

    def _glide_step(self):
        if (not self.window or self.stop_event.is_set() or self.drag
                or not self.glide_from or not self.glide_to):
            self.glide_timer = 0
            return False
        duration = 0.22
        t = min(1.0, max(0.0, (time.time() - self.glide_started) / duration))
        ease = 1.0 - (1.0 - t) ** 3
        left = int(round(
            self.glide_from[0] + (self.glide_to[0] - self.glide_from[0]) * ease))
        top = int(round(
            self.glide_from[1] + (self.glide_to[1] - self.glide_from[1]) * ease))
        try:
            self._move_window(left, top)
        except Exception:
            pass
        if t >= 1.0:
            self.glide_timer = 0
            self.glide_from = None
            self.glide_to = None
            return False
        return True

    def _start_obstacle_watcher(self):
        """Read OS windows and desktop controls/text on a background thread."""
        if DesktopObstacleWatcher is None or self.obstacle_watcher is not None:
            return
        try:
            elements = None
            if DesktopElementReader is not None:
                jawn_dir = str(getattr(self.client, "jawn_dir", "") or "")
                script = (os.path.join(jawn_dir, "scripts", "accessibility_linux.pl")
                          if jawn_dir else "")
                reader = DesktopElementReader(self.log, script=script)
                if reader.available:
                    elements = reader
            own_xid = 0
            try:
                if self.window and self.window.get_window():
                    own_xid = int(self.window.get_window().get_xid())
            except Exception:
                own_xid = 0
            watcher = DesktopObstacleWatcher(
                logger=self.log, own_pid=os.getpid(), own_xid=own_xid,
                exclude_pids=(self.desktop_pid,),
                elements=elements,
                on_change=lambda: GLib.idle_add(self._apply_layout_change))
            watcher.start()
            self.obstacle_watcher = watcher
        except Exception as exc:
            self.log.warning("could not watch desktop windows: %s", exc)

    def _layout_geometry(self):
        """Screen boxes to step off: page windows/controls/text plus OS ones.

        The page report is optional now. A window moved on the desktop (or no
        manager page open at all) still leaves the overlay with the real OS
        obstacles from the background watcher, in screen pixels.
        """
        with self.layout_lock:
            layout = dict(self.layout)
            at = self.layout_at
        fresh = placement.layout_obstacles_fresh(layout, at, time.time())
        sx, sy = 0.0, 0.0
        obstacles = []
        if fresh:
            screen = layout.get("screen") or {}
            try:
                sx, sy = placement.viewport_origin(screen)
            except (TypeError, ValueError):
                fresh = False
        if fresh:
            front = str(layout.get("front") or "")
            for window in layout.get("windows") or []:
                try:
                    left = float(window.get("left")) + sx
                    top = float(window.get("top")) + sy
                    right = float(window.get("right")) + sx
                    bottom = float(window.get("bottom")) + sy
                except (TypeError, ValueError, AttributeError):
                    continue
                if right <= left or bottom <= top:
                    continue
                app = str(window.get("app") or "")
                obstacles.append({
                    "left": left, "top": top, "right": right, "bottom": bottom,
                    "weight": 2,
                    "active": bool(app) and app == front,
                    "app": app or "window",
                    "kind": "window",
                })
            for field, weight, kind in (
                    ("controls", 4, "control"), ("soft", 1, "text")):
                for item in layout.get(field) or []:
                    try:
                        left = float(item.get("left")) + sx
                        top = float(item.get("top")) + sy
                        right = float(item.get("right")) + sx
                        bottom = float(item.get("bottom")) + sy
                    except (TypeError, ValueError, AttributeError):
                        continue
                    if right - left < 4 or bottom - top < 4:
                        continue
                    obstacles.append({
                        "left": left, "top": top,
                        "right": right, "bottom": bottom,
                        "weight": weight, "active": False,
                        "app": "page " + kind, "kind": kind,
                    })
        if self.obstacle_watcher is not None:
            try:
                os_obstacles, _at = self.obstacle_watcher.snapshot()
                sw = sh = 0
                try:
                    screen = self.window.get_screen()
                    sw, sh = screen.get_width(), screen.get_height()
                except Exception:
                    sw = sh = 0
                for obstacle in os_obstacles:
                    # A maximized/fullscreen app covers the desk itself; its
                    # accessible controls/text and the page layout still keep
                    # him off what matters, without making the whole desk one
                    # obstacle and evicting a manual drop.
                    if (sw > 0 and sh > 0 and obstacle.get("kind") == "window"
                            and float(obstacle.get("right", 0)) - float(obstacle.get("left", 0)) >= sw * 0.92
                            and float(obstacle.get("bottom", 0)) - float(obstacle.get("top", 0)) >= sh * 0.92):
                        continue
                    obstacles.append(obstacle)
            except Exception:
                pass
        return sx, sy, obstacles

    def _layout_page_spot(self):
        """The page face's last spot (screen coords), its stamp, and its kind.

        The layout report names the page's own drop in viewport pixels and
        carries its stamp; the widget compares that stamp with its own last
        move so the surface that moved him most recently keeps him. A stale
        report is no spot at all.
        """
        with self.layout_lock:
            layout = dict(self.layout)
            at = self.layout_at
        if not layout or not placement.layout_report_fresh(at, time.time()):
            return None, 0, False
        page = layout.get("spots") if isinstance(layout.get("spots"), dict) else {}
        spot = page.get("manual") if isinstance(page.get("manual"), dict) else None
        manual = bool(spot)
        if not spot and page.get("left") is not None and page.get("top") is not None:
            spot = page
        if not isinstance(spot, dict):
            return None, 0, False
        try:
            left = float(spot.get("left"))
            top = float(spot.get("top"))
            page_at = int(page.get("at") or 0)
        except (TypeError, ValueError):
            return None, 0, False
        screen = layout.get("screen") or {}
        try:
            # Keep the offset in step with _layout_geometry: the page reports
            # viewport pixels, this window lives in screen pixels.
            sx, sy = placement.viewport_origin(screen)
        except (TypeError, ValueError):
            return None, 0, False
        return (left + sx, top + sy), page_at, manual

    def _adopt_page_spot(self):
        """Take the page's newer spot and keep both sides on it.

        The page is the other half of adaptive; when its layout report carries
        a newer position (a drag, a pin or an avoidance step) this window takes
        it, remembers it on the same stamp rather than inventing a fresh one,
        and echoes it back to the manager so the page's hand-back and the
        overlay's report agree.
        """
        if self.surface != "adaptive":
            return False
        spot, page_at, manual = self._layout_page_spot()
        if spot is None or page_at <= self.spot_at:
            return False
        self.face_pos = (int(round(spot[0])), int(round(spot[1])))
        self.manual_spot = self.face_pos if manual else None
        self.displaced_from = None
        self.displaced_manual = False
        self.hint_spot = None
        self.spot_at = page_at
        save_layout(self.face_pos[0], self.face_pos[1],
                    self.spots, manual=manual, at=page_at)
        self._publish_spot_at(self.face_pos[0], self.face_pos[1],
                              advance=False, manual=manual)
        self._log_move("adopt-page", self.face_pos[0], self.face_pos[1],
                        extra={"manual": int(bool(manual))})
        return True

    def _layout_spots(self, sx, sy, vw, vh, width, height):
        with self.layout_lock:
            layout = dict(self.layout)
            at = self.layout_at
        if not layout or not placement.layout_report_fresh(at, time.time()):
            layout = {}
        spots = []
        if self.manual_spot:
            spots.append({"left": self.manual_spot[0],
                          "top": self.manual_spot[1], "count": 999})
        page = layout.get("spots") if isinstance(layout.get("spots"), dict) else {}
        manual = page.get("manual") if isinstance(page.get("manual"), dict) else None
        if not manual and page.get("left") is not None and page.get("top") is not None:
            manual = page
        if manual:
            try:
                spots.append({"left": float(manual.get("left")) + sx,
                              "top": float(manual.get("top")) + sy,
                              "count": 998})
            except (TypeError, ValueError):
                pass
        for area in page.get("areas") or []:
            try:
                spots.append({
                    "left": float(area.get("left")) + sx,
                    "top": float(area.get("top")) + sy,
                    "count": int(area.get("count") or 0),
                    "last": float(area.get("last") or 0),
                })
            except (TypeError, ValueError, AttributeError):
                continue
        for spot in self.spots:
            spots.append(dict(spot))
        now = time.time()
        if self.hint_spot:
            spots = [spot for spot in spots
                     if not placement.spot_hinted(spot, self.hint_spot, now)]
        if not spots:
            spots = placement.default_spots(vw, vh, width, height)
            if self.hint_spot:
                allowed = [spot for spot in spots
                           if not placement.spot_hinted(spot, self.hint_spot, now)]
                spots = allowed or spots
        return spots

    def _layout_fullscreen(self):
        """True when the page says a fullscreen video is on the glass."""
        with self.layout_lock:
            layout = dict(self.layout)
            at = self.layout_at
        if not layout or not placement.layout_report_fresh(at, time.time()):
            return False
        return bool(layout.get("fullscreen"))

    def _layout_focused(self):
        """True when the open manager page says its window is in front.

        The report is a heartbeat; a stale one (the page closed or frozen)
        means the page is not on the glass, so the overlay may take over.
        """
        with self.layout_lock:
            layout = dict(self.layout)
            at = self.layout_at
        if not layout or not placement.layout_report_fresh(at, time.time()):
            return False
        if layout.get("visible") is False:
            return False
        return bool(layout.get("focused"))

    def _avoid_tick(self, force=False):
        if (self.stop_event.is_set() or self.drag or not self.portrait
                or time.time() < self.fling_until):
            return True
        if self._layout_fullscreen():
            if not self.fullscreen_hidden:
                self.fullscreen_hidden = True
                self.adaptive_hidden = False
                self._stop_glide()
                self._hide_bubble()
                self._hide_window()
            return True
        if self.fullscreen_hidden:
            self.fullscreen_hidden = False
            self._show_window()
        # Adaptive: the page face owns the glass while its window is in front.
        adaptive_hidden = self.surface == "adaptive" and self._layout_focused()
        if adaptive_hidden:
            if not self.adaptive_hidden:
                self.adaptive_hidden = True
                self._stop_glide()
                self._hide_bubble()
                self._hide_window()
            return True
        if self.adaptive_hidden:
            self.adaptive_hidden = False
            self._show_window()
            # The window manager places the re-mapped window on its own; the
            # restore lands on the next idle, so let avoid step on the tick
            # after that instead of reading the wrong spot as where he stands.
            return True
        if self.surface == "adaptive" and self._adopt_page_spot():
            # The page moved him while this window was already on the glass:
            # take the same spot on the same frame, then let the next tick
            # judge obstacles instead of reading the old position.
            self.displaced_from = None
            self.displaced_manual = False
            self._stop_glide()
            self._restore_window_pos()
            return True
        geometry = self._layout_geometry()
        if geometry is None:
            return True
        sx, sy, obstacles = geometry
        signature = placement.obstacle_signature(obstacles)
        # A deliberate drop holds while it is clear; when a window or control
        # covers it (text and pictures are the soft tier, not blockers), the
        # avoidance step below moves him off it and keeps that spot as
        # displaced_from so he returns when the desk clears.
        alloc = self.portrait.get_allocation()
        wx, wy = self._window_origin()
        current = {"left": wx + alloc.x, "top": wy + alloc.y}
        width = max(1, alloc.width)
        height = max(1, alloc.height)
        screen = self.window.get_screen()
        vw, vh = screen.get_width(), screen.get_height()
        over = self._frame_over()
        box = placement.box(current["left"], current["top"], width, height)
        blocked = any(placement.overlaps(box, obstacle, 2)
                      for obstacle in obstacles
                      if not placement.is_soft(obstacle))
        self._note_blocked(blocked, obstacles)
        if not blocked:
            self.blocked_since = 0.0
            if self.manual_spot:
                self.manual_obstacles = signature
            # Coming home: a ranked spot (#1-#3, the manual pin if there was
            # one, else the spots he earned) is clear again - glide back to
            # the best clear one instead of staying parked on an escape's
            # grid cell. This is checked on every unblocked tick, not only
            # when an in-memory displacement is remembered: a restart, an
            # adaptive adopt or a soft-text step used to lose that memory
            # and strand him on the escape cell for good. A deliberate
            # drop is safe from this pass because the drop sets
            # manual_spot, which _layout_spots ranks first, so home is
            # where he already stands. This also runs with no obstacles
            # at all: the window that pushed him off may have closed.
            # The file monitor forces this tick the moment the page
            # reports the window gone, so the return lands on that beat.
            spots = self._layout_spots(sx, sy, vw, vh, width, height)
            if self.displaced_from:
                entry = {"left": self.displaced_from[0],
                         "top": self.displaced_from[1],
                         "count": 999 if self.displaced_manual else 0}
                if self.displaced_manual:
                    spots.insert(0, entry)
                else:
                    spots.append(entry)
            if spots:
                # _layout_spots already puts a live manual pin first
                # (count 999/998); after an escape manual_spot is cleared,
                # so the displaced pin re-added above is the top-ranked
                # home when he was pushed off it.
                pins = [(spot["left"], spot["top"]) for spot in spots
                        if int(spot.get("count") or 0) >= 998]
                home = placement.first_free_spot(
                    spots, obstacles, vw, vh, width, height, over=over)
                if home:
                    home_is_pin = any(
                        abs(pin[0] - home["left"]) <= 2
                        and abs(pin[1] - home["top"]) <= 2 for pin in pins)
                    target_left = int(round(home["left"] - alloc.x))
                    target_top = int(round(home["top"] - alloc.y))
                    target_left = max(-over["left"] - alloc.x,
                                        min(target_left, vw - self.face_w + over["right"] - alloc.x))
                    target_top = max(-over["top"] - alloc.y,
                                     min(target_top, vh - self.face_h + over["bottom"] - alloc.y))
                    if abs(target_left - wx) < 4 and abs(target_top - wy) < 4:
                        if home_is_pin:
                            self.manual_spot = (int(round(home["left"])),
                                                int(round(home["top"])))
                        self.displaced_from = None
                        self.displaced_manual = False
                    elif time.time() - self.avoid_last_move >= 0.5:
                        manual_home = bool(home_is_pin)
                        self._log_move("home", target_left, target_top,
                                        obstacles=obstacles,
                                        extra={"manual": int(manual_home)})
                        self._glide_to(target_left, target_top)
                        self.avoid_last_move = time.time()
                        self.displaced_from = None
                        self.displaced_manual = False
                        if manual_home:
                            self.manual_spot = (int(round(home["left"])),
                                                int(round(home["top"])))
                        else:
                            self.manual_spot = None
                        # A pin he was pushed off is his again once home:
                        # remember_spot already ranks the displaced face
                        # position in self.spots via the drag that set it;
                        # the layout write keeps the face spot, not origin.
                        save_layout(int(round(home["left"])),
                                    int(round(home["top"])),
                                    self.spots, manual=manual_home)
                        self._publish_spot_at(home["left"], home["top"],
                                              manual=manual_home)
            # Text and pictures are soft: he steps off them only when a usual
            # spot or a cell clear of windows, controls and text exists. A
            # full-screen page background is soft too, so it leaves him where
            # he stands (or takes him to his ranked home) instead of walking
            # the screen corners every time the page heartbeat refreshes.
            soft_covered = any(placement.overlaps(box, obstacle, 2)
                               for obstacle in obstacles
                               if placement.is_soft(obstacle))
            self._note_soft(soft_covered, obstacles)
            if (soft_covered and not self.manual_spot
                    and time.time() - self.avoid_last_move >= 0.5):
                plan = placement.choose_spot(
                    current, self._layout_spots(sx, sy, vw, vh, width, height),
                    obstacles, vw, vh, width, height,
                    top=placement.DEFAULT_TOP, bottom=placement.DEFAULT_BOTTOM,
                    step=placement.DEFAULT_STEP, margin=placement.DEFAULT_MARGIN,
                    over=over)
                if plan:
                    target_left = int(round(plan["left"] - alloc.x))
                    target_top = int(round(plan["top"] - alloc.y))
                    target_left = max(-over["left"] - alloc.x,
                                      min(target_left, vw - self.face_w + over["right"] - alloc.x))
                    target_top = max(-over["top"] - alloc.y,
                                     min(target_top, vh - self.face_h + over["bottom"] - alloc.y))
                    if abs(target_left - wx) >= 4 or abs(target_top - wy) >= 4:
                        self._log_move("text", target_left, target_top,
                                        obstacles=obstacles,
                                        extra={"source": plan.get("source")})
                        self._glide_to(target_left, target_top)
                        self.avoid_last_move = time.time()
                        # A soft step off text is a displacement like any
                        # escape: remember where he stood so the return-home
                        # pass above brings him back to a ranked spot once
                        # it clears instead of stranding him on this cell.
                        if not self.displaced_from:
                            self.displaced_from = (int(round(current["left"])),
                                                   int(round(current["top"])))
                            self.displaced_manual = bool(
                                self.manual_spot
                                and abs(self.manual_spot[0] - current["left"]) <= 2
                                and abs(self.manual_spot[1] - current["top"]) <= 2)
                        save_layout(int(round(plan["left"])),
                                    int(round(plan["top"])),
                                    self.spots, manual=False)
                        self._publish_spot_at(plan["left"], plan["top"])
            return True
        now = time.time()
        if force:
            # The file monitor already tells us a settled layout was written:
            # no page flicker to ride out, so move on this very call.
            self.blocked_since = 0.0
        elif not self.blocked_since:
            # The 500ms tick can catch the page mid-switch; wait one more
            # tick before hauling him across the desk.
            self.blocked_since = now
            return True
        elif now - self.avoid_last_move < 0.5:
            return True
        elif now - self.blocked_since < 0.25:
            return True
        plan = placement.choose_spot(
            current, self._layout_spots(sx, sy, vw, vh, width, height),
            obstacles, vw, vh, width, height,
            top=placement.DEFAULT_TOP, bottom=placement.DEFAULT_BOTTOM,
            step=placement.DEFAULT_STEP, margin=placement.DEFAULT_MARGIN,
            over=over)
        if not plan:
            return True
        target_left = int(round(plan["left"] - alloc.x))
        target_top = int(round(plan["top"] - alloc.y))
        target_left = max(-over["left"] - alloc.x,
                            min(target_left, vw - self.face_w + over["right"] - alloc.x))
        target_top = max(-over["top"] - alloc.y,
                         min(target_top, vh - self.face_h + over["bottom"] - alloc.y))
        if abs(target_left - wx) < 4 and abs(target_top - wy) < 4:
            return True
        self._log_move("escape", target_left, target_top,
                        obstacles=obstacles,
                        extra={"source": plan.get("source")})
        self._glide_to(target_left, target_top)
        self.avoid_last_move = now
        self.blocked_since = 0.0
        # Remember where this escape pushed him from (face coords), once:
        # the unblocked pass above brings him home to the first ranked
        # spot that clears. A manual pin counts: it is appended to the
        # home candidates, and _layout_spots ranks a live manual first.
        was_manual = bool(self.manual_spot
                          and abs(self.manual_spot[0] - current["left"]) <= 2
                          and abs(self.manual_spot[1] - current["top"]) <= 2)
        if not self.displaced_from:
            self.displaced_from = (int(round(current["left"])),
                                   int(round(current["top"])))
            self.displaced_manual = was_manual
        elif was_manual:
            self.displaced_manual = True
        self.manual_spot = None
        self.manual_obstacles = None
        # Save the face spot, not the window origin: the bubble may be on
        # either side of him, and that must not move where he comes back.
        save_layout(int(round(plan["left"])), int(round(plan["top"])),
                    self.spots, manual=False)
        self._publish_spot_at(plan["left"], plan["top"])
        return True

    def _watch_desktop(self):
        """Quit when the desktop app that owns this floating Jawn is gone."""
        if not self.desktop_pid:
            self.desktop_timer = 0
            return False
        if time.time() < self.desktop_grace:
            return True
        if pid_alive(self.desktop_pid):
            return True
        self.log.info("the desktop app left; closing the floating Jawn")
        self.desktop_timer = 0
        self._quit()
        return False

    def _on_destroy(self, *_args):
        self.stop_event.set()
        self._stop_glide()
        if self.blink_timer:
            GLib.source_remove(self.blink_timer)
            self.blink_timer = 0
        if self.pointer_timer:
            GLib.source_remove(self.pointer_timer)
            self.pointer_timer = 0
        if self.avoid_timer:
            GLib.source_remove(self.avoid_timer)
            self.avoid_timer = 0
        if self.raise_timer:
            GLib.source_remove(self.raise_timer)
            self.raise_timer = 0
        if self.desktop_timer:
            GLib.source_remove(self.desktop_timer)
            self.desktop_timer = 0
        if self.tap_timer:
            GLib.source_remove(self.tap_timer)
            self.tap_timer = 0
        if self.layout_monitor:
            try:
                self.layout_monitor.cancel()
            except Exception:
                pass
            self.layout_monitor = None
        if self.obstacle_watcher is not None:
            try:
                self.obstacle_watcher.stop()
            except Exception:
                pass
            self.obstacle_watcher = None
        self._stop_pulse()
        clear_pid()
        # A close from the face is a deliberate quit of the standalone widget.
        # When the desktop app owns us it stops the unit/process itself, so a
        # Restart= policy cannot put him straight back on the glass.
        if self.quitting and not self.desktop_pid:
            try:
                subprocess.Popen(
                    ["systemctl", "--user", "stop", "--no-block",
                     "jawnos-voice-widget.service"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    start_new_session=True)
            except OSError:
                pass
        Gtk.main_quit()


def main(argv=None):
    import argparse

    parser = argparse.ArgumentParser(prog="jawnos-voice-widget")
    parser.add_argument("--desktop-pid", type=int, default=0,
                        help="exit when this desktop-app pid goes away")
    args = parser.parse_args(list(sys.argv[1:] if argv is None else argv))

    logging.basicConfig(level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    log = logging.getLogger("jawnos.widget")
    os.makedirs(core_paths.state_dir(), exist_ok=True)
    fh = logging.FileHandler(log_path(), encoding="utf-8")
    fh.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    log.addHandler(fh)

    if os.path.exists(pid_path()):
        try:
            pid = int(open(pid_path()).read().strip())
        except (OSError, ValueError):
            pid = 0
        if pid_is_widget(pid):
            log.info("the floating Jawn is already running (pid %d)", pid)
            return 0
    write_pid()
    app = FloatingJawn(log, desktop_pid=args.desktop_pid)

    def stop(*_args):
        GLib.idle_add(app._quit)

    for signum in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(signum, stop)
        except (OSError, ValueError):
            pass
    app.build()
    try:
        Gtk.main()
    finally:
        clear_pid()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
