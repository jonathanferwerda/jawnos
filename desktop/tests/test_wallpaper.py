"""Wallpaper sync for the Sway desktop (jawnos-wallpaper).

The helper polls GET /manager/display/pick and keeps one swaybg on the session;
these tests cover the pure pick/command planning and the WallpaperSync state
machine with a fake manager client and runner (no display, swaybg or manager):

    python3 -m unittest discover -s desktop/tests -p 'test_wallpaper.py'
"""

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import wallpaper  # noqa: E402


class FakeProcess:
    def __init__(self):
        self.terminated = False
        self.killed = False

    def terminate(self):
        self.terminated = True

    def wait(self, timeout=None):
        return 0

    def kill(self):
        self.killed = True


class FakeClient:
    def __init__(self, answer=None, data=b"IMG"):
        self.answer = answer
        self.data = data
        self.urls = []

    def get_bytes(self, url):
        self.urls.append(url)
        return self.data

    def get_json(self, path):
        return self.answer


class PickTests(unittest.TestCase):
    def test_landscape_url_and_key(self):
        pick = {"kind": "landscape", "url": "/images/w/one.jpg", "file": "one.jpg"}
        self.assertEqual(wallpaper.pick_url(pick), "/images/w/one.jpg")
        self.assertEqual(wallpaper.pick_key(pick),
                         "landscape:/images/w/one.jpg:0:#2e3440")
        faded = dict(pick, opacity=0.5)
        self.assertNotEqual(wallpaper.pick_key(faded), wallpaper.pick_key(pick))
        self.assertNotEqual(wallpaper.pick_key(pick, "#000000"),
                            wallpaper.pick_key(pick, "#101010"))

    def test_house_uses_its_file_open_url(self):
        pick = {"kind": "house",
                "house": {"uuid": "h1", "url": "/file_open?file=x.png&app=m"}}
        self.assertEqual(wallpaper.pick_url(pick), "/file_open?file=x.png&app=m")
        self.assertEqual(wallpaper.pick_key(pick), "house:h1:0:#2e3440")

    def test_answer_key_and_current_pick(self):
        self.assertIsNone(wallpaper.answer_key(None))
        self.assertIsNone(wallpaper.answer_key({"ok": False}))
        answer = {"ok": 1, "background_colour": "#000000",
                  "wallpaper": {"kind": "plain", "value": "theme"}}
        self.assertEqual(wallpaper.answer_key(answer), "plain:#000000")

    def test_plain_has_no_picture_and_keys_by_colour(self):
        pick = {"kind": "plain", "value": "theme"}
        self.assertEqual(wallpaper.pick_url(pick), "")
        self.assertEqual(wallpaper.pick_key(pick, "#101010"), "plain:#101010")

    def test_suffix_prefers_the_query_file_name(self):
        self.assertEqual(
            wallpaper.picture_suffix("/file_open?file=%2Fp%2Fa.png&app=x"), ".png")
        self.assertEqual(wallpaper.picture_suffix("/images/one.JPEG"), ".jpeg")
        self.assertEqual(wallpaper.picture_suffix("/file_open?file=noext"), ".img")

    def test_swaybg_argv(self):
        self.assertEqual(wallpaper.swaybg_argv("/tmp/w.png", "#000000"),
                         ["swaybg", "-i", "/tmp/w.png", "-m", "fill"])
        self.assertEqual(wallpaper.swaybg_argv(None, "#123456"),
                         ["swaybg", "-c", "#123456"])

    def test_opacity_percent(self):
        self.assertEqual(wallpaper.opacity_percent({"opacity": 1}), 0)
        self.assertEqual(wallpaper.opacity_percent({"opacity": 0.5}), 50)
        self.assertEqual(wallpaper.opacity_percent({"opacity": 0}), 100)
        self.assertEqual(wallpaper.opacity_percent({}), 0)
        self.assertEqual(wallpaper.opacity_percent({"opacity": "bad"}), 0)


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.calls = []
        self.procs = []

        def runner(argv):
            self.calls.append(argv)
            proc = FakeProcess()
            self.procs.append(proc)
            return proc

        self.runner = runner

    def sync(self, answer, data=b"IMG"):
        client = FakeClient(answer=answer, data=data)
        sync = wallpaper.WallpaperSync(
            client, cache_dir=self.tmp.name, runner=self.runner, converter="")
        return sync, client

    def test_unchanged_pick_is_current_success(self):
        answer = {"ok": 1, "background_colour": "#123456",
                  "wallpaper": {"kind": "plain", "value": "theme"}}
        sync, _client = self.sync(answer)
        self.assertFalse(sync.is_current(answer))
        self.assertTrue(sync.apply(answer))
        self.assertTrue(sync.is_current(answer))
        other = dict(answer, background_colour="#654321")
        self.assertFalse(sync.is_current(other))
        self.assertFalse(sync.is_current({"ok": False}))

    def test_landscape_downloads_and_starts_once(self):
        answer = {"ok": 1, "background_colour": "#000000",
                  "wallpaper": {"kind": "landscape", "url": "/images/one.jpg",
                                "opacity": 1}}
        sync, client = self.sync(answer)
        self.assertTrue(sync.apply(answer))
        path = os.path.join(self.tmp.name, "wallpaper.jpg")
        self.assertEqual(client.urls, ["/images/one.jpg"])
        with open(path, "rb") as handle:
            self.assertEqual(handle.read(), b"IMG")
        self.assertEqual(self.calls, [["swaybg", "-i", path, "-m", "fill"]])
        self.assertFalse(sync.apply(answer))
        self.assertEqual(len(self.calls), 1)
        self.assertFalse(self.procs[0].terminated)

    def test_changed_pick_restarts_swaybg(self):
        first = {"ok": 1, "wallpaper": {"kind": "landscape", "url": "/a.jpg"}}
        second = {"ok": 1, "wallpaper": {"kind": "landscape", "url": "/b.jpg"}}
        sync, client = self.sync(first)
        self.assertTrue(sync.apply(first))
        self.assertTrue(sync.apply(second))
        self.assertEqual(len(self.calls), 2)
        self.assertTrue(self.procs[0].terminated)
        self.assertEqual(client.urls, ["/a.jpg", "/b.jpg"])

    def test_house_pick(self):
        answer = {"ok": 1, "wallpaper": {
            "kind": "house",
            "house": {"uuid": "u1", "url": "/file_open?file=a.png&app=marker"}}}
        sync, client = self.sync(answer)
        self.assertTrue(sync.apply(answer))
        path = os.path.join(self.tmp.name, "wallpaper.png")
        self.assertEqual(client.urls, ["/file_open?file=a.png&app=marker"])
        self.assertEqual(self.calls, [["swaybg", "-i", path, "-m", "fill"]])

    def test_plain_uses_background_colour(self):
        answer = {"ok": 1, "background_colour": "#abcdef",
                  "wallpaper": {"kind": "plain", "value": "theme"}}
        sync, client = self.sync(answer)
        self.assertTrue(sync.apply(answer))
        self.assertEqual(self.calls, [["swaybg", "-c", "#abcdef"]])
        self.assertEqual(client.urls, [])

    def test_failed_download_keeps_the_old_wallpaper(self):
        answer = {"ok": 1, "wallpaper": {"kind": "landscape", "url": "/a.jpg"}}
        sync, client = self.sync(answer, data=b"")
        self.assertFalse(sync.apply(answer))
        self.assertEqual(self.calls, [])
        client.data = b"IMG"
        self.assertTrue(sync.apply(answer))
        self.assertEqual(len(self.calls), 1)

    def test_run_polls_and_stops(self):
        answer = {"ok": 1, "wallpaper": {"kind": "plain", "value": "plain"},
                  "background_colour": "#101010"}
        sync, client = self.sync(answer)
        seen = []

        def fake_run(_interval, _stop):
            seen.append(sync.apply(answer))
            sync.stop()

        # run() drives the same apply path; the stop event ends the wait loop.
        import threading
        stop = threading.Event()
        calls = {"n": 0}

        def get_json(_path):
            calls["n"] += 1
            if calls["n"] >= 1:
                stop.set()
            return answer

        client.get_json = get_json
        sync.run(interval=5, stop_event=stop)
        self.assertEqual(calls["n"], 1)
        self.assertEqual(self.calls, [["swaybg", "-c", "#101010"]])


class FakeCompositorIpc:
    def __init__(self, answer=None):
        self.answer = answer or {"ok": True}
        self.calls = []

    def background_colour(self, colour):
        self.calls.append(("colour", colour))
        return self.answer

    def background_image(self, image_path, colour=None):
        self.calls.append(("image", image_path, colour))
        return self.answer


class CompositorWallpaperTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.answers = []

    def sync(self, answer, data=b"IMG", converter="magick", convert_ok=True):
        client = FakeClient(answer=answer, data=data)
        ipc = FakeCompositorIpc()
        calls = []

        def convert(argv):
            calls.append(argv)
            if not convert_ok:
                return 1
            with open(argv[-1], "wb") as handle:
                handle.write(b"P6\n1 1\n255\n\001\002\003")
            return 0

        sync = wallpaper.WallpaperSync(
            client, cache_dir=self.tmp.name, converter=converter,
            compositor_ipc=ipc, converter_runner=convert)
        return sync, client, ipc, calls

    def test_plain_sets_the_compositor_colour(self):
        answer = {"ok": 1, "background_colour": "#abcdef",
                  "wallpaper": {"kind": "plain", "value": "theme"}}
        sync, client, ipc, calls = self.sync(answer)
        self.assertTrue(sync.apply(answer))
        self.assertEqual(ipc.calls, [("colour", "#abcdef")])
        self.assertEqual(client.urls, [])
        self.assertEqual(calls, [])
        self.assertFalse(sync.apply(answer))
        self.assertEqual(len(ipc.calls), 1)

    def test_picture_converts_and_feeds_the_compositor(self):
        answer = {"ok": 1, "background_colour": "#000000",
                  "wallpaper": {"kind": "landscape", "url": "/images/one.jpg",
                                "opacity": 1}}
        sync, client, ipc, calls = self.sync(answer)
        self.assertTrue(sync.apply(answer))
        path = os.path.join(self.tmp.name, "wallpaper.jpg")
        ppm = os.path.join(self.tmp.name, "wallpaper.ppm")
        self.assertEqual(client.urls, ["/images/one.jpg"])
        self.assertEqual(calls[0][0], "magick")
        self.assertEqual(calls[0][1], path)
        self.assertEqual(calls[0][2:4], ["-depth", "8"])
        tmp_ppm = os.path.join(self.tmp.name, "wallpaper.tmp.ppm")
        self.assertEqual(calls[0][4], tmp_ppm)
        self.assertEqual(ipc.calls, [("image", ppm, "#000000")])

    def test_changed_picture_keeps_the_compositor_updated(self):
        first = {"ok": 1, "background_colour": "#000000",
                 "wallpaper": {"kind": "landscape", "url": "/a.jpg"}}
        second = {"ok": 1, "background_colour": "#000000",
                  "wallpaper": {"kind": "landscape", "url": "/b.jpg"}}
        sync, client, ipc, calls = self.sync(first)
        self.assertTrue(sync.apply(first))
        self.assertTrue(sync.apply(second))
        self.assertEqual([c[0] for c in ipc.calls], ["image", "image"])
        self.assertEqual(client.urls, ["/a.jpg", "/b.jpg"])

    def test_missing_converter_falls_back_to_colour(self):
        answer = {"ok": 1, "background_colour": "#123456",
                  "wallpaper": {"kind": "landscape", "url": "/a.jpg"}}
        sync, client, ipc, calls = self.sync(answer, converter="", convert_ok=False)
        self.assertTrue(sync.apply(answer))
        self.assertEqual(ipc.calls, [("colour", "#123456")])

    def test_failed_download_keeps_the_old_background(self):
        answer = {"ok": 1, "background_colour": "#000000",
                  "wallpaper": {"kind": "landscape", "url": "/a.jpg"}}
        sync, client, ipc, calls = self.sync(answer, data=b"")
        self.assertFalse(sync.apply(answer))
        self.assertEqual(ipc.calls, [])


if __name__ == "__main__":
    unittest.main()
