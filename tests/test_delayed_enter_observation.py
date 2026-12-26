"""Opt-in live MCP loop for a posted, visually delayed Enter result.

Run only after desktop/TCC preflight with:
  MACCONTROL_RUN_DELAYED_ENTER_GUI=1 MAC_CONTROL_SERVER=/path/to/fresh-server \
    python3 tests/test_delayed_enter_observation.py

The client sends one Enter, checks the real posted-but-unknown MCP result, then uses screenshots only until
the isolated fixture's delayed Enter badge appears. The receiver receipt must remain exactly one Enter.
"""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from protocol_environment import approve_before_launch, desktop_session_missing, wait_until_left_alone  # noqa: E402
import test_background_input_fixture as fixture  # noqa: E402


ENTER_VISUAL_DELAY_MS = 5_000
OBSERVATION_TIMEOUT_SECONDS = 12
POLL_INTERVAL_SECONDS = 0.2


def delayed_enter_preflight_skip_reason(status: object) -> str | None:
    """Return why the live fixture must not run, rejecting malformed status payloads."""
    if not isinstance(status, dict):
        raise ValueError("mac_status result must be an object")

    boolean_fields = ("desktop_session_available", "screen_locked", "display_available", "screen_recording", "accessibility")
    for field in boolean_fields:
        value = status.get(field)
        if field in status and value is not None and type(value) is not bool:
            raise ValueError(f"mac_status {field} must be a boolean or null")

    curtain_state = status.get("curtain_state")
    curtain_states = {"off", "preparing", "active", "releasing", "fault"}
    if "curtain_state" in status and curtain_state is not None:
        if not isinstance(curtain_state, str) or curtain_state not in curtain_states:
            raise ValueError("mac_status curtain_state is not a recognized state")

    identity_fields = ("frontmost_app", "frontmost_bundle_id")
    for field in identity_fields:
        value = status.get(field)
        if field in status and value is not None and not isinstance(value, str):
            raise ValueError(f"mac_status {field} must be a string or null")

    if desktop_session_missing(status):
        return "no_desktop_session_run_outside_sandbox"
    if status.get("screen_locked") is not False:
        return "screen_lock_state_unknown_or_locked"
    if status.get("display_available") is not True:
        return "display_unavailable"
    if curtain_state != "off":
        return "screen_curtain_state_unknown_or_not_off"
    if status.get("screen_recording") is not True:
        return "screen_recording_unavailable"
    if status.get("accessibility") is not True:
        return "accessibility_unavailable"
    if not all(status.get(field) for field in identity_fields):
        return "frontmost_identity_unavailable"
    return None


class InitialWindowRetryPolicyTests(unittest.TestCase):
    def test_only_retries_known_no_delivery_screenshot_absence(self) -> None:
        known_absence = {
            "code": "ACTION_UNSUPPORTED",
            "delivered": False,
            "message": "No eligible on-screen window was found for Background Input Fixture. Capture again.",
        }
        self.assertTrue(fixture.is_retryable_initial_window_absence("screenshot", known_absence))
        self.assertTrue(fixture.is_retryable_initial_window_absence(
            "screenshot", {**known_absence, "event_posted": False},
        ))

        unsafe_or_different = [
            ("click", known_absence),
            ("screenshot", {**known_absence, "code": "PERMISSION_DENIED"}),
            ("screenshot", {**known_absence, "delivered": "unknown"}),
            ("screenshot", {**known_absence, "event_posted": True}),
            ("screenshot", {**known_absence, "message": "The selected app is hidden."}),
            ("screenshot", {"code": "ACTION_UNSUPPORTED", "delivered": False}),
        ]
        for action, error in unsafe_or_different:
            with self.subTest(action=action, error=error):
                self.assertFalse(fixture.is_retryable_initial_window_absence(action, error))


class DelayedEnterPreflightTests(unittest.TestCase):
    def setUp(self) -> None:
        self.ready_status = {
            "screen_locked": False,
            "display_available": True,
            "curtain_state": "off",
            "screen_recording": True,
            "accessibility": True,
            "frontmost_app": "Finder",
            "frontmost_bundle_id": "com.apple.finder",
        }

    def test_ready_status_passes_preflight(self) -> None:
        self.assertIsNone(delayed_enter_preflight_skip_reason(self.ready_status))

    def test_unavailable_or_unsafe_desktop_prerequisites_skip(self) -> None:
        cases = [
            ({"desktop_session_available": False, "screen_locked": True, "display_available": False,
              "curtain_state": "fault"}, "no_desktop_session_run_outside_sandbox"),
            ({"desktop_session_available": True, "screen_locked": True}, "screen_lock_state_unknown_or_locked"),
            ({"screen_locked": None}, "screen_lock_state_unknown_or_locked"),
            ({"screen_locked": True}, "screen_lock_state_unknown_or_locked"),
            ({"display_available": None}, "display_unavailable"),
            ({"display_available": False}, "display_unavailable"),
            ({"curtain_state": None}, "screen_curtain_state_unknown_or_not_off"),
            ({"curtain_state": "active"}, "screen_curtain_state_unknown_or_not_off"),
            ({"screen_recording": None}, "screen_recording_unavailable"),
            ({"screen_recording": False}, "screen_recording_unavailable"),
            ({"accessibility": None}, "accessibility_unavailable"),
            ({"accessibility": False}, "accessibility_unavailable"),
            ({"frontmost_app": None}, "frontmost_identity_unavailable"),
            ({"frontmost_bundle_id": ""}, "frontmost_identity_unavailable"),
        ]
        for changes, expected_reason in cases:
            status = {**self.ready_status, **changes}
            with self.subTest(changes=changes):
                self.assertEqual(delayed_enter_preflight_skip_reason(status), expected_reason)

    def test_missing_preflight_fields_skip(self) -> None:
        cases = [
            ("screen_locked", "screen_lock_state_unknown_or_locked"),
            ("display_available", "display_unavailable"),
            ("curtain_state", "screen_curtain_state_unknown_or_not_off"),
            ("screen_recording", "screen_recording_unavailable"),
            ("accessibility", "accessibility_unavailable"),
            ("frontmost_app", "frontmost_identity_unavailable"),
            ("frontmost_bundle_id", "frontmost_identity_unavailable"),
        ]
        for field, expected_reason in cases:
            status = self.ready_status.copy()
            status.pop(field)
            with self.subTest(field=field):
                self.assertEqual(delayed_enter_preflight_skip_reason(status), expected_reason)

    def test_malformed_status_payloads_remain_failures(self) -> None:
        cases = [
            [],
            {**self.ready_status, "screen_locked": "false"},
            {**self.ready_status, "display_available": "true"},
            {**self.ready_status, "curtain_state": "unknown"},
            {**self.ready_status, "screen_recording": "granted"},
            {**self.ready_status, "accessibility": 1},
            {**self.ready_status, "frontmost_app": 123},
        ]
        for status in cases:
            with self.subTest(status=status), self.assertRaises(ValueError):
                delayed_enter_preflight_skip_reason(status)


@unittest.skipUnless(
    os.environ.get("MACCONTROL_RUN_DELAYED_ENTER_GUI") == "1",
    "set MACCONTROL_RUN_DELAYED_ENTER_GUI=1 after desktop/TCC preflight",
)
class DelayedEnterObservationTests(unittest.TestCase):
    def test_unknown_enter_result_is_observed_without_retrying(self) -> None:
        server_value = os.environ.get("MAC_CONTROL_SERVER")
        if not server_value or not Path(server_value).is_file():
            self.fail("Set MAC_CONTROL_SERVER to the freshly built MCP server executable")
        if not fixture.BUILD_ROOT.is_dir():
            self.fail("The project .build directory is missing")
        if not fixture.LSREGISTER.is_file():
            self.fail("The Launch Services unregister utility is unavailable")

        mcp = fixture.MCPStdio(Path(server_value).resolve())
        self.addCleanup(mcp.close)
        mcp.request(
            "initialize",
            {"protocolVersion": "2025-11-25", "capabilities": {},
             "clientInfo": {"name": "delayed-enter-observation", "version": "1"}},
        )
        mcp.notify("notifications/initialized")

        suffix = uuid.uuid4().hex
        bundle_id = f"tw.com.eaman.MacControlTest.delayedenter.{suffix}"
        approve_before_launch(mcp, bundle_id)
        wait_until_left_alone(mcp)

        baseline = fixture.require_success(mcp, "mac_status", {})
        skip_reason = delayed_enter_preflight_skip_reason(baseline)
        if skip_reason is not None:
            self.skipTest(
                f"desktop preflight is incomplete ({skip_reason}); no fixture was created or registered"
            )
        original_bundle = baseline["frontmost_bundle_id"]
        original_name = baseline["frontmost_app"]

        with tempfile.TemporaryDirectory(prefix="delayed-enter-observation-", dir=fixture.BUILD_ROOT) as temp_name:
            folder = Path(temp_name)
            app, fixture_executable = fixture.build_fixture(
                folder, bundle_id, suffix, ax_opaque=True,
                enter_visual_delay_ms=ENTER_VISUAL_DELAY_MS,
            )
            receipt_path = folder / "fixture-receipt.json"
            stop_path = folder / "stop-fixture"
            registered = False
            launch_attempted = False
            fixture_pid = None
            try:

                apps = fixture.require_success(mcp, "mac_list_apps", {}).get("apps", [])
                self.assertFalse(any(item.get("bundle_id") == bundle_id for item in apps),
                                 "The UUID-scoped fixture bundle must not already be running")
                subprocess.run(
                    [str(fixture_executable), "--register"], cwd=app, check=True,
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                registered = True
                fixture.assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

                launch_attempted = True
                launched = fixture.require_success(
                    mcp, "mac_launch_app", {"bundle_id": bundle_id, "background": True},
                )
                self.assertEqual(launched.get("bundle_id"), bundle_id)
                self.assertIs(launched.get("active"), False)
                fixture_pid = launched.get("pid")
                self.assertIsInstance(fixture_pid, int)

                initial, initial_image, initial_target = fixture.wait_for_computer_use_ready(
                    mcp, fixture_executable=fixture_executable, app=app, suffix=suffix,
                    bundle_id=bundle_id, fixture_pid=fixture_pid,
                )
                self.assertFalse(initial_target["clicked"])
                self.assertFalse(initial_target["text_visible"])
                self.assertFalse(initial_target["enter_visible"])

                clicked, click_image, error = fixture.computer_use_request(
                    mcp, bundle_id, "click", screenshot_id=initial["screenshot_id"],
                    x=initial_target["x"], y=initial_target["y"],
                    background=True, full_resolution=True,
                )
                self.assertIsNone(error, f"Fixture click failed: {error!r}")
                self.assertIs(clicked.get("event_posted"), True)
                self.assertEqual(clicked.get("delivered"), "unknown")
                self.assertIs(clicked.get("verified"), False)
                fixture.assert_reported_foreground_unchanged(clicked, "Delayed-Enter fixture click")
                click_target = fixture.assert_computer_use_frame(
                    fixture_executable, app, suffix, clicked, click_image,
                    fixture_pid=fixture_pid,
                )
                self.assertTrue(click_target["clicked"])
                self.assertFalse(click_target["enter_visible"])
                fixture.wait_fixture_receipt(
                    receipt_path, mouse_down=1, mouse_up=1, clicks=1,
                    text="", enters=0, focused=True, mcp=mcp,
                    bundle_id=bundle_id, expected_pid=fixture_pid,
                )

                safe_text = "Delayed-Enter-fixture-OK"
                typed, type_image, error = fixture.computer_use_request(
                    mcp, bundle_id, "type", screenshot_id=clicked["screenshot_id"],
                    text=safe_text, background=True, full_resolution=True,
                )
                self.assertIsNone(error, f"Fixture text input failed: {error!r}")
                self.assertIs(typed.get("event_posted"), True)
                self.assertEqual(typed.get("delivered"), "unknown")
                self.assertIs(typed.get("verified"), False)
                fixture.assert_reported_foreground_unchanged(typed, "Delayed-Enter fixture text")
                type_target = fixture.assert_computer_use_frame(
                    fixture_executable, app, suffix, typed, type_image,
                    fixture_pid=fixture_pid,
                )
                self.assertTrue(type_target["clicked"])
                self.assertTrue(type_target["text_visible"])
                self.assertFalse(type_target["enter_visible"])
                fixture.wait_fixture_receipt(
                    receipt_path, mouse_down=1, mouse_up=1, clicks=1,
                    text=safe_text, enters=0, focused=True, mcp=mcp,
                    bundle_id=bundle_id, expected_pid=fixture_pid,
                )

                enter_request_index = len(mcp.tool_requests)
                entered, enter_image, error = fixture.computer_use_request(
                    mcp, bundle_id, "key", screenshot_id=typed["screenshot_id"],
                    key="enter", background=True, full_resolution=True,
                )
                self.assertIsNone(error, f"Fixture Enter failed: {error!r}")
                self.assertIs(entered.get("event_posted"), True)
                self.assertEqual(entered.get("delivered"), "unknown")
                self.assertIs(entered.get("verified"), False)
                fixture.assert_reported_foreground_unchanged(entered, "Delayed-Enter fixture Enter")
                returned_target = fixture.assert_computer_use_frame(
                    fixture_executable, app, suffix, entered, enter_image,
                    fixture_pid=fixture_pid,
                )
                self.assertTrue(returned_target["clicked"])
                self.assertTrue(returned_target["text_visible"])
                self.assertFalse(
                    returned_target["enter_visible"],
                    "The posted-but-unknown result must arrive before the fixture renders its Enter badge",
                )
                self.assertNotEqual(entered.get("screenshot_id"), typed.get("screenshot_id"))

                received = fixture.wait_fixture_receipt(
                    receipt_path, mouse_down=1, mouse_up=1, clicks=1,
                    text=safe_text, enters=1, focused=True, mcp=mcp,
                    bundle_id=bundle_id, expected_pid=fixture_pid, settle=0.1,
                )
                self.assertEqual(received.get("enter_count"), 1)
                fixture.progress("posted Enter returned delivered=unknown with one receiver event; visual badge is still delayed")

                seen_ids = {entered["screenshot_id"]}
                visual_states = [False]
                deadline = time.monotonic() + OBSERVATION_TIMEOUT_SECONDS
                while time.monotonic() < deadline:
                    time.sleep(POLL_INTERVAL_SECONDS)
                    observed, observed_image, error = fixture.computer_use_request(
                        mcp, bundle_id, "screenshot", background=True, full_resolution=True,
                    )
                    self.assertIsNone(error, f"Read-only fixture observation failed: {error!r}")
                    self.assertNotIn(observed.get("screenshot_id"), seen_ids,
                                     "Each observation must return a fresh screenshot authorization")
                    seen_ids.add(observed["screenshot_id"])
                    fixture.assert_reported_foreground_unchanged(observed, "Delayed-Enter observation")
                    target = fixture.assert_computer_use_frame(
                        fixture_executable, app, suffix, observed, observed_image,
                        fixture_pid=fixture_pid,
                    )
                    self.assertTrue(target["clicked"])
                    self.assertTrue(target["text_visible"])
                    visual_states.append(bool(target["enter_visible"]))
                    try:
                        latest_receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
                    except (OSError, json.JSONDecodeError) as receipt_error:
                        self.fail(f"Could not read the fixture's private receipt: {receipt_error}")
                    self.assertIs(type(latest_receipt.get("enter_count")), int)
                    self.assertEqual(latest_receipt.get("enter_count"), 1,
                                     "The receiver must keep exactly one Enter throughout observation")
                    if target["enter_visible"]:
                        break
                self.assertTrue(visual_states[-1], "The bounded screenshot loop never observed the delayed Enter badge")
                self.assertGreaterEqual(len(visual_states), 3,
                                        "At least one screenshot-only observation should precede the visible result")
                self.assertIn(False, visual_states[1:-1],
                              "The client loop must observe a still-pending frame before the visible result")

                # The actual post-unknown client loop must not send any second effect.
                requests_after_enter = mcp.tool_requests[enter_request_index:]
                actions_after_enter = [arguments.get("action") for name, arguments in requests_after_enter
                                       if name == "mac_computer_use"]
                self.assertTrue(actions_after_enter, "The real Enter request was not recorded")
                self.assertEqual(actions_after_enter[0], "key")
                self.assertEqual(actions_after_enter[1:], ["screenshot"] * (len(actions_after_enter) - 1))
                self.assertEqual(len(actions_after_enter), len(requests_after_enter),
                                 "Every MCP call after the unknown result must be a computer-use screenshot")
                final_receipt = fixture.wait_fixture_receipt(
                    receipt_path, mouse_down=1, mouse_up=1, clicks=1,
                    text=safe_text, enters=1, focused=True, mcp=mcp,
                    bundle_id=bundle_id, expected_pid=fixture_pid,
                )
                self.assertEqual(final_receipt.get("enter_count"), 1)
                fixture.assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
                fixture.progress(
                    f"PASS: observed delayed Enter with {len(actions_after_enter) - 1} screenshot-only reads; receiver Enter count remained 1"
                )
            finally:
                if launch_attempted:
                    stop_path.write_text("stop\n", encoding="utf-8")
                    deadline = time.monotonic() + 8
                    running = []
                    while time.monotonic() < deadline:
                        if mcp is not None:
                            try:
                                running = [
                                    item for item in fixture.require_success(mcp, "mac_list_apps", {}).get("apps", [])
                                    if item.get("bundle_id") == bundle_id
                                    and (fixture_pid is None or item.get("pid") == fixture_pid)
                                ]
                            except Exception:
                                running = []
                        if not running:
                            break
                        time.sleep(0.25)
                    for item in running:
                        pid = item.get("pid")
                        if isinstance(pid, int):
                            try:
                                os.kill(pid, signal.SIGTERM)
                            except ProcessLookupError:
                                pass
                if registered:
                    result = subprocess.run(
                        [str(fixture.LSREGISTER), "-u", str(app)],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
                    )
                    if result.returncode != 0:
                        raise RuntimeError("Could not unregister the temporary delayed-Enter fixture app")


if __name__ == "__main__":
    unittest.main(verbosity=2)
