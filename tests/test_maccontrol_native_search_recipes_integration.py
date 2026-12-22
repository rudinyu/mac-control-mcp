"""Offline stdio integration for version-guarded native app recipes."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_mcp_session import AsyncMacControlMCPSession, MacControlMCPSession
from clients.maccontrol_native_app_visual_handoff import READY_FOR_REVIEW
from clients.maccontrol_native_search_recipes import (
    run_native_search_recipe,
    run_native_search_recipe_async,
    run_native_search_recipe_with_visual_handoff,
    run_native_search_recipe_with_visual_handoff_async,
)


FAKE_SERVER = Path(__file__).with_name("fixtures") / "fake_native_search_recipe_mcp_server.py"
APP = "WeChat"
QUERY = "synthetic recipe query"


def _argv(scenario: str) -> list[str]:
    return [sys.executable, "-B", str(FAKE_SERVER), "--scenario", scenario]


class NativeSearchRecipeStdioIntegrationTests(unittest.TestCase):
    def test_sync_matching_version_runs_normal_ax_workflow(self) -> None:
        session = MacControlMCPSession(
            _argv("match"), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        with session as transport:
            child = session._process
            result = run_native_search_recipe(transport, "wechat", app=APP, value=QUERY)
            self.assertEqual(result.status, "verified")
            self.assertTrue(result.action_attempted)
            self.assertTrue(result.verified)
        self.assertIsNotNone(child)
        self.assertEqual(child.returncode, 0)

    def test_sync_mismatch_and_unknown_capture_one_screenshot_without_mutation(self) -> None:
        for scenario in ("mismatch", "unknown"):
            with self.subTest(scenario=scenario):
                session = MacControlMCPSession(
                    _argv(scenario), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
                )
                with session as transport:
                    child = session._process
                    result = run_native_search_recipe_with_visual_handoff(
                        transport, "wechat", app=APP, value=QUERY,
                    )
                    self.assertEqual(result.status, READY_FOR_REVIEW)
                    self.assertEqual(result.workflow_status, "visual_handoff")
                    self.assertFalse(result.action_attempted)
                    self.assertEqual(result.screenshot_id, "synthetic-line-version-001")
                    self.assertEqual(result.image_content["mimeType"], "image/jpeg")
                self.assertIsNotNone(child)
                self.assertEqual(child.returncode, 0)


class AsyncNativeSearchRecipeStdioIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_matching_version_runs_normal_ax_workflow(self) -> None:
        session = AsyncMacControlMCPSession(
            _argv("match"), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        async with session as transport:
            child = session._process
            result = await run_native_search_recipe_async(
                transport, "wechat", app=APP, value=QUERY,
            )
            self.assertEqual(result.status, "verified")
            self.assertTrue(result.action_attempted)
            self.assertTrue(result.verified)
        self.assertEqual(child.returncode, 0)

    async def test_async_mismatch_and_unknown_capture_one_screenshot_without_mutation(self) -> None:
        for scenario in ("mismatch", "unknown"):
            with self.subTest(scenario=scenario):
                session = AsyncMacControlMCPSession(
                    _argv(scenario), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
                )
                async with session as transport:
                    child = session._process
                    result = await run_native_search_recipe_with_visual_handoff_async(
                        transport, "wechat", app=APP, value=QUERY,
                    )
                    self.assertEqual(result.status, READY_FOR_REVIEW)
                    self.assertEqual(result.workflow_status, "visual_handoff")
                    self.assertFalse(result.action_attempted)
                    self.assertEqual(result.screenshot_id, "synthetic-line-version-001")
                    self.assertEqual(result.image_content["mimeType"], "image/jpeg")
                self.assertEqual(child.returncode, 0)


if __name__ == "__main__":
    unittest.main()
