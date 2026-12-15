"""Native cairo renderer for the JawnOS persona face SVG.

This module is pure Python + pycairo: no GTK, no librsvg and no display are
needed to draw a face. It parses the SVG returned by the manager's persona
face endpoint (or the cached ``desktop/jawnos_desktop/face.svg``) and applies
the same rig parameters ``public/js/manager/persona_face.js`` applies in the
browser.

Public API
----------

``render_surface(svg_text, state=None, width=FACE_W, height=FACE_H)``
    Parse ``svg_text`` and paint it onto a new ``cairo.ImageSurface``
    (``cairo.FORMAT_ARGB32``), scaled from the SVG viewBox to ``width`` x
    ``height`` pixels with ``preserveAspectRatio``. Raises ``ValueError`` for
    malformed XML, a non-``<svg>`` root or a bad canvas size so callers can
    fall back to librsvg.

State keys (all optional):

``gaze=(dx, dy)``
    Pupil translate offset in viewBox user units (the browser's -1..1 gaze is
    -5..5 units; accepted values are clamped to -5..5).
``blink=0..1``
    Upper lid translate: -34 (open) to 0 (closed). Looking down also drops
    the lid a little, like the JS rig.
``mouth=(aperture, curve, close)`` or ``mouth_path="M ..."``
    Replace the mouth lens on ``#thejawn-mouth``, ``#thejawn-mouth-fill``,
    ``#thejawn-mouth-rim`` and ``#thejawn-mouth-fill-clip`` using the same
    formula as ``thejawnFaceMouthPath``. Without it the authored mouth is held.
``speaking=True`` (or a 0..1 amount), ``seconds=0.0``
    The speaking mouth: when no explicit mouth/mouth_path is given, the lens
    flaps on ``speak_mouth(seconds)`` (the same deterministic syllable wave as
    thejawnFaceSpeakMouth in persona_face.js) with a soft neutral curve. The
    widget advances ``seconds`` for each frame while the listener speaks.
``hearing=True``
    The "I heard you" pose: pupil dots widen (4.5 -> 5.8) and brows lift.
``breath=0..1``, ``tilt`` (deg), ``bob`` (units), ``sway`` (deg)
    Rig transform about (100, 140), matching ``thejawnFaceApply``.
``outfit='plain'`` (or any ``g[data-outfit]`` name)
    Show only that wardrobe group; ``None`` keeps the authored visibility.
``accessories=[...]``
    When given, show only those ``g[data-accessory]`` groups.
``reduced_motion=True``
    Accepted for parity with the JS rig. This still renderer always holds
    secondary ``[data-motion]`` groups at their authored pose (a hidden
    tongue stays hidden), which is what the event-driven GTK widget wants.

Optional extras used by the JS rig are also understood: ``pupil`` (scale),
``lid_droop``, ``eye_narrow``, ``brow_raise``, ``valence``, ``furrow``,
``arms``, ``arm_wave`` and ``color_temperature``.

``asset_root="/path/to/public"`` (or the ``JAWNOS_FACE_ASSET_ROOT`` environment
variable) is where relative ``<image href>`` layer paths resolve; an absolute
path or a ``data:image/png;base64,...`` URI needs no root.

Supported SVG subset
--------------------

``defs``, ``g``, ``use`` (``href`` with ``xlink:href`` fallback), ``path``
(M/m L/l H/h V/v C/c S/s Q/q T/t A/a Z/z, arcs converted to cubic Beziers),
``ellipse``, ``circle``, ``rect`` (with ``rx``/``ry``), ``line``, ``polyline``,
``polygon`` and ``image`` (PNG layers for raster characters: a data URI, an
absolute path, or a path under ``asset_root``). Transforms ``translate``, ``rotate`` (with centre), ``scale``,
``matrix``, ``skewX``/``skewY``. Presentation attributes and inline ``style``:
``fill``, ``stroke``, ``stroke-width``, ``stroke-linecap``, ``stroke-linejoin``,
``stroke-miterlimit``, ``stroke-dasharray``, ``stroke-dashoffset``,
``fill-opacity``, ``stroke-opacity``, ``fill-rule``, ``clip-rule``,
``opacity`` and ``display``/``visibility``. ``var(--name, fallback)`` is
resolved from the root ``<svg style=...>`` custom properties (and fallback).
``clip-path`` (``clipPathUnits="userSpaceOnUse"``) clips shapes; ``mask`` is
rendered as luminance-to-alpha from an offscreen surface (white shows, black
cuts out, e.g. ``#thejawn-mouth-mask``). ``linearGradient`` and
``radialGradient`` support stops, ``gradientUnits`` (default
``objectBoundingBox`` and ``userSpaceOnUse``) and stop opacity.

Not implemented: text, non-PNG image formats, filters, patterns, CSS stylesheets/classes,
objectBoundingBox mask/clip regions (they fall back to the viewBox rect),
gradientTransform, SMIL/CSS animation and live secondary motion. Unknown
elements are skipped rather than drawn wrongly.

CLI::

    python3 -m jawnos_desktop.face_cairo face.svg --out /tmp/opencode/face.png \
        --outfit plain --gaze 2.5,0 --mouth 0.5,0.4,0
"""

import argparse
import base64
import io
import math
import os
import re
import sys
import xml.etree.ElementTree as ET

import cairo

FACE_W = 104
FACE_H = 125
VIEW_W = 200.0
VIEW_H = 240.0

_XLINK_HREF = "{http://www.w3.org/1999/xlink}href"
_NUM_RE = re.compile(r"[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?")
_TRANSFORM_RE = re.compile(r"([A-Za-z]+)\s*\(([^)]*)\)")
_PATH_TOKEN_RE = re.compile(
    r"([MmZzLlHhVvCcSsQqTtAa])|([-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?)")
_URL_ID_RE = re.compile(r"url\(\s*['\"]?#([^)'\"\s]+)['\"]?\s*\)", re.I)

_MOUTH_IDS = frozenset((
    "thejawn-mouth",
    "thejawn-mouth-fill",
    "thejawn-mouth-rim",
    "thejawn-mouth-fill-clip",
))

_NAMED_COLORS = {
    "black": (0.0, 0.0, 0.0),
    "white": (1.0, 1.0, 1.0),
    "red": (1.0, 0.0, 0.0),
    "green": (0.0, 0.501960784, 0.0),
    "blue": (0.0, 0.0, 1.0),
    "yellow": (1.0, 1.0, 0.0),
    "orange": (1.0, 0.647058824, 0.0),
    "purple": (0.501960784, 0.0, 0.501960784),
    "gray": (0.501960784, 0.501960784, 0.501960784),
    "grey": (0.501960784, 0.501960784, 0.501960784),
    "pink": (1.0, 0.752941176, 0.796078431),
    "brown": (0.647058824, 0.164705882, 0.164705882),
    "silver": (0.752941176, 0.752941176, 0.752941176),
    "navy": (0.0, 0.0, 0.501960784),
    "transparent": (0.0, 0.0, 0.0, 0.0),
}

_INHERITED_ATTRS = (
    "fill", "stroke", "stroke-width", "stroke-linecap", "stroke-linejoin",
    "stroke-miterlimit", "stroke-dasharray", "stroke-dashoffset",
    "fill-opacity", "stroke-opacity", "fill-rule", "clip-rule", "visibility",
)

_DEFAULT_STYLE = {
    "fill": "#000000",
    "stroke": "none",
    "stroke-width": "1",
    "stroke-linecap": "butt",
    "stroke-linejoin": "miter",
    "stroke-miterlimit": "4",
    "stroke-dasharray": "none",
    "stroke-dashoffset": "0",
    "fill-opacity": "1",
    "stroke-opacity": "1",
    "fill-rule": "nonzero",
    "clip-rule": "nonzero",
    "visibility": "visible",
}

_SKIP_TAGS = frozenset((
    "defs", "mask", "clipPath", "linearGradient", "radialGradient", "stop",
    "symbol", "style", "title", "desc", "metadata", "script", "pattern",
    "filter", "marker", "tspan", "foreignObject",
))


# ---- small parsing helpers ------------------------------------------------

def _local(tag):
    if not isinstance(tag, str):
        return ""
    return tag.rsplit("}", 1)[-1] if "}" in tag else tag


def _attr(el, name, default=None):
    value = el.attrib.get(name)
    if value is not None:
        return value
    for key, val in el.attrib.items():
        if _local(key) == name:
            return val
    return default


def _href(el):
    value = _attr(el, "href")
    if value is None:
        value = el.attrib.get(_XLINK_HREF)
    if value is None:
        return ""
    value = value.strip()
    if value.startswith("#"):
        value = value[1:]
    return value


def _number(value, default=0.0):
    if value is None:
        return default
    if isinstance(value, (int, float)):
        return float(value)
    text = str(value).strip()
    if not text:
        return default
    try:
        return float(text)
    except ValueError:
        match = _NUM_RE.search(text)
        if not match:
            return default
        number = float(match.group(0))
        if text[match.end():].strip().startswith("%"):
            number /= 100.0
        return number


def _clamp(value, low, high):
    return low if value < low else high if value > high else value


def _parse_style(text):
    props = {}
    for decl in str(text or "").split(";"):
        if ":" not in decl:
            continue
        key, value = decl.split(":", 1)
        key = key.strip()
        value = value.strip()
        if key:
            props[key] = value
    return props


_VAR_RE = re.compile(r"var\(\s*(--[A-Za-z0-9_-]+)\s*(?:,\s*([^)]*))?\)")


def _resolve_vars(value, variables, depth=0):
    if value is None:
        return None
    text = str(value).strip()
    if "var(" not in text or depth > 6:
        return text

    def repl(match):
        name = match.group(1)
        fallback = match.group(2)
        if name in variables and variables[name] != "":
            return variables[name]
        if fallback is not None:
            return _resolve_vars(fallback, variables, depth + 1)
        return ""

    for _ in range(5):
        if "var(" not in text:
            break
        new = _VAR_RE.sub(repl, text)
        if new == text:
            break
        text = new
    return text.strip()


def _parse_color(value, variables=None):
    text = _resolve_vars(value, variables or {})
    if not text:
        return None
    low = text.strip().lower()
    if low in ("none", ""):
        return None
    if low.startswith("#"):
        digits = low[1:]
        if len(digits) == 3:
            try:
                return tuple(int(ch * 2, 16) / 255.0 for ch in digits) + (1.0,)
            except ValueError:
                return None
        if len(digits) == 4:
            try:
                r, g, b, a = (int(ch * 2, 16) / 255.0 for ch in digits)
                return (r, g, b, a)
            except ValueError:
                return None
        if len(digits) == 6:
            try:
                return (int(digits[0:2], 16) / 255.0,
                        int(digits[2:4], 16) / 255.0,
                        int(digits[4:6], 16) / 255.0, 1.0)
            except ValueError:
                return None
        if len(digits) == 8:
            try:
                return (int(digits[0:2], 16) / 255.0,
                        int(digits[2:4], 16) / 255.0,
                        int(digits[4:6], 16) / 255.0,
                        int(digits[6:8], 16) / 255.0)
            except ValueError:
                return None
        return None
    if low.startswith("rgb"):
        inner = low[low.find("(") + 1:low.rfind(")")] if "(" in low else ""
        parts = [p.strip() for p in inner.split(",")]
        if len(parts) < 3:
            return None
        channels = []
        for part in parts[:3]:
            if part.endswith("%"):
                channels.append(_clamp(float(part[:-1]) / 100.0, 0.0, 1.0))
            else:
                channels.append(_clamp(_number(part) / 255.0, 0.0, 1.0))
        alpha = 1.0
        if len(parts) >= 4:
            alpha = _clamp(_number(parts[3], 1.0), 0.0, 1.0)
        return (channels[0], channels[1], channels[2], alpha)
    rgb = _NAMED_COLORS.get(low)
    if rgb is None:
        return None
    if len(rgb) == 3:
        return (rgb[0], rgb[1], rgb[2], 1.0)
    return rgb


# ---- path data ------------------------------------------------------------

def _tokenize_path(d):
    tokens = []
    pos = 0
    text = str(d or "")
    length = len(text)
    while pos < length:
        ch = text[pos]
        if ch.isspace() or ch == ",":
            pos += 1
            continue
        match = _PATH_TOKEN_RE.match(text, pos)
        if not match:
            raise ValueError("bad path data near %r" % text[pos:pos + 12])
        if match.group(1):
            tokens.append(("cmd", match.group(1)))
        else:
            tokens.append(("num", float(match.group(2))))
        pos = match.end()
    return tokens


def _arc_to_cubics(x1, y1, rx, ry, rotation, large_arc, sweep, x2, y2):
    """SVG endpoint arc to a list of cubic Bezier ops (at most 90 deg each)."""
    if abs(x1 - x2) < 1e-12 and abs(y1 - y2) < 1e-12:
        return []
    rx = abs(float(rx))
    ry = abs(float(ry))
    if rx < 1e-12 or ry < 1e-12:
        return [("L", x2, y2)]
    phi = math.radians(float(rotation) % 360.0)
    cos_phi = math.cos(phi)
    sin_phi = math.sin(phi)
    dx = (x1 - x2) / 2.0
    dy = (y1 - y2) / 2.0
    x1p = cos_phi * dx + sin_phi * dy
    y1p = -sin_phi * dx + cos_phi * dy
    lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
    if lam > 1.0:
        factor = math.sqrt(lam)
        rx *= factor
        ry *= factor
    rx2 = rx * rx
    ry2 = ry * ry
    x1p2 = x1p * x1p
    y1p2 = y1p * y1p
    num = rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2
    den = rx2 * y1p2 + ry2 * x1p2
    if den <= 1e-18:
        return [("L", x2, y2)]
    coef = math.sqrt(max(0.0, num / den))
    if bool(large_arc) == bool(sweep):
        coef = -coef
    cxp = coef * (rx * y1p / ry)
    cyp = coef * (-ry * x1p / rx)
    cx = cos_phi * cxp - sin_phi * cyp + (x1 + x2) / 2.0
    cy = sin_phi * cxp + cos_phi * cyp + (y1 + y2) / 2.0
    ux = (x1p - cxp) / rx
    uy = (y1p - cyp) / ry
    vx = (-x1p - cxp) / rx
    vy = (-y1p - cyp) / ry
    theta1 = math.atan2(uy, ux)
    dot = ux * vx + uy * vy
    det = ux * vy - uy * vx
    dtheta = math.atan2(det, dot)
    if not sweep and dtheta > 0:
        dtheta -= 2.0 * math.pi
    elif sweep and dtheta < 0:
        dtheta += 2.0 * math.pi
    segments = max(1, int(math.ceil(abs(dtheta) / (math.pi / 2.0))))
    delta = dtheta / segments
    k = 4.0 / 3.0 * math.tan(delta / 4.0)

    def transform(px, py):
        return (cx + rx * cos_phi * px - ry * sin_phi * py,
                cy + rx * sin_phi * px + ry * cos_phi * py)

    ops = []
    angle = theta1
    for _ in range(segments):
        next_angle = angle + delta
        cos1, sin1 = math.cos(angle), math.sin(angle)
        cos2, sin2 = math.cos(next_angle), math.sin(next_angle)
        c1 = transform(cos1 - k * sin1, sin1 + k * cos1)
        c2 = transform(cos2 + k * sin2, sin2 - k * cos2)
        end = transform(cos2, sin2)
        ops.append(("C", c1[0], c1[1], c2[0], c2[1], end[0], end[1]))
        angle = next_angle
    return ops


def _quad_to_cubic(x0, y0, x1, y1, x2, y2):
    return ("C",
            x0 + 2.0 / 3.0 * (x1 - x0), y0 + 2.0 / 3.0 * (y1 - y0),
            x2 + 2.0 / 3.0 * (x1 - x2), y2 + 2.0 / 3.0 * (y1 - y2),
            x2, y2)


def parse_path(d):
    """Parse an SVG path ``d`` attribute into M/L/C/Z ops."""
    tokens = _tokenize_path(d)
    ops = []
    i = 0
    n = len(tokens)
    cx = cy = 0.0
    sx = sy = 0.0
    prev_cmd = ""
    prev_cubic = None
    prev_quad = None
    cmd = None

    def take(count):
        nonlocal i
        if i + count > n:
            raise ValueError("truncated path data")
        values = []
        for offset in range(count):
            token = tokens[i + offset]
            if token[0] != "num":
                raise ValueError("expected a number in path data")
            values.append(token[1])
        i += count
        return values

    while i < n:
        if tokens[i][0] == "cmd":
            cmd = tokens[i][1]
            i += 1
            if cmd in "Zz":
                ops.append(("Z",))
                cx, cy = sx, sy
                prev_cmd = cmd
                prev_cubic = None
                prev_quad = None
                continue
        elif cmd is None:
            raise ValueError("path data must begin with a command")
        if cmd in "Zz":
            raise ValueError("numbers after close path")

        upper = cmd.upper()
        relative = cmd.islower()
        if upper == "M":
            x, y = take(2)
            if relative:
                x += cx
                y += cy
            ops.append(("M", x, y))
            cx, cy = x, y
            sx, sy = x, y
            prev_cmd = cmd
            prev_cubic = None
            prev_quad = None
            # Subsequent pairs without a command are implicit lineto.
            cmd = "l" if relative else "L"
        elif upper == "L":
            x, y = take(2)
            if relative:
                x += cx
                y += cy
            ops.append(("L", x, y))
            cx, cy = x, y
            prev_cmd = cmd
            prev_cubic = None
            prev_quad = None
        elif upper == "H":
            x = take(1)[0]
            if relative:
                x += cx
            ops.append(("L", x, cy))
            cx = x
            prev_cmd = cmd
            prev_cubic = None
            prev_quad = None
        elif upper == "V":
            y = take(1)[0]
            if relative:
                y += cy
            ops.append(("L", cx, y))
            cy = y
            prev_cmd = cmd
            prev_cubic = None
            prev_quad = None
        elif upper == "C":
            x1, y1, x2, y2, x, y = take(6)
            if relative:
                x1 += cx
                y1 += cy
                x2 += cx
                y2 += cy
                x += cx
                y += cy
            ops.append(("C", x1, y1, x2, y2, x, y))
            prev_cubic = (x2, y2)
            prev_quad = None
            cx, cy = x, y
            prev_cmd = cmd
        elif upper == "S":
            x2, y2, x, y = take(4)
            if relative:
                x2 += cx
                y2 += cy
                x += cx
                y += cy
            if prev_cmd.upper() in ("C", "S") and prev_cubic is not None:
                x1 = 2.0 * cx - prev_cubic[0]
                y1 = 2.0 * cy - prev_cubic[1]
            else:
                x1, y1 = cx, cy
            ops.append(("C", x1, y1, x2, y2, x, y))
            prev_cubic = (x2, y2)
            prev_quad = None
            cx, cy = x, y
            prev_cmd = cmd
        elif upper == "Q":
            x1, y1, x, y = take(4)
            if relative:
                x1 += cx
                y1 += cy
                x += cx
                y += cy
            ops.append(_quad_to_cubic(cx, cy, x1, y1, x, y))
            prev_quad = (x1, y1)
            prev_cubic = None
            cx, cy = x, y
            prev_cmd = cmd
        elif upper == "T":
            x, y = take(2)
            if relative:
                x += cx
                y += cy
            if prev_cmd.upper() in ("Q", "T") and prev_quad is not None:
                x1 = 2.0 * cx - prev_quad[0]
                y1 = 2.0 * cy - prev_quad[1]
            else:
                x1, y1 = cx, cy
            ops.append(_quad_to_cubic(cx, cy, x1, y1, x, y))
            prev_quad = (x1, y1)
            prev_cubic = None
            cx, cy = x, y
            prev_cmd = cmd
        elif upper == "A":
            rx, ry, rot, large, sweep, x, y = take(7)
            if relative:
                x += cx
                y += cy
            ops.extend(_arc_to_cubics(cx, cy, rx, ry, rot,
                                      int(large) != 0, int(sweep) != 0,
                                      x, y))
            cx, cy = x, y
            prev_cubic = None
            prev_quad = None
            prev_cmd = cmd
        else:
            raise ValueError("unsupported path command %r" % cmd)
    return ops


def _emit_ops(ctx, ops):
    for op in ops:
        kind = op[0]
        if kind == "M":
            ctx.move_to(op[1], op[2])
        elif kind == "L":
            ctx.line_to(op[1], op[2])
        elif kind == "C":
            ctx.curve_to(op[1], op[2], op[3], op[4], op[5], op[6])
        elif kind == "Z":
            ctx.close_path()


def _ops_bbox(ops):
    min_x = min_y = float("inf")
    max_x = max_y = float("-inf")

    def add(x, y):
        nonlocal min_x, min_y, max_x, max_y
        if x < min_x:
            min_x = x
        if x > max_x:
            max_x = x
        if y < min_y:
            min_y = y
        if y > max_y:
            max_y = y

    for op in ops:
        kind = op[0]
        if kind in ("M", "L"):
            add(op[1], op[2])
        elif kind == "C":
            add(op[1], op[2])
            add(op[3], op[4])
            add(op[5], op[6])
    if min_x == float("inf"):
        return None
    return (min_x, min_y, max_x - min_x, max_y - min_y)


# ---- geometry helpers -----------------------------------------------------

def _ellipse_ops(cx, cy, rx, ry):
    if rx <= 0 or ry <= 0:
        return []
    k = 0.5522847498307936
    kx = rx * k
    ky = ry * k
    return [
        ("M", cx + rx, cy),
        ("C", cx + rx, cy - ky, cx + kx, cy - ry, cx, cy - ry),
        ("C", cx - kx, cy - ry, cx - rx, cy - ky, cx - rx, cy),
        ("C", cx - rx, cy + ky, cx - kx, cy + ry, cx, cy + ry),
        ("C", cx + kx, cy + ry, cx + rx, cy + ky, cx + rx, cy),
        ("Z",),
    ]


def _rect_ops(x, y, w, h, rx, ry):
    if w <= 0 or h <= 0:
        return []
    rx = min(max(rx, 0.0), w / 2.0)
    ry = min(max(ry, 0.0), h / 2.0)
    if rx <= 0 or ry <= 0:
        return [("M", x, y), ("L", x + w, y), ("L", x + w, y + h),
                ("L", x, y + h), ("Z",)]
    k = 0.5522847498307936
    kx = rx * k
    ky = ry * k
    return [
        ("M", x + rx, y),
        ("L", x + w - rx, y),
        ("C", x + w - rx + kx, y, x + w, y + ry - ky, x + w, y + ry),
        ("L", x + w, y + h - ry),
        ("C", x + w, y + h - ry + ky, x + w - rx + kx, y + h, x + w - rx, y + h),
        ("L", x + rx, y + h),
        ("C", x + rx - kx, y + h, x, y + h - ry + ky, x, y + h - ry),
        ("L", x, y + ry),
        ("C", x, y + ry - ky, x + rx - kx, y, x + rx, y),
        ("Z",),
    ]


def _parse_transform(text):
    matrices = []
    for match in _TRANSFORM_RE.finditer(str(text or "")):
        name = match.group(1)
        nums = [float(v) for v in _NUM_RE.findall(match.group(2))]
        if name == "translate":
            if not nums:
                continue
            tx = nums[0]
            ty = nums[1] if len(nums) > 1 else 0.0
            matrices.append(cairo.Matrix(1, 0, 0, 1, tx, ty))
        elif name == "scale":
            if not nums:
                continue
            sx = nums[0]
            sy = nums[1] if len(nums) > 1 else sx
            matrices.append(cairo.Matrix(sx, 0, 0, sy, 0, 0))
        elif name == "rotate":
            if not nums:
                continue
            angle = math.radians(nums[0])
            cos_a = math.cos(angle)
            sin_a = math.sin(angle)
            if len(nums) >= 3:
                cx, cy = nums[1], nums[2]
                matrices.append(cairo.Matrix(
                    cos_a, sin_a, -sin_a, cos_a,
                    cx - cos_a * cx + sin_a * cy,
                    cy - sin_a * cx - cos_a * cy))
            else:
                matrices.append(cairo.Matrix(cos_a, sin_a, -sin_a, cos_a, 0, 0))
        elif name == "matrix":
            if len(nums) >= 6:
                matrices.append(cairo.Matrix(*nums[:6]))
        elif name == "skewX":
            if nums:
                matrices.append(cairo.Matrix(1, 0, math.tan(math.radians(nums[0])),
                                             1, 0, 0))
        elif name == "skewY":
            if nums:
                matrices.append(cairo.Matrix(1, math.tan(math.radians(nums[0])),
                                             0, 1, 0, 0))
    return matrices


def _apply_transform(ctx, text):
    for matrix in _parse_transform(text):
        ctx.transform(matrix)


# ---- mouth lens -----------------------------------------------------------

def mouth_lens_path(cx, cy, aperture, curve, close=0.0, sx=1.0, sy=1.0):
    """The same lens as thejawnFaceMouthPath in persona_face.js.

    sx/sy scale the lens about (cx, cy) for raster characters whose painted
    mouth is wider or taller than the vector rig's; the vector rig uses 1, 1.
    """
    a = _clamp(float(aperture or 0.0), 0.0, 1.0)
    c = _clamp(float(curve or 0.0), -1.0, 1.0)
    shut = _clamp(float(close or 0.0), 0.0, 1.0)
    try:
        sx = float(sx)
    except (TypeError, ValueError):
        sx = 1.0
    try:
        sy = float(sy)
    except (TypeError, ValueError):
        sy = 1.0
    if sx <= 0.0:
        sx = 1.0
    if sy <= 0.0:
        sy = 1.0
    half_w = (18.0 + 12.0 * a) * sx
    half_h = (8.0 + 24.0 * a) * (1.0 - shut) * sy
    bend = c * (5.0 + 7.0 * a) * sy
    corner_y = cy - bend * 0.55
    return ("M %.2f %.2f Q %.2f %.2f %.2f %.2f Q %.2f %.2f %.2f %.2f Z"
            % (cx - half_w, corner_y,
               cx, cy - half_h + bend, cx + half_w, corner_y,
               cx, cy + half_h + bend, cx - half_w, corner_y))


def speak_mouth(t=0.0):
    """The speaking mouth aperture, matching thejawnFaceSpeakMouth in JS."""
    s = _number(t, 0.0)
    fast = 0.5 + 0.5 * math.sin(2.0 * math.pi * 4.6 * s)
    slow = 0.5 + 0.5 * math.sin(2.0 * math.pi * 1.7 * s + 0.9)
    ripple = 0.5 + 0.5 * math.sin(2.0 * math.pi * 6.9 * s + 1.3)
    flap = fast * 0.72 + ripple * 0.28
    return _clamp(0.10 + 0.62 * flap * (0.65 + 0.35 * slow), 0.0, 0.85)


# ---- renderer -------------------------------------------------------------

class _Renderer:
    def __init__(self, root, state):
        self.root = root
        self.state = dict(state or {})
        self.vars = {}
        self.ids = {}
        self._keepalive = []
        self._mask_cache = {}
        self._image_cache = {}
        # Optional CSS class map (class name -> style declarations/decl dict),
        # used by the Health body SVG whose stylesheet lives in the app page.
        self.style_map = {}
        raw_map = self.state.get("style_map") or {}
        if isinstance(raw_map, dict):
            for name, rule in raw_map.items():
                if isinstance(rule, str):
                    self.style_map[str(name)] = _parse_style(rule)
                elif isinstance(rule, dict):
                    self.style_map[str(name)] = dict(rule)
        # <image href> resolution: a data:image/png URI, an absolute path, or
        # a path relative to the asset root (state["asset_root"], or
        # JAWNOS_FACE_ASSET_ROOT, or the current directory).
        self.asset_root = str(self.state.get("asset_root")
                              or os.environ.get("JAWNOS_FACE_ASSET_ROOT") or "")
        self.scale = 1.0
        self.view_w = VIEW_W
        self.view_h = VIEW_H
        root_style = _parse_style(_attr(root, "style"))
        for key, value in root_style.items():
            if key.startswith("--"):
                self.vars[key] = value
        for el in root.iter():
            el_id = _attr(el, "id")
            if el_id and el_id not in self.ids:
                self.ids[el_id] = el

        # Rig parameters, clamped the way persona_face.js clamps them.
        gaze = self.state.get("gaze") or (0.0, 0.0)
        if isinstance(gaze, dict):
            gx = float(gaze.get("x", 0.0) or 0.0)
            gy = float(gaze.get("y", 0.0) or 0.0)
        else:
            try:
                gx = float(gaze[0])
                gy = float(gaze[1])
            except (TypeError, ValueError, IndexError):
                gx = gy = 0.0
        self.gaze_x = _clamp(gx, -5.0, 5.0)
        self.gaze_y = _clamp(gy, -5.0, 5.0)
        self.gaze_y_norm = self.gaze_y / 5.0
        self.look_down = _clamp(self.gaze_y_norm, 0.0, 1.0)

        self.blink = _clamp(_number(self.state.get("blink"), 0.0), 0.0, 1.0)
        self.lid_droop = _number(self.state.get("lid_droop"), 0.0)
        self.breath = _number(self.state.get("breath"), 0.0)
        self.tilt = _number(self.state.get("tilt"), 0.0)
        self.bob = _number(self.state.get("bob"), 0.0)
        self.sway = _number(self.state.get("sway"), 0.0)
        self.hearing = bool(self.state.get("hearing"))
        self.pupil_scale = _number(self.state.get("pupil"), 1.0) or 1.0
        if self.hearing:
            self.pupil_scale *= 5.8 / 4.5
        self.eye_narrow = _clamp(
            _number(self.state.get("eye_narrow",
                                   self.state.get("narrow")), 0.0), 0.0, 1.0)
        self.eye_narrow_set = ("eye_narrow" in self.state
                               or "narrow" in self.state)
        self.brow_raise = _clamp(_number(self.state.get("brow_raise"), 0.0),
                                 0.0, 1.0)
        self.valence = _clamp(_number(self.state.get("valence"), 0.0), -1.0, 1.0)
        self.furrow = _clamp(_number(self.state.get("furrow"), 0.0), 0.0, 1.0)
        self.brow_dynamic = (self.hearing
                             or "brow_raise" in self.state
                             or "valence" in self.state
                             or "furrow" in self.state)
        self.arms = None
        if "arms" in self.state and self.state.get("arms") is not None:
            self.arms = _clamp(_number(self.state.get("arms"), 0.0), 0.0, 1.0)
        self.arm_wave = _number(self.state.get("arm_wave"), 0.0)
        self.color_temperature = None
        if "color_temperature" in self.state and self.state.get("color_temperature") is not None:
            self.color_temperature = _clamp(
                _number(self.state.get("color_temperature"), 0.0), -1.0, 1.0)
        outfit = self.state.get("outfit")
        self.outfit = str(outfit) if outfit is not None else None
        accessories = self.state.get("accessories")
        if accessories is None:
            self.accessories = None
        elif isinstance(accessories, str):
            self.accessories = set(x.strip() for x in accessories.split(",")
                                   if x.strip())
        else:
            self.accessories = set(str(x) for x in accessories)

        # Mouth: authored by default, or the animated lens.
        mouth_el = self.ids.get("thejawn-mouth")
        if mouth_el is None:
            mouth_el = self.ids.get("thejawn-mouth-rim")
        self.mouth_sx = 1.0
        self.mouth_sy = 1.0
        if mouth_el is not None:
            self.mouth_cx = _number(_attr(mouth_el, "data-cx"), 93.0)
            self.mouth_cy = _number(_attr(mouth_el, "data-cy"), 170.0)
            sx = _number(_attr(mouth_el, "data-mouth-sx"), 1.0)
            sy = _number(_attr(mouth_el, "data-mouth-sy"), 1.0)
            if sx > 0.0:
                self.mouth_sx = sx
            if sy > 0.0:
                self.mouth_sy = sy
        else:
            self.mouth_cx, self.mouth_cy = 93.0, 170.0
        self.mouth_path = None
        mouth_path = self.state.get("mouth_path")
        if mouth_path:
            self.mouth_path = str(mouth_path)
        elif "mouth" in self.state and self.state.get("mouth") is not None:
            mouth = self.state.get("mouth")
            if isinstance(mouth, dict):
                aperture = mouth.get("aperture", 0.0)
                curve = mouth.get("curve", 0.0)
                close = mouth.get("close", 0.0)
            else:
                values = list(mouth)
                aperture = values[0] if len(values) > 0 else 0.0
                curve = values[1] if len(values) > 1 else 0.0
                close = values[2] if len(values) > 2 else 0.0
            self.mouth_path = mouth_lens_path(self.mouth_cx, self.mouth_cy,
                                              aperture, curve, close,
                                              self.mouth_sx, self.mouth_sy)
        elif self.state.get("speaking"):
            raw_speak = self.state.get("speaking")
            if isinstance(raw_speak, (int, float)) and not isinstance(raw_speak, bool):
                amount = _clamp(float(raw_speak), 0.0, 1.0)
            else:
                amount = 1.0
            if amount > 0.0:
                seconds = _number(
                    self.state.get("seconds", self.state.get("time", 0.0)),
                    0.0)
                self.mouth_path = mouth_lens_path(
                    self.mouth_cx, self.mouth_cy,
                    speak_mouth(seconds) * amount, 0.18, 0.0,
                    self.mouth_sx, self.mouth_sy)

        self.rig_transform = (
            "translate(0 %.2f) translate(100 140) rotate(%.2f) scale(%.4f) "
            "translate(-100 -140)"
            % (self.bob + self.look_down * 1.6,
               self.tilt + self.sway,
               1.0 + self.breath * 0.012))
        self.rig_moves = bool(self.breath or self.tilt or self.bob or self.sway
                              or self.look_down)

    # ---- style / dynamic attribute helpers -------------------------------

    def _class_props(self, el):
        if not self.style_map:
            return {}
        props = {}
        for name in str(_attr(el, "class") or "").split():
            rule = self.style_map.get(name)
            if rule:
                props.update(rule)
        return props

    def _element_style(self, el, parent_style):
        style = dict(parent_style)
        for name in _INHERITED_ATTRS:
            value = _attr(el, name)
            if value is not None:
                style[name] = _resolve_vars(value, self.vars)
        for key, value in self._class_props(el).items():
            if key in _INHERITED_ATTRS:
                style[key] = _resolve_vars(value, self.vars)
        props = _parse_style(_attr(el, "style"))
        for key, value in props.items():
            if key in _INHERITED_ATTRS:
                style[key] = _resolve_vars(value, self.vars)
        return style

    def _prop(self, el, name):
        props = _parse_style(_attr(el, "style"))
        if name in props:
            return _resolve_vars(props[name], self.vars)
        class_props = self._class_props(el)
        if name in class_props:
            return _resolve_vars(class_props[name], self.vars)
        value = _attr(el, name)
        if value is not None:
            return _resolve_vars(value, self.vars)
        return None

    def _blur_std(self, el):
        raw = _attr(el, "filter") or ""
        match = _URL_ID_RE.search(raw)
        if not match:
            return 0.0
        target = self.ids.get(match.group(1))
        if target is None:
            return 0.0
        for child in target.iter():
            if _local(child.tag) == "feGaussianBlur":
                nums = _NUM_RE.findall(_attr(child, "stdDeviation") or "")
                if nums:
                    value = float(nums[0])
                    if value > 0.0:
                        return value
        return 0.0

    def _element_opacity(self, el):
        raw = self._prop(el, "opacity")
        if raw is None:
            return 1.0
        return _clamp(_number(raw, 1.0), 0.0, 1.0)

    def _dynamic_opacity(self, el, base):
        el_id = _attr(el, "id")
        if el_id == "thejawn-warm" and self.color_temperature is not None:
            return max(0.0, self.color_temperature) * 0.16
        if el_id == "thejawn-cool" and self.color_temperature is not None:
            return max(0.0, -self.color_temperature) * 0.16
        if el_id == "thejawn-arms" and self.arms is not None:
            # Painted arm layers (data-arm-mode="raster") are part of the
            # standing character and stay visible at rest; vector arms only
            # appear as arms rises.
            if _attr(el, "data-arm-mode") == "raster":
                return 1.0
            return self.arms
        if el_id in ("thejawn-brow-left", "thejawn-brow-right") \
                and "brow_raise" in self.state:
            return 0.5 + 0.5 * self.brow_raise
        return base

    def _dynamic_transform(self, el, authored):
        el_id = _attr(el, "id")
        if el_id == "thejawn-rig":
            return self.rig_transform if self.rig_moves else authored
        if el_id in ("thejawn-pupil-left", "thejawn-pupil-right"):
            # A raster eye carries its own gaze range (data-gaze-range, viewBox
            # units at gaze +-1); the vector pupil keeps +-5 units.
            range_text = (_attr(el, "data-gaze-range") or "").replace(",", " ").split()
            rx_range = _number(range_text[0], 5.0) if range_text else 5.0
            ry_range = _number(range_text[1], 5.0) if len(range_text) > 1 else 5.0
            dx = (self.gaze_x / 5.0) * rx_range
            dy = (self.gaze_y / 5.0) * ry_range
            if dx or dy:
                return "translate(%.2f %.2f)" % (dx, dy)
            return authored
        if el_id in ("thejawn-lid-left", "thejawn-lid-right"):
            # data-lid-travel is how far the lid layer slides to close (34 for
            # the vector lid rect); it rests one full travel above the eye.
            travel = _number(_attr(el, "data-lid-travel"), 34.0)
            if travel <= 0.0:
                travel = 34.0
            lid_y = -travel + self.blink * travel + self.lid_droop * 0.4 * travel
            if self.gaze_y_norm > 0:
                lid_y += self.gaze_y_norm * 0.5 * travel
            return "translate(0 %.2f)" % lid_y
        if el_id in ("thejawn-brow-left", "thejawn-brow-right"):
            if not self.brow_dynamic:
                return authored
            if el_id == "thejawn-brow-left":
                bx = 86.0
                direction = 1.0
            else:
                bx = 104.0
                direction = -1.0
            angle = direction * (self.valence * 5.0 + self.furrow * 14.0)
            lift = -self.brow_raise * 5.0 + self.furrow * 3.0
            if self.hearing:
                lift -= 2.5
            return "translate(0 %.2f) rotate(%.2f %.2f 88)" % (lift, angle, bx)
        if el_id == "thejawn-arms":
            if self.arms is not None:
                return "translate(0 %.2f)" % (-5.0 * self.arms)
            return authored
        if el_id in ("thejawn-arm-left", "thejawn-arm-right"):
            if self.arms is not None or self.arm_wave:
                arms = self.arms or 0.0
                if el_id == "thejawn-arm-left":
                    direction = 1.0
                    default_pivot = "58 166"
                else:
                    direction = -1.0
                    default_pivot = "142 166"
                pivot_text = _attr(el, "data-arm-pivot") or default_pivot
                parts = str(pivot_text).replace(",", " ").split()
                px = _number(parts[0], 58.0 if direction > 0 else 142.0) \
                    if parts else 58.0
                py = _number(parts[1], 166.0) if len(parts) > 1 else 166.0
                open_angle = _number(_attr(el, "data-arm-open"), 145.0)
                if open_angle <= 0:
                    open_angle = 145.0
                angle = (direction * open_angle * arms
                         + direction * self.arm_wave * 22.0)
                return "rotate(%.2f %.2f %.2f)" % (angle, px, py)
            return authored
        return authored

    def _elem_d(self, el):
        if _attr(el, "id") in _MOUTH_IDS and self.mouth_path:
            return self.mouth_path
        return _attr(el, "d")

    def _elem_r(self, el):
        base = _number(_attr(el, "r"), 4.5)
        if _attr(el, "id") in ("thejawn-pupil-dot-left",
                               "thejawn-pupil-dot-right"):
            if self.pupil_scale != 1.0:
                return base * self.pupil_scale
        return base

    def _elem_ry(self, el, base):
        if _attr(el, "id") in ("thejawn-sclera-left", "thejawn-sclera-right",
                               "thejawn-sclera-outline-left",
                               "thejawn-sclera-outline-right"):
            if self.eye_narrow_set:
                return 11.0 * (1.0 - 0.42 * self.eye_narrow)
        return base

    # ---- geometry of one shape -------------------------------------------

    def _shape_ops(self, el, style=None):
        tag = _local(el.tag)
        if tag == "path":
            d = self._elem_d(el)
            return parse_path(d) if d else []
        if tag == "ellipse":
            return _ellipse_ops(_number(_attr(el, "cx")),
                                _number(_attr(el, "cy")),
                                _number(_attr(el, "rx")),
                                self._elem_ry(el, _number(_attr(el, "ry"))))
        if tag == "circle":
            r = self._elem_r(el)
            return _ellipse_ops(_number(_attr(el, "cx")),
                                _number(_attr(el, "cy")), r, r)
        if tag == "rect":
            x = _number(_attr(el, "x"))
            y = _number(_attr(el, "y"))
            w = _number(_attr(el, "width"))
            h = _number(_attr(el, "height"))
            rx_attr = _attr(el, "rx")
            ry_attr = _attr(el, "ry")
            rx = _number(rx_attr) if rx_attr is not None else None
            ry = _number(ry_attr) if ry_attr is not None else None
            if rx is None and ry is None:
                rx = ry = 0.0
            elif rx is None:
                rx = ry
            elif ry is None:
                ry = rx
            return _rect_ops(x, y, w, h, rx or 0.0, ry or 0.0)
        if tag == "line":
            return [("M", _number(_attr(el, "x1")), _number(_attr(el, "y1"))),
                    ("L", _number(_attr(el, "x2")), _number(_attr(el, "y2")))]
        if tag in ("polyline", "polygon"):
            nums = [float(v) for v in _NUM_RE.findall(_attr(el, "points") or "")]
            if len(nums) < 4:
                return []
            ops = [("M", nums[0], nums[1])]
            for i in range(2, len(nums) - 1, 2):
                ops.append(("L", nums[i], nums[i + 1]))
            if tag == "polygon":
                ops.append(("Z",))
            return ops
        return []

    # ---- clip paths -------------------------------------------------------

    def _trace_clip_child(self, ctx, el, depth=0):
        if depth > 30:
            return
        tag = _local(el.tag)
        if tag in ("defs", "title", "desc", "metadata"):
            return
        ctx.save()
        _apply_transform(ctx, _attr(el, "transform"))
        if tag == "use":
            href = _href(el)
            target = self.ids.get(href)
            if target is not None and target is not el:
                tx = _number(_attr(el, "x"))
                ty = _number(_attr(el, "y"))
                if tx or ty:
                    ctx.translate(tx, ty)
                self._trace_clip_child(ctx, target, depth + 1)
        elif tag in ("g", "a", "switch", "svg"):
            for child in el:
                self._trace_clip_child(ctx, child, depth + 1)
        elif tag in ("path", "ellipse", "circle", "rect", "line",
                     "polyline", "polygon"):
            _emit_ops(ctx, self._shape_ops(el))
        ctx.restore()

    def _apply_clip(self, ctx, clip_id, style):
        clip_el = self.ids.get(clip_id)
        if clip_el is None:
            return
        ctx.new_path()
        for child in clip_el:
            self._trace_clip_child(ctx, child)
        rule = style.get("clip-rule") or style.get("fill-rule") or "nonzero"
        for child in clip_el:
            cr = self._prop(child, "clip-rule") or _attr(clip_el, "clip-rule")
            if cr:
                rule = cr
                break
        if str(rule).strip().lower() == "evenodd":
            ctx.set_fill_rule(cairo.FILL_RULE_EVEN_ODD)
        else:
            ctx.set_fill_rule(cairo.FILL_RULE_WINDING)
        ctx.clip()

    # ---- masks ------------------------------------------------------------

    def _mask_pattern(self, mask_id, base_style):
        cached = self._mask_cache.get(mask_id)
        if cached is not None:
            return cached
        mask_el = self.ids.get(mask_id)
        if mask_el is None:
            return None
        units = str(_attr(mask_el, "maskUnits", "objectBoundingBox")).strip()
        if units == "userSpaceOnUse":
            mx = _number(_attr(mask_el, "x"), 0.0)
            my = _number(_attr(mask_el, "y"), 0.0)
            mw = _number(_attr(mask_el, "width"), self.view_w)
            mh = _number(_attr(mask_el, "height"), self.view_h)
        else:
            # No bbox computed for the mask region; use the viewBox rect.
            mx, my = 0.0, 0.0
            mw, mh = self.view_w, self.view_h
        if mw <= 0 or mh <= 0:
            return None
        scale = max(1.0, min(4.0, self.scale))
        pw = max(1, int(math.ceil(mw * scale)))
        ph = max(1, int(math.ceil(mh * scale)))
        mask_surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, pw, ph)
        mctx = cairo.Context(mask_surface)
        mctx.set_source_rgba(0, 0, 0, 0)
        mctx.set_operator(cairo.OPERATOR_SOURCE)
        mctx.paint()
        mctx.set_operator(cairo.OPERATOR_OVER)
        mctx.scale(scale, scale)
        mctx.translate(-mx, -my)
        base = self._element_style(mask_el, base_style)
        for child in mask_el:
            self._render_element(mctx, child, base, 0)
        mask_surface.flush()

        src = mask_surface.get_data()
        src_stride = mask_surface.get_stride()
        a8_stride = cairo.ImageSurface.format_stride_for_width(cairo.FORMAT_A8, pw)
        data = bytearray(a8_stride * ph)
        for y in range(ph):
            row = y * src_stride
            out = y * a8_stride
            for x in range(pw):
                i = row + x * 4
                # ARGB32 is premultiplied BGRA on little-endian: RGB are
                # already weighted by alpha, so luminance is the mask alpha.
                lum = (0.0722 * src[i] + 0.7152 * src[i + 1]
                       + 0.2126 * src[i + 2])
                if lum > 255.0:
                    lum = 255.0
                data[out + x] = int(lum + 0.5)
        a8 = cairo.ImageSurface.create_for_data(
            data, cairo.FORMAT_A8, pw, ph, a8_stride)
        pattern = cairo.SurfacePattern(a8)
        pattern.set_extend(cairo.EXTEND_NONE)
        pattern.set_filter(cairo.FILTER_BILINEAR)
        # Map current user space (mask region user units) to A8 pixels.
        pattern.set_matrix(cairo.Matrix(
            scale, 0.0, 0.0, scale, -mx * scale, -my * scale))
        self._keepalive.append((a8, pattern, data))
        self._mask_cache[mask_id] = pattern
        return pattern

    def _paint_masked(self, ctx, mask_id, style, draw_fn):
        pattern = self._mask_pattern(mask_id, style)
        if pattern is None:
            draw_fn()
            return
        ctx.push_group()
        draw_fn()
        ctx.pop_group_to_source()
        ctx.mask(pattern)

    # ---- gradients and paints --------------------------------------------

    def _gradient_attr(self, el, name, default=None, depth=0):
        value = _attr(el, name)
        if value is not None:
            return value
        if depth < 5:
            href = _href(el)
            if href and href in self.ids:
                return self._gradient_attr(self.ids[href], name, default,
                                           depth + 1)
        return default

    def _gradient_stops(self, el, opacity, depth=0):
        stops = []
        for child in el:
            if _local(child.tag) != "stop":
                continue
            props = {}
            for name in ("stop-color", "stop-opacity"):
                value = _attr(child, name)
                if value is not None:
                    props[name] = value
            props.update(_parse_style(_attr(child, "style")))
            offset_text = _attr(child, "offset", "0").strip()
            if offset_text.endswith("%"):
                offset = _number(offset_text[:-1], 0.0) / 100.0
            else:
                offset = _number(offset_text, 0.0)
            offset = _clamp(offset, 0.0, 1.0)
            color = _parse_color(props.get("stop-color", "black"), self.vars)
            if color is None:
                color = (0.0, 0.0, 0.0, 1.0)
            stop_opacity = _clamp(_number(props.get("stop-opacity"), 1.0),
                                  0.0, 1.0)
            alpha = color[3] * stop_opacity * opacity
            stops.append((offset, color[0], color[1], color[2], alpha))
        if not stops and depth < 5:
            href = _href(el)
            if href and href in self.ids:
                return self._gradient_stops(self.ids[href], opacity, depth + 1)
        stops.sort(key=lambda item: item[0])
        return stops

    def _gradient_pattern(self, grad_id, bbox, opacity):
        el = self.ids.get(grad_id)
        if el is None:
            return None
        tag = _local(el.tag)
        if tag not in ("linearGradient", "radialGradient"):
            return None
        stops = self._gradient_stops(el, opacity)
        if not stops:
            return None
        if len(stops) == 1:
            first = stops[0]
            stops.append((1.0, first[1], first[2], first[3], first[4]))
        units = str(self._gradient_attr(el, "gradientUnits",
                                        "objectBoundingBox")).strip()
        matrix = None
        if units == "userSpaceOnUse":
            def coord(name, default):
                return _number(self._gradient_attr(el, name, default), default)
        else:
            if bbox is None:
                bbox = (0.0, 0.0, 1.0, 1.0)
            bx, by, bw, bh = bbox
            if bw == 0 or bh == 0:
                bx, by = (bx or 0.0), (by or 0.0)
                bw = bw if bw else 1.0
                bh = bh if bh else 1.0
            matrix = cairo.Matrix(1.0 / bw, 0.0, 0.0, 1.0 / bh,
                                  -bx / bw, -by / bh)

            def coord(name, default):
                raw = self._gradient_attr(el, name, default)
                text = str(raw).strip()
                if text.endswith("%"):
                    return _number(text[:-1], 0.0) / 100.0
                return _number(text, _number(default, 0.0))
        if tag == "linearGradient":
            x1 = coord("x1", "0")
            y1 = coord("y1", "0")
            x2 = coord("x2", "1")
            y2 = coord("y2", "0")
            pattern = cairo.LinearGradient(x1, y1, x2, y2)
        else:
            cx = coord("cx", "0.5")
            cy = coord("cy", "0.5")
            r = coord("r", "0.5")
            fx = coord("fx", cx)
            fy = coord("fy", cy)
            if r <= 0:
                return None
            pattern = cairo.RadialGradient(fx, fy, 0.0, cx, cy, r)
        if matrix is not None:
            pattern.set_matrix(matrix)
        pattern.set_extend(cairo.EXTEND_PAD)
        for offset, red, green, blue, alpha in stops:
            pattern.add_color_stop_rgba(offset, red, green, blue, alpha)
        return pattern

    def _paint_spec(self, value):
        text = _resolve_vars(value, self.vars)
        if not text:
            return ("none", None, None)
        low = text.strip()
        if low.lower() in ("none", "transparent", ""):
            return ("none", None, None)
        match = _URL_ID_RE.search(low)
        if match:
            fallback = (low[match.end():] or "").strip() or None
            return ("url", match.group(1), fallback)
        color = _parse_color(low, self.vars)
        if color is None:
            return ("none", None, None)
        return ("color", color, None)

    def _set_paint(self, ctx, spec, bbox, opacity):
        kind, value, fallback = spec
        if kind == "none":
            return False
        if kind == "color":
            r, g, b, a = value
            ctx.set_source_rgba(r, g, b, a * opacity)
            return True
        pattern = self._gradient_pattern(value, bbox, opacity)
        if pattern is None and fallback:
            color = _parse_color(fallback, self.vars)
            if color is not None:
                r, g, b, a = color
                ctx.set_source_rgba(r, g, b, a * opacity)
                return True
        if pattern is None:
            return False
        ctx.set_source(pattern)
        return True

    # ---- drawing ----------------------------------------------------------

    def _draw_shape(self, ctx, el, style):
        ops = self._shape_ops(el, style)
        if not ops:
            return
        fill = self._paint_spec(style.get("fill", "#000000"))
        blur_std = self._blur_std(el) if fill[0] == "color" else 0.0
        if fill[0] != "none":
            fill_opacity = _clamp(_number(style.get("fill-opacity"), 1.0),
                                  0.0, 1.0)
            if fill_opacity > 0:
                if blur_std > 0.0 and _local(el.tag) == "circle":
                    # A soft glow circle: a radial falloff approximates the
                    # SVG feGaussianBlur without a pixel filter pass.
                    cx = _number(_attr(el, "cx"))
                    cy = _number(_attr(el, "cy"))
                    r = abs(_number(_attr(el, "r")))
                    if r > 0.0:
                        rr = r + blur_std * 2.5
                        red, green, blue, alpha = fill[1]
                        pattern = cairo.RadialGradient(0.0, 0.0, 0.0,
                                                       0.0, 0.0, rr)
                        a = alpha * fill_opacity
                        pattern.add_color_stop_rgba(0.0, red, green, blue, a)
                        pattern.add_color_stop_rgba(r / rr, red, green, blue, a)
                        pattern.add_color_stop_rgba(1.0, red, green, blue, 0.0)
                        ctx.save()
                        ctx.translate(cx, cy)
                        ctx.new_path()
                        ctx.arc(0.0, 0.0, rr, 0.0, math.pi * 2.0)
                        ctx.set_source(pattern)
                        ctx.fill()
                        ctx.restore()
                    fill = ("none", None, None)
                if fill[0] != "none":
                    bbox = _ops_bbox(ops) if fill[0] == "url" else None
                    ctx.new_path()
                    _emit_ops(ctx, ops)
                    if self._set_paint(ctx, fill, bbox, fill_opacity):
                        rule = str(style.get("fill-rule", "nonzero")).strip().lower()
                        ctx.set_fill_rule(cairo.FILL_RULE_EVEN_ODD
                                          if rule == "evenodd"
                                          else cairo.FILL_RULE_WINDING)
                        ctx.fill()
        stroke = self._paint_spec(style.get("stroke", "none"))
        if stroke[0] != "none":
            width = _number(style.get("stroke-width"), 1.0)
            stroke_opacity = _clamp(
                _number(style.get("stroke-opacity"), 1.0), 0.0, 1.0)
            if width > 0 and stroke_opacity > 0:
                bbox = _ops_bbox(ops) if stroke[0] == "url" else None
                ctx.new_path()
                _emit_ops(ctx, ops)
                if self._set_paint(ctx, stroke, bbox, stroke_opacity):
                    ctx.set_line_width(width)
                    cap = str(style.get("stroke-linecap", "butt")).strip().lower()
                    ctx.set_line_cap({
                        "round": cairo.LINE_CAP_ROUND,
                        "square": cairo.LINE_CAP_SQUARE,
                    }.get(cap, cairo.LINE_CAP_BUTT))
                    join = str(style.get("stroke-linejoin",
                                         "miter")).strip().lower()
                    ctx.set_line_join({
                        "round": cairo.LINE_JOIN_ROUND,
                        "bevel": cairo.LINE_JOIN_BEVEL,
                    }.get(join, cairo.LINE_JOIN_MITER))
                    ctx.set_miter_limit(_number(style.get("stroke-miterlimit"),
                                                4.0))
                    dash_text = str(style.get("stroke-dasharray",
                                              "none")).strip().lower()
                    if dash_text and dash_text != "none":
                        dash = [float(v) for v in _NUM_RE.findall(dash_text)]
                        dash = [v for v in dash if v >= 0]
                        if dash and any(v > 0 for v in dash):
                            if len(dash) % 2:
                                dash = dash + dash
                            offset = _number(style.get("stroke-dashoffset"), 0.0)
                            ctx.set_dash(dash, offset)
                        else:
                            ctx.set_dash([])
                    else:
                        ctx.set_dash([])
                    ctx.stroke()

    def _draw_raw(self, ctx, el, style, tag, depth):
        if tag in ("g", "a", "switch", "svg"):
            for child in el:
                self._render_element(ctx, child, style, depth + 1)
        elif tag == "use":
            href = _href(el)
            target = self.ids.get(href)
            if target is not None and target is not el:
                self._render_element(ctx, target, style, depth + 1)
        elif tag in ("path", "ellipse", "circle", "rect", "line",
                     "polyline", "polygon"):
            self._draw_shape(ctx, el, style)
        elif tag == "text":
            self._draw_text(ctx, el, style)
        elif tag == "image":
            self._draw_image(ctx, el, style)

    def _draw_text(self, ctx, el, style):
        text = "".join(el.itertext())
        if not text.strip():
            return
        fill = self._paint_spec(style.get("fill", "#000000"))
        if fill[0] == "none":
            return
        size = _number(self._prop(el, "font-size"), 9.0)
        if size <= 0.0:
            return
        weight = str(self._prop(el, "font-weight") or "normal").strip().lower()
        bold = weight in ("bold", "bolder") or (
            weight.isdigit() and int(weight) >= 600)
        family = str(self._prop(el, "font-family") or "sans-serif").strip().strip("\"'")
        if not family:
            family = "sans-serif"
        ctx.save()
        try:
            ctx.select_font_face(
                family, cairo.FONT_SLANT_NORMAL,
                cairo.FONT_WEIGHT_BOLD if bold else cairo.FONT_WEIGHT_NORMAL)
            ctx.set_font_size(size)
            x = _number(_attr(el, "x"))
            y = _number(_attr(el, "y"))
            anchor = str(self._prop(el, "text-anchor") or "start").strip().lower()
            if anchor in ("middle", "end"):
                advance = ctx.text_extents(text).x_advance
                if anchor == "middle":
                    x -= advance / 2.0
                else:
                    x -= advance
            fill_opacity = _clamp(_number(style.get("fill-opacity"), 1.0),
                                  0.0, 1.0)
            if self._set_paint(ctx, fill, None, fill_opacity):
                ctx.move_to(x, y)
                ctx.show_text(text)
        finally:
            ctx.restore()

    # ---- raster layers -----------------------------------------------------

    def _image_surface(self, href):
        href = (href or "").strip()
        if not href:
            return None
        if href in self._image_cache:
            return self._image_cache[href]
        surface = None
        try:
            if href.startswith("data:"):
                head, _, payload = href.partition(",")
                if ";base64" in head:
                    surface = cairo.ImageSurface.create_from_png(
                        io.BytesIO(base64.b64decode(payload)))
            else:
                path = href[7:] if href.startswith("file://") else href
                if self.asset_root and path.startswith("/"):
                    # A web-root href (/images/...) resolves under asset_root.
                    path = os.path.join(self.asset_root, path.lstrip("/"))
                elif not os.path.isabs(path):
                    path = os.path.join(self.asset_root, path.lstrip("/"))
                surface = cairo.ImageSurface.create_from_png(path)
        except Exception:
            surface = None
        self._image_cache[href] = surface
        return surface

    def _draw_image(self, ctx, el, style):
        """Paint an <image> layer (a raster character's painted art).

        href is read whole (not through _href, which strips use-fragment
        '#'). The bitmap stretches into the x/y/width/height box, the same
        box persona_canvas.js draws with drawImage; when both are omitted the
        bitmap keeps its pixel size. Clips, masks, opacity and transforms are
        applied by _render_element around this call.
        """
        href = _attr(el, "href")
        if href is None:
            href = el.attrib.get(_XLINK_HREF)
        surface = self._image_surface(href or "")
        if surface is None:
            return
        iw = surface.get_width()
        ih = surface.get_height()
        if iw <= 0 or ih <= 0:
            return
        w_attr = _attr(el, "width")
        h_attr = _attr(el, "height")
        w = _number(w_attr, iw) if w_attr is not None else iw
        h = _number(h_attr, ih) if h_attr is not None else ih
        if w <= 0 or h <= 0:
            return
        x = _number(_attr(el, "x"))
        y = _number(_attr(el, "y"))
        ctx.save()
        try:
            ctx.translate(x, y)
            ctx.scale(w / iw, h / ih)
            ctx.set_source_surface(surface, 0, 0)
            pattern = ctx.get_source()
            pattern.set_filter(cairo.FILTER_GOOD)
            ctx.paint()
        finally:
            ctx.restore()

    def _render_element(self, ctx, el, parent_style, depth=0):
        if depth > 40:
            return
        tag = _local(el.tag)
        if tag in _SKIP_TAGS or not tag:
            return
        style = self._element_style(el, parent_style)
        display = self._prop(el, "display")

        if tag == "g":
            outfit_name = _attr(el, "data-outfit")
            if outfit_name is not None and self.outfit is not None:
                if outfit_name != self.outfit:
                    return
                display = "inline"
            accessory = _attr(el, "data-accessory")
            if accessory is not None and self.accessories is not None:
                if accessory not in self.accessories:
                    return
                display = "inline"

        if str(display or "inline").strip().lower() == "none":
            return
        visibility = str(style.get("visibility", "visible")).strip().lower()
        if visibility in ("hidden", "collapse"):
            # Children may override visibility, but the template only uses
            # hidden groups; treat it as hidden.
            return

        opacity = self._dynamic_opacity(el, self._element_opacity(el))
        if opacity <= 0.0:
            return
        transform = self._dynamic_transform(el, _attr(el, "transform"))

        ctx.save()
        try:
            _apply_transform(ctx, transform)
            if tag == "use":
                tx = _number(_attr(el, "x"))
                ty = _number(_attr(el, "y"))
                if tx or ty:
                    ctx.translate(tx, ty)
            clip_value = self._prop(el, "clip-path")
            if clip_value:
                match = _URL_ID_RE.search(clip_value)
                if match:
                    self._apply_clip(ctx, match.group(1), style)
            mask_value = self._prop(el, "mask")
            mask_id = None
            if mask_value:
                match = _URL_ID_RE.search(mask_value)
                if match:
                    mask_id = match.group(1)
            if opacity < 1.0:
                ctx.push_group()
            if mask_id:
                self._paint_masked(ctx, mask_id, style,
                                   lambda: self._draw_raw(ctx, el, style, tag, depth))
            else:
                self._draw_raw(ctx, el, style, tag, depth)
            if opacity < 1.0:
                ctx.pop_group_to_source()
                ctx.paint_with_alpha(opacity)
        finally:
            ctx.restore()

    # ---- root -------------------------------------------------------------

    def render(self, ctx, width, height):
        view_box = _NUM_RE.findall(_attr(self.root, "viewBox") or "")
        if len(view_box) >= 4:
            vx, vy, vw, vh = (float(v) for v in view_box[:4])
        else:
            vx, vy, vw, vh = 0.0, 0.0, VIEW_W, VIEW_H
        if vw <= 0 or vh <= 0:
            vx, vy, vw, vh = 0.0, 0.0, VIEW_W, VIEW_H
        self.view_w = vw
        self.view_h = vh
        preserve = str(_attr(self.root, "preserveAspectRatio")
                       or "xMidYMid meet").split()
        if preserve and preserve[0] == "defer":
            preserve = preserve[1:]
        align = preserve[0] if preserve else "xMidYMid"
        fit = preserve[1] if len(preserve) > 1 else "meet"
        sx = width / vw
        sy = height / vh
        if align == "none":
            ox = oy = 0.0
            self.scale = min(sx, sy)
        else:
            scale = max(sx, sy) if fit == "slice" else min(sx, sy)
            self.scale = scale
            fx = 0.5
            fy = 0.5
            if align.startswith("xMin"):
                fx = 0.0
            elif align.startswith("xMax"):
                fx = 1.0
            if align.endswith("YMin"):
                fy = 0.0
            elif align.endswith("YMax"):
                fy = 1.0
            ox = (width - vw * scale) * fx
            oy = (height - vh * scale) * fy
            sx = sy = scale
        ctx.save()
        try:
            ctx.translate(ox, oy)
            ctx.scale(sx, sy)
            ctx.translate(-vx, -vy)
            ctx.new_path()
            ctx.rectangle(vx, vy, vw, vh)
            ctx.clip()
            base_style = self._element_style(self.root, _DEFAULT_STYLE)
            for child in self.root:
                self._render_element(ctx, child, base_style, 0)
        finally:
            ctx.restore()


def render_surface(svg_text, state=None, width=FACE_W, height=FACE_H):
    """Render persona-face SVG text to a new ARGB32 cairo ImageSurface.

    Raises ValueError when the SVG cannot be parsed or is not an SVG document.
    """
    if isinstance(svg_text, (bytes, bytearray)):
        svg_text = bytes(svg_text).decode("utf-8", "replace")
    text = str(svg_text or "")
    if not text.strip():
        raise ValueError("empty SVG")
    try:
        root = ET.fromstring(text)
    except ET.ParseError as exc:
        raise ValueError("invalid SVG XML: %s" % exc) from exc
    if _local(root.tag) != "svg":
        raise ValueError("root element is <%s>, not <svg>" % _local(root.tag))
    width = int(width)
    height = int(height)
    if width <= 0 or height <= 0:
        raise ValueError("surface size must be positive")
    renderer = _Renderer(root, state or {})
    surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, width, height)
    ctx = cairo.Context(surface)
    ctx.set_source_rgba(0, 0, 0, 0)
    ctx.set_operator(cairo.OPERATOR_CLEAR)
    ctx.paint()
    ctx.set_operator(cairo.OPERATOR_OVER)
    renderer.render(ctx, width, height)
    surface.flush()
    return surface


def surface_to_png(surface, path):
    surface.flush()
    surface.write_to_png(str(path))
    return path


def _parse_pair(text, count=2, default=0.0):
    parts = [p.strip() for p in str(text or "").replace(";", ",").split(",")]
    values = []
    for part in parts:
        if not part:
            continue
        values.append(float(part))
    while len(values) < count:
        values.append(default)
    return values[:count]


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Render a persona face SVG with the native cairo rig.")
    parser.add_argument("svg", help="SVG file, or - for stdin")
    parser.add_argument("--out", default="/tmp/opencode/face.png",
                        help="output PNG path")
    parser.add_argument("--width", type=int, default=400)
    parser.add_argument("--height", type=int, default=480)
    parser.add_argument("--outfit", default=None)
    parser.add_argument("--blink", type=float, default=0.0)
    parser.add_argument("--gaze", default=None, help="dx,dy in viewBox units")
    parser.add_argument("--mouth", default=None,
                        help="aperture,curve,close (0..1, -1..1, 0..1)")
    parser.add_argument("--mouth-path", default=None)
    parser.add_argument("--speaking", action="store_true",
                        help="flap the mouth as if speaking")
    parser.add_argument("--seconds", type=float, default=0.0,
                        help="speaking-mouth clock in seconds")
    parser.add_argument("--breath", type=float, default=0.0)
    parser.add_argument("--tilt", type=float, default=0.0)
    parser.add_argument("--bob", type=float, default=0.0)
    parser.add_argument("--sway", type=float, default=0.0)
    parser.add_argument("--hearing", action="store_true")
    parser.add_argument("--temperature", type=float, default=None)
    args = parser.parse_args(argv)
    if args.svg == "-":
        text = sys.stdin.read()
    else:
        with open(args.svg, "r", encoding="utf-8") as handle:
            text = handle.read()
    state = {
        "outfit": args.outfit,
        "blink": args.blink,
        "breath": args.breath,
        "tilt": args.tilt,
        "bob": args.bob,
        "sway": args.sway,
        "hearing": args.hearing,
        "seconds": args.seconds,
    }
    if args.speaking:
        state["speaking"] = True
    if args.gaze is not None:
        state["gaze"] = tuple(_parse_pair(args.gaze, 2))
    if args.mouth is not None:
        state["mouth"] = tuple(_parse_pair(args.mouth, 3))
    if args.mouth_path is not None:
        state["mouth_path"] = args.mouth_path
    if args.temperature is not None:
        state["color_temperature"] = args.temperature
    surface = render_surface(text, state, args.width, args.height)
    surface_to_png(surface, args.out)
    print(args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
