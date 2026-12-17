"""Local stdio integration for the native AX screenshot handoff helper."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_mcp_session import AsyncMacControlMCPSession, MacControlMCPSession
from clients.maccontrol_computer import (
    AsyncAnthropicComputerAdapter,
    AsyncOpenAIComputerAdapter,
    AnthropicComputerAdapter,
    OpenAIComputerAdapter,
)
from clients.maccontrol_native_app_visual_handoff import (
    READY_FOR_REVIEW,
    run_native_search_field_workflow_with_visual_handoff,
    run_native_search_field_workflow_with_visual_handoff_async,
)


FAKE_SERVER = Path(__file__).with_name("fixtures") / "fake_native_ax_visual_handoff_mcp_server.py"
ARGUMENTS = {
    "app": "Synthetic Editor",
    "role": "AXTextField",
    "label": "Search",
    "value": "synthetic query",
    "wait_timeout_seconds": 2.0,
    "request_timeout_seconds": 3.0,
}


def _argv(scenario: str = "handoff") -> list[str]:
    return [sys.executable, "-B", str(FAKE_SERVER), "--scenario", scenario]


def _openai_call(call_id: str, action: dict[str, object]) -> dict[str, object]:
    return {
        "type": "computer_call",
        "call_id": call_id,
        "status": "completed",
        "pending_safety_checks": [],
        "actions": [action],
    }


def _anthropic_call(tool_id: str, name: str, tool_input: dict[str, object]) -> dict[str, object]:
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


class NativeAXVisualHandoffStdioIntegrationTests(unittest.TestCase):
    def test_sync_composes_workflow_and_screenshot_on_same_stdio_session(self) -> None:
        session = MacControlMCPSession(
            _argv(), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        with session as transport:
            child = session._process
            self.assertIsNotNone(child)
            result = run_native_search_field_workflow_with_visual_handoff(transport, **ARGUMENTS)
            self.assertEqual(result.status, READY_FOR_REVIEW)
            self.assertEqual(result.workflow_status, "visual_handoff")
            self.assertEqual(result.screenshot_id, "synthetic-fresh-001")
            self.assertIsNotNone(result.image_content)
            self.assertEqual(result.image_content["type"], "image")
            self.assertEqual(result.image_content["mimeType"], "image/jpeg")
        self.assertIsNotNone(child)
        self.assertEqual(child.returncode, 0)


class AsyncNativeAXVisualHandoffStdioIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_composes_workflow_and_screenshot_on_same_stdio_session(self) -> None:
        session = AsyncMacControlMCPSession(
            _argv(), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        async with session as transport:
            child = session._process
            self.assertIsNotNone(child)
            result = await run_native_search_field_workflow_with_visual_handoff_async(transport, **ARGUMENTS)
            self.assertEqual(result.status, READY_FOR_REVIEW)
            self.assertEqual(result.workflow_status, "visual_handoff")
            self.assertEqual(result.screenshot_id, "synthetic-fresh-001")
            self.assertIsNotNone(result.image_content)
            self.assertEqual(result.image_content["type"], "image")
            self.assertEqual(result.image_content["mimeType"], "image/jpeg")
        self.assertEqual(child.returncode, 0)


class NativeAXAdapterAdoptionStdioIntegrationTests(unittest.TestCase):
    def test_sync_openai_adapter_adopts_then_reuses_handoff_and_fresh_ids(self) -> None:
        session = MacControlMCPSession(
            _argv("adoption"), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        with session as transport:
            child = session._process
            handoff = run_native_search_field_workflow_with_visual_handoff(transport, **ARGUMENTS)
            adapter = OpenAIComputerAdapter(transport, app=ARGUMENTS["app"], window_id=77)
            adapter.prime_visual_handoff(handoff)
            click = adapter.handle_call(_openai_call("sync-openai-click", {
                "type": "click", "button": "left", "x": 12, "y": 14,
            }))
            typed = adapter.handle_call(_openai_call("sync-openai-type", {
                "type": "type", "text": "synthetic text",
            }))
            self.assertEqual(handoff.screenshot_id, "synthetic-fresh-001")
            self.assertEqual(click.provider_output["type"], "computer_call_output")
            self.assertEqual(typed.provider_output["call_id"], "sync-openai-type")
            self.assertEqual(adapter._screenshot.screenshot_id, "fixture-adapter-fresh-002")
        self.assertIsNotNone(child)
        self.assertEqual(child.returncode, 0)

    def test_sync_anthropic_adapter_adopts_then_reuses_handoff_and_fresh_ids(self) -> None:
        session = MacControlMCPSession(
            _argv("adoption"), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        with session as transport:
            child = session._process
            handoff = run_native_search_field_workflow_with_visual_handoff(transport, **ARGUMENTS)
            adapter = AnthropicComputerAdapter(transport, app=ARGUMENTS["app"], window_id=77)
            adapter.prime_visual_handoff(handoff)
            click = adapter.handle_response(_anthropic_call(
                "sync-anthropic-click", "left_click", {"coordinate": [12, 14]},
            ))
            typed = adapter.handle_response(_anthropic_call(
                "sync-anthropic-type", "type", {"text": "synthetic text"},
            ))
            self.assertEqual(handoff.screenshot_id, "synthetic-fresh-001")
            self.assertEqual(click.provider_output[0]["tool_use_id"], "sync-anthropic-click")
            self.assertEqual(typed.provider_output[0]["tool_use_id"], "sync-anthropic-type")
            self.assertEqual(adapter._screenshot.screenshot_id, "fixture-adapter-fresh-002")
        self.assertIsNotNone(child)
        self.assertEqual(child.returncode, 0)


class AsyncNativeAXAdapterAdoptionStdioIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_openai_adapter_adopts_then_reuses_handoff_and_fresh_ids(self) -> None:
        session = AsyncMacControlMCPSession(
            _argv("adoption"), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        async with session as transport:
            child = session._process
            handoff = await run_native_search_field_workflow_with_visual_handoff_async(transport, **ARGUMENTS)
            adapter = AsyncOpenAIComputerAdapter(transport, app=ARGUMENTS["app"], window_id=77)
            adapter.prime_visual_handoff(handoff)
            click = await adapter.handle_call(_openai_call("async-openai-click", {
                "type": "click", "button": "left", "x": 12, "y": 14,
            }))
            typed = await adapter.handle_call(_openai_call("async-openai-type", {
                "type": "type", "text": "synthetic text",
            }))
            self.assertEqual(handoff.screenshot_id, "synthetic-fresh-001")
            self.assertEqual(click.provider_output["type"], "computer_call_output")
            self.assertEqual(typed.provider_output["call_id"], "async-openai-type")
            self.assertEqual(adapter._screenshot.screenshot_id, "fixture-adapter-fresh-002")
        self.assertEqual(child.returncode, 0)

    async def test_async_anthropic_adapter_adopts_then_reuses_handoff_and_fresh_ids(self) -> None:
        session = AsyncMacControlMCPSession(
            _argv("adoption"), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        async with session as transport:
            child = session._process
            handoff = await run_native_search_field_workflow_with_visual_handoff_async(transport, **ARGUMENTS)
            adapter = AsyncAnthropicComputerAdapter(transport, app=ARGUMENTS["app"], window_id=77)
            adapter.prime_visual_handoff(handoff)
            click = await adapter.handle_response(_anthropic_call(
                "async-anthropic-click", "left_click", {"coordinate": [12, 14]},
            ))
            typed = await adapter.handle_response(_anthropic_call(
                "async-anthropic-type", "type", {"text": "synthetic text"},
            ))
            self.assertEqual(handoff.screenshot_id, "synthetic-fresh-001")
            self.assertEqual(click.provider_output[0]["tool_use_id"], "async-anthropic-click")
            self.assertEqual(typed.provider_output[0]["tool_use_id"], "async-anthropic-type")
            self.assertEqual(adapter._screenshot.screenshot_id, "fixture-adapter-fresh-002")
        self.assertEqual(child.returncode, 0)


if __name__ == "__main__":
    unittest.main()
