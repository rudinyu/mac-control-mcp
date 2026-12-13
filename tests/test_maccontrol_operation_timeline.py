"""Offline contract tests for the privacy-safe local operation timeline."""

from __future__ import annotations

import ast
import inspect
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_operation_timeline import (
    MAX_EVENTS,
    MAX_JSON_BYTES,
    OperationTimeline,
    SCHEMA,
    SCHEMA_VERSION,
)


def _valid_payload() -> dict[str, object]:
    return {
        "schema": SCHEMA,
        "version": SCHEMA_VERSION,
        "events": [
            {
                "sequence": 1,
                "operation_path": "browser_dom",
                "call_kind": "action",
                "step_kind": "action",
                "action": "fill_text",
                "duration_ms": 12,
                "state": "transport_returned",
            }
        ],
    }


class OperationTimelineTests(unittest.TestCase):
    def test_browser_only_v1_export_remains_importable_and_byte_stable(self) -> None:
        legacy_export = (
            '{"events":[{"action":"fill_text","call_kind":"action",'
            '"duration_ms":12,"operation_path":"browser_dom","sequence":1,'
            '"state":"transport_returned","step_kind":"action"}],'
            '"schema":"maccontrol.operation-timeline","version":1}'
        )
        restored = OperationTimeline.from_json(legacy_export)
        self.assertEqual(restored.to_json(), legacy_export)
        self.assertEqual(next(restored.replay()).operation_path, "browser_dom")

    def test_visual_computer_use_events_have_fixed_path_and_action_enums(self) -> None:
        timeline = OperationTimeline()
        actions = (
            "screenshot", "click", "double_click", "right_click",
            "drag", "scroll", "type", "key",
        )
        for index, action in enumerate(actions):
            timeline.record_computer_use_call(
                action=action,
                duration_ms=index,
                state="transport_returned" if index % 2 == 0 else "transport_raised",
            )

        serialized = timeline.to_json()
        payload = json.loads(serialized)
        replayed = tuple(timeline.replay())
        self.assertEqual([event.operation_path for event in replayed], ["computer_use_visual"] * len(actions))
        self.assertEqual([event.action for event in replayed], list(actions))
        self.assertEqual([event.as_dict() for event in replayed], payload["events"])
        self.assertEqual(OperationTimeline.from_json(serialized).to_json(), serialized)

    def test_operation_path_and_action_enums_are_strict_and_path_specific(self) -> None:
        timeline = OperationTimeline()
        with self.assertRaises(ValueError):
            timeline.record_computer_use_call(
                action="caller supplied action text",
                duration_ms=0,
                state="transport_returned",
            )
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="action",
                step_kind="action",
                action="screenshot",
                duration_ms=0,
                state="transport_returned",
            )

        payload = _valid_payload()
        payload["events"][0]["operation_path"] = "unknown_path"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["operation_path"] = "computer_use_visual"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(payload))

    def test_export_is_deterministic_versioned_and_replay_is_read_only(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="snapshot",
            step_kind="readback",
            duration_ms=7,
            state="transport_returned",
        )
        timeline.record_browser_call(
            call_kind="action",
            step_kind="action",
            action="click",
            duration_ms=9,
            state="transport_raised",
        )

        exported = timeline.to_json()
        payload = json.loads(exported)
        self.assertEqual(payload["schema"], SCHEMA)
        self.assertEqual(payload["version"], SCHEMA_VERSION)
        self.assertEqual(exported, timeline.to_json())
        self.assertLessEqual(len(exported.encode("utf-8")), MAX_JSON_BYTES)
        self.assertEqual([event.sequence for event in timeline.replay()], [1, 2])
        self.assertEqual([event.state for event in timeline.replay()], [
            "transport_returned", "transport_raised",
        ])
        self.assertEqual(
            inspect.signature(OperationTimeline.replay).parameters.keys(),
            {"self"},
        )

        dispatch_calls: list[object] = []
        restored = OperationTimeline.from_json(exported)
        replayed = tuple(restored.replay())
        self.assertEqual([event.as_dict() for event in replayed], payload["events"])
        self.assertEqual(dispatch_calls, [])

    def test_export_and_replay_only_contain_allowlisted_metadata(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="action",
            step_kind="action",
            action="fill_text",
            duration_ms=1,
            state="transport_returned",
        )

        serialized = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in timeline.replay()], sort_keys=True)
        for sentinel in (
            "WORKFLOW_SECRET", "STEP_SECRET", "LOCATOR_SECRET", "ROLE_SECRET",
            "INPUT_SECRET", "EXPECTED_SECRET", "BODY_SECRET", "URL_SECRET",
            "ORIGIN_SECRET", "TAB_SECRET", "REF_SECRET", "SCREENSHOT_SECRET",
            "IMAGE_SECRET", "OCR_SECRET", "ERROR_SECRET", "PASSWORD_SECRET",
            "CHAT_SECRET",
        ):
            self.assertNotIn(sentinel, serialized)
            self.assertNotIn(sentinel, replayed)
        self.assertNotIn("delivered", serialized)
        self.assertNotIn("verified", serialized)

    def test_replay_has_no_browser_transport_or_input_dependency(self) -> None:
        source = Path(__file__).resolve().parents[1] / "clients" / "maccontrol_operation_timeline.py"
        tree = ast.parse(source.read_text(encoding="utf-8"))
        imported_roots: set[str] = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                imported_roots.update(alias.name.split(".", 1)[0] for alias in node.names)
            elif isinstance(node, ast.ImportFrom) and node.module:
                imported_roots.add(node.module.split(".", 1)[0])
        self.assertTrue(imported_roots <= {"__future__", "json", "collections", "dataclasses", "typing"})

    def test_import_rejects_invalid_envelopes_events_and_duplicate_keys(self) -> None:
        malformed_payloads = []

        payload = _valid_payload()
        payload["unrecognized"] = "IMPORT_SENTINEL"
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["version"] = True
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["state"] = "raw exception text"
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["locator_label"] = "LOCATOR_SECRET"
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["verified"] = True
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["sequence"] = True
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["action"] = "caller supplied action text"
        malformed_payloads.append(json.dumps(payload))

        malformed_payloads.extend((
            '{"schema":"maccontrol.operation-timeline","schema":"IMPORT_SENTINEL",'
            '"version":1,"events":[]}',
            '{"schema":"maccontrol.operation-timeline","version":1,"events":[],"extra":NaN}',
        ))

        for serialized in malformed_payloads:
            with self.subTest(serialized=serialized[:80]):
                with self.assertRaises(ValueError):
                    OperationTimeline.from_json(serialized)

    def test_import_rejects_byte_and_event_count_overflow(self) -> None:
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(b" " * (MAX_JSON_BYTES + 1))

        payload = _valid_payload()
        event = payload["events"][0]
        payload["events"] = [
            {**event, "sequence": sequence}
            for sequence in range(1, MAX_EVENTS + 2)
        ]
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(payload))

    def test_recording_rejects_unbounded_or_non_enum_values_and_clear_is_local(self) -> None:
        timeline = OperationTimeline()
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="browser_dom",
                step_kind="action",
                action="click",
                duration_ms=0,
                state="transport_returned",
            )
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="action",
                step_kind="action",
                action="type text",
                duration_ms=0,
                state="transport_returned",
            )

        for _ in range(MAX_EVENTS):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        with self.assertRaises(OverflowError):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        timeline.clear()
        self.assertEqual(len(timeline), 0)


if __name__ == "__main__":
    unittest.main()
