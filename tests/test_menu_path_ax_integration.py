"""Opt-in runner for the read-only synthetic menu-path Accessibility fixture."""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import time
from pathlib import Path


RUN_ENVIRONMENT_VARIABLE = "MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION"
PREFLIGHT_FAILURE = (
    "Accessibility permission is not available; no permission prompt or setting change was requested."
)
FIXTURE_TIMEOUT_SECONDS = 60
TERMINATION_GRACE_SECONDS = 3


def _signal_fixture_group(process_id: int, requested_signal: int) -> None:
    try:
        os.killpg(process_id, requested_signal)
    except ProcessLookupError:
        pass
    except PermissionError as exc:
        raise RuntimeError(
            "fixture process-group cleanup unverified: the host denied process-group signaling"
        ) from exc


def _output_text(output: str | bytes | None) -> str:
    if isinstance(output, bytes):
        return output.decode("utf-8", errors="replace")
    return output or ""


def _fixture_group_exists(process_id: int) -> bool:
    try:
        os.killpg(process_id, 0)
    except ProcessLookupError:
        return False
    except PermissionError as exc:
        raise RuntimeError(
            "fixture process-group cleanup unverified: the host denied process-group inspection"
        ) from exc
    return True


def _stop_fixture_group(process: subprocess.Popen[str]) -> str:
    """Stop the fixture process group and collect its remaining output."""

    _signal_fixture_group(process.pid, signal.SIGTERM)
    try:
        output, _ = process.communicate(timeout=TERMINATION_GRACE_SECONDS)
    except subprocess.TimeoutExpired as exc:
        output = _output_text(exc.output)
        _signal_fixture_group(process.pid, signal.SIGKILL)
        try:
            final_output, _ = process.communicate(timeout=TERMINATION_GRACE_SECONDS)
            output = _output_text(final_output) or output
        except subprocess.TimeoutExpired as cleanup_error:
            raise RuntimeError("could not reap fixture parent after SIGKILL") from cleanup_error

    # The fixture child inherits this dedicated group. Escalate only when a child
    # remains after SIGTERM; signaling a group that has already exited is both
    # unnecessary and can fail on hosts that restrict process-group signaling.
    if _fixture_group_exists(process.pid):
        _signal_fixture_group(process.pid, signal.SIGKILL)
    deadline = time.monotonic() + TERMINATION_GRACE_SECONDS
    while _fixture_group_exists(process.pid) and time.monotonic() < deadline:
        time.sleep(0.05)
    if _fixture_group_exists(process.pid):
        raise RuntimeError("could not confirm fixture process-group cleanup after SIGKILL")
    return output or ""


def _run_fixture(binary_path: Path) -> tuple[int, str]:
    process = subprocess.Popen(
        [str(binary_path)],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
        start_new_session=True,
    )
    timed_out = False
    output = ""
    try:
        try:
            raw_output, _ = process.communicate(timeout=FIXTURE_TIMEOUT_SECONDS)
            output = _output_text(raw_output)
        except subprocess.TimeoutExpired as exc:
            timed_out = True
            try:
                cleanup_output = _stop_fixture_group(process)
            except RuntimeError as cleanup_error:
                raise RuntimeError(
                    f"fixture timed out and cleanup was not confirmed: {cleanup_error}"
                ) from exc
            raise TimeoutError(
                f"fixture exceeded {FIXTURE_TIMEOUT_SECONDS}s and its process group was stopped.\n"
                f"{cleanup_output}"
            ) from exc

        if process.returncode is None:
            raise RuntimeError("fixture parent was not reaped after communicate completed")
        return process.returncode, output
    finally:
        if _fixture_group_exists(process.pid):
            cleanup_output = _stop_fixture_group(process)
            if not timed_out:
                raise RuntimeError(
                    "fixture exited while leaving child process(es) in its dedicated group; "
                    "the group was terminated and cleanup verified.\n"
                    f"{output}{cleanup_output}"
                )


def _is_known_accessibility_preflight_failure(output: str) -> bool:
    return any(line.rstrip().endswith(PREFLIGHT_FAILURE) for line in output.splitlines())


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else argv
    if os.environ.get(RUN_ENVIRONMENT_VARIABLE) != "1":
        print(
            f"SKIP: set {RUN_ENVIRONMENT_VARIABLE}=1 to run the local read-only AX fixture; "
            "the default CI path does not launch it."
        )
        return 0

    if len(arguments) != 1:
        print("ERROR: expected the compiled MenuPathAXIntegration binary path.", file=sys.stderr)
        return 2

    binary_path = Path(arguments[0]).expanduser().resolve()
    if not binary_path.is_file() or not os.access(binary_path, os.X_OK):
        print(f"ERROR: fixture binary is missing or not executable: {binary_path}", file=sys.stderr)
        return 2

    try:
        exit_code, output = _run_fixture(binary_path)
    except TimeoutError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    except (OSError, RuntimeError) as exc:
        print(f"FAIL: could not run or clean up MenuPathAXIntegration: {exc}", file=sys.stderr)
        return 1

    if exit_code == 0:
        if output:
            print(output, end="" if output.endswith("\n") else "\n")
        print("PASS: MenuPathAXIntegration completed without changing the frontmost app.")
        return 0

    if _is_known_accessibility_preflight_failure(output):
        print(
            "SKIP: the fixture's process-level Accessibility preflight is unavailable; "
            "no permission prompt or setting change was requested."
        )
        return 0

    print(f"FAIL: MenuPathAXIntegration exited with status {exit_code}.", file=sys.stderr)
    if output:
        print(output, end="" if output.endswith("\n") else "\n", file=sys.stderr)
    return exit_code or 1


if __name__ == "__main__":
    raise SystemExit(main())
