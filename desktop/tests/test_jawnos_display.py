"""jawnos-display on the JawnOS compositor session.

Runs the real shell script against a fake compositor socket (and the real
jawnos-compositor-ctl client) without a compositor or display:

    python3 -m unittest discover -s desktop/tests -p 'test_jawnos_display.py'
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), os.pardir, os.pardir))
SCRIPT = os.path.join(ROOT, "desktop", "mkosi", "mkosi.extra", "usr", "local",
                      "bin", "jawnos-display")
CTL = os.path.join(ROOT, "desktop", "jawnos-compositor-ctl")
TRANSFORMS = ("normal", "90", "180", "270", "flipped", "flipped-90",
              "flipped-180", "flipped-270")


class FakeCompositor:
    """A stateful outputs/mode socket server matching desktop/compositor/ipc.c."""

    def __init__(self, outputs):
        self.outputs = outputs
        self.requests = []
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "jawnos-compositor.sock")
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.path)
        self.sock.listen(8)
        self.sock.settimeout(0.2)
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _answer(self, line):
        tokens = line.split()
        if not tokens:
            return {"ok": False, "error": "empty command"}
        if tokens[0] == "outputs":
            return {"ok": True, "outputs": self.outputs}
        if tokens[0] == "output" and len(tokens) == 3 and tokens[2] in ("enable", "disable"):
            name = tokens[1]
            state = tokens[2] == "enable"
            for row in self.outputs:
                if row["name"] == name:
                    row["enabled"] = state
                    return {"ok": True, "name": name, "enabled": state}
            return {"ok": False, "error": "no such output"}
        if tokens[0] == "output" and len(tokens) == 4 and tokens[2] == "mode":
            name, mode = tokens[1], tokens[3]
            try:
                width, height = (int(part) for part in mode.split("x", 1))
            except (TypeError, ValueError):
                return {"ok": False, "error": "bad mode (want WxH)"}
            for row in self.outputs:
                if row["name"] == name:
                    row["mode_width"] = width
                    row["mode_height"] = height
                    return {"ok": True, "name": name, "mode": mode}
            return {"ok": False, "error": "no such output"}
        if tokens[0] == "output" and len(tokens) == 4 and tokens[2] == "scale":
            name = tokens[1]
            try:
                scale = float(tokens[3])
            except (TypeError, ValueError):
                return {"ok": False, "error": "bad scale (want 0.5..4)"}
            if not (0.5 <= scale <= 4.0):
                return {"ok": False, "error": "bad scale (want 0.5..4)"}
            for row in self.outputs:
                if row["name"] == name:
                    row["scale"] = scale
                    return {"ok": True, "name": name, "scale": scale}
            return {"ok": False, "error": "no such output"}
        if tokens[0] == "output" and len(tokens) == 4 and tokens[2] == "transform":
            name, transform = tokens[1], tokens[3]
            if transform not in TRANSFORMS:
                return {"ok": False, "error": "bad transform"}
            for row in self.outputs:
                if row["name"] == name:
                    row["transform"] = transform
                    return {"ok": True, "name": name,
                            "transform": transform}
            return {"ok": False, "error": "no such output"}
        return {"ok": False, "error": "unknown command"}

    def _serve(self):
        while not self.stop.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            with conn:
                data = conn.recv(4096)
                line = data.decode("utf-8", "replace").strip()
                if not line:
                    continue
                self.requests.append(line)
                conn.sendall((json.dumps(self._answer(line)) + "\n").encode())

    def close(self):
        self.stop.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self.thread.join(timeout=1.0)
        self.dir.cleanup()


def output_row(name, mode, modes, x=0, y=0, w=0, h=0, scale=1.0, enabled=True,
               transform="normal"):
    try:
        mode_w, mode_h = (int(part) for part in mode.split("x", 1))
    except (AttributeError, ValueError):
        mode_w, mode_h = 0, 0
    return {
        "name": name, "x": x, "y": y,
        "w": w or mode_w, "h": h or mode_h,
        "mode_width": mode_w, "mode_height": mode_h,
        "scale": scale, "transform": transform, "enabled": enabled,
        "modes": modes,
    }


class DisplayCompositorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.log = os.path.join(self.tmp.name, "display.log")
        self.runtime = os.path.join(self.tmp.name, "run")
        os.makedirs(self.runtime, exist_ok=True)

    def run_display(self, fake, *args):
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": self.tmp.name,
            "XDG_RUNTIME_DIR": self.runtime,
            "JAWNOS_COMPOSITOR_SOCKET": fake.path if fake else
                os.path.join(self.runtime, "missing.sock"),
            "JAWNOS_COMPOSITOR_CTL": CTL,
            "JAWNOS_DISPLAY_LOG": self.log,
        }
        proc = subprocess.run(["sh", SCRIPT] + list(args), env=env,
                              capture_output=True, text=True, timeout=30)
        return proc

    def read_log(self):
        try:
            with open(self.log, "r", encoding="utf-8") as handle:
                return handle.read()
        except OSError:
            return ""

    def test_script_passes_sh_syntax_check(self):
        proc = subprocess.run(["sh", "-n", SCRIPT], capture_output=True,
                              text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_list_reads_outputs_and_modes(self):
        fake = FakeCompositor([output_row(
            "HDMI-1", "1366x768", ["1366x768", "1280x720"])])
        try:
            proc = self.run_display(fake, "--list")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("HDMI-1: 1366x768", proc.stdout)
            self.assertIn("modes: 1366x768 1280x720", proc.stdout)
            self.assertEqual(fake.requests, ["outputs"])
        finally:
            fake.close()

    def test_list_shows_scale_and_transform(self):
        fake = FakeCompositor([output_row(
            "HDMI-1", "1920x1080", ["1920x1080"], scale=1.5,
            transform="90")])
        try:
            proc = self.run_display(fake, "--list")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("[scale 1.5]", proc.stdout)
            self.assertIn("[transform 90]", proc.stdout)
        finally:
            fake.close()

    def test_output_selector_targets_a_named_output(self):
        fake = FakeCompositor([
            output_row("eDP-1", "1366x768", ["1366x768"]),
            output_row("HDMI-1", "1280x720", ["1280x720"]),
        ])
        try:
            proc = self.run_display(fake, "--output", "HDMI-1",
                                    "--scale", "1.5")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "HDMI-1 1.5")
            self.assertEqual(fake.requests,
                             ["outputs", "output HDMI-1 scale 1.5"])
            self.assertAlmostEqual(fake.outputs[1]["scale"], 1.5)
            self.assertAlmostEqual(fake.outputs[0]["scale"], 1.0)
        finally:
            fake.close()
        fake = FakeCompositor([
            output_row("eDP-1", "1366x768", ["1366x768"]),
            output_row("HDMI-1", "1280x720", ["1280x720"]),
        ])
        try:
            proc = self.run_display(fake, "--output=HDMI-1", "--cycle")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "1024x768")
            self.assertIn("output HDMI-1 mode 1024x768", fake.requests)
        finally:
            fake.close()

    def test_scale_sets_the_focused_output(self):
        fake = FakeCompositor([output_row(
            "HDMI-1", "1920x1080", ["1920x1080"])])
        try:
            proc = self.run_display(fake, "--scale", "1.5")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "HDMI-1 1.5")
            self.assertIn("output HDMI-1 scale 1.5", fake.requests)
            self.assertAlmostEqual(fake.outputs[0]["scale"], 1.5)
        finally:
            fake.close()
        fake = FakeCompositor([output_row(
            "HDMI-1", "1920x1080", ["1920x1080"])])
        try:
            proc = self.run_display(fake, "--scale", "9")
            self.assertEqual(proc.returncode, 1, proc.stderr)
            self.assertIn("was refused", self.read_log())
        finally:
            fake.close()

    def test_transform_sets_the_focused_output(self):
        fake = FakeCompositor([output_row(
            "HDMI-1", "1920x1080", ["1920x1080"])])
        try:
            proc = self.run_display(fake, "--transform", "90")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "HDMI-1 90")
            self.assertIn("output HDMI-1 transform 90", fake.requests)
            self.assertEqual(fake.outputs[0]["transform"], "90")
        finally:
            fake.close()
        fake = FakeCompositor([output_row(
            "HDMI-1", "1920x1080", ["1920x1080"])])
        try:
            proc = self.run_display(fake, "--transform", "sideways")
            self.assertEqual(proc.returncode, 1, proc.stderr)
            self.assertIn("was refused", self.read_log())
        finally:
            fake.close()

    def test_transform_output_selector_and_missing_value(self):
        fake = FakeCompositor([
            output_row("eDP-1", "1366x768", ["1366x768"]),
            output_row("HDMI-1", "1280x720", ["1280x720"]),
        ])
        try:
            proc = self.run_display(fake, "--output=HDMI-1",
                                    "--transform=flipped-90")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "HDMI-1 flipped-90")
            self.assertEqual(fake.outputs[0]["transform"], "normal")
            self.assertEqual(fake.outputs[1]["transform"], "flipped-90")
        finally:
            fake.close()
        proc = self.run_display(None, "--transform")
        self.assertEqual(proc.returncode, 2, proc.stderr)

    def test_once_upgrades_a_small_mode(self):
        fake = FakeCompositor([output_row(
            "HEADLESS-1", "640x480", ["640x480", "1360x768", "800x600"])])
        try:
            proc = self.run_display(fake, "--once")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(fake.requests[0], "outputs")
            self.assertIn("output HEADLESS-1 mode 1360x768", fake.requests)
            self.assertEqual(fake.outputs[0]["mode_width"], 1360)
            self.assertEqual(fake.outputs[0]["mode_height"], 768)
            self.assertIn("HEADLESS-1 is 640x480", self.read_log())
        finally:
            fake.close()

    def test_once_leaves_a_working_mode_alone(self):
        fake = FakeCompositor([output_row(
            "eDP-1", "1366x768", ["1366x768", "1920x1080"])])
        try:
            proc = self.run_display(fake, "--once")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(fake.requests, ["outputs"])
            self.assertIn("already have a working mode", self.read_log())
        finally:
            fake.close()

    def test_cycle_moves_to_the_next_safe_mode(self):
        fake = FakeCompositor([output_row(
            "HDMI-1", "1366x768", ["1366x768", "1920x1080"])])
        try:
            proc = self.run_display(fake, "--cycle")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), "1920x1080")
            self.assertIn("output HDMI-1 mode 1920x1080", fake.requests)
        finally:
            fake.close()

    def test_once_enables_a_disabled_output(self):
        fake = FakeCompositor([output_row(
            "HDMI-1", "", ["1366x768"], enabled=False)])
        try:
            proc = self.run_display(fake, "--once")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("output HDMI-1 enable", fake.requests)
            self.assertIn("output HDMI-1 mode 1360x768", fake.requests)
            self.assertTrue(fake.outputs[0]["enabled"])
        finally:
            fake.close()

    def test_no_session_exits_cleanly(self):
        proc = self.run_display(None, "--once")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("nothing to do", proc.stderr)


if __name__ == "__main__":
    unittest.main()
