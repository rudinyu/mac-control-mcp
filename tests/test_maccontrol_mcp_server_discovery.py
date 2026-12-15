"""Local read-only tools/list integration against the built MacControl server."""

from __future__ import annotations

import asyncio
import sys
from pathlib import Path
from typing import Any
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
SERVER_PATH = PROJECT_ROOT / ".build" / "mac-control-mcp"
sys.path.insert(0, str(PROJECT_ROOT))

from clients.maccontrol_mcp_session import (
    AsyncMacControlMCPSession,
    MCPTool,
    MacControlMCPSession,
)


def _assert_discovered_tools(page: Any, transport_name: str) -> int:
    if page is None or not page.tools:
        raise AssertionError(f"The local {transport_name} discovery returned no tools.")
    by_name = {tool.name: tool for tool in page.tools}
    required_names = {"mac_status", "mac_dialog_inspect", "mac_menu_resolve"}
    if not required_names.issubset(by_name):
        raise AssertionError(f"The local {transport_name} server omitted an expected discovery tool.")
    if (
        by_name["mac_dialog_inspect"].annotations is None
        or by_name["mac_dialog_inspect"].annotations.get("readOnlyHint") is not True
    ):
        raise AssertionError(f"The local {transport_name} server omitted the dialog read-only annotation.")
    menu_annotations = by_name["mac_menu_resolve"].annotations
    if (
        menu_annotations is None
        or menu_annotations.get("readOnlyHint") is not False
        or menu_annotations.get("destructiveHint") is not True
    ):
        raise AssertionError(f"The local {transport_name} server omitted the current menu mutation annotations.")
    if any(
        not isinstance(tool, MCPTool)
        or tool.input_schema.get("type") != "object"
        or not isinstance(tool.input_schema.get("properties", {}), dict)
        for tool in page.tools
    ):
        raise AssertionError(f"The local {transport_name} server returned a non-object tool input schema.")
    return len(page.tools)


async def _run_async_discovery(selected_path: Path) -> int:
    observed: list[tuple[str, str]] = []
    spawned: list[tuple[tuple[Any, ...], asyncio.subprocess.Process]] = []
    real_create_subprocess_exec = asyncio.create_subprocess_exec
    original_exchange = AsyncMacControlMCPSession._exchange
    original_notification = AsyncMacControlMCPSession._send_notification

    async def track_spawn(*args: Any, **kwargs: Any) -> asyncio.subprocess.Process:
        process = await real_create_subprocess_exec(*args, **kwargs)
        spawned.append((tuple(args), process))
        return process

    async def track_exchange(
        session: AsyncMacControlMCPSession,
        method: str,
        params: dict[str, Any],
        timeout: float,
    ) -> dict[str, Any]:
        observed.append(("request", method))
        return await original_exchange(session, method, params, timeout)

    async def track_notification(
        session: AsyncMacControlMCPSession,
        message: dict[str, Any],
        timeout: float,
    ) -> None:
        observed.append(("notification", str(message.get("method", ""))))
        await original_notification(session, message, timeout)

    session: AsyncMacControlMCPSession | None = None
    child: asyncio.subprocess.Process | None = None
    page = None
    try:
        with (
            mock.patch("clients.maccontrol_mcp_session.asyncio.create_subprocess_exec", new=track_spawn),
            mock.patch.object(AsyncMacControlMCPSession, "_exchange", track_exchange),
            mock.patch.object(AsyncMacControlMCPSession, "_send_notification", track_notification),
        ):
            session = AsyncMacControlMCPSession(
                [str(selected_path)],
                startup_timeout=10.0,
                operation_timeout=10.0,
                close_timeout=2.0,
            )
            await session.start()
            child = session._process
            if (
                child is None
                or len(spawned) != 1
                or spawned[0][0] != (str(selected_path),)
                or spawned[0][1] is not child
            ):
                raise AssertionError("Async discovery did not retain its exact repository server child.")
            page = await session.list_tools(timeout=10.0)
    finally:
        if session is not None:
            await session.close()

    expected_messages = [
        ("request", "initialize"),
        ("notification", "notifications/initialized"),
        ("request", "tools/list"),
    ]
    if observed != expected_messages:
        raise AssertionError("The async local discovery sent an unexpected MCP message sequence.")
    tool_count = _assert_discovered_tools(page, "async")
    if child is None:
        raise AssertionError("Async discovery did not retain the exact repository server child.")
    returncode = await child.wait()
    if child.returncode is None or child.returncode != returncode:
        raise AssertionError("The exact async repository server child was not reaped after discovery.")
    return tool_count


def main() -> int:
    if len(sys.argv) > 2:
        raise SystemExit("Usage: test_maccontrol_mcp_server_discovery.py [built-server-path]")
    selected_path = Path(sys.argv[1]).resolve() if len(sys.argv) == 2 else SERVER_PATH.resolve()
    if selected_path != SERVER_PATH.resolve():
        raise SystemExit("The discovery integration accepts only this repository's built server.")
    if not selected_path.is_file():
        raise SystemExit("The repository's built MacControl server is missing.")

    observed: list[tuple[str, str]] = []
    original_exchange = MacControlMCPSession._exchange
    original_notification = MacControlMCPSession._send_notification

    def track_exchange(
        session: MacControlMCPSession,
        method: str,
        params: dict[str, Any],
        timeout: float,
    ) -> dict[str, Any]:
        observed.append(("request", method))
        return original_exchange(session, method, params, timeout)

    def track_notification(
        session: MacControlMCPSession,
        message: dict[str, Any],
        timeout: float,
    ) -> None:
        observed.append(("notification", str(message.get("method", ""))))
        original_notification(session, message, timeout)

    session: MacControlMCPSession | None = None
    child: Any = None
    page = None
    try:
        with (
            mock.patch.object(MacControlMCPSession, "_exchange", track_exchange),
            mock.patch.object(MacControlMCPSession, "_send_notification", track_notification),
        ):
            session = MacControlMCPSession(
                [str(selected_path)],
                startup_timeout=10.0,
                operation_timeout=10.0,
                close_timeout=2.0,
            )
            child = session._process
            if child is None or child.args != [str(selected_path)]:
                raise AssertionError("The integration did not retain its exact repository server child.")
            page = session.list_tools(timeout=10.0)
    finally:
        if session is not None:
            session.close()

    expected_messages = [
        ("request", "initialize"),
        ("notification", "notifications/initialized"),
        ("request", "tools/list"),
    ]
    if observed != expected_messages:
        raise AssertionError("The local discovery integration sent an unexpected MCP message sequence.")
    if page is None or not page.tools:
        raise AssertionError("The local MacControl server returned no tools.")
    sync_tool_count = _assert_discovered_tools(page, "sync")
    if child is None or child.poll() is None:
        raise AssertionError("The exact repository server child was not reaped after discovery.")

    async_tool_count = asyncio.run(_run_async_discovery(selected_path))
    print(
        "PASS: local MacControl sync and async process initialize/initialized/tools/list discovery verified; "
        f"{sync_tool_count} sync and {async_tool_count} async object input schemas; "
        "exact children reaped; tools/call not sent."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
