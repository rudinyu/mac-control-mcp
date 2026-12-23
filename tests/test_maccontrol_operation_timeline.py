"""Offline contract tests for the privacy-safe local operation timeline."""

from __future__ import annotations

import ast
import asyncio
import base64
import binascii
import inspect
import json
import os
import random
import stat
import struct
import sys
import tempfile
import unittest
import zlib
from collections.abc import Iterator, Mapping
from dataclasses import FrozenInstanceError
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_operation_timeline import (
    MAX_EVENTS,
    MAX_FRAME_PNG_BYTES,
    MAX_HTML_BYTES,
    MAX_JSON_BYTES,
    MAX_MASK_RECTANGLES,
    MAX_FRAME_DIMENSION,
    MAX_MCP_IMAGE_BLOCK_BASE64_CHARS,
    MAX_TIMELINE_FRAMES,
    MAX_TOTAL_FRAME_BYTES,
    NATIVE_MCP_OPERATIONS,
    NATIVE_MCP_OPERATION_KINDS,
    OperationTimeline,
    SCHEMA,
    SCHEMA_VERSION,
    TimelineEvent,
    TimelineFrame,
    _apply_opaque_masks,
    _decode_png_rgba,
    _encode_png_rgba,
)
from clients.maccontrol_operation_timeline_io import (
    OperationTimelineExportError,
    OperationTimelineImportError,
    export_operation_timeline_html,
    export_operation_timeline_json,
    import_operation_timeline_json,
)
from clients.maccontrol_timeline_transport import (
    NATIVE_MCP_TOOL_ALLOWLIST,
    AsyncNativeMCPTimelineTransport,
    NativeMCPTimelineTransport,
)


def _valid_payload() -> dict[str, object]:
    return {
        "schema": SCHEMA,
        "version": SCHEMA_VERSION,
        "events": [
            {
                "sequence": 1,
                "operation_path": "browser_dom",
                "call_kind": "action",
                "step_kind": "action",
                "action": "fill_text",
                "duration_ms": 12,
                "state": "transport_returned",
            }
        ],
        "frames": [],
    }


def _replace_png_idat(png_bytes: bytes, compressed_data: bytes) -> bytes:
    idat_start = 8 + 25
    original_length = int.from_bytes(png_bytes[idat_start:idat_start + 4], "big")
    original_end = idat_start + 12 + original_length
    checksum = binascii.crc32(b"IDAT" + compressed_data) & 0xFFFFFFFF
    replacement = (
        len(compressed_data).to_bytes(4, "big")
        + b"IDAT"
        + compressed_data
        + checksum.to_bytes(4, "big")
    )
    return png_bytes[:idat_start] + replacement + png_bytes[original_end:]


def _test_png_chunk(kind: bytes, data: bytes) -> bytes:
    return (len(data).to_bytes(4, "big") + kind + data
            + (binascii.crc32(kind + data) & 0xFFFFFFFF).to_bytes(4, "big"))


def _test_exif_payload(
    orientation: int | None = None,
    *,
    byte_order: str = "II",
    description: bytes | None = None,
) -> bytes:
    endian = "<" if byte_order == "II" else ">"
    entries: list[bytes] = []
    description_offset = 8 + 2 + 12 * (int(description is not None) + int(orientation is not None)) + 4
    if description is not None:
        entries.append(
            struct.pack(endian + "HHI", 0x010E, 2, len(description))
            + struct.pack(endian + "I", description_offset)
        )
    if orientation is not None:
        entries.append(
            struct.pack(endian + "HHI", 0x0112, 3, 1)
            + struct.pack(endian + "H", orientation)
            + b"\x00\x00"
        )
    return (
        byte_order.encode("ascii")
        + struct.pack(endian + "HIH", 42, 8, len(entries))
        + b"".join(entries)
        + struct.pack(endian + "I", 0)
        + (description or b"")
    )


def _test_paeth(left: int, above: int, upper_left: int) -> int:
    estimate = left + above - upper_left
    distances = (abs(estimate - left), abs(estimate - above), abs(estimate - upper_left))
    return (left, above, upper_left)[distances.index(min(distances))]


def _source_png(
    width: int,
    height: int,
    *,
    color_type: int,
    pixels: bytes,
    filter_types: tuple[int, ...] | None = None,
    text_before_idat: tuple[bytes, ...] = (),
    text_after_idat: tuple[bytes, ...] = (),
    idat_split: int | None = None,
    bit_depth: int = 8,
    interlace: int = 0,
    srgb_data: bytes | None = None,
    exif_data: bytes | None = None,
    compressed_override: bytes | None = None,
) -> bytes:
    bytes_per_pixel = 3 if color_type == 2 else 4
    stride = width * bytes_per_pixel
    if len(pixels) != stride * height:
        raise ValueError("test pixel size does not match its dimensions")
    filters = filter_types or tuple(0 for _ in range(height))
    if len(filters) != height:
        raise ValueError("test filter count does not match its height")
    scanlines = bytearray()
    previous = bytes(stride)
    for row_index, filter_type in enumerate(filters):
        row = pixels[row_index * stride:(row_index + 1) * stride]
        filtered = bytearray(stride)
        for index, sample in enumerate(row):
            left = row[index - bytes_per_pixel] if index >= bytes_per_pixel else 0
            above = previous[index]
            upper_left = previous[index - bytes_per_pixel] if index >= bytes_per_pixel else 0
            if filter_type == 0:
                predictor = 0
            elif filter_type == 1:
                predictor = left
            elif filter_type == 2:
                predictor = above
            elif filter_type == 3:
                predictor = (left + above) // 2
            elif filter_type == 4:
                predictor = _test_paeth(left, above, upper_left)
            else:
                predictor = 0
            filtered[index] = (sample - predictor) & 0xFF
        scanlines.append(filter_type)
        scanlines.extend(filtered)
        previous = row

    compressed = (compressed_override if compressed_override is not None
                  else zlib.compress(bytes(scanlines)))
    header = struct.pack(
        ">IIBBBBB", width, height, bit_depth, color_type, 0, 0, interlace
    )
    chunks = [_test_png_chunk(b"IHDR", header)]
    chunks.extend(_test_png_chunk(b"tEXt", text) for text in text_before_idat)
    if srgb_data is not None:
        chunks.append(_test_png_chunk(b"sRGB", srgb_data))
    if exif_data is not None:
        chunks.append(_test_png_chunk(b"eXIf", exif_data))
    if idat_split is None:
        chunks.append(_test_png_chunk(b"IDAT", compressed))
    else:
        chunks.extend(
            _test_png_chunk(b"IDAT", compressed[offset:offset + idat_split])
            for offset in range(0, len(compressed), idat_split)
        )
    chunks.extend(_test_png_chunk(b"tEXt", text) for text in text_after_idat)
    chunks.append(_test_png_chunk(b"IEND", b""))
    return b"\x89PNG\r\n\x1a\n" + b"".join(chunks)


def _test_png_chunk_types(png_bytes: bytes) -> tuple[bytes, ...]:
    cursor = 8
    kinds: list[bytes] = []
    while cursor < len(png_bytes):
        length = int.from_bytes(png_bytes[cursor:cursor + 4], "big")
        kinds.append(png_bytes[cursor + 4:cursor + 8])
        cursor += 12 + length
    return tuple(kinds)


def _test_png_idat_data(png_bytes: bytes) -> bytes:
    cursor = 8
    data = bytearray()
    while cursor < len(png_bytes):
        length = int.from_bytes(png_bytes[cursor:cursor + 4], "big")
        kind = png_bytes[cursor + 4:cursor + 8]
        if kind == b"IDAT":
            data.extend(png_bytes[cursor + 8:cursor + 8 + length])
        cursor += 12 + length
    return bytes(data)


def _markup_png(width: int = 5, height: int = 4) -> bytes:
    pixels = bytes((31, 67, 101)) * (width * height)
    return _source_png(width, height, color_type=2, pixels=pixels)


def _markup_response(
    png_bytes: bytes | None = None,
    *,
    width: int = 5,
    height: int = 4,
    content: list[object] | None = None,
    is_error: bool = False,
) -> dict[str, object]:
    source_png = png_bytes if png_bytes is not None else _markup_png(width, height)
    return {
        "isError": is_error,
        "structuredContent": {
            "width": width,
            "height": height,
            "delivered": True,
            "recognized_text": ["MARKUP_OCR_SENTINEL"],
            "recognized_text_candidates": [{"text": "MARKUP_CANDIDATE_SENTINEL"}],
        },
        "content": content if content is not None else [
            {"type": "text", "text": "MARKUP_RESPONSE_TEXT_SENTINEL"},
            {
                "type": "image",
                "mimeType": "image/png",
                "data": base64.b64encode(source_png).decode("ascii"),
            },
        ],
    }


class _ActionLookupCancelledMapping(Mapping[str, object]):
    def __init__(self, cancellation: asyncio.CancelledError) -> None:
        self._cancellation = cancellation

    def __getitem__(self, key: str) -> object:
        raise KeyError(key)

    def __iter__(self) -> Iterator[str]:
        return iter(())

    def __len__(self) -> int:
        return 0

    def get(self, key: str, default: object = None) -> object:
        raise self._cancellation


class OperationTimelineTests(unittest.TestCase):
    def test_file_import_round_trips_bytes_and_replay_stays_offline_and_read_only(self) -> None:
        self.assertEqual(tuple(inspect.signature(import_operation_timeline_json).parameters), ("source",))
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="action",
            step_kind="action",
            action="fill_text",
            duration_ms=12,
            state="transport_returned",
        )

        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "timeline.json"
            export_operation_timeline_json(timeline, source)
            original_bytes = source.read_bytes()
            original_identity = source.stat()
            original_names = {item.name for item in Path(directory).iterdir()}

            with patch(
                "clients.maccontrol_operation_timeline_io.OperationTimeline.from_json",
                wraps=OperationTimeline.from_json,
            ) as parse_json, patch(
                "clients.maccontrol_timeline_transport.NativeMCPTimelineTransport.__init__",
                side_effect=AssertionError("offline import and replay must not create a transport"),
            ) as create_transport, patch(
                "clients.maccontrol_timeline_transport.NativeMCPTimelineTransport.__call__",
                side_effect=AssertionError("offline replay must not dispatch a transport"),
            ) as dispatch_transport:
                restored = import_operation_timeline_json(source)
                replayed = tuple(restored.replay())

            parse_json.assert_called_once()
            self.assertIsInstance(parse_json.call_args.args[0], bytes)
            create_transport.assert_not_called()
            dispatch_transport.assert_not_called()
            self.assertEqual(restored.to_json(), timeline.to_json())
            self.assertEqual([item.as_dict() for item in replayed], [
                item.as_dict() for item in timeline.replay()
            ])
            self.assertEqual(source.read_bytes(), original_bytes)
            self.assertEqual(source.stat().st_ino, original_identity.st_ino)
            self.assertEqual({item.name for item in Path(directory).iterdir()}, original_names)

    def test_file_import_rejects_symlinks_and_non_regular_files_without_blocking_on_fifo(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            regular = root / "valid.json"
            regular.write_bytes(OperationTimeline().to_json().encode("utf-8"))
            symlink = root / "linked.json"
            symlink.symlink_to(regular)
            with self.assertRaisesRegex(OperationTimelineImportError, "symlink"):
                import_operation_timeline_json(symlink)

            with self.assertRaisesRegex(OperationTimelineImportError, "regular file"):
                import_operation_timeline_json(root)

            fifo = root / "timeline.fifo"
            os.mkfifo(fifo)
            real_open = os.open
            opened_flags: list[int] = []

            def require_nonblocking_open(path: str | os.PathLike[str], flags: int, *args: object,
                                         **kwargs: object) -> int:
                if Path(path) == fifo:
                    opened_flags.append(flags)
                    self.assertTrue(flags & os.O_NONBLOCK)
                return real_open(path, flags, *args, **kwargs)

            with patch(
                "clients.maccontrol_operation_timeline_io.os.open",
                side_effect=require_nonblocking_open,
            ):
                with self.assertRaisesRegex(OperationTimelineImportError, "regular file"):
                    import_operation_timeline_json(fifo)
            self.assertEqual(len(opened_flags), 1)

    def test_file_import_fails_closed_without_o_nofollow(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "timeline.json"
            source.write_bytes(OperationTimeline().to_json().encode("utf-8"))
            with patch("clients.maccontrol_operation_timeline_io.os.O_NOFOLLOW", None), patch(
                "clients.maccontrol_operation_timeline_io.os.open"
            ) as open_source:
                with self.assertRaisesRegex(OperationTimelineImportError, "cannot safely reject"):
                    import_operation_timeline_json(source)
            open_source.assert_not_called()

    def test_file_import_bounds_reads_to_json_limit_plus_one(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            oversized = Path(directory) / "oversized.json"
            oversized.write_bytes(b"x" * (MAX_JSON_BYTES + 1))
            with patch("clients.maccontrol_operation_timeline_io.os.read") as read_source:
                with self.assertRaisesRegex(ValueError, "byte limit"):
                    import_operation_timeline_json(oversized)
            read_source.assert_not_called()

            changing = Path(directory) / "changing.json"
            changing.write_bytes(b"initial")
            real_fstat = os.fstat
            bytes_read = 0

            def report_empty_file(descriptor: int) -> SimpleNamespace:
                actual = real_fstat(descriptor)
                return SimpleNamespace(st_mode=actual.st_mode, st_size=0)

            def grow_while_reading(descriptor: int, count: int) -> bytes:
                nonlocal bytes_read
                bytes_read += count
                return b"x" * count

            with patch(
                "clients.maccontrol_operation_timeline_io.os.fstat",
                side_effect=report_empty_file,
            ), patch(
                "clients.maccontrol_operation_timeline_io.os.read",
                side_effect=grow_while_reading,
            ):
                with self.assertRaisesRegex(ValueError, "byte limit"):
                    import_operation_timeline_json(changing)
            self.assertEqual(bytes_read, MAX_JSON_BYTES + 1)

    def test_file_import_bounds_errors_and_never_echoes_source_contents(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "invalid.json"
            invalid_schema = json.dumps({
                "schema": SCHEMA,
                "version": SCHEMA_VERSION,
                "events": [],
                "private": "PRIVATE_FILE_CONTENT_SENTINEL",
            }).encode("utf-8")
            for payload in (
                b"{PRIVATE_FILE_CONTENT_SENTINEL",
                b"\xffPRIVATE_FILE_CONTENT_SENTINEL",
                invalid_schema,
            ):
                with self.subTest(payload=payload[:4]):
                    source.write_bytes(payload)
                    with self.assertRaisesRegex(ValueError, "JSON file is invalid") as caught:
                        import_operation_timeline_json(source)
                    self.assertNotIn("PRIVATE_FILE_CONTENT_SENTINEL", str(caught.exception))
                    self.assertIsNone(caught.exception.__cause__)

    def test_file_export_writes_sanitized_json_with_private_mode_only_when_called(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="action",
            step_kind="action",
            action="fill_text",
            duration_ms=12,
            state="transport_returned",
        )

        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "timeline.json"
            exported = export_operation_timeline_json(timeline, target)

            self.assertEqual(exported, target)
            self.assertEqual(target.read_bytes(), timeline.to_json().encode("utf-8"))
            self.assertEqual(stat.S_IMODE(os.stat(target, follow_symlinks=False).st_mode), 0o600)
            self.assertEqual([item.name for item in Path(directory).iterdir()], [target.name])

    def test_file_export_refuses_existing_files_and_symlink_targets(self) -> None:
        timeline = OperationTimeline()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            existing = root / "existing.json"
            existing.write_bytes(b"KEEP_EXISTING_FILE")
            with self.assertRaises(FileExistsError):
                export_operation_timeline_json(timeline, existing)
            self.assertEqual(existing.read_bytes(), b"KEEP_EXISTING_FILE")

            referent = root / "referent.json"
            referent.write_bytes(b"KEEP_SYMLINK_REFERENT")
            symlink_target = root / "linked.json"
            symlink_target.symlink_to(referent)
            with self.assertRaises(FileExistsError):
                export_operation_timeline_json(timeline, symlink_target)
            self.assertTrue(symlink_target.is_symlink())
            self.assertEqual(referent.read_bytes(), b"KEEP_SYMLINK_REFERENT")
            self.assertEqual({item.name for item in root.iterdir()}, {
                "existing.json", "referent.json", "linked.json",
            })

    def test_file_export_enforces_the_json_byte_limit_before_creating_files(self) -> None:
        timeline = OperationTimeline()
        serialized_size = len(timeline.to_json().encode("utf-8"))
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "too-large.json"
            with patch("clients.maccontrol_operation_timeline_io.MAX_JSON_BYTES", serialized_size - 1):
                with self.assertRaisesRegex(ValueError, "JSON byte limit"):
                    export_operation_timeline_json(timeline, target)
            self.assertFalse(target.exists())
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_file_export_removes_partial_file_after_write_failure(self) -> None:
        timeline = OperationTimeline()
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "failed.json"
            real_write = os.write
            writes = 0

            def fail_after_partial(descriptor: int, payload: bytes | memoryview) -> int:
                nonlocal writes
                writes += 1
                if writes == 1:
                    return real_write(descriptor, payload[:3])
                raise OSError("synthetic disk-full failure")

            with patch("clients.maccontrol_operation_timeline_io.os.write", side_effect=fail_after_partial):
                with self.assertRaises(OSError):
                    export_operation_timeline_json(timeline, target)
            self.assertFalse(target.exists())
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_file_export_fails_closed_if_partial_is_replaced_by_symlink_during_publish(self) -> None:
        timeline = OperationTimeline()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "raced.json"

            def race_publish(source: str, destination: str, *, src_dir_fd: int,
                             dst_dir_fd: int, follow_symlinks: bool) -> None:
                os.unlink(source, dir_fd=src_dir_fd)
                os.symlink("outside-sentinel", source, dir_fd=src_dir_fd)
                os.symlink("outside-sentinel", destination, dir_fd=dst_dir_fd)

            with patch("clients.maccontrol_operation_timeline_io.os.link", side_effect=race_publish):
                with self.assertRaisesRegex(
                    OperationTimelineExportError, "refusing to report export success"
                ) as caught:
                    export_operation_timeline_json(timeline, target)

            self.assertTrue(target.is_symlink())
            self.assertIn(str(target), str(caught.exception))
            self.assertIn("partial path", str(caught.exception))
            partial_files = [item for item in root.iterdir() if item.name.endswith(".partial")]
            self.assertEqual(len(partial_files), 1)
            self.assertTrue(partial_files[0].is_symlink())

    def test_file_export_reports_when_partial_cleanup_is_not_safe_or_possible(self) -> None:
        timeline = OperationTimeline()
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "failed-cleanup.json"
            with patch(
                "clients.maccontrol_operation_timeline_io.os.write",
                side_effect=OSError("synthetic disk-full failure"),
            ), patch(
                "clients.maccontrol_operation_timeline_io.os.unlink",
                side_effect=PermissionError("synthetic cleanup failure"),
            ):
                with self.assertRaisesRegex(OperationTimelineExportError, "could not safely remove") as caught:
                    export_operation_timeline_json(timeline, target)

            partial_files = [item for item in Path(directory).iterdir() if item.name.endswith(".partial")]
            self.assertFalse(target.exists())
            self.assertEqual(len(partial_files), 1)
            self.assertIn(str(partial_files[0]), str(caught.exception))

    def test_html_file_export_writes_static_output_with_private_mode(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="action",
            step_kind="action",
            action="click",
            duration_ms=5,
            state="transport_returned",
        )

        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "timeline.html"
            expected = timeline.to_html().encode("utf-8")
            exported = export_operation_timeline_html(timeline, target)

            self.assertEqual(exported, target)
            self.assertEqual(target.read_bytes(), expected)
            self.assertIn(b"<!doctype html>", expected)
            self.assertNotIn(b"<script", expected.lower())
            self.assertNotIn(b"href=", expected.lower())
            self.assertNotIn(b"src=", expected.lower())
            self.assertEqual(stat.S_IMODE(os.stat(target, follow_symlinks=False).st_mode), 0o600)
            self.assertEqual([item.name for item in Path(directory).iterdir()], [target.name])

    def test_html_file_export_enforces_html_byte_limit_before_creating_files(self) -> None:
        timeline = OperationTimeline()
        rendered_size = len(timeline.to_html().encode("utf-8"))
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "too-large.html"
            with patch("clients.maccontrol_operation_timeline_io.MAX_HTML_BYTES", rendered_size - 1):
                with self.assertRaisesRegex(ValueError, "HTML byte limit"):
                    export_operation_timeline_html(timeline, target)
            self.assertFalse(target.exists())
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_html_file_export_refuses_existing_files_and_symlink_targets(self) -> None:
        timeline = OperationTimeline()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            existing = root / "existing.html"
            existing.write_bytes(b"KEEP_EXISTING_HTML")
            with self.assertRaises(FileExistsError):
                export_operation_timeline_html(timeline, existing)
            self.assertEqual(existing.read_bytes(), b"KEEP_EXISTING_HTML")

            referent = root / "referent.html"
            referent.write_bytes(b"KEEP_HTML_SYMLINK_REFERENT")
            symlink_target = root / "linked.html"
            symlink_target.symlink_to(referent)
            with self.assertRaises(FileExistsError):
                export_operation_timeline_html(timeline, symlink_target)
            self.assertTrue(symlink_target.is_symlink())
            self.assertEqual(referent.read_bytes(), b"KEEP_HTML_SYMLINK_REFERENT")
            self.assertEqual({item.name for item in root.iterdir()}, {
                "existing.html", "referent.html", "linked.html",
            })

    def test_html_file_export_removes_partial_file_after_write_failure(self) -> None:
        timeline = OperationTimeline()
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "failed.html"
            real_write = os.write
            writes = 0

            def fail_after_partial(descriptor: int, payload: bytes | memoryview) -> int:
                nonlocal writes
                writes += 1
                if writes == 1:
                    return real_write(descriptor, payload[:3])
                raise OSError("synthetic disk-full failure")

            with patch("clients.maccontrol_operation_timeline_io.os.write", side_effect=fail_after_partial):
                with self.assertRaises(OSError):
                    export_operation_timeline_html(timeline, target)
            self.assertFalse(target.exists())
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_html_file_export_reports_when_partial_cleanup_fails(self) -> None:
        timeline = OperationTimeline()
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "failed-cleanup.html"
            with patch(
                "clients.maccontrol_operation_timeline_io.os.write",
                side_effect=OSError("synthetic disk-full failure"),
            ), patch(
                "clients.maccontrol_operation_timeline_io.os.unlink",
                side_effect=PermissionError("synthetic cleanup failure"),
            ):
                with self.assertRaisesRegex(OperationTimelineExportError, "could not safely remove") as caught:
                    export_operation_timeline_html(timeline, target)

            partial_files = [item for item in Path(directory).iterdir() if item.name.endswith(".partial")]
            self.assertFalse(target.exists())
            self.assertEqual(len(partial_files), 1)
            self.assertIn(str(partial_files[0]), str(caught.exception))

    def test_to_html_renders_ordered_visual_rows_without_changing_json_or_replay(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="action",
            step_kind="action",
            action="fill_text",
            duration_ms=12,
            state="transport_returned",
        )
        timeline.record_computer_use_call(
            action="click",
            duration_ms=28,
            state="transport_raised",
            failure_kind="timeout",
        )
        timeline.record_native_mcp_call(
            tool_name="mac_find",
            duration_ms=4,
            state="transport_returned",
        )
        original_json = timeline.to_json()
        original_events = tuple(event.as_dict() for event in timeline.replay())

        rendered = timeline.to_html()

        self.assertEqual(rendered.count('<li class="event state-'), 3)
        self.assertLess(rendered.index("Event 1"), rendered.index("Event 2"))
        self.assertLess(rendered.index("Event 2"), rendered.index("Event 3"))
        for value in (
            "browser_dom", "computer_use_visual", "native_mcp", "fill_text", "click",
            "mac_find", "transport_returned", "transport_raised", "timeout", "12 ms", "28 ms",
        ):
            with self.subTest(value=value):
                self.assertIn(value, rendered)
        self.assertEqual(timeline.to_json(), original_json)
        self.assertEqual(tuple(event.as_dict() for event in timeline.replay()), original_events)

    def test_to_html_escapes_event_text_and_rejects_unvalidated_markup(self) -> None:
        payload = '<script>alert("x")</script>&'
        timeline = OperationTimeline()
        with patch(
            "clients.maccontrol_operation_timeline._BROWSER_ACTIONS",
            frozenset({"click", "fill_text", payload}),
        ):
            timeline.record_browser_call(
                call_kind="action",
                step_kind="action",
                action=payload,
                duration_ms=0,
                state="transport_returned",
            )
            rendered = timeline.to_html()
        self.assertIn("&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;&amp;", rendered)
        self.assertNotIn(payload, rendered)

        malformed_timeline = OperationTimeline()
        malformed_timeline._events.append(TimelineEvent(
            sequence=1,
            operation_path='<img src=x onerror="alert(1)">',
            call_kind="action",
            step_kind="action",
            action="click",
            duration_ms=0,
            state="transport_returned",
        ))
        with self.assertRaises(ValueError):
            malformed_timeline.to_html()

    def test_to_html_exposes_only_allowlisted_event_fields(self) -> None:
        timeline = OperationTimeline()
        event = timeline.record_browser_call(
            call_kind="snapshot",
            step_kind="readback",
            duration_ms=7,
            state="transport_returned",
        )
        object.__setattr__(event, "caller_secret", "HTML_PRIVATE_METADATA_SENTINEL")

        rendered = timeline.to_html()

        self.assertNotIn("HTML_PRIVATE_METADATA_SENTINEL", rendered)
        self.assertNotIn("caller_secret", rendered)
        self.assertIn("browser_dom", rendered)
        self.assertIn("readback", rendered)

    def test_to_html_is_self_contained_and_contains_no_script_or_external_resources(self) -> None:
        timeline = OperationTimeline()
        timeline.record_computer_use_call(action="screenshot", duration_ms=1, state="transport_returned")
        rendered = timeline.to_html().lower()

        self.assertNotRegex(rendered, r"<\s*script\b")
        self.assertNotRegex(rendered, r"<\s*img\b")
        self.assertNotRegex(rendered, r"\s(?:src|href)\s*=")
        self.assertNotIn("http://", rendered)
        self.assertNotIn("https://", rendered)
        self.assertNotIn("javascript:", rendered)
        self.assertIn("<style>", rendered)
        self.assertIn("</html>", rendered)

    def test_to_html_enforces_output_byte_bound_at_maximum_event_count(self) -> None:
        timeline = OperationTimeline()
        for index in range(MAX_EVENTS):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="readback",
                duration_ms=index,
                state="transport_returned",
            )

        rendered = timeline.to_html()

        self.assertLessEqual(len(rendered.encode("utf-8")), MAX_HTML_BYTES)
        with patch("clients.maccontrol_operation_timeline.MAX_HTML_BYTES", 16):
            with self.assertRaisesRegex(ValueError, "HTML byte limit"):
                timeline.to_html()

    def test_to_html_renders_an_explicit_empty_state(self) -> None:
        rendered = OperationTimeline().to_html()

        self.assertIn('<p class="empty" role="status">No events recorded.</p>', rendered)
        self.assertNotIn('<li class="event ', rendered)

    def test_browser_only_v1_export_remains_importable_and_byte_stable(self) -> None:
        legacy_export = (
            '{"events":[{"action":"fill_text","call_kind":"action",'
            '"duration_ms":12,"operation_path":"browser_dom","sequence":1,'
            '"state":"transport_returned","step_kind":"action"}],'
            '"schema":"maccontrol.operation-timeline","version":1}'
        )
        restored = OperationTimeline.from_json(legacy_export)
        self.assertEqual(restored.to_json(), legacy_export)
        self.assertEqual(next(restored.replay()).operation_path, "browser_dom")

    def test_appending_to_v1_upgrades_to_v4_without_inventing_legacy_failure_kind(self) -> None:
        legacy_export = (
            '{"events":[{"action":"click","call_kind":"action",'
            '"duration_ms":2,"operation_path":"browser_dom","sequence":1,'
            '"state":"transport_raised","step_kind":"action"}],'
            '"schema":"maccontrol.operation-timeline","version":1}'
        )
        restored = OperationTimeline.from_json(legacy_export)
        restored.record_computer_use_call(
            action="screenshot",
            duration_ms=3,
            state="transport_raised",
            failure_kind="timeout",
        )

        payload = json.loads(restored.to_json())
        self.assertEqual(payload["version"], 4)
        self.assertEqual(payload["legacy_v1_event_count"], 1)
        self.assertNotIn("failure_kind", payload["events"][0])
        self.assertEqual(payload["events"][1]["failure_kind"], "timeout")
        self.assertEqual(OperationTimeline.from_json(restored.to_json()).to_json(), restored.to_json())
        invalid_legacy_marker = json.loads(restored.to_json())
        invalid_legacy_marker["legacy_v1_event_count"] = 2
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(invalid_legacy_marker))

    def test_unmodified_v3_import_remains_byte_stable(self) -> None:
        v3_payload = {
            "schema": SCHEMA,
            "version": 3,
            "events": [{
                "sequence": 1,
                "operation_path": "computer_use_visual",
                "call_kind": "action",
                "step_kind": "action",
                "action": "screenshot",
                "duration_ms": 2,
                "state": "transport_returned",
                "result_classification": "no_delivery_evidence",
            }],
        }
        v3_json = json.dumps(v3_payload, sort_keys=True, separators=(",", ":"))
        self.assertEqual(OperationTimeline.from_json(v3_json).to_json(), v3_json)

    def test_v2_import_is_strict_and_round_trips_in_the_original_schema(self) -> None:
        v2_payload = {
            "schema": SCHEMA,
            "version": 2,
            "events": [
                {
                    "sequence": 1,
                    "operation_path": "browser_dom",
                    "call_kind": "action",
                    "step_kind": "action",
                    "action": "click",
                    "duration_ms": 2,
                    "state": "transport_returned",
                },
            ],
        }
        v2_json = json.dumps(v2_payload, sort_keys=True, separators=(",", ":"))
        self.assertEqual(OperationTimeline.from_json(v2_json).to_json(), v2_json)

        v2_with_legacy_prefix = {
            "schema": SCHEMA,
            "version": 2,
            "legacy_v1_event_count": 1,
            "events": [
                {
                    "sequence": 1,
                    "operation_path": "browser_dom",
                    "call_kind": "action",
                    "step_kind": "action",
                    "action": "click",
                    "duration_ms": 2,
                    "state": "transport_raised",
                },
                {
                    "sequence": 2,
                    "operation_path": "browser_dom",
                    "call_kind": "action",
                    "step_kind": "action",
                    "action": "fill_text",
                    "duration_ms": 3,
                    "state": "transport_raised",
                    "failure_kind": "timeout",
                },
            ],
        }
        legacy_v2_json = json.dumps(v2_with_legacy_prefix, sort_keys=True, separators=(",", ":"))
        self.assertEqual(OperationTimeline.from_json(legacy_v2_json).to_json(), legacy_v2_json)

        invalid_v2 = json.loads(v2_json)
        invalid_v2["events"][0]["result_classification"] = "tool_reported_error"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(invalid_v2))

    def test_visual_computer_use_events_have_fixed_path_and_action_enums(self) -> None:
        timeline = OperationTimeline()
        actions = (
            "screenshot", "zoom", "wait_region", "click", "double_click", "triple_click", "right_click", "middle_click",
            "drag", "move", "scroll", "type", "key",
        )
        for index, action in enumerate(actions):
            timeline.record_computer_use_call(
                action=action,
                duration_ms=index,
                state="transport_returned" if index % 2 == 0 else "transport_raised",
                failure_kind=None if index % 2 == 0 else "transport_error",
            )

        serialized = timeline.to_json()
        payload = json.loads(serialized)
        replayed = tuple(timeline.replay())
        self.assertEqual([event.operation_path for event in replayed], ["computer_use_visual"] * len(actions))
        self.assertEqual([event.action for event in replayed], list(actions))
        self.assertEqual([event.as_dict() for event in replayed], payload["events"])
        self.assertEqual(OperationTimeline.from_json(serialized).to_json(), serialized)

    def test_wait_region_round_trip_contains_only_the_fixed_action_enum(self) -> None:
        timeline = OperationTimeline()
        timeline.record_computer_use_call(
            action="wait_region",
            duration_ms=31,
            state="transport_returned",
        )

        serialized = timeline.to_json()
        payload = json.loads(serialized)
        event = payload["events"][0]
        self.assertEqual(event["operation_path"], "computer_use_visual")
        self.assertEqual(event["call_kind"], "action")
        self.assertEqual(event["step_kind"], "action")
        self.assertEqual(event["action"], "wait_region")
        self.assertEqual(event["duration_ms"], 31)
        self.assertEqual(event["state"], "transport_returned")
        self.assertEqual(set(event), {
            "sequence", "operation_path", "call_kind", "step_kind", "action", "duration_ms", "state",
        })
        self.assertEqual(OperationTimeline.from_json(serialized).to_json(), serialized)
        replayed = tuple(OperationTimeline.from_json(serialized).replay())
        self.assertEqual([item.as_dict() for item in replayed], payload["events"])

        for extra_field, sentinel in (
            ("region", {"x": 1, "y": 2, "width": 3, "height": 4}),
            ("expected_text", "OCR_TEXT_SENTINEL"),
            ("include_text_diff", True),
            ("screenshot_id", "SCREENSHOT_ID_SENTINEL"),
            ("recognized_text", "RECOGNIZED_TEXT_SENTINEL"),
            ("text_changed", True),
            ("fingerprint", "FINGERPRINT_SENTINEL"),
        ):
            malformed = json.loads(serialized)
            malformed["events"][0][extra_field] = sentinel
            with self.subTest(extra_field=extra_field), self.assertRaises(ValueError):
                OperationTimeline.from_json(json.dumps(malformed))

        for secret in (
            "OCR_TEXT_SENTINEL", "SCREENSHOT_ID_SENTINEL", "RECOGNIZED_TEXT_SENTINEL",
            "FINGERPRINT_SENTINEL", "include_text_diff", "expected_text", "screenshot_id",
        ):
            self.assertNotIn(secret, serialized)

    def test_operation_path_and_action_enums_are_strict_and_path_specific(self) -> None:
        timeline = OperationTimeline()
        with self.assertRaises(ValueError):
            timeline.record_computer_use_call(
                action="caller supplied action text",
                duration_ms=0,
                state="transport_returned",
            )
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="action",
                step_kind="action",
                action="screenshot",
                duration_ms=0,
                state="transport_returned",
            )

        payload = _valid_payload()
        payload["events"][0]["operation_path"] = "unknown_path"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["operation_path"] = "computer_use_visual"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(payload))

        with self.assertRaises(ValueError):
            timeline.record_native_mcp_call(
                tool_name="mac_secret_tool",
                duration_ms=0,
                state="transport_returned",
            )

    def test_browser_navigation_event_uses_only_the_fixed_navigate_enum(self) -> None:
        timeline = OperationTimeline()
        event = timeline.record_browser_call(
            call_kind="action",
            step_kind="navigate",
            action="navigate",
            duration_ms=1,
            state="transport_returned",
        )
        self.assertEqual(event.operation_path, "browser_dom")
        self.assertEqual(event.as_dict()["action"], "navigate")
        self.assertEqual(OperationTimeline.from_json(timeline.to_json()).to_json(), timeline.to_json())

        for call_kind, step_kind, action in (
            ("snapshot", "navigate", "navigate"),
            ("action", "navigate", "click"),
            ("action", "action", "navigate"),
        ):
            with self.subTest(call_kind=call_kind, step_kind=step_kind, action=action):
                with self.assertRaises(ValueError):
                    timeline.record_browser_call(
                        call_kind=call_kind,
                        step_kind=step_kind,
                        action=action,
                        duration_ms=1,
                        state="transport_returned",
                    )

    def test_wait_for_locator_records_only_snapshot_enum_without_payload(self) -> None:
        timeline = OperationTimeline()
        event = timeline.record_browser_call(
            call_kind="snapshot",
            step_kind="wait_for_locator",
            duration_ms=6,
            state="transport_returned",
        )
        self.assertEqual(event.operation_path, "browser_dom")
        self.assertIsNone(event.action)
        self.assertEqual(set(event.as_dict()), {
            "sequence", "operation_path", "call_kind", "step_kind", "duration_ms", "state",
        })
        self.assertEqual(OperationTimeline.from_json(timeline.to_json()).to_json(), timeline.to_json())

        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="action",
                step_kind="wait_for_locator",
                duration_ms=0,
                state="transport_returned",
            )
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="wait_for_locator",
                action="WAIT_LOCATOR_LABEL_SECRET",
                duration_ms=0,
                state="transport_returned",
            )

    def test_wait_for_snapshot_change_records_only_snapshot_transport_enum(self) -> None:
        timeline = OperationTimeline()
        event = timeline.record_browser_call(
            call_kind="snapshot",
            step_kind="wait_for_snapshot_change",
            duration_ms=7,
            state="transport_returned",
        )
        self.assertEqual(event.operation_path, "browser_dom")
        self.assertIsNone(event.action)
        exported = timeline.to_json()
        self.assertEqual(
            set(event.as_dict()),
            {"sequence", "operation_path", "call_kind", "step_kind", "duration_ms", "state"},
        )
        self.assertEqual(OperationTimeline.from_json(exported).to_json(), exported)

        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="action",
                step_kind="wait_for_snapshot_change",
                action="click",
                duration_ms=0,
                state="transport_returned",
            )

    def test_wait_for_file_selected_records_only_snapshot_transport_enum(self) -> None:
        timeline = OperationTimeline()
        event = timeline.record_browser_call(
            call_kind="snapshot",
            step_kind="wait_for_file_selected",
            duration_ms=9,
            state="transport_returned",
        )
        self.assertEqual(event.operation_path, "browser_dom")
        self.assertIsNone(event.action)
        exported = timeline.to_json()
        self.assertEqual(
            set(event.as_dict()),
            {"sequence", "operation_path", "call_kind", "step_kind", "duration_ms", "state"},
        )
        self.assertEqual(OperationTimeline.from_json(exported).to_json(), exported)

        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="action",
                step_kind="wait_for_file_selected",
                action="click",
                duration_ms=0,
                state="transport_returned",
            )
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="wait_for_file_selected",
                action="click",
                duration_ms=0,
                state="transport_returned",
            )

    def test_native_mcp_events_use_only_the_fixed_direct_tool_allowlist(self) -> None:
        timeline = OperationTimeline()
        for index, tool_name in enumerate(sorted(NATIVE_MCP_OPERATIONS)):
            timeline.record_native_mcp_call(
                tool_name=tool_name,
                duration_ms=index,
                state="transport_returned" if index % 2 == 0 else "transport_raised",
                failure_kind=None if index % 2 == 0 else "transport_error",
            )

        serialized = timeline.to_json()
        payload = json.loads(serialized)
        events = tuple(timeline.replay())
        self.assertEqual([event.operation_path for event in events], ["native_mcp"] * len(events))
        self.assertEqual([event.action for event in events], sorted(NATIVE_MCP_OPERATIONS))
        self.assertEqual(
            [(event.call_kind, event.step_kind) for event in events],
            [NATIVE_MCP_OPERATION_KINDS[name] for name in sorted(NATIVE_MCP_OPERATIONS)],
        )
        self.assertEqual([event.as_dict() for event in events], payload["events"])
        self.assertEqual(OperationTimeline.from_json(serialized).to_json(), serialized)

        invalid_path_payload = _valid_payload()
        invalid_path_payload["events"][0]["operation_path"] = "native_mcp"
        invalid_path_payload["events"][0]["action"] = "not_a_native_tool"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(invalid_path_payload))

        invalid_observation_kind = _valid_payload()
        invalid_observation_kind["events"][0]["operation_path"] = "native_mcp"
        invalid_observation_kind["events"][0]["action"] = "mac_find"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(invalid_observation_kind))

        invalid_input_kind = _valid_payload()
        invalid_input_kind["events"][0]["operation_path"] = "native_mcp"
        invalid_input_kind["events"][0]["action"] = "mac_ax_action"
        invalid_input_kind["events"][0]["call_kind"] = "snapshot"
        invalid_input_kind["events"][0]["step_kind"] = "readback"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(invalid_input_kind))

    def test_result_classification_schema_accepts_only_consistent_fixed_enums(self) -> None:
        timeline = OperationTimeline()
        event = timeline.record_native_mcp_call(
            tool_name="mac_ax_action",
            duration_ms=1,
            state="transport_returned",
            result_classification="tool_reported_error",
            tool_reported_delivery="delivered_false",
        )
        self.assertEqual(event.result_classification, "tool_reported_error")
        self.assertEqual(event.tool_reported_delivery, "delivered_false")
        serialized = timeline.to_json()
        self.assertEqual(OperationTimeline.from_json(serialized).to_json(), serialized)

        invalid_fields = (
            {"result_classification": "raw_error_message"},
            {"result_classification": "tool_reported_delivery"},
            {"result_classification": "no_delivery_evidence", "tool_reported_delivery": "delivered_false"},
            {"tool_reported_delivery": "delivered_false"},
            {"tool_reported_delivery": "true"},
        )
        for fields in invalid_fields:
            invalid = json.loads(serialized)
            invalid["events"][0].pop("result_classification", None)
            invalid["events"][0].pop("tool_reported_delivery", None)
            invalid["events"][0].update(fields)
            with self.subTest(fields=fields), self.assertRaises(ValueError):
                OperationTimeline.from_json(json.dumps(invalid))

        invalid_state = json.loads(serialized)
        invalid_state["events"][0]["state"] = "transport_raised"
        invalid_state["events"][0]["failure_kind"] = "transport_error"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(invalid_state))

        false_legacy_prefix = json.loads(serialized)
        false_legacy_prefix["legacy_v1_event_count"] = 1
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(false_legacy_prefix))

    def test_native_transport_forwards_exact_allowlisted_calls_and_redacts_payloads(self) -> None:
        timeline = OperationTimeline()
        response = {
            "isError": True,
            "result_body": "RESPONSE_BODY_SENTINEL",
            "image": "BASE64_IMAGE_SENTINEL",
        }
        calls: list[tuple[object, object, object]] = []

        def transport(name: str, arguments: object, *, timeout: object) -> object:
            calls.append((name, arguments, timeout))
            return response

        wrapped = NativeMCPTimelineTransport(transport, timeline)
        sentinel_arguments = {
            "app": "APP_IDENTIFIER_SENTINEL",
            "window_id": "WINDOW_ID_SENTINEL",
            "provider_call_id": "CALL_ID_SENTINEL",
            "tool_use_id": "TOOL_ID_SENTINEL",
            "url": "URL_SENTINEL",
            "origin": "ORIGIN_SENTINEL",
            "screenshot_id": "SCREENSHOT_ID_SENTINEL",
            "image": "IMAGE_BYTES_SENTINEL",
            "ocr": "OCR_SENTINEL",
            "text": "TEXT_SENTINEL",
            "x": "COORDINATE_X_SENTINEL",
            "y": "COORDINATE_Y_SENTINEL",
            "keys": ["KEY_SENTINEL"],
            "modifiers": ["MODIFIER_SENTINEL"],
            "password": "PASSWORD_SENTINEL",
            "chat": "CHAT_SENTINEL",
        }
        forwarded_arguments: list[dict[str, str]] = []
        forwarded_timeouts: list[float] = []
        for index, tool_name in enumerate(NATIVE_MCP_TOOL_ALLOWLIST):
            arguments = {**sentinel_arguments, "call_index": index}
            timeout = 17.25 + index / 100
            forwarded_arguments.append(arguments)
            forwarded_timeouts.append(timeout)
            result = wrapped(tool_name, arguments, timeout=timeout)
            self.assertIs(result, response)

        self.assertEqual(len(calls), len(NATIVE_MCP_TOOL_ALLOWLIST))
        for index, (name, arguments, timeout) in enumerate(calls):
            self.assertIs(name, NATIVE_MCP_TOOL_ALLOWLIST[index])
            self.assertIs(arguments, forwarded_arguments[index])
            self.assertIs(timeout, forwarded_timeouts[index])

        events = tuple(timeline.replay())
        self.assertEqual([event.action for event in events], list(NATIVE_MCP_TOOL_ALLOWLIST))
        self.assertTrue(all(event.operation_path == "native_mcp" for event in events))
        self.assertTrue(all(event.state == "transport_returned" for event in events))
        self.assertTrue(all(event.failure_kind is None for event in events))
        exported = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in events], sort_keys=True)
        for secret in (
            "APP_IDENTIFIER_SENTINEL", "WINDOW_ID_SENTINEL", "CALL_ID_SENTINEL",
            "TOOL_ID_SENTINEL", "URL_SENTINEL", "ORIGIN_SENTINEL", "SCREENSHOT_ID_SENTINEL",
            "IMAGE_BYTES_SENTINEL", "BASE64_IMAGE_SENTINEL", "OCR_SENTINEL", "TEXT_SENTINEL",
            "COORDINATE_X_SENTINEL", "COORDINATE_Y_SENTINEL", "KEY_SENTINEL",
            "MODIFIER_SENTINEL", "PASSWORD_SENTINEL", "CHAT_SENTINEL", "RESPONSE_BODY_SENTINEL",
        ):
            self.assertNotIn(secret, exported)
            self.assertNotIn(secret, replayed)
        self.assertNotIn("delivered", exported)
        self.assertNotIn("verified", exported)

    def test_sync_markup_capture_is_default_off_without_inspecting_screenshot_data(self) -> None:
        timeline = OperationTimeline()
        argument_reads: list[str] = []
        result_reads: list[str] = []

        class GuardedMapping(Mapping[str, object]):
            def __init__(self, values: dict[str, object], reads: list[str], forbidden: set[str]) -> None:
                self.values = values
                self.reads = reads
                self.forbidden = forbidden

            def __getitem__(self, key: str) -> object:
                self.reads.append(key)
                if key in self.forbidden:
                    raise AssertionError(f"unexpected read of {key}")
                return self.values[key]

            def __iter__(self) -> Iterator[str]:
                return iter(self.values)

            def __len__(self) -> int:
                return len(self.values)

        arguments = GuardedMapping(
            {"redactions": [{"x": 0.1, "y": 0.1, "width": 0.2, "height": 0.2}]},
            argument_reads,
            {"redactions"},
        )
        image_block = GuardedMapping(
            {"type": "image", "mimeType": "image/png", "data": "RAW_IMAGE_SENTINEL"},
            result_reads,
            {"mimeType", "data"},
        )
        response = GuardedMapping(
            {
                "isError": False,
                "structuredContent": {"delivered": True},
                "content": [image_block],
            },
            result_reads,
            {"content"},
        )
        calls: list[tuple[object, object]] = []

        def transport(name: str, args: object, *, timeout: float) -> object:
            calls.append((name, args))
            return response

        wrapped = NativeMCPTimelineTransport(transport, timeline)
        actual = wrapped("mac_screenshot_markup", arguments, timeout=3.0)

        self.assertIs(actual, response)
        self.assertEqual(calls, [("mac_screenshot_markup", arguments)])
        self.assertEqual(argument_reads, [])
        self.assertEqual(result_reads, ["isError", "structuredContent"])
        self.assertEqual(timeline.frames, ())
        self.assertEqual(len(timeline), 1)

        error_response = GuardedMapping(
            {"isError": True, "content": [image_block]},
            result_reads,
            set(),
        )

        def error_transport(name: str, args: object, *, timeout: float) -> object:
            return error_response

        error_wrapper = NativeMCPTimelineTransport(error_transport, timeline)
        self.assertIs(error_wrapper("mac_screenshot_markup", arguments, timeout=3.0), error_response)
        self.assertEqual(
            result_reads,
            ["isError", "structuredContent", "isError", "content", "type"],
        )
        self.assertEqual(timeline.frames, ())

    def test_sync_opt_in_markup_capture_masks_and_attaches_to_the_recorded_event(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="snapshot", step_kind="readback", duration_ms=0, state="transport_returned"
        )
        source_png = _markup_png()
        response = _markup_response(source_png)
        arguments = {
            "redactions": [{"x": 0.21, "y": 0.26, "width": 0.30, "height": 0.50}],
            "ocr": True,
            "text": "MARKUP_ARGUMENT_TEXT_SENTINEL",
        }

        def transport(name: str, args: object, *, timeout: float) -> object:
            self.assertEqual(name, "mac_screenshot_markup")
            self.assertIs(args, arguments)
            self.assertEqual(timeout, 3.0)
            return response

        wrapped = NativeMCPTimelineTransport(
            transport, timeline, capture_redacted_markup_images=True
        )
        original_record = wrapped._record

        def record_and_interleave(*args: object, **kwargs: object) -> int | None:
            sequence = original_record(*args, **kwargs)
            timeline.record_browser_call(
                call_kind="snapshot", step_kind="locate", duration_ms=0, state="transport_returned"
            )
            return sequence

        with patch.object(wrapped, "_record", side_effect=record_and_interleave):
            actual = wrapped("mac_screenshot_markup", arguments, timeout=3.0)

        self.assertIs(actual, response)
        self.assertEqual([event.sequence for event in timeline.replay()], [1, 2, 3])
        self.assertEqual(len(timeline.frames), 1)
        frame = timeline.frames[0]
        self.assertEqual(frame.event_sequence, 2)
        self.assertEqual(frame.mask_rectangles, ((1, 1, 2, 3),))
        self.assertNotEqual(frame.png_bytes, source_png)
        self.assertEqual(_test_png_chunk_types(frame.png_bytes), (b"IHDR", b"IDAT", b"IEND"))
        width, height, pixels = _decode_png_rgba(frame.png_bytes)
        self.assertEqual((width, height), (5, 4))
        for y in range(height):
            for x in range(width):
                offset = (y * width + x) * 4
                expected = b"\x00\x00\x00\xff" if 1 <= x < 3 and 1 <= y < 4 else bytes((31, 67, 101, 255))
                self.assertEqual(pixels[offset:offset + 4], expected)
        exported = timeline.to_json()
        for secret in (
            "MARKUP_OCR_SENTINEL", "MARKUP_CANDIDATE_SENTINEL", "MARKUP_RESPONSE_TEXT_SENTINEL",
            "MARKUP_ARGUMENT_TEXT_SENTINEL",
        ):
            self.assertNotIn(secret, exported)
        self.assertNotIn("0.21", exported)
        self.assertNotIn("0.26", exported)

    def test_sync_success_without_is_error_keeps_delivery_and_frame(self) -> None:
        # The Helper leaves isError out of a successful result.
        markup = {key: value for key, value in _markup_response(_markup_png()).items() if key != "isError"}
        responses = {"mac_ax_action": {"structuredContent": {"delivered": True}}, "mac_screenshot_markup": markup}
        timeline = OperationTimeline()
        wrapped = NativeMCPTimelineTransport(
            lambda name, _arguments, *, timeout: responses[name], timeline,
            capture_redacted_markup_images=True)
        wrapped("mac_ax_action", {}, timeout=1.0)
        wrapped("mac_screenshot_markup",
                {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]}, timeout=1.0)

        exported = json.loads(timeline.to_json())
        self.assertEqual(exported["events"][0]["result_classification"], "tool_reported_delivery")
        self.assertEqual(exported["events"][0]["tool_reported_delivery"], "delivered_true")
        self.assertEqual([frame["event_sequence"] for frame in exported["frames"]], [2])

    def test_sync_opt_in_markup_capture_fails_closed_for_invalid_masks_blocks_and_errors(self) -> None:
        png = _markup_png()
        valid_image = {
            "type": "image", "mimeType": "image/png", "data": base64.b64encode(png).decode("ascii")
        }
        cases = (
            ("missing-redactions", {}, _markup_response(png)),
            ("empty-redactions", {"redactions": []}, _markup_response(png)),
            ("malformed-redactions", {"redactions": [{"x": True, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png)),
            ("wrong-image-type", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, content=[{**valid_image, "type": "resource"}])),
            ("wrong-image-mime", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, content=[{**valid_image, "mimeType": "image/jpeg"}])),
            ("invalid-image-base64", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, content=[{**valid_image, "data": "not canonical base64!"}])),
            ("multiple-images", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, content=[valid_image, valid_image])),
            ("tool-error", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, is_error=True)),
            ("ambiguous-result", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             {**_markup_response(png), "isError": "false"}),
            ("dimension-mismatch", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, width=4, height=4)),
            ("boolean-dimensions", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             {**_markup_response(png), "structuredContent": {"width": True, "height": 4}}),
        )
        for name, arguments, response in cases:
            with self.subTest(name=name):
                timeline = OperationTimeline()

                def transport(tool_name: str, args: object, *, timeout: float) -> object:
                    return response

                wrapped = NativeMCPTimelineTransport(
                    transport, timeline, capture_redacted_markup_images=True
                )
                actual = wrapped("mac_screenshot_markup", arguments, timeout=1.0)
                self.assertIs(actual, response)
                self.assertEqual(len(timeline), 1)
                self.assertEqual(timeline.frames, ())

    def test_sync_opt_in_markup_capture_record_and_attach_failures_are_best_effort(self) -> None:
        response = _markup_response()
        arguments = {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]}

        def transport(name: str, args: object, *, timeout: float) -> object:
            return response

        record_timeline = OperationTimeline()
        record_wrapper = NativeMCPTimelineTransport(
            transport, record_timeline, capture_redacted_markup_images=True
        )
        with patch.object(OperationTimeline, "record_native_mcp_call", side_effect=RuntimeError("record")), \
                patch.object(OperationTimeline, "attach_redacted_mcp_image_block") as attach:
            self.assertIs(record_wrapper("mac_screenshot_markup", arguments, timeout=1.0), response)
        attach.assert_not_called()
        self.assertEqual(len(record_timeline), 0)

        attach_timeline = OperationTimeline()
        attach_wrapper = NativeMCPTimelineTransport(
            transport, attach_timeline, capture_redacted_markup_images=True
        )
        with patch.object(
            OperationTimeline,
            "attach_redacted_mcp_image_block",
            side_effect=RuntimeError("attach"),
        ):
            self.assertIs(attach_wrapper("mac_screenshot_markup", arguments, timeout=1.0), response)
        self.assertEqual(len(attach_timeline), 1)
        self.assertEqual(attach_timeline.frames, ())

        raised = TimeoutError("SYNC_MARKUP_TRANSPORT_TIMEOUT_SENTINEL")

        def raising_transport(name: str, args: object, *, timeout: float) -> object:
            raise raised

        raise_timeline = OperationTimeline()
        raising_wrapper = NativeMCPTimelineTransport(
            raising_transport, raise_timeline, capture_redacted_markup_images=True
        )
        with patch.object(OperationTimeline, "attach_redacted_mcp_image_block") as attach:
            with self.assertRaises(TimeoutError) as caught:
                raising_wrapper("mac_screenshot_markup", arguments, timeout=1.0)
        self.assertIs(caught.exception, raised)
        attach.assert_not_called()
        self.assertEqual(raise_timeline.frames, ())

    def test_sync_tool_result_classification_is_bounded_and_privacy_safe(self) -> None:
        error_text = json.dumps({
            "error": {
                "code": "ERROR_CODE_SENTINEL",
                "message": "ERROR_MESSAGE_SENTINEL",
                "delivered": False,
            },
        })
        duplicate_error_text = '{"error":{"delivered":true,"delivered":false}}'
        oversized_error_text = json.dumps({
            "error": {"message": "OVERSIZED_ERROR_TEXT_SENTINEL" * 300, "delivered": True},
        })
        responses = [
            {
                "isError": True,
                "structuredContent": {"delivered": True},
                "content": [{"type": "text", "text": error_text}],
                "body": "ERROR_BODY_SENTINEL",
                "image": "ERROR_IMAGE_SENTINEL",
            },
            {
                "isError": False,
                "structuredContent": {"delivered": True, "private": "STRUCTURED_PRIVATE_SENTINEL"},
                "content": [{"type": "image", "data": "SUCCESS_IMAGE_SENTINEL"}],
            },
            {"isError": False, "structuredContent": {"delivered": "unknown"}},
            {"isError": False, "body": "NO_DELIVERY_EVIDENCE_SENTINEL"},
            {"isError": "true", "structuredContent": {"delivered": False}},
            {"isError": True, "content": [{"type": "text", "text": duplicate_error_text}]},
            {"isError": True, "content": [{"type": "text", "text": oversized_error_text}]},
            {
                "isError": True,
                "content": [
                    {"type": "text", "text": error_text},
                    {"type": "text", "text": error_text},
                ],
            },
        ]
        timeline = OperationTimeline()
        calls: list[tuple[object, object, object]] = []
        index = 0

        def transport(name: str, arguments: object, *, timeout: object) -> object:
            nonlocal index
            calls.append((name, arguments, timeout))
            response = responses[index]
            index += 1
            return response

        wrapped = NativeMCPTimelineTransport(transport, timeline)
        args = {"app": "CLASSIFICATION_APP_SENTINEL", "text": "CLASSIFICATION_INPUT_SENTINEL"}
        for response in responses:
            actual = wrapped("mac_ax_action", args, timeout=7.5)
            self.assertIs(actual, response)

        events = tuple(timeline.replay())
        self.assertEqual(len(calls), len(responses))
        self.assertEqual(
            [event.result_classification for event in events],
            [
                "tool_reported_error", "tool_reported_delivery", "tool_reported_delivery",
                "no_delivery_evidence", "no_delivery_evidence", "tool_reported_error",
                "tool_reported_error", "tool_reported_error",
            ],
        )
        self.assertEqual(
            [event.tool_reported_delivery for event in events],
            ["delivered_false", "delivered_true", "delivered_unknown", None, None, None, None, None],
        )
        self.assertTrue(all(event.state == "transport_returned" for event in events))
        self.assertTrue(all(event.failure_kind is None for event in events))
        exported = timeline.to_json()
        rendered = timeline.to_html()
        for safe_value in (
            "tool_reported_error", "tool_reported_delivery", "no_delivery_evidence",
            "delivered_false", "delivered_true", "Tool-reported result", "Tool-reported delivery",
        ):
            self.assertIn(safe_value, exported if safe_value.startswith(("tool_", "no_", "delivered_")) else rendered)
        for secret in (
            "ERROR_CODE_SENTINEL", "ERROR_MESSAGE_SENTINEL", "ERROR_BODY_SENTINEL",
            "ERROR_IMAGE_SENTINEL", "STRUCTURED_PRIVATE_SENTINEL", "SUCCESS_IMAGE_SENTINEL",
            "NO_DELIVERY_EVIDENCE_SENTINEL", "OVERSIZED_ERROR_TEXT_SENTINEL",
            "CLASSIFICATION_APP_SENTINEL", "CLASSIFICATION_INPUT_SENTINEL",
        ):
            self.assertNotIn(secret, exported)
            self.assertNotIn(secret, rendered)
        self.assertEqual(OperationTimeline.from_json(exported).to_json(), exported)

    def test_native_transport_passes_unknown_tools_without_recording(self) -> None:
        timeline = OperationTimeline()
        arguments = {"text": "UNKNOWN_TOOL_SECRET"}
        result = {"response": "UNKNOWN_RESULT_SECRET"}
        calls: list[tuple[object, object, object]] = []

        def transport(name: object, args: object, *, timeout: object) -> object:
            calls.append((name, args, timeout))
            return result

        wrapped = NativeMCPTimelineTransport(transport, timeline)
        tool_name = "mac_unknown_tool"
        timeout = 23.75
        actual = wrapped(tool_name, arguments, timeout=timeout)
        self.assertIs(actual, result)
        self.assertEqual(len(calls), 1)
        self.assertIs(calls[0][0], tool_name)
        self.assertIs(calls[0][1], arguments)
        self.assertEqual(calls[0][2], timeout)
        self.assertEqual(len(timeline), 0)

    def test_direct_computer_use_records_only_allowlisted_action_and_redacts_payloads(self) -> None:
        for action in ("screenshot", "wait_region", "click"):
            with self.subTest(action=action):
                timeline = OperationTimeline()
                result = {"isError": True, "body": "COMPUTER_RESULT_BODY_SENTINEL"}
                calls: list[tuple[object, object, object]] = []

                def transport(name: str, arguments: object, *, timeout: object) -> object:
                    calls.append((name, arguments, timeout))
                    return result

                arguments = {
                    "action": action,
                    "region": "ROI_SENTINEL",
                    "expected_text": "EXPECTED_TEXT_SENTINEL",
                    "include_text_diff": True,
                    "text_changed": True,
                    "screenshot_id": "SCREENSHOT_ID_SENTINEL",
                    "ocr": "OCR_TEXT_SENTINEL",
                    "app": "APP_IDENTIFIER_SENTINEL",
                }
                timeout = 6.75
                wrapped = NativeMCPTimelineTransport(transport, timeline)

                actual = wrapped("mac_computer_use", arguments, timeout=timeout)

                self.assertIs(actual, result)
                self.assertEqual(len(calls), 1)
                self.assertEqual(calls[0][0], "mac_computer_use")
                self.assertIs(calls[0][1], arguments)
                self.assertIs(calls[0][2], timeout)
                event = next(timeline.replay())
                self.assertEqual(event.operation_path, "computer_use_visual")
                self.assertEqual(event.call_kind, "action")
                self.assertEqual(event.step_kind, "action")
                self.assertEqual(event.action, action)
                self.assertEqual(event.state, "transport_returned")
                self.assertIsNone(event.failure_kind)
                self.assertEqual(set(event.as_dict()), {
                    "sequence", "operation_path", "call_kind", "step_kind", "action", "duration_ms", "state",
                    "result_classification",
                })
                self.assertEqual(event.result_classification, "tool_reported_error")
                exported = timeline.to_json()
                self.assertEqual(OperationTimeline.from_json(exported).to_json(), exported)
                for secret in (
                    "COMPUTER_RESULT_BODY_SENTINEL", "ROI_SENTINEL", "EXPECTED_TEXT_SENTINEL",
                    "SCREENSHOT_ID_SENTINEL", "OCR_TEXT_SENTINEL", "APP_IDENTIFIER_SENTINEL",
                    "include_text_diff", "text_changed",
                ):
                    self.assertNotIn(secret, exported)

    def test_direct_computer_use_unknown_or_malformed_action_passes_through_unrecorded(self) -> None:
        invalid_arguments = (
            None,
            {},
            {"action": "unknown_action"},
            {"action": "wait_region "},
            {"action": None},
            {"action": True},
            {"action": ["wait_region"]},
        )
        for index, arguments in enumerate(invalid_arguments):
            with self.subTest(index=index):
                timeline = OperationTimeline()
                result = {"body": f"UNKNOWN_RESULT_{index}"}
                calls: list[tuple[object, object, object]] = []

                def transport(name: object, args: object, *, timeout: object) -> object:
                    calls.append((name, args, timeout))
                    return result

                timeout = 3.5
                wrapped = NativeMCPTimelineTransport(transport, timeline)
                actual = wrapped("mac_computer_use", arguments, timeout=timeout)

                self.assertIs(actual, result)
                self.assertEqual(len(calls), 1)
                self.assertEqual(calls[0][0], "mac_computer_use")
                self.assertIs(calls[0][1], arguments)
                self.assertIs(calls[0][2], timeout)
                self.assertEqual(len(timeline), 0)

    def test_cancelled_action_lookup_propagates_without_dispatch_or_recording(self) -> None:
        timeline = OperationTimeline()
        cancellation = asyncio.CancelledError("ACTION_LOOKUP_CANCELLED_SENTINEL")
        arguments = _ActionLookupCancelledMapping(cancellation)
        calls: list[int] = []

        def transport(name: str, args: object, *, timeout: float) -> object:
            calls.append(1)
            return {}

        wrapped = NativeMCPTimelineTransport(transport, timeline)
        with self.assertRaises(asyncio.CancelledError) as caught:
            wrapped("mac_computer_use", arguments, timeout=1.0)

        self.assertIs(caught.exception, cancellation)
        self.assertEqual(calls, [])
        self.assertEqual(len(timeline), 0)

    def test_direct_computer_use_transport_error_preserves_exception_and_recorder_is_best_effort(self) -> None:
        timeline = OperationTimeline()
        raised = TimeoutError("COMPUTER_TRANSPORT_ERROR_SENTINEL")
        calls: list[int] = []

        def raising_transport(name: str, arguments: object, *, timeout: float) -> object:
            calls.append(1)
            raise raised

        wrapped = NativeMCPTimelineTransport(raising_transport, timeline)
        with self.assertRaises(TimeoutError) as caught:
            wrapped(
                "mac_computer_use",
                {"action": "wait_region", "expected_text": "PRIVATE_EXPECTED_TEXT"},
                timeout=2.0,
            )
        self.assertIs(caught.exception, raised)
        self.assertEqual(calls, [1])
        event = next(timeline.replay())
        self.assertEqual(event.operation_path, "computer_use_visual")
        self.assertEqual(event.action, "wait_region")
        self.assertEqual(event.state, "transport_raised")
        self.assertEqual(event.failure_kind, "timeout")
        exported = timeline.to_json()
        self.assertNotIn("COMPUTER_TRANSPORT_ERROR_SENTINEL", exported)
        self.assertNotIn("TimeoutError", exported)
        self.assertNotIn("PRIVATE_EXPECTED_TEXT", exported)

        recorder_failure_timeline = OperationTimeline()
        response = {"body": "RECORDER_FAILURE_RESULT_SENTINEL"}
        returning_calls: list[int] = []

        def returning_transport(name: str, arguments: object, *, timeout: float) -> object:
            returning_calls.append(1)
            return response

        recorder_failure_wrapper = NativeMCPTimelineTransport(
            returning_transport,
            recorder_failure_timeline,
        )
        with patch.object(
            OperationTimeline,
            "record_computer_use_call",
            side_effect=RuntimeError("COMPUTER_RECORDER_FAILURE_SENTINEL"),
        ):
            self.assertIs(
                recorder_failure_wrapper("mac_computer_use", {"action": "wait_region"}, timeout=1.0),
                response,
            )
        self.assertEqual(returning_calls, [1])
        self.assertEqual(len(recorder_failure_timeline), 0)

    def test_native_transport_preserves_exception_identity_and_records_only_state(self) -> None:
        timeline = OperationTimeline()
        raised = TimeoutError("RAW_TRANSPORT_EXCEPTION_SENTINEL")
        calls: list[tuple[object, object, object]] = []

        def transport(name: object, args: object, *, timeout: object) -> object:
            calls.append((name, args, timeout))
            raise raised

        wrapped = NativeMCPTimelineTransport(transport, timeline)
        with self.assertRaises(TimeoutError) as caught:
            wrapped("mac_ax_action", {"action": "RAW_ACTION_SECRET"}, timeout=8.5)
        self.assertIs(caught.exception, raised)
        self.assertEqual(len(calls), 1)
        event = next(timeline.replay())
        self.assertEqual(event.operation_path, "native_mcp")
        self.assertEqual(event.action, "mac_ax_action")
        self.assertEqual(event.state, "transport_raised")
        self.assertEqual(event.failure_kind, "timeout")
        exported = timeline.to_json()
        replayed = json.dumps(event.as_dict(), sort_keys=True)
        for secret in ("RAW_TRANSPORT_EXCEPTION_SENTINEL", "RAW_ACTION_SECRET"):
            self.assertNotIn(secret, exported)
            self.assertNotIn(secret, replayed)

    def test_native_transport_maps_timeout_error_and_interruption_without_raw_details(self) -> None:
        error_cases = (
            (TimeoutError("TIMEOUT_MESSAGE_SENTINEL"), "timeout"),
            (RuntimeError("ORDINARY_MESSAGE_SENTINEL"), "transport_error"),
            (KeyboardInterrupt("INTERRUPTION_MESSAGE_SENTINEL"), "interrupted"),
        )
        for raised, expected_kind in error_cases:
            with self.subTest(expected_kind=expected_kind):
                timeline = OperationTimeline()

                def transport(name: str, arguments: object, *, timeout: float) -> object:
                    raise raised

                wrapped = NativeMCPTimelineTransport(transport, timeline)
                with self.assertRaises(type(raised)) as caught:
                    wrapped("mac_key", {"key": "PRIVATE_KEY_SENTINEL"}, timeout=2.0)
                self.assertIs(caught.exception, raised)
                event = next(timeline.replay())
                self.assertEqual(event.state, "transport_raised")
                self.assertEqual(event.failure_kind, expected_kind)
                serialized = timeline.to_json()
                for secret in (
                    type(raised).__name__,
                    str(raised),
                    "TIMEOUT_MESSAGE_SENTINEL",
                    "ORDINARY_MESSAGE_SENTINEL",
                    "INTERRUPTION_MESSAGE_SENTINEL",
                    "PRIVATE_KEY_SENTINEL",
                ):
                    self.assertNotIn(secret, serialized)

    def test_failure_kind_is_strictly_bound_to_raised_transports(self) -> None:
        timeline = OperationTimeline()
        for failure_kind in ("timeout", "transport_error", "interrupted"):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="readback",
                duration_ms=0,
                state="transport_raised",
                failure_kind=failure_kind,
            )
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="readback",
                duration_ms=0,
                state="transport_returned",
                failure_kind="timeout",
            )
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="readback",
                duration_ms=0,
                state="transport_raised",
                failure_kind="RAW_EXCEPTION_CLASS_SENTINEL",
            )

        payload = _valid_payload()
        payload["events"][0]["failure_kind"] = "timeout"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["state"] = "transport_raised"
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(payload))

    def test_native_transport_recorder_failures_and_full_timeline_are_best_effort(self) -> None:
        full_timeline = OperationTimeline()
        for _ in range(MAX_EVENTS):
            full_timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        response = {"body": "FULL_RECORDER_RESPONSE_SENTINEL"}
        calls: list[int] = []

        def transport(name: str, arguments: object, *, timeout: object) -> object:
            calls.append(1)
            return response

        wrapped = NativeMCPTimelineTransport(transport, full_timeline)
        self.assertIs(wrapped("mac_find", {"text": "NOT_STORED"}, timeout=4.0), response)
        self.assertEqual(len(calls), 1)
        self.assertEqual(len(full_timeline), MAX_EVENTS)

        recorder_failure_timeline = OperationTimeline()
        recorder_failure_response = {"body": "RECORDER_FAILURE_RESPONSE_SENTINEL"}

        def recorder_failure_transport(name: str, arguments: object, *, timeout: object) -> object:
            calls.append(1)
            return recorder_failure_response

        recorder_failure_wrapper = NativeMCPTimelineTransport(
            recorder_failure_transport,
            recorder_failure_timeline,
        )
        with patch.object(
            OperationTimeline,
            "record_native_mcp_call",
            side_effect=RuntimeError("RECORDER_FAILURE_SENTINEL"),
        ):
            self.assertIs(
                recorder_failure_wrapper("mac_find", {"text": "NOT_STORED"}, timeout=3.0),
                recorder_failure_response,
            )
        self.assertEqual(len(calls), 2)
        self.assertEqual(len(recorder_failure_timeline), 0)

        timeline = OperationTimeline()
        raw_error = RuntimeError("TRANSPORT_ERROR_IDENTITY_SENTINEL")

        def raising_transport(name: str, arguments: object, *, timeout: object) -> object:
            calls.append(1)
            raise raw_error

        wrapped = NativeMCPTimelineTransport(raising_transport, timeline)
        with patch.object(
            OperationTimeline,
            "record_native_mcp_call",
            side_effect=RuntimeError("RECORDER_FAILURE_SENTINEL"),
        ):
            with self.assertRaises(RuntimeError) as caught:
                wrapped("mac_key", {"key": "RAW_KEY_SENTINEL"}, timeout=2.0)
        self.assertIs(caught.exception, raw_error)
        self.assertEqual(len(calls), 3)
        self.assertEqual(len(timeline), 0)

    def test_export_is_deterministic_versioned_and_replay_is_read_only(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="snapshot",
            step_kind="readback",
            duration_ms=7,
            state="transport_returned",
        )
        timeline.record_browser_call(
            call_kind="action",
            step_kind="action",
            action="click",
            duration_ms=9,
            state="transport_raised",
            failure_kind="timeout",
        )

        exported = timeline.to_json()
        payload = json.loads(exported)
        self.assertEqual(payload["schema"], SCHEMA)
        self.assertEqual(payload["version"], SCHEMA_VERSION)
        self.assertEqual(exported, timeline.to_json())
        self.assertLessEqual(len(exported.encode("utf-8")), MAX_JSON_BYTES)
        self.assertEqual([event.sequence for event in timeline.replay()], [1, 2])
        self.assertEqual([event.state for event in timeline.replay()], [
            "transport_returned", "transport_raised",
        ])
        self.assertEqual(
            inspect.signature(OperationTimeline.replay).parameters.keys(),
            {"self"},
        )

        dispatch_calls: list[object] = []
        restored = OperationTimeline.from_json(exported)
        replayed = tuple(restored.replay())
        self.assertEqual([event.as_dict() for event in replayed], payload["events"])
        self.assertEqual(dispatch_calls, [])

    def test_export_and_replay_only_contain_allowlisted_metadata(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="action",
            step_kind="action",
            action="fill_text",
            duration_ms=1,
            state="transport_returned",
        )

        serialized = timeline.to_json()
        replayed = json.dumps([event.as_dict() for event in timeline.replay()], sort_keys=True)
        for sentinel in (
            "WORKFLOW_SECRET", "STEP_SECRET", "LOCATOR_SECRET", "ROLE_SECRET",
            "INPUT_SECRET", "EXPECTED_SECRET", "BODY_SECRET", "URL_SECRET",
            "ORIGIN_SECRET", "TAB_SECRET", "REF_SECRET", "SCREENSHOT_SECRET",
            "IMAGE_SECRET", "OCR_SECRET", "ERROR_SECRET", "PASSWORD_SECRET",
            "CHAT_SECRET",
        ):
            self.assertNotIn(sentinel, serialized)
            self.assertNotIn(sentinel, replayed)
        self.assertNotIn("delivered", serialized)
        self.assertNotIn("verified", serialized)

    def test_replay_has_no_browser_transport_or_input_dependency(self) -> None:
        source = Path(__file__).resolve().parents[1] / "clients" / "maccontrol_operation_timeline.py"
        tree = ast.parse(source.read_text(encoding="utf-8"))
        imported_roots: set[str] = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                imported_roots.update(alias.name.split(".", 1)[0] for alias in node.names)
            elif isinstance(node, ast.ImportFrom) and node.module:
                imported_roots.add(node.module.split(".", 1)[0])
        self.assertTrue(
            imported_roots <= {
                "__future__", "base64", "binascii", "html", "json", "struct", "zlib",
                "collections", "dataclasses", "types", "typing",
            }
        )

    def test_import_rejects_invalid_envelopes_events_and_duplicate_keys(self) -> None:
        malformed_payloads = []

        payload = _valid_payload()
        payload["unrecognized"] = "IMPORT_SENTINEL"
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["version"] = True
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["state"] = "raw exception text"
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["locator_label"] = "LOCATOR_SECRET"
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["verified"] = True
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["sequence"] = True
        malformed_payloads.append(json.dumps(payload))

        payload = _valid_payload()
        payload["events"][0]["action"] = "caller supplied action text"
        malformed_payloads.append(json.dumps(payload))

        malformed_payloads.extend((
            '{"schema":"maccontrol.operation-timeline","schema":"IMPORT_SENTINEL",'
            '"version":1,"events":[]}',
            '{"schema":"maccontrol.operation-timeline","version":1,"events":[],"extra":NaN}',
        ))

        for serialized in malformed_payloads:
            with self.subTest(serialized=serialized[:80]):
                with self.assertRaises(ValueError):
                    OperationTimeline.from_json(serialized)

    def test_import_rejects_byte_and_event_count_overflow(self) -> None:
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(b" " * (MAX_JSON_BYTES + 1))

        payload = _valid_payload()
        event = payload["events"][0]
        payload["events"] = [
            {**event, "sequence": sequence}
            for sequence in range(1, MAX_EVENTS + 2)
        ]
        with self.assertRaises(ValueError):
            OperationTimeline.from_json(json.dumps(payload))

    def test_recording_rejects_unbounded_or_non_enum_values_and_clear_is_local(self) -> None:
        timeline = OperationTimeline()
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="browser_dom",
                step_kind="action",
                action="click",
                duration_ms=0,
                state="transport_returned",
            )
        with self.assertRaises(ValueError):
            timeline.record_browser_call(
                call_kind="action",
                step_kind="action",
                action="type text",
                duration_ms=0,
                state="transport_returned",
            )

        for _ in range(MAX_EVENTS):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        with self.assertRaises(OverflowError):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        timeline.clear()
        self.assertEqual(len(timeline), 0)


class RedactedTimelineFrameTests(unittest.TestCase):
    @staticmethod
    def _timeline_with_events(count: int = 1) -> OperationTimeline:
        timeline = OperationTimeline()
        for _ in range(count):
            timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="readback",
                duration_ms=0,
                state="transport_returned",
            )
        return timeline

    def test_public_frame_constructor_and_serializer_reject_unmasked_png(self) -> None:
        masks = ((0, 0, 1, 1),)
        unmasked_png = _encode_png_rgba(1, 1, b"\x11\x22\x33\xff")
        with self.assertRaisesRegex(ValueError, "not fully masked"):
            TimelineFrame(1, 1, 1, masks, unmasked_png)
        with self.assertRaisesRegex(ValueError, "event sequence"):
            TimelineFrame(MAX_EVENTS + 1, 1, 1, masks, _encode_png_rgba(1, 1, b"\x00\x00\x00\xff"))

        valid_frame = TimelineFrame(1, 1, 1, masks, _encode_png_rgba(1, 1, b"\x00\x00\x00\xff"))
        object.__setattr__(valid_frame, "png_bytes", unmasked_png)
        with self.assertRaisesRegex(ValueError, "not fully masked"):
            valid_frame.as_dict()

    def test_explicit_masks_change_only_the_rectangle_before_png_encoding(self) -> None:
        width, height = 4, 3
        source = bytes(channel for index in range(width * height) for channel in (
            index, index + 1, index + 2, index + 3,
        ))
        rectangle = (1, 1, 2, 1)
        masked = _apply_opaque_masks(source, width, height, (rectangle,))

        for pixel in range(width * height):
            start = pixel * 4
            x, y = pixel % width, pixel // width
            if 1 <= x < 3 and y == 1:
                self.assertEqual(masked[start:start + 4], b"\x00\x00\x00\xff")
            else:
                self.assertEqual(masked[start:start + 4], source[start:start + 4])

        timeline = self._timeline_with_events()
        frame = timeline.attach_redacted_frame(
            1,
            width=width,
            height=height,
            rgba_pixels=source,
            mask_rectangles=(rectangle,),
        )
        self.assertEqual(_decode_png_rgba(frame.png_bytes), (width, height, masked))

    def test_caller_png_ingestion_decodes_rgb_rgba_filters_and_split_idat(self) -> None:
        width, height = 4, 5
        masks = ((1, 1, 1, 2),)
        filter_types = (0, 1, 2, 3, 4)
        for color_type, channels in ((2, 3), (6, 4)):
            source_pixels = bytes(
                (index * 31 + color_type * 7) & 0xFF
                for index in range(width * height * channels)
            )
            source_png = _source_png(
                width,
                height,
                color_type=color_type,
                pixels=source_pixels,
                filter_types=filter_types,
                idat_split=7,
            )
            if color_type == 2:
                rgba_pixels = b"".join(
                    source_pixels[offset:offset + 3] + b"\xff"
                    for offset in range(0, len(source_pixels), 3)
                )
            else:
                rgba_pixels = source_pixels
            expected_pixels = _apply_opaque_masks(rgba_pixels, width, height, masks)

            timeline = self._timeline_with_events()
            frame = timeline.attach_redacted_png_frame(
                1,
                png_bytes=source_png,
                mask_rectangles=masks,
            )

            self.assertEqual((frame.width, frame.height), (width, height))
            self.assertEqual(frame.mask_rectangles, masks)
            self.assertEqual(_decode_png_rgba(frame.png_bytes), (width, height, expected_pixels))
            self.assertEqual(_test_png_chunk_types(frame.png_bytes), (b"IHDR", b"IDAT", b"IEND"))
            exported = timeline.to_json()
            self.assertEqual(json.loads(exported)["version"], SCHEMA_VERSION)
            restored = OperationTimeline.from_json(exported)
            self.assertEqual(restored.to_json(), exported)
            self.assertEqual(restored.frames[0].png_bytes, frame.png_bytes)

    def test_mcp_image_block_ingestion_accepts_sdk_object_and_exact_mapping_and_redacts(self) -> None:
        width, height = 8, 1
        pixel_sentinel = b"PIXEL_SECRET_SENTINEL"
        metadata_sentinel = b"PNG_METADATA_SENTINEL"
        block_metadata_sentinel = "BLOCK_METADATA_SENTINEL"
        source_pixels = pixel_sentinel + b"\x19" * (width * height * 4 - len(pixel_sentinel))
        source_png = _source_png(
            width,
            height,
            color_type=6,
            pixels=source_pixels,
            text_after_idat=(b"Comment\x00" + metadata_sentinel,),
        )
        encoded_png = base64.b64encode(source_png).decode("ascii")
        rectangle = ((0, 0, width, height),)
        sdk_style_block = SimpleNamespace(
            type="image",
            mimeType="image/png",
            data=encoded_png,
            _meta={"sentinel": block_metadata_sentinel},
            annotations={"sentinel": block_metadata_sentinel},
        )
        mapping_block = {"type": "image", "mimeType": "image/png", "data": encoded_png}

        object_timeline = self._timeline_with_events()
        object_frame = object_timeline.attach_redacted_mcp_image_block(
            1,
            image_block=sdk_style_block,
            mask_rectangles=rectangle,
        )
        mapping_timeline = self._timeline_with_events()
        mapping_frame = mapping_timeline.attach_redacted_mcp_image_block(
            1,
            image_block=mapping_block,
            mask_rectangles=rectangle,
        )

        expected = b"\x00\x00\x00\xff" * width
        self.assertEqual(_decode_png_rgba(object_frame.png_bytes), (width, height, expected))
        self.assertEqual(object_frame, mapping_frame)
        self.assertEqual(_test_png_chunk_types(object_frame.png_bytes), (b"IHDR", b"IDAT", b"IEND"))
        for output in (
            object_frame.png_bytes,
            object_timeline.to_json(),
            object_timeline.to_html(),
            mapping_timeline.to_json(),
        ):
            encoded_output = output if isinstance(output, bytes) else output.encode("utf-8")
            self.assertNotIn(pixel_sentinel, encoded_output)
            self.assertNotIn(metadata_sentinel, encoded_output)
            self.assertNotIn(block_metadata_sentinel.encode("ascii"), encoded_output)

    def test_mcp_image_block_ingestion_rejects_invalid_contracts_without_mutation(self) -> None:
        valid_png = _source_png(1, 1, color_type=6, pixels=b"\x11\x22\x33\xff")
        valid_data = base64.b64encode(valid_png).decode("ascii")
        invalid_blocks: tuple[object, ...] = (
            {"mimeType": "image/png", "data": valid_data},
            {"type": "image", "data": valid_data},
            {"type": "image", "mimeType": "image/png"},
            {"type": "image", "mimeType": "image/png", "data": valid_data, "extra": "ignored?"},
            {"type": "text", "mimeType": "image/png", "data": valid_data},
            {"type": "image", "mimeType": "image/jpeg", "data": valid_data},
            {"type": "image", "mimeType": "image/png; charset=binary", "data": valid_data},
            {"type": "image", "mimeType": "image/png", "data": b"not a string"},
            {"type": "image", "mimeType": "image/png", "data": ""},
            {"type": "image", "mimeType": "image/png", "data": valid_data + "!"},
            {"type": "image", "mimeType": "image/png", "data": valid_data[:4] + " \n" + valid_data[4:]},
            {"type": "image", "mimeType": "image/png", "data": valid_data.rstrip("=")},
            {"type": "image", "mimeType": "image/png", "data": "AB=="},
            {"type": "image", "mimeType": "image/png", "data": "////"},
            SimpleNamespace(type="image", mimeType="image/png"),
            SimpleNamespace(type="image", mimeType="image/jpeg", data=valid_data),
            object(),
        )
        for block in invalid_blocks:
            timeline = self._timeline_with_events()
            before = timeline.to_json()
            with self.subTest(block=type(block).__name__), self.assertRaises((TypeError, ValueError)):
                timeline.attach_redacted_mcp_image_block(
                    1,
                    image_block=block,
                    mask_rectangles=((0, 0, 1, 1),),
                )
            self.assertEqual(timeline.to_json(), before)

        timeline = self._timeline_with_events()
        before = timeline.to_json()
        with self.assertRaises(TypeError):
            timeline.attach_redacted_mcp_image_block(
                1,
                image_block={"type": "image", "mimeType": "image/png", "data": valid_data},
            )
        self.assertEqual(timeline.to_json(), before)

    def test_mcp_image_block_ingestion_bounds_base64_before_decode_and_decoded_png(self) -> None:
        timeline = self._timeline_with_events()
        before = timeline.to_json()
        oversized_encoded_data = "A" * (MAX_MCP_IMAGE_BLOCK_BASE64_CHARS + 1)
        with patch("clients.maccontrol_operation_timeline.base64.b64decode") as decode:
            with self.assertRaisesRegex(ValueError, "size bounds"):
                timeline.attach_redacted_mcp_image_block(
                    1,
                    image_block={
                        "type": "image",
                        "mimeType": "image/png",
                        "data": oversized_encoded_data,
                    },
                    mask_rectangles=((0, 0, 1, 1),),
                )
            decode.assert_not_called()
        self.assertEqual(timeline.to_json(), before)

        over_limit_png_data = base64.b64encode(b"x" * (MAX_FRAME_PNG_BYTES + 1)).decode("ascii")
        self.assertLessEqual(len(over_limit_png_data), MAX_MCP_IMAGE_BLOCK_BASE64_CHARS)
        with self.assertRaisesRegex(ValueError, "byte bounds"):
            timeline.attach_redacted_mcp_image_block(
                1,
                image_block={"type": "image", "mimeType": "image/png", "data": over_limit_png_data},
                mask_rectangles=((0, 0, 1, 1),),
            )
        self.assertEqual(timeline.to_json(), before)

    def test_caller_png_ingestion_strips_text_metadata_and_masked_pixel_sentinel(self) -> None:
        pixel_sentinel = b"PIXEL_SECRET_SENTINEL"
        metadata_sentinel = b"PNG_METADATA_SENTINEL"
        width = 8
        source_pixels = pixel_sentinel + b"\x19" * (width * 4 - len(pixel_sentinel))
        source_png = _source_png(
            width,
            1,
            color_type=6,
            pixels=source_pixels,
            text_after_idat=(b"Comment\x00" + metadata_sentinel,),
        )
        self.assertIn(pixel_sentinel, zlib.decompress(_test_png_idat_data(source_png)))
        self.assertIn(metadata_sentinel, source_png)

        timeline = self._timeline_with_events()
        frame = timeline.attach_redacted_png_frame(
            1,
            png_bytes=source_png,
            mask_rectangles=((0, 0, width, 1),),
        )
        expected_black = b"\x00\x00\x00\xff" * width
        self.assertEqual(_decode_png_rgba(frame.png_bytes), (width, 1, expected_black))
        self.assertEqual(_test_png_chunk_types(frame.png_bytes), (b"IHDR", b"IDAT", b"IEND"))
        for output in (frame.png_bytes, timeline.to_json(), timeline.to_html()):
            self.assertNotIn(pixel_sentinel, output if isinstance(output, bytes) else output.encode("utf-8"))
            self.assertNotIn(metadata_sentinel, output if isinstance(output, bytes) else output.encode("utf-8"))

    def test_caller_png_ingestion_accepts_and_discards_appkit_srgb_exif_chunks(self) -> None:
        width, height = 2, 2
        pixels = bytes(range(width * height * 4))
        exif_sentinel = b"EXIF_METADATA_SENTINEL\x00"
        appkit_form = _source_png(
            width,
            height,
            color_type=6,
            pixels=pixels,
            srgb_data=b"\x00",
            exif_data=_test_exif_payload(description=exif_sentinel),
        )
        self.assertEqual(
            _test_png_chunk_types(appkit_form),
            (b"IHDR", b"sRGB", b"eXIf", b"IDAT", b"IEND"),
        )
        self.assertIn(exif_sentinel, appkit_form)

        accepted_metadata = (
            (bytes((intent,)), _test_exif_payload())
            for intent in range(4)
        )
        accepted_exif = (
            (b"\x00", _test_exif_payload(1, byte_order="II")),
            (b"\x03", _test_exif_payload(1, byte_order="MM")),
        )
        for srgb_data, exif_data in (*accepted_metadata, *accepted_exif):
            source_png = _source_png(
                width,
                height,
                color_type=6,
                pixels=pixels,
                srgb_data=srgb_data,
                exif_data=exif_data,
            )
            timeline = self._timeline_with_events()
            frame = timeline.attach_redacted_png_frame(
                1,
                png_bytes=source_png,
                mask_rectangles=((0, 0, 1, 1),),
            )
            expected = _apply_opaque_masks(pixels, width, height, ((0, 0, 1, 1),))
            self.assertEqual(_decode_png_rgba(frame.png_bytes), (width, height, expected))
            self.assertEqual(_test_png_chunk_types(frame.png_bytes), (b"IHDR", b"IDAT", b"IEND"))

        timeline = self._timeline_with_events()
        frame = timeline.attach_redacted_png_frame(
            1,
            png_bytes=appkit_form,
            mask_rectangles=((0, 0, 1, 1),),
        )
        for output in (frame.png_bytes, timeline.to_json(), timeline.to_html()):
            encoded = output if isinstance(output, bytes) else output.encode("utf-8")
            self.assertNotIn(exif_sentinel, encoded)
            self.assertNotIn(b"sRGB", encoded)
            self.assertNotIn(b"eXIf", encoded)

        bad_exif_magic = bytearray(_test_exif_payload())
        bad_exif_magic[2:4] = b"\x00\x00"
        bad_exif_offset = bytearray(_test_exif_payload())
        struct.pack_into("<I", bad_exif_offset, 4, 0xFFFFFFFF)
        bad_exif_orientation_type = bytearray(_test_exif_payload(1))
        struct.pack_into("<H", bad_exif_orientation_type, 12, 4)
        bad_exif_orientation_value = _test_exif_payload(6)
        bad_exif_next_ifd = bytearray(_test_exif_payload())
        struct.pack_into("<I", bad_exif_next_ifd, 10, 0xFFFFFFFF)
        scanlines = b"\x00" + pixels[:8] + b"\x00" + pixels[8:]
        header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
        idat = _test_png_chunk(b"IDAT", zlib.compress(scanlines))
        late_srgb = (
            b"\x89PNG\r\n\x1a\n" + _test_png_chunk(b"IHDR", header)
            + idat + _test_png_chunk(b"sRGB", b"\x00")
            + _test_png_chunk(b"IEND", b"")
        )
        late_exif = (
            b"\x89PNG\r\n\x1a\n" + _test_png_chunk(b"IHDR", header)
            + idat + _test_png_chunk(b"eXIf", _test_exif_payload())
            + _test_png_chunk(b"IEND", b"")
        )
        rejected = (
            _source_png(width, height, color_type=6, pixels=pixels, srgb_data=b""),
            _source_png(width, height, color_type=6, pixels=pixels, srgb_data=b"\x04"),
            _source_png(width, height, color_type=6, pixels=pixels, exif_data=bad_exif_magic),
            _source_png(width, height, color_type=6, pixels=pixels, exif_data=bad_exif_offset),
            _source_png(
                width, height, color_type=6, pixels=pixels,
                exif_data=bad_exif_orientation_type,
            ),
            _source_png(
                width, height, color_type=6, pixels=pixels,
                exif_data=bad_exif_orientation_value,
            ),
            _source_png(width, height, color_type=6, pixels=pixels, exif_data=bad_exif_next_ifd),
            late_srgb,
            late_exif,
        )
        for invalid in rejected:
            timeline = self._timeline_with_events()
            with self.subTest(size=len(invalid)), self.assertRaises(ValueError):
                timeline.attach_redacted_png_frame(
                    1,
                    png_bytes=invalid,
                    mask_rectangles=((0, 0, 1, 1),),
                )
            self.assertEqual(timeline.frames, ())

    def test_caller_png_ingestion_rejects_malformed_oversized_and_unsupported_pngs(self) -> None:
        width, height = 2, 1
        pixels = b"\x01\x02\x03\xff\x04\x05\x06\xff"
        valid = _source_png(width, height, color_type=6, pixels=pixels)

        bad_crc = bytearray(valid)
        cursor = 8
        while cursor < len(bad_crc):
            length = int.from_bytes(bad_crc[cursor:cursor + 4], "big")
            kind = bad_crc[cursor + 4:cursor + 8]
            if kind == b"IDAT":
                bad_crc[cursor + 8 + length] ^= 0x01
                break
            cursor += 12 + length

        scanline = b"\x00" + pixels
        header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
        compressed = zlib.compress(scanline)
        unknown_critical = (
            b"\x89PNG\r\n\x1a\n" + _test_png_chunk(b"IHDR", header)
            + _test_png_chunk(b"ABCD", b"") + _test_png_chunk(b"IDAT", compressed)
            + _test_png_chunk(b"IEND", b"")
        )
        unknown_ancillary = (
            b"\x89PNG\r\n\x1a\n" + _test_png_chunk(b"IHDR", header)
            + _test_png_chunk(b"pHYs", b"\x00" * 9) + _test_png_chunk(b"IDAT", compressed)
            + _test_png_chunk(b"IEND", b"")
        )
        split = len(compressed) // 2
        nonconsecutive_idat = (
            b"\x89PNG\r\n\x1a\n" + _test_png_chunk(b"IHDR", header)
            + _test_png_chunk(b"IDAT", compressed[:split])
            + _test_png_chunk(b"tEXt", b"Comment\x00metadata")
            + _test_png_chunk(b"IDAT", compressed[split:])
            + _test_png_chunk(b"IEND", b"")
        )
        bad_filter = _source_png(
            width, height, color_type=6, pixels=pixels,
            compressed_override=zlib.compress(b"\x05" + pixels),
        )
        extra_decoded_data = _source_png(
            width, height, color_type=6, pixels=pixels,
            compressed_override=zlib.compress(scanline + b"extra"),
        )
        truncated_stream = _source_png(
            width, height, color_type=6, pixels=pixels,
            compressed_override=zlib.compress(scanline)[:-1],
        )
        malformed_text = _source_png(
            width, height, color_type=6, pixels=pixels,
            text_before_idat=(b"no-keyword-separator",),
        )
        malformed_text_keyword = _source_png(
            width, height, color_type=6, pixels=pixels,
            text_before_idat=(b"Bad  Keyword\x00text",),
        )
        unsupported_headers = tuple(
            _source_png(
                width, height, color_type=6, pixels=pixels,
                bit_depth=bit_depth, interlace=interlace,
            )
            for bit_depth, interlace in ((16, 0), (8, 1))
        ) + tuple(
            _source_png(width, height, color_type=color_type, pixels=pixels)
            for color_type in (0, 3)
        )

        invalid_inputs: tuple[object, ...] = (
            bytearray(valid),
            valid + b"trailing",
            valid[:-1],
            bytes(bad_crc),
            unknown_critical,
            unknown_ancillary,
            nonconsecutive_idat,
            bad_filter,
            extra_decoded_data,
            truncated_stream,
            malformed_text,
            malformed_text_keyword,
            *unsupported_headers,
            valid + b"\x00" * (MAX_FRAME_PNG_BYTES + 1 - len(valid)),
        )
        for invalid in invalid_inputs:
            timeline = self._timeline_with_events()
            with self.subTest(input_type=type(invalid).__name__, size=len(invalid)), self.assertRaises(ValueError):
                timeline.attach_redacted_png_frame(
                    1,
                    png_bytes=invalid,  # type: ignore[arg-type]
                    mask_rectangles=((0, 0, 1, 1),),
                )
            self.assertEqual(timeline.frames, ())

    def test_malformed_dimensions_masks_and_pixel_lengths_reject(self) -> None:
        timeline = self._timeline_with_events()
        pixels = b"\x10\x20\x30\xff"
        valid = {
            "event_sequence": 1,
            "width": 1,
            "height": 1,
            "rgba_pixels": pixels,
            "mask_rectangles": ((0, 0, 1, 1),),
        }
        malformed = (
            {**valid, "width": True},
            {**valid, "width": 0},
            {**valid, "width": MAX_FRAME_DIMENSION + 1},
            {**valid, "width": 2_001, "height": 2_000, "rgba_pixels": b""},
            {**valid, "height": 0},
            {**valid, "rgba_pixels": b""},
            {**valid, "rgba_pixels": bytearray(pixels)},
            {**valid, "mask_rectangles": ()},
            {**valid, "mask_rectangles": ((0, 0, 1, 1),) * (MAX_MASK_RECTANGLES + 1)},
            {**valid, "mask_rectangles": ((0, 0, 2, 1),)},
            {**valid, "mask_rectangles": ((-1, 0, 1, 1),)},
            {**valid, "mask_rectangles": ((0, 0, True, 1),)},
            {**valid, "mask_rectangles": ((0, 0, 1),)},
        )
        for arguments in malformed:
            event_sequence = arguments["event_sequence"]
            with self.subTest(arguments=arguments), self.assertRaises(ValueError):
                timeline.attach_redacted_frame(
                    event_sequence,
                    width=arguments["width"],
                    height=arguments["height"],
                    rgba_pixels=arguments["rgba_pixels"],
                    mask_rectangles=arguments["mask_rectangles"],
                )
        self.assertEqual(timeline.frames, ())

    def test_missing_event_duplicate_association_and_frame_count_fail_closed(self) -> None:
        timeline = self._timeline_with_events(MAX_TIMELINE_FRAMES + 1)
        arguments = {
            "width": 1,
            "height": 1,
            "rgba_pixels": b"\x01\x02\x03\xff",
            "mask_rectangles": ((0, 0, 1, 1),),
        }
        with self.assertRaises(ValueError):
            timeline.attach_redacted_frame(MAX_TIMELINE_FRAMES + 2, **arguments)
        timeline.attach_redacted_frame(1, **arguments)
        with self.assertRaises(ValueError):
            timeline.attach_redacted_frame(1, **arguments)
        for sequence in range(2, MAX_TIMELINE_FRAMES + 1):
            timeline.attach_redacted_frame(sequence, **arguments)
        with self.assertRaises(OverflowError):
            timeline.attach_redacted_frame(MAX_TIMELINE_FRAMES + 1, **arguments)

    def test_per_frame_and_aggregate_png_byte_limits_fail_closed(self) -> None:
        per_frame_timeline = self._timeline_with_events()
        wide_pixels = random.Random(1).randbytes(800 * 800 * 4)
        with self.assertRaisesRegex(ValueError, "per-frame byte limit"):
            per_frame_timeline.attach_redacted_frame(
                1,
                width=800,
                height=800,
                rgba_pixels=wide_pixels,
                mask_rectangles=((0, 0, 1, 1),),
            )
        self.assertEqual(len(per_frame_timeline.frames), 0)

        aggregate_timeline = self._timeline_with_events(3)
        for sequence in (1, 2):
            aggregate_timeline.attach_redacted_frame(
                sequence,
                width=600,
                height=600,
                rgba_pixels=random.Random(sequence).randbytes(600 * 600 * 4),
                mask_rectangles=((0, 0, 1, 1),),
            )
        self.assertLessEqual(sum(len(frame.png_bytes) for frame in aggregate_timeline.frames), MAX_TOTAL_FRAME_BYTES)
        with self.assertRaisesRegex(ValueError, "aggregate byte limit"):
            aggregate_timeline.attach_redacted_frame(
                3,
                width=600,
                height=600,
                rgba_pixels=random.Random(3).randbytes(600 * 600 * 4),
                mask_rectangles=((0, 0, 1, 1),),
            )
        self.assertEqual(len(aggregate_timeline.frames), 2)

    def test_v4_json_html_round_trip_and_masked_sentinel_privacy(self) -> None:
        sentinel = b"PRIV"
        source = sentinel + b"KEEP"
        timeline = self._timeline_with_events()
        frame = timeline.attach_redacted_frame(
            1,
            width=2,
            height=1,
            rgba_pixels=source,
            mask_rectangles=((0, 0, 1, 1),),
        )
        _, _, masked_pixels = _decode_png_rgba(frame.png_bytes)
        self.assertEqual(masked_pixels, b"\x00\x00\x00\xffKEEP")
        exported = timeline.to_json()
        self.assertNotIn(sentinel.decode("ascii"), exported)
        restored = OperationTimeline.from_json(exported)
        self.assertEqual(restored.to_json(), exported)
        self.assertEqual(restored.frames[0].png_bytes, frame.png_bytes)
        self.assertEqual(restored.frames[0].mask_rectangles, ((0, 0, 1, 1),))
        self.assertFalse(hasattr(restored.frames[0], "rgba_pixels"))
        with self.assertRaises(FrozenInstanceError):
            restored.frames[0].width = 99
        with self.assertRaises(AttributeError):
            restored.frames.append(frame)

        rendered = restored.to_html()
        self.assertIn("data:image/png;base64," + base64.b64encode(frame.png_bytes).decode("ascii"), rendered)
        self.assertIn('alt="Redacted screenshot frame"', rendered)
        self.assertNotIn("<script", rendered.lower())
        self.assertNotIn(sentinel.decode("ascii"), rendered)
        with patch("clients.maccontrol_operation_timeline.MAX_JSON_BYTES", len(exported.encode("utf-8")) - 1):
            with self.assertRaisesRegex(ValueError, "JSON byte limit"):
                restored.to_json()
        with patch("clients.maccontrol_operation_timeline.MAX_HTML_BYTES", len(rendered.encode("utf-8")) - 1):
            with self.assertRaisesRegex(ValueError, "HTML byte limit"):
                restored.to_html()

    def test_v4_import_rejects_tampered_png_and_unmasked_declared_rectangle(self) -> None:
        timeline = self._timeline_with_events()
        frame = timeline.attach_redacted_frame(
            1,
            width=2,
            height=1,
            rgba_pixels=b"\x01\x02\x03\xff\x04\x05\x06\xff",
            mask_rectangles=((0, 0, 1, 1),),
        )
        payload = json.loads(timeline.to_json())
        tampered_png = bytearray(frame.png_bytes)
        tampered_png[-1] ^= 1
        payload["frames"][0]["png_base64"] = base64.b64encode(tampered_png).decode("ascii")
        with self.assertRaisesRegex(ValueError, "checksum"):
            OperationTimeline.from_json(json.dumps(payload))

        payload = json.loads(timeline.to_json())
        payload["frames"][0]["png_base64"] = "%%%"
        with self.assertRaisesRegex(ValueError, "PNG encoding"):
            OperationTimeline.from_json(json.dumps(payload))

        scanline_data = b"\x00\x00\x00\x00\xff\x04\x05\x06\xff"
        for compressed_data in (
            zlib.compress(scanline_data + b"extra"),
            zlib.compress(scanline_data)[:-1],
        ):
            payload = json.loads(timeline.to_json())
            altered_png = _replace_png_idat(frame.png_bytes, compressed_data)
            payload["frames"][0]["png_base64"] = base64.b64encode(altered_png).decode("ascii")
            with self.subTest(compressed_length=len(compressed_data)), self.assertRaises(ValueError):
                OperationTimeline.from_json(json.dumps(payload))

        payload = json.loads(timeline.to_json())
        payload["frames"][0]["mask_rectangles"] = [[1, 0, 1, 1]]
        with self.assertRaisesRegex(ValueError, "masked"):
            OperationTimeline.from_json(json.dumps(payload))

    def test_clear_removes_frames_and_v4_export_contains_no_image(self) -> None:
        timeline = self._timeline_with_events()
        timeline.attach_redacted_frame(
            1,
            width=1,
            height=1,
            rgba_pixels=b"\x01\x02\x03\xff",
            mask_rectangles=((0, 0, 1, 1),),
        )
        timeline.clear()
        self.assertEqual(len(timeline), 0)
        self.assertEqual(timeline.frames, ())
        self.assertEqual(json.loads(timeline.to_json())["frames"], [])


class AsyncNativeMCPTimelineTransportTests(unittest.IsolatedAsyncioTestCase):
    async def test_markup_capture_is_default_off_without_inspecting_screenshot_data(self) -> None:
        timeline = OperationTimeline()
        argument_reads: list[str] = []
        result_reads: list[str] = []

        class GuardedMapping(Mapping[str, object]):
            def __init__(self, values: dict[str, object], reads: list[str], forbidden: set[str]) -> None:
                self.values = values
                self.reads = reads
                self.forbidden = forbidden

            def __getitem__(self, key: str) -> object:
                self.reads.append(key)
                if key in self.forbidden:
                    raise AssertionError(f"unexpected read of {key}")
                return self.values[key]

            def __iter__(self) -> Iterator[str]:
                return iter(self.values)

            def __len__(self) -> int:
                return len(self.values)

        arguments = GuardedMapping(
            {"redactions": [{"x": 0.1, "y": 0.1, "width": 0.2, "height": 0.2}]},
            argument_reads,
            {"redactions"},
        )
        image_block = GuardedMapping(
            {"type": "image", "mimeType": "image/png", "data": "RAW_ASYNC_IMAGE_SENTINEL"},
            result_reads,
            {"mimeType", "data"},
        )
        response = GuardedMapping(
            {
                "isError": False,
                "structuredContent": {"delivered": True},
                "content": [image_block],
            },
            result_reads,
            {"content"},
        )
        calls: list[tuple[object, object]] = []

        async def transport(name: str, args: object, *, timeout: float) -> object:
            calls.append((name, args))
            return response

        wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
        actual = await wrapped("mac_screenshot_markup", arguments, timeout=3.0)

        self.assertIs(actual, response)
        self.assertEqual(calls, [("mac_screenshot_markup", arguments)])
        self.assertEqual(argument_reads, [])
        self.assertEqual(result_reads, ["isError", "structuredContent"])
        self.assertEqual(timeline.frames, ())
        self.assertEqual(len(timeline), 1)

        error_response = GuardedMapping(
            {"isError": True, "content": [image_block]},
            result_reads,
            set(),
        )

        async def error_transport(name: str, args: object, *, timeout: float) -> object:
            return error_response

        error_wrapper = AsyncNativeMCPTimelineTransport(error_transport, timeline)
        self.assertIs(
            await error_wrapper("mac_screenshot_markup", arguments, timeout=3.0),
            error_response,
        )
        self.assertEqual(
            result_reads,
            ["isError", "structuredContent", "isError", "content", "type"],
        )
        self.assertEqual(timeline.frames, ())

    async def test_opt_in_markup_capture_masks_and_attaches_to_the_recorded_event(self) -> None:
        timeline = OperationTimeline()
        timeline.record_browser_call(
            call_kind="snapshot", step_kind="readback", duration_ms=0, state="transport_returned"
        )
        source_png = _markup_png()
        response = _markup_response(source_png)
        arguments = {
            "redactions": [{"x": 0.21, "y": 0.26, "width": 0.30, "height": 0.50}],
            "ocr": True,
            "text": "ASYNC_MARKUP_ARGUMENT_TEXT_SENTINEL",
        }

        async def transport(name: str, args: object, *, timeout: float) -> object:
            self.assertEqual(name, "mac_screenshot_markup")
            self.assertIs(args, arguments)
            self.assertEqual(timeout, 3.0)
            return response

        wrapped = AsyncNativeMCPTimelineTransport(
            transport, timeline, capture_redacted_markup_images=True
        )
        original_record = wrapped._record

        def record_and_interleave(*args: object, **kwargs: object) -> int | None:
            sequence = original_record(*args, **kwargs)
            timeline.record_browser_call(
                call_kind="snapshot", step_kind="locate", duration_ms=0, state="transport_returned"
            )
            return sequence

        with patch.object(wrapped, "_record", side_effect=record_and_interleave):
            actual = await wrapped("mac_screenshot_markup", arguments, timeout=3.0)

        self.assertIs(actual, response)
        self.assertEqual([event.sequence for event in timeline.replay()], [1, 2, 3])
        self.assertEqual(len(timeline.frames), 1)
        frame = timeline.frames[0]
        self.assertEqual(frame.event_sequence, 2)
        self.assertEqual(frame.mask_rectangles, ((1, 1, 2, 3),))
        self.assertNotEqual(frame.png_bytes, source_png)
        width, height, pixels = _decode_png_rgba(frame.png_bytes)
        self.assertEqual((width, height), (5, 4))
        for y in range(height):
            for x in range(width):
                offset = (y * width + x) * 4
                expected = b"\x00\x00\x00\xff" if 1 <= x < 3 and 1 <= y < 4 else bytes((31, 67, 101, 255))
                self.assertEqual(pixels[offset:offset + 4], expected)
        exported = timeline.to_json()
        for secret in (
            "MARKUP_OCR_SENTINEL", "MARKUP_CANDIDATE_SENTINEL", "MARKUP_RESPONSE_TEXT_SENTINEL",
            "ASYNC_MARKUP_ARGUMENT_TEXT_SENTINEL",
        ):
            self.assertNotIn(secret, exported)
        self.assertNotIn("0.21", exported)
        self.assertNotIn("0.26", exported)

    async def test_opt_in_markup_capture_fails_closed_for_invalid_masks_blocks_and_errors(self) -> None:
        png = _markup_png()
        valid_image = {
            "type": "image", "mimeType": "image/png", "data": base64.b64encode(png).decode("ascii")
        }
        cases = (
            ("missing-redactions", {}, _markup_response(png)),
            ("empty-redactions", {"redactions": []}, _markup_response(png)),
            ("malformed-redactions", {"redactions": [{"x": True, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png)),
            ("wrong-image-type", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, content=[{**valid_image, "type": "resource"}])),
            ("wrong-image-mime", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, content=[{**valid_image, "mimeType": "image/jpeg"}])),
            ("invalid-image-base64", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, content=[{**valid_image, "data": "not canonical base64!"}])),
            ("multiple-images", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, content=[valid_image, valid_image])),
            ("tool-error", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, is_error=True)),
            ("ambiguous-result", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             {**_markup_response(png), "isError": "false"}),
            ("dimension-mismatch", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             _markup_response(png, width=4, height=4)),
            ("boolean-dimensions", {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]},
             {**_markup_response(png), "structuredContent": {"width": True, "height": 4}}),
        )
        for name, arguments, response in cases:
            with self.subTest(name=name):
                timeline = OperationTimeline()

                async def transport(tool_name: str, args: object, *, timeout: float) -> object:
                    return response

                wrapped = AsyncNativeMCPTimelineTransport(
                    transport, timeline, capture_redacted_markup_images=True
                )
                actual = await wrapped("mac_screenshot_markup", arguments, timeout=1.0)
                self.assertIs(actual, response)
                self.assertEqual(len(timeline), 1)
                self.assertEqual(timeline.frames, ())

    async def test_opt_in_markup_capture_record_and_attach_failures_preserve_result_and_cancellation(self) -> None:
        response = _markup_response()
        arguments = {"redactions": [{"x": 0, "y": 0, "width": 1, "height": 1}]}

        async def transport(name: str, args: object, *, timeout: float) -> object:
            return response

        record_timeline = OperationTimeline()
        record_wrapper = AsyncNativeMCPTimelineTransport(
            transport, record_timeline, capture_redacted_markup_images=True
        )
        with patch.object(OperationTimeline, "record_native_mcp_call", side_effect=RuntimeError("record")), \
                patch.object(OperationTimeline, "attach_redacted_mcp_image_block") as attach:
            self.assertIs(await record_wrapper("mac_screenshot_markup", arguments, timeout=1.0), response)
        attach.assert_not_called()
        self.assertEqual(len(record_timeline), 0)

        attach_timeline = OperationTimeline()
        attach_wrapper = AsyncNativeMCPTimelineTransport(
            transport, attach_timeline, capture_redacted_markup_images=True
        )
        with patch.object(
            OperationTimeline,
            "attach_redacted_mcp_image_block",
            side_effect=RuntimeError("attach"),
        ):
            self.assertIs(await attach_wrapper("mac_screenshot_markup", arguments, timeout=1.0), response)
        self.assertEqual(len(attach_timeline), 1)
        self.assertEqual(attach_timeline.frames, ())

        cancellation = asyncio.CancelledError("ASYNC_MARKUP_CANCELLATION_SENTINEL")

        async def cancelling_transport(name: str, args: object, *, timeout: float) -> object:
            raise cancellation

        cancel_timeline = OperationTimeline()
        cancel_wrapper = AsyncNativeMCPTimelineTransport(
            cancelling_transport, cancel_timeline, capture_redacted_markup_images=True
        )
        with patch.object(OperationTimeline, "attach_redacted_mcp_image_block") as attach:
            with self.assertRaises(asyncio.CancelledError) as caught:
                await cancel_wrapper("mac_screenshot_markup", arguments, timeout=1.0)
        self.assertIs(caught.exception, cancellation)
        attach.assert_not_called()
        self.assertEqual(cancel_timeline.frames, ())

        timeout_error = TimeoutError("ASYNC_MARKUP_TIMEOUT_SENTINEL")

        async def timing_out_transport(name: str, args: object, *, timeout: float) -> object:
            raise timeout_error

        timeout_timeline = OperationTimeline()
        timeout_wrapper = AsyncNativeMCPTimelineTransport(
            timing_out_transport, timeout_timeline, capture_redacted_markup_images=True
        )
        with patch.object(OperationTimeline, "attach_redacted_mcp_image_block") as attach:
            with self.assertRaises(TimeoutError) as caught_timeout:
                await timeout_wrapper("mac_screenshot_markup", arguments, timeout=1.0)
        self.assertIs(caught_timeout.exception, timeout_error)
        attach.assert_not_called()
        self.assertEqual(timeout_timeline.frames, ())

    async def test_allowlisted_transport_preserves_exact_call_and_result(self) -> None:
        timeline = OperationTimeline()
        response = {"isError": True, "body": "ASYNC_RESPONSE_SENTINEL"}
        calls: list[tuple[object, object, object]] = []

        async def transport(name: str, arguments: object, *, timeout: float) -> object:
            calls.append((name, arguments, timeout))
            return response

        wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
        tool_name = "mac_ax_action"
        arguments = {
            "app": "ASYNC_APP_SENTINEL",
            "window_id": "ASYNC_WINDOW_SENTINEL",
            "text": "ASYNC_TEXT_SENTINEL",
            "x": "ASYNC_COORDINATE_SENTINEL",
            "password": "ASYNC_PASSWORD_SENTINEL",
        }
        timeout = float("17.25")

        actual = await wrapped(tool_name, arguments, timeout=timeout)

        self.assertIs(actual, response)
        self.assertEqual(len(calls), 1)
        self.assertIs(calls[0][0], tool_name)
        self.assertIs(calls[0][1], arguments)
        self.assertIs(calls[0][2], timeout)
        event = next(timeline.replay())
        self.assertEqual(event.operation_path, "native_mcp")
        self.assertEqual(event.action, tool_name)
        self.assertEqual(event.state, "transport_returned")
        self.assertIsNone(event.failure_kind)
        exported = timeline.to_json()
        for sentinel in (
            "ASYNC_RESPONSE_SENTINEL", "ASYNC_APP_SENTINEL", "ASYNC_WINDOW_SENTINEL",
            "ASYNC_TEXT_SENTINEL", "ASYNC_COORDINATE_SENTINEL", "ASYNC_PASSWORD_SENTINEL",
        ):
            self.assertNotIn(sentinel, exported)

    async def test_unknown_tool_is_awaited_without_recording(self) -> None:
        timeline = OperationTimeline()
        result = {"response": "UNKNOWN_ASYNC_RESULT_SENTINEL"}
        calls: list[tuple[object, object, object]] = []

        async def transport(name: object, arguments: object, *, timeout: object) -> object:
            calls.append((name, arguments, timeout))
            return result

        wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
        tool_name = "mac_unknown_async_tool"
        arguments = {"text": "UNKNOWN_ASYNC_ARGUMENT_SENTINEL"}
        timeout = 4.5

        actual = await wrapped(tool_name, arguments, timeout=timeout)

        self.assertIs(actual, result)
        self.assertEqual(len(calls), 1)
        self.assertIs(calls[0][0], tool_name)
        self.assertIs(calls[0][1], arguments)
        self.assertIs(calls[0][2], timeout)
        self.assertEqual(len(timeline), 0)

    async def test_direct_computer_use_records_fixed_action_and_redacts_result_and_arguments(self) -> None:
        timeline = OperationTimeline()
        result = {"isError": True, "body": "ASYNC_COMPUTER_RESULT_SENTINEL"}
        calls: list[tuple[object, object, object]] = []

        async def transport(name: str, arguments: object, *, timeout: object) -> object:
            calls.append((name, arguments, timeout))
            return result

        arguments = {
            "action": "wait_region",
            "region": "ASYNC_ROI_SENTINEL",
            "expected_text": "ASYNC_EXPECTED_TEXT_SENTINEL",
            "include_text_diff": True,
            "screenshot_id": "ASYNC_SCREENSHOT_ID_SENTINEL",
            "ocr": "ASYNC_OCR_SENTINEL",
        }
        timeout = 5.75
        wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)

        actual = await wrapped("mac_computer_use", arguments, timeout=timeout)

        self.assertIs(actual, result)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][0], "mac_computer_use")
        self.assertIs(calls[0][1], arguments)
        self.assertIs(calls[0][2], timeout)
        event = next(timeline.replay())
        self.assertEqual(event.operation_path, "computer_use_visual")
        self.assertEqual(event.action, "wait_region")
        self.assertEqual(event.call_kind, "action")
        self.assertEqual(event.step_kind, "action")
        self.assertEqual(event.state, "transport_returned")
        self.assertIsNone(event.failure_kind)
        exported = timeline.to_json()
        self.assertEqual(OperationTimeline.from_json(exported).to_json(), exported)
        for secret in (
            "ASYNC_COMPUTER_RESULT_SENTINEL", "ASYNC_ROI_SENTINEL", "ASYNC_EXPECTED_TEXT_SENTINEL",
            "ASYNC_SCREENSHOT_ID_SENTINEL", "ASYNC_OCR_SENTINEL", "include_text_diff",
        ):
            self.assertNotIn(secret, exported)

    async def test_async_tool_error_and_delivery_classification_stays_separate_from_transport(self) -> None:
        error_response = {
            "isError": True,
            "structuredContent": {"delivered": True},
            "content": [{
                "type": "text",
                "text": json.dumps({
                    "error": {
                        "code": "ASYNC_ERROR_CODE_SENTINEL",
                        "message": "ASYNC_ERROR_MESSAGE_SENTINEL",
                        "delivered": "unknown",
                    },
                }),
            }],
            "body": "ASYNC_ERROR_BODY_SENTINEL",
        }
        success_response = {
            "isError": False,
            "structuredContent": {"delivered": False, "private": "ASYNC_STRUCTURED_SECRET"},
            "content": [{"type": "image", "data": "ASYNC_IMAGE_SECRET"}],
        }
        unknown_response = {"isError": False, "structuredContent": {"delivered": "unknown"}}
        no_evidence_response = {"isError": False, "body": "ASYNC_NO_EVIDENCE_SECRET"}
        responses = [error_response, success_response, unknown_response, no_evidence_response]
        calls: list[tuple[object, object, object]] = []
        timeline = OperationTimeline()
        index = 0

        async def transport(name: str, arguments: object, *, timeout: object) -> object:
            nonlocal index
            calls.append((name, arguments, timeout))
            response = responses[index]
            index += 1
            return response

        wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
        first_args = {"action": "wait_region", "expected_text": "ASYNC_EXPECTED_TEXT_SECRET"}
        second_args = {"text": "ASYNC_INPUT_SECRET"}
        third_args = {"text": "ASYNC_INPUT_SECRET"}
        fourth_args = {"text": "ASYNC_INPUT_SECRET"}
        for name, arguments, response in (
            ("mac_computer_use", first_args, error_response),
            ("mac_ax_action", second_args, success_response),
            ("mac_ax_action", third_args, unknown_response),
            ("mac_ax_action", fourth_args, no_evidence_response),
        ):
            actual = await wrapped(name, arguments, timeout=8.25)
            self.assertIs(actual, response)

        self.assertEqual(len(calls), 4)
        for actual, expected in zip(calls, (
            ("mac_computer_use", first_args, 8.25),
            ("mac_ax_action", second_args, 8.25),
            ("mac_ax_action", third_args, 8.25),
            ("mac_ax_action", fourth_args, 8.25),
        )):
            self.assertEqual(actual[0], expected[0])
            self.assertIs(actual[1], expected[1])
            self.assertEqual(actual[2], expected[2])

        events = tuple(timeline.replay())
        self.assertEqual([event.result_classification for event in events], [
            "tool_reported_error", "tool_reported_delivery", "tool_reported_delivery", "no_delivery_evidence",
        ])
        self.assertEqual([event.tool_reported_delivery for event in events], [
            "delivered_unknown", "delivered_false", "delivered_unknown", None,
        ])
        self.assertEqual([event.operation_path for event in events], [
            "computer_use_visual", "native_mcp", "native_mcp", "native_mcp",
        ])
        self.assertTrue(all(event.state == "transport_returned" for event in events))
        self.assertTrue(all(event.failure_kind is None for event in events))
        exported = timeline.to_json()
        for secret in (
            "ASYNC_ERROR_CODE_SENTINEL", "ASYNC_ERROR_MESSAGE_SENTINEL", "ASYNC_ERROR_BODY_SENTINEL",
            "ASYNC_STRUCTURED_SECRET", "ASYNC_IMAGE_SECRET", "ASYNC_NO_EVIDENCE_SECRET",
            "ASYNC_EXPECTED_TEXT_SECRET", "ASYNC_INPUT_SECRET",
        ):
            self.assertNotIn(secret, exported)
        self.assertEqual(OperationTimeline.from_json(exported).to_json(), exported)

    async def test_direct_computer_use_unknown_or_malformed_action_is_awaited_unrecorded(self) -> None:
        invalid_arguments = (
            None,
            {},
            {"action": "unknown_action", "text": "ASYNC_SECRET_TEXT"},
            {"action": False},
        )
        for index, arguments in enumerate(invalid_arguments):
            with self.subTest(index=index):
                timeline = OperationTimeline()
                result = {"body": f"ASYNC_UNKNOWN_ACTION_RESULT_{index}"}
                calls: list[tuple[object, object, object]] = []

                async def transport(name: object, args: object, *, timeout: object) -> object:
                    calls.append((name, args, timeout))
                    return result

                wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
                timeout = 4.25
                actual = await wrapped("mac_computer_use", arguments, timeout=timeout)

                self.assertIs(actual, result)
                self.assertEqual(len(calls), 1)
                self.assertEqual(calls[0][0], "mac_computer_use")
                self.assertIs(calls[0][1], arguments)
                self.assertIs(calls[0][2], timeout)
                self.assertEqual(len(timeline), 0)

    async def test_cancelled_action_lookup_propagates_without_async_dispatch_or_recording(self) -> None:
        timeline = OperationTimeline()
        cancellation = asyncio.CancelledError("ASYNC_ACTION_LOOKUP_CANCELLED_SENTINEL")
        arguments = _ActionLookupCancelledMapping(cancellation)
        calls: list[int] = []

        async def transport(name: str, args: object, *, timeout: float) -> object:
            calls.append(1)
            return {}

        wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
        with self.assertRaises(asyncio.CancelledError) as caught:
            await wrapped("mac_computer_use", arguments, timeout=1.0)

        self.assertIs(caught.exception, cancellation)
        self.assertEqual(calls, [])
        self.assertEqual(len(timeline), 0)

    async def test_direct_computer_use_transport_error_and_recorder_failure_are_best_effort(self) -> None:
        timeline = OperationTimeline()
        raised = RuntimeError("ASYNC_COMPUTER_TRANSPORT_ERROR_SENTINEL")
        calls: list[int] = []

        async def raising_transport(name: str, arguments: object, *, timeout: float) -> object:
            calls.append(1)
            raise raised

        wrapped = AsyncNativeMCPTimelineTransport(raising_transport, timeline)
        with self.assertRaises(RuntimeError) as caught:
            await wrapped(
                "mac_computer_use",
                {"action": "wait_region", "ocr": "ASYNC_PRIVATE_OCR"},
                timeout=2.0,
            )
        self.assertIs(caught.exception, raised)
        self.assertEqual(calls, [1])
        event = next(timeline.replay())
        self.assertEqual(event.operation_path, "computer_use_visual")
        self.assertEqual(event.action, "wait_region")
        self.assertEqual(event.state, "transport_raised")
        self.assertEqual(event.failure_kind, "transport_error")
        exported = timeline.to_json()
        self.assertNotIn("ASYNC_COMPUTER_TRANSPORT_ERROR_SENTINEL", exported)
        self.assertNotIn("RuntimeError", exported)
        self.assertNotIn("ASYNC_PRIVATE_OCR", exported)

        recorder_failure_timeline = OperationTimeline()
        response = {"body": "ASYNC_RECORDER_FAILURE_RESULT_SENTINEL"}
        returning_calls: list[int] = []

        async def returning_transport(name: str, arguments: object, *, timeout: float) -> object:
            returning_calls.append(1)
            return response

        recorder_failure_wrapper = AsyncNativeMCPTimelineTransport(
            returning_transport,
            recorder_failure_timeline,
        )
        with patch.object(
            OperationTimeline,
            "record_computer_use_call",
            side_effect=RuntimeError("ASYNC_COMPUTER_RECORDER_FAILURE_SENTINEL"),
        ):
            self.assertIs(
                await recorder_failure_wrapper("mac_computer_use", {"action": "wait_region"}, timeout=1.0),
                response,
            )
        self.assertEqual(returning_calls, [1])
        self.assertEqual(len(recorder_failure_timeline), 0)

    async def test_direct_computer_use_cancellation_records_interrupted_and_propagates(self) -> None:
        timeline = OperationTimeline()
        started = asyncio.Event()
        calls: list[object] = []
        cancellations: list[asyncio.CancelledError] = []

        async def transport(name: str, arguments: object, *, timeout: float) -> object:
            calls.append(name)
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError as cancellation:
                cancellations.append(cancellation)
                raise

        wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
        task = asyncio.create_task(
            wrapped(
                "mac_computer_use",
                {"action": "wait_region", "expected_text": "ASYNC_CANCELLED_EXPECTED_TEXT"},
                timeout=9.0,
            )
        )
        await asyncio.wait_for(started.wait(), timeout=1.0)
        task.cancel("ASYNC_COMPUTER_CANCEL_SENTINEL")

        with self.assertRaises(asyncio.CancelledError):
            await task

        self.assertTrue(task.cancelled())
        self.assertEqual(calls, ["mac_computer_use"])
        self.assertEqual(len(cancellations), 1)
        self.assertIsInstance(cancellations[0], asyncio.CancelledError)
        event = next(timeline.replay())
        self.assertEqual(event.operation_path, "computer_use_visual")
        self.assertEqual(event.action, "wait_region")
        self.assertEqual(event.state, "transport_raised")
        self.assertEqual(event.failure_kind, "interrupted")
        exported = timeline.to_json()
        self.assertNotIn("ASYNC_COMPUTER_CANCEL_SENTINEL", exported)
        self.assertNotIn("ASYNC_CANCELLED_EXPECTED_TEXT", exported)
        self.assertNotIn("CancelledError", exported)

    async def test_timeout_exception_and_other_base_exception_are_reraised_and_classified(self) -> None:
        class SyntheticBaseException(BaseException):
            pass

        error_cases = (
            (TimeoutError("ASYNC_TIMEOUT_MESSAGE_SENTINEL"), "timeout"),
            (RuntimeError("ASYNC_EXCEPTION_MESSAGE_SENTINEL"), "transport_error"),
            (SyntheticBaseException("ASYNC_BASE_EXCEPTION_MESSAGE_SENTINEL"), "interrupted"),
        )
        for raised, expected_kind in error_cases:
            with self.subTest(expected_kind=expected_kind):
                timeline = OperationTimeline()

                async def transport(name: str, arguments: object, *, timeout: float) -> object:
                    raise raised

                wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
                with self.assertRaises(type(raised)) as caught:
                    await wrapped("mac_key", {"key": "ASYNC_PRIVATE_KEY_SENTINEL"}, timeout=2.0)
                self.assertIs(caught.exception, raised)
                event = next(timeline.replay())
                self.assertEqual(event.state, "transport_raised")
                self.assertEqual(event.failure_kind, expected_kind)
                exported = timeline.to_json()
                for secret in (
                    type(raised).__name__, str(raised), "ASYNC_TIMEOUT_MESSAGE_SENTINEL",
                    "ASYNC_EXCEPTION_MESSAGE_SENTINEL", "ASYNC_BASE_EXCEPTION_MESSAGE_SENTINEL",
                    "ASYNC_PRIVATE_KEY_SENTINEL",
                ):
                    self.assertNotIn(secret, exported)

    async def test_task_cancellation_propagates_and_records_only_interrupted(self) -> None:
        timeline = OperationTimeline()
        started = asyncio.Event()
        calls: list[object] = []
        cancellations: list[asyncio.CancelledError] = []

        async def transport(name: str, arguments: object, *, timeout: float) -> object:
            calls.append(name)
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError as cancellation:
                cancellations.append(cancellation)
                raise

        wrapped = AsyncNativeMCPTimelineTransport(transport, timeline)
        task = asyncio.create_task(
            wrapped("mac_ax_action", {"text": "CANCELLED_ASYNC_TEXT_SENTINEL"}, timeout=9.0)
        )
        await asyncio.wait_for(started.wait(), timeout=1.0)
        task.cancel("CANCELLED_ASYNC_MESSAGE_SENTINEL")

        with self.assertRaises(asyncio.CancelledError):
            await task

        self.assertTrue(task.cancelled())
        self.assertEqual(calls, ["mac_ax_action"])
        self.assertEqual(len(cancellations), 1)
        self.assertIsInstance(cancellations[0], asyncio.CancelledError)
        event = next(timeline.replay())
        self.assertEqual(event.state, "transport_raised")
        self.assertEqual(event.failure_kind, "interrupted")
        exported = timeline.to_json()
        self.assertNotIn("CancelledError", exported)
        self.assertNotIn("CANCELLED_ASYNC_MESSAGE_SENTINEL", exported)
        self.assertNotIn("CANCELLED_ASYNC_TEXT_SENTINEL", exported)

    async def test_full_and_failing_recorder_do_not_change_async_transport_behavior(self) -> None:
        full_timeline = OperationTimeline()
        for _ in range(MAX_EVENTS):
            full_timeline.record_browser_call(
                call_kind="snapshot",
                step_kind="locate",
                duration_ms=0,
                state="transport_returned",
            )
        full_response = {"body": "ASYNC_FULL_TIMELINE_RESULT_SENTINEL"}
        full_calls: list[int] = []

        async def full_transport(name: str, arguments: object, *, timeout: float) -> object:
            full_calls.append(1)
            return full_response

        full_wrapper = AsyncNativeMCPTimelineTransport(full_transport, full_timeline)
        self.assertIs(await full_wrapper("mac_find", {}, timeout=1.0), full_response)
        self.assertEqual(full_calls, [1])
        self.assertEqual(len(full_timeline), MAX_EVENTS)

        failing_timeline = OperationTimeline()
        failure_response = {"body": "ASYNC_RECORDER_FAILURE_RESULT_SENTINEL"}

        async def returning_transport(name: str, arguments: object, *, timeout: float) -> object:
            return failure_response

        wrapper = AsyncNativeMCPTimelineTransport(returning_transport, failing_timeline)
        with patch.object(
            OperationTimeline,
            "record_native_mcp_call",
            side_effect=RuntimeError("ASYNC_RECORDER_FAILURE_SENTINEL"),
        ):
            self.assertIs(await wrapper("mac_find", {}, timeout=1.0), failure_response)
        self.assertEqual(len(failing_timeline), 0)

        raised = RuntimeError("ASYNC_ORIGINAL_TRANSPORT_ERROR_SENTINEL")

        async def raising_transport(name: str, arguments: object, *, timeout: float) -> object:
            raise raised

        raising_wrapper = AsyncNativeMCPTimelineTransport(raising_transport, OperationTimeline())
        with patch.object(
            OperationTimeline,
            "record_native_mcp_call",
            side_effect=RuntimeError("ASYNC_RECORDER_FAILURE_SENTINEL"),
        ):
            with self.assertRaises(RuntimeError) as caught:
                await raising_wrapper("mac_key", {}, timeout=1.0)
        self.assertIs(caught.exception, raised)


if __name__ == "__main__":
    unittest.main()
