"""Offline safety and parsing checks for the opt-in real-app harness."""

from __future__ import annotations

import base64
import contextlib
import io
import json
import math
import re
import sys
import unittest
from argparse import Namespace
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_app_compatibility as harness  # noqa: E402


class VisualRunStub:
    def __init__(self, initial_state: str, *, caret_pixel_change_visible: bool = True,
                 selection_visible: bool = True, window_mode: str = "single",
                 screenshot_front_app: str = "ChatGPT", app_name: str = "wechat",
                 accessibility: bool = True,
                 cursor_moves_after_screenshot: bool = False,
                 computer_use_click_posted: bool = True,
                 click_method: str | None = None,
                 wait_after_ms: int | None = None,
                 focus_position: str = "click",
                 placeholder_hidden_after_click: bool = False,
                 diagnose_focus: bool = False,
                 focus_diagnostic_pattern: str = "none",
                 cursor_moves_on_followup: bool = False,
                 host_state_change_on_followup: str | None = None,
                 followup_surface_mismatch: str | None = None,
                 followup_capture_outcome: str = "success",
                 clock=None,
                 followup_capture_delay: float = 0) -> None:
        self.initial_state = initial_state
        self.app_name = app_name
        self.accessibility = accessibility
        self.cursor_moves_after_screenshot = cursor_moves_after_screenshot
        self.cursor_display = {"x": 5, "y": 7}
        self.frontmost_bundle_id = "com.openai.codex"
        self.screen_locked = False
        self.curtain_state = "off"
        self.bundle_id = harness.APPS[app_name]["bundle_id"]
        self.caret_pixel_change_visible = caret_pixel_change_visible
        self.selection_visible = selection_visible
        self.window_mode = window_mode
        self.screenshot_front_app = screenshot_front_app
        self.computer_use_click_posted = computer_use_click_posted
        self.click_method = click_method
        self.wait_after_ms = wait_after_ms
        self.focus_position = focus_position
        self.placeholder_hidden_after_click = placeholder_hidden_after_click
        self.diagnose_focus = diagnose_focus
        self.focus_diagnostic_pattern = focus_diagnostic_pattern
        self.cursor_moves_on_followup = cursor_moves_on_followup
        self.host_state_change_on_followup = host_state_change_on_followup
        self.followup_surface_mismatch = followup_surface_mismatch
        self.followup_capture_outcome = followup_capture_outcome
        self.clock = clock
        self.followup_capture_delay = followup_capture_delay
        self.calls: list[tuple[str, dict]] = []
        self.frame_number = 0
        self.screenshot_attempts = 0
        self.latest_screenshot_id: str | None = None
        self.capture_method = "screen_capture_kit"
        self.last_error_details: dict | None = None
        self.pinned_window_id: int | None = None
        self.marker: str | None = None
        self.fallback_ocr_calls = 0
        self.fallback_ocr_inputs: list[bytes] = []

    def request(self, _method: str, _params: dict) -> dict:
        return {}

    def notify(self, _method: str, _params: dict | None = None) -> None:
        return None

    def close(self) -> None:
        return None

    def call(self, name: str, arguments: dict, timeout: float = 40):
        self.last_error_details = None
        self.calls.append((name, arguments))
        if name == "mac_status":
            return ({
                "frontmost_app": "ChatGPT", "frontmost_bundle_id": self.frontmost_bundle_id,
                "screen_locked": self.screen_locked, "accessibility": self.accessibility,
                "curtain_state": self.curtain_state,
                "cursor_display": dict(self.cursor_display),
            }, None, [])
        if name == "mac_list_apps":
            return ({"apps": [{"bundle_id": self.bundle_id}]}, None, [])
        if name != "mac_computer_use":
            raise AssertionError(f"unexpected tool call: {name}")

        action = arguments["action"]
        if action == "screenshot":
            self.screenshot_attempts += 1
            if self.window_mode == "ambiguous" and self.screenshot_attempts == 1:
                self.last_error_details = {
                    "code": "APP_AMBIGUOUS", "candidates_truncated": False,
                    "candidates": [
                        {"window_id": 55, "bounds": {"x": 20, "y": 30, "width": 500, "height": 400},
                         "title": "Photos — private chat"},
                        {"window_id": 66, "bounds": {"x": 40, "y": 50, "width": 600, "height": 420},
                         "title": "Videos — private chat"},
                    ],
                }
                return None, "APP_AMBIGUOUS", []
            if "screenshot_id" in arguments:
                raise AssertionError("initial screenshot must not reuse a prior ID")
            if "window_id" in arguments:
                self.pinned_window_id = arguments["window_id"]
            elif self.pinned_window_id is None:
                self.pinned_window_id = 55
            if self.diagnose_focus and self.screenshot_attempts > 1:
                if arguments.get("pid") != 1234 or arguments.get("window_id") != self.pinned_window_id:
                    raise AssertionError("focus samples must pin the click PID and window ID")
                if self.clock is not None and self.followup_capture_delay:
                    self.clock.advance(self.followup_capture_delay)
                if self.cursor_moves_on_followup:
                    self.cursor_display = {"x": 6, "y": 7}
                if self.host_state_change_on_followup == "foreground":
                    self.frontmost_bundle_id = self.bundle_id
                elif self.host_state_change_on_followup == "locked":
                    self.screen_locked = True
                elif self.host_state_change_on_followup == "curtain":
                    self.curtain_state = "on"
                if self.followup_capture_outcome != "success":
                    self.frame_number += 1
                    self.latest_screenshot_id = f"maybe-captured-{self.frame_number}"
                    if self.followup_capture_outcome == "missing_metadata":
                        return None, None, []
                    error = ("mcp_timeout" if self.followup_capture_outcome == "mcp_timeout"
                             else "ACTION_UNSUPPORTED")
                    return None, error, []
        else:
            if arguments.get("screenshot_id") != self.latest_screenshot_id:
                raise AssertionError("input must use the immediately preceding screenshot ID")
            if arguments.get("window_id") != self.pinned_window_id:
                raise AssertionError("input must keep the observed window ID pinned")
            if action == "click" and arguments.get("method") != self.click_method:
                raise AssertionError("both visual clicks must use the selected method in the computer-use session")
            if action == "click" and arguments.get("wait_after_ms") != self.wait_after_ms:
                raise AssertionError("both visual clicks must use the selected bounded wait")
            if action != "click" and "method" in arguments:
                raise AssertionError("the click method must not alter typing or key actions")
            if action != "click" and "wait_after_ms" in arguments:
                raise AssertionError("wait_after_ms is only valid on click actions")
            if action == "type":
                self.marker = arguments["text"]
            if action == "key" and arguments.get("key", "").casefold() == "enter":
                raise AssertionError("Enter must never be sent")

        self.frame_number += 1
        self.latest_screenshot_id = f"fresh-shot-{self.frame_number}"
        metadata = {
            "bundle_id": self.bundle_id, "pid": 1234, "window_id": self.pinned_window_id,
            "mode": "background_window", "background": True, "full_resolution": True,
            "coordinate_space": "image_pixels_top_left", "width": 1000, "height": 800,
            "screenshot_id": self.latest_screenshot_id, "capture_method": self.capture_method,
            "window_frame": {"x": 20, "y": 30, "width": 500, "height": 400},
            "presentation_frame": {"x": 20, "y": 30, "width": 500, "height": 400},
            "foreground_app_before": self.screenshot_front_app,
            "foreground_app_after": self.screenshot_front_app, "foreground_changed": False,
            "keyboard_ready": action != "screenshot",
        }
        if self.diagnose_focus and self.screenshot_attempts > 1:
            if self.followup_surface_mismatch == "pid":
                metadata["pid"] = 4321
            elif self.followup_surface_mismatch == "window_id":
                metadata["window_id"] = self.pinned_window_id + 1
            elif self.followup_surface_mismatch == "size":
                metadata["width"] -= 1
            elif self.followup_surface_mismatch == "window_frame":
                metadata["window_frame"]["x"] += 1
            elif self.followup_surface_mismatch == "presentation_frame":
                metadata["presentation_frame"]["y"] += 1
            elif self.followup_surface_mismatch == "keyboard_ready":
                metadata["keyboard_ready"] = True
        if action != "screenshot":
            metadata.update({
                "event_posted": self.computer_use_click_posted if action == "click" else True,
                "verified": False,
            })
        elif self.cursor_moves_after_screenshot:
            self.cursor_display = {"x": 6, "y": 7}
        frame = f"visual-frame-{self.frame_number}".encode()
        image = {"type": "image", "data": base64.b64encode(frame).decode(), "mimeType": "image/png"}
        return metadata, None, [image]


class FakeVisualOCR:
    def __init__(self, stub: VisualRunStub) -> None:
        self.stub = stub

    def recognize(self, image_data: bytes):
        frame_number = int(image_data.decode().rsplit("-", 1)[1])
        placeholder_text = ("搜尋聊天和訊息" if self.stub.app_name == "line" else "Search")
        placeholder_width = 0.12 if self.stub.app_name == "line" else 0.07
        placeholder = {
            "text": placeholder_text, "confidence": 0.99,
            "x": 0.10, "y": 0.075, "width": placeholder_width, "height": 0.02,
        }
        query = {
            "text": "Existing query", "confidence": 0.99,
            "x": 0.10, "y": 0.075, "width": 0.11, "height": 0.02,
        }
        marker = {
            "text": self.stub.marker or "", "confidence": 0.99,
            "x": 0.11, "y": 0.075, "width": 0.09, "height": 0.02,
        }
        if self.stub.placeholder_hidden_after_click and frame_number == 2:
            observations = []
        elif self.stub.initial_state == "nonempty" and frame_number in (1, 2):
            observations = [query]
        elif self.stub.initial_state == "placeholder_and_query" and frame_number in (1, 2):
            observations = [placeholder, query]
        elif self.stub.initial_state == "split_placeholder" and frame_number in (1, 2):
            fragment = {**placeholder, "text": "搜尋聊天", "width": 0.075}
            observations = [placeholder, fragment]
        elif 3 <= frame_number <= 5:
            observations = [marker]
        else:
            observations = [placeholder]
        return 1000, 800, observations

    def recognize_wechat_search_fallback(self, image_data: bytes):
        self.stub.fallback_ocr_calls += 1
        self.stub.fallback_ocr_inputs.append(image_data)
        return 1000, 800, [[], []]

    def grayscale_crop(self, image_data: bytes, region: dict, surface: dict, *, timeout: float = 25):
        frame_number = int(image_data.decode().rsplit("-", 1)[1])
        left = math.floor(region["x"] * surface["width"])
        top = math.floor(region["y"] * surface["height"])
        width = math.ceil((region["x"] + region["width"]) * surface["width"]) - left
        height = math.ceil((region["y"] + region["height"]) * surface["height"]) - top
        pixels = bytearray([190] * (width * height))

        def add_caret(x: float, y: float) -> None:
            column = round(x * surface["width"]) - left
            row = round(y * surface["height"]) - top
            for sample_row in range(max(0, row - 7), min(height, row + 8)):
                pixels[sample_row * width + column] = 30

        placeholder_width = 0.12 if self.stub.app_name == "line" else 0.07
        placeholder_x, placeholder_y = 0.10 + placeholder_width + 0.005, 0.085
        marker_x, marker_y = 0.155, 0.085
        if self.stub.caret_pixel_change_visible and frame_number == 2:
            if self.stub.focus_position == "anchor_leading":
                add_caret(0.10, placeholder_y)
            elif self.stub.focus_position == "anchor_trailing":
                add_caret(0.10 + placeholder_width, placeholder_y)
            else:
                add_caret(placeholder_x, placeholder_y)
        pattern = self.stub.focus_diagnostic_pattern
        if frame_number >= 3 and pattern == "alternating" and (frame_number - 3) % 2 == 0:
            add_caret(placeholder_x, placeholder_y)
        elif frame_number >= 3 and pattern == "steady":
            add_caret(placeholder_x, placeholder_y)
        elif frame_number >= 3 and pattern == "changing_text":
            text_x = round(0.225 * surface["width"]) - left
            text_y = round(placeholder_y * surface["height"]) - top
            for row in range(max(0, text_y - 5), min(height, text_y + 6)):
                for column in range(max(0, text_x - 2), min(width, text_x + 3)):
                    pixels[row * width + column] = 65 if frame_number % 2 else 115
        if self.stub.caret_pixel_change_visible and frame_number == 4:
            add_caret(marker_x, marker_y)
        if self.stub.selection_visible and frame_number == 5 and not self.stub.diagnose_focus:
            x0 = math.floor(0.11 * surface["width"]) - left
            y0 = math.floor(0.075 * surface["height"]) - top
            x1 = math.ceil(0.20 * surface["width"]) - left
            y1 = math.ceil(0.095 * surface["height"]) - top
            for row in range(max(0, y0), min(height, y1)):
                for column in range(max(0, x0), min(width, x1)):
                    pixels[row * width + column] = 80
        return width, height, bytes(pixels)

    def close(self) -> None:
        return None


class FakeClock:
    def __init__(self) -> None:
        self.now = 0.0
        self.sleeps: list[float] = []

    def monotonic(self) -> float:
        return self.now

    def sleep(self, duration: float) -> None:
        self.sleeps.append(duration)
        self.now += duration

    def advance(self, duration: float) -> None:
        self.now += duration


class VisualAXRunStub:
    APP_DETAILS = {
        "line": ("jp.naver.line.mac", "搜尋聊天和訊息", "AXTextField", (2130, 1532)),
        "wechat": ("com.tencent.xinWeChat", "Search", "AXTextArea", (2582, 1280)),
    }

    def __init__(self, app: str, *, initial_value: str = "", focus_matches: bool = True,
                 type_mode: str = "success", focus_changes_after_first: bool = False) -> None:
        self.app = app
        self.bundle_id, self.label, self.role, self.size = self.APP_DETAILS[app]
        self.initial_value = initial_value
        self.value = initial_value
        self.focus_matches = focus_matches
        self.focus_changes_after_first = focus_changes_after_first
        self.focus_reads = 0
        self.type_mode = type_mode
        self.calls: list[tuple[str, dict]] = []
        self.screenshot_number = 0
        self.latest_screenshot_id: str | None = None
        self.marker: str | None = None

    def request(self, _method: str, _params: dict) -> dict:
        return {}

    def notify(self, _method: str, _params: dict | None = None) -> None:
        return None

    def close(self) -> None:
        return None

    def call(self, name: str, arguments: dict, timeout: float = 40):
        self.calls.append((name, arguments))
        if name == "mac_status":
            return ({
                "frontmost_app": "ChatGPT", "frontmost_bundle_id": "com.openai.codex",
                "screen_locked": False, "curtain_state": "off", "accessibility": True,
                "cursor_display": {"x": 5, "y": 7},
            }, None, [])
        if name == "mac_list_apps":
            return ({"apps": [{"bundle_id": self.bundle_id}]}, None, [])
        if name == "mac_window":
            return ({"complete": True, "windows": [{
                "bundle_id": self.bundle_id, "main": True, "minimized": False,
                "ref": "main-ref", "window_id": 71,
            }]}, None, [])
        if name == "mac_screenshot":
            if arguments.get("window") != "main-ref" or arguments.get("app") != self.bundle_id:
                raise AssertionError("screenshot must target the selected app main window")
            self.screenshot_number += 1
            self.latest_screenshot_id = f"visual-ax-shot-{self.screenshot_number}"
            width, height = self.size
            metadata = {
                "width": width, "height": height, "full_resolution": True,
                "screenshot_id": self.latest_screenshot_id, "display": None, "display_id": None,
                "coordinate_space": "window", "background": True, "window": "main-ref",
                "window_id": 71, "window_frame": {"x": 20, "y": 30, "width": 700, "height": 600},
                "capture_method": "screen_capture_kit", "front_app": "ChatGPT",
                "changed_during_capture": False,
            }
            image = {"type": "image", "data": base64.b64encode(
                f"visual-ax-frame-{self.screenshot_number}".encode()).decode(), "mimeType": "image/png"}
            return metadata, None, [image]
        if name == "mac_find":
            if arguments.get("root") != "main-ref" or arguments.get("role") != self.role:
                raise AssertionError("AX search must be scoped to the verified main window and role")
            return ({"complete": True, "stopped_by": None, "matches": [{
                "role": self.role, "title": self.label, "ref": "search-ref",
            }]}, None, [])
        if name == "mac_ui_tree":
            root = arguments.get("root")
            if root == "main-ref":
                self.focus_reads += 1
                focus_matches = (self.focus_matches and not (
                    self.focus_changes_after_first and self.focus_reads > 1))
                focused_label = self.label if focus_matches else "Unrelated field"
                return ({"complete": True, "root": "main-ref", "tree": {
                             "role": "AXWindow", "ref": "main-ref",
                             "children": [{"role": self.role, "title": self.label,
                                           "ref": "search-ref", "value": self.value}],
                         },
                         "focused": {"role": self.role, "title": focused_label,
                                     "ref": "search-ref"}}, None, [])
            if root != "search-ref":
                raise AssertionError("targeted AX read must use the exact search field ref")
            return ({"complete": True, "root": root, "tree": {
                "role": self.role, "title": self.label, "ref": root, "value": self.value,
            }}, None, [])
        if name == "mac_mouse":
            if (arguments.get("method") != "sky_click" or arguments.get("background") is not True
                    or arguments.get("screenshot_id") != self.latest_screenshot_id):
                raise AssertionError("click must be screenshot-bound and use sky_click in background")
            return ({"method": "sky_click", "event_posted": True, "verified": False,
                     "foreground_app_before": "ChatGPT", "foreground_app_after": "ChatGPT",
                     "foreground_changed": False}, None, [])
        if name == "mac_type_text":
            if (arguments.get("background") is not True
                    or arguments.get("screenshot_id") != self.latest_screenshot_id):
                raise AssertionError("typing must consume the fresh screenshot after the click")
            self.marker = arguments["text"]
            if self.type_mode == "success":
                self.value = self.marker
            elif self.type_mode == "partial":
                self.value = self.marker[:3]
            return ({"key_method": "windowed", "event_posted": True, "verified": False,
                     "foreground_app_before": "ChatGPT", "foreground_app_after": "ChatGPT",
                     "foreground_changed": False}, None, [])
        if name == "mac_ax_action":
            if (arguments.get("action") != "set_value" or arguments.get("ref") != "search-ref"
                    or self.value != self.marker):
                raise AssertionError("AX cleanup may clear only the exact marker on the target ref")
            self.value = arguments["value"]
            return ({"foreground_changed": False}, None, [])
        raise AssertionError(f"unexpected tool call: {name}")


class FakeVisualAXOCR:
    def __init__(self, stub: VisualAXRunStub, *, sort_arrow: bool = False) -> None:
        self.stub = stub
        self.sort_arrow = sort_arrow

    def recognize(self, image_data: bytes):
        observations = [{
            "text": self.stub.label, "confidence": 0.99,
            "x": 0.10, "y": 0.075, "width": 0.10, "height": 0.02,
        }]
        if self.sort_arrow:
            observations.append({
                "text": "v", "confidence": 0.93,
                "x": 0.28, "y": 0.075, "width": 0.015, "height": 0.02,
            })
        return self.stub.size[0], self.stub.size[1], observations

    def close(self) -> None:
        return None


class AppCompatibilityContractTests(unittest.TestCase):
    def test_grayscale_crop_accepts_a_bounded_timeout_and_sanitizes_timeout_error(self) -> None:
        engine = harness.LocalVisionOCR.__new__(harness.LocalVisionOCR)
        engine.executable = Path("/private/tmp/unused-visual-ocr")
        region = {"x": 0.125, "y": 0.125, "width": 0.25, "height": 0.25}
        surface = {"width": 100, "height": 80}
        completed = SimpleNamespace(returncode=0, stdout=bytes(26 * 20), stderr=b"")
        with patch.object(harness.subprocess, "run", return_value=completed) as run:
            self.assertEqual(engine.grayscale_crop(b"synthetic", region, surface, timeout=0.4),
                             (26, 20, bytes(26 * 20)))
        self.assertEqual(run.call_args.kwargs["timeout"], 0.4)
        with patch.object(harness.subprocess, "run", return_value=completed) as run:
            engine.grayscale_crop(b"synthetic", region, surface)
        self.assertEqual(run.call_args.kwargs["timeout"], 25)

        def timeout(*_args, **kwargs):
            raise harness.subprocess.TimeoutExpired("gray-crop", kwargs["timeout"])

        with patch.object(harness.subprocess, "run", side_effect=timeout):
            with self.assertRaisesRegex(harness.VisualRouteError, "local_visual_crop_timeout"):
                engine.grayscale_crop(b"synthetic", region, surface, timeout=0.4)

    def test_capture_method_exports_only_fixed_backend_names(self) -> None:
        for method in harness.SAFE_CAPTURE_METHODS:
            self.assertEqual(harness.safe_capture_method(method), method)
        for raw_value in ("private capture method", "computer_use", None, 7, [], {}):
            self.assertEqual(harness.safe_capture_method(raw_value), "unknown")

    def test_capture_method_allowlist_covers_computer_use_source_literals(self) -> None:
        source_path = Path(__file__).resolve().parents[1] / "Sources/MacControl/ComputerUseScreen.swift"
        source = source_path.read_text(encoding="utf-8")
        source_literals = set(re.findall(
            r'\b(?:selectedMethod|method)\s*=\s*"([a-z0-9_]+)"', source))
        self.assertEqual(source_literals, {
            "screen_capture_kit_window", "skylight_window_fallback",
            "screen_capture_kit_visible_desktop",
        })
        self.assertTrue(source_literals.issubset(harness.SAFE_CAPTURE_METHODS))

    def test_visual_failure_detail_accepts_only_fixed_safe_enums(self) -> None:
        self.assertEqual(harness.visual_failure_detail(
            "wechat_roi_first", "candidate_count_zero"), {
                "stage": "wechat_roi_first", "cause": "candidate_count_zero",
            })
        for stage, cause in (
            ("private chat title", "candidate_count_zero"),
            ("wechat_roi_first", "Search was found"),
            (["wechat_roi_first"], "candidate_count_zero"),
        ):
            self.assertIsNone(harness.visual_failure_detail(stage, cause))
        rejected = harness.VisualRouteError(
            "legacy_safe_reason",
            failure_detail={"stage": "private chat title", "cause": "private OCR text"},
        )
        self.assertEqual(str(rejected), "legacy_safe_reason")
        self.assertIsNone(rejected.failure_detail)

    def test_real_app_harness_is_opt_in_by_default(self) -> None:
        argv = ["compatibility.py", "wechat", "--window-state", "visible"]
        with (patch.object(harness.sys, "argv", argv),
              patch.dict("os.environ") as environment,
              patch.object(harness, "run", side_effect=AssertionError("real app route must not run")) as run,
              patch.object(harness, "MCPClient") as mcp_client,
              patch.object(harness, "LocalVisionOCR") as ocr,
              contextlib.redirect_stdout(io.StringIO()) as output):
            environment.pop("MACCONTROL_RUN_APP_COMPATIBILITY", None)
            self.assertEqual(harness.main(), 0)
        self.assertIn("SKIP", output.getvalue())
        self.assertIn("no real app was inspected", output.getvalue())
        run.assert_not_called()
        mcp_client.assert_not_called()
        ocr.assert_not_called()

        diagnostic_argv = [
            "compatibility.py", "wechat", "--route", "visual", "--window-state", "visible",
            "--baseline-pixels", "1000x800", "--diagnose-wechat-ocr",
        ]
        with (patch.object(harness.sys, "argv", diagnostic_argv),
              patch.dict("os.environ") as environment,
              patch.object(harness, "run", side_effect=AssertionError("real app route must stay opt-in")) as run,
              contextlib.redirect_stdout(io.StringIO()) as output):
            environment.pop("MACCONTROL_RUN_APP_COMPATIBILITY", None)
            self.assertEqual(harness.main(), 0)
        self.assertIn("SKIP", output.getvalue())
        run.assert_not_called()

    class MCPStub:
        def __init__(self, results: dict[str, dict]) -> None:
            self.results = results
            self.calls: list[tuple[str, dict]] = []

        def call(self, name: str, arguments: dict, timeout: float = 40):
            self.calls.append((name, arguments))
            result = self.results[name]
            return result, None, []

    def test_vision_ocr_helper_errors_are_classified_without_stderr_text(self) -> None:
        diagnostic = (
            b"sysctlbyname for kern.hv_vmm_present failed status -1 "
            b"visual_ocr_error:recognition_failed:VNErrorDomain:-18\n"
        )
        self.assertEqual(
            harness.LocalVisionOCR._helper_failure_reason(diagnostic),
            "local_vision_ocr_recognition_failed:VNErrorDomain:-18",
        )
        self.assertEqual(
            harness.LocalVisionOCR._helper_failure_reason(
                b"visual_ocr_error:recognition_failed:com.apple.Vision:8\n"),
            "local_vision_ocr_not_implemented",
        )
        self.assertEqual(
            harness.LocalVisionOCR._helper_failure_reason(
                b"visual_ocr_error:recognition_failed:VNErrorDomain:-18\n"),
            "local_vision_ocr_recognition_failed:VNErrorDomain:-18",
        )
        self.assertEqual(
            harness.LocalVisionOCR._helper_failure_reason(
                b"secret text visual_ocr_error:unknown_private_value\n"),
            "local_vision_ocr_helper_failed",
        )
        self.assertEqual(
            harness.LocalVisionOCR._helper_failure_reason(
                b"visual_ocr_error:invalid_observation\n"),
            "local_vision_ocr_result_invalid",
        )

    def test_vision_ocr_timeout_has_a_distinct_bounded_error(self) -> None:
        engine = harness.LocalVisionOCR.__new__(harness.LocalVisionOCR)
        engine.executable = Path("/private/tmp/unused-visual-ocr")

        def timeout_after_asserting_bound(*_args, **kwargs):
            self.assertEqual(kwargs["timeout"], 90)
            raise harness.subprocess.TimeoutExpired("ocr", 90)

        with patch.object(harness.subprocess, "run", side_effect=timeout_after_asserting_bound):
            with self.assertRaisesRegex(harness.VisualRouteError, "local_vision_ocr_timeout"):
                engine.recognize(b"synthetic")

    def test_wechat_fallback_ocr_has_a_shorter_single_process_timeout(self) -> None:
        engine = harness.LocalVisionOCR.__new__(harness.LocalVisionOCR)
        engine.executable = Path("/private/tmp/unused-visual-ocr")
        output = json.dumps({
            "image_width": 1000, "image_height": 800,
            "passes": [{"observations": []}, {"observations": []}],
        }).encode()
        completed = SimpleNamespace(returncode=0, stdout=output, stderr=b"")
        with patch.object(harness.subprocess, "run", return_value=completed) as run:
            self.assertEqual(engine.recognize_wechat_search_fallback(b"synthetic"),
                             (1000, 800, [[], []]))
        self.assertEqual(run.call_args.args[0][-1], "--wechat-search-fallback")
        self.assertEqual(run.call_args.kwargs["timeout"], 30)
        def timeout_after_asserting_bound(*_args, **kwargs):
            self.assertEqual(kwargs["timeout"], 30)
            raise harness.subprocess.TimeoutExpired("wechat-ocr", 30)

        with patch.object(harness.subprocess, "run", side_effect=timeout_after_asserting_bound):
            with self.assertRaisesRegex(harness.VisualRouteError,
                                        "local_vision_ocr_fallback_timeout"):
                engine.recognize_wechat_search_fallback(b"synthetic")
        malformed = SimpleNamespace(returncode=0, stdout=json.dumps({
            "image_width": 1000, "image_height": 800, "passes": [{"observations": []}],
        }).encode(), stderr=b"")
        with patch.object(harness.subprocess, "run", return_value=malformed):
            with self.assertRaisesRegex(harness.VisualRouteError, "local_vision_ocr_result_invalid"):
                engine.recognize_wechat_search_fallback(b"synthetic")

    def test_wechat_fallback_vision_request_is_english_only_and_roi_scoped(self) -> None:
        source = (Path(__file__).resolve().parent / "fixtures" / "VisualOCR.swift").read_text()
        fallback = source.split("private static func wechatSearchFallback", 1)[1].split(
            "private static func wechatSearchDiagnostic", 1)[0]
        recognizer = source.split("private static func recognizedTextRegions", 1)[1].split(
            "private static func imageQualityDiagnostic", 1)[0]
        self.assertIn('languages: ["en-US"]', fallback)
        self.assertIn("usesLanguageCorrection: false", fallback)
        self.assertIn("automaticallyDetectsLanguage: false", fallback)
        self.assertEqual(fallback.count("CGRect(x:"), 2)
        self.assertIn("CGRect(x: 0, y: 0.45, width: 0.76, height: 0.55)", fallback)
        self.assertIn("CGRect(x: 0, y: 0.48, width: 0.72, height: 0.52)", fallback)
        self.assertIn("request.recognitionLanguages = languages", recognizer)
        self.assertIn("request.usesLanguageCorrection = usesLanguageCorrection", recognizer)
        self.assertIn("request.automaticallyDetectsLanguage = automaticallyDetectsLanguage", recognizer)
        self.assertIn("VNImageRectForNormalizedRectUsingRegionOfInterest", recognizer)
        self.assertNotIn("mac_ax_action", fallback)

    def test_wechat_diagnostic_uses_two_rois_and_formal_exact_gates(self) -> None:
        source = (Path(__file__).resolve().parent / "fixtures" / "VisualOCR.swift").read_text()
        diagnostic = source.split("private static func wechatSearchDiagnostic", 1)[1].split(
            "private static func recognizedTextRegions", 1)[0]
        recognizer = source.split("private static func recognizedTextRegions", 1)[1].split(
            "private static func imageQualityDiagnostic", 1)[0]
        self.assertIn("fullFrame: OCRPass", source)
        self.assertIn('languages: ["zh-Hant", "en-US"]', diagnostic)
        self.assertEqual(diagnostic.count('languages: ["en-US"]'), 2)
        self.assertEqual(diagnostic.count("CGRect(x:"), 2)
        self.assertEqual(harness.VISUAL_LABEL_MIN_CONFIDENCE, 0.82)
        self.assertEqual(harness.APPS["wechat"]["labels"], ("Search",))
        self.assertNotEqual(harness.normalize_visual_text("Search chat"),
                            harness.normalize_visual_text("Search"))
        self.assertIn("Double(observationRect.minX)", recognizer)
        self.assertIn("Double(1 - observationRect.maxY)", recognizer)
        self.assertIn("VNImageRectForNormalizedRectUsingRegionOfInterest", recognizer)
        summary = harness.summarize_wechat_diagnostic_observations([{
            "text": "Search", "confidence": 0.82,
            "x": 0.10, "y": 0.075, "width": 0.07, "height": 0.02,
        }], harness.APPS["wechat"]["labels"])
        self.assertEqual(summary["exact_search_candidate_status"], "one")
        self.assertEqual(summary["confidence_status"], "meets_threshold")
        self.assertNotIn("mac_ax_action", diagnostic)

    def test_real_app_search_labels_are_specific(self) -> None:
        self.assertIn("搜尋聊天和訊息", harness.APPS["line"]["labels"])
        self.assertEqual(harness.APPS["wechat"]["labels"], ("Search",))
        self.assertEqual(harness.APPS["line"]["role"], "AXTextField")
        self.assertEqual(harness.APPS["wechat"]["role"], "AXTextArea")

    def test_main_window_must_be_complete_unique_and_not_minimized(self) -> None:
        window = {"bundle_id": "jp.naver.line.mac", "main": True, "minimized": False, "ref": "main-ref"}
        selected, status = harness.select_main_window({"complete": True, "windows": [window]}, window["bundle_id"])
        self.assertEqual(status, "verified")
        self.assertEqual(selected["ref"], "main-ref")
        selected, status = harness.select_main_window({"complete": False, "windows": [window]}, window["bundle_id"])
        self.assertIsNone(selected)
        self.assertEqual(status, "partial")
        selected, status = harness.select_main_window({"complete": True, "windows": [window, window]}, window["bundle_id"])
        self.assertIsNone(selected)
        self.assertEqual(status, "ambiguous")
        selected, status = harness.select_main_window({"complete": True, "windows": [window]}, "com.tencent.xinWeChat")
        self.assertIsNone(selected)
        self.assertEqual(status, "absent")

    def test_complete_exact_search_and_targeted_read_verify_wechat_field(self) -> None:
        label = "Search"
        stub = self.MCPStub({
            "mac_find": {"complete": True, "stopped_by": None, "matches": [
                {"role": "AXTextArea", "title": label, "ref": "search-ref"},
            ]},
            "mac_ui_tree": {"complete": True, "tree": {
                "role": "AXTextArea", "title": label, "ref": "search-ref", "value": "",
            }},
        })
        result = harness.resolve_search_field(stub, "com.tencent.xinWeChat", "main-ref", (label,), "AXTextArea")
        self.assertEqual(result["status"], "verified")
        self.assertEqual(result["field"], {"ref": "search-ref", "role": "AXTextArea", "value": ""})
        self.assertEqual([name for name, _ in stub.calls], ["mac_find", "mac_ui_tree"])
        self.assertEqual(stub.calls[0][1]["root"], "main-ref")
        self.assertEqual(stub.calls[0][1]["role"], "AXTextArea")

    def test_incomplete_exact_match_is_partial_and_never_authorizes_input(self) -> None:
        label = "搜尋聊天和訊息"
        stub = self.MCPStub({
            "mac_find": {"complete": False, "stopped_by": "read_error", "matches": [
                {"role": "AXTextField", "title": label, "ref": "line-search-ref"},
            ]},
            "mac_ui_tree": {"complete": True, "tree": {
                "role": "AXTextField", "title": label, "ref": "line-search-ref", "value": "",
            }},
        })
        result = harness.resolve_search_field(stub, "jp.naver.line.mac", "line-main-ref", (label,), "AXTextField")
        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["reason"], "search_incomplete_unique_identity_unproven")
        self.assertTrue(result["targeted_read_verified"])
        self.assertEqual([name for name, _ in stub.calls], ["mac_find", "mac_ui_tree"])

    def test_incomplete_search_without_positive_match_is_not_absence(self) -> None:
        state, candidate, count = harness.classify_search_result(
            {"complete": False, "stopped_by": "read_error", "matches": []}, "Search")
        self.assertEqual((state, candidate, count), ("partial_no_match", None, 0))
        stub = self.MCPStub({"mac_find": {
            "complete": False, "stopped_by": "read_error", "matches": [],
        }})
        result = harness.resolve_search_field(stub, "com.tencent.xinWeChat", "main-ref", ("Search",), "AXTextArea")
        self.assertEqual(result["status"], "partial")
        self.assertEqual(result["reason"], "search_incomplete_no_positive_match")
        self.assertEqual([name for name, _ in stub.calls], ["mac_find"])

    def test_malformed_search_result_is_not_absence(self) -> None:
        state, candidate, count = harness.classify_search_result({"complete": True}, "Search")
        self.assertEqual((state, candidate, count), ("invalid", None, 0))

    def test_role_scoped_search_does_not_count_other_text_roles(self) -> None:
        state, candidate, count = harness.classify_search_result({
            "complete": True,
            "matches": [
                {"role": "AXTextField", "title": "Search", "ref": "search-one"},
                {"role": "AXTextArea", "title": "Search", "ref": "search-two"},
            ],
        }, "Search", "AXTextArea")
        self.assertEqual((state, candidate, count), (
            "unique", {"role": "AXTextArea", "title": "Search", "ref": "search-two"}, 1,
        ))

    def test_multiple_exact_matches_with_expected_role_are_ambiguous(self) -> None:
        state, candidate, count = harness.classify_search_result({
            "complete": True,
            "matches": [
                {"role": "AXTextArea", "title": "Search", "ref": "search-one"},
                {"role": "AXTextArea", "title": "Search", "ref": "search-two"},
            ],
        }, "Search", "AXTextArea")
        self.assertEqual((state, candidate, count), ("ambiguous", None, 2))

    def test_visual_empty_requires_positive_placeholder_and_only_ignores_covered_fragments(self) -> None:
        placeholder = {
            "text": "搜尋聊天和訊息", "confidence": 0.99,
            "x": 0.10, "y": 0.075, "width": 0.12, "height": 0.02,
        }
        field = harness.visual_field_region([placeholder], harness.APPS["line"]["labels"])
        self.assertTrue(harness.visual_field_is_empty([placeholder], field))
        self.assertTrue(harness.visual_placeholder_detected([placeholder], field))
        self.assertFalse(harness.visual_field_is_empty([], field))
        self.assertFalse(harness.visual_placeholder_detected([], field))

        fragment = {**placeholder, "text": "搜尋聊天", "width": 0.075}
        self.assertTrue(harness.visual_field_is_empty([placeholder, fragment], field))
        self.assertFalse(harness.visual_field_is_empty([fragment], field))
        other_text = {**placeholder, "text": "Existing query", "x": 0.24, "width": 0.10}
        self.assertFalse(harness.visual_field_is_empty([placeholder, other_text], field))
        self.assertTrue(harness.visual_placeholder_detected([placeholder, other_text], field))

    def test_focus_diagnostic_sweep_is_bounded_and_exports_geometry_only(self) -> None:
        placeholder = {
            "text": "搜尋聊天和訊息", "confidence": 0.99,
            "x": 0.10, "y": 0.075, "width": 0.12, "height": 0.02,
        }
        field = harness.visual_field_region([placeholder], harness.APPS["line"]["labels"])
        surface = {"width": 20_000, "height": 800}
        left, top, width, height = harness.crop_pixel_dimensions(field, surface)
        before = bytearray([190] * (width * height))
        after = bytearray(before)
        caret_column = round(placeholder["x"] * surface["width"]) - left
        caret_row = round((placeholder["y"] + placeholder["height"] / 2) * surface["height"]) - top
        for row in range(caret_row - 7, caret_row + 8):
            after[row * width + caret_column] = 30

        metrics = harness.visual_focus_diagnostic_metrics(
            (width, height, bytes(before)), (width, height, bytes(after)),
            field, surface, (0.25, 0.085))
        sweep = metrics["horizontal_sweep"]
        self.assertEqual(metrics["status"], "measured")
        self.assertEqual(metrics["pixel_delta_threshold"], 48)
        self.assertLessEqual(sweep["sampled_center_count"], 512)
        self.assertGreater(sweep["sample_stride_px"], 1)
        self.assertLessEqual(sweep["vertical_rows_scanned"], 511)
        self.assertGreater(sweep["strongest_vertical_run_px"], 0)
        self.assertLessEqual(len(sweep["top_vertical_runs"]), 3)
        self.assertLessEqual(sweep["sampled_centers_with_changes"], 512)
        self.assertTrue(any(abs(item["offset_from_anchor_leading_edge_px"]) <= 4
                            for item in sweep["top_vertical_runs"]))
        for item in sweep["top_vertical_runs"]:
            for value in item.values():
                if isinstance(value, int):
                    self.assertLessEqual(abs(value), 512)
        exported = json.dumps(metrics, ensure_ascii=False)
        self.assertNotIn("搜尋聊天和訊息", exported)
        self.assertNotIn("Search", exported)

    def test_capture_uses_markup_tool_and_exact_window_ref(self) -> None:
        class CaptureStub:
            def __init__(self) -> None:
                self.call_args = None

            def call(self, name: str, arguments: dict, timeout: float = 40):
                self.call_args = (name, arguments, timeout)
                return {}, None, []

        stub = CaptureStub()
        harness.capture(stub, "jp.naver.line.mac", "line-main-ref")
        self.assertEqual(stub.call_args[0], "mac_screenshot_markup")
        self.assertEqual(stub.call_args[1], {
            "app": "jp.naver.line.mac", "background": True, "window": "line-main-ref",
            "full_resolution": True, "ocr": True,
        })

    def test_visual_route_uses_fresh_screenshot_ids_and_refuses_existing_query(self) -> None:
        local_vision_ocr_type = harness.LocalVisionOCR

        def run_case(initial_state: str, *, app_name: str = "wechat",
                     caret_pixel_change_visible: bool = True,
                     mock_verified_focus: bool = False,
                     selection_visible: bool = True, window_mode: str = "single",
                     window_id: int | None = None, screenshot_front_app: str = "ChatGPT",
                     computer_use_click_posted: bool = True,
                     click_method: str | None = None,
                     wait_after_ms: int | None = None,
                     diagnose_focus: bool = False,
                     diagnose_wechat_ocr: bool = False,
                     focus_position: str = "click",
                     focus_diagnostic_pattern: str = "none",
                     cursor_moves_on_followup: bool = False,
                     host_state_change_on_followup: str | None = None,
                     followup_surface_mismatch: str | None = None,
                     followup_capture_outcome: str = "success",
                     clock: FakeClock | None = None,
                     followup_capture_delay: float = 0,
                     capture_method: object = "screen_capture_kit",
                     placeholder_hidden_after_click: bool = False,
                     region_override: dict | None = None,
                     ocr_factory=FakeVisualOCR):
            if diagnose_focus and clock is None:
                clock = FakeClock()
            stub = VisualRunStub(initial_state,
                                 caret_pixel_change_visible=caret_pixel_change_visible,
                                 selection_visible=selection_visible, window_mode=window_mode,
                                 screenshot_front_app=screenshot_front_app, app_name=app_name,
                                 computer_use_click_posted=computer_use_click_posted,
                                 click_method=click_method, wait_after_ms=wait_after_ms,
                                 focus_position=focus_position,
                                 placeholder_hidden_after_click=placeholder_hidden_after_click,
                                 diagnose_focus=diagnose_focus,
                                 focus_diagnostic_pattern=focus_diagnostic_pattern,
                                 cursor_moves_on_followup=cursor_moves_on_followup,
                                 host_state_change_on_followup=host_state_change_on_followup,
                                 followup_surface_mismatch=followup_surface_mismatch,
                                 followup_capture_outcome=followup_capture_outcome,
                                 clock=clock,
                                 followup_capture_delay=followup_capture_delay)
            stub.capture_method = capture_method
            args = Namespace(
                app=app_name, route="visual", window_state="visible", baseline_pixels=(1000, 800),
                app_version=None, mcp_server=str(Path(__file__).resolve()), output=None,
                window_id=window_id, click_method=click_method, wait_after_ms=wait_after_ms,
                diagnose_focus=diagnose_focus, diagnose_wechat_ocr=diagnose_wechat_ocr,
            )
            field_region_patch = contextlib.nullcontext()
            if region_override is not None:
                original_field_region = harness.visual_field_region

                def field_region_with_override(observations, labels):
                    field = original_field_region(observations, labels)
                    return {**field, "region": dict(region_override)}

                field_region_patch = patch.object(
                    harness, "visual_field_region", side_effect=field_region_with_override)
            clock_patch = contextlib.ExitStack()
            if clock is not None:
                clock_patch.enter_context(
                    patch.object(harness.time, "monotonic", side_effect=clock.monotonic))
                clock_patch.enter_context(patch.object(harness.time, "sleep", side_effect=clock.sleep))
            # Contract-only synthetic override: this stands in for a future independent,
            # trusted visual focus indicator so marker/readback/cleanup paths stay covered.
            # It does not prove focus in LINE/WeChat or count as a real-app validation.
            focus_proof_patch = (
                patch.object(harness, "classify_visual_focus_evidence", return_value="verified")
                if mock_verified_focus else contextlib.nullcontext())
            with (patch.object(harness, "exact_app_version", return_value="4.2.1"),
                  patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="26.0")),
                  patch.object(harness, "MCPClient", return_value=stub),
                  patch.object(harness, "LocalVisionOCR", side_effect=lambda: ocr_factory(stub)),
                  field_region_patch,
                  focus_proof_patch,
                  clock_patch):
                result, exit_status = harness.run(args)
            return result, exit_status, stub

        result, exit_status, stub = run_case("empty")
        self.assertEqual(exit_status, 1, result)
        self.assertEqual(result["overall"], "failed")
        self.assertEqual(result["search_field"]["status"], "verified_unique_visual_label")
        self.assertEqual(result["input_route"]["method"], "background_computer_use_visual")
        self.assertFalse(result["search_field"]["ax_field_lookup_used"])
        self.assertTrue(result["search_field"]["empty_before_input"])
        self.assertEqual(result["failure_reason"], "visual_focus_not_proven_by_caret_pixels")
        self.assertEqual(result["statuses"]["click"]["status"], "unverified")
        self.assertEqual(result["statuses"]["type"]["status"], "not_tested")
        self.assertEqual(result["capture"]["capture_method"], "screen_capture_kit")
        self.assertEqual(result["input_counts"]["click"], 1)
        self.assertEqual(result["input_counts"]["type"], 0)
        self.assertEqual(result["input_counts"]["select_all"], 0)
        self.assertEqual(result["input_counts"]["backspace"], 0)
        self.assertEqual(result["input_counts"]["enter"], 0)
        self.assertEqual(result["input_counts"]["send"], 0)
        actions = [args for name, args in stub.calls if name == "mac_computer_use"]
        self.assertEqual([item["action"] for item in actions], ["screenshot", "click"])
        self.assertTrue(all("wait_after_ms" not in item for item in actions))
        self.assertEqual(actions[1]["screenshot_id"], "fresh-shot-1")
        self.assertFalse({"mac_find", "mac_ui_tree", "mac_ax_action", "mac_window", "mac_screenshot_markup"}
                         & {name for name, _ in stub.calls})
        self.assertEqual(result["visual_evidence"]["click_method"], "computer_use_default")
        self.assertNotIn("focus_diagnostic", result["visual_evidence"])
        self.assertFalse(any(name == "mac_mouse" for name, _ in stub.calls))
        self.assertNotIn("Search", json.dumps(result))
        self.assertNotIn("visual-frame", json.dumps(result))
        self.assertTrue(result["visual_evidence"]["caret_pixel_delta_candidate"])
        self.assertFalse(result["visual_evidence"]["focus_proven"])
        self.assertEqual(result["visual_evidence"]["focus_proof_status"],
                         "caret_pixel_candidate_only")
        self.assertNotIn("focus_verified_before_type", result["visual_evidence"])
        self.assertIsNone(stub.marker)

        # Synthetic only: a test override simulates a future independent focus signal.
        # This retains success-path contract coverage without claiming app focus evidence.
        synthetic_success, synthetic_status, synthetic_stub = run_case(
            "empty", mock_verified_focus=True)
        self.assertEqual(synthetic_status, 0, synthetic_success)
        self.assertEqual(synthetic_success["overall"], "passed")
        self.assertEqual(synthetic_success["search_field"]["status"], "verified_unique_visual_label")
        self.assertTrue(synthetic_success["search_field"]["empty_before_input"])
        self.assertEqual(synthetic_success["statuses"]["cleanup"]["status"], "verified")
        self.assertTrue(synthetic_success["statuses"]["readback"]["original_query_restored"])
        self.assertEqual(synthetic_success["input_counts"]["click"], 2)
        self.assertEqual(synthetic_success["input_counts"]["type"], 1)
        self.assertEqual(synthetic_success["input_counts"]["select_all"], 1)
        self.assertEqual(synthetic_success["input_counts"]["backspace"], 1)
        self.assertEqual(synthetic_success["input_counts"]["enter"], 0)
        self.assertEqual(synthetic_success["input_counts"]["send"], 0)
        synthetic_actions = [args for name, args in synthetic_stub.calls
                            if name == "mac_computer_use"]
        self.assertEqual([item["action"] for item in synthetic_actions], [
            "screenshot", "click", "type", "click", "key", "key",
        ])
        self.assertTrue(all("wait_after_ms" not in item for item in synthetic_actions))
        input_screenshot_ids = [item["screenshot_id"] for item in synthetic_actions[1:]]
        self.assertEqual(len(input_screenshot_ids), 5)
        self.assertEqual(len(set(input_screenshot_ids)), 5)
        self.assertEqual([item.get("key") for item in synthetic_actions
                          if item["action"] == "key"], ["a", "backspace"])
        self.assertEqual(synthetic_actions[4]["modifiers"], ["cmd"])
        self.assertEqual([item["screenshot_id"] for item in synthetic_actions[1:]], [
            "fresh-shot-1", "fresh-shot-2", "fresh-shot-3", "fresh-shot-4", "fresh-shot-5",
        ])
        self.assertEqual(synthetic_success["visual_evidence"]["focus_proof_status"], "verified")
        self.assertTrue(synthetic_success["visual_evidence"]["cleanup_focus_proven"])
        self.assertTrue(synthetic_success["visual_evidence"]["marker_selection_verified_before_backspace"])
        self.assertNotIn(synthetic_stub.marker, json.dumps(synthetic_success))
        self.assertNotIn("Search", json.dumps(synthetic_success))
        self.assertNotIn("visual-frame", json.dumps(synthetic_success))

        class BoundaryMarkerOCR(FakeVisualOCR):
            def recognize(self, image_data: bytes):
                width, height, observations = super().recognize(image_data)
                frame_number = int(image_data.decode().rsplit("-", 1)[1])
                if 3 <= frame_number <= 5:
                    for observation in observations:
                        if observation["text"] == self.stub.marker:
                            observation.update({"x": 0.10, "y": 0.075,
                                                "width": 0.05, "height": 0.02})
                return width, height, observations

        cleanup_region = {"x": 0.14, "y": 0.06, "width": 0.10, "height": 0.04}
        outside_cleanup_point, outside_cleanup_status, outside_cleanup_stub = run_case(
            "empty", mock_verified_focus=True, region_override=cleanup_region,
            ocr_factory=BoundaryMarkerOCR)
        self.assertEqual(outside_cleanup_status, 1)
        self.assertEqual(outside_cleanup_point["failure_reason"],
                         "visual_focus_point_outside_search_region")
        self.assertTrue(outside_cleanup_point["manual_cleanup_required"])
        self.assertEqual(outside_cleanup_point["input_counts"]["click"], 1)
        outside_cleanup_actions = [args for name, args in outside_cleanup_stub.calls
                                   if name == "mac_computer_use"]
        self.assertEqual([item["action"] for item in outside_cleanup_actions],
                         ["screenshot", "click", "type"])
        cleanup_click = next(item for item in outside_cleanup_actions if item["action"] == "click")
        self.assertGreaterEqual(cleanup_click["x"], math.floor(cleanup_region["x"] * 1000))
        self.assertLess(cleanup_click["x"], math.ceil(
            (cleanup_region["x"] + cleanup_region["width"]) * 1000))
        self.assertGreaterEqual(cleanup_click["y"], math.floor(cleanup_region["y"] * 800))
        self.assertLess(cleanup_click["y"], math.ceil(
            (cleanup_region["y"] + cleanup_region["height"]) * 800))

        class FractionalBoundaryOCR(FakeVisualOCR):
            def recognize(self, image_data: bytes):
                width, height, observations = super().recognize(image_data)
                frame_number = int(image_data.decode().rsplit("-", 1)[1])
                if 3 <= frame_number <= 5:
                    for observation in observations:
                        if observation["text"] == self.stub.marker:
                            observation.update({"x": 0.13, "y": 0.075,
                                                "width": 0.02182, "height": 0.02})
                return width, height, observations

        fractional_region = {"x": 0.1409, "y": 0.06, "width": 0.10, "height": 0.04}
        fractional_cleanup, fractional_cleanup_status, fractional_cleanup_stub = run_case(
            "empty", mock_verified_focus=True, region_override=fractional_region,
            ocr_factory=FractionalBoundaryOCR)
        self.assertEqual(fractional_cleanup_status, 1)
        self.assertEqual(fractional_cleanup["failure_reason"],
                         "visual_focus_point_outside_search_region")
        self.assertTrue(fractional_cleanup["manual_cleanup_required"])
        self.assertEqual(fractional_cleanup["input_counts"]["click"], 1)
        fractional_cleanup_actions = [args for name, args in fractional_cleanup_stub.calls
                                      if name == "mac_computer_use"]
        self.assertEqual([item["action"] for item in fractional_cleanup_actions],
                         ["screenshot", "click", "type"])

        field = {"region": {"x": 0.14, "y": 0.05, "width": 0.10, "height": 0.10}}
        surface = {"width": 1000, "height": 800}
        outside_observations = {
            "left": {"x": 0.10, "y": 0.075, "width": 0.05, "height": 0.02},
            "right": {"x": 0.21, "y": 0.075, "width": 0.07, "height": 0.02},
            "top": {"x": 0.16, "y": 0.03, "width": 0.04, "height": 0.03},
            "bottom": {"x": 0.16, "y": 0.14, "width": 0.04, "height": 0.04},
        }
        for edge, bounds in outside_observations.items():
            with self.subTest(edge=edge), self.assertRaisesRegex(
                    harness.VisualRouteError, "visual_focus_point_outside_search_region"):
                harness.visual_focus_click_point(
                    {"text": "marker", "confidence": 0.99, **bounds},
                    field, surface, inside_text=True)

        legal = harness.visual_focus_click_point({
            "text": "marker", "confidence": 0.99,
            "x": 0.16, "y": 0.075, "width": 0.04, "height": 0.02,
        }, field, surface, inside_text=True)
        self.assertEqual(legal[:2], (180, 68))
        self.assertAlmostEqual(legal[2][0], 0.18)
        self.assertAlmostEqual(legal[2][1], 0.085)

        fractional_field = {
            "region": {"x": 0.1409, "y": 0.1009, "width": 0.10, "height": 0.10},
        }
        fractional_surface = {"width": 1000, "height": 1000}
        fractional_outside_points = {
            "left_rounds_outside": {
                "x": 0.13, "y": 0.14, "width": 0.02182, "height": 0.02,
            },
            "top_rounds_outside": {
                "x": 0.16, "y": 0.09, "width": 0.04, "height": 0.02182,
            },
        }
        for edge, bounds in fractional_outside_points.items():
            with self.subTest(pixel_edge=edge), self.assertRaisesRegex(
                    harness.VisualRouteError, "visual_focus_point_outside_search_region"):
                harness.visual_focus_click_point(
                    {"text": "marker", "confidence": 0.99, **bounds},
                    fractional_field, fractional_surface, inside_text=True)

        fractional_legal = harness.visual_focus_click_point({
            "text": "marker", "confidence": 0.99,
            "x": 0.13, "y": 0.09, "width": 0.0238, "height": 0.0238,
        }, fractional_field, fractional_surface, inside_text=True)
        self.assertEqual(fractional_legal[:2], (141, 101))

        class LowConfidenceOCR(FakeVisualOCR):
            def __init__(self, stub, fallback_passes, *, primary_ambiguous=False,
                         primary_missing=False, primary_query=False,
                         post_click_missing=False, primary_x=0.10, weak_app_name="wechat"):
                super().__init__(stub)
                self.fallback_passes = fallback_passes
                self.primary_ambiguous = primary_ambiguous
                self.primary_missing = primary_missing
                self.primary_query = primary_query
                self.post_click_missing = post_click_missing
                self.primary_x = primary_x
                self.weak_app_name = weak_app_name

            def recognize(self, image_data: bytes):
                width, height, observations = super().recognize(image_data)
                frame_number = int(image_data.decode().rsplit("-", 1)[1])
                if self.post_click_missing and frame_number == 2:
                    return width, height, []
                if self.stub.app_name == self.weak_app_name and frame_number == 1:
                    if self.primary_missing:
                        observations = ([{
                            "text": "Existing query", "confidence": 0.99,
                            "x": 0.11, "y": 0.075, "width": 0.11, "height": 0.02,
                        }] if self.primary_query else [])
                    elif observations:
                        observations[0]["confidence"] = 0.61
                        observations[0]["x"] = self.primary_x
                        if self.primary_ambiguous:
                            observations.append({**observations[0], "x": 0.31})
                return width, height, observations

            def recognize_wechat_search_fallback(self, image_data: bytes):
                self.stub.fallback_ocr_calls += 1
                self.stub.fallback_ocr_inputs.append(image_data)
                return 1000, 800, self.fallback_passes

        def weak_observation(confidence=0.94, *, x=0.10, y=0.075):
            return {"text": "Search", "confidence": confidence,
                    "x": x, "y": y, "width": 0.07, "height": 0.02}

        accepted_passes = [[weak_observation()], [weak_observation(confidence=0.91)]]
        accepted_fallback, accepted_fallback_status, accepted_fallback_stub = run_case(
            "empty", mock_verified_focus=True,
            ocr_factory=lambda stub: LowConfidenceOCR(stub, accepted_passes))
        self.assertEqual(accepted_fallback_status, 0, accepted_fallback)
        self.assertEqual(accepted_fallback["overall"], "passed")
        self.assertEqual(accepted_fallback["search_field"]["label_recognition_method"],
                         "wechat_english_roi_geometry_agreement")
        self.assertEqual(accepted_fallback_stub.fallback_ocr_calls, 1)
        self.assertEqual(accepted_fallback_stub.fallback_ocr_inputs, [b"visual-frame-1"])
        self.assertEqual(accepted_fallback["input_counts"]["click"], 2)
        self.assertEqual(accepted_fallback["input_counts"]["type"], 1)
        self.assertEqual(accepted_fallback["input_counts"]["enter"], 0)
        self.assertEqual(accepted_fallback["input_counts"]["send"], 0)
        self.assertNotIn("failure_detail", accepted_fallback)
        self.assertEqual([args["action"] for name, args in accepted_fallback_stub.calls
                          if name == "mac_computer_use"], [
                              "screenshot", "click", "type", "click", "key", "key",
                          ])
        self.assertFalse({"mac_find", "mac_ui_tree", "mac_ax_action", "mac_mouse"}
                         & {name for name, _ in accepted_fallback_stub.calls})

        rejected_fallbacks = [
            ("ambiguous", [[weak_observation(), weak_observation(x=0.30)], [weak_observation()]],
             "visual_search_label_ambiguous", "wechat_roi_first", "candidate_count_multiple"),
            ("low_confidence", [[weak_observation(0.81)], [weak_observation(0.94)]],
             "visual_search_label_low_confidence", "wechat_roi_first", "candidate_low_confidence"),
            ("geometry_disagrees", [[weak_observation()], [weak_observation(x=0.35)]],
             "visual_search_label_geometry_disagrees", "wechat_roi_agreement", "geometry_disagrees"),
            ("no_exact_label", [[{"text": "Searches", "confidence": 0.99,
                                   "x": 0.10, "y": 0.075, "width": 0.08, "height": 0.02}],
                                 [weak_observation()]],
             "visual_search_label_fallback_unverified", "wechat_roi_first", "candidate_count_zero"),
            ("nonempty_field_evidence", [[weak_observation(), {
                "text": "Existing query", "confidence": 0.99,
                "x": 0.11, "y": 0.075, "width": 0.11, "height": 0.02,
            }], [weak_observation()]], "visual_search_field_not_proven_empty",
             "visual_field_empty_check", "field_empty_unproven"),
        ]
        for name, fallback_passes, expected_reason, expected_stage, expected_cause in rejected_fallbacks:
            with self.subTest(wechat_fallback=name):
                rejected, rejected_status, rejected_stub = run_case(
                    "empty", ocr_factory=lambda stub, passes=fallback_passes:
                    LowConfidenceOCR(stub, passes))
                self.assertEqual(rejected_status, 2, rejected)
                self.assertEqual(rejected["failure_reason"], expected_reason)
                self.assertEqual(rejected["failure_detail"], {
                    "stage": expected_stage, "cause": expected_cause,
                })
                self.assertEqual(set(rejected["failure_detail"]), {"stage", "cause"})
                serialized = json.dumps(rejected, ensure_ascii=False)
                self.assertNotIn("Search", serialized)
                self.assertNotIn("Existing query", serialized)
                self.assertNotIn("0.075", serialized)
                self.assertEqual(rejected["overall"], "not_tested")
                self.assertTrue(all(value == 0 for value in rejected["input_counts"].values()))
                actions = [args["action"] for call_name, args in rejected_stub.calls
                           if call_name == "mac_computer_use"]
                self.assertEqual(actions, ["screenshot"])
                self.assertEqual(rejected_stub.fallback_ocr_calls, 1)

        primary_ambiguous, primary_ambiguous_status, primary_ambiguous_stub = run_case(
            "empty", ocr_factory=lambda stub: LowConfidenceOCR(
                stub, accepted_passes, primary_ambiguous=True))
        self.assertEqual(primary_ambiguous_status, 2)
        self.assertEqual(primary_ambiguous["failure_reason"], "visual_search_label_ambiguous")
        self.assertEqual(primary_ambiguous["failure_detail"], {
            "stage": "wechat_full_frame_consistency", "cause": "candidate_count_multiple",
        })
        self.assertEqual(primary_ambiguous_stub.fallback_ocr_calls, 0)
        self.assertTrue(all(value == 0 for value in primary_ambiguous["input_counts"].values()))
        self.assertEqual([args["action"] for name, args in primary_ambiguous_stub.calls
                          if name == "mac_computer_use"], ["screenshot"])

        zero_candidate, zero_candidate_status, zero_candidate_stub = run_case(
            "empty", mock_verified_focus=True,
            ocr_factory=lambda stub: LowConfidenceOCR(
                stub, accepted_passes, primary_missing=True))
        self.assertEqual(zero_candidate_status, 0, zero_candidate)
        self.assertEqual(zero_candidate["overall"], "passed")
        self.assertEqual(zero_candidate["search_field"]["label_recognition_method"],
                         "wechat_english_roi_geometry_agreement")
        self.assertEqual(zero_candidate_stub.fallback_ocr_calls, 1)
        self.assertEqual(zero_candidate_stub.fallback_ocr_inputs, [b"visual-frame-1"])
        self.assertEqual(zero_candidate["input_counts"]["click"], 2)
        self.assertEqual(zero_candidate["input_counts"]["type"], 1)
        self.assertEqual(zero_candidate["input_counts"]["enter"], 0)
        self.assertEqual(zero_candidate["input_counts"]["send"], 0)
        self.assertNotIn("failure_detail", zero_candidate)
        self.assertFalse({"mac_find", "mac_ui_tree", "mac_ax_action", "mac_mouse"}
                         & {name for name, _ in zero_candidate_stub.calls})
        self.assertEqual([args["action"] for name, args in zero_candidate_stub.calls
                          if name == "mac_computer_use"], [
                              "screenshot", "click", "type", "click", "key", "key",
                          ])

        post_click_zero_candidate, post_click_zero_candidate_status, post_click_zero_candidate_stub = run_case(
            "empty", ocr_factory=lambda stub: LowConfidenceOCR(
                stub, accepted_passes, primary_missing=True, post_click_missing=True))
        self.assertEqual(post_click_zero_candidate_status, 1)
        self.assertEqual(post_click_zero_candidate["failure_reason"],
                         "visual_click_or_empty_state_not_confirmed")
        self.assertEqual(post_click_zero_candidate_stub.fallback_ocr_calls, 1)
        self.assertEqual(post_click_zero_candidate_stub.fallback_ocr_inputs, [b"visual-frame-1"])
        self.assertEqual(post_click_zero_candidate["input_counts"]["click"], 1)
        self.assertEqual(post_click_zero_candidate["input_counts"]["type"], 0)
        self.assertEqual(post_click_zero_candidate["input_counts"]["enter"], 0)
        self.assertEqual(post_click_zero_candidate["input_counts"]["send"], 0)
        self.assertEqual([args["action"] for name, args in post_click_zero_candidate_stub.calls
                          if name == "mac_computer_use"], ["screenshot", "click"])

        zero_candidate_rejections = [
            ("ambiguous", [[weak_observation(), weak_observation(x=0.30)], [weak_observation()]],
             "visual_search_label_ambiguous", "wechat_roi_first", "candidate_count_multiple"),
            ("low_confidence", [[weak_observation(0.81)], [weak_observation(0.94)]],
             "visual_search_label_low_confidence", "wechat_roi_first", "candidate_low_confidence"),
            ("geometry_disagrees", [[weak_observation()], [weak_observation(x=0.35)]],
             "visual_search_label_geometry_disagrees", "wechat_roi_agreement", "geometry_disagrees"),
            ("first_roi_missing_label", [[], [weak_observation()]],
             "visual_search_label_fallback_unverified", "wechat_roi_first", "candidate_count_zero"),
            ("second_roi_missing_label", [[weak_observation()], []],
             "visual_search_label_fallback_unverified", "wechat_roi_second", "candidate_count_zero"),
            ("second_roi_ambiguous", [[weak_observation()],
                                       [weak_observation(), weak_observation(x=0.30)]],
             "visual_search_label_ambiguous", "wechat_roi_second", "candidate_count_multiple"),
            ("outside_header", [[weak_observation(x=0.75)], [weak_observation(x=0.75)]],
             "visual_search_label_outside_expected_header", "wechat_roi_agreement", "full_frame_unexpected"),
            ("nonempty_roi_evidence", [[weak_observation(), {
                "text": "Existing query", "confidence": 0.99,
                "x": 0.11, "y": 0.075, "width": 0.11, "height": 0.02,
            }], [weak_observation()]], "visual_search_field_not_proven_empty",
             "visual_field_empty_check", "field_empty_unproven"),
        ]
        for name, fallback_passes, expected_reason, expected_stage, expected_cause in zero_candidate_rejections:
            with self.subTest(zero_candidate_fallback=name):
                rejected, rejected_status, rejected_stub = run_case(
                    "empty", ocr_factory=lambda stub, passes=fallback_passes:
                    LowConfidenceOCR(stub, passes, primary_missing=True))
                self.assertEqual(rejected_status, 2, rejected)
                self.assertEqual(rejected["failure_reason"], expected_reason)
                self.assertEqual(rejected["failure_detail"], {
                    "stage": expected_stage, "cause": expected_cause,
                })
                self.assertTrue(all(value == 0 for value in rejected["input_counts"].values()))
                self.assertEqual([args["action"] for call_name, args in rejected_stub.calls
                                  if call_name == "mac_computer_use"], ["screenshot"])
                self.assertEqual(rejected_stub.fallback_ocr_calls, 1)

        unexpected_primary, unexpected_primary_status, unexpected_primary_stub = run_case(
            "empty", ocr_factory=lambda stub: LowConfidenceOCR(
                stub, accepted_passes, primary_x=0.75))
        self.assertEqual(unexpected_primary_status, 2)
        self.assertEqual(unexpected_primary["failure_reason"],
                         "visual_search_label_fallback_unverified")
        self.assertEqual(unexpected_primary["failure_detail"], {
            "stage": "wechat_full_frame_consistency", "cause": "full_frame_unexpected",
        })
        self.assertTrue(all(value == 0 for value in unexpected_primary["input_counts"].values()))
        self.assertEqual([args["action"] for name, args in unexpected_primary_stub.calls
                          if name == "mac_computer_use"], ["screenshot"])

        zero_candidate_with_global_query, zero_candidate_with_global_query_status, global_query_stub = run_case(
            "empty", ocr_factory=lambda stub: LowConfidenceOCR(
                stub, accepted_passes, primary_missing=True, primary_query=True))
        self.assertEqual(zero_candidate_with_global_query_status, 2)
        self.assertEqual(zero_candidate_with_global_query["failure_reason"],
                         "visual_search_field_not_proven_empty")
        self.assertEqual(zero_candidate_with_global_query["failure_detail"], {
            "stage": "visual_field_empty_check", "cause": "field_empty_unproven",
        })
        self.assertTrue(all(value == 0
                            for value in zero_candidate_with_global_query["input_counts"].values()))
        self.assertEqual([args["action"] for name, args in global_query_stub.calls
                          if name == "mac_computer_use"], ["screenshot"])

        line_low_confidence, line_low_confidence_status, line_low_confidence_stub = run_case(
            "empty", app_name="line", ocr_factory=lambda stub: LowConfidenceOCR(
                stub, accepted_passes, weak_app_name="line"))
        self.assertEqual(line_low_confidence_status, 2)
        self.assertEqual(line_low_confidence["failure_reason"], "visual_search_label_low_confidence")
        self.assertNotIn("failure_detail", line_low_confidence)
        self.assertEqual(line_low_confidence_stub.fallback_ocr_calls, 0)
        self.assertTrue(all(value == 0 for value in line_low_confidence["input_counts"].values()))
        self.assertEqual([args["action"] for name, args in line_low_confidence_stub.calls
                          if name == "mac_computer_use"], ["screenshot"])

        wrong_foreground, wrong_foreground_status, wrong_foreground_stub = run_case(
            "empty", screenshot_front_app="Finder")
        self.assertEqual(wrong_foreground_status, 2)
        self.assertEqual(wrong_foreground["failure_reason"], "visual_screenshot_foreground_unverified")
        self.assertNotIn("failure_detail", wrong_foreground)
        self.assertEqual(wrong_foreground["input_counts"]["type"], 0)
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") != "screenshot"
                             for name, args in wrong_foreground_stub.calls))

        refused, refused_status, refused_stub = run_case("nonempty")
        self.assertEqual(refused_status, 2)
        self.assertEqual(refused["overall"], "not_tested")
        self.assertEqual(refused["failure_reason"], "visual_search_label_fallback_unverified")
        self.assertEqual(refused["failure_detail"], {
            "stage": "wechat_roi_first", "cause": "candidate_count_zero",
        })
        self.assertTrue(all(value == 0 for value in refused["input_counts"].values()))
        self.assertEqual(refused_stub.fallback_ocr_calls, 1)
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") != "screenshot"
                             for name, args in refused_stub.calls))

        placeholder_and_query, placeholder_and_query_status, placeholder_and_query_stub = run_case(
            "placeholder_and_query")
        self.assertEqual(placeholder_and_query_status, 2)
        self.assertEqual(placeholder_and_query["failure_reason"], "visual_search_field_not_proven_empty")
        self.assertEqual(placeholder_and_query["failure_detail"], {
            "stage": "visual_field_empty_check", "cause": "field_empty_unproven",
        })
        self.assertEqual(placeholder_and_query["input_counts"]["type"], 0)
        self.assertFalse(any(name == "mac_mouse" for name, _ in placeholder_and_query_stub.calls))

        split_placeholder, split_placeholder_status, _ = run_case(
            "split_placeholder", app_name="line", mock_verified_focus=True)
        self.assertEqual(split_placeholder_status, 0, split_placeholder)
        self.assertEqual(split_placeholder["app"], "LINE")

        line_empty, line_empty_status, line_empty_stub = run_case(
            "empty", app_name="line", mock_verified_focus=True)
        self.assertEqual(line_empty_status, 0, line_empty)
        self.assertEqual(line_empty["overall"], "passed")
        self.assertNotIn("failure_detail", line_empty)
        self.assertNotIn("搜尋聊天和訊息", json.dumps(line_empty))
        self.assertNotIn(line_empty_stub.marker, json.dumps(line_empty))
        line_clicks = [args for name, args in line_empty_stub.calls
                       if name == "mac_computer_use" and args.get("action") == "click"]
        self.assertEqual(len(line_clicks), 2)
        self.assertTrue(all(args["background"] is True for args in line_clicks))
        self.assertFalse(any(name == "mac_mouse" for name, _ in line_empty_stub.calls))

        skylight_capture, skylight_status, _ = run_case(
            "empty", app_name="line", capture_method="skylight", mock_verified_focus=True)
        self.assertEqual(skylight_status, 0, skylight_capture)
        self.assertEqual(skylight_capture["capture"]["capture_method"], "skylight")

        for app_name in ("line", "wechat"):
            with self.subTest(app=app_name, pattern="alternating"):
                clock = FakeClock()
                diagnostic, diagnostic_status, diagnostic_stub = run_case(
                    "empty", app_name=app_name, diagnose_focus=True,
                    caret_pixel_change_visible=False,
                    focus_diagnostic_pattern="alternating", clock=clock)
                self.assertEqual(diagnostic_status, 0, diagnostic)
                self.assertEqual(diagnostic["overall"], "diagnostic_only")
                self.assertEqual(diagnostic["input_route"]["status"], "diagnostic_only")
                self.assertEqual(diagnostic["input_counts"]["click"], 1)
                self.assertEqual(diagnostic["input_counts"]["type"], 0)
                self.assertEqual(diagnostic["input_counts"]["key"], 0)
                self.assertEqual(diagnostic["input_counts"]["enter"], 0)
                self.assertEqual(diagnostic["input_counts"]["send"], 0)
                self.assertEqual(diagnostic["statuses"]["cleanup"]["status"], "not_tested")
                self.assertIsNone(diagnostic_stub.marker)
                actions = [args["action"] for name, args in diagnostic_stub.calls
                           if name == "mac_computer_use"]
                self.assertEqual(actions, ["screenshot", "click"] + ["screenshot"] * 6)
                focus_samples = [args for name, args in diagnostic_stub.calls
                                 if name == "mac_computer_use" and args.get("action") == "screenshot"
                                 and "pid" in args]
                self.assertEqual(len(focus_samples), 6)
                self.assertTrue(all("screenshot_id" not in args for args in focus_samples))
                self.assertTrue(all(args["pid"] == 1234 and args["window_id"] == 55
                                    for args in focus_samples))
                allowed_tools = {"mac_status", "mac_list_apps", "mac_computer_use"}
                self.assertTrue({name for name, _ in diagnostic_stub.calls} <= allowed_tools)
                evidence = diagnostic["visual_evidence"]["focus_diagnostic"]
                self.assertEqual(evidence["status"], "completed")
                self.assertEqual(evidence["sample_limit"], harness.FOCUS_BLINK_MAX_CAPTURE_COUNT)
                self.assertEqual(evidence["sample_interval_ms"], harness.FOCUS_BLINK_SAMPLE_INTERVAL_MS)
                self.assertEqual(evidence["observation_window_limit_ms"],
                                 harness.FOCUS_BLINK_OBSERVATION_WINDOW_MS)
                self.assertEqual(evidence["sample_count"], harness.FOCUS_BLINK_MAX_CAPTURE_COUNT)
                self.assertEqual(evidence["pixel_pattern"], "alternating_caret_like_pixels")
                self.assertEqual(evidence["host_state_status"], "verified")
                self.assertEqual(evidence["frames"], [
                    "caret_like_pixels_observed", "not_observed", "caret_like_pixels_observed",
                    "not_observed", "caret_like_pixels_observed", "not_observed",
                ])
                self.assertFalse(evidence["focus_proven"])
                self.assertFalse(evidence["click_screenshot_token_reused_for_input"])
                self.assertEqual(evidence["keyboard_ready_after_capture"], "false")
                self.assertEqual(clock.sleeps, [0.25] * harness.FOCUS_BLINK_MAX_CAPTURE_COUNT)
                self.assertFalse({"x", "y", "width", "height", "coordinates", "pixel_coordinates"}
                                 & set(evidence))
                output = json.dumps(diagnostic, ensure_ascii=False)
                for private_value in ("搜尋聊天和訊息", "Search", "Existing query", "visual-frame",
                                      "0.075", "0.085", "0.175", "0.225", "image/png", "base64"):
                    self.assertNotIn(private_value, output)
                self.assertNotIn("screenshot_id", output)

        static_line, static_status, static_stub = run_case(
            "empty", diagnose_focus=True, focus_diagnostic_pattern="steady")
        self.assertEqual(static_status, 0, static_line)
        static_evidence = static_line["visual_evidence"]["focus_diagnostic"]
        self.assertEqual(static_evidence["pixel_pattern"], "steady_caret_like_pixels")
        self.assertTrue(all(frame == "caret_like_pixels_observed" for frame in static_evidence["frames"]))
        self.assertEqual([args["action"] for name, args in static_stub.calls
                          if name == "mac_computer_use"], ["screenshot", "click"] + ["screenshot"] * 6)

        changing_text, changing_status, _ = run_case(
            "empty", diagnose_focus=True, focus_diagnostic_pattern="changing_text")
        self.assertEqual(changing_status, 0, changing_text)
        changing_evidence = changing_text["visual_evidence"]["focus_diagnostic"]
        self.assertEqual(changing_evidence["pixel_pattern"], "no_candidate_pixels_observed")
        self.assertTrue(all(frame == "not_observed" for frame in changing_evidence["frames"]))

        unsafe_diagnostic, unsafe_diagnostic_status, unsafe_diagnostic_stub = run_case(
            "placeholder_and_query", diagnose_focus=True)
        self.assertEqual(unsafe_diagnostic_status, 2)
        self.assertEqual(unsafe_diagnostic["failure_reason"],
                         "visual_search_field_not_proven_empty")
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") == "click"
                             for name, args in unsafe_diagnostic_stub.calls))
        self.assertNotIn("focus_diagnostic", unsafe_diagnostic.get("visual_evidence", {}))

        no_signal, no_signal_status, no_signal_stub = run_case(
            "empty", app_name="line", diagnose_focus=True,
            caret_pixel_change_visible=False)
        self.assertEqual(no_signal_status, 0, no_signal)
        no_signal_diagnostic = no_signal["visual_evidence"]["focus_diagnostic"]
        self.assertEqual(no_signal_diagnostic["pixel_pattern"], "no_candidate_pixels_observed")
        self.assertEqual(no_signal_diagnostic["sample_count"], harness.FOCUS_BLINK_MAX_CAPTURE_COUNT)
        self.assertEqual([args["action"] for name, args in no_signal_stub.calls
                          if name == "mac_computer_use"], ["screenshot", "click"] + ["screenshot"] * 6)

        for mismatch in ("pid", "window_id", "size", "window_frame",
                         "presentation_frame", "keyboard_ready"):
            with self.subTest(focus_safety_mismatch=mismatch):
                stopped, stopped_status, stopped_stub = run_case(
                    "empty", diagnose_focus=True, followup_surface_mismatch=mismatch)
                self.assertEqual(stopped_status, 1, stopped)
                self.assertEqual(stopped["overall"], "failed")
                evidence = stopped["visual_evidence"]["focus_diagnostic"]
                self.assertEqual(evidence["status"], "stopped")
                self.assertEqual(evidence["pixel_pattern"], "incomplete_observation")
                self.assertFalse(evidence["focus_proven"])
                actions = [args["action"] for name, args in stopped_stub.calls
                           if name == "mac_computer_use"]
                self.assertEqual(actions, ["screenshot", "click", "screenshot"])
                self.assertEqual(stopped["input_counts"]["click"], 1)
                self.assertEqual(stopped["input_counts"]["type"], 0)
                self.assertEqual(stopped["input_counts"]["key"], 0)
                self.assertEqual(stopped["input_counts"]["send"], 0)

        cursor_moved, cursor_status, cursor_stub = run_case(
            "empty", diagnose_focus=True, cursor_moves_on_followup=True)
        self.assertEqual(cursor_status, 1, cursor_moved)
        self.assertEqual(cursor_moved["failure_reason"], "visual_cursor_changed_during_diagnostic")
        self.assertEqual([args["action"] for name, args in cursor_stub.calls
                          if name == "mac_computer_use"], ["screenshot", "click", "screenshot"])

        for host_change in ("foreground", "locked", "curtain"):
            with self.subTest(focus_host_state=host_change):
                changed_host, changed_host_status, changed_host_stub = run_case(
                    "empty", diagnose_focus=True,
                    host_state_change_on_followup=host_change)
                self.assertEqual(changed_host_status, 1, changed_host)
                self.assertEqual(changed_host["failure_reason"], "foreground_or_desktop_state_changed")
                self.assertEqual([args["action"] for name, args in changed_host_stub.calls
                                  if name == "mac_computer_use"], [
                                      "screenshot", "click", "screenshot",
                                  ])

        delayed_clock = FakeClock()
        expired, expired_status, expired_stub = run_case(
            "empty", diagnose_focus=True, clock=delayed_clock, followup_capture_delay=3.0)
        self.assertEqual(expired_status, 1, expired)
        self.assertEqual(expired["failure_reason"], "focus_diagnostic_observation_window_expired")
        self.assertEqual(expired["visual_evidence"]["focus_diagnostic"]["pixel_pattern"],
                         "incomplete_observation")
        self.assertEqual([args["action"] for name, args in expired_stub.calls
                          if name == "mac_computer_use"], ["screenshot", "click", "screenshot"])
        expired_capture_call = next(index for index, (name, args) in enumerate(expired_stub.calls)
                                    if name == "mac_computer_use" and args.get("pid") == 1234)
        self.assertEqual(expired_stub.calls[expired_capture_call + 1][0], "mac_status")

        crop_timeout_values: list[float] = []

        class CropTimeoutOCR(FakeVisualOCR):
            def grayscale_crop(self, image_data: bytes, region: dict, surface: dict, *, timeout: float = 25):
                frame_number = int(image_data.decode().rsplit("-", 1)[1])
                if frame_number < 3:
                    return super().grayscale_crop(image_data, region, surface)
                crop_timeout_values.append(timeout)
                engine = local_vision_ocr_type.__new__(local_vision_ocr_type)
                engine.executable = Path("/private/tmp/unused-visual-ocr")

                def expire(*_args, **kwargs):
                    raise harness.subprocess.TimeoutExpired("gray-crop", kwargs["timeout"])

                with patch.object(harness.subprocess, "run", side_effect=expire):
                    return engine.grayscale_crop(image_data, region, surface, timeout=timeout)

        crop_timed_out, crop_timeout_status, crop_timeout_stub = run_case(
            "empty", diagnose_focus=True,
            ocr_factory=lambda stub: CropTimeoutOCR(stub))
        self.assertEqual(crop_timeout_status, 1, (crop_timed_out, crop_timeout_values,
                                                  crop_timeout_stub.calls))
        self.assertEqual(crop_timed_out["failure_reason"], "focus_diagnostic_pixel_crop_timeout",
                         (crop_timed_out, crop_timeout_values, crop_timeout_stub.calls))
        self.assertEqual(crop_timed_out["visual_evidence"]["focus_diagnostic"]["host_state_status"],
                         "unverified")
        self.assertEqual(crop_timed_out["visual_evidence"]["focus_diagnostic"]["pixel_pattern"],
                         "incomplete_observation")
        self.assertTrue(all(harness.FOCUS_BLINK_MIN_CROP_TIMEOUT_SECONDS <= value
                            <= harness.FOCUS_BLINK_CROP_TIMEOUT_SECONDS
                            for value in crop_timeout_values))
        self.assertEqual(crop_timed_out["foreground_changed"], None)
        self.assertEqual(crop_timed_out["pointer_moved"], None)
        self.assertEqual(crop_timed_out["input_counts"]["click"], 1)
        self.assertEqual(crop_timed_out["input_counts"]["type"], 0)
        self.assertEqual(crop_timed_out["input_counts"]["key"], 0)
        self.assertEqual(crop_timed_out["input_counts"]["enter"], 0)
        self.assertEqual(crop_timed_out["input_counts"]["send"], 0)
        self.assertEqual([args["action"] for name, args in crop_timeout_stub.calls
                          if name == "mac_computer_use"], ["screenshot", "click", "screenshot"])
        crop_capture_call = next(
            index for index, (name, args) in enumerate(crop_timeout_stub.calls)
            if name == "mac_computer_use" and args.get("pid") == 1234)
        self.assertEqual([name for name, _ in crop_timeout_stub.calls[crop_capture_call + 1:]],
                         ["mac_status", "mac_status"])
        crop_timeout_output = json.dumps(crop_timed_out, ensure_ascii=False)
        self.assertNotIn("TimeoutExpired", crop_timeout_output)
        self.assertNotIn("gray-crop", crop_timeout_output)

        for capture_outcome, expected_reason in (
            ("mcp_timeout", "focus_diagnostic_capture_timeout"),
            ("generic_error", "focus_diagnostic_capture_failed"),
            ("missing_metadata", "focus_diagnostic_capture_failed"),
        ):
            with self.subTest(focus_capture_outcome=capture_outcome):
                incomplete_capture, incomplete_status, incomplete_stub = run_case(
                    "empty", diagnose_focus=True,
                    followup_capture_outcome=capture_outcome)
                self.assertEqual(incomplete_status, 1, incomplete_capture)
                self.assertEqual(incomplete_capture["failure_reason"], expected_reason)
                self.assertEqual(incomplete_capture["visual_evidence"]["focus_diagnostic"]
                                 ["host_state_status"], "unverified")
                self.assertEqual(incomplete_capture["foreground_changed"], None)
                self.assertEqual(incomplete_capture["pointer_moved"], None)
                self.assertEqual(incomplete_capture["input_counts"]["click"], 1)
                self.assertEqual(incomplete_capture["input_counts"]["type"], 0)
                self.assertEqual(incomplete_capture["input_counts"]["key"], 0)
                self.assertEqual(incomplete_capture["input_counts"]["enter"], 0)
                self.assertEqual(incomplete_capture["input_counts"]["send"], 0)
                self.assertEqual([args["action"] for name, args in incomplete_stub.calls
                                  if name == "mac_computer_use"], [
                                      "screenshot", "click", "screenshot",
                                  ])
                incomplete_capture_call = next(
                    index for index, (name, args) in enumerate(incomplete_stub.calls)
                    if name == "mac_computer_use" and args.get("pid") == 1234)
                self.assertEqual([name for name, _ in incomplete_stub.calls[incomplete_capture_call + 1:]],
                                 ["mac_status"])

        for app_name in ("line", "wechat"):
            with self.subTest(app=app_name, click_method="sky_click", wait_after_ms=1730):
                sky_result, sky_status, sky_stub = run_case(
                    "empty", app_name=app_name, click_method="sky_click", wait_after_ms=1730,
                    mock_verified_focus=True)
                self.assertEqual(sky_status, 0, sky_result)
                self.assertEqual(sky_result["overall"], "passed")
                self.assertEqual(sky_result["input_route"]["method"],
                                 "background_computer_use_visual_sky_click")
                self.assertEqual(sky_result["visual_evidence"]["click_method"], "sky_click")
                sky_clicks = [args for name, args in sky_stub.calls
                              if name == "mac_computer_use" and args.get("action") == "click"]
                self.assertEqual(len(sky_clicks), 2)
                self.assertEqual([args.get("method") for args in sky_clicks],
                                 ["sky_click", "sky_click"])
                self.assertEqual([args.get("wait_after_ms") for args in sky_clicks], [1730, 1730])
                self.assertEqual(sky_result["visual_evidence"]["click_wait_after_ms"], 1730)
                self.assertEqual([args["screenshot_id"] for args in sky_clicks],
                                 ["fresh-shot-1", "fresh-shot-3"])
                self.assertTrue(all(args["background"] is True for args in sky_clicks))
                self.assertFalse(any(name == "mac_mouse" for name, _ in sky_stub.calls))
                self.assertFalse({"mac_find", "mac_ui_tree", "mac_ax_action", "mac_window",
                                  "mac_screenshot_markup"} & {name for name, _ in sky_stub.calls})
                self.assertEqual(sky_result["input_counts"]["enter"], 0)
                self.assertEqual(sky_result["input_counts"]["send"], 0)
                self.assertEqual(sky_result["input_counts"]["type"], 1)
                self.assertNotIn(sky_stub.marker, json.dumps(sky_result))

        refused_sky_click, refused_sky_click_status, refused_sky_click_stub = run_case(
            "empty", click_method="sky_click", computer_use_click_posted=False)
        self.assertEqual(refused_sky_click_status, 1)
        self.assertEqual(refused_sky_click["input_counts"]["type"], 0)
        refused_sky_actions = [args["action"] for name, args in refused_sky_click_stub.calls
                               if name == "mac_computer_use"]
        self.assertEqual(refused_sky_actions, ["screenshot", "click"])

        no_focus, no_focus_status, no_focus_stub = run_case(
            "empty", caret_pixel_change_visible=False)
        self.assertEqual(no_focus_status, 1)
        self.assertEqual(no_focus["failure_reason"], "visual_focus_caret_not_observed_in_search_region")
        self.assertEqual(no_focus["visual_evidence"]["focus_proof_status"],
                         "no_supported_signal")
        self.assertEqual(no_focus["input_counts"]["type"], 0)
        self.assertEqual(no_focus["input_counts"]["click"], 1)
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") == "type"
                             for name, args in no_focus_stub.calls))

        refused_click, refused_click_status, refused_click_stub = run_case(
            "empty", computer_use_click_posted=False)
        self.assertEqual(refused_click_status, 1)
        self.assertEqual(refused_click["failure_reason"], "visual_click_or_empty_state_not_confirmed")
        self.assertEqual(refused_click["input_counts"]["type"], 0)
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") == "type"
                             for name, args in refused_click_stub.calls))

        no_selection, no_selection_status, no_selection_stub = run_case(
            "empty", selection_visible=False, mock_verified_focus=True)
        self.assertEqual(no_selection_status, 1)
        self.assertEqual(no_selection["failure_reason"], "marker_selection_not_visually_confirmed")
        self.assertTrue(no_selection.get("manual_cleanup_required"))
        self.assertEqual(no_selection["input_counts"]["type"], 1)
        self.assertEqual(no_selection["input_counts"]["select_all"], 1)
        self.assertEqual(no_selection["input_counts"]["backspace"], 0)
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") == "key"
                             and args.get("key") == "backspace" for name, args in no_selection_stub.calls))

        candidates, complete = harness.observed_window_candidates({
            "candidates_truncated": False,
            "candidates": [
                {"window_id": 55, "bounds": {"x": 20, "y": 30, "width": 500, "height": 400},
                 "title": "private title must not be exported"},
                {"window_id": 66, "bounds": {"x": 40, "y": 50, "width": 600, "height": 420},
                 "title": "another private title"},
            ],
        })
        self.assertTrue(complete)
        self.assertEqual([item["window_id"] for item in candidates], [55, 66])
        self.assertTrue(all("title" not in item for item in candidates))

        ambiguous, ambiguous_status, ambiguous_stub = run_case("empty", window_mode="ambiguous")
        self.assertEqual(ambiguous_status, 2)
        self.assertEqual(ambiguous["failure_reason"], "window_id_required")
        self.assertEqual([item["window_id"] for item in ambiguous["window_state"]["window_candidates"]], [55, 66])
        self.assertFalse(any("title" in item for item in ambiguous["window_state"]["window_candidates"]))
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") != "screenshot"
                             for name, args in ambiguous_stub.calls))

        selected, selected_status, selected_stub = run_case(
            "empty", window_mode="ambiguous", window_id=66, mock_verified_focus=True)
        self.assertEqual(selected_status, 0, selected)
        self.assertEqual(selected["overall"], "passed")
        self.assertEqual(selected["window_state"]["target_window_id"], 66)
        selected_actions = [args for name, args in selected_stub.calls if name == "mac_computer_use"]
        self.assertEqual(selected_actions[0]["action"], "screenshot")
        self.assertNotIn("window_id", selected_actions[0])
        self.assertEqual(selected_actions[1]["action"], "screenshot")
        self.assertEqual(selected_actions[1]["window_id"], 66)
        self.assertEqual(selected_actions[2]["action"], "click")
        self.assertTrue(all(args.get("window_id") == 66 for args in selected_actions[2:]))

        rejected, rejected_status, rejected_stub = run_case(
            "empty", window_mode="ambiguous", window_id=99)
        self.assertEqual(rejected_status, 2)
        self.assertEqual(rejected["failure_reason"], "window_id_not_in_observed_candidates")
        self.assertEqual(len([1 for name, _ in rejected_stub.calls if name == "mac_computer_use"]), 1)
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") != "screenshot"
                             for name, args in rejected_stub.calls))

        mismatch, mismatch_status, mismatch_stub = run_case("empty", window_id=66)
        self.assertEqual(mismatch_status, 2)
        self.assertEqual(mismatch["failure_reason"], "window_id_not_in_observed_screenshot")
        self.assertFalse(any(name == "mac_computer_use" and args.get("action") != "screenshot"
                             for name, args in mismatch_stub.calls))

    def test_wechat_ocr_failure_preserves_validated_full_frame_evidence(self) -> None:
        stub = VisualRunStub("empty", window_mode="ambiguous")

        class FailingOCR:
            def __init__(self, _stub) -> None:
                pass

            def recognize(self, _image_data: bytes):
                return 1000, 800, []

            def recognize_wechat_search_fallback(self, _image_data: bytes):
                raise harness.VisualRouteError("local_vision_ocr_fallback_recognition_failed")

            def close(self) -> None:
                return None

        args = Namespace(
            app="wechat", route="visual", window_state="visible", baseline_pixels=(1000, 800),
            app_version=None, mcp_server=str(Path(__file__).resolve()), output=None,
            window_id=66, click_method=None, wait_after_ms=None,
            diagnose_focus=False, diagnose_wechat_ocr=False,
        )
        with (patch.object(harness, "exact_app_version", return_value="4.2.1"),
              patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="26.0")),
              patch.object(harness, "MCPClient", return_value=stub),
              patch.object(harness, "LocalVisionOCR", side_effect=lambda: FailingOCR(stub))):
            result, exit_status = harness.run(args)

        self.assertEqual(exit_status, 2)
        self.assertEqual(result["failure_reason"], "local_vision_ocr_fallback_recognition_failed")
        self.assertEqual(result["statuses"]["screenshot"]["status"], "captured")
        self.assertEqual(result["capture"]["quality"], "full_sized")
        self.assertEqual(result["capture"]["pixel_size"], {"width": 1000, "height": 800})
        self.assertEqual(result["window_state"]["target_window_status"], "pinned_id_full_frame")
        self.assertFalse(result["window_state"]["target_window_verified"])
        self.assertEqual(result["window_state"]["target_window_id"], 66)
        self.assertFalse(any("title" in item for item in result["window_state"]["window_candidates"]))
        self.assertTrue(all(value == 0 for value in result["input_counts"].values()))
        self.assertEqual([args["action"] for name, args in stub.calls
                          if name == "mac_computer_use"], ["screenshot", "screenshot"])
        self.assertNotIn("private chat", json.dumps(result))

    def test_wechat_ocr_diagnostic_is_read_only_and_does_not_claim_empty(self) -> None:
        stub = VisualRunStub("placeholder_and_query", window_mode="ambiguous", accessibility=False)
        stub.capture_method = "private capture metadata"

        class DiagnosticOCR(FakeVisualOCR):
            def __init__(self, run_stub) -> None:
                super().__init__(run_stub)
                self.diagnostic_images: list[bytes] = []

            def recognize(self, _image_data: bytes):
                raise AssertionError("read-only diagnostics must not run search-field recognition")

            def diagnose_wechat_search(self, image_data: bytes, expected_size: tuple[int, int]):
                self.diagnostic_images.append(image_data)
                if expected_size != (1000, 800):
                    raise AssertionError("diagnostics must use the validated full-size frame")
                return {
                    "image_width": 1000, "image_height": 800,
                    "full_frame": {"exact_search_candidate_status": "zero",
                                   "confidence_status": "not_applicable",
                                   "empty_field_status": "not_evaluated"},
                    "roi_1": {"exact_search_candidate_status": "zero",
                              "confidence_status": "not_applicable",
                              "empty_field_status": "not_evaluated"},
                    "roi_2": {"exact_search_candidate_status": "multiple",
                              "confidence_status": "multiple_candidates",
                              "empty_field_status": "not_evaluated"},
                    "roi_geometry_agreement": "not_assessable",
                    "route_status": "rejected",
                    "failure_detail": {"stage": "wechat_roi_first",
                                       "cause": "candidate_count_zero"},
                    "image_quality": {"status": "ok", "brightness_bucket": "balanced",
                                      "contrast_bucket": "moderate", "clipping_bucket": "low"},
                }

        ocr_instances: list[DiagnosticOCR] = []

        def ocr_factory(run_stub):
            engine = DiagnosticOCR(run_stub)
            ocr_instances.append(engine)
            return engine

        args = Namespace(
            app="wechat", route="visual", window_state="visible", baseline_pixels=(1000, 800),
            app_version=None, mcp_server=str(Path(__file__).resolve()), output=None,
            window_id=66, click_method=None, wait_after_ms=None,
            diagnose_focus=False, diagnose_wechat_ocr=True,
        )
        with (patch.object(harness, "settle_after_approval") as settle,
              patch.object(harness, "exact_app_version", return_value="4.2.1"),
              patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="26.0")),
              patch.object(harness, "MCPClient", return_value=stub),
              patch.object(harness, "LocalVisionOCR", side_effect=lambda: ocr_factory(stub))):
            result, exit_status = harness.run(args)

        settle.assert_called_once_with(stub, "com.tencent.xinWeChat")
        self.assertEqual(exit_status, 0, result)
        self.assertEqual(result["overall"], "diagnostic_only")
        self.assertEqual(result["input_route"]["status"], "diagnostic_only")
        self.assertEqual(result["capture"]["capture_method"], "unknown")
        self.assertEqual(result["window_state"]["target_window_status"], "pinned_id_full_frame")
        self.assertFalse(result["window_state"]["target_window_verified"])
        self.assertTrue(all(set(item) == {"window_id"}
                            for item in result["window_state"]["window_candidates"]))
        self.assertEqual(result["search_field"]["status"], "not_tested")
        self.assertNotIn("empty_before_input", result["search_field"])
        diagnostic = result["visual_evidence"]["wechat_search_ocr_diagnostic"]
        self.assertEqual(diagnostic["roi_1"]["exact_search_candidate_status"], "zero")
        self.assertEqual(diagnostic["roi_2"]["exact_search_candidate_status"], "multiple")
        self.assertEqual(diagnostic["route_status"], "rejected")
        self.assertEqual(diagnostic["failure_detail"], {
            "stage": "wechat_roi_first", "cause": "candidate_count_zero",
        })
        self.assertEqual(result["visual_evidence"]["wechat_search_ocr_diagnostic"]["image_quality"]
                         ["contrast_bucket"], "moderate")
        self.assertEqual(ocr_instances[0].diagnostic_images, [b"visual-frame-1"])
        self.assertTrue(all(value == 0 for value in result["input_counts"].values()))
        actions = [args["action"] for name, args in stub.calls if name == "mac_computer_use"]
        self.assertEqual(actions, ["screenshot", "screenshot"])
        self.assertFalse({"mac_find", "mac_ui_tree", "mac_ax_action", "mac_mouse", "mac_window"}
                         & {name for name, _ in stub.calls})
        serialized = json.dumps(result, ensure_ascii=False)
        for private_value in ("Search", "Existing query", "placeholder_and_query", "visual-frame",
                              "private capture metadata", "0.075"):
            self.assertNotIn(private_value, serialized)

        moving_stub = VisualRunStub("empty", cursor_moves_after_screenshot=True)
        moving_args = Namespace(
            app="wechat", route="visual", window_state="visible", baseline_pixels=(1000, 800),
            app_version=None, mcp_server=str(Path(__file__).resolve()), output=None,
            window_id=None, click_method=None, wait_after_ms=None,
            diagnose_focus=False, diagnose_wechat_ocr=True,
        )
        with (patch.object(harness, "settle_after_approval"),
              patch.object(harness, "exact_app_version", return_value="4.2.1"),
              patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="26.0")),
              patch.object(harness, "MCPClient", return_value=moving_stub),
              patch.object(harness, "LocalVisionOCR", side_effect=lambda: DiagnosticOCR(moving_stub))):
            moving_result, moving_status = harness.run(moving_args)
        self.assertEqual(moving_status, 2)
        self.assertEqual(moving_result["failure_reason"], "visual_cursor_changed_during_diagnostic")
        self.assertTrue(moving_result["pointer_moved"])
        self.assertNotIn("wechat_search_ocr_diagnostic", moving_result.get("visual_evidence", {}))
        self.assertTrue(all(value == 0 for value in moving_result["input_counts"].values()))
        self.assertEqual([args["action"] for name, args in moving_stub.calls
                          if name == "mac_computer_use"], ["screenshot"])

    def test_approval_is_asked_before_the_pointer_is_recorded(self) -> None:
        clock = SimpleNamespace(now=0.0)
        cursors = [(1, 1), (2, 2), (3, 3)]
        calls = []

        def call(name, arguments, timeout=40):
            calls.append((name, arguments))
            x, y = cursors.pop(0) if len(cursors) > 1 else cursors[0]
            return {"cursor_display": {"x": x, "y": y}}, None, []

        def sleep(seconds):
            clock.now += seconds

        mcp = SimpleNamespace(call=call)
        with patch.object(harness, "time", SimpleNamespace(monotonic=lambda: clock.now, sleep=sleep)):
            harness.settle_after_approval(mcp, "com.example.app")
            self.assertEqual(calls[0], ("mac_window", {"action": "list", "app": "com.example.app"}))
            self.assertEqual({name for name, _ in calls[1:]}, {"mac_status"})
            self.assertGreaterEqual(clock.now, 3.5)
            positions = iter(range(1000))
            mcp.call = lambda name, arguments, timeout=40: ({"cursor_display": {"x": next(positions), "y": 0}}, None, [])
            with self.assertRaisesRegex(RuntimeError, "pointer_still_moving_after_approval"):
                harness.settle_after_approval(mcp, "com.example.app")

    def test_wechat_diagnostic_parser_discards_unapproved_helper_fields(self) -> None:
        def observation(text: str, confidence: float, x: float = 0.10) -> dict[str, object]:
            return {"text": text, "confidence": confidence, "x": x, "y": 0.075,
                    "width": 0.07, "height": 0.02, "private_coordinate": 0.075}

        raw_payload = {
            "image_width": 1000, "image_height": 800,
            "full_frame": {"observations": [observation("Search chats", 0.99)]},
            "roi_1": {"observations": [observation("Search messages", 0.99)]},
            "roi_2": {"observations": [observation("Search", 0.81)]},
            "private_observations": [observation("private chat content", 0.99)],
            "image_quality": {"status": "ok", "brightness_bucket": "balanced",
                              "contrast_bucket": "moderate", "clipping_bucket": "low",
                              "ocr_text": "private chat content"},
            "ocr_text": "private chat content", "image": "private image bytes",
        }
        engine = harness.LocalVisionOCR.__new__(harness.LocalVisionOCR)
        engine.executable = Path("/tmp/read-only-ocr-helper")
        completed = SimpleNamespace(returncode=0, stdout=json.dumps(raw_payload).encode(), stderr=b"")
        with patch.object(harness.subprocess, "run", return_value=completed):
            sanitized = engine.diagnose_wechat_search(b"image", (1000, 800))

        self.assertEqual(set(sanitized), {
            "image_width", "image_height", "full_frame", "roi_1", "roi_2",
            "roi_geometry_agreement", "route_status", "failure_detail", "image_quality",
        })
        self.assertEqual(set(sanitized["roi_1"]), {
            "exact_search_candidate_status", "confidence_status", "empty_field_status",
        })
        self.assertEqual(sanitized["full_frame"]["exact_search_candidate_status"], "zero")
        self.assertEqual(sanitized["roi_1"]["exact_search_candidate_status"], "zero")
        self.assertEqual(sanitized["roi_2"]["exact_search_candidate_status"], "one")
        self.assertEqual(sanitized["roi_2"]["confidence_status"], "below_threshold")
        self.assertEqual(sanitized["roi_geometry_agreement"], "not_assessable")
        self.assertEqual(sanitized["route_status"], "rejected")
        self.assertEqual(sanitized["failure_detail"], {
            "stage": "wechat_roi_first", "cause": "candidate_count_zero",
        })
        serialized = json.dumps(sanitized)
        self.assertNotIn("private chat content", serialized)
        self.assertNotIn("Search", serialized)
        self.assertNotIn("Search messages", serialized)
        self.assertNotIn("private_coordinate", serialized)
        self.assertNotIn("0.075", serialized)
        self.assertNotIn("private image bytes", serialized)

    def test_wechat_diagnostic_reports_formal_roi_confidence_geometry_and_empty_gates(self) -> None:
        def observation(text: str, confidence: float, x: float = 0.10) -> dict[str, object]:
            return {"text": text, "confidence": confidence, "x": x, "y": 0.075,
                    "width": 0.07, "height": 0.02}

        labels = harness.APPS["wechat"]["labels"]
        primary_without_exact_label = [observation("Search chats", 0.99)]

        missing_first = harness.wechat_diagnostic_route_verdict(
            primary_without_exact_label, [[], [observation("Search", 0.95)]], labels)
        self.assertEqual(missing_first, ("rejected", {
            "stage": "wechat_roi_first", "cause": "candidate_count_zero",
        }))

        below_threshold = harness.wechat_diagnostic_route_verdict(
            [], [[observation("Search", 0.81)], [observation("Search", 0.95)]], labels)
        self.assertEqual(below_threshold, ("rejected", {
            "stage": "wechat_roi_first", "cause": "candidate_low_confidence",
        }))

        geometry_disagrees = harness.wechat_diagnostic_route_verdict(
            [], [[observation("Search", 0.95)], [observation("Search", 0.95, x=0.40)]], labels)
        self.assertEqual(geometry_disagrees, ("rejected", {
            "stage": "wechat_roi_agreement", "cause": "geometry_disagrees",
        }))

        valid_passes = [[observation("Search", 0.82)], [observation("Search", 0.99)]]
        valid_summary = harness.summarize_wechat_diagnostic_observations(valid_passes[0], labels)
        self.assertEqual(valid_summary["confidence_status"], "meets_threshold")
        self.assertEqual(valid_summary["empty_field_status"], "proven_empty")
        self.assertEqual(harness.wechat_diagnostic_geometry_agreement(
            valid_passes[0], valid_passes[1], labels), "matched")
        self.assertEqual(harness.wechat_diagnostic_route_verdict([], valid_passes, labels),
                         ("roi_fallback_eligible", None))

        nonempty_pass = [observation("Search", 0.99),
                         observation("Existing query", 0.99, x=0.11)]
        nonempty = harness.wechat_diagnostic_route_verdict(
            [], [nonempty_pass, [observation("Search", 0.99)]], labels)
        self.assertEqual(nonempty, ("rejected", {
            "stage": "visual_field_empty_check", "cause": "field_empty_unproven",
        }))

    def test_visual_ax_route_represents_line_and_wechat_screenshot_input(self) -> None:
        for app_name in ("line", "wechat"):
            with self.subTest(app=app_name):
                stub = VisualAXRunStub(app_name)
                args = Namespace(
                    app=app_name, route="visual-ax", window_state="visible",
                    baseline_pixels=stub.size, app_version=None,
                    mcp_server=str(Path(__file__).resolve()), output=None, window_id=None,
                )
                with (patch.object(harness, "exact_app_version", return_value="4.2.1"),
                      patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="26.0")),
                      patch.object(harness, "MCPClient", return_value=stub),
                      patch.object(harness, "LocalVisionOCR",
                                   side_effect=lambda: FakeVisualAXOCR(stub, sort_arrow=app_name == "line"))):
                    result, exit_status = harness.run(args)
                self.assertEqual(exit_status, 0, result)
                self.assertEqual(result["overall"], "passed")
                self.assertEqual(result["input_route"]["method"],
                                 "background_screenshot_sky_click_ax_verified")
                self.assertTrue(result["search_field"]["empty_before_input"])
                self.assertEqual(result["search_field"]["empty_state_source"], "targeted_ax_readback")
                self.assertTrue(result["search_field"]["ax_field_lookup_used"])
                self.assertEqual(result["visual_evidence"]["focus_verified_by"],
                                 "focused_ax_role_label_and_readback")
                self.assertFalse(result["visual_evidence"]["marker_verified_in_target_region"])
                self.assertTrue(result["visual_evidence"]["marker_verified_by_ax"])
                self.assertEqual(result["input_route"]["type_key_method"], "windowed")
                self.assertEqual(result["statuses"]["cleanup"]["status"], "verified")
                self.assertTrue(result["statuses"]["readback"]["original_query_restored"])
                self.assertEqual(result["input_counts"]["enter"], 0)
                self.assertEqual(result["input_counts"]["send"], 0)
                self.assertEqual(stub.value, "")
                input_calls = [(name, call) for name, call in stub.calls
                               if name in {"mac_mouse", "mac_type_text", "mac_ax_action"}]
                self.assertEqual([name for name, _ in input_calls], [
                    "mac_mouse", "mac_type_text", "mac_ax_action",
                ])
                self.assertEqual(input_calls[0][1]["method"], "sky_click")
                self.assertEqual(input_calls[1][1]["screenshot_id"], "visual-ax-shot-2")
                self.assertEqual(input_calls[2][1]["value"], "")

    def test_visual_ax_route_refuses_nonempty_and_unfocused_targets(self) -> None:
        def run_case(stub: VisualAXRunStub):
            args = Namespace(
                app=stub.app, route="visual-ax", window_state="visible",
                baseline_pixels=stub.size, app_version=None,
                mcp_server=str(Path(__file__).resolve()), output=None, window_id=None,
            )
            with (patch.object(harness, "exact_app_version", return_value="4.2.1"),
                  patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="26.0")),
                  patch.object(harness, "MCPClient", return_value=stub),
                  patch.object(harness, "LocalVisionOCR", side_effect=lambda: FakeVisualAXOCR(stub))):
                return harness.run(args)

        nonempty = VisualAXRunStub("line", initial_value="existing query")
        nonempty_result, nonempty_status = run_case(nonempty)
        self.assertEqual(nonempty_status, 2)
        self.assertEqual(nonempty_result["failure_reason"], "visual_ax_search_field_not_empty")
        self.assertEqual(nonempty.value, "existing query")
        self.assertFalse(any(name in {"mac_mouse", "mac_type_text", "mac_ax_action"}
                             for name, _ in nonempty.calls))

        unfocused = VisualAXRunStub("wechat", focus_matches=False)
        unfocused_result, unfocused_status = run_case(unfocused)
        self.assertEqual(unfocused_status, 1)
        self.assertEqual(unfocused_result["failure_reason"], "visual_click_target_focus_not_confirmed")
        self.assertEqual(unfocused_result["input_counts"]["type"], 0)
        self.assertFalse(any(name == "mac_type_text" for name, _ in unfocused.calls))

        focus_changed = VisualAXRunStub("wechat", focus_changes_after_first=True)
        changed_result, changed_status = run_case(focus_changed)
        self.assertEqual(changed_status, 1)
        self.assertEqual(changed_result["failure_reason"], "visual_click_target_focus_not_confirmed")
        self.assertEqual(changed_result["input_counts"]["type"], 0)
        self.assertFalse(any(name == "mac_type_text" for name, _ in focus_changed.calls))

    def test_visual_ax_route_never_clears_partial_or_changed_marker(self) -> None:
        stub = VisualAXRunStub("wechat", type_mode="partial")
        args = Namespace(
            app="wechat", route="visual-ax", window_state="visible",
            baseline_pixels=stub.size, app_version=None,
            mcp_server=str(Path(__file__).resolve()), output=None, window_id=None,
        )
        with (patch.object(harness, "exact_app_version", return_value="4.2.1"),
              patch.object(harness.subprocess, "run", return_value=SimpleNamespace(stdout="26.0")),
              patch.object(harness, "MCPClient", return_value=stub),
              patch.object(harness, "LocalVisionOCR", side_effect=lambda: FakeVisualAXOCR(stub))):
            result, exit_status = harness.run(args)
        self.assertEqual(exit_status, 1)
        self.assertEqual(result["failure_reason"], "visual_ax_marker_readback_mismatch")
        self.assertTrue(result["manual_cleanup_required"])
        self.assertEqual(stub.value, stub.marker[:3])
        self.assertFalse(any(name == "mac_ax_action" for name, _ in stub.calls))

    def test_thumbnail_is_compared_to_known_full_size_pixels(self) -> None:
        capture = {
            "width": 268, "height": 212, "full_resolution": True,
            "capture_method": "screen_capture_kit", "background": True,
            "window": "main-ref", "window_frame": {"width": 1291, "height": 640}, "window_id": 42,
        }
        result = harness.describe_capture(capture, (2582, 1280), "main-ref")
        self.assertEqual(result["quality"], "thumbnail_only")
        self.assertEqual(result["pixel_size"], {"width": 268, "height": 212})
        self.assertEqual(result["window_frame_points"], {"width_points": 1291, "height_points": 640})
        self.assertTrue(result["window_ref_match"])

    def test_capture_rejects_wrong_window_ref(self) -> None:
        original = {"window": "main-ref", "width": 2582, "height": 1280}
        self.assertTrue(harness.describe_capture(original, None, "main-ref")["window_ref_match"])
        self.assertFalse(harness.describe_capture(
            {**original, "window": "other-ref"}, None, "main-ref")["window_ref_match"])

    def test_cleanup_requires_known_unchanged_foreground_identity(self) -> None:
        original = "com.apple.finder"
        self.assertTrue(harness.foreground_identity_is_unchanged(
            {"frontmost_bundle_id": original}, original))
        self.assertFalse(harness.foreground_identity_is_unchanged(
            {"frontmost_bundle_id": "com.tencent.xinWeChat"}, original))
        self.assertFalse(harness.foreground_identity_is_unchanged(
            {"frontmost_bundle_id": None}, original))

    def test_pixel_size_parser(self) -> None:
        self.assertEqual(harness.parse_pixel_size("2582x1280"), (2582, 1280))
        with self.assertRaises(Exception):
            harness.parse_pixel_size("0x1280")

    def test_visual_window_id_cli_validation(self) -> None:
        parser = harness.create_argument_parser()
        visual_ax = parser.parse_args([
            "line", "--route", "visual-ax", "--window-state", "visible",
            "--baseline-pixels", "2130x1532",
        ])
        self.assertEqual(visual_ax.route, "visual-ax")
        self.assertEqual(visual_ax.baseline_pixels, (2130, 1532))
        valid = parser.parse_args([
            "wechat", "--route", "visual", "--window-state", "visible",
            "--baseline-pixels", "1000x800", "--window-id", "66",
        ])
        self.assertEqual(valid.window_id, 66)
        sky_click_cli = parser.parse_args([
            "wechat", "--route", "visual", "--window-state", "visible",
            "--baseline-pixels", "1000x800", "--click-method", "sky_click",
        ])
        self.assertEqual(sky_click_cli.click_method, "sky_click")
        diagnostic_cli = parser.parse_args([
            "wechat", "--route", "visual", "--window-state", "visible",
            "--baseline-pixels", "1000x800", "--diagnose-focus",
        ])
        self.assertTrue(diagnostic_cli.diagnose_focus)
        wechat_diagnostic_cli = parser.parse_args([
            "wechat", "--route", "visual", "--window-state", "visible",
            "--baseline-pixels", "1000x800", "--diagnose-wechat-ocr",
        ])
        self.assertTrue(wechat_diagnostic_cli.diagnose_wechat_ocr)
        for value in (0, 5000):
            wait_cli = parser.parse_args([
                "wechat", "--route", "visual", "--window-state", "visible",
                "--baseline-pixels", "1000x800", "--wait-after-ms", str(value),
            ])
            self.assertEqual(wait_cli.wait_after_ms, value)
        for invalid in ("-1", "5001", "nope"):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                parser.parse_args([
                    "wechat", "--route", "visual", "--window-state", "visible",
                    "--baseline-pixels", "1000x800", "--wait-after-ms", invalid,
                ])
        for invalid in ("0", "-1", "4294967296", "not-an-id"):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                parser.parse_args([
                    "wechat", "--route", "visual", "--window-state", "visible",
                    "--baseline-pixels", "1000x800", "--window-id", invalid,
                ])

        valid_cli = [
            "compatibility.py", "wechat", "--route", "visual", "--window-state", "visible",
            "--baseline-pixels", "1000x800", "--window-id", "66",
        ]
        with (patch.object(harness.sys, "argv", valid_cli),
              patch.dict("os.environ", {"MACCONTROL_RUN_APP_COMPATIBILITY": ""}),
              contextlib.redirect_stdout(io.StringIO()) as output):
            self.assertEqual(harness.main(), 0)
        self.assertIn("SKIP", output.getvalue())
        with (patch.object(harness.sys, "argv", [
                  "compatibility.py", "wechat", "--window-state", "visible", "--window-id", "66",
              ]),
              patch.dict("os.environ", {"MACCONTROL_RUN_APP_COMPATIBILITY": ""}),
              contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
            harness.main()
        with (patch.object(harness.sys, "argv", [
                  "compatibility.py", "wechat", "--route", "ax", "--window-state", "visible",
                  "--click-method", "sky_click",
              ]),
              patch.dict("os.environ", {"MACCONTROL_RUN_APP_COMPATIBILITY": ""}),
              contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
            harness.main()
        with (patch.object(harness.sys, "argv", [
                  "compatibility.py", "wechat", "--route", "visual-ax", "--window-state", "visible",
                  "--baseline-pixels", "2582x1280", "--wait-after-ms", "100",
              ]),
              patch.dict("os.environ", {"MACCONTROL_RUN_APP_COMPATIBILITY": ""}),
              contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
            harness.main()
        with (patch.object(harness.sys, "argv", [
                  "compatibility.py", "wechat", "--route", "ax", "--window-state", "visible",
                  "--diagnose-focus",
              ]),
              patch.dict("os.environ", {"MACCONTROL_RUN_APP_COMPATIBILITY": ""}),
              contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
            harness.main()
        with (patch.object(harness.sys, "argv", [
                  "compatibility.py", "line", "--route", "visual", "--window-state", "visible",
                  "--baseline-pixels", "1000x800", "--diagnose-wechat-ocr",
              ]),
              contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
            harness.main()
        with (patch.object(harness.sys, "argv", [
                  "compatibility.py", "wechat", "--route", "visual", "--window-state", "visible",
                  "--baseline-pixels", "1000x800", "--diagnose-wechat-ocr", "--click-method", "sky_click",
              ]),
              contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
            harness.main()

        client = harness.MCPClient.__new__(harness.MCPClient)
        client.last_error_details = None
        error_payload = {
            "error": {
                "code": "APP_AMBIGUOUS", "candidates_truncated": False,
                "candidates": [{"window_id": 66, "bounds": {
                    "x": 40, "y": 50, "width": 600, "height": 420,
                }, "title": "private title"}],
            },
        }
        response = {"isError": True, "content": [{"text": json.dumps(error_payload)}]}
        with patch.object(client, "request", return_value=response):
            data, error, blocks = client.call("mac_computer_use", {"action": "screenshot"})
        self.assertIsNone(data)
        self.assertEqual(error, "APP_AMBIGUOUS")
        self.assertEqual(client.last_error_details, error_payload["error"])
        self.assertEqual(blocks, [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
