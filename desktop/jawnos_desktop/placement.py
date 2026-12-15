"""Pure placement rules for the floating Jawn.

The native widget cannot see inside the JawnOS page: the music player is an
in-page window, not a separate X11 window. The page reports those rectangles and
the companion's ranked spots; this module turns them into a screen position.
It has no GTK, X11 or network imports, so the rules can be tested on a machine
without the desktop stack.
"""

import math

DEFAULT_TOP = 40
DEFAULT_BOTTOM = 8
DEFAULT_STEP = 24
DEFAULT_MARGIN = 6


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


def default_spots(vw, vh, width, height, top=DEFAULT_TOP, bottom=DEFAULT_BOTTOM):
    """The corners, in the order a fresh widget tries them."""
    right = max(0.0, vw - width)
    low = max(top, vh - height - bottom)
    return [
        {"left": right, "top": low, "count": 3},
        {"left": 0.0, "top": low, "count": 2},
        {"left": right, "top": top, "count": 1},
        {"left": 0.0, "top": top, "count": 0},
    ]


def _prepared(spots, vw, vh, width, height, top, bottom):
    out = []
    for spot in spots or []:
        try:
            left = clamp(spot.get("left", 0), 0, max(0, vw - width))
            at = clamp(spot.get("top", top), top, max(top, vh - height - bottom))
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
    clearance = 100000.0
    for obstacle in obstacles:
        if overlaps(candidate, obstacle, 0):
            hit_weight += overlap_area(candidate, obstacle) * float(
                obstacle.get("weight") or 1)
            if obstacle.get("active"):
                active_hit = True
        clearance = min(clearance, gap(candidate, obstacle))
    distance = math.hypot(candidate["left"] - current["left"],
                          candidate["top"] - current["top"])
    return hit_weight, active_hit, clearance, distance


def choose_spot(current, spots, obstacles, vw, vh, width, height,
                top=DEFAULT_TOP, bottom=DEFAULT_BOTTOM,
                step=DEFAULT_STEP, margin=DEFAULT_MARGIN):
    """Pick where the face should stand.

    A clear ranked spot is the strongest answer: the first one (the usual
    position, then its number 2, then its number 3) is where the person expects
    him. When none is clear, the nearest clear cell wins. When the page covers
    the whole desk, the cell that covers the least important area wins, then the
    one with the most clearance, then the nearest.
    """
    obstacles = list(obstacles or [])
    max_left = max(0.0, vw - width)
    max_top = max(float(top), vh - height - bottom)
    current = {
        "left": clamp(current.get("left", max_left), 0, max_left),
        "top": clamp(current.get("top", max_top), top, max_top),
    }
    spots = _prepared(spots, vw, vh, width, height, top, bottom)
    for spot in spots:
        candidate = box(spot["left"], spot["top"], width, height)
        hit_weight, active_hit, clearance, distance = _score(
            candidate, obstacles, current)
        if hit_weight == 0 and not active_hit:
            return {
                "left": spot["left"],
                "top": spot["top"],
                "free": True,
                "clearance": clearance,
                "source": "spot",
            }

    best_free = None
    best_quiet = None
    best_any = None
    left = 0.0
    while left <= max_left + 0.5:
        at = float(top)
        while at <= max_top + 0.5:
            candidate = box(left, at, width, height)
            hit_weight, active_hit, clearance, distance = _score(
                candidate, obstacles, current)
            entry = {
                "left": left,
                "top": at,
                "free": hit_weight == 0 and not active_hit,
                "clearance": clearance,
                "distance": distance,
            }
            if entry["free"]:
                if (best_free is None or distance < best_free["distance"] - 0.01
                        or (abs(distance - best_free["distance"]) <= 0.01
                            and clearance > best_free["clearance"])):
                    best_free = entry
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


def first_free_spot(spots, obstacles, vw, vh, width, height):
    """The highest-ranked usual spot no obstacle covers, or None.

    The return-home check for a face an escape displaced: spots are ranked
    #1, #2, #3, so the first clear one is where he belongs again. A grid
    cell is never an answer here - grid cells were the escape, not home.
    """
    for spot in _prepared(spots, vw, vh, width, height,
                          DEFAULT_TOP, DEFAULT_BOTTOM):
        candidate = box(spot["left"], spot["top"], width, height)
        for obstacle in obstacles or []:
            if overlaps(candidate, obstacle, 0):
                break
        else:
            return {"left": spot["left"], "top": spot["top"]}
    return None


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
