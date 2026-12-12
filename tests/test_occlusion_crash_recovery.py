"""Crash/restart contracts plus an opt-in live MCP recovery scenario.

Offline checks run by default, including a real OS-process death/restart around the production
recovery manager with a file-backed synthetic controller. It does not launch a GUI or call SkyLight:
  python3 -B tests/test_occlusion_crash_recovery.py

The live path is opt-in and requires an unlocked, attended desktop with Screen Recording and
Accessibility already granted:
  MACCONTROL_RUN_OCCLUSION_CRASH_RECOVERY=1 \
  MAC_CONTROL_SERVER="$PWD/.build/mac-control-mcp" \
    python3 -B tests/test_occlusion_crash_recovery.py

The optional live path launches one uniquely named synthetic fixture and SIGKILLs only its directly
spawned, path-verified MCP child. It does not send mouse, keyboard, or HID input, activate an app,
change macOS settings, or kill an app process. The fixture stays covered across fresh-helper startup,
and no screenshot is requested after the crash. Since a fixture-side SkyLight connection cannot
verify the MCP process's private connection state, journal cleanup alone is reported as inconclusive
for native SPI restoration; the live test skips at that point instead of claiming a pass.
"""

from __future__ import annotations

import ast
import ctypes
import fcntl
import json
import os
import signal
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from typing import Any
from unittest.mock import patch

import test_window_occlusion_keep_alive as occlusion


ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = ROOT / ".build"
RUN_ENV = "MACCONTROL_RUN_OCCLUSION_CRASH_RECOVERY"
ENV_SKIP = (
    f"Live crash-recovery acceptance is opt-in; set {RUN_ENV}=1 and "
    "MAC_CONTROL_SERVER=$PWD/.build/mac-control-mcp"
)


def darwin_user_temp_directory() -> Path:
    """Query the same per-user Darwin temp directory that Swift confstr uses."""
    getconf = Path("/usr/bin/getconf")
    if sys.platform != "darwin" or not getconf.is_file():
        raise unittest.SkipTest("Cannot query the per-user Darwin temp directory on this system")
    try:
        result = subprocess.run(
            [str(getconf), "DARWIN_USER_TEMP_DIR"], stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=3, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise unittest.SkipTest(f"Could not query DARWIN_USER_TEMP_DIR: {error}") from None
    if result.returncode != 0 or len(result.stdout) > 4096 or len(result.stderr) > 4096:
        raise unittest.SkipTest("getconf could not return a bounded DARWIN_USER_TEMP_DIR result")
    try:
        output = result.stdout.decode("utf-8", errors="strict")
        lines = output.splitlines()
        if len(lines) != 1 or not lines[0] or lines[0] != lines[0].strip():
            raise ValueError("expected one canonical path line")
        reported = Path(lines[0])
        if not reported.is_absolute():
            raise ValueError("reported path is not absolute")
        resolved = reported.resolve(strict=True)
        info = resolved.stat()
        if not resolved.is_dir() or info.st_uid != os.getuid():
            raise ValueError("reported path is not a per-user directory")
        return resolved
    except (OSError, UnicodeDecodeError, ValueError) as error:
        raise unittest.SkipTest(f"DARWIN_USER_TEMP_DIR result failed validation: {error}") from None


def read_keepalive_journal_path() -> Path:
    return darwin_user_temp_directory() / "mac-control-occlusion-keepalive-state.json"


def missing_occlusion_interface_references() -> list[str]:
    """Keep every attribute used from the shared test module backed by a real helper."""
    source = Path(__file__).read_text(encoding="utf-8")
    tree = ast.parse(source, filename=str(__file__))
    referenced = {
        node.attr for node in ast.walk(tree)
        if isinstance(node, ast.Attribute)
        and isinstance(node.value, ast.Name)
        and node.value.id == "occlusion"
    }
    return sorted(name for name in referenced if not hasattr(occlusion, name))


def exact_int(value: Any, minimum: int = 0) -> bool:
    return type(value) is int and value >= minimum


def validate_test_server_path(server: Path, build_root: Path) -> Path:
    """Require the live test binary to be the project-owned build output."""
    try:
        resolved_root = build_root.resolve(strict=True)
        resolved_server = server.resolve(strict=True)
    except OSError as error:
        raise AssertionError(f"Cannot resolve the test MCP server/build directory: {error}") from None
    try:
        relative = resolved_server.relative_to(resolved_root)
    except ValueError:
        raise AssertionError("Refusing to launch or signal an MCP executable outside this project's .build directory") from None
    if len(relative.parts) != 1 or relative.name != "mac-control-mcp":
        raise AssertionError("Refusing an unexpected MCP executable; expected .build/mac-control-mcp")
    try:
        info = resolved_server.stat()
    except OSError as error:
        raise AssertionError(f"Cannot inspect the test MCP executable: {error}") from None
    if not stat.S_ISREG(info.st_mode) or not os.access(resolved_server, os.X_OK):
        raise AssertionError("The test MCP server is not a regular executable file")
    if info.st_uid != os.getuid():
        raise AssertionError("The test MCP executable is not owned by the current user")
    return resolved_server


def validate_child_identity(child_pid: Any, child_is_live: Any, actual_executable: Any,
                            expected_executable: Any, controller_pid: Any) -> None:
    """Fail closed unless this is the still-live child launched for this test."""
    if not exact_int(child_pid, 2) or not exact_int(controller_pid, 2) or child_pid == controller_pid:
        raise AssertionError("Refusing SIGKILL: launched child PID is invalid or names the test process")
    if child_is_live is not True:
        raise AssertionError("Refusing SIGKILL: the launched test child is no longer live")
    try:
        actual = Path(actual_executable).resolve(strict=True)
        expected = Path(expected_executable).resolve(strict=True)
    except (OSError, TypeError, ValueError):
        raise AssertionError("Refusing SIGKILL: launched child executable identity could not be verified") from None
    if actual != expected:
        raise AssertionError("Refusing SIGKILL: child executable does not match the exact test binary")


def validate_journal(payload: Any, *, server_pid: int, fixture_pid: int, window_id: int,
                     original_enabled: bool | None = None) -> dict[str, Any]:
    """Validate every persisted identity/value field before intentionally crashing a helper."""
    if not isinstance(payload, dict):
        raise AssertionError("Keep-alive journal is not a JSON object")
    server, target = payload.get("server"), payload.get("target")
    if not isinstance(server, dict) or not isinstance(target, dict):
        raise AssertionError("Keep-alive journal is missing process/window identity records")
    if not exact_int(server.get("pid"), 2) or server.get("pid") != server_pid:
        raise AssertionError("Keep-alive journal does not belong to the exact helper child being crashed")
    if not exact_int(target.get("pid"), 2) or target.get("pid") != fixture_pid \
            or not exact_int(target.get("windowID"), 1) or target.get("windowID") != window_id:
        raise AssertionError("Keep-alive journal does not identify the exact synthetic fixture window")
    for identity, label in ((server, "helper process"), (target, "target window process")):
        if not exact_int(identity.get("processStartSeconds")) \
                or not exact_int(identity.get("processStartMicroseconds")) \
                or identity["processStartMicroseconds"] > 999_999:
            raise AssertionError(f"Keep-alive journal has malformed {label} start-time identity")
    previous = payload.get("previousNotificationsEnabled")
    if type(previous) is not bool:
        raise AssertionError("Keep-alive journal did not record a boolean prior private state")
    if original_enabled is not None and previous is not original_enabled:
        raise AssertionError("Keep-alive journal did not preserve the expected synthetic prior state")
    return payload


def read_journal(path: Path, *, server_pid: int, fixture_pid: int, window_id: int,
                 original_enabled: bool | None = None) -> dict[str, Any]:
    try:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise AssertionError("Keep-alive journal is not private to the current user")
        payload = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise AssertionError("Keep-alive journal was not written before the helper crash") from None
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise AssertionError(f"Could not validate keep-alive journal before the helper crash: {error}") from None
    return validate_journal(payload, server_pid=server_pid, fixture_pid=fixture_pid,
                             window_id=window_id, original_enabled=original_enabled)


def process_executable_path(pid: int) -> Path:
    """Read the actual executable path through libproc before the one intentional SIGKILL."""
    if sys.platform != "darwin":
        raise AssertionError("Live crash-recovery acceptance is supported only on macOS")
    try:
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        proc_pidpath = libproc.proc_pidpath
        proc_pidpath.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32)
        proc_pidpath.restype = ctypes.c_int
        buffer = ctypes.create_string_buffer(4096)
        length = proc_pidpath(pid, buffer, ctypes.sizeof(buffer))
    except (OSError, AttributeError):
        raise AssertionError("Could not load macOS libproc to verify the launched child executable") from None
    if length <= 0:
        raise AssertionError("Could not read the launched test child's executable path")
    try:
        return Path(os.fsdecode(buffer.value)).resolve(strict=True)
    except OSError:
        raise AssertionError("The launched test child's executable path is unavailable") from None


def kill_exact_test_mcp(mcp: occlusion.MCPStdio, executable: Path) -> None:
    process = mcp.process
    pid = process.pid
    actual = process_executable_path(pid)
    validate_child_identity(pid, process.poll() is None, actual, executable, os.getpid())
    # Signal only the Popen child PID. Never signal a process group or search for a process by name.
    os.kill(pid, signal.SIGKILL)
    try:
        code = process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        raise AssertionError("The test MCP child did not exit after its direct SIGKILL") from None
    if code != -signal.SIGKILL:
        raise AssertionError(f"The test MCP child exited with unexpected status {code} after SIGKILL")
    mcp.close()


def assert_journal_cleared(path: Path, timeout: float = 3.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not os.path.lexists(path):
            return
        time.sleep(0.05)
    raise AssertionError("Fresh MCP startup did not remove the abandoned keep-alive journal")


def compile_process_recovery_harness(directory: Path) -> Path:
    swiftc = shutil.which("swiftc")
    if not swiftc:
        raise AssertionError("swiftc is required for the offline process crash/restart contract")
    binary = directory / "window-occlusion-crash-recovery-harness"
    cache = directory / "module-cache"
    command = [
        swiftc, "-module-cache-path", str(cache), "-parse-as-library",
        str(ROOT / "Sources/MacControl/Failure.swift"),
        str(ROOT / "Sources/Shared/JSON.swift"),
        str(ROOT / "Sources/Shared/Cancellation.swift"),
        str(ROOT / "Sources/MacControl/SharedLock.swift"),
        str(ROOT / "Sources/MacControl/WindowOcclusionKeepAlive.swift"),
        str(ROOT / "tests/WindowOcclusionCrashRecoveryHarness.swift"),
        "-o", str(binary),
    ]
    try:
        result = subprocess.run(command, cwd=ROOT, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                timeout=120, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise AssertionError(f"Could not compile the offline crash/recovery harness: {error}") from None
    if result.returncode != 0:
        detail = result.stderr.decode("utf-8", errors="replace")[-6000:]
        raise AssertionError(f"Offline crash/recovery harness compilation failed:\n{detail}")
    return binary.resolve(strict=True)


def remove_unique_harness_lock(run_id: str) -> None:
    """Remove only this run's lock file after verifying ownership and that it is unlocked."""
    path = darwin_user_temp_directory() / f"mac-control-occlusion-crash-harness-{run_id}.lock"
    try:
        before = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISREG(before.st_mode) or before.st_uid != os.getuid() or before.st_mode & 0o077:
        raise AssertionError("Refusing to remove a non-private or unexpected crash-harness lock file")
    flags = os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    descriptor = os.open(path, flags)
    try:
        opened = os.fstat(descriptor)
        current = path.lstat()
        if (not stat.S_ISREG(opened.st_mode) or opened.st_uid != os.getuid()
                or (opened.st_dev, opened.st_ino) != (current.st_dev, current.st_ino)):
            raise AssertionError("Crash-harness lock file identity changed during cleanup")
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise AssertionError("Refusing to remove a crash-harness lock file that is still held") from None
        path.unlink()
    finally:
        os.close(descriptor)


def run_offline_process_crash_recovery() -> None:
    """Crash one exact harness child and recover with the production manager in a fresh process."""
    if sys.platform != "darwin":
        raise unittest.SkipTest("OS-process manager recovery contract requires macOS proc identity APIs")
    if not BUILD_ROOT.exists():
        BUILD_ROOT.mkdir()
    try:
        resolved_build = BUILD_ROOT.resolve(strict=True)
        if not resolved_build.is_relative_to(ROOT.resolve(strict=True)):
            raise AssertionError("Refusing to build the crash harness outside this repository's .build directory")
    except OSError as error:
        raise AssertionError(f"Cannot validate the project build directory: {error}") from None

    with tempfile.TemporaryDirectory(prefix="occlusion-process-recovery-", dir=BUILD_ROOT) as temp_name:
        directory = Path(temp_name).resolve(strict=True)
        harness = compile_process_recovery_harness(directory)
        run_id = uuid.uuid4().hex
        target_pid = os.getpid()
        target_window_id = int.from_bytes(uuid.uuid4().bytes[:4], "big") or 1
        state_path = directory / "controller-state.json"
        journal_path = directory / "keepalive-journal.json"
        ready_path = directory / "armed.json"
        initial_state = {"windowID": target_window_id, "enabled": True, "setValues": []}
        state_path.write_text(json.dumps(initial_state, sort_keys=True), encoding="utf-8")
        state_path.chmod(0o600)

        caller_tmp_a = directory / "caller-tmp-a"
        caller_tmp_b = directory / "caller-tmp-b"
        caller_tmp_a.mkdir()
        caller_tmp_b.mkdir()
        arm_environment = os.environ.copy()
        arm_environment["TMPDIR"] = str(caller_tmp_a)
        recover_environment = os.environ.copy()
        recover_environment["TMPDIR"] = str(caller_tmp_b)

        arm_process: subprocess.Popen[bytes] | None = None
        try:
            arm_process = subprocess.Popen(
                [str(harness), "arm", run_id, str(directory), str(target_pid), str(target_window_id)],
                cwd=ROOT, env=arm_environment, stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
            )
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline and not ready_path.exists():
                if arm_process.poll() is not None:
                    detail = (arm_process.stderr.read() if arm_process.stderr else b"").decode(
                        "utf-8", errors="replace")[-4000:]
                    if arm_process.stderr:
                        arm_process.stderr.close()
                    raise AssertionError(f"Arm harness exited before readiness ({arm_process.returncode}): {detail}")
                time.sleep(0.05)
            if not ready_path.exists():
                raise AssertionError("Arm harness did not report readiness before timeout")
            ready = json.loads(ready_path.read_text(encoding="utf-8"))
            if ready != {"ready": True, "pid": arm_process.pid}:
                raise AssertionError(f"Arm harness reported an unexpected child identity: {ready!r}")
            record = read_journal(journal_path, server_pid=arm_process.pid,
                                  fixture_pid=target_pid, window_id=target_window_id,
                                  original_enabled=True)
            state = json.loads(state_path.read_text(encoding="utf-8"))
            if state != {"windowID": target_window_id, "enabled": False, "setValues": [False]}:
                raise AssertionError(f"Fake controller did not record the expected armed state: {state!r}")

            actual_executable = process_executable_path(arm_process.pid)
            validate_child_identity(arm_process.pid, arm_process.poll() is None,
                                    actual_executable, harness, os.getpid())
            os.kill(arm_process.pid, signal.SIGKILL)
            try:
                exit_code = arm_process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                raise AssertionError("The exact arm harness child did not exit after direct SIGKILL") from None
            if exit_code != -signal.SIGKILL:
                raise AssertionError(f"Arm harness exited with unexpected SIGKILL status {exit_code}")
            if arm_process.stderr:
                arm_process.stderr.close()
            arm_process = None

            try:
                recovered = subprocess.run(
                    [str(harness), "recover", run_id, str(directory), str(target_pid), str(target_window_id)],
                    cwd=ROOT, env=recover_environment, stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15, check=False,
                )
            except (OSError, subprocess.TimeoutExpired) as error:
                raise AssertionError(f"Fresh process could not recover the journal: {error}") from None
            if recovered.returncode != 0:
                detail = recovered.stderr.decode("utf-8", errors="replace")[-4000:]
                raise AssertionError(f"Fresh recovery process failed ({recovered.returncode}): {detail}")
            result = json.loads(recovered.stdout.decode("utf-8", errors="strict"))
            expected = {"recovered": True, "enabled": True, "set_values": [False, True],
                        "journal_cleared": True, "lock_reacquired": True}
            if result != expected:
                raise AssertionError(f"Fresh process reported unexpected recovery evidence: {result!r}")
            if os.path.lexists(journal_path):
                raise AssertionError("Fresh process left the synthetic recovery journal behind")
            state = json.loads(state_path.read_text(encoding="utf-8"))
            if state != {"windowID": target_window_id, "enabled": True, "setValues": [False, True]}:
                raise AssertionError(f"Fresh process did not restore the fake controller state: {state!r}")
            if record["previousNotificationsEnabled"] is not True:
                raise AssertionError("The production journal did not retain the expected prior fake state")
        finally:
            try:
                if arm_process is not None and arm_process.poll() is None:
                    actual_executable = process_executable_path(arm_process.pid)
                    validate_child_identity(arm_process.pid, True, actual_executable, harness, os.getpid())
                    os.kill(arm_process.pid, signal.SIGKILL)
                    arm_process.wait(timeout=10)
                if arm_process is not None and arm_process.stderr:
                    arm_process.stderr.close()
            finally:
                remove_unique_harness_lock(run_id)


def assert_status_and_pointer(mcp: occlusion.MCPStdio, original_bundle: str, original_name: str,
                              original_pid: int, original_cursor: tuple[float, float]) -> None:
    status, _ = occlusion.require_success(mcp, "mac_status", {})
    occlusion.assert_desktop_ready(unittest.TestCase(), status, original_bundle, original_name)
    if occlusion.active_app_pid(mcp, original_bundle) != original_pid:
        raise AssertionError("The original foreground process changed during crash recovery")
    if occlusion.sample_cursor(status) != original_cursor:
        raise AssertionError("The pointer moved during crash recovery")


class OcclusionCrashRecoveryContractTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "production process identity recovery requires macOS")
    def test_real_manager_recovers_fake_controller_after_exact_child_sigkill(self) -> None:
        run_offline_process_crash_recovery()

    def test_journal_path_ignores_caller_tmpdir_override(self) -> None:
        system_temp = darwin_user_temp_directory()
        with tempfile.TemporaryDirectory(prefix="occlusion-crash-tmpdir-") as override_name:
            override = Path(override_name).resolve()
            with patch.dict(os.environ, {"TMPDIR": str(override)}):
                journal_path = read_keepalive_journal_path()
            self.assertEqual(journal_path.parent, system_temp)
            self.assertNotEqual(journal_path.parent, override)
            self.assertEqual(journal_path.name, "mac-control-occlusion-keepalive-state.json")

    def test_shared_occlusion_module_provides_every_referenced_helper(self) -> None:
        self.assertEqual([], missing_occlusion_interface_references())

    def test_journal_requires_exact_helper_and_synthetic_window_identity(self) -> None:
        payload = {
            "server": {"pid": 110, "processStartSeconds": 10, "processStartMicroseconds": 20},
            "target": {"pid": 220, "processStartSeconds": 30, "processStartMicroseconds": 40,
                       "windowID": 330},
            "previousNotificationsEnabled": True,
        }
        self.assertEqual(validate_journal(payload, server_pid=110, fixture_pid=220, window_id=330,
                                          original_enabled=True), payload)
        for bad_server, bad_fixture, bad_window in ((111, 220, 330), (110, 221, 330), (110, 220, 331)):
            with self.subTest(server=bad_server, fixture=bad_fixture, window=bad_window):
                with self.assertRaises(AssertionError):
                    validate_journal(payload, server_pid=bad_server, fixture_pid=bad_fixture,
                                     window_id=bad_window, original_enabled=True)

    def test_journal_rejects_boolean_pids_and_wrong_saved_private_state(self) -> None:
        payload = {
            "server": {"pid": 110, "processStartSeconds": 10, "processStartMicroseconds": 20},
            "target": {"pid": 220, "processStartSeconds": 30, "processStartMicroseconds": 40,
                       "windowID": 330},
            "previousNotificationsEnabled": True,
        }
        malformed = json.loads(json.dumps(payload))
        malformed["target"]["pid"] = True
        with self.assertRaises(AssertionError):
            validate_journal(malformed, server_pid=110, fixture_pid=220, window_id=330,
                             original_enabled=True)
        with self.assertRaises(AssertionError):
            validate_journal(payload, server_pid=110, fixture_pid=220, window_id=330,
                             original_enabled=False)

    def test_sigkill_guard_accepts_only_live_child_with_exact_binary_identity(self) -> None:
        with tempfile.TemporaryDirectory(prefix="occlusion-crash-process-contract-") as root:
            folder = Path(root)
            executable = folder / "mac-control-mcp"
            production = folder / "MacControl"
            executable.write_text("test executable", encoding="utf-8")
            production.write_text("other executable", encoding="utf-8")
            validate_child_identity(900, True, executable, executable, 800)
            cases = (
                (1, True, executable, executable, 800),
                (900, False, executable, executable, 800),
                (900, True, production, executable, 800),
                (800, True, executable, executable, 800),
            )
            for args in cases:
                with self.subTest(args=args):
                    with self.assertRaises(AssertionError):
                        validate_child_identity(*args)

    def test_live_server_path_is_confined_to_project_build_directory(self) -> None:
        with tempfile.TemporaryDirectory(prefix="occlusion-crash-contract-") as root:
            folder = Path(root)
            build = folder / ".build"
            build.mkdir()
            executable = build / "mac-control-mcp"
            executable.write_text("test executable", encoding="utf-8")
            executable.chmod(0o700)
            self.assertEqual(validate_test_server_path(executable, build), executable.resolve())
            outside = folder / "mac-control-mcp"
            outside.write_text("other executable", encoding="utf-8")
            outside.chmod(0o700)
            with self.assertRaises(AssertionError):
                validate_test_server_path(outside, build)
            nested = build / "helper" / "mac-control-mcp"
            nested.parent.mkdir()
            nested.write_text("unexpected nested executable", encoding="utf-8")
            nested.chmod(0o700)
            with self.assertRaises(AssertionError):
                validate_test_server_path(nested, build)


@unittest.skipUnless(os.environ.get(RUN_ENV) == "1", ENV_SKIP)
class OcclusionCrashRecoveryLiveAcceptance(unittest.TestCase):
    def test_fresh_helper_consumes_crash_journal_native_state_inconclusive(self) -> None:
        if sys.platform != "darwin":
            self.skipTest("Live crash-recovery acceptance requires macOS")
        server_value = os.environ.get("MAC_CONTROL_SERVER")
        if not server_value:
            self.skipTest("Set MAC_CONTROL_SERVER to this project's freshly built .build/mac-control-mcp")
        if not BUILD_ROOT.is_dir():
            self.skipTest("The project .build directory is missing; build it before the live acceptance")
        server = validate_test_server_path(Path(server_value), BUILD_ROOT)
        if not occlusion.LSREGISTER.is_file():
            self.skipTest("Launch Services registration utility is unavailable; refusing to register a temporary app")

        suffix = uuid.uuid4().hex
        bundle_id = f"{occlusion.FIXTURE_BUNDLE_PREFIX}{suffix}"
        journal_path = read_keepalive_journal_path()
        if os.path.lexists(journal_path):
            self.skipTest("A per-user keep-alive journal already exists; refusing to touch another session's state")
        with tempfile.TemporaryDirectory(prefix="occlusion-crash-fixture-", dir=BUILD_ROOT) as temp_name:
            folder = Path(temp_name)
            app, executable, command_path, result_path, stop_path, info_path = \
                occlusion.build_fixture(folder, bundle_id, suffix)
            primary: occlusion.MCPStdio | None = None
            recovery: occlusion.MCPStdio | None = None
            cleanup_server: occlusion.MCPStdio | None = None
            registered = False
            launch_attempted = False
            keep_alive_armed = False
            fixture_pid: int | None = None
            target_id: int | None = None
            target_frame: tuple[float, float, float, float] | None = None
            original_bundle: str | None = None
            original_name: str | None = None
            original_pid: int | None = None
            original_cursor: tuple[float, float] | None = None
            cleanup_errors: list[str] = []
            try:
                primary = occlusion.MCPStdio(server)
                primary.request("initialize", {
                    "protocolVersion": "2025-11-25", "capabilities": {},
                    "clientInfo": {"name": "occlusion-crash-recovery-acceptance", "version": "1"},
                })
                primary.notify("notifications/initialized")
                baseline, _ = occlusion.require_success(primary, "mac_status", {})
                occlusion.assert_desktop_ready(self, baseline)
                original_bundle = baseline["frontmost_bundle_id"]
                original_name = baseline["frontmost_app"]
                original_cursor = occlusion.sample_cursor(baseline)
                if original_bundle in occlusion.PROTECTED_AUTH_BUNDLE_IDS:
                    self.skipTest(f"Protected authentication app {original_bundle} is foreground")
                original_pid = occlusion.active_app_pid(primary, original_bundle)

                desktop = occlusion.read_desktop(executable, app)
                anchor_id = occlusion.foreground_anchor_window_id(desktop, original_pid)
                appkit_frame, _display, quartz_frame = occlusion.choose_safe_appkit_frame(desktop, original_pid)
                occlusion.require_foreground_clearance(desktop, quartz_frame, original_pid)
                with info_path.open("rb") as stream:
                    info = occlusion.plistlib.load(stream)
                info["MACCONTROLFixtureOcclusionFrame"] = appkit_frame
                qx, qy, qw, qh = quartz_frame
                info["MACCONTROLFixtureOcclusionQuartzFrame"] = {
                    "x": qx, "y": qy, "width": qw, "height": qh,
                }
                info["MACCONTROLFixtureOcclusionFrontWindowID"] = anchor_id
                info["MACCONTROLFixtureOcclusionFrontPID"] = original_pid
                info["MACCONTROLFixtureOcclusionFrontBundleID"] = original_bundle
                with info_path.open("wb") as stream:
                    occlusion.plistlib.dump(info, stream)

                existing, _ = occlusion.require_success(primary, "mac_list_apps", {})
                if any(item.get("bundle_id") == bundle_id for item in existing.get("apps", [])):
                    self.fail("The unique synthetic fixture bundle ID was already running before registration")
                subprocess.run([str(executable), "--register"], cwd=app, check=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                registered = True
                before_launch, _ = occlusion.require_success(primary, "mac_status", {})
                occlusion.assert_desktop_ready(self, before_launch, original_bundle, original_name)
                if occlusion.sample_cursor(before_launch) != original_cursor:
                    self.fail("Pointer moved before the background fixture launch")

                launch_attempted = True
                launched, _ = occlusion.require_success(primary, "mac_launch_app", {
                    "bundle_id": bundle_id, "background": True,
                })
                if launched.get("bundle_id") != bundle_id or launched.get("active") is not False \
                        or not exact_int(launched.get("pid"), 2):
                    self.fail("Background launch did not confirm exactly the inactive synthetic fixture")
                fixture_pid = launched["pid"]
                launch_status, _ = occlusion.require_success(primary, "mac_status", {})
                occlusion.assert_desktop_ready(self, launch_status, original_bundle, original_name)
                if occlusion.sample_cursor(launch_status) != original_cursor:
                    self.fail("Pointer moved during the background fixture launch")
                apps, _ = occlusion.require_success(primary, "mac_list_apps", {})
                matching = [item for item in apps.get("apps", []) if item.get("bundle_id") == bundle_id]
                if len(matching) != 1 or matching[0].get("pid") != fixture_pid \
                        or matching[0].get("active") is not False:
                    self.fail("mac_list_apps did not confirm the exact inactive fixture process")

                deadline = time.monotonic() + 10
                target: dict[str, Any] | None = None
                while time.monotonic() < deadline:
                    desktop = occlusion.read_desktop(executable, app)
                    if desktop.get("complete") is True:
                        candidates = [item for item in desktop.get("windows", [])
                                      if isinstance(item, dict) and item.get("owner_pid") == fixture_pid
                                      and item.get("layer") == 0]
                        if len(candidates) == 1 and occlusion.rect_from_window(candidates[0]) is not None:
                            target = candidates[0]
                            break
                    time.sleep(0.2)
                if target is None:
                    raise unittest.SkipTest("Fixture did not expose one complete on-screen window")
                target_id = target.get("window_id")
                target_frame = occlusion.rect_from_window(target)
                if not exact_int(target_id, 1) or target_frame is None \
                        or not occlusion.rectangles_close(target_frame, quartz_frame):
                    raise unittest.SkipTest("Fixture WindowServer identity or frame did not match its safe placement")
                occlusion.require_foreground_clearance(desktop, target_frame, original_pid)
                occlusion.require_initial_uncovered_order(desktop, target_id, target_frame, original_pid,
                                                          anchor_id, fixture_pid)
                initial_status, _ = occlusion.require_success(primary, "mac_status", {})
                occlusion.assert_desktop_ready(self, initial_status, original_bundle, original_name)
                if occlusion.sample_cursor(initial_status) != original_cursor:
                    self.fail("Pointer moved before establishing the fixture state baseline")

                initial, _image = occlusion.computer_use_screenshot(primary, bundle_id, target_id)
                if initial.get("pid") != fixture_pid or initial.get("window_id") != target_id:
                    self.fail("Initial screenshot did not identify the exact synthetic fixture window")
                if initial.get("foreground_app_before") != original_name \
                        or initial.get("foreground_app_after") != original_name \
                        or initial.get("foreground_changed") is not False:
                    self.fail("Initial background screenshot changed or obscured the foreground identity")
                keep_alive = initial.get("occlusion_keep_alive")
                keep_status = keep_alive.get("status") if isinstance(keep_alive, dict) else None
                if keep_status in {"unavailable", "not_armed"}:
                    reason = keep_alive.get("reason") if isinstance(keep_alive, dict) else None
                    self.skipTest(f"Runtime SkyLight keep-alive capability is unavailable: {reason or keep_status}")
                if keep_status not in {"enabled", "already_enabled"}:
                    self.fail(f"Screenshot did not arm fixture keep-alive: {keep_alive!r}")
                keep_alive_armed = True
                primary_pid = primary.process.pid
                journal = read_journal(journal_path, server_pid=primary_pid, fixture_pid=fixture_pid,
                                       window_id=target_id)
                if type(journal["previousNotificationsEnabled"]) is not bool:
                    self.fail("Keep-alive journal did not record a boolean prior state")

                before_cover = occlusion.read_desktop(executable, app)
                target_before_cover = occlusion.fixture_window(before_cover, fixture_pid)
                if target_before_cover.get("window_id") != target_id \
                        or not occlusion.rectangles_close(occlusion.rect_from_window(target_before_cover) or (), target_frame):
                    raise unittest.SkipTest("Fixture identity or frame changed before cover; refusing to cover it")
                occlusion.require_foreground_clearance(before_cover, target_frame, original_pid)
                occlusion.require_initial_uncovered_order(before_cover, target_id, target_frame, original_pid,
                                                          anchor_id, fixture_pid)
                cover_command_id = uuid.uuid4().hex
                occlusion.write_fixture_command(command_path, cover_command_id, "cover_and_mutate",
                                                frontmost_bundle_id=original_bundle, frontmost_pid=original_pid)
                cover = occlusion.wait_for_result(result_path, cover_command_id)
                if cover.get("ok") is not True:
                    raise unittest.SkipTest(f"Fixture refused safe cover: {cover.get('reason') or 'unknown reason'}")
                if cover.get("covered") is not True or cover.get("target_occluded") is not True \
                        or cover.get("app_is_active") is not False \
                        or cover.get("target_window_is_key") is not False \
                        or cover.get("cover_window_is_key") is not False \
                        or cover.get("frontmost_bundle_id") != original_bundle \
                        or cover.get("frontmost_pid") != original_pid \
                        or cover.get("target_window_id") != target_id:
                    self.fail(f"Fixture did not confirm a safe cover of the exact target: {cover!r}")
                cover_id = cover.get("cover_window_id")
                if not exact_int(cover_id, 1):
                    self.fail("Fixture cover did not return its exact native window ID")
                covered_desktop = occlusion.read_desktop(executable, app)
                occlusion.require_cover_behind_foreground(covered_desktop, target_id, cover_id,
                                                          target_frame, original_pid, fixture_pid)
                assert_status_and_pointer(primary, original_bundle, original_name,
                                          original_pid, original_cursor)

                # Verify the record again immediately before signaling; then signal this Popen child only.
                read_journal(journal_path, server_pid=primary_pid, fixture_pid=fixture_pid,
                             window_id=target_id)
                kill_exact_test_mcp(primary, server)
                primary = None

                # MCP startup performs recovery before initialize. No screenshot or second-process private
                # setter probe is used: that probe has a different SLSMainConnectionID from the MCP child.
                recovery = occlusion.MCPStdio(server)
                recovery.request("initialize", {
                    "protocolVersion": "2025-11-25", "capabilities": {},
                    "clientInfo": {"name": "occlusion-crash-recovery-fresh-helper", "version": "1"},
                })
                recovery.notify("notifications/initialized")
                assert_journal_cleared(journal_path)
                covered_after_recovery = occlusion.read_desktop(executable, app)
                occlusion.require_cover_behind_foreground(covered_after_recovery, target_id, cover_id,
                                                          target_frame, original_pid, fixture_pid)
                assert_status_and_pointer(recovery, original_bundle, original_name,
                                          original_pid, original_cursor)
                print(
                    "INCONCLUSIVE: exact test MCP child was SIGKILLed and fresh startup consumed the journal "
                    "while the synthetic fixture stayed covered; native SPI state was not independently observed",
                    flush=True,
                )
                self.skipTest(
                    "Startup journal recovery was observed, but this test has no valid same-connection or "
                    "recipient-side evidence for the native SkyLight state"
                )
            finally:
                # A non-crashed helper gets its normal shutdown restoration. If a crash left a journal, start a
                # fresh helper while the exact synthetic target is still alive so startup gets one recovery pass.
                if primary is not None:
                    try:
                        primary.close()
                    except Exception as error:
                        cleanup_errors.append(f"primary MCP shutdown: {error}")
                    primary = None
                if keep_alive_armed:
                    try:
                        if os.path.lexists(journal_path):
                            if recovery is not None:
                                recovery.close()
                                recovery = None
                            cleanup_server = occlusion.MCPStdio(server)
                            cleanup_server.request("initialize", {
                                "protocolVersion": "2025-11-25", "capabilities": {},
                                "clientInfo": {"name": "occlusion-crash-recovery-cleanup", "version": "1"},
                            })
                            cleanup_server.notify("notifications/initialized")
                            assert_journal_cleared(journal_path)
                    except Exception as error:
                        cleanup_errors.append(f"synthetic-window journal recovery: {error}")

                # The only cover belongs to the disposable fixture. Close it before requesting fixture exit.
                if launch_attempted:
                    try:
                        uncover_id = uuid.uuid4().hex
                        occlusion.write_fixture_command(command_path, uncover_id, "uncover")
                        result = occlusion.wait_for_result(result_path, uncover_id, timeout=4)
                        if result.get("ok") is not True or result.get("covered") is not False:
                            cleanup_errors.append(f"fixture cover did not acknowledge cleanup uncover: {result!r}")
                    except Exception as error:
                        cleanup_errors.append(f"fixture cover cleanup: {error}")

                    try:
                        stop_path.write_text("stop\n", encoding="utf-8")
                    except OSError as error:
                        cleanup_errors.append(f"fixture stop request: {error}")

                # Reuse an already-running helper for read-only desktop and process checks; otherwise start one.
                observer = recovery if recovery is not None and recovery.process.poll() is None else cleanup_server
                if observer is None or observer.process.poll() is not None:
                    try:
                        observer = occlusion.MCPStdio(server)
                        observer.request("initialize", {
                            "protocolVersion": "2025-11-25", "capabilities": {},
                            "clientInfo": {"name": "occlusion-crash-recovery-final-observer", "version": "1"},
                        })
                        observer.notify("notifications/initialized")
                        if cleanup_server is None:
                            cleanup_server = observer
                    except Exception as error:
                        observer = None
                        cleanup_errors.append(f"final read-only MCP observer: {error}")

                running: list[dict[str, Any]] = []
                if launch_attempted and observer is not None:
                    deadline = time.monotonic() + 8
                    while time.monotonic() < deadline:
                        try:
                            apps, _ = occlusion.require_success(observer, "mac_list_apps", {}, timeout=10)
                            running = [item for item in apps.get("apps", [])
                                       if item.get("bundle_id") == bundle_id
                                       and (fixture_pid is None or item.get("pid") == fixture_pid)]
                        except Exception:
                            running = []
                        if not running:
                            break
                        time.sleep(0.2)
                    if running:
                        cleanup_errors.append(
                            "synthetic fixture did not exit after its private stop-file request; "
                            "left it running rather than signal an unverified process"
                        )
                    if original_bundle is not None and original_name is not None \
                            and original_pid is not None and original_cursor is not None:
                        try:
                            assert_status_and_pointer(observer, original_bundle, original_name,
                                                      original_pid, original_cursor)
                        except Exception as error:
                            cleanup_errors.append(f"final foreground/pointer preservation check: {error}")

                if recovery is not None:
                    try:
                        recovery.close()
                    except Exception as error:
                        cleanup_errors.append(f"fresh MCP shutdown: {error}")
                    recovery = None
                if cleanup_server is not None:
                    try:
                        cleanup_server.close()
                    except Exception as error:
                        cleanup_errors.append(f"cleanup MCP shutdown: {error}")
                    cleanup_server = None

                if keep_alive_armed:
                    if os.path.lexists(journal_path):
                        cleanup_errors.append("keep-alive journal remains after crash-recovery cleanup")

                if registered:
                    result = subprocess.run([str(occlusion.LSREGISTER), "-u", str(app)],
                                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
                    if result.returncode != 0:
                        cleanup_errors.append(f"Launch Services unregister returned {result.returncode}")
                if cleanup_errors:
                    message = "Cleanup issues: " + "; ".join(cleanup_errors)
                    print(message, flush=True)
                    self.fail(message)


if __name__ == "__main__":
    unittest.main(verbosity=2)
