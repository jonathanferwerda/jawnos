"""Pure degradation/capability tests for the jawn-web JS runtime seam (A4.7).

Covers desktop/jawnos_desktop/engine.py: JS backend name normalization, the
webengine-interface.md §4 auto/explicit/v8/none degradation rule, and parsing
the staged `jawn-web --capabilities-json` host record. No display or Qt needed.
"""

import json
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from jawnos_desktop import engine  # noqa: E402


class JawnWebRuntimeSeamTests(unittest.TestCase):
    def test_normalize_aliases(self):
        self.assertEqual(engine.normalize_js_runtime("SM"), "spidermonkey")
        self.assertEqual(engine.normalize_js_runtime(" own "), "jawnjs")
        self.assertEqual(engine.normalize_js_runtime(""), "auto")
        self.assertEqual(engine.normalize_js_runtime("off"), "none")
        self.assertEqual(engine.normalize_js_runtime("v8"), "v8")

    def test_auto_selection_prefers_embedded_then_jawnjs_then_none(self):
        self.assertEqual(
            engine.js_runtime_status(["none", "spidermonkey"], "auto")["selected"],
            "spidermonkey",
        )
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

        self.assertFalse(engine.jawn_web_capabilities("")["host"])
        bad = engine.jawn_web_capabilities("not json")
        self.assertFalse(bad["host"])
        self.assertIn("none", bad["jsBackends"])


if __name__ == "__main__":
    unittest.main()
