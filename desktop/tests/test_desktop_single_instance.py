"""One desktop window per user: the control socket, the focus forward and
the one-off exclusions, without a display or either toolkit:

    python3 -m unittest discover -s desktop/tests -p 'test_desktop_single_instance.py'
"""

import json
import os
import socket
import stat
import sys
import tempfile
import threading
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import core_paths, single_instance  # noqa: E402


class ControlPathTests(unittest.TestCase):
    def test_environment_override(self):
        with mock.patch.dict(os.environ,
                             {single_instance.CONTROL_SOCKET_ENV: "/tmp/ctl.sock"}):
            self.assertEqual(single_instance.control_socket_path(), "/tmp/ctl.sock")

    def test_default_under_state_dir(self):
        with mock.patch.dict(os.environ, {single_instance.CONTROL_SOCKET_ENV: ""}), \
                mock.patch.object(core_paths, "state_dir", return_value="/state"):
            self.assertEqual(
                single_instance.control_socket_path(),
                os.path.join("/state", single_instance.CONTROL_SOCKET_NAME))


class ShouldForwardTests(unittest.TestCase):
    def test_plain_launch_forwards(self):
        with mock.patch.dict(os.environ, {single_instance.ENABLE_ENV: ""}):
            self.assertTrue(single_instance.should_forward([]))
            self.assertTrue(single_instance.should_forward(["--engine", "qt"]))

    def test_probe_and_call_are_one_off_windows(self):
        for argv in (["--probe"], ["--call", "handle"], ["--call=handle"],
                     ["--capture", "/tmp/out.png"], ["--measure-pid", "12"]):
            self.assertTrue(single_instance.is_one_off(argv), argv)
            self.assertFalse(single_instance.should_forward(argv), argv)

    def test_opt_out_disables_forwarding(self):
        with mock.patch.dict(os.environ, {single_instance.ENABLE_ENV: "0"}):
            self.assertFalse(single_instance.should_forward([]))
            self.assertFalse(single_instance.single_instance_enabled())


class RequestValidationTests(unittest.TestCase):
    def test_focus_and_ping(self):
        self.assertEqual(single_instance.control_parse_request('{"cmd":"focus"}'),
                         ({"cmd": "focus"}, None))
        self.assertEqual(single_instance.control_parse_request('{"cmd":"ping"}'),
                         ({"cmd": "ping"}, None))

    def test_bad_requests_are_refused(self):
        cases = ["", "not json", "[]", "{}", '{"cmd":"open"}', '{"cmd":"eval"}']
        for raw in cases:
            request, error = single_instance.control_parse_request(raw)
            self.assertIsNone(request, raw[:40])
            self.assertTrue(error, raw[:40])
        request, error = single_instance.control_parse_request(
            json.dumps({"cmd": "x" * (single_instance.CONTROL_MAX_REQUEST + 1)}))
        self.assertIsNone(request)
        self.assertTrue(error)


class ServerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "ctl.sock")
        self.focused = 0

    def _focus(self):
        self.focused += 1
        return True

    def _start(self, focus=None):
        listener = single_instance.control_listen(self.path)
        self.assertIsNotNone(listener)
        server = single_instance.FocusServer.start_listener(
            listener, self.path, focus or self._focus)
        self.addCleanup(server.stop)
        return server

    def _pump_until(self, server, answered):
        for _ in range(200):
            server.pump()
            if answered.is_set():
                return
            answered.wait(0.01)

    def test_socket_is_user_only(self):
        self._start()
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)

    def test_ping_answers_without_the_gui_pump(self):
        self._start()
        answer = single_instance.control_request(
            {"cmd": "ping"}, socket_path=self.path)
        self.assertTrue(answer["ok"])
        self.assertEqual(answer["app"], "jawnos-desktop")
        self.assertEqual(self.focused, 0)

    def test_forward_focus_raises_the_window_on_pump(self):
        server = self._start()
        answered = threading.Event()
        box = {}

        def send():
            box["answer"] = single_instance.forward_focus(
                socket_path=self.path, timeout=5.0)
            answered.set()

        thread = threading.Thread(target=send, daemon=True)
        thread.start()
        self._pump_until(server, answered)
        thread.join(timeout=5.0)
        self.assertTrue(box["answer"]["ok"])
        self.assertEqual(self.focused, 1)

    def test_a_focus_callback_failure_is_reported_not_raised(self):
        def boom():
            raise RuntimeError("no window")

        server = self._start(focus=boom)
        answered = threading.Event()
        box = {}

        def send():
            box["answer"] = single_instance.forward_focus(
                socket_path=self.path, timeout=5.0)
            answered.set()

        thread = threading.Thread(target=send, daemon=True)
        thread.start()
        self._pump_until(server, answered)
        thread.join(timeout=5.0)
        self.assertFalse(box["answer"]["ok"])

    def test_bad_json_answers_with_an_error(self):
        self._start()
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(2.0)
        try:
            sock.connect(self.path)
            sock.sendall(b"not json\n")
            raw = sock.recv(4096)
        finally:
            sock.close()
        answer = json.loads(raw.split(b"\n", 1)[0].decode("utf-8"))
        self.assertFalse(answer["ok"])
        self.assertTrue(answer["error"])

    def test_a_live_listener_keeps_its_socket(self):
        self._start()
        self.assertIsNone(single_instance.control_listen(self.path))

    def test_a_stale_socket_file_is_replaced(self):
        stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stale.bind(self.path)
        stale.close()
        self.assertTrue(os.path.exists(self.path))
        listener = single_instance.control_listen(self.path)
        try:
            self.assertIsNotNone(listener)
        finally:
            listener.close()
            os.unlink(self.path)

    def test_no_listener_returns_none(self):
        missing = os.path.join(self.tmp.name, "missing.sock")
        self.assertIsNone(single_instance.forward_focus(socket_path=missing))
        self.assertIsNone(single_instance.control_request(
            {"cmd": "ping"}, socket_path=missing))

    def test_stop_removes_the_socket_file(self):
        server = self._start()
        server.stop()
        self.assertFalse(os.path.exists(self.path))


if __name__ == "__main__":
    unittest.main()
