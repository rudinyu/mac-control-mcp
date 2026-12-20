"""Synthetic newline-stdio MCP server for operation-timeline transport tests."""

from __future__ import annotations

import argparse
import base64
import json
import struct
import sys
import zlib
from pathlib import Path
from typing import Any


WIDTH = 8
HEIGHT = 4
REQUEST_ARGUMENTS = {
    "redactions": [{"x": 0.25, "y": 0.25, "width": 0.5, "height": 0.5}],
    "ocr": "REQUEST_OCR_SENTINEL",
    "text": "REQUEST_TEXT_SENTINEL",
    "private": "REQUEST_ARGUMENT_SENTINEL",
}
PNG_METADATA_SENTINEL = b"RAW_SCREENSHOT_PNG_METADATA_SENTINEL"


def _chunk(kind: bytes, data: bytes) -> bytes:
    return (
        struct.pack(">I", len(data))
        + kind
        + data
        + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    )


def _synthetic_png() -> bytes:
    pixels = bytes((31, 67, 101, 255)) * (WIDTH * HEIGHT)
    scanlines = b"".join(
        b"\x00" + pixels[row * WIDTH * 4:(row + 1) * WIDTH * 4]
        for row in range(HEIGHT)
    )
    header = struct.pack(">IIBBBBB", WIDTH, HEIGHT, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _chunk(b"IHDR", header)
        + _chunk(b"tEXt", b"Comment\x00" + PNG_METADATA_SENTINEL)
        + _chunk(b"IDAT", zlib.compress(scanlines, level=9))
        + _chunk(b"IEND", b"")
    )


def _record(marker: str | None, value: str) -> None:
    if marker:
        with Path(marker).open("a", encoding="utf-8") as stream:
            stream.write(value + "\n")


def _send(value: Any) -> None:
    sys.stdout.buffer.write(json.dumps(value, separators=(",", ":")).encode("utf-8") + b"\n")
    sys.stdout.buffer.flush()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--marker", required=True)
    args = parser.parse_args()

    initialized = False
    for raw_line in sys.stdin.buffer:
        request = json.loads(raw_line.decode("utf-8"))
        if not isinstance(request, dict):
            return 2
        method = request.get("method")
        if method == "initialize":
            _record(args.marker, "initialize")
            _send({
                "jsonrpc": "2.0",
                "id": request.get("id"),
                "result": {
                    "protocolVersion": request["params"]["protocolVersion"],
                    "capabilities": {},
                    "serverInfo": {"name": "synthetic-timeline", "version": "1"},
                },
            })
        elif method == "notifications/initialized":
            initialized = True
            _record(args.marker, "notifications/initialized")
        elif method == "tools/call":
            _record(args.marker, "tools/call")
            params = request.get("params")
            if (
                not initialized
                or not isinstance(params, dict)
                or params.get("name") != "mac_screenshot_markup"
                or params.get("arguments") != REQUEST_ARGUMENTS
            ):
                result: dict[str, Any] = {"isError": True, "content": []}
            else:
                png_data = base64.b64encode(_synthetic_png()).decode("ascii")
                result = {
                    "isError": False,
                    "structuredContent": {
                        "width": WIDTH,
                        "height": HEIGHT,
                        "private": "RESPONSE_STRUCTURED_SENTINEL",
                    },
                    "content": [
                        {"type": "text", "text": "RESPONSE_TEXT_SENTINEL"},
                        {"type": "image", "mimeType": "image/png", "data": png_data},
                    ],
                    "private": "RESPONSE_BODY_SENTINEL",
                }
            _send({"jsonrpc": "2.0", "id": request.get("id"), "result": result})
        else:
            return 3

    _record(args.marker, "eof")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
