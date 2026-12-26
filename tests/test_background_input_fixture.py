"""Offline focus-visual contract plus opt-in GUI regression for background input.

The no-GUI focus contract runs with:
  python3 -B tests/test_background_input_fixture.py --focus-visual-contract

Run the GUI regression only after confirming the desktop is unlocked, the foreground app is known, the cursor is
stable, and nobody is using the desktop. The harness rechecks foreground and cursor state around captures. Confirm
that preflight with:
  MACCONTROL_BACKGROUND_GUI_USER_IDLE=1 MACCONTROL_RUN_BACKGROUND_GUI=1 \
  MAC_CONTROL_SERVER=/path/to/fresh-server \
    python3 -B tests/test_background_input_fixture.py

For only the short SkyLight event-receipt case, also set MACCONTROL_FIXTURE_SKYLIGHT_ONLY=1.
For the AX-opaque `mac_computer_use` acceptance, set MACCONTROL_FIXTURE_COMPUTER_USE_ONLY=1.
To visually present one controlled focus-line scenario, also set
MACCONTROL_FIXTURE_FOCUS_VISUAL_SCENARIO to focused_blinking, unfocused_static, or unfocused_blinking.

The fixture is an isolated, uniquely named app in a private temporary .build directory. All input calls name that
bundle and use background mode; screenshot bytes stay in MCP memory and go only to the in-memory pixel verifier.
The custom responder writes a small event receipt into that temporary directory, which is removed at exit.
The default fixture uses a standard key-capable NSWindow. Set MACCONTROL_FIXTURE_WINDOW_MODE=panel to select the
legacy non-activating NSPanel mode for comparison; the end-to-end acceptance still requires real text and Enter receipt.
"""

import base64
import binascii
import ast
import json
import math
import os
import plistlib
import selectors
import subprocess
import sys
import threading
import tempfile
import time
import uuid
from pathlib import Path

from protocol_environment import (
    NO_DESKTOP_SESSION, approve_before_launch, desktop_session_missing, waits_for_approval, wait_until_left_alone,
)


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
FIXTURE_SOURCE = ROOT / "tests" / "BackgroundInputFixture.swift"
LSREGISTER = Path("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
FIXTURE_BUNDLE_NAME = "BackgroundInputFixture.app"
FIXTURE_BUNDLE_ID_PREFIX = "tw.com.eaman.MacControlTest.backgroundfixture."


class MCPStdio:
    def __init__(self, executable):
        self.process = subprocess.Popen(
            [str(executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1,
        )
        self.next_id = 0
        self.tool_calls = []
        self.tool_requests = []
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    @waits_for_approval
    def request(self, method, params=None, timeout=40):
        if method == "tools/call" and isinstance(params, dict):
            name = params.get("name")
            if isinstance(name, str):
                self.tool_calls.append(name)
                arguments = params.get("arguments")
                self.tool_requests.append((name, arguments.copy() if isinstance(arguments, dict) else {}))
        self.next_id += 1
        request_id = self.next_id
        message = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        self.process.stdin.write(json.dumps(message, ensure_ascii=False) + "\n")
        self.process.stdin.flush()
        ready = self.selector.select(timeout)
        if not ready:
            raise TimeoutError(f"MCP request timed out: {method}")
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError(f"MCP server exited during {method} (status {self.process.poll()})")
        reply = json.loads(line)
        if reply.get("id") != request_id:
            raise AssertionError(f"Unexpected MCP response id for {method}")
        if "error" in reply:
            raise AssertionError(f"MCP protocol error during {method}: {reply['error']}")
        return reply.get("result", {})

    def notify(self, method, params=None):
        message = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()

    def call(self, name, arguments, timeout=60):
        result = self.request("tools/call", {"name": name, "arguments": arguments}, timeout)
        if result.get("isError"):
            text = result.get("content", [{}])[0].get("text", "")
            try:
                error = json.loads(text).get("error", {})
            except json.JSONDecodeError:
                error = {"message": text}
            return None, error
        structured = result.get("structuredContent")
        if not isinstance(structured, dict):
            raise AssertionError(f"{name} returned no structuredContent")
        return structured, None

    def close(self):
        try:
            self.process.stdin.close()
            self.process.wait(timeout=8)
        except (OSError, subprocess.TimeoutExpired):
            self.process.kill()
            self.process.wait(timeout=5)
        self.selector.close()
        self.process.stdout.close()


def build_fixture(folder, bundle_id, suffix, *, ax_opaque=False, enter_visual_delay_ms=0,
                  focus_visual_scenario=None):
    window_mode = os.environ.get("MACCONTROL_FIXTURE_WINDOW_MODE", "window").strip().lower()
    if window_mode not in {"window", "panel"}:
        raise SystemExit("MACCONTROL_FIXTURE_WINDOW_MODE must be 'window' or 'panel'")
    if isinstance(enter_visual_delay_ms, bool) or not isinstance(enter_visual_delay_ms, int) \
            or not 0 <= enter_visual_delay_ms <= 60_000:
        raise ValueError("enter_visual_delay_ms must be an integer from 0 through 60000")
    if focus_visual_scenario is not None \
            and focus_visual_scenario not in {"focused_blinking", "unfocused_static", "unfocused_blinking"}:
        raise ValueError("focus_visual_scenario must name a supported focus-line scenario")
    app = folder / "BackgroundInputFixture.app"
    executable_dir = app / "Contents" / "MacOS"
    executable_dir.mkdir(parents=True)
    executable = executable_dir / "BackgroundInputFixture"
    cache = folder / "module-cache"
    cache.mkdir()
    developer_dir = os.environ.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-module-cache-path", str(cache), "-parse-as-library",
         "-framework", "AppKit", str(FIXTURE_SOURCE), "-o", str(executable)],
        cwd=ROOT, env={**os.environ, "DEVELOPER_DIR": developer_dir}, check=True,
    )
    info = {
        "CFBundleExecutable": executable.name,
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": f"Codex Background Input Fixture {suffix}",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "MACCONTROLFixtureWindowMode": window_mode,
        "MACCONTROLFixtureAXOpaque": ax_opaque,
        "MACCONTROLFixtureEnterVisualDelayMilliseconds": enter_visual_delay_ms,
        "NSHighResolutionCapable": True,
    }
    if focus_visual_scenario is not None:
        info["MACCONTROLFixtureFocusVisualScenario"] = focus_visual_scenario
    with (app / "Contents" / "Info.plist").open("wb") as stream:
        plistlib.dump(info, stream)
    return app, executable


def require_success(mcp, tool, arguments, timeout=60):
    result, error = mcp.call(tool, arguments, timeout)
    if error is not None:
        raise AssertionError(f"{tool} failed: {error.get('code')}: {error.get('message')}")
    return result


def find_ref(mcp, bundle_id, label, role):
    result = require_success(mcp, "mac_find", {"text": label, "exact": True, "app": bundle_id})
    candidates = [node for node in result.get("matches", [])
                  if node.get("ref") and node.get("role") == role]
    if len(candidates) != 1:
        raise AssertionError(f"Expected one {role} ref for fixture label {label!r}; saw {len(candidates)}")
    return candidates[0]["ref"]


def current_fixture_window_ref(mcp, bundle_id, title):
    result = require_success(mcp, "mac_find", {
        "app": bundle_id, "role": "AXWindow", "text": title, "exact": True, "limit": 2,
    }, timeout=20)
    matches = [node for node in result.get("matches", [])
               if node.get("role") == "AXWindow" and node.get("title") == title
               and isinstance(node.get("ref"), str)]
    if len(matches) != 1 or result.get("complete") is not True \
            or result.get("stopped_by") not in (None, ""):
        raise AssertionError(f"Expected one current AXWindow ref for fixture title {title!r}; "
                             f"matches={len(matches)}, complete={result.get('complete')!r}")
    return matches[0]["ref"]


def find_fixture_ax_window_ref(mcp, bundle_id, title):
    result, error = mcp.call("mac_find", {
        "app": bundle_id, "role": "AXWindow", "text": title, "exact": True, "limit": 2,
    }, timeout=20)
    if error is not None:
        return None, 0, False
    matches = [node for node in result.get("matches", [])
               if node.get("role") == "AXWindow" and node.get("title") == title
               and isinstance(node.get("ref"), str)]
    if len(matches) != 1 or result.get("complete") is not True \
            or result.get("stopped_by") not in (None, ""):
        return None, len(matches), result.get("complete") is True
    try:
        isolated = require_success(mcp, "mac_ui_tree", {
            "app": bundle_id, "root": matches[0]["ref"], "max_depth": 0,
        })
    except AssertionError:
        return None, len(matches), True
    root = isolated.get("tree")
    if not isinstance(root, dict) or root.get("role") != "AXWindow" \
            or root.get("title") != title or root.get("ref") != matches[0]["ref"]:
        return None, len(matches), True
    return {"ref": root["ref"], "title": title}, len(matches), True


def window_tree(mcp, bundle_id, window_ref):
    current_ref = window_ref() if callable(window_ref) else window_ref
    return require_success(mcp, "mac_ui_tree", {"app": bundle_id, "root": current_ref, "max_depth": 6})


def call_with_fresh_ref(mcp, tool, arguments, label, role, *, ref_key="ref", timeout=60):
    bundle_id = arguments.get("app")
    if not isinstance(bundle_id, str) or not bundle_id:
        raise ValueError(f"{tool} with a fresh {role} ref requires an app bundle ID")
    current_ref = find_ref(mcp, bundle_id, label, role)
    return mcp.call(tool, {**arguments, ref_key: current_ref}, timeout)


def require_success_with_fresh_ref(mcp, tool, arguments, label, role, *, ref_key="ref", timeout=60):
    result, error = call_with_fresh_ref(
        mcp, tool, arguments, label, role, ref_key=ref_key, timeout=timeout)
    if error is not None:
        raise AssertionError(f"{tool} failed: {error.get('code')}: {error.get('message')}")
    return result


def focused_element(mcp, bundle_id):
    # A rooted mac_ui_tree response intentionally omits the app-wide focused element.
    result = require_success(mcp, "mac_ui_tree", {"app": bundle_id, "max_depth": 6})
    return result.get("focused")


def find_tree_value(node, label):
    if not isinstance(node, dict):
        return None
    if label in (node.get("title"), node.get("description")):
        return node.get("value")
    for child in node.get("children", []):
        result = find_tree_value(child, label)
        if result is not None:
            return result
    return None


def wait_for_fixture_ax_value(mcp, bundle_id, window_ref, label, accepted_values,
                              *, timeout=3.0, poll_interval=0.05):
    """Poll fresh AX snapshots for an app state change after asynchronous window input."""
    if timeout <= 0 or poll_interval < 0:
        raise ValueError("AX readback timeout must be positive and poll interval cannot be negative")
    accepted = {str(value).lower() for value in accepted_values}
    if not accepted:
        raise ValueError("AX readback needs at least one accepted value")

    deadline = time.monotonic() + timeout
    latest_value = None
    while True:
        tree = window_tree(mcp, bundle_id, window_ref)
        latest_value = find_tree_value(tree.get("tree"), label)
        if latest_value is not None and str(latest_value).lower() in accepted:
            return latest_value
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(poll_interval, remaining))
    raise AssertionError(f"AX value for fixture control {label!r} did not settle to {sorted(accepted)!r}; "
                         f"last value was {latest_value!r}")


def click_fixture_checkbox_from_screenshot(mcp, bundle_id, point, screenshot_id):
    result = require_success(mcp, "mac_mouse", {
        "action": "click", **point, "app": bundle_id, "background": True,
        "screenshot_id": screenshot_id,
    })
    if result.get("method") != "mouse" or result.get("event_posted") is not True \
            or result.get("verified") is not False:
        raise AssertionError("Native checkbox auto mode did not report its screenshot-authorized mouse fallback")
    return result


def has_label(node, label):
    return isinstance(node, dict) and label in (node.get("title"), node.get("description"))


def assert_front_unchanged(mcp, original_bundle, original_name, fixture_bundle):
    status = require_success(mcp, "mac_status", {})
    current_bundle = status.get("frontmost_bundle_id")
    if current_bundle == fixture_bundle:
        raise AssertionError("The fixture app became frontmost during a background operation")
    if current_bundle != original_bundle or status.get("frontmost_app") != original_name:
        raise AssertionError("The foreground changed to another or unknown app; the runner is stopping without changing it")


def assert_reported_foreground_unchanged(result, label):
    before = result.get("foreground_app_before")
    after = result.get("foreground_app_after")
    if isinstance(before, str) and before and isinstance(after, str) and after:
        if before != after or result.get("foreground_changed") is not False:
            raise AssertionError(f"{label} reported a changed foreground app")


def assert_background_operation_invariants(mcp, result, *, original_bundle, original_name,
                                           fixture_bundle, cursor_before, cursor_after, label):
    if cursor_before is None or cursor_after != cursor_before:
        raise AssertionError(f"{label} changed or failed to confirm the physical pointer position")
    if result.get("foreground_app_before") != original_name \
            or result.get("foreground_app_after") != original_name \
            or result.get("foreground_changed") is not False:
        raise AssertionError(f"{label} did not report the original foreground app unchanged")
    assert_front_unchanged(mcp, original_bundle, original_name, fixture_bundle)


def target_point_to_window_local(point, target, receipt):
    target_rect = receipt.get("expected_target_rect_window")
    if not isinstance(target_rect, dict) or any(
            not is_finite_number(target_rect.get(key)) for key in ("x", "y", "width", "height")) \
            or target_rect["width"] <= 0 or target_rect["height"] <= 0:
        raise AssertionError("The fixture receipt omitted its target window-local rectangle")
    relative_x = (point["x"] - target["x"]) / target["width"] + 0.5
    relative_y = (point["y"] - target["y"]) / target["height"] + 0.5
    if not 0 <= relative_x <= 1 or not 0 <= relative_y <= 1:
        raise AssertionError("A screenshot-anchored gesture point was outside the detected target")
    return (target_rect["x"] + relative_x * target_rect["width"],
            target_rect["y"] + (1 - relative_y) * target_rect["height"])


def fixture_target_point(target, relative_x, relative_y, *, image_width, image_height):
    point = {
        "x": int(round(target["x"] + (relative_x - 0.5) * target["width"])),
        "y": int(round(target["y"] + (relative_y - 0.5) * target["height"])),
    }
    if not 0 <= point["x"] < image_width or not 0 <= point["y"] < image_height:
        raise AssertionError("A relative fixture target point fell outside the exact screenshot")
    return point


def assert_receiver_point(event, expected, *, window_number, label, tolerance=2.0):
    if not isinstance(event, dict) or event.get("window_number") != window_number:
        raise AssertionError(f"The {label} receipt did not name the screenshot-selected AppKit window")
    actual_x, actual_y = event.get("window_local_x"), event.get("window_local_y")
    if not is_finite_number(actual_x) or not is_finite_number(actual_y) \
            or abs(actual_x - expected[0]) > tolerance or abs(actual_y - expected[1]) > tolerance:
        raise AssertionError(f"The AppKit receiver got the wrong {label} point: {event!r}")


def receiver_event_matches_point(event, expected, *, tolerance=2.0):
    if not isinstance(event, dict):
        return False
    actual_x, actual_y = event.get("window_local_x"), event.get("window_local_y")
    return is_finite_number(actual_x) and is_finite_number(actual_y) \
        and abs(actual_x - expected[0]) <= tolerance and abs(actual_y - expected[1]) <= tolerance


def assert_receiver_drag_receipt(receipt, *, previous_event_count, target, start, waypoints, end,
                                 window_number):
    events = receipt.get("receiver_mouse_gesture_events")
    if not isinstance(events, list) or len(events) <= previous_event_count:
        raise AssertionError("The AppKit drag responder returned no ordered gesture receipt")
    gesture = events[previous_event_count:]
    if any(not isinstance(event, dict) for event in gesture) \
            or len(gesture) < len(waypoints) + 2 or gesture[0].get("type") != "leftMouseDown" \
            or gesture[-1].get("type") != "leftMouseUp" \
            or any(event.get("type") != "leftMouseDragged" for event in gesture[1:-1]):
        raise AssertionError("The AppKit drag receipt did not contain one ordered down/drag/up gesture")
    uptimes = [event.get("receiver_uptime_seconds") for event in gesture]
    if any(not is_finite_number(value) for value in uptimes) \
            or any(right < left for left, right in zip(uptimes, uptimes[1:])):
        raise AssertionError("The AppKit gesture receipt did not preserve monotonic receiver order")

    start_local = target_point_to_window_local(start, target, receipt)
    end_local = target_point_to_window_local(end, target, receipt)
    assert_receiver_point(gesture[0], start_local, window_number=window_number, label="drag start")
    assert_receiver_point(gesture[-1], end_local, window_number=window_number, label="drag end")

    next_index = 1
    for waypoint_index, waypoint in enumerate(waypoints, start=1):
        expected_local = target_point_to_window_local(waypoint, target, receipt)
        match_index = next((index for index in range(next_index, len(gesture) - 1)
                            if receiver_event_matches_point(gesture[index], expected_local)), None)
        if match_index is None:
            raise AssertionError(f"The AppKit receiver did not report drag waypoint {waypoint_index} in order")
        assert_receiver_point(gesture[match_index], expected_local, window_number=window_number,
                              label=f"drag waypoint {waypoint_index}")
        next_index = match_index + 1
    if any(event.get("window_number") != window_number for event in gesture):
        raise AssertionError("The AppKit drag points crossed into another native window")
    return gesture


def assert_recent_hold_duration(receipt, field, previous_count, *, label, key_code=None,
                                minimum_seconds=0.15, maximum_seconds=0.8):
    durations = receipt.get(field)
    if not isinstance(durations, list) or len(durations) != previous_count + 1:
        raise AssertionError(f"The receiver did not report exactly one new {label} down/up duration")
    latest = durations[-1]
    if key_code is None:
        duration = latest
    else:
        if not isinstance(latest, dict) or latest.get("key_code") != key_code:
            raise AssertionError(f"The receiver did not pair the held {label} key by key code")
        duration = latest.get("duration_seconds")
    if not is_finite_number(duration) or not minimum_seconds <= duration <= maximum_seconds:
        raise AssertionError(f"The received {label} down/up duration was outside the held interval: {duration!r}")
    return duration


def assert_web_accessibility_compatibility(mcp, bundle_id, original_bundle, original_name):
    arguments = {"app": bundle_id, "max_depth": 1}
    ordinary = require_success(mcp, "mac_ui_tree", arguments)
    if not isinstance(ordinary.get("tree"), dict) or not isinstance(ordinary["tree"].get("role"), str) \
            or "web_accessibility" in ordinary:
        raise AssertionError("Default mac_ui_tree did not return its ordinary tree without an opt-in report")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

    opted_in = require_success(mcp, "mac_prepare_web_accessibility", arguments)
    report = opted_in.get("web_accessibility")
    if not isinstance(opted_in.get("tree"), dict) or not isinstance(opted_in["tree"].get("role"), str) \
            or not isinstance(report, dict):
        raise AssertionError("Opt-in mac_ui_tree did not return both a tree and its web accessibility report")
    if report.get("status") != "complete":
        raise AssertionError(f"Opt-in web accessibility report did not complete: {report.get('status')!r}")

    flag_statuses = {"already_enabled", "accepted", "unsupported", "failed", "timed_out",
                     "permission_denied", "not_attempted"}
    flag_readbacks = {"enabled", "disabled", "unknown"}
    flag_summaries = []
    for name in ("AXManualAccessibility", "AXEnhancedUserInterface"):
        flag = report.get(name)
        if not isinstance(flag, dict) or flag.get("status") not in flag_statuses \
                or flag.get("readback") not in flag_readbacks:
            raise AssertionError(f"Opt-in report returned invalid {name} status or readback: {flag!r}")
        if flag["status"] == "already_enabled" and flag["readback"] != "enabled":
            raise AssertionError(f"Opt-in report marked {name} already enabled without enabled readback: {flag!r}")
        flag_summaries.append(f"{name}={flag['status']}/{flag['readback']}")

    role = report.get("AXRole")
    if not isinstance(role, dict) or role.get("status") != "read" \
            or not isinstance(role.get("value"), str) or not role["value"]:
        raise AssertionError(f"Opt-in report did not read a nonempty application AXRole: {role!r}")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

    ordinary_after = require_success(mcp, "mac_ui_tree", arguments)
    if not isinstance(ordinary_after.get("tree"), dict) \
            or not isinstance(ordinary_after["tree"].get("role"), str) \
            or "web_accessibility" in ordinary_after:
        raise AssertionError("Default mac_ui_tree was unavailable after the opt-in read")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    return ", ".join(flag_summaries)


def cursor_sample(mcp):
    status = require_success(mcp, "mac_status", {})
    point = status.get("cursor_display")
    if not isinstance(point, dict) or not is_finite_number(point.get("x")) \
            or not is_finite_number(point.get("y")):
        return None
    return point["x"], point["y"]


def _validated_fixture_bundle_path(app, bundle_id):
    """Return the exact runner-created UUID fixture bundle path or refuse fallback launch."""
    suffix = bundle_id.removeprefix(FIXTURE_BUNDLE_ID_PREFIX) \
        if isinstance(bundle_id, str) and bundle_id.startswith(FIXTURE_BUNDLE_ID_PREFIX) else ""
    if len(suffix) != 32 or any(character not in "0123456789abcdef" for character in suffix):
        raise AssertionError("Refusing exact-path launch for a non-UUID fixture bundle ID")
    try:
        supplied = Path(app).absolute()
        raw_build_root = BUILD_ROOT.absolute()
        resolved = supplied.resolve(strict=True)
        build_root = BUILD_ROOT.resolve(strict=True)
    except (OSError, RuntimeError, ValueError) as error:
        raise AssertionError("The exact temporary fixture bundle path could not be verified") from error
    if supplied.name != FIXTURE_BUNDLE_NAME or supplied.parent.parent != raw_build_root \
            or not supplied.parent.name.startswith("background-input-fixture-") \
            or supplied.is_symlink() or supplied.parent.is_symlink() \
            or resolved != build_root / supplied.parent.name / FIXTURE_BUNDLE_NAME:
        raise AssertionError("Refusing exact-path launch outside this runner's UUID-scoped temporary fixture")
    try:
        with (resolved / "Contents" / "Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise AssertionError("The temporary fixture bundle identity could not be verified") from error
    if not isinstance(info, dict) or info.get("CFBundleIdentifier") != bundle_id \
            or info.get("CFBundleExecutable") != "BackgroundInputFixture":
        raise AssertionError("The exact temporary bundle does not contain the expected fixture identity")
    return supplied


def _fixture_app_records(mcp, bundle_id):
    result = require_success(mcp, "mac_list_apps", {})
    apps = result.get("apps")
    if not isinstance(apps, list):
        raise AssertionError("mac_list_apps did not return an app list while checking the fixture launch")
    return [item for item in apps if isinstance(item, dict) and item.get("bundle_id") == bundle_id]


def launch_fixture_with_app_not_found_fallback(
    mcp, *, app, bundle_id, original_bundle, original_name, baseline_cursor,
):
    """Use mac_launch_app normally, or safely open only this UUID fixture after APP_NOT_FOUND."""
    launched, error = mcp.call(
        "mac_launch_app", {"bundle_id": bundle_id, "background": True}, timeout=60
    )
    if error is None:
        if not isinstance(launched, dict) or launched.get("bundle_id") != bundle_id \
                or launched.get("active") is not False:
            raise AssertionError("Cold background launch did not confirm the fixture while preserving focus")
        process_id = launched.get("pid")
        if not isinstance(process_id, int) or isinstance(process_id, bool) or process_id <= 1:
            raise AssertionError("Cold background launch returned no valid fixture PID")
        return process_id, False

    if not isinstance(error, dict) or error.get("code") != "APP_NOT_FOUND" \
            or error.get("delivered") is not False:
        code = error.get("code") if isinstance(error, dict) else "unknown"
        delivered = error.get("delivered") if isinstance(error, dict) else "unknown"
        message = error.get("message") if isinstance(error, dict) else "missing structured error"
        raise AssertionError(
            f"mac_launch_app fallback requires confirmed undelivered APP_NOT_FOUND; got {code}, delivered={delivered}: {message}"
        )

    fixture_app = _validated_fixture_bundle_path(app, bundle_id)
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    if baseline_cursor is None or cursor_sample(mcp) != baseline_cursor:
        raise AssertionError("The cursor changed or could not be confirmed after APP_NOT_FOUND; refusing fallback launch")
    if _fixture_app_records(mcp, bundle_id):
        raise AssertionError("The fixture appeared after APP_NOT_FOUND; refusing to launch a second instance")

    try:
        launch = subprocess.run(
            ["/usr/bin/open", "-g", "-n", str(fixture_app)],
            cwd=fixture_app.parent,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
            timeout=15,
        )
    except subprocess.TimeoutExpired as error:
        raise AssertionError("Exact-path fallback launch timed out; refusing further fixture dispatch") from error
    if launch.returncode != 0:
        raise AssertionError(f"Exact-path background fixture launch failed with exit status {launch.returncode}")

    deadline = time.monotonic() + 15
    while True:
        records = _fixture_app_records(mcp, bundle_id)
        if len(records) > 1:
            raise AssertionError("More than one app process matched the UUID fixture bundle after fallback launch")
        if records:
            process_id = records[0].get("pid")
            if not isinstance(process_id, int) or isinstance(process_id, bool) or process_id <= 1 \
                    or records[0].get("active") is not False:
                raise AssertionError("Exact-path fallback did not confirm one valid, inactive fixture PID")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            if cursor_sample(mcp) != baseline_cursor:
                raise AssertionError("The cursor changed or could not be confirmed after fallback launch")
            return process_id, True
        assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
        if cursor_sample(mcp) != baseline_cursor:
            raise AssertionError("The cursor changed or could not be confirmed while waiting for fallback launch")
        if time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    raise AssertionError("The exact-path fallback did not expose one matching fixture PID within 15 seconds")


def cursor_motion_report(before, after):
    if before is None or after is None:
        return "unavailable"
    if before == after:
        return "unchanged"
    # A human can move the pointer during this opt-in desktop fixture. Treat a changed sample as
    # inconclusive instead of failing; no coordinates are printed or used by the test.
    return "changed during sample (not treated as a fixture failure)"


def progress(step):
    print(f"PROGRESS: {step}", flush=True)


def is_positive_finite_number(value):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value) and value > 0)


def is_finite_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def capture_fixture_window(mcp, bundle_id, window_ref, *, redactions=None, ocr=False,
                           number_ocr_candidates=False, full_resolution=False, capture_method="auto",
                           tool_name="mac_screenshot_markup"):
    current_ref = window_ref() if callable(window_ref) else window_ref
    arguments = {"app": bundle_id, "background": True, "window": current_ref}
    if capture_method != "auto":
        arguments["capture_method"] = capture_method
    if tool_name == "mac_screenshot_markup":
        arguments.update({"full_resolution": full_resolution, "ocr": ocr})
        if number_ocr_candidates:
            if not ocr:
                raise ValueError("Numbered OCR candidates require ocr=True")
            arguments.update({"include_ocr_candidates": True, "number_ocr_candidates": True})
        if redactions is not None:
            arguments["redactions"] = redactions
    elif tool_name == "mac_screenshot":
        if ocr or number_ocr_candidates or redactions is not None:
            raise ValueError("mac_screenshot does not support OCR or redactions")
        arguments["full_resolution"] = full_resolution
    else:
        raise ValueError(f"Unsupported screenshot tool: {tool_name}")
    response = mcp.request("tools/call", {"name": tool_name, "arguments": arguments}, timeout=60)
    if response.get("isError"):
        text = response.get("content", [{}])[0].get("text", "")
        raise AssertionError(f"Background fixture screenshot failed: {text[:500]}")
    blocks = response.get("content", [])
    images = [block for block in blocks if isinstance(block, dict) and block.get("type") == "image"]
    expected_mime = "image/png" if tool_name == "mac_screenshot_markup" else "image/jpeg"
    if len(images) != 1 or images[0].get("mimeType") != expected_mime \
            or not isinstance(images[0].get("data"), str):
        raise AssertionError(f"Background fixture screenshot did not return exactly one {expected_mime} image block")
    try:
        image_bytes = base64.b64decode(images[0]["data"], validate=True)
    except (binascii.Error, ValueError):
        raise AssertionError(f"Background fixture screenshot returned invalid base64 {expected_mime} data") from None
    if tool_name == "mac_screenshot_markup":
        if len(image_bytes) < 24 or image_bytes[:8] != b"\x89PNG\r\n\x1a\n" or image_bytes[12:16] != b"IHDR":
            raise AssertionError("Background fixture markup screenshot returned invalid PNG bytes")
    elif len(image_bytes) < 4 or image_bytes[:2] != b"\xff\xd8":
        raise AssertionError("Background fixture screenshot returned invalid JPEG bytes")
    metadata = response.get("structuredContent")
    if not isinstance(metadata, dict):
        raise AssertionError("Background fixture screenshot returned invalid metadata")
    if metadata.get("coordinate_space") != "window" or metadata.get("background") is not True \
            or metadata.get("window") != current_ref or metadata.get("full_resolution") is not full_resolution \
            or (tool_name == "mac_screenshot_markup" and metadata.get("ocr") is not ocr):
        raise AssertionError("Fixture screenshot lost its background-window coordinate contract")
    if capture_method == "skylight" and metadata.get("capture_method") != "skylight":
        raise AssertionError("Explicit SkyLight capture did not report capture_method=skylight")
    if capture_method == "auto" and metadata.get("capture_method") not in {"screen_capture_kit", "skylight"}:
        raise AssertionError("Automatic background window capture did not report its actual capture method")
    if tool_name == "mac_screenshot_markup" \
            and (metadata.get("width") != int.from_bytes(image_bytes[16:20], "big")
                 or metadata.get("height") != int.from_bytes(image_bytes[20:24], "big")):
        raise AssertionError("Fixture screenshot dimensions did not match its PNG image block")
    if not isinstance(metadata.get("screenshot_id"), str) or not metadata["screenshot_id"]:
        raise AssertionError("Fixture screenshot returned no input-bound screenshot_id")
    frame = metadata.get("window_frame")
    if not isinstance(frame, dict) or not is_positive_finite_number(frame.get("width")) \
            or not is_positive_finite_number(frame.get("height")):
        raise AssertionError("Fixture screenshot did not return valid window frame dimensions")
    return metadata, image_bytes


def assert_failed_screenshot_has_no_artifact(mcp, bundle_id, *, capture_method):
    response = mcp.request("tools/call", {
        "name": "mac_screenshot_markup",
        "arguments": {"app": bundle_id, "background": True, "window": "zzzzzz.1",
                      "capture_method": capture_method},
    }, timeout=60)
    if not response.get("isError"):
        raise AssertionError("A stale target window unexpectedly produced a screenshot")
    if any(isinstance(block, dict) and block.get("type") == "image"
           for block in response.get("content", [])):
        raise AssertionError("A failed background capture returned image bytes")
    structured = response.get("structuredContent")
    if isinstance(structured, dict) and (structured.get("screenshot_id") or "screenshot_id" in structured):
        raise AssertionError("A failed background capture returned a screenshot_id")


def inspect_fixture_target(executable, app, png, *, allow_missing=False):
    try:
        result = subprocess.run([str(executable), "--inspect-target"], cwd=app, input=png,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 check=False, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        raise AssertionError("Pixel-based custom target inspector could not run") from None
    if result.returncode != 0:
        if allow_missing and result.returncode == 1:
            return None
        raise AssertionError("Actual screenshot did not contain the fixture target's unique color")
    try:
        target = json.loads(result.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise AssertionError("Pixel-based custom target inspector returned invalid JSON") from None
    for key in ("x", "y", "width", "height"):
        if not is_positive_finite_number(target.get(key)):
            raise AssertionError("Pixel-based custom target inspector returned invalid geometry")
    for key in ("clicked", "text_visible", "enter_visible", "focus_line_visible"):
        if not isinstance(target.get(key), bool):
            raise AssertionError(f"Pixel-based custom target inspector returned no {key} state")
    return target


def screenshot_marker_diagnostic(executable, app, suffix, metadata, png):
    frame = metadata.get("window_frame")
    if not isinstance(frame, dict) or not is_positive_finite_number(frame.get("width")) \
            or not is_positive_finite_number(frame.get("height")) \
            or not isinstance(metadata.get("width"), int) or not isinstance(metadata.get("height"), int):
        return {"reason": "invalid_capture_dimensions", "image_byte_count": len(png)}, 2
    try:
        result = subprocess.run([str(executable), "--verify-marker", suffix,
                                 str(frame["width"]), str(frame["height"]),
                                 str(metadata["width"]), str(metadata["height"])],
                                cwd=app, input=png, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, check=False, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        raise AssertionError("Synthetic screenshot marker verifier could not run") from None
    try:
        report = json.loads(result.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        report = {"reason": "diagnostic_decode_failed"}
    return report, result.returncode


def verify_screenshot_marker(executable, app, suffix, metadata, png):
    report, returncode = screenshot_marker_diagnostic(executable, app, suffix, metadata, png)
    if returncode != 0 or report.get("valid") is not True:
        raise AssertionError(f"Synthetic pixel marker did not match the actual screenshot: {report!r}")
    return report


def frame_diagnostic(metadata, image, marker_report=None, target_report=None):
    def frame_size(value):
        if not isinstance(value, dict):
            return None
        return {key: value.get(key) for key in ("x", "y", "width", "height")}

    report = {
        "capture_method": metadata.get("capture_method"),
        "window_id": metadata.get("window_id"),
        "native_window_frame": frame_size(metadata.get("window_frame")),
        "presentation_frame": frame_size(metadata.get("presentation_frame")),
        "image_dimensions": {"width": metadata.get("width"), "height": metadata.get("height")},
        "image_byte_count": len(image),
    }
    if marker_report is not None:
        report["marker"] = marker_report
    if target_report is not None:
        report["pixel_target_detected"] = target_report is not None
        if target_report is not None:
            report["pixel_target_state"] = {
                key: target_report.get(key) for key in ("clicked", "text_visible", "enter_visible")
            }
    return report


def marker_summary(report):
    if not isinstance(report, dict):
        return None
    return {key: report.get(key) for key in (
        "valid", "expected_marker_squares", "detected_marker_squares", "reason")
    }


def save_synthetic_fixture_image(image, metadata, *, fixture_pid, bundle_id, suffix, label):
    if os.environ.get("MACCONTROL_FIXTURE_SAVE_SYNTHETIC_FAILURE_IMAGE") != "1":
        return None
    frame = metadata.get("window_frame")
    presentation = metadata.get("presentation_frame")
    safe_image = metadata.get("pid") == fixture_pid \
        and metadata.get("bundle_id") == bundle_id \
        and metadata.get("background") is True \
        and metadata.get("mode") == "background_window" \
        and isinstance(metadata.get("window_id"), int) and metadata["window_id"] > 0 \
        and metadata.get("full_resolution") is True \
        and isinstance(frame, dict) and is_positive_finite_number(frame.get("width")) \
        and is_positive_finite_number(frame.get("height")) \
        and isinstance(presentation, dict) and is_positive_finite_number(presentation.get("width")) \
        and is_positive_finite_number(presentation.get("height")) \
        and isinstance(metadata.get("width"), int) and not isinstance(metadata.get("width"), bool) \
        and metadata["width"] > 0 \
        and isinstance(metadata.get("height"), int) and not isinstance(metadata.get("height"), bool) \
        and metadata["height"] > 0 \
        and image.startswith(b"\xff\xd8") and image.endswith(b"\xff\xd9")
    if not safe_image:
        return None

    requested_dir = Path(os.environ.get("MACCONTROL_FIXTURE_DIAGNOSTIC_DIR", BUILD_ROOT / "fixture-debug"))
    if not requested_dir.is_absolute():
        requested_dir = ROOT / requested_dir
    debug_dir = requested_dir.resolve()
    if debug_dir != BUILD_ROOT.resolve() and BUILD_ROOT.resolve() not in debug_dir.parents:
        raise AssertionError("Synthetic fixture diagnostic directory must remain inside .build")
    debug_dir.mkdir(parents=True, exist_ok=True)
    image_path = debug_dir / f"ax-opaque-{suffix}-{label}.jpg"
    image_path.write_bytes(image)
    return str(image_path)


def wait_for_computer_use_ready(mcp, *, fixture_executable, app, suffix, bundle_id, fixture_pid,
                                attempts=12, timeout=8.0):
    """Wait for the first frame, retrying only the known no-window screenshot refusal."""
    deadline = time.monotonic() + timeout
    last_capture = None
    last_image = None
    last_report = None
    last_retryable_error = None
    attempted = 0
    for attempt in range(attempts):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        attempted += 1
        metadata, image, error = computer_use_request(
            mcp, bundle_id, "screenshot", request_timeout=remaining,
            background=True, full_resolution=True)
        if error is not None:
            if not is_retryable_initial_window_absence("screenshot", error):
                raise AssertionError(f"AX-opaque screenshot failed: {error.get('code')}: {error.get('message')}")
            if metadata is not None or image is not None:
                raise AssertionError("A refused initial screenshot unexpectedly returned pixels or metadata")
            last_retryable_error = {key: error.get(key) for key in ("code", "delivered", "event_posted", "message")}
            if attempt + 1 < attempts and time.monotonic() < deadline:
                time.sleep(min(0.25, max(0.0, deadline - time.monotonic())))
            continue
        if metadata.get("pid") != fixture_pid:
            raise AssertionError("The AX-opaque screenshot selected a different fixture process")
        last_capture, last_image = metadata, image
        marker_report = screenshot_marker_diagnostic(
            fixture_executable, app, suffix, metadata, image)[0] if metadata.get("window_frame") else None
        target = inspect_fixture_target(fixture_executable, app, image, allow_missing=True)
        last_report = frame_diagnostic(metadata, image, marker_report, target)
        if marker_report is not None and marker_report.get("valid") is True and target is not None:
            return metadata, image, assert_computer_use_frame(
                fixture_executable, app, suffix, metadata, image, fixture_pid=fixture_pid)
        if attempt + 1 < attempts and time.monotonic() < deadline:
            time.sleep(min(0.25, max(0.0, deadline - time.monotonic())))

    if last_capture is None or last_image is None:
        diagnostic = {"attempts": attempted,
                      "last_retryable_window_error": last_retryable_error}
        raise AssertionError("The AX-opaque fixture did not return a screenshot during its readiness window: "
                             + json.dumps(diagnostic, sort_keys=True))
    saved_path = save_synthetic_fixture_image(
        last_image, last_capture, fixture_pid=fixture_pid, bundle_id=bundle_id,
        suffix=suffix, label="startup-failure")
    diagnostic = {"attempts": attempted, "last_frame": last_report,
                  "last_retryable_window_error": last_retryable_error,
                  "saved_synthetic_fixture_image": saved_path}
    raise AssertionError(f"AX-opaque fixture frame did not become ready: {json.dumps(diagnostic, sort_keys=True)}")


def is_retryable_initial_window_absence(action, error):
    """Only a no-delivery initial screenshot with no eligible target window can be retried."""
    message = error.get("message") if isinstance(error, dict) else None
    prefix = "No eligible on-screen window was found for "
    return action == "screenshot" and isinstance(error, dict) \
        and error.get("code") == "ACTION_UNSUPPORTED" \
        and error.get("delivered") is False \
        and error.get("event_posted") is not True \
        and isinstance(message, str) and message.startswith(prefix) \
        and bool(message[len(prefix):].strip())


def computer_use_request(mcp, bundle_id, action, *, request_timeout=60, **arguments):
    response = mcp.request("tools/call", {
        "name": "mac_computer_use",
        "arguments": {"app": bundle_id, "action": action, **arguments},
    }, timeout=request_timeout)
    if response.get("isError"):
        text = response.get("content", [{}])[0].get("text", "")
        try:
            payload = json.loads(text)
            error = payload.get("error", payload)
        except json.JSONDecodeError:
            error = {"message": text}
        return None, None, error

    metadata = response.get("structuredContent")
    if not isinstance(metadata, dict):
        raise AssertionError("mac_computer_use returned no structured metadata")
    image_blocks = [block for block in response.get("content", [])
                    if isinstance(block, dict) and block.get("type") == "image"]
    if len(image_blocks) != 1 or image_blocks[0].get("mimeType") != "image/jpeg" \
            or not isinstance(image_blocks[0].get("data"), str):
        raise AssertionError("mac_computer_use did not return exactly one JPEG frame")
    try:
        image = base64.b64decode(image_blocks[0]["data"], validate=True)
    except (binascii.Error, ValueError):
        raise AssertionError("mac_computer_use returned invalid base64 JPEG data") from None
    if len(image) < 4 or image[:2] != b"\xff\xd8" or image[-2:] != b"\xff\xd9":
        raise AssertionError("mac_computer_use returned invalid JPEG bytes")
    return metadata, image, None


def assert_computer_use_frame(executable, app, suffix, metadata, image, *, fixture_pid,
                              background=True, full_resolution=True):
    if metadata.get("pid") != fixture_pid or metadata.get("background") is not background \
            or metadata.get("full_resolution") is not full_resolution \
            or metadata.get("mode") != "background_window" \
            or metadata.get("coordinate_space") != "image_pixels_top_left":
        raise AssertionError("mac_computer_use frame did not preserve its app, mode, and pixel-coordinate contract")
    if not isinstance(metadata.get("keyboard_ready"), bool):
        raise AssertionError("mac_computer_use frame returned no keyboard readiness state")
    if not isinstance(metadata.get("window_id"), int) or metadata["window_id"] <= 0:
        raise AssertionError("mac_computer_use frame returned no native window ID")
    if not isinstance(metadata.get("screenshot_id"), str) or not metadata["screenshot_id"]:
        raise AssertionError("mac_computer_use frame returned no screenshot_id")
    width = metadata.get("width")
    height = metadata.get("height")
    frame = metadata.get("window_frame")
    if not isinstance(width, int) or width <= 0 or not isinstance(height, int) or height <= 0 \
            or not isinstance(frame, dict) or not is_positive_finite_number(frame.get("width")) \
            or not is_positive_finite_number(frame.get("height")):
        raise AssertionError("mac_computer_use frame did not return pixel and window dimensions")
    if not metadata.get("capture_method"):
        raise AssertionError("mac_computer_use frame did not report its capture method")
    verify_screenshot_marker(executable, app, suffix, metadata, image)
    target = inspect_fixture_target(executable, app, image)
    return target


def run_computer_use_acceptance(mcp, *, fixture_executable, app, suffix, bundle_id,
                                fixture_pid, receipt_path, original_bundle, original_name):
    receipt = wait_fixture_receipt(receipt_path, mouse_down=0, mouse_up=0, clicks=0,
                                   text="", enters=0, focused=None, mcp=mcp,
                                   bundle_id=bundle_id, expected_pid=fixture_pid)
    if receipt.get("ax_opaque") is not True or receipt.get("accessibility_windows_exposed_count") != 0:
        raise AssertionError("The visual-only fixture did not suppress its NSApplication AX window list")

    forbidden = {"mac_ui_tree", "mac_find", "mac_window", "mac_ax_action"}
    calls_before = len(mcp.tool_calls)
    pointer_observations = []

    initial, initial_image, initial_target = wait_for_computer_use_ready(
        mcp, fixture_executable=fixture_executable, app=app, suffix=suffix,
        bundle_id=bundle_id, fixture_pid=fixture_pid)
    if initial.get("keyboard_ready") is not False:
        raise AssertionError("An ordinary screenshot incorrectly authorized keyboard input before a visual click")
    if initial_target["clicked"] or initial_target["text_visible"] or initial_target["enter_visible"]:
        raise AssertionError("Fresh AX-opaque screenshot did not show the untouched pixel target")
    ordinary_receipt = wait_fixture_receipt(
        receipt_path, mouse_down=0, mouse_up=0, clicks=0, scroll_count=0,
        text="", enters=0, focused=False, mcp=mcp, bundle_id=bundle_id,
        expected_pid=fixture_pid)
    if ordinary_receipt.get("first_responder_is_target") is not False \
            or not isinstance(ordinary_receipt.get("window_is_key"), bool) \
            or ordinary_receipt.get("app_is_active") is not False:
        raise AssertionError("The ordinary screenshot did not have independent responder and key-window receipt fields")
    ordinary_ground_truth = fixture_input_ground_truth(ordinary_receipt)
    _, _, ordinary_type_error = computer_use_request(
        mcp, bundle_id, "type", screenshot_id=initial["screenshot_id"],
        text="must-not-be-entered", background=True, full_resolution=True)
    if ordinary_type_error is None or ordinary_type_error.get("code") != "FOCUS_LOST":
        raise AssertionError(f"Typing from an ordinary screenshot was not refused: {ordinary_type_error!r}")
    assert_input_refused(ordinary_type_error, "Typing from an ordinary screenshot", input_kind="keyboard")
    after_ordinary_type = wait_fixture_receipt(
        receipt_path, mouse_down=0, mouse_up=0, clicks=0, scroll_count=0,
        text="", enters=0, focused=False, mcp=mcp, bundle_id=bundle_id,
        expected_pid=fixture_pid)
    if fixture_input_ground_truth(after_ordinary_type) != ordinary_ground_truth:
        raise AssertionError("A refused keyboard action changed the independent fixture input receipt")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    progress("AX-opaque NSApplication window list confirmed; first returned frame marker and target verified")

    def refuse(arguments, expected_code, label):
        before = wait_fixture_receipt(receipt_path, mouse_down=0, mouse_up=0, clicks=0,
                                      text="", enters=0, focused=None, mcp=mcp,
                                      bundle_id=bundle_id, expected_pid=fixture_pid, settle=0.1)
        _, _, refusal = computer_use_request(mcp, bundle_id, "click", **arguments)
        if refusal is None or refusal.get("code") != expected_code:
            raise AssertionError(f"{label} was not refused as {expected_code}: {refusal!r}")
        assert_input_refused(refusal, label)
        after = wait_fixture_receipt(receipt_path, mouse_down=0, mouse_up=0, clicks=0,
                                     text="", enters=0, focused=None, mcp=mcp,
                                     bundle_id=bundle_id, expected_pid=fixture_pid, settle=0.1)
        if after != before:
            raise AssertionError(f"{label} changed the AX-opaque fixture receipt")
        assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

    initial_base = {"screenshot_id": initial["screenshot_id"], "x": initial_target["x"],
                    "y": initial_target["y"], "background": True, "full_resolution": True}
    refuse({**initial_base, "screenshot_id": "wrong-" + initial["screenshot_id"]},
           "STALE_SCREENSHOT", "wrong screenshot ID")
    modifier_capture, modifier_image, error = computer_use_request(
        mcp, bundle_id, "screenshot", background=True, full_resolution=True)
    if error is not None:
        raise AssertionError(f"Fresh screenshot before SkyLight modifier refusal failed: {error.get('code')}")
    modifier_target = assert_computer_use_frame(
        fixture_executable, app, suffix, modifier_capture, modifier_image, fixture_pid=fixture_pid)
    if modifier_target["clicked"] or modifier_target["text_visible"] or modifier_target["enter_visible"]:
        raise AssertionError("SkyLight modifier refusal started from an already changed target")
    modifier_base = {"screenshot_id": modifier_capture["screenshot_id"],
                     "x": modifier_target["x"], "y": modifier_target["y"],
                     "background": True, "full_resolution": True}
    refuse({**modifier_base, "method": "sky_click", "modifiers": ["shift"]},
           "ACTION_UNSUPPORTED", "SkyLight click with a mouse modifier")
    for change, expected, label in [
        ({"app": original_bundle}, "STALE_SCREENSHOT", "screenshot ID paired with another running app"),
        ({"x": -1}, "INVALID_ARGS", "unsuitable out-of-bounds target"),
        ({"background": False}, "STALE_SCREENSHOT", "background mode mismatch"),
    ]:
        negative_capture, negative_image, error = computer_use_request(
            mcp, bundle_id, "screenshot", background=True, full_resolution=True)
        if error is not None:
            raise AssertionError(f"Fresh screenshot before {label} failed: {error.get('code')}")
        negative_target = assert_computer_use_frame(
            fixture_executable, app, suffix, negative_capture, negative_image, fixture_pid=fixture_pid)
        if negative_target["clicked"] or negative_target["text_visible"] or negative_target["enter_visible"]:
            raise AssertionError(f"{label} started from an already changed target")
        negative_base = {"screenshot_id": negative_capture["screenshot_id"],
                         "x": negative_target["x"], "y": negative_target["y"],
                         "background": True, "full_resolution": True}
        refuse({**negative_base, **change}, expected, label)
    progress("wrong screenshot, wrong app, unsuitable bounds, and mode mismatch caused no fixture input")

    capture, capture_image, error = computer_use_request(
        mcp, bundle_id, "screenshot", background=True, full_resolution=True)
    if error is not None:
        raise AssertionError(f"Fresh AX-opaque screenshot after refusals failed: {error.get('code')}")
    target = assert_computer_use_frame(
        fixture_executable, app, suffix, capture, capture_image, fixture_pid=fixture_pid)
    if target["clicked"] or target["text_visible"] or target["enter_visible"]:
        raise AssertionError("Refused actions changed the AX-opaque target")

    expected_vertical, expected_horizontal = -2, 3
    scroll_before = wait_fixture_receipt(receipt_path, mouse_down=0, mouse_up=0, clicks=0,
                                         scroll_count=0, text="", enters=0, focused=None,
                                         mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid)
    pointer_before = cursor_sample(mcp)
    scrolled, scroll_image, error = computer_use_request(
        mcp, bundle_id, "scroll", screenshot_id=capture["screenshot_id"],
        x=target["x"], y=target["y"], vertical=expected_vertical,
        horizontal=expected_horizontal, background=True, full_resolution=True)
    pointer_after = cursor_sample(mcp)
    pointer_observations.append(cursor_motion_report(pointer_before, pointer_after))
    accepted_scroll_count = 0
    if error is not None:
        if error.get("code") != "ACTION_UNSUPPORTED":
            raise AssertionError(f"AX-opaque visual scroll failed: {error.get('code')}: {error.get('message')}")
        assert_input_refused(error, "Unsupported visual scroll", input_kind="scroll")
        after_scroll_refusal = wait_fixture_receipt(
            receipt_path, mouse_down=0, mouse_up=0, clicks=0, scroll_count=0,
            text="", enters=0, focused=None, mcp=mcp, bundle_id=bundle_id,
            expected_pid=fixture_pid)
        if after_scroll_refusal != scroll_before:
            raise AssertionError("An unsupported scroll changed the AX-opaque fixture receipt")
        assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
        progress("background scroll was explicitly refused before dispatch; no receipt changed")
        capture, capture_image, error = computer_use_request(
            mcp, bundle_id, "screenshot", background=True, full_resolution=True)
        if error is not None:
            raise AssertionError(f"Fresh screenshot after scroll refusal failed: {error.get('code')}")
        target = assert_computer_use_frame(
            fixture_executable, app, suffix, capture, capture_image, fixture_pid=fixture_pid)
    else:
        if scrolled.get("event_posted") is not True or scrolled.get("delivered") != "unknown" \
                or scrolled.get("verified") is not False or scrolled.get("keyboard_ready") is not False:
            raise AssertionError("Visual scroll did not report its unverified event-post status")
        assert_reported_foreground_unchanged(scrolled, "AX-opaque scroll")
        assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
        scroll_receipt = wait_fixture_receipt(
            receipt_path, mouse_down=0, mouse_up=0, clicks=0, scroll_count=1,
            text="", enters=0, focused=None, mcp=mcp, bundle_id=bundle_id,
            expected_pid=fixture_pid)
        events = scroll_receipt.get("scroll_wheel_events")
        if not isinstance(events, list) or len(events) != 1:
            raise AssertionError("The fixture scrollWheel responder did not receipt exactly one event")
        event = events[0]
        window_number = scroll_receipt.get("fixture_window_number")
        if not isinstance(window_number, int) or window_number <= 0 \
                or scrolled.get("window_id") != window_number \
                or event.get("window_number") != window_number:
            raise AssertionError("The scrollWheel responder did not receive the selected AppKit window number")
        scrolling_y = event.get("scrolling_delta_y")
        scrolling_x = event.get("scrolling_delta_x")
        delta_y = event.get("delta_y")
        delta_x = event.get("delta_x")
        if not all(is_finite_number(value) for value in (scrolling_y, scrolling_x, delta_y, delta_x)) \
                or scrolling_y != expected_vertical or scrolling_x != expected_horizontal \
                or delta_y == 0 or delta_x == 0 \
                or math.copysign(1, delta_y) != math.copysign(1, expected_vertical) \
                or math.copysign(1, delta_x) != math.copysign(1, expected_horizontal) \
                or event.get("has_precise_scrolling_deltas") is not False:
            raise AssertionError(f"The scrollWheel responder received the wrong axis/sign conversion: {event!r}")
        scroll_target = assert_computer_use_frame(
            fixture_executable, app, suffix, scrolled, scroll_image, fixture_pid=fixture_pid)
        if scrolled["screenshot_id"] == capture["screenshot_id"] or scroll_target["clicked"] \
                or scroll_target["text_visible"] or scroll_target["enter_visible"]:
            raise AssertionError("Scroll did not return a fresh unchanged AX-opaque frame")
        capture, capture_image, target = scrolled, scroll_image, scroll_target
        accepted_scroll_count = 1
        progress("one background scroll reached the same screenshot-located AppKit target with the expected signed axes")

    pointer_before = cursor_sample(mcp)
    clicked, click_image, error = computer_use_request(
        mcp, bundle_id, "click", screenshot_id=capture["screenshot_id"],
        x=target["x"], y=target["y"], modifiers=["shift"],
        background=True, full_resolution=True)
    pointer_after = cursor_sample(mcp)
    pointer_observations.append(cursor_motion_report(pointer_before, pointer_after))
    if error is not None:
        raise AssertionError(f"AX-opaque visual click failed: {error.get('code')}: {error.get('message')}")
    if clicked.get("event_posted") is not True or clicked.get("delivered") != "unknown" \
            or clicked.get("verified") is not False or clicked.get("keyboard_ready") is not True:
        raise AssertionError("Visual click did not report its unverified event-post status")
    assert_reported_foreground_unchanged(clicked, "AX-opaque click")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    click_receipt = wait_fixture_receipt(receipt_path, mouse_down=1, mouse_up=1, clicks=1,
                                         scroll_count=accepted_scroll_count, text="", enters=0,
                                         focused=True, mcp=mcp,
                                         bundle_id=bundle_id, expected_pid=fixture_pid)
    if click_receipt.get("first_responder_is_target") is not True \
            or not isinstance(click_receipt.get("window_is_key"), bool):
        raise AssertionError("The click receipt did not report responder focus and key-window state separately")
    shift_mask = 0x00020000
    if click_receipt.get("mouse_down_modifier_masks") != [shift_mask] \
            or click_receipt.get("mouse_up_modifier_masks") != [shift_mask]:
        raise AssertionError("The single click did not deliver the same Shift mask on mouse down and mouse up")
    click_target = assert_computer_use_frame(
        fixture_executable, app, suffix, clicked, click_image, fixture_pid=fixture_pid)
    if clicked["screenshot_id"] == capture["screenshot_id"] or not click_target["clicked"] \
            or click_target["text_visible"] or click_target["enter_visible"] \
            or click_receipt.get("click_count") != 1:
        raise AssertionError("Click did not return a new frame with the hue change and one AppKit receipt")
    progress("one click reached the AppKit responder and the tool returned a new hue-changed frame")

    unicode_text = "AX-opaque-雪-✓"
    pointer_before = cursor_sample(mcp)
    typed, type_image, error = computer_use_request(
        mcp, bundle_id, "type", screenshot_id=clicked["screenshot_id"], text=unicode_text,
        background=True, full_resolution=True)
    pointer_after = cursor_sample(mcp)
    pointer_observations.append(cursor_motion_report(pointer_before, pointer_after))
    if error is not None:
        raise AssertionError(f"AX-opaque Unicode input failed: {error.get('code')}: {error.get('message')}")
    if typed.get("event_posted") is not True or typed.get("delivered") != "unknown" \
            or typed.get("verified") is not False or typed.get("keyboard_ready") is not True:
        raise AssertionError("Visual Unicode input did not report its unverified event-post status")
    assert_reported_foreground_unchanged(typed, "AX-opaque Unicode input")
    type_receipt = wait_fixture_receipt(receipt_path, mouse_down=1, mouse_up=1, clicks=1,
                                        scroll_count=accepted_scroll_count, text=unicode_text,
                                        enters=0, focused=True, mcp=mcp,
                                        bundle_id=bundle_id, expected_pid=fixture_pid)
    if type_receipt.get("first_responder_is_target") is not True \
            or type_receipt.get("receiver_key_down_count") != 1 \
            or type_receipt.get("text_input_event_count") != 1 \
            or type_receipt.get("text") != unicode_text \
            or type_receipt.get("click_count") != 1:
        raise AssertionError("The fresh click-then-type receipt did not contain exactly one click/key/text event and the exact text")
    type_target = assert_computer_use_frame(
        fixture_executable, app, suffix, typed, type_image, fixture_pid=fixture_pid)
    if typed["screenshot_id"] == clicked["screenshot_id"] or not type_target["clicked"] \
            or not type_target["text_visible"] or type_target["enter_visible"] \
            or type_receipt.get("text") != unicode_text or type_receipt.get("click_count") != 1:
        raise AssertionError("Unicode input did not return a new frame with exactly one AppKit text receipt")
    progress("one Unicode input matched the AppKit receipt and appeared in the returned frame")

    pointer_before = cursor_sample(mcp)
    entered, enter_image, error = computer_use_request(
        mcp, bundle_id, "key", screenshot_id=typed["screenshot_id"], key="enter",
        background=True, full_resolution=True)
    pointer_after = cursor_sample(mcp)
    pointer_observations.append(cursor_motion_report(pointer_before, pointer_after))
    if error is not None:
        raise AssertionError(f"AX-opaque Enter failed: {error.get('code')}: {error.get('message')}")
    if entered.get("event_posted") is not True or entered.get("delivered") != "unknown" \
            or entered.get("verified") is not False or entered.get("keyboard_ready") is not False:
        raise AssertionError("Visual Enter did not report its unverified event-post status")
    assert_reported_foreground_unchanged(entered, "AX-opaque Enter")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    final_receipt = wait_fixture_receipt(receipt_path, mouse_down=1, mouse_up=1, clicks=1,
                                         scroll_count=accepted_scroll_count, text=unicode_text,
                                         enters=1, focused=True, mcp=mcp,
                                         bundle_id=bundle_id, expected_pid=fixture_pid)
    final_target = assert_computer_use_frame(
        fixture_executable, app, suffix, entered, enter_image, fixture_pid=fixture_pid)
    entered_id = entered.get("screenshot_id")
    enter_frame_is_fresh = isinstance(entered_id, str) and bool(entered_id) \
        and entered_id != typed.get("screenshot_id")
    enter_frame_has_all_color_states = final_target["clicked"] \
        and final_target["text_visible"] and final_target["enter_visible"]
    enter_receipt_has_one_event = final_receipt.get("click_count") == 1 \
        and final_receipt.get("enter_count") == 1
    if not enter_frame_is_fresh or not enter_frame_has_all_color_states or not enter_receipt_has_one_event:
        marker_report, _ = screenshot_marker_diagnostic(
            fixture_executable, app, suffix, entered, enter_image)
        enter_frame_report = frame_diagnostic(
            entered, enter_image, marker_summary(marker_report), final_target)
        diagnostic = {
            "action_returned_fresh_screenshot_id": enter_frame_is_fresh,
            "action_returned_color_states": {
                "clicked": final_target.get("clicked"),
                "text_visible": final_target.get("text_visible"),
                "enter_visible": final_target.get("enter_visible")
            },
            "receipt_counts": {
                "mouse_down": final_receipt.get("mouse_down_count"),
                "mouse_up": final_receipt.get("mouse_up_count"),
                "click": final_receipt.get("click_count"),
                "scroll_wheel": final_receipt.get("scroll_wheel_count"),
                "enter": final_receipt.get("enter_count"),
                "text_characters": len(final_receipt.get("text", ""))
                    if isinstance(final_receipt.get("text"), str) else None,
                "focused": final_receipt.get("focused")
            },
            "action_returned_frame": enter_frame_report,
            "saved_action_returned_image": save_synthetic_fixture_image(
                enter_image, entered, fixture_pid=fixture_pid, bundle_id=bundle_id,
                suffix=suffix, label="enter-returned"),
            "later_screenshot_only": None
        }

        # This read-only capture distinguishes a delayed AppKit redraw from a persistent color or
        # geometry issue. It never retries Enter and does not change the original strict assertion.
        later, later_image, later_error = computer_use_request(
            mcp, bundle_id, "screenshot", background=True, full_resolution=True)
        if later_error is not None:
            diagnostic["later_screenshot_only"] = {
                "captured": False, "code": later_error.get("code", "TOOL_ERROR")}
        else:
            later_marker, later_marker_returncode = screenshot_marker_diagnostic(
                fixture_executable, app, suffix, later, later_image)
            try:
                later_target = inspect_fixture_target(
                    fixture_executable, app, later_image, allow_missing=True)
                later_target_error = False
            except AssertionError:
                later_target = None
                later_target_error = True
            diagnostic["later_screenshot_only"] = {
                "captured": True,
                "fresh_screenshot_id": isinstance(later.get("screenshot_id"), str)
                    and later.get("screenshot_id") != entered_id,
                "marker": marker_summary(later_marker),
                "marker_process_succeeded": later_marker_returncode == 0,
                "target_inspector_failed": later_target_error,
                "target_detected": later_target is not None,
                "target_color_states": None if later_target is None else {
                    "clicked": later_target.get("clicked"),
                    "text_visible": later_target.get("text_visible"),
                    "enter_visible": later_target.get("enter_visible")
                },
                "frame": frame_diagnostic(
                    later, later_image, marker_summary(later_marker), later_target),
                "saved_image": save_synthetic_fixture_image(
                    later_image, later, fixture_pid=fixture_pid, bundle_id=bundle_id,
                    suffix=suffix, label="enter-later-screenshot")
            }
        assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
        raise AssertionError(
            "Enter did not satisfy the immediate returned-frame visual assertion; a later screenshot-only frame was recorded: "
            + json.dumps(diagnostic, sort_keys=True))
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

    # Verify a real two-click sequence keeps the same modifiers on each down/up pair.
    pointer_before = cursor_sample(mcp)
    double_clicked, double_click_image, error = computer_use_request(
        mcp, bundle_id, "double_click", screenshot_id=entered["screenshot_id"],
        x=final_target["x"], y=final_target["y"], modifiers=["alt", "ctrl"],
        background=True, full_resolution=True)
    pointer_after = cursor_sample(mcp)
    pointer_observations.append(cursor_motion_report(pointer_before, pointer_after))
    if error is not None:
        raise AssertionError(f"Modifier double-click failed: {error.get('code')}: {error.get('message')}")
    if double_clicked.get("event_posted") is not True or double_clicked.get("delivered") != "unknown" \
            or double_clicked.get("verified") is not False:
        raise AssertionError("Modifier double-click did not preserve unverified event-post evidence")
    assert_reported_foreground_unchanged(double_clicked, "Modifier double-click")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    double_click_receipt = wait_fixture_receipt(
        receipt_path, mouse_down=3, mouse_up=3, clicks=3,
        scroll_count=accepted_scroll_count, text=unicode_text, enters=1,
        focused=True, mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid)
    alt_ctrl_mask = 0x000C0000
    expected_masks = [shift_mask, alt_ctrl_mask, alt_ctrl_mask]
    if double_click_receipt.get("mouse_down_modifier_masks") != expected_masks \
            or double_click_receipt.get("mouse_up_modifier_masks") != expected_masks:
        raise AssertionError("The double-click did not deliver identical Option+Control masks on all down/up events")
    double_click_target = assert_computer_use_frame(
        fixture_executable, app, suffix, double_clicked, double_click_image, fixture_pid=fixture_pid)
    if double_clicked.get("screenshot_id") == entered.get("screenshot_id") \
            or not double_click_target["clicked"] or not double_click_target["text_visible"] \
            or not double_click_target["enter_visible"]:
        raise AssertionError("Modifier double-click did not return a fresh frame with the fixture state intact")

    # Check the consumed click token only after all authorized input is complete. The failed replay
    # invalidates screenshot session state, so it must not precede the Enter or double-click checks.
    _, _, consumed_token_error = computer_use_request(
        mcp, bundle_id, "type", screenshot_id=clicked["screenshot_id"],
        text="duplicate-must-not-be-entered", background=True, full_resolution=True)
    if consumed_token_error is None or consumed_token_error.get("code") != "STALE_SCREENSHOT":
        raise AssertionError(f"Reusing the click screenshot token after typing was not refused: {consumed_token_error!r}")
    assert_input_refused(consumed_token_error, "Reusing a consumed click screenshot token", input_kind="keyboard")
    after_token_replay = wait_fixture_receipt(
        receipt_path, mouse_down=3, mouse_up=3, clicks=3, scroll_count=accepted_scroll_count,
        text=unicode_text, enters=1, focused=True, mcp=mcp, bundle_id=bundle_id,
        expected_pid=fixture_pid)
    if fixture_input_ground_truth(after_token_replay) != fixture_input_ground_truth(double_click_receipt):
        raise AssertionError("Reusing a consumed screenshot token changed the final fixture input receipt")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

    # Cover the screenshot-anchored drag and held-input receiver contract with new, one-use frames.
    gesture_hold_ms = 200
    used_gesture_screenshot_ids = {double_clicked["screenshot_id"]}

    def remember_gesture_frame(metadata, previous_id, label):
        screenshot_id = metadata.get("screenshot_id")
        if not isinstance(screenshot_id, str) or not screenshot_id \
                or screenshot_id == previous_id or screenshot_id in used_gesture_screenshot_ids:
            raise AssertionError(f"{label} did not return a fresh one-use screenshot_id")
        used_gesture_screenshot_ids.add(screenshot_id)

    screenshot_pointer_before = cursor_sample(mcp)
    gesture_capture, gesture_image, error = computer_use_request(
        mcp, bundle_id, "screenshot", background=True, full_resolution=True)
    screenshot_pointer_after = cursor_sample(mcp)
    if error is not None:
        raise AssertionError(f"Fresh screenshot before the gesture contract failed: {error.get('code')}")
    assert_background_operation_invariants(
        mcp, gesture_capture, original_bundle=original_bundle, original_name=original_name,
        fixture_bundle=bundle_id, cursor_before=screenshot_pointer_before,
        cursor_after=screenshot_pointer_after, label="Gesture setup screenshot")
    pointer_observations.append(cursor_motion_report(screenshot_pointer_before, screenshot_pointer_after))
    gesture_target = assert_computer_use_frame(
        fixture_executable, app, suffix, gesture_capture, gesture_image, fixture_pid=fixture_pid)
    if not gesture_target["clicked"] or not gesture_target["text_visible"] or not gesture_target["enter_visible"]:
        raise AssertionError("The gesture setup frame did not preserve the exact prior visual state")
    remember_gesture_frame(gesture_capture, double_clicked["screenshot_id"], "Gesture setup screenshot")

    def target_point(relative_x, relative_y):
        return fixture_target_point(
            gesture_target, relative_x, relative_y,
            image_width=gesture_capture["width"], image_height=gesture_capture["height"])

    drag_start = target_point(0.18, 0.28)
    drag_waypoints = [target_point(0.38, 0.72), target_point(0.62, 0.30), target_point(0.82, 0.68)]
    drag_end = target_point(0.78, 0.47)
    drag_path = [{"x": point["x"], "y": point["y"]} for point in drag_waypoints]
    drag_event_count_before = len(after_token_replay.get("receiver_mouse_gesture_events", []))
    drag_pointer_before = cursor_sample(mcp)
    dragged, drag_image, error = computer_use_request(
        mcp, bundle_id, "drag", screenshot_id=gesture_capture["screenshot_id"],
        x=drag_start["x"], y=drag_start["y"], to_x=drag_end["x"], to_y=drag_end["y"],
        path=drag_path, background=True, full_resolution=True)
    drag_pointer_after = cursor_sample(mcp)
    if error is not None:
        raise AssertionError(f"AX-opaque three-waypoint drag failed: {error.get('code')}: {error.get('message')}")
    assert_background_operation_invariants(
        mcp, dragged, original_bundle=original_bundle, original_name=original_name,
        fixture_bundle=bundle_id, cursor_before=drag_pointer_before,
        cursor_after=drag_pointer_after, label="AX-opaque three-waypoint drag")
    pointer_observations.append(cursor_motion_report(drag_pointer_before, drag_pointer_after))
    if dragged.get("event_posted") is not True or dragged.get("delivered") != "unknown" \
            or dragged.get("verified") is not False:
        raise AssertionError("The three-waypoint drag did not preserve unverified event-post evidence")
    remember_gesture_frame(dragged, gesture_capture["screenshot_id"], "Three-waypoint drag")
    drag_receipt = wait_fixture_receipt(
        receipt_path, mouse_down=after_token_replay["mouse_down_count"] + 1,
        mouse_up=after_token_replay["mouse_up_count"] + 1,
        clicks=after_token_replay["click_count"] + 1,
        scroll_count=accepted_scroll_count, text=after_token_replay["text"],
        enters=after_token_replay["enter_count"], focused=True,
        additional_counts={"mouse_hold_duration_count": len(after_token_replay["mouse_hold_durations_seconds"]) + 1},
        mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid)
    expected_drag_ground_truth = expected_ground_truth_after_unmodified_mouse_gesture(after_token_replay)
    if fixture_input_ground_truth(drag_receipt) != expected_drag_ground_truth \
            or drag_receipt.get("mouse_button_is_down") is not False \
            or drag_receipt.get("receiver_held_key_codes") != []:
        raise AssertionError("The drag changed unrelated receiver state or left an input held")
    drag_window_number = drag_receipt.get("fixture_window_number")
    if drag_window_number != dragged.get("window_id"):
        raise AssertionError("The AppKit drag receipt did not match the selected native window")
    assert_receiver_drag_receipt(
        drag_receipt, previous_event_count=drag_event_count_before, target=gesture_target,
        start=drag_start, waypoints=drag_waypoints, end=drag_end, window_number=drag_window_number)
    drag_target = assert_computer_use_frame(
        fixture_executable, app, suffix, dragged, drag_image, fixture_pid=fixture_pid)
    if dragged["screenshot_id"] == gesture_capture["screenshot_id"] \
            or not drag_target["clicked"] or not drag_target["text_visible"] or not drag_target["enter_visible"]:
        raise AssertionError("The drag did not return a new frame with the prior target state intact")

    held_click_point = target_point(0.53, 0.52)
    held_click_event_count_before = len(drag_receipt["receiver_mouse_gesture_events"])
    held_click_pointer_before = cursor_sample(mcp)
    held_clicked, held_click_image, error = computer_use_request(
        mcp, bundle_id, "click", screenshot_id=dragged["screenshot_id"],
        x=held_click_point["x"], y=held_click_point["y"], hold_ms=gesture_hold_ms,
        background=True, full_resolution=True)
    held_click_pointer_after = cursor_sample(mcp)
    if error is not None:
        raise AssertionError(f"AX-opaque held click failed: {error.get('code')}: {error.get('message')}")
    assert_background_operation_invariants(
        mcp, held_clicked, original_bundle=original_bundle, original_name=original_name,
        fixture_bundle=bundle_id, cursor_before=held_click_pointer_before,
        cursor_after=held_click_pointer_after, label="AX-opaque held click")
    pointer_observations.append(cursor_motion_report(held_click_pointer_before, held_click_pointer_after))
    if held_clicked.get("event_posted") is not True or held_clicked.get("delivered") != "unknown" \
            or held_clicked.get("verified") is not False:
        raise AssertionError("The held click did not preserve unverified event-post evidence")
    remember_gesture_frame(held_clicked, dragged["screenshot_id"], "Held click")
    held_click_receipt = wait_fixture_receipt(
        receipt_path, mouse_down=drag_receipt["mouse_down_count"] + 1,
        mouse_up=drag_receipt["mouse_up_count"] + 1,
        clicks=drag_receipt["click_count"] + 1,
        scroll_count=accepted_scroll_count, text=drag_receipt["text"], enters=drag_receipt["enter_count"],
        focused=True,
        additional_counts={"mouse_hold_duration_count": len(drag_receipt["mouse_hold_durations_seconds"]) + 1,
                           "receiver_mouse_gesture_event_count": held_click_event_count_before + 2},
        mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid)
    expected_click_ground_truth = expected_ground_truth_after_unmodified_mouse_gesture(drag_receipt)
    if fixture_input_ground_truth(held_click_receipt) != expected_click_ground_truth \
            or held_click_receipt.get("mouse_button_is_down") is not False \
            or held_click_receipt.get("receiver_held_key_codes") != []:
        raise AssertionError("The held click changed unrelated receiver state or left an input held")
    held_click_events = held_click_receipt["receiver_mouse_gesture_events"][held_click_event_count_before:]
    held_click_local = target_point_to_window_local(held_click_point, drag_target, held_click_receipt)
    if any(not isinstance(event, dict) for event in held_click_events) \
            or [event.get("type") for event in held_click_events] != ["leftMouseDown", "leftMouseUp"]:
        raise AssertionError("The held click did not produce exactly one AppKit down/up pair")
    for event in held_click_events:
        assert_receiver_point(event, held_click_local, window_number=held_clicked["window_id"], label="held click")
    assert_recent_hold_duration(
        held_click_receipt, "mouse_hold_durations_seconds", len(drag_receipt["mouse_hold_durations_seconds"]),
        label="mouse", minimum_seconds=gesture_hold_ms / 1000 * 0.75,
        maximum_seconds=gesture_hold_ms / 1000 * 3)
    held_click_target = assert_computer_use_frame(
        fixture_executable, app, suffix, held_clicked, held_click_image, fixture_pid=fixture_pid)
    if held_clicked["screenshot_id"] == dragged["screenshot_id"] \
            or not held_click_target["clicked"] or not held_click_target["text_visible"] \
            or not held_click_target["enter_visible"]:
        raise AssertionError("The held click did not return a new frame with the final target state")

    held_key_pointer_before = cursor_sample(mcp)
    held_key, held_key_image, error = computer_use_request(
        mcp, bundle_id, "key", screenshot_id=held_clicked["screenshot_id"], key="space",
        hold_ms=gesture_hold_ms, background=True, full_resolution=True)
    held_key_pointer_after = cursor_sample(mcp)
    if error is not None:
        raise AssertionError(f"AX-opaque held ordinary key failed: {error.get('code')}: {error.get('message')}")
    assert_background_operation_invariants(
        mcp, held_key, original_bundle=original_bundle, original_name=original_name,
        fixture_bundle=bundle_id, cursor_before=held_key_pointer_before,
        cursor_after=held_key_pointer_after, label="AX-opaque held ordinary key")
    pointer_observations.append(cursor_motion_report(held_key_pointer_before, held_key_pointer_after))
    if held_key.get("event_posted") is not True or held_key.get("delivered") != "unknown" \
            or held_key.get("verified") is not False:
        raise AssertionError("The held ordinary key did not preserve unverified event-post evidence")
    remember_gesture_frame(held_key, held_clicked["screenshot_id"], "Held ordinary key")
    held_key_text = held_click_receipt["text"] + " "
    held_key_receipt = wait_fixture_receipt(
        receipt_path, mouse_down=held_click_receipt["mouse_down_count"],
        mouse_up=held_click_receipt["mouse_up_count"], clicks=held_click_receipt["click_count"],
        scroll_count=accepted_scroll_count, text=held_key_text, enters=held_click_receipt["enter_count"],
        focused=True,
        additional_counts={"receiver_key_down_count": held_click_receipt["receiver_key_down_count"] + 1,
                           "receiver_key_up_count": held_click_receipt["receiver_key_up_count"] + 1,
                           "text_input_event_count": held_click_receipt["text_input_event_count"] + 1,
                           "receiver_key_hold_duration_count": len(held_click_receipt["receiver_key_hold_durations"]) + 1},
        mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid)
    expected_key_ground_truth = fixture_input_ground_truth(held_click_receipt)
    expected_key_ground_truth["receiver_key_down_count"] += 1
    expected_key_ground_truth["text_input_event_count"] += 1
    expected_key_ground_truth["text"] = held_key_text
    if fixture_input_ground_truth(held_key_receipt) != expected_key_ground_truth \
            or held_key_receipt.get("mouse_button_is_down") is not False \
            or held_key_receipt.get("receiver_held_key_codes") != []:
        raise AssertionError("The held ordinary key changed unrelated receiver state or remained held")
    assert_recent_hold_duration(
        held_key_receipt, "receiver_key_hold_durations", len(held_click_receipt["receiver_key_hold_durations"]),
        label="ordinary key", key_code=49, minimum_seconds=gesture_hold_ms / 1000 * 0.75,
        maximum_seconds=gesture_hold_ms / 1000 * 3)
    held_key_target = assert_computer_use_frame(
        fixture_executable, app, suffix, held_key, held_key_image, fixture_pid=fixture_pid)
    if held_key["screenshot_id"] == held_clicked["screenshot_id"] \
            or not held_key_target["clicked"] or not held_key_target["text_visible"] \
            or not held_key_target["enter_visible"] or held_key_receipt["text"] != held_key_text:
        raise AssertionError("The held ordinary key did not return a fresh frame with the exact final receipt state")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    progress("background single/double click plus screenshot-anchored gestures reached the AppKit responder with exact receipts")

    ax_calls = [name for name in mcp.tool_calls[calls_before:] if name in forbidden]
    if ax_calls:
        raise AssertionError(f"AX-opaque visual workflow called prohibited AX/window tools: {ax_calls!r}")
    pointer_report = ", ".join(pointer_observations)
    progress(f"PASS: AX-opaque click, Unicode, Enter, three-waypoint drag, held click, and held space key each produced fresh frames and exact AppKit receipts; target AX/window tool calls: 0; cursor samples: {pointer_report}")


def fixture_processes_on_timeout(mcp, bundle_id, expected_pid):
    if mcp is None or not bundle_id:
        return {"status": "unavailable"}
    try:
        result, error = mcp.call("mac_list_apps", {}, timeout=5)
    except Exception as error:
        return {"status": "lookup_failed", "detail": str(error)}
    if error is not None:
        return {"status": "lookup_failed", "code": error.get("code"), "message": error.get("message")}
    matches = [
        {key: app.get(key) for key in ("name", "bundle_id", "pid", "active")}
        for app in result.get("apps", []) if app.get("bundle_id") == bundle_id
    ]
    return {"expected_pid": expected_pid, "running_fixture_processes": matches}


def wait_fixture_receipt(path, *, mouse_down, mouse_up, clicks, scroll_count=0, text, enters, focused=None,
                         native_toggle_action_count=None, native_toggle_action_state=None,
                         native_toggle_action_window_is_key=None, native_toggle_action_app_is_active=None,
                         additional_counts=None, mcp=None, bundle_id=None, expected_pid=None,
                         timeout=8, settle=0.25):
    expected_counts = {"mouse_down_count": mouse_down, "mouse_up_count": mouse_up,
                       "click_count": clicks, "scroll_wheel_count": scroll_count,
                       "enter_count": enters}
    if native_toggle_action_count is not None:
        expected_counts["native_toggle_action_count"] = native_toggle_action_count
    if additional_counts is not None:
        if not isinstance(additional_counts, dict) or any(
                not isinstance(key, str) or type(value) is not int for key, value in additional_counts.items()):
            raise AssertionError("Additional fixture receipt counts must be named integer values")
        expected_counts.update(additional_counts)
    deadline = time.monotonic() + timeout
    matched_at = None
    latest = None
    while time.monotonic() < deadline:
        try:
            latest = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            latest = None
        if isinstance(latest, dict):
            for key, expected in expected_counts.items():
                actual = latest.get(key)
                if isinstance(actual, int) and actual > expected:
                    raise AssertionError(f"The true responder received duplicate {key} events: {actual}")
            actual_text = latest.get("text")
            if isinstance(actual_text, str) and not text.startswith(actual_text):
                raise AssertionError("The true responder received unexpected Unicode text")
            exact = all(latest.get(key) == value for key, value in expected_counts.items()) \
                and actual_text == text and (focused is None or latest.get("focused") is focused) \
                and (native_toggle_action_state is None
                     or latest.get("native_toggle_action_state") is native_toggle_action_state) \
                and (native_toggle_action_window_is_key is None
                     or latest.get("native_toggle_action_window_is_key") is native_toggle_action_window_is_key) \
                and (native_toggle_action_app_is_active is None
                     or latest.get("native_toggle_action_app_is_active") is native_toggle_action_app_is_active)
            if exact:
                if matched_at is None:
                    matched_at = time.monotonic()
                elif time.monotonic() - matched_at >= settle:
                    return latest
            else:
                matched_at = None
        time.sleep(0.05)
    process_report = fixture_processes_on_timeout(mcp, bundle_id, expected_pid)
    raise AssertionError(f"The true fixture responder did not settle at the expected receipt: {latest!r}; "
                         f"fixture_process={process_report!r}")


def fixture_input_ground_truth(receipt):
    fields = (
        "first_responder_is_target", "window_is_key",
        "mouse_down_count", "mouse_up_count", "click_count",
        "mouse_down_modifier_masks", "mouse_up_modifier_masks",
        "receiver_key_down_count", "text_input_event_count", "text",
    )
    return {key: receipt.get(key) for key in fields}


def expected_ground_truth_after_unmodified_mouse_gesture(receipt):
    expected = fixture_input_ground_truth(receipt)
    for key in ("mouse_down_count", "mouse_up_count", "click_count"):
        expected[key] += 1
    for key in ("mouse_down_modifier_masks", "mouse_up_modifier_masks"):
        masks = expected[key]
        if not isinstance(masks, list):
            raise AssertionError(f"The fixture receipt omitted its {key} list")
        expected[key] = [*masks, 0]
    return expected


def assert_input_refused(error, label, input_kind="mouse"):
    if error is None or error.get("delivered") is not False or error.get("event_posted") is True:
        raise AssertionError(f"{label} did not fail closed before {input_kind} input")


def run_skylight_only_acceptance(mcp, *, fixture_executable, app, suffix, bundle_id, window_ref,
                                 fixture_pid, receipt_path, original_bundle, original_name):
    pointer_observations = []

    def await_receipt(**expected):
        return wait_fixture_receipt(receipt_path, mcp=mcp, bundle_id=bundle_id,
                                    expected_pid=fixture_pid, **expected)

    before = await_receipt(mouse_down=0, mouse_up=0, clicks=0, text="", enters=0)
    first_capture, first_image = capture_fixture_window(
        mcp, bundle_id, window_ref, capture_method="skylight")
    verify_screenshot_marker(fixture_executable, app, suffix, first_capture, first_image)
    first_target = inspect_fixture_target(fixture_executable, app, first_image)
    if first_target["clicked"] or first_target["text_visible"] or first_target["enter_visible"]:
        raise AssertionError("The fresh SkyLight target was not visually empty: "
                             f"clicked={first_target['clicked']}, text_badge={first_target['text_visible']}, "
                             f"enter_badge={first_target['enter_visible']}")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    progress("short path: explicit SkyLight screenshot and independent color marker verified")

    replacement_capture, replacement_image = capture_fixture_window(
        mcp, bundle_id, window_ref, capture_method="skylight")
    verify_screenshot_marker(fixture_executable, app, suffix, replacement_capture, replacement_image)
    replacement_target = inspect_fixture_target(fixture_executable, app, replacement_image)
    _, stale_error = mcp.call("mac_mouse", {
        "action": "click", "x": first_target["x"], "y": first_target["y"],
        "app": bundle_id, "background": True,
        "screenshot_id": first_capture["screenshot_id"], "method": "sky_click",
    })
    if stale_error is None or stale_error.get("code") != "STALE_SCREENSHOT":
        raise AssertionError("The replaced SkyLight screenshot ID was not refused as stale")
    assert_input_refused(stale_error, "Replaced SkyLight screenshot ID")
    if await_receipt(mouse_down=0, mouse_up=0, clicks=0, text="", enters=0) != before:
        raise AssertionError("Stale screenshot rejection changed the fixture receipt")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    if replacement_target["clicked"] or replacement_target["text_visible"] or replacement_target["enter_visible"]:
        raise AssertionError("Replacing the screenshot changed the fixture target")
    # The refused call also ended the replacement screenshot.
    replacement_capture, replacement_image = capture_fixture_window(
        mcp, bundle_id, window_ref, capture_method="skylight")
    verify_screenshot_marker(fixture_executable, app, suffix, replacement_capture, replacement_image)
    replacement_target = inspect_fixture_target(fixture_executable, app, replacement_image)
    progress("stale screenshot ID rejected before any fixture event")

    pointer_before_click = cursor_sample(mcp)
    clicked = require_success(mcp, "mac_mouse", {
        "action": "click", "x": replacement_target["x"], "y": replacement_target["y"],
        "app": bundle_id, "background": True,
        "screenshot_id": replacement_capture["screenshot_id"], "method": "sky_click",
    })
    pointer_after_click = cursor_sample(mcp)
    pointer_observations.append(cursor_motion_report(pointer_before_click, pointer_after_click))
    if clicked.get("method") != "sky_click" or clicked.get("event_posted") is not True \
            or clicked.get("delivered") != "unknown" or clicked.get("verified") is not False:
        raise AssertionError("SkyLight click did not report posted-but-unverified delivery")
    assert_reported_foreground_unchanged(clicked, "SkyLight-only click")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    after_click = await_receipt(mouse_down=1, mouse_up=1, clicks=1,
                                text="", enters=0, focused=True)
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    progress("one SkyLight click reached the fixture responder; cursor and foreground stayed unchanged")

    click_capture, click_image = capture_fixture_window(
        mcp, bundle_id, window_ref, capture_method="skylight")
    verify_screenshot_marker(fixture_executable, app, suffix, click_capture, click_image)
    click_target = inspect_fixture_target(fixture_executable, app, click_image)
    if not click_target["clicked"] or click_target["text_visible"] or click_target["enter_visible"] \
            or after_click.get("click_count") != 1 or after_click.get("focused") is not True:
        raise AssertionError("Fresh SkyLight screenshot/receipt did not prove one focused target click")
    unicode_text = "SkyLight-雪-✓"
    pointer_before_text = cursor_sample(mcp)
    typed, type_error = mcp.call("mac_type_text", {
        "app": bundle_id, "background": True,
        "screenshot_id": click_capture["screenshot_id"],
        "key_method": "sky_key", "text": unicode_text,
    })
    pointer_after_text = cursor_sample(mcp)
    pointer_observations.append(cursor_motion_report(pointer_before_text, pointer_after_text))
    if type_error is not None:
        raise AssertionError(f"SkyLight Unicode input failed: {type_error.get('code')}")
    typed_backend = typed.get("key_method")
    if typed_backend not in {"sky_key", "windowed"} or typed.get("event_posted") is not True \
            or typed.get("delivered") != "unknown" or typed.get("verified") is not False:
        raise AssertionError("SkyLight Unicode input did not report a supported posted-but-unverified backend")
    assert_reported_foreground_unchanged(typed, "SkyLight-only Unicode input")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    text_receipt = await_receipt(mouse_down=1, mouse_up=1, clicks=1,
                                 text=unicode_text, enters=0, focused=True)
    if text_receipt.get("click_count") != 1:
        raise AssertionError("The Unicode receipt did not remain attached to the original clicked responder")
    progress(f"one Unicode input via {typed_backend} matched the original responder receipt exactly")

    text_capture, text_image = capture_fixture_window(
        mcp, bundle_id, window_ref, capture_method="skylight")
    verify_screenshot_marker(fixture_executable, app, suffix, text_capture, text_image)
    text_target = inspect_fixture_target(fixture_executable, app, text_image)
    if not text_target["clicked"] or not text_target["text_visible"] or text_target["enter_visible"]:
        raise AssertionError("Fresh SkyLight screenshot did not show the exact Unicode marker before Enter")
    pointer_before_enter = cursor_sample(mcp)
    entered = require_success(mcp, "mac_key", {
        "app": bundle_id, "background": True,
        "screenshot_id": text_capture["screenshot_id"],
        "key_method": "sky_key", "key": "enter",
    })
    pointer_after_enter = cursor_sample(mcp)
    pointer_observations.append(cursor_motion_report(pointer_before_enter, pointer_after_enter))
    enter_backend = entered.get("key_method")
    if enter_backend not in {"sky_key", "windowed"} or entered.get("event_posted") is not True \
            or entered.get("delivered") != "unknown" or entered.get("verified") is not False:
        raise AssertionError("SkyLight Enter did not report a supported posted-but-unverified backend")
    assert_reported_foreground_unchanged(entered, "SkyLight-only Enter")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    final_receipt = await_receipt(mouse_down=1, mouse_up=1, clicks=1,
                                  text=unicode_text, enters=1, focused=True)
    if final_receipt.get("click_count") != 1 or final_receipt.get("enter_count") != 1:
        raise AssertionError("The original fixture responder did not receive exactly one click and Enter")

    final_capture, final_image = capture_fixture_window(
        mcp, bundle_id, window_ref, capture_method="skylight")
    verify_screenshot_marker(fixture_executable, app, suffix, final_capture, final_image)
    final_target = inspect_fixture_target(fixture_executable, app, final_image)
    if not final_target["clicked"] or not final_target["text_visible"] or not final_target["enter_visible"]:
        raise AssertionError("Final SkyLight screenshot did not confirm click, Unicode text, and Enter")
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    pointer_report = ", ".join(pointer_observations)
    progress(f"PASS: SkyLight capture and one targeted click, Unicode input via {typed_backend}, and Enter via {enter_backend} reached the isolated fixture; pointer samples: {pointer_report}")


def run_focus_visual_contract():
    if not BUILD_ROOT.is_dir():
        raise SystemExit("The project .build directory is missing")
    suffix = uuid.uuid4().hex
    bundle_id = f"tw.com.eaman.MacControlTest.focuscontract.{suffix}"
    with tempfile.TemporaryDirectory(prefix="background-focus-contract-", dir=BUILD_ROOT) as temp_name:
        folder = Path(temp_name)
        app, executable = build_fixture(
            folder, bundle_id, suffix, ax_opaque=True,
            focus_visual_scenario="unfocused_blinking")
        with (app / "Contents" / "Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        if info.get("MACCONTROLFixtureFocusVisualScenario") != "unfocused_blinking":
            raise AssertionError("The app bundle did not retain its opt-in focus-line scenario")
        result = subprocess.run(
            [str(executable), "--focus-visual-contract"], cwd=ROOT,
            text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True,
        )
        try:
            report = json.loads(result.stdout)
        except json.JSONDecodeError as error:
            raise AssertionError(f"Fixture returned invalid focus contract JSON: {error}") from None

    scenarios = report.get("scenarios")
    if not isinstance(scenarios, dict) or set(scenarios) != {
            "focused_blinking", "unfocused_static", "unfocused_blinking"}:
        raise AssertionError("The fixture did not return all three controlled focus-line scenarios")
    focused = scenarios["focused_blinking"]
    static = scenarios["unfocused_static"]
    unfocused = scenarios["unfocused_blinking"]
    if focused.get("line_pixel_series") != [True, False, True, False] \
            or unfocused.get("line_pixel_series") != focused.get("line_pixel_series"):
        raise AssertionError("Focused and unfocused blinking scenarios did not have identical line pixels over time")
    if focused.get("first_responder_is_target") is not True \
            or unfocused.get("first_responder_is_target") is not False:
        raise AssertionError("Identical blinking pixels did not correspond to different responder ground truth")
    if static.get("line_pixel_series") != [True, True, True, True] \
            or static.get("first_responder_is_target") is not False:
        raise AssertionError("The unfocused static-line control scenario is invalid")
    if any(scenario.get("window_is_key") is not False for scenario in scenarios.values()):
        raise AssertionError("The focus-line scenarios did not preserve their non-key-window ground truth")
    if report.get("same_pixel_changes_with_different_focus_truth") is not True:
        raise AssertionError("The contract did not demonstrate that pixel changes alone cannot establish focus")
    required_receipt_fields = {
        "first_responder_is_target", "window_is_key", "mouse_down_count", "mouse_up_count",
        "click_count", "mouse_down_modifier_masks", "mouse_up_modifier_masks",
        "receiver_mouse_gesture_events", "mouse_hold_durations_seconds",
        "receiver_key_down_count", "receiver_key_up_count", "receiver_key_hold_durations",
        "text_input_event_count", "text",
        "initial_responder_set_request_succeeded",
    }
    if not required_receipt_fields.issubset(set(report.get("receipt_ground_truth_fields", []))):
        raise AssertionError("The fixture contract omitted independent responder, key-window, or input receipt fields")

    # Connect the fixture's controlled line-pixel series to the exact pure pixel
    # classifiers used by the app-compatibility harness. These are deterministic
    # one-channel crops; this contract does not capture or inspect a desktop image.
    sys.path.insert(0, str(ROOT / "tests"))
    from argparse import Namespace
    from types import SimpleNamespace
    from unittest.mock import patch

    import test_app_compatibility as app_compatibility
    import test_app_compatibility_contract as app_compatibility_contract

    surface = {"width": 32, "height": 32}
    field = {"region": {"x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0}}
    focus_point = (0.5, 0.5)

    def synthetic_crop(line_visible, crop_field=field, crop_surface=surface,
                       crop_focus_point=focus_point):
        left, top, width, height = app_compatibility.crop_pixel_dimensions(crop_field, crop_surface)
        pixels = bytearray([224] * (width * height))
        if line_visible:
            column = round(crop_focus_point[0] * crop_surface["width"]) - left
            center_row = round(crop_focus_point[1] * crop_surface["height"]) - top
            run_length = min(height, max(5, math.ceil(height * 0.36)))
            row_start = max(0, min(height - run_length, center_row - run_length // 2))
            for row in range(row_start, row_start + run_length):
                pixels[row * width + column] = 24
        return width, height, bytes(pixels)

    route_stub_for_geometry = app_compatibility_contract.VisualRunStub(
        "empty", caret_pixel_change_visible=False, app_name="wechat")
    route_ocr_for_geometry = app_compatibility_contract.FakeVisualOCR(route_stub_for_geometry)
    route_observations = route_ocr_for_geometry.recognize(b"visual-frame-1")[2]
    route_surface = {"width": 1000, "height": 800}
    route_field = app_compatibility.visual_field_region(
        route_observations, app_compatibility.APPS["wechat"]["labels"])
    _, _, route_focus_point = app_compatibility.visual_focus_click_point(
        route_field["anchor"], route_field, route_surface)

    class FixtureScenarioOCR(app_compatibility_contract.FakeVisualOCR):
        def __init__(self, stub, scenario_crops):
            super().__init__(stub)
            self.scenario_crops = scenario_crops

        def grayscale_crop(self, image_data, region, surface, *, timeout=25):
            frame_number = int(image_data.decode().rsplit("-", 1)[1])
            if frame_number <= len(self.scenario_crops):
                return self.scenario_crops[frame_number - 1]
            return super().grayscale_crop(image_data, region, surface, timeout=timeout)

    def run_fake_app_compatibility_route(scenario_crops):
        stub = app_compatibility_contract.VisualRunStub(
            "empty", caret_pixel_change_visible=False, app_name="wechat")
        stub.capture_method = "screen_capture_kit"
        args = Namespace(
            app="wechat", route="visual", window_state="visible", baseline_pixels=(1000, 800),
            app_version=None, mcp_server=str(ROOT / ".build" / "mac-control-mcp"),
            output=None, window_id=None, click_method=None, wait_after_ms=None,
            diagnose_focus=False, diagnose_wechat_ocr=False,
        )
        with (patch.object(app_compatibility, "exact_app_version", return_value="4.2.1"),
              patch.object(app_compatibility.subprocess, "run",
                           return_value=SimpleNamespace(stdout="26.0")),
              patch.object(app_compatibility, "MCPClient", return_value=stub),
              patch.object(app_compatibility, "LocalVisionOCR",
                           side_effect=lambda: FixtureScenarioOCR(stub, scenario_crops))):
            result, exit_status = app_compatibility.run(args)
        return result, exit_status, stub

    classifier_evidence = {}
    for scenario_name in ("focused_blinking", "unfocused_static", "unfocused_blinking"):
        scenario = scenarios[scenario_name]
        series = scenario.get("line_pixel_series")
        if not isinstance(series, list) or not series or any(type(value) is not bool for value in series):
            raise AssertionError(f"The fixture returned invalid line pixels for {scenario_name}")
        frame_count = app_compatibility.FOCUS_BLINK_MAX_CAPTURE_COUNT
        expanded_series = [series[index % len(series)] for index in range(frame_count)]
        crops = [synthetic_crop(line_visible) for line_visible in expanded_series]
        candidate_observations = [
            app_compatibility.visual_focus_caret_candidate_visible(
                crop, field, surface, focus_point)
            for crop in crops
        ]
        if candidate_observations != expanded_series:
            raise AssertionError(
                f"The caret-pixel classifier did not reproduce fixture scenario {scenario_name}")

        pixel_delta_candidate = app_compatibility.visual_focus_caret_pixel_delta_candidate(
            crops[0], crops[1], field, surface, focus_point)
        blink_summary = app_compatibility.visual_focus_blink_summary(
            candidate_observations, complete=True)
        visible_only_status = app_compatibility.classify_visual_focus_evidence(
            any(candidate_observations), independent_indicator_verified=False)
        delta_status = app_compatibility.classify_visual_focus_evidence(
            pixel_delta_candidate, independent_indicator_verified=False)
        if visible_only_status == "verified" or delta_status == "verified":
            raise AssertionError(
                f"Caret pixels alone incorrectly proved focus for {scenario_name}")
        route_crops = [
            synthetic_crop(line_visible, route_field, route_surface, route_focus_point)
            for line_visible in series[:2]
        ]
        route_result, route_status, route_stub = run_fake_app_compatibility_route(route_crops)
        if route_status != 1 or route_result.get("overall") != "failed":
            raise AssertionError(
                f"The app-compatibility route did not fail closed for {scenario_name}")
        expected_route_status = ("caret_pixel_candidate_only" if pixel_delta_candidate
                                 else "no_supported_signal")
        if route_result.get("visual_evidence", {}).get("focus_proof_status") != expected_route_status \
                or route_result.get("visual_evidence", {}).get("focus_proof_status") == "verified":
            raise AssertionError(
                f"The app-compatibility route misclassified candidate-only pixels for {scenario_name}")
        route_input_counts = route_result.get("input_counts", {})
        if any(route_input_counts.get(action) != 0 for action in ("type", "enter", "send")):
            raise AssertionError(
                f"The fail-closed app-compatibility route dispatched type/Enter/send for {scenario_name}")
        route_actions = [arguments.get("action") for name, arguments in route_stub.calls
                         if name == "mac_computer_use"]
        if route_actions != ["screenshot", "click"]:
            raise AssertionError(
                f"The fake route made an unexpected action for {scenario_name}: {route_actions}")
        classifier_evidence[scenario_name] = {
            "candidate_observations": candidate_observations,
            "pixel_delta_candidate": pixel_delta_candidate,
            "blink_summary": blink_summary,
            "visible_only_status": visible_only_status,
            "delta_status": delta_status,
            "route_focus_status": expected_route_status,
            "route_type_count": route_input_counts.get("type"),
            "route_enter_count": route_input_counts.get("enter"),
            "route_send_count": route_input_counts.get("send"),
        }

    if classifier_evidence["focused_blinking"] != classifier_evidence["unfocused_blinking"]:
        raise AssertionError(
            "Focused and unfocused blinking scenarios did not yield identical classifier evidence")
    if classifier_evidence["focused_blinking"]["blink_summary"] != "alternating_caret_like_pixels" \
            or classifier_evidence["focused_blinking"]["pixel_delta_candidate"] is not True:
        raise AssertionError("The blinking fixture controls did not produce the expected pixel candidate pattern")
    if classifier_evidence["unfocused_static"]["blink_summary"] != "steady_caret_like_pixels" \
            or classifier_evidence["unfocused_static"]["blink_summary"] == "alternating_caret_like_pixels" \
            or classifier_evidence["unfocused_static"]["pixel_delta_candidate"] is not False:
        raise AssertionError("The static unfocused control was misclassified as an alternating blink")
    if any(evidence["visible_only_status"] != "caret_pixel_candidate_only"
           for evidence in classifier_evidence.values()):
        raise AssertionError("Visible caret-like pixels did not remain candidate-only evidence")

    run_focus_receipt_wait_contract()
    source = Path(__file__).read_text(encoding="utf-8")
    tree = ast.parse(source, filename=str(__file__))
    acceptance = next((node for node in tree.body
                       if isinstance(node, ast.FunctionDef) and node.name == "run_computer_use_acceptance"), None)
    if acceptance is None:
        raise AssertionError("The opt-in computer-use acceptance function is missing")
    acceptance_source = ast.get_source_segment(source, acceptance) or ""
    required_input_assertions = (
        'initial.get("keyboard_ready") is not False',
        '"type", screenshot_id=initial["screenshot_id"]',
        'ordinary_type_error.get("code") != "FOCUS_LOST"',
        '"type", screenshot_id=clicked["screenshot_id"]',
        'consumed_token_error.get("code") != "STALE_SCREENSHOT"',
        'type_receipt.get("receiver_key_down_count") != 1',
        'type_receipt.get("text_input_event_count") != 1',
        'type_receipt.get("text") != unicode_text',
        '"drag", screenshot_id=gesture_capture["screenshot_id"]',
        'path=drag_path',
        '"click", screenshot_id=dragged["screenshot_id"]',
        'hold_ms=gesture_hold_ms',
        '"key", screenshot_id=held_clicked["screenshot_id"]',
        'assert_receiver_drag_receipt(',
        'held_key_text = held_click_receipt["text"] + " "',
        '"receiver_key_down_count": held_click_receipt["receiver_key_down_count"] + 1',
        '"receiver_key_up_count": held_click_receipt["receiver_key_up_count"] + 1',
        '"text_input_event_count": held_click_receipt["text_input_event_count"] + 1',
        '"receiver_key_hold_duration_count"',
        'key_code=49',
    )
    if any(assertion not in acceptance_source for assertion in required_input_assertions):
        raise AssertionError("The opt-in input acceptance lost a screenshot readiness, token, gesture, or receiver assertion")
    if "observed_keyboard_events" in acceptance_source:
        raise AssertionError("The held-key acceptance must use unbounded receiver counts, not the capped keyboard event log")
    waiter = next((node for node in tree.body
                   if isinstance(node, ast.FunctionDef) and node.name == "wait_focus_visual_receipt"), None)
    waiter_source = ast.get_source_segment(source, waiter) if waiter is not None else ""
    if any(assertion not in (waiter_source or "") for assertion in (
            "deadline = time.monotonic() + timeout",
            'latest.get("window_exists") is True',
            'latest.get("initial_responder_set_request_succeeded") is True',
            'latest.get("first_responder_is_target") is expected_responder',
            "Initial focus receipt did not settle within the bounded wait:",
    )):
        raise AssertionError("The focus receipt waiter lost its bounded initialization convergence check")
    print("PASS: fixture ground truth connects to the app-compatibility pixel classifiers; "
          "focused and unfocused blinking evidence matches, static control does not blink, "
          "caret pixels remain unverified, and type/Enter/send=0")
    return 0


def wait_focus_visual_receipt(path, scenario, expected_responder, *, line_visible=None, timeout=8):
    deadline = time.monotonic() + timeout
    latest = None
    observed = None
    while time.monotonic() < deadline:
        try:
            latest = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            latest = None
        if isinstance(latest, dict):
            observed = {key: latest.get(key) for key in (
                "focus_line_scenario", "window_exists", "fixture_window_number", "window_is_visible",
                "initial_responder_set_request_succeeded", "first_responder_is_target", "window_is_key",
                "app_is_active", "focus_line_visible", "mouse_down_count", "mouse_up_count",
                "click_count", "receiver_key_down_count", "text_input_event_count", "text",
            )}
            if latest.get("app_is_active") is True:
                raise AssertionError("Focus visual preflight stopped: the fixture became the active app")
            if any(latest.get(key) not in (None, 0) for key in (
                    "mouse_down_count", "mouse_up_count", "click_count", "receiver_key_down_count",
                    "text_input_event_count")) or latest.get("text") not in (None, ""):
                raise AssertionError("Focus visual preflight stopped: unexpected fixture input was received")

            initialized = latest.get("focus_line_scenario") == scenario \
                and latest.get("window_exists") is True \
                and isinstance(latest.get("fixture_window_number"), int) \
                and latest.get("fixture_window_number", 0) > 0 \
                and latest.get("window_is_visible") is True \
                and latest.get("initial_responder_set_request_succeeded") is True \
                and isinstance(latest.get("window_is_key"), bool) \
                and isinstance(latest.get("focus_line_visible"), bool)
            if initialized and latest.get("first_responder_is_target") is expected_responder \
                    and (line_visible is None or latest.get("focus_line_visible") is line_visible):
                return latest
        time.sleep(0.05)
    raise AssertionError("Initial focus receipt did not settle within the bounded wait: " + json.dumps({
        "expected_scenario": scenario,
        "expected_first_responder_is_target": expected_responder,
        "expected_focus_line_visible": line_visible,
        "last_receipt": observed,
    }, sort_keys=True))


def run_focus_receipt_wait_contract():
    if not BUILD_ROOT.is_dir():
        raise SystemExit("The project .build directory is missing")
    with tempfile.TemporaryDirectory(prefix="focus-receipt-wait-contract-", dir=BUILD_ROOT) as temp_name:
        path = Path(temp_name) / "fixture-receipt.json"
        initial = {
            "focus_line_scenario": "focused_blinking", "window_exists": False,
            "fixture_window_number": 0, "window_is_visible": False,
            "initial_responder_set_request_succeeded": None,
            "first_responder_is_target": False, "window_is_key": False,
            "app_is_active": False, "focus_line_visible": True,
            "mouse_down_count": 0, "mouse_up_count": 0, "click_count": 0,
            "receiver_key_down_count": 0, "text_input_event_count": 0, "text": "",
        }
        settled = {
            **initial, "window_exists": True, "fixture_window_number": 91,
            "window_is_visible": True, "initial_responder_set_request_succeeded": True,
            "first_responder_is_target": True,
        }
        path.write_text(json.dumps(initial), encoding="utf-8")

        def publish_settled_receipt():
            time.sleep(0.1)
            path.write_text(json.dumps(settled), encoding="utf-8")

        writer = threading.Thread(target=publish_settled_receipt, daemon=True)
        writer.start()
        received = wait_focus_visual_receipt(path, "focused_blinking", True, timeout=2)
        writer.join(timeout=1)
        if received.get("first_responder_is_target") is not True:
            raise AssertionError("The focus receipt waiter did not accept the settled responder state")

        stale = {**settled, "first_responder_is_target": False}
        path.write_text(json.dumps(stale), encoding="utf-8")
        try:
            wait_focus_visual_receipt(path, "focused_blinking", True, timeout=0.1)
        except AssertionError as error:
            if "Initial focus receipt did not settle within the bounded wait" not in str(error) \
                    or '"first_responder_is_target": false' not in str(error):
                raise AssertionError("A fixed timeout did not include the last receipt ground truth") from None
        else:
            raise AssertionError("The focus receipt waiter accepted a settled but incorrect responder state")


def run_focus_visual_gui_acceptance(mcp, *, fixture_executable, app, suffix, bundle_id,
                                    fixture_pid, receipt_path, original_bundle, original_name,
                                    scenario):
    expected_responder = scenario == "focused_blinking"
    receipt = wait_focus_visual_receipt(receipt_path, scenario, expected_responder)
    assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

    def capture(label):
        receipt_before = wait_focus_visual_receipt(receipt_path, scenario, expected_responder)
        cursor_before = cursor_sample(mcp)
        metadata, image, error = computer_use_request(
            mcp, bundle_id, "screenshot", background=True, full_resolution=True)
        cursor_after = cursor_sample(mcp)
        if error is not None:
            raise AssertionError(f"Focus visual {label} screenshot failed: {error.get('code')}: {error.get('message')}")
        if metadata.get("pid") != fixture_pid or metadata.get("keyboard_ready") is not False:
            raise AssertionError("A focus visual screenshot changed process identity or authorized keyboard input")
        if cursor_before is None or cursor_after != cursor_before:
            raise AssertionError("A screenshot-only focus visual step moved the pointer or lost cursor state")
        if metadata.get("foreground_app_before") != original_name \
                or metadata.get("foreground_app_after") != original_name \
                or metadata.get("foreground_changed") is not False:
            raise AssertionError("A focus visual screenshot changed or failed to confirm the foreground app")
        target = assert_computer_use_frame(
            fixture_executable, app, suffix, metadata, image, fixture_pid=fixture_pid)
        receipt_after = wait_focus_visual_receipt(receipt_path, scenario, expected_responder)
        if target["focus_line_visible"] not in {
                receipt_before.get("focus_line_visible"), receipt_after.get("focus_line_visible")}:
            raise AssertionError("The focus-line pixel sample did not match the receiver receipt")
        if target["clicked"] or target["text_visible"] or target["enter_visible"]:
            raise AssertionError("A focus visual screenshot shows unexpected input state")
        assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
        return metadata, target, receipt_after

    first_capture, first_target, _ = capture("initial")
    if scenario == "unfocused_static" and not first_target["focus_line_visible"]:
        raise AssertionError("The controlled static line was not visible in the initial image")

    if scenario == "unfocused_static":
        time.sleep(0.6)
        wait_focus_visual_receipt(receipt_path, scenario, False, line_visible=True)
        second_capture, second_target, _ = capture("static control")
        if second_capture.get("screenshot_id") == first_capture.get("screenshot_id") \
                or not second_target["focus_line_visible"]:
            raise AssertionError("The unfocused static control did not retain its line in a fresh screenshot")
    else:
        second_capture = None
        second_target = None
        for _ in range(8):
            time.sleep(0.3)
            capture_metadata, capture_target, _ = capture("blinking")
            if capture_target["focus_line_visible"] != first_target["focus_line_visible"]:
                second_capture, second_target = capture_metadata, capture_target
                break
        if second_capture is None or second_target is None \
                or second_capture.get("screenshot_id") == first_capture.get("screenshot_id"):
            raise AssertionError("The blinking line did not produce a distinct pixel state in a fresh screenshot")

    progress(f"PASS: {scenario} rendered verified focus-line pixels; receipt separately reports responder, key-window, and zero input")
    return 0


def main():
    if sys.argv[1:] == ["--focus-visual-contract"]:
        return run_focus_visual_contract()
    if sys.argv[1:]:
        raise SystemExit("Supported argument: --focus-visual-contract")
    if os.environ.get("MACCONTROL_RUN_BACKGROUND_GUI") != "1":
        print("SKIP: GUI acceptance is opt-in; use --focus-visual-contract for the no-GUI test")
        return 0
    if os.environ.get("MACCONTROL_BACKGROUND_GUI_USER_IDLE") != "1":
        raise SystemExit("Before a GUI run, confirm the desktop is idle and set MACCONTROL_BACKGROUND_GUI_USER_IDLE=1")
    skylight_only_value = os.environ.get("MACCONTROL_FIXTURE_SKYLIGHT_ONLY", "0")
    if skylight_only_value not in {"0", "1"}:
        raise SystemExit("MACCONTROL_FIXTURE_SKYLIGHT_ONLY must be '0' or '1'")
    skylight_only = skylight_only_value == "1"
    computer_use_only_value = os.environ.get("MACCONTROL_FIXTURE_COMPUTER_USE_ONLY", "0")
    if computer_use_only_value not in {"0", "1"}:
        raise SystemExit("MACCONTROL_FIXTURE_COMPUTER_USE_ONLY must be '0' or '1'")
    computer_use_only = computer_use_only_value == "1"
    focus_visual_scenario = os.environ.get("MACCONTROL_FIXTURE_FOCUS_VISUAL_SCENARIO")
    supported_focus_scenarios = {"focused_blinking", "unfocused_static", "unfocused_blinking"}
    if focus_visual_scenario is not None and focus_visual_scenario not in supported_focus_scenarios:
        raise SystemExit("MACCONTROL_FIXTURE_FOCUS_VISUAL_SCENARIO must name a supported scenario")
    if focus_visual_scenario is not None and not computer_use_only:
        raise SystemExit("Focus-line GUI mode requires MACCONTROL_FIXTURE_COMPUTER_USE_ONLY=1")
    if skylight_only and computer_use_only:
        raise SystemExit("Choose either the SkyLight-only or AX-opaque computer-use acceptance")
    server = os.environ.get("MAC_CONTROL_SERVER")
    if not server or not Path(server).is_file():
        raise SystemExit("Set MAC_CONTROL_SERVER to the freshly built MCP server executable")
    if not BUILD_ROOT.is_dir():
        raise SystemExit("The project .build directory is missing")
    if not LSREGISTER.is_file():
        raise SystemExit("The system Launch Services unregister utility is unavailable; refusing to register a temporary fixture")

    suffix = uuid.uuid4().hex
    window_mode = os.environ.get("MACCONTROL_FIXTURE_WINDOW_MODE", "window").strip().lower()
    if window_mode not in {"window", "panel"}:
        raise SystemExit("MACCONTROL_FIXTURE_WINDOW_MODE must be 'window' or 'panel'")
    bundle_id = f"{FIXTURE_BUNDLE_ID_PREFIX}{suffix}"
    with tempfile.TemporaryDirectory(prefix="background-input-fixture-", dir=BUILD_ROOT) as temp_name:
        folder = Path(temp_name)
        app, fixture_executable = build_fixture(
            folder, bundle_id, suffix, ax_opaque=computer_use_only,
            focus_visual_scenario=focus_visual_scenario)
        stop_path = folder / "stop-fixture"
        mcp = None
        fixture_pid = None
        registered = False
        launch_attempted = False
        cursor_observations = []
        try:
            mcp = MCPStdio(server)
            mcp.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                        "clientInfo": {"name": "background-input-fixture", "version": "1"}})
            mcp.notify("notifications/initialized")
            approve_before_launch(mcp, bundle_id)
            wait_until_left_alone(mcp, still_seconds=32)

            # Record a known front app before registering or launching the isolated fixture.
            baseline = require_success(mcp, "mac_status", {})
            if desktop_session_missing(baseline):
                raise AssertionError(NO_DESKTOP_SESSION)
            if baseline.get("screen_locked") or baseline.get("curtain_state") != "off":
                raise AssertionError("Unlock the Mac and turn off Screen Curtain before this GUI regression")
            if not baseline.get("screen_recording") or not baseline.get("accessibility"):
                raise AssertionError("Screen Recording and system Accessibility trust must already be granted; this test never requests permissions")
            if baseline.get("display_available") is False:
                raise AssertionError("A desktop display is not available for the opt-in GUI regression")
            cursor_before = cursor_sample(mcp)
            time.sleep(0.25)
            cursor_after = cursor_sample(mcp)
            if cursor_before is None or cursor_after != cursor_before:
                raise AssertionError("The cursor was not stable during GUI preflight; stopping before fixture launch")
            original_bundle = baseline.get("frontmost_bundle_id")
            original_name = baseline.get("frontmost_app")
            if not original_bundle or not original_name or original_bundle == bundle_id:
                raise AssertionError("A known non-fixture foreground app is required before launch")
            progress("idle desktop attested; display, permissions, stable cursor, and original foreground confirmed")
            progress(f"using {window_mode} fixture window mode")
            existing = require_success(mcp, "mac_list_apps", {})
            if any(item.get("bundle_id") == bundle_id for item in existing.get("apps", [])):
                raise AssertionError("The unique test bundle ID was already running before the fixture launch")

            # Register only this UUID-scoped temporary app. The same operation unregisters it in finally.
            subprocess.run([str(fixture_executable), "--register"], cwd=app, check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            registered = True
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

            launch_attempted = True
            fixture_pid, used_launch_fallback = launch_fixture_with_app_not_found_fallback(
                mcp, app=app, bundle_id=bundle_id,
                original_bundle=original_bundle, original_name=original_name,
                baseline_cursor=cursor_before,
            )
            if not used_launch_fallback:
                # A second call omits background to verify the default path for an already-running app.
                reused = require_success(mcp, "mac_launch_app", {"bundle_id": bundle_id})
                if reused.get("launched") is not False or reused.get("pid") != fixture_pid \
                        or reused.get("active") is not False:
                    raise AssertionError("Default background launch did not reuse the same non-active fixture process")
            apps = [item for item in require_success(mcp, "mac_list_apps", {}).get("apps", [])
                    if item.get("bundle_id") == bundle_id]
            if len(apps) != 1 or apps[0].get("pid") != fixture_pid or apps[0].get("active"):
                raise AssertionError("mac_list_apps did not report exactly the background fixture process")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            if used_launch_fallback:
                if cursor_sample(mcp) != cursor_before:
                    raise AssertionError("The cursor changed before fixture acceptance could begin")
                progress("mac_launch_app cold launch returned APP_NOT_FOUND; open -g -n launched the exact temporary fixture bundle; mac_launch_app cold launch and reuse were not validated")
            else:
                progress("mac_launch_app cold launch and existing-process reuse confirmed")

            receipt_path = folder / "fixture-receipt.json"
            if focus_visual_scenario is not None:
                run_focus_visual_gui_acceptance(
                    mcp, fixture_executable=fixture_executable, app=app, suffix=suffix,
                    bundle_id=bundle_id, fixture_pid=fixture_pid, receipt_path=receipt_path,
                    original_bundle=original_bundle, original_name=original_name,
                    scenario=focus_visual_scenario,
                )
                return 0
            if computer_use_only:
                run_computer_use_acceptance(
                    mcp, fixture_executable=fixture_executable, app=app, suffix=suffix,
                    bundle_id=bundle_id, fixture_pid=fixture_pid, receipt_path=receipt_path,
                    original_bundle=original_bundle, original_name=original_name,
                )
                return 0

            title = f"Codex Background Input Fixture {suffix}"
            window_list = None
            windows = []
            discovery_deadline = time.monotonic() + 15
            while time.monotonic() < discovery_deadline:
                window_list = require_success(mcp, "mac_window", {"action": "list", "app": bundle_id})
                if window_list.get("complete") is not True:
                    time.sleep(0.25)
                    continue
                windows = [window for window in window_list.get("windows", []) if window.get("title") == title]
                if len(windows) > 1:
                    break
                if len(windows) == 1:
                    break
                time.sleep(0.25)
            if len(windows) != 1:
                listed_windows = window_list.get("windows", []) if isinstance(window_list, dict) else []
                title_equal = any(item.get("title") == title for item in listed_windows)
                try:
                    running_apps = require_success(mcp, "mac_list_apps", {}).get("apps", [])
                except AssertionError:
                    running_apps = []
                pid_matches = [item for item in running_apps
                               if item.get("bundle_id") == bundle_id and item.get("pid") == fixture_pid]
                fallback_window, ax_window_match_count, ax_window_complete = \
                    find_fixture_ax_window_ref(mcp, bundle_id, title)
                try:
                    fixture_receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
                except (OSError, json.JSONDecodeError):
                    fixture_receipt = {}
                diagnostics = {
                    "window_listing_count": len(listed_windows),
                    "title_equality": title_equal,
                    "pid_match": len(pid_matches) == 1,
                    "fixture_owned_receipt_exists": receipt_path.is_file(),
                    "fixture_window_number": fixture_receipt.get("fixture_window_number"),
                    "window_is_visible": fixture_receipt.get("window_is_visible"),
                    "window_is_on_active_space": fixture_receipt.get("window_is_on_active_space"),
                    "ax_window_match_count": ax_window_match_count,
                    "ax_window_search_complete": ax_window_complete,
                }
                if len(windows) > 1:
                    raise AssertionError(f"Fixture window list returned duplicate exact titles; diagnostics={diagnostics!r}")
                if len(windows) == 0 and fallback_window is not None:
                    windows = [fallback_window]
                    progress(f"window list omitted its exact title; scoped AXWindow recovery confirmed one ref: {diagnostics!r}")
                else:
                    completeness = window_list.get("complete") if isinstance(window_list, dict) else None
                    diagnostics["window_list_complete"] = completeness is True
                    raise AssertionError(f"No unique fixture window was discoverable; diagnostics={diagnostics!r}")
            # mac_window's ref belongs to the observation that found the window. Keep a resolver
            # instead, so each later tree or screenshot uses a ref from the latest AX search.
            window_ref = lambda: current_fixture_window_ref(mcp, bundle_id, title)
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("background launch, reuse, app list, and window discovery confirmed")

            if skylight_only:
                run_skylight_only_acceptance(
                    mcp, fixture_executable=fixture_executable, app=app, suffix=suffix,
                    bundle_id=bundle_id, window_ref=window_ref, fixture_pid=fixture_pid,
                    receipt_path=receipt_path, original_bundle=original_bundle,
                    original_name=original_name,
                )
                return 0

            field_a_label = f"Codex fixture input A {suffix}"
            field_b_label = f"Codex fixture input B {suffix}"
            # Read the initial state before any control searches. Each AX observation can replace
            # the previous snapshot, so later operations reacquire both root and control refs.
            before = window_tree(mcp, bundle_id, window_ref)
            if find_tree_value(before.get("tree"), field_b_label) not in ("", None):
                raise AssertionError("Fixture input B was not empty before the wrong-field check")
            focus_before_set = focused_element(mcp, bundle_id)
            if has_label(focus_before_set, field_b_label):
                raise AssertionError("Input B was focused before the nonfocused-field AX set_value check")
            a_focused_before_set = has_label(focus_before_set, field_a_label)

            # An app-named AX action defaults to background mode. Set field B directly through AX,
            # then read it independently while checking that the foreground process stayed unchanged.
            ax_set = require_success_with_fresh_ref(
                mcp, "mac_ax_action", {"app": bundle_id, "action": "set_value", "value": "AX-SET-VALUE"},
                field_b_label, "AXTextField")
            if ax_set.get("delivered") is not True or ax_set.get("verified") is not True:
                raise AssertionError("Background AX set_value did not verify field B's requested value")
            if ax_set.get("foreground_app_before") != original_name or ax_set.get("foreground_app_after") != original_name \
                    or ax_set.get("foreground_changed") is not False:
                raise AssertionError("Background AX set_value did not report the unchanged foreground app")
            after_ax_set = window_tree(mcp, bundle_id, window_ref)
            if find_tree_value(after_ax_set.get("tree"), field_b_label) != "AX-SET-VALUE":
                raise AssertionError("Independent Accessibility read-back did not show the nonfocused field value")
            focus_after_set = focused_element(mcp, bundle_id)
            if has_label(focus_after_set, field_b_label):
                raise AssertionError("Background AX set_value changed focus to input B")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            a_focused_after_set = has_label(focus_after_set, field_a_label)
            if a_focused_before_set == a_focused_after_set:
                focus_report = "input A focus was reported before and after" if a_focused_before_set else "input A not reported focused before or after"
            else:
                focus_report = "input A focus report changed during set_value"
            progress(f"background AX set_value/read-back for field B confirmed; {focus_report}")

            # Direct background AX toggle actions run before any keyboard operation. Read each result
            # independently, then restore the off state so the screenshot-coordinate click has its own effect.
            toggle_label = f"Codex fixture toggle {suffix}"
            pressed_ax = require_success_with_fresh_ref(
                mcp, "mac_ax_action", {"app": bundle_id, "action": "press"}, toggle_label, "AXCheckBox")
            if pressed_ax.get("delivered") is not True or pressed_ax.get("verified") is not False:
                raise AssertionError("Direct background AX press did not report AX delivery without inventing state verification")
            checked_tree = window_tree(mcp, bundle_id, window_ref)
            if str(find_tree_value(checked_tree.get("tree"), f"Codex fixture toggle {suffix}")).lower() not in {"1", "true"}:
                raise AssertionError("Independent read-back after direct background AX press did not show the checkbox on")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            unchecked = require_success_with_fresh_ref(
                mcp, "mac_ax_action", {"app": bundle_id, "action": "uncheck"}, toggle_label, "AXCheckBox")
            if unchecked.get("delivered") is not True or unchecked.get("verified") is not True:
                raise AssertionError("Direct background AX uncheck did not verify the checkbox state")
            unchecked_tree = window_tree(mcp, bundle_id, window_ref)
            if str(find_tree_value(unchecked_tree.get("tree"), f"Codex fixture toggle {suffix}")).lower() not in {"0", "false"}:
                raise AssertionError("Direct background AX uncheck did not restore the fixture checkbox")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("direct background AX press/read-back and uncheck restoration confirmed")

            # A mismatched expected ref must fail before any event is posted and leave B untouched.
            _, mismatch = call_with_fresh_ref(
                mcp, "mac_type_text", {"app": bundle_id, "background": True,
                                        "text": "MUST_NOT_APPEAR"},
                field_b_label, "AXTextField", ref_key="field")
            if mismatch is None or mismatch.get("code") != "FOCUS_LOST" or mismatch.get("delivered") is not False \
                    or "event_posted" in mismatch:
                raise AssertionError("A wrong field ref did not fail closed before dispatch")
            after_mismatch = window_tree(mcp, bundle_id, window_ref)
            if find_tree_value(after_mismatch.get("tree"), field_b_label) != "AX-SET-VALUE":
                raise AssertionError("The wrong-field request changed fixture input B")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("wrong-field request refused before dispatch")

            keyboard_dispatched = False
            if has_label(focused_element(mcp, bundle_id), field_a_label):
                typed, type_error = call_with_fresh_ref(
                    mcp, "mac_type_text", {"app": bundle_id, "background": True,
                                            "text": "BG-FIXTURE-OK"},
                    field_a_label, "AXTextField", ref_key="field")
                if type_error is not None:
                    raise AssertionError(f"Focused background field input failed: {type_error.get('code')}: {type_error.get('message')}")
                if typed.get("event_posted") is not True or typed.get("verified") is not True:
                    raise AssertionError("Background text did not produce the expected observable field read-back")
                after_type = window_tree(mcp, bundle_id, window_ref)
                if find_tree_value(after_type.get("tree"), field_a_label) != "BG-FIXTURE-OK":
                    raise AssertionError("Background text did not appear in the focused fixture field")
                assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
                progress("background field text posted and read back")

                pressed, key_error = call_with_fresh_ref(
                    mcp, "mac_key", {"app": bundle_id, "background": True, "key": "enter"},
                    field_a_label, "AXTextField", ref_key="field")
                if key_error is not None:
                    raise AssertionError(f"Background Enter failed: {key_error.get('code')}: {key_error.get('message')}")
                if pressed.get("event_posted") is not True or not isinstance(pressed.get("verified"), bool) \
                        or not isinstance(pressed.get("message"), str) \
                        or "does not confirm event receipt or app handling" not in pressed["message"]:
                    raise AssertionError("Background Enter did not distinguish posting from receipt/handling")
                if pressed.get("foreground_changed") is not False:
                    raise AssertionError("Background Enter changed or could not confirm the original foreground app")
                assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
                progress("background Enter posting evidence and foreground confirmed")
                keyboard_dispatched = True
            else:
                # The inactive AppKit fixture may expose no AX focused element. Verify both APIs refuse before
                # dispatch; never manufacture focus or claim that the keyboard path was exercised.
                for tool, arguments in (
                    ("mac_type_text", {"app": bundle_id, "background": True, "text": "BG-FIXTURE-OK"}),
                    ("mac_key", {"app": bundle_id, "background": True, "key": "enter"}),
                ):
                    _, error = call_with_fresh_ref(
                        mcp, tool, arguments, field_a_label, "AXTextField", ref_key="field")
                    if error is None or error.get("code") != "FOCUS_LOST" or error.get("delivered") is not False \
                            or "event_posted" in error:
                        raise AssertionError(f"{tool} without A reported focused did not fail before dispatch")
                unchanged = window_tree(mcp, bundle_id, window_ref)
                if find_tree_value(unchanged.get("tree"), field_a_label) not in ("", None):
                    raise AssertionError("No-focus keyboard requests changed fixture input A")
                assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
                progress("無焦點：拒絕 mac_type_text 與 Enter；沒有 dispatch，欄位不變")

            # The custom view is neither a standard AX control nor a fixed screen coordinate. Locate its unique
            # fill color in each actual in-memory PNG, and use only the screenshot ID returned with that image.
            def await_receipt(**expected):
                return wait_fixture_receipt(receipt_path, mcp=mcp, bundle_id=bundle_id,
                                            expected_pid=fixture_pid, **expected)

            await_receipt(mouse_down=0, mouse_up=0, clicks=0, text="", enters=0)
            first_capture, first_png = capture_fixture_window(mcp, bundle_id, window_ref)
            verify_screenshot_marker(fixture_executable, app, suffix, first_capture, first_png)
            first_target = inspect_fixture_target(fixture_executable, app, first_png)
            if first_target["clicked"] is not False:
                raise AssertionError("Custom target appeared clicked before any mouse event")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

            replacement_capture, replacement_png = capture_fixture_window(mcp, bundle_id, window_ref)
            verify_screenshot_marker(fixture_executable, app, suffix, replacement_capture, replacement_png)
            stale_args = {"action": "click", "x": first_target["x"], "y": first_target["y"],
                          "app": bundle_id, "background": True,
                          "screenshot_id": first_capture["screenshot_id"], "method": "auto"}
            _, stale_error = mcp.call("mac_mouse", stale_args)
            if stale_error is None or stale_error.get("code") != "STALE_SCREENSHOT":
                raise AssertionError("A replaced screenshot ID was not refused as stale")
            assert_input_refused(stale_error, "Stale screenshot ID")
            await_receipt(mouse_down=0, mouse_up=0, clicks=0, text="", enters=0, settle=0.3)

            # Redaction blocks coordinates even when the hidden target's old pixel location is known.
            width = replacement_capture["width"]
            height = replacement_capture["height"]
            redaction = {
                "x": max(0.0, (first_target["x"] - first_target["width"] / 2 - 8) / width),
                "y": max(0.0, (first_target["y"] - first_target["height"] / 2 - 8) / height),
                "width": min(1.0, (first_target["width"] + 16) / width),
                "height": min(1.0, (first_target["height"] + 16) / height),
            }
            redacted_capture, redacted_png = capture_fixture_window(
                mcp, bundle_id, window_ref, redactions=[redaction])
            if inspect_fixture_target(fixture_executable, app, redacted_png, allow_missing=True) is not None:
                raise AssertionError("Redacted screenshot unexpectedly exposed the target's color pixels")
            redacted_args = {"action": "click", "x": first_target["x"], "y": first_target["y"],
                             "app": bundle_id, "background": True,
                             "screenshot_id": redacted_capture["screenshot_id"], "method": "auto"}
            _, redaction_error = mcp.call("mac_mouse", redacted_args)
            if redaction_error is None or redaction_error.get("code") != "ACTION_UNSUPPORTED":
                raise AssertionError("A redacted target coordinate was not refused")
            assert_input_refused(redaction_error, "Redacted screenshot coordinate")
            await_receipt(mouse_down=0, mouse_up=0, clicks=0, text="", enters=0, settle=0.3)

            ambiguous_args = {**redacted_args, "method": "mouse"}
            ambiguous_args.pop("screenshot_id")
            _, ambiguous_error = mcp.call("mac_mouse", ambiguous_args)
            assert_input_refused(ambiguous_error, "Mouse mode without a screenshot ID")
            await_receipt(mouse_down=0, mouse_up=0, clicks=0, text="", enters=0, settle=0.3)

            wrong_app_args = {**redacted_args, "app": f"tw.com.eaman.MacControlTest.backgroundfixture.wrong.{suffix}"}
            _, wrong_app_error = mcp.call("mac_mouse", wrong_app_args)
            if wrong_app_error is None:
                raise AssertionError("A target app that does not own the screenshot was accepted")
            assert_input_refused(wrong_app_error, "Wrong app for screenshot")
            await_receipt(mouse_down=0, mouse_up=0, clicks=0, text="", enters=0, settle=0.3)
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("stale screenshot, redaction, and wrong-app mouse guards refused without dispatch")

            clean_capture, clean_png = capture_fixture_window(mcp, bundle_id, window_ref)
            verify_screenshot_marker(fixture_executable, app, suffix, clean_capture, clean_png)
            target = inspect_fixture_target(fixture_executable, app, clean_png)
            if target["clicked"] is not False:
                raise AssertionError("Custom target changed after refused mouse requests")
            cursor_before_auto = cursor_sample(mcp)
            clicked = require_success(mcp, "mac_mouse", {
                "action": "click", "x": target["x"], "y": target["y"],
                "app": bundle_id, "background": True,
                "screenshot_id": clean_capture["screenshot_id"], "method": "auto"
            })
            cursor_after_auto = cursor_sample(mcp)
            cursor_observations.append(cursor_motion_report(cursor_before_auto, cursor_after_auto))
            if clicked.get("method") != "mouse" or clicked.get("event_posted") is not True \
                    or clicked.get("verified") is not False:
                raise AssertionError("AX failure did not fall through to a real mouse event with honest posting status")
            assert_reported_foreground_unchanged(clicked, "Background mouse fallback")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            await_receipt(mouse_down=1, mouse_up=1, clicks=1, text="", enters=0, focused=True)
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("actual screenshot-positioned mouseDown/Up reached the custom view exactly once")

            # Refresh after the click. The view becomes its own responder; Unicode text and Enter are checked
            # independently through the receipt that only this responder writes.
            post_click_capture, post_click_png = capture_fixture_window(mcp, bundle_id, window_ref)
            post_click_target = inspect_fixture_target(fixture_executable, app, post_click_png)
            if post_click_target["clicked"] is not True:
                raise AssertionError("The actual mouseDown/Up did not visibly change the custom target")
            if abs(post_click_target["x"] - target["x"]) > 3 \
                    or abs(post_click_target["y"] - target["y"]) > 3:
                raise AssertionError("Target discovery did not return stable screenshot-relative coordinates")

            # 24 UTF-16 units crosses the 20-unit event boundary while keeping the rendered line short.
            unicode_text = "視覺輸入-1234567890123456789"
            typed, type_error = mcp.call("mac_type_text", {
                "app": bundle_id, "background": True,
                "screenshot_id": post_click_capture["screenshot_id"], "text": unicode_text
            })
            if type_error is not None:
                raise AssertionError(f"Visual background Unicode input failed: {type_error.get('code')}: {type_error.get('message')}")
            if typed.get("event_posted") is not True or typed.get("verified") is not False:
                raise AssertionError("Visual background text did not report posting separately from receipt")
            assert_reported_foreground_unchanged(typed, "Visual background text")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            await_receipt(mouse_down=1, mouse_up=1, clicks=1,
                          text=unicode_text, enters=0, focused=True)
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

            text_capture, text_png = capture_fixture_window(mcp, bundle_id, window_ref)
            text_state = inspect_fixture_target(fixture_executable, app, text_png)
            if text_state["clicked"] is not True or text_state["text_visible"] is not True \
                    or text_state["enter_visible"] is not False:
                raise AssertionError("The custom target lost its clicked visual state after Unicode input")

            pressed, key_error = mcp.call("mac_key", {
                "app": bundle_id, "background": True,
                "screenshot_id": text_capture["screenshot_id"], "key": "enter"
            })
            if key_error is not None:
                raise AssertionError(f"Visual background Enter failed: {key_error.get('code')}: {key_error.get('message')}")
            if pressed.get("event_posted") is not True or pressed.get("verified") is not False:
                raise AssertionError("Visual background Enter did not distinguish posting from app receipt")
            assert_reported_foreground_unchanged(pressed, "Visual background Enter")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            await_receipt(mouse_down=1, mouse_up=1, clicks=1,
                          text=unicode_text, enters=1, focused=True)

            # Visual key screenshots authorize one keyboard attempt. Reusing the ID after Enter must be stale,
            # even before a replacement screenshot exists. The true responder must still report one Enter.
            _, repeated_enter_error = mcp.call("mac_key", {
                "app": bundle_id, "background": True,
                "screenshot_id": text_capture["screenshot_id"], "key": "enter"
            })
            if repeated_enter_error is None or repeated_enter_error.get("code") != "STALE_SCREENSHOT":
                raise AssertionError("A consumed visual keyboard screenshot ID was not refused as stale")
            assert_input_refused(repeated_enter_error, "Consumed visual keyboard screenshot ID", "keyboard")
            await_receipt(mouse_down=1, mouse_up=1, clicks=1,
                          text=unicode_text, enters=1, focused=True, settle=0.3)

            enter_capture, enter_png = capture_fixture_window(
                mcp, bundle_id, window_ref, full_resolution=True)
            verify_screenshot_marker(fixture_executable, app, suffix, enter_capture, enter_png)
            enter_state = inspect_fixture_target(fixture_executable, app, enter_png)
            if enter_state["clicked"] is not True or enter_state["text_visible"] is not True \
                    or enter_state["enter_visible"] is not True:
                raise AssertionError("The screenshot did not display the responder's Unicode text and single Enter receipt")

            # Exercise the explicit method on a fresh screenshot of the same harmless fixture view.
            explicit_target = inspect_fixture_target(fixture_executable, app, enter_png)
            cursor_before_explicit = cursor_sample(mcp)
            explicit_click = require_success(mcp, "mac_mouse", {
                "action": "click", "x": explicit_target["x"], "y": explicit_target["y"],
                "app": bundle_id, "background": True,
                "screenshot_id": enter_capture["screenshot_id"], "method": "mouse"
            })
            cursor_after_explicit = cursor_sample(mcp)
            cursor_observations.append(cursor_motion_report(cursor_before_explicit, cursor_after_explicit))
            if explicit_click.get("method") != "mouse" or explicit_click.get("event_posted") is not True \
                    or explicit_click.get("verified") is not False:
                raise AssertionError("Explicit method=mouse did not report its process-targeted posting honestly")
            assert_reported_foreground_unchanged(explicit_click, "Explicit background mouse")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            await_receipt(mouse_down=2, mouse_up=2, clicks=2,
                          text=unicode_text, enters=1, focused=True)
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("Unicode and Enter reached the responder once; auto fallback and explicit mouse each clicked once")

            # Keep the native-control auto path covered. The AX tree intentionally omits geometry, so use the
            # fixture's converted NSButton center and calibrate window coordinates against the pixel-discovered
            # custom target in this same fresh screenshot.
            checkbox_capture, checkbox_png = capture_fixture_window(mcp, bundle_id, window_ref)
            checkbox_target = inspect_fixture_target(fixture_executable, app, checkbox_png)
            checkbox_receipt = await_receipt(mouse_down=2, mouse_up=2, clicks=2,
                                             text=unicode_text, enters=1)
            native_toggle_center = checkbox_receipt.get("native_toggle_center_window")
            native_toggle_action_count = checkbox_receipt.get("native_toggle_action_count")
            target_window = checkbox_receipt.get("expected_target_rect_window")
            toggle_label = f"Codex fixture toggle {suffix}"
            window_frame = checkbox_capture.get("window_frame")
            if not isinstance(native_toggle_center, dict) or not isinstance(target_window, dict) \
                    or not isinstance(window_frame, dict) \
                    or not isinstance(native_toggle_action_count, int) \
                    or isinstance(native_toggle_action_count, bool) or native_toggle_action_count < 0 \
                    or not all(is_finite_number(native_toggle_center.get(key)) for key in ("x", "y")) \
                    or not all(is_finite_number(target_window.get(key)) for key in ("x", "y", "width", "height")) \
                    or not is_positive_finite_number(target_window.get("width")) \
                    or not is_positive_finite_number(target_window.get("height")) \
                    or not is_positive_finite_number(window_frame.get("width")) \
                    or not is_positive_finite_number(window_frame.get("height")):
                raise AssertionError("Fixture did not report valid native checkbox and calibration geometry")
            target_window_center_x = target_window["x"] + target_window["width"] / 2
            target_window_center_y = target_window["y"] + target_window["height"] / 2
            scale_x = checkbox_capture["width"] / window_frame["width"]
            scale_y = checkbox_capture["height"] / window_frame["height"]
            checkbox_point = {
                "x": checkbox_target["x"] + (native_toggle_center["x"] - target_window_center_x) * scale_x,
                "y": checkbox_target["y"] - (native_toggle_center["y"] - target_window_center_y) * scale_y
            }
            if not (0 <= checkbox_point["x"] < checkbox_capture["width"]
                    and 0 <= checkbox_point["y"] < checkbox_capture["height"]):
                raise AssertionError("Native checkbox center did not map inside the calibrated window screenshot")
            cursor_before_ax = cursor_sample(mcp)
            ax_clicked = click_fixture_checkbox_from_screenshot(
                mcp, bundle_id, checkbox_point, checkbox_capture["screenshot_id"])
            cursor_after_ax = cursor_sample(mcp)
            cursor_observations.append(cursor_motion_report(cursor_before_ax, cursor_after_ax))
            assert_reported_foreground_unchanged(ax_clicked, "Native checkbox screenshot mouse fallback")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            try:
                await_receipt(
                    mouse_down=2, mouse_up=2, clicks=2, text=unicode_text, enters=1,
                    native_toggle_action_count=native_toggle_action_count + 1,
                    native_toggle_action_state=True,
                    native_toggle_action_app_is_active=False)
            except AssertionError as error:
                raise AssertionError(
                    f"Native checkbox target-action receipt did not confirm one background toggle; "
                    f"screenshot_point={checkbox_point!r}, target_pixel_center="
                    f"({checkbox_target['x']}, {checkbox_target['y']}), window_center="
                    f"{native_toggle_center!r}, scale=({scale_x}, {scale_y}). {error}"
                ) from error
            try:
                wait_for_fixture_ax_value(mcp, bundle_id, window_ref, toggle_label, {"1", "true"})
            except AssertionError as error:
                raise AssertionError(
                    f"Native checkbox target action was confirmed, but its AX value did not become true: {error}"
                ) from error
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("fresh screenshot auto mode used one mouse fallback to toggle the native checkbox")

            # Explicit SkyLight requests use the same private fixture window, with every failure
            # checked against its private responder receipt before one permitted click is sent.
            sky_before = await_receipt(mouse_down=2, mouse_up=2, clicks=2,
                                       text=unicode_text, enters=1)
            plain_sky_capture, plain_sky_png = capture_fixture_window(
                mcp, bundle_id, window_ref, capture_method="skylight", tool_name="mac_screenshot")
            verify_screenshot_marker(fixture_executable, app, suffix, plain_sky_capture, plain_sky_png)
            sky_capture, sky_png = capture_fixture_window(
                mcp, bundle_id, window_ref, capture_method="skylight")
            verify_screenshot_marker(fixture_executable, app, suffix, sky_capture, sky_png)
            assert_failed_screenshot_has_no_artifact(mcp, bundle_id, capture_method="skylight")
            sky_target = inspect_fixture_target(fixture_executable, app, sky_png)
            if sky_target["clicked"] is not True or not sky_target["text_visible"] or not sky_target["enter_visible"]:
                raise AssertionError("Explicit SkyLight screenshot did not show the fixture's current responder state")

            # The app policy may refuse an app that does not own the screenshot before the screenshot is checked.
            other_app_codes = ("STALE_SCREENSHOT", "PERMISSION_DENIED")

            def assert_sky_click_refused(arguments, expected_codes, label):
                _, error = mcp.call("mac_mouse", arguments)
                if error is None or error.get("code") not in expected_codes:
                    raise AssertionError(f"{label} was not refused as {expected_codes}: {error!r}")
                assert_input_refused(error, label)
                after = await_receipt(mouse_down=2, mouse_up=2, clicks=2,
                                      text=unicode_text, enters=1,
                                      focused=sky_before.get("focused") if isinstance(sky_before.get("focused"), bool) else None,
                                      settle=0.3)
                if after != sky_before:
                    raise AssertionError(f"{label} changed the private fixture responder receipt")
                assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

            # A failed capture intentionally invalidates the prior screenshot authorization. Prove
            # that the old ID is stale, then use a newly captured baseline for independent preflight
            # failures so those checks exercise their intended validation paths.
            sky_base = {
                "action": "click", "x": sky_target["x"], "y": sky_target["y"],
                "app": bundle_id, "background": True,
                "screenshot_id": sky_capture["screenshot_id"], "method": "sky_click",
            }
            assert_sky_click_refused(sky_base, ("STALE_SCREENSHOT",),
                                     "SkyLight click using the ID invalidated by a failed capture")
            # Every input call ends the screenshots taken before it, even when it is refused, so each check starts
            # from its own capture. Calls without app or background:true are left out: MacControl would first ask
            # the person for the whole screen, which this test does not need.
            def fresh_sky_base(**options):
                capture, png = capture_fixture_window(
                    mcp, bundle_id, window_ref, capture_method="skylight", **options)
                verify_screenshot_marker(fixture_executable, app, suffix, capture, png)
                target = inspect_fixture_target(fixture_executable, app, png)
                return {
                    "action": "click", "x": target["x"], "y": target["y"],
                    "app": bundle_id, "background": True,
                    "screenshot_id": capture["screenshot_id"], "method": "sky_click",
                }

            missing_screenshot = fresh_sky_base()
            missing_screenshot.pop("screenshot_id")
            assert_sky_click_refused(missing_screenshot, ("STALE_SCREENSHOT",), "SkyLight click without a fresh screenshot_id")
            wrong_app = {**fresh_sky_base(), "app": f"tw.com.eaman.MacControlTest.backgroundfixture.wrong.{suffix}"}
            assert_sky_click_refused(wrong_app, other_app_codes, "SkyLight click with another app's screenshot")
            assert_sky_click_refused({**fresh_sky_base(), "x": -1}, ("INVALID_ARGS",),
                                     "SkyLight click outside the captured window")

            # Replacing the screenshot invalidates the old ID before any effect. A new capture then authorizes a
            # single SkyLight click, and separate fresh captures authorize Unicode text and Enter.
            replaced = fresh_sky_base()
            fresh_sky_base()
            assert_sky_click_refused(replaced, ("STALE_SCREENSHOT",), "SkyLight click with a replaced screenshot_id")
            latest = fresh_sky_base(full_resolution=True)

            cursor_before_sky = cursor_sample(mcp)
            sky_clicked = require_success(mcp, "mac_mouse", latest)
            cursor_after_sky = cursor_sample(mcp)
            cursor_observations.append(cursor_motion_report(cursor_before_sky, cursor_after_sky))
            if sky_clicked.get("method") != "sky_click" or sky_clicked.get("event_posted") is not True \
                    or sky_clicked.get("delivered") != "unknown" or sky_clicked.get("verified") is not False:
                raise AssertionError("SkyLight click did not report its exact method and honest posting status")
            assert_reported_foreground_unchanged(sky_clicked, "SkyLight click")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            await_receipt(mouse_down=3, mouse_up=3, clicks=3,
                          text=unicode_text, enters=1, focused=True)
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

            after_sky_click, after_sky_click_png = capture_fixture_window(
                mcp, bundle_id, window_ref, capture_method="skylight")
            verify_screenshot_marker(fixture_executable, app, suffix, after_sky_click, after_sky_click_png)
            after_sky_click_state = inspect_fixture_target(fixture_executable, app, after_sky_click_png)
            if not after_sky_click_state["clicked"]:
                raise AssertionError("Fresh SkyLight screenshot did not show the single target click")

            sky_text = "SkyLight-視覺輸入-1234567890123456789"
            def assert_sky_key_refused(arguments, expected_codes, label):
                _, error = mcp.call("mac_type_text", arguments)
                if error is None or error.get("code") not in expected_codes:
                    raise AssertionError(f"{label} was not refused as {expected_codes}: {error!r}")
                assert_input_refused(error, label, "keyboard")
                after = await_receipt(mouse_down=3, mouse_up=3, clicks=3,
                                      text=unicode_text, enters=1, focused=True, settle=0.3)
                if after.get("text") != unicode_text:
                    raise AssertionError(f"{label} changed the private fixture responder text")
                assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

            def fresh_key_screenshot():
                capture, png = capture_fixture_window(mcp, bundle_id, window_ref, capture_method="skylight")
                verify_screenshot_marker(fixture_executable, app, suffix, capture, png)
                return capture["screenshot_id"]

            missing_key_background = {
                "app": bundle_id, "screenshot_id": after_sky_click["screenshot_id"],
                "key_method": "sky_key", "text": sky_text,
            }
            assert_sky_key_refused(missing_key_background, ("INVALID_ARGS",), "SkyLight keyboard input without background:true")
            fresh_key_screenshot()
            missing_key_screenshot = {
                "app": bundle_id, "background": True,
                "key_method": "sky_key", "text": sky_text,
            }
            assert_sky_key_refused(missing_key_screenshot, ("STALE_SCREENSHOT",), "SkyLight keyboard input without screenshot_id")
            wrong_key_app = {
                "app": f"tw.com.eaman.MacControlTest.backgroundfixture.wrong.{suffix}",
                "background": True, "screenshot_id": fresh_key_screenshot(),
                "key_method": "sky_key", "text": sky_text,
            }
            assert_sky_key_refused(wrong_key_app, other_app_codes, "SkyLight keyboard input with another app's screenshot")
            type_screenshot_id = fresh_key_screenshot()
            sky_typed, sky_type_error = mcp.call("mac_type_text", {
                "app": bundle_id, "background": True,
                "screenshot_id": type_screenshot_id,
                "key_method": "sky_key", "text": sky_text,
            })
            if sky_type_error is not None:
                raise AssertionError(f"SkyLight Unicode input failed: {sky_type_error.get('code')}: {sky_type_error.get('message')}")
            if sky_typed.get("event_posted") is not True or sky_typed.get("delivered") != "unknown" \
                    or sky_typed.get("verified") is not False:
                raise AssertionError("SkyLight Unicode input did not distinguish posting from responder receipt")
            assert_reported_foreground_unchanged(sky_typed, "SkyLight Unicode input")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            await_receipt(mouse_down=3, mouse_up=3, clicks=3,
                          text=unicode_text + sky_text, enters=1, focused=True)

            # The text call consumed its screenshot ID. A retry with that same ID must be refused
            # before it can send a second Enter; a fresh capture is required for the one valid Enter.
            _, consumed_id_error = mcp.call("mac_key", {
                "app": bundle_id, "background": True,
                "screenshot_id": type_screenshot_id,
                "key_method": "sky_key", "key": "enter",
            })
            if consumed_id_error is None or consumed_id_error.get("code") != "STALE_SCREENSHOT":
                raise AssertionError("SkyLight keyboard screenshot ID was not consumed by the text post")
            assert_input_refused(consumed_id_error, "Consumed SkyLight screenshot_id", "keyboard")
            await_receipt(mouse_down=3, mouse_up=3, clicks=3,
                          text=unicode_text + sky_text, enters=1, focused=True, settle=0.3)

            before_sky_enter, before_sky_enter_png = capture_fixture_window(
                mcp, bundle_id, window_ref, capture_method="skylight")
            verify_screenshot_marker(fixture_executable, app, suffix, before_sky_enter, before_sky_enter_png)
            before_enter_state = inspect_fixture_target(fixture_executable, app, before_sky_enter_png)
            if not before_enter_state["text_visible"] or not before_enter_state["enter_visible"]:
                raise AssertionError("Fresh SkyLight screenshot did not show the exact Unicode text and prior Enter state")
            sky_enter, sky_enter_error = mcp.call("mac_key", {
                "app": bundle_id, "background": True,
                "screenshot_id": before_sky_enter["screenshot_id"],
                "key_method": "sky_key", "key": "enter",
            })
            if sky_enter_error is not None:
                raise AssertionError(f"SkyLight Enter failed: {sky_enter_error.get('code')}: {sky_enter_error.get('message')}")
            if sky_enter.get("event_posted") is not True or sky_enter.get("delivered") != "unknown" \
                    or sky_enter.get("verified") is not False:
                raise AssertionError("SkyLight Enter did not distinguish posting from responder receipt")
            assert_reported_foreground_unchanged(sky_enter, "SkyLight Enter")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            await_receipt(mouse_down=3, mouse_up=3, clicks=3,
                          text=unicode_text + sky_text, enters=2, focused=True)

            sky_final_capture, sky_final_png = capture_fixture_window(
                mcp, bundle_id, window_ref, capture_method="skylight")
            verify_screenshot_marker(fixture_executable, app, suffix, sky_final_capture, sky_final_png)
            sky_final_state = inspect_fixture_target(fixture_executable, app, sky_final_png)
            if not sky_final_state["clicked"] or not sky_final_state["text_visible"] or not sky_final_state["enter_visible"]:
                raise AssertionError("Final SkyLight screenshot did not show the target, Unicode text, and one new Enter receipt")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("explicit SkyLight click, Unicode text, and Enter each reached only the isolated fixture exactly once")

            flag_summary = assert_web_accessibility_compatibility(
                mcp, bundle_id, original_bundle, original_name)
            progress(f"ordinary tree and opt-in web accessibility status/read-back confirmed: {flag_summary}")

            keyboard_result = "legacy focused-field keyboard path verified" if keyboard_dispatched else "legacy field path refused without AX focus"
            pointer_result = ", ".join(cursor_observations)
            launch_summary = "exact-path open -g -n fallback (mac_launch_app cold launch and reuse not validated)" \
                if used_launch_fallback else "mac_launch_app cold launch and reuse"
            print(f"PASS: {launch_summary}, window discovery, AX field and toggle checks, {keyboard_result}, stale/redacted/ambiguous/wrong-app guards, screenshot-positioned AXPress plus auto and explicit mouse paths, one Unicode plus Enter receipt from the custom responder, optional web accessibility status/read-back, physical pointer samples {pointer_result}")
            return 0
        finally:
            if launch_attempted:
                # The fixture watches this per-test file and closes its own panel without an AX or HID command.
                stop_path.write_text("stop\n", encoding="utf-8")
                deadline = time.monotonic() + 8
                running = []
                while time.monotonic() < deadline:
                    if mcp is not None:
                        try:
                            running = [item for item in require_success(mcp, "mac_list_apps", {}).get("apps", [])
                                       if item.get("bundle_id") == bundle_id
                                       and (fixture_pid is None or item.get("pid") == fixture_pid)]
                        except Exception:
                            running = []
                    else:
                        running = []
                    if not running:
                        break
                    time.sleep(0.25)
                if running:
                    # The bundle ID was checked absent before launch and is unique to this temporary fixture.
                    for item in running:
                        pid = item.get("pid")
                        if isinstance(pid, int):
                            try:
                                os.kill(pid, 15)
                            except ProcessLookupError:
                                pass
            if mcp is not None:
                mcp.close()
            if registered:
                result = subprocess.run([str(LSREGISTER), "-u", str(app)],
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
                if result.returncode != 0:
                    raise RuntimeError("Could not unregister the temporary fixture app from Launch Services")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (AssertionError, RuntimeError, TimeoutError, subprocess.CalledProcessError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
