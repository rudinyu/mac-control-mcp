"""Opt-in, privacy-safe telemetry for direct native MacControl MCP calls.

The wrappers own no MCP session and forward each call exactly once to the
caller-owned synchronous or asynchronous transport. By default they inspect no
arguments except the top-level ``action`` enum for ``mac_computer_use``. The
explicit ``capture_redacted_markup_images`` option snapshots only normalized
redactions for ``mac_screenshot_markup`` and may attach its successful, masked
PNG. Returned allowlisted calls inspect only ``isError``, successful
``structuredContent.delivered``, or one bounded error text JSON field named
``error.delivered``.
"""

from __future__ import annotations

import base64
import binascii
import json
import math
import time
from collections.abc import Mapping
from typing import Any, Protocol

from clients.maccontrol_operation_timeline import (
    MAX_DURATION_MS,
    MAX_FRAME_DIMENSION,
    MAX_FRAME_PIXELS,
    MAX_FRAME_PNG_BYTES,
    MAX_MCP_IMAGE_BLOCK_BASE64_CHARS,
    NATIVE_MCP_OPERATIONS,
    OperationTimeline,
    _COMPUTER_ACTIONS,
    transport_failure_kind,
)


NATIVE_MCP_TOOL_ALLOWLIST = tuple(sorted(NATIVE_MCP_OPERATIONS))
_NATIVE_MCP_TOOL_ENUM = {tool_name: tool_name for tool_name in NATIVE_MCP_TOOL_ALLOWLIST}
_NO_VALUE = object()
_MAX_ERROR_TEXT_JSON_BYTES = 4_096
_MAX_MARKUP_REDACTIONS = 50
_PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


class ToolsCallTransport(Protocol):
    """A synchronous caller-owned MCP tools/call transport."""

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Any: ...


class AsyncToolsCallTransport(Protocol):
    """An asynchronous caller-owned MCP tools/call transport."""

    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Any: ...


class NativeMCPTimelineTransport:
    """Forward exact calls while recording fixed-enum native MCP outcomes.

    Names in :data:`NATIVE_MCP_TOOL_ALLOWLIST` create native MCP events. For
    ``mac_computer_use``, only its top-level fixed action enum is inspected and
    recorded on the computer-use visual path. For returned allowlisted calls,
    only a fixed tool error bit or delivered status is classified; arbitrary
    response data and exception details are never copied into the timeline.
    ``capture_redacted_markup_images`` is an independent default-off option for
    attaching an explicitly redacted PNG returned by ``mac_screenshot_markup``.
    """

    def __init__(
        self,
        transport: ToolsCallTransport,
        timeline: OperationTimeline,
        *,
        capture_redacted_markup_images: bool = False,
    ) -> None:
        if not callable(transport):
            raise TypeError("transport must be a callable bound to one initialized MCP session")
        if type(timeline) is not OperationTimeline:
            raise TypeError("timeline must be an OperationTimeline")
        if type(capture_redacted_markup_images) is not bool:
            raise TypeError("capture_redacted_markup_images must be a bool")
        self._transport = transport
        self._timeline = timeline
        self._capture_redacted_markup_images = capture_redacted_markup_images

    def __call__(
        self,
        tool_name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Any:
        computer_action = _computer_use_action(tool_name, arguments)
        if type(tool_name) is str and tool_name == "mac_computer_use":
            if computer_action is None:
                return self._transport(tool_name, arguments, timeout=timeout)
            started_ns = self._monotonic_ns()
            try:
                result = self._transport(tool_name, arguments, timeout=timeout)
            except BaseException as error:
                self._record(
                    computer_action,
                    started_ns,
                    "transport_raised",
                    transport_failure_kind(error),
                    computer_use_action=True,
                )
                raise
            self._record(
                computer_action,
                started_ns,
                "transport_returned",
                result=result,
                computer_use_action=True,
            )
            return result

        operation = _NATIVE_MCP_TOOL_ENUM.get(tool_name) if type(tool_name) is str else None
        if operation is None:
            return self._transport(tool_name, arguments, timeout=timeout)

        markup_redactions = (
            _normalized_markup_redactions(arguments)
            if self._capture_redacted_markup_images and tool_name == "mac_screenshot_markup"
            else None
        )
        started_ns = self._monotonic_ns()
        try:
            result = self._transport(tool_name, arguments, timeout=timeout)
        except BaseException as error:
            self._record(
                operation,
                started_ns,
                "transport_raised",
                transport_failure_kind(error),
            )
            raise
        event_sequence = self._record(operation, started_ns, "transport_returned", result=result)
        if self._capture_redacted_markup_images and tool_name == "mac_screenshot_markup":
            _best_effort_capture_redacted_markup(
                self._timeline,
                event_sequence,
                markup_redactions,
                result,
            )
        return result

    @staticmethod
    def _monotonic_ns() -> int | None:
        try:
            return time.monotonic_ns()
        except Exception:
            return None

    def _record(
        self,
        operation: str,
        started_ns: int | None,
        state: str,
        failure_kind: str | None = None,
        *,
        result: Any = _NO_VALUE,
        computer_use_action: bool = False,
    ) -> int | None:
        duration_ms = 0
        if started_ns is not None:
            try:
                elapsed_ns = time.monotonic_ns() - started_ns
                if elapsed_ns > 0:
                    duration_ms = min(elapsed_ns // 1_000_000, MAX_DURATION_MS)
            except Exception:
                pass
        result_classification: str | None = None
        tool_reported_delivery: str | None = None
        if state == "transport_returned" and result is not _NO_VALUE:
            result_classification, tool_reported_delivery = _classify_tool_result(result)
        try:
            if computer_use_action:
                event = self._timeline.record_computer_use_call(
                    action=operation,
                    duration_ms=int(duration_ms),
                    state=state,
                    failure_kind=failure_kind,
                    result_classification=result_classification,
                    tool_reported_delivery=tool_reported_delivery,
                )
            else:
                event = self._timeline.record_native_mcp_call(
                    tool_name=operation,
                    duration_ms=int(duration_ms),
                    state=state,
                    failure_kind=failure_kind,
                    result_classification=result_classification,
                    tool_reported_delivery=tool_reported_delivery,
                )
            sequence = getattr(event, "sequence", None)
            return sequence if type(sequence) is int and sequence > 0 else None
        except BaseException:
            # Telemetry is optional and must not affect call, result, or exception semantics.
            return None


class AsyncNativeMCPTimelineTransport:
    """Await exact calls while recording fixed-enum native MCP outcomes.

    Names in :data:`NATIVE_MCP_TOOL_ALLOWLIST` create native MCP events. For
    ``mac_computer_use``, only its top-level fixed action enum is inspected and
    recorded on the computer-use visual path. Returned allowlisted calls use
    only bounded tool-reported error/delivery classifications. Other arguments,
    responses, and exceptions are never copied into the timeline. The
    default-off ``capture_redacted_markup_images`` option can attach one masked
    ``mac_screenshot_markup`` PNG. Cancellation
    is re-raised immediately after best-effort local recording.
    """

    def __init__(
        self,
        transport: AsyncToolsCallTransport,
        timeline: OperationTimeline,
        *,
        capture_redacted_markup_images: bool = False,
    ) -> None:
        if not callable(transport):
            raise TypeError("transport must be a callable bound to one initialized MCP session")
        if type(timeline) is not OperationTimeline:
            raise TypeError("timeline must be an OperationTimeline")
        if type(capture_redacted_markup_images) is not bool:
            raise TypeError("capture_redacted_markup_images must be a bool")
        self._transport = transport
        self._timeline = timeline
        self._capture_redacted_markup_images = capture_redacted_markup_images

    async def __call__(
        self,
        tool_name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Any:
        computer_action = _computer_use_action(tool_name, arguments)
        if type(tool_name) is str and tool_name == "mac_computer_use":
            if computer_action is None:
                return await self._transport(tool_name, arguments, timeout=timeout)
            started_ns = self._monotonic_ns()
            try:
                result = await self._transport(tool_name, arguments, timeout=timeout)
            except BaseException as error:
                self._record(
                    computer_action,
                    started_ns,
                    "transport_raised",
                    transport_failure_kind(error),
                    computer_use_action=True,
                )
                raise
            self._record(
                computer_action,
                started_ns,
                "transport_returned",
                result=result,
                computer_use_action=True,
            )
            return result

        operation = _NATIVE_MCP_TOOL_ENUM.get(tool_name) if type(tool_name) is str else None
        if operation is None:
            return await self._transport(tool_name, arguments, timeout=timeout)

        markup_redactions = (
            _normalized_markup_redactions(arguments)
            if self._capture_redacted_markup_images and tool_name == "mac_screenshot_markup"
            else None
        )
        started_ns = self._monotonic_ns()
        try:
            result = await self._transport(tool_name, arguments, timeout=timeout)
        except BaseException as error:
            self._record(
                operation,
                started_ns,
                "transport_raised",
                transport_failure_kind(error),
            )
            raise
        event_sequence = self._record(operation, started_ns, "transport_returned", result=result)
        if self._capture_redacted_markup_images and tool_name == "mac_screenshot_markup":
            _best_effort_capture_redacted_markup(
                self._timeline,
                event_sequence,
                markup_redactions,
                result,
            )
        return result

    @staticmethod
    def _monotonic_ns() -> int | None:
        try:
            return time.monotonic_ns()
        except Exception:
            return None

    def _record(
        self,
        operation: str,
        started_ns: int | None,
        state: str,
        failure_kind: str | None = None,
        *,
        result: Any = _NO_VALUE,
        computer_use_action: bool = False,
    ) -> int | None:
        duration_ms = 0
        if started_ns is not None:
            try:
                elapsed_ns = time.monotonic_ns() - started_ns
                if elapsed_ns > 0:
                    duration_ms = min(elapsed_ns // 1_000_000, MAX_DURATION_MS)
            except Exception:
                pass
        result_classification: str | None = None
        tool_reported_delivery: str | None = None
        if state == "transport_returned" and result is not _NO_VALUE:
            result_classification, tool_reported_delivery = _classify_tool_result(result)
        try:
            if computer_use_action:
                event = self._timeline.record_computer_use_call(
                    action=operation,
                    duration_ms=int(duration_ms),
                    state=state,
                    failure_kind=failure_kind,
                    result_classification=result_classification,
                    tool_reported_delivery=tool_reported_delivery,
                )
            else:
                event = self._timeline.record_native_mcp_call(
                    tool_name=operation,
                    duration_ms=int(duration_ms),
                    state=state,
                    failure_kind=failure_kind,
                    result_classification=result_classification,
                    tool_reported_delivery=tool_reported_delivery,
                )
            sequence = getattr(event, "sequence", None)
            return sequence if type(sequence) is int and sequence > 0 else None
        except BaseException:
            # Telemetry is optional and must not affect call, result, or exception semantics.
            return None


def _normalized_markup_redactions(
    arguments: Mapping[str, Any],
) -> tuple[tuple[float, float, float, float], ...] | None:
    """Copy only valid normalized redactions for a caller-authorized capture."""

    try:
        raw_redactions = arguments.get("redactions", _NO_VALUE) if isinstance(arguments, Mapping) else _NO_VALUE
        if type(raw_redactions) is not list or not 1 <= len(raw_redactions) <= _MAX_MARKUP_REDACTIONS:
            return None

        normalized: list[tuple[float, float, float, float]] = []
        expected_fields = frozenset({"x", "y", "width", "height"})
        for item in raw_redactions:
            if not isinstance(item, Mapping) or frozenset(item) != expected_fields:
                return None
            values: list[float] = []
            for field in ("x", "y", "width", "height"):
                value = item[field]
                if type(value) not in (int, float):
                    return None
                number = float(value)
                if not math.isfinite(number):
                    return None
                values.append(number)
            x, y, width, height = values
            if x < 0 or y < 0 or width <= 0 or height <= 0 or x + width > 1 or y + height > 1:
                return None
            normalized.append((x, y, width, height))
        return tuple(normalized)
    except BaseException:
        # Invalid or unusual arguments only disable optional capture.
        return None


def _best_effort_capture_redacted_markup(
    timeline: OperationTimeline,
    event_sequence: int | None,
    redactions: tuple[tuple[float, float, float, float], ...] | None,
    result: Any,
) -> None:
    """Attach one successfully returned, explicitly redacted PNG when safe."""

    try:
        if type(event_sequence) is not int or event_sequence < 1 or not redactions:
            return
        if not isinstance(result, Mapping) or _is_error_value(result) is not False:
            return

        structured_content = _mapping_value(result, "structuredContent")
        if not isinstance(structured_content, Mapping):
            return
        width = _mapping_value(structured_content, "width")
        height = _mapping_value(structured_content, "height")
        if type(width) is not int or type(height) is not int:
            return
        if not 1 <= width <= MAX_FRAME_DIMENSION or not 1 <= height <= MAX_FRAME_DIMENSION:
            return
        if width * height > MAX_FRAME_PIXELS:
            return

        content = _mapping_value(result, "content")
        if type(content) is not list:
            return
        selected_block: Any = _NO_VALUE
        image_count = 0
        for block in content:
            block_type = _mcp_block_value(block, "type")
            if type(block_type) is str and block_type == "image":
                image_count += 1
                selected_block = block
                if image_count > 1:
                    return
        if image_count != 1:
            return

        mime_type = _mcp_block_value(selected_block, "mimeType")
        encoded_data = _mcp_block_value(selected_block, "data")
        if type(mime_type) is not str or mime_type != "image/png" or type(encoded_data) is not str:
            return
        if not encoded_data or len(encoded_data) > MAX_MCP_IMAGE_BLOCK_BASE64_CHARS:
            return
        try:
            encoded_bytes = encoded_data.encode("ascii")
            png_bytes = base64.b64decode(encoded_bytes, validate=True)
        except (UnicodeEncodeError, binascii.Error, ValueError):
            return
        if base64.b64encode(png_bytes) != encoded_bytes:
            return
        if not 1 <= len(png_bytes) <= MAX_FRAME_PNG_BYTES:
            return
        if (
            len(png_bytes) < 24
            or png_bytes[:8] != _PNG_SIGNATURE
            or png_bytes[8:12] != b"\x00\x00\x00\r"
            or png_bytes[12:16] != b"IHDR"
            or int.from_bytes(png_bytes[16:20], "big") != width
            or int.from_bytes(png_bytes[20:24], "big") != height
        ):
            return

        pixel_masks = tuple(
            (
                math.floor(x * width),
                math.floor(y * height),
                math.ceil((x + normalized_width) * width) - math.floor(x * width),
                math.ceil((y + normalized_height) * height) - math.floor(y * height),
            )
            for x, y, normalized_width, normalized_height in redactions
        )
        timeline.attach_redacted_mcp_image_block(
            event_sequence,
            image_block={"type": "image", "mimeType": "image/png", "data": encoded_data},
            mask_rectangles=pixel_masks,
        )
    except BaseException:
        # Capturing an optional frame must not alter the transport result or event.
        pass


def _mcp_block_value(block: Any, key: str) -> Any:
    if isinstance(block, Mapping):
        return _mapping_value(block, key)
    try:
        return getattr(block, key)
    except AttributeError:
        return _NO_VALUE


__all__ = [
    "NATIVE_MCP_TOOL_ALLOWLIST",
    "AsyncNativeMCPTimelineTransport",
    "AsyncToolsCallTransport",
    "NativeMCPTimelineTransport",
    "ToolsCallTransport",
]


def _classify_tool_result(result: Any) -> tuple[str, str | None]:
    """Return fixed result enums without retaining response values or text."""

    try:
        if not isinstance(result, Mapping):
            return "no_delivery_evidence", None
        is_error = _is_error_value(result)
        if is_error is True:
            return "tool_reported_error", _error_text_delivery(result)
        if is_error is False:
            structured_content = _mapping_value(result, "structuredContent")
            if isinstance(structured_content, Mapping):
                delivery = _delivery_enum(_mapping_value(structured_content, "delivered"))
                if delivery is not None:
                    return "tool_reported_delivery", delivery
        return "no_delivery_evidence", None
    except BaseException:
        # Inspecting optional telemetry must not change the returned result.
        return "no_delivery_evidence", None


def _error_text_delivery(result: Mapping[str, Any]) -> str | None:
    """Read one strictly bounded MCP text JSON error's allowlisted delivered field."""

    content = _mapping_value(result, "content")
    if type(content) is not list or len(content) != 1:
        return None
    block = content[0]
    if not isinstance(block, Mapping) or _mapping_value(block, "type") != "text":
        return None
    text = _mapping_value(block, "text")
    if type(text) is not str:
        return None
    if len(text) > _MAX_ERROR_TEXT_JSON_BYTES:
        return None
    try:
        if len(text.encode("utf-8", errors="strict")) > _MAX_ERROR_TEXT_JSON_BYTES:
            return None
        parsed = json.loads(
            text,
            object_pairs_hook=_reject_duplicate_json_keys,
            parse_constant=_reject_json_constant,
        )
    except (UnicodeEncodeError, json.JSONDecodeError, RecursionError, ValueError):
        return None
    if not isinstance(parsed, dict):
        return None
    error = parsed.get("error", _NO_VALUE)
    if not isinstance(error, Mapping):
        return None
    return _delivery_enum(_mapping_value(error, "delivered"))


def _delivery_enum(value: Any) -> str | None:
    if type(value) is bool:
        return "delivered_true" if value else "delivered_false"
    if type(value) is str and value == "unknown":
        return "delivered_unknown"
    return None


def _is_error_value(result: Mapping[str, Any]) -> Any:
    """Return ``isError``; MCP defines a result without it as successful."""

    value = _mapping_value(result, "isError")
    return False if value is _NO_VALUE else value


def _mapping_value(value: Mapping[str, Any], key: str) -> Any:
    try:
        return value.get(key, _NO_VALUE)
    except BaseException:
        return _NO_VALUE


def _reject_duplicate_json_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate error JSON key")
        result[key] = value
    return result


def _reject_json_constant(value: str) -> None:
    raise ValueError("unsupported error JSON constant")


def _computer_use_action(tool_name: str, arguments: Mapping[str, Any]) -> str | None:
    """Read only the fixed top-level action enum for the direct computer-use tool."""

    if type(tool_name) is not str or tool_name != "mac_computer_use":
        return None
    if not isinstance(arguments, Mapping):
        return None
    try:
        action = arguments.get("action")
    except Exception:
        return None
    return action if type(action) is str and action in _COMPUTER_ACTIONS else None
