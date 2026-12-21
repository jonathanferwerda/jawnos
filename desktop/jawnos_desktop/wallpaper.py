"""jawnos-wallpaper -- keep the Sway desktop's wallpaper in step with JawnOS.

The page paints its own backdrop from the Display pick (``__specs.wallpaper``);
on a Sway session the desktop behind every window is swaybg's surface. This
helper polls ``GET /manager/display/pick`` for this machine and keeps one
swaybg alive: a landscape or house picture is downloaded with the desktop's
ticket into the state directory and handed to ``swaybg -i ... -m fill``; a
plain or theme-less pick is ``swaybg -c <background_colour>``. A changed pick -
including a shuffle's next picture and a theme switch - restarts swaybg; an
unchanged pick does nothing. When the pick's opacity is below 1 and ImageMagick
is installed, the picture is blended with the background colour first.
"""

import argparse
import logging
import os
import posixpath
import shutil
import signal
import subprocess
import sys
import threading
import urllib.parse

from . import core_paths, usage

LOG = logging.getLogger("jawnos.wallpaper")

POLL_SECONDS = 20.0
DEFAULT_BACKGROUND = "#2e3440"
IMAGE_SUFFIXES = (".png", ".jpg", ".jpeg", ".webp", ".bmp", ".gif",
                  ".svg", ".tif", ".tiff")


def pick_url(pick):
    """The manager path to download for a picture pick, or '' for plain."""
    if not isinstance(pick, dict):
        return ""
    kind = pick.get("kind") or ""
    if kind == "landscape":
        return str(pick.get("url") or "")
    if kind == "house":
        house = pick.get("house") or {}
        if not isinstance(house, dict):
            return ""
        return str(house.get("url") or "")
    return ""


def pick_key(pick, background=DEFAULT_BACKGROUND):
    """A stable identity for one resolved pick, so an unchanged poll is a no-op."""
    if not isinstance(pick, dict):
        return "plain:" + str(background or DEFAULT_BACKGROUND)
    kind = pick.get("kind") or "plain"
    if kind == "landscape":
        return "landscape:" + str(pick.get("url") or "")
    if kind == "house":
        house = pick.get("house") or {}
        if not isinstance(house, dict):
            house = {}
        return "house:" + str(house.get("uuid") or house.get("url") or "")
    return "plain:" + str(background or DEFAULT_BACKGROUND)


def picture_suffix(url):
    """A safe file suffix for the downloaded picture, from the URL."""
    parsed = urllib.parse.urlsplit(str(url or ""))
    candidates = []
    query = urllib.parse.parse_qs(parsed.query)
    for value in query.get("file", []) + query.get("path", []):
        candidates.append(value)
    candidates.append(parsed.path)
    for value in candidates:
        base = posixpath.basename(str(value or ""))
        _, ext = os.path.splitext(base)
        ext = ext.lower()
        if ext in IMAGE_SUFFIXES:
            return ext
    return ".img"


def swaybg_argv(picture_path, background=DEFAULT_BACKGROUND):
    """The command that paints one wallpaper: a picture or a plain colour."""
    if picture_path:
        return ["swaybg", "-i", str(picture_path), "-m", "fill"]
    return ["swaybg", "-c", str(background or DEFAULT_BACKGROUND)]


def opacity_percent(pick):
    """The pick's opacity as an ImageMagick -colorize percentage (0..100)."""
    if not isinstance(pick, dict):
        return 0
    try:
        opacity = float(pick.get("opacity", 1))
    except (TypeError, ValueError):
        return 0
    if opacity >= 1.0:
        return 0
    opacity = max(0.0, opacity)
    return int(round((1.0 - opacity) * 100.0))


def blend_argv(tool, source, target, background, percent):
    return [tool, str(source), "-fill", str(background), "-colorize",
            "%d%%" % int(percent), str(target)]


class WallpaperSync:
    """Apply one resolved pick and keep the one swaybg it owns."""

    def __init__(self, client, cache_dir=None, runner=None, converter=None):
        self.client = client
        self.cache_dir = cache_dir or os.path.join(core_paths.state_dir(), "wallpaper")
        self.runner = runner or self._spawn
        self.converter = converter if converter is not None else (
            shutil.which("magick") or shutil.which("convert"))
        self._key = None
        self._process = None
        self._path = None

    def _spawn(self, argv):
        try:
            return subprocess.Popen(argv, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL)
        except OSError as exc:
            LOG.debug("could not start %s: %s", argv[0], exc)
            return None

    def _stop(self):
        proc = self._process
        self._process = None
        if proc is None:
            return
        try:
            proc.terminate()
        except Exception:
            pass
        try:
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass

    def _download(self, url, suffix):
        data = self.client.get_bytes(url)
        if not data:
            return None
        os.makedirs(self.cache_dir, exist_ok=True)
        final = os.path.join(self.cache_dir, "wallpaper" + suffix)
        tmp = final + ".part"
        with open(tmp, "wb") as handle:
            handle.write(data)
        os.replace(tmp, final)
        return final

    def _blend(self, path, background, percent):
        if not percent or not self.converter:
            return path
        out = os.path.join(self.cache_dir, "wallpaper-blended.png")
        try:
            done = subprocess.run(
                blend_argv(self.converter, path, out, background, percent),
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
        except Exception:
            return path
        return out if done.returncode == 0 and os.path.exists(out) else path

    def apply(self, answer):
        """Apply one /manager/display/pick answer. True when swaybg changed."""
        if not isinstance(answer, dict) or not answer.get("ok"):
            return False
        pick = answer.get("wallpaper")
        background = str(answer.get("background_colour") or DEFAULT_BACKGROUND)
        key = pick_key(pick, background)
        if key == self._key:
            return False
        picture = None
        url = pick_url(pick)
        if url:
            suffix = picture_suffix(url)
            path = self._download(url, suffix)
            if not path:
                LOG.debug("wallpaper download failed for %s", url)
                return False
            picture = self._blend(path, background, opacity_percent(pick))
        self._stop()
        argv = swaybg_argv(picture, background)
        process = self.runner(argv)
        if process is None:
            return False
        self._process = process
        self._path = picture
        self._key = key
        LOG.debug("wallpaper set: %s", key)
        return True

    def stop(self):
        self._stop()

    def run(self, interval=POLL_SECONDS, stop_event=None):
        stop_event = stop_event or threading.Event()
        while not stop_event.is_set():
            answer = None
            try:
                answer = self.client.get_json("/manager/display/pick")
            except Exception as exc:
                LOG.debug("wallpaper pick failed: %s", exc)
            if answer:
                self.apply(answer)
            if stop_event.wait(max(5.0, float(interval))):
                break
        self.stop()


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="jawnos-wallpaper",
        description="Keep Sway's wallpaper in step with the JawnOS Display pick.")
    parser.add_argument("--jawn-dir", default=None,
                        help="the jawn tree (default: the desktop setting)")
    parser.add_argument("--interval", type=float, default=POLL_SECONDS,
                        help="seconds between display/pick polls (default %d)" % POLL_SECONDS)
    parser.add_argument("--once", action="store_true",
                        help="apply the current pick once and exit (debugging)")
    parser.add_argument("--verbose", action="store_true",
                        help="log debug detail")
    args = parser.parse_args(argv)
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s jawnos-wallpaper %(levelname)s %(message)s",
        stream=sys.stderr,
    )
    if not os.environ.get("WAYLAND_DISPLAY") and not os.environ.get("DISPLAY"):
        LOG.warning("no Wayland display; the wallpaper will not be painted")
    if not shutil.which("swaybg"):
        LOG.error("swaybg is not installed; the Sway wallpaper cannot be painted")
        return 1
    client = usage.ManagerClient(jawn_dir=args.jawn_dir, timeout=6.0)
    sync = WallpaperSync(client)
    if args.once:
        answer = client.get_json("/manager/display/pick")
        if not answer:
            LOG.error("the manager did not answer /manager/display/pick")
            return 1
        return 0 if sync.apply(answer) else 1
    stop = threading.Event()

    def _stop(_signum=None, _frame=None):
        stop.set()

    for signum in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(signum, _stop)
        except Exception:
            pass
    try:
        sync.run(args.interval, stop)
    except KeyboardInterrupt:
        pass
    finally:
        sync.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
