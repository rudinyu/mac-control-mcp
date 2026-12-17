"""Local stdio integration for the native AX screenshot handoff helper."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_mcp_session import AsyncMacControlMCPSession, MacControlMCPSession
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


def _argv() -> list[str]:
    return [sys.executable, "-B", str(FAKE_SERVER)]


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


if __name__ == "__main__":
    unittest.main()
