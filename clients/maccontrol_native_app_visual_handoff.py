"""Caller-owned visual review handoff for the native AX search workflow.

This module composes the existing bounded AX workflow with one fresh
``mac_computer_use`` screenshot only after its exact structural handoff. It
returns the opaque JPEG content block for caller inspection and never sends
visual input.
"""

from __future__ import annotations

import asyncio
import copy
import json
import re
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from typing import Any

from clients.maccontrol_computer import AsyncToolsCallTransport, ToolsCallTransport
from clients.maccontrol_native_app_workflow import (
    VISUAL_FALLBACK,
    VISUAL_FALLBACK_GUIDANCE,
    NativeSearchFieldResult,
    run_native_search_field_workflow,
    run_native_search_field_workflow_async,
)


COMPUTER_USE_TOOL = "mac_computer_use"
READY_FOR_REVIEW = "ready_for_review"
WORKFLOW_NOT_HANDED_OFF = "workflow_not_handed_off"
WORKFLOW_INVALID = "workflow_invalid"
SCREENSHOT_TIMEOUT = "screenshot_timeout"
SCREENSHOT_FAILED = "screenshot_failed"
SCREENSHOT_INVALID = "screenshot_invalid"
CANCELLED = "cancelled"

_WORKFLOW_STATUSES = frozenset({
    "verified", "cancelled", "timeout", "failed", "outcome_unknown", "visual_handoff",
})
_MAX_SCREENSHOT_TEXT_BYTES = 1_048_576
_MAX_IMAGE_BASE64_CHARS = 32 * 1_024 * 1_024
_MAX_SCREENSHOT_DIMENSION = 65_536
_MAX_SCREENSHOT_PIXELS = 100_000_000
_SCREENSHOT_ID_PATTERN = re.compile(r"[A-Za-z0-9._-]{1,128}", re.ASCII)
_BASE64_PATTERN = re.compile(
    r"(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?",
    re.ASCII,
)
_SCREENSHOT_FIELDS = frozenset({
    "action", "app", "pid", "window_id", "background", "mode", "full_resolution",
    "coordinate_space", "width", "height", "image_width", "image_height", "screenshot_id",
    "capture_method", "event_posted", "delivered", "verified", "foreground_changed",
    "foreground_app_before", "foreground_app_after", "code", "retry", "reason",
})


@dataclass(frozen=True)
class NativeSearchVisualHandoffResult:
    """Fixed handoff state plus an optional opaque screenshot for review.

    ``as_dict`` and ``repr`` intentionally omit the image payload and screenshot
    token. The caller can inspect those through the explicit properties.
    """

    status: str
    workflow_status: str
    action_attempted: bool = False
    observed: bool | None = None
    verified: bool = False
    screenshot_id: str | None = field(default=None, repr=False, compare=False)
    image_content: Mapping[str, Any] | None = field(default=None, repr=False, compare=False)
    _screenshot_evidence: _Screenshot | None = field(default=None, repr=False, compare=False, init=False)

    def as_dict(self) -> dict[str, Any]:
        return {
            "status": self.status,
            "workflow_status": self.workflow_status,
            "action_attempted": self.action_attempted,
            "observed": self.observed,
            "verified": self.verified,
            "image_available": self.image_content is not None,
        }

    def adapter_evidence(self) -> Mapping[str, Any]:
        """Return a fresh MCP response copy for an adapter's strict local validation.

        This explicit method is the only supported path for exposing the
        screenshot token and metadata to a computer adapter. The JPEG string is
        copied as an opaque value and is never decoded or serialized here.
        """

        evidence = self._screenshot_evidence
        if (type(self) is not NativeSearchVisualHandoffResult or
                self.status != READY_FOR_REVIEW or self.workflow_status != "visual_handoff" or
                type(evidence) is not _Screenshot or
                type(evidence.metadata) is not dict or type(evidence.image_content) is not dict or
                type(self.image_content) is not dict or type(evidence.text) is not str or
                self.screenshot_id != evidence.screenshot_id or
                self.image_content != evidence.image_content):
            raise ValueError("Only an intact ready_for_review result exposes adapter evidence.")
        try:
            if len(evidence.text.encode("utf-8", errors="strict")) > _MAX_SCREENSHOT_TEXT_BYTES:
                raise ValueError
            text_metadata = json.loads(
                evidence.text,
                object_pairs_hook=_strict_object,
                parse_constant=_reject_json_constant,
            )
            app = evidence.metadata.get("app")
            if (not isinstance(text_metadata, dict) or text_metadata != evidence.metadata or
                    not _valid_screenshot_metadata(evidence.metadata, app=app) or
                    not _valid_image_block(evidence.image_content)):
                raise ValueError
        except (UnicodeError, json.JSONDecodeError, ValueError, TypeError, RecursionError):
            raise ValueError("Only an intact ready_for_review result exposes adapter evidence.") from None
        return evidence.as_mcp_result()


@dataclass(frozen=True)
class _Screenshot:
    screenshot_id: str
    metadata: Mapping[str, Any]
    text: str
    image_content: Mapping[str, Any]

    def as_mcp_result(self) -> Mapping[str, Any]:
        return {
            "isError": False,
            "content": [
                {"type": "text", "text": self.text},
                dict(self.image_content),
            ],
            "structuredContent": copy.deepcopy(dict(self.metadata)),
        }


def _strict_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON object key")
        result[key] = value
    return result


def _reject_json_constant(_value: str) -> Any:
    raise ValueError("non-finite JSON number")


def _workflow_handoff(result: Any) -> tuple[bool, str, bool, bool | None, bool]:
    """Accept only the exact, fixed result shape produced by the AX helper."""

    if type(result) is not NativeSearchFieldResult:
        return False, "", False, None, False
    status = result.status
    if type(status) is not str or status not in _WORKFLOW_STATUSES:
        return False, "", False, None, False
    if (type(result.action_attempted) is not bool or type(result.wait_completed) is not bool or
            (result.observed is not None and type(result.observed) is not bool) or
            type(result.verified) is not bool):
        return False, "", False, None, False

    if status != "visual_handoff":
        return False, status, result.action_attempted, result.observed, result.verified
    if (result.wait_completed is not False or result.observed is not False or
            result.verified is not False or result.fallback != VISUAL_FALLBACK or
            result.fallback_guidance != VISUAL_FALLBACK_GUIDANCE):
        return False, "", False, None, False
    return True, status, result.action_attempted, result.observed, result.verified


def _cancelled(cancelled: Callable[[], bool] | None) -> bool:
    if cancelled is None:
        return False
    try:
        return bool(cancelled())
    except BaseException:
        return True


def _unwrap_result(response: Any) -> Mapping[str, Any] | None:
    if not isinstance(response, Mapping):
        return None
    if "result" not in response:
        return response
    nested = response.get("result")
    return nested if isinstance(nested, Mapping) and "isError" not in response else None


def _valid_image_block(value: Any) -> bool:
    if not isinstance(value, Mapping) or set(value) != {"type", "mimeType", "data"}:
        return False
    if (type(value.get("type")) is not str or value["type"] != "image" or
            type(value.get("mimeType")) is not str or value["mimeType"] != "image/jpeg"):
        return False
    encoded = value.get("data")
    if (type(encoded) is not str or len(encoded) < 8 or len(encoded) > _MAX_IMAGE_BASE64_CHARS or
            not encoded.startswith("/9j/")):
        return False
    try:
        encoded.encode("ascii")
    except UnicodeEncodeError:
        return False
    # Validate only the bounded base64 envelope and JPEG signature. The image
    # bytes remain opaque: they are never decoded, transformed, or serialized.
    return _BASE64_PATTERN.fullmatch(encoded) is not None


def _valid_screenshot_metadata(value: Any, *, app: str) -> bool:
    if not isinstance(value, Mapping) or not _SCREENSHOT_FIELDS.issubset(value):
        return False
    if (type(value.get("action")) is not str or value["action"] != "screenshot" or
            type(value.get("app")) is not str or value["app"] != app or
            type(value.get("pid")) is not int or value["pid"] < 1 or
            type(value.get("window_id")) is not int or value["window_id"] < 1 or
            type(value.get("background")) is not bool or value["background"] is not True or
            type(value.get("mode")) is not str or value["mode"] != "background_window" or
            type(value.get("full_resolution")) is not bool or value["full_resolution"] is not False or
            type(value.get("coordinate_space")) is not str or
            value["coordinate_space"] != "image_pixels_top_left" or
            type(value.get("capture_method")) is not str or not value["capture_method"]):
        return False
    dimensions = (
        value.get("width"), value.get("height"),
        value.get("image_width"), value.get("image_height"),
    )
    if any(type(dimension) is not int or not 1 <= dimension <= _MAX_SCREENSHOT_DIMENSION
           for dimension in dimensions):
        return False
    width, height, image_width, image_height = dimensions
    if width != image_width or height != image_height or width * height > _MAX_SCREENSHOT_PIXELS:
        return False
    screenshot_id = value.get("screenshot_id")
    if (type(screenshot_id) is not str or
            _SCREENSHOT_ID_PATTERN.fullmatch(screenshot_id) is None):
        return False
    if (type(value.get("event_posted")) is not bool or value["event_posted"] is not False or
            type(value.get("delivered")) is not bool or value["delivered"] is not False or
            type(value.get("verified")) is not bool or value["verified"] is not False or
            type(value.get("foreground_changed")) is not bool or
            value["foreground_changed"] is not False):
        return False
    for field_name in ("foreground_app_before", "foreground_app_after"):
        if value[field_name] is not None and type(value[field_name]) is not str:
            return False
    before = value["foreground_app_before"]
    after = value["foreground_app_after"]
    if type(before) is str and type(after) is str and before != after:
        return False
    return value.get("code") is None and value.get("retry") is None and value.get("reason") is None


def _screenshot_response(response: Any, *, app: str) -> tuple[str, _Screenshot | None]:
    raw = _unwrap_result(response)
    if raw is None:
        return SCREENSHOT_INVALID, None
    is_error = raw.get("isError", False)
    if type(is_error) is not bool:
        return SCREENSHOT_INVALID, None
    if is_error:
        return SCREENSHOT_FAILED, None

    structured = raw.get("structuredContent")
    content = raw.get("content")
    if not isinstance(structured, Mapping) or type(content) is not list or len(content) != 2:
        return SCREENSHOT_INVALID, None
    text_block, image_block = content
    if (not isinstance(text_block, Mapping) or set(text_block) != {"type", "text"} or
            type(text_block.get("type")) is not str or text_block["type"] != "text" or
            type(text_block.get("text")) is not str):
        return SCREENSHOT_INVALID, None
    text = text_block["text"]
    try:
        if len(text.encode("utf-8", errors="strict")) > _MAX_SCREENSHOT_TEXT_BYTES:
            return SCREENSHOT_INVALID, None
        content_metadata = json.loads(
            text,
            object_pairs_hook=_strict_object,
            parse_constant=_reject_json_constant,
        )
    except (UnicodeError, json.JSONDecodeError, ValueError, TypeError, RecursionError):
        return SCREENSHOT_INVALID, None
    if (not isinstance(content_metadata, dict) or content_metadata != dict(structured) or
            not _valid_screenshot_metadata(structured, app=app) or not _valid_image_block(image_block)):
        return SCREENSHOT_INVALID, None
    return READY_FOR_REVIEW, _Screenshot(
        screenshot_id=structured["screenshot_id"],
        metadata=copy.deepcopy(dict(structured)),
        text=text,
        image_content=dict(image_block),
    )


def _fixed_result(
    status: str,
    workflow_status: str,
    action_attempted: bool,
    observed: bool | None,
    verified: bool,
) -> NativeSearchVisualHandoffResult:
    return NativeSearchVisualHandoffResult(
        status=status,
        workflow_status=workflow_status,
        action_attempted=action_attempted,
        observed=observed,
        verified=verified,
    )


def _finish_screenshot(
    response: Any,
    app: str,
    workflow_status: str,
    action_attempted: bool,
    observed: bool | None,
    verified: bool,
) -> NativeSearchVisualHandoffResult:
    try:
        status, screenshot = _screenshot_response(response, app=app)
    except Exception:
        status, screenshot = SCREENSHOT_INVALID, None
    if screenshot is None:
        return _fixed_result(status, workflow_status, action_attempted, observed, verified)
    result = NativeSearchVisualHandoffResult(
        status=READY_FOR_REVIEW,
        workflow_status=workflow_status,
        action_attempted=action_attempted,
        observed=observed,
        verified=verified,
        screenshot_id=screenshot.screenshot_id,
        # Keep the caller-facing image mapping separate from the privately
        # validated evidence, so caller mutation is detected at adoption.
        image_content=dict(screenshot.image_content),
    )
    object.__setattr__(result, "_screenshot_evidence", screenshot)
    return result


def run_native_search_field_workflow_with_visual_handoff(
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
) -> NativeSearchVisualHandoffResult:
    """Run AX search and capture once only for its exact structural handoff."""

    workflow = run_native_search_field_workflow(
        transport,
        app=app,
        role=role,
        label=label,
        value=value,
        expected_app_version=expected_app_version,
        allow_unreadable_elements=allow_unreadable_elements,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        bundle_id=bundle_id,
    )
    handoff, workflow_status, action_attempted, observed, verified = _workflow_handoff(workflow)
    if not workflow_status:
        return _fixed_result(WORKFLOW_INVALID, "failed", False, None, False)
    if not handoff:
        return _fixed_result(WORKFLOW_NOT_HANDED_OFF, workflow_status, action_attempted, observed, verified)
    if _cancelled(cancelled):
        return _fixed_result(CANCELLED, workflow_status, action_attempted, observed, verified)

    arguments = {"app": bundle_id or app, "action": "screenshot", "background": True}
    try:
        response = transport(COMPUTER_USE_TOOL, arguments, timeout=request_timeout_seconds)
    except (TimeoutError, asyncio.TimeoutError):
        return _fixed_result(SCREENSHOT_TIMEOUT, workflow_status, action_attempted, observed, verified)
    except Exception:
        return _fixed_result(SCREENSHOT_FAILED, workflow_status, action_attempted, observed, verified)
    if _cancelled(cancelled):
        return _fixed_result(CANCELLED, workflow_status, action_attempted, observed, verified)
    return _finish_screenshot(response, app, workflow_status, action_attempted, observed, verified)


async def run_native_search_field_workflow_with_visual_handoff_async(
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
) -> NativeSearchVisualHandoffResult:
    """Async counterpart; cancellation and timeout never retry the capture."""

    workflow = await run_native_search_field_workflow_async(
        transport,
        app=app,
        role=role,
        label=label,
        value=value,
        expected_app_version=expected_app_version,
        allow_unreadable_elements=allow_unreadable_elements,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
        bundle_id=bundle_id,
    )
    handoff, workflow_status, action_attempted, observed, verified = _workflow_handoff(workflow)
    if not workflow_status:
        return _fixed_result(WORKFLOW_INVALID, "failed", False, None, False)
    if not handoff:
        return _fixed_result(WORKFLOW_NOT_HANDED_OFF, workflow_status, action_attempted, observed, verified)
    if _cancelled(cancelled):
        return _fixed_result(CANCELLED, workflow_status, action_attempted, observed, verified)

    try:
        response = await transport(
            COMPUTER_USE_TOOL,
            {"app": bundle_id or app, "action": "screenshot", "background": True},
            timeout=request_timeout_seconds,
        )
    except asyncio.CancelledError:
        return _fixed_result(CANCELLED, workflow_status, action_attempted, observed, verified)
    except (TimeoutError, asyncio.TimeoutError):
        return _fixed_result(SCREENSHOT_TIMEOUT, workflow_status, action_attempted, observed, verified)
    except Exception:
        return _fixed_result(SCREENSHOT_FAILED, workflow_status, action_attempted, observed, verified)
    current = asyncio.current_task()
    cancellation_count = getattr(current, "cancelling", None) if current is not None else None
    task_cancelled = callable(cancellation_count) and cancellation_count() > 0
    if _cancelled(cancelled) or task_cancelled:
        return _fixed_result(CANCELLED, workflow_status, action_attempted, observed, verified)
    return _finish_screenshot(response, app, workflow_status, action_attempted, observed, verified)
