"""Synthetic MCP child for native AX workflow stdio integration tests.

The fixture validates every tools/call name and argument in memory. It does
not write requests, app names, labels, or query text to files or stderr.
"""

from __future__ import annotations

import argparse
import json
import sys
from collections.abc import Mapping
from typing import Any


APP = "Synthetic Editor"
LABEL = "Search"
QUERY = "fixture query"
ROLE = "AXTextField"
PROTOCOL_VERSION = "2025-11-25"
PANEL_OWNER_REF = "owner001.1"
PANEL_SHEET_REF = "owner001.2"
PANEL_BUTTON_REF = "owner001.3"
PANEL_OWNER_REF_AFTER_ACTION = "owner002.7"
PANEL_BASENAME = "fixture-picked-file.txt"


class FixtureContractError(Exception):
    """A deliberately redacted protocol or call-contract failure."""


def _same(actual: Any, expected: Any) -> bool:
    """Compare JSON values without exposing either value in failure output."""
    if type(actual) is not type(expected):
        return False
    if isinstance(expected, Mapping):
        return actual.keys() == expected.keys() and all(
            _same(actual[key], expected[key]) for key in expected
        )
    if isinstance(expected, list):
        return len(actual) == len(expected) and all(
            _same(left, right) for left, right in zip(actual, expected)
        )
    return actual == expected


def _require_same(actual: Any, expected: Any) -> None:
    if not _same(actual, expected):
        raise FixtureContractError


def _element(snapshot: str, value: str) -> dict[str, Any]:
    return {
        "role": ROLE,
        "title": LABEL,
        "description": "",
        "value": value,
        "ref": f"{snapshot}.1",
        "actions": ["set_value"],
    }


def _find_result(snapshot: str, value: str) -> dict[str, Any]:
    return {
        "app": APP,
        "snapshot": snapshot,
        "matches": [_element(snapshot, value)],
        "complete": True,
        "stopped_by": None,
    }


def _success(result: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "content": [{"type": "text", "text": json.dumps(result, separators=(",", ":"))}],
        "structuredContent": result,
    }


def _action_unknown() -> dict[str, Any]:
    return {
        "isError": True,
        "content": [{
            "type": "text",
            "text": json.dumps({"error": {
                "code": "OUTCOME_UNKNOWN",
                "delivered": "unknown",
                "retry": "check",
                "message": "Synthetic action outcome is unknown.",
            }}, separators=(",", ":")),
        }],
    }


def _dialog_inspect_result(*, include_filenames: bool) -> dict[str, Any]:
    if include_filenames:
        return {
            "status": "found",
            "surface_kind": "sheet",
            "panel_kind": "open_panel",
            "owner_match": True,
            "selected_filenames_status": "found",
            "selected_filenames": [PANEL_BASENAME],
            "save_target_filename_status": "not_applicable",
            "save_target_filename": None,
        }
    return {
        "status": "none",
        "surface_kind": "none",
        "panel_kind": "none",
        "owner_match": False,
        "selected_filenames_status": "not_requested",
        "selected_filenames": [],
        "save_target_filename_status": "not_requested",
        "save_target_filename": None,
    }


def _dialog_tree_result() -> dict[str, Any]:
    return {
        "app": APP,
        "bundle_id": "org.example.synthetic",
        "snapshot": "owner001",
        "root": PANEL_OWNER_REF,
        "tree": {
            "role": "AXWindow",
            "ref": PANEL_OWNER_REF,
            "children": [{
                "role": "AXSheet",
                "ref": PANEL_SHEET_REF,
                "actions": ["cancel"],
                "children": [{
                    "role": "AXButton",
                    "title": "Open",
                    "description": "",
                    "ref": PANEL_BUTTON_REF,
                    "actions": ["press"],
                }],
            }],
        },
        "complete": True,
        "truncated": False,
        "stopped_by": None,
        "elements_read": 3,
        "unanswered": 0,
    }


def _expected_calls(scenario: str) -> list[tuple[str, dict[str, Any], dict[str, Any]]]:
    if scenario == "open_receiver_success":
        def windows(owner_ref: str) -> tuple[str, dict[str, Any], dict[str, Any]]:
            return ("mac_window", {"action": "list", "app": APP}, _success({
                "windows": [{
                    "app": APP, "bundle_id": "org.example.synthetic", "pid": 501, "window_id": 4242,
                    "title": "Synthetic", "frame": None, "minimized": False, "main": True, "focused": True,
                    "ref": owner_ref,
                }],
                "truncated": False, "complete": True, "stopped_by": None, "failed_apps": [],
                "message": "Listed 1 Accessibility windows.",
            }))

        def inspect(
            include_filenames: bool, owner_ref: str = PANEL_OWNER_REF,
        ) -> tuple[str, dict[str, Any], dict[str, Any]]:
            return (
                "mac_dialog_inspect",
                {"app": APP, "owner_window_ref": owner_ref, "include_filenames": include_filenames},
                _success(_dialog_inspect_result(include_filenames=include_filenames)),
            )

        tree = (
            "mac_ui_tree",
            {"app": APP, "root": PANEL_OWNER_REF},
            _success(_dialog_tree_result()),
        )
        press = (
            "mac_ax_action",
            {"app": APP, "ref": PANEL_BUTTON_REF, "action": "press"},
            _success({
                "delivered": True,
                "verified": True,
                "checked": "AXValue",
                "opened": [],
                "closed": [],
                "foreground_app_before": "Synthetic Other App",
                "foreground_app_after": "Synthetic Other App",
                "foreground_changed": False,
                "message": "Synthetic panel action acknowledged.",
            }),
        )
        return [
            inspect(True), tree, inspect(True), tree, windows(PANEL_OWNER_REF), press,
            windows(PANEL_OWNER_REF_AFTER_ACTION), inspect(False, PANEL_OWNER_REF_AFTER_ACTION),
        ]

    find_arguments = {
        "app": APP,
        "role": ROLE,
        "text": LABEL,
        "exact": True,
        "limit": 50,
    }
    action_arguments = {
        "app": APP,
        "ref": "before001.1",
        "action": "set_value",
        "value": QUERY,
        "background": True,
    }
    first_find = ("mac_find", find_arguments, _success(_find_result("before001", "previous")))
    action = ("mac_ax_action", action_arguments, _action_unknown() if scenario == "unknown" else _success({
        "delivered": True,
        "verified": True,
        "checked": "AXValue",
        "opened": [],
        "closed": [],
        "foreground_app_before": "Synthetic Other App",
        "foreground_app_after": "Synthetic Other App",
        "foreground_changed": False,
        "message": "Synthetic action acknowledged.",
    }))
    fresh_find = ("mac_find", find_arguments, _success(_find_result("after001", QUERY)))
    if scenario == "unknown":
        return [first_find, action, fresh_find]
    wait_arguments = {
        "app": APP,
        "role": ROLE,
        "text": QUERY,
        "exact": True,
        "state": "present",
        "timeout_seconds": 2.0,
    }
    wait_result = {
        "app": APP,
        "state": "present",
        "waited_seconds": 0.1,
        "snapshot": "wait001",
        "matches": [_element("wait001", QUERY)],
    }
    return [first_find, action, ("mac_wait", wait_arguments, _success(wait_result)), fresh_find]


def _write(message: Mapping[str, Any]) -> None:
    sys.stdout.write(json.dumps(message, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def serve(scenario: str) -> None:
    expected_calls = _expected_calls(scenario)
    initialized = False
    initialized_notification_seen = False
    call_index = 0

    for raw_line in sys.stdin.buffer:
        try:
            message = json.loads(raw_line)
        except (UnicodeError, json.JSONDecodeError):
            raise FixtureContractError from None
        if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
            raise FixtureContractError

        method = message.get("method")
        if method == "initialize":
            if initialized or set(message) != {"jsonrpc", "id", "method", "params"}:
                raise FixtureContractError
            _require_same(message["id"], 1)
            _require_same(message["params"], {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "maccontrol-python-client", "version": "1.0.0"},
            })
            initialized = True
            _write({"jsonrpc": "2.0", "id": 1, "result": {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {},
                "serverInfo": {"name": "synthetic-native-ax-workflow", "version": "1.0.0"},
            }})
            continue

        if method == "notifications/initialized":
            if not initialized or initialized_notification_seen or set(message) != {"jsonrpc", "method"}:
                raise FixtureContractError
            initialized_notification_seen = True
            continue

        if method != "tools/call" or not initialized_notification_seen:
            raise FixtureContractError
        if set(message) != {"jsonrpc", "id", "method", "params"}:
            raise FixtureContractError
        if call_index >= len(expected_calls):
            raise FixtureContractError
        _require_same(message["id"], call_index + 2)
        tool_name, arguments, result = expected_calls[call_index]
        _require_same(message["params"], {"name": tool_name, "arguments": arguments})
        _write({"jsonrpc": "2.0", "id": call_index + 2, "result": result})
        call_index += 1

    if not initialized or not initialized_notification_seen or call_index != len(expected_calls):
        raise FixtureContractError


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--scenario", choices=("success", "unknown", "open_receiver_success"), required=True)
    args = parser.parse_args()
    try:
        serve(args.scenario)
    except BaseException:
        # Keep protocol details and synthetic caller text out of child output.
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
