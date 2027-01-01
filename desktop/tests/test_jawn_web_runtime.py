#!/usr/bin/env python3
"""Pure degradation/capability tests for the jawn-web JS runtime seam (A4.7).

Covers desktop/jawnos_desktop/engine.py: JS backend name normalization, the
webengine-interface.md §4 auto/explicit/v8/none degradation rule, and parsing
the staged `jawn-web --capabilities-json` host record. No display or Qt needed.
"""

import json
import os
import runpy
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from jawnos_desktop import engine  # noqa: E402


class JawnWebRuntimeSeamTests(unittest.TestCase):
    def test_normalize_aliases(self):
        self.assertEqual(engine.normalize_js_runtime("own"), "jawnjs")
        self.assertEqual(engine.normalize_js_runtime(""), "auto")
        self.assertEqual(engine.normalize_js_runtime("off"), "none")
        self.assertEqual(engine.normalize_js_runtime("v8"), "v8")

    def test_auto_selection_prefers_jawnjs_then_none(self):
        self.assertEqual(
            engine.js_runtime_status(["none", "jawnjs"], "auto")["selected"],
            "jawnjs",
        )
        fallback = engine.js_runtime_status(["none"], "auto")
        self.assertEqual(fallback["selected"], "none")
        self.assertTrue(fallback["degraded"])

    def test_explicit_jawnjs_degrades_when_not_compiled(self):
        missing = engine.js_runtime_status(["none"], "jawnjs")
        self.assertFalse(missing["available"])
        self.assertTrue(missing["degraded"])
        self.assertEqual(missing["selected"], "none")

        built = engine.js_runtime_status(["none", "jawnjs"], "jawnjs")
        self.assertTrue(built["available"])
        self.assertFalse(built["degraded"])
        self.assertEqual(built["selected"], "jawnjs")

    def test_v8_is_reserved_and_degrades_to_none(self):
        status = engine.js_runtime_status(["none"], "v8")
        self.assertTrue(status["degraded"])
        self.assertFalse(status["available"])
        self.assertEqual(status["selected"], "none")
        self.assertIn("v8", status["reason"])

    def test_none_is_always_selectable(self):
        status = engine.js_runtime_status(["none"], "none")
        self.assertTrue(status["available"])
        self.assertEqual(status["selected"], "none")

    def test_host_capability_record_parses_and_degrades(self):
        record = json.dumps({"jsBackends": ["none", "jawnjs"], "auto": "jawnjs"})
        caps = engine.jawn_web_capabilities(record)
        self.assertTrue(caps["host"])
        self.assertEqual(caps["auto"], "jawnjs")
        self.assertIn("jawnjs", caps["jsBackends"])
        self.assertIn("none", caps["jsBackends"])
        self.assertFalse(caps["console"])
        self.assertEqual(caps["capabilities"], [])

        self.assertFalse(engine.jawn_web_capabilities("")["host"])
        bad = engine.jawn_web_capabilities("not json")
        self.assertFalse(bad["host"])
        self.assertIn("none", bad["jsBackends"])

    def test_feature_report_reads_the_hosts_own_record(self):
        full = engine.jawn_web_capabilities(json.dumps({
            "jsBackends": ["none", "jawnjs"], "auto": "jawnjs",
            "capabilities": ["threads"], "console": True,
        }))
        rows = {r["feature"]: r for r in engine.jawn_web_feature_report(full)}
        self.assertTrue(rows["host"]["available"])
        self.assertTrue(rows["js_runtime"]["available"])
        self.assertEqual(rows["js_runtime"]["selected"], "jawnjs")
        self.assertTrue(rows["console"]["available"])
        self.assertTrue(rows["threads"]["available"])

        partial = engine.jawn_web_capabilities(json.dumps({
            "jsBackends": ["none"], "auto": "none"}))
        prows = {r["feature"]: r for r in engine.jawn_web_feature_report(partial)}
        self.assertFalse(prows["js_runtime"]["available"])
        self.assertIn("no JavaScript backend", prows["js_runtime"]["reason"])
        self.assertFalse(prows["console"]["available"])
        self.assertFalse(prows["threads"]["available"])
        self.assertEqual(prows["threads"]["selected"] if "selected" in prows["threads"] else "none", "none")

        missing = engine.jawn_web_feature_report({"host": False})
        mrows = {r["feature"]: r for r in missing}
        self.assertFalse(mrows["host"]["available"])
        self.assertIn("build_web.pl", mrows["host"]["reason"])

    def test_declared_capabilities_raise_from_the_host_record_only(self):
        floor = engine.declared_capabilities("jawn-web")
        self.assertFalse(floor["console"])
        self.assertFalse(floor["threads"])

        full = engine.jawn_web_capabilities(json.dumps({
            "jsBackends": ["none", "jawnjs"], "auto": "jawnjs",
            "capabilities": ["threads"], "console": True,
        }))
        full["features"] = engine.jawn_web_feature_report(full)
        raised = engine.declared_capabilities("jawn-web", full)
        self.assertTrue(raised["console"])
        self.assertTrue(raised["threads"])
        self.assertFalse(raised["rtc"])

        # A host that reports no console or threads field stays at the floor.
        partial = engine.jawn_web_capabilities(json.dumps({
            "jsBackends": ["none"], "auto": "none"}))
        partial["features"] = engine.jawn_web_feature_report(partial)
        stays = engine.declared_capabilities("jawn-web", partial)
        self.assertFalse(stays["console"])
        self.assertFalse(stays["threads"])


class JawnWebDesktopEngineEntryTests(unittest.TestCase):
    """Job 00000246: jawn-web is a selectable desktop engine, off by default."""

    def test_engine_is_registered_and_normalized(self):
        self.assertIn("jawn-web", engine.ENGINES)
        self.assertEqual(engine.normalize("jawn-web"), "jawn-web")
        self.assertEqual(engine.normalize("jawnweb"), "jawn-web")
        self.assertEqual(engine.normalize("jawn_web"), "jawn-web")
        self.assertEqual(engine.normalize("auto"), "auto")

    def test_declared_capabilities_are_an_honest_floor(self):
        caps = engine.declared_capabilities("jawn-web")
        self.assertEqual(caps["kind"], "jawn-web")
        self.assertFalse(caps["rtc"])
        self.assertFalse(caps["getUserMedia"])
        self.assertFalse(caps["displayCapture"])
        self.assertTrue(caps["bridge"])
        self.assertTrue(caps["profiles"])
        self.assertTrue(caps["downloads"])
        self.assertFalse(caps["serviceWorkers"])
        self.assertTrue(caps["webauthn"])
        self.assertFalse(caps["virtualScreen"])
        self.assertEqual(caps["sendVideoCodecs"], [])
        self.assertEqual(caps["recvVideoCodecs"], [])
        js = engine.caps_js("jawn-web")
        self.assertIn('"name": "jawn-web"', js)
        self.assertIn("window.JawnDesktop.engine", js)

    def test_probe_runs_the_staged_host_and_degrades_without_one(self):
        tmp = tempfile.mkdtemp()
        try:
            host = os.path.join(tmp, "jawn-web")
            with open(host, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\nprintf '%s\\n' "
                         "'{\"jsBackends\":[\"none\",\"jawnjs\"],"
                         "\"auto\":\"jawnjs\"}'\n")
            os.chmod(host, 0o755)
            record = engine.probe_jawn_web(host=host)
            self.assertTrue(record["available"])
            self.assertTrue(record["host"])
            self.assertEqual(record["path"], host)
            self.assertIn("jawnjs", record["jsBackends"])
            self.assertEqual(record["auto"], "jawnjs")

            missing = engine.probe_jawn_web(host=os.path.join(tmp, "absent"))
            self.assertFalse(missing["available"])
            self.assertFalse(missing["host"])
            self.assertEqual(missing["path"], "")

            bad = os.path.join(tmp, "bad")
            with open(bad, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\necho not-json\nexit 0\n")
            os.chmod(bad, 0o755)
            self.assertFalse(engine.probe_jawn_web(host=bad)["available"])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_available_uses_the_staged_host_override(self):
        old = os.environ.get("JAWNOS_JAWN_WEB")
        tmp = tempfile.mkdtemp()
        try:
            host = os.path.join(tmp, "jawn-web")
            with open(host, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\necho '{\"jsBackends\":[\"none\"],"
                         "\"auto\":\"none\"}'\n")
            os.chmod(host, 0o755)
            os.environ["JAWNOS_JAWN_WEB"] = host
            ok, reason = engine.available("jawn-web")
            self.assertTrue(ok, reason)
            os.environ["JAWNOS_JAWN_WEB"] = os.path.join(tmp, "absent")
            ok, reason = engine.available("jawn-web")
            self.assertFalse(ok)
            self.assertIn("jawn-web", reason)
        finally:
            if old is None:
                os.environ.pop("JAWNOS_JAWN_WEB", None)
            else:
                os.environ["JAWNOS_JAWN_WEB"] = old
            shutil.rmtree(tmp, ignore_errors=True)

    def test_not_ready_engine_reverts_to_previous(self):
        self.assertFalse(engine.not_ready("jawn-web"))
        self.assertFalse(engine.not_ready("qt"))
        self.assertFalse(engine.not_ready("webkit"))
        self.assertEqual(engine.NOT_READY_MESSAGE, "not ready yet")
        self.assertEqual(engine.revert_engine("qt", "qt"), "qt")
        self.assertEqual(engine.revert_engine("webkit", "qt"), "webkit")
        self.assertEqual(engine.revert_engine("jawn-web", "qt"), "jawn-web")
        self.assertEqual(engine.revert_engine("", "webkit"), "webkit")

    def test_default_flip_to_jawn_web_and_rollback(self):
        flipped = engine.flip_default({})
        self.assertEqual(flipped["engine"], "jawn-web")
        host_ready = engine.available("jawn-web")[0]
        expected = "jawn-web" if host_ready else engine.default_engine()
        self.assertEqual(engine.engine_for_launch(flipped), expected)
        rolled = engine.rollback_default(flipped)
        self.assertEqual(rolled["engine"], "qt")
        self.assertEqual(engine.rollback_default(flipped, "webkit")["engine"], "webkit")
        self.assertEqual(engine.legacy_fallback_order(), ["qt", "webkit"])
        # A11.3: the auto default is jawn-web when its staged host answers
        # here, otherwise the legacy chain Qt then WebKitGTK.
        if host_ready:
            self.assertEqual(engine.default_engine(), "jawn-web")
            self.assertEqual(engine.engine_for_launch({}), "jawn-web")
        else:
            self.assertIn(engine.default_engine(), ("qt", "webkit"))
        self.assertIn(engine.legacy_default_engine(), ("qt", "webkit"))
        # A saved legacy engine (the rollback) beats the flipped default.
        if engine.available("qt")[0]:
            self.assertEqual(engine.engine_for_launch(rolled), "qt")
        # An explicit request still wins over the saved flip.
        self.assertEqual(engine.engine_for_launch(flipped, "qt"), "qt")
        with self.assertRaises(ValueError):
            engine.flip_default({}, "nonsense")
        with self.assertRaises(ValueError):
            engine.rollback_default({}, "jawn-web")

    def test_degradation_report_follows_section4_rules(self):
        full = {
            "rtc": True, "getUserMedia": True, "displayCapture": True,
            "bridge": True, "serviceWorkers": True, "downloads": True,
            "webauthn": True, "profiles": True,
        }
        rows = {row["feature"]: row for row in engine.degradation_report(full)}
        for feature in ("display_capture", "bridge", "rtc",
                        "service_workers", "downloads", "webauthn",
                        "profiles"):
            self.assertFalse(rows[feature]["degraded"], feature)
            self.assertEqual(rows[feature]["action"], "none", feature)

        floor = engine.declared_capabilities("jawn-web")
        rows = {row["feature"]: row for row in engine.degradation_report(floor)}
        self.assertEqual(rows["display_capture"]["action"],
                         "hide_screen_source")
        self.assertEqual(rows["rtc"]["action"],
                         "refuse_calls_and_screening")
        self.assertFalse(rows["bridge"]["degraded"])
        self.assertFalse(rows["service_workers"]["degraded"])
        self.assertFalse(rows["service_workers"]["available"])
        self.assertEqual(rows["downloads"]["action"], "none")
        self.assertFalse(rows["webauthn"]["degraded"])
        self.assertFalse(rows["profiles"]["degraded"])

        degraded = engine.degradation_report({
            "rtc": True, "displayCapture": True, "bridge": False,
            "serviceWorkers": False, "downloads": False,
            "webauthn": False, "profiles": False,
        })
        rows = {row["feature"]: row for row in degraded}
        self.assertEqual(rows["bridge"]["action"], "browser_mode")
        self.assertTrue(rows["downloads"]["degraded"])
        self.assertEqual(rows["webauthn"]["action"],
                         "hide_webauthn_affordance")
        self.assertEqual(rows["profiles"]["action"],
                         "hide_profiles_affordance")

    def test_probe_facts_reports_capabilities_and_degradation_from_the_host(self):
        from jawnos_desktop import jawn_web_shell
        tmp = tempfile.mkdtemp()
        try:
            host = os.path.join(tmp, "jawn-web")
            with open(host, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\nprintf '%s\\n' "
                         "'{\"jsBackends\":[\"none\",\"jawnjs\"],"
                         "\"auto\":\"jawnjs\",\"console\":true,"
                         "\"capabilities\":[\"threads\"]}'\n")
            os.chmod(host, 0o755)
            facts = jawn_web_shell.probe_facts(host, "auto")
            self.assertTrue(facts["available"])
            self.assertEqual(facts["runtime"]["selected"], "jawnjs")
            self.assertTrue(facts["capabilities"]["console"])
            self.assertTrue(facts["capabilities"]["threads"])
            features = {row["feature"]: row for row in facts["features"]}
            self.assertTrue(features["threads"]["available"])
            rows = {row["feature"]: row for row in facts["degradation"]}
            self.assertEqual(rows["display_capture"]["action"],
                             "hide_screen_source")
            self.assertEqual(rows["rtc"]["action"],
                             "refuse_calls_and_screening")
            self.assertFalse(rows["bridge"]["degraded"])

            missing = jawn_web_shell.probe_facts(
                os.path.join(tmp, "absent"), "auto")
            self.assertFalse(missing["available"])
            mrows = {row["feature"]: row for row in missing["degradation"]}
            self.assertTrue(mrows["bridge"]["degraded"])
            self.assertEqual(mrows["bridge"]["action"], "browser_mode")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_rollback_path_not_ready_gate_and_legacy_fallback(self):
        flipped = engine.flip_default({})
        self.assertEqual(flipped["engine"], "jawn-web")
        self.assertIn(engine.rollback_default(flipped, "auto")["engine"],
                      engine.LEGACY_DEFAULT_CHAIN)
        self.assertEqual(engine.rollback_default(flipped, "webkit")["engine"],
                         "webkit")
        with mock.patch.object(engine, "NOT_READY", ("jawn-web",)):
            self.assertTrue(engine.not_ready("jawn-web"))
            self.assertEqual(engine.revert_engine("jawn-web", "qt"), "qt")
            self.assertEqual(engine.revert_engine("jawn-web", "webkit"),
                             "webkit")
            with self.assertRaises(ValueError):
                engine.flip_default({}, "jawn-web")
            with self.assertRaises(ValueError):
                engine.flip_default({}, "jawn-web", available_only=True)
            self.assertEqual(engine.engine_for_launch(flipped),
                             engine.legacy_default_engine())
            self.assertEqual(engine.engine_for_launch({}, "jawn-web"),
                             engine.legacy_default_engine())
        old = os.environ.get("JAWNOS_JAWN_WEB")
        try:
            os.environ["JAWNOS_JAWN_WEB"] = os.path.join(
                tempfile.gettempdir(), "absent-jawn-web-host")
            self.assertEqual(engine.engine_for_launch(flipped),
                             engine.legacy_default_engine())
        finally:
            if old is None:
                os.environ.pop("JAWNOS_JAWN_WEB", None)
            else:
                os.environ["JAWNOS_JAWN_WEB"] = old

    def test_launcher_accepts_jawn_web_and_auto_stays_qt_or_webkit(self):
        launcher = os.path.join(
            os.path.dirname(__file__), "..", "jawnos-desktop")
        module = runpy.run_path(os.path.abspath(launcher))
        self.assertIn("jawn-web", module["ENGINES"])
        self.assertEqual(module["choose_engine"]("jawn-web"), "jawn-web")
        self.assertEqual(module["choose_engine"]("jawnweb"), "jawn-web")
        auto = module["choose_engine"]("auto")
        if engine.available("jawn-web")[0]:
            self.assertEqual(auto, "jawn-web")
        else:
            self.assertIn(auto, ("qt", "webkit"))
        self.assertEqual(module["choose_engine"]("qt"), "qt")
        # A saved jawn-web flip without a staged host rolls back to legacy.
        saved = module["choose_engine"](None, "jawn-web")
        if engine.available("jawn-web")[0]:
            self.assertEqual(saved, "jawn-web")
        else:
            self.assertIn(saved, ("qt", "webkit"))
        with self.assertRaises(ValueError):
            module["choose_engine"]("nonsense")

    def test_launcher_unblocks_termination_signals_for_its_children(self):
        import signal
        launcher = os.path.join(
            os.path.dirname(__file__), "..", "jawnos-desktop")
        module = runpy.run_path(os.path.abspath(launcher))
        calls = []
        with mock.patch.object(
                signal, "pthread_sigmask",
                side_effect=lambda how, sigs: calls.append((how, set(sigs)))):
            module["unblock_termination_signals"]()
        self.assertEqual(
            calls, [(signal.SIG_UNBLOCK, {signal.SIGTERM, signal.SIGINT})])


if __name__ == "__main__":
    unittest.main()
