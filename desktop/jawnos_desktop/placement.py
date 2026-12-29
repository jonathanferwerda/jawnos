"""Pure placement rules for the floating Jawn.

The native widget cannot see inside the JawnOS page: the music player is an
in-page window, not a separate X11 window. The page reports those rectangles and
the companion's ranked spots; this module turns them into a screen position.
It has no GTK, X11 or network imports, so the rules can be tested on a machine
without the desktop stack.
"""

import math
import os

DEFAULT_TOP = 40
DEFAULT_BOTTOM = 8
DEFAULT_STEP = 24
DEFAULT_MARGIN = 6

# The page posts an unchanged layout heartbeat every 30 s
# (THEJAWN_VOICE_LAYOUT_BEAT_MS in public/js/manager/thejawn_companion.js). A
# layout report stays live for one heartbeat plus scheduling/network slack, so a
# focused, still page never reads as stale between heartbeats while a closed or
# frozen page still hands the glass over after this window.
LAYOUT_HEARTBEAT_SECONDS = 30.0
LAYOUT_FRESH_SECONDS = 40.0
LAYOUT_BEAT_FILENAME = "voice-widget-layout.beat"


def box(left, top, width, height):
    return {
        "left": float(left),
        "top": float(top),
        "right": float(left) + float(width),
        "bottom": float(top) + float(height),
    }


def overlaps(a, b, margin=0):
    margin = max(0.0, float(margin))
    return not (a["right"] + margin <= b["left"]
                or a["left"] - margin >= b["right"]
                or a["bottom"] + margin <= b["top"]
                or a["top"] - margin >= b["bottom"])


def is_soft(obstacle):
    """True for the soft tier: text and pictures he may stand on.

    Windows and clickable controls are hard; the page and the OS readers tag
    text/pictures as ``kind == "text"`` (weight 1). A full-screen page
    background is soft too, so it must never read as the whole desk being
    covered.
    """
    return str((obstacle or {}).get("kind") or "").strip().lower() == "text"


def gap(a, b):
    """The shortest distance between two rectangles; 0 when they overlap."""
    dx = max(0.0, max(a["left"], b["left"]) - min(a["right"], b["right"]))
    dy = max(0.0, max(a["top"], b["top"]) - min(a["bottom"], b["bottom"]))
    return math.hypot(dx, dy)


def overlap_area(a, b):
    width = max(0.0, min(a["right"], b["right"]) - max(a["left"], b["left"]))
    height = max(0.0, min(a["bottom"], b["bottom"]) - max(a["top"], b["top"]))
    return width * height


def clamp(value, low, high):
    if high < low:
        high = low
    return max(low, min(float(value), high))


def obstacle_signature(obstacles):
    """A stable snapshot of the windows a manual drop was made against.

    The page's window list can arrive in a different order, so sort it. The
    rounded rectangles and app name are what matter; the active flag is left
    out because bringing another app forward is not a window moving onto him.
    """
    return tuple(sorted(
        (round(float(item.get("left", 0))),
         round(float(item.get("top", 0))),
         round(float(item.get("right", 0))),
         round(float(item.get("bottom", 0))),
         str(item.get("app") or ""))
        for item in obstacles or []))


def _over(over):
    # The overshoot past each glass edge the box may take, in pixels: the
    # rig's transparent padding around the painted figure. Clamping by the
    # visible figure lets the character touch the edge, ring off-screen.
    over = over or {}
    return {
        "left": max(0.0, float(over.get("left") or 0)),
        "top": max(0.0, float(over.get("top") or 0)),
        "right": max(0.0, float(over.get("right") or 0)),
        "bottom": max(0.0, float(over.get("bottom") or 0)),
    }


def viewport_origin(screen):
    """The screen point where the browser viewport starts, in screen pixels.

    The page reports both the outer window's screen position/chrome and the
    exact viewport origin measured from a live pointer event. Prefer the exact
    origin: an embedded WebView can sit under the shell's own bars, which the
    outer window numbers do not include. Older reports fall back to the same
    half-chrome/whole-chrome estimate the widget has always used.
    """
    screen = screen or {}
    try:
        if (screen.get("viewport_x") is not None
                and screen.get("viewport_y") is not None):
            x = float(screen.get("viewport_x"))
            y = float(screen.get("viewport_y"))
            if math.isfinite(x) and math.isfinite(y):
                return x, y
    except (TypeError, ValueError):
        pass
    x = (float(screen.get("x") or 0)
         + max(0.0, float(screen.get("chrome_x") or 0)) / 2.0)
    y = (float(screen.get("y") or 0)
         + max(0.0, float(screen.get("chrome_y") or 0)))
    return x, y


def origin_for_spot(left, top, alloc_x, alloc_y, vw, vh, width, height,
                    over=None):
    """The window origin that puts the face at (left, top) on the glass.

    A remembered spot is a face position; the window adds the face's offset
    inside it (the row puts the bubble beside the face). The transparent
    padding may hang past an edge, so the clamp uses the visible figure.
    """
    o = _over(over)
    left = clamp(left, -o["left"], max(0.0, vw - width + o["right"]))
    top = clamp(top, -o["top"], max(0.0, vh - height + o["bottom"]))
    return (int(round(left - float(alloc_x))),
            int(round(top - float(alloc_y))))


BUBBLE_GAP = 12
BUBBLE_MARGIN = 16


def bubble_side(face_x, face_w, bubble_w, screen_w, gap=BUBBLE_GAP,
                 margin=BUBBLE_MARGIN):
    """Which side of the face the bubble can open on without leaving the glass.

    The row's margins are part of the window, so the right side needs
    margin + face + gap + bubble + margin and the left side needs
    margin + bubble + gap + face + margin. A face near the right edge flips
    the bubble to its left; a screen too narrow for both keeps the face on
    the glass by putting the bubble to the right of it.
    """
    face_x = float(face_x)
    face_w = max(0.0, float(face_w or 0))
    bubble_w = max(0.0, float(bubble_w or 0))
    screen_w = float(screen_w or 0)
    if screen_w <= 0:
        return "right"
    gap = max(0.0, float(gap))
    margin = max(0.0, float(margin))
    total = margin * 2 + face_w + gap + bubble_w
    if screen_w < total:
        return "right"
    right_ok = face_x + face_w + gap + bubble_w + margin <= screen_w
    left_ok = face_x - margin - gap - bubble_w >= 0
    if right_ok and not left_ok:
        return "right"
    if left_ok and not right_ok:
        return "left"
    if right_ok and left_ok:
        return "right"
    right_room = screen_w - (face_x + face_w)
    left_room = face_x
    return "right" if right_room >= left_room else "left"


def anchor_window_origin(face_x, face_y, alloc_x, alloc_y,
                         window_w, window_h, screen_w, screen_h):
    """Window origin that keeps the face under (face_x, face_y), clamped so
    the whole bubble/face window stays on the glass whenever it can fit."""
    left = int(round(float(face_x) - float(alloc_x)))
    top = int(round(float(face_y) - float(alloc_y)))
    if screen_w > 0 and window_w > 0:
        left = max(0, min(left, max(0, int(screen_w) - int(window_w))))
    if screen_h > 0 and window_h > 0:
        top = max(0, min(top, max(0, int(screen_h) - int(window_h))))
    return left, top


def default_spots(vw, vh, width, height, top=DEFAULT_TOP, bottom=DEFAULT_BOTTOM,
                  over=None):
    """The corners, in the order a fresh widget tries them."""
    o = _over(over)
    right = vw - width + o["right"]
    low = max(top - o["top"], vh - height - bottom + o["bottom"])
    return [
        {"left": right, "top": low, "count": 3},
        {"left": -o["left"], "top": low, "count": 2},
        {"left": right, "top": top - o["top"], "count": 1},
        {"left": -o["left"], "top": top - o["top"], "count": 0},
    ]


def _prepared(spots, vw, vh, width, height, top, bottom, over=None):
    o = _over(over)
    out = []
    for spot in spots or []:
        try:
            left = clamp(spot.get("left", 0), -o["left"],
                         max(-o["left"], vw - width + o["right"]))
            at = clamp(spot.get("top", top), top - o["top"],
                       max(top - o["top"], vh - height - bottom + o["bottom"]))
        except (TypeError, ValueError):
            continue
        out.append({
            "left": left,
            "top": at,
            "count": int(spot.get("count") or 0),
            "last": float(spot.get("last") or 0),
        })
    return out


def _score(candidate, obstacles, current):
    hit_weight = 0.0
    active_hit = False
    soft_hit = False
    clearance = 100000.0
    for obstacle in obstacles:
        if is_soft(obstacle):
            if overlaps(candidate, obstacle, 0):
                soft_hit = True
            continue
        if overlaps(candidate, obstacle, 0):
            hit_weight += overlap_area(candidate, obstacle) * float(
                obstacle.get("weight") or 1)
            if obstacle.get("active"):
                active_hit = True
        clearance = min(clearance, gap(candidate, obstacle))
    distance = math.hypot(candidate["left"] - current["left"],
                          candidate["top"] - current["top"])
    return hit_weight, active_hit, soft_hit, clearance, distance


def choose_spot(current, spots, obstacles, vw, vh, width, height,
                top=DEFAULT_TOP, bottom=DEFAULT_BOTTOM,
                step=DEFAULT_STEP, margin=DEFAULT_MARGIN, over=None):
    """Pick where the face should stand.

    A clear ranked spot is the strongest answer: the first one (the usual
    position, then its number 2, then its number 3) is where the person expects
    him. When none is clear, the nearest clear cell wins. A spot or cell that
    only covers text or pictures is a softer fallback (never a hard blocker):
    the first such ranked spot, then the nearest such cell, before a window is
    taken. When the page covers the whole desk, the cell that covers the least
    important area wins, then the one with the most clearance, then the nearest.
    """
    obstacles = list(obstacles or [])
    o = _over(over)
    min_left = -o["left"]
    min_top = float(top) - o["top"]
    max_left = max(min_left, vw - width + o["right"])
    max_top = max(min_top, vh - height - bottom + o["bottom"])
    current = {
        "left": clamp(current.get("left", max_left), min_left, max_left),
        "top": clamp(current.get("top", max_top), min_top, max_top),
    }
    spots = _prepared(spots, vw, vh, width, height, top, bottom, over)
    soft_spot = None
    for spot in spots:
        candidate = box(spot["left"], spot["top"], width, height)
        hit_weight, active_hit, soft_hit, clearance, distance = _score(
            candidate, obstacles, current)
        if hit_weight == 0 and not active_hit:
            entry = {
                "left": spot["left"],
                "top": spot["top"],
                "free": not soft_hit,
                "soft": soft_hit,
                "clearance": clearance,
                "source": "spot",
            }
            if not soft_hit:
                return entry
            if soft_spot is None:
                soft_spot = entry

    best_free = None
    best_soft = None
    best_quiet = None
    best_any = None
    left = min_left
    while left <= max_left + 0.5:
        at = min_top
        while at <= max_top + 0.5:
            candidate = box(left, at, width, height)
            hit_weight, active_hit, soft_hit, clearance, distance = _score(
                candidate, obstacles, current)
            hard_free = hit_weight == 0 and not active_hit
            entry = {
                "left": left,
                "top": at,
                "free": hard_free and not soft_hit,
                "soft": soft_hit,
                "clearance": clearance,
                "distance": distance,
            }
            if hard_free and not soft_hit:
                if (best_free is None or distance < best_free["distance"] - 0.01
                        or (abs(distance - best_free["distance"]) <= 0.01
                            and clearance > best_free["clearance"])):
                    best_free = entry
            if hard_free:
                if (best_soft is None or distance < best_soft["distance"] - 0.01
                        or (abs(distance - best_soft["distance"]) <= 0.01
                            and clearance > best_soft["clearance"])):
                    best_soft = entry
            if not active_hit:
                key = (hit_weight, -clearance, distance)
                if best_quiet is None or key < best_quiet[0]:
                    best_quiet = (key, entry)
            key = (hit_weight, -clearance, distance)
            if best_any is None or key < best_any[0]:
                best_any = (key, entry)
            at += step
        left += step

    if best_free is not None:
        best_free["source"] = "grid"
        return best_free
    if soft_spot is not None:
        return soft_spot
    if best_soft is not None:
        best_soft["source"] = "grid"
        return best_soft
    if best_quiet is not None:
        best_quiet[1]["source"] = "grid"
        return best_quiet[1]
    if best_any is not None:
        best_any[1]["source"] = "grid"
        return best_any[1]
    return {
        "left": current["left"],
        "top": current["top"],
        "free": False,
        "clearance": 0.0,
        "source": "current",
    }


def first_free_spot(spots, obstacles, vw, vh, width, height, over=None,
                    top=DEFAULT_TOP, bottom=DEFAULT_BOTTOM):
    """The highest-ranked usual spot no window or control covers, or None.

    The return-home check for a face an escape displaced: spots are ranked
    #1, #2, #3, so the first clear one is where he belongs again. Text and
    pictures are the soft tier, not a cover: a spot only soft-covered is
    kept as the fallback so a full-screen page background never makes home
    look permanently taken. A grid cell is never an answer here - grid cells
    were the escape, not home.
    """
    fallback = None
    for spot in _prepared(spots, vw, vh, width, height,
                          top, bottom, over):
        candidate = box(spot["left"], spot["top"], width, height)
        soft = False
        blocked = False
        for obstacle in obstacles or []:
            if not overlaps(candidate, obstacle, 0):
                continue
            if is_soft(obstacle):
                soft = True
            else:
                blocked = True
                break
        if blocked:
            continue
        if not soft:
            return {"left": spot["left"], "top": spot["top"]}
        if fallback is None:
            fallback = {"left": spot["left"], "top": spot["top"]}
    return fallback


def remember_spot(spots, left, top, now, limit=3, radius=40, week=7 * 86400):
    """Record a person's drop, ranking it with the other usual spots."""
    out = []
    found = False
    for spot in spots or []:
        try:
            copy = dict(spot)
            copy["left"] = float(copy.get("left"))
            copy["top"] = float(copy.get("top"))
        except (TypeError, ValueError):
            continue
        copy["count"] = int(copy.get("count") or 0)
        copy["last"] = float(copy.get("last") or 0)
        if (not found
                and abs(copy["left"] - left) <= radius
                and abs(copy["top"] - top) <= radius):
            copy["left"] = float(left)
            copy["top"] = float(top)
            copy["count"] += 1
            copy["last"] = float(now)
            found = True
        out.append(copy)
    if not found:
        out.append({"left": float(left), "top": float(top),
                    "count": 1, "last": float(now)})
    fresh = [spot for spot in out if now - spot.get("last", 0) <= week]
    fresh.sort(key=lambda spot: (spot.get("count", 0), spot.get("last", 0)),
               reverse=True)
    return fresh[:limit]


# A rapid back-and-forth over him is a hint: "not here". The numbers match
# the page companion's chase meter so both halves of adaptive feel the same:
# about a second and a half of real rapid movement fills it, then it cools
# once the pointer settles.
TICKLE_RAPID = 0.5        # px/ms that counts as rapid movement
TICKLE_FULL_MS = 1500.0  # rapid movement over him to fill the meter
TICKLE_COOL = 0.2        # heat lost per ms while not rapid
HINT_TTL = 300.0         # seconds a "not here" spot stays shunned
HINT_RADIUS = 40.0       # px around the shunned spot that stays shunned


def tickle_step(state, sample, rapid=TICKLE_RAPID, full=TICKLE_FULL_MS,
                cool=TICKLE_COOL):
    """One pointer sample's contribution to the rapid-hover (tickle) meter.

    Only speed while the pointer is over the face heats the meter; a slow or
    away sample cools it. A full meter means the person has said "not here".
    """
    state = state or {}
    sample = sample or {}
    now = float(sample.get("now") or 0.0)
    at = float(state.get("at") or 0.0)
    dt = max(0.0, now - at) if at > 0 else 0.0
    heat = max(0.0, float(state.get("heat") or 0.0))
    rapid = max(0.0, float(rapid))
    full = max(1.0, float(full))
    cool = max(0.0, float(cool))
    speed = max(0.0, float(sample.get("speed") or 0.0))
    if sample.get("over") and speed >= rapid:
        heat += dt
    else:
        heat -= dt * cool
    heat = clamp(heat, 0.0, full)
    return {"heat": heat, "at": now, "triggered": heat >= full}


def spot_hinted(spot, hint, now, radius=HINT_RADIUS):
    """True when a spot is the place the person just tickled him off."""
    if not isinstance(spot, dict) or not hint:
        return False
    try:
        until = float(hint.get("until") or 0.0)
        if until > 0 and float(now) >= until:
            return False
        left = float(spot.get("left"))
        top = float(spot.get("top"))
        hleft = float(hint.get("left"))
        htop = float(hint.get("top"))
    except (KeyError, TypeError, ValueError):
        return False
    radius = max(0.0, float(radius))
    return abs(left - hleft) <= radius and abs(top - htop) <= radius


def layout_beat_path(state_dir):
    """The tiny file the manager refreshes on every accepted layout report."""
    return os.path.join(str(state_dir or ""), LAYOUT_BEAT_FILENAME)


def layout_beat_read(state_dir):
    """The page's last layout report time (epoch seconds), or 0.0."""
    try:
        with open(layout_beat_path(state_dir), "r", encoding="utf-8") as fh:
            beat = float(fh.read().strip() or 0)
    except (OSError, ValueError):
        return 0.0
    return beat if beat > 0 else 0.0


def layout_report_fresh(at, now, max_age=None):
    """True when a layout read is recent enough to describe the desk now.

    One window for every widget check (obstacles, spots, fullscreen and
    adaptive focus) and the page heartbeat it is aligned with: a report stays
    live for LAYOUT_FRESH_SECONDS, long enough to span the page's unchanged
    heartbeat plus slack.
    """
    if max_age is None:
        max_age = LAYOUT_FRESH_SECONDS
    try:
        return float(now) - float(at or 0.0) <= float(max_age)
    except (TypeError, ValueError):
        return False


def layout_obstacles_fresh(layout, at, now, max_age=None):
    """True when a page layout report describes the page on the glass now.

    A hidden page or one whose window is behind another application reports
    controls and text that are not clickable where the report says they are;
    only a focused, visible page contributes page obstacles to the desktop
    overlay.
    """
    if not isinstance(layout, dict) or not layout:
        return False
    if not layout_report_fresh(at, now, max_age):
        return False
    if layout.get("visible") is False:
        return False
    if layout.get("focused") is False:
        return False
    return True


def _log_point(value):
    if value is None:
        return "?"
    try:
        return "%d,%d" % (int(round(float(value[0]))), int(round(float(value[1]))))
    except (TypeError, ValueError, IndexError, KeyError):
        return "?"


def obstacle_summary(obstacles):
    """Counts by obstacle kind, e.g. ``3(control=1,text=2)``."""
    counts = {}
    for obstacle in obstacles or []:
        kind = str((obstacle or {}).get("kind") or "box").strip().lower() or "box"
        counts[kind] = counts.get(kind, 0) + 1
    detail = ",".join("%s=%d" % (kind, counts[kind]) for kind in sorted(counts))
    total = sum(counts.values())
    return "%d(%s)" % (total, detail) if detail else "%d" % total


def movement_line(reason, before=None, after=None, obstacles=None, surface="",
                  extra=None):
    """One compact, stable line for every floating-Jawn move or visibility event.

    The log is read by a person trying to explain a Jawn who wanders while the
    desk is still, and by the double-Jawn report, so it names the cause, both
    endpoints, the surface and the obstacle counts that drove the choice.
    Field order is fixed and optional fields are dropped when empty, so tests
    can pin the exact string.
    """
    parts = ["thejawn", "reason=" + str(reason or "move")]
    if before is not None or after is not None:
        parts.append("from=" + _log_point(before))
        parts.append("to=" + _log_point(after))
    if surface:
        parts.append("surface=" + str(surface))
    if obstacles is not None:
        parts.append("obstacles=" + obstacle_summary(obstacles))
    if isinstance(extra, dict):
        for key in sorted(extra):
            value = extra[key]
            if value is None or value == "":
                continue
            parts.append("%s=%s" % (key, value))
    return " ".join(parts)
