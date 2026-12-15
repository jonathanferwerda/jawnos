"""Native cairo renderer for the Health app's parametric body figure.

This is the desktop/cairo counterpart to the browser's health_canvas.js: the
body is generated as the same SVG art group (styles carried by the Health
stylesheet classes, mapped through ``face_cairo``'s style_map) and painted
with pycairo, needing no GTK, librsvg or display.

Public API
----------

``figure_svg(profile=None, view="front", clothing=None, glow=None, markers=None, gaze=None)``
    Build the SVG text for the whole-body figure: the same geometry, hair,
    limbs, clothing and zone glow/marker placement as health.js's
    healthFigure/healthDrawFigure.

``render_surface(profile=None, state=None, width=220, height=460)``
    Paint the figure onto a new ARGB32 cairo ImageSurface. ``state`` accepts:

    ``view="front"|"back"``
    ``clothing=["sweater", ...]`` (also ``profile["clothing"]``)
    ``glow=[{"zone": "head", "kind": "pain", "severity": 0.8}, ...]``
    ``markers=[{"zone": "head", "count": 1}, ...]``
    ``gaze={"x": -1..1, "y": -1..1}`` aims the cartoon eyes (also ``look``)
    ``svg="<svg ...>"`` paints a supplied Health detail/close-up SVG
    instead of the whole body (still with the Health class style map).

``style_map()`` exposes the Health CSS class declarations for other callers.
"""

import math

from . import face_cairo

VIEW_W = 220
VIEW_H = 460

# The health_figure/health_* CSS declarations from templates/apps/health.html.ep.
HEALTH_STYLE_MAP = {
    "health_figure": (
        "fill:#ffe3c2;stroke:#2a3a33;stroke-width:3.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_hair": "stroke:#2a3a33;stroke-width:2.2;stroke-linejoin:round",
    "health_hair_glint": (
        "fill:none;stroke:rgba(255,255,255,0.45);stroke-width:1.8;"
        "stroke-linecap:round"
    ),
    "health_cheek": "fill:#ff9d8a;opacity:0.6;stroke:none",
    "health_eye_white": "fill:#ffffff;stroke:#2a3a33;stroke-width:1.8",
    "health_eye_iris": "fill:#6f93a8;stroke:#2a3a33;stroke-width:1.2",
    "health_eye_pupil": "fill:#17201d;stroke:none",
    "health_eye_glint": "fill:#ffffff;stroke:none",
    "health_brow": (
        "fill:none;stroke:#2a3a33;stroke-width:2.2;stroke-linecap:round"
    ),
    "health_mouth": (
        "fill:none;stroke:#2a3a33;stroke-width:2.2;stroke-linecap:round"
    ),
    "health_shadow": "fill:rgba(42,58,51,0.12);stroke:none",
    "health_feature": "fill:#2a3a33;stroke:none",
    "health_feature_line": (
        "fill:none;stroke:#2a3a33;stroke-width:1.8;opacity:0.8"
    ),
    "health_wear": (
        "fill:rgba(84,132,170,0.42);stroke:#33526b;stroke-width:2"
    ),
    "health_marker": (
        "fill:none;stroke:#1f5f8b;stroke-width:2;stroke-dasharray:4 3"
    ),
    "health_marker_count": (
        "fill:#1f5f8b;font-size:9px;font-weight:bold;text-anchor:middle"
    ),
    "health_nail": "fill:#ffe9df;stroke:#c99a86;stroke-width:1.2",
    "health_glow": "",
}

# The ailment colours from public/js/manager/health.js (healthKind).
KIND_COLORS = {
    "pain": "#e23b3b", "headache": "#d7263d", "sore_throat": "#e08a1e",
    "cold": "#3b8fe2", "flu": "#2f9e8f", "fever": "#c8102e",
    "swelling": "#f4a261", "numbness": "#6c7a89", "stiffness": "#8d6e63",
    "fatigue": "#7e6bb5", "anxiety": "#8a5bd6", "low_mood": "#4a5f9e",
    "joy": "#e0b81e", "itch": "#d98c1f", "rash": "#d95f59",
    "lesion": "#8a5a2b", "weakness": "#7a8a99", "sensory": "#2f9e8f",
    "sick": "#6a9e3b", "breath": "#2b7fb8", "heart": "#c0447a",
}


def _clamp(n, lo, hi):
    return max(lo, min(hi, n))


def _f(value):
    if isinstance(value, int):
        return str(value)
    value = float(value)
    if value == int(value):
        return str(int(value))
    return ("%.3f" % value).rstrip("0").rstrip(".")


def _num(profile, key, default=0.0):
    try:
        value = profile.get(key)
        if value is None or value == "":
            return default
        return float(value)
    except (TypeError, ValueError, AttributeError):
        return default


def health_geom(profile):
    p = profile or {}
    h = _num(p, "height_cm", 175.0) or 175.0
    w = _num(p, "weight_kg", 75.0) or 75.0
    age = _num(p, "age", 40.0) or 40.0
    sex = p.get("sex") or "neutral"
    bmi = w / ((h / 100.0) ** 2)
    build = _clamp(bmi / 22.0, 0.8, 1.5)
    cx = 110.0
    prop_h = _clamp(h / 175.0, 0.8, 1.18)
    head_scale = _clamp(1.0 + (1.0 - prop_h) * 0.45, 0.93, 1.1)
    stoop = 3.0 if age >= 68 else (1.5 if age >= 60 else 0.0)
    # Cartoon proportions: a rounder head on the same chin line, so the
    # shoulders, limbs and zone anchors stay where they were. It is only
    # slightly wider than tall, and the shoulder floor below keeps the head
    # from outgrowing the body on a short, narrow-shouldered profile.
    head_ry = (21.0 + (1.0 if age > 60 else 0.0)) * head_scale
    head_rx = (22.5 + (1.0 if age > 60 else 0.0)) * head_scale
    head_cy = 47.0 + stoop
    chin_y = head_cy + head_ry + 2.0
    neck_top = chin_y - 4.0
    shoulder_y = chin_y + 14.0 + stoop * 0.6
    chest_y = shoulder_y + 42.0
    waist_y = shoulder_y + 106.0
    hip_y = shoulder_y + 142.0
    pelvis_y = hip_y - 8.0
    scale = 402.0 / h
    shoulder_width = _num(p, "shoulders_cm", 0.0)
    if shoulder_width > 70.0:
        shoulder_width /= math.pi
    hip_width = _num(p, "hips_cm", 0.0)
    if hip_width > 70.0:
        hip_width /= math.pi
    pant_length = _num(p, "pant_length_cm", 0.0)
    if pant_length:
        leg_length = _clamp(pant_length * scale, 150.0, 220.0)
    else:
        leg_length = _clamp(402.0 * (0.485 + 0.09 * (prop_h - 1.0)),
                            165.0, 208.0)
    if shoulder_width:
        shoulder_half = _clamp((shoulder_width / 2.0) * scale, 20.0, 46.0)
    else:
        shoulder_half = (27.0 + (build - 1.0) * 10.0
                         + (4.0 if sex == "male" else (-2.0 if sex == "female" else 0.0)))
    # Keep the cartoon head narrower than the shoulders even for a short,
    # slight or narrowly measured profile.
    shoulder_half = max(shoulder_half, head_rx * 1.05)
    chest_half = shoulder_half * 0.9
    waist_half = (16.0 + (build - 1.0) * 8.0) * (0.9 if sex == "female" else 1.0)
    belly = _clamp((build - 1.0) * 10.0, -2.0, 11.0)
    hair_color = ("#b9b9b4" if age >= 62 else
                  ("#8d7a66" if age >= 52 else "#7a4a28"))
    if hip_width:
        hip_half = _clamp((hip_width / 2.0) * scale, 18.0, 42.0)
    else:
        hip_half = 21.0 + (build - 1.0) * 10.0 + (4.0 if sex == "female" else 0.0)
    upper_arm_w = 7.5 + (build - 1.0) * 3.0
    fore_arm_w = 6.0 + (build - 1.0) * 2.4
    thigh_w = 11.0 + (build - 1.0) * 4.0
    shin_w = 8.0 + (build - 1.0) * 3.0
    elbow_y = shoulder_y + 68.0
    wrist_y = elbow_y + 66.0
    hand_y = wrist_y + 13.0
    elbow_dx = shoulder_half + 11.0
    wrist_dx = shoulder_half + 14.0
    hand_dx = shoulder_half + 16.0
    knee_y = hip_y + leg_length * 0.58
    ankle_y = hip_y + leg_length
    foot_y = ankle_y + 8.0
    hip_dx = hip_half * 0.62
    knee_dx = hip_dx + 1.0
    ankle_dx = hip_dx + 0.5
    return {
        "cx": cx, "headRx": head_rx, "headRy": head_ry, "headCy": head_cy,
        "chinY": chin_y, "neckTop": neck_top, "shoulderY": shoulder_y,
        "chestY": chest_y, "waistY": waist_y, "hipY": hip_y,
        "pelvisY": pelvis_y, "shoulderHalf": shoulder_half,
        "chestHalf": chest_half, "waistHalf": waist_half,
        "hipHalf": hip_half, "belly": belly, "hairColor": hair_color,
        "sex": sex, "upperArmW": upper_arm_w, "foreArmW": fore_arm_w,
        "thighW": thigh_w, "shinW": shin_w, "elbowY": elbow_y,
        "wristY": wrist_y, "handY": hand_y, "elbowDx": elbow_dx,
        "wristDx": wrist_dx, "handDx": hand_dx, "kneeY": knee_y,
        "ankleY": ankle_y, "footY": foot_y, "hipDx": hip_dx,
        "kneeDx": knee_dx, "ankleDx": ankle_dx,
    }


def health_zone_anchors(g, view):
    c = g["cx"]
    a = {}

    def pair(zone, lx, cy, rx, ry):
        a[zone + "_left"] = {"cx": lx, "cy": cy, "rx": rx, "ry": ry}
        a[zone + "_right"] = {"cx": 2.0 * c - lx, "cy": cy, "rx": rx, "ry": ry}

    a["head"] = {"cx": c, "cy": g["headCy"], "rx": g["headRx"] + 7.0,
                 "ry": g["headRy"] + 6.0}
    a["mind"] = {"cx": c, "cy": g["headCy"] - g["headRy"] - 12.0,
                 "rx": g["headRx"] + 13.0, "ry": 9.0}
    pair("ear", c - g["headRx"] - 1.0, g["headCy"] + 3.0, 7.0, 8.0)
    a["neck"] = {"cx": c, "cy": (g["chinY"] + g["shoulderY"]) / 2.0,
                 "rx": 9.0, "ry": 11.0}
    if view == "back":
        a["upper_back"] = {"cx": c, "cy": g["chestY"],
                           "rx": g["chestHalf"] * 0.9, "ry": 24.0}
        a["lower_back"] = {"cx": c, "cy": g["waistY"] - 14.0,
                           "rx": g["waistHalf"] * 1.05, "ry": 20.0}
        a["buttocks"] = {"cx": c, "cy": g["hipY"] - 2.0,
                         "rx": g["hipHalf"] * 0.85, "ry": 16.0}
    else:
        a["face"] = {"cx": c, "cy": g["headCy"] + 5.0,
                     "rx": g["headRx"] - 3.0, "ry": g["headRy"] - 5.0}
        pair("eye", c - 9.0, g["headCy"] - 1.0, 7.0, 7.0)
        a["jaw"] = {"cx": c, "cy": g["chinY"] - 2.0,
                    "rx": g["headRx"] - 4.0, "ry": 6.0}
        a["throat"] = {"cx": c, "cy": g["chinY"] + 7.0, "rx": 8.0, "ry": 7.0}
        a["chest"] = {"cx": c, "cy": g["chestY"],
                      "rx": g["chestHalf"] * 0.86, "ry": 24.0}
        a["stomach"] = {"cx": c, "cy": g["waistY"] - 16.0,
                        "rx": g["waistHalf"] * 1.02, "ry": 18.0}
        a["abdomen"] = {"cx": c, "cy": g["waistY"] + 10.0,
                        "rx": g["waistHalf"] * 1.12, "ry": 16.0}
    pair("shoulder", c - g["shoulderHalf"], g["shoulderY"] + 4.0, 13.0, 11.0)
    pair("upper_arm", c - (g["shoulderHalf"] + g["elbowDx"]) / 2.0,
         (g["shoulderY"] + g["elbowY"]) / 2.0, 9.0, 34.0)
    pair("elbow", c - g["elbowDx"], g["elbowY"], 9.0, 9.0)
    pair("forearm", c - (g["elbowDx"] + g["wristDx"]) / 2.0,
         (g["elbowY"] + g["wristY"]) / 2.0, 8.0, 31.0)
    pair("wrist", c - g["wristDx"], g["wristY"], 8.0, 8.0)
    pair("hand", c - g["handDx"], g["handY"], 9.0, 11.0)
    pair("finger", c - g["handDx"], g["handY"] + 13.0, 8.0, 7.0)
    a["pelvis"] = {"cx": c, "cy": g["pelvisY"], "rx": g["hipHalf"] * 0.82,
                   "ry": 12.0}
    pair("hip", c - g["hipHalf"] * 0.7, g["hipY"] - 2.0, 11.0, 11.0)
    pair("thigh", c - (g["hipDx"] + g["kneeDx"]) / 2.0,
         (g["hipY"] + g["kneeY"]) / 2.0, 10.0, 50.0)
    pair("knee", c - g["kneeDx"], g["kneeY"], 10.0, 10.0)
    pair("shin", c - (g["kneeDx"] + g["ankleDx"]) / 2.0,
         (g["kneeY"] + g["ankleY"]) / 2.0, 9.0, 36.0)
    pair("ankle", c - g["ankleDx"], g["ankleY"], 8.0, 8.0)
    pair("foot", c - g["ankleDx"], g["footY"], 11.0, 7.0)
    pair("toe", c - g["ankleDx"], g["footY"] + 5.0, 10.0, 5.0)
    return a


def torso_path(g):
    c, sy, wy, hy = g["cx"], g["shoulderY"], g["waistY"], g["hipY"]
    belly = g["belly"] or 0.0
    return (
        "M %s %s"
        " C %s %s %s %s %s %s"
        " C %s %s %s %s %s %s"
        " C %s %s %s %s %s %s"
        " Q %s %s %s %s"
        " C %s %s %s %s %s %s"
        " C %s %s %s %s %s %s"
        " C %s %s %s %s %s %s Z"
    ) % tuple(_f(v) for v in (
        c - g["shoulderHalf"], sy,
        c - g["shoulderHalf"] - 2, sy + 30, c - g["chestHalf"] - 2, sy + 52,
        c - g["waistHalf"] - belly * 0.55, wy - 34,
        c - g["waistHalf"] - belly, wy - 14,
        c - g["waistHalf"] - belly * 0.4, wy - 4,
        c - g["waistHalf"], wy,
        c - g["hipHalf"] - 1, wy + 16, c - g["hipHalf"], hy - 10,
        c - g["hipHalf"] + 3, hy - 2,
        c, hy + 5, c + g["hipHalf"] - 3, hy - 2,
        c + g["hipHalf"], hy - 10, c + g["hipHalf"] + 1, wy + 16,
        c + g["waistHalf"], wy,
        c + g["waistHalf"] + belly * 0.4, wy - 4,
        c + g["waistHalf"] + belly, wy - 14,
        c + g["waistHalf"] + belly * 0.55, wy - 34,
        c + g["chestHalf"] + 2, sy + 52, c + g["shoulderHalf"] + 2, sy + 30,
        c + g["shoulderHalf"], sy,
    ))


def health_limb(x1, y1, x2, y2, w):
    pts = 'x1="%s" y1="%s" x2="%s" y2="%s" stroke-linecap="round"' % (
        _f(x1), _f(y1), _f(x2), _f(y2))
    return (
        '<line class="health_figure" %s stroke-width="%s" style="stroke-width:%s"></line>'
        '<line class="health_limb_skin" %s stroke-width="%s" style="stroke:#ffe3c2;stroke-width:%s"></line>'
    ) % (pts, _f(w + 4.2), _f(w + 4.2), pts, _f(w), _f(w))


def health_hand(x, y, side):
    thumb_x = x + (7 if side < 0 else -7)
    s = '<ellipse class="health_figure" data-part="hand" cx="%s" cy="%s" rx="7.5" ry="9.5"></ellipse>' % (_f(x), _f(y))
    s += '<circle class="health_figure" data-part="thumb" cx="%s" cy="%s" r="3.2"></circle>' % (_f(thumb_x), _f(y + 1))
    for i in (-1, 1):
        s += ('<path class="health_feature_line" data-part="finger" d="M %s %s Q %s %s %s %s"></path>'
              % (_f(x + i * 2.2), _f(y + 3.4), _f(x + i * 3.1), _f(y + 5.6),
                 _f(x + i * 2.4), _f(y + 7.8)))
    return s


def health_foot(x, y):
    s = '<ellipse class="health_figure" data-part="foot" cx="%s" cy="%s" rx="11.5" ry="6.2"></ellipse>' % (_f(x), _f(y))
    for i in (-1, 0, 1):
        s += '<circle class="health_feature" data-part="toe" cx="%s" cy="%s" r="1.3"></circle>' % (_f(x + i * 4.6), _f(y + 2.7))
    return s


def health_eye(g, side, cx, gaze):
    """One cartoon eye, mirroring health.js healthEye; gaze slides iris/pupil."""
    ex = cx + side * 9.0
    ey = g["headCy"] - 1.0
    gx = _clamp(_num(gaze or {}, "x", 0.0), -1.0, 1.0)
    gy = _clamp(_num(gaze or {}, "y", 0.0), -1.0, 1.0)
    tx, ty = 1.7, 2.0
    name = "left" if side < 0 else "right"

    def dot(cls, bx, by, r):
        x = round(bx + gx * tx, 3)
        y = round(by + gy * ty, 3)
        return ('<circle class="%s" data-gaze="%s" data-base-cx="%s" data-base-cy="%s" '
                'data-gaze-range-x="%s" data-gaze-range-y="%s" cx="%s" cy="%s" r="%s"></circle>'
                % (cls, name, _f(bx), _f(by), _f(tx), _f(ty), _f(x), _f(y), _f(r)))

    s = '<ellipse class="health_eye_white" cx="%s" cy="%s" rx="5.6" ry="6.2"></ellipse>' % (_f(ex), _f(ey))
    s += dot("health_eye_iris", ex, ey, 2.9)
    s += dot("health_eye_pupil", ex, ey, 1.45)
    s += dot("health_eye_glint", ex - 1.0, ey - 1.2, 0.95)
    s += dot("health_eye_glint health_eye_glint_small", ex + 1.0, ey + 1.0, 0.45)
    s += ('<path class="health_brow" d="M %s %s Q %s %s %s %s"></path>'
          % (_f(ex - 4.6), _f(ey - 10.6), _f(ex), _f(ey - 13.2),
             _f(ex + 4.6), _f(ey - 10.6)))
    return s


def health_wear_line(x1, y1, x2, y2, w):
    return ('<line class="health_wear" x1="%s" y1="%s" x2="%s" y2="%s" stroke-width="%s" '
            'style="stroke-width:%s" stroke-linecap="round"></line>') % (
        _f(x1), _f(y1), _f(x2), _f(y2), _f(w), _f(w))


def shirt_path(g, inset):
    c, sy, wy = g["cx"], g["shoulderY"], g["waistY"]
    sh = max(6.0, g["shoulderHalf"] - inset)
    wa = max(6.0, g["waistHalf"] - inset + 2.0)
    belly = (g["belly"] or 0.0) * 0.8
    return ("M %s %s C %s %s %s %s %s %s Q %s %s %s %s C %s %s %s %s %s %s Z") % tuple(
        _f(v) for v in (
            c - sh, sy + 4,
            c - sh - 1, sy + 36, c - wa - belly * 0.6, wy - 28,
            c - wa, wy,
            c, wy + 4, c + wa, wy,
            c + wa + belly * 0.6, wy - 28, c + sh + 1, sy + 36,
            c + sh, sy + 4,
        ))


def health_garments(g, clothing, view):
    if not clothing:
        return ""
    c = g["cx"]
    has = set(x for x in clothing if x)
    s = ""
    pelvis_cover = (
        '<path class="health_wear" d="M %s %s C %s %s %s %s %s %s Q %s %s %s %s '
        'C %s %s %s %s %s %s Q %s %s %s %s Z"></path>'
    ) % tuple(_f(v) for v in (
        c - g["waistHalf"] - 2, g["waistY"] + 6,
        c - g["hipHalf"] - 1, g["waistY"] + 18,
        c - g["hipHalf"], g["hipY"] - 12,
        c - g["hipHalf"] + 3, g["hipY"] - 2,
        c, g["hipY"] + 5, c + g["hipHalf"] - 3, g["hipY"] - 2,
        c + g["hipHalf"], g["hipY"] - 12,
        c + g["hipHalf"] + 1, g["waistY"] + 18,
        c + g["waistHalf"] + 2, g["waistY"] + 6,
        c, g["waistY"] + 14, c - g["waistHalf"] - 2, g["waistY"] + 6,
    ))
    if "trousers" in has or "jeans" in has:
        s += pelvis_cover
        s += health_wear_line(c - g["hipDx"], g["hipY"] + 2, c - g["kneeDx"], g["kneeY"], g["thighW"] * 2 + 3)
        s += health_wear_line(c + g["hipDx"], g["hipY"] + 2, c + g["kneeDx"], g["kneeY"], g["thighW"] * 2 + 3)
        s += health_wear_line(c - g["kneeDx"], g["kneeY"], c - g["ankleDx"], g["ankleY"] - 4, g["shinW"] * 2 + 3)
        s += health_wear_line(c + g["kneeDx"], g["kneeY"], c + g["ankleDx"], g["ankleY"] - 4, g["shinW"] * 2 + 3)
    if "shorts" in has:
        s += pelvis_cover
        s += health_wear_line(c - g["hipDx"], g["hipY"] + 2, c - g["kneeDx"], g["kneeY"], g["thighW"] * 2 + 3)
        s += health_wear_line(c + g["hipDx"], g["hipY"] + 2, c + g["kneeDx"], g["kneeY"], g["thighW"] * 2 + 3)
    if "socks" in has:
        s += health_wear_line(c - g["kneeDx"], g["kneeY"] + (g["ankleY"] - g["kneeY"]) * 0.55, c - g["ankleDx"], g["ankleY"] - 2, g["shinW"] * 2 + 2)
        s += health_wear_line(c + g["kneeDx"], g["kneeY"] + (g["ankleY"] - g["kneeY"]) * 0.55, c + g["ankleDx"], g["ankleY"] - 2, g["shinW"] * 2 + 2)
    if "boots" in has:
        s += health_wear_line(c - g["kneeDx"], g["kneeY"] + (g["ankleY"] - g["kneeY"]) * 0.62, c - g["ankleDx"], g["ankleY"], g["shinW"] * 2 + 3)
        s += health_wear_line(c + g["kneeDx"], g["kneeY"] + (g["ankleY"] - g["kneeY"]) * 0.62, c + g["ankleDx"], g["ankleY"], g["shinW"] * 2 + 3)
    if "shoes" in has or "boots" in has:
        s += '<ellipse class="health_wear" cx="%s" cy="%s" rx="10" ry="6"></ellipse>' % (_f(c - g["ankleDx"]), _f(g["footY"]))
        s += '<ellipse class="health_wear" cx="%s" cy="%s" rx="10" ry="6"></ellipse>' % (_f(c + g["ankleDx"]), _f(g["footY"]))
    if "shirt" in has:
        s += '<path class="health_wear" d="%s"></path>' % shirt_path(g, 4)
        s += health_wear_line(c - g["shoulderHalf"], g["shoulderY"] + 6, c - (g["shoulderHalf"] + g["elbowDx"]) / 2, (g["shoulderY"] + g["elbowY"]) / 2, g["upperArmW"] * 2 + 1)
        s += health_wear_line(c + g["shoulderHalf"], g["shoulderY"] + 6, c + (g["shoulderHalf"] + g["elbowDx"]) / 2, (g["shoulderY"] + g["elbowY"]) / 2, g["upperArmW"] * 2 + 1)
    if "sweater" in has:
        s += '<path class="health_wear" d="%s"></path>' % shirt_path(g, 3)
        s += health_wear_line(c - g["shoulderHalf"], g["shoulderY"] + 6, c - g["wristDx"], g["wristY"], g["upperArmW"] * 2 + 3)
        s += health_wear_line(c + g["shoulderHalf"], g["shoulderY"] + 6, c + g["wristDx"], g["wristY"], g["upperArmW"] * 2 + 3)
    if "jacket" in has:
        s += '<path class="health_wear" d="%s"></path>' % shirt_path(g, 2)
        s += health_wear_line(c - (g["elbowDx"] + g["wristDx"]) / 2, (g["elbowY"] + g["wristY"]) / 2, c - g["wristDx"], g["wristY"], g["foreArmW"] * 2 + 2)
        s += health_wear_line(c + (g["elbowDx"] + g["wristDx"]) / 2, (g["elbowY"] + g["wristY"]) / 2, c + g["wristDx"], g["wristY"], g["foreArmW"] * 2 + 2)
    if "scarf" in has:
        ny = (g["chinY"] + g["shoulderY"]) / 2 + 2
        s += '<rect class="health_wear" x="%s" y="%s" width="22" height="9" rx="4"></rect>' % (_f(c - 11), _f(ny))
        s += health_wear_line(c + 7, ny + 7, c + 12, g["chestY"] - 6, 4)
    if "gloves" in has:
        s += '<ellipse class="health_wear" cx="%s" cy="%s" rx="6" ry="9"></ellipse>' % (_f(c - g["handDx"]), _f(g["handY"]))
        s += '<ellipse class="health_wear" cx="%s" cy="%s" rx="6" ry="9"></ellipse>' % (_f(c + g["handDx"]), _f(g["handY"]))
    if "hat" in has:
        top = g["headCy"] - g["headRy"]
        s += '<path class="health_wear" d="M %s %s L %s %s L %s %s L %s %s Z"></path>' % tuple(_f(v) for v in (
            c - g["headRx"] - 4, top + 3, c + g["headRx"] + 4, top + 3,
            c + g["headRx"] + 1, top + 7, c - g["headRx"] - 1, top + 7))
        s += '<path class="health_wear" d="M %s %s L %s %s L %s %s L %s %s Z"></path>' % tuple(_f(v) for v in (
            c - g["headRx"] + 3, top + 3, c - g["headRx"] + 2, top - 9,
            c + g["headRx"] - 2, top - 9, c + g["headRx"] - 3, top + 3))
    if "glasses" in has and view != "back":
        ey = g["headCy"] - 1
        s += '<circle class="health_wear" cx="%s" cy="%s" r="6.4"></circle>' % (_f(c - 9), _f(ey))
        s += '<circle class="health_wear" cx="%s" cy="%s" r="6.4"></circle>' % (_f(c + 9), _f(ey))
        s += health_wear_line(c - 2.6, ey, c + 2.6, ey, 1.6)
    return s


def health_hair(g, view):
    c = g["cx"]
    top = g["headCy"] - g["headRy"]
    chin = g["chinY"]
    hair = 'fill="%s"' % (g["hairColor"] or "#7a4a28")
    out = {"back": "", "front": ""}
    if g["sex"] == "female":
        out["back"] = (
            '<path class="health_hair" %s d="M %s %s C %s %s %s %s %s %s '
            'C %s %s %s %s %s %s Q %s %s %s %s C %s %s %s %s %s %s '
            'C %s %s %s %s %s %s Z"></path>'
        ) % tuple([hair] + [_f(v) for v in (
            c, top - 4,
            c - g["headRx"] - 8, top + 3, c - g["headRx"] - 9, g["headCy"] + 17,
            c - g["headRx"] - 5, chin + 10,
            c - g["headRx"] - 3, g["shoulderY"] - 6, c - g["headRx"] + 2, g["shoulderY"] - 2,
            c - g["headRx"] + 5, g["shoulderY"] - 14,
            c, g["shoulderY"] - 8, c + g["headRx"] - 5, g["shoulderY"] - 14,
            c + g["headRx"] - 2, g["shoulderY"] - 2, c + g["headRx"] + 3, g["shoulderY"] - 6,
            c + g["headRx"] + 5, chin + 10,
            c + g["headRx"] + 9, g["headCy"] + 17, c + g["headRx"] + 8, top + 3,
            c, top - 4,
        )])
        if view != "back":
            out["front"] = (
                '<path class="health_hair" %s d="M %s %s C %s %s %s %s %s %s '
                'C %s %s %s %s %s %s C %s %s %s %s %s %s '
                'C %s %s %s %s %s %s Z"></path>'
            ) % tuple([hair] + [_f(v) for v in (
                c - g["headRx"] - 1, g["headCy"] - 2,
                c - g["headRx"], top - 3, c, top - 5, c + g["headRx"] + 1, g["headCy"] - 2,
                c + g["headRx"] - 4, g["headCy"] - 7, c + 9, g["headCy"] - 4,
                c + 3, g["headCy"] - 7,
                c - 1, g["headCy"] - 3, c - 7, g["headCy"] - 4,
                c - g["headRx"] + 4, g["headCy"] - 7,
                c - g["headRx"] + 1, g["headCy"] - 4, c - g["headRx"], g["headCy"] - 3,
                c - g["headRx"] - 1, g["headCy"] - 2,
            )])
            out["front"] += ('<ellipse class="health_hair" %s cx="%s" cy="%s" rx="3.6" ry="9"></ellipse>'
                             % (hair, _f(c - g["headRx"] - 1), _f(g["headCy"] + 6)))
            out["front"] += ('<ellipse class="health_hair" %s cx="%s" cy="%s" rx="3.6" ry="9"></ellipse>'
                             % (hair, _f(c + g["headRx"] + 1), _f(g["headCy"] + 6)))
            out["front"] += ('<path class="health_hair_glint" d="M %s %s Q %s %s %s %s"></path>'
                             % (_f(c - g["headRx"] * 0.5), _f(top + 3.5),
                                _f(c - 3), _f(top + 0.5),
                                _f(c + g["headRx"] * 0.35), _f(top + 3)))
        else:
            out["front"] = ('<ellipse class="health_hair" %s cx="%s" cy="%s" rx="%s" ry="%s"></ellipse>'
                            % (hair, _f(c), _f(g["headCy"] + 3), _f(g["headRx"] + 1), _f(g["headRy"] + 2)))
    elif g["sex"] == "male":
        out["front"] = (
            '<path class="health_hair" %s d="M %s %s C %s %s %s %s %s %s '
            'C %s %s %s %s %s %s C %s %s %s %s %s %s '
            'C %s %s %s %s %s %s C %s %s %s %s %s %s Z"></path>'
        ) % tuple([hair] + [_f(v) for v in (
            c - g["headRx"] - 1.5, g["headCy"] - 1,
            c - g["headRx"] - 1, top - 2, c - g["headRx"] * 0.5, top - 5,
            c, top - 5,
            c + g["headRx"] * 0.5, top - 5, c + g["headRx"] + 1, top - 2,
            c + g["headRx"] + 1.5, g["headCy"] - 1,
            c + g["headRx"] - 2, g["headCy"] - 8, c + g["headRx"] * 0.5, g["headCy"] - 9,
            c + 3, g["headCy"] - 6.5,
            c - 2, g["headCy"] - 10, c - g["headRx"] * 0.5, g["headCy"] - 9,
            c - g["headRx"] + 2, g["headCy"] - 8,
            c - g["headRx"] + 1, g["headCy"] - 5, c - g["headRx"] - 0.5, g["headCy"] - 3,
            c - g["headRx"] - 1.5, g["headCy"] - 1,
        )])
        out["front"] += ('<path class="health_hair_glint" d="M %s %s Q %s %s %s %s"></path>'
                         % (_f(c - g["headRx"] * 0.45), _f(top + 1),
                            _f(c - 2), _f(top - 2.5),
                            _f(c + g["headRx"] * 0.3), _f(top + 0.5)))
    else:
        curls = [
            [c, top + 0.5, 7], [c - 10.5, top + 4, 5.8], [c + 10.5, top + 4, 5.8],
            [c - g["headRx"] + 2, g["headCy"] - 9, 4.8],
            [c + g["headRx"] - 2, g["headCy"] - 9, 4.8],
            [c - 8, top + 9, 4.2], [c + 8, top + 9, 4.2],
        ]
        for cx, cy, r in curls:
            out["front"] += ('<circle class="health_hair" %s cx="%s" cy="%s" r="%s"></circle>'
                             % (hair, _f(cx), _f(cy), _f(r)))
        out["front"] += ('<path class="health_hair_glint" d="M %s %s Q %s %s %s %s"></path>'
                         % (_f(c - 4), _f(top + 0.5), _f(c + 1), _f(top - 1.5),
                            _f(c + 5), _f(top + 1)))
    return out


def health_figure_art(profile, view="front", clothing=None, gaze=None):
    view = "back" if view == "back" else "front"
    g = health_geom(profile or {})
    c = g["cx"]
    s = ""
    s += ('<ellipse class="health_shadow" cx="%s" cy="%s" rx="%s" ry="5"></ellipse>'
          % (_f(c), _f(g["footY"] + 8.5), _f(min(46.0, g["ankleDx"] + 18.0))))
    s += health_limb(c - g["shoulderHalf"] + 1.5, g["shoulderY"] + 8, c - g["elbowDx"], g["elbowY"], g["upperArmW"] * 2)
    s += health_limb(c + g["shoulderHalf"] - 1.5, g["shoulderY"] + 8, c + g["elbowDx"], g["elbowY"], g["upperArmW"] * 2)
    s += health_limb(c - g["elbowDx"], g["elbowY"], c - g["wristDx"], g["wristY"], g["foreArmW"] * 2)
    s += health_limb(c + g["elbowDx"], g["elbowY"], c + g["wristDx"], g["wristY"], g["foreArmW"] * 2)
    s += health_limb(c - g["hipDx"], g["hipY"] + 4, c - g["kneeDx"], g["kneeY"], g["thighW"] * 2)
    s += health_limb(c + g["hipDx"], g["hipY"] + 4, c + g["kneeDx"], g["kneeY"], g["thighW"] * 2)
    s += health_limb(c - g["kneeDx"], g["kneeY"], c - g["ankleDx"], g["footY"] - 3, g["shinW"] * 2)
    s += health_limb(c + g["kneeDx"], g["kneeY"], c + g["ankleDx"], g["footY"] - 3, g["shinW"] * 2)
    hair = health_hair(g, view)
    s += hair["back"]
    s += '<path class="health_figure" data-part="torso" d="%s"></path>' % torso_path(g)
    s += '<rect class="health_figure" data-part="neck" x="%s" y="%s" width="14" height="%s" rx="5"></rect>' % (
        _f(c - 7), _f(g["neckTop"]), _f(g["shoulderY"] - g["neckTop"] + 4))
    s += '<ellipse class="health_figure" data-part="head" cx="%s" cy="%s" rx="%s" ry="%s"></ellipse>' % (
        _f(c), _f(g["headCy"]), _f(g["headRx"]), _f(g["headRy"]))
    s += '<ellipse class="health_figure" data-part="ear_left" cx="%s" cy="%s" rx="4.5" ry="6"></ellipse>' % (
        _f(c - g["headRx"]), _f(g["headCy"] + 3))
    s += '<ellipse class="health_figure" data-part="ear_right" cx="%s" cy="%s" rx="4.5" ry="6"></ellipse>' % (
        _f(c + g["headRx"]), _f(g["headCy"] + 3))
    s += ('<path class="health_feature_line" d="M %s %s Q %s %s %s %s"></path>'
          % (_f(c - g["headRx"] + 0.5), _f(g["headCy"] + 1.5),
             _f(c - g["headRx"] - 2), _f(g["headCy"] + 3),
             _f(c - g["headRx"] + 0.5), _f(g["headCy"] + 5)))
    s += ('<path class="health_feature_line" d="M %s %s Q %s %s %s %s"></path>'
          % (_f(c + g["headRx"] - 0.5), _f(g["headCy"] + 1.5),
             _f(c + g["headRx"] + 2), _f(g["headCy"] + 3),
             _f(c + g["headRx"] - 0.5), _f(g["headCy"] + 5)))
    s += hair["front"]
    if view == "front":
        s += health_eye(g, -1, c, gaze)
        s += health_eye(g, 1, c, gaze)
        s += ('<path class="health_feature_line" d="M %s %s Q %s %s %s %s"></path>'
              % (_f(c - 1.5), _f(g["headCy"] + 4.5), _f(c - 2.5), _f(g["headCy"] + 7.5),
                 _f(c), _f(g["headCy"] + 7.5)))
        s += '<ellipse class="health_cheek" cx="%s" cy="%s" rx="5" ry="3.2"></ellipse>' % (
            _f(c - 13.5), _f(g["headCy"] + 5.5))
        s += '<ellipse class="health_cheek" cx="%s" cy="%s" rx="5" ry="3.2"></ellipse>' % (
            _f(c + 13.5), _f(g["headCy"] + 5.5))
        s += ('<path class="health_mouth" d="M %s %s Q %s %s %s %s"></path>'
              % (_f(c - 7), _f(g["headCy"] + 11), _f(c), _f(g["headCy"] + 16.5),
                 _f(c + 7), _f(g["headCy"] + 11)))
    else:
        s += '<path class="health_feature_line" d="M %s %s L %s %s"></path>' % tuple(_f(v) for v in (
            c, g["shoulderY"] + 2, c, g["hipY"] - 4))
    s += health_hand(c - g["handDx"], g["handY"], -1)
    s += health_hand(c + g["handDx"], g["handY"], 1)
    s += health_foot(c - g["ankleDx"], g["footY"])
    s += health_foot(c + g["ankleDx"], g["footY"])
    s += health_garments(g, clothing, view)
    return s, g


def figure_svg(profile=None, view="front", clothing=None, glow=None, markers=None,
               gaze=None):
    """Build Health whole-body SVG text, including optional glows/markers and eye gaze."""
    view = "back" if view == "back" else "front"
    art, g = health_figure_art(profile, view, clothing, gaze)
    anchors = health_zone_anchors(g, view)
    extras = ""
    glow = glow or []
    for e in glow:
        if not isinstance(e, dict):
            continue
        a = anchors.get(e.get("zone"))
        color = KIND_COLORS.get(e.get("kind") or "")
        if not a or not color:
            continue
        sev = _num(e, "severity", 0.6)
        base = min(a["rx"], a["ry"])
        r = max(7.0, base * 1.2 + sev * 10.0)
        extras += ('<circle class="health_glow" data-kind="%s" data-zone="%s" cx="%s" cy="%s" '
                   'r="%s" fill="%s" filter="url(#health_blur)"></circle>') % (
            e.get("kind"), e.get("zone"), _f(a["cx"]), _f(a["cy"]), _f(r), color)
    counts = {}
    for m in markers or []:
        zone = m.get("zone") if isinstance(m, dict) else None
        if zone:
            counts[zone] = counts.get(zone, 0) + int(m.get("count", 1) or 1)
    for zone, count in counts.items():
        a = anchors.get(zone)
        if not a:
            continue
        r = max(9.0, min(a["rx"], a["ry"]) * 1.25)
        extras += '<circle class="health_marker" cx="%s" cy="%s" r="%s"></circle>' % (
            _f(a["cx"]), _f(a["cy"]), _f(r))
        if count > 1:
            extras += ('<text class="health_marker_count" x="%s" y="%s">%s</text>'
                       % (_f(a["cx"]), _f(a["cy"] + 3), count))
    return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d">'
        '<defs><filter id="health_blur" x="-60%%" y="-60%%" width="220%%" height="220%%">'
        '<feGaussianBlur stdDeviation="7"></feGaussianBlur></filter></defs>'
        '<g class="health_art">%s%s</g></svg>'
    ) % (VIEW_W, VIEW_H, art, extras)


def style_map():
    return dict(HEALTH_STYLE_MAP)


def render_surface(profile=None, state=None, width=VIEW_W, height=VIEW_H):
    """Render the Health body figure (or a supplied close-up SVG) with cairo."""
    state = dict(state or {})
    svg_text = state.get("svg")
    if not svg_text:
        view = state.get("view")
        if view is None:
            view = state.get("healthView", "front")
        clothing = state.get("clothing")
        if clothing is None and isinstance(profile, dict):
            clothing = profile.get("clothing")
        svg_text = figure_svg(
            profile or {}, view=view, clothing=clothing or [],
            glow=state.get("glow"), markers=state.get("markers"),
            gaze=state.get("gaze") or state.get("look"))
    render_state = dict(state)
    render_state.setdefault("style_map", HEALTH_STYLE_MAP)
    return face_cairo.render_surface(svg_text, render_state, width, height)


def surface_to_png(surface, path):
    surface.flush()
    surface.write_to_png(str(path))
    return path
