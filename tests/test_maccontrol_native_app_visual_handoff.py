"""Offline contracts for the caller-owned native AX visual handoff helper."""

from __future__ import annotations

import asyncio
import base64
import json
import sys
import unittest
from collections.abc import Mapping
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_native_app_visual_handoff import (
    CANCELLED,
    COMPUTER_USE_TOOL,
    READY_FOR_REVIEW,
    SCREENSHOT_FAILED,
    SCREENSHOT_INVALID,
    SCREENSHOT_TIMEOUT,
    WORKFLOW_NOT_HANDED_OFF,
    run_native_search_field_workflow_with_visual_handoff,
    run_native_search_field_workflow_with_visual_handoff_async,
)
from clients.maccontrol_native_app_workflow import (
    ACTION_TOOL,
    FIND_TOOL,
)


APP = "SYNTHETIC_APP_SENTINEL"
LABEL = "SYNTHETIC_LABEL_SENTINEL"
QUERY = "SYNTHETIC_QUERY_SENTINEL"
ROLE = "AXTextField"
JPEG = base64.b64encode(
    b"\xff\xd8\xff\xc0\x00\x11\x08\x00\x30\x00\x40"
    b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00\xff\xd9"
).decode("ascii")


def success_reply(data: dict[str, Any], *, image: Mapping[str, Any] | None = None) -> dict[str, Any]:
    content: list[dict[str, Any]] = [{
        "type": "text",
        "text": json.dumps(data, ensure_ascii=False, separators=(",", ":")),
    }]
    if image is not None:
        content.append(dict(image))
    return {"isError": False, "content": content, "structuredContent": data}


def element(snapshot: str = "fresh01", *, value: str = "old") -> dict[str, Any]:
    return {
        "role": ROLE,
        "title": LABEL,
        "description": "",
        "value": value,
        "ref": f"{snapshot}.1",
        "actions": ["set_value"],
    }


def find_reply(*, matches: list[dict[str, Any]] | None = None, snapshot: str | None = "fresh01") -> dict[str, Any]:
    return success_reply({
        "app": APP,
        "snapshot": snapshot,
        "matches": list(matches if matches is not None else [element(snapshot or "fresh01")]),
        "complete": True,
        "stopped_by": None,
    })


def action_reply(*, foreground_changed: bool = False) -> dict[str, Any]:
    return success_reply({
        "delivered": True,
        "verified": True,
        "checked": "AXValue",
        "opened": [],
        "closed": [],
        "foreground_app_before": "Synthetic Foreground",
        "foreground_app_after": "Changed Foreground" if foreground_changed else "Synthetic Foreground",
        "foreground_changed": foreground_changed,
        "message": "SYNTHETIC_ACTION_MESSAGE_SENTINEL",
    })


def tool_error(code: str, delivered: bool | str, message: str = "Synthetic error.") -> dict[str, Any]:
    return {
        "isError": True,
        "content": [{"type": "text", "text": json.dumps({"error": {
            "code": code,
            "delivered": delivered,
            "retry": "fix" if code != "OUTCOME_UNKNOWN" else "check",
            "message": message,
        }}, separators=(",", ":"))}],
    }


def screenshot_response(
    *,
    screenshot_id: str = "fresh-screen-001",
    image_data: str = JPEG,
    changes: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    metadata: dict[str, Any] = {
        "action": "screenshot",
        "app": APP,
        "bundle_id": "test.synthetic.editor",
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
        "screenshot_id": screenshot_id,
        "keyboard_ready": False,
        "event_posted": False,
        "delivered": False,
        "verified": False,
        "foreground_app_before": "Synthetic Foreground",
        "foreground_app_after": "Synthetic Foreground",
        "foreground_changed": False,
        "message": "SYNTHETIC_SCREENSHOT_MESSAGE_SENTINEL",
        "code": None,
        "retry": None,
        "reason": None,
        "evidence": ["validated_window_pixels"],
    }
    if changes:
        metadata.update(changes)
    return success_reply(metadata, image={
        "type": "image",
        "mimeType": "image/jpeg",
        "data": image_data,
    })


class FakeTransport:
    def __init__(self, responses: list[Any]):
        self.responses = list(responses)
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.screenshot_response: Any = None

    def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Any:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected extra tool call")
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        if name == COMPUTER_USE_TOOL:
            self.screenshot_response = response
        return response


class FakeAsyncTransport(FakeTransport):
    def __init__(self, responses: list[Any]):
        super().__init__(responses)
        self.screenshot_started = asyncio.Event()
        self.release_screenshot = asyncio.Event()
        self.block_screenshot = False

    async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Any:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected extra tool call")
        response = self.responses.pop(0)
        if name == COMPUTER_USE_TOOL:
            self.screenshot_started.set()
            if self.block_screenshot:
                await self.release_screenshot.wait()
            self.screenshot_response = response
        if isinstance(response, BaseException):
            raise response
        return response


def handoff_reply() -> dict[str, Any]:
    return find_reply(matches=[], snapshot=None)


def unsupported_reply() -> dict[str, Any]:
    return tool_error(
        "ACTION_UNSUPPORTED",
        False,
        "The target does not offer set_value now.",
    )


def workflow_arguments() -> dict[str, Any]:
    return {
        "app": APP,
        "role": ROLE,
        "label": LABEL,
        "value": QUERY,
        "wait_timeout_seconds": 2.0,
        "request_timeout_seconds": 3.0,
    }


def run_sync(transport: FakeTransport, **overrides: Any):
    return run_native_search_field_workflow_with_visual_handoff(
        transport, **(workflow_arguments() | overrides),
    )


async def run_async(transport: FakeAsyncTransport, **overrides: Any):
    return await run_native_search_field_workflow_with_visual_handoff_async(
        transport, **(workflow_arguments() | overrides),
    )


class NativeSearchVisualHandoffSyncTests(unittest.TestCase):
    def test_zero_match_requests_one_fresh_screenshot_and_returns_opaque_image(self) -> None:
        screenshot = screenshot_response()
        transport = FakeTransport([handoff_reply(), screenshot])

        result = run_sync(transport)

        self.assertEqual([name for name, _args, _timeout in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])
        self.assertEqual(transport.calls[0][1], {
            "app": APP, "role": ROLE, "text": LABEL, "exact": True, "limit": 50,
        })
        self.assertEqual(transport.calls[1], (
            COMPUTER_USE_TOOL,
            {"app": APP, "action": "screenshot", "background": True},
            3.0,
        ))
        self.assertEqual(result.status, READY_FOR_REVIEW)
        self.assertEqual(result.workflow_status, "visual_handoff")
        self.assertEqual(result.screenshot_id, "fresh-screen-001")
        self.assertEqual(result.image_content, transport.screenshot_response["content"][1])
        self.assertEqual(result.image_content["data"], JPEG)
        self.assertEqual(result.as_dict(), {
            "status": READY_FOR_REVIEW,
            "workflow_status": "visual_handoff",
            "action_attempted": False,
            "observed": False,
            "verified": False,
            "image_available": True,
        })
        rendered = repr(result) + json.dumps(result.as_dict())
        for secret in (APP, LABEL, QUERY, JPEG, "fresh-screen-001", "SYNTHETIC_SCREENSHOT_MESSAGE_SENTINEL"):
            self.assertNotIn(secret, rendered)
        self.assertEqual(transport.responses, [])

    def test_structural_action_unsupported_hands_off_after_ax_without_visual_input(self) -> None:
        transport = FakeTransport([
            find_reply(),
            unsupported_reply(),
            screenshot_response(screenshot_id="fresh-after-unsupported"),
        ])

        result = run_sync(transport)

        self.assertEqual([name for name, _args, _timeout in transport.calls], [
            FIND_TOOL, ACTION_TOOL, COMPUTER_USE_TOOL,
        ])
        self.assertEqual(transport.calls[1][1], {
            "app": APP,
            "ref": "fresh01.1",
            "action": "set_value",
            "value": QUERY,
            "background": True,
        })
        self.assertEqual(result.status, READY_FOR_REVIEW)
        self.assertTrue(result.action_attempted)
        self.assertFalse(result.verified)
        self.assertEqual(result.screenshot_id, "fresh-after-unsupported")
        self.assertFalse(any(name in {"mac_mouse", "mac_type_text", "mac_key"} for name, _, _ in transport.calls))

    def test_non_handoff_outcomes_never_capture(self) -> None:
        cases = {
            "ordinary_failure": [find_reply(), tool_error("AX_ERROR", False)],
            "permission_failure": [find_reply(), tool_error("PERMISSION_DENIED", False)],
            "malformed_find": [{"isError": False, "content": [], "structuredContent": {}}],
            "unknown_outcome": [find_reply(), tool_error("OUTCOME_UNKNOWN", "unknown"), find_reply()],
            "timeout": [find_reply(), TimeoutError(), find_reply()],
            "foreground_change": [find_reply(), action_reply(foreground_changed=True), find_reply()],
            "verified": [find_reply(), action_reply(), {
                "isError": False,
                "content": [{"type": "text", "text": json.dumps({
                    "app": APP, "state": "present", "waited_seconds": 0.1,
                    "snapshot": "wait001", "matches": [element("wait001", value=QUERY)],
                }, separators=(",", ":"))}],
                "structuredContent": {
                    "app": APP, "state": "present", "waited_seconds": 0.1,
                    "snapshot": "wait001", "matches": [element("wait001", value=QUERY)],
                },
            }, find_reply(matches=[element("after001", value=QUERY)], snapshot="after001")],
        }
        for name, replies in cases.items():
            with self.subTest(name=name):
                transport = FakeTransport(replies)
                result = run_sync(transport)
                self.assertEqual(result.status, WORKFLOW_NOT_HANDED_OFF)
                self.assertNotIn(COMPUTER_USE_TOOL, [call[0] for call in transport.calls])
                self.assertEqual(transport.responses, [])

    def test_screenshot_failure_timeout_and_malformed_responses_are_fixed(self) -> None:
        malformed = [
            (SCREENSHOT_INVALID, screenshot_response(changes={"screenshot_id": None})),
            (SCREENSHOT_INVALID, screenshot_response(changes={"foreground_changed": None})),
            (SCREENSHOT_INVALID, screenshot_response(changes={"foreground_changed": True})),
            (SCREENSHOT_INVALID, screenshot_response(changes={"app": "OTHER_APP_SENTINEL"})),
            (SCREENSHOT_INVALID, screenshot_response(image_data="not-base64")),
            (SCREENSHOT_INVALID, {"isError": False, "structuredContent": {}, "content": []}),
            (SCREENSHOT_FAILED, {"isError": True, "content": [{"type": "text", "text": "permission denied"}]}),
        ]
        for expected_status, response in malformed:
            with self.subTest(expected_status=expected_status, response_shape=type(response)):
                transport = FakeTransport([handoff_reply(), response])
                result = run_sync(transport)
                self.assertEqual(result.status, expected_status)
                self.assertEqual(result.workflow_status, "visual_handoff")
                self.assertIsNone(result.screenshot_id)
                self.assertIsNone(result.image_content)
                self.assertNotIn("message", result.as_dict())
                self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])

        transport = FakeTransport([handoff_reply(), TimeoutError("SYNTHETIC_TIMEOUT_SENTINEL")])
        result = run_sync(transport)
        self.assertEqual(result.status, SCREENSHOT_TIMEOUT)
        self.assertNotIn("SYNTHETIC_TIMEOUT_SENTINEL", repr(result) + json.dumps(result.as_dict()))
        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])

        transport = FakeTransport([handoff_reply(), RuntimeError("SYNTHETIC_FAILURE_SENTINEL")])
        result = run_sync(transport)
        self.assertEqual(result.status, SCREENSHOT_FAILED)
        self.assertNotIn("SYNTHETIC_FAILURE_SENTINEL", repr(result) + json.dumps(result.as_dict()))

    def test_cancellation_after_workflow_prevents_screenshot(self) -> None:
        states = iter((False, False, True))
        transport = FakeTransport([handoff_reply()])

        result = run_sync(transport, cancelled=lambda: next(states))

        self.assertEqual(result.status, CANCELLED)
        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL])


class NativeSearchVisualHandoffAsyncTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_success_has_sync_parity_same_transport_and_exact_calls(self) -> None:
        sync_transport = FakeTransport([handoff_reply(), screenshot_response()])
        async_transport = FakeAsyncTransport([handoff_reply(), screenshot_response()])

        sync_result = run_sync(sync_transport)
        async_result = await run_async(async_transport)

        self.assertEqual(async_result.as_dict(), sync_result.as_dict())
        self.assertEqual(async_transport.calls, sync_transport.calls)
        self.assertEqual(async_transport.calls[-1], (
            COMPUTER_USE_TOOL,
            {"app": APP, "action": "screenshot", "background": True},
            3.0,
        ))
        self.assertEqual(async_result.screenshot_id, sync_result.screenshot_id)
        self.assertEqual(async_result.image_content, async_transport.screenshot_response["content"][1])
        self.assertEqual([call[0] for call in async_transport.calls].count(COMPUTER_USE_TOOL), 1)

    async def test_async_non_handoff_failure_never_captures(self) -> None:
        transport = FakeAsyncTransport([
            find_reply(),
            tool_error("OUTCOME_UNKNOWN", "unknown"),
            find_reply(),
        ])

        result = await run_async(transport)

        self.assertEqual(result.status, WORKFLOW_NOT_HANDED_OFF)
        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, FIND_TOOL])

    async def test_async_screenshot_timeout_is_fixed_and_not_retried(self) -> None:
        transport = FakeAsyncTransport([handoff_reply(), asyncio.TimeoutError("synthetic timeout")])

        result = await run_async(transport)

        self.assertEqual(result.status, SCREENSHOT_TIMEOUT)
        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])
        self.assertIsNone(result.screenshot_id)
        self.assertIsNone(result.image_content)

    async def test_async_cancellation_during_capture_returns_fixed_state_without_retry(self) -> None:
        transport = FakeAsyncTransport([handoff_reply(), screenshot_response()])
        transport.block_screenshot = True
        task = asyncio.create_task(run_async(transport))
        await asyncio.wait_for(transport.screenshot_started.wait(), timeout=1.0)

        task.cancel()
        result = await asyncio.wait_for(task, timeout=1.0)

        self.assertEqual(result.status, CANCELLED)
        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])
        self.assertEqual([call[0] for call in transport.calls].count(COMPUTER_USE_TOOL), 1)

    async def test_async_cancellation_callback_before_capture_skips_it(self) -> None:
        states = iter((False, False, True))
        transport = FakeAsyncTransport([handoff_reply()])

        result = await run_async(transport, cancelled=lambda: next(states))

        self.assertEqual(result.status, CANCELLED)
        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL])


if __name__ == "__main__":
    unittest.main()
