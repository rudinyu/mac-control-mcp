"""Hermetic contract tests for the background fixture runner's launch fallback."""

from __future__ import annotations

import base64
import json
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_background_input_fixture as runner


class FakeMCP:
    def __init__(self, *, launch_result=None, launch_error=None, app_lists=(), statuses=()):
        self.launch_result = launch_result
        self.launch_error = launch_error
        self.app_lists = list(app_lists)
        self.statuses = list(statuses)
        self.calls: list[tuple[str, dict]] = []

    def call(self, name, arguments, timeout=60):
        self.calls.append((name, arguments))
        if name == "mac_launch_app":
            return self.launch_result, self.launch_error
        if name == "mac_list_apps":
            if not self.app_lists:
                raise AssertionError("unexpected app-list request")
            return {"apps": self.app_lists.pop(0)}, None
        if name == "mac_status":
            if not self.statuses:
                raise AssertionError("unexpected status request")
            status = self.statuses.pop(0) if len(self.statuses) > 1 else self.statuses[0]
            return status, None
        raise AssertionError(f"unexpected tool call: {name}")


class SnapshotReplacingMCP:
    """Each AX observation retires the preceding snapshot's refs."""

    def __init__(self):
        self.snapshot = 0
        self.current_ref = "window-list-old.1"
        self.calls: list[tuple[str, dict]] = []

    def call(self, name, arguments, timeout=60):
        self.calls.append((name, arguments))
        if name == "mac_find":
            self.snapshot += 1
            self.current_ref = f"snapshot-{self.snapshot}.1"
            text = arguments.get("text", "")
            role = arguments.get("role") or ("AXCheckBox" if "toggle" in text else "AXTextField")
            node = {"ref": self.current_ref, "role": role}
            if role == "AXWindow":
                node["title"] = text
            return {"matches": [node], "complete": True, "stopped_by": None}, None
        if name == "mac_ui_tree":
            if arguments.get("root") != self.current_ref:
                return None, {"code": "STALE_REF", "message": "window ref was replaced"}
            self.snapshot += 1
            self.current_ref = f"snapshot-{self.snapshot}.1"
            return {"tree": {"role": "AXWindow", "ref": arguments["root"],
                             "title": "Codex Background Input Fixture test"}}, None
        if name in {"mac_ax_action", "mac_type_text", "mac_key"}:
            action_ref = arguments.get("ref", arguments.get("field"))
            if action_ref != self.current_ref:
                return None, {"code": "STALE_REF", "message": "control ref was replaced"}
            return {"delivered": True, "verified": True}, None
        raise AssertionError(f"unexpected tool call: {name}")

    def request(self, method, payload, timeout=60):
        name = payload["name"]
        arguments = payload["arguments"]
        self.calls.append((name, arguments))
        if name != "mac_screenshot" or arguments.get("window") != self.current_ref:
            return {"isError": True, "content": [{"type": "text", "text": "stale window ref"}]}
        image = base64.b64encode(b"\xff\xd8\xff\xd9").decode("ascii")
        return {
            "isError": False,
            "content": [{"type": "image", "mimeType": "image/jpeg", "data": image}],
            "structuredContent": {
                "coordinate_space": "window", "background": True, "window": self.current_ref,
                "full_resolution": arguments["full_resolution"], "capture_method": "screen_capture_kit",
                "screenshot_id": "fresh-shot", "window_frame": {"width": 320, "height": 200},
            },
        }


class NativeCheckboxFallbackMCP(SnapshotReplacingMCP):
    """Model the automatic mouse fallback when a native AX snapshot is stale."""

    def __init__(self):
        super().__init__()
        self.last_screenshot_id = None
        self.mouse_dispatch_count = 0
        self.ax_snapshot_is_stale = True

    def call(self, name, arguments, timeout=60):
        if name == "mac_mouse":
            self.calls.append((name, arguments))
            self.mouse_dispatch_count += 1
            if "method" in arguments:
                return None, {"code": "INVALID_INPUT", "message": "the fixture must exercise auto mode"}
            if arguments.get("screenshot_id") != self.last_screenshot_id:
                return None, {"code": "STALE_SCREENSHOT", "message": "screenshot is not current"}
            if not self.ax_snapshot_is_stale:
                return {"method": "ax_press", "event_posted": False, "verified": False}, None
            return {"method": "mouse", "event_posted": True, "verified": False}, None
        return super().call(name, arguments, timeout)

    def request(self, method, payload, timeout=60):
        result = super().request(method, payload, timeout)
        if not result.get("isError"):
            self.last_screenshot_id = result["structuredContent"]["screenshot_id"]
        return result


class BackgroundInputFixtureRunnerTests(unittest.TestCase):
    bundle_id = f"{runner.FIXTURE_BUNDLE_ID_PREFIX}{'a' * 32}"
    original_bundle = "com.example.foreground"
    original_name = "Known Foreground"
    cursor = (31.5, 72)
    foreground_status = {
        "frontmost_bundle_id": original_bundle,
        "frontmost_app": original_name,
        "cursor_display": {"x": cursor[0], "y": cursor[1]},
    }

    def make_fixture_bundle(self, build_root: Path, *, bundle_id: str | None = None) -> Path:
        folder = build_root / "background-input-fixture-contract"
        app = folder / runner.FIXTURE_BUNDLE_NAME
        executable_dir = app / "Contents" / "MacOS"
        executable_dir.mkdir(parents=True)
        (executable_dir / "BackgroundInputFixture").write_text("fixture", encoding="utf-8")
        with (app / "Contents" / "Info.plist").open("wb") as stream:
            plistlib.dump({
                "CFBundleIdentifier": bundle_id or self.bundle_id,
                "CFBundleExecutable": "BackgroundInputFixture",
                "CFBundlePackageType": "APPL",
            }, stream)
        return app

    def fake_mcp(self, *, app_lists=(), statuses=(), launch_result=None, launch_error=None) -> FakeMCP:
        return FakeMCP(
            launch_result=launch_result,
            launch_error=launch_error,
            app_lists=app_lists,
            statuses=statuses,
        )

    def test_window_tree_and_capture_reacquire_after_snapshot_replacement(self) -> None:
        mcp = SnapshotReplacingMCP()
        title = "Codex Background Input Fixture test"
        current_window = lambda: runner.current_fixture_window_ref(mcp, self.bundle_id, title)

        tree = runner.window_tree(mcp, self.bundle_id, current_window)
        self.assertEqual(tree["tree"]["role"], "AXWindow")
        self.assertEqual([name for name, _ in mcp.calls], ["mac_find", "mac_ui_tree"])
        self.assertEqual(mcp.calls[1][1]["root"], "snapshot-1.1")

        metadata, image = runner.capture_fixture_window(
            mcp, self.bundle_id, current_window, tool_name="mac_screenshot")
        self.assertEqual(image, b"\xff\xd8\xff\xd9")
        self.assertEqual(metadata["window"], mcp.current_ref)
        self.assertEqual([name for name, _ in mcp.calls],
                         ["mac_find", "mac_ui_tree", "mac_find", "mac_screenshot"])
        self.assertEqual(mcp.calls[-1][1]["window"], "snapshot-3.1")

    def test_control_action_uses_the_ref_from_its_latest_search(self) -> None:
        mcp = SnapshotReplacingMCP()
        result = runner.require_success_with_fresh_ref(
            mcp, "mac_ax_action", {"app": self.bundle_id, "action": "press"},
            "Codex fixture toggle test", "AXCheckBox")

        self.assertTrue(result["delivered"])
        self.assertEqual([name for name, _ in mcp.calls], ["mac_find", "mac_ax_action"])
        self.assertEqual(mcp.calls[-1][1]["ref"], mcp.current_ref)

    def test_native_checkbox_auto_route_uses_fresh_screenshot_mouse_fallback(self) -> None:
        mcp = NativeCheckboxFallbackMCP()
        title = "Codex Background Input Fixture test"
        current_window = lambda: runner.current_fixture_window_ref(mcp, self.bundle_id, title)
        metadata, _ = runner.capture_fixture_window(
            mcp, self.bundle_id, current_window, tool_name="mac_screenshot")

        result = runner.click_fixture_checkbox_from_screenshot(
            mcp, self.bundle_id, {"x": 120.0, "y": 45.0}, metadata["screenshot_id"])

        self.assertEqual(result["method"], "mouse")
        self.assertEqual(mcp.mouse_dispatch_count, 1)
        self.assertEqual(
            [name for name, _ in mcp.calls],
            ["mac_find", "mac_screenshot", "mac_mouse"],
        )
        self.assertNotIn("method", mcp.calls[-1][1])
        self.assertEqual(mcp.calls[-1][1]["screenshot_id"], metadata["screenshot_id"])

    def test_native_checkbox_route_does_not_retry_a_stale_screenshot(self) -> None:
        mcp = NativeCheckboxFallbackMCP()
        title = "Codex Background Input Fixture test"
        current_window = lambda: runner.current_fixture_window_ref(mcp, self.bundle_id, title)
        metadata, _ = runner.capture_fixture_window(
            mcp, self.bundle_id, current_window, tool_name="mac_screenshot")

        with self.assertRaisesRegex(AssertionError, "mac_mouse failed: STALE_SCREENSHOT"):
            runner.click_fixture_checkbox_from_screenshot(
                mcp, self.bundle_id, {"x": 120.0, "y": 45.0}, "replaced-shot")

        self.assertEqual(mcp.mouse_dispatch_count, 1)
        self.assertEqual([name for name, _ in mcp.calls], ["mac_find", "mac_screenshot", "mac_mouse"])

    def test_ax_value_waiter_accepts_delayed_readback_and_fails_when_unchanged(self) -> None:
        label = "Codex fixture toggle test"

        def tree(value):
            return {"tree": {"role": "AXWindow", "children": [{"title": label, "value": value}]}}

        with patch.object(runner, "window_tree", side_effect=[tree(0), tree(1)]) as read_tree:
            value = runner.wait_for_fixture_ax_value(
                object(), self.bundle_id, "window-ref", label, {"1", "true"},
                timeout=0.1, poll_interval=0)
        self.assertEqual(value, 1)
        self.assertEqual(read_tree.call_count, 2)

        with patch.object(runner, "window_tree", return_value=tree(0)):
            with self.assertRaisesRegex(AssertionError, "last value was 0"):
                runner.wait_for_fixture_ax_value(
                    object(), self.bundle_id, "window-ref", label, {"1", "true"},
                    timeout=0.01, poll_interval=0.001)

    def test_checkbox_acceptance_requires_target_action_receipt(self) -> None:
        receipt = {
            "mouse_down_count": 2, "mouse_up_count": 2, "click_count": 2,
            "scroll_wheel_count": 0, "enter_count": 1, "text": "fixture text",
            "native_toggle_action_count": 3, "native_toggle_action_state": True,
            "native_toggle_action_window_is_key": False,
            "native_toggle_action_app_is_active": False,
        }
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "fixture-receipt.json"
            path.write_text(json.dumps(receipt), encoding="utf-8")
            settled = runner.wait_fixture_receipt(
                path, mouse_down=2, mouse_up=2, clicks=2, text="fixture text", enters=1,
                native_toggle_action_count=3, native_toggle_action_state=True,
                native_toggle_action_app_is_active=False, timeout=0.2, settle=0)
            self.assertEqual(settled["native_toggle_action_count"], 3)

            receipt["native_toggle_action_count"] = 2
            receipt["native_toggle_action_state"] = False
            path.write_text(json.dumps(receipt), encoding="utf-8")
            with self.assertRaisesRegex(AssertionError, "native_toggle_action_count"):
                runner.wait_fixture_receipt(
                    path, mouse_down=2, mouse_up=2, clicks=2, text="fixture text", enters=1,
                    native_toggle_action_count=3, native_toggle_action_state=True,
                    native_toggle_action_app_is_active=False, timeout=0.01, settle=0)

    def test_receipt_waiter_can_require_held_input_release_counts(self) -> None:
        receipt = {
            "mouse_down_count": 1, "mouse_up_count": 1, "click_count": 1,
            "scroll_wheel_count": 0, "enter_count": 0, "text": " ",
            "mouse_hold_duration_count": 1,
            "receiver_key_down_count": 1, "receiver_key_up_count": 1,
            "receiver_key_hold_duration_count": 1,
        }
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "fixture-receipt.json"
            path.write_text(json.dumps(receipt), encoding="utf-8")
            settled = runner.wait_fixture_receipt(
                path, mouse_down=1, mouse_up=1, clicks=1, text=" ", enters=0,
                additional_counts={
                    "mouse_hold_duration_count": 1,
                    "receiver_key_down_count": 1,
                    "receiver_key_up_count": 1,
                    "receiver_key_hold_duration_count": 1,
                }, timeout=0.2, settle=0)
            self.assertEqual(settled["receiver_key_up_count"], 1)

            receipt["receiver_key_up_count"] = 0
            path.write_text(json.dumps(receipt), encoding="utf-8")
            with self.assertRaisesRegex(AssertionError, "receiver_key_up_count"):
                runner.wait_fixture_receipt(
                    path, mouse_down=1, mouse_up=1, clicks=1, text=" ", enters=0,
                    additional_counts={"receiver_key_up_count": 1}, timeout=0.01, settle=0)

    def test_receiver_drag_receipt_requires_ordered_start_waypoints_and_end(self) -> None:
        target = {"x": 200.0, "y": 250.0, "width": 200.0, "height": 100.0}
        receipt = {"expected_target_rect_window": {
            "x": 10.0, "y": 20.0, "width": 100.0, "height": 50.0,
        }}
        start = {"x": 130, "y": 220}
        waypoints = [{"x": 160, "y": 260}, {"x": 210, "y": 230}, {"x": 250, "y": 270}]
        end = {"x": 240, "y": 245}

        def event(kind, point):
            x, y = runner.target_point_to_window_local(point, target, receipt)
            return {"type": kind, "window_number": 91,
                    "window_local_x": x, "window_local_y": y,
                    "receiver_uptime_seconds": 12.0}

        receipt["receiver_mouse_gesture_events"] = [
            {"type": "leftMouseDown", "window_number": 90},
            {"type": "leftMouseUp", "window_number": 90},
            event("leftMouseDown", start),
            event("leftMouseDragged", waypoints[0]),
            event("leftMouseDragged", {"x": 180, "y": 240}),
            event("leftMouseDragged", waypoints[1]),
            event("leftMouseDragged", waypoints[2]),
            event("leftMouseUp", end),
        ]
        gesture = runner.assert_receiver_drag_receipt(
            receipt, previous_event_count=2, target=target, start=start,
            waypoints=waypoints, end=end, window_number=91)
        self.assertEqual(gesture[0]["type"], "leftMouseDown")
        self.assertEqual(gesture[-1]["type"], "leftMouseUp")

        receipt["receiver_mouse_gesture_events"][5], receipt["receiver_mouse_gesture_events"][6] = \
            receipt["receiver_mouse_gesture_events"][6], receipt["receiver_mouse_gesture_events"][5]
        with self.assertRaisesRegex(AssertionError, "waypoint 3 in order"):
            runner.assert_receiver_drag_receipt(
                receipt, previous_event_count=2, target=target, start=start,
                waypoints=waypoints, end=end, window_number=91)

        malformed = {"expected_target_rect_window": receipt["expected_target_rect_window"]}
        malformed["receiver_mouse_gesture_events"] = [
            event("leftMouseDown", start),
            {"type": "leftMouseDragged", "window_number": 91,
             "window_local_x": "not-a-coordinate", "window_local_y": None,
             "receiver_uptime_seconds": 12.0},
            event("leftMouseDragged", waypoints[1]),
            event("leftMouseDragged", waypoints[2]),
            event("leftMouseUp", end),
        ]
        with self.assertRaisesRegex(AssertionError, "waypoint 1 in order"):
            runner.assert_receiver_drag_receipt(
                malformed, previous_event_count=0, target=target, start=start,
                waypoints=waypoints, end=end, window_number=91)

    def test_fixture_target_points_use_center_coordinates_and_stay_in_screenshot(self) -> None:
        target = {"x": 800.0, "y": 300.0, "width": 400.0, "height": 200.0}
        point = runner.fixture_target_point(
            target, 0.75, 0.25, image_width=1040, image_height=624)

        self.assertEqual(point, {"x": 900, "y": 250})
        self.assertLess(point["x"], 1040)
        self.assertLess(point["y"], 624)
        receipt = {"expected_target_rect_window": {
            "x": 10.0, "y": 20.0, "width": 200.0, "height": 100.0,
        }}
        self.assertEqual(
            runner.target_point_to_window_local(point, target, receipt), (160.0, 95.0))

    def test_unmodified_drag_ground_truth_appends_zero_modifier_masks(self) -> None:
        receipt = {
            "first_responder_is_target": True,
            "window_is_key": False,
            "mouse_down_count": 3,
            "mouse_up_count": 3,
            "click_count": 3,
            "mouse_down_modifier_masks": [0x00020000, 0x000C0000, 0x000C0000],
            "mouse_up_modifier_masks": [0x00020000, 0x000C0000, 0x000C0000],
            "receiver_key_down_count": 2,
            "text_input_event_count": 1,
            "text": "AX-opaque-雪-✓",
        }

        expected = runner.expected_ground_truth_after_unmodified_mouse_gesture(receipt)

        self.assertEqual(expected["mouse_down_count"], 4)
        self.assertEqual(expected["mouse_up_count"], 4)
        self.assertEqual(expected["click_count"], 4)
        self.assertEqual(expected["mouse_down_modifier_masks"], [0x00020000, 0x000C0000, 0x000C0000, 0])
        self.assertEqual(expected["mouse_up_modifier_masks"], [0x00020000, 0x000C0000, 0x000C0000, 0])
        self.assertEqual(receipt["mouse_down_modifier_masks"], [0x00020000, 0x000C0000, 0x000C0000])
        self.assertEqual(receipt["mouse_up_modifier_masks"], [0x00020000, 0x000C0000, 0x000C0000])

    def test_unmodified_held_click_ground_truth_appends_zero_modifier_masks(self) -> None:
        prior_masks = [0x00020000, 0x000C0000, 0x000C0000, 0]
        receipt = {
            "first_responder_is_target": True,
            "window_is_key": False,
            "mouse_down_count": 4,
            "mouse_up_count": 4,
            "click_count": 4,
            "mouse_down_modifier_masks": list(prior_masks),
            "mouse_up_modifier_masks": list(prior_masks),
            "receiver_key_down_count": 2,
            "text_input_event_count": 1,
            "text": "AX-opaque-雪-✓",
        }

        expected = runner.expected_ground_truth_after_unmodified_mouse_gesture(receipt)

        self.assertEqual(expected["mouse_down_count"], 5)
        self.assertEqual(expected["mouse_up_count"], 5)
        self.assertEqual(expected["click_count"], 5)
        self.assertEqual(expected["mouse_down_modifier_masks"], [*prior_masks, 0])
        self.assertEqual(expected["mouse_up_modifier_masks"], [*prior_masks, 0])
        self.assertEqual(receipt["mouse_down_modifier_masks"], prior_masks)
        self.assertEqual(receipt["mouse_up_modifier_masks"], prior_masks)

    def test_receiver_hold_duration_requires_one_matched_pair_in_the_requested_range(self) -> None:
        receipt = {
            "mouse_hold_durations_seconds": [0.001, 0.201],
            "receiver_key_hold_durations": [
                {"key_code": 49,
                 "key_down_receiver_uptime_seconds": 20.0,
                 "key_up_receiver_uptime_seconds": 20.199,
                 "duration_seconds": 0.199},
            ],
        }
        mouse_duration = runner.assert_recent_hold_duration(
            receipt, "mouse_hold_durations_seconds", 1, label="mouse")
        key_duration = runner.assert_recent_hold_duration(
            receipt, "receiver_key_hold_durations", 0, label="ordinary key", key_code=49)
        self.assertAlmostEqual(mouse_duration, 0.201)
        self.assertAlmostEqual(key_duration, 0.199)
        self.assertAlmostEqual(
            key_duration,
            receipt["receiver_key_hold_durations"][0]["key_up_receiver_uptime_seconds"]
            - receipt["receiver_key_hold_durations"][0]["key_down_receiver_uptime_seconds"])
        with self.assertRaisesRegex(AssertionError, "down/up duration"):
            runner.assert_recent_hold_duration(
                {"mouse_hold_durations_seconds": [0.001, 0.02]},
                "mouse_hold_durations_seconds", 1, label="mouse")

    def test_fixture_source_receipts_drag_and_monotonic_hold_durations(self) -> None:
        source = Path(runner.__file__).with_name("BackgroundInputFixture.swift").read_text(encoding="utf-8")
        for evidence in (
                "override func mouseDragged(with event: NSEvent)",
                'recordMouseGestureEvent(event, type: "leftMouseDragged")',
                "receiver_mouse_gesture_events",
                "mouse_hold_durations_seconds",
                "receiver_key_hold_durations",
                "receiver_key_up_count",
                "mouseDownReceiverUptime = receiverUptime",
                "mouseHoldDurationsSeconds.append(receiverUptime - mouseDownReceiverUptime)",
                '"duration_seconds": receiverUptime - keyDownReceiverUptime',
                "ProcessInfo.processInfo.systemUptime",
                "override func keyUp(with event: NSEvent)",
                ".leftMouseDragged",
        ):
            with self.subTest(evidence=evidence):
                self.assertIn(evidence, source)
        self.assertNotIn("event.timestamp - mouseDownEventTimestamp", source)
        self.assertNotIn("event.timestamp - $0", source)

    def test_key_autorepeat_preserves_first_down_timestamp_until_key_up(self) -> None:
        source = Path(runner.__file__).with_name("BackgroundInputFixture.swift").read_text(encoding="utf-8")
        key_down = source.split("override func keyDown(with event: NSEvent) {", 1)[1].split(
            "override func keyUp(with event: NSEvent)", 1)[0]
        guard = "if receiverKeyDownUptimes[event.keyCode] == nil {"
        self.assertIn(guard, key_down)
        self.assertIn("let receiverUptime = ProcessInfo.processInfo.systemUptime", key_down)
        first_down_tracking = key_down.split(guard, 1)[1].split("\n        }", 1)[0]
        self.assertIn("receiverKeyDownUptimes[event.keyCode] = receiverUptime", first_down_tracking)
        self.assertIn("receiverKeyDownEventTimestamps[event.keyCode] = event.timestamp",
                      first_down_tracking)

        key_up = source.split("override func keyUp(with event: NSEvent)", 1)[1].split(
            "private func recordMouseGestureEvent", 1)[0]
        self.assertIn("receiverKeyDownEventTimestamps.removeValue(forKey: event.keyCode)", key_up)
        self.assertIn("receiverUptime - keyDownReceiverUptime", key_up)

    def test_successful_mac_launch_app_path_is_preserved(self) -> None:
        mcp = self.fake_mcp(launch_result={
            "bundle_id": self.bundle_id, "pid": 420, "active": False,
        })

        with patch.object(runner.subprocess, "run", side_effect=AssertionError("fallback must not run")):
            pid, used_fallback = runner.launch_fixture_with_app_not_found_fallback(
                mcp, app=Path("unused"), bundle_id=self.bundle_id,
                original_bundle=self.original_bundle, original_name=self.original_name,
                baseline_cursor=self.cursor,
            )

        self.assertEqual(pid, 420)
        self.assertFalse(used_fallback)
        self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_app_not_found_opens_only_the_validated_exact_bundle_in_background(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
            build_root = Path(temporary)
            app = self.make_fixture_bundle(build_root)
            fixture = {"bundle_id": self.bundle_id, "pid": 421, "active": False}
            mcp = self.fake_mcp(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False,
                              "message": "synthetic missing URL"},
                app_lists=[[], [fixture]],
                statuses=[self.foreground_status],
            )
            with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)
            ) as open_app:
                pid, used_fallback = runner.launch_fixture_with_app_not_found_fallback(
                    mcp, app=app, bundle_id=self.bundle_id,
                    original_bundle=self.original_bundle, original_name=self.original_name,
                    baseline_cursor=self.cursor,
                )

        self.assertEqual(pid, 421)
        self.assertTrue(used_fallback)
        open_app.assert_called_once()
        args = open_app.call_args.args[0]
        self.assertEqual(args, ["/usr/bin/open", "-g", "-n", str(app)])
        self.assertEqual(open_app.call_args.kwargs["cwd"], app.parent)
        self.assertEqual(
            [name for name, _ in mcp.calls],
            ["mac_launch_app", "mac_status", "mac_status", "mac_list_apps",
             "mac_list_apps", "mac_status", "mac_status"],
        )

    def test_non_app_not_found_error_never_uses_fallback(self) -> None:
        mcp = self.fake_mcp(launch_error={"code": "PERMISSION_DENIED", "message": "no"})
        with patch.object(runner.subprocess, "run", side_effect=AssertionError("fallback must not run")):
            with self.assertRaisesRegex(AssertionError, "PERMISSION_DENIED"):
                runner.launch_fixture_with_app_not_found_fallback(
                    mcp, app=Path("unused"), bundle_id=self.bundle_id,
                    original_bundle=self.original_bundle, original_name=self.original_name,
                    baseline_cursor=self.cursor,
                )
        self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_app_not_found_with_unknown_delivery_never_uses_fallback(self) -> None:
        mcp = self.fake_mcp(launch_error={"code": "APP_NOT_FOUND", "delivered": None})
        with patch.object(runner.subprocess, "run", side_effect=AssertionError("unknown outcome must not open")):
            with self.assertRaisesRegex(AssertionError, "requires confirmed undelivered APP_NOT_FOUND"):
                runner.launch_fixture_with_app_not_found_fallback(
                    mcp, app=Path("unused"), bundle_id=self.bundle_id,
                    original_bundle=self.original_bundle, original_name=self.original_name,
                    baseline_cursor=self.cursor,
                )
        self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_non_runner_bundle_path_is_rejected_before_open(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
            build_root = Path(temporary) / "build"
            build_root.mkdir()
            app = self.make_fixture_bundle(Path(temporary) / "outside")
            mcp = self.fake_mcp(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                statuses=[self.foreground_status],
            )
            with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                runner.subprocess, "run", side_effect=AssertionError("unsafe path must not open")
            ):
                with self.assertRaisesRegex(AssertionError, "outside this runner"):
                    runner.launch_fixture_with_app_not_found_fallback(
                        mcp, app=app, bundle_id=self.bundle_id,
                        original_bundle=self.original_bundle, original_name=self.original_name,
                        baseline_cursor=self.cursor,
                    )

    def test_existing_fixture_process_is_not_launched_again(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
            build_root = Path(temporary)
            app = self.make_fixture_bundle(build_root)
            mcp = self.fake_mcp(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                app_lists=[[{"bundle_id": self.bundle_id, "pid": 440, "active": False}]],
                statuses=[self.foreground_status],
            )
            with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                runner.subprocess, "run", side_effect=AssertionError("existing process must not launch")
            ):
                with self.assertRaisesRegex(AssertionError, "appeared after APP_NOT_FOUND"):
                    runner.launch_fixture_with_app_not_found_fallback(
                        mcp, app=app, bundle_id=self.bundle_id,
                        original_bundle=self.original_bundle, original_name=self.original_name,
                        baseline_cursor=self.cursor,
                    )

    def test_fallback_refuses_foreground_or_cursor_change_before_open(self) -> None:
        changed_foreground = {
            **self.foreground_status,
            "frontmost_bundle_id": "com.example.changed",
            "frontmost_app": "Changed Foreground",
        }
        for status, message in (
            (changed_foreground, "foreground changed"),
            ({**self.foreground_status, "cursor_display": {"x": 33, "y": 72}}, "cursor changed"),
        ):
            with self.subTest(message=message), tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
                build_root = Path(temporary)
                app = self.make_fixture_bundle(build_root)
                mcp = self.fake_mcp(
                    launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                    statuses=[status],
                )
                with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                    runner.subprocess, "run", side_effect=AssertionError("changed desktop must not open")
                ):
                    with self.assertRaises(AssertionError):
                        runner.launch_fixture_with_app_not_found_fallback(
                            mcp, app=app, bundle_id=self.bundle_id,
                            original_bundle=self.original_bundle, original_name=self.original_name,
                            baseline_cursor=self.cursor,
                        )

    def test_fallback_refuses_ambiguous_or_active_fixture_process(self) -> None:
        for app_list, message in (
            ([{"bundle_id": self.bundle_id, "pid": 430, "active": False},
              {"bundle_id": self.bundle_id, "pid": 431, "active": False}], "More than one"),
            ([{"bundle_id": self.bundle_id, "pid": 432, "active": True}], "inactive fixture PID"),
            ([{"bundle_id": self.bundle_id, "pid": "not-an-int", "active": False}], "valid, inactive fixture PID"),
        ):
            with self.subTest(message=message), tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
                build_root = Path(temporary)
                app = self.make_fixture_bundle(build_root)
                mcp = self.fake_mcp(
                    launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                    app_lists=[[], app_list],
                    statuses=[self.foreground_status],
                )
                with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                    runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)
                ):
                    with self.assertRaisesRegex(AssertionError, message):
                        runner.launch_fixture_with_app_not_found_fallback(
                            mcp, app=app, bundle_id=self.bundle_id,
                            original_bundle=self.original_bundle, original_name=self.original_name,
                            baseline_cursor=self.cursor,
                        )

    def test_fallback_refuses_missing_process_after_open(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
            build_root = Path(temporary)
            app = self.make_fixture_bundle(build_root)
            mcp = self.fake_mcp(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                app_lists=[[], []],
                statuses=[self.foreground_status],
            )
            with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)
            ) as open_app, patch.object(runner.time, "monotonic", side_effect=[0, 16]):
                with self.assertRaisesRegex(AssertionError, "did not expose one matching fixture PID"):
                    runner.launch_fixture_with_app_not_found_fallback(
                        mcp, app=app, bundle_id=self.bundle_id,
                        original_bundle=self.original_bundle, original_name=self.original_name,
                        baseline_cursor=self.cursor,
                    )
        open_app.assert_called_once()

    def test_fallback_rechecks_foreground_and_cursor_after_open(self) -> None:
        fixture = {"bundle_id": self.bundle_id, "pid": 450, "active": False}
        changed_foreground = {
            **self.foreground_status,
            "frontmost_bundle_id": "com.example.changed",
            "frontmost_app": "Changed Foreground",
        }
        changed_cursor = {**self.foreground_status, "cursor_display": {"x": 34, "y": 72}}
        for statuses, message in (
            ([self.foreground_status, self.foreground_status, changed_foreground], "foreground changed"),
            ([self.foreground_status, self.foreground_status, self.foreground_status, changed_cursor], "cursor changed"),
        ):
            with self.subTest(message=message), tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
                build_root = Path(temporary)
                app = self.make_fixture_bundle(build_root)
                mcp = self.fake_mcp(
                    launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                    app_lists=[[], [fixture]],
                    statuses=statuses,
                )
                with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                    runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)
                ) as open_app:
                    with self.assertRaises(AssertionError):
                        runner.launch_fixture_with_app_not_found_fallback(
                            mcp, app=app, bundle_id=self.bundle_id,
                            original_bundle=self.original_bundle, original_name=self.original_name,
                            baseline_cursor=self.cursor,
                        )
                open_app.assert_called_once()


if __name__ == "__main__":
    unittest.main()
