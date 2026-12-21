"""Native notification selection for the Sway session bar (jawnos-shell).

These cover the pure notice-key and unseen-selection helpers without Qt, a
display or a manager:

    python3 -m unittest discover -s desktop/tests -p 'test_shell_notices.py'
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import shell  # noqa: E402


class NoticeKeyTests(unittest.TestCase):
    def test_uuid_is_the_key(self):
        self.assertEqual(shell.notice_key({"uuid": "u1", "title": "Mail"}), "u1")

    def test_fallback_uses_timestamp_app_title(self):
        self.assertEqual(
            shell.notice_key({"timestamp": "123", "app": "mail", "title": "Mail"}),
            "123|mail|Mail")

    def test_empty_and_non_dict(self):
        self.assertEqual(shell.notice_key(None), "")
        self.assertEqual(shell.notice_key("x"), "")


class UnseenTests(unittest.TestCase):
    def test_only_unseen_in_order(self):
        rows = [{"uuid": "b", "title": "B"}, {"uuid": "a", "title": "A"},
                {"uuid": "c", "title": "C"}]
        fresh = shell.unseen_notices(rows, {"a"})
        self.assertEqual([n["uuid"] for n in fresh], ["b", "c"])

    def test_seen_rows_are_skipped(self):
        rows = [{"uuid": "a"}, {"uuid": "b"}]
        self.assertEqual(shell.unseen_notices(rows, {"a", "b"}), [])

    def test_bad_shapes_are_ignored(self):
        self.assertEqual(shell.unseen_notices(None, set()), [])
        self.assertEqual(shell.unseen_notices([None, "x", {}], set()), [])


if __name__ == "__main__":
    unittest.main()
