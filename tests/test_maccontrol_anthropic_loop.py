"""Offline tests for the SDK-free, bounded Anthropic Messages loop."""

from __future__ import annotations

import asyncio
import base64
import copy
import sys
import unittest
from pathlib import Path
from typing import Any, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_computer import (
    AsyncAnthropicComputerAdapter,
    AnthropicComputerAdapter,
    DispatchResult,
)
from clients.maccontrol_anthropic_loop import (
    AnthropicLoopError,
    run_anthropic_messages_loop,
    run_anthropic_messages_loop_async,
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
        self.actions: list[str] = []
        self.token_matches: list[bool] = []
        self.latest_token: str | None = None
        self.next_token = 1
        self.keyboard_ready = False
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
        action = arguments["action"]
        self.actions.append(action)
        token_matches = action == "screenshot" or arguments.get("screenshot_id") == self.latest_token
        self.token_matches.append(token_matches)
        if self.raise_next is not None:
            error = self.raise_next
            self.raise_next = None
            raise error
        if not token_matches:
            return {"isError": True, "content": []}

        if action == "screenshot":
            self.keyboard_ready = False
        elif action == "click":
            self.keyboard_ready = True
        elif action in {"right_click", "middle_click", "drag"}:
            self.keyboard_ready = False
        token = f"test-token-{self.next_token}"
        self.next_token += 1
        self.latest_token = token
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
            "screenshot_id": token,
            "keyboard_ready": self.keyboard_ready,
            "event_posted": action not in {"screenshot", "zoom"},
            "delivered": "unknown" if action not in {"screenshot", "zoom"} else False,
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

    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        await asyncio.sleep(0)
        return self.sync_transport(name, arguments, timeout=timeout)


def _request_summary(
    request: Mapping[str, Any],
    expected_options: Mapping[str, Any],
) -> dict[str, Any]:
    messages = request["messages"]
    roles = [message.get("role") for message in messages]
    result_matches: list[bool] = []
    for index, message in enumerate(messages[:-1]):
        if message.get("role") != "assistant" or messages[index + 1].get("role") != "user":
            continue
        assistant_content = message.get("content")
        user_content = messages[index + 1].get("content")
        calls = [
            block for block in assistant_content
            if isinstance(block, Mapping)
            and block.get("type") == "tool_use"
            and block.get("toolset_name") == "computer"
        ] if isinstance(assistant_content, list) else []
        results = [
            block for block in user_content
            if isinstance(block, Mapping) and block.get("type") == "tool_result"
        ] if isinstance(user_content, list) else []
        result_matches.append(
            len(calls) == len(results)
            and all(
                result.get("tool_use_id") == call.get("id")
                and result.get("type") == "tool_result"
                and result.get("toolset_name") == "computer"
                and isinstance(result.get("content"), list)
                for call, result in zip(calls, results)
            )
        )
    return {
        "roles": roles,
        "option_keys": tuple(sorted(key for key in request if key != "messages")),
        "options_preserved": all(request.get(key) == value for key, value in expected_options.items()),
        "tool_result_matches": result_matches,
        "messages_have_content": all("content" in message for message in messages),
    }


class SequenceMessages:
    def __init__(self, *responses: Any, expected_options: Mapping[str, Any] | None = None) -> None:
        self.responses = list(responses)
        self.expected_options = dict(expected_options or {})
        self.request_summaries: list[dict[str, Any]] = []

    @property
    def call_count(self) -> int:
        return len(self.request_summaries)

    def __call__(self, request: Mapping[str, Any]) -> Mapping[str, Any]:
        self.request_summaries.append(_request_summary(request, self.expected_options))
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        return response


class AsyncSequenceMessages:
    def __init__(self, *responses: Any, expected_options: Mapping[str, Any] | None = None) -> None:
        self.responses = list(responses)
        self.expected_options = dict(expected_options or {})
        self.request_summaries: list[dict[str, Any]] = []

    @property
    def call_count(self) -> int:
        return len(self.request_summaries)

    async def __call__(self, request: Mapping[str, Any]) -> Mapping[str, Any]:
        self.request_summaries.append(_request_summary(request, self.expected_options))
        await asyncio.sleep(0)
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        return response


def _tool_use(
    tool_id: str,
    name: str = "screenshot",
    tool_input: Mapping[str, Any] | None = None,
    *,
    toolset_name: str = "computer",
) -> dict[str, Any]:
    return {
        "type": "tool_use",
        "id": tool_id,
        "name": name,
        "input": dict(tool_input or {}),
        "toolset_name": toolset_name,
    }


def _message(response_id: str, stop_reason: str, *content: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "id": response_id,
        "type": "message",
        "role": "assistant",
        "model": "offline-test-model",
        "content": list(content),
        "stop_reason": stop_reason,
        "stop_sequence": None,
        "usage": {"input_tokens": 0, "output_tokens": 0},
    }


def _initial_request() -> dict[str, Any]:
    return {
        "model": "offline-test-model",
        "max_tokens": 128,
        "system": "synthetic system instruction",
        "tools": [{"type": "computer_toolset_20260801"}],
        "messages": [{"role": "user", "content": "synthetic task"}],
    }


class FailingAdapter:
    def __init__(self, error: BaseException) -> None:
        self.error = error
        self.calls = 0
        self.invalidated = False

    def handle_response(self, response: Mapping[str, Any]) -> DispatchResult:
        self.calls += 1
        raise self.error

    def invalidate(self) -> None:
        self.invalidated = True


class AsyncFailingAdapter(FailingAdapter):
    async def handle_response(self, response: Mapping[str, Any]) -> DispatchResult:
        self.calls += 1
        raise self.error


class MismatchingAdapter:
    def __init__(self, adapter: AnthropicComputerAdapter, field: str) -> None:
        self.adapter = adapter
        self.field = field

    def handle_response(self, response: Mapping[str, Any]) -> DispatchResult:
        result = self.adapter.handle_response(response)
        provider_output = [dict(item) for item in result.provider_output]
        if self.field == "tool_use_id":
            provider_output[0][self.field] = "unmatched"
        elif self.field == "type":
            provider_output[0][self.field] = "other"
        else:
            provider_output[0][self.field] = "other"
        return DispatchResult(provider_output=provider_output, mcp_evidence=result.mcp_evidence)

    def invalidate(self) -> None:
        self.adapter.invalidate()


class AsyncMismatchingAdapter(MismatchingAdapter):
    async def handle_response(self, response: Mapping[str, Any]) -> DispatchResult:
        result = await self.adapter.handle_response(response)
        provider_output = [dict(item) for item in result.provider_output]
        provider_output[0][self.field] = "unmatched" if self.field == "tool_use_id" else "other"
        return DispatchResult(provider_output=provider_output, mcp_evidence=result.mcp_evidence)


class AnthropicMessagesLoopTests(unittest.TestCase):
    def setUp(self) -> None:
        self.transport = FakeMCPTransport()
        self.adapter = AnthropicComputerAdapter(self.transport, app="SyntheticApp", window_id=45)

    def test_screenshot_batch_continuation_and_final_response_preserve_inputs(self) -> None:
        initial = _initial_request()
        initial_before = copy.deepcopy(initial)
        final = _message("msg-final", "end_turn", {"type": "text", "text": "done"})
        callback = SequenceMessages(
            _message(
                "msg-screen",
                "tool_use",
                {"type": "text", "text": "observe"},
                _tool_use("screen-id"),
            ),
            _message(
                "msg-actions",
                "tool_use",
                {"type": "text", "text": "act"},
                _tool_use("click-id", "left_click", {"coordinate": [4, 5]}),
                _tool_use("type-id", "type", {"text": "synthetic"}),
            ),
            final,
            expected_options={key: value for key, value in initial.items() if key != "messages"},
        )

        result = run_anthropic_messages_loop(
            callback, self.adapter, initial, max_model_turns=3, max_computer_blocks=4
        )

        self.assertEqual((result.model_turns, result.computer_blocks), (3, 3))
        self.assertTrue(result.completed)
        self.assertIsNone(result.stop_reason)
        self.assertIs(result.final_response, final)
        self.assertEqual(initial, initial_before)
        self.assertEqual(self.transport.actions, ["screenshot", "click", "type"])
        self.assertEqual(self.transport.token_matches, [True, True, True])
        self.assertEqual(callback.call_count, 3)
        self.assertEqual(callback.request_summaries[0]["roles"], ["user"])
        self.assertEqual(callback.request_summaries[1]["roles"], ["user", "assistant", "user"])
        self.assertEqual(callback.request_summaries[2]["roles"], ["user", "assistant", "user", "assistant", "user"])
        self.assertTrue(all(item["options_preserved"] for item in callback.request_summaries))
        self.assertEqual(callback.request_summaries[1]["tool_result_matches"], [True])
        self.assertEqual(callback.request_summaries[2]["tool_result_matches"], [True, True])
        self.assertTrue(all(item["messages_have_content"] for item in callback.request_summaries))

    def test_non_tool_stop_with_empty_content_is_a_normal_final_response(self) -> None:
        final = _message("msg-empty", "end_turn")
        callback = SequenceMessages(final)
        result = run_anthropic_messages_loop(callback, self.adapter, _initial_request())
        self.assertTrue(result.completed)
        self.assertEqual(result.model_turns, 1)
        self.assertEqual(result.computer_blocks, 0)
        self.assertIs(result.final_response, final)
        self.assertEqual(self.transport.actions, [])

    def test_malformed_mixed_and_invalid_id_responses_fail_before_dispatch(self) -> None:
        computer = _tool_use("valid-id")
        cases = (
            ({"type": "message", "role": "assistant", "content": [], "stop_reason": "end_turn"}, AnthropicLoopError),
            ({"type": "message", "role": "assistant", "stop_reason": "tool_use"}, AnthropicLoopError),
            (_message("m", "tool_use", {"type": "tool_use", "id": "bad-shape", "toolset_name": "computer", "name": "screenshot", "input": []}), AnthropicLoopError),
            (_message("m", "tool_use", _tool_use("same"), _tool_use("same", "left_click")), AnthropicLoopError),
            (_message("m", "tool_use", _tool_use("   ")), AnthropicLoopError),
            (_message("m", "tool_use", computer, _tool_use("other", "bash", toolset_name="server")), AnthropicLoopError),
            (_message("m", "tool_use", computer, {"type": "server_tool_use", "id": "server"}), AnthropicLoopError),
            (_message("m", "tool_use", _tool_use("no-set", toolset_name="other")), AnthropicLoopError),
            (_message("m", "end_turn", _tool_use("wrong-stop")), AnthropicLoopError),
            (_message("m", "tool_use", {"type": "text", "text": "no computer tool"}), AnthropicLoopError),
            ({"type": "not_message", "role": "assistant", "content": [], "stop_reason": "end_turn"}, AnthropicLoopError),
        )
        for response, error_type in cases:
            with self.subTest(response=response):
                callback = SequenceMessages(response)
                with self.assertRaises(error_type):
                    run_anthropic_messages_loop(callback, self.adapter, _initial_request())
                self.assertEqual(callback.call_count, 1)
                self.assertEqual(self.transport.actions, [])

    def test_duplicate_tool_id_across_turns_fails_before_second_dispatch(self) -> None:
        callback = SequenceMessages(
            _message("one", "tool_use", _tool_use("reused")),
            _message("two", "tool_use", _tool_use("reused", "left_click", {"coordinate": [1, 1]})),
        )
        with self.assertRaises(AnthropicLoopError):
            run_anthropic_messages_loop(callback, self.adapter, _initial_request())
        self.assertEqual(callback.call_count, 2)
        self.assertEqual(self.transport.actions, ["screenshot"])
        self.assertIsNone(self.adapter._screenshot)

    def test_turn_and_global_block_bounds_do_not_dispatch_unreturnable_calls(self) -> None:
        turn_bound = run_anthropic_messages_loop(
            SequenceMessages(_message("turn-bound", "tool_use", _tool_use("no-dispatch"))),
            self.adapter,
            _initial_request(),
            max_model_turns=1,
        )
        self.assertFalse(turn_bound.completed)
        self.assertEqual(turn_bound.stop_reason, "max_model_turns")
        self.assertEqual((turn_bound.model_turns, turn_bound.computer_blocks), (1, 0))
        self.assertIsNone(turn_bound.final_response)
        self.assertEqual(self.transport.actions, [])

        batch_bound = run_anthropic_messages_loop(
            SequenceMessages(
                _message("batch-bound", "tool_use", _tool_use("first"), _tool_use("second", "left_click", {"coordinate": [1, 1]}))
            ),
            self.adapter,
            _initial_request(),
            max_computer_blocks=1,
        )
        self.assertFalse(batch_bound.completed)
        self.assertEqual(batch_bound.stop_reason, "max_computer_blocks")
        self.assertEqual(batch_bound.computer_blocks, 0)
        self.assertEqual(self.transport.actions, [])

        global_bound = run_anthropic_messages_loop(
            SequenceMessages(
                _message("first", "tool_use", _tool_use("returned")),
                _message("second", "tool_use", _tool_use("not-run-1"), _tool_use("not-run-2")),
            ),
            self.adapter,
            _initial_request(),
            max_model_turns=3,
            max_computer_blocks=2,
        )
        self.assertFalse(global_bound.completed)
        self.assertEqual(global_bound.stop_reason, "max_computer_blocks")
        self.assertEqual((global_bound.model_turns, global_bound.computer_blocks), (2, 1))
        self.assertEqual(self.transport.actions, ["screenshot"])

    def test_provider_error_after_input_invalidates_token_without_retry(self) -> None:
        failure = RuntimeError("provider callback failed")
        callback = SequenceMessages(
            _message("screen", "tool_use", _tool_use("screen-id")),
            _message("click", "tool_use", _tool_use("click-id", "left_click", {"coordinate": [2, 3]})),
            failure,
        )
        with self.assertRaises(RuntimeError) as caught:
            run_anthropic_messages_loop(callback, self.adapter, _initial_request())
        self.assertIs(caught.exception, failure)
        self.assertEqual(callback.call_count, 3)
        self.assertEqual(self.transport.actions, ["screenshot", "click"])
        self.assertIsNone(self.adapter._screenshot)

    def test_adapter_error_stops_and_invalidates_without_retry(self) -> None:
        failure = RuntimeError("adapter failure")
        adapter = FailingAdapter(failure)
        callback = SequenceMessages(_message("tool", "tool_use", _tool_use("call-id")))
        with self.assertRaises(RuntimeError) as caught:
            run_anthropic_messages_loop(callback, adapter, _initial_request())  # type: ignore[arg-type]
        self.assertIs(caught.exception, failure)
        self.assertEqual(callback.call_count, 1)
        self.assertEqual(adapter.calls, 1)
        self.assertTrue(adapter.invalidated)

    def test_unmatched_result_id_type_or_toolset_fails_closed(self) -> None:
        for field in ("tool_use_id", "type", "toolset_name"):
            with self.subTest(field=field):
                transport = FakeMCPTransport()
                adapter = AnthropicComputerAdapter(transport, app="SyntheticApp", window_id=45)
                bad_adapter = MismatchingAdapter(adapter, field)
                callback = SequenceMessages(_message("tool", "tool_use", _tool_use("call-id")))
                with self.assertRaises(AnthropicLoopError):
                    run_anthropic_messages_loop(callback, bad_adapter, _initial_request())  # type: ignore[arg-type]
                self.assertEqual(callback.call_count, 1)
                self.assertEqual(transport.actions, ["screenshot"])
                self.assertIsNone(adapter._screenshot)


class AsyncAnthropicMessagesLoopTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.transport = FakeMCPTransport()
        self.async_transport = AsyncFakeMCPTransport(self.transport)
        self.adapter = AsyncAnthropicComputerAdapter(
            self.async_transport, app="SyntheticApp", window_id=45
        )

    async def test_screenshot_batch_continuation_and_final_response_preserve_inputs(self) -> None:
        initial = _initial_request()
        initial_before = copy.deepcopy(initial)
        final = _message("msg-final", "end_turn", {"type": "text", "text": "done"})
        callback = AsyncSequenceMessages(
            _message("msg-screen", "tool_use", _tool_use("screen-id")),
            _message(
                "msg-actions",
                "tool_use",
                _tool_use("click-id", "left_click", {"coordinate": [4, 5]}),
                _tool_use("type-id", "type", {"text": "synthetic"}),
            ),
            final,
            expected_options={key: value for key, value in initial.items() if key != "messages"},
        )

        result = await run_anthropic_messages_loop_async(
            callback, self.adapter, initial, max_model_turns=3, max_computer_blocks=4
        )

        self.assertEqual((result.model_turns, result.computer_blocks), (3, 3))
        self.assertTrue(result.completed)
        self.assertIs(result.final_response, final)
        self.assertEqual(initial, initial_before)
        self.assertEqual(self.transport.actions, ["screenshot", "click", "type"])
        self.assertEqual(self.transport.token_matches, [True, True, True])
        self.assertEqual(callback.call_count, 3)
        self.assertEqual(callback.request_summaries[1]["roles"], ["user", "assistant", "user"])
        self.assertEqual(callback.request_summaries[2]["roles"], ["user", "assistant", "user", "assistant", "user"])
        self.assertTrue(all(item["options_preserved"] for item in callback.request_summaries))
        self.assertEqual(callback.request_summaries[1]["tool_result_matches"], [True])
        self.assertEqual(callback.request_summaries[2]["tool_result_matches"], [True, True])

    async def test_non_tool_stop_with_empty_content_is_a_normal_final_response(self) -> None:
        final = _message("msg-empty", "end_turn")
        result = await run_anthropic_messages_loop_async(
            AsyncSequenceMessages(final), self.adapter, _initial_request()
        )
        self.assertTrue(result.completed)
        self.assertEqual(result.computer_blocks, 0)
        self.assertIs(result.final_response, final)
        self.assertEqual(self.transport.actions, [])

    async def test_malformed_mixed_and_invalid_id_responses_fail_before_dispatch(self) -> None:
        computer = _tool_use("valid-id")
        cases = (
            ({"type": "message", "role": "assistant", "content": [], "stop_reason": "end_turn"}, AnthropicLoopError),
            ({"type": "message", "role": "assistant", "stop_reason": "tool_use"}, AnthropicLoopError),
            (_message("m", "tool_use", {"type": "tool_use", "id": "bad-shape", "toolset_name": "computer", "name": "screenshot", "input": []}), AnthropicLoopError),
            (_message("m", "tool_use", _tool_use("same"), _tool_use("same", "left_click")), AnthropicLoopError),
            (_message("m", "tool_use", _tool_use("   ")), AnthropicLoopError),
            (_message("m", "tool_use", computer, _tool_use("other", "bash", toolset_name="server")), AnthropicLoopError),
            (_message("m", "tool_use", computer, {"type": "server_tool_use", "id": "server"}), AnthropicLoopError),
            (_message("m", "tool_use", _tool_use("no-set", toolset_name="other")), AnthropicLoopError),
            (_message("m", "end_turn", _tool_use("wrong-stop")), AnthropicLoopError),
            (_message("m", "tool_use", {"type": "text", "text": "no computer tool"}), AnthropicLoopError),
            ({"type": "not_message", "role": "assistant", "content": [], "stop_reason": "end_turn"}, AnthropicLoopError),
        )
        for response, error_type in cases:
            with self.subTest(response=response):
                callback = AsyncSequenceMessages(response)
                with self.assertRaises(error_type):
                    await run_anthropic_messages_loop_async(callback, self.adapter, _initial_request())
                self.assertEqual(callback.call_count, 1)
                self.assertEqual(self.transport.actions, [])

    async def test_duplicate_tool_id_across_turns_fails_before_second_dispatch(self) -> None:
        callback = AsyncSequenceMessages(
            _message("one", "tool_use", _tool_use("reused")),
            _message("two", "tool_use", _tool_use("reused", "left_click", {"coordinate": [1, 1]})),
        )
        with self.assertRaises(AnthropicLoopError):
            await run_anthropic_messages_loop_async(callback, self.adapter, _initial_request())
        self.assertEqual(callback.call_count, 2)
        self.assertEqual(self.transport.actions, ["screenshot"])
        self.assertIsNone(self.adapter._screenshot)

    async def test_turn_and_global_block_bounds_do_not_dispatch_unreturnable_calls(self) -> None:
        turn_bound = await run_anthropic_messages_loop_async(
            AsyncSequenceMessages(_message("turn-bound", "tool_use", _tool_use("no-dispatch"))),
            self.adapter,
            _initial_request(),
            max_model_turns=1,
        )
        self.assertFalse(turn_bound.completed)
        self.assertEqual(turn_bound.stop_reason, "max_model_turns")
        self.assertEqual((turn_bound.model_turns, turn_bound.computer_blocks), (1, 0))
        self.assertEqual(self.transport.actions, [])

        batch_bound = await run_anthropic_messages_loop_async(
            AsyncSequenceMessages(
                _message("batch-bound", "tool_use", _tool_use("first"), _tool_use("second", "left_click", {"coordinate": [1, 1]}))
            ),
            self.adapter,
            _initial_request(),
            max_computer_blocks=1,
        )
        self.assertFalse(batch_bound.completed)
        self.assertEqual(batch_bound.stop_reason, "max_computer_blocks")
        self.assertEqual(batch_bound.computer_blocks, 0)
        self.assertEqual(self.transport.actions, [])

        global_bound = await run_anthropic_messages_loop_async(
            AsyncSequenceMessages(
                _message("first", "tool_use", _tool_use("returned")),
                _message("second", "tool_use", _tool_use("not-run-1"), _tool_use("not-run-2")),
            ),
            self.adapter,
            _initial_request(),
            max_model_turns=3,
            max_computer_blocks=2,
        )
        self.assertFalse(global_bound.completed)
        self.assertEqual(global_bound.stop_reason, "max_computer_blocks")
        self.assertEqual((global_bound.model_turns, global_bound.computer_blocks), (2, 1))
        self.assertEqual(self.transport.actions, ["screenshot"])

    async def test_provider_error_and_cancellation_after_input_invalidate_without_retry(self) -> None:
        failure = RuntimeError("provider callback failed")
        callback = AsyncSequenceMessages(
            _message("screen", "tool_use", _tool_use("screen-id")),
            _message("click", "tool_use", _tool_use("click-id", "left_click", {"coordinate": [2, 3]})),
            failure,
        )
        with self.assertRaises(RuntimeError) as caught:
            await run_anthropic_messages_loop_async(callback, self.adapter, _initial_request())
        self.assertIs(caught.exception, failure)
        self.assertEqual(callback.call_count, 3)
        self.assertEqual(self.transport.actions, ["screenshot", "click"])
        self.assertIsNone(self.adapter._screenshot)

        callback = AsyncSequenceMessages(
            _message("screen-cancel", "tool_use", _tool_use("screen-cancel-id")),
            _message("click-cancel", "tool_use", _tool_use("click-cancel-id", "left_click", {"coordinate": [2, 3]})),
            asyncio.CancelledError(),
        )
        calls_before = len(self.transport.actions)
        with self.assertRaises(asyncio.CancelledError):
            await run_anthropic_messages_loop_async(callback, self.adapter, _initial_request())
        self.assertEqual(callback.call_count, 3)
        self.assertEqual(self.transport.actions[calls_before:], ["screenshot", "click"])
        self.assertIsNone(self.adapter._screenshot)

    async def test_adapter_error_and_transport_cancellation_stop_without_retry(self) -> None:
        failure = RuntimeError("adapter failure")
        adapter = AsyncFailingAdapter(failure)
        callback = AsyncSequenceMessages(_message("tool", "tool_use", _tool_use("call-id")))
        with self.assertRaises(RuntimeError) as caught:
            await run_anthropic_messages_loop_async(callback, adapter, _initial_request())  # type: ignore[arg-type]
        self.assertIs(caught.exception, failure)
        self.assertEqual(callback.call_count, 1)
        self.assertEqual(adapter.calls, 1)
        self.assertTrue(adapter.invalidated)

        self.transport.raise_next = asyncio.CancelledError()
        callback = AsyncSequenceMessages(_message("cancel", "tool_use", _tool_use("transport-cancel")))
        calls_before = len(self.transport.actions)
        with self.assertRaises(asyncio.CancelledError):
            await run_anthropic_messages_loop_async(callback, self.adapter, _initial_request())
        self.assertEqual(callback.call_count, 1)
        self.assertEqual(self.transport.actions[calls_before:], ["screenshot"])
        self.assertIsNone(self.adapter._screenshot)

    async def test_unmatched_result_id_type_or_toolset_fails_closed(self) -> None:
        for field in ("tool_use_id", "type", "toolset_name"):
            with self.subTest(field=field):
                transport = FakeMCPTransport()
                real_adapter = AsyncAnthropicComputerAdapter(
                    AsyncFakeMCPTransport(transport), app="SyntheticApp", window_id=45
                )
                bad_adapter = AsyncMismatchingAdapter(real_adapter, field)
                callback = AsyncSequenceMessages(_message("tool", "tool_use", _tool_use("call-id")))
                with self.assertRaises(AnthropicLoopError):
                    await run_anthropic_messages_loop_async(
                        callback, bad_adapter, _initial_request()  # type: ignore[arg-type]
                    )
                self.assertEqual(callback.call_count, 1)
                self.assertEqual(transport.actions, ["screenshot"])
                self.assertIsNone(real_adapter._screenshot)


if __name__ == "__main__":
    unittest.main()
