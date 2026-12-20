"""Privacy-safe, in-memory events for offline browser, computer-use, and MCP review.

This module intentionally has no browser, transport, input, filesystem, or network
dependency. Events describe fixed operation/action enums, duration, transport state,
and narrowly allowlisted tool-reported result metadata; they do not claim actual effect
or verification.
"""

from __future__ import annotations

import base64
import binascii
import json
import struct
import zlib
from collections.abc import Iterator, Mapping
from dataclasses import dataclass
from html import escape
from types import MappingProxyType
from typing import Any


SCHEMA = "maccontrol.operation-timeline"
LEGACY_SCHEMA_VERSION = 1
PREVIOUS_SCHEMA_VERSION = 2
SCHEMA_VERSION = 4
_SUPPORTED_SCHEMA_VERSIONS = frozenset({1, 2, 3, SCHEMA_VERSION})
MAX_EVENTS = 256
MAX_JSON_BYTES = 6 * 1_024 * 1_024
MAX_HTML_BYTES = 8 * 1_024 * 1_024
MAX_DURATION_MS = 86_400_000
MAX_FRAME_DIMENSION = 4_096
MAX_FRAME_PIXELS = 4_000_000
MAX_TIMELINE_FRAMES = 16
MAX_MASK_RECTANGLES = 64
MAX_FRAME_PNG_BYTES = 2 * 1_024 * 1_024
MAX_MCP_IMAGE_BLOCK_BASE64_CHARS = ((MAX_FRAME_PNG_BYTES + 2) // 3) * 4
MAX_TOTAL_FRAME_BYTES = 4 * 1_024 * 1_024
_MAX_SOURCE_PNG_CHUNKS = 4_096
_MASK_RGBA = b"\x00\x00\x00\xff"
_PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

_BROWSER_OPERATION_PATH = "browser_dom"
_COMPUTER_OPERATION_PATH = "computer_use_visual"
_NATIVE_MCP_OPERATION_PATH = "native_mcp"
_OPERATION_PATHS = frozenset({
    _BROWSER_OPERATION_PATH,
    _COMPUTER_OPERATION_PATH,
    _NATIVE_MCP_OPERATION_PATH,
})
_CALL_KINDS = frozenset({"snapshot", "action"})
_STEP_KINDS = frozenset({
    "locate", "action", "wait_visible_text", "readback", "navigate",
    "wait_for_locator", "wait_for_file_selected", "wait_for_snapshot_change",
})
_BROWSER_ACTIONS = frozenset({"click", "fill_text", "check", "uncheck", "select_option", "scroll_into_view", "navigate"})
_COMPUTER_ACTIONS = frozenset({
    "screenshot", "zoom", "wait_region", "click", "double_click", "triple_click", "right_click", "middle_click", "drag", "move", "scroll", "type", "key",
})
NATIVE_MCP_OPERATION_KINDS = MappingProxyType({
    "mac_find": ("snapshot", "locate"),
    "mac_ui_tree": ("snapshot", "readback"),
    "mac_menu_resolve": ("snapshot", "locate"),
    "mac_screenshot": ("snapshot", "readback"),
    "mac_screenshot_markup": ("snapshot", "readback"),
    "mac_ax_action": ("action", "action"),
    "mac_ax_select_text": ("action", "action"),
    "mac_mouse": ("action", "action"),
    "mac_scroll": ("action", "action"),
    "mac_type_text": ("action", "action"),
    "mac_key": ("action", "action"),
})
NATIVE_MCP_OPERATIONS = frozenset(NATIVE_MCP_OPERATION_KINDS)
_STATES = frozenset({"transport_returned", "transport_raised"})
_FAILURE_KINDS = frozenset({"timeout", "transport_error", "interrupted"})
_RESULT_CLASSIFICATIONS = frozenset({
    "tool_reported_error", "tool_reported_delivery", "no_delivery_evidence",
})
_TOOL_REPORTED_DELIVERIES = frozenset({"delivered_true", "delivered_false", "delivered_unknown"})
_RESULT_CLASSIFICATION_LABELS = MappingProxyType({
    "tool_reported_error": "Tool-reported error",
    "tool_reported_delivery": "Tool-reported delivery status",
    "no_delivery_evidence": "No delivery evidence",
})
_TOOL_REPORTED_DELIVERY_LABELS = MappingProxyType({
    "delivered_true": "delivered=true",
    "delivered_false": "delivered=false",
    "delivered_unknown": "delivered=unknown",
})
_BASE_FIELDS = frozenset({"sequence", "operation_path", "call_kind", "step_kind", "duration_ms", "state"})
_OPTIONAL_FIELDS = frozenset({"action", "failure_kind"})
_V3_OPTIONAL_FIELDS = _OPTIONAL_FIELDS | frozenset({"result_classification", "tool_reported_delivery"})
_ENVELOPE_FIELDS = frozenset({"schema", "version", "events"})
_V4_ENVELOPE_FIELDS = frozenset({"schema", "version", "events", "frames"})
_LEGACY_V1_EVENT_COUNT_FIELD = "legacy_v1_event_count"
_HTML_PREFIX = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Operation timeline</title>
<style>
:root { color-scheme: light; font: 16px/1.5 system-ui, sans-serif; }
body { margin: 0; padding: 2rem; color: #172033; background: #f5f7fa; }
main { max-width: 56rem; margin: 0 auto; }
h1 { margin-top: 0; }
.notice { color: #46536a; }
.timeline { list-style: none; margin: 1.5rem 0; padding: 0 0 0 1.25rem; border-left: 2px solid #c7d0dd; }
.event { position: relative; margin: 0 0 1rem; padding: 1rem; background: #fff; border: 1px solid #dbe2ec; border-radius: .5rem; }
.event::before { position: absolute; top: 1.25rem; left: -1.72rem; width: .75rem; height: .75rem; content: ""; background: #47678f; border: 2px solid #f5f7fa; border-radius: 50%; }
.event-heading { display: flex; align-items: baseline; justify-content: space-between; gap: 1rem; }
.event-heading h2 { margin: 0; font-size: 1.05rem; }
.state { color: #315c43; font-weight: 650; }
.state-transport_raised .state { color: #8b3d32; }
.event-details { display: grid; grid-template-columns: repeat(auto-fit, minmax(11rem, 1fr)); gap: .75rem 1rem; margin: 1rem 0 0; }
.event-details div { min-width: 0; }
.event-details dt { color: #59677c; font-size: .8rem; }
.event-details dd { margin: .1rem 0 0; overflow-wrap: anywhere; font-family: ui-monospace, monospace; }
.redacted-frame { display: block; max-width: 100%; height: auto; margin-top: 1rem; border: 1px solid #dbe2ec; }
.empty { padding: 1rem; background: #fff; border: 1px solid #dbe2ec; border-radius: .5rem; }
@media (max-width: 40rem) { body { padding: 1rem; } }
</style>
</head>
<body>
<main>
<h1>Operation timeline</h1>
<p class="notice">Redacted frames and metadata. Tool-reported status does not establish actual delivery or verification.</p>
"""
_HTML_SUFFIX = """</main>
</body>
</html>
"""


@dataclass(frozen=True)
class TimelineEvent:
    """A validated event containing only fixed enums and bounded primitive evidence."""

    sequence: int
    call_kind: str
    step_kind: str
    duration_ms: int
    state: str
    action: str | None = None
    operation_path: str = _BROWSER_OPERATION_PATH
    failure_kind: str | None = None
    result_classification: str | None = None
    tool_reported_delivery: str | None = None

    def as_dict(self) -> dict[str, Any]:
        """Return a fresh allowlisted representation suitable for offline display."""

        result: dict[str, Any] = {
            "sequence": self.sequence,
            "operation_path": self.operation_path,
            "call_kind": self.call_kind,
            "step_kind": self.step_kind,
            "duration_ms": self.duration_ms,
            "state": self.state,
        }
        if self.action is not None:
            result["action"] = self.action
        if self.failure_kind is not None:
            result["failure_kind"] = self.failure_kind
        if self.result_classification is not None:
            result["result_classification"] = self.result_classification
        if self.tool_reported_delivery is not None:
            result["tool_reported_delivery"] = self.tool_reported_delivery
        return result


@dataclass(frozen=True)
class TimelineFrame:
    """Immutable review record containing only an encoded, redacted PNG."""

    event_sequence: int
    width: int
    height: int
    mask_rectangles: tuple[tuple[int, int, int, int], ...]
    png_bytes: bytes

    def __post_init__(self) -> None:
        if type(self.event_sequence) is not int or not 1 <= self.event_sequence <= MAX_EVENTS:
            raise ValueError("frame event sequence is outside the supported bounds")
        _validate_dimensions(self.width, self.height)
        if (type(self.mask_rectangles) is not tuple or
                any(type(rectangle) is not tuple for rectangle in self.mask_rectangles)):
            raise TypeError("frame mask rectangles must be immutable tuples")
        _validate_mask_rectangles(self.mask_rectangles, self.width, self.height)
        if type(self.png_bytes) is not bytes:
            raise TypeError("frame PNG must be immutable bytes")
        if not 1 <= len(self.png_bytes) <= MAX_FRAME_PNG_BYTES:
            raise ValueError("frame PNG is outside the supported byte bounds")
        _validate_frame_pixels(
            self.width,
            self.height,
            self.mask_rectangles,
            self.png_bytes,
        )

    def as_dict(self) -> dict[str, Any]:
        """Return a fresh JSON-safe representation of this validated frame."""

        _validate_frame_record(self, self.event_sequence)
        return _frame_as_dict(self)


class OperationTimeline:
    """A bounded, opt-in in-memory timeline with deterministic JSON export/import."""

    __slots__ = ("_events", "_frames", "_version", "_legacy_v1_event_count")

    def __init__(self) -> None:
        self._events: list[TimelineEvent] = []
        self._frames: list[TimelineFrame] = []
        self._version = SCHEMA_VERSION
        self._legacy_v1_event_count = 0

    def __len__(self) -> int:
        return len(self._events)

    def record_browser_call(
        self,
        *,
        call_kind: str,
        step_kind: str,
        duration_ms: int,
        state: str,
        action: str | None = None,
        failure_kind: str | None = None,
    ) -> TimelineEvent:
        """Append one validated local transport event; no caller text is accepted."""

        if len(self._events) >= MAX_EVENTS:
            raise OverflowError("operation timeline event limit reached")
        event = _make_event(
            sequence=len(self._events) + 1,
            operation_path=_BROWSER_OPERATION_PATH,
            call_kind=call_kind,
            step_kind=step_kind,
            duration_ms=duration_ms,
            state=state,
            action=action,
            failure_kind=failure_kind,
            require_failure_kind=True,
        )
        self._append_event(event)
        return event

    def record_computer_use_call(
        self,
        *,
        action: str,
        duration_ms: int,
        state: str,
        failure_kind: str | None = None,
        result_classification: str | None = None,
        tool_reported_delivery: str | None = None,
    ) -> TimelineEvent:
        """Append one fixed-enum visual computer-use transport outcome."""

        if len(self._events) >= MAX_EVENTS:
            raise OverflowError("operation timeline event limit reached")
        event = _make_event(
            sequence=len(self._events) + 1,
            operation_path=_COMPUTER_OPERATION_PATH,
            call_kind="action",
            step_kind="action",
            duration_ms=duration_ms,
            state=state,
            action=action,
            failure_kind=failure_kind,
            require_failure_kind=True,
            result_classification=result_classification,
            tool_reported_delivery=tool_reported_delivery,
        )
        self._append_event(event)
        return event

    def record_native_mcp_call(
        self,
        *,
        tool_name: str,
        duration_ms: int,
        state: str,
        failure_kind: str | None = None,
        result_classification: str | None = None,
        tool_reported_delivery: str | None = None,
    ) -> TimelineEvent:
        """Append one fixed-enum direct native MCP transport outcome."""

        if len(self._events) >= MAX_EVENTS:
            raise OverflowError("operation timeline event limit reached")
        if type(tool_name) is not str or tool_name not in NATIVE_MCP_OPERATION_KINDS:
            raise ValueError("native MCP tool name is unsupported")
        call_kind, step_kind = NATIVE_MCP_OPERATION_KINDS[tool_name]
        event = _make_event(
            sequence=len(self._events) + 1,
            operation_path=_NATIVE_MCP_OPERATION_PATH,
            call_kind=call_kind,
            step_kind=step_kind,
            duration_ms=duration_ms,
            state=state,
            action=tool_name,
            failure_kind=failure_kind,
            require_failure_kind=True,
            result_classification=result_classification,
            tool_reported_delivery=tool_reported_delivery,
        )
        self._append_event(event)
        return event

    def _append_event(self, event: TimelineEvent) -> None:
        if self._version == LEGACY_SCHEMA_VERSION:
            self._legacy_v1_event_count = len(self._events)
        self._events.append(event)
        self._version = SCHEMA_VERSION

    def replay(self) -> Iterator[TimelineEvent]:
        """Iterate over an immutable snapshot of sanitized events, with no dispatch."""

        return iter(tuple(self._events))

    @property
    def frames(self) -> tuple[TimelineFrame, ...]:
        """Return an immutable snapshot of validated redacted frame records."""

        return tuple(sorted(self._frames, key=lambda frame: frame.event_sequence))

    def attach_redacted_frame(
        self,
        event_sequence: int,
        *,
        width: int,
        height: int,
        rgba_pixels: bytes,
        mask_rectangles: tuple[tuple[int, int, int, int], ...],
    ) -> TimelineFrame:
        """Mask caller-supplied RGBA pixels before retaining only a PNG.

        Each rectangle is ``(x, y, width, height)`` in pixels and is filled
        with opaque black. This method never captures a screen or scans results.
        """

        if type(event_sequence) is not int or not 1 <= event_sequence <= len(self._events):
            raise ValueError("frame event sequence does not identify an existing event")
        if any(frame.event_sequence == event_sequence for frame in self._frames):
            raise ValueError("a frame is already associated with this event")
        if len(self._frames) >= MAX_TIMELINE_FRAMES:
            raise OverflowError("operation timeline frame limit reached")

        _validate_dimensions(width, height)
        masks = _validate_mask_rectangles(mask_rectangles, width, height)
        if type(rgba_pixels) is not bytes or len(rgba_pixels) != width * height * 4:
            raise ValueError("RGBA pixel buffer has an invalid type or length")

        masked = _apply_opaque_masks(rgba_pixels, width, height, masks)
        png_bytes = _encode_png_rgba(width, height, masked)
        if len(png_bytes) > MAX_FRAME_PNG_BYTES:
            raise ValueError("redacted PNG exceeds the per-frame byte limit")
        if sum(len(frame.png_bytes) for frame in self._frames) + len(png_bytes) > MAX_TOTAL_FRAME_BYTES:
            raise ValueError("redacted frames exceed the aggregate byte limit")

        frame = TimelineFrame(event_sequence, width, height, masks, png_bytes)
        if self._version == LEGACY_SCHEMA_VERSION:
            self._legacy_v1_event_count = len(self._events)
        self._frames.append(frame)
        self._version = SCHEMA_VERSION
        return frame

    def attach_redacted_png_frame(
        self,
        event_sequence: int,
        *,
        png_bytes: bytes,
        mask_rectangles: tuple[tuple[int, int, int, int], ...],
    ) -> TimelineFrame:
        """Decode a caller-supplied supported PNG, mask it, and retain only canonical output.

        Input is limited to non-interlaced 8-bit RGB/RGBA PNGs with IHDR, one or
        more consecutive IDAT chunks, IEND, and optional discard-only tEXt
        metadata. No source chunks or bytes are retained. Other image formats
        and PNG chunk forms are rejected; this method never captures or scans
        a tool result.
        """

        width, height, rgba_pixels = _decode_source_png_rgba(png_bytes)
        return self.attach_redacted_frame(
            event_sequence,
            width=width,
            height=height,
            rgba_pixels=rgba_pixels,
            mask_rectangles=mask_rectangles,
        )

    def attach_redacted_mcp_image_block(
        self,
        event_sequence: int,
        *,
        image_block: object,
        mask_rectangles: tuple[tuple[int, int, int, int], ...],
    ) -> TimelineFrame:
        """Mask one caller-selected MCP-style PNG image block and retain only its redacted PNG.

        ``image_block`` may be an SDK-style object exposing ``type``,
        ``mimeType``, and ``data`` attributes, or a mapping containing exactly
        those three keys. The type and MIME must be ``image`` and
        ``image/png``. Base64 input is bounded and strictly validated before it
        is delegated to :meth:`attach_redacted_png_frame`; no tool result is
        searched and no block metadata or source bytes are retained.
        """

        fields = ("type", "mimeType", "data")
        if isinstance(image_block, Mapping):
            try:
                if len(image_block) != len(fields) or frozenset(image_block) != frozenset(fields):
                    raise ValueError("MCP image block mapping must contain exactly type, mimeType, and data")
                block_type, mime_type, encoded_data = (
                    image_block["type"],
                    image_block["mimeType"],
                    image_block["data"],
                )
            except KeyError as exc:
                raise ValueError("MCP image block mapping is missing a required field") from exc
        else:
            try:
                block_type, mime_type, encoded_data = (
                    getattr(image_block, "type"),
                    getattr(image_block, "mimeType"),
                    getattr(image_block, "data"),
                )
            except AttributeError as exc:
                raise TypeError("MCP image block must expose type, mimeType, and data") from exc

        if block_type != "image":
            raise ValueError("MCP image block type must be image")
        if mime_type != "image/png":
            raise ValueError("MCP image block MIME type must be image/png")
        if type(encoded_data) is not str:
            raise TypeError("MCP image block data must be a base64 string")
        if not encoded_data or len(encoded_data) > MAX_MCP_IMAGE_BLOCK_BASE64_CHARS:
            raise ValueError("MCP image block base64 data exceeds the supported size bounds")
        try:
            base64_data = encoded_data.encode("ascii")
        except UnicodeEncodeError as exc:
            raise ValueError("MCP image block data must use standard ASCII base64") from exc
        try:
            png_bytes = base64.b64decode(base64_data, validate=True)
        except (binascii.Error, ValueError) as exc:
            raise ValueError("MCP image block data is not valid base64") from exc
        if base64.b64encode(png_bytes) != base64_data:
            raise ValueError("MCP image block data must use canonical padded base64")
        if not 1 <= len(png_bytes) <= MAX_FRAME_PNG_BYTES:
            raise ValueError("MCP image block PNG exceeds the supported byte bounds")

        return self.attach_redacted_png_frame(
            event_sequence,
            png_bytes=png_bytes,
            mask_rectangles=mask_rectangles,
        )

    def clear(self) -> None:
        """Clear only this in-memory timeline."""

        self._events.clear()
        self._frames.clear()
        self._legacy_v1_event_count = 0

    def to_json(self) -> str:
        """Export deterministic, versioned JSON after validating the bounded shape."""

        payload = {
            "schema": SCHEMA,
            "version": self._version,
            "events": [event.as_dict() for event in self._events],
        }
        if self._version == SCHEMA_VERSION:
            payload["frames"] = [
                _frame_as_dict(frame)
                for frame in _validate_frame_collection(self._frames, len(self._events))
            ]
        if self._version in {2, 3, SCHEMA_VERSION} and self._legacy_v1_event_count:
            payload[_LEGACY_V1_EVENT_COUNT_FIELD] = self._legacy_v1_event_count
        encoded = json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=True)
        if len(encoded.encode("utf-8")) > MAX_JSON_BYTES:
            raise ValueError("operation timeline export exceeds the JSON byte limit")
        return encoded

    def to_html(self) -> str:
        """Render a bounded static HTML view of validated, allowlisted metadata."""

        events = tuple(self._events)
        frames = _validate_frame_collection(self._frames, len(events))
        if len(events) > MAX_EVENTS:
            raise ValueError("operation timeline event list is invalid or too large")

        parts: list[str] = []
        output_bytes = 0

        def append(part: str) -> None:
            nonlocal output_bytes
            part_bytes = len(part.encode("utf-8"))
            if output_bytes + part_bytes > MAX_HTML_BYTES:
                raise ValueError("operation timeline HTML exceeds the HTML byte limit")
            parts.append(part)
            output_bytes += part_bytes

        append(_HTML_PREFIX)
        if not events:
            append('<p class="empty" role="status">No events recorded.</p>\n')
        else:
            append('<ol class="timeline" aria-label="Operation events">\n')
            for expected_sequence, event in enumerate(events, start=1):
                # Revalidate the allowlisted mapping before rendering. This also
                # supports schema-v1 events that predate failure classifications.
                validated = _event_from_mapping(
                    event.as_dict(),
                    expected_sequence,
                    SCHEMA_VERSION,
                    allow_legacy_unclassified=(expected_sequence <= self._legacy_v1_event_count),
                )
                sequence = _escape_html_text(str(validated.sequence))
                state = _escape_html_text(validated.state)
                path = _escape_html_text(validated.operation_path)
                call_kind = _escape_html_text(validated.call_kind)
                step_kind = _escape_html_text(validated.step_kind)
                duration = _escape_html_text(str(validated.duration_ms))
                append(f'<li class="event state-{state}">\n')
                append('  <header class="event-heading">\n')
                append(f'    <h2>Event {sequence}</h2>\n')
                append(f'    <span class="state">{state}</span>\n')
                append('  </header>\n')
                append('  <dl class="event-details">\n')
                append(f'    <div><dt>Operation path</dt><dd>{path}</dd></div>\n')
                append(f'    <div><dt>Call kind</dt><dd>{call_kind}</dd></div>\n')
                append(f'    <div><dt>Step kind</dt><dd>{step_kind}</dd></div>\n')
                if validated.action is not None:
                    action = _escape_html_text(validated.action)
                    append(f'    <div><dt>Action</dt><dd>{action}</dd></div>\n')
                append(f'    <div><dt>Duration</dt><dd>{duration} ms</dd></div>\n')
                if validated.failure_kind is not None:
                    failure_kind = _escape_html_text(validated.failure_kind)
                    append(f'    <div><dt>Failure kind</dt><dd>{failure_kind}</dd></div>\n')
                if validated.result_classification is not None:
                    classification = _escape_html_text(
                        _RESULT_CLASSIFICATION_LABELS[validated.result_classification]
                    )
                    append(f'    <div><dt>Tool-reported result</dt><dd>{classification}</dd></div>\n')
                if validated.tool_reported_delivery is not None:
                    delivery = _escape_html_text(
                        _TOOL_REPORTED_DELIVERY_LABELS[validated.tool_reported_delivery]
                    )
                    append(f'    <div><dt>Tool-reported delivery</dt><dd>{delivery}</dd></div>\n')
                append('  </dl>\n')
                for frame in frames:
                    if frame.event_sequence != expected_sequence:
                        continue
                    encoded_png = base64.b64encode(frame.png_bytes).decode("ascii")
                    append(
                        '  <img class="redacted-frame" '
                        f'width="{frame.width}" height="{frame.height}" '
                        f'src="data:image/png;base64,{encoded_png}" '
                        'alt="Redacted screenshot frame">\n'
                    )
                append('</li>\n')
            append('</ol>\n')
        append(_HTML_SUFFIX)
        return "".join(parts)

    @classmethod
    def from_json(cls, data: str | bytes) -> "OperationTimeline":
        """Load sanitized events from bounded JSON; reject any unknown shape or value."""

        if isinstance(data, bytes):
            if len(data) > MAX_JSON_BYTES:
                raise ValueError("operation timeline JSON exceeds the byte limit")
            try:
                source = data.decode("utf-8", errors="strict")
            except UnicodeDecodeError as exc:
                raise ValueError("operation timeline JSON must be UTF-8") from exc
        elif isinstance(data, str):
            try:
                encoded_data = data.encode("utf-8", errors="strict")
            except UnicodeEncodeError as exc:
                raise ValueError("operation timeline JSON must be valid Unicode") from exc
            if len(encoded_data) > MAX_JSON_BYTES:
                raise ValueError("operation timeline JSON exceeds the byte limit")
            source = data
        else:
            raise TypeError("operation timeline JSON must be str or bytes")

        try:
            payload = json.loads(
                source,
                object_pairs_hook=_reject_duplicate_keys,
                parse_constant=_reject_json_constant,
            )
        except (json.JSONDecodeError, RecursionError, ValueError) as exc:
            raise ValueError("operation timeline JSON is malformed") from exc
        if not isinstance(payload, Mapping):
            raise ValueError("operation timeline JSON has an unsupported envelope")
        schema_version = payload.get("version")
        if schema_version == SCHEMA_VERSION:
            allowed_envelopes = {
                _V4_ENVELOPE_FIELDS,
                _V4_ENVELOPE_FIELDS | {_LEGACY_V1_EVENT_COUNT_FIELD},
            }
        else:
            allowed_envelopes = {_ENVELOPE_FIELDS}
            if type(schema_version) is int and schema_version in {2, 3}:
                allowed_envelopes.add(_ENVELOPE_FIELDS | {_LEGACY_V1_EVENT_COUNT_FIELD})
        if frozenset(payload) not in allowed_envelopes:
            raise ValueError("operation timeline JSON has an unsupported envelope")
        if (payload.get("schema") != SCHEMA or type(schema_version) is not int or
                schema_version not in _SUPPORTED_SCHEMA_VERSIONS):
            raise ValueError("operation timeline schema or version is unsupported")
        raw_events = payload.get("events")
        if not isinstance(raw_events, list) or len(raw_events) > MAX_EVENTS:
            raise ValueError("operation timeline event list is invalid or too large")
        legacy_v1_event_count = 0
        if _LEGACY_V1_EVENT_COUNT_FIELD in payload:
            legacy_v1_event_count = payload[_LEGACY_V1_EVENT_COUNT_FIELD]
            if (type(legacy_v1_event_count) is not int or not 1 <= legacy_v1_event_count <= len(raw_events)):
                raise ValueError("legacy v1 event prefix is invalid")

        timeline = cls()
        timeline._version = schema_version
        timeline._legacy_v1_event_count = (
            len(raw_events) if schema_version == LEGACY_SCHEMA_VERSION else legacy_v1_event_count
        )
        for expected_sequence, raw_event in enumerate(raw_events, start=1):
            event = _event_from_mapping(
                raw_event,
                expected_sequence,
                schema_version,
                allow_legacy_unclassified=expected_sequence <= timeline._legacy_v1_event_count,
            )
            timeline._events.append(event)
        if schema_version == SCHEMA_VERSION:
            timeline._frames = _frames_from_mappings(payload.get("frames"), len(timeline._events))
        return timeline


def _validate_dimensions(width: int, height: int) -> None:
    if (type(width) is not int or type(height) is not int or
            not 1 <= width <= MAX_FRAME_DIMENSION or
            not 1 <= height <= MAX_FRAME_DIMENSION or
            width * height > MAX_FRAME_PIXELS):
        raise ValueError("frame dimensions are outside the supported bounds")


def _validate_mask_rectangles(
    mask_rectangles: tuple[tuple[int, int, int, int], ...] | list[tuple[int, int, int, int]],
    width: int,
    height: int,
) -> tuple[tuple[int, int, int, int], ...]:
    if type(mask_rectangles) not in {tuple, list}:
        raise ValueError("mask rectangles must be a bounded list or tuple")
    if not 1 <= len(mask_rectangles) <= MAX_MASK_RECTANGLES:
        raise ValueError("mask rectangle count is outside the supported bounds")
    validated: list[tuple[int, int, int, int]] = []
    for rectangle in mask_rectangles:
        if type(rectangle) not in {tuple, list} or len(rectangle) != 4:
            raise ValueError("each mask rectangle must contain four integers")
        x, y, rect_width, rect_height = rectangle
        if any(type(value) is not int for value in rectangle):
            raise ValueError("mask rectangle values must be integers")
        if (x < 0 or y < 0 or rect_width < 1 or rect_height < 1 or
                x + rect_width > width or y + rect_height > height):
            raise ValueError("mask rectangle is outside the frame")
        validated.append((x, y, rect_width, rect_height))
    return tuple(validated)


def _apply_opaque_masks(
    rgba_pixels: bytes,
    width: int,
    height: int,
    mask_rectangles: tuple[tuple[int, int, int, int], ...],
) -> bytes:
    """Return a masked copy; callers retain only the encoded PNG result."""

    masked = bytearray(rgba_pixels)
    for x, y, rect_width, rect_height in mask_rectangles:
        mask_row = _MASK_RGBA * rect_width
        for row in range(y, y + rect_height):
            start = (row * width + x) * 4
            masked[start:start + len(mask_row)] = mask_row
    return bytes(masked)


def _png_chunk(kind: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)


def _encode_png_rgba(width: int, height: int, rgba_pixels: bytes) -> bytes:
    if type(rgba_pixels) is not bytes or len(rgba_pixels) != width * height * 4:
        raise ValueError("RGBA pixel buffer has an invalid type or length")
    scanlines = b"".join(
        b"\x00" + rgba_pixels[row * width * 4:(row + 1) * width * 4]
        for row in range(height)
    )
    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return (
        _PNG_SIGNATURE
        + _png_chunk(b"IHDR", header)
        + _png_chunk(b"IDAT", zlib.compress(scanlines, level=9))
        + _png_chunk(b"IEND", b"")
    )


def _decode_png_rgba(png_bytes: bytes) -> tuple[int, int, bytes]:
    """Validate the minimal PNG form emitted here and return its RGBA pixels."""

    if (type(png_bytes) is not bytes or not 45 <= len(png_bytes) <= MAX_FRAME_PNG_BYTES or
            not png_bytes.startswith(_PNG_SIGNATURE)):
        raise ValueError("redacted PNG has an invalid signature or size")
    cursor = len(_PNG_SIGNATURE)
    chunks: list[tuple[bytes, bytes]] = []
    expected_chunk_kinds = (b"IHDR", b"IDAT", b"IEND")
    while cursor < len(png_bytes):
        if len(chunks) >= len(expected_chunk_kinds):
            raise ValueError("redacted PNG chunk structure is unsupported")
        if len(png_bytes) - cursor < 12:
            raise ValueError("redacted PNG has a truncated chunk")
        chunk_length = struct.unpack_from(">I", png_bytes, cursor)[0]
        chunk_end = cursor + 12 + chunk_length
        if chunk_end > len(png_bytes):
            raise ValueError("redacted PNG chunk exceeds its bounds")
        kind = png_bytes[cursor + 4:cursor + 8]
        if kind != expected_chunk_kinds[len(chunks)]:
            raise ValueError("redacted PNG chunk structure is unsupported")
        data = png_bytes[cursor + 8:cursor + 8 + chunk_length]
        if ((kind == b"IHDR" and chunk_length != 13) or
                (kind == b"IEND" and chunk_length != 0)):
            raise ValueError("redacted PNG header or end chunk is invalid")
        expected_crc = struct.unpack_from(">I", png_bytes, cursor + 8 + chunk_length)[0]
        if zlib.crc32(kind + data) & 0xFFFFFFFF != expected_crc:
            raise ValueError("redacted PNG chunk checksum is invalid")
        chunks.append((kind, data))
        cursor = chunk_end
    if cursor != len(png_bytes) or len(chunks) != len(expected_chunk_kinds):
        raise ValueError("redacted PNG chunk structure is unsupported")
    if len(chunks[0][1]) != 13 or chunks[2][1] != b"":
        raise ValueError("redacted PNG header or end chunk is invalid")
    width, height, bit_depth, color_type, compression, filtering, interlace = struct.unpack(
        ">IIBBBBB", chunks[0][1]
    )
    _validate_dimensions(width, height)
    if (bit_depth, color_type, compression, filtering, interlace) != (8, 6, 0, 0, 0):
        raise ValueError("redacted PNG format is unsupported")
    expected_size = height * (width * 4 + 1)
    decoder = zlib.decompressobj()
    try:
        scanlines = decoder.decompress(chunks[1][1], expected_size + 1)
        if len(scanlines) > expected_size or decoder.unconsumed_tail:
            raise ValueError("redacted PNG pixel data exceeds its bounds")
    except zlib.error as exc:
        raise ValueError("redacted PNG pixel data is invalid") from exc
    if (len(scanlines) != expected_size or not decoder.eof or
            decoder.unconsumed_tail or decoder.unused_data or
            any(scanlines[row * (width * 4 + 1)] != 0 for row in range(height))):
        raise ValueError("redacted PNG pixel data has an invalid shape")
    rgba_pixels = b"".join(
        scanlines[row * (width * 4 + 1) + 1:(row + 1) * (width * 4 + 1)]
        for row in range(height)
    )
    return width, height, rgba_pixels


def _valid_png_chunk_type(kind: bytes) -> bool:
    return (len(kind) == 4 and
            all(65 <= byte <= 90 or 97 <= byte <= 122 for byte in kind) and
            not (kind[2] & 0x20))


def _validate_discardable_text_chunk(data: bytes) -> None:
    separator = data.find(b"\x00", 0, 80)
    if separator < 1 or separator > 79:
        raise ValueError("source PNG text chunk is invalid")
    keyword = data[:separator]
    if (keyword[0] == 0x20 or keyword[-1] == 0x20 or b"  " in keyword or
            any(byte < 0x20 or byte == 0x7F for byte in keyword)):
        raise ValueError("source PNG text chunk is invalid")


def _validate_discardable_exif_chunk(data: bytes) -> None:
    """Validate a bounded classic TIFF eXIf chunk and reject pixel rotation."""

    if len(data) < 14:
        raise ValueError("source PNG eXIf chunk is invalid")
    if data[:2] == b"II":
        byte_order = "<"
    elif data[:2] == b"MM":
        byte_order = ">"
    else:
        raise ValueError("source PNG eXIf byte order is invalid")
    if struct.unpack_from(byte_order + "H", data, 2)[0] != 42:
        raise ValueError("source PNG eXIf TIFF header is invalid")

    field_sizes = {
        1: 1,   # BYTE
        2: 1,   # ASCII
        3: 2,   # SHORT
        4: 4,   # LONG
        5: 8,   # RATIONAL
        6: 1,   # SBYTE
        7: 1,   # UNDEFINED
        8: 2,   # SSHORT
        9: 4,   # SLONG
        10: 8,  # SRATIONAL
        11: 4,  # FLOAT
        12: 8,  # DOUBLE
        13: 4,  # IFD
    }
    ifd_offset = struct.unpack_from(byte_order + "I", data, 4)[0]
    if ifd_offset == 0:
        raise ValueError("source PNG eXIf directory is missing")
    seen_ifds: set[int] = set()
    orientation_seen = False
    while ifd_offset != 0:
        if (ifd_offset < 8 or ifd_offset in seen_ifds or
                len(seen_ifds) >= 256 or ifd_offset + 2 > len(data)):
            raise ValueError("source PNG eXIf directory offset is invalid")
        seen_ifds.add(ifd_offset)
        entry_count = struct.unpack_from(byte_order + "H", data, ifd_offset)[0]
        entries_start = ifd_offset + 2
        entries_end = entries_start + entry_count * 12
        if entries_end + 4 > len(data):
            raise ValueError("source PNG eXIf directory is truncated")

        for entry_index in range(entry_count):
            entry_offset = entries_start + entry_index * 12
            tag, field_type = struct.unpack_from(byte_order + "HH", data, entry_offset)
            value_count = struct.unpack_from(byte_order + "I", data, entry_offset + 4)[0]
            field_size = field_sizes.get(field_type)
            if field_size is None or value_count == 0:
                raise ValueError("source PNG eXIf field is invalid")
            value_size = field_size * value_count
            if value_size > 4:
                value_offset = struct.unpack_from(byte_order + "I", data, entry_offset + 8)[0]
                if (value_offset < 8 or value_offset + value_size > len(data)):
                    raise ValueError("source PNG eXIf value exceeds its bounds")

            if tag == 0x0112:
                if orientation_seen or field_type != 3 or value_count != 1:
                    raise ValueError("source PNG eXIf orientation field is invalid")
                orientation_seen = True
                if struct.unpack_from(byte_order + "H", data, entry_offset + 8)[0] != 1:
                    raise ValueError("source PNG eXIf orientation transform is unsupported")

        ifd_offset = struct.unpack_from(byte_order + "I", data, entries_end)[0]


def _paeth_predictor(left: int, above: int, upper_left: int) -> int:
    estimate = left + above - upper_left
    left_distance = abs(estimate - left)
    above_distance = abs(estimate - above)
    upper_left_distance = abs(estimate - upper_left)
    if left_distance <= above_distance and left_distance <= upper_left_distance:
        return left
    if above_distance <= upper_left_distance:
        return above
    return upper_left


def _decode_source_png_rgba(png_bytes: bytes) -> tuple[int, int, bytes]:
    """Decode a bounded RGB/RGBA PNG subset without retaining source metadata."""

    if (type(png_bytes) is not bytes or
            not len(_PNG_SIGNATURE) + 12 <= len(png_bytes) <= MAX_FRAME_PNG_BYTES or
            not png_bytes.startswith(_PNG_SIGNATURE)):
        raise ValueError("source PNG has an invalid signature or size")

    cursor = len(_PNG_SIGNATURE)
    chunk_count = 0
    saw_header = False
    saw_idat = False
    idat_closed = False
    saw_end = False
    saw_srgb = False
    saw_exif = False
    width = height = color_type = None
    compressed = bytearray()

    while cursor < len(png_bytes):
        chunk_count += 1
        if chunk_count > _MAX_SOURCE_PNG_CHUNKS:
            raise ValueError("source PNG has too many chunks")
        if len(png_bytes) - cursor < 12:
            raise ValueError("source PNG has a truncated chunk")
        chunk_length = struct.unpack_from(">I", png_bytes, cursor)[0]
        chunk_end = cursor + 12 + chunk_length
        if chunk_end > len(png_bytes):
            raise ValueError("source PNG chunk exceeds its bounds")
        kind = png_bytes[cursor + 4:cursor + 8]
        if not _valid_png_chunk_type(kind):
            raise ValueError("source PNG chunk type is invalid")
        data_start = cursor + 8
        data_end = data_start + chunk_length
        data = png_bytes[data_start:data_end]
        expected_crc = struct.unpack_from(">I", png_bytes, data_end)[0]
        if zlib.crc32(kind + data) & 0xFFFFFFFF != expected_crc:
            raise ValueError("source PNG chunk checksum is invalid")

        if not saw_header:
            if kind != b"IHDR" or chunk_length != 13:
                raise ValueError("source PNG header or chunk order is invalid")
            width, height, bit_depth, color_type, compression, filtering, interlace = struct.unpack(
                ">IIBBBBB", data
            )
            _validate_dimensions(width, height)
            if (bit_depth, color_type, compression, filtering, interlace) not in {
                (8, 2, 0, 0, 0),
                (8, 6, 0, 0, 0),
            }:
                raise ValueError("source PNG format is unsupported")
            saw_header = True
        elif kind == b"IDAT":
            if idat_closed:
                raise ValueError("source PNG IDAT chunks are not consecutive")
            saw_idat = True
            if len(compressed) + chunk_length > MAX_FRAME_PNG_BYTES:
                raise ValueError("source PNG compressed data exceeds its bounds")
            compressed.extend(data)
        elif kind == b"tEXt":
            if saw_idat:
                idat_closed = True
            _validate_discardable_text_chunk(data)
        elif kind == b"sRGB":
            if saw_idat or idat_closed or saw_srgb or len(data) != 1 or data[0] > 3:
                raise ValueError("source PNG sRGB chunk is invalid or out of order")
            saw_srgb = True
        elif kind == b"eXIf":
            if saw_idat or idat_closed or saw_exif:
                raise ValueError("source PNG eXIf chunk is invalid or out of order")
            _validate_discardable_exif_chunk(data)
            saw_exif = True
        elif kind == b"IEND":
            if not saw_idat or chunk_length != 0:
                raise ValueError("source PNG end chunk or order is invalid")
            saw_end = True
            cursor = chunk_end
            if cursor != len(png_bytes):
                raise ValueError("source PNG has trailing data")
            break
        else:
            # Other color transforms and unknown ancillary/critical chunks are
            # rejected instead of silently changing pixel interpretation.
            raise ValueError("source PNG chunk form is unsupported")
        cursor = chunk_end

    if not saw_header or not saw_idat or not saw_end or width is None or height is None or color_type is None:
        raise ValueError("source PNG structure is incomplete")

    bytes_per_pixel = 3 if color_type == 2 else 4
    stride = width * bytes_per_pixel
    expected_size = height * (stride + 1)
    decoder = zlib.decompressobj()
    try:
        scanlines = decoder.decompress(bytes(compressed), expected_size + 1)
    except zlib.error as exc:
        raise ValueError("source PNG pixel data is invalid") from exc
    if (len(scanlines) != expected_size or not decoder.eof or
            decoder.unconsumed_tail or decoder.unused_data):
        raise ValueError("source PNG pixel data has an invalid size or stream")

    rgba_pixels = bytearray(width * height * 4)
    previous = bytearray(stride)
    source_offset = 0
    for row_index in range(height):
        filter_type = scanlines[source_offset]
        source_offset += 1
        if filter_type > 4:
            raise ValueError("source PNG uses an unsupported row filter")
        filtered_row = scanlines[source_offset:source_offset + stride]
        source_offset += stride
        if filter_type == 0:
            row = bytearray(filtered_row)
        else:
            row = bytearray(stride)
            for index, filtered_byte in enumerate(filtered_row):
                left = row[index - bytes_per_pixel] if index >= bytes_per_pixel else 0
                above = previous[index]
                upper_left = previous[index - bytes_per_pixel] if index >= bytes_per_pixel else 0
                if filter_type == 1:
                    predictor = left
                elif filter_type == 2:
                    predictor = above
                elif filter_type == 3:
                    predictor = (left + above) // 2
                else:
                    predictor = _paeth_predictor(left, above, upper_left)
                row[index] = (filtered_byte + predictor) & 0xFF

        row_start = row_index * width * 4
        if color_type == 6:
            rgba_pixels[row_start:row_start + stride] = row
        else:
            for pixel_index in range(width):
                rgb_start = pixel_index * 3
                rgba_start = row_start + pixel_index * 4
                rgba_pixels[rgba_start:rgba_start + 3] = row[rgb_start:rgb_start + 3]
                rgba_pixels[rgba_start + 3] = 0xFF
        previous = row

    return width, height, bytes(rgba_pixels)


def _frame_as_dict(frame: TimelineFrame) -> dict[str, Any]:
    return {
        "event_sequence": frame.event_sequence,
        "width": frame.width,
        "height": frame.height,
        "mask_rectangles": [list(rectangle) for rectangle in frame.mask_rectangles],
        "png_base64": base64.b64encode(frame.png_bytes).decode("ascii"),
    }


def _validate_frame_pixels(
    width: int,
    height: int,
    mask_rectangles: tuple[tuple[int, int, int, int], ...],
    png_bytes: bytes,
) -> None:
    decoded_width, decoded_height, rgba_pixels = _decode_png_rgba(png_bytes)
    if (decoded_width, decoded_height) != (width, height):
        raise ValueError("redacted PNG dimensions do not match the frame record")
    for x, y, rect_width, rect_height in mask_rectangles:
        expected_mask_row = _MASK_RGBA * rect_width
        for row in range(y, y + rect_height):
            start = (row * decoded_width + x) * 4
            if rgba_pixels[start:start + len(expected_mask_row)] != expected_mask_row:
                raise ValueError("declared mask rectangle is not fully masked")


def _validate_frame_record(frame: TimelineFrame, event_count: int) -> TimelineFrame:
    if type(frame) is not TimelineFrame:
        raise ValueError("timeline frame record is invalid")
    if type(frame.event_sequence) is not int or not 1 <= frame.event_sequence <= event_count:
        raise ValueError("frame event sequence does not identify an existing event")
    _validate_dimensions(frame.width, frame.height)
    masks = _validate_mask_rectangles(frame.mask_rectangles, frame.width, frame.height)
    if type(frame.png_bytes) is not bytes or len(frame.png_bytes) > MAX_FRAME_PNG_BYTES:
        raise ValueError("redacted PNG exceeds the per-frame byte limit")
    _validate_frame_pixels(frame.width, frame.height, masks, frame.png_bytes)
    return frame


def _validate_frame_collection(
    frames: list[TimelineFrame] | tuple[TimelineFrame, ...],
    event_count: int,
) -> tuple[TimelineFrame, ...]:
    if len(frames) > MAX_TIMELINE_FRAMES:
        raise ValueError("operation timeline frame list is invalid or too large")
    validated = tuple(sorted(
        (_validate_frame_record(frame, event_count) for frame in frames),
        key=lambda frame: frame.event_sequence,
    ))
    if len({frame.event_sequence for frame in validated}) != len(validated):
        raise ValueError("timeline frame event association is duplicated")
    if sum(len(frame.png_bytes) for frame in validated) > MAX_TOTAL_FRAME_BYTES:
        raise ValueError("redacted frames exceed the aggregate byte limit")
    return validated


def _frames_from_mappings(raw_frames: Any, event_count: int) -> list[TimelineFrame]:
    if type(raw_frames) is not list or len(raw_frames) > MAX_TIMELINE_FRAMES:
        raise ValueError("operation timeline frame list is invalid or too large")
    frames: list[TimelineFrame] = []
    previous_sequence = 0
    aggregate_bytes = 0
    for raw_frame in raw_frames:
        if type(raw_frame) is not dict or set(raw_frame) != {
            "event_sequence", "width", "height", "mask_rectangles", "png_base64",
        }:
            raise ValueError("timeline frame has an unsupported shape")
        event_sequence = raw_frame["event_sequence"]
        width = raw_frame["width"]
        height = raw_frame["height"]
        if type(event_sequence) is not int or event_sequence <= previous_sequence:
            raise ValueError("timeline frame sequence must be unique and ordered")
        if event_sequence > event_count:
            raise ValueError("frame event sequence does not identify an existing event")
        previous_sequence = event_sequence
        _validate_dimensions(width, height)
        raw_masks = raw_frame["mask_rectangles"]
        if type(raw_masks) is not list:
            raise ValueError("timeline frame mask list is invalid")
        masks = _validate_mask_rectangles(raw_masks, width, height)
        encoded_png = raw_frame["png_base64"]
        max_base64_length = 4 * ((MAX_FRAME_PNG_BYTES + 2) // 3)
        if type(encoded_png) is not str or not 1 <= len(encoded_png) <= max_base64_length:
            raise ValueError("timeline frame PNG encoding exceeds its bounds")
        try:
            png_bytes = base64.b64decode(encoded_png, validate=True)
        except (ValueError, binascii.Error) as exc:
            raise ValueError("timeline frame PNG encoding is invalid") from exc
        if base64.b64encode(png_bytes).decode("ascii") != encoded_png:
            raise ValueError("timeline frame PNG encoding is not canonical")
        frame = TimelineFrame(event_sequence, width, height, masks, png_bytes)
        aggregate_bytes += len(frame.png_bytes)
        if aggregate_bytes > MAX_TOTAL_FRAME_BYTES:
            raise ValueError("redacted frames exceed the aggregate byte limit")
        frames.append(frame)
    return frames


def _make_event(
    *,
    sequence: int,
    operation_path: str,
    call_kind: str,
    step_kind: str,
    duration_ms: int,
    state: str,
    action: str | None,
    failure_kind: str | None,
    require_failure_kind: bool = False,
    result_classification: str | None = None,
    tool_reported_delivery: str | None = None,
) -> TimelineEvent:
    if type(sequence) is not int or not 1 <= sequence <= MAX_EVENTS:
        raise ValueError("sequence is outside the supported range")
    if type(operation_path) is not str or operation_path not in _OPERATION_PATHS:
        raise ValueError("operation_path is unsupported")
    if type(call_kind) is not str or type(step_kind) is not str or type(state) is not str:
        raise ValueError("enum fields must be strings")
    if action is not None and type(action) is not str:
        raise ValueError("action must be a string enum")
    if call_kind not in _CALL_KINDS:
        raise ValueError("call_kind is unsupported")
    if step_kind not in _STEP_KINDS:
        raise ValueError("step_kind is unsupported")
    if type(duration_ms) is not int or not 0 <= duration_ms <= MAX_DURATION_MS:
        raise ValueError("duration_ms is outside the supported range")
    if state not in _STATES:
        raise ValueError("state is unsupported")
    if failure_kind is not None:
        if type(failure_kind) is not str or failure_kind not in _FAILURE_KINDS:
            raise ValueError("failure_kind is unsupported")
        if state != "transport_raised":
            raise ValueError("failure_kind is only valid for raised transports")
    elif require_failure_kind and state == "transport_raised":
        raise ValueError("raised transports require a fixed failure_kind")
    if result_classification is not None:
        if type(result_classification) is not str or result_classification not in _RESULT_CLASSIFICATIONS:
            raise ValueError("result_classification is unsupported")
        if operation_path not in {_COMPUTER_OPERATION_PATH, _NATIVE_MCP_OPERATION_PATH}:
            raise ValueError("tool result classification is unsupported for this operation path")
        if state != "transport_returned":
            raise ValueError("tool result classification is only valid for returned transports")
    if tool_reported_delivery is not None:
        if type(tool_reported_delivery) is not str or tool_reported_delivery not in _TOOL_REPORTED_DELIVERIES:
            raise ValueError("tool_reported_delivery is unsupported")
        if result_classification not in {"tool_reported_error", "tool_reported_delivery"}:
            raise ValueError("tool_reported_delivery requires tool-reported result evidence")
    if result_classification == "tool_reported_delivery" and tool_reported_delivery is None:
        raise ValueError("tool-reported delivery classification requires a delivery value")
    if result_classification == "no_delivery_evidence" and tool_reported_delivery is not None:
        raise ValueError("delivery evidence conflicts with the no-evidence classification")
    if operation_path == _BROWSER_OPERATION_PATH:
        if call_kind == "action" and step_kind not in {"action", "navigate"}:
            raise ValueError("action calls must belong to action steps")
        if step_kind == "navigate":
            if call_kind != "action" or action != "navigate":
                raise ValueError("navigation events require the fixed navigate action enum")
        elif step_kind == "action":
            if action not in (_BROWSER_ACTIONS - {"navigate"}):
                raise ValueError("action step requires a supported action enum")
        elif action is not None:
            raise ValueError("only action steps may include an action enum")
    elif operation_path == _COMPUTER_OPERATION_PATH:
        if call_kind != "action" or step_kind != "action" or action not in _COMPUTER_ACTIONS:
            raise ValueError("computer-use events require a supported action enum")
    else:
        expected_kinds = NATIVE_MCP_OPERATION_KINDS.get(action)
        if expected_kinds is None or (call_kind, step_kind) != expected_kinds:
            raise ValueError("native MCP event kind does not match its fixed tool enum")
    return TimelineEvent(
        sequence=sequence,
        call_kind=call_kind,
        step_kind=step_kind,
        duration_ms=duration_ms,
        state=state,
        action=action,
        operation_path=operation_path,
        failure_kind=failure_kind,
        result_classification=result_classification,
        tool_reported_delivery=tool_reported_delivery,
    )


def _event_from_mapping(
    raw_event: Any,
    expected_sequence: int,
    schema_version: int,
    *,
    allow_legacy_unclassified: bool = False,
) -> TimelineEvent:
    if not isinstance(raw_event, Mapping):
        raise ValueError("timeline event must be an object")
    keys = set(raw_event)
    if schema_version >= 3:
        optional_fields = _V3_OPTIONAL_FIELDS
    elif schema_version == PREVIOUS_SCHEMA_VERSION:
        optional_fields = _OPTIONAL_FIELDS
    else:
        optional_fields = frozenset({"action"})
    if not _BASE_FIELDS <= keys or keys - (_BASE_FIELDS | optional_fields):
        raise ValueError("timeline event has an unsupported shape")
    for key in ("sequence", "duration_ms"):
        if type(raw_event.get(key)) is not int:
            raise ValueError("timeline numeric fields must be integers")
    for key in ("operation_path", "call_kind", "step_kind", "state"):
        if type(raw_event.get(key)) is not str:
            raise ValueError("timeline enum fields must be strings")
    if raw_event["sequence"] != expected_sequence:
        raise ValueError("timeline sequence must be contiguous and ordered")
    if "action" in raw_event and type(raw_event["action"]) is not str:
        raise ValueError("timeline action must be a string enum")
    if "failure_kind" in raw_event and type(raw_event["failure_kind"]) is not str:
        raise ValueError("timeline failure_kind must be a string enum")
    for key in ("result_classification", "tool_reported_delivery"):
        if key in raw_event and type(raw_event[key]) is not str:
            raise ValueError(f"timeline {key} must be a string enum")
    if allow_legacy_unclassified and (
        {"failure_kind", "result_classification", "tool_reported_delivery"} & keys
    ):
        raise ValueError("legacy v1 events cannot contain fields added by newer schemas")
    return _make_event(
        sequence=raw_event["sequence"],
        operation_path=raw_event["operation_path"],
        call_kind=raw_event["call_kind"],
        step_kind=raw_event["step_kind"],
        duration_ms=raw_event["duration_ms"],
        state=raw_event["state"],
        action=raw_event.get("action"),
        failure_kind=raw_event.get("failure_kind"),
        require_failure_kind=(schema_version >= PREVIOUS_SCHEMA_VERSION and not allow_legacy_unclassified),
        result_classification=raw_event.get("result_classification"),
        tool_reported_delivery=raw_event.get("tool_reported_delivery"),
    )


def _escape_html_text(value: str) -> str:
    """Escape dynamic text for HTML text and quoted attribute contexts."""

    return escape(value, quote=True)


def transport_failure_kind(error: BaseException) -> str:
    """Return a fixed category without inspecting or retaining exception details."""

    if isinstance(error, TimeoutError):
        return "timeout"
    if isinstance(error, Exception):
        return "transport_error"
    return "interrupted"


def _reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON object key")
        result[key] = value
    return result


def _reject_json_constant(value: str) -> None:
    raise ValueError(f"unsupported JSON constant: {value}")
