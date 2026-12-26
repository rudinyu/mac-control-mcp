"""Opt-in, background-only LINE/WeChat search-field compatibility check.

No app is launched or activated. The target app must already be running behind
another foreground app. Results contain metadata and booleans only; screenshots,
OCR text, search contents, and chat contents stay in process memory on this Mac.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import json
import math
import os
import plistlib
import secrets
import selectors
import subprocess
import sys
import tempfile
import time
import unicodedata
from pathlib import Path
from typing import Any

from protocol_environment import desktop_session_missing, waits_for_approval


APPS = {
    "line": {"name": "LINE", "bundle_id": "jp.naver.line.mac", "role": "AXTextField",
             "labels": ("搜尋聊天和訊息", "Search", "搜尋", "搜寻", "検索")},
    "wechat": {"name": "WeChat", "bundle_id": "com.tencent.xinWeChat", "role": "AXTextArea",
               "labels": ("Search",)},
}
TEXT_ROLES = {"AXTextField", "AXSearchField", "AXTextArea"}
THUMBNAIL_MIN_DIMENSION = 320
VISUAL_FOCUS_PIXEL_DELTA_THRESHOLD = 48
FOCUS_BLINK_MAX_CAPTURE_COUNT = 6
FOCUS_BLINK_SAMPLE_INTERVAL_MS = 250
FOCUS_BLINK_OBSERVATION_WINDOW_MS = 2500
FOCUS_BLINK_CAPTURE_TIMEOUT_SECONDS = 2.0
FOCUS_BLINK_HOST_CHECK_RESERVE_SECONDS = 0.25
FOCUS_BLINK_CROP_TIMEOUT_SECONDS = 1.0
FOCUS_BLINK_MIN_CROP_TIMEOUT_SECONDS = 0.05
SAFE_CAPTURE_METHODS = frozenset({
    "screen_capture_kit", "skylight", "screen_capture_kit_window",
    "skylight_window_fallback", "screen_capture_kit_visible_desktop",
})
FOCUS_DIAGNOSTIC_MAX_METRIC_PX = 512
FOCUS_DIAGNOSTIC_MAX_SWEEP_COLUMNS = 512
FOCUS_DIAGNOSTIC_MAX_SWEEP_ROWS = 511
FOCUS_DIAGNOSTIC_MAX_TOP_RUNS = 3
FOCUS_DIAGNOSTIC_LANE_HALF_WIDTH_PX = 3
VISUAL_LABEL_MIN_CONFIDENCE = 0.82
WECHAT_SEARCH_FALLBACK_TIMEOUT_SECONDS = 30
WECHAT_SEARCH_DIAGNOSTIC_TIMEOUT_SECONDS = 75
FAILURE_DETAIL_STAGES = frozenset({
    "wechat_roi_first", "wechat_roi_second", "wechat_roi_agreement",
    "wechat_full_frame_consistency", "visual_field_empty_check",
})
FAILURE_DETAIL_CAUSES = frozenset({
    "candidate_count_zero", "candidate_count_multiple", "candidate_low_confidence",
    "geometry_disagrees", "full_frame_unexpected", "field_empty_unproven",
    "observation_invalid",
})


def visual_failure_detail(stage: str, cause: str) -> dict[str, str] | None:
    """Return only the fixed, non-content diagnostic vocabulary."""
    if (not isinstance(stage, str) or not isinstance(cause, str)
            or stage not in FAILURE_DETAIL_STAGES or cause not in FAILURE_DETAIL_CAUSES):
        return None
    return {"stage": stage, "cause": cause}


def primary_wechat_failure_detail(reason: str, app_name: str) -> dict[str, str] | None:
    if app_name != "WeChat":
        return None
    cause_by_reason = {
        "visual_search_label_not_visible": "candidate_count_zero",
        "visual_search_label_ambiguous": "candidate_count_multiple",
        "visual_search_label_low_confidence": "candidate_low_confidence",
        "visual_search_label_outside_expected_header": "full_frame_unexpected",
        "visual_ocr_observation_invalid": "observation_invalid",
    }
    cause = cause_by_reason.get(reason)
    return visual_failure_detail("wechat_full_frame_consistency", cause) if cause else None


class MCPClient:
    def __init__(self, executable: Path):
        self.process = subprocess.Popen(
            [str(executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1,
        )
        self.next_id = 0
        self.last_error_details: dict[str, Any] | None = None
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    @waits_for_approval
    def request(self, method: str, params: dict[str, Any] | None = None, timeout: float = 30) -> dict[str, Any]:
        self.next_id += 1
        request_id = self.next_id
        message: dict[str, Any] = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        assert self.process.stdin is not None
        self.process.stdin.write(json.dumps(message, ensure_ascii=False) + "\n")
        self.process.stdin.flush()
        if not self.selector.select(timeout):
            raise RuntimeError("mcp_timeout")
        assert self.process.stdout is not None
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError("mcp_server_exited")
        response = json.loads(line)
        if response.get("id") != request_id:
            raise RuntimeError("mcp_response_id_mismatch")
        if "error" in response:
            raise RuntimeError("mcp_protocol_error")
        return response.get("result", {})

    def notify(self, method: str, params: dict[str, Any] | None = None) -> None:
        message: dict[str, Any] = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        assert self.process.stdin is not None
        self.process.stdin.write(json.dumps(message, ensure_ascii=False) + "\n")
        self.process.stdin.flush()

    def call(self, name: str, arguments: dict[str, Any], timeout: float = 40) -> tuple[dict[str, Any] | None, str | None, list[dict[str, Any]]]:
        self.last_error_details = None
        try:
            response = self.request("tools/call", {"name": name, "arguments": arguments}, timeout)
        except RuntimeError as error:
            return None, str(error), []
        if response.get("isError"):
            content = response.get("content", [])
            error_code = "tool_error"
            if content and isinstance(content[0], dict):
                try:
                    payload = json.loads(content[0].get("text", ""))
                    error_details = payload.get("error")
                    if isinstance(error_details, dict):
                        self.last_error_details = error_details
                    code = error_details.get("code") if isinstance(error_details, dict) else None
                    if isinstance(code, str) and code.isascii() and code.replace("_", "").isalnum():
                        error_code = code
                except (json.JSONDecodeError, AttributeError, TypeError):
                    pass
            return None, error_code, []
        data = response.get("structuredContent")
        if not isinstance(data, dict):
            return None, "missing_structured_content", response.get("content", [])
        return data, None, response.get("content", [])

    def close(self) -> None:
        try:
            if self.process.stdin:
                self.process.stdin.close()
            self.process.wait(timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            self.process.kill()
            self.process.wait(timeout=3)
        self.selector.close()
        if self.process.stdout:
            self.process.stdout.close()


def exact_app_version(bundle_id: str) -> str | None:
    result = subprocess.run(
        ["mdfind", f"kMDItemCFBundleIdentifier == '{bundle_id}'"],
        check=False, capture_output=True, text=True, timeout=8,
    )
    paths = [Path(line) for line in result.stdout.splitlines() if line.endswith(".app")]
    versions: set[str] = set()
    for app_path in paths:
        info_path = app_path / "Contents" / "Info.plist"
        try:
            with info_path.open("rb") as stream:
                info = plistlib.load(stream)
            version = info.get("CFBundleShortVersionString")
            if isinstance(version, str) and version:
                versions.add(version)
        except (OSError, plistlib.InvalidFileException):
            continue
    return versions.pop() if len(versions) == 1 else None


def parse_pixel_size(raw: str) -> tuple[int, int]:
    try:
        width_text, height_text = raw.lower().split("x", 1)
        width, height = int(width_text), int(height_text)
    except (ValueError, TypeError):
        raise argparse.ArgumentTypeError("pixel size must look like 2582x1280") from None
    if width <= 0 or height <= 0:
        raise argparse.ArgumentTypeError("pixel dimensions must be positive")
    return width, height


def parse_window_id(raw: str) -> int:
    try:
        value = int(raw, 10)
    except (ValueError, TypeError):
        raise argparse.ArgumentTypeError("window ID must be a positive integer") from None
    if value <= 0 or value > 4_294_967_295:
        raise argparse.ArgumentTypeError("window ID must be between 1 and 4294967295")
    return value


def parse_wait_after_ms(raw: str) -> int:
    try:
        value = int(raw, 10)
    except (ValueError, TypeError):
        raise argparse.ArgumentTypeError("wait-after-ms must be an integer from 0 to 5000") from None
    if not 0 <= value <= 5000:
        raise argparse.ArgumentTypeError("wait-after-ms must be between 0 and 5000")
    return value


def observed_window_candidates(error_details: dict[str, Any] | None) -> tuple[list[dict[str, Any]], bool]:
    if not isinstance(error_details, dict):
        return [], False
    raw_candidates = error_details.get("candidates")
    truncated = error_details.get("candidates_truncated")
    if not isinstance(raw_candidates, list) or not raw_candidates or not isinstance(truncated, bool):
        return [], False
    candidates: list[dict[str, Any]] = []
    seen: set[int] = set()
    complete = truncated is False
    for raw in raw_candidates:
        if not isinstance(raw, dict):
            complete = False
            continue
        window_id = raw.get("window_id")
        bounds = raw.get("bounds")
        if (isinstance(window_id, bool) or not isinstance(window_id, int)
                or not 1 <= window_id <= 4_294_967_295 or window_id in seen
                or not isinstance(bounds, dict)):
            complete = False
            continue
        coordinates = {key: bounds.get(key) for key in ("x", "y", "width", "height")}
        if any(isinstance(value, bool) or not isinstance(value, (int, float))
               or not math.isfinite(value) for value in coordinates.values()):
            complete = False
            continue
        if coordinates["width"] <= 0 or coordinates["height"] <= 0:
            complete = False
            continue
        seen.add(window_id)
        candidates.append({
            "window_id": window_id,
            "bounds": {key: float(value) for key, value in coordinates.items()},
        })
    return candidates, complete


def classify_search_result(search_result: dict[str, Any], label: str,
                           role: str | None = None) -> tuple[str, dict[str, Any] | None, int]:
    matches = search_result.get("matches")
    if not isinstance(matches, list):
        return "invalid", None, 0
    candidates = [
        node for node in matches if isinstance(node, dict)
        and node.get("role") in TEXT_ROLES
        and (role is None or node.get("role") == role)
        and label in {node.get("title"), node.get("description")}
        and isinstance(node.get("ref"), str) and node.get("ref")
    ] if isinstance(matches, list) else []
    if len(candidates) > 1:
        return "ambiguous", None, len(candidates)
    if search_result.get("complete") is True:
        if candidates:
            return "unique", candidates[0], 1
        return "absent", None, 0
    if candidates:
        return "partial_match", candidates[0], 1
    return "partial_no_match", None, 0


def describe_capture(metadata: dict[str, Any], baseline_pixels: tuple[int, int] | None,
                     expected_window_ref: str) -> dict[str, Any]:
    width = metadata.get("width")
    height = metadata.get("height")
    frame = metadata.get("window_frame")
    frame_size = None
    if isinstance(frame, dict) and isinstance(frame.get("width"), (int, float)) and isinstance(frame.get("height"), (int, float)):
        frame_size = {"width_points": frame["width"], "height_points": frame["height"]}
    if not isinstance(width, int) or not isinstance(height, int):
        quality = "unknown"
        pixel_size = None
    else:
        if baseline_pixels:
            baseline_width, baseline_height = baseline_pixels
            quality = "thumbnail_only" if width < baseline_width * 0.8 or height < baseline_height * 0.8 else "full_sized"
        else:
            quality = "thumbnail_or_small" if min(width, height) < THUMBNAIL_MIN_DIMENSION else "full_sized"
        pixel_size = {"width": width, "height": height}
    return {
        "status": "captured" if pixel_size else "incomplete_metadata",
        "capture_method": metadata.get("capture_method"),
        "background": metadata.get("background") is True,
        "full_resolution_requested": metadata.get("full_resolution") is True,
        "pixel_size": pixel_size,
        "window_frame_points": frame_size,
        "quality": quality,
        "window_id_present": isinstance(metadata.get("window_id"), int),
        "window_ref_match": metadata.get("window") == expected_window_ref,
    }


def legacy_visual_surface(metadata: dict[str, Any], expected_window_ref: str,
                          expected_front_app: str, baseline_pixels: tuple[int, int],
                          expected: dict[str, Any] | None = None) -> dict[str, Any]:
    if not isinstance(metadata, dict):
        raise VisualRouteError("visual_screenshot_metadata_unavailable")
    if (metadata.get("background") is not True or metadata.get("full_resolution") is not True
            or metadata.get("coordinate_space") != "window"
            or metadata.get("window") != expected_window_ref
            or metadata.get("changed_during_capture") is not False
            or metadata.get("front_app") != expected_front_app):
        raise VisualRouteError("visual_screenshot_scope_unverified")
    width, height = metadata.get("width"), metadata.get("height")
    window_id, screenshot_id = metadata.get("window_id"), metadata.get("screenshot_id")
    frame = metadata.get("window_frame")
    if (isinstance(width, bool) or not isinstance(width, int)
            or isinstance(height, bool) or not isinstance(height, int)
            or (width, height) != baseline_pixels):
        raise VisualRouteError("visual_screenshot_not_full_size")
    if (isinstance(window_id, bool) or not isinstance(window_id, int) or window_id <= 0
            or not isinstance(screenshot_id, str) or not screenshot_id
            or not isinstance(metadata.get("capture_method"), str)
            or not isinstance(frame, dict)):
        raise VisualRouteError("visual_screenshot_identity_unverified")
    for key in ("x", "y", "width", "height"):
        value = frame.get(key)
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
            raise VisualRouteError("visual_screenshot_identity_unverified")
    if frame["width"] <= 0 or frame["height"] <= 0:
        raise VisualRouteError("visual_screenshot_identity_unverified")
    surface = {
        "window_ref": expected_window_ref, "window_id": window_id,
        "width": width, "height": height, "window_frame": dict(frame),
        "capture_method": metadata["capture_method"], "screenshot_id": screenshot_id,
    }
    if expected is not None:
        for key in ("window_id", "width", "height", "window_frame", "capture_method"):
            if surface[key] != expected.get(key):
                raise VisualRouteError("visual_screenshot_surface_changed")
        if screenshot_id == expected.get("screenshot_id"):
            raise VisualRouteError("visual_screenshot_id_not_refreshed")
    return surface


def focused_search_field(mcp: MCPClient, bundle_id: str, window_ref: str,
                         label: str, role: str, expected_value: str) -> dict[str, Any]:
    tree = get_tree(mcp, bundle_id, root=window_ref)
    focused = tree.get("focused")
    if (tree.get("root") != window_ref or not isinstance(tree.get("tree"), dict)
            or not isinstance(focused, dict)):
        raise VisualRouteError("visual_click_target_focus_not_confirmed")
    labels = {focused.get("title"), focused.get("description")}
    ref = focused.get("ref")
    if (focused.get("role") != role or label not in labels
            or not isinstance(ref, str) or not ref or not tree_contains_ref(tree["tree"], ref)):
        raise VisualRouteError("visual_click_target_focus_not_confirmed")
    try:
        field = read_field_by_ref(mcp, bundle_id, ref, label)
    except RuntimeError:
        raise VisualRouteError("visual_click_target_focus_not_confirmed") from None
    if field["role"] != role or field["value"] != expected_value:
        raise VisualRouteError("visual_click_target_focus_not_confirmed")
    return field


def tree_contains_ref(node: Any, ref: str) -> bool:
    if not isinstance(node, dict):
        return False
    if node.get("ref") == ref:
        return True
    children = node.get("children")
    if not isinstance(children, list):
        return False
    return any(tree_contains_ref(child, ref) for child in children)


def point(status: str, *, reason: str | None = None, count: int = 0) -> dict[str, Any]:
    value: dict[str, Any] = {"status": status, "tool_call_count": count}
    if reason:
        value["reason"] = reason
    return value


def get_tree(mcp: MCPClient, bundle_id: str, *, root: str | None = None, max_depth: int = 8) -> dict[str, Any]:
    arguments: dict[str, Any] = {"app": bundle_id, "max_depth": max_depth}
    if root is not None:
        arguments["root"] = root
    result, error, _ = mcp.call("mac_ui_tree", arguments)
    if error or not result:
        raise RuntimeError(error or "ax_tree_unavailable")
    return result


def select_main_window(window_result: dict[str, Any], bundle_id: str) -> tuple[dict[str, Any] | None, str]:
    if window_result.get("complete") is not True or window_result.get("truncated") is True:
        return None, "partial"
    windows = window_result.get("windows", [])
    if not isinstance(windows, list):
        return None, "invalid"
    candidates = [
        window for window in windows if isinstance(window, dict)
        and window.get("main") is True and window.get("minimized") is False
        and window.get("bundle_id") == bundle_id
        and isinstance(window.get("ref"), str) and bool(window.get("ref"))
    ]
    if len(candidates) == 1:
        return candidates[0], "verified"
    if len(candidates) > 1:
        return None, "ambiguous"
    return None, "absent"


def read_field_by_ref(mcp: MCPClient, bundle_id: str, ref: str, label: str) -> dict[str, Any]:
    result = get_tree(mcp, bundle_id, root=ref, max_depth=0)
    node = result.get("tree")
    if result.get("complete") is not True or not isinstance(node, dict):
        raise RuntimeError("targeted_field_read_incomplete")
    node_labels = {node.get("title"), node.get("description")}
    value = node.get("value")
    if (node.get("ref") != ref or node.get("role") not in TEXT_ROLES
            or label not in node_labels or not isinstance(value, str)):
        raise RuntimeError("targeted_field_identity_mismatch")
    return {"ref": ref, "role": node["role"], "value": value}


def resolve_search_field(mcp: MCPClient, bundle_id: str, window_ref: str,
                         labels: tuple[str, ...], role: str) -> dict[str, Any]:
    for label in labels:
        search_result, error, _ = mcp.call("mac_find", {
            "app": bundle_id, "root": window_ref, "role": role,
            "text": label, "exact": True, "limit": 2,
        })
        if error or not search_result:
            return {"status": "partial", "reason": "search_call_failed", "search_complete": False,
                    "stopped_by": error or "missing_search_result", "candidate_count": 0}
        classification, candidate, count = classify_search_result(search_result, label, role)
        if classification == "invalid":
            return {"status": "partial", "reason": "search_result_shape_unverified",
                    "search_complete": False, "stopped_by": "invalid_result_shape", "candidate_count": 0}
        if classification == "absent":
            continue
        if classification == "partial_no_match":
            return {"status": "partial", "reason": "search_incomplete_no_positive_match",
                    "search_complete": False, "stopped_by": search_result.get("stopped_by"),
                    "candidate_count": 0}
        if classification == "ambiguous":
            return {"status": "ambiguous", "reason": "multiple_exact_fields_in_main_window",
                    "search_complete": search_result.get("complete") is True,
                    "stopped_by": search_result.get("stopped_by"), "candidate_count": count}
        assert candidate is not None
        try:
            field = read_field_by_ref(mcp, bundle_id, candidate["ref"], label)
        except RuntimeError:
            return {"status": "partial", "reason": "targeted_field_read_unverified",
                    "search_complete": search_result.get("complete") is True,
                    "stopped_by": search_result.get("stopped_by"), "candidate_count": count,
                    "role": candidate.get("role"), "label_verified": True, "label": label}
        if classification == "partial_match":
            return {"status": "partial", "reason": "search_incomplete_unique_identity_unproven",
                    "search_complete": False, "stopped_by": search_result.get("stopped_by"),
                    "candidate_count": count, "role": field["role"], "label_verified": True,
                    "targeted_read_verified": True, "label": label}
        return {"status": "verified", "field": field, "reason": None, "search_complete": True,
                "stopped_by": None, "candidate_count": count, "label_verified": True,
                "targeted_read_verified": True, "label": label}
    return {"status": "absent", "reason": "search_field_not_found_in_complete_main_window_search",
            "search_complete": True, "stopped_by": None, "candidate_count": 0}


def status_snapshot(mcp: MCPClient, timeout: float = 40) -> dict[str, Any]:
    result, error, _ = mcp.call("mac_status", {}, timeout=timeout)
    if error or not result:
        raise RuntimeError(error or "mac_status_unavailable")
    return result


def capture(mcp: MCPClient, bundle_id: str, window_ref: str) -> tuple[dict[str, Any] | None, str | None, list[dict[str, Any]]]:
    return mcp.call("mac_screenshot_markup", {
        "app": bundle_id, "background": True, "window": window_ref,
        "full_resolution": True, "ocr": True,
    }, timeout=60)


def cursor_signature(status: dict[str, Any]) -> tuple[float, float] | None:
    cursor = status.get("cursor_display")
    if isinstance(cursor, dict) and isinstance(cursor.get("x"), (int, float)) and isinstance(cursor.get("y"), (int, float)):
        return (float(cursor["x"]), float(cursor["y"]))
    return None


def settle_after_approval(mcp: MCPClient, bundle_id: str, *, still_seconds: float = 3, timeout: float = 60) -> None:
    """Have the person approve the app before the pointer is recorded, because answering moves it.

    The window list is only read to raise the question; its result is not used.
    """
    mcp.call("mac_window", {"action": "list", "app": bundle_id})
    deadline = time.monotonic() + timeout
    previous, since = cursor_signature(status_snapshot(mcp)), time.monotonic()
    while time.monotonic() - since < still_seconds:
        if time.monotonic() >= deadline:
            raise RuntimeError("pointer_still_moving_after_approval")
        time.sleep(0.5)
        current = cursor_signature(status_snapshot(mcp))
        if current != previous:
            previous, since = current, time.monotonic()


def foreground_identity_is_unchanged(status: dict[str, Any], expected_bundle_id: str) -> bool:
    current_bundle_id = status.get("frontmost_bundle_id")
    return (isinstance(expected_bundle_id, str) and bool(expected_bundle_id)
            and isinstance(current_bundle_id, str) and bool(current_bundle_id)
            and current_bundle_id == expected_bundle_id)


class VisualRouteError(RuntimeError):
    def __init__(self, reason: str, *, failure_detail: dict[str, Any] | None = None) -> None:
        super().__init__(reason)
        stage = failure_detail.get("stage") if isinstance(failure_detail, dict) else None
        cause = failure_detail.get("cause") if isinstance(failure_detail, dict) else None
        self.failure_detail = visual_failure_detail(stage, cause) if (
            isinstance(stage, str) and isinstance(cause, str)
        ) else None


class LocalVisionOCR:
    """Compile a private, temporary Vision helper and keep OCR results in memory."""

    _ERROR_CODES = {
        "invalid_image": "local_vision_ocr_invalid_image",
        "invalid_crop": "local_vision_ocr_invalid_crop",
        "invalid_observation": "local_vision_ocr_result_invalid",
        "recognition_failed": "local_vision_ocr_recognition_failed",
        "result_encoding_failed": "local_vision_ocr_result_encoding_failed",
    }

    @classmethod
    def _helper_failure_reason(cls, stderr: bytes) -> str:
        prefix = b"visual_ocr_error:"
        for line in stderr.splitlines():
            marker = line.find(prefix)
            if marker >= 0:
                code = line[marker + len(prefix):].decode("ascii", "ignore")
                parts = code.split(":")
                safe_domain = (len(parts) == 3 and parts[1]
                               and parts[1][0].isascii() and parts[1][0].isalpha()
                               and all(char.isascii() and (char.isalnum() or char in "._-")
                                       for char in parts[1]))
                if (len(parts) == 3 and parts[0] == "recognition_failed"
                        and safe_domain
                        and parts[2].lstrip("-").isdigit()):
                    if parts[1] == "com.apple.Vision" and parts[2] == "8":
                        return "local_vision_ocr_not_implemented"
                    return f"local_vision_ocr_recognition_failed:{parts[1]}:{parts[2]}"
                if code in cls._ERROR_CODES:
                    return cls._ERROR_CODES[code]
        return "local_vision_ocr_helper_failed"

    def __init__(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="mac-control-visual-ocr-")
        workdir = Path(self.temporary.name)
        cache = workdir / "module-cache"
        cache.mkdir()
        source = Path(__file__).with_name("fixtures") / "VisualOCR.swift"
        self.executable = workdir / "visual-ocr"
        try:
            compiled = subprocess.run(
                ["xcrun", "swiftc", "-module-cache-path", str(cache), "-parse-as-library",
                 str(source), "-o", str(self.executable)],
                check=False, capture_output=True, text=True, timeout=90,
            )
        except (OSError, subprocess.SubprocessError):
            self.temporary.cleanup()
            raise VisualRouteError("local_vision_ocr_unavailable") from None
        if compiled.returncode != 0:
            self.temporary.cleanup()
            raise VisualRouteError("local_vision_ocr_unavailable")

    def recognize(self, image_data: bytes) -> tuple[int, int, list[dict[str, Any]]]:
        try:
            completed = subprocess.run(
                [str(self.executable)], input=image_data, check=False,
                capture_output=True, timeout=90,
            )
        except subprocess.TimeoutExpired:
            raise VisualRouteError("local_vision_ocr_timeout") from None
        except OSError:
            raise VisualRouteError("local_vision_ocr_execution_failed") from None
        if completed.returncode != 0:
            raise VisualRouteError(self._helper_failure_reason(completed.stderr))
        try:
            payload = json.loads(completed.stdout)
        except (json.JSONDecodeError, UnicodeDecodeError):
            raise VisualRouteError("local_vision_ocr_invalid_output") from None
        width = payload.get("image_width") if isinstance(payload, dict) else None
        height = payload.get("image_height") if isinstance(payload, dict) else None
        observations = payload.get("observations") if isinstance(payload, dict) else None
        if (isinstance(width, bool) or not isinstance(width, int) or width <= 0
                or isinstance(height, bool) or not isinstance(height, int) or height <= 0
                or not isinstance(observations, list)):
            raise VisualRouteError("local_vision_ocr_result_invalid")
        return width, height, observations

    def recognize_wechat_search_fallback(
            self, image_data: bytes) -> tuple[int, int, list[list[dict[str, Any]]]]:
        """Re-read only the candidate WeChat header with two English-only Vision ROIs."""
        try:
            completed = subprocess.run(
                [str(self.executable), "--wechat-search-fallback"], input=image_data,
                check=False, capture_output=True, timeout=WECHAT_SEARCH_FALLBACK_TIMEOUT_SECONDS,
            )
        except subprocess.TimeoutExpired:
            raise VisualRouteError("local_vision_ocr_fallback_timeout") from None
        except OSError:
            raise VisualRouteError("local_vision_ocr_fallback_execution_failed") from None
        if completed.returncode != 0:
            raise VisualRouteError(self._helper_failure_reason(completed.stderr))
        try:
            payload = json.loads(completed.stdout)
        except (json.JSONDecodeError, UnicodeDecodeError):
            raise VisualRouteError("local_vision_ocr_result_invalid") from None
        width = payload.get("image_width") if isinstance(payload, dict) else None
        height = payload.get("image_height") if isinstance(payload, dict) else None
        passes = payload.get("passes") if isinstance(payload, dict) else None
        if (isinstance(width, bool) or not isinstance(width, int) or width <= 0
                or isinstance(height, bool) or not isinstance(height, int) or height <= 0
                or not isinstance(passes, list) or len(passes) != 2
                or any(not isinstance(item, dict) or not isinstance(item.get("observations"), list)
                       for item in passes)):
            raise VisualRouteError("local_vision_ocr_result_invalid")
        return width, height, [item["observations"] for item in passes]

    def diagnose_wechat_search(self, image_data: bytes,
                               expected_size: tuple[int, int]) -> dict[str, Any]:
        try:
            completed = subprocess.run(
                [str(self.executable), "--wechat-search-diagnostic"], input=image_data,
                check=False, capture_output=True, timeout=WECHAT_SEARCH_DIAGNOSTIC_TIMEOUT_SECONDS,
            )
        except subprocess.TimeoutExpired:
            raise VisualRouteError("local_vision_ocr_diagnostic_timeout") from None
        except OSError:
            raise VisualRouteError("local_vision_ocr_diagnostic_execution_failed") from None
        if completed.returncode != 0:
            raise VisualRouteError(self._helper_failure_reason(completed.stderr))
        try:
            payload = json.loads(completed.stdout)
        except (json.JSONDecodeError, UnicodeDecodeError):
            raise VisualRouteError("local_vision_ocr_result_invalid") from None

        width = payload.get("image_width") if isinstance(payload, dict) else None
        height = payload.get("image_height") if isinstance(payload, dict) else None
        if ((width, height) != expected_size or isinstance(width, bool) or not isinstance(width, int)
                or isinstance(height, bool) or not isinstance(height, int)):
            raise VisualRouteError("visual_ocr_image_dimensions_mismatch")

        def read_observations(name: str) -> list[dict[str, Any]]:
            raw_pass = payload.get(name)
            raw_observations = raw_pass.get("observations") if isinstance(raw_pass, dict) else None
            if not isinstance(raw_observations, list) or len(raw_observations) > 500:
                raise VisualRouteError("local_vision_ocr_result_invalid")
            observations: list[dict[str, Any]] = []
            for raw in raw_observations:
                if (not isinstance(raw, dict) or not isinstance(raw.get("text"), str)
                        or not raw["text"] or len(raw["text"]) > 300):
                    raise VisualRouteError("local_vision_ocr_result_invalid")
                observation = {key: raw.get(key) for key in
                               ("text", "confidence", "x", "y", "width", "height")}
                if visual_observation_bounds(observation) is None:
                    raise VisualRouteError("local_vision_ocr_result_invalid")
                observations.append(observation)
            return observations

        full_frame = read_observations("full_frame")
        roi_passes = [read_observations("roi_1"), read_observations("roi_2")]
        labels = APPS["wechat"]["labels"]
        roi_names = ("roi_1", "roi_2")
        roi_summaries = {
            name: summarize_wechat_diagnostic_observations(observations, labels)
            for name, observations in zip(roi_names, roi_passes)
        }
        primary_summary = summarize_wechat_diagnostic_observations(full_frame, labels)
        roi_geometry_agreement = wechat_diagnostic_geometry_agreement(
            roi_passes[0], roi_passes[1], labels)
        route_status, failure_detail = wechat_diagnostic_route_verdict(
            full_frame, roi_passes, labels)

        raw_quality = payload.get("image_quality")
        if not isinstance(raw_quality, dict):
            raise VisualRouteError("local_vision_ocr_result_invalid")
        quality_status = raw_quality.get("status")
        brightness = raw_quality.get("brightness_bucket")
        contrast = raw_quality.get("contrast_bucket")
        clipping = raw_quality.get("clipping_bucket")
        if quality_status == "ok":
            if (not isinstance(brightness, str)
                    or brightness not in {"dark", "balanced", "bright"}
                    or not isinstance(contrast, str)
                    or contrast not in {"low", "moderate", "high"}
                    or not isinstance(clipping, str)
                    or clipping not in {"low", "moderate", "high"}):
                raise VisualRouteError("local_vision_ocr_result_invalid")
        elif (quality_status != "unavailable" or brightness != "unavailable"
              or contrast != "unavailable" or clipping != "unavailable"):
            raise VisualRouteError("local_vision_ocr_result_invalid")
        sanitized: dict[str, Any] = {
            "image_width": width,
            "image_height": height,
            "full_frame": primary_summary,
            "roi_1": roi_summaries["roi_1"],
            "roi_2": roi_summaries["roi_2"],
            "roi_geometry_agreement": roi_geometry_agreement,
            "route_status": route_status,
        }
        sanitized["image_quality"] = {
            "status": quality_status, "brightness_bucket": brightness,
            "contrast_bucket": contrast, "clipping_bucket": clipping,
        }
        if failure_detail is not None:
            detail = visual_failure_detail(failure_detail.get("stage"), failure_detail.get("cause"))
            if detail is None:
                raise VisualRouteError("local_vision_ocr_result_invalid")
            sanitized["failure_detail"] = detail
        return sanitized

    def grayscale_crop(self, image_data: bytes, region: dict[str, Any],
                       surface: dict[str, Any], *, timeout: float = 25
                       ) -> tuple[int, int, bytes]:
        values = [region.get(key) for key in ("x", "y", "width", "height")]
        if any(isinstance(value, bool) or not isinstance(value, (int, float))
               or not math.isfinite(value) for value in values):
            raise VisualRouteError("local_visual_crop_invalid")
        x, y, width, height = (float(value) for value in values)
        image_width, image_height = surface["width"], surface["height"]
        left = max(0, math.floor(x * image_width))
        top = max(0, math.floor(y * image_height))
        right = min(image_width, math.ceil((x + width) * image_width))
        bottom = min(image_height, math.ceil((y + height) * image_height))
        crop_width, crop_height = right - left, bottom - top
        if crop_width <= 0 or crop_height <= 0:
            raise VisualRouteError("local_visual_crop_invalid")
        if (isinstance(timeout, bool) or not isinstance(timeout, (int, float))
                or not math.isfinite(timeout) or timeout < FOCUS_BLINK_MIN_CROP_TIMEOUT_SECONDS):
            raise VisualRouteError("local_visual_crop_invalid")
        try:
            completed = subprocess.run(
                [str(self.executable), "--gray-crop", *(f"{value:.9f}" for value in (x, y, width, height))],
                input=image_data, check=False, capture_output=True, timeout=float(timeout),
            )
        except subprocess.TimeoutExpired:
            raise VisualRouteError("local_visual_crop_timeout") from None
        except (OSError, subprocess.SubprocessError):
            raise VisualRouteError("local_visual_crop_failed") from None
        if completed.returncode != 0 or len(completed.stdout) != crop_width * crop_height:
            raise VisualRouteError("local_visual_crop_failed")
        return crop_width, crop_height, completed.stdout

    def close(self) -> None:
        self.temporary.cleanup()


def image_bytes_from_blocks(blocks: list[dict[str, Any]]) -> bytes:
    images = [block for block in blocks if isinstance(block, dict) and block.get("type") == "image"]
    if len(images) != 1 or images[0].get("mimeType") not in {"image/jpeg", "image/png"}:
        raise VisualRouteError("visual_screenshot_image_unavailable")
    encoded = images[0].get("data")
    if not isinstance(encoded, str) or not encoded:
        raise VisualRouteError("visual_screenshot_image_unavailable")
    try:
        data = base64.b64decode(encoded, validate=True)
    except (binascii.Error, ValueError):
        raise VisualRouteError("visual_screenshot_image_invalid") from None
    if not data:
        raise VisualRouteError("visual_screenshot_image_invalid")
    return data


def normalize_visual_text(value: str) -> str:
    normalized = unicodedata.normalize("NFKC", value).casefold()
    return "".join(character for character in normalized if character.isalnum())


def visual_observation_bounds(observation: dict[str, Any]) -> tuple[float, float, float, float] | None:
    if not isinstance(observation, dict) or not isinstance(observation.get("text"), str):
        return None
    confidence = observation.get("confidence")
    bounds = tuple(observation.get(key) for key in ("x", "y", "width", "height"))
    if (isinstance(confidence, bool) or not isinstance(confidence, (int, float))
            or not math.isfinite(confidence) or not 0 <= confidence <= 1):
        return None
    if any(isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value)
           for value in bounds):
        return None
    x, y, width, height = (float(value) for value in bounds)
    if x < 0 or y < 0 or width <= 0 or height <= 0 or x + width > 1 or y + height > 1:
        return None
    return x, y, width, height


def visual_field_region(observations: list[dict[str, Any]], labels: tuple[str, ...]) -> dict[str, Any]:
    normalized_labels = {normalize_visual_text(label) for label in labels if normalize_visual_text(label)}
    if not normalized_labels or any(visual_observation_bounds(item) is None for item in observations):
        raise VisualRouteError("visual_ocr_observation_invalid")
    candidates = [item for item in observations if normalize_visual_text(item["text"]) in normalized_labels]
    if not candidates:
        raise VisualRouteError("visual_search_label_not_visible")
    if len(candidates) != 1:
        raise VisualRouteError("visual_search_label_ambiguous")
    anchor = candidates[0]
    confidence = float(anchor["confidence"])
    if confidence < VISUAL_LABEL_MIN_CONFIDENCE:
        raise VisualRouteError("visual_search_label_low_confidence")
    x, y, width, height = visual_observation_bounds(anchor) or (0, 0, 0, 0)
    if y + height / 2 > 0.45 or x + width / 2 > 0.65:
        raise VisualRouteError("visual_search_label_outside_expected_header")
    vertical_padding = max(0.008, height * 0.7)
    region = {
        "x": max(0.0, x - 0.018),
        "y": max(0.0, y - vertical_padding),
        "width": min(1.0, x + max(width * 1.45, 0.14)) - max(0.0, x - 0.018),
        "height": min(1.0, y + height + vertical_padding) - max(0.0, y - vertical_padding),
    }
    return {"anchor": anchor, "region": region, "label_keys": normalized_labels}


def visual_label_geometry_agrees(first: dict[str, Any], second: dict[str, Any]) -> bool:
    first_bounds = visual_observation_bounds(first)
    second_bounds = visual_observation_bounds(second)
    if first_bounds is None or second_bounds is None:
        return False
    x1, y1, w1, h1 = first_bounds
    x2, y2, w2, h2 = second_bounds
    intersection_width = max(0.0, min(x1 + w1, x2 + w2) - max(x1, x2))
    intersection_height = max(0.0, min(y1 + h1, y2 + h2) - max(y1, y2))
    intersection = intersection_width * intersection_height
    union = w1 * h1 + w2 * h2 - intersection
    if union <= 0 or intersection / union < 0.5:
        return False
    center_x_delta = abs((x1 + w1 / 2) - (x2 + w2 / 2))
    center_y_delta = abs((y1 + h1 / 2) - (y2 + h2 / 2))
    return (center_x_delta <= max(0.003, min(w1, w2) * 0.35)
            and center_y_delta <= max(0.003, min(h1, h2) * 0.35))


def is_exact_visual_label(observation: Any, normalized_labels: set[str]) -> bool:
    return (isinstance(observation, dict) and isinstance(observation.get("text"), str)
            and normalize_visual_text(observation["text"]) in normalized_labels)


def verified_wechat_search_fallback(
        primary_observations: list[dict[str, Any]],
        fallback_passes: list[list[dict[str, Any]]],
        labels: tuple[str, ...]) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Accept an exact label repeated across both ROI passes at matching geometry."""
    normalized_labels = {normalize_visual_text(label) for label in labels if normalize_visual_text(label)}
    primary = [item for item in primary_observations if is_exact_visual_label(item, normalized_labels)]
    if len(primary) > 1:
        raise VisualRouteError(
            "visual_search_label_ambiguous",
            failure_detail=visual_failure_detail(
                "wechat_full_frame_consistency", "candidate_count_multiple"),
        )
    if primary:
        primary_bounds = visual_observation_bounds(primary[0])
        if primary_bounds is None:
            raise VisualRouteError(
                "visual_search_label_fallback_unverified",
                failure_detail=visual_failure_detail(
                    "wechat_full_frame_consistency", "full_frame_unexpected"),
            )
        primary_x, primary_y, primary_width, primary_height = primary_bounds
        if (primary_y + primary_height / 2 > 0.45
                or primary_x + primary_width / 2 > 0.65
                or float(primary[0]["confidence"]) >= VISUAL_LABEL_MIN_CONFIDENCE):
            raise VisualRouteError(
                "visual_search_label_fallback_unverified",
                failure_detail=visual_failure_detail(
                    "wechat_full_frame_consistency", "full_frame_unexpected"),
            )
    if len(fallback_passes) != 2:
        raise VisualRouteError(
            "visual_search_label_fallback_unverified",
            failure_detail=visual_failure_detail(
                "wechat_roi_agreement", "observation_invalid"),
        )

    agreed_candidates: list[dict[str, Any]] = []
    for pass_index, observations in enumerate(fallback_passes):
        pass_stage = "wechat_roi_first" if pass_index == 0 else "wechat_roi_second"
        if not isinstance(observations, list) or any(
                visual_observation_bounds(item) is None for item in observations):
            raise VisualRouteError(
                "visual_search_label_fallback_unverified",
                failure_detail=visual_failure_detail(pass_stage, "observation_invalid"),
            )
        candidates = [item for item in observations if is_exact_visual_label(item, normalized_labels)]
        if len(candidates) > 1:
            raise VisualRouteError(
                "visual_search_label_ambiguous",
                failure_detail=visual_failure_detail(pass_stage, "candidate_count_multiple"),
            )
        if not candidates:
            raise VisualRouteError(
                "visual_search_label_fallback_unverified",
                failure_detail=visual_failure_detail(pass_stage, "candidate_count_zero"),
            )
        if float(candidates[0]["confidence"]) < VISUAL_LABEL_MIN_CONFIDENCE:
            raise VisualRouteError(
                "visual_search_label_low_confidence",
                failure_detail=visual_failure_detail(pass_stage, "candidate_low_confidence"),
            )
        try:
            fallback_field = visual_field_region(observations, labels)
        except VisualRouteError as error:
            cause = ("full_frame_unexpected" if str(error) == "visual_search_label_outside_expected_header"
                     else "observation_invalid")
            raise VisualRouteError(
                str(error), failure_detail=visual_failure_detail("wechat_roi_agreement", cause),
            ) from None
        if not visual_field_is_empty(observations, fallback_field):
            raise VisualRouteError(
                "visual_search_field_not_proven_empty",
                failure_detail=visual_failure_detail(
                    "visual_field_empty_check", "field_empty_unproven"),
            )
        agreed_candidates.append(candidates[0])

    if (not visual_label_geometry_agrees(agreed_candidates[0], agreed_candidates[1])
            or (primary and not visual_label_geometry_agrees(primary[0], agreed_candidates[0]))):
        raise VisualRouteError(
            "visual_search_label_geometry_disagrees",
            failure_detail=visual_failure_detail("wechat_roi_agreement", "geometry_disagrees"),
        )
    supporting_observations = [
        item for observations in fallback_passes for item in observations
        if not is_exact_visual_label(item, normalized_labels)
    ]
    return agreed_candidates[0], supporting_observations


def observations_with_wechat_search_fallback(
        observations: list[dict[str, Any]], labels: tuple[str, ...], app_name: str,
        image_data: bytes, ocr_engine: LocalVisionOCR,
        expected_dimensions: tuple[int, int], *,
        allow_zero_candidate: bool = False) -> list[dict[str, Any]]:
    if app_name != "WeChat":
        return observations
    normalized_labels = {normalize_visual_text(label) for label in labels if normalize_visual_text(label)}
    candidates = [item for item in observations if is_exact_visual_label(item, normalized_labels)]
    if len(candidates) > 1:
        return observations
    if not candidates and not allow_zero_candidate:
        return observations
    if candidates and float(candidates[0]["confidence"]) >= VISUAL_LABEL_MIN_CONFIDENCE:
        return observations
    image_width, image_height, fallback_passes = ocr_engine.recognize_wechat_search_fallback(image_data)
    if ((image_width, image_height) != expected_dimensions
            or len(fallback_passes) != 2):
        raise VisualRouteError(
            "visual_search_label_fallback_unverified",
            failure_detail=visual_failure_detail(
                "wechat_roi_agreement", "observation_invalid"),
        )
    accepted, supporting_observations = verified_wechat_search_fallback(
        observations, fallback_passes, labels)
    accepted = {**accepted, "_fallback_verified": True}
    return ([item for item in observations if not candidates or item is not candidates[0]]
            + [accepted] + supporting_observations)


def observations_in_visual_field(observations: list[dict[str, Any]], field: dict[str, Any]) -> list[dict[str, Any]]:
    region = field["region"]
    left, top = region["x"], region["y"]
    right, bottom = left + region["width"], top + region["height"]
    matches = []
    for observation in observations:
        x, y, width, height = visual_observation_bounds(observation) or (0, 0, 0, 0)
        if x < right and x + width > left and y < bottom and y + height > top:
            matches.append(observation)
    return matches


def visual_placeholder_detected(observations: list[dict[str, Any]], field: dict[str, Any]) -> bool:
    within = observations_in_visual_field(observations, field)
    anchor = field.get("anchor")
    if not within or not isinstance(anchor, dict):
        return False
    anchor_bounds = visual_observation_bounds(anchor)
    if anchor_bounds is None or float(anchor["confidence"]) < VISUAL_LABEL_MIN_CONFIDENCE:
        return False
    anchor_x, anchor_y, anchor_width, anchor_height = anchor_bounds
    anchor_text = normalize_visual_text(anchor["text"])
    if not anchor_text or anchor_text not in field["label_keys"]:
        return False
    for item in within:
        bounds = visual_observation_bounds(item)
        if (float(item["confidence"]) < VISUAL_LABEL_MIN_CONFIDENCE
                or normalize_visual_text(item["text"]) != anchor_text or bounds is None):
            continue
        if all(abs(actual - expected) <= max(0.002, size * 0.04)
               for actual, expected, size in zip(
                   bounds, anchor_bounds,
                   (anchor_width, anchor_height, anchor_width, anchor_height))):
            return True
    return False


def visual_field_is_empty(observations: list[dict[str, Any]], field: dict[str, Any]) -> bool:
    within = observations_in_visual_field(observations, field)
    if not within:
        return False

    anchor = field.get("anchor")
    if not isinstance(anchor, dict):
        return False
    anchor_bounds = visual_observation_bounds(anchor)
    if anchor_bounds is None or float(anchor["confidence"]) < VISUAL_LABEL_MIN_CONFIDENCE:
        return False
    anchor_x, anchor_y, anchor_width, anchor_height = anchor_bounds
    anchor_text = normalize_visual_text(anchor["text"])
    if not anchor_text or anchor_text not in field["label_keys"]:
        return False
    current_anchor_matches = []
    for item in within:
        bounds = visual_observation_bounds(item)
        if (normalize_visual_text(item["text"]) == anchor_text and bounds is not None
                and all(abs(actual - expected) <= max(0.002, size * 0.04)
                        for actual, expected, size in zip(
                            bounds, anchor_bounds, (anchor_width, anchor_height,
                                                    anchor_width, anchor_height)))):
            current_anchor_matches.append(item)
    if not current_anchor_matches:
        return False

    # Vision may return both a complete placeholder and overlapping word fragments.
    # Accept only fragments fully covered by that same exact placeholder observation;
    # any other OCR text, or missing OCR evidence, keeps the field unverified.
    for item in within:
        item_text = normalize_visual_text(item["text"])
        if (float(item["confidence"]) < VISUAL_LABEL_MIN_CONFIDENCE
                or not item_text or item_text not in anchor_text):
            return False
        x, y, width, height = visual_observation_bounds(item) or (0, 0, 0, 0)
        tolerance_x = max(0.002, anchor_width * 0.04)
        tolerance_y = max(0.002, anchor_height * 0.15)
        if (x < anchor_x - tolerance_x or y < anchor_y - tolerance_y
                or x + width > anchor_x + anchor_width + tolerance_x
                or y + height > anchor_y + anchor_height + tolerance_y):
            return False
    return True


def summarize_wechat_diagnostic_observations(
        observations: list[dict[str, Any]], labels: tuple[str, ...]) -> dict[str, str]:
    normalized_labels = {normalize_visual_text(label) for label in labels if normalize_visual_text(label)}
    candidates = [item for item in observations if is_exact_visual_label(item, normalized_labels)]
    if len(candidates) == 0:
        candidate_status = "zero"
        confidence_status = "not_applicable"
        empty_status = "not_evaluated"
    elif len(candidates) > 1:
        candidate_status = "multiple"
        confidence_status = "multiple_candidates"
        empty_status = "not_evaluated"
    else:
        candidate_status = "one"
        confidence_status = ("meets_threshold" if float(candidates[0]["confidence"])
                             >= VISUAL_LABEL_MIN_CONFIDENCE else "below_threshold")
        try:
            field = visual_field_region(observations, labels)
        except VisualRouteError:
            empty_status = "unproven"
        else:
            empty_status = "proven_empty" if visual_field_is_empty(observations, field) else "unproven"
    return {
        "exact_search_candidate_status": candidate_status,
        "confidence_status": confidence_status,
        "empty_field_status": empty_status,
    }


def wechat_diagnostic_geometry_agreement(
        first_observations: list[dict[str, Any]], second_observations: list[dict[str, Any]],
        labels: tuple[str, ...]) -> str:
    normalized_labels = {normalize_visual_text(label) for label in labels if normalize_visual_text(label)}
    first = [item for item in first_observations if is_exact_visual_label(item, normalized_labels)]
    second = [item for item in second_observations if is_exact_visual_label(item, normalized_labels)]
    if len(first) != 1 or len(second) != 1:
        return "not_assessable"
    return "matched" if visual_label_geometry_agrees(first[0], second[0]) else "disagrees"


def wechat_diagnostic_route_verdict(
        primary_observations: list[dict[str, Any]],
        fallback_passes: list[list[dict[str, Any]]],
        labels: tuple[str, ...]) -> tuple[str, dict[str, str] | None]:
    """Apply the same exact-label, confidence, geometry, and positive-empty gates as input routing."""
    normalized_labels = {normalize_visual_text(label) for label in labels if normalize_visual_text(label)}
    primary = [item for item in primary_observations if is_exact_visual_label(item, normalized_labels)]
    if len(primary) > 1:
        return "rejected", visual_failure_detail(
            "wechat_full_frame_consistency", "candidate_count_multiple")

    if primary and float(primary[0]["confidence"]) >= VISUAL_LABEL_MIN_CONFIDENCE:
        try:
            field = visual_field_region(primary_observations, labels)
        except VisualRouteError as error:
            cause = ("full_frame_unexpected" if str(error) == "visual_search_label_outside_expected_header"
                     else "candidate_low_confidence" if str(error) == "visual_search_label_low_confidence"
                     else "observation_invalid")
            return "rejected", visual_failure_detail("wechat_full_frame_consistency", cause)
        if not visual_field_is_empty(primary_observations, field):
            return "rejected", visual_failure_detail("visual_field_empty_check", "field_empty_unproven")
        return "primary_candidate_eligible", None

    try:
        verified_wechat_search_fallback(primary_observations, fallback_passes, labels)
    except VisualRouteError as error:
        if error.failure_detail is not None:
            return "rejected", error.failure_detail
        return "rejected", visual_failure_detail("wechat_roi_agreement", "observation_invalid")
    return "roi_fallback_eligible", None


def visual_field_matches_text(observations: list[dict[str, Any]], field: dict[str, Any], expected: str) -> bool:
    normalized = normalize_visual_text(expected)
    if not normalized:
        return False
    within = observations_in_visual_field(observations, field)
    matches = [item for item in observations if normalize_visual_text(item["text"]) == normalized]
    return (len(within) == 1 and len(matches) == 1 and within[0] is matches[0]
            and float(within[0]["confidence"]) >= 0.86)


def visual_focus_click_point(observation: dict[str, Any], field: dict[str, Any],
                             surface: dict[str, Any], *, inside_text: bool = False
                             ) -> tuple[int, int, tuple[float, float]]:
    x, y, width, height = visual_observation_bounds(observation) or (0, 0, 0, 0)
    region = field["region"]
    focus_x = x + width * 0.5 if inside_text else x + width + max(0.004, height * 0.25)
    focus_y = y + height / 2
    if (focus_x < region["x"] or focus_x >= region["x"] + region["width"]
            or focus_y < region["y"] or focus_y >= region["y"] + region["height"]):
        raise VisualRouteError("visual_focus_point_outside_search_region")
    click_x = min(surface["width"] - 1, max(0, int(focus_x * surface["width"])))
    click_y = min(surface["height"] - 1, max(0, int(focus_y * surface["height"])))
    if (click_x < region["x"] * surface["width"]
            or click_x >= (region["x"] + region["width"]) * surface["width"]
            or click_y < region["y"] * surface["height"]
            or click_y >= (region["y"] + region["height"]) * surface["height"]):
        raise VisualRouteError("visual_focus_point_outside_search_region")
    return click_x, click_y, (focus_x, focus_y)


def crop_pixel_dimensions(field: dict[str, Any], surface: dict[str, Any]) -> tuple[int, int, int, int]:
    region = field["region"]
    left = math.floor(region["x"] * surface["width"])
    top = math.floor(region["y"] * surface["height"])
    right = math.ceil((region["x"] + region["width"]) * surface["width"])
    bottom = math.ceil((region["y"] + region["height"]) * surface["height"])
    return left, top, max(0, right - left), max(0, bottom - top)


def visual_focus_caret_pixel_delta_candidate(before: tuple[int, int, bytes], after: tuple[int, int, bytes],
                                             field: dict[str, Any], surface: dict[str, Any],
                                             focus_point: tuple[float, float]) -> bool:
    """Detect a caret-like pixel change; this is only a candidate signal, never focus proof."""
    left, top, width, height = crop_pixel_dimensions(field, surface)
    if (before[:2] != (width, height) or after[:2] != (width, height)
            or len(before[2]) != width * height or len(after[2]) != width * height
            or width <= 0 or height < 6):
        return False
    focus_x, focus_y = focus_point
    expected_x = round(focus_x * surface["width"]) - left
    expected_y = round(focus_y * surface["height"]) - top
    columns = range(max(0, expected_x - 3), min(width, expected_x + 4))
    rows = range(max(0, expected_y - height // 3), min(height, expected_y + height // 3 + 1))
    changed_rows = []
    for row in rows:
        if any(abs(before[2][row * width + column] - after[2][row * width + column])
               >= VISUAL_FOCUS_PIXEL_DELTA_THRESHOLD
               for column in columns):
            changed_rows.append(row)
    longest = current = 0
    previous = None
    for row in changed_rows:
        current = current + 1 if previous is not None and row == previous + 1 else 1
        longest = max(longest, current)
        previous = row
    return longest >= max(4, math.ceil(height * 0.28))


def classify_visual_focus_evidence(caret_pixel_candidate: bool, *,
                                  independent_indicator_verified: bool = False) -> str:
    """Only an independently verified visual indicator can prove focus; caret pixels cannot."""
    if independent_indicator_verified:
        return "verified"
    return "caret_pixel_candidate_only" if caret_pixel_candidate else "no_supported_signal"


def visual_focus_caret_candidate_visible(pixels: tuple[int, int, bytes], field: dict[str, Any],
                                         surface: dict[str, Any],
                                         focus_point: tuple[float, float]) -> bool | None:
    """Classify one frame for a narrow caret-like pixel stroke; this never proves focus."""
    left, top, width, height = crop_pixel_dimensions(field, surface)
    if (pixels[:2] != (width, height) or width <= 0 or height < 6
            or len(pixels[2]) != width * height):
        return None
    focus_x, focus_y = focus_point
    expected_x = round(focus_x * surface["width"]) - left
    expected_y = round(focus_y * surface["height"]) - top
    minimum_run = max(4, math.ceil(height * 0.28))
    vertical_radius = min(height // 3, max(minimum_run, math.ceil(height * 0.32)))
    row_start = max(0, expected_y - vertical_radius)
    row_stop = min(height, expected_y + vertical_radius + 1)
    for column in range(max(0, expected_x - 3), min(width, expected_x + 4)):
        current_run = 0
        for row in range(row_start, row_stop):
            neighbor_columns = (column - 5, column + 5)
            if any(neighbor < 0 or neighbor >= width for neighbor in neighbor_columns):
                current_run = 0
                continue
            center = pixels[2][row * width + column]
            neighbor_values = [pixels[2][row * width + neighbor] for neighbor in neighbor_columns]
            background = (neighbor_values[0] + neighbor_values[1]) // 2
            if abs(center - background) >= VISUAL_FOCUS_PIXEL_DELTA_THRESHOLD:
                current_run += 1
                if current_run >= minimum_run:
                    return True
            else:
                current_run = 0
    return False


def visual_focus_blink_summary(observations: list[bool | None], *, complete: bool) -> str:
    if not complete or len(observations) != FOCUS_BLINK_MAX_CAPTURE_COUNT or any(
            item is None for item in observations):
        return "incomplete_observation"
    values = [bool(item) for item in observations]
    transitions = sum(left != right for left, right in zip(values, values[1:]))
    if sum(values) >= 2 and len(values) - sum(values) >= 2 and transitions >= 2:
        return "alternating_caret_like_pixels"
    if all(values):
        return "steady_caret_like_pixels"
    if any(values):
        return "candidate_pixels_without_alternation"
    return "no_candidate_pixels_observed"


def safe_capture_method(value: Any) -> str:
    return value if isinstance(value, str) and value in SAFE_CAPTURE_METHODS else "unknown"


def visual_focus_diagnostic_metrics(before: tuple[int, int, bytes], after: tuple[int, int, bytes],
                                    field: dict[str, Any], surface: dict[str, Any],
                                    click_point: tuple[float, float]) -> dict[str, Any]:
    left, top, width, height = crop_pixel_dimensions(field, surface)
    anchor = field.get("anchor")
    anchor_bounds = visual_observation_bounds(anchor) if isinstance(anchor, dict) else None
    valid = (before[:2] == (width, height) and after[:2] == (width, height)
             and len(before[2]) == width * height and len(after[2]) == width * height
             and width > 0 and height >= 6 and anchor_bounds is not None)
    if not valid:
        return {"status": "unavailable", "pixel_delta_threshold": VISUAL_FOCUS_PIXEL_DELTA_THRESHOLD,
                "horizontal_sweep": {"scan_band": "ocr_derived_search_field_region",
                                      "sampled_center_count": 0, "sample_stride_px": 0,
                                      "vertical_rows_scanned": 0,
                                      "sampled_centers_with_changes": 0,
                                      "strongest_vertical_run_px": 0, "top_vertical_runs": []}}

    image_width, image_height = surface["width"], surface["height"]
    anchor_x, anchor_y, anchor_width, anchor_height = anchor_bounds
    anchor_center_y = anchor_y + anchor_height / 2
    click_x, _ = click_point

    def bounded(value: int) -> int:
        return max(-FOCUS_DIAGNOSTIC_MAX_METRIC_PX,
                   min(FOCUS_DIAGNOSTIC_MAX_METRIC_PX, value))

    stride = max(1, math.ceil(width / FOCUS_DIAGNOSTIC_MAX_SWEEP_COLUMNS))
    sampled_centers = range(0, width, stride)
    expected_y = round(anchor_center_y * image_height) - top
    vertical_radius = min(height // 3, (FOCUS_DIAGNOSTIC_MAX_SWEEP_ROWS - 1) // 2)
    rows = range(max(0, expected_y - vertical_radius),
                 min(height, expected_y + vertical_radius + 1))
    run_metrics: list[tuple[int, dict[str, Any]]] = []
    sampled_centers_with_changes = 0
    strongest_run = 0
    click_pixel_x = round(click_x * image_width)
    anchor_leading_pixel_x = round(anchor_x * image_width)
    anchor_trailing_pixel_x = round((anchor_x + anchor_width) * image_width)

    for center_column in sampled_centers:
        columns = range(max(0, center_column - FOCUS_DIAGNOSTIC_LANE_HALF_WIDTH_PX),
                        min(width, center_column + FOCUS_DIAGNOSTIC_LANE_HALF_WIDTH_PX + 1))
        changed_rows: list[int] = []
        changed_columns: set[int] = set()
        longest = current = 0
        previous = None
        current_start = None
        longest_start = None
        longest_end = None
        for row in rows:
            changed_here = [column for column in columns
                            if abs(before[2][row * width + column]
                                   - after[2][row * width + column])
                            >= VISUAL_FOCUS_PIXEL_DELTA_THRESHOLD]
            if changed_here:
                changed_rows.append(row)
                changed_columns.update(changed_here)
                current = current + 1 if previous is not None and row == previous + 1 else 1
                if current == 1:
                    current_start = row
                if current > longest:
                    longest = current
                    longest_start = current_start
                    longest_end = row
                previous = row
            else:
                current = 0
                previous = None
                current_start = None
        if changed_rows:
            sampled_centers_with_changes += 1
        strongest_run = max(strongest_run, longest)
        run_center_offset = None
        if longest_start is not None and longest_end is not None:
            run_center_offset = bounded(round(
                (longest_start + longest_end) / 2 + top - anchor_center_y * image_height))
        if longest > 0:
            sample_x = left + center_column
            run_metrics.append((center_column, {
                "offset_from_click_px": bounded(sample_x - click_pixel_x),
                "offset_from_anchor_leading_edge_px": bounded(sample_x - anchor_leading_pixel_x),
                "offset_from_anchor_trailing_edge_px": bounded(sample_x - anchor_trailing_pixel_x),
                "longest_changed_vertical_run_px": bounded(longest),
                "changed_row_count_px": bounded(len(changed_rows)),
                "vertical_run_center_offset_from_anchor_px": run_center_offset,
                "changed_column_count": min(2 * FOCUS_DIAGNOSTIC_LANE_HALF_WIDTH_PX + 1,
                                             len(changed_columns)),
            }))

    ranked_runs = sorted(
        run_metrics,
        key=lambda item: (
            -item[1]["longest_changed_vertical_run_px"],
            -item[1]["changed_row_count_px"],
            -item[1]["changed_column_count"],
            abs(item[1]["offset_from_click_px"]),
            item[1]["offset_from_anchor_leading_edge_px"],
        ),
    )
    top_runs: list[dict[str, Any]] = []
    selected_centers: list[int] = []
    duplicate_radius = 2 * FOCUS_DIAGNOSTIC_LANE_HALF_WIDTH_PX
    for center, metric in ranked_runs:
        if any(abs(center - selected) <= duplicate_radius for selected in selected_centers):
            continue
        selected_centers.append(center)
        top_runs.append(metric)
        if len(top_runs) >= FOCUS_DIAGNOSTIC_MAX_TOP_RUNS:
            break

    return {"status": "measured", "pixel_delta_threshold": VISUAL_FOCUS_PIXEL_DELTA_THRESHOLD,
            "horizontal_sweep": {
                "scan_band": "ocr_derived_search_field_region",
                "sampled_center_count": len(sampled_centers),
                "sample_stride_px": min(FOCUS_DIAGNOSTIC_MAX_METRIC_PX, stride),
                "vertical_rows_scanned": len(rows),
                "sampled_centers_with_changes": min(FOCUS_DIAGNOSTIC_MAX_METRIC_PX,
                                                     sampled_centers_with_changes),
                "strongest_vertical_run_px": bounded(strongest_run),
                "top_vertical_runs": top_runs,
            }}


def visual_selection_visible(before: tuple[int, int, bytes], after: tuple[int, int, bytes],
                             field: dict[str, Any], surface: dict[str, Any],
                             marker_observation: dict[str, Any]) -> bool:
    left, top, crop_width, crop_height = crop_pixel_dimensions(field, surface)
    if (before[:2] != (crop_width, crop_height) or after[:2] != (crop_width, crop_height)
            or len(before[2]) != crop_width * crop_height
            or len(after[2]) != crop_width * crop_height):
        return False
    x, y, width, height = visual_observation_bounds(marker_observation) or (0, 0, 0, 0)
    x0 = max(0, math.floor(x * surface["width"]) - left)
    y0 = max(0, math.floor(y * surface["height"]) - top)
    x1 = min(crop_width, math.ceil((x + width) * surface["width"]) - left)
    y1 = min(crop_height, math.ceil((y + height) * surface["height"]) - top)
    if x1 <= x0 or y1 <= y0:
        return False
    changed_columns = set()
    changed_pixels = 0
    area = (x1 - x0) * (y1 - y0)
    for row in range(y0, y1):
        for column in range(x0, x1):
            index = row * crop_width + column
            if abs(before[2][index] - after[2][index]) >= 32:
                changed_pixels += 1
                changed_columns.add(column)
    return (changed_pixels >= max(8, math.ceil(area * 0.12))
            and len(changed_columns) >= max(4, math.ceil((x1 - x0) * 0.5)))


def computer_use_surface(metadata: dict[str, Any], bundle_id: str, expected_foreground_app: str,
                         baseline_pixels: tuple[int, int], expected: dict[str, Any] | None = None,
                         expected_window_id: int | None = None) -> dict[str, Any]:
    if not isinstance(metadata, dict):
        raise VisualRouteError("visual_screenshot_metadata_unavailable")
    if (metadata.get("bundle_id") != bundle_id or metadata.get("background") is not True
            or metadata.get("mode") != "background_window"
            or metadata.get("coordinate_space") != "image_pixels_top_left"
            or metadata.get("full_resolution") is not True):
        raise VisualRouteError("visual_screenshot_scope_unverified")
    width, height = metadata.get("width"), metadata.get("height")
    if ((width, height) != baseline_pixels or isinstance(width, bool) or isinstance(height, bool)
            or not isinstance(width, int) or not isinstance(height, int)):
        raise VisualRouteError("visual_screenshot_not_full_size")
    pid, window_id = metadata.get("pid"), metadata.get("window_id")
    screenshot_id = metadata.get("screenshot_id")
    frame = metadata.get("window_frame")
    if (isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0
            or isinstance(window_id, bool) or not isinstance(window_id, int) or window_id <= 0
            or not isinstance(screenshot_id, str) or not screenshot_id
            or not isinstance(metadata.get("capture_method"), str)
            or not isinstance(frame, dict)):
        raise VisualRouteError("visual_screenshot_identity_unverified")
    for key in ("x", "y", "width", "height"):
        value = frame.get(key)
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
            raise VisualRouteError("visual_screenshot_identity_unverified")
    if frame["width"] <= 0 or frame["height"] <= 0:
        raise VisualRouteError("visual_screenshot_identity_unverified")
    if expected_window_id is not None and window_id != expected_window_id:
        raise VisualRouteError("visual_screenshot_window_id_mismatch")
    before = metadata.get("foreground_app_before")
    after = metadata.get("foreground_app_after")
    if (metadata.get("foreground_changed") is not False or not isinstance(before, str) or not before
            or before != expected_foreground_app or after != expected_foreground_app):
        raise VisualRouteError("visual_screenshot_foreground_unverified")
    surface = {
        "bundle_id": bundle_id, "pid": pid, "window_id": window_id,
        "width": width, "height": height, "window_frame": dict(frame),
        "presentation_frame": metadata.get("presentation_frame"),
        "capture_method": metadata["capture_method"],
        "screenshot_id": screenshot_id,
    }
    if expected is not None:
        for key in ("bundle_id", "pid", "window_id", "width", "height", "window_frame",
                    "presentation_frame", "capture_method"):
            if surface[key] != expected.get(key):
                raise VisualRouteError("visual_screenshot_surface_changed")
        if screenshot_id == expected.get("screenshot_id"):
            raise VisualRouteError("visual_screenshot_id_not_refreshed")
    return surface


def visual_input_event_was_posted(metadata: dict[str, Any] | None) -> bool:
    return isinstance(metadata, dict) and metadata.get("event_posted") is True and metadata.get("verified") is False


def run_visual_route(mcp: MCPClient, args: argparse.Namespace, app: dict[str, Any], bundle_id: str,
                     original_front_bundle_id: str, original_front_app_name: str,
                     original_cursor: tuple[float, float] | None,
                     result: dict[str, Any]) -> tuple[dict[str, Any], int, int]:
    screenshot_calls = 0
    click_method = getattr(args, "click_method", None)
    wait_after_ms = getattr(args, "wait_after_ms", None)
    diagnose_focus = getattr(args, "diagnose_focus", False)
    diagnose_wechat_ocr = getattr(args, "diagnose_wechat_ocr", False)
    input_started = False
    marker_attempted = False
    ocr_engine: LocalVisionOCR | None = None
    field: dict[str, Any] | None = None
    marker = ""
    cleanup_verified = False
    selected_window_id: int | None = None
    requested_window_id = getattr(args, "window_id", None)
    window_selection_status = (
        "pinned_id_full_frame" if requested_window_id is not None
        else "verified_unique_computer_use_window"
    )

    def finish(exit_status: int, *, diagnostic_only: bool = False) -> tuple[dict[str, Any], int, int]:
        final_status: dict[str, Any] | None = None
        focus_diagnostic = result.get("visual_evidence", {}).get("focus_diagnostic")
        capture_host_unverified = (diagnose_focus and isinstance(focus_diagnostic, dict)
                                   and focus_diagnostic.get("host_state_status") == "unverified")
        if capture_host_unverified:
            result["foreground_changed"] = None
            result["pointer_moved"] = None
        else:
            try:
                final_status = status_snapshot(mcp)
                result["foreground_changed"] = not foreground_identity_is_unchanged(
                    final_status, original_front_bundle_id)
                final_cursor = cursor_signature(final_status)
                result["pointer_moved"] = (original_cursor != final_cursor
                                           if original_cursor is not None and final_cursor is not None else None)
            except RuntimeError:
                result["foreground_changed"] = None
                result["pointer_moved"] = None
        result["input_counts"]["enter"] = 0
        result["input_counts"]["send"] = 0
        if exit_status == 0:
            if diagnostic_only:
                stable_host = (isinstance(final_status, dict)
                               and final_status.get("screen_locked") is False
                               and final_status.get("curtain_state") == "off")
                stable_pointer = (not (diagnose_focus or diagnose_wechat_ocr)
                                  or result.get("pointer_moved") is False)
                if (result.get("foreground_changed") is False and stable_host and stable_pointer):
                    result["overall"] = "diagnostic_only"
                    result["input_route"]["status"] = "diagnostic_only"
                else:
                    result["overall"] = "failed"
                    result["failure_reason"] = "diagnostic_host_state_unverified"
                    result["input_route"]["status"] = "not_run"
                    exit_status = 1
            elif result.get("foreground_changed") is False:
                result["overall"] = "passed"
                result["input_route"]["status"] = "completed"
            else:
                result["overall"] = "failed"
                result["failure_reason"] = "foreground_state_not_confirmed"
                exit_status = 1
        screenshot_status = result.get("statuses", {}).get("screenshot")
        if isinstance(screenshot_status, dict):
            screenshot_status["tool_call_count"] = screenshot_calls
        return result, exit_status, screenshot_calls

    def stop(reason: str, *, manual_cleanup: bool = False,
             failure_detail: dict[str, Any] | None = None) -> tuple[dict[str, Any], int, int]:
        result["failure_reason"] = reason
        if isinstance(failure_detail, dict):
            detail = visual_failure_detail(failure_detail.get("stage"), failure_detail.get("cause"))
            if detail is not None:
                result["failure_detail"] = detail
        result["overall"] = "failed" if input_started else "not_tested"
        result["input_route"]["status"] = "incomplete" if input_started else "not_run"
        if manual_cleanup or (marker_attempted and not cleanup_verified):
            result["manual_cleanup_required"] = True
            cleanup_status = result["statuses"].get("cleanup")
            if not isinstance(cleanup_status, dict) or cleanup_status.get("status") != "unverified":
                result["statuses"]["cleanup"] = point("unverified", reason="visual_marker_or_target_state_uncertain")
        return finish(1 if input_started else 2)

    def verify_host(timeout: float = 40) -> None:
        state = status_snapshot(mcp, timeout=timeout)
        if (not foreground_identity_is_unchanged(state, original_front_bundle_id)
                or state.get("screen_locked") is not False or state.get("curtain_state") != "off"):
            raise VisualRouteError("foreground_or_desktop_state_changed")
        if diagnose_focus or diagnose_wechat_ocr:
            current_cursor = cursor_signature(state)
            if original_cursor is None or current_cursor is None:
                raise VisualRouteError("visual_cursor_unverified")
            if current_cursor != original_cursor:
                raise VisualRouteError("visual_cursor_changed_during_diagnostic")

    def decode_frame(metadata: dict[str, Any], blocks: list[dict[str, Any]],
                     expected: dict[str, Any] | None = None, *,
                     allow_zero_candidate: bool = False,
                     record_capture: bool = False,
                     defer_diagnostic: bool = False
                     ) -> tuple[dict[str, Any], list[dict[str, Any]]]:
        surface = computer_use_surface(metadata, bundle_id, original_front_app_name, args.baseline_pixels,
                                       expected, selected_window_id)
        image_data = image_bytes_from_blocks(blocks)
        if record_capture:
            record_frame(surface)
        assert ocr_engine is not None
        if diagnose_wechat_ocr:
            if defer_diagnostic:
                return surface, []
            diagnostic = ocr_engine.diagnose_wechat_search(
                image_data, (surface["width"], surface["height"]))
            verify_host()
            result["visual_evidence"]["wechat_search_ocr_diagnostic"] = diagnostic
            return surface, []
        image_width, image_height, observations = ocr_engine.recognize(image_data)
        if (image_width, image_height) != (surface["width"], surface["height"]):
            raise VisualRouteError("visual_ocr_image_dimensions_mismatch")
        for observation in observations:
            if visual_observation_bounds(observation) is None:
                raise VisualRouteError("visual_ocr_observation_invalid")
        observations = observations_with_wechat_search_fallback(
            observations, app["labels"], app["name"], image_data, ocr_engine,
            (surface["width"], surface["height"]),
            allow_zero_candidate=allow_zero_candidate)
        verify_host()
        return surface, observations

    def call_computer_use(action: str, screenshot_id: str | None = None, *,
                          call_timeout: float = 60, request_deadline: float | None = None,
                          **parameters: Any):
        nonlocal screenshot_calls
        status_timeout = call_timeout
        if request_deadline is not None:
            remaining = request_deadline - time.monotonic()
            remaining -= FOCUS_BLINK_HOST_CHECK_RESERVE_SECONDS
            if remaining <= 0:
                raise VisualRouteError("focus_diagnostic_observation_window_expired")
            status_timeout = min(status_timeout, remaining)
        try:
            verify_host(timeout=status_timeout)
        except VisualRouteError:
            raise
        except RuntimeError:
            if request_deadline is not None and time.monotonic() >= request_deadline:
                raise VisualRouteError("focus_diagnostic_observation_window_expired") from None
            raise VisualRouteError("focus_diagnostic_host_state_unverified") from None
        if request_deadline is not None:
            remaining = (request_deadline - time.monotonic()
                         - FOCUS_BLINK_HOST_CHECK_RESERVE_SECONDS)
            if remaining <= 0:
                raise VisualRouteError("focus_diagnostic_observation_window_expired")
            call_timeout = min(call_timeout, remaining)
        arguments: dict[str, Any] = {
            "app": bundle_id, "action": action, "background": True, "full_resolution": True,
        }
        if screenshot_id is not None:
            arguments["screenshot_id"] = screenshot_id
        if selected_window_id is not None:
            arguments["window_id"] = selected_window_id
        arguments.update(parameters)
        value, error, blocks = mcp.call("mac_computer_use", arguments, timeout=call_timeout)
        screenshot_calls += 1
        return value, error, blocks

    def record_frame(surface: dict[str, Any]) -> None:
        result["capture"] = {
            "capture_method": safe_capture_method(surface["capture_method"]),
            "background": True,
            "full_resolution_requested": True,
            "pixel_size": {"width": surface["width"], "height": surface["height"]},
            "quality": "full_sized", "window_id_present": True,
            "coordinate_space": "image_pixels_top_left",
        }
        result["window_state"]["target_window_status"] = window_selection_status
        result["window_state"]["target_window_verified"] = (
            window_selection_status == "verified_unique_computer_use_window")
        result["window_state"]["target_window_id"] = surface["window_id"]
        result["window_state"]["capture_quality"] = "full_sized"
        result["visual_evidence"] = {
            "ocr": "local_apple_vision",
            "click_method": "not_used" if diagnose_wechat_ocr else click_method or "computer_use_default",
        }
        if wait_after_ms is not None and not diagnose_wechat_ocr:
            result["visual_evidence"]["click_wait_after_ms"] = wait_after_ms
        result["statuses"]["screenshot"] = point("captured", count=screenshot_calls)

    def observe_focus_blink(clicked_surface: dict[str, Any],
                            focus_field: dict[str, Any],
                            focus_point: tuple[float, float]) -> str | None:
        started_at = time.monotonic()
        deadline = started_at + FOCUS_BLINK_OBSERVATION_WINDOW_MS / 1000
        current_surface = clicked_surface
        observations: list[bool | None] = []
        frame_classes: list[str] = []
        stop_reason: str | None = None
        keyboard_ready_state = "not_observed"
        host_state_status = "not_checked"

        def bounded_host_recheck_after_incomplete_capture() -> None:
            try:
                verify_host(timeout=FOCUS_BLINK_HOST_CHECK_RESERVE_SECONDS)
            except Exception:
                pass

        for sample_index in range(FOCUS_BLINK_MAX_CAPTURE_COUNT):
            sample_due = started_at + (sample_index + 1) * FOCUS_BLINK_SAMPLE_INTERVAL_MS / 1000
            now = time.monotonic()
            if now >= deadline:
                stop_reason = "focus_diagnostic_observation_window_expired"
                break
            if sample_due > now:
                time.sleep(min(sample_due - now, deadline - now))
            now = time.monotonic()
            if now >= deadline:
                stop_reason = "focus_diagnostic_observation_window_expired"
                break
            remaining = deadline - now
            try:
                capture_metadata, capture_error, capture_blocks = call_computer_use(
                    "screenshot", call_timeout=min(FOCUS_BLINK_CAPTURE_TIMEOUT_SECONDS, remaining),
                    request_deadline=deadline,
                    pid=clicked_surface["pid"], window_id=clicked_surface["window_id"])
            except VisualRouteError as error:
                if str(error) != "focus_diagnostic_observation_window_expired":
                    host_state_status = "unverified"
                stop_reason = str(error)
                break
            except Exception:
                host_state_status = "unverified"
                bounded_host_recheck_after_incomplete_capture()
                stop_reason = "focus_diagnostic_capture_failed"
                break
            if capture_error or not capture_metadata:
                host_state_status = "unverified"
                bounded_host_recheck_after_incomplete_capture()
                stop_reason = ("focus_diagnostic_capture_timeout"
                               if capture_error == "mcp_timeout"
                               else "focus_diagnostic_capture_failed")
                break
            try:
                post_capture_budget = deadline - time.monotonic()
                post_capture_timeout = min(
                    FOCUS_BLINK_HOST_CHECK_RESERVE_SECONDS,
                    max(0.01, post_capture_budget))
                verify_host(timeout=post_capture_timeout)
            except VisualRouteError as error:
                host_state_status = "unverified"
                stop_reason = str(error)
                break
            except RuntimeError:
                host_state_status = "unverified"
                stop_reason = ("focus_diagnostic_observation_window_expired"
                               if time.monotonic() >= deadline
                               else "focus_diagnostic_host_state_unverified")
                break
            except Exception:
                host_state_status = "unverified"
                stop_reason = "focus_diagnostic_host_state_unverified"
                break
            host_state_status = "verified"
            try:
                keyboard_ready_state = (
                    "false" if isinstance(capture_metadata, dict)
                    and capture_metadata.get("keyboard_ready") is False
                    else "true" if isinstance(capture_metadata, dict)
                    and capture_metadata.get("keyboard_ready") is True
                    else "unavailable")
                next_surface = computer_use_surface(
                    capture_metadata, bundle_id, original_front_app_name,
                    args.baseline_pixels, current_surface, clicked_surface["window_id"])
                if capture_metadata.get("keyboard_ready") is not False:
                    raise VisualRouteError("focus_diagnostic_keyboard_authorization_not_invalidated")
                if time.monotonic() > deadline:
                    stop_reason = "focus_diagnostic_observation_window_expired"
                    break
                image_data = image_bytes_from_blocks(capture_blocks)
                crop_timeout = min(FOCUS_BLINK_CROP_TIMEOUT_SECONDS,
                                   deadline - time.monotonic())
                if crop_timeout < FOCUS_BLINK_MIN_CROP_TIMEOUT_SECONDS:
                    stop_reason = "focus_diagnostic_observation_window_expired"
                    break
                pixels = ocr_engine.grayscale_crop(
                    image_data, focus_field["region"], next_surface, timeout=crop_timeout)
                if time.monotonic() > deadline:
                    stop_reason = "focus_diagnostic_observation_window_expired"
                    break
                candidate_visible = visual_focus_caret_candidate_visible(
                    pixels, focus_field, next_surface, focus_point)
                observations.append(candidate_visible)
                frame_classes.append(
                    "caret_like_pixels_observed" if candidate_visible is True
                    else "not_observed" if candidate_visible is False
                    else "unavailable")
                current_surface = next_surface
            except VisualRouteError as error:
                if str(error) == "local_visual_crop_timeout":
                    host_state_status = "unverified"
                    bounded_host_recheck_after_incomplete_capture()
                    stop_reason = "focus_diagnostic_pixel_crop_timeout"
                elif str(error) == "local_visual_crop_failed":
                    stop_reason = "focus_diagnostic_pixel_crop_failed"
                else:
                    stop_reason = str(error)
                break
            except Exception:
                stop_reason = "focus_diagnostic_capture_failed"
                break

        complete = (stop_reason is None
                    and len(observations) == FOCUS_BLINK_MAX_CAPTURE_COUNT)
        diagnostic: dict[str, Any] = {
            "status": "completed" if complete else "stopped",
            "sample_limit": FOCUS_BLINK_MAX_CAPTURE_COUNT,
            "sample_interval_ms": FOCUS_BLINK_SAMPLE_INTERVAL_MS,
            "observation_window_limit_ms": FOCUS_BLINK_OBSERVATION_WINDOW_MS,
            "sample_count": len(observations),
            "frames": frame_classes,
            "pixel_pattern": visual_focus_blink_summary(observations, complete=complete),
            "focus_proven": False,
            "host_state_status": host_state_status,
            "click_screenshot_token_reused_for_input": False,
            "keyboard_ready_after_capture": keyboard_ready_state,
        }
        if stop_reason is not None:
            diagnostic["stop_reason"] = stop_reason
        result["visual_evidence"]["focus_diagnostic"] = diagnostic
        return stop_reason

    def read_followup(action: str, current_surface: dict[str, Any], **parameters: Any):
        value, error, blocks = call_computer_use(
            action, current_surface["screenshot_id"], **parameters)
        if error or not value:
            return None, error or "visual_input_result_unavailable", None, None, None
        try:
            next_surface, next_observations = decode_frame(value, blocks, current_surface)
            image_data = image_bytes_from_blocks(blocks)
        except VisualRouteError as error:
            return None, str(error), None, None, None
        if not visual_input_event_was_posted(value):
            return value, "visual_input_event_not_confirmed_posted", next_surface, next_observations, image_data
        return value, None, next_surface, next_observations, image_data

    try:
        verify_host()
        ocr_engine = LocalVisionOCR()
        capture_metadata, capture_error, capture_blocks = call_computer_use("screenshot")
        if capture_error or not capture_metadata:
            candidates, candidates_complete = observed_window_candidates(
                getattr(mcp, "last_error_details", None))
            if capture_error == "APP_AMBIGUOUS" and candidates:
                result["window_state"]["window_candidates"] = (
                    [{"window_id": item["window_id"]} for item in candidates]
                    if diagnose_wechat_ocr else candidates)
                result["window_state"]["window_candidates_complete"] = candidates_complete
                result["window_state"]["target_window_status"] = "ambiguous"
                if requested_window_id is None:
                    reason = "window_id_required"
                    result["failure_reason"] = reason
                    result["overall"] = "not_tested"
                    result["input_route"]["status"] = "not_run"
                    result["statuses"]["screenshot"] = point("ambiguous", reason=reason, count=screenshot_calls)
                    return stop(reason)
                if not any(item["window_id"] == requested_window_id for item in candidates):
                    reason = ("window_id_not_in_complete_candidate_list" if not candidates_complete
                              else "window_id_not_in_observed_candidates")
                    result["failure_reason"] = reason
                    result["overall"] = "not_tested"
                    result["input_route"]["status"] = "not_run"
                    result["statuses"]["screenshot"] = point("ambiguous", reason=reason, count=screenshot_calls)
                    return stop(reason)
                selected_window_id = requested_window_id
                capture_metadata, capture_error, capture_blocks = call_computer_use("screenshot")
            if capture_error or not capture_metadata:
                reason = capture_error or "computer_use_capture_failed"
                result["statuses"]["screenshot"] = point("unavailable", reason=reason, count=screenshot_calls)
                return stop(reason)

        if capture_error or not capture_metadata:
            reason = capture_error or "computer_use_capture_failed"
            result["statuses"]["screenshot"] = point("unavailable", reason=reason, count=screenshot_calls)
            return stop(reason)
        if selected_window_id is None and requested_window_id is not None:
            observed_surface = computer_use_surface(
                capture_metadata, bundle_id, original_front_app_name, args.baseline_pixels)
            if observed_surface["window_id"] != requested_window_id:
                result["window_state"]["observed_window_id"] = observed_surface["window_id"]
                result["window_state"]["target_window_status"] = "requested_id_not_observed"
                result["statuses"]["screenshot"] = point(
                    "captured", reason="window_id_not_in_observed_screenshot", count=screenshot_calls)
                return stop("window_id_not_in_observed_screenshot")
        surface, observations = decode_frame(
            capture_metadata, capture_blocks, allow_zero_candidate=True, record_capture=True,
            defer_diagnostic=(diagnose_wechat_ocr and requested_window_id is not None
                              and selected_window_id is None))
        if selected_window_id is None:
            if requested_window_id is not None:
                selected_window_id = requested_window_id
                pinned_metadata, pinned_error, pinned_blocks = call_computer_use("screenshot")
                if pinned_error or not pinned_metadata:
                    reason = pinned_error or "computer_use_capture_failed"
                    result["statuses"]["screenshot"] = point("unavailable", reason=reason, count=screenshot_calls)
                    return stop(reason)
                pinned_surface, observations = decode_frame(
                    pinned_metadata, pinned_blocks, surface, allow_zero_candidate=True,
                    record_capture=True)
                surface = pinned_surface
                capture_metadata, capture_blocks = pinned_metadata, pinned_blocks
        if selected_window_id is None:
            selected_window_id = surface["window_id"]
        if surface["window_id"] != selected_window_id:
            raise VisualRouteError("visual_screenshot_window_id_mismatch")
        initial_image = image_bytes_from_blocks(capture_blocks)
        if diagnose_wechat_ocr:
            result["search_field"] = {
                "status": "not_tested", "reason": "read_only_ocr_diagnostic_only",
                "ax_field_lookup_used": False,
            }
            for name in ("click", "type", "readback", "cleanup"):
                result["statuses"][name] = point("not_tested", reason="read_only_ocr_diagnostic_only")
            if "wechat_search_ocr_diagnostic" not in result.get("visual_evidence", {}):
                raise VisualRouteError("wechat_search_diagnostic_not_completed")
            return finish(0, diagnostic_only=True)

        try:
            field = visual_field_region(observations, app["labels"])
        except VisualRouteError as error:
            result["search_field"] = {"status": "not_tested", "reason": str(error), "ax_field_lookup_used": False}
            result["statuses"]["click"] = point("not_tested", reason=str(error))
            result["statuses"]["type"] = point("not_tested", reason=str(error))
            result["statuses"]["readback"] = point("not_tested", reason=str(error))
            detail = (error.failure_detail
                      or primary_wechat_failure_detail(str(error), app["name"]))
            return stop(str(error), failure_detail=detail)
        result["visual_evidence"]["region_confidence_available"] = True
        result["visual_evidence"]["field_region_method"] = "unique_search_placeholder_anchor_band"
        if not visual_field_is_empty(observations, field):
            reason = "visual_search_field_not_proven_empty"
            result["search_field"] = {"status": "not_tested", "reason": reason, "ax_field_lookup_used": False}
            result["statuses"]["click"] = point("not_tested", reason=reason)
            result["statuses"]["type"] = point("not_tested", reason=reason)
            result["statuses"]["readback"] = point("not_tested", reason=reason)
            detail = (visual_failure_detail("visual_field_empty_check", "field_empty_unproven")
                      if app["name"] == "WeChat" else None)
            return stop(reason, failure_detail=detail)
        result["search_field"] = {
            "status": "verified_unique_visual_label", "ax_field_lookup_used": False,
            "empty_before_input": True, "empty_state_source": "positive_visual_placeholder_ocr",
        }
        if not diagnose_focus:
            result["search_field"]["label_confidence"] = round(float(field["anchor"]["confidence"]), 3)
            result["search_field"]["label_recognition_method"] = (
                "wechat_english_roi_geometry_agreement"
                if field["anchor"].get("_fallback_verified") is True else "primary_full_frame")
        before_focus_pixels = (None if diagnose_focus else
                               ocr_engine.grayscale_crop(initial_image, field["region"], surface))

        click_x, click_y, initial_focus_point = visual_focus_click_point(field["anchor"], field, surface)
        verify_host()
        input_started = True
        result["input_route"]["status"] = "started"
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["click"] += 1
        click_parameters: dict[str, Any] = {"x": click_x, "y": click_y}
        if click_method is not None:
            click_parameters["method"] = click_method
        if wait_after_ms is not None:
            click_parameters["wait_after_ms"] = wait_after_ms
        click_result, click_error, click_blocks = call_computer_use(
            "click", surface["screenshot_id"], **click_parameters)
        if click_error or not click_result:
            result["statuses"]["click"] = point("unverified", reason="visual_click_outcome_unknown", count=1)
            result["statuses"]["type"] = point("not_tested", reason="visual_click_not_confirmed")
            result["statuses"]["readback"] = point("not_tested", reason="visual_click_not_confirmed")
            return stop("visual_click_outcome_unknown")
        if diagnose_focus:
            clicked_surface = computer_use_surface(
                click_result, bundle_id, original_front_app_name, args.baseline_pixels,
                surface, selected_window_id)
            clicked_image = image_bytes_from_blocks(click_blocks)
            verify_host()
        else:
            clicked_surface, clicked_observations = decode_frame(click_result, click_blocks, surface)
            clicked_image = image_bytes_from_blocks(click_blocks)
            clicked_focus_pixels = ocr_engine.grayscale_crop(
                clicked_image, field["region"], clicked_surface)
        if diagnose_focus:
            click_posted = visual_input_event_was_posted(click_result)
            result["statuses"]["click"] = point(
                "diagnostic_only" if click_posted else "unverified",
                reason="focus_diagnostic_stopped_before_type" if click_posted
                else "focus_diagnostic_click_not_confirmed",
                count=1)
            result["statuses"]["type"] = point("not_tested", reason="focus_diagnostic_only")
            result["statuses"]["readback"] = point("not_tested", reason="focus_diagnostic_only")
            result["statuses"]["cleanup"] = point("not_tested", reason="focus_diagnostic_only")
            if not click_posted:
                result["visual_evidence"]["focus_diagnostic"] = {
                    "status": "stopped", "sample_limit": FOCUS_BLINK_MAX_CAPTURE_COUNT,
                    "sample_interval_ms": FOCUS_BLINK_SAMPLE_INTERVAL_MS,
                    "observation_window_limit_ms": FOCUS_BLINK_OBSERVATION_WINDOW_MS,
                    "sample_count": 0, "frames": [],
                    "pixel_pattern": "incomplete_observation", "focus_proven": False,
                    "host_state_status": "not_checked",
                    "click_screenshot_token_reused_for_input": False,
                    "keyboard_ready_after_capture": "not_observed",
                    "stop_reason": "focus_diagnostic_click_not_confirmed",
                }
                return stop("focus_diagnostic_click_not_confirmed")
            diagnostic_stop_reason = observe_focus_blink(
                clicked_surface, field, initial_focus_point)
            if diagnostic_stop_reason is not None:
                return stop(diagnostic_stop_reason)
            return finish(0, diagnostic_only=True)
        if not visual_input_event_was_posted(click_result) or not visual_field_is_empty(clicked_observations, field):
            result["statuses"]["click"] = point("unverified", reason="visual_click_or_empty_state_not_confirmed", count=1)
            result["statuses"]["type"] = point("not_tested", reason="visual_click_or_empty_state_not_confirmed")
            return stop("visual_click_or_empty_state_not_confirmed")
        caret_candidate = visual_focus_caret_pixel_delta_candidate(
            before_focus_pixels, clicked_focus_pixels, field, clicked_surface, initial_focus_point)
        focus_proof_status = classify_visual_focus_evidence(caret_candidate)
        result["visual_evidence"]["caret_pixel_delta_candidate"] = caret_candidate
        result["visual_evidence"]["focus_proven"] = focus_proof_status == "verified"
        result["visual_evidence"]["focus_proof_status"] = focus_proof_status
        reason = ("visual_focus_not_proven_by_caret_pixels" if caret_candidate
                  else "visual_focus_caret_not_observed_in_search_region")
        if focus_proof_status != "verified":
            result["statuses"]["click"] = point("unverified", reason=reason, count=1)
            result["statuses"]["type"] = point("not_tested", reason=reason)
            # A single caret-shaped pixel difference can also come from blinking in an
            # unfocused control. No independent pure-visual focus proof is implemented.
            return stop(reason)

        marker_alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
        marker = "M" + "".join(secrets.choice(marker_alphabet) for _ in range(6))
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["type"] += 1
        marker_attempted = True
        verify_host()
        typed_result, type_error, typed_blocks = mcp.call("mac_computer_use", {
            "app": bundle_id, "action": "type", "screenshot_id": clicked_surface["screenshot_id"],
            "window_id": selected_window_id, "text": marker,
            "background": True, "full_resolution": True,
        }, timeout=60)
        screenshot_calls += 1
        if type_error or not typed_result:
            result["statuses"]["type"] = point("unverified", reason="visual_type_outcome_unknown", count=1)
            result["statuses"]["readback"] = point("not_confirmed", reason="visual_type_outcome_unknown")
            result["manual_cleanup_required"] = True
            return stop("visual_type_outcome_unknown", manual_cleanup=True)
        typed_surface, typed_observations = decode_frame(typed_result, typed_blocks, clicked_surface)
        if (not visual_input_event_was_posted(typed_result)
                or not visual_field_matches_text(typed_observations, field, marker)):
            result["statuses"]["type"] = point("unverified", reason="visual_marker_not_verified_in_target_region", count=1)
            result["statuses"]["readback"] = point("not_confirmed", reason="visual_marker_not_verified_in_target_region")
            result["manual_cleanup_required"] = True
            return stop("visual_marker_not_verified_in_target_region", manual_cleanup=True)
        result["statuses"]["type"] = point("verified", count=1)
        result["statuses"]["readback"] = point("verified", reason="unique_marker_in_visual_search_region", count=1)
        result["visual_evidence"]["marker_verified_in_target_region"] = True
        typed_image = image_bytes_from_blocks(typed_blocks)
        typed_focus_pixels = ocr_engine.grayscale_crop(typed_image, field["region"], typed_surface)

        # Select only after the exact run marker is visible in the verified search-field region.
        marker_observation = next(
            item for item in typed_observations
            if normalize_visual_text(item["text"]) == normalize_visual_text(marker))
        cleanup_x, cleanup_y, cleanup_focus_point = visual_focus_click_point(
            marker_observation, field, typed_surface, inside_text=True)
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["click"] += 1
        cleanup_click_parameters: dict[str, Any] = {"x": cleanup_x, "y": cleanup_y}
        if click_method is not None:
            cleanup_click_parameters["method"] = click_method
        if wait_after_ms is not None:
            cleanup_click_parameters["wait_after_ms"] = wait_after_ms
        select_result, select_error, select_surface, select_observations, select_image = read_followup(
            "click", typed_surface, **cleanup_click_parameters)
        if select_error or not select_result:
            result["statuses"]["cleanup"] = point("unverified", reason="visual_cleanup_focus_not_confirmed", count=1)
            return stop("visual_cleanup_focus_not_confirmed", manual_cleanup=True)
        if not visual_field_matches_text(select_observations, field, marker):
            result["statuses"]["cleanup"] = point("unverified", reason="visual_marker_not_confirmed_after_cleanup_click", count=1)
            return stop("visual_marker_not_confirmed_after_cleanup_click", manual_cleanup=True)
        select_focus_pixels = ocr_engine.grayscale_crop(select_image, field["region"], select_surface)
        cleanup_caret_candidate = visual_focus_caret_pixel_delta_candidate(
            typed_focus_pixels, select_focus_pixels, field, select_surface, cleanup_focus_point)
        cleanup_focus_proof_status = classify_visual_focus_evidence(cleanup_caret_candidate)
        result["visual_evidence"]["cleanup_focus_proven"] = cleanup_focus_proof_status == "verified"
        result["visual_evidence"]["cleanup_focus_proof_status"] = cleanup_focus_proof_status
        if cleanup_focus_proof_status != "verified":
            reason = ("visual_cleanup_focus_not_proven_by_caret_pixels" if cleanup_caret_candidate
                      else "visual_cleanup_focus_not_observed")
            result["statuses"]["cleanup"] = point("unverified", reason=reason, count=1)
            return stop(reason, manual_cleanup=True)

        select_all_result, select_all_error, select_all_surface, select_all_observations, select_all_image = read_followup(
            "key", select_surface, key="a", modifiers=["cmd"])
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["key"] += 1
        result["input_counts"]["select_all"] += 1
        if (select_all_error or not select_all_result
                or not visual_field_matches_text(select_all_observations, field, marker)):
            result["statuses"]["cleanup"] = point("unverified", reason="visual_marker_not_confirmed_after_select_all", count=1)
            return stop("visual_marker_not_confirmed_after_select_all", manual_cleanup=True)
        select_all_pixels = ocr_engine.grayscale_crop(select_all_image, field["region"], select_all_surface)
        marker_after_select_all = next(
            item for item in select_all_observations
            if normalize_visual_text(item["text"]) == normalize_visual_text(marker))
        if not visual_selection_visible(select_focus_pixels, select_all_pixels, field,
                                        select_surface, marker_after_select_all):
            result["statuses"]["cleanup"] = point("unverified", reason="marker_selection_not_visually_confirmed", count=1)
            return stop("marker_selection_not_visually_confirmed", manual_cleanup=True)
        result["visual_evidence"]["marker_selection_verified_before_backspace"] = True

        cleared_result, cleared_error, cleared_surface, cleared_observations, _cleared_image = read_followup(
            "key", select_all_surface, key="backspace")
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["key"] += 1
        result["input_counts"]["backspace"] += 1
        if cleared_error or not cleared_result or not visual_field_is_empty(cleared_observations, field):
            result["statuses"]["cleanup"] = point("unverified", reason="original_empty_state_not_visually_restored", count=1)
            return stop("original_empty_state_not_visually_restored", manual_cleanup=True)
        cleanup_verified = True
        result["statuses"]["cleanup"] = point("verified", reason="empty_search_region_restored_from_pixels", count=1)
        result["statuses"]["readback"]["original_query_restored"] = True
        result["visual_evidence"]["empty_after_cleanup"] = True
        result["input_route"]["status"] = "completed"
        result["overall"] = "passed"
        return finish(0)
    except VisualRouteError as error:
        reason = str(error)
        result["failure_reason"] = reason
        if error.failure_detail is not None:
            result["failure_detail"] = error.failure_detail
        result["overall"] = "failed" if input_started else "not_tested"
        result["input_route"]["status"] = "incomplete" if input_started else "not_run"
        if marker_attempted and not cleanup_verified:
            result["manual_cleanup_required"] = True
            cleanup_status = result["statuses"].get("cleanup")
            if not isinstance(cleanup_status, dict) or cleanup_status.get("status") != "unverified":
                result["statuses"]["cleanup"] = point("unverified", reason="visual_marker_or_target_state_uncertain")
        if input_started:
            result["statuses"]["type"] = result["statuses"].get(
                "type", point("not_tested", reason=reason))
        exit_status = 1 if input_started else 2
    except Exception:
        reason = "visual_route_internal_error"
        result["failure_reason"] = reason
        result["overall"] = "failed" if input_started else "not_tested"
        result["input_route"]["status"] = "incomplete" if input_started else "not_run"
        if marker_attempted and not cleanup_verified:
            result["manual_cleanup_required"] = True
            cleanup_status = result["statuses"].get("cleanup")
            if not isinstance(cleanup_status, dict) or cleanup_status.get("status") != "unverified":
                result["statuses"]["cleanup"] = point("unverified", reason="visual_marker_or_target_state_uncertain")
        exit_status = 1 if input_started else 2
    finally:
        if ocr_engine is not None:
            ocr_engine.close()
    return finish(exit_status)


def run_visual_ax_route(mcp: MCPClient, args: argparse.Namespace, app: dict[str, Any], bundle_id: str,
                        original_front_bundle_id: str, original_front_app_name: str,
                        original_cursor: tuple[float, float] | None,
                        result: dict[str, Any]) -> tuple[dict[str, Any], int, int]:
    screenshot_calls = 0
    input_started = False
    marker_may_exist = False
    cleanup_verified = False
    ocr_engine: LocalVisionOCR | None = None

    def finish(exit_status: int) -> tuple[dict[str, Any], int, int]:
        try:
            final_status = status_snapshot(mcp)
            result["foreground_changed"] = not foreground_identity_is_unchanged(
                final_status, original_front_bundle_id)
            final_cursor = cursor_signature(final_status)
            result["pointer_moved"] = (original_cursor != final_cursor
                                       if original_cursor is not None and final_cursor is not None else None)
        except RuntimeError:
            result["foreground_changed"] = None
            result["pointer_moved"] = None
        result["input_counts"]["enter"] = 0
        result["input_counts"]["send"] = 0
        if exit_status == 0:
            if (result.get("foreground_changed") is False and cleanup_verified
                    and result["statuses"]["type"].get("status") == "verified"):
                result["overall"] = "passed"
                result["input_route"]["status"] = "completed"
            else:
                result["overall"] = "failed"
                result["failure_reason"] = "visual_ax_verification_incomplete"
                exit_status = 1
        screenshot_status = result.get("statuses", {}).get("screenshot")
        if isinstance(screenshot_status, dict):
            screenshot_status["tool_call_count"] = screenshot_calls
        return result, exit_status, screenshot_calls

    def stop(reason: str, *, manual_cleanup: bool = False) -> tuple[dict[str, Any], int, int]:
        result["failure_reason"] = reason
        result["overall"] = "failed" if input_started else "not_tested"
        result["input_route"]["status"] = "incomplete" if input_started else "not_run"
        if manual_cleanup or marker_may_exist:
            result["manual_cleanup_required"] = True
            result["statuses"]["cleanup"] = point("unverified", reason="marker_state_not_proven")
        return finish(1 if input_started else 2)

    def verify_host() -> None:
        state = status_snapshot(mcp)
        if (not foreground_identity_is_unchanged(state, original_front_bundle_id)
                or state.get("screen_locked") is not False or state.get("curtain_state") != "off"):
            raise VisualRouteError("foreground_or_desktop_state_changed")

    def capture_frame(expected: dict[str, Any] | None = None):
        nonlocal screenshot_calls
        verify_host()
        metadata, error, blocks = mcp.call("mac_screenshot", {
            "app": bundle_id, "background": True, "window": window_ref,
            "full_resolution": True,
        }, timeout=60)
        screenshot_calls += 1
        if error or not metadata:
            raise VisualRouteError("visual_screenshot_unavailable")
        surface = legacy_visual_surface(metadata, window_ref, original_front_app_name,
                                        args.baseline_pixels, expected)
        image_data = image_bytes_from_blocks(blocks)
        assert ocr_engine is not None
        image_width, image_height, observations = ocr_engine.recognize(image_data)
        if (image_width, image_height) != (surface["width"], surface["height"]):
            raise VisualRouteError("visual_ocr_image_dimensions_mismatch")
        if any(visual_observation_bounds(item) is None for item in observations):
            raise VisualRouteError("visual_ocr_observation_invalid")
        verify_host()
        return metadata, surface, image_data, observations

    def record_capture(metadata: dict[str, Any], surface: dict[str, Any]) -> None:
        result["capture"] = describe_capture(metadata, args.baseline_pixels, window_ref)
        result["capture"]["quality"] = "full_sized"
        result["window_state"]["main_window_verified"] = True
        result["window_state"]["main_window_status"] = "verified"
        result["window_state"]["target_window_status"] = "verified_unique_main_window"
        result["window_state"]["target_window_verified"] = True
        result["window_state"]["target_window_id"] = surface["window_id"]
        result["window_state"]["capture_quality"] = "full_sized"
        result["statuses"]["screenshot"] = point("captured", count=screenshot_calls)

    window_ref: str
    try:
        verify_host()
        windows, window_error, _ = mcp.call("mac_window", {"action": "list", "app": bundle_id})
        if window_error or not windows:
            return stop("main_window_list_unavailable")
        main_window, window_status = select_main_window(windows, bundle_id)
        if window_status != "verified" or main_window is None:
            result["window_state"]["main_window_status"] = window_status
            return stop(f"main_window_{window_status}")
        window_ref = main_window["ref"]
        ocr_engine = LocalVisionOCR()

        metadata, surface, _image_data, observations = capture_frame()
        record_capture(metadata, surface)
        try:
            visual_field = visual_field_region(observations, app["labels"])
        except VisualRouteError as error:
            result["search_field"] = {
                "status": "not_tested", "reason": str(error), "ax_field_lookup_used": False,
            }
            return stop(str(error))

        field_result = resolve_search_field(mcp, bundle_id, window_ref, app["labels"], app["role"])
        result["search_field"] = {
            "status": field_result["status"], "role": field_result.get("role"),
            "label_verified": field_result.get("label_verified", False),
            "search_complete": field_result.get("search_complete", False),
            "stopped_by": field_result.get("stopped_by"),
            "observed_match_count": field_result.get("candidate_count", 0),
            "targeted_read_verified": field_result.get("targeted_read_verified", False),
            "visual_label_visible": True, "ax_field_lookup_used": True,
        }
        if field_result.get("status") != "verified":
            return stop("visual_ax_search_field_identity_unverified")
        original_field = field_result["field"]
        original_value = original_field["value"]
        field_label = field_result["label"]
        if original_value != "":
            result["search_field"]["empty_before_input"] = False
            result["statuses"]["readback"] = point("not_tested", reason="search_field_not_empty")
            return stop("visual_ax_search_field_not_empty")
        result["search_field"]["status"] = "verified_unique_visual_label_ax_empty"
        result["search_field"]["empty_before_input"] = True
        result["search_field"]["empty_state_source"] = "targeted_ax_readback"
        result["search_field"]["label_confidence"] = round(float(visual_field["anchor"]["confidence"]), 3)
        result["statuses"]["readback"] = point("verified", reason="unique_ax_field_value_empty", count=1)
        result["visual_evidence"] = {
            "ocr": "local_apple_vision", "region_confidence_available": True,
            "field_region_method": "unique_search_label_header_band",
            "empty_state_source": "targeted_ax_readback",
            "focus_source": "ax_focused_element_in_verified_main_window",
            "marker_readback_source": "targeted_ax_readback",
            "cleanup_source": "mac_ax_action_plus_targeted_ax_readback",
        }

        click_x, click_y, _ = visual_focus_click_point(
            visual_field["anchor"], visual_field, surface, inside_text=True)
        verify_host()
        input_started = True
        result["input_route"]["status"] = "started"
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["click"] += 1
        click_result, click_error, _ = mcp.call("mac_mouse", {
            "app": bundle_id, "action": "click", "x": click_x, "y": click_y,
            "background": True, "screenshot_id": surface["screenshot_id"],
            "method": "sky_click",
        }, timeout=60)
        if (click_error or not click_result or click_result.get("method") != "sky_click"
                or click_result.get("event_posted") is not True
                or click_result.get("foreground_changed") is not False
                or click_result.get("foreground_app_before") != original_front_app_name
                or click_result.get("foreground_app_after") != original_front_app_name):
            result["statuses"]["click"] = point("unverified", reason="sky_click_post_or_foreground_unverified", count=1)
            return stop("visual_sky_click_unverified")

        result["statuses"]["click"] = point("unverified", reason="sky_click_posted_focus_not_yet_confirmed", count=1)
        next_metadata, next_surface, _next_image, _next_observations = capture_frame(surface)
        record_capture(next_metadata, next_surface)
        focused_field = focused_search_field(
            mcp, bundle_id, window_ref, field_label, app["role"], original_value)
        current_field_ref = focused_field["ref"]
        result["statuses"]["click"] = point("verified", reason="sky_click_target_confirmed_by_focused_ax_field", count=1)
        result["visual_evidence"]["focus_verified_by"] = "focused_ax_role_label_and_readback"

        marker_alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
        marker = "M" + "".join(secrets.choice(marker_alphabet) for _ in range(6))
        verify_host()
        focused_before_type = focused_search_field(
            mcp, bundle_id, window_ref, field_label, app["role"], original_value)
        current_field_ref = focused_before_type["ref"]
        marker_may_exist = True
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["type"] += 1
        typed_result, type_error, _ = mcp.call("mac_type_text", {
            "app": bundle_id, "background": True,
            "screenshot_id": next_surface["screenshot_id"], "text": marker,
        }, timeout=60)
        result["input_route"]["type_key_method"] = (
            typed_result.get("key_method") if isinstance(typed_result, dict)
            and typed_result.get("key_method") in {"auto", "sky_key", "windowed"} else "unknown")
        field_after_type = resolve_search_field(mcp, bundle_id, window_ref, app["labels"], app["role"])
        if field_after_type.get("status") != "verified":
            result["statuses"]["type"] = point("unverified", reason="independent_ax_marker_readback_unavailable", count=1)
            result["statuses"]["readback"] = point("unverified", reason="independent_ax_marker_readback_unavailable", count=1)
            return stop("visual_ax_marker_readback_unavailable", manual_cleanup=True)
        field_after = field_after_type["field"]
        current_field_ref = field_after["ref"]
        if field_after["value"] != marker:
            marker_may_exist = field_after["value"] != original_value
            result["statuses"]["type"] = point("unverified", reason="independent_ax_marker_readback_mismatch", count=1)
            result["statuses"]["readback"] = point("mismatch", reason="independent_ax_tree", count=1)
            return stop("visual_ax_marker_readback_mismatch", manual_cleanup=marker_may_exist)
        result["statuses"]["type"] = point("verified", reason="independent_ax_marker_readback", count=1)
        result["statuses"]["readback"] = point("verified", reason="unique_marker_in_target_ax_field", count=1)
        result["statuses"]["readback"]["original_query_restored"] = False
        result["visual_evidence"]["marker_verified_in_target_region"] = False
        result["visual_evidence"]["marker_verified_by_ax"] = True

        verify_host()
        cleanup_candidate = resolve_search_field(mcp, bundle_id, window_ref, app["labels"], app["role"])
        if cleanup_candidate.get("status") != "verified":
            result["statuses"]["cleanup"] = point("unverified", reason="cleanup_target_identity_unverified", count=0)
            return stop("visual_ax_cleanup_target_identity_unverified", manual_cleanup=True)
        if cleanup_candidate["field"]["value"] != marker:
            result["statuses"]["cleanup"] = point("skipped_value_changed", reason="current_value_not_exact_test_marker")
            return stop("visual_ax_current_value_changed_before_cleanup",
                        manual_cleanup=bool(cleanup_candidate["field"]["value"]))
        current_field_ref = cleanup_candidate["field"]["ref"]
        cleanup_result, cleanup_error, _ = mcp.call("mac_ax_action", {
            "app": bundle_id, "background": True, "ref": current_field_ref,
            "action": "set_value", "value": original_value,
        })
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["ax_set_value"] += 1
        result["cleanup_call_count"] = 1
        field_after_cleanup = resolve_search_field(mcp, bundle_id, window_ref, app["labels"], app["role"])
        cleanup_ok = (field_after_cleanup.get("status") == "verified"
                      and field_after_cleanup["field"]["value"] == original_value)
        if not cleanup_ok:
            result["statuses"]["cleanup"] = point("unverified", reason="original_query_not_confirmed", count=1)
            return stop("visual_ax_cleanup_readback_mismatch", manual_cleanup=True)
        marker_may_exist = False
        cleanup_verified = True
        result["statuses"]["cleanup"] = point("verified", reason="original_query_restored_by_ax_readback", count=1)
        result["statuses"]["readback"]["original_query_restored"] = True
        result["visual_evidence"]["empty_after_cleanup"] = True
        result["visual_evidence"]["cleanup_action_result_verified"] = not cleanup_error and bool(cleanup_result)
        result["input_counts"]["enter"] = 0
        result["input_counts"]["send"] = 0
        return finish(0)
    except VisualRouteError as error:
        reason = str(error)
        result["statuses"]["type"] = result["statuses"].get("type", point("not_tested", reason=reason))
        return stop(reason, manual_cleanup=marker_may_exist)
    except RuntimeError as error:
        raw_reason = str(error)
        reason = raw_reason if raw_reason.isascii() and raw_reason.replace("_", "").isalnum() else "visual_ax_route_failed"
        result["statuses"]["type"] = result["statuses"].get("type", point("not_tested", reason=reason))
        return stop(reason, manual_cleanup=marker_may_exist)
    finally:
        if ocr_engine is not None:
            ocr_engine.close()


def write_sanitized_output(result: dict[str, Any], destination: Path | None) -> None:
    serialized = json.dumps(result, ensure_ascii=False, indent=2) + "\n"
    if destination is None:
        print(serialized, end="")
        return
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    descriptor = os.open(destination, flags, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        stream.write(serialized)


def run(args: argparse.Namespace) -> tuple[dict[str, Any], int]:
    app = APPS[args.app]
    bundle_id = app["bundle_id"]
    server_path = Path(args.mcp_server or os.environ.get("MAC_CONTROL_SERVER", ""))
    installed_version = exact_app_version(bundle_id)
    app_version = installed_version or args.app_version
    macos_version = subprocess.run(["sw_vers", "-productVersion"], check=False, capture_output=True, text=True).stdout.strip() or None
    result: dict[str, Any] = {
        "schema_version": 1,
        "app": app["name"],
        "bundle_id": bundle_id,
        "app_version": app_version,
        "app_version_source": "spotlight_bundle_lookup" if installed_version else ("operator_provided" if args.app_version else None),
        "macos_version": macos_version,
        "window_state": {"operator_reported": args.window_state},
        "input_route": {
            "requested": args.route,
            "method": ("background_computer_use_visual_sky_click"
                       if args.route == "visual" and getattr(args, "click_method", None) == "sky_click"
                       else {
                           "ax": "background_ax_set_value",
                           "visual": "background_computer_use_visual",
                           "visual-ax": "background_screenshot_sky_click_ax_verified",
                       }[args.route]),
            "background": True,
        },
        "statuses": {
            "screenshot": point("not_tested"), "click": point("not_required" if args.route == "ax" else "not_tested"),
            "type": point("not_tested"), "send": point("not_attempted_by_safety_policy", reason="real_chat_send_and_Enter_are_forbidden"),
            "readback": point("not_tested"), "cleanup": point("not_needed"),
        },
        "input_counts": {"test_input_calls": 0, "click": 0, "type": 0, "key": 0, "ax_set_value": 0,
                         "select_all": 0, "backspace": 0, "enter": 0, "send": 0},
        "foreground_changed": None,
        "pointer_moved": None,
        "test_input_string_was_exported": False,
    }
    if args.baseline_pixels:
        result["window_state"]["baseline_pixels"] = {
            "width": args.baseline_pixels[0], "height": args.baseline_pixels[1],
        }
    if not server_path.is_file():
        result["overall"] = "not_tested"
        result["failure_reason"] = "mcp_server_not_found"
        return result, 2
    if not app_version or not result["macos_version"]:
        result["overall"] = "not_tested"
        result["failure_reason"] = "app_or_macos_version_unavailable"
        return result, 2

    mcp = MCPClient(server_path)
    original_value: str | None = None
    expected_value: str | None = None
    field_ref: str | None = None
    test_marker = ""
    input_was_started = False
    screenshot_calls = 0
    try:
        mcp.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                    "clientInfo": {"name": "app-compatibility-harness", "version": "1"}})
        mcp.notify("notifications/initialized")
        if getattr(args, "diagnose_wechat_ocr", False):
            settle_after_approval(mcp, bundle_id)
        baseline_status = status_snapshot(mcp)
        apps, app_error, _ = mcp.call("mac_list_apps", {})
        if app_error or not apps or not any(item.get("bundle_id") == bundle_id for item in apps.get("apps", [])):
            raise RuntimeError("target_app_not_running_no_launch_attempted")
        if desktop_session_missing(baseline_status):
            raise RuntimeError("no_desktop_session_run_outside_sandbox")
        if baseline_status.get("screen_locked") is not False or baseline_status.get("curtain_state") != "off":
            raise RuntimeError("desktop_locked_or_curtain_active")
        if (not getattr(args, "diagnose_wechat_ocr", False)
                and baseline_status.get("accessibility") is not True):
            raise RuntimeError("accessibility_permission_not_granted")
        original_front = baseline_status.get("frontmost_bundle_id")
        original_front_app_name = baseline_status.get("frontmost_app")
        original_cursor = cursor_signature(baseline_status)
        if not isinstance(original_front, str) or not original_front:
            raise RuntimeError("foreground_identity_unknown_no_input_sent")
        if original_front == bundle_id:
            raise RuntimeError("target_is_frontmost_background_check_refused")

        if args.route == "visual":
            if not isinstance(original_front_app_name, str) or not original_front_app_name:
                raise RuntimeError("foreground_app_name_unknown_no_input_sent")
            visual_result, visual_exit, visual_screenshots = run_visual_route(
                mcp, args, app, bundle_id, original_front, original_front_app_name,
                original_cursor, result)
            screenshot_calls += visual_screenshots
            return visual_result, visual_exit

        if args.route == "visual-ax":
            if not isinstance(original_front_app_name, str) or not original_front_app_name:
                raise RuntimeError("foreground_app_name_unknown_no_input_sent")
            visual_result, visual_exit, visual_screenshots = run_visual_ax_route(
                mcp, args, app, bundle_id, original_front, original_front_app_name,
                original_cursor, result)
            screenshot_calls += visual_screenshots
            return visual_result, visual_exit

        window_result, window_error, _ = mcp.call("mac_window", {"action": "list", "app": bundle_id})
        if window_error or not window_result:
            result["window_state"]["main_window_status"] = "partial"
            result["overall"] = "partial"
            result["failure_reason"] = "main_window_list_unavailable"
            return result, 2
        main_window, main_window_status = select_main_window(window_result, bundle_id)
        result["window_state"]["main_window_status"] = main_window_status
        if main_window_status != "verified" or main_window is None:
            result["overall"] = "partial" if main_window_status == "partial" else "not_tested"
            result["failure_reason"] = f"main_window_{main_window_status}"
            return result, 2
        main_window_ref = main_window["ref"]
        result["window_state"]["main_window_verified"] = True

        captured, capture_error, blocks = capture(mcp, bundle_id, main_window_ref)
        screenshot_calls += 1
        if capture_error or not captured:
            result["statuses"]["screenshot"] = point("unavailable", reason=capture_error or "capture_failed", count=1)
        else:
            capture_report = describe_capture(captured, args.baseline_pixels, main_window_ref)
            result["capture"] = capture_report
            screenshot_state = capture_report["status"]
            if capture_report["quality"] == "thumbnail_only":
                screenshot_state = "thumbnail_only"
            elif capture_report["quality"] == "thumbnail_or_small":
                screenshot_state = "captured_small_or_unclassified"
            if not capture_report["window_ref_match"]:
                screenshot_state = "wrong_window"
            result["statuses"]["screenshot"] = point(screenshot_state, count=1)
            result["window_state"]["capture_quality"] = capture_report["quality"]
            image_blocks = [item for item in blocks if isinstance(item, dict) and item.get("type") == "image"]
            if len(image_blocks) != 1:
                result["statuses"]["screenshot"] = point("missing_image_payload", count=1)
                result["capture"]["status"] = "missing_image_payload"
            else:
                result["capture"]["image_mime"] = image_blocks[0].get("mimeType")

        after_capture = status_snapshot(mcp)
        if after_capture.get("frontmost_bundle_id") != original_front or (captured and captured.get("changed_during_capture") is True):
            result["foreground_changed"] = True
            raise RuntimeError("foreground_changed_during_capture_no_input_sent")
        result["foreground_changed"] = False

        field_result = resolve_search_field(mcp, bundle_id, main_window_ref, app["labels"], app["role"])
        result["search_field"] = {
            "status": field_result["status"],
            "role": field_result.get("role") or (field_result.get("field") or {}).get("role"),
            "label_verified": field_result.get("label_verified", False),
            "search_complete": field_result.get("search_complete", False),
            "stopped_by": field_result.get("stopped_by"),
            "observed_match_count": field_result.get("candidate_count", 0),
            "targeted_read_verified": field_result.get("targeted_read_verified", False),
        }
        if field_result["status"] != "verified":
            partial = field_result["status"] == "partial"
            result["statuses"]["readback"] = point(
                "partial" if partial else "not_tested", reason=field_result["reason"], count=1)
            result["statuses"]["type"] = point("not_tested", reason="search_field_identity_not_verified")
            result["overall"] = "partial" if partial else "not_tested"
            result["failure_reason"] = field_result["reason"]
            return result, 2

        field = field_result["field"]
        field_label = field_result["label"]
        field_ref = field["ref"]
        original_value = field["value"]
        result["search_field"]["status"] = "verified_unique"
        original_utf16_units = len(original_value.encode("utf-16-le")) // 2
        marker_room = 20 - original_utf16_units
        if marker_room < 5:
            result["statuses"]["type"] = point("not_tested", reason="existing_query_leaves_no_room_under_known_20_character_limit")
            result["overall"] = "not_tested"
            return result, 2
        test_marker = "M" + secrets.token_hex(3).upper()[:marker_room - 1]
        expected_value = original_value + test_marker
        before_input = status_snapshot(mcp)
        if before_input.get("frontmost_bundle_id") != original_front or before_input.get("screen_locked") is True:
            raise RuntimeError("foreground_or_lock_changed_before_input")
        input_was_started = True
        result["input_counts"]["test_input_calls"] += 1
        result["input_counts"]["ax_set_value"] += 1
        set_result, set_error, _ = mcp.call("mac_ax_action", {
            "app": bundle_id, "background": True, "ref": field_ref,
            "action": "set_value", "value": expected_value,
        })
        if set_result and set_result.get("foreground_changed") is not False:
            result["foreground_changed"] = True
            raise RuntimeError("ax_action_reported_foreground_change")
        after_input = status_snapshot(mcp)
        if after_input.get("frontmost_bundle_id") != original_front:
            result["foreground_changed"] = True
            raise RuntimeError("foreground_changed_after_set_value_cleanup_requires_user")
        readback = read_field_by_ref(mcp, bundle_id, field_ref, field_label)
        input_ok = not set_error and set_result and readback["value"] == expected_value
        result["statuses"]["type"] = point("verified" if input_ok else "unverified", reason=None if input_ok else "independent_ax_readback_mismatch", count=1)
        result["statuses"]["readback"] = point("verified" if input_ok else "mismatch", reason=None if input_ok else "independent_ax_tree", count=1)

        # Cleanup only when the current value is exactly the baseline plus this run's unique marker.
        if input_was_started and expected_value is not None and original_value is not None and field_ref is not None:
            cleanup_status = status_snapshot(mcp)
            cleanup_front = cleanup_status.get("frontmost_bundle_id")
            if not foreground_identity_is_unchanged(cleanup_status, original_front):
                changed = isinstance(cleanup_front, str) and bool(cleanup_front) and cleanup_front != original_front
                result["foreground_changed"] = True if changed else None
                cleanup_reason = ("foreground_changed_requires_user_cleanup" if changed
                                  else "foreground_unknown_requires_user_cleanup")
                result["statuses"]["cleanup"] = point("skipped_foreground_changed_requires_user", reason=cleanup_reason)
                result["statuses"]["readback"]["original_query_restored"] = False
            else:
                current_field = read_field_by_ref(mcp, bundle_id, field_ref, field_label)
                current = current_field["value"]
                suffix = current[len(original_value):] if current.startswith(original_value) else None
                is_exact_test_suffix = suffix is not None and suffix != "" and test_marker.startswith(suffix)
                if current == original_value:
                    result["statuses"]["cleanup"] = point("verified", reason="test_value_already_absent")
                    result["statuses"]["readback"]["original_query_restored"] = True
                elif current == expected_value or is_exact_test_suffix:
                    cleanup, cleanup_error, _ = mcp.call("mac_ax_action", {
                        "app": bundle_id, "background": True, "ref": current_field["ref"],
                        "action": "set_value", "value": original_value,
                    })
                    result["cleanup_call_count"] = 1
                    result["input_counts"]["ax_set_value"] += 1
                    if cleanup and cleanup.get("foreground_changed") is not False:
                        result["foreground_changed"] = True
                    final_field = read_field_by_ref(mcp, bundle_id, field_ref, field_label)
                    cleanup_ok = not cleanup_error and cleanup and final_field["value"] == original_value
                    result["statuses"]["cleanup"] = point("verified" if cleanup_ok else "unverified", reason=None if cleanup_ok else "original_query_not_confirmed", count=1)
                    result["statuses"]["readback"]["original_query_restored"] = cleanup_ok
                else:
                    result["statuses"]["cleanup"] = point("skipped_value_changed", reason="refused_to_clear_any_value_other_than_exact_test_string")
                    result["statuses"]["readback"]["original_query_restored"] = False

        final_status = status_snapshot(mcp)
        final_front = final_status.get("frontmost_bundle_id")
        foreground_unchanged = foreground_identity_is_unchanged(final_status, original_front)
        if isinstance(final_front, str) and final_front:
            result["foreground_changed"] = (result.get("foreground_changed") is True
                                            or final_front != original_front)
        elif result.get("foreground_changed") is not True:
            result["foreground_changed"] = None
        final_cursor = cursor_signature(final_status)
        result["pointer_moved"] = (original_cursor != final_cursor) if original_cursor is not None and final_cursor is not None else None
        result["input_counts"]["enter"] = 0
        result["input_counts"]["send"] = 0
        test_verified = result["statuses"]["type"].get("status") == "verified"
        restored = result["statuses"]["cleanup"].get("status") == "verified"
        result["overall"] = "passed" if test_verified and restored and foreground_unchanged else "failed"
        return result, 0 if result["overall"] == "passed" else 1
    except Exception as error:
        # Exception details can contain system or app data; export only controlled reason codes/types.
        raw_reason = str(error)
        safe_reason = raw_reason if isinstance(error, RuntimeError) and raw_reason.isascii() and raw_reason.replace("_", "").isalnum() else type(error).__name__
        result["failure_reason"] = safe_reason if len(safe_reason) <= 80 else "compatibility_check_failed"
        if input_was_started and original_value is not None and expected_value is not None and field_ref is not None:
            try:
                cleanup_status = status_snapshot(mcp)
                cleanup_front = cleanup_status.get("frontmost_bundle_id")
                if not foreground_identity_is_unchanged(cleanup_status, original_front):
                    changed = isinstance(cleanup_front, str) and bool(cleanup_front) and cleanup_front != original_front
                    result["foreground_changed"] = True if changed else None
                    cleanup_reason = ("foreground_changed_requires_user_cleanup" if changed
                                      else "foreground_unknown_requires_user_cleanup")
                    result["statuses"]["cleanup"] = point("skipped_foreground_changed_requires_user", reason=cleanup_reason)
                else:
                    current = read_field_by_ref(mcp, bundle_id, field_ref, field_label)
                    suffix = current["value"][len(original_value):] if current["value"].startswith(original_value) else None
                    is_exact_test_suffix = suffix is not None and suffix != "" and test_marker.startswith(suffix)
                    if current["value"] == original_value:
                        result["statuses"]["cleanup"] = point("verified", reason="test_value_already_absent")
                        if isinstance(result.get("statuses", {}).get("readback"), dict):
                            result["statuses"]["readback"]["original_query_restored"] = True
                    elif current["value"] == expected_value or is_exact_test_suffix:
                        cleanup, cleanup_error, _ = mcp.call("mac_ax_action", {
                            "app": bundle_id, "background": True, "ref": current["ref"],
                            "action": "set_value", "value": original_value,
                        })
                        result["cleanup_call_count"] = 1
                        result["input_counts"]["ax_set_value"] += 1
                        if cleanup and cleanup.get("foreground_changed") is not False:
                            result["foreground_changed"] = True
                        verified = not cleanup_error and cleanup and read_field_by_ref(mcp, bundle_id, field_ref, field_label)["value"] == original_value
                        result["statuses"]["cleanup"] = point("verified" if verified else "unverified", reason=None if verified else "original_query_not_confirmed", count=1)
                        if isinstance(result.get("statuses", {}).get("readback"), dict):
                            result["statuses"]["readback"]["original_query_restored"] = verified
                    else:
                        result["statuses"]["cleanup"] = point("skipped_value_changed", reason="refused_to_clear_any_value_other_than_exact_test_string")
            except Exception:
                result["statuses"]["cleanup"] = point("unavailable", reason="could_not_confirm_foreground_or_exact_test_value")
        result["overall"] = "failed" if input_was_started else "not_tested"
        return result, 1 if input_was_started else 2
    finally:
        screenshot_status = result.get("statuses", {}).get("screenshot")
        if isinstance(screenshot_status, dict):
            screenshot_status["tool_call_count"] = screenshot_calls
        mcp.close()


def create_argument_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", choices=sorted(APPS))
    parser.add_argument("--route", choices=("ax", "visual", "visual-ax"), default="ax")
    parser.add_argument("--click-method", choices=("sky_click",),
                        help="use mac_computer_use's screenshot-bound SkyLight click for both visual clicks")
    parser.add_argument("--wait-after-ms", type=parse_wait_after_ms,
                        help="wait 0-5000 ms after each visual click before its returned screenshot")
    parser.add_argument("--diagnose-focus", action="store_true",
                        help="after one visual click, sample bounded caret-like pixels and stop before typing")
    parser.add_argument("--diagnose-wechat-ocr", action="store_true",
                        help="read one WeChat screenshot and report exact-label, ROI, empty-field, and quality gates without input")
    parser.add_argument("--window-state", required=True,
                        choices=("visible", "covered-same-space", "stage-manager-thumbnail", "other-space"),
                        help="operator-reported state; this harness never changes Spaces or window placement")
    parser.add_argument("--baseline-pixels", type=parse_pixel_size,
                        help="known full-window pixel size as WIDTHxHEIGHT; required for stage-manager-thumbnail checks")
    parser.add_argument("--window-id", type=parse_window_id,
                        help="exact mac_computer_use window ID observed from its screenshot candidate list")
    parser.add_argument("--app-version", help="installed version from App > About if Spotlight cannot find one unique app bundle")
    parser.add_argument("--mcp-server", help="path to a freshly built MCP server; defaults to MAC_CONTROL_SERVER")
    parser.add_argument("--output", type=Path, help="new file for sanitized JSON only; existing files are refused")
    return parser


def main() -> int:
    parser = create_argument_parser()
    args = parser.parse_args()
    if args.window_id is not None and args.route != "visual":
        parser.error("--window-id is only valid with --route visual")
    if args.click_method is not None and args.route != "visual":
        parser.error("--click-method is only valid with --route visual")
    if args.wait_after_ms is not None and args.route != "visual":
        parser.error("--wait-after-ms is only valid with --route visual")
    if args.diagnose_focus and args.route != "visual":
        parser.error("--diagnose-focus is only valid with --route visual")
    if args.diagnose_wechat_ocr and (args.app != "wechat" or args.route != "visual"):
        parser.error("--diagnose-wechat-ocr requires wechat with --route visual")
    if args.diagnose_wechat_ocr and (args.diagnose_focus or args.click_method or args.wait_after_ms is not None):
        parser.error("--diagnose-wechat-ocr cannot be combined with click options or --diagnose-focus")
    if os.environ.get("MACCONTROL_RUN_APP_COMPATIBILITY") != "1":
        print("SKIP: set MACCONTROL_RUN_APP_COMPATIBILITY=1 to run; no real app was inspected")
        return 0
    if sys.platform != "darwin":
        parser.error("real-app compatibility checks require macOS")
    if args.route in {"visual", "visual-ax"} and args.baseline_pixels is None:
        parser.error("visual input requires --baseline-pixels from a full-size screenshot")
    if args.window_state == "stage-manager-thumbnail" and args.baseline_pixels is None:
        parser.error("stage-manager-thumbnail requires --baseline-pixels from a full-size capture")
    try:
        result, status = run(args)
    except (OSError, subprocess.SubprocessError) as error:
        result = {"schema_version": 1, "app": APPS[args.app]["name"], "overall": "failed",
                  "failure_reason": type(error).__name__, "test_input_string_was_exported": False}
        status = 1
    write_sanitized_output(result, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
