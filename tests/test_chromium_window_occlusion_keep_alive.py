"""Opt-in, same-Space Chrome acceptance for keep_alive_when_occluded.

The live gate is deliberately excluded from CI. It uses only an isolated Chrome profile and an
HTTP server bound to 127.0.0.1. It requests a background Chrome launch with `open -g`, does not
move the pointer, send input, change Spaces, or modify macOS settings, and aborts if readback
detects that Chrome became foreground. A read-only WindowServer preflight must find a fully
on-screen frame outside every visible window of the unchanged foreground app before Chrome is launched.

Run on an unlocked, attended Mac with Screen Recording and Accessibility already granted:
  MACCONTROL_RUN_CHROMIUM_OCCLUSION_GUI=1 MAC_CONTROL_SERVER=/path/to/fresh-server \
    python3 -B tests/test_chromium_window_occlusion_keep_alive.py

This covers Google Chrome on the current Space only. It makes no claim about other Spaces,
Chromium builds, Electron apps, LINE, WeChat, or any other real application.
"""

from __future__ import annotations

import json
import math
import os
import plistlib
import selectors
import shlex
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import unittest
import uuid
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit
from urllib.request import Request, urlopen
from unittest.mock import patch

from protocol_environment import NO_DESKTOP_SESSION, desktop_session_missing, waits_for_approval


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
FIXTURE_SOURCE = ROOT / "tests" / "ChromiumOcclusionCoverFixture.swift"
CHROME_APP = Path("/Applications/Google Chrome.app")
CHROME_BUNDLE_ID = "com.google.Chrome"
CHROME_EXECUTABLE = CHROME_APP / "Contents" / "MacOS" / "Google Chrome"
GUI_ENV = "MACCONTROL_RUN_CHROMIUM_OCCLUSION_GUI"
OPERATION_PROMPT_UNAVAILABLE = (
    "The active operation status could not be registered, so the operation was not performed."
)
PROFILE_ROOT_PREFIX = "maccontrol-chrome-occlusion-"
WINDOW_WIDTH = 220.0
WINDOW_HEIGHT = 180.0
COVER_MARGIN = 2.0
MIN_COVER_CLEARANCE = 1.0
PROTECTED_FRONTMOST_BUNDLES = {
    "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.AuthorizationUI",
    "com.apple.AuthenticationServicesUI", "com.apple.AppleCredentialManagerUI",
    "com.apple.CoreServicesUIAgent", "com.apple.authorizationhost",
}
MARKER_COLORS = {
    "before": (18, 112, 170),
    "after": (223, 76, 29),
}


class UnsafeDesktop(RuntimeError):
    """A readback was incomplete or changed in a way that makes the GUI path unsafe."""


def finite_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def rect_from_record(record: Any) -> tuple[float, float, float, float] | None:
    if not isinstance(record, dict):
        return None
    values = tuple(record.get(key) for key in ("x", "y", "width", "height"))
    if not all(finite_number(value) for value in values):
        return None
    x, y, width, height = map(float, values)
    if width <= 0 or height <= 0:
        return None
    return x, y, width, height


def overlaps(first: tuple[float, float, float, float],
             second: tuple[float, float, float, float]) -> bool:
    ax, ay, aw, ah = first
    bx, by, bw, bh = second
    return ax < bx + bw and ax + aw > bx and ay < by + bh and ay + ah > by


def expanded(frame: tuple[float, float, float, float], margin: float = COVER_MARGIN) \
        -> tuple[float, float, float, float]:
    x, y, width, height = frame
    return x - margin, y - margin, width + 2 * margin, height + 2 * margin


def contains(outer: tuple[float, float, float, float],
             inner: tuple[float, float, float, float], clearance: float = 0.0) -> bool:
    ox, oy, ow, oh = outer
    ix, iy, iw, ih = inner
    return ox <= ix - clearance and oy <= iy - clearance \
        and ox + ow >= ix + iw + clearance and oy + oh >= iy + ih + clearance


def rectangles_close(first: tuple[float, float, float, float],
                     second: tuple[float, float, float, float], tolerance: float = 0.75) -> bool:
    return all(abs(left - right) <= tolerance for left, right in zip(first, second))


def same_point(first: tuple[float, float], second: tuple[float, float], tolerance: float = 0.5) -> bool:
    return abs(first[0] - second[0]) <= tolerance and abs(first[1] - second[1]) <= tolerance


def profile_is_isolated(profile: Path, temporary_root: Path, home: Path | None = None) -> bool:
    """Accept only a fresh profile below this run's unique temp directory, outside the home tree."""
    profile_path = profile.resolve(strict=False)
    run_root = temporary_root.resolve(strict=False)
    temp_base = Path(tempfile.gettempdir()).resolve(strict=False)
    user_home = (home or Path.home()).resolve(strict=False)
    try:
        profile_path.relative_to(run_root)
        run_root.relative_to(temp_base)
    except ValueError:
        return False
    return profile_path != run_root and user_home not in profile_path.parents \
        and not profile.exists() and run_root.name.startswith(PROFILE_ROOT_PREFIX)


def chrome_arguments(profile: Path, page_url: str, position: tuple[float, float]) -> list[str]:
    x, y = position
    return [
        f"--user-data-dir={profile}",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-sync",
        "--disable-extensions",
        "--disable-background-networking",
        "--disable-component-update",
        "--disable-default-apps",
        "--disable-domain-reliability",
        "--disable-background-mode",
        f"--window-size={int(WINDOW_WIDTH)},{int(WINDOW_HEIGHT)}",
        f"--window-position={round(x)},{round(y)}",
        f"--app={page_url}",
    ]


def status_cursor(status: dict[str, Any]) -> tuple[float, float]:
    cursor = status.get("cursor_display")
    if not isinstance(cursor, dict) or not finite_number(cursor.get("x")) \
            or not finite_number(cursor.get("y")):
        raise UnsafeDesktop("mac_status could not provide a hardware cursor location")
    return float(cursor["x"]), float(cursor["y"])


def active_app_identity(apps: list[dict[str, Any]]) -> tuple[int, str]:
    active = [item for item in apps if isinstance(item, dict) and item.get("active") is True]
    if len(active) != 1 or type(active[0].get("pid")) is not int or active[0]["pid"] <= 0 \
            or not isinstance(active[0].get("bundle_id"), str):
        raise UnsafeDesktop("mac_list_apps did not identify exactly one active foreground process")
    return active[0]["pid"], active[0]["bundle_id"]


def capture_user_identity(status: dict[str, Any], apps: list[dict[str, Any]]) -> dict[str, Any]:
    if desktop_session_missing(status):
        raise UnsafeDesktop(NO_DESKTOP_SESSION)
    if status.get("screen_locked") is not False:
        raise UnsafeDesktop("The session is locked or its lock state is unknown")
    if status.get("curtain_state") != "off":
        raise UnsafeDesktop(f"Screen Curtain is not off: {status.get('curtain_state')!r}")
    if status.get("screen_recording") is not True or status.get("accessibility") is not True:
        raise UnsafeDesktop("Screen Recording and Accessibility must already be granted")
    bundle = status.get("frontmost_bundle_id")
    name = status.get("frontmost_app")
    if not isinstance(bundle, str) or not bundle or not isinstance(name, str) or not name.strip():
        raise UnsafeDesktop("The foreground app identity is unknown")
    if bundle in PROTECTED_FRONTMOST_BUNDLES:
        raise UnsafeDesktop(f"Refusing to run while protected authentication UI is foreground: {bundle}")
    pid, active_bundle = active_app_identity(apps)
    if bundle != active_bundle:
        raise UnsafeDesktop("mac_status and mac_list_apps disagree about the foreground app")
    return {"pid": pid, "bundle_id": bundle, "name": name, "cursor": status_cursor(status)}


def assert_user_identity_unchanged(baseline: dict[str, Any], status: dict[str, Any],
                                   apps: list[dict[str, Any]]) -> None:
    bundle = status.get("frontmost_bundle_id")
    name = status.get("frontmost_app")
    if bundle != baseline.get("bundle_id") or name != baseline.get("name"):
        raise UnsafeDesktop("The original foreground app or bundle changed")
    pid, active_bundle = active_app_identity(apps)
    if pid != baseline.get("pid") or active_bundle != baseline.get("bundle_id"):
        raise UnsafeDesktop("The original foreground process is no longer the unique active process")
    if not same_point(status_cursor(status), baseline.get("cursor", (math.nan, math.nan))):
        raise UnsafeDesktop("The hardware cursor moved during the controlled test")


def validate_desktop_report(report: dict[str, Any]) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    if report.get("complete") is not True:
        raise UnsafeDesktop(f"WindowServer geometry is incomplete: {report.get('reason') or 'unknown'}")
    windows, displays = report.get("windows"), report.get("displays")
    if not isinstance(windows, list) or not isinstance(displays, list) or not displays:
        raise UnsafeDesktop("WindowServer did not return complete windows and display geometry")
    seen: set[int] = set()
    for window in windows:
        if not isinstance(window, dict):
            raise UnsafeDesktop("WindowServer returned a malformed visible-window entry")
        window_id, owner_pid, layer, alpha = (window.get("window_id"), window.get("owner_pid"),
                                               window.get("layer"), window.get("alpha"))
        if type(window_id) is not int or window_id <= 0 or window_id in seen \
                or type(owner_pid) is not int or owner_pid <= 0 or type(layer) is not int \
                or not finite_number(alpha) or alpha <= 0.01 or window.get("on_screen") is not True \
                or rect_from_record(window) is None:
            raise UnsafeDesktop("WindowServer returned an incomplete or ambiguous visible-window record")
        seen.add(window_id)
    for display in displays:
        if not isinstance(display, dict) or rect_from_record({
                "x": display.get("x"), "y": display.get("y"),
                "width": display.get("width"), "height": display.get("height")}) is None:
            raise UnsafeDesktop("A display is missing valid Quartz bounds")
        if not all(finite_number(display.get(key)) for key in (
                "appkit_x", "appkit_y", "appkit_width", "appkit_height",
                "visible_appkit_x", "visible_appkit_y", "visible_appkit_width", "visible_appkit_height")):
            raise UnsafeDesktop("A display is missing valid AppKit visible-frame bounds")
    return windows, displays


def appkit_to_quartz(display: dict[str, Any], frame: tuple[float, float, float, float]) \
        -> tuple[float, float, float, float]:
    x, y, width, height = frame
    qx = float(display["x"]) + (x - float(display["appkit_x"]))
    qy = float(display["y"]) + float(display["height"]) \
        - ((y - float(display["appkit_y"])) + height)
    return qx, qy, width, height


def choose_safe_window_frame(report: dict[str, Any], foreground_pid: int,
                             cursor: tuple[float, float], width: float = WINDOW_WIDTH,
                             height: float = WINDOW_HEIGHT) \
        -> tuple[tuple[float, float, float, float], tuple[float, float, float, float], dict[str, Any]]:
    """Choose a predicted Chrome frame before launch; reject incomplete or foreground-overlapping data."""
    windows, displays = validate_desktop_report(report)
    foreground = [window for window in windows if window["owner_pid"] == foreground_pid]
    if not foreground:
        raise UnsafeDesktop("No visible foreground window can anchor the prelaunch safety check")
    for display in displays:
        vx, vy = float(display["visible_appkit_x"]), float(display["visible_appkit_y"])
        vw, vh = float(display["visible_appkit_width"]), float(display["visible_appkit_height"])
        if vw < width + 2 * COVER_MARGIN or vh < height + 2 * COVER_MARGIN:
            continue
        x_start, x_end = vx + COVER_MARGIN + 12, vx + vw - width - COVER_MARGIN - 12
        y_start, y_end = vy + COVER_MARGIN + 12, vy + vh - height - COVER_MARGIN - 12
        xs = set(x_start + step for step in range(0, max(1, int(x_end - x_start) + 1), 60))
        ys = set(y_start + step for step in range(0, max(1, int(y_end - y_start) + 1), 60))
        xs.update((x_start, (x_start + x_end) / 2, x_end))
        ys.update((y_start, (y_start + y_end) / 2, y_end))
        for y in ys:
            for x in xs:
                appkit_frame = (x, y, width, height)
                quartz_frame = appkit_to_quartz(display, appkit_frame)
                cover_clearance = expanded(quartz_frame)
                visible_display = (float(display["x"]), float(display["y"]),
                                   float(display["width"]), float(display["height"]))
                if not contains(visible_display, cover_clearance):
                    continue
                if overlaps(cover_clearance, (cursor[0], cursor[1], 1.0, 1.0)):
                    continue
                if any(overlaps(cover_clearance, rect_from_record(window) or ()) for window in foreground):
                    continue
                return appkit_frame, quartz_frame, display
    raise UnsafeDesktop(
        f"No {width:g}x{height:g} on-screen frame clears the foreground windows and cursor; Chrome was not launched"
    )


def require_prelaunch_slot_clear(report: dict[str, Any], *, appkit_frame: tuple[float, float, float, float],
                                 quartz_frame: tuple[float, float, float, float],
                                 selected_display_id: int, foreground_pid: int,
                                 baseline_cursor: tuple[float, float]) -> None:
    """Repeat the read-only placement proof immediately before `open -g -n`."""
    windows, displays = validate_desktop_report(report)
    selected = display_for_frame(displays, quartz_frame, COVER_MARGIN)
    if selected.get("display_id") != selected_display_id:
        raise UnsafeDesktop("The selected display changed after preflight")
    visible = (float(selected["visible_appkit_x"]), float(selected["visible_appkit_y"]),
               float(selected["visible_appkit_width"]), float(selected["visible_appkit_height"]))
    if not contains(visible, expanded(appkit_frame, COVER_MARGIN)):
        raise UnsafeDesktop("The selected Chrome frame or cover margin is no longer inside the visible display area")
    foreground = [window for window in windows if window["owner_pid"] == foreground_pid]
    if not foreground or any(overlaps(expanded(quartz_frame), rect_from_record(window) or ())
                             for window in foreground):
        raise UnsafeDesktop("A foreground window moved into the selected frame or cover margin")
    cursor = report.get("cursor")
    if not isinstance(cursor, dict) or not finite_number(cursor.get("x")) or not finite_number(cursor.get("y")) \
            or not same_point((float(cursor["x"]), float(cursor["y"])), baseline_cursor):
        raise UnsafeDesktop("The cursor changed during the final prelaunch placement check")
    if overlaps(expanded(quartz_frame), (baseline_cursor[0], baseline_cursor[1], 1.0, 1.0)):
        raise UnsafeDesktop("The selected Chrome frame or cover margin overlaps the hardware cursor")


def display_for_frame(displays: list[dict[str, Any]],
                      frame: tuple[float, float, float, float], margin: float = 0.0) -> dict[str, Any]:
    required = expanded(frame, margin)
    matches = []
    for display in displays:
        bounds = (float(display["x"]), float(display["y"]),
                  float(display["width"]), float(display["height"]))
        if contains(bounds, required):
            matches.append(display)
    if len(matches) != 1:
        raise UnsafeDesktop("The full browser window and cover margin do not fit on exactly one display")
    return matches[0]


def require_initial_window_uncovered(report: dict[str, Any], browser_pid: int,
                                     foreground_pid: int) -> tuple[int, tuple[float, float, float, float]]:
    windows, displays = validate_desktop_report(report)
    targets = [window for window in windows if window["owner_pid"] == browser_pid and window["layer"] == 0]
    if len(targets) != 1:
        raise UnsafeDesktop(f"Expected one visible Chrome window for exact PID {browser_pid}; found {len(targets)}")
    target = targets[0]
    frame = rect_from_record(target)
    assert frame is not None
    display_for_frame(displays, frame, COVER_MARGIN)
    ordered_ids = [window["window_id"] for window in windows]
    target_index = ordered_ids.index(target["window_id"])
    foreground = [window for window in windows if window["owner_pid"] == foreground_pid]
    if not foreground or any(ordered_ids.index(window["window_id"]) >= target_index for window in foreground):
        raise UnsafeDesktop("The original foreground windows are not all ahead of the Chrome window")
    for window in windows[:target_index]:
        if overlaps(expanded(frame), rect_from_record(window) or ()):
            raise UnsafeDesktop(f"Chrome is initially covered by visible window {window['window_id']}")
    cursor = report.get("cursor")
    if not isinstance(cursor, dict) or not finite_number(cursor.get("x")) or not finite_number(cursor.get("y")) \
            or overlaps(expanded(frame), (float(cursor["x"]), float(cursor["y"]), 1.0, 1.0)):
        raise UnsafeDesktop("Chrome's measured initial window or cover margin overlaps the hardware cursor")
    return target["window_id"], frame


def validate_cover_proof(report: dict[str, Any], *, target_pid: int, target_window_id: int,
                         foreground_pid: int, foreground_bundle_id: str,
                         baseline_cursor: tuple[float, float]) -> None:
    if report.get("ok") is not True:
        raise UnsafeDesktop(f"Native cover fixture did not prove a safe cover: {report.get('reason') or 'unknown'}")
    if report.get("target_pid") != target_pid or report.get("target_window_id") != target_window_id \
            or type(report.get("cover_pid")) is not int or report["cover_pid"] <= 0 \
            or type(report.get("cover_window_id")) is not int or report["cover_window_id"] <= 0 \
            or report.get("cover_window_id") == target_window_id:
        raise UnsafeDesktop("Cover proof identity does not match the exact Chrome process and window")
    if report.get("frontmost_pid") != foreground_pid \
            or report.get("frontmost_bundle_id") != foreground_bundle_id:
        raise UnsafeDesktop("The original foreground app changed while the native cover was ordered")
    cursor = report.get("cursor")
    if not isinstance(cursor, dict) or not finite_number(cursor.get("x")) or not finite_number(cursor.get("y")) \
            or not same_point((float(cursor["x"]), float(cursor["y"])), baseline_cursor):
        raise UnsafeDesktop("The cover fixture could not prove the hardware cursor remained unchanged")
    evidence = report.get("evidence")
    if not isinstance(evidence, dict):
        raise UnsafeDesktop("Cover fixture returned no WindowServer evidence")
    required_true = (
        "target_on_screen", "cover_on_screen", "cover_inside_display",
        "cover_immediately_above_target", "foreground_windows_ahead_and_disjoint",
        "all_windows_ahead_of_cover_clear_of_target", "cover_appkit_visible",
        "cover_appkit_opaque", "cover_appkit_background_is_opaque_black",
    )
    if any(evidence.get(key) is not True for key in required_true):
        raise UnsafeDesktop(f"The complete opaque cover proof is missing a required assertion: {evidence!r}")
    if evidence.get("target_window_server_owner_pid") != target_pid \
            or evidence.get("cover_window_server_owner_pid") != report["cover_pid"] \
            or evidence.get("target_window_server_layer") != 0 \
            or evidence.get("cover_window_server_layer") != 0:
        raise UnsafeDesktop("WindowServer owner or layer does not match the cover proof identities")
    for key in ("cover_window_server_alpha", "cover_appkit_alpha"):
        alpha = evidence.get(key)
        if not finite_number(alpha) or abs(float(alpha) - 1.0) > 0.001:
            raise UnsafeDesktop(f"The cover is not fully opaque according to {key}")
    target_frame, cover_frame = rect_from_record(report.get("target_frame")), rect_from_record(report.get("cover_frame"))
    if target_frame is None or cover_frame is None \
            or not contains(cover_frame, target_frame, MIN_COVER_CLEARANCE):
        raise UnsafeDesktop("Measured WindowServer cover bounds do not fully enclose Chrome with edge clearance")
    windows, displays = validate_desktop_report({
        "complete": report.get("complete"), "windows": report.get("windows"),
        "displays": report.get("displays"),
    })
    target_matches = [window for window in windows if window["window_id"] == target_window_id]
    cover_matches = [window for window in windows if window["window_id"] == report["cover_window_id"]]
    if len(target_matches) != 1 or len(cover_matches) != 1:
        raise UnsafeDesktop("WindowServer readback did not contain exactly one Chrome target and cover")
    target, cover = target_matches[0], cover_matches[0]
    if target["owner_pid"] != target_pid or cover["owner_pid"] != report["cover_pid"] \
            or cover["layer"] != 0 or abs(float(cover["alpha"]) - 1.0) > 0.001:
        raise UnsafeDesktop("WindowServer cover owner, layer, or alpha disagrees with the fixture proof")
    measured_target, measured_cover = rect_from_record(target), rect_from_record(cover)
    if measured_target is None or measured_cover is None \
            or not contains(measured_cover, measured_target, MIN_COVER_CLEARANCE) \
            or not rectangles_close(measured_target, target_frame) \
            or not rectangles_close(measured_cover, cover_frame):
        raise UnsafeDesktop("Fixture proof bounds do not agree with the native WindowServer records")
    display_for_frame(displays, measured_cover)
    identifiers = [window["window_id"] for window in windows]
    target_index, cover_index = identifiers.index(target_window_id), identifiers.index(report["cover_window_id"])
    if cover_index + 1 != target_index:
        raise UnsafeDesktop("The opaque cover is not immediately above the disposable Chrome window")
    foreground = [window for window in windows if window["owner_pid"] == foreground_pid]
    if not foreground or any(identifiers.index(window["window_id"]) >= cover_index for window in foreground):
        raise UnsafeDesktop("The cover is not below every visible window of the unchanged user foreground app")
    if any(overlaps(measured_cover, rect_from_record(window) or ()) for window in foreground):
        raise UnsafeDesktop("The cover intersects a visible user foreground window")
    if any(overlaps(measured_target, rect_from_record(window) or ()) for window in windows[:cover_index]):
        raise UnsafeDesktop("A visible window ahead of the cover overlaps the covered Chrome target")


def marker_html() -> bytes:
    return b"""<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>
<title>MacControl disposable Chrome marker</title>
<style>html,body{margin:0;width:100%;height:100%;overflow:hidden}body{font:24px -apple-system,BlinkMacSystemFont,sans-serif}
#marker{position:absolute;left:18px;top:18px;color:white;text-shadow:0 1px 2px #000}</style>
<div id=marker>loading local marker</div><script>
const colors={before:'#1270aa',after:'#df4c1d'};let revision=0;
async function poll(){try{const r=await fetch('/api/marker',{cache:'no-store'});const s=await r.json();
if(s.revision!==revision||document.body.dataset.marker!==s.marker){revision=s.revision;document.body.dataset.marker=s.marker;
document.body.style.backgroundColor=colors[s.marker]||'#777';document.getElementById('marker').textContent='MacControl marker '+s.marker+' / '+revision;
await fetch('/api/ack',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(s)});}}
catch(_){}setTimeout(poll,120)}poll();
</script>"""


class MarkerState:
    def __init__(self) -> None:
        self.lock = threading.RLock()
        self.marker = "before"
        self.revision = 1
        self.acknowledged_revision = 0
        self.acknowledged_marker: str | None = None

    def snapshot(self) -> dict[str, Any]:
        with self.lock:
            return {"marker": self.marker, "revision": self.revision}

    def update(self, marker: str) -> dict[str, Any]:
        if marker not in MARKER_COLORS:
            raise ValueError("unknown_marker")
        with self.lock:
            self.marker = marker
            self.revision += 1
            self.acknowledged_marker = None
            return {"marker": self.marker, "revision": self.revision}

    def acknowledge(self, payload: dict[str, Any]) -> bool:
        with self.lock:
            revision = payload.get("revision")
            if type(revision) is not int or payload.get("marker") != self.marker \
                    or revision != self.revision:
                return False
            self.acknowledged_marker = self.marker
            self.acknowledged_revision = self.revision
            return True

    def is_acknowledged(self, state: dict[str, Any]) -> bool:
        with self.lock:
            return self.acknowledged_marker == state["marker"] \
                and self.acknowledged_revision == state["revision"]


class MarkerHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self) -> None:
        self.state = MarkerState()
        super().__init__(("127.0.0.1", 0), MarkerHTTPHandler)


class MarkerHTTPHandler(BaseHTTPRequestHandler):
    server: MarkerHTTPServer

    def do_GET(self) -> None:
        path = urlsplit(self.path).path
        if path in {"/", "/index.html"}:
            content = marker_html()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(content)))
            self.end_headers()
            self.wfile.write(content)
            return
        if path == "/api/marker":
            self._json(200, self.server.state.snapshot())
            return
        self._json(404, {"error": "not_found"})

    def do_POST(self) -> None:
        if urlsplit(self.path).path != "/api/ack":
            self._json(404, {"error": "not_found"})
            return
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if size < 0 or size > 1024:
                raise ValueError("invalid_content_length")
            payload = json.loads(self.rfile.read(size).decode("utf-8"))
            if not isinstance(payload, dict):
                raise ValueError("invalid_payload")
        except (ValueError, UnicodeDecodeError, json.JSONDecodeError):
            self._json(400, {"error": "invalid_payload"})
            return
        accepted = self.server.state.acknowledge(payload)
        self._json(200 if accepted else 409, {"acknowledged": accepted})

    def log_message(self, _format: str, *_args: Any) -> None:
        return

    def _json(self, status: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, sort_keys=True).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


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

    @waits_for_approval
    def request(self, method: str, params: dict[str, Any] | None = None, timeout: float = 40) -> dict[str, Any]:
        self.next_id += 1
        request_id = self.next_id
        message: dict[str, Any] = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        assert self.process.stdin is not None
        self.process.stdin.write(json.dumps(message) + "\n")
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

    def close(self) -> bool:
        graceful = True
        try:
            if self.process.stdin is not None:
                self.process.stdin.close()
            self.process.wait(timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            graceful = False
            self.process.kill()
            self.process.wait(timeout=5)
        self.selector.close()
        if self.process.stdout is not None:
            self.process.stdout.close()
        return graceful and self.process.returncode == 0


def require_success(mcp: MCPStdio, name: str, arguments: dict[str, Any], timeout: float = 60) -> dict[str, Any]:
    result, error, _content = mcp.call(name, arguments, timeout)
    if error is not None:
        raise AssertionError(f"{name} failed: {error.get('code')}: {error.get('message')}")
    assert result is not None
    return result


def is_operation_prompt_unavailable(error: Any) -> bool:
    return isinstance(error, dict) and error.get("code") == "SETUP_PROBLEM" \
        and error.get("message") == OPERATION_PROMPT_UNAVAILABLE


def require_preflight_app_list(mcp: MCPStdio) -> dict[str, Any]:
    result, error, _content = mcp.call("mac_list_apps", {})
    if error is not None:
        if is_operation_prompt_unavailable(error):
            raise unittest.SkipTest(
                f"mac_list_apps preflight could not show its operation prompt; Chrome was not launched: "
                f"{OPERATION_PROMPT_UNAVAILABLE}"
            )
        if not isinstance(error, dict) or not isinstance(error.get("code"), str) \
                or not isinstance(error.get("message"), str):
            raise AssertionError(f"mac_list_apps returned a malformed MCP error: {error!r}")
        raise AssertionError(f"mac_list_apps failed: {error['code']}: {error['message']}")
    if not isinstance(result, dict):
        raise AssertionError("mac_list_apps returned no structured result")
    return result


def assert_front_guard(mcp: MCPStdio, helper: Path, baseline: dict[str, Any]) -> dict[str, Any]:
    status = require_success(mcp, "mac_status", {})
    apps = require_success(mcp, "mac_list_apps", {}).get("apps")
    if not isinstance(apps, list):
        raise UnsafeDesktop("mac_list_apps returned no app list")
    assert_user_identity_unchanged(baseline, status, apps)
    report = read_helper_json(helper, "--snapshot")
    assert_snapshot_identity(report, baseline)
    return report


def read_helper_json(helper: Path, *arguments: str, input_bytes: bytes | None = None) -> dict[str, Any]:
    result = subprocess.run([str(helper), *arguments], input=input_bytes, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, check=False, timeout=30)
    try:
        payload = json.loads(result.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise UnsafeDesktop("The native WindowServer helper returned invalid JSON") from None
    if not isinstance(payload, dict):
        raise UnsafeDesktop("The native WindowServer helper returned a malformed report")
    if result.returncode != 0 and payload.get("complete") is not False and payload.get("ok") is not False:
        raise UnsafeDesktop(f"The native helper failed with exit status {result.returncode}")
    return payload


def assert_snapshot_identity(report: dict[str, Any], baseline: dict[str, Any]) -> None:
    validate_desktop_report(report)
    if report.get("frontmost_pid") != baseline["pid"] \
            or report.get("frontmost_bundle_id") != baseline["bundle_id"]:
        raise UnsafeDesktop("Independent AppKit frontmost readback disagrees with the baseline")
    cursor = report.get("cursor")
    if not isinstance(cursor, dict) or not same_point(
            (float(cursor.get("x", math.nan)), float(cursor.get("y", math.nan))), baseline["cursor"]):
        raise UnsafeDesktop("Independent hardware cursor readback changed")


def build_helper(folder: Path) -> Path:
    executable = folder / "chromium-occlusion-cover-fixture"
    cache = folder / "swift-module-cache"
    folder.mkdir(mode=0o700, parents=False, exist_ok=False)
    cache.mkdir()
    developer_dir = os.environ.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-module-cache-path", str(cache), "-parse-as-library",
         "-framework", "AppKit", "-framework", "CoreGraphics", "-framework", "ImageIO",
         str(FIXTURE_SOURCE), "-o", str(executable)],
        cwd=ROOT, env={**os.environ, "DEVELOPER_DIR": developer_dir}, check=True,
    )
    return executable


def read_processes() -> list[tuple[int, str]]:
    result = subprocess.run(["/bin/ps", "-axww", "-o", "pid=,command="],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True, text=True)
    rows: list[tuple[int, str]] = []
    for line in result.stdout.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        fields = stripped.split(None, 1)
        if len(fields) != 2:
            raise RuntimeError("ps returned a malformed process row; profile cleanup cannot be guaranteed")
        try:
            pid = int(fields[0])
        except ValueError:
            raise RuntimeError("ps returned a non-numeric process ID; profile cleanup cannot be guaranteed") from None
        rows.append((pid, fields[1]))
    return rows


def path_spellings(path: Path) -> tuple[str, ...]:
    """Return the normalized argv spelling and its filesystem-resolved alias."""
    lexical = os.path.abspath(os.fspath(path))
    resolved = str(path.resolve(strict=False))
    return tuple(dict.fromkeys((lexical, resolved)))


def _raw_user_data_dir_match(command: str, profile_spellings: tuple[str, ...]) -> bool:
    """Recognize an exact profile option even when ps leaves argv paths with spaces unquoted."""
    flag = "--user-data-dir"
    search_from = 0
    while True:
        index = command.find(flag, search_from)
        if index < 0:
            return False
        search_from = index + len(flag)
        if index and not (command[index - 1].isspace() or command[index - 1] in "\"'"):
            continue

        value_start = search_from
        if value_start < len(command) and command[value_start] == "=":
            value_start += 1
        elif value_start < len(command) and command[value_start].isspace():
            while value_start < len(command) and command[value_start].isspace():
                value_start += 1
        else:
            continue

        if value_start < len(command) and command[value_start] in "\"'":
            value_start += 1
        for spelling in profile_spellings:
            if not command.startswith(spelling, value_start):
                continue
            end = value_start + len(spelling)
            if end == len(command) or command[end].isspace() or command[end] in "\"'":
                return True


def _user_data_dir_values(arguments: list[str]) -> list[str]:
    values: list[str] = []
    index = 0
    while index < len(arguments):
        argument = arguments[index]
        if argument.startswith("--user-data-dir="):
            values.append(argument.split("=", 1)[1])
        elif argument == "--user-data-dir":
            if index + 1 >= len(arguments):
                raise RuntimeError("A process using the test profile has an incomplete user-data-dir flag")
            index += 1
            values.append(arguments[index])
        index += 1
    return values


def profile_processes(profile: Path) -> list[tuple[int, str, list[str]]]:
    expected_spellings = path_spellings(profile)
    matches = []
    for pid, command in read_processes():
        try:
            arguments = shlex.split(command)
        except ValueError:
            if _raw_user_data_dir_match(command, expected_spellings):
                raise RuntimeError("A process using the test profile had unparseable arguments") from None
            continue
        values = _user_data_dir_values(arguments)
        exact_argument = any(value in expected_spellings for value in values)
        raw_argument = _raw_user_data_dir_match(command, expected_spellings)
        if not exact_argument and not raw_argument:
            continue
        if len(values) > 1:
            raise RuntimeError("A process using the test profile has ambiguous user-data-dir flags")
        if not values:
            raise RuntimeError("A process mentioned the test profile without a parseable user-data-dir flag")
        matches.append((pid, command, arguments))
    return matches


def is_chrome_executable(command: str, arguments: list[str], executable: Path) -> bool:
    expected_spellings = path_spellings(executable)
    if arguments and arguments[0] in expected_spellings:
        return True
    for expected in expected_spellings:
        if command == expected:
            return True
        if command.startswith(expected) and len(command) > len(expected) \
                and command[len(expected)].isspace():
            return True
    return False


def browser_profile_processes(profile: Path) -> list[tuple[int, str, list[str]]]:
    browsers = []
    for process in profile_processes(profile):
        _pid, _command, arguments = process
        if not any(argument.startswith("--type=") for argument in arguments) \
                and is_chrome_executable(_command, arguments, CHROME_EXECUTABLE):
            browsers.append(process)
    return browsers


def wait_until(predicate, timeout: float, description: str, interval: float = 0.15,
               fatal_errors: tuple[type[Exception], ...] = ()):
    deadline = time.monotonic() + timeout
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except fatal_errors:
            raise
        except (UnsafeDesktop, OSError, RuntimeError) as error:
            last_error = error
        time.sleep(interval)
    detail = f": {last_error}" if last_error else ""
    raise TimeoutError(f"Timed out waiting for {description}{detail}")


def wait_for_marker_ack(server: MarkerHTTPServer, marker: str, timeout: float = 20) -> dict[str, Any]:
    expected = server.state.snapshot()
    if expected["marker"] != marker:
        raise AssertionError("Marker state changed unexpectedly while waiting for its page acknowledgement")
    return wait_until(lambda: expected if server.state.is_acknowledged(expected) else None,
                      timeout, f"Chrome page acknowledgement for marker {marker}")


def start_marker_server() -> tuple[MarkerHTTPServer, threading.Thread, str]:
    server = MarkerHTTPServer()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    host, port = server.server_address[:2]
    return server, thread, f"http://{host}:{port}/index.html?nonce={uuid.uuid4().hex}"


def call_json(url: str, payload: dict[str, Any] | None = None, timeout: float = 5) -> dict[str, Any]:
    request = Request(url, data=json.dumps(payload).encode() if payload is not None else None,
                      headers={"Content-Type": "application/json"} if payload is not None else {},
                      method="POST" if payload is not None else "GET")
    with urlopen(request, timeout=timeout) as response:
        result = json.load(response)
    if not isinstance(result, dict):
        raise AssertionError("Loopback marker endpoint returned a non-object response")
    return result


def wait_for_http_marker(server: MarkerHTTPServer, marker: str, timeout: float = 20) -> dict[str, Any]:
    return wait_for_marker_ack(server, marker, timeout)


def parse_capture(mcp: MCPStdio, browser_pid: int, window_id: int,
                  keep_alive: bool, previous_screenshot_id: str | None = None) \
        -> tuple[dict[str, Any], bytes]:
    result, error, content = mcp.call("mac_computer_use", {
        "app": CHROME_BUNDLE_ID, "pid": browser_pid, "action": "screenshot", "background": True,
        "window_id": window_id, "full_resolution": True,
        "keep_alive_when_occluded": keep_alive,
    }, timeout=70)
    if error is not None:
        if "pid" in str(error.get("message", "")).lower() and "unknown" in str(error.get("message", "")).lower():
            raise unittest.SkipTest("The selected MCP server does not yet accept exact-PID routing")
        raise AssertionError(f"Exact-PID Chrome screenshot failed: {error.get('code')}: {error.get('message')}")
    if not isinstance(result, dict):
        raise AssertionError("mac_computer_use returned no structured Chrome screenshot metadata")
    if result.get("bundle_id") != CHROME_BUNDLE_ID or result.get("pid") != browser_pid \
            or result.get("window_id") != window_id or result.get("background") is not True \
            or result.get("full_resolution") is not True or result.get("mode") != "background_window":
        raise AssertionError("mac_computer_use did not preserve the exact Chrome PID/window/native background mode")
    screenshot_id = result.get("screenshot_id")
    if not isinstance(screenshot_id, str) or not screenshot_id or screenshot_id == previous_screenshot_id:
        raise AssertionError("mac_computer_use did not return a fresh screenshot_id")
    blocks = [item for item in content if isinstance(item, dict) and item.get("type") == "image"]
    if len(blocks) != 1 or blocks[0].get("mimeType") != "image/jpeg" \
            or not isinstance(blocks[0].get("data"), str):
        raise AssertionError("mac_computer_use did not return exactly one JPEG image")
    try:
        import base64
        import binascii
        image = base64.b64decode(blocks[0]["data"], validate=True)
    except (ValueError, binascii.Error):
        raise AssertionError("Chrome screenshot returned invalid base64 JPEG bytes") from None
    if len(image) < 4 or image[:2] != b"\xff\xd8" or image[-2:] != b"\xff\xd9":
        raise AssertionError("Chrome screenshot returned an invalid JPEG")
    if keep_alive:
        outcome = result.get("occlusion_keep_alive")
        if not isinstance(outcome, dict):
            raise AssertionError("Initial screenshot omitted the keep-alive registration result")
        if outcome.get("status") not in {"enabled", "already_enabled"}:
            reason = outcome.get("reason") or outcome.get("status") or "unknown"
            raise unittest.SkipTest(f"Runtime keep-alive could not be armed for the exact Chrome window: {reason}")
    return result, image


def verify_marker_pixels(helper: Path, image: bytes, marker: str) -> dict[str, Any]:
    if marker not in MARKER_COLORS:
        raise ValueError("unknown marker")
    report = read_helper_json(helper, "--verify-marker", marker, input_bytes=image)
    if report.get("valid") is not True:
        raise AssertionError(f"Native ImageIO marker pixel check failed for {marker}: {report!r}")
    expected = MARKER_COLORS[marker]
    actual = report.get("sampled_rgb")
    if not isinstance(actual, list) or len(actual) != 3 \
            or any(type(value) is not int for value in actual) \
            or max(abs(actual[index] - expected[index]) for index in range(3)) > 34:
        raise AssertionError(f"Screenshot center did not show the known {marker} page marker: {report!r}")
    return report


def read_keepalive_journal_path() -> Path:
    darwin_temp_key = os.confstr_names.get("CS_DARWIN_USER_TEMP_DIR") if hasattr(os, "confstr_names") else None
    if darwin_temp_key is not None and hasattr(os, "confstr"):
        try:
            folder = os.confstr(darwin_temp_key)
            if folder:
                return Path(folder) / "mac-control-occlusion-keepalive-state.json"
        except (OSError, ValueError):
            pass
    return Path(tempfile.gettempdir()) / "mac-control-occlusion-keepalive-state.json"


def journal_contains_target(path: Path, pid: int, window_id: int) -> bool:
    if not path.exists():
        return False
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise RuntimeError(f"Could not read the keep-alive restoration journal: {error}") from None
    target = payload.get("target") if isinstance(payload, dict) else None
    return isinstance(target, dict) and target.get("pid") == pid and target.get("windowID") == window_id


def terminate_profile_processes(profile: Path, timeout: float = 12) -> None:
    deadline = time.monotonic() + timeout
    while True:
        matches = profile_processes(profile)
        if not matches:
            return
        for pid, _command, _arguments in matches:
            # Re-read immediately before signaling. This profile path is created uniquely by this test.
            current = {item[0] for item in profile_processes(profile)}
            if pid in current:
                try:
                    os.kill(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
        if time.monotonic() >= deadline:
            break
        time.sleep(0.2)
    for pid, _command, _arguments in profile_processes(profile):
        current = {item[0] for item in profile_processes(profile)}
        if pid in current:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
    final_deadline = time.monotonic() + 5
    while time.monotonic() < final_deadline and profile_processes(profile):
        time.sleep(0.2)
    if profile_processes(profile):
        raise RuntimeError("At least one Chrome process still references the unique test profile")


def cleanup_chrome_profile(profile: Path, *, before_cleanup=None, after_cleanup=None,
                           profile_was_created: bool = True) -> list[str]:
    """Check foreground state around cleanup, but always target matching disposable-profile PIDs."""
    errors: list[str] = []
    if before_cleanup is not None:
        try:
            before_cleanup()
        except Exception as error:
            errors.append(f"foreground or cursor changed before Chrome cleanup: {error}")
    if profile_was_created or profile.exists():
        try:
            terminate_profile_processes(profile)
        except Exception as error:
            errors.append(f"Chrome profile cleanup failed: {error}")
    else:
        try:
            profile.parent.rmdir()
        except FileNotFoundError:
            pass
        except OSError as error:
            if profile.parent.exists():
                errors.append(f"empty temporary test directory cleanup failed: {error}")
    if after_cleanup is not None:
        try:
            after_cleanup()
        except Exception as error:
            errors.append(f"foreground or cursor changed after Chrome cleanup: {error}")
    return errors


def read_bundle_id(app_path: Path) -> str:
    try:
        with (app_path / "Contents" / "Info.plist").open("rb") as stream:
            bundle_id = plistlib.load(stream).get("CFBundleIdentifier")
    except (OSError, plistlib.InvalidFileException):
        return ""
    return bundle_id if isinstance(bundle_id, str) else ""


def cover_command(command_path: Path, identifier: str, action: str, **values: Any) -> None:
    temporary_path = command_path.with_name(command_path.name + ".tmp")
    temporary_path.write_text(json.dumps({"id": identifier, "action": action, **values}), encoding="utf-8")
    temporary_path.replace(command_path)


def read_cover_result(result_path: Path, identifier: str) -> dict[str, Any] | None:
    try:
        report = json.loads(result_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        return None
    if not isinstance(report, dict) or report.get("id") != identifier:
        return None
    return report


@dataclass
class CoverProcess:
    process: subprocess.Popen
    command_path: Path
    result_path: Path
    counter: int = 0

    def command(self, action: str, **values: Any) -> dict[str, Any]:
        self.counter += 1
        identifier = f"{self.counter}-{uuid.uuid4().hex}"
        cover_command(self.command_path, identifier, action, **values)
        report = wait_until(lambda: read_cover_result(self.result_path, identifier), 8,
                            f"native cover {action} command")
        if report.get("ok") is not True:
            raise UnsafeDesktop(f"Native cover {action} failed: {report.get('reason') or 'unknown'}")
        return report

    def close(self) -> None:
        if self.process.poll() is None:
            try:
                self.command("uncover")
                self.command("exit")
                self.process.wait(timeout=6)
            except (OSError, RuntimeError, TimeoutError, UnsafeDesktop, subprocess.TimeoutExpired):
                self.process.terminate()
                try:
                    self.process.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait(timeout=3)


class ChromiumOcclusionContracts(unittest.TestCase):
    def test_preflight_skips_only_the_known_unavailable_operation_prompt_error(self) -> None:
        class FakeMCP:
            def __init__(self, error: Any):
                self.error = error
                self.calls: list[tuple[str, dict[str, Any]]] = []

            def call(self, name: str, arguments: dict[str, Any], _timeout: float = 60):
                self.calls.append((name, arguments))
                return None, self.error, []

        prompt_error = {"code": "SETUP_PROBLEM", "message": OPERATION_PROMPT_UNAVAILABLE}
        prompt_mcp = FakeMCP(prompt_error)
        with self.assertRaisesRegex(unittest.SkipTest, "Chrome was not launched"):
            require_preflight_app_list(prompt_mcp)  # type: ignore[arg-type]
        self.assertEqual(prompt_mcp.calls, [("mac_list_apps", {})])

        for other_error in (
                {"code": "SETUP_PROBLEM", "message": "A different setup problem"},
                {"code": "PERMISSION_DENIED", "message": OPERATION_PROMPT_UNAVAILABLE},
                {"message": OPERATION_PROMPT_UNAVAILABLE},
                "malformed MCP error"):
            with self.subTest(error=other_error):
                with self.assertRaises(AssertionError):
                    require_preflight_app_list(FakeMCP(other_error))  # type: ignore[arg-type]

    def test_uncreated_profile_cleanup_skips_process_enumeration_and_removes_only_empty_root(self) -> None:
        with tempfile.TemporaryDirectory(prefix=PROFILE_ROOT_PREFIX) as empty_name:
            empty_root = Path(empty_name)
            absent_profile = empty_root / "profile"
            with patch(__name__ + ".read_processes", side_effect=AssertionError("ps must not run")) as read:
                errors = cleanup_chrome_profile(absent_profile, profile_was_created=False)
            self.assertEqual(errors, [])
            self.assertFalse(empty_root.exists())
            read.assert_not_called()

        with tempfile.TemporaryDirectory(prefix=PROFILE_ROOT_PREFIX) as nonempty_name:
            nonempty_root = Path(nonempty_name)
            sentinel = nonempty_root / "preserve-me"
            sentinel.write_text("fixture", encoding="utf-8")
            with patch(__name__ + ".read_processes", side_effect=AssertionError("ps must not run")) as read:
                errors = cleanup_chrome_profile(nonempty_root / "profile", profile_was_created=False)
            self.assertEqual(len(errors), 1)
            self.assertIn("empty temporary test directory cleanup failed", errors[0])
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "fixture")
            read.assert_not_called()

    def test_profile_path_and_network_restricting_flags_are_isolated(self) -> None:
        with tempfile.TemporaryDirectory(prefix=PROFILE_ROOT_PREFIX) as root_name:
            root = Path(root_name)
            profile = root / "profile"
            fake_home = root.parent / f"unrelated-home-{uuid.uuid4().hex}"
            self.assertTrue(profile_is_isolated(profile, root, home=fake_home))
            self.assertFalse(profile_is_isolated(
                Path.home() / "Library/Application Support/Google/Chrome", root, home=fake_home))
            args = chrome_arguments(profile, "http://127.0.0.1:45001/index.html", (20, 40))
            self.assertIn(f"--user-data-dir={profile}", args)
            for flag in ("--disable-sync", "--disable-extensions", "--disable-background-networking"):
                self.assertIn(flag, args)
            self.assertTrue(any(item.startswith("--app=http://127.0.0.1:") for item in args))
            self.assertFalse(any("google.com" in item or "https://" in item for item in args))

    def test_live_profile_guard_rejects_tmpdir_nested_under_real_home(self) -> None:
        home = Path.home()
        temporary_base = home / ".build" / "tmp"
        run_root = temporary_base / f"{PROFILE_ROOT_PREFIX}home-tmp-{uuid.uuid4().hex}"
        profile = run_root / "profile"
        fake_home = temporary_base / f"unrelated-home-{uuid.uuid4().hex}"
        self.assertTrue(temporary_base.resolve(strict=False).is_relative_to(home.resolve(strict=False)))

        with patch(__name__ + ".tempfile.gettempdir", return_value=str(temporary_base)):
            self.assertFalse(profile_is_isolated(profile, run_root, home=home))
            self.assertTrue(profile_is_isolated(profile, run_root, home=fake_home))

    def test_chrome_process_discovery_handles_unquoted_executable_spaces_and_profile_symlinks(self) -> None:
        with tempfile.TemporaryDirectory(prefix="chromium-process-shape-") as root_name:
            root = Path(root_name)
            canonical_folders = root / "private" / "var" / "folders"
            canonical_run_root = canonical_folders / "fixture" / "T" / "maccontrol-chrome-occlusion-i75xt9gb"
            canonical_run_root.mkdir(parents=True)
            alias_var = root / "var"
            alias_var.mkdir()
            (alias_var / "folders").symlink_to(canonical_folders, target_is_directory=True)
            profile = alias_var / "folders" / "fixture" / "T" \
                / "maccontrol-chrome-occlusion-i75xt9gb" / "profile"
            profile.mkdir()
            self.assertNotEqual(str(profile), str(profile.resolve()))

            unquoted_chrome = (
                f"{CHROME_EXECUTABLE} --user-data-dir={profile} --no-first-run"
            )
            quoted_renderer = (
                f'"{CHROME_EXECUTABLE}" --type=renderer --user-data-dir "{profile}"'
            )
            adjacent_profile = profile.with_name("profile-extra")
            near_miss = f"{CHROME_EXECUTABLE} --user-data-dir={adjacent_profile}"
            rows = [(9471, unquoted_chrome), (9472, quoted_renderer), (9473, near_miss)]
            with patch(__name__ + ".read_processes", return_value=rows):
                matches = profile_processes(profile)
                browsers = browser_profile_processes(profile)

            self.assertEqual([pid for pid, _command, _args in matches], [9471, 9472])
            self.assertEqual([pid for pid, _command, _args in browsers], [9471])
            self.assertTrue(is_chrome_executable(unquoted_chrome, shlex.split(unquoted_chrome), CHROME_EXECUTABLE))

    def test_chrome_activation_during_background_wait_aborts_immediately(self) -> None:
        baseline = {"pid": 101, "bundle_id": "com.example.front", "name": "Front", "cursor": (10.0, 20.0)}
        desktop = {"complete": True, "frontmost_pid": 9471, "frontmost_bundle_id": CHROME_BUNDLE_ID,
                   "cursor": {"x": 10.0, "y": 20.0}, "windows": [],
                   "displays": [{"x": 0, "y": 0, "width": 100, "height": 100,
                                 "appkit_x": 0, "appkit_y": 0, "appkit_width": 100, "appkit_height": 100,
                                 "visible_appkit_x": 0, "visible_appkit_y": 0,
                                 "visible_appkit_width": 100, "visible_appkit_height": 100}]}
        checks = 0

        def guarded_discovery():
            nonlocal checks
            checks += 1
            assert_snapshot_identity(desktop, baseline)
            return None

        with self.assertRaisesRegex(UnsafeDesktop, "frontmost readback"):
            wait_until(guarded_discovery, 25, "the unique background Chrome PID",
                       interval=0.01, fatal_errors=(UnsafeDesktop,))
        self.assertEqual(checks, 1)

    def test_cleanup_runs_after_discovery_and_foreground_failures(self) -> None:
        with tempfile.TemporaryDirectory(prefix=PROFILE_ROOT_PREFIX) as root_name:
            run_root = Path(root_name)
            profile = run_root / "profile"
            profile.mkdir()
            command = f"{CHROME_EXECUTABLE} --user-data-dir={profile} --no-first-run"
            renderer = f"{CHROME_EXECUTABLE} --type=renderer --user-data-dir={profile}"
            other_profile = profile.with_name("profile-other")
            unrelated = f"{CHROME_EXECUTABLE} --user-data-dir={other_profile}"
            rows = [(9471, command), (9472, renderer), (9473, unrelated)]
            alive = {9471, 9472, 9473}
            signaled: list[tuple[int, int]] = []

            def fake_read_processes():
                return [row for row in rows if row[0] in alive]

            def fake_kill(pid: int, sig: int) -> None:
                signaled.append((pid, sig))
                if pid not in alive:
                    raise ProcessLookupError(pid)
                if sig == signal.SIGTERM:
                    alive.remove(pid)

            baseline = {"pid": 101, "bundle_id": "com.example.front", "cursor": (10.0, 20.0)}
            chrome_foreground = {"complete": True, "frontmost_pid": 9471,
                                 "frontmost_bundle_id": CHROME_BUNDLE_ID, "cursor": {"x": 10.0, "y": 20.0},
                                 "windows": [], "displays": [{
                                     "x": 0, "y": 0, "width": 100, "height": 100,
                                     "appkit_x": 0, "appkit_y": 0, "appkit_width": 100, "appkit_height": 100,
                                     "visible_appkit_x": 0, "visible_appkit_y": 0,
                                     "visible_appkit_width": 100, "visible_appkit_height": 100,
                                 }]}

            def verify_original_foreground():
                assert_snapshot_identity(chrome_foreground, baseline)

            # The process identity is the exact profile argument, even if its directory disappeared.
            profile.rmdir()
            with patch(__name__ + ".read_processes", side_effect=fake_read_processes), \
                    patch(__name__ + ".os.kill", side_effect=fake_kill):
                with patch(__name__ + ".browser_profile_processes", return_value=[]):
                    with self.assertRaisesRegex(TimeoutError, "unique background Chrome PID"):
                        wait_until(lambda: browser_profile_processes(profile) or None, 0.001,
                                   "the unique background Chrome PID", interval=0)
                errors = cleanup_chrome_profile(
                    profile, before_cleanup=verify_original_foreground,
                    after_cleanup=verify_original_foreground)

            self.assertEqual(alive, {9473})
            self.assertEqual(signaled, [(9471, signal.SIGTERM), (9472, signal.SIGTERM)])
            self.assertEqual(len(errors), 2)
            self.assertIn("before Chrome cleanup", errors[0])
            self.assertIn("after Chrome cleanup", errors[1])

    def test_foreground_guard_detects_pid_bundle_and_cursor_changes(self) -> None:
        baseline = {"pid": 101, "bundle_id": "com.example.front", "name": "Front", "cursor": (10.0, 20.0)}
        status = {"frontmost_bundle_id": "com.example.front", "frontmost_app": "Front",
                  "cursor_display": {"x": 10.0, "y": 20.0}}
        apps = [{"pid": 101, "bundle_id": "com.example.front", "active": True}]
        assert_user_identity_unchanged(baseline, status, apps)
        desktop = {"complete": True, "frontmost_pid": 101, "frontmost_bundle_id": "com.example.front",
                   "cursor": {"x": 10.0, "y": 20.0}, "windows": [],
                   "displays": [{"x": 0, "y": 0, "width": 100, "height": 100,
                                 "appkit_x": 0, "appkit_y": 0, "appkit_width": 100, "appkit_height": 100,
                                 "visible_appkit_x": 0, "visible_appkit_y": 0,
                                 "visible_appkit_width": 100, "visible_appkit_height": 100}]}
        assert_snapshot_identity(desktop, baseline)
        for changed_report in (
                {**desktop, "frontmost_pid": 102},
                {**desktop, "frontmost_bundle_id": "com.example.other"},
                {**desktop, "cursor": {"x": 11.0, "y": 20.0}}):
            with self.assertRaises(UnsafeDesktop):
                assert_snapshot_identity(changed_report, baseline)
        for changed_status, changed_apps in (
                ({**status, "frontmost_bundle_id": "com.example.other"}, apps),
                (status, [{"pid": 102, "bundle_id": "com.example.front", "active": True}]),
                ({**status, "cursor_display": {"x": 11.0, "y": 20.0}}, apps)):
            with self.assertRaises(UnsafeDesktop):
                assert_user_identity_unchanged(baseline, changed_status, changed_apps)

    def test_prelaunch_frame_selection_fails_closed_on_foreground_overlap(self) -> None:
        display = {"display_id": 1, "x": 0, "y": 0, "width": 1800, "height": 1200,
                   "appkit_x": 0, "appkit_y": 0, "appkit_width": 1800, "appkit_height": 1200,
                   "visible_appkit_x": 0, "visible_appkit_y": 0,
                   "visible_appkit_width": 1800, "visible_appkit_height": 1200}
        foreground = {"window_id": 1, "owner_pid": 101, "layer": 0, "alpha": 1.0,
                      "on_screen": True, "x": 0, "y": 0, "width": 400, "height": 400}
        desktop = {"complete": True, "windows": [foreground], "displays": [display],
                   "cursor": {"x": 700, "y": 700}}
        frame, quartz, selected = choose_safe_window_frame(desktop, 101, (700, 700))
        self.assertEqual(frame[2:], (WINDOW_WIDTH, WINDOW_HEIGHT))
        self.assertFalse(overlaps(expanded(quartz), foreground and rect_from_record(foreground)))
        require_prelaunch_slot_clear(desktop, appkit_frame=frame, quartz_frame=quartz,
                                     selected_display_id=selected["display_id"], foreground_pid=101,
                                     baseline_cursor=(700, 700))
        moved_foreground = {**foreground, "x": quartz[0], "y": quartz[1],
                            "width": quartz[2], "height": quartz[3]}
        with self.assertRaisesRegex(UnsafeDesktop, "moved into the selected"):
            require_prelaunch_slot_clear({**desktop, "windows": [moved_foreground]},
                                         appkit_frame=frame, quartz_frame=quartz,
                                         selected_display_id=selected["display_id"], foreground_pid=101,
                                         baseline_cursor=(700, 700))
        full_screen = {**foreground, "x": 0, "y": 0, "width": 1800, "height": 1200}
        with self.assertRaisesRegex(UnsafeDesktop, "Chrome was not launched"):
            choose_safe_window_frame(
                {"complete": True, "windows": [full_screen], "displays": [display]}, 101, (900, 1100))
        with self.assertRaises(UnsafeDesktop):
            choose_safe_window_frame({"complete": False, "windows": [], "displays": []}, 101, (1, 1))

    def test_marker_server_updates_revision_and_accepts_only_current_ack(self) -> None:
        server = MarkerHTTPServer()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            host, port = server.server_address[:2]
            base = f"http://{host}:{port}"
            self.assertEqual(host, "127.0.0.1")
            page = urlopen(base + "/", timeout=3).read().decode("utf-8")
            self.assertIn("fetch('/api/marker'", page)
            self.assertIn("fetch('/api/ack'", page)
            self.assertIn("#1270aa", page)
            self.assertIn("#df4c1d", page)
            before = call_json(base + "/api/marker")
            self.assertEqual(before, {"marker": "before", "revision": 1})
            self.assertFalse(server.state.acknowledge({"marker": "before", "revision": 0}))
            after = server.state.update("after")
            self.assertEqual(after, {"marker": "after", "revision": 2})
            self.assertEqual(call_json(base + "/api/marker"), after)
            self.assertEqual(call_json(base + "/api/ack", after), {"acknowledged": True})
            self.assertTrue(server.state.is_acknowledged(after))
            self.assertFalse(server.state.acknowledge(before))
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)

    def test_cover_proof_requires_opaque_adjacent_window_below_foreground(self) -> None:
        target_frame = (200.0, 200.0, 900.0, 620.0)
        cover_frame = (198.0, 198.0, 904.0, 624.0)
        foreground = {"window_id": 1, "owner_pid": 101, "layer": 0, "alpha": 1.0,
                      "on_screen": True, "x": 0, "y": 0, "width": 150, "height": 150}
        cover = {"window_id": 3, "owner_pid": 303, "layer": 0, "alpha": 1.0,
                 "on_screen": True, "x": cover_frame[0], "y": cover_frame[1],
                 "width": cover_frame[2], "height": cover_frame[3]}
        target = {"window_id": 2, "owner_pid": 202, "layer": 0, "alpha": 1.0,
                  "on_screen": True, "x": target_frame[0], "y": target_frame[1],
                  "width": target_frame[2], "height": target_frame[3]}
        display = {"x": 0, "y": 0, "width": 1600, "height": 1200,
                   "appkit_x": 0, "appkit_y": 0, "appkit_width": 1600, "appkit_height": 1200,
                   "visible_appkit_x": 0, "visible_appkit_y": 0,
                   "visible_appkit_width": 1600, "visible_appkit_height": 1200}
        evidence = {key: True for key in (
            "target_on_screen", "cover_on_screen", "cover_inside_display", "cover_immediately_above_target",
            "foreground_windows_ahead_and_disjoint", "all_windows_ahead_of_cover_clear_of_target",
            "cover_appkit_visible", "cover_appkit_opaque", "cover_appkit_background_is_opaque_black")}
        evidence.update({"target_window_server_owner_pid": 202, "cover_window_server_owner_pid": 303,
                         "target_window_server_layer": 0, "cover_window_server_layer": 0,
                         "cover_window_server_alpha": 1.0, "cover_appkit_alpha": 1.0})
        report = {"ok": True, "complete": True, "target_pid": 202, "target_window_id": 2,
                  "cover_pid": 303, "cover_window_id": 3, "frontmost_pid": 101,
                  "frontmost_bundle_id": "com.example.front", "cursor": {"x": 800, "y": 1000},
                  "target_frame": dict(zip(("x", "y", "width", "height"), target_frame)),
                  "cover_frame": dict(zip(("x", "y", "width", "height"), cover_frame)),
                  "evidence": evidence, "windows": [foreground, cover, target], "displays": [display]}
        validate_cover_proof(report, target_pid=202, target_window_id=2, foreground_pid=101,
                             foreground_bundle_id="com.example.front", baseline_cursor=(800, 1000))
        for bad_report in (
                {**report, "evidence": {**evidence, "cover_appkit_opaque": False}},
                {**report, "windows": [foreground, target, cover]},
                {**report, "windows": [cover, foreground, target]},
                {**report, "evidence": {**evidence, "cover_window_server_alpha": 0.8}}):
            with self.assertRaises(UnsafeDesktop):
                validate_cover_proof(bad_report, target_pid=202, target_window_id=2, foreground_pid=101,
                                     foreground_bundle_id="com.example.front", baseline_cursor=(800, 1000))


class ChromiumOcclusionLiveAcceptance(unittest.TestCase):
    def test_chrome_renders_changed_page_marker_under_a_proven_cover(self) -> None:
        if os.environ.get(GUI_ENV) != "1":
            self.skipTest(f"Live Chrome GUI acceptance is opt-in; set {GUI_ENV}=1")
        if os.uname().sysname != "Darwin":
            self.skipTest("The live WindowServer cover test requires macOS")
        server_value = os.environ.get("MAC_CONTROL_SERVER")
        if not server_value:
            self.fail("Set MAC_CONTROL_SERVER to a freshly built MCP server before opting into this GUI test")
        server_executable = Path(server_value).expanduser().resolve()
        if not server_executable.is_file() or not os.access(server_executable, os.X_OK):
            self.fail("MAC_CONTROL_SERVER must name an executable freshly built MCP server")
        if not CHROME_APP.is_dir() or not CHROME_EXECUTABLE.is_file() \
                or read_bundle_id(CHROME_APP) != CHROME_BUNDLE_ID:
            self.skipTest("Google Chrome.app with bundle ID com.google.Chrome is unavailable")
        if not BUILD_ROOT.is_dir():
            self.skipTest("The project .build directory is missing; refusing to place compiler output elsewhere")

        run_root = Path(tempfile.mkdtemp(prefix=PROFILE_ROOT_PREFIX))
        profile = run_root / "profile"
        build_dir = BUILD_ROOT / f"maccontrol-chromium-occlusion-{uuid.uuid4().hex}"
        helper: Path | None = None
        mcp: MCPStdio | None = None
        marker_server: MarkerHTTPServer | None = None
        marker_thread: threading.Thread | None = None
        browser_pid: int | None = None
        target_window_id: int | None = None
        original: dict[str, Any] | None = None
        cover: CoverProcess | None = None
        server_closed = False
        keepalive_requested = False
        cleanup_errors: list[str] = []
        launched = False
        profile_was_created = False
        try:
            if not profile_is_isolated(profile, run_root):
                raise UnsafeDesktop("Generated Chrome profile path failed the isolated-temp-path guard")
            helper = build_helper(build_dir)
            mcp = MCPStdio(server_executable)
            mcp.request("initialize", {
                "protocolVersion": "2025-11-25", "capabilities": {},
                "clientInfo": {"name": "chromium-occlusion-acceptance", "version": "1"},
            })
            mcp.notify("notifications/initialized")
            status = require_success(mcp, "mac_status", {})
            apps = require_preflight_app_list(mcp).get("apps")
            if not isinstance(apps, list):
                raise AssertionError("mac_list_apps returned no app list")
            original = capture_user_identity(status, apps)
            preexisting_chrome_pids = {
                item.get("pid") for item in apps
                if isinstance(item, dict) and item.get("bundle_id") == CHROME_BUNDLE_ID
                and type(item.get("pid")) is int and item.get("pid", 0) > 0
            }
            baseline_report = read_helper_json(helper, "--snapshot")
            windows, _displays = validate_desktop_report(baseline_report)
            if baseline_report.get("frontmost_pid") != original["pid"] \
                    or baseline_report.get("frontmost_bundle_id") != original["bundle_id"]:
                raise UnsafeDesktop("Independent WindowServer and MCP foreground identities disagree")
            if baseline_report.get("cursor") is None or not same_point(
                    (float(baseline_report["cursor"].get("x", math.nan)),
                     float(baseline_report["cursor"].get("y", math.nan))), original["cursor"]):
                raise UnsafeDesktop("Independent cursor readback did not match mac_status")
            if not any(window["owner_pid"] == original["pid"] for window in windows):
                raise UnsafeDesktop("The unchanged foreground app has no visible WindowServer window to guard")
            appkit_frame, quartz_frame, selected_display = choose_safe_window_frame(
                baseline_report, original["pid"], original["cursor"])

            marker_server, marker_thread, page_url = start_marker_server()
            if not page_url.startswith("http://127.0.0.1:"):
                raise UnsafeDesktop("Marker server did not bind to IPv4 loopback")
            launch_preflight = assert_front_guard(mcp, helper, original)
            require_prelaunch_slot_clear(
                launch_preflight, appkit_frame=appkit_frame, quartz_frame=quartz_frame,
                selected_display_id=int(selected_display["display_id"]),
                foreground_pid=original["pid"], baseline_cursor=original["cursor"])
            self.assertTrue(profile_is_isolated(profile, run_root))
            profile.mkdir(mode=0o700)
            profile_was_created = True
            args = chrome_arguments(profile, page_url, (appkit_frame[0], appkit_frame[1]))
            if not all(flag in args for flag in ("--disable-sync", "--disable-extensions",
                                                  "--disable-background-networking")):
                raise AssertionError("Chrome launch flags do not disable sync, extensions, and background networking")
            # This is the only browser launch path: no activation, default profile, or external URL.
            command = ["/usr/bin/open", "-g", "-n", "-a", str(CHROME_APP), "--args", *args]
            launched = True
            open_result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                         check=False, timeout=15)
            if open_result.returncode != 0:
                raise UnsafeDesktop(f"Background Chrome launch failed with status {open_result.returncode}")

            def discover_browser() -> int | None:
                # Treat a foreground mismatch as terminal during discovery; never wait out the PID timeout.
                assert_front_guard(mcp, helper, original)
                browsers = [pid for pid, _command_line, _process_args in browser_profile_processes(profile)]
                if len(browsers) > 1:
                    raise UnsafeDesktop("More than one browser process owns the unique temporary profile")
                return browsers[0] if browsers else None

            browser_pid = wait_until(lambda: discover_browser(), 25, "the unique background Chrome PID",
                                     interval=0.25, fatal_errors=(UnsafeDesktop,))
            if browser_pid in preexisting_chrome_pids:
                raise UnsafeDesktop("The isolated profile resolved to a pre-existing Chrome process")
            assert_front_guard(mcp, helper, original)
            wait_for_http_marker(marker_server, "before", timeout=25)
            desktop = assert_front_guard(mcp, helper, original)
            target_window_id, target_frame = require_initial_window_uncovered(
                desktop, browser_pid, original["pid"])
            before_capture_desktop = assert_front_guard(mcp, helper, original)
            exact_id, exact_frame = require_initial_window_uncovered(
                before_capture_desktop, browser_pid, original["pid"])
            if exact_id != target_window_id or not contains(expanded(target_frame, 0.75), exact_frame) \
                    or not contains(expanded(exact_frame, 0.75), target_frame):
                raise UnsafeDesktop("Chrome window identity or geometry changed before the initial screenshot")
            keepalive_requested = True
            initial, initial_image = parse_capture(mcp, browser_pid, target_window_id, True)
            if initial.get("foreground_changed") is not False:
                raise UnsafeDesktop("mac_computer_use reported a foreground change during initial capture")
            assert_front_guard(mcp, helper, original)
            verify_marker_pixels(helper, initial_image, "before")
            frame = initial.get("presentation_frame")
            if not isinstance(frame, dict) or not all(finite_number(frame.get(key)) for key in
                                                        ("x", "y", "width", "height")):
                raise AssertionError("Initial screenshot omitted its native presentation frame")
            actual_frame = tuple(float(frame[key]) for key in ("x", "y", "width", "height"))
            if not rectangles_close(target_frame, actual_frame, tolerance=0.75):
                raise AssertionError("Initial screenshot presentation bounds disagreed with WindowServer")
            capture_display = display_for_frame(desktop["displays"], actual_frame)
            scale_x, scale_y = capture_display.get("scale_x"), capture_display.get("scale_y")
            if not finite_number(scale_x) or not finite_number(scale_y) \
                    or initial.get("width") != round(actual_frame[2] * float(scale_x)) \
                    or initial.get("height") != round(actual_frame[3] * float(scale_y)):
                raise AssertionError("Initial screenshot dimensions did not match the native display pixel scale")

            # The cover fixture is a separate accessory process; it does not activate or obscure the user app.
            command_path, result_path = run_root / "cover-command.json", run_root / "cover-result.json"
            cover_process = subprocess.Popen(
                [str(helper), "--serve", str(command_path), str(result_path)],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            cover = CoverProcess(cover_process, command_path, result_path)
            assert_front_guard(mcp, helper, original)
            covered = cover.command(
                "cover", target_pid=browser_pid, target_window_id=target_window_id,
                foreground_pid=original["pid"], foreground_bundle_id=original["bundle_id"],
                foreground_name=original["name"], expected_cursor={"x": original["cursor"][0],
                                                                     "y": original["cursor"][1]},
            )
            validate_cover_proof(covered, target_pid=browser_pid, target_window_id=target_window_id,
                                 foreground_pid=original["pid"], foreground_bundle_id=original["bundle_id"],
                                 baseline_cursor=original["cursor"])
            assert_front_guard(mcp, helper, original)

            after_state = marker_server.state.update("after")
            wait_for_http_marker(marker_server, "after", timeout=25)
            if call_json(page_url.split("/index.html", 1)[0] + "/api/marker") != after_state:
                raise AssertionError("Local marker server did not read back the exact updated page marker")
            assert_front_guard(mcp, helper, original)
            still_covered = cover.command("prove")
            validate_cover_proof(still_covered, target_pid=browser_pid, target_window_id=target_window_id,
                                 foreground_pid=original["pid"], foreground_bundle_id=original["bundle_id"],
                                 baseline_cursor=original["cursor"])
            assert_front_guard(mcp, helper, original)
            second, second_image = parse_capture(
                mcp, browser_pid, target_window_id, True,
                previous_screenshot_id=initial.get("screenshot_id"))
            if second.get("foreground_changed") is not False:
                raise UnsafeDesktop("mac_computer_use reported a foreground change during covered capture")
            verify_marker_pixels(helper, second_image, "after")
            assert_front_guard(mcp, helper, original)
            final_cover_proof = cover.command("prove")
            validate_cover_proof(final_cover_proof, target_pid=browser_pid, target_window_id=target_window_id,
                                 foreground_pid=original["pid"], foreground_bundle_id=original["bundle_id"],
                                 baseline_cursor=original["cursor"])
            print("PASS: exact-PID Chrome window rendered the changed localhost marker under a proven opaque same-Space cover",
                  flush=True)
        except UnsafeDesktop as error:
            if launched and keepalive_requested:
                self.fail(str(error))
            phase = "after safe background launch but before screenshot/keep-alive effects" if launched \
                else "before Chrome launch"
            self.skipTest(f"Safety preflight refused {phase}: {error}")
        except subprocess.CalledProcessError as error:
            self.skipTest(f"Swift helper could not build in the current Xcode environment: {error}")
        except FileNotFoundError as error:
            self.skipTest(f"Required macOS helper is unavailable: {error}")
        finally:
            if cover is not None:
                if original and mcp and helper and mcp.process.poll() is None:
                    try:
                        assert_front_guard(mcp, helper, original)  # type: ignore[arg-type]
                    except Exception as error:
                        cleanup_errors.append(f"foreground changed before cover cleanup: {error}")
                try:
                    cover.close()
                except Exception as error:
                    cleanup_errors.append(f"cover cleanup failed: {error}")
            helper_process_stopped = cover is None or cover.process.poll() is not None
            if original and mcp and helper and mcp.process.poll() is None:
                try:
                    assert_front_guard(mcp, helper, original)
                except Exception as error:
                    cleanup_errors.append(f"foreground changed after cover cleanup: {error}")
            if mcp is not None:
                try:
                    closed_gracefully = mcp.close()
                    mcp = None
                    server_closed = True
                    if not closed_gracefully and not keepalive_requested:
                        cleanup_errors.append("MCP process did not exit gracefully before any keep-alive attempt")
                except Exception as error:
                    cleanup_errors.append(f"MCP keep-alive session close failed: {error}")
            if keepalive_requested and browser_pid and target_window_id and server_closed:
                try:
                    if journal_contains_target(read_keepalive_journal_path(), browser_pid, target_window_id):
                        cleanup_errors.append("keep-alive recovery journal still references the exact Chrome window after MCP shutdown")
                    else:
                        print("RESTORE: MCP shutdown left no keep-alive recovery record for the exact Chrome window",
                              flush=True)
                except RuntimeError as error:
                    cleanup_errors.append(str(error))
            if helper and original and server_closed:
                before_profile_cleanup = lambda: assert_snapshot_identity(
                    read_helper_json(helper, "--snapshot"), original)
            else:
                before_profile_cleanup = None
            if helper and original:
                after_profile_cleanup = lambda: assert_snapshot_identity(
                    read_helper_json(helper, "--snapshot"), original)
            else:
                after_profile_cleanup = None
            profile_was_created = profile_was_created or profile.exists()
            cleanup_errors.extend(cleanup_chrome_profile(
                profile, before_cleanup=before_profile_cleanup, after_cleanup=after_profile_cleanup,
                profile_was_created=profile_was_created))
            if marker_server is not None:
                try:
                    marker_server.shutdown()
                    marker_server.server_close()
                    if marker_thread is not None:
                        marker_thread.join(timeout=3)
                except Exception as error:
                    cleanup_errors.append(f"localhost marker server cleanup failed: {error}")
            if profile_was_created:
                try:
                    remaining_profile_processes = profile_processes(profile)
                except Exception as error:
                    cleanup_errors.append(f"Could not prove the Chrome profile was unused: {error}")
                    remaining_profile_processes = [(-1, "unknown", [])]
                if not remaining_profile_processes:
                    try:
                        shutil.rmtree(run_root)
                    except OSError as error:
                        cleanup_errors.append(f"temporary test directory cleanup failed: {error}")
                else:
                    cleanup_errors.append(f"left {profile} intact because a Chrome process may still use it")
            if helper_process_stopped and build_dir.exists():
                try:
                    shutil.rmtree(build_dir)
                except OSError as error:
                    cleanup_errors.append(f"temporary Swift helper build cleanup failed: {error}")
            elif build_dir.exists():
                cleanup_errors.append(f"left {build_dir} intact because the native cover helper may still use it")
            if cleanup_errors:
                self.fail("; ".join(cleanup_errors))


if __name__ == "__main__":
    unittest.main(verbosity=2)
