"""Offline contract tests for the local browser snapshot diff helper."""

from __future__ import annotations

import copy
import sys
import unittest
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_browser_snapshot_diff import BrowserSnapshotDiffError, diff_browser_snapshots


def _item(
    role: str,
    text: str,
    tag: str,
    ref: str,
    **state: Any,
) -> dict[str, Any]:
    return {"role": role, "text": text, "tag": tag, "ref": ref, **state}


def _snapshot(
    items: list[dict[str, Any]] | None = None,
    *,
    browser: str = "chrome",
    tab_id: int = 17,
    url: str = "https://example.test/page",
    **overrides: Any,
) -> dict[str, Any]:
    result: dict[str, Any] = {
        "browser": browser,
        "source": f"{browser}-web-extension",
        "connected": True,
        "busy": False,
        "owner_active": False,
        "user_action_required": False,
        "tab_id": tab_id,
        "url": url,
        "title": "Synthetic page title",
        "items": list(items or []),
        "truncated": False,
        "message": "Synthetic complete snapshot.",
    }
    result.update(overrides)
    return result


class BrowserSnapshotDiffTests(unittest.TestCase):
    def test_empty_and_ref_only_changes_produce_empty_diff(self) -> None:
        empty = _snapshot()
        self.assertEqual(diff_browser_snapshots(empty, _snapshot()), {"added": [], "removed": []})

        item_before = _item("button", "Save", "button", "mc-AAAAAAAA")
        item_after = _item("button", "Save", "button", "mc-BBBBBBBB")
        self.assertEqual(
            diff_browser_snapshots(_snapshot([item_before]), _snapshot([item_after])),
            {"added": [], "removed": []},
        )

    def test_add_remove_and_changed_items_use_only_safe_fields(self) -> None:
        before = _snapshot([
            _item("button", "Old label", "button", "mc-OLDREF00", disabled=False),
            _item("textbox", "Search", "input", "mc-SEARCH00", type="text", disabled=False),
        ])
        after = _snapshot([
            _item("button", "New label", "button", "mc-NEWREF00", disabled=False),
            _item("textbox", "Search", "input", "mc-SEARCH01", type="text", disabled=False),
            _item("checkbox", "Remember", "input", "mc-CHECKBOX", type="checkbox",
                  disabled=False, checked=True),
        ])

        diff = diff_browser_snapshots(before, after)

        self.assertEqual(diff, {
            "added": [
                {"role": "button", "text": "New label", "tag": "button", "disabled": False},
                {"role": "checkbox", "text": "Remember", "tag": "input", "type": "checkbox",
                 "disabled": False, "checked": True},
            ],
            "removed": [
                {"role": "button", "text": "Old label", "tag": "button", "disabled": False},
            ],
        })
        for item in (*diff["added"], *diff["removed"]):
            self.assertNotIn("ref", item)
            self.assertTrue(set(item) <= {
                "role", "text", "tag", "type", "disabled", "checked", "file_selected",
            })

    def test_file_selected_boolean_transitions_are_safe_semantic_changes(self) -> None:
        item_before = _item(
            "button", "Upload a file", "input", "mc-FILEBEFORE", type="file", disabled=False,
            file_selected=False,
        )
        item_after = _item(
            "button", "Upload a file", "input", "mc-FILEAFTER", type="file", disabled=False,
            file_selected=True,
        )

        diff = diff_browser_snapshots(_snapshot([item_before]), _snapshot([item_after]))

        self.assertEqual(diff, {
            "added": [{
                "role": "button", "text": "Upload a file", "tag": "input", "type": "file",
                "disabled": False, "file_selected": True,
            }],
            "removed": [{
                "role": "button", "text": "Upload a file", "tag": "input", "type": "file",
                "disabled": False, "file_selected": False,
            }],
        })
        old_snapshot_item = _item("button", "Upload a file", "input", "mc-OLDCLIENT", type="file")
        self.assertEqual(
            diff_browser_snapshots(_snapshot([old_snapshot_item]), _snapshot([old_snapshot_item])),
            {"added": [], "removed": []},
        )

    def test_multiset_counts_duplicates_and_ignores_order(self) -> None:
        first = _item("button", "Duplicate", "button", "mc-DUPLICATE1", disabled=False)
        second = _item("button", "Duplicate", "button", "mc-DUPLICATE2", disabled=False)
        third = _item("button", "Duplicate", "button", "mc-DUPLICATE3", disabled=False)
        other = _item("link", "Details", "a", "mc-DETAILS00")

        duplicate_removed = diff_browser_snapshots(
            _snapshot([first, second]), _snapshot([third])
        )
        self.assertEqual(duplicate_removed, {
            "added": [],
            "removed": [{"role": "button", "text": "Duplicate", "tag": "button", "disabled": False}],
        })

        self.assertEqual(
            diff_browser_snapshots(_snapshot([first, other]), _snapshot([other, second])),
            {"added": [], "removed": []},
        )

    def test_inputs_are_not_mutated_and_page_metadata_never_escapes(self) -> None:
        ref = "mc-PRIVACYREF"
        before = _snapshot(
            [_item("status", "UNCHANGED_CONTROL_TEXT", "div", ref)],
            url="https://URL_SECRET.example/path",
            title="TITLE_SECRET",
            message="MESSAGE_SECRET",
        )
        after = _snapshot(
            [_item("status", "UNCHANGED_CONTROL_TEXT", "div", "mc-NEWPRIVACYREF")],
            url="https://URL_SECRET.example/path",
            title="OTHER_TITLE_SECRET",
            message="OTHER_MESSAGE_SECRET",
        )
        before_copy = copy.deepcopy(before)
        after_copy = copy.deepcopy(after)

        diff = diff_browser_snapshots(before, after)

        self.assertEqual(diff, {"added": [], "removed": []})
        self.assertEqual(before, before_copy)
        self.assertEqual(after, after_copy)
        output = repr(diff)
        for secret in (ref, "mc-NEWPRIVACYREF", "URL_SECRET", "TITLE_SECRET", "MESSAGE_SECRET",
                       "UNCHANGED_CONTROL_TEXT", "17", "chrome"):
            self.assertNotIn(secret, output)

    def test_identity_mismatch_is_rejected_without_echoing_identity(self) -> None:
        base = _snapshot(url="https://IDENTITY_SECRET.example/path")
        incompatible = (
            _snapshot(browser="firefox", url="https://IDENTITY_SECRET.example/path"),
            _snapshot(tab_id=18, url="https://IDENTITY_SECRET.example/path"),
            _snapshot(url="https://OTHER_IDENTITY_SECRET.example/path"),
        )
        for candidate in incompatible:
            with self.subTest(browser=candidate["browser"], tab_id=candidate["tab_id"]):
                with self.assertRaises(BrowserSnapshotDiffError) as caught:
                    diff_browser_snapshots(base, candidate)
                self.assertNotIn("IDENTITY_SECRET", str(caught.exception))

    def test_invalid_incomplete_and_unknown_snapshot_data_fails_closed(self) -> None:
        valid = _snapshot()
        invalid_cases: list[dict[str, Any]] = []
        for field, value in (
            ("connected", False),
            ("connected", 1),
            ("busy", True),
            ("busy", "false"),
            ("owner_active", True),
            ("owner_active", 0),
            ("user_action_required", True),
            ("truncated", True),
            ("truncated", 0),
            ("tab_id", True),
            ("url", None),
            ("title", 1),
            ("message", []),
            ("unexpected", "UNKNOWN_FIELD_SECRET"),
            ("content", [{"type": "paragraph", "text": "PAGE_CONTENT_SECRET"}]),
        ):
            malformed = dict(valid)
            malformed[field] = value
            invalid_cases.append(malformed)

        invalid_cases.extend((
            _snapshot(items=[_item("button", "x", "button", "mc-VALID000") for _ in range(101)]),
            _snapshot(items=[_item("button", "x", "button", "mc-VALID000", value="INPUT_VALUE_SECRET")]),
            _snapshot(items=[_item("button", "x", "button", "bad-ref")]),
            _snapshot(items=[{"role": "button", "text": "x", "ref": "mc-VALID000"}]),
            _snapshot(items=[_item("button", "x", "button", "mc-VALID000", disabled=1)]),
            _snapshot(items=[_item("checkbox", "x", "input", "mc-VALID000",
                                   type="text", checked=True)]),
            _snapshot(items=[_item("button", "x", "input", "mc-VALID000",
                                   type="file", file_selected="true")]),
            _snapshot(items=[_item("textbox", "x", "input", "mc-VALID000",
                                   type="text", file_selected=True)]),
            _snapshot(items=[_item("button", "x", "button", "mc-VALID000", file_selected=True)]),
            _snapshot(items=[_item("button", "x", "input", "mc-VALID000", file_selected=False)]),
        ))

        for malformed in invalid_cases:
            with self.subTest(keys=tuple(sorted(malformed))):
                with self.assertRaises(BrowserSnapshotDiffError) as caught:
                    diff_browser_snapshots(valid, malformed)
                self.assertNotIn("UNKNOWN_FIELD_SECRET", str(caught.exception))
                self.assertNotIn("PAGE_CONTENT_SECRET", str(caught.exception))
                self.assertNotIn("INPUT_VALUE_SECRET", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
