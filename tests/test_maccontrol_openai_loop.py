"""Offline tests for the SDK-free, bounded OpenAI Responses loop."""

from __future__ import annotations

import asyncio
import base64
import sys
import unittest
from pathlib import Path
from typing import Any, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_computer import (
    AsyncOpenAIComputerAdapter,
    OpenAIComputerAdapter,
    UnsupportedActionError,
)
from clients.maccontrol_openai_loop import (
    ResponsesLoopError,
    run_openai_responses_loop,
    run_openai_responses_loop_async,
)


def _synthetic_jpeg(width: int = 64, height: int = 48) -> bytes:
    frame = (
        b"\xff\xc0\x00\x11\x08"
        + height.to_bytes(2, "big")
        + width.to_bytes(2, "big")
        + b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00"
    )
    return b"\xff\xd8" + frame + b"\xff\xd9"


class FakeMCPTransport:
    """In-memory MCP fake; it never observes a desktop or sends input."""

    def __init__(self) -> None:
        self.calls: list[dict[str, Any]] = []
        self.latest_screenshot_id: str | None = None
        self.next_id = 1
        self.raise_next: BaseException | None = None
        self.jpeg = base64.b64encode(_synthetic_jpeg()).decode("ascii")

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        assert name == "mac_computer_use"
        args = dict(arguments)
        self.calls.append(args)
        if self.raise_next is not None:
            error = self.raise_next
            self.raise_next = None
            raise error

        action = args["action"]
        if action != "screenshot":
            assert args.get("screenshot_id") == self.latest_screenshot_id
        screenshot_id = f"fake-{self.next_id}"
        self.next_id += 1
        self.latest_screenshot_id = screenshot_id
        metadata = {
            "action": action,
            "app": "SyntheticApp",
            "bundle_id": "test.synthetic.app",
            "pid": 123,
            "window_id": 45,
            "background": True,
            "mode": "background_window",
            "full_resolution": False,
            "coordinate_space": "image_pixels_top_left",
            "width": 64,
            "height": 48,
            "image_width": 64,
            "image_height": 48,
            "screenshot_id": screenshot_id,
            "keyboard_ready": action == "click",
            "event_posted": action != "screenshot",
            "delivered": "unknown" if action != "screenshot" else False,
            "verified": False,
            "foreground_changed": False,
        }
        return {
            "isError": False,
            "structuredContent": metadata,
            "content": [{
                "type": "image",
                "mimeType": "image/jpeg",
                "data": self.jpeg,
            }],
        }


class AsyncFakeMCPTransport:
    def __init__(self, sync_transport: FakeMCPTransport) -> None:
        self.sync_transport = sync_transport
        self.calls: list[dict[str, Any]] = []

    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        args = dict(arguments)
        self.calls.append(args)
        await asyncio.sleep(0)
        return self.sync_transport(name, arguments, timeout=timeout)


class SequenceResponses:
    def __init__(self, *responses: Mapping[str, Any]) -> None:
        self.responses = list(responses)
        self.requests: list[dict[str, Any]] = []

    def __call__(self, request: Mapping[str, Any]) -> Mapping[str, Any]:
        self.requests.append(dict(request))
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        return response


class AsyncSequenceResponses:
    def __init__(self, *responses: Mapping[str, Any]) -> None:
        self.responses = list(responses)
        self.requests: list[dict[str, Any]] = []

    async def __call__(self, request: Mapping[str, Any]) -> Mapping[str, Any]:
        self.requests.append(dict(request))
        await asyncio.sleep(0)
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        return response


def _computer_call(call_id: str, action: Mapping[str, Any] | None = None) -> dict[str, Any]:
    return {
        "type": "computer_call",
        "call_id": call_id,
        "status": "completed",
        "pending_safety_checks": [],
        "actions": [dict(action or {"type": "screenshot"})],
    }


def _response(response_id: str, *items: Mapping[str, Any]) -> dict[str, Any]:
    return {"id": response_id, "status": "completed", "output": list(items)}


def _initial_request() -> dict[str, Any]:
    return {
        "model": "offline-test-model",
        "tools": [{"type": "computer", "display_width": 64, "display_height": 48}],
        "instructions": "synthetic instructions",
        "conversation": "caller-conversation",
        "input": "synthetic task",
    }


class OpenAIResponsesLoopTests(unittest.TestCase):
    def setUp(self) -> None:
        self.transport = FakeMCPTransport()
        self.adapter = OpenAIComputerAdapter(self.transport, app="SyntheticApp", window_id=45)

    def test_initial_request_and_empty_output_final_response(self) -> None:
        initial = _initial_request()
        final = _response("resp-final", {"type": "message", "content": []})
        callback = SequenceResponses(final)

        result = run_openai_responses_loop(callback, self.adapter, initial)

        self.assertEqual(callback.requests, [initial])
        self.assertTrue(result.completed)
        self.assertIsNone(result.stop_reason)
        self.assertEqual((result.model_turns, result.computer_calls), (1, 0))
        self.assertIs(result.final_response, final)
        self.assertEqual(self.transport.calls, [])

        empty = _response("resp-empty")
        empty_result = run_openai_responses_loop(
            SequenceResponses(empty), self.adapter, {"model": "offline", "input": "task"}
        )
        self.assertTrue(empty_result.completed)
        self.assertEqual(empty_result.final_response["output"], [])

    def test_screenshot_action_final_and_response_call_id_matching(self) -> None:
        screenshot = _computer_call("provider-screen-id")
        click = _computer_call(
            "provider-click-id",
            {"type": "click", "button": "left", "x": 5, "y": 7},
        )
        final = _response("resp-final", {"type": "message", "content": []})
        callback = SequenceResponses(
            _response("resp-screen", screenshot),
            _response("resp-click", click),
            final,
        )

        result = run_openai_responses_loop(
            callback,
            self.adapter,
            _initial_request(),
            max_model_turns=3,
            max_computer_calls=2,
        )

        self.assertEqual((result.model_turns, result.computer_calls), (3, 2))
        self.assertTrue(result.completed)
        self.assertIs(result.final_response, final)
        self.assertEqual([item["action"] for item in self.transport.calls], ["screenshot", "click"])
        self.assertEqual(self.transport.calls[1]["screenshot_id"], "fake-1")
        self.assertEqual(callback.requests[0], _initial_request())
        for request, response_id, call_id in zip(
            callback.requests[1:],
            ("resp-screen", "resp-click"),
            ("provider-screen-id", "provider-click-id"),
        ):
            self.assertEqual(request["previous_response_id"], response_id)
            self.assertNotIn("conversation", request)
            self.assertEqual(request["model"], "offline-test-model")
            self.assertEqual(request["tools"], _initial_request()["tools"])
            self.assertEqual(request["instructions"], "synthetic instructions")
            self.assertEqual(len(request["input"]), 1)
            self.assertEqual(request["input"][0]["type"], "computer_call_output")
            self.assertEqual(request["input"][0]["call_id"], call_id)

    def test_malformed_missing_id_multiple_and_unsupported_calls_fail_before_dispatch(self) -> None:
        cases = (
            ({"id": "resp-no-output", "status": "completed"}, ResponsesLoopError),
            ({"status": "completed", "output": [_computer_call("call")]}, ResponsesLoopError),
            (_response("resp-no-output-array", {"type": "message"}) | {"output": None}, ResponsesLoopError),
            (_response("resp-multiple", _computer_call("one"), _computer_call("two")), ResponsesLoopError),
            (_response("resp-unsupported", _computer_call("one"), {"type": "function_call"}), ResponsesLoopError),
            (_response("resp-mcp-tools", {"type": "mcp_list_tools"}), ResponsesLoopError),
        )
        for response, error_type in cases:
            with self.subTest(response=response):
                with self.assertRaises(error_type):
                    run_openai_responses_loop(
                        SequenceResponses(response), self.adapter, {"model": "offline", "input": "task"}
                    )
                self.assertEqual(self.transport.calls, [])

    def test_turn_and_call_bounds_stop_without_unreturned_computer_action(self) -> None:
        turn_bound = run_openai_responses_loop(
            SequenceResponses(_response("resp-turn-bound", _computer_call("not-dispatched"))),
            self.adapter,
            {"model": "offline", "input": "task"},
            max_model_turns=1,
        )
        self.assertFalse(turn_bound.completed)
        self.assertEqual(turn_bound.stop_reason, "max_model_turns")
        self.assertEqual((turn_bound.model_turns, turn_bound.computer_calls), (1, 0))
        self.assertIsNone(turn_bound.final_response)
        self.assertEqual(self.transport.calls, [])

        callback = SequenceResponses(
            _response("resp-first", _computer_call("returned-to-model")),
            _response("resp-second", _computer_call("not-dispatched")),
        )
        call_bound = run_openai_responses_loop(
            callback,
            self.adapter,
            {"model": "offline", "input": "task"},
            max_model_turns=3,
            max_computer_calls=1,
        )
        self.assertFalse(call_bound.completed)
        self.assertEqual(call_bound.stop_reason, "max_computer_calls")
        self.assertEqual((call_bound.model_turns, call_bound.computer_calls), (2, 1))
        self.assertEqual([call["action"] for call in self.transport.calls], ["screenshot"])

    def test_provider_error_after_computer_call_invalidates_token_and_is_not_retried(self) -> None:
        failure = RuntimeError("provider callback failed")
        callback = SequenceResponses(
            _response("resp-screen", _computer_call("screen")),
            _response(
                "resp-click",
                _computer_call("click", {"type": "click", "button": "left", "x": 5, "y": 7}),
            ),
            failure,
        )

        with self.assertRaises(RuntimeError) as caught:
            run_openai_responses_loop(
                callback, self.adapter, {"model": "offline", "input": "task"}
            )

        self.assertIs(caught.exception, failure)
        self.assertEqual(len(callback.requests), 3)
        self.assertEqual([call["action"] for call in self.transport.calls], ["screenshot", "click"])
        self.assertIsNone(self.adapter._screenshot)

    def test_adapter_error_stops_without_a_second_provider_request(self) -> None:
        invalid_call = _computer_call("unsafe", {"type": "not-supported"})
        callback = SequenceResponses(_response("resp-invalid", invalid_call))

        with self.assertRaises(UnsupportedActionError):
            run_openai_responses_loop(callback, self.adapter, {"model": "offline", "input": "task"})

        self.assertEqual(len(callback.requests), 1)
        self.assertEqual(self.transport.calls, [])

    def test_invalid_initial_conversation_combination_is_rejected_before_callback(self) -> None:
        callback = SequenceResponses(_response("unused"))
        with self.assertRaises(ValueError):
            run_openai_responses_loop(
                callback,
                self.adapter,
                {"model": "offline", "conversation": "conversation", "previous_response_id": "previous"},
            )
        self.assertEqual(callback.requests, [])


class AsyncOpenAIResponsesLoopTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.sync_transport = FakeMCPTransport()
        self.transport = AsyncFakeMCPTransport(self.sync_transport)
        self.adapter = AsyncOpenAIComputerAdapter(self.transport, app="SyntheticApp", window_id=45)

    async def test_initial_request_and_empty_output_final_response(self) -> None:
        initial = _initial_request()
        final = _response("resp-final", {"type": "message", "content": []})
        callback = AsyncSequenceResponses(final)

        result = await run_openai_responses_loop_async(callback, self.adapter, initial)

        self.assertEqual(callback.requests, [initial])
        self.assertTrue(result.completed)
        self.assertEqual((result.model_turns, result.computer_calls), (1, 0))
        self.assertIs(result.final_response, final)
        self.assertEqual(self.transport.calls, [])

        empty = _response("resp-empty")
        empty_result = await run_openai_responses_loop_async(
            AsyncSequenceResponses(empty), self.adapter, {"model": "offline", "input": "task"}
        )
        self.assertTrue(empty_result.completed)
        self.assertEqual(empty_result.final_response["output"], [])

    async def test_screenshot_action_final_and_response_call_id_matching(self) -> None:
        screenshot = _computer_call("provider-screen-id")
        click = _computer_call("provider-click-id", {"type": "click", "button": "left", "x": 5, "y": 7})
        final = _response("resp-final", {"type": "message", "content": []})
        callback = AsyncSequenceResponses(
            _response("resp-screen", screenshot),
            _response("resp-click", click),
            final,
        )

        result = await run_openai_responses_loop_async(
            callback,
            self.adapter,
            _initial_request(),
            max_model_turns=3,
            max_computer_calls=2,
        )

        self.assertEqual((result.model_turns, result.computer_calls), (3, 2))
        self.assertTrue(result.completed)
        self.assertIs(result.final_response, final)
        self.assertEqual([item["action"] for item in self.transport.calls], ["screenshot", "click"])
        self.assertEqual(self.transport.calls[1]["screenshot_id"], "fake-1")
        for request, response_id, call_id in zip(
            callback.requests[1:],
            ("resp-screen", "resp-click"),
            ("provider-screen-id", "provider-click-id"),
        ):
            self.assertEqual(request["previous_response_id"], response_id)
            self.assertNotIn("conversation", request)
            self.assertEqual(request["model"], "offline-test-model")
            self.assertEqual(request["tools"], _initial_request()["tools"])
            self.assertEqual(request["instructions"], "synthetic instructions")
            self.assertEqual(request["input"][0]["type"], "computer_call_output")
            self.assertEqual(request["input"][0]["call_id"], call_id)

    async def test_malformed_missing_id_multiple_and_unsupported_calls_fail_before_dispatch(self) -> None:
        cases = (
            ({"id": "resp-no-output", "status": "completed"}, ResponsesLoopError),
            ({"status": "completed", "output": [_computer_call("call")]}, ResponsesLoopError),
            (_response("resp-no-output-array", {"type": "message"}) | {"output": None}, ResponsesLoopError),
            (_response("resp-multiple", _computer_call("one"), _computer_call("two")), ResponsesLoopError),
            (_response("resp-unsupported", _computer_call("one"), {"type": "function_call"}), ResponsesLoopError),
            (_response("resp-mcp-tools", {"type": "mcp_list_tools"}), ResponsesLoopError),
        )
        for response, error_type in cases:
            with self.subTest(response=response):
                with self.assertRaises(error_type):
                    await run_openai_responses_loop_async(
                        AsyncSequenceResponses(response), self.adapter, {"model": "offline", "input": "task"}
                    )
                self.assertEqual(self.transport.calls, [])

    async def test_turn_and_call_bounds_stop_without_unreturned_computer_action(self) -> None:
        turn_bound = await run_openai_responses_loop_async(
            AsyncSequenceResponses(_response("resp-turn-bound", _computer_call("not-dispatched"))),
            self.adapter,
            {"model": "offline", "input": "task"},
            max_model_turns=1,
        )
        self.assertFalse(turn_bound.completed)
        self.assertEqual(turn_bound.stop_reason, "max_model_turns")
        self.assertEqual((turn_bound.model_turns, turn_bound.computer_calls), (1, 0))
        self.assertIsNone(turn_bound.final_response)
        self.assertEqual(self.transport.calls, [])

        callback = AsyncSequenceResponses(
            _response("resp-first", _computer_call("returned-to-model")),
            _response("resp-second", _computer_call("not-dispatched")),
        )
        call_bound = await run_openai_responses_loop_async(
            callback,
            self.adapter,
            {"model": "offline", "input": "task"},
            max_model_turns=3,
            max_computer_calls=1,
        )
        self.assertFalse(call_bound.completed)
        self.assertEqual(call_bound.stop_reason, "max_computer_calls")
        self.assertEqual((call_bound.model_turns, call_bound.computer_calls), (2, 1))
        self.assertEqual([call["action"] for call in self.transport.calls], ["screenshot"])

    async def test_provider_error_and_cancellation_invalidate_token_without_retry(self) -> None:
        failure = RuntimeError("provider callback failed")
        callback = AsyncSequenceResponses(
            _response("resp-screen", _computer_call("screen")),
            _response(
                "resp-click",
                _computer_call("click", {"type": "click", "button": "left", "x": 5, "y": 7}),
            ),
            failure,
        )
        with self.assertRaises(RuntimeError) as caught:
            await run_openai_responses_loop_async(callback, self.adapter, {"model": "offline", "input": "task"})
        self.assertIs(caught.exception, failure)
        self.assertEqual(len(callback.requests), 3)
        self.assertEqual([call["action"] for call in self.transport.calls], ["screenshot", "click"])
        self.assertIsNone(self.adapter._screenshot)

        callback = AsyncSequenceResponses(
            _response("resp-screen-cancel", _computer_call("screen-cancel")), asyncio.CancelledError()
        )
        calls_before_cancel = len(self.transport.calls)
        with self.assertRaises(asyncio.CancelledError):
            await run_openai_responses_loop_async(callback, self.adapter, {"model": "offline", "input": "task"})
        self.assertEqual(len(callback.requests), 2)
        self.assertEqual(
            [call["action"] for call in self.transport.calls[calls_before_cancel:]],
            ["screenshot"],
        )
        self.assertIsNone(self.adapter._screenshot)

    async def test_adapter_error_and_transport_cancellation_stop_without_retry(self) -> None:
        invalid_call = _computer_call("unsafe", {"type": "not-supported"})
        callback = AsyncSequenceResponses(_response("resp-invalid", invalid_call))
        with self.assertRaises(UnsupportedActionError):
            await run_openai_responses_loop_async(callback, self.adapter, {"model": "offline", "input": "task"})
        self.assertEqual(len(callback.requests), 1)
        self.assertEqual(self.transport.calls, [])

        callback = AsyncSequenceResponses(_response("resp-cancelled", _computer_call("cancelled")))
        self.sync_transport.raise_next = asyncio.CancelledError()
        with self.assertRaises(asyncio.CancelledError):
            await run_openai_responses_loop_async(callback, self.adapter, {"model": "offline", "input": "task"})
        self.assertEqual(len(callback.requests), 1)
        self.assertEqual(len(self.transport.calls), 1)


if __name__ == "__main__":
    unittest.main()
