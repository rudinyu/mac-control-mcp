#!/usr/bin/env python3
"""Offline tests for the bounded mac_diagnostics export helper."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "export-diagnostics.py"
MAX_INPUT_BYTES = 256 * 1024
EXPORTER_SPEC = importlib.util.spec_from_file_location("diagnostics_exporter", SCRIPT)
if EXPORTER_SPEC is None or EXPORTER_SPEC.loader is None:
    raise RuntimeError("Could not load the diagnostics exporter for failure-injection tests.")
exporter = importlib.util.module_from_spec(EXPORTER_SPEC)
EXPORTER_SPEC.loader.exec_module(exporter)


def valid_report() -> dict[str, object]:
    return {
        "schema_version": 1,
        "runtime": {"version": "3.2.1"},
        "installed_helper": {
            "status": "unknown",
            "version": None,
            "matches_runtime": None,
            "error_code": "installed_helper_identity_not_verified",
        },
        "permissions": {"accessibility": "granted", "screen_recording": "not_granted"},
        "browser_bridges": {
            name: {
                "server_component_status": "included",
                "extension_connection_status": "unknown",
                "in_memory_registration_evidence": evidence,
                "error_code": "extension_connection_not_probed",
            }
            for name, evidence in (
                ("chrome", "peer_registered_unverified"),
                ("firefox", "no_peer_registered"),
                ("safari", "unknown"),
            )
        },
        "capture_methods": {
            "screen_capture_kit": {
                "component_status": "included",
                "runtime_loadability": "available",
                "test_status": "not_tested",
                "error_code": None,
            },
            "skylight_window": {
                "component_status": "included",
                "runtime_loadability": "unavailable",
                "test_status": "not_tested",
                "error_code": "private_symbols_unavailable",
            },
        },
        "client_approval": {
            "status": "unknown",
            "error_code": "client_approval_state_not_exposed",
        },
        "app_verifications": {
            "status": "unknown",
            "verified_count": None,
            "error_code": "no_persisted_app_results",
        },
    }


class ExportDiagnosticsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="macdiag-export-", dir="/private/tmp")
        self.directory = Path(self.temp.name)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_export(
        self,
        *,
        output: str = "export.json",
        report: object | None = None,
        raw: bytes | None = None,
        input_path: str | None = None,
        cwd: Path | None = None,
    ) -> subprocess.CompletedProcess[bytes]:
        command = [sys.executable, "-B", str(SCRIPT), "--output", output]
        if input_path is not None:
            command.extend(["--input", input_path])
            input_bytes = None
        else:
            input_bytes = raw if raw is not None else json.dumps(report).encode("utf-8")
        return subprocess.run(
            command,
            cwd=cwd or self.directory,
            input=input_bytes,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )

    def assert_failed_without_output(self, result: subprocess.CompletedProcess[bytes], output: Path) -> None:
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(output.exists())
        self.assertNotIn(b"SECRET", result.stderr)

    def test_valid_structured_content_exports_only_known_fields_and_mode(self) -> None:
        report = valid_report()
        report["private_name"] = "SECRET PERSON"
        result = self.run_export(report=report)

        self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))
        output = self.directory / "export.json"
        exported = json.loads(output.read_text(encoding="utf-8"))
        expected = valid_report()
        self.assertEqual(exported, expected)
        self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o600)
        self.assertNotIn(b"SECRET PERSON", output.read_bytes())

    def test_safari_poller_evidence_states_are_preserved_without_connection_claims(self) -> None:
        for index, evidence in enumerate(("peer_registered_unverified", "no_peer_registered")):
            with self.subTest(evidence=evidence):
                report = valid_report()
                report["browser_bridges"]["safari"]["in_memory_registration_evidence"] = evidence
                result = self.run_export(output=f"safari-{index}.json", report=report)
                self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))
                exported = json.loads((self.directory / f"safari-{index}.json").read_text(encoding="utf-8"))
                self.assertEqual(exported, report)
                self.assertEqual(exported["browser_bridges"]["safari"]["extension_connection_status"], "unknown")

    def test_verified_helper_version_is_exported_only_with_verified_identity(self) -> None:
        report = valid_report()
        report["installed_helper"] = {
            "status": "verified",
            "version": "0.115.1-beta",
            "matches_runtime": True,
            "error_code": "none",
        }
        result = self.run_export(report=report)

        self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))
        exported = json.loads((self.directory / "export.json").read_text(encoding="utf-8"))
        self.assertEqual(
            exported["installed_helper"],
            {"status": "verified", "version": "0.115.1", "matches_runtime": True, "error_code": "none"},
        )

    def test_helper_version_values_fail_closed_when_identity_is_unknown_or_malformed(self) -> None:
        cases: list[dict[str, object]] = []
        unknown_with_version = valid_report()
        unknown_with_version["installed_helper"]["version"] = "0.115.1"
        cases.append(unknown_with_version)
        verified_with_path = valid_report()
        verified_with_path["installed_helper"] = {
            "status": "verified",
            "version": "/Users/secret/Helper.app",
            "matches_runtime": False,
            "error_code": "none",
        }
        cases.append(verified_with_path)
        verified_with_bad_match = valid_report()
        verified_with_bad_match["installed_helper"] = {
            "status": "verified",
            "version": "1.2.3",
            "matches_runtime": 1,
            "error_code": "none",
        }
        cases.append(verified_with_bad_match)

        for index, report in enumerate(cases):
            with self.subTest(index=index):
                output = self.directory / f"invalid-helper-{index}.json"
                result = self.run_export(output=output.name, report=report)
                self.assert_failed_without_output(result, output)

    def test_version_suffixes_are_removed_and_unknown_is_preserved(self) -> None:
        cases = (
            ("1.2.3-beta", "1.2.3"),
            ("1.2.3+PRIVATEPERSON", "1.2.3"),
            ("unknown", "unknown"),
        )
        for index, (version, expected) in enumerate(cases):
            with self.subTest(version=version):
                report = valid_report()
                report["runtime"]["version"] = version
                output = self.directory / f"version-{index}.json"
                result = self.run_export(output=output.name, report=report)
                self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))
                output_bytes = output.read_bytes()
                self.assertEqual(json.loads(output_bytes)["runtime"]["version"], expected)
                self.assertNotIn(b"PRIVATEPERSON", output_bytes)

    def test_mcp_envelope_is_unwrapped_and_private_injections_are_removed(self) -> None:
        report = valid_report()
        report["runtime"]["path"] = "/Users/SECRET/home"
        report["permissions"]["process_id"] = 73192
        report["browser_bridges"]["chrome"]["url"] = "https://example.invalid/?token=SECRET"
        report["capture_methods"]["screen_capture_kit"]["image"] = "SECRET-IMAGE-DATA"
        envelope = {
            "content": [{"type": "image", "data": "SECRET-IMAGE-DATA"}],
            "structuredContent": report,
            "debug_path": "/Users/SECRET/home",
        }

        result = self.run_export(report=envelope)
        self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))
        output_bytes = (self.directory / "export.json").read_bytes()
        self.assertEqual(json.loads(output_bytes), valid_report())
        for marker in (b"SECRET", b"image", b"process_id", b"debug_path", b"url", b"path"):
            self.assertNotIn(marker, output_bytes)

    def test_extra_fields_are_stripped_at_every_level(self) -> None:
        report = valid_report()
        report["future_top_level"] = {"path": "/SECRET/path"}
        report["browser_bridges"]["chrome"]["future"] = "SECRET"
        report["app_verifications"]["pid"] = 987

        result = self.run_export(report=report)
        self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))
        self.assertEqual(json.loads((self.directory / "export.json").read_text()), valid_report())

    def test_probed_connections_are_exported(self) -> None:
        codes = ("none", "no_connected_peer", "probe_timed_out", "probe_pending", "bridge_busy",
                 "invalid_probe_response", "probe_unavailable")
        for code in codes:
            with self.subTest(code=code):
                report = valid_report()
                for browser in ("chrome", "firefox"):
                    report["browser_bridges"][browser]["error_code"] = code
                    report["browser_bridges"][browser]["extension_connection_status"] = (
                        "responding" if code == "none" else "unknown")
                result = self.run_export(output=f"probed-{code}.json", report=report)
                self.assertEqual(result.returncode, 0, result.stderr.decode("utf-8", "replace"))
                self.assertEqual(json.loads((self.directory / f"probed-{code}.json").read_text(encoding="utf-8")), report)

    def test_unknown_schema_and_enums_fail_closed(self) -> None:
        cases: list[dict[str, object]] = []
        for browser, status, code in (("chrome", "responding", "probe_timed_out"), ("firefox", "unknown", "none"),
                                      ("safari", "responding", "none"), ("safari", "unknown", "bridge_busy")):
            disagreeing = valid_report()
            disagreeing["browser_bridges"][browser].update(extension_connection_status=status, error_code=code)
            cases.append(disagreeing)
        unknown_version = valid_report()
        unknown_version["schema_version"] = 2
        cases.append(unknown_version)
        unknown_permission = valid_report()
        unknown_permission["permissions"]["accessibility"] = "maybe"
        cases.append(unknown_permission)
        unknown_bridge = valid_report()
        unknown_bridge["browser_bridges"]["chrome"]["in_memory_registration_evidence"] = "connected"
        cases.append(unknown_bridge)
        unknown_safari_evidence = valid_report()
        unknown_safari_evidence["browser_bridges"]["safari"]["in_memory_registration_evidence"] = "connected"
        cases.append(unknown_safari_evidence)
        connected_safari = valid_report()
        connected_safari["browser_bridges"]["safari"]["extension_connection_status"] = "connected"
        cases.append(connected_safari)
        unknown_error = valid_report()
        unknown_error["client_approval"]["error_code"] = "SECRET-ERROR"
        cases.append(unknown_error)

        for index, report in enumerate(cases):
            with self.subTest(index=index):
                output = self.directory / f"invalid-{index}.json"
                result = self.run_export(output=output.name, report=report)
                self.assert_failed_without_output(result, output)

    def test_unavailable_helper_and_app_verification_values_stay_unknown(self) -> None:
        cases: list[dict[str, object]] = []
        helper_version = valid_report()
        helper_version["installed_helper"]["version"] = "SECRET-VERSION"
        cases.append(helper_version)
        helper_match = valid_report()
        helper_match["installed_helper"]["matches_runtime"] = True
        cases.append(helper_match)
        app_count = valid_report()
        app_count["app_verifications"]["verified_count"] = 1
        cases.append(app_count)

        for index, report in enumerate(cases):
            with self.subTest(index=index):
                output = self.directory / f"inconsistent-{index}.json"
                result = self.run_export(output=output.name, report=report)
                self.assert_failed_without_output(result, output)

    def test_duplicate_json_keys_fail_closed(self) -> None:
        raw = b'{"schema_version":1,"schema_version":2}'
        output = self.directory / "duplicate.json"
        result = self.run_export(output=output.name, raw=raw)
        self.assert_failed_without_output(result, output)

    def test_oversized_stdin_and_file_are_rejected(self) -> None:
        huge = b" " * (MAX_INPUT_BYTES + 1)
        output = self.directory / "oversized-stdin.json"
        result = self.run_export(output=output.name, raw=huge)
        self.assert_failed_without_output(result, output)

        input_file = self.directory / "oversized-report.json"
        input_file.write_bytes(huge)
        output = self.directory / "oversized-file.json"
        result = self.run_export(output=output.name, input_path=input_file.name)
        self.assert_failed_without_output(result, output)

    def test_existing_output_and_output_symlink_are_never_replaced(self) -> None:
        existing = self.directory / "existing.json"
        existing.write_bytes(b"original")
        result = self.run_export(output=existing.name, report=valid_report())
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(existing.read_bytes(), b"original")

        target = self.directory / "target.json"
        target.write_bytes(b"symlink target")
        link = self.directory / "output-link.json"
        link.symlink_to("target.json")
        result = self.run_export(output=link.name, report=valid_report())
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(link.is_symlink())
        self.assertEqual(target.read_bytes(), b"symlink target")

    def test_write_fchmod_and_fsync_failures_leave_the_new_file(self) -> None:
        expected = (
            json.dumps(exporter.sanitize_report(valid_report()), ensure_ascii=True, separators=(",", ":"))
            + "\n"
        ).encode("ascii")
        failures = (("fchmod", b""), ("write", b""), ("fsync", expected))
        for operation, expected_content in failures:
            with self.subTest(operation=operation):
                output = self.directory / f"SECRET-{operation}.json"
                stderr = io.StringIO()
                payload = json.dumps(valid_report()).encode("utf-8")
                with (
                    mock.patch.object(exporter, "_read_stdin", return_value=payload),
                    mock.patch.object(
                        exporter.os, operation, side_effect=OSError("simulated private failure")
                    ),
                    contextlib.redirect_stderr(stderr),
                ):
                    result = exporter.main(["--output", str(output)])

                self.assertEqual(result, 2)
                self.assertNotIn(str(output), stderr.getvalue())
                self.assertNotIn("simulated private failure", stderr.getvalue())
                self.assertTrue(output.exists())
                self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o600)
                self.assertEqual(output.read_bytes(), expected_content)

    def test_fsync_failure_does_not_delete_a_rename_replacement_race(self) -> None:
        output = self.directory / "race-output.json"
        moved_original = self.directory / "race-original.json"
        replacement_bytes = b"replacement belongs to another writer"
        original_stat = os.stat
        observed_before_replacement: list[os.stat_result] = []
        cleanup_stat_calls: list[str] = []

        def make_replacement() -> None:
            descriptor = os.open(
                output,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                0o600,
            )
            try:
                os.write(descriptor, replacement_bytes)
            finally:
                os.close(descriptor)

        def replace_then_fail(_descriptor: int) -> None:
            # Capture the original directory entry, then simulate a concurrent rename
            # and replacement before failure cleanup can act on the old path name.
            observed_before_replacement.append(original_stat(output))
            os.replace(output, moved_original)
            make_replacement()
            raise OSError("simulated fsync failure")

        def stale_stat(path: str, *args: object, **kwargs: object) -> os.stat_result:
            if path == output.name and kwargs.get("dir_fd") is not None:
                cleanup_stat_calls.append(path)
                # Return the identity captured before the rename. A stat-then-unlink
                # cleanup would now compare this stale inode and delete the replacement.
                return observed_before_replacement[0]
            return original_stat(path, *args, **kwargs)

        stderr = io.StringIO()
        payload = json.dumps(valid_report()).encode("utf-8")
        with (
            mock.patch.object(exporter, "_read_stdin", return_value=payload),
            mock.patch.object(exporter.os, "stat", side_effect=stale_stat),
            mock.patch.object(exporter.os, "fsync", side_effect=replace_then_fail),
            contextlib.redirect_stderr(stderr),
        ):
            result = exporter.main(["--output", str(output)])

        self.assertEqual(result, 2)
        self.assertNotIn(str(output), stderr.getvalue())
        self.assertEqual(len(observed_before_replacement), 1)
        self.assertEqual(cleanup_stat_calls, [])
        self.assertEqual(moved_original.read_bytes(), (
            json.dumps(exporter.sanitize_report(valid_report()), ensure_ascii=True, separators=(",", ":"))
            + "\n"
        ).encode("ascii"))
        self.assertEqual(output.read_bytes(), replacement_bytes)
        self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o600)

    def test_relative_symlink_components_are_rejected_for_input_and_output(self) -> None:
        real = self.directory / "real"
        real.mkdir()
        (real / "report.json").write_text(json.dumps(valid_report()), encoding="utf-8")
        (self.directory / "input-link").symlink_to("real", target_is_directory=True)
        output = self.directory / "from-linked-input.json"
        result = self.run_export(
            input_path="input-link/report.json", output=output.name, cwd=self.directory
        )
        self.assert_failed_without_output(result, output)

        (self.directory / "output-link").symlink_to("real", target_is_directory=True)
        result = self.run_export(report=valid_report(), output="output-link/new.json")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((real / "new.json").exists())

    def test_input_symlink_and_directory_are_rejected(self) -> None:
        actual = self.directory / "actual.json"
        actual.write_text(json.dumps(valid_report()), encoding="utf-8")
        link = self.directory / "relative-report.json"
        link.symlink_to("actual.json")
        result = self.run_export(input_path=link.name)
        self.assert_failed_without_output(result, self.directory / "export.json")

        result = self.run_export(input_path=str(self.directory))
        self.assert_failed_without_output(result, self.directory / "export.json")

    def test_parent_traversal_is_rejected_and_errors_do_not_echo_paths(self) -> None:
        result = self.run_export(
            report=valid_report(), output="../SECRET/out.json", cwd=self.directory
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(b"SECRET", result.stderr)
        self.assertFalse((self.directory.parent / "SECRET" / "out.json").exists())

    def test_directory_cannot_be_used_as_output_file(self) -> None:
        result = self.run_export(output=str(self.directory), report=valid_report())
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
