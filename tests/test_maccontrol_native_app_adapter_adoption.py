"""Synthetic contracts for priming computer adapters from native AX handoffs."""

from __future__ import annotations

import asyncio
import base64
import json
import sys
import unittest
from collections.abc import Mapping
from dataclasses import replace
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_computer import (
    AsyncAnthropicComputerAdapter,
    AsyncOpenAIComputerAdapter,
    AnthropicComputerAdapter,
    MCPProtocolError,
    OpenAIComputerAdapter,
    UnsupportedActionError,
    _Screenshot,
    _Target,
)
from clients.maccontrol_native_app_visual_handoff import (
    READY_FOR_REVIEW,
    run_native_search_field_workflow_with_visual_handoff,
    run_native_search_field_workflow_with_visual_handoff_async,
)


APP = "Synthetic Editor"
LABEL = "Search"
QUERY = "synthetic query"
ROLE = "AXTextField"
HANDOFF_ID = "handoff-screenshot-001"


def _jpeg(width: int = 64, height: int = 48) -> bytes:
    frame = (
        b"\xff\xc0\x00\x11\x08"
        + height.to_bytes(2, "big")
        + width.to_bytes(2, "big")
        + b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00"
    )
    return b"\xff\xd8" + frame + b"\xff\xd9"


JPEG = base64.b64encode(_jpeg()).decode("ascii")
JPEG_VARIANT = base64.b64encode(b"\xff\xd8\xff\xfe\x00\x06test" + _jpeg()[2:]).decode("ascii")


def _success(data: dict[str, Any], image_data: str | None = None) -> dict[str, Any]:
    content: list[dict[str, Any]] = [{
        "type": "text",
        "text": json.dumps(data, ensure_ascii=False, separators=(",", ":")),
    }]
    if image_data is not None:
        content.append({"type": "image", "mimeType": "image/jpeg", "data": image_data})
    return {"isError": False, "content": content, "structuredContent": data}


def _handoff_find(app: str = APP) -> dict[str, Any]:
    return _success({
        "app": app,
        "snapshot": None,
        "matches": [],
        "complete": True,
        "stopped_by": None,
    })


def _handoff_screenshot(
    *, screenshot_id: str = HANDOFF_ID, image_data: str = JPEG,
    app: str = APP, bundle_id: str = "test.synthetic.app", pid: int = 123,
    window_id: int = 45, full_resolution: bool = False,
) -> dict[str, Any]:
    metadata = {
        "action": "screenshot",
        "app": app,
        "bundle_id": bundle_id,
        "pid": pid,
        "window_id": window_id,
        "background": True,
        "mode": "background_window",
        "full_resolution": full_resolution,
        "capture_method": "screencapturekit",
        "coordinate_space": "image_pixels_top_left",
        "width": 64,
        "height": 48,
        "image_width": 64,
        "image_height": 48,
        "screenshot_id": screenshot_id,
        "keyboard_ready": False,
        "event_posted": False,
        "delivered": False,
        "verified": False,
        "foreground_app_before": "Synthetic Foreground",
        "foreground_app_after": "Synthetic Foreground",
        "foreground_changed": False,
        "message": "Synthetic background screenshot captured.",
        "code": None,
        "retry": None,
        "reason": None,
        "evidence": ["validated_window_pixels"],
    }
    return _success(metadata, image_data)


class HandoffTransport:
    def __init__(self, screenshot: Mapping[str, Any] | None = None, *, app: str = APP):
        self.responses = [_handoff_find(app), screenshot or _handoff_screenshot(app=app)]
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected handoff transport call")
        return self.responses.pop(0)


class AsyncHandoffTransport(HandoffTransport):
    async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        await asyncio.sleep(0)
        return super().__call__(name, arguments, timeout=timeout)


def _handoff(screenshot: Mapping[str, Any] | None = None, *, app: str = APP):
    result = run_native_search_field_workflow_with_visual_handoff(
        HandoffTransport(screenshot, app=app),
        app=app, role=ROLE, label=LABEL, value=QUERY,
        wait_timeout_seconds=2.0, request_timeout_seconds=3.0,
    )
    return result


async def _handoff_async(screenshot: Mapping[str, Any] | None = None):
    result = await run_native_search_field_workflow_with_visual_handoff_async(
        AsyncHandoffTransport(screenshot),
        app=APP, role=ROLE, label=LABEL, value=QUERY,
        wait_timeout_seconds=2.0, request_timeout_seconds=3.0,
    )
    return result


class AdapterTransport:
    def __init__(self, initial_id: str = HANDOFF_ID):
        self.latest_id = initial_id
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.actions: list[str] = []
        self.counter = 1

    def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        if name != "mac_computer_use":
            raise AssertionError("unexpected tool name")
        args = dict(arguments)
        action = args["action"]
        self.actions.append(action)
        self.calls.append((name, args, timeout))
        if action == "screenshot":
            raise AssertionError("adoption must not request another screenshot")
        if args.get("screenshot_id") != self.latest_id:
            raise AssertionError("visual action did not use the current screenshot_id")
        token = f"adapter-fresh-{self.counter:03d}"
        self.counter += 1
        self.latest_id = token
        keyboard_ready = action in {"click", "double_click", "type"}
        metadata = {
            "action": action,
            "app": APP,
            "bundle_id": "test.synthetic.app",
            "pid": 123,
            "window_id": 45,
            "background": True,
            "mode": "background_window",
            "full_resolution": False,
            "capture_method": "screencapturekit",
            "coordinate_space": "image_pixels_top_left",
            "width": 64,
            "height": 48,
            "image_width": 64,
            "image_height": 48,
            "screenshot_id": token,
            "keyboard_ready": keyboard_ready,
            "event_posted": True,
            "delivered": "unknown",
            "verified": False,
            "foreground_app_before": "Synthetic Foreground",
            "foreground_app_after": "Synthetic Foreground",
            "foreground_changed": False,
            "message": "Synthetic input response.",
            "code": None,
            "retry": None,
            "reason": None,
            "evidence": ["input_events_posted", "post_action_window_pixels"],
        }
        return _success(metadata, JPEG)


class AsyncAdapterTransport(AdapterTransport):
    async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        await asyncio.sleep(0)
        return super().__call__(name, arguments, timeout=timeout)


def _openai_call(call_id: str, action: dict[str, Any]) -> dict[str, Any]:
    return {
        "type": "computer_call",
        "call_id": call_id,
        "status": "completed",
        "pending_safety_checks": [],
        "actions": [action],
    }


def _anthropic_call(tool_id: str, name: str, tool_input: dict[str, Any]) -> dict[str, Any]:
    return {
        "stop_reason": "tool_use",
        "content": [{
            "type": "tool_use",
            "id": tool_id,
            "name": name,
            "toolset_name": "computer",
            "input": tool_input,
        }],
    }


def _run_openai(adapter: Any):
    first = adapter.handle_call(_openai_call("adopt-click", {
        "type": "click", "button": "left", "x": 12, "y": 14,
    }))
    second = adapter.handle_call(_openai_call("adopt-type", {
        "type": "type", "text": "synthetic text",
    }))
    return first, second


async def _run_openai_async(adapter: Any):
    first = await adapter.handle_call(_openai_call("adopt-async-click", {
        "type": "click", "button": "left", "x": 12, "y": 14,
    }))
    second = await adapter.handle_call(_openai_call("adopt-async-type", {
        "type": "type", "text": "synthetic text",
    }))
    return first, second


def _run_anthropic(adapter: Any):
    first = adapter.handle_response(_anthropic_call("adopt-click", "left_click", {"coordinate": [12, 14]}))
    second = adapter.handle_response(_anthropic_call("adopt-type", "type", {"text": "synthetic text"}))
    return first, second


async def _run_anthropic_async(adapter: Any):
    first = await adapter.handle_response(_anthropic_call("adopt-async-click", "left_click", {"coordinate": [12, 14]}))
    second = await adapter.handle_response(_anthropic_call("adopt-async-type", "type", {"text": "synthetic text"}))
    return first, second


class NativeAXAdapterAdoptionTests(unittest.TestCase):
    def _assert_sequence(self, transport: AdapterTransport, adapter: Any) -> None:
        self.assertEqual(transport.actions, ["click", "type"])
        self.assertEqual(transport.calls[0][1]["screenshot_id"], HANDOFF_ID)
        self.assertEqual(transport.calls[1][1]["screenshot_id"], "adapter-fresh-001")
        self.assertEqual(adapter._screenshot.screenshot_id, "adapter-fresh-002")

    def test_sync_openai_adapter_adopts_then_consumes_fresh_tokens(self) -> None:
        handoff = _handoff()
        transport = AdapterTransport()
        adapter = OpenAIComputerAdapter(transport, app=APP, window_id=45)

        adapter.prime_visual_handoff(handoff)
        self.assertEqual(adapter._screenshot.screenshot_id, HANDOFF_ID)
        self.assertEqual(transport.calls, [])
        first, second = _run_openai(adapter)

        self._assert_sequence(transport, adapter)
        self.assertEqual(first.provider_output["type"], "computer_call_output")
        self.assertTrue(first.provider_output["output"]["image_url"].startswith("data:image/jpeg;base64,"))
        self.assertEqual(second.provider_output["call_id"], "adopt-type")

    def test_sync_anthropic_adapter_adopts_then_consumes_fresh_tokens(self) -> None:
        handoff = _handoff()
        transport = AdapterTransport()
        adapter = AnthropicComputerAdapter(transport, app=APP, window_id=45)

        adapter.prime_visual_handoff(handoff)
        first, second = _run_anthropic(adapter)

        self._assert_sequence(transport, adapter)
        self.assertEqual(first.provider_output[0]["tool_use_id"], "adopt-click")
        self.assertTrue(any(block.get("type") == "image" for block in first.provider_output[0]["content"]))
        self.assertEqual(second.provider_output[0]["tool_use_id"], "adopt-type")

    def test_ready_result_exposes_full_evidence_only_through_explicit_method(self) -> None:
        handoff = _handoff()

        self.assertEqual(handoff.status, READY_FOR_REVIEW)
        self.assertNotIn(HANDOFF_ID, repr(handoff))
        self.assertNotIn(HANDOFF_ID, json.dumps(handoff.as_dict()))
        evidence = handoff.adapter_evidence()
        self.assertEqual(evidence["structuredContent"]["screenshot_id"], HANDOFF_ID)
        self.assertEqual(evidence["content"][1]["data"], JPEG)
        self.assertEqual(evidence["content"][0]["type"], "text")

    def test_rejects_state_forgery_image_token_and_arbitrary_mapping_without_dispatch(self) -> None:
        cases: list[tuple[str, Any]] = []
        ready = _handoff()
        cases.append(("other_status", replace(ready, status="screenshot_invalid")))
        cases.append(("wrong_workflow", replace(ready, workflow_status="failed")))
        cases.append(("arbitrary_mapping", {
            "status": READY_FOR_REVIEW,
            "screenshot_id": HANDOFF_ID,
            "structuredContent": ready.adapter_evidence()["structuredContent"],
        }))
        forged = type(ready)(
            status=READY_FOR_REVIEW,
            workflow_status="visual_handoff",
            screenshot_id=HANDOFF_ID,
            image_content=ready.image_content,
        )
        cases.append(("missing_private_evidence", forged))
        bad_id = _handoff()
        object.__setattr__(bad_id, "screenshot_id", "tampered-token")
        cases.append(("tampered_token", bad_id))
        bad_image = _handoff()
        assert isinstance(bad_image.image_content, dict)
        bad_image.image_content["data"] = JPEG_VARIANT
        cases.append(("tampered_image", bad_image))
        bad_metadata = _handoff()
        bad_metadata._screenshot_evidence.metadata["window_id"] = 99
        cases.append(("tampered_private_metadata", bad_metadata))

        for name, candidate in cases:
            with self.subTest(name=name):
                transport = AdapterTransport()
                adapter = OpenAIComputerAdapter(transport, app=APP, window_id=45)
                with self.assertRaises((UnsupportedActionError, MCPProtocolError)):
                    adapter.prime_visual_handoff(candidate)
                self.assertEqual(transport.calls, [])
                self.assertIsNone(adapter._screenshot)
                self.assertIsNone(adapter._target)

    def test_rejects_app_window_resolution_and_pinned_target_mismatches(self) -> None:
        cases = [
            ("app", OpenAIComputerAdapter(AdapterTransport(), app="Other App")),
            ("window", OpenAIComputerAdapter(AdapterTransport(), app=APP, window_id=99)),
            ("resolution", OpenAIComputerAdapter(AdapterTransport(), app=APP, full_resolution=True)),
        ]
        for name, adapter in cases:
            with self.subTest(name=name):
                with self.assertRaises(MCPProtocolError):
                    adapter.prime_visual_handoff(_handoff())
                self.assertIsNone(adapter._screenshot)
                self.assertIsNone(adapter._target)

        # A matching bundle ID cannot make a different display-name scope compatible.
        mismatched_app = _handoff(
            _handoff_screenshot(app="Other App", bundle_id=APP), app="Other App"
        )
        app_transport = AdapterTransport()
        app_adapter = OpenAIComputerAdapter(app_transport, app=APP, window_id=45)
        with self.assertRaises(MCPProtocolError):
            app_adapter.prime_visual_handoff(mismatched_app)
        self.assertEqual(app_transport.calls, [])
        self.assertIsNone(app_adapter._screenshot)
        self.assertIsNone(app_adapter._target)

        pinned_transport = AdapterTransport()
        pinned_adapter = OpenAIComputerAdapter(pinned_transport, app=APP, window_id=45)
        pinned_adapter._target = _Target(999, 45, "test.synthetic.app")
        with self.assertRaises(MCPProtocolError):
            pinned_adapter.prime_visual_handoff(_handoff())
        self.assertIsNone(pinned_adapter._screenshot)
        self.assertEqual(pinned_transport.calls, [])

    def test_rejects_malformed_jpeg_and_preexisting_baseline_without_overwriting(self) -> None:
        malformed_jpeg = base64.b64encode(b"\xff\xd8\xff\xd9").decode("ascii")
        handoff = _handoff(_handoff_screenshot(image_data=malformed_jpeg))
        self.assertEqual(handoff.status, READY_FOR_REVIEW)
        transport = AdapterTransport()
        adapter = OpenAIComputerAdapter(transport, app=APP, window_id=45)
        with self.assertRaises(MCPProtocolError):
            adapter.prime_visual_handoff(handoff)
        self.assertIsNone(adapter._screenshot)
        self.assertIsNone(adapter._target)
        self.assertEqual(transport.calls, [])

        valid = _handoff()
        baseline_transport = AdapterTransport(initial_id="other-initial")
        baseline_adapter = OpenAIComputerAdapter(baseline_transport, app=APP, window_id=45)
        # A normal screenshot baseline cannot be silently replaced by a handoff.
        baseline_adapter._target = _Target(123, 45, "test.synthetic.app")
        baseline_adapter._screenshot = _Screenshot("other-initial", baseline_adapter._target, 64, 48, False)
        with self.assertRaises(UnsupportedActionError):
            baseline_adapter.prime_visual_handoff(valid)
        self.assertEqual(baseline_adapter._screenshot.screenshot_id, "other-initial")
        self.assertEqual(baseline_transport.calls, [])

    def test_used_handoff_id_cannot_be_adopted_again(self) -> None:
        handoff = _handoff()
        transport = AdapterTransport()
        adapter = OpenAIComputerAdapter(transport, app=APP, window_id=45)
        adapter.prime_visual_handoff(handoff)
        _run_openai(adapter)
        adapter.invalidate()
        call_count = len(transport.calls)

        with self.assertRaises(MCPProtocolError):
            adapter.prime_visual_handoff(handoff)

        self.assertEqual(len(transport.calls), call_count)
        self.assertIsNone(adapter._screenshot)


class AsyncNativeAXAdapterAdoptionTests(unittest.IsolatedAsyncioTestCase):
    def _assert_sequence(self, transport: AsyncAdapterTransport, adapter: Any) -> None:
        self.assertEqual(transport.actions, ["click", "type"])
        self.assertEqual(transport.calls[0][1]["screenshot_id"], HANDOFF_ID)
        self.assertEqual(transport.calls[1][1]["screenshot_id"], "adapter-fresh-001")
        self.assertEqual(adapter._screenshot.screenshot_id, "adapter-fresh-002")

    async def test_async_openai_adapter_adopts_then_consumes_fresh_tokens(self) -> None:
        handoff = await _handoff_async()
        transport = AsyncAdapterTransport()
        adapter = AsyncOpenAIComputerAdapter(transport, app=APP, window_id=45)

        adapter.prime_visual_handoff(handoff)
        self.assertEqual(transport.calls, [])
        first, second = await _run_openai_async(adapter)

        self._assert_sequence(transport, adapter)
        self.assertEqual(first.provider_output["type"], "computer_call_output")
        self.assertEqual(second.provider_output["call_id"], "adopt-async-type")

    async def test_async_anthropic_adapter_adopts_then_consumes_fresh_tokens(self) -> None:
        handoff = await _handoff_async()
        transport = AsyncAdapterTransport()
        adapter = AsyncAnthropicComputerAdapter(transport, app=APP, window_id=45)

        adapter.prime_visual_handoff(handoff)
        first, second = await _run_anthropic_async(adapter)

        self._assert_sequence(transport, adapter)
        self.assertEqual(first.provider_output[0]["tool_use_id"], "adopt-async-click")
        self.assertTrue(any(block.get("type") == "image" for block in first.provider_output[0]["content"]))
        self.assertEqual(second.provider_output[0]["tool_use_id"], "adopt-async-type")


if __name__ == "__main__":
    unittest.main()
