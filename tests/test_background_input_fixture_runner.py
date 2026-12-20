"""Hermetic contract tests for the background fixture runner's launch fallback."""

from __future__ import annotations

import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_background_input_fixture as runner


class FakeMCP:
    def __init__(self, *, launch_result=None, launch_error=None, app_lists=(), statuses=()):
        self.launch_result = launch_result
        self.launch_error = launch_error
        self.app_lists = list(app_lists)
        self.statuses = list(statuses)
        self.calls: list[tuple[str, dict]] = []

    def call(self, name, arguments, timeout=60):
        self.calls.append((name, arguments))
        if name == "mac_launch_app":
            return self.launch_result, self.launch_error
        if name == "mac_list_apps":
            if not self.app_lists:
                raise AssertionError("unexpected app-list request")
            return {"apps": self.app_lists.pop(0)}, None
        if name == "mac_status":
            if not self.statuses:
                raise AssertionError("unexpected status request")
            status = self.statuses.pop(0) if len(self.statuses) > 1 else self.statuses[0]
            return status, None
        raise AssertionError(f"unexpected tool call: {name}")


class BackgroundInputFixtureRunnerTests(unittest.TestCase):
    bundle_id = f"{runner.FIXTURE_BUNDLE_ID_PREFIX}{'a' * 32}"
    original_bundle = "com.example.foreground"
    original_name = "Known Foreground"
    cursor = (31.5, 72)
    foreground_status = {
        "frontmost_bundle_id": original_bundle,
        "frontmost_app": original_name,
        "cursor_display": {"x": cursor[0], "y": cursor[1]},
    }

    def make_fixture_bundle(self, build_root: Path, *, bundle_id: str | None = None) -> Path:
        folder = build_root / "background-input-fixture-contract"
        app = folder / runner.FIXTURE_BUNDLE_NAME
        executable_dir = app / "Contents" / "MacOS"
        executable_dir.mkdir(parents=True)
        (executable_dir / "BackgroundInputFixture").write_text("fixture", encoding="utf-8")
        with (app / "Contents" / "Info.plist").open("wb") as stream:
            plistlib.dump({
                "CFBundleIdentifier": bundle_id or self.bundle_id,
                "CFBundleExecutable": "BackgroundInputFixture",
                "CFBundlePackageType": "APPL",
            }, stream)
        return app

    def fake_mcp(self, *, app_lists=(), statuses=(), launch_result=None, launch_error=None) -> FakeMCP:
        return FakeMCP(
            launch_result=launch_result,
            launch_error=launch_error,
            app_lists=app_lists,
            statuses=statuses,
        )

    def test_successful_mac_launch_app_path_is_preserved(self) -> None:
        mcp = self.fake_mcp(launch_result={
            "bundle_id": self.bundle_id, "pid": 420, "active": False,
        })

        with patch.object(runner.subprocess, "run", side_effect=AssertionError("fallback must not run")):
            pid, used_fallback = runner.launch_fixture_with_app_not_found_fallback(
                mcp, app=Path("unused"), bundle_id=self.bundle_id,
                original_bundle=self.original_bundle, original_name=self.original_name,
                baseline_cursor=self.cursor,
            )

        self.assertEqual(pid, 420)
        self.assertFalse(used_fallback)
        self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_app_not_found_opens_only_the_validated_exact_bundle_in_background(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
            build_root = Path(temporary)
            app = self.make_fixture_bundle(build_root)
            fixture = {"bundle_id": self.bundle_id, "pid": 421, "active": False}
            mcp = self.fake_mcp(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False,
                              "message": "synthetic missing URL"},
                app_lists=[[], [fixture]],
                statuses=[self.foreground_status],
            )
            with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)
            ) as open_app:
                pid, used_fallback = runner.launch_fixture_with_app_not_found_fallback(
                    mcp, app=app, bundle_id=self.bundle_id,
                    original_bundle=self.original_bundle, original_name=self.original_name,
                    baseline_cursor=self.cursor,
                )

        self.assertEqual(pid, 421)
        self.assertTrue(used_fallback)
        open_app.assert_called_once()
        args = open_app.call_args.args[0]
        self.assertEqual(args, ["/usr/bin/open", "-g", "-n", str(app)])
        self.assertEqual(open_app.call_args.kwargs["cwd"], app.parent)
        self.assertEqual(
            [name for name, _ in mcp.calls],
            ["mac_launch_app", "mac_status", "mac_status", "mac_list_apps",
             "mac_list_apps", "mac_status", "mac_status"],
        )

    def test_non_app_not_found_error_never_uses_fallback(self) -> None:
        mcp = self.fake_mcp(launch_error={"code": "PERMISSION_DENIED", "message": "no"})
        with patch.object(runner.subprocess, "run", side_effect=AssertionError("fallback must not run")):
            with self.assertRaisesRegex(AssertionError, "PERMISSION_DENIED"):
                runner.launch_fixture_with_app_not_found_fallback(
                    mcp, app=Path("unused"), bundle_id=self.bundle_id,
                    original_bundle=self.original_bundle, original_name=self.original_name,
                    baseline_cursor=self.cursor,
                )
        self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_app_not_found_with_unknown_delivery_never_uses_fallback(self) -> None:
        mcp = self.fake_mcp(launch_error={"code": "APP_NOT_FOUND", "delivered": None})
        with patch.object(runner.subprocess, "run", side_effect=AssertionError("unknown outcome must not open")):
            with self.assertRaisesRegex(AssertionError, "requires confirmed undelivered APP_NOT_FOUND"):
                runner.launch_fixture_with_app_not_found_fallback(
                    mcp, app=Path("unused"), bundle_id=self.bundle_id,
                    original_bundle=self.original_bundle, original_name=self.original_name,
                    baseline_cursor=self.cursor,
                )
        self.assertEqual([name for name, _ in mcp.calls], ["mac_launch_app"])

    def test_non_runner_bundle_path_is_rejected_before_open(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
            build_root = Path(temporary) / "build"
            build_root.mkdir()
            app = self.make_fixture_bundle(Path(temporary) / "outside")
            mcp = self.fake_mcp(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                statuses=[self.foreground_status],
            )
            with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                runner.subprocess, "run", side_effect=AssertionError("unsafe path must not open")
            ):
                with self.assertRaisesRegex(AssertionError, "outside this runner"):
                    runner.launch_fixture_with_app_not_found_fallback(
                        mcp, app=app, bundle_id=self.bundle_id,
                        original_bundle=self.original_bundle, original_name=self.original_name,
                        baseline_cursor=self.cursor,
                    )

    def test_existing_fixture_process_is_not_launched_again(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
            build_root = Path(temporary)
            app = self.make_fixture_bundle(build_root)
            mcp = self.fake_mcp(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                app_lists=[[{"bundle_id": self.bundle_id, "pid": 440, "active": False}]],
                statuses=[self.foreground_status],
            )
            with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                runner.subprocess, "run", side_effect=AssertionError("existing process must not launch")
            ):
                with self.assertRaisesRegex(AssertionError, "appeared after APP_NOT_FOUND"):
                    runner.launch_fixture_with_app_not_found_fallback(
                        mcp, app=app, bundle_id=self.bundle_id,
                        original_bundle=self.original_bundle, original_name=self.original_name,
                        baseline_cursor=self.cursor,
                    )

    def test_fallback_refuses_foreground_or_cursor_change_before_open(self) -> None:
        changed_foreground = {
            **self.foreground_status,
            "frontmost_bundle_id": "com.example.changed",
            "frontmost_app": "Changed Foreground",
        }
        for status, message in (
            (changed_foreground, "foreground changed"),
            ({**self.foreground_status, "cursor_display": {"x": 33, "y": 72}}, "cursor changed"),
        ):
            with self.subTest(message=message), tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
                build_root = Path(temporary)
                app = self.make_fixture_bundle(build_root)
                mcp = self.fake_mcp(
                    launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                    statuses=[status],
                )
                with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                    runner.subprocess, "run", side_effect=AssertionError("changed desktop must not open")
                ):
                    with self.assertRaises(AssertionError):
                        runner.launch_fixture_with_app_not_found_fallback(
                            mcp, app=app, bundle_id=self.bundle_id,
                            original_bundle=self.original_bundle, original_name=self.original_name,
                            baseline_cursor=self.cursor,
                        )

    def test_fallback_refuses_ambiguous_or_active_fixture_process(self) -> None:
        for app_list, message in (
            ([{"bundle_id": self.bundle_id, "pid": 430, "active": False},
              {"bundle_id": self.bundle_id, "pid": 431, "active": False}], "More than one"),
            ([{"bundle_id": self.bundle_id, "pid": 432, "active": True}], "inactive fixture PID"),
            ([{"bundle_id": self.bundle_id, "pid": "not-an-int", "active": False}], "valid, inactive fixture PID"),
        ):
            with self.subTest(message=message), tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
                build_root = Path(temporary)
                app = self.make_fixture_bundle(build_root)
                mcp = self.fake_mcp(
                    launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                    app_lists=[[], app_list],
                    statuses=[self.foreground_status],
                )
                with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                    runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)
                ):
                    with self.assertRaisesRegex(AssertionError, message):
                        runner.launch_fixture_with_app_not_found_fallback(
                            mcp, app=app, bundle_id=self.bundle_id,
                            original_bundle=self.original_bundle, original_name=self.original_name,
                            baseline_cursor=self.cursor,
                        )

    def test_fallback_refuses_missing_process_after_open(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
            build_root = Path(temporary)
            app = self.make_fixture_bundle(build_root)
            mcp = self.fake_mcp(
                launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                app_lists=[[], []],
                statuses=[self.foreground_status],
            )
            with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)
            ) as open_app, patch.object(runner.time, "monotonic", side_effect=[0, 16]):
                with self.assertRaisesRegex(AssertionError, "did not expose one matching fixture PID"):
                    runner.launch_fixture_with_app_not_found_fallback(
                        mcp, app=app, bundle_id=self.bundle_id,
                        original_bundle=self.original_bundle, original_name=self.original_name,
                        baseline_cursor=self.cursor,
                    )
        open_app.assert_called_once()

    def test_fallback_rechecks_foreground_and_cursor_after_open(self) -> None:
        fixture = {"bundle_id": self.bundle_id, "pid": 450, "active": False}
        changed_foreground = {
            **self.foreground_status,
            "frontmost_bundle_id": "com.example.changed",
            "frontmost_app": "Changed Foreground",
        }
        changed_cursor = {**self.foreground_status, "cursor_display": {"x": 34, "y": 72}}
        for statuses, message in (
            ([self.foreground_status, self.foreground_status, changed_foreground], "foreground changed"),
            ([self.foreground_status, self.foreground_status, self.foreground_status, changed_cursor], "cursor changed"),
        ):
            with self.subTest(message=message), tempfile.TemporaryDirectory(prefix="fixture-runner-contract-") as temporary:
                build_root = Path(temporary)
                app = self.make_fixture_bundle(build_root)
                mcp = self.fake_mcp(
                    launch_error={"code": "APP_NOT_FOUND", "delivered": False},
                    app_lists=[[], [fixture]],
                    statuses=statuses,
                )
                with patch.object(runner, "BUILD_ROOT", build_root), patch.object(
                    runner.subprocess, "run", return_value=SimpleNamespace(returncode=0)
                ) as open_app:
                    with self.assertRaises(AssertionError):
                        runner.launch_fixture_with_app_not_found_fallback(
                            mcp, app=app, bundle_id=self.bundle_id,
                            original_bundle=self.original_bundle, original_name=self.original_name,
                            baseline_cursor=self.cursor,
                        )
                open_app.assert_called_once()


if __name__ == "__main__":
    unittest.main()
