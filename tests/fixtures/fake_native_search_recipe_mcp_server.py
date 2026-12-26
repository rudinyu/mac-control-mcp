"""Synthetic stdio child for WeChat recipe version-guard integration tests."""

from __future__ import annotations

import argparse
import base64
import json
import sys
from collections.abc import Mapping
from typing import Any


APP = "WeChat"
BUNDLE_ID = "com.tencent.xinWeChat"
ROLE = "AXTextArea"
LABEL = "Search"
QUERY = "synthetic recipe query"
PROTOCOL_VERSION = "2025-11-25"
JPEG = base64.b64encode(
    b"\xff\xd8\xff\xc0\x00\x11\x08\x00\x30\x00\x40"
    b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00\xff\xd9"
).decode("ascii")


class FixtureContractError(Exception):
    """A deliberately redacted protocol or call-contract failure."""


def _same(actual: Any, expected: Any) -> bool:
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


def _success(data: Mapping[str, Any], *, image: Mapping[str, Any] | None = None) -> dict[str, Any]:
    content: list[dict[str, Any]] = [{
        "type": "text",
        "text": json.dumps(data, ensure_ascii=False, separators=(",", ":")),
    }]
    if image is not None:
        content.append(dict(image))
    return {"isError": False, "content": content, "structuredContent": dict(data)}


def _find_result(snapshot: str, value: str, version: str | None) -> dict[str, Any]:
    return {
        "app": APP,
        "app_version": version,
        "snapshot": snapshot,
        "matches": [{
            "role": ROLE,
            "title": LABEL,
            "description": "",
            "value": value,
            "ref": f"{snapshot}.1",
            "actions": ["set_value"],
        }],
        "complete": True,
        "stopped_by": None,
    }


def _screenshot_result() -> dict[str, Any]:
    metadata = {
        "action": "screenshot",
        "app": APP,
        "bundle_id": "test.synthetic.line",
        "pid": 4321,
        "window_id": 77,
        "background": True,
        "mode": "background_window",
        "full_resolution": False,
        "capture_method": "screencapturekit",
        "coordinate_space": "image_pixels_top_left",
        "width": 64,
        "height": 48,
        "image_width": 64,
        "image_height": 48,
        "screenshot_id": "synthetic-line-version-001",
        "keyboard_ready": False,
        "event_posted": False,
        "delivered": False,
        "verified": False,
        "foreground_app_before": "Synthetic Foreground",
        "foreground_app_after": "Synthetic Foreground",
        "foreground_changed": False,
        "message": "Synthetic background screenshot captured.",
        "code": None,
        "retry": None,
        "reason": None,
        "evidence": ["validated_window_pixels"],
    }
    return _success(metadata, image={"type": "image", "mimeType": "image/jpeg", "data": JPEG})


def _expected_calls(scenario: str) -> list[tuple[str, dict[str, Any], dict[str, Any]]]:
    find_arguments = {
        "app": BUNDLE_ID,
        "role": ROLE,
        "text": LABEL,
        "exact": True,
        "limit": 50,
    }
    actual_version = {
        "match": "4.2.1",
        "mismatch": "99.0",
        "unknown": None,
    }[scenario]
    first_find = ("mac_find", find_arguments, _success(_find_result("before001", "old value", actual_version)))
    if scenario in {"mismatch", "unknown"}:
        return [
            first_find,
            ("mac_computer_use", {
                "app": BUNDLE_ID,
                "action": "screenshot",
                "background": True,
            }, _screenshot_result()),
        ]

    action = ("mac_ax_action", {
        "app": BUNDLE_ID,
        "ref": "before001.1",
        "action": "set_value",
        "value": QUERY,
        "background": True,
    }, _success({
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
    wait = ("mac_wait", {
        "app": BUNDLE_ID,
        "role": ROLE,
        "text": QUERY,
        "exact": True,
        "state": "present",
        "timeout_seconds": 5.0,
    }, _success({
        "app": APP,
        "state": "present",
        "waited_seconds": 0.1,
        "snapshot": "wait001",
        "matches": [{
            "role": ROLE,
            "title": LABEL,
            "description": "",
            "value": QUERY,
            "ref": "wait001.1",
            "actions": ["set_value"],
        }],
    }))
    readback = ("mac_find", find_arguments, _success(_find_result("after001", QUERY, actual_version)))
    return [first_find, action, wait, readback]


def _write(message: Mapping[str, Any]) -> None:
    sys.stdout.write(json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def serve(scenario: str) -> None:
    expected_calls = _expected_calls(scenario)
    initialized = False
    notification_seen = False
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
                "serverInfo": {"name": "synthetic-native-search-recipes", "version": "1.0.0"},
            }})
            continue
        if method == "notifications/initialized":
            if not initialized or notification_seen or set(message) != {"jsonrpc", "method"}:
                raise FixtureContractError
            notification_seen = True
            continue
        if method != "tools/call" or not notification_seen:
            raise FixtureContractError
        if set(message) != {"jsonrpc", "id", "method", "params"} or call_index >= len(expected_calls):
            raise FixtureContractError
        _require_same(message["id"], call_index + 2)
        tool_name, arguments, result = expected_calls[call_index]
        _require_same(message["params"], {"name": tool_name, "arguments": arguments})
        _write({"jsonrpc": "2.0", "id": call_index + 2, "result": result})
        call_index += 1
    if not initialized or not notification_seen or call_index != len(expected_calls):
        raise FixtureContractError


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--scenario", choices=("match", "mismatch", "unknown"), required=True)
    args = parser.parse_args()
    try:
        serve(args.scenario)
    except BaseException:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
