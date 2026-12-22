"""Offline stdio integration for the native AX workflow and production clients."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_mcp_session import AsyncMacControlMCPSession, MacControlMCPSession
from clients.maccontrol_native_app_workflow import (
    run_native_open_panel_receiver_receipt_workflow,
    run_native_open_panel_receiver_receipt_workflow_async,
    run_native_search_field_workflow,
    run_native_search_field_workflow_async,
)


FAKE_SERVER = Path(__file__).with_name("fixtures") / "fake_native_ax_workflow_mcp_server.py"
APP = "Synthetic Editor"
LABEL = "Search"
QUERY = "fixture query"
ROLE = "AXTextField"
PANEL_OWNER_REF = "owner001.1"
PANEL_BASENAME = "fixture-picked-file.txt"
PANEL_CONFIRM_BUTTON_LABEL = "Open"


def _argv(scenario: str) -> list[str]:
    return [sys.executable, "-B", str(FAKE_SERVER), "--scenario", scenario]


def _workflow_arguments() -> dict[str, object]:
    return {
        "app": APP,
        "role": ROLE,
        "label": LABEL,
        "value": QUERY,
        "wait_timeout_seconds": 2.0,
        "request_timeout_seconds": 3.0,
    }


class NativeAXWorkflowStdioIntegrationTests(unittest.TestCase):
    def _run(self, scenario: str) -> dict[str, object]:
        session = MacControlMCPSession(
            _argv(scenario), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        with session as transport:
            child = session._process
            self.assertIsNotNone(child)
            result = run_native_search_field_workflow(transport, **_workflow_arguments())
            if scenario == "success":
                self.assertEqual(result.status, "verified")
                self.assertEqual(result.as_dict(), {
                    "status": "verified",
                    "action_attempted": True,
                    "wait_completed": True,
                    "observed": True,
                    "verified": True,
                })
            else:
                self.assertEqual(result.status, "outcome_unknown")
                self.assertEqual(result.as_dict(), {
                    "status": "outcome_unknown",
                    "action_attempted": True,
                    "wait_completed": False,
                    "observed": True,
                    "verified": True,
                })
        self.assertIsNotNone(child)
        self.assertEqual(child.returncode, 0)
        return result.as_dict()

    def test_sync_success_uses_stdio_client_and_child_validates_exact_calls(self) -> None:
        self._run("success")

    def test_sync_unknown_action_observes_once_without_retry(self) -> None:
        self._run("unknown")


class AsyncNativeAXWorkflowStdioIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def _run(self, scenario: str) -> dict[str, object]:
        session = AsyncMacControlMCPSession(
            _argv(scenario), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        async with session as transport:
            child = session._process
            self.assertIsNotNone(child)
            result = await run_native_search_field_workflow_async(transport, **_workflow_arguments())
            if scenario == "success":
                self.assertEqual(result.status, "verified")
                self.assertEqual(result.as_dict(), {
                    "status": "verified",
                    "action_attempted": True,
                    "wait_completed": True,
                    "observed": True,
                    "verified": True,
                })
            else:
                self.assertEqual(result.status, "outcome_unknown")
                self.assertEqual(result.as_dict(), {
                    "status": "outcome_unknown",
                    "action_attempted": True,
                    "wait_completed": False,
                    "observed": True,
                    "verified": True,
                })
        self.assertEqual(child.returncode, 0)
        return result.as_dict()

    async def test_async_success_uses_stdio_client_and_child_validates_exact_calls(self) -> None:
        await self._run("success")

    async def test_async_unknown_action_observes_once_without_retry(self) -> None:
        await self._run("unknown")


class NativeOpenPanelReceiverStdioIntegrationTests(unittest.TestCase):
    def test_sync_open_panel_receiver_receipt_uses_stdio_and_exact_call_order(self) -> None:
        observer_calls = 0

        def receiver_observer() -> bool:
            nonlocal observer_calls
            observer_calls += 1
            return True

        session = MacControlMCPSession(
            _argv("open_receiver_success"), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        with session as transport:
            child = session._process
            self.assertIsNotNone(child)
            result = run_native_open_panel_receiver_receipt_workflow(
                transport,
                app=APP,
                owner_window_ref=PANEL_OWNER_REF,
                expected_panel_kind="open_panel",
                expected_basename=PANEL_BASENAME,
                confirm_button_label=PANEL_CONFIRM_BUTTON_LABEL,
                receiver_observer=receiver_observer,
                request_timeout_seconds=3.0,
            )
            self.assertEqual(result.as_dict(), {
                "status": "receiver_verified",
                "panel_status": "verified",
                "panel_confirmed": True,
                "receiver_verified": True,
                "action_attempted": True,
            })
            self.assertEqual(observer_calls, 1)
            self.assertNotIn(PANEL_BASENAME, str(result.as_dict()))
        self.assertIsNotNone(child)
        self.assertEqual(child.returncode, 0)


class AsyncNativeOpenPanelReceiverStdioIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_open_panel_receiver_receipt_uses_stdio_and_exact_call_order(self) -> None:
        observer_calls = 0

        async def receiver_observer() -> bool:
            nonlocal observer_calls
            observer_calls += 1
            return True

        session = AsyncMacControlMCPSession(
            _argv("open_receiver_success"), startup_timeout=2.0, operation_timeout=3.0, close_timeout=2.0,
        )
        async with session as transport:
            child = session._process
            self.assertIsNotNone(child)
            result = await run_native_open_panel_receiver_receipt_workflow_async(
                transport,
                app=APP,
                owner_window_ref=PANEL_OWNER_REF,
                expected_panel_kind="open_panel",
                expected_basename=PANEL_BASENAME,
                confirm_button_label=PANEL_CONFIRM_BUTTON_LABEL,
                receiver_observer=receiver_observer,
                request_timeout_seconds=3.0,
            )
            self.assertEqual(result.as_dict(), {
                "status": "receiver_verified",
                "panel_status": "verified",
                "panel_confirmed": True,
                "receiver_verified": True,
                "action_attempted": True,
            })
            self.assertEqual(observer_calls, 1)
            self.assertNotIn(PANEL_BASENAME, str(result.as_dict()))
        self.assertIsNotNone(child)
        self.assertEqual(child.returncode, 0)


if __name__ == "__main__":
    unittest.main()
