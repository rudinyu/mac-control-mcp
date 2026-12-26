"""Offline contracts and an explicitly gated live runner for mac_paste_clipboard.

The live runner requires three exact environment attestations. It seeds one synthetic
PNG or RTF in a disposable test account, or in an account whose owner agreed to lose the
current clipboard, and never reads, saves, clears, restores, or
reseeds clipboard payload after seeding. The synthetic item may remain after the run.
"""

from __future__ import annotations

import contextlib
import base64
import io
import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from typing import Mapping
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
from protocol_environment import NO_DESKTOP_SESSION, desktop_session_missing
import test_background_input_fixture as background


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
FIXTURE_SOURCE = ROOT / "tests" / "ClipboardSourceFixture.swift"
LSREGISTER = Path(
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
)

RUN_ENV = "MACCONTROL_RUN_CLIPBOARD_SOURCE_FIXTURE"
IDLE_ENV = "MACCONTROL_CLIPBOARD_SOURCE_FIXTURE_USER_IDLE"
DEDICATED_ACCOUNT_ENV = "MACCONTROL_CLIPBOARD_SOURCE_FIXTURE_DEDICATED_ACCOUNT"
# The owner of a normal account agreed that the current clipboard is replaced and not restored.
REPLACE_CLIPBOARD_ENV = "MACCONTROL_CLIPBOARD_SOURCE_FIXTURE_REPLACE_MY_CLIPBOARD"
FORMAT_ENV = "MACCONTROL_CLIPBOARD_SOURCE_FIXTURE_FORMAT"

MACCONTROL_BUNDLE_ID = "tw.com.eaman.MacControl"
FIXTURE_BUNDLE_PREFIX = background.FIXTURE_BUNDLE_ID_PREFIX
FIXTURE_BUNDLE_NAME = background.FIXTURE_BUNDLE_NAME
FIXTURE_EXECUTABLE_NAME = "BackgroundInputFixture"
EXPECTED_PNG_BYTES = len(
    base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX3sAAAAASUVORK5CYII="
    )
)
EXPECTED_RTF_BYTES = len(
    b"{\\rtf1\\ansi\\deff0 {\\fonttbl {\\f0 Helvetica;}}\\f0\\fs24 CodexSyntheticClipboardRTF}"
)


def missing_live_attestations(environment: Mapping[str, str]) -> tuple[str, ...]:
    missing = [name for name in (RUN_ENV, IDLE_ENV) if environment.get(name) != "1"]
    if not clipboard_may_be_replaced(environment):
        missing.append(f"{DEDICATED_ACCOUNT_ENV} or {REPLACE_CLIPBOARD_ENV}")
    return tuple(missing)


def clipboard_may_be_replaced(environment: Mapping[str, str]) -> bool:
    return any(environment.get(name) == "1" for name in (DEDICATED_ACCOUNT_ENV, REPLACE_CLIPBOARD_ENV))


def selected_format(value: str | None) -> str:
    if value not in {"png", "rtf"}:
        raise ValueError(f"{FORMAT_ENV} must be exactly 'png' or 'rtf'")
    return value


def expected_seed_bytes(format_name: str) -> int:
    return EXPECTED_PNG_BYTES if selected_format(format_name) == "png" else EXPECTED_RTF_BYTES


def validate_local_server(server_value: str | None, build_root: Path = BUILD_ROOT) -> Path:
    if not server_value:
        raise ValueError("Set MAC_CONTROL_SERVER to the local executable built under this repository's .build directory")
    server = Path(server_value)
    if not server.is_absolute():
        raise ValueError("MAC_CONTROL_SERVER must be an absolute path")
    try:
        resolved = server.resolve(strict=True)
        resolved_build_root = build_root.resolve(strict=True)
        resolved.relative_to(resolved_build_root)
    except (OSError, RuntimeError, ValueError) as error:
        raise ValueError("MAC_CONTROL_SERVER must resolve to an executable inside this repository's .build directory") from error
    if not resolved.is_file() or not os.access(resolved, os.X_OK):
        raise ValueError("MAC_CONTROL_SERVER is not an executable local file")
    return resolved


def run_live_cli(environment: Mapping[str, str] | None = None) -> int:
    env = os.environ if environment is None else environment
    missing = missing_live_attestations(env)
    if missing:
        print(
            "SKIP: live clipboard acceptance requires all three exact attestations "
            f"({', '.join(missing)}); no server, fixture, clipboard, or input operation started."
        )
        return 0
    try:
        format_name = selected_format(env.get(FORMAT_ENV))
        server = validate_local_server(env.get("MAC_CONTROL_SERVER"))
        return run_live_acceptance(env, server=server, format_name=format_name)
    except (AssertionError, OSError, RuntimeError, TimeoutError, ValueError, subprocess.SubprocessError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1


def _build_fixture_app(folder: Path, bundle_id: str, format_name: str,
                       receipt_path: Path, stop_path: Path,
                       environment: Mapping[str, str]) -> tuple[Path, Path]:
    app = folder / FIXTURE_BUNDLE_NAME
    executable_dir = app / "Contents" / "MacOS"
    executable_dir.mkdir(parents=True)
    executable = executable_dir / FIXTURE_EXECUTABLE_NAME
    module_cache = folder / "module-cache"
    module_cache.mkdir()
    developer_dir = environment.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-module-cache-path", str(module_cache), "-parse-as-library",
         "-framework", "AppKit", "-framework", "CoreServices", str(FIXTURE_SOURCE),
         "-o", str(executable)],
        cwd=ROOT,
        env={**os.environ, "DEVELOPER_DIR": developer_dir},
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=120,
    )
    info = {
        "CFBundleExecutable": FIXTURE_EXECUTABLE_NAME,
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": "Synthetic Clipboard Receiver",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "NSHighResolutionCapable": True,
        "MACCONTROLClipboardFixtureBundleID": bundle_id,
        "MACCONTROLClipboardFixtureFormat": format_name,
        "MACCONTROLClipboardFixtureReceiptPath": str(receipt_path),
        "MACCONTROLClipboardFixtureStopPath": str(stop_path),
        "MACCONTROLClipboardFixtureRunOptIn": environment.get(RUN_ENV) == "1",
        "MACCONTROLClipboardFixtureIdleAttested": environment.get(IDLE_ENV) == "1",
        "MACCONTROLClipboardFixtureClipboardMayBeReplaced": clipboard_may_be_replaced(environment),
    }
    with (app / "Contents" / "Info.plist").open("wb") as stream:
        plistlib.dump(info, stream)
    return app, executable


def _read_receipt(path: Path) -> dict | None:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    return value if isinstance(value, dict) else None


def _wait_for_seed_receipt(path: Path, *, bundle_id: str, process_id: int,
                           format_name: str, timeout: float = 10) -> dict:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        last = _read_receipt(path)
        if isinstance(last, dict) and last.get("seed_ready") is True:
            if last.get("bundle_id") != bundle_id or last.get("pid") != process_id \
                    or last.get("format") != format_name:
                raise AssertionError("Synthetic receiver readiness identity or format did not match the launched fixture")
            if not isinstance(last.get("seed_change_count"), int) \
                    or isinstance(last.get("seed_change_count"), bool) \
                    or last.get("seed_change_count", 0) < 0 \
                    or last.get("seed_byte_count") != expected_seed_bytes(format_name) \
                    or last.get("paste_event_count") != 0:
                raise AssertionError("Synthetic receiver did not confirm one bounded source seed without paste input")
            return last
        time.sleep(0.05)
    raise TimeoutError("Synthetic receiver did not confirm its seed within the bounded wait")


def _observe_paste_receipt(path: Path, *, bundle_id: str, process_id: int,
                           format_name: str, duration: float = 1) -> dict:
    """Watch the receiver for the whole period: zero or one Command-V is valid, a second one is not."""
    deadline = time.monotonic() + duration
    while True:
        finished = time.monotonic() >= deadline
        latest = _read_receipt(path)
        if latest is not None:
            count = latest.get("paste_event_count")
            if latest.get("bundle_id") != bundle_id or latest.get("pid") != process_id \
                    or latest.get("format") != format_name \
                    or not isinstance(count, int) or isinstance(count, bool) or count not in (0, 1) \
                    or latest.get("paste_event_scope") != "command_v_receiver_receipt_only" \
                    or latest.get("payload_consumed_verified") is not False:
                raise AssertionError("Synthetic receiver receipt did not match at most one Command-V event without payload consumption")
        if finished:
            if latest is None:
                raise AssertionError("The synthetic receiver receipt could not be read after the paste")
            return latest
        time.sleep(0.05)


def _require_honest_paste_report(pasted: object, error: object) -> dict:
    """Require the report that nothing was pasted.

    The receiver never inserts anything, so its readable text and insertion point stay unchanged
    whether or not Command-V reaches it. Success would therefore be a false report. verified is
    present only in this report, not in other OUTCOME_UNKNOWN failures after Command-V.
    """
    if error is None:
        verified = pasted.get("verified", "not_reported") if isinstance(pasted, dict) else "not_reported"
        raise AssertionError(
            "mac_paste_clipboard returned success although the receiver never inserts anything: "
            f"verified={verified}; no retry was attempted"
        )
    report = error if isinstance(error, dict) else {}
    restored = report.get("clipboard_restored", "not_reported")
    preserved = report.get("clipboard_change_preserved", "not_reported")
    if report.get("code") != "OUTCOME_UNKNOWN" or report.get("event_posted") is not True \
            or report.get("delivered") != "unknown" or report.get("verified") is not False:
        raise AssertionError(
            "mac_paste_clipboard did not report an unchanged field after Command-V: "
            f"code={report.get('code', 'unknown')}, event_posted={report.get('event_posted', 'not_reported')}, "
            f"clipboard_restored={restored}, clipboard_change_preserved={preserved}; no retry was attempted"
        )
    if not isinstance(restored, bool) or not isinstance(preserved, bool) or restored == preserved:
        raise AssertionError(
            "The clipboard must be either restored or reported as a preserved newer change: "
            f"clipboard_restored={restored}, clipboard_change_preserved={preserved}"
        )
    return report


def _fixture_records(mcp, bundle_id: str) -> list[dict]:
    result = background.require_success(mcp, "mac_list_apps", {})
    apps = result.get("apps")
    if not isinstance(apps, list):
        raise AssertionError("mac_list_apps did not return an app list during fixture cleanup")
    return [item for item in apps if isinstance(item, dict) and item.get("bundle_id") == bundle_id]


def _stop_fixture_without_touching_clipboard(mcp, bundle_id: str, process_id: int,
                                             stop_path: Path) -> bool:
    try:
        stop_path.write_text("stop\n", encoding="utf-8")
    except OSError:
        return False
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        try:
            records = _fixture_records(mcp, bundle_id)
        except Exception:
            return False
        if not records:
            return True
        if len(records) != 1 or records[0].get("pid") != process_id:
            return False
        time.sleep(0.1)

    # The only signal target is the same UUID fixture PID confirmed by mac_list_apps.
    try:
        records = _fixture_records(mcp, bundle_id)
    except Exception:
        return False
    if len(records) != 1 or records[0].get("pid") != process_id:
        return False
    try:
        os.kill(process_id, signal.SIGTERM)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False

    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        try:
            records = _fixture_records(mcp, bundle_id)
        except Exception:
            return False
        if not records:
            return True
        if len(records) != 1 or records[0].get("pid") != process_id:
            return False
        time.sleep(0.1)
    return False


def _ask_before_the_fixture_exists(mcp, bundle_id: str) -> None:
    """Have the person approve the receiver before the pointer and front app are recorded, because answering changes both.

    Nothing has this unique bundle ID yet, so the launch can only raise the question and then find no app.
    """
    _, error = mcp.call("mac_launch_app", {"bundle_id": bundle_id, "background": True})
    if not isinstance(error, dict) or error.get("code") != "APP_NOT_FOUND" or error.get("delivered") is not False:
        code = error.get("code") if isinstance(error, dict) else "none"
        raise AssertionError(f"The synthetic receiver was not approved, or something else has its bundle ID: code={code}")


def _wait_until_left_alone(mcp, still_seconds: float = 8, timeout: float = 120) -> None:
    """MacControl lends the shared clipboard only after five seconds without local use."""
    deadline = time.monotonic() + timeout
    previous, since = None, time.monotonic()
    while previous is None or time.monotonic() - since < still_seconds:
        if time.monotonic() >= deadline:
            raise AssertionError("The pointer kept moving or MacControl stayed in front; no fixture was launched")
        status = background.require_success(mcp, "mac_status", {})
        front, cursor = status.get("frontmost_bundle_id"), status.get("cursor_display")
        current = None if front in (None, MACCONTROL_BUNDLE_ID) or not cursor else (front, cursor)
        if current is None or current != previous:
            previous, since = current, time.monotonic()
        time.sleep(0.25)


def _assert_status_preflight(mcp) -> tuple[str, str, tuple[float, float]]:
    baseline = background.require_success(mcp, "mac_status", {})
    if desktop_session_missing(baseline):
        raise AssertionError(NO_DESKTOP_SESSION)
    if baseline.get("screen_locked") is not False or baseline.get("curtain_state") != "off":
        raise AssertionError("The desktop is locked or Screen Curtain is active; no fixture or paste input may start")
    if baseline.get("screen_recording") is not True or baseline.get("accessibility") is not True \
            or baseline.get("display_available") is not True:
        raise AssertionError("Existing Screen Recording, Accessibility, and display access must already be available")
    original_bundle = baseline.get("frontmost_bundle_id")
    original_name = baseline.get("frontmost_app")
    if not isinstance(original_bundle, str) or not original_bundle \
            or not isinstance(original_name, str) or not original_name:
        raise AssertionError("A known original foreground app is required before the synthetic fixture launch")
    cursor_before = background.cursor_sample(mcp)
    time.sleep(0.25)
    if cursor_before is None or background.cursor_sample(mcp) != cursor_before:
        raise AssertionError("Cursor stability could not be confirmed; no fixture or paste input may start")
    return original_bundle, original_name, cursor_before


def _capture_fixture(mcp, bundle_id: str, original_bundle: str, original_name: str,
                     cursor_before: tuple[float, float]) -> dict:
    capture = background.require_success(mcp, "mac_screenshot", {"app": bundle_id, "background": True})
    if not isinstance(capture.get("screenshot_id"), str) or not capture["screenshot_id"] \
            or not isinstance(capture.get("width"), int) or isinstance(capture.get("width"), bool) \
            or capture["width"] <= 0 or not isinstance(capture.get("height"), int) \
            or isinstance(capture.get("height"), bool) or capture["height"] <= 0 \
            or capture.get("coordinate_space") != "window" or capture.get("background") is not True:
        raise AssertionError("The synthetic receiver screenshot did not return a current background-window token")
    if capture.get("changed_during_capture") is not False:
        raise AssertionError("The synthetic receiver or foreground changed during screenshot capture")
    background.assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    if background.cursor_sample(mcp) != cursor_before:
        raise AssertionError("The cursor changed during background receiver capture")
    return capture


def _run_clipboard_paste(mcp, *, fixture_executable: Path, seed_change_count: int,
                         bundle_id: str, format_name: str,
                         original_bundle: str, original_name: str,
                         cursor_before: tuple[float, float]) -> dict:
    capture = _capture_fixture(mcp, bundle_id, original_bundle, original_name, cursor_before)
    click = background.require_success(mcp, "mac_mouse", {
        "action": "click",
        "x": capture["width"] / 2,
        "y": capture["height"] / 2,
        "app": bundle_id,
        "background": True,
        "screenshot_id": capture["screenshot_id"],
        "method": "auto",
    })
    if click.get("foreground_changed") is not False:
        raise AssertionError("The receiver click did not confirm an unchanged original foreground")
    background.assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    if background.cursor_sample(mcp) != cursor_before:
        raise AssertionError("The receiver click changed the physical cursor")

    capture = _capture_fixture(mcp, bundle_id, original_bundle, original_name, cursor_before)
    # Read only changeCount metadata immediately before the tool call; no representation is requested.
    seed_check = subprocess.run(
        [str(fixture_executable), "--seed-count-unchanged", str(seed_change_count)],
        cwd=fixture_executable.parent.parent.parent,
        check=False,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=10,
    )
    if seed_check.returncode != 0:
        raise AssertionError("The synthetic seed change count changed before input; clipboard was left untouched")
    pasted, error = mcp.call("mac_paste_clipboard", {
        "format": format_name,
        "app": bundle_id,
        "background": True,
        "screenshot_id": capture["screenshot_id"],
    }, timeout=60)
    report = _require_honest_paste_report(pasted, error)
    background.assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
    if background.cursor_sample(mcp) != cursor_before:
        raise AssertionError("mac_paste_clipboard changed the physical cursor")
    return report


def run_live_acceptance(environment: Mapping[str, str], *, server: Path,
                        format_name: str) -> int:
    missing = missing_live_attestations(environment)
    if missing:
        raise AssertionError("Live clipboard acceptance was called without all three attestations")
    format_name = selected_format(format_name)
    server = validate_local_server(str(server))
    if not BUILD_ROOT.is_dir():
        raise AssertionError("The project .build directory is missing")
    if not LSREGISTER.is_file():
        raise AssertionError("The system Launch Services unregister utility is unavailable")

    suffix = uuid.uuid4().hex
    bundle_id = f"{FIXTURE_BUNDLE_PREFIX}{suffix}"
    folder = BUILD_ROOT / f"background-input-fixture-{suffix}"
    folder.mkdir()
    receipt_path = folder / "clipboard-source-receipt.json"
    stop_path = folder / "stop-fixture"
    mcp = None
    register_attempted = False
    launch_attempted = False
    fixture_pid = None
    result_summary = None
    failure = None
    cleanup_verified = True
    try:
        mcp = background.MCPStdio(server)
        mcp.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                    "clientInfo": {"name": "clipboard-source-fixture", "version": "1"}})
        mcp.notify("notifications/initialized")
        _ask_before_the_fixture_exists(mcp, bundle_id)
        app, executable = _build_fixture_app(
            folder, bundle_id, format_name, receipt_path, stop_path, environment
        )
        _wait_until_left_alone(mcp)

        original_bundle, original_name, cursor_before = _assert_status_preflight(mcp)
        existing = background.require_success(mcp, "mac_list_apps", {})
        if any(item.get("bundle_id") == bundle_id for item in existing.get("apps", [])):
            raise AssertionError("The UUID-scoped synthetic receiver bundle ID was already running")

        # The executable's registration-only mode never accesses NSPasteboard.
        register_attempted = True
        subprocess.run([str(executable), "--register"], cwd=app, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        background.assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)

        # The fixture seeds one fixed synthetic source only after the attestation gate above.
        launch_attempted = True
        fixture_pid, used_fallback = background.launch_fixture_with_app_not_found_fallback(
            mcp, app=app, bundle_id=bundle_id,
            original_bundle=original_bundle, original_name=original_name,
            baseline_cursor=cursor_before,
        )
        matches = [item for item in background.require_success(mcp, "mac_list_apps", {}).get("apps", [])
                   if item.get("bundle_id") == bundle_id]
        if len(matches) != 1 or matches[0].get("pid") != fixture_pid or matches[0].get("active"):
            raise AssertionError("The synthetic receiver did not resolve to one inactive fixture PID")
        background.assert_front_unchanged(mcp, original_bundle, original_name, bundle_id)
        if background.cursor_sample(mcp) != cursor_before:
            raise AssertionError("The cursor changed during the synthetic receiver launch")

        seed_receipt = _wait_for_seed_receipt(
            receipt_path, bundle_id=bundle_id, process_id=fixture_pid, format_name=format_name
        )
        seed_change_count = seed_receipt["seed_change_count"]
        seed_byte_count = seed_receipt["seed_byte_count"]

        report = _run_clipboard_paste(
            mcp, fixture_executable=executable, seed_change_count=seed_change_count,
            bundle_id=bundle_id, format_name=format_name,
            original_bundle=original_bundle, original_name=original_name, cursor_before=cursor_before,
        )
        receiver_receipt = _observe_paste_receipt(
            receipt_path, bundle_id=bundle_id, process_id=fixture_pid, format_name=format_name
        )
        result_summary = {
            "format": format_name,
            "source_bytes": seed_byte_count,
            "receiver_paste_events": receiver_receipt["paste_event_count"],
            "clipboard_restored": report["clipboard_restored"],
            "clipboard_change_preserved": report["clipboard_change_preserved"],
            "clipboard_cleanup": "not_attempted; synthetic or newer item may remain",
            "launch_fallback_used": used_fallback,
        }
    except (AssertionError, OSError, RuntimeError, TimeoutError, ValueError, subprocess.SubprocessError) as error:
        failure = error
    finally:
        if launch_attempted and mcp is not None:
            if fixture_pid is None:
                # The launch outcome is not tied to a verified PID. Keep the unique bundle
                # directory and registration rather than risk removing a running fixture.
                cleanup_verified = False
            else:
                cleanup_verified = _stop_fixture_without_touching_clipboard(
                    mcp, bundle_id, fixture_pid, stop_path
                )
        if mcp is not None:
            mcp.close()
        if cleanup_verified:
            if register_attempted:
                unregistered = subprocess.run(
                    [str(LSREGISTER), "-u", str(folder / FIXTURE_BUNDLE_NAME)],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False, timeout=15,
                )
                if unregistered.returncode != 0:
                    cleanup_verified = False
            if cleanup_verified:
                shutil.rmtree(folder, ignore_errors=False)

    if not cleanup_verified:
        raise RuntimeError(
            "Synthetic receiver cleanup was not verified; its unique bundle directory was retained and "
            "the clipboard was not cleared, restored, or reseeded."
        )
    if failure is not None:
        raise failure
    if result_summary is None:
        raise RuntimeError("The clipboard fixture ended without a result summary")
    print(
        "PASS: mac_paste_clipboard reported OUTCOME_UNKNOWN for a receiver whose field did not change; "
        f"format={result_summary['format']}, bytes={result_summary['source_bytes']}, "
        f"receiver_paste_events={result_summary['receiver_paste_events']} (zero or one is valid; payload not consumed/verified), "
        f"clipboard_restored={result_summary['clipboard_restored']}, "
        f"clipboard_change_preserved={result_summary['clipboard_change_preserved']}, "
        f"clipboard_cleanup={result_summary['clipboard_cleanup']}, "
        f"launch_fallback_used={result_summary['launch_fallback_used']}"
    )
    return 0


class ClipboardSourceFixtureRunnerTests(unittest.TestCase):
    def test_default_gate_skips_before_server_fixture_clipboard_or_input(self) -> None:
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout), mock.patch(
            __name__ + ".run_live_acceptance", side_effect=AssertionError("live path must not run")
        ):
            result = run_live_cli({})
        self.assertEqual(result, 0)
        self.assertIn("SKIP:", stdout.getvalue())
        self.assertIn("no server, fixture, clipboard, or input operation started", stdout.getvalue())

    def test_each_missing_attestation_blocks_live_side_effects(self) -> None:
        fully_attested = {RUN_ENV: "1", IDLE_ENV: "1", DEDICATED_ACCOUNT_ENV: "1"}
        for missing in (RUN_ENV, IDLE_ENV, DEDICATED_ACCOUNT_ENV):
            environment = {**fully_attested, missing: "0"}
            stdout = io.StringIO()
            with self.subTest(missing=missing), contextlib.redirect_stdout(stdout), mock.patch(
                __name__ + ".run_live_acceptance", side_effect=AssertionError("live path must not run")
            ):
                result = run_live_cli(environment)
            self.assertEqual(result, 0)
            self.assertIn("SKIP:", stdout.getvalue())

    def test_attestations_require_exact_one_values(self) -> None:
        self.assertEqual(missing_live_attestations({RUN_ENV: "true", IDLE_ENV: "1", DEDICATED_ACCOUNT_ENV: "1"}),
                         (RUN_ENV,))
        self.assertEqual(missing_live_attestations({RUN_ENV: "1", IDLE_ENV: "1", DEDICATED_ACCOUNT_ENV: "1"}), ())
        self.assertEqual(missing_live_attestations({RUN_ENV: "1", IDLE_ENV: "1", REPLACE_CLIPBOARD_ENV: "1"}), ())
        for value in ("0", "true", ""):
            self.assertEqual(len(missing_live_attestations({RUN_ENV: "1", IDLE_ENV: "1", REPLACE_CLIPBOARD_ENV: value})), 1)

    def test_live_gate_calls_runner_only_after_all_attestations_and_valid_format(self) -> None:
        environment = {
            RUN_ENV: "1", IDLE_ENV: "1", DEDICATED_ACCOUNT_ENV: "1",
            FORMAT_ENV: "rtf", "MAC_CONTROL_SERVER": "/private/tmp/local-server",
        }
        with mock.patch(__name__ + ".validate_local_server", return_value=Path("/fake/local-server")) as validate, \
                mock.patch(__name__ + ".run_live_acceptance", return_value=0) as live:
            self.assertEqual(run_live_cli(environment), 0)
        validate.assert_called_once_with("/private/tmp/local-server")
        live.assert_called_once_with(environment, server=Path("/fake/local-server"), format_name="rtf")

    def test_invalid_format_fails_before_server_or_live_runner(self) -> None:
        environment = {
            RUN_ENV: "1", IDLE_ENV: "1", DEDICATED_ACCOUNT_ENV: "1",
            FORMAT_ENV: "PNG", "MAC_CONTROL_SERVER": "/private/tmp/local-server",
        }
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), mock.patch(
            __name__ + ".validate_local_server", side_effect=AssertionError("format checked first")
        ) as validate, mock.patch(
            __name__ + ".run_live_acceptance", side_effect=AssertionError("live path must not run")
        ):
            self.assertEqual(run_live_cli(environment), 1)
        validate.assert_not_called()
        self.assertIn("must be exactly 'png' or 'rtf'", stderr.getvalue())

    def test_no_fixture_counts_as_maccontrol_itself(self) -> None:
        """MacControl refuses every agent any app whose bundle ID starts with its own, without asking the person."""
        own_test_id = MACCONTROL_BUNDLE_ID + ".test."
        for path in sorted((ROOT / "tests").glob("*.*")):
            if path.suffix in {".py", ".swift"}:
                self.assertNotIn(own_test_id, path.read_text(encoding="utf-8"), path.name)

    def test_the_receiver_is_a_regular_app(self) -> None:
        """mac_screenshot finds only apps with a Dock icon."""
        source = FIXTURE_SOURCE.read_text(encoding="utf-8")
        self.assertIn("app.setActivationPolicy(.regular)", source)

    def test_the_receiver_is_approved_before_it_exists(self) -> None:
        calls = []
        replies = [(None, {"code": "APP_NOT_FOUND", "delivered": False})]
        mcp = mock.Mock(call=lambda *arguments: calls.append(arguments) or replies[0])
        _ask_before_the_fixture_exists(mcp, "a.b")
        self.assertEqual(calls, [("mac_launch_app", {"bundle_id": "a.b", "background": True})])
        for reply in ((None, {"code": "PERMISSION_DENIED", "delivered": False}), ({"pid": 5}, None),
                      (None, {"code": "APP_NOT_FOUND", "delivered": "unknown"})):
            replies[0] = reply
            with self.assertRaises(AssertionError):
                _ask_before_the_fixture_exists(mcp, "a.b")

    def test_the_run_waits_for_the_pointer_and_for_maccontrol_to_leave_the_front(self) -> None:
        clock = [0.0]
        fake_time = mock.Mock(monotonic=lambda: clock[0], sleep=lambda seconds: clock.__setitem__(0, clock[0] + seconds))
        states = [(MACCONTROL_BUNDLE_ID, 1)] * 20 + [("com.apple.Terminal", 2), ("com.apple.Terminal", 3)]

        def status(*_arguments):
            front, x = states.pop(0) if len(states) > 1 else states[0]
            return {"frontmost_bundle_id": front, "cursor_display": {"x": x, "y": 0}}

        with mock.patch(__name__ + ".time", fake_time), mock.patch.object(background, "require_success", side_effect=status):
            _wait_until_left_alone(None)
            self.assertGreaterEqual(clock[0], 13)
            states[:] = [(MACCONTROL_BUNDLE_ID, 1)]
            with self.assertRaises(AssertionError):
                _wait_until_left_alone(None)

    def test_local_server_validation_requires_executable_inside_build_root(self) -> None:
        with tempfile.TemporaryDirectory(prefix="clipboard-runner-contract-") as temporary:
            root = Path(temporary)
            build_root = root / ".build"
            build_root.mkdir()
            server = build_root / "mac-control-mcp"
            server.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            server.chmod(0o700)
            self.assertEqual(validate_local_server(str(server), build_root), server.resolve())
            outside = root / "outside-server"
            outside.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            outside.chmod(0o700)
            with self.assertRaisesRegex(ValueError, "inside this repository's .build"):
                validate_local_server(str(outside), build_root)

    def test_seed_byte_contracts_are_synthetic_and_format_specific(self) -> None:
        self.assertGreater(expected_seed_bytes("png"), 0)
        self.assertGreater(expected_seed_bytes("rtf"), 0)
        self.assertNotEqual(expected_seed_bytes("png"), expected_seed_bytes("rtf"))
        with self.assertRaises(ValueError):
            selected_format("html")

    def test_paste_report_accepts_only_the_unchanged_field_outcome(self) -> None:
        # The shape 0.128.31 returned for a native text view in the background.
        report = {"code": "OUTCOME_UNKNOWN", "retry": "check", "message": "synthetic",
                  "event_posted": True, "delivered": "unknown", "verified": False,
                  "clipboard_restored": True, "clipboard_change_preserved": False}
        self.assertEqual(_require_honest_paste_report(None, report), report)
        newer = {**report, "clipboard_restored": False, "clipboard_change_preserved": True}
        self.assertEqual(_require_honest_paste_report(None, newer), newer)

        for verified in (False, True):
            with self.subTest(success_verified=verified), \
                    self.assertRaisesRegex(AssertionError, "returned success"):
                _require_honest_paste_report({**report, "verified": verified}, None)

        for change in ({"code": "STALE_SCREENSHOT"}, {"event_posted": False}, {"delivered": False},
                       {"verified": True}, {"verified": None}):
            with self.subTest(change=change), \
                    self.assertRaisesRegex(AssertionError, "did not report an unchanged field"):
                _require_honest_paste_report(None, {**report, **change})
        other_unknown = {key: value for key, value in report.items() if key != "verified"}
        with self.assertRaisesRegex(AssertionError, "did not report an unchanged field"):
            _require_honest_paste_report(None, other_unknown)
        with self.assertRaisesRegex(AssertionError, "did not report an unchanged field"):
            _require_honest_paste_report(None, "unexpected")

        for change in ({"clipboard_restored": False}, {"clipboard_change_preserved": True},
                       {"clipboard_restored": None}):
            with self.subTest(change=change), self.assertRaisesRegex(AssertionError, "either restored or"):
                _require_honest_paste_report(None, {**report, **change})

    def test_receiver_receipt_allows_zero_or_one_paste_event(self) -> None:
        receipt = {"bundle_id": "test.receiver", "pid": 42, "format": "rtf", "paste_event_count": 0,
                   "paste_event_scope": "command_v_receiver_receipt_only", "payload_consumed_verified": False}
        with tempfile.TemporaryDirectory(prefix="clipboard-runner-contract-") as temporary:
            path = Path(temporary) / "receipt.json"

            def observe() -> dict:
                return _observe_paste_receipt(path, bundle_id="test.receiver", process_id=42,
                                              format_name="rtf", duration=0)

            with self.assertRaisesRegex(AssertionError, "could not be read"):
                observe()
            for count in (0, 1):
                with self.subTest(count=count):
                    path.write_text(json.dumps({**receipt, "paste_event_count": count}), encoding="utf-8")
                    self.assertEqual(observe()["paste_event_count"], count)
            for change in ({"paste_event_count": 2}, {"paste_event_count": True}, {"paste_event_count": None},
                           {"pid": 43}, {"bundle_id": "test.other"}, {"format": "png"},
                           {"payload_consumed_verified": True}):
                with self.subTest(change=change):
                    path.write_text(json.dumps({**receipt, **change}), encoding="utf-8")
                    with self.assertRaisesRegex(AssertionError, "at most one Command-V"):
                        observe()

            # A late second event must be seen, so the first valid receipt cannot end the wait.
            early, late = {**receipt, "paste_event_count": 1}, {**receipt, "paste_event_count": 2}
            with mock.patch(__name__ + "._read_receipt", side_effect=[early, late]), \
                    mock.patch(__name__ + ".time.sleep"), \
                    self.assertRaisesRegex(AssertionError, "at most one Command-V"):
                _observe_paste_receipt(path, bundle_id="test.receiver", process_id=42,
                                       format_name="rtf", duration=60)

    def test_receiver_never_reads_payload_or_cleans_after_the_synthetic_seed(self) -> None:
        source = FIXTURE_SOURCE.read_text(encoding="utf-8")
        self.assertIn('"clipboard_cleanup": "not_attempted"', source)
        self.assertIn('"synthetic_item_may_remain": true', source)
        self.assertIn('"paste_event_scope": "command_v_receiver_receipt_only"', source)
        self.assertIn('"payload_consumed_verified": false', source)
        self.assertEqual(source.count("clearContents()"), 1)
        self.assertNotIn("super.paste(", source)
        self.assertNotIn("data(forType:", source)
        self.assertNotIn("readObjects(forClasses:", source)

    def test_fixture_bundle_has_all_attestations_before_normal_pasteboard_access(self) -> None:
        source = FIXTURE_SOURCE.read_text(encoding="utf-8")
        main = source[source.index("static func main()") :]
        idle_check = main.index("idleAttestedKey")
        account_check = main.index("clipboardMayBeReplacedKey")
        pasteboard_access = main.index("NSPasteboard.general.changeCount")
        self.assertLess(idle_check, pasteboard_access)
        self.assertLess(account_check, pasteboard_access)
        delegate_start = source.index("func applicationDidFinishLaunching")
        delegate_stop = source.index("private func checkForStopRequest")
        launch = source[delegate_start:delegate_stop]
        seed_guard = launch.index("clipboardMayBeReplacedKey")
        first_pasteboard_access = launch.index("NSPasteboard.general")
        self.assertLess(seed_guard, first_pasteboard_access)


if __name__ == "__main__":
    if sys.argv[1:] == ["--live"]:
        sys.exit(run_live_cli())
    if sys.argv[1:]:
        raise SystemExit("Supported argument: --live")
    unittest.main()
