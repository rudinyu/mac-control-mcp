"""Caller-owned, SDK-free workflows for the existing MacControl browser tools.

The runner keeps one injected MCP transport for one already initialized MCP
session. It sends one ``tools/call`` at a time and never owns a provider loop,
browser connection, credential, or persistent workflow state.
"""

from __future__ import annotations

import asyncio
import inspect
import json
import math
import re
import time
import unicodedata
from collections.abc import Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass
from typing import Any, Protocol
from urllib.parse import unquote_to_bytes, urlsplit

from clients.maccontrol_operation_timeline import (
    MAX_DURATION_MS,
    OperationTimeline,
    transport_failure_kind,
)
from clients.maccontrol_native_app_workflow import (
    NativeOpenPanelReceiverReceiptResult,
    run_native_open_panel_receiver_receipt_workflow,
    run_native_open_panel_receiver_receipt_workflow_async,
)
from clients.maccontrol_browser_snapshot_diff import diff_browser_snapshots


_SNAPSHOT_TOOL = "mac_browser_snapshot"
_ACTION_TOOL = "mac_browser_action"
_NAVIGATE_TOOL = "mac_browser_navigate"
_BROWSERS = {"chrome", "firefox", "safari"}
_ACTIONS = {"click", "fill_text", "check", "uncheck", "select_option", "scroll_into_view"}
_STEP_KINDS = {
    "locate", "action", "wait_visible_text", "readback", "navigate",
    "wait_for_locator", "wait_for_file_selected", "wait_for_snapshot_change",
}
_IDENTIFIER = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
_CONTENT_CURSOR = re.compile(r"bcp-[0-9a-f]{48}")
_MAX_STEPS = 32
_MAX_TOTAL_TIMEOUT_MS = 120_000
_MAX_STEP_TIMEOUT_MS = 30_000
_MAX_SNAPSHOT_CHANGE_OBSERVATIONS = 64
_MAX_EXPECTED_TEXT = 400
_MAX_ACTION_TEXT = 2_000
_MAX_NAVIGATION_URL_CHARS = 4_096
_MAX_CALL_TIMEOUT_SECONDS = 10.0
MAX_VISIBLE_CONTENT_PAGES = 16
MAX_VISIBLE_CONTENT_TEXT_CHARS = 96_000
_MAX_CONTENT_PAGES = MAX_VISIBLE_CONTENT_PAGES
_MAX_VISIBLE_CONTENT_BLOCKS_PER_PAGE = 40
_MAX_VISIBLE_CONTENT_PAGE_CHARS = 6_000
_MAX_VISIBLE_CONTENT_BLOCK_CHARS = 400
_VISIBLE_CONTENT_TYPES = {"heading", "paragraph", "list_item", "table_cell"}
_WORKFLOW_JSON_SCHEMA = "maccontrol.browser-workflow"
_WORKFLOW_JSON_VERSION = 1
_MAX_WORKFLOW_JSON_BYTES = 65_536
_VISUAL_FALLBACK = "computer_use_visual"


class ToolsCallTransport(Protocol):
    """Synchronous caller-owned transport for one tool call in an existing MCP session."""

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]: ...


class AsyncToolsCallTransport(Protocol):
    """Asynchronous caller-owned transport for one existing MCP session."""

    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]: ...


class WorkflowDefinitionError(ValueError):
    """A workflow is invalid; validation happens before any tool call."""


@dataclass(frozen=True)
class Locator:
    """Exact snapshot match; ``label`` is compared with the item's ``text``."""

    role: str
    label: str


@dataclass(frozen=True)
class WorkflowStep:
    """One read, one bounded wait, or one single browser operation."""

    step_id: str
    kind: str
    locator: Locator | None = None
    action: str | None = None
    text: str | None = None
    expected_text: str | None = None
    timeout_ms: int = 5_000
    poll_interval_ms: int = 100
    url: str | None = None
    present: bool = True
    skip_if_missing: bool = False
    include_diff: bool = False
    require_file_selected: Locator | None = None

    @classmethod
    def locate(
        cls, step_id: str, *, role: str, label: str, timeout_ms: int = 5_000
    ) -> "WorkflowStep":
        return cls(step_id=step_id, kind="locate", locator=Locator(role, label), timeout_ms=timeout_ms)

    @classmethod
    def act(
        cls,
        step_id: str,
        *,
        role: str,
        label: str,
        action: str,
        text: str | None = None,
        timeout_ms: int = 5_000,
        skip_if_missing: bool = False,
        require_file_selected: Locator | None = None,
    ) -> "WorkflowStep":
        return cls(step_id=step_id, kind="action", locator=Locator(role, label), action=action,
                   text=text, timeout_ms=timeout_ms, skip_if_missing=skip_if_missing,
                   require_file_selected=require_file_selected)

    @classmethod
    def wait_for_text(
        cls,
        step_id: str,
        *,
        expected_text: str,
        timeout_ms: int = 5_000,
        poll_interval_ms: int = 100,
        present: bool = True,
    ) -> "WorkflowStep":
        """Wait for expected text to appear or for a complete scan to confirm absence."""

        return cls(step_id=step_id, kind="wait_visible_text", expected_text=expected_text,
                   timeout_ms=timeout_ms, poll_interval_ms=poll_interval_ms, present=present)

    @classmethod
    def wait_for_locator(
        cls,
        step_id: str,
        *,
        role: str,
        label: str,
        timeout_ms: int = 5_000,
        poll_interval_ms: int = 100,
        present: bool = True,
    ) -> "WorkflowStep":
        """Wait for exact role/label presence or absence in read-only snapshots."""

        return cls(
            step_id=step_id,
            kind="wait_for_locator",
            locator=Locator(role, label),
            timeout_ms=timeout_ms,
            poll_interval_ms=poll_interval_ms,
            present=present,
        )

    @classmethod
    def wait_for_file_selected(
        cls,
        step_id: str,
        locator: Locator,
        *,
        timeout_ms: int = 5_000,
        poll_interval_ms: int = 100,
    ) -> "WorkflowStep":
        """Wait for one exact file input to report its selected state in fresh snapshots."""

        return cls(
            step_id=step_id,
            kind="wait_for_file_selected",
            locator=locator,
            timeout_ms=timeout_ms,
            poll_interval_ms=poll_interval_ms,
        )

    @classmethod
    def wait_for_snapshot_change(
        cls,
        step_id: str,
        *,
        timeout_ms: int = 5_000,
        poll_interval_ms: int = 100,
        include_diff: bool = False,
    ) -> "WorkflowStep":
        """Wait for a complete control snapshot to change and stabilize.

        ``include_diff`` opts into returning only safe added/removed controls
        after the changed snapshot has been observed twice.
        """

        return cls(
            step_id=step_id,
            kind="wait_for_snapshot_change",
            timeout_ms=timeout_ms,
            poll_interval_ms=poll_interval_ms,
            include_diff=include_diff,
        )

    @classmethod
    def readback_text(
        cls, step_id: str, *, expected_text: str, timeout_ms: int = 5_000
    ) -> "WorkflowStep":
        return cls(step_id=step_id, kind="readback", expected_text=expected_text, timeout_ms=timeout_ms)

    @classmethod
    def navigate_to(
        cls, step_id: str, url: str, *, timeout_ms: int = 5_000
    ) -> "WorkflowStep":
        """Navigate the existing authorized tab once; the URL is sensitive workflow text."""

        return cls(step_id=step_id, kind="navigate", url=url, timeout_ms=timeout_ms)


@dataclass(frozen=True)
class BrowserWorkflow:
    """A named workflow definition owned by the calling process."""

    name: str
    browser: str
    tab_id: int
    steps: tuple[WorkflowStep, ...]

    def to_json(self, *, include_sensitive_text: bool = False) -> str:
        """Return deterministic JSON; text fields require explicit opt-in."""

        return _workflow_to_json(self, include_sensitive_text=include_sensitive_text)

    @classmethod
    def from_json(cls, raw: str, *, tab_id: int) -> "BrowserWorkflow":
        """Load a validated definition bound to the caller's current browser tab."""

        return _workflow_from_json(raw, tab_id=tab_id, workflow_type=cls)


@dataclass
class StepEvidence:
    """Redacted last-known state for one workflow step."""

    step_id: str
    state: str = "not_run"
    match_count: int | None = None
    delivered: bool | None = None
    verified: bool | None = None
    observed: bool | None = None
    observation_count: int | None = None
    snapshot_diff: dict[str, list[dict[str, Any]]] | None = None
    fallback: str | None = None

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {"step_id": self.step_id, "state": self.state}
        if self.match_count is not None:
            result["match_count"] = self.match_count
        if self.delivered is not None:
            result["delivered"] = self.delivered
        elif self.state == "outcome_unknown":
            result["delivered"] = None
        if self.verified is not None:
            result["verified"] = self.verified
        if type(self.fallback) is str and self.fallback == _VISUAL_FALLBACK:
            result["fallback"] = self.fallback
        if self.observed is not None:
            result["observed"] = self.observed
        if self.observation_count is not None:
            result["observation_count"] = self.observation_count
        if self.snapshot_diff is not None:
            result["snapshot_diff"] = self.snapshot_diff
        return result


@dataclass(frozen=True)
class WorkflowResult:
    workflow: str
    state: str
    stop_reason: str | None
    last_confirmed_step_id: str | None
    steps: tuple[StepEvidence, ...]

    def as_dict(self) -> dict[str, Any]:
        """Return only compact evidence; never include page text, URLs, or values."""

        return {
            "workflow": self.workflow,
            "state": self.state,
            "stop_reason": self.stop_reason,
            "last_confirmed_step_id": self.last_confirmed_step_id,
            "steps": [step.as_dict() for step in self.steps],
        }


def _validate_navigation_url(value: Any) -> str:
    """Validate a destination locally without including it in any error text."""

    if type(value) is not str or not value or len(value) > _MAX_NAVIGATION_URL_CHARS:
        raise WorkflowDefinitionError("navigation URL is invalid")
    try:
        value.encode("utf-8", errors="strict")
        if any(character.isspace() or unicodedata.category(character) == "Cc" for character in value):
            raise ValueError("navigation URL contains whitespace or control characters")
        parsed = urlsplit(value)
        if (parsed.scheme.lower() not in {"http", "https"} or not parsed.netloc or
                parsed.hostname is None or not parsed.hostname or "@" in parsed.netloc or
                parsed.username is not None or parsed.password is not None):
            raise ValueError("navigation URL is not an absolute HTTP(S) URL")
        authority = parsed.netloc
        if authority.startswith("["):
            closing_bracket = authority.find("]")
            if closing_bracket < 0:
                raise ValueError("navigation URL host is invalid")
            suffix = authority[closing_bracket + 1:]
            if suffix and (not suffix.startswith(":") or not suffix[1:].isascii() or not suffix[1:].isdigit()):
                raise ValueError("navigation URL port is invalid")
        elif authority.count(":") > 1:
            raise ValueError("navigation URL host is invalid")
        elif ":" in authority:
            explicit_port = authority.rsplit(":", 1)[1]
            if not explicit_port.isascii() or not explicit_port.isdigit():
                raise ValueError("navigation URL port is invalid")
        # Accessing port validates both its syntax and range; an explicit empty port was
        # rejected above because it is not an ASCII decimal string.
        _ = parsed.port
    except (UnicodeEncodeError, ValueError, UnicodeError):
        raise WorkflowDefinitionError("navigation URL is invalid") from None
    return value


def _navigation_target(value: Any, *, require_redacted: bool = False) -> tuple[str, str, int, bytes] | None:
    try:
        url = _validate_navigation_url(value)
        parsed = urlsplit(url)
        if require_redacted and (parsed.query or parsed.fragment or "?" in url or "#" in url):
            return None
        host = parsed.hostname or ""
        try:
            host_key = host.encode("idna").decode("ascii").lower()
        except UnicodeError:
            if ":" not in host:
                return None
            host_key = host.lower()
        port = parsed.port
        effective_port = port if port is not None else (443 if parsed.scheme.lower() == "https" else 80)
        path = unquote_to_bytes(parsed.path or "/")
    except (WorkflowDefinitionError, ValueError, UnicodeError):
        return None
    return parsed.scheme.lower(), host_key, effective_port, path


def _parse_navigation_response(
    response: Mapping[str, Any], workflow: BrowserWorkflow, requested_url: str
) -> tuple[bool | None, bool] | None:
    if "isError" in response and type(response["isError"]) is not bool:
        return None
    if response.get("isError") is True:
        return None
    evidence = response.get("structuredContent")
    if not isinstance(evidence, Mapping):
        return None
    if (type(evidence.get("browser")) is not str or evidence.get("browser") != workflow.browser or
            type(evidence.get("tab_id")) is not int or evidence.get("tab_id") != workflow.tab_id):
        return None
    if type(evidence.get("source")) is not str or not evidence.get("source"):
        return None
    if type(evidence.get("connected")) is not bool or type(evidence.get("user_action_required")) is not bool:
        return None
    if type(evidence.get("outcome_unknown")) is not bool or type(evidence.get("verified")) is not bool:
        return None
    if "busy" in evidence and type(evidence["busy"]) is not bool:
        return None
    if "owner_active" in evidence and type(evidence["owner_active"]) is not bool:
        return None
    if type(evidence.get("message")) is not str:
        return None
    delivered_raw = evidence.get("delivered")
    if delivered_raw is not None and type(delivered_raw) is not bool:
        return None
    if "delivered" not in evidence:
        return None
    response_url = evidence.get("url")
    requested_target = _navigation_target(requested_url)
    response_target = _navigation_target(response_url, require_redacted=True)
    if requested_target is None or response_target is None or requested_target != response_target:
        return None
    if evidence["verified"] is not False:
        return None

    user_action_required = evidence["user_action_required"]
    outcome_unknown = evidence["outcome_unknown"]
    busy = evidence.get("busy", False)
    if outcome_unknown or delivered_raw is None:
        return None, user_action_required
    if delivered_raw is False:
        return False, user_action_required
    if user_action_required or not evidence["connected"] or busy:
        return None
    return True, False


class BrowserWorkflowRunner:
    """Execute registered workflows through one injected, same-session MCP transport."""

    def __init__(
        self,
        transport: ToolsCallTransport,
        *,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
        timeline: OperationTimeline | None = None,
    ) -> None:
        if not callable(transport):
            raise TypeError("transport must be a callable bound to one initialized MCP session")
        if timeline is not None and type(timeline) is not OperationTimeline:
            raise TypeError("timeline must be an OperationTimeline or None")
        self._transport = transport
        self._clock = clock
        self._sleep = sleep
        self._timeline = timeline
        self._workflows: dict[str, BrowserWorkflow] = {}

    def register(self, workflow: BrowserWorkflow) -> None:
        """Validate and retain an in-memory caller-owned workflow by name."""

        self._validate_workflow(workflow)
        if workflow.name in self._workflows:
            raise WorkflowDefinitionError("workflow name is already registered")
        self._workflows[workflow.name] = workflow

    def unregister(self, name: str) -> bool:
        """Drop one workflow reference from this runner's in-memory registry."""

        if not isinstance(name, str):
            raise TypeError("workflow name must be a string")
        if name not in self._workflows:
            return False
        del self._workflows[name]
        return True

    def run(
        self,
        name: str,
        *,
        timeout_ms: int = 30_000,
        cancelled: Callable[[], bool] | None = None,
    ) -> WorkflowResult:
        if type(timeout_ms) is not int or not 1 <= timeout_ms <= _MAX_TOTAL_TIMEOUT_MS:
            raise ValueError(f"timeout_ms must be between 1 and {_MAX_TOTAL_TIMEOUT_MS}")
        if not isinstance(name, str):
            raise KeyError("workflow is not registered")
        try:
            workflow = self._workflows[name]
        except KeyError:
            raise KeyError("workflow is not registered") from None

        records = [StepEvidence(step_id=step.step_id) for step in workflow.steps]
        deadline = self._clock() + timeout_ms / 1000
        last_confirmed: str | None = None
        stop_reason: str | None = None

        for index, step in enumerate(workflow.steps):
            record = records[index]
            if self._is_cancelled(cancelled):
                record.state = "cancelled"
                stop_reason = "cancelled"
                break
            step_deadline = min(deadline, self._clock() + step.timeout_ms / 1000)
            if self._remaining(step_deadline) <= 0:
                record.state = "timed_out"
                stop_reason = "timeout"
                break

            if step.kind == "navigate":
                if self._is_cancelled(cancelled):
                    record.state = "cancelled"
                    stop_reason = "cancelled"
                    break
                remaining = self._remaining(step_deadline)
                if remaining <= 0:
                    record.state = "timed_out"
                    stop_reason = "timeout"
                    break
                arguments = {
                    "browser": workflow.browser,
                    "tab_id": workflow.tab_id,
                    "url": step.url,
                }
                try:
                    response = self._call_tool(
                        _NAVIGATE_TOOL,
                        arguments,
                        timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                        step_kind=step.kind,
                        action="navigate",
                    )
                except Exception:
                    record.state = "outcome_unknown"
                    record.delivered = None
                    record.verified = None
                    stop_reason = "outcome_unknown"
                    break
                parsed = _parse_navigation_response(response, workflow, step.url or "")
                if parsed is None:
                    record.state = "outcome_unknown"
                    record.delivered = None
                    record.verified = None
                    stop_reason = "outcome_unknown"
                    break
                delivered, user_action_required = parsed
                record.delivered = delivered
                if delivered is None:
                    record.state = "outcome_unknown"
                    stop_reason = "outcome_unknown"
                    break
                record.verified = False
                if not delivered:
                    record.state = "user_action_required" if user_action_required else "not_delivered"
                    stop_reason = record.state
                    break
                record.state = "dispatched_unverified"
                if self._remaining(step_deadline) <= 0:
                    stop_reason = "timeout"
                    break
                if self._is_cancelled(cancelled):
                    stop_reason = "cancelled"
                    break
                continue

            if step.kind == "wait_for_locator":
                observed = False
                while self._remaining(step_deadline) > 0:
                    if self._is_cancelled(cancelled):
                        record.state = "cancelled"
                        stop_reason = "cancelled"
                        break
                    try:
                        snapshot = self._snapshot(
                            workflow,
                            step_deadline,
                            include_content=False,
                            cancelled=cancelled,
                            step_kind=step.kind,
                        )
                    except _RunnerStop as stop:
                        record.state = stop.step_state
                        stop_reason = stop.reason
                        break
                    count = self._match_count(snapshot["items"], step.locator)
                    record.match_count = count
                    if count == (1 if step.present else 0):
                        record.state = "observed"
                        last_confirmed = step.step_id
                        observed = True
                        break
                    if count > 1:
                        record.state = "ambiguous"
                        stop_reason = "ambiguous"
                        break
                    remaining = self._remaining(step_deadline)
                    if remaining > 0:
                        self._sleep(min(step.poll_interval_ms / 1000, remaining))
                if stop_reason is not None:
                    break
                if not observed:
                    record.state = "condition_timeout"
                    stop_reason = "condition_timeout"
                    break
                continue

            if step.kind == "wait_for_file_selected":
                selected = False
                while self._remaining(step_deadline) > 0:
                    if self._is_cancelled(cancelled):
                        record.state = "cancelled"
                        stop_reason = "cancelled"
                        break
                    try:
                        snapshot = self._snapshot(
                            workflow,
                            step_deadline,
                            include_content=False,
                            cancelled=cancelled,
                            step_kind=step.kind,
                            strict_controls=True,
                        )
                    except _RunnerStop as stop:
                        record.state = stop.step_state
                        stop_reason = stop.reason
                        break
                    matches = self._matching_items(snapshot["items"], step.locator)
                    if len(matches) > 1:
                        record.state = "ambiguous"
                        stop_reason = "ambiguous"
                        break
                    if len(matches) != 1:
                        record.state = "file_selection_unconfirmed"
                        stop_reason = "file_selection_unconfirmed"
                        break
                    item = matches[0]
                    if item.get("tag") != "input" or item.get("type") != "file":
                        record.state = "file_selection_unconfirmed"
                        stop_reason = "file_selection_unconfirmed"
                        break
                    file_selected = item.get("file_selected")
                    if type(file_selected) is not bool:
                        record.state = "file_selection_unconfirmed"
                        stop_reason = "file_selection_unconfirmed"
                        break
                    record.observed = file_selected
                    if file_selected is True:
                        record.state = "observed"
                        last_confirmed = step.step_id
                        selected = True
                        break
                    remaining = self._remaining(step_deadline)
                    if remaining > 0:
                        self._sleep(min(step.poll_interval_ms / 1000, remaining))
                if stop_reason is not None:
                    break
                if not selected:
                    record.state = "condition_timeout"
                    stop_reason = "condition_timeout"
                    break
                continue

            if step.kind == "wait_for_snapshot_change":
                tracker = _SnapshotChangeTracker()
                completed = False
                baseline_snapshot: dict[str, Any] | None = None
                record.observed = False
                record.observation_count = 0
                while (self._remaining(step_deadline) > 0 and
                       record.observation_count < _MAX_SNAPSHOT_CHANGE_OBSERVATIONS):
                    if self._is_cancelled(cancelled):
                        record.state = "cancelled"
                        stop_reason = "cancelled"
                        break
                    try:
                        snapshot = self._snapshot(
                            workflow,
                            step_deadline,
                            include_content=False,
                            cancelled=cancelled,
                            step_kind=step.kind,
                            strict_controls=True,
                        )
                    except _RunnerStop as stop:
                        record.state = stop.step_state
                        stop_reason = stop.reason
                        break
                    record.observation_count = (record.observation_count or 0) + 1
                    if step.include_diff and baseline_snapshot is None:
                        baseline_snapshot = _copy_control_snapshot(snapshot)
                    transition = tracker.observe(_control_snapshot_signature(snapshot["items"]))
                    record.observed = tracker.changed
                    if transition == "state_cycle":
                        record.state = "state_cycle"
                        stop_reason = "state_cycle"
                        break
                    if transition == "stable_change":
                        if step.include_diff:
                            try:
                                snapshot_diff = diff_browser_snapshots(
                                    baseline_snapshot or {}, _copy_control_snapshot(snapshot)
                                )
                                if snapshot_diff["added"] or snapshot_diff["removed"]:
                                    record.snapshot_diff = snapshot_diff
                            except Exception:
                                record.state = "failed"
                                stop_reason = "snapshot_unavailable"
                                break
                        record.state = "observed"
                        last_confirmed = step.step_id
                        completed = True
                        break
                    if record.observation_count >= _MAX_SNAPSHOT_CHANGE_OBSERVATIONS:
                        record.state = "observation_limit"
                        stop_reason = "observation_limit"
                        break
                    remaining = self._remaining(step_deadline)
                    if remaining > 0:
                        self._sleep(min(step.poll_interval_ms / 1000, remaining))
                if stop_reason is not None:
                    break
                if not completed:
                    record.state = "condition_timeout"
                    stop_reason = "condition_timeout"
                    break
                continue

            if step.kind == "locate":
                try:
                    snapshot = self._snapshot(
                        workflow,
                        step_deadline,
                        include_content=False,
                        cancelled=cancelled,
                        step_kind=step.kind,
                    )
                except _RunnerStop as stop:
                    record.state = stop.step_state
                    stop_reason = stop.reason
                    break
                count = self._match_count(snapshot["items"], step.locator)
                record.match_count = count
                if count == 1:
                    record.state = "observed"
                    last_confirmed = step.step_id
                else:
                    record.state = "ambiguous" if count > 1 else "not_found"
                    stop_reason = record.state
                    break
                continue

            if step.kind == "action":
                # Every mutation is preceded by a new snapshot and exact unique match.
                try:
                    snapshot = self._snapshot(
                        workflow,
                        step_deadline,
                        include_content=False,
                        cancelled=cancelled,
                        step_kind=step.kind,
                        action=step.action,
                        strict_controls=step.require_file_selected is not None,
                    )
                except _RunnerStop as stop:
                    record.state = stop.step_state
                    stop_reason = stop.reason
                    break
                matches = self._matching_items(snapshot["items"], step.locator)
                record.match_count = len(matches)
                if len(matches) != 1:
                    if len(matches) == 0 and step.skip_if_missing:
                        if self._is_cancelled(cancelled):
                            record.state = "cancelled"
                            stop_reason = "cancelled"
                            break
                        if self._remaining(step_deadline) <= 0:
                            record.state = "timed_out"
                            stop_reason = "timeout"
                            break
                        record.state = "skipped"
                        continue
                    record.state = "ambiguous" if len(matches) > 1 else "not_found"
                    stop_reason = record.state
                    break
                target_ref = matches[0].get("ref")
                if not self._valid_ref(target_ref):
                    record.state = "invalid_snapshot"
                    stop_reason = "invalid_snapshot"
                    break
                if step.require_file_selected is not None:
                    gate_state = self._file_selection_gate(snapshot["items"], step.require_file_selected)
                    if gate_state is not None:
                        record.state = gate_state
                        stop_reason = gate_state
                        break
                if self._is_cancelled(cancelled):
                    record.state = "cancelled"
                    stop_reason = "cancelled"
                    break
                remaining = self._remaining(step_deadline)
                if remaining <= 0:
                    record.state = "timed_out"
                    stop_reason = "timeout"
                    break
                arguments: dict[str, Any] = {
                    "browser": workflow.browser,
                    "tab_id": workflow.tab_id,
                    "ref": target_ref,
                    "action": step.action,
                }
                if step.text is not None:
                    arguments["text"] = step.text
                try:
                    response = self._call_tool(
                        _ACTION_TOOL,
                        arguments,
                        timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                        step_kind=step.kind,
                        action=step.action,
                    )
                except Exception:
                    # Once an action call begins, a lost/timeout response cannot prove non-delivery.
                    record.state = "outcome_unknown"
                    record.delivered = None
                    record.verified = None
                    stop_reason = "outcome_unknown"
                    break
                parsed = self._parse_action(response, workflow, step)
                if parsed is None:
                    record.state = "outcome_unknown"
                    record.delivered = None
                    record.verified = None
                    stop_reason = "outcome_unknown"
                    break
                delivered, verified, outcome_unknown, stale, fallback = parsed
                record.delivered = delivered
                record.verified = verified
                if outcome_unknown or delivered is None:
                    record.state = "outcome_unknown"
                    stop_reason = "outcome_unknown"
                    break
                if not delivered:
                    if fallback == _VISUAL_FALLBACK:
                        record.fallback = fallback
                        record.state = "visual_fallback_required"
                    else:
                        record.state = "stale_ref" if stale else "not_delivered"
                    stop_reason = record.state
                    break
                if verified:
                    record.state = "verified"
                    last_confirmed = step.step_id
                else:
                    record.state = "dispatched_unverified"
                if self._remaining(step_deadline) <= 0:
                    stop_reason = "timeout"
                    break
                if self._is_cancelled(cancelled):
                    stop_reason = "cancelled"
                    break
                continue

            if step.kind == "wait_visible_text":
                condition_met = False
                while self._remaining(step_deadline) > 0:
                    if self._is_cancelled(cancelled):
                        record.state = "cancelled"
                        stop_reason = "cancelled"
                        break
                    try:
                        presence_observed = self._scan_visible_text(
                            workflow,
                            step_deadline,
                            step.expected_text or "",
                            cancelled=cancelled,
                            step_kind=step.kind,
                        )
                    except _RunnerStop as stop:
                        record.state = stop.step_state
                        stop_reason = stop.reason
                        break
                    record.observed = presence_observed
                    if presence_observed is step.present:
                        record.state = "observed"
                        last_confirmed = step.step_id
                        condition_met = True
                        break
                    remaining = self._remaining(step_deadline)
                    if remaining > 0:
                        self._sleep(min(step.poll_interval_ms / 1000, remaining))
                if stop_reason is not None:
                    break
                if not condition_met:
                    record.state = "condition_timeout"
                    stop_reason = "condition_timeout"
                    break
                continue

            if step.kind == "readback":
                try:
                    observed = self._scan_visible_text(
                        workflow,
                        step_deadline,
                        step.expected_text or "",
                        cancelled=cancelled,
                        step_kind=step.kind,
                    )
                except _RunnerStop as stop:
                    record.state = stop.step_state
                    stop_reason = stop.reason
                    break
                record.observed = observed
                if observed:
                    record.state = "verified"
                    last_confirmed = step.step_id
                else:
                    record.state = "readback_mismatch"
                    stop_reason = "readback_mismatch"
                    break

        state = "completed" if stop_reason is None else "stopped"
        return WorkflowResult(
            workflow=workflow.name,
            state=state,
            stop_reason=stop_reason,
            last_confirmed_step_id=last_confirmed,
            steps=tuple(records),
        )

    def _snapshot(
        self,
        workflow: BrowserWorkflow,
        deadline: float,
        *,
        include_content: bool,
        cancelled: Callable[[], bool] | None,
        step_kind: str,
        action: str | None = None,
        content_cursor: str | None = None,
        strict_controls: bool = False,
    ) -> Mapping[str, Any]:
        if content_cursor is not None and (
            not include_content or type(content_cursor) is not str or
            _CONTENT_CURSOR.fullmatch(content_cursor) is None
        ):
            raise _RunnerStop("content_unavailable", "failed")
        if self._is_cancelled(cancelled):
            raise _RunnerStop("cancelled", "cancelled")
        remaining = self._remaining(deadline)
        if remaining <= 0:
            raise _RunnerStop("timeout", "timed_out")
        arguments: dict[str, Any] = {
            "browser": workflow.browser,
            "tab_id": workflow.tab_id,
            "max_items": 100,
        }
        if include_content:
            arguments["include_content"] = True
        if content_cursor is not None:
            arguments["content_cursor"] = content_cursor
        try:
            response = self._call_tool(
                _SNAPSHOT_TOOL,
                arguments,
                timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                step_kind=step_kind,
                action=action,
            )
        except TimeoutError:
            raise _RunnerStop("timeout", "timed_out") from None
        except Exception:
            raise _RunnerStop("transport_error", "failed") from None
        if self._remaining(deadline) <= 0:
            raise _RunnerStop("timeout", "timed_out")
        if self._is_cancelled(cancelled):
            raise _RunnerStop("cancelled", "cancelled")
        parsed = self._parse_snapshot(
            response, workflow, include_content=include_content, strict_controls=strict_controls
        )
        if parsed is None:
            raise _RunnerStop("snapshot_unavailable", "failed")
        return parsed

    def _scan_visible_text(
        self,
        workflow: BrowserWorkflow,
        deadline: float,
        expected_text: str,
        *,
        cancelled: Callable[[], bool] | None,
        step_kind: str,
    ) -> bool:
        seen_cursors: set[str] = set()
        content_cursor: str | None = None
        for page_index in range(_MAX_CONTENT_PAGES):
            snapshot = self._snapshot(
                workflow,
                deadline,
                include_content=True,
                cancelled=cancelled,
                step_kind=step_kind,
                content_cursor=content_cursor,
            )
            content_cursor = self._next_content_cursor(snapshot, seen_cursors)
            if self._contains_text(snapshot.get("content"), expected_text):
                return True
            if content_cursor is None:
                return False
            if page_index + 1 == _MAX_CONTENT_PAGES:
                raise _RunnerStop("content_unavailable", "failed")
        return False

    def _call_tool(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
        step_kind: str,
        action: str | None = None,
    ) -> Mapping[str, Any]:
        call_kind = (
            "snapshot" if name == _SNAPSHOT_TOOL
            else "action" if name in {_ACTION_TOOL, _NAVIGATE_TOOL}
            else None
        )
        started_ns = None
        if self._timeline is not None and call_kind is not None:
            try:
                started_ns = time.monotonic_ns()
            except Exception:
                pass
        try:
            response = self._transport(name, dict(arguments), timeout=timeout)
        except BaseException as error:
            self._record_transport_event(
                call_kind=call_kind,
                step_kind=step_kind,
                action=action,
                started_ns=started_ns,
                state="transport_raised",
                failure_kind=transport_failure_kind(error),
            )
            raise
        self._record_transport_event(
            call_kind=call_kind,
            step_kind=step_kind,
            action=action,
            started_ns=started_ns,
            state="transport_returned",
        )
        if not isinstance(response, Mapping):
            raise TypeError("MCP transport returned a non-object result")
        # Accept either a CallToolResult or the JSON-RPC response envelope.
        result = response.get("result")
        if isinstance(result, Mapping):
            response = result
        return response

    def _record_transport_event(
        self,
        *,
        call_kind: str | None,
        step_kind: str,
        action: str | None,
        started_ns: int | None,
        state: str,
        failure_kind: str | None = None,
    ) -> None:
        if self._timeline is None or call_kind is None or started_ns is None:
            return
        duration_ms = 0
        try:
            elapsed_ms = (time.monotonic_ns() - started_ns) // 1_000_000
            duration_ms = min(MAX_DURATION_MS, max(0, elapsed_ms))
        except Exception:
            pass
        try:
            self._timeline.record_browser_call(
                call_kind=call_kind,
                step_kind=step_kind,
                action=action,
                duration_ms=duration_ms,
                state=state,
                failure_kind=failure_kind,
            )
        except BaseException:
            # Optional local recording must not change runner dispatch or stop behavior.
            return

    @staticmethod
    def _parse_snapshot(
        response: Mapping[str, Any], workflow: BrowserWorkflow, *, include_content: bool,
        strict_controls: bool = False,
    ) -> Mapping[str, Any] | None:
        if strict_controls and "isError" in response and type(response["isError"]) is not bool:
            return None
        if response.get("isError") is True:
            return None
        evidence = response.get("structuredContent")
        if not isinstance(evidence, Mapping):
            return None
        if (evidence.get("connected") is not True or evidence.get("user_action_required") is not False or
                evidence.get("busy") is True):
            return None
        if strict_controls:
            allowed_snapshot_fields = {
                "browser", "source", "connected", "busy", "owner_active", "tab_id", "url", "title",
                "items", "truncated", "user_action_required", "message",
            }
            if (set(evidence) - allowed_snapshot_fields or
                    type(evidence.get("source")) is not str or
                    evidence["source"] != f"{workflow.browser}-web-extension" or
                    type(evidence.get("message")) is not str):
                return None
            if "busy" in evidence and type(evidence["busy"]) is not bool:
                return None
            if "owner_active" in evidence and type(evidence["owner_active"]) is not bool:
                return None
            if evidence.get("owner_active") is True:
                return None
            for field in ("source", "url", "title", "message"):
                if field in evidence and type(evidence[field]) is not str:
                    return None
        if evidence.get("browser") != workflow.browser:
            return None
        if type(evidence.get("tab_id")) is not int or evidence.get("tab_id") != workflow.tab_id:
            return None
        if type(evidence.get("truncated")) is not bool:
            return None
        if not include_content and evidence.get("truncated") is not False:
            # An incomplete control list cannot prove that the exact locator is unique.
            return None
        items = evidence.get("items")
        if not isinstance(items, list) or len(items) > 100:
            return None
        for item in items:
            if (not isinstance(item, Mapping) or not isinstance(item.get("role"), str) or
                    not isinstance(item.get("text"), str) or not BrowserWorkflowRunner._valid_ref(item.get("ref"))):
                return None
            if strict_controls:
                if (set(item) - {"role", "text", "tag", "type", "disabled", "checked", "file_selected", "ref"} or
                        type(item.get("role")) is not str or not item["role"] or len(item["role"]) > 240 or
                        type(item.get("text")) is not str or len(item["text"]) > 240 or
                        type(item.get("tag")) is not str or
                        re.fullmatch(r"[a-z][a-z0-9-]{0,63}", item["tag"]) is None):
                    return None
                if "type" in item and (
                    type(item["type"]) is not str or
                    re.fullmatch(r"[a-z][a-z0-9_-]{0,63}", item["type"]) is None
                ):
                    return None
                if "disabled" in item and type(item["disabled"]) is not bool:
                    return None
                if "checked" in item and type(item["checked"]) is not bool:
                    return None
                if "type" in item and item["tag"] != "input":
                    return None
                if "disabled" in item and item["tag"] not in {"input", "button"}:
                    return None
                if "checked" in item and (
                    item["tag"] != "input" or item.get("type") not in {"checkbox", "radio"}
                ):
                    return None
            if "file_selected" in item and (
                type(item["file_selected"]) is not bool or
                item.get("tag") != "input" or item.get("type") != "file"
            ):
                return None
        if include_content and not isinstance(evidence.get("content"), list):
            return None
        return evidence

    @staticmethod
    def _parse_action(
        response: Mapping[str, Any], workflow: BrowserWorkflow, step: WorkflowStep
    ) -> tuple[bool | None, bool, bool, bool, str | None] | None:
        if response.get("isError") is True:
            return None
        evidence = response.get("structuredContent")
        if not isinstance(evidence, Mapping):
            return None
        if type(evidence.get("tab_id")) is not int or evidence.get("tab_id") != workflow.tab_id:
            return None
        if (evidence.get("connected") is not True or evidence.get("user_action_required") is not False or
                evidence.get("busy") is True):
            return None
        if evidence.get("browser") != workflow.browser:
            return None
        if evidence.get("action") != step.action:
            return None
        delivered_raw = evidence.get("delivered")
        delivered = delivered_raw if type(delivered_raw) is bool else None
        verified_raw = evidence.get("verified")
        if type(verified_raw) is not bool:
            return None
        outcome_unknown_raw = evidence.get("outcome_unknown")
        if type(outcome_unknown_raw) is not bool:
            return None
        fallback: str | None = None
        if "fallback" in evidence:
            fallback_raw = evidence["fallback"]
            if (type(fallback_raw) is not str or fallback_raw != _VISUAL_FALLBACK or
                    step.action != "click"):
                return None
            if delivered is not False or outcome_unknown_raw is not False or verified_raw is not False:
                return None
            fallback = fallback_raw
        message = evidence.get("message")
        stale = isinstance(message, str) and any(
            marker in message.lower() for marker in ("stale", "snapshot ref", "snapshot reference", "changed")
        )
        return delivered, verified_raw, outcome_unknown_raw, stale, fallback

    @staticmethod
    def _matching_items(items: Sequence[Any], locator: Locator | None) -> list[Mapping[str, Any]]:
        if locator is None:
            return []
        matches: list[Mapping[str, Any]] = []
        for item in items:
            if not isinstance(item, Mapping):
                continue
            if item.get("role") == locator.role and item.get("text") == locator.label:
                matches.append(item)
        return matches

    @classmethod
    def _file_selection_gate(
        cls, items: Sequence[Any], locator: Locator
    ) -> str | None:
        """Return a fixed failure state unless one named file input is selected."""

        matches = cls._matching_items(items, locator)
        if len(matches) > 1:
            return "file_input_ambiguous"
        if len(matches) != 1:
            return "file_selection_unconfirmed"
        item = matches[0]
        if item.get("tag") != "input" or item.get("type") != "file":
            return "file_selection_unconfirmed"
        if type(item.get("file_selected")) is not bool or item["file_selected"] is not True:
            return "file_selection_unconfirmed"
        return None

    @classmethod
    def _match_count(cls, items: Sequence[Any], locator: Locator | None) -> int:
        return len(cls._matching_items(items, locator))

    @staticmethod
    def _valid_ref(value: Any) -> bool:
        return isinstance(value, str) and re.fullmatch(r"mc-[A-Za-z0-9_-]{8,80}", value) is not None

    @staticmethod
    def _contains_text(content: Any, expected_text: str) -> bool:
        if not isinstance(content, list):
            return False
        for item in content:
            if isinstance(item, Mapping) and isinstance(item.get("text"), str):
                if expected_text in item["text"]:
                    return True
        return False

    @staticmethod
    def _next_content_cursor(snapshot: Mapping[str, Any], seen_cursors: set[str]) -> str | None:
        truncated = snapshot.get("content_truncated")
        if "content_truncated" in snapshot and type(truncated) is not bool:
            raise _RunnerStop("content_unavailable", "failed")
        cursor = snapshot.get("next_content_cursor")
        if cursor is None:
            if truncated is True:
                raise _RunnerStop("content_unavailable", "failed")
            return None
        if truncated is False:
            raise _RunnerStop("content_unavailable", "failed")
        if type(cursor) is not str or _CONTENT_CURSOR.fullmatch(cursor) is None or cursor in seen_cursors:
            raise _RunnerStop("content_unavailable", "failed")
        seen_cursors.add(cursor)
        return cursor

    @staticmethod
    def _is_cancelled(cancelled: Callable[[], bool] | None) -> bool:
        if cancelled is None:
            return False
        try:
            return bool(cancelled())
        except Exception:
            # A broken cancellation probe must stop work rather than permit more input.
            return True

    def _remaining(self, deadline: float) -> float:
        return max(0.0, deadline - self._clock())

    @staticmethod
    def _validate_workflow(workflow: BrowserWorkflow) -> None:
        if not isinstance(workflow, BrowserWorkflow):
            raise WorkflowDefinitionError("workflow must be a BrowserWorkflow")
        if not isinstance(workflow.name, str) or _IDENTIFIER.fullmatch(workflow.name) is None:
            raise WorkflowDefinitionError("workflow name must be a short identifier")
        if not isinstance(workflow.browser, str) or workflow.browser not in _BROWSERS:
            raise WorkflowDefinitionError("browser must be chrome, firefox, or safari")
        if type(workflow.tab_id) is not int or workflow.tab_id < 0:
            raise WorkflowDefinitionError("tab_id must be a nonnegative integer")
        if not isinstance(workflow.steps, tuple) or not 1 <= len(workflow.steps) <= _MAX_STEPS:
            raise WorkflowDefinitionError(f"workflow must contain 1 to {_MAX_STEPS} steps")
        seen: set[str] = set()
        for step in workflow.steps:
            if not isinstance(step, WorkflowStep):
                raise WorkflowDefinitionError("each workflow step must be a WorkflowStep")
            if (not isinstance(step.step_id, str) or _IDENTIFIER.fullmatch(step.step_id) is None or
                    step.step_id in seen):
                raise WorkflowDefinitionError("step IDs must be unique short identifiers")
            seen.add(step.step_id)
            if not isinstance(step.kind, str) or step.kind not in _STEP_KINDS:
                raise WorkflowDefinitionError("unsupported workflow step kind")
            if type(step.timeout_ms) is not int or not 1 <= step.timeout_ms <= _MAX_STEP_TIMEOUT_MS:
                raise WorkflowDefinitionError(f"step timeout_ms must be between 1 and {_MAX_STEP_TIMEOUT_MS}")
            if step.kind in {"locate", "action", "wait_for_locator", "wait_for_file_selected"}:
                locator = step.locator
                if not isinstance(locator, Locator) or not isinstance(locator.role, str) or not isinstance(locator.label, str):
                    raise WorkflowDefinitionError("locator steps require a role and label")
                if not locator.role or len(locator.role) > 64 or not locator.label or len(locator.label) > 512:
                    raise WorkflowDefinitionError("role and label must be nonempty and bounded")
                if step.kind == "wait_for_file_selected" and locator.role != "file":
                    raise WorkflowDefinitionError("wait_for_file_selected role must be file")
            elif step.locator is not None:
                raise WorkflowDefinitionError("only locator steps accept a locator")
            if step.require_file_selected is not None:
                gate_locator = step.require_file_selected
                if step.kind != "action":
                    raise WorkflowDefinitionError("only action steps accept require_file_selected")
                if (not isinstance(gate_locator, Locator) or not isinstance(gate_locator.role, str) or
                        not isinstance(gate_locator.label, str)):
                    raise WorkflowDefinitionError("require_file_selected must name a file-input locator")
                if gate_locator.role != "file":
                    raise WorkflowDefinitionError("require_file_selected role must be file")
                if (not gate_locator.role or len(gate_locator.role) > 64 or
                        not gate_locator.label or len(gate_locator.label) > 512):
                    raise WorkflowDefinitionError("file-input role and label must be nonempty and bounded")
            if step.kind == "action":
                if not isinstance(step.action, str) or step.action not in _ACTIONS:
                    raise WorkflowDefinitionError("action step must name one supported browser action")
                if step.action in {"fill_text", "select_option"}:
                    if not isinstance(step.text, str) or len(step.text) > _MAX_ACTION_TEXT:
                        raise WorkflowDefinitionError("fill_text and select_option require bounded text")
                elif step.text is not None:
                    raise WorkflowDefinitionError("text is only accepted for fill_text and select_option")
            elif step.action is not None or step.text is not None:
                raise WorkflowDefinitionError("only action steps accept action text")
            if step.kind in {"wait_visible_text", "readback"}:
                if not isinstance(step.expected_text, str) or not step.expected_text.strip() or len(step.expected_text) > _MAX_EXPECTED_TEXT:
                    raise WorkflowDefinitionError("expected_text must be nonempty and at most 400 characters")
            elif step.expected_text is not None:
                raise WorkflowDefinitionError("only wait/readback steps accept expected_text")
            if step.kind in {
                "wait_visible_text", "wait_for_locator", "wait_for_file_selected", "wait_for_snapshot_change"
            }:
                if type(step.poll_interval_ms) is not int or not 25 <= step.poll_interval_ms <= 1_000:
                    raise WorkflowDefinitionError("poll_interval_ms must be between 25 and 1000")
            elif step.poll_interval_ms != 100:
                raise WorkflowDefinitionError("poll_interval_ms is only configurable for wait steps")
            if step.kind in {"wait_visible_text", "wait_for_locator"}:
                if type(step.present) is not bool:
                    raise WorkflowDefinitionError("present must be a boolean")
            elif step.present is not True:
                raise WorkflowDefinitionError(
                    "present is only configurable for wait_for_text and wait_for_locator steps"
                )
            if step.kind == "action":
                if type(step.skip_if_missing) is not bool:
                    raise WorkflowDefinitionError("skip_if_missing must be a boolean")
            elif step.skip_if_missing is not False:
                raise WorkflowDefinitionError("skip_if_missing is only configurable for action steps")
            if step.kind == "wait_for_snapshot_change":
                if type(step.include_diff) is not bool:
                    raise WorkflowDefinitionError("include_diff must be a boolean")
            elif step.include_diff is not False:
                raise WorkflowDefinitionError(
                    "include_diff is only configurable for wait_for_snapshot_change steps"
                )
            if step.kind == "navigate":
                _validate_navigation_url(step.url)
            elif step.url is not None:
                raise WorkflowDefinitionError("only navigate steps accept a URL")


def _workflow_to_json(workflow: BrowserWorkflow, *, include_sensitive_text: bool) -> str:
    if type(include_sensitive_text) is not bool:
        raise WorkflowDefinitionError("include_sensitive_text must be a boolean")
    try:
        BrowserWorkflowRunner._validate_workflow(workflow)
    except WorkflowDefinitionError:
        raise WorkflowDefinitionError("workflow definition is invalid") from None
    _validate_workflow_unicode(workflow)

    has_sensitive_text = any(
        (step.locator is not None and bool(step.locator.label))
        or (step.require_file_selected is not None and bool(step.require_file_selected.label))
        or step.text is not None
        or step.expected_text is not None
        or step.url is not None
        for step in workflow.steps
    )
    if has_sensitive_text and not include_sensitive_text:
        raise WorkflowDefinitionError(
            "workflow contains sensitive text or a URL; pass include_sensitive_text=True to serialize it"
        )

    steps: list[dict[str, Any]] = []
    for step in workflow.steps:
        item: dict[str, Any] = {
            "step_id": step.step_id,
            "kind": step.kind,
            "timeout_ms": step.timeout_ms,
        }
        if step.locator is not None:
            item["locator"] = {"role": step.locator.role, "label": step.locator.label}
        if step.require_file_selected is not None:
            item["require_file_selected"] = {
                "role": step.require_file_selected.role,
                "label": step.require_file_selected.label,
            }
        if step.action is not None:
            item["action"] = step.action
        if step.text is not None:
            item["text"] = step.text
        if step.expected_text is not None:
            item["expected_text"] = step.expected_text
        if step.kind in {
            "wait_visible_text", "wait_for_locator", "wait_for_file_selected", "wait_for_snapshot_change"
        }:
            item["poll_interval_ms"] = step.poll_interval_ms
        if step.kind in {"wait_visible_text", "wait_for_locator"} and step.present is False:
            item["present"] = False
        if step.kind == "action" and step.skip_if_missing is True:
            item["skip_if_missing"] = True
        if step.kind == "wait_for_snapshot_change" and step.include_diff is True:
            item["include_diff"] = True
        if step.url is not None:
            item["url"] = step.url
        steps.append(item)

    payload = {
        "schema": _WORKFLOW_JSON_SCHEMA,
        "version": _WORKFLOW_JSON_VERSION,
        "name": workflow.name,
        "browser": workflow.browser,
        "steps": steps,
    }
    try:
        encoded = json.dumps(
            payload,
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=True,
            allow_nan=False,
        )
    except (TypeError, ValueError, OverflowError):
        raise WorkflowDefinitionError("workflow JSON could not be encoded") from None
    if len(encoded.encode("utf-8")) > _MAX_WORKFLOW_JSON_BYTES:
        raise WorkflowDefinitionError("workflow JSON exceeds the byte limit")
    return encoded


def _workflow_from_json(
    raw: str,
    *,
    tab_id: int,
    workflow_type: type[BrowserWorkflow],
) -> BrowserWorkflow:
    if type(raw) is not str:
        raise WorkflowDefinitionError("workflow JSON must be a string")
    if len(raw) > _MAX_WORKFLOW_JSON_BYTES:
        raise WorkflowDefinitionError("workflow JSON exceeds the byte limit")
    try:
        raw_bytes = raw.encode("utf-8", errors="strict")
    except UnicodeEncodeError:
        raise WorkflowDefinitionError("workflow JSON must be valid Unicode") from None
    if len(raw_bytes) > _MAX_WORKFLOW_JSON_BYTES:
        raise WorkflowDefinitionError("workflow JSON exceeds the byte limit")
    try:
        payload = json.loads(
            raw,
            object_pairs_hook=_reject_duplicate_workflow_keys,
            parse_constant=_reject_workflow_json_constant,
        )
    except (json.JSONDecodeError, RecursionError, ValueError):
        raise WorkflowDefinitionError("workflow JSON is malformed") from None

    envelope = _require_workflow_json_fields(
        payload, {"schema", "version", "name", "browser", "steps"}
    )
    if (type(envelope["schema"]) is not str or envelope["schema"] != _WORKFLOW_JSON_SCHEMA
            or type(envelope["version"]) is not int or envelope["version"] != _WORKFLOW_JSON_VERSION):
        raise WorkflowDefinitionError("workflow JSON schema or version is unsupported")
    name = _require_workflow_json_string(envelope["name"])
    browser = _require_workflow_json_string(envelope["browser"])
    steps_data = envelope["steps"]
    if type(steps_data) is not list or not 1 <= len(steps_data) <= _MAX_STEPS:
        raise WorkflowDefinitionError("workflow JSON steps are invalid")
    steps = tuple(_workflow_step_from_json(item) for item in steps_data)
    try:
        workflow = workflow_type(name, browser, tab_id, steps)
        BrowserWorkflowRunner._validate_workflow(workflow)
        _validate_workflow_unicode(workflow)
    except Exception:
        raise WorkflowDefinitionError("workflow JSON definition is invalid") from None
    return workflow


def _workflow_step_from_json(value: Any) -> WorkflowStep:
    if type(value) is not dict or type(value.get("kind")) is not str:
        raise WorkflowDefinitionError("workflow JSON step has an unsupported shape")
    kind = value["kind"]
    if "present" in value and (
        kind not in {"wait_visible_text", "wait_for_locator"} or type(value["present"]) is not bool
    ):
        raise WorkflowDefinitionError("workflow JSON present field is invalid")
    if "skip_if_missing" in value and (
        kind != "action" or type(value["skip_if_missing"]) is not bool
    ):
        raise WorkflowDefinitionError("workflow JSON skip_if_missing field is invalid")
    if "include_diff" in value and (
        kind != "wait_for_snapshot_change" or type(value["include_diff"]) is not bool
    ):
        raise WorkflowDefinitionError("workflow JSON include_diff field is invalid")
    if kind in {"locate", "action"}:
        base_fields = {"step_id", "kind", "timeout_ms", "locator"}
        if kind == "action":
            action = value.get("action")
            if type(action) is not str:
                raise WorkflowDefinitionError("workflow JSON action is invalid")
            fields = base_fields | {"action"}
            if action in {"fill_text", "select_option"}:
                fields.add("text")
            if "skip_if_missing" in value:
                fields.add("skip_if_missing")
            if "require_file_selected" in value:
                fields.add("require_file_selected")
        else:
            fields = base_fields
        item = _require_workflow_json_fields(value, fields)
        locator_data = _require_workflow_json_fields(item["locator"], {"role", "label"})
        locator = Locator(
            _require_workflow_json_string(locator_data["role"]),
            _require_workflow_json_string(locator_data["label"]),
        )
        step_id = _require_workflow_json_string(item["step_id"])
        if kind == "locate":
            return WorkflowStep(step_id=step_id, kind=kind, locator=locator, timeout_ms=item["timeout_ms"])
        action = _require_workflow_json_string(item["action"])
        text = _require_workflow_json_string(item["text"]) if "text" in item else None
        file_input_locator = None
        if "require_file_selected" in item:
            gate_data = _require_workflow_json_fields(item["require_file_selected"], {"role", "label"})
            file_input_locator = Locator(
                _require_workflow_json_string(gate_data["role"]),
                _require_workflow_json_string(gate_data["label"]),
            )
        return WorkflowStep(
            step_id=step_id,
            kind=kind,
            locator=locator,
            action=action,
            text=text,
            timeout_ms=item["timeout_ms"],
            skip_if_missing=item.get("skip_if_missing", False),
            require_file_selected=file_input_locator,
        )
    if kind == "wait_visible_text":
        fields = {"step_id", "kind", "expected_text", "timeout_ms", "poll_interval_ms"}
        if "present" in value:
            fields.add("present")
        item = _require_workflow_json_fields(
            value, fields
        )
        return WorkflowStep(
            step_id=_require_workflow_json_string(item["step_id"]),
            kind=kind,
            expected_text=_require_workflow_json_string(item["expected_text"]),
            timeout_ms=item["timeout_ms"],
            poll_interval_ms=item["poll_interval_ms"],
            present=item.get("present", True),
        )
    if kind == "readback":
        item = _require_workflow_json_fields(value, {"step_id", "kind", "expected_text", "timeout_ms"})
        return WorkflowStep(
            step_id=_require_workflow_json_string(item["step_id"]),
            kind=kind,
            expected_text=_require_workflow_json_string(item["expected_text"]),
            timeout_ms=item["timeout_ms"],
        )
    if kind == "wait_for_locator":
        fields = {"step_id", "kind", "timeout_ms", "poll_interval_ms", "locator"}
        if "present" in value:
            fields.add("present")
        item = _require_workflow_json_fields(
            value, fields
        )
        locator_data = _require_workflow_json_fields(item["locator"], {"role", "label"})
        return WorkflowStep.wait_for_locator(
            _require_workflow_json_string(item["step_id"]),
            role=_require_workflow_json_string(locator_data["role"]),
            label=_require_workflow_json_string(locator_data["label"]),
            timeout_ms=item["timeout_ms"],
            poll_interval_ms=item["poll_interval_ms"],
            present=item.get("present", True),
        )
    if kind == "wait_for_file_selected":
        item = _require_workflow_json_fields(
            value, {"step_id", "kind", "timeout_ms", "poll_interval_ms", "locator"}
        )
        locator_data = _require_workflow_json_fields(item["locator"], {"role", "label"})
        return WorkflowStep.wait_for_file_selected(
            _require_workflow_json_string(item["step_id"]),
            Locator(
                _require_workflow_json_string(locator_data["role"]),
                _require_workflow_json_string(locator_data["label"]),
            ),
            timeout_ms=item["timeout_ms"],
            poll_interval_ms=item["poll_interval_ms"],
        )
    if kind == "wait_for_snapshot_change":
        fields = {"step_id", "kind", "timeout_ms", "poll_interval_ms"}
        if "include_diff" in value:
            fields.add("include_diff")
        item = _require_workflow_json_fields(
            value, fields
        )
        return WorkflowStep.wait_for_snapshot_change(
            _require_workflow_json_string(item["step_id"]),
            timeout_ms=item["timeout_ms"],
            poll_interval_ms=item["poll_interval_ms"],
            include_diff=item.get("include_diff", False),
        )
    if kind == "navigate":
        item = _require_workflow_json_fields(value, {"step_id", "kind", "url", "timeout_ms"})
        return WorkflowStep.navigate_to(
            _require_workflow_json_string(item["step_id"]),
            _require_workflow_json_string(item["url"]),
            timeout_ms=item["timeout_ms"],
        )
    raise WorkflowDefinitionError("workflow JSON step kind is unsupported")


def _require_workflow_json_fields(value: Any, fields: set[str]) -> dict[str, Any]:
    if type(value) is not dict or set(value) != fields:
        raise WorkflowDefinitionError("workflow JSON has an unsupported shape")
    return value


def _require_workflow_json_string(value: Any) -> str:
    if type(value) is not str:
        raise WorkflowDefinitionError("workflow JSON string field has an invalid type")
    try:
        value.encode("utf-8", errors="strict")
    except UnicodeEncodeError:
        raise WorkflowDefinitionError("workflow JSON contains invalid Unicode") from None
    return value


def _validate_workflow_unicode(workflow: BrowserWorkflow) -> None:
    values = [workflow.name, workflow.browser]
    for step in workflow.steps:
        values.extend((step.step_id, step.kind))
        if step.locator is not None:
            values.extend((step.locator.role, step.locator.label))
        if step.require_file_selected is not None:
            values.extend((step.require_file_selected.role, step.require_file_selected.label))
        if step.action is not None:
            values.append(step.action)
        if step.text is not None:
            values.append(step.text)
        if step.expected_text is not None:
            values.append(step.expected_text)
        if step.url is not None:
            values.append(step.url)
    try:
        for value in values:
            value.encode("utf-8", errors="strict")
    except UnicodeEncodeError:
        raise WorkflowDefinitionError("workflow contains invalid Unicode") from None


def _reject_duplicate_workflow_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON object key")
        result[key] = value
    return result


def _reject_workflow_json_constant(_value: str) -> None:
    raise ValueError("non-finite JSON constants are unsupported")


class _RunnerStop(Exception):
    def __init__(self, reason: str, step_state: str) -> None:
        self.reason = reason
        self.step_state = step_state
        super().__init__(reason)


def _control_snapshot_signature(items: Sequence[Mapping[str, Any]]) -> tuple[tuple[Any, ...], ...]:
    """Build an ephemeral semantic signature; refs and page metadata are excluded."""

    return tuple(
        (
            item["role"],
            item["text"],
            item["tag"],
            item.get("type"),
            item.get("disabled"),
            item.get("checked"),
            item.get("file_selected"),
        )
        for item in items
    )


def _copy_control_snapshot(snapshot: Mapping[str, Any]) -> dict[str, Any]:
    """Copy validated snapshot metadata before retaining an opt-in baseline."""

    copied = dict(snapshot)
    items = snapshot.get("items")
    if isinstance(items, list):
        copied["items"] = [dict(item) if isinstance(item, Mapping) else item for item in items]
    return copied


class _SnapshotChangeTracker:
    """Track baseline, cycles, and a changed state stable for two observations."""

    def __init__(self) -> None:
        self.baseline: tuple[tuple[Any, ...], ...] | None = None
        self.candidate: tuple[tuple[Any, ...], ...] | None = None
        self.candidate_count = 0
        self.changed = False

    def observe(self, signature: tuple[tuple[Any, ...], ...]) -> str:
        if self.baseline is None:
            self.baseline = signature
            return "baseline"
        if signature == self.baseline:
            return "state_cycle" if self.changed else "baseline"
        self.changed = True
        if signature == self.candidate:
            self.candidate_count += 1
        else:
            self.candidate = signature
            self.candidate_count = 1
        return "stable_change" if self.candidate_count >= 2 else "changed"


class AsyncBrowserWorkflowRunner(BrowserWorkflowRunner):
    """Async runner for the same registered workflows and caller-owned MCP session."""

    def __init__(
        self,
        transport: AsyncToolsCallTransport,
        *,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], Awaitable[None]] = asyncio.sleep,
        timeline: OperationTimeline | None = None,
    ) -> None:
        if not callable(transport):
            raise TypeError("transport must be a callable bound to one initialized MCP session")
        if timeline is not None and type(timeline) is not OperationTimeline:
            raise TypeError("timeline must be an OperationTimeline or None")
        self._transport = transport
        self._clock = clock
        self._sleep = sleep
        self._timeline = timeline
        self._workflows: dict[str, BrowserWorkflow] = {}

    async def run(
        self,
        name: str,
        *,
        timeout_ms: int = 30_000,
        cancelled: Callable[[], bool] | None = None,
    ) -> WorkflowResult:
        if type(timeout_ms) is not int or not 1 <= timeout_ms <= _MAX_TOTAL_TIMEOUT_MS:
            raise ValueError(f"timeout_ms must be between 1 and {_MAX_TOTAL_TIMEOUT_MS}")
        if not isinstance(name, str):
            raise KeyError("workflow is not registered")
        try:
            workflow = self._workflows[name]
        except KeyError:
            raise KeyError("workflow is not registered") from None

        records = [StepEvidence(step_id=step.step_id) for step in workflow.steps]
        deadline = self._clock() + timeout_ms / 1000
        last_confirmed: str | None = None
        stop_reason: str | None = None

        for index, step in enumerate(workflow.steps):
            record = records[index]
            if self._is_cancelled(cancelled):
                record.state = "cancelled"
                stop_reason = "cancelled"
                break
            step_deadline = min(deadline, self._clock() + step.timeout_ms / 1000)
            if self._remaining(step_deadline) <= 0:
                record.state = "timed_out"
                stop_reason = "timeout"
                break

            if step.kind == "navigate":
                if self._is_cancelled(cancelled):
                    record.state = "cancelled"
                    stop_reason = "cancelled"
                    break
                remaining = self._remaining(step_deadline)
                if remaining <= 0:
                    record.state = "timed_out"
                    stop_reason = "timeout"
                    break
                arguments = {
                    "browser": workflow.browser,
                    "tab_id": workflow.tab_id,
                    "url": step.url,
                }
                try:
                    response = await self._call_tool(
                        _NAVIGATE_TOOL,
                        arguments,
                        timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                        step_kind=step.kind,
                        action="navigate",
                    )
                except Exception:
                    record.state = "outcome_unknown"
                    record.delivered = None
                    record.verified = None
                    stop_reason = "outcome_unknown"
                    break
                parsed = _parse_navigation_response(response, workflow, step.url or "")
                if parsed is None:
                    record.state = "outcome_unknown"
                    record.delivered = None
                    record.verified = None
                    stop_reason = "outcome_unknown"
                    break
                delivered, user_action_required = parsed
                record.delivered = delivered
                if delivered is None:
                    record.state = "outcome_unknown"
                    stop_reason = "outcome_unknown"
                    break
                record.verified = False
                if not delivered:
                    record.state = "user_action_required" if user_action_required else "not_delivered"
                    stop_reason = record.state
                    break
                record.state = "dispatched_unverified"
                if self._remaining(step_deadline) <= 0:
                    stop_reason = "timeout"
                    break
                if self._is_cancelled(cancelled):
                    stop_reason = "cancelled"
                    break
                continue

            if step.kind == "wait_for_locator":
                observed = False
                while self._remaining(step_deadline) > 0:
                    if self._is_cancelled(cancelled):
                        record.state = "cancelled"
                        stop_reason = "cancelled"
                        break
                    try:
                        snapshot = await self._snapshot(
                            workflow,
                            step_deadline,
                            include_content=False,
                            cancelled=cancelled,
                            step_kind=step.kind,
                        )
                    except _RunnerStop as stop:
                        record.state = stop.step_state
                        stop_reason = stop.reason
                        break
                    count = self._match_count(snapshot["items"], step.locator)
                    record.match_count = count
                    if count == (1 if step.present else 0):
                        record.state = "observed"
                        last_confirmed = step.step_id
                        observed = True
                        break
                    if count > 1:
                        record.state = "ambiguous"
                        stop_reason = "ambiguous"
                        break
                    remaining = self._remaining(step_deadline)
                    if remaining > 0:
                        await self._sleep(min(step.poll_interval_ms / 1000, remaining))
                if stop_reason is not None:
                    break
                if not observed:
                    record.state = "condition_timeout"
                    stop_reason = "condition_timeout"
                    break
                continue

            if step.kind == "wait_for_file_selected":
                selected = False
                while self._remaining(step_deadline) > 0:
                    if self._is_cancelled(cancelled):
                        record.state = "cancelled"
                        stop_reason = "cancelled"
                        break
                    try:
                        snapshot = await self._snapshot(
                            workflow,
                            step_deadline,
                            include_content=False,
                            cancelled=cancelled,
                            step_kind=step.kind,
                            strict_controls=True,
                        )
                    except _RunnerStop as stop:
                        record.state = stop.step_state
                        stop_reason = stop.reason
                        break
                    matches = self._matching_items(snapshot["items"], step.locator)
                    if len(matches) > 1:
                        record.state = "ambiguous"
                        stop_reason = "ambiguous"
                        break
                    if len(matches) != 1:
                        record.state = "file_selection_unconfirmed"
                        stop_reason = "file_selection_unconfirmed"
                        break
                    item = matches[0]
                    if item.get("tag") != "input" or item.get("type") != "file":
                        record.state = "file_selection_unconfirmed"
                        stop_reason = "file_selection_unconfirmed"
                        break
                    file_selected = item.get("file_selected")
                    if type(file_selected) is not bool:
                        record.state = "file_selection_unconfirmed"
                        stop_reason = "file_selection_unconfirmed"
                        break
                    record.observed = file_selected
                    if file_selected is True:
                        record.state = "observed"
                        last_confirmed = step.step_id
                        selected = True
                        break
                    remaining = self._remaining(step_deadline)
                    if remaining > 0:
                        await self._sleep(min(step.poll_interval_ms / 1000, remaining))
                if stop_reason is not None:
                    break
                if not selected:
                    record.state = "condition_timeout"
                    stop_reason = "condition_timeout"
                    break
                continue

            if step.kind == "wait_for_snapshot_change":
                tracker = _SnapshotChangeTracker()
                completed = False
                baseline_snapshot: dict[str, Any] | None = None
                record.observed = False
                record.observation_count = 0
                while (self._remaining(step_deadline) > 0 and
                       record.observation_count < _MAX_SNAPSHOT_CHANGE_OBSERVATIONS):
                    if self._is_cancelled(cancelled):
                        record.state = "cancelled"
                        stop_reason = "cancelled"
                        break
                    try:
                        snapshot = await self._snapshot(
                            workflow,
                            step_deadline,
                            include_content=False,
                            cancelled=cancelled,
                            step_kind=step.kind,
                            strict_controls=True,
                        )
                    except _RunnerStop as stop:
                        record.state = stop.step_state
                        stop_reason = stop.reason
                        break
                    record.observation_count = (record.observation_count or 0) + 1
                    if step.include_diff and baseline_snapshot is None:
                        baseline_snapshot = _copy_control_snapshot(snapshot)
                    transition = tracker.observe(_control_snapshot_signature(snapshot["items"]))
                    record.observed = tracker.changed
                    if transition == "state_cycle":
                        record.state = "state_cycle"
                        stop_reason = "state_cycle"
                        break
                    if transition == "stable_change":
                        if step.include_diff:
                            try:
                                snapshot_diff = diff_browser_snapshots(
                                    baseline_snapshot or {}, _copy_control_snapshot(snapshot)
                                )
                                if snapshot_diff["added"] or snapshot_diff["removed"]:
                                    record.snapshot_diff = snapshot_diff
                            except Exception:
                                record.state = "failed"
                                stop_reason = "snapshot_unavailable"
                                break
                        record.state = "observed"
                        last_confirmed = step.step_id
                        completed = True
                        break
                    if record.observation_count >= _MAX_SNAPSHOT_CHANGE_OBSERVATIONS:
                        record.state = "observation_limit"
                        stop_reason = "observation_limit"
                        break
                    remaining = self._remaining(step_deadline)
                    if remaining > 0:
                        await self._sleep(min(step.poll_interval_ms / 1000, remaining))
                if stop_reason is not None:
                    break
                if not completed:
                    record.state = "condition_timeout"
                    stop_reason = "condition_timeout"
                    break
                continue

            if step.kind == "locate":
                try:
                    snapshot = await self._snapshot(
                        workflow,
                        step_deadline,
                        include_content=False,
                        cancelled=cancelled,
                        step_kind=step.kind,
                    )
                except _RunnerStop as stop:
                    record.state = stop.step_state
                    stop_reason = stop.reason
                    break
                count = self._match_count(snapshot["items"], step.locator)
                record.match_count = count
                if count == 1:
                    record.state = "observed"
                    last_confirmed = step.step_id
                else:
                    record.state = "ambiguous" if count > 1 else "not_found"
                    stop_reason = record.state
                    break
                continue

            if step.kind == "action":
                # Refresh the ref immediately before every mutation.
                try:
                    snapshot = await self._snapshot(
                        workflow,
                        step_deadline,
                        include_content=False,
                        cancelled=cancelled,
                        step_kind=step.kind,
                        action=step.action,
                        strict_controls=step.require_file_selected is not None,
                    )
                except _RunnerStop as stop:
                    record.state = stop.step_state
                    stop_reason = stop.reason
                    break
                matches = self._matching_items(snapshot["items"], step.locator)
                record.match_count = len(matches)
                if len(matches) != 1:
                    if len(matches) == 0 and step.skip_if_missing:
                        if self._is_cancelled(cancelled):
                            record.state = "cancelled"
                            stop_reason = "cancelled"
                            break
                        if self._remaining(step_deadline) <= 0:
                            record.state = "timed_out"
                            stop_reason = "timeout"
                            break
                        record.state = "skipped"
                        continue
                    record.state = "ambiguous" if len(matches) > 1 else "not_found"
                    stop_reason = record.state
                    break
                target_ref = matches[0].get("ref")
                if not self._valid_ref(target_ref):
                    record.state = "invalid_snapshot"
                    stop_reason = "invalid_snapshot"
                    break
                if step.require_file_selected is not None:
                    gate_state = self._file_selection_gate(snapshot["items"], step.require_file_selected)
                    if gate_state is not None:
                        record.state = gate_state
                        stop_reason = gate_state
                        break
                if self._is_cancelled(cancelled):
                    record.state = "cancelled"
                    stop_reason = "cancelled"
                    break
                remaining = self._remaining(step_deadline)
                if remaining <= 0:
                    record.state = "timed_out"
                    stop_reason = "timeout"
                    break
                arguments: dict[str, Any] = {
                    "browser": workflow.browser,
                    "tab_id": workflow.tab_id,
                    "ref": target_ref,
                    "action": step.action,
                }
                if step.text is not None:
                    arguments["text"] = step.text
                try:
                    response = await self._call_tool(
                        _ACTION_TOOL,
                        arguments,
                        timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                        step_kind=step.kind,
                        action=step.action,
                    )
                except Exception:
                    # The action may have been applied even though its reply was lost.
                    record.state = "outcome_unknown"
                    record.delivered = None
                    record.verified = None
                    stop_reason = "outcome_unknown"
                    break
                parsed = self._parse_action(response, workflow, step)
                if parsed is None:
                    record.state = "outcome_unknown"
                    record.delivered = None
                    record.verified = None
                    stop_reason = "outcome_unknown"
                    break
                delivered, verified, outcome_unknown, stale, fallback = parsed
                record.delivered = delivered
                record.verified = verified
                if outcome_unknown or delivered is None:
                    record.state = "outcome_unknown"
                    stop_reason = "outcome_unknown"
                    break
                if not delivered:
                    if fallback == _VISUAL_FALLBACK:
                        record.fallback = fallback
                        record.state = "visual_fallback_required"
                    else:
                        record.state = "stale_ref" if stale else "not_delivered"
                    stop_reason = record.state
                    break
                if verified:
                    record.state = "verified"
                    last_confirmed = step.step_id
                else:
                    record.state = "dispatched_unverified"
                if self._remaining(step_deadline) <= 0:
                    stop_reason = "timeout"
                    break
                if self._is_cancelled(cancelled):
                    stop_reason = "cancelled"
                    break
                continue

            if step.kind == "wait_visible_text":
                condition_met = False
                while self._remaining(step_deadline) > 0:
                    if self._is_cancelled(cancelled):
                        record.state = "cancelled"
                        stop_reason = "cancelled"
                        break
                    try:
                        presence_observed = await self._scan_visible_text(
                            workflow,
                            step_deadline,
                            step.expected_text or "",
                            cancelled=cancelled,
                            step_kind=step.kind,
                        )
                    except _RunnerStop as stop:
                        record.state = stop.step_state
                        stop_reason = stop.reason
                        break
                    record.observed = presence_observed
                    if presence_observed is step.present:
                        record.state = "observed"
                        last_confirmed = step.step_id
                        condition_met = True
                        break
                    remaining = self._remaining(step_deadline)
                    if remaining > 0:
                        await self._sleep(min(step.poll_interval_ms / 1000, remaining))
                if stop_reason is not None:
                    break
                if not condition_met:
                    record.state = "condition_timeout"
                    stop_reason = "condition_timeout"
                    break
                continue

            if step.kind == "readback":
                try:
                    observed = await self._scan_visible_text(
                        workflow,
                        step_deadline,
                        step.expected_text or "",
                        cancelled=cancelled,
                        step_kind=step.kind,
                    )
                except _RunnerStop as stop:
                    record.state = stop.step_state
                    stop_reason = stop.reason
                    break
                record.observed = observed
                if observed:
                    record.state = "verified"
                    last_confirmed = step.step_id
                else:
                    record.state = "readback_mismatch"
                    stop_reason = "readback_mismatch"
                    break

        state = "completed" if stop_reason is None else "stopped"
        return WorkflowResult(
            workflow=workflow.name,
            state=state,
            stop_reason=stop_reason,
            last_confirmed_step_id=last_confirmed,
            steps=tuple(records),
        )

    async def _snapshot(
        self,
        workflow: BrowserWorkflow,
        deadline: float,
        *,
        include_content: bool,
        cancelled: Callable[[], bool] | None,
        step_kind: str,
        action: str | None = None,
        content_cursor: str | None = None,
        strict_controls: bool = False,
    ) -> Mapping[str, Any]:
        if content_cursor is not None and (
            not include_content or type(content_cursor) is not str or
            _CONTENT_CURSOR.fullmatch(content_cursor) is None
        ):
            raise _RunnerStop("content_unavailable", "failed")
        if self._is_cancelled(cancelled):
            raise _RunnerStop("cancelled", "cancelled")
        remaining = self._remaining(deadline)
        if remaining <= 0:
            raise _RunnerStop("timeout", "timed_out")
        arguments: dict[str, Any] = {
            "browser": workflow.browser,
            "tab_id": workflow.tab_id,
            "max_items": 100,
        }
        if include_content:
            arguments["include_content"] = True
        if content_cursor is not None:
            arguments["content_cursor"] = content_cursor
        try:
            response = await self._call_tool(
                _SNAPSHOT_TOOL,
                arguments,
                timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                step_kind=step_kind,
                action=action,
            )
        except TimeoutError:
            raise _RunnerStop("timeout", "timed_out") from None
        except Exception:
            raise _RunnerStop("transport_error", "failed") from None
        if self._remaining(deadline) <= 0:
            raise _RunnerStop("timeout", "timed_out")
        if self._is_cancelled(cancelled):
            raise _RunnerStop("cancelled", "cancelled")
        parsed = BrowserWorkflowRunner._parse_snapshot(
            response, workflow, include_content=include_content, strict_controls=strict_controls
        )
        if parsed is None:
            raise _RunnerStop("snapshot_unavailable", "failed")
        return parsed

    async def _scan_visible_text(
        self,
        workflow: BrowserWorkflow,
        deadline: float,
        expected_text: str,
        *,
        cancelled: Callable[[], bool] | None,
        step_kind: str,
    ) -> bool:
        seen_cursors: set[str] = set()
        content_cursor: str | None = None
        for page_index in range(_MAX_CONTENT_PAGES):
            snapshot = await self._snapshot(
                workflow,
                deadline,
                include_content=True,
                cancelled=cancelled,
                step_kind=step_kind,
                content_cursor=content_cursor,
            )
            content_cursor = self._next_content_cursor(snapshot, seen_cursors)
            if self._contains_text(snapshot.get("content"), expected_text):
                return True
            if content_cursor is None:
                return False
            if page_index + 1 == _MAX_CONTENT_PAGES:
                raise _RunnerStop("content_unavailable", "failed")
        return False

    async def _call_tool(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
        step_kind: str,
        action: str | None = None,
    ) -> Mapping[str, Any]:
        call_kind = (
            "snapshot" if name == _SNAPSHOT_TOOL
            else "action" if name in {_ACTION_TOOL, _NAVIGATE_TOOL}
            else None
        )
        started_ns = None
        if self._timeline is not None and call_kind is not None:
            try:
                started_ns = time.monotonic_ns()
            except Exception:
                pass
        try:
            response = await self._transport(name, dict(arguments), timeout=timeout)
        except BaseException as error:
            self._record_transport_event(
                call_kind=call_kind,
                step_kind=step_kind,
                action=action,
                started_ns=started_ns,
                state="transport_raised",
                failure_kind=transport_failure_kind(error),
            )
            raise
        self._record_transport_event(
            call_kind=call_kind,
            step_kind=step_kind,
            action=action,
            started_ns=started_ns,
            state="transport_returned",
        )
        if not isinstance(response, Mapping):
            raise TypeError("MCP transport returned a non-object result")
        result = response.get("result")
        if isinstance(result, Mapping):
            response = result
        return response

    def _record_transport_event(
        self,
        *,
        call_kind: str | None,
        step_kind: str,
        action: str | None,
        started_ns: int | None,
        state: str,
        failure_kind: str | None = None,
    ) -> None:
        if self._timeline is None or call_kind is None or started_ns is None:
            return
        duration_ms = 0
        try:
            elapsed_ms = (time.monotonic_ns() - started_ns) // 1_000_000
            duration_ms = min(MAX_DURATION_MS, max(0, elapsed_ms))
        except Exception:
            pass
        try:
            self._timeline.record_browser_call(
                call_kind=call_kind,
                step_kind=step_kind,
                action=action,
                duration_ms=duration_ms,
                state=state,
                failure_kind=failure_kind,
            )
        except BaseException:
            # Optional timeline writes must not affect transport semantics.
            return


_VISIBLE_CONTENT_READ_ERROR_REASONS = {
    "invalid_request",
    "cancelled",
    "timeout",
    "transport_error",
    "mcp_error",
    "snapshot_unavailable",
    "content_unavailable",
    "content_schema_error",
    "text_limit_exceeded",
}


class VisibleContentReadError(RuntimeError):
    """Sanitized fail-closed error from an explicit visible-content read."""

    def __init__(self, reason: str) -> None:
        if type(reason) is not str or reason not in _VISIBLE_CONTENT_READ_ERROR_REASONS:
            reason = "snapshot_unavailable"
        self.reason = reason
        super().__init__(f"visible content read failed: {reason}")


@dataclass(frozen=True)
class VisibleContentBlock:
    """One validated visible page text block; it contains no browser metadata."""

    __slots__ = ("type", "text")

    type: str
    text: str


class BrowserVisibleContentReader:
    """Explicitly read bounded visible text through a caller-owned MCP transport."""

    def __init__(
        self,
        transport: ToolsCallTransport,
        *,
        max_total_text_chars: int = MAX_VISIBLE_CONTENT_TEXT_CHARS,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        if not callable(transport):
            raise TypeError("transport must be callable")
        if type(max_total_text_chars) is not int or not 1 <= max_total_text_chars <= MAX_VISIBLE_CONTENT_TEXT_CHARS:
            raise ValueError("max_total_text_chars is outside the supported range")
        if not callable(clock):
            raise TypeError("clock must be callable")
        self._transport = transport
        self._max_total_text_chars = max_total_text_chars
        self._clock = clock

    def read(
        self,
        browser: str,
        tab_id: int,
        *,
        timeout_ms: int = 30_000,
        cancelled: Callable[[], bool] | None = None,
    ) -> tuple[VisibleContentBlock, ...]:
        """Read all available visible text, or raise without returning partial blocks."""

        _validate_visible_content_request(browser, tab_id, timeout_ms, cancelled)
        deadline = self._clock() + timeout_ms / 1000
        blocks: list[VisibleContentBlock] = []
        total_chars = 0
        seen_cursors: set[str] = set()
        content_cursor: str | None = None

        for page_index in range(MAX_VISIBLE_CONTENT_PAGES):
            if BrowserWorkflowRunner._is_cancelled(cancelled):
                raise VisibleContentReadError("cancelled")
            remaining = deadline - self._clock()
            if remaining <= 0:
                raise VisibleContentReadError("timeout")
            arguments = _visible_content_snapshot_arguments(browser, tab_id, content_cursor)
            try:
                response = self._transport(
                    _SNAPSHOT_TOOL,
                    arguments,
                    timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                )
            except TimeoutError:
                raise VisibleContentReadError("timeout") from None
            except Exception:
                raise VisibleContentReadError("transport_error") from None
            if deadline - self._clock() <= 0:
                raise VisibleContentReadError("timeout")
            if BrowserWorkflowRunner._is_cancelled(cancelled):
                raise VisibleContentReadError("cancelled")

            evidence = _visible_content_snapshot_evidence(response, browser, tab_id)
            content_cursor = _visible_content_next_cursor(evidence, seen_cursors)
            page_blocks, page_chars = _visible_content_blocks(evidence.get("content"))
            if total_chars + page_chars > self._max_total_text_chars:
                raise VisibleContentReadError("text_limit_exceeded")
            blocks.extend(page_blocks)
            total_chars += page_chars
            if content_cursor is None:
                return tuple(blocks)
            if page_index + 1 == MAX_VISIBLE_CONTENT_PAGES:
                raise VisibleContentReadError("content_unavailable")

        raise VisibleContentReadError("content_unavailable")


class AsyncBrowserVisibleContentReader(BrowserVisibleContentReader):
    """Async counterpart for a caller-owned asynchronous MCP transport."""

    def __init__(
        self,
        transport: AsyncToolsCallTransport,
        *,
        max_total_text_chars: int = MAX_VISIBLE_CONTENT_TEXT_CHARS,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        super().__init__(transport, max_total_text_chars=max_total_text_chars, clock=clock)

    async def read(
        self,
        browser: str,
        tab_id: int,
        *,
        timeout_ms: int = 30_000,
        cancelled: Callable[[], bool] | None = None,
    ) -> tuple[VisibleContentBlock, ...]:
        """Read all available visible text, or raise without returning partial blocks."""

        _validate_visible_content_request(browser, tab_id, timeout_ms, cancelled)
        deadline = self._clock() + timeout_ms / 1000
        blocks: list[VisibleContentBlock] = []
        total_chars = 0
        seen_cursors: set[str] = set()
        content_cursor: str | None = None

        for page_index in range(MAX_VISIBLE_CONTENT_PAGES):
            if BrowserWorkflowRunner._is_cancelled(cancelled):
                raise VisibleContentReadError("cancelled")
            remaining = deadline - self._clock()
            if remaining <= 0:
                raise VisibleContentReadError("timeout")
            arguments = _visible_content_snapshot_arguments(browser, tab_id, content_cursor)
            try:
                response = await asyncio.wait_for(
                    self._transport(
                        _SNAPSHOT_TOOL,
                        arguments,
                        timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                    ),
                    timeout=min(_MAX_CALL_TIMEOUT_SECONDS, remaining),
                )
            except TimeoutError:
                raise VisibleContentReadError("timeout") from None
            except Exception:
                raise VisibleContentReadError("transport_error") from None
            if deadline - self._clock() <= 0:
                raise VisibleContentReadError("timeout")
            if BrowserWorkflowRunner._is_cancelled(cancelled):
                raise VisibleContentReadError("cancelled")

            evidence = _visible_content_snapshot_evidence(response, browser, tab_id)
            content_cursor = _visible_content_next_cursor(evidence, seen_cursors)
            page_blocks, page_chars = _visible_content_blocks(evidence.get("content"))
            if total_chars + page_chars > self._max_total_text_chars:
                raise VisibleContentReadError("text_limit_exceeded")
            blocks.extend(page_blocks)
            total_chars += page_chars
            if content_cursor is None:
                return tuple(blocks)
            if page_index + 1 == MAX_VISIBLE_CONTENT_PAGES:
                raise VisibleContentReadError("content_unavailable")

        raise VisibleContentReadError("content_unavailable")


def _validate_visible_content_request(
    browser: str,
    tab_id: int,
    timeout_ms: int,
    cancelled: Callable[[], bool] | None,
) -> None:
    if (
        type(browser) is not str or browser not in _BROWSERS or
        type(tab_id) is not int or tab_id < 0 or
        type(timeout_ms) is not int or not 1 <= timeout_ms <= _MAX_TOTAL_TIMEOUT_MS or
        (cancelled is not None and not callable(cancelled))
    ):
        raise VisibleContentReadError("invalid_request")


def _visible_content_snapshot_arguments(
    browser: str, tab_id: int, content_cursor: str | None
) -> dict[str, Any]:
    arguments: dict[str, Any] = {
        "browser": browser,
        "tab_id": tab_id,
        "max_items": 100,
        "include_content": True,
    }
    if content_cursor is not None:
        arguments["content_cursor"] = content_cursor
    return arguments


def _visible_content_snapshot_evidence(
    response: Any, browser: str, tab_id: int
) -> Mapping[str, Any]:
    if not isinstance(response, Mapping):
        raise VisibleContentReadError("snapshot_unavailable")
    result = response.get("result")
    if isinstance(result, Mapping):
        response = result
    if response.get("isError") is True:
        raise VisibleContentReadError("mcp_error")
    evidence = response.get("structuredContent")
    if not isinstance(evidence, Mapping):
        raise VisibleContentReadError("snapshot_unavailable")
    if (
        evidence.get("connected") is not True or
        evidence.get("user_action_required") is not False or
        ("busy" in evidence and type(evidence.get("busy")) is not bool) or
        evidence.get("busy") is True or
        type(evidence.get("browser")) is not str or evidence.get("browser") != browser or
        type(evidence.get("tab_id")) is not int or evidence.get("tab_id") != tab_id
    ):
        raise VisibleContentReadError("snapshot_unavailable")
    if "content" not in evidence:
        raise VisibleContentReadError("content_schema_error")
    return evidence


def _visible_content_next_cursor(evidence: Mapping[str, Any], seen_cursors: set[str]) -> str | None:
    try:
        return BrowserWorkflowRunner._next_content_cursor(evidence, seen_cursors)
    except _RunnerStop:
        raise VisibleContentReadError("content_unavailable") from None


def _visible_content_blocks(content: Any) -> tuple[list[VisibleContentBlock], int]:
    if type(content) is not list or len(content) > _MAX_VISIBLE_CONTENT_BLOCKS_PER_PAGE:
        raise VisibleContentReadError("content_schema_error")
    blocks: list[VisibleContentBlock] = []
    page_chars = 0
    for raw_block in content:
        if not isinstance(raw_block, Mapping) or set(raw_block.keys()) != {"type", "text"}:
            raise VisibleContentReadError("content_schema_error")
        block_type = raw_block.get("type")
        text = raw_block.get("text")
        if type(block_type) is not str or block_type not in _VISIBLE_CONTENT_TYPES or type(text) is not str:
            raise VisibleContentReadError("content_schema_error")
        try:
            text.encode("utf-8", errors="strict")
            utf16_units = len(text.encode("utf-16-le", errors="strict")) // 2
        except UnicodeEncodeError:
            raise VisibleContentReadError("content_schema_error") from None
        if utf16_units > _MAX_VISIBLE_CONTENT_BLOCK_CHARS:
            raise VisibleContentReadError("content_schema_error")
        page_chars += len(text)
        if page_chars > _MAX_VISIBLE_CONTENT_PAGE_CHARS:
            raise VisibleContentReadError("content_schema_error")
        blocks.append(VisibleContentBlock(type=block_type, text=text))
    return blocks, page_chars


@dataclass(frozen=True)
class BrowserUploadOpenPanelWorkflowResult:
    """Fixed, privacy-safe statuses for native chooser upload handoff."""

    panel_status: str
    selection_status: str
    submit_status: str
    receiver_status: str

    def as_dict(self) -> dict[str, str]:
        return {
            "panel_status": self.panel_status,
            "selection_status": self.selection_status,
            "submit_status": self.submit_status,
            "receiver_status": self.receiver_status,
        }


def _browser_upload_workflows(
    transport: Any,
    *,
    browser: Any,
    tab_id: Any,
    file_input_locator: Any,
    submit_locator: Any,
    selection_timeout_ms: Any,
    submit_timeout_ms: Any,
    cancelled: Any,
) -> tuple[BrowserWorkflowRunner, str, str]:
    if not callable(transport):
        raise WorkflowDefinitionError("transport must be a callable for one initialized MCP session")
    runner = BrowserWorkflowRunner(transport)
    names = _register_browser_upload_workflows(
        runner,
        browser=browser,
        tab_id=tab_id,
        file_input_locator=file_input_locator,
        submit_locator=submit_locator,
        selection_timeout_ms=selection_timeout_ms,
        submit_timeout_ms=submit_timeout_ms,
        cancelled=cancelled,
    )
    return runner, names[0], names[1]


def _register_browser_upload_workflows(
    runner: Any,
    *,
    browser: Any,
    tab_id: Any,
    file_input_locator: Any,
    submit_locator: Any,
    selection_timeout_ms: Any,
    submit_timeout_ms: Any,
    cancelled: Any,
) -> tuple[str, str]:
    if cancelled is not None and not callable(cancelled):
        raise WorkflowDefinitionError("cancelled must be a callable when provided")
    if (type(selection_timeout_ms) is not int or
            not 1 <= selection_timeout_ms <= _MAX_STEP_TIMEOUT_MS):
        raise WorkflowDefinitionError(
            f"selection_timeout_ms must be between 1 and {_MAX_STEP_TIMEOUT_MS}",
        )
    if type(submit_timeout_ms) is not int or not 1 <= submit_timeout_ms <= _MAX_STEP_TIMEOUT_MS:
        raise WorkflowDefinitionError(
            f"submit_timeout_ms must be between 1 and {_MAX_STEP_TIMEOUT_MS}",
        )
    if (not isinstance(file_input_locator, Locator) or type(file_input_locator.role) is not str or
            file_input_locator.role != "file" or type(file_input_locator.label) is not str or
            not file_input_locator.label or len(file_input_locator.label) > 512):
        raise WorkflowDefinitionError("file_input_locator must name one exact file input")
    if (not isinstance(submit_locator, Locator) or type(submit_locator.role) is not str or
            submit_locator.role != "button" or type(submit_locator.label) is not str or
            not submit_locator.label or len(submit_locator.label) > 512):
        raise WorkflowDefinitionError("submit_locator must name one exact button")
    for value in (file_input_locator.label, submit_locator.label):
        try:
            value.encode("utf-8", errors="strict")
        except UnicodeEncodeError:
            raise WorkflowDefinitionError("locator labels must be valid Unicode") from None

    selection_workflow_name = "browser_upload_selection_receipt"
    submit_workflow_name = "browser_upload_single_submit"
    runner.register(BrowserWorkflow(
        selection_workflow_name,
        browser,
        tab_id,
        (WorkflowStep.wait_for_file_selected(
            "file_selected",
            file_input_locator,
            timeout_ms=selection_timeout_ms,
        ),),
    ))
    runner.register(BrowserWorkflow(
        submit_workflow_name,
        browser,
        tab_id,
        (WorkflowStep.act(
            "submit",
            role=submit_locator.role,
            label=submit_locator.label,
            action="click",
            timeout_ms=submit_timeout_ms,
            require_file_selected=file_input_locator,
        ),),
    ))
    return selection_workflow_name, submit_workflow_name


def _browser_upload_request_timeout(value: Any) -> float:
    if type(value) not in {int, float}:
        raise WorkflowDefinitionError("request_timeout_seconds must be a bounded number")
    try:
        timeout = float(value)
    except (OverflowError, ValueError):
        raise WorkflowDefinitionError("request_timeout_seconds is outside the supported bound") from None
    if not math.isfinite(timeout) or not 0.1 <= timeout <= 10.0:
        raise WorkflowDefinitionError("request_timeout_seconds is outside the supported bound")
    return timeout


def _browser_upload_native_panel_status(result: NativeOpenPanelReceiverReceiptResult) -> str:
    allowed = {"verified", "cancelled", "needs_review", "visual_handoff", "outcome_unknown"}
    status = result.panel_status
    return status if type(status) is str and status in allowed else "outcome_unknown"


def _browser_upload_selection_status(
    panel_result: NativeOpenPanelReceiverReceiptResult,
    *,
    observer_called: bool,
) -> str:
    if panel_result.panel_confirmed is not True or not observer_called:
        return "not_checked"
    if panel_result.receiver_verified is True:
        return "verified"
    if panel_result.receiver_verified is False:
        return "not_confirmed"
    return "unknown"


def _browser_upload_submit_status(result: WorkflowResult) -> str:
    if len(result.steps) != 1:
        return "outcome_unknown"
    state = result.steps[0].state
    if state == "dispatched_unverified":
        return "dispatched"
    if state == "outcome_unknown":
        return "outcome_unknown"
    return "not_dispatched"


def _call_browser_upload_receiver_observer(observer: Callable[[], Any]) -> str:
    try:
        receipt = observer()
    except (Exception, asyncio.CancelledError):
        return "unknown"
    if type(receipt) is bool:
        return "verified" if receipt else "not_confirmed"
    if inspect.iscoroutine(receipt):
        receipt.close()
    return "unknown"


async def _call_browser_upload_receiver_observer_async(
    observer: Callable[[], Any],
) -> str:
    try:
        receipt = observer()
        if inspect.isawaitable(receipt):
            observer_task = asyncio.ensure_future(receipt)
            while True:
                try:
                    receipt = await asyncio.shield(observer_task)
                    break
                except asyncio.CancelledError:
                    if not observer_task.done():
                        continue
                    try:
                        receipt = observer_task.result()
                    except (Exception, asyncio.CancelledError):
                        return "unknown"
                    break
    except (Exception, asyncio.CancelledError):
        return "unknown"
    if type(receipt) is bool:
        return "verified" if receipt else "not_confirmed"
    return "unknown"


def run_browser_upload_open_panel_workflow(
    transport: ToolsCallTransport,
    *,
    browser: str,
    tab_id: int,
    file_input_locator: Locator,
    submit_locator: Locator,
    app: str,
    owner_window_ref: str,
    expected_basename: str,
    confirm_button_label: str,
    receiver_observer: Callable[[], bool],
    selection_timeout_ms: int = 5_000,
    submit_timeout_ms: int = 5_000,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> BrowserUploadOpenPanelWorkflowResult:
    """Confirm one caller-prepared Open panel, gate one upload, and check receipt.

    The caller opens the native chooser and selects the intended file through its
    separate visual workflow. This helper never opens the chooser, lists files,
    reads paths, selects a file, or uses GUI input. It confirms the existing
    owner-bound Open panel once, then checks one exact file-input locator through
    a complete, nontruncated same-tab browser snapshot. Only that receipt enables
    one submit action, which takes another fresh snapshot and rechecks the file
    selection gate immediately before dispatch.

    The required receiver observer is a caller-owned, read-only, finite check.
    It runs once only after a dispatched or outcome-unknown submit. Its exact
    boolean result is mapped to a fixed status; the caller must bound the check.
    """

    timeout = _browser_upload_request_timeout(request_timeout_seconds)
    if not callable(receiver_observer):
        raise WorkflowDefinitionError("receiver_observer must be a callable read-only receipt check")
    runner, selection_name, submit_name = _browser_upload_workflows(
        transport,
        browser=browser,
        tab_id=tab_id,
        file_input_locator=file_input_locator,
        submit_locator=submit_locator,
        selection_timeout_ms=selection_timeout_ms,
        submit_timeout_ms=submit_timeout_ms,
        cancelled=cancelled,
    )
    selection_calls = 0

    def file_selection_observer() -> bool:
        nonlocal selection_calls
        selection_calls += 1
        selection = runner.run(selection_name, timeout_ms=selection_timeout_ms, cancelled=cancelled)
        return (
            selection.state == "completed"
            and len(selection.steps) == 1
            and selection.steps[0].step_id == "file_selected"
            and selection.steps[0].state == "observed"
            and selection.steps[0].observed is True
        )

    panel_result = run_native_open_panel_receiver_receipt_workflow(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind="open_panel",
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        receiver_observer=file_selection_observer,
        request_timeout_seconds=timeout,
        cancelled=cancelled,
    )
    panel_status = _browser_upload_native_panel_status(panel_result)
    selection_status = _browser_upload_selection_status(
        panel_result,
        observer_called=selection_calls == 1,
    )
    submit_status = "not_attempted"
    receiver_status = "not_observed"
    if panel_result.panel_confirmed is True and panel_result.receiver_verified is True:
        submit_result = runner.run(submit_name, timeout_ms=submit_timeout_ms, cancelled=cancelled)
        submit_status = _browser_upload_submit_status(submit_result)
        if submit_status in {"dispatched", "outcome_unknown"}:
            receiver_status = _call_browser_upload_receiver_observer(receiver_observer)
    elif panel_result.panel_confirmed is True:
        submit_status = "not_dispatched"
    return BrowserUploadOpenPanelWorkflowResult(
        panel_status=panel_status,
        selection_status=selection_status,
        submit_status=submit_status,
        receiver_status=receiver_status,
    )


async def run_browser_upload_open_panel_workflow_async(
    transport: AsyncToolsCallTransport,
    *,
    browser: str,
    tab_id: int,
    file_input_locator: Locator,
    submit_locator: Locator,
    app: str,
    owner_window_ref: str,
    expected_basename: str,
    confirm_button_label: str,
    receiver_observer: Callable[[], bool | Awaitable[bool]],
    selection_timeout_ms: int = 5_000,
    submit_timeout_ms: int = 5_000,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> BrowserUploadOpenPanelWorkflowResult:
    """Async counterpart to :func:`run_browser_upload_open_panel_workflow`.

    The browser and panel calls share the same caller-owned initialized MCP
    transport. The receipt observer is read-only and caller-bounded; when it
    returns an awaitable, the helper awaits that one observation to completion.
    """

    timeout = _browser_upload_request_timeout(request_timeout_seconds)
    if not callable(receiver_observer):
        raise WorkflowDefinitionError("receiver_observer must be a callable read-only receipt check")
    runner = AsyncBrowserWorkflowRunner(transport)
    selection_name, submit_name = _register_browser_upload_workflows(
        runner,
        browser=browser,
        tab_id=tab_id,
        file_input_locator=file_input_locator,
        submit_locator=submit_locator,
        selection_timeout_ms=selection_timeout_ms,
        submit_timeout_ms=submit_timeout_ms,
        cancelled=cancelled,
    )
    selection_calls = 0

    async def file_selection_observer() -> bool:
        nonlocal selection_calls
        selection_calls += 1
        selection = await runner.run(selection_name, timeout_ms=selection_timeout_ms, cancelled=cancelled)
        return (
            selection.state == "completed"
            and len(selection.steps) == 1
            and selection.steps[0].step_id == "file_selected"
            and selection.steps[0].state == "observed"
            and selection.steps[0].observed is True
        )

    panel_result = await run_native_open_panel_receiver_receipt_workflow_async(
        transport,
        app=app,
        owner_window_ref=owner_window_ref,
        expected_panel_kind="open_panel",
        expected_basename=expected_basename,
        confirm_button_label=confirm_button_label,
        receiver_observer=file_selection_observer,
        request_timeout_seconds=timeout,
        cancelled=cancelled,
    )
    panel_status = _browser_upload_native_panel_status(panel_result)
    selection_status = _browser_upload_selection_status(
        panel_result,
        observer_called=selection_calls == 1,
    )
    submit_status = "not_attempted"
    receiver_status = "not_observed"
    if panel_result.panel_confirmed is True and panel_result.receiver_verified is True:
        submit_result = await runner.run(submit_name, timeout_ms=submit_timeout_ms, cancelled=cancelled)
        submit_status = _browser_upload_submit_status(submit_result)
        if submit_status in {"dispatched", "outcome_unknown"}:
            receiver_status = await _call_browser_upload_receiver_observer_async(receiver_observer)
    elif panel_result.panel_confirmed is True:
        submit_status = "not_dispatched"
    return BrowserUploadOpenPanelWorkflowResult(
        panel_status=panel_status,
        selection_status=selection_status,
        submit_status=submit_status,
        receiver_status=receiver_status,
    )
