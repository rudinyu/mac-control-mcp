"""Opt-in local acceptance runner for the read-only Dock app-item tool.

The normal CI path runs only this module's hermetic gate tests.  The live path
uses one local MCP stdio session for status preflight and every subsequent call.
"""

from __future__ import annotations

import json
import math
import os
import plistlib
import platform
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timezone
from io import StringIO
from pathlib import Path
from select import select
from uuid import uuid4
from unittest import mock

from protocol_environment import NO_DESKTOP_SESSION, desktop_session_missing, waits_for_approval


RUN_ENV = "MACCONTROL_RUN_DOCK_APP_ITEM_ACCEPTANCE"
IDLE_ENV = "MACCONTROL_DOCK_APP_ITEM_USER_IDLE"
PROJECT_ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = PROJECT_ROOT / ".build"
FIXTURE_TIMEOUT_SECONDS = 15
PROCESS_GRACE_SECONDS = 3
MCP_TIMEOUT_SECONDS = 15
DOCK_NOT_FOUND_STATUSES = frozenset({"none", "unknown", "unavailable"})
INVALID_DOCK_STATUS = "invalid_response"
DOCK_DIAGNOSTIC_STATUSES = DOCK_NOT_FOUND_STATUSES | {INVALID_DOCK_STATUS}


class SafeSkip(Exception):
    """The local state could not safely authorize a fixture run."""

    def __init__(self, message: str, reason_code: str):
        super().__init__(message)
        self.reason_code = reason_code


class AcceptanceFailure(RuntimeError):
    def __init__(self, message: str, reason_code: str, dock_status: str | None = None):
        super().__init__(message)
        self.reason_code = reason_code
        self.dock_status = (
            dock_status
            if isinstance(dock_status, str) and dock_status in DOCK_DIAGNOSTIC_STATUSES
            else None
        )


def _reason_code_for(error: Exception) -> str:
    if isinstance(error, (SafeSkip, AcceptanceFailure)):
        return error.reason_code
    if isinstance(error, subprocess.TimeoutExpired):
        return "RUN-02"
    if isinstance(error, OSError):
        return "RUN-03"
    if isinstance(error, ValueError):
        return "RUN-04"
    return "RUN-99"


def _wrapped_reason_code(error: Exception, fallback: str) -> str:
    return error.reason_code if isinstance(error, AcceptanceFailure) else fallback


def _opt_in_state(environment: dict[str, str]) -> tuple[bool, str | None]:
    if environment.get(RUN_ENV) != "1":
        return False, f"set {RUN_ENV}=1 to opt into the synthetic Dock acceptance"
    if environment.get(IDLE_ENV) != "1":
        return False, f"set {IDLE_ENV}=1 only while the Mac desktop is idle"
    return True, None


def _project_executable(value: str, expected_name: str) -> Path:
    candidate = Path(value).expanduser()
    if not candidate.is_absolute():
        candidate = PROJECT_ROOT / candidate
    try:
        root = BUILD_ROOT.resolve(strict=True)
        resolved = candidate.resolve(strict=True)
        resolved.relative_to(root)
    except (OSError, ValueError) as exc:
        raise ValueError(f"path must resolve to an existing project-local .build executable: {value}") from exc
    if resolved.name != expected_name or not resolved.is_file() or not os.access(resolved, os.X_OK):
        raise ValueError(f"expected executable {expected_name} under the project .build directory")
    return resolved


def _group_exists(group_id: int) -> bool:
    try:
        os.killpg(group_id, 0)
    except ProcessLookupError:
        return False
    except PermissionError as exc:
        raise AcceptanceFailure("process-group cleanup could not be verified", reason_code="CLEANUP-01") from exc
    return True


def _signal_group(group_id: int, requested_signal: int) -> None:
    try:
        os.killpg(group_id, requested_signal)
    except ProcessLookupError:
        pass
    except PermissionError as exc:
        raise AcceptanceFailure("process-group cleanup was denied", reason_code="CLEANUP-02") from exc


def _stop_owned_process(process: subprocess.Popen[str], description: str) -> None:
    group_id = process.pid
    if process.poll() is None:
        _signal_group(group_id, signal.SIGTERM)
        try:
            process.wait(timeout=PROCESS_GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            _signal_group(group_id, signal.SIGKILL)
            try:
                process.wait(timeout=PROCESS_GRACE_SECONDS)
            except subprocess.TimeoutExpired as exc:
                raise AcceptanceFailure(
                    f"{description} parent did not exit after SIGKILL", reason_code="CLEANUP-03"
                ) from exc
    if _group_exists(group_id):
        _signal_group(group_id, signal.SIGKILL)
    deadline = time.monotonic() + PROCESS_GRACE_SECONDS
    while _group_exists(group_id) and time.monotonic() < deadline:
        time.sleep(0.05)
    if process.poll() is None or _group_exists(group_id):
        raise AcceptanceFailure(f"{description} process exit was not verified", reason_code="CLEANUP-04")
    if process.stdout is not None:
        process.stdout.close()


def _validate_preflight(status: dict) -> tuple[str, str, float, float]:
    # First, because a server without a desktop session usually also reports no Accessibility permission.
    if desktop_session_missing(status):
        raise SafeSkip(NO_DESKTOP_SESSION, reason_code="PREFLIGHT-NO-SESSION")
    if status.get("accessibility") is not True:
        raise SafeSkip("server Accessibility permission is unavailable", reason_code="PREFLIGHT-01")
    if status.get("screen_locked") is not False:
        raise SafeSkip("desktop is locked or its state is unknown", reason_code="PREFLIGHT-02")
    if status.get("display_available") is not True:
        raise SafeSkip("no usable display is confirmed", reason_code="PREFLIGHT-03")
    if status.get("curtain_state") != "off":
        raise SafeSkip("Screen Curtain is not confirmed off", reason_code="PREFLIGHT-04")
    return _desktop_identity(status)


def _require_fixture_gate(mcp: "MCPClient") -> None:
    allowed, _ = _opt_in_state(dict(os.environ))
    if not allowed or not mcp.preflight_passed:
        raise AcceptanceFailure(
            "fixture work blocked until exact opt-in and same-session preflight pass", reason_code="GATE-01"
        )


class MCPClient:
    """Small bounded JSON-RPC client; Dock calls require this session's preflight."""

    def __init__(self, server: Path):
        self.process = subprocess.Popen(
            [str(server)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, encoding="utf-8", bufsize=1,
            start_new_session=True,
        )
        self.next_id = 1
        self.preflight_passed = False
        self.desktop: tuple[str, str, float, float] | None = None
        self.closed = False
        try:
            response = self.request("initialize", {
                "protocolVersion": "2025-11-25", "capabilities": {},
                "clientInfo": {"name": "mac-control-dock-acceptance", "version": "1"},
            })
            if not isinstance(response.get("result"), dict):
                raise AcceptanceFailure("local MCP initialize did not return a result", reason_code="MCP-01")
            self.notify("notifications/initialized")
        except Exception:
            self.close()
            raise

    def notify(self, method: str) -> None:
        if self.process.stdin is None:
            raise AcceptanceFailure("local MCP input closed", reason_code="MCP-02")
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", "method": method}) + "\n")
        self.process.stdin.flush()

    @waits_for_approval
    def request(self, method: str, params: dict) -> dict:
        request_id = self.next_id
        self.next_id += 1
        if self.process.stdin is None or self.process.stdout is None:
            raise AcceptanceFailure("local MCP stdio is unavailable", reason_code="MCP-02")
        self.process.stdin.write(json.dumps({
            "jsonrpc": "2.0", "id": request_id, "method": method, "params": params,
        }, ensure_ascii=False) + "\n")
        self.process.stdin.flush()
        deadline = time.monotonic() + MCP_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            remaining = max(0.0, deadline - time.monotonic())
            readable, _, _ = select([self.process.stdout], [], [], remaining)
            if not readable:
                break
            line = self.process.stdout.readline()
            if not line:
                break
            try:
                response = json.loads(line)
            except json.JSONDecodeError as exc:
                raise AcceptanceFailure("local MCP returned a non-JSON stdio response", reason_code="MCP-03") from exc
            if response.get("id") == request_id:
                return response
        raise AcceptanceFailure(f"local MCP {method} response timed out or closed", reason_code="MCP-04")

    def call_tool(self, name: str, arguments: dict) -> dict:
        if name == "mac_dock_app_item":
            allowed, _ = _opt_in_state(dict(os.environ))
            if not allowed or not self.preflight_passed:
                raise AcceptanceFailure(
                    "Dock call blocked until exact opt-in and this session's safe preflight pass",
                    reason_code="GATE-02",
                )
        response = self.request("tools/call", {"name": name, "arguments": arguments})
        result = response.get("result")
        if not isinstance(result, dict) or result.get("isError") is True:
            raise AcceptanceFailure(f"local MCP {name} call did not succeed", reason_code="MCP-05")
        content = result.get("structuredContent")
        if not isinstance(content, dict):
            raise AcceptanceFailure(f"local MCP {name} returned no structured content", reason_code="MCP-06")
        return content

    def preflight(self) -> tuple[str, str, float, float]:
        status = self.call_tool("mac_status", {})
        first = _validate_preflight(status)
        second = _validate_preflight(self.call_tool("mac_status", {}))
        if second != first:
            raise SafeSkip(
                "frontmost app or cursor was not stable across two status samples", reason_code="PREFLIGHT-05"
            )
        self.desktop = second
        self.preflight_passed = True
        return second

    def assert_desktop_unchanged(self) -> None:
        if not self.preflight_passed or self.desktop is None:
            raise AcceptanceFailure("same-session desktop preflight was not completed", reason_code="PREFLIGHT-06")
        status = self.call_tool("mac_status", {})
        try:
            current = _validate_preflight(status)
        except SafeSkip as exc:
            raise AcceptanceFailure(
                "desktop preflight became unsafe during fixture execution", reason_code=exc.reason_code
            ) from exc
        if current != self.desktop:
            raise AcceptanceFailure("foreground, pointer, or desktop preflight state changed", reason_code="PREFLIGHT-07")

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        try:
            if self.process.stdin is not None and not self.process.stdin.closed:
                self.process.stdin.close()
            _stop_owned_process(self.process, "MCP server")
            if self.process.stdout is not None:
                self.process.stdout.close()
        except (OSError, AcceptanceFailure) as exc:
            raise AcceptanceFailure(
                "local MCP server cleanup was not verified",
                reason_code=_wrapped_reason_code(exc, "CLEANUP-05"),
            ) from exc


def _desktop_identity(status: dict) -> tuple[str, str, float, float]:
    name = status.get("frontmost_app")
    bundle_id = status.get("frontmost_bundle_id")
    cursor = status.get("cursor_display")
    if not isinstance(name, str) or not name or not isinstance(bundle_id, str) or not bundle_id:
        raise SafeSkip("frontmost app identity is unavailable", reason_code="PREFLIGHT-08")
    if not isinstance(cursor, dict):
        raise SafeSkip("cursor position is unavailable", reason_code="PREFLIGHT-09")
    x, y = cursor.get("x"), cursor.get("y")
    if (not isinstance(x, (int, float)) or isinstance(x, bool)
            or not isinstance(y, (int, float)) or isinstance(y, bool)
            or not math.isfinite(float(x)) or not math.isfinite(float(y))):
        raise SafeSkip("cursor position is unavailable", reason_code="PREFLIGHT-09")
    return name, bundle_id, float(x), float(y)


def _package_fixture(binary: Path, root: Path, title: str, mcp: MCPClient) -> tuple[Path, str]:
    _require_fixture_gate(mcp)
    bundle_id = f"org.maccontrol.dockacceptance.{uuid4().hex}"
    bundle = root / f"{bundle_id.rsplit('.', 1)[-1]}.app"
    contents = bundle / "Contents"
    executable_dir = contents / "MacOS"
    created_by_this_run = False
    try:
        bundle.mkdir(mode=0o700, exist_ok=False)
        created_by_this_run = True
        executable_dir.mkdir(parents=True, exist_ok=False)
        executable = executable_dir / "DockAppItemAcceptanceFixture"
        shutil.copyfile(binary, executable)
        executable.chmod(0o700)
        info = {
            "CFBundleExecutable": executable.name,
            "CFBundleIdentifier": bundle_id,
            "CFBundleName": title,
            "CFBundleDisplayName": title,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "14.0",
            "NSHighResolutionCapable": True,
        }
        with (contents / "Info.plist").open("xb") as stream:
            plistlib.dump(info, stream)
        return bundle, bundle_id
    except Exception:
        if created_by_this_run and bundle.exists():
            shutil.rmtree(bundle)
        raise


def _launch_fixture(
    bundle: Path,
    mcp: MCPClient,
    processes: list[tuple[subprocess.Popen[str], Path, bool]],
) -> subprocess.Popen[str]:
    _require_fixture_gate(mcp)
    executable = bundle / "Contents" / "MacOS" / "DockAppItemAcceptanceFixture"
    process = subprocess.Popen(
        [str(executable), "--synthetic-app"], stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        encoding="utf-8", bufsize=1, start_new_session=True,
    )
    registry_index = len(processes)
    processes.append((process, bundle, False))
    try:
        if process.stdout is None:
            raise AcceptanceFailure("synthetic app readiness pipe is unavailable", reason_code="FIXTURE-01")
        readable, _, _ = select([process.stdout], [], [], FIXTURE_TIMEOUT_SECONDS)
        if not readable or process.stdout.readline().strip() != "READY":
            raise AcceptanceFailure("synthetic regular app did not report bounded readiness", reason_code="FIXTURE-02")
        if process.poll() is not None:
            raise AcceptanceFailure("synthetic regular app exited during startup", reason_code="FIXTURE-03")
        return process
    except Exception as startup_error:
        try:
            _stop_owned_process(process, "synthetic app with failed startup")
            processes[registry_index] = (process, bundle, True)
        except (OSError, AcceptanceFailure) as cleanup_error:
            raise AcceptanceFailure(
                "synthetic app startup failed and cleanup was not verified",
                reason_code=_wrapped_reason_code(cleanup_error, "CLEANUP-06"),
            ) from startup_error
        raise


def _assert_fixture_apps(mcp: MCPClient, expected: list[tuple[str, str, int]]) -> None:
    report = mcp.call_tool("mac_list_apps", {})
    apps = report.get("apps")
    if not isinstance(apps, list):
        raise AcceptanceFailure(
            "mac_list_apps returned no app list for the synthetic fixtures", reason_code="DOCK-04"
        )
    for bundle_id, title, pid in expected:
        matches = [app for app in apps if isinstance(app, dict) and app.get("bundle_id") == bundle_id]
        if (len(matches) != 1 or matches[0].get("name") != title
                or matches[0].get("pid") != pid or matches[0].get("active") is not False
                or matches[0].get("activation_policy") != "regular"):
            raise AcceptanceFailure(
                "synthetic fixture identity, regular policy, or background state did not match",
                reason_code="DOCK-04",
            )
    title_counts = {
        title: sum(isinstance(app, dict) and app.get("name") == title for app in apps)
        for _, title, _ in expected
    }
    if any(count != sum(1 for _, expected_title, _ in expected if expected_title == title)
           for title, count in title_counts.items()):
        raise AcceptanceFailure(
            "synthetic fixture localized-title count did not match the test case", reason_code="DOCK-04"
        )


def _safe_dock_status(result: object) -> str:
    if not isinstance(result, dict):
        return INVALID_DOCK_STATUS
    status = result.get("status")
    complete = result.get("complete")
    if isinstance(status, str) and status == "none" and complete is True:
        return "none"
    if isinstance(status, str) and status in {"unknown", "unavailable"} and complete is False:
        return status
    return INVALID_DOCK_STATUS


def _assert_unique_bundle_result(
    result: object, bundle_id: str, pid: int, title: str
) -> None:
    if not isinstance(result, dict) or result.get("status") != "found":
        raise AcceptanceFailure(
            "unique exact bundle query returned no item", reason_code="DOCK-05",
            dock_status=_safe_dock_status(result),
        )
    if result.get("complete") is not True:
        raise AcceptanceFailure(
            "unique exact bundle query result was incomplete", reason_code="DOCK-06"
        )
    if result.get("bundle_id") != bundle_id or result.get("pid") != pid:
        raise AcceptanceFailure(
            "unique exact bundle query identity did not match", reason_code="DOCK-07"
        )
    item = result.get("item")
    index = item.get("index") if isinstance(item, dict) else None
    if (not isinstance(item, dict) or not isinstance(index, int)
            or isinstance(index, bool) or index < 1):
        raise AcceptanceFailure(
            "unique exact bundle query returned an invalid item", reason_code="DOCK-08"
        )
    if item.get("label") != title or item.get("label_truncated") is not False:
        raise AcceptanceFailure(
            "unique exact bundle query label did not match", reason_code="DOCK-09"
        )


def _build_fixture(mcp: MCPClient) -> Path:
    _require_fixture_gate(mcp)
    if not BUILD_ROOT.is_dir():
        raise AcceptanceFailure("project .build directory is unavailable", reason_code="BUILD-01")
    build_root = Path(tempfile.mkdtemp(prefix="dock-app-item-acceptance.", dir=BUILD_ROOT))
    temporary = build_root / "tmp"
    temporary.mkdir()
    (build_root / "module-cache").mkdir()
    binary = build_root / "DockAppItemAcceptanceFixture"
    if binary.exists():
        raise AcceptanceFailure("unique fixture output path already exists", reason_code="BUILD-02")
    environment = dict(os.environ)
    environment["TMPDIR"] = str(temporary)
    source = PROJECT_ROOT / "tests" / "DockAppItemAcceptanceFixture.swift"
    completed = subprocess.run(
        ["swiftc", "-module-cache-path", str(build_root / "module-cache"),
         "-parse-as-library", str(source), "-o", str(binary)],
        cwd=PROJECT_ROOT, env=environment, capture_output=True, text=True,
        timeout=180, check=False,
    )
    if completed.returncode != 0 or not binary.is_file() or not os.access(binary, os.X_OK):
        raise AcceptanceFailure(
            "synthetic fixture compilation failed; unique .build output was retained", reason_code="BUILD-03"
        )
    return binary


def _run_acceptance(server: Path) -> int:
    client: MCPClient | None = None
    temp_root: Path | None = None
    build_binary: Path | None = None
    bundles: list[Path] = []
    processes: list[tuple[subprocess.Popen[str], Path, bool]] = []
    cleanup_errors: list[str] = []
    case_results: list[dict] = []
    result_code = 1
    server_version = "unknown"
    try:
        client = MCPClient(server)
        try:
            client.preflight()
        except SafeSkip as exc:
            print(
                "SKIP: same-session preflight did not authorize fixture launch "
                f"(reason_code={_reason_code_for(exc)}); no fixture child or Dock call started."
            )
            result_code = 0
        else:
            diagnostics = client.call_tool("mac_diagnostics", {})
            runtime = diagnostics.get("runtime")
            server_version = runtime.get("version", "unknown") if isinstance(runtime, dict) else "unknown"
            build_binary = _build_fixture(client)
            temp_root = Path(tempfile.mkdtemp(prefix="maccontrol-dock-acceptance-"))
            run_id = uuid4().hex

            unique_title = f"MacControl Dock Unique {run_id}"
            unique_bundle, unique_id = _package_fixture(build_binary, temp_root, unique_title, client)
            bundles.append(unique_bundle)
            unique_process = _launch_fixture(unique_bundle, client, processes)
            client.assert_desktop_unchanged()
            _assert_fixture_apps(client, [(unique_id, unique_title, unique_process.pid)])
            client.assert_desktop_unchanged()
            unique_result = client.call_tool("mac_dock_app_item", {"app": unique_id})
            client.assert_desktop_unchanged()
            _assert_unique_bundle_result(unique_result, unique_id, unique_process.pid, unique_title)
            _stop_owned_process(unique_process, "unique synthetic app")
            processes[-1] = (unique_process, unique_bundle, True)
            shutil.rmtree(unique_bundle)
            bundles.remove(unique_bundle)
            client.assert_desktop_unchanged()
            case_results.append({
                "case": "unique_exact_bundle", "status": "found", "complete": True,
                "one_item": True, "bundle_pid_match": True,
            })

            duplicate_title = f"MacControl Dock Duplicate {run_id}"
            duplicate_a, duplicate_a_id = _package_fixture(build_binary, temp_root, duplicate_title, client)
            bundles.append(duplicate_a)
            duplicate_b, duplicate_b_id = _package_fixture(build_binary, temp_root, duplicate_title, client)
            bundles.append(duplicate_b)
            process_a = _launch_fixture(duplicate_a, client, processes)
            client.assert_desktop_unchanged()
            process_b = _launch_fixture(duplicate_b, client, processes)
            client.assert_desktop_unchanged()
            _assert_fixture_apps(client, [
                (duplicate_a_id, duplicate_title, process_a.pid),
                (duplicate_b_id, duplicate_title, process_b.pid),
            ])
            duplicate_apps = client.call_tool("mac_list_apps", {})["apps"]
            duplicate_title_count = sum(
                isinstance(app, dict) and app.get("name") == duplicate_title for app in duplicate_apps
            )
            if duplicate_title_count != 2:
                raise AcceptanceFailure(
                    "duplicate localized fixture title count was not exactly two", reason_code="DOCK-02"
                )
            client.assert_desktop_unchanged()
            duplicate_result = client.call_tool("mac_dock_app_item", {"app": duplicate_a_id})
            client.assert_desktop_unchanged()
            if (duplicate_result.get("status") != "unknown" or duplicate_result.get("complete") is not False
                    or duplicate_result.get("item") is not None or duplicate_result.get("bundle_id") != duplicate_a_id
                    or duplicate_result.get("pid") != process_a.pid):
                raise AcceptanceFailure(
                    "duplicate localized titles did not fail closed for the bundle ID query", reason_code="DOCK-03"
                )
            case_results.append({
                "case": "duplicate_title_bundle", "status": "unknown", "complete": False,
                "item_null": True, "bundle_targeted": True,
            })
            result_code = 0
    except Exception as exc:
        dock_status = (
            f", dock_status={exc.dock_status}"
            if isinstance(exc, AcceptanceFailure) and exc.dock_status is not None
            else ""
        )
        print(
            f"FAIL: synthetic Dock acceptance stopped safely "
            f"(reason_code={_reason_code_for(exc)}{dock_status}).",
            file=sys.stderr,
        )
    finally:
        for index in range(len(processes) - 1, -1, -1):
            process, _, already_stopped = processes[index]
            if already_stopped:
                continue
            try:
                _stop_owned_process(process, "synthetic app")
                processes[index] = (process, processes[index][1], True)
            except Exception as exc:
                cleanup_errors.append(_wrapped_reason_code(exc, "CLEANUP-09"))
        for process, bundle, stopped in processes:
            if stopped and bundle in bundles:
                try:
                    shutil.rmtree(bundle)
                    bundles.remove(bundle)
                except Exception as exc:
                    cleanup_errors.append(_wrapped_reason_code(exc, "CLEANUP-10"))
        if temp_root is not None:
            try:
                temp_root.rmdir()
            except Exception:
                if temp_root.exists():
                    cleanup_errors.append("CLEANUP-11")
        if client is not None:
            try:
                client.close()
            except Exception as exc:
                cleanup_errors.append(_wrapped_reason_code(exc, "CLEANUP-12"))
        if cleanup_errors:
            for reason_code in cleanup_errors:
                print(f"FAIL: cleanup_unverified (reason_code={reason_code}).", file=sys.stderr)
            result_code = 1
    if result_code == 0:
        base = {
            "result": "PASS", "reason_code": None,
            "utc_time": datetime.now(timezone.utc).isoformat(),
            "macos_version": platform.mac_ver()[0] or "unknown",
            "server_version": server_version,
            "fixture_version": "1", "opt_in": True, "idle_attested": True,
            "preflight_accessibility": True, "preflight_unlocked": True,
            "preflight_display_available": True, "preflight_curtain_off": True,
            "foreground_changed": False, "pointer_moved": False,
            "cleanup_verified": True,
        }
        for case in case_results:
            print("CASE_RESULT " + json.dumps({**base, **case}, separators=(",", ":")))
    return result_code


class RunnerContractTests(unittest.TestCase):
    def test_preflight_skip_output_keeps_specific_reason_code(self) -> None:
        status = {
            "accessibility": False, "screen_locked": None, "display_available": None,
            "curtain_state": "unknown", "frontmost_app": "Private App",
            "frontmost_bundle_id": "org.example.private", "cursor_display": {"x": 1, "y": 2},
        }
        with self.assertRaises(SafeSkip) as caught:
            _validate_preflight(status)
        self.assertEqual(caught.exception.reason_code, "PREFLIGHT-01")

        client = mock.Mock()
        client.preflight.side_effect = caught.exception
        output = StringIO()
        with mock.patch(__name__ + ".MCPClient", return_value=client), redirect_stdout(output):
            self.assertEqual(_run_acceptance(Path("/private/fixture-path")), 0)
        self.assertIn("reason_code=PREFLIGHT-01", output.getvalue())
        for sensitive_value in ("Private App", "org.example.private", "/private/fixture-path"):
            self.assertNotIn(sensitive_value, output.getvalue())

    def test_dock_failure_and_cleanup_output_expose_codes_only(self) -> None:
        bundle_id = "org.example.private.fixture"
        title = "Private Fixture App"
        pid = 48291
        secret_path = "/private/tmp/private-fixture.app"
        with self.assertRaises(AcceptanceFailure) as caught:
            _assert_unique_bundle_result(
                {
                    "status": "found", "complete": True, "bundle_id": bundle_id, "pid": pid,
                    "item": {"index": 1, "label": "Wrong Private Label", "label_truncated": False},
                },
                bundle_id,
                pid,
                title,
            )
        self.assertEqual(caught.exception.reason_code, "DOCK-09")

        client = mock.Mock()
        client.preflight.side_effect = AcceptanceFailure(
            f"{bundle_id} pid={pid} path={secret_path} app_data={title}",
            reason_code=caught.exception.reason_code,
        )
        client.close.side_effect = AcceptanceFailure(
            f"cleanup denied for {bundle_id} pid={pid} path={secret_path} app_data={title}",
            reason_code="CLEANUP-05",
        )
        output = StringIO()
        with mock.patch(__name__ + ".MCPClient", return_value=client), redirect_stderr(output):
            self.assertEqual(_run_acceptance(Path(secret_path)), 1)

        self.assertIn("reason_code=DOCK-09", output.getvalue())
        self.assertIn("reason_code=CLEANUP-05", output.getvalue())
        for sensitive_value in (bundle_id, str(pid), secret_path, title, "Wrong Private Label"):
            self.assertNotIn(sensitive_value, output.getvalue())

        unexpected_client = mock.Mock()
        unexpected_client.preflight.side_effect = RuntimeError(
            f"unexpected {bundle_id} pid={pid} path={secret_path} app_data={title}"
        )
        unexpected_output = StringIO()
        with mock.patch(__name__ + ".MCPClient", return_value=unexpected_client), redirect_stderr(unexpected_output):
            self.assertEqual(_run_acceptance(Path(secret_path)), 1)
        self.assertIn("reason_code=RUN-99", unexpected_output.getvalue())
        for sensitive_value in (bundle_id, str(pid), secret_path, title):
            self.assertNotIn(sensitive_value, unexpected_output.getvalue())

    def test_not_found_status_output_is_enum_only_and_privacy_safe(self) -> None:
        bundle_id = "org.example.private.fixture"
        title = "Private Fixture App"
        pid = 48291
        secret_path = "/private/tmp/private-fixture-server"
        private_message = "private AX evidence for org.example.private.fixture"
        cases = (
            ({"status": "none", "complete": True}, "none"),
            ({"status": "unknown", "complete": False}, "unknown"),
            ({"status": "unavailable", "complete": False}, "unavailable"),
            ({"status": "none", "complete": False}, INVALID_DOCK_STATUS),
            ({"status": "unknown", "complete": True}, INVALID_DOCK_STATUS),
            ({"status": "unavailable", "complete": 1}, INVALID_DOCK_STATUS),
            ({"status": "unexpected private status", "complete": False}, INVALID_DOCK_STATUS),
            ({"message": private_message}, INVALID_DOCK_STATUS),
            (None, INVALID_DOCK_STATUS),
            (["unavailable", private_message], INVALID_DOCK_STATUS),
        )

        for dock_result, expected_status in cases:
            with self.subTest(expected_status=expected_status, result_type=type(dock_result).__name__):
                client = mock.Mock()
                setattr(client, "assert_desktop_unchanged", mock.Mock())
                client.call_tool.side_effect = [
                    {"runtime": {"version": "fixture-test"}},
                    dock_result,
                ]
                process = mock.Mock()
                process.pid = pid
                temporary_bundle = Path("/private/tmp/Private Fixture App.app")
                output = StringIO()
                with mock.patch(__name__ + ".MCPClient", return_value=client), \
                        mock.patch(__name__ + "._build_fixture", return_value=Path("/private/tmp/fixture-bin")), \
                        mock.patch(
                            __name__ + "._package_fixture",
                            return_value=(temporary_bundle, bundle_id),
                        ), \
                        mock.patch(__name__ + "._launch_fixture", return_value=process), \
                        mock.patch(__name__ + "._assert_fixture_apps"), \
                        mock.patch(__name__ + "._stop_owned_process"), \
                        mock.patch(__name__ + ".shutil.rmtree"), \
                        redirect_stderr(output):
                    self.assertEqual(_run_acceptance(Path(secret_path)), 1)

                emitted = output.getvalue()
                self.assertIn(f"reason_code=DOCK-05, dock_status={expected_status}", emitted)
                self.assertEqual(
                    sum(call.args[0] == "mac_dock_app_item" for call in client.call_tool.call_args_list),
                    1,
                )
                for sensitive_value in (
                    bundle_id, title, str(pid), secret_path, str(temporary_bundle), private_message,
                    "unexpected private status",
                ):
                    self.assertNotIn(sensitive_value, emitted)

    def test_not_found_status_contract_maps_only_known_enum_values(self) -> None:
        cases = (
            ({"status": "none", "complete": True}, "none"),
            ({"status": "unknown", "complete": False}, "unknown"),
            ({"status": "unavailable", "complete": False}, "unavailable"),
            ({"status": "found", "complete": True}, INVALID_DOCK_STATUS),
            ({"status": "none"}, INVALID_DOCK_STATUS),
            ({"status": "none", "complete": False}, INVALID_DOCK_STATUS),
            ({"status": "unknown", "complete": True}, INVALID_DOCK_STATUS),
            ({"status": "unavailable", "complete": None}, INVALID_DOCK_STATUS),
            ({"status": "none", "complete": 1}, INVALID_DOCK_STATUS),
            ({"status": "none ", "complete": True}, INVALID_DOCK_STATUS),
            ({"status": None, "complete": False}, INVALID_DOCK_STATUS),
            ({}, INVALID_DOCK_STATUS),
            (None, INVALID_DOCK_STATUS),
            ({"status": ["unknown"], "complete": False}, INVALID_DOCK_STATUS),
        )
        for result, expected in cases:
            with self.subTest(result=result):
                self.assertEqual(_safe_dock_status(result), expected)
        self.assertIsNone(AcceptanceFailure("private", "DOCK-05", "private status").dock_status)

    def test_unique_bundle_failure_branches_have_stable_safe_codes(self) -> None:
        bundle_id = "org.example.private.fixture"
        title = "Private Fixture App"
        pid = 48291
        complete_result = {
            "status": "found", "complete": True, "bundle_id": bundle_id, "pid": pid,
            "item": {"index": 1, "label": title, "label_truncated": False},
        }

        incomplete_result = dict(complete_result, complete=False)
        bundle_mismatch = dict(complete_result, bundle_id="org.example.other.fixture")
        pid_mismatch = dict(complete_result, pid=pid + 1)
        missing_item = dict(complete_result, item=None)
        invalid_index = dict(
            complete_result,
            item={"index": True, "label": title, "label_truncated": False},
        )
        label_mismatch = dict(
            complete_result,
            item={"index": 1, "label": "Wrong Private Label", "label_truncated": False},
        )
        truncated_label = dict(
            complete_result,
            item={"index": 1, "label": title, "label_truncated": True},
        )
        cases = (
            ("absent result", None, "DOCK-05"),
            ("incomplete result", incomplete_result, "DOCK-06"),
            ("bundle identity mismatch", bundle_mismatch, "DOCK-07"),
            ("pid identity mismatch", pid_mismatch, "DOCK-07"),
            ("absent item", missing_item, "DOCK-08"),
            ("invalid item index", invalid_index, "DOCK-08"),
            ("label mismatch", label_mismatch, "DOCK-09"),
            ("truncated label", truncated_label, "DOCK-09"),
        )

        for description, result, expected_code in cases:
            with self.subTest(branch=description):
                with self.assertRaises(AcceptanceFailure) as caught:
                    _assert_unique_bundle_result(result, bundle_id, pid, title)
                self.assertEqual(caught.exception.reason_code, expected_code)
                self.assertEqual(_reason_code_for(caught.exception), expected_code)
                for sensitive_value in (
                    bundle_id, str(pid), title, "Wrong Private Label", "/private/fixture.app"
                ):
                    self.assertNotIn(sensitive_value, str(caught.exception))

    def test_invalid_server_path_error_does_not_echo_path(self) -> None:
        secret_path = "/private/tmp/mac-control-secret-server"
        output = StringIO()
        with redirect_stderr(output), mock.patch(
            __name__ + ".subprocess.Popen", side_effect=AssertionError("must not launch")
        ):
            result = main(["--server", secret_path], {RUN_ENV: "1", IDLE_ENV: "1"})
        self.assertEqual(result, 2)
        self.assertIn("reason_code=RUN-05", output.getvalue())
        self.assertNotIn(secret_path, output.getvalue())

    def test_default_gate_skips_before_path_validation_or_process_start(self) -> None:
        with mock.patch("__main__.subprocess.Popen", side_effect=AssertionError("must not launch")):
            result = main(["/missing/binary"], {})
        self.assertEqual(result, 0)

    def test_opt_in_without_idle_attestation_skips_before_path_validation(self) -> None:
        with mock.patch("__main__.subprocess.Popen", side_effect=AssertionError("must not launch")):
            result = main(["/missing/binary"], {RUN_ENV: "1"})
        self.assertEqual(result, 0)

    def test_both_exact_environment_attestations_are_required(self) -> None:
        self.assertFalse(_opt_in_state({RUN_ENV: "1"})[0])
        self.assertFalse(_opt_in_state({RUN_ENV: "true", IDLE_ENV: "1"})[0])
        self.assertTrue(_opt_in_state({RUN_ENV: "1", IDLE_ENV: "1"})[0])

    def test_desktop_preflight_rejects_each_missing_or_unsafe_signal(self) -> None:
        safe = {
            "accessibility": True, "screen_locked": False, "display_available": True,
            "curtain_state": "off", "frontmost_app": "Finder",
            "frontmost_bundle_id": "com.apple.finder", "cursor_display": {"x": 10.0, "y": 20.0},
        }
        self.assertEqual(_desktop_identity(safe), ("Finder", "com.apple.finder", 10.0, 20.0))
        for key, value in (("accessibility", False), ("screen_locked", True),
                           ("display_available", False), ("curtain_state", "fault")):
            with self.subTest(key=key), self.assertRaises(SafeSkip):
                status = dict(safe)
                status[key] = value
                _validate_preflight(status)
        for cursor in ({}, {"x": float("nan"), "y": 1.0}, {"x": 1.0, "y": True}):
            with self.subTest(cursor=cursor), self.assertRaises(SafeSkip):
                status = dict(safe)
                status["cursor_display"] = cursor
                _validate_preflight(status)

    def test_missing_desktop_session_is_reported_before_other_reasons(self) -> None:
        with self.assertRaises(SafeSkip) as raised:
            _validate_preflight({"desktop_session_available": False, "accessibility": False,
                                 "screen_locked": True, "display_available": False, "curtain_state": "fault"})
        self.assertEqual(raised.exception.reason_code, "PREFLIGHT-NO-SESSION")

    def test_preflight_requires_two_identical_same_session_samples(self) -> None:
        safe = {
            "accessibility": True, "screen_locked": False, "display_available": True,
            "curtain_state": "off", "frontmost_app": "Finder",
            "frontmost_bundle_id": "com.apple.finder", "cursor_display": {"x": 10.0, "y": 20.0},
        }
        client = object.__new__(MCPClient)
        client.preflight_passed = False
        client.desktop = None
        with mock.patch.object(client, "call_tool", side_effect=[safe, safe]) as call_tool:
            self.assertEqual(client.preflight(), ("Finder", "com.apple.finder", 10.0, 20.0))
        self.assertEqual(call_tool.call_count, 2)
        self.assertTrue(client.preflight_passed)

        changed = dict(safe)
        changed["cursor_display"] = {"x": 11.0, "y": 20.0}
        client.preflight_passed = False
        client.desktop = None
        with mock.patch.object(client, "call_tool", side_effect=[safe, changed]):
            with self.assertRaises(SafeSkip):
                client.preflight()
        self.assertFalse(client.preflight_passed)

    def test_dock_call_requires_same_session_preflight(self) -> None:
        client = object.__new__(MCPClient)
        client.preflight_passed = False
        with mock.patch.dict(os.environ, {RUN_ENV: "1", IDLE_ENV: "1"}), \
                mock.patch.object(client, "request", side_effect=AssertionError("must not call")):
            with self.assertRaises(AcceptanceFailure):
                client.call_tool("mac_dock_app_item", {"app": "org.example.synthetic"})

    def test_fixture_launch_requires_same_session_preflight(self) -> None:
        client = object.__new__(MCPClient)
        client.preflight_passed = False
        with mock.patch.dict(os.environ, {RUN_ENV: "1", IDLE_ENV: "1"}), \
                mock.patch("__main__.subprocess.Popen", side_effect=AssertionError("must not launch")):
            with self.assertRaisesRegex(AcceptanceFailure, "preflight"):
                _launch_fixture(Path("/unused.app"), client, [])

    def test_failed_fixture_start_is_registered_for_outer_cleanup_retry(self) -> None:
        client = object.__new__(MCPClient)
        client.preflight_passed = True
        process = mock.Mock()
        process.pid = 12345
        process.stdout = object()
        process.poll.return_value = None
        processes: list[tuple[subprocess.Popen[str], Path, bool]] = []
        with mock.patch.dict(os.environ, {RUN_ENV: "1", IDLE_ENV: "1"}), \
                mock.patch("__main__.subprocess.Popen", return_value=process), \
                mock.patch("__main__.select", return_value=([], [], [])), \
                mock.patch(
                    "__main__._stop_owned_process",
                    side_effect=AcceptanceFailure("denied", reason_code="CLEANUP-02"),
                ):
            with self.assertRaisesRegex(AcceptanceFailure, "cleanup was not verified"):
                _launch_fixture(Path("/synthetic.app"), client, processes)
        self.assertEqual(processes, [(process, Path("/synthetic.app"), False)])

    def test_build_and_package_require_same_session_preflight(self) -> None:
        client = object.__new__(MCPClient)
        client.preflight_passed = False
        with mock.patch.dict(os.environ, {RUN_ENV: "1", IDLE_ENV: "1"}), \
                mock.patch("__main__.subprocess.run", side_effect=AssertionError("must not compile")):
            with self.assertRaisesRegex(AcceptanceFailure, "preflight"):
                _build_fixture(client)
            with tempfile.TemporaryDirectory(prefix="dock-package-gate-") as temporary:
                with self.assertRaisesRegex(AcceptanceFailure, "preflight"):
                    _package_fixture(Path("/unused"), Path(temporary), "title", client)
                self.assertEqual(list(Path(temporary).iterdir()), [])

    def test_bundle_collision_does_not_delete_preexisting_path(self) -> None:
        class FixedUUID:
            hex = "fixed"

        with tempfile.TemporaryDirectory(prefix="dock-fixture-collision-") as temporary:
            existing = Path(temporary) / "fixed.app"
            existing.mkdir()
            marker = existing / "keep.txt"
            marker.write_text("keep", encoding="utf-8")
            client = object.__new__(MCPClient)
            client.preflight_passed = True
            with mock.patch.dict(os.environ, {RUN_ENV: "1", IDLE_ENV: "1"}), \
                    mock.patch(__name__ + ".uuid4", return_value=FixedUUID()):
                with self.assertRaises(FileExistsError):
                    _package_fixture(Path("/unused"), Path(temporary), "title", client)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep")

    def test_cleanup_denial_fails_closed_without_spawning_processes(self) -> None:
        process = mock.Mock()
        process.pid = 12345
        process.poll.return_value = None
        with mock.patch(__name__ + ".subprocess.Popen", side_effect=AssertionError("must not spawn")), \
                mock.patch(
                    __name__ + "._signal_group",
                    side_effect=AcceptanceFailure("denied", reason_code="CLEANUP-02"),
                ):
            with self.assertRaisesRegex(AcceptanceFailure, "denied"):
                _stop_owned_process(process, "synthetic fixture")


def main(arguments: list[str] | None = None, environment: dict[str, str] | None = None) -> int:
    args = sys.argv[1:] if arguments is None else arguments
    if args == ["--self-test"]:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(RunnerContractTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1
    env = dict(os.environ) if environment is None else environment
    allowed, reason = _opt_in_state(env)
    if not allowed:
        print(f"SKIP: {reason}; default CI starts no MCP server or fixture app.")
        return 0
    if len(args) != 2 or args[0] != "--server":
        print("ERROR: expected --server <local MCP server binary>.", file=sys.stderr)
        return 2
    try:
        server = _project_executable(args[1], "mac-control-mcp")
    except ValueError:
        print("ERROR: invalid local server path (reason_code=RUN-05).", file=sys.stderr)
        return 2
    return _run_acceptance(server)


if __name__ == "__main__":
    raise SystemExit(main())
