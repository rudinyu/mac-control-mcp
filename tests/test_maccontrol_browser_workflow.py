"""Offline contract tests for the caller-owned browser workflow runner."""

from __future__ import annotations

import asyncio
import json
import sys
import unittest
from unittest.mock import patch
from pathlib import Path
from typing import Any, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_browser_workflow import (
    AsyncBrowserWorkflowRunner,
    BrowserWorkflow,
    BrowserWorkflowRunner,
    Locator,
    WorkflowDefinitionError,
    WorkflowStep,
)
from clients.maccontrol_operation_timeline import MAX_EVENTS, OperationTimeline


class FakeClock:
    def __init__(self) -> None:
        self.now = 0.0

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds


class FakeBrowserMCP:
    """Implements only the two existing browser tools; no browser is launched."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.snapshot_refs: list[str] = []
        self.action_calls: list[dict[str, Any]] = []
        self.snapshot_count = 0
        self.error_next_snapshot = False
        self.filled_value: str | None = None
        self.duplicate_target = False
        self.snapshot_browser: str | None = None
        self.omit_snapshot_browser = False
        self.malformed_item = False
        self.truncated_snapshot = False
        self.visible = True
        self.action_result: dict[str, Any] | None = None
        self.raise_action: BaseException | None = None
        self.clock: FakeClock | None = None
        self.advance_on_action_seconds = 0.0
        self.target_role = "textbox"
        self.target_text = "Search"
        self.page_url = "https://private.example.test/form?token=do-not-return"
        self.page_title = "Private synthetic form"
        self.page_content = "Saved: private synthetic value"
        self.action_message = "Sensitive form value must not escape this fake response."
        self.ref_value: str | None = None
        self.extra_snapshot_evidence: dict[str, Any] = {}
        self.extra_action_evidence: dict[str, Any] = {}

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        tool = name
        arguments = dict(arguments)
        self.calls.append((tool, arguments, timeout))
        if tool == "mac_browser_snapshot":
            self.snapshot_count += 1
            if self.error_next_snapshot:
                self.error_next_snapshot = False
                return {"isError": True, "content": [{"text": "SYNTHETIC_MCP_ERROR"}]}
            ref = self.ref_value or f"mc-{self.snapshot_count:032x}"
            self.snapshot_refs.append(ref)
            items: list[dict[str, Any]] = [{"role": self.target_role, "text": self.target_text, "ref": ref}]
            if self.duplicate_target:
                items.append({"role": self.target_role, "text": self.target_text,
                              "ref": f"mc-{self.snapshot_count + 100:032x}"})
            if self.malformed_item:
                items.append({"text": self.target_text})
            evidence: dict[str, Any] = {
                "connected": True,
                "user_action_required": False,
                "busy": False,
                "owner_active": False,
                "tab_id": arguments["tab_id"],
                "url": self.page_url,
                "title": self.page_title,
                "items": items,
                "truncated": self.truncated_snapshot,
            }
            if not self.omit_snapshot_browser:
                evidence["browser"] = self.snapshot_browser or arguments["browser"]
            if arguments.get("include_content") is True:
                evidence["content"] = ([{"type": "paragraph", "text": self.page_content}]
                                        if self.visible and self.filled_value is not None else [])
                evidence["content_truncated"] = False
            evidence.update(self.extra_snapshot_evidence)
            return {"isError": False, "structuredContent": evidence, "content": []}
        if tool != "mac_browser_action":
            raise AssertionError(f"unexpected tool: {tool}")

        self.action_calls.append(arguments)
        if self.clock is not None:
            self.clock.now += self.advance_on_action_seconds
        if self.raise_action is not None:
            error, self.raise_action = self.raise_action, None
            raise error
        if arguments["ref"] != self.snapshot_refs[-1]:
            raise AssertionError("action did not use the most recent snapshot ref")
        if self.action_result is not None:
            return {"isError": False, "structuredContent": dict(self.action_result), "content": []}
        self.filled_value = arguments.get("text")
        return {
            "isError": False,
            "structuredContent": {
                "browser": arguments["browser"],
                "connected": True,
                "user_action_required": False,
                "busy": False,
                "owner_active": False,
                "tab_id": arguments["tab_id"],
                "action": arguments["action"],
                "delivered": True,
                "outcome_unknown": False,
                "verified": arguments["action"] == "fill_text",
                "message": self.action_message,
                **self.extra_action_evidence,
            },
            "content": [],
        }


class AsyncFakeBrowserMCP:
    """Async wrapper around the synthetic MCP fixture; it never launches a browser."""

    def __init__(self, fake: FakeBrowserMCP) -> None:
        self.fake = fake
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        copied_arguments = dict(arguments)
        self.calls.append((name, copied_arguments, timeout))
        await asyncio.sleep(0)
        return self.fake(name, copied_arguments, timeout=timeout)

def _form_workflow() -> BrowserWorkflow:
    return BrowserWorkflow(
        name="synthetic_form",
        browser="chrome",
        tab_id=17,
        steps=(
            WorkflowStep.locate("locate", role="textbox", label="Search"),
            WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text",
                             text="private synthetic value"),
            WorkflowStep.wait_for_text("wait", expected_text="Saved", timeout_ms=100, poll_interval_ms=25),
            WorkflowStep.readback_text("readback", expected_text="Saved"),
        ),
    )


class BrowserWorkflowTests(unittest.TestCase):
    def make_runner(self, fake: FakeBrowserMCP, clock: FakeClock | None = None) -> BrowserWorkflowRunner:
        clock = clock or FakeClock()
        return BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep)

    def test_synthetic_form_locate_fill_wait_readback_uses_fresh_refs_and_redacts(self) -> None:
        fake = FakeBrowserMCP()
        runner = self.make_runner(fake)
        runner.register(_form_workflow())

        result = runner.run("synthetic_form")
        report = result.as_dict()

        self.assertEqual(report["state"], "completed")
        self.assertIsNone(report["stop_reason"])
        self.assertEqual([step["state"] for step in report["steps"]],
                         ["observed", "verified", "observed", "verified"])
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.action_calls[0]["action"], "fill_text")
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[1])
        self.assertNotEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[0])
        self.assertEqual(fake.snapshot_count, 4)
        self.assertEqual([call[0] for call in fake.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot", "mac_browser_action",
            "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertTrue(all(timeout > 0 for _, _, timeout in fake.calls))
        serialized = json.dumps(report)
        for private in ("private synthetic value", "Sensitive form value", "Saved", "https://",
                        "private.example.test", "Private synthetic form", "Search"):
            self.assertNotIn(private, serialized)

    def test_action_only_workflow_completion_does_not_claim_effect_verification(self) -> None:
        fake = FakeBrowserMCP()
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "click_only", "chrome", 17,
            (WorkflowStep.act("click", role="textbox", label="Search", action="click"),),
        ))

        report = runner.run("click_only").as_dict()

        self.assertEqual(report["state"], "completed")
        self.assertEqual(report["steps"][0]["state"], "dispatched_unverified")
        self.assertIsNone(report["last_confirmed_step_id"])
        self.assertIs(report["steps"][0]["verified"], False)

    def test_ambiguous_exact_role_and_label_never_dispatches(self) -> None:
        fake = FakeBrowserMCP()
        fake.duplicate_target = True
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "ambiguous", "chrome", 17,
            (WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),),
        ))

        result = runner.run("ambiguous").as_dict()

        self.assertEqual(result["stop_reason"], "ambiguous")
        self.assertEqual(result["steps"][0]["match_count"], 2)
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([call[0] for call in fake.calls], ["mac_browser_snapshot"])

    def test_missing_or_different_browser_identity_is_rejected_before_dispatch(self) -> None:
        for case in ("missing", "different"):
            with self.subTest(case=case):
                fake = FakeBrowserMCP()
                if case == "missing":
                    fake.omit_snapshot_browser = True
                else:
                    fake.snapshot_browser = "firefox"
                runner = self.make_runner(fake)
                runner.register(BrowserWorkflow(
                    "browser_identity", "chrome", 17,
                    (WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),),
                ))

                result = runner.run("browser_identity").as_dict()

                self.assertEqual(result["stop_reason"], "snapshot_unavailable")
                self.assertEqual(fake.action_calls, [])
                self.assertEqual([call[0] for call in fake.calls], ["mac_browser_snapshot"])

    def test_malformed_snapshot_items_are_rejected_before_dispatch(self) -> None:
        fake = FakeBrowserMCP()
        fake.malformed_item = True
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "malformed_snapshot", "chrome", 17,
            (WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),),
        ))

        result = runner.run("malformed_snapshot").as_dict()

        self.assertEqual(result["stop_reason"], "snapshot_unavailable")
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([call[0] for call in fake.calls], ["mac_browser_snapshot"])

    def test_truncated_control_list_cannot_prove_unique_target(self) -> None:
        fake = FakeBrowserMCP()
        fake.truncated_snapshot = True
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "truncated_snapshot", "chrome", 17,
            (WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),),
        ))

        result = runner.run("truncated_snapshot").as_dict()

        self.assertEqual(result["stop_reason"], "snapshot_unavailable")
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([call[0] for call in fake.calls], ["mac_browser_snapshot"])

    def test_condition_timeout_does_not_repeat_the_mutation(self) -> None:
        fake = FakeBrowserMCP()
        fake.visible = False
        clock = FakeClock()
        runner = self.make_runner(fake, clock)
        runner.register(BrowserWorkflow(
            "timeout", "chrome", 17,
            (
                WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),
                WorkflowStep.wait_for_text("wait", expected_text="Saved", timeout_ms=50, poll_interval_ms=25),
            ),
        ))

        result = runner.run("timeout").as_dict()

        self.assertEqual(result["stop_reason"], "condition_timeout")
        self.assertEqual(result["steps"][0]["state"], "verified")
        self.assertEqual(result["steps"][1]["state"], "condition_timeout")
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.snapshot_count, 3)

    def test_cancellation_after_acknowledged_action_stops_before_next_step(self) -> None:
        fake = FakeBrowserMCP()
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "cancel", "chrome", 17,
            (
                WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),
                WorkflowStep.wait_for_text("wait", expected_text="Saved"),
            ),
        ))

        result = runner.run("cancel", cancelled=lambda: bool(fake.action_calls)).as_dict()

        self.assertEqual(result["stop_reason"], "cancelled")
        self.assertEqual(result["steps"][0]["state"], "verified")
        self.assertEqual(result["steps"][1]["state"], "not_run")
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.snapshot_count, 1)

    def test_unknown_dispatch_response_stops_without_retry(self) -> None:
        fake = FakeBrowserMCP()
        fake.action_result = {
            "browser": "chrome",
            "connected": True,
            "user_action_required": False,
            "tab_id": 17,
            "action": "fill_text",
            "delivered": None,
            "outcome_unknown": True,
            "verified": False,
            "message": "Inspect the page before retrying.",
        }
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
        runner.register(BrowserWorkflow(
            "unknown", "chrome", 17,
            (WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),),
        ))

        result = runner.run("unknown").as_dict()

        self.assertEqual(result["stop_reason"], "outcome_unknown")
        self.assertEqual(result["steps"][0]["state"], "outcome_unknown")
        self.assertIsNone(result["steps"][0]["delivered"])
        self.assertEqual(len(fake.action_calls), 1)
        events = tuple(timeline.replay())
        self.assertEqual([event.state for event in events], ["transport_returned", "transport_returned"])
        self.assertNotIn("delivered", timeline.to_json())
        self.assertNotIn("verified", timeline.to_json())

    def test_action_transport_timeout_is_unknown_and_never_retried(self) -> None:
        fake = FakeBrowserMCP()
        fake.raise_action = TimeoutError("simulated response loss")
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
        runner.register(BrowserWorkflow(
            "action_timeout", "chrome", 17,
            (WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),),
        ))

        result = runner.run("action_timeout").as_dict()

        self.assertEqual(result["stop_reason"], "outcome_unknown")
        self.assertEqual(result["steps"][0]["state"], "outcome_unknown")
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(tuple(timeline.replay())[-1].failure_kind, "timeout")

    def test_action_ack_after_deadline_is_retained_but_workflow_stops(self) -> None:
        fake = FakeBrowserMCP()
        clock = FakeClock()
        fake.clock = clock
        fake.advance_on_action_seconds = 2
        runner = self.make_runner(fake, clock)
        runner.register(BrowserWorkflow(
            "late_ack", "chrome", 17,
            (WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x",
                              timeout_ms=1_000),),
        ))

        result = runner.run("late_ack", timeout_ms=5_000).as_dict()

        self.assertEqual(result["stop_reason"], "timeout")
        self.assertEqual(result["steps"][0]["state"], "verified")
        self.assertEqual(len(fake.action_calls), 1)

    def test_stale_ref_response_stops_without_retry(self) -> None:
        fake = FakeBrowserMCP()
        fake.action_result = {
            "browser": "chrome",
            "connected": True,
            "user_action_required": False,
            "tab_id": 17,
            "action": "fill_text",
            "delivered": False,
            "outcome_unknown": False,
            "verified": False,
            "message": "The snapshot ref is stale or changed.",
        }
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "stale", "chrome", 17,
            (WorkflowStep.act("fill", role="textbox", label="Search", action="fill_text", text="x"),),
        ))

        result = runner.run("stale").as_dict()

        self.assertEqual(result["stop_reason"], "stale_ref")
        self.assertEqual(result["steps"][0]["state"], "stale_ref")
        self.assertEqual(len(fake.action_calls), 1)

    def test_invalid_definition_is_rejected_before_any_transport_call(self) -> None:
        fake = FakeBrowserMCP()
        runner = self.make_runner(fake)
        with self.assertRaises(WorkflowDefinitionError):
            runner.register(BrowserWorkflow(
                "bad_action", "chrome", 17,
                (WorkflowStep.act("fill", role="textbox", label="Search", action="javascript", text="x"),),
            ))
        self.assertEqual(fake.calls, [])

    def test_opt_in_timeline_omits_all_caller_and_page_secrets(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_role = "ROLE_TEXT_SECRET"
        fake.target_text = "LOCATOR_LABEL_SECRET"
        fake.page_url = "https://ORIGIN_SECRET.invalid/path?URL_SECRET"
        fake.page_title = "PAGE_TITLE_SECRET"
        fake.page_content = "PAGE_BODY_SECRET EXPECTED_TEXT_SECRET READBACK_TEXT_SECRET"
        fake.action_message = "ERROR_MESSAGE_SECRET"
        fake.ref_value = "mc-REF_IDENTIFIER_SECRET"
        fake.extra_snapshot_evidence = {
            "screenshot": "SCREENSHOT_SECRET",
            "image": "IMAGE_SECRET",
            "ocr": "OCR_SECRET",
            "password": "PASSWORD_SECRET",
        }
        fake.extra_action_evidence = {
            "chat_text": "CHAT_SECRET",
            "input_value": "INPUT_VALUE_SECRET",
        }
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
        runner.register(BrowserWorkflow(
            name="WORKFLOW_NAME_SECRET",
            browser="chrome",
            tab_id=987654321,
            steps=(
                WorkflowStep.locate("LOCATE_STEP_ID_SECRET", role="ROLE_TEXT_SECRET",
                                    label="LOCATOR_LABEL_SECRET"),
                WorkflowStep.act("ACTION_STEP_ID_SECRET", role="ROLE_TEXT_SECRET",
                                 label="LOCATOR_LABEL_SECRET", action="fill_text",
                                 text="ACTION_INPUT_SECRET"),
                WorkflowStep.wait_for_text("WAIT_STEP_ID_SECRET", expected_text="EXPECTED_TEXT_SECRET"),
                WorkflowStep.readback_text("READBACK_STEP_ID_SECRET", expected_text="READBACK_TEXT_SECRET"),
            ),
        ))

        result = runner.run("WORKFLOW_NAME_SECRET")
        exported = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in timeline.replay()], sort_keys=True)

        self.assertEqual(result.state, "completed")
        self.assertEqual(len(fake.calls), 5)
        self.assertEqual([event.call_kind for event in timeline.replay()], [
            "snapshot", "snapshot", "action", "snapshot", "snapshot",
        ])
        sentinels = (
            "WORKFLOW_NAME_SECRET", "LOCATE_STEP_ID_SECRET", "ACTION_STEP_ID_SECRET",
            "WAIT_STEP_ID_SECRET", "READBACK_STEP_ID_SECRET", "ROLE_TEXT_SECRET",
            "LOCATOR_LABEL_SECRET", "ACTION_INPUT_SECRET", "INPUT_VALUE_SECRET",
            "EXPECTED_TEXT_SECRET", "READBACK_TEXT_SECRET", "PAGE_BODY_SECRET",
            "PAGE_TITLE_SECRET", "URL_SECRET", "ORIGIN_SECRET", "987654321",
            "chrome", "REF_IDENTIFIER_SECRET", "SCREENSHOT_SECRET", "IMAGE_SECRET",
            "OCR_SECRET", "ERROR_MESSAGE_SECRET", "PASSWORD_SECRET", "CHAT_SECRET",
            "input_value",
        )
        for sentinel in sentinels:
            self.assertNotIn(sentinel, exported)
            self.assertNotIn(sentinel, replayed)
        self.assertTrue(all(event.operation_path == "browser_dom" for event in timeline.replay()))

    def test_transport_error_is_recorded_without_raw_error_or_delivery_claim(self) -> None:
        fake = FakeBrowserMCP()
        fake.raise_action = RuntimeError("EXCEPTION_TEXT_SECRET with private URL_SECRET")
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
        runner.register(BrowserWorkflow(
            "unknown_dispatch",
            "chrome",
            17,
            (WorkflowStep.act("step", role="textbox", label="Search", action="fill_text",
                              text="PASSWORD_SECRET"),),
        ))

        result = runner.run("unknown_dispatch")
        events = tuple(timeline.replay())
        exported = timeline.to_json()

        self.assertEqual(result.steps[0].state, "outcome_unknown")
        self.assertEqual([event.state for event in events], ["transport_returned", "transport_raised"])
        self.assertEqual([event.failure_kind for event in events], [None, "transport_error"])
        self.assertNotIn("delivered", exported)
        self.assertNotIn("verified", exported)
        for sentinel in ("EXCEPTION_TEXT_SECRET", "URL_SECRET", "PASSWORD_SECRET"):
            self.assertNotIn(sentinel, exported)

    def test_interrupted_action_is_rethrown_and_recorded_without_exception_details(self) -> None:
        fake = FakeBrowserMCP()
        raised = KeyboardInterrupt("INTERRUPTION_MESSAGE_SENTINEL")
        fake.raise_action = raised
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
        runner.register(BrowserWorkflow(
            "interrupted",
            "chrome",
            17,
            (WorkflowStep.act("step", role="textbox", label="Search", action="click"),),
        ))

        with self.assertRaises(KeyboardInterrupt) as caught:
            runner.run("interrupted")

        self.assertIs(caught.exception, raised)
        self.assertEqual(len(fake.action_calls), 1)
        events = tuple(timeline.replay())
        self.assertEqual([event.state for event in events], ["transport_returned", "transport_raised"])
        self.assertEqual(events[-1].failure_kind, "interrupted")
        exported = timeline.to_json()
        self.assertNotIn("INTERRUPTION_MESSAGE_SENTINEL", exported)
        self.assertNotIn("KeyboardInterrupt", exported)

    def test_returned_mcp_error_is_not_classified_as_transport_failure(self) -> None:
        fake = FakeBrowserMCP()
        fake.error_next_snapshot = True
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
        runner.register(BrowserWorkflow(
            "returned_error",
            "chrome",
            17,
            (WorkflowStep.locate("step", role="textbox", label="Search"),),
        ))

        result = runner.run("returned_error")

        self.assertEqual(result.stop_reason, "snapshot_unavailable")
        event = next(timeline.replay())
        self.assertEqual(event.state, "transport_returned")
        self.assertIsNone(event.failure_kind)

    def test_full_timeline_does_not_change_workflow_dispatch_or_result(self) -> None:
        fake = FakeBrowserMCP()
        timeline = OperationTimeline()
        for _ in range(MAX_EVENTS):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        clock = FakeClock()
        runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
        runner.register(BrowserWorkflow(
            "timeline_full",
            "chrome",
            17,
            (WorkflowStep.act("click", role="textbox", label="Search", action="click"),),
        ))

        result = runner.run("timeline_full")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "dispatched_unverified")
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_action",
        ])
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(len(timeline), MAX_EVENTS)


class AsyncBrowserWorkflowTests(unittest.IsolatedAsyncioTestCase):
    def make_runner(
        self,
        fake: FakeBrowserMCP,
        *,
        clock: FakeClock | None = None,
        timeline: OperationTimeline | None = None,
    ) -> tuple[AsyncBrowserWorkflowRunner, AsyncFakeBrowserMCP, FakeClock]:
        clock = clock or FakeClock()
        transport = AsyncFakeBrowserMCP(fake)

        async def sleep(seconds: float) -> None:
            clock.sleep(seconds)
            await asyncio.sleep(0)

        runner = AsyncBrowserWorkflowRunner(
            transport, clock=clock, sleep=sleep, timeline=timeline
        )
        return runner, transport, clock

    async def test_definition_validation_runs_before_async_transport(self) -> None:
        fake = FakeBrowserMCP()
        runner, transport, _ = self.make_runner(fake)

        with self.assertRaises(WorkflowDefinitionError):
            runner.register(BrowserWorkflow(
                "invalid_async",
                "chrome",
                17,
                (WorkflowStep.act(
                    "act", role="textbox", label="Search", action="unsupported"
                ),),
            ))

        self.assertEqual(transport.calls, [])

    async def test_complete_locate_action_wait_readback_uses_fresh_ref(self) -> None:
        fake = FakeBrowserMCP()
        timeline = OperationTimeline()
        runner, transport, _ = self.make_runner(fake, timeline=timeline)
        runner.register(_form_workflow())

        result = await runner.run("synthetic_form")

        self.assertEqual(result.state, "completed")
        self.assertEqual(
            [step.state for step in result.steps],
            ["observed", "verified", "observed", "verified"],
        )
        self.assertEqual(fake.snapshot_count, 4)
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[1])
        self.assertNotEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[0])
        self.assertEqual(
            [name for name, _, _ in transport.calls],
            [
                "mac_browser_snapshot",
                "mac_browser_snapshot",
                "mac_browser_action",
                "mac_browser_snapshot",
                "mac_browser_snapshot",
            ],
        )
        self.assertTrue(all(timeout > 0 for _, _, timeout in transport.calls))
        events = tuple(timeline.replay())
        self.assertEqual(
            [event.call_kind for event in events],
            ["snapshot", "snapshot", "action", "snapshot", "snapshot"],
        )
        self.assertTrue(all(event.operation_path == "browser_dom" for event in events))
        self.assertTrue(all(event.failure_kind is None for event in events))

    async def test_ambiguous_target_fails_closed_without_action_dispatch(self) -> None:
        fake = FakeBrowserMCP()
        fake.duplicate_target = True
        runner, transport, _ = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "ambiguous_async",
            "chrome",
            17,
            (WorkflowStep.act("act", role="textbox", label="Search", action="click"),),
        ))

        result = await runner.run("ambiguous_async")

        self.assertEqual(result.stop_reason, "ambiguous")
        self.assertEqual(result.steps[0].state, "ambiguous")
        self.assertEqual([name for name, _, _ in transport.calls], ["mac_browser_snapshot"])
        self.assertEqual(fake.action_calls, [])

    async def test_action_timeout_and_unknown_outcome_stop_without_retry(self) -> None:
        for scenario in ("timeout", "transport_error", "unknown"):
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                timeline = OperationTimeline()
                if scenario == "timeout":
                    fake.raise_action = TimeoutError("ASYNC_ACTION_TIMEOUT_SECRET")
                else:
                    if scenario == "transport_error":
                        fake.raise_action = RuntimeError("ASYNC_ACTION_ERROR_SECRET")
                    else:
                        fake.action_result = {
                            "browser": "chrome",
                            "connected": True,
                            "user_action_required": False,
                            "tab_id": 17,
                            "action": "fill_text",
                            "delivered": None,
                            "outcome_unknown": True,
                            "verified": False,
                            "message": "ASYNC_UNKNOWN_ACTION_SECRET",
                        }
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"{scenario}_async",
                    "chrome",
                    17,
                    (WorkflowStep.act(
                        "act", role="textbox", label="Search", action="fill_text", text="INPUT_SECRET"
                    ),),
                ))

                result = await runner.run(f"{scenario}_async")

                self.assertEqual(result.stop_reason, "outcome_unknown")
                self.assertEqual(result.steps[0].state, "outcome_unknown")
                self.assertEqual(len(fake.action_calls), 1)
                self.assertEqual(len(transport.calls), 2)
                self.assertEqual(transport.calls[0][0], "mac_browser_snapshot")
                self.assertEqual(transport.calls[1][0], "mac_browser_action")
                self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[-1])
                self.assertEqual(len(timeline), 2)
                events = tuple(timeline.replay())
                self.assertEqual(
                    events[-1].state,
                    "transport_raised" if scenario in {"timeout", "transport_error"} else "transport_returned",
                )
                expected_failure_kind = {
                    "timeout": "timeout",
                    "transport_error": "transport_error",
                    "unknown": None,
                }[scenario]
                self.assertEqual(events[-1].failure_kind, expected_failure_kind)
                self.assertNotIn("delivered", timeline.to_json())
                self.assertNotIn("verified", timeline.to_json())
                self.assertNotIn("ASYNC_ACTION_TIMEOUT_SECRET", timeline.to_json())
                self.assertNotIn("ASYNC_ACTION_ERROR_SECRET", timeline.to_json())
                self.assertNotIn("ASYNC_UNKNOWN_ACTION_SECRET", timeline.to_json())

    async def test_task_cancellation_is_reraised_recorded_and_stops_dispatch(self) -> None:
        fake = FakeBrowserMCP()
        timeline = OperationTimeline()
        started = asyncio.Event()
        caught_cancellations: list[asyncio.CancelledError] = []
        calls: list[str] = []

        async def transport(
            name: str,
            arguments: Mapping[str, Any],
            *,
            timeout: float,
        ) -> Mapping[str, Any]:
            calls.append(name)
            if name == "mac_browser_snapshot":
                return fake(name, arguments, timeout=timeout)
            response = fake(name, arguments, timeout=timeout)
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError as error:
                caught_cancellations.append(error)
                raise
            return response

        runner = AsyncBrowserWorkflowRunner(transport, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_cancel",
            "chrome",
            17,
            (
                WorkflowStep.act("act", role="textbox", label="Search", action="click"),
                WorkflowStep.locate("must_not_run", role="textbox", label="Search"),
            ),
        ))
        task = asyncio.create_task(runner.run("async_cancel"))
        await asyncio.wait_for(started.wait(), timeout=1.0)
        task.cancel("ASYNC_TASK_CANCEL_SENTINEL")

        with self.assertRaises(asyncio.CancelledError) as caught:
            await task

        self.assertTrue(task.cancelled())
        self.assertIs(caught.exception, caught_cancellations[0])
        self.assertEqual(calls, ["mac_browser_snapshot", "mac_browser_action"])
        self.assertEqual(len(fake.action_calls), 1)
        events = tuple(timeline.replay())
        self.assertEqual([event.state for event in events], ["transport_returned", "transport_raised"])
        self.assertEqual(events[-1].failure_kind, "interrupted")
        exported = timeline.to_json()
        self.assertNotIn("ASYNC_TASK_CANCEL_SENTINEL", exported)
        self.assertNotIn("CancelledError", exported)

    async def test_cancel_callback_deadlines_and_wait_polling_are_bounded(self) -> None:
        fake = FakeBrowserMCP()
        fake.visible = False
        runner, transport, clock = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "bounded_wait",
            "chrome",
            17,
            (WorkflowStep.wait_for_text(
                "wait", expected_text="NEVER_VISIBLE", timeout_ms=50, poll_interval_ms=25
            ),),
        ))

        timed_out = await runner.run("bounded_wait", timeout_ms=100)

        self.assertEqual(timed_out.stop_reason, "condition_timeout")
        self.assertEqual(fake.snapshot_count, 2)
        self.assertEqual(clock.now, 0.05)
        self.assertTrue(all(timeout <= 0.05 for _, _, timeout in transport.calls))

        deadline_fake = FakeBrowserMCP()
        deadline_fake.clock = FakeClock()
        deadline_fake.advance_on_action_seconds = 0.2
        deadline_timeline = OperationTimeline()
        deadline_runner, deadline_transport, _ = self.make_runner(
            deadline_fake, clock=deadline_fake.clock, timeline=deadline_timeline
        )
        deadline_runner.register(BrowserWorkflow(
            "overall_deadline",
            "chrome",
            17,
            (WorkflowStep.act(
                "fill", role="textbox", label="Search", action="fill_text", text="deadline value",
                timeout_ms=1_000,
            ),),
        ))
        deadline_result = await deadline_runner.run("overall_deadline", timeout_ms=100)
        self.assertEqual(deadline_result.stop_reason, "timeout")
        self.assertEqual(deadline_result.steps[0].state, "verified")
        self.assertEqual(len(deadline_fake.action_calls), 1)
        self.assertLessEqual(deadline_transport.calls[1][2], 0.1)

        cancel_fake = FakeBrowserMCP()
        cancel_runner, cancel_transport, _ = self.make_runner(cancel_fake)
        cancel_runner.register(BrowserWorkflow(
            "cancel_callback",
            "chrome",
            17,
            (
                WorkflowStep.act("first", role="textbox", label="Search", action="click"),
                WorkflowStep.locate("second", role="textbox", label="Search"),
            ),
        ))
        checks = 0

        def cancel_after_first_action() -> bool:
            nonlocal checks
            checks += 1
            return checks >= 5

        cancelled = await cancel_runner.run("cancel_callback", cancelled=cancel_after_first_action)

        self.assertEqual(cancelled.stop_reason, "cancelled")
        self.assertEqual(cancelled.steps[0].state, "dispatched_unverified")
        self.assertEqual(cancelled.steps[1].state, "not_run")
        self.assertEqual(len(cancel_fake.action_calls), 1)
        self.assertEqual(len(cancel_transport.calls), 2)

    async def test_returned_mcp_is_error_is_not_transport_failure(self) -> None:
        fake = FakeBrowserMCP()
        fake.error_next_snapshot = True
        timeline = OperationTimeline()
        runner, transport, _ = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "returned_error_async",
            "chrome",
            17,
            (WorkflowStep.locate("locate", role="textbox", label="Search"),),
        ))

        result = await runner.run("returned_error_async")

        self.assertEqual(result.stop_reason, "snapshot_unavailable")
        self.assertEqual([name for name, _, _ in transport.calls], ["mac_browser_snapshot"])
        event = next(timeline.replay())
        self.assertEqual(event.state, "transport_returned")
        self.assertIsNone(event.failure_kind)

    async def test_privacy_and_timeline_recorder_failures_do_not_change_run(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_role = "ASYNC_ROLE_SECRET"
        fake.target_text = "ASYNC_LOCATOR_SECRET"
        fake.page_url = "https://ASYNC_ORIGIN_SECRET.invalid/path?ASYNC_URL_SECRET"
        fake.page_title = "ASYNC_TITLE_SECRET"
        fake.page_content = "ASYNC_PAGE_BODY_SECRET ASYNC_EXPECTED_SECRET ASYNC_READBACK_SECRET"
        fake.action_message = "ASYNC_ERROR_SECRET"
        fake.ref_value = "mc-ASYNC_REF_IDENTIFIER_SECRET"
        fake.extra_snapshot_evidence = {
            "screenshot": "ASYNC_SCREENSHOT_SECRET",
            "image": "ASYNC_IMAGE_BYTES_SECRET",
            "ocr": "ASYNC_OCR_SECRET",
            "password": "ASYNC_PASSWORD_SECRET",
        }
        fake.extra_action_evidence = {
            "input_value": "ASYNC_INPUT_VALUE_SECRET",
            "chat_text": "ASYNC_CHAT_SECRET",
        }
        timeline = OperationTimeline()
        runner, _, _ = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            name="ASYNC_WORKFLOW_SECRET",
            browser="safari",
            tab_id=87654321,
            steps=(
                WorkflowStep.locate("ASYNC_LOCATE_ID_SECRET", role="ASYNC_ROLE_SECRET",
                                    label="ASYNC_LOCATOR_SECRET"),
                WorkflowStep.act("ASYNC_ACTION_ID_SECRET", role="ASYNC_ROLE_SECRET",
                                 label="ASYNC_LOCATOR_SECRET", action="fill_text",
                                 text="ASYNC_INPUT_TEXT_SECRET"),
                WorkflowStep.wait_for_text("ASYNC_WAIT_ID_SECRET", expected_text="ASYNC_EXPECTED_SECRET"),
                WorkflowStep.readback_text("ASYNC_READBACK_ID_SECRET", expected_text="ASYNC_READBACK_SECRET"),
            ),
        ))

        result = await runner.run("ASYNC_WORKFLOW_SECRET")
        exported = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in timeline.replay()], sort_keys=True)
        secrets = (
            "ASYNC_WORKFLOW_SECRET", "ASYNC_LOCATE_ID_SECRET", "ASYNC_ACTION_ID_SECRET",
            "ASYNC_WAIT_ID_SECRET", "ASYNC_READBACK_ID_SECRET", "ASYNC_ROLE_SECRET",
            "ASYNC_LOCATOR_SECRET", "ASYNC_INPUT_TEXT_SECRET", "ASYNC_INPUT_VALUE_SECRET",
            "ASYNC_EXPECTED_SECRET", "ASYNC_READBACK_SECRET", "ASYNC_PAGE_BODY_SECRET",
            "ASYNC_TITLE_SECRET", "ASYNC_URL_SECRET", "ASYNC_ORIGIN_SECRET", "87654321",
            "safari", "ASYNC_REF_IDENTIFIER_SECRET", "ASYNC_SCREENSHOT_SECRET", "ASYNC_OCR_SECRET",
            "ASYNC_IMAGE_BYTES_SECRET", "ASYNC_PASSWORD_SECRET", "ASYNC_CHAT_SECRET", "ASYNC_ERROR_SECRET",
        )
        self.assertEqual(result.state, "completed")
        for secret in secrets:
            self.assertNotIn(secret, exported)
            self.assertNotIn(secret, replayed)
        result_json = json.dumps(result.as_dict(), sort_keys=True)
        for secret in (
            "ASYNC_ROLE_SECRET", "ASYNC_LOCATOR_SECRET", "ASYNC_INPUT_TEXT_SECRET",
            "ASYNC_INPUT_VALUE_SECRET", "ASYNC_EXPECTED_SECRET", "ASYNC_READBACK_SECRET",
            "ASYNC_PAGE_BODY_SECRET", "ASYNC_TITLE_SECRET", "ASYNC_URL_SECRET",
            "ASYNC_ORIGIN_SECRET", "ASYNC_REF_IDENTIFIER_SECRET", "ASYNC_ERROR_SECRET",
        ):
            self.assertNotIn(secret, result_json)

        full_timeline = OperationTimeline()
        for _ in range(MAX_EVENTS):
            full_timeline.record_browser_call(
                call_kind="snapshot", step_kind="locate", duration_ms=0, state="transport_returned"
            )
        full_fake = FakeBrowserMCP()
        full_runner, full_transport, _ = self.make_runner(full_fake, timeline=full_timeline)
        full_runner.register(BrowserWorkflow(
            "full_recorder",
            "chrome",
            17,
            (WorkflowStep.act("act", role="textbox", label="Search", action="click"),),
        ))
        full_result = await full_runner.run("full_recorder")
        self.assertEqual(full_result.state, "completed")
        self.assertEqual(len(full_fake.action_calls), 1)
        self.assertEqual(len(full_transport.calls), 2)
        self.assertEqual(len(full_timeline), MAX_EVENTS)

        failing_timeline = OperationTimeline()
        failing_fake = FakeBrowserMCP()
        failing_runner, failing_transport, _ = self.make_runner(failing_fake, timeline=failing_timeline)
        failing_runner.register(BrowserWorkflow(
            "failing_recorder",
            "chrome",
            17,
            (WorkflowStep.act("act", role="textbox", label="Search", action="click"),),
        ))
        with patch.object(
            OperationTimeline,
            "record_browser_call",
            side_effect=RuntimeError("ASYNC_RECORDER_SECRET"),
        ):
            failing_result = await failing_runner.run("failing_recorder")
        self.assertEqual(failing_result.state, "completed")
        self.assertEqual(len(failing_fake.action_calls), 1)
        self.assertEqual(len(failing_transport.calls), 2)
        self.assertEqual(len(failing_timeline), 0)


if __name__ == "__main__":
    unittest.main()
