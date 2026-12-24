"""The JawnOS padlock lock screen driver (jawnos_desktop.lock).

Exercises the manager handshake, the lock-surface stdin/stdout protocol and
the unlock-by-other-device wait without a Wayland compositor or a live house.

    python3 -m unittest discover -s desktop/tests -p 'test_lock.py'
"""

import io
import os
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import core, lock, usage  # noqa: E402


class FakeClient:
    def __init__(self, states=None):
        self.states = list(states or [])
        self.posts = []
        self.gets = []

    def post_form(self, path, data=None, timeout=None):
        self.posts.append((path, dict(data or {})))
        if path == "/manager/lock_session":
            return {"ok": 1, "target": (data or {}).get("device_uuid", "")}
        if path == "/manager/security/padlock_phone_show":
            return {"ok": 1, "request_id": "r1"}
        return {"ok": 0}

    def get_json(self, path, timeout=None):
        self.gets.append(path)
        if self.states:
            return self.states.pop(0)
        return {"ok": 1, "locked": 0}


class FakeProc:
    """A real pipe for stdout so the driver's reader thread works unchanged."""

    def __init__(self, lines=()):
        read_fd, write_fd = os.pipe()
        self.write_fd = write_fd
        self.stdout = os.fdopen(read_fd, "r", encoding="utf-8")
        self.stdin = io.StringIO()
        self.rc = None
        for line in lines:
            self.feed(line)

    def feed(self, line):
        os.write(self.write_fd, (line + "\n").encode("utf-8"))

    def poll(self):
        return self.rc

    def wait(self, timeout=None):
        if self.rc is None:
            self.rc = 0
        return self.rc

    def terminate(self):
        self.rc = -15

    def kill(self):
        self.rc = -9

    def close(self):
        for closer in (lambda: os.close(self.write_fd),
                       lambda: self.stdout.close()):
            try:
                closer()
            except OSError:
                pass
            except ValueError:
                pass


class PureTests(unittest.TestCase):
    def test_title_for_scope_and_override(self):
        self.assertEqual(lock.title_for("all"), "The house is locked.")
        self.assertEqual(lock.title_for("screen"), "This screen is locked.")
        self.assertEqual(lock.title_for("all", "Locked here"), "Locked here")

    def test_is_unlocked_fails_closed(self):
        self.assertFalse(lock.is_unlocked({}))
        self.assertFalse(lock.is_unlocked({"ok": 0}))
        self.assertFalse(lock.is_unlocked({"ok": 1, "locked": 1}))
        self.assertFalse(lock.is_unlocked(
            {"ok": 1, "locked": 0, "global_locked": 1}))
        self.assertTrue(lock.is_unlocked(
            {"ok": 1, "locked": 0, "global_locked": 1}, house=False))
        self.assertTrue(lock.is_unlocked({"ok": 1, "locked": 0}))

    def test_lock_session_sends_scope_and_device(self):
        client = FakeClient()
        answer = lock.lock_session(client, scope="all", device_uuid="devA")
        self.assertTrue(answer["ok"])
        self.assertEqual(client.posts, [(
            "/manager/lock_session",
            {"scope": "all", "device_uuid": "devA"})])
        client = FakeClient()
        lock.lock_session(client, scope="screen", device_uuid="devB")
        self.assertEqual(client.posts[0][1]["scope"], "")
        self.assertEqual(client.posts[0][1]["device_uuid"], "devB")
        client = FakeClient()
        lock.lock_session(client, device_uuid="devC")
        self.assertEqual(client.posts[0][1]["scope"], "")
        self.assertEqual(client.posts[0][1]["device_uuid"], "devC")

    def test_local_device_uuid_reads_the_webkit_store(self):
        with tempfile.TemporaryDirectory() as root:
            store = os.path.join(root, "jawnos-desktop", "localstorage")
            os.makedirs(store)
            path = os.path.join(store, "https_127.0.0.1_3000.localstorage")
            con = sqlite3.connect(path)
            con.execute("create table ItemTable (key text primary key, value text)")
            con.execute("insert into ItemTable (key, value) values (?, ?)",
                        ("device_uuid", "devLocal1"))
            con.commit()
            con.close()
            self.assertEqual(
                core.local_device_uuid(jawn_dir=root, data_root=root),
                "devLocal1")
            self.assertEqual(core.local_device_uuid(
                jawn_dir=root, data_root=os.path.join(root, "none")), "")

    def test_ask_for_unlock_posts_the_phone_prompt(self):
        client = FakeClient()
        lock.ask_for_unlock(client, target="devB", device_uuid="devA")
        self.assertEqual(client.posts, [(
            "/manager/security/padlock_phone_show",
            {"mode": "locker", "target": "devB", "device_uuid": "devA"})])

    def test_padlock_state_queries_the_device(self):
        client = FakeClient([{"ok": 1, "locked": 0}])
        state = lock.padlock_state(client, "devA")
        self.assertEqual(state["locked"], 0)
        self.assertEqual(client.gets,
                         ["/manager/security/padlock_state?device_uuid=devA"])

    def test_ui_binary_path_is_the_compositor_build(self):
        path = lock.ui_binary_path("/tmp/root")
        self.assertEqual(path,
                         "/tmp/root/desktop/compositor/build/jawnos-lock-ui")

    def test_ensure_ui_builds_only_when_missing(self):
        with tempfile.TemporaryDirectory() as root:
            script = os.path.join(root, "desktop", "compositor",
                                  "build-lock.sh")
            os.makedirs(os.path.dirname(script))
            with open(script, "w", encoding="utf-8") as handle:
                handle.write("#!/bin/sh\n")
            binary = lock.ui_binary_path(root)
            calls = []

            def runner(argv, **kwargs):
                calls.append(argv)
                os.makedirs(os.path.dirname(binary), exist_ok=True)
                with open(binary, "w", encoding="utf-8") as handle:
                    handle.write("#!/bin/sh\n")
                os.chmod(binary, 0o755)

            self.assertEqual(lock.ensure_ui(root=root, runner=runner), binary)
            self.assertEqual(len(calls), 1)
            self.assertEqual(lock.ensure_ui(root=root, runner=runner), binary)
            self.assertEqual(len(calls), 1)
            self.assertEqual(lock.ensure_ui(root="/nonexistent"), "")


class DriverTests(unittest.TestCase):
    def test_default_scope_is_this_screen(self):
        client = FakeClient([
            {"ok": 1, "device": "devA", "locked": 1},
            {"ok": 1, "locked": 0},
        ])
        proc = FakeProc(["locked"])
        try:
            with mock.patch.object(core, "local_device_uuid", return_value=""):
                driver = lock.LockDriver(
                    "/bin/jawnos-lock-ui", client=client, poll_interval=0.02,
                    locked_timeout=2.0, popen=lambda argv: proc)
                self.assertEqual(driver.scope, "screen")
                self.assertEqual(driver.title, lock.TITLE_SCREEN)
                self.assertEqual(driver.run(), 0)
            self.assertEqual(client.posts[0], (
                "/manager/lock_session",
                {"scope": "", "device_uuid": "devA"}))
            self.assertEqual(client.posts[1][1]["target"], "devA")
        finally:
            proc.close()

    def test_screen_scope_uses_the_local_device_when_the_state_has_none(self):
        client = FakeClient([
            {"ok": 1, "device": "", "locked": 1},
            {"ok": 1, "locked": 0},
        ])
        proc = FakeProc(["locked"])
        try:
            with mock.patch.object(core, "local_device_uuid", return_value="devLocal"):
                driver = lock.LockDriver(
                    "/bin/jawnos-lock-ui", client=client, poll_interval=0.02,
                    locked_timeout=2.0, popen=lambda argv: proc)
                self.assertEqual(driver.run(), 0)
            self.assertEqual(client.posts[0], (
                "/manager/lock_session",
                {"scope": "", "device_uuid": "devLocal"}))
            self.assertEqual(client.posts[1][1]["target"], "devLocal")
        finally:
            proc.close()

    def test_lock_asks_phone_and_unlocks_when_state_opens(self):
        client = FakeClient([
            {"ok": 1, "device": "devA", "locked": 1},
            {"ok": 1, "locked": 1},
            {"ok": 1, "locked": 0},
        ])
        proc = FakeProc(["locked", "ask"])
        try:
            driver = lock.LockDriver(
                "/bin/jawnos-lock-ui", client=client, scope="all",
                poll_interval=0.02, locked_timeout=2.0,
                popen=lambda argv: proc)
            self.assertEqual(driver.run(), 0)
            written = proc.stdin.getvalue()
            self.assertIn("status " + lock.ASKED_STATUS, written)
            self.assertTrue(written.splitlines()[-1] == "unlock")
            paths = [path for path, _data in client.posts]
            self.assertEqual(paths.count(
                "/manager/security/padlock_phone_show"), 2)
            self.assertEqual(paths[0], "/manager/lock_session")
            self.assertEqual(client.posts[0][1],
                             {"scope": "all", "device_uuid": "devA"})
            self.assertTrue(any(
                path == "/manager/security/padlock_state?device_uuid=devA"
                for path in client.gets))
        finally:
            proc.close()

    def test_screen_scope_locks_only_this_device(self):
        client = FakeClient([
            {"ok": 1, "device": "devA", "locked": 1},
            {"ok": 1, "locked": 0},
        ])
        proc = FakeProc(["locked"])
        try:
            driver = lock.LockDriver(
                "/bin/jawnos-lock-ui", client=client, scope="screen",
                poll_interval=0.02, locked_timeout=2.0,
                popen=lambda argv: proc)
            self.assertEqual(driver.title, lock.TITLE_SCREEN)
            self.assertEqual(driver.run(), 0)
            self.assertEqual(client.posts[0],
                             ("/manager/lock_session",
                              {"scope": "", "device_uuid": "devA"}))
            self.assertEqual(client.posts[1][1]["target"], "devA")
        finally:
            proc.close()

    def test_refused_lock_surface_fails(self):
        client = FakeClient()
        proc = FakeProc(["finished"])
        try:
            driver = lock.LockDriver(
                "/bin/jawnos-lock-ui", client=client, poll_interval=0.02,
                locked_timeout=0.5, popen=lambda argv: proc)
            self.assertEqual(driver.run(), 1)
            self.assertEqual(client.posts, [])
        finally:
            proc.close()

    def test_surface_exit_before_unlock_is_reported(self):
        client = FakeClient([
            {"ok": 1, "device": "devA", "locked": 1},
            {"ok": 1, "locked": 1},
        ])
        proc = FakeProc(["locked"])
        proc.rc = 1
        try:
            driver = lock.LockDriver(
                "/bin/jawnos-lock-ui", client=client, poll_interval=0.02,
                locked_timeout=1.0, popen=lambda argv: proc, max_relaunches=1)
            self.assertEqual(driver.run(), 1)
        finally:
            proc.close()

    def test_crashed_lock_surface_is_replaced_while_locked(self):
        client = FakeClient([
            {"ok": 1, "device": "devA", "locked": 1},
            {"ok": 1, "locked": 1},
            {"ok": 1, "locked": 0},
        ])
        procs = []

        def popen(argv):
            proc = FakeProc(["locked"])
            if not procs:
                # The first surface locked, then crashed before unlock.
                proc.rc = 1
            procs.append(proc)
            return proc

        try:
            driver = lock.LockDriver(
                "/bin/jawnos-lock-ui", client=client, poll_interval=0.02,
                locked_timeout=1.0, popen=popen, max_relaunches=2)
            self.assertEqual(driver.run(), 0)
            self.assertEqual(len(procs), 2)
            self.assertEqual(driver.relaunches, 1)
            self.assertIn("unlock", procs[1].stdin.getvalue())
            self.assertIn("status " + lock.ASKED_STATUS,
                          procs[1].stdin.getvalue())
            lock_posts = [path for path, _data in client.posts
                          if path == "/manager/lock_session"]
            self.assertEqual(len(lock_posts), 1)
        finally:
            for proc in procs:
                proc.close()

    def test_repeated_lock_surface_crashes_stop_after_the_limit(self):
        client = FakeClient([
            {"ok": 1, "device": "devA", "locked": 1},
            {"ok": 1, "locked": 1},
            {"ok": 1, "locked": 1},
            {"ok": 1, "locked": 1},
        ])
        procs = []

        def popen(argv):
            proc = FakeProc(["locked"])
            proc.rc = 1
            procs.append(proc)
            return proc

        try:
            driver = lock.LockDriver(
                "/bin/jawnos-lock-ui", client=client, poll_interval=0.02,
                locked_timeout=1.0, popen=popen, max_relaunches=2)
            self.assertEqual(driver.run(), 1)
            self.assertEqual(len(procs), 3)
            self.assertEqual(driver.relaunches, 2)
        finally:
            for proc in procs:
                proc.close()


class ManagerClientRetryTests(unittest.TestCase):
    def client(self):
        client = usage.ManagerClient(jawn_dir=tempfile.mkdtemp())
        client._base = "https://127.0.0.1:1"
        return client

    def stub(self, client, answers):
        calls = []

        def fetch(path, body=None, content_type=None, limit=65536, timeout=None):
            calls.append(path)
            item = answers.pop(0) if answers else None
            if isinstance(item, tuple):
                return item
            return item, (200 if item is not None else 0)

        client._fetch = fetch
        return calls

    def test_get_json_resets_a_stale_session_and_retries(self):
        client = self.client()
        resets = []
        original = client.reset_session

        def reset():
            resets.append(1)
            original()

        client.reset_session = reset
        calls = self.stub(client, [
            b"<!DOCTYPE html><html>denied</html>",
            b'{"ok": true, "locked": 0}',
        ])
        self.assertEqual(client.get_json("/manager/security/padlock_state"),
                         {"ok": True, "locked": 0})
        self.assertEqual(len(calls), 2)
        self.assertEqual(resets, [1])

    def test_post_form_resets_a_stale_session_and_retries(self):
        client = self.client()
        calls = self.stub(client, [
            b"<html>denied</html>",
            b'{"ok": 1}',
        ])
        self.assertEqual(client.post_form("/manager/lock_session", {"scope": ""}),
                         {"ok": 1})
        self.assertEqual(len(calls), 2)

    def test_get_json_resets_on_unauthorized_status_and_retries(self):
        client = self.client()
        resets = []
        original = client.reset_session

        def reset():
            resets.append(1)
            original()

        client.reset_session = reset
        calls = self.stub(client, [
            (None, 401),
            (b'{"ok": true, "locked": 0}', 200),
        ])
        self.assertEqual(client.get_json("/manager/security/padlock_state"),
                         {"ok": True, "locked": 0})
        self.assertEqual(len(calls), 2)
        self.assertEqual(resets, [1])

    def test_json_requests_read_the_large_lock_reply(self):
        client = self.client()
        seen = []

        def fetch(path, body=None, content_type=None, limit=65536, timeout=None):
            seen.append(limit)
            return b'{"ok": 1}', 200

        client._fetch = fetch
        self.assertEqual(client.post_form("/manager/lock_session", {"scope": "all"}),
                         {"ok": 1})
        self.assertEqual(client.get_json("/manager/security/padlock_state"),
                         {"ok": 1})
        self.assertEqual(len(seen), 2)
        self.assertTrue(all(limit >= usage.JSON_REPLY_LIMIT for limit in seen))

    def test_no_answer_returns_none_without_resetting(self):
        client = self.client()
        resets = []
        original = client.reset_session
        client.reset_session = lambda: (resets.append(1), original())[1]
        calls = self.stub(client, [None, b'{"ok": 1}'])
        self.assertIsNone(client.get_json("/x"))
        self.assertEqual(len(calls), 1)
        self.assertEqual(resets, [])


if __name__ == "__main__":
    unittest.main()
