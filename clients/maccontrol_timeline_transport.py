"""Opt-in, privacy-safe telemetry for direct native MacControl MCP calls.

The wrappers own no MCP session and forward each call exactly once to the
caller-owned synchronous or asynchronous transport. They inspect no arguments
except the top-level ``action`` enum for ``mac_computer_use``. Returned
allowlisted calls inspect only ``isError``, successful ``structuredContent.delivered``,
or one bounded error text JSON field named ``error.delivered``.
"""

from __future__ import annotations

import json
import time
from collections.abc import Mapping
from typing import Any, Protocol

from clients.maccontrol_operation_timeline import (
    MAX_DURATION_MS,
    NATIVE_MCP_OPERATIONS,
    OperationTimeline,
    _COMPUTER_ACTIONS,
    transport_failure_kind,
)


NATIVE_MCP_TOOL_ALLOWLIST = tuple(sorted(NATIVE_MCP_OPERATIONS))
_NATIVE_MCP_TOOL_ENUM = {tool_name: tool_name for tool_name in NATIVE_MCP_TOOL_ALLOWLIST}
_NO_VALUE = object()
_MAX_ERROR_TEXT_JSON_BYTES = 4_096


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
    """

    def __init__(self, transport: ToolsCallTransport, timeline: OperationTimeline) -> None:
        if not callable(transport):
            raise TypeError("transport must be a callable bound to one initialized MCP session")
        if type(timeline) is not OperationTimeline:
            raise TypeError("timeline must be an OperationTimeline")
        self._transport = transport
        self._timeline = timeline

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
        self._record(operation, started_ns, "transport_returned", result=result)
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
    ) -> None:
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
                self._timeline.record_computer_use_call(
                    action=operation,
                    duration_ms=int(duration_ms),
                    state=state,
                    failure_kind=failure_kind,
                    result_classification=result_classification,
                    tool_reported_delivery=tool_reported_delivery,
                )
            else:
                self._timeline.record_native_mcp_call(
                    tool_name=operation,
                    duration_ms=int(duration_ms),
                    state=state,
                    failure_kind=failure_kind,
                    result_classification=result_classification,
                    tool_reported_delivery=tool_reported_delivery,
                )
        except BaseException:
            # Telemetry is optional and must not affect call, result, or exception semantics.
            pass


class AsyncNativeMCPTimelineTransport:
    """Await exact calls while recording fixed-enum native MCP outcomes.

    Names in :data:`NATIVE_MCP_TOOL_ALLOWLIST` create native MCP events. For
    ``mac_computer_use``, only its top-level fixed action enum is inspected and
    recorded on the computer-use visual path. Returned allowlisted calls use
    only bounded tool-reported error/delivery classifications. Other arguments,
    responses, and exceptions are never copied into the timeline. Cancellation
    is re-raised immediately after best-effort local recording.
    """

    def __init__(self, transport: AsyncToolsCallTransport, timeline: OperationTimeline) -> None:
        if not callable(transport):
            raise TypeError("transport must be a callable bound to one initialized MCP session")
        if type(timeline) is not OperationTimeline:
            raise TypeError("timeline must be an OperationTimeline")
        self._transport = transport
        self._timeline = timeline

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
        self._record(operation, started_ns, "transport_returned", result=result)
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
    ) -> None:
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
                self._timeline.record_computer_use_call(
                    action=operation,
                    duration_ms=int(duration_ms),
                    state=state,
                    failure_kind=failure_kind,
                    result_classification=result_classification,
                    tool_reported_delivery=tool_reported_delivery,
                )
            else:
                self._timeline.record_native_mcp_call(
                    tool_name=operation,
                    duration_ms=int(duration_ms),
                    state=state,
                    failure_kind=failure_kind,
                    result_classification=result_classification,
                    tool_reported_delivery=tool_reported_delivery,
                )
        except BaseException:
            # Telemetry is optional and must not affect call, result, or exception semantics.
            pass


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
        is_error = _mapping_value(result, "isError")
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
