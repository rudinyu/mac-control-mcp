"""Local read-only tools/list integration against the built MacControl server."""

from __future__ import annotations

import sys
from pathlib import Path
from typing import Any
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
SERVER_PATH = PROJECT_ROOT / ".build" / "mac-control-mcp"
sys.path.insert(0, str(PROJECT_ROOT))

from clients.maccontrol_mcp_session import MCPTool, MacControlMCPSession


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
    by_name = {tool.name: tool for tool in page.tools}
    required_names = {"mac_status", "mac_dialog_inspect", "mac_menu_resolve"}
    if not required_names.issubset(by_name):
        raise AssertionError("The local MacControl server omitted an expected discovery tool.")
    if (
        by_name["mac_dialog_inspect"].annotations is None
        or by_name["mac_dialog_inspect"].annotations.get("readOnlyHint") is not True
    ):
        raise AssertionError("The local MacControl server omitted the dialog read-only annotation.")
    menu_annotations = by_name["mac_menu_resolve"].annotations
    if (
        menu_annotations is None
        or menu_annotations.get("readOnlyHint") is not False
        or menu_annotations.get("destructiveHint") is not True
    ):
        raise AssertionError("The local MacControl server omitted the current menu mutation annotations.")
    if any(
        not isinstance(tool, MCPTool)
        or tool.input_schema.get("type") != "object"
        or not isinstance(tool.input_schema.get("properties", {}), dict)
        for tool in page.tools
    ):
        raise AssertionError("The local MacControl server returned a non-object tool input schema.")
    if child is None or child.poll() is None:
        raise AssertionError("The exact repository server child was not reaped after discovery.")

    print(
        "PASS: local MacControl process initialize/initialized/tools/list discovery verified; "
        f"{len(page.tools)} object input schemas; exact child reaped; tools/call not sent."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
