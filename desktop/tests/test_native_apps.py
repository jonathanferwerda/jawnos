"""Native XDG desktop apps for the Sway start menu (native_apps).

These cover the pure catalogue and launch planning with temporary desktop
files and a fake runner (no display, no icon theme, no process):

    python3 -m unittest discover -s desktop/tests -p 'test_native_apps.py'
"""

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import native_apps  # noqa: E402


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    return path


class FixtureCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.apps_dir = os.path.join(self.tmp.name, "applications")
        write(os.path.join(self.apps_dir, "zed.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Zed\nExec=/usr/bin/zed %F\nIcon=zed\n"
              "Categories=Development;TextEditor;\nComment=Code editor\n")
        write(os.path.join(self.apps_dir, "files.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Files\nExec=nautilus %U\n"
              "Categories=Utility;FileManager;\n")
        write(os.path.join(self.apps_dir, "game.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Chess\nExec=chess %f\nCategories=Game;\n")
        write(os.path.join(self.apps_dir, "writer.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Writer\nExec=writer %c\nCategories=Office;\n")
        write(os.path.join(self.apps_dir, "hidden.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Hidden\nExec=hidden\nNoDisplay=true\n")
        write(os.path.join(self.apps_dir, "xfce.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=XFCE thing\nExec=xfce\nOnlyShowIn=XFCE;\n")
        write(os.path.join(self.apps_dir, "sway.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Sway tool\nExec=swaytool\nOnlyShowIn=sway;\n")
        write(os.path.join(self.apps_dir, "noexec.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=No exec\n")
        write(os.path.join(self.apps_dir, "term.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Top\nExec=htop\nTerminal=true\n"
              "Categories=System;\n")
        write(os.path.join(self.apps_dir, "jawnos.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=JawnOS\nExec=jawnos-desktop\n")
        write(os.path.join(self.apps_dir, "sub", "nested.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Nested\nExec=nested %k\n"
              "Categories=Network;\n")
        # A higher-precedence override hides the lower one.
        self.override = os.path.join(self.tmp.name, "override")
        write(os.path.join(self.override, "files.desktop"), "[Desktop Entry]\n"
              "Type=Application\nName=Files\nExec=nautilus\nHidden=true\n")

    def scan(self):
        return native_apps.scan([self.override, self.apps_dir])

    def test_default_directories_use_applications_dirs(self):
        original = native_apps.applications_dirs
        native_apps.applications_dirs = lambda: [self.apps_dir]
        try:
            rows = native_apps.scan()
        finally:
            native_apps.applications_dirs = original
        self.assertTrue(rows)
        self.assertIn("zed", {a["id"] for a in rows})


class ScanTests(FixtureCase):
    def test_filters_and_order(self):
        rows = self.scan()
        names = [a["name"] for a in rows]
        self.assertEqual(names, ["Chess", "Nested", "Sway tool", "Top", "Writer", "Zed"])
        ids = {a["id"] for a in rows}
        self.assertNotIn("hidden", ids)
        self.assertNotIn("xfce", ids)
        self.assertNotIn("noexec", ids)
        self.assertNotIn("files", ids)   # hidden by the higher-precedence override
        self.assertNotIn("jawnos", ids)   # the desktop's own launcher entry
        self.assertIn("sub-nested", ids)

    def test_shelf_categories(self):
        rows = {a["name"]: a for a in self.scan()}
        self.assertEqual(rows["Chess"]["category"], "games")
        self.assertEqual(rows["Zed"]["category"], "system")
        self.assertEqual(rows["Writer"]["category"], "business")
        self.assertEqual(rows["Top"]["category"], "system")
        self.assertEqual(rows["Nested"]["category"], "system")

    def test_catalog_public_fields_and_icon_loader(self):
        calls = []

        def loader(name):
            calls.append(name)
            return "data:image/png;base64,AA==" if name == "zed" else ""

        original = native_apps.scan

        def scan(_dirs=None, sessions=None):
            return original([self.override, self.apps_dir])

        native_apps.scan = scan
        try:
            rows = native_apps.catalog(loader)
        finally:
            native_apps.scan = original
        by_name = {r["name"]: r for r in rows}
        self.assertEqual(by_name["Zed"]["icon"], "data:image/png;base64,AA==")
        self.assertEqual(by_name["Files"]["icon"] if "Files" in by_name else "", "")
        self.assertEqual(by_name["Zed"]["category"], "system")
        self.assertEqual(by_name["Zed"]["comment"], "Code editor")
        self.assertNotIn("exec", by_name["Zed"])
        self.assertNotIn("path", by_name["Zed"])
        self.assertIn("zed", calls)


class ExecTests(unittest.TestCase):
    def test_field_codes(self):
        self.assertEqual(
            native_apps.expand_exec('/usr/bin/zed %F --name %c %k %%',
                                    "Zed", "zed", "/usr/share/applications/zed.desktop"),
            ["/usr/bin/zed", "--name", "Zed",
             "/usr/share/applications/zed.desktop", "%"])

    def test_drops_url_file_codes(self):
        self.assertEqual(native_apps.expand_exec("app %U %u %f %F"), ["app"])
        self.assertEqual(native_apps.expand_exec("app --file=%f"), ["app", "--file="])
        self.assertEqual(native_apps.expand_exec('app "%c"', name="A B"), ["app", "A B"])

    def test_bad_quoting(self):
        self.assertEqual(native_apps.expand_exec('app "unterminated'), [])

    def test_terminal_prefix(self):
        app = {"exec": "htop", "name": "Top", "icon": "", "path": "/x",
               "terminal": True}
        self.assertEqual(native_apps.build_argv(app, foot="/usr/bin/foot"),
                         ["/usr/bin/foot", "-e", "htop"])
        self.assertIsNone(native_apps.build_argv(app, foot=""))
        plain = {"exec": "zed %F", "name": "Zed", "icon": "", "path": "/x",
                 "terminal": False}
        self.assertEqual(native_apps.build_argv(plain), ["zed"])


class LaunchTests(FixtureCase):
    def test_launch_known_id_uses_runner(self):
        apps = self.scan()
        seen = []
        answer = native_apps.launch("zed", runner=lambda argv: seen.append(argv),
                                    apps=apps)
        self.assertEqual(answer, {"ok": True})
        self.assertEqual(seen, [["/usr/bin/zed"]])

    def test_launch_unknown_id_never_runs(self):
        seen = []
        answer = native_apps.launch("/bin/sh -c evil", runner=seen.append,
                                    apps=self.scan())
        self.assertFalse(answer["ok"])
        self.assertEqual(answer["error"], "unknown app")
        self.assertEqual(seen, [])

    def test_launch_terminal_uses_foot(self):
        seen = []
        answer = native_apps.launch("term", runner=seen.append,
                                    foot="/usr/bin/foot", apps=self.scan())
        self.assertEqual(answer, {"ok": True})
        self.assertEqual(seen, [["/usr/bin/foot", "-e", "htop"]])


class IconLookupTests(unittest.TestCase):
    def test_lookup_order_prefers_existing_absolute_path(self):
        self.assertEqual(
            native_apps.icon_lookup_kind("/usr/share/icons/x.png",
                                         exists=lambda _p: True),
            ("file", "/usr/share/icons/x.png"))

    def test_lookup_falls_back_to_theme_name(self):
        self.assertEqual(
            native_apps.icon_lookup_kind("zed", exists=lambda _p: False),
            ("theme", "zed"))

    def test_lookup_rejects_empty(self):
        self.assertEqual(native_apps.icon_lookup_kind(""), ("", ""))


class BundledOverrideTests(unittest.TestCase):
    def test_bundled_fuzzel_override_is_listed(self):
        bundled = native_apps.bundled_overrides_dir()
        self.assertTrue(os.path.isfile(os.path.join(bundled, "fuzzel.desktop")))
        rows = native_apps.scan([bundled])
        fuzzel = next((a for a in rows if a["id"] == "fuzzel"), None)
        self.assertIsNotNone(fuzzel)
        self.assertEqual(fuzzel["name"], "Fuzzel")
        self.assertEqual(fuzzel["exec"], "fuzzel")
        self.assertTrue(fuzzel["icon"])

    def test_bundled_override_wins_over_system_entry(self):
        with tempfile.TemporaryDirectory() as tmp:
            system = os.path.join(tmp, "applications")
            write(os.path.join(system, "fuzzel.desktop"),
                  "[Desktop Entry]\nType=Application\n"
                  "Name=Generic Launcher\nExec=something %U\n")
            rows = native_apps.scan([native_apps.bundled_overrides_dir(), system])
            fuzzel = next(a for a in rows if a["id"] == "fuzzel")
            self.assertEqual(fuzzel["name"], "Fuzzel")
            self.assertEqual(fuzzel["exec"], "fuzzel")

    def test_default_dirs_place_bundled_before_system(self):
        original = os.environ.get("XDG_DATA_HOME")
        os.environ["XDG_DATA_HOME"] = "/tmp/jw-home"
        try:
            dirs = native_apps.applications_dirs()
        finally:
            if original is None:
                os.environ.pop("XDG_DATA_HOME", None)
            else:
                os.environ["XDG_DATA_HOME"] = original
        self.assertEqual(dirs[0], "/tmp/jw-home/applications")
        self.assertEqual(dirs[1], native_apps.bundled_overrides_dir())


if __name__ == "__main__":
    unittest.main()
