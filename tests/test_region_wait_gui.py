"""Opt-in, input-free GUI acceptance for mac_computer_use action=wait_region.

The default run is a skip and never opens a GUI. After the desktop/TCC preflight,
run only on an unlocked, attended Mac with no protected app or System Settings in
front:

  MACCONTROL_RUN_REGION_WAIT_GUI=1 MACCONTROL_REGION_WAIT_USER_IDLE=1 \
  MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" \
    python3 -B tests/test_region_wait_gui.py

The test first proves that a 360-by-240 point fixture fits completely inside the exact
frontmost window, then orders the fixture below that window. It rechecks WindowServer
z-order, foreground PID, and cursor position before visual capture. If geometry or
ordering cannot be proven, the test skips. Fixture controls and tick receipts stay in
a unique private .build directory. It never reads or sends keyboard, mouse, or HID
input, and it never opens LINE, WeChat, messages, or user files.
"""

from __future__ import annotations

import base64
import binascii
import colorsys
import json
import math
import os
import plistlib
import selectors
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
import uuid
from pathlib import Path
from typing import Any

import test_window_occlusion_keep_alive as occlusion
from protocol_environment import approve_before_launch, waits_for_approval, wait_until_left_alone


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
FIXTURE_SOURCE = ROOT / "tests" / "RegionWaitFixture.swift"
RUN_ENV = "MACCONTROL_RUN_REGION_WAIT_GUI"
SERVER_ENV = "MAC_CONTROL_SERVER"
LSREGISTER = Path(
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
)
PROTECTED_BUNDLE_IDS = {
    "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.AuthorizationUI",
    "com.apple.AuthenticationServicesUI", "com.apple.AppleCredentialManagerUI",
    "com.apple.CoreServicesUIAgent", "com.apple.authorizationhost", "com.apple.systempreferences",
}
WINDOW_SIZE = (360, 240)
TARGET_REGION = {"x": 72, "y": 68, "width": 92, "height": 68}
FOREGROUND_CLEARANCE = 4.0
INPUT_TOOLS = {
    "mac_mouse", "mac_scroll", "mac_type_text", "mac_key", "mac_ax_action",
    "mac_browser_action", "mac_record_start", "mac_request_screen_recording",
}


def assert_two_changed_regions(stability: Any) -> dict[str, Any]:
    if not isinstance(stability, dict) or stability.get("status") != "stable" \
            or stability.get("pixels_changed") is not True:
        raise AssertionError("Changed-region wait did not report stable changed pixels")
    pixel_diff = stability.get("pixel_diff")
    if not isinstance(pixel_diff, dict):
        raise AssertionError("Changed-region wait omitted its requested pixel diff")
    regions = pixel_diff.get("regions")
    if not isinstance(regions, list) or len(regions) < 2 \
            or pixel_diff.get("regions_truncated") is not False:
        # Only numbers from the synthetic fixture.
        raise AssertionError("Changed-region wait did not return two complete components: "
                             + json.dumps(pixel_diff, sort_keys=True)[:2000])
    aggregate_count = pixel_diff.get("changed_pixel_count")
    if type(aggregate_count) is not int or aggregate_count <= 0:
        raise AssertionError("Aggregate changed-pixel count was not positive")
    roi_left, roi_top = TARGET_REGION["x"], TARGET_REGION["y"]
    roi_right = roi_left + TARGET_REGION["width"]
    roi_bottom = roi_top + TARGET_REGION["height"]

    def bounds_for(value: Any) -> tuple[int, int, int, int]:
        if not isinstance(value, dict) or any(type(value.get(key)) is not int
                                               for key in ("x", "y", "width", "height")):
            raise AssertionError("Changed-region result contained invalid bounds")
        left, top, width, height = (value[key] for key in ("x", "y", "width", "height"))
        right = left + width
        bottom = top + height
        if width <= 0 or height <= 0 or left < roi_left or top < roi_top \
                or right > roi_right or bottom > roi_bottom:
            raise AssertionError("Changed-region bounds were empty or outside the requested ROI")
        return left, top, right, bottom

    aggregate_bounds = bounds_for(pixel_diff.get("bounds"))
    parts: list[tuple[int, int, int, int]] = []
    counts: list[int] = []
    for region in regions:
        if not isinstance(region, dict) or type(region.get("changed_pixel_count")) is not int \
                or region["changed_pixel_count"] <= 0:
            raise AssertionError("Changed-region pixel counts must be positive integers")
        counts.append(region["changed_pixel_count"])
        parts.append(bounds_for(region.get("bounds")))
    if sum(counts) != aggregate_count:
        raise AssertionError("Component counts did not sum to the aggregate")

    # Scaling the capture down blurs a patch's edge, which can leave single pixels apart from it, inside its bounds.
    def is_edge_fragment(index: int) -> bool:
        left, top, right, bottom = parts[index]
        return counts[index] <= 2 and any(
            counts[other] > 100 and outer[0] <= left and outer[1] <= top and right <= outer[2] and bottom <= outer[3]
            for other, outer in enumerate(parts))

    if [(bounds[1], bounds[0]) for bounds in parts] != sorted((bounds[1], bounds[0]) for bounds in parts):
        raise AssertionError("Changed regions were not ordered top-to-bottom then left-to-right")
    patches = [index for index in range(len(parts)) if not is_edge_fragment(index)]
    if len(patches) != 2:
        raise AssertionError("Changed-region wait did not return exactly two patches: "
                             + json.dumps(pixel_diff, sort_keys=True)[:2000])
    parts, counts = [parts[index] for index in patches], [counts[index] for index in patches]
    first, second = parts
    if first[0] < second[2] and second[0] < first[2] \
            and first[1] < second[3] and second[1] < first[3]:
        raise AssertionError("Changed-region half-open bounds overlapped")
    x_gap = max(first[0] - second[2], second[0] - first[2])
    y_gap = max(first[1] - second[3], second[1] - first[3])
    if x_gap <= 1 or y_gap <= 1:
        raise AssertionError("Fixture patches were not separated from 8-neighbor contact")
    union = (min(item[0] for item in parts), min(item[1] for item in parts),
             max(item[2] for item in parts), max(item[3] for item in parts))
    if aggregate_bounds != union:
        raise AssertionError("Aggregate bounds did not equal the component union")
    return {"changed_pixel_count": aggregate_count, "region_pixel_counts": counts,
            "region_bounds": [list(bounds) for bounds in parts]}


class MCPStdio:
    def __init__(self, executable: Path):
        self.process = subprocess.Popen(
            [str(executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1,
        )
        self.next_id = 0
        self.tool_requests: list[tuple[str, dict[str, Any]]] = []
        self.selector = selectors.DefaultSelector()
        assert self.process.stdout is not None
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    @waits_for_approval
    def request(self, method: str, params: dict[str, Any] | None = None,
                timeout: float = 40) -> dict[str, Any]:
        if method == "tools/call" and isinstance(params, dict):
            name = params.get("name")
            arguments = params.get("arguments")
            if isinstance(name, str):
                self.tool_requests.append((name, arguments.copy() if isinstance(arguments, dict) else {}))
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
            detail = content[0].get("text", "") if content and isinstance(content[0], dict) else ""
            try:
                payload = json.loads(detail)
                error = payload.get("error", payload) if isinstance(payload, dict) else {"message": detail}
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
    result, error, _content = mcp.call(name, arguments, timeout)
    if error is not None:
        raise AssertionError(f"{name} failed: {error.get('code')}: {error.get('message')}")
    return result


def validate_server_path() -> Path:
    raw = os.environ.get(SERVER_ENV)
    if not raw:
        raise unittest.SkipTest(f"Set {SERVER_ENV} to the freshly built project server")
    expected = BUILD_ROOT / "mac-control-mcp"
    try:
        server = Path(raw).resolve(strict=True)
        build_root = BUILD_ROOT.resolve(strict=True)
    except OSError as error:
        raise unittest.SkipTest(f"Cannot resolve the project build/server path: {error}") from None
    if server != expected.resolve(strict=False):
        raise unittest.SkipTest(f"Refusing a server outside the expected project output {expected}")
    info = server.stat()
    if not server.is_file() or not os.access(server, os.X_OK) or info.st_uid != os.getuid():
        raise unittest.SkipTest("The project MCP server must be an executable owned by the current user")
    if not server.is_relative_to(build_root):
        raise unittest.SkipTest("The MCP server resolves outside the project's .build directory")
    return server


def build_fixture(folder: Path, bundle_id: str, control_path: Path,
                  receipt_path: Path, diagnostic_path: Path) -> tuple[Path, Path, Path]:
    app = folder / "RegionWaitFixture.app"
    executable_dir = app / "Contents" / "MacOS"
    executable_dir.mkdir(parents=True)
    executable = executable_dir / "RegionWaitFixture"
    cache = folder / "module-cache"
    cache.mkdir()
    developer_dir = os.environ.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-module-cache-path", str(cache), "-parse-as-library",
         str(FIXTURE_SOURCE), "-o", str(executable)],
        cwd=ROOT, env={**os.environ, "DEVELOPER_DIR": developer_dir}, check=True,
    )
    info = {
        "CFBundleExecutable": executable.name,
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": f"Codex Region Wait Fixture {bundle_id.rsplit('.', 1)[-1][:8]}",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "NSHighResolutionCapable": True,
        "MACCONTROLRegionWaitControlPath": str(control_path),
        "MACCONTROLRegionWaitReceiptPath": str(receipt_path),
        "MACCONTROLRegionWaitDiagnosticPath": str(diagnostic_path),
    }
    info_path = app / "Contents" / "Info.plist"
    with info_path.open("wb") as stream:
        plistlib.dump(info, stream)
    return app, executable, info_path


def write_fixture_command(path: Path, command: str) -> None:
    temporary = path.with_name(path.name + ".new")
    temporary.write_text(command + "\n", encoding="utf-8")
    os.replace(temporary, path)


def parse_image(content: list[dict[str, Any]], label: str) -> bytes:
    blocks = [block for block in content if isinstance(block, dict) and block.get("type") == "image"]
    if len(blocks) != 1 or blocks[0].get("mimeType") != "image/jpeg" \
            or not isinstance(blocks[0].get("data"), str):
        raise AssertionError(f"{label} did not return exactly one JPEG image block")
    try:
        image = base64.b64decode(blocks[0]["data"], validate=True)
    except (binascii.Error, ValueError):
        raise AssertionError(f"{label} returned invalid base64 image data") from None
    if len(image) < 4 or image[:2] != b"\xff\xd8" or image[-2:] != b"\xff\xd9":
        raise AssertionError(f"{label} returned invalid JPEG bytes")
    return image


def inspect_fixture_image(executable: Path, image: bytes, label: str) -> dict[str, Any]:
    result = subprocess.run([str(executable), "--inspect-jpeg"], input=image,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=5, check=False)
    if result.returncode != 0 or len(result.stdout) > 4096 or len(result.stderr) > 4096:
        raise AssertionError(f"{label} could not be inspected by the fixture's read-only pixel probe")
    try:
        report = json.loads(result.stdout)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise AssertionError(f"{label} pixel probe returned invalid JSON") from None
    if not isinstance(report, dict) or (report.get("width"), report.get("height")) != WINDOW_SIZE:
        raise AssertionError(f"{label} pixel probe returned unexpected dimensions")
    for name in ("target_rgb", "outside_animation_rgb"):
        color = report.get(name)
        if not isinstance(color, list) or len(color) != 3 \
                or any(not isinstance(value, (int, float)) or isinstance(value, bool)
                       or not math.isfinite(value) or not 0 <= value <= 1 for value in color):
            raise AssertionError(f"{label} pixel probe returned invalid {name}")
    return report


def rgb_distance(first: list[float], second: list[float]) -> float:
    return math.sqrt(sum((left - right) ** 2 for left, right in zip(first, second)))


def fixture_animation_rgb(animation_tick: int) -> list[float]:
    hue = ((animation_tick * 37) % 97) / 97
    return list(colorsys.hsv_to_rgb(hue, 0.88, 0.92))


def has_visible_animation_advance(observations: list[tuple[int, list[float]]],
                                  minimum_rgb_distance: float = 0.30) -> bool:
    """Require both a later fixture tick and a visibly different sampled pixel."""
    for first_index, (first_tick, first_rgb) in enumerate(observations):
        if type(first_tick) is not int or len(first_rgb) != 3 \
                or not all(occlusion.finite_number(channel) and 0 <= channel <= 1 for channel in first_rgb):
            continue
        for later_tick, later_rgb in observations[first_index + 1:]:
            if type(later_tick) is not int or later_tick <= first_tick or len(later_rgb) != 3 \
                    or not all(occlusion.finite_number(channel) and 0 <= channel <= 1 for channel in later_rgb):
                continue
            if rgb_distance(first_rgb, later_rgb) >= minimum_rgb_distance:
                return True
    return False


def assert_foreground_unchanged(metadata: dict[str, Any], name: str, label: str) -> None:
    if metadata.get("foreground_app_before") != name \
            or metadata.get("foreground_app_after") != name \
            or metadata.get("foreground_changed") is not False:
        raise AssertionError(f"{label} did not preserve the original foreground app")


def computer_use_call(mcp: MCPStdio, bundle_id: str, action: str, *, timeout: float = 30,
                      **arguments: Any):
    return mcp.call("mac_computer_use", {"app": bundle_id, "action": action, **arguments}, timeout)


def assert_screenshot(result: dict[str, Any], image: bytes, *, fixture_pid: int,
                      window_id: int | None = None,
                      expected_frame: tuple[float, float, float, float] | None = None) -> int:
    if result.get("pid") != fixture_pid or result.get("background") is not True \
            or result.get("full_resolution") is not False \
            or result.get("coordinate_space") != "image_pixels_top_left":
        raise AssertionError("Screenshot did not preserve the exact background, pixel-coordinate contract")
    if type(result.get("width")) is not int or type(result.get("height")) is not int \
            or (result["width"], result["height"]) != WINDOW_SIZE:
        raise AssertionError("Screenshot dimensions did not match the borderless fixture window")
    observed_window = result.get("window_id")
    if type(observed_window) is not int or observed_window <= 0 \
            or window_id is not None and observed_window != window_id:
        raise AssertionError("Screenshot did not preserve the exact synthetic fixture window ID")
    if expected_frame is not None:
        presentation_frame = result.get("presentation_frame")
        measured = occlusion.rect_from_window(presentation_frame) if isinstance(presentation_frame, dict) else None
        if measured is None or not occlusion.rectangles_close(measured, expected_frame, tolerance=0.01):
            raise AssertionError("Screenshot presentation frame did not match the preflighted hidden fixture frame")
    screenshot_id = result.get("screenshot_id")
    if not isinstance(screenshot_id, str) or not screenshot_id:
        raise AssertionError("Screenshot did not return a fresh screenshot_id")
    if not image:
        raise AssertionError("Screenshot JPEG was empty")
    return observed_window


def choose_hidden_fixture_geometry(report: dict[str, Any], foreground_pid: int):
    """Pick one exact frontmost-app window, only if it can fully conceal the fixture."""
    if report.get("complete") is not True:
        raise unittest.SkipTest(f"Cannot prove prelaunch desktop geometry: {report.get('reason') or 'incomplete report'}")
    anchor_id = occlusion.foreground_anchor_window_id(report, foreground_pid)
    windows = occlusion.validated_visible_windows(report)
    anchors = [window for window in windows if window.get("window_id") == anchor_id]
    if len(anchors) != 1 or anchors[0].get("owner_pid") != foreground_pid or anchors[0].get("layer") != 0:
        raise unittest.SkipTest("Cannot prove one exact frontmost foreground window for fixture placement")
    anchor = anchors[0]
    if not occlusion.finite_number(anchor.get("alpha")) or anchor["alpha"] < 0.999:
        raise unittest.SkipTest("The exact frontmost window is not proven fully opaque")
    anchor_quartz = occlusion.rect_from_window(anchor)
    if anchor_quartz is None:
        raise unittest.SkipTest("The selected foreground window has no valid WindowServer bounds")
    display = occlusion.display_for_frame(report, anchor_quartz)
    ax, ay, aw, ah = anchor_quartz
    width, height = WINDOW_SIZE
    if aw < width + 2 * FOREGROUND_CLEARANCE or ah < height + 2 * FOREGROUND_CLEARANCE:
        raise unittest.SkipTest("The exact frontmost window is too small to conceal the complete fixture")
    center_x = ax + (aw - width) / 2
    center_y = ay + (ah - height) / 2
    x_candidates = {math.floor(center_x), math.ceil(center_x)}
    y_candidates = {math.floor(center_y), math.ceil(center_y)}
    display_frame = occlusion.rect_from_window(display)
    if display_frame is None:
        raise unittest.SkipTest("The selected display has no valid WindowServer bounds")
    candidates = []
    for fixture_x in x_candidates:
        for fixture_y in y_candidates:
            fixture_quartz = (float(fixture_x), float(fixture_y), float(width), float(height))
            if not occlusion.frame_contains(anchor_quartz, fixture_quartz, FOREGROUND_CLEARANCE) \
                    or not occlusion.frame_contains(display_frame, fixture_quartz):
                continue
            fixture_appkit = occlusion.quartz_candidate_to_appkit(display, fixture_quartz)
            round_trip = occlusion.appkit_candidate_to_quartz(display, fixture_appkit)
            if not occlusion.rectangles_close(round_trip, fixture_quartz, tolerance=0.01):
                continue
            candidates.append((abs(fixture_x - center_x) + abs(fixture_y - center_y),
                               fixture_y, fixture_x, fixture_appkit, fixture_quartz))
    if not candidates:
        raise unittest.SkipTest("No integer-point fixture frame fits inside the exact anchor and display")
    _, _, _, fixture_appkit, fixture_quartz = min(candidates, key=lambda item: item[:3])
    occlusion.require_frame_inside_reported_display(report, fixture_quartz, "hidden fixture frame")
    return anchor_id, anchor_quartz, fixture_appkit, fixture_quartz


def assert_anchor_unchanged(report: dict[str, Any], anchor_id: int, foreground_pid: int,
                            expected_frame: tuple[float, float, float, float]) -> dict[str, Any]:
    if report.get("complete") is not True:
        raise unittest.SkipTest(f"Cannot revalidate foreground geometry: {report.get('reason') or 'incomplete report'}")
    windows = occlusion.validated_visible_windows(report)
    matches = [window for window in windows if window.get("window_id") == anchor_id]
    if len(matches) != 1 or matches[0].get("owner_pid") != foreground_pid \
            or matches[0].get("layer") != 0 \
            or not occlusion.finite_number(matches[0].get("alpha")) or matches[0]["alpha"] < 0.999 \
            or not occlusion.rectangles_close(occlusion.rect_from_window(matches[0]) or (), expected_frame,
                                              tolerance=0.01):
        raise unittest.SkipTest("The original foreground anchor window moved, disappeared, or changed identity")
    if occlusion.foreground_anchor_window_id(report, foreground_pid) != anchor_id:
        raise unittest.SkipTest("The original frontmost foreground window changed before fixture placement")
    return matches[0]


def fixture_process_windows_proven_hidden(report: dict[str, Any], *, fixture_pid: int,
                                          foreground_pid: int, anchor_id: int,
                                          expected_anchor_frame: tuple[float, float, float, float]) \
        -> tuple[dict[str, Any], list[dict[str, Any]], dict[str, Any]]:
    """Prove every visible fixture-process window is opaque, covered, and behind the exact anchor."""
    windows = occlusion.validated_visible_windows(report)
    ids = [window["window_id"] for window in windows]
    anchor_matches = [window for window in windows if window.get("window_id") == anchor_id]
    fixtures = [window for window in windows if window.get("owner_pid") == fixture_pid]
    layer_zero = [window for window in fixtures if window.get("layer") == 0]
    if len(anchor_matches) != 1 or not fixtures or len(layer_zero) != 1:
        raise unittest.SkipTest("Cannot prove one exact anchor and one visible fixture window")
    anchor = anchor_matches[0]
    anchor_frame = occlusion.rect_from_window(anchor)
    if anchor.get("owner_pid") != foreground_pid or anchor.get("layer") != 0 \
            or anchor.get("on_screen") is not True \
            or not occlusion.finite_number(anchor.get("alpha")) or anchor["alpha"] < 0.999 \
            or anchor_frame is None \
            or not occlusion.rectangles_close(anchor_frame, expected_anchor_frame, tolerance=0.01) \
            or occlusion.foreground_anchor_window_id(report, foreground_pid) != anchor_id:
        raise unittest.SkipTest("The original foreground anchor identity or frame changed")
    anchor_index = ids.index(anchor_id)
    for record in fixtures:
        frame = occlusion.rect_from_window(record)
        if record.get("on_screen") is not True \
                or not occlusion.finite_number(record.get("alpha")) or record["alpha"] < 0.999 \
                or ids.index(record["window_id"]) <= anchor_index \
                or frame is None or not occlusion.frame_contains(anchor_frame, frame, FOREGROUND_CLEARANCE):
            raise unittest.SkipTest("A fixture-process window is not proven opaque, covered, and behind the anchor")
        occlusion.require_frame_inside_reported_display(report, frame, "fixture-process window")
    return anchor, fixtures, layer_zero[0]


def fixture_covered_transition_is_safe(report: dict[str, Any], *, fixture_pid: int,
                                       foreground_pid: int, anchor_id: int,
                                       expected_anchor_frame: tuple[float, float, float, float],
                                       expected_fixture_frame: tuple[float, float, float, float]) -> bool:
    """Permit polling any non-exact frame only after the complete occlusion proof passes."""
    try:
        _, _, fixture = fixture_process_windows_proven_hidden(
            report, fixture_pid=fixture_pid, foreground_pid=foreground_pid,
            anchor_id=anchor_id, expected_anchor_frame=expected_anchor_frame)
    except unittest.SkipTest:
        return False
    measured = occlusion.rect_from_window(fixture)
    return measured is not None and not occlusion.rectangles_close(
        measured, expected_fixture_frame, tolerance=0.01)


def assert_fixture_hidden(report: dict[str, Any], *, fixture_pid: int, foreground_pid: int,
                          anchor_id: int, expected_anchor_frame: tuple[float, float, float, float],
                          expected_fixture_frame: tuple[float, float, float, float],
                          phase: str = "live") -> int:
    """Prove the exact anchor precedes and completely covers the fixture in WindowServer order."""
    if report.get("complete") is not True:
        details = desktop_proof_summary(report, fixture_pid, anchor_id, phase)
        raise unittest.SkipTest(f"Cannot prove fixture z-order: {json.dumps(details, sort_keys=True)}")
    windows = occlusion.validated_visible_windows(report)
    ids = [window["window_id"] for window in windows]
    try:
        anchor, _, fixture = fixture_process_windows_proven_hidden(
            report, fixture_pid=fixture_pid, foreground_pid=foreground_pid,
            anchor_id=anchor_id, expected_anchor_frame=expected_anchor_frame)
    except unittest.SkipTest as error:
        details = desktop_proof_summary(report, fixture_pid, anchor_id, phase)
        raise unittest.SkipTest(f"Cannot prove unique visible anchor and hidden fixture windows: {error}; {json.dumps(details, sort_keys=True)}") from None
    anchor_frame = occlusion.rect_from_window(anchor)
    fixture_frame = occlusion.rect_from_window(fixture)
    if anchor_frame is None or fixture_frame is None \
            or not occlusion.rectangles_close(fixture_frame, expected_fixture_frame, tolerance=0.01):
        details = desktop_proof_summary(report, fixture_pid, anchor_id, "fixture_identity_or_frame")
        raise unittest.SkipTest(f"The live anchor/fixture identities or frames differ from the prelaunch proof: {json.dumps(details, sort_keys=True)}")
    if ids.index(anchor_id) >= ids.index(fixture["window_id"]):
        details = desktop_proof_summary(report, fixture_pid, anchor_id, "z_order")
        raise unittest.SkipTest(f"WindowServer z-order does not place the exact foreground anchor above the fixture: {json.dumps(details, sort_keys=True)}")
    return fixture["window_id"]


def desktop_proof_summary(report: dict[str, Any], fixture_pid: int,
                          anchor_id: int, phase: str) -> dict[str, Any]:
    """Return identity and geometry diagnostics without reading or exposing window pixels or titles."""
    windows = report.get("windows") if isinstance(report.get("windows"), list) else []
    anchor_matches = [window for window in windows if isinstance(window, dict)
                      and window.get("window_id") == anchor_id]
    fixture_records = [window for window in windows if isinstance(window, dict)
                       and window.get("owner_pid") == fixture_pid]

    def safe_record(window: dict[str, Any]) -> dict[str, Any]:
        return {
            "window_id": window.get("window_id"),
            "layer": window.get("layer"),
            "alpha": window.get("alpha"),
            "on_screen": window.get("on_screen"),
            "frame": {key: window.get(key) for key in ("x", "y", "width", "height")},
        }

    return {
        "phase": phase,
        "report_complete": report.get("complete"),
        "report_reason": report.get("reason"),
        "reported_window_count": len(windows),
        "anchor_window_id": anchor_id,
        "anchor_record_count": len(anchor_matches),
        "fixture_pid": fixture_pid,
        "fixture_process_record_count": len(fixture_records),
        "fixture_layer0_record_count": sum(window.get("layer") == 0 for window in fixture_records),
        "anchor_records": [safe_record(window) for window in anchor_matches[:2]],
        "fixture_records": [safe_record(window) for window in fixture_records[:4]],
    }


def read_fixture_diagnostic(path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {"status": "missing", "reason": "fixture_did_not_write_startup_diagnostic"}
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        return {"status": "unreadable", "reason": "fixture_startup_diagnostic_invalid"}
    if not isinstance(payload, dict):
        return {"status": "invalid", "reason": "fixture_startup_diagnostic_not_object"}
    return payload


def wait_for_fixture_hidden(test: unittest.TestCase, mcp: MCPStdio, executable: Path, app: Path,
                            diagnostic_path: Path, *, original_bundle: str, original_name: str,
                            original_pid: int, original_cursor: tuple[float, float],
                            fixture_pid: int, anchor_id: int,
                            anchor_frame: tuple[float, float, float, float],
                            fixture_frame: tuple[float, float, float, float],
                            timeout_seconds: float = 2.0) -> int:
    """Wait briefly for WindowServer publication while checking safety at every read."""
    started = time.monotonic()
    deadline = started + timeout_seconds
    attempts = 0
    latest_report: dict[str, Any] = {}
    latest_error = "fixture window has not appeared"
    while True:
        attempts += 1
        status = require_success(mcp, "mac_status", {})
        occlusion.assert_desktop_ready(test, status, original_bundle, original_name)
        if occlusion.active_app_pid(mcp, original_bundle) != original_pid:
            test.fail("The original foreground PID changed while waiting for fixture publication")
        if occlusion.sample_cursor(status) != original_cursor:
            test.fail("The cursor moved while waiting for fixture publication")

        latest_report = occlusion.read_desktop(executable, app)
        try:
            return assert_fixture_hidden(
                latest_report, fixture_pid=fixture_pid, foreground_pid=original_pid,
                anchor_id=anchor_id, expected_anchor_frame=anchor_frame,
                expected_fixture_frame=fixture_frame, phase="after_launch")
        except unittest.SkipTest as error:
            latest_error = str(error)

        if latest_report.get("complete") is not True:
            break
        try:
            windows = occlusion.validated_visible_windows(latest_report)
        except unittest.SkipTest:
            break
        anchor_matches = [window for window in windows if window.get("window_id") == anchor_id]
        if len(anchor_matches) != 1:
            break
        try:
            assert_anchor_unchanged(latest_report, anchor_id, original_pid, anchor_frame)
        except unittest.SkipTest:
            break
        fixture_records = [window for window in windows if window.get("owner_pid") == fixture_pid]
        # Any intermediate frame is waitable only while every visible fixture-process
        # window remains fully on-screen, opaque, covered, and behind the anchor.
        if not fixture_records or not fixture_covered_transition_is_safe(
                latest_report, fixture_pid=fixture_pid, foreground_pid=original_pid,
                anchor_id=anchor_id, expected_anchor_frame=anchor_frame,
                expected_fixture_frame=fixture_frame):
            break
        if time.monotonic() >= deadline:
            break
        time.sleep(0.10)

    elapsed = time.monotonic() - started
    apps = require_success(mcp, "mac_list_apps", {})
    details = desktop_proof_summary(latest_report, fixture_pid, anchor_id, "after_launch")
    details["attempts"] = attempts
    details["observation_elapsed_ms"] = round(elapsed * 1_000, 1)
    details["fixture_pid_listed"] = any(item.get("pid") == fixture_pid
                                         for item in apps.get("apps", []))
    details["fixture_startup_diagnostic"] = read_fixture_diagnostic(diagnostic_path)
    details["last_proof_failure"] = latest_error
    raise unittest.SkipTest(f"Fixture window publication was not proven: {json.dumps(details, sort_keys=True)}")


def assert_live_safety(test: unittest.TestCase, mcp: MCPStdio, executable: Path, app: Path,
                       *, original_bundle: str, original_name: str, original_pid: int,
                       original_cursor: tuple[float, float], fixture_pid: int, anchor_id: int,
                       anchor_frame: tuple[float, float, float, float],
                       fixture_frame: tuple[float, float, float, float]) -> int:
    status = require_success(mcp, "mac_status", {})
    occlusion.assert_desktop_ready(test, status, original_bundle, original_name)
    if occlusion.active_app_pid(mcp, original_bundle) != original_pid:
        test.fail("The foreground process PID changed during the region wait acceptance")
    if occlusion.sample_cursor(status) != original_cursor:
        test.fail("The cursor moved during the region wait acceptance")
    report = occlusion.read_desktop(executable, app)
    return assert_fixture_hidden(report, fixture_pid=fixture_pid, foreground_pid=original_pid,
                                 anchor_id=anchor_id, expected_anchor_frame=anchor_frame,
                                 expected_fixture_frame=fixture_frame)


def read_fixture_receipt(path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise AssertionError(f"Synthetic fixture tick receipt is unavailable: {error}") from None
    if not isinstance(payload, dict) or payload.get("target_state") not in {
            "initial", "stable", "animated", "regions_initial", "regions_changed"} \
            or type(payload.get("frame_count")) is not int or payload["frame_count"] < 0 \
            or not isinstance(payload.get("uptime_seconds"), (int, float)) \
            or isinstance(payload.get("uptime_seconds"), bool) \
            or not math.isfinite(payload["uptime_seconds"]):
        raise AssertionError("Synthetic fixture tick receipt had invalid state or timing evidence")
    return payload


class RegionWaitGeometryContractTests(unittest.TestCase):
    @staticmethod
    def desktop_report(anchor_frame: tuple[float, float, float, float] = (180, 160, 520, 420),
                       alpha: float = 1.0) -> dict[str, Any]:
        x, y, width, height = anchor_frame
        return {
            "complete": True,
            "reason": None,
            "problems": [],
            "windows": [{
                "window_id": 41, "owner_pid": 100, "layer": 0, "alpha": alpha,
                "on_screen": True, "x": x, "y": y, "width": width, "height": height,
            }],
            "displays": [{
                "display_id": 7, "x": 0.0, "y": 0.0, "width": 1400.0, "height": 1000.0,
                "pixel_width": 1400, "pixel_height": 1000, "scale_x": 1.0, "scale_y": 1.0,
                "backing_scale": 1.0, "appkit_x": 0.0, "appkit_y": 0.0,
                "appkit_width": 1400.0, "appkit_height": 1000.0,
                "visible_appkit_x": 0.0, "visible_appkit_y": 0.0,
                "visible_appkit_width": 1400.0, "visible_appkit_height": 1000.0,
            }],
        }

    def test_exact_front_window_contains_fixture_and_z_order_is_verified(self) -> None:
        report = self.desktop_report()
        anchor_id, anchor_frame, appkit_frame, fixture_frame = choose_hidden_fixture_geometry(report, 100)
        self.assertEqual(anchor_id, 41)
        self.assertTrue(occlusion.frame_contains(anchor_frame, fixture_frame, FOREGROUND_CLEARANCE))
        fixture = {
            "window_id": 55, "owner_pid": 200, "layer": 0, "alpha": 1.0,
            "on_screen": True, "x": fixture_frame[0], "y": fixture_frame[1],
            "width": fixture_frame[2], "height": fixture_frame[3],
        }
        report["windows"].append(fixture)
        self.assertEqual(assert_fixture_hidden(
            report, fixture_pid=200, foreground_pid=100, anchor_id=anchor_id,
            expected_anchor_frame=anchor_frame, expected_fixture_frame=fixture_frame), 55)
        report["windows"].reverse()
        with self.assertRaises(unittest.SkipTest):
            assert_fixture_hidden(report, fixture_pid=200, foreground_pid=100, anchor_id=anchor_id,
                                  expected_anchor_frame=anchor_frame, expected_fixture_frame=fixture_frame)

    def test_odd_width_anchor_uses_integer_quartz_origin_or_skips(self) -> None:
        report = self.desktop_report((196, 31, 1227, 1022))
        display = report["displays"][0]
        display.update({
            "width": 1600.0, "height": 1200.0,
            "appkit_width": 1600.0, "appkit_height": 1200.0,
            "visible_appkit_width": 1600.0, "visible_appkit_height": 1200.0,
        })
        anchor_id, anchor_frame, appkit_frame, fixture_frame = choose_hidden_fixture_geometry(report, 100)
        self.assertEqual(anchor_id, 41)
        self.assertEqual(fixture_frame[2:], WINDOW_SIZE)
        self.assertEqual(fixture_frame[0], round(fixture_frame[0]))
        self.assertEqual(fixture_frame[1], round(fixture_frame[1]))
        self.assertAlmostEqual(fixture_frame[0], 629.0)
        self.assertAlmostEqual(fixture_frame[1], 422.0)
        self.assertTrue(occlusion.frame_contains(anchor_frame, fixture_frame, FOREGROUND_CLEARANCE))
        occlusion.require_frame_inside_reported_display(report, fixture_frame, "integer-origin fixture frame")
        self.assertTrue(occlusion.rectangles_close(
            occlusion.appkit_candidate_to_quartz(display, appkit_frame), fixture_frame, tolerance=0.01))

        boundary = self.desktop_report((196.5, 31, 368, 300))
        with self.assertRaises(unittest.SkipTest):
            choose_hidden_fixture_geometry(boundary, 100)

    def test_arbitrary_intermediate_frames_wait_only_with_full_hidden_proof(self) -> None:
        base = self.desktop_report()
        anchor_id, anchor_frame, _, expected = choose_hidden_fixture_geometry(base, 100)
        x, y, width, height = expected

        def centered_frame(actual_width: float, actual_height: float):
            return (x + (width - actual_width) / 2,
                    y + (height - actual_height) / 2,
                    actual_width, actual_height)

        # Exercise undersize, the prior +1 and +3 transitions, and a much smaller
        # arbitrary intermediate frame. Every one is waitable only while covered.
        for actual in (centered_frame(355, 236), centered_frame(361, 240),
                       centered_frame(363, 240), centered_frame(180, 120)):
            with self.subTest(frame=actual):
                report = self.desktop_report()
                report["windows"].append({
                    "window_id": 55, "owner_pid": 200, "layer": 0, "alpha": 1.0,
                    "on_screen": True, "x": actual[0], "y": actual[1],
                    "width": actual[2], "height": actual[3],
                })
                self.assertTrue(fixture_covered_transition_is_safe(
                    report, fixture_pid=200, foreground_pid=100, anchor_id=anchor_id,
                    expected_anchor_frame=anchor_frame, expected_fixture_frame=expected))
                # Intermediate geometry never satisfies the final exact-frame proof.
                with self.assertRaises(unittest.SkipTest):
                    assert_fixture_hidden(report, fixture_pid=200, foreground_pid=100,
                                          anchor_id=anchor_id, expected_anchor_frame=anchor_frame,
                                          expected_fixture_frame=expected)

        moved_anchor_report = self.desktop_report((181, 160, 520, 420))
        moved_anchor_report["windows"].append({
            "window_id": 55, "owner_pid": 200, "layer": 0, "alpha": 1.0,
            "on_screen": True, "x": centered_frame(361, 240)[0],
            "y": centered_frame(361, 240)[1], "width": 361, "height": 240,
        })
        self.assertFalse(fixture_covered_transition_is_safe(
            moved_anchor_report, fixture_pid=200, foreground_pid=100, anchor_id=anchor_id,
            expected_anchor_frame=anchor_frame, expected_fixture_frame=expected))

        outside_anchor_report = self.desktop_report()
        outside_anchor_report["windows"].append({
            "window_id": 55, "owner_pid": 200, "layer": 0, "alpha": 1.0,
            "on_screen": True, "x": 690, "y": 400, "width": 363, "height": 240,
        })
        self.assertFalse(fixture_covered_transition_is_safe(
            outside_anchor_report, fixture_pid=200, foreground_pid=100, anchor_id=anchor_id,
            expected_anchor_frame=anchor_frame, expected_fixture_frame=expected))

        extra_window_report = self.desktop_report()
        extra_window_report["windows"].extend([
            {"window_id": 55, "owner_pid": 200, "layer": 0, "alpha": 1.0,
             "on_screen": True, "x": centered_frame(361, 240)[0],
             "y": centered_frame(361, 240)[1], "width": 361, "height": 240},
            {"window_id": 56, "owner_pid": 200, "layer": 2, "alpha": 1.0,
             "on_screen": True, "x": 690, "y": 200, "width": 12, "height": 12},
        ])
        self.assertFalse(fixture_covered_transition_is_safe(
            extra_window_report, fixture_pid=200, foreground_pid=100, anchor_id=anchor_id,
            expected_anchor_frame=anchor_frame, expected_fixture_frame=expected))

        offscreen_window_report = self.desktop_report()
        offscreen_window_report["displays"][0]["width"] = 650.0
        offscreen_window_report["windows"].extend([
            {"window_id": 55, "owner_pid": 200, "layer": 0, "alpha": 1.0,
             "on_screen": True, "x": centered_frame(361, 240)[0],
             "y": centered_frame(361, 240)[1], "width": 361, "height": 240},
            {"window_id": 56, "owner_pid": 200, "layer": 2, "alpha": 1.0,
             "on_screen": True, "x": 680, "y": 200, "width": 12, "height": 12},
        ])
        self.assertFalse(fixture_covered_transition_is_safe(
            offscreen_window_report, fixture_pid=200, foreground_pid=100, anchor_id=anchor_id,
            expected_anchor_frame=anchor_frame, expected_fixture_frame=expected))

    def test_too_small_or_translucent_front_window_is_refused(self) -> None:
        with self.assertRaises(unittest.SkipTest):
            choose_hidden_fixture_geometry(self.desktop_report((180, 160, 360, 240)), 100)
        with self.assertRaises(unittest.SkipTest):
            choose_hidden_fixture_geometry(self.desktop_report(alpha=0.8), 100)

    def test_failure_diagnostic_contains_only_anchor_and_fixture_metadata(self) -> None:
        report = self.desktop_report()
        report["windows"][0]["window_name"] = "private user window title"
        report["windows"].append({
            "window_id": 88, "owner_pid": 300, "layer": 0, "alpha": 1.0,
            "on_screen": True, "x": 1, "y": 2, "width": 3, "height": 4,
            "window_name": "private unrelated title",
        })
        summary = desktop_proof_summary(report, fixture_pid=200, anchor_id=41, phase="after_launch")
        serialized = json.dumps(summary)
        self.assertEqual(summary["anchor_record_count"], 1)
        self.assertEqual(summary["fixture_process_record_count"], 0)
        self.assertNotIn("window_name", serialized)
        self.assertNotIn("private", serialized)

    def test_fixture_activation_policy_matches_computer_use_pid_requirement(self) -> None:
        source = FIXTURE_SOURCE.read_text(encoding="utf-8")
        self.assertIn("app.setActivationPolicy(.regular)", source)
        self.assertNotIn("app.setActivationPolicy(.accessory)", source)

    def test_animation_pixel_probe_uses_fixture_region_geometry(self) -> None:
        source = FIXTURE_SOURCE.read_text(encoding="utf-8")
        self.assertIn("sample(bitmap, in: RegionWaitFixtureGeometry.target)", source)
        self.assertIn("sample(bitmap, in: RegionWaitFixtureGeometry.animation)", source)

    def test_animation_observation_requires_tick_and_visible_pixel_change(self) -> None:
        first = fixture_animation_rgb(0)
        coincident = fixture_animation_rgb(21)
        visibly_different = fixture_animation_rgb(22)
        self.assertLess(rgb_distance(first, coincident), 0.30)
        self.assertFalse(has_visible_animation_advance([(0, first), (21, coincident)]))
        self.assertFalse(has_visible_animation_advance([(4, first), (4, visibly_different)]))
        self.assertTrue(has_visible_animation_advance([(0, first), (21, coincident), (22, visibly_different)]))

    def test_changed_region_fixture_mode_and_result_contract(self) -> None:
        source = FIXTURE_SOURCE.read_text(encoding="utf-8")
        self.assertIn('case "regions-baseline": targetState = .regionsInitial', source)
        self.assertIn('case "regions-changed": targetState = .regionsChanged', source)
        self.assertIn("RegionWaitFixtureGeometry.regionPatchOne", source)
        self.assertIn("RegionWaitFixtureGeometry.regionPatchTwo", source)
        self.assertIn("outside-region patch always animates", source)
        valid = {"status": "stable", "pixels_changed": True, "pixel_diff": {
            "changed_pixel_count": 10,
            "bounds": {"x": 84, "y": 78, "width": 68, "height": 50},
            "regions": [
                {"changed_pixel_count": 4, "bounds": {"x": 84, "y": 78, "width": 18, "height": 18}},
                {"changed_pixel_count": 6, "bounds": {"x": 134, "y": 110, "width": 18, "height": 18}},
            ],
            "regions_truncated": False,
        }}
        summary = assert_two_changed_regions(valid)
        self.assertEqual(summary["changed_pixel_count"], 10)
        self.assertEqual(summary["region_pixel_counts"], [4, 6])
        invalid = {**valid, "pixel_diff": {**valid["pixel_diff"], "regions_truncated": True}}
        with self.assertRaises(AssertionError):
            assert_two_changed_regions(invalid)

        # Reported by a live run on 2026-12-26.
        def region(count: int, x: int, y: int, size: int) -> dict[str, Any]:
            return {"changed_pixel_count": count, "bounds": {"x": x, "y": y, "width": size, "height": size}}
        patches = [region(441, 82, 76, 22), region(1, 82, 95, 1), region(473, 132, 108, 22)]
        live = {**valid, "pixel_diff": {"changed_pixel_count": 915, "regions_truncated": False, "regions": patches,
                                        "bounds": {"x": 82, "y": 76, "width": 72, "height": 54}}}
        self.assertEqual(assert_two_changed_regions(live)["region_pixel_counts"], [441, 473])
        for stray in (region(1, 120, 95, 1), region(9, 90, 95, 3)):
            count = 914 + stray["changed_pixel_count"]
            broken = {**live, "pixel_diff": {**live["pixel_diff"], "changed_pixel_count": count,
                                             "regions": [patches[0], stray, patches[2]]}}
            with self.assertRaisesRegex(AssertionError, "exactly two patches"):
                assert_two_changed_regions(broken)


class RegionWaitGUIAcceptance(unittest.TestCase):
    def test_region_stability_and_bounded_stop(self) -> None:
        if os.environ.get(RUN_ENV) != "1":
            self.skipTest(f"Set {RUN_ENV}=1 after an unlocked-desktop/TCC preflight; default runs never open a GUI")
        if os.environ.get("MACCONTROL_REGION_WAIT_USER_IDLE") != "1":
            self.skipTest("Set MACCONTROL_REGION_WAIT_USER_IDLE=1 only after confirming nobody is using the desktop")
        if not LSREGISTER.is_file():
            self.skipTest("Launch Services unregister utility is unavailable")
        server = validate_server_path()
        if not BUILD_ROOT.is_dir():
            self.skipTest("The project .build directory is missing")

        suffix = uuid.uuid4().hex
        bundle_id = f"tw.com.eaman.MacControlTest.regionwait.{suffix}"
        folder = Path(tempfile.mkdtemp(prefix=f"region-wait-{suffix[:8]}-", dir=BUILD_ROOT))
        control_path = folder / "fixture-command.txt"
        control_path.write_text("\n", encoding="utf-8")
        receipt_path = folder / "fixture-receipt.json"
        diagnostic_path = folder / "fixture-startup-diagnostic.json"
        app = folder / "RegionWaitFixture.app"
        executable = app / "Contents" / "MacOS" / "RegionWaitFixture"
        info_path = app / "Contents" / "Info.plist"
        mcp: MCPStdio | None = None
        fixture_pid: int | None = None
        registered = False
        launch_attempted = False
        fixture_stopped = True
        trigger: threading.Timer | None = None
        cleanup_errors: list[str] = []
        try:
            app, executable, info_path = build_fixture(folder, bundle_id, control_path,
                                                       receipt_path, diagnostic_path)
            mcp = MCPStdio(server)
            mcp.request("initialize", {
                "protocolVersion": "2025-11-25", "capabilities": {},
                "clientInfo": {"name": "region-wait-gui-acceptance", "version": "1"},
            })
            mcp.notify("notifications/initialized")
            approve_before_launch(mcp, bundle_id)
            wait_until_left_alone(mcp)

            baseline = require_success(mcp, "mac_status", {})
            occlusion.assert_desktop_ready(self, baseline)
            original_bundle = baseline.get("frontmost_bundle_id")
            original_name = baseline.get("frontmost_app")
            if not isinstance(original_bundle, str) or not original_bundle \
                    or not isinstance(original_name, str) or not original_name.strip():
                self.skipTest("Desktop preflight could not identify the original foreground app")
            if original_bundle in PROTECTED_BUNDLE_IDS:
                self.skipTest("A protected authentication app or System Settings is in front")
            original_pid = occlusion.active_app_pid(mcp, original_bundle)
            original_cursor = occlusion.sample_cursor(baseline)

            prelaunch_desktop = occlusion.read_desktop(executable, app)
            anchor_id, anchor_frame, fixture_appkit_frame, fixture_frame = choose_hidden_fixture_geometry(
                prelaunch_desktop, original_pid)
            info = plistlib.loads(info_path.read_bytes())
            info["MACCONTROLRegionWaitFrame"] = {
                "x": fixture_appkit_frame[0], "y": fixture_appkit_frame[1],
                "width": fixture_appkit_frame[2], "height": fixture_appkit_frame[3],
            }
            info["MACCONTROLRegionWaitAnchorFrame"] = {
                "x": anchor_frame[0], "y": anchor_frame[1],
                "width": anchor_frame[2], "height": anchor_frame[3],
            }
            info["MACCONTROLRegionWaitAnchorWindowID"] = anchor_id
            info["MACCONTROLRegionWaitForegroundPID"] = original_pid
            info["MACCONTROLRegionWaitForegroundBundleID"] = original_bundle
            with info_path.open("wb") as stream:
                plistlib.dump(info, stream)

            before_register = require_success(mcp, "mac_status", {})
            occlusion.assert_desktop_ready(self, before_register, original_bundle, original_name)
            if occlusion.active_app_pid(mcp, original_bundle) != original_pid \
                    or occlusion.sample_cursor(before_register) != original_cursor:
                self.skipTest("Foreground PID or cursor changed before fixture registration")
            assert_anchor_unchanged(occlusion.read_desktop(executable, app), anchor_id,
                                    original_pid, anchor_frame)

            apps = require_success(mcp, "mac_list_apps", {})
            if any(item.get("bundle_id") == bundle_id for item in apps.get("apps", [])):
                self.fail("The UUID-scoped fixture bundle ID was already running before registration")
            subprocess.run([str(executable), "--register"], cwd=app, check=True,
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            registered = True

            before_launch = require_success(mcp, "mac_status", {})
            occlusion.assert_desktop_ready(self, before_launch, original_bundle, original_name)
            if occlusion.active_app_pid(mcp, original_bundle) != original_pid \
                    or occlusion.sample_cursor(before_launch) != original_cursor:
                self.skipTest("Foreground PID or cursor changed before the synthetic app launch")
            assert_anchor_unchanged(occlusion.read_desktop(executable, app), anchor_id,
                                    original_pid, anchor_frame)

            launch_attempted = True
            fixture_stopped = False
            launched = require_success(mcp, "mac_launch_app", {"bundle_id": bundle_id, "background": True})
            if launched.get("bundle_id") != bundle_id or launched.get("active") is not False \
                    or type(launched.get("pid")) is not int or launched["pid"] <= 0:
                self.fail("The synthetic fixture was not confirmed at one inactive process")
            fixture_pid = launched["pid"]
            status = require_success(mcp, "mac_status", {})
            occlusion.assert_desktop_ready(self, status, original_bundle, original_name)
            if occlusion.active_app_pid(mcp, original_bundle) != original_pid:
                self.fail("Foreground PID changed during the background fixture launch")
            if occlusion.sample_cursor(status) != original_cursor:
                self.fail("Cursor moved during background fixture launch")
            fixture_window_id = wait_for_fixture_hidden(
                self, mcp, executable, app, diagnostic_path,
                original_bundle=original_bundle, original_name=original_name,
                original_pid=original_pid, original_cursor=original_cursor,
                fixture_pid=fixture_pid, anchor_id=anchor_id, anchor_frame=anchor_frame,
                fixture_frame=fixture_frame)

            running = require_success(mcp, "mac_list_apps", {})
            matching = [item for item in running.get("apps", []) if item.get("bundle_id") == bundle_id]
            if len(matching) != 1 or matching[0].get("pid") != fixture_pid \
                    or matching[0].get("active") is not False:
                self.fail("mac_list_apps did not confirm the exact inactive fixture process")

            fixture_desktop = occlusion.read_desktop(executable, app)
            assert_fixture_hidden(fixture_desktop, fixture_pid=fixture_pid, foreground_pid=original_pid,
                                  anchor_id=anchor_id, expected_anchor_frame=anchor_frame,
                                  expected_fixture_frame=fixture_frame, phase="pre_screenshot")

            screenshot_deadline = time.monotonic() + 10
            initial: dict[str, Any] | None = None
            initial_image: bytes | None = None
            last_screenshot_error: dict[str, Any] | None = None
            while time.monotonic() < screenshot_deadline:
                initial, screenshot_error, content = computer_use_call(
                    mcp, bundle_id, "screenshot", pid=fixture_pid, background=True,
                    window_id=fixture_window_id, full_resolution=False, timeout=20)
                if screenshot_error is None:
                    initial_image = parse_image(content, "Initial screenshot")
                    break
                last_screenshot_error = screenshot_error
                message = screenshot_error.get("message")
                retryable_absence = screenshot_error.get("code") == "ACTION_UNSUPPORTED" \
                    and screenshot_error.get("delivered") is False \
                    and isinstance(message, str) and message.startswith("No eligible on-screen window was found for ")
                if not retryable_absence:
                    self.fail(f"Initial screenshot failed: {screenshot_error.get('code')}: {message}")
                time.sleep(0.1)
            if initial is None or initial_image is None:
                self.fail(f"Fixture screenshot did not become ready: {last_screenshot_error!r}")
            window_id = assert_screenshot(initial, initial_image, fixture_pid=fixture_pid,
                                          window_id=fixture_window_id, expected_frame=fixture_frame)
            assert_foreground_unchanged(initial, original_name, "Initial screenshot")
            assert_live_safety(self, mcp, executable, app, original_bundle=original_bundle,
                               original_name=original_name, original_pid=original_pid,
                               original_cursor=original_cursor, fixture_pid=fixture_pid,
                               anchor_id=anchor_id, anchor_frame=anchor_frame,
                               fixture_frame=fixture_frame)
            initial_pixels = inspect_fixture_image(executable, initial_image, "Initial screenshot")
            initial_target = initial_pixels["target_rgb"]
            if initial_target[0] < 0.60 or initial_target[1] > 0.35 or initial_target[2] > 0.35:
                self.fail(f"Initial target region was not visibly in its red fixture state: {initial_target!r}")
            initial_receipt = read_fixture_receipt(receipt_path)
            if initial_receipt["target_state"] != "initial":
                self.fail("The initial screenshot did not correspond to the fixture's initial target state")

            # A still-visible old row must reach the requested deadline and return no new token.
            started = time.monotonic()
            _unchanged, unchanged_error, unchanged_content = computer_use_call(
                mcp, bundle_id, "wait_region", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False,
                screenshot_id=initial["screenshot_id"], region=TARGET_REGION,
                stable_for_ms=450, timeout_ms=1_600, require_change=True, timeout=6)
            unchanged_elapsed = time.monotonic() - started
            unchanged_receipt = read_fixture_receipt(receipt_path)
            if unchanged_error is None or unchanged_error.get("code") != "TIMEOUT":
                self.fail(f"An unchanged require_change wait did not honor timeout_ms: {unchanged_error!r}")
            if unchanged_elapsed < 1.2 or unchanged_elapsed > 3.0:
                self.fail(f"Unchanged require_change wait did not use its 1.6-second bound ({unchanged_elapsed:.2f}s)")
            if "screenshot_id" in unchanged_error:
                self.fail("Unchanged require_change timeout unexpectedly issued a screenshot_id")
            if any(isinstance(item, dict) and item.get("type") == "image" for item in unchanged_content):
                self.fail("Unchanged require_change timeout unexpectedly returned a screenshot image")
            if unchanged_receipt["target_state"] != "initial" \
                    or unchanged_receipt["frame_count"] <= initial_receipt["frame_count"]:
                self.fail("The old row changed or the fixture stopped advancing during the unchanged timeout")

            replacement_baseline, baseline_error, baseline_content = computer_use_call(
                mcp, bundle_id, "screenshot", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False, timeout=20)
            if baseline_error is not None or replacement_baseline is None:
                self.fail(f"Could not recapture the old row after its unchanged timeout: {baseline_error!r}")
            replacement_image = parse_image(baseline_content, "Delayed-replacement baseline screenshot")
            assert_screenshot(replacement_baseline, replacement_image, fixture_pid=fixture_pid,
                              window_id=window_id, expected_frame=fixture_frame)
            replacement_pixels = inspect_fixture_image(executable, replacement_image,
                                                       "Delayed-replacement baseline screenshot")
            if replacement_pixels["target_rgb"][0] < 0.60 \
                    or replacement_pixels["target_rgb"][1] > 0.35 \
                    or replacement_pixels["target_rgb"][2] > 0.35:
                self.fail("The delayed-replacement baseline no longer showed the original red row")
            assert_foreground_unchanged(replacement_baseline, original_name,
                                        "Delayed-replacement baseline screenshot")
            assert_live_safety(self, mcp, executable, app, original_bundle=original_bundle,
                               original_name=original_name, original_pid=original_pid,
                               original_cursor=original_cursor, fixture_pid=fixture_pid,
                               anchor_id=anchor_id, anchor_frame=anchor_frame,
                               fixture_frame=fixture_frame)

            # The only mutation is this fixture-owned file; keep the old red row visible
            # for longer than stable_for_ms before the fixture replaces it with green.
            delayed_replacement_seconds = 0.9
            def stabilize_target() -> None:
                write_fixture_command(control_path, "stabilize")

            trigger = threading.Timer(delayed_replacement_seconds, stabilize_target)
            trigger.start()
            started = time.monotonic()
            stable, stable_error, stable_content = computer_use_call(
                mcp, bundle_id, "wait_region", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False,
                screenshot_id=replacement_baseline["screenshot_id"], region=TARGET_REGION,
                stable_for_ms=450, timeout_ms=3_000, require_change=True, timeout=8)
            trigger.join(timeout=2)
            elapsed = time.monotonic() - started
            if stable_error is not None or stable is None:
                self.fail(f"wait_region did not observe the stable synthetic target: {stable_error!r}")
            stable_image = parse_image(stable_content, "Stable wait_region result")
            stable_pixels = inspect_fixture_image(executable, stable_image, "Stable wait_region result")
            stable_window_id = assert_screenshot(stable, stable_image,
                                                 fixture_pid=fixture_pid, window_id=window_id,
                                                 expected_frame=fixture_frame)
            stable_target = stable_pixels["target_rgb"]
            if stable_target[1] < 0.55 or stable_target[0] > 0.35 or stable_target[2] > 0.40:
                self.fail(f"Returned stable screenshot did not contain the expected green target: {stable_target!r}")
            stable_receipt = read_fixture_receipt(receipt_path)
            if stable_receipt["target_state"] != "stable" \
                    or stable_receipt["frame_count"] <= initial_receipt["frame_count"] \
                    or stable_receipt["uptime_seconds"] <= initial_receipt["uptime_seconds"]:
                self.fail("The fixture did not advance its animation timer while the target stabilized")
            stability = stable.get("region_stability")
            if not isinstance(stability, dict) or stability.get("status") != "stable" \
                    or stability.get("pixels_changed") is not True \
                    or type(stability.get("observation_count")) is not int \
                    or stability["observation_count"] < 2:
                self.fail(f"Stable region result did not report changed pixels and observations: {stability!r}")
            if elapsed > 4.5:
                self.fail(f"Stable region wait exceeded its 3-second bound plus response allowance ({elapsed:.2f}s)")
            minimum_elapsed = delayed_replacement_seconds + 0.45 - 0.2
            if elapsed < minimum_elapsed:
                self.fail("require_change returned before the old red row had been replaced and the new row had stabilized: "
                          f"elapsed={elapsed:.2f}s, minimum={minimum_elapsed:.2f}s")
            if stable["screenshot_id"] == initial["screenshot_id"]:
                self.fail("wait_region did not return a fresh screenshot_id")
            if stable_window_id != window_id:
                self.fail("wait_region changed the selected fixture window")
            assert_foreground_unchanged(stable, original_name, "Successful wait_region")
            assert_live_safety(self, mcp, executable, app, original_bundle=original_bundle,
                               original_name=original_name, original_pid=original_pid,
                               original_cursor=original_cursor, fixture_pid=fixture_pid,
                               anchor_id=anchor_id, anchor_frame=anchor_frame,
                               fixture_frame=fixture_frame)

            _stale, stale_error, stale_content = computer_use_call(
                mcp, bundle_id, "wait_region", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False,
                screenshot_id=replacement_baseline["screenshot_id"], region=TARGET_REGION,
                stable_for_ms=450, timeout_ms=3_000, timeout=5)
            if stale_error is None or stale_error.get("code") != "STALE_SCREENSHOT":
                self.fail(f"Consumed screenshot_id was not rejected as stale: {stale_error!r}")
            if any(isinstance(item, dict) and item.get("type") == "image" for item in stale_content):
                self.fail("A consumed screenshot_id unexpectedly returned a screenshot image")

            # The stale-token check must run before these screenshots replace the
            # successful wait_region token. Capture multiple stable-target frames so
            # a near-collision in the 97-color palette cannot hide visible animation.
            animation_observations = [(stable_receipt["frame_count"],
                                       stable_pixels["outside_animation_rgb"])]
            animation_screenshot_ids = {initial["screenshot_id"], replacement_baseline["screenshot_id"],
                                        stable["screenshot_id"]}
            animation_deadline = time.monotonic() + 2.5
            animation_sample_count = 0
            for _attempt in range(8):
                if time.monotonic() >= animation_deadline:
                    break
                time.sleep(0.06)
                animation_sample, animation_error, animation_content = computer_use_call(
                    mcp, bundle_id, "screenshot", pid=fixture_pid, window_id=window_id,
                    background=True, full_resolution=False, timeout=20)
                if animation_error is not None or animation_sample is None:
                    self.fail(f"Could not capture a stable-target animation sample: {animation_error!r}")
                animation_image = parse_image(animation_content, "Stable-target animation sample")
                assert_screenshot(animation_sample, animation_image, fixture_pid=fixture_pid,
                                  window_id=window_id, expected_frame=fixture_frame)
                sample_screenshot_id = animation_sample["screenshot_id"]
                if sample_screenshot_id in animation_screenshot_ids:
                    self.fail("A stable-target animation screenshot did not receive a fresh screenshot_id")
                animation_screenshot_ids.add(sample_screenshot_id)
                assert_foreground_unchanged(animation_sample, original_name,
                                            "Stable-target animation screenshot")
                assert_live_safety(self, mcp, executable, app, original_bundle=original_bundle,
                                   original_name=original_name, original_pid=original_pid,
                                   original_cursor=original_cursor, fixture_pid=fixture_pid,
                                   anchor_id=anchor_id, anchor_frame=anchor_frame,
                                   fixture_frame=fixture_frame)
                animation_pixels = inspect_fixture_image(executable, animation_image,
                                                         "Stable-target animation sample")
                sample_target = animation_pixels["target_rgb"]
                if sample_target[1] < 0.55 or sample_target[0] > 0.35 or sample_target[2] > 0.40:
                    self.fail("The selected region stopped matching its stable green state during animation sampling")
                animation_receipt = read_fixture_receipt(receipt_path)
                if animation_receipt["target_state"] != "stable" \
                        or animation_receipt["frame_count"] < stable_receipt["frame_count"] \
                        or animation_receipt["uptime_seconds"] < stable_receipt["uptime_seconds"]:
                    self.fail("Fixture state or timing regressed during stable-target animation sampling")
                animation_observations.append((animation_receipt["frame_count"],
                                               animation_pixels["outside_animation_rgb"]))
                animation_sample_count += 1
                if has_visible_animation_advance(animation_observations):
                    break
            if not has_visible_animation_advance(animation_observations):
                max_visible_distance = max(
                    (rgb_distance(first_rgb, later_rgb)
                     for index, (first_tick, first_rgb) in enumerate(animation_observations)
                     for later_tick, later_rgb in animation_observations[index + 1:]
                     if later_tick > first_tick),
                    default=0.0)
                tick_delta = max((tick for tick, _rgb in animation_observations), default=0) \
                    - animation_observations[0][0]
                if tick_delta <= 0:
                    self.fail("Outside-region animation timer did not advance during stable target: "
                              f"fixture_tick_delta={tick_delta}, samples={animation_sample_count}")
                self.fail("Fixture ticks advanced but the geometry-derived outside pixel did not visibly change: "
                          f"fixture_tick_delta={tick_delta}, samples={animation_sample_count}, "
                          f"max_rgb_distance={max_visible_distance:.4f}")

            # Compare a fixture-owned two-patch transition while the outside patch
            # continues animating. One failed wait is recorded as a failure; never retry it.
            write_fixture_command(control_path, "regions-baseline")
            fixture_state_deadline = time.monotonic() + 2
            regions_baseline_receipt = read_fixture_receipt(receipt_path)
            while regions_baseline_receipt["target_state"] != "regions_initial" \
                    and time.monotonic() < fixture_state_deadline:
                time.sleep(0.03)
                regions_baseline_receipt = read_fixture_receipt(receipt_path)
            if regions_baseline_receipt["target_state"] != "regions_initial":
                self.fail("Fixture did not reach the patch-free region baseline before capture")
            assert_live_safety(self, mcp, executable, app, original_bundle=original_bundle,
                               original_name=original_name, original_pid=original_pid,
                               original_cursor=original_cursor, fixture_pid=fixture_pid,
                               anchor_id=anchor_id, anchor_frame=anchor_frame,
                               fixture_frame=fixture_frame)
            regions_baseline, regions_baseline_error, regions_baseline_content = computer_use_call(
                mcp, bundle_id, "screenshot", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False, timeout=20)
            if regions_baseline_error is not None or regions_baseline is None:
                self.fail("Could not capture the changed-region baseline; no wait was attempted")
            regions_baseline_image = parse_image(regions_baseline_content,
                                                 "Changed-region baseline screenshot")
            assert_screenshot(regions_baseline, regions_baseline_image,
                              fixture_pid=fixture_pid, window_id=window_id,
                              expected_frame=fixture_frame)

            region_transition_seconds = 0.9
            trigger = threading.Timer(region_transition_seconds,
                                      lambda: write_fixture_command(control_path, "regions-changed"))
            trigger.start()
            started = time.monotonic()
            changed_regions, changed_regions_error, changed_regions_content = computer_use_call(
                mcp, bundle_id, "wait_region", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False,
                screenshot_id=regions_baseline["screenshot_id"], region=TARGET_REGION,
                stable_for_ms=450, timeout_ms=3_000, require_change=True,
                include_pixel_diff=True, timeout=8)
            trigger.join(timeout=2)
            changed_regions_elapsed = time.monotonic() - started
            if changed_regions_error is not None or changed_regions is None:
                if changed_regions_error is not None \
                        and ("screenshot_id" in changed_regions_error or any(
                            isinstance(item, dict) and item.get("type") == "image"
                            for item in changed_regions_content)):
                    self.fail("Failed changed-region wait unexpectedly returned a token or image")
                self.fail("Single changed-region wait failed; no retry was issued")
            changed_regions_image = parse_image(changed_regions_content,
                                                "Changed-region wait result")
            assert_screenshot(changed_regions, changed_regions_image, fixture_pid=fixture_pid,
                              window_id=window_id, expected_frame=fixture_frame)
            if changed_regions.get("screenshot_id") == regions_baseline.get("screenshot_id"):
                self.fail("Successful changed-region wait did not return a fresh token for the same fixture window")
            region_summary = assert_two_changed_regions(changed_regions.get("region_stability"))
            changed_regions_receipt = read_fixture_receipt(receipt_path)
            fixture_tick_delta = changed_regions_receipt["frame_count"] \
                - regions_baseline_receipt["frame_count"]
            if changed_regions_receipt["target_state"] != "regions_changed" or fixture_tick_delta < 1:
                self.fail("Fixture patch transition or outside animation did not advance during changed-region wait")
            if changed_regions_elapsed < region_transition_seconds + 0.45 - 0.2 \
                    or changed_regions_elapsed > 4.5:
                self.fail("Changed-region wait did not honor the delayed stable transition bound")
            assert_live_safety(self, mcp, executable, app, original_bundle=original_bundle,
                               original_name=original_name, original_pid=original_pid,
                               original_cursor=original_cursor, fixture_pid=fixture_pid,
                               anchor_id=anchor_id, anchor_frame=anchor_frame,
                               fixture_frame=fixture_frame)
            print("REGION_WAIT_CHANGED_REGIONS " + json.dumps({
                "region_count": len(region_summary["region_pixel_counts"]),
                "regions_truncated": False,
                "aggregate_changed_pixel_count": region_summary["changed_pixel_count"],
                "region_pixel_counts": region_summary["region_pixel_counts"],
                "region_bounds": region_summary["region_bounds"],
                "fixture_tick_delta": fixture_tick_delta,
                "call_elapsed_ms": round(changed_regions_elapsed * 1_000, 1),
                "token_fresh": True,
                "attempts": 1
            }, sort_keys=True), flush=True)

            # Establish a new baseline and keep the selected rectangle animated for a bounded-stop check.
            write_fixture_command(control_path, "animate")
            timeout_baseline, baseline_error, baseline_content = computer_use_call(
                mcp, bundle_id, "screenshot", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False, timeout=20)
            if baseline_error is not None or timeout_baseline is None:
                self.fail(f"Could not capture a fresh baseline for the timeout case: {baseline_error!r}")
            timeout_baseline_image = parse_image(baseline_content, "Timeout baseline screenshot")
            assert_screenshot(timeout_baseline, timeout_baseline_image,
                              fixture_pid=fixture_pid, window_id=window_id,
                              expected_frame=fixture_frame)
            assert_foreground_unchanged(timeout_baseline, original_name, "Timeout baseline screenshot")
            assert_live_safety(self, mcp, executable, app, original_bundle=original_bundle,
                               original_name=original_name, original_pid=original_pid,
                               original_cursor=original_cursor, fixture_pid=fixture_pid,
                               anchor_id=anchor_id, anchor_frame=anchor_frame,
                               fixture_frame=fixture_frame)
            receipt_before = read_fixture_receipt(receipt_path)
            if receipt_before["target_state"] != "animated":
                self.fail(f"The timeout baseline did not confirm the target's animated state: {receipt_before!r}")
            started = time.monotonic()
            _timeout_result, timeout_error, timeout_content = computer_use_call(
                mcp, bundle_id, "wait_region", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False,
                screenshot_id=timeout_baseline.get("screenshot_id"), region=TARGET_REGION,
                stable_for_ms=450, timeout_ms=1_600, timeout=6)
            timeout_elapsed = time.monotonic() - started
            receipt_after = read_fixture_receipt(receipt_path)
            tick_delta = receipt_after["frame_count"] - receipt_before["frame_count"]
            receipt_elapsed = receipt_after["uptime_seconds"] - receipt_before["uptime_seconds"]
            if timeout_error is None or timeout_error.get("code") != "TIMEOUT":
                self.fail(f"Continuously changing region did not produce a bounded TIMEOUT stop: {timeout_error!r}")
            if timeout_elapsed > 3.0:
                self.fail(f"Continuous-animation call exceeded its 1.6-second configured bound plus response allowance ({timeout_elapsed:.2f}s)")
            if "screenshot_id" in timeout_error:
                self.fail("Bounded-stop region wait unexpectedly issued a screenshot_id")
            if any(isinstance(item, dict) and item.get("type") == "image" for item in timeout_content):
                self.fail("Bounded-stop region wait unexpectedly returned an image")
            if receipt_after["target_state"] != "animated" or tick_delta < 1 or receipt_elapsed <= 0:
                self.fail("The fixture did not provide evidence that its selected region kept changing during the bounded-stop call")

            after_timeout, after_timeout_error, after_timeout_content = computer_use_call(
                mcp, bundle_id, "screenshot", pid=fixture_pid, window_id=window_id,
                background=True, full_resolution=False, timeout=20)
            if after_timeout_error is not None or after_timeout is None:
                self.fail(f"Could not inspect the continuously animated target after timeout: {after_timeout_error!r}")
            after_timeout_image = parse_image(after_timeout_content, "Post-timeout screenshot")
            assert_screenshot(after_timeout, after_timeout_image,
                              fixture_pid=fixture_pid, window_id=window_id,
                              expected_frame=fixture_frame)
            assert_foreground_unchanged(after_timeout, original_name, "Post-timeout screenshot")
            assert_live_safety(self, mcp, executable, app, original_bundle=original_bundle,
                               original_name=original_name, original_pid=original_pid,
                               original_cursor=original_cursor, fixture_pid=fixture_pid,
                               anchor_id=anchor_id, anchor_frame=anchor_frame,
                               fixture_frame=fixture_frame)
            timeout_pixels_before = inspect_fixture_image(executable, timeout_baseline_image,
                                                          "Timeout baseline screenshot")
            timeout_pixels_after = inspect_fixture_image(executable, after_timeout_image,
                                                         "Post-timeout screenshot")
            target_distance = rgb_distance(timeout_pixels_before["target_rgb"], timeout_pixels_after["target_rgb"])
            if target_distance < 0.30:
                self.fail("The target region did not visibly change across the bounded-stop observation")
            print("REGION_WAIT_BOUNDED_STOP " + json.dumps({
                "stop_code": timeout_error.get("code"),
                "production_error_message": timeout_error.get("message"),
                "configured_timeout_ms": 1_600,
                "call_elapsed_ms": round(timeout_elapsed * 1_000, 1),
                "fixture_target_state_before": receipt_before["target_state"],
                "fixture_target_state_after": receipt_after["target_state"],
                "fixture_tick_delta_during_call": tick_delta,
                "fixture_uptime_delta_ms_during_call": round(receipt_elapsed * 1_000, 1),
                "target_rgb_distance_across_observation": round(target_distance, 4),
                "production_stop_reason": "not_exposed_by_api",
                "production_observation_count": "not_exposed_by_api",
                "deadline_elapsed_claimed": False
            }, sort_keys=True), flush=True)

            unexpected_input = [name for name, _arguments in mcp.tool_requests if name in INPUT_TOOLS]
            if unexpected_input:
                self.fail(f"The acceptance sent an input tool call: {unexpected_input!r}")
            computer_actions = [arguments.get("action") for name, arguments in mcp.tool_requests
                                if name == "mac_computer_use"]
            if any(action not in {"screenshot", "wait_region"} for action in computer_actions):
                self.fail(f"The acceptance used a non-observation computer-use action: {computer_actions!r}")

        finally:
            if trigger is not None:
                trigger.cancel()
                trigger.join(timeout=1)
            if launch_attempted:
                try:
                    write_fixture_command(control_path, "stop")
                    if mcp is None or mcp.process.poll() is not None:
                        raise RuntimeError("MCP observer was unavailable during fixture cleanup")
                    deadline = time.monotonic() + 8
                    while time.monotonic() < deadline:
                        apps = require_success(mcp, "mac_list_apps", {}, timeout=5)
                        matching_apps = [item for item in apps.get("apps", [])
                                         if item.get("bundle_id") == bundle_id]
                        if not matching_apps:
                            fixture_stopped = True
                            break
                        if fixture_pid is not None and any(item.get("pid") != fixture_pid
                                                           for item in matching_apps):
                            raise RuntimeError("A process with the fixture bundle ID did not match the launched PID")
                        time.sleep(0.15)
                    if not fixture_stopped:
                        cleanup_errors.append("The synthetic fixture did not stop after its private stop command")
                except Exception as error:
                    cleanup_errors.append(f"Fixture stop verification: {error}")
            if mcp is not None:
                try:
                    mcp.close()
                except Exception as error:
                    cleanup_errors.append(f"MCP shutdown: {error}")
            unregister_ok = True
            if registered:
                try:
                    result = subprocess.run([str(LSREGISTER), "-u", str(app)],
                                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                            stderr=subprocess.DEVNULL, check=False, timeout=10)
                    if result.returncode != 0:
                        unregister_ok = False
                        cleanup_errors.append(f"Launch Services unregister returned {result.returncode}")
                except (OSError, subprocess.TimeoutExpired) as error:
                    unregister_ok = False
                    cleanup_errors.append(f"Launch Services unregister: {error}")
            if not launch_attempted or fixture_stopped:
                if unregister_ok:
                    shutil.rmtree(folder, ignore_errors=False)
                else:
                    cleanup_errors.append(f"Temporary fixture files retained at {folder}")
            else:
                cleanup_errors.append(f"Temporary fixture files retained while process state is unresolved: {folder}")
            if cleanup_errors:
                self.fail("Cleanup did not fully complete: " + "; ".join(cleanup_errors))


if __name__ == "__main__":
    unittest.main(verbosity=2)
