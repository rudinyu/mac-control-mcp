"""Offline contract tests for the caller-owned browser workflow runner."""

from __future__ import annotations

import asyncio
import json
import sys
import unittest
from unittest.mock import patch
from pathlib import Path
from typing import Any, Mapping
from urllib.parse import urlsplit, urlunsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_browser_workflow import (
    AsyncBrowserVisibleContentReader,
    AsyncBrowserWorkflowRunner,
    BrowserVisibleContentReader,
    BrowserWorkflow,
    BrowserWorkflowRunner,
    Locator,
    MAX_VISIBLE_CONTENT_PAGES,
    MAX_VISIBLE_CONTENT_TEXT_CHARS,
    _MAX_SNAPSHOT_CHANGE_OBSERVATIONS,
    VisibleContentReadError,
    WorkflowDefinitionError,
    WorkflowStep,
)
from clients.maccontrol_operation_timeline import MAX_EVENTS, OperationTimeline


_NAVIGATION_URL_SECRET = (
    "https://nav.example.test/path/NAVIGATION_PATH_SECRET?NAVIGATION_QUERY_SECRET=1"
    "#NAVIGATION_FRAGMENT_SECRET"
)


def _navigation_response(
    url: str = _NAVIGATION_URL_SECRET,
    *,
    browser: str = "chrome",
    tab_id: int = 17,
    **overrides: Any,
) -> dict[str, Any]:
    parsed_url = urlsplit(url)
    redacted_url = urlunsplit((parsed_url.scheme, parsed_url.netloc, parsed_url.path, "", ""))
    evidence: dict[str, Any] = {
        "browser": browser,
        "source": "synthetic",
        "connected": True,
        "busy": False,
        "owner_active": False,
        "tab_id": tab_id,
        "url": redacted_url,
        "delivered": True,
        "outcome_unknown": False,
        "verified": False,
        "user_action_required": False,
        "message": "SYNTHETIC_NAVIGATION_RESPONSE_SECRET",
    }
    evidence.update(overrides)
    return {"isError": False, "structuredContent": evidence, "content": []}


def _action_evidence(**overrides: Any) -> dict[str, Any]:
    evidence: dict[str, Any] = {
        "browser": "chrome",
        "connected": True,
        "user_action_required": False,
        "busy": False,
        "tab_id": 17,
        "action": "click",
        "delivered": False,
        "outcome_unknown": False,
        "verified": False,
        "message": "SYNTHETIC_ACTION_RESPONSE_SECRET",
    }
    evidence.update(overrides)
    return evidence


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
        self.raise_next_snapshot: BaseException | None = None
        self.raise_snapshot_at_count: int | None = None
        self.filled_value: str | None = None
        self.duplicate_target = False
        self.snapshot_browser: str | None = None
        self.snapshot_tab_id: int | None = None
        self.omit_snapshot_browser = False
        self.omit_snapshot_busy = False
        self.omit_snapshot_title = False
        self.malformed_item = False
        self.truncated_snapshot = False
        self.visible = True
        self.action_result: dict[str, Any] | None = None
        self.raise_action: BaseException | None = None
        self.navigation_result: dict[str, Any] | None = None
        self.navigation_is_error = False
        self.raise_navigation: BaseException | None = None
        self.navigation_calls: list[dict[str, Any]] = []
        self.clock: FakeClock | None = None
        self.advance_on_action_seconds = 0.0
        self.target_role = "textbox"
        self.target_text = "Search"
        self.target_appears_after_snapshot_count: int | None = None
        self.target_disappears_after_snapshot_count: int | None = None
        self.page_url = "https://private.example.test/form?token=do-not-return"
        self.page_title = "Private synthetic form"
        self.page_content = "Saved: private synthetic value"
        self.action_message = "Sensitive form value must not escape this fake response."
        self.ref_value: str | None = None
        self.extra_snapshot_evidence: dict[str, Any] = {}
        self.extra_action_evidence: dict[str, Any] = {}
        self.content_pages: dict[str | None, Mapping[str, Any]] | None = None
        self.content_pages_by_scan: list[dict[str | None, Mapping[str, Any]]] | None = None
        self.content_scan_count = 0
        self.active_content_scan_index = 0
        self.error_content_cursor: str | None = None
        self.snapshot_items_sequence: list[list[dict[str, Any]]] | None = None
        self.extra_snapshot_items: list[dict[str, Any]] = []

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
            if self.raise_next_snapshot is not None:
                error, self.raise_next_snapshot = self.raise_next_snapshot, None
                raise error
            if self.raise_snapshot_at_count == self.snapshot_count:
                self.raise_snapshot_at_count = None
                raise RuntimeError("SYNTHETIC_SNAPSHOT_TRANSPORT_ERROR")
            if self.error_next_snapshot:
                self.error_next_snapshot = False
                return {"isError": True, "content": [{"text": "SYNTHETIC_MCP_ERROR"}]}
            if (self.error_content_cursor is not None and
                    arguments.get("content_cursor") == self.error_content_cursor):
                return {"isError": True, "content": [{"text": "SYNTHETIC_EXPIRED_CURSOR_ERROR"}]}
            ref = self.ref_value or f"mc-{self.snapshot_count:032x}"
            self.snapshot_refs.append(ref)
            target_visible = (
                self.target_appears_after_snapshot_count is None or
                self.snapshot_count >= self.target_appears_after_snapshot_count
            ) and (
                self.target_disappears_after_snapshot_count is None or
                self.snapshot_count < self.target_disappears_after_snapshot_count
            )
            if self.snapshot_items_sequence is not None:
                selected = self.snapshot_items_sequence[
                    min(self.snapshot_count - 1, len(self.snapshot_items_sequence) - 1)
                ]
                items = [dict(item) for item in selected]
                for item_index, item in enumerate(items):
                    item["ref"] = ref if item_index == 0 else f"mc-{self.snapshot_count + 200 + item_index:032x}"
            else:
                items = (
                    [{"role": self.target_role, "text": self.target_text,
                      "tag": "input", "type": "text", "disabled": False, "ref": ref}]
                    if target_visible else []
                )
            if self.duplicate_target and target_visible:
                items.append({"role": self.target_role, "text": self.target_text, "tag": "input",
                              "type": "text", "disabled": False,
                              "ref": f"mc-{self.snapshot_count + 100:032x}"})
            if self.malformed_item:
                items.append({"text": self.target_text})
            items.extend(
                {
                    **item,
                    "ref": f"mc-{self.snapshot_count + 300 + item_index:032x}",
                }
                for item_index, item in enumerate(self.extra_snapshot_items)
            )
            evidence: dict[str, Any] = {
                "source": f"{arguments['browser']}-web-extension",
                "connected": True,
                "user_action_required": False,
                "busy": False,
                "owner_active": False,
                "tab_id": self.snapshot_tab_id if self.snapshot_tab_id is not None else arguments["tab_id"],
                "url": self.page_url,
                "title": self.page_title,
                "items": items,
                "truncated": self.truncated_snapshot,
                "message": "Synthetic snapshot response.",
            }
            if self.omit_snapshot_title:
                evidence.pop("title")
            if self.omit_snapshot_busy:
                evidence.pop("busy")
            if not self.omit_snapshot_browser:
                evidence["browser"] = self.snapshot_browser or arguments["browser"]
            if arguments.get("include_content") is True:
                selected_content_pages = self.content_pages
                if self.content_pages_by_scan is not None:
                    if arguments.get("content_cursor") is None:
                        self.active_content_scan_index = min(
                            self.content_scan_count, len(self.content_pages_by_scan) - 1
                        )
                        self.content_scan_count += 1
                    selected_content_pages = self.content_pages_by_scan[self.active_content_scan_index]
                if selected_content_pages is None:
                    evidence["content"] = ([{"type": "paragraph", "text": self.page_content}]
                                            if self.visible and self.filled_value is not None else [])
                    evidence["content_truncated"] = False
                else:
                    page = selected_content_pages.get(arguments.get("content_cursor"))
                    if page is None:
                        raise AssertionError("unexpected content cursor in synthetic test")
                    evidence["content"] = page.get("content", [])
                    for field in ("content_truncated", "next_content_cursor"):
                        if field in page:
                            evidence[field] = page[field]
            evidence.update(self.extra_snapshot_evidence)
            return {"isError": False, "structuredContent": evidence, "content": []}
        if tool == "mac_browser_navigate":
            self.navigation_calls.append(arguments)
            if self.raise_navigation is not None:
                error, self.raise_navigation = self.raise_navigation, None
                raise error
            if self.navigation_result is not None:
                return {
                    "isError": self.navigation_is_error,
                    "structuredContent": dict(self.navigation_result),
                    "content": [],
                }
            return _navigation_response(
                arguments["url"], browser=arguments["browser"], tab_id=arguments["tab_id"]
            )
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


def _visible_reader_pages(cursor: str) -> dict[str | None, Mapping[str, Any]]:
    return {
        None: {
            "content": [{"type": "heading", "text": "READER_FIRST_TEXT_SECRET"}],
            "content_truncated": True,
            "next_content_cursor": cursor,
        },
        cursor: {
            "content": [{"type": "paragraph", "text": "READER_SECOND_TEXT_SECRET"}],
            "content_truncated": False,
        },
    }


class BrowserWorkflowTests(unittest.TestCase):
    def make_runner(
        self,
        fake: FakeBrowserMCP,
        clock: FakeClock | None = None,
        *,
        timeline: OperationTimeline | None = None,
    ) -> BrowserWorkflowRunner:
        clock = clock or FakeClock()
        return BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)

    def test_unregister_drops_registered_definition_without_transport_calls(self) -> None:
        fake = FakeBrowserMCP()
        runner = self.make_runner(fake)
        workflow = _form_workflow()
        runner.register(workflow)

        self.assertTrue(runner.unregister("synthetic_form"))
        self.assertFalse(runner.unregister("synthetic_form"))
        self.assertFalse(runner.unregister("missing_workflow"))
        with self.assertRaises(KeyError) as missing:
            runner.run("synthetic_form")
        self.assertEqual(missing.exception.args, ("workflow is not registered",))

        # Re-registering succeeds after the prior registry reference was dropped.
        runner.register(workflow)
        self.assertTrue(runner.unregister("synthetic_form"))
        with self.assertRaises(TypeError):
            runner.unregister(None)  # type: ignore[arg-type]
        self.assertEqual(fake.calls, [])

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

    def test_file_selection_gate_uses_the_action_target_snapshot_and_emits_no_file_data(self) -> None:
        file_label = "FILE_GATE_INPUT_LABEL_PRIVATE"
        filename = "FILE_GATE_FILENAME_PRIVATE"
        path = "FILE_GATE_PATH_PRIVATE"
        payload = "FILE_GATE_BYTES_PRIVATE"
        fake = FakeBrowserMCP()
        fake.extra_snapshot_items = [{
            "role": "file",
            "text": file_label,
            "tag": "input",
            "type": "file",
            "disabled": False,
            "file_selected": True,
        }]
        fake.page_url = f"https://private.example.test/{path}?filename={filename}"
        fake.page_title = filename
        fake.action_message = payload
        timeline = OperationTimeline()
        runner = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "file_selection_gate",
            "chrome",
            17,
            (WorkflowStep.act(
                "submit", role="textbox", label="Search", action="click",
                require_file_selected=Locator("file", file_label),
            ),),
        ))

        result = runner.run("file_selection_gate")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "dispatched_unverified")
        self.assertEqual(result.steps[0].match_count, 1)
        self.assertEqual(fake.snapshot_count, 1)
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_action",
        ])
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[0])
        serialized = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
        for secret in (file_label, filename, path, payload, fake.snapshot_refs[0]):
            self.assertNotIn(secret, serialized)

    def test_file_selection_gate_fails_closed_for_unconfirmed_or_ambiguous_evidence(self) -> None:
        file_label = "FILE_GATE_FAIL_LABEL_PRIVATE"
        scenarios = (
            "false", "missing", "wrong_type", "not_file", "ambiguous", "truncated",
            "wrong_browser", "wrong_tab", "missing_match", "file_metadata",
        )
        expected_reasons = {
            "false": "file_selection_unconfirmed",
            "missing": "file_selection_unconfirmed",
            "wrong_type": "snapshot_unavailable",
            "not_file": "snapshot_unavailable",
            "ambiguous": "file_input_ambiguous",
            "truncated": "snapshot_unavailable",
            "wrong_browser": "snapshot_unavailable",
            "wrong_tab": "snapshot_unavailable",
            "missing_match": "file_selection_unconfirmed",
            "file_metadata": "snapshot_unavailable",
        }
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                file_item: dict[str, Any] = {
                    "role": "file", "text": file_label, "tag": "input", "type": "file",
                    "disabled": False, "file_selected": True,
                }
                if scenario == "false":
                    file_item["file_selected"] = False
                elif scenario == "missing":
                    file_item.pop("file_selected")
                elif scenario == "wrong_type":
                    file_item["file_selected"] = 1
                elif scenario == "not_file":
                    file_item.pop("type")
                    file_item["tag"] = "button"
                elif scenario == "ambiguous":
                    fake.extra_snapshot_items = [dict(file_item), dict(file_item)]
                elif scenario == "truncated":
                    fake.truncated_snapshot = True
                elif scenario == "wrong_browser":
                    fake.snapshot_browser = "firefox"
                elif scenario == "wrong_tab":
                    fake.snapshot_tab_id = 18
                elif scenario == "missing_match":
                    file_item["text"] = "DIFFERENT_FILE_INPUT_LABEL"
                elif scenario == "file_metadata":
                    file_item["file_count"] = "FILE_GATE_PRIVATE_FILE_COUNT_SENTINEL"
                    file_item["files"] = [{
                        "name": "FILE_GATE_PRIVATE_FILENAME_SENTINEL",
                        "path": "FILE_GATE_PRIVATE_PATH_SENTINEL",
                        "bytes": "FILE_GATE_PRIVATE_BYTES_SENTINEL",
                    }]
                if scenario != "ambiguous":
                    fake.extra_snapshot_items = [file_item]
                timeline = OperationTimeline()
                runner = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"file_gate_{scenario}", "chrome", 17,
                    (WorkflowStep.act(
                        "submit", role="textbox", label="Search", action="click",
                        require_file_selected=Locator("file", file_label),
                    ),),
                ))

                result = runner.run(f"file_gate_{scenario}")

                self.assertEqual(result.state, "stopped")
                self.assertEqual(result.stop_reason, expected_reasons[scenario])
                expected_state = "failed" if expected_reasons[scenario] == "snapshot_unavailable" else expected_reasons[scenario]
                self.assertEqual(result.steps[0].state, expected_state)
                self.assertEqual(fake.snapshot_count, 1)
                self.assertEqual(fake.action_calls, [])
                self.assertEqual([name for name, _, _ in fake.calls], ["mac_browser_snapshot"])
                serialized = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
                for secret in (
                    file_label, "FILE_GATE_PRIVATE_FILENAME_SENTINEL",
                    "FILE_GATE_PRIVATE_PATH_SENTINEL", "FILE_GATE_PRIVATE_BYTES_SENTINEL",
                    "FILE_GATE_PRIVATE_FILE_COUNT_SENTINEL", "file_count",
                ):
                    self.assertNotIn(secret, serialized)

    def test_file_selection_gate_json_is_opt_in_and_backward_compatible(self) -> None:
        legacy = BrowserWorkflow(
            "legacy_action", "chrome", 17,
            (WorkflowStep.act("submit", role="button", label="Upload", action="click"),),
        )
        legacy_json = legacy.to_json(include_sensitive_text=True)
        legacy_restored = BrowserWorkflow.from_json(legacy_json, tab_id=19)
        self.assertIsNone(legacy_restored.steps[0].require_file_selected)
        self.assertEqual(legacy_restored.to_json(include_sensitive_text=True), legacy_json)

        gate_locator = Locator("file", "FILE_GATE_JSON_LABEL_PRIVATE")
        gated = BrowserWorkflow(
            "gated_action", "chrome", 17,
            (WorkflowStep.act(
                "submit", role="button", label="Upload", action="click",
                require_file_selected=gate_locator,
            ),),
        )
        with self.assertRaises(WorkflowDefinitionError):
            gated.to_json()
        encoded = gated.to_json(include_sensitive_text=True)
        payload = json.loads(encoded)
        self.assertEqual(payload["steps"][0]["require_file_selected"], {
            "role": "file", "label": gate_locator.label,
        })
        restored = BrowserWorkflow.from_json(encoded, tab_id=20)
        self.assertEqual(restored.steps[0].require_file_selected, gate_locator)
        self.assertEqual(restored.to_json(include_sensitive_text=True), encoded)

        malformed = json.loads(encoded)
        malformed["steps"][0]["require_file_selected"] = {"role": "file", "label": "x", "extra": "x"}
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(json.dumps(malformed), tab_id=17)

    def test_file_selection_gate_rejects_a_locator_with_a_non_file_role(self) -> None:
        fake = FakeBrowserMCP()
        runner = self.make_runner(fake)
        workflow = BrowserWorkflow(
            "wrong_file_gate_role", "chrome", 17,
            (WorkflowStep.act(
                "submit", role="button", label="Upload", action="click",
                require_file_selected=Locator("button", "Choose a test file"),
            ),),
        )

        with self.assertRaises(WorkflowDefinitionError):
            runner.register(workflow)

        self.assertEqual(fake.calls, [])

    def test_wait_for_file_selected_polls_complete_snapshots_without_dispatch_or_file_data(self) -> None:
        label = "WAIT_FILE_SELECTED_LABEL_PRIVATE"
        filename = "WAIT_FILE_SELECTED_FILENAME_PRIVATE"
        path = "WAIT_FILE_SELECTED_PATH_PRIVATE"
        file_item = {
            "role": "file", "text": label, "tag": "input", "type": "file",
            "disabled": False,
        }
        fake = FakeBrowserMCP()
        fake.snapshot_items_sequence = [
            [{**file_item, "file_selected": False}],
            [{**file_item, "file_selected": True}],
        ]
        fake.page_url = f"https://private.example.test/{path}?filename={filename}"
        fake.page_title = filename
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = self.make_runner(fake, clock, timeline=timeline)
        runner.register(BrowserWorkflow(
            "wait_file_selected", "chrome", 17,
            (WorkflowStep.wait_for_file_selected(
                "selected", Locator("file", label), timeout_ms=200, poll_interval_ms=25,
            ),),
        ))

        result = runner.run("wait_file_selected")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "observed")
        self.assertIs(result.steps[0].observed, True)
        self.assertNotIn("match_count", result.steps[0].as_dict())
        self.assertNotIn("observation_count", result.steps[0].as_dict())
        self.assertEqual(clock.now, 0.025)
        self.assertEqual(fake.snapshot_count, 2)
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertTrue(all("include_content" not in arguments for _, arguments, _ in fake.calls))
        events = tuple(timeline.replay())
        self.assertEqual(len(events), 2)
        self.assertTrue(all(
            event.call_kind == "snapshot" and
            event.step_kind == "wait_for_file_selected" and
            event.action is None
            for event in events
        ))
        serialized = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
        for secret in (label, filename, path, "file_count", "bytes", "contents"):
            self.assertNotIn(secret, serialized)
        self.assertNotIn('"file_selected":', serialized)

    def test_wait_for_file_selected_fails_closed_without_mutations(self) -> None:
        label = "WAIT_FILE_SELECTED_FAILURE_LABEL_PRIVATE"
        scenarios = (
            "timeout", "ambiguous", "missing", "no_match", "not_file", "wrong_type",
            "truncated", "wrong_browser", "wrong_tab", "mcp_error", "transport_error",
            "cancelled", "file_metadata",
        )
        expected_reasons = {
            "timeout": "condition_timeout",
            "ambiguous": "ambiguous",
            "missing": "file_selection_unconfirmed",
            "no_match": "file_selection_unconfirmed",
            "not_file": "file_selection_unconfirmed",
            "wrong_type": "snapshot_unavailable",
            "truncated": "snapshot_unavailable",
            "wrong_browser": "snapshot_unavailable",
            "wrong_tab": "snapshot_unavailable",
            "mcp_error": "snapshot_unavailable",
            "transport_error": "transport_error",
            "cancelled": "cancelled",
            "file_metadata": "snapshot_unavailable",
        }
        expected_states = {
            "timeout": "condition_timeout",
            "ambiguous": "ambiguous",
            "missing": "file_selection_unconfirmed",
            "no_match": "file_selection_unconfirmed",
            "not_file": "file_selection_unconfirmed",
            "wrong_type": "failed",
            "truncated": "failed",
            "wrong_browser": "failed",
            "wrong_tab": "failed",
            "mcp_error": "failed",
            "transport_error": "failed",
            "cancelled": "cancelled",
            "file_metadata": "failed",
        }
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                file_item: dict[str, Any] = {
                    "role": "file", "text": label, "tag": "input", "type": "file",
                    "disabled": False, "file_selected": False,
                }
                fake = FakeBrowserMCP()
                if scenario == "ambiguous":
                    fake.snapshot_items_sequence = [[dict(file_item), dict(file_item)]]
                elif scenario == "missing":
                    file_item.pop("file_selected")
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "no_match":
                    fake.snapshot_items_sequence = [[]]
                elif scenario == "not_file":
                    file_item.pop("type")
                    file_item["tag"] = "button"
                    file_item.pop("file_selected")
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "wrong_type":
                    file_item["file_selected"] = 1
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "truncated":
                    fake.truncated_snapshot = True
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "wrong_browser":
                    fake.snapshot_browser = "chrome"
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "wrong_tab":
                    fake.snapshot_tab_id = 18
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "mcp_error":
                    fake.error_next_snapshot = True
                elif scenario == "transport_error":
                    fake.raise_next_snapshot = RuntimeError("WAIT_FILE_SELECTED_TRANSPORT_SECRET")
                elif scenario == "file_metadata":
                    file_item["file_count"] = "WAIT_FILE_SELECTED_COUNT_SECRET"
                    file_item["files"] = [{
                        "name": "WAIT_FILE_SELECTED_FILENAME_SECRET",
                        "path": "WAIT_FILE_SELECTED_PATH_SECRET",
                        "bytes": "WAIT_FILE_SELECTED_BYTES_SECRET",
                    }]
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "timeout":
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "cancelled":
                    fake.snapshot_items_sequence = [[file_item]]
                timeline = OperationTimeline()
                clock = FakeClock()
                runner = self.make_runner(fake, clock, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"wait_file_selected_{scenario}", "firefox", 22,
                    (WorkflowStep.wait_for_file_selected(
                        "selected", Locator("file", label), timeout_ms=50, poll_interval_ms=25,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = runner.run(f"wait_file_selected_{scenario}", cancelled=cancelled)

                self.assertEqual(result.state, "stopped")
                self.assertEqual(result.stop_reason, expected_reasons[scenario])
                self.assertEqual(result.steps[0].state, expected_states[scenario])
                self.assertEqual(fake.action_calls, [])
                self.assertTrue(all(name == "mac_browser_snapshot" for name, _, _ in fake.calls))
                serialized = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
                for secret in (
                    label, "WAIT_FILE_SELECTED_TRANSPORT_SECRET", "WAIT_FILE_SELECTED_COUNT_SECRET",
                    "WAIT_FILE_SELECTED_FILENAME_SECRET", "WAIT_FILE_SELECTED_PATH_SECRET",
                    "WAIT_FILE_SELECTED_BYTES_SECRET", "file_count", "files",
                ):
                    self.assertNotIn(secret, serialized)
                self.assertTrue(all(
                    event.call_kind == "snapshot" and
                    event.step_kind == "wait_for_file_selected" and
                    event.action is None
                    for event in timeline.replay()
                ))
                if scenario in {"ambiguous", "missing", "no_match", "not_file", "wrong_type",
                                "truncated", "wrong_browser", "wrong_tab", "mcp_error",
                                "transport_error", "file_metadata"}:
                    self.assertEqual(fake.snapshot_count, 1)
                if scenario == "timeout":
                    self.assertEqual(fake.snapshot_count, 2)
                    self.assertIs(result.steps[0].observed, False)
                if scenario == "cancelled":
                    self.assertEqual(fake.snapshot_count, 1)

    def test_wait_for_file_selected_json_is_opt_in_and_preserves_legacy_workflows(self) -> None:
        legacy = BrowserWorkflow(
            "legacy_wait", "chrome", 17,
            (WorkflowStep.wait_for_locator("wait", role="file", label="Upload"),),
        )
        legacy_json = legacy.to_json(include_sensitive_text=True)
        self.assertEqual(
            BrowserWorkflow.from_json(legacy_json, tab_id=17).to_json(include_sensitive_text=True),
            legacy_json,
        )

        label = "WAIT_FILE_SELECTED_JSON_LABEL_PRIVATE"
        workflow = BrowserWorkflow(
            "file_selected_json", "safari", 52,
            (WorkflowStep.wait_for_file_selected(
                "selected", Locator("file", label), timeout_ms=10_000, poll_interval_ms=250,
            ),),
        )
        with self.assertRaises(WorkflowDefinitionError):
            workflow.to_json()
        encoded = workflow.to_json(include_sensitive_text=True)
        payload = json.loads(encoded)
        self.assertEqual(payload["steps"][0], {
            "kind": "wait_for_file_selected",
            "locator": {"label": label, "role": "file"},
            "poll_interval_ms": 250,
            "step_id": "selected",
            "timeout_ms": 10_000,
        })
        restored = BrowserWorkflow.from_json(encoded, tab_id=53)
        self.assertEqual(restored.steps[0], workflow.steps[0])
        self.assertEqual(restored.to_json(include_sensitive_text=True), encoded)

        malformed = json.loads(encoded)
        malformed["steps"][0]["present"] = True
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(json.dumps(malformed), tab_id=17)

        wrong_role = BrowserWorkflow(
            "file_selected_wrong_role", "chrome", 17,
            (WorkflowStep.wait_for_file_selected("selected", Locator("button", label)),),
        )
        with self.assertRaises(WorkflowDefinitionError):
            self.make_runner(FakeBrowserMCP()).register(wrong_role)

    def test_action_zero_match_still_stops_when_skip_if_missing_is_default(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_appears_after_snapshot_count = 99
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "default_action_missing", "chrome", 17,
            (WorkflowStep.act("act", role="textbox", label="Search", action="click"),),
        ))

        result = runner.run("default_action_missing")

        self.assertEqual(result.stop_reason, "not_found")
        self.assertEqual(result.steps[0].state, "not_found")
        self.assertEqual(result.steps[0].match_count, 0)
        self.assertEqual(fake.action_calls, [])

    def test_action_skip_if_missing_skips_without_dispatch_and_continues(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_text = "ACTION_SKIP_LABEL_SENTINEL"
        fake.target_appears_after_snapshot_count = 99
        timeline = OperationTimeline()
        runner = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "skip_missing_action", "chrome", 17,
            (
                WorkflowStep.act(
                    "conditional", role="textbox", label="ACTION_SKIP_LABEL_SENTINEL",
                    action="click", skip_if_missing=True,
                ),
                WorkflowStep.wait_for_locator(
                    "confirm_absent", role="textbox", label="ACTION_SKIP_LABEL_SENTINEL",
                    present=False,
                ),
            ),
        ))

        result = runner.run("skip_missing_action")

        self.assertEqual(result.state, "completed")
        self.assertEqual([step.state for step in result.steps], ["skipped", "observed"])
        self.assertEqual([step.match_count for step in result.steps], [0, 0])
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertEqual([event.step_kind for event in timeline.replay()], [
            "action", "wait_for_locator",
        ])
        self.assertNotIn("ACTION_SKIP_LABEL_SENTINEL", timeline.to_json())
        self.assertNotIn("ACTION_SKIP_LABEL_SENTINEL", json.dumps(result.as_dict(), sort_keys=True))

    def test_action_skip_if_missing_dispatches_once_for_one_fresh_match(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_text = "ACTION_SKIP_MATCH_LABEL_SENTINEL"
        timeline = OperationTimeline()
        runner = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "conditional_action_match", "safari", 29,
            (WorkflowStep.act(
                "conditional", role="textbox", label="ACTION_SKIP_MATCH_LABEL_SENTINEL",
                action="click", skip_if_missing=True,
            ),),
        ))

        result = runner.run("conditional_action_match")

        self.assertEqual(result.steps[0].state, "dispatched_unverified")
        self.assertEqual(result.steps[0].match_count, 1)
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[0])
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_action",
        ])
        self.assertNotIn("ACTION_SKIP_MATCH_LABEL_SENTINEL", timeline.to_json())
        self.assertNotIn("ACTION_SKIP_MATCH_LABEL_SENTINEL", json.dumps(result.as_dict(), sort_keys=True))

    def test_action_skip_if_missing_fails_closed_for_ambiguity_invalid_snapshot_cancel_and_errors(self) -> None:
        scenarios = ("ambiguous", "truncated", "malformed", "mismatched", "mcp_error", "timeout", "transport_error", "cancelled")
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.target_text = "ACTION_SKIP_FAILURE_LABEL_SENTINEL"
                if scenario == "ambiguous":
                    fake.duplicate_target = True
                elif scenario == "truncated":
                    fake.truncated_snapshot = True
                elif scenario == "malformed":
                    fake.malformed_item = True
                elif scenario == "mismatched":
                    fake.snapshot_browser = "firefox"
                elif scenario == "mcp_error":
                    fake.error_next_snapshot = True
                elif scenario == "timeout":
                    fake.raise_next_snapshot = TimeoutError("ACTION_SKIP_TIMEOUT_SENTINEL")
                elif scenario == "transport_error":
                    fake.raise_next_snapshot = RuntimeError("ACTION_SKIP_TRANSPORT_ERROR_SENTINEL")
                timeline = OperationTimeline()
                runner = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"skip_failure_{scenario}", "chrome", 17,
                    (WorkflowStep.act(
                        "conditional", role="textbox", label="ACTION_SKIP_FAILURE_LABEL_SENTINEL",
                        action="click", skip_if_missing=True,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = runner.run(f"skip_failure_{scenario}", cancelled=cancelled)

                expected_reason = {
                    "ambiguous": "ambiguous",
                    "truncated": "snapshot_unavailable",
                    "malformed": "snapshot_unavailable",
                    "mismatched": "snapshot_unavailable",
                    "mcp_error": "snapshot_unavailable",
                    "timeout": "timeout",
                    "transport_error": "transport_error",
                    "cancelled": "cancelled",
                }[scenario]
                expected_state = {
                    "ambiguous": "ambiguous",
                    "truncated": "failed",
                    "malformed": "failed",
                    "mismatched": "failed",
                    "mcp_error": "failed",
                    "timeout": "timed_out",
                    "transport_error": "failed",
                    "cancelled": "cancelled",
                }[scenario]
                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, expected_state)
                self.assertEqual(fake.action_calls, [])
                self.assertEqual(len(fake.calls), 1)
                self.assertEqual(fake.calls[0][0], "mac_browser_snapshot")
                self.assertNotIn("ACTION_SKIP_FAILURE_LABEL_SENTINEL", timeline.to_json())
                self.assertNotIn("ACTION_SKIP_TIMEOUT_SENTINEL", timeline.to_json())
                self.assertNotIn("ACTION_SKIP_TRANSPORT_ERROR_SENTINEL", timeline.to_json())
                self.assertNotIn("ACTION_SKIP_FAILURE_LABEL_SENTINEL", json.dumps(result.as_dict(), sort_keys=True))

    def test_skip_if_missing_requires_exact_bool_and_only_applies_to_action(self) -> None:
        fake = FakeBrowserMCP()
        runner = self.make_runner(fake)
        for value in (None, 0, 1, "true"):
            with self.subTest(value=value):
                with self.assertRaises(WorkflowDefinitionError):
                    runner.register(BrowserWorkflow(
                        f"invalid_skip_{type(value).__name__}", "chrome", 17,
                        (WorkflowStep.act(
                            "conditional", role="textbox", label="Search", action="click",
                            skip_if_missing=value,
                        ),),
                    ))
        with self.assertRaises(WorkflowDefinitionError):
            runner.register(BrowserWorkflow(
                "skip_on_locate", "chrome", 17,
                (WorkflowStep(
                    step_id="locate", kind="locate", locator=Locator("button", "Search"),
                    skip_if_missing=True,
                ),),
            ))
        self.assertEqual(fake.calls, [])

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

    def test_wait_for_text_absence_waits_for_complete_paginated_disappearance(self) -> None:
        cursor = "bcp-" + "e" * 48
        expected = "WAIT_TEXT_ABSENCE_EXPECTED_SENTINEL"
        fake = FakeBrowserMCP()
        fake.content_pages_by_scan = [
            {
                None: {
                    "content": [{"type": "paragraph", "text": "first page only"}],
                    "content_truncated": True,
                    "next_content_cursor": cursor,
                },
                cursor: {
                    "content": [{"type": "paragraph", "text": expected}],
                    "content_truncated": False,
                },
            },
            {
                None: {
                    "content": [{"type": "paragraph", "text": "text is gone"}],
                    "content_truncated": True,
                    "next_content_cursor": cursor,
                },
                cursor: {
                    "content": [{"type": "paragraph", "text": "still absent"}],
                    "content_truncated": False,
                },
            },
        ]
        clock = FakeClock()
        timeline = OperationTimeline()
        runner = self.make_runner(fake, clock, timeline=timeline)
        runner.register(BrowserWorkflow(
            "wait_for_text_absence", "chrome", 17,
            (WorkflowStep.wait_for_text(
                "wait", expected_text=expected, timeout_ms=200,
                poll_interval_ms=25, present=False,
            ),),
        ))

        result = runner.run("wait_for_text_absence")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "observed")
        self.assertIs(result.steps[0].observed, False)
        self.assertEqual(fake.content_scan_count, 2)
        self.assertEqual(fake.snapshot_count, 4)
        self.assertEqual(clock.now, 0.025)
        self.assertEqual(fake.action_calls, [])
        snapshot_calls = [arguments for name, arguments, _ in fake.calls if name == "mac_browser_snapshot"]
        self.assertEqual(len(snapshot_calls), 4)
        self.assertTrue(all(arguments["include_content"] is True for arguments in snapshot_calls))
        self.assertEqual(
            [arguments.get("content_cursor") for arguments in snapshot_calls],
            [None, cursor, None, cursor],
        )
        self.assertTrue(all(event.call_kind == "snapshot" for event in timeline.replay()))
        for secret in (expected, cursor, "still absent"):
            self.assertNotIn(secret, timeline.to_json())
            self.assertNotIn(secret, json.dumps(result.as_dict(), sort_keys=True))

    def test_wait_for_text_default_presence_and_absence_wait_timeout_keep_last_observation(self) -> None:
        expected = "WAIT_TEXT_PRESENCE_EXPECTED_SENTINEL"
        fake = FakeBrowserMCP()
        fake.content_pages_by_scan = [
            {None: {"content": [], "content_truncated": False}},
            {None: {
                "content": [{"type": "paragraph", "text": expected}],
                "content_truncated": False,
            }},
        ]
        clock = FakeClock()
        runner = self.make_runner(fake, clock)
        runner.register(BrowserWorkflow(
            "wait_for_text_default_presence", "chrome", 17,
            (WorkflowStep.wait_for_text(
                "wait", expected_text=expected, timeout_ms=200, poll_interval_ms=25,
            ),),
        ))

        result = runner.run("wait_for_text_default_presence")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "observed")
        self.assertIs(result.steps[0].observed, True)
        self.assertEqual(fake.snapshot_count, 2)
        self.assertEqual(clock.now, 0.025)
        self.assertEqual(fake.action_calls, [])

        still_present = FakeBrowserMCP()
        still_present.content_pages = {
            None: {
                "content": [{"type": "paragraph", "text": expected}],
                "content_truncated": False,
            },
        }
        timeout_clock = FakeClock()
        timeout_runner = self.make_runner(still_present, timeout_clock)
        timeout_runner.register(BrowserWorkflow(
            "wait_for_text_absence_timeout", "chrome", 17,
            (WorkflowStep.wait_for_text(
                "wait", expected_text=expected, timeout_ms=50,
                poll_interval_ms=25, present=False,
            ),),
        ))

        timeout_result = timeout_runner.run("wait_for_text_absence_timeout")

        self.assertEqual(timeout_result.stop_reason, "condition_timeout")
        self.assertEqual(timeout_result.steps[0].state, "condition_timeout")
        self.assertIs(timeout_result.steps[0].observed, True)
        self.assertEqual(still_present.snapshot_count, 2)
        self.assertEqual(still_present.action_calls, [])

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

    def test_visual_fallback_signal_is_preserved_and_stops_without_another_call(self) -> None:
        fake = FakeBrowserMCP()
        fake.action_result = _action_evidence(
            fallback="computer_use_visual",
            message="PRIVATE_RESPONSE_MESSAGE_SENTINEL",
            path="/private/PRIVATE_RESPONSE_PATH_SENTINEL",
            file_name="PRIVATE_RESPONSE_FILENAME_SENTINEL",
            bytes="PRIVATE_RESPONSE_BYTES_SENTINEL",
        )
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "visual_fallback", "chrome", 17,
            (
                WorkflowStep.act("upload", role="textbox", label="Search", action="click"),
                WorkflowStep.act("must_not_run", role="textbox", label="Search", action="click"),
            ),
        ))

        report = runner.run("visual_fallback").as_dict()

        self.assertEqual(report["state"], "stopped")
        self.assertEqual(report["stop_reason"], "visual_fallback_required")
        self.assertEqual(report["steps"][0]["state"], "visual_fallback_required")
        self.assertEqual(report["steps"][0]["fallback"], "computer_use_visual")
        self.assertEqual(report["steps"][0]["delivered"], False)
        self.assertEqual(report["steps"][0]["verified"], False)
        self.assertEqual(report["steps"][1]["state"], "not_run")
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_action",
        ])
        self.assertEqual(fake.snapshot_count, 1)
        self.assertEqual(len(fake.action_calls), 1)
        serialized = json.dumps(report)
        for secret in (
            "PRIVATE_RESPONSE_MESSAGE_SENTINEL",
            "PRIVATE_RESPONSE_PATH_SENTINEL",
            "PRIVATE_RESPONSE_FILENAME_SENTINEL",
            "PRIVATE_RESPONSE_BYTES_SENTINEL",
        ):
            self.assertNotIn(secret, serialized)

    def test_action_without_fallback_remains_not_delivered(self) -> None:
        fake = FakeBrowserMCP()
        fake.action_result = _action_evidence(message="Action was not delivered.")
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "ordinary_not_delivered", "chrome", 17,
            (
                WorkflowStep.act("first", role="textbox", label="Search", action="click"),
                WorkflowStep.act("must_not_run", role="textbox", label="Search", action="click"),
            ),
        ))

        report = runner.run("ordinary_not_delivered").as_dict()

        self.assertEqual(report["stop_reason"], "not_delivered")
        self.assertEqual(report["steps"][0]["state"], "not_delivered")
        self.assertNotIn("fallback", report["steps"][0])
        self.assertEqual(report["steps"][1]["state"], "not_run")
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_action",
        ])

    def test_invalid_or_inconsistent_fallback_evidence_fails_closed(self) -> None:
        for scenario in ("invalid_enum", "delivered_true", "unknown_true", "verified_true", "non_click"):
            with self.subTest(scenario=scenario):
                changes: dict[str, Any] = {"fallback": "computer_use_visual"}
                step_action = "fill_text" if scenario == "non_click" else "click"
                if scenario == "invalid_enum":
                    changes["fallback"] = "unsupported_fallback"
                elif scenario == "delivered_true":
                    changes["delivered"] = True
                elif scenario == "unknown_true":
                    changes["outcome_unknown"] = True
                elif scenario == "verified_true":
                    changes["verified"] = True
                else:
                    changes["action"] = step_action
                fake = FakeBrowserMCP()
                fake.action_result = _action_evidence(**changes)
                runner = self.make_runner(fake)
                runner.register(BrowserWorkflow(
                    f"invalid_fallback_{scenario}", "chrome", 17,
                    (
                        WorkflowStep.act(
                            "first", role="textbox", label="Search", action=step_action,
                            text="NONCLICK_TEST_INPUT_SENTINEL" if scenario == "non_click" else None,
                        ),
                        WorkflowStep.act("must_not_run", role="textbox", label="Search", action="click"),
                    ),
                ))

                report = runner.run(f"invalid_fallback_{scenario}").as_dict()

                self.assertEqual(report["stop_reason"], "outcome_unknown")
                self.assertEqual(report["steps"][0]["state"], "outcome_unknown")
                self.assertIsNone(report["steps"][0]["delivered"])
                self.assertNotIn("fallback", report["steps"][0])
                self.assertEqual(report["steps"][1]["state"], "not_run")
                self.assertEqual([name for name, _, _ in fake.calls], [
                    "mac_browser_snapshot", "mac_browser_action",
                ])
                self.assertNotIn("NONCLICK_TEST_INPUT_SENTINEL", json.dumps(report))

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


    def test_navigation_is_one_unverified_dispatch_then_fresh_read(self) -> None:
        fake = FakeBrowserMCP()
        timeline = OperationTimeline()
        runner = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "navigation_flow",
            "firefox",
            41,
            (
                WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),
                WorkflowStep.locate("verify_page", role="textbox", label="Search"),
            ),
        ))

        result = runner.run("navigation_flow")

        self.assertEqual(result.state, "completed")
        self.assertEqual([step.state for step in result.steps], ["dispatched_unverified", "observed"])
        self.assertIs(result.steps[0].delivered, True)
        self.assertIs(result.steps[0].verified, False)
        self.assertEqual(len(fake.navigation_calls), 1)
        self.assertEqual(fake.navigation_calls[0], {
            "browser": "firefox", "tab_id": 41, "url": _NAVIGATION_URL_SECRET,
        })
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_navigate", "mac_browser_snapshot",
        ])
        self.assertEqual(fake.action_calls, [])
        events = tuple(timeline.replay())
        self.assertEqual([(event.call_kind, event.step_kind, event.action) for event in events], [
            ("action", "navigate", "navigate"), ("snapshot", "locate", None),
        ])
        exported = timeline.to_json()
        report = json.dumps(result.as_dict(), sort_keys=True)
        for sentinel in (
            "NAVIGATION_PATH_SECRET", "NAVIGATION_QUERY_SECRET", "NAVIGATION_FRAGMENT_SECRET",
            "SYNTHETIC_NAVIGATION_RESPONSE_SECRET", "https://nav.example.test",
        ):
            self.assertNotIn(sentinel, exported)
            self.assertNotIn(sentinel, report)

    def test_navigation_authorization_refusal_stops_without_next_step(self) -> None:
        fake = FakeBrowserMCP()
        fake.navigation_result = _navigation_response(
            delivered=False, user_action_required=True,
        )["structuredContent"]
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "navigation_refusal", "chrome", 17,
            (
                WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),
                WorkflowStep.locate("must_not_run", role="textbox", label="Search"),
            ),
        ))

        result = runner.run("navigation_refusal")

        self.assertEqual(result.stop_reason, "user_action_required")
        self.assertEqual(result.steps[0].state, "user_action_required")
        self.assertIs(result.steps[0].delivered, False)
        self.assertIs(result.steps[0].verified, False)
        self.assertEqual(len(fake.navigation_calls), 1)
        self.assertEqual(fake.snapshot_count, 0)
        self.assertEqual([name for name, _, _ in fake.calls], ["mac_browser_navigate"])

    def test_full_timeline_does_not_suppress_navigation_dispatch(self) -> None:
        fake = FakeBrowserMCP()
        timeline = OperationTimeline()
        for _ in range(MAX_EVENTS):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        runner = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "navigation_timeline_full", "chrome", 17,
            (WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),),
        ))

        result = runner.run("navigation_timeline_full")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "dispatched_unverified")
        self.assertEqual(len(fake.navigation_calls), 1)
        self.assertEqual([name for name, _, _ in fake.calls], ["mac_browser_navigate"])
        self.assertEqual(len(timeline), MAX_EVENTS)

    def test_navigation_explicit_not_delivered_stops_without_retry(self) -> None:
        fake = FakeBrowserMCP()
        fake.navigation_result = _navigation_response(
            delivered=False, user_action_required=False,
        )["structuredContent"]
        runner = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "navigation_not_delivered", "chrome", 17,
            (
                WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),
                WorkflowStep.locate("must_not_run", role="textbox", label="Search"),
            ),
        ))

        result = runner.run("navigation_not_delivered")

        self.assertEqual(result.stop_reason, "not_delivered")
        self.assertEqual(result.steps[0].state, "not_delivered")
        self.assertIs(result.steps[0].delivered, False)
        self.assertEqual(len(fake.navigation_calls), 1)
        self.assertEqual(fake.snapshot_count, 0)

    def test_navigation_timeout_unknown_and_invalid_responses_never_retry(self) -> None:
        missing_url = _navigation_response()["structuredContent"]
        missing_url.pop("url")
        unredacted_url = _navigation_response()["structuredContent"]
        unredacted_url["url"] = _NAVIGATION_URL_SECRET
        scenarios: dict[str, tuple[dict[str, Any] | None, BaseException | None, bool, str | None]] = {
            "timeout": (None, TimeoutError("NAVIGATION_TIMEOUT_SECRET"), False, "timeout"),
            "unknown": (
                _navigation_response(delivered=None, outcome_unknown=True)["structuredContent"],
                None, False, None,
            ),
            "browser_mismatch": (
                _navigation_response(browser="safari")["structuredContent"], None, False, None,
            ),
            "tab_mismatch": (
                _navigation_response(tab_id=18)["structuredContent"], None, False, None,
            ),
            "url_mismatch": (
                _navigation_response("https://elsewhere.example.test/path")["structuredContent"],
                None, False, None,
            ),
            "invalid_busy": (
                _navigation_response(busy="not a boolean")["structuredContent"], None, False, None,
            ),
            "invalid_verified": (
                _navigation_response(verified=True)["structuredContent"], None, False, None,
            ),
            "missing_url": (missing_url, None, False, None),
            "unredacted_url": (unredacted_url, None, False, None),
            "is_error": (
                _navigation_response()["structuredContent"], None, True, None,
            ),
        }
        for name, (response, error, is_error, failure_kind) in scenarios.items():
            with self.subTest(scenario=name):
                fake = FakeBrowserMCP()
                fake.navigation_result = response
                fake.raise_navigation = error
                fake.navigation_is_error = is_error
                timeline = OperationTimeline()
                runner = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"navigation_{name}", "chrome", 17,
                    (
                        WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),
                        WorkflowStep.locate("must_not_run", role="textbox", label="Search"),
                    ),
                ))

                result = runner.run(f"navigation_{name}")

                self.assertEqual(result.stop_reason, "outcome_unknown")
                self.assertEqual(result.steps[0].state, "outcome_unknown")
                self.assertIsNone(result.steps[0].delivered)
                self.assertIsNone(result.steps[0].verified)
                self.assertEqual(len(fake.navigation_calls), 1)
                self.assertEqual([call[0] for call in fake.calls], ["mac_browser_navigate"])
                event = next(timeline.replay())
                self.assertEqual(event.action, "navigate")
                self.assertEqual(event.state, "transport_raised" if error else "transport_returned")
                self.assertEqual(event.failure_kind, failure_kind)
                for sentinel in (
                    "NAVIGATION_PATH_SECRET", "NAVIGATION_QUERY_SECRET", "NAVIGATION_TIMEOUT_SECRET",
                ):
                    self.assertNotIn(sentinel, timeline.to_json())

    def test_navigation_urls_are_validated_before_transport_without_echo(self) -> None:
        invalid_urls = (
            "relative/path/NAVIGATION_INVALID_SENTINEL",
            "file:///tmp/NAVIGATION_INVALID_SENTINEL",
            "https:///path/NAVIGATION_INVALID_SENTINEL",
            "https://user:pass@example.test/NAVIGATION_INVALID_SENTINEL",
            "https://example.test/has space/NAVIGATION_INVALID_SENTINEL",
            "https://example.test/bad\nNAVIGATION_INVALID_SENTINEL",
            "https://example.test:99999/NAVIGATION_INVALID_SENTINEL",
            "https://example.test:/NAVIGATION_INVALID_SENTINEL",
            "https://example.test/" + "x" * 4_100,
            "https://example.test/\ud800",
        )
        for url in invalid_urls:
            with self.subTest(url_length=len(url)):
                fake = FakeBrowserMCP()
                runner = self.make_runner(fake)
                with self.assertRaises(WorkflowDefinitionError) as caught:
                    runner.register(BrowserWorkflow(
                        "invalid_navigation", "chrome", 17,
                        (WorkflowStep.navigate_to("navigate", url),),
                    ))
                self.assertNotIn("NAVIGATION_INVALID_SENTINEL", str(caught.exception))
                self.assertEqual(fake.calls, [])

    def test_wait_for_locator_polls_until_unique_match_then_allows_fresh_action(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_text = "WAIT_LOCATOR_LABEL_SECRET"
        fake.target_appears_after_snapshot_count = 3
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = self.make_runner(fake, clock, timeline=timeline)
        runner.register(BrowserWorkflow(
            "wait_for_locator_flow", "chrome", 17,
            (
                WorkflowStep.wait_for_locator(
                    "wait", role="textbox", label="WAIT_LOCATOR_LABEL_SECRET",
                    timeout_ms=200, poll_interval_ms=25,
                ),
                WorkflowStep.act(
                    "click", role="textbox", label="WAIT_LOCATOR_LABEL_SECRET", action="click"
                ),
            ),
        ))

        result = runner.run("wait_for_locator_flow")

        self.assertEqual(result.state, "completed")
        self.assertEqual([step.state for step in result.steps], ["observed", "dispatched_unverified"])
        self.assertEqual(result.steps[0].match_count, 1)
        self.assertEqual(fake.snapshot_count, 4)
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[-1])
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot", "mac_browser_snapshot",
            "mac_browser_snapshot", "mac_browser_action",
        ])
        events = tuple(timeline.replay())
        self.assertEqual([event.step_kind for event in events], [
            "wait_for_locator", "wait_for_locator", "wait_for_locator", "action", "action",
        ])
        self.assertEqual([event.call_kind for event in events], [
            "snapshot", "snapshot", "snapshot", "snapshot", "action",
        ])
        exported = timeline.to_json()
        report = json.dumps(result.as_dict(), sort_keys=True)
        self.assertNotIn("WAIT_LOCATOR_LABEL_SECRET", exported)
        self.assertNotIn("WAIT_LOCATOR_LABEL_SECRET", report)

    def test_wait_for_locator_can_wait_until_exact_match_disappears(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_text = "WAIT_FOR_ABSENT_LABEL_SECRET"
        fake.target_disappears_after_snapshot_count = 3
        timeline = OperationTimeline()
        clock = FakeClock()
        runner = self.make_runner(fake, clock, timeline=timeline)
        runner.register(BrowserWorkflow(
            "wait_for_absence", "chrome", 17,
            (WorkflowStep.wait_for_locator(
                "wait", role="textbox", label="WAIT_FOR_ABSENT_LABEL_SECRET",
                timeout_ms=200, poll_interval_ms=25, present=False,
            ),),
        ))

        result = runner.run("wait_for_absence")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "observed")
        self.assertEqual(result.steps[0].match_count, 0)
        self.assertEqual(fake.snapshot_count, 3)
        self.assertEqual(clock.now, 0.05)
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([event.step_kind for event in timeline.replay()], [
            "wait_for_locator", "wait_for_locator", "wait_for_locator",
        ])
        self.assertNotIn("WAIT_FOR_ABSENT_LABEL_SECRET", timeline.to_json())
        self.assertNotIn("WAIT_FOR_ABSENT_LABEL_SECRET", json.dumps(result.as_dict()))

    def test_wait_for_locator_absence_timeout_ambiguity_invalid_snapshot_and_cancel(self) -> None:
        for scenario in ("timeout", "ambiguous", "invalid_snapshot", "cancelled"):
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.target_text = "WAIT_FOR_ABSENT_LABEL_SECRET"
                if scenario == "ambiguous":
                    fake.duplicate_target = True
                elif scenario == "invalid_snapshot":
                    fake.truncated_snapshot = True
                timeline = OperationTimeline()
                clock = FakeClock()
                runner = self.make_runner(fake, clock, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"wait_absence_{scenario}", "firefox", 22,
                    (WorkflowStep.wait_for_locator(
                        "wait", role="textbox", label="WAIT_FOR_ABSENT_LABEL_SECRET",
                        timeout_ms=50, poll_interval_ms=25, present=False,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = runner.run(f"wait_absence_{scenario}", cancelled=cancelled)

                expected_reason = {
                    "timeout": "condition_timeout",
                    "ambiguous": "ambiguous",
                    "invalid_snapshot": "snapshot_unavailable",
                    "cancelled": "cancelled",
                }[scenario]
                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, {
                    "timeout": "condition_timeout",
                    "ambiguous": "ambiguous",
                    "invalid_snapshot": "failed",
                    "cancelled": "cancelled",
                }[scenario])
                self.assertEqual(fake.action_calls, [])
                self.assertNotIn("WAIT_FOR_ABSENT_LABEL_SECRET", timeline.to_json())
                self.assertNotIn("WAIT_FOR_ABSENT_LABEL_SECRET", json.dumps(result.as_dict()))
                self.assertTrue(all(
                    event.call_kind == "snapshot" and event.step_kind == "wait_for_locator"
                    for event in timeline.replay()
                ))
                if scenario == "timeout":
                    self.assertEqual(fake.snapshot_count, 2)
                    self.assertEqual(result.steps[0].match_count, 1)
                else:
                    self.assertEqual(fake.snapshot_count, 1)

    def test_wait_present_must_be_exact_bool_and_is_limited_to_wait_steps(self) -> None:
        fake = FakeBrowserMCP()
        runner = self.make_runner(fake)
        for present in (None, 0, 1, "true"):
            with self.subTest(present=present):
                with self.assertRaises(WorkflowDefinitionError):
                    runner.register(BrowserWorkflow(
                        f"invalid_present_{type(present).__name__}", "chrome", 17,
                        (WorkflowStep.wait_for_locator(
                            "wait", role="textbox", label="Search", present=present,
                        ),),
                    ))
                with self.assertRaises(WorkflowDefinitionError):
                    runner.register(BrowserWorkflow(
                        f"invalid_text_present_{type(present).__name__}", "chrome", 17,
                        (WorkflowStep.wait_for_text(
                            "wait", expected_text="Saved", present=present,
                        ),),
                    ))

        with self.assertRaises(WorkflowDefinitionError):
            runner.register(BrowserWorkflow(
                "present_on_action", "chrome", 17,
                (WorkflowStep(
                    step_id="action", kind="action", locator=Locator("button", "Search"),
                    action="click", present=False,
                ),),
            ))
        with self.assertRaises(WorkflowDefinitionError):
            runner.register(BrowserWorkflow(
                "present_on_readback", "chrome", 17,
                (WorkflowStep(
                    step_id="readback", kind="readback", expected_text="Saved", present=False,
                ),),
            ))
        self.assertEqual(fake.calls, [])

    def test_wait_for_locator_stops_on_timeout_ambiguity_invalid_snapshot_and_cancel(self) -> None:
        scenarios = ("timeout", "ambiguous", "invalid_snapshot", "cancelled")
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.target_text = "WAIT_LOCATOR_LABEL_SECRET"
                if scenario == "timeout":
                    fake.target_appears_after_snapshot_count = 999
                elif scenario == "ambiguous":
                    fake.duplicate_target = True
                elif scenario == "invalid_snapshot":
                    fake.truncated_snapshot = True
                else:
                    fake.target_appears_after_snapshot_count = 999
                timeline = OperationTimeline()
                clock = FakeClock()
                runner = self.make_runner(fake, clock, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"wait_locator_{scenario}", "firefox", 22,
                    (WorkflowStep.wait_for_locator(
                        "wait", role="textbox", label="WAIT_LOCATOR_LABEL_SECRET",
                        timeout_ms=50, poll_interval_ms=25,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = runner.run(f"wait_locator_{scenario}", cancelled=cancelled)

                expected_reason = {
                    "timeout": "condition_timeout",
                    "ambiguous": "ambiguous",
                    "invalid_snapshot": "snapshot_unavailable",
                    "cancelled": "cancelled",
                }[scenario]
                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, {
                    "timeout": "condition_timeout",
                    "ambiguous": "ambiguous",
                    "invalid_snapshot": "failed",
                    "cancelled": "cancelled",
                }[scenario])
                self.assertEqual(fake.action_calls, [])
                self.assertNotIn("WAIT_LOCATOR_LABEL_SECRET", timeline.to_json())
                self.assertNotIn("WAIT_LOCATOR_LABEL_SECRET", json.dumps(result.as_dict()))
                self.assertTrue(all(
                    event.call_kind == "snapshot" and event.step_kind == "wait_for_locator"
                    for event in timeline.replay()
                ))
                if scenario == "timeout":
                    self.assertEqual(fake.snapshot_count, 2)
                    self.assertEqual(result.steps[0].match_count, 0)
                elif scenario in {"ambiguous", "invalid_snapshot", "cancelled"}:
                    self.assertEqual(fake.snapshot_count, 1)

    def test_wait_for_snapshot_change_ignores_refs_requires_stability_and_refreshes_action_ref(self) -> None:
        fake = FakeBrowserMCP()
        fake.snapshot_items_sequence = [
            [{"role": "status", "text": "SNAPSHOT_BASELINE_SECRET", "tag": "div"}],
            [{"role": "status", "text": "SNAPSHOT_CHANGED_SECRET", "tag": "div"}],
            [{"role": "status", "text": "SNAPSHOT_CHANGED_SECRET", "tag": "div"}],
            [{"role": "button", "text": "SNAPSHOT_ACTION_LABEL_SECRET", "tag": "button",
              "disabled": False}],
        ]
        fake.page_url = "https://SNAPSHOT_URL_SECRET.invalid/path"
        fake.page_title = "SNAPSHOT_TITLE_SECRET"
        timeline = OperationTimeline()
        runner = self.make_runner(fake, timeline=timeline)
        workflow = BrowserWorkflow(
            "snapshot_change_flow", "chrome", 17,
            (
                WorkflowStep.wait_for_snapshot_change("wait", timeout_ms=1_000, poll_interval_ms=25),
                WorkflowStep.act(
                    "click", role="button", label="SNAPSHOT_ACTION_LABEL_SECRET", action="click"
                ),
            ),
        )
        runner.register(workflow)

        result = runner.run(workflow.name)

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].as_dict(), {
            "step_id": "wait", "state": "observed", "observed": True, "observation_count": 3,
        })
        self.assertEqual(fake.snapshot_count, 4)
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[-1])
        self.assertNotEqual(fake.snapshot_refs[0], fake.snapshot_refs[1])
        self.assertTrue(all(
            name == "mac_browser_snapshot" and args == {
                "browser": "chrome", "tab_id": 17, "max_items": 100,
            }
            for name, args, _ in fake.calls[:3]
        ))
        self.assertEqual([event.step_kind for event in timeline.replay()], [
            "wait_for_snapshot_change", "wait_for_snapshot_change", "wait_for_snapshot_change",
            "action", "action",
        ])
        output = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
        for secret in (
            "SNAPSHOT_BASELINE_SECRET", "SNAPSHOT_CHANGED_SECRET", "SNAPSHOT_ACTION_LABEL_SECRET",
            "SNAPSHOT_URL_SECRET", "SNAPSHOT_TITLE_SECRET", fake.snapshot_refs[0],
        ):
            self.assertNotIn(secret, output)

        exported = workflow.to_json(include_sensitive_text=True)
        restored = BrowserWorkflow.from_json(exported, tab_id=99)
        self.assertEqual(restored.tab_id, 99)
        self.assertEqual(restored.steps, workflow.steps)
        encoded = json.loads(exported)
        encoded["steps"][0]["present"] = False
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(json.dumps(encoded), tab_id=17)
        encoded["steps"][0].pop("present")
        encoded["steps"][0]["unexpected"] = "SNAPSHOT_JSON_SECRET"
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(json.dumps(encoded), tab_id=17)
        encoded["steps"][0].pop("unexpected")
        encoded["steps"][0].pop("poll_interval_ms")
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(json.dumps(encoded), tab_id=17)
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[-1])

    def test_wait_for_snapshot_change_include_diff_returns_only_safe_added_removed_controls(self) -> None:
        unchanged = {"role": "status", "text": "SYNC_DIFF_UNCHANGED_SECRET", "tag": "div"}
        removed = {
            "role": "button", "text": "SYNC_DIFF_REMOVED_SECRET", "tag": "button", "disabled": True,
        }
        added = {
            "role": "checkbox", "text": "SYNC_DIFF_ADDED_SECRET", "tag": "input",
            "type": "checkbox", "disabled": False, "checked": True,
        }
        fake = FakeBrowserMCP()
        fake.snapshot_items_sequence = [
            [unchanged, removed], [unchanged, added], [unchanged, added],
        ]
        fake.page_url = "https://SYNC_DIFF_URL_SECRET.invalid/path"
        fake.page_title = "SYNC_DIFF_TITLE_SECRET"
        fake.extra_snapshot_evidence["message"] = "SYNC_DIFF_HASH_SECRET"
        timeline = OperationTimeline()
        runner = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "sync_snapshot_diff", "chrome", 17,
            (WorkflowStep.wait_for_snapshot_change(
                "wait", timeout_ms=1_000, poll_interval_ms=25, include_diff=True,
            ),),
        ))

        result = runner.run("sync_snapshot_diff")

        expected_diff = {
            "added": [{
                "role": "checkbox", "text": "SYNC_DIFF_ADDED_SECRET", "tag": "input",
                "type": "checkbox", "disabled": False, "checked": True,
            }],
            "removed": [{
                "role": "button", "text": "SYNC_DIFF_REMOVED_SECRET", "tag": "button", "disabled": True,
            }],
        }
        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].as_dict(), {
            "step_id": "wait", "state": "observed", "observed": True,
            "observation_count": 3, "snapshot_diff": expected_diff,
        })
        self.assertEqual(fake.snapshot_count, 3)
        for group in expected_diff.values():
            for item in group:
                self.assertLessEqual(set(item), {
                    "role", "text", "tag", "type", "disabled", "checked", "file_selected",
                })
                self.assertNotIn("ref", item)
        result_json = json.dumps(result.as_dict(), sort_keys=True)
        timeline_json = timeline.to_json()
        self.assertTrue({"browser", "tab_id", "url", "title", "hash"}.isdisjoint(result.as_dict()))
        for event in timeline.replay():
            self.assertTrue({
                "browser", "tab_id", "url", "title", "hash", "ref", "snapshot_diff",
            }.isdisjoint(event.as_dict()))
        self.assertIn("SYNC_DIFF_ADDED_SECRET", result_json)
        self.assertIn("SYNC_DIFF_REMOVED_SECRET", result_json)
        for secret in (
            "SYNC_DIFF_UNCHANGED_SECRET", "SYNC_DIFF_URL_SECRET", "SYNC_DIFF_TITLE_SECRET",
            "SYNC_DIFF_HASH_SECRET",
            *fake.snapshot_refs,
        ):
            self.assertNotIn(secret, result_json)
            self.assertNotIn(secret, timeline_json)
        self.assertNotIn("snapshot_diff", timeline_json)
        self.assertNotIn("SYNC_DIFF_ADDED_SECRET", timeline_json)
        self.assertNotIn("SYNC_DIFF_REMOVED_SECRET", timeline_json)

    def test_wait_for_snapshot_change_detects_file_selection_without_file_data(self) -> None:
        control = {
            "role": "button", "text": "Upload a file", "tag": "input", "type": "file",
            "disabled": False,
        }
        fake = FakeBrowserMCP()
        fake.snapshot_items_sequence = [
            [{**control, "file_selected": False}],
            [{**control, "file_selected": True}],
            [{**control, "file_selected": True}],
        ]
        fake.page_url = "https://FILE_SELECTION_URL_SECRET.invalid/form"
        fake.page_title = "FILE_SELECTION_TITLE_SECRET"
        fake.extra_snapshot_evidence["message"] = "FILE_SELECTION_MESSAGE_SECRET"
        timeline = OperationTimeline()
        runner = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "sync_file_selection", "chrome", 17,
            (WorkflowStep.wait_for_snapshot_change(
                "wait", timeout_ms=1_000, poll_interval_ms=25, include_diff=True,
            ),),
        ))

        result = runner.run("sync_file_selection")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].as_dict(), {
            "step_id": "wait", "state": "observed", "observed": True,
            "observation_count": 3,
            "snapshot_diff": {
                "added": [{**control, "file_selected": True}],
                "removed": [{**control, "file_selected": False}],
            },
        })
        self.assertEqual(fake.snapshot_count, 3)
        self.assertEqual(fake.action_calls, [])
        result_json = json.dumps(result.as_dict(), sort_keys=True)
        timeline_json = timeline.to_json()
        for secret in (
            "FILE_SELECTION_URL_SECRET", "FILE_SELECTION_TITLE_SECRET", "FILE_SELECTION_MESSAGE_SECRET",
            *fake.snapshot_refs,
        ):
            self.assertNotIn(secret, result_json)
            self.assertNotIn(secret, timeline_json)
        self.assertNotIn("file_selected", timeline_json)
        self.assertEqual(result.steps[0].snapshot_diff["added"][0]["file_selected"], True)
        self.assertEqual(result.steps[0].snapshot_diff["removed"][0]["file_selected"], False)

    def test_wait_for_snapshot_change_default_and_explicit_false_preserve_legacy_result(self) -> None:
        reports: list[dict[str, Any]] = []
        definitions: list[str] = []
        for pass_explicit_false in (False, True):
            fake = FakeBrowserMCP()
            fake.snapshot_items_sequence = [
                [{"role": "status", "text": "SYNC_DEFAULT_BASELINE_SECRET", "tag": "div"}],
                [{"role": "status", "text": "SYNC_DEFAULT_CHANGED_SECRET", "tag": "div"}],
                [{"role": "status", "text": "SYNC_DEFAULT_CHANGED_SECRET", "tag": "div"}],
            ]
            step = WorkflowStep.wait_for_snapshot_change(
                "wait", timeout_ms=1_000, poll_interval_ms=25,
                **({"include_diff": False} if pass_explicit_false else {}),
            )
            workflow = BrowserWorkflow("snapshot_default_shape", "chrome", 18, (step,))
            runner = self.make_runner(fake)
            runner.register(workflow)

            result = runner.run(workflow.name)

            self.assertEqual(result.steps[0].as_dict(), {
                "step_id": "wait", "state": "observed", "observed": True, "observation_count": 3,
            })
            self.assertNotIn("snapshot_diff", result.as_dict()["steps"][0])
            reports.append(result.as_dict())
            definitions.append(workflow.to_json())

        self.assertEqual(reports[0], reports[1])
        self.assertEqual(definitions[0], definitions[1])

    def test_wait_for_snapshot_change_omits_diff_for_ref_only_and_order_only_changes(self) -> None:
        first = {"role": "button", "text": "SYNC_ORDER_FIRST_SECRET", "tag": "button"}
        second = {"role": "status", "text": "SYNC_ORDER_SECOND_SECRET", "tag": "div"}
        for scenario, sequence, expected_state, expected_count in (
            ("ref_only", [[first, second]], "condition_timeout", 2),
            ("order_only", [[first, second], [second, first]], "observed", 3),
        ):
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.snapshot_items_sequence = sequence
                timeline = OperationTimeline()
                runner = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"snapshot_no_diff_{scenario}", "chrome", 19,
                    (WorkflowStep.wait_for_snapshot_change(
                        "wait", timeout_ms=50 if scenario == "ref_only" else 1_000,
                        poll_interval_ms=25, include_diff=True,
                    ),),
                ))

                result = runner.run(f"snapshot_no_diff_{scenario}")

                self.assertEqual(result.steps[0].state, expected_state)
                self.assertEqual(result.steps[0].observation_count, expected_count)
                self.assertNotIn("snapshot_diff", result.steps[0].as_dict())
                self.assertNotIn("SYNC_ORDER_FIRST_SECRET", timeline.to_json())
                self.assertNotIn("SYNC_ORDER_SECOND_SECRET", timeline.to_json())

    def test_wait_for_snapshot_change_stops_on_cycle_timeout_invalid_snapshot_and_limit(self) -> None:
        for scenario in (
            "cycle", "timeout", "truncated", "malformed", "schema", "identity",
            "transport_error", "helper_shape", "file_selected_type", "file_selected_non_file",
            "cancelled", "limit",
        ):
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.snapshot_items_sequence = [
                    [{"role": "status", "text": "SNAPSHOT_STATE_A_SECRET", "tag": "div"}],
                    [{"role": "status", "text": "SNAPSHOT_STATE_B_SECRET", "tag": "div"}],
                ]
                if scenario == "cycle":
                    fake.snapshot_items_sequence.append(
                        [{"role": "status", "text": "SNAPSHOT_STATE_A_SECRET", "tag": "div"}]
                    )
                elif scenario == "truncated":
                    fake.truncated_snapshot = True
                elif scenario == "malformed":
                    fake.extra_snapshot_evidence["items"] = [
                        {"role": "status", "text": "SNAPSHOT_MALFORMED_SECRET", "tag": "div",
                         "disabled": "false", "ref": "mc-0000000000000000"}
                    ]
                elif scenario == "schema":
                    fake.extra_snapshot_evidence["busy"] = "false"
                elif scenario == "identity":
                    fake.snapshot_browser = "chrome"
                elif scenario == "transport_error":
                    fake.raise_snapshot_at_count = 2
                elif scenario == "helper_shape":
                    # The runner accepts this optional metadata as absent, but the diff helper
                    # intentionally requires the exact complete snapshot shape.
                    fake.omit_snapshot_title = True
                elif scenario == "file_selected_type":
                    fake.extra_snapshot_evidence["items"] = [{
                        "role": "button", "text": "FILE_SELECTION_SCHEMA_SECRET", "tag": "input",
                        "type": "file", "file_selected": "true", "ref": "mc-0000000000000000",
                    }]
                elif scenario == "file_selected_non_file":
                    fake.extra_snapshot_evidence["items"] = [{
                        "role": "textbox", "text": "FILE_SELECTION_SCHEMA_SECRET", "tag": "input",
                        "type": "text", "file_selected": True, "ref": "mc-0000000000000000",
                    }]
                elif scenario in {"limit", "timeout"}:
                    fake.snapshot_items_sequence = [fake.snapshot_items_sequence[0]]
                clock = FakeClock()
                timeline = OperationTimeline()
                runner = self.make_runner(fake, clock, timeline=timeline)
                timeout_ms = 50 if scenario == "timeout" else 30_000
                runner.register(BrowserWorkflow(
                    f"snapshot_stop_{scenario}", "firefox", 22,
                    (WorkflowStep.wait_for_snapshot_change(
                        "wait", timeout_ms=timeout_ms, poll_interval_ms=25, include_diff=True,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = runner.run(f"snapshot_stop_{scenario}", cancelled=cancelled)

                expected = {
                    "cycle": ("state_cycle", "state_cycle", 3, 3),
                    "timeout": ("condition_timeout", "condition_timeout", 2, 2),
                    "truncated": ("snapshot_unavailable", "failed", 1, 0),
                    "malformed": ("snapshot_unavailable", "failed", 1, 0),
                    "schema": ("snapshot_unavailable", "failed", 1, 0),
                    "identity": ("snapshot_unavailable", "failed", 1, 0),
                    "transport_error": ("transport_error", "failed", 2, 1),
                    "helper_shape": ("snapshot_unavailable", "failed", 3, 3),
                    "file_selected_type": ("snapshot_unavailable", "failed", 1, 0),
                    "file_selected_non_file": ("snapshot_unavailable", "failed", 1, 0),
                    "cancelled": ("cancelled", "cancelled", 1, 0),
                    "limit": ("observation_limit", "observation_limit", _MAX_SNAPSHOT_CHANGE_OBSERVATIONS,
                              _MAX_SNAPSHOT_CHANGE_OBSERVATIONS),
                }[scenario]
                self.assertEqual(
                    (result.stop_reason, result.steps[0].state, fake.snapshot_count), expected[:3]
                )
                self.assertEqual(result.steps[0].observation_count or 0, expected[3])
                self.assertNotIn("snapshot_diff", result.steps[0].as_dict())
                self.assertEqual(fake.action_calls, [])
                self.assertTrue(all(event.step_kind == "wait_for_snapshot_change" for event in timeline.replay()))
                exported = timeline.to_json() + json.dumps(result.as_dict(), sort_keys=True)
                for secret in (
                    "SNAPSHOT_STATE_A_SECRET", "SNAPSHOT_STATE_B_SECRET", "SNAPSHOT_MALFORMED_SECRET",
                    "SYNTHETIC_SNAPSHOT_TRANSPORT_ERROR",
                ):
                    self.assertNotIn(secret, exported)


class BrowserWorkflowSerializationTests(unittest.TestCase):
    @staticmethod
    def workflow() -> BrowserWorkflow:
        return BrowserWorkflow(
            name="json_workflow",
            browser="chrome",
            tab_id=23,
            steps=(
                WorkflowStep.locate("locate", role="textbox", label="JSON_LOCATOR_SECRET"),
                WorkflowStep.act(
                    "fill",
                    role="textbox",
                    label="JSON_LOCATOR_SECRET",
                    action="fill_text",
                    text="JSON_ACTION_TEXT_SECRET",
                    timeout_ms=2_500,
                ),
                WorkflowStep.wait_for_text(
                    "wait", expected_text="JSON_EXPECTED_TEXT_SECRET", timeout_ms=4_000,
                    poll_interval_ms=200,
                ),
                WorkflowStep.readback_text(
                    "readback", expected_text="JSON_READBACK_TEXT_SECRET", timeout_ms=1_500
                ),
            ),
        )

    @staticmethod
    def encode_payload(payload: dict[str, Any]) -> str:
        return json.dumps(payload, ensure_ascii=True, separators=(",", ":"))

    def assert_rejected_without_echo(self, raw: Any, sentinel: str) -> None:
        with self.assertRaises(WorkflowDefinitionError) as caught:
            BrowserWorkflow.from_json(raw, tab_id=23)
        self.assertNotIn(sentinel, str(caught.exception))

    def test_explicit_text_serialization_is_canonical_and_round_trips(self) -> None:
        workflow = self.workflow()

        with patch.object(BrowserWorkflowRunner, "__init__", side_effect=AssertionError("runner created")), \
                patch("builtins.open", side_effect=AssertionError("file opened")):
            encoded = workflow.to_json(include_sensitive_text=True)
            restored = BrowserWorkflow.from_json(encoded, tab_id=23)

        self.assertEqual(restored, workflow)
        self.assertEqual(encoded, workflow.to_json(include_sensitive_text=True))
        self.assertEqual(encoded, restored.to_json(include_sensitive_text=True))
        self.assertEqual(json.loads(encoded)["version"], 1)
        self.assertNotIn("tab_id", json.loads(encoded))
        self.assertIn("JSON_LOCATOR_SECRET", encoded)
        self.assertIn("JSON_ACTION_TEXT_SECRET", encoded)
        self.assertIn("JSON_EXPECTED_TEXT_SECRET", encoded)
        self.assertNotIn(": ", encoded)
        self.assertNotIn(", ", encoded)

        rebound = BrowserWorkflow.from_json(encoded, tab_id=98)
        self.assertNotEqual(rebound.tab_id, workflow.tab_id)
        self.assertEqual(rebound.tab_id, 98)
        self.assertEqual(rebound.to_json(include_sensitive_text=True), encoded)

        with self.assertRaises(TypeError):
            BrowserWorkflow.from_json(encoded)

    def test_default_refuses_sensitive_text_and_opt_in_flag_requires_exact_bool(self) -> None:
        workflow = self.workflow()
        with self.assertRaises(WorkflowDefinitionError) as caught:
            workflow.to_json()
        self.assertNotIn("JSON_LOCATOR_SECRET", str(caught.exception))
        self.assertNotIn("JSON_ACTION_TEXT_SECRET", str(caught.exception))

        expected_only = BrowserWorkflow(
            "expected_only",
            "chrome",
            23,
            (WorkflowStep.readback_text("readback", expected_text="JSON_EXPECTED_ONLY_SECRET"),),
        )
        with self.assertRaises(WorkflowDefinitionError) as expected_error:
            expected_only.to_json()
        self.assertNotIn("JSON_EXPECTED_ONLY_SECRET", str(expected_error.exception))

        for invalid_flag in (None, 0, 1, "true"):
            with self.subTest(invalid_flag=type(invalid_flag).__name__):
                with self.assertRaises(WorkflowDefinitionError):
                    workflow.to_json(include_sensitive_text=invalid_flag)  # type: ignore[arg-type]

    def test_import_rejects_duplicate_unknown_missing_and_unsupported_fields(self) -> None:
        canonical = self.workflow().to_json(include_sensitive_text=True)
        base = json.loads(canonical)

        duplicate = canonical.replace(
            '"schema":"maccontrol.browser-workflow"',
            '"schema":"maccontrol.browser-workflow","schema":"DUPLICATE_FIELD_SECRET"',
            1,
        )
        self.assert_rejected_without_echo(duplicate, "DUPLICATE_FIELD_SECRET")

        duplicate_nested = canonical.replace(
            '"role":"textbox"', '"role":"textbox","role":"DUPLICATE_ROLE_SECRET"', 1
        )
        self.assert_rejected_without_echo(duplicate_nested, "DUPLICATE_ROLE_SECRET")

        unknown = dict(base)
        unknown["unknown"] = "UNKNOWN_FIELD_SECRET"
        self.assert_rejected_without_echo(self.encode_payload(unknown), "UNKNOWN_FIELD_SECRET")

        persisted_tab_id = dict(base)
        persisted_tab_id["tab_id"] = "PERSISTED_TAB_ID_SECRET"
        self.assert_rejected_without_echo(self.encode_payload(persisted_tab_id), "PERSISTED_TAB_ID_SECRET")

        missing = dict(base)
        del missing["browser"]
        self.assert_rejected_without_echo(self.encode_payload(missing), "JSON_LOCATOR_SECRET")

        unsupported_schema = dict(base)
        unsupported_schema["schema"] = "UNSUPPORTED_SCHEMA_SECRET"
        self.assert_rejected_without_echo(self.encode_payload(unsupported_schema), "UNSUPPORTED_SCHEMA_SECRET")

        unsupported_version = dict(base)
        unsupported_version["version"] = 2
        self.assert_rejected_without_echo(self.encode_payload(unsupported_version), "JSON_EXPECTED_TEXT_SECRET")

        bad_nested = json.loads(canonical)
        del bad_nested["steps"][0]["locator"]["label"]
        self.assert_rejected_without_echo(self.encode_payload(bad_nested), "JSON_LOCATOR_SECRET")

    def test_import_rejects_bad_types_nonfinite_constants_and_invalid_definitions(self) -> None:
        canonical = self.workflow().to_json(include_sensitive_text=True)
        base = json.loads(canonical)

        bad_step_timeout = json.loads(canonical)
        bad_step_timeout["steps"][1]["timeout_ms"] = 2.5
        self.assert_rejected_without_echo(self.encode_payload(bad_step_timeout), "JSON_ACTION_TEXT_SECRET")

        bad_text_type = json.loads(canonical)
        bad_text_type["steps"][1]["text"] = 17
        self.assert_rejected_without_echo(self.encode_payload(bad_text_type), "JSON_ACTION_TEXT_SECRET")

        invalid_action = json.loads(canonical)
        invalid_action["steps"][1]["action"] = "UNSUPPORTED_ACTION_SECRET"
        self.assert_rejected_without_echo(self.encode_payload(invalid_action), "UNSUPPORTED_ACTION_SECRET")

        nonfinite = canonical.replace('"version":1', '"version":NaN')
        self.assert_rejected_without_echo(nonfinite, "NaN")

        malformed = '{"schema":"MALFORMED_INPUT_SECRET",'
        self.assert_rejected_without_echo(malformed, "MALFORMED_INPUT_SECRET")

        empty_steps = dict(base)
        empty_steps["steps"] = []
        self.assert_rejected_without_echo(self.encode_payload(empty_steps), "JSON_LOCATOR_SECRET")

    def test_import_requires_valid_current_tab_id(self) -> None:
        canonical = self.workflow().to_json(include_sensitive_text=True)
        for invalid_tab_id in (True, -1, 1.5, None):
            with self.subTest(tab_id_type=type(invalid_tab_id).__name__):
                with self.assertRaises(WorkflowDefinitionError):
                    BrowserWorkflow.from_json(canonical, tab_id=invalid_tab_id)  # type: ignore[arg-type]

    def test_import_enforces_utf8_byte_limit_raw_type_and_unicode(self) -> None:
        oversize_ascii = "ASCII_LIMIT_SECRET" + ("x" * (65_537 - len("ASCII_LIMIT_SECRET")))
        self.assertEqual(len(oversize_ascii), 65_537)
        self.assert_rejected_without_echo(oversize_ascii, "ASCII_LIMIT_SECRET")

        oversize_utf8 = '"' + ("é" * 32_768) + '"'
        self.assertGreater(len(oversize_utf8.encode("utf-8")), 65_536)
        self.assertLess(len(oversize_utf8), 65_536)
        self.assert_rejected_without_echo(oversize_utf8, "é")

        self.assert_rejected_without_echo(b"{}", "{}")
        self.assert_rejected_without_echo("\ud800", "\ud800")

    def test_export_enforces_utf8_byte_limit_without_echo(self) -> None:
        steps = tuple(
            WorkflowStep.act(
                f"fill_{index}",
                role="r" * 64,
                label="L" * 512,
                action="fill_text",
                text="EXPORT_SECRET" + ("x" * 1_987),
            )
            for index in range(32)
        )
        workflow = BrowserWorkflow("large_workflow", "chrome", 23, steps)

        with self.assertRaises(WorkflowDefinitionError) as caught:
            workflow.to_json(include_sensitive_text=True)

        self.assertNotIn("EXPORT_SECRET", str(caught.exception))

    def test_navigation_url_serialization_requires_opt_in_and_rebinds_tab(self) -> None:
        workflow = BrowserWorkflow(
            "json_navigation", "chrome", 23,
            (WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),),
        )
        with self.assertRaises(WorkflowDefinitionError) as caught:
            workflow.to_json()
        self.assertNotIn("NAVIGATION_PATH_SECRET", str(caught.exception))
        self.assertNotIn("NAVIGATION_QUERY_SECRET", str(caught.exception))

        encoded = workflow.to_json(include_sensitive_text=True)
        payload = json.loads(encoded)
        self.assertEqual(payload["version"], 1)
        self.assertNotIn("tab_id", payload)
        self.assertEqual(payload["steps"][0]["kind"], "navigate")
        self.assertEqual(payload["steps"][0]["url"], _NAVIGATION_URL_SECRET)
        restored = BrowserWorkflow.from_json(encoded, tab_id=98)
        self.assertEqual(restored.tab_id, 98)
        self.assertEqual(restored.steps, workflow.steps)
        self.assertEqual(restored.to_json(include_sensitive_text=True), encoded)

        invalid_payload = json.loads(encoded)
        invalid_payload["steps"][0]["url"] = "https://example.test:99999/NAVIGATION_INVALID_SENTINEL"
        with self.assertRaises(WorkflowDefinitionError) as invalid:
            BrowserWorkflow.from_json(self.encode_payload(invalid_payload), tab_id=98)
        self.assertNotIn("NAVIGATION_INVALID_SENTINEL", str(invalid.exception))

    def test_wait_for_locator_json_is_strict_and_keeps_label_opt_in(self) -> None:
        workflow = BrowserWorkflow(
            "json_wait_locator", "chrome", 23,
            (WorkflowStep.wait_for_locator(
                "wait", role="textbox", label="WAIT_LOCATOR_JSON_LABEL_SECRET",
                timeout_ms=1_500, poll_interval_ms=250,
            ),),
        )
        with self.assertRaises(WorkflowDefinitionError) as caught:
            workflow.to_json()
        self.assertNotIn("WAIT_LOCATOR_JSON_LABEL_SECRET", str(caught.exception))

        encoded = workflow.to_json(include_sensitive_text=True)
        payload = json.loads(encoded)
        self.assertNotIn("tab_id", payload)
        self.assertEqual(payload["version"], 1)
        self.assertEqual(payload["steps"][0]["kind"], "wait_for_locator")
        self.assertNotIn("present", payload["steps"][0])
        self.assertEqual(payload["steps"][0]["poll_interval_ms"], 250)
        self.assertEqual(payload["steps"][0]["locator"]["label"], "WAIT_LOCATOR_JSON_LABEL_SECRET")
        restored = BrowserWorkflow.from_json(encoded, tab_id=91)
        self.assertEqual(restored.tab_id, 91)
        self.assertEqual(restored.steps, workflow.steps)
        self.assertIs(restored.steps[0].present, True)
        self.assertEqual(restored.to_json(include_sensitive_text=True), encoded)

        absent_workflow = BrowserWorkflow(
            "json_wait_locator_absent", "chrome", 23,
            (WorkflowStep.wait_for_locator(
                "wait", role="textbox", label="WAIT_LOCATOR_JSON_LABEL_SECRET",
                timeout_ms=1_500, poll_interval_ms=250, present=False,
            ),),
        )
        absent_encoded = absent_workflow.to_json(include_sensitive_text=True)
        absent_payload = json.loads(absent_encoded)
        self.assertIs(absent_payload["steps"][0]["present"], False)
        absent_restored = BrowserWorkflow.from_json(absent_encoded, tab_id=92)
        self.assertIs(absent_restored.steps[0].present, False)
        self.assertEqual(absent_restored.to_json(include_sensitive_text=True), absent_encoded)

        for invalid_present in (None, 0, 1, "false"):
            malformed = json.loads(absent_encoded)
            malformed["steps"][0]["present"] = invalid_present
            with self.subTest(present=invalid_present):
                with self.assertRaises(WorkflowDefinitionError):
                    BrowserWorkflow.from_json(self.encode_payload(malformed), tab_id=92)

        other_kind = self.workflow().to_json(include_sensitive_text=True)
        other_kind_payload = json.loads(other_kind)
        other_kind_payload["steps"][0]["present"] = False
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(self.encode_payload(other_kind_payload), tab_id=91)

        malformed = json.loads(encoded)
        malformed["steps"][0]["poll_interval_ms"] = 24
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(self.encode_payload(malformed), tab_id=91)

    def test_wait_for_snapshot_change_diff_json_is_strict_and_backward_compatible(self) -> None:
        default_workflow = BrowserWorkflow(
            "snapshot_diff_json", "chrome", 23,
            (WorkflowStep.wait_for_snapshot_change("wait"),),
        )
        default_encoded = default_workflow.to_json()
        self.assertEqual(default_encoded, (
            '{"browser":"chrome","name":"snapshot_diff_json",'
            '"schema":"maccontrol.browser-workflow","steps":[{"kind":"wait_for_snapshot_change",'
            '"poll_interval_ms":100,"step_id":"wait","timeout_ms":5000}],"version":1}'
        ))
        default_payload = json.loads(default_encoded)
        self.assertNotIn("include_diff", default_payload["steps"][0])
        legacy_restored = BrowserWorkflow.from_json(default_encoded, tab_id=24)
        self.assertIs(legacy_restored.steps[0].include_diff, False)
        self.assertEqual(legacy_restored.to_json(), default_encoded)

        explicit_false_payload = json.loads(default_encoded)
        explicit_false_payload["steps"][0]["include_diff"] = False
        explicit_false = BrowserWorkflow.from_json(self.encode_payload(explicit_false_payload), tab_id=25)
        self.assertIs(explicit_false.steps[0].include_diff, False)
        self.assertEqual(explicit_false.to_json(), default_encoded)
        explicit_false_workflow = BrowserWorkflow(
            "snapshot_diff_json", "chrome", 23,
            (WorkflowStep.wait_for_snapshot_change("wait", include_diff=False),),
        )
        self.assertEqual(explicit_false_workflow.to_json(), default_encoded)

        enabled_workflow = BrowserWorkflow(
            "snapshot_diff_json_enabled", "chrome", 23,
            (WorkflowStep.wait_for_snapshot_change("wait", include_diff=True),),
        )
        enabled_encoded = enabled_workflow.to_json()
        enabled_payload = json.loads(enabled_encoded)
        self.assertIs(enabled_payload["steps"][0]["include_diff"], True)
        enabled_restored = BrowserWorkflow.from_json(enabled_encoded, tab_id=26)
        self.assertEqual(enabled_restored, BrowserWorkflow(
            "snapshot_diff_json_enabled", "chrome", 26,
            (WorkflowStep.wait_for_snapshot_change("wait", include_diff=True),),
        ))
        self.assertEqual(enabled_restored.to_json(), enabled_encoded)

        for invalid in (None, 0, 1, 1.0, "true", [], {}):
            malformed = json.loads(enabled_encoded)
            malformed["steps"][0]["include_diff"] = invalid
            with self.subTest(invalid_type=type(invalid).__name__):
                with self.assertRaises(WorkflowDefinitionError):
                    BrowserWorkflow.from_json(self.encode_payload(malformed), tab_id=26)

        other_kind_payload = json.loads(self.workflow().to_json(include_sensitive_text=True))
        other_kind_payload["steps"][0]["include_diff"] = False
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(self.encode_payload(other_kind_payload), tab_id=23)

    def test_wait_for_text_present_json_is_strict_backward_compatible_and_private(self) -> None:
        expected = "WAIT_TEXT_JSON_EXPECTED_SENTINEL"
        default_workflow = BrowserWorkflow(
            "json_wait_text_default", "chrome", 23,
            (WorkflowStep.wait_for_text("wait", expected_text=expected),),
        )
        with self.assertRaises(WorkflowDefinitionError) as caught:
            default_workflow.to_json()
        self.assertNotIn(expected, str(caught.exception))

        default_encoded = default_workflow.to_json(include_sensitive_text=True)
        default_payload = json.loads(default_encoded)
        self.assertNotIn("present", default_payload["steps"][0])
        default_restored = BrowserWorkflow.from_json(default_encoded, tab_id=91)
        self.assertIs(default_restored.steps[0].present, True)
        self.assertEqual(default_restored.to_json(include_sensitive_text=True), default_encoded)

        absent_workflow = BrowserWorkflow(
            "json_wait_text_absent", "chrome", 23,
            (WorkflowStep.wait_for_text("wait", expected_text=expected, present=False),),
        )
        absent_encoded = absent_workflow.to_json(include_sensitive_text=True)
        absent_payload = json.loads(absent_encoded)
        self.assertIs(absent_payload["steps"][0]["present"], False)
        absent_restored = BrowserWorkflow.from_json(absent_encoded, tab_id=92)
        self.assertIs(absent_restored.steps[0].present, False)
        self.assertEqual(absent_restored.to_json(include_sensitive_text=True), absent_encoded)

        for invalid in (None, 0, 1, "false"):
            malformed = json.loads(absent_encoded)
            malformed["steps"][0]["present"] = invalid
            with self.subTest(present=invalid):
                with self.assertRaises(WorkflowDefinitionError):
                    BrowserWorkflow.from_json(self.encode_payload(malformed), tab_id=92)

        for other_kind in (
            {"step_id": "readback", "kind": "readback", "expected_text": expected, "timeout_ms": 500},
            {
                "step_id": "action", "kind": "action", "timeout_ms": 500,
                "locator": {"role": "button", "label": "WAIT_TEXT_LABEL_SENTINEL"},
                "action": "click",
            },
        ):
            payload = {
                "schema": "maccontrol.browser-workflow", "version": 1,
                "name": "json_other_wait_kind", "browser": "chrome",
                "steps": [dict(other_kind, present=False)],
            }
            with self.subTest(kind=other_kind["kind"]):
                with self.assertRaises(WorkflowDefinitionError):
                    BrowserWorkflow.from_json(self.encode_payload(payload), tab_id=91)

    def test_action_skip_if_missing_json_is_strict_backward_compatible_and_private(self) -> None:
        skip_workflow = BrowserWorkflow(
            "json_conditional_action", "chrome", 23,
            (WorkflowStep.act(
                "conditional", role="button", label="SKIP_JSON_LABEL_SECRET",
                action="click", skip_if_missing=True,
            ),),
        )
        with self.assertRaises(WorkflowDefinitionError) as caught:
            skip_workflow.to_json()
        self.assertNotIn("SKIP_JSON_LABEL_SECRET", str(caught.exception))

        encoded = skip_workflow.to_json(include_sensitive_text=True)
        payload = json.loads(encoded)
        self.assertIs(payload["steps"][0]["skip_if_missing"], True)
        restored = BrowserWorkflow.from_json(encoded, tab_id=91)
        self.assertIs(restored.steps[0].skip_if_missing, True)
        self.assertEqual(restored.to_json(include_sensitive_text=True), encoded)

        default_workflow = BrowserWorkflow(
            "json_default_action", "chrome", 23,
            (WorkflowStep.act(
                "conditional", role="button", label="SKIP_JSON_LABEL_SECRET", action="click",
            ),),
        )
        default_encoded = default_workflow.to_json(include_sensitive_text=True)
        default_payload = json.loads(default_encoded)
        self.assertNotIn("skip_if_missing", default_payload["steps"][0])
        legacy_restored = BrowserWorkflow.from_json(default_encoded, tab_id=92)
        self.assertIs(legacy_restored.steps[0].skip_if_missing, False)
        self.assertEqual(legacy_restored.to_json(include_sensitive_text=True), default_encoded)

        explicit_false = json.loads(default_encoded)
        explicit_false["steps"][0]["skip_if_missing"] = False
        explicit_false_encoded = self.encode_payload(explicit_false)
        explicit_false_restored = BrowserWorkflow.from_json(explicit_false_encoded, tab_id=93)
        self.assertIs(explicit_false_restored.steps[0].skip_if_missing, False)
        self.assertEqual(explicit_false_restored.to_json(include_sensitive_text=True), default_encoded)

        for invalid in (None, 0, 1, "true"):
            malformed = json.loads(encoded)
            malformed["steps"][0]["skip_if_missing"] = invalid
            with self.subTest(skip_if_missing=invalid):
                with self.assertRaises(WorkflowDefinitionError):
                    BrowserWorkflow.from_json(self.encode_payload(malformed), tab_id=91)

        other_kind = {
            "schema": "maccontrol.browser-workflow", "version": 1,
            "name": "json_locate", "browser": "chrome",
            "steps": [{
                "step_id": "locate", "kind": "locate", "timeout_ms": 500,
                "locator": {"role": "button", "label": "SKIP_JSON_LABEL_SECRET"},
                "skip_if_missing": True,
            }],
        }
        with self.assertRaises(WorkflowDefinitionError):
            BrowserWorkflow.from_json(self.encode_payload(other_kind), tab_id=91)

    @staticmethod
    def _content_step(kind: str) -> WorkflowStep:
        if kind == "wait_visible_text":
            return WorkflowStep.wait_for_text(
                "scan", expected_text="PAGINATED_EXPECTED_SECRET", timeout_ms=2_000
            )
        return WorkflowStep.readback_text(
            "scan", expected_text="PAGINATED_EXPECTED_SECRET", timeout_ms=2_000
        )

    @staticmethod
    def _paginated_pages(cursor: str) -> dict[str | None, Mapping[str, Any]]:
        return {
            None: {
                "content": [{"type": "paragraph", "text": "FIRST_PAGE_PRIVATE_SECRET"}],
                "content_truncated": True,
                "next_content_cursor": cursor,
            },
            cursor: {
                "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                "content_truncated": False,
            },
        }

    @staticmethod
    def _assert_cursor_privacy(
        test: unittest.TestCase,
        result: Any,
        timeline: OperationTimeline,
        cursor: str,
    ) -> None:
        event_json = timeline.to_json()
        result_json = json.dumps(result.as_dict(), sort_keys=True)
        replay_json = json.dumps([event.as_dict() for event in timeline.replay()], sort_keys=True)
        for secret in ("bcp-", cursor, "PAGINATED_EXPECTED_SECRET", "FIRST_PAGE_PRIVATE_SECRET"):
            test.assertNotIn(secret, event_json)
            test.assertNotIn(secret, result_json)
            test.assertNotIn(secret, replay_json)

    def test_readback_and_wait_follow_content_cursor_without_dispatch(self) -> None:
        cursor = "bcp-" + "a" * 48
        for kind in ("wait_visible_text", "readback"):
            with self.subTest(kind=kind):
                fake = FakeBrowserMCP()
                pages = self._paginated_pages(cursor)
                if kind == "readback":
                    first_page = dict(pages[None])
                    first_page.pop("content_truncated")
                    pages[None] = first_page
                fake.content_pages = pages
                timeline = OperationTimeline()
                clock = FakeClock()
                runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
                workflow = BrowserWorkflow("cursor_scan", "chrome", 17, (self._content_step(kind),))
                runner.register(workflow)

                result = runner.run("cursor_scan")

                self.assertEqual(result.state, "completed")
                self.assertEqual(result.steps[0].state, "observed" if kind == "wait_visible_text" else "verified")
                self.assertEqual(fake.action_calls, [])
                snapshot_calls = [arguments for name, arguments, _ in fake.calls if name == "mac_browser_snapshot"]
                self.assertEqual(len(snapshot_calls), 2)
                self.assertTrue(all(arguments["browser"] == "chrome" for arguments in snapshot_calls))
                self.assertTrue(all(arguments["tab_id"] == 17 for arguments in snapshot_calls))
                self.assertTrue(all(arguments["include_content"] is True for arguments in snapshot_calls))
                self.assertNotIn("content_cursor", snapshot_calls[0])
                self.assertEqual(snapshot_calls[1]["content_cursor"], cursor)
                self._assert_cursor_privacy(self, result, timeline, cursor)

    def test_invalid_or_incomplete_content_cursor_stops_without_dispatch(self) -> None:
        cursor = "bcp-" + "b" * 48
        cases: dict[str, dict[str | None, Mapping[str, Any]]] = {
            "truncated_without_cursor": {
                None: {
                    "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                    "content_truncated": True,
                },
            },
            "malformed_cursor": {
                None: {
                    "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                    "content_truncated": True,
                    "next_content_cursor": "bcp-BAD",
                },
            },
            "malformed_truncated": {
                None: {
                    "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                    "content_truncated": 1,
                },
            },
            "false_truncated_with_cursor": {
                None: {"content": [], "content_truncated": False, "next_content_cursor": cursor},
            },
            "repeated_cursor": {
                None: {"content": [], "content_truncated": True, "next_content_cursor": cursor},
                cursor: {
                    "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                    "content_truncated": True,
                    "next_content_cursor": cursor,
                },
            },
        }
        page_limit: dict[str | None, Mapping[str, Any]] = {}
        cursors = [f"bcp-{index:048x}" for index in range(1, 17)]
        for page_index in range(16):
            page_key = None if page_index == 0 else cursors[page_index - 1]
            page_limit[page_key] = {
                "content": [],
                "content_truncated": True,
                "next_content_cursor": cursors[page_index],
            }
        cases["page_limit"] = page_limit

        for name, pages in cases.items():
            with self.subTest(case=name):
                fake = FakeBrowserMCP()
                fake.content_pages = pages
                timeline = OperationTimeline()
                runner = BrowserWorkflowRunner(fake, timeline=timeline)
                workflow = BrowserWorkflow("cursor_scan", "chrome", 17, (self._content_step("readback"),))
                runner.register(workflow)

                result = runner.run("cursor_scan")

                self.assertEqual(result.stop_reason, "content_unavailable")
                self.assertEqual(result.steps[0].state, "failed")
                self.assertEqual(fake.action_calls, [])
                self.assertEqual(fake.snapshot_count, 16 if name == "page_limit" else (2 if name == "repeated_cursor" else 1))
                self._assert_cursor_privacy(self, result, timeline, cursor)

    def test_absence_wait_fails_closed_for_incomplete_cursor_errors_and_cancellation(self) -> None:
        expected = "WAIT_ABSENCE_FAIL_CLOSED_EXPECTED_SENTINEL"
        cursor = "bcp-" + "f" * 48
        scenarios = (
            "truncated_without_cursor", "bad_cursor", "repeated_cursor", "expired_cursor",
            "page_limit", "mcp_error", "timeout", "transport_error", "cancelled",
        )
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                if scenario == "truncated_without_cursor":
                    fake.content_pages = {
                        None: {"content": [], "content_truncated": True},
                    }
                elif scenario == "bad_cursor":
                    fake.content_pages = {
                        None: {
                            "content": [], "content_truncated": True,
                            "next_content_cursor": "bcp-BAD",
                        },
                    }
                elif scenario == "repeated_cursor":
                    fake.content_pages = {
                        None: {
                            "content": [], "content_truncated": True,
                            "next_content_cursor": cursor,
                        },
                        cursor: {
                            "content": [], "content_truncated": True,
                            "next_content_cursor": cursor,
                        },
                    }
                elif scenario == "expired_cursor":
                    fake.content_pages = {
                        None: {
                            "content": [], "content_truncated": True,
                            "next_content_cursor": cursor,
                        },
                    }
                    fake.error_content_cursor = cursor
                elif scenario == "page_limit":
                    pages: dict[str | None, Mapping[str, Any]] = {}
                    cursors = [f"bcp-{index + 500:048x}" for index in range(MAX_VISIBLE_CONTENT_PAGES)]
                    for page_index, next_cursor in enumerate(cursors):
                        page_key = None if page_index == 0 else cursors[page_index - 1]
                        pages[page_key] = {
                            "content": [], "content_truncated": True,
                            "next_content_cursor": next_cursor,
                        }
                    fake.content_pages = pages
                elif scenario == "mcp_error":
                    fake.error_next_snapshot = True
                elif scenario == "timeout":
                    fake.raise_next_snapshot = TimeoutError("WAIT_ABSENCE_TIMEOUT_SENTINEL")
                elif scenario == "transport_error":
                    fake.raise_next_snapshot = RuntimeError("WAIT_ABSENCE_TRANSPORT_ERROR_SENTINEL")

                timeline = OperationTimeline()
                clock = FakeClock()
                runner = BrowserWorkflowRunner(fake, clock=clock, sleep=clock.sleep, timeline=timeline)
                timeout_ms = 30_000 if scenario == "page_limit" else 100
                runner.register(BrowserWorkflow(
                    f"absence_failure_{scenario}", "chrome", 17,
                    (WorkflowStep.wait_for_text(
                        "wait", expected_text=expected, timeout_ms=timeout_ms,
                        poll_interval_ms=25, present=False,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = runner.run(f"absence_failure_{scenario}", cancelled=cancelled)

                expected_reason = {
                    "truncated_without_cursor": "content_unavailable",
                    "bad_cursor": "content_unavailable",
                    "repeated_cursor": "content_unavailable",
                    "expired_cursor": "snapshot_unavailable",
                    "page_limit": "content_unavailable",
                    "mcp_error": "snapshot_unavailable",
                    "timeout": "timeout",
                    "transport_error": "transport_error",
                    "cancelled": "cancelled",
                }[scenario]
                expected_state = {
                    "truncated_without_cursor": "failed",
                    "bad_cursor": "failed",
                    "repeated_cursor": "failed",
                    "expired_cursor": "failed",
                    "page_limit": "failed",
                    "mcp_error": "failed",
                    "timeout": "timed_out",
                    "transport_error": "failed",
                    "cancelled": "cancelled",
                }[scenario]
                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, expected_state)
                self.assertIsNone(result.steps[0].observed)
                self.assertEqual(fake.action_calls, [])
                self.assertNotIn(expected, timeline.to_json())
                self.assertNotIn(cursor, timeline.to_json())
                self.assertNotIn("WAIT_ABSENCE_TIMEOUT_SENTINEL", timeline.to_json())
                self.assertNotIn("WAIT_ABSENCE_TRANSPORT_ERROR_SENTINEL", timeline.to_json())
                self.assertNotIn(expected, json.dumps(result.as_dict(), sort_keys=True))
                expected_calls = {
                    "repeated_cursor": 2, "expired_cursor": 2,
                    "page_limit": MAX_VISIBLE_CONTENT_PAGES,
                }.get(scenario, 1)
                self.assertEqual(fake.snapshot_count, expected_calls)

    def test_page_limit_preserves_match_on_last_page(self) -> None:
        cursors = [f"bcp-{index + 200:048x}" for index in range(16)]
        pages: dict[str | None, Mapping[str, Any]] = {}
        for page_index in range(16):
            page_key = None if page_index == 0 else cursors[page_index - 1]
            pages[page_key] = {
                "content": ([{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}]
                            if page_index == 15 else []),
                "content_truncated": True,
                "next_content_cursor": cursors[page_index],
            }
        fake = FakeBrowserMCP()
        fake.content_pages = pages
        timeline = OperationTimeline()
        runner = BrowserWorkflowRunner(fake, timeline=timeline)
        runner.register(BrowserWorkflow("cursor_last_page_match", "chrome", 17,
                                        (self._content_step("readback"),)))

        result = runner.run("cursor_last_page_match")

        self.assertEqual(result.state, "completed")
        self.assertTrue(result.steps[0].observed)
        self.assertEqual(fake.snapshot_count, 16)
        self.assertEqual(fake.action_calls, [])
        self._assert_cursor_privacy(self, result, timeline, cursors[-1])

    def test_content_cursor_is_not_passed_to_mutation_or_ref(self) -> None:
        cursor = "bcp-" + "e" * 48
        fake = FakeBrowserMCP()
        fake.content_pages = self._paginated_pages(cursor)
        runner = BrowserWorkflowRunner(fake)
        runner.register(BrowserWorkflow(
            "cursor_then_action",
            "chrome",
            17,
            (
                self._content_step("wait_visible_text"),
                WorkflowStep.act("act", role="textbox", label="Search", action="click"),
            ),
        ))

        result = runner.run("cursor_then_action")

        self.assertEqual(result.state, "completed")
        self.assertEqual(len(fake.action_calls), 1)
        self.assertNotIn("content_cursor", fake.action_calls[0])
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[-1])
        action_snapshots = [
            arguments for name, arguments, _ in fake.calls
            if name == "mac_browser_snapshot" and arguments.get("include_content") is not True
        ]
        self.assertEqual(len(action_snapshots), 1)
        self.assertNotIn("content_cursor", action_snapshots[0])


class BrowserVisibleContentReaderTests(unittest.TestCase):
    def test_explicit_reader_returns_only_complete_text_blocks(self) -> None:
        cursor = "bcp-" + "1" * 48
        fake = FakeBrowserMCP()
        fake.content_pages = _visible_reader_pages(cursor)
        fake.omit_snapshot_busy = True
        fake.page_url = "READER_URL_SECRET"
        fake.page_title = "READER_TITLE_SECRET"
        fake.ref_value = "mc-READER_REF_SECRET"
        reader = BrowserVisibleContentReader(fake)
        timeline = OperationTimeline()

        with patch.object(OperationTimeline, "record_browser_call", side_effect=AssertionError("timeline used")), \
                patch("builtins.open", side_effect=AssertionError("file opened")):
            blocks = reader.read("chrome", 17)

        self.assertEqual(
            [(block.type, block.text) for block in blocks],
            [
                ("heading", "READER_FIRST_TEXT_SECRET"),
                ("paragraph", "READER_SECOND_TEXT_SECRET"),
            ],
        )
        self.assertFalse(hasattr(reader, "_timeline"))
        self.assertEqual([name for name, _, _ in fake.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertTrue(all(args["include_content"] is True for _, args, _ in fake.calls))
        self.assertTrue(all(args["browser"] == "chrome" and args["tab_id"] == 17
                            for _, args, _ in fake.calls))
        self.assertNotIn("content_cursor", fake.calls[0][1])
        self.assertEqual(fake.calls[1][1]["content_cursor"], cursor)
        output = json.dumps([{"type": block.type, "text": block.text} for block in blocks])
        for private in ("READER_URL_SECRET", "READER_TITLE_SECRET", "READER_REF_SECRET", cursor, "17"):
            self.assertNotIn(private, output)
        self.assertIn("READER_FIRST_TEXT_SECRET", output)
        self.assertIn("READER_SECOND_TEXT_SECRET", output)
        self.assertEqual(len(timeline), 0)

    def test_reader_rejects_request_identity_errors_and_mcp_error(self) -> None:
        fake = FakeBrowserMCP()
        reader = BrowserVisibleContentReader(fake)
        for browser, tab_id in (("unsupported", 17), ("chrome", True), ("chrome", -1)):
            with self.subTest(browser=browser, tab_id=tab_id):
                with self.assertRaises(VisibleContentReadError) as caught:
                    reader.read(browser, tab_id)  # type: ignore[arg-type]
                self.assertEqual(caught.exception.reason, "invalid_request")
        self.assertEqual(fake.calls, [])

        fake.snapshot_browser = "safari"
        with self.assertRaises(VisibleContentReadError) as identity_error:
            reader.read("chrome", 17)
        self.assertEqual(identity_error.exception.reason, "snapshot_unavailable")
        self.assertEqual(fake.action_calls, [])

        fake = FakeBrowserMCP()
        fake.content_pages = {
            None: {
                "content": [{"type": "paragraph", "text": "PARTIAL_BUSY_SECRET"}],
                "content_truncated": False,
            },
        }
        fake.extra_snapshot_evidence["busy"] = "not-a-bool"
        with self.assertRaises(VisibleContentReadError) as busy_error:
            BrowserVisibleContentReader(fake).read("chrome", 17)
        self.assertEqual(busy_error.exception.reason, "snapshot_unavailable")
        self.assertNotIn("PARTIAL_BUSY_SECRET", str(busy_error.exception))
        self.assertEqual(fake.action_calls, [])

        fake = FakeBrowserMCP()
        fake.error_next_snapshot = True
        with self.assertRaises(VisibleContentReadError) as mcp_error:
            BrowserVisibleContentReader(fake).read("chrome", 17)
        self.assertEqual(mcp_error.exception.reason, "mcp_error")
        self.assertNotIn("SYNTHETIC_MCP_ERROR", str(mcp_error.exception))
        self.assertEqual(fake.action_calls, [])

    def test_reader_rejects_bad_content_and_cursor_without_partial_output(self) -> None:
        cursor = "bcp-" + "2" * 48
        cases: dict[str, tuple[dict[str | None, Mapping[str, Any]], str]] = {
            "unknown_block_type": (
                {None: {"content": [{"type": "image", "text": "PARTIAL_CONTENT_SECRET"}]}},
                "content_schema_error",
            ),
            "extra_block_field": (
                {None: {"content": [{"type": "paragraph", "text": "PARTIAL_CONTENT_SECRET",
                                    "ref": "BLOCK_REF_SECRET"}]}},
                "content_schema_error",
            ),
            "oversize_block": (
                {None: {"content": [{"type": "paragraph", "text": "x" * 401}]}},
                "content_schema_error",
            ),
            "malformed_cursor": (
                {None: {"content": [{"type": "paragraph", "text": "PARTIAL_CONTENT_SECRET"},
                                    ], "content_truncated": True, "next_content_cursor": "bcp-BAD"}},
                "content_unavailable",
            ),
            "truncated_without_cursor": (
                {None: {"content": [{"type": "paragraph", "text": "PARTIAL_CONTENT_SECRET"}],
                        "content_truncated": True}},
                "content_unavailable",
            ),
            "repeated_cursor": (
                {
                    None: {"content": [{"type": "paragraph", "text": "PARTIAL_CONTENT_SECRET"}],
                           "content_truncated": True, "next_content_cursor": cursor},
                    cursor: {"content": [{"type": "paragraph", "text": "SECOND_PARTIAL_SECRET"}],
                             "content_truncated": True, "next_content_cursor": cursor},
                },
                "content_unavailable",
            ),
        }
        page_limit: dict[str | None, Mapping[str, Any]] = {}
        cursors = [f"bcp-{index + 400:048x}" for index in range(MAX_VISIBLE_CONTENT_PAGES)]
        for page_index in range(MAX_VISIBLE_CONTENT_PAGES):
            page_key = None if page_index == 0 else cursors[page_index - 1]
            page_limit[page_key] = {
                "content": [{"type": "paragraph", "text": "PARTIAL_CONTENT_SECRET"}],
                "content_truncated": True,
                "next_content_cursor": cursors[page_index],
            }
        cases["page_limit"] = (page_limit, "content_unavailable")

        for case, (pages, reason) in cases.items():
            with self.subTest(case=case):
                fake = FakeBrowserMCP()
                fake.content_pages = pages
                reader = BrowserVisibleContentReader(fake)
                with self.assertRaises(VisibleContentReadError) as caught:
                    reader.read("chrome", 17)
                self.assertEqual(caught.exception.reason, reason)
                self.assertNotIn("PARTIAL_CONTENT_SECRET", str(caught.exception))
                self.assertEqual(fake.action_calls, [])
                self.assertEqual(
                    fake.snapshot_count,
                    MAX_VISIBLE_CONTENT_PAGES if case == "page_limit" else
                    (2 if case in {"repeated_cursor"} else 1),
                )

    def test_reader_enforces_total_text_timeout_and_callback_cancellation(self) -> None:
        cursor = "bcp-" + "3" * 48
        fake = FakeBrowserMCP()
        fake.content_pages = {
            None: {"content": [{"type": "paragraph", "text": "123456"}],
                   "content_truncated": True, "next_content_cursor": cursor},
            cursor: {"content": [{"type": "paragraph", "text": "78901"}],
                     "content_truncated": False},
        }
        with self.assertRaises(VisibleContentReadError) as limit_error:
            BrowserVisibleContentReader(fake, max_total_text_chars=10).read("chrome", 17)
        self.assertEqual(limit_error.exception.reason, "text_limit_exceeded")
        self.assertNotIn("123456", str(limit_error.exception))
        self.assertEqual(fake.action_calls, [])

        def timed_out_transport(name: str, arguments: Mapping[str, Any], *, timeout: float) -> Any:
            raise TimeoutError("READER_TIMEOUT_SECRET")

        with self.assertRaises(VisibleContentReadError) as timeout_error:
            BrowserVisibleContentReader(timed_out_transport).read("chrome", 17)
        self.assertEqual(timeout_error.exception.reason, "timeout")
        self.assertNotIn("READER_TIMEOUT_SECRET", str(timeout_error.exception))

        fake = FakeBrowserMCP()
        fake.content_pages = _visible_reader_pages(cursor)
        checks = 0

        def cancel_after_first_page() -> bool:
            nonlocal checks
            checks += 1
            return checks >= 3

        with self.assertRaises(VisibleContentReadError) as cancelled_error:
            BrowserVisibleContentReader(fake).read("chrome", 17, cancelled=cancel_after_first_page)
        self.assertEqual(cancelled_error.exception.reason, "cancelled")
        self.assertEqual(fake.snapshot_count, 1)
        self.assertEqual(fake.action_calls, [])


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

    async def test_async_runner_unregister_drops_definition_without_transport_calls(self) -> None:
        fake = FakeBrowserMCP()
        runner, transport, _ = self.make_runner(fake)
        workflow = _form_workflow()
        runner.register(workflow)

        self.assertTrue(runner.unregister("synthetic_form"))
        self.assertFalse(runner.unregister("synthetic_form"))
        self.assertFalse(runner.unregister("missing_workflow"))
        with self.assertRaises(KeyError) as missing:
            await runner.run("synthetic_form")
        self.assertEqual(missing.exception.args, ("workflow is not registered",))

        runner.register(workflow)
        self.assertTrue(runner.unregister("synthetic_form"))
        with self.assertRaises(TypeError):
            runner.unregister(None)  # type: ignore[arg-type]
        self.assertEqual(transport.calls, [])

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

    async def test_async_wait_for_text_absence_waits_for_complete_paginated_disappearance(self) -> None:
        cursor = "bcp-" + "1" * 48
        expected = "ASYNC_WAIT_TEXT_ABSENCE_EXPECTED_SENTINEL"
        fake = FakeBrowserMCP()
        fake.content_pages_by_scan = [
            {
                None: {
                    "content": [{"type": "paragraph", "text": "first page only"}],
                    "content_truncated": True,
                    "next_content_cursor": cursor,
                },
                cursor: {
                    "content": [{"type": "paragraph", "text": expected}],
                    "content_truncated": False,
                },
            },
            {
                None: {
                    "content": [{"type": "paragraph", "text": "text is gone"}],
                    "content_truncated": True,
                    "next_content_cursor": cursor,
                },
                cursor: {
                    "content": [{"type": "paragraph", "text": "still absent"}],
                    "content_truncated": False,
                },
            },
        ]
        timeline = OperationTimeline()
        runner, transport, clock = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_wait_text_absence", "safari", 52,
            (WorkflowStep.wait_for_text(
                "wait", expected_text=expected, timeout_ms=200,
                poll_interval_ms=25, present=False,
            ),),
        ))

        result = await runner.run("async_wait_text_absence")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "observed")
        self.assertIs(result.steps[0].observed, False)
        self.assertEqual(fake.content_scan_count, 2)
        self.assertEqual(fake.snapshot_count, 4)
        self.assertEqual(clock.now, 0.025)
        self.assertEqual(fake.action_calls, [])
        snapshot_calls = [arguments for name, arguments, _ in transport.calls
                          if name == "mac_browser_snapshot"]
        self.assertEqual(len(snapshot_calls), 4)
        self.assertTrue(all(arguments["include_content"] is True for arguments in snapshot_calls))
        self.assertEqual(
            [arguments.get("content_cursor") for arguments in snapshot_calls],
            [None, cursor, None, cursor],
        )
        self.assertTrue(all(event.call_kind == "snapshot" for event in timeline.replay()))
        for secret in (expected, cursor, "still absent"):
            self.assertNotIn(secret, timeline.to_json())
            self.assertNotIn(secret, json.dumps(result.as_dict(), sort_keys=True))

    async def test_async_wait_for_text_default_presence_and_absence_timeout_keep_last_observation(self) -> None:
        expected = "ASYNC_WAIT_TEXT_PRESENCE_EXPECTED_SENTINEL"
        fake = FakeBrowserMCP()
        fake.content_pages_by_scan = [
            {None: {"content": [], "content_truncated": False}},
            {None: {
                "content": [{"type": "paragraph", "text": expected}],
                "content_truncated": False,
            }},
        ]
        runner, _, clock = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "async_wait_text_default_presence", "safari", 52,
            (WorkflowStep.wait_for_text(
                "wait", expected_text=expected, timeout_ms=200, poll_interval_ms=25,
            ),),
        ))

        result = await runner.run("async_wait_text_default_presence")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "observed")
        self.assertIs(result.steps[0].observed, True)
        self.assertEqual(fake.snapshot_count, 2)
        self.assertEqual(clock.now, 0.025)
        self.assertEqual(fake.action_calls, [])

        still_present = FakeBrowserMCP()
        still_present.content_pages = {
            None: {
                "content": [{"type": "paragraph", "text": expected}],
                "content_truncated": False,
            },
        }
        timeout_runner, _, _ = self.make_runner(still_present)
        timeout_runner.register(BrowserWorkflow(
            "async_wait_text_absence_timeout", "safari", 52,
            (WorkflowStep.wait_for_text(
                "wait", expected_text=expected, timeout_ms=50,
                poll_interval_ms=25, present=False,
            ),),
        ))

        timeout_result = await timeout_runner.run("async_wait_text_absence_timeout")

        self.assertEqual(timeout_result.stop_reason, "condition_timeout")
        self.assertEqual(timeout_result.steps[0].state, "condition_timeout")
        self.assertIs(timeout_result.steps[0].observed, True)
        self.assertEqual(still_present.snapshot_count, 2)
        self.assertEqual(still_present.action_calls, [])

    async def test_async_absence_wait_fails_closed_for_incomplete_cursor_errors_and_cancel(self) -> None:
        expected = "ASYNC_WAIT_ABSENCE_FAIL_CLOSED_EXPECTED_SENTINEL"
        cursor = "bcp-" + "2" * 48
        scenarios = (
            "truncated_without_cursor", "bad_cursor", "repeated_cursor", "expired_cursor",
            "page_limit", "mcp_error", "timeout", "transport_error", "cancelled",
        )
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                if scenario == "truncated_without_cursor":
                    fake.content_pages = {None: {"content": [], "content_truncated": True}}
                elif scenario == "bad_cursor":
                    fake.content_pages = {
                        None: {"content": [], "content_truncated": True, "next_content_cursor": "bcp-BAD"},
                    }
                elif scenario == "repeated_cursor":
                    fake.content_pages = {
                        None: {"content": [], "content_truncated": True, "next_content_cursor": cursor},
                        cursor: {"content": [], "content_truncated": True, "next_content_cursor": cursor},
                    }
                elif scenario == "expired_cursor":
                    fake.content_pages = {
                        None: {"content": [], "content_truncated": True, "next_content_cursor": cursor},
                    }
                    fake.error_content_cursor = cursor
                elif scenario == "page_limit":
                    pages: dict[str | None, Mapping[str, Any]] = {}
                    cursors = [f"bcp-{index + 700:048x}" for index in range(MAX_VISIBLE_CONTENT_PAGES)]
                    for page_index, next_cursor in enumerate(cursors):
                        page_key = None if page_index == 0 else cursors[page_index - 1]
                        pages[page_key] = {
                            "content": [], "content_truncated": True,
                            "next_content_cursor": next_cursor,
                        }
                    fake.content_pages = pages
                elif scenario == "mcp_error":
                    fake.error_next_snapshot = True
                elif scenario == "timeout":
                    fake.raise_next_snapshot = TimeoutError("ASYNC_WAIT_ABSENCE_TIMEOUT_SENTINEL")
                elif scenario == "transport_error":
                    fake.raise_next_snapshot = RuntimeError("ASYNC_WAIT_ABSENCE_TRANSPORT_ERROR_SENTINEL")

                timeline = OperationTimeline()
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                timeout_ms = 30_000 if scenario == "page_limit" else 100
                runner.register(BrowserWorkflow(
                    f"async_absence_failure_{scenario}", "safari", 52,
                    (WorkflowStep.wait_for_text(
                        "wait", expected_text=expected, timeout_ms=timeout_ms,
                        poll_interval_ms=25, present=False,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = await runner.run(f"async_absence_failure_{scenario}", cancelled=cancelled)

                expected_reason = {
                    "truncated_without_cursor": "content_unavailable",
                    "bad_cursor": "content_unavailable",
                    "repeated_cursor": "content_unavailable",
                    "expired_cursor": "snapshot_unavailable",
                    "page_limit": "content_unavailable",
                    "mcp_error": "snapshot_unavailable",
                    "timeout": "timeout",
                    "transport_error": "transport_error",
                    "cancelled": "cancelled",
                }[scenario]
                expected_state = {
                    "truncated_without_cursor": "failed",
                    "bad_cursor": "failed",
                    "repeated_cursor": "failed",
                    "expired_cursor": "failed",
                    "page_limit": "failed",
                    "mcp_error": "failed",
                    "timeout": "timed_out",
                    "transport_error": "failed",
                    "cancelled": "cancelled",
                }[scenario]
                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, expected_state)
                self.assertIsNone(result.steps[0].observed)
                self.assertEqual(fake.action_calls, [])
                self.assertEqual([name for name, _, _ in transport.calls], ["mac_browser_snapshot"] * fake.snapshot_count)
                for secret in (
                    expected, cursor, "ASYNC_WAIT_ABSENCE_TIMEOUT_SENTINEL",
                    "ASYNC_WAIT_ABSENCE_TRANSPORT_ERROR_SENTINEL",
                ):
                    self.assertNotIn(secret, timeline.to_json())
                    self.assertNotIn(secret, json.dumps(result.as_dict(), sort_keys=True))
                expected_calls = {
                    "repeated_cursor": 2, "expired_cursor": 2,
                    "page_limit": MAX_VISIBLE_CONTENT_PAGES,
                }.get(scenario, 1)
                self.assertEqual(fake.snapshot_count, expected_calls)

    async def test_async_wait_for_text_task_cancellation_is_not_absence(self) -> None:
        started = asyncio.Event()
        timeline = OperationTimeline()
        calls: list[str] = []

        async def paused_transport(
            name: str, arguments: Mapping[str, Any], *, timeout: float
        ) -> Mapping[str, Any]:
            calls.append(name)
            if name == "mac_browser_snapshot":
                started.set()
                await asyncio.Event().wait()
            return {"isError": True, "content": []}

        clock = FakeClock()

        async def sleep(seconds: float) -> None:
            clock.sleep(seconds)
            await asyncio.sleep(0)

        runner = AsyncBrowserWorkflowRunner(paused_transport, clock=clock, sleep=sleep, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_wait_text_cancelled", "safari", 52,
            (WorkflowStep.wait_for_text(
                "wait", expected_text="ASYNC_WAIT_TEXT_CANCEL_SENTINEL", present=False,
            ),),
        ))
        task = asyncio.create_task(runner.run("async_wait_text_cancelled"))
        await asyncio.wait_for(started.wait(), timeout=1.0)
        task.cancel("ASYNC_WAIT_TEXT_TASK_CANCEL_SENTINEL")

        with self.assertRaises(asyncio.CancelledError):
            await task

        self.assertEqual(calls, ["mac_browser_snapshot"])
        event = next(timeline.replay())
        self.assertEqual(
            (event.call_kind, event.step_kind, event.state, event.failure_kind),
            ("snapshot", "wait_visible_text", "transport_raised", "interrupted"),
        )
        self.assertNotIn("ASYNC_WAIT_TEXT_CANCEL_SENTINEL", timeline.to_json())
        self.assertNotIn("ASYNC_WAIT_TEXT_TASK_CANCEL_SENTINEL", timeline.to_json())

    async def test_async_action_skip_if_missing_skips_without_dispatch_and_continues(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_text = "ASYNC_ACTION_SKIP_LABEL_SENTINEL"
        fake.target_appears_after_snapshot_count = 99
        timeline = OperationTimeline()
        runner, transport, _ = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_skip_missing_action", "safari", 52,
            (
                WorkflowStep.act(
                    "conditional", role="textbox", label="ASYNC_ACTION_SKIP_LABEL_SENTINEL",
                    action="click", skip_if_missing=True,
                ),
                WorkflowStep.wait_for_locator(
                    "confirm_absent", role="textbox", label="ASYNC_ACTION_SKIP_LABEL_SENTINEL",
                    present=False,
                ),
            ),
        ))

        result = await runner.run("async_skip_missing_action")

        self.assertEqual(result.state, "completed")
        self.assertEqual([step.state for step in result.steps], ["skipped", "observed"])
        self.assertEqual([step.match_count for step in result.steps], [0, 0])
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertEqual([event.step_kind for event in timeline.replay()], [
            "action", "wait_for_locator",
        ])
        self.assertNotIn("ASYNC_ACTION_SKIP_LABEL_SENTINEL", timeline.to_json())
        self.assertNotIn("ASYNC_ACTION_SKIP_LABEL_SENTINEL", json.dumps(result.as_dict(), sort_keys=True))

    async def test_async_action_skip_if_missing_dispatches_once_for_one_fresh_match(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_text = "ASYNC_ACTION_SKIP_MATCH_LABEL_SENTINEL"
        timeline = OperationTimeline()
        runner, transport, _ = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_conditional_action_match", "safari", 52,
            (WorkflowStep.act(
                "conditional", role="textbox", label="ASYNC_ACTION_SKIP_MATCH_LABEL_SENTINEL",
                action="click", skip_if_missing=True,
            ),),
        ))

        result = await runner.run("async_conditional_action_match")

        self.assertEqual(result.steps[0].state, "dispatched_unverified")
        self.assertEqual(result.steps[0].match_count, 1)
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[0])
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_action",
        ])
        self.assertNotIn("ASYNC_ACTION_SKIP_MATCH_LABEL_SENTINEL", timeline.to_json())
        self.assertNotIn("ASYNC_ACTION_SKIP_MATCH_LABEL_SENTINEL", json.dumps(result.as_dict(), sort_keys=True))

    async def test_async_file_selection_gate_matches_sync_pass_and_fail_closed_behavior(self) -> None:
        file_label = "ASYNC_FILE_GATE_INPUT_LABEL_PRIVATE"
        scenarios = ("true", "false", "missing", "wrong_type", "ambiguous", "truncated", "wrong_tab")
        expected_reasons = {
            "false": "file_selection_unconfirmed",
            "missing": "file_selection_unconfirmed",
            "wrong_type": "snapshot_unavailable",
            "ambiguous": "file_input_ambiguous",
            "truncated": "snapshot_unavailable",
            "wrong_tab": "snapshot_unavailable",
        }
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                file_item: dict[str, Any] = {
                    "role": "file", "text": file_label, "tag": "input", "type": "file",
                    "disabled": False, "file_selected": True,
                }
                if scenario == "false":
                    file_item["file_selected"] = False
                elif scenario == "missing":
                    file_item.pop("file_selected")
                elif scenario == "wrong_type":
                    file_item["file_selected"] = "true"
                elif scenario == "ambiguous":
                    fake.extra_snapshot_items = [dict(file_item), dict(file_item)]
                elif scenario == "truncated":
                    fake.truncated_snapshot = True
                elif scenario == "wrong_tab":
                    fake.snapshot_tab_id = 18
                if scenario != "ambiguous":
                    fake.extra_snapshot_items = [file_item]
                runner, transport, _ = self.make_runner(fake)
                runner.register(BrowserWorkflow(
                    f"async_file_gate_{scenario}", "chrome", 17,
                    (WorkflowStep.act(
                        "submit", role="textbox", label="Search", action="click",
                        require_file_selected=Locator("file", file_label),
                    ),),
                ))

                result = await runner.run(f"async_file_gate_{scenario}")

                if scenario == "true":
                    self.assertEqual(result.state, "completed")
                    self.assertEqual(result.steps[0].state, "dispatched_unverified")
                    self.assertEqual(fake.snapshot_count, 1)
                    self.assertEqual(len(fake.action_calls), 1)
                    self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[0])
                    self.assertEqual([name for name, _, _ in transport.calls], [
                        "mac_browser_snapshot", "mac_browser_action",
                    ])
                else:
                    self.assertEqual(result.state, "stopped")
                    self.assertEqual(result.stop_reason, expected_reasons[scenario])
                    expected_state = "failed" if expected_reasons[scenario] == "snapshot_unavailable" else expected_reasons[scenario]
                    self.assertEqual(result.steps[0].state, expected_state)
                    self.assertEqual(fake.snapshot_count, 1)
                    self.assertEqual(fake.action_calls, [])
                    self.assertEqual([name for name, _, _ in transport.calls], ["mac_browser_snapshot"])

    async def test_async_wait_for_file_selected_polls_without_dispatch_or_file_data(self) -> None:
        label = "ASYNC_WAIT_FILE_SELECTED_LABEL_PRIVATE"
        filename = "ASYNC_WAIT_FILE_SELECTED_FILENAME_PRIVATE"
        path = "ASYNC_WAIT_FILE_SELECTED_PATH_PRIVATE"
        file_item = {
            "role": "file", "text": label, "tag": "input", "type": "file",
            "disabled": False,
        }
        fake = FakeBrowserMCP()
        fake.snapshot_items_sequence = [
            [{**file_item, "file_selected": False}],
            [{**file_item, "file_selected": True}],
        ]
        fake.page_url = f"https://private.example.test/{path}?filename={filename}"
        fake.page_title = filename
        timeline = OperationTimeline()
        runner, transport, clock = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_wait_file_selected", "safari", 52,
            (WorkflowStep.wait_for_file_selected(
                "selected", Locator("file", label), timeout_ms=200, poll_interval_ms=25,
            ),),
        ))

        result = await runner.run("async_wait_file_selected")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "observed")
        self.assertIs(result.steps[0].observed, True)
        self.assertNotIn("match_count", result.steps[0].as_dict())
        self.assertNotIn("observation_count", result.steps[0].as_dict())
        self.assertEqual(clock.now, 0.025)
        self.assertEqual(fake.snapshot_count, 2)
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertTrue(all("include_content" not in arguments for _, arguments, _ in transport.calls))
        events = tuple(timeline.replay())
        self.assertEqual(len(events), 2)
        self.assertTrue(all(
            event.call_kind == "snapshot" and
            event.step_kind == "wait_for_file_selected" and
            event.action is None
            for event in events
        ))
        serialized = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
        for secret in (label, filename, path, "file_count", "bytes", "contents"):
            self.assertNotIn(secret, serialized)
        self.assertNotIn('"file_selected":', serialized)

    async def test_async_wait_for_file_selected_fails_closed_without_mutations(self) -> None:
        label = "ASYNC_WAIT_FILE_SELECTED_FAILURE_LABEL_PRIVATE"
        scenarios = (
            "timeout", "ambiguous", "missing", "no_match", "wrong_type", "truncated",
            "mismatched", "mcp_error", "transport_error", "cancelled", "file_metadata",
        )
        expected_reasons = {
            "timeout": "condition_timeout",
            "ambiguous": "ambiguous",
            "missing": "file_selection_unconfirmed",
            "no_match": "file_selection_unconfirmed",
            "wrong_type": "snapshot_unavailable",
            "truncated": "snapshot_unavailable",
            "mismatched": "snapshot_unavailable",
            "mcp_error": "snapshot_unavailable",
            "transport_error": "transport_error",
            "cancelled": "cancelled",
            "file_metadata": "snapshot_unavailable",
        }
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                file_item: dict[str, Any] = {
                    "role": "file", "text": label, "tag": "input", "type": "file",
                    "disabled": False, "file_selected": False,
                }
                fake = FakeBrowserMCP()
                if scenario == "ambiguous":
                    fake.snapshot_items_sequence = [[dict(file_item), dict(file_item)]]
                elif scenario == "missing":
                    file_item.pop("file_selected")
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "no_match":
                    fake.snapshot_items_sequence = [[]]
                elif scenario == "wrong_type":
                    file_item["file_selected"] = "true"
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "truncated":
                    fake.truncated_snapshot = True
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "mismatched":
                    fake.snapshot_browser = "chrome"
                    fake.snapshot_tab_id = 53
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario == "mcp_error":
                    fake.error_next_snapshot = True
                elif scenario == "transport_error":
                    fake.raise_next_snapshot = RuntimeError("ASYNC_WAIT_FILE_SELECTED_TRANSPORT_SECRET")
                elif scenario == "file_metadata":
                    file_item["file_count"] = "ASYNC_WAIT_FILE_SELECTED_COUNT_SECRET"
                    file_item["files"] = [{
                        "name": "ASYNC_WAIT_FILE_SELECTED_FILENAME_SECRET",
                        "path": "ASYNC_WAIT_FILE_SELECTED_PATH_SECRET",
                        "bytes": "ASYNC_WAIT_FILE_SELECTED_BYTES_SECRET",
                    }]
                    fake.snapshot_items_sequence = [[file_item]]
                elif scenario in {"timeout", "cancelled"}:
                    fake.snapshot_items_sequence = [[file_item]]
                timeline = OperationTimeline()
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"async_wait_file_selected_{scenario}", "firefox", 22,
                    (WorkflowStep.wait_for_file_selected(
                        "selected", Locator("file", label), timeout_ms=50, poll_interval_ms=25,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = await runner.run(
                    f"async_wait_file_selected_{scenario}", cancelled=cancelled
                )

                self.assertEqual(result.state, "stopped")
                self.assertEqual(result.stop_reason, expected_reasons[scenario])
                self.assertEqual(fake.action_calls, [])
                self.assertTrue(all(name == "mac_browser_snapshot" for name, _, _ in transport.calls))
                serialized = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
                for secret in (
                    label, "ASYNC_WAIT_FILE_SELECTED_TRANSPORT_SECRET",
                    "ASYNC_WAIT_FILE_SELECTED_COUNT_SECRET", "ASYNC_WAIT_FILE_SELECTED_FILENAME_SECRET",
                    "ASYNC_WAIT_FILE_SELECTED_PATH_SECRET", "ASYNC_WAIT_FILE_SELECTED_BYTES_SECRET",
                    "file_count", "files",
                ):
                    self.assertNotIn(secret, serialized)
                self.assertTrue(all(
                    event.call_kind == "snapshot" and
                    event.step_kind == "wait_for_file_selected" and
                    event.action is None
                    for event in timeline.replay()
                ))
                if scenario in {"ambiguous", "missing", "no_match", "wrong_type", "truncated",
                                "mismatched", "mcp_error", "transport_error", "file_metadata"}:
                    self.assertEqual(fake.snapshot_count, 1)
                if scenario == "timeout":
                    self.assertEqual(fake.snapshot_count, 2)
                    self.assertIs(result.steps[0].observed, False)
                if scenario == "cancelled":
                    self.assertEqual(fake.snapshot_count, 1)

    async def test_async_wait_for_file_selected_propagates_task_cancellation_without_dispatch(self) -> None:
        started = asyncio.Event()
        calls: list[str] = []
        timeline = OperationTimeline()

        async def blocked_snapshot(
            name: str, _arguments: Mapping[str, Any], *, timeout: float
        ) -> Mapping[str, Any]:
            calls.append(name)
            started.set()
            await asyncio.Event().wait()
            return {"isError": True}

        runner = AsyncBrowserWorkflowRunner(blocked_snapshot, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_file_selected_task_cancel", "chrome", 17,
            (WorkflowStep.wait_for_file_selected(
                "selected", Locator("file", "ASYNC_FILE_SELECTED_TASK_CANCEL_LABEL_PRIVATE"),
            ),),
        ))
        task = asyncio.create_task(runner.run("async_file_selected_task_cancel"))
        await asyncio.wait_for(started.wait(), timeout=1.0)
        task.cancel("ASYNC_FILE_SELECTED_TASK_CANCEL_SENTINEL")

        with self.assertRaises(asyncio.CancelledError):
            await task

        self.assertEqual(calls, ["mac_browser_snapshot"])
        event = next(timeline.replay())
        self.assertEqual(
            (event.call_kind, event.step_kind, event.action, event.state, event.failure_kind),
            ("snapshot", "wait_for_file_selected", None, "transport_raised", "interrupted"),
        )
        self.assertNotIn("ASYNC_FILE_SELECTED_TASK_CANCEL_LABEL_PRIVATE", timeline.to_json())
        self.assertNotIn("ASYNC_FILE_SELECTED_TASK_CANCEL_SENTINEL", timeline.to_json())

    async def test_async_action_skip_if_missing_fails_closed_for_ambiguity_invalid_snapshot_cancel_and_errors(self) -> None:
        scenarios = ("ambiguous", "truncated", "malformed", "mismatched", "mcp_error", "timeout", "transport_error", "cancelled")
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.target_text = "ASYNC_ACTION_SKIP_FAILURE_LABEL_SENTINEL"
                if scenario == "ambiguous":
                    fake.duplicate_target = True
                elif scenario == "truncated":
                    fake.truncated_snapshot = True
                elif scenario == "malformed":
                    fake.malformed_item = True
                elif scenario == "mismatched":
                    fake.snapshot_browser = "firefox"
                elif scenario == "mcp_error":
                    fake.error_next_snapshot = True
                elif scenario == "timeout":
                    fake.raise_next_snapshot = TimeoutError("ASYNC_ACTION_SKIP_TIMEOUT_SENTINEL")
                elif scenario == "transport_error":
                    fake.raise_next_snapshot = RuntimeError("ASYNC_ACTION_SKIP_TRANSPORT_ERROR_SENTINEL")
                timeline = OperationTimeline()
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"async_skip_failure_{scenario}", "safari", 52,
                    (WorkflowStep.act(
                        "conditional", role="textbox", label="ASYNC_ACTION_SKIP_FAILURE_LABEL_SENTINEL",
                        action="click", skip_if_missing=True,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = await runner.run(f"async_skip_failure_{scenario}", cancelled=cancelled)

                expected_reason = {
                    "ambiguous": "ambiguous",
                    "truncated": "snapshot_unavailable",
                    "malformed": "snapshot_unavailable",
                    "mismatched": "snapshot_unavailable",
                    "mcp_error": "snapshot_unavailable",
                    "timeout": "timeout",
                    "transport_error": "transport_error",
                    "cancelled": "cancelled",
                }[scenario]
                expected_state = {
                    "ambiguous": "ambiguous",
                    "truncated": "failed",
                    "malformed": "failed",
                    "mismatched": "failed",
                    "mcp_error": "failed",
                    "timeout": "timed_out",
                    "transport_error": "failed",
                    "cancelled": "cancelled",
                }[scenario]
                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, expected_state)
                self.assertEqual(fake.action_calls, [])
                self.assertEqual([name for name, _, _ in transport.calls], ["mac_browser_snapshot"])
                self.assertNotIn("ASYNC_ACTION_SKIP_FAILURE_LABEL_SENTINEL", timeline.to_json())
                self.assertNotIn("ASYNC_ACTION_SKIP_TIMEOUT_SENTINEL", timeline.to_json())
                self.assertNotIn("ASYNC_ACTION_SKIP_TRANSPORT_ERROR_SENTINEL", timeline.to_json())
                self.assertNotIn("ASYNC_ACTION_SKIP_FAILURE_LABEL_SENTINEL", json.dumps(result.as_dict(), sort_keys=True))

    async def test_async_action_skip_if_missing_propagates_task_cancellation_before_dispatch(self) -> None:
        started = asyncio.Event()
        calls: list[str] = []
        timeline = OperationTimeline()

        async def paused_transport(
            name: str, arguments: Mapping[str, Any], *, timeout: float
        ) -> Mapping[str, Any]:
            calls.append(name)
            if name == "mac_browser_snapshot":
                started.set()
                await asyncio.Event().wait()
            return {"isError": True, "content": []}

        clock = FakeClock()

        async def sleep(seconds: float) -> None:
            clock.sleep(seconds)
            await asyncio.sleep(0)

        runner = AsyncBrowserWorkflowRunner(
            paused_transport, clock=clock, sleep=sleep, timeline=timeline
        )
        runner.register(BrowserWorkflow(
            "async_skip_cancelled", "safari", 52,
            (WorkflowStep.act(
                "conditional", role="textbox", label="ASYNC_SKIP_CANCEL_LABEL_SENTINEL",
                action="click", skip_if_missing=True,
            ),),
        ))
        task = asyncio.create_task(runner.run("async_skip_cancelled"))
        await asyncio.wait_for(started.wait(), timeout=1.0)
        task.cancel("ASYNC_SKIP_TASK_CANCEL_SENTINEL")

        with self.assertRaises(asyncio.CancelledError):
            await task

        self.assertEqual(calls, ["mac_browser_snapshot"])
        event = next(timeline.replay())
        self.assertEqual((event.call_kind, event.step_kind, event.action, event.state, event.failure_kind),
                         ("snapshot", "action", "click", "transport_raised", "interrupted"))
        self.assertNotIn("ASYNC_SKIP_CANCEL_LABEL_SENTINEL", timeline.to_json())
        self.assertNotIn("ASYNC_SKIP_TASK_CANCEL_SENTINEL", timeline.to_json())

    async def test_async_action_zero_match_still_stops_when_skip_if_missing_is_default(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_appears_after_snapshot_count = 99
        runner, transport, _ = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "async_default_action_missing", "safari", 52,
            (WorkflowStep.act("act", role="textbox", label="Search", action="click"),),
        ))

        result = await runner.run("async_default_action_missing")

        self.assertEqual(result.stop_reason, "not_found")
        self.assertEqual(result.steps[0].state, "not_found")
        self.assertEqual(result.steps[0].match_count, 0)
        self.assertEqual([name for name, _, _ in transport.calls], ["mac_browser_snapshot"])
        self.assertEqual(fake.action_calls, [])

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

    async def test_async_visual_fallback_signal_is_preserved_and_stops_without_another_call(self) -> None:
        fake = FakeBrowserMCP()
        fake.action_result = _action_evidence(
            fallback="computer_use_visual",
            message="ASYNC_PRIVATE_RESPONSE_MESSAGE_SENTINEL",
            path="/private/ASYNC_PRIVATE_RESPONSE_PATH_SENTINEL",
            file_name="ASYNC_PRIVATE_RESPONSE_FILENAME_SENTINEL",
            bytes="ASYNC_PRIVATE_RESPONSE_BYTES_SENTINEL",
        )
        runner, transport, _ = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "async_visual_fallback", "chrome", 17,
            (
                WorkflowStep.act("upload", role="textbox", label="Search", action="click"),
                WorkflowStep.act("must_not_run", role="textbox", label="Search", action="click"),
            ),
        ))

        report = (await runner.run("async_visual_fallback")).as_dict()

        self.assertEqual(report["state"], "stopped")
        self.assertEqual(report["stop_reason"], "visual_fallback_required")
        self.assertEqual(report["steps"][0]["state"], "visual_fallback_required")
        self.assertEqual(report["steps"][0]["fallback"], "computer_use_visual")
        self.assertEqual(report["steps"][0]["delivered"], False)
        self.assertEqual(report["steps"][0]["verified"], False)
        self.assertEqual(report["steps"][1]["state"], "not_run")
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_action",
        ])
        self.assertEqual(fake.snapshot_count, 1)
        self.assertEqual(len(fake.action_calls), 1)
        serialized = json.dumps(report)
        for secret in (
            "ASYNC_PRIVATE_RESPONSE_MESSAGE_SENTINEL",
            "ASYNC_PRIVATE_RESPONSE_PATH_SENTINEL",
            "ASYNC_PRIVATE_RESPONSE_FILENAME_SENTINEL",
            "ASYNC_PRIVATE_RESPONSE_BYTES_SENTINEL",
        ):
            self.assertNotIn(secret, serialized)

    async def test_async_action_without_fallback_remains_not_delivered(self) -> None:
        fake = FakeBrowserMCP()
        fake.action_result = _action_evidence(message="Action was not delivered.")
        runner, transport, _ = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "async_ordinary_not_delivered", "chrome", 17,
            (
                WorkflowStep.act("first", role="textbox", label="Search", action="click"),
                WorkflowStep.act("must_not_run", role="textbox", label="Search", action="click"),
            ),
        ))

        report = (await runner.run("async_ordinary_not_delivered")).as_dict()

        self.assertEqual(report["stop_reason"], "not_delivered")
        self.assertEqual(report["steps"][0]["state"], "not_delivered")
        self.assertNotIn("fallback", report["steps"][0])
        self.assertEqual(report["steps"][1]["state"], "not_run")
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_action",
        ])

    async def test_async_invalid_or_inconsistent_fallback_evidence_fails_closed(self) -> None:
        for scenario in ("invalid_enum", "delivered_true", "unknown_true", "verified_true", "non_click"):
            with self.subTest(scenario=scenario):
                changes: dict[str, Any] = {"fallback": "computer_use_visual"}
                step_action = "fill_text" if scenario == "non_click" else "click"
                if scenario == "invalid_enum":
                    changes["fallback"] = "unsupported_fallback"
                elif scenario == "delivered_true":
                    changes["delivered"] = True
                elif scenario == "unknown_true":
                    changes["outcome_unknown"] = True
                elif scenario == "verified_true":
                    changes["verified"] = True
                else:
                    changes["action"] = step_action
                fake = FakeBrowserMCP()
                fake.action_result = _action_evidence(**changes)
                runner, transport, _ = self.make_runner(fake)
                runner.register(BrowserWorkflow(
                    f"async_invalid_fallback_{scenario}", "chrome", 17,
                    (
                        WorkflowStep.act(
                            "first", role="textbox", label="Search", action=step_action,
                            text="ASYNC_NONCLICK_TEST_INPUT_SENTINEL" if scenario == "non_click" else None,
                        ),
                        WorkflowStep.act("must_not_run", role="textbox", label="Search", action="click"),
                    ),
                ))

                report = (await runner.run(f"async_invalid_fallback_{scenario}")).as_dict()

                self.assertEqual(report["stop_reason"], "outcome_unknown")
                self.assertEqual(report["steps"][0]["state"], "outcome_unknown")
                self.assertIsNone(report["steps"][0]["delivered"])
                self.assertNotIn("fallback", report["steps"][0])
                self.assertEqual(report["steps"][1]["state"], "not_run")
                self.assertEqual([name for name, _, _ in transport.calls], [
                    "mac_browser_snapshot", "mac_browser_action",
                ])
                self.assertNotIn("ASYNC_NONCLICK_TEST_INPUT_SENTINEL", json.dumps(report))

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
        self.assertEqual(len(caught_cancellations), 1)
        self.assertIsInstance(caught_cancellations[0], asyncio.CancelledError)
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


    async def test_readback_and_wait_follow_content_cursor_without_dispatch(self) -> None:
        cursor = "bcp-" + "c" * 48
        for kind in ("wait_visible_text", "readback"):
            with self.subTest(kind=kind):
                fake = FakeBrowserMCP()
                pages = BrowserWorkflowSerializationTests._paginated_pages(cursor)
                if kind == "readback":
                    first_page = dict(pages[None])
                    first_page.pop("content_truncated")
                    pages[None] = first_page
                fake.content_pages = pages
                timeline = OperationTimeline()
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                workflow = BrowserWorkflow(
                    "async_cursor_scan", "firefox", 29,
                    (BrowserWorkflowSerializationTests._content_step(kind),),
                )
                runner.register(workflow)

                result = await runner.run("async_cursor_scan")

                self.assertEqual(result.state, "completed")
                self.assertEqual(result.steps[0].state, "observed" if kind == "wait_visible_text" else "verified")
                self.assertEqual(fake.action_calls, [])
                snapshot_calls = [arguments for name, arguments, _ in transport.calls
                                  if name == "mac_browser_snapshot"]
                self.assertEqual(len(snapshot_calls), 2)
                self.assertTrue(all(arguments["browser"] == "firefox" for arguments in snapshot_calls))
                self.assertTrue(all(arguments["tab_id"] == 29 for arguments in snapshot_calls))
                self.assertTrue(all(arguments["include_content"] is True for arguments in snapshot_calls))
                self.assertNotIn("content_cursor", snapshot_calls[0])
                self.assertEqual(snapshot_calls[1]["content_cursor"], cursor)
                BrowserWorkflowSerializationTests._assert_cursor_privacy(self, result, timeline, cursor)

    async def test_invalid_or_incomplete_content_cursor_stops_without_dispatch(self) -> None:
        cursor = "bcp-" + "d" * 48
        cases: dict[str, dict[str | None, Mapping[str, Any]]] = {
            "truncated_without_cursor": {
                None: {
                    "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                    "content_truncated": True,
                },
            },
            "malformed_cursor": {
                None: {
                    "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                    "content_truncated": True,
                    "next_content_cursor": "bcp-BAD",
                },
            },
            "malformed_truncated": {
                None: {
                    "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                    "content_truncated": "not-bool",
                },
            },
            "false_truncated_with_cursor": {
                None: {"content": [], "content_truncated": False, "next_content_cursor": cursor},
            },
            "repeated_cursor": {
                None: {"content": [], "content_truncated": True, "next_content_cursor": cursor},
                cursor: {
                    "content": [{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}],
                    "content_truncated": True,
                    "next_content_cursor": cursor,
                },
            },
        }
        page_limit: dict[str | None, Mapping[str, Any]] = {}
        cursors = [f"bcp-{index + 100:048x}" for index in range(16)]
        for page_index in range(16):
            page_key = None if page_index == 0 else cursors[page_index - 1]
            page_limit[page_key] = {
                "content": [],
                "content_truncated": True,
                "next_content_cursor": cursors[page_index],
            }
        cases["page_limit"] = page_limit

        for name, pages in cases.items():
            with self.subTest(case=name):
                fake = FakeBrowserMCP()
                fake.content_pages = pages
                timeline = OperationTimeline()
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    "async_cursor_scan", "safari", 31,
                    (BrowserWorkflowSerializationTests._content_step("readback"),),
                ))

                result = await runner.run("async_cursor_scan")

                self.assertEqual(result.stop_reason, "content_unavailable")
                self.assertEqual(result.steps[0].state, "failed")
                self.assertEqual(fake.action_calls, [])
                self.assertEqual(
                    fake.snapshot_count,
                    16 if name == "page_limit" else (2 if name == "repeated_cursor" else 1),
                )
                BrowserWorkflowSerializationTests._assert_cursor_privacy(self, result, timeline, cursor)

    async def test_page_limit_preserves_match_on_last_page(self) -> None:
        cursors = [f"bcp-{index + 300:048x}" for index in range(16)]
        pages: dict[str | None, Mapping[str, Any]] = {}
        for page_index in range(16):
            page_key = None if page_index == 0 else cursors[page_index - 1]
            pages[page_key] = {
                "content": ([{"type": "paragraph", "text": "PAGINATED_EXPECTED_SECRET"}]
                            if page_index == 15 else []),
                "content_truncated": True,
                "next_content_cursor": cursors[page_index],
            }
        fake = FakeBrowserMCP()
        fake.content_pages = pages
        timeline = OperationTimeline()
        runner, _, _ = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow("async_cursor_last_page_match", "chrome", 17,
                                        (BrowserWorkflowSerializationTests._content_step("readback"),)))

        result = await runner.run("async_cursor_last_page_match")

        self.assertEqual(result.state, "completed")
        self.assertTrue(result.steps[0].observed)
        self.assertEqual(fake.snapshot_count, 16)
        self.assertEqual(fake.action_calls, [])
        BrowserWorkflowSerializationTests._assert_cursor_privacy(self, result, timeline, cursors[-1])

    async def test_content_cursor_is_not_passed_to_mutation_or_ref(self) -> None:
        cursor = "bcp-" + "f" * 48
        fake = FakeBrowserMCP()
        fake.content_pages = BrowserWorkflowSerializationTests._paginated_pages(cursor)
        runner, transport, _ = self.make_runner(fake)
        runner.register(BrowserWorkflow(
            "async_cursor_then_action",
            "chrome",
            17,
            (
                BrowserWorkflowSerializationTests._content_step("wait_visible_text"),
                WorkflowStep.act("act", role="textbox", label="Search", action="click"),
            ),
        ))

        result = await runner.run("async_cursor_then_action")

        self.assertEqual(result.state, "completed")
        self.assertEqual(len(fake.action_calls), 1)
        self.assertNotIn("content_cursor", fake.action_calls[0])
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[-1])
        action_snapshots = [
            arguments for name, arguments, _ in transport.calls
            if name == "mac_browser_snapshot" and arguments.get("include_content") is not True
        ]
        self.assertEqual(len(action_snapshots), 1)
        self.assertNotIn("content_cursor", action_snapshots[0])

    async def test_navigation_is_one_unverified_dispatch_then_async_readback(self) -> None:
        fake = FakeBrowserMCP()
        fake.content_pages = {
            None: {
                "content": [{"type": "paragraph", "text": "AFTER_NAVIGATION_VISIBLE_SECRET"}],
                "content_truncated": False,
            },
        }
        timeline = OperationTimeline()
        runner, transport, _ = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_navigation_flow", "safari", 52,
            (
                WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),
                WorkflowStep.readback_text("readback", expected_text="AFTER_NAVIGATION_VISIBLE_SECRET"),
            ),
        ))

        result = await runner.run("async_navigation_flow")

        self.assertEqual(result.state, "completed")
        self.assertEqual([step.state for step in result.steps], ["dispatched_unverified", "verified"])
        self.assertIs(result.steps[0].verified, False)
        self.assertEqual(len(fake.navigation_calls), 1)
        self.assertEqual(fake.navigation_calls[0], {
            "browser": "safari", "tab_id": 52, "url": _NAVIGATION_URL_SECRET,
        })
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_navigate", "mac_browser_snapshot",
        ])
        self.assertTrue(transport.calls[1][1]["include_content"])
        events = tuple(timeline.replay())
        self.assertEqual([(event.call_kind, event.step_kind, event.action) for event in events], [
            ("action", "navigate", "navigate"), ("snapshot", "readback", None),
        ])
        for sentinel in (
            "NAVIGATION_PATH_SECRET", "NAVIGATION_QUERY_SECRET", "NAVIGATION_FRAGMENT_SECRET",
            "AFTER_NAVIGATION_VISIBLE_SECRET", "SYNTHETIC_NAVIGATION_RESPONSE_SECRET",
        ):
            self.assertNotIn(sentinel, timeline.to_json())
            self.assertNotIn(sentinel, json.dumps(result.as_dict(), sort_keys=True))

    async def test_navigation_refusal_unknown_and_timeout_stop_without_retry(self) -> None:
        scenarios: dict[str, tuple[dict[str, Any] | None, BaseException | None, str]] = {
            "refusal": (
                _navigation_response(delivered=False, user_action_required=True)["structuredContent"],
                None, "user_action_required",
            ),
            "unknown": (
                _navigation_response(delivered=None, outcome_unknown=True)["structuredContent"],
                None, "outcome_unknown",
            ),
            "timeout": (None, TimeoutError("ASYNC_NAVIGATION_TIMEOUT_SECRET"), "outcome_unknown"),
            "tab_mismatch": (
                _navigation_response(tab_id=18)["structuredContent"], None, "outcome_unknown",
            ),
        }
        for name, (response, error, expected_reason) in scenarios.items():
            with self.subTest(scenario=name):
                fake = FakeBrowserMCP()
                fake.navigation_result = response
                fake.raise_navigation = error
                timeline = OperationTimeline()
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"async_navigation_{name}", "chrome", 17,
                    (
                        WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),
                        WorkflowStep.locate("must_not_run", role="textbox", label="Search"),
                    ),
                ))

                result = await runner.run(f"async_navigation_{name}")

                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, expected_reason)
                self.assertEqual(len(fake.navigation_calls), 1)
                self.assertEqual([call[0] for call in transport.calls], ["mac_browser_navigate"])
                self.assertEqual(fake.snapshot_count, 0)
                event = next(timeline.replay())
                self.assertEqual(event.action, "navigate")
                if error is not None:
                    self.assertEqual(event.failure_kind, "timeout")
                else:
                    self.assertIsNone(event.failure_kind)
                self.assertNotIn("ASYNC_NAVIGATION_TIMEOUT_SECRET", timeline.to_json())
                self.assertNotIn("NAVIGATION_QUERY_SECRET", timeline.to_json())

    async def test_task_cancellation_during_navigation_propagates_and_stops(self) -> None:
        timeline = OperationTimeline()
        started = asyncio.Event()
        cancellations: list[asyncio.CancelledError] = []
        calls: list[tuple[str, dict[str, Any], float]] = []

        class PausingNavigationTransport:
            async def __call__(
                self, name: str, arguments: Mapping[str, Any], *, timeout: float
            ) -> Mapping[str, Any]:
                copied = dict(arguments)
                calls.append((name, copied, timeout))
                started.set()
                try:
                    await asyncio.Future()
                except asyncio.CancelledError as error:
                    cancellations.append(error)
                    raise

        runner = AsyncBrowserWorkflowRunner(PausingNavigationTransport(), timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_navigation_cancel", "chrome", 17,
            (
                WorkflowStep.navigate_to("navigate", _NAVIGATION_URL_SECRET),
                WorkflowStep.locate("must_not_run", role="textbox", label="Search"),
            ),
        ))
        task = asyncio.create_task(runner.run("async_navigation_cancel"))
        await asyncio.wait_for(started.wait(), timeout=1.0)
        task.cancel("ASYNC_NAVIGATION_CANCEL_SENTINEL")

        with self.assertRaises(asyncio.CancelledError) as caught:
            await task

        self.assertTrue(task.cancelled())
        self.assertEqual(len(cancellations), 1)
        self.assertIsInstance(cancellations[0], asyncio.CancelledError)
        self.assertEqual([name for name, _, _ in calls], ["mac_browser_navigate"])
        event = next(timeline.replay())
        self.assertEqual((event.step_kind, event.action, event.state, event.failure_kind),
                         ("navigate", "navigate", "transport_raised", "interrupted"))
        exported = timeline.to_json()
        self.assertNotIn("NAVIGATION_QUERY_SECRET", exported)
        self.assertNotIn("ASYNC_NAVIGATION_CANCEL_SENTINEL", exported)

    async def test_async_wait_for_locator_polls_until_unique_match_then_allows_fresh_action(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_text = "ASYNC_WAIT_LOCATOR_LABEL_SECRET"
        fake.target_appears_after_snapshot_count = 3
        timeline = OperationTimeline()
        runner, transport, clock = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_wait_for_locator_flow", "safari", 52,
            (
                WorkflowStep.wait_for_locator(
                    "wait", role="textbox", label="ASYNC_WAIT_LOCATOR_LABEL_SECRET",
                    timeout_ms=200, poll_interval_ms=25,
                ),
                WorkflowStep.act(
                    "click", role="textbox", label="ASYNC_WAIT_LOCATOR_LABEL_SECRET", action="click"
                ),
            ),
        ))

        result = await runner.run("async_wait_for_locator_flow")

        self.assertEqual(result.state, "completed")
        self.assertEqual([step.state for step in result.steps], ["observed", "dispatched_unverified"])
        self.assertEqual(result.steps[0].match_count, 1)
        self.assertEqual(clock.now, 0.05)
        self.assertEqual(fake.snapshot_count, 4)
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[-1])
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot", "mac_browser_snapshot",
            "mac_browser_snapshot", "mac_browser_action",
        ])
        events = tuple(timeline.replay())
        self.assertEqual([event.step_kind for event in events], [
            "wait_for_locator", "wait_for_locator", "wait_for_locator", "action", "action",
        ])
        exported = timeline.to_json()
        report = json.dumps(result.as_dict(), sort_keys=True)
        self.assertNotIn("ASYNC_WAIT_LOCATOR_LABEL_SECRET", exported)
        self.assertNotIn("ASYNC_WAIT_LOCATOR_LABEL_SECRET", report)

    async def test_async_wait_for_locator_stops_on_timeout_ambiguity_invalid_snapshot_and_cancel(self) -> None:
        for scenario in ("timeout", "ambiguous", "invalid_snapshot", "cancelled"):
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.target_text = "ASYNC_WAIT_LOCATOR_LABEL_SECRET"
                if scenario == "timeout":
                    fake.target_appears_after_snapshot_count = 999
                elif scenario == "ambiguous":
                    fake.duplicate_target = True
                elif scenario == "invalid_snapshot":
                    fake.truncated_snapshot = True
                else:
                    fake.target_appears_after_snapshot_count = 999
                timeline = OperationTimeline()
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"async_wait_locator_{scenario}", "firefox", 22,
                    (WorkflowStep.wait_for_locator(
                        "wait", role="textbox", label="ASYNC_WAIT_LOCATOR_LABEL_SECRET",
                        timeout_ms=50, poll_interval_ms=25,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = await runner.run(f"async_wait_locator_{scenario}", cancelled=cancelled)

                expected_reason = {
                    "timeout": "condition_timeout",
                    "ambiguous": "ambiguous",
                    "invalid_snapshot": "snapshot_unavailable",
                    "cancelled": "cancelled",
                }[scenario]
                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, {
                    "timeout": "condition_timeout",
                    "ambiguous": "ambiguous",
                    "invalid_snapshot": "failed",
                    "cancelled": "cancelled",
                }[scenario])
                self.assertEqual(fake.action_calls, [])
                self.assertNotIn("ASYNC_WAIT_LOCATOR_LABEL_SECRET", timeline.to_json())
                self.assertNotIn("ASYNC_WAIT_LOCATOR_LABEL_SECRET", json.dumps(result.as_dict()))
                self.assertTrue(all(
                    event.call_kind == "snapshot" and event.step_kind == "wait_for_locator"
                    for event in timeline.replay()
                ))
                if scenario == "timeout":
                    self.assertEqual(fake.snapshot_count, 2)
                    self.assertEqual(result.steps[0].match_count, 0)
                elif scenario in {"ambiguous", "invalid_snapshot", "cancelled"}:
                    self.assertEqual(fake.snapshot_count, 1)

    async def test_async_wait_for_locator_can_wait_until_exact_match_disappears(self) -> None:
        fake = FakeBrowserMCP()
        fake.target_text = "ASYNC_WAIT_FOR_ABSENT_LABEL_SECRET"
        fake.target_disappears_after_snapshot_count = 3
        timeline = OperationTimeline()
        runner, transport, clock = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_wait_for_absence", "safari", 52,
            (WorkflowStep.wait_for_locator(
                "wait", role="textbox", label="ASYNC_WAIT_FOR_ABSENT_LABEL_SECRET",
                timeout_ms=200, poll_interval_ms=25, present=False,
            ),),
        ))

        result = await runner.run("async_wait_for_absence")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].state, "observed")
        self.assertEqual(result.steps[0].match_count, 0)
        self.assertEqual(fake.snapshot_count, 3)
        self.assertEqual(clock.now, 0.05)
        self.assertEqual(fake.action_calls, [])
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertTrue(all(
            event.call_kind == "snapshot" and event.step_kind == "wait_for_locator"
            for event in timeline.replay()
        ))
        self.assertNotIn("ASYNC_WAIT_FOR_ABSENT_LABEL_SECRET", timeline.to_json())
        self.assertNotIn("ASYNC_WAIT_FOR_ABSENT_LABEL_SECRET", json.dumps(result.as_dict()))

    async def test_async_wait_for_locator_absence_timeout_ambiguity_invalid_snapshot_and_cancel(self) -> None:
        for scenario in ("timeout", "ambiguous", "invalid_snapshot", "cancelled"):
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.target_text = "ASYNC_WAIT_FOR_ABSENT_LABEL_SECRET"
                if scenario == "ambiguous":
                    fake.duplicate_target = True
                elif scenario == "invalid_snapshot":
                    fake.truncated_snapshot = True
                timeline = OperationTimeline()
                runner, _, _ = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"async_wait_absence_{scenario}", "firefox", 22,
                    (WorkflowStep.wait_for_locator(
                        "wait", role="textbox", label="ASYNC_WAIT_FOR_ABSENT_LABEL_SECRET",
                        timeout_ms=50, poll_interval_ms=25, present=False,
                    ),),
                ))
                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None

                result = await runner.run(f"async_wait_absence_{scenario}", cancelled=cancelled)

                expected_reason = {
                    "timeout": "condition_timeout",
                    "ambiguous": "ambiguous",
                    "invalid_snapshot": "snapshot_unavailable",
                    "cancelled": "cancelled",
                }[scenario]
                self.assertEqual(result.stop_reason, expected_reason)
                self.assertEqual(result.steps[0].state, {
                    "timeout": "condition_timeout",
                    "ambiguous": "ambiguous",
                    "invalid_snapshot": "failed",
                    "cancelled": "cancelled",
                }[scenario])
                self.assertEqual(fake.action_calls, [])
                self.assertNotIn("ASYNC_WAIT_FOR_ABSENT_LABEL_SECRET", timeline.to_json())
                self.assertNotIn("ASYNC_WAIT_FOR_ABSENT_LABEL_SECRET", json.dumps(result.as_dict()))
                self.assertTrue(all(
                    event.call_kind == "snapshot" and event.step_kind == "wait_for_locator"
                    for event in timeline.replay()
                ))
                if scenario == "timeout":
                    self.assertEqual(fake.snapshot_count, 2)
                    self.assertEqual(result.steps[0].match_count, 1)
                else:
                    self.assertEqual(fake.snapshot_count, 1)


    async def test_async_wait_for_snapshot_change_ignores_refs_and_requires_stability(self) -> None:
        fake = FakeBrowserMCP()
        fake.snapshot_items_sequence = [
            [{"role": "status", "text": "ASYNC_SNAPSHOT_BASELINE_SECRET", "tag": "div"}],
            [{"role": "status", "text": "ASYNC_SNAPSHOT_CHANGED_SECRET", "tag": "div"}],
            [{"role": "status", "text": "ASYNC_SNAPSHOT_CHANGED_SECRET", "tag": "div"}],
            [{"role": "button", "text": "ASYNC_SNAPSHOT_ACTION_LABEL_SECRET", "tag": "button"}],
        ]
        timeline = OperationTimeline()
        runner, transport, clock = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_snapshot_change", "safari", 52,
            (
                WorkflowStep.wait_for_snapshot_change("wait", timeout_ms=1_000, poll_interval_ms=25),
                WorkflowStep.act(
                    "click", role="button", label="ASYNC_SNAPSHOT_ACTION_LABEL_SECRET", action="click"
                ),
            ),
        ))

        result = await runner.run("async_snapshot_change")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].as_dict(), {
            "step_id": "wait", "state": "observed", "observed": True, "observation_count": 3,
        })
        self.assertEqual(clock.now, 0.05)
        self.assertEqual(fake.snapshot_count, 4)
        self.assertEqual(len(fake.action_calls), 1)
        self.assertEqual(fake.action_calls[0]["ref"], fake.snapshot_refs[-1])
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot", "mac_browser_snapshot",
            "mac_browser_snapshot", "mac_browser_action",
        ])
        self.assertTrue(all(
            args == {"browser": "safari", "tab_id": 52, "max_items": 100}
            for name, args, _ in transport.calls[:3]
        ))
        result_and_timeline = json.dumps(result.as_dict(), sort_keys=True) + timeline.to_json()
        for secret in (
            "ASYNC_SNAPSHOT_BASELINE_SECRET", "ASYNC_SNAPSHOT_CHANGED_SECRET",
            "ASYNC_SNAPSHOT_ACTION_LABEL_SECRET", fake.snapshot_refs[0],
        ):
            self.assertNotIn(secret, result_and_timeline)
        self.assertEqual([event.step_kind for event in timeline.replay()], [
            "wait_for_snapshot_change", "wait_for_snapshot_change", "wait_for_snapshot_change",
            "action", "action",
        ])

    async def test_async_wait_for_snapshot_change_include_diff_is_safe_and_timeline_private(self) -> None:
        unchanged = {"role": "status", "text": "ASYNC_DIFF_UNCHANGED_SECRET", "tag": "div"}
        removed = {
            "role": "button", "text": "ASYNC_DIFF_REMOVED_SECRET", "tag": "button", "disabled": True,
        }
        added = {
            "role": "checkbox", "text": "ASYNC_DIFF_ADDED_SECRET", "tag": "input",
            "type": "checkbox", "disabled": False, "checked": True,
        }
        fake = FakeBrowserMCP()
        fake.snapshot_items_sequence = [
            [unchanged, removed], [unchanged, added], [unchanged, added],
        ]
        fake.page_url = "https://ASYNC_DIFF_URL_SECRET.invalid/path"
        fake.page_title = "ASYNC_DIFF_TITLE_SECRET"
        fake.extra_snapshot_evidence["message"] = "ASYNC_DIFF_HASH_SECRET"
        timeline = OperationTimeline()
        runner, transport, clock = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_snapshot_diff", "firefox", 52,
            (WorkflowStep.wait_for_snapshot_change(
                "wait", timeout_ms=1_000, poll_interval_ms=25, include_diff=True,
            ),),
        ))

        result = await runner.run("async_snapshot_diff")

        expected_diff = {
            "added": [{
                "role": "checkbox", "text": "ASYNC_DIFF_ADDED_SECRET", "tag": "input",
                "type": "checkbox", "disabled": False, "checked": True,
            }],
            "removed": [{
                "role": "button", "text": "ASYNC_DIFF_REMOVED_SECRET", "tag": "button", "disabled": True,
            }],
        }
        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].as_dict(), {
            "step_id": "wait", "state": "observed", "observed": True,
            "observation_count": 3, "snapshot_diff": expected_diff,
        })
        self.assertEqual(fake.snapshot_count, 3)
        self.assertEqual(len(fake.action_calls), 0)
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertEqual(clock.now, 0.05)
        for group in expected_diff.values():
            for item in group:
                self.assertLessEqual(set(item), {
                    "role", "text", "tag", "type", "disabled", "checked", "file_selected",
                })
                self.assertNotIn("ref", item)
        result_json = json.dumps(result.as_dict(), sort_keys=True)
        timeline_json = timeline.to_json()
        self.assertTrue({"browser", "tab_id", "url", "title", "hash"}.isdisjoint(result.as_dict()))
        for event in timeline.replay():
            self.assertTrue({
                "browser", "tab_id", "url", "title", "hash", "ref", "snapshot_diff",
            }.isdisjoint(event.as_dict()))
        self.assertIn("ASYNC_DIFF_ADDED_SECRET", result_json)
        self.assertIn("ASYNC_DIFF_REMOVED_SECRET", result_json)
        for secret in (
            "ASYNC_DIFF_UNCHANGED_SECRET", "ASYNC_DIFF_URL_SECRET", "ASYNC_DIFF_TITLE_SECRET",
            "ASYNC_DIFF_HASH_SECRET",
            *fake.snapshot_refs,
        ):
            self.assertNotIn(secret, result_json)
            self.assertNotIn(secret, timeline_json)
        self.assertNotIn("snapshot_diff", timeline_json)
        self.assertNotIn("ASYNC_DIFF_ADDED_SECRET", timeline_json)
        self.assertNotIn("ASYNC_DIFF_REMOVED_SECRET", timeline_json)

    async def test_async_wait_for_snapshot_change_detects_file_selection_state_transition(self) -> None:
        control = {
            "role": "button", "text": "Upload a file", "tag": "input", "type": "file",
            "disabled": False,
        }
        fake = FakeBrowserMCP()
        fake.snapshot_items_sequence = [
            [{**control, "file_selected": True}],
            [{**control, "file_selected": False}],
            [{**control, "file_selected": False}],
        ]
        fake.page_url = "https://ASYNC_FILE_SELECTION_URL_SECRET.invalid/form"
        fake.page_title = "ASYNC_FILE_SELECTION_TITLE_SECRET"
        fake.extra_snapshot_evidence["message"] = "ASYNC_FILE_SELECTION_MESSAGE_SECRET"
        timeline = OperationTimeline()
        runner, transport, clock = self.make_runner(fake, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_file_selection", "firefox", 52,
            (WorkflowStep.wait_for_snapshot_change(
                "wait", timeout_ms=1_000, poll_interval_ms=25, include_diff=True,
            ),),
        ))

        result = await runner.run("async_file_selection")

        self.assertEqual(result.state, "completed")
        self.assertEqual(result.steps[0].as_dict(), {
            "step_id": "wait", "state": "observed", "observed": True,
            "observation_count": 3,
            "snapshot_diff": {
                "added": [{**control, "file_selected": False}],
                "removed": [{**control, "file_selected": True}],
            },
        })
        self.assertEqual(fake.snapshot_count, 3)
        self.assertEqual(len(fake.action_calls), 0)
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertEqual(clock.now, 0.05)
        result_json = json.dumps(result.as_dict(), sort_keys=True)
        timeline_json = timeline.to_json()
        for secret in (
            "ASYNC_FILE_SELECTION_URL_SECRET", "ASYNC_FILE_SELECTION_TITLE_SECRET",
            "ASYNC_FILE_SELECTION_MESSAGE_SECRET", *fake.snapshot_refs,
        ):
            self.assertNotIn(secret, result_json)
            self.assertNotIn(secret, timeline_json)
        self.assertNotIn("file_selected", timeline_json)

    async def test_async_wait_for_snapshot_change_omits_diff_for_ref_only_and_order_only_changes(self) -> None:
        first = {"role": "button", "text": "ASYNC_ORDER_FIRST_SECRET", "tag": "button"}
        second = {"role": "status", "text": "ASYNC_ORDER_SECOND_SECRET", "tag": "div"}
        for scenario, sequence, expected_state, expected_count in (
            ("ref_only", [[first, second]], "condition_timeout", 2),
            ("order_only", [[first, second], [second, first]], "observed", 3),
        ):
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                fake.snapshot_items_sequence = sequence
                timeline = OperationTimeline()
                runner, _, _ = self.make_runner(fake, timeline=timeline)
                runner.register(BrowserWorkflow(
                    f"async_snapshot_no_diff_{scenario}", "chrome", 53,
                    (WorkflowStep.wait_for_snapshot_change(
                        "wait", timeout_ms=50 if scenario == "ref_only" else 1_000,
                        poll_interval_ms=25, include_diff=True,
                    ),),
                ))

                result = await runner.run(f"async_snapshot_no_diff_{scenario}")

                self.assertEqual(result.steps[0].state, expected_state)
                self.assertEqual(result.steps[0].observation_count, expected_count)
                self.assertNotIn("snapshot_diff", result.steps[0].as_dict())
                self.assertNotIn("ASYNC_ORDER_FIRST_SECRET", timeline.to_json())
                self.assertNotIn("ASYNC_ORDER_SECOND_SECRET", timeline.to_json())

    async def test_async_wait_for_snapshot_change_fails_closed_and_propagates_task_cancellation(self) -> None:
        for scenario in (
            "cycle", "timeout", "truncated", "malformed", "schema", "transport_error",
            "helper_shape", "file_selected_type", "file_selected_non_file", "cancelled", "limit",
        ):
            with self.subTest(scenario=scenario):
                fake = FakeBrowserMCP()
                baseline = [{"role": "status", "text": "ASYNC_SNAPSHOT_A_SECRET", "tag": "div"}]
                changed = [{"role": "status", "text": "ASYNC_SNAPSHOT_B_SECRET", "tag": "div"}]
                fake.snapshot_items_sequence = [baseline, changed]
                if scenario == "cycle":
                    fake.snapshot_items_sequence.append(baseline)
                elif scenario == "timeout" or scenario == "limit":
                    fake.snapshot_items_sequence = [baseline]
                elif scenario == "truncated":
                    fake.truncated_snapshot = True
                elif scenario == "malformed":
                    fake.extra_snapshot_evidence["items"] = [
                        {"role": "status", "text": "ASYNC_SNAPSHOT_MALFORMED_SECRET", "tag": "div",
                         "disabled": 1, "ref": "mc-0000000000000000"}
                    ]
                elif scenario == "schema":
                    fake.extra_snapshot_evidence["busy"] = "false"
                elif scenario == "transport_error":
                    fake.raise_snapshot_at_count = 2
                elif scenario == "helper_shape":
                    fake.omit_snapshot_title = True
                elif scenario == "file_selected_type":
                    fake.extra_snapshot_evidence["items"] = [{
                        "role": "button", "text": "ASYNC_FILE_SELECTION_SCHEMA_SECRET", "tag": "input",
                        "type": "file", "file_selected": 1, "ref": "mc-0000000000000000",
                    }]
                elif scenario == "file_selected_non_file":
                    fake.extra_snapshot_evidence["items"] = [{
                        "role": "textbox", "text": "ASYNC_FILE_SELECTION_SCHEMA_SECRET", "tag": "input",
                        "type": "text", "file_selected": False, "ref": "mc-0000000000000000",
                    }]
                timeline = OperationTimeline()
                runner, transport, _ = self.make_runner(fake, timeline=timeline)
                timeout_ms = 50 if scenario == "timeout" else 30_000
                runner.register(BrowserWorkflow(
                    f"async_snapshot_stop_{scenario}", "firefox", 33,
                    (WorkflowStep.wait_for_snapshot_change(
                        "wait", timeout_ms=timeout_ms, poll_interval_ms=25, include_diff=True,
                    ),),
                ))

                cancelled = (lambda: fake.snapshot_count >= 1) if scenario == "cancelled" else None
                result = await runner.run(f"async_snapshot_stop_{scenario}", cancelled=cancelled)

                expected = {
                    "cycle": ("state_cycle", 3, 3),
                    "timeout": ("condition_timeout", 2, 2),
                    "truncated": ("snapshot_unavailable", 1, 0),
                    "malformed": ("snapshot_unavailable", 1, 0),
                    "schema": ("snapshot_unavailable", 1, 0),
                    "transport_error": ("transport_error", 2, 1),
                    "helper_shape": ("snapshot_unavailable", 3, 3),
                    "file_selected_type": ("snapshot_unavailable", 1, 0),
                    "file_selected_non_file": ("snapshot_unavailable", 1, 0),
                    "cancelled": ("cancelled", 1, 0),
                    "limit": ("observation_limit", _MAX_SNAPSHOT_CHANGE_OBSERVATIONS,
                              _MAX_SNAPSHOT_CHANGE_OBSERVATIONS),
                }[scenario]
                self.assertEqual((result.stop_reason, fake.snapshot_count), expected[:2])
                self.assertEqual(result.steps[0].observation_count or 0, expected[2])
                self.assertNotIn("snapshot_diff", result.steps[0].as_dict())
                self.assertEqual(fake.action_calls, [])
                self.assertTrue(all(event.step_kind == "wait_for_snapshot_change" for event in timeline.replay()))
                safe_output = timeline.to_json() + json.dumps(result.as_dict(), sort_keys=True)
                for secret in (
                    "ASYNC_SNAPSHOT_A_SECRET", "ASYNC_SNAPSHOT_B_SECRET", "ASYNC_SNAPSHOT_MALFORMED_SECRET",
                    "SYNTHETIC_SNAPSHOT_TRANSPORT_ERROR",
                ):
                    self.assertNotIn(secret, safe_output)
                self.assertEqual(len(transport.calls), fake.snapshot_count)

        started = asyncio.Event()
        calls: list[str] = []
        timeline = OperationTimeline()

        async def blocking_snapshot(name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
            calls.append(name)
            started.set()
            await asyncio.Future()

        runner = AsyncBrowserWorkflowRunner(blocking_snapshot, timeline=timeline)
        runner.register(BrowserWorkflow(
            "async_snapshot_cancel", "chrome", 17,
            (WorkflowStep.wait_for_snapshot_change("wait", include_diff=True), WorkflowStep.act(
                "must_not_run", role="button", label="Cancel", action="click",
            )),
        ))
        task = asyncio.create_task(runner.run("async_snapshot_cancel"))
        await asyncio.wait_for(started.wait(), timeout=1.0)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertEqual(calls, ["mac_browser_snapshot"])
        event = next(timeline.replay())
        self.assertEqual((event.step_kind, event.call_kind, event.state, event.failure_kind),
                         ("wait_for_snapshot_change", "snapshot", "transport_raised", "interrupted"))


class AsyncBrowserVisibleContentReaderTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_reader_returns_only_complete_text_blocks(self) -> None:
        cursor = "bcp-" + "4" * 48
        fake = FakeBrowserMCP()
        fake.content_pages = _visible_reader_pages(cursor)
        fake.omit_snapshot_busy = True
        fake.page_url = "ASYNC_READER_URL_SECRET"
        fake.page_title = "ASYNC_READER_TITLE_SECRET"
        fake.ref_value = "mc-ASYNC_READER_REF_SECRET"
        transport = AsyncFakeBrowserMCP(fake)
        reader = AsyncBrowserVisibleContentReader(transport)
        timeline = OperationTimeline()

        blocks = await reader.read("firefox", 29)

        self.assertEqual(
            [(block.type, block.text) for block in blocks],
            [
                ("heading", "READER_FIRST_TEXT_SECRET"),
                ("paragraph", "READER_SECOND_TEXT_SECRET"),
            ],
        )
        self.assertFalse(hasattr(reader, "_timeline"))
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertTrue(all(args["include_content"] is True for _, args, _ in transport.calls))
        self.assertTrue(all(args["browser"] == "firefox" and args["tab_id"] == 29
                            for _, args, _ in transport.calls))
        self.assertNotIn("content_cursor", transport.calls[0][1])
        self.assertEqual(transport.calls[1][1]["content_cursor"], cursor)
        output = json.dumps([{"type": block.type, "text": block.text} for block in blocks])
        for private in ("ASYNC_READER_URL_SECRET", "ASYNC_READER_TITLE_SECRET",
                        "ASYNC_READER_REF_SECRET", cursor, "29"):
            self.assertNotIn(private, output)
        self.assertEqual(len(timeline), 0)

    async def test_async_reader_fails_closed_without_partial_content(self) -> None:
        cursor = "bcp-" + "5" * 48
        bad_cases: dict[str, tuple[dict[str | None, Mapping[str, Any]], str]] = {
            "bad_content_schema": (
                {None: {"content": [{"type": "image", "text": "PARTIAL_ASYNC_SECRET"}]}},
                "content_schema_error",
            ),
            "malformed_cursor": (
                {None: {"content": [{"type": "paragraph", "text": "PARTIAL_ASYNC_SECRET"}],
                        "content_truncated": True, "next_content_cursor": "bad-cursor"}},
                "content_unavailable",
            ),
            "repeated_cursor": (
                {
                    None: {"content": [], "content_truncated": True, "next_content_cursor": cursor},
                    cursor: {"content": [{"type": "paragraph", "text": "PARTIAL_ASYNC_SECRET"}],
                             "content_truncated": True, "next_content_cursor": cursor},
                },
                "content_unavailable",
            ),
        }
        page_limit: dict[str | None, Mapping[str, Any]] = {}
        cursors = [f"bcp-{index + 600:048x}" for index in range(MAX_VISIBLE_CONTENT_PAGES)]
        for page_index in range(MAX_VISIBLE_CONTENT_PAGES):
            page_key = None if page_index == 0 else cursors[page_index - 1]
            page_limit[page_key] = {
                "content": [{"type": "paragraph", "text": "PARTIAL_ASYNC_SECRET"}],
                "content_truncated": True,
                "next_content_cursor": cursors[page_index],
            }
        bad_cases["page_limit"] = (page_limit, "content_unavailable")

        for case, (pages, reason) in bad_cases.items():
            with self.subTest(case=case):
                fake = FakeBrowserMCP()
                fake.content_pages = pages
                transport = AsyncFakeBrowserMCP(fake)
                with self.assertRaises(VisibleContentReadError) as caught:
                    await AsyncBrowserVisibleContentReader(transport).read("chrome", 17)
                self.assertEqual(caught.exception.reason, reason)
                self.assertNotIn("PARTIAL_ASYNC_SECRET", str(caught.exception))
                self.assertEqual(fake.action_calls, [])
                self.assertEqual(
                    fake.snapshot_count,
                    MAX_VISIBLE_CONTENT_PAGES if case == "page_limit" else
                    (2 if case == "repeated_cursor" else 1),
                )

        fake = FakeBrowserMCP()
        fake.snapshot_browser = "safari"
        with self.assertRaises(VisibleContentReadError) as identity_error:
            await AsyncBrowserVisibleContentReader(AsyncFakeBrowserMCP(fake)).read("chrome", 17)
        self.assertEqual(identity_error.exception.reason, "snapshot_unavailable")

        fake = FakeBrowserMCP()
        fake.content_pages = {
            None: {
                "content": [{"type": "paragraph", "text": "PARTIAL_ASYNC_BUSY_SECRET"}],
                "content_truncated": False,
            },
        }
        fake.extra_snapshot_evidence["busy"] = "not-a-bool"
        with self.assertRaises(VisibleContentReadError) as busy_error:
            await AsyncBrowserVisibleContentReader(AsyncFakeBrowserMCP(fake)).read("chrome", 17)
        self.assertEqual(busy_error.exception.reason, "snapshot_unavailable")
        self.assertNotIn("PARTIAL_ASYNC_BUSY_SECRET", str(busy_error.exception))

        fake = FakeBrowserMCP()
        fake.error_next_snapshot = True
        with self.assertRaises(VisibleContentReadError) as mcp_error:
            await AsyncBrowserVisibleContentReader(AsyncFakeBrowserMCP(fake)).read("chrome", 17)
        self.assertEqual(mcp_error.exception.reason, "mcp_error")
        self.assertNotIn("SYNTHETIC_MCP_ERROR", str(mcp_error.exception))

    async def test_async_reader_total_limit_timeout_and_callback_cancellation(self) -> None:
        cursor = "bcp-" + "6" * 48
        fake = FakeBrowserMCP()
        fake.content_pages = {
            None: {"content": [{"type": "paragraph", "text": "123456"}],
                   "content_truncated": True, "next_content_cursor": cursor},
            cursor: {"content": [{"type": "paragraph", "text": "78901"}],
                     "content_truncated": False},
        }
        with self.assertRaises(VisibleContentReadError) as limit_error:
            await AsyncBrowserVisibleContentReader(
                AsyncFakeBrowserMCP(fake), max_total_text_chars=10
            ).read("chrome", 17)
        self.assertEqual(limit_error.exception.reason, "text_limit_exceeded")
        self.assertNotIn("123456", str(limit_error.exception))

        async def timed_out_transport(
            name: str, arguments: Mapping[str, Any], *, timeout: float
        ) -> Any:
            raise TimeoutError("ASYNC_READER_TIMEOUT_SECRET")

        with self.assertRaises(VisibleContentReadError) as timeout_error:
            await AsyncBrowserVisibleContentReader(timed_out_transport).read("chrome", 17)
        self.assertEqual(timeout_error.exception.reason, "timeout")
        self.assertNotIn("ASYNC_READER_TIMEOUT_SECRET", str(timeout_error.exception))

        fake = FakeBrowserMCP()
        fake.content_pages = _visible_reader_pages(cursor)
        checks = 0

        def cancel_after_first_page() -> bool:
            nonlocal checks
            checks += 1
            return checks >= 3

        with self.assertRaises(VisibleContentReadError) as cancelled_error:
            await AsyncBrowserVisibleContentReader(AsyncFakeBrowserMCP(fake)).read(
                "chrome", 17, cancelled=cancel_after_first_page
            )
        self.assertEqual(cancelled_error.exception.reason, "cancelled")
        self.assertEqual(fake.snapshot_count, 1)

    async def test_task_cancellation_propagates_without_returning_partial_content(self) -> None:
        cursor = "bcp-" + "7" * 48
        fake = FakeBrowserMCP()
        fake.content_pages = _visible_reader_pages(cursor)
        started_continuation = asyncio.Event()

        class PausingTransport:
            def __init__(self) -> None:
                self.calls: list[tuple[str, dict[str, Any], float]] = []

            async def __call__(
                self, name: str, arguments: Mapping[str, Any], *, timeout: float
            ) -> Mapping[str, Any]:
                copied = dict(arguments)
                self.calls.append((name, copied, timeout))
                if len(self.calls) == 2:
                    started_continuation.set()
                    await asyncio.Event().wait()
                return fake(name, copied, timeout=timeout)

        transport = PausingTransport()
        reader = AsyncBrowserVisibleContentReader(transport)
        task = asyncio.create_task(reader.read("chrome", 17))
        await started_continuation.wait()
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertEqual([name for name, _, _ in transport.calls], [
            "mac_browser_snapshot", "mac_browser_snapshot",
        ])
        self.assertEqual(fake.action_calls, [])


if __name__ == "__main__":
    unittest.main()
