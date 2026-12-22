"""OBS-01 read-only AppKit fixture runner.

Default and CI mode runs only the offline gate contract. The live path requires both
MACCONTROL_RUN_OBSERVATION_GUI=1 and MACCONTROL_OBSERVATION_USER_IDLE=1; it then
preflights the supplied local server before building or launching a unique synthetic app.
"""

from __future__ import annotations

import base64
import binascii
import io
import math
import json
import os
import shutil
import plistlib
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
FIXTURE_SOURCE = ROOT / "tests" / "ComputerUseObservationFixture.swift"
RUN_ENV = "MACCONTROL_RUN_OBSERVATION_GUI"
IDLE_ENV = "MACCONTROL_OBSERVATION_USER_IDLE"
IDLE_ATTESTATION = "1"
READY_TIMEOUT_SECONDS = 10
CONTROL_TIMEOUT_SECONDS = 5
FIXTURE_SAFE_SKIP_REASON = "fixture_environment_unavailable"


class FixtureSafeSkip(Exception):
    pass


def _fixture_safe_skip_message() -> str:
    return f"SKIP: {FIXTURE_SAFE_SKIP_REASON}; no fixture observation was attempted."


sys.path.insert(0, str(ROOT / "tests"))
from protocol_environment import desktop_session_missing  # noqa: E402
import test_background_input_fixture as fixture_helpers  # noqa: E402


def _opt_in_state(environment: dict[str, str]) -> tuple[str, str | None]:
    if environment.get(RUN_ENV) != "1":
        return "skip", f"set {RUN_ENV}=1 to request the live synthetic fixture"
    if environment.get(IDLE_ENV) != IDLE_ATTESTATION:
        return "skip", f"set {IDLE_ENV}=1 only after confirming the desktop is idle"
    return "run", None


def _project_server(raw_path: str) -> Path:
    server = Path(raw_path).expanduser().resolve(strict=True)
    build_root = BUILD_ROOT.resolve(strict=True)
    if server != build_root / "mac-control-mcp" or not server.is_file() or not os.access(server, os.X_OK):
        raise ValueError("server must be this project's .build/mac-control-mcp executable")
    if server.stat().st_uid != os.getuid():
        raise ValueError("server must be owned by the current user")
    return server


def _json_file(path: Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RuntimeError("fixture receipt was unavailable or malformed") from exc
    if not isinstance(value, dict):
        raise RuntimeError("fixture receipt was not an object")
    return value


def _wait_for_file(path: Path, timeout: float, label: str,
                   process: subprocess.Popen[bytes] | None = None) -> dict:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if path.is_file():
            return _json_file(path)
        if process is not None and process.poll() is not None:
            if process.returncode == 78:
                raise FixtureSafeSkip()
            raise RuntimeError("synthetic fixture exited before readiness")
        time.sleep(0.025)
    raise TimeoutError(f"timed out waiting for the synthetic {label} receipt")


def _build_fixture(work_root: Path, bundle_id: str) -> tuple[Path, Path]:
    app = work_root / "ComputerUseObservationFixture.app"
    executable_dir = app / "Contents" / "MacOS"
    executable_dir.mkdir(parents=True)
    executable = executable_dir / "ComputerUseObservationFixture"
    module_cache = work_root / "module-cache"
    module_cache.mkdir()

    developer_dir = os.environ.get("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    if not Path(developer_dir).is_dir():
        raise RuntimeError("the installed Xcode toolchain is unavailable")
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-module-cache-path", str(module_cache),
         "-parse-as-library", "-framework", "AppKit", str(FIXTURE_SOURCE), "-o", str(executable)],
        cwd=ROOT,
        env={**os.environ, "DEVELOPER_DIR": developer_dir},
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    info = {
        "CFBundleExecutable": executable.name,
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": "Synthetic Computer Use Observation Fixture",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "NSHighResolutionCapable": True,
    }
    (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
    return app, executable


def _launch_fixture(executable: Path, work_root: Path, root_token: str) -> subprocess.Popen[bytes]:
    return subprocess.Popen(
        [str(executable), "--fixture-root", str(work_root), "--fixture-root-token", root_token],
        cwd=executable.parents[2],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )


def _stop_fixture(process: subprocess.Popen[bytes]) -> None:
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=3)
    if process.poll() is None:
        raise RuntimeError("synthetic fixture process cleanup could not be confirmed")
    try:
        os.kill(process.pid, 0)
    except ProcessLookupError:
        return
    except PermissionError as exc:
        raise RuntimeError("synthetic fixture process cleanup could not be verified") from exc
    raise RuntimeError("synthetic fixture process remained after reaping")


def _initialize_server(server: Path):
    client = fixture_helpers.MCPStdio(server)
    try:
        client.request(
            "initialize",
            {"protocolVersion": "2025-11-25", "capabilities": {},
             "clientInfo": {"name": "obs-01-synthetic-fixture", "version": "1"}},
        )
        client.notify("notifications/initialized")
    except Exception:
        client.close()
        raise
    return client


def _safe_preflight(client) -> tuple[bool, str, dict | None]:
    try:
        status = fixture_helpers.require_success(client, "mac_status", {}, timeout=15)
    except Exception:
        return False, "server_status_unavailable", None
    if desktop_session_missing(status):
        return False, "no_desktop_session_run_outside_sandbox", status
    if status.get("screen_locked") is not False:
        return False, "desktop_lock_state_unavailable", status
    if status.get("curtain_state") != "off":
        return False, "screen_curtain_not_off", status
    if status.get("screen_recording") is not True:
        return False, "screen_recording_unavailable", status
    if status.get("accessibility") is not True:
        return False, "accessibility_unavailable", status
    if status.get("display_available") is not True:
        return False, "display_unavailable", status
    if not isinstance(status.get("frontmost_bundle_id"), str) or not status["frontmost_bundle_id"]:
        return False, "foreground_identity_unavailable", status
    if not isinstance(status.get("frontmost_app"), str) or not status["frontmost_app"]:
        return False, "foreground_name_unavailable", status
    return True, "ready", status


def _assert_foreground_baseline(client, response: dict | None,
                                baseline_bundle_id: str, baseline_app_name: str) -> None:
    status = fixture_helpers.require_success(client, "mac_status", {}, timeout=15)
    if status.get("frontmost_bundle_id") != baseline_bundle_id:
        raise AssertionError("frontmost bundle changed from the original preflight baseline")
    if response is not None and (
        response.get("foreground_changed") is not False
        or response.get("foreground_app_before") != baseline_app_name
        or response.get("foreground_app_after") != baseline_app_name
    ):
        raise AssertionError("screenshot response did not preserve the original foreground app")


def _computer_use(client, bundle_id: str, pid: int, *, window_id: int | None = None):
    arguments = {"app": bundle_id, "pid": pid, "action": "screenshot",
                 "background": True, "full_resolution": False,
                 "include_accessibility": True}
    if window_id is not None:
        arguments["window_id"] = window_id
    result = client.request("tools/call", {"name": "mac_computer_use", "arguments": arguments}, timeout=35)
    if result.get("isError"):
        blocks = result.get("content", [])
        error_text = blocks[0].get("text", "") if blocks else ""
        try:
            error = json.loads(error_text).get("error", {})
        except json.JSONDecodeError:
            error = {}
        return None, None, error

    metadata = result.get("structuredContent")
    if not isinstance(metadata, dict):
        raise RuntimeError("computer-use observation returned no structured metadata")
    image_blocks = [block for block in result.get("content", [])
                    if isinstance(block, dict) and block.get("type") == "image"]
    if len(image_blocks) != 1 or image_blocks[0].get("mimeType") != "image/jpeg":
        return metadata, False, None
    encoded = image_blocks[0].get("data")
    if not isinstance(encoded, str):
        return metadata, False, None
    try:
        image = base64.b64decode(encoded, validate=True)
    except (binascii.Error, ValueError):
        return metadata, False, None
    valid_image = len(image) >= 4 and image[:2] == b"\xff\xd8" and image[-2:] == b"\xff\xd9"
    return metadata, valid_image, None


def _assert_paired(metadata: dict, image_valid: bool, *, bundle_id: str, pid: int,
                   window_id: int) -> None:
    observation = metadata.get("observation")
    accessibility = metadata.get("accessibility")
    if metadata.get("pid") != pid or metadata.get("bundle_id") != bundle_id:
        raise AssertionError("fixture process identity did not match the requested target")
    screenshot_id = metadata.get("screenshot_id")
    if metadata.get("window_id") != window_id or not isinstance(screenshot_id, str) or not screenshot_id:
        raise AssertionError("exact window identity or fresh screenshot token was missing")
    if not image_valid:
        raise AssertionError("live fixture image was not one valid JPEG")
    if not isinstance(observation, dict) or observation.get("status") != "paired" \
            or observation.get("paired") is not True \
            or observation.get("image_available") is not True \
            or observation.get("accessibility_available") is not True:
        raise AssertionError("production observation did not report a complete paired image and AX result")
    if not isinstance(accessibility, dict) or accessibility.get("paired_to_image") is not True \
            or accessibility.get("complete") is not True or accessibility.get("window_id") != window_id:
        raise AssertionError("AX tree was not paired to the requested exact window")
    frame = metadata.get("presentation_frame")
    if not isinstance(frame, dict) or not all(
        isinstance(frame.get(key), (int, float)) and not isinstance(frame.get(key), bool)
        and math.isfinite(frame[key])
        for key in ("x", "y", "width", "height")
    ) or frame["width"] <= 0 or frame["height"] <= 0:
        raise AssertionError("paired image did not include a complete presentation frame")
    image_width = metadata.get("image_width")
    image_height = metadata.get("image_height")
    if any(isinstance(value, bool) or not isinstance(value, int) or value <= 0
           for value in (image_width, image_height)):
        raise AssertionError("paired image did not include valid capture dimensions")


def _capture_size_bucket(metadata: dict) -> str:
    width, height = metadata["image_width"], metadata["image_height"]
    pixel_count = width * height
    if pixel_count < 300_000:
        return "small"
    if pixel_count < 1_000_000:
        return "medium"
    return "large"


def _request_move(work_root: Path, index: int) -> dict:
    command_id = uuid.uuid4().hex
    control_path = work_root / "control.json"
    ack_path = work_root / "ack.json"
    try:
        ack_path.unlink()
    except FileNotFoundError:
        pass
    temporary_control = work_root / f".control-{command_id}.tmp"
    temporary_control.write_text(json.dumps({"command_id": command_id, "command": "move_window",
                                             "index": index, "dx": 28.0, "dy": 16.0}), encoding="utf-8")
    os.replace(temporary_control, control_path)
    receipt = _wait_for_file(ack_path, CONTROL_TIMEOUT_SECONDS, "window movement")
    if receipt.get("command_id") != command_id or receipt.get("accepted") is not True:
        raise RuntimeError("synthetic fixture rejected its bounded window movement")
    return receipt


def _frame_changed(first: dict, second: dict) -> bool:
    first_frame = first.get("presentation_frame")
    second_frame = second.get("presentation_frame")
    if not isinstance(first_frame, dict) or not isinstance(second_frame, dict):
        return False
    return any(first_frame.get(key) != second_frame.get(key) for key in ("x", "y"))


def _run_live(arguments: list[str]) -> int:
    if len(arguments) != 2 or arguments[0] != "--server":
        print("ERROR: after both opt-ins, provide --server <project .build executable>.", file=sys.stderr)
        return 2
    try:
        server = _project_server(arguments[1])
    except (OSError, ValueError) as exc:
        print("ERROR: SERVER_EXECUTABLE_UNAVAILABLE", file=sys.stderr)
        return 2

    client = None
    work_root: Path | None = None
    processes: list[subprocess.Popen[bytes]] = []
    cleanup_verified = False
    exit_code = 0
    try:
        client = _initialize_server(server)
        ready, reason, baseline = _safe_preflight(client)
        if not ready:
            print(f"SKIP: read-only desktop preflight {reason}; no fixture was built or launched.")
        else:
            BUILD_ROOT.mkdir(parents=True, exist_ok=True)
            work_root = Path(tempfile.mkdtemp(prefix="computer-use-observation-", dir=BUILD_ROOT))
            suffix = uuid.uuid4().hex
            root_token = uuid.uuid4().hex
            bundle_id = f"org.openai.maccontrol.synthetic-observation.{suffix}"
            marker = work_root / ".obs01-private-root"
            marker.write_text(root_token, encoding="utf-8")
            marker.chmod(0o600)
            _, executable = _build_fixture(work_root, bundle_id)

            first = _launch_fixture(executable, work_root, root_token)
            processes.append(first)
            first_ready = _wait_for_file(work_root / "ready.json", READY_TIMEOUT_SECONDS,
                                         "startup", process=first)
            if first_ready.get("pid") != first.pid or first_ready.get("bundle_id") != bundle_id:
                raise AssertionError("synthetic fixture identity receipt did not match its launched process")
            original_frontmost = baseline.get("frontmost_bundle_id")
            original_frontmost_name = baseline.get("frontmost_app")
            _assert_foreground_baseline(client, None, original_frontmost, original_frontmost_name)
            windows = first_ready.get("windows")
            if not isinstance(windows, list) or len(windows) != 2:
                raise AssertionError("fixture did not expose exactly two synthetic windows")
            window_ids = [item.get("window_number") for item in windows if isinstance(item, dict)]
            if len(window_ids) != 2 or any(not isinstance(value, int) or value <= 0 for value in window_ids) \
                    or window_ids[0] == window_ids[1]:
                raise AssertionError("fixture windows did not have two distinct native window IDs")

            observations = []
            for window_id in window_ids:
                metadata, image_valid, error = _computer_use(client, bundle_id, first.pid, window_id=window_id)
                _assert_foreground_baseline(client, metadata, original_frontmost, original_frontmost_name)
                if error is not None or metadata is None:
                    raise AssertionError("read-only computer-use observation failed for the synthetic window")
                _assert_paired(metadata, image_valid is True, bundle_id=bundle_id,
                               pid=first.pid, window_id=window_id)
                observations.append(metadata)
            size_buckets = sorted({_capture_size_bucket(metadata) for metadata in observations})

            _request_move(work_root, 0)
            moved, moved_image_valid, error = _computer_use(client, bundle_id, first.pid, window_id=window_ids[0])
            _assert_foreground_baseline(client, moved, original_frontmost, original_frontmost_name)
            if error is not None or moved is None:
                raise AssertionError("read-only observation failed after moving the synthetic window")
            _assert_paired(moved, moved_image_valid is True, bundle_id=bundle_id,
                           pid=first.pid, window_id=window_ids[0])
            size_buckets = sorted(set(size_buckets) | {_capture_size_bucket(moved)})
            if not _frame_changed(observations[0], moved):
                raise AssertionError("fresh observation did not report the synthetic window's moved frame")

            _stop_fixture(first)
            second_ready_path = work_root / "ready.json"
            second_ready_path.unlink(missing_ok=True)
            (work_root / "control.json").unlink(missing_ok=True)
            replacement = _launch_fixture(executable, work_root, root_token)
            processes.append(replacement)
            replacement_ready = _wait_for_file(second_ready_path, READY_TIMEOUT_SECONDS,
                                               "replacement startup", process=replacement)
            _assert_foreground_baseline(client, None, original_frontmost, original_frontmost_name)
            if replacement_ready.get("pid") != replacement.pid or replacement.pid == first.pid:
                raise AssertionError("replacement fixture did not have a new process identity")

            stale, stale_image_valid, stale_error = _computer_use(
                client, bundle_id, first.pid, window_id=window_ids[0])
            _assert_foreground_baseline(client, None, original_frontmost, original_frontmost_name)
            if stale is not None or stale_image_valid is not None or not isinstance(stale_error, dict) \
                    or stale_error.get("code") != "APP_NOT_FOUND":
                raise AssertionError("a replaced fixture process was not rejected by the exact PID check")

            replacement_windows = replacement_ready.get("windows")
            if not isinstance(replacement_windows, list) or len(replacement_windows) != 2:
                raise AssertionError("replacement fixture did not expose its synthetic windows")
            replacement_window_id = replacement_windows[0].get("window_number")
            current, current_image_valid, error = _computer_use(
                client, bundle_id, replacement.pid, window_id=replacement_window_id)
            _assert_foreground_baseline(client, current, original_frontmost, original_frontmost_name)
            if error is not None or current is None:
                raise AssertionError("fresh observation of the replacement process failed")
            _assert_paired(current, current_image_valid is True, bundle_id=bundle_id,
                           pid=replacement.pid, window_id=replacement_window_id)
            size_buckets = sorted(set(size_buckets) | {_capture_size_bucket(current)})

            print("PASS: read-only live MCP observations paired both exact synthetic windows; "
                  "a moved window paired to its fresh frame; replacement PID was rejected; "
                  f"foreground remained unchanged; image size buckets={','.join(size_buckets)}.")
            print("GAP: process/window/frame race and Stage Manager thumbnail-only behavior remain "
                  "synthetic-contract-only; no real app was observed.")
    except FixtureSafeSkip:
        print(_fixture_safe_skip_message())
    except (AssertionError, OSError, RuntimeError, subprocess.SubprocessError, TimeoutError) as exc:
        # Do not echo server payloads, process/window IDs, fixture titles, AX text, or paths.
        error_types = {AssertionError: "ASSERTION_FAILED", OSError: "LOCAL_IO_FAILED",
                       RuntimeError: "FIXTURE_RUNTIME_FAILED", subprocess.SubprocessError: "FIXTURE_BUILD_FAILED",
                       TimeoutError: "FIXTURE_TIMEOUT"}
        failure = next((value for error_type, value in error_types.items() if isinstance(exc, error_type)),
                       "FIXTURE_FAILED")
        print(f"FAIL: OBS-01 live synthetic fixture {failure}.", file=sys.stderr)
        exit_code = 1
    finally:
        cleanup_ok = True
        for process in reversed(processes):
            try:
                _stop_fixture(process)
            except (OSError, RuntimeError, subprocess.SubprocessError):
                cleanup_ok = False
        if client is not None:
            try:
                client.close()
            except Exception:
                cleanup_ok = False
        if work_root is not None and cleanup_ok:
            try:
                shutil.rmtree(work_root)
                cleanup_verified = not work_root.exists()
            except OSError:
                cleanup_verified = False
        elif work_root is None:
            cleanup_verified = True
        if not cleanup_verified:
            print("FAIL: synthetic fixture cleanup could not be verified; private .build fixture data was retained.",
                  file=sys.stderr)
            exit_code = 1
    return exit_code


class ObservationRunnerGateTests(unittest.TestCase):
    def test_default_ci_skips_before_path_validation_build_or_launch(self) -> None:
        output = io.StringIO()
        with patch.object(sys, "stdout", output), patch.object(
            sys, "stderr", io.StringIO()
        ), patch(__name__ + "._run_live", side_effect=AssertionError("must not run")):
            result = main(["--server", "/not/a/project/server"], environment={})
        self.assertEqual(result, 0)
        self.assertIn("SKIP:", output.getvalue())
        self.assertIn(RUN_ENV, output.getvalue())

    def test_idle_attestation_is_required_before_path_validation(self) -> None:
        output = io.StringIO()
        env = {RUN_ENV: "1", IDLE_ENV: ""}
        with patch.object(sys, "stdout", output), patch.object(
            sys, "stderr", io.StringIO()
        ), patch(__name__ + "._run_live", side_effect=AssertionError("must not run")):
            result = main(["--server", "/not/a/project/server"], environment=env)
        self.assertEqual(result, 0)
        self.assertIn(IDLE_ENV, output.getvalue())

    def test_idle_attestation_alone_does_not_open_the_live_gate(self) -> None:
        output = io.StringIO()
        env = {IDLE_ENV: IDLE_ATTESTATION}
        with patch.object(sys, "stdout", output), patch.object(
            sys, "stderr", io.StringIO()
        ), patch(__name__ + "._run_live", side_effect=AssertionError("must not run")):
            result = main(["--server", "/not/a/project/server"], environment=env)
        self.assertEqual(result, 0)
        self.assertIn(RUN_ENV, output.getvalue())

    def test_both_exact_attestations_open_only_the_live_gate(self) -> None:
        self.assertEqual(_opt_in_state({RUN_ENV: "1", IDLE_ENV: IDLE_ATTESTATION}), ("run", None))
        self.assertEqual(_opt_in_state({RUN_ENV: "true", IDLE_ENV: IDLE_ATTESTATION})[0], "skip")
        self.assertEqual(_opt_in_state({RUN_ENV: "1", IDLE_ENV: "yes"})[0], "skip")


class ObservationRunnerForegroundTests(unittest.TestCase):
    class StatusClient:
        def __init__(self, status: dict):
            self.status = status
            self.calls: list[str] = []

        def call(self, name: str, arguments: dict, timeout: int = 60):
            self.calls.append(name)
            return self.status, None

    def test_each_screenshot_checks_pid_change_flag_names_and_bundle_baseline(self) -> None:
        client = self.StatusClient({"frontmost_bundle_id": "com.example.foreground"})
        response = {"foreground_changed": False,
                    "foreground_app_before": "Foreground App",
                    "foreground_app_after": "Foreground App"}
        _assert_foreground_baseline(client, response, "com.example.foreground", "Foreground App")
        self.assertEqual(client.calls, ["mac_status"])

    def test_changed_screenshot_foreground_is_rejected_after_status_recheck(self) -> None:
        client = self.StatusClient({"frontmost_bundle_id": "com.example.foreground"})
        response = {"foreground_changed": True,
                    "foreground_app_before": "Foreground App",
                    "foreground_app_after": "Foreground App"}
        with self.assertRaisesRegex(AssertionError, "screenshot response"):
            _assert_foreground_baseline(client, response, "com.example.foreground", "Foreground App")
        self.assertEqual(client.calls, ["mac_status"])

    def test_expected_pid_refusal_still_rechecks_bundle_baseline(self) -> None:
        client = self.StatusClient({"frontmost_bundle_id": "com.example.foreground"})
        _assert_foreground_baseline(client, None, "com.example.foreground", "Foreground App")
        self.assertEqual(client.calls, ["mac_status"])

    def test_server_initialization_failure_closes_started_mcp_process(self) -> None:
        class FailingClient:
            closed = False

            def request(self, *_args, **_kwargs):
                raise RuntimeError("synthetic initialize failure")

            def notify(self, *_args, **_kwargs):
                raise AssertionError("notification must not run")

            def close(self):
                self.closed = True

        client = FailingClient()
        with patch.object(fixture_helpers, "MCPStdio", return_value=client):
            with self.assertRaisesRegex(RuntimeError, "synthetic initialize failure"):
                _initialize_server(Path("unused"))
        self.assertTrue(client.closed)


class ObservationRunnerSkipContractTests(unittest.TestCase):
    def test_child_safe_skip_uses_generic_reason_for_startup_or_layout_limits(self) -> None:
        message = _fixture_safe_skip_message()
        self.assertEqual(message, "SKIP: fixture_environment_unavailable; no fixture observation was attempted.")
        self.assertNotIn("activation_policy", message)
        self.assertNotIn("visible_frame", message)


def main(arguments: list[str] | None = None, environment: dict[str, str] | None = None) -> int:
    args = sys.argv[1:] if arguments is None else arguments
    if args == ["--self-test"]:
        suite = unittest.TestSuite([
            unittest.defaultTestLoader.loadTestsFromTestCase(ObservationRunnerGateTests),
            unittest.defaultTestLoader.loadTestsFromTestCase(ObservationRunnerForegroundTests),
            unittest.defaultTestLoader.loadTestsFromTestCase(ObservationRunnerSkipContractTests),
        ])
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1

    env = dict(os.environ) if environment is None else environment
    state, reason = _opt_in_state(env)
    if state == "skip":
        print(f"SKIP: {reason}; no path was resolved, fixture was built, or child was launched.")
        return 0
    return _run_live(args)


if __name__ == "__main__":
    raise SystemExit(main())
