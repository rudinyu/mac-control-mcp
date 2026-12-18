"""Fake-only contracts for the caller-owned native AX search workflow."""

from __future__ import annotations

import asyncio
import json
import sys
import unittest
from collections.abc import Mapping
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_native_app_workflow import (
    ACTION_TOOL,
    FIND_TOOL,
    VISUAL_FALLBACK,
    VISUAL_FALLBACK_GUIDANCE,
    WAIT_TOOL,
    NativeSearchWorkflowInputError,
    run_native_search_field_workflow,
    run_native_search_field_workflow_async,
)


APP = "SYNTHETIC_APP_SENTINEL"
LABEL = "SYNTHETIC_LABEL_SENTINEL"
QUERY = "SYNTHETIC_QUERY_SENTINEL"
READBACK = "SYNTHETIC_READBACK_SENTINEL"
ROLE = "AXTextField"
_MISSING = object()


def success_reply(data: dict[str, Any]) -> dict[str, Any]:
    return {
        "content": [{"type": "text", "text": json.dumps(data, separators=(",", ":"))}],
        "structuredContent": data,
    }


def refresh_content(response: dict[str, Any]) -> None:
    response["content"] = [{
        "type": "text",
        "text": json.dumps(response["structuredContent"], separators=(",", ":")),
    }]


def element(*, snapshot: str = "fresh01", value: str = "", actions: list[str] | None = None,
            title: str = LABEL, role: str = ROLE, ref: str | None = None) -> dict[str, Any]:
    return {
        "role": role,
        "title": title,
        "description": "",
        "value": value,
        "ref": ref or f"{snapshot}.1",
        "actions": list(actions if actions is not None else ["set_value"]),
    }


def find_reply(
    matches: list[Mapping[str, Any]] | None = None,
    *,
    app: str = APP,
    snapshot: str | None = "fresh01",
    complete: bool = True,
    stopped_by: str | None = None,
    app_version: Any = _MISSING,
) -> dict[str, Any]:
    data = {
        "app": app,
        "snapshot": snapshot,
        "matches": list(matches if matches is not None else [element(snapshot=snapshot or "fresh01")]),
        "complete": complete,
        "stopped_by": stopped_by,
    }
    if app_version is not _MISSING:
        data["app_version"] = app_version
    return success_reply(data)


def action_reply() -> dict[str, Any]:
    return success_reply({
        "delivered": True,
        "verified": True,
        "checked": "AXValue",
        "opened": [],
        "closed": [],
        "foreground_app_before": "Other Synthetic App",
        "foreground_app_after": "Other Synthetic App",
        "foreground_changed": False,
        "message": "SYNTHETIC_MESSAGE_SENTINEL",
    })


def wait_reply(*, snapshot: str = "wait001") -> dict[str, Any]:
    return success_reply({
        "app": APP,
        "state": "present",
        "waited_seconds": 0.1,
        "snapshot": snapshot,
        "matches": [element(snapshot=snapshot, value=QUERY)],
    })


def tool_error(
    code: str,
    delivered: bool | str = False,
    *,
    message: str = "SYNTHETIC_ERROR_MESSAGE_SENTINEL",
) -> dict[str, Any]:
    return {
        "isError": True,
        "content": [{
            "type": "text",
            "text": json.dumps({"error": {
                "code": code,
                "delivered": delivered,
                "retry": "check" if code == "OUTCOME_UNKNOWN" else "fix",
                "message": message,
            }}, separators=(",", ":")),
        }],
    }


class FakeTransport:
    def __init__(self, responses: list[Any]):
        self.responses = list(responses)
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        if not isinstance(response, Mapping):
            raise AssertionError("fake response must be a mapping")
        return response


class FakeAsyncTransport:
    def __init__(self, responses: list[Any]):
        self.responses = list(responses)
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        if not isinstance(response, Mapping):
            raise AssertionError("fake response must be a mapping")
        return response


def run(transport: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "role": ROLE,
        "label": LABEL,
        "value": QUERY,
        "wait_timeout_seconds": 2.0,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return run_native_search_field_workflow(transport, **arguments)


async def run_async(transport: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "role": ROLE,
        "label": LABEL,
        "value": QUERY,
        "wait_timeout_seconds": 2.0,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return await run_native_search_field_workflow_async(transport, **arguments)


class NativeSearchFieldWorkflowTests(unittest.TestCase):
    def test_sync_success_has_exact_order_fresh_refs_and_private_result(self) -> None:
        transport = FakeTransport([
            find_reply([element(snapshot="before1", value="old")], snapshot="before1"),
            action_reply(),
            wait_reply(),
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, WAIT_TOOL, FIND_TOOL])
        self.assertEqual(transport.calls[0][1], {
            "app": APP, "role": ROLE, "text": LABEL, "exact": True, "limit": 50,
        })
        self.assertEqual(transport.calls[1][1], {
            "app": APP, "ref": "before1.1", "action": "set_value", "value": QUERY, "background": True,
        })
        self.assertEqual(transport.calls[2][1], {
            "app": APP, "role": ROLE, "text": QUERY, "exact": True,
            "state": "present", "timeout_seconds": 2.0,
        })
        self.assertEqual(transport.calls[3][1]["text"], LABEL)
        self.assertTrue(result.verified)
        self.assertTrue(result.wait_completed)
        self.assertEqual(result.status, "verified")
        self.assertEqual(transport.responses, [])
        rendered = json.dumps(result.as_dict(), ensure_ascii=False)
        for sensitive in (APP, LABEL, QUERY, READBACK, "SYNTHETIC_MESSAGE_SENTINEL"):
            self.assertNotIn(sensitive, rendered)

    def test_zero_complete_matches_hands_off_without_mutation(self) -> None:
        transport = FakeTransport([find_reply([], snapshot=None)])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL])
        self.assertEqual(result.status, "visual_handoff")
        self.assertEqual(result.fallback, VISUAL_FALLBACK)
        self.assertEqual(result.fallback_guidance, VISUAL_FALLBACK_GUIDANCE)
        self.assertFalse(result.action_attempted)

    def test_expected_app_version_must_match_before_any_ax_mutation(self) -> None:
        for app_version in ("9.9.9", None, _MISSING):
            with self.subTest(app_version="missing" if app_version is _MISSING else app_version):
                response_arguments: dict[str, Any] = {
                    "matches": [element(snapshot="before1", value="old")],
                    "snapshot": "before1",
                }
                if app_version is not _MISSING:
                    response_arguments["app_version"] = app_version
                transport = FakeTransport([find_reply(**response_arguments)])

                result = run(transport, expected_app_version="1.2.3")

                self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL])
                self.assertEqual(result.status, "visual_handoff")
                self.assertEqual(result.fallback, VISUAL_FALLBACK)
                self.assertFalse(result.action_attempted)

    def test_expected_app_version_match_and_legacy_response_without_expectation(self) -> None:
        versioned = FakeTransport([
            find_reply([element(snapshot="before1", value="old")], snapshot="before1", app_version="1.2.3"),
            action_reply(),
            wait_reply(),
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01", app_version="1.2.3"),
        ])

        matched = run(versioned, expected_app_version="1.2.3")

        self.assertEqual(matched.status, "verified")
        self.assertEqual([call[0] for call in versioned.calls], [FIND_TOOL, ACTION_TOOL, WAIT_TOOL, FIND_TOOL])

        legacy = FakeTransport([
            find_reply([element(snapshot="before1", value="old")], snapshot="before1"),
            action_reply(),
            wait_reply(),
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])
        self.assertEqual(run(legacy).status, "verified")

        malformed_legacy = FakeTransport([find_reply(
            [element(snapshot="before1", value="old")], snapshot="before1", app_version={"bad": True},
        )])
        self.assertEqual(run(malformed_legacy).status, "failed")
        self.assertEqual([call[0] for call in malformed_legacy.calls], [FIND_TOOL])

    def test_incomplete_or_malformed_find_does_not_handoff_for_version_mismatch(self) -> None:
        incomplete = find_reply(
            [element(snapshot="before1", value="old")], snapshot="before1",
            complete=False, stopped_by="match_limit", app_version="9.9.9",
        )
        malformed = find_reply(
            [element(snapshot="before1", role="AXTextArea")], snapshot="before1", app_version="9.9.9",
        )
        malformed_version = find_reply(
            [element(snapshot="before1", value="old")], snapshot="before1", app_version={"version": "1.2.3"},
        )
        empty_version = find_reply(
            [element(snapshot="before1", value="old")], snapshot="before1", app_version="",
        )
        for response in (incomplete, malformed, malformed_version, empty_version):
            with self.subTest(response=response["structuredContent"].get("stopped_by")):
                transport = FakeTransport([response])

                result = run(transport, expected_app_version="1.2.3")

                self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL])
                self.assertEqual(result.status, "failed")
                self.assertIsNone(result.fallback)
                self.assertFalse(result.action_attempted)

    def test_expected_app_version_validation_is_bounded_and_pre_dispatch(self) -> None:
        for invalid in ("", " 1.2.3", "1.2.3\n", "x" * 129, "é" * 65, "\ud800", 123, True):
            with self.subTest(invalid=type(invalid).__name__):
                transport = FakeTransport([])
                with self.assertRaises(NativeSearchWorkflowInputError):
                    run(transport, expected_app_version=invalid)
                self.assertEqual(transport.calls, [])

    def test_only_structural_preflight_unsupported_gets_handoff(self) -> None:
        transport = FakeTransport([
            find_reply([element(snapshot="before1", actions=["press"])], snapshot="before1"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL])
        self.assertEqual(result.fallback, VISUAL_FALLBACK)
        self.assertFalse(result.action_attempted)

        secure_or_unreadable = FakeTransport([find_reply([
            {key: value for key, value in element(snapshot="before1", actions=["press"]).items()
             if key != "value"},
        ], snapshot="before1")])
        denied = run(secure_or_unreadable)
        self.assertEqual(denied.status, "failed")
        self.assertIsNone(denied.fallback)
        self.assertEqual([call[0] for call in secure_or_unreadable.calls], [FIND_TOOL])

    def test_action_reported_zero_delivery_unsupported_gets_fixed_handoff(self) -> None:
        transport = FakeTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer set_value now; no action was sent.",
            ),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL])
        self.assertEqual(result.status, "visual_handoff")
        self.assertEqual(result.fallback, VISUAL_FALLBACK)

    def test_nonstructural_unsupported_does_not_get_visual_handoff(self) -> None:
        transport = FakeTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            tool_error("ACTION_UNSUPPORTED", delivered=False,
                       message="set_value is refused for password fields; no value was changed."),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL])
        self.assertEqual(result.status, "failed")
        self.assertIsNone(result.fallback)

    def test_foreground_change_stops_after_read_only_observation(self) -> None:
        for foreground_changed in (True, None):
            with self.subTest(foreground_changed=foreground_changed):
                changed = action_reply()
                changed["structuredContent"]["foreground_changed"] = foreground_changed
                refresh_content(changed)
                transport = FakeTransport([
                    find_reply([element(snapshot="before1")], snapshot="before1"),
                    changed,
                    find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
                ])

                result = run(transport)

                self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, FIND_TOOL])
                self.assertEqual(result.status, "failed")
                self.assertTrue(result.observed)
                self.assertFalse(result.wait_completed)

    def test_unexpected_surface_stops_after_read_only_observation(self) -> None:
        opened = action_reply()
        opened["structuredContent"]["opened"] = [{"kind": "sheet", "role": "AXSheet"}]
        refresh_content(opened)
        transport = FakeTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            opened,
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "failed")
        self.assertFalse(result.wait_completed)
        self.assertTrue(result.observed)

    def test_multiple_matches_incomplete_and_bad_identity_fail_closed(self) -> None:
        scenarios = [
            (find_reply([
                element(snapshot="before1", ref="before1.1"),
                element(snapshot="before1", ref="before1.2"),
            ], snapshot="before1"), "ambiguous"),
            (find_reply([element(snapshot="before1")], snapshot="before1", complete=False,
                        stopped_by="match_limit"), "incomplete"),
            (find_reply([element(snapshot="before1")], snapshot="before1", app="OTHER_APP"), "identity"),
            (find_reply([element(snapshot="before1", role="AXTextArea")], snapshot="before1"), "role"),
            (find_reply([element(snapshot="before1", ref="other.1")], snapshot="before1"), "ref"),
        ]
        for reply, _label in scenarios:
            with self.subTest(label=_label):
                transport = FakeTransport([reply])
                result = run(transport)
                self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL])
                self.assertEqual(result.status, "failed")
                self.assertIsNone(result.fallback)
                self.assertFalse(result.action_attempted)

    def test_unknown_action_only_observes_once_and_never_resends(self) -> None:
        transport = FakeTransport([
            find_reply([element(snapshot="before1", value="old")], snapshot="before1"),
            tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "outcome_unknown")
        self.assertTrue(result.action_attempted)
        self.assertTrue(result.observed)
        self.assertTrue(result.verified)
        self.assertIsNone(result.fallback)

    def test_action_transport_timeout_observes_without_retry(self) -> None:
        transport = FakeTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            TimeoutError("SYNTHETIC_SECRET_ERROR"),
            find_reply([element(snapshot="after01", value=READBACK)], snapshot="after01"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "outcome_unknown")
        self.assertFalse(result.verified)
        self.assertNotIn("SYNTHETIC_SECRET_ERROR", repr(result.as_dict()))

    def test_unknown_action_stays_unknown_if_fresh_observation_times_out(self) -> None:
        transport = FakeTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
            TimeoutError("SYNTHETIC_READ_TIMEOUT"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "outcome_unknown")
        self.assertIsNone(result.observed)
        self.assertNotIn("SYNTHETIC_READ_TIMEOUT", repr(result.as_dict()))

    def test_wait_timeout_still_gets_one_fresh_independent_readback(self) -> None:
        transport = FakeTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            action_reply(),
            tool_error("TIMEOUT", delivered=False),
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, WAIT_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "timeout")
        self.assertFalse(result.wait_completed)
        self.assertTrue(result.verified)

    def test_invalid_wait_observation_does_not_complete_the_workflow(self) -> None:
        wrong_wait = wait_reply()
        wrong_wait["structuredContent"]["matches"][0]["value"] = "wrong-value"
        refresh_content(wrong_wait)
        transport = FakeTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            action_reply(),
            wrong_wait,
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, WAIT_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "failed")
        self.assertFalse(result.wait_completed)
        self.assertTrue(result.verified)

    def test_overflowing_waited_seconds_fails_closed(self) -> None:
        overflowing_wait = success_reply({
            "app": APP,
            "state": "present",
            "waited_seconds": 10 ** 1000,
            "snapshot": "wait001",
            "matches": [element(snapshot="wait001", value=QUERY)],
        })
        transport = FakeTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            action_reply(),
            overflowing_wait,
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = run(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, WAIT_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "failed")
        self.assertFalse(result.wait_completed)
        self.assertTrue(result.verified)

    def test_pre_action_timeout_and_cooperative_cancel_do_not_mutate(self) -> None:
        timed_out = FakeTransport([TimeoutError("secret")])
        timeout_result = run(timed_out)
        self.assertEqual(timeout_result.status, "timeout")
        self.assertEqual([call[0] for call in timed_out.calls], [FIND_TOOL])

        cancelled = FakeTransport([])
        cancel_result = run(cancelled, cancelled=lambda: True)
        self.assertEqual(cancel_result.status, "cancelled")
        self.assertEqual(cancelled.calls, [])

    def test_validation_errors_are_sanitized_and_precede_transport(self) -> None:
        transport = FakeTransport([])
        with self.assertRaises(NativeSearchWorkflowInputError) as caught:
            run(transport, label="  " + LABEL)
        self.assertNotIn(LABEL, str(caught.exception))
        self.assertEqual(transport.calls, [])
        with self.assertRaises(NativeSearchWorkflowInputError):
            run(transport, value="")
        self.assertEqual(transport.calls, [])


class AsyncNativeSearchFieldWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_success_uses_the_same_exact_call_order(self) -> None:
        transport = FakeAsyncTransport([
            find_reply([element(snapshot="before1", value="old")], snapshot="before1"),
            action_reply(),
            wait_reply(),
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = await run_async(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, WAIT_TOOL, FIND_TOOL])
        self.assertTrue(result.verified)
        self.assertEqual(result.status, "verified")
        rendered = json.dumps(result.as_dict())
        for sensitive in (APP, LABEL, QUERY, READBACK):
            self.assertNotIn(sensitive, rendered)

    async def test_async_ambiguity_and_preflight_handoff_do_not_mutate(self) -> None:
        multiple = FakeAsyncTransport([find_reply([
            element(snapshot="before1", ref="before1.1"),
            element(snapshot="before1", ref="before1.2"),
        ], snapshot="before1")])
        failed = await run_async(multiple)
        self.assertEqual(failed.status, "failed")
        self.assertEqual([call[0] for call in multiple.calls], [FIND_TOOL])

        unsupported = FakeAsyncTransport([find_reply([
            element(snapshot="before1", actions=["press"]),
        ], snapshot="before1")])
        handoff = await run_async(unsupported)
        self.assertEqual(handoff.fallback, VISUAL_FALLBACK)
        self.assertEqual([call[0] for call in unsupported.calls], [FIND_TOOL])

    async def test_async_unknown_action_observes_once_and_never_resends(self) -> None:
        transport = FakeAsyncTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = await run_async(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "outcome_unknown")
        self.assertTrue(result.verified)

    async def test_async_task_cancellation_during_action_observes_without_retry(self) -> None:
        transport = FakeAsyncTransport([
            find_reply([element(snapshot="before1")], snapshot="before1"),
            asyncio.CancelledError(),
            find_reply([element(snapshot="after01", value=QUERY)], snapshot="after01"),
        ])

        result = await run_async(transport)

        self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, ACTION_TOOL, FIND_TOOL])
        self.assertEqual(result.status, "cancelled")
        self.assertTrue(result.action_attempted)
        self.assertTrue(result.verified)

    async def test_async_external_cancellation_before_mutation_stops(self) -> None:
        transport = FakeAsyncTransport([])
        task = asyncio.create_task(run_async(transport, cancelled=lambda: True))

        result = await task

        self.assertEqual(result.status, "cancelled")
        self.assertEqual(transport.calls, [])


if __name__ == "__main__":
    unittest.main()
