"""Bounded, caller-owned workflows for native AX controls and panels.

The caller injects a tools/call transport bound to an already initialized MCP
session. This module never creates a session, launches an app, or performs
visual input. Results contain only fixed status values and booleans.
"""

from __future__ import annotations

import asyncio
import inspect
import json
import math
import re
from collections.abc import Awaitable, Callable, Mapping
from dataclasses import dataclass, replace
from typing import Any, Union

from clients.maccontrol_computer import AsyncToolsCallTransport, ToolsCallTransport


FIND_TOOL = "mac_find"
ACTION_TOOL = "mac_ax_action"
WAIT_TOOL = "mac_wait"
DIALOG_INSPECT_TOOL = "mac_dialog_inspect"
UI_TREE_TOOL = "mac_ui_tree"
WINDOW_TOOL = "mac_window"
VISUAL_FALLBACK = "computer_use_visual"
VISUAL_FALLBACK_GUIDANCE = (
    "Take a fresh mac_computer_use screenshot of the same app with background:true and inspect it. "
    "If the search field is not unambiguously visible, stop without input. Any visual action needs "
    "separate caller authorization and a fresh screenshot_id."
)
DIALOG_CANCEL_VISUAL_GUIDANCE = (
    "Capture a fresh mac_computer_use screenshot of the same app with background:true and inspect it. "
    "If the panel or its cancel control is not unambiguous, stop without input. Any visual action needs "
    "separate caller authorization and that fresh screenshot_id."
)
DIALOG_CONFIRM_VISUAL_GUIDANCE = (
    "Capture a fresh mac_computer_use screenshot of the same app with background:true and inspect it. "
    "If the panel or confirm button is not unambiguous, stop without input. Any visual action needs "
    "separate caller authorization and that fresh screenshot_id."
)
DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE = (
    "Capture a fresh mac_computer_use screenshot of the same app with background:true and inspect it. "
    "The caller must visually verify the exact owner-bound Save panel and filename field before input; if either is "
    "not unambiguous, stop without input. Use a fresh screenshot_id for each separately authorized "
    "visual action, perform one action at a time, and inspect a fresh screenshot after every action. "
    "Never press Save."
)
DIALOG_SAVE_CONFIRM_VISUAL_GUIDANCE = (
    "Capture a fresh mac_computer_use screenshot of the same app with background:true and inspect it. "
    "The caller must visually verify the exact owner-bound Save panel and localized confirmation button; if either is "
    "not unambiguous, stop without input. Any visual action requires caller authorization and a fresh "
    "screenshot_id. Perform one action, inspect a fresh screenshot, and stop if another confirmation "
    "appears. Do not retry, press any other control, or handle a second overwrite confirmation."
)

_MAX_QUERY_UTF16_UNITS = 200
_MAX_LOCATOR_CHARS = 200
_MAX_FIND_MATCHES = 50
_MAX_CALL_TIMEOUT_SECONDS = 60.0
_MAX_WAIT_TIMEOUT_SECONDS = 30.0
_MIN_WAIT_TIMEOUT_SECONDS = 0.5
_MAX_RESULT_CONTENT_BYTES = 1_048_576
_MAX_PANEL_BASENAME_CHARS = 255
_MAX_CONFIRM_LABEL_CHARS = 200
_REF_PATTERN = re.compile(r"^[A-Za-z0-9_-]{1,64}\.[1-9][0-9]{0,8}$", re.ASCII)
# Window, sheet, its split view, then the controls: "Save As:", its field and the Save button.
_SAVE_PANEL_CONTROLS_DEPTH = 3
_SNAPSHOT_PATTERN = re.compile(r"^[A-Za-z0-9_-]{1,64}$", re.ASCII)
_ELEMENT_FIELDS = frozenset({
    "role", "title", "description", "value", "ref", "actions", "children",
    "more_children", "unanswered",
})
_FIND_FIELDS = frozenset({
    "app", "app_version", "snapshot", "matches", "complete", "stopped_by", "message", "visual_recovery",
    "only_unreadable_elements",
})
_REQUIRED_FIND_FIELDS = frozenset({"app", "snapshot", "matches", "complete", "stopped_by"})
_ACTION_FIELDS = frozenset({
    "delivered", "verified", "checked", "opened", "closed", "foreground_app_before",
    "foreground_app_after", "foreground_changed", "message",
})


class NativeSearchWorkflowInputError(ValueError):
    """An invalid request; messages never contain caller-supplied text."""


class NativeDialogCancelWorkflowInputError(ValueError):
    """An invalid dialog-cancel request; messages never contain caller-supplied text."""


class NativeOpenPanelConfirmWorkflowInputError(ValueError):
    """An invalid Open-panel confirmation request without caller-provided text in the message."""


class NativeOpenPanelReceiverReceiptWorkflowInputError(ValueError):
    """An invalid Open-panel receiver receipt request with fixed safe messages."""


class NativeSavePanelBasenameWorkflowInputError(ValueError):
    """An invalid Save-panel basename request with fixed safe messages."""


class NativeSavePanelConfirmWorkflowInputError(ValueError):
    """An invalid or unauthorized Save-panel confirmation request."""


class NativeSavePanelReceiverReceiptWorkflowInputError(ValueError):
    """An invalid Save-panel receiver receipt request with fixed safe messages."""


class NativeSavePanelCallerOwnedWorkflowInputError(ValueError):
    """An invalid caller-owned Save workflow request with fixed safe messages."""


@dataclass(frozen=True)
class NativeSearchFieldResult:
    """Privacy-preserving summary of one bounded native AX field workflow."""

    status: str
    action_attempted: bool = False
    wait_completed: bool = False
    observed: bool | None = None
    verified: bool = False
    fallback: str | None = None
    fallback_guidance: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "status": self.status,
            "action_attempted": self.action_attempted,
            "wait_completed": self.wait_completed,
            "observed": self.observed,
            "verified": self.verified,
        }
        if self.fallback is not None:
            result["fallback"] = self.fallback
            result["fallback_guidance"] = self.fallback_guidance
        return result


@dataclass(frozen=True)
class NativeDialogCancelResult:
    """Privacy-preserving summary of one native Open/Save panel cancel attempt."""

    status: str
    action_attempted: bool = False
    observed: bool | None = None
    verified: bool = False
    fallback: str | None = None
    fallback_guidance: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "status": self.status,
            "action_attempted": self.action_attempted,
            "observed": self.observed,
            "verified": self.verified,
        }
        if self.fallback is not None:
            result["fallback"] = self.fallback
            result["fallback_guidance"] = self.fallback_guidance
        return result


@dataclass(frozen=True)
class NativeOpenPanelConfirmResult:
    """Privacy-preserving result that reports only whether the panel closed."""

    status: str
    action_attempted: bool = False
    panel_closed: bool | None = None
    verified: bool = False
    fallback: str | None = None
    fallback_guidance: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "status": self.status,
            "action_attempted": self.action_attempted,
            "panel_closed": self.panel_closed,
            "verified": self.verified,
        }
        if self.fallback is not None:
            result["fallback"] = self.fallback
            result["fallback_guidance"] = self.fallback_guidance
        return result


@dataclass(frozen=True)
class NativeOpenPanelReceiverReceiptResult:
    """Privacy-preserving result separating panel closure from receiver receipt."""

    status: str
    panel_status: str
    panel_confirmed: bool = False
    receiver_verified: bool | None = None
    action_attempted: bool = False
    fallback: str | None = None
    fallback_guidance: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "status": self.status,
            "panel_status": self.panel_status,
            "panel_confirmed": self.panel_confirmed,
            "receiver_verified": self.receiver_verified,
            "action_attempted": self.action_attempted,
        }
        if self.fallback is not None:
            result["fallback"] = self.fallback
            result["fallback_guidance"] = self.fallback_guidance
        return result


@dataclass(frozen=True)
class NativeSavePanelBasenameResult:
    """Privacy-preserving summary of one owner-bound Save-panel field update.

    Setting the field makes every earlier ref of the app stale. After a verified
    update, ``owner_window_ref`` is the same window's current ref for a next step.
    """

    status: str
    action_attempted: bool = False
    observed: bool | None = None
    verified: bool = False
    fallback: str | None = None
    fallback_guidance: str | None = None
    owner_window_ref: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "status": self.status,
            "action_attempted": self.action_attempted,
            "observed": self.observed,
            "verified": self.verified,
        }
        if self.fallback is not None:
            result["fallback"] = self.fallback
            result["fallback_guidance"] = self.fallback_guidance
        return result


@dataclass(frozen=True)
class NativeSavePanelConfirmResult:
    """Privacy-preserving result that reports only whether the Save panel closed."""

    status: str
    action_attempted: bool = False
    panel_closed: bool | None = None
    verified: bool = False
    fallback: str | None = None
    fallback_guidance: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "status": self.status,
            "action_attempted": self.action_attempted,
            "panel_closed": self.panel_closed,
            "verified": self.verified,
        }
        if self.fallback is not None:
            result["fallback"] = self.fallback
            result["fallback_guidance"] = self.fallback_guidance
        return result


@dataclass(frozen=True)
class NativeSavePanelReceiverReceiptResult:
    """Privacy-preserving summary of Save-panel closure and receiver receipt."""

    status: str
    panel_status: str
    panel_confirmed: bool = False
    receiver_verified: bool | None = None
    action_attempted: bool = False
    fallback: str | None = None
    fallback_guidance: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "status": self.status,
            "panel_status": self.panel_status,
            "panel_confirmed": self.panel_confirmed,
            "receiver_verified": self.receiver_verified,
            "action_attempted": self.action_attempted,
        }
        if self.fallback is not None:
            result["fallback"] = self.fallback
            result["fallback_guidance"] = self.fallback_guidance
        return result


@dataclass(frozen=True)
class NativeSavePanelCallerOwnedWorkflowResult:
    """Privacy-bounded summary of a caller-owned Save workflow.

    The result separates filename-field ``set_value`` from the later Save press.
    It reports receiver receipt only when a caller-owned observer returns an
    exact bool after verified Save-panel closure. It never claims file creation.
    """

    status: str
    basename_status: str
    panel_status: str
    basename_set_value_attempted: bool = False
    save_press_attempted: bool = False
    save_confirm_press_count: int = 0
    panel_confirmed: bool = False
    receiver_verified: bool | None = None
    fallback: str | None = None
    fallback_guidance: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "status": self.status,
            "basename_status": self.basename_status,
            "panel_status": self.panel_status,
            "basename_set_value_attempted": self.basename_set_value_attempted,
            "save_press_attempted": self.save_press_attempted,
            "save_confirm_press_count": self.save_confirm_press_count,
            "panel_confirmed": self.panel_confirmed,
            "receiver_verified": self.receiver_verified,
        }
        if self.fallback is not None:
            result["fallback"] = self.fallback
            result["fallback_guidance"] = self.fallback_guidance
        return result


@dataclass(frozen=True)
class _Request:
    app: str
    role: str
    label: str
    value: str
    expected_app_versions: tuple[str, ...] | None
    allow_unreadable_elements: bool
    wait_timeout_seconds: float
    request_timeout_seconds: float
    cancelled: Callable[[], bool] | None
    bundle_id: str | None = None

    @property
    def target(self) -> str:
        """What calls name: other processes can have the display name, and the bundle ID leaves them out."""

        return self.bundle_id or self.app

    @property
    def find_arguments(self) -> dict[str, Any]:
        return {
            "app": self.target,
            "role": self.role,
            "text": self.label,
            "exact": True,
            "limit": _MAX_FIND_MATCHES,
        }

    @property
    def wait_arguments(self) -> dict[str, Any]:
        return {
            "app": self.target,
            "role": self.role,
            "text": self.value,
            "exact": True,
            "state": "present",
            "timeout_seconds": self.wait_timeout_seconds,
        }


@dataclass(frozen=True)
class _DialogCancelRequest:
    app: str
    owner_window_ref: str
    expected_panel_kind: str
    request_timeout_seconds: float
    cancelled: Callable[[], bool] | None
    cancel_button_label: str | None = None

    @property
    def confirm_button_label(self) -> str:
        """The button that the shared panel search looks for."""

        return self.cancel_button_label or ""

    @property
    def inspect_arguments(self) -> dict[str, Any]:
        return {
            "app": self.app,
            "owner_window_ref": self.owner_window_ref,
            "include_filenames": False,
        }

    @property
    def readback_arguments(self) -> dict[str, Any]:
        return self.inspect_arguments

    @property
    def tree_arguments(self) -> dict[str, Any]:
        return {"app": self.app, "root": self.owner_window_ref}


@dataclass(frozen=True)
class _DialogSheetObservation:
    snapshot: str
    sheet_ref: str
    tree: Mapping[str, Any]


@dataclass(frozen=True)
class _OpenPanelConfirmRequest:
    app: str
    owner_window_ref: str
    expected_panel_kind: str
    expected_basename: str
    confirm_button_label: str
    request_timeout_seconds: float
    cancelled: Callable[[], bool] | None

    @property
    def inspect_arguments(self) -> dict[str, Any]:
        return {
            "app": self.app,
            "owner_window_ref": self.owner_window_ref,
            "include_filenames": True,
        }

    @property
    def readback_arguments(self) -> dict[str, Any]:
        return {
            "app": self.app,
            "owner_window_ref": self.owner_window_ref,
            "include_filenames": False,
        }

    @property
    def tree_arguments(self) -> dict[str, Any]:
        return {"app": self.app, "root": self.owner_window_ref}


@dataclass(frozen=True)
class _SavePanelBasenameRequest:
    app: str
    owner_window_ref: str
    expected_filename_field_label: str
    expected_basename: str
    request_timeout_seconds: float
    cancelled: Callable[[], bool] | None

    @property
    def expected_panel_kind(self) -> str:
        return "save_panel"

    @property
    def inspect_arguments(self) -> dict[str, Any]:
        return {
            "app": self.app,
            "owner_window_ref": self.owner_window_ref,
            "include_filenames": False,
        }

    @property
    def tree_arguments(self) -> dict[str, Any]:
        return {"app": self.app, "root": self.owner_window_ref}


@dataclass(frozen=True)
class _SavePanelConfirmRequest:
    app: str
    owner_window_ref: str
    expected_filename_field_label: str
    expected_basename: str
    save_button_label: str
    request_timeout_seconds: float
    cancelled: Callable[[], bool] | None

    @property
    def expected_panel_kind(self) -> str:
        return "save_panel"

    @property
    def inspect_arguments(self) -> dict[str, Any]:
        return {
            "app": self.app,
            "owner_window_ref": self.owner_window_ref,
            "include_filenames": False,
        }

    @property
    def readback_arguments(self) -> dict[str, Any]:
        return self.inspect_arguments

    @property
    def tree_arguments(self) -> dict[str, Any]:
        return {"app": self.app, "root": self.owner_window_ref}


_PanelRequest = Union[
    _DialogCancelRequest, _OpenPanelConfirmRequest, _SavePanelBasenameRequest, _SavePanelConfirmRequest,
]
_PanelButtonRequest = Union[_DialogCancelRequest, _OpenPanelConfirmRequest]


@dataclass(frozen=True)
class _OpenPanelConfirmTreeObservation:
    app: str
    bundle_id: str
    snapshot: str
    sheet_ref: str
    button_ref: str
    tree: Mapping[str, Any]


@dataclass(frozen=True)
class _SavePanelBasenameTreeObservation:
    app: str
    bundle_id: str
    snapshot: str
    sheet_ref: str
    field_ref: str
    value_matches: bool
    tree: Mapping[str, Any]


@dataclass(frozen=True)
class _SavePanelConfirmTreeObservation:
    app: str
    bundle_id: str
    snapshot: str
    sheet_ref: str
    field_ref: str
    button_ref: str
    tree: Mapping[str, Any]


@dataclass(frozen=True)
class _OwnerRootedTreeObservation:
    """The whole window. Compare only its panel: macOS adds and drops elements in the window's own buttons."""

    app: str
    bundle_id: str
    snapshot: str
    tree: Mapping[str, Any]


@dataclass(frozen=True)
class _Reply:
    data: Mapping[str, Any] | None = None
    error_code: str | None = None
    delivered: bool | str | None = None
    structural_unsupported: bool = False
    invalid: bool = False
    # A window tree that stops at the panel's own controls, without what its sidebar and file list hold.
    panel_controls_only: bool = False

    @property
    def outcome_unknown(self) -> bool:
        if self.data is not None:
            delivered = self.data.get("delivered")
            verified = self.data.get("verified")
            return not (
                type(delivered) is bool
                and (delivered is False or (delivered is True and verified is True))
            )
        return (
            self.invalid
            or self.error_code == "OUTCOME_UNKNOWN"
            or self.delivered is None
            or self.delivered == "unknown"
            or self.delivered is True
        )


@dataclass(frozen=True)
class _FindResult:
    kind: str
    element: Mapping[str, Any] | None = None


def _utf16_units(value: str) -> int:
    return len(value.encode("utf-16-le", errors="strict")) // 2


def _valid_app_version(value: Any) -> bool:
    if type(value) is not str or not value or len(value) > 128 or value != value.strip():
        return False
    try:
        if len(value.encode("utf-8", errors="strict")) > 128:
            return False
    except UnicodeEncodeError:
        return False
    return not any(ord(character) < 0x20 or 0x7F <= ord(character) <= 0x9F for character in value)


def _request(
    transport: Any,
    *,
    app: Any,
    role: Any,
    label: Any,
    value: Any,
    expected_app_version: Any,
    allow_unreadable_elements: Any,
    wait_timeout_seconds: Any,
    request_timeout_seconds: Any,
    cancelled: Any,
    bundle_id: Any = None,
) -> _Request:
    if not callable(transport):
        raise NativeSearchWorkflowInputError("transport must be a callable for an existing MCP session")
    for name, raw in (("app", app), ("role", role), ("label", label)):
        if type(raw) is not str or not raw or raw != raw.strip() or "\x00" in raw:
            raise NativeSearchWorkflowInputError(f"{name} must be non-empty exact text")
        if len(raw) > _MAX_LOCATOR_CHARS:
            raise NativeSearchWorkflowInputError(f"{name} exceeds the bounded locator length")
    if bundle_id is not None and (type(bundle_id) is not str or len(bundle_id) > _MAX_LOCATOR_CHARS or
                                  re.fullmatch(r"[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+", bundle_id) is None):
        raise NativeSearchWorkflowInputError("bundle_id must be an exact bundle identifier")
    if type(value) is not str or not value or value != value.strip() or "\x00" in value:
        raise NativeSearchWorkflowInputError("value must be non-empty exact text without edge whitespace")
    try:
        if _utf16_units(value) > _MAX_QUERY_UTF16_UNITS:
            raise NativeSearchWorkflowInputError("value exceeds the bounded text length")
    except UnicodeEncodeError:
        raise NativeSearchWorkflowInputError("value must be valid Unicode text") from None
    if not isinstance(role, str) or re.fullmatch(r"AX[A-Za-z][A-Za-z0-9]*", role, re.ASCII) is None:
        raise NativeSearchWorkflowInputError("role must be an exact AX role name")
    versions = (expected_app_version,) if type(expected_app_version) is str else expected_app_version
    if versions is not None and (type(versions) is not tuple or not versions or
                                 not all(_valid_app_version(version) for version in versions)):
        raise NativeSearchWorkflowInputError("expected_app_version must be bounded exact version text")
    if type(allow_unreadable_elements) is not bool:
        raise NativeSearchWorkflowInputError("allow_unreadable_elements must be a boolean")
    for name, raw, minimum, maximum in (
        ("wait_timeout_seconds", wait_timeout_seconds, _MIN_WAIT_TIMEOUT_SECONDS, _MAX_WAIT_TIMEOUT_SECONDS),
        ("request_timeout_seconds", request_timeout_seconds, 0.1, _MAX_CALL_TIMEOUT_SECONDS),
    ):
        if isinstance(raw, bool) or not isinstance(raw, (int, float)):
            raise NativeSearchWorkflowInputError(f"{name} must be a bounded number of seconds")
        try:
            number = float(raw)
        except (OverflowError, ValueError):
            raise NativeSearchWorkflowInputError(f"{name} is outside the supported bound") from None
        if not math.isfinite(number) or number < minimum or number > maximum:
            raise NativeSearchWorkflowInputError(f"{name} is outside the supported bound")
        if name == "wait_timeout_seconds":
            wait_timeout_seconds = number
        else:
            request_timeout_seconds = number
    if cancelled is not None and not callable(cancelled):
        raise NativeSearchWorkflowInputError("cancelled must be a callable when provided")
    return _Request(
        app=app,
        role=role,
        label=label,
        value=value,
        expected_app_versions=versions,
        allow_unreadable_elements=allow_unreadable_elements,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        bundle_id=bundle_id,
    )


def _is_cancelled(request: _Request) -> bool:
    if request.cancelled is None:
        return False
    try:
        return bool(request.cancelled())
    except BaseException:
        return True


def _strict_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate key")
        result[key] = value
    return result


def _reject_json_constant(_value: str) -> Any:
    raise ValueError("non-finite JSON number")


def _content_object(response: Mapping[str, Any]) -> Mapping[str, Any] | None:
    content = response.get("content")
    if not isinstance(content, list) or len(content) != 1:
        return None
    block = content[0]
    if (not isinstance(block, Mapping) or block.get("type") != "text" or
            type(block.get("text")) is not str):
        return None
    encoded = block["text"]
    if len(encoded.encode("utf-8", errors="replace")) > _MAX_RESULT_CONTENT_BYTES:
        return None
    try:
        result = json.loads(
            encoded, object_pairs_hook=_strict_object, parse_constant=_reject_json_constant,
        )
    except (ValueError, TypeError, RecursionError):
        return None
    return result if isinstance(result, Mapping) else None


def _error_details(response: Mapping[str, Any]) -> tuple[str | None, bool | str | None, bool] | None:
    content = response.get("content")
    if not isinstance(content, list) or len(content) != 1:
        return None
    block = content[0]
    if (not isinstance(block, Mapping) or block.get("type") != "text" or
            type(block.get("text")) is not str):
        return None
    encoded = block["text"]
    if len(encoded.encode("utf-8", errors="replace")) > 16_384:
        return None
    try:
        root = json.loads(
            encoded, object_pairs_hook=_strict_object, parse_constant=_reject_json_constant,
        )
    except (ValueError, TypeError, RecursionError):
        return None
    if not isinstance(root, Mapping) or set(root) != {"error"}:
        return None
    error = root.get("error")
    if not isinstance(error, Mapping):
        return None
    code = error.get("code")
    delivered = error.get("delivered")
    retry = error.get("retry")
    message = error.get("message")
    if type(code) is not str or not re.fullmatch(r"[A-Z_]{1,40}", code, re.ASCII):
        return None
    if not (type(delivered) is bool or delivered == "unknown"):
        return None
    if type(retry) is not str or type(message) is not str:
        return None
    if code == "ACTION_UNSUPPORTED" and retry != "fix":
        return None
    structural_unsupported = (
        code == "ACTION_UNSUPPORTED"
        and delivered is False
        and "does not offer set_value now" in message.lower()
    )
    return code, delivered, structural_unsupported


def _reply(raw: Any) -> _Reply:
    if not isinstance(raw, Mapping):
        return _Reply(invalid=True)
    if "result" in raw:
        nested = raw.get("result")
        if not isinstance(nested, Mapping):
            return _Reply(invalid=True)
        raw = nested
    is_error = raw.get("isError", False)
    if type(is_error) is not bool:
        return _Reply(invalid=True)
    if is_error:
        parsed = _error_details(raw)
        if parsed is None:
            return _Reply(invalid=True)
        return _Reply(
            error_code=parsed[0], delivered=parsed[1], structural_unsupported=parsed[2],
        )
    data = raw.get("structuredContent")
    if not isinstance(data, Mapping):
        return _Reply(invalid=True)
    content_data = _content_object(raw)
    if content_data is None or content_data != data:
        return _Reply(invalid=True)
    return _Reply(data=data)


def _find_result(reply: _Reply, request: _Request, *, readback: bool = False) -> _FindResult:
    if reply.data is None:
        if reply.error_code == "TIMEOUT":
            return _FindResult("timeout")
        return _FindResult("failed")
    data = reply.data
    if (set(data) - _FIND_FIELDS or not _REQUIRED_FIND_FIELDS.issubset(data) or
            type(data.get("app")) is not str or data.get("app") != request.app):
        return _FindResult("invalid")
    if type(data.get("complete")) is not bool or type(data.get("matches")) is not list:
        return _FindResult("invalid")
    if "message" in data and type(data["message"]) is not str:
        return _FindResult("invalid")
    if "only_unreadable_elements" in data and type(data["only_unreadable_elements"]) is not bool:
        return _FindResult("invalid")
    if "visual_recovery" in data and (
            type(data["visual_recovery"]) is not list or
            any(type(step) is not str for step in data["visual_recovery"])):
        return _FindResult("invalid")
    stopped_by = data.get("stopped_by")
    if stopped_by is not None and type(stopped_by) is not str:
        return _FindResult("invalid")
    # A search that only skipped unreadable elements proves what it found, but not that anything is absent.
    skipped = (request.allow_unreadable_elements and data["complete"] is False and
               stopped_by == "read_error" and data.get("only_unreadable_elements") is True)
    if not skipped and (data["complete"] is not True or stopped_by is not None):
        return _FindResult("incomplete")
    snapshot = data.get("snapshot")
    if snapshot is not None and (type(snapshot) is not str or _SNAPSHOT_PATTERN.fullmatch(snapshot) is None):
        return _FindResult("invalid")
    matches = data["matches"]
    if len(matches) > _MAX_FIND_MATCHES:
        return _FindResult("invalid")
    exact: list[Mapping[str, Any]] = []
    for raw_element in matches:
        if not isinstance(raw_element, Mapping) or set(raw_element) - _ELEMENT_FIELDS:
            return _FindResult("invalid")
        role = raw_element.get("role")
        ref = raw_element.get("ref")
        if (type(role) is not str or role != request.role or type(ref) is not str or
                _REF_PATTERN.fullmatch(ref) is None or snapshot is None or
                not ref.startswith(snapshot + ".")):
            return _FindResult("invalid")
        for field in ("title", "description", "value"):
            if field in raw_element and type(raw_element[field]) is not str:
                return _FindResult("invalid")
        if "actions" in raw_element:
            actions = raw_element["actions"]
            if (type(actions) is not list or any(type(action) is not str or not action for action in actions) or
                    len(set(actions)) != len(actions)):
                return _FindResult("invalid")
        if "unanswered" in raw_element and type(raw_element["unanswered"]) is not bool:
            return _FindResult("invalid")
        if raw_element.get("unanswered") is True:
            return _FindResult("invalid")
        if "children" in raw_element and type(raw_element["children"]) is not list:
            return _FindResult("invalid")
        if "more_children" in raw_element and type(raw_element["more_children"]) is not int:
            return _FindResult("invalid")
        if raw_element.get("title") == request.label or raw_element.get("description") == request.label:
            exact.append(raw_element)
    app_version = data.get("app_version")
    if "app_version" in data and app_version is not None and not _valid_app_version(app_version):
        return _FindResult("invalid")
    if request.expected_app_versions is not None and app_version not in request.expected_app_versions:
        return _FindResult("version_mismatch")
    if not exact:
        return _FindResult("incomplete" if skipped else "zero")
    if len(exact) != 1:
        return _FindResult("ambiguous")
    element = exact[0]
    if not isinstance(element.get("actions"), list):
        return _FindResult("invalid")
    if not readback and "set_value" not in element["actions"]:
        return _FindResult("unsupported", element)
    return _FindResult("unique", element)


def _result_after_observation(
    reply: _Reply,
    request: _Request,
    *,
    status: str,
    action_attempted: bool,
    wait_completed: bool = False,
) -> NativeSearchFieldResult:
    parsed = _find_result(reply, request, readback=True)
    if parsed.kind == "timeout":
        return NativeSearchFieldResult(
            status=status, action_attempted=action_attempted, wait_completed=wait_completed,
        )
    if parsed.kind != "unique" or parsed.element is None:
        return NativeSearchFieldResult(
            status=status, action_attempted=action_attempted, wait_completed=wait_completed,
            observed=False if parsed.kind == "zero" else None,
        )
    observed_value = parsed.element.get("value")
    verified = type(observed_value) is str and observed_value == request.value
    return NativeSearchFieldResult(
        status=status, action_attempted=action_attempted, wait_completed=wait_completed,
        observed=True, verified=verified,
    )


def _action_success(reply: _Reply) -> bool:
    if reply.data is None or set(reply.data) - _ACTION_FIELDS:
        return False
    data = reply.data
    return (
        type(data.get("delivered")) is bool
        and data.get("delivered") is True
        and type(data.get("verified")) is bool
        and data.get("verified") is True
        and data.get("checked") == "AXValue"
        and type(data.get("opened")) is list
        and data.get("opened") == []
        and type(data.get("closed")) is list
        and data.get("closed") == []
        and type(data.get("foreground_app_before")) is str
        and type(data.get("foreground_app_after")) is str
        and data.get("foreground_app_before") == data.get("foreground_app_after")
        and data.get("foreground_changed") is False
        and type(data.get("message")) is str
    )


def _wait_completed(reply: _Reply, request: _Request) -> bool:
    if reply.data is None:
        return False
    data = reply.data
    waited = data.get("waited_seconds")
    if (set(data) - {"app", "state", "waited_seconds", "snapshot", "matches"} or
            type(data.get("app")) is not str or data.get("app") != request.app or
            data.get("state") != "present" or isinstance(waited, bool) or
            not isinstance(waited, (int, float)) or
            (isinstance(waited, float) and not math.isfinite(waited)) or
            waited < 0 or waited > request.wait_timeout_seconds + 0.2):
        return False
    if "snapshot" in data:
        snapshot = data["snapshot"]
        if snapshot is not None and (type(snapshot) is not str or _SNAPSHOT_PATTERN.fullmatch(snapshot) is None):
            return False
    if type(data.get("matches")) is not list:
        return False
    matches = data["matches"]
    snapshot = data.get("snapshot")
    if len(matches) != 1 or type(snapshot) is not str:
        return False
    match = matches[0]
    if not isinstance(match, Mapping) or set(match) - _ELEMENT_FIELDS:
        return False
    if (match.get("role") != request.role or type(match.get("ref")) is not str or
            _REF_PATTERN.fullmatch(match["ref"]) is None or not match["ref"].startswith(snapshot + ".") or
            (match.get("title") != request.label and match.get("description") != request.label) or
            type(match.get("value")) is not str or match.get("value") != request.value or
            match.get("unanswered") is True):
        return False
    for field in ("title", "description", "value"):
        if field in match and type(match[field]) is not str:
            return False
    if "actions" in match:
        actions = match["actions"]
        if (type(actions) is not list or any(type(action) is not str or not action for action in actions) or
                len(set(actions)) != len(actions)):
            return False
    if "unanswered" in match and type(match["unanswered"]) is not bool:
        return False
    return True


def _fallback_result() -> NativeSearchFieldResult:
    return NativeSearchFieldResult(
        status="visual_handoff", observed=False, fallback=VISUAL_FALLBACK,
        fallback_guidance=VISUAL_FALLBACK_GUIDANCE,
    )


def _find_call(transport: ToolsCallTransport, request: _Request) -> _Reply:
    try:
        return _reply(transport(FIND_TOOL, request.find_arguments, timeout=request.request_timeout_seconds))
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


def _action_call(transport: ToolsCallTransport, request: _Request, ref: str) -> _Reply:
    arguments = {
        "app": request.target,
        "ref": ref,
        "action": "set_value",
        "value": request.value,
        "background": True,
    }
    try:
        return _reply(transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds))
    except TimeoutError:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")
    except Exception:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")


def _wait_call(transport: ToolsCallTransport, request: _Request) -> _Reply:
    timeout = request.wait_timeout_seconds + 1.0
    try:
        return _reply(transport(WAIT_TOOL, request.wait_arguments, timeout=timeout))
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


def run_native_search_field_workflow(
    transport: ToolsCallTransport,
    *,
    app: str,
    role: str,
    label: str,
    value: str,
    expected_app_version: str | tuple[str, ...] | None = None,
    allow_unreadable_elements: bool = False,
    wait_timeout_seconds: float = 5.0,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
    bundle_id: str | None = None,
) -> NativeSearchFieldResult:
    """Locate, set once in the background, wait, then independently read back.

    The app is its exact display name as returned by ``mac_find``. With
    ``bundle_id``, calls name the app by it and replies must still show that
    display name. The label
    must exactly match the AX title or description. Unknown action outcomes
    trigger one fresh read-only ``mac_find`` and are never retried.
    """

    request = _request(
        transport, app=app, role=role, label=label, value=value,
        expected_app_version=expected_app_version,
        allow_unreadable_elements=allow_unreadable_elements,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds, cancelled=cancelled,
        bundle_id=bundle_id,
    )
    if _is_cancelled(request):
        return NativeSearchFieldResult(status="cancelled")

    located = _find_result(_find_call(transport, request), request)
    if _is_cancelled(request):
        return NativeSearchFieldResult(status="cancelled")
    if located.kind == "version_mismatch":
        return _fallback_result()
    if located.kind == "zero":
        return _fallback_result()
    if located.kind == "unsupported":
        if type(located.element.get("value")) is str:
            return _fallback_result()
        return NativeSearchFieldResult(status="failed")
    if located.kind != "unique" or located.element is None:
        return NativeSearchFieldResult(status="timeout" if located.kind == "timeout" else "failed")
    if type(located.element.get("value")) is not str:
        return NativeSearchFieldResult(status="failed")

    if _is_cancelled(request):
        return NativeSearchFieldResult(status="cancelled")
    action = _action_call(transport, request, located.element["ref"])
    if action.outcome_unknown:
        observed = _find_call(transport, request)
        return _result_after_observation(
            observed, request, status="outcome_unknown", action_attempted=True,
        )
    if action.structural_unsupported:
        return NativeSearchFieldResult(
            status="visual_handoff", action_attempted=True, observed=False,
            fallback=VISUAL_FALLBACK, fallback_guidance=VISUAL_FALLBACK_GUIDANCE,
        )
    if action.data is None:
        return NativeSearchFieldResult(status="failed", action_attempted=True)
    if not _action_success(action):
        if action.data.get("delivered") is False:
            return NativeSearchFieldResult(status="failed", action_attempted=True)
        if (action.data.get("delivered") is True and action.data.get("verified") is True and
                (action.data.get("foreground_changed") is not False or
                 action.data.get("opened") not in ([], None) or
                 action.data.get("closed") not in ([], None))):
            observed = _find_call(transport, request)
            return _result_after_observation(
                observed, request, status="failed", action_attempted=True,
            )
        observed = _find_call(transport, request)
        return _result_after_observation(
            observed, request, status="outcome_unknown", action_attempted=True,
        )

    if _is_cancelled(request):
        observed = _find_call(transport, request)
        return _result_after_observation(
            observed, request, status="cancelled", action_attempted=True,
        )
    waited = _wait_call(transport, request)
    wait_completed = _wait_completed(waited, request)
    if _is_cancelled(request):
        observed = _find_call(transport, request)
        return _result_after_observation(
            observed, request, status="cancelled", action_attempted=True,
        )
    readback = _find_call(transport, request)
    after_readback = _result_after_observation(
        readback, request,
        status="timeout" if readback.error_code == "TIMEOUT" else "failed",
        action_attempted=True,
        wait_completed=wait_completed,
    )
    if after_readback.verified and wait_completed:
        return NativeSearchFieldResult(
            status="verified", action_attempted=True, wait_completed=wait_completed,
            observed=True, verified=True,
        )
    if after_readback.status == "timeout":
        return after_readback
    if not wait_completed:
        return NativeSearchFieldResult(
            status="timeout" if waited.error_code == "TIMEOUT" else "failed",
            action_attempted=True, observed=after_readback.observed,
            verified=after_readback.verified,
        )
    return after_readback


async def _find_call_async(transport: AsyncToolsCallTransport, request: _Request) -> _Reply:
    try:
        return _reply(await transport(FIND_TOOL, request.find_arguments, timeout=request.request_timeout_seconds))
    except asyncio.CancelledError:
        raise
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


async def _action_call_async(transport: AsyncToolsCallTransport, request: _Request, ref: str) -> _Reply:
    arguments = {
        "app": request.target,
        "ref": ref,
        "action": "set_value",
        "value": request.value,
        "background": True,
    }
    try:
        return _reply(await transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds))
    except asyncio.CancelledError:
        raise
    except TimeoutError:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")
    except Exception:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")


async def _wait_call_async(transport: AsyncToolsCallTransport, request: _Request) -> _Reply:
    timeout = request.wait_timeout_seconds + 1.0
    try:
        return _reply(await transport(WAIT_TOOL, request.wait_arguments, timeout=timeout))
    except asyncio.CancelledError:
        raise
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


async def _observe_after_cancellation(
    transport: AsyncToolsCallTransport, request: _Request,
) -> _Reply:
    task = asyncio.create_task(_find_call_async(transport, request))
    try:
        return await asyncio.shield(task)
    except asyncio.CancelledError:
        try:
            return await task
        except BaseException:
            return _Reply(invalid=True)


async def run_native_search_field_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    app: str,
    role: str,
    label: str,
    value: str,
    expected_app_version: str | tuple[str, ...] | None = None,
    allow_unreadable_elements: bool = False,
    wait_timeout_seconds: float = 5.0,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
    bundle_id: str | None = None,
) -> NativeSearchFieldResult:
    """Async counterpart using the caller's existing async MCP transport."""

    request = _request(
        transport, app=app, role=role, label=label, value=value,
        expected_app_version=expected_app_version,
        allow_unreadable_elements=allow_unreadable_elements,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds, cancelled=cancelled,
        bundle_id=bundle_id,
    )
    if _is_cancelled(request):
        return NativeSearchFieldResult(status="cancelled")
    try:
        first_reply = await _find_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSearchFieldResult(status="cancelled")
    located = _find_result(first_reply, request)
    if _is_cancelled(request):
        return NativeSearchFieldResult(status="cancelled")
    if located.kind == "version_mismatch":
        return _fallback_result()
    if located.kind == "zero":
        return _fallback_result()
    if located.kind == "unsupported":
        if located.element is not None and type(located.element.get("value")) is str:
            return _fallback_result()
        return NativeSearchFieldResult(status="failed")
    if located.kind != "unique" or located.element is None:
        return NativeSearchFieldResult(status="timeout" if located.kind == "timeout" else "failed")
    if type(located.element.get("value")) is not str:
        return NativeSearchFieldResult(status="failed")
    if _is_cancelled(request):
        return NativeSearchFieldResult(status="cancelled")

    try:
        action = await _action_call_async(transport, request, located.element["ref"])
    except asyncio.CancelledError:
        observed = await _observe_after_cancellation(transport, request)
        return _result_after_observation(
            observed, request, status="cancelled", action_attempted=True,
        )
    if action.outcome_unknown:
        try:
            observed = await _find_call_async(transport, request)
        except asyncio.CancelledError:
            observed = _Reply(invalid=True)
        return _result_after_observation(
            observed, request, status="outcome_unknown", action_attempted=True,
        )
    if action.structural_unsupported:
        return NativeSearchFieldResult(
            status="visual_handoff", action_attempted=True, observed=False,
            fallback=VISUAL_FALLBACK, fallback_guidance=VISUAL_FALLBACK_GUIDANCE,
        )
    if action.data is None:
        return NativeSearchFieldResult(status="failed", action_attempted=True)
    if not _action_success(action):
        if action.data.get("delivered") is False:
            return NativeSearchFieldResult(status="failed", action_attempted=True)
        if (action.data.get("delivered") is True and action.data.get("verified") is True and
                (action.data.get("foreground_changed") is not False or
                 action.data.get("opened") not in ([], None) or
                 action.data.get("closed") not in ([], None))):
            try:
                observed = await _find_call_async(transport, request)
            except asyncio.CancelledError:
                observed = _Reply(invalid=True)
            return _result_after_observation(
                observed, request, status="failed", action_attempted=True,
            )
        try:
            observed = await _find_call_async(transport, request)
        except asyncio.CancelledError:
            observed = _Reply(invalid=True)
        return _result_after_observation(
            observed, request, status="outcome_unknown", action_attempted=True,
        )

    if _is_cancelled(request):
        observed = await _observe_after_cancellation(transport, request)
        return _result_after_observation(
            observed, request, status="cancelled", action_attempted=True,
        )
    try:
        waited = await _wait_call_async(transport, request)
    except asyncio.CancelledError:
        observed = await _observe_after_cancellation(transport, request)
        return _result_after_observation(
            observed, request, status="cancelled", action_attempted=True,
        )
    wait_completed = _wait_completed(waited, request)
    if _is_cancelled(request):
        observed = await _observe_after_cancellation(transport, request)
        return _result_after_observation(
            observed, request, status="cancelled", action_attempted=True,
        )
    try:
        readback = await _find_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSearchFieldResult(
            status="cancelled", action_attempted=True, wait_completed=wait_completed,
        )
    after_readback = _result_after_observation(
        readback, request,
        status="timeout" if readback.error_code == "TIMEOUT" else "failed",
        action_attempted=True,
        wait_completed=wait_completed,
    )
    if after_readback.verified and wait_completed:
        return NativeSearchFieldResult(
            status="verified", action_attempted=True, wait_completed=wait_completed,
            observed=True, verified=True,
        )
    if not wait_completed and after_readback.status != "timeout":
        return NativeSearchFieldResult(
            status="timeout" if waited.error_code == "TIMEOUT" else "failed",
            action_attempted=True, observed=after_readback.observed,
            verified=after_readback.verified,
        )
    return after_readback


_DIALOG_INSPECT_FIELDS = frozenset({
    "status", "surface_kind", "panel_kind", "owner_match", "selected_filenames_status",
    "selected_filenames", "save_target_filename_status", "save_target_filename", "fallback", "guidance",
})
_DIALOG_INSPECT_REQUIRED_FIELDS = frozenset({
    "status", "surface_kind", "panel_kind", "owner_match", "selected_filenames_status",
    "selected_filenames", "save_target_filename_status", "save_target_filename",
})
_TREE_RESPONSE_FIELDS = frozenset({
    "app", "bundle_id", "snapshot", "tree", "focused", "root", "children_offset", "next_offset",
    "complete", "truncated", "stopped_by", "elements_read", "unanswered", "visual_recovery", "message",
})


def _dialog_cancel_request(
    transport: Any,
    *,
    app: Any,
    owner_window_ref: Any,
    expected_panel_kind: Any,
    request_timeout_seconds: Any,
    cancelled: Any,
    cancel_button_label: Any = None,
) -> _DialogCancelRequest:
    if not callable(transport):
        raise NativeDialogCancelWorkflowInputError("transport must be a callable for an existing MCP session")
    if (type(app) is not str or not app or app != app.strip() or "\x00" in app or
            len(app) > _MAX_LOCATOR_CHARS):
        raise NativeDialogCancelWorkflowInputError("app must be non-empty exact text within the bounded length")
    try:
        if len(app.encode("utf-8", errors="strict")) > _MAX_LOCATOR_CHARS * 4:
            raise NativeDialogCancelWorkflowInputError("app exceeds the bounded text length")
    except UnicodeEncodeError:
        raise NativeDialogCancelWorkflowInputError("app must be valid Unicode text") from None
    if (type(owner_window_ref) is not str or _REF_PATTERN.fullmatch(owner_window_ref) is None):
        raise NativeDialogCancelWorkflowInputError("owner_window_ref must be a current AXWindow ref")
    if type(expected_panel_kind) is not str or expected_panel_kind not in ("open_panel", "save_panel"):
        raise NativeDialogCancelWorkflowInputError("expected_panel_kind must be open_panel or save_panel")
    if (isinstance(request_timeout_seconds, bool) or
            not isinstance(request_timeout_seconds, (int, float))):
        raise NativeDialogCancelWorkflowInputError("request_timeout_seconds must be a bounded number of seconds")
    try:
        timeout = float(request_timeout_seconds)
    except (OverflowError, ValueError):
        raise NativeDialogCancelWorkflowInputError("request_timeout_seconds is outside the supported bound") from None
    if not math.isfinite(timeout) or timeout < 0.1 or timeout > _MAX_CALL_TIMEOUT_SECONDS:
        raise NativeDialogCancelWorkflowInputError("request_timeout_seconds is outside the supported bound")
    if cancelled is not None and not callable(cancelled):
        raise NativeDialogCancelWorkflowInputError("cancelled must be a callable when provided")
    if cancel_button_label is not None:
        if (type(cancel_button_label) is not str or not cancel_button_label or
                cancel_button_label != cancel_button_label.strip() or
                len(cancel_button_label) > _MAX_CONFIRM_LABEL_CHARS or
                any(ord(character) < 0x20 or 0x7F <= ord(character) <= 0x9F for character in cancel_button_label)):
            raise NativeDialogCancelWorkflowInputError(
                "cancel_button_label must be bounded exact localized button text",
            )
        try:
            cancel_button_label.encode("utf-8", errors="strict")
        except UnicodeEncodeError:
            raise NativeDialogCancelWorkflowInputError("cancel_button_label must be valid Unicode") from None
    return _DialogCancelRequest(
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        request_timeout_seconds=timeout,
        cancelled=cancelled,
        cancel_button_label=cancel_button_label,
    )


def _open_panel_confirm_request(
    transport: Any,
    *,
    app: Any,
    owner_window_ref: Any,
    expected_panel_kind: Any,
    expected_basename: Any,
    confirm_button_label: Any,
    request_timeout_seconds: Any,
    cancelled: Any,
) -> _OpenPanelConfirmRequest:
    if not callable(transport):
        raise NativeOpenPanelConfirmWorkflowInputError(
            "transport must be a callable for an existing MCP session",
        )
    if (type(app) is not str or not app or app != app.strip() or "\x00" in app or
            len(app) > _MAX_LOCATOR_CHARS):
        raise NativeOpenPanelConfirmWorkflowInputError("app must be non-empty exact text within the bounded length")
    if (type(owner_window_ref) is not str or _REF_PATTERN.fullmatch(owner_window_ref) is None):
        raise NativeOpenPanelConfirmWorkflowInputError("owner_window_ref must be a current AXWindow ref")
    if type(expected_panel_kind) is not str or expected_panel_kind != "open_panel":
        raise NativeOpenPanelConfirmWorkflowInputError("expected_panel_kind must be exactly open_panel")
    if (type(expected_basename) is not str or not expected_basename or
            expected_basename != expected_basename.strip() or expected_basename in {".", ".."} or
            len(expected_basename) > _MAX_PANEL_BASENAME_CHARS or
            "/" in expected_basename or "\x00" in expected_basename or
            any(ord(character) < 0x20 or 0x7F <= ord(character) <= 0x9F for character in expected_basename)):
        raise NativeOpenPanelConfirmWorkflowInputError(
            "expected_basename must be one exact basename without a POSIX path separator",
        )
    if (type(confirm_button_label) is not str or not confirm_button_label or
            confirm_button_label != confirm_button_label.strip() or "\x00" in confirm_button_label or
            len(confirm_button_label) > _MAX_CONFIRM_LABEL_CHARS or
            any(ord(character) < 0x20 or 0x7F <= ord(character) <= 0x9F for character in confirm_button_label)):
        raise NativeOpenPanelConfirmWorkflowInputError(
            "confirm_button_label must be bounded exact localized button text",
        )
    try:
        app.encode("utf-8", errors="strict")
        expected_basename.encode("utf-8", errors="strict")
        confirm_button_label.encode("utf-8", errors="strict")
    except UnicodeEncodeError:
        raise NativeOpenPanelConfirmWorkflowInputError("text inputs must be valid Unicode") from None
    if (isinstance(request_timeout_seconds, bool) or
            not isinstance(request_timeout_seconds, (int, float))):
        raise NativeOpenPanelConfirmWorkflowInputError(
            "request_timeout_seconds must be a bounded number of seconds",
        )
    try:
        timeout = float(request_timeout_seconds)
    except (OverflowError, ValueError):
        raise NativeOpenPanelConfirmWorkflowInputError(
            "request_timeout_seconds is outside the supported bound",
        ) from None
    if not math.isfinite(timeout) or timeout < 0.1 or timeout > _MAX_CALL_TIMEOUT_SECONDS:
        raise NativeOpenPanelConfirmWorkflowInputError(
            "request_timeout_seconds is outside the supported bound",
        )
    if cancelled is not None and not callable(cancelled):
        raise NativeOpenPanelConfirmWorkflowInputError("cancelled must be a callable when provided")
    return _OpenPanelConfirmRequest(
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        request_timeout_seconds=timeout,
        cancelled=cancelled,
    )


def _save_panel_basename_request(
    transport: Any,
    *,
    app: Any,
    owner_window_ref: Any,
    expected_filename_field_label: Any,
    expected_basename: Any,
    request_timeout_seconds: Any,
    cancelled: Any,
) -> _SavePanelBasenameRequest:
    try:
        base = _dialog_cancel_request(
            transport,
            app=app,
            owner_window_ref=owner_window_ref,
            expected_panel_kind="save_panel",
            request_timeout_seconds=request_timeout_seconds,
            cancelled=cancelled,
        )
    except NativeDialogCancelWorkflowInputError as error:
        raise NativeSavePanelBasenameWorkflowInputError(str(error)) from None
    if (type(expected_filename_field_label) is not str or not expected_filename_field_label or
            expected_filename_field_label != expected_filename_field_label.strip() or
            "\x00" in expected_filename_field_label or
            len(expected_filename_field_label) > _MAX_CONFIRM_LABEL_CHARS or
            any(ord(character) < 0x20 or 0x7F <= ord(character) <= 0x9F
                for character in expected_filename_field_label)):
        raise NativeSavePanelBasenameWorkflowInputError(
            "expected filename field label must be bounded exact text",
        )
    if (type(expected_basename) is not str or not expected_basename or
            expected_basename != expected_basename.strip() or expected_basename in {".", ".."} or
            len(expected_basename) > _MAX_PANEL_BASENAME_CHARS or
            "/" in expected_basename or "\\" in expected_basename or "\x00" in expected_basename or
            any(ord(character) < 0x20 or 0x7F <= ord(character) <= 0x9F
                for character in expected_basename)):
        raise NativeSavePanelBasenameWorkflowInputError(
            "expected_basename must be one exact basename without a path separator",
        )
    try:
        if (len(expected_filename_field_label.encode("utf-8", errors="strict")) >
                _MAX_CONFIRM_LABEL_CHARS * 4 or
                len(expected_basename.encode("utf-8", errors="strict")) > _MAX_PANEL_BASENAME_CHARS):
            raise NativeSavePanelBasenameWorkflowInputError("text inputs exceed the supported bound")
    except UnicodeEncodeError:
        raise NativeSavePanelBasenameWorkflowInputError("text inputs must be valid Unicode") from None
    return _SavePanelBasenameRequest(
        app=base.app,
        owner_window_ref=base.owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        request_timeout_seconds=base.request_timeout_seconds,
        cancelled=base.cancelled,
    )


def _save_panel_confirm_request(
    transport: Any,
    *,
    confirm_save: Any,
    app: Any,
    owner_window_ref: Any,
    expected_filename_field_label: Any,
    expected_basename: Any,
    save_button_label: Any,
    request_timeout_seconds: Any,
    cancelled: Any,
) -> _SavePanelConfirmRequest:
    if confirm_save is not True:
        raise NativeSavePanelConfirmWorkflowInputError("confirm_save must be exactly True")
    try:
        base = _save_panel_basename_request(
            transport,
            app=app,
            owner_window_ref=owner_window_ref,
            expected_filename_field_label=expected_filename_field_label,
            expected_basename=expected_basename,
            request_timeout_seconds=request_timeout_seconds,
            cancelled=cancelled,
        )
    except NativeSavePanelBasenameWorkflowInputError as error:
        raise NativeSavePanelConfirmWorkflowInputError(str(error)) from None
    if (type(save_button_label) is not str or not save_button_label or
            save_button_label != save_button_label.strip() or "\x00" in save_button_label or
            len(save_button_label) > _MAX_CONFIRM_LABEL_CHARS or
            any(ord(character) < 0x20 or 0x7F <= ord(character) <= 0x9F for character in save_button_label)):
        raise NativeSavePanelConfirmWorkflowInputError(
            "save_button_label must be bounded exact localized button text",
        )
    try:
        if len(save_button_label.encode("utf-8", errors="strict")) > _MAX_CONFIRM_LABEL_CHARS * 4:
            raise NativeSavePanelConfirmWorkflowInputError("save_button_label exceeds the supported bound")
    except UnicodeEncodeError:
        raise NativeSavePanelConfirmWorkflowInputError("save_button_label must be valid Unicode") from None
    return _SavePanelConfirmRequest(
        app=base.app,
        owner_window_ref=base.owner_window_ref,
        expected_filename_field_label=base.expected_filename_field_label,
        expected_basename=base.expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=base.request_timeout_seconds,
        cancelled=base.cancelled,
    )


def _dialog_cancelled(
    request: _DialogCancelRequest | _OpenPanelConfirmRequest | _SavePanelBasenameRequest | _SavePanelConfirmRequest,
) -> bool:
    if request.cancelled is None:
        return False
    try:
        return bool(request.cancelled())
    except BaseException:
        return True


def _dialog_inspect_call(
    transport: ToolsCallTransport,
    request: _DialogCancelRequest | _OpenPanelConfirmRequest | _SavePanelBasenameRequest | _SavePanelConfirmRequest,
    *,
    readback: bool = False,
) -> _Reply:
    try:
        return _reply(transport(
            DIALOG_INSPECT_TOOL,
            request.readback_arguments if readback else request.inspect_arguments,
            timeout=request.request_timeout_seconds,
        ))
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


async def _dialog_inspect_call_async(
    transport: AsyncToolsCallTransport,
    request: _DialogCancelRequest | _OpenPanelConfirmRequest | _SavePanelBasenameRequest | _SavePanelConfirmRequest,
    *,
    readback: bool = False,
) -> _Reply:
    try:
        return _reply(await transport(
            DIALOG_INSPECT_TOOL,
            request.readback_arguments if readback else request.inspect_arguments,
            timeout=request.request_timeout_seconds,
        ))
    except asyncio.CancelledError:
        raise
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


@dataclass(frozen=True)
class _OwnerWindowIdentity:
    """What stays the same about a window when an action makes its refs stale."""

    bundle_id: str
    pid: int
    window_id: int


def _listed_window_identity(entry: Any, app: str) -> _OwnerWindowIdentity | None:
    if not isinstance(entry, Mapping) or entry.get("app") != app:
        return None
    bundle_id, pid, window_id = entry.get("bundle_id"), entry.get("pid"), entry.get("window_id")
    if (type(bundle_id) is not str or not bundle_id or type(pid) is not int or pid < 1 or
            type(window_id) is not int or window_id < 1):
        return None
    return _OwnerWindowIdentity(bundle_id=bundle_id, pid=pid, window_id=window_id)


def _listed_windows(reply: _Reply) -> list[Any]:
    windows = reply.data.get("windows") if reply.data is not None else None
    return windows if type(windows) is list else []


def _owner_window_identity(reply: _Reply, request: _PanelRequest) -> _OwnerWindowIdentity | None:
    """The identity of the window that the request's current ref names."""

    matches = [entry for entry in _listed_windows(reply)
               if isinstance(entry, Mapping) and entry.get("ref") == request.owner_window_ref]
    return _listed_window_identity(matches[0], request.app) if len(matches) == 1 else None


def _with_current_owner_ref(
    reply: _Reply, request: _PanelRequest, identity: _OwnerWindowIdentity,
) -> _PanelRequest | None:
    """The request with the ref that the same process's same window has now."""

    matches = [entry for entry in _listed_windows(reply)
               if _listed_window_identity(entry, request.app) == identity]
    ref = matches[0].get("ref") if len(matches) == 1 else None
    if type(ref) is not str or _REF_PATTERN.fullmatch(ref) is None:
        return None
    return replace(request, owner_window_ref=ref)


def _window_list_call(transport: ToolsCallTransport, request: _PanelRequest) -> _Reply:
    try:
        return _reply(transport(
            WINDOW_TOOL, {"action": "list", "app": request.app}, timeout=request.request_timeout_seconds,
        ))
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


async def _window_list_call_async(transport: AsyncToolsCallTransport, request: _PanelRequest) -> _Reply:
    try:
        return _reply(await transport(
            WINDOW_TOOL, {"action": "list", "app": request.app}, timeout=request.request_timeout_seconds,
        ))
    except asyncio.CancelledError:
        raise
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


def _read_after_action(
    transport: ToolsCallTransport,
    request: _PanelRequest,
    identity: _OwnerWindowIdentity,
    read: Callable[[ToolsCallTransport, _PanelRequest], _Reply],
) -> tuple[_Reply, _PanelRequest]:
    """Read the panel's window again after an action, which made its old ref stale."""

    current = _with_current_owner_ref(_window_list_call(transport, request), request, identity)
    if current is None:
        return _Reply(invalid=True), request
    return read(transport, current), current


async def _read_after_action_async(
    transport: AsyncToolsCallTransport,
    request: _PanelRequest,
    identity: _OwnerWindowIdentity,
    read: Callable[[AsyncToolsCallTransport, _PanelRequest], Awaitable[_Reply]],
) -> tuple[_Reply, _PanelRequest, bool]:
    """Like :func:`_read_after_action`; a cancellation waits for the read and is reported."""

    async def observe() -> tuple[_Reply, _PanelRequest]:
        current = _with_current_owner_ref(
            await _window_list_call_async(transport, request), request, identity,
        )
        if current is None:
            return _Reply(invalid=True), request
        return await read(transport, current), current

    task = asyncio.create_task(observe())
    try:
        return *await asyncio.shield(task), False
    except asyncio.CancelledError:
        try:
            return *await task, True
        except BaseException:
            return _Reply(invalid=True), request, True


def _panel_readback(transport: ToolsCallTransport, request: _PanelRequest) -> _Reply:
    return _dialog_inspect_call(transport, request, readback=True)


async def _panel_readback_async(transport: AsyncToolsCallTransport, request: _PanelRequest) -> _Reply:
    return await _dialog_inspect_call_async(transport, request, readback=True)


def _ui_tree_call(
    transport: ToolsCallTransport,
    request: _DialogCancelRequest | _OpenPanelConfirmRequest | _SavePanelBasenameRequest | _SavePanelConfirmRequest,
    **limits: int,
) -> _Reply:
    try:
        return _reply(transport(UI_TREE_TOOL, {**request.tree_arguments, **limits}, timeout=request.request_timeout_seconds))
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


async def _ui_tree_call_async(
    transport: AsyncToolsCallTransport,
    request: _DialogCancelRequest | _OpenPanelConfirmRequest | _SavePanelBasenameRequest | _SavePanelConfirmRequest,
    **limits: int,
) -> _Reply:
    try:
        return _reply(await transport(UI_TREE_TOOL, {**request.tree_arguments, **limits}, timeout=request.request_timeout_seconds))
    except asyncio.CancelledError:
        raise
    except TimeoutError:
        return _Reply(error_code="TIMEOUT", delivered=False)
    except Exception:
        return _Reply(invalid=True)


def _dialog_summary_kind(
    reply: _Reply,
    request: _DialogCancelRequest | _OpenPanelConfirmRequest | _SavePanelBasenameRequest | _SavePanelConfirmRequest,
) -> str:
    if reply.data is None:
        return "incomplete"
    data = reply.data
    if (set(data) - _DIALOG_INSPECT_FIELDS or
            not _DIALOG_INSPECT_REQUIRED_FIELDS.issubset(data)):
        return "incomplete"
    if (type(data.get("status")) is not str or data["status"] not in {"found", "none", "unknown", "unavailable"} or
            type(data.get("surface_kind")) is not str or data["surface_kind"] not in {"sheet", "dialog", "none", "unknown"} or
            type(data.get("panel_kind")) is not str or data["panel_kind"] not in {"open_panel", "save_panel", "generic", "none", "unknown"} or
            not (type(data.get("owner_match")) is bool or data.get("owner_match") is None) or
            data.get("selected_filenames_status") != "not_requested" or
            type(data.get("selected_filenames")) is not list or data["selected_filenames"] != [] or
            data.get("save_target_filename_status") != "not_requested" or
            data.get("save_target_filename") is not None):
        return "incomplete"
    has_fallback = "fallback" in data
    has_guidance = "guidance" in data
    if has_fallback != has_guidance:
        return "incomplete"
    if has_fallback and (
            data.get("fallback") != VISUAL_FALLBACK or type(data.get("guidance")) is not str or
            not data["guidance"] or len(data["guidance"]) > 4096):
        return "incomplete"
    if (data["status"] == "none" and data["surface_kind"] == "none" and
            data["panel_kind"] == "none" and data["owner_match"] is False):
        return "closed"
    if data["owner_match"] is False:
        return "mismatch"
    if (data["status"] in {"unknown", "unavailable"} or data["surface_kind"] == "unknown" or
            data["panel_kind"] == "unknown" or data["owner_match"] is None):
        return "incomplete"
    if data["status"] == "found" and data["panel_kind"] != request.expected_panel_kind:
        return "mismatch"
    if data["status"] == "found" and data["panel_kind"] == request.expected_panel_kind:
        if data["surface_kind"] == "sheet" and data["owner_match"] is True:
            return "matching"
        return "incomplete"
    return "mismatch"


def _open_panel_selection_kind(reply: _Reply, request: _OpenPanelConfirmRequest) -> str:
    if reply.data is None:
        return "incomplete"
    data = reply.data
    if (set(data) - _DIALOG_INSPECT_FIELDS or
            not _DIALOG_INSPECT_REQUIRED_FIELDS.issubset(data)):
        return "incomplete"
    if (type(data.get("status")) is not str or data["status"] not in {"found", "none", "unknown", "unavailable"} or
            type(data.get("surface_kind")) is not str or data["surface_kind"] not in {"sheet", "dialog", "none", "unknown"} or
            type(data.get("panel_kind")) is not str or data["panel_kind"] not in {"open_panel", "save_panel", "generic", "none", "unknown"} or
            not (type(data.get("owner_match")) is bool or data.get("owner_match") is None) or
            type(data.get("selected_filenames_status")) is not str or
            data["selected_filenames_status"] not in {
                "not_requested", "found", "none", "unknown", "unavailable", "not_applicable",
            } or
            data.get("save_target_filename_status") != "not_applicable" or
            data.get("save_target_filename") is not None):
        return "incomplete"
    has_fallback = "fallback" in data
    has_guidance = "guidance" in data
    if has_fallback != has_guidance:
        return "incomplete"
    if has_fallback and (
            data.get("fallback") != VISUAL_FALLBACK or type(data.get("guidance")) is not str or
            not data["guidance"] or len(data["guidance"]) > 4096):
        return "incomplete"
    if data["owner_match"] is False:
        return "mismatch"
    if (data["status"] in {"unknown", "unavailable"} or data["surface_kind"] == "unknown" or
            data["panel_kind"] == "unknown" or data["owner_match"] is None):
        return "incomplete"
    if data["status"] != "found" or data["panel_kind"] != "open_panel":
        return "mismatch"
    if data["surface_kind"] != "sheet":
        return "incomplete"
    filename_status = data["selected_filenames_status"]
    filenames = data["selected_filenames"]
    if filename_status in {"unknown", "unavailable"}:
        return "incomplete"
    if filename_status != "found" or type(filenames) is not list:
        return "mismatch"
    if any(type(name) is not str or len(name) > _MAX_PANEL_BASENAME_CHARS or
           "/" in name for name in filenames):
        return "incomplete"
    if len(filenames) != 1 or filenames[0] != request.expected_basename:
        return "mismatch"
    return "matching"


def _dialog_visual_handoff(*, action_attempted: bool = False) -> NativeDialogCancelResult:
    return NativeDialogCancelResult(
        status="visual_handoff",
        action_attempted=action_attempted,
        observed=False,
        fallback=VISUAL_FALLBACK,
        fallback_guidance=DIALOG_CANCEL_VISUAL_GUIDANCE,
    )


def _open_panel_confirm_visual_handoff(
    *, action_attempted: bool = False,
) -> NativeOpenPanelConfirmResult:
    return NativeOpenPanelConfirmResult(
        status="visual_handoff",
        action_attempted=action_attempted,
        panel_closed=False,
        fallback=VISUAL_FALLBACK,
        fallback_guidance=DIALOG_CONFIRM_VISUAL_GUIDANCE,
    )


def _valid_tree_element(value: Any, snapshot: str) -> bool:
    if not isinstance(value, Mapping) or set(value) - _ELEMENT_FIELDS:
        return False
    if type(value.get("role")) is not str or not value["role"]:
        return False
    for field in ("title", "description", "value"):
        if field in value and type(value[field]) is not str:
            return False
    if "ref" in value and (
            type(value["ref"]) is not str or _REF_PATTERN.fullmatch(value["ref"]) is None or
            not value["ref"].startswith(snapshot + ".")):
        return False
    if "actions" in value:
        actions = value["actions"]
        if (type(actions) is not list or any(type(action) is not str or not action for action in actions) or
                len(set(actions)) != len(actions)):
            return False
    if "unanswered" in value and (type(value["unanswered"]) is not bool or value["unanswered"]):
        return False
    if "more_children" in value and (type(value["more_children"]) is not int or value["more_children"] < 0):
        return False
    if "children" in value:
        if type(value["children"]) is not list or any(not _valid_tree_element(child, snapshot) for child in value["children"]):
            return False
    return True


def _tree_subtree_complete(value: Mapping[str, Any]) -> bool:
    if value.get("more_children", 0) > 0:
        return False
    children = value.get("children", [])
    return all(_tree_subtree_complete(child) for child in children)


def _owner_rooted_tree_observation(
    reply: _Reply,
    *,
    app: str,
    owner_window_ref: str,
    require_owner_ref: bool = False,
) -> tuple[str, _OwnerRootedTreeObservation | None]:
    if reply.data is None:
        return "incomplete", None
    data = reply.data
    required = {"app", "bundle_id", "snapshot", "tree", "root", "complete", "truncated",
                "stopped_by", "elements_read", "unanswered"}
    if set(data) - _TREE_RESPONSE_FIELDS or not required.issubset(data):
        return "incomplete", None
    snapshot = data.get("snapshot")
    if (type(data.get("app")) is not str or data["app"] != app or
            type(data.get("bundle_id")) is not str or not data["bundle_id"] or
            type(snapshot) is not str or _SNAPSHOT_PATTERN.fullmatch(snapshot) is None or
            snapshot != owner_window_ref.split(".", 1)[0] or data.get("root") != owner_window_ref):
        return "target_mismatch", None
    elements_read = data.get("elements_read")
    if (type(data.get("complete")) is not bool or data["complete"] is not True or
            type(data.get("truncated")) is not bool or data["truncated"] is not False or
            data.get("stopped_by") is not None or type(elements_read) is not int or elements_read < 1 or
            type(data.get("unanswered")) is not int or data["unanswered"] != 0):
        return "incomplete", None
    if ("message" in data and type(data["message"]) is not str) or (
            "visual_recovery" in data and (
                type(data["visual_recovery"]) is not list or
                any(type(step) is not str for step in data["visual_recovery"]))):
        return "incomplete", None
    if any(field in data for field in ("children_offset", "next_offset")):
        return "incomplete", None
    tree = data.get("tree")
    root_ref = tree.get("ref") if isinstance(tree, Mapping) else None
    if (not _valid_tree_element(tree, snapshot) or tree.get("role") != "AXWindow" or
            (root_ref is not None and root_ref != owner_window_ref) or
            (require_owner_ref and root_ref != owner_window_ref) or
            type(tree.get("children")) is not list or tree.get("more_children", 0) != 0):
        return "incomplete", None
    return "ready", _OwnerRootedTreeObservation(
        app=data["app"], bundle_id=data["bundle_id"], snapshot=snapshot, tree=tree,
    )


def _exact_label_buttons(value: Mapping[str, Any], label: str) -> list[Mapping[str, Any]]:
    matches: list[Mapping[str, Any]] = []
    if value.get("role") == "AXButton" and (
            value.get("title") == label or value.get("description") == label):
        matches.append(value)
    for child in value.get("children", []):
        matches.extend(_exact_label_buttons(child, label))
    return matches


def _open_panel_confirm_tree_observation(
    reply: _Reply, request: _PanelButtonRequest,
) -> tuple[str, _OpenPanelConfirmTreeObservation | None]:
    kind, owner_tree = _owner_rooted_tree_observation(
        reply, app=request.app, owner_window_ref=request.owner_window_ref,
    )
    if kind != "ready" or owner_tree is None:
        return kind, None
    snapshot = owner_tree.snapshot
    tree = owner_tree.tree
    sheets = [child for child in tree["children"] if child.get("role") == "AXSheet"]
    if len(sheets) != 1:
        return "unsupported", None
    sheet = sheets[0]
    sheet_ref = sheet.get("ref")
    if (type(sheet_ref) is not str or _REF_PATTERN.fullmatch(sheet_ref) is None or
            not sheet_ref.startswith(snapshot + ".") or sheet_ref == request.owner_window_ref or
            not _tree_subtree_complete(sheet)):
        return "incomplete", None
    buttons = _exact_label_buttons(sheet, request.confirm_button_label)
    if len(buttons) != 1:
        return "unsupported", None
    button = buttons[0]
    button_ref = button.get("ref")
    actions = button.get("actions")
    if (type(button_ref) is not str or _REF_PATTERN.fullmatch(button_ref) is None or
            not button_ref.startswith(snapshot + ".") or
            button_ref in {request.owner_window_ref, sheet_ref} or type(actions) is not list):
        return "incomplete", None
    if "press" not in actions:
        return "unsupported", None
    return "ready", _OpenPanelConfirmTreeObservation(
        app=owner_tree.app, bundle_id=owner_tree.bundle_id, snapshot=snapshot,
        sheet_ref=sheet_ref, button_ref=button_ref, tree=sheet,
    )


def _panel_tree_omits_elements(
    reply: _Reply, request: _PanelRequest,
) -> bool:
    """Whether the window tree is the right one but does not hold the whole panel.

    A real panel's sidebar and file list alone can exceed what one tree read returns, and its file list holds
    elements that always fail to read. The reads used instead must be complete.
    """

    data = reply.data
    if data is None or data.get("app") != request.app or data.get("root") != request.owner_window_ref:
        return False
    if data.get("truncated") is True:
        return data.get("stopped_by") in {"element_limit", "read_error"}
    kind, owner_tree = _owner_rooted_tree_observation(
        reply, app=request.app, owner_window_ref=request.owner_window_ref,
    )
    if kind != "ready" or owner_tree is None:
        return False
    sheets = [child for child in owner_tree.tree["children"] if child.get("role") == "AXSheet"]
    return len(sheets) == 1 and not _tree_subtree_complete(sheets[0])


def _open_panel_sheet_observation(
    reply: _Reply, request: _PanelButtonRequest,
) -> tuple[str, _OwnerRootedTreeObservation | None]:
    """The window's only sheet, from a tree that stops at the window's direct children."""

    kind, owner_tree = _owner_rooted_tree_observation(
        reply, app=request.app, owner_window_ref=request.owner_window_ref, require_owner_ref=True,
    )
    if kind != "ready" or owner_tree is None:
        return kind, None
    sheets = [child for child in owner_tree.tree["children"] if child.get("role") == "AXSheet"]
    if len(sheets) != 1:
        return "unsupported", None
    if type(sheets[0].get("ref")) is not str or sheets[0]["ref"] == request.owner_window_ref:
        return "incomplete", None
    return "ready", replace(owner_tree, tree=sheets[0])


def _open_panel_button_arguments(request: _PanelButtonRequest, sheet_ref: str) -> dict[str, Any]:
    return {
        "app": request.app, "role": "AXButton", "text": request.confirm_button_label,
        "exact": True, "root": sheet_ref,
    }


def _open_panel_button_observation(
    reply: _Reply, request: _PanelButtonRequest, panel: _OwnerRootedTreeObservation,
) -> tuple[str, _OpenPanelConfirmTreeObservation | None]:
    """The panel's only button with the exact label, from a complete search below the sheet."""

    data = reply.data
    if data is None or set(data) - _FIND_FIELDS or not _REQUIRED_FIND_FIELDS.issubset(data):
        return "incomplete", None
    if data["app"] != request.app or data["snapshot"] != panel.snapshot:
        return "target_mismatch", None
    if data["complete"] is not True or data["stopped_by"] is not None or type(data["matches"]) is not list:
        return "incomplete", None
    if any(not _valid_tree_element(match, panel.snapshot) for match in data["matches"]):
        return "incomplete", None
    buttons = [match for match in data["matches"] if match["role"] == "AXButton" and (
        match.get("title") == request.confirm_button_label or
        match.get("description") == request.confirm_button_label)]
    if len(buttons) != 1:
        return "unsupported", None
    button = buttons[0]
    sheet_ref = panel.tree["ref"]
    if (type(button.get("ref")) is not str or button["ref"] in {request.owner_window_ref, sheet_ref} or
            type(button.get("actions")) is not list):
        return "incomplete", None
    if "press" not in button["actions"]:
        return "unsupported", None
    return "ready", _OpenPanelConfirmTreeObservation(
        app=panel.app, bundle_id=panel.bundle_id, snapshot=panel.snapshot,
        sheet_ref=sheet_ref, button_ref=button["ref"], tree={"sheet": panel.tree, "button": button},
    )


def _observe_open_panel(
    transport: ToolsCallTransport, request: _PanelButtonRequest,
) -> tuple[str, _OpenPanelConfirmTreeObservation | None]:
    reply = _ui_tree_call(transport, request)
    if _dialog_cancelled(request) or not _panel_tree_omits_elements(reply, request):
        return _open_panel_confirm_tree_observation(reply, request)
    kind, panel = _open_panel_sheet_observation(_ui_tree_call(transport, request, max_depth=1), request)
    if kind != "ready" or panel is None or _dialog_cancelled(request):
        return kind if kind != "ready" else "incomplete", None
    try:
        found = _reply(transport(
            FIND_TOOL, _open_panel_button_arguments(request, panel.tree["ref"]),
            timeout=request.request_timeout_seconds,
        ))
    except Exception:
        return "incomplete", None
    return _open_panel_button_observation(found, request, panel)


async def _observe_open_panel_async(
    transport: AsyncToolsCallTransport, request: _PanelButtonRequest,
) -> tuple[str, _OpenPanelConfirmTreeObservation | None]:
    reply = await _ui_tree_call_async(transport, request)
    if _dialog_cancelled(request) or not _panel_tree_omits_elements(reply, request):
        return _open_panel_confirm_tree_observation(reply, request)
    kind, panel = _open_panel_sheet_observation(await _ui_tree_call_async(transport, request, max_depth=1), request)
    if kind != "ready" or panel is None or _dialog_cancelled(request):
        return kind if kind != "ready" else "incomplete", None
    try:
        found = _reply(await transport(
            FIND_TOOL, _open_panel_button_arguments(request, panel.tree["ref"]),
            timeout=request.request_timeout_seconds,
        ))
    except asyncio.CancelledError:
        raise
    except Exception:
        return "incomplete", None
    return _open_panel_button_observation(found, request, panel)


def _same_open_panel_confirm_tree(
    first: _OpenPanelConfirmTreeObservation, second: _OpenPanelConfirmTreeObservation,
) -> bool:
    return (
        first.app == second.app
        and first.bundle_id == second.bundle_id
        and first.snapshot == second.snapshot
        and first.sheet_ref == second.sheet_ref
        and first.button_ref == second.button_ref
        and first.tree == second.tree
    )


def _exact_label_text_fields(value: Mapping[str, Any], label: str) -> list[Mapping[str, Any]]:
    """Find the text fields that carry a label, on themselves or as the text right before them.

    The macOS save panel shows "Save As:" as a separate text and leaves its filename
    field without a label. The text counts only for the very next sibling, and only
    when that field has no label of its own, such as the tag field's.
    """

    matches: list[Mapping[str, Any]] = []
    if value.get("role") == "AXTextField" and (
            value.get("title") == label or value.get("description") == label):
        matches.append(value)
    previous: Mapping[str, Any] | None = None
    for child in value.get("children", []):
        if (previous is not None and previous.get("role") == "AXStaticText" and previous.get("value") == label and
                child.get("role") == "AXTextField" and not child.get("title") and not child.get("description")):
            matches.append(child)
        matches.extend(_exact_label_text_fields(child, label))
        previous = child
    return matches


def _save_panel_tree_call(
    transport: ToolsCallTransport, request: _SavePanelBasenameRequest | _SavePanelConfirmRequest,
) -> _Reply:
    """The whole window, or when an expanded panel does not fit, the window down to the panel's own controls."""

    reply = _ui_tree_call(transport, request)
    if not _panel_tree_omits_elements(reply, request) or _dialog_cancelled(request):
        return reply
    return replace(_ui_tree_call(transport, request, max_depth=_SAVE_PANEL_CONTROLS_DEPTH), panel_controls_only=True)


async def _save_panel_tree_call_async(
    transport: AsyncToolsCallTransport, request: _SavePanelBasenameRequest | _SavePanelConfirmRequest,
) -> _Reply:
    reply = await _ui_tree_call_async(transport, request)
    if not _panel_tree_omits_elements(reply, request) or _dialog_cancelled(request):
        return reply
    return replace(
        await _ui_tree_call_async(transport, request, max_depth=_SAVE_PANEL_CONTROLS_DEPTH),
        panel_controls_only=True,
    )


def _are_complete_siblings(value: Mapping[str, Any], controls: list[Mapping[str, Any]]) -> bool:
    """Whether one fully listed parent holds all the controls, and nothing in the controls was left out.

    When the tree leaves elements out, a label alone does not show that no other control has it. The panel's
    filename field and Save button are next to each other, so this is what identifies them instead.
    """

    children = value.get("children", [])
    if any(child is controls[0] for child in children):
        return (value.get("more_children", 0) == 0 and
                all(any(child is control for child in children) and _tree_subtree_complete(control)
                    for control in controls))
    return any(_are_complete_siblings(child, controls) for child in children)


def _tree_refs_are_unique(value: Mapping[str, Any]) -> bool:
    refs: set[str] = set()

    def collect(element: Mapping[str, Any]) -> bool:
        ref = element.get("ref")
        if ref is not None:
            if ref in refs:
                return False
            refs.add(ref)
        return all(collect(child) for child in element.get("children", []))

    return collect(value)


def _save_panel_basename_tree_observation(
    reply: _Reply, request: _SavePanelBasenameRequest,
) -> tuple[str, _SavePanelBasenameTreeObservation | None]:
    kind, owner_tree = _owner_rooted_tree_observation(
        reply, app=request.app, owner_window_ref=request.owner_window_ref, require_owner_ref=True,
    )
    if kind != "ready" or owner_tree is None:
        return kind, None
    tree = owner_tree.tree
    if not _tree_refs_are_unique(tree):
        return "incomplete", None
    sheets = [child for child in tree["children"] if child.get("role") == "AXSheet"]
    if len(sheets) != 1:
        return "unsupported", None
    sheet = sheets[0]
    sheet_ref = sheet.get("ref")
    if (type(sheet_ref) is not str or _REF_PATTERN.fullmatch(sheet_ref) is None or
            not sheet_ref.startswith(owner_tree.snapshot + ".") or sheet_ref == request.owner_window_ref or
            not (reply.panel_controls_only or _tree_subtree_complete(sheet))):
        return "incomplete", None
    fields = _exact_label_text_fields(sheet, request.expected_filename_field_label)
    if len(fields) != 1:
        return ("missing_field" if not fields else "ambiguous_field"), None
    field = fields[0]
    if reply.panel_controls_only and not _are_complete_siblings(sheet, [field]):
        return "incomplete", None
    field_ref = field.get("ref")
    actions = field.get("actions")
    if (type(field_ref) is not str or _REF_PATTERN.fullmatch(field_ref) is None or
            not field_ref.startswith(owner_tree.snapshot + ".") or
            field_ref in {request.owner_window_ref, sheet_ref} or
            type(actions) is not list or type(field.get("value")) is not str):
        return "incomplete", None
    if "set_value" not in actions:
        return "unsupported_action", None
    return "ready", _SavePanelBasenameTreeObservation(
        app=owner_tree.app, bundle_id=owner_tree.bundle_id, snapshot=owner_tree.snapshot,
        sheet_ref=sheet_ref, field_ref=field_ref,
        value_matches=field["value"] == request.expected_basename, tree=sheet,
    )


def _save_panel_confirm_tree_observation(
    reply: _Reply, request: _SavePanelConfirmRequest,
) -> tuple[str, _SavePanelConfirmTreeObservation | None]:
    kind, owner_tree = _owner_rooted_tree_observation(
        reply, app=request.app, owner_window_ref=request.owner_window_ref, require_owner_ref=True,
    )
    if kind != "ready" or owner_tree is None:
        return kind, None
    tree = owner_tree.tree
    if not _tree_refs_are_unique(tree):
        return "incomplete", None
    sheets = [child for child in tree["children"] if child.get("role") == "AXSheet"]
    if len(sheets) != 1:
        return "unsupported", None
    sheet = sheets[0]
    sheet_ref = sheet.get("ref")
    if (type(sheet_ref) is not str or sheet_ref == request.owner_window_ref or
            not sheet_ref.startswith(owner_tree.snapshot + ".") or
            not (reply.panel_controls_only or _tree_subtree_complete(sheet))):
        return "incomplete", None
    fields = _exact_label_text_fields(sheet, request.expected_filename_field_label)
    buttons = _exact_label_buttons(sheet, request.save_button_label)
    if len(fields) != 1 or len(buttons) != 1:
        return "unsupported", None
    field, button = fields[0], buttons[0]
    if reply.panel_controls_only and not _are_complete_siblings(sheet, [field, button]):
        return "incomplete", None
    field_ref = field.get("ref")
    button_ref = button.get("ref")
    if (type(field_ref) is not str or field_ref == request.owner_window_ref or field_ref == sheet_ref or
            not field_ref.startswith(owner_tree.snapshot + ".") or type(field.get("value")) is not str or
            type(button_ref) is not str or button_ref == request.owner_window_ref or button_ref == sheet_ref or
            not button_ref.startswith(owner_tree.snapshot + ".") or type(button.get("actions")) is not list):
        return "incomplete", None
    if field["value"] != request.expected_basename:
        return "value_mismatch", None
    if "press" not in button["actions"]:
        return "unsupported", None
    return "ready", _SavePanelConfirmTreeObservation(
        app=owner_tree.app, bundle_id=owner_tree.bundle_id, snapshot=owner_tree.snapshot,
        sheet_ref=sheet_ref, field_ref=field_ref, button_ref=button_ref, tree=sheet,
    )


def _same_save_panel_confirm_tree(
    first: _SavePanelConfirmTreeObservation, second: _SavePanelConfirmTreeObservation,
) -> bool:
    return (
        first.app == second.app
        and first.bundle_id == second.bundle_id
        and first.snapshot == second.snapshot
        and first.sheet_ref == second.sheet_ref
        and first.field_ref == second.field_ref
        and first.button_ref == second.button_ref
        and first.tree == second.tree
    )


def _same_save_panel_basename_tree(
    first: _SavePanelBasenameTreeObservation, second: _SavePanelBasenameTreeObservation,
) -> bool:
    return (
        first.app == second.app
        and first.bundle_id == second.bundle_id
        and first.snapshot == second.snapshot
        and first.sheet_ref == second.sheet_ref
        and first.field_ref == second.field_ref
        and first.tree == second.tree
    )


def _same_save_panel_after_action(
    before: _SavePanelBasenameTreeObservation,
    after: _SavePanelBasenameTreeObservation,
    *,
    field_value_may_change: bool,
) -> bool:
    """Compare the panel across an action, which gives every element a new ref.

    Refs are unique in both trees, so an element matches when it is at the same
    place with the same content, and the sheet and field are the same two elements.
    """

    before_matches = 0
    after_matches = 0

    def same_tree(left: Any, right: Any) -> bool:
        nonlocal before_matches, after_matches
        if isinstance(left, Mapping) and isinstance(right, Mapping):
            if set(left) != set(right):
                return False
            target = left.get("ref") == before.field_ref
            if (target != (right.get("ref") == after.field_ref) or
                    (left.get("ref") == before.sheet_ref) != (right.get("ref") == after.sheet_ref)):
                return False
            if target:
                before_matches += 1
                after_matches += 1
            return all(
                key == "ref" or (key == "value" and target and field_value_may_change) or
                same_tree(left[key], right[key])
                for key in left
            )
        if type(left) is list and type(right) is list:
            return len(left) == len(right) and all(same_tree(a, b) for a, b in zip(left, right))
        return left == right

    return (
        before.app == after.app
        and before.bundle_id == after.bundle_id
        and same_tree(before.tree, after.tree)
        and before_matches == 1
        and after_matches == 1
    )


def _save_panel_basename_visual_handoff(
    *, action_attempted: bool = False, observed: bool | None = False,
) -> NativeSavePanelBasenameResult:
    return NativeSavePanelBasenameResult(
        status="visual_handoff",
        action_attempted=action_attempted,
        observed=observed,
        fallback=VISUAL_FALLBACK,
        fallback_guidance=DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE,
    )


def _dialog_sheet_ref(reply: _Reply, request: _DialogCancelRequest) -> tuple[str, str | None]:
    kind, owner_tree = _owner_rooted_tree_observation(
        reply, app=request.app, owner_window_ref=request.owner_window_ref,
    )
    if kind != "ready" or owner_tree is None:
        return kind, None
    snapshot = owner_tree.snapshot
    tree = owner_tree.tree
    sheets = [child for child in tree["children"] if child.get("role") == "AXSheet"]
    if len(sheets) != 1:
        return "unsupported", None
    sheet = sheets[0]
    sheet_ref = sheet.get("ref")
    if (type(sheet_ref) is not str or _REF_PATTERN.fullmatch(sheet_ref) is None or
            not sheet_ref.startswith(snapshot + ".") or sheet_ref == request.owner_window_ref or
            type(sheet.get("actions")) is not list):
        return "incomplete", None
    if "cancel" not in sheet["actions"]:
        return "unsupported", None
    return "ready", sheet_ref


def _dialog_sheet_observation(
    reply: _Reply, request: _DialogCancelRequest,
) -> tuple[str, _DialogSheetObservation | None]:
    kind, sheet_ref = _dialog_sheet_ref(reply, request)
    if kind != "ready" or sheet_ref is None or reply.data is None:
        return kind, None
    return "ready", _DialogSheetObservation(
        snapshot=reply.data["snapshot"], sheet_ref=sheet_ref,
        tree=next(child for child in reply.data["tree"]["children"] if child.get("ref") == sheet_ref),
    )


_CancelTarget = Union[_DialogSheetObservation, _OpenPanelConfirmTreeObservation]


def _observe_cancel_target(
    transport: ToolsCallTransport, request: _DialogCancelRequest,
) -> tuple[str, _CancelTarget | None]:
    """The sheet itself, or its cancel button when the caller names one."""

    if request.cancel_button_label is None:
        return _dialog_sheet_observation(_ui_tree_call(transport, request), request)
    return _observe_open_panel(transport, request)


async def _observe_cancel_target_async(
    transport: AsyncToolsCallTransport, request: _DialogCancelRequest,
) -> tuple[str, _CancelTarget | None]:
    if request.cancel_button_label is None:
        return _dialog_sheet_observation(await _ui_tree_call_async(transport, request), request)
    return await _observe_open_panel_async(transport, request)


def _cancel_target_call(transport: ToolsCallTransport, request: _DialogCancelRequest, target: _CancelTarget) -> bool:
    if isinstance(target, _OpenPanelConfirmTreeObservation):
        return _press_action_call(transport, request, target.button_ref)
    return _cancel_action_call(transport, request, target.sheet_ref)


async def _cancel_target_call_async(
    transport: AsyncToolsCallTransport, request: _DialogCancelRequest, target: _CancelTarget,
) -> bool:
    if isinstance(target, _OpenPanelConfirmTreeObservation):
        return await _press_action_call_async(transport, request, target.button_ref)
    return await _cancel_action_call_async(transport, request, target.sheet_ref)


def _cancel_action_call(transport: ToolsCallTransport, request: _DialogCancelRequest, ref: str) -> bool:
    arguments = {"app": request.app, "ref": ref, "action": "cancel"}
    try:
        raw = transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds)
        return _exact_cancel_unsupported_error(raw)
    except TimeoutError:
        return False
    except Exception:
        return False


async def _cancel_action_call_async(
    transport: AsyncToolsCallTransport, request: _DialogCancelRequest, ref: str,
) -> bool:
    arguments = {"app": request.app, "ref": ref, "action": "cancel"}
    try:
        raw = await transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds)
        return _exact_cancel_unsupported_error(raw)
    except asyncio.CancelledError:
        raise
    except TimeoutError:
        return False
    except Exception:
        return False


def _exact_unsupported_action_error(raw: Any, action: str) -> bool:
    if not isinstance(raw, Mapping):
        return False
    response: Mapping[str, Any] = raw
    if "result" in response:
        nested = response.get("result")
        if not isinstance(nested, Mapping):
            return False
        response = nested
    if response.get("isError") is not True:
        return False
    parsed = _error_details(response)
    if parsed is None or parsed[0] != "ACTION_UNSUPPORTED" or parsed[1] is not False:
        return False
    content = response.get("content")
    if not isinstance(content, list) or len(content) != 1 or not isinstance(content[0], Mapping):
        return False
    encoded = content[0].get("text")
    if content[0].get("type") != "text" or type(encoded) is not str or len(encoded) > 16_384:
        return False
    try:
        root = json.loads(encoded, object_pairs_hook=_strict_object, parse_constant=_reject_json_constant)
    except (ValueError, TypeError, RecursionError):
        return False
    if not isinstance(root, Mapping) or not isinstance(root.get("error"), Mapping):
        return False
    error = root["error"]
    message = error.get("message")
    return (
        error.get("retry") == "fix" and type(message) is str and
        f"does not offer {action} now" in message.lower() and "no action was sent" in message.lower()
    )


def _exact_cancel_unsupported_error(raw: Any) -> bool:
    return _exact_unsupported_action_error(raw, "cancel")


def _press_action_call(
    transport: ToolsCallTransport, request: _PanelButtonRequest, ref: str,
) -> bool:
    arguments = {"app": request.app, "ref": ref, "action": "press"}
    try:
        raw = transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds)
        return _exact_unsupported_action_error(raw, "press")
    except Exception:
        return False


async def _press_action_call_async(
    transport: AsyncToolsCallTransport, request: _PanelButtonRequest, ref: str,
) -> bool:
    arguments = {"app": request.app, "ref": ref, "action": "press"}
    try:
        raw = await transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds)
        return _exact_unsupported_action_error(raw, "press")
    except asyncio.CancelledError:
        raise
    except Exception:
        return False


def _save_panel_confirm_action_call(
    transport: ToolsCallTransport, request: _SavePanelConfirmRequest, ref: str,
) -> bool:
    arguments = {"app": request.app, "ref": ref, "action": "press", "background": True}
    try:
        raw = transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds)
        return _exact_unsupported_action_error(raw, "press")
    except Exception:
        return False


async def _save_panel_confirm_action_call_async(
    transport: AsyncToolsCallTransport, request: _SavePanelConfirmRequest, ref: str,
) -> bool:
    arguments = {"app": request.app, "ref": ref, "action": "press", "background": True}
    try:
        raw = await transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds)
        return _exact_unsupported_action_error(raw, "press")
    except asyncio.CancelledError:
        raise
    except Exception:
        return False


def _save_panel_action_reply(raw: Any) -> _Reply:
    reply = _reply(raw)
    if reply.error_code != "ACTION_UNSUPPORTED":
        return reply
    return _Reply(
        error_code=reply.error_code,
        delivered=reply.delivered,
        structural_unsupported=_exact_unsupported_action_error(raw, "set_value"),
        invalid=reply.invalid,
    )


def _save_panel_basename_action_call(
    transport: ToolsCallTransport, request: _SavePanelBasenameRequest, ref: str,
) -> _Reply:
    arguments = {
        "app": request.app,
        "ref": ref,
        "action": "set_value",
        "value": request.expected_basename,
        "background": True,
    }
    try:
        raw = transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds)
        return _save_panel_action_reply(raw)
    except TimeoutError:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")
    except Exception:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")


async def _save_panel_basename_action_call_async(
    transport: AsyncToolsCallTransport, request: _SavePanelBasenameRequest, ref: str,
) -> _Reply:
    arguments = {
        "app": request.app,
        "ref": ref,
        "action": "set_value",
        "value": request.expected_basename,
        "background": True,
    }
    try:
        raw = await transport(ACTION_TOOL, arguments, timeout=request.request_timeout_seconds)
        return _save_panel_action_reply(raw)
    except asyncio.CancelledError:
        raise
    except TimeoutError:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")
    except Exception:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")


def _after_save_panel_basename_action(
    reply: _Reply,
    request: _SavePanelBasenameRequest,
    baseline: _SavePanelBasenameTreeObservation,
    action_reply: _Reply,
    *,
    was_cancelled: bool,
) -> NativeSavePanelBasenameResult:
    kind, observed = _save_panel_basename_tree_observation(reply, request)
    if kind != "ready" or observed is None:
        return NativeSavePanelBasenameResult(
            status="cancelled" if was_cancelled else "outcome_unknown",
            action_attempted=True,
        )
    if was_cancelled:
        return NativeSavePanelBasenameResult(
            status="cancelled", action_attempted=True, observed=True,
        )
    if action_reply.structural_unsupported:
        if _same_save_panel_after_action(baseline, observed, field_value_may_change=False):
            return _save_panel_basename_visual_handoff(action_attempted=True, observed=True)
        return NativeSavePanelBasenameResult(status="outcome_unknown", action_attempted=True)
    if not _same_save_panel_after_action(baseline, observed, field_value_may_change=True):
        return NativeSavePanelBasenameResult(status="outcome_unknown", action_attempted=True)
    if observed.value_matches:
        return NativeSavePanelBasenameResult(
            status="verified", action_attempted=True, observed=True, verified=True,
            owner_window_ref=request.owner_window_ref,
        )
    return NativeSavePanelBasenameResult(
        status="outcome_unknown", action_attempted=True, observed=True,
    )


def _save_panel_confirm_visual_handoff(
    *, action_attempted: bool = False,
) -> NativeSavePanelConfirmResult:
    return NativeSavePanelConfirmResult(
        status="visual_handoff",
        action_attempted=action_attempted,
        panel_closed=False if action_attempted else None,
        fallback=VISUAL_FALLBACK,
        fallback_guidance=DIALOG_SAVE_CONFIRM_VISUAL_GUIDANCE,
    )


def _after_save_panel_confirm(
    reply: _Reply,
    request: _SavePanelConfirmRequest,
    *,
    exact_unsupported: bool,
    was_cancelled: bool,
) -> NativeSavePanelConfirmResult:
    kind = _dialog_summary_kind(reply, request)
    if kind == "closed":
        return NativeSavePanelConfirmResult(
            status="verified", action_attempted=True, panel_closed=True, verified=True,
        )
    if was_cancelled:
        return NativeSavePanelConfirmResult(
            status="cancelled", action_attempted=True,
            panel_closed=False if kind == "matching" else None,
        )
    if exact_unsupported and kind == "matching":
        return _save_panel_confirm_visual_handoff(action_attempted=True)
    return NativeSavePanelConfirmResult(
        status="outcome_unknown", action_attempted=True,
        panel_closed=False if kind == "matching" else None,
    )


def _after_dialog_cancel(
    reply: _Reply,
    request: _DialogCancelRequest,
    *,
    exact_unsupported: bool,
    was_cancelled: bool,
) -> NativeDialogCancelResult:
    kind = _dialog_summary_kind(reply, request)
    if kind == "closed":
        return NativeDialogCancelResult(status="verified", action_attempted=True, observed=True, verified=True)
    if was_cancelled:
        return NativeDialogCancelResult(
            status="cancelled", action_attempted=True, observed=False if kind == "matching" else None,
        )
    if exact_unsupported and kind == "matching":
        return _dialog_visual_handoff(action_attempted=True)
    return NativeDialogCancelResult(
        status="outcome_unknown", action_attempted=True, observed=False if kind == "matching" else None,
    )


def _after_open_panel_confirm(
    reply: _Reply,
    request: _OpenPanelConfirmRequest,
    *,
    exact_unsupported: bool,
    was_cancelled: bool,
) -> NativeOpenPanelConfirmResult:
    kind = _dialog_summary_kind(reply, request)
    if kind == "closed":
        return NativeOpenPanelConfirmResult(
            status="verified", action_attempted=True, panel_closed=True, verified=True,
        )
    if was_cancelled:
        return NativeOpenPanelConfirmResult(
            status="cancelled", action_attempted=True, panel_closed=False if kind == "matching" else None,
        )
    if exact_unsupported and kind == "matching":
        return _open_panel_confirm_visual_handoff(action_attempted=True)
    return NativeOpenPanelConfirmResult(
        status="outcome_unknown", action_attempted=True,
        panel_closed=False if kind == "matching" else None,
    )


def run_native_dialog_cancel_workflow(
    transport: ToolsCallTransport,
    *,
    app: str,
    owner_window_ref: str,
    expected_panel_kind: str,
    cancel_button_label: str | None = None,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeDialogCancelResult:
    """Cancel one owner-bound native Open/Save sheet once and verify it by readback.

    This helper never reads filenames or sends visual input. The app and owner ref
    must come from the caller's existing session and a current AXWindow observation.

    A real macOS panel's sheet offers no cancel action, so pass ``cancel_button_label``,
    the exact localized text of its Cancel button; that one button is then pressed instead.
    ``verified`` means that the panel closed. The helper cannot tell a wrong label, such as
    that of the Save button, from the right one.
    """

    request = _dialog_cancel_request(
        transport, app=app, owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind, cancel_button_label=cancel_button_label,
        request_timeout_seconds=request_timeout_seconds, cancelled=cancelled,
    )
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    inspected = _dialog_inspect_call(transport, request)
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    summary_kind = _dialog_summary_kind(inspected, request)
    if summary_kind == "incomplete":
        return _dialog_visual_handoff()
    if summary_kind != "matching":
        return NativeDialogCancelResult(status="needs_review")

    tree_kind, first_tree = _observe_cancel_target(transport, request)
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    if tree_kind == "target_mismatch":
        return NativeDialogCancelResult(status="needs_review")
    if tree_kind != "ready" or first_tree is None:
        return _dialog_visual_handoff()
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")

    rechecked = _dialog_inspect_call(transport, request)
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    rechecked_kind = _dialog_summary_kind(rechecked, request)
    if rechecked_kind == "incomplete":
        return _dialog_visual_handoff()
    if rechecked_kind != "matching":
        return NativeDialogCancelResult(status="needs_review")
    rechecked_tree_kind, second_tree = _observe_cancel_target(transport, request)
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    if rechecked_tree_kind == "target_mismatch":
        return NativeDialogCancelResult(status="needs_review")
    if rechecked_tree_kind != "ready" or second_tree is None:
        return _dialog_visual_handoff()
    if first_tree != second_tree:
        return NativeDialogCancelResult(status="needs_review")
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")

    identity = _owner_window_identity(_window_list_call(transport, request), request)
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    if identity is None:
        return _dialog_visual_handoff()

    exact_unsupported = _cancel_target_call(transport, request, first_tree)
    readback, request = _read_after_action(transport, request, identity, _panel_readback)
    return _after_dialog_cancel(
        readback, request,
        exact_unsupported=exact_unsupported,
        was_cancelled=_dialog_cancelled(request),
    )


async def run_native_dialog_cancel_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    app: str,
    owner_window_ref: str,
    expected_panel_kind: str,
    cancel_button_label: str | None = None,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeDialogCancelResult:
    """Async counterpart using the caller's existing async MCP transport."""

    request = _dialog_cancel_request(
        transport, app=app, owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind, cancel_button_label=cancel_button_label,
        request_timeout_seconds=request_timeout_seconds, cancelled=cancelled,
    )
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    try:
        inspected = await _dialog_inspect_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeDialogCancelResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    summary_kind = _dialog_summary_kind(inspected, request)
    if summary_kind == "incomplete":
        return _dialog_visual_handoff()
    if summary_kind != "matching":
        return NativeDialogCancelResult(status="needs_review")
    try:
        tree_kind, first_tree = await _observe_cancel_target_async(transport, request)
    except asyncio.CancelledError:
        return NativeDialogCancelResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    if tree_kind == "target_mismatch":
        return NativeDialogCancelResult(status="needs_review")
    if tree_kind != "ready" or first_tree is None:
        return _dialog_visual_handoff()
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")

    try:
        rechecked = await _dialog_inspect_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeDialogCancelResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    rechecked_kind = _dialog_summary_kind(rechecked, request)
    if rechecked_kind == "incomplete":
        return _dialog_visual_handoff()
    if rechecked_kind != "matching":
        return NativeDialogCancelResult(status="needs_review")
    try:
        rechecked_tree_kind, second_tree = await _observe_cancel_target_async(transport, request)
    except asyncio.CancelledError:
        return NativeDialogCancelResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    if rechecked_tree_kind == "target_mismatch":
        return NativeDialogCancelResult(status="needs_review")
    if rechecked_tree_kind != "ready" or second_tree is None:
        return _dialog_visual_handoff()
    if first_tree != second_tree:
        return NativeDialogCancelResult(status="needs_review")
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")

    try:
        listed = await _window_list_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeDialogCancelResult(status="cancelled")
    identity = _owner_window_identity(listed, request)
    if _dialog_cancelled(request):
        return NativeDialogCancelResult(status="cancelled")
    if identity is None:
        return _dialog_visual_handoff()

    try:
        exact_unsupported = await _cancel_target_call_async(transport, request, first_tree)
        action_cancelled = False
    except asyncio.CancelledError:
        exact_unsupported = False
        action_cancelled = True
    readback, request, readback_cancelled = await _read_after_action_async(
        transport, request, identity, _panel_readback_async,
    )
    return _after_dialog_cancel(
        readback, request,
        exact_unsupported=exact_unsupported,
        was_cancelled=action_cancelled or readback_cancelled or _dialog_cancelled(request),
    )


def run_native_open_panel_confirm_workflow(
    transport: ToolsCallTransport,
    *,
    app: str,
    owner_window_ref: str,
    expected_panel_kind: str,
    expected_basename: str,
    confirm_button_label: str,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeOpenPanelConfirmResult:
    """Press one exact Open-panel confirmation button and verify only panel closure.

    The expected basename and localized button label are caller-provided. The helper
    reads the basename for exact comparison but never returns or logs filenames/paths.
    It never selects rows and uses only the existing caller-owned MCP transport.
    """

    request = _open_panel_confirm_request(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    inspected = _dialog_inspect_call(transport, request)
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    selection_kind = _open_panel_selection_kind(inspected, request)
    if selection_kind == "incomplete":
        return _open_panel_confirm_visual_handoff()
    if selection_kind != "matching":
        return NativeOpenPanelConfirmResult(status="needs_review")

    tree_kind, first_tree = _observe_open_panel(transport, request)
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    if tree_kind == "target_mismatch":
        return NativeOpenPanelConfirmResult(status="needs_review")
    if tree_kind != "ready" or first_tree is None:
        return _open_panel_confirm_visual_handoff()
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")

    rechecked = _dialog_inspect_call(transport, request)
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    rechecked_kind = _open_panel_selection_kind(rechecked, request)
    if rechecked_kind == "incomplete":
        return _open_panel_confirm_visual_handoff()
    if rechecked_kind != "matching":
        return NativeOpenPanelConfirmResult(status="needs_review")
    rechecked_tree_kind, second_tree = _observe_open_panel(transport, request)
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    if rechecked_tree_kind == "target_mismatch":
        return NativeOpenPanelConfirmResult(status="needs_review")
    if rechecked_tree_kind != "ready" or second_tree is None:
        return _open_panel_confirm_visual_handoff()
    if not _same_open_panel_confirm_tree(first_tree, second_tree):
        return NativeOpenPanelConfirmResult(status="needs_review")
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")

    identity = _owner_window_identity(_window_list_call(transport, request), request)
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    if identity is None:
        return _open_panel_confirm_visual_handoff()

    exact_unsupported = _press_action_call(transport, request, first_tree.button_ref)
    readback, request = _read_after_action(transport, request, identity, _panel_readback)
    return _after_open_panel_confirm(
        readback,
        request,
        exact_unsupported=exact_unsupported,
        was_cancelled=_dialog_cancelled(request),
    )


async def run_native_open_panel_confirm_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    app: str,
    owner_window_ref: str,
    expected_panel_kind: str,
    expected_basename: str,
    confirm_button_label: str,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeOpenPanelConfirmResult:
    """Async counterpart using the caller's existing async MCP transport."""

    request = _open_panel_confirm_request(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    try:
        inspected = await _dialog_inspect_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeOpenPanelConfirmResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    selection_kind = _open_panel_selection_kind(inspected, request)
    if selection_kind == "incomplete":
        return _open_panel_confirm_visual_handoff()
    if selection_kind != "matching":
        return NativeOpenPanelConfirmResult(status="needs_review")
    try:
        tree_kind, first_tree = await _observe_open_panel_async(transport, request)
    except asyncio.CancelledError:
        return NativeOpenPanelConfirmResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    if tree_kind == "target_mismatch":
        return NativeOpenPanelConfirmResult(status="needs_review")
    if tree_kind != "ready" or first_tree is None:
        return _open_panel_confirm_visual_handoff()
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    try:
        rechecked = await _dialog_inspect_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeOpenPanelConfirmResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    rechecked_kind = _open_panel_selection_kind(rechecked, request)
    if rechecked_kind == "incomplete":
        return _open_panel_confirm_visual_handoff()
    if rechecked_kind != "matching":
        return NativeOpenPanelConfirmResult(status="needs_review")
    try:
        rechecked_tree_kind, second_tree = await _observe_open_panel_async(transport, request)
    except asyncio.CancelledError:
        return NativeOpenPanelConfirmResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    if rechecked_tree_kind == "target_mismatch":
        return NativeOpenPanelConfirmResult(status="needs_review")
    if rechecked_tree_kind != "ready" or second_tree is None:
        return _open_panel_confirm_visual_handoff()
    if not _same_open_panel_confirm_tree(first_tree, second_tree):
        return NativeOpenPanelConfirmResult(status="needs_review")
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")

    try:
        listed = await _window_list_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeOpenPanelConfirmResult(status="cancelled")
    identity = _owner_window_identity(listed, request)
    if _dialog_cancelled(request):
        return NativeOpenPanelConfirmResult(status="cancelled")
    if identity is None:
        return _open_panel_confirm_visual_handoff()

    try:
        exact_unsupported = await _press_action_call_async(transport, request, first_tree.button_ref)
        action_cancelled = False
    except asyncio.CancelledError:
        exact_unsupported = False
        action_cancelled = True
    readback, request, readback_cancelled = await _read_after_action_async(
        transport, request, identity, _panel_readback_async,
    )
    return _after_open_panel_confirm(
        readback,
        request,
        exact_unsupported=exact_unsupported,
        was_cancelled=action_cancelled or readback_cancelled or _dialog_cancelled(request),
    )


def _open_panel_receiver_receipt_request(
    transport: Any,
    *,
    app: Any,
    owner_window_ref: Any,
    expected_panel_kind: Any,
    expected_basename: Any,
    confirm_button_label: Any,
    request_timeout_seconds: Any,
    cancelled: Any,
    receiver_observer: Any,
) -> _OpenPanelConfirmRequest:
    if not callable(receiver_observer):
        raise NativeOpenPanelReceiverReceiptWorkflowInputError(
            "receiver_observer must be a callable read-only receipt observer",
        )
    return _open_panel_confirm_request(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )


def _open_panel_receipt_result_without_observer(
    panel_result: NativeOpenPanelConfirmResult,
) -> NativeOpenPanelReceiverReceiptResult:
    allowed_panel_statuses = {"cancelled", "needs_review", "visual_handoff", "outcome_unknown"}
    if panel_result.status in allowed_panel_statuses:
        panel_status = panel_result.status
    else:
        panel_status = "outcome_unknown"
    return NativeOpenPanelReceiverReceiptResult(
        status=panel_status,
        panel_status=panel_status,
        panel_confirmed=False,
        action_attempted=panel_result.action_attempted is True,
        fallback=panel_result.fallback,
        fallback_guidance=panel_result.fallback_guidance,
    )


def _open_panel_is_confirmed(panel_result: NativeOpenPanelConfirmResult) -> bool:
    return (
        panel_result.status == "verified"
        and panel_result.panel_closed is True
        and panel_result.verified is True
    )


def _open_panel_receiver_receipt_result(
    receiver_verified: bool | None,
    *,
    action_attempted: bool,
) -> NativeOpenPanelReceiverReceiptResult:
    if receiver_verified is True:
        status = "receiver_verified"
    elif receiver_verified is False:
        status = "receiver_not_confirmed"
    else:
        status = "outcome_unknown"
    return NativeOpenPanelReceiverReceiptResult(
        status=status,
        panel_status="verified",
        panel_confirmed=True,
        receiver_verified=receiver_verified,
        action_attempted=action_attempted,
    )


def _call_receiver_observer(receiver_observer: Callable[[], bool]) -> bool | None:
    try:
        receipt = receiver_observer()
    except (Exception, asyncio.CancelledError):
        return None
    if type(receipt) is bool:
        return receipt
    if inspect.iscoroutine(receipt):
        receipt.close()
    return None


async def _call_receiver_observer_async(
    receiver_observer: Callable[[], bool | Awaitable[bool]],
) -> bool | None:
    try:
        receipt = receiver_observer()
        if inspect.isawaitable(receipt):
            observer_task = asyncio.ensure_future(receipt)
            while True:
                try:
                    receipt = await asyncio.shield(observer_task)
                    break
                except asyncio.CancelledError:
                    if not observer_task.done():
                        continue
                    try:
                        receipt = observer_task.result()
                    except (Exception, asyncio.CancelledError):
                        return None
                    break
    except (Exception, asyncio.CancelledError):
        return None
    return receipt if type(receipt) is bool else None


def _async_task_cancellation_pending() -> bool:
    task = asyncio.current_task()
    if task is None:
        return False
    cancelling = getattr(task, "cancelling", None)
    if callable(cancelling):
        return cancelling() > 0
    # Task.cancelling() was added after the repository's supported Python 3.9
    # baseline. CPython 3.9/3.10 expose an undelivered cancellation here.
    return getattr(task, "_must_cancel", False) is True


def run_native_open_panel_receiver_receipt_workflow(
    transport: ToolsCallTransport,
    *,
    app: str,
    owner_window_ref: str,
    expected_panel_kind: str,
    expected_basename: str,
    confirm_button_label: str,
    receiver_observer: Callable[[], bool],
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeOpenPanelReceiverReceiptResult:
    """Confirm an Open panel, then inspect caller-owned receiver receipt state.

    The observer must be a read-only caller-owned check of receiver-side evidence:
    exact True means receipt is verified and exact False means it is not confirmed.
    It takes no arguments; callers that need app-specific context may close over it.
    The observer must be a finite, bounded check. request_timeout_seconds bounds only
    MCP transport calls and does not cover the observer; the caller must enforce its
    own observer bound.
    The callback runs once only after a verified panel-closure readback. This wrapper
    returns only fixed statuses and booleans and never serializes receiver data.
    """

    request = _open_panel_receiver_receipt_request(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        receiver_observer=receiver_observer,
    )
    if _dialog_cancelled(request):
        return NativeOpenPanelReceiverReceiptResult(status="cancelled", panel_status="cancelled")

    panel_result = run_native_open_panel_confirm_workflow(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if not _open_panel_is_confirmed(panel_result):
        return _open_panel_receipt_result_without_observer(panel_result)
    if _dialog_cancelled(request):
        return NativeOpenPanelReceiverReceiptResult(
            status="cancelled",
            panel_status="verified",
            panel_confirmed=True,
            action_attempted=panel_result.action_attempted is True,
        )

    receiver_verified = _call_receiver_observer(receiver_observer)
    return _open_panel_receiver_receipt_result(
        receiver_verified,
        action_attempted=panel_result.action_attempted is True,
    )


async def run_native_open_panel_receiver_receipt_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    app: str,
    owner_window_ref: str,
    expected_panel_kind: str,
    expected_basename: str,
    confirm_button_label: str,
    receiver_observer: Callable[[], bool | Awaitable[bool]],
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeOpenPanelReceiverReceiptResult:
    """Async counterpart that waits out an observer once it has started.

    The observer must be a finite, bounded, read-only caller-owned check.
    request_timeout_seconds bounds only MCP transport calls and does not cover the
    observer. Once started, the workflow shields and awaits it to preserve a strict
    boolean result, so callers must enforce the observer's own finite bound.
    """

    request = _open_panel_receiver_receipt_request(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        receiver_observer=receiver_observer,
    )
    if _dialog_cancelled(request) or _async_task_cancellation_pending():
        return NativeOpenPanelReceiverReceiptResult(status="cancelled", panel_status="cancelled")

    transport_cancelled = False

    async def tracked_transport(
        tool_name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        nonlocal transport_cancelled
        try:
            return await transport(tool_name, arguments, timeout=timeout)
        except asyncio.CancelledError:
            transport_cancelled = True
            raise

    panel_result = await run_native_open_panel_confirm_workflow_async(
        tracked_transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind=expected_panel_kind,
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if not _open_panel_is_confirmed(panel_result):
        return _open_panel_receipt_result_without_observer(panel_result)
    if (_dialog_cancelled(request) or transport_cancelled or
            _async_task_cancellation_pending()):
        return NativeOpenPanelReceiverReceiptResult(
            status="cancelled",
            panel_status="verified",
            panel_confirmed=True,
            action_attempted=panel_result.action_attempted is True,
        )

    receiver_verified = await _call_receiver_observer_async(receiver_observer)
    return _open_panel_receiver_receipt_result(
        receiver_verified,
        action_attempted=panel_result.action_attempted is True,
    )


def _save_panel_receiver_receipt_request(
    transport: Any,
    *,
    confirm_save: Any,
    app: Any,
    owner_window_ref: Any,
    expected_filename_field_label: Any,
    expected_basename: Any,
    save_button_label: Any,
    request_timeout_seconds: Any,
    cancelled: Any,
    receiver_observer: Any,
) -> _SavePanelConfirmRequest:
    if confirm_save is not True:
        raise NativeSavePanelReceiverReceiptWorkflowInputError(
            "confirm_save must be exactly True",
        )
    if not callable(receiver_observer):
        raise NativeSavePanelReceiverReceiptWorkflowInputError(
            "receiver_observer must be a callable read-only receipt observer",
        )
    try:
        return _save_panel_confirm_request(
            transport,
            confirm_save=confirm_save,
            app=app,
            owner_window_ref=owner_window_ref,
            expected_filename_field_label=expected_filename_field_label,
            expected_basename=expected_basename,
            save_button_label=save_button_label,
            request_timeout_seconds=request_timeout_seconds,
            cancelled=cancelled,
        )
    except NativeSavePanelConfirmWorkflowInputError:
        raise NativeSavePanelReceiverReceiptWorkflowInputError(
            "invalid Save-panel receiver receipt request",
        ) from None


def _save_panel_is_confirmed(panel_result: NativeSavePanelConfirmResult) -> bool:
    return (
        panel_result.status == "verified"
        and panel_result.panel_closed is True
        and panel_result.verified is True
    )


def _save_panel_receipt_result_without_observer(
    panel_result: NativeSavePanelConfirmResult,
) -> NativeSavePanelReceiverReceiptResult:
    allowed_panel_statuses = {"cancelled", "needs_review", "visual_handoff", "outcome_unknown"}
    panel_status = panel_result.status if panel_result.status in allowed_panel_statuses else "outcome_unknown"
    return NativeSavePanelReceiverReceiptResult(
        status=panel_status,
        panel_status=panel_status,
        panel_confirmed=False,
        action_attempted=panel_result.action_attempted is True,
        fallback=panel_result.fallback,
        fallback_guidance=panel_result.fallback_guidance,
    )


def _save_panel_receiver_receipt_result(
    receiver_verified: bool | None,
    *,
    action_attempted: bool,
) -> NativeSavePanelReceiverReceiptResult:
    if receiver_verified is True:
        status = "receiver_verified"
    elif receiver_verified is False:
        status = "receiver_not_confirmed"
    else:
        status = "outcome_unknown"
    return NativeSavePanelReceiverReceiptResult(
        status=status,
        panel_status="verified",
        panel_confirmed=True,
        receiver_verified=receiver_verified,
        action_attempted=action_attempted,
    )


def run_native_save_panel_receiver_receipt_workflow(
    transport: ToolsCallTransport,
    *,
    confirm_save: bool,
    app: str,
    owner_window_ref: str,
    expected_filename_field_label: str,
    expected_basename: str,
    save_button_label: str,
    receiver_observer: Callable[[], bool],
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSavePanelReceiverReceiptResult:
    """Confirm a Save panel, then inspect caller-owned receiver receipt state.

    The read-only, no-argument observer runs once only after verified owner-bound
    panel closure. Exact True verifies receipt, exact False means it is not
    confirmed, and any other value or exception is unknown. The caller must bound
    the observer; request_timeout_seconds limits only MCP transport calls. This
    workflow reports panel and receiver state and does not claim that a file was
    created.
    """

    request = _save_panel_receiver_receipt_request(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        receiver_observer=receiver_observer,
    )
    if _dialog_cancelled(request):
        return NativeSavePanelReceiverReceiptResult(status="cancelled", panel_status="cancelled")

    panel_result = run_native_save_panel_confirm_workflow(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if not _save_panel_is_confirmed(panel_result):
        return _save_panel_receipt_result_without_observer(panel_result)
    if _dialog_cancelled(request):
        return NativeSavePanelReceiverReceiptResult(
            status="cancelled",
            panel_status="verified",
            panel_confirmed=True,
            action_attempted=panel_result.action_attempted is True,
        )

    receiver_verified = _call_receiver_observer(receiver_observer)
    return _save_panel_receiver_receipt_result(
        receiver_verified,
        action_attempted=panel_result.action_attempted is True,
    )


async def run_native_save_panel_receiver_receipt_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    confirm_save: bool,
    app: str,
    owner_window_ref: str,
    expected_filename_field_label: str,
    expected_basename: str,
    save_button_label: str,
    receiver_observer: Callable[[], bool | Awaitable[bool]],
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSavePanelReceiverReceiptResult:
    """Async counterpart that waits out a started observer to preserve bools.

    The no-argument observer must be a finite, bounded, read-only caller-owned
    check. Once started, this workflow shields and awaits it; callers must enforce
    the observer's own bound. The workflow does not claim that a file was created.
    """

    request = _save_panel_receiver_receipt_request(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        receiver_observer=receiver_observer,
    )
    if _dialog_cancelled(request) or _async_task_cancellation_pending():
        return NativeSavePanelReceiverReceiptResult(status="cancelled", panel_status="cancelled")

    transport_cancelled = False

    async def tracked_transport(
        tool_name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        nonlocal transport_cancelled
        try:
            return await transport(tool_name, arguments, timeout=timeout)
        except asyncio.CancelledError:
            transport_cancelled = True
            raise

    panel_result = await run_native_save_panel_confirm_workflow_async(
        tracked_transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if not _save_panel_is_confirmed(panel_result):
        return _save_panel_receipt_result_without_observer(panel_result)
    if (_dialog_cancelled(request) or transport_cancelled or
            _async_task_cancellation_pending()):
        return NativeSavePanelReceiverReceiptResult(
            status="cancelled",
            panel_status="verified",
            panel_confirmed=True,
            action_attempted=panel_result.action_attempted is True,
        )

    receiver_verified = await _call_receiver_observer_async(receiver_observer)
    return _save_panel_receiver_receipt_result(
        receiver_verified,
        action_attempted=panel_result.action_attempted is True,
    )


def run_native_save_panel_basename_workflow(
    transport: ToolsCallTransport,
    *,
    app: str,
    owner_window_ref: str,
    expected_filename_field_label: str,
    expected_basename: str,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSavePanelBasenameResult:
    """Set one exact filename field in an owner-bound Save panel and verify its value.

    The helper uses only the caller's existing MCP transport and complete owner-rooted
    AX tree evidence. It never chooses a folder, creates a file, or presses Save.
    """

    request = _save_panel_basename_request(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    inspected = _dialog_inspect_call(transport, request)
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    inspected_kind = _dialog_summary_kind(inspected, request)
    if inspected_kind == "incomplete":
        return _save_panel_basename_visual_handoff()
    if inspected_kind != "matching":
        return NativeSavePanelBasenameResult(status="needs_review")

    first_kind, first_tree = _save_panel_basename_tree_observation(_save_panel_tree_call(transport, request), request)
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    if first_kind == "target_mismatch":
        return NativeSavePanelBasenameResult(status="needs_review")
    if first_kind != "ready" or first_tree is None:
        return _save_panel_basename_visual_handoff()

    rechecked = _dialog_inspect_call(transport, request)
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    rechecked_kind = _dialog_summary_kind(rechecked, request)
    if rechecked_kind == "incomplete":
        return _save_panel_basename_visual_handoff()
    if rechecked_kind != "matching":
        return NativeSavePanelBasenameResult(status="needs_review")
    second_kind, second_tree = _save_panel_basename_tree_observation(_save_panel_tree_call(transport, request), request)
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    if second_kind == "target_mismatch":
        return NativeSavePanelBasenameResult(status="needs_review")
    if second_kind != "ready" or second_tree is None:
        return _save_panel_basename_visual_handoff()
    if not _same_save_panel_basename_tree(first_tree, second_tree):
        return _save_panel_basename_visual_handoff()
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")

    identity = _owner_window_identity(_window_list_call(transport, request), request)
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    if identity is None:
        return _save_panel_basename_visual_handoff()

    action_reply = _save_panel_basename_action_call(transport, request, second_tree.field_ref)
    readback, request = _read_after_action(transport, request, identity, _save_panel_tree_call)
    return _after_save_panel_basename_action(
        readback, request, second_tree, action_reply,
        was_cancelled=_dialog_cancelled(request),
    )


async def run_native_save_panel_basename_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    app: str,
    owner_window_ref: str,
    expected_filename_field_label: str,
    expected_basename: str,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSavePanelBasenameResult:
    """Async counterpart using the caller's existing async MCP transport."""

    request = _save_panel_basename_request(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if _dialog_cancelled(request) or _async_task_cancellation_pending():
        return NativeSavePanelBasenameResult(status="cancelled")
    try:
        inspected = await _dialog_inspect_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelBasenameResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    inspected_kind = _dialog_summary_kind(inspected, request)
    if inspected_kind == "incomplete":
        return _save_panel_basename_visual_handoff()
    if inspected_kind != "matching":
        return NativeSavePanelBasenameResult(status="needs_review")

    try:
        first_reply = await _save_panel_tree_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelBasenameResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    first_kind, first_tree = _save_panel_basename_tree_observation(first_reply, request)
    if first_kind == "target_mismatch":
        return NativeSavePanelBasenameResult(status="needs_review")
    if first_kind != "ready" or first_tree is None:
        return _save_panel_basename_visual_handoff()

    try:
        rechecked = await _dialog_inspect_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelBasenameResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    rechecked_kind = _dialog_summary_kind(rechecked, request)
    if rechecked_kind == "incomplete":
        return _save_panel_basename_visual_handoff()
    if rechecked_kind != "matching":
        return NativeSavePanelBasenameResult(status="needs_review")
    try:
        second_reply = await _save_panel_tree_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelBasenameResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    second_kind, second_tree = _save_panel_basename_tree_observation(second_reply, request)
    if second_kind == "target_mismatch":
        return NativeSavePanelBasenameResult(status="needs_review")
    if second_kind != "ready" or second_tree is None:
        return _save_panel_basename_visual_handoff()
    if not _same_save_panel_basename_tree(first_tree, second_tree):
        return _save_panel_basename_visual_handoff()
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")

    try:
        listed = await _window_list_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelBasenameResult(status="cancelled")
    identity = _owner_window_identity(listed, request)
    if _dialog_cancelled(request):
        return NativeSavePanelBasenameResult(status="cancelled")
    if identity is None:
        return _save_panel_basename_visual_handoff()

    try:
        action_reply = await _save_panel_basename_action_call_async(
            transport, request, second_tree.field_ref,
        )
        action_cancelled = False
    except asyncio.CancelledError:
        action_reply = _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")
        action_cancelled = True
    readback, request, readback_cancelled = await _read_after_action_async(
        transport, request, identity, _save_panel_tree_call_async,
    )
    return _after_save_panel_basename_action(
        readback, request, second_tree, action_reply,
        was_cancelled=(action_cancelled or readback_cancelled or _dialog_cancelled(request)),
    )


def run_native_save_panel_confirm_workflow(
    transport: ToolsCallTransport,
    *,
    confirm_save: bool,
    app: str,
    owner_window_ref: str,
    expected_filename_field_label: str,
    expected_basename: str,
    save_button_label: str,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSavePanelConfirmResult:
    """Press one authorized Save button and verify only owner-bound panel closure."""

    request = _save_panel_confirm_request(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    inspected = _dialog_inspect_call(transport, request)
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if inspected.error_code == "TIMEOUT":
        return NativeSavePanelConfirmResult(status="outcome_unknown")
    inspected_kind = _dialog_summary_kind(inspected, request)
    if inspected_kind == "incomplete":
        return _save_panel_confirm_visual_handoff()
    if inspected_kind != "matching":
        return NativeSavePanelConfirmResult(status="needs_review")

    first_reply = _save_panel_tree_call(transport, request)
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if first_reply.error_code == "TIMEOUT":
        return NativeSavePanelConfirmResult(status="outcome_unknown")
    first_kind, first_tree = _save_panel_confirm_tree_observation(first_reply, request)
    if first_kind == "target_mismatch" or first_kind == "value_mismatch":
        return NativeSavePanelConfirmResult(status="needs_review")
    if first_kind != "ready" or first_tree is None:
        return _save_panel_confirm_visual_handoff()

    rechecked = _dialog_inspect_call(transport, request)
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if rechecked.error_code == "TIMEOUT":
        return NativeSavePanelConfirmResult(status="outcome_unknown")
    rechecked_kind = _dialog_summary_kind(rechecked, request)
    if rechecked_kind == "incomplete":
        return _save_panel_confirm_visual_handoff()
    if rechecked_kind != "matching":
        return NativeSavePanelConfirmResult(status="needs_review")
    second_reply = _save_panel_tree_call(transport, request)
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if second_reply.error_code == "TIMEOUT":
        return NativeSavePanelConfirmResult(status="outcome_unknown")
    second_kind, second_tree = _save_panel_confirm_tree_observation(second_reply, request)
    if second_kind == "target_mismatch" or second_kind == "value_mismatch":
        return NativeSavePanelConfirmResult(status="needs_review")
    if second_kind != "ready" or second_tree is None:
        return _save_panel_confirm_visual_handoff()
    if not _same_save_panel_confirm_tree(first_tree, second_tree):
        return _save_panel_confirm_visual_handoff()
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")

    identity = _owner_window_identity(_window_list_call(transport, request), request)
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if identity is None:
        return _save_panel_confirm_visual_handoff()

    exact_unsupported = _save_panel_confirm_action_call(transport, request, second_tree.button_ref)
    readback, request = _read_after_action(transport, request, identity, _panel_readback)
    return _after_save_panel_confirm(
        readback, request, exact_unsupported=exact_unsupported,
        was_cancelled=_dialog_cancelled(request),
    )


async def run_native_save_panel_confirm_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    confirm_save: bool,
    app: str,
    owner_window_ref: str,
    expected_filename_field_label: str,
    expected_basename: str,
    save_button_label: str,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSavePanelConfirmResult:
    """Async counterpart using the caller's existing async MCP transport."""

    request = _save_panel_confirm_request(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if _dialog_cancelled(request) or _async_task_cancellation_pending():
        return NativeSavePanelConfirmResult(status="cancelled")
    try:
        inspected = await _dialog_inspect_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelConfirmResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if inspected.error_code == "TIMEOUT":
        return NativeSavePanelConfirmResult(status="outcome_unknown")
    inspected_kind = _dialog_summary_kind(inspected, request)
    if inspected_kind == "incomplete":
        return _save_panel_confirm_visual_handoff()
    if inspected_kind != "matching":
        return NativeSavePanelConfirmResult(status="needs_review")

    try:
        first_reply = await _save_panel_tree_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelConfirmResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if first_reply.error_code == "TIMEOUT":
        return NativeSavePanelConfirmResult(status="outcome_unknown")
    first_kind, first_tree = _save_panel_confirm_tree_observation(first_reply, request)
    if first_kind == "target_mismatch" or first_kind == "value_mismatch":
        return NativeSavePanelConfirmResult(status="needs_review")
    if first_kind != "ready" or first_tree is None:
        return _save_panel_confirm_visual_handoff()

    try:
        rechecked = await _dialog_inspect_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelConfirmResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if rechecked.error_code == "TIMEOUT":
        return NativeSavePanelConfirmResult(status="outcome_unknown")
    rechecked_kind = _dialog_summary_kind(rechecked, request)
    if rechecked_kind == "incomplete":
        return _save_panel_confirm_visual_handoff()
    if rechecked_kind != "matching":
        return NativeSavePanelConfirmResult(status="needs_review")
    try:
        second_reply = await _save_panel_tree_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelConfirmResult(status="cancelled")
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if second_reply.error_code == "TIMEOUT":
        return NativeSavePanelConfirmResult(status="outcome_unknown")
    second_kind, second_tree = _save_panel_confirm_tree_observation(second_reply, request)
    if second_kind == "target_mismatch" or second_kind == "value_mismatch":
        return NativeSavePanelConfirmResult(status="needs_review")
    if second_kind != "ready" or second_tree is None:
        return _save_panel_confirm_visual_handoff()
    if not _same_save_panel_confirm_tree(first_tree, second_tree):
        return _save_panel_confirm_visual_handoff()
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")

    try:
        listed = await _window_list_call_async(transport, request)
    except asyncio.CancelledError:
        return NativeSavePanelConfirmResult(status="cancelled")
    identity = _owner_window_identity(listed, request)
    if _dialog_cancelled(request):
        return NativeSavePanelConfirmResult(status="cancelled")
    if identity is None:
        return _save_panel_confirm_visual_handoff()

    try:
        exact_unsupported = await _save_panel_confirm_action_call_async(
            transport, request, second_tree.button_ref,
        )
        action_cancelled = False
    except asyncio.CancelledError:
        exact_unsupported = False
        action_cancelled = True
    readback, request, readback_cancelled = await _read_after_action_async(
        transport, request, identity, _panel_readback_async,
    )
    return _after_save_panel_confirm(
        readback, request, exact_unsupported=exact_unsupported,
        was_cancelled=(action_cancelled or readback_cancelled or _dialog_cancelled(request)),
    )


_SAVE_PANEL_CALLER_OWNED_STATUSES = frozenset({
    "cancelled", "needs_review", "outcome_unknown", "receiver_not_confirmed",
    "receiver_verified", "verified", "visual_handoff",
})
_SAVE_PANEL_CALLER_OWNED_PANEL_STATUSES = frozenset({
    "cancelled", "needs_review", "not_started", "outcome_unknown", "verified",
    "visual_handoff",
})


def _save_panel_caller_owned_request(
    transport: Any,
    *,
    confirm_save: Any,
    app: Any,
    owner_window_ref: Any,
    expected_filename_field_label: Any,
    expected_basename: Any,
    save_button_label: Any,
    request_timeout_seconds: Any,
    cancelled: Any,
    receiver_observer: Any,
) -> _SavePanelConfirmRequest:
    if confirm_save is not True:
        raise NativeSavePanelCallerOwnedWorkflowInputError(
            "confirm_save must be exactly True",
        )
    try:
        return _save_panel_receiver_receipt_request(
            transport,
            confirm_save=confirm_save,
            app=app,
            owner_window_ref=owner_window_ref,
            expected_filename_field_label=expected_filename_field_label,
            expected_basename=expected_basename,
            save_button_label=save_button_label,
            request_timeout_seconds=request_timeout_seconds,
            cancelled=cancelled,
            receiver_observer=receiver_observer,
        )
    except NativeSavePanelReceiverReceiptWorkflowInputError:
        raise NativeSavePanelCallerOwnedWorkflowInputError(
            "invalid caller-owned Save workflow request",
        ) from None


def _safe_save_panel_caller_owned_status(value: Any, *, fallback: str) -> str:
    if type(value) is str and value in _SAVE_PANEL_CALLER_OWNED_STATUSES:
        return value
    return fallback


def _save_panel_caller_owned_result_without_receipt(
    basename_result: NativeSavePanelBasenameResult,
    *,
    cancelled_before_confirmation: bool = False,
) -> NativeSavePanelCallerOwnedWorkflowResult:
    basename_status = _safe_save_panel_caller_owned_status(
        basename_result.status, fallback="outcome_unknown",
    )
    if basename_status == "verified" and basename_result.verified is not True:
        basename_status = "outcome_unknown"
    status = "cancelled" if cancelled_before_confirmation else basename_status
    if cancelled_before_confirmation:
        panel_status = "cancelled"
    elif status in _SAVE_PANEL_CALLER_OWNED_PANEL_STATUSES:
        panel_status = status
    else:
        panel_status = "outcome_unknown"

    fallback: str | None = None
    fallback_guidance: str | None = None
    if (not cancelled_before_confirmation and
            basename_result.fallback == VISUAL_FALLBACK and
            basename_result.fallback_guidance == DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE):
        fallback = VISUAL_FALLBACK
        fallback_guidance = DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE

    return NativeSavePanelCallerOwnedWorkflowResult(
        status=status,
        basename_status=basename_status,
        panel_status=panel_status,
        basename_set_value_attempted=basename_result.action_attempted is True,
        fallback=fallback,
        fallback_guidance=fallback_guidance,
    )


def _save_panel_caller_owned_result_from_receipt(
    basename_result: NativeSavePanelBasenameResult,
    receipt_result: NativeSavePanelReceiverReceiptResult,
) -> NativeSavePanelCallerOwnedWorkflowResult:
    status = _safe_save_panel_caller_owned_status(
        receipt_result.status, fallback="outcome_unknown",
    )
    panel_status = (
        receipt_result.panel_status
        if type(receipt_result.panel_status) is str and
        receipt_result.panel_status in _SAVE_PANEL_CALLER_OWNED_PANEL_STATUSES
        else "outcome_unknown"
    )
    receiver_verified = receipt_result.receiver_verified
    if type(receiver_verified) is not bool:
        receiver_verified = None

    fallback: str | None = None
    fallback_guidance: str | None = None
    if (receipt_result.fallback == VISUAL_FALLBACK and
            receipt_result.fallback_guidance == DIALOG_SAVE_CONFIRM_VISUAL_GUIDANCE):
        fallback = VISUAL_FALLBACK
        fallback_guidance = DIALOG_SAVE_CONFIRM_VISUAL_GUIDANCE

    save_press_attempted = receipt_result.action_attempted is True
    return NativeSavePanelCallerOwnedWorkflowResult(
        status=status,
        basename_status="verified",
        panel_status=panel_status,
        basename_set_value_attempted=basename_result.action_attempted is True,
        save_press_attempted=save_press_attempted,
        save_confirm_press_count=1 if save_press_attempted else 0,
        panel_confirmed=receipt_result.panel_confirmed is True,
        receiver_verified=receiver_verified,
        fallback=fallback,
        fallback_guidance=fallback_guidance,
    )


def run_native_save_panel_caller_owned_workflow(
    transport: ToolsCallTransport,
    *,
    confirm_save: bool,
    app: str,
    owner_window_ref: str,
    expected_filename_field_label: str,
    expected_basename: str,
    save_button_label: str,
    receiver_observer: Callable[[], bool],
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSavePanelCallerOwnedWorkflowResult:
    """Set a basename, confirm Save, then check caller-owned receipt state.

    All inputs are validated before the first transport call. Save confirmation
    runs only when basename setting has both ``status == "verified"`` and
    ``verified is True``. The observer is read-only and runs only once after
    owner-bound Save-panel closure; this workflow never claims file creation.
    """

    request = _save_panel_caller_owned_request(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        receiver_observer=receiver_observer,
    )
    basename_result = run_native_save_panel_basename_workflow(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if not (basename_result.status == "verified" and basename_result.verified is True):
        return _save_panel_caller_owned_result_without_receipt(basename_result)
    if _dialog_cancelled(request):
        return _save_panel_caller_owned_result_without_receipt(
            basename_result, cancelled_before_confirmation=True,
        )

    receipt_result = run_native_save_panel_receiver_receipt_workflow(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=basename_result.owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        receiver_observer=receiver_observer,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    return _save_panel_caller_owned_result_from_receipt(basename_result, receipt_result)


async def run_native_save_panel_caller_owned_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    confirm_save: bool,
    app: str,
    owner_window_ref: str,
    expected_filename_field_label: str,
    expected_basename: str,
    save_button_label: str,
    receiver_observer: Callable[[], bool | Awaitable[bool]],
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSavePanelCallerOwnedWorkflowResult:
    """Async counterpart of the caller-owned, fail-closed Save workflow."""

    request = _save_panel_caller_owned_request(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        receiver_observer=receiver_observer,
    )
    basename_result = await run_native_save_panel_basename_workflow_async(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    if not (basename_result.status == "verified" and basename_result.verified is True):
        return _save_panel_caller_owned_result_without_receipt(basename_result)
    if _dialog_cancelled(request) or _async_task_cancellation_pending():
        return _save_panel_caller_owned_result_without_receipt(
            basename_result, cancelled_before_confirmation=True,
        )

    receipt_result = await run_native_save_panel_receiver_receipt_workflow_async(
        transport,
        confirm_save=confirm_save,
        app=app,
        owner_window_ref=basename_result.owner_window_ref,
        expected_filename_field_label=expected_filename_field_label,
        expected_basename=expected_basename,
        save_button_label=save_button_label,
        receiver_observer=receiver_observer,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )
    return _save_panel_caller_owned_result_from_receipt(basename_result, receipt_result)


__all__ = [
    "ACTION_TOOL", "DIALOG_CANCEL_VISUAL_GUIDANCE", "DIALOG_CONFIRM_VISUAL_GUIDANCE",
    "DIALOG_SAVE_BASENAME_VISUAL_GUIDANCE", "DIALOG_SAVE_CONFIRM_VISUAL_GUIDANCE", "DIALOG_INSPECT_TOOL",
    "FIND_TOOL", "UI_TREE_TOOL", "VISUAL_FALLBACK", "VISUAL_FALLBACK_GUIDANCE", "WAIT_TOOL", "WINDOW_TOOL",
    "AsyncToolsCallTransport",
    "NativeDialogCancelResult", "NativeDialogCancelWorkflowInputError", "NativeSearchFieldResult",
    "NativeOpenPanelConfirmResult", "NativeOpenPanelConfirmWorkflowInputError",
    "NativeOpenPanelReceiverReceiptResult", "NativeOpenPanelReceiverReceiptWorkflowInputError",
    "NativeSavePanelBasenameResult", "NativeSavePanelBasenameWorkflowInputError",
    "NativeSavePanelConfirmResult", "NativeSavePanelConfirmWorkflowInputError",
    "NativeSavePanelCallerOwnedWorkflowInputError", "NativeSavePanelCallerOwnedWorkflowResult",
    "NativeSavePanelReceiverReceiptResult", "NativeSavePanelReceiverReceiptWorkflowInputError",
    "NativeSearchWorkflowInputError",
    "ToolsCallTransport", "run_native_dialog_cancel_workflow", "run_native_dialog_cancel_workflow_async",
    "run_native_open_panel_confirm_workflow", "run_native_open_panel_confirm_workflow_async",
    "run_native_open_panel_receiver_receipt_workflow", "run_native_open_panel_receiver_receipt_workflow_async",
    "run_native_save_panel_basename_workflow", "run_native_save_panel_basename_workflow_async",
    "run_native_save_panel_caller_owned_workflow", "run_native_save_panel_caller_owned_workflow_async",
    "run_native_save_panel_confirm_workflow", "run_native_save_panel_confirm_workflow_async",
    "run_native_save_panel_receiver_receipt_workflow", "run_native_save_panel_receiver_receipt_workflow_async",
    "run_native_search_field_workflow", "run_native_search_field_workflow_async",
]
