#!/usr/bin/env python3
"""Clean the scanned Jawn mark used on every splash screen, in place.

  python3 scripts/clean_splash_logo.py [--force] [--only NAME ...]
                                      [--android-icons RES_DIR]

The masters are the hand-drawn scans: the yellow J alone
(public/images/jbuttons/logo1.png, desktop/icons/jawnos.png), the
J-plus-Welcome lockup (public/icons/logos/WelcomeLogo.png and the Plymouth
copy in the mkosi image), and the red-outlined J drawn on ruled paper
(public/images/jonathans/logo red yellow.png, the notification picture).
Years of showing them on black panels left the
scan showing through: pale flecks inside the yellow, a dashed
semi-transparent fringe outside the black outline, and dust specks whose
RGB survived as white on fully transparent pixels.

This script repaints each master from its own pixels, keeping the canvas
size and the drawing's shape:

  * classify every pixel (transparent / yellow / red / black / unknown),
    dropping sub-50% alpha, which is where the fringe and specks live;
  * delete dust: colour components and enclosed holes below a size the
    letter counters and J slivers are far above;
  * fill the unknowns (pale flecks, scan greys, edge anti-aliasing) from
    their neighbours, so flecks become yellow and fringe becomes clear;
  * majority-clean the colours in a 5x5 window, which erases the ruled
    paper lines through the notification mark while leaving every real
    stroke (all far thicker than the window's minority) alone;
  * smooth the silhouette, then bolden it: the colour cores shrink and
    the silhouette grows by a few pixels, so the black outline (or, for
    the yellow-only desktop mark, the glyph itself) comes out thicker;
  * write flat colours back as PNG32: the sampled yellows, pure red,
    pure black, binary alpha. No semi-transparent pixels remain.

installer/windows/jawnos.ico is rebuilt from the cleaned desktop mark
(yellow on black, glyph at the same 60% framing as before).

--android-icons RES_DIR additionally rebuilds the Android launcher icons
under RES_DIR (the termux-app res/ tree in ~/jawnos-app): the adaptive
foregrounds, the legacy black-square icons and their round masks, each
density's glyph resized into the exact bounding box the old scan icons
used, so placement does not move. It reads the cleaned desktop mark
whether or not this run cleaned it.

After running this, regenerate the firmware boot headers from the
cleaned logo1.png with scripts/make_boot_logo.pl (they are generated
RGB565 arrays; never hand-edit them).

A master that is already flat (no semi-transparent pixels, at most the
palette's opaque colours) is refused unless --force is given, so a
second run cannot bolden the outline twice. ImageMagick (`magick` or
`convert`) does the PNG encode/decode; everything else is stdlib.
"""

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAGICK = shutil.which("magick") or shutil.which("convert")
if not MAGICK:
    raise SystemExit("clean_splash_logo: ImageMagick (magick/convert) not found")

# class ids
T, Y, R, B, U = 0, 1, 2, 3, 4

FILES = {
    "logo1": {
        "path": "public/images/jbuttons/logo1.png",
        "yellow": (252, 234, 0),  # the median yellow sampled from the scan
        "red": None,
        "bold": 2,
        "smooth": 1,
    },
    "desktop": {
        "path": "desktop/icons/jawnos.png",
        "yellow": (252, 234, 0),
        "red": None,
        "bold": 2,
        "smooth": 1,
    },
    "welcome": {
        "path": "public/icons/logos/WelcomeLogo.png",
        "yellow": (255, 255, 0),
        "red": (255, 0, 0),
        "bold": 4,
        "smooth": 2,
    },
    "plymouth": {
        "path": "desktop/mkosi/mkosi.extra/usr/share/plymouth/themes/jawnos/jawnos-logo.png",
        "yellow": (255, 255, 0),
        "red": (255, 0, 0),
        "bold": 1,
        "smooth": 1,
    },
    "redyellow": {
        # The notification picture: red ring outside the black ring.
        # Yellow/red are the scan's own medians, with the red taken to
        # the Welcome lockup's pure red so the mark reads bolder.
        "path": "public/images/jonathans/logo red yellow.png",
        "yellow": (248, 233, 0),
        "red": (255, 0, 0),
        "bold": 2,
        "smooth": 1,
    },
}

ICO_PATH = "installer/windows/jawnos.ico"
ICO_SIZES = [16, 24, 32, 48, 64, 128, 256]


def read_rgba(path):
    """(w, h, raw RGBA bytes) for a PNG, via ImageMagick."""
    wh = subprocess.check_output(
        [MAGICK, "identify", "-format", "%w %h", str(path)], text=True
    ).split()
    w, h = int(wh[0]), int(wh[1])
    raw = subprocess.check_output([MAGICK, str(path), "RGBA:-"])
    if len(raw) != w * h * 4:
        raise SystemExit(f"clean_splash_logo: {path}: expected {w*h*4} bytes, got {len(raw)}")
    return w, h, raw


def write_rgba_png(path, w, h, raw):
    subprocess.run(
        [MAGICK, "-size", f"{w}x{h}", "-depth", "8", "rgba:-",
         "-define", "png:exclude-chunk=time", f"png32:{path}"],
        input=raw, check=True,
    )


def classify(raw, allow_red):
    """Per-pixel class bytearray: T/Y/R/B/U (see module docstring)."""
    n = len(raw) // 4
    cls = bytearray(n)
    for i in range(n):
        j = i * 4
        r, g, b, a = raw[j], raw[j + 1], raw[j + 2], raw[j + 3]
        if a < 128:
            cls[i] = T
        elif r < 90 and g < 90 and b < 90:
            cls[i] = B
        elif r > 140 and g > 110 and b < 130:
            cls[i] = Y
        elif allow_red and r > 140 and g < 130 and b < 130:
            cls[i] = R
        else:
            cls[i] = U
    return cls


def components(mask, w, h):
    """Connected components of a 0/1 bytearray: (size, pixels, touches_border)."""
    seen = bytearray(w * h)
    out = []
    for start in range(w * h):
        if not mask[start] or seen[start]:
            continue
        stack = [start]
        seen[start] = 1
        pixels = []
        border = False
        while stack:
            i = stack.pop()
            pixels.append(i)
            x, y = i % w, i // w
            if x == 0 or y == 0 or x == w - 1 or y == h - 1:
                border = True
            if x > 0 and mask[i - 1] and not seen[i - 1]:
                seen[i - 1] = 1
                stack.append(i - 1)
            if x < w - 1 and mask[i + 1] and not seen[i + 1]:
                seen[i + 1] = 1
                stack.append(i + 1)
            if y > 0 and mask[i - w] and not seen[i - w]:
                seen[i - w] = 1
                stack.append(i - w)
            if y < h - 1 and mask[i + w] and not seen[i + w]:
                seen[i + w] = 1
                stack.append(i + w)
        out.append((len(pixels), pixels, border))
    return out


def resolve_unknowns(cls, w, h):
    """Fill U pixels from their classified neighbours, nearest first."""
    unknowns = [i for i, c in enumerate(cls) if c == U]
    pref = {Y: 3, R: 2, B: 1, T: 0}
    while unknowns:
        remaining = []
        progressed = False
        for i in unknowns:
            x, y = i % w, i // w
            counts = [0, 0, 0, 0]
            for dy in (-1, 0, 1):
                yy = y + dy
                if yy < 0 or yy >= h:
                    continue
                for dx in (-1, 0, 1):
                    if dx == 0 and dy == 0:
                        continue
                    xx = x + dx
                    if xx < 0 or xx >= w:
                        continue
                    c = cls[yy * w + xx]
                    if c != U:
                        counts[c] += 1
            if any(counts):
                cls[i] = max(range(4), key=lambda c: (counts[c], pref[c]))
                progressed = True
            else:
                remaining.append(i)
        if not progressed:
            raise SystemExit("clean_splash_logo: unknowns with no neighbours")
        unknowns = remaining
    return cls


def majority_clean(cls, w, h, passes=2):
    """Flip pixels whose class is a minority in their 5x5 window.

    Erases one-pixel features a scan leaves inside a fill: the ruled
    paper lines crossing the notification mark, dark flecks that
    classified as black inside the yellow. Real strokes are many pixels
    thick, so their interiors keep their class (and are skipped fast);
    ties keep the pixel's own class, so edges only smooth.
    """
    flips = 0
    for _ in range(passes):
        src = bytes(cls)
        changed = []
        for y in range(h):
            for x in range(w):
                i = y * w + x
                c = src[i]
                if (0 < x < w - 1 and 0 < y < h - 1
                        and src[i - 1] == c and src[i + 1] == c
                        and src[i - w] == c and src[i + w] == c):
                    continue
                counts = [0, 0, 0, 0]
                for yy in range(max(0, y - 2), min(h, y + 3)):
                    base = yy * w
                    for xx in range(max(0, x - 2), min(w, x + 3)):
                        counts[src[base + xx]] += 1
                best = max(range(4), key=lambda k: counts[k])
                if best != c and counts[best] > counts[c]:
                    changed.append((i, best))
        for i, best in changed:
            cls[i] = best
        flips += len(changed)
        if not changed:
            break
    return flips


def pack_bits(mask):
    """bytearray of 0/1 per pixel -> int bitset, bit i = pixel i."""
    arr = bytearray((len(mask) + 7) // 8)
    for i, v in enumerate(mask):
        if v:
            arr[i >> 3] |= 1 << (i & 7)
    return int.from_bytes(arr, "little")


def unpack_bits(bits, n):
    data = bits.to_bytes((n + 7) // 8, "little")
    return data


class Morph:
    """Square (Chebyshev) dilate/erode on int bitsets, via repeated 3x3 steps."""

    def __init__(self, w, h):
        self.w, self.h = w, h
        n = w * h
        self.canvas = (1 << n) - 1
        col0 = bytearray((n + 7) // 8)
        coll = bytearray((n + 7) // 8)
        for y in range(h):
            i = y * w
            col0[i >> 3] |= 1 << (i & 7)
            j = i + w - 1
            coll[j >> 3] |= 1 << (j & 7)
        self.col0 = int.from_bytes(col0, "little")
        self.coll = int.from_bytes(coll, "little")

    def dilate1(self, m):
        horiz = m | ((m << 1) & self.canvas & ~self.col0) | ((m >> 1) & ~self.coll)
        return (horiz | ((horiz << self.w) & self.canvas) | (horiz >> self.w)) & self.canvas

    def dilate(self, m, r):
        for _ in range(r):
            m = self.dilate1(m)
        return m

    def erode1(self, m):
        return self.canvas & ~self.dilate1(self.canvas & ~m) & m

    def erode(self, m, r):
        for _ in range(r):
            m = self.erode1(m)
        return m

    def open_(self, m, r):
        return self.dilate(self.erode(m, r), r) if r else m

    def close_(self, m, r):
        return self.erode(self.dilate(m, r), r) if r else m


def clean(path, spec, force):
    w, h, raw = read_rgba(path)
    n = w * h

    # Refuse to re-clean (and re-bolden) an already flat master.
    semi = 0
    opaque_colours = set()
    for i in range(n):
        j = i * 4
        a = raw[j + 3]
        if 0 < a < 255:
            semi += 1
        elif a == 255:
            opaque_colours.add(tuple(raw[j:j + 3]))
    if not force and semi == 0 and len(opaque_colours) <= 3:
        print(f"{path}: already flat ({len(opaque_colours)} colours); skipping (use --force to redo)")
        return None

    allow_red = spec["red"] is not None
    cls = classify(raw, allow_red)
    class_thr = max(4, round(n * 0.000008))
    hole_thr = max(8, round(n * 0.00003))

    # Dust: colour specks far smaller than any real stroke or sliver.
    dust = 0
    for target in (Y, R, B):
        if target == R and not allow_red:
            continue
        mask = bytearray(1 if c == target else 0 for c in cls)
        for size, pixels, _border in components(mask, w, h):
            if size < class_thr:
                dust += size
                for i in pixels:
                    cls[i] = U

    # Pinholes: enclosed transparent pockets far smaller than the counters
    # (the J hole and the letter counters are hundreds of pixels and up).
    nonsil = bytearray(1 if c in (T, U) else 0 for c in cls)
    holes = 0
    for size, pixels, border in components(nonsil, w, h):
        if not border and size < hole_thr:
            holes += size
            for i in pixels:
                if cls[i] == T:
                    cls[i] = U

    cls = resolve_unknowns(cls, w, h)
    lines = majority_clean(cls, w, h)

    morph = Morph(w, h)
    masks = {}
    for name, target in (("y", Y), ("r", R), ("b", B)):
        masks[name] = pack_bits(bytearray(1 if c == target else 0 for c in cls))
    sil = masks["y"] | masks["r"] | masks["b"]
    black_frac = bin(masks["b"]).count("1") / max(1, bin(sil).count("1"))

    smooth = spec["smooth"]
    sil = morph.close_(morph.open_(sil, smooth), smooth)
    bold = spec["bold"]

    if black_frac < 0.005:
        # Yellow-only mark (the desktop/Gou glyph): bolden the silhouette.
        mode = "silhouette"
        yellow_bits = morph.dilate(sil, bold)
        red_bits = 0
        black_bits = 0
    else:
        mode = "outline"
        core = morph.dilate(sil, bold)
        yellow_bits = morph.erode(masks["y"] & sil, bold)
        red_bits = morph.erode(masks["r"] & sil, bold) if allow_red else 0
        black_bits = core & ~yellow_bits & ~red_bits

    yb, rb, kb = unpack_bits(yellow_bits, n), unpack_bits(red_bits, n), unpack_bits(black_bits, n)

    def bit(data, i):
        return (data[i >> 3] >> (i & 7)) & 1

    out = bytearray(n * 4)  # transparent black; RGB of clear pixels is 0
    yel, red = spec["yellow"], spec["red"]
    for i in range(n):
        j = i * 4
        if bit(yb, i):
            out[j:j + 4] = bytes((*yel, 255))
        elif red is not None and bit(rb, i):
            out[j:j + 4] = bytes((*red, 255))
        elif bit(kb, i):
            out[j + 3] = 255

    write_rgba_png(path, w, h, bytes(out))
    print(f"{path}: {w}x{h} {mode} bold={bold} smooth={smooth} "
          f"dust={dust}px holes={holes}px lines={lines}px semi-was={semi} colours-was={len(opaque_colours)}")
    return (w, h, bytes(out))


# Android launcher geometry, measured from the pre-clean icons: each
# density's glyph bounding box (x, y, w, h) inside its canvas. The
# foregrounds are the adaptive-icon canvases (108dp), the legacy icons
# the 48dp squares systems without adaptive icons show.
ANDROID_FG = [
    ("mdpi", 108, (33, 22, 42, 64)),
    ("hdpi", 162, (48, 32, 66, 98)),
    ("xhdpi", 216, (64, 43, 87, 129)),
    ("xxhdpi", 324, (97, 65, 130, 194)),
    ("xxxhdpi", 432, (128, 85, 175, 261)),
]
ANDROID_LEGACY = [
    ("mdpi", 48, (12, 6, 24, 36)),
    ("hdpi", 72, (18, 9, 36, 54)),
    ("xhdpi", 96, (24, 12, 48, 72)),
    ("xxhdpi", 144, (36, 18, 72, 108)),
    ("xxxhdpi", 192, (47, 24, 97, 143)),
]


def _glyph_crop(w, h, raw):
    """The opaque (>=50% alpha) bounding box of the desktop mark, cropped."""
    minx, miny, maxx, maxy = w, h, -1, -1
    for y in range(h):
        base = y * w * 4
        for x in range(w):
            if raw[base + x * 4 + 3] >= 128:
                if x < minx:
                    minx = x
                if x > maxx:
                    maxx = x
                if y < miny:
                    miny = y
                if y > maxy:
                    maxy = y
    if maxx < 0:
        raise SystemExit("clean_splash_logo: desktop mark has no opaque pixels")
    bw, bh = maxx - minx + 1, maxy - miny + 1
    out = bytearray(bw * bh * 4)
    for y in range(bh):
        src = ((miny + y) * w + minx) * 4
        out[y * bw * 4:(y + 1) * bw * 4] = raw[src:src + bw * 4]
    return bw, bh, bytes(out)


def _resize_rgba(gw, gh, graw, want_w, want_h):
    proc = subprocess.run(
        [MAGICK, "-size", f"{gw}x{gh}", "-depth", "8", "rgba:-",
         "-resize", f"{want_w}x{want_h}!", "rgba:-"],
        input=graw, capture_output=True, check=True,
    )
    if len(proc.stdout) != want_w * want_h * 4:
        raise SystemExit("clean_splash_logo: resized glyph has the wrong size")
    return proc.stdout


def _paste(canvas, cw, gx, gy, gw, gh, graw, blend_on_black):
    for y in range(gh):
        for x in range(gw):
            si = (y * gw + x) * 4
            a = graw[si + 3]
            if a == 0:
                continue
            di = ((gy + y) * cw + (gx + x)) * 4
            if blend_on_black:
                if a == 255:
                    canvas[di:di + 4] = graw[si:si + 4]
                else:
                    for k in range(3):
                        canvas[di + k] = (graw[si + k] * a) // 255
                    canvas[di + 3] = 255
            else:
                canvas[di:di + 4] = graw[si:si + 4]


def _round_mask(canvas, size):
    """Cut the inscribed circle's alpha into an opaque square icon."""
    centre = (size - 1) / 2
    radius = size / 2
    for y in range(size):
        for x in range(size):
            inside = 0
            for sy in range(4):
                for sx in range(4):
                    px = x + (sx + 0.5) / 4 - 0.5
                    py = y + (sy + 0.5) / 4 - 0.5
                    if (px - centre) ** 2 + (py - centre) ** 2 <= radius ** 2:
                        inside += 1
            i = (y * size + x) * 4
            canvas[i + 3] = canvas[i + 3] * inside // 16


def build_android_icons(res_dir, desktop_rgba):
    """Rebuild every launcher icon under RES_DIR from the cleaned mark.

    The glyph is resized into each density's measured bounding box, so
    the mark lands exactly where the scan icons put it; only its pixels
    change (flat yellow, no flecks)."""
    gw, gh, graw = _glyph_crop(*desktop_rgba)
    res_dir = Path(res_dir)
    for density, size, (x, y, bw, bh) in ANDROID_FG:
        resized = _resize_rgba(gw, gh, graw, bw, bh)
        canvas = bytearray(size * size * 4)
        _paste(canvas, size, x, y, bw, bh, resized, blend_on_black=False)
        out = res_dir / f"mipmap-{density}" / "ic_launcher_fg.png"
        out.parent.mkdir(parents=True, exist_ok=True)
        write_rgba_png(out, size, size, bytes(canvas))
    for density, size, (x, y, bw, bh) in ANDROID_LEGACY:
        resized = _resize_rgba(gw, gh, graw, bw, bh)
        canvas = bytearray(size * size * 4)
        for i in range(size * size):
            canvas[i * 4 + 3] = 255  # opaque black square
        _paste(canvas, size, x, y, bw, bh, resized, blend_on_black=True)
        out_dir = res_dir / f"mipmap-{density}"
        out_dir.mkdir(parents=True, exist_ok=True)
        write_rgba_png(out_dir / "ic_launcher.png", size, size, bytes(canvas))
        round_canvas = bytearray(canvas)
        _round_mask(round_canvas, size)
        write_rgba_png(out_dir / "ic_launcher_round.png", size, size, bytes(round_canvas))
    print(f"android icons: rebuilt under {res_dir} ({len(ANDROID_FG)} densities)")


def build_ico(desktop_rgba, tmp):
    """Rebuild jawnos.ico from the cleaned desktop mark, same framing:
    the whole canvas scaled so its height is 60% of the icon, centred on
    opaque black (the pre-clean icon's glyph measured 153/256 of height)."""
    w, h, raw = desktop_rgba
    src = Path(tmp) / "desktop-clean.png"
    write_rgba_png(src, w, h, raw)
    parts = []
    for size in ICO_SIZES:
        target_h = max(1, round(size * 0.6))
        part = Path(tmp) / f"ico-{size}.png"
        subprocess.run(
            [MAGICK, str(src), "-resize", f"x{target_h}", "-background", "black",
             "-gravity", "center", "-extent", f"{size}x{size}", f"png32:{part}"],
            check=True,
        )
        parts.append(str(part))
    subprocess.run([MAGICK, *parts, f"ico:{ROOT / ICO_PATH}"], check=True)
    print(f"{ICO_PATH}: rebuilt sizes {ICO_SIZES}")


def main(argv):
    argv = list(argv)
    android_res = None
    if "--android-icons" in argv:
        i = argv.index("--android-icons")
        if i + 1 >= len(argv):
            raise SystemExit("clean_splash_logo: --android-icons needs a res/ directory")
        android_res = argv[i + 1]
        del argv[i:i + 2]
    force = "--force" in argv
    only = [a for a in argv if not a.startswith("--")]
    names = only or list(FILES)
    unknown = [name for name in names if name not in FILES]
    if unknown:
        raise SystemExit(f"clean_splash_logo: unknown names {unknown}; choose from {list(FILES)}")

    cleaned = {}
    for name in names:
        spec = FILES[name]
        result = clean(ROOT / spec["path"], spec, force)
        if result is not None:
            cleaned[name] = result

    # The ICO follows the desktop mark; rebuild it whenever that mark was
    # cleaned (or when everything was requested).
    if "desktop" in cleaned or not only:
        desktop = cleaned.get("desktop")
        if desktop is None:  # desktop was already flat; reuse its pixels
            spec = FILES["desktop"]
            desktop = read_rgba(ROOT / spec["path"])
        with tempfile.TemporaryDirectory() as tmp:
            build_ico(desktop, tmp)

    if android_res:
        desktop = cleaned.get("desktop")
        if desktop is None:  # already flat from an earlier run; reuse it
            desktop = read_rgba(ROOT / FILES["desktop"]["path"])
        build_android_icons(android_res, desktop)

    print("next: perl scripts/make_boot_logo.pl  (firmware boot headers)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
