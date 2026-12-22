"""Opt-in VIS-01 synthetic receiver acceptance for numbered OCR screenshots.

The contract tests are hermetic. The GUI case runs only with both explicit opt-in
flags and uses the project's isolated BackgroundInputFixture, never a real app.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from typing import Any

from protocol_environment import NO_DESKTOP_SESSION, desktop_session_missing
import test_background_input_fixture as background


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
RUN_ENV = "MACCONTROL_RUN_VISUAL_CANDIDATE_GUI"
IDLE_ENV = "MACCONTROL_VISUAL_CANDIDATE_USER_IDLE"
SERVER_ENV = "MAC_CONTROL_SERVER"
TARGET_TEXT = "CLICK TARGET"
TARGET_TEXT_AFTER_CLICK = "CLICK RECEIVED"
LSREGISTER = background.LSREGISTER


def _pixel_rect(value: Any, *, width: int, height: int, name: str) -> dict[str, int]:
    if not isinstance(value, dict) or any(type(value.get(key)) is not int
                                           for key in ("x", "y", "width", "height")):
        raise AssertionError(f"The numbered OCR result has invalid {name} bounds")
    rect = {key: value[key] for key in ("x", "y", "width", "height")}
    if rect["x"] < 0 or rect["y"] < 0 or rect["width"] <= 0 or rect["height"] <= 0 \
            or rect["x"] >= width or rect["y"] >= height \
            or rect["width"] > width - rect["x"] or rect["height"] > height - rect["y"]:
        raise AssertionError(f"The numbered OCR result has out-of-image {name} bounds")
    return rect


def _rectangles_intersect(first: dict[str, int], second: dict[str, int]) -> bool:
    return first["x"] < second["x"] + second["width"] \
        and second["x"] < first["x"] + first["width"] \
        and first["y"] < second["y"] + second["height"] \
        and second["y"] < first["y"] + first["height"]


def resolve_unique_numbered_target(metadata: dict[str, Any], expected_text: str = TARGET_TEXT) -> dict[str, Any]:
    """Validate one target candidate and its visible badge against one exact window image."""
    if metadata.get("coordinate_space") != "window" or metadata.get("background") is not True \
            or metadata.get("ocr") is not True:
        raise AssertionError("Numbered OCR candidates must come from a background window markup screenshot")
    screenshot_id = metadata.get("screenshot_id")
    width = metadata.get("width")
    height = metadata.get("height")
    candidates = metadata.get("recognized_text_candidates")
    if not isinstance(screenshot_id, str) or not screenshot_id \
            or type(width) is not int or width <= 0 or type(height) is not int or height <= 0 \
            or not isinstance(candidates, list) or not candidates or len(candidates) > 100:
        raise AssertionError("The numbered OCR screenshot omitted bounded image or candidate metadata")

    target = " ".join(expected_text.casefold().split())
    matches: list[dict[str, Any]] = []
    seen_indices: set[int] = set()
    for position, candidate in enumerate(candidates, start=1):
        if not isinstance(candidate, dict) or candidate.get("screenshot_id") != screenshot_id \
                or type(candidate.get("index")) is not int or candidate["index"] != position:
            raise AssertionError("Numbered OCR candidate indices or screenshot binding were inconsistent")
        index = candidate["index"]
        if index in seen_indices:
            raise AssertionError("Numbered OCR candidate indices were duplicated")
        seen_indices.add(index)
        text = candidate.get("text")
        if not isinstance(text, str) or not text.strip():
            raise AssertionError("A numbered OCR candidate had no text")
        bounds = _pixel_rect(candidate.get("bounds"), width=width, height=height, name="candidate")
        marker = _pixel_rect(candidate.get("marker_bounds"), width=width, height=height, name="marker")
        if _rectangles_intersect(bounds, marker):
            raise AssertionError("A visible numbered badge overlapped its OCR candidate text")
        normalized = " ".join(text.casefold().split())
        if target in normalized:
            matches.append({**candidate, "bounds": bounds, "marker_bounds": marker})
    if len(matches) != 1:
        raise AssertionError(f"Expected one OCR candidate containing {expected_text!r}; found {len(matches)}")
    return matches[0]


def _require_marker_input_refusal(error: Any, label: str) -> None:
    if not isinstance(error, dict):
        raise AssertionError(f"{label} was not refused before mouse input: {error!r}")
    background.assert_input_refused(error, label)
    if error.get("code") != "ACTION_UNSUPPORTED":
        raise AssertionError(f"{label} failed for a reason other than the protected badge: {error!r}")


def _require_indexed_click_result(result: Any, error: Any, requested_method: str) -> str:
    if error is not None or not isinstance(result, dict):
        raise AssertionError(f"The OCR-index click did not return a result: {error!r}")
    route = result.get("method")
    event_posted = result.get("event_posted")
    if requested_method == "mouse":
        if route != "mouse" or event_posted is not True:
            raise AssertionError(f"method=mouse did not post its one targeted click: {result!r}")
    elif requested_method == "auto":
        if route not in {"ax_press", "mouse"} or type(event_posted) is not bool \
                or (route == "mouse") != event_posted:
            raise AssertionError(f"method=auto returned an inconsistent AX/mouse route: {result!r}")
    else:
        raise AssertionError(f"Unsupported indexed-click route expectation: {requested_method!r}")
    return route


class NumberedOCRCandidateContractTests(unittest.TestCase):
    def metadata(self) -> dict[str, Any]:
        return {
            "coordinate_space": "window", "background": True, "ocr": True,
            "screenshot_id": "capture-1", "width": 640, "height": 360,
            "recognized_text_candidates": [
                {"index": 1, "text": "CLICK TARGET", "screenshot_id": "capture-1",
                 "bounds": {"x": 50, "y": 60, "width": 110, "height": 20},
                 "marker_bounds": {"x": 162, "y": 58, "width": 24, "height": 24}},
            ],
        }

    def test_resolves_unique_candidate_and_preserves_its_index_and_bounds(self) -> None:
        candidate = resolve_unique_numbered_target(self.metadata())
        self.assertEqual(candidate["index"], 1)
        self.assertEqual(candidate["bounds"], {"x": 50, "y": 60, "width": 110, "height": 20})
        self.assertEqual(candidate["marker_bounds"], {"x": 162, "y": 58, "width": 24, "height": 24})

    def test_refuses_duplicate_target_candidates(self) -> None:
        metadata = self.metadata()
        second = dict(metadata["recognized_text_candidates"][0])
        second.update({"index": 2, "bounds": {"x": 200, "y": 60, "width": 110, "height": 20},
                       "marker_bounds": {"x": 312, "y": 58, "width": 24, "height": 24}})
        metadata["recognized_text_candidates"].append(second)
        with self.assertRaisesRegex(AssertionError, "found 2"):
            resolve_unique_numbered_target(metadata)

    def test_refuses_stale_or_nonsequential_candidate_identity(self) -> None:
        for update, expected in (
            ({"screenshot_id": "old-capture"}, "screenshot binding"),
            ({"index": 2}, "indices"),
            ({"index": True}, "indices"),
        ):
            with self.subTest(update=update):
                metadata = self.metadata()
                metadata["recognized_text_candidates"][0].update(update)
                with self.assertRaisesRegex(AssertionError, expected):
                    resolve_unique_numbered_target(metadata)

    def test_refuses_malformed_or_overlapping_marker_bounds(self) -> None:
        for marker, expected in (
            ({"x": 162, "y": 58, "width": 0, "height": 24}, "out-of-image"),
            ({"x": 630, "y": 350, "width": 24, "height": 24}, "out-of-image"),
            ({"x": 55, "y": 62, "width": 24, "height": 18}, "overlapped"),
        ):
            with self.subTest(marker=marker):
                metadata = self.metadata()
                metadata["recognized_text_candidates"][0]["marker_bounds"] = marker
                with self.assertRaisesRegex(AssertionError, expected):
                    resolve_unique_numbered_target(metadata)

    def test_badge_refusal_requires_no_delivery_or_posted_event(self) -> None:
        _require_marker_input_refusal({"code": "ACTION_UNSUPPORTED", "delivered": False}, "badge")
        for error in (
            {"code": "ACTION_UNSUPPORTED", "delivered": None},
            {"code": "ACTION_UNSUPPORTED", "delivered": False, "event_posted": True},
            {"code": "STALE_SCREENSHOT", "delivered": False},
        ):
            with self.subTest(error=error):
                with self.assertRaises(AssertionError):
                    _require_marker_input_refusal(error, "badge")

    def test_indexed_mouse_requires_a_posted_mouse_event(self) -> None:
        self.assertEqual(_require_indexed_click_result(
            {"method": "mouse", "event_posted": True}, None, "mouse"), "mouse")
        for result, error in (
            ({"method": "ax_press", "event_posted": False}, None),
            ({"method": "mouse", "event_posted": False}, None),
            ({"method": "mouse", "event_posted": True}, {"code": "ACTION_UNSUPPORTED"}),
        ):
            with self.subTest(result=result, error=error):
                with self.assertRaises(AssertionError):
                    _require_indexed_click_result(result, error, "mouse")

    def test_indexed_auto_accepts_only_consistent_ax_or_mouse_routes(self) -> None:
        self.assertEqual(_require_indexed_click_result(
            {"method": "ax_press", "event_posted": False}, None, "auto"), "ax_press")
        self.assertEqual(_require_indexed_click_result(
            {"method": "mouse", "event_posted": True}, None, "auto"), "mouse")
        for result in (
            {"method": "sky_click", "event_posted": True},
            {"method": "ax_press", "event_posted": True},
            {"method": "mouse", "event_posted": False},
            {"method": "mouse", "event_posted": 1},
        ):
            with self.subTest(result=result):
                with self.assertRaises(AssertionError):
                    _require_indexed_click_result(result, None, "auto")


def _validate_preflight(mcp: background.MCPStdio) -> tuple[str, str, int, tuple[float, float]]:
    first = background.require_success(mcp, "mac_status", {})
    if desktop_session_missing(first):
        raise unittest.SkipTest(NO_DESKTOP_SESSION)
    if first.get("screen_locked") is not False or first.get("curtain_state") != "off":
        raise unittest.SkipTest("The session is locked or Screen Curtain is not off")
    if first.get("accessibility") is not True or first.get("screen_recording") is not True:
        raise unittest.SkipTest("Accessibility and Screen Recording must already be granted")
    bundle = first.get("frontmost_bundle_id")
    name = first.get("frontmost_app")
    if not isinstance(bundle, str) or not bundle or not isinstance(name, str) or not name \
            or bundle in background.PROTECTED_BUNDLE_IDS:
        raise unittest.SkipTest("The current foreground app is unknown or protected")
    apps = background.require_success(mcp, "mac_list_apps", {}).get("apps", [])
    active = [item for item in apps if item.get("bundle_id") == bundle and item.get("active") is True
              and type(item.get("pid")) is int and item["pid"] > 1]
    if len(active) != 1:
        raise unittest.SkipTest("The original foreground process could not be identified uniquely")
    original_pid = active[0]["pid"]
    cursor = background.cursor_sample(mcp)
    if cursor is None:
        raise unittest.SkipTest("The physical pointer position could not be read safely")
    time.sleep(0.5)
    second = background.require_success(mcp, "mac_status", {})
    if second.get("screen_locked") is not False or second.get("curtain_state") != "off" \
            or second.get("frontmost_bundle_id") != bundle or second.get("frontmost_app") != name \
            or background.cursor_sample(mcp) != cursor:
        raise unittest.SkipTest("The desktop, foreground app, or pointer changed during preflight")
    active_again = [item for item in background.require_success(mcp, "mac_list_apps", {}).get("apps", [])
                    if item.get("bundle_id") == bundle and item.get("active") is True]
    if len(active_again) != 1 or active_again[0].get("pid") != original_pid:
        raise unittest.SkipTest("The original foreground process changed during preflight")
    return bundle, name, original_pid, cursor


def _assert_desktop_unchanged(mcp: background.MCPStdio, *, bundle: str, name: str, pid: int,
                              cursor: tuple[float, float], fixture_bundle: str) -> None:
    status = background.require_success(mcp, "mac_status", {})
    if status.get("screen_locked") is not False or status.get("curtain_state") != "off":
        raise unittest.SkipTest("The session locked or Screen Curtain changed; stopping without another input")
    if status.get("frontmost_bundle_id") == fixture_bundle \
            or status.get("frontmost_bundle_id") != bundle or status.get("frontmost_app") != name:
        raise unittest.SkipTest("The foreground changed; stopping without changing it")
    if background.cursor_sample(mcp) != cursor:
        raise unittest.SkipTest("The physical pointer changed; stopping without another input")
    active = [item for item in background.require_success(mcp, "mac_list_apps", {}).get("apps", [])
              if item.get("bundle_id") == bundle and item.get("active") is True]
    if len(active) != 1 or active[0].get("pid") != pid:
        raise unittest.SkipTest("The original foreground process changed; stopping without another input")


def run_live_acceptance() -> None:
    raw_server = os.environ.get(SERVER_ENV)
    expected_server = BUILD_ROOT / "mac-control-mcp"
    if not raw_server:
        raise unittest.SkipTest(f"Set {SERVER_ENV} to the freshly built project server")
    try:
        server = Path(raw_server).resolve(strict=True)
        expected = expected_server.resolve(strict=True)
    except OSError:
        raise unittest.SkipTest("The freshly built project server could not be resolved") from None
    if server != expected or not server.is_file() or not os.access(server, os.X_OK) \
            or server.stat().st_uid != os.getuid():
        raise unittest.SkipTest("Refusing a server outside the current project's owned .build output")
    if not LSREGISTER.is_file() or not BUILD_ROOT.is_dir():
        raise unittest.SkipTest("The project build directory or Launch Services utility is unavailable")

    suffix = uuid.uuid4().hex
    bundle_id = f"{background.FIXTURE_BUNDLE_ID_PREFIX}{suffix}"
    folder = Path(tempfile.mkdtemp(prefix="background-input-fixture-visual-", dir=BUILD_ROOT))
    app: Path | None = None
    executable: Path | None = None
    mcp: background.MCPStdio | None = None
    original_bundle: str | None = None
    original_name: str | None = None
    original_pid: int | None = None
    original_cursor: tuple[float, float] | None = None
    fixture_pid: int | None = None
    launch_attempted = False
    registered = False
    preserve_folder = False
    stop_path = folder / "stop-fixture"
    receipt_path = folder / "fixture-receipt.json"

    try:
        mcp = background.MCPStdio(server)
        mcp.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                   "clientInfo": {"name": "visual-candidate-fixture", "version": "1"}})
        mcp.notify("notifications/initialized")
        original_bundle, original_name, original_pid, original_cursor = _validate_preflight(mcp)
        running = [item for item in background.require_success(mcp, "mac_list_apps", {}).get("apps", [])
                   if item.get("bundle_id") == bundle_id]
        if running:
            raise AssertionError("The UUID-scoped synthetic fixture bundle ID was already running")

        app, executable = background.build_fixture(folder, bundle_id, suffix)
        registered = True
        subprocess.run([str(executable), "--register"], cwd=app, check=True,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)

        launch_attempted = True
        fixture_pid, _used_fallback = background.launch_fixture_with_app_not_found_fallback(
            mcp, app=app, bundle_id=bundle_id, original_bundle=original_bundle,
            original_name=original_name, baseline_cursor=original_cursor,
        )
        window, match_count, complete = background.find_fixture_ax_window_ref(
            mcp, bundle_id, f"Codex Background Input Fixture {suffix}"
        )
        if window is None or match_count != 1 or complete is not True:
            raise unittest.SkipTest("The synthetic fixture did not expose one complete window AX ref")
        window_ref = window["ref"]
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)

        baseline = background.wait_fixture_receipt(
            receipt_path, mouse_down=0, mouse_up=0, clicks=0, text="", enters=0,
            mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid,
        )
        if baseline.get("click_count") != 0:
            raise AssertionError("The synthetic receiver was not empty before the numbered OCR test")
        capture, png = background.capture_fixture_window(
            mcp, bundle_id, window_ref, ocr=True, number_ocr_candidates=True,
            full_resolution=True,
        )
        candidate = resolve_unique_numbered_target(capture)
        background.verify_screenshot_marker(executable, app, suffix, capture, png)
        initial_target = background.inspect_fixture_target(executable, app, png)
        if initial_target.get("clicked") is not False:
            raise AssertionError("The screenshot target was already marked clicked before input")

        screenshot_id = capture["screenshot_id"]
        bounds = candidate["bounds"]
        marker = candidate["marker_bounds"]
        target_x = bounds["x"] + bounds["width"] // 2
        target_y = bounds["y"] + bounds["height"] // 2
        marker_x = marker["x"] + marker["width"] // 2
        marker_y = marker["y"] + marker["height"] // 2

        click_args = {"app": bundle_id, "window": window_ref, "background": True, "method": "mouse",
                      "action": "click", "screenshot_id": screenshot_id,
                      "x": marker_x, "y": marker_y}
        _result, error, _content = mcp.call("mac_mouse", click_args)
        _require_marker_input_refusal(error, "Clicking the visible numbered badge")
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)
        unchanged = background.wait_fixture_receipt(
            receipt_path, mouse_down=0, mouse_up=0, clicks=0, text="", enters=0,
            mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid,
        )
        if unchanged.get("click_count") != 0:
            raise AssertionError("A refused badge click reached the synthetic receiver")

        drag_args = {"app": bundle_id, "window": window_ref, "background": True, "method": "mouse",
                     "action": "drag", "screenshot_id": screenshot_id,
                     "x": target_x, "y": target_y, "to_x": marker_x, "to_y": marker_y}
        _result, error, _content = mcp.call("mac_mouse", drag_args)
        _require_marker_input_refusal(error, "Dragging across the visible numbered badge")
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)
        unchanged = background.wait_fixture_receipt(
            receipt_path, mouse_down=0, mouse_up=0, clicks=0, text="", enters=0,
            mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid,
        )
        if unchanged.get("click_count") != 0:
            raise AssertionError("A refused badge drag reached the synthetic receiver")

        target_args = {"app": bundle_id, "window": window_ref, "background": True, "method": "mouse",
                       "action": "click", "screenshot_id": screenshot_id,
                       "x": target_x, "y": target_y}
        result, error, _content = mcp.call("mac_mouse", target_args)
        if error is not None or not isinstance(result, dict) or result.get("event_posted") is not True:
            raise AssertionError(f"The exact screenshot candidate target did not receive one click: {error!r}")
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)
        receipt = background.wait_fixture_receipt(
            receipt_path, mouse_down=1, mouse_up=1, clicks=1, text="", enters=0,
            mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid,
        )
        if receipt.get("click_count") != 1:
            raise AssertionError("The synthetic receiver did not report exactly one click")

        _result, error, _content = mcp.call("mac_mouse", target_args)
        if not isinstance(error, dict) or error.get("code") != "STALE_SCREENSHOT" \
                or error.get("delivered") is not False:
            raise AssertionError(f"Reusing the consumed screenshot ID did not fail closed: {error!r}")
        receipt = background.wait_fixture_receipt(
            receipt_path, mouse_down=1, mouse_up=1, clicks=1, text="", enters=0,
            mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid,
        )
        if receipt.get("click_count") != 1:
            raise AssertionError("A stale screenshot ID produced an extra receiver click")

        after_capture, after_png = background.capture_fixture_window(
            mcp, bundle_id, window_ref, full_resolution=True,
        )
        background.verify_screenshot_marker(executable, app, suffix, after_capture, after_png)
        after_target = background.inspect_fixture_target(executable, app, after_png)
        if after_target.get("clicked") is not True:
            raise AssertionError("A fresh screenshot did not show the receiver's click marker")
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)

        # VIS-02: exercise the candidate-index path with mouse and auto routing.
        mouse_capture, mouse_png = background.capture_fixture_window(
            mcp, bundle_id, window_ref, ocr=True, number_ocr_candidates=True,
            full_resolution=True,
        )
        mouse_candidate = resolve_unique_numbered_target(mouse_capture, TARGET_TEXT_AFTER_CLICK)
        background.verify_screenshot_marker(executable, app, suffix, mouse_capture, mouse_png)
        indexed_mouse_args = {
            "app": bundle_id, "window": window_ref, "background": True, "action": "click",
            "method": "mouse", "screenshot_id": mouse_capture["screenshot_id"],
            "ocr_candidate_index": mouse_candidate["index"],
        }
        result, error, _content = mcp.call("mac_mouse", indexed_mouse_args)
        mouse_route = _require_indexed_click_result(result, error, "mouse")
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)
        receipt = background.wait_fixture_receipt(
            receipt_path, mouse_down=2, mouse_up=2, clicks=2, text="", enters=0,
            mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid,
        )
        if receipt.get("click_count") != 2:
            raise AssertionError("The indexed method=mouse click did not reach the receiver exactly once")

        auto_capture, auto_png = background.capture_fixture_window(
            mcp, bundle_id, window_ref, ocr=True, number_ocr_candidates=True,
            full_resolution=True,
        )
        auto_candidate = resolve_unique_numbered_target(auto_capture, TARGET_TEXT_AFTER_CLICK)
        background.verify_screenshot_marker(executable, app, suffix, auto_capture, auto_png)
        if auto_capture.get("screenshot_id") == mouse_capture.get("screenshot_id"):
            raise AssertionError("The auto-route check did not use a fresh numbered screenshot")
        stale_args = {**indexed_mouse_args, "screenshot_id": mouse_capture["screenshot_id"]}
        _result, error, _content = mcp.call("mac_mouse", stale_args)
        if not isinstance(error, dict) or error.get("code") != "STALE_SCREENSHOT" \
                or error.get("delivered") is not False:
            raise AssertionError(f"The replaced indexed screenshot ID was not refused: {error!r}")
        unchanged = background.wait_fixture_receipt(
            receipt_path, mouse_down=2, mouse_up=2, clicks=2, text="", enters=0,
            mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid,
        )
        if unchanged.get("click_count") != 2:
            raise AssertionError("A stale indexed screenshot ID reached the synthetic receiver")
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)

        indexed_auto_args = {
            "app": bundle_id, "window": window_ref, "background": True, "action": "click",
            "method": "auto", "screenshot_id": auto_capture["screenshot_id"],
            "ocr_candidate_index": auto_candidate["index"],
        }
        result, error, _content = mcp.call("mac_mouse", indexed_auto_args)
        auto_route = _require_indexed_click_result(result, error, "auto")
        _assert_desktop_unchanged(mcp, bundle=original_bundle, name=original_name, pid=original_pid,
                                  cursor=original_cursor, fixture_bundle=bundle_id)
        expected_mouse_events = 3 if auto_route == "mouse" else 2
        receipt = background.wait_fixture_receipt(
            receipt_path, mouse_down=expected_mouse_events, mouse_up=expected_mouse_events,
            clicks=3, text="", enters=0,
            mcp=mcp, bundle_id=bundle_id, expected_pid=fixture_pid,
        )
        if receipt.get("click_count") != 3:
            raise AssertionError("The indexed method=auto click did not reach the receiver exactly once")
        print("PASS: VIS-01 badges refused and one coordinate click verified; VIS-02 candidate-index "
              f"mouse={mouse_route}, auto={auto_route}; each delivered one receiver click, "
              "stale indexed screenshot refused, foreground and pointer unchanged")
    finally:
        stopped = not launch_attempted
        if launch_attempted:
            try:
                stop_path.write_text("stop\n", encoding="utf-8")
            except OSError:
                preserve_folder = True
            deadline = time.monotonic() + 8
            while mcp is not None and time.monotonic() < deadline:
                try:
                    running = [item for item in background.require_success(mcp, "mac_list_apps", {}).get("apps", [])
                               if item.get("bundle_id") == bundle_id]
                except Exception:
                    # A failed inventory read is not evidence that the fixture has exited.
                    time.sleep(0.25)
                    continue
                if not running:
                    stopped = True
                    break
                time.sleep(0.25)
            if not stopped:
                preserve_folder = True
                print(f"CLEANUP: fixture {fixture_pid or 'launch outcome'} may still be running; retained {folder}",
                      file=sys.stderr)
        if mcp is not None:
            mcp.close()
        if stopped and registered and app is not None:
            try:
                unregister = subprocess.run([str(LSREGISTER), "-u", str(app)],
                                            stdin=subprocess.DEVNULL,
                                            stdout=subprocess.DEVNULL,
                                            stderr=subprocess.DEVNULL, check=False, timeout=15)
            except (OSError, subprocess.TimeoutExpired):
                preserve_folder = True
                print(f"CLEANUP: Launch Services unregister failed; retained {folder}", file=sys.stderr)
            else:
                if unregister.returncode != 0:
                    preserve_folder = True
                    print(f"CLEANUP: Launch Services unregister exited {unregister.returncode}; retained {folder}",
                          file=sys.stderr)
        if not preserve_folder:
            shutil.rmtree(folder, ignore_errors=True)


def main() -> int:
    if sys.argv[1:] == ["--contracts"]:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(NumberedOCRCandidateContractTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1
    if sys.argv[1:]:
        print("Supported argument: --contracts", file=sys.stderr)
        return 2
    if os.environ.get(RUN_ENV) != "1":
        print(f"SKIP: set {RUN_ENV}=1 to opt into the synthetic VIS-01/VIS-02 GUI receiver acceptance")
        return 0
    if os.environ.get(IDLE_ENV) != "1":
        print(f"SKIP: set {IDLE_ENV}=1 only while the desktop is idle")
        return 0
    try:
        run_live_acceptance()
    except unittest.SkipTest as error:
        print(f"SKIP: {error}")
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
