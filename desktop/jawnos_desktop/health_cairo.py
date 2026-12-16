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
    ``layer="skin"|"skeleton"`` (also ``healthLayer``, plus ``"bones"`` alias)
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
    "health_anatomy": (
        "fill:#ffe3c2;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_anatomy_soft": "fill:#f8d0ae;opacity:0.75;stroke:none",
    "health_anatomy_line": (
        "fill:none;stroke:#2a3a33;stroke-width:2;opacity:0.75;"
        "stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_skin_epidermis": (
        "fill:#f7d7bd;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_skin_dermis": (
        "fill:#f0b49a;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_skin_subcutis": (
        "fill:#f7dfae;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_skin_fat": "fill:#f6df9f;stroke:#c9a95f;stroke-width:1.2",
    "health_skin_follicle": (
        "fill:#f8e8d8;stroke:#2a3a33;stroke-width:2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_skin_hair": (
        "fill:none;stroke:#4a3528;stroke-width:2.4;stroke-linecap:round"
    ),
    "health_skin_gland": (
        "fill:#e39aa4;stroke:#2a3a33;stroke-width:1.8;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_skin_gland_line": (
        "fill:none;stroke:#b46872;stroke-width:2.4;stroke-linecap:round;"
        "stroke-linejoin:round"
    ),
    "health_skin_nerve": (
        "fill:none;stroke:#caa53a;stroke-width:2;stroke-linecap:round;"
        "stroke-linejoin:round"
    ),
    "health_skin_nail": (
        "fill:#fff3e4;stroke:#2a3a33;stroke-width:1.8;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_anatomy_cavity": (
        "fill:#f1e4cc;fill-opacity:0.55;stroke:#2a3a33;stroke-width:1.8;"
        "opacity:0.85;stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_nerve_brain": (
        "fill:#f6df9f;stroke:#8a5f10;stroke-width:2;stroke-linejoin:round"
    ),
    "health_nerve_line": (
        "fill:none;stroke:#b97d10;stroke-width:2.2;"
        "stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_nerve_dot": "fill:#b97d10;stroke:none",
    "health_bone": (
        "fill:#f4ead2;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_bone_soft": (
        "fill:#e6d6b8;stroke:#2a3a33;stroke-width:1.8;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_bone_line": (
        "fill:none;stroke:#2a3a33;stroke-width:1.6;opacity:0.75;"
        "stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_bone_outline": (
        "fill:none;stroke:#2a3a33;stroke-width:5.2;stroke-linecap:round;"
        "stroke-linejoin:round"
    ),
    "health_bone_shaft": (
        "fill:none;stroke:#f4ead2;stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_bone_rib": (
        "fill:none;stroke:#f4ead2;stroke-width:3.2;stroke-linecap:round;"
        "stroke-linejoin:round"
    ),
    "health_feature": "fill:#2a3a33;stroke:none",
    "health_feature_line": (
        "fill:none;stroke:#2a3a33;stroke-width:1.8;opacity:0.8"
    ),
    "health_wear": (
        "fill:#9db6cf;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_wear_alt": (
        "fill:#819bb5;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_wear_chino": (
        "fill:#c2b094;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_wear_denim": (
        "fill:#7b97b8;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_wear_leather": (
        "fill:#a08263;stroke:#2a3a33;stroke-width:2.2;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_wear_trim": (
        "fill:#6e7f93;stroke:#2a3a33;stroke-width:1.8;"
        "stroke-linejoin:round;stroke-linecap:round"
    ),
    "health_wear_sole": (
        "fill:#5b4a3f;stroke:#2a3a33;stroke-width:1.6;stroke-linejoin:round"
    ),
    "health_wear_outline": (
        "fill:none;stroke:#2a3a33;stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_wear_fabric": (
        "fill:none;stroke:#9db6cf;stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_wear_fabric_alt": (
        "fill:none;stroke:#819bb5;stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_wear_fabric_chino": (
        "fill:none;stroke:#c2b094;stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_wear_fabric_denim": (
        "fill:none;stroke:#7b97b8;stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_wear_fabric_leather": (
        "fill:none;stroke:#a08263;stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_wear_detail": (
        "fill:none;stroke:#2a3a33;stroke-width:1.2;opacity:0.55;"
        "stroke-linecap:round;stroke-linejoin:round"
    ),
    "health_wear_button": "fill:#f1e7d0;stroke:#2a3a33;stroke-width:1",
    "health_glasses_lens": (
        "fill:rgba(255,255,255,0.35);stroke:#2a3a33;stroke-width:2"
    ),
    "health_glasses_frame": (
        "fill:none;stroke:#2a3a33;stroke-width:2;stroke-linecap:round"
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
    head_ry = (25.5 + (1.0 if age > 60 else 0.0)) * head_scale
    head_rx = (27.0 + (1.0 if age > 60 else 0.0)) * head_scale
    head_cy = 47.0 + stoop
    chin_y = head_cy + head_ry + 2.0
    neck_top = chin_y - 4.0
    shoulder_y = chin_y + 10.0 + stoop * 0.6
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
    waist_half = max((20.0 + (build - 1.0) * 13.0) * (0.92 if sex == "female" else 1.0), chest_half * 0.66)
    belly = _clamp((build - 1.0) * 15.0, -2.0, 14.0)
    hair_color = ("#b9b9b4" if age >= 62 else
                  ("#8d7a66" if age >= 52 else "#7a4a28"))
    if hip_width:
        hip_half = _clamp((hip_width / 2.0) * scale, 18.0, 42.0)
    else:
        hip_half = 21.0 + (build - 1.0) * 10.0 + (4.0 if sex == "female" else 0.0)
    upper_arm_w = 8.0 + (build - 1.0) * 4.0
    fore_arm_w = 6.0 + (build - 1.0) * 2.4
    thigh_w = 12.0 + (build - 1.0) * 6.0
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
    # The pelvis zone reaches down over the groin so the reproductive anatomy
    # and the pelvic organs are tappable on the whole-body figure.
    a["pelvis"] = {"cx": c, "cy": g["pelvisY"] + 4.0,
                   "rx": g["hipHalf"] * 0.82, "ry": 16.0}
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
    mid = max(g["waistHalf"] + belly * 0.55, g["chestHalf"] * 0.7)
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
        c - mid, wy - 34,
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
        c + mid, wy - 34,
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


def health_genital_art(sex, cx, cy, s, prefix=""):
    """External reproductive anatomy in the body map's clinical cartoon style.

    Coordinates are local: x centred on 0, y=0 at the top of the pubic mound,
    so one drawing scales for the whole-body figure and the pelvis close-up.
    Female draws the vulva, male the penis and scrotum, neutral a simple
    unspecified mound. Clothes are painted over it.
    """
    def X(v):
        return round(cx + v * s, 2)

    def Y(v):
        return round(cy + v * s, 2)

    def Z(v):
        return round(v * s, 2)

    p = prefix or ""
    # The whole-body figure is drawn at half scale, where the finest inner
    # lines would turn into a smudge; the close-ups keep every detail.
    fine = s >= 0.9
    out = ""
    if sex == "female":
        out += ('<path class="health_anatomy" data-part="%svulva" d="M %s %s '
                'Q %s %s %s %s Q %s %s %s %s Q %s %s %s %s Q %s %s %s %s Z"></path>'
                % (p, _f(X(-13)), _f(Y(-4)), _f(X(-16)), _f(Y(12)), _f(X(-7)), _f(Y(22)),
                   _f(X(0)), _f(Y(28)), _f(X(7)), _f(Y(22)),
                   _f(X(16)), _f(Y(12)), _f(X(13)), _f(Y(-4)),
                   _f(X(0)), _f(Y(-10)), _f(X(-13)), _f(Y(-4))))
        out += ('<path class="health_anatomy_line" data-part="%slabia" d="M %s %s '
                'Q %s %s %s %s"></path>'
                % (p, _f(X(0)), _f(Y(2)), _f(X(-6)), _f(Y(10)), _f(X(-1)), _f(Y(20))))
        if fine:
            out += ('<path class="health_anatomy_line" d="M %s %s Q %s %s %s %s"></path>'
                    % (_f(X(-5)), _f(Y(2)), _f(X(-9)), _f(Y(11)), _f(X(-4)), _f(Y(19))))
            out += ('<path class="health_anatomy_line" d="M %s %s Q %s %s %s %s"></path>'
                    % (_f(X(5)), _f(Y(2)), _f(X(9)), _f(Y(11)), _f(X(4)), _f(Y(19))))
            out += ('<ellipse class="health_anatomy_line" data-part="%svaginal_opening" '
                    'cx="%s" cy="%s" rx="%s" ry="%s"></ellipse>'
                    % (p, _f(X(0)), _f(Y(18)), _f(Z(3.2)), _f(Z(4.2))))
            out += ('<path class="health_anatomy_line" data-part="%sclitoris" d="M %s %s '
                    'Q %s %s %s %s"></path>'
                    % (p, _f(X(-4)), _f(Y(1)), _f(X(0)), _f(Y(-3)), _f(X(4)), _f(Y(1))))
    elif sex == "male":
        out += ('<ellipse class="health_anatomy" data-part="%sscrotum" cx="%s" cy="%s" '
                'rx="%s" ry="%s"></ellipse>'
                % (p, _f(X(0)), _f(Y(10)), _f(Z(16)), _f(Z(10))))
        if fine:
            out += ('<ellipse class="health_anatomy_line" data-part="%stestis_left" '
                    'cx="%s" cy="%s" rx="%s" ry="%s"></ellipse>'
                    % (p, _f(X(-9)), _f(Y(11)), _f(Z(5)), _f(Z(6))))
            out += ('<ellipse class="health_anatomy_line" data-part="%stestis_right" '
                    'cx="%s" cy="%s" rx="%s" ry="%s"></ellipse>'
                    % (p, _f(X(9)), _f(Y(11)), _f(Z(5)), _f(Z(6))))
        out += ('<path class="health_anatomy" data-part="%spenis" d="M %s %s '
                'Q %s %s %s %s Q %s %s %s %s L %s %s Q %s %s %s %s '
                'Q %s %s %s %s Z"></path>'
                % (p, _f(X(-5.5)), _f(Y(-10)),
                   _f(X(-5.5)), _f(Y(-14)), _f(X(0)), _f(Y(-14)),
                   _f(X(5.5)), _f(Y(-14)), _f(X(5.5)), _f(Y(-10)),
                   _f(X(5.5)), _f(Y(6)),
                   _f(X(5.5)), _f(Y(11)), _f(X(0)), _f(Y(11)),
                   _f(X(-5.5)), _f(Y(11)), _f(X(-5.5)), _f(Y(6))))
        out += ('<ellipse class="health_anatomy" data-part="%sglans" cx="%s" cy="%s" '
                'rx="%s" ry="%s"></ellipse>'
                % (p, _f(X(0)), _f(Y(10)), _f(Z(7)), _f(Z(6.2))))
        if fine:
            out += ('<path class="health_anatomy_line" d="M %s %s Q %s %s %s %s"></path>'
                    % (_f(X(-4.5)), _f(Y(7)), _f(X(0)), _f(Y(4)), _f(X(4.5)), _f(Y(7))))
    else:
        out += ('<path class="health_anatomy" data-part="%sgenitals" d="M %s %s '
                'Q %s %s %s %s Q %s %s %s %s Q %s %s %s %s Z"></path>'
                % (p, _f(X(-12)), _f(Y(-4)), _f(X(0)), _f(Y(-9)), _f(X(12)), _f(Y(-4)),
                   _f(X(12)), _f(Y(14)), _f(X(0)), _f(Y(23)),
                   _f(X(-12)), _f(Y(14)), _f(X(-12)), _f(Y(-4))))
        out += ('<path class="health_anatomy_line" d="M %s %s L %s %s"></path>'
                % (_f(X(0)), _f(Y(3)), _f(X(0)), _f(Y(17))))
    return out


def health_body_anatomy(g, view):
    """Chest and external reproductive anatomy on the whole-body figure."""
    if view == "back":
        return ""
    c = g["cx"]
    sex = g["sex"] or "neutral"
    half = g["chestHalf"]
    cy = g["chestY"] + 4.0
    out = ""

    def arc(sign, k, lift, close):
        x0 = c + sign * half * 0.9 * k
        x1 = c + sign * half * 1.02 * k
        x2 = c + sign * half * 0.36 * k
        x3 = c + sign * half * 0.08 * k
        x4 = c + sign * 1.5
        d = ("M %s %s Q %s %s %s %s Q %s %s %s %s"
             % (_f(x0), _f(cy + lift), _f(x1), _f(cy + lift + 18 * k),
                _f(x2), _f(cy + lift + 20 * k), _f(x3), _f(cy + lift + 16 * k),
                _f(x4), _f(cy + lift + 3)))
        if close:
            d += " L %s %s Z" % (_f(x0), _f(cy + lift))
        return d

    if sex in ("female", "neutral"):
        k = 1.0 if sex == "female" else 0.78
        lift = -2.0 if sex == "female" else 0.0
        for i in (-1, 1):
            side = "left" if i < 0 else "right"
            out += '<path class="health_anatomy_soft" d="%s"></path>' % arc(i, k, lift, True)
            out += ('<path class="health_anatomy_line" data-part="body_breast_%s" d="%s"></path>'
                    % (side, arc(i, k, lift, False)))
            out += ('<circle class="health_feature" data-part="body_nipple_%s" cx="%s" cy="%s" r="%s"></circle>'
                    % (side, _f(c + i * half * 0.45 * k), _f(cy + lift + 12 * k),
                       "1.5" if sex == "female" else "1.2"))
    else:
        for j in (-1, 1):
            side = "left" if j < 0 else "right"
            out += ('<path class="health_anatomy_line" data-part="body_pec_%s" d="M %s %s Q %s %s %s %s"></path>'
                    % (side, _f(c + j * half * 0.86), _f(cy + 4), _f(c + j * half * 0.5),
                       _f(cy + 16), _f(c + j * 2), _f(cy + 8)))
            out += ('<circle class="health_feature" data-part="body_nipple_%s" cx="%s" cy="%s" r="1.2"></circle>'
                    % (side, _f(c + j * half * 0.48), _f(cy + 12)))
    out += health_genital_art(sex, c, g["hipY"] + 5.0, 0.5, "body_")
    return out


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


def health_wear_line(cls, x1, y1, x2, y2, w):
    return ('<line class="%s" x1="%s" y1="%s" x2="%s" y2="%s" stroke-width="%s" '
            'style="stroke-width:%s" stroke-linecap="round"></line>') % (
        cls, _f(x1), _f(y1), _f(x2), _f(y2), _f(w), _f(w))


def health_wear_capsule(x1, y1, x2, y2, w, fabric):
    pts = 'x1="%s" y1="%s" x2="%s" y2="%s"' % (_f(x1), _f(y1), _f(x2), _f(y2))
    return ('<line class="health_wear_outline" %s stroke-width="%s" style="stroke-width:%s"></line>'
            '<line class="health_wear_fabric %s" %s stroke-width="%s" style="stroke-width:%s"></line>'
            ) % (pts, _f(w + 4.2), _f(w + 4.2), fabric or "", pts, _f(w), _f(w))


def health_wear_tube(pts, cls):
    d = ""
    p = pts[0]
    d = "M %s %s" % (_f(p[0] - p[2] / 2.0), _f(p[1]))
    for p in pts[1:]:
        d += " L %s %s" % (_f(p[0] - p[2] / 2.0), _f(p[1]))
    p = pts[-1]
    w = p[2] / 2.0
    d += " Q %s %s %s %s" % (_f(p[0] - w), _f(p[1] + w), _f(p[0]), _f(p[1] + w))
    d += " Q %s %s %s %s" % (_f(p[0] + w), _f(p[1] + w), _f(p[0] + w), _f(p[1]))
    for p in reversed(pts[:-1]):
        d += " L %s %s" % (_f(p[0] + p[2] / 2.0), _f(p[1]))
    p = pts[0]
    w = p[2] / 2.0
    d += " Q %s %s %s %s" % (_f(p[0] + w), _f(p[1] - w), _f(p[0]), _f(p[1] - w))
    d += " Q %s %s %s %s Z" % (_f(p[0] - w), _f(p[1] - w), _f(p[0] - w), _f(p[1]))
    return '<path class="%s" d="%s"></path>' % (cls, d)


def health_wear_band(cls, x, y, w, h):
    r = min(h / 2.0, w / 2.0)
    return ('<rect class="%s" x="%s" y="%s" width="%s" height="%s" rx="%s"></rect>'
            % (cls, _f(x - w / 2.0), _f(y - h / 2.0), _f(w), _f(h), _f(r)))


def shirt_path(g, inset):
    c, sy, wy = g["cx"], g["shoulderY"], g["waistY"]
    sh = max(6.0, g["shoulderHalf"] - inset + 6.0)
    wa = max(6.0, g["waistHalf"] - inset + 6.0, sh * 0.64)
    belly = (g["belly"] or 0.0) * 0.8
    mid = max(wa + belly * 0.6, sh * 0.68)
    return ("M %s %s C %s %s %s %s %s %s Q %s %s %s %s C %s %s %s %s %s %s Z") % tuple(
        _f(v) for v in (
            c - sh, sy - 1,
            c - sh - 1, sy + 36, c - mid, wy - 28,
            c - wa, wy + 14,
            c, wy + 18, c + wa, wy + 14,
            c + mid, wy - 28, c + sh + 1, sy + 36,
            c + sh, sy - 1,
        ))


def health_garments(g, clothing, view):
    """The vector wardrobe, mirroring health.js healthGarments."""
    if not clothing:
        return ""
    c = g["cx"]
    sex = g["sex"] or "neutral"
    sy, wy, hy = g["shoulderY"], g["waistY"], g["hipY"]
    ky, ay, fy = g["kneeY"], g["ankleY"], g["footY"]
    sh, ch, wh, hh = (g["shoulderHalf"], g["chestHalf"], g["waistHalf"],
                      g["hipHalf"])
    tW, sW, uW, fW = (g["thighW"] * 2, g["shinW"] * 2,
                      g["upperArmW"] * 2, g["foreArmW"] * 2)
    has = set(x for x in clothing if x)
    s = ""

    def pelvis_cover(cls, top_inset, bottom_drop):
        top = wy + top_inset
        bot = hy + bottom_drop
        return ('<path class="%s" d="M %s %s C %s %s %s %s %s %s Q %s %s %s %s '
                'C %s %s %s %s %s %s Q %s %s %s %s Z"></path>') % tuple(
            [cls] + [_f(v) for v in (
                c - wh - 1, top,
                c - hh - 1, top + 12, c - hh, hy - 12, c - hh + 3, bot - 2,
                c, bot + 11, c + hh - 3, bot - 2,
                c + hh, hy - 12, c + hh + 1, top + 12, c + wh + 1, top,
                c, top + 8, c - wh - 1, top,
            )])

    def waistband(cls, y):
        return ('<path class="%s" d="M %s %s Q %s %s %s %s L %s %s Q %s %s %s %s Z"></path>'
                ) % tuple([cls] + [_f(v) for v in (
                    c - wh - 2, y - 4, c, y + 4, c + wh + 2, y - 4,
                    c + wh + 2, y + 2, c, y + 10, c - wh - 2, y + 2,
                )])

    if "underwear" in has:
        s += pelvis_cover("health_wear_alt", 15, 4)
        if sex == "male":
            ub = hy + (ky - hy) * 0.26
            s += health_wear_tube([[c - g["hipDx"], hy + 2, tW + 2],
                                   [c - g["kneeDx"], ub, tW + 2]], "health_wear_alt")
            s += health_wear_tube([[c + g["hipDx"], hy + 2, tW + 2],
                                   [c + g["kneeDx"], ub, tW + 2]], "health_wear_alt")
            s += health_wear_band("health_wear_trim", c - g["kneeDx"], ub + 1, tW + 3, 5)
            s += health_wear_band("health_wear_trim", c + g["kneeDx"], ub + 1, tW + 3, 5)
        else:
            s += ('<path class="health_wear_detail" d="M %s %s Q %s %s %s %s Q %s %s %s %s"></path>'
                  % (_f(c - hh + 4), _f(hy - 6), _f(c - hh * 0.5), _f(hy + 2),
                     _f(c), _f(hy + 7), _f(c + hh * 0.5), _f(hy + 2),
                     _f(c + hh - 4), _f(hy - 6)))
        s += waistband("health_wear_trim", wy + 24)

    if "bra" in has:
        by = g["chestY"] + 16
        band_w = ch + 2
        s += ('<path class="health_wear_alt" d="M %s %s Q %s %s %s %s L %s %s Q %s %s %s %s Z"></path>'
              % tuple(_f(v) for v in (
                  c - band_w, by - 3, c, by + 2, c + band_w, by - 3,
                  c + band_w, by + 4, c, by + 9, c - band_w, by + 4)))
        for bi in (-1, 1):
            bo = c + bi * (band_w - 1)
            bcup = c + bi * 3
            bmid = (bo + bcup) / 2.0
            s += ('<path class="health_wear_alt" d="M %s %s L %s %s Q %s %s %s %s L %s %s Z"></path>'
                  % tuple(_f(v) for v in (
                      bo, by - 2, bo - bi, by - 14, bmid, by - 20,
                      bcup + bi * 2, by - 10, bcup, by - 1)))
            s += health_wear_line("health_wear_fabric_alt", c + bi * sh * 0.5, sy + 3, bmid, by - 15, 3.2)
            s += ('<path class="health_wear_detail" d="M %s %s Q %s %s %s %s"></path>'
                  % (_f(bcup), _f(by - 2), _f(bmid), _f(by - 12), _f(bo - bi), _f(by - 3)))

    if "socks" in has:
        for si in (-1, 1):
            sx1 = c + si * g["kneeDx"]
            sx2 = c + si * g["ankleDx"]
            sy1 = ky + (ay - ky) * 0.55
            s += health_wear_tube([[sx1, sy1, sW + 2], [sx2, ay - 2, sW + 2]], "health_wear_alt")
            s += health_wear_band("health_wear_trim", sx1, sy1 + 1, sW + 3, 5)

    if "trousers" in has or "jeans" in has or "shorts" in has:
        denim = "jeans" in has and "trousers" not in has
        fill_cls = "health_wear_denim" if denim else "health_wear_chino"
        s += pelvis_cover(fill_cls, 6, 16)
        if "shorts" in has:
            bottom = hy + (ky - hy) * 0.42
            s += health_wear_tube([[c - g["hipDx"], hy + 2, tW + 4],
                                   [c - g["kneeDx"], bottom, tW + 4]], fill_cls)
            s += health_wear_tube([[c + g["hipDx"], hy + 2, tW + 4],
                                   [c + g["kneeDx"], bottom, tW + 4]], fill_cls)
            s += health_wear_band("health_wear_trim", c - g["kneeDx"], bottom + 1, tW + 4, 5)
            s += health_wear_band("health_wear_trim", c + g["kneeDx"], bottom + 1, tW + 4, 5)
        else:
            s += health_wear_tube([[c - g["hipDx"], hy + 2, tW + 4],
                                   [c - g["kneeDx"], ky, (tW + sW) / 2.0 + 4],
                                   [c - g["ankleDx"], ay - 4, sW + 4]], fill_cls)
            s += health_wear_tube([[c + g["hipDx"], hy + 2, tW + 4],
                                   [c + g["kneeDx"], ky, (tW + sW) / 2.0 + 4],
                                   [c + g["ankleDx"], ay - 4, sW + 4]], fill_cls)
            s += health_wear_band("health_wear_trim", c - g["ankleDx"], ay - 3, sW + 4, 5)
            s += health_wear_band("health_wear_trim", c + g["ankleDx"], ay - 3, sW + 4, 5)
        s += waistband("health_wear_trim", wy + 10)
        s += ('<path class="health_wear_detail" d="M %s %s L %s %s"></path>'
              % (_f(c), _f(wy + 18), _f(c), _f(hy - 10)))
        for pi in (-1, 1):
            px1 = c + pi * (hh - 3)
            px2 = c + pi * (hh - 12)
            s += ('<path class="health_wear_detail" d="M %s %s Q %s %s %s %s"></path>'
                  % (_f(px1), _f(wy + 18), _f(c + pi * (hh - 2)), _f(wy + 32),
                     _f(px2), _f(wy + 30)))
            if denim:
                s += ('<circle class="health_wear_button" cx="%s" cy="%s" r="1.4"></circle>'
                      % (_f(px2), _f(wy + 28)))

    if "boots" in has:
        for bt in (-1, 1):
            bx1 = c + bt * g["kneeDx"]
            bx2 = c + bt * g["ankleDx"]
            b_top = ky + (ay - ky) * 0.62
            s += health_wear_tube([[bx1, b_top, sW + 5], [bx2, ay, sW + 5]], "health_wear_leather")
            s += health_wear_band("health_wear_trim", bx1, b_top + 2, sW + 4, 5)
            s += ('<ellipse class="health_wear_sole" cx="%s" cy="%s" rx="12.5" ry="4.2"></ellipse>'
                  % (_f(c + bt * g["ankleDx"]), _f(fy + 2.6)))
            s += ('<ellipse class="health_wear_leather" cx="%s" cy="%s" rx="12" ry="6.6"></ellipse>'
                  % (_f(c + bt * g["ankleDx"]), _f(fy - 0.5)))
    elif "shoes" in has:
        for f2 in (-1, 1):
            fx = c + f2 * g["ankleDx"]
            s += ('<ellipse class="health_wear_sole" cx="%s" cy="%s" rx="12.5" ry="3.8"></ellipse>'
                  % (_f(fx), _f(fy + 3.2)))
            s += ('<ellipse class="health_wear_leather" cx="%s" cy="%s" rx="11.5" ry="6.2"></ellipse>'
                  % (_f(fx), _f(fy - 0.2)))
            s += ('<path class="health_wear_detail" d="M %s %s L %s %s M %s %s L %s %s"></path>'
                  % (_f(fx - 5), _f(fy - 3), _f(fx + 3), _f(fy - 3),
                     _f(fx - 4), _f(fy - 0.5), _f(fx + 4), _f(fy - 0.5)))

    if "shirt" in has:
        s += '<path class="health_wear" d="%s"></path>' % shirt_path(g, 4)
        for sl in (-1, 1):
            sl_ax = c + sl * (sh - 1.5)
            sl_ay = sy + 8
            sl_bx = c + sl * g["elbowDx"]
            sl_by = g["elbowY"]
            sl_t0 = _clamp(((uW + 10) / 2.0 - 8) / (sl_by - sl_ay), 0.0, 0.4)
            slx = sl_ax + (sl_bx - sl_ax) * sl_t0
            sly = sl_ay + (sl_by - sl_ay) * sl_t0
            slx2 = sl_ax + (sl_bx - sl_ax) * 0.55
            sly2 = sl_ay + (sl_by - sl_ay) * 0.55
            s += health_wear_tube([[slx, sly, uW + 10], [slx2, sly2, uW + 10]], "health_wear")
            s += health_wear_band("health_wear_trim", slx2, sly2 + 1, uW + 10, 5)
            s += ('<path class="health_wear" d="M %s %s L %s %s L %s %s Z"></path>'
                  % (_f(c + sl * 7), _f(sy + 1), _f(c + sl * 16), _f(sy + 6),
                     _f(c + sl * 5), _f(sy + 13)))
        s += ('<path class="health_wear_detail" d="M %s %s Q %s %s %s %s"></path>'
              % (_f(c - 8), _f(sy + 4), _f(c), _f(sy + 15), _f(c + 8), _f(sy + 4)))
        s += ('<path class="health_wear_detail" d="M %s %s L %s %s"></path>'
              % (_f(c), _f(sy + 12), _f(c), _f(wy - 3)))
        for bt2 in range(3):
            s += ('<circle class="health_wear_button" cx="%s" cy="%s" r="1.9"></circle>'
                  % (_f(c), _f(sy + (wy - sy) * (0.32 + bt2 * 0.2))))
        pock_x = c + ch * 0.36
        pock_y = sy + 34
        s += ('<path class="health_wear_detail" d="M %s %s L %s %s L %s %s Q %s %s %s %s Z"></path>'
              % (_f(pock_x), _f(pock_y), _f(pock_x + 11), _f(pock_y),
                 _f(pock_x + 11), _f(pock_y + 11), _f(pock_x + 5.5), _f(pock_y + 14),
                 _f(pock_x), _f(pock_y + 11)))

    if "sweater" in has:
        sw_h = max(4.0, wh - 1)
        s += '<path class="health_wear" d="%s"></path>' % shirt_path(g, 2)
        s += ('<path class="health_wear_trim" d="M %s %s Q %s %s %s %s L %s %s Q %s %s %s %s Z"></path>'
              % tuple(_f(v) for v in (
                  c - sw_h, wy - 9, c, wy - 2, c + sw_h, wy - 9,
                  c + sw_h + 1, wy + 1, c, wy + 8, c - sw_h - 1, wy + 1)))
        s += ('<rect class="health_wear_trim" x="%s" y="%s" width="22" height="9" rx="4.5"></rect>'
              % (_f(c - 11), _f(sy - 1)))
        for rib in (-2, -1, 0, 1, 2):
            s += health_wear_line("health_wear_detail", c + rib * (sw_h * 0.4),
                                  wy - 7 + abs(rib) * 0.6, c + rib * (sw_h * 0.4), wy + 1, 1.2)
        for sw in (-1, 1):
            s += health_wear_tube([[c + sw * (sh - 2), sy + 8, uW + 8],
                                   [c + sw * g["elbowDx"], g["elbowY"], (uW + fW) / 2.0 + 8],
                                   [c + sw * g["wristDx"], g["wristY"], fW + 8]], "health_wear")
            s += health_wear_band("health_wear_trim", c + sw * g["wristDx"], g["wristY"] - 1, fW + 8, 5.5)

    if "jacket" in has:
        jsh = max(6.0, sh - 2)
        jwa = max(6.0, wh + 1)
        jbelly = (g["belly"] or 0.0) * 0.8
        for jk in (-1, 1):
            jd = ("M %s %s C %s %s %s %s %s %s L %s %s L %s %s L %s %s Z") % tuple(
                _f(v) for v in (
                    c + jk * jsh, sy + 4,
                    c + jk * (jsh + 1), sy + 36, c + jk * (jwa + jbelly * 0.6), wy - 28,
                    c + jk * jwa, wy, c + jk * 4, wy, c + jk * 4, sy + 24,
                    c + jk * jsh * 0.5, sy + 4))
            s += '<path class="health_wear_alt" d="%s"></path>' % jd
            s += ('<path class="health_wear_trim" d="M %s %s L %s %s L %s %s L %s %s Z"></path>'
                  % tuple(_f(v) for v in (
                      c + jk * jsh * 0.5, sy + 4, c + jk * (jsh * 0.22), sy + 18,
                      c + jk * 4, sy + 24, c + jk * 8, sy + 10)))
            s += health_wear_line("health_wear_detail", c + jk * 12, wy - 18,
                                  c + jk * (jwa - 2), wy - 14, 1.2)
            s += health_wear_tube([[c + jk * (sh - 2), sy + 8, uW + 5],
                                   [c + jk * g["elbowDx"], g["elbowY"], (uW + fW) / 2.0 + 5],
                                   [c + jk * g["wristDx"], g["wristY"], fW + 5]], "health_wear_alt")
            s += health_wear_band("health_wear_trim", c + jk * g["wristDx"], g["wristY"] - 1, fW + 5, 5.5)

    if "scarf" in has:
        ny = (g["chinY"] + sy) / 2.0
        s += health_wear_capsule(c + 8, ny + 8, c + 13, g["chestY"] - 12, 8, "health_wear_fabric_alt")
        s += health_wear_band("health_wear_trim", c + 13, g["chestY"] - 11, 9, 4)
        s += ('<rect class="health_wear_alt" x="%s" y="%s" width="32" height="12" rx="6"></rect>'
              % (_f(c - 16), _f(ny - 2)))
        s += ('<path class="health_wear_detail" d="M %s %s Q %s %s %s %s"></path>'
              % (_f(c - 11), _f(ny + 4), _f(c), _f(ny + 8), _f(c + 11), _f(ny + 4)))

    if "gloves" in has:
        for gl in (-1, 1):
            s += ('<ellipse class="health_wear_alt" cx="%s" cy="%s" rx="8.6" ry="10.4"></ellipse>'
                  % (_f(c + gl * g["handDx"]), _f(g["handY"] + 1)))
            s += health_wear_band("health_wear_trim", c + gl * g["handDx"], g["handY"] - 9.5, 15, 5)

    if "hat" in has:
        top = g["headCy"] - g["headRy"]
        s += ('<path class="health_wear" d="M %s %s Q %s %s %s %s Q %s %s %s %s Z"></path>'
              % tuple(_f(v) for v in (
                  c - g["headRx"] - 1, top + 2, c - g["headRx"], top - 16, c, top - 17,
                  c + g["headRx"], top - 16, c + g["headRx"] + 1, top + 2)))
        s += ('<rect class="health_wear_trim" x="%s" y="%s" width="%s" height="8" rx="4"></rect>'
              % (_f(c - g["headRx"] - 2), _f(top - 1), _f(g["headRx"] * 2 + 4)))
        s += ('<circle class="health_wear_trim" cx="%s" cy="%s" r="4.2"></circle>'
              % (_f(c), _f(top - 19)))

    if "glasses" in has and view != "back":
        ey = g["headCy"] - 1
        s += ('<circle class="health_glasses_lens" cx="%s" cy="%s" r="6.4"></circle>'
              % (_f(c - 9), _f(ey)))
        s += ('<circle class="health_glasses_lens" cx="%s" cy="%s" r="6.4"></circle>'
              % (_f(c + 9), _f(ey)))
        s += ('<path class="health_glasses_frame" d="M %s %s L %s %s"></path>'
              % (_f(c - 2.6), _f(ey), _f(c + 2.6), _f(ey)))
        s += ('<path class="health_glasses_frame" d="M %s %s L %s %s"></path>'
              % (_f(c - 15.4), _f(ey - 1), _f(c - g["headRx"]), _f(ey - 2)))
        s += ('<path class="health_glasses_frame" d="M %s %s L %s %s"></path>'
              % (_f(c + 15.4), _f(ey - 1), _f(c + g["headRx"]), _f(ey - 2)))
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
                'C %s %s %s %s %s %s C %s %s %s %s %s %s Z"></path>'
            ) % tuple([hair] + [_f(v) for v in (
                c - g["headRx"] - 1, g["headCy"] - 2,
                c - g["headRx"] - 1, top - 1, c - g["headRx"] * 0.55, top - 4, c, top - 4,
                c + g["headRx"] * 0.55, top - 4, c + g["headRx"] + 1, top - 1,
                c + g["headRx"] + 1, g["headCy"] - 2,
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
        hs = g["headRx"] / 27.0 or 1.0
        curls = [
            [c, top + 0.5 * hs, 7 * hs], [c - 10.5 * hs, top + 4 * hs, 5.8 * hs],
            [c + 10.5 * hs, top + 4 * hs, 5.8 * hs],
            [c - g["headRx"] + 2, g["headCy"] - 9, 4.8 * hs],
            [c + g["headRx"] - 2, g["headCy"] - 9, 4.8 * hs],
            [c - 8 * hs, top + 9 * hs, 4.2 * hs], [c + 8 * hs, top + 9 * hs, 4.2 * hs],
        ]
        for cx, cy, r in curls:
            out["front"] += ('<circle class="health_hair" %s cx="%s" cy="%s" r="%s"></circle>'
                             % (hair, _f(cx), _f(cy), _f(r)))
        out["front"] += ('<path class="health_hair_glint" d="M %s %s Q %s %s %s %s"></path>'
                         % (_f(c - 4), _f(top + 0.5), _f(c + 1), _f(top - 1.5),
                            _f(c + 5), _f(top + 1)))
    return out


def health_figure_layer(layer):
    if layer in ("skeleton", "bones", "skeletal"):
        return "skeletal"
    if layer in ("skin", "nervous", "clothes"):
        return layer
    return "clothes"


def health_nervous_art(g, view):
    c = g["cx"]
    s = ""
    s += ('<ellipse class="health_nerve_brain" data-part="brain" cx="%s" cy="%s" rx="%s" ry="%s"></ellipse>'
          % (_f(c), _f(g["headCy"] - g["headRy"] * 0.38), _f(g["headRx"] * 0.6), _f(g["headRy"] * 0.4)))
    s += ('<path class="health_nerve_line" data-part="brainstem" d="M %s %s L %s %s"></path>'
          % (_f(c), _f(g["headCy"] + g["headRy"] * 0.1), _f(c), _f(g["chinY"] + 6)))
    s += ('<path class="health_nerve_line" data-part="spinal_cord" d="M %s %s L %s %s"></path>'
          % (_f(c), _f(g["chinY"]), _f(c), _f(g["pelvisY"] + 8)))
    for side in (-1, 1):
        s += ('<path class="health_nerve_line" data-part="nerve_arm" d="M %s %s L %s %s L %s %s L %s %s L %s %s"></path>'
              % tuple(_f(v) for v in (
                  c, g["chestY"],
                  c + side * (g["shoulderHalf"] - 1), g["shoulderY"] + 8,
                  c + side * g["elbowDx"], g["elbowY"],
                  c + side * g["wristDx"], g["wristY"],
                  c + side * g["handDx"], g["handY"])))
        s += ('<path class="health_nerve_line" data-part="nerve_leg" d="M %s %s L %s %s L %s %s L %s %s L %s %s"></path>'
              % tuple(_f(v) for v in (
                  c, g["pelvisY"],
                  c + side * g["hipDx"], g["hipY"] + 4,
                  c + side * g["kneeDx"], g["kneeY"],
                  c + side * g["ankleDx"], g["ankleY"],
                  c + side * g["ankleDx"], g["footY"])))
        for rib in range(3):
            ry = g["shoulderY"] + 30 + rib * 18
            s += ('<path class="health_nerve_line" d="M %s %s L %s %s"></path>'
                  % (_f(c), _f(ry), _f(c + side * g["chestHalf"] * 0.72), _f(ry + 6)))
    dots = [(c, g["headCy"] - g["headRy"] * 0.38), (c, g["chestY"]), (c, g["pelvisY"]),
            (c - g["elbowDx"], g["elbowY"]), (c + g["elbowDx"], g["elbowY"]),
            (c - g["kneeDx"], g["kneeY"]), (c + g["kneeDx"], g["kneeY"])]
    for dx, dy in dots:
        s += ('<circle class="health_nerve_dot" cx="%s" cy="%s" r="2.2"></circle>'
              % (_f(dx), _f(dy)))
    return s


def health_bone_segment(x1, y1, x2, y2, w):
    pts = 'x1="%s" y1="%s" x2="%s" y2="%s" stroke-linecap="round"' % (
        _f(x1), _f(y1), _f(x2), _f(y2))
    return (
        '<line class="health_bone_outline" %s stroke-width="%s" style="stroke-width:%s"></line>'
        '<line class="health_bone_shaft" %s stroke-width="%s" style="stroke-width:%s"></line>'
    ) % (pts, _f(w + 3.2), _f(w + 3.2), pts, _f(w), _f(w))


def health_skeleton_art(g, view, gaze):
    """Whole-body skeleton layer: same element and class counts as health.js."""
    c = g["cx"]
    headRx, headRy, headCy, chinY = g["headRx"], g["headRy"], g["headCy"], g["chinY"]
    sy, hy = g["shoulderY"], g["hipY"]
    s = ""
    s += ('<ellipse class="health_bone" data-part="skull" cx="%s" cy="%s" rx="%s" ry="%s"></ellipse>'
          % (_f(c), _f(headCy), _f(round(headRx * 0.92, 2)), _f(round(headRy * 0.92, 2))))
    jaw_top = headCy + headRy * 0.18
    jaw_mid = headCy + headRy * 0.42
    s += ('<path class="health_bone" data-part="jaw" d="M %s %s Q %s %s %s %s '
          'Q %s %s %s %s L %s %s Q %s %s %s %s Z"></path>' % tuple(_f(v) for v in (
              c - headRx * 0.62, jaw_top,
              c - headRx * 0.58, chinY + 1, c, chinY + 2,
              c + headRx * 0.58, chinY + 1, c + headRx * 0.62, jaw_top,
              c + headRx * 0.38, jaw_mid,
              c, chinY - 4, c - headRx * 0.38, jaw_mid)))
    if view == "front":
        s += ('<ellipse class="health_bone_soft" cx="%s" cy="%s" rx="8" ry="7"></ellipse>'
              % (_f(c - 9), _f(headCy - 1)))
        s += ('<ellipse class="health_bone_soft" cx="%s" cy="%s" rx="8" ry="7"></ellipse>'
              % (_f(c + 9), _f(headCy - 1)))
        s += health_eye(g, -1, c, gaze)
        s += health_eye(g, 1, c, gaze)
        s += ('<path class="health_feature" data-part="nose" d="M %s %s L %s %s L %s %s Z"></path>'
              % (_f(c), _f(headCy + 3.4), _f(c - 2.2), _f(headCy + 7.2),
                 _f(c + 2.2), _f(headCy + 7.2)))
        s += ('<path class="health_bone_line" d="M %s %s L %s %s"></path>'
              % (_f(c - 6.5), _f(headCy + 12), _f(c + 6.5), _f(headCy + 12)))
        for t in (-1, 0, 1):
            s += ('<path class="health_bone_line" d="M %s %s L %s %s"></path>'
                  % (_f(c + t * 3), _f(headCy + 10), _f(c + t * 3), _f(headCy + 14.4)))
    else:
        s += ('<path class="health_bone_line" d="M %s %s Q %s %s %s %s"></path>'
              % (_f(c), _f(headCy - headRy * 0.72), _f(c - 2), _f(headCy),
                 _f(c), _f(headCy + headRy * 0.6)))
        s += ('<path class="health_bone_line" d="M %s %s Q %s %s %s %s"></path>'
              % (_f(c - headRx * 0.62), _f(headCy + 2), _f(c), _f(headCy + 6),
                 _f(c + headRx * 0.62), _f(headCy + 2)))
    for i in range(3):
        vy = chinY + 4 + i * 4.2
        s += ('<rect class="health_bone" x="%s" y="%s" width="8" height="3.6" rx="1.8"></rect>'
              % (_f(c - 4), _f(vy)))
    spine_top, spine_bot = sy + 12, hy - 8
    for sp in range(10):
        spy = spine_top + (spine_bot - spine_top) * sp / 9.0
        s += ('<rect class="health_bone" data-part="spine" x="%s" y="%s" width="7.2" height="6" rx="2.4"></rect>'
              % (_f(c - 3.6), _f(spy)))
    ph = g["hipHalf"]
    for side in (-1, 1):
        wing = ("M %s %s Q %s %s %s %s Q %s %s %s %s L %s %s Q %s %s %s %s Z" % tuple(_f(v) for v in (
            c + side * 4, hy - 14,
            c + side * ph * 0.85, hy - 17, c + side * ph * 1.02, hy - 5,
            c + side * ph * 1.04, hy + 3, c + side * ph * 0.56, hy + 8,
            c + side * ph * 0.30, hy + 1,
            c + side * ph * 0.20, hy - 6, c + side * 4, hy - 3)))
        s += '<path class="health_bone" data-part="pelvis" d="%s"></path>' % wing
        s += ('<ellipse class="health_bone_line" cx="%s" cy="%s" rx="4" ry="5"></ellipse>'
              % (_f(c + side * ph * 0.58), _f(hy + 2)))
    s += ('<path class="health_bone_soft" data-part="sacrum" d="M %s %s Q %s %s %s %s '
          'L %s %s Q %s %s %s %s Z"></path>' % tuple(_f(v) for v in (
              c - 5, hy - 12, c, hy - 16, c + 5, hy - 12,
              c + 3, hy + 6, c, hy + 10, c - 3, hy + 6)))
    for r in range(4):
        ryy = sy + 28 + r * 9.5
        half = g["chestHalf"] * (1.0 - r * 0.07)
        for rs in (-1, 1):
            rib = ("M %s %s Q %s %s %s %s Q %s %s %s %s" % tuple(_f(v) for v in (
                c + rs * 3.5, ryy,
                c + rs * (half + 4), ryy + 1, c + rs * half * 0.78, ryy + 11,
                c + rs * half * 0.4, ryy + 15, c + rs * 3.5, ryy + 14)))
            s += ('<path class="health_bone_outline" d="%s" stroke-width="5.4" '
                  'style="stroke-width:5.4"></path>' % rib)
            s += '<path class="health_bone_rib" d="%s"></path>' % rib
    if view == "front":
        s += ('<rect class="health_bone" data-part="sternum" x="%s" y="%s" width="7" height="44" rx="3.2"></rect>'
              % (_f(c - 3.5), _f(sy + 26)))
    else:
        for sc in (-1, 1):
            scap = ("M %s %s L %s %s Q %s %s %s %s Z" % tuple(_f(v) for v in (
                c + sc * 10, sy + 24,
                c + sc * (g["chestHalf"] * 0.78), sy + 30,
                c + sc * (g["chestHalf"] * 0.82), sy + 52,
                c + sc * 14, sy + 66)))
            s += ('<path class="health_bone" data-part="shoulder_blade_%s" d="%s"></path>'
                  % ("left" if sc < 0 else "right", scap))
    for a in (-1, 1):
        shX, shY = c + a * (g["shoulderHalf"] - 2), sy + 10
        elX, elY = c + a * g["elbowDx"], g["elbowY"]
        wrX, wrY = c + a * g["wristDx"], g["wristY"]
        haX, haY = c + a * g["handDx"], g["handY"]
        s += health_bone_segment(shX, shY, elX, elY, max(4.2, g["upperArmW"] * 0.6))
        s += health_bone_segment(elX, elY, wrX, wrY, max(3.8, g["foreArmW"] * 0.6))
        s += '<circle class="health_bone" cx="%s" cy="%s" r="4.2"></circle>' % (_f(shX), _f(shY))
        s += '<circle class="health_bone" cx="%s" cy="%s" r="3.4"></circle>' % (_f(elX), _f(elY))
        s += '<circle class="health_bone" cx="%s" cy="%s" r="2.8"></circle>' % (_f(wrX), _f(wrY))
        s += ('<ellipse class="health_bone" data-part="hand" cx="%s" cy="%s" rx="4.8" ry="6"></ellipse>'
              % (_f(haX), _f(haY)))
        for f in (-1, 0, 1):
            s += ('<line class="health_bone_shaft" x1="%s" y1="%s" x2="%s" y2="%s" '
                  'stroke-width="2.2" style="stroke-width:2.2" stroke-linecap="round"></line>'
                  % (_f(haX + f * 2.2), _f(haY + 4), _f(haX + f * 2.6), _f(haY + 9.4)))
    for l in (-1, 1):
        hpX, hpY = c + l * g["hipDx"], hy + 2
        knX, knY = c + l * g["kneeDx"], g["kneeY"]
        anX, anY = c + l * g["ankleDx"], g["ankleY"]
        s += health_bone_segment(hpX, hpY, knX, knY, max(5.2, g["thighW"] * 0.58))
        s += health_bone_segment(knX, knY, anX, anY, max(4.4, g["shinW"] * 0.58))
        s += '<circle class="health_bone" cx="%s" cy="%s" r="4.2"></circle>' % (_f(hpX), _f(hpY))
        s += '<circle class="health_bone_soft" cx="%s" cy="%s" r="4.4"></circle>' % (_f(knX), _f(knY))
        s += '<circle class="health_bone" cx="%s" cy="%s" r="3.2"></circle>' % (_f(anX), _f(anY))
        s += ('<ellipse class="health_bone" data-part="foot" cx="%s" cy="%s" rx="8.6" ry="4.8"></ellipse>'
              % (_f(anX), _f(g["footY"])))
        for t2 in (-1, 0, 1):
            s += ('<circle class="health_bone" data-part="toe" cx="%s" cy="%s" r="1.4"></circle>'
                  % (_f(anX + t2 * 4.2), _f(g["footY"] + 3.2)))
    return s


def health_figure_art(profile, view="front", clothing=None, gaze=None, layer="clothes"):
    view = "back" if view == "back" else "front"
    layer = health_figure_layer(layer)
    g = health_geom(profile or {})
    c = g["cx"]
    s = ""
    s += ('<ellipse class="health_shadow" cx="%s" cy="%s" rx="%s" ry="5"></ellipse>'
          % (_f(c), _f(g["footY"] + 8.5), _f(min(46.0, g["ankleDx"] + 18.0))))
    if layer == "skeletal":
        s += health_skeleton_art(g, view, gaze)
        return s, g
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
    # chest and reproductive anatomy (front only), under the clothes
    s += health_body_anatomy(g, view)
    s += health_hand(c - g["handDx"], g["handY"], -1)
    s += health_hand(c + g["handDx"], g["handY"], 1)
    s += health_foot(c - g["ankleDx"], g["footY"])
    s += health_foot(c + g["ankleDx"], g["footY"])
    s += health_garments(g, clothing if layer == "clothes" else [], view)
    if layer == "nervous":
        s += health_nervous_art(g, view)
    return s, g


def figure_svg(profile=None, view="front", clothing=None, glow=None, markers=None,
               gaze=None, layer="clothes"):
    """Build Health whole-body SVG text, including optional glows/markers and eye gaze."""
    view = "back" if view == "back" else "front"
    layer = health_figure_layer(layer)
    art, g = health_figure_art(profile, view, clothing, gaze, layer)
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
        layer = state.get("layer")
        if layer is None:
            layer = state.get("healthLayer", "clothes")
        svg_text = figure_svg(
            profile or {}, view=view, clothing=clothing or ["shirt", "trousers", "socks", "shoes"],
            glow=state.get("glow"), markers=state.get("markers"),
            gaze=state.get("gaze") or state.get("look"), layer=layer)
    render_state = dict(state)
    render_state.setdefault("style_map", HEALTH_STYLE_MAP)
    return face_cairo.render_surface(svg_text, render_state, width, height)


def surface_to_png(surface, path):
    surface.flush()
    surface.write_to_png(str(path))
    return path
