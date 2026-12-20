"""Offline end-to-end coverage for timeline wrappers on real local MCP stdio sessions."""

from __future__ import annotations

import base64
import json
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients import maccontrol_timeline_transport
from clients.maccontrol_mcp_session import AsyncMacControlMCPSession, MacControlMCPSession
from clients.maccontrol_operation_timeline import OperationTimeline, _decode_png_rgba
from clients.maccontrol_timeline_transport import (
    AsyncNativeMCPTimelineTransport,
    NativeMCPTimelineTransport,
)


FAKE_SERVER = Path(__file__).with_name("fixtures") / "fake_timeline_stdio_server.py"
REQUEST_ARGUMENTS = {
    "redactions": [{"x": 0.25, "y": 0.25, "width": 0.5, "height": 0.5}],
    "ocr": "REQUEST_OCR_SENTINEL",
    "text": "REQUEST_TEXT_SENTINEL",
    "private": "REQUEST_ARGUMENT_SENTINEL",
}
SENTINELS = (
    "REQUEST_OCR_SENTINEL",
    "REQUEST_TEXT_SENTINEL",
    "REQUEST_ARGUMENT_SENTINEL",
    "RESPONSE_STRUCTURED_SENTINEL",
    "RESPONSE_TEXT_SENTINEL",
    "RESPONSE_BODY_SENTINEL",
    "RAW_SCREENSHOT_PNG_METADATA_SENTINEL",
)


def _argv(marker: Path) -> list[str]:
    return [sys.executable, "-B", str(FAKE_SERVER), "--marker", str(marker)]


def _recorded_call_arguments(method: str, params: Any, timeout: float) -> tuple[str, bool, float]:
    if method != "tools/call" or not isinstance(params, dict):
        return method, False, timeout
    return params.get("name", ""), params.get("arguments") == REQUEST_ARGUMENTS, timeout


def _run_sync_call(
    timeline: OperationTimeline,
    *,
    capture_redacted_markup_images: bool,
) -> tuple[Any, Any, list[tuple[str, bool, float]], list[str], int | None]:
    with tempfile.TemporaryDirectory() as directory:
        marker = Path(directory) / "events"
        session = MacControlMCPSession(
            _argv(marker), startup_timeout=2.0, operation_timeout=2.0, close_timeout=2.0
        )
        session_results: list[Any] = []
        calls: list[tuple[str, bool, float]] = []
        original_exchange = session._exchange

        def observe_exchange(method: str, params: Any, timeout: float) -> Any:
            if method == "tools/call":
                calls.append(_recorded_call_arguments(method, params, timeout))
            result = original_exchange(method, params, timeout)
            if method == "tools/call":
                session_results.append(result)
            return result

        with session as caller_owned_transport:
            child = session._process
            with mock.patch.object(session, "_exchange", new=observe_exchange):
                wrapped = NativeMCPTimelineTransport(
                    caller_owned_transport,
                    timeline,
                    capture_redacted_markup_images=capture_redacted_markup_images,
                )
                returned = wrapped("mac_screenshot_markup", REQUEST_ARGUMENTS, timeout=1.5)

        if child is None:
            raise AssertionError("the local synthetic stdio child was not started")
        events = marker.read_text(encoding="utf-8").splitlines()
        return returned, session_results[0], calls, events, child.returncode


async def _run_async_call(
    timeline: OperationTimeline,
    *,
    capture_redacted_markup_images: bool,
) -> tuple[Any, Any, list[tuple[str, bool, float]], list[str], int | None]:
    with tempfile.TemporaryDirectory() as directory:
        marker = Path(directory) / "events"
        session = AsyncMacControlMCPSession(
            _argv(marker), startup_timeout=2.0, operation_timeout=2.0, close_timeout=2.0
        )
        session_results: list[Any] = []
        calls: list[tuple[str, bool, float]] = []
        original_exchange = session._exchange

        async def observe_exchange(method: str, params: Any, timeout: float) -> Any:
            if method == "tools/call":
                calls.append(_recorded_call_arguments(method, params, timeout))
            result = await original_exchange(method, params, timeout)
            if method == "tools/call":
                session_results.append(result)
            return result

        async with session as caller_owned_transport:
            child = session._process
            with mock.patch.object(session, "_exchange", new=observe_exchange):
                wrapped = AsyncNativeMCPTimelineTransport(
                    caller_owned_transport,
                    timeline,
                    capture_redacted_markup_images=capture_redacted_markup_images,
                )
                returned = await wrapped("mac_screenshot_markup", REQUEST_ARGUMENTS, timeout=1.5)

        if child is None:
            raise AssertionError("the local synthetic stdio child was not started")
        events = marker.read_text(encoding="utf-8").splitlines()
        return returned, session_results[0], calls, events, child.returncode


def _assert_exact_stdio_call(
    test: unittest.TestCase,
    returned: Any,
    session_result: Any,
    calls: list[tuple[str, bool, float]],
    marker_events: list[str],
    child_returncode: int | None,
) -> None:
    test.assertIs(returned, session_result)
    test.assertEqual(calls, [("mac_screenshot_markup", True, 1.5)])
    test.assertEqual(marker_events, ["initialize", "notifications/initialized", "tools/call", "eof"])
    test.assertEqual(child_returncode, 0)
    test.assertIs(session_result["isError"], False)
    test.assertEqual(session_result["structuredContent"]["width"], 8)
    test.assertEqual(session_result["structuredContent"]["height"], 4)
    test.assertEqual(session_result["structuredContent"]["private"], "RESPONSE_STRUCTURED_SENTINEL")
    test.assertEqual(session_result["content"][0]["text"], "RESPONSE_TEXT_SENTINEL")
    test.assertEqual(session_result["private"], "RESPONSE_BODY_SENTINEL")


def _assert_timeline_redacts_all_sentinels(test: unittest.TestCase, timeline: OperationTimeline) -> None:
    replay_json = json.dumps([event.as_dict() for event in timeline.replay()], sort_keys=True)
    json_export = timeline.to_json()
    html_export = timeline.to_html()
    for sentinel in SENTINELS:
        test.assertNotIn(sentinel, replay_json)
        test.assertNotIn(sentinel, json_export)
        test.assertNotIn(sentinel, html_export)


def _assert_single_masked_frame(test: unittest.TestCase, timeline: OperationTimeline, event_sequence: int) -> None:
    test.assertEqual(len(timeline.frames), 1)
    frame = timeline.frames[0]
    test.assertEqual(frame.event_sequence, event_sequence)
    test.assertEqual((frame.width, frame.height), (8, 4))
    test.assertEqual(frame.mask_rectangles, ((2, 1, 4, 2),))
    width, height, pixels = _decode_png_rgba(frame.png_bytes)
    test.assertEqual((width, height), (8, 4))
    for y in range(height):
        for x in range(width):
            offset = (y * width + x) * 4
            expected = (
                b"\x00\x00\x00\xff"
                if 2 <= x < 6 and 1 <= y < 3
                else bytes((31, 67, 101, 255))
            )
            test.assertEqual(pixels[offset:offset + 4], expected)


class SyncTimelineStdioE2ETests(unittest.TestCase):
    def test_default_off_uses_one_real_stdio_response_without_reading_capture_payload(self) -> None:
        timeline = OperationTimeline()
        with (
            mock.patch.object(
                maccontrol_timeline_transport,
                "_normalized_markup_redactions",
                wraps=maccontrol_timeline_transport._normalized_markup_redactions,
            ) as read_redactions,
            mock.patch.object(
                maccontrol_timeline_transport,
                "_best_effort_capture_redacted_markup",
                wraps=maccontrol_timeline_transport._best_effort_capture_redacted_markup,
            ) as read_image,
        ):
            returned, session_result, calls, marker_events, child_returncode = _run_sync_call(
                timeline, capture_redacted_markup_images=False
            )

        _assert_exact_stdio_call(self, returned, session_result, calls, marker_events, child_returncode)
        read_redactions.assert_not_called()
        read_image.assert_not_called()
        self.assertEqual(len(timeline), 1)
        self.assertEqual(timeline.frames, ())
        event = tuple(timeline.replay())[0]
        self.assertEqual(
            (event.sequence, event.operation_path, event.action),
            (1, "native_mcp", "mac_screenshot_markup"),
        )
        self.assertEqual(event.state, "transport_returned")
        _assert_timeline_redacts_all_sentinels(self, timeline)

    def test_opt_in_masks_one_stdio_png_on_its_exact_event_and_preserves_result(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="snapshot", step_kind="readback", duration_ms=0, state="transport_returned"
        )
        returned, session_result, calls, marker_events, child_returncode = _run_sync_call(
            timeline, capture_redacted_markup_images=True
        )
        timeline.record_browser_call(
            call_kind="snapshot", step_kind="locate", duration_ms=0, state="transport_returned"
        )

        _assert_exact_stdio_call(self, returned, session_result, calls, marker_events, child_returncode)
        events = tuple(timeline.replay())
        self.assertEqual([event.sequence for event in events], [1, 2, 3])
        self.assertEqual(events[1].action, "mac_screenshot_markup")
        _assert_single_masked_frame(self, timeline, event_sequence=2)
        source_png = base64.b64decode(session_result["content"][1]["data"], validate=True)
        self.assertIn(b"RAW_SCREENSHOT_PNG_METADATA_SENTINEL", source_png)
        self.assertNotIn(b"RAW_SCREENSHOT_PNG_METADATA_SENTINEL", timeline.frames[0].png_bytes)
        self.assertNotIn(base64.b64encode(source_png).decode("ascii"), timeline.to_json())
        _assert_timeline_redacts_all_sentinels(self, timeline)


class AsyncTimelineStdioE2ETests(unittest.IsolatedAsyncioTestCase):
    async def test_default_off_uses_one_real_stdio_response_without_reading_capture_payload(self) -> None:
        timeline = OperationTimeline()
        with (
            mock.patch.object(
                maccontrol_timeline_transport,
                "_normalized_markup_redactions",
                wraps=maccontrol_timeline_transport._normalized_markup_redactions,
            ) as read_redactions,
            mock.patch.object(
                maccontrol_timeline_transport,
                "_best_effort_capture_redacted_markup",
                wraps=maccontrol_timeline_transport._best_effort_capture_redacted_markup,
            ) as read_image,
        ):
            returned, session_result, calls, marker_events, child_returncode = await _run_async_call(
                timeline, capture_redacted_markup_images=False
            )

        _assert_exact_stdio_call(self, returned, session_result, calls, marker_events, child_returncode)
        read_redactions.assert_not_called()
        read_image.assert_not_called()
        self.assertEqual(len(timeline), 1)
        self.assertEqual(timeline.frames, ())
        event = tuple(timeline.replay())[0]
        self.assertEqual(
            (event.sequence, event.operation_path, event.action),
            (1, "native_mcp", "mac_screenshot_markup"),
        )
        self.assertEqual(event.state, "transport_returned")
        _assert_timeline_redacts_all_sentinels(self, timeline)

    async def test_opt_in_masks_one_stdio_png_on_its_exact_event_and_preserves_result(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="snapshot", step_kind="readback", duration_ms=0, state="transport_returned"
        )
        returned, session_result, calls, marker_events, child_returncode = await _run_async_call(
            timeline, capture_redacted_markup_images=True
        )
        timeline.record_browser_call(
            call_kind="snapshot", step_kind="locate", duration_ms=0, state="transport_returned"
        )

        _assert_exact_stdio_call(self, returned, session_result, calls, marker_events, child_returncode)
        events = tuple(timeline.replay())
        self.assertEqual([event.sequence for event in events], [1, 2, 3])
        self.assertEqual(events[1].action, "mac_screenshot_markup")
        _assert_single_masked_frame(self, timeline, event_sequence=2)
        source_png = base64.b64decode(session_result["content"][1]["data"], validate=True)
        self.assertIn(b"RAW_SCREENSHOT_PNG_METADATA_SENTINEL", source_png)
        self.assertNotIn(b"RAW_SCREENSHOT_PNG_METADATA_SENTINEL", timeline.frames[0].png_bytes)
        self.assertNotIn(base64.b64encode(source_png).decode("ascii"), timeline.to_json())
        _assert_timeline_redacts_all_sentinels(self, timeline)


if __name__ == "__main__":
    unittest.main()
