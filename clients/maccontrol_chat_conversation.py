"""Find one chat conversation by its exact name, open it, and optionally leave a draft.

The workflow looks at the window the way a person does. It clicks the search
field it can see, types the name only while Accessibility confirms that field
is focused, waits until the results stop changing, and opens a result only when
exactly one shows exactly that name and the end of the list is visible. It then
checks the title of the opened conversation before it writes a draft into an
empty message field of that same window.

It never sends: it presses no key, clicks no send button, and stops at the
draft. Opening a conversation can mark its messages as read, so callers must
have the user's permission to open that conversation. Text recognition is only
a reading of pixels, and its confidence value is low even for correct Chinese
names, so the same name must be read in three places (search field, result, and
title) instead of relying on that value.

The caller injects a tools/call transport bound to an already initialized MCP
session. Every step works on a background window that is fully visible to
capture; a Stage Manager thumbnail stops the workflow before any input.

Some apps, such as LINE, keep result rows that Accessibility cannot read, so the
server refuses to click them: it cannot rule out a password field there. Only
with ``allow_unreadable_result_click`` is the one proven result then clicked by
its position in the picture, without that check. No other click does this.

Icons beside a title can be read as letters of the same line. With ``title_role``
the picture only has to show the name inside that line, but the Accessibility
control of that role beside the search field must then have exactly that name.

Results hold only fixed words, counts, and booleans, never names or message text.
"""

from __future__ import annotations

import asyncio
import json
import math
import re
import time
import unicodedata
from collections.abc import Callable, Generator, Mapping
from dataclasses import dataclass
from typing import Any

from clients.maccontrol_computer import AsyncToolsCallTransport, ToolsCallTransport
from clients.maccontrol_native_app_workflow import _reply, _Reply


FIND_TOOL = "mac_find"
TREE_TOOL = "mac_ui_tree"
WINDOW_TOOL = "mac_window"
CAPTURE_TOOL = "mac_screenshot_markup"
MOUSE_TOOL = "mac_mouse"
VISUAL_TOOL = "mac_computer_use"
TYPE_TOOL = "mac_type_text"
ACTION_TOOL = "mac_ax_action"

DRAFT_READY = "draft_ready"
OPENED = "opened"
STOPPED = "stopped"
OUTCOME_UNKNOWN = "outcome_unknown"
CANCELLED = "cancelled"

_MAX_NAME_UTF16_UNITS = 100
_MAX_DRAFT_UTF16_UNITS = 2_000
_MAX_LOCATOR_CHARS = 200
_MAX_FIND_MATCHES = 50
# The server returns at most this many text candidates, so a full list may be missing some.
_MAX_TEXT_CANDIDATES = 100
_MIN_CONFIDENCE = 0.25
_MIN_STABLE_CAPTURES = 3
_POLL_SECONDS = 0.4
_FOCUS_ATTEMPTS = 3
# Deep enough for the controls beside the search field, without reading list rows or messages.
_TITLE_TREE_DEPTH = 2
_MAX_SCREEN_POINT = 1_000_000
# Some apps keep an invisible helper window of about one point beside the real one.
_MIN_WINDOW_POINTS = 100
# A row can be read as one line, such as a name followed by its time.
_ROW_TIME = re.compile(r"\d|今天|昨天|前天|上午|下午|星期|[週周][一二三四五六日]|"
                       r"\b(?:today|yesterday|now|am|pm|mon|tue|wed|thu|fri|sat|sun)", re.IGNORECASE)
_JOINED_TIME = re.compile(r"\d{1,2}[:/.月-]\d|今天|昨天|前天|上午|下午|星期|[週周][一二三四五六日]|today|yesterday",
                          re.IGNORECASE)
# These say that the list on screen is not all of it.
_MORE_RESULTS = re.compile(r"(?:顯示|查看|檢視|显示)(?:更多|全部).*|更多.*|"
                           r"(?:show|see|view|load) (?:more|all)\b.*|more", re.IGNORECASE)
_ROLE_PATTERN = re.compile(r"AX[A-Za-z][A-Za-z0-9]*", re.ASCII)
_REF_PATTERN = re.compile(r"[A-Za-z0-9_-]{1,64}\.[1-9][0-9]{0,8}", re.ASCII)


_UNREADABLE_POINT = "UNREADABLE_POINT"


class ChatConversationInputError(ValueError):
    """The caller supplied an invalid argument; no tool was called."""


@dataclass(frozen=True)
class ChatConversationResult:
    """What happened, without the conversation name or any message text.

    ``conversation_opened`` and ``draft_written`` are None when the outcome of
    that step is unknown, and the status is then never ``stopped``. ``search_text_left`` says the name may still be in the
    search field; the results stay on screen so the user can choose.
    ``unchecked_result_click`` says the result was clicked, or may have been,
    without the server's password field check.
    """

    status: str
    reason: str | None = None
    error_code: str | None = None
    match_count: int | None = None
    search_text_left: bool = False
    conversation_opened: bool | None = False
    title_verified: bool = False
    draft_written: bool | None = False
    unchecked_result_click: bool = False
    sent: bool = False

    def as_dict(self) -> dict[str, Any]:
        return {name: getattr(self, name) for name in self.__dataclass_fields__}


@dataclass(frozen=True)
class _Request:
    app: str
    conversation: str
    draft: str | None
    search_role: str
    search_label: str
    search_placeholder: str
    composer_role: str
    composer_label: str | None
    title_role: str | None
    allow_unreadable_elements: bool
    allow_unreadable_result_click: bool
    results_timeout_seconds: float
    settle_seconds: float
    request_timeout_seconds: float
    cancelled: Callable[[], bool] | None


@dataclass
class _Progress:
    match_count: int | None = None
    search_text_left: bool = False
    conversation_opened: bool | None = False
    title_verified: bool = False
    draft_written: bool | None = False
    unchecked_result_click: bool = False

    def result(self, status: str, reason: str | None = None,
               error_code: str | None = None) -> ChatConversationResult:
        return ChatConversationResult(status=status, reason=reason, error_code=error_code, **vars(self))


@dataclass(frozen=True)
class _Call:
    tool: str
    arguments: Mapping[str, Any]
    changes_app: bool = False


@dataclass(frozen=True)
class _Pause:
    seconds: float


class _Stop(Exception):
    def __init__(self, reason: str, *, error_code: str | None = None, status: str = STOPPED) -> None:
        super().__init__(reason)
        self.reason = reason
        self.error_code = error_code
        self.status = status


@dataclass(frozen=True)
class _Text:
    text: str
    x: int
    y: int
    width: int
    height: int
    confidence: float

    @property
    def right(self) -> int:
        return self.x + self.width

    @property
    def bottom(self) -> int:
        return self.y + self.height

    @property
    def center(self) -> tuple[int, int]:
        return self.x + self.width // 2, self.y + self.height // 2


@dataclass(frozen=True)
class _Capture:
    screenshot_id: str
    window_ref: str
    surface: tuple[Any, ...]
    width: int
    height: int
    texts: tuple[_Text, ...]


_Steps = Generator[Any, Any, Any]


def _normalized(value: str) -> str:
    """Full- and half-width forms and runs of spaces read the same; letter case does not."""

    return " ".join(unicodedata.normalize("NFKC", value).split())


def _exact_text(name: str, value: Any, limit: int, *, newlines: bool = False) -> str:
    if type(value) is not str or not value or value != value.strip():
        raise ChatConversationInputError(f"{name} must be non-empty text without edge whitespace")
    try:
        units = len(value.encode("utf-16-le")) // 2
    except UnicodeEncodeError:
        raise ChatConversationInputError(f"{name} must be valid Unicode text") from None
    if units > limit:
        raise ChatConversationInputError(f"{name} is too long")
    if any(unicodedata.category(character) == "Cc" and not (newlines and character == "\n")
           for character in value):
        raise ChatConversationInputError(f"{name} must not contain control characters")
    return value


def _seconds(name: str, value: Any, minimum: float, maximum: float) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ChatConversationInputError(f"{name} must be a number of seconds")
    try:
        number = float(value)
    except OverflowError:
        number = math.inf
    if not math.isfinite(number) or not minimum <= number <= maximum:
        raise ChatConversationInputError(f"{name} must be from {minimum:g} to {maximum:g}")
    return number


def _request(transport: Any, *, app: Any, conversation: Any, draft: Any, search_role: Any,
             search_label: Any, search_placeholder: Any, composer_role: Any, composer_label: Any, title_role: Any,
             allow_unreadable_elements: Any, allow_unreadable_result_click: Any,
             results_timeout_seconds: Any, settle_seconds: Any,
             request_timeout_seconds: Any, cancelled: Any) -> _Request:
    if not callable(transport):
        raise ChatConversationInputError("transport must be a callable for an existing MCP session")
    for name, role in (("search_role", search_role), ("composer_role", composer_role), ("title_role", title_role)):
        if name == "title_role" and role is None:
            continue
        if type(role) is not str or _ROLE_PATTERN.fullmatch(role) is None:
            raise ChatConversationInputError(f"{name} must be an exact AX role name")
    for name, allowed in (("allow_unreadable_elements", allow_unreadable_elements),
                          ("allow_unreadable_result_click", allow_unreadable_result_click)):
        if type(allowed) is not bool:
            raise ChatConversationInputError(f"{name} must be a boolean")
    if cancelled is not None and not callable(cancelled):
        raise ChatConversationInputError("cancelled must be a callable when provided")
    label = _exact_text("search_label", search_label, _MAX_LOCATOR_CHARS)
    timeout = _seconds("results_timeout_seconds", results_timeout_seconds, 2, 60)
    settle = _seconds("settle_seconds", settle_seconds, 1, 10)
    if settle >= timeout:
        raise ChatConversationInputError("settle_seconds must be shorter than results_timeout_seconds")
    return _Request(
        app=_exact_text("app", app, _MAX_LOCATOR_CHARS),
        conversation=_exact_text("conversation", conversation, _MAX_NAME_UTF16_UNITS),
        draft=None if draft is None else _exact_text("draft", draft, _MAX_DRAFT_UTF16_UNITS, newlines=True),
        search_role=search_role,
        search_label=label,
        search_placeholder=(label if search_placeholder is None else
                            _exact_text("search_placeholder", search_placeholder, _MAX_LOCATOR_CHARS)),
        composer_role=composer_role,
        composer_label=(None if composer_label is None else
                        _exact_text("composer_label", composer_label, _MAX_LOCATOR_CHARS)),
        title_role=title_role,
        allow_unreadable_elements=allow_unreadable_elements,
        allow_unreadable_result_click=allow_unreadable_result_click,
        results_timeout_seconds=timeout,
        settle_seconds=settle,
        request_timeout_seconds=_seconds("request_timeout_seconds", request_timeout_seconds, 1, 60),
        cancelled=cancelled,
    )


def _is_cancelled(request: _Request) -> bool:
    if request.cancelled is None:
        return False
    try:
        return bool(request.cancelled())
    except BaseException:
        return True


# --- Reading responses -------------------------------------------------------


def _without_images(raw: Any) -> Any:
    """Drop the picture at once; only the recognized text and its position are used."""

    if not isinstance(raw, Mapping):
        return raw
    if isinstance(raw.get("result"), Mapping):
        raw = raw["result"]
    content = raw.get("content")
    if not isinstance(content, list):
        return raw
    kept = [block for block in content if not (isinstance(block, Mapping) and block.get("type") == "image")]
    return {**raw, "content": kept}


def _shows_thumbnail_only(raw: Any) -> bool:
    try:
        error = json.loads(raw["content"][0]["text"])["error"]
        return error["code"] == "ACTION_UNSUPPORTED" and any(
            words in error["message"] for words in ("do not prove the full", "did not return a full-window"))
    except (KeyError, IndexError, TypeError, ValueError, RecursionError):
        return False


def _point_is_unreadable(raw: Any) -> bool:
    """True only when the server clicked nothing because it cannot read what is at the point."""

    try:
        raw = raw.get("result", raw)
        error = json.loads(raw["content"][0]["text"])["error"]
        return (error["code"] == "APP_UNRESPONSIVE" and error["delivered"] is False and
                error["message"].startswith("An element that Accessibility cannot read may be at the screenshot point"))
    except (KeyError, IndexError, TypeError, ValueError, AttributeError, RecursionError):
        return False


def _is_count(value: Any, *, minimum: int) -> bool:
    return type(value) is int and minimum <= value <= 65_536


def _capture_result(data: Mapping[str, Any]) -> _Capture | None:
    """Return None for a frame that changed while it was read; raise when it cannot be trusted."""

    invalid = _Stop("screenshot_invalid")
    width, height, frame = data.get("width"), data.get("height"), data.get("window_frame")
    screenshot_id, items = data.get("screenshot_id"), data.get("recognized_text_candidates")
    if (data.get("background") is not True or data.get("full_resolution") is not True or
            data.get("ocr") is not True or data.get("coordinate_space") != "window" or
            not _is_count(width, minimum=1) or not _is_count(height, minimum=1) or
            type(data.get("window_id")) is not int or type(screenshot_id) is not str or not screenshot_id or
            not isinstance(frame, Mapping) or type(items) is not list):
        raise invalid
    edges = tuple(frame.get(key) for key in ("x", "y", "width", "height"))
    if any(isinstance(edge, bool) or not isinstance(edge, (int, float)) or
           not -_MAX_SCREEN_POINT <= edge <= _MAX_SCREEN_POINT for edge in edges):
        raise invalid
    window_ref = data.get("window")
    if type(window_ref) is not str or _REF_PATTERN.fullmatch(window_ref) is None:
        # Without it, fields could belong to another window of the same app.
        raise _Stop("window_not_identified")
    if len(items) >= _MAX_TEXT_CANDIDATES:
        raise _Stop("too_much_text_on_screen")
    texts = []
    for item in items:
        bounds = item.get("bounds") if isinstance(item, Mapping) else None
        if (not isinstance(bounds, Mapping) or type(item.get("text")) is not str or
                item.get("screenshot_id") != screenshot_id or type(item.get("text_truncated")) is not bool):
            raise invalid
        x, y, w, h = (bounds.get(key) for key in ("x", "y", "width", "height"))
        confidence = item.get("confidence")
        if (not _is_count(x, minimum=0) or not _is_count(y, minimum=0) or
                not _is_count(w, minimum=1) or not _is_count(h, minimum=1) or
                x + w > width or y + h > height or
                isinstance(confidence, bool) or not isinstance(confidence, (int, float)) or
                not 0 <= confidence <= 1):
            raise invalid
        # A shortened reading can never prove an exact name.
        text = "" if item["text_truncated"] else _normalized(item["text"])
        texts.append(_Text(text, x, y, w, h, float(confidence)))
    if data.get("changed_during_capture") is not False:
        return None
    surface = (data["window_id"], width, height, *edges)
    return _Capture(screenshot_id, window_ref, surface, width, height, tuple(texts))


def _visual_screenshot_id(data: Mapping[str, Any], surface: tuple[Any, ...]) -> str:
    """The visual tool has its own screenshot IDs; its picture must be of the same window, place, and size."""

    frame, screenshot_id = data.get("window_frame"), data.get("screenshot_id")
    edges = tuple(frame.get(key) for key in ("x", "y", "width", "height")) if isinstance(frame, Mapping) else ()
    if (data.get("window_id"), data.get("width"), data.get("height"), *edges) != surface:
        raise _Stop("window_changed")
    if (data.get("background") is not True or data.get("full_resolution") is not True or
            data.get("coordinate_space") != "image_pixels_top_left" or
            type(screenshot_id) is not str or not screenshot_id):
        raise _Stop("screenshot_invalid")
    return screenshot_id


def _window_to_capture(data: Mapping[str, Any], request: _Request, window_id: int | None) -> tuple[str, int]:
    """Name the one real window; the server refuses to choose when an app also has helper windows."""

    windows = data.get("windows")
    if data.get("complete") is not True or data.get("truncated") is not False or type(windows) is not list:
        raise _Stop("window_list_incomplete")
    found = []
    for window in windows:
        frame = window.get("frame") if isinstance(window, Mapping) else None
        if not isinstance(window, Mapping) or window.get("app") != request.app:
            raise _Stop("window_list_invalid")
        if window_id is not None:
            if window.get("window_id") == window_id:
                found.append(window)
            continue
        sides = [frame.get("width"), frame.get("height")] if isinstance(frame, Mapping) else [None]
        if any(isinstance(side, bool) or not isinstance(side, (int, float)) for side in sides):
            raise _Stop("window_list_invalid")
        if min(sides) >= _MIN_WINDOW_POINTS and window.get("minimized") is not True:
            found.append(window)
    if len(found) != 1:
        raise _Stop("window_ambiguous" if found else "window_not_found" if window_id is None else "window_changed")
    ref, number = found[0].get("ref"), found[0].get("window_id")
    if type(ref) is not str or _REF_PATTERN.fullmatch(ref) is None or type(number) is not int:
        raise _Stop("window_not_identified")
    return ref, number


def _find_matches(data: Mapping[str, Any], request: _Request) -> list[Mapping[str, Any]]:
    complete, stopped_by = data.get("complete"), data.get("stopped_by")
    skipped_only = (request.allow_unreadable_elements and complete is False and stopped_by == "read_error" and
                    data.get("only_unreadable_elements") is True)
    if data.get("app") != request.app:
        raise _Stop("app_mismatch")
    matches = data.get("matches")
    if type(matches) is not list or any(
            not isinstance(match, Mapping) or
            any(match.get(key) is not None and type(match.get(key)) is not str for key in ("title", "description"))
            for match in matches):
        raise _Stop("accessibility_result_invalid")
    if not skipped_only and (complete is not True or stopped_by is not None):
        raise _Stop("accessibility_search_incomplete")
    return matches


# --- Reading the picture -----------------------------------------------------


def _search_anchor(capture: _Capture, placeholder: str) -> _Text:
    """The empty search field shows its placeholder in the upper left of the window."""

    wanted = _normalized(placeholder)
    found = [text for text in capture.texts if text.text == wanted and
             text.center[0] <= capture.width * 0.65 and text.center[1] <= capture.height * 0.45]
    if not found:
        raise _Stop("search_field_not_visible")
    if len(found) > 1:
        raise _Stop("search_field_ambiguous")
    return found[0]


def _in_header(text: _Text, anchor: _Text) -> bool:
    return text.center[1] <= anchor.bottom + anchor.height


def _list_texts(capture: _Capture, anchor: _Text) -> list[_Text]:
    return [text for text in capture.texts if text.x < anchor.right and text.y >= anchor.bottom]


def _possible_matches(texts: list[_Text], name: str) -> list[_Text]:
    """Rows with exactly this name, plus rows that may be it with the row's time read into the same line."""

    def matches(text: str) -> bool:
        rest = text[len(name):]
        return text.startswith(name) and (
            not rest or (rest.startswith(" ") and _ROW_TIME.search(rest) is not None) or
            _JOINED_TIME.match(rest) is not None)
    return [text for text in texts if matches(text.text)]


def _is_row_title(texts: list[_Text], match: _Text) -> bool:
    """A message preview sits close below its row's name; a name starts its row."""

    column = [text for text in texts if text is not match and text.x < match.right and match.x < text.right]
    above = [match.y - text.bottom for text in column if text.center[1] < match.y]
    below = [text.y - match.bottom for text in column if text.center[1] > match.bottom]
    if not above:
        return True
    if not below:
        return min(above) >= match.height
    return min(above) > 1.25 * max(min(below), 0)


def _list_was_filtered(before: list[_Text], after: list[_Text], name: str) -> bool:
    """New messages reorder a list and add rows; a search also removes most rows without the name."""

    others = {text.text for text in before if text.text and name not in text.text}
    return 2 * len(others & {text.text for text in after}) <= len(others)


def _list_end_is_visible(capture: _Capture, texts: list[_Text], before: list[_Text], match: _Text,
                         anchor: _Text) -> bool:
    """Require empty space below the last row, so no further row can be hidden there.

    Some apps keep an advertisement or a button bar at the bottom of the list. Text counts as part of
    such a footer only in the lowest quarter of the window, and only when it was already there, in the
    same place, before the search. The empty space must then be above the footer.
    """

    if any(_MORE_RESULTS.fullmatch(text.text) for text in texts):
        return False
    tolerance = anchor.height / 2
    floor = capture.height
    for text in sorted(texts, key=lambda text: text.bottom, reverse=True):
        if text.bottom + 3 * anchor.height <= floor:
            break
        in_footer = (text is not match and text.text and text.y >= capture.height * 0.75 and
                     any(_same_list([text], [old], tolerance) for old in before))
        if not in_footer:
            return False
        floor = min(floor, text.y)
    return True


def _search_echo_matches(capture: _Capture, anchor: _Text, name: str) -> bool:
    """The typed name must be readable in the search field, which also proves it can be read at all."""

    return any(text.text == name and text.y < anchor.bottom and text.bottom > anchor.y and
               abs(text.x - anchor.x) <= anchor.height for text in capture.texts)


def _titles(capture: _Capture, anchor: _Text, result: _Text, name: str, *, with_icons: bool) -> list[_Text]:
    """``with_icons`` accepts other characters around the name, so it proves nothing about the exact title."""

    left = max(anchor.right, result.right)
    return [text for text in capture.texts if text.x >= left and _in_header(text, anchor) and
            (name in text.text if with_icons else text.text == name)]


def _same_list(first: list[_Text], second: list[_Text], tolerance: float) -> bool:
    return len(first) == len(second) and all(
        a.text == b.text and abs(a.x - b.x) <= tolerance and abs(a.y - b.y) <= tolerance
        for a, b in zip(first, second))


# --- Steps -------------------------------------------------------------------


def _ensure_active(request: _Request) -> None:
    """Checked before a step is recorded as started, so a cancelled step is never reported as unknown."""

    if _is_cancelled(request):
        raise _Stop("cancelled_by_caller", status=CANCELLED)


def _read(call: _Call, request: _Request) -> _Steps:
    _ensure_active(request)
    return (yield call)


def _capture(request: _Request, surface: tuple[Any, ...] | None) -> _Steps:
    # Refs expire after every effect, so the window is looked up again each time.
    listed: _Reply = yield from _read(_Call(WINDOW_TOOL, {"action": "list", "app": request.app}), request)
    if listed.data is None:
        raise _Stop("window_list_unavailable", error_code=listed.error_code)
    ref, window_id = _window_to_capture(listed.data, request, None if surface is None else surface[0])
    reply: _Reply = yield from _read(_Call(CAPTURE_TOOL, {
        "app": request.app, "window": ref, "background": True, "full_resolution": True, "include_ocr_candidates": True,
    }), request)
    if reply.data is None:
        raise _Stop("window_not_fully_visible" if reply.error_code == "THUMBNAIL" else "screenshot_unavailable",
                    error_code="ACTION_UNSUPPORTED" if reply.error_code == "THUMBNAIL" else reply.error_code)
    capture = _capture_result(reply.data)
    if capture is not None and (capture.surface[0] != window_id or
                                (surface is not None and capture.surface != surface)):
        raise _Stop("window_changed")
    return capture


def _steady_capture(request: _Request, surface: tuple[Any, ...] | None) -> _Steps:
    for attempt in range(_MIN_STABLE_CAPTURES):
        if attempt:
            yield _Pause(_POLL_SECONDS)
        capture = yield from _capture(request, surface)
        if capture is not None:
            return capture
    raise _Stop("window_keeps_changing")


def _find_field(request: _Request, window: _Capture, role: str, label: str | None, reason: str) -> _Steps:
    """Search only the captured window, because another window of the app may show another conversation."""

    arguments: dict[str, Any] = {
        "app": request.app, "root": window.window_ref, "role": role, "limit": _MAX_FIND_MATCHES}
    if label is not None:
        arguments.update(text=label, exact=True)
    reply: _Reply = yield from _read(_Call(FIND_TOOL, arguments), request)
    if reply.data is None:
        raise _Stop(f"{reason}_unavailable", error_code=reply.error_code)
    fields = []
    for match in _find_matches(reply.data, request):
        names = {match.get("title"), match.get("description")}
        if match.get("role") != role:
            raise _Stop("accessibility_result_invalid")
        # Without a label the message field is the one that is not the search field.
        if (label in names) if label is not None else (request.search_label not in names):
            fields.append(match)
    if len(fields) != 1:
        raise _Stop(f"{reason}_ambiguous" if fields else f"{reason}_not_found")
    ref, value = fields[0].get("ref"), fields[0].get("value")
    if type(ref) is not str or _REF_PATTERN.fullmatch(ref) is None or type(value) is not str:
        raise _Stop(f"{reason}_unreadable")
    return ref, value


def _search_field(request: _Request, window: _Capture) -> _Steps:
    return (yield from _find_field(request, window, request.search_role, request.search_label, "search_field"))


def _message_field(request: _Request, window: _Capture) -> _Steps:
    return (yield from _find_field(request, window, request.composer_role, request.composer_label, "message_field"))


def _click(request: _Request, capture: _Capture, target: _Text) -> _Steps:
    x, y = target.center
    return (yield _Call(MOUSE_TOOL, {
        "app": request.app, "action": "click", "background": True, "method": "sky_click",
        "screenshot_id": capture.screenshot_id, "x": x, "y": y,
    }, changes_app=True))


def _click_unreadable_result(request: _Request, progress: _Progress, settled: _Capture, result: _Text,
                             anchor: _Text) -> _Steps:
    """Click the proven result by its position alone, after checking that the list is still the same."""

    target = {"app": request.app, "window_id": settled.surface[0], "background": True, "full_resolution": True}
    reply: _Reply = yield from _read(_Call(VISUAL_TOOL, {**target, "action": "screenshot"}), request)
    if reply.data is None:
        raise _Stop("screenshot_unavailable", error_code=reply.error_code)
    screenshot_id = _visual_screenshot_id(reply.data, settled.surface)
    # Read the list after that picture was taken, so a list that moved in between is noticed.
    latest = yield from _steady_capture(request, settled.surface)
    if (not _search_echo_matches(latest, anchor, _normalized(request.conversation)) or
            not _same_list(_list_texts(latest, anchor), _list_texts(settled, anchor), anchor.height / 2)):
        raise _Stop("results_changed")
    _ensure_active(request)
    progress.conversation_opened = None
    progress.unchecked_result_click = True
    x, y = result.center
    return (yield _Call(VISUAL_TOOL, {
        **target, "action": "click", "method": "sky_click", "screenshot_id": screenshot_id, "x": x, "y": y,
    }, changes_app=True))


def _posted_in_background(reply: _Reply) -> bool:
    return (reply.data is not None and reply.data.get("event_posted") is True and
            reply.data.get("foreground_changed") is False)


def _type_name(request: _Request, progress: _Progress, surface: tuple[Any, ...]) -> _Steps:
    """Type only into the focused search field; the server checks the ref and the focus itself."""

    for attempt in range(_FOCUS_ATTEMPTS):
        window = yield from _steady_capture(request, surface)
        ref, value = yield from _search_field(request, window)
        if value != "":
            raise _Stop("search_field_not_empty")
        _ensure_active(request)
        progress.search_text_left = True
        reply: _Reply = yield _Call(TYPE_TOOL, {
            "app": request.app, "background": True, "field": ref, "text": request.conversation,
        }, changes_app=True)
        if reply.data is not None or reply.delivered is not False:
            break
        # Refused before anything was typed: the click may need a moment to move the focus.
        progress.search_text_left = False
        if attempt == _FOCUS_ATTEMPTS - 1:
            raise _Stop("search_field_not_focused", error_code=reply.error_code)
        yield _Pause(_POLL_SECONDS)
    window = yield from _steady_capture(request, surface)
    _, value = yield from _search_field(request, window)
    if value != request.conversation:
        progress.search_text_left = value != ""
        raise _Stop("search_text_not_confirmed")


def _settled_result(request: _Request, progress: _Progress, before: _Capture, anchor: _Text,
                    clock: Callable[[], float]) -> _Steps:
    """Wait until the results stop changing, then require one exact name in a list that is all visible."""

    name = _normalized(request.conversation)
    tolerance = anchor.height / 2
    original = _list_texts(before, anchor)
    deadline = clock() + request.results_timeout_seconds
    previous: list[_Text] | None = None
    since, count, reason = 0.0, 0, "results_not_settled"
    while True:
        capture = yield from _capture(request, before.surface)
        now = clock()
        shown = None if capture is None else _list_texts(capture, anchor)
        if shown is None or not _search_echo_matches(capture, anchor, name):
            previous, reason = None, "search_text_not_readable"
        elif _same_list(shown, original, tolerance) or not _list_was_filtered(original, shown, name):
            # The app has not answered yet, so this is still the list from before the search.
            previous, reason = None, "results_not_updated"
        else:
            if previous is not None and _same_list(shown, previous, tolerance):
                count += 1
            else:
                since, count = now, 1
            previous, reason = shown, "results_not_settled"
            if count >= _MIN_STABLE_CAPTURES and now - since >= request.settle_seconds:
                matches = _possible_matches(shown, name)
                progress.match_count = len(matches)
                if len(matches) > 1:
                    raise _Stop("conversation_ambiguous")
                if matches and matches[0].text == name:
                    if matches[0].confidence < _MIN_CONFIDENCE:
                        raise _Stop("low_confidence")
                    if not _is_row_title(shown, matches[0]):
                        raise _Stop("result_not_a_conversation_name")
                    if not _list_end_is_visible(capture, shown, original, matches[0], anchor):
                        raise _Stop("results_may_continue")
                    return capture, matches[0]
                reason = "conversation_not_found"
        if clock() >= deadline:
            raise _Stop(reason)
        yield _Pause(_POLL_SECONDS)


def _verified_title(request: _Request, progress: _Progress, surface: tuple[Any, ...], anchor: _Text,
                    result: _Text, clock: Callable[[], float], *, captures: int) -> _Steps:
    name = _normalized(request.conversation)
    deadline = clock() + request.results_timeout_seconds
    seen = 0
    while True:
        capture = yield from _capture(request, surface)
        if capture is not None:
            matches = _possible_matches(_list_texts(capture, anchor), name)
            if len(matches) > 1:
                # A second conversation with this name arrived late, so the right one was not proven.
                progress.match_count = len(matches)
                raise _Stop("conversation_ambiguous")
            shown = len(_titles(capture, anchor, result, name, with_icons=request.title_role is not None)) == 1
            if shown and request.title_role is not None:
                shown = yield from _title_control_matches(request, capture, name)
            seen = seen + 1 if shown else 0
            if seen >= captures:
                return capture
        if clock() >= deadline:
            raise _Stop("title_not_confirmed")
        yield _Pause(_POLL_SECONDS)


def _title_control_matches(request: _Request, window: _Capture, name: str) -> _Steps:
    """The title control stands beside the search field, so result rows and sidebar buttons never count."""

    reply: _Reply = yield from _read(
        _Call(TREE_TOOL, {"app": request.app, "root": window.window_ref, "max_depth": _TITLE_TREE_DEPTH}), request)
    data = reply.data
    if (data is None or data.get("app") != request.app or data.get("root") != window.window_ref or
            data.get("complete") is not True or data.get("truncated") is not False):
        return False
    groups, waiting = [], [data.get("tree")]
    while waiting:
        node = waiting.pop()
        children = node.get("children") if isinstance(node, Mapping) else None
        if type(children) is not list:
            continue
        waiting += children
        children = [child for child in children if isinstance(child, Mapping)]
        if any(child.get("role") == request.search_role and
               request.search_label in (child.get("title"), child.get("description")) for child in children):
            groups.append(children)
    if len(groups) != 1:
        return False
    return 1 == sum(child.get("role") == request.title_role and
                    any(type(child.get(key)) is str and _normalized(child[key]) == name
                        for key in ("title", "description")) for child in groups[0])


def _write_draft(request: _Request, progress: _Progress, window: _Capture) -> _Steps:
    ref, value = yield from _message_field(request, window)
    if value != "":
        raise _Stop("message_field_not_empty")
    _ensure_active(request)
    progress.draft_written = None
    # Setting the value of this exact field presses no key, so a line break cannot send the message.
    reply: _Reply = yield _Call(ACTION_TOOL, {
        "app": request.app, "background": True, "ref": ref, "action": "set_value", "value": request.draft,
    }, changes_app=True)
    if reply.data is None and reply.delivered is False:
        progress.draft_written = False
        raise _Stop("draft_refused", error_code=reply.error_code)
    window = yield from _steady_capture(request, window.surface)
    _, value = yield from _message_field(request, window)
    if value != request.draft:
        progress.draft_written = False if value == "" else None
        raise _Stop("draft_not_confirmed")
    progress.draft_written = True


def _workflow(request: _Request, progress: _Progress, clock: Callable[[], float]) -> _Steps:
    before = yield from _steady_capture(request, None)
    _, value = yield from _search_field(request, before)
    if value != "":
        raise _Stop("search_field_not_empty")
    anchor = _search_anchor(before, request.search_placeholder)
    _ensure_active(request)
    clicked = yield from _click(request, before, anchor)
    if not _posted_in_background(clicked):
        code = "APP_UNRESPONSIVE" if clicked.error_code == _UNREADABLE_POINT else clicked.error_code
        raise _Stop("search_field_click_failed", error_code=code)
    yield from _type_name(request, progress, before.surface)
    capture, result = yield from _settled_result(request, progress, before, anchor, clock)

    _ensure_active(request)
    progress.conversation_opened = None
    opened = yield from _click(request, capture, result)
    if opened.error_code == _UNREADABLE_POINT:
        progress.conversation_opened = False
        if not request.allow_unreadable_result_click:
            raise _Stop("result_click_refused", error_code="APP_UNRESPONSIVE")
        opened = yield from _click_unreadable_result(request, progress, capture, result, anchor)
    if opened.data is None and opened.delivered is False:
        progress.conversation_opened = progress.unchecked_result_click = False
        raise _Stop("result_click_refused", error_code=opened.error_code)
    if not _posted_in_background(opened):
        raise _Stop("result_click_unknown", error_code=opened.error_code)
    window = yield from _verified_title(request, progress, before.surface, anchor, result, clock, captures=2)
    progress.conversation_opened = progress.title_verified = True
    if request.draft is None:
        return progress.result(OPENED)

    yield from _write_draft(request, progress, window)
    # Someone may have switched conversations while the draft was being written.
    progress.title_verified = False
    yield from _verified_title(request, progress, before.surface, anchor, result, clock, captures=1)
    progress.title_verified = True
    return progress.result(DRAFT_READY)


# --- Running the steps -------------------------------------------------------


def _parsed(call: _Call, raw: Any) -> _Reply:
    if call.tool in (CAPTURE_TOOL, VISUAL_TOOL):
        raw = _without_images(raw)
    if call.tool == CAPTURE_TOOL and _shows_thumbnail_only(raw):
        return _Reply(error_code="THUMBNAIL", delivered=False)
    reply = _reply(raw)
    if call.tool == MOUSE_TOOL and reply.data is None and not reply.invalid and _point_is_unreadable(raw):
        return _Reply(error_code=_UNREADABLE_POINT, delivered=False)
    if call.changes_app and reply.invalid:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")
    return reply


def _failed(call: _Call, error: Exception) -> _Reply:
    if call.changes_app:
        return _Reply(error_code="OUTCOME_UNKNOWN", delivered="unknown")
    return _Reply(error_code="TIMEOUT" if isinstance(error, TimeoutError) else None, delivered=False)


def _advance(steps: _Steps, progress: _Progress, answer: Any) -> tuple[Any, ChatConversationResult | None]:
    try:
        return steps.send(answer), None
    except StopIteration as finished:
        return None, finished.value
    except _Stop as stop:
        unproven = progress.conversation_opened is None or progress.draft_written is None
        status = OUTCOME_UNKNOWN if stop.status == STOPPED and unproven else stop.status
        return None, progress.result(status, stop.reason, stop.error_code)


def open_chat_conversation(
    transport: ToolsCallTransport,
    *,
    app: str,
    conversation: str,
    search_role: str,
    search_label: str,
    composer_role: str = "AXTextArea",
    composer_label: str | None = None,
    title_role: str | None = None,
    draft: str | None = None,
    search_placeholder: str | None = None,
    allow_unreadable_elements: bool = False,
    allow_unreadable_result_click: bool = False,
    results_timeout_seconds: float = 15.0,
    settle_seconds: float = 2.0,
    request_timeout_seconds: float = 20.0,
    cancelled: Callable[[], bool] | None = None,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], None] = time.sleep,
) -> ChatConversationResult:
    """Open the one conversation with exactly this name and optionally leave ``draft`` unsent.

    ``app`` is the exact display name returned by ``mac_find``. The labels match
    the Accessibility title or description; ``search_placeholder`` is the text
    shown in the empty search field when it differs from ``search_label``.
    ``title_role`` is for apps whose title has icons beside it: the control of
    that role beside the search field must then have exactly this name.
    ``allow_unreadable_result_click`` skips the server's password field check for
    the one result, and only when the server cannot read that row. No step that may have had an effect is repeated.
    """

    request = _request(
        transport, app=app, conversation=conversation, draft=draft, search_role=search_role,
        search_label=search_label, search_placeholder=search_placeholder, composer_role=composer_role,
        composer_label=composer_label, title_role=title_role, allow_unreadable_elements=allow_unreadable_elements,
        allow_unreadable_result_click=allow_unreadable_result_click,
        results_timeout_seconds=results_timeout_seconds, settle_seconds=settle_seconds,
        request_timeout_seconds=request_timeout_seconds, cancelled=cancelled,
    )
    progress = _Progress()
    steps = _workflow(request, progress, clock)
    step, result = _advance(steps, progress, None)
    while result is None:
        answer = None
        if isinstance(step, _Pause):
            sleep(step.seconds)
        else:
            try:
                answer = _parsed(step, transport(step.tool, dict(step.arguments),
                                                 timeout=request.request_timeout_seconds))
            except Exception as error:
                answer = _failed(step, error)
        step, result = _advance(steps, progress, answer)
    return result


async def open_chat_conversation_async(
    transport: AsyncToolsCallTransport,
    *,
    app: str,
    conversation: str,
    search_role: str,
    search_label: str,
    composer_role: str = "AXTextArea",
    composer_label: str | None = None,
    title_role: str | None = None,
    draft: str | None = None,
    search_placeholder: str | None = None,
    allow_unreadable_elements: bool = False,
    allow_unreadable_result_click: bool = False,
    results_timeout_seconds: float = 15.0,
    settle_seconds: float = 2.0,
    request_timeout_seconds: float = 20.0,
    cancelled: Callable[[], bool] | None = None,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], Any] = asyncio.sleep,
) -> ChatConversationResult:
    """Async counterpart; a cancelled task returns what is known and does nothing more."""

    request = _request(
        transport, app=app, conversation=conversation, draft=draft, search_role=search_role,
        search_label=search_label, search_placeholder=search_placeholder, composer_role=composer_role,
        composer_label=composer_label, title_role=title_role, allow_unreadable_elements=allow_unreadable_elements,
        allow_unreadable_result_click=allow_unreadable_result_click,
        results_timeout_seconds=results_timeout_seconds, settle_seconds=settle_seconds,
        request_timeout_seconds=request_timeout_seconds, cancelled=cancelled,
    )
    progress = _Progress()
    steps = _workflow(request, progress, clock)
    step, result = _advance(steps, progress, None)
    while result is None:
        answer = None
        try:
            if isinstance(step, _Pause):
                await sleep(step.seconds)
            else:
                try:
                    answer = _parsed(step, await transport(step.tool, dict(step.arguments),
                                                           timeout=request.request_timeout_seconds))
                except Exception as error:
                    answer = _failed(step, error)
        except asyncio.CancelledError:
            steps.close()
            return progress.result(CANCELLED, "cancelled_by_caller")
        step, result = _advance(steps, progress, answer)
    return result


__all__ = [
    "CANCELLED", "DRAFT_READY", "OPENED", "OUTCOME_UNKNOWN", "STOPPED",
    "ChatConversationInputError", "ChatConversationResult",
    "open_chat_conversation", "open_chat_conversation_async",
]
