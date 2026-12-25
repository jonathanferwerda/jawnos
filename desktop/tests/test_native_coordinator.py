# tests-for: desktop/jawnos_desktop/native_coordinator.py
"""Native coordinator launch gate/argv: pure, no compositor, Qt or display.

    python3 -m unittest discover -s desktop/tests -p 'test_native_coordinator.py'
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import native_coordinator as nc  # noqa: E402


def base_env(**over):
    env = {
        "JAWNOS_NATIVE_COORDINATOR": "1",
        "JAWNOS_COMPOSITOR_SOCKET": "/run/user/1000/jawnos-compositor.sock",
        "WAYLAND_DISPLAY": "wayland-0",
        "XDG_SESSION_TYPE": "wayland",
        "XDG_CURRENT_DESKTOP": "jawnos",
    }
    env.update(over)
    return env


def base_kwargs(**over):
    kw = dict(
        compositor_available=True,
        page_surfaces=True,
        exists=lambda p: True,
        executable=lambda p, mode: True,
    )
    kw.update(over)
    return kw


class FlagTests(unittest.TestCase):
    def test_default_off_without_flag(self):
        plan = nc.evaluate({}, **base_kwargs())
        self.assertFalse(plan["enabled"])
        self.assertEqual(plan["reason"], "flag-off")
        self.assertEqual(plan["argv"], [])

    def test_flag_truth_values_enable(self):
        for value in ("1", "true", "yes", "on", "ON", "True"):
            plan = nc.evaluate(base_env(JAWNOS_NATIVE_COORDINATOR=value),
                               **base_kwargs())
            self.assertTrue(plan["enabled"], value)
            self.assertEqual(plan["reason"], "ok", value)

    def test_false_and_unknown_values_stay_off(self):
        for value in ("0", "false", "no", "off", "", "maybe"):
            env = base_env(JAWNOS_NATIVE_COORDINATOR=value) if value else \
                {k: v for k, v in base_env().items() if k != "JAWNOS_NATIVE_COORDINATOR"}
            plan = nc.evaluate(env, **base_kwargs())
            self.assertFalse(plan["enabled"], repr(value))
            self.assertEqual(plan["reason"], "flag-off", repr(value))


class SessionGateTests(unittest.TestCase):
    def test_flag_without_compositor_socket_is_not_a_session(self):
        env = base_env()
        del env["JAWNOS_COMPOSITOR_SOCKET"]
        plan = nc.evaluate(env, **base_kwargs())
        self.assertFalse(plan["enabled"])
        self.assertEqual(plan["reason"], "not-compositor-session")

    def test_x11_session_never_launches(self):
        # XFCE/X11 exports no jawnos compositor socket even with the flag on.
        env = base_env(XDG_SESSION_TYPE="x11", XDG_CURRENT_DESKTOP="XFCE")
        del env["JAWNOS_COMPOSITOR_SOCKET"]
        env.pop("WAYLAND_DISPLAY", None)
        plan = nc.evaluate(env, **base_kwargs())
        self.assertFalse(plan["enabled"])
        self.assertEqual(plan["reason"], "not-compositor-session")

    def test_plain_sway_wayland_is_not_the_jawnos_compositor(self):
        # Sway is Wayland and sets WAYLAND_DISPLAY, but not the jawnos socket
        # marker, so the native bar must not start under the Sway fallback.
        env = base_env(XDG_CURRENT_DESKTOP="sway")
        del env["JAWNOS_COMPOSITOR_SOCKET"]
        plan = nc.evaluate(env, **base_kwargs())
        self.assertFalse(plan["enabled"])
        self.assertEqual(plan["reason"], "not-compositor-session")

    def test_compositor_ipc_down(self):
        plan = nc.evaluate(base_env(), **base_kwargs(compositor_available=False))
        self.assertFalse(plan["enabled"])
        self.assertEqual(plan["reason"], "compositor-unavailable")

    def test_page_surfaces_unsupported(self):
        plan = nc.evaluate(base_env(), **base_kwargs(page_surfaces=False))
        self.assertFalse(plan["enabled"])
        self.assertEqual(plan["reason"], "page-surfaces-unsupported")


class HostBridgeTests(unittest.TestCase):
    def test_missing_bridge(self):
        plan = nc.evaluate(base_env(), **base_kwargs(exists=lambda p: False))
        self.assertFalse(plan["enabled"])
        self.assertEqual(plan["reason"], "bridge-missing")

    def test_host_not_executable(self):
        plan = nc.evaluate(base_env(), **base_kwargs(executable=lambda p, m: False))
        self.assertFalse(plan["enabled"])
        self.assertEqual(plan["reason"], "host-missing")
        self.assertEqual(plan["argv"], [])

    def test_all_present_enables_and_builds_argv(self):
        plan = nc.evaluate(base_env(), **base_kwargs())
        self.assertTrue(plan["enabled"])
        self.assertEqual(plan["reason"], "ok")
        self.assertTrue(plan["host"].endswith(os.path.join("perl", "ui", "jawn-ui-coordinator")))
        self.assertTrue(plan["bridge"].endswith(os.path.join("scripts", "engine_coordinator_bridge.pl")))
        self.assertEqual(plan["argv"], [plan["host"], "--bridge"])
        self.assertEqual(plan["socket"], "/run/user/1000/jawnos-compositor.sock")

    def test_env_host_override_wins(self):
        env = base_env(JAWNOS_COORDINATOR_HOST="/custom/jawn-ui-coordinator")
        plan = nc.evaluate(env, **base_kwargs())
        self.assertTrue(plan["enabled"])
        self.assertEqual(plan["host"], "/custom/jawn-ui-coordinator")
        self.assertEqual(plan["argv"][0], "/custom/jawn-ui-coordinator")

    def test_launch_argv_empty_without_host(self):
        self.assertEqual(nc.launch_argv(""), [])
        self.assertEqual(nc.launch_argv("/x/coord"), ["/x/coord", "--bridge"])


class PathLayoutTests(unittest.TestCase):
    def test_repo_root_resolves_to_a_checkout_with_the_bridge(self):
        root = nc.repo_root()
        bridge = nc.bridge_path(root)
        self.assertTrue(bridge.endswith(os.path.join("scripts", "engine_coordinator_bridge.pl")))
        # The bridge is tracked in every worktree; this also proves root walks
        # up from desktop/jawnos_desktop to the worktree root.
        self.assertTrue(os.path.exists(bridge), bridge)
        self.assertTrue(nc.default_host_path(root).endswith(
            os.path.join("perl", "ui", "jawn-ui-coordinator")))


class RepoRootEnvTests(unittest.TestCase):
    def test_jawnos_root_env_wins(self):
        self.assertEqual(nc.repo_root(env={"JAWNOS_ROOT": "/opt/jawn"}),
                         os.path.abspath("/opt/jawn"))
        self.assertEqual(nc.repo_root(env={"JAWNOS_ROOT": "   "}),
                         nc.repo_root(env={}))

    def test_evaluate_resolves_bridge_and_host_under_jawnos_root(self):
        plan = nc.evaluate(base_env(JAWNOS_ROOT="/opt/jawn"), **base_kwargs())
        self.assertTrue(plan["enabled"])
        root = os.path.abspath("/opt/jawn")
        self.assertTrue(plan["bridge"].startswith(root + os.sep))
        self.assertTrue(plan["host"].startswith(root + os.sep))


class HandoffMarkerTests(unittest.TestCase):
    def test_marker_sets_property_and_class(self):
        js = nc.HOST_MARKER_JS
        self.assertIn("window.JawnDesktop.hostNativeCoordinator = true;", js)
        self.assertIn("classList.add('host_native_coordinator')", js)
        self.assertIn("DOMContentLoaded", js)

    def test_handoff_js_only_when_enabled(self):
        self.assertEqual(nc.handoff_js(False), "")
        self.assertEqual(nc.handoff_js(True), nc.HOST_MARKER_JS)
        self.assertEqual(nc.handoff_js(1), nc.HOST_MARKER_JS)


class CoordinatorPageRetirementTests(unittest.TestCase):
    def test_retirable_only_when_native_bar_views_and_rows_are_covered(self):
        self.assertTrue(nc.page_retirable(
            base_env(), enabled=True, content_views_enabled=True,
            rows_covered=True))
        self.assertFalse(nc.page_retirable(
            base_env(), enabled=False, content_views_enabled=True,
            rows_covered=True))
        self.assertFalse(nc.page_retirable(
            base_env(), enabled=True, content_views_enabled=False,
            rows_covered=True))
        self.assertFalse(nc.page_retirable(
            base_env(), enabled=True, content_views_enabled=True,
            rows_covered=False))

    def test_retirable_uses_the_flag_and_session_when_enabled_is_omitted(self):
        self.assertTrue(nc.page_retirable(
            base_env(), content_views_enabled=True, rows_covered=True))
        env = base_env()
        del env["JAWNOS_COMPOSITOR_SOCKET"]
        self.assertFalse(nc.page_retirable(
            env, content_views_enabled=True, rows_covered=True))
        self.assertFalse(nc.page_retirable(
            base_env(JAWNOS_NATIVE_COORDINATOR="0"),
            content_views_enabled=True, rows_covered=True))


if __name__ == "__main__":
    unittest.main()
