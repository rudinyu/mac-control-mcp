"""Synthetic newline-stdio MCP server for local session-manager tests only."""

from __future__ import annotations

import argparse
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


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", default="normal")
    parser.add_argument("--marker")
    args = parser.parse_args()

    if args.mode == "stderr_flood":
        chunk = b"stderr-only\n" * 4096
        for _ in range(32):
            sys.stderr.buffer.write(chunk)
        sys.stderr.buffer.flush()

    initialized = False
    call_count = 0
    for raw_line in sys.stdin.buffer:
        try:
            request = json.loads(raw_line.decode("utf-8"))
        except Exception:
            os._exit(4)
        if not isinstance(request, dict):
            os._exit(5)
        method = request.get("method")
        if method == "initialize":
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
        elif method == "notifications/cancelled":
            _record(args.marker, "cancelled")
        elif method == "tools/list":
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
            if args.mode == "tools_list_not_array":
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
            _record(args.marker, "call")
            if args.mode == "early_call_exit":
                os._exit(8)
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
