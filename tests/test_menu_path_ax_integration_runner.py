"""Hermetic tests for the opt-in menu-path AX fixture process runner."""

from __future__ import annotations

import contextlib
import io
import os
import plistlib
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_menu_path_ax_integration as runner


class MenuPathAXIntegrationRunnerTests(unittest.TestCase):
    def write_executable(self, directory: Path, name: str, source: str) -> Path:
        path = directory / name
        path.write_text(f"#!{sys.executable}\n{source}", encoding="utf-8")
        path.chmod(0o700)
        return path

    def assert_pid_stopped(self, process_id: int) -> None:
        with self.assertRaises(ProcessLookupError):
            os.kill(process_id, 0)

    def wait_for_marker(self, marker: Path, timeout: float = 3.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if marker.is_file():
                return True
            time.sleep(0.01)
        return marker.is_file()

    def test_process_group_permission_denials_are_reported_as_unverified(self) -> None:
        with patch.object(runner.os, "killpg", side_effect=PermissionError("denied")):
            with self.assertRaisesRegex(RuntimeError, "cleanup unverified.*signaling"):
                runner._signal_fixture_group(12345, runner.signal.SIGTERM)
        with patch.object(runner.os, "killpg", side_effect=PermissionError("denied")):
            with self.assertRaisesRegex(RuntimeError, "cleanup unverified.*inspection"):
                runner._fixture_group_exists(12345)

    def test_default_gate_skips_before_binary_validation_or_launch(self) -> None:
        stdout = io.StringIO()
        with patch.dict(os.environ):
            os.environ.pop(runner.RUN_ENVIRONMENT_VARIABLE, None)
            os.environ.pop(runner.IDLE_ENVIRONMENT_VARIABLE, None)
            os.environ.pop(runner.MUTATION_RUN_ENVIRONMENT_VARIABLE, None)
            os.environ.pop(runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE, None)
            with patch.object(runner, "_run_fixture", side_effect=AssertionError("must not launch")):
                with contextlib.redirect_stdout(stdout):
                    result = runner.main(["/path/that/does/not/exist"])

        self.assertEqual(result, 0)
        self.assertIn("SKIP:", stdout.getvalue())
        self.assertIn(runner.RUN_ENVIRONMENT_VARIABLE, stdout.getvalue())

    def test_normal_menu_fixture_requires_user_idle_before_binary_validation_or_packaging(self) -> None:
        stdout = io.StringIO()
        with patch.dict(os.environ, {
            runner.RUN_ENVIRONMENT_VARIABLE: "1",
            runner.IDLE_ENVIRONMENT_VARIABLE: "",
            runner.MUTATION_RUN_ENVIRONMENT_VARIABLE: "",
            runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE: "",
        }), patch.object(runner, "_package_fixture_app", side_effect=AssertionError("must not package")), patch.object(
            runner, "_run_fixture", side_effect=AssertionError("must not launch")
        ):
            with contextlib.redirect_stdout(stdout):
                result = runner.main(["/path/that/does/not/exist"])

        self.assertEqual(result, 0)
        self.assertIn("user-idle attestation", stdout.getvalue())
        self.assertIn("before binary validation, packaging, or launch", stdout.getvalue())
        self.assertIn("no fixture child or menu action was started", stdout.getvalue())

    def test_menu_mutations_require_explicit_user_idle_before_binary_validation(self) -> None:
        stdout = io.StringIO()
        with patch.dict(os.environ, {
            runner.RUN_ENVIRONMENT_VARIABLE: "1",
            runner.IDLE_ENVIRONMENT_VARIABLE: "1",
            runner.MUTATION_RUN_ENVIRONMENT_VARIABLE: "1",
            runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE: "",
        }), patch.object(runner, "_run_fixture", side_effect=AssertionError("must not launch")):
            with contextlib.redirect_stdout(stdout):
                result = runner.main(["/path/that/does/not/exist"])

        self.assertEqual(result, 0)
        self.assertIn("SKIP:", stdout.getvalue())
        self.assertIn("user-idle attestation", stdout.getvalue())
        self.assertIn("no fixture child or menu action was started", stdout.getvalue())

    def test_menu_mutation_opt_in_requires_and_passes_local_server(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-mutation-opt-in-") as temporary:
            directory = Path(temporary)
            binary = self.write_executable(directory, "menu-path-ax-integration", "pass\n")
            server = self.write_executable(directory, "mac-control-mcp", "pass\n")
            stdout = io.StringIO()
            observed: list[tuple[Path, Path | None, bool]] = []

            def inspect_fixture(fixture_binary: Path,
                                server_binary: Path | None = None,
                                enable_menu_mutations: bool = False) -> tuple[int, str]:
                observed.append((fixture_binary, server_binary, enable_menu_mutations))
                return 0, "MenuPathAXIntegration passed"

            environment = {
                runner.RUN_ENVIRONMENT_VARIABLE: "1",
                runner.IDLE_ENVIRONMENT_VARIABLE: "1",
                runner.MUTATION_RUN_ENVIRONMENT_VARIABLE: "1",
                runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE: "1",
            }
            with patch.dict(os.environ, environment), patch.object(
                runner, "_run_fixture", side_effect=inspect_fixture
            ), contextlib.redirect_stdout(stdout):
                result = runner.main([str(binary)])

        self.assertEqual(result, 0)
        self.assertEqual(len(observed), 1)
        self.assertEqual(observed[0][1], server.resolve())
        self.assertTrue(observed[0][2])
        self.assertIn("PASS:", stdout.getvalue())

    def test_menu_mutation_flag_is_passed_exactly_once_without_launching_fixture(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-mutation-argv-") as temporary:
            directory = Path(temporary)
            binary = self.write_executable(directory, "menu-path-ax-integration", "pass\n")
            server = self.write_executable(directory, "mac-control-mcp", "pass\n")
            process = Mock()
            process.pid = 12345
            process.returncode = 0
            process.communicate.return_value = ("MenuPathAXIntegration passed", None)

            with patch.dict(os.environ, {runner.IDLE_ENVIRONMENT_VARIABLE: "1"}), patch.object(
                runner.subprocess, "Popen", return_value=process
            ) as popen, patch.object(runner, "_fixture_group_exists", return_value=False):
                exit_code, output = runner._run_fixture(
                    binary,
                    server,
                    enable_menu_mutations=True,
                )

        command = popen.call_args.args[0]
        self.assertEqual(
            command,
            [
                str(binary),
                "--mac-control-server",
                str(server),
                "--include-menu-mutation-cases",
            ],
        )
        self.assertEqual(command.count("--include-menu-mutation-cases"), 1)
        popen.assert_called_once()
        self.assertEqual(exit_code, 0)
        self.assertEqual(output, "MenuPathAXIntegration passed")

    def test_main_passes_companion_mac_control_server_to_fixture(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-server-argument-") as temporary:
            directory = Path(temporary)
            binary = self.write_executable(directory, "menu-path-ax-integration", "pass\n")
            server = self.write_executable(directory, "mac-control-mcp", "pass\n")
            stdout = io.StringIO()
            observed: list[tuple[Path, Path | None, bool]] = []

            def inspect_fixture_bundle(fixture_binary: Path,
                                       server_binary: Path | None = None,
                                       enable_menu_mutations: bool = False) -> tuple[int, str]:
                self.assertTrue(fixture_binary.is_file())
                self.assertEqual(fixture_binary.parent.name, "MacOS")
                self.assertEqual(fixture_binary.parents[2].name, "MenuPathAXIntegration.app")
                with (fixture_binary.parents[1] / "Info.plist").open("rb") as stream:
                    info = plistlib.load(stream)
                self.assertEqual(info["CFBundlePackageType"], "APPL")
                self.assertEqual(info["CFBundleExecutable"], fixture_binary.name)
                self.assertNotIn("LSUIElement", info)
                self.assertEqual(fixture_binary.read_bytes(), binary.read_bytes())
                observed.append((fixture_binary, server_binary, enable_menu_mutations))
                return 0, "MenuPathAXIntegration passed"

            with patch.dict(os.environ, {
                runner.RUN_ENVIRONMENT_VARIABLE: "1",
                runner.IDLE_ENVIRONMENT_VARIABLE: "1",
                runner.MUTATION_RUN_ENVIRONMENT_VARIABLE: "",
                runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE: "",
            }), patch.object(
                runner, "_run_fixture", side_effect=inspect_fixture_bundle
            ), contextlib.redirect_stdout(stdout):
                result = runner.main([str(binary)])
            self.assertTrue(binary.is_file())

        self.assertEqual(result, 0)
        self.assertEqual(len(observed), 1)
        fixture_binary, server_binary, _ = observed[0]
        self.assertEqual(server_binary, server.resolve())
        self.assertFalse(observed[0][2])
        self.assertFalse(fixture_binary.parents[3].exists())
        self.assertIn("PASS:", stdout.getvalue())

    def test_fixture_app_packaging_failure_removes_partial_unique_bundle(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-package-failure-") as temporary:
            directory = Path(temporary)
            binary = self.write_executable(directory, "menu-path-ax-integration", "pass\n")
            with patch.dict(os.environ, {runner.IDLE_ENVIRONMENT_VARIABLE: "1"}), patch.object(
                runner.plistlib, "dump", side_effect=OSError("synthetic plist write failure")
            ):
                with self.assertRaisesRegex(OSError, "synthetic plist write failure"):
                    runner._package_fixture_app(binary)

            self.assertEqual(list(directory.glob(".menu-path-fixture-*")), [])

    def test_packaging_and_launch_helpers_require_idle_attestation(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-idle-guard-") as temporary:
            binary = self.write_executable(Path(temporary), "fixture", "pass\n")
            with patch.dict(os.environ):
                os.environ.pop(runner.IDLE_ENVIRONMENT_VARIABLE, None)
                with self.assertRaisesRegex(RuntimeError, "packaging requires.*user-idle attestation"):
                    runner._package_fixture_app(binary)
                with self.assertRaisesRegex(RuntimeError, "launch requires.*user-idle attestation"), patch.object(
                    runner.subprocess, "Popen", side_effect=AssertionError("must not launch")
                ):
                    runner._run_fixture(binary)

    def test_accessibility_preflight_failure_is_intentionally_skipped(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-preflight-") as temporary:
            binary = self.write_executable(
                Path(temporary),
                "known-preflight-failure",
                "import sys\n"
                f"print('MenuPathAXIntegration failed: {runner.PREFLIGHT_FAILURE}', file=sys.stderr)\n"
                "raise SystemExit(1)\n",
            )
            stdout = io.StringIO()
            with patch.dict(os.environ, {
                runner.RUN_ENVIRONMENT_VARIABLE: "1",
                runner.IDLE_ENVIRONMENT_VARIABLE: "1",
                runner.MUTATION_RUN_ENVIRONMENT_VARIABLE: "",
                runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE: "",
            }):
                with contextlib.redirect_stdout(stdout):
                    result = runner.main([str(binary)])

        self.assertEqual(result, 0)
        self.assertIn("SKIP:", stdout.getvalue())
        self.assertIn("no permission prompt or setting change was requested", stdout.getvalue())

    def test_exact_unsafe_desktop_preflight_is_skipped_without_launching_fixture_child(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-desktop-preflight-") as temporary:
            binary = self.write_executable(
                Path(temporary),
                "unsafe-desktop-preflight",
                "import sys\n"
                f"print('MenuPathAXIntegration failed: {runner.DESKTOP_PREFLIGHT_FAILURE}', file=sys.stderr)\n"
                "raise SystemExit(1)\n",
            )
            stdout = io.StringIO()
            with patch.dict(os.environ, {
                runner.RUN_ENVIRONMENT_VARIABLE: "1",
                runner.IDLE_ENVIRONMENT_VARIABLE: "1",
                runner.MUTATION_RUN_ENVIRONMENT_VARIABLE: "",
                runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE: "",
            }), contextlib.redirect_stdout(stdout):
                result = runner.main([str(binary)])

        self.assertEqual(result, 0)
        self.assertIn("SKIP:", stdout.getvalue())
        self.assertIn("no child was started or settings changed", stdout.getvalue())

    def test_missing_desktop_session_skip_says_to_leave_the_sandbox(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-session-preflight-") as temporary:
            binary = self.write_executable(
                Path(temporary),
                "missing-session-preflight",
                "import sys\n"
                f"print('MenuPathAXIntegration failed: {runner.DESKTOP_SESSION_PREFLIGHT_FAILURE}', file=sys.stderr)\n"
                "raise SystemExit(1)\n",
            )
            stdout = io.StringIO()
            with patch.dict(os.environ, {
                runner.RUN_ENVIRONMENT_VARIABLE: "1",
                runner.IDLE_ENVIRONMENT_VARIABLE: "1",
                runner.MUTATION_RUN_ENVIRONMENT_VARIABLE: "",
                runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE: "",
            }), contextlib.redirect_stdout(stdout):
                result = runner.main([str(binary)])

        self.assertEqual(result, 0)
        self.assertIn("SKIP:", stdout.getvalue())
        self.assertIn("outside the sandbox", stdout.getvalue())

    def test_other_fixture_failure_is_propagated(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-failure-") as temporary:
            binary = self.write_executable(
                Path(temporary),
                "unexpected-failure",
                "import sys\nprint('Accessibility permission is not available', file=sys.stderr)\n"
                "raise SystemExit(7)\n",
            )
            stderr = io.StringIO()
            with patch.dict(os.environ, {
                runner.RUN_ENVIRONMENT_VARIABLE: "1",
                runner.IDLE_ENVIRONMENT_VARIABLE: "1",
                runner.MUTATION_RUN_ENVIRONMENT_VARIABLE: "",
                runner.MUTATION_IDLE_ENVIRONMENT_VARIABLE: "",
            }):
                with contextlib.redirect_stderr(stderr):
                    result = runner.main([str(binary)])

        self.assertEqual(result, 7)
        self.assertIn("FAIL: MenuPathAXIntegration exited with status 7", stderr.getvalue())
        self.assertIn("Accessibility permission is not available", stderr.getvalue())

    def test_timeout_kills_and_verifies_the_entire_process_group(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-timeout-") as temporary:
            directory = Path(temporary)
            child_pid_file = directory / "child.pid"
            child_exit_marker = directory / "child-exited"
            parent_exit_marker = directory / "parent-exited"
            child_source = (
                "import pathlib, sys, time; time.sleep(2.0); "
                "pathlib.Path(sys.argv[1]).write_text('exited')"
            )
            binary = self.write_executable(
                directory,
                "timeout-parent",
                "import subprocess, sys, time\n"
                f"child = subprocess.Popen([sys.executable, '-B', '-c', {child_source!r}, "
                f"{str(child_exit_marker)!r}])\n"
                f"open({str(child_pid_file)!r}, 'w').write(str(child.pid))\n"
                "print(child.pid, flush=True)\n"
                "time.sleep(3.0)\n"
                f"open({str(parent_exit_marker)!r}, 'w').write('exited')\n",
            )

            try:
                with patch.dict(os.environ, {runner.IDLE_ENVIRONMENT_VARIABLE: "1"}), patch.object(
                    runner, "FIXTURE_TIMEOUT_SECONDS", 1
                ), patch.object(
                    runner, "TERMINATION_GRACE_SECONDS", 1
                ):
                    with self.assertRaisesRegex(TimeoutError, "process group was stopped"):
                        runner._run_fixture(binary)
            except (AssertionError, RuntimeError):
                # If the host blocks timeout cleanup unexpectedly, let the bounded
                # synthetic parent and child self-exit before failing the test.
                self.assertTrue(self.wait_for_marker(child_exit_marker, timeout=4.0))
                self.assertTrue(self.wait_for_marker(parent_exit_marker, timeout=4.0))
                raise

            self.assertTrue(child_pid_file.is_file())
            self.assert_pid_stopped(int(child_pid_file.read_text(encoding="utf-8")))

    def test_parent_exit_permission_denial_fails_closed_and_waits_for_bounded_child(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-parent-exit-") as temporary:
            directory = Path(temporary)
            child_pid_file = directory / "child.pid"
            child_ready_marker = directory / "child-ready"
            child_exit_marker = directory / "child-exited"
            child_source = (
                "import pathlib, sys, time; pathlib.Path(sys.argv[1]).write_text('ready'); "
                "time.sleep(0.3); "
                "pathlib.Path(sys.argv[2]).write_text('exited')"
            )
            binary = self.write_executable(
                directory,
                "early-exit-parent",
                "import pathlib, subprocess, sys, time\n"
                f"child = subprocess.Popen([sys.executable, '-B', '-c', {child_source!r}, "
                f"{str(child_ready_marker)!r}, {str(child_exit_marker)!r}], "
                "stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n"
                f"open({str(child_pid_file)!r}, 'w').write(str(child.pid))\n"
                f"deadline = time.monotonic() + 2.0\n"
                f"while not pathlib.Path({str(child_ready_marker)!r}).is_file() and time.monotonic() < deadline:\n"
                "    time.sleep(0.01)\n",
            )

            with patch.dict(os.environ, {runner.IDLE_ENVIRONMENT_VARIABLE: "1"}), patch.object(
                runner.os,
                "killpg",
                side_effect=PermissionError("synthetic orphaned-group denial"),
            ) as killpg, patch.object(runner, "_stop_fixture_group") as stop_group:
                with self.assertRaisesRegex(RuntimeError, "cleanup unverified.*inspection"):
                    runner._run_fixture(binary)

            self.assertTrue(child_pid_file.is_file())
            self.assertTrue(self.wait_for_marker(child_exit_marker))
            self.assertTrue(killpg.called)
            self.assertTrue(all(call.args[1] == 0 for call in killpg.call_args_list))
            stop_group.assert_not_called()


if __name__ == "__main__":
    unittest.main()
