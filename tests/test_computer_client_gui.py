"""Opt-in local integration of the SDK-free adapters with an AppKit receiver.

Default CI runs hermetic cleanup checks and takes the no-GUI skip path. The live
path uses hand-written provider-shaped objects and one unique BackgroundInputFixture.
"""

from __future__ import annotations

import base64
import binascii
import ctypes
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from typing import Any, Mapping
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "tests"))

from clients.maccontrol_computer import AnthropicComputerAdapter, OpenAIComputerAdapter  # noqa: E402
from protocol_environment import (  # noqa: E402
    NO_DESKTOP_SESSION, approve_before_launch, desktop_session_missing, wait_until_left_alone,
)
from test_background_input_fixture import (  # noqa: E402
    BUILD_ROOT,
    LSREGISTER,
    MCPStdio,
    assert_computer_use_frame,
    assert_front_unchanged,
    build_fixture,
    computer_use_request,
    cursor_sample,
    inspect_fixture_target,
    require_success,
    verify_screenshot_marker,
    wait_fixture_receipt,
)


RUN_ENVIRONMENT_VARIABLE = "MACCONTROL_RUN_ADAPTER_GUI"
IDLE_ENVIRONMENT_VARIABLE = "MACCONTROL_ADAPTER_GUI_USER_IDLE"
SERVER_ENVIRONMENT_VARIABLE = "MAC_CONTROL_SERVER"
MCP_TIMEOUT_SECONDS = 45
SHIFT_MODIFIER_MASK = 0x00020000
FIXTURE_STOP_GRACE_SECONDS = 8.0
FIXTURE_TERMINATE_GRACE_SECONDS = 4.0


class SafeSkip(RuntimeError):
    """The runner could not prove its local desktop preflight was safe."""


class RecordingMCPTransport:
    """An in-process adapter transport bound to one initialized local MCP stdio session."""

    def __init__(self, mcp: MCPStdio) -> None:
        self.mcp = mcp
        self.records: list[dict[str, Any]] = []

    def __call__(
        self, name: str, arguments: Mapping[str, Any], *, timeout: float,
    ) -> Mapping[str, Any]:
        response = self.mcp.request(
            "tools/call", {"name": name, "arguments": dict(arguments)}, timeout=timeout,
        )
        metadata = response.get("structuredContent")
        self.records.append({
            "action": arguments.get("action"),
            "input_screenshot_id": arguments.get("screenshot_id"),
            "metadata": dict(metadata) if isinstance(metadata, Mapping) else None,
        })
        return response


def _cursor_and_foreground(mcp: MCPStdio) -> tuple[tuple[float, float], tuple[str, str]]:
    status = require_success(mcp, "mac_status", {})
    cursor = cursor_sample(mcp)
    bundle_id = status.get("frontmost_bundle_id")
    app_name = status.get("frontmost_app")
    if cursor is None or not isinstance(bundle_id, str) or not bundle_id \
            or not isinstance(app_name, str) or not app_name:
        raise SafeSkip("MCP could not confirm a cursor position and known foreground app")
    return cursor, (bundle_id, app_name)


def _assert_safe_status(mcp: MCPStdio, bundle_id: str) -> None:
    status = require_success(mcp, "mac_status", {})
    curtain = require_success(mcp, "mac_curtain_status", {})
    if desktop_session_missing(status):
        raise SafeSkip(NO_DESKTOP_SESSION)
    if status.get("screen_locked") is not False:
        raise SafeSkip("MCP did not confirm an unlocked desktop")
    if status.get("display_available") is not True:
        raise SafeSkip("MCP did not confirm an available display")
    if status.get("screen_recording") is not True:
        raise SafeSkip("MCP did not confirm existing Screen Recording access")
    if status.get("accessibility") is not True:
        raise SafeSkip("MCP did not confirm existing Accessibility access")
    if status.get("curtain_state") != "off" or curtain.get("state") != "off" \
            or curtain.get("native_screen_locked") is not False:
        raise SafeSkip("MCP did not confirm Screen Curtain is off")
    if type(curtain.get("display_count")) is not int or curtain["display_count"] <= 0:
        raise SafeSkip("MCP did not confirm a live display for the local fixture")
    if status.get("frontmost_bundle_id") == bundle_id:
        raise SafeSkip("The unique fixture bundle is already frontmost")


def _preflight(
    mcp: MCPStdio,
    bundle_id: str,
    *,
    expected_foreground: tuple[str, str] | None = None,
    expected_cursor: tuple[float, float] | None = None,
) -> tuple[tuple[str, str], tuple[float, float]]:
    _assert_safe_status(mcp, bundle_id)
    cursor_before, foreground_before = _cursor_and_foreground(mcp)
    time.sleep(0.25)
    _assert_safe_status(mcp, bundle_id)
    cursor_after, foreground_after = _cursor_and_foreground(mcp)
    if cursor_after != cursor_before:
        raise SafeSkip("The cursor moved during the idle preflight")
    if foreground_after != foreground_before:
        raise SafeSkip("The foreground app changed during the idle preflight")
    if expected_cursor is not None and cursor_after != expected_cursor:
        raise SafeSkip("The cursor changed while the synthetic fixture was being prepared")
    if expected_foreground is not None and foreground_after != expected_foreground:
        raise SafeSkip("The foreground app changed while the synthetic fixture was being prepared")
    if not any(foreground_after):
        raise SafeSkip("MCP did not confirm a known non-fixture foreground app")
    return foreground_after, cursor_after


def _verify_desktop_unchanged(
    mcp: MCPStdio,
    foreground: tuple[str, str],
    cursor: tuple[float, float],
    bundle_id: str,
) -> None:
    assert_front_unchanged(mcp, foreground[0], foreground[1], bundle_id)
    current_cursor = cursor_sample(mcp)
    if current_cursor is None or current_cursor != cursor:
        raise AssertionError(f"The physical cursor changed during the background fixture acceptance: {cursor} to {current_cursor}")


def _provider_image(result: Any, provider: str) -> bytes:
    encoded: str | None = None
    if provider == "openai":
        output = getattr(result, "provider_output", None)
        image_url = output.get("output", {}).get("image_url") if isinstance(output, Mapping) else None
        prefix = "data:image/jpeg;base64,"
        if isinstance(image_url, str) and image_url.startswith(prefix):
            encoded = image_url[len(prefix):]
    elif provider == "anthropic":
        output = getattr(result, "provider_output", None)
        if isinstance(output, list) and len(output) == 1 and isinstance(output[0], Mapping):
            blocks = output[0].get("content")
            images = [block for block in blocks if isinstance(block, Mapping) and block.get("type") == "image"] \
                if isinstance(blocks, list) else []
            if len(images) == 1:
                source = images[0].get("source")
                if isinstance(source, Mapping) and source.get("media_type") == "image/jpeg":
                    encoded = source.get("data") if isinstance(source.get("data"), str) else None
    if encoded is None:
        raise AssertionError(f"The {provider} adapter did not return one JPEG screenshot")
    try:
        image = base64.b64decode(encoded, validate=True)
    except (binascii.Error, ValueError):
        raise AssertionError(f"The {provider} adapter returned invalid JPEG data") from None
    if len(image) < 4 or not image.startswith(b"\xff\xd8") or not image.endswith(b"\xff\xd9"):
        raise AssertionError(f"The {provider} adapter returned an incomplete JPEG")
    return image


def _adapter_frame(
    transport: RecordingMCPTransport,
    result: Any,
    provider: str,
    *,
    action: str,
    fixture_executable: Path,
    app: Path,
    suffix: str,
    fixture_pid: int,
) -> tuple[dict[str, Any], dict[str, Any]]:
    if not transport.records:
        raise AssertionError("The adapter did not call the local MCP transport")
    record = transport.records[-1]
    metadata = record.get("metadata")
    if record.get("action") != action or not isinstance(metadata, dict):
        raise AssertionError("The adapter transport did not return the expected local action")
    image = _provider_image(result, provider)
    target = assert_computer_use_frame(
        fixture_executable, app, suffix, metadata, image, fixture_pid=fixture_pid,
    )
    independently_inspected = inspect_fixture_target(fixture_executable, app, image)
    if independently_inspected != target:
        raise AssertionError("The provider-returned image did not match the fixture pixel inspector")
    return metadata, target


def _openai_call(call_id: str, action: dict[str, Any]) -> dict[str, Any]:
    return {
        "type": "computer_call",
        "call_id": call_id,
        "status": "completed",
        "pending_safety_checks": [],
        "actions": [action],
    }


def _anthropic_call(tool_id: str, name: str, tool_input: dict[str, Any]) -> dict[str, Any]:
    return {
        "stop_reason": "tool_use",
        "content": [{
            "type": "tool_use",
            "id": tool_id,
            "name": name,
            "toolset_name": "computer",
            "input": tool_input,
        }],
    }


def _fixture_pids(mcp: MCPStdio, bundle_id: str) -> list[int]:
    apps = require_success(mcp, "mac_list_apps", {}).get("apps", [])
    return [item["pid"] for item in apps if isinstance(item, Mapping)
            and item.get("bundle_id") == bundle_id
            and _is_fixture_pid(item.get("pid"))]


def _is_fixture_pid(value: Any) -> bool:
    return type(value) is int and value > 1


def _assert_pid_guard_contract() -> None:
    if _is_fixture_pid(True) or _is_fixture_pid(False) or _is_fixture_pid(1) \
            or _is_fixture_pid(0) or not _is_fixture_pid(2):
        raise AssertionError("Fixture PID validation must reject bool and reserved process IDs")


def _pid_exists(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError as exc:
        raise RuntimeError("Could not verify the unique fixture process during cleanup") from exc
    return True


def _process_executable_path(pid: int) -> Path | None:
    """Return the executable path reported by macOS for a running process."""

    if sys.platform != "darwin":
        return None
    try:
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        proc_pidpath = libproc.proc_pidpath
        proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
        proc_pidpath.restype = ctypes.c_int
        buffer = ctypes.create_string_buffer(4096)
        if proc_pidpath(pid, buffer, len(buffer)) <= 0:
            return None
        return Path(os.fsdecode(buffer.value))
    except (AttributeError, OSError):
        return None


def _fixture_process_is_running(pid: int, executable: Path) -> bool:
    """Confirm that pid still belongs to this UUID-scoped fixture executable."""

    if not _pid_exists(pid):
        return False
    actual_path = _process_executable_path(pid)
    if actual_path is None:
        if not _pid_exists(pid):
            return False
        raise RuntimeError("Could not verify the unique fixture executable path during cleanup")
    try:
        matches_fixture = actual_path.resolve(strict=True) == executable.resolve(strict=True)
    except OSError as exc:
        raise RuntimeError("Could not resolve the unique fixture executable path during cleanup") from exc
    if not matches_fixture:
        raise RuntimeError(
            "The live PID does not match the unique fixture executable; cleanup is unverified"
        )
    return True


def _signal_fixture_process(pid: int, executable: Path, requested_signal: int) -> None:
    """Signal the launched PID only while macOS reports the exact fixture executable."""

    if not _fixture_process_is_running(pid, executable):
        return
    try:
        os.kill(pid, requested_signal)
    except ProcessLookupError:
        pass
    except PermissionError as exc:
        raise RuntimeError("Could not signal the verified synthetic fixture process during cleanup") from exc


def _wait_for_fixture_process_exit(pid: int, executable: Path, timeout: float) -> bool:
    deadline = time.monotonic() + timeout
    while _fixture_process_is_running(pid, executable):
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.1)
    return True


def _stop_fixture_without_mcp(pid: int, executable: Path) -> None:
    """Fail-safe cleanup for MCP outages, limited to the confirmed fixture PID/path."""

    if not _fixture_process_is_running(pid, executable):
        return
    if _wait_for_fixture_process_exit(pid, executable, FIXTURE_STOP_GRACE_SECONDS):
        return
    _signal_fixture_process(pid, executable, signal.SIGTERM)
    if _wait_for_fixture_process_exit(pid, executable, FIXTURE_TERMINATE_GRACE_SECONDS):
        return
    _signal_fixture_process(pid, executable, signal.SIGKILL)
    if not _wait_for_fixture_process_exit(pid, executable, FIXTURE_TERMINATE_GRACE_SECONDS):
        raise RuntimeError("The verified unique synthetic fixture process did not terminate")


def _cleanup_fixture(
    *,
    mcp: MCPStdio,
    stop_path: Path,
    registered: bool,
    launch_attempted: bool,
    fixture_pid: int | None,
    fixture_executable: Path | None,
    bundle_id: str,
    app: Path,
    foreground: tuple[str, str] | None,
    cursor: tuple[float, float] | None,
) -> None:
    cleanup_failure: Exception | None = None
    used_local_fallback = False
    try:
        if launch_attempted:
            stop_path.write_text("stop\n", encoding="utf-8")

            def fixture_pids() -> list[int]:
                nonlocal used_local_fallback
                if used_local_fallback:
                    return []
                try:
                    return _fixture_pids(mcp, bundle_id)
                except Exception as exc:
                    if fixture_pid is None or fixture_executable is None:
                        raise RuntimeError(
                            "MCP app listing failed and the launched fixture PID/path were not both confirmed"
                        ) from exc
                    used_local_fallback = True
                    _stop_fixture_without_mcp(fixture_pid, fixture_executable)
                    return []

            deadline = time.monotonic() + FIXTURE_STOP_GRACE_SECONDS
            pids: list[int] = []
            while time.monotonic() < deadline:
                pids = fixture_pids()
                if fixture_pid is not None:
                    pids = [pid for pid in pids if pid == fixture_pid]
                if not pids:
                    break
                time.sleep(0.2)
            if pids:
                for pid in pids:
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                deadline = time.monotonic() + FIXTURE_TERMINATE_GRACE_SECONDS
                while time.monotonic() < deadline:
                    pids = fixture_pids()
                    if fixture_pid is not None:
                        pids = [pid for pid in pids if pid == fixture_pid]
                    if not pids:
                        break
                    time.sleep(0.1)
            remaining = fixture_pids()
            if fixture_pid is not None:
                remaining = [pid for pid in remaining if pid == fixture_pid]
            if remaining:
                # The PID is sourced from mac_launch_app/mac_list_apps for this UUID-only bundle.
                for pid in remaining:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                if fixture_pids():
                    raise RuntimeError("The unique synthetic fixture process did not terminate")
            if fixture_pid is not None and not used_local_fallback and _pid_exists(fixture_pid):
                raise RuntimeError("The launched synthetic fixture PID is still alive after cleanup")

        if foreground is not None and cursor is not None:
            _verify_desktop_unchanged(mcp, foreground, cursor, bundle_id)
    except Exception as exc:
        cleanup_failure = exc

    if registered:
        try:
            result = subprocess.run(
                [str(LSREGISTER), "-u", str(app)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
                timeout=20,
            )
            if result.returncode != 0:
                raise RuntimeError("Could not unregister the unique fixture from Launch Services")
        except Exception as exc:
            if cleanup_failure is None:
                cleanup_failure = exc
    if cleanup_failure is not None:
        raise cleanup_failure


class FixtureCleanupFallbackTests(unittest.TestCase):
    def _cleanup_after_mcp_failure(
        self,
        folder: Path,
        *,
        executable_path: Path,
        process_path: Path | None,
        active: dict[str, bool],
        signals: list[int],
    ) -> None:
        stop_path = folder / "stop-fixture"

        def fake_kill(pid: int, requested_signal: int) -> None:
            self.assertEqual(pid, 4242)
            if requested_signal == 0:
                if not active["value"]:
                    raise ProcessLookupError
                return
            signals.append(requested_signal)
            if requested_signal == signal.SIGTERM:
                active["value"] = False

        def fake_process_path(pid: int) -> Path | None:
            self.assertEqual(pid, 4242)
            return process_path if active["value"] else None

        with patch(__name__ + "._fixture_pids", side_effect=RuntimeError("MCP unavailable")), \
                patch(__name__ + "._process_executable_path", side_effect=fake_process_path), \
                patch(__name__ + ".os.kill", side_effect=fake_kill), \
                patch(__name__ + ".time.sleep"), \
                patch(__name__ + ".FIXTURE_STOP_GRACE_SECONDS", 0), \
                patch(__name__ + ".FIXTURE_TERMINATE_GRACE_SECONDS", 0):
            _cleanup_fixture(
                mcp=None,  # The MCP instance is unreachable after the synthetic failure.
                stop_path=stop_path,
                registered=False,
                launch_attempted=True,
                fixture_pid=4242,
                fixture_executable=executable_path,
                bundle_id="tw.com.eaman.MacControlTest.adapterfixture.unit",
                app=folder / "fixture.app",
                foreground=None,
                cursor=None,
            )

        self.assertEqual(stop_path.read_text(encoding="utf-8"), "stop\n")

    def test_mcp_failure_terminates_only_the_exact_fixture_executable(self) -> None:
        with tempfile.TemporaryDirectory(prefix="adapter-cleanup-exact-path-") as temporary:
            folder = Path(temporary)
            executable = folder / "BackgroundInputFixture"
            executable.write_text("fixture", encoding="utf-8")
            active = {"value": True}
            signals: list[int] = []

            self._cleanup_after_mcp_failure(
                folder,
                executable_path=executable,
                process_path=executable,
                active=active,
                signals=signals,
            )

        self.assertEqual(signals, [signal.SIGTERM])

    def test_mcp_failure_does_not_signal_a_pid_with_a_different_executable(self) -> None:
        with tempfile.TemporaryDirectory(prefix="adapter-cleanup-other-path-") as temporary:
            folder = Path(temporary)
            executable = folder / "BackgroundInputFixture"
            other_executable = folder / "other-process"
            executable.write_text("fixture", encoding="utf-8")
            other_executable.write_text("other", encoding="utf-8")
            active = {"value": True}
            signals: list[int] = []

            with self.assertRaisesRegex(
                RuntimeError,
                "live PID does not match the unique fixture executable; cleanup is unverified",
            ):
                self._cleanup_after_mcp_failure(
                    folder,
                    executable_path=executable,
                    process_path=other_executable,
                    active=active,
                    signals=signals,
                )

        self.assertTrue(active["value"])
        self.assertEqual(signals, [])

    def test_mcp_failure_fails_closed_when_process_identity_is_unavailable(self) -> None:
        with tempfile.TemporaryDirectory(prefix="adapter-cleanup-unknown-path-") as temporary:
            folder = Path(temporary)
            executable = folder / "BackgroundInputFixture"
            executable.write_text("fixture", encoding="utf-8")
            active = {"value": True}
            signals: list[int] = []
            stop_path = folder / "stop-fixture"

            def fake_kill(pid: int, requested_signal: int) -> None:
                self.assertEqual(pid, 4242)
                if requested_signal != 0:
                    signals.append(requested_signal)

            with patch(__name__ + "._fixture_pids", side_effect=RuntimeError("MCP unavailable")), \
                    patch(__name__ + "._process_executable_path", return_value=None), \
                    patch(__name__ + ".os.kill", side_effect=fake_kill), \
                    patch(__name__ + ".FIXTURE_STOP_GRACE_SECONDS", 0):
                with self.assertRaisesRegex(RuntimeError, "Could not verify the unique fixture executable path"):
                    _cleanup_fixture(
                        mcp=None,
                        stop_path=stop_path,
                        registered=False,
                        launch_attempted=True,
                        fixture_pid=4242,
                        fixture_executable=executable,
                        bundle_id="tw.com.eaman.MacControlTest.adapterfixture.unit",
                        app=folder / "fixture.app",
                        foreground=None,
                        cursor=None,
                    )

            self.assertTrue(active["value"])
            self.assertEqual(signals, [])


def _run_hermetic_cleanup_tests() -> bool:
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(FixtureCleanupFallbackTests)
    return unittest.TextTestRunner(verbosity=1).run(suite).wasSuccessful()


def _run_live(server: Path) -> tuple[str, bool]:
    suffix = uuid.uuid4().hex
    bundle_id = f"tw.com.eaman.MacControlTest.adapterfixture.{suffix}"
    mcp: MCPStdio | None = None
    app: Path | None = None
    stop_path: Path | None = None
    foreground: tuple[str, str] | None = None
    original_cursor: tuple[float, float] | None = None
    fixture_pid: int | None = None
    registered = False
    launch_attempted = False
    outcome = ""
    attempted_launch = False

    with tempfile.TemporaryDirectory(prefix="adapter-computer-use-fixture-", dir=BUILD_ROOT) as temp_name:
        folder = Path(temp_name)
        stop_path = folder / "stop-fixture"
        try:
            mcp = MCPStdio(server)
            mcp.request("initialize", {
                "protocolVersion": "2025-11-25",
                "capabilities": {},
                "clientInfo": {"name": "adapter-local-fixture", "version": "1"},
            })
            mcp.notify("notifications/initialized")
            approve_before_launch(mcp, bundle_id)
            wait_until_left_alone(mcp)

            foreground, original_cursor = _preflight(mcp, bundle_id)
            existing = require_success(mcp, "mac_list_apps", {}).get("apps", [])
            if any(isinstance(item, Mapping) and item.get("bundle_id") == bundle_id for item in existing):
                raise RuntimeError("The UUID-scoped fixture bundle unexpectedly already exists")

            app, fixture_executable = build_fixture(folder, bundle_id, suffix, ax_opaque=True)
            _preflight(
                mcp, bundle_id, expected_foreground=foreground, expected_cursor=original_cursor,
            )
            if not LSREGISTER.is_file():
                raise RuntimeError("The system Launch Services unregister utility is unavailable")
            registered = True
            subprocess.run(
                [str(fixture_executable), "--register"], cwd=app, check=True,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20,
            )
            _verify_desktop_unchanged(mcp, foreground, original_cursor, bundle_id)

            launch_attempted = True
            attempted_launch = True
            launched, launch_error = mcp.call(
                "mac_launch_app", {"bundle_id": bundle_id, "background": True}, timeout=30,
            )
            if launch_error is not None:
                if launch_error.get("code") == "APP_NOT_FOUND":
                    raise SafeSkip("Launch Services could not resolve the unique temporary fixture bundle")
                raise RuntimeError(f"mac_launch_app failed ({launch_error.get('code') or 'unknown'})")
            if launched.get("bundle_id") != bundle_id or launched.get("active") is not False \
                    or not _is_fixture_pid(launched.get("pid")):
                raise AssertionError("The unique fixture did not launch in background with a confirmed PID")
            fixture_pid = launched["pid"]
            processes = [item for item in require_success(mcp, "mac_list_apps", {}).get("apps", [])
                         if isinstance(item, Mapping) and item.get("bundle_id") == bundle_id]
            if len(processes) != 1 or processes[0].get("pid") != fixture_pid or processes[0].get("active") is not False:
                raise AssertionError("mac_list_apps did not confirm exactly the unique background fixture process")
            _verify_desktop_unchanged(mcp, foreground, original_cursor, bundle_id)

            receipt_path = folder / "fixture-receipt.json"
            initial_receipt = wait_fixture_receipt(
                receipt_path, mouse_down=0, mouse_up=0, clicks=0,
                text="", enters=0, focused=None, mcp=mcp,
                bundle_id=bundle_id, expected_pid=fixture_pid,
            )
            if initial_receipt.get("ax_opaque") is not True \
                    or initial_receipt.get("accessibility_windows_exposed_count") != 0:
                raise AssertionError("The synthetic receiver did not confirm its AX-opaque mode")

            transport = RecordingMCPTransport(mcp)
            openai = OpenAIComputerAdapter(
                transport, app=bundle_id, full_resolution=True, timeout=MCP_TIMEOUT_SECONDS,
            )
            openai_screen = openai.handle_call(
                _openai_call(uuid.uuid4().hex, {"type": "screenshot"}),
            )
            first_screenshot, first_target = _adapter_frame(
                transport, openai_screen, "openai", action="screenshot",
                fixture_executable=fixture_executable, app=app, suffix=suffix,
                fixture_pid=fixture_pid,
            )
            if first_target.get("clicked") is not False:
                raise AssertionError("The OpenAI screenshot did not show the untouched receiver target")

            openai_click = openai.handle_call(
                _openai_call(uuid.uuid4().hex, {
                    "type": "click", "button": "left",
                    "x": round(first_target["x"]), "y": round(first_target["y"]), "keys": ["SHIFT"],
                }),
            )
            if not transport.records[-1].get("input_screenshot_id") \
                    or transport.records[-1]["input_screenshot_id"] != first_screenshot.get("screenshot_id"):
                raise AssertionError("The OpenAI Shift-click did not consume its exact fresh screenshot token")
            openai_fresh, openai_target = _adapter_frame(
                transport, openai_click, "openai", action="click",
                fixture_executable=fixture_executable, app=app, suffix=suffix,
                fixture_pid=fixture_pid,
            )
            if openai_fresh.get("screenshot_id") == first_screenshot.get("screenshot_id") \
                    or openai_target.get("clicked") is not True:
                raise AssertionError("The OpenAI Shift-click did not return a fresh clicked screenshot")
            shift_receipt = wait_fixture_receipt(
                receipt_path, mouse_down=1, mouse_up=1, clicks=1,
                text="", enters=0, focused=None, mcp=mcp,
                bundle_id=bundle_id, expected_pid=fixture_pid,
            )
            if shift_receipt.get("mouse_down_modifier_masks") != [SHIFT_MODIFIER_MASK] \
                    or shift_receipt.get("mouse_up_modifier_masks") != [SHIFT_MODIFIER_MASK]:
                raise AssertionError("The receiver did not record exactly one Shift-modified down/up pair")
            _verify_desktop_unchanged(mcp, foreground, original_cursor, bundle_id)

            direct_capture, direct_image, direct_error = computer_use_request(
                mcp, bundle_id, "screenshot", background=True, full_resolution=True,
            )
            if direct_error is not None:
                raise AssertionError("Fresh receiver read-back screenshot failed")
            direct_target = assert_computer_use_frame(
                fixture_executable, app, suffix, direct_capture, direct_image,
                fixture_pid=fixture_pid,
            )
            if direct_capture.get("screenshot_id") == openai_fresh.get("screenshot_id") \
                    or direct_target.get("clicked") is not True:
                raise AssertionError("The independent receiver read-back was not a fresh clicked screenshot")
            _verify_desktop_unchanged(mcp, foreground, original_cursor, bundle_id)

            anthropic = AnthropicComputerAdapter(
                transport, app=bundle_id, full_resolution=True, timeout=MCP_TIMEOUT_SECONDS,
            )
            anthropic_screen = anthropic.handle_response(
                _anthropic_call(uuid.uuid4().hex, "screenshot", {}),
            )
            anthropic_screenshot, anthropic_target = _adapter_frame(
                transport, anthropic_screen, "anthropic", action="screenshot",
                fixture_executable=fixture_executable, app=app, suffix=suffix,
                fixture_pid=fixture_pid,
            )
            if anthropic_target.get("clicked") is not True:
                raise AssertionError("The Anthropic screenshot did not preserve the first receiver click")

            anthropic_click = anthropic.handle_response(
                _anthropic_call(uuid.uuid4().hex, "left_click", {
                    "coordinate": [round(anthropic_target["x"]), round(anthropic_target["y"])],
                }),
            )
            if not transport.records[-1].get("input_screenshot_id") \
                    or transport.records[-1]["input_screenshot_id"] != anthropic_screenshot.get("screenshot_id"):
                raise AssertionError("The Anthropic click did not consume its exact fresh screenshot token")
            anthropic_fresh, anthropic_after_target = _adapter_frame(
                transport, anthropic_click, "anthropic", action="click",
                fixture_executable=fixture_executable, app=app, suffix=suffix,
                fixture_pid=fixture_pid,
            )
            if anthropic_fresh.get("screenshot_id") == anthropic_screenshot.get("screenshot_id") \
                    or anthropic_after_target.get("clicked") is not True:
                raise AssertionError("The Anthropic click did not return a fresh clicked screenshot")

            final_receipt = wait_fixture_receipt(
                receipt_path, mouse_down=2, mouse_up=2, clicks=2,
                text="", enters=0, focused=None, mcp=mcp,
                bundle_id=bundle_id, expected_pid=fixture_pid,
            )
            if final_receipt.get("mouse_down_modifier_masks") != [SHIFT_MODIFIER_MASK, 0] \
                    or final_receipt.get("mouse_up_modifier_masks") != [SHIFT_MODIFIER_MASK, 0]:
                raise AssertionError("The receiver did not record exactly one Shift click and one plain click")
            if [record.get("action") for record in transport.records] != [
                    "screenshot", "click", "screenshot", "click"]:
                raise AssertionError("The adapters did not dispatch the expected four local MCP actions")
            if openai_click.mcp_evidence.get("event_posted") is not True \
                    or openai_click.mcp_evidence.get("delivered") != "unknown" \
                    or anthropic_click.mcp_evidence.get("event_posted") is not True \
                    or anthropic_click.mcp_evidence.get("delivered") != "unknown":
                raise AssertionError("The adapters did not preserve MacControl's posted-but-unverified evidence")
            _verify_desktop_unchanged(mcp, foreground, original_cursor, bundle_id)
            outcome = "PASS: OpenAI Shift-click and Anthropic plain-click reached only the synthetic receiver; fresh screenshots, exact event counts and modifier masks, foreground, and cursor were verified."
        except SafeSkip as exc:
            outcome = f"SKIP: {exc}"
        finally:
            try:
                if mcp is not None and stop_path is not None and app is not None:
                    _cleanup_fixture(
                        mcp=mcp,
                        stop_path=stop_path,
                        registered=registered,
                        launch_attempted=launch_attempted,
                        fixture_pid=fixture_pid,
                        fixture_executable=fixture_executable,
                        bundle_id=bundle_id,
                        app=app,
                        foreground=foreground,
                        cursor=original_cursor,
                    )
                elif registered and app is not None:
                    result = subprocess.run(
                        [str(LSREGISTER), "-u", str(app)], stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL, check=False, timeout=20,
                    )
                    if result.returncode != 0:
                        raise RuntimeError("Could not unregister the unique fixture from Launch Services")
            finally:
                if mcp is not None:
                    mcp.close()

    if not outcome:
        raise AssertionError("The local adapter integration ended without a result")
    return outcome, attempted_launch


def main() -> int:
    _assert_pid_guard_contract()
    if not _run_hermetic_cleanup_tests():
        return 1
    if os.environ.get(RUN_ENVIRONMENT_VARIABLE) != "1":
        print(
            f"SKIP: set {RUN_ENVIRONMENT_VARIABLE}=1 to request the local adapter GUI acceptance; "
            "the default CI path never starts a server or GUI fixture."
        )
        return 0

    if os.environ.get(IDLE_ENVIRONMENT_VARIABLE) != "1":
        print(
            f"SKIP: explicit idle confirmation is missing ({IDLE_ENVIRONMENT_VARIABLE}=1); "
            "no server or GUI process was started."
        )
        return 0

    server_value = os.environ.get(SERVER_ENVIRONMENT_VARIABLE)
    if not server_value:
        print(
            f"ERROR: set {SERVER_ENVIRONMENT_VARIABLE} to a local MCP server executable; "
            "no server or GUI process was started.",
            file=sys.stderr,
        )
        return 2

    server = Path(server_value).expanduser()
    if not server.is_file() or not os.access(server, os.X_OK):
        print(
            f"ERROR: {SERVER_ENVIRONMENT_VARIABLE} must name an executable local MCP server; "
            "no server or GUI process was started.",
            file=sys.stderr,
        )
        return 2

    if not BUILD_ROOT.is_dir():
        print("ERROR: the project .build directory is missing; no server or GUI process was started.", file=sys.stderr)
        return 2
    if not LSREGISTER.is_file():
        print("ERROR: Launch Services unregister utility is unavailable; no fixture was registered.", file=sys.stderr)
        return 2
    try:
        outcome, attempted_launch = _run_live(server.resolve())
    except SafeSkip as exc:
        print(f"SKIP: {exc}; no fixture was launched.")
        return 0
    except Exception as exc:
        print(f"FAIL: local adapter fixture acceptance failed: {exc}", file=sys.stderr)
        return 1
    if outcome.startswith("SKIP:"):
        suffix = " Fixture cleanup was verified." if attempted_launch else " No fixture was launched."
        print(outcome + ";" + suffix)
        return 0
    print(outcome)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
