"""Offline browser file-selection workflows through production MCP stdio sessions."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_browser_workflow import (
    AsyncBrowserWorkflowRunner,
    BrowserWorkflow,
    BrowserWorkflowRunner,
    Locator,
    WorkflowResult,
    WorkflowStep,
)
from clients.maccontrol_mcp_session import (
    AsyncMacControlMCPSession,
    MacControlMCPSession,
)
from clients.maccontrol_operation_timeline import OperationTimeline


FIXTURE = Path(__file__).with_name("fixtures") / "fake_browser_file_selected_mcp_server.py"
BROWSER = "chrome"
TAB_ID = 73
FILE_LABEL = "Synthetic upload input"
PRIVATE_SENTINELS = (
    FILE_LABEL,
    "PRIVATE_SYNTHETIC_FILENAME_SENTINEL",
    "PRIVATE_SYNTHETIC_PATH_SENTINEL",
    "PRIVATE_SYNTHETIC_FILE_COUNT_SENTINEL",
    "PRIVATE_SYNTHETIC_BYTES_SENTINEL",
    "PRIVATE_SYNTHETIC_CONTENT_SENTINEL",
    "PRIVATE_SYNTHETIC_RAW_ERROR_SENTINEL",
)
FAILURE_EXPECTATIONS = {
    "malformed": ("snapshot_unavailable", "failed"),
    "missing": ("file_selection_unconfirmed", "file_selection_unconfirmed"),
    "ambiguous": ("ambiguous", "ambiguous"),
    "identity_mismatch": ("snapshot_unavailable", "failed"),
    "tool_error": ("snapshot_unavailable", "failed"),
    "transport_error": ("transport_error", "failed"),
}


class _Clock:
    def __init__(self) -> None:
        self.now = 0.0

    def __call__(self) -> float:
        return self.now

    def sleep(self, duration: float) -> None:
        self.now += duration

    async def async_sleep(self, duration: float) -> None:
        self.now += duration


def _argv(scenario: str, marker: Path) -> list[str]:
    return [sys.executable, str(FIXTURE), "--scenario", scenario, "--marker", str(marker)]


def _workflow() -> BrowserWorkflow:
    return BrowserWorkflow(
        "wait_for_selected_file",
        BROWSER,
        TAB_ID,
        (
            WorkflowStep.wait_for_file_selected(
                "selected",
                Locator("file", FILE_LABEL),
                timeout_ms=500,
                poll_interval_ms=25,
            ),
        ),
    )


def _assert_redacted(test: unittest.TestCase, result: WorkflowResult, timeline: OperationTimeline) -> None:
    serialized = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
    for sentinel in PRIVATE_SENTINELS:
        test.assertNotIn(sentinel, serialized)
    for forbidden_field in ('"file_count"', '"filename"', '"path"', '"bytes"', '"content"', '"file_selected"'):
        test.assertNotIn(forbidden_field, serialized)

    for event in timeline.replay():
        event_data = event.as_dict()
        test.assertEqual(
            set(event_data),
            {"sequence", "operation_path", "call_kind", "step_kind", "duration_ms", "state"}
            | ({"failure_kind"} if event.failure_kind is not None else set()),
        )
        test.assertEqual(event_data["operation_path"], "browser_dom")
        test.assertEqual(event_data["call_kind"], "snapshot")
        test.assertEqual(event_data["step_kind"], "wait_for_file_selected")
        test.assertIn(event_data["state"], {"transport_returned", "transport_raised"})


def _expected_marker_events(call_count: int, *, transport_error: bool = False) -> list[str]:
    events = ["initialize", "initialized", *(["mac_browser_snapshot"] * call_count)]
    if not transport_error:
        events.append("eof")
    return events


class SyncBrowserFileSelectedStdioE2ETests(unittest.TestCase):
    def _run_scenario(self, scenario: str):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "events"
            session = MacControlMCPSession(
                _argv(scenario, marker), startup_timeout=1.0, operation_timeout=1.0, close_timeout=1.0,
            )
            try:
                child = session._process
                self.assertIsNotNone(child)
                clock = _Clock()
                timeline = OperationTimeline()
                runner = BrowserWorkflowRunner(session, clock=clock, sleep=clock.sleep, timeline=timeline)
                workflow = _workflow()
                runner.register(workflow)
                result = runner.run(workflow.name)
            finally:
                session.close()

            self.assertIsNotNone(child)
            self.assertEqual(child.poll(), 17 if scenario == "transport_error" else 0)
            calls = 1 if scenario != "success" else 2
            self.assertEqual(marker.read_text(encoding="utf-8").splitlines(), _expected_marker_events(
                calls, transport_error=scenario == "transport_error",
            ))
            _assert_redacted(self, result, timeline)
            return result, timeline, clock

    def test_sync_file_selected_wait_uses_two_complete_same_tab_snapshots_and_no_actions(self) -> None:
        result, timeline, clock = self._run_scenario("success")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.stop_reason, None)
        self.assertEqual(result.steps[0].state, "observed")
        self.assertIs(result.steps[0].observed, True)
        self.assertEqual(clock.now, 0.025)
        events = tuple(timeline.replay())
        self.assertEqual(len(events), 2)
        self.assertTrue(all(event.state == "transport_returned" for event in events))

    def test_sync_file_selected_wait_fails_closed_for_bad_evidence_and_transport_errors(self) -> None:
        for scenario, (stop_reason, step_state) in FAILURE_EXPECTATIONS.items():
            with self.subTest(scenario=scenario):
                result, timeline, _ = self._run_scenario(scenario)

                self.assertEqual(result.state, "stopped")
                self.assertEqual(result.stop_reason, stop_reason)
                self.assertEqual(result.steps[0].state, step_state)
                self.assertEqual(len(tuple(timeline.replay())), 1)
                if scenario == "transport_error":
                    event = tuple(timeline.replay())[0]
                    self.assertEqual(event.state, "transport_raised")
                    self.assertEqual(event.failure_kind, "transport_error")


class AsyncBrowserFileSelectedStdioE2ETests(unittest.IsolatedAsyncioTestCase):
    async def _run_scenario(self, scenario: str):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "events"
            session = AsyncMacControlMCPSession(
                _argv(scenario, marker), startup_timeout=1.0, operation_timeout=1.0, close_timeout=1.0,
            )
            await session.start()
            try:
                child = session._process
                self.assertIsNotNone(child)
                clock = _Clock()
                timeline = OperationTimeline()
                runner = AsyncBrowserWorkflowRunner(
                    session, clock=clock, sleep=clock.async_sleep, timeline=timeline,
                )
                workflow = _workflow()
                runner.register(workflow)
                result = await runner.run(workflow.name)
            finally:
                await session.close()

            self.assertIsNotNone(child)
            self.assertEqual(child.returncode, 17 if scenario == "transport_error" else 0)
            calls = 1 if scenario != "success" else 2
            self.assertEqual(marker.read_text(encoding="utf-8").splitlines(), _expected_marker_events(
                calls, transport_error=scenario == "transport_error",
            ))
            _assert_redacted(self, result, timeline)
            return result, timeline, clock

    async def test_async_file_selected_wait_uses_two_complete_same_tab_snapshots_and_no_actions(self) -> None:
        result, timeline, clock = await self._run_scenario("success")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.stop_reason, None)
        self.assertEqual(result.steps[0].state, "observed")
        self.assertIs(result.steps[0].observed, True)
        self.assertEqual(clock.now, 0.025)
        events = tuple(timeline.replay())
        self.assertEqual(len(events), 2)
        self.assertTrue(all(event.state == "transport_returned" for event in events))

    async def test_async_file_selected_wait_fails_closed_for_bad_evidence_and_transport_errors(self) -> None:
        for scenario, (stop_reason, step_state) in FAILURE_EXPECTATIONS.items():
            with self.subTest(scenario=scenario):
                result, timeline, _ = await self._run_scenario(scenario)

                self.assertEqual(result.state, "stopped")
                self.assertEqual(result.stop_reason, stop_reason)
                self.assertEqual(result.steps[0].state, step_state)
                self.assertEqual(len(tuple(timeline.replay())), 1)
                if scenario == "transport_error":
                    event = tuple(timeline.replay())[0]
                    self.assertEqual(event.state, "transport_raised")
                    self.assertEqual(event.failure_kind, "transport_error")


if __name__ == "__main__":
    unittest.main()
