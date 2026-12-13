"""Offline tests for the SDK-free provider computer-use adapters."""

from __future__ import annotations

import base64
import sys
import unittest
from pathlib import Path
from typing import Any, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_computer import (
    ANTHROPIC_TOOLSET,
    AnthropicComputerAdapter,
    MCPDispatchError,
    MCPProtocolError,
    OpenAIComputerAdapter,
    StaleScreenshotError,
    UnsupportedActionError,
)


def _synthetic_jpeg(width: int = 640, height: int = 480) -> bytes:
    """A tiny marker stream with a SOF header, sufficient for adapter validation."""

    frame = (
        b"\xff\xc0\x00\x11\x08"
        + height.to_bytes(2, "big")
        + width.to_bytes(2, "big")
        + b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00"
    )
    return b"\xff\xd8" + frame + b"\xff\xd9"


class FakeMCPTransport:
    """In-memory tools/call fake; never captures a real screen or sends input."""

    def __init__(self, *, width: int = 640, height: int = 480) -> None:
        self.width = width
        self.height = height
        self.jpeg = base64.b64encode(_synthetic_jpeg(width, height)).decode("ascii")
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.latest_screenshot_id: str | None = None
        self.next_id = 1
        self.keyboard_ready = False
        self.raise_next: Exception | None = None
        self.error_next = False
        self.metadata_override: dict[str, Any] = {}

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
        if self.error_next:
            self.error_next = False
            return {"isError": True, "content": [{"type": "text", "text": "stale screenshot"}]}

        action = args["action"]
        if action != "screenshot" and args.get("screenshot_id") != self.latest_screenshot_id:
            return {"isError": True, "content": [{"type": "text", "text": "stale screenshot"}]}
        if action != "screenshot":
            if args.get("pid") != 1234 or args.get("window_id") != 55:
                return {"isError": True, "content": [{"type": "text", "text": "target changed"}]}
            if action in {"click", "double_click"}:
                self.keyboard_ready = True
            elif action in {"right_click", "drag"}:
                self.keyboard_ready = False
            elif action == "key" and args.get("key", "").lower() in {
                "enter", "return", "tab", "escape", "esc"
            }:
                self.keyboard_ready = False

        screenshot_id = f"synthetic-{self.next_id}"
        self.next_id += 1
        self.latest_screenshot_id = screenshot_id
        metadata = {
            "action": action,
            "app": args["app"],
            "bundle_id": "com.example.TestApp",
            "pid": 1234,
            "window_id": 55,
            "background": True,
            "mode": "background_window",
            "full_resolution": args["full_resolution"],
            "coordinate_space": "image_pixels_top_left",
            "width": self.width,
            "height": self.height,
            "screenshot_id": screenshot_id,
            "keyboard_ready": self.keyboard_ready,
            "event_posted": action != "screenshot",
            "delivered": "unknown" if action != "screenshot" else False,
            "verified": False,
            "foreground_changed": False,
            "foreground_app_before": "OtherApp",
            "foreground_app_after": "OtherApp",
        }
        metadata.update(self.metadata_override)
        self.metadata_override = {}
        return {
            "structuredContent": metadata,
            "content": [{"type": "image", "mimeType": "image/jpeg", "data": self.jpeg}],
            "isError": False,
        }


def _openai_call(call_id: str, *actions: dict[str, Any]) -> dict[str, Any]:
    return {
        "type": "computer_call",
        "call_id": call_id,
        "status": "completed",
        "pending_safety_checks": [],
        "actions": list(actions),
    }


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

    def test_openai_scroll_rounds_deltas_and_inverts_maccontrol_signs(self) -> None:
        self._capture()
        result = self.adapter.handle_call(
            _openai_call(
                "call-scroll",
                {"type": "scroll", "x": 10, "y": 11, "scroll_x": 250, "scroll_y": -120},
            )
        )
        args = self.fake.calls[-1][1]
        self.assertEqual(args["horizontal"], -2)
        self.assertEqual(args["vertical"], 1)
        self.assertFalse(result.mcp_evidence["verified"])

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

    def test_openai_rejects_batch_and_consumes_old_token(self) -> None:
        self._capture()
        with self.assertRaises(UnsupportedActionError):
            self.adapter.handle_call(
                _openai_call(
                    "call-batch",
                    {"type": "click", "button": "left", "x": 1, "y": 1},
                    {"type": "type", "text": "would depend on that click"},
                )
            )
        calls_after_rejection = len(self.fake.calls)
        with self.assertRaises(StaleScreenshotError):
            self.adapter.handle_call(
                _openai_call("call-reuse", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        self.assertEqual(len(self.fake.calls), calls_after_rejection)

    def test_openai_rejects_unsupported_and_malformed_actions_before_mcp(self) -> None:
        self._capture()
        unsupported = (
            {"type": "drag", "path": [{"x": 1, "y": 2}]},
            {"type": "move", "x": 1, "y": 2},
            {"type": "wait"},
            {"type": "click", "button": "wheel", "x": 1, "y": 2},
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
        fresh_transport.metadata_override = {"keyboard_ready": False}
        with self.assertRaises(MCPProtocolError) as ready_error:
            fresh_adapter.handle_call(
                _openai_call("call-ready-click", {"type": "click", "button": "left", "x": 1, "y": 1})
            )
        self.assertTrue(ready_error.exception.outcome_unknown)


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
        self.assertEqual(
            set(definition["configs"]),
            {
                "zoom", "middle_click", "triple_click", "left_click_drag", "mouse_move",
                "left_mouse_down", "left_mouse_up", "cursor_position", "hold_key", "wait",
            },
        )
        self.assertTrue(all(config == {"enabled": False} for config in definition["configs"].values()))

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

    def test_anthropic_batch_gets_error_for_every_call_and_no_mcp_call(self) -> None:
        self._capture()
        calls_before = len(self.fake.calls)
        result = self.adapter.handle_response(
            _anthropic_response(
                _anthropic_call("tool-batch-a", "left_click", {"coordinate": [1, 2]}),
                _anthropic_call("tool-batch-b", "type", {"text": "would depend on that click"}),
            )
        )
        self.assertEqual(len(result.provider_output), 2)
        self.assertTrue(all(block["is_error"] for block in result.provider_output))
        self.assertEqual(
            [block["tool_use_id"] for block in result.provider_output],
            ["tool-batch-a", "tool-batch-b"],
        )
        self.assertEqual(len(self.fake.calls), calls_before)
        stale = self.adapter.handle_response(
            _anthropic_response(_anthropic_call("tool-after-batch", "left_click", {"coordinate": [1, 2]}))
        )
        self.assertTrue(stale.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

    def test_anthropic_refuses_implicit_coordinates_modifiers_and_zoom(self) -> None:
        self._capture()
        unsupported = (
            ("left_click", {}),
            ("scroll", {"scroll_direction": "up", "scroll_amount": 1}),
            ("left_click", {"coordinate": [1, 2], "text": "shift"}),
            ("scroll", {"coordinate": [1, 2], "scroll_direction": "up", "scroll_amount": 1.5}),
            ("zoom", {"region": [1, 2, 3, 4]}),
        )
        calls_before = len(self.fake.calls)
        for index, (name, tool_input) in enumerate(unsupported):
            with self.subTest(name=name, tool_input=tool_input):
                result = self.adapter.handle_response(
                    _anthropic_response(_anthropic_call(f"tool-bad-{index}", name, tool_input))
                )
                self.assertTrue(result.provider_output[0]["is_error"])
        self.assertEqual(len(self.fake.calls), calls_before)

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


if __name__ == "__main__":
    unittest.main()
