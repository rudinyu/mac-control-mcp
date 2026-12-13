"""Opt-in, privacy-safe telemetry for direct native MacControl MCP calls.

The wrappers own no MCP session and never inspect call arguments or results. They
forward each call exactly once to the caller-owned synchronous or asynchronous transport.
"""

from __future__ import annotations

import time
from collections.abc import Mapping
from typing import Any, Protocol

from clients.maccontrol_operation_timeline import (
    MAX_DURATION_MS,
    NATIVE_MCP_OPERATIONS,
    OperationTimeline,
    transport_failure_kind,
)


NATIVE_MCP_TOOL_ALLOWLIST = tuple(sorted(NATIVE_MCP_OPERATIONS))
_NATIVE_MCP_TOOL_ENUM = {tool_name: tool_name for tool_name in NATIVE_MCP_TOOL_ALLOWLIST}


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

    Only names in :data:`NATIVE_MCP_TOOL_ALLOWLIST` create events. Arguments,
    responses, and exceptions are never inspected or copied into the timeline.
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
        self._record(operation, started_ns, "transport_returned")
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
    ) -> None:
        duration_ms = 0
        if started_ns is not None:
            try:
                elapsed_ns = time.monotonic_ns() - started_ns
                if elapsed_ns > 0:
                    duration_ms = min(elapsed_ns // 1_000_000, MAX_DURATION_MS)
            except Exception:
                pass
        try:
            self._timeline.record_native_mcp_call(
                tool_name=operation,
                duration_ms=int(duration_ms),
                state=state,
                failure_kind=failure_kind,
            )
        except BaseException:
            # Telemetry is optional and must not affect call, result, or exception semantics.
            pass


class AsyncNativeMCPTimelineTransport:
    """Await exact calls while recording fixed-enum native MCP outcomes.

    Only names in :data:`NATIVE_MCP_TOOL_ALLOWLIST` create events. Arguments,
    responses, and exceptions are never inspected or copied into the timeline.
    Cancellation is re-raised immediately after best-effort local recording.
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
        self._record(operation, started_ns, "transport_returned")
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
    ) -> None:
        duration_ms = 0
        if started_ns is not None:
            try:
                elapsed_ns = time.monotonic_ns() - started_ns
                if elapsed_ns > 0:
                    duration_ms = min(elapsed_ns // 1_000_000, MAX_DURATION_MS)
            except Exception:
                pass
        try:
            self._timeline.record_native_mcp_call(
                tool_name=operation,
                duration_ms=int(duration_ms),
                state=state,
                failure_kind=failure_kind,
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
