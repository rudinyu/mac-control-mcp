"""Opt-in, background-only live AX verification for mac_ax_select_text.

The default run never builds, registers, or launches a GUI app. A live run requires
both explicit flags, an unlocked attended desktop, Accessibility permission, and a
fresh project server:

  MACCONTROL_RUN_AX_TEXT_SELECTION_GUI=1 \
  MACCONTROL_AX_TEXT_SELECTION_USER_IDLE=1 \
  MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" \
    python3 -B tests/test_ax_text_selection_gui.py

The fixture has a UUID bundle ID, contains only fixed test text, and opens its
editor window behind the existing desktop windows. The runner sends no mouse or
keyboard input and never activates the fixture. It requires the fixture process's
own AX focused element to be the editor while the real foreground app and pointer
remain unchanged. If macOS does not expose that background first responder, the
live case skips without trying to focus it. AX's read-then-set operation is not an
atomic compare-and-set; the production tool's pre/post checks and this independent
receiver verify observable state but cannot close that race.
"""

from __future__ import annotations

import json
import os
import plistlib
import selectors
import shutil
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from types import SimpleNamespace
from typing import Any
from unittest.mock import patch

from protocol_environment import NO_DESKTOP_SESSION, approve_before_launch, desktop_session_missing, waits_for_approval, wait_until_left_alone


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
FIXTURE_SOURCE = ROOT / "tests" / "AXTextSelectionFixture.swift"
RUN_ENV = "MACCONTROL_RUN_AX_TEXT_SELECTION_GUI"
IDLE_ENV = "MACCONTROL_AX_TEXT_SELECTION_USER_IDLE"
SERVER_ENV = "MAC_CONTROL_SERVER"
FIXTURE_VALUE = "前言：重複句😀｜中段——重複句｜結尾🧪"
TARGET = "重複句"
PREFIX = "——"
SUFFIX = "｜"
CONTROL_KEY = "MACCONTROLAXTextSelectionControlPath"
RESPONSE_KEY = "MACCONTROLAXTextSelectionResponsePath"
PROTECTED_BUNDLE_IDS = {
    "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.AuthorizationUI",
    "com.apple.AuthenticationServicesUI", "com.apple.AppleCredentialManagerUI",
    "com.apple.CoreServicesUIAgent", "com.apple.authorizationhost", "com.apple.systempreferences",
}
TREE_STOP_CODES = {"element_limit", "time_limit", "app_not_answering", "read_error"}
FIND_STOP_CODES = TREE_STOP_CODES | {"match_limit"}
FIXTURE_BUNDLE_NAME = "AXTextSelectionFixture.app"
FIXTURE_EXECUTABLE_NAME = "AXTextSelectionFixture"
FIXTURE_BUNDLE_ID_PREFIX = "tw.com.eaman.MacControlTest.axtextselection."
ALLOWED_TOOL_CALLS = {
    "mac_status", "mac_list_apps", "mac_launch_app", "mac_find", "mac_ui_tree",
    "mac_ax_select_text",
}
LSREGISTER = Path(
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
)


class MCPStdio:
    def __init__(self, executable: Path):
        self.process = subprocess.Popen(
            [str(executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1,
        )
        self.next_id = 0
        self.tool_calls: list[str] = []
        self.selector = selectors.DefaultSelector()
        assert self.process.stdout is not None
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    @waits_for_approval
    def request(self, method: str, params: dict[str, Any] | None = None,
                timeout: float = 30) -> dict[str, Any]:
        self.next_id += 1
        request_id = self.next_id
        message: dict[str, Any] = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        assert self.process.stdin is not None
        self.process.stdin.write(json.dumps(message, ensure_ascii=False) + "\n")
        self.process.stdin.flush()
        if not self.selector.select(timeout):
            raise TimeoutError(f"MCP request timed out: {method}")
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError(f"MCP server exited during {method} (status {self.process.poll()})")
        reply = json.loads(line)
        if reply.get("id") != request_id:
            raise AssertionError(f"Unexpected MCP response id for {method}")
        if "error" in reply:
            raise AssertionError(f"MCP protocol error during {method}")
        result = reply.get("result")
        if not isinstance(result, dict):
            raise AssertionError(f"MCP returned no result for {method}")
        return result

    def notify(self, method: str, params: dict[str, Any] | None = None) -> None:
        message: dict[str, Any] = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        assert self.process.stdin is not None
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()

    def call(self, name: str, arguments: dict[str, Any], timeout: float = 30):
        self.tool_calls.append(name)
        response = self.request("tools/call", {"name": name, "arguments": arguments}, timeout)
        if response.get("isError"):
            content = response.get("content", [])
            error: dict[str, Any] = {"message": "unreadable_tool_error"}
            if content and isinstance(content[0], dict) and isinstance(content[0].get("text"), str):
                try:
                    payload = json.loads(content[0]["text"])
                    candidate = payload.get("error", payload) if isinstance(payload, dict) else None
                    if isinstance(candidate, dict):
                        error = candidate
                except json.JSONDecodeError:
                    pass
            return None, error
        structured = response.get("structuredContent")
        if not isinstance(structured, dict):
            raise AssertionError(f"{name} returned no structuredContent")
        return structured, None

    def close(self) -> None:
        try:
            if self.process.stdin is not None:
                self.process.stdin.close()
            self.process.wait(timeout=8)
        except (OSError, subprocess.TimeoutExpired):
            self.process.kill()
            self.process.wait(timeout=5)
        self.selector.close()
        if self.process.stdout is not None:
            self.process.stdout.close()


def require_success(mcp: MCPStdio, name: str, arguments: dict[str, Any], timeout: float = 30):
    result, error = mcp.call(name, arguments, timeout)
    if error is not None:
        raise AssertionError(f"{name} failed: {error.get('code')}: {error.get('message')}")
    return result


def utf16_units(value: str) -> int:
    return len(value.encode("utf-16-le")) // 2


def matching_ranges(value: str, needle: str) -> list[tuple[int, int]]:
    if not needle:
        return []
    offsets: list[tuple[int, int]] = []
    index = 0
    while True:
        found = value.find(needle, index)
        if found < 0:
            return offsets
        start = utf16_units(value[:found])
        offsets.append((start, utf16_units(needle)))
        index = found + 1


def expected_utf16_range(value: str, needle: str, occurrence: int, placement: str) -> tuple[int, int]:
    matches = matching_ranges(value, needle)
    if occurrence < 0 or occurrence >= len(matches):
        raise ValueError("fixture occurrence is out of bounds")
    start, length = matches[occurrence]
    if placement == "select":
        return start, length
    if placement == "before":
        return start, 0
    if placement == "after":
        return start + length, 0
    raise ValueError("unsupported fixture placement")


def validate_server_path() -> Path:
    raw = os.environ.get(SERVER_ENV)
    if not raw:
        raise unittest.SkipTest(f"Set {SERVER_ENV} to this project's freshly built server")
    try:
        server = Path(raw).resolve(strict=True)
        build_root = BUILD_ROOT.resolve(strict=True)
    except OSError:
        raise unittest.SkipTest("The project .build server path is unavailable") from None
    expected = BUILD_ROOT / "mac-control-mcp"
    if server != expected.resolve(strict=False):
        raise unittest.SkipTest(f"Refusing a server outside the expected project output {expected}")
    if not server.is_file() or not os.access(server, os.X_OK) or server.stat().st_uid != os.getuid():
        raise unittest.SkipTest("The project MCP server must be executable and owned by this user")
    if not server.is_relative_to(build_root):
        raise unittest.SkipTest("The MCP server resolves outside the project .build directory")
    return server


def build_fixture(folder: Path, bundle_id: str, control_path: Path,
                  response_path: Path) -> tuple[Path, Path]:
    app = folder / FIXTURE_BUNDLE_NAME
    contents = app / "Contents"
    executable_dir = contents / "MacOS"
    executable_dir.mkdir(parents=True)
    executable = executable_dir / "AXTextSelectionFixture"
    module_cache = folder / "swift-module-cache"
    module_cache.mkdir()
    developer_dir = os.environ.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-module-cache-path", str(module_cache),
         "-parse-as-library", str(FIXTURE_SOURCE), "-o", str(executable)],
        cwd=ROOT, env={**os.environ, "DEVELOPER_DIR": developer_dir}, check=True,
        stdin=subprocess.DEVNULL,
    )
    info = {
        "CFBundleExecutable": executable.name,
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": f"MacControl AX Text Selection Fixture {bundle_id.rsplit('.', 1)[-1][:8]}",
        "CFBundleDisplayName": "MacControl AX Text Selection Fixture",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "NSHighResolutionCapable": True,
        CONTROL_KEY: str(control_path),
        RESPONSE_KEY: str(response_path),
    }
    info_path = contents / "Info.plist"
    with info_path.open("wb") as stream:
        plistlib.dump(info, stream)
    return app, executable


def _validated_fixture_app_path(app: Path, bundle_id: str) -> Path:
    """Accept only the exact UUID app bundle created by this runner under .build."""
    suffix = bundle_id.removeprefix(FIXTURE_BUNDLE_ID_PREFIX) \
        if isinstance(bundle_id, str) and bundle_id.startswith(FIXTURE_BUNDLE_ID_PREFIX) else ""
    if len(suffix) != 32 or any(character not in "0123456789abcdef" for character in suffix):
        raise AssertionError("Refusing exact-path launch for a non-UUID AX text fixture bundle ID")
    try:
        supplied = Path(app).absolute()
        raw_build_root = BUILD_ROOT.absolute()
        resolved = supplied.resolve(strict=True)
        build_root = BUILD_ROOT.resolve(strict=True)
    except (OSError, RuntimeError, ValueError) as error:
        raise AssertionError("The exact AX text fixture bundle path could not be verified") from error
    expected_folder_prefix = f"ax-text-selection-{suffix[:8]}-"
    if BUILD_ROOT.is_symlink() or supplied.name != FIXTURE_BUNDLE_NAME \
            or supplied.parent.parent != raw_build_root \
            or not supplied.parent.name.startswith(expected_folder_prefix) \
            or supplied.is_symlink() or supplied.parent.is_symlink() \
            or resolved != build_root / supplied.parent.name / FIXTURE_BUNDLE_NAME:
        raise AssertionError("Refusing exact-path launch outside this runner's UUID-scoped temporary fixture")
    try:
        with (resolved / "Contents" / "Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise AssertionError("The exact AX text fixture bundle identity could not be verified") from error
    if not isinstance(info, dict) or info.get("CFBundleIdentifier") != bundle_id \
            or info.get("CFBundleExecutable") != FIXTURE_EXECUTABLE_NAME:
        raise AssertionError("The exact AX text fixture bundle has an unexpected identity")
    return supplied


def _fixture_app_records(mcp: MCPStdio, bundle_id: str) -> list[dict[str, Any]]:
    result = require_success(mcp, "mac_list_apps", {})
    apps = result.get("apps")
    if not isinstance(apps, list):
        raise AssertionError("mac_list_apps returned no app list while checking the AX text fixture")
    return find_app({"apps": apps}, bundle_id)


def _require_launch_desktop_unchanged(
    mcp: MCPStdio, *, original_bundle: str, original_name: str,
    baseline_cursor: tuple[float, float],
) -> None:
    status = require_success(mcp, "mac_status", {})
    if status.get("screen_locked") is not False or status.get("curtain_state") != "off":
        raise unittest.SkipTest("The desktop lock or Screen Curtain state changed; stopping safely")
    if status.get("frontmost_bundle_id") != original_bundle \
            or status.get("frontmost_app") != original_name \
            or sample_cursor(status) != baseline_cursor:
        raise unittest.SkipTest("The foreground or pointer changed; stopping without another fixture launch")


def launch_fixture_with_app_not_found_fallback(
    mcp: MCPStdio, *, app: Path, bundle_id: str, original_bundle: str,
    original_name: str, baseline_cursor: tuple[float, float],
    on_launch_attempt,
) -> tuple[dict[str, Any], bool]:
    """Use mac_launch_app, or open only the exact UUID fixture after confirmed no delivery."""
    launched, error = mcp.call(
        "mac_launch_app", {"bundle_id": bundle_id, "background": True}, timeout=60
    )
    if error is None:
        on_launch_attempt()
        if not isinstance(launched, dict) or launched.get("bundle_id") != bundle_id \
                or launched.get("active") is not False \
                or type(launched.get("pid")) is not int or launched["pid"] <= 1:
            raise AssertionError("mac_launch_app did not confirm one inactive AX text fixture process")
        return launched, False

    code = error.get("code") if isinstance(error, dict) else None
    delivered = error.get("delivered") if isinstance(error, dict) else None
    if code == "OUTCOME_UNKNOWN":
        on_launch_attempt()
        raise AssertionError("mac_launch_app outcome is unknown; refusing to start another fixture process")
    if code != "APP_NOT_FOUND" or delivered is not False:
        raise AssertionError(
            f"Exact-path fixture fallback requires confirmed undelivered APP_NOT_FOUND; got {code}, delivered={delivered}"
        )

    fixture_app = _validated_fixture_app_path(app, bundle_id)
    _require_launch_desktop_unchanged(
        mcp, original_bundle=original_bundle, original_name=original_name,
        baseline_cursor=baseline_cursor,
    )
    if _fixture_app_records(mcp, bundle_id):
        raise AssertionError("An AX text fixture process appeared after APP_NOT_FOUND; refusing a second launch")

    on_launch_attempt()
    try:
        launch = subprocess.run(
            ["/usr/bin/open", "-g", "-n", str(fixture_app)],
            cwd=fixture_app.parent,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
            timeout=15,
        )
    except subprocess.TimeoutExpired as error:
        raise AssertionError("Exact-path AX text fixture launch timed out; refusing another launch") from error
    if launch.returncode != 0:
        raise AssertionError(f"Exact-path AX text fixture launch failed with exit status {launch.returncode}")

    deadline = time.monotonic() + 15
    while True:
        records = _fixture_app_records(mcp, bundle_id)
        if len(records) > 1:
            raise AssertionError("More than one process matched the UUID AX text fixture after fallback launch")
        if records:
            record = records[0]
            process_id = record.get("pid")
            if type(process_id) is not int or process_id <= 1 or record.get("active") is not False:
                raise AssertionError("Exact-path fallback did not confirm one valid, inactive AX text fixture PID")
            _require_launch_desktop_unchanged(
                mcp, original_bundle=original_bundle, original_name=original_name,
                baseline_cursor=baseline_cursor,
            )
            return {
                "bundle_id": bundle_id,
                "pid": process_id,
                "active": False,
                "hidden": record.get("hidden"),
            }, True
        _require_launch_desktop_unchanged(
            mcp, original_bundle=original_bundle, original_name=original_name,
            baseline_cursor=baseline_cursor,
        )
        if time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    raise AssertionError("Exact-path fallback did not expose one matching AX text fixture PID within 15 seconds")


def write_command(path: Path, command: str) -> str:
    request_id = uuid.uuid4().hex
    temporary = path.with_name(path.name + ".new")
    data = json.dumps({"id": request_id, "command": command}, ensure_ascii=False).encode("utf-8")
    with temporary.open("wb") as stream:
        stream.write(data)
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)
    return request_id


def receive_snapshot(control_path: Path, response_path: Path, bundle_id: str,
                    fixture_pid: int, timeout: float = 3) -> dict[str, Any]:
    request_id = write_command(control_path, "snapshot")
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            response = json.loads(response_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            time.sleep(0.05)
            continue
        if isinstance(response, dict) and response.get("id") == request_id:
            if response.get("bundle_id") != bundle_id or response.get("pid") != fixture_pid:
                raise AssertionError("The independent fixture receiver reported a different process identity")
            if not isinstance(response.get("value"), str) or not isinstance(response.get("selected_range"), dict):
                raise AssertionError("The independent fixture receiver returned an incomplete text snapshot")
            selected_range = response["selected_range"]
            if type(selected_range.get("location")) is not int or type(selected_range.get("length")) is not int:
                raise AssertionError("The independent fixture receiver returned an invalid UTF-16 range")
            if not isinstance(response.get("first_responder"), bool):
                raise AssertionError("The independent fixture receiver did not report first-responder state")
            if not isinstance(response.get("initial_responder_set_request_succeeded"), bool):
                raise AssertionError("The independent fixture receiver did not report initial responder setup")
            if response.get("window_is_key") is not False:
                raise AssertionError("The fixture window became key while the test was running in background")
            if response.get("window_is_visible") is not True:
                raise AssertionError("The independent receiver could not confirm a visible fixture window")
            return response
        time.sleep(0.05)
    raise AssertionError("The independent fixture receiver did not answer the snapshot request")


def sample_cursor(status: dict[str, Any]) -> tuple[float, float] | None:
    point = status.get("cursor_display")
    if not isinstance(point, dict):
        return None
    x, y = point.get("x"), point.get("y")
    if any(isinstance(value, bool) or not isinstance(value, (int, float)) for value in (x, y)):
        return None
    return float(x), float(y)


def find_app(apps_result: dict[str, Any], bundle_id: str) -> list[dict[str, Any]]:
    apps = apps_result.get("apps")
    if not isinstance(apps, list):
        return []
    return [app for app in apps if isinstance(app, dict) and app.get("bundle_id") == bundle_id]


def require_original_foreground(mcp: MCPStdio, *, bundle_id: str, name: str, pid: int,
                                cursor: tuple[float, float], fixture_bundle_id: str,
                                fixture_pid: int) -> None:
    status = require_success(mcp, "mac_status", {})
    if status.get("screen_locked") is not False or status.get("curtain_state") != "off":
        raise unittest.SkipTest("The session lock or Screen Curtain state changed; stopping safely")
    front_changed = status.get("frontmost_bundle_id") != bundle_id or status.get("frontmost_app") != name
    if front_changed or sample_cursor(status) != cursor:
        raise unittest.SkipTest("The real foreground or pointer changed; stopping without another AX request: "
                                f"foreground_changed={front_changed}, pointer {cursor} to {sample_cursor(status)}")

    apps_result = require_success(mcp, "mac_list_apps", {})
    active_originals = [item for item in find_app(apps_result, bundle_id) if item.get("active") is True]
    fixture_records = find_app(apps_result, fixture_bundle_id)
    if len(active_originals) != 1 or active_originals[0].get("pid") != pid:
        raise unittest.SkipTest("The real foreground process identity is ambiguous or changed")
    if len(fixture_records) != 1 or fixture_records[0].get("pid") != fixture_pid \
            or fixture_records[0].get("active") is not False \
            or fixture_records[0].get("hidden") is not False:
        raise unittest.SkipTest("The UUID fixture is no longer the same inactive process")


def walk_tree(node: Any):
    if not isinstance(node, dict):
        return
    yield node
    children = node.get("children")
    if isinstance(children, list):
        for child in children:
            yield from walk_tree(child)


def fixed_stopped_by(result: dict[str, Any], allowed: set[str], *, null_code: str) -> str:
    code = result.get("stopped_by")
    if isinstance(code, str) and code in allowed:
        return code
    if code is None:
        return null_code
    return "unknown"


def tree_incomplete_code(result: dict[str, Any]) -> str:
    code = fixed_stopped_by(result, TREE_STOP_CODES, null_code="unspecified")
    if code == "unspecified" and type(result.get("unanswered")) is int \
            and result["unanswered"] > 0:
        return "app_not_answering"
    return code


def locate_focused_editor(tree_result: dict[str, Any]) -> tuple[dict[str, Any] | None, str]:
    """Return the unique focused fixture field and a fixed, content-free reason."""
    if not isinstance(tree_result, dict):
        return None, "tree_unavailable"
    if tree_result.get("truncated") is True:
        code = fixed_stopped_by(tree_result, TREE_STOP_CODES, null_code="unknown")
        return None, f"tree_truncated:{code}"
    tree = tree_result.get("tree")
    if not isinstance(tree, dict):
        return None, "tree_missing"
    nodes = list(walk_tree(tree))
    focused = tree_result.get("focused")
    if tree_result.get("complete") is not True:
        tree_has_unanswered_nodes = any(node.get("unanswered") is True for node in nodes)
        if tree_has_unanswered_nodes:
            return None, "tree_incomplete:app_not_answering"
        if isinstance(focused, dict) and focused.get("unanswered") is True:
            return None, "focused_incomplete:app_not_answering"
        incomplete_code = tree_incomplete_code(tree_result)
        if focused is None and tree_result.get("stopped_by") in (None, ""):
            unanswered = tree_result.get("unanswered")
            if type(unanswered) is int and unanswered > 0:
                return None, f"focused_incomplete:{incomplete_code}"
            return None, f"focused_unavailable:{incomplete_code}"
        return None, f"tree_incomplete:{incomplete_code}"

    text_areas = [node for node in nodes if node.get("role") == "AXTextArea"]
    candidates = [node for node in text_areas if node.get("value") == FIXTURE_VALUE]
    if len(candidates) > 1:
        return None, "field_ambiguous"
    if not candidates:
        if text_areas:
            if any(not isinstance(node.get("value"), str) for node in text_areas):
                return None, "field_value_unavailable"
            return None, "field_value_mismatch"
        if any(node.get("value") == FIXTURE_VALUE for node in nodes):
            return None, "field_role_mismatch"
        return None, "field_missing"
    field = candidates[0]
    if not isinstance(field.get("ref"), str) or not field["ref"]:
        return None, "field_ref_unavailable"

    if not isinstance(focused, dict):
        return None, "focused_unavailable"
    if focused.get("role") != "AXTextArea":
        return None, "focused_role_mismatch"
    focused_ref = focused.get("ref")
    if not isinstance(focused_ref, str) or not focused_ref:
        return None, "focused_ref_unavailable"
    if focused_ref != field["ref"]:
        return None, "focused_ref_mismatch"
    return field, "ready"


def valid_ref_for_snapshot(ref: Any, snapshot: Any) -> bool:
    if not isinstance(ref, str) or not ref or not isinstance(snapshot, str) or not snapshot:
        return False
    parts = ref.split(".")
    return (len(parts) == 2 and parts[0] == snapshot and parts[1].isdigit()
            and not parts[1].startswith("0"))


def locate_unique_editor_from_find(find_result: Any) -> tuple[dict[str, Any] | None, str]:
    """Require a complete, exact-role/value search before treating one match as unique."""
    if not isinstance(find_result, dict):
        return None, "find_unavailable"
    matches = find_result.get("matches")
    if not isinstance(matches, list):
        return None, "find_matches_unavailable"
    if len(matches) > 1:
        code = fixed_stopped_by(find_result, FIND_STOP_CODES, null_code="unknown")
        suffix = f":{code}" if find_result.get("complete") is not True else ""
        return None, f"field_ambiguous{suffix}"
    # On macOS 27.3 a text view's description and a title-bar button's children always fail to read. Neither can hide
    # the fixture's only editor, so a found match stands when single unreadable elements are all that was left out.
    only_unreadable = find_result.get("only_unreadable_elements") is True \
        and find_result.get("stopped_by") == "read_error" and bool(matches)
    if find_result.get("complete") is not True and not only_unreadable:
        code = fixed_stopped_by(find_result, FIND_STOP_CODES, null_code="depth_limit")
        return None, f"find_incomplete:{code}"
    if not only_unreadable and find_result.get("stopped_by") not in (None, ""):
        return None, "find_status_inconsistent"
    if not matches:
        return None, "field_missing"
    field = matches[0]
    if not isinstance(field, dict):
        return None, "field_descriptor_unavailable"
    if field.get("role") != "AXTextArea":
        return None, "field_role_mismatch"
    value = field.get("value")
    if not isinstance(value, str):
        return None, "field_value_unavailable"
    if value != FIXTURE_VALUE:
        return None, "field_value_mismatch"
    if not valid_ref_for_snapshot(field.get("ref"), find_result.get("snapshot")):
        return None, "field_ref_unavailable"
    return field, "ready"


def confirm_focused_editor(field: dict[str, Any], find_result: dict[str, Any],
                           tree_result: Any, bundle_id: str) -> tuple[dict[str, Any] | None, str]:
    """Confirm the app-level focused AX element is the same unique search result."""
    if not isinstance(tree_result, dict):
        return None, "focus_tree_unavailable"
    if tree_result.get("bundle_id") != bundle_id:
        return None, "focus_bundle_mismatch"
    find_snapshot = find_result.get("snapshot")
    tree_snapshot = tree_result.get("snapshot")
    if not isinstance(find_snapshot, str) or not find_snapshot \
            or tree_snapshot != find_snapshot:
        return None, "focus_snapshot_mismatch"
    if not valid_ref_for_snapshot(field.get("ref"), find_snapshot):
        return None, "field_ref_unavailable"
    # The same unreadable description; the focused element's role, value, and ref are still checked below.
    only_unreadable = tree_result.get("stopped_by") == "read_error" and tree_result.get("unanswered") == 0
    if tree_result.get("truncated") is True and not only_unreadable:
        code = fixed_stopped_by(tree_result, TREE_STOP_CODES, null_code="unknown")
        return None, f"focus_tree_truncated:{code}"
    if tree_result.get("complete") is not True and not only_unreadable:
        return None, f"focus_tree_incomplete:{tree_incomplete_code(tree_result)}"
    if not isinstance(tree_result.get("tree"), dict):
        return None, "focus_tree_missing"
    focused = tree_result.get("focused")
    if not isinstance(focused, dict):
        return None, "focused_unavailable"
    if focused.get("unanswered") is True:
        return None, "focused_incomplete"
    if focused.get("role") != "AXTextArea":
        return None, "focused_role_mismatch"
    value = focused.get("value")
    if not isinstance(value, str):
        return None, "focused_value_unavailable"
    if value != FIXTURE_VALUE:
        return None, "focused_value_mismatch"
    if not valid_ref_for_snapshot(focused.get("ref"), tree_snapshot):
        return None, "focused_ref_unavailable"
    if focused["ref"] != field.get("ref"):
        return None, "focused_ref_mismatch"
    return field, "ready"


def probe_focused_editor(mcp: MCPStdio, bundle_id: str) -> tuple[dict[str, Any] | None, str]:
    """Find a unique exact field, then compare its ref with app-level focus.

    The prior depth-8 mac_ui_tree stopped at its reported 200-element limit. That
    establishes the limit as the cause, but the result does not identify which AX
    branch consumed the budget; a large native NSTextView subtree is plausible but
    unconfirmed. Keep the full search bounded and fail closed on every incomplete
    result, then read only the window root while mac_ui_tree separately describes
    the focused AX element. Both calls must stay in the same per-process snapshot.
    """
    found, find_error = mcp.call("mac_find", {
        "app": bundle_id, "role": "AXTextArea", "text": FIXTURE_VALUE,
        "exact": True, "limit": 2,
    }, timeout=12)
    if find_error is not None:
        return None, "find_call_failed"
    field, reason = locate_unique_editor_from_find(found)
    if field is None:
        return None, reason

    # max_depth=0 avoids walking the large window subtree. mac_ui_tree still reads
    # AXFocusedUIElement separately; its ref must match the complete mac_find result.
    shallow_tree, tree_error = mcp.call("mac_ui_tree", {
        "app": bundle_id, "max_depth": 0,
    }, timeout=12)
    if tree_error is not None:
        return None, "focus_tree_call_failed"
    return confirm_focused_editor(field, found, shallow_tree, bundle_id)


def is_process_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


class AXTextSelectionPureTests(unittest.TestCase):
    def test_fixture_has_two_literal_targets_and_utf16_context(self) -> None:
        ranges = matching_ranges(FIXTURE_VALUE, TARGET)
        self.assertEqual(len(ranges), 2)
        second_character_index = FIXTURE_VALUE.rfind(TARGET)
        self.assertEqual(ranges[1][0], utf16_units(FIXTURE_VALUE[:second_character_index]))
        self.assertEqual(FIXTURE_VALUE[second_character_index - len(PREFIX):second_character_index], PREFIX)
        second_end = second_character_index + len(TARGET)
        self.assertEqual(FIXTURE_VALUE[second_end:second_end + len(SUFFIX)], SUFFIX)
        self.assertEqual(FIXTURE_VALUE.count(PREFIX), 1)
        self.assertEqual(FIXTURE_VALUE.count(SUFFIX), 2)
        self.assertGreater(utf16_units(FIXTURE_VALUE), len(FIXTURE_VALUE))

    def test_expected_select_before_and_after_ranges(self) -> None:
        second_start, target_length = matching_ranges(FIXTURE_VALUE, TARGET)[1]
        self.assertEqual(target_length, utf16_units(TARGET))
        self.assertEqual(expected_utf16_range(FIXTURE_VALUE, TARGET, 1, "select"),
                         (second_start, target_length))
        self.assertEqual(expected_utf16_range(FIXTURE_VALUE, TARGET, 1, "before"),
                         (second_start, 0))
        self.assertEqual(expected_utf16_range(FIXTURE_VALUE, TARGET, 1, "after"),
                         (second_start + target_length, 0))


class FakeFixtureLaunchMCP:
    def __init__(self, *, launch_result=None, launch_error=None, app_lists=(), statuses=()):
        self.launch_result = launch_result
        self.launch_error = launch_error
        self.app_lists = list(app_lists)
        self.statuses = list(statuses)
        self.calls: list[tuple[str, dict[str, Any]]] = []

    def call(self, name: str, arguments: dict[str, Any], timeout: float = 30):
        self.calls.append((name, arguments))
        if name == "mac_launch_app":
            return self.launch_result, self.launch_error
        if name == "mac_status":
            if not self.statuses:
                raise AssertionError("unexpected mac_status request")
            status = self.statuses.pop(0) if len(self.statuses) > 1 else self.statuses[0]
            return status, None
        if name == "mac_list_apps":
            if not self.app_lists:
                raise AssertionError("unexpected mac_list_apps request")
            return {"apps": self.app_lists.pop(0)}, None
        raise AssertionError(f"unexpected MCP tool call: {name}")


class AXFixtureLaunchFallbackTests(unittest.TestCase):
    bundle_id = f"{FIXTURE_BUNDLE_ID_PREFIX}{'a' * 32}"
    original_bundle = "com.example.foreground"
    original_name = "Known Foreground"
    cursor = (31.5, 72.0)
    status = {
        "screen_locked": False,
        "curtain_state": "off",
        "frontmost_bundle_id": original_bundle,
        "frontmost_app": original_name,
        "cursor_display": {"x": cursor[0], "y": cursor[1]},
    }

    def make_fixture_app(self, build_root: Path, *, bundle_id: str | None = None) -> Path:
        suffix = (bundle_id or self.bundle_id).removeprefix(FIXTURE_BUNDLE_ID_PREFIX)
        folder = build_root / f"ax-text-selection-{suffix[:8]}-fixture"
        app = folder / FIXTURE_BUNDLE_NAME
        executable_dir = app / "Contents" / "MacOS"
        executable_dir.mkdir(parents=True)
        (executable_dir / FIXTURE_EXECUTABLE_NAME).write_text("fixture", encoding="utf-8")
        with (app / "Contents" / "Info.plist").open("wb") as stream:
            plistlib.dump({
                "CFBundleIdentifier": bundle_id or self.bundle_id,
                "CFBundleExecutable": FIXTURE_EXECUTABLE_NAME,
                "CFBundlePackageType": "APPL",
            }, stream)
        return app

    def launch(self, mcp, app, attempts):
        return launch_fixture_with_app_not_found_fallback(
            mcp, app=app, bundle_id=self.bundle_id,
            original_bundle=self.original_bundle, original_name=self.original_name,
            baseline_cursor=self.cursor,
            on_launch_attempt=lambda: attempts.append(True),
        )

    def test_successful_mac_launch_app_path_is_preserved(self) -> None:
        launched = {"bundle_id": self.bundle_id, "pid": 420, "active": False}
        mcp = FakeFixtureLaunchMCP(launch_result=launched)
        attempts: list[bool] = []

        with patch.object(subprocess, "run", side_effect=AssertionError("fallback must not run")):
            result, used_fallback = self.launch(mcp, Path("unused"), attempts)

        self.assertEqual(result, launched)
        self.assertFalse(used_fallback)
        self.assertEqual(attempts, [True])
        self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_confirmed_app_not_found_opens_only_the_validated_bundle_in_background(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ax-text-launch-contract-") as temporary:
            build_root = Path(temporary)
            app = self.make_fixture_app(build_root)
            record = {"bundle_id": self.bundle_id, "pid": 421, "active": False, "hidden": False}
            mcp = FakeFixtureLaunchMCP(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                app_lists=[[], [record]], statuses=[self.status, self.status],
            )
            attempts: list[bool] = []

            def run_open(*args, **kwargs):
                self.assertEqual(attempts, [True])
                return SimpleNamespace(returncode=0)

            with patch.dict(globals(), {"BUILD_ROOT": build_root}), patch.object(
                subprocess, "run", side_effect=run_open
            ) as open_app:
                result, used_fallback = self.launch(mcp, app, attempts)

        self.assertEqual(result, {"bundle_id": self.bundle_id, "pid": 421,
                                  "active": False, "hidden": False})
        self.assertTrue(used_fallback)
        self.assertEqual(attempts, [True])
        open_app.assert_called_once()
        self.assertEqual(open_app.call_args.args[0], ["/usr/bin/open", "-g", "-n", str(app)])
        self.assertEqual(open_app.call_args.kwargs["cwd"], app.parent)
        self.assertEqual(open_app.call_args.kwargs["timeout"], 15)
        self.assertEqual([name for name, _ in mcp.calls], [
            "mac_launch_app", "mac_status", "mac_list_apps", "mac_list_apps", "mac_status",
        ])

    def test_unknown_or_different_launch_failures_never_use_exact_path_fallback(self) -> None:
        errors = (
            ({"code": "APP_NOT_FOUND", "delivered": None}, "APP_NOT_FOUND"),
            ({"code": "PERMISSION_DENIED", "delivered": False}, "PERMISSION_DENIED"),
        )
        for error, expected in errors:
            with self.subTest(error=error):
                mcp = FakeFixtureLaunchMCP(launch_error=error)
                attempts: list[bool] = []
                with patch.object(subprocess, "run", side_effect=AssertionError("fallback must not run")):
                    with self.assertRaisesRegex(AssertionError, expected):
                        self.launch(mcp, Path("unused"), attempts)
                self.assertEqual(attempts, [])
                self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_unknown_launch_outcome_marks_process_for_cleanup_without_retry(self) -> None:
        mcp = FakeFixtureLaunchMCP(launch_error={"code": "OUTCOME_UNKNOWN", "delivered": None})
        attempts: list[bool] = []
        with patch.object(subprocess, "run", side_effect=AssertionError("unknown outcome must not retry")):
            with self.assertRaisesRegex(AssertionError, "outcome is unknown"):
                self.launch(mcp, Path("unused"), attempts)
        self.assertEqual(attempts, [True])
        self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_existing_process_or_changed_foreground_refuses_fallback_before_open(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ax-text-launch-contract-") as temporary:
            build_root = Path(temporary)
            app = self.make_fixture_app(build_root)
            existing = {"bundle_id": self.bundle_id, "pid": 430, "active": False}
            cases = (
                ([self.status], [[existing]], "appeared after APP_NOT_FOUND"),
                ([{**self.status, "frontmost_bundle_id": "com.example.changed"}], [], "foreground or pointer changed"),
                ([{**self.status, "cursor_display": {"x": 33.0, "y": 72.0}}], [], "foreground or pointer changed"),
            )
            for statuses, app_lists, expected in cases:
                with self.subTest(expected=expected):
                    mcp = FakeFixtureLaunchMCP(
                        launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                        app_lists=app_lists, statuses=statuses,
                    )
                    attempts: list[bool] = []
                    with patch.dict(globals(), {"BUILD_ROOT": build_root}), patch.object(
                        subprocess, "run", side_effect=AssertionError("unsafe fallback must not open")
                    ):
                        with self.assertRaisesRegex((AssertionError, unittest.SkipTest), expected):
                            self.launch(mcp, app, attempts)
                    self.assertEqual(attempts, [])

    def test_fallback_requires_exact_uuid_bundle_and_inactive_process(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ax-text-launch-contract-") as temporary:
            build_root = Path(temporary) / "build"
            build_root.mkdir()
            outside_app = self.make_fixture_app(Path(temporary) / "outside")
            mcp = FakeFixtureLaunchMCP(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                statuses=[self.status],
            )
            attempts: list[bool] = []
            with patch.dict(globals(), {"BUILD_ROOT": build_root}), patch.object(
                subprocess, "run", side_effect=AssertionError("unsafe bundle must not open")
            ):
                with self.assertRaisesRegex(AssertionError, "outside this runner"):
                    self.launch(mcp, outside_app, attempts)
            self.assertEqual(attempts, [])

            app = self.make_fixture_app(build_root)
            active_record = {"bundle_id": self.bundle_id, "pid": 431, "active": True}
            active_mcp = FakeFixtureLaunchMCP(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                app_lists=[[], [active_record]], statuses=[self.status],
            )
            with patch.dict(globals(), {"BUILD_ROOT": build_root}), patch.object(
                subprocess, "run", return_value=SimpleNamespace(returncode=0)
            ):
                with self.assertRaisesRegex(AssertionError, "inactive AX text fixture PID"):
                    self.launch(active_mcp, app, attempts)


class AXFocusedEditorClassificationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.field = {"role": "AXTextArea", "value": FIXTURE_VALUE, "ref": "a1b2c3.1"}
        self.focused = {"role": "AXTextArea", "ref": "a1b2c3.1"}
        self.result = {"complete": True, "truncated": False,
                       "tree": {"role": "AXWindow", "children": [self.field]},
                       "focused": self.focused}

    def test_same_focused_and_tree_ref_is_ready(self) -> None:
        field, reason = locate_focused_editor(self.result)
        self.assertEqual(reason, "ready")
        self.assertIsNotNone(field)
        self.assertEqual(field.get("ref") if field else None, "a1b2c3.1")

    def test_incomplete_or_truncated_tree_has_distinct_reason(self) -> None:
        incomplete = dict(self.result, complete=False,
                          tree={"role": "AXWindow", "unanswered": True})
        truncated = dict(self.result, truncated=True, stopped_by="element_limit")
        self.assertEqual(locate_focused_editor(incomplete)[1], "tree_incomplete:app_not_answering")
        self.assertEqual(locate_focused_editor(truncated)[1], "tree_truncated:element_limit")
        unknown = dict(self.result, truncated=True, stopped_by="private detail")
        self.assertEqual(locate_focused_editor(unknown)[1], "tree_truncated:unknown")

    def test_incomplete_focused_read_is_distinguished_from_tree_failure(self) -> None:
        missing_focus = dict(self.result, complete=False, focused=None)
        unreadable_focus = dict(self.result, complete=False, focused=None, unanswered=1)
        partial_focus = dict(self.result, complete=False,
                             focused={"role": "AXTextArea", "ref": "a1b2c3.1", "unanswered": True})
        self.assertEqual(locate_focused_editor(missing_focus)[1], "focused_unavailable:unspecified")
        self.assertEqual(locate_focused_editor(unreadable_focus)[1], "focused_incomplete:app_not_answering")
        self.assertEqual(locate_focused_editor(partial_focus)[1], "focused_incomplete:app_not_answering")

    def test_unavailable_or_missing_tree_has_distinct_reason(self) -> None:
        self.assertEqual(locate_focused_editor(None)[1], "tree_unavailable")
        self.assertEqual(locate_focused_editor(dict(self.result, tree=None))[1], "tree_missing")

    def test_missing_field_value_and_role_are_distinguished(self) -> None:
        missing = dict(self.result, tree={"role": "AXWindow", "children": []})
        wrong_role = dict(self.result, tree={"role": "AXWindow", "children": [
            {"role": "AXTextField", "value": FIXTURE_VALUE, "ref": "a1b2c3.1"}
        ]})
        unreadable = dict(self.result, tree={"role": "AXWindow", "children": [
            {"role": "AXTextArea", "ref": "a1b2c3.1"}
        ]})
        mismatch = dict(self.result, tree={"role": "AXWindow", "children": [
            {"role": "AXTextArea", "value": "different fixed content", "ref": "a1b2c3.1"}
        ]})
        self.assertEqual(locate_focused_editor(missing)[1], "field_missing")
        self.assertEqual(locate_focused_editor(wrong_role)[1], "field_role_mismatch")
        self.assertEqual(locate_focused_editor(unreadable)[1], "field_value_unavailable")
        self.assertEqual(locate_focused_editor(mismatch)[1], "field_value_mismatch")

    def test_field_uniqueness_and_ref_are_checked(self) -> None:
        duplicate = dict(self.result, tree={"role": "AXWindow", "children": [
            self.field, {"role": "AXTextArea", "value": FIXTURE_VALUE, "ref": "a1b2c3.2"}
        ]})
        missing_ref = dict(self.result, tree={"role": "AXWindow", "children": [
            {"role": "AXTextArea", "value": FIXTURE_VALUE}
        ]})
        self.assertEqual(locate_focused_editor(duplicate)[1], "field_ambiguous")
        self.assertEqual(locate_focused_editor(missing_ref)[1], "field_ref_unavailable")

    def test_focused_element_failures_are_distinguished(self) -> None:
        self.assertEqual(locate_focused_editor(dict(self.result, focused=None))[1], "focused_unavailable")
        wrong_role = dict(self.result, focused={"role": "AXTextField", "ref": "a1b2c3.1"})
        missing_ref = dict(self.result, focused={"role": "AXTextArea"})
        mismatch = dict(self.result, focused={"role": "AXTextArea", "ref": "a1b2c3.2"})
        self.assertEqual(locate_focused_editor(wrong_role)[1], "focused_role_mismatch")
        self.assertEqual(locate_focused_editor(missing_ref)[1], "focused_ref_unavailable")
        self.assertEqual(locate_focused_editor(mismatch)[1], "focused_ref_mismatch")


class AXFindFocusContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.bundle_id = "tw.com.eaman.MacControlTest.axtextselection.fixture"
        self.snapshot = "a1b2c3"
        self.ref = f"{self.snapshot}.1"
        self.field = {"role": "AXTextArea", "value": FIXTURE_VALUE, "ref": self.ref}
        self.find_result = {"snapshot": self.snapshot, "complete": True, "stopped_by": None,
                            "matches": [self.field]}
        self.focus_result = {
            "bundle_id": self.bundle_id,
            "snapshot": self.snapshot,
            "complete": True,
            "truncated": False,
            "stopped_by": None,
            "tree": {"role": "AXWindow"},
            "focused": {"role": "AXTextArea", "value": FIXTURE_VALUE, "ref": self.ref},
        }

    def test_only_complete_exact_unique_search_can_resolve_field(self) -> None:
        field, reason = locate_unique_editor_from_find(self.find_result)
        self.assertEqual(reason, "ready")
        self.assertIsNotNone(field)
        self.assertEqual(field.get("ref") if field else None, self.ref)

        partial = dict(self.find_result, complete=False, stopped_by="element_limit")
        self.assertEqual(locate_unique_editor_from_find(partial)[1], "find_incomplete:element_limit")
        depth_limited = dict(self.find_result, complete=False, stopped_by=None)
        self.assertEqual(locate_unique_editor_from_find(depth_limited)[1], "find_incomplete:depth_limit")
        partial_empty = dict(self.find_result, matches=[], complete=False, stopped_by="read_error")
        self.assertEqual(locate_unique_editor_from_find(partial_empty)[1], "find_incomplete:read_error")
        unreadable = dict(self.find_result, complete=False, stopped_by="read_error", only_unreadable_elements=True)
        self.assertEqual(locate_unique_editor_from_find(unreadable)[1], "ready")
        self.assertEqual(locate_unique_editor_from_find(dict(unreadable, matches=[]))[1], "find_incomplete:read_error")
        window_missing = dict(self.find_result, complete=False, stopped_by="read_error")
        self.assertEqual(locate_unique_editor_from_find(window_missing)[1], "find_incomplete:read_error")

    def test_find_stopped_by_codes_are_fixed(self) -> None:
        for code in ("element_limit", "time_limit", "app_not_answering", "read_error", "match_limit"):
            partial = dict(self.find_result, matches=[], complete=False, stopped_by=code)
            self.assertEqual(locate_unique_editor_from_find(partial)[1], f"find_incomplete:{code}")
        unknown = dict(self.find_result, matches=[], complete=False, stopped_by="private detail")
        self.assertEqual(locate_unique_editor_from_find(unknown)[1], "find_incomplete:unknown")

    def test_multiple_matches_are_never_misreported_as_unique(self) -> None:
        duplicate = dict(self.find_result, matches=[
            self.field, {"role": "AXTextArea", "value": FIXTURE_VALUE, "ref": f"{self.snapshot}.2"}
        ], complete=False, stopped_by="match_limit")
        self.assertEqual(locate_unique_editor_from_find(duplicate)[1], "field_ambiguous:match_limit")
        complete_duplicate = dict(duplicate, complete=True, stopped_by=None)
        self.assertEqual(locate_unique_editor_from_find(complete_duplicate)[1], "field_ambiguous")

    def test_candidate_role_value_and_snapshot_are_checked(self) -> None:
        self.assertEqual(locate_unique_editor_from_find(dict(self.find_result, matches=[]))[1], "field_missing")
        wrong_role = dict(self.find_result, matches=[dict(self.field, role="AXTextField")])
        wrong_value = dict(self.find_result, matches=[dict(self.field, value="different fixed content")])
        wrong_ref = dict(self.find_result, matches=[dict(self.field, ref="z9y8x7.1")])
        self.assertEqual(locate_unique_editor_from_find(wrong_role)[1], "field_role_mismatch")
        self.assertEqual(locate_unique_editor_from_find(wrong_value)[1], "field_value_mismatch")
        self.assertEqual(locate_unique_editor_from_find(wrong_ref)[1], "field_ref_unavailable")

    def test_focused_ref_is_checked_against_find_snapshot(self) -> None:
        field, reason = locate_unique_editor_from_find(self.find_result)
        self.assertEqual(reason, "ready")
        confirmed, reason = confirm_focused_editor(field, self.find_result,
                                                   self.focus_result, self.bundle_id)
        self.assertEqual(reason, "ready")
        self.assertIsNotNone(confirmed)

        mismatch = dict(self.focus_result, focused={
            "role": "AXTextArea", "value": FIXTURE_VALUE, "ref": f"{self.snapshot}.2"
        })
        self.assertEqual(confirm_focused_editor(field, self.find_result, mismatch, self.bundle_id)[1],
                         "focused_ref_mismatch")
        other_snapshot = dict(self.focus_result, snapshot="q1w2e3")
        self.assertEqual(confirm_focused_editor(field, self.find_result, other_snapshot, self.bundle_id)[1],
                         "focus_snapshot_mismatch")
        wrong_bundle = dict(self.focus_result, bundle_id="other.bundle")
        self.assertEqual(confirm_focused_editor(field, self.find_result, wrong_bundle, self.bundle_id)[1],
                         "focus_bundle_mismatch")
        wrong_role = dict(self.focus_result, focused={"role": "AXTextField", "value": FIXTURE_VALUE,
                                                       "ref": self.ref})
        wrong_value = dict(self.focus_result, focused={"role": "AXTextArea", "value": "different fixed content",
                                                        "ref": self.ref})
        partial_focus = dict(self.focus_result, focused={"role": "AXTextArea", "value": FIXTURE_VALUE,
                                                          "ref": self.ref, "unanswered": True})
        self.assertEqual(confirm_focused_editor(field, self.find_result, wrong_role, self.bundle_id)[1],
                         "focused_role_mismatch")
        self.assertEqual(confirm_focused_editor(field, self.find_result, wrong_value, self.bundle_id)[1],
                         "focused_value_mismatch")
        self.assertEqual(confirm_focused_editor(field, self.find_result, partial_focus, self.bundle_id)[1],
                         "focused_incomplete")
        invalid_candidate = dict(field, ref=f"{self.snapshot}x.1")
        self.assertEqual(confirm_focused_editor(invalid_candidate, self.find_result,
                                                self.focus_result, self.bundle_id)[1],
                         "field_ref_unavailable")

    def test_shallow_focus_read_reports_fixed_stopped_by(self) -> None:
        field, _ = locate_unique_editor_from_find(self.find_result)
        unreadable = dict(self.focus_result, complete=False, truncated=True, stopped_by="read_error", unanswered=0)
        self.assertEqual(confirm_focused_editor(field, self.find_result, unreadable, self.bundle_id)[1], "ready")
        self.assertEqual(confirm_focused_editor(field, self.find_result, dict(unreadable, focused=None),
                                                self.bundle_id)[1], "focused_unavailable")
        for code in TREE_STOP_CODES:
            truncated = dict(self.focus_result, complete=False, truncated=True, stopped_by=code, unanswered=1)
            self.assertEqual(confirm_focused_editor(field, self.find_result, truncated, self.bundle_id)[1],
                             f"focus_tree_truncated:{code}")
        incomplete = dict(self.focus_result, complete=False, truncated=False,
                          stopped_by=None, unanswered=1)
        self.assertEqual(confirm_focused_editor(field, self.find_result, incomplete, self.bundle_id)[1],
                         "focus_tree_incomplete:app_not_answering")
        unknown = dict(self.focus_result, complete=False, truncated=True, stopped_by="private detail")
        self.assertEqual(confirm_focused_editor(field, self.find_result, unknown, self.bundle_id)[1],
                         "focus_tree_truncated:unknown")

    def test_probe_uses_complete_unique_find_then_shallow_focused_read(self) -> None:
        class StubMCP:
            def __init__(self) -> None:
                self.calls: list[tuple[str, dict[str, Any], float]] = []

            def call(self, name: str, arguments: dict[str, Any], timeout: float = 30):
                self.calls.append((name, arguments, timeout))
                if name == "mac_find":
                    return self.find_result, None
                if name == "mac_ui_tree":
                    return self.focus_result, None
                raise AssertionError("probe attempted an unexpected tool")

        stub = StubMCP()
        stub.find_result = self.find_result
        stub.focus_result = self.focus_result

        field, reason = probe_focused_editor(stub, self.bundle_id)

        self.assertEqual(reason, "ready")
        self.assertIsNotNone(field)
        self.assertEqual([name for name, _arguments, _timeout in stub.calls],
                         ["mac_find", "mac_ui_tree"])
        find_args = stub.calls[0][1]
        self.assertEqual(find_args, {
            "app": self.bundle_id, "role": "AXTextArea", "text": FIXTURE_VALUE,
            "exact": True, "limit": 2,
        })
        self.assertEqual(stub.calls[1][1], {"app": self.bundle_id, "max_depth": 0})

    def test_incomplete_find_does_not_read_tree_or_claim_uniqueness(self) -> None:
        class StubMCP:
            def __init__(self, find_result: dict[str, Any]) -> None:
                self.find_result = find_result
                self.calls: list[str] = []

            def call(self, name: str, arguments: dict[str, Any], timeout: float = 30):
                self.calls.append(name)
                return self.find_result, None

        partial = dict(self.find_result, complete=False, stopped_by="element_limit")
        stub = StubMCP(partial)
        field, reason = probe_focused_editor(stub, self.bundle_id)

        self.assertIsNone(field)
        self.assertEqual(reason, "find_incomplete:element_limit")
        self.assertEqual(stub.calls, ["mac_find"])


@unittest.skipUnless(os.environ.get(RUN_ENV) == "1",
                     f"Live AX text-selection GUI is opt-in; set {RUN_ENV}=1")
class AXTextSelectionLiveAcceptance(unittest.TestCase):
    def test_background_selection_and_private_failures(self) -> None:
        if os.environ.get(IDLE_ENV) != "1":
            self.skipTest(f"Set {IDLE_ENV}=1 only after confirming nobody else is using the desktop")
        if not BUILD_ROOT.is_dir():
            self.skipTest("The project .build directory is missing")
        if not LSREGISTER.is_file():
            self.skipTest("Launch Services registration utility is unavailable")
        server = validate_server_path()

        suffix = uuid.uuid4().hex
        bundle_id = f"{FIXTURE_BUNDLE_ID_PREFIX}{suffix}"
        folder = Path(tempfile.mkdtemp(prefix=f"ax-text-selection-{suffix[:8]}-", dir=BUILD_ROOT))
        control_path = folder / "fixture-command.json"
        response_path = folder / "fixture-response.json"
        control_path.write_text("{}", encoding="utf-8")
        os.chmod(control_path, 0o600)
        response_path.write_text("{}", encoding="utf-8")
        os.chmod(response_path, 0o600)

        mcp: MCPStdio | None = None
        app: Path | None = None
        registration_attempted = False
        launch_may_have_started = False
        fixture_pid: int | None = None
        remove_folder = True
        try:
            mcp = MCPStdio(server)
            mcp.request("initialize", {
                "protocolVersion": "2025-11-25", "capabilities": {},
                "clientInfo": {"name": "ax-text-selection-gui-acceptance", "version": "1"},
            })
            mcp.notify("notifications/initialized")
            approve_before_launch(mcp, bundle_id)
            wait_until_left_alone(mcp)

            baseline = require_success(mcp, "mac_status", {})
            if desktop_session_missing(baseline):
                self.skipTest(NO_DESKTOP_SESSION)
            if baseline.get("screen_locked") is not False:
                self.skipTest("The desktop lock state must be known and unlocked")
            if baseline.get("curtain_state") != "off":
                self.skipTest("Screen Curtain must be confirmed off")
            if baseline.get("accessibility") is not True:
                self.skipTest("Accessibility permission is required for the live AX test")
            if baseline.get("display_available") is not True:
                self.skipTest("A live display must be available for the background fixture window")
            original_bundle = baseline.get("frontmost_bundle_id")
            original_name = baseline.get("frontmost_app")
            original_cursor = sample_cursor(baseline)
            if not isinstance(original_bundle, str) or not original_bundle \
                    or not isinstance(original_name, str) or not original_name.strip():
                self.skipTest("The real foreground app could not be identified")
            if original_bundle in PROTECTED_BUNDLE_IDS:
                self.skipTest("A protected authentication app or System Settings is in front")
            if original_cursor is None:
                self.skipTest("The physical pointer position could not be read safely")

            original_app_records = find_app(require_success(mcp, "mac_list_apps", {}), original_bundle)
            active_originals = [item for item in original_app_records if item.get("active") is True]
            if len(active_originals) != 1 or not isinstance(active_originals[0].get("pid"), int):
                self.skipTest("The original foreground process could not be identified uniquely")
            original_pid = active_originals[0]["pid"]

            time.sleep(0.5)
            second_baseline = require_success(mcp, "mac_status", {})
            if (second_baseline.get("frontmost_bundle_id") != original_bundle
                    or second_baseline.get("frontmost_app") != original_name
                    or sample_cursor(second_baseline) != original_cursor):
                self.skipTest("The foreground or pointer changed during the preflight sample")
            second_active = [item for item in find_app(require_success(mcp, "mac_list_apps", {}), original_bundle)
                             if item.get("active") is True]
            if len(second_active) != 1 or second_active[0].get("pid") != original_pid:
                self.skipTest("The original foreground process changed during the preflight sample")

            if find_app(require_success(mcp, "mac_list_apps", {}), bundle_id):
                self.fail("The UUID-scoped fixture bundle ID was already running")
            app, _executable = build_fixture(folder, bundle_id, control_path, response_path)
            registration_attempted = True
            subprocess.run([str(LSREGISTER), "-f", str(app)], check=True,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

            def mark_launch_may_have_started() -> None:
                nonlocal launch_may_have_started
                launch_may_have_started = True

            launched, used_fallback = launch_fixture_with_app_not_found_fallback(
                mcp, app=app, bundle_id=bundle_id, original_bundle=original_bundle,
                original_name=original_name, baseline_cursor=original_cursor,
                on_launch_attempt=mark_launch_may_have_started,
            )
            if used_fallback:
                print(
                    "INFO: exact-path /usr/bin/open fallback was used; this run does not validate "
                    "mac_launch_app cold launch or reuse.", flush=True,
                )
            fixture_pid = launched["pid"]

            require_original_foreground(mcp, bundle_id=original_bundle, name=original_name,
                                       pid=original_pid, cursor=original_cursor,
                                       fixture_bundle_id=bundle_id, fixture_pid=fixture_pid)

            initial_snapshot = receive_snapshot(control_path, response_path, bundle_id, fixture_pid)
            if initial_snapshot.get("value") != FIXTURE_VALUE:
                self.skipTest("receiver_value_mismatch")
            if initial_snapshot.get("initial_responder_set_request_succeeded") is not True:
                self.skipTest("receiver_initial_responder_setup_failed")
            if initial_snapshot.get("first_responder") is not True:
                self.skipTest("receiver_first_responder_missing")

            field_ref: str | None = None
            last_focus_reason = "tree_unavailable"
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline:
                require_original_foreground(mcp, bundle_id=original_bundle, name=original_name,
                                            pid=original_pid, cursor=original_cursor,
                                            fixture_bundle_id=bundle_id, fixture_pid=fixture_pid)
                field, last_focus_reason = probe_focused_editor(mcp, bundle_id)
                if field is not None:
                    field_ref = field["ref"]
                    break
                time.sleep(0.25)
            if field_ref is None:
                self.skipTest(f"background_ax_focus_preflight:{last_focus_reason}; no focus action was attempted")

            require_original_foreground(mcp, bundle_id=original_bundle, name=original_name,
                                        pid=original_pid, cursor=original_cursor,
                                        fixture_bundle_id=bundle_id, fixture_pid=fixture_pid)

            target_ranges = matching_ranges(FIXTURE_VALUE, TARGET)
            if len(target_ranges) != 2:
                self.fail("The fixture text no longer has exactly two target occurrences")
            expected_ranges = [
                expected_utf16_range(FIXTURE_VALUE, TARGET, 1, "select"),
                expected_utf16_range(FIXTURE_VALUE, TARGET, 1, "before"),
                expected_utf16_range(FIXTURE_VALUE, TARGET, 1, "after"),
            ]
            prior_range: tuple[int, int] | None = None
            successful_actions = [
                {"placement": "select", "prefix": PREFIX, "suffix": SUFFIX},
                {"placement": "before", "prefix": PREFIX, "suffix": SUFFIX},
                {"placement": "after", "prefix": PREFIX, "suffix": SUFFIX},
            ]
            for arguments, expected_range in zip(successful_actions, expected_ranges):
                field, focus_reason = probe_focused_editor(mcp, bundle_id)
                if field is None:
                    self.fail(f"background_ax_guard_changed_before_selection:{focus_reason}")
                ref = field["ref"]
                before = receive_snapshot(control_path, response_path, bundle_id, fixture_pid)
                if before.get("value") != FIXTURE_VALUE or before.get("first_responder") is not True:
                    self.fail("The independent receiver found a changed value or lost first responder")
                require_original_foreground(mcp, bundle_id=original_bundle, name=original_name,
                                            pid=original_pid, cursor=original_cursor,
                                            fixture_bundle_id=bundle_id, fixture_pid=fixture_pid)

                request = {
                    "app": bundle_id, "ref": ref, "expected_full_text": FIXTURE_VALUE,
                    "target": TARGET, **arguments,
                }
                selected, error = mcp.call("mac_ax_select_text", request, timeout=15)
                if error is not None:
                    detail = str(error.get("message", ""))
                    if FIXTURE_VALUE in detail or TARGET in detail:
                        detail = "the tool error contained fixture text"
                    self.fail(f"mac_ax_select_text failed: {error.get('code')}: {detail}")
                if selected.get("delivered") is not True or selected.get("verified") is not True:
                    self.fail("mac_ax_select_text did not independently verify its AX range readback")
                reported_range = selected.get("range_utf16")
                if not isinstance(reported_range, dict) \
                        or type(reported_range.get("location")) is not int \
                        or type(reported_range.get("length")) is not int \
                        or (reported_range.get("location"), reported_range.get("length")) != expected_range:
                    self.fail("mac_ax_select_text returned an unexpected UTF-16 range")
                after = receive_snapshot(control_path, response_path, bundle_id, fixture_pid)
                self.assertTrue(after.get("value") == FIXTURE_VALUE,
                                "The independent receiver observed an editor value change")
                actual_range = after.get("selected_range", {})
                self.assertEqual((actual_range.get("location"), actual_range.get("length")), expected_range,
                                 "The independent receiver observed an unexpected selectedRange")
                self.assertIs(after.get("first_responder"), True)
                try:
                    require_original_foreground(mcp, bundle_id=original_bundle, name=original_name,
                                                pid=original_pid, cursor=original_cursor,
                                                fixture_bundle_id=bundle_id, fixture_pid=fixture_pid)
                except unittest.SkipTest as error:
                    self.fail(f"An AX selection changed the protected foreground/pointer state: {error}")
                prior_range = expected_range

            for rejection in (
                {"expected_full_text": FIXTURE_VALUE + " stale", "target": TARGET,
                 "prefix": PREFIX, "suffix": SUFFIX, "expected_code": "STALE_REF"},
                {"expected_full_text": FIXTURE_VALUE, "target": TARGET,
                 "expected_code": "INVALID_ARGS"},
            ):
                field, focus_reason = probe_focused_editor(mcp, bundle_id)
                if field is None:
                    self.fail(f"background_ax_guard_changed_before_rejection:{focus_reason}")
                before = receive_snapshot(control_path, response_path, bundle_id, fixture_pid)
                if before.get("value") != FIXTURE_VALUE or before.get("first_responder") is not True:
                    self.fail("The independent receiver found a changed value or lost first responder")
                previous_range = before.get("selected_range", {})
                previous = (previous_range.get("location"), previous_range.get("length"))
                if previous != prior_range:
                    self.fail("The receiver's range changed before a rejection check")
                require_original_foreground(mcp, bundle_id=original_bundle, name=original_name,
                                            pid=original_pid, cursor=original_cursor,
                                            fixture_bundle_id=bundle_id, fixture_pid=fixture_pid)
                request = {
                    "app": bundle_id, "ref": field["ref"],
                    "expected_full_text": rejection["expected_full_text"],
                    "target": rejection["target"],
                }
                if "prefix" in rejection:
                    request["prefix"] = rejection["prefix"]
                    request["suffix"] = rejection["suffix"]
                _result, error = mcp.call("mac_ax_select_text", request, timeout=15)
                if error is None:
                    self.fail("mac_ax_select_text accepted a stale or ambiguous selection request")
                self.assertEqual(error.get("code"), rejection["expected_code"])
                self.assertIs(error.get("delivered"), False)
                if rejection["expected_code"] == "INVALID_ARGS":
                    self.assertTrue("multiple matching occurrences" in error.get("message", ""),
                                    "The ambiguous target was rejected for an unexpected reason")
                else:
                    self.assertTrue("expected_full_text no longer matches" in error.get("message", ""),
                                    "The stale expected text was rejected for an unexpected reason")
                rendered_error = json.dumps(error, ensure_ascii=False)
                self.assertTrue(FIXTURE_VALUE not in rendered_error and TARGET not in rendered_error,
                                "A rejected request reflected fixture text in its error")
                after = receive_snapshot(control_path, response_path, bundle_id, fixture_pid)
                self.assertTrue(after.get("value") == FIXTURE_VALUE,
                                "A rejected request changed the editor value")
                current_range = after.get("selected_range", {})
                self.assertEqual((current_range.get("location"), current_range.get("length")), prior_range,
                                 "A rejected request changed selectedRange")
                self.assertIs(after.get("first_responder"), True)
                try:
                    require_original_foreground(mcp, bundle_id=original_bundle, name=original_name,
                                                pid=original_pid, cursor=original_cursor,
                                                fixture_bundle_id=bundle_id, fixture_pid=fixture_pid)
                except unittest.SkipTest as error:
                    self.fail(f"A rejected request changed the protected foreground/pointer state: {error}")

            self.assertTrue(set(mcp.tool_calls) <= ALLOWED_TOOL_CALLS,
                            "The live test attempted a tool outside its background-only allowlist")

        finally:
            if mcp is not None and launch_may_have_started and fixture_pid is None:
                try:
                    matches = find_app(require_success(mcp, "mac_list_apps", {}), bundle_id)
                    if len(matches) == 1 and type(matches[0].get("pid")) is int:
                        fixture_pid = matches[0]["pid"]
                except (AssertionError, TimeoutError, RuntimeError):
                    pass

            stopped = not launch_may_have_started
            if fixture_pid is not None and not is_process_alive(fixture_pid):
                stopped = True
            if fixture_pid is not None and mcp is not None and is_process_alive(fixture_pid):
                try:
                    write_command(control_path, "stop")
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline and is_process_alive(fixture_pid):
                        time.sleep(0.1)
                    stopped = not is_process_alive(fixture_pid)
                except OSError:
                    stopped = False

            if stopped:
                if registration_attempted and app is not None:
                    try:
                        unregister = subprocess.run([str(LSREGISTER), "-u", str(app)],
                                                    stdin=subprocess.DEVNULL,
                                                    stdout=subprocess.DEVNULL,
                                                    stderr=subprocess.DEVNULL,
                                                    check=False)
                    except OSError:
                        remove_folder = False
                        print(f"CLEANUP: Launch Services unregister failed; retained {folder}", flush=True)
                    else:
                        if unregister.returncode != 0:
                            remove_folder = False
                            print(f"CLEANUP: Launch Services unregister failed; retained {folder}", flush=True)
                if remove_folder:
                    shutil.rmtree(folder, ignore_errors=True)
            else:
                remove_folder = False
                identity = f"PID {fixture_pid}" if fixture_pid is not None else "launch outcome"
                print(f"CLEANUP: fixture {identity} did not confirm exit; retained {folder}", flush=True)
            if mcp is not None:
                mcp.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
