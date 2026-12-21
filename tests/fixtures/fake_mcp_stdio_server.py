"""Synthetic newline-stdio MCP server for local session-manager tests only."""

from __future__ import annotations

import argparse
import base64
import json
import os
import sys
import time
from pathlib import Path
from typing import Any


def _record(path: str | None, event: str) -> None:
    if path:
        with open(path, "a", encoding="utf-8") as stream:
            stream.write(event + "\n")


def _send(value: Any) -> None:
    sys.stdout.buffer.write(json.dumps(value, separators=(",", ":")).encode("utf-8") + b"\n")
    sys.stdout.buffer.flush()


def _response(request_id: Any, result: Any, *, mode: str) -> dict[str, Any]:
    if mode == "wrong_call_id":
        request_id = str(request_id)
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def _synthetic_jpeg() -> str:
    width, height = 64, 48
    frame = (
        b"\xff\xc0\x00\x11\x08"
        + height.to_bytes(2, "big")
        + width.to_bytes(2, "big")
        + b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00"
    )
    return base64.b64encode(b"\xff\xd8" + frame + b"\xff\xd9").decode("ascii")


def _computer_adapter_expected_calls(scenario: str) -> list[dict[str, Any]]:
    target = {
        "app": "SyntheticApp",
        "background": True,
        "full_resolution": False,
        "window_id": 45,
    }
    if scenario == "click_sequence":
        return [
            {**target, "action": "screenshot"},
            {**target, "pid": 123, "action": "click", "screenshot_id": "synthetic-screen-1", "x": 5, "y": 7},
            {**target, "pid": 123, "action": "click", "screenshot_id": "synthetic-screen-2", "x": 8, "y": 9},
        ]
    if scenario == "anthropic_gesture":
        return [
            {**target, "action": "screenshot"},
            {**target, "pid": 123, "action": "move", "screenshot_id": "synthetic-screen-1", "x": 10, "y": 12},
            {
                **target,
                "pid": 123,
                "action": "drag",
                "screenshot_id": "synthetic-screen-2",
                "x": 10,
                "y": 12,
                "to_x": 40,
                "to_y": 42,
                "path": [{"x": 20, "y": 22}, {"x": 30, "y": 32}],
            },
            {**target, "pid": 123, "action": "click", "screenshot_id": "synthetic-screen-3", "x": 40, "y": 42},
        ]
    return []


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", default="normal")
    parser.add_argument("--scenario", default="")
    parser.add_argument("--marker")
    args = parser.parse_args()

    if args.mode == "stderr_flood":
        chunk = b"stderr-only\n" * 4096
        for _ in range(32):
            sys.stderr.buffer.write(chunk)
        sys.stderr.buffer.flush()

    initialized = False
    call_count = 0
    tools_list_count = 0
    for raw_line in sys.stdin.buffer:
        try:
            request = json.loads(raw_line.decode("utf-8"))
        except Exception:
            os._exit(4)
        if not isinstance(request, dict):
            os._exit(5)
        method = request.get("method")
        if method == "initialize":
            if args.mode in {"computer_use_e2e", "computer_adapter_e2e"}:
                _record(args.marker, "initialize")
            if args.mode == "early_init_exit":
                _record(args.marker, "early_init_exit")
                os._exit(7)
            if args.mode == "startup_timeout":
                time.sleep(0.25)
            init_result = {
                "protocolVersion": "unknown" if args.mode == "bad_init_version" else request["params"]["protocolVersion"],
                "capabilities": {},
                "serverInfo": {"name": "synthetic", "version": "1"},
            }
            response = _response(request.get("id"), init_result, mode="normal")
            if args.mode == "wrong_init_id":
                response["id"] = "mismatch"
            _send(response)
        elif method == "notifications/initialized":
            initialized = True
            if args.mode in {"computer_use_e2e", "computer_adapter_e2e"}:
                _record(args.marker, "notifications/initialized")
        elif method == "notifications/cancelled":
            _record(args.marker, "cancelled")
        elif method == "tools/list":
            tools_list_count += 1
            params = request.get("params", {})
            _record(args.marker, "list_cursor" if params.get("cursor") is not None else "list")
            if args.mode in {"timeout", "async_cancel", "list_timeout"}:
                time.sleep(0.25)

            tools = [
                {
                    "name": "echo",
                    "title": "Synthetic Echo",
                    "description": "Synthetic echo tool.",
                    "annotations": {
                        "title": "Annotated Echo",
                        "readOnlyHint": True,
                        "destructiveHint": False,
                        "idempotentHint": True,
                        "openWorldHint": False,
                        "customHint": "preserved",
                    },
                    "inputSchema": {
                        "type": "object",
                        "properties": {"text": {"type": "string"}, "disabled": False},
                        "patternProperties": {"^blocked_": False},
                        "$defs": {"never": False},
                        "dependentSchemas": {"mode": False},
                        "required": ["text"],
                        "additionalProperties": False,
                    },
                    "outputSchema": {
                        "type": "object",
                        "properties": {"text": {"type": "string"}},
                    },
                },
                {
                    "name": "status.read",
                    "annotations": {"title": "Synthetic Status", "readOnlyHint": True},
                    "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
                },
                {
                    "name": "fallback.name",
                    "inputSchema": {"type": "object", "additionalProperties": False},
                },
            ]
            result: Any = {"tools": tools, "nextCursor": "opaque-synthetic-cursor"}
            if args.mode == "tools_list_pages":
                if params.get("cursor") is None:
                    result = {"tools": [tools[0]], "nextCursor": "page-two-cursor"}
                else:
                    result = {"tools": [tools[1]]}
            elif args.mode == "tools_list_cursor_cycle":
                result = {"tools": [], "nextCursor": "cycle-page-cursor"}
            elif args.mode == "tools_list_duplicate_page":
                if params.get("cursor") is None:
                    result = {"tools": [tools[0]], "nextCursor": "duplicate-page-cursor"}
                else:
                    result = {"tools": [tools[0]]}
            elif args.mode == "tools_list_page_cap":
                result = {"tools": [], "nextCursor": f"cap-page-{tools_list_count}"}
            elif args.mode == "tools_list_not_array":
                result["tools"] = "tools-list-payload-sentinel"
            elif args.mode == "tools_list_bad_entry":
                result["tools"] = ["tools-list-payload-sentinel"]
            elif args.mode == "tools_list_missing_name":
                result["tools"] = [{"inputSchema": {"type": "object"}}]
            elif args.mode == "tools_list_bad_name":
                result["tools"] = [{
                    "name": "bad name tools-list-payload-sentinel",
                    "inputSchema": {"type": "object"},
                }]
            elif args.mode == "tools_list_bad_annotations_shape":
                result["tools"] = [{
                    "name": "bad_annotations",
                    "inputSchema": {"type": "object"},
                    "annotations": [],
                }]
            elif args.mode == "tools_list_bad_annotation_title":
                result["tools"] = [{
                    "name": "bad_annotation_title",
                    "inputSchema": {"type": "object"},
                    "annotations": {"title": 7},
                }]
            elif args.mode == "tools_list_bad_annotation_hint":
                result["tools"] = [{
                    "name": "bad_annotation_hint",
                    "inputSchema": {"type": "object"},
                    "annotations": {"readOnlyHint": 1},
                }]
            elif args.mode == "tools_list_duplicate_names":
                result["tools"] = [tools[0], tools[0]]
            elif args.mode == "tools_list_missing_schema":
                result["tools"] = [{"name": "missing_schema"}]
            elif args.mode == "tools_list_bad_schema":
                result["tools"] = [{
                    "name": "bad_schema",
                    "inputSchema": {"type": "array", "properties": "tools-list-payload-sentinel"},
                }]
            elif args.mode == "tools_list_bad_properties":
                result["tools"] = [{
                    "name": "bad_properties",
                    "inputSchema": {"type": "object", "properties": []},
                }]
            elif args.mode == "tools_list_bad_nested_schema":
                result["tools"] = [{
                    "name": "bad_nested_schema",
                    "inputSchema": {
                        "type": "object",
                        "properties": {"nested": {"type": "object", "properties": []}},
                    },
                }]
            elif args.mode == "tools_list_bad_required":
                result["tools"] = [{
                    "name": "bad_required",
                    "inputSchema": {"type": "object", "required": ["duplicate", "duplicate"]},
                }]
            elif args.mode == "tools_list_bad_output_schema":
                result["tools"] = [{
                    "name": "bad_output_schema",
                    "inputSchema": {"type": "object"},
                    "outputSchema": {"type": "string"},
                }]
            elif args.mode == "tools_list_bad_cursor":
                result["nextCursor"] = {"private": "tools-list-payload-sentinel"}
            _send(_response(request.get("id"), result, mode=args.mode))
        elif method == "tools/call":
            call_count += 1
            _record(
                args.marker,
                "tools/call" if args.mode in {"computer_use_e2e", "computer_adapter_e2e"} else "call",
            )
            if args.mode == "early_call_exit":
                os._exit(8)
            if args.mode == "computer_use_e2e":
                params = request.get("params", {})
                call_arguments = params.get("arguments") if isinstance(params, dict) else None
                if not isinstance(call_arguments, dict):
                    result: Any = {"isError": True, "content": []}
                else:
                    common_target = {
                        "app": "SyntheticApp",
                        "background": True,
                        "full_resolution": False,
                        "window_id": 45,
                    }
                    if call_count == 1:
                        expected = {**common_target, "action": "screenshot"}
                    elif call_count == 2:
                        expected = {
                            **common_target,
                            "action": "click",
                            "pid": 123,
                            "screenshot_id": "synthetic-screen-1",
                            "x": 5,
                            "y": 7,
                        }
                    else:
                        expected = {}
                    request_is_valid = (
                        initialized is True
                        and params.get("name") == "mac_computer_use"
                        and call_arguments == expected
                    )
                    if not request_is_valid:
                        result = {"isError": True, "content": []}
                    else:
                        action = call_arguments["action"]
                        screenshot_id = f"synthetic-screen-{call_count}"
                        result = {
                            "isError": False,
                            "structuredContent": {
                                "action": action,
                                "app": "SyntheticApp",
                                "bundle_id": "test.synthetic.app",
                                "pid": 123,
                                "window_id": 45,
                                "background": True,
                                "mode": "background_window",
                                "full_resolution": False,
                                "coordinate_space": "image_pixels_top_left",
                                "width": 64,
                                "height": 48,
                                "image_width": 64,
                                "image_height": 48,
                                "screenshot_id": screenshot_id,
                                "keyboard_ready": action == "click",
                                "event_posted": action == "click",
                                "delivered": "unknown" if action == "click" else False,
                                "verified": False,
                                "foreground_changed": False,
                            },
                            "content": [{
                                "type": "image",
                                "mimeType": "image/jpeg",
                                "data": _synthetic_jpeg(),
                            }],
                        }
                _send(_response(request.get("id"), result, mode=args.mode))
                continue
            if args.mode == "computer_adapter_e2e":
                params = request.get("params", {})
                call_arguments = params.get("arguments") if isinstance(params, dict) else None
                expected_calls = _computer_adapter_expected_calls(args.scenario)
                expected = expected_calls[call_count - 1] if 0 < call_count <= len(expected_calls) else {}
                request_is_valid = initialized is True and params.get("name") == "mac_computer_use" \
                    and call_arguments == expected
                if not request_is_valid:
                    result = {"isError": True, "content": []}
                else:
                    action = call_arguments["action"]
                    result = {
                        "isError": False,
                        "structuredContent": {
                            "action": action,
                            "app": "SyntheticApp",
                            "bundle_id": "test.synthetic.app",
                            "pid": 123,
                            "window_id": 45,
                            "background": True,
                            "mode": "background_window",
                            "full_resolution": False,
                            "coordinate_space": "image_pixels_top_left",
                            "width": 64,
                            "height": 48,
                            "image_width": 64,
                            "image_height": 48,
                            "screenshot_id": f"synthetic-screen-{call_count}",
                            "keyboard_ready": action == "click",
                            "event_posted": action != "screenshot",
                            "delivered": "unknown" if action != "screenshot" else False,
                            "verified": False,
                            "foreground_changed": False,
                        },
                        "content": [{
                            "type": "image",
                            "mimeType": "image/jpeg",
                            "data": _synthetic_jpeg(),
                        }],
                    }
                _send(_response(request.get("id"), result, mode=args.mode))
                continue
            if args.mode in {"timeout", "async_cancel"}:
                time.sleep(0.25)
            if args.mode == "malformed_json":
                sys.stdout.buffer.write(b"{not-json\n")
                sys.stdout.buffer.flush()
                continue
            if args.mode == "non_object":
                sys.stdout.buffer.write(b"[]\n")
                sys.stdout.buffer.flush()
                continue
            if args.mode == "oversized":
                pad = "x" * 4096
                _send(_response(request["id"], {"padding": pad}, mode=args.mode))
                continue
            if args.mode == "bad_is_error":
                result = {"isError": "not-a-bool", "content": []}
            elif args.mode == "tool_error":
                result = {"isError": True, "content": [{"type": "text", "text": "synthetic error"}]}
            else:
                params = request.get("params", {})
                result = {
                    "isError": False,
                    "content": [{"type": "text", "text": "synthetic result"}],
                    "structuredContent": {
                        "sequence": call_count,
                        "name": params.get("name"),
                        "arguments": params.get("arguments"),
                        "initialized": initialized,
                    },
                }
            _send(_response(request.get("id"), result, mode=args.mode))
        else:
            # The session manager should never send arbitrary methods or shell text.
            os._exit(6)

    _record(args.marker, "eof")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
