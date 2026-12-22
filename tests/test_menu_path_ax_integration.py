"""Opt-in runner for the read-only synthetic menu-path Accessibility fixture."""

from __future__ import annotations

import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from uuid import uuid4

from protocol_environment import NO_DESKTOP_SESSION


RUN_ENVIRONMENT_VARIABLE = "MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION"
IDLE_ENVIRONMENT_VARIABLE = "MACCONTROL_MENU_PATH_AX_USER_IDLE"
MUTATION_RUN_ENVIRONMENT_VARIABLE = "MACCONTROL_RUN_MENU_PATH_AX_MUTATION_INTEGRATION"
MUTATION_IDLE_ENVIRONMENT_VARIABLE = "MACCONTROL_MENU_PATH_AX_MUTATION_USER_IDLE"
PREFLIGHT_FAILURE = (
    "Accessibility permission is not available; no permission prompt or setting change was requested."
)
DESKTOP_SESSION_PREFLIGHT_FAILURE = (
    "This server process cannot reach the macOS desktop session; no fixture child or menu action was started."
)
DESKTOP_PREFLIGHT_FAILURE = (
    "The local desktop is locked or the Screen Curtain is not off; no fixture child or menu action was started."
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


def _run_fixture(
    binary_path: Path,
    server_binary_path: Path | None = None,
    enable_menu_mutations: bool = False,
) -> tuple[int, str]:
    if os.environ.get(IDLE_ENVIRONMENT_VARIABLE) != "1":
        raise RuntimeError("normal menu fixture launch requires explicit local user-idle attestation")

    command = [str(binary_path)]
    if server_binary_path is not None:
        command.extend(["--mac-control-server", str(server_binary_path)])
    if enable_menu_mutations:
        command.append("--include-menu-mutation-cases")
    process = subprocess.Popen(
        command,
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


def _is_known_safe_preflight_skip(output: str) -> bool:
    return any(
        line.rstrip().endswith(message)
        for line in output.splitlines()
        for message in (PREFLIGHT_FAILURE, DESKTOP_PREFLIGHT_FAILURE, DESKTOP_SESSION_PREFLIGHT_FAILURE)
    )


def _package_fixture_app(binary_path: Path) -> tuple[Path, Path]:
    """Put the test executable in a unique regular app bundle so AppKit exposes a menu bar."""

    if os.environ.get(IDLE_ENVIRONMENT_VARIABLE) != "1":
        raise RuntimeError("normal menu fixture packaging requires explicit local user-idle attestation")

    bundle_root = Path(tempfile.mkdtemp(prefix=".menu-path-fixture-", dir=binary_path.parent))
    try:
        contents = bundle_root / "MenuPathAXIntegration.app" / "Contents"
        executable_directory = contents / "MacOS"
        executable_directory.mkdir(parents=True)
        executable_path = executable_directory / "MenuPathAXIntegration"
        shutil.copy2(binary_path, executable_path)

        bundle_identifier = f"org.maccontrol.menu-path-fixture.{uuid4().hex}"
        info = {
            "CFBundleExecutable": executable_path.name,
            "CFBundleIdentifier": bundle_identifier,
            "CFBundleName": "MacControl Menu Path AX Fixture",
            "CFBundleDisplayName": "MacControl Menu Path AX Fixture",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "14.0",
            "NSHighResolutionCapable": True,
        }
        with (contents / "Info.plist").open("wb") as stream:
            plistlib.dump(info, stream)
        return bundle_root, executable_path
    except Exception as package_error:
        try:
            shutil.rmtree(bundle_root)
        except OSError as cleanup_error:
            raise OSError(
                f"fixture app packaging failed ({package_error}); partial bundle at {bundle_root} "
                f"could not be removed: {cleanup_error}"
            ) from package_error
        raise


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else argv
    if os.environ.get(RUN_ENVIRONMENT_VARIABLE) != "1":
        print(
            f"SKIP: set {RUN_ENVIRONMENT_VARIABLE}=1 to run the local menu-path AX fixture; "
            "the default CI path does not launch it."
        )
        return 0

    if os.environ.get(IDLE_ENVIRONMENT_VARIABLE) != "1":
        print(
            "SKIP: a normal menu-bearing app may affect foreground behavior; explicit local user-idle attestation is required "
            f"with {IDLE_ENVIRONMENT_VARIABLE}=1 before binary validation, packaging, or launch; "
            "no fixture child or menu action was started."
        )
        return 0

    enable_menu_mutations = os.environ.get(MUTATION_RUN_ENVIRONMENT_VARIABLE) == "1"
    if enable_menu_mutations and os.environ.get(MUTATION_IDLE_ENVIRONMENT_VARIABLE) != "1":
        print(
            "SKIP: synthetic menu mutation cases also require explicit local user-idle attestation; "
            "no fixture child or menu action was started."
        )
        return 0

    if len(arguments) != 1:
        print("ERROR: expected the compiled MenuPathAXIntegration binary path.", file=sys.stderr)
        return 2

    binary_path = Path(arguments[0]).expanduser().resolve()
    if not binary_path.is_file() or not os.access(binary_path, os.X_OK):
        print(f"ERROR: fixture binary is missing or not executable: {binary_path}", file=sys.stderr)
        return 2

    sibling_server = binary_path.with_name("mac-control-mcp")
    server_binary_path = (
        sibling_server
        if sibling_server.is_file() and os.access(sibling_server, os.X_OK)
        else None
    )
    if enable_menu_mutations and server_binary_path is None:
        print(
            "ERROR: synthetic menu mutation cases require the local mac-control-mcp binary beside the fixture.",
            file=sys.stderr,
        )
        return 2
    try:
        bundle_root, fixture_binary_path = _package_fixture_app(binary_path)
    except OSError as exc:
        print(f"FAIL: could not package the local AppKit fixture: {exc}", file=sys.stderr)
        return 1

    try:
        exit_code, output = _run_fixture(
            fixture_binary_path,
            server_binary_path,
            enable_menu_mutations=enable_menu_mutations,
        )
    except TimeoutError as exc:
        try:
            shutil.rmtree(bundle_root)
        except OSError as cleanup_error:
            print(
                f"FAIL: fixture process group was stopped, but its temporary app bundle could not be removed: {cleanup_error}",
                file=sys.stderr,
            )
            return 1
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    except (OSError, RuntimeError) as exc:
        print(
            "FAIL: could not run or clean up MenuPathAXIntegration: "
            f"{exc}\nFixture app bundle retained at {bundle_root} because this run did not return a verified cleanup result.",
            file=sys.stderr,
        )
        return 1
    try:
        shutil.rmtree(bundle_root)
    except OSError as exc:
        print(f"FAIL: fixture completed but its temporary app bundle could not be removed: {exc}", file=sys.stderr)
        return 1

    if exit_code == 0:
        if output:
            print(output, end="" if output.endswith("\n") else "\n")
        if any(line.startswith("MCP E2E skipped:") for line in output.splitlines()):
            print("PASS: direct synthetic AX checks completed; the MCP E2E portion was skipped.")
            return 0
        if any(line.startswith("Direct AX resolver checks skipped:") for line in output.splitlines()):
            print("PASS: the synthetic MCP integration completed; direct AX resolver checks were skipped by preflight.")
            return 0
        print("PASS: MenuPathAXIntegration completed without changing the frontmost app.")
        return 0

    if _is_known_safe_preflight_skip(output):
        if any(line.rstrip().endswith(DESKTOP_SESSION_PREFLIGHT_FAILURE) for line in output.splitlines()):
            print(f"SKIP: {NO_DESKTOP_SESSION} No child was started or settings changed.")
        elif any(line.rstrip().endswith(DESKTOP_PREFLIGHT_FAILURE) for line in output.splitlines()):
            print("SKIP: the desktop state is not safe for the local fixture; no child was started or settings changed.")
        else:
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
