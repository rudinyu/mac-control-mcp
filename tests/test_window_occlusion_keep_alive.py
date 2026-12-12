"""Opt-in live macOS acceptance for `mac_computer_use.keep_alive_when_occluded`.

Run only on an unlocked, attended desktop with Screen Recording and Accessibility already granted:
  MACCONTROL_RUN_OCCLUSION_GUI=1 MAC_CONTROL_SERVER=/path/to/fresh-server \
    python3 tests/test_window_occlusion_keep_alive.py

This test never sends mouse, keyboard, or HID input, never activates an app, never changes macOS
settings, and never moves a user window. It launches one uniquely named temporary fixture in background.
It selects a compact rectangle whose expanded cover margin stays on-screen and avoids every visible
window of the original foreground process,
then orders the fixture below a verified foreground window. Before the first keep-alive screenshot it
proves every foreground window precedes the fixture and no window ahead overlaps the full fixture frame.
Before covering, it repeats the desktop, identity, geometry, and foreground-only overlap checks; the
fixture repeats the checks before placing its expanded black cover immediately above its own window
and behind all original-foreground windows. Background windows may overlap only when z-order proves
they are behind the fixture/cover. Any incomplete or malformed proof skips before arming/covering.
The cover and marker mutation are driven only by a private command file in the temporary fixture
directory. The MCP process, cover, and fixture are cleaned up in `finally`; closing that MCP session
runs keep-alive restoration.

The live path is intentionally excluded from default CI. Missing/unavailable/not-armed SkyLight
support is reported as a runtime capability skip, never as a passing acceptance.
"""

from __future__ import annotations

import base64
import binascii
import json
import math
import os
import plistlib
import selectors
import signal
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
FIXTURE_SOURCE = ROOT / "tests" / "BackgroundInputFixture.swift"
LSREGISTER = Path("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
PROTECTED_AUTH_BUNDLE_IDS = {
    "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.AuthorizationUI",
    "com.apple.AuthenticationServicesUI", "com.apple.AppleCredentialManagerUI",
    "com.apple.CoreServicesUIAgent", "com.apple.authorizationhost",
}
FIXTURE_BUNDLE_PREFIX = "tw.com.eaman.MacControl.test.occlusion."
COVER_MARGIN = 2.0
MINIMUM_MEASURED_COVER_CLEARANCE = 1.0
ENV_SKIP = (
    "Live GUI acceptance is opt-in; run with MACCONTROL_RUN_OCCLUSION_GUI=1 and "
    "MAC_CONTROL_SERVER=/path/to/fresh-server"
)


class MCPStdio:
    def __init__(self, executable: Path):
        self.process = subprocess.Popen(
            [str(executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1,
        )
        self.next_id = 0
        self.selector = selectors.DefaultSelector()
        assert self.process.stdout is not None
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    def request(self, method: str, params: dict[str, Any] | None = None, timeout: float = 40) -> dict[str, Any]:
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
        assert self.process.stdout is not None
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError(f"MCP server exited during {method} (status {self.process.poll()})")
        reply = json.loads(line)
        if reply.get("id") != request_id:
            raise AssertionError(f"Unexpected MCP response id for {method}")
        if "error" in reply:
            raise AssertionError(f"MCP protocol error during {method}: {reply['error']}")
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

    def call(self, name: str, arguments: dict[str, Any], timeout: float = 60):
        response = self.request("tools/call", {"name": name, "arguments": arguments}, timeout)
        content = response.get("content", [])
        if response.get("isError"):
            detail = content[0].get("text", "") if content else ""
            try:
                payload = json.loads(detail)
                error = payload.get("error", payload)
            except json.JSONDecodeError:
                error = {"message": detail}
            return None, error, content
        structured = response.get("structuredContent")
        if not isinstance(structured, dict):
            raise AssertionError(f"{name} returned no structuredContent")
        return structured, None, content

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


def require_success(mcp: MCPStdio, name: str, arguments: dict[str, Any], timeout: float = 60):
    result, error, content = mcp.call(name, arguments, timeout)
    if error is not None:
        raise AssertionError(f"{name} failed: {error.get('code')}: {error.get('message')}")
    return result, content


def progress(message: str) -> None:
    print(f"PROGRESS: {message}", flush=True)


def build_fixture(folder: Path, bundle_id: str, suffix: str):
    app = folder / "WindowOcclusionFixture.app"
    executable_dir = app / "Contents" / "MacOS"
    executable_dir.mkdir(parents=True)
    executable = executable_dir / "WindowOcclusionFixture"
    cache = folder / "module-cache"
    cache.mkdir()
    developer_dir = os.environ.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-module-cache-path", str(cache), "-parse-as-library",
         "-framework", "AppKit", str(FIXTURE_SOURCE), "-o", str(executable)],
        cwd=ROOT, env={**os.environ, "DEVELOPER_DIR": developer_dir}, check=True,
    )
    command_path = folder / "occlusion-command.json"
    result_path = folder / "occlusion-result.json"
    info = {
        "CFBundleExecutable": executable.name,
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": f"Codex Window Occlusion Fixture {suffix}",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "MACCONTROLFixtureWindowMode": "window",
        "MACCONTROLFixtureCompact": True,
        "MACCONTROLFixtureOcclusionFrame": {"x": 0.0, "y": 0.0, "width": 220.0, "height": 180.0},
        "MACCONTROLFixtureOcclusionQuartzFrame": {"x": 0.0, "y": 0.0, "width": 220.0, "height": 180.0},
        "MACCONTROLFixtureOcclusionFrontWindowID": 0,
        "MACCONTROLFixtureOcclusionFrontPID": 0,
        "MACCONTROLFixtureOcclusionFrontBundleID": "",
        "MACCONTROLFixtureAXOpaque": False,
        "MACCONTROLFixtureOcclusionCommandPath": str(command_path),
        "MACCONTROLFixtureOcclusionResultPath": str(result_path),
        "NSHighResolutionCapable": True,
    }
    info_path = app / "Contents" / "Info.plist"
    with info_path.open("wb") as stream:
        plistlib.dump(info, stream)
    return app, executable, command_path, result_path, folder / "stop-fixture", info_path


def read_desktop(executable: Path, app: Path) -> dict[str, Any]:
    result = subprocess.run(
        [str(executable), "--occlusion-desktop"], cwd=app,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False, timeout=20,
    )
    try:
        report = json.loads(result.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise AssertionError("Read-only WindowServer geometry helper returned invalid JSON") from None
    if not isinstance(report, dict):
        raise AssertionError("Read-only WindowServer geometry helper returned an invalid report")
    return report


def is_unique_fixture_bundle_id(bundle_id: str) -> bool:
    if not bundle_id.startswith(FIXTURE_BUNDLE_PREFIX):
        return False
    suffix = bundle_id[len(FIXTURE_BUNDLE_PREFIX):]
    return len(suffix) == 32 and all(character in "0123456789abcdef" for character in suffix)


def validate_notification_probe_report(report: dict[str, Any], bundle_id: str,
                                       fixture_pid: int, window_id: int,
                                       returncode: int = 0) -> bool:
    if not is_unique_fixture_bundle_id(bundle_id) or type(fixture_pid) is not int or fixture_pid <= 0 \
            or type(window_id) is not int or window_id <= 0:
        raise unittest.SkipTest("Refusing occlusion readback: synthetic bundle, fixture PID, or window ID is malformed")
    if returncode != 0 or report.get("ok") is not True:
        raise unittest.SkipTest(
            f"Fixture occlusion readback unavailable: {report.get('reason') or f'exit status {returncode}'}"
        )
    if report.get("bundle_id") != bundle_id or type(report.get("pid")) is not int \
            or report.get("pid") != fixture_pid or type(report.get("window_id")) is not int \
            or report.get("window_id") != window_id:
        raise unittest.SkipTest("Fixture occlusion readback identity did not match the exact synthetic target")
    original = report.get("original_enabled")
    if type(original) is not bool or report.get("restore_previous_enabled") is not True \
            or report.get("restored_enabled") is not original:
        raise unittest.SkipTest("Fixture occlusion readback could not prove a reversible restore")
    return original


def run_fixture_notification_probe(executable: Path, app: Path, bundle_id: str,
                                   fixture_pid: int, window_id: int) -> tuple[dict[str, Any], bool]:
    if not is_unique_fixture_bundle_id(bundle_id) or type(fixture_pid) is not int or fixture_pid <= 0 \
            or type(window_id) is not int or window_id <= 0:
        raise unittest.SkipTest("Refusing occlusion readback: synthetic bundle, fixture PID, or window ID is malformed")
    result = subprocess.run(
        [str(executable), "--probe-occlusion-notifications", bundle_id,
         str(fixture_pid), str(window_id)], cwd=app,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False, timeout=20,
    )
    try:
        report = json.loads(result.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise unittest.SkipTest("Fixture occlusion readback returned no valid diagnostic JSON") from None
    if not isinstance(report, dict):
        raise unittest.SkipTest("Fixture occlusion readback returned a malformed diagnostic")
    original = validate_notification_probe_report(report, bundle_id, fixture_pid, window_id, result.returncode)
    return report, original


def finite_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def rect_from_window(window: dict[str, Any]) -> tuple[float, float, float, float] | None:
    values = tuple(window.get(key) for key in ("x", "y", "width", "height"))
    if not all(finite_number(value) for value in values):
        return None
    x, y, width, height = values
    if width <= 0 or height <= 0:
        return None
    return float(x), float(y), float(width), float(height)


def rectangles_overlap(first: tuple[float, float, float, float],
                       second: tuple[float, float, float, float]) -> bool:
    ax, ay, aw, ah = first
    bx, by, bw, bh = second
    return ax < bx + bw and ax + aw > bx and ay < by + bh and ay + ah > by


def expanded_frame(frame: tuple[float, float, float, float], margin: float = COVER_MARGIN) \
        -> tuple[float, float, float, float]:
    x, y, width, height = frame
    return x - margin, y - margin, width + 2 * margin, height + 2 * margin


def frame_contains(outer: tuple[float, float, float, float],
                   inner: tuple[float, float, float, float], clearance: float = 0.0) -> bool:
    ox, oy, ow, oh = outer
    ix, iy, iw, ih = inner
    return ox <= ix - clearance and oy <= iy - clearance \
        and ox + ow >= ix + iw + clearance and oy + oh >= iy + ih + clearance


def require_frame_inside_reported_display(report: dict[str, Any],
                                          frame: tuple[float, float, float, float],
                                          description: str) -> None:
    displays = report.get("displays")
    if not isinstance(displays, list) or not any(
            isinstance(display, dict)
            and (bounds := rect_from_window(display)) is not None
            and frame_contains(bounds, frame)
            for display in displays):
        raise unittest.SkipTest(f"Measured {description} is not fully inside one reported display bound")


def rectangles_close(first: tuple[float, float, float, float],
                     second: tuple[float, float, float, float], tolerance: float = 0.75) -> bool:
    return len(first) == 4 and len(second) == 4 \
        and all(abs(left - right) <= tolerance for left, right in zip(first, second))


def format_frame(frame: tuple[float, float, float, float] | None) -> str:
    if frame is None:
        return "unavailable"
    return "(" + ", ".join(f"{value:.2f}" for value in frame) + ")"


def validated_visible_windows(report: dict[str, Any]) -> list[dict[str, Any]]:
    if report.get("complete") is not True:
        reason = report.get("reason") or "incomplete_window_geometry"
        raise unittest.SkipTest(f"Cannot prove safe fixture geometry: WindowServer data is incomplete ({reason})")
    windows = report.get("windows")
    if not isinstance(windows, list):
        raise unittest.SkipTest("Cannot prove safe fixture geometry: WindowServer returned no window list")
    seen: set[int] = set()
    validated: list[dict[str, Any]] = []
    for window in windows:
        if not isinstance(window, dict):
            raise unittest.SkipTest("Cannot prove safe fixture geometry: malformed visible-window record")
        window_id, owner_pid, layer, alpha = (window.get("window_id"), window.get("owner_pid"),
                                               window.get("layer"), window.get("alpha"))
        if type(window_id) is not int or window_id <= 0 or window_id in seen \
                or type(owner_pid) is not int or owner_pid <= 0 \
                or type(layer) is not int or not finite_number(alpha) or alpha <= 0.01 \
                or window.get("on_screen") is not True \
                or rect_from_window(window) is None:
            raise unittest.SkipTest("Cannot prove safe fixture geometry: visible-window identity or bounds are invalid")
        seen.add(window_id)
        validated.append(window)
    return validated


def fixture_window(report: dict[str, Any], fixture_pid: int) -> dict[str, Any]:
    windows = validated_visible_windows(report)
    matches = [window for window in windows if window.get("owner_pid") == fixture_pid and window.get("layer") == 0]
    if len(matches) != 1 or rect_from_window(matches[0]) is None:
        raise unittest.SkipTest(f"Cannot prove one visible fixture window rectangle (found {len(matches)})")
    return matches[0]


def foreground_windows(report: dict[str, Any], foreground_pid: int) -> list[dict[str, Any]]:
    if type(foreground_pid) is not int or foreground_pid <= 0:
        raise unittest.SkipTest("Cannot prove foreground window identity: foreground PID is malformed")
    windows = validated_visible_windows(report)
    foreground = [window for window in windows if window.get("owner_pid") == foreground_pid]
    if not foreground:
        raise unittest.SkipTest("Cannot prove a visible window for the original foreground process")
    return foreground


def foreground_anchor_window_id(report: dict[str, Any], foreground_pid: int) -> int:
    foreground = foreground_windows(report, foreground_pid)
    anchor = next((window for window in foreground if window.get("layer") == 0), None)
    if anchor is None:
        raise unittest.SkipTest("Cannot select a verified on-screen foreground app window for fixture ordering")
    return anchor["window_id"]


def require_foreground_clearance(report: dict[str, Any], target: tuple[float, float, float, float],
                                 foreground_pid: int, exclude_window_ids: set[int] | None = None) -> None:
    excluded = exclude_window_ids or set()
    cover_margin = expanded_frame(target)
    for window in foreground_windows(report, foreground_pid):
        if window["window_id"] not in excluded and rectangles_overlap(cover_margin, rect_from_window(window) or ()):
            raise unittest.SkipTest(
                f"Refusing fixture placement because original foreground window {window['window_id']} overlaps the cover margin"
            )


def require_initial_uncovered_order(report: dict[str, Any], target_id: int,
                                    target_frame: tuple[float, float, float, float],
                                    foreground_pid: int, anchor_id: int, fixture_pid: int) -> None:
    if any(type(value) is not int or value <= 0 for value in
           (target_id, foreground_pid, anchor_id, fixture_pid)):
        raise unittest.SkipTest("Cannot prove initial z-order: a required window or process identity is malformed")
    windows = validated_visible_windows(report)
    identifiers = [window["window_id"] for window in windows]
    if identifiers.count(target_id) != 1:
        raise unittest.SkipTest("Cannot prove the original fixture target has one visible WindowServer identity")
    target_index = identifiers.index(target_id)
    target = windows[target_index]
    if target.get("owner_pid") != fixture_pid or target.get("layer") != 0 \
            or not rectangles_close(rect_from_window(target) or (), target_frame):
        raise unittest.SkipTest("Fixture target identity or frame changed before initial capture")
    foreground = [window for window in windows if window.get("owner_pid") == foreground_pid]
    foreground_ids = {window["window_id"] for window in foreground}
    if not foreground or anchor_id not in foreground_ids:
        raise unittest.SkipTest("Cannot prove the selected foreground window still belongs to the original app")
    for window in foreground:
        if identifiers.index(window["window_id"]) >= target_index:
            raise unittest.SkipTest("A foreground app window does not precede the fixture in WindowServer order")
    for window in windows[:target_index]:
        if rectangles_overlap(target_frame, rect_from_window(window) or ()):
            raise unittest.SkipTest(
                f"Fixture is occluded before initial capture by window {window['window_id']} ahead of it"
            )


def require_cover_behind_foreground(report: dict[str, Any], target_id: int, cover_id: int,
                                    target_frame: tuple[float, float, float, float],
                                    foreground_pid: int, fixture_pid: int) -> None:
    if any(type(value) is not int or value <= 0 for value in
           (target_id, cover_id, foreground_pid, fixture_pid)):
        raise unittest.SkipTest("Cannot prove cover z-order: a required window or process identity is malformed")
    if classify_cover_registration(report, cover_id, fixture_pid, target_frame) != "ready":
        raise unittest.SkipTest("Fixture cover is still pending WindowServer registration")
    windows = validated_visible_windows(report)
    identifiers = [window["window_id"] for window in windows]
    if identifiers.count(target_id) != 1 or identifiers.count(cover_id) != 1:
        raise unittest.SkipTest("Cannot prove unique fixture target and cover window identities")
    target_index, cover_index = identifiers.index(target_id), identifiers.index(cover_id)
    target, cover = windows[target_index], windows[cover_index]
    if target.get("owner_pid") != fixture_pid or cover.get("owner_pid") != fixture_pid \
            or not rectangles_close(rect_from_window(target) or (), target_frame):
        raise unittest.SkipTest("Fixture cover and target do not match the proven window identity and target frame")
    measured_cover_frame = rect_from_window(cover)
    if measured_cover_frame is None or not frame_contains(
            measured_cover_frame, target_frame, MINIMUM_MEASURED_COVER_CLEARANCE):
        raise unittest.SkipTest("Measured fixture cover does not fully contain the target with the required edge clearance")
    require_frame_inside_reported_display(report, measured_cover_frame, "cover frame")
    if cover_index + 1 != target_index:
        raise unittest.SkipTest("Fixture cover is not immediately above its target in WindowServer order")
    foreground = [window for window in windows if window.get("owner_pid") == foreground_pid]
    if not foreground:
        raise unittest.SkipTest("Cannot prove original foreground windows remain above the cover")
    for window in foreground:
        if identifiers.index(window["window_id"]) >= cover_index:
            raise unittest.SkipTest("Fixture cover is not behind every original foreground window")
        if rectangles_overlap(measured_cover_frame, rect_from_window(window) or ()):
            raise unittest.SkipTest(f"Original foreground window {window['window_id']} intersects the expanded cover frame")


def classify_cover_registration(report: dict[str, Any], cover_id: int, fixture_pid: int,
                                target_frame: tuple[float, float, float, float],
                                appkit_visible: bool = True) -> str:
    if type(appkit_visible) is not bool:
        raise unittest.SkipTest("Fixture cover visibility state is malformed")
    windows = validated_visible_windows(report)
    matches = [window for window in windows if window.get("window_id") == cover_id]
    if not matches:
        return "pending"
    if len(matches) != 1 or matches[0].get("owner_pid") != fixture_pid \
            or matches[0].get("layer") != 0 \
            or rect_from_window(matches[0]) is None \
            or not frame_contains(rect_from_window(matches[0]) or (), target_frame,
                                  MINIMUM_MEASURED_COVER_CLEARANCE):
        raise unittest.SkipTest("Fixture cover registration has an invalid identity or frame")
    if not appkit_visible:
        raise unittest.SkipTest("Fixture cover is not locally visible")
    return "ready"


def require_cover_mutation_evidence(cover_result: dict[str, Any], report: dict[str, Any],
                                   target_id: int, cover_id: int, fixture_pid: int) -> None:
    evidence = cover_result.get("occlusion_evidence")
    if not isinstance(evidence, dict):
        raise AssertionError("Fixture did not report the evidence used to authorize marker mutation")
    required_true = (
        "target_window_server_on_screen", "cover_window_server_on_screen",
        "cover_inside_display", "cover_immediately_above_target",
        "foreground_windows_ahead_and_disjoint", "cover_appkit_is_visible",
        "cover_appkit_is_opaque", "cover_appkit_background_is_opaque_black",
    )
    if any(evidence.get(key) is not True for key in required_true):
        raise AssertionError(f"Fixture cover proof is incomplete: {evidence!r}")
    if type(evidence.get("target_appkit_occlusion_visible")) is not bool:
        raise AssertionError("Fixture did not report the observational AppKit occlusion state")
    if evidence.get("target_window_id") != target_id or evidence.get("cover_window_id") != cover_id \
            or cover_result.get("target_window_id") != target_id \
            or cover_result.get("cover_window_id") != cover_id:
        raise AssertionError("Fixture cover proof IDs do not match the command result")
    if evidence.get("target_window_server_owner_pid") != fixture_pid \
            or evidence.get("cover_window_server_owner_pid") != fixture_pid \
            or evidence.get("target_window_server_layer") != 0 \
            or evidence.get("cover_window_server_layer") != 0:
        raise AssertionError("Fixture cover proof did not confirm the expected owners and layer")
    for key in ("cover_window_server_alpha", "cover_appkit_alpha_value"):
        value = evidence.get(key)
        if not finite_number(value) or abs(value - 1.0) > 0.001:
            raise AssertionError(f"Fixture cover proof did not confirm opaque alpha: {key}={value!r}")
    clearance = evidence.get("minimum_measured_clearance")
    if not finite_number(clearance) or clearance < MINIMUM_MEASURED_COVER_CLEARANCE:
        raise AssertionError(f"Fixture cover proof reported insufficient edge clearance: {clearance!r}")
    measured_clearance = evidence.get("measured_cover_clearance")
    if not finite_number(measured_clearance) or measured_clearance < MINIMUM_MEASURED_COVER_CLEARANCE:
        raise AssertionError(f"Measured WindowServer cover clearance was too small: {measured_clearance!r}")

    windows = validated_visible_windows(report)
    target_matches = [window for window in windows if window.get("window_id") == target_id]
    cover_matches = [window for window in windows if window.get("window_id") == cover_id]
    if len(target_matches) != 1 or len(cover_matches) != 1:
        raise AssertionError("WindowServer readback did not contain exactly the proven target and cover")
    target_window, cover_window = target_matches[0], cover_matches[0]
    if target_window.get("owner_pid") != fixture_pid or cover_window.get("owner_pid") != fixture_pid \
            or target_window.get("layer") != evidence.get("target_window_server_layer") \
            or cover_window.get("layer") != evidence.get("cover_window_server_layer") \
            or abs(float(cover_window["alpha"]) - evidence["cover_window_server_alpha"]) > 0.001:
        raise AssertionError("Fixture proof fields do not match the measured WindowServer records")
    target_frame = rect_from_window(target_window)
    cover_frame = rect_from_window(cover_window)
    evidence_target_frame = evidence.get("target_window_server_frame")
    evidence_cover_frame = evidence.get("cover_window_server_frame")
    measured_target_frame = rect_from_window(evidence_target_frame) \
        if isinstance(evidence_target_frame, dict) else None
    measured_cover_frame = rect_from_window(evidence_cover_frame) \
        if isinstance(evidence_cover_frame, dict) else None
    if target_frame is None or cover_frame is None or measured_target_frame is None \
            or measured_cover_frame is None \
            or not rectangles_close(measured_target_frame, target_frame) \
            or not rectangles_close(measured_cover_frame, cover_frame) \
            or not frame_contains(cover_frame, target_frame, MINIMUM_MEASURED_COVER_CLEARANCE):
        raise AssertionError("Fixture proof bounds do not match the measured cover containment")


def sample_cursor(status: dict[str, Any]) -> tuple[float, float]:
    point = status.get("cursor_display")
    if not isinstance(point, dict) or not finite_number(point.get("x")) or not finite_number(point.get("y")):
        raise unittest.SkipTest("mac_status could not provide the required before/after cursor sample")
    return float(point["x"]), float(point["y"])


def active_app_pid(mcp: MCPStdio, bundle_id: str) -> int:
    result, _ = require_success(mcp, "mac_list_apps", {})
    apps = [item for item in result.get("apps", []) if item.get("bundle_id") == bundle_id]
    active = [item for item in apps if item.get("active") is True]
    if len(active) != 1 or type(active[0].get("pid")) is not int or active[0]["pid"] <= 0:
        raise unittest.SkipTest("mac_list_apps could not prove exactly one active foreground process")
    return active[0]["pid"]


def assert_desktop_ready(test: unittest.TestCase, status: dict[str, Any],
                         original_bundle: str | None = None, original_name: str | None = None) -> None:
    required_false = {"screen_locked": False}
    for key, expected in required_false.items():
        if status.get(key) is not expected:
            reason = "screen is locked" if key == "screen_locked" else f"{key} is not safe"
            if original_bundle is None:
                test.skipTest(f"Desktop preflight refused: {reason}")
            test.fail(f"Desktop safety changed during the live test: {reason}")
    if status.get("curtain_state") != "off":
        if original_bundle is None:
            test.skipTest(f"Desktop preflight refused: Screen Curtain is {status.get('curtain_state')!r}")
        test.fail(f"Desktop safety changed during the live test: Screen Curtain is {status.get('curtain_state')!r}")
    if status.get("screen_recording") is not True or status.get("accessibility") is not True:
        if original_bundle is None:
            test.skipTest("Desktop preflight refused: Screen Recording and Accessibility must already be granted")
        test.fail("Desktop permissions changed during the live test")
    bundle_id = status.get("frontmost_bundle_id")
    app_name = status.get("frontmost_app")
    if not isinstance(bundle_id, str) or "." not in bundle_id or not isinstance(app_name, str) or not app_name.strip():
        if original_bundle is None:
            test.skipTest("Desktop preflight refused: the foreground app is unknown")
        test.fail("The foreground app became unknown during the live test")
    if bundle_id in PROTECTED_AUTH_BUNDLE_IDS:
        if original_bundle is None:
            test.skipTest(f"Desktop preflight refused: protected authentication app {bundle_id} is foreground")
        test.fail(f"A protected authentication app became foreground: {bundle_id}")
    if original_bundle is not None and (bundle_id != original_bundle or app_name != original_name):
        test.fail("The original foreground app changed during the live test")
    if status.get("display_available") is not True or not isinstance(status.get("displays"), list) \
            or not status["displays"]:
        if original_bundle is None:
            test.skipTest("Desktop preflight refused: no complete display geometry is available")
        test.fail("Display geometry became unavailable during the live test")


def computer_use_screenshot(mcp: MCPStdio, bundle_id: str, window_id: int):
    result, error, content = mcp.call("mac_computer_use", {
        "app": bundle_id, "action": "screenshot", "background": True,
        "window_id": window_id, "full_resolution": True, "keep_alive_when_occluded": True,
    }, timeout=60)
    if error is not None:
        raise AssertionError(f"mac_computer_use screenshot failed: {error.get('code')}: {error.get('message')}")
    blocks = [item for item in content if isinstance(item, dict) and item.get("type") == "image"]
    if len(blocks) != 1 or blocks[0].get("mimeType") != "image/jpeg" or not isinstance(blocks[0].get("data"), str):
        raise AssertionError("mac_computer_use did not return exactly one JPEG image block")
    try:
        image = base64.b64decode(blocks[0]["data"], validate=True)
    except (binascii.Error, ValueError):
        raise AssertionError("mac_computer_use returned invalid base64 image bytes") from None
    if len(image) < 4 or image[:2] != b"\xff\xd8" or image[-2:] != b"\xff\xd9":
        raise AssertionError("mac_computer_use returned invalid JPEG bytes")
    return result, image


def verify_marker(executable: Path, app: Path, suffix: str, metadata: dict[str, Any], image: bytes,
                  state: str) -> dict[str, Any]:
    frame = metadata.get("presentation_frame")
    width, height = metadata.get("width"), metadata.get("height")
    if not isinstance(frame, dict) or not finite_number(frame.get("width")) or not finite_number(frame.get("height")) \
            or not isinstance(width, int) or isinstance(width, bool) or not isinstance(height, int) or isinstance(height, bool):
        raise AssertionError("Screenshot metadata did not contain native window and image dimensions")
    command = [str(executable), "--verify-marker", suffix, str(frame["width"]), str(frame["height"]),
               str(width), str(height), state, "compact"]
    result = subprocess.run(command, cwd=app, input=image, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, check=False, timeout=20)
    try:
        report = json.loads(result.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise AssertionError("Independent screenshot marker verifier returned invalid JSON") from None
    if result.returncode != 0 or not isinstance(report, dict) or report.get("valid") is not True:
        raise AssertionError(f"Independent {state} marker pixel verification failed: {report!r}")
    actual = report.get("actual_pixel_size")
    if not isinstance(actual, dict) or actual.get("width") != width or actual.get("height") != height:
        raise AssertionError("JPEG pixel dimensions did not match mac_computer_use metadata")
    return report


def require_native_size(metadata: dict[str, Any], report: dict[str, Any], display: dict[str, Any]) -> None:
    if metadata.get("full_resolution") is not True or metadata.get("background") is not True \
            or metadata.get("mode") != "background_window":
        raise AssertionError("The screenshot was not a full-resolution background-window capture")
    frame = metadata.get("presentation_frame")
    if not isinstance(frame, dict) or not all(finite_number(frame.get(key)) for key in ("x", "y", "width", "height")):
        raise AssertionError("The screenshot had no exact visible window frame")
    expected_width = round(frame["width"] * display["scale_x"])
    expected_height = round(frame["height"] * display["scale_y"])
    actual = report.get("actual_pixel_size")
    if metadata.get("width") != expected_width or metadata.get("height") != expected_height \
            or not isinstance(actual, dict) or actual.get("width") != expected_width or actual.get("height") != expected_height:
        raise AssertionError(
            f"Screenshot was not native-size for display scale {display['scale_x']}x{display['scale_y']}: "
            f"metadata={metadata.get('width')}x{metadata.get('height')}, expected={expected_width}x{expected_height}"
        )


def display_for_frame(report: dict[str, Any], frame: tuple[float, float, float, float]) -> dict[str, Any]:
    displays = report.get("displays")
    if not isinstance(displays, list):
        raise unittest.SkipTest("Cannot verify native image size: display pixel geometry is unavailable")
    x, y, width, height = frame
    matches = []
    for display in displays:
        if not isinstance(display, dict):
            continue
        bounds = rect_from_window(display)
        if bounds is None or not finite_number(display.get("scale_x")) or not finite_number(display.get("scale_y")):
            continue
        bx, by, bw, bh = bounds
        if x >= bx and y >= by and x + width <= bx + bw and y + height <= by + bh:
            matches.append(display)
    if len(matches) != 1:
        raise unittest.SkipTest("Cannot prove one native display scale for the complete fixture window")
    return matches[0]


def appkit_candidate_to_quartz(display: dict[str, Any], frame: tuple[float, float, float, float]) \
        -> tuple[float, float, float, float]:
    x, y, width, height = frame
    qx = display["x"] + (x - display["appkit_x"])
    qy = display["y"] + display["height"] - ((y - display["appkit_y"]) + height)
    return float(qx), float(qy), float(width), float(height)


def quartz_candidate_to_appkit(display: dict[str, Any], frame: tuple[float, float, float, float]) \
        -> tuple[float, float, float, float]:
    x, y, width, height = frame
    appkit_x = display["appkit_x"] + (x - display["x"])
    appkit_y = display["appkit_y"] + display["height"] - ((y - display["y"]) + height)
    return float(appkit_x), float(appkit_y), float(width), float(height)


def choose_safe_appkit_frame(report: dict[str, Any], foreground_pid: int,
                             width: float = 220, height: float = 180) \
        -> tuple[dict[str, float], dict[str, Any], tuple[float, float, float, float]]:
    if report.get("complete") is not True:
        raise unittest.SkipTest(
            f"Cannot place the compact fixture safely before launch: desktop geometry is incomplete ({report.get('reason') or 'unknown'})"
        )
    windows = validated_visible_windows(report)
    foreground = foreground_windows(report, foreground_pid)
    displays = report.get("displays")
    if not isinstance(displays, list):
        raise unittest.SkipTest("Cannot place the compact fixture safely before launch: windows or displays are unavailable")
    for display in displays:
        if not isinstance(display, dict):
            continue
        values = [display.get(key) for key in (
            "visible_appkit_x", "visible_appkit_y", "visible_appkit_width", "visible_appkit_height",
            "appkit_x", "appkit_y", "x", "y", "width", "height",
        )]
        if not all(finite_number(value) for value in values):
            continue
        vx, vy, vw, vh, appkit_x, appkit_y, qx, qy, qw, qh = map(float, values)
        if vw < width + 2 * COVER_MARGIN or vh < height + 2 * COVER_MARGIN or qw <= 0 or qh <= 0:
            continue
        max_x, max_y = vx + vw - width, vy + vh - height
        first_x, first_y = vx + COVER_MARGIN, vy + COVER_MARGIN
        last_x, last_y = max_x - COVER_MARGIN, max_y - COVER_MARGIN
        x_positions = [first_x]
        y_positions = [first_y]
        x_positions.extend(first_x + offset for offset in range(10, int(max(10, last_x - first_x)), 10))
        y_positions.extend(first_y + offset for offset in range(10, int(max(10, last_y - first_y)), 10))
        x_positions.append(last_x)
        y_positions.append(last_y)
        visible_frame = (vx, vy, vw, vh)
        for y_pos in y_positions:
            for x_pos in x_positions:
                candidate = (x_pos, y_pos, width, height)
                cover_appkit_frame = expanded_frame(candidate)
                if not frame_contains(visible_frame, cover_appkit_frame):
                    continue
                quartz_frame = appkit_candidate_to_quartz(display, candidate)
                padded = expanded_frame(quartz_frame)
                clear = True
                for window in foreground:
                    other = rect_from_window(window)
                    if other is None:
                        raise unittest.SkipTest("Cannot place the compact fixture safely: foreground window bounds are invalid")
                    if rectangles_overlap(padded, other):
                        clear = False
                        break
                if clear:
                    return ({"x": x_pos, "y": y_pos, "width": width, "height": height},
                            display, quartz_frame)
    raise unittest.SkipTest(
        f"No {width:g} by {height:g} point rectangle avoids the original foreground windows; no app was launched"
    )


def contract_window(window_id: int, owner_pid: int, frame: tuple[float, float, float, float]) -> dict[str, Any]:
    x, y, width, height = frame
    return {"window_id": window_id, "owner_pid": owner_pid, "layer": 0, "alpha": 1.0,
            "on_screen": True,
            "x": x, "y": y, "width": width, "height": height}


def contract_display(frame: tuple[float, float, float, float] = (0, 0, 600, 400)) -> dict[str, Any]:
    x, y, width, height = frame
    return {"x": x, "y": y, "width": width, "height": height}


class OcclusionSafetyContractTests(unittest.TestCase):
    def test_frame_selection_ignores_background_windows_but_avoids_foreground(self) -> None:
        report = {
            "complete": True,
            "windows": [
                contract_window(10, 100, (1, 219, 220, 180)),
                contract_window(11, 200, (231, 219, 220, 180)),
            ],
            "displays": [{
                "x": 0, "y": 0, "width": 600, "height": 400,
                "appkit_x": 0, "appkit_y": 0,
                "visible_appkit_x": 0, "visible_appkit_y": 0,
                "visible_appkit_width": 600, "visible_appkit_height": 400,
                "scale_x": 1.0, "scale_y": 1.0,
            }],
        }
        frame, _display, quartz = choose_safe_appkit_frame(report, foreground_pid=100)
        self.assertEqual(frame, {"x": 232.0, "y": 2.0, "width": 220, "height": 180})
        self.assertTrue(rectangles_overlap(quartz, rect_from_window(report["windows"][1]) or ()))
        require_foreground_clearance(report, quartz, foreground_pid=100)

    def test_selection_keeps_expanded_cover_margin_inside_visible_display(self) -> None:
        display = {
            "x": 0, "y": 0, "width": 224, "height": 184,
            "appkit_x": 0, "appkit_y": 0,
            "visible_appkit_x": 0, "visible_appkit_y": 0,
            "visible_appkit_width": 224, "visible_appkit_height": 184,
            "scale_x": 1.0, "scale_y": 1.0,
        }
        report = {"complete": True,
                  "windows": [contract_window(10, 100, (500, 500, 100, 100))],
                  "displays": [display]}
        frame, _selected_display, _quartz = choose_safe_appkit_frame(report, foreground_pid=100)
        appkit_frame = (frame["x"], frame["y"], frame["width"], frame["height"])
        cover_frame = expanded_frame(appkit_frame)
        visible_frame = (0.0, 0.0, 224.0, 184.0)
        self.assertEqual((frame["x"], frame["y"]), (2.0, 2.0))
        self.assertTrue(frame_contains(visible_frame, cover_frame))
        self.assertEqual((cover_frame[0], cover_frame[1]), (0.0, 0.0))

        too_small = {**display, "width": 223, "height": 183,
                     "visible_appkit_width": 223, "visible_appkit_height": 183}
        with self.assertRaises(unittest.SkipTest):
            choose_safe_appkit_frame({**report, "displays": [too_small]}, foreground_pid=100)

    def test_foreground_clearance_includes_the_expanded_cover_edges(self) -> None:
        target = (200.0, 200.0, 220.0, 180.0)
        report = {"complete": True, "windows": [contract_window(10, 100, (199, 200, 1, 180))]}
        self.assertFalse(rectangles_overlap(target, rect_from_window(report["windows"][0]) or ()))
        with self.assertRaises(unittest.SkipTest):
            require_foreground_clearance(report, target, foreground_pid=100)

    def test_appkit_quartz_frame_conversion_round_trips_on_offset_display(self) -> None:
        display = {"x": 100.0, "y": -40.0, "width": 600.0, "height": 400.0,
                   "appkit_x": -500.0, "appkit_y": 75.0}
        appkit = (231.0, 101.0, 220.0, 180.0)
        quartz = appkit_candidate_to_quartz(display, appkit)
        self.assertEqual(quartz, (831.0, 154.0, 220.0, 180.0))
        self.assertTrue(rectangles_close(quartz_candidate_to_appkit(display, quartz), appkit, tolerance=0.0))

    def test_notification_probe_report_requires_exact_fixture_identity(self) -> None:
        bundle_id = f"{FIXTURE_BUNDLE_PREFIX}{'a' * 32}"
        report = {"ok": True, "bundle_id": bundle_id, "pid": 1234, "window_id": 456,
                  "original_enabled": False, "restore_previous_enabled": True,
                  "restored_enabled": False}
        self.assertFalse(validate_notification_probe_report(report, bundle_id, 1234, 456))
        for changed in (
            {**report, "bundle_id": "com.apple.TextEdit"},
            {**report, "pid": 4321},
            {**report, "window_id": 654},
            {**report, "restored_enabled": True},
        ):
            with self.subTest(changed=changed):
                with self.assertRaises(unittest.SkipTest):
                    validate_notification_probe_report(changed, bundle_id, 1234, 456)
        with self.assertRaises(unittest.SkipTest):
            validate_notification_probe_report(report, f"{FIXTURE_BUNDLE_PREFIX}{'A' * 32}", 1234, 456)
        with self.assertRaises(unittest.SkipTest):
            validate_notification_probe_report(
                report, f"{FIXTURE_BUNDLE_PREFIX}extra.{ 'a' * 32 }", 1234, 456)

    def test_initial_fixture_must_be_uncovered_and_behind_all_foreground_windows(self) -> None:
        frame = (200.0, 200.0, 220.0, 180.0)
        report = {"complete": True, "windows": [
            contract_window(1, 100, (0, 0, 100, 100)),
            contract_window(2, 200, frame),
            contract_window(3, 300, frame),
        ]}
        require_initial_uncovered_order(report, 2, frame, 100, anchor_id=1, fixture_pid=200)

        occluded = {"complete": True, "windows": [report["windows"][0], report["windows"][2], report["windows"][1]]}
        with self.assertRaises(unittest.SkipTest):
            require_initial_uncovered_order(occluded, 2, frame, 100, anchor_id=1, fixture_pid=200)

        foreground_overlap = {"complete": True, "windows": [
            contract_window(1, 100, frame), report["windows"][1],
        ]}
        with self.assertRaises(unittest.SkipTest):
            require_initial_uncovered_order(foreground_overlap, 2, frame, 100, anchor_id=1, fixture_pid=200)

    def test_cover_must_be_immediately_above_target_and_behind_foreground(self) -> None:
        frame = (200.0, 200.0, 220.0, 180.0)
        measured_cover = (199.0, 199.0, 222.0, 182.0)
        report = {"complete": True, "windows": [
            contract_window(1, 100, (0, 0, 100, 100)),
            contract_window(4, 200, measured_cover),
            contract_window(2, 200, frame),
            contract_window(3, 300, frame),
        ], "displays": [contract_display()]}
        require_cover_behind_foreground(report, 2, 4, frame, 100, 200)

        cover_past_display_edge = {**report, "displays": [contract_display((0, 0, 420, 400))]}
        with self.assertRaises(unittest.SkipTest):
            require_cover_behind_foreground(cover_past_display_edge, 2, 4, frame, 100, 200)

        cover_in_front = {"complete": True, "windows": [report["windows"][1], report["windows"][0],
                                                            report["windows"][2], report["windows"][3]]}
        with self.assertRaises(unittest.SkipTest):
            require_cover_behind_foreground(cover_in_front, 2, 4, frame, 100, 200)

        non_adjacent = {"complete": True, "windows": [report["windows"][0], report["windows"][1],
                                                        report["windows"][3], report["windows"][2]]}
        with self.assertRaises(unittest.SkipTest):
            require_cover_behind_foreground(non_adjacent, 2, 4, frame, 100, 200)

        foreground_in_cover_margin = {"complete": True, "windows": [
            contract_window(1, 100, (199, 200, 1, 180)), report["windows"][1],
            report["windows"][2],
        ], "displays": report["displays"]}
        with self.assertRaises(unittest.SkipTest):
            require_cover_behind_foreground(foreground_in_cover_margin, 2, 4, frame, 100, 200)

    def test_measured_cover_requires_full_target_containment_and_edge_clearance(self) -> None:
        frame = (200.0, 200.0, 220.0, 180.0)
        self.assertTrue(frame_contains((199.0, 199.0, 222.0, 182.0), frame,
                                      MINIMUM_MEASURED_COVER_CLEARANCE))
        for inset_or_too_tight in (
            (201.0, 199.0, 218.0, 182.0),  # one point of target is uncovered on the left
            (199.0, 200.0, 222.0, 180.0),  # no vertical edge clearance
            (199.5, 199.0, 221.5, 182.0),  # less than one point on each horizontal edge
        ):
            with self.subTest(cover=inset_or_too_tight):
                self.assertFalse(frame_contains(inset_or_too_tight, frame,
                                                MINIMUM_MEASURED_COVER_CLEARANCE))

    def test_cover_registration_transitions_from_pending_to_ready(self) -> None:
        frame = (200.0, 200.0, 220.0, 180.0)
        foreground = contract_window(1, 100, (0, 0, 100, 100))
        target = contract_window(2, 200, frame)
        pending = {"complete": True, "windows": [foreground, target]}
        self.assertEqual(classify_cover_registration(pending, 4, 200, frame), "pending")

        registered = {"complete": True, "windows": [
            foreground, contract_window(4, 200, (199, 199, 222, 182)), target,
        ], "displays": [contract_display()]}
        with self.assertRaises(unittest.SkipTest):
            classify_cover_registration(registered, 4, 200, frame, appkit_visible=False)
        self.assertEqual(classify_cover_registration(registered, 4, 200, frame), "ready")
        require_cover_behind_foreground(registered, 2, 4, frame, 100, 200)

        for malformed_cover in (
            contract_window(4, 300, (199, 199, 222, 182)),
            contract_window(4, 200, frame),
            contract_window(4, 200, (201, 200, 218, 180)),
        ):
            invalid = {"complete": True, "windows": [foreground, malformed_cover, target]}
            with self.subTest(cover=malformed_cover):
                with self.assertRaises(unittest.SkipTest):
                    classify_cover_registration(invalid, 4, 200, frame)

    def test_live_cover_response_validation_accepts_stale_appkit_visible(self) -> None:
        target_frame = (200.0, 200.0, 220.0, 180.0)
        cover_frame = (199.0, 199.0, 222.0, 182.0)
        report = {"complete": True, "windows": [
            contract_window(4, 200, cover_frame), contract_window(2, 200, target_frame),
        ], "displays": [contract_display()]}
        evidence: dict[str, Any] = {
            "target_window_id": 2, "target_window_server_owner_pid": 200,
            "target_window_server_layer": 0, "target_window_server_on_screen": True,
            "target_window_server_frame": dict(zip(("x", "y", "width", "height"), target_frame)),
            "cover_window_id": 4, "cover_window_server_owner_pid": 200,
            "cover_window_server_layer": 0, "cover_window_server_on_screen": True,
            "cover_window_server_alpha": 1.0,
            "cover_window_server_frame": dict(zip(("x", "y", "width", "height"), cover_frame)),
            "cover_inside_display": True, "cover_immediately_above_target": True,
            "foreground_windows_ahead_and_disjoint": True, "measured_cover_clearance": 1.0,
            "minimum_measured_clearance": 1.0,
            "target_appkit_occlusion_visible": True,
            "cover_appkit_is_visible": True, "cover_appkit_is_opaque": True,
            "cover_appkit_alpha_value": 1.0, "cover_appkit_background_is_opaque_black": True,
        }
        result = {"target_window_id": 2, "cover_window_id": 4, "occlusion_evidence": evidence}
        require_cover_mutation_evidence(result, report, 2, 4, 200)

        for invalid_evidence in (
            {**evidence, "cover_appkit_is_visible": False},
            {**evidence, "cover_window_server_on_screen": False},
            {**evidence, "cover_window_server_alpha": 0.5},
            {**evidence, "cover_appkit_alpha_value": 0.5},
            {**evidence, "cover_appkit_is_opaque": False},
            {**evidence, "cover_appkit_background_is_opaque_black": False},
            {**evidence, "cover_immediately_above_target": False},
            {**evidence, "measured_cover_clearance": 0.5},
            {**evidence, "cover_window_server_frame": {
                "x": 201.0, "y": 199.0, "width": 218.0, "height": 182.0,
            }},
            {**evidence, "cover_window_server_frame": {
                "x": 199.0, "y": 200.0, "width": 222.0, "height": 180.0,
            }},
        ):
            with self.subTest(evidence=invalid_evidence):
                with self.assertRaises(AssertionError):
                    require_cover_mutation_evidence(
                        {**result, "occlusion_evidence": invalid_evidence}, report, 2, 4, 200)

    def test_swift_cover_proof_accepts_stale_appkit_visible_and_rejects_unsafe_cover(self) -> None:
        BUILD_ROOT.mkdir(parents=True, exist_ok=True)
        suffix = "a" * 32
        bundle_id = f"{FIXTURE_BUNDLE_PREFIX}{suffix}"
        with tempfile.TemporaryDirectory(prefix="window-occlusion-contract-", dir=BUILD_ROOT) as directory:
            folder = Path(directory)
            _app, executable, _command, _result, _stop, _info = build_fixture(folder, bundle_id, suffix)
            result = subprocess.run(
                [str(executable), "--occlusion-cover-proof-contract"], cwd=folder,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=30,
            )
        try:
            report = json.loads(result.stdout.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self.fail("Swift cover proof contract returned invalid JSON")
        self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", errors="replace"))
        self.assertEqual(report, {
            "authoritative_cover_accepted_when_appkit_reports_visible": True,
            "invisible_cover_rejected": True,
            "window_server_off_screen_cover_rejected": True,
            "window_server_translucency_rejected": True,
            "appkit_translucency_rejected": True,
            "nonopaque_cover_rejected": True,
            "nonblack_background_rejected": True,
            "partial_measured_cover_rejected": True,
            "insufficient_edge_clearance_rejected": True,
            "incorrect_order_rejected": True,
        })

    def test_malformed_window_identity_and_geometry_fail_closed(self) -> None:
        frame = (200.0, 200.0, 220.0, 180.0)
        good_target = contract_window(2, 200, frame)
        malformed_records = [
            {"owner_pid": 200, "layer": 0, "alpha": 1.0, "x": 200, "y": 200, "width": 220, "height": 180},
            {**good_target, "width": math.nan},
            {**good_target, "window_id": True},
        ]
        for target in malformed_records:
            with self.subTest(target=target):
                report = {"complete": True, "windows": [contract_window(1, 100, (0, 0, 100, 100)), target]}
                with self.assertRaises(unittest.SkipTest):
                    require_initial_uncovered_order(report, 2, frame, 100, anchor_id=1, fixture_pid=200)


def write_fixture_command(path: Path, identifier: str, operation: str, **fields: Any) -> None:
    payload = {"id": identifier, "operation": operation, **fields}
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(payload, sort_keys=True), encoding="utf-8")
    temporary.replace(path)


def wait_for_result(path: Path, identifier: str, timeout: float = 8) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            result = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(result, dict) and result.get("id") == identifier:
                return result
        except (OSError, json.JSONDecodeError):
            pass
        time.sleep(0.1)
    raise AssertionError(f"Fixture did not acknowledge local command {identifier}")


def wait_for_uncovered_fixture(executable: Path, app: Path, cover_id: int, target_id: int,
                              target_pid: int, target_frame: tuple[float, float, float, float],
                              timeout: float = 3) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    last_reason = "WindowServer has not reported a complete window list"
    while time.monotonic() < deadline:
        report = read_desktop(executable, app)
        windows = report.get("windows")
        if report.get("complete") is True and isinstance(windows, list):
            cover_present = any(isinstance(item, dict) and item.get("window_id") == cover_id for item in windows)
            target = next((item for item in windows if isinstance(item, dict)
                           and item.get("window_id") == target_id and item.get("owner_pid") == target_pid), None)
            if not cover_present and target is not None \
                    and rectangles_close(rect_from_window(target) or (), target_frame):
                return report
            last_reason = "cover is still listed or the original fixture target is no longer present at its proven frame"
        else:
            last_reason = f"WindowServer geometry is incomplete ({report.get('reason') or 'unknown'})"
        time.sleep(0.1)
    raise AssertionError(f"Could not prove the cover disappeared while the original fixture target stayed live: {last_reason}")


@unittest.skipUnless(os.environ.get("MACCONTROL_RUN_OCCLUSION_GUI") == "1", ENV_SKIP)
class WindowOcclusionKeepAliveLiveAcceptance(unittest.TestCase):
    def test_native_screenshot_updates_while_own_window_is_covered(self) -> None:
        server_value = os.environ.get("MAC_CONTROL_SERVER")
        if not server_value or not Path(server_value).is_file() or not os.access(server_value, os.X_OK):
            self.skipTest("Set MAC_CONTROL_SERVER to the freshly built executable MCP server")
        if not BUILD_ROOT.is_dir():
            self.skipTest("The project .build directory is missing; build it before the live acceptance")
        if not LSREGISTER.is_file():
            self.skipTest("Launch Services registration utility is unavailable; refusing to register a temporary app")

        suffix = uuid.uuid4().hex
        bundle_id = f"{FIXTURE_BUNDLE_PREFIX}{suffix}"
        server = Path(server_value)
        with tempfile.TemporaryDirectory(prefix="window-occlusion-fixture-", dir=BUILD_ROOT) as temp_name:
            folder = Path(temp_name)
            app, executable, command_path, result_path, stop_path, info_path = build_fixture(folder, bundle_id, suffix)
            mcp: MCPStdio | None = None
            registered = False
            launch_attempted = False
            fixture_pid: int | None = None
            target_id: int | None = None
            target_frame: tuple[float, float, float, float] | None = None
            original_bundle: str | None = None
            original_name: str | None = None
            original_pid: int | None = None
            cursor_before: tuple[float, float] | None = None
            spi_exercised = False
            spi_outcome = "not_reached"
            initial_occlusion_notifications: bool | None = None
            cleanup_errors: list[str] = []
            mcp = MCPStdio(server)
            try:
                mcp.request("initialize", {
                    "protocolVersion": "2025-11-25", "capabilities": {},
                    "clientInfo": {"name": "window-occlusion-live-acceptance", "version": "1"},
                })
                mcp.notify("notifications/initialized")
                baseline, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, baseline)
                original_bundle = baseline["frontmost_bundle_id"]
                original_name = baseline["frontmost_app"]
                cursor_before = sample_cursor(baseline)
                if original_bundle in PROTECTED_AUTH_BUNDLE_IDS:
                    self.skipTest(f"Protected authentication app {original_bundle} is foreground")
                original_pid = active_app_pid(mcp, original_bundle)
                progress("unlocked desktop, Screen Curtain off, permissions, foreground identity, and cursor recorded")

                prelaunch_desktop = read_desktop(executable, app)
                anchor_window_id = foreground_anchor_window_id(prelaunch_desktop, original_pid)
                fixture_appkit_frame, candidate_display, expected_quartz_frame = choose_safe_appkit_frame(
                    prelaunch_desktop, original_pid)
                require_foreground_clearance(prelaunch_desktop, expected_quartz_frame, original_pid)
                with info_path.open("rb") as stream:
                    fixture_info = plistlib.load(stream)
                fixture_info["MACCONTROLFixtureOcclusionFrame"] = fixture_appkit_frame
                qx, qy, qw, qh = expected_quartz_frame
                fixture_info["MACCONTROLFixtureOcclusionQuartzFrame"] = {
                    "x": qx, "y": qy, "width": qw, "height": qh,
                }
                fixture_info["MACCONTROLFixtureOcclusionFrontWindowID"] = anchor_window_id
                fixture_info["MACCONTROLFixtureOcclusionFrontPID"] = original_pid
                fixture_info["MACCONTROLFixtureOcclusionFrontBundleID"] = original_bundle
                with info_path.open("wb") as stream:
                    plistlib.dump(fixture_info, stream)
                progress(
                    "selected a compact frame avoiding only original foreground windows and anchor "
                    f"window {anchor_window_id} on display {candidate_display.get('display_id')}"
                )

                existing, _ = require_success(mcp, "mac_list_apps", {})
                if any(item.get("bundle_id") == bundle_id for item in existing.get("apps", [])):
                    self.fail("The unique fixture bundle ID was already running before registration")
                subprocess.run([str(executable), "--register"], cwd=app, check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                registered = True
                before_launch, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, before_launch, original_bundle, original_name)
                if sample_cursor(before_launch) != cursor_before:
                    self.fail("Cursor changed before fixture launch")

                launch_attempted = True
                launched, _ = require_success(mcp, "mac_launch_app", {"bundle_id": bundle_id, "background": True})
                if launched.get("bundle_id") != bundle_id or launched.get("active") is not False \
                        or type(launched.get("pid")) is not int or launched["pid"] <= 0:
                    self.fail("Background launch did not confirm the unique fixture process without activation")
                fixture_pid = launched["pid"]
                after_launch, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, after_launch, original_bundle, original_name)
                if sample_cursor(after_launch) != cursor_before:
                    self.fail("Cursor changed during background fixture launch")
                fixture_apps, _ = require_success(mcp, "mac_list_apps", {})
                matching_apps = [item for item in fixture_apps.get("apps", []) if item.get("bundle_id") == bundle_id]
                if len(matching_apps) != 1 or matching_apps[0].get("pid") != fixture_pid \
                        or matching_apps[0].get("active") is not False:
                    self.fail("mac_list_apps did not confirm exactly one inactive fixture process")
                progress("unique temporary fixture launched in background; foreground and cursor remained unchanged")

                desktop = None
                target = None
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    desktop = read_desktop(executable, app)
                    if desktop.get("complete") is True:
                        candidates = [item for item in desktop.get("windows", [])
                                      if isinstance(item, dict) and item.get("owner_pid") == fixture_pid
                                      and item.get("layer") == 0]
                        if len(candidates) == 1 and rect_from_window(candidates[0]) is not None:
                            target = candidates[0]
                            break
                    time.sleep(0.2)
                if target is None or desktop is None:
                    raise unittest.SkipTest("Fixture did not expose one complete, on-screen window rectangle")
                target_id = target.get("window_id")
                target_frame = rect_from_window(target)
                if type(target_id) is not int or target_id <= 0 or target_frame is None:
                    raise unittest.SkipTest("Fixture WindowServer identity or frame is invalid")
                if not rectangles_close(target_frame, expected_quartz_frame):
                    actual_appkit = quartz_candidate_to_appkit(candidate_display, target_frame)
                    raise unittest.SkipTest(
                        "Compact fixture frame did not match preflight: "
                        f"expected AppKit={format_frame((fixture_appkit_frame['x'], fixture_appkit_frame['y'], 220, 180))}, "
                        f"actual AppKit={format_frame(actual_appkit)}, expected Quartz={format_frame(expected_quartz_frame)}, "
                        f"actual Quartz={format_frame(target_frame)}"
                    )
                require_foreground_clearance(desktop, target_frame, original_pid)
                require_initial_uncovered_order(desktop, target_id, target_frame, original_pid,
                                                anchor_window_id, fixture_pid)
                display = display_for_frame(desktop, target_frame)
                progress("foreground windows precede the fixture; no overlapping window is ahead of its target")

                ready_status, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, ready_status, original_bundle, original_name)
                if sample_cursor(ready_status) != cursor_before:
                    self.fail("Cursor changed before the initial keep-alive screenshot")
                before_initial = read_desktop(executable, app)
                target_before_initial = fixture_window(before_initial, fixture_pid)
                if target_before_initial.get("window_id") != target_id \
                        or not rectangles_close(rect_from_window(target_before_initial) or (), target_frame):
                    raise unittest.SkipTest(
                        "Fixture window identity or geometry changed before the initial screenshot: "
                        f"expected id={target_id}, Quartz={format_frame(target_frame)}; "
                        f"actual id={target_before_initial.get('window_id')}, "
                        f"Quartz={format_frame(rect_from_window(target_before_initial))}"
                    )
                require_foreground_clearance(before_initial, target_frame, original_pid)
                require_initial_uncovered_order(before_initial, target_id, target_frame, original_pid,
                                                anchor_window_id, fixture_pid)

                try:
                    _initial_probe_report, initial_occlusion_notifications = run_fixture_notification_probe(
                        executable, app, bundle_id, fixture_pid, target_id)
                except unittest.SkipTest as error:
                    print(f"OCCLUSION RESTORATION READBACK: unavailable before arm: {error}", flush=True)
                    self.skipTest(f"Cannot establish the synthetic window's original occlusion state: {error}")
                progress(
                    "fixture-only notification probe restored its original value "
                    f"({initial_occlusion_notifications}); exact target identity verified"
                )

                initial, initial_image = computer_use_screenshot(mcp, bundle_id, target_id)
                if initial.get("pid") != fixture_pid or initial.get("window_id") != target_id:
                    self.fail("Initial screenshot selected a different fixture process or native window")
                if initial.get("foreground_app_before") != original_name or initial.get("foreground_app_after") != original_name \
                        or initial.get("foreground_changed") is not False:
                    self.fail("Initial screenshot reported a changed or unknown foreground app")
                if not rectangles_close(rect_from_window(initial.get("presentation_frame", {})) or (), target_frame):
                    actual_presentation = rect_from_window(initial.get("presentation_frame", {}))
                    self.fail(
                        "Initial screenshot frame did not match the WindowServer rectangle: "
                        f"expected Quartz={format_frame(target_frame)}, actual={format_frame(actual_presentation)}"
                    )
                keep_alive = initial.get("occlusion_keep_alive")
                keep_status = keep_alive.get("status") if isinstance(keep_alive, dict) else None
                spi_outcome = str(keep_status or "status_missing")
                if keep_status in {"unavailable", "not_armed"}:
                    reason = keep_alive.get("reason") if isinstance(keep_alive, dict) else None
                    print(f"RUNTIME CAPABILITY: {keep_status}: {reason or 'no runtime detail'}", flush=True)
                    self.skipTest(f"Runtime SPI capability is {keep_status}: {reason or 'no runtime detail'}")
                if keep_status not in {"enabled", "already_enabled"}:
                    self.fail(f"Initial screenshot did not arm runtime keep-alive: {keep_alive!r}")
                spi_exercised = True
                if not isinstance(initial.get("screenshot_id"), str) or not initial["screenshot_id"]:
                    self.fail("Initial screenshot did not return its fresh screenshot ID")
                initial_markers = verify_marker(executable, app, suffix, initial, initial_image, "initial")
                require_native_size(initial, initial_markers, display)
                status_after_initial, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, status_after_initial, original_bundle, original_name)
                if active_app_pid(mcp, original_bundle) != original_pid:
                    self.fail("Foreground process changed during the initial screenshot")
                if sample_cursor(status_after_initial) != cursor_before:
                    self.fail("Cursor changed during initial screenshot capture")
                progress(f"initial native-size screenshot verified; runtime SPI status={keep_status}")

                # Independent all-window and foreground preflight immediately before any cover.
                just_before_cover_status, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, just_before_cover_status, original_bundle, original_name)
                if sample_cursor(just_before_cover_status) != cursor_before:
                    self.fail("Cursor changed immediately before cover")
                if active_app_pid(mcp, original_bundle) != original_pid:
                    self.fail("Foreground bundle ID now belongs to a different process")
                before_cover = read_desktop(executable, app)
                live_target = fixture_window(before_cover, fixture_pid)
                if live_target.get("window_id") != target_id \
                        or not rectangles_close(rect_from_window(live_target) or (), target_frame):
                    raise unittest.SkipTest(
                        "Fixture geometry changed immediately before cover; refusing to raise it: "
                        f"expected id={target_id}, Quartz={format_frame(target_frame)}; "
                        f"actual id={live_target.get('window_id')}, "
                        f"Quartz={format_frame(rect_from_window(live_target))}"
                    )
                require_foreground_clearance(before_cover, target_frame, original_pid)
                require_initial_uncovered_order(before_cover, target_id, target_frame, original_pid,
                                                anchor_window_id, fixture_pid)
                # Recheck the foreground after the geometry read, then the fixture repeats its own
                # complete identity, foreground, and z-order proof immediately before ordering a cover.
                final_cover_preflight, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, final_cover_preflight, original_bundle, original_name)
                if sample_cursor(final_cover_preflight) != cursor_before:
                    self.fail("Cursor changed immediately before cover command dispatch")

                cover_command_id = uuid.uuid4().hex
                write_fixture_command(command_path, cover_command_id, "cover_and_mutate",
                                      frontmost_bundle_id=original_bundle, frontmost_pid=original_pid)
                cover_result = wait_for_result(result_path, cover_command_id)
                if cover_result.get("ok") is not True:
                    reason = cover_result.get("reason") or "fixture refused cover"
                    raise unittest.SkipTest(f"Fixture's final safety check refused cover: {reason}")
                if cover_result.get("covered") is not True or cover_result.get("marker_state") != "mutated":
                    self.fail(f"Fixture did not confirm cover followed by marker mutation: {cover_result!r}")
                if cover_result.get("target_occluded") is not True:
                    self.fail("Fixture did not confirm that the exact target window became occluded")
                if cover_result.get("app_is_active") is not False or cover_result.get("target_window_is_key") is not False \
                        or cover_result.get("cover_window_is_key") is not False:
                    self.fail("The fixture or cover became active/key while being raised")
                if cover_result.get("frontmost_bundle_id") != original_bundle \
                        or cover_result.get("frontmost_pid") != original_pid:
                    self.fail("The frontmost process changed while the fixture cover was raised")
                cover_id = cover_result.get("cover_window_id")
                if type(cover_id) is not int or cover_id <= 0 or cover_result.get("target_window_id") != target_id:
                    self.fail("Fixture cover result did not identify exactly the expected test and cover windows")
                expected_cover_appkit_frame = expanded_frame((
                    fixture_appkit_frame["x"], fixture_appkit_frame["y"], 220.0, 180.0,
                ))
                actual_cover_appkit_frame = rect_from_window(cover_result.get("cover_frame", {}))
                if actual_cover_appkit_frame is None \
                        or not rectangles_close(actual_cover_appkit_frame, expected_cover_appkit_frame):
                    self.fail(
                        "Fixture did not report the requested expanded AppKit cover frame: "
                        f"expected={format_frame(expected_cover_appkit_frame)}, "
                        f"actual={format_frame(actual_cover_appkit_frame)}"
                    )

                after_cover = read_desktop(executable, app)
                if after_cover.get("complete") is not True:
                    self.fail(f"WindowServer geometry became incomplete after cover: {after_cover.get('reason')}")
                require_cover_behind_foreground(after_cover, target_id, cover_id, target_frame,
                                                original_pid, fixture_pid)
                require_cover_mutation_evidence(cover_result, after_cover, target_id, cover_id, fixture_pid)

                after_cover_status, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, after_cover_status, original_bundle, original_name)
                if sample_cursor(after_cover_status) != cursor_before:
                    self.fail("Cursor changed while the fixture cover was active")
                second, second_image = computer_use_screenshot(mcp, bundle_id, target_id)
                if second.get("pid") != fixture_pid or second.get("window_id") != target_id \
                        or second.get("screenshot_id") == initial.get("screenshot_id"):
                    self.fail("Covered screenshot did not return a fresh frame for the same fixture window")
                if second.get("foreground_app_before") != original_name or second.get("foreground_app_after") != original_name \
                        or second.get("foreground_changed") is not False:
                    self.fail("Covered screenshot reported a changed or unknown foreground app")
                second_keep = second.get("occlusion_keep_alive")
                second_status = second_keep.get("status") if isinstance(second_keep, dict) else None
                if second_status not in {"enabled", "already_enabled"}:
                    self.fail(f"Covered screenshot lost runtime keep-alive: {second_keep!r}")
                if not rectangles_close(rect_from_window(second.get("presentation_frame", {})) or (), target_frame):
                    self.fail("Covered screenshot frame changed from the independently observed fixture rectangle")
                second_markers = verify_marker(executable, app, suffix, second, second_image, "mutated")
                require_native_size(second, second_markers, display)
                first_samples = initial_markers.get("sampled_squares", [])
                second_samples = second_markers.get("sampled_squares", [])
                if len(first_samples) != len(second_samples) or not first_samples:
                    self.fail("Independent marker verifier returned different or empty sample sets")
                if not any(first.get("actual_rgb_bin") != after.get("actual_rgb_bin")
                           for first, after in zip(first_samples, second_samples)):
                    self.fail("Covered screenshot did not contain any independently changed marker pixels")
                spi_outcome = str(second_status)
                final_covered_status, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, final_covered_status, original_bundle, original_name)
                if active_app_pid(mcp, original_bundle) != original_pid:
                    self.fail("Foreground process changed during the covered screenshot or marker verification")
                if sample_cursor(final_covered_status) != cursor_before:
                    self.fail("Cursor changed during covered screenshot or marker verification")
                progress(f"covered native-size screenshot showed mutated pixels; runtime SPI status={second_status}")

                uncover_id = uuid.uuid4().hex
                write_fixture_command(command_path, uncover_id, "uncover")
                uncovered = wait_for_result(result_path, uncover_id)
                if uncovered.get("ok") is not True or uncovered.get("covered") is not False:
                    self.fail(f"Fixture did not confirm uncover: {uncovered!r}")
                wait_for_uncovered_fixture(executable, app, cover_id, target_id, fixture_pid, target_frame)
                status_after_uncover, _ = require_success(mcp, "mac_status", {})
                assert_desktop_ready(self, status_after_uncover, original_bundle, original_name)
                if active_app_pid(mcp, original_bundle) != original_pid:
                    self.fail("Foreground process changed before server lifecycle cleanup")
                if sample_cursor(status_after_uncover) != cursor_before:
                    self.fail("Cursor changed before server lifecycle cleanup")
                print(f"PASS: live occlusion keep-alive; initial SPI={keep_status}, covered SPI={second_status}; native sizes and changed marker pixels verified", flush=True)
            finally:
                active_exception = __import__("sys").exc_info()[0] is not None
                observer: MCPStdio | None = None
                if launch_attempted:
                    try:
                        # Restore the desktop cover before closing the MCP session. Keep the fixture
                        # window alive until that session's lifecycle handler restores its SPI state.
                        cleanup_uncover_id = uuid.uuid4().hex
                        write_fixture_command(command_path, cleanup_uncover_id, "uncover")
                        if fixture_pid is not None:
                            try:
                                wait_for_result(result_path, cleanup_uncover_id, timeout=3)
                            except Exception as error:
                                cleanup_errors.append(f"uncover acknowledgement: {error}")
                    except Exception as error:
                        cleanup_errors.append(f"fixture uncover request: {error}")

                if mcp is not None:
                    try:
                        # Closing while the named target window still exists lets the owner restore
                        # the exact previous WindowServer notification setting.
                        mcp.close()
                    except Exception as error:
                        cleanup_errors.append(f"MCP close: {error}")
                    mcp = None

                if launch_attempted:
                    try:
                        if fixture_pid is None or target_id is None or target_frame is None:
                            raise unittest.SkipTest("Exact fixture PID/window/frame was never established")
                        after_close_desktop = read_desktop(executable, app)
                        target_after_close = fixture_window(after_close_desktop, fixture_pid)
                        if target_after_close.get("window_id") != target_id \
                                or not rectangles_close(rect_from_window(target_after_close) or (), target_frame):
                            raise unittest.SkipTest(
                                "Target was not live at the exact expected identity/frame after MCP close: "
                                f"expected id={target_id}, Quartz={format_frame(target_frame)}; "
                                f"actual id={target_after_close.get('window_id')}, "
                                f"Quartz={format_frame(rect_from_window(target_after_close))}"
                            )
                        _post_probe_report, post_close_value = run_fixture_notification_probe(
                            executable, app, bundle_id, fixture_pid, target_id)
                        if initial_occlusion_notifications is None:
                            cleanup_errors.append("post-close SPI readback had no pre-arm baseline for comparison")
                            print(
                                f"OCCLUSION RESTORATION READBACK: current={post_close_value}; "
                                "baseline unavailable",
                                flush=True,
                            )
                        elif post_close_value != initial_occlusion_notifications:
                            cleanup_errors.append(
                                "post-close synthetic-window SPI value did not match its pre-arm baseline "
                                f"({post_close_value} != {initial_occlusion_notifications})"
                            )
                            print("OCCLUSION RESTORATION READBACK: MISMATCH", flush=True)
                        else:
                            print(
                                "OCCLUSION RESTORATION READBACK: restored original synthetic-window value "
                                f"({post_close_value})",
                                flush=True,
                            )
                    except unittest.SkipTest as error:
                        cleanup_errors.append(f"post-close SPI readback unavailable: {error}")
                        print(f"OCCLUSION RESTORATION READBACK: unavailable: {error}", flush=True)
                    except Exception as error:
                        cleanup_errors.append(f"post-close SPI readback failed: {error}")
                        print(f"OCCLUSION RESTORATION READBACK: failed: {error}", flush=True)
                    finally:
                        stop_path.write_text("stop\n", encoding="utf-8")

                try:
                    # This second MCP process is used only for read-only status and process checks.
                    observer = MCPStdio(server)
                    observer.request("initialize", {
                        "protocolVersion": "2025-11-25", "capabilities": {},
                        "clientInfo": {"name": "window-occlusion-cleanup-observer", "version": "1"},
                    })
                    observer.notify("notifications/initialized")
                    if launch_attempted:
                        deadline = time.monotonic() + 8
                        running = []
                        while time.monotonic() < deadline:
                            try:
                                apps, _ = require_success(observer, "mac_list_apps", {}, timeout=10)
                                running = [item for item in apps.get("apps", [])
                                           if item.get("bundle_id") == bundle_id
                                           and (fixture_pid is None or item.get("pid") == fixture_pid)]
                            except Exception:
                                running = []
                            if not running:
                                break
                            time.sleep(0.2)
                        if running:
                            for item in running:
                                pid = item.get("pid")
                                if isinstance(pid, int):
                                    try:
                                        os.kill(pid, signal.SIGTERM)
                                    except ProcessLookupError:
                                        pass
                                    except OSError as error:
                                        cleanup_errors.append(f"fixture stop pid {pid}: {error}")
                    after, _ = require_success(observer, "mac_status", {}, timeout=10)
                    final_bundle = after.get("frontmost_bundle_id")
                    final_pid = active_app_pid(observer, original_bundle) if original_bundle else None
                    final_cursor = sample_cursor(after)
                    print(
                        "OBSERVATION: frontmost before/after="
                        f"{original_bundle or 'unknown'}:{original_pid or 'unknown'}/"
                        f"{final_bundle or 'unknown'}:{final_pid or 'unknown'}; cursor="
                        f"{'unchanged' if cursor_before == final_cursor else 'changed'}; "
                        f"runtime SPI exercised={'yes' if spi_exercised else 'no'} (outcome={spi_outcome})",
                        flush=True,
                    )
                    if original_bundle and final_bundle != original_bundle:
                        cleanup_errors.append("foreground bundle did not return to the pre-test app")
                    if original_pid is not None and final_pid != original_pid:
                        cleanup_errors.append("foreground process did not return to the pre-test process")
                    if cursor_before is not None and final_cursor != cursor_before:
                        cleanup_errors.append("cursor position changed during the live test")
                except Exception as error:
                    cleanup_errors.append(f"read-only cleanup observation: {error}")
                    if launch_attempted and fixture_pid is not None:
                        try:
                            os.kill(fixture_pid, signal.SIGTERM)
                        except ProcessLookupError:
                            pass
                        except OSError as stop_error:
                            cleanup_errors.append(f"fixture stop after observer failure: {stop_error}")
                finally:
                    if observer is not None:
                        try:
                            observer.close()
                        except Exception as error:
                            cleanup_errors.append(f"cleanup observer close: {error}")
                if registered:
                    result = subprocess.run([str(LSREGISTER), "-u", str(app)],
                                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
                    if result.returncode != 0:
                        cleanup_errors.append(f"Launch Services unregister returned {result.returncode}")
                if cleanup_errors:
                    message = "Cleanup issues: " + "; ".join(cleanup_errors)
                    print(message, flush=True)
                    if not active_exception:
                        self.fail(message)


if __name__ == "__main__":
    unittest.main(verbosity=2)
