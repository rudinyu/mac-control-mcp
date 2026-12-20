"""Synthetic newline-stdio MCP child for browser file-selection workflow tests."""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path
from typing import Any


BROWSER = "chrome"
TAB_ID = 73
FILE_LABEL = "Synthetic upload input"
PRIVATE_FILENAME = "PRIVATE_SYNTHETIC_FILENAME_SENTINEL"
PRIVATE_PATH = "PRIVATE_SYNTHETIC_PATH_SENTINEL"
PRIVATE_FILE_COUNT = "PRIVATE_SYNTHETIC_FILE_COUNT_SENTINEL"
PRIVATE_BYTES = "PRIVATE_SYNTHETIC_BYTES_SENTINEL"
PRIVATE_CONTENT = "PRIVATE_SYNTHETIC_CONTENT_SENTINEL"
PRIVATE_RAW_ERROR = "PRIVATE_SYNTHETIC_RAW_ERROR_SENTINEL"


def _record(path: str, event: str) -> None:
    with open(path, "a", encoding="utf-8") as stream:
        stream.write(event + "\n")


def _send(value: Any) -> None:
    sys.stdout.buffer.write(json.dumps(value, separators=(",", ":")).encode("utf-8") + b"\n")
    sys.stdout.buffer.flush()


def _response(request_id: Any, result: Any) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def _fail() -> int:
    return 12


def _snapshot(scenario: str, selected: bool, tab_id: int) -> dict[str, Any]:
    item: dict[str, Any] = {
        "role": "file",
        "text": FILE_LABEL,
        "tag": "input",
        "type": "file",
        "disabled": False,
        "ref": "mc-00000000000000000000000000000001",
    }
    if scenario == "malformed":
        item["file_selected"] = "true"
    elif scenario != "missing":
        item["file_selected"] = selected

    items = [item]
    if scenario == "ambiguous":
        duplicate = dict(item)
        duplicate["ref"] = "mc-00000000000000000000000000000002"
        items.append(duplicate)

    evidence: dict[str, Any] = {
        "browser": BROWSER,
        "source": f"{BROWSER}-web-extension",
        "connected": True,
        "user_action_required": False,
        "busy": False,
        "owner_active": False,
        "tab_id": TAB_ID,
        "url": f"https://synthetic.invalid/{PRIVATE_PATH}?name={PRIVATE_FILENAME}",
        "title": PRIVATE_FILENAME,
        "items": items,
        "truncated": False,
        "message": f"{PRIVATE_FILE_COUNT} {PRIVATE_BYTES} {PRIVATE_CONTENT}",
    }
    if scenario == "identity_mismatch":
        evidence["tab_id"] = tab_id + 1
    return evidence


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--scenario", required=True)
    parser.add_argument("--marker", required=True)
    args = parser.parse_args()
    if args.scenario not in {
        "success", "malformed", "missing", "ambiguous", "identity_mismatch",
        "tool_error", "transport_error",
    }:
        return _fail()

    initialize_seen = False
    initialized = False
    call_count = 0
    next_request_id = 1
    for raw_line in sys.stdin.buffer:
        try:
            request = json.loads(raw_line.decode("utf-8"))
        except Exception:
            return _fail()
        if not isinstance(request, dict) or request.get("jsonrpc") != "2.0":
            return _fail()

        method = request.get("method")
        if method == "initialize":
            params = request.get("params")
            if (
                initialize_seen
                or set(request) != {"jsonrpc", "id", "method", "params"}
                or type(request.get("id")) is not int
                or request["id"] != next_request_id
                or not isinstance(params, dict)
                or set(params) != {"protocolVersion", "capabilities", "clientInfo"}
                or not isinstance(params.get("protocolVersion"), str)
                or params.get("capabilities") != {}
                or params.get("clientInfo") != {"name": "maccontrol-python-client", "version": "1.0.0"}
            ):
                return _fail()
            initialize_seen = True
            next_request_id += 1
            _record(args.marker, "initialize")
            _send(_response(request["id"], {
                "protocolVersion": params["protocolVersion"],
                "capabilities": {},
                "serverInfo": {"name": "synthetic-browser-file-selection", "version": "1"},
            }))
        elif method == "notifications/initialized":
            if set(request) != {"jsonrpc", "method"} or not initialize_seen or initialized:
                return _fail()
            initialized = True
            _record(args.marker, "initialized")
        elif method == "tools/call":
            params = request.get("params")
            if (
                not initialized
                or set(request) != {"jsonrpc", "id", "method", "params"}
                or type(request.get("id")) is not int
                or request["id"] != next_request_id
                or not isinstance(params, dict)
                or set(params) != {"name", "arguments"}
                or params.get("name") != "mac_browser_snapshot"
                or params.get("arguments") != {"browser": BROWSER, "tab_id": TAB_ID, "max_items": 100}
            ):
                return _fail()

            call_count += 1
            next_request_id += 1
            if args.scenario == "success" and call_count > 2:
                return _fail()
            if args.scenario != "success" and call_count > 1:
                return _fail()
            _record(args.marker, "mac_browser_snapshot")

            if args.scenario == "transport_error":
                os._exit(17)
            if args.scenario == "tool_error":
                result = {
                    "isError": True,
                    "content": [{"type": "text", "text": PRIVATE_RAW_ERROR}],
                }
            else:
                selected = call_count == 2
                tab_id = params["arguments"]["tab_id"]
                result = {
                    "isError": False,
                    "structuredContent": _snapshot(args.scenario, selected, tab_id),
                    "content": [],
                }
            _send(_response(request["id"], result))
        else:
            return _fail()

    if not initialize_seen or not initialized or call_count != (2 if args.scenario == "success" else 1):
        return _fail()
    _record(args.marker, "eof")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
