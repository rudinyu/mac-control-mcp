"""Small, SDK-free adapters for provider computer-use calls and MacControl MCP.

The caller owns the provider loop, credentials, and an already initialized MCP
session. This module translates provider actions into
``tools/call(mac_computer_use)`` requests. Adapters may accept one action or a
bounded ordered batch, while dispatching each action separately and packaging
the returned screenshot evidence.
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import json
import math
import time
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from typing import Any, Callable, Protocol

from clients.maccontrol_operation_timeline import (
    MAX_DURATION_MS,
    OperationTimeline,
    transport_failure_kind,
)


TOOL_NAME = "mac_computer_use"
ANTHROPIC_TOOLSET = "computer_toolset_20260801"

_SCROLL_LIMIT = 20
_MAX_DRAG_WAYPOINTS = 32
_OPENAI_WAIT_SECONDS = 2.0
_OPENAI_MAX_BATCH_ACTIONS = 16
_ANTHROPIC_WAIT_MAX_SECONDS = 300.0
_TEXT_LIMIT = 2000
_MAX_IMAGE_BYTES = 20 * 1024 * 1024
_MAX_CALL_IDS = 4096
_ANTHROPIC_MAX_BATCH_ACTIONS = 16
_ANTHROPIC_BATCH_HALT_TEXT = "Not executed: an earlier computer action in this turn failed."
_ANTHROPIC_MOUSE_GESTURE_TIMEOUT_SECONDS = 5.0
_ANTHROPIC_MOUSE_GESTURE_NO_INPUT_TEXT = "No mouse input was sent."
_ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT = (
    "The mouse gesture request was rejected. No mouse input was sent; "
    "capture a fresh screenshot before further input."
)

_MAC_MODIFIERS = {"cmd", "shift", "alt", "ctrl"}
_KEY_ALIASES = {
    "ENTER": "enter",
    "RETURN": "return",
    "ESC": "esc",
    "ESCAPE": "escape",
    "TAB": "tab",
    "SPACE": "space",
    "BACKSPACE": "backspace",
    "DELETE": "delete",
    "DEL": "delete",
    "HOME": "home",
    "END": "end",
    "PAGEUP": "pageup",
    "PAGEDOWN": "pagedown",
    "UP": "up",
    "ARROWUP": "up",
    "DOWN": "down",
    "ARROWDOWN": "down",
    "LEFT": "left",
    "ARROWLEFT": "left",
    "RIGHT": "right",
    "ARROWRIGHT": "right",
}
_NAMED_KEYS = {
    "enter", "return", "tab", "space", "backspace", "escape", "esc",
    "delete", "forwarddelete", "help", "home", "end", "pageup", "pagedown",
    "left", "right", "down", "up",
    *(f"f{number}" for number in range(1, 21)),
}
_SINGLE_KEYS = set("abcdefghijklmnopqrstuvwxyz0123456789-=][;'\\,./`")
_OPENAI_MODIFIERS = {
    "CTRL": "ctrl",
    "CONTROL": "ctrl",
    "SHIFT": "shift",
    "ALT": "alt",
    "OPTION": "alt",
    "META": "cmd",
    "CMD": "cmd",
    "COMMAND": "cmd",
}
_ANTHROPIC_MODIFIERS = {
    "CTRL": "ctrl",
    "CONTROL": "ctrl",
    "SHIFT": "shift",
    "ALT": "alt",
    "OPTION": "alt",
    "META": "cmd",
    "CMD": "cmd",
    "COMMAND": "cmd",
    "SUPER": "cmd",
}
_ANTHROPIC_MOUSE_MODIFIERS = {
    "SHIFT": "shift",
    "CTRL": "ctrl",
    "ALT": "alt",
    "SUPER": "cmd",
}


class ToolsCallTransport(Protocol):
    """A synchronous caller-owned MCP tools/call transport for one MCP session."""

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]: ...


class AsyncToolsCallTransport(Protocol):
    """An asynchronous caller-owned MCP tools/call transport for one session."""

    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]: ...


class ComputerClientError(Exception):
    """Base error for rejected provider calls or invalid MCP responses."""


class UnsupportedActionError(ComputerClientError):
    """The provider requested an action or parameter this adapter cannot map."""


class StaleScreenshotError(ComputerClientError):
    """No current MacControl screenshot token is available for visual input."""


class MCPProtocolError(ComputerClientError):
    """MacControl returned an invalid or mismatched screenshot response."""

    def __init__(self, message: str, *, outcome_unknown: bool = False):
        self.outcome_unknown = outcome_unknown
        super().__init__(message)


# Failure codes MacControl returns with "delivered": false, each with fixed text. The server's own message can
# name apps, so it is never repeated here. OUTCOME_UNKNOWN is left out: that input may have been sent.
_REFUSAL_REASONS: Mapping[str, str] = {
    "INVALID_ARGS": "MacControl did not accept the arguments.",
    "PERMISSION_DENIED": (
        "A macOS permission, such as Accessibility, or the user's approval of this app is missing. "
        "The user has to grant it."
    ),
    "SCREEN_LOCKED": "The screen is locked or not available.",
    "SETUP_PROBLEM": "MacControl is paused or its setup is not ready. The user has to resolve it.",
    "CLIPBOARD_UNSAFE": "The clipboard could not be used safely.",
    "APP_NOT_FOUND": "The app or window was not found.",
    "APP_AMBIGUOUS": "More than one app or window matched.",
    "ACTION_UNSUPPORTED": "This app or window does not support the action.",
    "STALE_SCREENSHOT": "The screenshot was no longer current.",
    "STALE_REF": "The Accessibility reference was no longer current.",
    "FOCUS_LOST": "The expected focus or foreground app changed.",
    "APP_UNRESPONSIVE": "The app did not respond.",
    "BUSY": "The user or another agent is using this app or this Mac.",
    "INTERNAL": "MacControl had an internal error.",
    "TIMEOUT": "MacControl ran out of time before sending anything.",
}
_MAX_REFUSAL_CHARACTERS = 65_536


def _confirmed_refusal_code(result: Mapping[str, Any]) -> str | None:
    """Return the failure code only when MacControl states that nothing was sent."""

    content = result.get("content")
    if not isinstance(content, (list, tuple)) or len(content) != 1 or not isinstance(content[0], Mapping):
        return None
    text = content[0].get("text")
    if content[0].get("type") != "text" or not isinstance(text, str) or len(text) > _MAX_REFUSAL_CHARACTERS:
        return None
    try:
        parsed = json.loads(text)
    except (ValueError, RecursionError):
        return None
    error = parsed.get("error") if isinstance(parsed, dict) else None
    if not isinstance(error, dict) or error.get("delivered") is not False:
        return None
    code = error.get("code")
    return code if isinstance(code, str) and code in _REFUSAL_REASONS else None


class MCPDispatchError(ComputerClientError):
    """A tools/call failed; the operation is never automatically retried."""

    def __init__(
        self,
        action: str,
        *,
        outcome_unknown: bool,
        timed_out: bool = False,
        refusal_code: str | None = None,
    ):
        self.action = action
        self.outcome_unknown = outcome_unknown
        self.timed_out = timed_out
        # Set only when MacControl itself confirmed that nothing was sent.
        self.refusal_code = refusal_code
        if refusal_code is not None:
            super().__init__(
                f"MacControl {action} was refused and nothing was sent to the app. "
                f"{refusal_code}: {_REFUSAL_REASONS[refusal_code]} "
                "No retry was attempted. Capture a fresh screenshot before further input."
            )
            return
        state = "may have been sent" if outcome_unknown else "was not confirmed"
        reason = "timed out" if timed_out else "failed"
        super().__init__(
            f"MacControl {action} {reason}; its outcome {state}. "
            "No retry was attempted. Capture a fresh screenshot before further input."
        )


class OpenAIComputerBatchError(ComputerClientError):
    """Safe batch-stop details without echoing caller action contents."""

    def __init__(
        self,
        *,
        action_index: int,
        action_count: int,
        completed_actions: int,
        outcome_unknown: bool = False,
        timed_out: bool = False,
        fresh_observation_required: bool = False,
        refusal_code: str | None = None,
    ) -> None:
        self.action_index = action_index
        self.action_count = action_count
        self.completed_actions = completed_actions
        self.outcome_unknown = outcome_unknown
        self.timed_out = timed_out
        self.fresh_observation_required = fresh_observation_required
        self.refusal_code = refusal_code
        if completed_actions:
            completed = (
                f"{completed_actions} earlier action(s) completed at the transport level; "
                "their UI effects remain unverified."
            )
        else:
            completed = "No earlier action completed."
        if fresh_observation_required:
            state = "The next action was not dispatched."
        elif refusal_code is not None:
            state = f"The failing action was refused and not sent. {refusal_code}: {_REFUSAL_REASONS[refusal_code]}"
        elif outcome_unknown:
            state = "The failing action outcome is unknown; do not resend it."
        else:
            state = "The failing action was not confirmed."
        reason = (
            "No later actions were dispatched; no retry was attempted. A fresh screenshot is "
            "required because remaining coordinates would use a different image space."
            if fresh_observation_required
            else "No later actions were dispatched; no retry was attempted."
        )
        super().__init__(
            f"OpenAI computer batch stopped at action {action_index} of {action_count}. "
            f"{completed} {state} {reason}"
        )


@dataclass(frozen=True)
class DispatchResult:
    """Provider-shaped output plus local MCP evidence; image bytes are not logged."""

    provider_output: Any
    mcp_evidence: Mapping[str, Any]


@dataclass(frozen=True)
class _Target:
    pid: int
    window_id: int
    bundle_id: str | None


@dataclass(frozen=True)
class _Screenshot:
    screenshot_id: str
    target: _Target
    width: int
    height: int
    keyboard_ready: bool


@dataclass(frozen=True)
class _Capture:
    metadata: Mapping[str, Any]
    image_base64: str
    width: int
    height: int


@dataclass(frozen=True)
class _VirtualCursor:
    coordinate: tuple[int, int]
    screenshot_id: str
    target: _Target
    width: int
    height: int


@dataclass
class _PendingMouseGesture:
    start: tuple[int, int]
    moves: list[tuple[int, int]]
    screenshot_id: str
    target: _Target
    width: int
    height: int
    expires_at: float


class _AnthropicMouseGestureError(UnsupportedActionError):
    """A safe rejection for a staged Anthropic left-mouse gesture."""


def _is_int(value: Any) -> bool:
    return type(value) is int


def _require_string(value: Any, name: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise UnsupportedActionError(f"{name} must be a non-empty string.")
    return value


def _reject_extra_keys(value: Mapping[str, Any], allowed: set[str], action: str) -> None:
    extra = set(value) - allowed
    if extra:
        names = ", ".join(sorted(str(key) for key in extra))
        raise UnsupportedActionError(f"Unsupported {action} fields: {names}.")


def _empty_modifiers(value: Any, action: str, *, shape: str) -> None:
    if value is None:
        return
    if shape == "string" and value == "":
        return
    if shape == "array" and isinstance(value, list) and not value:
        return
    raise UnsupportedActionError(f"{action} modifier keys are not supported.")


def _parse_modifier_array(value: Any, aliases: Mapping[str, str], action: str) -> list[str]:
    if value is None:
        return []
    if not isinstance(value, list) or any(not isinstance(part, str) for part in value):
        raise UnsupportedActionError(f"{action} keys must be an array of modifier names.")
    modifiers: list[str] = []
    for part in value:
        modifier = aliases.get(part.strip().upper())
        if modifier is None:
            raise UnsupportedActionError(f"{action} keys may contain modifiers only.")
        modifiers.append(modifier)
    if len(modifiers) != len(set(modifiers)):
        raise UnsupportedActionError(f"{action} keys must not repeat a modifier.")
    return modifiers


def _parse_anthropic_mouse_modifiers(value: Any, action: str) -> list[str]:
    if value is None or value == "":
        return []
    if not isinstance(value, str):
        raise UnsupportedActionError(f"{action} text must be a modifier chord string.")
    parts = value.split("+")
    if any(not part.strip() for part in parts):
        raise UnsupportedActionError(f"{action} modifier chord has an empty component.")
    modifiers: list[str] = []
    for part in parts:
        modifier = _ANTHROPIC_MOUSE_MODIFIERS.get(part.strip().upper())
        if modifier is None:
            raise UnsupportedActionError(f"{action} text may contain modifiers only.")
        modifiers.append(modifier)
    if len(modifiers) != len(set(modifiers)):
        raise UnsupportedActionError(f"{action} modifier chord must not repeat a modifier.")
    return modifiers


def _key_name(value: str) -> str:
    token = value.strip()
    alias = _KEY_ALIASES.get(token.upper())
    key = alias if alias is not None else token.lower()
    if key not in _NAMED_KEYS and key not in _SINGLE_KEYS:
        raise UnsupportedActionError(f"Unsupported key name: {value!r}.")
    return key


def _parse_key_sequence(value: Any, modifier_aliases: Mapping[str, str]) -> tuple[str, list[str]]:
    if not isinstance(value, list) or not value or any(not isinstance(part, str) for part in value):
        raise UnsupportedActionError("keypress keys must be a non-empty array of strings.")
    modifiers: list[str] = []
    keys: list[str] = []
    for part in value:
        normalized = part.strip()
        modifier = modifier_aliases.get(normalized.upper())
        if modifier is not None:
            modifiers.append(modifier)
        else:
            keys.append(_key_name(normalized))
    if len(keys) != 1 or len(modifiers) != len(set(modifiers)):
        raise UnsupportedActionError(
            "A key action must contain exactly one supported key and unique modifiers."
        )
    return keys[0], modifiers


def _parse_key_chord(value: Any) -> tuple[str, list[str]]:
    if not isinstance(value, str) or not value.strip():
        raise UnsupportedActionError("key text must name a supported key.")
    parts = value.split("+")
    if any(not part.strip() for part in parts):
        raise UnsupportedActionError("Empty key-chord components are not supported.")
    modifiers: list[str] = []
    keys: list[str] = []
    for part in parts:
        normalized = part.strip()
        modifier = _ANTHROPIC_MODIFIERS.get(normalized.upper())
        if modifier is not None:
            modifiers.append(modifier)
        else:
            keys.append(_key_name(normalized))
    if len(keys) != 1 or len(modifiers) != len(set(modifiers)):
        raise UnsupportedActionError(
            "A key action must contain exactly one supported key and unique modifiers."
        )
    return keys[0], modifiers


def _point(value: Any, name: str = "coordinate") -> tuple[int, int]:
    if (
        not isinstance(value, (list, tuple))
        or len(value) != 2
        or not _is_int(value[0])
        or not _is_int(value[1])
    ):
        raise UnsupportedActionError(f"{name} must be a two-integer image-pixel coordinate.")
    return value[0], value[1]


def _jpeg_dimensions(data: bytes) -> tuple[int, int]:
    """Read JPEG SOF dimensions without an imaging dependency."""

    if len(data) < 4 or not data.startswith(b"\xff\xd8") or not data.endswith(b"\xff\xd9"):
        raise MCPProtocolError("MacControl did not return a complete JPEG image.")
    offset = 2
    sof_markers = {
        0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7,
        0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF,
    }
    while offset < len(data) - 2:
        if data[offset] != 0xFF:
            raise MCPProtocolError("Malformed JPEG marker stream.")
        while offset < len(data) and data[offset] == 0xFF:
            offset += 1
        if offset >= len(data):
            break
        marker = data[offset]
        offset += 1
        if marker in {0xD8, 0xD9, 0x01} or 0xD0 <= marker <= 0xD7:
            continue
        if offset + 2 > len(data):
            break
        segment_length = int.from_bytes(data[offset:offset + 2], "big")
        if segment_length < 2 or offset + segment_length > len(data):
            raise MCPProtocolError("Malformed JPEG segment length.")
        if marker in sof_markers:
            if segment_length < 7:
                raise MCPProtocolError("JPEG frame header is incomplete.")
            height = int.from_bytes(data[offset + 3:offset + 5], "big")
            width = int.from_bytes(data[offset + 5:offset + 7], "big")
            if width <= 0 or height <= 0:
                raise MCPProtocolError("JPEG dimensions must be positive.")
            return width, height
        offset += segment_length
    raise MCPProtocolError("JPEG has no supported frame header.")


class _MacControlComputerAdapter:
    def __init__(
        self,
        transport: ToolsCallTransport,
        *,
        app: str,
        window_id: int | None = None,
        full_resolution: bool = False,
        timeout: float = 60.0,
        timeline: OperationTimeline | None = None,
    ) -> None:
        if not callable(transport):
            raise TypeError("transport must be a callable bound to one initialized MCP session.")
        if timeline is not None and type(timeline) is not OperationTimeline:
            raise TypeError("timeline must be an OperationTimeline or None")
        self._transport = transport
        self.app = _require_string(app, "app").strip()
        if window_id is not None and (not _is_int(window_id) or window_id <= 0 or window_id > 0xFFFFFFFF):
            raise ValueError("window_id must be a positive 32-bit integer.")
        if type(full_resolution) is not bool:
            raise TypeError("full_resolution must be a boolean.")
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not math.isfinite(timeout) or timeout <= 0:
            raise ValueError("timeout must be a finite positive number of seconds.")
        self.window_id = window_id
        self.full_resolution = full_resolution
        self.timeout = float(timeout)
        self._timeline = timeline
        self._target: _Target | None = None
        self._screenshot: _Screenshot | None = None
        self._seen_screenshot_ids: set[str] = set()
        self._seen_provider_ids: set[str] = set()

    def invalidate(self) -> None:
        """Invalidate the local token after any outside MCP call or session uncertainty."""

        self._screenshot = None

    def prime_visual_handoff(self, handoff: Any) -> None:
        """Adopt a verified native-AX screenshot without dispatching a tool call.

        Only a ready result created by the native AX handoff helper can supply
        the MCP evidence. This primes the same baseline used by normal
        screenshot calls; the next visual action consumes its screenshot ID.
        """

        if self._screenshot is not None:
            raise UnsupportedActionError(
                "This adapter already has an active screenshot baseline; it cannot be replaced."
            )

        # Import locally to avoid a module cycle: the handoff module uses these
        # transport Protocols for its caller-owned sync/async entry points.
        from clients.maccontrol_native_app_visual_handoff import NativeSearchVisualHandoffResult

        if (type(handoff) is not NativeSearchVisualHandoffResult or
                handoff.status != "ready_for_review" or
                handoff.workflow_status != "visual_handoff"):
            raise UnsupportedActionError(
                "Only an intact ready_for_review native AX handoff can prime this adapter."
            )
        try:
            response = handoff.adapter_evidence()
        except Exception:
            raise MCPProtocolError("The native AX handoff contains no intact screenshot evidence.") from None

        metadata = response.get("structuredContent") if isinstance(response, Mapping) else None
        if not isinstance(metadata, Mapping):
            raise MCPProtocolError("The native AX handoff contains no structured screenshot evidence.")
        reported_app = metadata.get("app")
        if type(reported_app) is not str or reported_app != self.app:
            raise MCPProtocolError("The native AX screenshot belongs to a different app.")

        # Reuse the strict response, token, image, and target checks from a
        # normal screenshot. No transport call is made during adoption.
        self._process_transport_result("screenshot", {}, response, True, None)

    def _claim_provider_id(self, call_id: str) -> None:
        if call_id in self._seen_provider_ids:
            raise UnsupportedActionError("This provider call ID has already been handled or refused.")
        if len(self._seen_provider_ids) >= _MAX_CALL_IDS:
            raise UnsupportedActionError("This adapter session reached its provider-call limit.")
        self._seen_provider_ids.add(call_id)

    def _target_args(self) -> dict[str, Any]:
        arguments: dict[str, Any] = {
            "app": self.app,
            "background": True,
            "full_resolution": self.full_resolution,
        }
        if self._target is not None:
            arguments["pid"] = self._target.pid
            arguments["window_id"] = self._target.window_id
        elif self.window_id is not None:
            arguments["window_id"] = self.window_id
        return arguments

    def _timeline_start(self) -> int | None:
        if self._timeline is None:
            return None
        try:
            return time.monotonic_ns()
        except Exception:
            return None

    def _record_transport_outcome(
        self,
        action: str,
        started_ns: int | None,
        state: str,
        failure_kind: str | None = None,
    ) -> None:
        timeline = self._timeline
        if timeline is None:
            return
        duration_ms = 0
        if started_ns is not None:
            try:
                elapsed_ns = time.monotonic_ns() - started_ns
                if elapsed_ns > 0:
                    duration_ms = min(elapsed_ns // 1_000_000, MAX_DURATION_MS)
            except Exception:
                pass
        try:
            timeline.record_computer_use_call(
                action=action,
                duration_ms=int(duration_ms),
                state=state,
                failure_kind=failure_kind,
            )
        except BaseException:
            # Optional diagnostics must never change dispatch or result handling.
            pass

    def _prepare_transport_call(
        self,
        action: str,
        parameters: Mapping[str, Any],
    ) -> tuple[bool, _Screenshot | None, dict[str, Any], int | None]:
        screenshot_action = action == "screenshot"
        previous = self._screenshot
        if not screenshot_action:
            if previous is None:
                raise StaleScreenshotError("Request a fresh MacControl screenshot before input.")
            if action in {"type", "key"} and previous.keyboard_ready is not True:
                raise UnsupportedActionError(
                    "Keyboard input requires keyboard_ready=true from a fresh post-click screenshot."
                )

        arguments = self._target_args()
        arguments["action"] = action
        if not screenshot_action:
            assert previous is not None
            arguments["screenshot_id"] = previous.screenshot_id
        arguments.update(parameters)

        # Consume locally before sending. A timeout or malformed result must never replay the action.
        self._screenshot = None
        started_ns = self._timeline_start()
        return screenshot_action, previous, arguments, started_ns

    def _record_transport_exception(
        self,
        action: str,
        screenshot_action: bool,
        started_ns: int | None,
        error: BaseException,
    ) -> None:
        self._record_transport_outcome(
            action,
            started_ns,
            "transport_raised",
            transport_failure_kind(error),
        )

    @staticmethod
    def _dispatch_error_for_transport(
        action: str,
        observation_action: bool,
        error: BaseException,
    ) -> MCPDispatchError | None:
        if isinstance(error, TimeoutError):
            return MCPDispatchError(
                action,
                outcome_unknown=not observation_action,
                timed_out=True,
            )
        if isinstance(error, Exception):
            return MCPDispatchError(action, outcome_unknown=not observation_action)
        return None

    def _perform(self, action: str, parameters: Mapping[str, Any]) -> _Capture:
        screenshot_action, previous, arguments, started_ns = self._prepare_transport_call(action, parameters)
        try:
            result = self._transport(TOOL_NAME, arguments, timeout=self.timeout)
        except BaseException as error:
            self._record_transport_exception(action, screenshot_action, started_ns, error)
            dispatch_error = self._dispatch_error_for_transport(
                action, action in {"screenshot", "zoom"}, error
            )
            if dispatch_error is not None:
                raise dispatch_error from None
            raise
        self._record_transport_outcome(action, started_ns, "transport_returned")
        return self._process_transport_result(action, parameters, result, screenshot_action, previous)

    async def _perform_async(self, action: str, parameters: Mapping[str, Any]) -> _Capture:
        screenshot_action, previous, arguments, started_ns = self._prepare_transport_call(action, parameters)
        try:
            result = await self._transport(TOOL_NAME, arguments, timeout=self.timeout)
        except BaseException as error:
            self._record_transport_exception(action, screenshot_action, started_ns, error)
            dispatch_error = self._dispatch_error_for_transport(
                action, action in {"screenshot", "zoom"}, error
            )
            if dispatch_error is not None:
                raise dispatch_error from None
            raise
        self._record_transport_outcome(action, started_ns, "transport_returned")
        return self._process_transport_result(action, parameters, result, screenshot_action, previous)

    def _process_transport_result(
        self,
        action: str,
        parameters: Mapping[str, Any],
        result: Any,
        screenshot_action: bool,
        previous: _Screenshot | None,
    ) -> _Capture:
        if not isinstance(result, Mapping):
            raise MCPProtocolError("The MCP transport returned a non-object result.")
        metadata = result.get("structuredContent")
        observation_action = action in {"screenshot", "zoom"}
        if result.get("isError") is True:
            refusal_code = _confirmed_refusal_code(result)
            raise MCPDispatchError(
                action,
                outcome_unknown=refusal_code is None and not observation_action,
                refusal_code=refusal_code,
            )
        if not isinstance(metadata, Mapping):
            raise MCPProtocolError("MacControl returned no structuredContent evidence.")
        if metadata.get("action") != action:
            raise MCPProtocolError("MacControl returned evidence for a different action.")
        if metadata.get("background") is not True or metadata.get("mode") != "background_window":
            raise MCPProtocolError("MacControl did not preserve the required background-window target.")
        if metadata.get("full_resolution") is not self.full_resolution:
            raise MCPProtocolError("MacControl returned a different screenshot resolution mode.")
        if metadata.get("coordinate_space") != "image_pixels_top_left":
            raise MCPProtocolError("MacControl returned an unsupported coordinate space.")
        if metadata.get("foreground_changed") is not False:
            raise MCPProtocolError("MacControl could not confirm an unchanged foreground app.")
        if type(metadata.get("keyboard_ready")) is not bool:
            raise MCPProtocolError("MacControl returned no boolean keyboard_ready state.")
        if metadata.get("verified") is not False:
            raise MCPProtocolError("Unexpected MacControl verification semantics; refusing to upgrade evidence.")

        event_posted = metadata.get("event_posted")
        delivered = metadata.get("delivered")
        if screenshot_action:
            if event_posted is not False or delivered is not False or metadata["keyboard_ready"] is not False:
                raise MCPProtocolError("A screenshot response violated the observation-only contract.")
        elif action == "zoom":
            if event_posted is not False or delivered is not False:
                raise MCPProtocolError("A zoom response violated the read-only capture contract.")
            if previous is None:
                raise MCPProtocolError("The zoom token disappeared before response validation.")
            if metadata.get("code") is not None:
                raise MCPProtocolError("MacControl returned a zoom outcome code instead of a valid crop image.")
            if metadata.get("pid") != previous.target.pid or metadata.get("window_id") != previous.target.window_id:
                raise MCPProtocolError("MacControl returned a different process or window after zoom.")
            if metadata.get("bundle_id") != previous.target.bundle_id:
                raise MCPProtocolError("MacControl returned a different app bundle after zoom.")
            if metadata["keyboard_ready"] is not previous.keyboard_ready:
                raise MCPProtocolError("MacControl changed keyboard_ready during read-only zoom.")
        else:
            if event_posted is not True or delivered != "unknown":
                raise MCPProtocolError("An input response did not report the expected unverified event evidence.")
            # MacControl marks every posted input OUTCOME_UNKNOWN, because it does not read the effect back.
            # The fields above already say so, and a fresh screenshot comes with it. Any other code is a failure.
            if metadata.get("code") not in (None, "OUTCOME_UNKNOWN"):
                raise MCPProtocolError("MacControl returned an input outcome code; inspect with a new screenshot.")
            if previous is None:
                raise MCPProtocolError("The input token disappeared before response validation.")
            if metadata.get("pid") != previous.target.pid or metadata.get("window_id") != previous.target.window_id:
                raise MCPProtocolError("MacControl returned a different process or window after input.")
            bundle_id = metadata.get("bundle_id")
            if bundle_id != previous.target.bundle_id:
                raise MCPProtocolError("MacControl returned a different app bundle after input.")
            expected_keyboard_ready = previous.keyboard_ready
            if action in {"click", "double_click", "triple_click"}:
                expected_keyboard_ready = True
            elif action in {"right_click", "middle_click", "drag"}:
                expected_keyboard_ready = False
            elif action == "key" and str(parameters.get("key", "")).lower() in {
                "enter", "return", "tab", "escape", "esc"
            }:
                expected_keyboard_ready = False
            # A floating window takes no keys, so the server reports false even after a click in one. Less than
            # expected is safe, because typing stays blocked; more than expected is not.
            if metadata["keyboard_ready"] and not expected_keyboard_ready:
                raise MCPProtocolError("MacControl returned an unexpected keyboard_ready transition.")

        pid = metadata.get("pid")
        window_id = metadata.get("window_id")
        width = metadata.get("width")
        height = metadata.get("height")
        image_width = metadata.get("image_width", width)
        image_height = metadata.get("image_height", height)
        if action == "zoom" and ("image_width" not in metadata or "image_height" not in metadata):
            raise MCPProtocolError("MacControl returned no separate zoom crop image dimensions.")
        screenshot_id = metadata.get("screenshot_id")
        bundle_id = metadata.get("bundle_id")
        if not _is_int(pid) or pid <= 0 or not _is_int(window_id) or window_id <= 0:
            raise MCPProtocolError("MacControl returned no exact process/window identity.")
        if self.window_id is not None and window_id != self.window_id:
            raise MCPProtocolError("MacControl selected a different window than requested.")
        if not _is_int(width) or width <= 0 or not _is_int(height) or height <= 0:
            raise MCPProtocolError("MacControl returned invalid image-pixel dimensions.")
        if not _is_int(image_width) or image_width <= 0 or not _is_int(image_height) or image_height <= 0:
            raise MCPProtocolError("MacControl returned invalid JPEG image dimensions.")
        if action != "zoom" and (image_width, image_height) != (width, height):
            raise MCPProtocolError("Non-zoom image dimensions must match the screenshot token coordinate frame.")
        if not isinstance(screenshot_id, str) or not screenshot_id:
            raise MCPProtocolError("MacControl returned no fresh screenshot_id.")
        if screenshot_id in self._seen_screenshot_ids:
            raise MCPProtocolError("MacControl reused a screenshot_id in this adapter session.")
        if len(self._seen_screenshot_ids) >= _MAX_CALL_IDS:
            raise MCPProtocolError("This adapter session reached its screenshot-token limit.")
        if bundle_id is not None and not isinstance(bundle_id, str):
            raise MCPProtocolError("MacControl returned an invalid bundle ID.")

        target = _Target(pid=pid, window_id=window_id, bundle_id=bundle_id)
        if self._target is not None and target != self._target:
            raise MCPProtocolError("MacControl changed the pinned target process or window.")
        image_base64 = self._extract_image(result)
        decoded = base64.b64decode(image_base64, validate=True)
        jpeg_width, jpeg_height = _jpeg_dimensions(decoded)
        if (jpeg_width, jpeg_height) != (image_width, image_height):
            raise MCPProtocolError(
                "JPEG image dimensions do not match the returned image block."
            )

        if self._target is None:
            self._target = target
        self._seen_screenshot_ids.add(screenshot_id)
        self._screenshot = _Screenshot(
            screenshot_id=screenshot_id,
            target=target,
            width=width,
            height=height,
            keyboard_ready=metadata["keyboard_ready"],
        )
        safe_evidence = {key: value for key, value in metadata.items() if key != "screenshot_id"}
        return _Capture(
            metadata=safe_evidence,
            image_base64=image_base64,
            width=image_width,
            height=image_height,
        )

    def _perform_for_provider(self, action: str, parameters: Mapping[str, Any]) -> _Capture:
        try:
            return self._perform(action, parameters)
        except MCPProtocolError as error:
            if action in {"screenshot", "zoom"}:
                raise
            raise MCPProtocolError(
                f"{error} The input may have been posted, but its outcome is unknown. "
                "Do not resend it; request a fresh screenshot before further input.",
                outcome_unknown=True,
            ) from None

    async def _perform_for_provider_async(
        self,
        action: str,
        parameters: Mapping[str, Any],
    ) -> _Capture:
        try:
            return await self._perform_async(action, parameters)
        except MCPProtocolError as error:
            if action in {"screenshot", "zoom"}:
                raise
            raise MCPProtocolError(
                f"{error} The input may have been posted, but its outcome is unknown. "
                "Do not resend it; request a fresh screenshot before further input.",
                outcome_unknown=True,
            ) from None

    @staticmethod
    def _extract_image(result: Mapping[str, Any]) -> str:
        content = result.get("content")
        if not isinstance(content, list):
            raise MCPProtocolError("MacControl returned no content blocks.")
        images = [block for block in content if isinstance(block, Mapping) and block.get("type") == "image"]
        if len(images) != 1:
            raise MCPProtocolError("MacControl must return exactly one screenshot image.")
        image = images[0]
        if image.get("mimeType") != "image/jpeg":
            raise MCPProtocolError("Only MacControl's image/jpeg screenshot format is supported.")
        encoded = image.get("data")
        if not isinstance(encoded, str) or not encoded:
            raise MCPProtocolError("MacControl returned no base64 screenshot data.")
        if len(encoded) > ((_MAX_IMAGE_BYTES + 2) // 3) * 4:
            raise MCPProtocolError("MacControl screenshot exceeds the adapter image-size limit.")
        try:
            decoded = base64.b64decode(encoded, validate=True)
        except (binascii.Error, ValueError):
            raise MCPProtocolError("MacControl screenshot data is not valid base64.") from None
        if len(decoded) > _MAX_IMAGE_BYTES:
            raise MCPProtocolError("MacControl screenshot exceeds the adapter image-size limit.")
        return encoded

    def _check_point(self, x: int, y: int) -> None:
        current = self._screenshot
        if current is None:
            raise StaleScreenshotError("Request a fresh MacControl screenshot before coordinate input.")
        if x < 0 or y < 0 or x >= current.width or y >= current.height:
            raise UnsupportedActionError(
                f"Coordinate ({x}, {y}) is outside the latest {current.width}x{current.height} screenshot."
            )

    def _evidence_result(self, capture: _Capture, provider_output: Any) -> DispatchResult:
        return DispatchResult(provider_output=provider_output, mcp_evidence=dict(capture.metadata))


class OpenAIComputerAdapter(_MacControlComputerAdapter):
    """Translate Responses API ``computer_call`` items into MacControl calls."""

    supported_actions = (
        "screenshot", "click", "double_click", "drag", "move", "wait", "scroll", "type", "keypress",
    )

    def handle_call(self, call: Mapping[str, Any]) -> DispatchResult:
        if not isinstance(call, Mapping) or call.get("type") != "computer_call":
            raise UnsupportedActionError("Expected an OpenAI Responses computer_call object.")
        call_id = _require_string(call.get("call_id"), "call_id")
        self._claim_provider_id(call_id)
        if call.get("status") != "completed":
            raise UnsupportedActionError("Only completed OpenAI computer_call items can be dispatched.")
        pending = call.get("pending_safety_checks")
        if not isinstance(pending, list) or pending:
            raise UnsupportedActionError("OpenAI safety checks must be empty before dispatch.")
        actions = call.get("actions")
        if not isinstance(actions, list):
            raise UnsupportedActionError("OpenAI computer actions must be an ordered array.")
        if len(actions) == 1:
            action, parameters = self._map_action(actions[0])
            if action == "wait":
                self.invalidate()
                time.sleep(_OPENAI_WAIT_SECONDS)
                action, parameters = "screenshot", {}
            capture = self._perform_for_provider(action, parameters)
            return self._openai_output(call_id, capture)
        mapped = self._map_openai_batch(actions)
        capture = self._perform_openai_batch(mapped)
        return self._openai_output(call_id, capture)

    @staticmethod
    def _openai_output(call_id: str, capture: _Capture) -> DispatchResult:
        provider_output = {
            "type": "computer_call_output",
            "call_id": call_id,
            "output": {
                "type": "computer_screenshot",
                "image_url": f"data:image/jpeg;base64,{capture.image_base64}",
            },
        }
        return DispatchResult(provider_output=provider_output, mcp_evidence=dict(capture.metadata))

    def _map_openai_batch(self, actions: list[Any]) -> list[tuple[str, dict[str, Any]]]:
        if not actions:
            raise UnsupportedActionError("OpenAI computer batch must contain at least one action.")
        if len(actions) > _OPENAI_MAX_BATCH_ACTIONS:
            raise UnsupportedActionError(
                f"OpenAI computer batch exceeds the {_OPENAI_MAX_BATCH_ACTIONS}-action limit."
            )
        mapped: list[tuple[str, dict[str, Any]]] = []
        for index, raw in enumerate(actions, start=1):
            try:
                mapped_action = self._map_action(raw)
            except ComputerClientError:
                raise UnsupportedActionError(
                    f"OpenAI computer batch pre-validation rejected action {index}; no MCP call was made."
                ) from None
            mapped.append(mapped_action)
        if any(action == "screenshot" for action, _ in mapped):
            raise UnsupportedActionError(
                "A screenshot action is only allowed as the sole OpenAI computer action; "
                "the batch was rejected before dispatch."
            )
        return mapped

    @staticmethod
    def _is_coordinate_action(action: str) -> bool:
        return action in {
            "click", "right_click", "middle_click", "double_click", "triple_click",
            "drag", "move", "scroll",
        }

    def _perform_openai_action(self, action: str, parameters: Mapping[str, Any]) -> _Capture:
        if action == "wait":
            self.invalidate()
            time.sleep(_OPENAI_WAIT_SECONDS)
            action, parameters = "screenshot", {}
        return self._perform_for_provider(action, parameters)

    def _batch_failure(
        self,
        error: Exception,
        *,
        action_index: int,
        action_count: int,
        completed_actions: int,
        fresh_observation_required: bool = False,
    ) -> OpenAIComputerBatchError:
        if completed_actions:
            self.invalidate()
        return OpenAIComputerBatchError(
            action_index=action_index,
            action_count=action_count,
            completed_actions=completed_actions,
            outcome_unknown=bool(getattr(error, "outcome_unknown", False)),
            timed_out=bool(getattr(error, "timed_out", False)),
            fresh_observation_required=fresh_observation_required,
            refusal_code=getattr(error, "refusal_code", None),
        )

    def _perform_openai_batch(self, mapped: list[tuple[str, dict[str, Any]]]) -> _Capture:
        initial = self._screenshot
        initial_dimensions = (initial.width, initial.height) if initial is not None else None
        completed_actions = 0
        last_capture: _Capture | None = None
        for index, (action, parameters) in enumerate(mapped):
            has_remaining_coordinates = any(
                self._is_coordinate_action(remaining_action)
                for remaining_action, _ in mapped[index:]
            )
            current = self._screenshot
            if (
                has_remaining_coordinates
                and initial_dimensions is not None
                and current is not None
                and (current.width, current.height) != initial_dimensions
            ):
                self.invalidate()
                raise OpenAIComputerBatchError(
                    action_index=index + 1,
                    action_count=len(mapped),
                    completed_actions=completed_actions,
                    fresh_observation_required=True,
                )
            try:
                last_capture = self._perform_openai_action(action, parameters)
            except Exception as error:
                raise self._batch_failure(
                    error,
                    action_index=index + 1,
                    action_count=len(mapped),
                    completed_actions=completed_actions,
                ) from None
            except BaseException:
                if completed_actions:
                    self.invalidate()
                raise
            completed_actions += 1

        assert last_capture is not None
        return last_capture

    def _map_action(self, raw: Any) -> tuple[str, dict[str, Any]]:
        if not isinstance(raw, Mapping):
            raise UnsupportedActionError("An OpenAI computer action must be an object.")
        action = raw.get("type")
        if action == "wait":
            _reject_extra_keys(raw, {"type"}, action)
            return "wait", {}
        if action == "screenshot":
            _reject_extra_keys(raw, {"type"}, action)
            return "screenshot", {}
        if action == "click":
            _reject_extra_keys(raw, {"type", "button", "x", "y", "keys"}, action)
            modifiers = _parse_modifier_array(raw.get("keys"), _OPENAI_MODIFIERS, action)
            button = raw.get("button")
            if not isinstance(button, str) or button not in {"left", "right", "wheel"}:
                raise UnsupportedActionError(f"OpenAI click button {button!r} is not supported.")
            x, y = self._openai_point(raw)
            parameters = {"x": x, "y": y}
            if modifiers:
                parameters["modifiers"] = modifiers
            mapped_action = {"left": "click", "right": "right_click", "wheel": "middle_click"}[button]
            return mapped_action, parameters
        if action == "double_click":
            _reject_extra_keys(raw, {"type", "x", "y", "keys"}, action)
            modifiers = _parse_modifier_array(raw.get("keys"), _OPENAI_MODIFIERS, action)
            x, y = self._openai_point(raw)
            parameters = {"x": x, "y": y}
            if modifiers:
                parameters["modifiers"] = modifiers
            return "double_click", parameters
        if action == "drag":
            _reject_extra_keys(raw, {"type", "path", "keys"}, action)
            modifiers = _parse_modifier_array(raw.get("keys"), _OPENAI_MODIFIERS, action)
            path = raw.get("path")
            if (
                not isinstance(path, list)
                or len(path) < 2
                or len(path) > _MAX_DRAG_WAYPOINTS + 2
            ):
                raise UnsupportedActionError(
                    f"OpenAI drag path must contain 2 to {_MAX_DRAG_WAYPOINTS + 2} screenshot-pixel points."
                )
            points: list[tuple[int, int]] = []
            for point in path:
                if not isinstance(point, Mapping) or set(point) != {"x", "y"}:
                    raise UnsupportedActionError("OpenAI drag points must contain only x and y coordinates.")
                points.append(self._openai_point(point))
            start_x, start_y = points[0]
            end_x, end_y = points[-1]
            parameters: dict[str, Any] = {
                "x": start_x,
                "y": start_y,
                "to_x": end_x,
                "to_y": end_y,
            }
            waypoints = points[1:-1]
            if waypoints:
                parameters["path"] = [{"x": x, "y": y} for x, y in waypoints]
            if modifiers:
                parameters["modifiers"] = modifiers
            return "drag", parameters
        if action == "move":
            _reject_extra_keys(raw, {"type", "x", "y", "keys"}, action)
            _empty_modifiers(raw.get("keys"), action, shape="array")
            x, y = self._openai_point(raw)
            return "move", {"x": x, "y": y}
        if action == "scroll":
            _reject_extra_keys(raw, {"type", "x", "y", "scroll_x", "scroll_y", "keys"}, action)
            modifiers = _parse_modifier_array(raw.get("keys"), _OPENAI_MODIFIERS, action)
            if "scroll_x" not in raw or "scroll_y" not in raw:
                raise UnsupportedActionError("OpenAI scroll requires both scroll_x and scroll_y.")
            x, y = self._openai_point(raw)
            scroll_x = self._openai_delta(raw["scroll_x"], "scroll_x")
            scroll_y = self._openai_delta(raw["scroll_y"], "scroll_y")
            horizontal = -self._provider_scroll_lines(scroll_x)
            vertical = -self._provider_scroll_lines(scroll_y)
            if horizontal == 0 and vertical == 0:
                raise UnsupportedActionError("OpenAI scroll needs a non-zero scroll_x or scroll_y.")
            self._validate_scroll(horizontal, vertical)
            parameters = {"x": x, "y": y, "horizontal": horizontal, "vertical": vertical}
            if modifiers:
                parameters["modifiers"] = modifiers
            return "scroll", parameters
        if action == "type":
            _reject_extra_keys(raw, {"type", "text"}, action)
            text = raw.get("text")
            if not isinstance(text, str) or not text or len(text) > _TEXT_LIMIT:
                raise UnsupportedActionError(f"OpenAI type text must contain 1 to {_TEXT_LIMIT} characters.")
            return "type", {"text": text}
        if action == "keypress":
            _reject_extra_keys(raw, {"type", "keys"}, action)
            key, modifiers = _parse_key_sequence(raw.get("keys"), _OPENAI_MODIFIERS)
            return "key", {"key": key, "modifiers": modifiers}
        raise UnsupportedActionError(f"OpenAI computer action {action!r} is not supported.")

    def _openai_point(self, action: Mapping[str, Any]) -> tuple[int, int]:
        x, y = action.get("x"), action.get("y")
        if not _is_int(x) or not _is_int(y):
            raise UnsupportedActionError("OpenAI x and y must be integer screenshot-pixel coordinates.")
        self._check_point(x, y)
        return x, y

    @staticmethod
    def _openai_delta(value: Any, name: str) -> int:
        if not _is_int(value):
            raise UnsupportedActionError(f"OpenAI {name} must be an integer pixel delta.")
        return value

    @staticmethod
    def _provider_scroll_lines(delta: int) -> int:
        if delta == 0:
            return 0
        lines = int(round(delta / 100))
        if lines == 0:
            lines = 1 if delta > 0 else -1
        return lines

    @staticmethod
    def _validate_scroll(horizontal: int, vertical: int) -> None:
        if abs(horizontal) > _SCROLL_LIMIT or abs(vertical) > _SCROLL_LIMIT:
            raise UnsupportedActionError(
                f"Mapped scroll values must fit MacControl's +/-{_SCROLL_LIMIT} line limit."
            )


class AsyncOpenAIComputerAdapter(OpenAIComputerAdapter):
    """Async counterpart to :class:`OpenAIComputerAdapter` for one MCP session."""

    def __init__(
        self,
        transport: AsyncToolsCallTransport,
        *,
        app: str,
        window_id: int | None = None,
        full_resolution: bool = False,
        timeout: float = 60.0,
        timeline: OperationTimeline | None = None,
    ) -> None:
        super().__init__(
            transport,  # type: ignore[arg-type]
            app=app,
            window_id=window_id,
            full_resolution=full_resolution,
            timeout=timeout,
            timeline=timeline,
        )

    async def handle_call(self, call: Mapping[str, Any]) -> DispatchResult:
        if not isinstance(call, Mapping) or call.get("type") != "computer_call":
            raise UnsupportedActionError("Expected an OpenAI Responses computer_call object.")
        call_id = _require_string(call.get("call_id"), "call_id")
        self._claim_provider_id(call_id)
        if call.get("status") != "completed":
            raise UnsupportedActionError("Only completed OpenAI computer_call items can be dispatched.")
        pending = call.get("pending_safety_checks")
        if not isinstance(pending, list) or pending:
            raise UnsupportedActionError("OpenAI safety checks must be empty before dispatch.")
        actions = call.get("actions")
        if not isinstance(actions, list):
            raise UnsupportedActionError("OpenAI computer actions must be an ordered array.")
        if len(actions) == 1:
            action, parameters = self._map_action(actions[0])
            if action == "wait":
                self.invalidate()
                await asyncio.sleep(_OPENAI_WAIT_SECONDS)
                action, parameters = "screenshot", {}
            capture = await self._perform_for_provider_async(action, parameters)
            return self._openai_output(call_id, capture)
        mapped = self._map_openai_batch(actions)
        capture = await self._perform_openai_batch_async(mapped)
        return self._openai_output(call_id, capture)

    async def _perform_openai_action_async(
        self,
        action: str,
        parameters: Mapping[str, Any],
    ) -> _Capture:
        if action == "wait":
            self.invalidate()
            await asyncio.sleep(_OPENAI_WAIT_SECONDS)
            action, parameters = "screenshot", {}
        return await self._perform_for_provider_async(action, parameters)

    async def _perform_openai_batch_async(
        self,
        mapped: list[tuple[str, dict[str, Any]]],
    ) -> _Capture:
        initial = self._screenshot
        initial_dimensions = (initial.width, initial.height) if initial is not None else None
        completed_actions = 0
        last_capture: _Capture | None = None
        for index, (action, parameters) in enumerate(mapped):
            has_remaining_coordinates = any(
                self._is_coordinate_action(remaining_action)
                for remaining_action, _ in mapped[index:]
            )
            current = self._screenshot
            if (
                has_remaining_coordinates
                and initial_dimensions is not None
                and current is not None
                and (current.width, current.height) != initial_dimensions
            ):
                self.invalidate()
                raise OpenAIComputerBatchError(
                    action_index=index + 1,
                    action_count=len(mapped),
                    completed_actions=completed_actions,
                    fresh_observation_required=True,
                )
            try:
                last_capture = await self._perform_openai_action_async(action, parameters)
            except Exception as error:
                raise self._batch_failure(
                    error,
                    action_index=index + 1,
                    action_count=len(mapped),
                    completed_actions=completed_actions,
                ) from None
            except BaseException:
                if completed_actions:
                    self.invalidate()
                raise
            completed_actions += 1

        assert last_capture is not None
        return last_capture


class AnthropicComputerAdapter(_MacControlComputerAdapter):
    """Translate Anthropic ``computer_toolset_20260801`` calls."""

    supported_actions = (
        "screenshot", "zoom", "left_click", "right_click", "middle_click", "double_click", "triple_click", "mouse_move",
        "left_mouse_down", "left_mouse_up", "left_click_drag", "scroll", "type", "key", "hold_key", "wait",
    )
    disabled_actions = ("cursor_position",)

    def __init__(
        self,
        transport: ToolsCallTransport,
        *,
        app: str,
        window_id: int | None = None,
        full_resolution: bool = False,
        timeout: float = 60.0,
        timeline: OperationTimeline | None = None,
    ) -> None:
        super().__init__(
            transport,
            app=app,
            window_id=window_id,
            full_resolution=full_resolution,
            timeout=timeout,
            timeline=timeline,
        )
        self._virtual_cursor: _VirtualCursor | None = None
        self._pending_mouse_gesture: _PendingMouseGesture | None = None

    def invalidate(self) -> None:
        """Invalidate screenshot-bound input and any virtual mouse position."""

        super().invalidate()
        self._clear_mouse_gesture_state()

    def _clear_mouse_gesture_state(self) -> None:
        self._pending_mouse_gesture = None
        self._virtual_cursor = None

    def _expire_mouse_gesture(self) -> bool:
        pending = self._pending_mouse_gesture
        if pending is None or time.monotonic() < pending.expires_at:
            return False
        self._clear_mouse_gesture_state()
        return True

    def _current_virtual_cursor(self) -> _VirtualCursor | None:
        cursor = self._virtual_cursor
        current = self._screenshot
        if (
            cursor is None
            or current is None
            or cursor.screenshot_id != current.screenshot_id
            or cursor.target != current.target
            or cursor.width != current.width
            or cursor.height != current.height
        ):
            self._virtual_cursor = None
            return None
        return cursor

    def _require_current_gesture(self) -> _PendingMouseGesture:
        pending = self._pending_mouse_gesture
        if pending is None:
            self._clear_mouse_gesture_state()
            raise _AnthropicMouseGestureError(_ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT)
        current = self._screenshot
        if (
            time.monotonic() >= pending.expires_at
            or current is None
            or current.screenshot_id != pending.screenshot_id
            or current.target != pending.target
            or current.width != pending.width
            or current.height != pending.height
            or self._target != pending.target
        ):
            self._clear_mouse_gesture_state()
            raise _AnthropicMouseGestureError(_ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT)
        return pending

    def _begin_mouse_gesture(self) -> None:
        if self._pending_mouse_gesture is not None:
            self._clear_mouse_gesture_state()
            raise _AnthropicMouseGestureError(_ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT)
        cursor = self._current_virtual_cursor()
        current = self._screenshot
        if cursor is None or current is None:
            self._clear_mouse_gesture_state()
            raise _AnthropicMouseGestureError(_ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT)
        self._pending_mouse_gesture = _PendingMouseGesture(
            start=cursor.coordinate,
            moves=[],
            screenshot_id=current.screenshot_id,
            target=current.target,
            width=current.width,
            height=current.height,
            expires_at=time.monotonic() + _ANTHROPIC_MOUSE_GESTURE_TIMEOUT_SECONDS,
        )
        self._virtual_cursor = None

    def _stage_mouse_move(self, parameters: Mapping[str, Any]) -> None:
        pending = self._require_current_gesture()
        if len(pending.moves) >= _MAX_DRAG_WAYPOINTS + 1:
            self._clear_mouse_gesture_state()
            raise _AnthropicMouseGestureError(_ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT)
        pending.moves.append((parameters["x"], parameters["y"]))

    def _prepare_mouse_gesture_action(
        self,
        name: Any,
        action: str,
        parameters: Mapping[str, Any],
    ) -> tuple[bool, str, dict[str, Any]]:
        """Stage down/moves locally or turn a matched up into one atomic input."""

        if name == "left_mouse_down":
            self._begin_mouse_gesture()
            return True, action, {}

        if name == "left_mouse_up":
            pending = self._require_current_gesture()
            start_x, start_y = pending.start
            moves = list(pending.moves)
            self._clear_mouse_gesture_state()
            if not moves or all(point == pending.start for point in moves):
                return False, "click", {"x": start_x, "y": start_y}
            end_x, end_y = moves[-1]
            drag_parameters: dict[str, Any] = {
                "x": start_x,
                "y": start_y,
                "to_x": end_x,
                "to_y": end_y,
            }
            waypoints = moves[:-1]
            if waypoints:
                drag_parameters["path"] = [{"x": x, "y": y} for x, y in waypoints]
            return False, "drag", drag_parameters

        if self._pending_mouse_gesture is not None:
            if name == "mouse_move":
                self._stage_mouse_move(parameters)
                return True, action, {}
            self._clear_mouse_gesture_state()
            raise _AnthropicMouseGestureError(_ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT)

        if name == "mouse_move":
            return False, action, dict(parameters)
        return False, action, dict(parameters)

    def _remember_virtual_cursor(
        self,
        coordinate: tuple[int, int],
        previous: _Screenshot | None,
    ) -> None:
        current = self._screenshot
        if (
            previous is None
            or current is None
            or current.target != previous.target
            or (current.width, current.height) != (previous.width, previous.height)
        ):
            self._virtual_cursor = None
            return
        self._virtual_cursor = _VirtualCursor(
            coordinate=coordinate,
            screenshot_id=current.screenshot_id,
            target=current.target,
            width=current.width,
            height=current.height,
        )

    def _validate_batch_mouse_gesture_sequence(
        self,
        mapped: Sequence[tuple[str, dict[str, Any]]],
    ) -> int | None:
        """Validate cursor availability, down/up ordering, and waypoint count."""

        pending = self._pending_mouse_gesture is not None
        move_count = len(self._pending_mouse_gesture.moves) if pending else 0
        has_virtual_cursor = not pending and self._current_virtual_cursor() is not None
        for index, (action, _parameters) in enumerate(mapped, start=1):
            if pending:
                if action == "move":
                    move_count += 1
                    if move_count > _MAX_DRAG_WAYPOINTS + 1:
                        return index
                elif action == "left_mouse_up":
                    pending = False
                    move_count = 0
                    has_virtual_cursor = False
                else:
                    return index
            elif action == "left_mouse_down":
                if not has_virtual_cursor:
                    return index
                pending = True
                move_count = 0
                has_virtual_cursor = False
            elif action == "left_mouse_up":
                return index
            elif action == "move":
                has_virtual_cursor = True
            else:
                # Every dispatched non-move action clears the cursor at runtime.
                has_virtual_cursor = False
        return None

    @classmethod
    def toolset_definition(cls) -> dict[str, Any]:
        """Return an official toolset declaration with unsupported members disabled."""

        return {
            "type": ANTHROPIC_TOOLSET,
            "configs": {name: {"enabled": False} for name in cls.disabled_actions},
        }

    def _validated_batch_ids(
        self,
        blocks: Sequence[Mapping[str, Any]],
    ) -> tuple[list[str], int | None]:
        new_ids: list[str] = []
        seen_in_batch: set[str] = set()
        failure_index: int | None = None
        for index, block in enumerate(blocks, start=1):
            tool_id = block.get("id")
            if not isinstance(tool_id, str) or not tool_id.strip():
                failure_index = failure_index or index
                continue
            if tool_id in seen_in_batch or tool_id in self._seen_provider_ids:
                failure_index = failure_index or index
                continue
            seen_in_batch.add(tool_id)
            new_ids.append(tool_id)
        if failure_index is None and len(self._seen_provider_ids) + len(new_ids) > _MAX_CALL_IDS:
            failure_index = 1
        return new_ids, failure_index

    def _claim_batch_ids(self, tool_ids: Sequence[str]) -> None:
        new_ids = {tool_id for tool_id in tool_ids if tool_id not in self._seen_provider_ids}
        if len(self._seen_provider_ids) + len(new_ids) <= _MAX_CALL_IDS:
            self._seen_provider_ids.update(new_ids)

    @staticmethod
    def _batch_evidence(
        *,
        action_count: int,
        completed_actions: int,
        failed_action_index: int | None,
        outcome_unknown: bool,
        prevalidation_failed: bool,
        transport_evidence: Sequence[Mapping[str, Any]],
    ) -> dict[str, Any]:
        return {
            "batch": {
                "action_count": action_count,
                "completed_actions": completed_actions,
                "failed_action_index": failed_action_index,
                "outcome_unknown": outcome_unknown,
                "prevalidation_failed": prevalidation_failed,
            },
            "transport_evidence": [dict(item) for item in transport_evidence],
        }

    @staticmethod
    def _batch_transport_summary(metadata: Mapping[str, Any]) -> dict[str, Any]:
        """Keep aggregate evidence to fixed structural fields only."""

        summary: dict[str, Any] = {}
        action = metadata.get("action")
        if isinstance(action, str) and action in {
            "screenshot", "zoom", "click", "double_click", "right_click", "middle_click",
            "drag", "move", "scroll", "type", "key",
        }:
            summary["action"] = action
        for key in ("width", "height", "image_width", "image_height"):
            value = metadata.get(key)
            if _is_int(value) and value > 0:
                summary[key] = value
        for key in ("keyboard_ready", "event_posted", "verified", "foreground_changed"):
            value = metadata.get(key)
            if type(value) is bool:
                summary[key] = value
        delivered = metadata.get("delivered")
        if delivered is False or (type(delivered) is str and delivered == "unknown"):
            summary["delivered"] = delivered
        return summary

    @staticmethod
    def _tool_result(
        tool_id: str,
        content: list[dict[str, Any]],
        *,
        is_error: bool = False,
    ) -> dict[str, Any]:
        result: dict[str, Any] = {
            "type": "tool_result",
            "tool_use_id": tool_id,
            "toolset_name": "computer",
            "content": content,
        }
        if is_error:
            result["is_error"] = True
        return result

    def _batch_prevalidation_failure(
        self,
        blocks: Sequence[Mapping[str, Any]],
        *,
        tool_ids: Sequence[str],
        message: str,
        failed_action_index: int | None,
    ) -> DispatchResult:
        self._clear_mouse_gesture_state()
        self._claim_batch_ids(tool_ids)
        results = [
            self._tool_result(
                tool_id,
                [{"type": "text", "text": message}],
                is_error=True,
            )
            for block in blocks
            if isinstance((tool_id := block.get("id")), str) and tool_id.strip()
        ]
        return DispatchResult(
            provider_output=results,
            mcp_evidence=self._batch_evidence(
                action_count=len(blocks),
                completed_actions=0,
                failed_action_index=failed_action_index,
                outcome_unknown=False,
                prevalidation_failed=True,
                transport_evidence=(),
            ),
        )

    def _anthropic_batch_coordinate_pending(self, blocks: Sequence[Mapping[str, Any]]) -> bool:
        coordinate_members = {
            "zoom", "mouse_move", "left_click", "right_click", "middle_click",
            "double_click", "triple_click", "left_mouse_down", "left_mouse_up",
            "left_click_drag", "scroll",
        }
        return any(block.get("name") in coordinate_members for block in blocks)

    def _anthropic_batch_success_result(
        self,
        tool_id: str,
        name: str,
        capture: _Capture,
        *,
        include_image: bool,
    ) -> dict[str, Any]:
        if not include_image:
            text = (
                "Wait completed; a fresh screenshot was captured."
                if name == "wait"
                else "Action returned; its UI effect remains unverified."
            )
            return self._tool_result(tool_id, [{"type": "text", "text": text}])

        if name in {"screenshot", "wait"}:
            text = "This image is the selected app window only. Coordinates use its top-left image-pixel origin; the full desktop is not captured."
        elif name == "zoom":
            text = "This read-only image is a crop of the selected app window. Coordinates for future actions remain in the original full-window screenshot pixel space; the full desktop is not captured."
        else:
            text = (
                "MacControl reports event_posted=true, delivered=unknown, verified=false. "
                "The event receipt and UI effect are unverified; inspect this screenshot before deciding what to do next."
            )
        return self._tool_result(
            tool_id,
            [{"type": "text", "text": text}, self._anthropic_image(capture.image_base64)],
        )

    @staticmethod
    def _batch_halted_result(tool_id: str) -> dict[str, Any]:
        return AnthropicComputerAdapter._tool_result(
            tool_id,
            [{"type": "text", "text": _ANTHROPIC_BATCH_HALT_TEXT}],
            is_error=True,
        )

    def _anthropic_batch_failure_text(
        self,
        *,
        action_index: int,
        completed_actions: int,
        outcome_unknown: bool,
        fresh_observation_required: bool,
        refusal_code: str | None = None,
    ) -> str:
        if fresh_observation_required:
            detail = "The action was not dispatched because screenshot dimensions changed; a fresh observation is required."
        elif refusal_code is not None:
            detail = (
                f"The failing action was refused and not sent. {refusal_code}: {_REFUSAL_REASONS[refusal_code]} "
                "Do not retry automatically; inspect a fresh screenshot first."
            )
        elif outcome_unknown:
            detail = "The failing action outcome is unknown. Do not retry it; inspect a fresh screenshot first."
        else:
            detail = "The failing action was not confirmed. Do not retry automatically; inspect a fresh screenshot first."
        completed = (
            f"{completed_actions} earlier action(s) returned from transport, but their UI effects remain unverified."
            if completed_actions
            else "No earlier action completed."
        )
        return f"Anthropic computer batch stopped at action {action_index}. {completed} {detail}"

    def _handle_batch_response(
        self,
        blocks: Sequence[Mapping[str, Any]],
        *,
        stop_reason_valid: bool,
    ) -> DispatchResult:
        tool_ids, id_failure_index = self._validated_batch_ids(blocks)
        if id_failure_index is not None:
            return self._batch_prevalidation_failure(
                blocks,
                tool_ids=tool_ids,
                message="Anthropic computer batch has an invalid, duplicate, or already used tool_use id; no actions were executed.",
                failed_action_index=id_failure_index,
            )
        if not stop_reason_valid:
            return self._batch_prevalidation_failure(
                blocks,
                tool_ids=tool_ids,
                message="Anthropic response was not stopped for tool use; no actions were executed.",
                failed_action_index=None,
            )
        if len(blocks) > _ANTHROPIC_MAX_BATCH_ACTIONS:
            return self._batch_prevalidation_failure(
                blocks,
                tool_ids=tool_ids,
                message=f"Anthropic computer batch exceeds {_ANTHROPIC_MAX_BATCH_ACTIONS} actions; no actions were executed.",
                failed_action_index=None,
            )

        mapped: list[tuple[str, dict[str, Any]]] = []
        for index, block in enumerate(blocks, start=1):
            try:
                action, parameters = self._map_action(block.get("name"), block.get("input"))
            except ComputerClientError:
                return self._batch_prevalidation_failure(
                    blocks,
                    tool_ids=tool_ids,
                    message=f"Anthropic computer batch pre-validation failed at action {index}; no actions were executed.",
                    failed_action_index=index,
                )
            if action in {"screenshot", "zoom"} and index != len(blocks):
                return self._batch_prevalidation_failure(
                    blocks,
                    tool_ids=tool_ids,
                    message=f"Anthropic observation at action {index} must be the final batch action; no actions were executed.",
                    failed_action_index=index,
                )
            mapped.append((action, parameters))

        gesture_failure_index = self._validate_batch_mouse_gesture_sequence(mapped)
        if gesture_failure_index is not None:
            return self._batch_prevalidation_failure(
                blocks,
                tool_ids=tool_ids,
                message=f"Anthropic computer batch pre-validation failed at action {gesture_failure_index}; no actions were executed.",
                failed_action_index=gesture_failure_index,
            )

        self._claim_batch_ids(tool_ids)
        return self._execute_batch_response(blocks, mapped)

    def _execute_batch_response(
        self,
        blocks: Sequence[Mapping[str, Any]],
        mapped: Sequence[tuple[str, dict[str, Any]]],
    ) -> DispatchResult:
        initial = self._screenshot
        initial_dimensions = (initial.width, initial.height) if initial is not None else None
        results: list[dict[str, Any]] = []
        transport_evidence: list[Mapping[str, Any]] = []
        last_capture: _Capture | None = None
        last_success_result: dict[str, Any] | None = None
        completed_actions = 0

        for index, (block, (prevalidated_action, _)) in enumerate(zip(blocks, mapped)):
            tool_id = block["id"]
            name = block.get("name")
            pending = blocks[index:]
            current = self._screenshot
            if (
                initial_dimensions is not None
                and current is not None
                and (current.width, current.height) != initial_dimensions
                and self._anthropic_batch_coordinate_pending(pending)
            ):
                self.invalidate()
                failed_index = index + 1
                message = self._anthropic_batch_failure_text(
                    action_index=failed_index,
                    completed_actions=completed_actions,
                    outcome_unknown=False,
                    fresh_observation_required=True,
                )
                if last_capture is not None and last_success_result is not None:
                    last_success_result["content"].append(self._anthropic_image(last_capture.image_base64))
                results.append(self._tool_result(tool_id, [{"type": "text", "text": message}], is_error=True))
                results.extend(self._batch_halted_result(block["id"]) for block in blocks[index + 1:])
                return DispatchResult(
                    provider_output=results,
                    mcp_evidence=self._batch_evidence(
                        action_count=len(blocks),
                        completed_actions=completed_actions,
                        failed_action_index=failed_index,
                        outcome_unknown=False,
                        prevalidation_failed=False,
                        transport_evidence=transport_evidence,
                    ),
                )

            capture: _Capture | None = None
            action = prevalidated_action
            try:
                # Remap against the newest token so coordinate bounds and keyboard gates
                # follow every successful prior action in this batch.
                action, parameters = self._map_action(name, block.get("input"))
                staged, action, parameters = self._prepare_mouse_gesture_action(name, action, parameters)
                if staged:
                    tool_result = self._tool_result(
                        tool_id,
                        [{"type": "text", "text": _ANTHROPIC_MOUSE_GESTURE_NO_INPUT_TEXT}],
                    )
                    results.append(tool_result)
                    last_success_result = tool_result
                    continue
                if action == "wait":
                    self.invalidate()
                    time.sleep(parameters["duration"])
                    action, parameters = "screenshot", {}
                previous_screenshot = self._screenshot
                self._virtual_cursor = None
                capture = self._perform_for_provider(action, parameters)
                if name == "mouse_move":
                    self._remember_virtual_cursor((parameters["x"], parameters["y"]), previous_screenshot)
                self._validate_image_limits(capture)
            except Exception as error:
                if self._pending_mouse_gesture is not None:
                    self._clear_mouse_gesture_state()
                refusal_code = getattr(error, "refusal_code", None)
                outcome_unknown = bool(getattr(error, "outcome_unknown", False)) or (
                    refusal_code is None and action not in {"screenshot", "zoom", "wait"} and self._screenshot is None
                )
                message = self._anthropic_batch_failure_text(
                    action_index=index + 1,
                    completed_actions=completed_actions,
                    outcome_unknown=outcome_unknown,
                    fresh_observation_required=False,
                    refusal_code=refusal_code,
                )
                if last_capture is not None and last_success_result is not None:
                    if not any(item.get("type") == "image" for item in last_success_result["content"]):
                        last_success_result["content"].append(self._anthropic_image(last_capture.image_base64))
                results.append(self._tool_result(tool_id, [{"type": "text", "text": message}], is_error=True))
                results.extend(self._batch_halted_result(item["id"]) for item in blocks[index + 1:])
                return DispatchResult(
                    provider_output=results,
                    mcp_evidence=self._batch_evidence(
                        action_count=len(blocks),
                        completed_actions=completed_actions,
                        failed_action_index=index + 1,
                        outcome_unknown=outcome_unknown,
                        prevalidation_failed=False,
                        transport_evidence=transport_evidence,
                    ),
                )
            except BaseException:
                self._clear_mouse_gesture_state()
                raise

            assert capture is not None
            completed_actions += 1
            transport_evidence.append(self._batch_transport_summary(capture.metadata))
            include_image = index == len(blocks) - 1
            tool_result = self._anthropic_batch_success_result(
                tool_id,
                name if isinstance(name, str) else "",
                capture,
                include_image=include_image,
            )
            results.append(tool_result)
            last_capture = capture
            last_success_result = tool_result

        if (
            last_capture is not None
            and last_success_result is not None
            and not any(item.get("type") == "image" for item in last_success_result["content"])
        ):
            last_success_result["content"].append(self._anthropic_image(last_capture.image_base64))
        return DispatchResult(
            provider_output=results,
            mcp_evidence=self._batch_evidence(
                action_count=len(blocks),
                completed_actions=completed_actions,
                failed_action_index=None,
                outcome_unknown=False,
                prevalidation_failed=False,
                transport_evidence=transport_evidence,
            ),
        )

    def handle_response(self, response: Mapping[str, Any]) -> DispatchResult:
        gesture_expired = self._expire_mouse_gesture()
        if not isinstance(response, Mapping) or not isinstance(response.get("content"), list):
            self._clear_mouse_gesture_state()
            raise UnsupportedActionError("Expected an Anthropic Message response with content blocks.")
        blocks = response["content"]
        computer_calls = [
            block for block in blocks
            if isinstance(block, Mapping)
            and block.get("type") == "tool_use"
            and block.get("toolset_name") == "computer"
        ]
        incompatible_tool_use = any(
            isinstance(block, Mapping)
            and block.get("type") == "tool_use"
            and block.get("toolset_name") != "computer"
            for block in blocks
        )
        gesture_tool_use = any(
            block.get("name") in {"left_mouse_down", "left_mouse_up"}
            for block in computer_calls
        )
        if incompatible_tool_use and (self._pending_mouse_gesture is not None or gesture_tool_use):
            self._clear_mouse_gesture_state()
            if computer_calls:
                return self._error_results(
                    computer_calls,
                    "No mouse input was sent. The mouse gesture was rejected because another tool was requested.",
                )
            return DispatchResult(provider_output=[], mcp_evidence={})
        if incompatible_tool_use:
            # Another tool may change the UI independently; do not reuse an old
            # virtual cursor after handling this mixed response.
            self._virtual_cursor = None
        if not computer_calls:
            if self._pending_mouse_gesture is not None or incompatible_tool_use:
                self._clear_mouse_gesture_state()
            return DispatchResult(provider_output=[], mcp_evidence={})
        if gesture_expired:
            message = "No mouse input was sent. Capture a fresh screenshot before further input."
            if len(computer_calls) > 1:
                tool_ids, _ = self._validated_batch_ids(computer_calls)
                return self._batch_prevalidation_failure(
                    computer_calls,
                    tool_ids=tool_ids,
                    message=message,
                    failed_action_index=1,
                )
            return self._error_results(computer_calls, message)
        if len(computer_calls) > 1:
            result = self._handle_batch_response(
                computer_calls,
                stop_reason_valid=response.get("stop_reason") == "tool_use",
            )
            if incompatible_tool_use:
                self._virtual_cursor = None
            return result
        if response.get("stop_reason") != "tool_use":
            self._clear_mouse_gesture_state()
            return self._error_results(computer_calls, "Anthropic response was not stopped for tool use.")

        block = computer_calls[0]
        try:
            tool_id = _require_string(block.get("id"), "tool_use id")
        except ComputerClientError:
            self._clear_mouse_gesture_state()
            raise
        action: str | None = None
        input_dispatched = False
        gesture_was_pending = self._pending_mouse_gesture is not None
        try:
            self._claim_provider_id(tool_id)
            action, parameters = self._map_action(block.get("name"), block.get("input"))
            staged, action, parameters = self._prepare_mouse_gesture_action(
                block.get("name"), action, parameters
            )
            if staged:
                return DispatchResult(
                    provider_output=[
                        self._tool_result(
                            tool_id,
                            [{"type": "text", "text": _ANTHROPIC_MOUSE_GESTURE_NO_INPUT_TEXT}],
                        )
                    ],
                    mcp_evidence={},
                )
            if action == "wait":
                self.invalidate()
                time.sleep(parameters["duration"])
                action, parameters = "screenshot", {}
            previous_screenshot = self._screenshot
            self._virtual_cursor = None
            capture = self._perform_for_provider(action, parameters)
            if block.get("name") == "mouse_move" and not incompatible_tool_use:
                self._remember_virtual_cursor((parameters["x"], parameters["y"]), previous_screenshot)
            elif block.get("name") == "mouse_move":
                self._virtual_cursor = None
            input_dispatched = action not in {"screenshot", "zoom"}
            self._validate_image_limits(capture)
        except ComputerClientError as error:
            if self._pending_mouse_gesture is not None:
                self._clear_mouse_gesture_state()
            message = (
                _ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT
                if isinstance(error, _AnthropicMouseGestureError)
                or (gesture_was_pending and block.get("name") == "mouse_move")
                else str(error)
            )
            if input_dispatched or getattr(error, "outcome_unknown", False):
                if "Do not resend it" not in message:
                    message += (
                        " The input may have been posted and its effect is unverified. "
                        "Do not resend it; capture a fresh screenshot before any further input."
                    )
            return self._error_results(
                [block],
                message,
                claim_ids=tool_id not in self._seen_provider_ids,
            )
        except BaseException:
            self._clear_mouse_gesture_state()
            raise

        content: list[dict[str, Any]]
        if action == "screenshot":
            content = [
                {
                    "type": "text",
                    "text": "This image is the selected app window only. Coordinates use its top-left image-pixel origin; the full desktop is not captured.",
                },
                self._anthropic_image(capture.image_base64),
            ]
        elif action == "zoom":
            content = [
                {
                    "type": "text",
                    "text": "This read-only image is a crop of the selected app window. Coordinates for future actions remain in the original full-window screenshot pixel space; the full desktop is not captured.",
                },
                self._anthropic_image(capture.image_base64),
            ]
        else:
            content = [
                {
                    "type": "text",
                    "text": (
                        "MacControl reports event_posted=true, delivered=unknown, verified=false. "
                        "The event receipt and UI effect are unverified; inspect this screenshot before deciding what to do next."
                    ),
                },
                self._anthropic_image(capture.image_base64),
            ]
        provider_output = [
            {
                "type": "tool_result",
                "tool_use_id": tool_id,
                "toolset_name": "computer",
                "content": content,
            }
        ]
        return self._evidence_result(capture, provider_output)

    def _validate_image_limits(self, capture: _Capture) -> None:
        # computer_toolset_20260801 accepts at most 2,576 px on the long edge and
        # 4,784 visual tokens. Do not resize here: returned coordinates must stay
        # in the exact image-pixel space exposed by MacControl.
        visual_tokens = ((capture.width + 27) // 28) * ((capture.height + 27) // 28)
        if max(capture.width, capture.height) > 2576 or visual_tokens > 4784:
            self.invalidate()
            raise UnsupportedActionError(
                "MacControl's window image exceeds the current Anthropic computer-tool image limits. "
                "This adapter does not resize screenshots or remap coordinates; capture a smaller "
                "window image before starting a new provider turn."
            )

    def _error_results(
        self,
        blocks: Sequence[Mapping[str, Any]],
        message: str,
        *,
        claim_ids: bool = True,
    ) -> DispatchResult:
        results: list[dict[str, Any]] = []
        for block in blocks:
            tool_id = block.get("id")
            if not isinstance(tool_id, str) or not tool_id:
                raise UnsupportedActionError("Anthropic computer tool_use block has no valid id.")
            if claim_ids:
                self._claim_provider_id(tool_id)
            results.append({
                "type": "tool_result",
                "tool_use_id": tool_id,
                "toolset_name": "computer",
                "content": [{"type": "text", "text": message}],
                "is_error": True,
            })
        return DispatchResult(provider_output=results, mcp_evidence={})

    @staticmethod
    def _anthropic_image(image_base64: str) -> dict[str, Any]:
        return {
            "type": "image",
            "source": {
                "type": "base64",
                "media_type": "image/jpeg",
                "data": image_base64,
            },
        }

    def _map_action(self, name: Any, raw: Any) -> tuple[str, dict[str, Any]]:
        if not isinstance(name, str) or not isinstance(raw, Mapping):
            raise UnsupportedActionError("Anthropic computer tool_use needs a name and object input.")
        if name == "screenshot":
            _reject_extra_keys(raw, set(), name)
            return "screenshot", {}
        if name == "zoom":
            _reject_extra_keys(raw, {"region"}, name)
            region = raw.get("region")
            screenshot = self._screenshot
            if screenshot is None:
                raise StaleScreenshotError("Request a fresh MacControl screenshot before zoom.")
            if not isinstance(region, (list, tuple)) or len(region) != 4:
                raise UnsupportedActionError("Anthropic zoom region must contain four exact screenshot-pixel integers.")
            x0, y0, x1, y1 = region
            if not all(_is_int(value) for value in region):
                raise UnsupportedActionError("Anthropic zoom region must contain four exact screenshot-pixel integers.")
            if x0 < 0 or y0 < 0 or x1 <= x0 or y1 <= y0 or x1 > screenshot.width or y1 > screenshot.height:
                raise UnsupportedActionError("Anthropic zoom region must be a positive rectangle inside the latest screenshot.")
            return "zoom", {
                "region": {"x": x0, "y": y0, "width": x1 - x0, "height": y1 - y0}
            }
        if name == "wait":
            _reject_extra_keys(raw, {"duration"}, name)
            duration = raw.get("duration")
            error_message = (
                f"Anthropic wait duration must be a finite number from 0 to {_ANTHROPIC_WAIT_MAX_SECONDS:g} seconds."
            )
            if isinstance(duration, bool) or not isinstance(duration, (int, float)):
                raise UnsupportedActionError(error_message)
            try:
                duration_seconds = float(duration)
            except (OverflowError, ValueError):
                raise UnsupportedActionError(error_message) from None
            if (
                not math.isfinite(duration_seconds)
                or duration_seconds < 0
                or duration_seconds > _ANTHROPIC_WAIT_MAX_SECONDS
            ):
                raise UnsupportedActionError(error_message)
            return "wait", {"duration": duration_seconds}
        if name in {"left_mouse_down", "left_mouse_up"}:
            _reject_extra_keys(raw, set(), name)
            return name, {}
        if name == "mouse_move":
            _reject_extra_keys(raw, {"coordinate"}, name)
            x, y = _point(raw.get("coordinate"))
            self._check_point(x, y)
            return "move", {"x": x, "y": y}
        if name in {"left_click", "right_click", "middle_click", "double_click", "triple_click"}:
            _reject_extra_keys(raw, {"coordinate", "text"}, name)
            modifiers = _parse_anthropic_mouse_modifiers(raw.get("text"), name)
            x, y = _point(raw.get("coordinate"))
            self._check_point(x, y)
            action = {
                "left_click": "click",
                "right_click": "right_click",
                "middle_click": "middle_click",
                "double_click": "double_click",
                "triple_click": "triple_click",
            }[name]
            parameters = {"x": x, "y": y}
            if modifiers:
                parameters["modifiers"] = modifiers
            return action, parameters
        if name == "left_click_drag":
            _reject_extra_keys(raw, {"start_coordinate", "coordinate", "text"}, name)
            modifiers = _parse_anthropic_mouse_modifiers(raw.get("text"), name)
            start_x, start_y = _point(raw.get("start_coordinate"), "start_coordinate")
            end_x, end_y = _point(raw.get("coordinate"))
            self._check_point(start_x, start_y)
            self._check_point(end_x, end_y)
            parameters = {
                "x": start_x,
                "y": start_y,
                "to_x": end_x,
                "to_y": end_y,
            }
            if modifiers:
                parameters["modifiers"] = modifiers
            return "drag", parameters
        if name == "scroll":
            _reject_extra_keys(raw, {"scroll_direction", "scroll_amount", "coordinate", "text"}, name)
            modifiers = _parse_anthropic_mouse_modifiers(raw.get("text"), name)
            x, y = _point(raw.get("coordinate"))
            self._check_point(x, y)
            direction = raw.get("scroll_direction")
            amount = raw.get("scroll_amount")
            if (
                not isinstance(direction, str)
                or direction not in {"up", "down", "left", "right"}
                or isinstance(amount, bool)
                or not isinstance(amount, (int, float))
                or not math.isfinite(amount)
                or int(amount) != amount
                or amount <= 0
                or amount > _SCROLL_LIMIT
            ):
                raise UnsupportedActionError(
                    f"Anthropic scroll direction must be up/down/left/right and amount an integer from 1 to {_SCROLL_LIMIT}."
                )
            lines = int(amount)
            vertical = lines if direction == "up" else -lines if direction == "down" else 0
            horizontal = lines if direction == "left" else -lines if direction == "right" else 0
            parameters = {"x": x, "y": y, "vertical": vertical, "horizontal": horizontal}
            if modifiers:
                parameters["modifiers"] = modifiers
            return "scroll", parameters
        if name == "type":
            _reject_extra_keys(raw, {"text"}, name)
            text = raw.get("text")
            if not isinstance(text, str) or not text or len(text) > _TEXT_LIMIT:
                raise UnsupportedActionError(f"Anthropic type text must contain 1 to {_TEXT_LIMIT} characters.")
            return "type", {"text": text}
        if name == "key":
            _reject_extra_keys(raw, {"text", "repeat"}, name)
            repeat = raw.get("repeat", 1)
            if not _is_int(repeat) or not 1 <= repeat <= 100:
                raise UnsupportedActionError("Anthropic key repeat must be an integer from 1 to 100.")
            key, modifiers = _parse_key_chord(raw.get("text"))
            parameters: dict[str, Any] = {"key": key, "modifiers": modifiers}
            if repeat > 1:
                parameters["repeat"] = repeat
            return "key", parameters
        if name == "hold_key":
            _reject_extra_keys(raw, {"text", "duration"}, name)
            key, modifiers = _parse_key_chord(raw.get("text"))
            hold_ms = self._hold_key_duration_ms(raw.get("duration"))
            return "key", {"key": key, "modifiers": modifiers, "hold_ms": hold_ms}
        raise UnsupportedActionError(f"Anthropic computer member {name!r} is not supported.")

    @staticmethod
    def _hold_key_duration_ms(value: Any) -> int:
        message = "Anthropic hold_key duration must be an exact whole-millisecond value from 0.001 to 1 second."
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise UnsupportedActionError(message)
        try:
            seconds = float(value)
        except (OverflowError, ValueError):
            raise UnsupportedActionError(message) from None
        milliseconds = seconds * 1000.0
        if (
            not math.isfinite(seconds)
            or seconds <= 0
            or seconds > 1
            or not math.isfinite(milliseconds)
            or not milliseconds.is_integer()
            or not 1 <= milliseconds <= 1000
        ):
            raise UnsupportedActionError(message)
        return int(milliseconds)


class AsyncAnthropicComputerAdapter(AnthropicComputerAdapter):
    """Async counterpart to :class:`AnthropicComputerAdapter` for one MCP session."""

    def __init__(
        self,
        transport: AsyncToolsCallTransport,
        *,
        app: str,
        window_id: int | None = None,
        full_resolution: bool = False,
        timeout: float = 60.0,
        timeline: OperationTimeline | None = None,
    ) -> None:
        super().__init__(
            transport,  # type: ignore[arg-type]
            app=app,
            window_id=window_id,
            full_resolution=full_resolution,
            timeout=timeout,
            timeline=timeline,
        )

    async def _handle_batch_response_async(
        self,
        blocks: Sequence[Mapping[str, Any]],
        *,
        stop_reason_valid: bool,
    ) -> DispatchResult:
        tool_ids, id_failure_index = self._validated_batch_ids(blocks)
        if id_failure_index is not None:
            return self._batch_prevalidation_failure(
                blocks,
                tool_ids=tool_ids,
                message="Anthropic computer batch has an invalid, duplicate, or already used tool_use id; no actions were executed.",
                failed_action_index=id_failure_index,
            )
        if not stop_reason_valid:
            return self._batch_prevalidation_failure(
                blocks,
                tool_ids=tool_ids,
                message="Anthropic response was not stopped for tool use; no actions were executed.",
                failed_action_index=None,
            )
        if len(blocks) > _ANTHROPIC_MAX_BATCH_ACTIONS:
            return self._batch_prevalidation_failure(
                blocks,
                tool_ids=tool_ids,
                message=f"Anthropic computer batch exceeds {_ANTHROPIC_MAX_BATCH_ACTIONS} actions; no actions were executed.",
                failed_action_index=None,
            )

        mapped: list[tuple[str, dict[str, Any]]] = []
        for index, block in enumerate(blocks, start=1):
            try:
                action, parameters = self._map_action(block.get("name"), block.get("input"))
            except ComputerClientError:
                return self._batch_prevalidation_failure(
                    blocks,
                    tool_ids=tool_ids,
                    message=f"Anthropic computer batch pre-validation failed at action {index}; no actions were executed.",
                    failed_action_index=index,
                )
            if action in {"screenshot", "zoom"} and index != len(blocks):
                return self._batch_prevalidation_failure(
                    blocks,
                    tool_ids=tool_ids,
                    message=f"Anthropic observation at action {index} must be the final batch action; no actions were executed.",
                    failed_action_index=index,
                )
            mapped.append((action, parameters))

        gesture_failure_index = self._validate_batch_mouse_gesture_sequence(mapped)
        if gesture_failure_index is not None:
            return self._batch_prevalidation_failure(
                blocks,
                tool_ids=tool_ids,
                message=f"Anthropic computer batch pre-validation failed at action {gesture_failure_index}; no actions were executed.",
                failed_action_index=gesture_failure_index,
            )

        self._claim_batch_ids(tool_ids)
        return await self._execute_batch_response_async(blocks, mapped)

    async def _execute_batch_response_async(
        self,
        blocks: Sequence[Mapping[str, Any]],
        mapped: Sequence[tuple[str, dict[str, Any]]],
    ) -> DispatchResult:
        initial = self._screenshot
        initial_dimensions = (initial.width, initial.height) if initial is not None else None
        results: list[dict[str, Any]] = []
        transport_evidence: list[Mapping[str, Any]] = []
        last_capture: _Capture | None = None
        last_success_result: dict[str, Any] | None = None
        completed_actions = 0

        for index, (block, (prevalidated_action, _)) in enumerate(zip(blocks, mapped)):
            tool_id = block["id"]
            name = block.get("name")
            pending = blocks[index:]
            current = self._screenshot
            if (
                initial_dimensions is not None
                and current is not None
                and (current.width, current.height) != initial_dimensions
                and self._anthropic_batch_coordinate_pending(pending)
            ):
                self.invalidate()
                failed_index = index + 1
                message = self._anthropic_batch_failure_text(
                    action_index=failed_index,
                    completed_actions=completed_actions,
                    outcome_unknown=False,
                    fresh_observation_required=True,
                )
                if last_capture is not None and last_success_result is not None:
                    last_success_result["content"].append(self._anthropic_image(last_capture.image_base64))
                results.append(self._tool_result(tool_id, [{"type": "text", "text": message}], is_error=True))
                results.extend(self._batch_halted_result(item["id"]) for item in blocks[index + 1:])
                return DispatchResult(
                    provider_output=results,
                    mcp_evidence=self._batch_evidence(
                        action_count=len(blocks),
                        completed_actions=completed_actions,
                        failed_action_index=failed_index,
                        outcome_unknown=False,
                        prevalidation_failed=False,
                        transport_evidence=transport_evidence,
                    ),
                )

            capture: _Capture | None = None
            action = prevalidated_action
            try:
                # Resolve state dependent coordinates and gesture state against
                # the latest screenshot token after each preceding batch item.
                action, parameters = self._map_action(name, block.get("input"))
                staged, action, parameters = self._prepare_mouse_gesture_action(
                    name, action, parameters
                )
                if staged:
                    tool_result = self._tool_result(
                        tool_id,
                        [{"type": "text", "text": _ANTHROPIC_MOUSE_GESTURE_NO_INPUT_TEXT}],
                    )
                    results.append(tool_result)
                    last_success_result = tool_result
                    continue
                if action == "wait":
                    self.invalidate()
                    await asyncio.sleep(parameters["duration"])
                    action, parameters = "screenshot", {}
                previous_screenshot = self._screenshot
                self._virtual_cursor = None
                capture = await self._perform_for_provider_async(action, parameters)
                if name == "mouse_move":
                    self._remember_virtual_cursor((parameters["x"], parameters["y"]), previous_screenshot)
                self._validate_image_limits(capture)
            except Exception as error:
                if self._pending_mouse_gesture is not None:
                    self._clear_mouse_gesture_state()
                refusal_code = getattr(error, "refusal_code", None)
                outcome_unknown = bool(getattr(error, "outcome_unknown", False)) or (
                    refusal_code is None and action not in {"screenshot", "zoom", "wait"} and self._screenshot is None
                )
                message = self._anthropic_batch_failure_text(
                    action_index=index + 1,
                    completed_actions=completed_actions,
                    outcome_unknown=outcome_unknown,
                    fresh_observation_required=False,
                    refusal_code=refusal_code,
                )
                if last_capture is not None and last_success_result is not None:
                    last_success_result["content"].append(self._anthropic_image(last_capture.image_base64))
                results.append(self._tool_result(tool_id, [{"type": "text", "text": message}], is_error=True))
                results.extend(self._batch_halted_result(item["id"]) for item in blocks[index + 1:])
                return DispatchResult(
                    provider_output=results,
                    mcp_evidence=self._batch_evidence(
                        action_count=len(blocks),
                        completed_actions=completed_actions,
                        failed_action_index=index + 1,
                        outcome_unknown=outcome_unknown,
                        prevalidation_failed=False,
                        transport_evidence=transport_evidence,
                    ),
                )
            except BaseException:
                self._clear_mouse_gesture_state()
                raise

            assert capture is not None
            completed_actions += 1
            transport_evidence.append(self._batch_transport_summary(capture.metadata))
            tool_result = self._anthropic_batch_success_result(
                tool_id,
                name if isinstance(name, str) else "",
                capture,
                include_image=index == len(blocks) - 1,
            )
            results.append(tool_result)
            last_capture = capture
            last_success_result = tool_result

        if (
            last_capture is not None
            and last_success_result is not None
            and not any(item.get("type") == "image" for item in last_success_result["content"])
        ):
            last_success_result["content"].append(self._anthropic_image(last_capture.image_base64))
        return DispatchResult(
            provider_output=results,
            mcp_evidence=self._batch_evidence(
                action_count=len(blocks),
                completed_actions=completed_actions,
                failed_action_index=None,
                outcome_unknown=False,
                prevalidation_failed=False,
                transport_evidence=transport_evidence,
            ),
        )

    async def handle_response(self, response: Mapping[str, Any]) -> DispatchResult:
        gesture_expired = self._expire_mouse_gesture()
        if not isinstance(response, Mapping) or not isinstance(response.get("content"), list):
            self._clear_mouse_gesture_state()
            raise UnsupportedActionError("Expected an Anthropic Message response with content blocks.")
        blocks = response["content"]
        computer_calls = [
            block for block in blocks
            if isinstance(block, Mapping)
            and block.get("type") == "tool_use"
            and block.get("toolset_name") == "computer"
        ]
        incompatible_tool_use = any(
            isinstance(block, Mapping)
            and block.get("type") == "tool_use"
            and block.get("toolset_name") != "computer"
            for block in blocks
        )
        gesture_tool_use = any(
            block.get("name") in {"left_mouse_down", "left_mouse_up"}
            for block in computer_calls
        )
        if incompatible_tool_use and (self._pending_mouse_gesture is not None or gesture_tool_use):
            self._clear_mouse_gesture_state()
            if computer_calls:
                return self._error_results(
                    computer_calls,
                    "No mouse input was sent. The mouse gesture was rejected because another tool was requested.",
                )
            return DispatchResult(provider_output=[], mcp_evidence={})
        if incompatible_tool_use:
            self._virtual_cursor = None
        if not computer_calls:
            if self._pending_mouse_gesture is not None or incompatible_tool_use:
                self._clear_mouse_gesture_state()
            return DispatchResult(provider_output=[], mcp_evidence={})
        if gesture_expired:
            message = "No mouse input was sent. Capture a fresh screenshot before further input."
            if len(computer_calls) > 1:
                tool_ids, _ = self._validated_batch_ids(computer_calls)
                return self._batch_prevalidation_failure(
                    computer_calls,
                    tool_ids=tool_ids,
                    message=message,
                    failed_action_index=1,
                )
            return self._error_results(computer_calls, message)
        if len(computer_calls) > 1:
            result = await self._handle_batch_response_async(
                computer_calls,
                stop_reason_valid=response.get("stop_reason") == "tool_use",
            )
            if incompatible_tool_use:
                self._virtual_cursor = None
            return result
        if response.get("stop_reason") != "tool_use":
            self._clear_mouse_gesture_state()
            return self._error_results(computer_calls, "Anthropic response was not stopped for tool use.")

        block = computer_calls[0]
        try:
            tool_id = _require_string(block.get("id"), "tool_use id")
        except ComputerClientError:
            self._clear_mouse_gesture_state()
            raise
        action: str | None = None
        input_dispatched = False
        gesture_was_pending = self._pending_mouse_gesture is not None
        try:
            self._claim_provider_id(tool_id)
            action, parameters = self._map_action(block.get("name"), block.get("input"))
            staged, action, parameters = self._prepare_mouse_gesture_action(
                block.get("name"), action, parameters
            )
            if staged:
                return DispatchResult(
                    provider_output=[
                        self._tool_result(
                            tool_id,
                            [{"type": "text", "text": _ANTHROPIC_MOUSE_GESTURE_NO_INPUT_TEXT}],
                        )
                    ],
                    mcp_evidence={},
                )
            if action == "wait":
                self.invalidate()
                await asyncio.sleep(parameters["duration"])
                action, parameters = "screenshot", {}
            previous_screenshot = self._screenshot
            self._virtual_cursor = None
            capture = await self._perform_for_provider_async(action, parameters)
            if block.get("name") == "mouse_move" and not incompatible_tool_use:
                self._remember_virtual_cursor((parameters["x"], parameters["y"]), previous_screenshot)
            elif block.get("name") == "mouse_move":
                self._virtual_cursor = None
            input_dispatched = action not in {"screenshot", "zoom"}
            self._validate_image_limits(capture)
        except ComputerClientError as error:
            if self._pending_mouse_gesture is not None:
                self._clear_mouse_gesture_state()
            message = (
                _ANTHROPIC_MOUSE_GESTURE_REJECTED_TEXT
                if isinstance(error, _AnthropicMouseGestureError)
                or (gesture_was_pending and block.get("name") == "mouse_move")
                else str(error)
            )
            if input_dispatched or getattr(error, "outcome_unknown", False):
                if "Do not resend it" not in message:
                    message += (
                        " The input may have been posted and its effect is unverified. "
                        "Do not resend it; capture a fresh screenshot before any further input."
                    )
            return self._error_results(
                [block],
                message,
                claim_ids=tool_id not in self._seen_provider_ids,
            )
        except BaseException:
            self._clear_mouse_gesture_state()
            raise

        if action == "screenshot":
            content: list[dict[str, Any]] = [
                {
                    "type": "text",
                    "text": "This image is the selected app window only. Coordinates use its top-left image-pixel origin; the full desktop is not captured.",
                },
                self._anthropic_image(capture.image_base64),
            ]
        elif action == "zoom":
            content = [
                {
                    "type": "text",
                    "text": "This read-only image is a crop of the selected app window. Coordinates for future actions remain in the original full-window screenshot pixel space; the full desktop is not captured.",
                },
                self._anthropic_image(capture.image_base64),
            ]
        else:
            content = [
                {
                    "type": "text",
                    "text": (
                        "MacControl reports event_posted=true, delivered=unknown, verified=false. "
                        "The event receipt and UI effect are unverified; inspect this screenshot before deciding what to do next."
                    ),
                },
                self._anthropic_image(capture.image_base64),
            ]
        provider_output = [
            {
                "type": "tool_result",
                "tool_use_id": tool_id,
                "toolset_name": "computer",
                "content": content,
            }
        ]
        return self._evidence_result(capture, provider_output)


__all__ = [
    "ANTHROPIC_TOOLSET",
    "AsyncAnthropicComputerAdapter",
    "AsyncOpenAIComputerAdapter",
    "AsyncToolsCallTransport",
    "ComputerClientError",
    "DispatchResult",
    "MCPDispatchError",
    "MCPProtocolError",
    "OpenAIComputerAdapter",
    "OpenAIComputerBatchError",
    "AnthropicComputerAdapter",
    "StaleScreenshotError",
    "ToolsCallTransport",
    "UnsupportedActionError",
]
