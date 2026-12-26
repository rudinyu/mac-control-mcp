"""Find and open one chat conversation in an app that searches only while it is in front.

Some apps, such as WeChat, ignore a search typed in the background and show the
results in a separate floating window that closes as soon as another app is in
front. This workflow therefore takes the screen for a short time. Use it only
after the user agreed to that and to opening this conversation, which can mark
its messages as read, and only while nobody is using the Mac. What is typed into
the search field can reach the app's online search without pressing Enter.

It remembers the app in front, checks that it may bring that app back, and does
so after every outcome, including a stop, an error, and a cancellation. A session
that no longer answers after a timeout or Ctrl-C cannot do that, so callers should
pass a ``recovery_transport`` that opens a new one. If the user switches to another
app meanwhile, the workflow stops and leaves that app in front.

An exact name is not enough: web suggestions can show the same words. The name
must appear once in a section that holds conversations, both in Accessibility
and in the picture, before it is clicked. Afterwards the message field, whose
label is the conversation's name, must have exactly that name.

These apps react to a mouse and a keyboard, not to values set by Accessibility,
so the result is clicked and the text is typed, and the results are scrolled with the wheel when needed. Accessibility only reads, checks,
and puts the cursor into a field. A typed line break could send the message, so a
draft is one line. The workflow never presses Enter or any other single key and
clicks nothing but that one result, so it never sends.
Results hold only fixed words, counts, and booleans, never names or message text.
"""

from __future__ import annotations

import asyncio
import re
import time
import unicodedata
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, replace
from typing import Any

from clients.maccontrol_chat_conversation import (
    ACTION_TOOL,
    CANCELLED,
    CAPTURE_TOOL,
    DRAFT_READY,
    FIND_TOOL,
    OPENED,
    OUTCOME_UNKNOWN,
    STOPPED,
    TREE_TOOL,
    TYPE_TOOL,
    VISUAL_TOOL,
    WINDOW_TOOL,
    ChatConversationInputError,
    _advance,
    _Call,
    _capture_result,
    _Capture,
    _ensure_active,
    _exact_text,
    _failed,
    _find_matches,
    _MAX_DRAFT_UTF16_UNITS,
    _MAX_FIND_MATCHES,
    _MAX_LOCATOR_CHARS,
    _MAX_NAME_UTF16_UNITS,
    _MIN_CONFIDENCE,
    _MIN_STABLE_CAPTURES,
    _MIN_WINDOW_POINTS,
    _MORE_RESULTS,
    _normalized,
    _parsed,
    _Pause,
    _POLL_SECONDS,
    _read,
    _REF_PATTERN,
    _ROLE_PATTERN,
    _seconds,
    _Steps,
    _Stop,
    _Text,
)
from clients.maccontrol_computer import AsyncToolsCallTransport, ToolsCallTransport
from clients.maccontrol_native_app_workflow import _Reply


STATUS_TOOL = "mac_status"
LAUNCH_TOOL = "mac_launch_app"

_MAX_SECTIONS = 20
_RESTORE_ATTEMPTS = 3
# An app that was asked to come forward can do so a little after the request gave up waiting.
_LATE_ACTIVATION_CHECKS = 5
_READ_BACK_ATTEMPTS = 5
# Scrolling 20 steps moves WeChat's results by about one row.
_MAX_SCROLLS = 8
_BUNDLE_PATTERN = re.compile(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", re.ASCII)


@dataclass(frozen=True)
class ForegroundChatResult:
    """What happened, without the conversation name or any message text.

    ``conversation_opened`` and ``draft_written`` are None when the outcome of that step is unknown.
    ``already_open`` says the conversation was open before, so the click proved nothing by itself.
    ``previous_app_restored`` is None when the screen was never taken or the user chose another app.
    """

    status: str
    reason: str | None = None
    error_code: str | None = None
    match_count: int | None = None
    search_text_left: bool = False
    already_open: bool = False
    conversation_opened: bool | None = False
    title_verified: bool = False
    draft_written: bool | None = False
    previous_app_restored: bool | None = None
    sent: bool = False

    def as_dict(self) -> dict[str, Any]:
        return {name: getattr(self, name) for name in self.__dataclass_fields__}


@dataclass(frozen=True)
class _Request:
    app: str
    bundle_id: str
    conversation: str
    draft: str | None
    search_role: str
    search_label: str
    composer_role: str
    conversation_sections: tuple[str, ...]
    other_sections: tuple[str, ...]
    results_timeout_seconds: float
    settle_seconds: float
    request_timeout_seconds: float
    cancelled: Callable[[], bool] | None
    composer_title_hints: tuple[str, ...] = ()
    allow_unreadable_elements: bool = False


@dataclass
class _Progress:
    match_count: int | None = None
    search_text_left: bool = False
    already_open: bool = False
    conversation_opened: bool | None = False
    title_verified: bool = False
    draft_written: bool | None = False
    previous_app_restored: bool | None = None

    def result(self, status: str, reason: str | None = None,
               error_code: str | None = None) -> ForegroundChatResult:
        return ForegroundChatResult(status=status, reason=reason, error_code=error_code, **vars(self))


@dataclass
class _Front:
    """The app to bring back; ``taken`` stays set from before the screen is asked for until it is given back."""

    previous: str | None = None
    taken: bool = False
    confirmed: bool = False
    returning: bool = False


@dataclass(frozen=True)
class _Window:
    ref: str
    window_id: int
    frame: tuple[float, ...]


def _sections(name: str, value: Any, *, fewest: int = 1) -> tuple[str, ...]:
    if isinstance(value, str) or not isinstance(value, Sequence) or not fewest <= len(value) <= _MAX_SECTIONS:
        raise ChatConversationInputError(f"{name} must be a list of {fewest} to {_MAX_SECTIONS} texts")
    return tuple(_normalized(_exact_text(name, item, _MAX_LOCATOR_CHARS)) for item in value)


def _request(transport: Any, *, app: Any, bundle_id: Any, conversation: Any, draft: Any, search_role: Any,
             search_label: Any, composer_role: Any, conversation_sections: Any, other_sections: Any,
             results_timeout_seconds: Any, settle_seconds: Any, request_timeout_seconds: Any,
             cancelled: Any, recovery_transport: Any, composer_title_hints: Any) -> _Request:
    if not callable(transport):
        raise ChatConversationInputError("transport must be a callable for an existing MCP session")
    if recovery_transport is not None and not callable(recovery_transport):
        raise ChatConversationInputError("recovery_transport must be a callable when provided")
    for name, role in (("search_role", search_role), ("composer_role", composer_role)):
        if type(role) is not str or _ROLE_PATTERN.fullmatch(role) is None:
            raise ChatConversationInputError(f"{name} must be an exact AX role name")
    if type(bundle_id) is not str or len(bundle_id) > 255 or _BUNDLE_PATTERN.fullmatch(bundle_id) is None:
        raise ChatConversationInputError("bundle_id must be an exact bundle ID")
    if cancelled is not None and not callable(cancelled):
        raise ChatConversationInputError("cancelled must be a callable when provided")
    wanted, others = _sections("conversation_sections", conversation_sections), _sections("other_sections", other_sections)
    if len(set(wanted + others)) != len(wanted + others):
        raise ChatConversationInputError("each section heading must be listed once")
    name = _exact_text("conversation", conversation, _MAX_NAME_UTF16_UNITS)
    label = _exact_text("search_label", search_label, _MAX_LOCATOR_CHARS)
    if _normalized(name) in wanted + others or name == label:
        raise ChatConversationInputError("conversation has the same name as a fixed part of the app")
    if any(unicodedata.category(character) in ("Zl", "Zp") for character in name + (draft if type(draft) is str else "")):
        raise ChatConversationInputError("conversation and draft must be one line")
    timeout = _seconds("results_timeout_seconds", results_timeout_seconds, 2, 30)
    settle = _seconds("settle_seconds", settle_seconds, 1, 10)
    if settle >= timeout:
        raise ChatConversationInputError("settle_seconds must be shorter than results_timeout_seconds")
    return _Request(
        app=_exact_text("app", app, _MAX_LOCATOR_CHARS), bundle_id=bundle_id, conversation=name,
        draft=None if draft is None else _exact_text("draft", draft, _MAX_DRAFT_UTF16_UNITS),
        search_role=search_role, search_label=label, composer_role=composer_role,
        conversation_sections=wanted, other_sections=others, results_timeout_seconds=timeout, settle_seconds=settle,
        request_timeout_seconds=_seconds("request_timeout_seconds", request_timeout_seconds, 1, 60),
        cancelled=cancelled, composer_title_hints=_sections("composer_title_hints", composer_title_hints, fewest=0),
    )


# --- Reading -----------------------------------------------------------------


def _frontmost(reply: _Reply) -> str | None:
    front = None if reply.data is None else reply.data.get("frontmost_bundle_id")
    return front if type(front) is str and front else None


def _is_chat_app(request: _Request, bundle_id: str) -> bool:
    return bundle_id.casefold() == request.bundle_id.casefold()


def _require_front(request: _Request) -> _Steps:
    """The user may take the Mac back at any time; nothing more is done to the screen then."""

    reply: _Reply = yield from _read(_Call(STATUS_TOOL, {}), request)
    front = _frontmost(reply)
    if front is None or not _is_chat_app(request, front):
        raise _Stop("chat_app_not_in_front", error_code=reply.error_code)


def _windows(request: _Request) -> _Steps:
    """List the real windows; some apps keep an invisible helper window of about one point."""

    reply: _Reply = yield from _read(_Call(WINDOW_TOOL, {"action": "list", "app": request.bundle_id}), request)
    if reply.data is None:
        raise _Stop("window_list_unavailable", error_code=reply.error_code)
    listed = reply.data.get("windows")
    if reply.data.get("complete") is not True or reply.data.get("truncated") is not False or type(listed) is not list:
        raise _Stop("window_list_incomplete")
    windows = []
    for window in listed:
        frame = window.get("frame") if isinstance(window, Mapping) else None
        edges = tuple(frame.get(key) for key in ("x", "y", "width", "height")) if isinstance(frame, Mapping) else ()
        if (len(edges) != 4 or any(isinstance(edge, bool) or not isinstance(edge, (int, float)) for edge in edges) or
                type(window.get("bundle_id")) is not str or not _is_chat_app(request, window["bundle_id"])):
            raise _Stop("window_list_invalid")
        if min(edges[2:]) < _MIN_WINDOW_POINTS or window.get("minimized") is True:
            continue
        ref, number = window.get("ref"), window.get("window_id")
        if type(ref) is not str or _REF_PATTERN.fullmatch(ref) is None or type(number) is not int:
            raise _Stop("window_not_identified")
        windows.append(_Window(ref, number, edges))
    return windows


def _main_window(request: _Request, window_id: int | None) -> _Steps:
    windows = yield from _windows(request)
    if window_id is not None:
        windows = [window for window in windows if window.window_id == window_id]
    if len(windows) != 1:
        raise _Stop("window_ambiguous" if windows else "window_not_found")
    return windows[0]


def _fields(request: _Request, window: _Window, role: str) -> _Steps:
    reply: _Reply = yield from _read(_Call(FIND_TOOL, {
        "app": request.bundle_id, "root": window.ref, "role": role, "limit": _MAX_FIND_MATCHES}), request)
    if reply.data is None:
        raise _Stop("fields_unavailable", error_code=reply.error_code)
    matches = _find_matches(reply.data, request)
    if any(match.get("role") != role for match in matches):
        raise _Stop("accessibility_result_invalid")
    return matches


def _ref_and_value(match: Mapping[str, Any], reason: str) -> tuple[str, str]:
    ref, value = match.get("ref"), match.get("value")
    if type(ref) is not str or _REF_PATTERN.fullmatch(ref) is None or type(value) is not str:
        raise _Stop(f"{reason}_unreadable")
    return ref, value


def _names(match: Mapping[str, Any]) -> tuple[Any, Any]:
    return match.get("title"), match.get("description")


def _search_field(request: _Request, window_id: int) -> _Steps:
    window = yield from _main_window(request, window_id)
    fields = [match for match in (yield from _fields(request, window, request.search_role))
              if request.search_label in _names(match)]
    if len(fields) != 1:
        raise _Stop("search_field_ambiguous" if fields else "search_field_not_found")
    return _ref_and_value(fields[0], "search_field")


def _open_conversation(request: _Request, window_id: int) -> _Steps:
    """Return the message field when its title is exactly the wanted name, alone or before a listed hint, else None."""

    window = yield from _main_window(request, window_id)
    fields = [match for match in (yield from _fields(request, window, request.composer_role))
              if request.search_label not in _names(match)]
    if len(fields) != 1:
        return None
    accepted = {_normalized(request.conversation + hint) for hint in ("", *request.composer_title_hints)}
    if not any(type(label) is str and _normalized(label) in accepted for label in _names(fields[0])):
        return None
    return _ref_and_value(fields[0], "message_field")


def _result_rows(data: Mapping[str, Any], request: _Request, window: _Window) -> tuple[str, ...] | None:
    """The results are one flat list in the order shown; headings are not marked as such."""

    tree = data.get("tree")
    if (data.get("app") != request.app or data.get("root") != window.ref or data.get("complete") is not True or
            data.get("truncated") is not False or not isinstance(tree, Mapping)):
        return None
    lists = [child for child in tree.get("children") or () if isinstance(child, Mapping) and child.get("role") == "AXList"]
    rows = lists[0].get("children") if len(lists) == 1 else None
    if type(rows) is not list or "more_children" in lists[0] or any(
            not isinstance(row, Mapping) or type(row.get("title")) is not str for row in rows):
        return None
    return tuple(_normalized(row["title"]) for row in rows)


def _matching_section(rows: tuple[str, ...], request: _Request, progress: _Progress) -> tuple[str, str] | None:
    """Return the heading above the one exact name and the heading that ends its section."""

    name = _normalized(request.conversation)
    known = set(request.conversation_sections + request.other_sections)
    headings = [index for index, row in enumerate(rows) if row in known]
    if len({rows[index] for index in headings}) != len(headings):
        raise _Stop("results_unclear")
    found = []
    for position, index in enumerate(headings):
        if rows[index] not in request.conversation_sections:
            continue
        if position + 1 == len(headings):
            # Without a following heading, further rows may be hidden below the window.
            raise _Stop("results_may_continue")
        end = headings[position + 1]
        section = rows[index + 1:end]
        if any(_MORE_RESULTS.fullmatch(row) for row in section):
            raise _Stop("results_may_continue")
        found += [(rows[index], rows[end])] * section.count(name)
    progress.match_count = len(found)
    if len(found) > 1:
        raise _Stop("conversation_ambiguous")
    return found[0] if found else None


def _shown_result(capture: _Capture, section: tuple[str, str], name: str) -> _Text | None:
    """The same name must be readable once in the picture, between the same two headings."""

    start, end = ([text for text in capture.texts if text.text == heading] for heading in section)
    if len(start) != 1 or len(end) != 1:
        return None
    heading = start[0]
    between = [text for text in capture.texts if heading.bottom <= text.y and text.bottom <= end[0].y]
    found = [text for text in between if text.text == name]
    if len(found) != 1 or found[0].confidence < _MIN_CONFIDENCE:
        return None
    # Names stand to the right of a picture, headings at the edge. Text at the edge above the name can be
    # a heading that the caller did not list, and the name would then be in another section.
    if any(text.x <= heading.x + heading.height for text in between if text.y < found[0].bottom):
        return None
    return found[0]


# --- Steps -------------------------------------------------------------------


def _take_front(request: _Request, front: _Front) -> _Steps:
    status: _Reply = yield from _read(_Call(STATUS_TOOL, {}), request)
    data = status.data
    if data is None:
        raise _Stop("status_unavailable", error_code=status.error_code)
    if data.get("screen_locked") is not False:
        raise _Stop("screen_locked")
    if data.get("input_paused") is not False:
        raise _Stop("input_paused")
    front.previous = _frontmost(status)
    if front.previous is None:
        raise _Stop("front_app_unknown")
    if _is_chat_app(request, front.previous):
        front.previous = None
        return
    # Ask now, while nothing has changed: bringing that app back needs the user's approval of it too.
    allowed: _Reply = yield from _read(
        _Call(LAUNCH_TOOL, {"bundle_id": front.previous, "background": True}), request)
    if allowed.data is None or allowed.data.get("launched") is not False:
        raise _Stop("previous_app_not_available", error_code=allowed.error_code)
    status = yield from _read(_Call(STATUS_TOOL, {}), request)
    if _frontmost(status) != front.previous:
        raise _Stop("front_app_changed")
    _ensure_active(request)
    front.taken = True
    opened: _Reply = yield _Call(LAUNCH_TOOL, {"bundle_id": request.bundle_id, "background": False}, changes_app=True)
    if opened.data is None or opened.data.get("active") is not True:
        raise _Stop("chat_app_not_in_front", error_code=opened.error_code)
    front.confirmed = True


def _give_back(request: _Request, progress: _Progress, front: _Front) -> _Steps:
    """Bring the earlier app back unless the user chose another one.

    A cancellation does not stop this, and an interrupted run can start again, because ``taken`` is cleared last.
    """

    if not front.taken:
        return
    front.returning, progress.previous_app_restored = True, False
    checks = 0 if front.confirmed else _LATE_ACTIVATION_CHECKS
    launches = 0
    while True:
        current = _frontmost((yield _Call(STATUS_TOOL, {})))
        if current is not None and not _is_chat_app(request, current):
            if current != front.previous:
                progress.previous_app_restored = None
                break
            if checks == 0:
                progress.previous_app_restored = True
                break
            checks -= 1
            yield _Pause(_POLL_SECONDS)
        elif launches < _RESTORE_ATTEMPTS:
            if launches:
                yield _Pause(_POLL_SECONDS)
            launches += 1
            yield _Call(LAUNCH_TOOL, {"bundle_id": front.previous, "background": False}, changes_app=True)
        else:
            break
    front.taken = front.returning = False


def _read_back(find: Callable[[], _Steps], text: str) -> _Steps:
    """A busy app can show typed text a moment later."""

    value = None
    for attempt in range(_READ_BACK_ATTEMPTS):
        if attempt:
            yield _Pause(_POLL_SECONDS)
        _, value = yield from find()
        if value == text:
            break
    return value


def _type_into(request: _Request, find: Callable[[], _Steps], text: str, reason: str,
               started: Callable[[], None], *, reread: bool = True) -> _Steps:
    """Type into one empty field and return the reply.

    Without ``reread`` the field is typed into by the ref that focusing it returned, because WeChat 4.2.2 ends an
    active search when its main window is read. A server that returns no ref gets the reading after all.
    """

    ref, value = yield from find()
    if value != "":
        raise _Stop(f"{reason}_not_empty")
    yield from _require_front(request)
    _ensure_active(request)
    focused: _Reply = yield _Call(ACTION_TOOL, {"app": request.bundle_id, "ref": ref, "action": "focus"}, changes_app=True)
    if focused.data is None or focused.data.get("verified") is not True:
        raise _Stop(f"{reason}_not_focused", error_code=focused.error_code)
    focused_ref = None if reread else focused.data.get("ref")
    if type(focused_ref) is str and _REF_PATTERN.fullmatch(focused_ref) is not None:
        ref = focused_ref
    else:
        ref, value = yield from find()
        if value != "":
            raise _Stop(f"{reason}_not_empty")
    yield from _require_front(request)
    _ensure_active(request)
    started()
    # The server types only while exactly this field has the focus.
    typed: _Reply = yield _Call(TYPE_TOOL, {
        "app": request.bundle_id, "background": True, "field": ref, "text": text}, changes_app=True)
    return typed


def _search(request: _Request, progress: _Progress, window_id: int) -> _Steps:
    def started() -> None:
        progress.search_text_left = True

    typed = yield from _type_into(request, lambda: _search_field(request, window_id), request.conversation,
                                  "search_field", started, reread=False)
    if typed.data is None and typed.delivered is False:
        progress.search_text_left = False
        raise _Stop("search_text_refused", error_code=typed.error_code)
    if typed.data is not None and typed.data.get("verified") is True:
        # The server read the field back itself; reading the window now could end the search.
        return
    value = yield from _read_back(lambda: _search_field(request, window_id), request.conversation)
    if value != request.conversation:
        raise _Stop("search_text_not_confirmed")


def _read_results(request: _Request, window: _Window) -> _Steps:
    reply: _Reply = yield from _read(
        _Call(TREE_TOOL, {"app": request.bundle_id, "root": window.ref, "max_depth": 3}), request)
    return None if reply.data is None else _result_rows(reply.data, request, window)


def _results_window(request: _Request, main_id: int) -> _Steps:
    windows = yield from _windows(request)
    if main_id not in [window.window_id for window in windows]:
        raise _Stop("window_changed")
    others = [window for window in windows if window.window_id != main_id]
    if len(others) > 1:
        raise _Stop("results_window_ambiguous")
    return others[0] if others else None


def _settled_result(request: _Request, progress: _Progress, main_id: int, clock: Callable[[], float]) -> _Steps:
    """Wait until the results window stops changing size; return it with the section and the place of the one result.

    WeChat 4.2.2 scrolls its results each time Accessibility reads them, so they are read only once the window is
    still, and scrolled back before the picture is compared.
    """

    deadline = clock() + request.results_timeout_seconds
    previous: Any = None
    since, count, reason, was_read = 0.0, 0, "results_not_shown", False
    while True:
        yield from _require_front(request)
        window = yield from _results_window(request, main_id)
        now = clock()
        if window is None:
            previous, reason = None, "results_not_shown"
        else:
            seen = (window.window_id, window.frame)
            if seen == previous:
                count += 1
            else:
                previous, since, count = seen, now, 1
                if not was_read:
                    reason = "results_not_settled"
            if count >= _MIN_STABLE_CAPTURES and now - since >= request.settle_seconds:
                if was_read:
                    yield from _scroll_to_top(request, main_id, window)
                    window = yield from _same_window(request, main_id, window)
                was_read, reason = True, "results_unreadable"
                rows = yield from _read_results(request, window)
                section = None
                if rows is not None:
                    try:
                        section, reason = _matching_section(rows, request, progress), "conversation_not_found"
                    except _Stop as stop:
                        # Later sections, such as web suggestions, can still arrive and end this one.
                        if stop.reason != "results_may_continue":
                            raise
                        reason = stop.reason
                if section is not None:
                    found = yield from _find_shown_result(request, main_id, window, section)
                    if found is not None:
                        return (*found, section)
                    reason = "result_not_readable"
                previous = None
        if clock() >= deadline:
            raise _Stop(reason)
        yield _Pause(_POLL_SECONDS)


def _same_window(request: _Request, main_id: int, window: _Window) -> _Steps:
    """Input ends earlier refs, so list the results window again; it must not have moved or changed size."""

    latest = yield from _results_window(request, main_id)
    if latest is None or (latest.window_id, latest.frame) != (window.window_id, window.frame):
        raise _Stop("results_changed")
    return latest


def _scroll_up(request: _Request, window: _Window) -> _Steps:
    """Scroll the results up a little. Nothing is clicked; the pointer stays near the bottom, away from the result."""

    target = {"app": request.bundle_id, "window_id": window.window_id, "background": False, "full_resolution": True}
    yield from _require_front(request)
    reply: _Reply = yield from _read(_Call(VISUAL_TOOL, {**target, "action": "screenshot"}), request)
    if reply.data is None:
        raise _Stop("screenshot_unavailable", error_code=reply.error_code)
    width, height, screenshot_id = (reply.data.get(key) for key in ("width", "height", "screenshot_id"))
    if type(width) is not int or type(height) is not int or type(screenshot_id) is not str or not screenshot_id:
        raise _Stop("screenshot_invalid")
    yield from _require_front(request)
    _ensure_active(request)
    # The effect of a scroll is never reported; the next picture shows it.
    yield _Call(VISUAL_TOOL, {**target, "action": "scroll", "screenshot_id": screenshot_id, "x": width // 2,
                              "y": height * 9 // 10, "vertical": 20, "wait_after_ms": 300}, changes_app=True)


def _scroll_to_top(request: _Request, main_id: int, window: _Window) -> _Steps:
    shown = None
    for _ in range(_MAX_SCROLLS):
        capture = yield from _picture(request, window)
        texts = None if capture is None else [(text.text, text.y) for text in capture.texts]
        if texts is not None and texts == shown:
            return
        shown = texts
        yield from _scroll_up(request, window)
        window = yield from _same_window(request, main_id, window)


def _find_shown_result(request: _Request, main_id: int, window: _Window, section: tuple[str, str]) -> _Steps:
    """Find the one result in the picture, scrolling back up while its whole section is not shown."""

    name, before = _normalized(request.conversation), None
    for scrolled in range(_MAX_SCROLLS + 1):
        capture = yield from _picture(request, window)
        if capture is not None:
            result = _shown_result(capture, section, name)
            if result is not None:
                return window, capture, result
            texts = [(text.text, text.y) for text in capture.texts]
            if texts == before:
                return None
            before = texts
        if scrolled < _MAX_SCROLLS:
            yield from _scroll_up(request, window)
            window = yield from _same_window(request, main_id, window)
    return None


def _picture(request: _Request, window: _Window) -> _Steps:
    reply: _Reply = yield from _read(_Call(CAPTURE_TOOL, {
        "app": request.bundle_id, "window": window.ref, "background": True, "full_resolution": True,
        "include_ocr_candidates": True}), request)
    if reply.data is None:
        raise _Stop("screenshot_unavailable", error_code=reply.error_code)
    capture = _capture_result(reply.data)
    if capture is not None and (capture.surface[0], capture.surface[3:]) != (window.window_id, window.frame):
        raise _Stop("window_changed")
    return capture


def _click_result(request: _Request, progress: _Progress, main_id: int, clock: Callable[[], float]) -> _Steps:
    window, shown, result, section = yield from _settled_result(request, progress, main_id, clock)
    target = {"app": request.bundle_id, "window_id": window.window_id, "background": False, "full_resolution": True}
    # That tool would bring the app forward again, so check first that the user has not left it.
    yield from _require_front(request)
    reply: _Reply = yield from _read(_Call(VISUAL_TOOL, {**target, "action": "screenshot"}), request)
    if reply.data is None:
        raise _Stop("screenshot_unavailable", error_code=reply.error_code)
    data, frame = reply.data, reply.data.get("window_frame")
    edges = tuple(frame.get(key) for key in ("x", "y", "width", "height")) if isinstance(frame, Mapping) else ()
    if (data.get("window_id"), data.get("width"), data.get("height"), *edges) != shown.surface:
        raise _Stop("window_changed")
    screenshot_id = data.get("screenshot_id")
    if (data.get("background") is not False or data.get("full_resolution") is not True or
            data.get("coordinate_space") != "image_pixels_top_left" or type(screenshot_id) is not str or not screenshot_id):
        raise _Stop("screenshot_invalid")
    # Look once more after that picture, so a list that moved in between is noticed. Reading it with Accessibility
    # could move it, so the same result must be shown in the same place instead.
    latest = yield from _same_window(request, main_id, window)
    again = yield from _picture(request, latest)
    if again is None or _shown_result(again, section, _normalized(request.conversation)) != result:
        raise _Stop("results_changed")
    yield from _require_front(request)
    _ensure_active(request)
    progress.conversation_opened = None
    x, y = result.center
    clicked: _Reply = yield _Call(VISUAL_TOOL, {
        **target, "action": "click", "screenshot_id": screenshot_id, "x": x, "y": y}, changes_app=True)
    # The list closes when it works, so the server usually reports an unknown outcome. Never click again.
    if clicked.data is None and clicked.delivered is False:
        progress.conversation_opened = False
        raise _Stop("result_click_refused", error_code=clicked.error_code)


def _confirm_open(request: _Request, main_id: int, clock: Callable[[], float]) -> _Steps:
    deadline = clock() + request.results_timeout_seconds
    seen = 0
    while True:
        field = yield from _open_conversation(request, main_id)
        seen = 0 if field is None else seen + 1
        if seen >= 2:
            return
        if clock() >= deadline:
            raise _Stop("title_not_confirmed")
        yield _Pause(_POLL_SECONDS)


def _write_draft(request: _Request, progress: _Progress, main_id: int) -> _Steps:
    # Someone may switch conversations at any moment, so the name and the field are always read together.
    def field() -> _Steps:
        progress.title_verified = False
        found = yield from _open_conversation(request, main_id)
        if found is None:
            raise _Stop("title_not_confirmed")
        progress.title_verified = True
        return found

    def started() -> None:
        progress.draft_written = None

    typed = yield from _type_into(request, field, request.draft, "message_field", started)
    if typed.data is None and typed.delivered is False:
        progress.draft_written = False
        raise _Stop("draft_refused", error_code=typed.error_code)
    # Keys that were posted can still arrive, so an empty field does not prove that there is no draft.
    if (yield from _read_back(field, request.draft)) != request.draft:
        raise _Stop("draft_not_confirmed")
    progress.draft_written = True


def _open_in_front(request: _Request, progress: _Progress, front: _Front, main_id: int,
                   clock: Callable[[], float]) -> _Steps:
    yield from _take_front(request, front)
    yield from _search(request, progress, main_id)
    yield from _click_result(request, progress, main_id, clock)
    yield from _confirm_open(request, main_id, clock)
    progress.conversation_opened = progress.title_verified = True
    if request.draft is not None:
        yield from _write_draft(request, progress, main_id)


def _workflow(request: _Request, progress: _Progress, front: _Front, clock: Callable[[], float]) -> _Steps:
    main = yield from _main_window(request, None)
    _, value = yield from _search_field(request, main.window_id)
    if value != "":
        raise _Stop("search_field_not_empty")
    progress.already_open = (yield from _open_conversation(request, main.window_id)) is not None
    stop = None
    try:
        yield from _open_in_front(request, progress, front, main.window_id, clock)
    except _Stop as reason:
        stop = reason
    yield from _give_back(request, progress, front)
    if progress.search_text_left:
        try:
            progress.search_text_left = (yield from _search_field(request, main.window_id))[1] != ""
        except _Stop as reason:
            stop = stop or (reason if reason.status == CANCELLED else None)
    if stop is not None:
        raise stop
    return progress.result(OPENED if request.draft is None else DRAFT_READY)


# --- Running the steps -------------------------------------------------------


def open_chat_conversation_in_foreground(
    transport: ToolsCallTransport,
    *,
    app: str,
    bundle_id: str,
    conversation: str,
    search_role: str,
    search_label: str,
    conversation_sections: Sequence[str],
    other_sections: Sequence[str],
    composer_role: str = "AXTextArea",
    composer_title_hints: Sequence[str] = (),
    draft: str | None = None,
    results_timeout_seconds: float = 10.0,
    settle_seconds: float = 1.5,
    request_timeout_seconds: float = 20.0,
    cancelled: Callable[[], bool] | None = None,
    recovery_transport: ToolsCallTransport | None = None,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], None] = time.sleep,
) -> ForegroundChatResult:
    """Take the screen briefly, open the one conversation with exactly this name, and give the screen back.

    ``app`` is the display name in replies; ``bundle_id`` selects the app, because another app can share the name.
    ``conversation_sections`` are the headings above contacts and groups, and ``other_sections`` all other headings
    the results can show, both as the app displays them. Give every heading: rows below an unlisted one count as
    part of the section above it. ``draft`` is one line, left unsent in the empty message field.
    ``composer_title_hints`` are fixed texts the app may add right after the name in the message field's title.
    ``recovery_transport`` is used only to give the screen back when ``transport`` fails to.
    """

    request = _request(
        transport, app=app, bundle_id=bundle_id, conversation=conversation, draft=draft, search_role=search_role,
        search_label=search_label, composer_role=composer_role, conversation_sections=conversation_sections,
        other_sections=other_sections, results_timeout_seconds=results_timeout_seconds, settle_seconds=settle_seconds,
        request_timeout_seconds=request_timeout_seconds, cancelled=cancelled,
        recovery_transport=recovery_transport, composer_title_hints=composer_title_hints,
    )
    progress, front = _Progress(), _Front()

    def run(steps: _Steps) -> ForegroundChatResult | None:
        step, result = _advance(steps, progress, None)
        while step is not None:
            answer = None
            if isinstance(step, _Pause):
                sleep(step.seconds)
            else:
                for route in (transport, recovery_transport if front.returning else None):
                    if route is None:
                        break
                    try:
                        answer = _parsed(step, route(step.tool, dict(step.arguments),
                                                     timeout=request.request_timeout_seconds))
                        break
                    except Exception as error:
                        answer = _failed(step, error)
            step, result = _advance(steps, progress, answer)
        return result

    try:
        return run(_workflow(request, progress, front, clock))
    finally:
        # Only an interruption such as Ctrl-C leaves this to do.
        run(_give_back(request, progress, front))


async def open_chat_conversation_in_foreground_async(
    transport: AsyncToolsCallTransport,
    *,
    app: str,
    bundle_id: str,
    conversation: str,
    search_role: str,
    search_label: str,
    conversation_sections: Sequence[str],
    other_sections: Sequence[str],
    composer_role: str = "AXTextArea",
    composer_title_hints: Sequence[str] = (),
    draft: str | None = None,
    results_timeout_seconds: float = 10.0,
    settle_seconds: float = 1.5,
    request_timeout_seconds: float = 20.0,
    cancelled: Callable[[], bool] | None = None,
    recovery_transport: AsyncToolsCallTransport | None = None,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], Any] = asyncio.sleep,
) -> ForegroundChatResult:
    """Async counterpart; a cancelled task finishes its current call, gives the screen back, and returns the result.

    Breaking off a call would close the session that is needed to give the screen back.
    """

    request = _request(
        transport, app=app, bundle_id=bundle_id, conversation=conversation, draft=draft, search_role=search_role,
        search_label=search_label, composer_role=composer_role, conversation_sections=conversation_sections,
        other_sections=other_sections, results_timeout_seconds=results_timeout_seconds, settle_seconds=settle_seconds,
        request_timeout_seconds=request_timeout_seconds, cancelled=cancelled,
        recovery_transport=recovery_transport, composer_title_hints=composer_title_hints,
    )
    progress, front = _Progress(), _Front()

    async def run(steps: _Steps) -> ForegroundChatResult | None:
        step, result = _advance(steps, progress, None)
        while step is not None:
            answer = None
            if isinstance(step, _Pause):
                await sleep(step.seconds)
            else:
                for route in (transport, recovery_transport if front.returning else None):
                    if route is None:
                        break
                    try:
                        answer = _parsed(step, await route(step.tool, dict(step.arguments),
                                                           timeout=request.request_timeout_seconds))
                        break
                    except (Exception, asyncio.CancelledError) as error:
                        # The caller's cancellation never reaches this task, so this one came from the route.
                        answer = _failed(step, RuntimeError() if isinstance(error, asyncio.CancelledError) else error)
            step, result = _advance(steps, progress, answer)
        return result

    interrupted = False
    given = request.cancelled
    request = replace(request, cancelled=lambda: interrupted or (given is not None and given()))
    task = asyncio.ensure_future(run(_workflow(request, progress, front, clock)))
    while not task.done():
        try:
            await asyncio.shield(task)
        except asyncio.CancelledError:
            interrupted = True
    return task.result()


__all__ = [
    "CANCELLED", "DRAFT_READY", "OPENED", "OUTCOME_UNKNOWN", "STOPPED",
    "ChatConversationInputError", "ForegroundChatResult",
    "open_chat_conversation_in_foreground", "open_chat_conversation_in_foreground_async",
]
