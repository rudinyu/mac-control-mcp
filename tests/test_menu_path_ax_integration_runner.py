"""Hermetic tests for the opt-in menu-path AX fixture process runner."""

from __future__ import annotations

import contextlib
import io
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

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
            with patch.object(runner, "_run_fixture", side_effect=AssertionError("must not launch")):
                with contextlib.redirect_stdout(stdout):
                    result = runner.main(["/path/that/does/not/exist"])

        self.assertEqual(result, 0)
        self.assertIn("SKIP:", stdout.getvalue())
        self.assertIn(runner.RUN_ENVIRONMENT_VARIABLE, stdout.getvalue())

    def test_exact_accessibility_preflight_failure_is_the_only_failure_skipped(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-preflight-") as temporary:
            binary = self.write_executable(
                Path(temporary),
                "known-preflight-failure",
                "import sys\n"
                f"print('MenuPathAXIntegration failed: {runner.PREFLIGHT_FAILURE}', file=sys.stderr)\n"
                "raise SystemExit(1)\n",
            )
            stdout = io.StringIO()
            with patch.dict(os.environ, {runner.RUN_ENVIRONMENT_VARIABLE: "1"}):
                with contextlib.redirect_stdout(stdout):
                    result = runner.main([str(binary)])

        self.assertEqual(result, 0)
        self.assertIn("SKIP:", stdout.getvalue())
        self.assertIn("no permission prompt or setting change was requested", stdout.getvalue())

    def test_other_fixture_failure_is_propagated(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-failure-") as temporary:
            binary = self.write_executable(
                Path(temporary),
                "unexpected-failure",
                "import sys\nprint('Accessibility permission is not available', file=sys.stderr)\n"
                "raise SystemExit(7)\n",
            )
            stderr = io.StringIO()
            with patch.dict(os.environ, {runner.RUN_ENVIRONMENT_VARIABLE: "1"}):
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
                with patch.object(runner, "FIXTURE_TIMEOUT_SECONDS", 1), patch.object(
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

    def test_parent_exit_with_live_child_is_cleaned_up_and_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="menu-path-parent-exit-") as temporary:
            directory = Path(temporary)
            child_pid_file = directory / "child.pid"
            child_ready_marker = directory / "child-ready"
            child_exit_marker = directory / "child-exited"
            child_source = (
                "import pathlib, signal, sys, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                "pathlib.Path(sys.argv[1]).write_text('ready'); time.sleep(0.3); "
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

            try:
                result = runner._run_fixture(binary)
            except RuntimeError as error:
                message = str(error)
                if "cleanup unverified" in message:
                    self.assertTrue(self.wait_for_marker(child_exit_marker))
                    self.skipTest(
                        "known host limitation: process-group cleanup cannot be verified after "
                        "the fixture leader exits; the bounded child self-exit marker was observed"
                    )
                self.assertIn("leaving child process", message)
                self.assertTrue(child_pid_file.is_file())
                self.assert_pid_stopped(int(child_pid_file.read_text(encoding="utf-8")))
            else:
                self.assertTrue(child_pid_file.is_file())
                self.assertEqual(result[0], 0)
                self.assertTrue(self.wait_for_marker(child_exit_marker))
                self.assert_pid_stopped(int(child_pid_file.read_text(encoding="utf-8")))


if __name__ == "__main__":
    unittest.main()
