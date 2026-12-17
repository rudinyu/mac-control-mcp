"""Synthetic stdio child for the native AX screenshot handoff integration."""

from __future__ import annotations

import base64
import argparse
import json
import sys
from collections.abc import Mapping
from typing import Any


APP = "Synthetic Editor"
LABEL = "Search"
ROLE = "AXTextField"
PROTOCOL_VERSION = "2025-11-25"
JPEG = base64.b64encode(
    b"\xff\xd8\xff\xc0\x00\x11\x08\x00\x30\x00\x40"
    b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00\xff\xd9"
).decode("ascii")


class FixtureContractError(Exception):
    """Redacted protocol or call-contract failure."""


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


def _screenshot_result() -> dict[str, Any]:
    metadata = {
        "action": "screenshot",
        "app": APP,
        "bundle_id": "test.synthetic.editor",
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
        "screenshot_id": "synthetic-fresh-001",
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
    find = _success({
        "app": APP,
        "snapshot": None,
        "matches": [],
        "complete": True,
        "stopped_by": None,
    })
    calls = [
        ("mac_find", {
            "app": APP,
            "role": ROLE,
            "text": LABEL,
            "exact": True,
            "limit": 50,
        }, find),
        ("mac_computer_use", {
            "app": APP,
            "action": "screenshot",
            "background": True,
        }, _screenshot_result()),
    ]
    if scenario == "adoption":
        calls.extend([
            ("mac_computer_use", {
                "app": APP,
                "background": True,
                "full_resolution": False,
                "pid": 4321,
                "window_id": 77,
                "action": "click",
                "screenshot_id": "synthetic-fresh-001",
                "x": 12,
                "y": 14,
            }, _input_result("click", "fixture-adapter-fresh-001", keyboard_ready=True)),
            ("mac_computer_use", {
                "app": APP,
                "background": True,
                "full_resolution": False,
                "pid": 4321,
                "window_id": 77,
                "action": "type",
                "screenshot_id": "fixture-adapter-fresh-001",
                "text": "synthetic text",
            }, _input_result("type", "fixture-adapter-fresh-002", keyboard_ready=True)),
        ])
    return calls


def _input_result(action: str, screenshot_id: str, *, keyboard_ready: bool) -> dict[str, Any]:
    metadata = {
        "action": action,
        "app": APP,
        "bundle_id": "test.synthetic.editor",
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
        "screenshot_id": screenshot_id,
        "keyboard_ready": keyboard_ready,
        "event_posted": True,
        "delivered": "unknown",
        "verified": False,
        "foreground_app_before": "Synthetic Foreground",
        "foreground_app_after": "Synthetic Foreground",
        "foreground_changed": False,
        "message": "Synthetic input returned a fresh screenshot.",
        "code": None,
        "retry": None,
        "reason": None,
        "evidence": ["input_events_posted", "post_action_window_pixels"],
    }
    return _success(metadata, image={"type": "image", "mimeType": "image/jpeg", "data": JPEG})


def _write(message: Mapping[str, Any]) -> None:
    sys.stdout.write(json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def serve(scenario: str) -> None:
    expected = _expected_calls(scenario)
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
                "serverInfo": {"name": "synthetic-native-ax-visual-handoff", "version": "1.0.0"},
            }})
            continue
        if method == "notifications/initialized":
            if not initialized or notification_seen or set(message) != {"jsonrpc", "method"}:
                raise FixtureContractError
            notification_seen = True
            continue
        if method != "tools/call" or not notification_seen:
            raise FixtureContractError
        if set(message) != {"jsonrpc", "id", "method", "params"} or call_index >= len(expected):
            raise FixtureContractError
        _require_same(message["id"], call_index + 2)
        tool_name, arguments, result = expected[call_index]
        _require_same(message["params"], {"name": tool_name, "arguments": arguments})
        _write({"jsonrpc": "2.0", "id": call_index + 2, "result": result})
        call_index += 1
    if not initialized or not notification_seen or call_index != len(expected):
        raise FixtureContractError


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--scenario", choices=("handoff", "adoption"), default="handoff")
    args = parser.parse_args()
    try:
        serve(args.scenario)
    except BaseException:
        # Never reveal the request or image payload in fixture diagnostics.
        raise SystemExit(1) from None
