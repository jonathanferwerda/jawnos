#!/usr/bin/env python3
"""Unit tests for the desktop app's ownership of the floating Jawn.

The widget itself needs GTK and a display; these cover the lifetime rules the
shell depends on: pid-file reading, a real start/stop of a stand-in process,
and the display/systemd seams.
"""

import ast
import base64
import json
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import companion  # noqa: E402


WIDGET_STAND_IN = """#!/usr/bin/env python3
import os, sys, time
path = os.environ["TEST_WIDGET_PID"]
with open(path, "w", encoding="utf-8") as fh:
    fh.write(str(os.getpid()))
time.sleep(30)
"""


class CompanionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old = {key: os.environ.get(key) for key in (
            "XDG_STATE_HOME", "XDG_CONFIG_HOME", "DISPLAY", "WAYLAND_DISPLAY",
            "JAWNOS_WIDGET", "JAWNOS_NO_SYSTEMD", "TEST_WIDGET_PID")}
        os.environ["XDG_STATE_HOME"] = os.path.join(self.tmp.name, "state")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp.name, "config")
        os.environ["JAWNOS_NO_SYSTEMD"] = "1"
        os.environ["DISPLAY"] = ":99"
        os.environ.pop("WAYLAND_DISPLAY", None)
        self.script = os.path.join(self.tmp.name, "jawnos-voice-widget")
        with open(self.script, "w", encoding="utf-8") as fh:
            fh.write(WIDGET_STAND_IN)
        os.chmod(self.script, 0o755)
        os.environ["JAWNOS_WIDGET"] = self.script
        os.environ["TEST_WIDGET_PID"] = companion.pid_path()
        os.makedirs(os.path.dirname(companion.pid_path()), exist_ok=True)

    def tearDown(self):
        try:
            companion.stop(wait=1.0)
        except Exception:
            pass
        for key, value in self.old.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def test_pid_roundtrip_and_liveness(self):
        self.assertEqual(companion.read_pid(), 0)
        self.assertFalse(companion.alive(0))
        self.assertFalse(companion.alive("not a pid"))
        self.assertTrue(companion.alive(os.getpid()))
        self.assertFalse(companion.running())

    def test_a_real_widget_is_started_and_stopped(self):
        self.assertTrue(companion.start(os.getpid()))
        deadline = time.time() + 5
        while time.time() < deadline and not companion.running():
            time.sleep(0.05)
        self.assertTrue(companion.running(), "the stand-in widget writes its pid")
        pid = companion.read_pid()
        self.assertTrue(companion.alive(pid))
        self.assertTrue(companion.stop(wait=3.0))
        self.assertFalse(companion.alive(pid))
        self.assertEqual(companion.read_pid(), 0)

    def test_a_stale_pid_is_not_signalled(self):
        with open(companion.pid_path(), "w", encoding="utf-8") as fh:
            fh.write(str(os.getpid()))
        # This process is alive, but its command line is not the widget's.
        self.assertFalse(companion.running())
        self.assertFalse(companion.stop(wait=0.1))

    def test_a_widget_tied_to_an_older_app_is_replaced(self):
        self.assertTrue(companion.start(1))
        deadline = time.time() + 5
        while time.time() < deadline and not companion.running():
            time.sleep(0.05)
        old = companion.read_pid()
        self.assertEqual(companion.desktop_owner(old), 1)
        self.assertTrue(companion.start(os.getpid()))
        deadline = time.time() + 5
        while time.time() < deadline:
            if companion.running() and companion.read_pid() != old:
                break
            time.sleep(0.05)
        fresh = companion.read_pid()
        self.assertNotEqual(fresh, old, "the stale session's widget is replaced")
        self.assertEqual(companion.desktop_owner(fresh), os.getpid())

    def test_webui_surface_skips_the_overlay(self):
        from jawnos_desktop import session, voice_service
        session.set_surface('webui')
        with mock.patch.object(voice_service, 'start', return_value=True) as start, \
                mock.patch.object(companion, 'start') as face:
            self.assertFalse(companion.session_start(os.getpid()))
            start.assert_called_once_with()
            face.assert_not_called()
        self.assertEqual(session.surface(), 'webui')
        session.set_surface('desktop')
        self.assertEqual(session.surface(), 'desktop')

    def test_no_display_means_no_start(self):
        os.environ.pop("DISPLAY", None)
        os.environ.pop("WAYLAND_DISPLAY", None)
        self.assertFalse(companion.has_display())
        self.assertFalse(companion.start(os.getpid()))

    def test_missing_widget_is_a_quiet_no_op(self):
        os.environ["JAWNOS_WIDGET"] = os.path.join(self.tmp.name, "missing")
        self.assertFalse(companion.start(os.getpid()))

    def test_systemd_is_skipped_when_asked(self):
        os.environ["JAWNOS_NO_SYSTEMD"] = "1"
        self.assertFalse(companion._systemctl("stop"))


class ThejawnExtensionWidgetTests(unittest.TestCase):
    """The native bubble's circle actions, tap context and shared thread."""

    @classmethod
    def setUpClass(cls):
        cls.source_path = os.path.join(
            os.path.dirname(__file__), os.pardir, "jawnos_desktop", "widget.py")
        with open(cls.source_path, "r", encoding="utf-8") as fh:
            cls.source = fh.read()
        cls.tree = ast.parse(cls.source)
        ns = {"base64": base64, "json": json}
        keep = {"capture_form", "image_bytes", "context_payload",
                "thread_exchanges", "panel_turns", "panel_action_sig",
                "PULSE_IDLE_MS", "PULSE_ACTIVE_MS"}
        for node in cls.tree.body:
            if (isinstance(node, ast.FunctionDef) and node.name in keep) or (
                    isinstance(node, ast.Assign) and node.targets
                    and isinstance(node.targets[0], ast.Name)
                    and node.targets[0].id in keep):
                exec(compile(ast.Module(body=[node], type_ignores=[]),
                             cls.source_path, "exec"), ns)
        cls.ns = ns

    def function_source(self, name):
        for node in ast.walk(self.tree):
            if isinstance(node, ast.FunctionDef) and node.name == name:
                return ast.get_source_segment(self.source, node) or ""
        self.fail("widget.py has no function %s" % name)

    def test_circle_captures_then_offers_actions_without_auto_vision(self):
        src = self.function_source("_circle_look_thread")
        self.assertIn('"/manager/sound/wake/look"', src)
        self.assertIn('"op": "capture"', src)
        self.assertNotIn('"op": "detect"', src)
        ready = self.function_source("_circle_capture_ready")
        self.assertIn("self.capture = capture", ready)
        self.assertIn("Captured.", ready)
        build = self.function_source("build")
        for label in ("Read", "Copy", "Screenshot", "Translate", "Detect"):
            self.assertIn('"%s"' % label, build)
        self.assertIn("FlowBox", build)

    def test_circle_actions_use_the_look_ops_and_clipboard(self):
        action = self.function_source("_capture_action")
        self.assertIn("/manager/sound/wake/look", action)
        self.assertIn("capture_form(capture, action)", action)
        done = self.function_source("_capture_action_done")
        self.assertIn('action == "read"', done)
        self.assertIn('action == "translate"', done)
        self.assertIn('action == "detect"', done)
        self.assertIn('answer.get("speak")', done)
        self.assertIn("/manager/assistant/say",
                      self.function_source("_speak_answer"))
        copy = self.function_source("_capture_copy")
        self.assertIn("Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)", copy)
        self.assertIn("PixbufLoader", copy)
        self.assertIn("clipboard.set_image", copy)

    def test_screenshot_suggestions_and_save(self):
        fire = self.function_source("_capture_suggest_fire")
        self.assertIn("/manager/thejawn/apps/suggest?q=", fire)
        save = self.function_source("_capture_save_app")
        self.assertIn("/manager/thejawn/capture/save", save)
        self.assertIn('if app:', save)
        self.assertIn('form["app"] = app', save)
        done = self.function_source("_capture_save_done")
        self.assertIn('"Saved to "', done)
        self.assertIn('"Camera"', done)

    def test_context_tap_posts_layout_context_and_runs_actions(self):
        tap = self.function_source("_single_tap")
        self.assertIn("_tap_open_extras", tap)
        extras = self.function_source("_tap_open_extras")
        self.assertIn("_load_bubble_context", extras)
        self.assertIn("_load_bubble_thread", extras)
        load = self.function_source("_load_bubble_context")
        self.assertIn("/manager/thejawn/context", load)
        self.assertIn("context_payload(", load)
        self.assertIn("self.front_app", load)
        act = self.function_source("_context_action")
        self.assertIn("/manager/thejawn/context/act", act)
        self.assertIn('"web_measure"', act)
        self.assertIn('"web_save"', act)

    def test_bubble_conversation_is_shared_and_loads_the_thread(self):
        self.assertNotIn("thejawn_desktop", self.source)
        self.assertIn('"conversation": "thejawn_bubble"',
                      self.function_source("_guide_followup"))
        self.assertIn('"conversation": "thejawn_bubble"',
                      self.function_source("_ask_guide"))
        self.assertIn('"character": character',
                      self.function_source("_ask_guide"))
        self.assertIn('"character": character',
                      self.function_source("_guide_followup"))
        load = self.function_source("_load_bubble_thread")
        self.assertIn("/manager/thejawn/thread?limit=6", load)
        apply = self.function_source("_apply_bubble_thread")
        self.assertIn("thread_exchanges(turns, limit=2)", apply)

    def test_native_panel_toggles_on_the_shared_thread(self):
        open_chat = self.function_source("_open_chat")
        self.assertIn("_show_panel()", open_chat)
        self.assertIn("_hide_panel()", open_chat)
        self.assertNotIn("/manager/sound/wake/chat", open_chat)
        load = self.function_source("_load_panel_thread")
        self.assertIn("/manager/thejawn/thread?limit=20", load)
        send = self.function_source("_panel_send")
        self.assertIn("/manager/help/act", send)
        self.assertIn('"conversation": "thejawn_bubble"', send)
        self.assertIn("for step in range(6)", send)
        self.assertIn("panel_action_sig(action)", send)
        self.assertIn("_panel_run_action(action", send)
        run = self.function_source("_panel_run_action")
        self.assertIn("_panel_page_action(action)", run)
        self.assertIn("_panel_verb_action(action, turn)", run)
        page = self.function_source("_panel_page_action")
        self.assertIn("/manager/help/page_action", page)
        self.assertIn("/manager/help/page_result?id=", page)
        verb = self.function_source("_panel_verb_action")
        self.assertIn("/manager/help/verb", verb)
        self.assertIn('"staged"', verb)

    def test_panel_action_signature_ignores_advice_and_key_order(self):
        sig = self.ns["panel_action_sig"]
        a = {"action": "app", "app": "budget", "do": "pay", "expect": {"x": 1}}
        b = {"do": "pay", "app": "budget", "action": "app", "expect": {"x": 2}}
        self.assertEqual(sig(a), sig(b))
        self.assertNotEqual(sig(a), sig({"action": "app", "app": "budget", "do": "stop"}))

    def test_panel_turns_clean_json_answers_and_bound_history(self):
        turns = self.ns["panel_turns"]
        self.assertEqual(
            turns([
                {"role": "user", "content": " one "},
                {"role": "assistant", "content": "{\"action\":\"say\"}"},
                {"role": "assistant", "content": " two "},
                {"role": "tool", "content": "ignored"},
            ]),
            [{"role": "user", "content": "one"},
             {"role": "assistant", "content": "two"}])
        many = [{"role": "user", "content": str(i)} for i in range(30)]
        self.assertEqual(len(turns(many, limit=4)), 4)
        self.assertEqual(turns(many, limit=4)[-1]["content"], "29")

    def test_capture_form_picks_text_or_image_and_shape(self):
        capture_form = self.ns["capture_form"]
        self.assertEqual(
            capture_form({"kind": "text", "text": " hi ",
                          "image": "ignored", "shape": "circle"}, "read"),
            {"op": "read", "text": "hi"})
        self.assertEqual(
            capture_form({"kind": "image", "image": "QUJD",
                          "shape": "ellipse"}, "detect"),
            {"op": "detect", "image": "QUJD", "shape": "ellipse"})

    def test_image_bytes_strips_data_uri(self):
        image_bytes = self.ns["image_bytes"]
        self.assertEqual(image_bytes("data:image/png;base64,QUJD"), b"ABC")
        self.assertEqual(image_bytes("QUJD"), b"ABC")
        self.assertEqual(image_bytes("not base64!"), b"")

    def test_listening_pulse_is_calm_and_skips_a_hidden_window(self):
        pulse = self.function_source("_pulse")
        self.assertIn("_pulse_visible", pulse)
        self.assertNotIn("timeout_add(33", pulse)
        self.assertIn("self.capturing or self.speaking",
                      self.function_source("_pulse_interval_ms"))
        visible = self.function_source("_pulse_visible")
        for guard in ("adaptive_hidden", "fullscreen_hidden", "get_visible"):
            self.assertIn(guard, visible)
        self.assertGreaterEqual(self.ns["PULSE_IDLE_MS"], 100,
                                "the calm listening ring is at most 10 fps")
        self.assertGreaterEqual(self.ns["PULSE_ACTIVE_MS"], 66,
                                "hearing is at most 15 fps")
        self.assertIn("_cancel_pulse", self.function_source("_hide_window"))
        self.assertIn("_start_pulse", self.function_source("_show_window"))

    def test_show_takes_his_spot_before_the_window_maps(self):
        # Adaptive alt-tab hands the glass back to the native widget. A
        # re-mapped notification window is placed by the WM at its own default
        # (often the screen centre); asking for the saved/adopted spot only
        # after show() let that wrong position paint, and an enabled
        # relocate/glide transition then animated from it. The pre-map move
        # must happen before window.show(), with the idle/late restores kept.
        show = self.function_source("_show_window")
        pre_call = show.find("_preposition_before_map()")
        mapped = show.find("self.window.show()")
        self.assertGreater(pre_call, -1, "_show_window pre-positions before map")
        self.assertGreater(mapped, -1, "_show_window still maps the window")
        self.assertLess(pre_call, mapped,
                        "his spot is requested before window.show(), not after")
        self.assertIn("_restore_window_pos", show)
        self.assertIn("idle_add(self._restore_window_pos)", show)
        self.assertIn("timeout_add(150, self._restore_window_pos)", show)

        pre = self.function_source("_preposition_before_map")
        self.assertIn("_move_window", pre)
        # Pre-map placement runs while withdrawn: the visible guard belongs to
        # the post-map restore, not to the move before display.
        self.assertNotIn("get_visible", pre)

        origin = self.function_source("_face_window_origin")
        self.assertIn("origin_for_spot", origin)
        self.assertIn("self.face_pos", origin)

        restore = self.function_source("_restore_window_pos")
        self.assertIn("get_visible", restore)
        self.assertIn("_face_window_origin()", restore)

    def test_keep_above_restacks_in_process_without_xdotool(self):
        raise_above = self.function_source("_raise_above")
        self.assertIn("set_keep_above(True)", raise_above)
        self.assertIn(".raise_()", raise_above)
        self.assertNotIn("xdotool", raise_above)
        self.assertNotIn("subprocess", raise_above)
        keep = self.function_source("_keep_above")
        self.assertIn("_raise_above()", keep)
        self.assertIn("adaptive_hidden", keep)
        self.assertIn("fullscreen_hidden", keep)
        self.assertIn("timeout_add", self.function_source("_raise_above_soon"))
        self.assertIn("xdotool", self.function_source("_desktop_windows"))
        self.assertIn("_raise_above_soon()", self.function_source("_open_desktop"))

    def test_poll_loop_is_slower_and_skips_unchanged_layout(self):
        poll = self.function_source("_poll_loop")
        self.assertIn("every, pause = 3, 2.0", poll)
        self.assertIn("every, pause = 6, 3.0", poll)
        self.assertIn("every, pause = 10, 5.0", poll)
        self.assertIn("layout_content(self.layout)", poll)
        self.assertIn("if changed:", poll)
        self.assertIn("layout_every = min(every, 6)", poll)
        self.assertIn("ticks % layout_every == 0", poll)
        self.assertIn('layout.pop("_beat_at", 0)', poll)
        self.assertIn('name == "voice-widget-layout.beat"',
                      self.function_source("_on_layout_file_changed"))
        self.assertIn("ticks % (every * 2) == 0", poll)
        self.assertIn("_watch_layout_file()", self.source)

    def test_context_payload_uses_front_app_and_layout_details(self):
        payload = self.ns["context_payload"]
        self.assertEqual(
            payload("web", {"title": "Bank", "url": "https://bank.test",
                            "windows": []}, "jawn", "dev1"),
            {"app": "web", "title": "Bank",
             "url": "https://bank.test", "character": "jawn",
             "device_uuid": "dev1"})
        self.assertEqual(
            payload("libro", {"windows": [
                {"app": "libro", "title": "Libro",
                 "url": "https://libro.test"}]}),
            {"app": "libro", "title": "Libro",
             "url": "https://libro.test"})

    def test_thread_exchanges_pairs_last_two_and_drops_blank(self):
        exchanges = self.ns["thread_exchanges"]
        turns = [
            {"role": "user", "content": "one"},
            {"role": "assistant", "content": "first"},
            {"role": "user", "content": "two"},
            {"role": "assistant", "content": "second"},
            {"role": "user", "content": "three"},
            {"role": "assistant", "content": "third"},
        ]
        self.assertEqual(exchanges(turns), [("two", "second"),
                                            ("three", "third")])
        self.assertEqual(exchanges([]), [])
        self.assertEqual(
            exchanges([{"role": "user", "content": "lonely"}]),
            [("lonely", "")])


if __name__ == "__main__":
    unittest.main()
