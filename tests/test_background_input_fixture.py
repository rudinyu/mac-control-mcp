"""Opt-in local GUI regression for background window discovery and input.

Run only after a desktop/TCC preflight with:
  MACCONTROL_RUN_BACKGROUND_GUI=1 MAC_CONTROL_SERVER=/path/to/fresh-server \
    python3 tests/test_background_input_fixture.py

For only the short SkyLight event-receipt case, also set MACCONTROL_FIXTURE_SKYLIGHT_ONLY=1.

The fixture is an isolated, uniquely named app in a private temporary .build directory. All input calls name that
bundle and use background mode; screenshot bytes stay in MCP memory and go only to the in-memory pixel verifier.
The custom responder writes a small event receipt into that temporary directory, which is removed at exit.
The default fixture uses a standard key-capable NSWindow. Set MACCONTROL_FIXTURE_WINDOW_MODE=panel to select the
legacy non-activating NSPanel mode for comparison; the end-to-end acceptance still requires real text and Enter receipt.
"""

import base64
import binascii
import json
import math
import os
import plistlib
import selectors
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
FIXTURE_SOURCE = ROOT / "tests" / "BackgroundInputFixture.swift"
LSREGISTER = Path("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")


class MCPStdio:
    def __init__(self, executable):
        self.process = subprocess.Popen(
            [str(executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1,
        )
        self.next_id = 0
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    def request(self, method, params=None, timeout=40):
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


def build_fixture(folder, bundle_id, suffix):
    window_mode = os.environ.get("MACCONTROL_FIXTURE_WINDOW_MODE", "window").strip().lower()
    if window_mode not in {"window", "panel"}:
        raise SystemExit("MACCONTROL_FIXTURE_WINDOW_MODE must be 'window' or 'panel'")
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
        "NSHighResolutionCapable": True,
    }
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
    return require_success(mcp, "mac_ui_tree", {"app": bundle_id, "root": window_ref, "max_depth": 6})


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
                           full_resolution=False, capture_method="auto",
                           tool_name="mac_screenshot_markup"):
    arguments = {"app": bundle_id, "background": True, "window": window_ref}
    if capture_method != "auto":
        arguments["capture_method"] = capture_method
    if tool_name == "mac_screenshot_markup":
        arguments.update({"full_resolution": full_resolution, "ocr": ocr})
        if redactions is not None:
            arguments["redactions"] = redactions
    elif tool_name == "mac_screenshot":
        if ocr or redactions is not None:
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
            or metadata.get("window") != window_ref or metadata.get("full_resolution") is not full_resolution \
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
    for key in ("clicked", "text_visible", "enter_visible"):
        if not isinstance(target.get(key), bool):
            raise AssertionError(f"Pixel-based custom target inspector returned no {key} state")
    return target


def verify_screenshot_marker(executable, app, suffix, metadata, png):
    frame = metadata["window_frame"]
    try:
        result = subprocess.run([str(executable), "--verify-marker", suffix,
                                 str(frame["width"]), str(frame["height"]),
                                 str(metadata["width"]), str(metadata["height"])],
                                cwd=app, input=png, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, check=False, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        raise AssertionError("Synthetic screenshot marker verifier could not run") from None
    if result.returncode != 0:
        raise AssertionError("Synthetic pixel marker did not match the actual screenshot")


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


def wait_fixture_receipt(path, *, mouse_down, mouse_up, clicks, text, enters, focused=None,
                         mcp=None, bundle_id=None, expected_pid=None, timeout=8, settle=0.25):
    expected_counts = {"mouse_down_count": mouse_down, "mouse_up_count": mouse_up,
                       "click_count": clicks, "enter_count": enters}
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
                and actual_text == text and (focused is None or latest.get("focused") is focused)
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


def main():
    if os.environ.get("MACCONTROL_RUN_BACKGROUND_GUI") != "1":
        print("SKIP: set MACCONTROL_RUN_BACKGROUND_GUI=1 after a desktop/TCC preflight")
        return 0
    skylight_only_value = os.environ.get("MACCONTROL_FIXTURE_SKYLIGHT_ONLY", "0")
    if skylight_only_value not in {"0", "1"}:
        raise SystemExit("MACCONTROL_FIXTURE_SKYLIGHT_ONLY must be '0' or '1'")
    skylight_only = skylight_only_value == "1"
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
    bundle_id = f"tw.com.eaman.MacControl.test.backgroundfixture.{suffix}"
    with tempfile.TemporaryDirectory(prefix="background-input-fixture-", dir=BUILD_ROOT) as temp_name:
        folder = Path(temp_name)
        app, fixture_executable = build_fixture(folder, bundle_id, suffix)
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

            # Record a known front app before registering or launching the isolated fixture.
            baseline = require_success(mcp, "mac_status", {})
            if baseline.get("screen_locked") or baseline.get("curtain_state") != "off":
                raise AssertionError("Unlock the Mac and turn off Screen Curtain before this GUI regression")
            if not baseline.get("screen_recording") or not baseline.get("accessibility"):
                raise AssertionError("Screen Recording and Accessibility must already be granted; this test never requests permissions")
            original_bundle = baseline.get("frontmost_bundle_id")
            original_name = baseline.get("frontmost_app")
            if not original_bundle or not original_name or original_bundle == bundle_id:
                raise AssertionError("A known non-fixture foreground app is required before launch")
            progress("desktop permissions and original foreground confirmed")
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
            cold_launch = require_success(mcp, "mac_launch_app", {"bundle_id": bundle_id, "background": True})
            if cold_launch.get("bundle_id") != bundle_id or cold_launch.get("active") is not False:
                raise AssertionError("Cold background launch did not confirm the fixture PID while preserving focus")
            fixture_pid = cold_launch.get("pid")
            if not isinstance(fixture_pid, int):
                raise AssertionError("Cold background launch returned no fixture PID")
            # A second call omits background to verify the default path for an already-running app.
            reused = require_success(mcp, "mac_launch_app", {"bundle_id": bundle_id})
            if reused.get("launched") is not False or reused.get("pid") != fixture_pid or reused.get("active") is not False:
                raise AssertionError("Default background launch did not reuse the same non-active fixture process")
            apps = [item for item in require_success(mcp, "mac_list_apps", {}).get("apps", [])
                    if item.get("bundle_id") == bundle_id]
            if len(apps) != 1 or apps[0].get("pid") != fixture_pid or apps[0].get("active"):
                raise AssertionError("mac_list_apps did not report exactly the background fixture process")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

            title = f"Codex Background Input Fixture {suffix}"
            receipt_path = folder / "fixture-receipt.json"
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
            window_ref = windows[0]["ref"]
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
            field_a = find_ref(mcp, bundle_id, field_a_label, "AXTextField")
            field_b = find_ref(mcp, bundle_id, field_b_label, "AXTextField")
            toggle_ref = find_ref(mcp, bundle_id, f"Codex fixture toggle {suffix}", "AXCheckBox")
            before = window_tree(mcp, bundle_id, window_ref)
            if find_tree_value(before.get("tree"), field_b_label) not in ("", None):
                raise AssertionError("Fixture input B was not empty before the wrong-field check")
            focus_before_set = focused_element(mcp, bundle_id)
            if has_label(focus_before_set, field_b_label):
                raise AssertionError("Input B was focused before the nonfocused-field AX set_value check")
            a_focused_before_set = has_label(focus_before_set, field_a_label)

            # An app-named AX action defaults to background mode. Set field B directly through AX,
            # then read it independently while checking that the foreground process stayed unchanged.
            ax_set = require_success(mcp, "mac_ax_action", {"app": bundle_id, "ref": field_b,
                                                               "action": "set_value", "value": "AX-SET-VALUE"})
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
            pressed_ax = require_success(mcp, "mac_ax_action", {"app": bundle_id, "ref": toggle_ref, "action": "press"})
            if pressed_ax.get("delivered") is not True or pressed_ax.get("verified") is not False:
                raise AssertionError("Direct background AX press did not report AX delivery without inventing state verification")
            checked_tree = window_tree(mcp, bundle_id, window_ref)
            if str(find_tree_value(checked_tree.get("tree"), f"Codex fixture toggle {suffix}")).lower() not in {"1", "true"}:
                raise AssertionError("Independent read-back after direct background AX press did not show the checkbox on")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            unchecked = require_success(mcp, "mac_ax_action", {"app": bundle_id, "ref": toggle_ref, "action": "uncheck"})
            if unchecked.get("delivered") is not True or unchecked.get("verified") is not True:
                raise AssertionError("Direct background AX uncheck did not verify the checkbox state")
            unchecked_tree = window_tree(mcp, bundle_id, window_ref)
            if str(find_tree_value(unchecked_tree.get("tree"), f"Codex fixture toggle {suffix}")).lower() not in {"0", "false"}:
                raise AssertionError("Direct background AX uncheck did not restore the fixture checkbox")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("direct background AX press/read-back and uncheck restoration confirmed")

            # A mismatched expected ref must fail before any event is posted and leave B untouched.
            _, mismatch = mcp.call("mac_type_text", {"app": bundle_id, "background": True,
                                                       "field": field_b, "text": "MUST_NOT_APPEAR"})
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
                typed, type_error = mcp.call("mac_type_text", {"app": bundle_id, "background": True,
                                                                 "field": field_a, "text": "BG-FIXTURE-OK"})
                if type_error is not None:
                    raise AssertionError(f"Focused background field input failed: {type_error.get('code')}: {type_error.get('message')}")
                if typed.get("event_posted") is not True or typed.get("verified") is not True:
                    raise AssertionError("Background text did not produce the expected observable field read-back")
                after_type = window_tree(mcp, bundle_id, window_ref)
                if find_tree_value(after_type.get("tree"), field_a_label) != "BG-FIXTURE-OK":
                    raise AssertionError("Background text did not appear in the focused fixture field")
                assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
                progress("background field text posted and read back")

                pressed, key_error = mcp.call("mac_key", {"app": bundle_id, "background": True,
                                                            "field": field_a, "key": "enter"})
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
                    ("mac_type_text", {"app": bundle_id, "background": True, "field": field_a, "text": "BG-FIXTURE-OK"}),
                    ("mac_key", {"app": bundle_id, "background": True, "field": field_a, "key": "enter"}),
                ):
                    _, error = mcp.call(tool, arguments)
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

            wrong_app_args = {**redacted_args, "app": f"tw.com.eaman.MacControl.test.backgroundfixture.wrong.{suffix}"}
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
            target_window = checkbox_receipt.get("expected_target_rect_window")
            toggle_label = f"Codex fixture toggle {suffix}"
            window_frame = checkbox_capture.get("window_frame")
            if not isinstance(native_toggle_center, dict) or not isinstance(target_window, dict) \
                    or not isinstance(window_frame, dict) \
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
            ax_clicked = require_success(mcp, "mac_mouse", {
                "action": "click", **checkbox_point, "app": bundle_id, "background": True,
                "screenshot_id": checkbox_capture["screenshot_id"]
            })
            cursor_after_ax = cursor_sample(mcp)
            cursor_observations.append(cursor_motion_report(cursor_before_ax, cursor_after_ax))
            if ax_clicked.get("method") != "ax_press" or ax_clicked.get("event_posted") is not False \
                    or ax_clicked.get("delivered") is not True:
                raise AssertionError("Screenshot-coordinate auto mode did not use AXPress on the native checkbox")
            assert_reported_foreground_unchanged(ax_clicked, "Native checkbox AXPress")
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            after_ax_click = window_tree(mcp, bundle_id, window_ref)
            toggle_value = find_tree_value(after_ax_click.get("tree"), toggle_label)
            if str(toggle_value).lower() not in {"1", "true"}:
                raise AssertionError("AXPress did not toggle the native checkbox exactly once")
            await_receipt(mouse_down=2, mouse_up=2, clicks=2, text=unicode_text, enters=1)
            assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
            progress("fixture-derived native checkbox center used AXPress with no mouse events")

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

            def assert_sky_click_refused(arguments, expected_code, label):
                _, error = mcp.call("mac_mouse", arguments)
                if error is None or error.get("code") != expected_code:
                    raise AssertionError(f"{label} was not refused as {expected_code}: {error!r}")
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
            assert_sky_click_refused(sky_base, "STALE_SCREENSHOT",
                                     "SkyLight click using the ID invalidated by a failed capture")
            sky_capture, sky_png = capture_fixture_window(
                mcp, bundle_id, window_ref, capture_method="skylight")
            verify_screenshot_marker(fixture_executable, app, suffix, sky_capture, sky_png)
            sky_target = inspect_fixture_target(fixture_executable, app, sky_png)
            sky_base = {
                "action": "click", "x": sky_target["x"], "y": sky_target["y"],
                "app": bundle_id, "background": True,
                "screenshot_id": sky_capture["screenshot_id"], "method": "sky_click",
            }
            missing_background = dict(sky_base)
            missing_background.pop("background")
            assert_sky_click_refused(missing_background, "INVALID_ARGS", "SkyLight click without background:true")
            missing_app = dict(sky_base)
            missing_app.pop("app")
            assert_sky_click_refused(missing_app, "APP_NOT_FOUND", "SkyLight click without a named app")
            missing_screenshot = dict(sky_base)
            missing_screenshot.pop("screenshot_id")
            assert_sky_click_refused(missing_screenshot, "STALE_SCREENSHOT", "SkyLight click without a fresh screenshot_id")
            wrong_app = {**sky_base, "app": f"tw.com.eaman.MacControl.test.backgroundfixture.wrong.{suffix}"}
            assert_sky_click_refused(wrong_app, "STALE_SCREENSHOT", "SkyLight click with another app's screenshot")
            outside = {**sky_base, "x": -1}
            assert_sky_click_refused(outside, "INVALID_ARGS", "SkyLight click outside the captured window")

            # Replacing the screenshot invalidates the old ID before any effect. The new capture
            # is the one used for a single SkyLight click, then a separate fresh capture authorizes
            # Unicode text and another fresh capture authorizes Enter.
            latest_capture, latest_png = capture_fixture_window(
                mcp, bundle_id, window_ref, capture_method="skylight", full_resolution=True)
            verify_screenshot_marker(fixture_executable, app, suffix, latest_capture, latest_png)
            latest_target = inspect_fixture_target(fixture_executable, app, latest_png)
            assert_sky_click_refused(
                {**sky_base, "x": latest_target["x"], "y": latest_target["y"]},
                "STALE_SCREENSHOT", "SkyLight click with a replaced screenshot_id")

            cursor_before_sky = cursor_sample(mcp)
            sky_clicked = require_success(mcp, "mac_mouse", {
                "action": "click", "x": latest_target["x"], "y": latest_target["y"],
                "app": bundle_id, "background": True,
                "screenshot_id": latest_capture["screenshot_id"], "method": "sky_click",
            })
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
            def assert_sky_key_refused(arguments, expected_code, label):
                _, error = mcp.call("mac_type_text", arguments)
                if error is None or error.get("code") != expected_code:
                    raise AssertionError(f"{label} was not refused as {expected_code}: {error!r}")
                assert_input_refused(error, label, "keyboard")
                after = await_receipt(mouse_down=3, mouse_up=3, clicks=3,
                                      text=unicode_text, enters=1, focused=True, settle=0.3)
                if after.get("text") != unicode_text:
                    raise AssertionError(f"{label} changed the private fixture responder text")
                assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

            missing_key_background = {
                "app": bundle_id, "screenshot_id": after_sky_click["screenshot_id"],
                "key_method": "sky_key", "text": sky_text,
            }
            assert_sky_key_refused(missing_key_background, "INVALID_ARGS", "SkyLight keyboard input without background:true")
            missing_key_screenshot = {
                "app": bundle_id, "background": True,
                "key_method": "sky_key", "text": sky_text,
            }
            assert_sky_key_refused(missing_key_screenshot, "STALE_SCREENSHOT", "SkyLight keyboard input without screenshot_id")
            wrong_key_app = {
                "app": f"tw.com.eaman.MacControl.test.backgroundfixture.wrong.{suffix}",
                "background": True, "screenshot_id": after_sky_click["screenshot_id"],
                "key_method": "sky_key", "text": sky_text,
            }
            assert_sky_key_refused(wrong_key_app, "STALE_SCREENSHOT", "SkyLight keyboard input with another app's screenshot")
            sky_typed, sky_type_error = mcp.call("mac_type_text", {
                "app": bundle_id, "background": True,
                "screenshot_id": after_sky_click["screenshot_id"],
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
                "screenshot_id": after_sky_click["screenshot_id"],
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
            print(f"PASS: isolated launch/window discovery, AX field and toggle checks, {keyboard_result}, stale/redacted/ambiguous/wrong-app guards, screenshot-positioned AXPress plus auto and explicit mouse paths, one Unicode plus Enter receipt from the custom responder, optional web accessibility status/read-back, physical pointer samples {pointer_result}")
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
