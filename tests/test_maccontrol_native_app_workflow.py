"""Fake-only contracts for the caller-owned native AX search workflow."""

from __future__ import annotations

import asyncio
import json
import re
import sys
import unittest
from collections.abc import Mapping
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_native_app_workflow import (
    _async_task_cancellation_pending,
    ACTION_TOOL,
    DIALOG_CANCEL_VISUAL_GUIDANCE,
    DIALOG_CONFIRM_VISUAL_GUIDANCE,
    DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE,
    DIALOG_SAVE_CONFIRM_VISUAL_GUIDANCE,
    DIALOG_INSPECT_TOOL,
    FIND_TOOL,
    UI_TREE_TOOL,
    VISUAL_FALLBACK,
    VISUAL_FALLBACK_GUIDANCE,
    WAIT_TOOL,
    WINDOW_TOOL,
    NativeDialogCancelWorkflowInputError,
    NativeOpenPanelConfirmWorkflowInputError,
    NativeOpenPanelReceiverReceiptWorkflowInputError,
    NativeSavePanelBasenameWorkflowInputError,
    NativeSavePanelCallerOwnedWorkflowInputError,
    NativeSavePanelConfirmWorkflowInputError,
    NativeSavePanelReceiverReceiptWorkflowInputError,
    NativeSearchWorkflowInputError,
    run_native_dialog_cancel_workflow,
    run_native_dialog_cancel_workflow_async,
    run_native_open_panel_confirm_workflow,
    run_native_open_panel_confirm_workflow_async,
    run_native_open_panel_receiver_receipt_workflow,
    run_native_open_panel_receiver_receipt_workflow_async,
    run_native_save_panel_basename_workflow,
    run_native_save_panel_basename_workflow_async,
    run_native_save_panel_caller_owned_workflow,
    run_native_save_panel_caller_owned_workflow_async,
    run_native_save_panel_confirm_workflow,
    run_native_save_panel_confirm_workflow_async,
    run_native_save_panel_receiver_receipt_workflow,
    run_native_save_panel_receiver_receipt_workflow_async,
    run_native_search_field_workflow,
    run_native_search_field_workflow_async,
)


APP = "SYNTHETIC_APP_SENTINEL"
LABEL = "SYNTHETIC_LABEL_SENTINEL"
QUERY = "SYNTHETIC_QUERY_SENTINEL"
READBACK = "SYNTHETIC_READBACK_SENTINEL"
ROLE = "AXTextField"
OWNER_REF = "owner01.1"
SHEET_REF = "owner01.2"
CONFIRM_BUTTON_REF = "owner01.3"
EXPECTED_BASENAME = "SYNTHETIC_EXPECTED_BASENAME.txt"
CONFIRM_BUTTON_LABEL = "Open"
SAVE_FILENAME_FIELD_LABEL = "Save As:"
SAVE_FILENAME_FIELD_REF = "owner01.3"
SAVE_CONFIRM_BUTTON_LABEL = "SYNTHETIC_SAVE_BUTTON_LABEL"
SAVE_CONFIRM_BUTTON_REF = "owner01.4"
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


def dialog_reply(
    *,
    status: str = "found",
    surface_kind: str = "sheet",
    panel_kind: str = "open_panel",
    owner_match: bool | None = True,
) -> dict[str, Any]:
    return success_reply({
        "status": status,
        "surface_kind": surface_kind,
        "panel_kind": panel_kind,
        "owner_match": owner_match,
        "selected_filenames_status": "not_requested",
        "selected_filenames": [],
        "save_target_filename_status": "not_requested",
        "save_target_filename": None,
    })


def tree_reply(
    *,
    app: str = APP,
    bundle_id: str = "org.example.synthetic",
    root: str = OWNER_REF,
    snapshot: str = "owner01",
    complete: bool = True,
    truncated: bool = False,
    stopped_by: str | None = None,
    unanswered: int = 0,
    sheets: list[Mapping[str, Any]] | None = None,
    extra_children: list[Mapping[str, Any]] | None = None,
    owner_ref: str | None = OWNER_REF,
) -> dict[str, Any]:
    direct_children = list(sheets if sheets is not None else [{
        "role": "AXSheet", "ref": SHEET_REF, "actions": ["cancel", "confirm"],
    }])
    direct_children.extend(extra_children or [])
    root_element: dict[str, Any] = {"role": "AXWindow", "children": direct_children}
    if owner_ref is not None:
        root_element["ref"] = owner_ref
    return success_reply({
        "app": app,
        "bundle_id": bundle_id,
        "snapshot": snapshot,
        "root": root,
        "tree": root_element,
        "complete": complete,
        "truncated": truncated,
        "stopped_by": stopped_by,
        "elements_read": 2,
        "unanswered": unanswered,
    })


def open_panel_selection_reply(
    *,
    filename: str = EXPECTED_BASENAME,
    filenames: list[str] | None = None,
    selected_status: str = "found",
    status: str = "found",
    surface_kind: str = "sheet",
    panel_kind: str = "open_panel",
    owner_match: bool | None = True,
) -> dict[str, Any]:
    return success_reply({
        "status": status,
        "surface_kind": surface_kind,
        "panel_kind": panel_kind,
        "owner_match": owner_match,
        "selected_filenames_status": selected_status,
        "selected_filenames": list(filenames if filenames is not None else [filename]),
        "save_target_filename_status": "not_applicable",
        "save_target_filename": None,
    })


def open_confirm_tree_reply(
    *,
    app: str = APP,
    bundle_id: str = "org.example.synthetic",
    root: str = OWNER_REF,
    snapshot: str = "owner01",
    complete: bool = True,
    truncated: bool = False,
    stopped_by: str | None = None,
    unanswered: int = 0,
    sheet_ref: str | None = SHEET_REF,
    button_ref: str | None = CONFIRM_BUTTON_REF,
    button_title: str = CONFIRM_BUTTON_LABEL,
    button_description: str = "",
    button_actions: list[str] | None = None,
    extra_buttons: list[Mapping[str, Any]] | None = None,
    sheet_more_children: int | None = None,
) -> dict[str, Any]:
    button: dict[str, Any] = {
        "role": "AXButton",
        "title": button_title,
        "description": button_description,
        "actions": list(button_actions if button_actions is not None else ["press"]),
    }
    if button_ref is not None:
        button["ref"] = button_ref
    sheet: dict[str, Any] = {
        "role": "AXSheet",
        "ref": sheet_ref,
        "actions": ["cancel"],
        "children": [button, *(extra_buttons or [])],
    }
    if sheet_more_children is not None:
        sheet["more_children"] = sheet_more_children
    return tree_reply(
        app=app,
        bundle_id=bundle_id,
        root=root,
        snapshot=snapshot,
        complete=complete,
        truncated=truncated,
        stopped_by=stopped_by,
        unanswered=unanswered,
        sheets=[sheet],
    )


def save_panel_tree_reply(
    *,
    value: str = "",
    field_label: str = SAVE_FILENAME_FIELD_LABEL,
    field_ref: str = SAVE_FILENAME_FIELD_REF,
    field_role: str = "AXTextField",
    field_actions: list[str] | None = None,
    extra_fields: list[Mapping[str, Any]] | None = None,
    complete: bool = True,
    truncated: bool = False,
    app: str = APP,
    root: str = OWNER_REF,
    owner_ref: str | None = OWNER_REF,
    sheet_ref: str | None = SHEET_REF,
) -> dict[str, Any]:
    field: dict[str, Any] = {
        "role": field_role,
        "title": field_label,
        "description": "",
        "value": value,
        "ref": field_ref,
        "actions": list(field_actions if field_actions is not None else ["set_value"]),
    }
    sheet = {
        "role": "AXSheet",
        "ref": sheet_ref,
        "actions": ["cancel"],
        "children": [field, *(extra_fields or [])],
    }
    return tree_reply(
        app=app,
        root=root,
        complete=complete,
        truncated=truncated,
        sheets=[sheet],
        owner_ref=owner_ref,
    )


def save_confirm_tree_reply(
    *,
    value: str = EXPECTED_BASENAME,
    field_label: str = SAVE_FILENAME_FIELD_LABEL,
    field_ref: str | None = SAVE_FILENAME_FIELD_REF,
    button_label: str = SAVE_CONFIRM_BUTTON_LABEL,
    button_ref: str | None = SAVE_CONFIRM_BUTTON_REF,
    button_actions: list[str] | None = None,
    button_role: str = "AXButton",
    extra_fields: list[Mapping[str, Any]] | None = None,
    extra_buttons: list[Mapping[str, Any]] | None = None,
    extra_sheets: list[Mapping[str, Any]] | None = None,
    complete: bool = True,
    app: str = APP,
    root: str = OWNER_REF,
    owner_ref: str | None = OWNER_REF,
    sheet_ref: str | None = SHEET_REF,
) -> dict[str, Any]:
    field: dict[str, Any] = {
        "role": "AXTextField",
        "title": field_label,
        "description": "",
        "value": value,
        "actions": ["set_value"],
    }
    if field_ref is not None:
        field["ref"] = field_ref
    button: dict[str, Any] = {
        "role": button_role,
        "title": button_label,
        "description": "",
        "actions": list(button_actions if button_actions is not None else ["press"]),
    }
    if button_ref is not None:
        button["ref"] = button_ref
    sheet = {
        "role": "AXSheet",
        "ref": sheet_ref,
        "actions": ["cancel"],
        "children": [field, button, *(extra_fields or []), *(extra_buttons or [])],
    }
    return tree_reply(
        app=app, root=root, complete=complete, sheets=[sheet, *(extra_sheets or [])], owner_ref=owner_ref,
    )


def run_cancel(transport: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_panel_kind": "open_panel",
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return run_native_dialog_cancel_workflow(transport, **arguments)


async def run_cancel_async(transport: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_panel_kind": "open_panel",
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return await run_native_dialog_cancel_workflow_async(transport, **arguments)


def run_confirm(transport: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_panel_kind": "open_panel",
        "expected_basename": EXPECTED_BASENAME,
        "confirm_button_label": CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return run_native_open_panel_confirm_workflow(transport, **arguments)


async def run_confirm_async(transport: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_panel_kind": "open_panel",
        "expected_basename": EXPECTED_BASENAME,
        "confirm_button_label": CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return await run_native_open_panel_confirm_workflow_async(transport, **arguments)


def run_save_panel(transport: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_filename_field_label": SAVE_FILENAME_FIELD_LABEL,
        "expected_basename": EXPECTED_BASENAME,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return run_native_save_panel_basename_workflow(transport, **arguments)


async def run_save_panel_async(transport: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_filename_field_label": SAVE_FILENAME_FIELD_LABEL,
        "expected_basename": EXPECTED_BASENAME,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return await run_native_save_panel_basename_workflow_async(transport, **arguments)


def run_save_confirm(transport: Any, **overrides: Any):
    arguments = {
        "confirm_save": True,
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_filename_field_label": SAVE_FILENAME_FIELD_LABEL,
        "expected_basename": EXPECTED_BASENAME,
        "save_button_label": SAVE_CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return run_native_save_panel_confirm_workflow(transport, **arguments)


async def run_save_confirm_async(transport: Any, **overrides: Any):
    arguments = {
        "confirm_save": True,
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_filename_field_label": SAVE_FILENAME_FIELD_LABEL,
        "expected_basename": EXPECTED_BASENAME,
        "save_button_label": SAVE_CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return await run_native_save_panel_confirm_workflow_async(transport, **arguments)


def run_save_with_receiver(transport: Any, observer: Any, **overrides: Any):
    arguments = {
        "confirm_save": True,
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_filename_field_label": SAVE_FILENAME_FIELD_LABEL,
        "expected_basename": EXPECTED_BASENAME,
        "save_button_label": SAVE_CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return run_native_save_panel_receiver_receipt_workflow(
        transport, receiver_observer=observer, **arguments,
    )


async def run_save_with_receiver_async(transport: Any, observer: Any, **overrides: Any):
    arguments = {
        "confirm_save": True,
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_filename_field_label": SAVE_FILENAME_FIELD_LABEL,
        "expected_basename": EXPECTED_BASENAME,
        "save_button_label": SAVE_CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return await run_native_save_panel_receiver_receipt_workflow_async(
        transport, receiver_observer=observer, **arguments,
    )


def run_save_caller_owned(transport: Any, observer: Any, **overrides: Any):
    arguments = {
        "confirm_save": True,
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_filename_field_label": SAVE_FILENAME_FIELD_LABEL,
        "expected_basename": EXPECTED_BASENAME,
        "save_button_label": SAVE_CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return run_native_save_panel_caller_owned_workflow(
        transport, receiver_observer=observer, **arguments,
    )


async def run_save_caller_owned_async(transport: Any, observer: Any, **overrides: Any):
    arguments = {
        "confirm_save": True,
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_filename_field_label": SAVE_FILENAME_FIELD_LABEL,
        "expected_basename": EXPECTED_BASENAME,
        "save_button_label": SAVE_CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return await run_native_save_panel_caller_owned_workflow_async(
        transport, receiver_observer=observer, **arguments,
    )


def run_confirm_with_receiver(transport: Any, observer: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_panel_kind": "open_panel",
        "expected_basename": EXPECTED_BASENAME,
        "confirm_button_label": CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return run_native_open_panel_receiver_receipt_workflow(
        transport, receiver_observer=observer, **arguments,
    )


async def run_confirm_with_receiver_async(transport: Any, observer: Any, **overrides: Any):
    arguments = {
        "app": APP,
        "owner_window_ref": OWNER_REF,
        "expected_panel_kind": "open_panel",
        "expected_basename": EXPECTED_BASENAME,
        "confirm_button_label": CONFIRM_BUTTON_LABEL,
        "request_timeout_seconds": 3.0,
    }
    arguments.update(overrides)
    return await run_native_open_panel_receiver_receipt_workflow_async(
        transport, receiver_observer=observer, **arguments,
    )


def confirmed_open_panel_responses() -> list[dict[str, Any]]:
    return [
        open_panel_selection_reply(), open_confirm_tree_reply(),
        open_panel_selection_reply(), open_confirm_tree_reply(),
        success_reply({"delivered": True, "verified": True}),
        dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
    ]


def confirmed_save_panel_responses() -> list[dict[str, Any]]:
    return [
        dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
        dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
        action_reply(), dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
    ]


def confirmed_save_caller_owned_responses() -> list[dict[str, Any]]:
    return [
        dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
        dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
        action_reply(), save_panel_tree_reply(value=EXPECTED_BASENAME),
        *confirmed_save_panel_responses(),
    ]


class SyntheticReceiverStateObserver:
    """Read-only synthetic receipt source used by local workflow tests."""

    def __init__(self, receiver_state: Mapping[str, Any]):
        self.receiver_state = receiver_state
        self.calls = 0

    def __call__(self) -> bool:
        self.calls += 1
        return self.receiver_state["receipt_present"] is True


class PanelGenerations:
    """The Helper's rule for refs: an action on an app makes all its earlier refs stale.

    Tests write every ref as ``owner01.N``. This gives the workflow the refs of the
    current generation, with other numbers, and refuses refs of an earlier one.
    ``calls`` holds the test spelling, and window lists are kept apart in ``window_calls``.
    """

    owner_window_id = 4242

    def __init__(self) -> None:
        self.generation = 1
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.window_calls: list[dict[str, Any]] = []

    def listed_windows(self) -> list[dict[str, Any]]:
        identity = {"app": APP, "bundle_id": "org.example.synthetic", "pid": 501}
        return [
            {**identity, "window_id": 17, "title": "Same title", "ref": "owner01.9"},
            {**identity, "window_id": self.owner_window_id, "title": "Same title", "ref": OWNER_REF},
        ]

    def current(self, response: Mapping[str, Any]) -> dict[str, Any]:
        def renumber(match: re.Match[str]) -> str:
            return f"owner{self.generation:02}.{int(match[1]) + 20 * (self.generation - 1)}"

        text = re.sub(r"owner01\.(\d+)", renumber, json.dumps(response))
        return json.loads(text.replace("owner01", f"owner{self.generation:02}"))

    def begin(self, name: str, arguments: Mapping[str, Any], timeout: float) -> Mapping[str, Any] | None:
        """Record a call; return the answer when it does not come from the test's list."""

        plain = dict(arguments)
        for key in ("ref", "root", "owner_window_ref"):
            match = re.fullmatch(r"owner(\d\d)\.(\d+)", str(plain.get(key)))
            if match is None:
                continue
            if int(match[1]) != self.generation:
                self.calls.append((name, plain, timeout))
                return tool_error("STALE_REF")
            plain[key] = f"owner01.{int(match[2]) - 20 * (self.generation - 1)}"
        if name == WINDOW_TOOL:
            self.window_calls.append(plain)
            return self.current(success_reply({"windows": self.listed_windows(), "complete": True}))
        self.calls.append((name, plain, timeout))
        if name == ACTION_TOOL:
            self.generation += 1
        return None


class FakeTransport(PanelGenerations):
    def __init__(self, responses: list[Any]):
        super().__init__()
        self.responses = list(responses)

    def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        answer = self.begin(name, arguments, timeout)
        if answer is not None:
            return answer
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        if not isinstance(response, Mapping):
            raise AssertionError("fake response must be a mapping")
        return self.current(response)


class FakeAsyncTransport(PanelGenerations):
    def __init__(self, responses: list[Any]):
        super().__init__()
        self.responses = list(responses)

    async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        answer = self.begin(name, arguments, timeout)
        if answer is not None:
            return answer
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        if not isinstance(response, Mapping):
            raise AssertionError("fake response must be a mapping")
        return self.current(response)


class CancelableActionTransport(PanelGenerations):
    def __init__(self, responses: list[Any]):
        super().__init__()
        self.responses = list(responses)
        self.action_started = asyncio.Event()

    async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        answer = self.begin(name, arguments, timeout)
        if answer is not None:
            return answer
        if name == ACTION_TOOL:
            self.action_started.set()
            await asyncio.Future()
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        if not isinstance(response, Mapping):
            raise AssertionError("fake response must be a mapping")
        return self.current(response)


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
        for invalid in ("", " 1.2.3", "1.2.3\n", "x" * 129, "é" * 65, "\ud800", 123, True, (), ("1.2.3", ""), ("1.2.3", 4), ["1.2.3"]):
            with self.subTest(invalid=type(invalid).__name__):
                transport = FakeTransport([])
                with self.assertRaises(NativeSearchWorkflowInputError):
                    run(transport, expected_app_version=invalid)
                self.assertEqual(transport.calls, [])

    def test_bundle_id_validation_is_pre_dispatch(self) -> None:
        for invalid in ("", "WeChat", " com.example.app", "com.example.app\n", "com..app", "a." + "b" * 5000, 1, True):
            with self.subTest(invalid=str(invalid)[:20]):
                transport = FakeTransport([])
                with self.assertRaises(NativeSearchWorkflowInputError):
                    run(transport, bundle_id=invalid)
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


class NativeDialogCancelWorkflowTests(unittest.TestCase):
    def test_sync_open_and_save_panel_cancel_have_exact_order_args_and_close_readback(self) -> None:
        for panel_kind in ("open_panel", "save_panel"):
            with self.subTest(panel_kind=panel_kind):
                transport = FakeTransport([
                    dialog_reply(panel_kind=panel_kind),
                    tree_reply(),
                    dialog_reply(panel_kind=panel_kind),
                    tree_reply(),
                    success_reply({"delivered": True, "verified": True}),
                    dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
                ])

                result = run_cancel(transport, expected_panel_kind=panel_kind)

                self.assertEqual(result.status, "verified")
                self.assertTrue(result.action_attempted)
                self.assertTrue(result.verified)
                self.assertTrue(result.observed)
                self.assertEqual(
                    [call[0] for call in transport.calls],
                    [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
                     ACTION_TOOL, DIALOG_INSPECT_TOOL],
                )
                self.assertEqual(transport.calls[0][1], {
                    "app": APP, "owner_window_ref": OWNER_REF, "include_filenames": False,
                })
                self.assertEqual(transport.calls[1][1], {"app": APP, "root": OWNER_REF})
                self.assertEqual(transport.calls[2][1], {
                    "app": APP, "owner_window_ref": OWNER_REF, "include_filenames": False,
                })
                self.assertEqual(transport.calls[3][1], {"app": APP, "root": OWNER_REF})
                self.assertEqual(transport.calls[4][1], {
                    "app": APP, "ref": SHEET_REF, "action": "cancel",
                })
                self.assertEqual(transport.calls[5][1], transport.calls[0][1])
                self.assertTrue(all(call[2] == 3.0 for call in transport.calls))
                self.assertEqual(transport.responses, [])
                self.assertNotIn(APP, json.dumps(result.as_dict()))

    def test_preflight_panel_mismatch_or_owner_mismatch_never_dispatches(self) -> None:
        cases = [
            ("no panel", dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False), "needs_review"),
            ("wrong panel", dialog_reply(panel_kind="save_panel"), "needs_review"),
            ("unknown panel", dialog_reply(panel_kind="unknown", surface_kind="unknown"), "visual_handoff"),
            ("owner mismatch", dialog_reply(owner_match=False), "needs_review"),
            ("owner unknown", dialog_reply(owner_match=None), "visual_handoff"),
        ]
        for name, response, expected_status in cases:
            with self.subTest(name=name):
                transport = FakeTransport([response])
                result = run_cancel(transport)
                self.assertEqual(result.status, expected_status)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)
                self.assertEqual([call[0] for call in transport.calls], [DIALOG_INSPECT_TOOL])

    def test_incomplete_tree_and_unsupported_or_ambiguous_sheet_handoff_without_action(self) -> None:
        cases = [
            ("incomplete", tree_reply(complete=False)),
            ("truncated", tree_reply(truncated=True, stopped_by="element_limit")),
            ("unanswered", tree_reply(unanswered=1)),
            ("no direct sheet", tree_reply(sheets=[])),
            ("ambiguous sheet", tree_reply(sheets=[
                {"role": "AXSheet", "ref": SHEET_REF, "actions": ["cancel"]},
                {"role": "AXSheet", "ref": "owner01.3", "actions": ["cancel"]},
            ])),
            ("missing cancel", tree_reply(sheets=[{"role": "AXSheet", "ref": SHEET_REF, "actions": ["confirm"]}])),
            ("missing actions", tree_reply(sheets=[{"role": "AXSheet", "ref": SHEET_REF}])),
            ("invalid sheet ref", tree_reply(sheets=[{"role": "AXSheet", "ref": "stale99.2", "actions": ["cancel"]}])),
        ]
        for name, tree in cases:
            with self.subTest(name=name):
                transport = FakeTransport([dialog_reply(), tree])
                result = run_cancel(transport)
                self.assertEqual(result.status, "visual_handoff")
                self.assertEqual(result.fallback, VISUAL_FALLBACK)
                self.assertEqual(result.fallback_guidance, DIALOG_CANCEL_VISUAL_GUIDANCE)
                self.assertEqual([call[0] for call in transport.calls], [DIALOG_INSPECT_TOOL, UI_TREE_TOOL])
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)
                self.assertIn("background:true", result.fallback_guidance or "")
                self.assertIn("inspect it", result.fallback_guidance or "")
                self.assertNotIn("mac_key", result.fallback_guidance or "")
                self.assertNotIn("mac_mouse", result.fallback_guidance or "")

    def test_tree_app_or_owner_mismatch_fails_closed_without_visual_handoff(self) -> None:
        for tree in (tree_reply(app="OTHER_SYNTHETIC_APP"), tree_reply(root="owner02.1")):
            with self.subTest(tree=tree["structuredContent"]):
                transport = FakeTransport([dialog_reply(), tree])
                result = run_cancel(transport)
                self.assertEqual(result.status, "needs_review")
                self.assertIsNone(result.fallback)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    def test_pre_dispatch_stability_recheck_stops_on_panel_or_tree_drift(self) -> None:
        cases = [
            (
                "panel kind drift",
                [dialog_reply(), tree_reply(), dialog_reply(panel_kind="save_panel")],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL],
            ),
            (
                "sheet ref replacement",
                [dialog_reply(), tree_reply(), dialog_reply(), tree_reply(sheets=[{
                    "role": "AXSheet", "ref": "owner01.3", "actions": ["cancel", "confirm"],
                }])],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL],
            ),
            (
                "tree changed with same sheet ref",
                [dialog_reply(), tree_reply(), dialog_reply(), tree_reply(sheets=[{
                    "role": "AXSheet", "ref": SHEET_REF, "actions": ["cancel"],
                }])],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL],
            ),
        ]
        for name, responses, expected_order in cases:
            with self.subTest(name=name):
                transport = FakeTransport(responses)
                result = run_cancel(transport)
                self.assertEqual(result.status, "needs_review")
                self.assertEqual([call[0] for call in transport.calls], expected_order)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    def test_cancel_unsupported_exact_no_delivery_gets_one_readback_then_handoff(self) -> None:
        transport = FakeTransport([
            dialog_reply(),
            tree_reply(),
            dialog_reply(),
            tree_reply(),
            tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer cancel now; no action was sent. Call mac_ui_tree again.",
            ),
            dialog_reply(),
        ])

        result = run_cancel(transport)

        self.assertEqual(result.status, "visual_handoff")
        self.assertTrue(result.action_attempted)
        self.assertFalse(result.verified)
        self.assertEqual(result.fallback_guidance, DIALOG_CANCEL_VISUAL_GUIDANCE)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    def test_malformed_and_unknown_action_reply_get_only_one_readback_and_never_retry(self) -> None:
        responses = [
            tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
            success_reply({"delivered": True}),
        ]
        for action_reply in responses:
            with self.subTest(action_reply=action_reply):
                transport = FakeTransport([
                    dialog_reply(), tree_reply(), dialog_reply(), tree_reply(), action_reply, dialog_reply(),
                ])
                result = run_cancel(transport)
                self.assertEqual(result.status, "outcome_unknown")
                self.assertTrue(result.action_attempted)
                self.assertFalse(result.verified)
                self.assertIsNone(result.fallback)
                self.assertEqual([call[0] for call in transport.calls], [
                    DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
                    ACTION_TOOL, DIALOG_INSPECT_TOOL,
                ])
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    def test_generic_false_delivery_error_does_not_get_visual_handoff(self) -> None:
        transport = FakeTransport([
            dialog_reply(),
            tree_reply(),
            dialog_reply(),
            tree_reply(),
            tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The app refused the call; no action was sent.",
            ),
            dialog_reply(),
        ])

        result = run_cancel(transport)

        self.assertEqual(result.status, "outcome_unknown")
        self.assertIsNone(result.fallback)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    def test_invalid_request_and_pre_call_cooperative_cancel_make_no_calls(self) -> None:
        transport = FakeTransport([])
        with self.assertRaises(NativeDialogCancelWorkflowInputError):
            run_cancel(transport, owner_window_ref="not-a-current-ref")
        with self.assertRaises(NativeDialogCancelWorkflowInputError):
            run_cancel(transport, expected_panel_kind="generic")
        with self.assertRaises(NativeDialogCancelWorkflowInputError):
            run_cancel(transport, request_timeout_seconds=float("inf"))
        with self.assertRaises(NativeDialogCancelWorkflowInputError):
            run_cancel(transport, cancelled=True)
        cancelled = run_cancel(transport, cancelled=lambda: True)
        self.assertEqual(cancelled.status, "cancelled")
        self.assertEqual(transport.calls, [])


class AsyncNativeDialogCancelWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_success_uses_same_order_and_exact_default_action_args(self) -> None:
        transport = FakeAsyncTransport([
            dialog_reply(),
            tree_reply(),
            dialog_reply(),
            tree_reply(),
            success_reply({"delivered": True, "verified": True}),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])

        result = await run_cancel_async(transport)

        self.assertEqual(result.status, "verified")
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(transport.calls[4][1], {"app": APP, "ref": SHEET_REF, "action": "cancel"})
        self.assertNotIn("background", transport.calls[4][1])

    async def test_async_preflight_ambiguity_and_unsupported_do_not_dispatch(self) -> None:
        for tree in (
            tree_reply(complete=False),
            tree_reply(sheets=[{
                "role": "AXSheet", "ref": SHEET_REF, "actions": ["press"],
            }]),
        ):
            with self.subTest(tree=tree["structuredContent"]):
                transport = FakeAsyncTransport([dialog_reply(), tree])
                result = await run_cancel_async(transport)
                self.assertEqual(result.status, "visual_handoff")
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    async def test_async_stability_recheck_stops_on_panel_or_tree_drift(self) -> None:
        cases = [
            (
                "panel kind drift",
                [dialog_reply(), tree_reply(), dialog_reply(panel_kind="save_panel")],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL],
            ),
            (
                "sheet ref replacement",
                [dialog_reply(), tree_reply(), dialog_reply(), tree_reply(sheets=[{
                    "role": "AXSheet", "ref": "owner01.3", "actions": ["cancel", "confirm"],
                }])],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL],
            ),
            (
                "tree changed with same sheet ref",
                [dialog_reply(), tree_reply(), dialog_reply(), tree_reply(sheets=[{
                    "role": "AXSheet", "ref": SHEET_REF, "actions": ["cancel"],
                }])],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL],
            ),
        ]
        for name, responses, expected_order in cases:
            with self.subTest(name=name):
                transport = FakeAsyncTransport(responses)
                result = await run_cancel_async(transport)
                self.assertEqual(result.status, "needs_review")
                self.assertEqual([call[0] for call in transport.calls], expected_order)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    async def test_async_unknown_action_uses_one_fresh_inspection_without_resending(self) -> None:
        transport = FakeAsyncTransport([
            dialog_reply(), tree_reply(), dialog_reply(), tree_reply(),
            tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
            dialog_reply(),
        ])

        result = await run_cancel_async(transport)

        self.assertEqual(result.status, "outcome_unknown")
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    async def test_async_cancel_before_first_call_stops_without_transport(self) -> None:
        transport = FakeAsyncTransport([])
        result = await run_cancel_async(transport, cancelled=lambda: True)
        self.assertEqual(result.status, "cancelled")
        self.assertEqual(transport.calls, [])

    async def test_external_async_cancel_during_action_gets_one_readback_without_retry(self) -> None:
        transport = CancelableActionTransport([
            dialog_reply(), tree_reply(), dialog_reply(), tree_reply(),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])
        task = asyncio.create_task(run_cancel_async(transport))
        await asyncio.wait_for(transport.action_started.wait(), timeout=1.0)
        task.cancel()

        result = await task

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.action_attempted)
        self.assertTrue(result.verified)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    async def test_external_async_cancel_during_preflight_has_zero_actions(self) -> None:
        transport = FakeAsyncTransport([asyncio.CancelledError()])
        result = await run_cancel_async(transport)
        self.assertEqual(result.status, "cancelled")
        self.assertEqual([call[0] for call in transport.calls], [DIALOG_INSPECT_TOOL])
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)


class NativeOpenPanelConfirmWorkflowTests(unittest.TestCase):
    def test_sync_success_checks_selection_and_tree_twice_then_presses_once(self) -> None:
        transport = FakeTransport([
            open_panel_selection_reply(),
            open_confirm_tree_reply(extra_buttons=[{
                "role": "AXButton", "title": "Cancel", "ref": "owner01.4", "actions": ["press"],
            }]),
            open_panel_selection_reply(),
            open_confirm_tree_reply(extra_buttons=[{
                "role": "AXButton", "title": "Cancel", "ref": "owner01.4", "actions": ["press"],
            }]),
            success_reply({"delivered": True, "verified": True}),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])

        result = run_confirm(transport)

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.action_attempted)
        self.assertTrue(result.panel_closed)
        self.assertTrue(result.verified)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(transport.calls[0][1], {
            "app": APP, "owner_window_ref": OWNER_REF, "include_filenames": True,
        })
        self.assertEqual(transport.calls[1][1], {"app": APP, "root": OWNER_REF})
        self.assertEqual(transport.calls[2][1], transport.calls[0][1])
        self.assertEqual(transport.calls[3][1], transport.calls[1][1])
        self.assertEqual(transport.calls[4][1], {
            "app": APP, "ref": CONFIRM_BUTTON_REF, "action": "press",
        })
        self.assertEqual(transport.calls[5][1], {
            "app": APP, "owner_window_ref": OWNER_REF, "include_filenames": False,
        })
        self.assertTrue(all(call[2] == 3.0 for call in transport.calls))
        self.assertEqual(transport.responses, [])
        rendered = json.dumps(result.as_dict())
        self.assertNotIn(EXPECTED_BASENAME, rendered)
        self.assertNotIn("opened", result.as_dict())
        self.assertNotIn("received", rendered)
        self.assertNotIn(EXPECTED_BASENAME, json.dumps([call[1] for call in transport.calls]))

    def test_sync_accepts_backslash_in_exact_posix_basename(self) -> None:
        basename = "SYNTHETIC\\NAME.txt"
        transport = FakeTransport([
            open_panel_selection_reply(filename=basename), open_confirm_tree_reply(),
            open_panel_selection_reply(filename=basename), open_confirm_tree_reply(),
            success_reply({"delivered": True, "verified": True}),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])

        result = run_confirm(transport, expected_basename=basename)

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.panel_closed)
        self.assertEqual(transport.calls[0][1]["include_filenames"], True)
        self.assertEqual(transport.calls[2][1]["include_filenames"], True)
        action_calls = [call for call in transport.calls if call[0] == ACTION_TOOL]
        self.assertEqual(len(action_calls), 1)
        self.assertEqual(action_calls[0][1], {
            "app": APP, "ref": CONFIRM_BUTTON_REF, "action": "press",
        })
        self.assertNotIn(basename, json.dumps(result.as_dict()))

    def test_selection_mismatch_and_unknown_evidence_stop_before_tree_or_press(self) -> None:
        cases = [
            ("wrong basename", open_panel_selection_reply(filename="OTHER_SYNTHETIC.txt"), "needs_review"),
            ("multiple selected", open_panel_selection_reply(filenames=[EXPECTED_BASENAME, "OTHER.txt"]), "needs_review"),
            ("no selected basename", open_panel_selection_reply(filenames=[], selected_status="none"), "needs_review"),
            ("wrong panel", open_panel_selection_reply(panel_kind="save_panel"), "needs_review"),
            ("owner mismatch", open_panel_selection_reply(owner_match=False), "needs_review"),
            ("filename unavailable", open_panel_selection_reply(filenames=[], selected_status="unavailable"), "visual_handoff"),
            ("unknown dialog", open_panel_selection_reply(status="unknown", surface_kind="unknown", panel_kind="unknown", owner_match=None), "visual_handoff"),
        ]
        for name, response, expected_status in cases:
            with self.subTest(name=name):
                transport = FakeTransport([response])
                result = run_confirm(transport)
                self.assertEqual(result.status, expected_status)
                self.assertEqual([call[0] for call in transport.calls], [DIALOG_INSPECT_TOOL])
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    def test_incomplete_or_ambiguous_button_tree_hands_off_without_press(self) -> None:
        cases = [
            ("missing direct sheet", tree_reply(sheets=[])),
            ("ambiguous direct sheets", tree_reply(sheets=[
                {"role": "AXSheet", "ref": SHEET_REF, "actions": ["cancel"], "children": []},
                {"role": "AXSheet", "ref": "owner01.5", "actions": ["cancel"], "children": []},
            ])),
            ("incomplete tree", open_confirm_tree_reply(complete=False)),
            ("tree that ran out of time", open_confirm_tree_reply(truncated=True, stopped_by="time_limit")),
            ("missing exact button", open_confirm_tree_reply(button_title="Continue")),
            ("ambiguous exact buttons", open_confirm_tree_reply(extra_buttons=[{
                "role": "AXButton", "description": CONFIRM_BUTTON_LABEL,
                "ref": "owner01.4", "actions": ["press"],
            }])),
            ("missing press", open_confirm_tree_reply(button_actions=["cancel"])),
            ("missing button ref", open_confirm_tree_reply(button_ref=None)),
        ]
        for name, tree in cases:
            with self.subTest(name=name):
                transport = FakeTransport([open_panel_selection_reply(), tree])
                result = run_confirm(transport)
                self.assertEqual(result.status, "visual_handoff")
                self.assertEqual(result.fallback, VISUAL_FALLBACK)
                self.assertEqual(result.fallback_guidance, DIALOG_CONFIRM_VISUAL_GUIDANCE)
                self.assertEqual([call[0] for call in transport.calls], [DIALOG_INSPECT_TOOL, UI_TREE_TOOL])
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    def test_stability_recheck_stops_on_selection_or_tree_drift(self) -> None:
        cases = [
            (
                "panel kind drift",
                [open_panel_selection_reply(), open_confirm_tree_reply(),
                 open_panel_selection_reply(panel_kind="save_panel")],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL],
            ),
            (
                "basename drift",
                [open_panel_selection_reply(), open_confirm_tree_reply(),
                 open_panel_selection_reply(filename="OTHER_SYNTHETIC.txt")],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL],
            ),
            (
                "button ref replacement",
                [open_panel_selection_reply(), open_confirm_tree_reply(), open_panel_selection_reply(),
                 open_confirm_tree_reply(button_ref="owner01.4")],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL],
            ),
            (
                "same ref but changed tree",
                [open_panel_selection_reply(), open_confirm_tree_reply(), open_panel_selection_reply(),
                 open_confirm_tree_reply(button_description="changed synthetic description")],
                [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL],
            ),
        ]
        for name, responses, expected_order in cases:
            with self.subTest(name=name):
                transport = FakeTransport(responses)
                result = run_confirm(transport)
                self.assertEqual(result.status, "needs_review")
                self.assertEqual([call[0] for call in transport.calls], expected_order)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    def test_unknown_and_malformed_press_reply_get_one_panel_only_readback(self) -> None:
        for action_reply in (
            tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
            success_reply({"delivered": True}),
        ):
            with self.subTest(action_reply=action_reply):
                transport = FakeTransport([
                    open_panel_selection_reply(), open_confirm_tree_reply(),
                    open_panel_selection_reply(), open_confirm_tree_reply(),
                    action_reply, dialog_reply(),
                ])
                result = run_confirm(transport)
                self.assertEqual(result.status, "outcome_unknown")
                self.assertFalse(result.panel_closed)
                self.assertFalse(result.verified)
                self.assertEqual([call[0] for call in transport.calls], [
                    DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
                    ACTION_TOOL, DIALOG_INSPECT_TOOL,
                ])
                self.assertEqual(transport.calls[-1][1]["include_filenames"], False)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    def test_exact_unsupported_false_delivery_returns_fixed_handoff_after_readback(self) -> None:
        transport = FakeTransport([
            open_panel_selection_reply(), open_confirm_tree_reply(),
            open_panel_selection_reply(), open_confirm_tree_reply(),
            tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer press now; no action was sent.",
            ),
            dialog_reply(),
        ])

        result = run_confirm(transport)

        self.assertEqual(result.status, "visual_handoff")
        self.assertTrue(result.action_attempted)
        self.assertFalse(result.panel_closed)
        self.assertEqual(result.fallback_guidance, DIALOG_CONFIRM_VISUAL_GUIDANCE)
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)
        self.assertEqual([call[0] for call in transport.calls][-1], DIALOG_INSPECT_TOOL)

    def test_invalid_inputs_and_pre_call_cancel_make_no_transport_calls(self) -> None:
        transport = FakeTransport([])
        for basename in ("", ".", "..", "folder/file.txt", "/tmp/file.txt", "C:/folder/file.txt", " name.txt"):
            with self.subTest(basename=basename):
                with self.assertRaises(NativeOpenPanelConfirmWorkflowInputError):
                    run_confirm(transport, expected_basename=basename)
        with self.assertRaises(NativeOpenPanelConfirmWorkflowInputError):
            run_confirm(transport, expected_panel_kind="save_panel")
        with self.assertRaises(NativeOpenPanelConfirmWorkflowInputError):
            run_confirm(transport, confirm_button_label="")
        with self.assertRaises(NativeOpenPanelConfirmWorkflowInputError):
            run_confirm(transport, request_timeout_seconds=float("inf"))
        result = run_confirm(transport, cancelled=lambda: True)
        self.assertEqual(result.status, "cancelled")
        self.assertEqual(transport.calls, [])


class AsyncNativeOpenPanelConfirmWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_success_uses_same_exact_stability_gate_and_closure_readback(self) -> None:
        transport = FakeAsyncTransport([
            open_panel_selection_reply(), open_confirm_tree_reply(),
            open_panel_selection_reply(), open_confirm_tree_reply(),
            success_reply({"delivered": True, "verified": True}),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])

        result = await run_confirm_async(transport)

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.panel_closed)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(transport.calls[4][1], {
            "app": APP, "ref": CONFIRM_BUTTON_REF, "action": "press",
        })
        self.assertEqual(transport.calls[-1][1]["include_filenames"], False)

    async def test_async_preflight_drift_and_unknown_press_never_repeat(self) -> None:
        drift = FakeAsyncTransport([
            open_panel_selection_reply(), open_confirm_tree_reply(),
            open_panel_selection_reply(), open_confirm_tree_reply(button_ref="owner01.4"),
        ])
        drift_result = await run_confirm_async(drift)
        self.assertEqual(drift_result.status, "needs_review")
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in drift.calls), 0)

        for label, selection in (
            ("panel kind drift", open_panel_selection_reply(panel_kind="save_panel")),
            ("owner mismatch", open_panel_selection_reply(owner_match=False)),
        ):
            with self.subTest(label=label):
                mismatched_selection = FakeAsyncTransport([
                    open_panel_selection_reply(), open_confirm_tree_reply(), selection,
                ])
                mismatch_result = await run_confirm_async(mismatched_selection)
                self.assertEqual(mismatch_result.status, "needs_review")
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in mismatched_selection.calls), 0)

        app_drift = FakeAsyncTransport([
            open_panel_selection_reply(), open_confirm_tree_reply(),
            open_panel_selection_reply(), open_confirm_tree_reply(bundle_id="org.example.other"),
        ])
        app_drift_result = await run_confirm_async(app_drift)
        self.assertEqual(app_drift_result.status, "needs_review")
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in app_drift.calls), 0)

        unknown = FakeAsyncTransport([
            open_panel_selection_reply(), open_confirm_tree_reply(),
            open_panel_selection_reply(), open_confirm_tree_reply(),
            tool_error("OUTCOME_UNKNOWN", delivered="unknown"), dialog_reply(),
        ])
        unknown_result = await run_confirm_async(unknown)
        self.assertEqual(unknown_result.status, "outcome_unknown")
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in unknown.calls), 1)
        self.assertEqual([call[0] for call in unknown.calls][-1], DIALOG_INSPECT_TOOL)

    async def test_async_pre_call_cancel_stops_before_any_tools(self) -> None:
        transport = FakeAsyncTransport([])
        result = await run_confirm_async(transport, cancelled=lambda: True)
        self.assertEqual(result.status, "cancelled")
        self.assertEqual(transport.calls, [])

    async def test_external_async_cancel_during_press_gets_one_readback_without_resending(self) -> None:
        transport = CancelableActionTransport([
            open_panel_selection_reply(), open_confirm_tree_reply(),
            open_panel_selection_reply(), open_confirm_tree_reply(),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])
        task = asyncio.create_task(run_confirm_async(transport))
        await asyncio.wait_for(transport.action_started.wait(), timeout=1.0)
        task.cancel()

        result = await task

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.panel_closed)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)


def real_save_panel_tree_reply(*, value: str, before_field: list[Mapping[str, Any]] | None = None) -> dict[str, Any]:
    """The macOS 27.3 save panel: "Save As:" is a text of its own, and the filename field has no label."""

    def text(label: str) -> dict[str, Any]:
        return {"role": "AXStaticText", "value": label}

    def text_field(ref: str, content: str, **labels: str) -> dict[str, Any]:
        return {"role": "AXTextField", "ref": ref, "value": content,
                "actions": ["confirm", "show_menu", "set_value", "focus"], **labels}

    split = {"role": "AXSplitGroup", "children": [
        text("Where:"),
        text(SAVE_FILENAME_FIELD_LABEL), *(before_field or []), text_field(SAVE_FILENAME_FIELD_REF, value),
        text("Tags:"), text_field("owner01.5", "", description="tag editor"),
        {"role": "AXButton", "ref": SAVE_CONFIRM_BUTTON_REF, "title": SAVE_CONFIRM_BUTTON_LABEL,
         "actions": ["press", "focus"]},
    ]}
    return tree_reply(sheets=[{
        "role": "AXSheet", "ref": SHEET_REF, "description": "save", "actions": ["raise"], "children": [split],
    }], owner_ref=OWNER_REF)


def shallow_open_panel_reply(**overrides: Any) -> dict[str, Any]:
    """The window and its direct children only, as mac_ui_tree gives them with max_depth 1."""

    sheet = {"role": "AXSheet", "ref": SHEET_REF, "description": "open", "actions": ["raise"], "more_children": 1,
             **overrides.pop("sheet", {})}
    return tree_reply(**{"sheets": [sheet], **overrides})


def open_button_find_reply(matches: list[Mapping[str, Any]] | None = None, **overrides: Any) -> dict[str, Any]:
    button = {"role": "AXButton", "ref": CONFIRM_BUTTON_REF, "title": CONFIRM_BUTTON_LABEL, "actions": ["press"]}
    return find_reply([button] if matches is None else matches, **{"snapshot": "owner01", **overrides})


class RealOpenPanelLayoutTests(unittest.IsolatedAsyncioTestCase):
    """A real panel's sidebar and file list do not fit in one tree read."""

    ORDER = [DIALOG_INSPECT_TOOL, UI_TREE_TOOL, UI_TREE_TOOL, FIND_TOOL]
    PARTIAL_TREES = (
        ("element limit", {"complete": False, "truncated": True, "stopped_by": "element_limit"}),
        ("depth limit", {"sheet_more_children": 1}),
        ("unreadable file list", {"complete": False, "truncated": True, "stopped_by": "read_error"}),
    )

    def panel(self, partial: Mapping[str, Any], shallow: Any = None, found: Any = None) -> list[dict[str, Any]]:
        return [open_panel_selection_reply(), open_confirm_tree_reply(**partial),
                shallow or shallow_open_panel_reply(), found or open_button_find_reply()]

    async def both(self, responses: list[Any]) -> list[tuple[Any, PanelGenerations]]:
        sync, asynchronous = FakeTransport(responses), FakeAsyncTransport(responses)
        return [(run_confirm(sync), sync), (await run_confirm_async(asynchronous), asynchronous)]

    async def test_finds_the_one_button_below_the_sheet_and_presses_it_once(self) -> None:
        for name, partial in self.PARTIAL_TREES:
            with self.subTest(name):
                closed = dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False)
                for result, transport in await self.both([
                    *self.panel(partial), *self.panel(partial), action_reply(), closed,
                ]):
                    self.assertEqual(result.status, "verified")
                    self.assertEqual([call[0] for call in transport.calls],
                                     [*self.ORDER, *self.ORDER, ACTION_TOOL, DIALOG_INSPECT_TOOL])
                    self.assertEqual(transport.calls[2][1], {"app": APP, "root": OWNER_REF, "max_depth": 1})
                    self.assertEqual(transport.calls[3][1], {
                        "app": APP, "role": "AXButton", "text": CONFIRM_BUTTON_LABEL, "exact": True, "root": SHEET_REF,
                    })
                    self.assertEqual(transport.calls[8][1],
                                     {"app": APP, "ref": CONFIRM_BUTTON_REF, "action": "press"})

    async def test_unclear_panel_or_button_is_never_pressed(self) -> None:
        button = {"role": "AXButton", "ref": CONFIRM_BUTTON_REF, "title": CONFIRM_BUTTON_LABEL, "actions": ["press"]}
        sheet = {"role": "AXSheet", "ref": SHEET_REF, "actions": []}
        for name, shallow, found, status in (
            ("no sheet", shallow_open_panel_reply(sheets=[]), None, "visual_handoff"),
            ("two sheets", shallow_open_panel_reply(sheets=[sheet, {**sheet, "ref": "owner01.8"}]), None,
             "visual_handoff"),
            ("partial window", shallow_open_panel_reply(complete=False, truncated=True, stopped_by="read_error"), None,
             "visual_handoff"),
            ("another app's tree", shallow_open_panel_reply(app="OTHER_SYNTHETIC_APP"), None, "needs_review"),
            ("no button", None, open_button_find_reply([]), "visual_handoff"),
            ("two buttons", None, open_button_find_reply([button, {**button, "ref": "owner01.8"}]), "visual_handoff"),
            ("button without press", None, open_button_find_reply([{**button, "actions": []}]), "visual_handoff"),
            ("button without a ref", None, open_button_find_reply([{**button, "ref": None}]), "visual_handoff"),
            ("the sheet itself", None, open_button_find_reply([{**button, "ref": SHEET_REF}]), "visual_handoff"),
            ("partial search", None, open_button_find_reply(complete=False, stopped_by="element_limit"),
             "visual_handoff"),
            ("another snapshot", None, open_button_find_reply([], snapshot="fresh01"), "needs_review"),
            ("failed search", None, tool_error("TIMEOUT"), "visual_handoff"),
        ):
            with self.subTest(name):
                for result, transport in await self.both(self.panel({"sheet_more_children": 1}, shallow, found)):
                    self.assertEqual(result.status, status)
                    self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))

    async def test_a_panel_that_changes_between_the_two_reads_is_not_pressed(self) -> None:
        partial = {"sheet_more_children": 1}
        moved = {"role": "AXButton", "ref": "owner01.8", "title": CONFIRM_BUTTON_LABEL, "actions": ["press"]}
        for second in (self.panel(partial, shallow_open_panel_reply(sheet={"description": "changed"})),
                       self.panel(partial, None, open_button_find_reply([moved]))):
            for result, transport in await self.both([*self.panel(partial), *second]):
                self.assertEqual(result.status, "needs_review")
                self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))


class RealPanelCancelTests(unittest.IsolatedAsyncioTestCase):
    """A real panel's sheet offers no cancel action, so its Cancel button is pressed."""

    SHEET = {"role": "AXSheet", "ref": SHEET_REF, "actions": ["raise"], "more_children": 10}
    BUTTON = {"role": "AXButton", "ref": CONFIRM_BUTTON_REF, "title": "Cancel", "actions": ["press"]}

    def panel(self, found: Any = None, *, kind: str = "save_panel", complete: bool = False) -> list[dict[str, Any]]:
        full = tree_reply(sheets=[self.SHEET]) if complete else tree_reply(
            sheets=[self.SHEET], complete=False, truncated=True, stopped_by="read_error")
        return [dialog_reply(panel_kind=kind), full, tree_reply(sheets=[self.SHEET]),
                found or open_button_find_reply([self.BUTTON])]

    async def both(self, responses: list[Any], **arguments: Any) -> list[tuple[Any, PanelGenerations]]:
        sync, asynchronous = FakeTransport(responses), FakeAsyncTransport(responses)
        return [(run_cancel(sync, **arguments), sync), (await run_cancel_async(asynchronous, **arguments), asynchronous)]

    async def test_presses_the_named_button_once_and_reads_the_closed_panel(self) -> None:
        closed = dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False)
        for kind in ("open_panel", "save_panel"):
            for complete in (False, True):
                with self.subTest(kind=kind, complete=complete):
                    panel = self.panel(kind=kind, complete=complete)
                    for result, transport in await self.both(
                            [*panel, *panel, action_reply(), closed], expected_panel_kind=kind, cancel_button_label="Cancel"):
                        self.assertEqual((result.status, result.verified), ("verified", True))
                        self.assertEqual([call[1] for call in transport.calls if call[0] == ACTION_TOOL],
                                         [{"app": APP, "ref": CONFIRM_BUTTON_REF, "action": "press"}])
                        self.assertEqual(transport.calls[3][1], {
                            "app": APP, "role": "AXButton", "text": "Cancel", "exact": True, "root": SHEET_REF})
                        self.assertEqual(transport.responses, [])

    async def test_nothing_is_pressed_without_one_steady_named_button(self) -> None:
        moved = open_button_find_reply([{**self.BUTTON, "ref": "owner01.8"}])
        label = {"cancel_button_label": "Cancel"}
        for name, responses, arguments, status in (
            ("no label", self.panel(complete=True)[:2], {}, "visual_handoff"),
            ("no button", self.panel(open_button_find_reply([])), label, "visual_handoff"),
            ("two buttons", self.panel(open_button_find_reply([self.BUTTON, {**self.BUTTON, "ref": "owner01.8"}])),
             label, "visual_handoff"),
            ("another button", self.panel(open_button_find_reply([{**self.BUTTON, "title": "Save"}])), label,
             "visual_handoff"),
            ("changed panel", [*self.panel(), *self.panel(moved)], label, "needs_review"),
            ("another panel kind", [dialog_reply(panel_kind="open_panel")], label, "needs_review"),
        ):
            with self.subTest(name):
                for result, transport in await self.both(
                        responses, **{"expected_panel_kind": "save_panel", **arguments}):
                    self.assertEqual(result.status, status)
                    self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))

    async def test_an_unclear_press_is_not_repeated(self) -> None:
        panel = self.panel()
        still_open = dialog_reply(panel_kind="save_panel")
        for result, transport in await self.both(
                [*panel, *panel, TimeoutError(), still_open],
                expected_panel_kind="save_panel", cancel_button_label="Cancel"):
            self.assertEqual(result.status, "outcome_unknown")
            self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    def test_invalid_labels_make_no_calls(self) -> None:
        transport = FakeTransport([])
        for label in ("", " Cancel", "Can\ncel", "x" * 201, True, "\ud800"):
            with self.subTest(label=label), self.assertRaises(NativeDialogCancelWorkflowInputError):
                run_cancel(transport, cancel_button_label=label)
        self.assertEqual(transport.calls, [])


class WindowButtonChangeTests(unittest.TestCase):
    """macOS adds and drops an empty group in the window's zoom button while the panel stays the same."""

    @staticmethod
    def around(response: Mapping[str, Any], *, group: bool) -> dict[str, Any]:
        changed = json.loads(json.dumps(response))
        zoom = {"role": "AXButton", "description": "zoom", **({"children": [{"role": "AXGroup"}]} if group else {})}
        changed["structuredContent"]["tree"]["children"].append(zoom)
        refresh_content(changed)
        return changed

    def pair(self, response: Mapping[str, Any]) -> list[dict[str, Any]]:
        return [self.around(response, group=False), self.around(response, group=True)]

    def test_only_the_panel_has_to_stay_the_same(self) -> None:
        closed = dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False)
        save = dialog_reply(panel_kind="save_panel")
        old, new = self.pair(real_save_panel_tree_reply(value="old.txt"))
        written = self.around(real_save_panel_tree_reply(value=EXPECTED_BASENAME), group=False)
        named = self.pair(real_save_panel_tree_reply(value=EXPECTED_BASENAME))
        opened = self.pair(open_confirm_tree_reply())
        cancelled = self.pair(tree_reply())
        selected = open_panel_selection_reply()
        for name, workflow, responses in (
            ("save name", run_save_panel, [save, old, save, new, action_reply(), written]),
            ("save", run_save_confirm, [save, named[0], save, named[1], action_reply(), closed]),
            ("open", run_confirm, [selected, opened[0], selected, opened[1], action_reply(), closed]),
            ("cancel", run_cancel, [dialog_reply(), cancelled[0], dialog_reply(), cancelled[1], action_reply(), closed]),
        ):
            with self.subTest(name):
                transport = FakeTransport(responses)
                self.assertEqual(workflow(transport).status, "verified")
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)


class RealSavePanelLayoutTests(unittest.TestCase):
    def test_the_text_before_an_unlabelled_field_names_it(self) -> None:
        name = FakeTransport([
            dialog_reply(panel_kind="save_panel"), real_save_panel_tree_reply(value="old.txt"),
            dialog_reply(panel_kind="save_panel"), real_save_panel_tree_reply(value="old.txt"),
            action_reply(), real_save_panel_tree_reply(value=EXPECTED_BASENAME),
        ])
        self.assertEqual(run_save_panel(name).status, "verified")
        self.assertEqual([call[1]["ref"] for call in name.calls if call[0] == ACTION_TOOL], [SAVE_FILENAME_FIELD_REF])

        save = FakeTransport([
            dialog_reply(panel_kind="save_panel"), real_save_panel_tree_reply(value=EXPECTED_BASENAME),
            dialog_reply(panel_kind="save_panel"), real_save_panel_tree_reply(value=EXPECTED_BASENAME),
            action_reply(), dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])
        self.assertEqual(run_save_confirm(save).status, "verified")
        self.assertEqual([call[1]["ref"] for call in save.calls if call[0] == ACTION_TOOL], [SAVE_CONFIRM_BUTTON_REF])

    def test_a_text_names_only_the_next_field_without_its_own_label(self) -> None:
        between = {"role": "AXButton", "ref": "owner01.6", "title": "Other", "actions": ["press"]}
        second = {"role": "AXTextField", "ref": "owner01.7", "title": SAVE_FILENAME_FIELD_LABEL, "value": "",
                  "actions": ["set_value"]}
        cases = (
            ("the tag field has its own label", {"expected_filename_field_label": "Tags:"}, None),
            ("another element in between", {}, [between]),
            ("two fields carry the label", {}, [second, {"role": "AXStaticText", "value": SAVE_FILENAME_FIELD_LABEL}]),
        )
        for label, overrides, before_field in cases:
            with self.subTest(label):
                transport = FakeTransport([
                    dialog_reply(panel_kind="save_panel"),
                    real_save_panel_tree_reply(value="old.txt", before_field=before_field),
                ])
                self.assertEqual(run_save_panel(transport, **overrides).status, "visual_handoff")
                self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))


def expanded_save_panel_reply(*, value: str, **overrides: Any) -> dict[str, Any]:
    """An expanded macOS 27.3 save panel read with max_depth 3: its sidebar and file browser stay closed."""

    split = {"role": "AXSplitGroup", "children": [
        {"role": "AXScrollArea", "ref": "owner01.20", "actions": ["focus"], "more_children": 2},
        {"role": "AXSplitGroup", "ref": "owner01.21", "actions": [], "more_children": 1},
        {"role": "AXTextField", "ref": "owner01.22", "actions": ["set_value"], "more_children": 1},
        {"role": "AXStaticText", "value": SAVE_FILENAME_FIELD_LABEL},
        {"role": "AXTextField", "ref": SAVE_FILENAME_FIELD_REF, "value": value, "actions": ["set_value"],
         **overrides.pop("field", {})},
        *overrides.pop("extra", []),
        {"role": "AXButton", "ref": SAVE_CONFIRM_BUTTON_REF, "title": SAVE_CONFIRM_BUTTON_LABEL,
         "actions": ["press"], **overrides.pop("button", {})},
    ], **overrides.pop("split", {})}
    children = [split]
    if overrides.pop("button_elsewhere", False):
        children.append({"role": "AXGroup", "children": [split["children"].pop()]})
    return tree_reply(sheets=[{
        "role": "AXSheet", "ref": SHEET_REF, "actions": ["raise"], "children": children,
    }], owner_ref=OWNER_REF, **overrides)


class ExpandedSavePanelLayoutTests(unittest.IsolatedAsyncioTestCase):
    """The file browser of an expanded panel cannot be read whole; the panel's own controls can."""

    PARTIAL = {"complete": False, "truncated": True, "stopped_by": "read_error"}
    CLOSED = dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False)

    def reads(self, value: str, **shallow: Any) -> list[dict[str, Any]]:
        return [expanded_save_panel_reply(value=value, **self.PARTIAL),
                expanded_save_panel_reply(value=value, **shallow)]

    async def both(self, name: str, responses: list[Any]) -> list[tuple[Any, Any]]:
        run, run_async = {"name": (run_save_panel, run_save_panel_async),
                          "save": (run_save_confirm, run_save_confirm_async)}[name]
        sync, asynchronous = FakeTransport(responses), FakeAsyncTransport(responses)
        return [(run(sync), sync), (await run_async(asynchronous), asynchronous)]

    async def test_sets_the_name_and_presses_save_once(self) -> None:
        panel = dialog_reply(panel_kind="save_panel")
        for step, responses, ref in (
            ("name", [panel, *self.reads("old.txt"), panel, *self.reads("old.txt"), action_reply(),
                      *self.reads(EXPECTED_BASENAME)], SAVE_FILENAME_FIELD_REF),
            ("save", [panel, *self.reads(EXPECTED_BASENAME), panel, *self.reads(EXPECTED_BASENAME), action_reply(),
                      self.CLOSED], SAVE_CONFIRM_BUTTON_REF),
        ):
            for result, transport in await self.both(step, responses):
                with self.subTest(step):
                    self.assertEqual(result.status, "verified")
                    self.assertEqual(len(transport.calls), len(responses))
                    self.assertEqual(transport.calls[2][1], {"app": APP, "root": OWNER_REF, "max_depth": 3})
                    self.assertEqual([call[1]["ref"] for call in transport.calls if call[0] == ACTION_TOOL], [ref])

    async def test_unclear_controls_are_never_used(self) -> None:
        second = {"role": "AXTextField", "ref": "owner01.30", "title": SAVE_FILENAME_FIELD_LABEL, "value": "",
                  "actions": ["set_value"]}
        button = {"role": "AXButton", "ref": "owner01.31", "title": SAVE_CONFIRM_BUTTON_LABEL, "actions": ["press"]}
        for step, name, shallow in (
            ("name", "still partial", self.PARTIAL),
            ("name", "two fields", {"extra": [second]}),
            ("name", "field not fully read", {"field": {"more_children": 1}}),
            ("name", "controls left out", {"split": {"more_children": 1}}),
            ("save", "still partial", self.PARTIAL),
            ("save", "two buttons", {"extra": [button]}),
            ("save", "button in another group", {"button_elsewhere": True}),
            ("save", "button not fully read", {"button": {"more_children": 1}}),
            ("save", "controls left out", {"split": {"more_children": 1}}),
        ):
            for result, transport in await self.both(step, [
                dialog_reply(panel_kind="save_panel"), *self.reads(EXPECTED_BASENAME, **shallow),
            ]):
                with self.subTest(step=step, name=name):
                    self.assertEqual(result.status, "visual_handoff")
                    self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))

    async def test_another_name_is_not_saved(self) -> None:
        for result, transport in await self.both("save", [
            dialog_reply(panel_kind="save_panel"), *self.reads("other.txt"),
        ]):
            self.assertEqual(result.status, "needs_review")
            self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))


class NativeSavePanelBasenameWorkflowTests(unittest.TestCase):
    def test_sync_success_requires_stable_owner_bound_panel_and_verifies_once(self) -> None:
        transport = FakeTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            action_reply(), save_panel_tree_reply(value=EXPECTED_BASENAME),
        ])

        result = run_save_panel(transport)

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.action_attempted)
        self.assertTrue(result.observed)
        self.assertTrue(result.verified)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL,
            UI_TREE_TOOL, ACTION_TOOL, UI_TREE_TOOL,
        ])
        self.assertEqual(transport.calls[4][1], {
            "app": APP, "ref": SAVE_FILENAME_FIELD_REF, "action": "set_value",
            "value": EXPECTED_BASENAME, "background": True,
        })
        self.assertEqual(transport.calls[-1][1], {"app": APP, "root": OWNER_REF})
        encoded = json.dumps(result.as_dict(), sort_keys=True)
        self.assertNotIn(EXPECTED_BASENAME, encoded)
        self.assertNotIn(SAVE_FILENAME_FIELD_REF, encoded)
        self.assertNotIn(OWNER_REF, encoded)

    def test_wrong_panel_owner_tree_or_field_evidence_fails_before_action(self) -> None:
        duplicate = {
            "role": "AXTextField", "title": SAVE_FILENAME_FIELD_LABEL,
            "description": "", "value": "private.txt", "ref": "owner01.4",
            "actions": ["set_value"],
        }
        cases = (
            ("wrong panel", [dialog_reply(panel_kind="open_panel")], "needs_review"),
            ("wrong owner", [dialog_reply(owner_match=False)], "needs_review"),
            ("unavailable dialog", [dialog_reply(status="unavailable", surface_kind="unknown",
                                                   panel_kind="unknown", owner_match=None)], "visual_handoff"),
            ("incomplete tree", [dialog_reply(panel_kind="save_panel"),
                                  save_panel_tree_reply(complete=False)], "visual_handoff"),
            ("duplicate field", [dialog_reply(panel_kind="save_panel"),
                                  save_panel_tree_reply(extra_fields=[duplicate])], "visual_handoff"),
            ("missing field", [dialog_reply(panel_kind="save_panel"),
                                save_panel_tree_reply(field_label="Other")], "visual_handoff"),
            ("unsupported action", [dialog_reply(panel_kind="save_panel"),
                                     save_panel_tree_reply(field_actions=["press"])], "visual_handoff"),
        )
        for label, responses, expected_status in cases:
            with self.subTest(label=label):
                transport = FakeTransport(responses)
                result = run_save_panel(transport)
                self.assertEqual(result.status, expected_status)
                self.assertFalse(result.action_attempted)
                self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))
                if expected_status == "visual_handoff":
                    self.assertEqual(result.fallback, VISUAL_FALLBACK)
                    self.assertEqual(result.fallback_guidance, DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE)
                    self.assertTrue(result.fallback_guidance.endswith("Never press Save."))
                    rendered = json.dumps(result.as_dict())
                    for private in (EXPECTED_BASENAME, SAVE_FILENAME_FIELD_LABEL, OWNER_REF, SHEET_REF):
                        self.assertNotIn(private, rendered)

    def test_pre_dispatch_drift_invalid_input_and_cancellation_fail_closed(self) -> None:
        drift = FakeTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="one.txt"),
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="two.txt"),
        ])
        result = run_save_panel(drift)
        self.assertEqual(result.status, "visual_handoff")
        self.assertEqual(result.fallback, VISUAL_FALLBACK)
        self.assertFalse(any(call[0] == ACTION_TOOL for call in drift.calls))

        untouched = FakeTransport([])
        for basename in ("", ".", "..", "folder/file.txt", r"folder\file.txt", " name.txt"):
            with self.subTest(basename=basename):
                with self.assertRaises(NativeSavePanelBasenameWorkflowInputError):
                    run_save_panel(untouched, expected_basename=basename)
        with self.assertRaises(NativeSavePanelBasenameWorkflowInputError):
            run_save_panel(untouched, expected_filename_field_label="")
        with self.assertRaises(NativeSavePanelBasenameWorkflowInputError):
            run_save_panel(untouched, request_timeout_seconds=float("inf"))
        result = run_save_panel(untouched, cancelled=lambda: True)
        self.assertEqual(result.status, "cancelled")
        self.assertEqual(untouched.calls, [])

    def test_action_uncertainty_gets_exactly_one_tree_observation(self) -> None:
        cases = (
            (RuntimeError("private raw error"), EXPECTED_BASENAME, "verified"),
            (tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer set_value now; no action was sent.",
            ), "old.txt", "visual_handoff"),
            (action_reply(), "other.txt", "outcome_unknown"),
            (tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer set_value now; no action was sent.",
            ), EXPECTED_BASENAME, "outcome_unknown"),
            (tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="set_value is refused for password fields; no value was changed.",
            ), "old.txt", "outcome_unknown"),
        )
        for action_response, readback_value, expected_status in cases:
            with self.subTest(expected_status=expected_status):
                transport = FakeTransport([
                    dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
                    dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
                    action_response, save_panel_tree_reply(value=readback_value),
                ])
                result = run_save_panel(transport)
                self.assertEqual(result.status, expected_status)
                self.assertTrue(result.action_attempted)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)
                self.assertEqual(sum(call[0] == UI_TREE_TOOL for call in transport.calls), 3)
                self.assertEqual([call[0] for call in transport.calls][-1], UI_TREE_TOOL)
                self.assertNotIn("private raw error", json.dumps(result.as_dict()))
                if expected_status == "visual_handoff":
                    self.assertEqual(result.fallback, VISUAL_FALLBACK)
                    self.assertEqual(result.fallback_guidance, DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE)
                    self.assertTrue(result.observed)
                else:
                    self.assertIsNone(result.fallback)


class AsyncNativeSavePanelBasenameWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_success_uses_same_stability_gate_and_one_readback(self) -> None:
        transport = FakeAsyncTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            action_reply(), save_panel_tree_reply(value=EXPECTED_BASENAME),
        ])

        result = await run_save_panel_async(transport)

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.verified)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL,
            UI_TREE_TOOL, ACTION_TOOL, UI_TREE_TOOL,
        ])
        self.assertEqual(transport.calls[4][1]["action"], "set_value")

    async def test_async_pre_dispatch_evidence_gap_returns_private_visual_guidance(self) -> None:
        transport = FakeAsyncTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(complete=False),
        ])

        result = await run_save_panel_async(transport)

        self.assertEqual(result.status, "visual_handoff")
        self.assertFalse(result.action_attempted)
        self.assertEqual(result.fallback, VISUAL_FALLBACK)
        self.assertEqual(result.fallback_guidance, DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE)
        for required in ("background:true", "screenshot_id", "inspect a fresh screenshot after every action",
                         "Never press Save"):
            self.assertIn(required, result.fallback_guidance)
        rendered = json.dumps(result.as_dict()) + repr(result)
        for private in (EXPECTED_BASENAME, SAVE_FILENAME_FIELD_LABEL, OWNER_REF, SHEET_REF):
            self.assertNotIn(private, rendered)
        self.assertEqual([call[0] for call in transport.calls], [DIALOG_INSPECT_TOOL, UI_TREE_TOOL])

    async def test_async_exact_unsupported_action_hands_off_only_after_unchanged_readback(self) -> None:
        transport = FakeAsyncTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer set_value now; no action was sent.",
            ),
            save_panel_tree_reply(value="old.txt"),
        ])

        result = await run_save_panel_async(transport)

        self.assertEqual(result.status, "visual_handoff")
        self.assertTrue(result.action_attempted)
        self.assertTrue(result.observed)
        self.assertEqual(result.fallback, VISUAL_FALLBACK)
        self.assertEqual(result.fallback_guidance, DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE)
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)
        self.assertEqual([call[0] for call in transport.calls][-1], UI_TREE_TOOL)

    async def test_async_cancel_before_call_and_during_action_never_retry(self) -> None:
        untouched = FakeAsyncTransport([])
        cancelled = await run_save_panel_async(untouched, cancelled=lambda: True)
        self.assertEqual(cancelled.status, "cancelled")
        self.assertEqual(untouched.calls, [])

        transport = CancelableActionTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            save_panel_tree_reply(value=EXPECTED_BASENAME),
        ])
        task = asyncio.create_task(run_save_panel_async(transport))
        await asyncio.wait_for(transport.action_started.wait(), timeout=1.0)
        task.cancel()
        result = await task

        self.assertEqual(result.status, "cancelled")
        self.assertTrue(result.action_attempted)
        self.assertTrue(result.observed)
        self.assertFalse(result.verified)
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)
        self.assertEqual(sum(call[0] == UI_TREE_TOOL for call in transport.calls), 3)
        self.assertEqual([call[0] for call in transport.calls][-1], UI_TREE_TOOL)


class NativeSavePanelConfirmWorkflowTests(unittest.TestCase):
    def test_sync_confirm_authorized_exact_stable_tree_and_only_panel_closure(self) -> None:
        transport = FakeTransport([
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            action_reply(), dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])

        result = run_save_confirm(transport)

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.panel_closed)
        self.assertTrue(result.verified)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL,
            UI_TREE_TOOL, ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        self.assertEqual(transport.calls[0][1]["include_filenames"], False)
        self.assertEqual(transport.calls[2][1]["include_filenames"], False)
        self.assertEqual(transport.calls[-1][1]["include_filenames"], False)
        self.assertEqual(transport.calls[4][1], {
            "app": APP, "ref": SAVE_CONFIRM_BUTTON_REF, "action": "press", "background": True,
        })
        encoded = json.dumps(result.as_dict(), sort_keys=True)
        for private in (
            EXPECTED_BASENAME, SAVE_FILENAME_FIELD_LABEL, SAVE_CONFIRM_BUTTON_LABEL,
            OWNER_REF, SHEET_REF, SAVE_FILENAME_FIELD_REF, SAVE_CONFIRM_BUTTON_REF,
        ):
            self.assertNotIn(private, encoded)
        self.assertNotIn("saved", encoded.lower())

    def test_exact_authorization_is_checked_before_any_transport_call(self) -> None:
        transport = FakeTransport([])
        for authorization in (False, 1, None, "true"):
            with self.subTest(authorization=authorization):
                with self.assertRaises(NativeSavePanelConfirmWorkflowInputError):
                    run_save_confirm(transport, confirm_save=authorization)
        self.assertEqual(transport.calls, [])

    def test_invalid_save_button_labels_are_rejected_before_transport(self) -> None:
        invalid_labels = (
            ("empty", ""),
            ("whitespace", "   "),
            ("control", "Save\u0001Now"),
            ("nul", "Save\u0000Now"),
            ("over_bound", "S" * 201),
            ("invalid_unicode", "\ud800"),
        )
        for label_kind, label in invalid_labels:
            with self.subTest(label_kind=label_kind):
                transport = FakeTransport([])
                with self.assertRaises(NativeSavePanelConfirmWorkflowInputError):
                    run_save_confirm(transport, save_button_label=label)
                self.assertEqual(transport.calls, [])

    def test_wrong_panel_owner_field_value_or_tree_evidence_fails_closed(self) -> None:
        duplicate_field = {
            "role": "AXTextField", "title": SAVE_FILENAME_FIELD_LABEL,
            "description": "", "value": EXPECTED_BASENAME, "ref": "owner01.5",
            "actions": ["set_value"],
        }
        duplicate_button = {
            "role": "AXButton", "title": SAVE_CONFIRM_BUTTON_LABEL,
            "description": "", "ref": "owner01.5", "actions": ["press"],
        }
        cases = (
            ("wrong panel", [dialog_reply(panel_kind="open_panel")], "needs_review"),
            ("wrong owner", [dialog_reply(owner_match=False)], "needs_review"),
            ("tree owner mismatch", [dialog_reply(panel_kind="save_panel"),
                                      save_confirm_tree_reply(root="other01.1")], "needs_review"),
            ("wrong basename", [dialog_reply(panel_kind="save_panel"),
                                save_confirm_tree_reply(value="other.txt")], "needs_review"),
            ("incomplete tree", [dialog_reply(panel_kind="save_panel"),
                                 save_confirm_tree_reply(complete=False)], "visual_handoff"),
            ("missing field", [dialog_reply(panel_kind="save_panel"),
                               save_confirm_tree_reply(field_label="Other")], "visual_handoff"),
            ("duplicate field", [dialog_reply(panel_kind="save_panel"),
                                 save_confirm_tree_reply(extra_fields=[duplicate_field])], "visual_handoff"),
            ("missing button", [dialog_reply(panel_kind="save_panel"),
                                save_confirm_tree_reply(button_label="Other")], "visual_handoff"),
            ("duplicate button", [dialog_reply(panel_kind="save_panel"),
                                  save_confirm_tree_reply(extra_buttons=[duplicate_button])], "visual_handoff"),
            ("unsupported press", [dialog_reply(panel_kind="save_panel"),
                                   save_confirm_tree_reply(button_actions=["cancel"])], "visual_handoff"),
        )
        for label, responses, expected_status in cases:
            with self.subTest(label=label):
                transport = FakeTransport(responses)
                result = run_save_confirm(transport)
                self.assertEqual(result.status, expected_status)
                self.assertFalse(result.action_attempted)
                self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))
                if expected_status == "visual_handoff":
                    self.assertEqual(result.fallback, VISUAL_FALLBACK)
                    self.assertEqual(result.fallback_guidance, DIALOG_SAVE_CONFIRM_VISUAL_GUIDANCE)

    def test_tree_drift_before_press_hands_off_without_action(self) -> None:
        transport = FakeTransport([
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(button_ref="owner01.5"),
        ])

        result = run_save_confirm(transport)

        self.assertEqual(result.status, "visual_handoff")
        self.assertEqual(result.fallback, VISUAL_FALLBACK)
        self.assertFalse(result.action_attempted)
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    def test_multiple_direct_sheets_hands_off_without_press(self) -> None:
        transport = FakeTransport([
            dialog_reply(panel_kind="save_panel"),
            save_confirm_tree_reply(extra_sheets=[{
                "role": "AXSheet", "ref": "owner01.6", "actions": ["cancel"],
            }]),
        ])

        result = run_save_confirm(transport)

        self.assertEqual(result.status, "visual_handoff")
        self.assertEqual(result.fallback, VISUAL_FALLBACK)
        self.assertFalse(result.action_attempted)
        self.assertEqual([call[0] for call in transport.calls], [DIALOG_INSPECT_TOOL, UI_TREE_TOOL])
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 0)

    def test_after_press_has_one_readback_and_never_retries_overwrite_confirmation(self) -> None:
        cases = (
            (action_reply(), dialog_reply(panel_kind="save_panel"), "outcome_unknown", None),
            (tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
             dialog_reply(panel_kind="save_panel"), "outcome_unknown", None),
            (tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer press now; no action was sent.",
            ), dialog_reply(panel_kind="save_panel"), "visual_handoff", VISUAL_FALLBACK),
            (tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer press now.",
            ), dialog_reply(panel_kind="save_panel"), "outcome_unknown", None),
            (action_reply(), dialog_reply(panel_kind="generic"), "outcome_unknown", None),
            (tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
             dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
             "verified", None),
        )
        for action_response, readback, expected_status, expected_fallback in cases:
            with self.subTest(expected_status=expected_status, expected_fallback=expected_fallback):
                transport = FakeTransport([
                    dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                    dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                    action_response, readback,
                ])
                result = run_save_confirm(transport)
                self.assertEqual(result.status, expected_status)
                self.assertEqual(result.fallback, expected_fallback)
                self.assertTrue(result.action_attempted)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)
                self.assertEqual(sum(call[0] == DIALOG_INSPECT_TOOL for call in transport.calls), 3)
                self.assertEqual(transport.calls[-1][0], DIALOG_INSPECT_TOOL)

    def test_pre_action_timeout_has_no_handoff(self) -> None:
        transport = FakeTransport([TimeoutError()])

        result = run_save_confirm(transport)

        self.assertEqual(result.status, "outcome_unknown")
        self.assertIsNone(result.fallback)
        self.assertFalse(result.action_attempted)
        self.assertEqual([call[0] for call in transport.calls], [DIALOG_INSPECT_TOOL])


class AsyncNativeSavePanelConfirmWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_authorized_success_and_exact_save_action(self) -> None:
        transport = FakeAsyncTransport([
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            action_reply(), dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])

        result = await run_save_confirm_async(transport)

        self.assertEqual(result.status, "verified")
        self.assertTrue(result.panel_closed)
        self.assertEqual(transport.calls[4][1], {
            "app": APP, "ref": SAVE_CONFIRM_BUTTON_REF, "action": "press", "background": True,
        })
        self.assertEqual([call[0] for call in transport.calls].count(ACTION_TOOL), 1)

    async def test_async_evidence_handoff_and_unsupported_press(self) -> None:
        evidence = FakeAsyncTransport([
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(complete=False),
        ])
        evidence_result = await run_save_confirm_async(evidence)
        self.assertEqual(evidence_result.status, "visual_handoff")
        self.assertFalse(evidence_result.action_attempted)
        self.assertEqual(evidence_result.fallback, VISUAL_FALLBACK)
        self.assertEqual(evidence_result.fallback_guidance, DIALOG_SAVE_CONFIRM_VISUAL_GUIDANCE)
        for required in ("background:true", "screenshot_id", "press any other control",
                         "second overwrite confirmation"):
            self.assertIn(required, evidence_result.fallback_guidance)
        for private in (EXPECTED_BASENAME, SAVE_FILENAME_FIELD_LABEL, SAVE_CONFIRM_BUTTON_LABEL, OWNER_REF):
            self.assertNotIn(private, json.dumps(evidence_result.as_dict()))
        self.assertEqual([call[0] for call in evidence.calls], [DIALOG_INSPECT_TOOL, UI_TREE_TOOL])

        unsupported = FakeAsyncTransport([
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            tool_error(
                "ACTION_UNSUPPORTED", delivered=False,
                message="The element does not offer press now; no action was sent.",
            ), dialog_reply(panel_kind="save_panel"),
        ])
        unsupported_result = await run_save_confirm_async(unsupported)
        self.assertEqual(unsupported_result.status, "visual_handoff")
        self.assertEqual(unsupported_result.fallback, VISUAL_FALLBACK)
        self.assertTrue(unsupported_result.action_attempted)
        self.assertEqual([call[0] for call in unsupported.calls].count(ACTION_TOOL), 1)
        self.assertEqual(unsupported.calls[-1][0], DIALOG_INSPECT_TOOL)

    async def test_async_cancellation_readback_has_no_fallback_or_retry(self) -> None:
        untouched = FakeAsyncTransport([])
        cancelled = await run_save_confirm_async(untouched, cancelled=lambda: True)
        self.assertEqual(cancelled.status, "cancelled")
        self.assertEqual(untouched.calls, [])

        transport = CancelableActionTransport([
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            dialog_reply(panel_kind="save_panel"),
        ])
        task = asyncio.create_task(run_save_confirm_async(transport))
        await asyncio.wait_for(transport.action_started.wait(), timeout=1.0)
        task.cancel()
        result = await task

        self.assertEqual(result.status, "cancelled")
        self.assertTrue(result.action_attempted)
        self.assertFalse(result.verified)
        self.assertIsNone(result.fallback)
        self.assertEqual([call[0] for call in transport.calls].count(ACTION_TOOL), 1)
        self.assertEqual(transport.calls[-1][0], DIALOG_INSPECT_TOOL)


class NativeOpenPanelReceiverReceiptWorkflowTests(unittest.TestCase):
    def test_sync_synthetic_receiver_receipt_runs_once_after_panel_closure(self) -> None:
        receiver_state = {
            "receipt_present": True,
            "raw_receiver_data": "SYNTHETIC_RECEIVER_PAYLOAD_SENTINEL",
            "path": "/SYNTHETIC_RECEIVER_PATH_SENTINEL/item.txt",
        }
        observer = SyntheticReceiverStateObserver(receiver_state)
        transport = FakeTransport(confirmed_open_panel_responses())

        result = run_confirm_with_receiver(transport, observer)

        self.assertEqual(result.status, "receiver_verified")
        self.assertEqual(result.panel_status, "verified")
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, True)
        self.assertEqual(observer.calls, 1)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        rendered = json.dumps(result.as_dict()) + repr(result)
        for secret in (
            EXPECTED_BASENAME, receiver_state["raw_receiver_data"], receiver_state["path"],
        ):
            self.assertNotIn(secret, rendered)

    def test_sync_false_exception_and_malformed_receipts_are_distinguished_safely(self) -> None:
        false_observer = SyntheticReceiverStateObserver({"receipt_present": False})
        false_result = run_confirm_with_receiver(
            FakeTransport(confirmed_open_panel_responses()), false_observer,
        )
        self.assertEqual(false_result.status, "receiver_not_confirmed")
        self.assertTrue(false_result.panel_confirmed)
        self.assertIs(false_result.receiver_verified, False)
        self.assertEqual(false_observer.calls, 1)

        exception_secret = "SYNTHETIC_OBSERVER_EXCEPTION_DETAILS_SENTINEL"
        def raises_with_private_details() -> bool:
            raise RuntimeError(exception_secret)

        calls = [0]
        def observed_exception() -> bool:
            calls[0] += 1
            return raises_with_private_details()

        exception_result = run_confirm_with_receiver(
            FakeTransport(confirmed_open_panel_responses()), observed_exception,
        )
        self.assertEqual(exception_result.status, "outcome_unknown")
        self.assertTrue(exception_result.panel_confirmed)
        self.assertIsNone(exception_result.receiver_verified)
        self.assertEqual(calls[0], 1)
        self.assertNotIn(exception_secret, json.dumps(exception_result.as_dict()) + repr(exception_result))

        for malformed in (1, "yes", [], {"receipt": "SYNTHETIC_RAW_RECEIPT_SENTINEL"}):
            with self.subTest(malformed_type=type(malformed).__name__):
                malformed_calls = [0]

                def returns_malformed(value: Any = malformed) -> Any:
                    malformed_calls[0] += 1
                    return value

                result = run_confirm_with_receiver(
                    FakeTransport(confirmed_open_panel_responses()), returns_malformed,
                )
                self.assertEqual(result.status, "outcome_unknown")
                self.assertTrue(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(malformed_calls[0], 1)
                self.assertNotIn("SYNTHETIC_RAW_RECEIPT_SENTINEL", json.dumps(result.as_dict()))

    def test_sync_never_calls_observer_for_unconfirmed_panel_or_cancellation(self) -> None:
        cases = [
            ("selection mismatch", [open_panel_selection_reply(filename="OTHER.txt")], "needs_review"),
            ("visual handoff", [open_panel_selection_reply(), open_confirm_tree_reply(complete=False)], "visual_handoff"),
            (
                "action outcome unknown",
                [open_panel_selection_reply(), open_confirm_tree_reply(),
                 open_panel_selection_reply(), open_confirm_tree_reply(),
                 tool_error("OUTCOME_UNKNOWN", delivered="unknown"), dialog_reply()],
                "outcome_unknown",
            ),
            (
                "panel remains open",
                [open_panel_selection_reply(), open_confirm_tree_reply(),
                 open_panel_selection_reply(), open_confirm_tree_reply(),
                 success_reply({"delivered": True, "verified": True}), dialog_reply()],
                "outcome_unknown",
            ),
        ]
        for label, responses, expected_status in cases:
            with self.subTest(label=label):
                observer_calls = [0]

                def observer() -> bool:
                    observer_calls[0] += 1
                    return True

                transport = FakeTransport(responses)
                result = run_confirm_with_receiver(transport, observer)
                self.assertEqual(result.status, expected_status)
                self.assertFalse(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(observer_calls[0], 0)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls),
                                 1 if expected_status == "outcome_unknown" and label in {
                                     "action outcome unknown", "panel remains open",
                                 } else 0)

        observer_calls = [0]
        transport = FakeTransport([])
        cancelled = run_confirm_with_receiver(
            transport,
            lambda: observer_calls.__setitem__(0, observer_calls[0] + 1) or True,
            cancelled=lambda: True,
        )
        self.assertEqual(cancelled.status, "cancelled")
        self.assertFalse(cancelled.panel_confirmed)
        self.assertEqual(observer_calls[0], 0)
        self.assertEqual(transport.calls, [])

    def test_sync_cancellation_after_panel_closure_skips_observer(self) -> None:
        observer_calls = [0]
        transport = FakeTransport(confirmed_open_panel_responses())
        result = run_confirm_with_receiver(
            transport,
            lambda: observer_calls.__setitem__(0, observer_calls[0] + 1) or True,
            cancelled=lambda: len(transport.calls) >= 6,
        )

        self.assertEqual(result.status, "cancelled")
        self.assertEqual(result.panel_status, "verified")
        self.assertTrue(result.panel_confirmed)
        self.assertIsNone(result.receiver_verified)
        self.assertEqual(observer_calls[0], 0)

    def test_sync_preserves_receipt_when_cancellation_starts_after_observer(self) -> None:
        cancelled_state = [False]
        observer_calls = [0]

        def observer() -> bool:
            observer_calls[0] += 1
            cancelled_state[0] = True
            return False

        result = run_confirm_with_receiver(
            FakeTransport(confirmed_open_panel_responses()),
            observer,
            cancelled=lambda: cancelled_state[0],
        )

        self.assertEqual(result.status, "receiver_not_confirmed")
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, False)
        self.assertEqual(observer_calls[0], 1)

    def test_observer_bound_contract_and_invalid_input_are_explicit(self) -> None:
        sync_contract = run_native_open_panel_receiver_receipt_workflow.__doc__ or ""
        async_contract = run_native_open_panel_receiver_receipt_workflow_async.__doc__ or ""
        self.assertIn("finite, bounded", sync_contract)
        self.assertIn("request_timeout_seconds bounds only", sync_contract)
        self.assertIn("does not cover the observer", sync_contract)
        self.assertIn("finite, bounded", async_contract)
        self.assertIn("does not cover the", async_contract)
        self.assertIn("awaits it to preserve a strict", async_contract)

        transport = FakeTransport([])
        with self.assertRaises(NativeOpenPanelReceiverReceiptWorkflowInputError):
            run_confirm_with_receiver(transport, None)
        self.assertEqual(transport.calls, [])


class AsyncNativeOpenPanelReceiverReceiptWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def test_pending_task_cancellation_probe_supports_python39_and_preserves_delivery(self) -> None:
        pending_states: list[bool] = []
        cancellation_delivered: list[bool] = []

        async def cancel_current_task() -> bool:
            task = asyncio.current_task()
            self.assertIsNotNone(task)
            task.cancel()
            pending_states.append(_async_task_cancellation_pending())
            try:
                await asyncio.sleep(0)
            except asyncio.CancelledError:
                cancellation_delivered.append(True)
                return True
            return False

        completed = await asyncio.create_task(cancel_current_task())

        self.assertTrue(completed)
        self.assertEqual(pending_states, [True])
        self.assertEqual(cancellation_delivered, [True])

    async def test_async_synthetic_receiver_receipt_runs_once_after_panel_closure(self) -> None:
        receiver_state = {
            "receipt_present": True,
            "raw_receiver_data": "SYNTHETIC_ASYNC_RECEIVER_PAYLOAD_SENTINEL",
            "path": "/SYNTHETIC_ASYNC_RECEIVER_PATH_SENTINEL/item.txt",
        }
        observer_calls = [0]

        async def observer() -> bool:
            observer_calls[0] += 1
            return receiver_state["receipt_present"] is True

        transport = FakeAsyncTransport(confirmed_open_panel_responses())
        result = await run_confirm_with_receiver_async(transport, observer)

        self.assertEqual(result.status, "receiver_verified")
        self.assertEqual(result.panel_status, "verified")
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, True)
        self.assertEqual(observer_calls[0], 1)
        self.assertEqual([call[0] for call in transport.calls], [
            DIALOG_INSPECT_TOOL, UI_TREE_TOOL, DIALOG_INSPECT_TOOL, UI_TREE_TOOL,
            ACTION_TOOL, DIALOG_INSPECT_TOOL,
        ])
        rendered = json.dumps(result.as_dict()) + repr(result)
        for secret in (
            EXPECTED_BASENAME, receiver_state["raw_receiver_data"], receiver_state["path"],
        ):
            self.assertNotIn(secret, rendered)

    async def test_async_false_exception_and_malformed_receipts_map_to_fixed_results(self) -> None:
        false_calls = [0]

        async def false_observer() -> bool:
            false_calls[0] += 1
            return False

        false_result = await run_confirm_with_receiver_async(
            FakeAsyncTransport(confirmed_open_panel_responses()), false_observer,
        )
        self.assertEqual(false_result.status, "receiver_not_confirmed")
        self.assertTrue(false_result.panel_confirmed)
        self.assertIs(false_result.receiver_verified, False)
        self.assertEqual(false_calls[0], 1)

        exception_secret = "SYNTHETIC_ASYNC_OBSERVER_EXCEPTION_DETAILS_SENTINEL"
        exception_calls = [0]

        async def raises_with_private_details() -> bool:
            exception_calls[0] += 1
            raise RuntimeError(exception_secret)

        exception_result = await run_confirm_with_receiver_async(
            FakeAsyncTransport(confirmed_open_panel_responses()), raises_with_private_details,
        )
        self.assertEqual(exception_result.status, "outcome_unknown")
        self.assertTrue(exception_result.panel_confirmed)
        self.assertIsNone(exception_result.receiver_verified)
        self.assertEqual(exception_calls[0], 1)
        self.assertNotIn(exception_secret, json.dumps(exception_result.as_dict()) + repr(exception_result))

        for malformed in (1, "yes", [], {"receipt": "SYNTHETIC_ASYNC_RAW_RECEIPT_SENTINEL"}):
            with self.subTest(malformed_type=type(malformed).__name__):
                malformed_calls = [0]

                async def returns_malformed(value: Any = malformed) -> Any:
                    malformed_calls[0] += 1
                    return value

                result = await run_confirm_with_receiver_async(
                    FakeAsyncTransport(confirmed_open_panel_responses()), returns_malformed,
                )
                self.assertEqual(result.status, "outcome_unknown")
                self.assertTrue(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(malformed_calls[0], 1)
                self.assertNotIn("SYNTHETIC_ASYNC_RAW_RECEIPT_SENTINEL", json.dumps(result.as_dict()))

    async def test_async_never_calls_observer_for_unconfirmed_panel_or_cancellation(self) -> None:
        cases = [
            ("selection mismatch", [open_panel_selection_reply(filename="OTHER.txt")], "needs_review"),
            ("visual handoff", [open_panel_selection_reply(), open_confirm_tree_reply(complete=False)], "visual_handoff"),
            (
                "action outcome unknown",
                [open_panel_selection_reply(), open_confirm_tree_reply(),
                 open_panel_selection_reply(), open_confirm_tree_reply(),
                 tool_error("OUTCOME_UNKNOWN", delivered="unknown"), dialog_reply()],
                "outcome_unknown",
            ),
            (
                "panel remains open",
                [open_panel_selection_reply(), open_confirm_tree_reply(),
                 open_panel_selection_reply(), open_confirm_tree_reply(),
                 success_reply({"delivered": True, "verified": True}), dialog_reply()],
                "outcome_unknown",
            ),
        ]
        for label, responses, expected_status in cases:
            with self.subTest(label=label):
                observer_calls = [0]

                async def observer() -> bool:
                    observer_calls[0] += 1
                    return True

                transport = FakeAsyncTransport(responses)
                result = await run_confirm_with_receiver_async(transport, observer)
                self.assertEqual(result.status, expected_status)
                self.assertFalse(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(observer_calls[0], 0)
                self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls),
                                 1 if expected_status == "outcome_unknown" and label in {
                                     "action outcome unknown", "panel remains open",
                                 } else 0)

        observer_calls = [0]
        transport = FakeAsyncTransport([])
        cancelled = await run_confirm_with_receiver_async(
            transport,
            lambda: observer_calls.__setitem__(0, observer_calls[0] + 1) or True,
            cancelled=lambda: True,
        )
        self.assertEqual(cancelled.status, "cancelled")
        self.assertFalse(cancelled.panel_confirmed)
        self.assertEqual(observer_calls[0], 0)
        self.assertEqual(transport.calls, [])

        observer_calls_after_panel = [0]
        transport_after_panel = FakeAsyncTransport(confirmed_open_panel_responses())
        cancelled_after_panel = await run_confirm_with_receiver_async(
            transport_after_panel,
            lambda: observer_calls_after_panel.__setitem__(0, observer_calls_after_panel[0] + 1) or True,
            cancelled=lambda: len(transport_after_panel.calls) >= 6,
        )
        self.assertEqual(cancelled_after_panel.status, "cancelled")
        self.assertTrue(cancelled_after_panel.panel_confirmed)
        self.assertIsNone(cancelled_after_panel.receiver_verified)
        self.assertEqual(observer_calls_after_panel[0], 0)

    async def test_async_preserves_result_after_observer_starts_even_if_task_is_cancelled(self) -> None:
        observer_started = asyncio.Event()
        finish_observer = asyncio.Event()
        observer_calls = [0]

        async def observer() -> bool:
            observer_calls[0] += 1
            observer_started.set()
            await finish_observer.wait()
            return False

        transport = FakeAsyncTransport(confirmed_open_panel_responses())
        task = asyncio.create_task(run_confirm_with_receiver_async(transport, observer))
        await asyncio.wait_for(observer_started.wait(), timeout=1.0)
        task.cancel()
        await asyncio.sleep(0)
        task.cancel()
        finish_observer.set()
        result = await task

        self.assertEqual(result.status, "receiver_not_confirmed")
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, False)
        self.assertEqual(observer_calls[0], 1)
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    async def test_async_confirmation_cancellation_skips_observer_even_after_closed_readback(self) -> None:
        responses = [
            open_panel_selection_reply(), open_confirm_tree_reply(),
            open_panel_selection_reply(), open_confirm_tree_reply(),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ]
        observer_calls = [0]

        async def observer() -> bool:
            observer_calls[0] += 1
            return True

        transport = CancelableActionTransport(responses)
        task = asyncio.create_task(run_confirm_with_receiver_async(transport, observer))
        await asyncio.wait_for(transport.action_started.wait(), timeout=1.0)
        task.cancel()
        result = await task

        self.assertEqual(result.status, "cancelled")
        self.assertEqual(result.panel_status, "verified")
        self.assertTrue(result.panel_confirmed)
        self.assertIsNone(result.receiver_verified)
        self.assertEqual(observer_calls[0], 0)
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

        transport_raised_cancel = FakeAsyncTransport([
            open_panel_selection_reply(), open_confirm_tree_reply(),
            open_panel_selection_reply(), open_confirm_tree_reply(),
            asyncio.CancelledError(),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])
        transport_cancelled_result = await run_confirm_with_receiver_async(
            transport_raised_cancel, observer,
        )
        self.assertEqual(transport_cancelled_result.status, "cancelled")
        self.assertEqual(transport_cancelled_result.panel_status, "verified")
        self.assertTrue(transport_cancelled_result.panel_confirmed)
        self.assertIsNone(transport_cancelled_result.receiver_verified)
        self.assertEqual(observer_calls[0], 0)

    async def test_async_rejects_non_callable_observer_without_transport_calls(self) -> None:
        transport = FakeAsyncTransport([])
        with self.assertRaises(NativeOpenPanelReceiverReceiptWorkflowInputError):
            await run_confirm_with_receiver_async(transport, None)
        self.assertEqual(transport.calls, [])


class NativeSavePanelReceiverReceiptWorkflowTests(unittest.TestCase):
    def test_sync_true_and_false_receipts_are_fixed_and_private(self) -> None:
        receiver_state = {
            "receipt_present": True,
            "raw_data": "SYNTHETIC_SAVE_RECEIPT_PAYLOAD_SENTINEL",
            "path": "/SYNTHETIC_SAVE_RECEIPT_PATH_SENTINEL/item.txt",
        }
        observer = SyntheticReceiverStateObserver(receiver_state)
        transport = FakeTransport(confirmed_save_panel_responses())

        result = run_save_with_receiver(transport, observer)

        self.assertEqual(result.status, "receiver_verified")
        self.assertEqual(result.panel_status, "verified")
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, True)
        self.assertEqual(observer.calls, 1)
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)
        rendered = json.dumps(result.as_dict()) + repr(result)
        for secret in (
            EXPECTED_BASENAME, SAVE_FILENAME_FIELD_LABEL, SAVE_CONFIRM_BUTTON_LABEL,
            OWNER_REF, SHEET_REF, SAVE_FILENAME_FIELD_REF, SAVE_CONFIRM_BUTTON_REF,
            receiver_state["raw_data"], receiver_state["path"],
        ):
            self.assertNotIn(secret, rendered)

        false_observer = SyntheticReceiverStateObserver({"receipt_present": False})
        false_result = run_save_with_receiver(
            FakeTransport(confirmed_save_panel_responses()), false_observer,
        )
        self.assertEqual(false_result.status, "receiver_not_confirmed")
        self.assertTrue(false_result.panel_confirmed)
        self.assertIs(false_result.receiver_verified, False)
        self.assertEqual(false_observer.calls, 1)

    def test_sync_invalid_authorization_or_observer_has_zero_transport_calls(self) -> None:
        for authorization in (False, 1, None, "true"):
            with self.subTest(authorization=authorization):
                transport = FakeTransport([])
                with self.assertRaises(NativeSavePanelReceiverReceiptWorkflowInputError):
                    run_save_with_receiver(transport, lambda: True, confirm_save=authorization)
                self.assertEqual(transport.calls, [])

        for observer in (None, object()):
            with self.subTest(observer_type=type(observer).__name__):
                transport = FakeTransport([])
                with self.assertRaises(NativeSavePanelReceiverReceiptWorkflowInputError):
                    run_save_with_receiver(transport, observer)
                self.assertEqual(transport.calls, [])

    def test_sync_unconfirmed_panel_and_cancellation_never_call_observer(self) -> None:
        cases = (
            ("wrong panel", [dialog_reply(panel_kind="open_panel")], "needs_review"),
            ("incomplete evidence", [dialog_reply(panel_kind="save_panel"),
                                      save_confirm_tree_reply(complete=False)], "visual_handoff"),
            ("unknown dispatch", [
                dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
                dialog_reply(panel_kind="save_panel"),
            ], "outcome_unknown"),
            ("panel remains open", [
                dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                action_reply(), dialog_reply(panel_kind="save_panel"),
            ], "outcome_unknown"),
        )
        for label, responses, expected_status in cases:
            with self.subTest(label=label):
                calls = [0]

                def observer() -> bool:
                    calls[0] += 1
                    return True

                transport = FakeTransport(responses)
                result = run_save_with_receiver(transport, observer)
                self.assertEqual(result.status, expected_status)
                self.assertFalse(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(calls[0], 0)

        observer_calls = [0]
        untouched = FakeTransport([])
        cancelled_before_panel = run_save_with_receiver(
            untouched,
            lambda: observer_calls.__setitem__(0, observer_calls[0] + 1) or True,
            cancelled=lambda: True,
        )
        self.assertEqual(cancelled_before_panel.status, "cancelled")
        self.assertEqual(untouched.calls, [])
        self.assertEqual(observer_calls[0], 0)

        transport_after_panel = FakeTransport(confirmed_save_panel_responses())
        cancelled_after_panel = run_save_with_receiver(
            transport_after_panel,
            lambda: observer_calls.__setitem__(0, observer_calls[0] + 1) or True,
            cancelled=lambda: len(transport_after_panel.calls) >= 6,
        )
        self.assertEqual(cancelled_after_panel.status, "cancelled")
        self.assertTrue(cancelled_after_panel.panel_confirmed)
        self.assertIsNone(cancelled_after_panel.receiver_verified)
        self.assertEqual(observer_calls[0], 0)

    def test_sync_observer_exception_and_non_bool_are_unknown_and_private(self) -> None:
        private_error = "SYNTHETIC_SAVE_RECEIVER_EXCEPTION_SENTINEL"
        calls = [0]

        def raises() -> bool:
            calls[0] += 1
            raise RuntimeError(private_error)

        exception_result = run_save_with_receiver(FakeTransport(confirmed_save_panel_responses()), raises)
        self.assertEqual(exception_result.status, "outcome_unknown")
        self.assertTrue(exception_result.panel_confirmed)
        self.assertIsNone(exception_result.receiver_verified)
        self.assertEqual(calls[0], 1)
        self.assertNotIn(private_error, json.dumps(exception_result.as_dict()) + repr(exception_result))

        for malformed in (1, "yes", [], {"receipt": "SYNTHETIC_SAVE_RECEIPT_RAW_SENTINEL"}):
            with self.subTest(malformed_type=type(malformed).__name__):
                malformed_calls = [0]

                def returns_malformed(value: Any = malformed) -> Any:
                    malformed_calls[0] += 1
                    return value

                result = run_save_with_receiver(FakeTransport(confirmed_save_panel_responses()), returns_malformed)
                self.assertEqual(result.status, "outcome_unknown")
                self.assertTrue(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(malformed_calls[0], 1)
                self.assertNotIn("SYNTHETIC_SAVE_RECEIPT_RAW_SENTINEL", json.dumps(result.as_dict()))

    def test_sync_preserves_receipt_if_cancellation_starts_inside_observer(self) -> None:
        cancelled_state = [False]
        calls = [0]

        def observer() -> bool:
            calls[0] += 1
            cancelled_state[0] = True
            return False

        result = run_save_with_receiver(
            FakeTransport(confirmed_save_panel_responses()), observer,
            cancelled=lambda: cancelled_state[0],
        )

        self.assertEqual(result.status, "receiver_not_confirmed")
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, False)
        self.assertEqual(calls[0], 1)


class AsyncNativeSavePanelReceiverReceiptWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_true_and_false_receipts_are_fixed_and_private(self) -> None:
        receiver_state = {
            "receipt_present": True,
            "raw_data": "SYNTHETIC_ASYNC_SAVE_RECEIPT_PAYLOAD_SENTINEL",
            "path": "/SYNTHETIC_ASYNC_SAVE_RECEIPT_PATH_SENTINEL/item.txt",
        }
        calls = [0]

        async def observer() -> bool:
            calls[0] += 1
            return receiver_state["receipt_present"] is True

        transport = FakeAsyncTransport(confirmed_save_panel_responses())
        result = await run_save_with_receiver_async(transport, observer)

        self.assertEqual(result.status, "receiver_verified")
        self.assertEqual(result.panel_status, "verified")
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, True)
        self.assertEqual(calls[0], 1)
        rendered = json.dumps(result.as_dict()) + repr(result)
        for secret in (
            EXPECTED_BASENAME, SAVE_FILENAME_FIELD_LABEL, SAVE_CONFIRM_BUTTON_LABEL,
            OWNER_REF, SHEET_REF, SAVE_FILENAME_FIELD_REF, SAVE_CONFIRM_BUTTON_REF,
            receiver_state["raw_data"], receiver_state["path"],
        ):
            self.assertNotIn(secret, rendered)

        async def false_observer() -> bool:
            calls[0] += 1
            return False

        false_result = await run_save_with_receiver_async(
            FakeAsyncTransport(confirmed_save_panel_responses()), false_observer,
        )
        self.assertEqual(false_result.status, "receiver_not_confirmed")
        self.assertTrue(false_result.panel_confirmed)
        self.assertIs(false_result.receiver_verified, False)
        self.assertEqual(calls[0], 2)

    async def test_async_invalid_authorization_or_observer_has_zero_transport_calls(self) -> None:
        for authorization in (False, 1, None, "true"):
            with self.subTest(authorization=authorization):
                transport = FakeAsyncTransport([])
                with self.assertRaises(NativeSavePanelReceiverReceiptWorkflowInputError):
                    await run_save_with_receiver_async(transport, lambda: True, confirm_save=authorization)
                self.assertEqual(transport.calls, [])

        for observer in (None, object()):
            with self.subTest(observer_type=type(observer).__name__):
                transport = FakeAsyncTransport([])
                with self.assertRaises(NativeSavePanelReceiverReceiptWorkflowInputError):
                    await run_save_with_receiver_async(transport, observer)
                self.assertEqual(transport.calls, [])

    async def test_async_unconfirmed_panel_and_cancellation_never_call_observer(self) -> None:
        cases = (
            ("wrong panel", [dialog_reply(panel_kind="open_panel")], "needs_review"),
            ("incomplete evidence", [dialog_reply(panel_kind="save_panel"),
                                      save_confirm_tree_reply(complete=False)], "visual_handoff"),
            ("unknown dispatch", [
                dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
                dialog_reply(panel_kind="save_panel"),
            ], "outcome_unknown"),
            ("panel remains open", [
                dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
                action_reply(), dialog_reply(panel_kind="save_panel"),
            ], "outcome_unknown"),
        )
        for label, responses, expected_status in cases:
            with self.subTest(label=label):
                calls = [0]

                async def observer() -> bool:
                    calls[0] += 1
                    return True

                result = await run_save_with_receiver_async(FakeAsyncTransport(responses), observer)
                self.assertEqual(result.status, expected_status)
                self.assertFalse(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(calls[0], 0)

        calls = [0]
        untouched = FakeAsyncTransport([])
        cancelled_before_panel = await run_save_with_receiver_async(
            untouched,
            lambda: calls.__setitem__(0, calls[0] + 1) or True,
            cancelled=lambda: True,
        )
        self.assertEqual(cancelled_before_panel.status, "cancelled")
        self.assertEqual(untouched.calls, [])
        self.assertEqual(calls[0], 0)

        transport_after_panel = FakeAsyncTransport(confirmed_save_panel_responses())
        cancelled_after_panel = await run_save_with_receiver_async(
            transport_after_panel,
            lambda: calls.__setitem__(0, calls[0] + 1) or True,
            cancelled=lambda: len(transport_after_panel.calls) >= 6,
        )
        self.assertEqual(cancelled_after_panel.status, "cancelled")
        self.assertTrue(cancelled_after_panel.panel_confirmed)
        self.assertIsNone(cancelled_after_panel.receiver_verified)
        self.assertEqual(calls[0], 0)

        cancel_during_action = CancelableActionTransport([
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            dialog_reply(panel_kind="save_panel"), save_confirm_tree_reply(),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ])
        action_observer_calls = [0]

        async def action_observer() -> bool:
            action_observer_calls[0] += 1
            return True

        task = asyncio.create_task(run_save_with_receiver_async(cancel_during_action, action_observer))
        await asyncio.wait_for(cancel_during_action.action_started.wait(), timeout=1.0)
        task.cancel()
        cancelled_result = await task
        self.assertEqual(cancelled_result.status, "cancelled")
        self.assertTrue(cancelled_result.panel_confirmed)
        self.assertEqual(action_observer_calls[0], 0)

    async def test_async_observer_exception_and_non_bool_are_unknown_and_private(self) -> None:
        private_error = "SYNTHETIC_ASYNC_SAVE_RECEIVER_EXCEPTION_SENTINEL"
        calls = [0]

        async def raises() -> bool:
            calls[0] += 1
            raise RuntimeError(private_error)

        exception_result = await run_save_with_receiver_async(
            FakeAsyncTransport(confirmed_save_panel_responses()), raises,
        )
        self.assertEqual(exception_result.status, "outcome_unknown")
        self.assertTrue(exception_result.panel_confirmed)
        self.assertIsNone(exception_result.receiver_verified)
        self.assertEqual(calls[0], 1)
        self.assertNotIn(private_error, json.dumps(exception_result.as_dict()) + repr(exception_result))

        for malformed in (1, "yes", [], {"receipt": "SYNTHETIC_ASYNC_SAVE_RECEIPT_RAW_SENTINEL"}):
            with self.subTest(malformed_type=type(malformed).__name__):
                malformed_calls = [0]

                async def returns_malformed(value: Any = malformed) -> Any:
                    malformed_calls[0] += 1
                    return value

                result = await run_save_with_receiver_async(
                    FakeAsyncTransport(confirmed_save_panel_responses()), returns_malformed,
                )
                self.assertEqual(result.status, "outcome_unknown")
                self.assertTrue(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(malformed_calls[0], 1)
                self.assertNotIn("SYNTHETIC_ASYNC_SAVE_RECEIPT_RAW_SENTINEL", json.dumps(result.as_dict()))

    async def test_async_waits_out_started_observer_after_task_cancellation(self) -> None:
        observer_started = asyncio.Event()
        finish_observer = asyncio.Event()
        calls = [0]

        async def observer() -> bool:
            calls[0] += 1
            observer_started.set()
            await finish_observer.wait()
            return False

        transport = FakeAsyncTransport(confirmed_save_panel_responses())
        task = asyncio.create_task(run_save_with_receiver_async(transport, observer))
        await asyncio.wait_for(observer_started.wait(), timeout=1.0)
        task.cancel()
        await asyncio.sleep(0)
        task.cancel()
        finish_observer.set()
        result = await task

        self.assertEqual(result.status, "receiver_not_confirmed")
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, False)
        self.assertEqual(calls[0], 1)


class NativeSavePanelCallerOwnedWorkflowTests(unittest.TestCase):
    def test_sync_composes_verified_basename_confirm_and_private_receipt(self) -> None:
        receiver_state = {
            "receipt_present": True,
            "payload": "SYNTHETIC_CALLER_OWNED_RECEIPT_PAYLOAD_SENTINEL",
            "path": "/SYNTHETIC_CALLER_OWNED_RECEIPT_PATH_SENTINEL/item.txt",
        }
        observer = SyntheticReceiverStateObserver(receiver_state)
        transport = FakeTransport(confirmed_save_caller_owned_responses())

        result = run_save_caller_owned(transport, observer)

        self.assertEqual(result.status, "receiver_verified")
        self.assertEqual(result.basename_status, "verified")
        self.assertEqual(result.panel_status, "verified")
        self.assertTrue(result.basename_set_value_attempted)
        self.assertTrue(result.save_press_attempted)
        self.assertEqual(result.save_confirm_press_count, 1)
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, True)
        self.assertEqual(observer.calls, 1)
        actions = [call[1]["action"] for call in transport.calls if call[0] == ACTION_TOOL]
        self.assertEqual(actions, ["set_value", "press"])

        rendered = json.dumps(result.as_dict()) + repr(result)
        for private in (
            EXPECTED_BASENAME, SAVE_FILENAME_FIELD_LABEL, SAVE_CONFIRM_BUTTON_LABEL,
            OWNER_REF, SHEET_REF, SAVE_FILENAME_FIELD_REF, SAVE_CONFIRM_BUTTON_REF,
            receiver_state["payload"], receiver_state["path"],
        ):
            self.assertNotIn(private, rendered)
        self.assertNotIn("file_created", rendered)

    def test_sync_basename_failure_never_confirms_or_observes(self) -> None:
        cases = (
            (
                "set_value failed with unknown outcome",
                [dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
                 dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
                 tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
                 save_panel_tree_reply(value="old.txt")],
                "outcome_unknown", True, None,
            ),
            (
                "set_value requires visual handoff",
                [dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
                 dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
                 tool_error(
                     "ACTION_UNSUPPORTED", delivered=False,
                     message="The element does not offer set_value now; no action was sent.",
                 ), save_panel_tree_reply(value="old.txt")],
                "visual_handoff", True, DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE,
            ),
            (
                "pre-action evidence handoff",
                [dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(complete=False)],
                "visual_handoff", False, DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE,
            ),
        )
        for label, responses, expected_status, set_value_attempted, guidance in cases:
            with self.subTest(label=label):
                observer_calls = [0]

                def observer() -> bool:
                    observer_calls[0] += 1
                    return True

                transport = FakeTransport(responses)
                result = run_save_caller_owned(transport, observer)
                self.assertEqual(result.status, expected_status)
                self.assertEqual(result.basename_status, expected_status)
                self.assertEqual(result.basename_set_value_attempted, set_value_attempted)
                self.assertFalse(result.save_press_attempted)
                self.assertEqual(result.save_confirm_press_count, 0)
                self.assertFalse(result.panel_confirmed)
                self.assertIsNone(result.receiver_verified)
                self.assertEqual(result.fallback_guidance, guidance)
                self.assertEqual(observer_calls[0], 0)
                self.assertEqual(
                    sum(call[0] == ACTION_TOOL and call[1]["action"] == "press"
                        for call in transport.calls),
                    0,
                )

    def test_sync_cancellation_before_or_after_basename_prevents_save_confirm(self) -> None:
        observer_calls = [0]

        def observer() -> bool:
            observer_calls[0] += 1
            return True

        untouched = FakeTransport([])
        before = run_save_caller_owned(untouched, observer, cancelled=lambda: True)
        self.assertEqual(before.status, "cancelled")
        self.assertFalse(before.basename_set_value_attempted)
        self.assertEqual(before.save_confirm_press_count, 0)
        self.assertEqual(untouched.calls, [])

        transport = FakeTransport(confirmed_save_caller_owned_responses())
        completion_checks = [0]

        def cancel_after_basename() -> bool:
            if len(transport.calls) >= 6:
                completion_checks[0] += 1
                return completion_checks[0] >= 2
            return False

        after = run_save_caller_owned(transport, observer, cancelled=cancel_after_basename)
        self.assertEqual(after.status, "cancelled")
        self.assertEqual(after.basename_status, "verified")
        self.assertEqual(after.panel_status, "cancelled")
        self.assertTrue(after.basename_set_value_attempted)
        self.assertFalse(after.save_press_attempted)
        self.assertEqual(after.save_confirm_press_count, 0)
        self.assertEqual(observer_calls[0], 0)
        self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    def test_sync_requires_exact_save_authorization_and_validates_all_before_transport(self) -> None:
        for authorization in (False, 1, None, "true"):
            with self.subTest(authorization=authorization):
                transport = FakeTransport([])
                with self.assertRaises(NativeSavePanelCallerOwnedWorkflowInputError):
                    run_save_caller_owned(transport, lambda: True, confirm_save=authorization)
                self.assertEqual(transport.calls, [])

        invalid_requests = (
            {"receiver_observer": None},
            {"save_button_label": ""},
            {"expected_basename": "folder/item.txt"},
            {"request_timeout_seconds": float("inf")},
        )
        for overrides in invalid_requests:
            with self.subTest(overrides=overrides):
                transport = FakeTransport([])
                observer = overrides.pop("receiver_observer", lambda: True)
                with self.assertRaises(NativeSavePanelCallerOwnedWorkflowInputError):
                    run_save_caller_owned(transport, observer, **overrides)
                self.assertEqual(transport.calls, [])

    def test_sync_observer_malformed_result_and_exception_are_private_unknown(self) -> None:
        for value in (1, "yes", {"path": "/SYNTHETIC_RAW_RECEIPT_SENTINEL"}):
            observer_calls = [0]

            def observer(value: Any = value) -> Any:
                observer_calls[0] += 1
                return value

            result = run_save_caller_owned(FakeTransport(confirmed_save_caller_owned_responses()), observer)
            self.assertEqual(result.status, "outcome_unknown")
            self.assertTrue(result.panel_confirmed)
            self.assertTrue(result.save_press_attempted)
            self.assertEqual(result.save_confirm_press_count, 1)
            self.assertIsNone(result.receiver_verified)
            self.assertEqual(observer_calls[0], 1)
            self.assertNotIn("SYNTHETIC_RAW_RECEIPT_SENTINEL", json.dumps(result.as_dict()))

        private_error = "SYNTHETIC_CALLER_OWNED_OBSERVER_ERROR_SENTINEL"

        def raises() -> bool:
            raise RuntimeError(private_error)

        result = run_save_caller_owned(FakeTransport(confirmed_save_caller_owned_responses()), raises)
        self.assertEqual(result.status, "outcome_unknown")
        self.assertNotIn(private_error, json.dumps(result.as_dict()) + repr(result))


class AsyncNativeSavePanelCallerOwnedWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_composes_verified_basename_confirm_and_private_receipt(self) -> None:
        state = {
            "payload": "SYNTHETIC_ASYNC_CALLER_OWNED_PAYLOAD_SENTINEL",
            "path": "/SYNTHETIC_ASYNC_CALLER_OWNED_PATH_SENTINEL/item.txt",
        }
        observer_calls = [0]

        async def observer() -> bool:
            observer_calls[0] += 1
            return bool(state["payload"] and state["path"])

        transport = FakeAsyncTransport(confirmed_save_caller_owned_responses())
        result = await run_save_caller_owned_async(transport, observer)

        self.assertEqual(result.status, "receiver_verified")
        self.assertTrue(result.basename_set_value_attempted)
        self.assertTrue(result.save_press_attempted)
        self.assertEqual(result.save_confirm_press_count, 1)
        self.assertTrue(result.panel_confirmed)
        self.assertIs(result.receiver_verified, True)
        self.assertEqual(observer_calls[0], 1)
        self.assertEqual(
            [call[1]["action"] for call in transport.calls if call[0] == ACTION_TOOL],
            ["set_value", "press"],
        )
        rendered = json.dumps(result.as_dict()) + repr(result)
        for private in (
            EXPECTED_BASENAME, SAVE_FILENAME_FIELD_LABEL, SAVE_CONFIRM_BUTTON_LABEL,
            OWNER_REF, SHEET_REF, SAVE_FILENAME_FIELD_REF, SAVE_CONFIRM_BUTTON_REF,
            state["payload"], state["path"],
        ):
            self.assertNotIn(private, rendered)

    async def test_async_failure_and_strict_authorization_never_confirm(self) -> None:
        for authorization in (False, 1, None, "true"):
            with self.subTest(authorization=authorization):
                transport = FakeAsyncTransport([])
                with self.assertRaises(NativeSavePanelCallerOwnedWorkflowInputError):
                    await run_save_caller_owned_async(transport, lambda: True, confirm_save=authorization)
                self.assertEqual(transport.calls, [])

        observer_calls = [0]

        async def observer() -> bool:
            observer_calls[0] += 1
            return True

        transport = FakeAsyncTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            tool_error("OUTCOME_UNKNOWN", delivered="unknown"),
            save_panel_tree_reply(value="old.txt"),
        ])
        result = await run_save_caller_owned_async(transport, observer)
        self.assertEqual(result.status, "outcome_unknown")
        self.assertTrue(result.basename_set_value_attempted)
        self.assertFalse(result.save_press_attempted)
        self.assertEqual(result.save_confirm_press_count, 0)
        self.assertEqual(observer_calls[0], 0)
        self.assertFalse(any(
            call[0] == ACTION_TOOL and call[1]["action"] == "press"
            for call in transport.calls
        ))

        handoff_transport = FakeAsyncTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(complete=False),
        ])
        handoff = await run_save_caller_owned_async(handoff_transport, observer)
        self.assertEqual(handoff.status, "visual_handoff")
        self.assertFalse(handoff.basename_set_value_attempted)
        self.assertFalse(handoff.save_press_attempted)
        self.assertEqual(handoff.save_confirm_press_count, 0)
        self.assertEqual(handoff.fallback, VISUAL_FALLBACK)
        self.assertEqual(handoff.fallback_guidance, DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE)
        self.assertEqual(observer_calls[0], 0)

    async def test_async_cancellation_during_basename_and_save_press_fails_closed(self) -> None:
        observer_calls = [0]

        async def observer() -> bool:
            observer_calls[0] += 1
            return True

        basename_transport = CancelableActionTransport([
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            dialog_reply(panel_kind="save_panel"), save_panel_tree_reply(value="old.txt"),
            save_panel_tree_reply(value=EXPECTED_BASENAME),
        ])
        task = asyncio.create_task(run_save_caller_owned_async(basename_transport, observer))
        await asyncio.wait_for(basename_transport.action_started.wait(), timeout=1.0)
        task.cancel()
        basename_cancelled = await task
        self.assertEqual(basename_cancelled.status, "cancelled")
        self.assertTrue(basename_cancelled.basename_set_value_attempted)
        self.assertFalse(basename_cancelled.save_press_attempted)
        self.assertEqual(basename_cancelled.save_confirm_press_count, 0)
        self.assertEqual(observer_calls[0], 0)

        class CancelableSecondActionTransport(FakeAsyncTransport):
            def __init__(self, responses: list[Any]):
                super().__init__(responses)
                self.save_press_started = asyncio.Event()
                self.action_count = 0

            async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
                answer = self.begin(name, arguments, timeout)
                if answer is not None:
                    return answer
                if name == ACTION_TOOL:
                    self.action_count += 1
                    if self.action_count == 2:
                        self.save_press_started.set()
                        await asyncio.Future()
                if not self.responses:
                    raise AssertionError("unexpected additional tools/call")
                response = self.responses.pop(0)
                if isinstance(response, BaseException):
                    raise response
                if not isinstance(response, Mapping):
                    raise AssertionError("fake response must be a mapping")
                return self.current(response)

        confirm_transport = CancelableSecondActionTransport([
            *confirmed_save_caller_owned_responses()[:10],
            dialog_reply(panel_kind="save_panel"),
        ])
        task = asyncio.create_task(run_save_caller_owned_async(confirm_transport, observer))
        await asyncio.wait_for(confirm_transport.save_press_started.wait(), timeout=1.0)
        task.cancel()
        confirm_cancelled = await task
        self.assertEqual(confirm_cancelled.status, "cancelled")
        self.assertTrue(confirm_cancelled.basename_set_value_attempted)
        self.assertTrue(confirm_cancelled.save_press_attempted)
        self.assertEqual(confirm_cancelled.save_confirm_press_count, 1)
        self.assertFalse(confirm_cancelled.panel_confirmed)
        self.assertIsNone(confirm_cancelled.receiver_verified)
        self.assertEqual(observer_calls[0], 0)


class PanelWindowAfterActionTests(unittest.IsolatedAsyncioTestCase):
    """An action makes every ref of the app stale, so the window is found again by its identity."""

    WORKFLOWS = (
        ("cancel", run_cancel, run_cancel_async, lambda: [
            dialog_reply(), tree_reply(), dialog_reply(), tree_reply(), action_reply(),
            dialog_reply(status="none", surface_kind="none", panel_kind="none", owner_match=False),
        ]),
        ("open", run_confirm, run_confirm_async, confirmed_open_panel_responses),
        ("basename", run_save_panel, run_save_panel_async,
         lambda: confirmed_save_caller_owned_responses()[:6]),
        ("save", run_save_confirm, run_save_confirm_async, confirmed_save_panel_responses),
    )

    async def outcomes(self, change: Any) -> list[tuple[str, Any, Any]]:
        results = []
        for name, sync, asynchronous, responses in self.WORKFLOWS:
            for base in (FakeTransport, FakeAsyncTransport):
                class Changed(base):  # type: ignore[misc, valid-type]
                    def listed_windows(self) -> list[dict[str, Any]]:
                        return change(super().listed_windows(), self.generation)

                transport = Changed(responses())
                result = sync(transport) if base is FakeTransport else await asynchronous(transport)
                results.append((f"{name} {base.__name__}", result, transport))
        return results

    async def test_reads_the_same_window_with_its_new_ref(self) -> None:
        for name, result, transport in await self.outcomes(lambda windows, generation: windows):
            with self.subTest(name):
                self.assertEqual(result.status, "verified")
                self.assertEqual(transport.responses, [])
                self.assertEqual(transport.window_calls, [{"action": "list", "app": APP}] * 2)

    async def test_another_or_missing_window_after_the_action_is_an_unknown_outcome(self) -> None:
        def gone(windows: list[dict[str, Any]], generation: int) -> list[dict[str, Any]]:
            return windows if generation == 1 else windows[:1]

        def other_process(windows: list[dict[str, Any]], generation: int) -> list[dict[str, Any]]:
            return windows if generation == 1 else [{**window, "pid": 502} for window in windows]

        def twice(windows: list[dict[str, Any]], generation: int) -> list[dict[str, Any]]:
            return windows if generation == 1 else windows + windows[1:]

        for change in (gone, other_process, twice):
            for name, result, transport in await self.outcomes(change):
                with self.subTest(f"{change.__name__} {name}"):
                    self.assertEqual(result.status, "outcome_unknown")
                    self.assertTrue(result.action_attempted)
                    self.assertEqual(sum(call[0] == ACTION_TOOL for call in transport.calls), 1)

    async def test_a_window_without_an_identity_is_not_acted_on(self) -> None:
        def unnamed(windows: list[dict[str, Any]], _generation: int) -> list[dict[str, Any]]:
            return [{**window, "window_id": None} for window in windows]

        for change in (unnamed, lambda windows, _generation: []):
            for name, result, transport in await self.outcomes(change):
                with self.subTest(name):
                    self.assertEqual(result.status, "visual_handoff")
                    self.assertFalse(result.action_attempted)
                    self.assertFalse(any(call[0] == ACTION_TOOL for call in transport.calls))

    async def test_a_verified_basename_returns_the_current_owner_ref(self) -> None:
        result = run_save_panel(FakeTransport(confirmed_save_caller_owned_responses()[:6]))
        self.assertEqual(result.owner_window_ref, "owner02.21")
        self.assertNotIn("owner_window_ref", result.as_dict())


if __name__ == "__main__":
    unittest.main()
