"""Offline provider-loop integration through the real local MCP stdio sessions."""

from __future__ import annotations

import asyncio
import sys
import tempfile
import unittest
from collections.abc import Mapping
from pathlib import Path
from typing import Any
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_anthropic_loop import run_anthropic_messages_loop_async
from clients.maccontrol_computer import (
    ANTHROPIC_TOOLSET,
    AnthropicComputerAdapter,
    AsyncOpenAIComputerAdapter,
    AsyncAnthropicComputerAdapter,
    OpenAIComputerAdapter,
)
from clients.maccontrol_mcp_session import (
    AsyncMacControlMCPSession,
    MacControlMCPSession,
)
from clients.maccontrol_openai_loop import run_openai_responses_loop


FAKE_SERVER = Path(__file__).with_name("fixtures") / "fake_mcp_stdio_server.py"
APP_NAME = "SyntheticApp"
WINDOW_ID = 45
TARGET_PID = 123
SCREENSHOT_ID = "synthetic-screen-1"
COMPUTER_TOOL = "mac_computer_use"


def _argv(marker: str) -> list[str]:
    return [
        sys.executable,
        str(FAKE_SERVER),
        "--mode",
        "computer_use_e2e",
        "--marker",
        marker,
    ]


def _adapter_argv(marker: str, scenario: str) -> list[str]:
    return [
        sys.executable,
        str(FAKE_SERVER),
        "--mode",
        "computer_adapter_e2e",
        "--scenario",
        scenario,
        "--marker",
        marker,
    ]


def _record_sync_exchange(calls: list[tuple[str, dict[str, Any]]], methods: list[str]):
    original_exchange = MacControlMCPSession._exchange

    def observe(
        session: MacControlMCPSession,
        method: str,
        params: Mapping[str, Any],
        timeout: float,
    ) -> dict[str, Any]:
        methods.append(method)
        if method == "tools/call":
            arguments = params.get("arguments")
            calls.append((params.get("name", ""), dict(arguments) if isinstance(arguments, Mapping) else {}))
        return original_exchange(session, method, params, timeout)

    return observe


def _record_async_exchange(calls: list[tuple[str, dict[str, Any]]], methods: list[str]):
    original_exchange = AsyncMacControlMCPSession._exchange

    async def observe(
        session: AsyncMacControlMCPSession,
        method: str,
        params: Mapping[str, Any],
        timeout: float,
    ) -> dict[str, Any]:
        methods.append(method)
        if method == "tools/call":
            arguments = params.get("arguments")
            calls.append((params.get("name", ""), dict(arguments) if isinstance(arguments, Mapping) else {}))
        return await original_exchange(session, method, params, timeout)

    return observe


def _call_summary(params: Mapping[str, Any]) -> tuple[Any, ...]:
    """Keep only safe dispatch assertions; never retain arguments or image data."""
    arguments = params.get("arguments")
    if not isinstance(arguments, Mapping):
        return ("invalid", params.get("name") == COMPUTER_TOOL, False, False, False, False, False)

    action_value = arguments.get("action")
    action = action_value if action_value in {"screenshot", "click"} else "unexpected"
    if action == "screenshot":
        expected_keys = {"app", "background", "full_resolution", "window_id", "action"}
        target_matches = (
            arguments.get("app") == APP_NAME
            and arguments.get("window_id") == WINDOW_ID
            and "pid" not in arguments
        )
        token_matches = "screenshot_id" not in arguments
        coordinates_match = "x" not in arguments and "y" not in arguments
    elif action == "click":
        expected_keys = {
            "app", "background", "full_resolution", "window_id", "pid",
            "action", "screenshot_id", "x", "y",
        }
        target_matches = (
            arguments.get("app") == APP_NAME
            and arguments.get("window_id") == WINDOW_ID
            and arguments.get("pid") == TARGET_PID
        )
        token_matches = arguments.get("screenshot_id") == SCREENSHOT_ID
        coordinates_match = arguments.get("x") == 5 and arguments.get("y") == 7
    else:
        expected_keys = set()
        target_matches = False
        token_matches = False
        coordinates_match = False

    return (
        action,
        params.get("name") == COMPUTER_TOOL,
        set(arguments) == expected_keys,
        target_matches,
        arguments.get("background") is True,
        arguments.get("full_resolution") is False,
        token_matches,
        coordinates_match,
    )


class _ResponseSequence:
    def __init__(self, *responses: Mapping[str, Any]) -> None:
        self._responses = list(responses)

    def __call__(self, _request: Mapping[str, Any]) -> Mapping[str, Any]:
        return self._responses.pop(0)


class _AsyncMessageSequence:
    def __init__(self, *responses: Mapping[str, Any]) -> None:
        self._responses = list(responses)

    async def __call__(self, _request: Mapping[str, Any]) -> Mapping[str, Any]:
        await asyncio.sleep(0)
        return self._responses.pop(0)


def _openai_computer_call(call_id: str, action: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "type": "computer_call",
        "call_id": call_id,
        "status": "completed",
        "pending_safety_checks": [],
        "actions": [dict(action)],
    }


def _openai_response(response_id: str, *output: Mapping[str, Any]) -> dict[str, Any]:
    return {"id": response_id, "status": "completed", "output": list(output)}


def _anthropic_tool_use(tool_id: str, name: str, tool_input: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "type": "tool_use",
        "id": tool_id,
        "name": name,
        "input": dict(tool_input),
        "toolset_name": "computer",
    }


def _anthropic_message(message_id: str, stop_reason: str, *content: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "id": message_id,
        "type": "message",
        "role": "assistant",
        "model": "offline-test-model",
        "content": list(content),
        "stop_reason": stop_reason,
        "stop_sequence": None,
        "usage": {"input_tokens": 0, "output_tokens": 0},
    }


def _events(marker: str) -> list[str]:
    return Path(marker).read_text(encoding="utf-8").splitlines()


class SyncProviderTransportIntegrationTests(unittest.TestCase):
    def test_openai_loop_uses_local_stdio_session_and_reaps_child(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            exchange_methods: list[str] = []
            call_summaries: list[tuple[Any, ...]] = []
            original_exchange = MacControlMCPSession._exchange

            def track_exchange(
                session: MacControlMCPSession,
                method: str,
                params: Mapping[str, Any],
                timeout: float,
            ) -> dict[str, Any]:
                exchange_methods.append(method)
                if method == "tools/call":
                    call_summaries.append(_call_summary(params))
                return original_exchange(session, method, params, timeout)

            child = None
            with mock.patch.object(MacControlMCPSession, "_exchange", track_exchange):
                session = MacControlMCPSession(
                    _argv(marker), startup_timeout=2.0, operation_timeout=2.0, close_timeout=2.0
                )
                child = session._process
                try:
                    adapter = OpenAIComputerAdapter(
                        session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0
                    )
                    responses = _ResponseSequence(
                        _openai_response(
                            "response-screen",
                            _openai_computer_call("call-screen", {"type": "screenshot"}),
                        ),
                        _openai_response(
                            "response-click",
                            _openai_computer_call(
                                "call-click",
                                {"type": "click", "button": "left", "x": 5, "y": 7},
                            ),
                        ),
                        _openai_response("response-final"),
                    )
                    result = run_openai_responses_loop(
                        responses,
                        adapter,
                        {"model": "offline-test-model", "input": "synthetic task"},
                    )
                finally:
                    session.close()

            self.assertIsNotNone(child)
            self.assertEqual(child.poll(), 0)
            self.assertTrue(result.completed)
            self.assertEqual((result.model_turns, result.computer_calls), (3, 2))
            self.assertEqual(exchange_methods, ["initialize", "tools/call", "tools/call"])
            self.assertEqual(call_summaries, [
                ("screenshot", True, True, True, True, True, True, True),
                ("click", True, True, True, True, True, True, True),
            ])
            self.assertEqual(_events(marker), [
                "initialize",
                "notifications/initialized",
                "tools/call",
                "tools/call",
                "eof",
            ])


class AsyncProviderTransportIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_anthropic_loop_uses_local_async_stdio_session_and_reaps_child(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            exchange_methods: list[str] = []
            call_summaries: list[tuple[Any, ...]] = []
            original_exchange = AsyncMacControlMCPSession._exchange

            async def track_exchange(
                session: AsyncMacControlMCPSession,
                method: str,
                params: Mapping[str, Any],
                timeout: float,
            ) -> dict[str, Any]:
                exchange_methods.append(method)
                if method == "tools/call":
                    call_summaries.append(_call_summary(params))
                return await original_exchange(session, method, params, timeout)

            session = AsyncMacControlMCPSession(
                _argv(marker), startup_timeout=2.0, operation_timeout=2.0, close_timeout=2.0
            )
            child = None
            with mock.patch.object(AsyncMacControlMCPSession, "_exchange", track_exchange):
                try:
                    async with session:
                        child = session._process
                        adapter = AsyncAnthropicComputerAdapter(
                            session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0
                        )
                        messages = _AsyncMessageSequence(
                            _anthropic_message(
                                "message-screen",
                                "tool_use",
                                _anthropic_tool_use("tool-screen", "screenshot", {}),
                            ),
                            _anthropic_message(
                                "message-click",
                                "tool_use",
                                _anthropic_tool_use(
                                    "tool-click", "left_click", {"coordinate": [5, 7]}
                                ),
                            ),
                            _anthropic_message("message-final", "end_turn"),
                        )
                        result = await run_anthropic_messages_loop_async(
                            messages,
                            adapter,
                            {
                                "model": "offline-test-model",
                                "max_tokens": 128,
                                "tools": [{"type": ANTHROPIC_TOOLSET}],
                                "messages": [{"role": "user", "content": "synthetic task"}],
                            },
                        )
                finally:
                    await session.close()

            self.assertIsNotNone(child)
            self.assertEqual(await child.wait(), 0)
            self.assertTrue(result.completed)
            self.assertEqual((result.model_turns, result.computer_blocks), (3, 2))
            self.assertEqual(exchange_methods, ["initialize", "tools/call", "tools/call"])
            self.assertEqual(call_summaries, [
                ("screenshot", True, True, True, True, True, True, True),
                ("click", True, True, True, True, True, True, True),
            ])
            self.assertEqual(_events(marker), [
                "initialize",
                "notifications/initialized",
                "tools/call",
                "tools/call",
                "eof",
            ])


class DirectAdapterStdioIntegrationTests(unittest.TestCase):
    def test_sync_anthropic_adapter_uses_local_stdio_session_and_advances_one_use_tokens(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            methods: list[str] = []
            calls: list[tuple[str, dict[str, Any]]] = []
            child = None
            with mock.patch.object(MacControlMCPSession, "_exchange", _record_sync_exchange(calls, methods)):
                session = MacControlMCPSession(
                    _adapter_argv(marker, "click_sequence"),
                    startup_timeout=2.0, operation_timeout=2.0, close_timeout=2.0,
                )
                child = session._process
                try:
                    adapter = AnthropicComputerAdapter(session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0)
                    screenshot = adapter.handle_response(_anthropic_message(
                        "anthropic-screen", "tool_use",
                        _anthropic_tool_use("anthropic-tool-screen", "screenshot", {}),
                    ))
                    first_click = adapter.handle_response(_anthropic_message(
                        "anthropic-click-1", "tool_use",
                        _anthropic_tool_use("anthropic-tool-click-1", "left_click", {"coordinate": [5, 7]}),
                    ))
                    second_click = adapter.handle_response(_anthropic_message(
                        "anthropic-click-2", "tool_use",
                        _anthropic_tool_use("anthropic-tool-click-2", "left_click", {"coordinate": [8, 9]}),
                    ))
                finally:
                    session.close()

            self.assertIsNotNone(child)
            self.assertEqual(child.poll(), 0)
            self.assertEqual((screenshot.provider_output[0]["tool_use_id"],
                              first_click.provider_output[0]["tool_use_id"],
                              second_click.provider_output[0]["tool_use_id"]),
                             ("anthropic-tool-screen", "anthropic-tool-click-1", "anthropic-tool-click-2"))
            self.assertEqual(methods, ["initialize", "tools/call", "tools/call", "tools/call"])
            self.assertEqual(calls, [
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "action": "screenshot",
                }),
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "pid": TARGET_PID, "action": "click",
                    "screenshot_id": "synthetic-screen-1", "x": 5, "y": 7,
                }),
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "pid": TARGET_PID, "action": "click",
                    "screenshot_id": "synthetic-screen-2", "x": 8, "y": 9,
                }),
            ])
            self.assertEqual(_events(marker), [
                "initialize", "notifications/initialized", "tools/call", "tools/call", "tools/call", "eof",
            ])

    def test_sync_anthropic_down_move_up_dispatches_one_ordered_drag_only_on_up(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            methods: list[str] = []
            calls: list[tuple[str, dict[str, Any]]] = []
            child = None
            with mock.patch.object(MacControlMCPSession, "_exchange", _record_sync_exchange(calls, methods)):
                session = MacControlMCPSession(
                    _adapter_argv(marker, "anthropic_gesture"),
                    startup_timeout=2.0, operation_timeout=2.0, close_timeout=2.0,
                )
                child = session._process
                try:
                    adapter = AnthropicComputerAdapter(session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0)
                    adapter.handle_response(_anthropic_message(
                        "gesture-screen", "tool_use",
                        _anthropic_tool_use("gesture-tool-screen", "screenshot", {}),
                    ))
                    adapter.handle_response(_anthropic_message(
                        "gesture-cursor", "tool_use",
                        _anthropic_tool_use("gesture-tool-cursor", "mouse_move", {"coordinate": [10, 12]}),
                    ))
                    self.assertEqual(len(calls), 2)
                    self.assertEqual(_events(marker).count("tools/call"), 2)

                    adapter.handle_response(_anthropic_message(
                        "gesture-down", "tool_use",
                        _anthropic_tool_use("gesture-tool-down", "left_mouse_down", {}),
                    ))
                    self.assertEqual(len(calls), 2)
                    self.assertEqual(_events(marker).count("tools/call"), 2)
                    adapter.handle_response(_anthropic_message(
                        "gesture-waypoint-1", "tool_use",
                        _anthropic_tool_use("gesture-tool-waypoint-1", "mouse_move", {"coordinate": [20, 22]}),
                    ))
                    self.assertEqual(len(calls), 2)
                    self.assertEqual(_events(marker).count("tools/call"), 2)
                    adapter.handle_response(_anthropic_message(
                        "gesture-waypoint-2", "tool_use",
                        _anthropic_tool_use("gesture-tool-waypoint-2", "mouse_move", {"coordinate": [30, 32]}),
                    ))
                    self.assertEqual(len(calls), 2)
                    self.assertEqual(_events(marker).count("tools/call"), 2)
                    adapter.handle_response(_anthropic_message(
                        "gesture-waypoint-3", "tool_use",
                        _anthropic_tool_use("gesture-tool-waypoint-3", "mouse_move", {"coordinate": [40, 42]}),
                    ))
                    self.assertEqual(len(calls), 2)
                    self.assertEqual(_events(marker).count("tools/call"), 2)

                    up = adapter.handle_response(_anthropic_message(
                        "gesture-up", "tool_use",
                        _anthropic_tool_use("gesture-tool-up", "left_mouse_up", {}),
                    ))
                    self.assertEqual(len(calls), 3)
                    self.assertEqual(_events(marker).count("tools/call"), 3)
                    self.assertEqual(up.mcp_evidence.get("action"), "drag")
                    self.assertIs(up.mcp_evidence.get("event_posted"), True)
                    self.assertEqual(up.mcp_evidence.get("delivered"), "unknown")
                    self.assertIs(up.mcp_evidence.get("verified"), False)
                    self.assertIs(up.mcp_evidence.get("foreground_changed"), False)
                    self.assertEqual(calls[-1], (COMPUTER_TOOL, {
                        "app": APP_NAME, "background": True, "full_resolution": False,
                        "window_id": WINDOW_ID, "pid": TARGET_PID, "action": "drag",
                        "screenshot_id": "synthetic-screen-2", "x": 10, "y": 12,
                        "to_x": 40, "to_y": 42,
                        "path": [{"x": 20, "y": 22}, {"x": 30, "y": 32}],
                    }))

                    final_click = adapter.handle_response(_anthropic_message(
                        "gesture-final-click", "tool_use",
                        _anthropic_tool_use("gesture-tool-final-click", "left_click", {"coordinate": [40, 42]}),
                    ))
                finally:
                    session.close()

            self.assertIsNotNone(child)
            self.assertEqual(child.poll(), 0)
            self.assertEqual(methods, ["initialize", "tools/call", "tools/call", "tools/call", "tools/call"])
            self.assertEqual(calls, [
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "action": "screenshot",
                }),
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "pid": TARGET_PID, "action": "move",
                    "screenshot_id": "synthetic-screen-1", "x": 10, "y": 12,
                }),
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "pid": TARGET_PID, "action": "drag",
                    "screenshot_id": "synthetic-screen-2", "x": 10, "y": 12,
                    "to_x": 40, "to_y": 42,
                    "path": [{"x": 20, "y": 22}, {"x": 30, "y": 32}],
                }),
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "pid": TARGET_PID, "action": "click",
                    "screenshot_id": "synthetic-screen-3", "x": 40, "y": 42,
                }),
            ])
            self.assertEqual(final_click.provider_output[0]["tool_use_id"], "gesture-tool-final-click")
            self.assertEqual(_events(marker), [
                "initialize", "notifications/initialized", "tools/call", "tools/call", "tools/call", "tools/call", "eof",
            ])


class AsyncDirectAdapterStdioIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_openai_adapter_uses_local_stdio_session_and_advances_one_use_tokens(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            methods: list[str] = []
            calls: list[tuple[str, dict[str, Any]]] = []
            session = AsyncMacControlMCPSession(
                _adapter_argv(marker, "click_sequence"),
                startup_timeout=2.0, operation_timeout=2.0, close_timeout=2.0,
            )
            child = None
            with mock.patch.object(AsyncMacControlMCPSession, "_exchange", _record_async_exchange(calls, methods)):
                try:
                    async with session:
                        child = session._process
                        adapter = AsyncOpenAIComputerAdapter(
                            session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0
                        )
                        screenshot = await adapter.handle_call(
                            _openai_computer_call("async-openai-screen", {"type": "screenshot"}))
                        first_click = await adapter.handle_call(
                            _openai_computer_call("async-openai-click-1", {
                                "type": "click", "button": "left", "x": 5, "y": 7,
                            }))
                        second_click = await adapter.handle_call(
                            _openai_computer_call("async-openai-click-2", {
                                "type": "click", "button": "left", "x": 8, "y": 9,
                            }))
                finally:
                    await session.close()

            self.assertIsNotNone(child)
            self.assertEqual(await child.wait(), 0)
            self.assertEqual(screenshot.provider_output["call_id"], "async-openai-screen")
            self.assertEqual(first_click.provider_output["call_id"], "async-openai-click-1")
            self.assertEqual(second_click.provider_output["call_id"], "async-openai-click-2")
            self.assertEqual(methods, ["initialize", "tools/call", "tools/call", "tools/call"])
            self.assertEqual(calls, [
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "action": "screenshot",
                }),
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "pid": TARGET_PID, "action": "click",
                    "screenshot_id": "synthetic-screen-1", "x": 5, "y": 7,
                }),
                (COMPUTER_TOOL, {
                    "app": APP_NAME, "background": True, "full_resolution": False,
                    "window_id": WINDOW_ID, "pid": TARGET_PID, "action": "click",
                    "screenshot_id": "synthetic-screen-2", "x": 8, "y": 9,
                }),
            ])
            self.assertEqual(_events(marker), [
                "initialize", "notifications/initialized", "tools/call", "tools/call", "tools/call", "eof",
            ])


if __name__ == "__main__":
    unittest.main()
