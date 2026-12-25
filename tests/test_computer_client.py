"""Offline tests for the SDK-free provider computer-use adapters."""

from __future__ import annotations

import asyncio
import base64
import json
import re
import sys
import unittest
from dataclasses import replace
from pathlib import Path
from typing import Any, Mapping
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import clients.maccontrol_computer as computer_adapter_module
from clients.maccontrol_computer import (
    ANTHROPIC_TOOLSET,
    AsyncAnthropicComputerAdapter,
    AsyncOpenAIComputerAdapter,
    AnthropicComputerAdapter,
    MCPDispatchError,
    MCPProtocolError,
    OpenAIComputerAdapter,
    OpenAIComputerBatchError,
    StaleScreenshotError,
    UnsupportedActionError,
    _MAX_DRAG_WAYPOINTS,
    _REFUSAL_REASONS,
    _jpeg_dimensions,
)
from clients.maccontrol_operation_timeline import MAX_EVENTS, OperationTimeline


def _synthetic_jpeg(width: int = 640, height: int = 480, *, image_marker: bytes = b"") -> bytes:
    """A tiny marker stream with a SOF header, sufficient for adapter validation."""

    comment = b""
    if image_marker:
        comment = b"\xff\xfe" + (len(image_marker) + 2).to_bytes(2, "big") + image_marker
    frame = (
        b"\xff\xc0\x00\x11\x08"
        + height.to_bytes(2, "big")
        + width.to_bytes(2, "big")
        + b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00"
    )
    return b"\xff\xd8" + comment + frame + b"\xff\xd9"


class FakeMCPTransport:
    """In-memory tools/call fake; never captures a real screen or sends input."""

    def __init__(
        self,
        *,
        width: int = 640,
        height: int = 480,
        window_id: int = 55,
        image_marker: bytes = b"",
    ) -> None:
        self.width = width
        self.height = height
        self.pid = 1234
        self.window_id = window_id
        self.image_marker = image_marker
        self.jpeg = base64.b64encode(_synthetic_jpeg(width, height, image_marker=image_marker)).decode("ascii")
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.latest_screenshot_id: str | None = None
        self.next_id = 1
        self.screenshot_id_prefix = "synthetic"
        self.zoom_image_dimensions: tuple[int, int] | None = None
        self.keyboard_ready = False
        self.raise_next: BaseException | None = None
        self.error_next = False
        self.failure_next: str | None = None
        self.failure_actions = {"click", "type"}
        self.metadata_override: dict[str, Any] = {}
        self.metadata_extra: dict[str, Any] = {}
        self.response_extra: dict[str, Any] = {}

    def revoke_token(self) -> None:
        self.latest_screenshot_id = "server-revoked-token"

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        args = dict(arguments)
        self.calls.append((name, args, timeout))
        if self.raise_next is not None:
            error = self.raise_next
            self.raise_next = None
            raise error
        if self.failure_next is not None and args["action"] in self.failure_actions:
            failure, self.failure_next = self.failure_next, None
            return {"isError": True, "content": [{"type": "text", "text": failure}]}
        if self.error_next:
            self.error_next = False
            return {"isError": True, "content": [{"type": "text", "text": "stale screenshot"}]}

        action = args["action"]
        if action != "screenshot" and args.get("screenshot_id") != self.latest_screenshot_id:
            return {"isError": True, "content": [{"type": "text", "text": "stale screenshot"}]}
        if action != "screenshot":
            if args.get("pid") != self.pid or args.get("window_id") != self.window_id:
                return {"isError": True, "content": [{"type": "text", "text": "target changed"}]}
            if action in {"click", "double_click", "triple_click"}:
                self.keyboard_ready = True
            elif action in {"right_click", "middle_click", "drag"}:
                self.keyboard_ready = False
            elif action == "key" and args.get("key", "").lower() in {
                "enter", "return", "tab", "escape", "esc"
            }:
                self.keyboard_ready = False

        screenshot_id = f"{self.screenshot_id_prefix}-{self.next_id}"
        self.next_id += 1
        self.latest_screenshot_id = screenshot_id
        image_width, image_height = self.width, self.height
        if action == "zoom":
            region = args.get("region", {})
            image_width, image_height = (
                self.zoom_image_dimensions
                or (region.get("width", 1), region.get("height", 1))
            )
        metadata = {
            "action": action,
            "app": args["app"],
            "bundle_id": "com.example.TestApp",
            "pid": self.pid,
            "window_id": self.window_id,
            "background": True,
            "mode": "background_window",
            "full_resolution": args["full_resolution"],
            "coordinate_space": "image_pixels_top_left",
            "width": self.width,
            "height": self.height,
            "image_width": image_width,
            "image_height": image_height,
            "screenshot_id": screenshot_id,
            "keyboard_ready": self.keyboard_ready,
            "event_posted": action not in {"screenshot", "zoom"},
            "delivered": "unknown" if action not in {"screenshot", "zoom"} else False,
            "verified": False,
            "foreground_changed": False,
            "foreground_app_before": "OtherApp",
            "foreground_app_after": "OtherApp",
            # The server reports every posted input this way, also when all went well.
            "code": "OUTCOME_UNKNOWN" if action not in {"screenshot", "zoom"} else None,
            "retry": "check" if action not in {"screenshot", "zoom"} else None,
        }
        metadata.update(self.metadata_extra)
        metadata.update(self.metadata_override)
        self.metadata_override = {}
        result = {
            "structuredContent": metadata,
            "content": [{
                "type": "image",
                "mimeType": "image/jpeg",
                "data": base64.b64encode(
                    _synthetic_jpeg(image_width, image_height, image_marker=self.image_marker)
                ).decode("ascii"),
            }],
            "isError": False,
        }
        result.update(self.response_extra)
        return result


class AsyncFakeMCPTransport:
    """Asynchronous shell around the same offline-only MCP response fixture."""

    def __init__(self, fake: FakeMCPTransport) -> None:
        self.fake = fake
        self.calls: list[tuple[str, Mapping[str, Any], float]] = []

    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        self.calls.append((name, arguments, timeout))
        await asyncio.sleep(0)
        return self.fake(name, arguments, timeout=timeout)


def _openai_call(call_id: str, *actions: dict[str, Any]) -> dict[str, Any]:
    return {
        "type": "computer_call",
        "call_id": call_id,
        "status": "completed",
        "pending_safety_checks": [],
        "actions": list(actions),
    }


def _refusal(code: str, *, delivered: Any = False) -> str:
    return json.dumps({"error": {
        "code": code, "delivered": delivered, "retry": "user", "message": "SERVER_MESSAGE_SENTINEL",
    }})


def _anthropic_response(*blocks: dict[str, Any]) -> dict[str, Any]:
    return {"stop_reason": "tool_use", "content": list(blocks)}


def _anthropic_call(tool_id: str, name: str, tool_input: dict[str, Any]) -> dict[str, Any]:
    return {
        "type": "tool_use",
        "id": tool_id,
        "name": name,
        "toolset_name": "computer",
        "input": tool_input,
    }


class OpenAIAdapterTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fake = FakeMCPTransport()
        self.adapter = OpenAIComputerAdapter(
            self.fake, app="TestApp", window_id=55, timeout=3.5
        )

    def _capture(self, call_id: str | None = None) -> dict[str, Any]:
        if call_id is None:
            call_id = f"call-screen-{len(self.fake.calls)}"
        result = self.adapter.handle_call(_openai_call(call_id, {"type": "screenshot"}))
        return result.provider_output

    def test_openai_batch_error_is_publicly_exported(self) -> None:
        self.assertIn("OpenAIComputerBatchError", computer_adapter_module.__all__)
        self.assertIs(computer_adapter_module.OpenAIComputerBatchError, OpenAIComputerBatchError)

    def test_screenshot_click_and_type_use_fresh_single_use_tokens(self) -> None:
        screenshot = self._capture()
        self.assertEqual(screenshot["type"], "computer_call_output")
        self.assertEqual(screenshot["call_id"], "call-screen-0")
        image_url = screenshot["output"]["image_url"]
        self.assertTrue(image_url.startswith("data:image/jpeg;base64,"))
        self.assertEqual(screenshot["output"]["type"], "computer_screenshot")

        click = self.adapter.handle_call(
            _openai_call("call-click", {"type": "click", "button": "left", "x": 20, "y": 30})
        )
        click_args = self.fake.calls[-1][1]
        self.assertEqual(click_args["action"], "click")
        self.assertEqual(click_args["screenshot_id"], "synthetic-1")
        self.assertNotIn("modifiers", click_args)
        self.assertTrue(click_args["background"])
        self.assertEqual(click_args["pid"], 1234)
        self.assertEqual(click_args["window_id"], 55)
        self.assertNotIn("screenshot_id", click.mcp_evidence)
        self.assertTrue(click.mcp_evidence["event_posted"])
        self.assertEqual(click.mcp_evidence["delivered"], "unknown")
        self.assertFalse(click.mcp_evidence["verified"])

        typed = self.adapter.handle_call(_openai_call("call-type", {"type": "type", "text": "offline"}))
        self.assertEqual(self.fake.calls[-1][1]["action"], "type")
        self.assertEqual(self.fake.calls[-1][1]["screenshot_id"], "synthetic-2")
        self.assertEqual(self.fake.calls[-1][1]["text"], "offline")
        self.assertEqual(typed.mcp_evidence["delivered"], "unknown")

    def test_mcp_screenshot_contract_and_openai_output_shape(self) -> None:
        result = self.adapter.handle_call(_openai_call("call-contract", {"type": "screenshot"}))
        evidence = result.mcp_evidence
        self.assertEqual(evidence["action"], "screenshot")
        self.assertTrue(evidence["background"])
        self.assertEqual(evidence["mode"], "background_window")
        self.assertEqual(evidence["coordinate_space"], "image_pixels_top_left")
        self.assertEqual((evidence["width"], evidence["height"]), (640, 480))
        self.assertFalse(evidence["keyboard_ready"])
        self.assertFalse(evidence["event_posted"])
        self.assertFalse(evidence["delivered"])
        self.assertFalse(evidence["verified"])
        self.assertFalse(evidence["foreground_changed"])
        self.assertNotIn("screenshot_id", evidence)
        self.assertEqual(
            set(result.provider_output),
            {"type", "call_id", "output"},
        )
        self.assertEqual(result.provider_output["output"]["type"], "computer_screenshot")
        self.assertEqual(set(result.provider_output["output"]), {"type", "image_url"})

    def test_openai_wait_invalidates_then_returns_one_fresh_screenshot(self) -> None:
        fake = FakeMCPTransport()
        timeline = OperationTimeline()
        adapter = OpenAIComputerAdapter(fake, app="WAIT_APP_SENTINEL", window_id=55, timeline=timeline)
        self.assertIn("wait", adapter.supported_actions)
        adapter.handle_call(_openai_call("WAIT_SCREENSHOT_BEFORE", {"type": "screenshot"}))
        old_token = adapter._screenshot.screenshot_id
        sleep_calls: list[float] = []

        def mock_sleep(seconds: float) -> None:
            sleep_calls.append(seconds)
            self.assertEqual(seconds, 2.0)
            self.assertIsNone(adapter._screenshot)

        with patch("clients.maccontrol_computer.time.sleep", side_effect=mock_sleep) as sleep:
            result = adapter.handle_call(_openai_call("WAIT_CALL_SENTINEL", {"type": "wait"}))

        sleep.assert_called_once_with(2.0)
        self.assertEqual(sleep_calls, [2.0])
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "screenshot"])
        self.assertNotIn("screenshot_id", fake.calls[-1][1])
        self.assertEqual(result.provider_output["call_id"], "WAIT_CALL_SENTINEL")
        self.assertEqual(
            set(result.provider_output),
            {"type", "call_id", "output"},
        )
        self.assertEqual(result.provider_output["type"], "computer_call_output")
        self.assertEqual(result.provider_output["output"]["type"], "computer_screenshot")
        self.assertTrue(result.provider_output["output"]["image_url"].startswith("data:image/jpeg;base64,"))
        self.assertNotIn("screenshot_id", result.mcp_evidence)
        self.assertNotEqual(adapter._screenshot.screenshot_id, old_token)
        self.assertEqual(adapter._screenshot.screenshot_id, "synthetic-2")
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "screenshot"])
        timeline_json = timeline.to_json()
        self.assertNotIn("WAIT_CALL_SENTINEL", timeline_json)
        self.assertNotIn("WAIT_APP_SENTINEL", timeline_json)
        self.assertNotIn('"wait"', timeline_json)
        self.assertNotIn("screenshot_id", timeline_json)

    def test_openai_wait_rejects_extra_fields_before_sleep_or_dispatch(self) -> None:
        self._capture()
        current = self.adapter._screenshot
        calls_before = len(self.fake.calls)
        with patch("clients.maccontrol_computer.time.sleep") as sleep:
            for index, action in enumerate(
                (
                    {"type": "wait", "duration": 2000},
                    {"type": "wait", "keys": []},
                )
            ):
                with self.subTest(action=action):
                    with self.assertRaises(UnsupportedActionError):
                        self.adapter.handle_call(_openai_call(f"bad-wait-{index}", action))
        sleep.assert_not_called()
        self.assertEqual(len(self.fake.calls), calls_before)
        self.assertIs(self.adapter._screenshot, current)

    def test_openai_scroll_rounds_deltas_and_inverts_maccontrol_signs(self) -> None:
        self._capture()
        result = self.adapter.handle_call(
            _openai_call(
                "call-scroll",
                {
                    "type": "scroll",
                    "x": 10,
                    "y": 11,
                    "scroll_x": 250,
                    "scroll_y": -120,
                    "keys": ["CONTROL", "OPTION", "COMMAND"],
                },
            )
        )
        args = self.fake.calls[-1][1]
        self.assertEqual(args["horizontal"], -2)
        self.assertEqual(args["vertical"], 1)
        self.assertEqual(args["modifiers"], ["ctrl", "alt", "cmd"])
        self.assertFalse(result.mcp_evidence["verified"])

    def test_openai_scroll_empty_or_missing_keys_keep_unmodified_shape(self) -> None:
        self._capture()
        for index, optional in enumerate(({"keys": None}, {"keys": []}, {})):
            with self.subTest(optional=optional):
                self.adapter.handle_call(
                    _openai_call(
                        f"call-scroll-unmodified-{index}",
                        {
                            "type": "scroll",
                            "x": 10,
                            "y": 11,
                            "scroll_x": 100,
                            "scroll_y": 0,
                            **optional,
                        },
                    )
                )
                self.assertEqual(self.fake.calls[-1][1]["action"], "scroll")
                self.assertNotIn("modifiers", self.fake.calls[-1][1])

    def test_openai_scroll_rejects_invalid_modifiers_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            ["HYPER"],
            ["SHIFT", "SHIFT"],
            ["META", "COMMAND"],
            ["SHIFT", "A"],
            "SHIFT",
            {"modifier": "SHIFT"},
            [None],
            [True],
        )
        for index, keys in enumerate(rejected):
            with self.subTest(keys=keys):
                with self.assertRaises(UnsupportedActionError):
                    self.adapter.handle_call(
                        _openai_call(
                            f"call-bad-scroll-modifier-{index}",
                            {
                                "type": "scroll",
                                "x": 10,
                                "y": 11,
                                "scroll_x": 100,
                                "scroll_y": 0,
                                "keys": keys,
                            },
                        )
                    )
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_openai_keypress_maps_one_key_and_modifier(self) -> None:
        self._capture()
        self.adapter.handle_call(
            _openai_call("call-click", {"type": "click", "button": "left", "x": 1, "y": 1})
        )
        self.adapter.handle_call(
            _openai_call("call-key", {"type": "keypress", "keys": ["CTRL", "ARROWLEFT"]})
        )
        self.assertEqual(self.fake.calls[-1][1]["key"], "left")
        self.assertEqual(self.fake.calls[-1][1]["modifiers"], ["ctrl"])

    def test_openai_click_and_double_click_map_modifier_keys(self) -> None:
        self._capture()
        self.adapter.handle_call(
            _openai_call(
                "call-shift-click",
                {"type": "click", "button": "left", "x": 1, "y": 2, "keys": ["SHIFT"]},
            )
        )
        click_args = self.fake.calls[-1][1]
        self.assertEqual(click_args["action"], "click")
        self.assertEqual(click_args["modifiers"], ["shift"])

        self.adapter.handle_call(
            _openai_call(
                "call-chord-double",
                {"type": "double_click", "x": 3, "y": 4, "keys": ["CTRL", "META"]},
            )
        )
        double_click_args = self.fake.calls[-1][1]
        self.assertEqual(double_click_args["action"], "double_click")
        self.assertEqual(double_click_args["modifiers"], ["ctrl", "cmd"])

    def test_openai_right_click_maps_modifiers_and_preserves_empty_shape(self) -> None:
        fake = FakeMCPTransport()
        timeline = OperationTimeline()
        adapter = OpenAIComputerAdapter(
            fake, app="OPENAI_RIGHT_MOD_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_call(_openai_call("OPENAI_RIGHT_MOD_SCREEN", {"type": "screenshot"}))
        screenshot_id = fake.latest_screenshot_id
        result = adapter.handle_call(
            _openai_call(
                "OPENAI_RIGHT_MOD_CALL_SENTINEL",
                {
                    "type": "click",
                    "button": "right",
                    "x": 21,
                    "y": 34,
                    "keys": ["CONTROL", "OPTION", "COMMAND"],
                },
            )
        )

        name, arguments, _timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "right_click")
        self.assertEqual((arguments["x"], arguments["y"]), (21, 34))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(arguments["modifiers"], ["ctrl", "alt", "cmd"])
        self.assertEqual(result.provider_output["call_id"], "OPENAI_RIGHT_MOD_CALL_SENTINEL")
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        evidence_json = json.dumps(result.mcp_evidence)
        for secret in (
            "OPENAI_RIGHT_MOD_CALL_SENTINEL", screenshot_id,
            '"x":21', '"y":34',
            '"modifiers"', '"ctrl"', '"cmd"',
        ):
            self.assertNotIn(secret, evidence_json)

        for index, optional in enumerate(({"keys": None}, {"keys": []}, {})):
            adapter.handle_call(
                _openai_call(f"OPENAI_RIGHT_EMPTY_SCREEN_{index}", {"type": "screenshot"})
            )
            adapter.handle_call(
                _openai_call(
                    f"OPENAI_RIGHT_EMPTY_CALL_{index}",
                    {"type": "click", "button": "right", "x": 12, "y": 13, **optional},
                )
            )
            self.assertEqual(fake.calls[-1][1]["action"], "right_click")
            self.assertNotIn("modifiers", fake.calls[-1][1])

        self.assertEqual(
            [event.action for event in timeline.replay()],
            [
                "screenshot", "right_click", "screenshot", "right_click",
                "screenshot", "right_click", "screenshot", "right_click",
            ],
        )
        exported = timeline.to_json()
        for secret in (
            "OPENAI_RIGHT_MOD_APP_SENTINEL", "OPENAI_RIGHT_MOD_CALL_SENTINEL",
            screenshot_id,
            '"x":', '"y":', '"modifiers"', '"keys"',
        ):
            self.assertNotIn(secret, exported)

    def test_openai_wheel_click_maps_to_screenshot_bound_middle_click(self) -> None:
        fake = FakeMCPTransport()
        timeline = OperationTimeline()
        adapter = OpenAIComputerAdapter(fake, app="OPENAI_MIDDLE_APP_SENTINEL", window_id=55, timeline=timeline)
        adapter.handle_call(_openai_call("OPENAI_MIDDLE_SCREEN", {"type": "screenshot"}))
        screenshot_id = fake.latest_screenshot_id

        result = adapter.handle_call(
            _openai_call(
                "OPENAI_MIDDLE_CALL_SENTINEL",
                {"type": "click", "button": "wheel", "x": 21, "y": 34, "keys": ["SHIFT", "META"]},
            )
        )

        name, arguments, _timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "middle_click")
        self.assertEqual((arguments["x"], arguments["y"]), (21, 34))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(arguments["modifiers"], ["shift", "cmd"])
        self.assertEqual(result.provider_output["call_id"], "OPENAI_MIDDLE_CALL_SENTINEL")
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "middle_click"],
        )
        exported = timeline.to_json()
        for secret in ("OPENAI_MIDDLE_APP_SENTINEL", "OPENAI_MIDDLE_CALL_SENTINEL", screenshot_id,
                       '"x":', '"y":', '"modifiers"'):
            self.assertNotIn(secret, exported)

    def test_openai_wheel_click_rejects_invalid_fields_and_modifiers_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            {"type": "click", "button": "back", "x": 1, "y": 2},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "extra": 1},
            {"type": "click", "button": "wheel", "x": 640, "y": 2},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "keys": ["HYPER"]},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "keys": ["META", "COMMAND"]},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "keys": ["SHIFT", "A"]},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "keys": "SHIFT"},
        )
        for index, action in enumerate(rejected):
            with self.subTest(action=action):
                with self.assertRaises(UnsupportedActionError):
                    self.adapter.handle_call(_openai_call(f"OPENAI_BAD_MIDDLE_{index}", action))
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_openai_drag_maps_path_and_optional_modifiers(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = OpenAIComputerAdapter(fake, app="TestApp", window_id=55, timeline=timeline)
        adapter.handle_call(_openai_call("drag-screen", {"type": "screenshot"}))

        result = adapter.handle_call(
            _openai_call(
                "drag-call",
                {
                    "type": "drag",
                    "path": [
                        {"x": 10, "y": 12},
                        {"x": 25, "y": 30},
                        {"x": 40, "y": 50},
                    ],
                    "keys": ["CONTROL", "META"],
                },
            )
        )
        self.assertEqual(result.provider_output["call_id"], "drag-call")
        name, arguments, timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "drag")
        self.assertEqual(
            {key: arguments[key] for key in ("x", "y", "to_x", "to_y")},
            {"x": 10, "y": 12, "to_x": 40, "to_y": 50},
        )
        self.assertEqual(arguments["path"], [{"x": 25, "y": 30}])
        self.assertEqual(arguments["modifiers"], ["ctrl", "cmd"])
        self.assertEqual(arguments["screenshot_id"], "synthetic-1")
        self.assertGreater(timeout, 0)

        adapter.handle_call(_openai_call("drag-screen-two", {"type": "screenshot"}))
        adapter.handle_call(
            _openai_call(
                "drag-straight",
                {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}]},
            )
        )
        self.assertNotIn("path", fake.calls[-1][1])
        self.assertNotIn("modifiers", fake.calls[-1][1])

        adapter.handle_call(_openai_call("drag-screen-cap", {"type": "screenshot"}))
        capped_path = [{"x": 5 + index, "y": 6 + index} for index in range(34)]
        adapter.handle_call(
            _openai_call("drag-cap", {"type": "drag", "path": capped_path})
        )
        self.assertEqual(len(fake.calls[-1][1]["path"]), 32)
        events = tuple(timeline.replay())
        self.assertEqual([event.action for event in events], ["screenshot", "drag", "screenshot", "drag", "screenshot", "drag"])
        exported = timeline.to_json()
        self.assertNotIn("drag-call", exported)
        self.assertNotIn("CONTROL", exported)
        self.assertNotIn("screenshot_id", exported)
        self.assertNotIn('"path"', exported)
        self.assertNotIn('"modifiers"', exported)
        self.assertNotIn('"x":', exported)
        self.assertNotIn('"y":', exported)

    def test_openai_drag_rejects_invalid_path_points_and_keys_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        path_too_long = [{"x": 10, "y": 10} for _ in range(35)]
        rejected = (
            {"type": "drag"},
            {"type": "drag", "path": [{"x": 1, "y": 2}]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "extra": 1},
            {"type": "drag", "path": ({"x": 1, "y": 2}, {"x": 3, "y": 4})},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4, "extra": 5}]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3}]},
            {"type": "drag", "path": [{"x": 1.0, "y": 2}, {"x": 3, "y": 4}]},
            {"type": "drag", "path": [{"x": True, "y": 2}, {"x": 3, "y": 4}]},
            {"type": "drag", "path": [{"x": -1, "y": 2}, {"x": 3, "y": 4}]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 640, "y": 4}]},
            {"type": "drag", "path": path_too_long},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": ["SHIFT", "SHIFT"]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": ["META", "COMMAND"]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": ["SHIFT", "A"]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": ["HYPER"]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": "SHIFT"},
        )
        for index, action in enumerate(rejected):
            with self.subTest(action=action):
                with self.assertRaises(UnsupportedActionError):
                    self.adapter.handle_call(_openai_call(f"call-bad-drag-{index}", action))
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_openai_move_maps_exact_coordinates_and_allows_only_empty_keys(self) -> None:
        self._capture()
        self.assertIn("move", self.adapter.supported_actions)
        result = self.adapter.handle_call(
            _openai_call(
                "call-move-null-keys",
                {"type": "move", "x": 21, "y": 34, "keys": None},
            )
        )
        arguments = self.fake.calls[-1][1]
        self.assertEqual(arguments["action"], "move")
        self.assertEqual((arguments["x"], arguments["y"]), (21, 34))
        self.assertEqual(arguments["screenshot_id"], "synthetic-1")
        self.assertNotIn("modifiers", arguments)
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])

        self._capture()
        self.adapter.handle_call(
            _openai_call("call-move-empty-keys", {"type": "move", "x": 40, "y": 50, "keys": []})
        )
        self.assertEqual(self.fake.calls[-1][1]["action"], "move")
        self.assertNotIn("modifiers", self.fake.calls[-1][1])

    def test_openai_move_rejects_invalid_fields_coordinates_and_nonempty_keys_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            {"type": "move", "y": 10},
            {"type": "move", "x": 10},
            {"type": "move", "x": 10, "y": 20, "extra": True},
            {"type": "move", "x": 10.0, "y": 20},
            {"type": "move", "x": 10, "y": True},
            {"type": "move", "x": -1, "y": 20},
            {"type": "move", "x": 10, "y": 480},
            {"type": "move", "x": 10, "y": 20, "keys": ["SHIFT"]},
            {"type": "move", "x": 10, "y": 20, "keys": "SHIFT"},
        )
        for index, action in enumerate(rejected):
            with self.subTest(action=action):
                with self.assertRaises(UnsupportedActionError):
                    self.adapter.handle_call(_openai_call(f"call-bad-move-{index}", action))
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_openai_mouse_modifier_aliases_map_and_duplicate_aliases_refuse_dispatch(self) -> None:
        self._capture()
        aliases = (
            ("CTRL", "ctrl"),
            ("CONTROL", "ctrl"),
            ("SHIFT", "shift"),
            ("ALT", "alt"),
            ("OPTION", "alt"),
            ("META", "cmd"),
            ("CMD", "cmd"),
            ("COMMAND", "cmd"),
            ("cOnTrOl", "ctrl"),
        )
        for index, (alias, canonical) in enumerate(aliases):
            with self.subTest(alias=alias):
                self.adapter.handle_call(
                    _openai_call(
                        f"call-mouse-alias-{index}",
                        {"type": "click", "button": "left", "x": 1, "y": 2, "keys": [alias]},
                    )
                )
                self.assertEqual(self.fake.calls[-1][1]["modifiers"], [canonical])

        calls_before = len(self.fake.calls)
        duplicate_aliases = (
            ("CTRL", "CONTROL"),
            ("ALT", "OPTION"),
            ("META", "COMMAND"),
            ("CMD", "command"),
        )
        for index, keys in enumerate(duplicate_aliases):
            with self.subTest(duplicate_aliases=keys):
                with self.assertRaises(UnsupportedActionError):
                    self.adapter.handle_call(
                        _openai_call(
                            f"call-duplicate-mouse-alias-{index}",
                            {"type": "double_click", "x": 1, "y": 2, "keys": list(keys)},
                        )
                    )
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_openai_empty_click_modifier_array_is_compatible(self) -> None:
        self._capture()
        self.adapter.handle_call(
            _openai_call(
                "call-empty-keys",
                {"type": "click", "button": "left", "x": 1, "y": 2, "keys": []},
            )
        )
        self.assertNotIn("modifiers", self.fake.calls[-1][1])

    def test_openai_mouse_modifiers_fail_closed_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            {"type": "click", "button": "left", "x": 1, "y": 2, "keys": ["HYPER"]},
            {"type": "double_click", "x": 1, "y": 2, "keys": ["CTRL", "CONTROL"]},
            {"type": "click", "button": "left", "x": 1, "y": 2, "keys": ["SHIFT", "A"]},
            {"type": "double_click", "x": 1, "y": 2, "keys": ["ENTER"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": ["HYPER"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": ["SUPER"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": ["META", "COMMAND"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": ["SHIFT", "A"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": "SHIFT"},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": {"modifier": "SHIFT"}},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": [True]},
        )
        for index, action in enumerate(rejected):
            with self.subTest(action=action):
                with self.assertRaises(UnsupportedActionError):
                    self.adapter.handle_call(_openai_call(f"call-bad-mouse-mod-{index}", action))
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_openai_click_then_type_batch_uses_fresh_tokens_and_returns_final_screenshot(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = OpenAIComputerAdapter(fake, app="TestApp", window_id=55, timeline=timeline)
        adapter.handle_call(_openai_call("batch-initial-screenshot", {"type": "screenshot"}))

        result = adapter.handle_call(
            _openai_call(
                "batch-click-type",
                {"type": "click", "button": "left", "x": 20, "y": 30},
                {"type": "type", "text": "BATCH_PRIVATE_TEXT_SENTINEL"},
            )
        )

        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "click", "type"])
        self.assertEqual(fake.calls[1][1]["screenshot_id"], "synthetic-1")
        self.assertEqual(fake.calls[2][1]["screenshot_id"], "synthetic-2")
        self.assertEqual(fake.calls[2][1]["text"], "BATCH_PRIVATE_TEXT_SENTINEL")
        self.assertEqual(result.provider_output["call_id"], "batch-click-type")
        self.assertEqual(result.provider_output["output"]["type"], "computer_screenshot")
        self.assertEqual(
            result.provider_output["output"]["image_url"],
            f"data:image/jpeg;base64,{fake.jpeg}",
        )
        self.assertEqual(result.mcp_evidence["action"], "type")
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "click", "type"])
        self.assertNotIn("BATCH_PRIVATE_TEXT_SENTINEL", timeline.to_json())
        self.assertNotIn("batch-click-type", timeline.to_json())

    def test_openai_batch_prevalidation_rejects_without_consuming_current_token(self) -> None:
        cases = (
            ("empty", []),
            (
                "over-limit",
                [{"type": "click", "button": "left", "x": 1, "y": 1}]
                * 17,
            ),
            (
                "screenshot-mid-batch",
                [
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "screenshot"},
                ],
            ),
            (
                "malformed-later-action",
                [
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "type", "text": "ok"},
                    {"type": "click", "button": "left", "x": 640, "y": 1},
                ],
            ),
        )
        for name, actions in cases:
            with self.subTest(case=name):
                fake = FakeMCPTransport()
                adapter = OpenAIComputerAdapter(fake, app="TestApp", window_id=55)
                adapter.handle_call(_openai_call(f"{name}-screenshot", {"type": "screenshot"}))
                current = adapter._screenshot
                with self.assertRaises(UnsupportedActionError):
                    adapter.handle_call(_openai_call(f"{name}-batch", *actions))
                self.assertEqual(len(fake.calls), 1)
                self.assertIs(adapter._screenshot, current)

        fake = FakeMCPTransport()
        adapter = OpenAIComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_call(_openai_call("prevalidation-reuse-screenshot", {"type": "screenshot"}))
        with self.assertRaises(UnsupportedActionError):
            adapter.handle_call(
                _openai_call(
                    "prevalidation-reuse-batch",
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "type", "text": "ok"},
                    {"type": "click", "button": "left", "x": 640, "y": 1},
                )
            )
        adapter.handle_call(
            _openai_call("prevalidation-token-still-usable", {"type": "click", "button": "left", "x": 2, "y": 2})
        )
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "click"])

    def test_openai_batch_accepts_exact_sixteen_action_limit(self) -> None:
        fake = FakeMCPTransport()
        adapter = OpenAIComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_call(_openai_call("sixteen-initial-screenshot", {"type": "screenshot"}))
        with patch("clients.maccontrol_computer.time.sleep") as sleep:
            result = adapter.handle_call(
                _openai_call("sixteen-waits", *([{"type": "wait"}] * 16))
            )
        self.assertEqual(sleep.call_count, 16)
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot"] * 17)
        self.assertEqual(result.provider_output["call_id"], "sixteen-waits")
        self.assertEqual(adapter._screenshot.screenshot_id, "synthetic-17")

    def test_openai_batch_checks_keyboard_readiness_before_each_action(self) -> None:
        fake = FakeMCPTransport()
        adapter = OpenAIComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_call(_openai_call("dynamic-ready-screenshot", {"type": "screenshot"}))
        with self.assertRaises(OpenAIComputerBatchError) as caught:
            adapter.handle_call(
                _openai_call(
                    "dynamic-ready-batch",
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "click", "button": "right", "x": 2, "y": 2},
                    {"type": "type", "text": "DYNAMIC_GATE_SENTINEL"},
                )
            )
        self.assertEqual(caught.exception.action_index, 3)
        self.assertEqual(caught.exception.completed_actions, 2)
        self.assertFalse(caught.exception.outcome_unknown)
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "click", "right_click"])

    def test_openai_partial_batch_failure_stops_invalidates_and_does_not_retry(self) -> None:
        fake = FakeMCPTransport()

        class FailOnTypeTransport:
            def __init__(self) -> None:
                self.calls: list[tuple[str, dict[str, Any], float]] = []

            def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                args = dict(arguments)
                self.calls.append((name, args, timeout))
                if args["action"] == "type":
                    raise TimeoutError("BATCH_PRIVATE_EXCEPTION_SENTINEL")
                return fake(name, args, timeout=timeout)

        transport = FailOnTypeTransport()
        adapter = OpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        adapter.handle_call(_openai_call("partial-initial-screenshot", {"type": "screenshot"}))
        with self.assertRaises(OpenAIComputerBatchError) as caught:
            adapter.handle_call(
                _openai_call(
                    "partial-batch",
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "type", "text": "BATCH_PRIVATE_TEXT_SENTINEL"},
                    {"type": "click", "button": "left", "x": 2, "y": 2},
                )
            )
        error = caught.exception
        self.assertEqual(error.action_index, 2)
        self.assertEqual(error.action_count, 3)
        self.assertEqual(error.completed_actions, 1)
        self.assertTrue(error.outcome_unknown)
        self.assertTrue(error.timed_out)
        self.assertIn("action 2 of 3", str(error))
        self.assertIn("1 earlier action(s) completed", str(error))
        self.assertIn("UI effects remain unverified", str(error))
        self.assertNotIn("BATCH_PRIVATE_EXCEPTION_SENTINEL", str(error))
        self.assertNotIn("BATCH_PRIVATE_TEXT_SENTINEL", str(error))
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "type"])
        calls_after_failure = len(transport.calls)
        with self.assertRaises(StaleScreenshotError):
            adapter.handle_call(
                _openai_call("partial-batch-no-retry", {"type": "click", "button": "left", "x": 2, "y": 2})
            )
        self.assertEqual(len(transport.calls), calls_after_failure)

    def test_openai_batch_stops_before_coordinates_when_image_space_changes(self) -> None:
        fake = FakeMCPTransport()

        class ResizeAfterScreenshotTransport:
            def __init__(self) -> None:
                self.calls: list[dict[str, Any]] = []

            def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                args = dict(arguments)
                self.calls.append(args)
                if args["action"] == "click":
                    fake.width = 800
                    fake.jpeg = base64.b64encode(_synthetic_jpeg(800, 480)).decode("ascii")
                return fake(name, args, timeout=timeout)

        transport = ResizeAfterScreenshotTransport()
        adapter = OpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        adapter.handle_call(_openai_call("resize-initial-screenshot", {"type": "screenshot"}))
        with self.assertRaises(OpenAIComputerBatchError) as caught:
            adapter.handle_call(
                _openai_call(
                    "resize-batch",
                    {"type": "click", "button": "left", "x": 10, "y": 10},
                    {"type": "move", "x": 20, "y": 20},
                )
            )
        self.assertTrue(caught.exception.fresh_observation_required)
        self.assertEqual(caught.exception.action_index, 2)
        self.assertEqual(caught.exception.completed_actions, 1)
        self.assertIn("No later actions were dispatched", str(caught.exception))
        self.assertIn("no retry was attempted", str(caught.exception))
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([call["action"] for call in transport.calls], ["screenshot", "click"])

    def test_openai_rejects_unsupported_and_malformed_actions_before_mcp(self) -> None:
        self._capture()
        unsupported = (
            {"type": "drag", "path": [{"x": 1, "y": 2}]},
            {"type": "click", "button": "left", "x": 640, "y": 1},
            {"type": "scroll", "x": 1, "y": 2, "scroll_y": 100},
        )
        for index, action in enumerate(unsupported):
            with self.subTest(action=action):
                with self.assertRaises(UnsupportedActionError):
                    self.adapter.handle_call(_openai_call(f"call-bad-{index}", action))
        self.assertEqual(len(self.fake.calls), 1)

    def test_openai_pending_safety_checks_fail_closed(self) -> None:
        missing = _openai_call("call-safety-missing", {"type": "screenshot"})
        missing.pop("pending_safety_checks")
        with self.assertRaises(UnsupportedActionError):
            self.adapter.handle_call(missing)
        with self.assertRaises(UnsupportedActionError):
            self.adapter.handle_call(
                {
                    **_openai_call("call-safety-pending", {"type": "screenshot"}),
                    "pending_safety_checks": [{"id": "safety-1", "code": "confirm"}],
                }
            )
        self.assertEqual(self.fake.calls, [])

    def test_keyboard_ready_gate_and_server_reported_state(self) -> None:
        self._capture()
        with self.assertRaises(UnsupportedActionError):
            self.adapter.handle_call(
                _openai_call("call-premature-type", {"type": "type", "text": "no"})
            )
        self.adapter.handle_call(
            _openai_call("call-right", {"type": "click", "button": "right", "x": 5, "y": 5})
        )
        with self.assertRaises(UnsupportedActionError):
            self.adapter.handle_call(
                _openai_call("call-still-not-ready", {"type": "keypress", "keys": ["TAB"]})
            )

    def test_timeout_consumes_token_and_is_never_retried(self) -> None:
        self._capture()
        self.fake.raise_next = TimeoutError("synthetic timeout")
        with self.assertRaises(MCPDispatchError) as caught:
            self.adapter.handle_call(
                _openai_call("call-timeout", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        self.assertTrue(caught.exception.timed_out)
        self.assertTrue(caught.exception.outcome_unknown)
        calls_after_timeout = len(self.fake.calls)
        with self.assertRaises(StaleScreenshotError):
            self.adapter.handle_call(
                _openai_call("call-after-timeout", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        self.assertEqual(len(self.fake.calls), calls_after_timeout)

    def test_stale_server_token_is_not_retried(self) -> None:
        self._capture()
        self.fake.revoke_token()
        with self.assertRaises(MCPDispatchError):
            self.adapter.handle_call(
                _openai_call("call-stale", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        calls_after_stale = len(self.fake.calls)
        with self.assertRaises(StaleScreenshotError):
            self.adapter.handle_call(
                _openai_call("call-no-retry", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        self.assertEqual(len(self.fake.calls), calls_after_stale)

    def test_posted_response_with_wrong_evidence_is_rejected(self) -> None:
        self._capture()
        self.fake.metadata_override = {"delivered": True}
        with self.assertRaises(MCPProtocolError) as caught:
            self.adapter.handle_call(
                _openai_call("call-wrong-evidence", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        self.assertTrue(caught.exception.outcome_unknown)
        self.assertIn("Do not resend it", str(caught.exception))
        self.assertTrue(self.adapter._seen_provider_ids)
        with self.assertRaises(StaleScreenshotError):
            self.adapter.handle_call(
                _openai_call("call-not-retried", {"type": "click", "button": "left", "x": 1, "y": 1})
            )

    def test_only_the_code_for_an_unverified_input_is_accepted(self) -> None:
        click = {"type": "click", "button": "left", "x": 1, "y": 1}
        for code in (None, "OUTCOME_UNKNOWN"):
            with self.subTest(code=code):
                fake = FakeMCPTransport()
                adapter = OpenAIComputerAdapter(fake, app="TestApp")
                adapter.handle_call(_openai_call("screen", {"type": "screenshot"}))
                fake.metadata_override = {"code": code}
                adapter.handle_call(_openai_call("first", click))
                adapter.handle_call(_openai_call("next", click))
                self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "click", "click"])
        for override in ({"code": "STALE_SCREENSHOT"}, {"code": "outcome_unknown"}, {"code": True}, {"code": []},
                         {"screenshot_id": None}):
            with self.subTest(override=override):
                fake = FakeMCPTransport()
                adapter = OpenAIComputerAdapter(fake, app="TestApp")
                adapter.handle_call(_openai_call("screen", {"type": "screenshot"}))
                fake.metadata_override = override
                with self.assertRaises(MCPProtocolError) as caught:
                    adapter.handle_call(_openai_call("click", click))
                self.assertTrue(caught.exception.outcome_unknown)
                with self.assertRaises(StaleScreenshotError):
                    adapter.handle_call(_openai_call("again", click))

    def test_target_or_keyboard_transition_mismatch_is_unknown_and_consumes_token(self) -> None:
        self._capture()
        self.fake.metadata_override = {"window_id": 56}
        with self.assertRaises(MCPProtocolError) as target_error:
            self.adapter.handle_call(
                _openai_call("call-wrong-window", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        self.assertTrue(target_error.exception.outcome_unknown)
        calls_after_target_error = len(self.fake.calls)
        with self.assertRaises(StaleScreenshotError):
            self.adapter.handle_call(
                _openai_call("call-window-no-retry", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        self.assertEqual(len(self.fake.calls), calls_after_target_error)

        fresh_transport = FakeMCPTransport()
        fresh_adapter = OpenAIComputerAdapter(fresh_transport, app="TestApp", window_id=55)
        fresh_adapter.handle_call(_openai_call("call-ready-screen", {"type": "screenshot"}))
        fresh_transport.metadata_override = {"keyboard_ready": True}
        with self.assertRaises(MCPProtocolError) as ready_error:
            fresh_adapter.handle_call(_openai_call("call-ready-drag", {
                "type": "drag", "path": [{"x": 1, "y": 1}, {"x": 9, "y": 9}],
            }))
        self.assertTrue(ready_error.exception.outcome_unknown)

    def test_click_in_a_floating_window_succeeds_but_keeps_typing_blocked(self) -> None:
        click = {"type": "click", "button": "left", "x": 1, "y": 1}
        fake = FakeMCPTransport()
        fake.metadata_extra = {"keyboard_ready": False}
        openai = OpenAIComputerAdapter(fake, app="TestApp")
        openai.handle_call(_openai_call("screen", {"type": "screenshot"}))
        for call_id, action in (("click", click), ("double", {"type": "double_click", "x": 1, "y": 1}),
                                ("next", click)):
            result = openai.handle_call(_openai_call(call_id, action))
            self.assertIs(result.mcp_evidence["keyboard_ready"], False)
        with self.assertRaises(UnsupportedActionError):
            openai.handle_call(_openai_call("type", {"type": "type", "text": "x"}))
        self.assertEqual([call[1]["action"] for call in fake.calls],
                         ["screenshot", "click", "double_click", "click"])

        fake = FakeMCPTransport()
        fake.metadata_extra = {"keyboard_ready": False}
        claude = AnthropicComputerAdapter(fake, app="TestApp")
        claude.handle_response(_anthropic_response(_anthropic_call("screen", "screenshot", {})))
        result = claude.handle_response(_anthropic_response(
            _anthropic_call("click", "left_click", {"coordinate": [1, 1]})))
        self.assertFalse(result.provider_output[0].get("is_error", False))
        typed = claude.handle_response(_anthropic_response(_anthropic_call("type", "type", {"text": "x"})))
        self.assertTrue(typed.provider_output[0]["is_error"])
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "click"])

    def test_opt_in_timeline_records_static_events_without_provider_or_image_data(self) -> None:
        image_marker = b"JPEG_IMAGE_BYTES_SENTINEL"
        fake = FakeMCPTransport(
            width=60000,
            height=50000,
            window_id=27182818,
            image_marker=image_marker,
        )
        fake.screenshot_id_prefix = "SCREENSHOT_ID_SENTINEL"
        fake.metadata_extra = {
            "ocr_text": "OCR_TEXT_SENTINEL",
            "provider_tool_id": "RESPONSE_TOOL_ID_SENTINEL",
            "coordinate_hint": "COORDINATE_RESPONSE_SENTINEL",
            "modifier_hint": "MODIFIER_RESPONSE_SENTINEL",
            "key_name_hint": "KEY_NAME_SENTINEL",
            "verification_claim": "VERIFICATION_CLAIM_SENTINEL",
            "delivery_claim": "DELIVERY_CLAIM_SENTINEL",
        }
        fake.response_extra = {
            "response_body": "RESPONSE_BODY_SENTINEL",
            "url": "RESPONSE_URL_SENTINEL",
        }
        timeline = OperationTimeline()
        adapter = OpenAIComputerAdapter(
            fake,
            app="APP_IDENTIFIER_SENTINEL",
            window_id=fake.window_id,
            timeline=timeline,
        )

        screenshot_call = _openai_call(
            "PROVIDER_CALL_ID_SCREENSHOT_SENTINEL",
            {"type": "screenshot"},
        )
        screenshot_call.update({"url": "URL_SENTINEL", "origin": "ORIGIN_SENTINEL"})
        adapter.handle_call(screenshot_call)

        click_call = _openai_call(
            "PROVIDER_CALL_ID_CLICK_SENTINEL",
            {"type": "click", "button": "left", "x": 54321, "y": 45678, "keys": ["SHIFT"]},
        )
        click_call["modifier_value"] = "MODIFIER_SENTINEL"
        adapter.handle_call(click_call)
        adapter.handle_call(
            _openai_call(
                "PROVIDER_CALL_ID_TYPE_SENTINEL",
                {"type": "type", "text": "INPUT_TEXT_SENTINEL"},
            )
        )
        adapter.handle_call(
            _openai_call(
                "PROVIDER_CALL_ID_KEY_SENTINEL",
                {"type": "keypress", "keys": ["CTRL", "K"]},
            )
        )

        events = tuple(timeline.replay())
        serialized = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in events], sort_keys=True)
        self.assertEqual([event.action for event in events], ["screenshot", "click", "type", "key"])
        self.assertTrue(all(event.operation_path == "computer_use_visual" for event in events))
        self.assertTrue(all(event.state == "transport_returned" for event in events))
        for event in events:
            self.assertEqual(
                set(event.as_dict()),
                {"sequence", "operation_path", "call_kind", "step_kind", "action", "duration_ms", "state"},
            )
            self.assertIs(type(event.duration_ms), int)
        secrets = (
            "APP_IDENTIFIER_SENTINEL", str(fake.window_id),
            "PROVIDER_CALL_ID_SCREENSHOT_SENTINEL", "PROVIDER_CALL_ID_CLICK_SENTINEL",
            "PROVIDER_CALL_ID_TYPE_SENTINEL", "PROVIDER_CALL_ID_KEY_SENTINEL",
            "RESPONSE_TOOL_ID_SENTINEL", "54321", "45678", "SHIFT", "shift", "CTRL", "K",
            "INPUT_TEXT_SENTINEL", "MODIFIER_SENTINEL", "URL_SENTINEL", "ORIGIN_SENTINEL",
            "RESPONSE_URL_SENTINEL", "SCREENSHOT_ID_SENTINEL", "JPEG_IMAGE_BYTES_SENTINEL",
            base64.b64encode(image_marker).decode("ascii"), fake.jpeg,
            "OCR_TEXT_SENTINEL", "COORDINATE_RESPONSE_SENTINEL", "MODIFIER_RESPONSE_SENTINEL",
            "KEY_NAME_SENTINEL", "RESPONSE_BODY_SENTINEL", "VERIFICATION_CLAIM_SENTINEL",
            "DELIVERY_CLAIM_SENTINEL",
        )
        for secret in secrets:
            self.assertNotIn(secret, serialized)
            self.assertNotIn(secret, replayed)
        self.assertNotIn("verified", serialized)
        self.assertNotIn("delivered", serialized)

    def test_timeline_marks_raised_and_timeout_transports_without_raw_errors_or_retries(self) -> None:
        fake = FakeMCPTransport()
        timeline = OperationTimeline()
        adapter = OpenAIComputerAdapter(fake, app="TestApp", window_id=55, timeline=timeline)
        adapter.handle_call(_openai_call("screen-before-timeout", {"type": "screenshot"}))

        fake.raise_next = TimeoutError("TIMEOUT_RAW_SENTINEL")
        calls_before = len(fake.calls)
        with self.assertRaises(MCPDispatchError) as timeout_error:
            adapter.handle_call(
                _openai_call("click-timeout", {"type": "click", "button": "left", "x": 3, "y": 4})
            )
        self.assertTrue(timeout_error.exception.timed_out)
        self.assertTrue(timeout_error.exception.outcome_unknown)
        self.assertEqual(len(fake.calls), calls_before + 1)

        adapter.handle_call(_openai_call("screen-after-timeout", {"type": "screenshot"}))
        fake.raise_next = RuntimeError("RAW_EXCEPTION_SENTINEL")
        with self.assertRaises(MCPDispatchError):
            adapter.handle_call(_openai_call("screenshot-error", {"type": "screenshot"}))

        events = tuple(timeline.replay())
        self.assertEqual(
            [event.state for event in events],
            ["transport_returned", "transport_raised", "transport_returned", "transport_raised"],
        )
        self.assertEqual(
            [event.failure_kind for event in events],
            [None, "timeout", None, "transport_error"],
        )
        serialized = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in events], sort_keys=True)
        for secret in ("TIMEOUT_RAW_SENTINEL", "RAW_EXCEPTION_SENTINEL"):
            self.assertNotIn(secret, serialized)
            self.assertNotIn(secret, replayed)
        self.assertEqual(len(fake.calls), 4)

    def test_interrupted_transport_is_rethrown_and_recorded_without_raw_details(self) -> None:
        fake = FakeMCPTransport()
        raised = KeyboardInterrupt("INTERRUPTION_MESSAGE_SENTINEL")
        fake.raise_next = raised
        timeline = OperationTimeline()
        adapter = OpenAIComputerAdapter(fake, app="APP_SENTINEL", timeline=timeline)

        with self.assertRaises(KeyboardInterrupt) as caught:
            adapter.handle_call(_openai_call("CALL_ID_SENTINEL", {"type": "screenshot"}))

        self.assertIs(caught.exception, raised)
        self.assertEqual(len(fake.calls), 1)
        event = next(timeline.replay())
        self.assertEqual(event.failure_kind, "interrupted")
        self.assertEqual(event.state, "transport_raised")
        serialized = timeline.to_json()
        for secret in ("INTERRUPTION_MESSAGE_SENTINEL", "KeyboardInterrupt", "APP_SENTINEL", "CALL_ID_SENTINEL"):
            self.assertNotIn(secret, serialized)

    def test_returned_mcp_error_is_not_classified_as_transport_failure(self) -> None:
        fake = FakeMCPTransport()
        fake.error_next = True
        timeline = OperationTimeline()
        adapter = OpenAIComputerAdapter(fake, app="TestApp", timeline=timeline)

        with self.assertRaises(MCPDispatchError):
            adapter.handle_call(_openai_call("returned-error", {"type": "screenshot"}))

        event = next(timeline.replay())
        self.assertEqual(event.state, "transport_returned")
        self.assertIsNone(event.failure_kind)

    def test_full_or_failing_recorder_does_not_change_transport_behavior(self) -> None:
        full_timeline = OperationTimeline()
        for _ in range(MAX_EVENTS):
            full_timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        full_fake = FakeMCPTransport()
        full_adapter = OpenAIComputerAdapter(
            full_fake, app="TestApp", window_id=55, timeline=full_timeline
        )
        result = full_adapter.handle_call(_openai_call("full-timeline", {"type": "screenshot"}))
        self.assertEqual(len(full_fake.calls), 1)
        self.assertEqual(result.provider_output["output"]["type"], "computer_screenshot")
        self.assertEqual(len(full_timeline), MAX_EVENTS)

        failing_timeline = OperationTimeline()
        failing_fake = FakeMCPTransport()
        failing_adapter = OpenAIComputerAdapter(
            failing_fake, app="TestApp", window_id=55, timeline=failing_timeline
        )
        with patch.object(
            OperationTimeline,
            "record_computer_use_call",
            side_effect=RuntimeError("RECORDER_FAILURE_SENTINEL"),
        ):
            result = failing_adapter.handle_call(
                _openai_call("failing-recorder", {"type": "screenshot"})
            )
        self.assertEqual(len(failing_fake.calls), 1)
        self.assertEqual(result.provider_output["output"]["type"], "computer_screenshot")
        self.assertEqual(len(failing_timeline), 0)


class AnthropicAdapterTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fake = FakeMCPTransport()
        self.adapter = AnthropicComputerAdapter(self.fake, app="TestApp", window_id=55)

    def _capture(self) -> None:
        tool_id = f"tool-screen-{len(self.fake.calls)}"
        result = self.adapter.handle_response(_anthropic_response(_anthropic_call(tool_id, "screenshot", {})))
        self.assertEqual(result.provider_output[0]["tool_use_id"], tool_id)
        self.assertEqual(result.provider_output[0]["toolset_name"], "computer")
        self.assertTrue(any(block.get("type") == "image" for block in result.provider_output[0]["content"]))

    def test_toolset_disables_every_unsupported_member(self) -> None:
        definition = self.adapter.toolset_definition()
        self.assertEqual(definition["type"], ANTHROPIC_TOOLSET)
        self.assertIn("left_click_drag", self.adapter.supported_actions)
        self.assertIn("middle_click", self.adapter.supported_actions)
        self.assertIn("triple_click", self.adapter.supported_actions)
        self.assertIn("mouse_move", self.adapter.supported_actions)
        self.assertIn("left_mouse_down", self.adapter.supported_actions)
        self.assertIn("left_mouse_up", self.adapter.supported_actions)
        self.assertIn("zoom", self.adapter.supported_actions)
        self.assertIn("wait", self.adapter.supported_actions)
        self.assertIn("hold_key", self.adapter.supported_actions)
        self.assertEqual(
            set(definition["configs"]),
            {
                "cursor_position",
            },
        )
        self.assertNotIn("left_mouse_down", definition["configs"])
        self.assertNotIn("left_mouse_up", definition["configs"])
        self.assertNotIn("zoom", definition["configs"])
        self.assertNotIn("left_click_drag", definition["configs"])
        self.assertNotIn("middle_click", definition["configs"])
        self.assertNotIn("triple_click", definition["configs"])
        self.assertNotIn("mouse_move", definition["configs"])
        self.assertNotIn("wait", definition["configs"])
        self.assertNotIn("hold_key", definition["configs"])
        self.assertTrue(all(config == {"enabled": False} for config in definition["configs"].values()))

    def test_wait_invalidates_sleeps_and_dispatches_only_fresh_screenshots(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(
            fake, app="ANTHROPIC_WAIT_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_WAIT_INITIAL", "screenshot", {}))
        )
        sleep_calls: list[float] = []

        def mocked_sleep(seconds: float) -> None:
            sleep_calls.append(seconds)
            self.assertIsNone(adapter._screenshot)

        with patch("clients.maccontrol_computer.time.sleep", side_effect=mocked_sleep) as sleep:
            for index, seconds in enumerate((0, 1.25, 300)):
                old_token = adapter._screenshot.screenshot_id
                calls_before = len(fake.calls)
                result = adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ANTHROPIC_WAIT_TOOL_{index}", "wait", {"duration": seconds}
                        )
                    )
                )
                self.assertEqual(len(fake.calls), calls_before + 1)
                self.assertEqual(fake.calls[-1][1]["action"], "screenshot")
                self.assertNotIn("duration", fake.calls[-1][1])
                self.assertNotEqual(adapter._screenshot.screenshot_id, old_token)
                self.assertEqual(result.provider_output[0]["tool_use_id"], f"ANTHROPIC_WAIT_TOOL_{index}")
                self.assertNotIn("is_error", result.provider_output[0])
                self.assertTrue(any(
                    block.get("type") == "image"
                    for block in result.provider_output[0]["content"]
                ))

        self.assertEqual(sleep_calls, [0.0, 1.25, 300.0])
        self.assertEqual(sleep.call_count, 3)
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot"] * 4)
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot"] * 4)
        exported = timeline.to_json()
        for secret in (
            "ANTHROPIC_WAIT_APP_SENTINEL", "ANTHROPIC_WAIT_INITIAL", "ANTHROPIC_WAIT_TOOL_",
            "screenshot_id", '"duration"', '"wait"',
        ):
            self.assertNotIn(secret, exported)

    def test_wait_rejects_invalid_duration_before_sleep_or_dispatch(self) -> None:
        self._capture()
        current = self.adapter._screenshot
        calls_before = len(self.fake.calls)
        invalid_inputs = (
            {},
            {"duration": None},
            {"duration": True},
            {"duration": "1"},
            {"duration": []},
            {"duration": float("nan")},
            {"duration": float("inf")},
            {"duration": -float("inf")},
            {"duration": -0.01},
            {"duration": 300.01},
            {"duration": 10**1000},
            {"duration": 1, "extra": "WAIT_EXTRA_SENTINEL"},
        )
        with patch("clients.maccontrol_computer.time.sleep") as sleep:
            for index, tool_input in enumerate(invalid_inputs):
                with self.subTest(tool_input=tool_input):
                    result = self.adapter.handle_response(
                        _anthropic_response(
                            _anthropic_call(f"ANTHROPIC_BAD_WAIT_{index}", "wait", tool_input)
                        )
                    )
                    self.assertTrue(result.provider_output[0]["is_error"])
        sleep.assert_not_called()
        self.assertEqual(len(self.fake.calls), calls_before)
        self.assertIs(self.adapter._screenshot, current)

    def test_wait_screenshot_timeout_is_not_retried(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55, timeline=timeline)
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_WAIT_TIMEOUT_SCREEN", "screenshot", {}))
        )
        old_token = adapter._screenshot.screenshot_id

        def fail_transport_after_wait(seconds: float) -> None:
            self.assertEqual(seconds, 0.5)
            self.assertIsNone(adapter._screenshot)
            fake.raise_next = TimeoutError("ANTHROPIC_WAIT_TIMEOUT_SENTINEL")

        with patch("clients.maccontrol_computer.time.sleep", side_effect=fail_transport_after_wait):
            result = adapter.handle_response(
                _anthropic_response(
                    _anthropic_call("ANTHROPIC_WAIT_TIMEOUT_CALL", "wait", {"duration": 0.5})
                )
            )

        self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "screenshot"])
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "screenshot"])
        self.assertEqual(tuple(timeline.replay())[-1].failure_kind, "timeout")
        exported = timeline.to_json()
        self.assertNotIn("ANTHROPIC_WAIT_TIMEOUT_CALL", exported)
        self.assertNotIn("ANTHROPIC_WAIT_TIMEOUT_SENTINEL", exported)
        self.assertNotIn("wait", exported)
        self.assertEqual(old_token, fake.latest_screenshot_id)

    def test_triple_click_maps_screenshot_coordinates_modifiers_and_timeline(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(
            fake, app="ANTHROPIC_TRIPLE_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_TRIPLE_SCREEN", "screenshot", {}))
        )
        screenshot_id = fake.latest_screenshot_id

        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ANTHROPIC_TRIPLE_TOOL_SENTINEL",
                    "triple_click",
                    {"coordinate": [31, 42], "text": "ctrl+super"},
                )
            )
        )

        self.assertEqual(len(fake.calls), 2)
        name, arguments, _timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "triple_click")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(arguments["modifiers"], ["ctrl", "cmd"])
        self.assertEqual(result.provider_output[0]["tool_use_id"], "ANTHROPIC_TRIPLE_TOOL_SENTINEL")
        self.assertTrue(any(block.get("type") == "image" for block in result.provider_output[0]["content"]))
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "triple_click"])
        serialized = timeline.to_json()
        for secret in (
            "ANTHROPIC_TRIPLE_APP_SENTINEL", "ANTHROPIC_TRIPLE_TOOL_SENTINEL", screenshot_id,
            '"x":', '"y":', '"modifiers"', "ctrl+super",
        ):
            self.assertNotIn(secret, serialized)

    def test_triple_click_rejects_bad_coordinates_and_modifiers_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            {},
            {"coordinate": [31]},
            {"coordinate": [31, 42, 0]},
            {"coordinate": [640, 42]},
            {"coordinate": [31, True]},
            {"coordinate": [31.0, 42]},
            {"coordinate": [31, 42], "extra": "sentinel"},
            {"coordinate": [31, 42], "text": "hyper"},
            {"coordinate": [31, 42], "text": "shift+shift"},
            {"coordinate": [31, 42], "text": "shift+enter"},
            {"coordinate": [31, 42], "text": ["shift"]},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(f"ANTHROPIC_BAD_TRIPLE_{index}", "triple_click", tool_input)
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_mouse_move_maps_screenshot_coordinate_and_records_move(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(
            fake, app="ANTHROPIC_MOVE_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(_anthropic_response(_anthropic_call("ANTHROPIC_MOVE_SCREEN", "screenshot", {})))
        screenshot_id = fake.latest_screenshot_id

        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ANTHROPIC_MOVE_TOOL_SENTINEL",
                    "mouse_move",
                    {"coordinate": [31, 42]},
                )
            )
        )

        self.assertEqual(len(fake.calls), 2)
        name, arguments, _timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "move")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertNotIn("modifiers", arguments)
        self.assertEqual(result.provider_output[0]["tool_use_id"], "ANTHROPIC_MOVE_TOOL_SENTINEL")
        self.assertTrue(any(block.get("type") == "image" for block in result.provider_output[0]["content"]))
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "move"])
        serialized = timeline.to_json()
        for secret in (
            "ANTHROPIC_MOVE_APP_SENTINEL", "ANTHROPIC_MOVE_TOOL_SENTINEL", screenshot_id,
            '"x":', '"y":', '"coordinate"',
        ):
            self.assertNotIn(secret, serialized)

    def test_mouse_move_rejects_invalid_coordinates_and_extra_fields_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            {},
            {"coordinate": [31]},
            {"coordinate": [31, 42, 0]},
            {"coordinate": [640, 42]},
            {"coordinate": [31, True]},
            {"coordinate": [31.0, 42]},
            {"coordinate": [31, 42], "text": "shift"},
            {"coordinate": [31, 42], "modifiers": ["shift"]},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(f"ANTHROPIC_BAD_MOVE_{index}", "mouse_move", tool_input)
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_segmented_left_mouse_gesture_stages_then_dispatches_one_click_or_drag(self) -> None:
        for gesture, moves, expected_action, expected_path in (
            ("click", (), "click", None),
            ("drag", ((20, 30), (31, 41)), "drag", [{"x": 20, "y": 30}]),
        ):
            with self.subTest(gesture=gesture):
                fake = FakeMCPTransport()
                timeline = OperationTimeline()
                adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55, timeline=timeline)
                adapter.handle_response(_anthropic_response(_anthropic_call(f"{gesture}-screen", "screenshot", {})))
                adapter.handle_response(
                    _anthropic_response(_anthropic_call(f"{gesture}-cursor", "mouse_move", {"coordinate": [10, 20]}))
                )
                gesture_token = adapter._screenshot.screenshot_id
                calls_before_down = len(fake.calls)

                down = adapter.handle_response(
                    _anthropic_response(_anthropic_call(f"{gesture}-down", "left_mouse_down", {}))
                )
                self.assertEqual(len(fake.calls), calls_before_down)
                self.assertEqual(down.mcp_evidence, {})
                self.assertEqual(down.provider_output[0]["content"], [{"type": "text", "text": "No mouse input was sent."}])

                for index, point in enumerate(moves):
                    staged = adapter.handle_response(
                        _anthropic_response(
                            _anthropic_call(f"{gesture}-move-{index}", "mouse_move", {"coordinate": list(point)})
                        )
                    )
                    self.assertEqual(len(fake.calls), calls_before_down)
                    self.assertEqual(staged.mcp_evidence, {})
                    self.assertNotIn("is_error", staged.provider_output[0])

                completed = adapter.handle_response(
                    _anthropic_response(_anthropic_call(f"{gesture}-up", "left_mouse_up", {}))
                )
                self.assertEqual(len(fake.calls), calls_before_down + 1)
                arguments = fake.calls[-1][1]
                self.assertEqual(arguments["action"], expected_action)
                self.assertEqual(arguments["screenshot_id"], gesture_token)
                self.assertEqual((arguments["x"], arguments["y"]), (10, 20))
                if expected_action == "drag":
                    self.assertEqual((arguments["to_x"], arguments["to_y"]), (31, 41))
                    self.assertEqual(arguments["path"], expected_path)
                else:
                    self.assertNotIn("path", arguments)
                    self.assertNotIn("to_x", arguments)
                self.assertNotIn("is_error", completed.provider_output[0])
                self.assertTrue(completed.mcp_evidence["event_posted"])
                self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "move", expected_action])
                serialized = timeline.to_json()
                self.assertNotIn(gesture_token, serialized)
                self.assertNotIn('"coordinate"', serialized)

    def test_segmented_gesture_stage_clears_state_on_unexpected_base_exception(self) -> None:
        class InjectedBaseException(BaseException):
            pass

        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(_anthropic_response(_anthropic_call("interrupt-screen", "screenshot", {})))
        adapter.handle_response(
            _anthropic_response(_anthropic_call("interrupt-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        calls_before = len(fake.calls)
        with patch.object(adapter, "_tool_result", side_effect=InjectedBaseException("synthetic interrupt")):
            with self.assertRaises(InjectedBaseException):
                adapter.handle_response(
                    _anthropic_response(_anthropic_call("interrupt-down", "left_mouse_down", {}))
                )
        self.assertEqual(len(fake.calls), calls_before)
        self.assertIsNone(adapter._pending_mouse_gesture)
        self.assertIsNone(adapter._virtual_cursor)

    def test_segmented_left_mouse_gesture_rejects_invalid_state_and_batch_without_dispatch(self) -> None:
        # A physical start position is never queried: a successful virtual move is required.
        no_cursor_fake = FakeMCPTransport()
        no_cursor = AnthropicComputerAdapter(no_cursor_fake, app="TestApp", window_id=55)
        no_cursor.handle_response(_anthropic_response(_anthropic_call("no-cursor-screen", "screenshot", {})))
        rejected = no_cursor.handle_response(
            _anthropic_response(_anthropic_call("no-cursor-down", "left_mouse_down", {}))
        )
        self.assertTrue(rejected.provider_output[0]["is_error"])
        self.assertEqual([call[1]["action"] for call in no_cursor_fake.calls], ["screenshot"])

        for failure in ("orphan-up", "duplicate-down", "interposed-click", "bad-move", "bad-down-shape", "bad-up-shape", "expired", "stale-token", "stale-target", "stale-size", "too-many"):
            with self.subTest(failure=failure):
                fake = FakeMCPTransport()
                adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
                adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-screen", "screenshot", {})))
                adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-cursor", "mouse_move", {"coordinate": [10, 20]})))
                calls_before = len(fake.calls)
                if failure == "orphan-up":
                    result = adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-action", "left_mouse_up", {})))
                elif failure == "bad-down-shape":
                    result = adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-action", "left_mouse_down", {"coordinate": [1, 2]})))
                else:
                    adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-down", "left_mouse_down", {})))
                    if failure == "duplicate-down":
                        result = adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-action", "left_mouse_down", {})))
                    elif failure == "interposed-click":
                        result = adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-action", "left_click", {"coordinate": [1, 2]})))
                    elif failure == "bad-move":
                        result = adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-action", "mouse_move", {"coordinate": [640, 2]})))
                    elif failure == "bad-up-shape":
                        result = adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-action", "left_mouse_up", {"coordinate": [1, 2]})))
                    elif failure == "expired":
                        adapter._pending_mouse_gesture.expires_at = 0
                        result = adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-action", "left_mouse_up", {})))
                    elif failure.startswith("stale-"):
                        current = adapter._screenshot
                        if failure == "stale-token":
                            adapter._screenshot = replace(current, screenshot_id="unexpected-token")
                        elif failure == "stale-target":
                            adapter._target = replace(adapter._target, pid=9999)
                        else:
                            adapter._screenshot = replace(current, width=current.width + 1)
                        result = adapter.handle_response(_anthropic_response(_anthropic_call(f"{failure}-action", "left_mouse_up", {})))
                    else:
                        result = None
                        for index in range(_MAX_DRAG_WAYPOINTS + 2):
                            result = adapter.handle_response(
                                _anthropic_response(
                                    _anthropic_call(f"{failure}-move-{index}", "mouse_move", {"coordinate": [index + 1, 30]})
                                )
                            )
                self.assertIsNotNone(result)
                self.assertTrue(result.provider_output[0]["is_error"])
                self.assertIsNone(adapter._pending_mouse_gesture)
                self.assertEqual(len(fake.calls), calls_before)

        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(_anthropic_response(_anthropic_call("unknown-screen", "screenshot", {})))
        adapter.handle_response(_anthropic_response(_anthropic_call("unknown-cursor", "mouse_move", {"coordinate": [10, 20]})))
        calls_before = len(fake.calls)
        adapter.handle_response(_anthropic_response(_anthropic_call("unknown-down", "left_mouse_down", {})))
        fake.raise_next = TimeoutError("synthetic unknown gesture outcome")
        failed = adapter.handle_response(_anthropic_response(_anthropic_call("unknown-up", "left_mouse_up", {})))
        self.assertTrue(failed.provider_output[0]["is_error"])
        self.assertIn("Do not resend it", failed.provider_output[0]["content"][0]["text"])
        self.assertIsNone(adapter._pending_mouse_gesture)
        after_failure = len(fake.calls)
        self.assertEqual(after_failure, calls_before + 1)
        orphan = adapter.handle_response(_anthropic_response(_anthropic_call("unknown-retry", "left_mouse_up", {})))
        self.assertTrue(orphan.provider_output[0]["is_error"])
        self.assertEqual(len(fake.calls), after_failure)

        interposed = AnthropicComputerAdapter(FakeMCPTransport(), app="TestApp", window_id=55)
        interposed.handle_response(_anthropic_response(_anthropic_call("text-screen", "screenshot", {})))
        interposed.handle_response(_anthropic_response(_anthropic_call("text-cursor", "mouse_move", {"coordinate": [10, 20]})))
        interposed.handle_response(_anthropic_response(_anthropic_call("text-down", "left_mouse_down", {})))
        empty = interposed.handle_response({"stop_reason": "end_turn", "content": [{"type": "text", "text": "done"}]})
        self.assertEqual(empty.provider_output, [])
        self.assertIsNone(interposed._pending_mouse_gesture)

        mixed_fake = FakeMCPTransport()
        mixed = AnthropicComputerAdapter(mixed_fake, app="TestApp", window_id=55)
        mixed.handle_response(_anthropic_response(_anthropic_call("mixed-screen", "screenshot", {})))
        mixed.handle_response(_anthropic_response(_anthropic_call("mixed-cursor", "mouse_move", {"coordinate": [10, 20]})))
        mixed.handle_response(_anthropic_response(_anthropic_call("mixed-down", "left_mouse_down", {})))
        before_mixed = len(mixed_fake.calls)
        mixed_result = mixed.handle_response(
            {
                "stop_reason": "tool_use",
                "content": [
                    _anthropic_call("mixed-computer-move", "mouse_move", {"coordinate": [20, 30]}),
                    {"type": "tool_use", "id": "mixed-other-tool", "toolset_name": "browser", "name": "search", "input": {}},
                ],
            }
        )
        self.assertTrue(mixed_result.provider_output[0]["is_error"])
        self.assertIsNone(mixed._pending_mouse_gesture)
        self.assertEqual(len(mixed_fake.calls), before_mixed)

        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(_anthropic_response(_anthropic_call("batch-screen", "screenshot", {})))
        adapter.handle_response(_anthropic_response(_anthropic_call("batch-cursor", "mouse_move", {"coordinate": [10, 20]})))
        before_batch = len(fake.calls)
        adapter.handle_response(_anthropic_response(_anthropic_call("batch-down", "left_mouse_down", {})))
        duplicate = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("batch-duplicate", "left_mouse_down", {}),
                _anthropic_call("batch-duplicate", "left_mouse_up", {}),
            )
        )
        self.assertTrue(all(item["is_error"] for item in duplicate.provider_output))
        self.assertTrue(duplicate.mcp_evidence["batch"]["prevalidation_failed"])
        self.assertIsNone(adapter._pending_mouse_gesture)
        self.assertEqual(len(fake.calls), before_batch)

    def test_segmented_left_mouse_batch_dispatches_only_the_completed_gesture(self) -> None:
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(_anthropic_response(_anthropic_call("batch-gesture-screen", "screenshot", {})))
        adapter.handle_response(_anthropic_response(_anthropic_call("batch-gesture-cursor", "mouse_move", {"coordinate": [10, 20]})))
        calls_before = len(fake.calls)
        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("batch-gesture-down", "left_mouse_down", {}),
                _anthropic_call("batch-gesture-move", "mouse_move", {"coordinate": [21, 31]}),
                _anthropic_call("batch-gesture-end", "mouse_move", {"coordinate": [32, 42]}),
                _anthropic_call("batch-gesture-up", "left_mouse_up", {}),
            )
        )
        self.assertEqual(len(fake.calls), calls_before + 1)
        self.assertEqual(fake.calls[-1][1]["action"], "drag")
        self.assertEqual((fake.calls[-1][1]["x"], fake.calls[-1][1]["y"]), (10, 20))
        self.assertEqual((fake.calls[-1][1]["to_x"], fake.calls[-1][1]["to_y"]), (32, 42))
        self.assertEqual(fake.calls[-1][1]["path"], [{"x": 21, "y": 31}])
        self.assertEqual(result.mcp_evidence["batch"]["completed_actions"], 1)

    def test_batch_prevalidates_cursor_invalidated_by_an_earlier_click(self) -> None:
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(_anthropic_response(_anthropic_call("cursor-prevalidate-screen", "screenshot", {})))
        adapter.handle_response(
            _anthropic_response(_anthropic_call("cursor-prevalidate-move", "mouse_move", {"coordinate": [10, 20]}))
        )
        calls_before = len(fake.calls)

        rejected = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("cursor-prevalidate-click", "left_click", {"coordinate": [30, 40]}),
                _anthropic_call("cursor-prevalidate-down", "left_mouse_down", {}),
                _anthropic_call("cursor-prevalidate-up", "left_mouse_up", {}),
            )
        )

        self.assertTrue(all(item["is_error"] for item in rejected.provider_output))
        self.assertTrue(rejected.mcp_evidence["batch"]["prevalidation_failed"])
        self.assertEqual(rejected.mcp_evidence["batch"]["failed_action_index"], 2)
        self.assertEqual(rejected.mcp_evidence["batch"]["completed_actions"], 0)
        self.assertIsNone(adapter._pending_mouse_gesture)
        self.assertEqual(len(fake.calls), calls_before)

    def test_batch_mouse_move_restores_cursor_after_a_click(self) -> None:
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(_anthropic_response(_anthropic_call("cursor-restore-screen", "screenshot", {})))
        adapter.handle_response(
            _anthropic_response(_anthropic_call("cursor-restore-initial-move", "mouse_move", {"coordinate": [10, 20]}))
        )
        calls_before = len(fake.calls)

        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("cursor-restore-click", "left_click", {"coordinate": [30, 40]}),
                _anthropic_call("cursor-restore-move", "mouse_move", {"coordinate": [50, 60]}),
                _anthropic_call("cursor-restore-down", "left_mouse_down", {}),
                _anthropic_call("cursor-restore-drag-move", "mouse_move", {"coordinate": [70, 80]}),
                _anthropic_call("cursor-restore-up", "left_mouse_up", {}),
            )
        )

        self.assertFalse(any(item.get("is_error") for item in result.provider_output))
        self.assertEqual(
            [call[1]["action"] for call in fake.calls[calls_before:]],
            ["click", "move", "drag"],
        )
        self.assertEqual((fake.calls[-1][1]["x"], fake.calls[-1][1]["y"]), (50, 60))
        self.assertEqual((fake.calls[-1][1]["to_x"], fake.calls[-1][1]["to_y"]), (70, 80))
        self.assertEqual(result.mcp_evidence["batch"]["completed_actions"], 3)

    def test_mixed_tool_response_rejects_new_gesture_and_does_not_retain_move_cursor(self) -> None:
        external = {"type": "tool_use", "id": "mixed-external", "toolset_name": "browser", "name": "search", "input": {}}

        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(_anthropic_response(_anthropic_call("mixed-new-screen", "screenshot", {})))
        adapter.handle_response(_anthropic_response(_anthropic_call("mixed-new-cursor", "mouse_move", {"coordinate": [10, 20]})))
        before = len(fake.calls)
        rejected = adapter.handle_response(
            {"stop_reason": "tool_use", "content": [
                _anthropic_call("mixed-new-down", "left_mouse_down", {}),
                external,
            ]}
        )
        self.assertTrue(rejected.provider_output[0]["is_error"])
        self.assertIsNone(adapter._pending_mouse_gesture)
        self.assertEqual(len(fake.calls), before)

        batch_fake = FakeMCPTransport()
        batch_adapter = AnthropicComputerAdapter(batch_fake, app="TestApp", window_id=55)
        batch_adapter.handle_response(_anthropic_response(_anthropic_call("mixed-batch-screen", "screenshot", {})))
        batch_adapter.handle_response(_anthropic_response(_anthropic_call("mixed-batch-cursor", "mouse_move", {"coordinate": [10, 20]})))
        before_batch = len(batch_fake.calls)
        batch_rejected = batch_adapter.handle_response(
            {"stop_reason": "tool_use", "content": [
                _anthropic_call("mixed-batch-move", "mouse_move", {"coordinate": [20, 30]}),
                _anthropic_call("mixed-batch-down", "left_mouse_down", {}),
                {**external, "id": "mixed-batch-external"},
            ]}
        )
        self.assertTrue(all(item["is_error"] for item in batch_rejected.provider_output))
        self.assertEqual(len(batch_fake.calls), before_batch)
        self.assertIsNone(batch_adapter._pending_mouse_gesture)

        move_fake = FakeMCPTransport()
        move_adapter = AnthropicComputerAdapter(move_fake, app="TestApp", window_id=55)
        move_adapter.handle_response(_anthropic_response(_anthropic_call("mixed-move-screen", "screenshot", {})))
        before_move = len(move_fake.calls)
        moved = move_adapter.handle_response(
            {"stop_reason": "tool_use", "content": [
                _anthropic_call("mixed-standalone-move", "mouse_move", {"coordinate": [30, 40]}),
                {**external, "id": "mixed-move-external"},
            ]}
        )
        self.assertNotIn("is_error", moved.provider_output[0])
        self.assertEqual(len(move_fake.calls), before_move + 1)
        self.assertEqual(move_fake.calls[-1][1]["action"], "move")
        self.assertIsNone(move_adapter._virtual_cursor)
        later_down = move_adapter.handle_response(
            _anthropic_response(_anthropic_call("mixed-move-later-down", "left_mouse_down", {}))
        )
        self.assertTrue(later_down.provider_output[0]["is_error"])
        self.assertEqual(len(move_fake.calls), before_move + 1)

    def test_middle_click_after_a_left_click_ends_keyboard_readiness(self) -> None:
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="Synthetic App", window_id=55)
        adapter.handle_response(_anthropic_response(_anthropic_call("screen", "screenshot", {})))
        adapter.handle_response(_anthropic_response(_anthropic_call("left", "left_click", {"coordinate": [31, 42]})))
        self.assertTrue(fake.keyboard_ready)
        result = adapter.handle_response(
            _anthropic_response(_anthropic_call("middle", "middle_click", {"coordinate": [31, 42]})))
        self.assertFalse(fake.keyboard_ready)
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertIs(result.mcp_evidence["keyboard_ready"], False)

    def test_middle_click_maps_screenshot_coordinates_modifiers_and_timeline(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="ANTHROPIC_MIDDLE_APP_SENTINEL", window_id=55, timeline=timeline)
        adapter.handle_response(_anthropic_response(_anthropic_call("ANTHROPIC_MIDDLE_SCREEN", "screenshot", {})))
        screenshot_id = fake.latest_screenshot_id

        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ANTHROPIC_MIDDLE_TOOL_SENTINEL",
                    "middle_click",
                    {"coordinate": [31, 42], "text": "ctrl+super"},
                )
            )
        )

        name, arguments, _timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "middle_click")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(arguments["modifiers"], ["ctrl", "cmd"])
        self.assertEqual(result.provider_output[0]["tool_use_id"], "ANTHROPIC_MIDDLE_TOOL_SENTINEL")
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "middle_click"],
        )
        exported = timeline.to_json()
        for secret in ("ANTHROPIC_MIDDLE_APP_SENTINEL", "ANTHROPIC_MIDDLE_TOOL_SENTINEL",
                       screenshot_id, '"x":', '"y":', '"modifiers"'):
            self.assertNotIn(secret, exported)

    def test_middle_click_rejects_bad_coordinates_and_modifier_chords_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            {},
            {"coordinate": [640, 1]},
            {"coordinate": [1, True]},
            {"coordinate": [1, 2], "extra": "sentinel"},
            {"coordinate": [1, 2], "text": "hyper"},
            {"coordinate": [1, 2], "text": "shift+shift"},
            {"coordinate": [1, 2], "text": "shift+enter"},
            {"coordinate": [1, 2], "text": ["shift"]},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(f"ANTHROPIC_BAD_MIDDLE_{index}", "middle_click", tool_input)
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_left_click_drag_maps_both_points_and_optional_modifiers(self) -> None:
        self._capture()
        result = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "tool-drag-modified",
                    "left_click_drag",
                    {
                        "start_coordinate": [7, 8],
                        "coordinate": [630, 470],
                        "text": "ctrl+alt+super",
                    },
                )
            )
        )
        self.assertNotIn("is_error", result.provider_output[0])
        tool_name, arguments, timeout = self.fake.calls[-1]
        self.assertEqual(tool_name, "mac_computer_use")
        self.assertEqual(arguments["action"], "drag")
        self.assertEqual(
            {key: arguments[key] for key in ("x", "y", "to_x", "to_y")},
            {"x": 7, "y": 8, "to_x": 630, "to_y": 470},
        )
        self.assertEqual(arguments["modifiers"], ["ctrl", "alt", "cmd"])
        self.assertEqual(arguments["screenshot_id"], "synthetic-1")
        self.assertGreater(timeout, 0)

        self._capture()
        plain = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "tool-drag-plain",
                    "left_click_drag",
                    {"start_coordinate": [1, 2], "coordinate": [3, 4]},
                )
            )
        )
        self.assertNotIn("is_error", plain.provider_output[0])
        self.assertEqual(self.fake.calls[-1][1]["action"], "drag")
        self.assertNotIn("modifiers", self.fake.calls[-1][1])

    def test_left_click_drag_rejects_bad_fields_points_and_modifiers_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            {"coordinate": [10, 10]},
            {"start_coordinate": [10, 10]},
            {"start_coordinate": [10, 10], "coordinate": [20, 20], "extra": True},
            {"start_coordinate": [10], "coordinate": [20, 20]},
            {"start_coordinate": [10, 10.0], "coordinate": [20, 20]},
            {"start_coordinate": [True, 10], "coordinate": [20, 20]},
            {"start_coordinate": [-1, 10], "coordinate": [20, 20]},
            {"start_coordinate": [10, 10], "coordinate": [640, 20]},
            {"start_coordinate": [10, 10], "coordinate": [20, 20], "text": "shift+shift"},
            {"start_coordinate": [10, 10], "coordinate": [20, 20], "text": "shift+enter"},
            {"start_coordinate": [10, 10], "coordinate": [20, 20], "text": ["shift"]},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(f"tool-bad-drag-{index}", "left_click_drag", tool_input)
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_screenshot_click_type_and_tool_result_evidence(self) -> None:
        self._capture()
        click = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-click", "left_click", {"coordinate": [7, 8]}))
        )
        args = self.fake.calls[-1][1]
        self.assertEqual(args["action"], "click")
        self.assertEqual(args["x"], 7)
        self.assertEqual(args["y"], 8)
        self.assertEqual(args["screenshot_id"], "synthetic-1")
        click_result = click.provider_output[0]
        self.assertEqual(click_result["tool_use_id"], "tool-click")
        self.assertEqual(click_result["toolset_name"], "computer")
        text = click_result["content"][0]["text"]
        self.assertIn("delivered=unknown", text)
        self.assertIn("verified=false", text)
        self.assertIn("image", [block["type"] for block in click_result["content"]])

        typed = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-type", "type", {"text": "offline"}))
        )
        self.assertEqual(self.fake.calls[-1][1]["action"], "type")
        self.assertEqual(self.fake.calls[-1][1]["screenshot_id"], "synthetic-2")
        self.assertEqual(typed.provider_output[0]["toolset_name"], "computer")

    def test_anthropic_opt_in_timeline_records_only_static_transport_events(self) -> None:
        image_marker = b"ANTHROPIC_IMAGE_BYTES_SENTINEL"
        fake = FakeMCPTransport(
            window_id=31415926,
            image_marker=image_marker,
        )
        fake.screenshot_id_prefix = "ANTHROPIC_SCREENSHOT_ID_SENTINEL"
        fake.metadata_extra = {
            "ocr_text": "ANTHROPIC_OCR_SENTINEL",
            "verification_claim": "ANTHROPIC_VERIFICATION_SENTINEL",
            "delivery_claim": "ANTHROPIC_DELIVERY_SENTINEL",
            "key_name": "ANTHROPIC_KEY_NAME_SENTINEL",
            "modifier_value": "ANTHROPIC_MODIFIER_SENTINEL",
        }
        fake.response_extra = {"response_body": "ANTHROPIC_RESPONSE_BODY_SENTINEL"}
        timeline = OperationTimeline()
        adapter = AnthropicComputerAdapter(
            fake,
            app="ANTHROPIC_APP_IDENTIFIER_SENTINEL",
            window_id=fake.window_id,
            timeline=timeline,
        )

        screenshot = _anthropic_response(
            _anthropic_call("ANTHROPIC_TOOL_ID_SCREENSHOT_SENTINEL", "screenshot", {})
        )
        screenshot["url"] = "ANTHROPIC_URL_SENTINEL"
        screenshot["origin"] = "ANTHROPIC_ORIGIN_SENTINEL"
        adapter.handle_response(screenshot)
        adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ANTHROPIC_TOOL_ID_CLICK_SENTINEL",
                    "left_click",
                    {"coordinate": [613, 479], "text": "shift"},
                )
            )
        )
        adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ANTHROPIC_TOOL_ID_TYPE_SENTINEL",
                    "type",
                    {"text": "ANTHROPIC_INPUT_TEXT_SENTINEL"},
                )
            )
        )

        events = tuple(timeline.replay())
        serialized = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in events], sort_keys=True)
        self.assertEqual([event.action for event in events], ["screenshot", "click", "type"])
        self.assertTrue(all(event.operation_path == "computer_use_visual" for event in events))
        self.assertTrue(all(event.state == "transport_returned" for event in events))
        secrets = (
            "ANTHROPIC_APP_IDENTIFIER_SENTINEL", str(fake.window_id),
            "ANTHROPIC_TOOL_ID_SCREENSHOT_SENTINEL", "ANTHROPIC_TOOL_ID_CLICK_SENTINEL",
            "ANTHROPIC_TOOL_ID_TYPE_SENTINEL", "613", "479", "shift",
            "ANTHROPIC_INPUT_TEXT_SENTINEL", "ANTHROPIC_URL_SENTINEL", "ANTHROPIC_ORIGIN_SENTINEL",
            "ANTHROPIC_SCREENSHOT_ID_SENTINEL", "ANTHROPIC_IMAGE_BYTES_SENTINEL",
            base64.b64encode(image_marker).decode("ascii"), fake.jpeg,
            "ANTHROPIC_OCR_SENTINEL", "ANTHROPIC_RESPONSE_BODY_SENTINEL",
            "ANTHROPIC_VERIFICATION_SENTINEL", "ANTHROPIC_DELIVERY_SENTINEL",
            "ANTHROPIC_KEY_NAME_SENTINEL", "ANTHROPIC_MODIFIER_SENTINEL",
        )
        for secret in secrets:
            self.assertNotIn(secret, serialized)
            self.assertNotIn(secret, replayed)
        self.assertNotIn("verified", serialized)
        self.assertNotIn("delivered", serialized)

    def test_anthropic_click_modifier_chords_map_to_mac_modifiers(self) -> None:
        self._capture()
        shift_click = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call("tool-shift-click", "left_click", {"coordinate": [7, 8], "text": "shift"})
            )
        )
        self.assertNotIn("is_error", shift_click.provider_output[0])
        shift_args = self.fake.calls[-1][1]
        self.assertEqual(shift_args["action"], "click")
        self.assertEqual(shift_args["modifiers"], ["shift"])

        double_click = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "tool-modified-double",
                    "double_click",
                    {"coordinate": [9, 10], "text": "ctrl+alt+super"},
                )
            )
        )
        self.assertNotIn("is_error", double_click.provider_output[0])
        double_args = self.fake.calls[-1][1]
        self.assertEqual(double_args["action"], "double_click")
        self.assertEqual(double_args["modifiers"], ["ctrl", "alt", "cmd"])

        empty_text = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call("tool-empty-text", "left_click", {"coordinate": [11, 12], "text": ""})
            )
        )
        self.assertNotIn("is_error", empty_text.provider_output[0])
        self.assertNotIn("modifiers", self.fake.calls[-1][1])

    def test_anthropic_mouse_modifier_chords_fail_closed_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            ("right_click", {"coordinate": [1, 2], "text": "shift+shift"}),
            ("right_click", {"coordinate": [1, 2], "text": "shift+enter"}),
            ("left_click", {"coordinate": [1, 2], "text": "hyper"}),
            ("double_click", {"coordinate": [1, 2], "text": "shift+shift"}),
            ("left_click", {"coordinate": [1, 2], "text": "shift+enter"}),
            ("double_click", {"coordinate": [1, 2], "text": "ctrl+"}),
            ("left_click", {"coordinate": [1, 2], "text": ["shift"]}),
        )
        for index, (name, tool_input) in enumerate(rejected):
            with self.subTest(name=name, tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(_anthropic_call(f"tool-bad-mouse-mod-{index}", name, tool_input))
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_anthropic_right_click_maps_modifiers_and_preserves_empty_shape(self) -> None:
        fake = FakeMCPTransport()
        timeline = OperationTimeline()
        adapter = AnthropicComputerAdapter(
            fake,
            app="ANTHROPIC_RIGHT_MOD_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_RIGHT_MOD_SCREEN", "screenshot", {}))
        )
        screenshot_id = fake.latest_screenshot_id

        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ANTHROPIC_RIGHT_MOD_TOOL_SENTINEL",
                    "right_click",
                    {"coordinate": [31, 42], "text": " Shift + CTRL + alt + SUPER "},
                )
            )
        )

        name, arguments, timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "right_click")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["modifiers"], ["shift", "ctrl", "alt", "cmd"])
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(timeout, 60.0)
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertEqual(result.provider_output[0]["tool_use_id"], "ANTHROPIC_RIGHT_MOD_TOOL_SENTINEL")
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        evidence_json = json.dumps(result.mcp_evidence)
        for secret in (
            "ANTHROPIC_RIGHT_MOD_TOOL_SENTINEL", screenshot_id, '"x":31', '"y":42',
            '"modifiers"', '"shift"', '"cmd"', "Shift + CTRL + alt + SUPER",
        ):
            self.assertNotIn(secret, evidence_json)

        for index, optional in enumerate(({}, {"text": None}, {"text": ""})):
            adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(f"ANTHROPIC_RIGHT_EMPTY_SCREEN_{index}", "screenshot", {})
                )
            )
            tool_input = {"coordinate": [12, 13], **optional}
            empty_result = adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(f"ANTHROPIC_RIGHT_EMPTY_TOOL_{index}", "right_click", tool_input)
                )
            )
            self.assertNotIn("is_error", empty_result.provider_output[0])
            self.assertNotIn("modifiers", fake.calls[-1][1])

        self.assertEqual(
            [event.action for event in timeline.replay()],
            [
                "screenshot", "right_click", "screenshot", "right_click",
                "screenshot", "right_click", "screenshot", "right_click",
            ],
        )
        serialized = timeline.to_json()
        for secret in (
            "ANTHROPIC_RIGHT_MOD_APP_SENTINEL", "ANTHROPIC_RIGHT_MOD_TOOL_SENTINEL",
            screenshot_id, '"x":', '"y":', '"modifiers"', '"keys"', "shift+ctrl+alt+super",
        ):
            self.assertNotIn(secret, serialized)
        self.assertNotIn("verified", serialized)
        self.assertNotIn("delivered", serialized)

    def test_scroll_and_key_chord_mapping(self) -> None:
        self._capture()
        self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "tool-scroll",
                    "scroll",
                    {"coordinate": [40, 50], "scroll_direction": "down", "scroll_amount": 2},
                )
            )
        )
        self.assertEqual(self.fake.calls[-1][1]["vertical"], -2)
        self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-click", "left_click", {"coordinate": [1, 2]}))
        )
        self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-key", "key", {"text": "super+ArrowLeft", "repeat": 1}))
        )
        self.assertEqual(self.fake.calls[-1][1]["key"], "left")
        self.assertEqual(self.fake.calls[-1][1]["modifiers"], ["cmd"])

    def test_anthropic_key_repeat_maps_one_dispatch_and_keeps_default_shape_private(self) -> None:
        fake = FakeMCPTransport()
        timeline = OperationTimeline()
        adapter = AnthropicComputerAdapter(
            fake, app="ANTHROPIC_KEY_REPEAT_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_KEY_REPEAT_SCREEN", "screenshot", {}))
        )
        adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_KEY_REPEAT_CLICK", "left_click", {"coordinate": [10, 20]})
            )
        )
        calls_before_keys = len(fake.calls)

        default_result = adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_KEY_REPEAT_DEFAULT", "key", {"text": "a"}))
        )
        default_arguments = fake.calls[-1][1]
        self.assertEqual(default_arguments["action"], "key")
        self.assertEqual(default_arguments["key"], "a")
        self.assertNotIn("repeat", default_arguments)
        self.assertNotIn("is_error", default_result.provider_output[0])

        explicit_one = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_KEY_REPEAT_ONE", "key", {"text": "b", "repeat": 1})
            )
        )
        self.assertNotIn("repeat", fake.calls[-1][1])
        self.assertNotIn("is_error", explicit_one.provider_output[0])

        repeat_result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_KEY_REPEAT_MAX", "key", {"text": "ctrl+c", "repeat": 100})
            )
        )
        self.assertEqual(fake.calls[-1][1]["action"], "key")
        self.assertEqual(fake.calls[-1][1]["key"], "c")
        self.assertEqual(fake.calls[-1][1]["modifiers"], ["ctrl"])
        self.assertEqual(fake.calls[-1][1]["repeat"], 100)
        self.assertNotIn("is_error", repeat_result.provider_output[0])
        self.assertEqual(len(fake.calls), calls_before_keys + 3)
        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "click", "key", "key", "key"],
        )
        serialized = timeline.to_json()
        for secret in (
            "ANTHROPIC_KEY_REPEAT_APP_SENTINEL", "ANTHROPIC_KEY_REPEAT_DEFAULT",
            "ANTHROPIC_KEY_REPEAT_MAX", '"key":', '"repeat"', '"c"', '"ctrl"',
        ):
            self.assertNotIn(secret, serialized)
        for result in (default_result, explicit_one, repeat_result):
            evidence = json.dumps(result.mcp_evidence)
            for secret in (
                "ANTHROPIC_KEY_REPEAT_DEFAULT", "ANTHROPIC_KEY_REPEAT_ONE",
                "ANTHROPIC_KEY_REPEAT_MAX", '"key":', '"repeat"', '"c"', '"ctrl"',
            ):
                self.assertNotIn(secret, evidence)

    def test_anthropic_key_repeat_rejects_invalid_values_before_mcp_dispatch(self) -> None:
        self._capture()
        self.adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_KEY_REPEAT_CLICK", "left_click", {"coordinate": [1, 2]}))
        )
        calls_before = len(self.fake.calls)
        invalid_values = (None, True, 1.0, 1.5, 0, 101, "2", [])
        for index, repeat in enumerate(invalid_values):
            with self.subTest(repeat=repeat):
                result = self.adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ANTHROPIC_KEY_REPEAT_BAD_{index}",
                            "key",
                            {"text": "a", "repeat": repeat},
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        extra = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ANTHROPIC_KEY_REPEAT_EXTRA",
                    "key",
                    {"text": "a", "repeat": 2, "extra": "REPEAT_EXTRA_SENTINEL"},
                )
            )
        )
        self.assertTrue(extra.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_anthropic_hold_key_maps_supported_chords_and_millisecond_bounds(self) -> None:
        fake = FakeMCPTransport()
        timeline = OperationTimeline()
        adapter = AnthropicComputerAdapter(
            fake, app="ANTHROPIC_HOLD_KEY_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_HOLD_KEY_SCREEN", "screenshot", {}))
        )
        adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_HOLD_KEY_CLICK", "left_click", {"coordinate": [10, 20]})
            )
        )

        cases = (
            ("super+ArrowLeft", 0.001, "left", ["cmd"], 1),
            ("ctrl+shift+a", 0.125, "a", ["ctrl", "shift"], 125),
            ("alt+Tab", 1.0, "tab", ["alt"], 1000),
        )
        for index, (text, duration, key, modifiers, hold_ms) in enumerate(cases):
            previous = adapter._screenshot
            result = adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(
                        f"ANTHROPIC_HOLD_KEY_TOOL_{index}", "hold_key",
                        {"text": text, "duration": duration},
                    )
                )
            )
            self.assertNotIn("is_error", result.provider_output[0])
            name, arguments, _timeout = fake.calls[-1]
            self.assertEqual(name, "mac_computer_use")
            self.assertEqual(arguments["action"], "key")
            self.assertEqual(arguments["screenshot_id"], previous.screenshot_id)
            self.assertEqual(arguments["key"], key)
            self.assertEqual(arguments["modifiers"], modifiers)
            self.assertEqual(arguments["hold_ms"], hold_ms)
            self.assertNotIn("duration", arguments)
            self.assertNotIn("repeat", arguments)
            self.assertNotIn(text, json.dumps(result.mcp_evidence))
            self.assertNotIn(text, json.dumps(result.provider_output))
            self.assertNotEqual(adapter._screenshot.screenshot_id, previous.screenshot_id)

        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "click", "key", "key", "key"],
        )
        serialized = timeline.to_json()
        for secret in (
            "ANTHROPIC_HOLD_KEY_APP_SENTINEL", "ANTHROPIC_HOLD_KEY_TOOL_0",
            "super+ArrowLeft", "ctrl+shift+a", "alt+Tab", "hold_ms", '"duration":', "modifiers",
        ):
            self.assertNotIn(secret, serialized)

    def test_anthropic_hold_key_rejects_invalid_duration_text_and_fields_before_mcp(self) -> None:
        self._capture()
        self.adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_HOLD_KEY_CLICK", "left_click", {"coordinate": [1, 2]}))
        )
        current = self.adapter._screenshot
        calls_before = len(self.fake.calls)
        invalid_inputs = (
            {},
            {"text": "a"},
            {"duration": 0.1},
            {"text": "a", "duration": None},
            {"text": "a", "duration": True},
            {"text": "a", "duration": "0.1"},
            {"text": "a", "duration": float("nan")},
            {"text": "a", "duration": float("inf")},
            {"text": "a", "duration": -0.001},
            {"text": "a", "duration": 0},
            {"text": "a", "duration": 1.001},
            {"text": "a", "duration": 0.0005},
            {"text": "a", "duration": 10**400},
            {"text": "a", "duration": 0.1, "extra": "HOLD_KEY_EXTRA_SENTINEL"},
            {"text": "ctrl+shift", "duration": 0.1},
            {"text": "a+b", "duration": 0.1},
            {"text": "ctrl+control+a", "duration": 0.1},
            {"text": "HOLD_KEY_INVALID_TEXT_SENTINEL", "duration": 0.1},
        )
        for index, tool_input in enumerate(invalid_inputs):
            with self.subTest(tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(f"ANTHROPIC_HOLD_KEY_BAD_{index}", "hold_key", tool_input)
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)
        self.assertIs(self.adapter._screenshot, current)

    def test_anthropic_scroll_maps_text_modifiers_and_preserves_empty_shape(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(
            fake, app="ANTHROPIC_SCROLL_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_SCROLL_SCREEN", "screenshot", {}))
        )
        screenshot_id = fake.latest_screenshot_id

        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ANTHROPIC_SCROLL_TOOL_SENTINEL",
                    "scroll",
                    {
                        "coordinate": [31, 42],
                        "scroll_direction": "right",
                        "scroll_amount": 3,
                        "text": "shift+ctrl+alt+super",
                    },
                )
            )
        )

        self.assertEqual(len(fake.calls), 2)
        name, arguments, _timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "scroll")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual((arguments["horizontal"], arguments["vertical"]), (-3, 0))
        self.assertEqual(arguments["modifiers"], ["shift", "ctrl", "alt", "cmd"])
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertEqual(result.provider_output[0]["tool_use_id"], "ANTHROPIC_SCROLL_TOOL_SENTINEL")
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "scroll"])
        exported = timeline.to_json()
        for secret in (
            "ANTHROPIC_SCROLL_APP_SENTINEL", "ANTHROPIC_SCROLL_TOOL_SENTINEL", screenshot_id,
            '"x":', '"y":', '"modifiers"', "shift+ctrl+alt+super",
        ):
            self.assertNotIn(secret, exported)

        for index, optional_text in enumerate(("", None)):
            input_data = {
                "coordinate": [33, 44],
                "scroll_direction": "down",
                "scroll_amount": 2,
            }
            if optional_text is not None:
                input_data["text"] = optional_text
            empty_result = adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(f"ANTHROPIC_SCROLL_EMPTY_{index}", "scroll", input_data)
                )
            )
            self.assertNotIn("is_error", empty_result.provider_output[0])
            self.assertNotIn("modifiers", fake.calls[-1][1])

    def test_anthropic_scroll_rejects_invalid_modifier_chords_before_mcp(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        rejected = (
            "hyper",
            "shift+shift",
            "super+cmd",
            "shift+enter",
            "shift+",
            ["shift"],
            {"modifier": "shift"},
            True,
            7,
        )
        for index, text in enumerate(rejected):
            with self.subTest(text=text):
                result = self.adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ANTHROPIC_SCROLL_BAD_MODIFIER_{index}",
                            "scroll",
                            {
                                "coordinate": [31, 42],
                                "scroll_direction": "down",
                                "scroll_amount": 2,
                                "text": text,
                            },
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_anthropic_batch_click_then_type_returns_ordered_results_and_safe_aggregate(self) -> None:
        fake = FakeMCPTransport()
        fake.metadata_extra = {"ocr_text": "ANTHROPIC_BATCH_OCR_SENTINEL"}
        fake.response_extra = {"response_body": "ANTHROPIC_BATCH_RESPONSE_SENTINEL"}
        timeline = OperationTimeline()
        adapter = AnthropicComputerAdapter(
            fake, app="ANTHROPIC_BATCH_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_BATCH_SCREEN", "screenshot", {}))
        )
        initial_token = adapter._screenshot.screenshot_id

        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_BATCH_CLICK_ID", "left_click", {"coordinate": [10, 20]}),
                _anthropic_call(
                    "ANTHROPIC_BATCH_TYPE_ID", "type", {"text": "ANTHROPIC_BATCH_PRIVATE_TEXT_SENTINEL"}
                ),
            )
        )

        self.assertEqual(
            [call[1]["action"] for call in fake.calls],
            ["screenshot", "click", "type"],
        )
        self.assertEqual(fake.calls[1][1]["screenshot_id"], initial_token)
        self.assertNotEqual(fake.calls[2][1]["screenshot_id"], initial_token)
        self.assertEqual(
            [block["tool_use_id"] for block in result.provider_output],
            ["ANTHROPIC_BATCH_CLICK_ID", "ANTHROPIC_BATCH_TYPE_ID"],
        )
        self.assertTrue(all(block["type"] == "tool_result" for block in result.provider_output))
        self.assertTrue(all(block["toolset_name"] == "computer" for block in result.provider_output))
        self.assertTrue(all("is_error" not in block for block in result.provider_output))
        self.assertNotIn("image", [item["type"] for item in result.provider_output[0]["content"]])
        self.assertIn("image", [item["type"] for item in result.provider_output[1]["content"]])
        self.assertEqual(
            result.mcp_evidence["batch"],
            {
                "action_count": 2,
                "completed_actions": 2,
                "failed_action_index": None,
                "outcome_unknown": False,
                "prevalidation_failed": False,
            },
        )
        summaries = result.mcp_evidence["transport_evidence"]
        self.assertEqual([item["action"] for item in summaries], ["click", "type"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "click", "type"])
        privacy_payload = json.dumps({
            "result": result.provider_output,
            "evidence": result.mcp_evidence,
            "timeline": timeline.to_json(),
        })
        for secret in (
            "ANTHROPIC_BATCH_APP_SENTINEL", "ANTHROPIC_BATCH_SCREEN", "ANTHROPIC_BATCH_PRIVATE_TEXT_SENTINEL",
            "ANTHROPIC_BATCH_OCR_SENTINEL", "ANTHROPIC_BATCH_RESPONSE_SENTINEL",
            initial_token, "screenshot_id", "response_body", "ocr_text", '"pid"', '"window_id"',
        ):
            self.assertNotIn(secret, privacy_payload)
        self.assertEqual(
            [block["tool_use_id"] for block in result.provider_output],
            ["ANTHROPIC_BATCH_CLICK_ID", "ANTHROPIC_BATCH_TYPE_ID"],
        )
        diagnostic_payload = json.dumps({"evidence": result.mcp_evidence, "timeline": timeline.to_json()})
        self.assertNotIn("ANTHROPIC_BATCH_CLICK_ID", diagnostic_payload)
        self.assertNotIn("ANTHROPIC_BATCH_TYPE_ID", diagnostic_payload)

    def test_anthropic_batch_prevalidation_rejects_without_consuming_token(self) -> None:
        self._capture()
        current = self.adapter._screenshot
        calls_before = len(self.fake.calls)
        cases = (
            (
                "malformed-later",
                (
                    _anthropic_call("ANTHROPIC_BATCH_VALID_FIRST", "left_click", {"coordinate": [1, 2]}),
                    _anthropic_call(
                        "ANTHROPIC_BATCH_MALFORMED_LATER", "type",
                        {"text": "ANTHROPIC_BATCH_PRIVATE_SENTINEL", "extra": "EXTRA_SENTINEL"},
                    ),
                ),
            ),
            (
                "screenshot-mid-batch",
                (
                    _anthropic_call("ANTHROPIC_BATCH_SCREENSHOT_FIRST", "screenshot", {}),
                    _anthropic_call("ANTHROPIC_BATCH_SCREENSHOT_LATER", "left_click", {"coordinate": [1, 2]}),
                ),
            ),
            (
                "zoom-mid-batch",
                (
                    _anthropic_call("ANTHROPIC_BATCH_ZOOM_FIRST", "zoom", {"region": [0, 0, 2, 2]}),
                    _anthropic_call("ANTHROPIC_BATCH_ZOOM_LATER", "type", {"text": "safe"}),
                ),
            ),
        )
        for name, calls in cases:
            with self.subTest(case=name):
                result = self.adapter.handle_response(_anthropic_response(*calls))
                self.assertEqual(len(result.provider_output), len(calls))
                self.assertTrue(all(block["is_error"] for block in result.provider_output))
                self.assertEqual(len(self.fake.calls), calls_before)
                self.assertIs(self.adapter._screenshot, current)
                self.assertTrue(result.mcp_evidence["batch"]["prevalidation_failed"])
                self.assertEqual(result.mcp_evidence["transport_evidence"], [])
                rendered = json.dumps(result.provider_output)
                self.assertNotIn("ANTHROPIC_BATCH_PRIVATE_SENTINEL", rendered)
                self.assertNotIn("EXTRA_SENTINEL", rendered)

        duplicate_id = "ANTHROPIC_BATCH_DUPLICATE_ID"
        duplicate = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call(duplicate_id, "left_click", {"coordinate": [1, 2]}),
                _anthropic_call(duplicate_id, "left_click", {"coordinate": [2, 3]}),
            )
        )
        self.assertEqual([block["tool_use_id"] for block in duplicate.provider_output], [duplicate_id, duplicate_id])
        self.assertTrue(all(block["is_error"] for block in duplicate.provider_output))
        self.assertEqual(len(self.fake.calls), calls_before)
        self.assertIs(self.adapter._screenshot, current)

        reused = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call("tool-screen-0", "left_click", {"coordinate": [1, 2]}),
                _anthropic_call("ANTHROPIC_BATCH_REUSED_SECOND", "left_click", {"coordinate": [2, 3]}),
            )
        )
        self.assertEqual(len(reused.provider_output), 2)
        self.assertTrue(all(block["is_error"] for block in reused.provider_output))
        self.assertEqual(len(self.fake.calls), calls_before)
        self.assertIs(self.adapter._screenshot, current)

        missing_id = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call("", "left_click", {"coordinate": [1, 2]}),
                _anthropic_call("ANTHROPIC_BATCH_EMPTY_ID_SECOND", "left_click", {"coordinate": [2, 3]}),
            )
        )
        # Only blocks with a usable ID can receive a protocol-matched result.
        self.assertEqual(
            [block["tool_use_id"] for block in missing_id.provider_output],
            ["ANTHROPIC_BATCH_EMPTY_ID_SECOND"],
        )
        self.assertTrue(missing_id.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)
        self.assertIs(self.adapter._screenshot, current)

        # A later independent call can still use the token retained after prevalidation.
        success = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_BATCH_AFTER_REJECTION", "left_click", {"coordinate": [1, 2]}))
        )
        self.assertNotIn("is_error", success.provider_output[0])
        self.assertEqual(len(self.fake.calls), calls_before + 1)

    def test_anthropic_batch_accepts_16_and_rejects_17_actions(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55, timeline=timeline)
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_BATCH_LIMIT_SCREEN", "screenshot", {}))
        )
        calls = tuple(
            _anthropic_call(f"ANTHROPIC_BATCH_LIMIT_{index}", "wait", {"duration": 0})
            for index in range(16)
        )
        with patch("clients.maccontrol_computer.time.sleep") as sleep:
            accepted = adapter.handle_response(_anthropic_response(*calls))
        sleep.assert_has_calls([unittest.mock.call(0.0)] * 16)
        self.assertEqual(len(accepted.provider_output), 16)
        self.assertTrue(all("is_error" not in block for block in accepted.provider_output))
        self.assertEqual(accepted.mcp_evidence["batch"]["completed_actions"], 16)
        self.assertEqual(len(accepted.mcp_evidence["transport_evidence"]), 16)
        self.assertEqual(len(fake.calls), 17)
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot"] * 17)

        over_limit_fake = FakeMCPTransport()
        over_limit_adapter = AnthropicComputerAdapter(over_limit_fake, app="TestApp", window_id=55)
        over_limit_adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_BATCH_17_SCREEN", "screenshot", {}))
        )
        current = over_limit_adapter._screenshot
        over_limit = over_limit_adapter.handle_response(
            _anthropic_response(*(
                _anthropic_call(f"ANTHROPIC_BATCH_17_{index}", "left_click", {"coordinate": [1, 2]})
                for index in range(17)
            ))
        )
        self.assertEqual(len(over_limit.provider_output), 17)
        self.assertTrue(all(block["is_error"] for block in over_limit.provider_output))
        self.assertEqual(len(over_limit_fake.calls), 1)
        self.assertIs(over_limit_adapter._screenshot, current)

    def test_anthropic_batch_stops_after_timeout_without_retry_and_halts_later_calls(self) -> None:
        fake = FakeMCPTransport()

        class FailOnTypeTransport:
            def __init__(self) -> None:
                self.calls: list[tuple[str, dict[str, Any], float]] = []

            def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                args = dict(arguments)
                self.calls.append((name, args, timeout))
                if args["action"] == "type":
                    raise TimeoutError("ANTHROPIC_BATCH_TIMEOUT_EXCEPTION_SENTINEL")
                return fake(name, args, timeout=timeout)

        transport = FailOnTypeTransport()
        timeline = OperationTimeline()
        adapter = AnthropicComputerAdapter(
            transport, app="ANTHROPIC_BATCH_FAILURE_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_BATCH_FAILURE_SCREEN", "screenshot", {}))
        )
        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_BATCH_FAILURE_CLICK", "left_click", {"coordinate": [1, 2]}),
                _anthropic_call(
                    "ANTHROPIC_BATCH_FAILURE_TYPE", "type", {"text": "ANTHROPIC_BATCH_FAILURE_TEXT_SENTINEL"}
                ),
                _anthropic_call("ANTHROPIC_BATCH_FAILURE_LATER", "left_click", {"coordinate": [3, 4]}),
            )
        )
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "type"])
        self.assertEqual([block["tool_use_id"] for block in result.provider_output], [
            "ANTHROPIC_BATCH_FAILURE_CLICK", "ANTHROPIC_BATCH_FAILURE_TYPE", "ANTHROPIC_BATCH_FAILURE_LATER",
        ])
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertIn("image", [item["type"] for item in result.provider_output[0]["content"]])
        self.assertTrue(result.provider_output[1]["is_error"])
        self.assertTrue(result.provider_output[2]["is_error"])
        self.assertEqual(
            result.provider_output[2]["content"][0]["text"],
            "Not executed: an earlier computer action in this turn failed.",
        )
        failure_text = result.provider_output[1]["content"][0]["text"]
        self.assertIn("outcome is unknown", failure_text)
        self.assertIn("Do not retry", failure_text)
        self.assertNotIn("ANTHROPIC_BATCH_TIMEOUT_EXCEPTION_SENTINEL", failure_text)
        self.assertEqual(
            result.mcp_evidence["batch"],
            {
                "action_count": 3,
                "completed_actions": 1,
                "failed_action_index": 2,
                "outcome_unknown": True,
                "prevalidation_failed": False,
            },
        )
        self.assertEqual(result.mcp_evidence["transport_evidence"][0]["action"], "click")
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "click", "type"])
        self.assertEqual(tuple(timeline.replay())[-1].failure_kind, "timeout")
        private_payload = json.dumps({"result": result.provider_output, "evidence": result.mcp_evidence, "timeline": timeline.to_json()})
        for secret in (
            "ANTHROPIC_BATCH_FAILURE_APP_SENTINEL", "ANTHROPIC_BATCH_FAILURE_SCREEN",
            "ANTHROPIC_BATCH_FAILURE_TEXT_SENTINEL",
            "ANTHROPIC_BATCH_TIMEOUT_EXCEPTION_SENTINEL", "screenshot_id", '"app"', '"pid"',
        ):
            self.assertNotIn(secret, private_payload)
        diagnostic_payload = json.dumps({"evidence": result.mcp_evidence, "timeline": timeline.to_json()})
        for tool_id in (
            "ANTHROPIC_BATCH_FAILURE_CLICK", "ANTHROPIC_BATCH_FAILURE_TYPE", "ANTHROPIC_BATCH_FAILURE_LATER",
        ):
            self.assertNotIn(tool_id, diagnostic_payload)
        self.assertIsNone(adapter._screenshot)
        calls_after_failure = len(transport.calls)
        stale = adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_BATCH_NO_RETRY", "left_click", {"coordinate": [2, 3]}))
        )
        self.assertTrue(stale.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_after_failure)

    def test_anthropic_batch_applies_keyboard_readiness_between_actions(self) -> None:
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_BATCH_KEYBOARD_SCREEN", "screenshot", {}))
        )
        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_BATCH_KEYBOARD_CLICK", "left_click", {"coordinate": [1, 2]}),
                _anthropic_call("ANTHROPIC_BATCH_KEYBOARD_RIGHT", "right_click", {"coordinate": [3, 4]}),
                _anthropic_call("ANTHROPIC_BATCH_KEYBOARD_TYPE", "type", {"text": "KEYBOARD_GATE_PRIVATE"}),
                _anthropic_call("ANTHROPIC_BATCH_KEYBOARD_LATER", "left_click", {"coordinate": [5, 6]}),
            )
        )
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "click", "right_click"])
        self.assertEqual(result.mcp_evidence["batch"]["failed_action_index"], 3)
        self.assertEqual(result.mcp_evidence["batch"]["completed_actions"], 2)
        self.assertFalse(result.mcp_evidence["batch"]["outcome_unknown"])
        self.assertTrue(result.provider_output[2]["is_error"])
        self.assertEqual(
            result.provider_output[3]["content"][0]["text"],
            "Not executed: an earlier computer action in this turn failed.",
        )
        self.assertIn("image", [item["type"] for item in result.provider_output[1]["content"]])
        self.assertNotIn("KEYBOARD_GATE_PRIVATE", json.dumps(result.provider_output))

    def test_anthropic_batch_stops_before_coordinates_in_changed_image_space(self) -> None:
        fake = FakeMCPTransport()

        class ResizeAfterFirstClickTransport:
            def __init__(self) -> None:
                self.calls: list[tuple[str, dict[str, Any], float]] = []
                self.resized = False

            def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                args = dict(arguments)
                self.calls.append((name, args, timeout))
                if args["action"] == "click" and not self.resized:
                    fake.width = 800
                    self.resized = True
                return fake(name, args, timeout=timeout)

        transport = ResizeAfterFirstClickTransport()
        adapter = AnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_BATCH_GEOMETRY_SCREEN", "screenshot", {}))
        )
        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_BATCH_GEOMETRY_CLICK", "left_click", {"coordinate": [1, 2]}),
                _anthropic_call("ANTHROPIC_BATCH_GEOMETRY_MOVE", "mouse_move", {"coordinate": [3, 4]}),
                _anthropic_call("ANTHROPIC_BATCH_GEOMETRY_LATER", "type", {"text": "GEOMETRY_PRIVATE"}),
            )
        )
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click"])
        self.assertEqual(result.mcp_evidence["batch"]["failed_action_index"], 2)
        self.assertEqual(result.mcp_evidence["batch"]["completed_actions"], 1)
        self.assertFalse(result.mcp_evidence["batch"]["outcome_unknown"])
        self.assertIsNone(adapter._screenshot)
        self.assertIn("fresh observation is required", result.provider_output[1]["content"][0]["text"])
        self.assertEqual(
            result.provider_output[2]["content"][0]["text"],
            "Not executed: an earlier computer action in this turn failed.",
        )
        self.assertIn("image", [item["type"] for item in result.provider_output[0]["content"]])

    def test_anthropic_refuses_implicit_coordinates(self) -> None:
        self._capture()
        unsupported = (
            ("left_click", {}),
            ("scroll", {"scroll_direction": "up", "scroll_amount": 1}),
            ("scroll", {"coordinate": [1, 2], "scroll_direction": "up", "scroll_amount": 1.5}),
        )
        calls_before = len(self.fake.calls)
        for index, (name, tool_input) in enumerate(unsupported):
            with self.subTest(name=name, tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(_anthropic_call(f"tool-bad-{index}", name, tool_input))
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_anthropic_zoom_returns_read_only_crop_and_refreshes_full_coordinate_token(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(
            fake, app="ANTHROPIC_ZOOM_APP_SENTINEL", window_id=55, timeline=timeline
        )
        adapter.handle_response(
            _anthropic_response(_anthropic_call("ANTHROPIC_ZOOM_SCREEN", "screenshot", {}))
        )
        adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_ZOOM_CLICK", "left_click", {"coordinate": [3, 4]})
            )
        )
        old_token = adapter._screenshot
        self.assertIsNotNone(old_token)
        self.assertTrue(old_token.keyboard_ready)

        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_ZOOM_TOOL_SENTINEL", "zoom", {"region": [10, 20, 110, 70]})
            )
        )
        self.assertNotIn("is_error", result.provider_output[0])
        name, arguments, timeout = fake.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "zoom")
        self.assertEqual(arguments["region"], {"x": 10, "y": 20, "width": 100, "height": 50})
        self.assertEqual(arguments["screenshot_id"], old_token.screenshot_id)
        self.assertGreater(timeout, 0)
        self.assertFalse(result.mcp_evidence["event_posted"])
        self.assertFalse(result.mcp_evidence["delivered"])
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertTrue(result.mcp_evidence["keyboard_ready"])
        self.assertEqual((result.mcp_evidence["width"], result.mcp_evidence["height"]), (640, 480))
        self.assertEqual((result.mcp_evidence["image_width"], result.mcp_evidence["image_height"]), (100, 50))
        self.assertNotIn("screenshot_id", result.mcp_evidence)
        image_block = next(block for block in result.provider_output[0]["content"] if block["type"] == "image")
        image_data = base64.b64decode(image_block["source"]["data"], validate=True)
        self.assertEqual(_jpeg_dimensions(image_data), (100, 50))
        text_block = result.provider_output[0]["content"][0]["text"]
        self.assertIn("read-only", text_block)
        self.assertIn("original full-window screenshot pixel space", text_block)
        self.assertNotIn("event_posted=true", text_block)

        refreshed = adapter._screenshot
        self.assertIsNotNone(refreshed)
        self.assertNotEqual(refreshed.screenshot_id, old_token.screenshot_id)
        self.assertEqual((refreshed.width, refreshed.height), (640, 480))
        self.assertTrue(refreshed.keyboard_ready)
        coordinate_check = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_ZOOM_EDGE_INPUT", "left_click", {"coordinate": [639, 479]})
            )
        )
        self.assertNotIn("is_error", coordinate_check.provider_output[0])
        self.assertEqual(fake.calls[-1][1]["action"], "click")
        self.assertEqual((fake.calls[-1][1]["x"], fake.calls[-1][1]["y"]), (639, 479))
        self.assertEqual(fake.calls[-1][1]["screenshot_id"], refreshed.screenshot_id)
        click_refreshed = adapter._screenshot
        self.assertNotEqual(click_refreshed.screenshot_id, refreshed.screenshot_id)
        next_input = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_ZOOM_NEXT_INPUT", "key", {"text": "a"})
            )
        )
        self.assertNotIn("is_error", next_input.provider_output[0])
        self.assertEqual(fake.calls[-1][1]["action"], "key")
        self.assertEqual(fake.calls[-1][1]["screenshot_id"], click_refreshed.screenshot_id)
        edge_zoom = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ANTHROPIC_ZOOM_EDGE_REGION", "zoom", {"region": [630, 470, 640, 480]})
            )
        )
        self.assertNotIn("is_error", edge_zoom.provider_output[0])
        self.assertEqual(fake.calls[-1][1]["region"], {"x": 630, "y": 470, "width": 10, "height": 10})
        self.assertEqual((edge_zoom.mcp_evidence["width"], edge_zoom.mcp_evidence["height"]), (640, 480))
        self.assertEqual((edge_zoom.mcp_evidence["image_width"], edge_zoom.mcp_evidence["image_height"]), (10, 10))
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "click", "zoom", "click", "key", "zoom"])
        exported = timeline.to_json()
        for secret in (
            "ANTHROPIC_ZOOM_APP_SENTINEL", "ANTHROPIC_ZOOM_SCREEN", "ANTHROPIC_ZOOM_TOOL_SENTINEL",
            "ANTHROPIC_ZOOM_EDGE_INPUT", "ANTHROPIC_ZOOM_NEXT_INPUT", "ANTHROPIC_ZOOM_EDGE_REGION",
            old_token.screenshot_id, refreshed.screenshot_id, click_refreshed.screenshot_id,
            '"region"', '"x":', '"y":', '"image_width"',
        ):
            self.assertNotIn(secret, exported)

    def test_anthropic_zoom_rejects_invalid_regions_before_mcp_and_preserves_token(self) -> None:
        self._capture()
        current = self.adapter._screenshot
        calls_before = len(self.fake.calls)
        rejected = (
            {},
            {"region": [0, 0, 0, 1]},
            {"region": [0, 0, 1, 0]},
            {"region": [2, 2, 1, 3]},
            {"region": [-1, 0, 1, 1]},
            {"region": [0, 0, 641, 1]},
            {"region": [0, 0, 1, 481]},
            {"region": [True, 0, 1, 1]},
            {"region": [0, 0.0, 1, 1]},
            {"region": [0, 0, 1]},
            {"region": [0, 0, 1, 1], "extra": "ZOOM_EXTRA_SENTINEL"},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(f"ANTHROPIC_ZOOM_BAD_{index}", "zoom", tool_input)
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)
        self.assertIs(self.adapter._screenshot, current)

    def test_anthropic_zoom_transport_failure_consumes_token_without_input_claim_or_retry(self) -> None:
        timeline = OperationTimeline()
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55, timeline=timeline)
        adapter.handle_response(_anthropic_response(_anthropic_call("zoom-fail-screen", "screenshot", {})))
        fake.raise_next = TimeoutError("ZOOM_RAW_ERROR_SENTINEL")
        result = adapter.handle_response(
            _anthropic_response(_anthropic_call("zoom-fail-tool", "zoom", {"region": [1, 2, 8, 9]}))
        )
        self.assertTrue(result.provider_output[0]["is_error"])
        message = result.provider_output[0]["content"][0]["text"]
        self.assertNotIn("may have been posted", message)
        self.assertNotIn("ZOOM_RAW_ERROR_SENTINEL", message)
        self.assertIsNone(adapter._screenshot)
        calls_after_timeout = len(fake.calls)
        stale = adapter.handle_response(
            _anthropic_response(_anthropic_call("zoom-fail-stale", "left_click", {"coordinate": [2, 3]}))
        )
        self.assertTrue(stale.provider_output[0]["is_error"])
        self.assertEqual(len(fake.calls), calls_after_timeout)
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "zoom"])
        self.assertEqual([event.failure_kind for event in timeline.replay()], [None, "timeout"])

    def test_anthropic_zoom_malformed_crop_response_consumes_token_without_input_claim(self) -> None:
        fake = FakeMCPTransport()
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_response(
            _anthropic_response(_anthropic_call("zoom-bad-screen", "screenshot", {}))
        )
        fake.metadata_override = {"image_width": 99}
        result = adapter.handle_response(
            _anthropic_response(
                _anthropic_call("zoom-bad-response", "zoom", {"region": [1, 2, 20, 30]})
            )
        )
        self.assertTrue(result.provider_output[0]["is_error"])
        self.assertNotIn("may have been posted", result.provider_output[0]["content"][0]["text"])
        self.assertIsNone(adapter._screenshot)
        self.assertEqual(len(fake.calls), 2)

    def test_confirmed_refusal_says_nothing_was_sent_and_why(self) -> None:
        fake, openai = self._refusing_openai(_refusal("PERMISSION_DENIED"))
        with self.assertRaises(MCPDispatchError) as caught:
            openai.handle_call(_openai_call("refused", {"type": "click", "button": "left", "x": 1, "y": 1}))
        self.assertFalse(caught.exception.outcome_unknown)
        self.assertEqual(caught.exception.refusal_code, "PERMISSION_DENIED")
        self._assert_refusal_text(str(caught.exception))
        calls = len(fake.calls)
        with self.assertRaises(StaleScreenshotError):
            openai.handle_call(_openai_call("after", {"type": "click", "button": "left", "x": 1, "y": 1}))
        self.assertEqual(len(fake.calls), calls)

        self._capture()
        self.fake.failure_next = _refusal("PERMISSION_DENIED")
        result = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("refused-tool", "left_click", {"coordinate": [1, 2]}))
        )
        self.assertTrue(result.provider_output[0]["is_error"])
        self._assert_refusal_text(result.provider_output[0]["content"][0]["text"])

    def test_confirmed_refusal_stops_batches_without_an_unknown_outcome(self) -> None:
        fake, openai = self._refusing_openai(_refusal("BUSY"), actions={"type"})
        with self.assertRaises(OpenAIComputerBatchError) as caught:
            openai.handle_call(_openai_call(
                "refused-batch",
                {"type": "click", "button": "left", "x": 1, "y": 1},
                {"type": "type", "text": "BATCH_PRIVATE_TEXT_SENTINEL"},
                {"type": "click", "button": "left", "x": 2, "y": 2},
            ))
        self.assertFalse(caught.exception.outcome_unknown)
        self.assertEqual(caught.exception.refusal_code, "BUSY")
        self.assertEqual(caught.exception.completed_actions, 1)
        self.assertIn("refused and not sent. BUSY:", str(caught.exception))
        self.assertEqual([call[1]["action"] for call in fake.calls], ["screenshot", "click", "type"])

        self._capture()
        self.fake.failure_actions = {"type"}
        self.fake.failure_next = _refusal("BUSY")
        result = self.adapter.handle_response(_anthropic_response(
            _anthropic_call("batch-click", "left_click", {"coordinate": [1, 2]}),
            _anthropic_call("batch-type", "type", {"text": "x"}),
            _anthropic_call("batch-last", "left_click", {"coordinate": [1, 2]}),
        ))
        self.assertFalse(result.mcp_evidence["batch"]["outcome_unknown"])
        self.assertEqual(result.mcp_evidence["batch"]["failed_action_index"], 2)
        message = result.provider_output[1]["content"][0]["text"]
        self.assertIn("refused and not sent. BUSY:", message)
        self.assertNotIn("SERVER_MESSAGE_SENTINEL", json.dumps(result.provider_output))

    def test_unconfirmed_failures_still_warn_that_input_may_have_been_sent(self) -> None:
        body = json.loads(_refusal("BUSY"))["error"]
        unclear = [
            _refusal("OUTCOME_UNKNOWN"), _refusal("OUTCOME_UNKNOWN", delivered="unknown"),
            _refusal("BUSY", delivered=True), _refusal("BUSY", delivered="unknown"), _refusal("BUSY", delivered=0),
            _refusal("NEW_CODE"), json.dumps({"error": {k: v for k, v in body.items() if k != "delivered"}}),
            json.dumps({"error": {**body, "code": ["BUSY"]}}), json.dumps({"error": "BUSY"}), json.dumps([body]),
            "not JSON", "[" * 100_000,
        ]
        for text in unclear:
            with self.subTest(text=text[:80]):
                _, openai = self._refusing_openai(text)
                with self.assertRaises(MCPDispatchError) as caught:
                    openai.handle_call(_openai_call("unclear", {"type": "click", "button": "left", "x": 1, "y": 1}))
                self.assertTrue(caught.exception.outcome_unknown)
                self.assertIsNone(caught.exception.refusal_code)
                self.assertIn("may have been sent", str(caught.exception))

    def test_every_server_failure_code_has_a_refusal_reason(self) -> None:
        source = (Path(__file__).resolve().parents[1] / "Sources/MacControl/Failure.swift").read_text("utf-8")
        codes = set(re.findall(r'^    case \w+ = "([A-Z_]+)"', source, re.MULTILINE))
        self.assertIn("OUTCOME_UNKNOWN", codes)
        self.assertEqual(set(_REFUSAL_REASONS), codes - {"OUTCOME_UNKNOWN"})

    def _refusing_openai(self, failure: str, actions: set[str] | None = None):
        fake = FakeMCPTransport()
        fake.failure_actions = actions or fake.failure_actions
        adapter = OpenAIComputerAdapter(fake, app="TestApp", window_id=55)
        adapter.handle_call(_openai_call("refusal-screenshot", {"type": "screenshot"}))
        fake.failure_next = failure
        return fake, adapter

    def _assert_refusal_text(self, message: str) -> None:
        self.assertIn("nothing was sent to the app", message)
        self.assertIn("PERMISSION_DENIED: A macOS permission, such as Accessibility", message)
        self.assertIn("fresh screenshot", message)
        self.assertNotIn("may have been", message)
        self.assertNotIn("SERVER_MESSAGE_SENTINEL", message)

    def test_anthropic_server_timeout_returns_error_without_retry(self) -> None:
        self._capture()
        self.fake.raise_next = TimeoutError("synthetic timeout")
        result = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-timeout", "left_click", {"coordinate": [1, 2]}))
        )
        self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(result.provider_output[0]["tool_use_id"], "tool-timeout")
        self.assertEqual(len(self.fake.calls), 2)
        message = result.provider_output[0]["content"][0]["text"]
        self.assertIn("may have been posted", message)
        self.assertIn("Do not resend it", message)
        calls_after_timeout = len(self.fake.calls)
        stale = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-after-timeout", "left_click", {"coordinate": [1, 2]}))
        )
        self.assertTrue(stale.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_after_timeout)

    def test_anthropic_protocol_error_warns_against_resend(self) -> None:
        self._capture()
        self.fake.metadata_override = {"delivered": True}
        result = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-mismatch", "left_click", {"coordinate": [1, 2]}))
        )
        self.assertTrue(result.provider_output[0]["is_error"])
        message = result.provider_output[0]["content"][0]["text"]
        self.assertIn("may have been posted", message)
        self.assertIn("Do not resend it", message)
        self.assertIn("fresh screenshot", message)
        calls_after_error = len(self.fake.calls)
        stale = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-no-retry", "left_click", {"coordinate": [1, 2]}))
        )
        self.assertTrue(stale.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_after_error)

    def test_anthropic_refuses_images_over_current_toolset_limits(self) -> None:
        fake = FakeMCPTransport(width=3000, height=1000)
        adapter = AnthropicComputerAdapter(fake, app="TestApp", window_id=55)
        rejected = adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-large", "screenshot", {}))
        )
        self.assertTrue(rejected.provider_output[0]["is_error"])
        self.assertIn("does not resize", rejected.provider_output[0]["content"][0]["text"])
        calls_after_rejection = len(fake.calls)
        stale = adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-large-stale", "left_click", {"coordinate": [1, 2]}))
        )
        self.assertTrue(stale.provider_output[0]["is_error"])
        self.assertEqual(len(fake.calls), calls_after_rejection)


class AsyncComputerAdapterTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_openai_click_then_type_batch_uses_fresh_tokens_and_final_screenshot(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncOpenAIComputerAdapter(
            transport, app="TestApp", window_id=55, timeline=timeline
        )
        await adapter.handle_call(
            _openai_call("async-batch-initial-screenshot", {"type": "screenshot"})
        )
        result = await adapter.handle_call(
            _openai_call(
                "async-batch-click-type",
                {"type": "click", "button": "left", "x": 20, "y": 30},
                {"type": "type", "text": "ASYNC_BATCH_PRIVATE_TEXT_SENTINEL"},
            )
        )
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "type"])
        self.assertEqual(transport.calls[1][1]["screenshot_id"], "synthetic-1")
        self.assertEqual(transport.calls[2][1]["screenshot_id"], "synthetic-2")
        self.assertEqual(transport.calls[2][1]["text"], "ASYNC_BATCH_PRIVATE_TEXT_SENTINEL")
        self.assertEqual(result.provider_output["call_id"], "async-batch-click-type")
        self.assertEqual(result.provider_output["output"]["type"], "computer_screenshot")
        self.assertEqual(result.mcp_evidence["action"], "type")
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "click", "type"])
        self.assertNotIn("ASYNC_BATCH_PRIVATE_TEXT_SENTINEL", timeline.to_json())
        self.assertNotIn("async-batch-click-type", timeline.to_json())

    async def test_async_openai_batch_prevalidation_rejects_without_consuming_token(self) -> None:
        cases = (
            ("empty", []),
            ("over-limit", [{"type": "click", "button": "left", "x": 1, "y": 1}] * 17),
            (
                "screenshot-mid-batch",
                [{"type": "click", "button": "left", "x": 1, "y": 1}, {"type": "screenshot"}],
            ),
            (
                "malformed-later",
                [
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "type", "text": "ok"},
                    {"type": "click", "button": "left", "x": 640, "y": 1},
                ],
            ),
        )
        for name, actions in cases:
            with self.subTest(case=name):
                fake = FakeMCPTransport()
                transport = AsyncFakeMCPTransport(fake)
                adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
                await adapter.handle_call(
                    _openai_call(f"async-{name}-screenshot", {"type": "screenshot"})
                )
                current = adapter._screenshot
                with self.assertRaises(UnsupportedActionError):
                    await adapter.handle_call(_openai_call(f"async-{name}-batch", *actions))
                self.assertEqual(len(transport.calls), 1)
                self.assertIs(adapter._screenshot, current)

    async def test_async_openai_batch_checks_keyboard_readiness_before_each_action(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_call(
            _openai_call("async-dynamic-ready-screenshot", {"type": "screenshot"})
        )
        with self.assertRaises(OpenAIComputerBatchError) as caught:
            await adapter.handle_call(
                _openai_call(
                    "async-dynamic-ready-batch",
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "click", "button": "right", "x": 2, "y": 2},
                    {"type": "type", "text": "ASYNC_DYNAMIC_GATE_SENTINEL"},
                )
            )
        self.assertEqual(caught.exception.action_index, 3)
        self.assertEqual(caught.exception.completed_actions, 2)
        self.assertFalse(caught.exception.outcome_unknown)
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "right_click"])

    async def test_async_openai_partial_failure_stops_invalidates_and_does_not_retry(self) -> None:
        fake = FakeMCPTransport()

        class AsyncFailOnTypeTransport:
            def __init__(self) -> None:
                self.calls: list[tuple[str, dict[str, Any], float]] = []
                self.delegate = AsyncFakeMCPTransport(fake)

            async def __call__(
                self,
                name: str,
                arguments: Mapping[str, Any],
                *,
                timeout: float,
            ) -> Mapping[str, Any]:
                args = dict(arguments)
                self.calls.append((name, args, timeout))
                if args["action"] == "type":
                    raise TimeoutError("ASYNC_BATCH_PRIVATE_EXCEPTION_SENTINEL")
                return await self.delegate(name, args, timeout=timeout)

        transport = AsyncFailOnTypeTransport()
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_call(
            _openai_call("async-partial-initial-screenshot", {"type": "screenshot"})
        )
        with self.assertRaises(OpenAIComputerBatchError) as caught:
            await adapter.handle_call(
                _openai_call(
                    "async-partial-batch",
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "type", "text": "ASYNC_BATCH_PRIVATE_TEXT_SENTINEL"},
                    {"type": "click", "button": "left", "x": 2, "y": 2},
                )
            )
        error = caught.exception
        self.assertEqual(error.action_index, 2)
        self.assertEqual(error.action_count, 3)
        self.assertEqual(error.completed_actions, 1)
        self.assertTrue(error.outcome_unknown)
        self.assertTrue(error.timed_out)
        self.assertIn("action 2 of 3", str(error))
        self.assertIn("1 earlier action(s) completed", str(error))
        self.assertIn("UI effects remain unverified", str(error))
        self.assertNotIn("ASYNC_BATCH_PRIVATE_EXCEPTION_SENTINEL", str(error))
        self.assertNotIn("ASYNC_BATCH_PRIVATE_TEXT_SENTINEL", str(error))
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "type"])
        calls_after_failure = len(transport.calls)
        with self.assertRaises(StaleScreenshotError):
            await adapter.handle_call(
                _openai_call(
                    "async-partial-no-retry",
                    {"type": "click", "button": "left", "x": 2, "y": 2},
                )
            )
        self.assertEqual(len(transport.calls), calls_after_failure)

    async def test_openai_screenshot_and_click_keep_provider_shape_and_redact_timeline(self) -> None:
        image_marker = b"ASYNC_OPENAI_IMAGE_BYTES_SENTINEL"
        fake = FakeMCPTransport(image_marker=image_marker)
        fake.screenshot_id_prefix = "ASYNC_OPENAI_SCREENSHOT_ID_SENTINEL"
        fake.metadata_extra = {"ocr": "ASYNC_OPENAI_OCR_SENTINEL"}
        fake.response_extra = {"response_body": "ASYNC_OPENAI_RESPONSE_SENTINEL"}
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncOpenAIComputerAdapter(
            transport,
            app="ASYNC_OPENAI_APP_SENTINEL",
            window_id=55,
            timeout=12.5,
            timeline=timeline,
        )

        screenshot_call = _openai_call(
            "ASYNC_OPENAI_CALL_SCREENSHOT_SENTINEL", {"type": "screenshot"}
        )
        click_call = _openai_call(
            "ASYNC_OPENAI_CALL_CLICK_SENTINEL",
            {"type": "click", "button": "left", "x": 613, "y": 479},
        )
        type_call = _openai_call(
            "ASYNC_OPENAI_CALL_TYPE_SENTINEL",
            {"type": "type", "text": "ASYNC_OPENAI_INPUT_TEXT_SENTINEL"},
        )
        screenshot = await adapter.handle_call(screenshot_call)
        first_screenshot_id = fake.latest_screenshot_id
        click = await adapter.handle_call(click_call)
        typed = await adapter.handle_call(type_call)

        sync_fake = FakeMCPTransport(image_marker=image_marker)
        sync_fake.screenshot_id_prefix = "ASYNC_OPENAI_SCREENSHOT_ID_SENTINEL"
        sync_fake.metadata_extra = {"ocr": "ASYNC_OPENAI_OCR_SENTINEL"}
        sync_fake.response_extra = {"response_body": "ASYNC_OPENAI_RESPONSE_SENTINEL"}
        sync_adapter = OpenAIComputerAdapter(
            sync_fake,
            app="ASYNC_OPENAI_APP_SENTINEL",
            window_id=55,
            timeout=12.5,
        )
        self.assertEqual(screenshot, sync_adapter.handle_call(screenshot_call))
        self.assertEqual(click, sync_adapter.handle_call(click_call))
        self.assertEqual(typed, sync_adapter.handle_call(type_call))

        self.assertEqual(screenshot.provider_output["type"], "computer_call_output")
        self.assertEqual(screenshot.provider_output["call_id"], "ASYNC_OPENAI_CALL_SCREENSHOT_SENTINEL")
        self.assertTrue(screenshot.provider_output["output"]["image_url"].startswith("data:image/jpeg;base64,"))
        self.assertEqual(click.provider_output["call_id"], "ASYNC_OPENAI_CALL_CLICK_SENTINEL")
        self.assertEqual(len(transport.calls), 3)
        self.assertEqual([call[0] for call in transport.calls], ["mac_computer_use"] * 3)
        self.assertTrue(all(call[2] == 12.5 for call in transport.calls))
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "type"])
        self.assertEqual(transport.calls[1][1]["screenshot_id"], first_screenshot_id)
        events = tuple(timeline.replay())
        self.assertEqual([event.action for event in events], ["screenshot", "click", "type"])
        self.assertTrue(all(event.operation_path == "computer_use_visual" for event in events))
        self.assertTrue(all(event.state == "transport_returned" for event in events))
        self.assertTrue(all(event.failure_kind is None for event in events))
        exported = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in events], sort_keys=True)
        secrets = (
            "ASYNC_OPENAI_IMAGE_BYTES_SENTINEL", fake.jpeg,
            "ASYNC_OPENAI_SCREENSHOT_ID_SENTINEL", "ASYNC_OPENAI_OCR_SENTINEL",
            "ASYNC_OPENAI_RESPONSE_SENTINEL", "ASYNC_OPENAI_APP_SENTINEL",
            "ASYNC_OPENAI_CALL_SCREENSHOT_SENTINEL", "ASYNC_OPENAI_CALL_CLICK_SENTINEL",
            "ASYNC_OPENAI_CALL_TYPE_SENTINEL", "ASYNC_OPENAI_INPUT_TEXT_SENTINEL",
            "613", "479", str(fake.window_id),
        )
        for secret in secrets:
            self.assertNotIn(secret, exported)
            self.assertNotIn(secret, replayed)
        self.assertNotIn("verified", exported)
        self.assertNotIn("delivered", exported)

    async def test_anthropic_screenshot_and_click_keep_tool_result_shape_and_redact_timeline(self) -> None:
        image_marker = b"ASYNC_ANTHROPIC_IMAGE_BYTES_SENTINEL"
        fake = FakeMCPTransport(image_marker=image_marker)
        fake.screenshot_id_prefix = "ASYNC_ANTHROPIC_SCREENSHOT_ID_SENTINEL"
        fake.metadata_extra = {"ocr_text": "ASYNC_ANTHROPIC_OCR_SENTINEL"}
        fake.response_extra = {"response_body": "ASYNC_ANTHROPIC_RESPONSE_SENTINEL"}
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport,
            app="ASYNC_ANTHROPIC_APP_SENTINEL",
            window_id=55,
            timeout=15.0,
            timeline=timeline,
        )

        screenshot_response = _anthropic_response(
            _anthropic_call("ASYNC_ANTHROPIC_TOOL_SCREENSHOT_SENTINEL", "screenshot", {})
        )
        click_response = _anthropic_response(
            _anthropic_call(
                "ASYNC_ANTHROPIC_TOOL_CLICK_SENTINEL",
                "left_click",
                {"coordinate": [613, 479], "text": "shift"},
            )
        )
        type_response = _anthropic_response(
            _anthropic_call(
                "ASYNC_ANTHROPIC_TOOL_TYPE_SENTINEL",
                "type",
                {"text": "ASYNC_ANTHROPIC_INPUT_TEXT_SENTINEL"},
            )
        )
        screenshot = await adapter.handle_response(screenshot_response)
        click = await adapter.handle_response(click_response)
        typed = await adapter.handle_response(type_response)

        sync_fake = FakeMCPTransport(image_marker=image_marker)
        sync_fake.screenshot_id_prefix = "ASYNC_ANTHROPIC_SCREENSHOT_ID_SENTINEL"
        sync_fake.metadata_extra = {"ocr_text": "ASYNC_ANTHROPIC_OCR_SENTINEL"}
        sync_fake.response_extra = {"response_body": "ASYNC_ANTHROPIC_RESPONSE_SENTINEL"}
        sync_adapter = AnthropicComputerAdapter(
            sync_fake,
            app="ASYNC_ANTHROPIC_APP_SENTINEL",
            window_id=55,
            timeout=15.0,
        )
        self.assertEqual(screenshot, sync_adapter.handle_response(screenshot_response))
        self.assertEqual(click, sync_adapter.handle_response(click_response))
        self.assertEqual(typed, sync_adapter.handle_response(type_response))

        self.assertEqual(screenshot.provider_output[0]["type"], "tool_result")
        self.assertEqual(screenshot.provider_output[0]["tool_use_id"], "ASYNC_ANTHROPIC_TOOL_SCREENSHOT_SENTINEL")
        self.assertEqual(screenshot.provider_output[0]["toolset_name"], "computer")
        self.assertIn("image", [part["type"] for part in screenshot.provider_output[0]["content"]])
        self.assertEqual(click.provider_output[0]["tool_use_id"], "ASYNC_ANTHROPIC_TOOL_CLICK_SENTINEL")
        self.assertEqual(len(transport.calls), 3)
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "type"])
        self.assertTrue(all(call[2] == 15.0 for call in transport.calls))
        events = tuple(timeline.replay())
        self.assertEqual([event.action for event in events], ["screenshot", "click", "type"])
        self.assertTrue(all(event.state == "transport_returned" for event in events))
        self.assertTrue(all(event.failure_kind is None for event in events))
        exported = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in events], sort_keys=True)
        secrets = (
            "ASYNC_ANTHROPIC_IMAGE_BYTES_SENTINEL", fake.jpeg,
            "ASYNC_ANTHROPIC_SCREENSHOT_ID_SENTINEL", "ASYNC_ANTHROPIC_OCR_SENTINEL",
            "ASYNC_ANTHROPIC_RESPONSE_SENTINEL", "ASYNC_ANTHROPIC_APP_SENTINEL",
            "ASYNC_ANTHROPIC_TOOL_SCREENSHOT_SENTINEL", "ASYNC_ANTHROPIC_TOOL_CLICK_SENTINEL",
            "ASYNC_ANTHROPIC_TOOL_TYPE_SENTINEL", "ASYNC_ANTHROPIC_INPUT_TEXT_SENTINEL",
            "613", "479", "shift", str(fake.window_id),
        )
        for secret in secrets:
            self.assertNotIn(secret, exported)
            self.assertNotIn(secret, replayed)
        self.assertNotIn("verified", exported)
        self.assertNotIn("delivered", exported)

    async def test_async_anthropic_batch_click_then_type_returns_ordered_results(self) -> None:
        fake = FakeMCPTransport()
        fake.metadata_extra = {"ocr_text": "ASYNC_ANTHROPIC_BATCH_OCR_SENTINEL"}
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport, app="ASYNC_ANTHROPIC_BATCH_APP_SENTINEL", window_id=55, timeline=timeline
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_BATCH_SCREEN", "screenshot", {}))
        )
        initial_token = adapter._screenshot.screenshot_id

        result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_BATCH_CLICK_ID", "left_click", {"coordinate": [10, 20]}),
                _anthropic_call(
                    "ASYNC_ANTHROPIC_BATCH_TYPE_ID", "type",
                    {"text": "ASYNC_ANTHROPIC_BATCH_PRIVATE_TEXT_SENTINEL"},
                ),
            )
        )
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "type"])
        self.assertEqual(transport.calls[1][1]["screenshot_id"], initial_token)
        self.assertNotEqual(transport.calls[2][1]["screenshot_id"], initial_token)
        self.assertEqual(
            [block["tool_use_id"] for block in result.provider_output],
            ["ASYNC_ANTHROPIC_BATCH_CLICK_ID", "ASYNC_ANTHROPIC_BATCH_TYPE_ID"],
        )
        self.assertNotIn("image", [item["type"] for item in result.provider_output[0]["content"]])
        self.assertIn("image", [item["type"] for item in result.provider_output[1]["content"]])
        self.assertEqual(result.mcp_evidence["batch"]["completed_actions"], 2)
        self.assertEqual([item["action"] for item in result.mcp_evidence["transport_evidence"]], ["click", "type"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "click", "type"])
        diagnostic_payload = json.dumps({"evidence": result.mcp_evidence, "timeline": timeline.to_json()})
        for secret in (
            "ASYNC_ANTHROPIC_BATCH_APP_SENTINEL", "ASYNC_ANTHROPIC_BATCH_SCREEN",
            "ASYNC_ANTHROPIC_BATCH_CLICK_ID", "ASYNC_ANTHROPIC_BATCH_TYPE_ID",
            "ASYNC_ANTHROPIC_BATCH_PRIVATE_TEXT_SENTINEL", "ASYNC_ANTHROPIC_BATCH_OCR_SENTINEL",
            initial_token, "screenshot_id", "ocr_text", '"pid"',
        ):
            self.assertNotIn(secret, diagnostic_payload)
        full_output = json.dumps(result.provider_output)
        self.assertNotIn("ASYNC_ANTHROPIC_BATCH_PRIVATE_TEXT_SENTINEL", full_output)

    async def test_async_anthropic_batch_prevalidation_preserves_token_and_rejects_over_limit(self) -> None:
        for label, blocks in (
            (
                "malformed-later",
                (
                    _anthropic_call("ASYNC_BATCH_VALID_FIRST", "left_click", {"coordinate": [1, 2]}),
                    _anthropic_call(
                        "ASYNC_BATCH_INVALID_LATER", "type",
                        {"text": "ASYNC_BATCH_PRIVATE_SENTINEL", "extra": "ASYNC_BATCH_EXTRA_SENTINEL"},
                    ),
                ),
            ),
            (
                "screenshot-mid-batch",
                (
                    _anthropic_call("ASYNC_BATCH_SCREENSHOT_FIRST", "screenshot", {}),
                    _anthropic_call("ASYNC_BATCH_SCREENSHOT_LATER", "left_click", {"coordinate": [1, 2]}),
                ),
            ),
            (
                "zoom-mid-batch",
                (
                    _anthropic_call("ASYNC_BATCH_ZOOM_FIRST", "zoom", {"region": [0, 0, 2, 2]}),
                    _anthropic_call("ASYNC_BATCH_ZOOM_LATER", "type", {"text": "safe"}),
                ),
            ),
        ):
            with self.subTest(case=label):
                fake = FakeMCPTransport()
                transport = AsyncFakeMCPTransport(fake)
                adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
                await adapter.handle_response(
                    _anthropic_response(_anthropic_call(f"ASYNC_BATCH_{label}_SCREEN", "screenshot", {}))
                )
                current = adapter._screenshot
                result = await adapter.handle_response(_anthropic_response(*blocks))
                self.assertEqual(len(transport.calls), 1)
                self.assertIs(adapter._screenshot, current)
                self.assertEqual(len(result.provider_output), len(blocks))
                self.assertTrue(all(block["is_error"] for block in result.provider_output))
                self.assertTrue(result.mcp_evidence["batch"]["prevalidation_failed"])
                rendered = json.dumps(result.provider_output)
                self.assertNotIn("ASYNC_BATCH_PRIVATE_SENTINEL", rendered)
                self.assertNotIn("ASYNC_BATCH_EXTRA_SENTINEL", rendered)

        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_BATCH_LIMIT_SCREEN", "screenshot", {}))
        )
        current = adapter._screenshot
        over_limit = await adapter.handle_response(
            _anthropic_response(*(
                _anthropic_call(f"ASYNC_BATCH_LIMIT_{index}", "left_click", {"coordinate": [1, 2]})
                for index in range(17)
            ))
        )
        self.assertEqual(len(over_limit.provider_output), 17)
        self.assertTrue(all(block["is_error"] for block in over_limit.provider_output))
        self.assertEqual(len(transport.calls), 1)
        self.assertIs(adapter._screenshot, current)

        # The inclusive upper bound is executable in the async path as well.
        waits = tuple(
            _anthropic_call(f"ASYNC_BATCH_ACCEPTED_{index}", "wait", {"duration": 0})
            for index in range(16)
        )
        real_sleep = asyncio.sleep

        async def mocked_sleep(seconds: float) -> None:
            if seconds == 0:
                await real_sleep(0)

        with patch("clients.maccontrol_computer.asyncio.sleep", new=mocked_sleep):
            accepted = await adapter.handle_response(_anthropic_response(*waits))
        self.assertEqual(len(accepted.provider_output), 16)
        self.assertTrue(all("is_error" not in block for block in accepted.provider_output))
        self.assertEqual(accepted.mcp_evidence["batch"]["completed_actions"], 16)
        self.assertEqual(len(transport.calls), 17)

    async def test_async_anthropic_batch_stops_on_timeout_and_preserves_halt_order(self) -> None:
        fake = FakeMCPTransport()

        class AsyncFailOnTypeTransport:
            def __init__(self) -> None:
                self.calls: list[tuple[str, dict[str, Any], float]] = []
                self.delegate = AsyncFakeMCPTransport(fake)

            async def __call__(
                self, name: str, arguments: Mapping[str, Any], *, timeout: float
            ) -> Mapping[str, Any]:
                args = dict(arguments)
                self.calls.append((name, args, timeout))
                if args["action"] == "type":
                    raise TimeoutError("ASYNC_ANTHROPIC_BATCH_TIMEOUT_SENTINEL")
                return await self.delegate(name, args, timeout=timeout)

        transport = AsyncFailOnTypeTransport()
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport, app="ASYNC_ANTHROPIC_BATCH_FAILURE_APP", window_id=55, timeline=timeline
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_BATCH_FAILURE_SCREEN", "screenshot", {}))
        )
        result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_BATCH_FAILURE_CLICK", "left_click", {"coordinate": [1, 2]}),
                _anthropic_call(
                    "ASYNC_ANTHROPIC_BATCH_FAILURE_TYPE", "type",
                    {"text": "ASYNC_ANTHROPIC_BATCH_FAILURE_TEXT"},
                ),
                _anthropic_call("ASYNC_ANTHROPIC_BATCH_FAILURE_LATER", "left_click", {"coordinate": [3, 4]}),
            )
        )
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click", "type"])
        self.assertEqual(len(result.provider_output), 3)
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertIn("image", [item["type"] for item in result.provider_output[0]["content"]])
        self.assertTrue(result.provider_output[1]["is_error"])
        self.assertTrue(result.provider_output[2]["is_error"])
        self.assertEqual(
            result.provider_output[2]["content"][0]["text"],
            "Not executed: an earlier computer action in this turn failed.",
        )
        self.assertEqual(result.mcp_evidence["batch"]["failed_action_index"], 2)
        self.assertEqual(result.mcp_evidence["batch"]["completed_actions"], 1)
        self.assertTrue(result.mcp_evidence["batch"]["outcome_unknown"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "click", "type"])
        self.assertEqual(tuple(timeline.replay())[-1].failure_kind, "timeout")
        self.assertNotIn("ASYNC_ANTHROPIC_BATCH_TIMEOUT_SENTINEL", json.dumps(result.provider_output))
        self.assertNotIn("ASYNC_ANTHROPIC_BATCH_FAILURE_TEXT", json.dumps(result.provider_output))
        self.assertNotIn("ASYNC_ANTHROPIC_BATCH_FAILURE_CLICK", timeline.to_json())
        self.assertIsNone(adapter._screenshot)
        calls_after_failure = len(transport.calls)
        stale = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_BATCH_NO_RETRY", "left_click", {"coordinate": [2, 3]})
            )
        )
        self.assertTrue(stale.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_after_failure)

    async def test_async_anthropic_batch_stops_on_geometry_change_and_cancellation(self) -> None:
        fake = FakeMCPTransport()

        class AsyncResizeTransport:
            def __init__(self) -> None:
                self.delegate = AsyncFakeMCPTransport(fake)
                self.calls: list[tuple[str, dict[str, Any], float]] = []
                self.resized = False

            async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                args = dict(arguments)
                self.calls.append((name, args, timeout))
                if args["action"] == "click" and not self.resized:
                    fake.width = 800
                    self.resized = True
                return await self.delegate(name, args, timeout=timeout)

        transport = AsyncResizeTransport()
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_GEOMETRY_SCREEN", "screenshot", {}))
        )
        geometry = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_GEOMETRY_CLICK", "left_click", {"coordinate": [1, 2]}),
                _anthropic_call("ASYNC_ANTHROPIC_GEOMETRY_MOVE", "mouse_move", {"coordinate": [3, 4]}),
                _anthropic_call("ASYNC_ANTHROPIC_GEOMETRY_LATER", "type", {"text": "GEOMETRY_PRIVATE"}),
            )
        )
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "click"])
        self.assertEqual(geometry.mcp_evidence["batch"]["failed_action_index"], 2)
        self.assertIsNone(adapter._screenshot)
        self.assertEqual(
            geometry.provider_output[2]["content"][0]["text"],
            "Not executed: an earlier computer action in this turn failed.",
        )

        cancelled_fake = FakeMCPTransport()
        started = asyncio.Event()

        class AsyncCancelOnTypeTransport:
            def __init__(self) -> None:
                self.delegate = AsyncFakeMCPTransport(cancelled_fake)
                self.calls: list[tuple[str, dict[str, Any], float]] = []

            async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                args = dict(arguments)
                self.calls.append((name, args, timeout))
                if args["action"] == "type":
                    started.set()
                    await asyncio.Future()
                return await self.delegate(name, args, timeout=timeout)

        cancel_transport = AsyncCancelOnTypeTransport()
        cancel_timeline = OperationTimeline()
        cancel_adapter = AsyncAnthropicComputerAdapter(
            cancel_transport, app="TestApp", window_id=55, timeline=cancel_timeline
        )
        await cancel_adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_CANCEL_SCREEN", "screenshot", {}))
        )
        batch_task = asyncio.create_task(
            cancel_adapter.handle_response(
                _anthropic_response(
                    _anthropic_call("ASYNC_ANTHROPIC_CANCEL_CLICK", "left_click", {"coordinate": [1, 2]}),
                    _anthropic_call("ASYNC_ANTHROPIC_CANCEL_TYPE", "type", {"text": "CANCEL_PRIVATE"}),
                    _anthropic_call("ASYNC_ANTHROPIC_CANCEL_LATER", "left_click", {"coordinate": [3, 4]}),
                )
            )
        )
        await asyncio.wait_for(started.wait(), timeout=1.0)
        batch_task.cancel("ASYNC_ANTHROPIC_BATCH_CANCEL_SENTINEL")
        with self.assertRaises(asyncio.CancelledError):
            await batch_task
        self.assertEqual([call[1]["action"] for call in cancel_transport.calls], ["screenshot", "click", "type"])
        self.assertIsNone(cancel_adapter._screenshot)
        self.assertEqual([event.action for event in cancel_timeline.replay()], ["screenshot", "click", "type"])
        self.assertEqual(tuple(cancel_timeline.replay())[-1].failure_kind, "interrupted")
        self.assertNotIn("ASYNC_ANTHROPIC_BATCH_CANCEL_SENTINEL", cancel_timeline.to_json())

    async def test_timeout_and_ordinary_error_are_classified_without_retry_for_both_providers(self) -> None:
        scenarios = (
            ("openai", TimeoutError("ASYNC_TIMEOUT_SENTINEL"), "timeout"),
            ("openai", RuntimeError("ASYNC_OPENAI_EXCEPTION_SENTINEL"), "transport_error"),
            ("anthropic", TimeoutError("ASYNC_ANTHROPIC_TIMEOUT_SENTINEL"), "timeout"),
            ("anthropic", RuntimeError("ASYNC_EXCEPTION_SENTINEL"), "transport_error"),
        )
        for provider, raised, expected_kind in scenarios:
            with self.subTest(provider=provider, expected_kind=expected_kind):
                fake = FakeMCPTransport()
                transport = AsyncFakeMCPTransport(fake)
                timeline = OperationTimeline()
                if provider == "openai":
                    adapter = AsyncOpenAIComputerAdapter(
                        transport, app="TestApp", window_id=55, timeline=timeline
                    )
                    await adapter.handle_call(
                        _openai_call("ASYNC_FAILURE_OPENAI_SCREENSHOT", {"type": "screenshot"})
                    )
                    fake.raise_next = raised
                    with self.assertRaises(MCPDispatchError) as caught:
                        await adapter.handle_call(_openai_call(
                            "ASYNC_FAILURE_OPENAI_INPUT",
                            {"type": "click", "button": "left", "x": 10, "y": 10},
                        ))
                    self.assertTrue(caught.exception.outcome_unknown)
                    if isinstance(raised, TimeoutError):
                        self.assertTrue(caught.exception.timed_out)
                    calls_after_error = len(transport.calls)
                    with self.assertRaises(StaleScreenshotError):
                        await adapter.handle_call(_openai_call(
                            "ASYNC_FAILURE_OPENAI_NO_RETRY",
                            {"type": "click", "button": "left", "x": 10, "y": 10},
                        ))
                    self.assertEqual(len(transport.calls), calls_after_error)
                else:
                    adapter = AsyncAnthropicComputerAdapter(
                        transport, app="TestApp", window_id=55, timeline=timeline
                    )
                    await adapter.handle_response(
                        _anthropic_response(
                            _anthropic_call("ASYNC_FAILURE_ANTHROPIC_SCREENSHOT", "screenshot", {})
                        )
                    )
                    fake.raise_next = raised
                    result = await adapter.handle_response(
                        _anthropic_response(
                            _anthropic_call(
                                "ASYNC_FAILURE_ANTHROPIC_INPUT",
                                "left_click",
                                {"coordinate": [10, 10]},
                            )
                        )
                    )
                    self.assertTrue(result.provider_output[0]["is_error"])
                    calls_after_error = len(transport.calls)
                    stale = await adapter.handle_response(
                        _anthropic_response(
                            _anthropic_call(
                                "ASYNC_FAILURE_ANTHROPIC_NO_RETRY",
                                "left_click",
                                {"coordinate": [10, 10]},
                            )
                        )
                    )
                    self.assertTrue(stale.provider_output[0]["is_error"])
                    self.assertEqual(len(transport.calls), calls_after_error)
                self.assertEqual(len(transport.calls), 2)
                self.assertEqual(len(fake.calls), 2)
                events = tuple(timeline.replay())
                self.assertEqual([event.state for event in events], ["transport_returned", "transport_raised"])
                self.assertEqual([event.failure_kind for event in events], [None, expected_kind])
                exported = timeline.to_json()
                self.assertNotIn(str(raised), exported)
                self.assertNotIn(type(raised).__name__, exported)

    async def test_cancellation_is_reraised_and_consumes_input_token_without_retry(self) -> None:
        for provider in ("openai", "anthropic"):
            with self.subTest(provider=provider):
                fake = FakeMCPTransport()
                timeline = OperationTimeline()
                started = asyncio.Event()
                cancellations: list[asyncio.CancelledError] = []
                calls: list[tuple[str, Mapping[str, Any], float]] = []

                async def transport(
                    name: str,
                    arguments: Mapping[str, Any],
                    *,
                    timeout: float,
                ) -> Mapping[str, Any]:
                    calls.append((name, arguments, timeout))
                    if arguments["action"] == "screenshot":
                        return fake(name, arguments, timeout=timeout)
                    started.set()
                    try:
                        await asyncio.Future()
                    except asyncio.CancelledError as cancellation:
                        cancellations.append(cancellation)
                        raise

                if provider == "openai":
                    adapter = AsyncOpenAIComputerAdapter(
                        transport, app="TestApp", window_id=55, timeline=timeline
                    )
                    await adapter.handle_call(
                        _openai_call("ASYNC_CANCEL_SCREENSHOT_CALL", {"type": "screenshot"})
                    )

                    async def dispatch_input() -> Any:
                        return await adapter.handle_call(
                            _openai_call(
                                "ASYNC_CANCEL_INPUT_CALL",
                                {"type": "click", "button": "left", "x": 10, "y": 10},
                            )
                        )

                else:
                    adapter = AsyncAnthropicComputerAdapter(
                        transport, app="TestApp", window_id=55, timeline=timeline
                    )
                    await adapter.handle_response(
                        _anthropic_response(
                            _anthropic_call("ASYNC_CANCEL_SCREENSHOT_TOOL", "screenshot", {})
                        )
                    )

                    async def dispatch_input() -> Any:
                        return await adapter.handle_response(
                            _anthropic_response(
                                _anthropic_call(
                                    "ASYNC_CANCEL_INPUT_TOOL",
                                    "left_click",
                                    {"coordinate": [10, 10]},
                                )
                            )
                        )

                task = asyncio.create_task(dispatch_input())
                await asyncio.wait_for(started.wait(), timeout=1.0)
                task.cancel("ASYNC_CANCEL_MESSAGE_SENTINEL")
                with self.assertRaises(asyncio.CancelledError):
                    await task

                self.assertTrue(task.cancelled())
                self.assertEqual(len(cancellations), 1)
                self.assertIsInstance(cancellations[0], asyncio.CancelledError)
                self.assertEqual(len(calls), 2)
                events = tuple(timeline.replay())
                self.assertEqual([event.state for event in events], ["transport_returned", "transport_raised"])
                self.assertEqual([event.failure_kind for event in events], [None, "interrupted"])
                exported = timeline.to_json()
                self.assertNotIn("ASYNC_CANCEL_MESSAGE_SENTINEL", exported)
                self.assertNotIn("CancelledError", exported)

                if provider == "openai":
                    with self.assertRaises(StaleScreenshotError):
                        await adapter.handle_call(
                            _openai_call(
                                "ASYNC_CANCEL_RETRY_CALL",
                                {"type": "click", "button": "left", "x": 10, "y": 10},
                            )
                        )
                else:
                    stale = await adapter.handle_response(
                        _anthropic_response(
                            _anthropic_call(
                                "ASYNC_CANCEL_RETRY_TOOL",
                                "left_click",
                                {"coordinate": [10, 10]},
                            )
                        )
                    )
                    self.assertTrue(stale.provider_output[0]["is_error"])
                self.assertEqual(len(calls), 2)

    async def test_openai_wait_invalidates_then_returns_one_fresh_screenshot(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncOpenAIComputerAdapter(
            transport,
            app="ASYNC_WAIT_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        self.assertIn("wait", adapter.supported_actions)
        await adapter.handle_call(_openai_call("ASYNC_WAIT_SCREEN_BEFORE", {"type": "screenshot"}))
        old_token = adapter._screenshot.screenshot_id
        sleep_calls: list[float] = []
        real_asyncio_sleep = asyncio.sleep

        async def mock_sleep(seconds: float) -> None:
            if seconds == 0:
                await real_asyncio_sleep(seconds)
                return
            sleep_calls.append(seconds)
            self.assertEqual(seconds, 2.0)
            self.assertIsNone(adapter._screenshot)

        with patch("clients.maccontrol_computer.asyncio.sleep", new=mock_sleep):
            result = await adapter.handle_call(
                _openai_call("ASYNC_WAIT_CALL_SENTINEL", {"type": "wait"})
            )

        self.assertEqual(sleep_calls, [2.0])
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "screenshot"])
        self.assertNotIn("screenshot_id", transport.calls[-1][1])
        self.assertEqual(result.provider_output["call_id"], "ASYNC_WAIT_CALL_SENTINEL")
        self.assertEqual(set(result.provider_output), {"type", "call_id", "output"})
        self.assertEqual(result.provider_output["type"], "computer_call_output")
        self.assertEqual(result.provider_output["output"]["type"], "computer_screenshot")
        self.assertTrue(result.provider_output["output"]["image_url"].startswith("data:image/jpeg;base64,"))
        self.assertNotIn("screenshot_id", result.mcp_evidence)
        self.assertNotEqual(adapter._screenshot.screenshot_id, old_token)
        self.assertEqual(adapter._screenshot.screenshot_id, "synthetic-2")
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "screenshot"])
        timeline_json = timeline.to_json()
        self.assertNotIn("ASYNC_WAIT_CALL_SENTINEL", timeline_json)
        self.assertNotIn("ASYNC_WAIT_APP_SENTINEL", timeline_json)
        self.assertNotIn('"wait"', timeline_json)
        self.assertNotIn("screenshot_id", timeline_json)

    async def test_openai_wait_cancellation_keeps_old_screenshot_invalidated(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55, timeline=timeline)
        await adapter.handle_call(_openai_call("ASYNC_WAIT_CANCEL_SCREEN", {"type": "screenshot"}))
        start_token = adapter._screenshot.screenshot_id
        started = asyncio.Event()

        async def blocked_sleep(seconds: float) -> None:
            self.assertEqual(seconds, 2.0)
            self.assertIsNone(adapter._screenshot)
            started.set()
            await asyncio.Future()

        with patch("clients.maccontrol_computer.asyncio.sleep", new=blocked_sleep):
            task = asyncio.create_task(
                adapter.handle_call(_openai_call("ASYNC_WAIT_CANCEL_CALL", {"type": "wait"}))
            )
            await asyncio.wait_for(started.wait(), timeout=1.0)
            task.cancel("ASYNC_WAIT_CANCEL_SENTINEL")
            with self.assertRaises(asyncio.CancelledError):
                await task

        self.assertTrue(task.cancelled())
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot"])
        self.assertNotIn("ASYNC_WAIT_CANCEL_SENTINEL", timeline.to_json())
        with self.assertRaises(StaleScreenshotError):
            await adapter.handle_call(
                _openai_call(
                    "ASYNC_WAIT_CANCEL_NO_REUSE",
                    {"type": "click", "button": "left", "x": 10, "y": 10},
                )
            )
        self.assertEqual(len(transport.calls), 1)
        self.assertEqual(start_token, fake.latest_screenshot_id)

    async def test_openai_wait_rejects_extra_fields_before_async_sleep_or_dispatch(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_call(_openai_call("ASYNC_BAD_WAIT_SCREEN", {"type": "screenshot"}))
        current = adapter._screenshot
        calls_before = len(transport.calls)

        async def forbidden_sleep(_seconds: float) -> None:
            raise AssertionError("malformed wait must not sleep")

        with patch("clients.maccontrol_computer.asyncio.sleep", new=forbidden_sleep):
            for index, action in enumerate(
                (
                    {"type": "wait", "duration": 2000},
                    {"type": "wait", "keys": []},
                )
            ):
                with self.subTest(action=action):
                    with self.assertRaises(UnsupportedActionError):
                        await adapter.handle_call(_openai_call(f"ASYNC_BAD_WAIT_{index}", action))
        self.assertEqual(len(transport.calls), calls_before)
        self.assertIs(adapter._screenshot, current)

    async def test_openai_wheel_click_maps_to_screenshot_bound_middle_click(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncOpenAIComputerAdapter(
            transport,
            app="ASYNC_OPENAI_MIDDLE_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_call(_openai_call("ASYNC_OPENAI_MIDDLE_SCREEN", {"type": "screenshot"}))
        screenshot_id = fake.latest_screenshot_id

        result = await adapter.handle_call(
            _openai_call(
                "ASYNC_OPENAI_MIDDLE_CALL_SENTINEL",
                {"type": "click", "button": "wheel", "x": 31, "y": 42, "keys": ["OPTION", "COMMAND"]},
            )
        )

        name, arguments, _timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "middle_click")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(arguments["modifiers"], ["alt", "cmd"])
        self.assertEqual(result.provider_output["call_id"], "ASYNC_OPENAI_MIDDLE_CALL_SENTINEL")
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "middle_click"],
        )
        exported = timeline.to_json()
        for secret in ("ASYNC_OPENAI_MIDDLE_APP_SENTINEL", "ASYNC_OPENAI_MIDDLE_CALL_SENTINEL",
                       screenshot_id, '"x":', '"y":', '"modifiers"'):
            self.assertNotIn(secret, exported)

    async def test_openai_right_click_maps_modifiers_and_preserves_empty_shape(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncOpenAIComputerAdapter(
            transport,
            app="ASYNC_OPENAI_RIGHT_MOD_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_call(
            _openai_call("ASYNC_OPENAI_RIGHT_MOD_SCREEN", {"type": "screenshot"})
        )
        screenshot_id = fake.latest_screenshot_id
        result = await adapter.handle_call(
            _openai_call(
                "ASYNC_OPENAI_RIGHT_MOD_CALL_SENTINEL",
                {
                    "type": "click",
                    "button": "right",
                    "x": 31,
                    "y": 42,
                    "keys": ["CONTROL", "OPTION", "COMMAND"],
                },
            )
        )

        name, arguments, _timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "right_click")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(arguments["modifiers"], ["ctrl", "alt", "cmd"])
        self.assertEqual(result.provider_output["call_id"], "ASYNC_OPENAI_RIGHT_MOD_CALL_SENTINEL")
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        evidence_json = json.dumps(result.mcp_evidence)
        for secret in (
            "ASYNC_OPENAI_RIGHT_MOD_CALL_SENTINEL", screenshot_id, '"x":31', '"y":42',
            '"modifiers"', '"ctrl"', '"cmd"',
        ):
            self.assertNotIn(secret, evidence_json)

        for index, optional in enumerate(({"keys": None}, {"keys": []}, {})):
            await adapter.handle_call(
                _openai_call(
                    f"ASYNC_OPENAI_RIGHT_EMPTY_SCREEN_{index}", {"type": "screenshot"}
                )
            )
            await adapter.handle_call(
                _openai_call(
                    f"ASYNC_OPENAI_RIGHT_EMPTY_CALL_{index}",
                    {"type": "click", "button": "right", "x": 12, "y": 13, **optional},
                )
            )
            self.assertEqual(transport.calls[-1][1]["action"], "right_click")
            self.assertNotIn("modifiers", transport.calls[-1][1])

        self.assertEqual(
            [event.action for event in timeline.replay()],
            [
                "screenshot", "right_click", "screenshot", "right_click",
                "screenshot", "right_click", "screenshot", "right_click",
            ],
        )
        exported = timeline.to_json()
        for secret in (
            "ASYNC_OPENAI_RIGHT_MOD_APP_SENTINEL", "ASYNC_OPENAI_RIGHT_MOD_CALL_SENTINEL",
            screenshot_id, '"x":', '"y":', '"modifiers"', '"keys"',
        ):
            self.assertNotIn(secret, exported)

    async def test_openai_wheel_click_rejects_invalid_fields_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_call(_openai_call("ASYNC_OPENAI_MIDDLE_SCREEN", {"type": "screenshot"}))
        calls_before = len(transport.calls)
        rejected = (
            {"type": "click", "button": "back", "x": 1, "y": 2},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "extra": 1},
            {"type": "click", "button": "wheel", "x": 640, "y": 2},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "keys": ["HYPER"]},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "keys": ["META", "COMMAND"]},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "keys": ["SHIFT", "A"]},
            {"type": "click", "button": "wheel", "x": 1, "y": 2, "keys": "SHIFT"},
            {"type": "click", "button": "right", "x": 1, "y": 2, "extra": 1},
            {"type": "click", "button": "right", "x": 640, "y": 2},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": ["HYPER"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": ["SUPER"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": ["META", "COMMAND"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": ["SHIFT", "A"]},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": {"modifier": "SHIFT"}},
            {"type": "click", "button": "right", "x": 1, "y": 2, "keys": [True]},
        )
        for index, action in enumerate(rejected):
            with self.subTest(action=action):
                with self.assertRaises(UnsupportedActionError):
                    await adapter.handle_call(_openai_call(f"ASYNC_OPENAI_BAD_MIDDLE_{index}", action))
        self.assertEqual(len(transport.calls), calls_before)

    async def test_openai_drag_maps_path_and_modifiers_with_static_timeline(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncOpenAIComputerAdapter(
            transport,
            app="ASYNC_OPENAI_DRAG_APP_SENTINEL",
            window_id=55,
            timeout=12.5,
            timeline=timeline,
        )
        await adapter.handle_call(_openai_call("ASYNC_DRAG_SCREEN", {"type": "screenshot"}))
        screenshot_token = fake.latest_screenshot_id
        result = await adapter.handle_call(
            _openai_call(
                "ASYNC_DRAG_CALL_SENTINEL",
                {
                    "type": "drag",
                    "path": [
                        {"x": 10, "y": 11},
                        {"x": 22, "y": 33},
                        {"x": 44, "y": 55},
                    ],
                    "keys": ["OPTION", "COMMAND"],
                },
            )
        )
        self.assertEqual(result.provider_output["call_id"], "ASYNC_DRAG_CALL_SENTINEL")
        self.assertEqual(len(transport.calls), 2)
        name, arguments, timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "drag")
        self.assertEqual(
            {key: arguments[key] for key in ("x", "y", "to_x", "to_y")},
            {"x": 10, "y": 11, "to_x": 44, "to_y": 55},
        )
        self.assertEqual(arguments["path"], [{"x": 22, "y": 33}])
        self.assertEqual(arguments["modifiers"], ["alt", "cmd"])
        self.assertEqual(arguments["screenshot_id"], screenshot_token)
        self.assertEqual(timeout, 12.5)
        events = tuple(timeline.replay())
        self.assertEqual([event.action for event in events], ["screenshot", "drag"])
        exported = timeline.to_json()
        for secret in (
            "ASYNC_OPENAI_DRAG_APP_SENTINEL", "ASYNC_DRAG_CALL_SENTINEL",
            "screenshot_id", '"path"', '"modifiers"', '"x"', '"y"',
        ):
            self.assertNotIn(secret, exported)

        await adapter.handle_call(_openai_call("ASYNC_DRAG_SCREEN_TWO", {"type": "screenshot"}))
        await adapter.handle_call(
            _openai_call(
                "ASYNC_DRAG_STRAIGHT",
                {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}]},
            )
        )
        self.assertNotIn("path", transport.calls[-1][1])
        self.assertNotIn("modifiers", transport.calls[-1][1])

        await adapter.handle_call(_openai_call("ASYNC_DRAG_SCREEN_CAP", {"type": "screenshot"}))
        capped_path = [{"x": 5 + index, "y": 6 + index} for index in range(34)]
        await adapter.handle_call(
            _openai_call("ASYNC_DRAG_CAP", {"type": "drag", "path": capped_path})
        )
        self.assertEqual(len(transport.calls[-1][1]["path"]), 32)

    async def test_openai_drag_rejects_bad_schema_and_path_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_call(_openai_call("ASYNC_DRAG_SCREEN", {"type": "screenshot"}))
        calls_before = len(transport.calls)
        path_too_long = [{"x": 10, "y": 10} for _ in range(35)]
        rejected = (
            {"type": "drag"},
            {"type": "drag", "path": [{"x": 1, "y": 2}]},
            {"type": "drag", "path": path_too_long},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4, "extra": 0}]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3}]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 640, "y": 4}]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": ["META", "COMMAND"]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": ["SHIFT", "A"]},
            {"type": "drag", "path": [{"x": 1, "y": 2}, {"x": 3, "y": 4}], "keys": ["HYPER"]},
        )
        for index, action in enumerate(rejected):
            with self.subTest(action=action):
                with self.assertRaises(UnsupportedActionError):
                    await adapter.handle_call(_openai_call(f"ASYNC_BAD_DRAG_{index}", action))
        self.assertEqual(len(transport.calls), calls_before)

    async def test_openai_move_maps_without_modifiers_and_records_timeline_action(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncOpenAIComputerAdapter(
            transport,
            app="ASYNC_MOVE_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_call(_openai_call("ASYNC_MOVE_SCREEN", {"type": "screenshot"}))
        screenshot_token = fake.latest_screenshot_id
        result = await adapter.handle_call(
            _openai_call(
                "ASYNC_MOVE_CALL_SENTINEL",
                {"type": "move", "x": 21, "y": 34, "keys": None},
            )
        )
        self.assertEqual(result.provider_output["call_id"], "ASYNC_MOVE_CALL_SENTINEL")
        name, arguments, timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "move")
        self.assertEqual((arguments["x"], arguments["y"]), (21, 34))
        self.assertEqual(arguments["screenshot_id"], screenshot_token)
        self.assertNotIn("modifiers", arguments)
        self.assertGreater(timeout, 0)

        await adapter.handle_call(_openai_call("ASYNC_MOVE_SCREEN_TWO", {"type": "screenshot"}))
        await adapter.handle_call(
            _openai_call(
                "ASYNC_MOVE_EMPTY_KEYS",
                {"type": "move", "x": 40, "y": 50, "keys": []},
            )
        )
        self.assertEqual(transport.calls[-1][1]["action"], "move")
        self.assertNotIn("modifiers", transport.calls[-1][1])
        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "move", "screenshot", "move"],
        )
        exported = timeline.to_json()
        for secret in (
            "ASYNC_MOVE_APP_SENTINEL", "ASYNC_MOVE_CALL_SENTINEL", "screenshot_id",
            '"x":', '"y":', '"keys"',
        ):
            self.assertNotIn(secret, exported)

    async def test_openai_move_rejects_invalid_input_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_call(_openai_call("ASYNC_MOVE_SCREEN", {"type": "screenshot"}))
        calls_before = len(transport.calls)
        rejected = (
            {"type": "move", "y": 10},
            {"type": "move", "x": 10},
            {"type": "move", "x": 10, "y": 20, "extra": True},
            {"type": "move", "x": 10.0, "y": 20},
            {"type": "move", "x": 10, "y": True},
            {"type": "move", "x": 640, "y": 20},
            {"type": "move", "x": 10, "y": 20, "keys": ["SHIFT"]},
            {"type": "move", "x": 10, "y": 20, "keys": {"key": "SHIFT"}},
        )
        for index, action in enumerate(rejected):
            with self.subTest(action=action):
                with self.assertRaises(UnsupportedActionError):
                    await adapter.handle_call(_openai_call(f"ASYNC_BAD_MOVE_{index}", action))
        self.assertEqual(len(transport.calls), calls_before)

    async def test_openai_scroll_maps_modifiers_and_preserves_unmodified_shape(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_call(_openai_call("ASYNC_SCROLL_SCREEN", {"type": "screenshot"}))

        result = await adapter.handle_call(
            _openai_call(
                "ASYNC_SCROLL_MODIFIERS",
                {
                    "type": "scroll",
                    "x": 10,
                    "y": 11,
                    "scroll_x": 250,
                    "scroll_y": -120,
                    "keys": ["CONTROL", "OPTION", "COMMAND"],
                },
            )
        )
        arguments = transport.calls[-1][1]
        self.assertEqual(arguments["action"], "scroll")
        self.assertEqual((arguments["horizontal"], arguments["vertical"]), (-2, 1))
        self.assertEqual(arguments["modifiers"], ["ctrl", "alt", "cmd"])
        self.assertFalse(result.mcp_evidence["verified"])

        for index, optional in enumerate(({"keys": None}, {"keys": []}, {})):
            await adapter.handle_call(
                _openai_call(
                    f"ASYNC_SCROLL_UNMODIFIED_{index}",
                    {
                        "type": "scroll",
                        "x": 12,
                        "y": 13,
                        "scroll_x": 100,
                        "scroll_y": 0,
                        **optional,
                    },
                )
            )
            self.assertEqual(transport.calls[-1][1]["action"], "scroll")
            self.assertNotIn("modifiers", transport.calls[-1][1])

    async def test_openai_scroll_rejects_invalid_modifiers_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncOpenAIComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_call(_openai_call("ASYNC_SCROLL_SCREEN", {"type": "screenshot"}))
        calls_before = len(transport.calls)
        rejected = (
            ["HYPER"],
            ["SHIFT", "SHIFT"],
            ["META", "COMMAND"],
            ["SHIFT", "A"],
            "SHIFT",
            {"modifier": "SHIFT"},
            [None],
            [True],
        )
        for index, keys in enumerate(rejected):
            with self.subTest(keys=keys):
                with self.assertRaises(UnsupportedActionError):
                    await adapter.handle_call(
                        _openai_call(
                            f"ASYNC_BAD_SCROLL_MODIFIER_{index}",
                            {
                                "type": "scroll",
                                "x": 10,
                                "y": 11,
                                "scroll_x": 100,
                                "scroll_y": 0,
                                "keys": keys,
                            },
                        )
                    )
        self.assertEqual(len(transport.calls), calls_before)

    async def test_anthropic_left_click_drag_maps_coordinates_and_modifiers(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport,
            app="ASYNC_DRAG_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_DRAG_SCREEN", "screenshot", {}))
        )
        screenshot_token = fake.latest_screenshot_id
        result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_DRAG_TOOL_SENTINEL",
                    "left_click_drag",
                    {
                        "start_coordinate": [11, 12],
                        "coordinate": [620, 460],
                        "text": "shift+super",
                    },
                )
            )
        )
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertEqual(len(transport.calls), 2)
        name, arguments, timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "drag")
        self.assertEqual(
            {key: arguments[key] for key in ("x", "y", "to_x", "to_y")},
            {"x": 11, "y": 12, "to_x": 620, "to_y": 460},
        )
        self.assertEqual(arguments["modifiers"], ["shift", "cmd"])
        self.assertEqual(arguments["screenshot_id"], screenshot_token)
        self.assertEqual(timeout, 60.0)
        events = tuple(timeline.replay())
        self.assertEqual([event.action for event in events], ["screenshot", "drag"])
        serialized = timeline.to_json()
        self.assertNotIn("ASYNC_DRAG_APP_SENTINEL", serialized)
        self.assertNotIn("ASYNC_DRAG_TOOL_SENTINEL", serialized)
        self.assertNotIn("shift+super", serialized)
        self.assertNotIn("screenshot_id", serialized)
        self.assertNotIn("to_x", serialized)

    async def test_anthropic_middle_click_maps_coordinates_modifiers_and_timeline(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport,
            app="ASYNC_ANTHROPIC_MIDDLE_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_MIDDLE_SCREEN", "screenshot", {}))
        )
        screenshot_id = fake.latest_screenshot_id

        result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_MIDDLE_TOOL_SENTINEL",
                    "middle_click",
                    {"coordinate": [31, 42], "text": "ctrl+super"},
                )
            )
        )

        name, arguments, timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "middle_click")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(arguments["modifiers"], ["ctrl", "cmd"])
        self.assertEqual(timeout, 60.0)
        self.assertEqual(result.provider_output[0]["tool_use_id"], "ASYNC_ANTHROPIC_MIDDLE_TOOL_SENTINEL")
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "middle_click"],
        )
        exported = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_MIDDLE_APP_SENTINEL",
            "ASYNC_ANTHROPIC_MIDDLE_TOOL_SENTINEL",
            screenshot_id,
            '"x":',
            '"y":',
            '"modifiers"',
            "ctrl+super",
        ):
            self.assertNotIn(secret, exported)

    async def test_anthropic_right_click_maps_modifiers_and_preserves_empty_shape(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport,
            app="ASYNC_ANTHROPIC_RIGHT_MOD_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_RIGHT_MOD_SCREEN", "screenshot", {})
            )
        )
        screenshot_id = fake.latest_screenshot_id

        result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_RIGHT_MOD_TOOL_SENTINEL",
                    "right_click",
                    {"coordinate": [31, 42], "text": " Shift + CTRL + alt + SUPER "},
                )
            )
        )

        name, arguments, timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "right_click")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["modifiers"], ["shift", "ctrl", "alt", "cmd"])
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(timeout, 60.0)
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertEqual(
            result.provider_output[0]["tool_use_id"], "ASYNC_ANTHROPIC_RIGHT_MOD_TOOL_SENTINEL"
        )
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        evidence_json = json.dumps(result.mcp_evidence)
        for secret in (
            "ASYNC_ANTHROPIC_RIGHT_MOD_TOOL_SENTINEL", screenshot_id, '"x":31', '"y":42',
            '"modifiers"', '"shift"', '"cmd"', "Shift + CTRL + alt + SUPER",
        ):
            self.assertNotIn(secret, evidence_json)

        for index, optional in enumerate(({}, {"text": None}, {"text": ""})):
            await adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(
                        f"ASYNC_ANTHROPIC_RIGHT_EMPTY_SCREEN_{index}", "screenshot", {}
                    )
                )
            )
            tool_input = {"coordinate": [12, 13], **optional}
            empty_result = await adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(
                        f"ASYNC_ANTHROPIC_RIGHT_EMPTY_TOOL_{index}", "right_click", tool_input
                    )
                )
            )
            self.assertNotIn("is_error", empty_result.provider_output[0])
            self.assertNotIn("modifiers", transport.calls[-1][1])

        self.assertEqual(
            [event.action for event in timeline.replay()],
            [
                "screenshot", "right_click", "screenshot", "right_click",
                "screenshot", "right_click", "screenshot", "right_click",
            ],
        )
        exported = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_RIGHT_MOD_APP_SENTINEL", "ASYNC_ANTHROPIC_RIGHT_MOD_TOOL_SENTINEL",
            screenshot_id, '"x":', '"y":', '"modifiers"', '"keys"', "shift+ctrl+alt+super",
        ):
            self.assertNotIn(secret, exported)
        self.assertNotIn("verified", exported)
        self.assertNotIn("delivered", exported)

    async def test_anthropic_right_click_rejects_invalid_modifiers_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_RIGHT_BAD_SCREEN", "screenshot", {})
            )
        )
        calls_before = len(transport.calls)
        rejected = (
            {"coordinate": [31, 42], "text": "shift+shift"},
            {"coordinate": [31, 42], "text": "shift+enter"},
            {"coordinate": [31, 42], "text": "option"},
            {"coordinate": [31, 42], "text": "shift+"},
            {"coordinate": [31, 42], "text": ["shift"]},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ASYNC_ANTHROPIC_RIGHT_BAD_{index}", "right_click", tool_input
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)

    async def test_anthropic_mouse_move_maps_coordinate_and_records_timeline(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport,
            app="ASYNC_ANTHROPIC_MOVE_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_MOVE_SCREEN", "screenshot", {}))
        )
        screenshot_id = fake.latest_screenshot_id

        result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_MOVE_TOOL_SENTINEL",
                    "mouse_move",
                    {"coordinate": [31, 42]},
                )
            )
        )

        self.assertEqual(len(transport.calls), 2)
        name, arguments, timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "move")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertNotIn("modifiers", arguments)
        self.assertEqual(timeout, 60.0)
        self.assertEqual(result.provider_output[0]["tool_use_id"], "ASYNC_ANTHROPIC_MOVE_TOOL_SENTINEL")
        self.assertTrue(any(block.get("type") == "image" for block in result.provider_output[0]["content"]))
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "move"])
        exported = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_MOVE_APP_SENTINEL", "ASYNC_ANTHROPIC_MOVE_TOOL_SENTINEL", screenshot_id,
            '"x":', '"y":', '"coordinate"',
        ):
            self.assertNotIn(secret, exported)

    async def test_async_segmented_left_mouse_gesture_stages_then_dispatches_one_drag(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55, timeline=timeline)
        await adapter.handle_response(_anthropic_response(_anthropic_call("async-gesture-screen", "screenshot", {})))
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("async-gesture-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        gesture_token = adapter._screenshot.screenshot_id
        calls_before = len(transport.calls)
        down = await adapter.handle_response(
            _anthropic_response(_anthropic_call("async-gesture-down", "left_mouse_down", {}))
        )
        self.assertEqual(len(transport.calls), calls_before)
        self.assertEqual(down.mcp_evidence, {})
        staged = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("async-gesture-move-1", "mouse_move", {"coordinate": [20, 30]}),
            )
        )
        self.assertEqual(len(transport.calls), calls_before)
        self.assertNotIn("is_error", staged.provider_output[0])
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("async-gesture-move-2", "mouse_move", {"coordinate": [31, 41]}),
            )
        )
        self.assertEqual(len(transport.calls), calls_before)
        result = await adapter.handle_response(
            _anthropic_response(_anthropic_call("async-gesture-up", "left_mouse_up", {}))
        )
        self.assertEqual(len(transport.calls), calls_before + 1)
        arguments = transport.calls[-1][1]
        self.assertEqual(arguments["action"], "drag")
        self.assertEqual(arguments["screenshot_id"], gesture_token)
        self.assertEqual((arguments["x"], arguments["y"], arguments["to_x"], arguments["to_y"]), (10, 20, 31, 41))
        self.assertEqual(arguments["path"], [{"x": 20, "y": 30}])
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "move", "drag"])
        self.assertNotIn(gesture_token, timeline.to_json())

    async def test_async_segmented_gesture_batch_and_cancellation_fail_closed(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(_anthropic_response(_anthropic_call("async-batch-gesture-screen", "screenshot", {})))
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("async-batch-gesture-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        before = len(transport.calls)
        batch = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("async-batch-gesture-down", "left_mouse_down", {}),
                _anthropic_call("async-batch-gesture-move", "mouse_move", {"coordinate": [30, 40]}),
                _anthropic_call("async-batch-gesture-up", "left_mouse_up", {}),
            )
        )
        self.assertEqual(len(transport.calls), before + 1)
        self.assertEqual(transport.calls[-1][1]["action"], "drag")
        self.assertEqual(batch.mcp_evidence["batch"]["completed_actions"], 1)

        prevalidation_fake = FakeMCPTransport()
        prevalidation_transport = AsyncFakeMCPTransport(prevalidation_fake)
        prevalidation_adapter = AsyncAnthropicComputerAdapter(
            prevalidation_transport, app="TestApp", window_id=55
        )
        await prevalidation_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-prevalidate-screen", "screenshot", {}))
        )
        await prevalidation_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-prevalidate-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        prevalidation_calls = len(prevalidation_transport.calls)
        await prevalidation_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-prevalidate-down", "left_mouse_down", {}))
        )
        rejected_batch = await prevalidation_adapter.handle_response(
            _anthropic_response(
                _anthropic_call("async-prevalidate-duplicate", "left_mouse_down", {}),
                _anthropic_call("async-prevalidate-duplicate", "left_mouse_up", {}),
            )
        )
        self.assertTrue(all(item["is_error"] for item in rejected_batch.provider_output))
        self.assertTrue(rejected_batch.mcp_evidence["batch"]["prevalidation_failed"])
        self.assertIsNone(prevalidation_adapter._pending_mouse_gesture)
        self.assertEqual(len(prevalidation_transport.calls), prevalidation_calls)

        class BlockingTransport:
            def __init__(self) -> None:
                self.calls: list[tuple[str, Mapping[str, Any], float]] = []
                self.started = asyncio.Event()

            async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                self.calls.append((name, arguments, timeout))
                if arguments["action"] == "click":
                    self.started.set()
                    await asyncio.Event().wait()
                return fake(name, arguments, timeout=timeout)

        blocking = BlockingTransport()
        cancelled_adapter = AsyncAnthropicComputerAdapter(blocking, app="TestApp", window_id=55)
        await cancelled_adapter.handle_response(_anthropic_response(_anthropic_call("cancel-screen", "screenshot", {})))
        await cancelled_adapter.handle_response(
            _anthropic_response(_anthropic_call("cancel-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        await cancelled_adapter.handle_response(
            _anthropic_response(_anthropic_call("cancel-down", "left_mouse_down", {}))
        )
        up_task = asyncio.create_task(
            cancelled_adapter.handle_response(_anthropic_response(_anthropic_call("cancel-up", "left_mouse_up", {})))
        )
        await blocking.started.wait()
        up_task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await up_task
        self.assertIsNone(cancelled_adapter._pending_mouse_gesture)
        calls_after_cancel = len(blocking.calls)
        orphan = await cancelled_adapter.handle_response(
            _anthropic_response(_anthropic_call("cancel-orphan-up", "left_mouse_up", {}))
        )
        self.assertTrue(orphan.provider_output[0]["is_error"])
        self.assertEqual(len(blocking.calls), calls_after_cancel)

        timeout_fake = FakeMCPTransport()

        class TimeoutOnGestureTransport:
            def __init__(self) -> None:
                self.calls: list[tuple[str, Mapping[str, Any], float]] = []

            async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                self.calls.append((name, arguments, timeout))
                if arguments["action"] == "click":
                    raise TimeoutError("synthetic unknown staged-up outcome")
                return timeout_fake(name, arguments, timeout=timeout)

        timeout_transport = TimeoutOnGestureTransport()
        timeout_adapter = AsyncAnthropicComputerAdapter(timeout_transport, app="TestApp", window_id=55)
        await timeout_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-timeout-screen", "screenshot", {}))
        )
        await timeout_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-timeout-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        await timeout_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-timeout-down", "left_mouse_down", {}))
        )
        timed_out = await timeout_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-timeout-up", "left_mouse_up", {}))
        )
        self.assertTrue(timed_out.provider_output[0]["is_error"])
        self.assertIn("Do not resend it", timed_out.provider_output[0]["content"][0]["text"])
        calls_after_timeout = len(timeout_transport.calls)
        self.assertEqual(calls_after_timeout, 3)
        self.assertIsNone(timeout_adapter._pending_mouse_gesture)
        orphan_timeout_up = await timeout_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-timeout-orphan", "left_mouse_up", {}))
        )
        self.assertTrue(orphan_timeout_up.provider_output[0]["is_error"])
        self.assertEqual(len(timeout_transport.calls), calls_after_timeout)

        text_fake = FakeMCPTransport()
        text_adapter = AsyncAnthropicComputerAdapter(
            AsyncFakeMCPTransport(text_fake), app="TestApp", window_id=55
        )
        await text_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-text-screen", "screenshot", {}))
        )
        await text_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-text-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        await text_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-text-down", "left_mouse_down", {}))
        )
        empty = await text_adapter.handle_response(
            {"stop_reason": "end_turn", "content": [{"type": "text", "text": "done"}]}
        )
        self.assertEqual(empty.provider_output, [])
        self.assertIsNone(text_adapter._pending_mouse_gesture)

        mixed_fake = FakeMCPTransport()
        mixed_transport = AsyncFakeMCPTransport(mixed_fake)
        mixed_adapter = AsyncAnthropicComputerAdapter(mixed_transport, app="TestApp", window_id=55)
        await mixed_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-mixed-screen", "screenshot", {}))
        )
        await mixed_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-mixed-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        await mixed_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-mixed-down", "left_mouse_down", {}))
        )
        mixed_before = len(mixed_transport.calls)
        mixed_result = await mixed_adapter.handle_response(
            {
                "stop_reason": "tool_use",
                "content": [
                    _anthropic_call("async-mixed-computer-move", "mouse_move", {"coordinate": [20, 30]}),
                    {"type": "tool_use", "id": "async-mixed-other-tool", "toolset_name": "browser", "name": "search", "input": {}},
                ],
            }
        )
        self.assertTrue(mixed_result.provider_output[0]["is_error"])
        self.assertIsNone(mixed_adapter._pending_mouse_gesture)
        self.assertEqual(len(mixed_transport.calls), mixed_before)

    async def test_async_batch_prevalidates_cursor_invalidated_by_an_earlier_click(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("async-cursor-prevalidate-screen", "screenshot", {}))
        )
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("async-cursor-prevalidate-move", "mouse_move", {"coordinate": [10, 20]})
            )
        )
        calls_before = len(transport.calls)

        rejected = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("async-cursor-prevalidate-click", "left_click", {"coordinate": [30, 40]}),
                _anthropic_call("async-cursor-prevalidate-down", "left_mouse_down", {}),
                _anthropic_call("async-cursor-prevalidate-up", "left_mouse_up", {}),
            )
        )

        self.assertTrue(all(item["is_error"] for item in rejected.provider_output))
        self.assertTrue(rejected.mcp_evidence["batch"]["prevalidation_failed"])
        self.assertEqual(rejected.mcp_evidence["batch"]["failed_action_index"], 2)
        self.assertEqual(rejected.mcp_evidence["batch"]["completed_actions"], 0)
        self.assertIsNone(adapter._pending_mouse_gesture)
        self.assertEqual(len(transport.calls), calls_before)

    async def test_async_mixed_tool_response_rejects_new_gesture_and_clears_move_cursor(self) -> None:
        external = {"type": "tool_use", "id": "async-mixed-external", "toolset_name": "browser", "name": "search", "input": {}}

        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(_anthropic_response(_anthropic_call("async-mixed-new-screen", "screenshot", {})))
        await adapter.handle_response(_anthropic_response(_anthropic_call("async-mixed-new-cursor", "mouse_move", {"coordinate": [10, 20]})))
        before = len(transport.calls)
        rejected = await adapter.handle_response(
            {"stop_reason": "tool_use", "content": [
                _anthropic_call("async-mixed-new-down", "left_mouse_down", {}),
                external,
            ]}
        )
        self.assertTrue(rejected.provider_output[0]["is_error"])
        self.assertIsNone(adapter._pending_mouse_gesture)
        self.assertEqual(len(transport.calls), before)

        batch_fake = FakeMCPTransport()
        batch_transport = AsyncFakeMCPTransport(batch_fake)
        batch_adapter = AsyncAnthropicComputerAdapter(batch_transport, app="TestApp", window_id=55)
        await batch_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-mixed-batch-screen", "screenshot", {}))
        )
        await batch_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-mixed-batch-cursor", "mouse_move", {"coordinate": [10, 20]}))
        )
        before_batch = len(batch_transport.calls)
        batch_rejected = await batch_adapter.handle_response(
            {"stop_reason": "tool_use", "content": [
                _anthropic_call("async-mixed-batch-move", "mouse_move", {"coordinate": [20, 30]}),
                _anthropic_call("async-mixed-batch-down", "left_mouse_down", {}),
                {**external, "id": "async-mixed-batch-external"},
            ]}
        )
        self.assertTrue(all(item["is_error"] for item in batch_rejected.provider_output))
        self.assertEqual(len(batch_transport.calls), before_batch)
        self.assertIsNone(batch_adapter._pending_mouse_gesture)

        move_fake = FakeMCPTransport()
        move_transport = AsyncFakeMCPTransport(move_fake)
        move_adapter = AsyncAnthropicComputerAdapter(move_transport, app="TestApp", window_id=55)
        await move_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-mixed-move-screen", "screenshot", {}))
        )
        before_move = len(move_transport.calls)
        moved = await move_adapter.handle_response(
            {"stop_reason": "tool_use", "content": [
                _anthropic_call("async-mixed-standalone-move", "mouse_move", {"coordinate": [30, 40]}),
                {**external, "id": "async-mixed-move-external"},
            ]}
        )
        self.assertNotIn("is_error", moved.provider_output[0])
        self.assertEqual(len(move_transport.calls), before_move + 1)
        self.assertEqual(move_transport.calls[-1][1]["action"], "move")
        self.assertIsNone(move_adapter._virtual_cursor)
        later_down = await move_adapter.handle_response(
            _anthropic_response(_anthropic_call("async-mixed-move-later-down", "left_mouse_down", {}))
        )
        self.assertTrue(later_down.provider_output[0]["is_error"])
        self.assertEqual(len(move_transport.calls), before_move + 1)

    async def test_anthropic_triple_click_maps_coordinates_modifiers_and_timeline(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport,
            app="ASYNC_ANTHROPIC_TRIPLE_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_TRIPLE_SCREEN", "screenshot", {}))
        )
        screenshot_id = fake.latest_screenshot_id

        result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_TRIPLE_TOOL_SENTINEL",
                    "triple_click",
                    {"coordinate": [31, 42], "text": "ctrl+super"},
                )
            )
        )

        self.assertEqual(len(transport.calls), 2)
        name, arguments, timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "triple_click")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(arguments["modifiers"], ["ctrl", "cmd"])
        self.assertEqual(timeout, 60.0)
        self.assertEqual(result.provider_output[0]["tool_use_id"], "ASYNC_ANTHROPIC_TRIPLE_TOOL_SENTINEL")
        self.assertTrue(any(block.get("type") == "image" for block in result.provider_output[0]["content"]))
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "triple_click"])
        exported = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_TRIPLE_APP_SENTINEL", "ASYNC_ANTHROPIC_TRIPLE_TOOL_SENTINEL",
            screenshot_id, '"x":', '"y":', '"modifiers"', "ctrl+super",
        ):
            self.assertNotIn(secret, exported)

    async def test_anthropic_triple_click_rejects_bad_input_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_TRIPLE_SCREEN", "screenshot", {}))
        )
        calls_before = len(transport.calls)
        rejected = (
            {},
            {"coordinate": [31]},
            {"coordinate": [31, 42, 0]},
            {"coordinate": [640, 42]},
            {"coordinate": [31, True]},
            {"coordinate": [31.0, 42]},
            {"coordinate": [31, 42], "extra": "sentinel"},
            {"coordinate": [31, 42], "text": "hyper"},
            {"coordinate": [31, 42], "text": "shift+shift"},
            {"coordinate": [31, 42], "text": "shift+enter"},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ASYNC_ANTHROPIC_BAD_TRIPLE_{index}", "triple_click", tool_input
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)

    async def test_anthropic_mouse_move_rejects_invalid_coordinates_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_MOVE_SCREEN", "screenshot", {}))
        )
        calls_before = len(transport.calls)
        rejected = (
            {},
            {"coordinate": [31]},
            {"coordinate": [31, 42, 0]},
            {"coordinate": [640, 42]},
            {"coordinate": [31, True]},
            {"coordinate": [31.0, 42]},
            {"coordinate": [31, 42], "text": "shift"},
            {"coordinate": [31, 42], "modifiers": ["shift"]},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ASYNC_ANTHROPIC_BAD_MOVE_{index}", "mouse_move", tool_input
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)

    async def test_anthropic_middle_click_rejects_invalid_input_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_MIDDLE_SCREEN", "screenshot", {}))
        )
        calls_before = len(transport.calls)
        rejected = (
            {},
            {"coordinate": [640, 1]},
            {"coordinate": [1, True]},
            {"coordinate": [1, 2], "extra": "sentinel"},
            {"coordinate": [1, 2], "text": "hyper"},
            {"coordinate": [1, 2], "text": "shift+shift"},
            {"coordinate": [1, 2], "text": "shift+enter"},
            {"coordinate": [1, 2], "text": ["shift"]},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ASYNC_ANTHROPIC_BAD_MIDDLE_{index}",
                            "middle_click",
                            tool_input,
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)

    async def test_anthropic_left_click_drag_rejects_invalid_input_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_DRAG_SCREEN", "screenshot", {}))
        )
        calls_before = len(transport.calls)
        rejected = (
            {"coordinate": [10, 10]},
            {"start_coordinate": [10, 10]},
            {"start_coordinate": [10, 10], "coordinate": [20, 20], "extra": True},
            {"start_coordinate": [10, 10.5], "coordinate": [20, 20]},
            {"start_coordinate": [10, 10], "coordinate": [640, 20]},
            {"start_coordinate": [10, 10], "coordinate": [20, 20], "text": "alt+alt"},
            {"start_coordinate": [10, 10], "coordinate": [20, 20], "text": "alt+escape"},
        )
        for index, tool_input in enumerate(rejected):
            with self.subTest(tool_input=tool_input):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ASYNC_BAD_DRAG_TOOL_{index}",
                            "left_click_drag",
                            tool_input,
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)

    async def test_anthropic_scroll_maps_text_modifiers_and_preserves_empty_shape(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport,
            app="ASYNC_ANTHROPIC_SCROLL_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_SCROLL_SCREEN", "screenshot", {}))
        )
        screenshot_id = fake.latest_screenshot_id

        result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_SCROLL_TOOL_SENTINEL",
                    "scroll",
                    {
                        "coordinate": [31, 42],
                        "scroll_direction": "right",
                        "scroll_amount": 3,
                        "text": "shift+ctrl+alt+super",
                    },
                )
            )
        )

        self.assertEqual(len(transport.calls), 2)
        name, arguments, timeout = transport.calls[-1]
        self.assertEqual(name, "mac_computer_use")
        self.assertEqual(arguments["action"], "scroll")
        self.assertEqual((arguments["x"], arguments["y"]), (31, 42))
        self.assertEqual((arguments["horizontal"], arguments["vertical"]), (-3, 0))
        self.assertEqual(arguments["modifiers"], ["shift", "ctrl", "alt", "cmd"])
        self.assertEqual(arguments["screenshot_id"], screenshot_id)
        self.assertEqual(timeout, 60.0)
        self.assertNotIn("is_error", result.provider_output[0])
        self.assertEqual(
            result.provider_output[0]["tool_use_id"], "ASYNC_ANTHROPIC_SCROLL_TOOL_SENTINEL"
        )
        self.assertTrue(result.mcp_evidence["event_posted"])
        self.assertEqual(result.mcp_evidence["delivered"], "unknown")
        self.assertFalse(result.mcp_evidence["verified"])
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "scroll"])
        exported = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_SCROLL_APP_SENTINEL", "ASYNC_ANTHROPIC_SCROLL_TOOL_SENTINEL",
            screenshot_id, '"x":', '"y":', '"modifiers"', "shift+ctrl+alt+super",
        ):
            self.assertNotIn(secret, exported)

        for index, optional_text in enumerate(("", None)):
            input_data = {
                "coordinate": [33, 44],
                "scroll_direction": "down",
                "scroll_amount": 2,
            }
            if optional_text is not None:
                input_data["text"] = optional_text
            empty_result = await adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(f"ASYNC_ANTHROPIC_SCROLL_EMPTY_{index}", "scroll", input_data)
                )
            )
            self.assertNotIn("is_error", empty_result.provider_output[0])
            self.assertNotIn("modifiers", transport.calls[-1][1])

    async def test_anthropic_scroll_rejects_invalid_modifier_chords_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_SCROLL_SCREEN", "screenshot", {}))
        )
        calls_before = len(transport.calls)
        rejected = (
            "hyper",
            "shift+shift",
            "super+cmd",
            "shift+enter",
            "shift+",
            ["shift"],
            {"modifier": "shift"},
            True,
            7,
        )
        for index, text in enumerate(rejected):
            with self.subTest(text=text):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ASYNC_ANTHROPIC_SCROLL_BAD_MODIFIER_{index}",
                            "scroll",
                            {
                                "coordinate": [31, 42],
                                "scroll_direction": "down",
                                "scroll_amount": 2,
                                "text": text,
                            },
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)

    async def test_anthropic_key_repeat_maps_one_dispatch_and_keeps_default_shape_private(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport, app="ASYNC_ANTHROPIC_KEY_REPEAT_APP_SENTINEL", window_id=55, timeline=timeline
        )
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_KEY_REPEAT_SCREEN", "screenshot", {})
            )
        )
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_KEY_REPEAT_CLICK", "left_click", {"coordinate": [10, 20]}
                )
            )
        )
        calls_before_keys = len(transport.calls)

        default_result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_KEY_REPEAT_DEFAULT", "key", {"text": "a"})
            )
        )
        self.assertEqual(transport.calls[-1][1]["action"], "key")
        self.assertEqual(transport.calls[-1][1]["key"], "a")
        self.assertNotIn("repeat", transport.calls[-1][1])
        self.assertNotIn("is_error", default_result.provider_output[0])

        explicit_one = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_KEY_REPEAT_ONE", "key", {"text": "b", "repeat": 1}
                )
            )
        )
        self.assertNotIn("repeat", transport.calls[-1][1])
        self.assertNotIn("is_error", explicit_one.provider_output[0])

        repeat_result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_KEY_REPEAT_MAX",
                    "key",
                    {"text": "ctrl+c", "repeat": 100},
                )
            )
        )
        self.assertEqual(transport.calls[-1][1]["action"], "key")
        self.assertEqual(transport.calls[-1][1]["key"], "c")
        self.assertEqual(transport.calls[-1][1]["modifiers"], ["ctrl"])
        self.assertEqual(transport.calls[-1][1]["repeat"], 100)
        self.assertNotIn("is_error", repeat_result.provider_output[0])
        self.assertEqual(len(transport.calls), calls_before_keys + 3)
        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "click", "key", "key", "key"],
        )
        serialized = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_KEY_REPEAT_APP_SENTINEL",
            "ASYNC_ANTHROPIC_KEY_REPEAT_DEFAULT",
            "ASYNC_ANTHROPIC_KEY_REPEAT_MAX", '"key":', '"repeat"', '"c"', '"ctrl"',
        ):
            self.assertNotIn(secret, serialized)
        for result in (default_result, explicit_one, repeat_result):
            evidence = json.dumps(result.mcp_evidence)
            for secret in (
                "ASYNC_ANTHROPIC_KEY_REPEAT_DEFAULT", "ASYNC_ANTHROPIC_KEY_REPEAT_ONE",
                "ASYNC_ANTHROPIC_KEY_REPEAT_MAX", '"key":', '"repeat"', '"c"', '"ctrl"'
            ):
                self.assertNotIn(secret, evidence)

    async def test_anthropic_key_repeat_rejects_invalid_values_before_async_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ANTHROPIC_KEY_REPEAT_SCREEN", "screenshot", {})
            )
        )
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_KEY_REPEAT_CLICK", "left_click", {"coordinate": [1, 2]}
                )
            )
        )
        calls_before = len(transport.calls)
        invalid_values = (None, True, 1.0, 1.5, 0, 101, "2", [])
        for index, repeat in enumerate(invalid_values):
            with self.subTest(repeat=repeat):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ASYNC_ANTHROPIC_KEY_REPEAT_BAD_{index}",
                            "key",
                            {"text": "a", "repeat": repeat},
                        )
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        extra = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_KEY_REPEAT_EXTRA",
                    "key",
                    {"text": "a", "repeat": 2, "extra": "ASYNC_REPEAT_EXTRA_SENTINEL"},
                )
            )
        )
        self.assertTrue(extra.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)

    async def test_async_anthropic_hold_key_maps_supported_chords_and_millisecond_bounds(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport, app="ASYNC_ANTHROPIC_HOLD_KEY_APP_SENTINEL", window_id=55, timeline=timeline
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_HOLD_KEY_SCREEN", "screenshot", {}))
        )
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_HOLD_KEY_CLICK", "left_click", {"coordinate": [10, 20]})
            )
        )

        cases = (
            ("super+ArrowLeft", 0.001, "left", ["cmd"], 1),
            ("ctrl+shift+a", 0.125, "a", ["ctrl", "shift"], 125),
            ("alt+Tab", 1.0, "tab", ["alt"], 1000),
        )
        for index, (text, duration, key, modifiers, hold_ms) in enumerate(cases):
            previous = adapter._screenshot
            result = await adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(
                        f"ASYNC_ANTHROPIC_HOLD_KEY_TOOL_{index}", "hold_key",
                        {"text": text, "duration": duration},
                    )
                )
            )
            self.assertNotIn("is_error", result.provider_output[0])
            name, arguments, _timeout = transport.calls[-1]
            self.assertEqual(name, "mac_computer_use")
            self.assertEqual(arguments["action"], "key")
            self.assertEqual(arguments["screenshot_id"], previous.screenshot_id)
            self.assertEqual(arguments["key"], key)
            self.assertEqual(arguments["modifiers"], modifiers)
            self.assertEqual(arguments["hold_ms"], hold_ms)
            self.assertNotIn("duration", arguments)
            self.assertNotIn("repeat", arguments)
            self.assertNotIn(text, json.dumps(result.mcp_evidence))
            self.assertNotIn(text, json.dumps(result.provider_output))
            self.assertNotEqual(adapter._screenshot.screenshot_id, previous.screenshot_id)

        self.assertEqual(
            [event.action for event in timeline.replay()],
            ["screenshot", "click", "key", "key", "key"],
        )
        serialized = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_HOLD_KEY_APP_SENTINEL", "ASYNC_HOLD_KEY_TOOL_0",
            "super+ArrowLeft", "ctrl+shift+a", "alt+Tab", "hold_ms", '"duration":', "modifiers",
        ):
            self.assertNotIn(secret, serialized)

    async def test_async_anthropic_hold_key_rejects_invalid_duration_text_and_fields_before_mcp(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_HOLD_KEY_SCREEN", "screenshot", {}))
        )
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_HOLD_KEY_CLICK", "left_click", {"coordinate": [1, 2]})
            )
        )
        current = adapter._screenshot
        calls_before = len(transport.calls)
        invalid_inputs = (
            {},
            {"text": "a"},
            {"duration": 0.1},
            {"text": "a", "duration": None},
            {"text": "a", "duration": True},
            {"text": "a", "duration": "0.1"},
            {"text": "a", "duration": float("nan")},
            {"text": "a", "duration": float("inf")},
            {"text": "a", "duration": -0.001},
            {"text": "a", "duration": 0},
            {"text": "a", "duration": 1.001},
            {"text": "a", "duration": 0.0005},
            {"text": "a", "duration": 10**400},
            {"text": "a", "duration": 0.1, "extra": "ASYNC_HOLD_KEY_EXTRA_SENTINEL"},
            {"text": "ctrl+shift", "duration": 0.1},
            {"text": "a+b", "duration": 0.1},
            {"text": "ctrl+control+a", "duration": 0.1},
            {"text": "ASYNC_HOLD_KEY_INVALID_TEXT_SENTINEL", "duration": 0.1},
        )
        for index, tool_input in enumerate(invalid_inputs):
            with self.subTest(tool_input=tool_input):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(f"ASYNC_HOLD_KEY_BAD_{index}", "hold_key", tool_input)
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)
        self.assertIs(adapter._screenshot, current)

    async def test_async_anthropic_zoom_refreshes_read_only_crop_and_preserves_token_coordinates(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport, app="ASYNC_ANTHROPIC_ZOOM_APP_SENTINEL", window_id=55, timeline=timeline
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ZOOM_SCREEN", "screenshot", {}))
        )
        await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ZOOM_CLICK", "left_click", {"coordinate": [3, 4]})
            )
        )
        previous = adapter._screenshot
        self.assertTrue(previous.keyboard_ready)
        zoom_result = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ZOOM_TOOL_SENTINEL", "zoom", {"region": [10, 20, 110, 70]})
            )
        )
        self.assertNotIn("is_error", zoom_result.provider_output[0])
        self.assertEqual(transport.calls[-1][1]["action"], "zoom")
        self.assertEqual(transport.calls[-1][1]["screenshot_id"], previous.screenshot_id)
        self.assertEqual(transport.calls[-1][1]["region"], {"x": 10, "y": 20, "width": 100, "height": 50})
        self.assertFalse(zoom_result.mcp_evidence["event_posted"])
        self.assertFalse(zoom_result.mcp_evidence["delivered"])
        self.assertTrue(zoom_result.mcp_evidence["keyboard_ready"])
        self.assertEqual((zoom_result.mcp_evidence["width"], zoom_result.mcp_evidence["height"]), (640, 480))
        self.assertEqual((zoom_result.mcp_evidence["image_width"], zoom_result.mcp_evidence["image_height"]), (100, 50))
        image_block = next(block for block in zoom_result.provider_output[0]["content"] if block["type"] == "image")
        image_data = base64.b64decode(image_block["source"]["data"], validate=True)
        self.assertEqual(_jpeg_dimensions(image_data), (100, 50))
        renewed = adapter._screenshot
        self.assertNotEqual(renewed.screenshot_id, previous.screenshot_id)
        self.assertEqual((renewed.width, renewed.height), (640, 480))

        edge_click = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call("ASYNC_ZOOM_EDGE_CLICK", "left_click", {"coordinate": [639, 479]})
            )
        )
        self.assertNotIn("is_error", edge_click.provider_output[0])
        self.assertEqual((transport.calls[-1][1]["x"], transport.calls[-1][1]["y"]), (639, 479))
        self.assertEqual(transport.calls[-1][1]["screenshot_id"], renewed.screenshot_id)
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "click", "zoom", "click"])
        serialized = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_ZOOM_APP_SENTINEL", "ASYNC_ZOOM_TOOL_SENTINEL", "ASYNC_ZOOM_EDGE_CLICK",
            previous.screenshot_id, renewed.screenshot_id, '"region"', '"x":', '"image_width"',
        ):
            self.assertNotIn(secret, serialized)

    async def test_async_anthropic_zoom_rejects_invalid_regions_without_dispatch(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ZOOM_BAD_SCREEN", "screenshot", {}))
        )
        current = adapter._screenshot
        calls_before = len(transport.calls)
        invalid_inputs = (
            {"region": []}, {"region": [0, 0, 0, 1]}, {"region": [0, 0, 1, 0]},
            {"region": [5, 5, 4, 6]}, {"region": [0, 0, 641, 1]},
            {"region": [0, 0, 1, 481]}, {"region": [True, 0, 1, 1]},
            {"region": [0.0, 0, 1, 1]}, {"region": [0, 0, 1, 1], "extra": "sentinel"},
        )
        for index, tool_input in enumerate(invalid_inputs):
            with self.subTest(tool_input=tool_input):
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(f"ASYNC_ZOOM_BAD_{index}", "zoom", tool_input)
                    )
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)
        self.assertIs(adapter._screenshot, current)

    async def test_async_anthropic_zoom_cancellation_consumes_token_without_retry(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55, timeline=timeline)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ZOOM_CANCEL_SCREEN", "screenshot", {}))
        )
        fake.raise_next = asyncio.CancelledError()
        with self.assertRaises(asyncio.CancelledError):
            await adapter.handle_response(
                _anthropic_response(
                    _anthropic_call("ASYNC_ZOOM_CANCEL_TOOL", "zoom", {"region": [1, 2, 8, 9]})
                )
            )
        self.assertEqual(len(transport.calls), 2)
        self.assertEqual(transport.calls[-1][1]["action"], "zoom")
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "zoom"])
        self.assertEqual(tuple(timeline.replay())[-1].failure_kind, "interrupted")

    async def test_anthropic_wait_invalidates_sleeps_and_dispatches_only_fresh_screenshots(self) -> None:
        fake = FakeMCPTransport()
        transport_calls: list[tuple[str, Mapping[str, Any], float]] = []

        async def immediate_transport(
            name: str, arguments: Mapping[str, Any], *, timeout: float
        ) -> Mapping[str, Any]:
            transport_calls.append((name, arguments, timeout))
            return fake(name, arguments, timeout=timeout)

        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            immediate_transport,
            app="ASYNC_ANTHROPIC_WAIT_APP_SENTINEL",
            window_id=55,
            timeline=timeline,
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_WAIT_INITIAL", "screenshot", {}))
        )
        sleep_calls: list[float] = []
        real_asyncio_sleep = asyncio.sleep

        async def mocked_sleep(seconds: float) -> None:
            sleep_calls.append(seconds)
            self.assertIsNone(adapter._screenshot)
            if seconds == 0:
                await real_asyncio_sleep(0)

        with patch("clients.maccontrol_computer.asyncio.sleep", new=mocked_sleep):
            for index, seconds in enumerate((0, 1.25, 300)):
                old_token = adapter._screenshot.screenshot_id
                calls_before = len(transport_calls)
                result = await adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            f"ASYNC_ANTHROPIC_WAIT_TOOL_{index}", "wait", {"duration": seconds}
                        )
                    )
                )
                self.assertEqual(len(transport_calls), calls_before + 1)
                self.assertEqual(transport_calls[-1][1]["action"], "screenshot")
                self.assertNotIn("duration", transport_calls[-1][1])
                self.assertNotEqual(adapter._screenshot.screenshot_id, old_token)
                self.assertEqual(
                    result.provider_output[0]["tool_use_id"], f"ASYNC_ANTHROPIC_WAIT_TOOL_{index}"
                )
                self.assertNotIn("is_error", result.provider_output[0])
                self.assertTrue(any(
                    block.get("type") == "image"
                    for block in result.provider_output[0]["content"]
                ))

        self.assertEqual(sleep_calls, [0.0, 1.25, 300.0])
        self.assertEqual([call[1]["action"] for call in transport_calls], ["screenshot"] * 4)
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot"] * 4)
        exported = timeline.to_json()
        for secret in (
            "ASYNC_ANTHROPIC_WAIT_APP_SENTINEL", "ASYNC_ANTHROPIC_WAIT_INITIAL",
            "ASYNC_ANTHROPIC_WAIT_TOOL_", "screenshot_id", '"duration"', '"wait"',
        ):
            self.assertNotIn(secret, exported)

    async def test_anthropic_wait_rejects_invalid_duration_before_async_sleep_or_dispatch(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        adapter = AsyncAnthropicComputerAdapter(transport, app="TestApp", window_id=55)
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_BAD_WAIT_SCREEN", "screenshot", {}))
        )
        current = adapter._screenshot
        calls_before = len(transport.calls)
        invalid_inputs = (
            {},
            {"duration": None},
            {"duration": True},
            {"duration": "1"},
            {"duration": []},
            {"duration": float("nan")},
            {"duration": float("inf")},
            {"duration": -float("inf")},
            {"duration": -0.01},
            {"duration": 300.01},
            {"duration": 10**1000},
            {"duration": 1, "extra": "ASYNC_WAIT_EXTRA_SENTINEL"},
        )

        async def forbidden_sleep(_seconds: float) -> None:
            raise AssertionError("invalid wait must not sleep")

        with patch("clients.maccontrol_computer.asyncio.sleep", new=forbidden_sleep):
            for index, tool_input in enumerate(invalid_inputs):
                with self.subTest(tool_input=tool_input):
                    result = await adapter.handle_response(
                        _anthropic_response(
                            _anthropic_call(f"ASYNC_ANTHROPIC_BAD_WAIT_{index}", "wait", tool_input)
                        )
                    )
                    self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), calls_before)
        self.assertIs(adapter._screenshot, current)

    async def test_anthropic_wait_cancellation_propagates_and_keeps_token_invalidated(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport, app="TestApp", window_id=55, timeline=timeline
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_WAIT_CANCEL_SCREEN", "screenshot", {}))
        )
        old_token = fake.latest_screenshot_id
        started = asyncio.Event()

        async def blocked_sleep(seconds: float) -> None:
            self.assertEqual(seconds, 0.5)
            self.assertIsNone(adapter._screenshot)
            started.set()
            await asyncio.Future()

        with patch("clients.maccontrol_computer.asyncio.sleep", new=blocked_sleep):
            task = asyncio.create_task(
                adapter.handle_response(
                    _anthropic_response(
                        _anthropic_call(
                            "ASYNC_ANTHROPIC_WAIT_CANCEL_TOOL", "wait", {"duration": 0.5}
                        )
                    )
                )
            )
            await asyncio.wait_for(started.wait(), timeout=1.0)
            task.cancel("ASYNC_ANTHROPIC_WAIT_CANCEL_SENTINEL")
            with self.assertRaises(asyncio.CancelledError):
                await task

        self.assertTrue(task.cancelled())
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot"])
        self.assertEqual(fake.latest_screenshot_id, old_token)
        self.assertNotIn("ASYNC_ANTHROPIC_WAIT_CANCEL_SENTINEL", timeline.to_json())
        refused = await adapter.handle_response(
            _anthropic_response(
                _anthropic_call(
                    "ASYNC_ANTHROPIC_WAIT_CANCEL_REUSE", "left_click", {"coordinate": [10, 10]}
                )
            )
        )
        self.assertTrue(refused.provider_output[0]["is_error"])
        self.assertEqual(len(transport.calls), 1)

    async def test_anthropic_wait_screenshot_timeout_is_not_retried(self) -> None:
        fake = FakeMCPTransport()
        transport = AsyncFakeMCPTransport(fake)
        timeline = OperationTimeline()
        adapter = AsyncAnthropicComputerAdapter(
            transport, app="ASYNC_ANTHROPIC_WAIT_TIMEOUT_APP", window_id=55, timeline=timeline
        )
        await adapter.handle_response(
            _anthropic_response(_anthropic_call("ASYNC_ANTHROPIC_WAIT_TIMEOUT_SCREEN", "screenshot", {}))
        )
        real_asyncio_sleep = asyncio.sleep

        async def fail_transport_after_wait(seconds: float) -> None:
            if seconds == 0:
                await real_asyncio_sleep(0)
                return
            self.assertEqual(seconds, 0.5)
            self.assertIsNone(adapter._screenshot)
            fake.raise_next = TimeoutError("ASYNC_ANTHROPIC_WAIT_TIMEOUT_SENTINEL")

        with patch("clients.maccontrol_computer.asyncio.sleep", new=fail_transport_after_wait):
            result = await adapter.handle_response(
                _anthropic_response(
                    _anthropic_call(
                        "ASYNC_ANTHROPIC_WAIT_TIMEOUT_TOOL", "wait", {"duration": 0.5}
                    )
                )
            )

        self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual([call[1]["action"] for call in transport.calls], ["screenshot", "screenshot"])
        self.assertIsNone(adapter._screenshot)
        self.assertEqual([event.action for event in timeline.replay()], ["screenshot", "screenshot"])
        self.assertEqual(tuple(timeline.replay())[-1].failure_kind, "timeout")
        exported = timeline.to_json()
        self.assertNotIn("ASYNC_ANTHROPIC_WAIT_TIMEOUT_TOOL", exported)
        self.assertNotIn("ASYNC_ANTHROPIC_WAIT_TIMEOUT_SENTINEL", exported)
        self.assertNotIn("wait", exported)

    async def test_full_or_failing_recorder_does_not_change_async_screenshot_result(self) -> None:
        full_timeline = OperationTimeline()
        for _ in range(MAX_EVENTS):
            full_timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        full_fake = FakeMCPTransport()
        full_transport = AsyncFakeMCPTransport(full_fake)
        full_adapter = AsyncOpenAIComputerAdapter(
            full_transport, app="TestApp", window_id=55, timeline=full_timeline
        )
        result = await full_adapter.handle_call(
            _openai_call("ASYNC_FULL_TIMELINE_CALL", {"type": "screenshot"})
        )
        self.assertEqual(result.provider_output["output"]["type"], "computer_screenshot")
        self.assertEqual(len(full_transport.calls), 1)
        self.assertEqual(len(full_timeline), MAX_EVENTS)

        failing_timeline = OperationTimeline()
        failing_fake = FakeMCPTransport()
        failing_transport = AsyncFakeMCPTransport(failing_fake)
        failing_adapter = AsyncAnthropicComputerAdapter(
            failing_transport, app="TestApp", window_id=55, timeline=failing_timeline
        )
        with patch.object(
            OperationTimeline,
            "record_computer_use_call",
            side_effect=RuntimeError("ASYNC_RECORDER_FAILURE_SENTINEL"),
        ):
            result = await failing_adapter.handle_response(
                _anthropic_response(
                    _anthropic_call("ASYNC_FAILING_RECORDER_TOOL", "screenshot", {})
                )
            )
        self.assertEqual(result.provider_output[0]["type"], "tool_result")
        self.assertEqual(len(failing_transport.calls), 1)
        self.assertEqual(len(failing_timeline), 0)


if __name__ == "__main__":
    unittest.main()
