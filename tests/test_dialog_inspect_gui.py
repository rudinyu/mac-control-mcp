"""Explicitly gated local integration runner for the read-only dialog-inspect AX fixture."""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import time
import unittest
from pathlib import Path


RUN_ENV = "MACCONTROL_RUN_DIALOG_INSPECT_GUI"
IDLE_ENV = "MACCONTROL_DIALOG_INSPECT_USER_IDLE"
IDLE_ATTESTATION = "I_AM_IDLE"
TIMEOUT_SECONDS = 90
GRACE_SECONDS = 3
PROJECT_ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = PROJECT_ROOT / ".build"


def _opt_in_state(environment: dict[str, str]) -> tuple[str, str | None]:
    if environment.get(RUN_ENV) != "1":
        return "skip", f"set {RUN_ENV}=1 to opt into the local synthetic GUI integration"
    if environment.get(IDLE_ENV) != IDLE_ATTESTATION:
        return "skip", f"set {IDLE_ENV}={IDLE_ATTESTATION} only while the Mac is idle"
    return "run", None


def _safe_skip_reasons(output: str) -> list[str]:
    return [line.removeprefix("SAFE_SKIP:").strip() for line in output.splitlines()
            if line.startswith("SAFE_SKIP:")]


def _project_executable(value: str, expected_name: str) -> Path:
    candidate = Path(value).expanduser()
    if not candidate.is_absolute():
        candidate = PROJECT_ROOT / candidate
    try:
        resolved = candidate.resolve(strict=True)
        resolved.relative_to(BUILD_ROOT.resolve(strict=True))
    except (OSError, ValueError) as exc:
        raise ValueError(f"path must resolve to an existing project-local .build executable: {value}") from exc
    if resolved.name != expected_name or not resolved.is_file() or not os.access(resolved, os.X_OK):
        raise ValueError(f"expected executable {expected_name} under the project .build directory")
    return resolved


def _signal_group(group_id: int, requested_signal: int) -> None:
    try:
        os.killpg(group_id, requested_signal)
    except ProcessLookupError:
        pass
    except PermissionError as exc:
        raise RuntimeError("fixture process-group cleanup is unverified: signaling was denied") from exc


def _group_exists(group_id: int) -> bool:
    try:
        os.killpg(group_id, 0)
    except ProcessLookupError:
        return False
    except PermissionError as exc:
        raise RuntimeError("fixture process-group cleanup is unverified: inspection was denied") from exc
    return True


def _stop_group(process: subprocess.Popen[str]) -> str:
    _signal_group(process.pid, signal.SIGTERM)
    try:
        output, _ = process.communicate(timeout=GRACE_SECONDS)
    except subprocess.TimeoutExpired:
        _signal_group(process.pid, signal.SIGKILL)
        try:
            output, _ = process.communicate(timeout=GRACE_SECONDS)
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError("fixture parent could not be reaped after SIGKILL") from exc
    if _group_exists(process.pid):
        _signal_group(process.pid, signal.SIGKILL)
    deadline = time.monotonic() + GRACE_SECONDS
    while _group_exists(process.pid) and time.monotonic() < deadline:
        time.sleep(0.05)
    if _group_exists(process.pid):
        raise RuntimeError("fixture process-group cleanup could not be confirmed")
    return output or ""


def _execute(binary: Path, server: Path) -> tuple[int, str]:
    process = subprocess.Popen(
        [str(binary), "--mac-control-server", str(server)],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
        start_new_session=True,
    )
    try:
        output, _ = process.communicate(timeout=TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired as exc:
        try:
            cleanup_output = _stop_group(process)
        except RuntimeError as cleanup_error:
            raise RuntimeError(f"fixture timed out and cleanup was not confirmed: {cleanup_error}") from exc
        raise TimeoutError(f"fixture exceeded {TIMEOUT_SECONDS}s and was stopped.\n{cleanup_output}") from exc
    if process.returncode is None:
        raise RuntimeError("fixture parent was not reaped after communicate completed")
    if _group_exists(process.pid):
        cleanup_output = _stop_group(process)
        raise RuntimeError(
            "fixture exited while leaving child processes in its dedicated group; cleanup was attempted.\n"
            f"{output}{cleanup_output}"
        )
    return process.returncode, output or ""


class GateContractTests(unittest.TestCase):
    def test_default_ci_skips_before_any_path_validation(self) -> None:
        state, reason = _opt_in_state({})
        self.assertEqual(state, "skip")
        self.assertIn(RUN_ENV, reason or "")

    def test_live_fixture_requires_explicit_idle_attestation(self) -> None:
        state, reason = _opt_in_state({RUN_ENV: "1"})
        self.assertEqual(state, "skip")
        self.assertIn(IDLE_ENV, reason or "")

    def test_both_explicit_attestations_open_only_the_runner_gate(self) -> None:
        state, reason = _opt_in_state({RUN_ENV: "1", IDLE_ENV: IDLE_ATTESTATION})
        self.assertEqual((state, reason), ("run", None))

    def test_native_panel_surface_limitation_is_a_skip_not_a_pass(self) -> None:
        reasons = _safe_skip_reasons(
            "SAFE_SKIP: mac_dialog_inspect did not expose a verified owner-bound AXSheet"
        )
        self.assertEqual(reasons, ["mac_dialog_inspect did not expose a verified owner-bound AXSheet"])
        self.assertEqual(_safe_skip_reasons("PASS: NSOpenPanel summary verified."), [])

    def test_project_executable_rejects_paths_outside_build(self) -> None:
        with self.assertRaisesRegex(ValueError, "project-local .build"):
            _project_executable(str(Path(sys.executable).resolve()), "dialog-inspect-integration")


def main(arguments: list[str] | None = None, environment: dict[str, str] | None = None) -> int:
    args = sys.argv[1:] if arguments is None else arguments
    if args == ["--self-test"]:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(GateContractTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1

    env = dict(os.environ) if environment is None else environment
    state, reason = _opt_in_state(env)
    if state == "skip":
        print(f"SKIP: {reason}; default CI starts no MCP server, GUI fixture, or permission flow.")
        return 0

    if len(args) != 3 or args[1] != "--server":
        print("ERROR: expected <fixture binary> --server <local server binary>.", file=sys.stderr)
        return 2
    try:
        binary = _project_executable(args[0], "dialog-inspect-integration")
        server = _project_executable(args[2], "mac-control-mcp")
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    try:
        exit_code, output = _execute(binary, server)
    except TimeoutError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    except (OSError, RuntimeError) as exc:
        print(f"FAIL: local fixture could not run or clean up: {exc}", file=sys.stderr)
        return 1

    if output:
        print(output, end="" if output.endswith("\n") else "\n")
    safe_skip_reasons = _safe_skip_reasons(output)
    if exit_code == 0 and safe_skip_reasons:
        for safe_skip_reason in safe_skip_reasons:
            print(f"SKIP: {safe_skip_reason}. Native panel coverage was not counted as a pass.")
        return 0
    if exit_code == 0:
        print("PASS: no-sheet, generic-sheet, NSOpenPanel, and NSSavePanel MCP summaries matched the synthetic fixture.")
        return 0
    print(f"FAIL: DialogInspectIntegration exited with status {exit_code}.", file=sys.stderr)
    return exit_code or 1


if __name__ == "__main__":
    raise SystemExit(main())
