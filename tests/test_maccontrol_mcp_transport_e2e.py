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


if __name__ == "__main__":
    unittest.main()
