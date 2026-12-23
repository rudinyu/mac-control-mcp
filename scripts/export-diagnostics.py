#!/usr/bin/env python3
"""Safely export a redacted mac_diagnostics structuredContent JSON object."""

from __future__ import annotations

import argparse
import json
import os
import re
import stat
import sys
from typing import Any


MAX_INPUT_BYTES = 256 * 1024
MAX_OUTPUT_BYTES = 16 * 1024
VERSION_RE = re.compile(r"^([0-9]+(?:\.[0-9]+){0,3})(?:[-+][A-Za-z0-9.]+)?$")


class ExportError(Exception):
    """An intentionally nonspecific error that never includes user data or paths."""


class QuietArgumentParser(argparse.ArgumentParser):
    def error(self, message: str) -> None:
        del message
        raise ExportError("Invalid command line.")


def _safe_flags(*names: str) -> int:
    value = 0
    for name in names:
        value |= getattr(os, name)
    return value


def _close_quietly(file_descriptor: int) -> None:
    try:
        os.close(file_descriptor)
    except OSError:
        pass


DIR_FLAGS = _safe_flags("O_RDONLY", "O_DIRECTORY", "O_NOFOLLOW", "O_CLOEXEC")
READ_FLAGS = _safe_flags("O_RDONLY", "O_NOFOLLOW", "O_CLOEXEC", "O_NONBLOCK")
CREATE_FLAGS = _safe_flags("O_WRONLY", "O_CREAT", "O_EXCL", "O_NOFOLLOW", "O_CLOEXEC")


def _open_parent(path: str) -> tuple[int, str]:
    """Open a path's parent without following symlink components or `..`."""
    if not path or "\0" in path:
        raise ExportError("Invalid path.")

    absolute = path.startswith(os.sep)
    components = path.split(os.sep)
    if any(component == ".." for component in components):
        raise ExportError("Parent-directory path components are not allowed.")
    components = [component for component in components if component not in ("", ".")]
    if not components:
        raise ExportError("A file path is required.")

    current_fd = os.open(os.sep if absolute else ".", DIR_FLAGS)
    try:
        for component in components[:-1]:
            next_fd = os.open(component, DIR_FLAGS, dir_fd=current_fd)
            _close_quietly(current_fd)
            current_fd = next_fd
        return current_fd, components[-1]
    except OSError as exc:
        _close_quietly(current_fd)
        raise ExportError("Could not safely open the requested directory.") from exc
    except BaseException:
        _close_quietly(current_fd)
        raise


def _read_bounded_file(path: str) -> bytes:
    parent_fd = -1
    file_fd = -1
    try:
        parent_fd, name = _open_parent(path)
        file_fd = os.open(name, READ_FLAGS, dir_fd=parent_fd)
        metadata = os.fstat(file_fd)
        if not stat.S_ISREG(metadata.st_mode):
            raise ExportError("Input must be a regular file.")
        if metadata.st_size > MAX_INPUT_BYTES:
            raise ExportError("Input exceeds the size limit.")

        chunks: list[bytes] = []
        total = 0
        while total <= MAX_INPUT_BYTES:
            chunk = os.read(file_fd, min(64 * 1024, MAX_INPUT_BYTES + 1 - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total > MAX_INPUT_BYTES:
            raise ExportError("Input exceeds the size limit.")
        return b"".join(chunks)
    except ExportError:
        raise
    except OSError as exc:
        raise ExportError("Could not safely read the input file.") from exc
    finally:
        if file_fd >= 0:
            _close_quietly(file_fd)
        if parent_fd >= 0:
            _close_quietly(parent_fd)


def _read_stdin() -> bytes:
    if sys.stdin.isatty():
        raise ExportError("Provide a JSON report on stdin or with --input.")
    try:
        data = sys.stdin.buffer.read(MAX_INPUT_BYTES + 1)
    except OSError as exc:
        raise ExportError("Could not read the input stream.") from exc
    if len(data) > MAX_INPUT_BYTES:
        raise ExportError("Input exceeds the size limit.")
    return data


def _reject_constant(_value: str) -> None:
    raise ValueError("Non-standard JSON constant.")


def _unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate JSON key.")
        result[key] = value
    return result


def _decode_json(raw: bytes) -> Any:
    try:
        return json.loads(
            raw.decode("utf-8"),
            object_pairs_hook=_unique_object,
            parse_constant=_reject_constant,
        )
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError, ValueError) as exc:
        raise ExportError("Input is not valid UTF-8 JSON.") from exc


def _object(value: Any) -> dict[str, Any]:
    if type(value) is not dict:
        raise ExportError("The report does not match the supported schema.")
    return value


def _required(source: dict[str, Any], key: str) -> Any:
    if key not in source:
        raise ExportError("The report does not match the supported schema.")
    return source[key]


def _enum(value: Any, allowed: frozenset[str]) -> str:
    if type(value) is not str or value not in allowed:
        raise ExportError("The report contains an unsupported value.")
    return value


def _version(value: Any) -> str:
    if type(value) is not str:
        raise ExportError("The report contains an unsupported value.")
    if value == "unknown":
        return value
    if len(value) > 40:
        raise ExportError("The report contains an unsupported value.")
    match = VERSION_RE.fullmatch(value)
    if match is None:
        raise ExportError("The report contains an unsupported value.")
    return match.group(1)


# The values of BrowserBridgeLivenessEvidence. Only an answered probe has the status "responding".
PROBE_ERROR_CODES = frozenset({
    "extension_connection_not_probed", "none", "no_connected_peer", "probe_timed_out",
    "probe_pending", "bridge_busy", "invalid_probe_response", "probe_unavailable",
})


def _sanitize_bridge(value: Any, *, can_be_probed: bool) -> dict[str, str]:
    source = _object(value)
    error_code = _enum(
        _required(source, "error_code"),
        PROBE_ERROR_CODES if can_be_probed else frozenset({"extension_connection_not_probed"}),
    )
    connection_status = "responding" if error_code == "none" else "unknown"
    evidence_values = frozenset({"unknown", "no_peer_registered", "peer_registered_unverified"})
    return {
        "server_component_status": _enum(
            _required(source, "server_component_status"), frozenset({"included"})
        ),
        "extension_connection_status": _enum(
            _required(source, "extension_connection_status"), frozenset({connection_status})
        ),
        "in_memory_registration_evidence": _enum(
            _required(source, "in_memory_registration_evidence"), evidence_values
        ),
        "error_code": error_code,
    }


def _sanitize_capture(value: Any, *, method: str) -> dict[str, Any]:
    source = _object(value)
    loadability = _enum(
        _required(source, "runtime_loadability"), frozenset({"available", "unavailable"})
    )
    error_code = _required(source, "error_code")
    unavailable_code = (
        "framework_not_loadable" if method == "screen_capture_kit" else "private_symbols_unavailable"
    )
    expected_error = None if loadability == "available" else unavailable_code
    if error_code != expected_error:
        raise ExportError("The report contains an unsupported value.")
    return {
        "component_status": _enum(
            _required(source, "component_status"), frozenset({"included"})
        ),
        "runtime_loadability": loadability,
        "test_status": _enum(_required(source, "test_status"), frozenset({"not_tested"})),
        "error_code": expected_error,
    }


def sanitize_report(value: Any) -> dict[str, Any]:
    """Rebuild only fields and values currently produced by mac_diagnostics."""
    report = _object(value)
    if "schema_version" not in report and "structuredContent" in report:
        report = _object(report["structuredContent"])

    if type(_required(report, "schema_version")) is not int or report["schema_version"] != 1:
        raise ExportError("The report uses an unsupported schema version.")

    runtime = _object(_required(report, "runtime"))
    installed = _object(_required(report, "installed_helper"))
    permissions = _object(_required(report, "permissions"))
    bridges = _object(_required(report, "browser_bridges"))
    captures = _object(_required(report, "capture_methods"))
    approval = _object(_required(report, "client_approval"))
    verifications = _object(_required(report, "app_verifications"))

    helper_status = _enum(_required(installed, "status"), frozenset({"unknown", "verified"}))
    helper_version_value = _required(installed, "version")
    helper_matches_value = _required(installed, "matches_runtime")
    helper_error = _enum(
        _required(installed, "error_code"),
        frozenset({
            "none",
            "installed_helper_identity_not_verified",
            "installed_helper_version_invalid",
        }),
    )
    if helper_status == "verified":
        helper_version = _version(helper_version_value)
        if helper_version == "unknown" or helper_error != "none":
            raise ExportError("The report contains an unsupported value.")
        if helper_matches_value is not None and type(helper_matches_value) is not bool:
            raise ExportError("The report contains an unsupported value.")
        helper_matches_runtime = helper_matches_value
    else:
        if helper_version_value is not None or helper_matches_value is not None:
            raise ExportError("The report contains an unsupported value.")
        if helper_error == "none":
            raise ExportError("The report contains an unsupported value.")
        helper_version = None
        helper_matches_runtime = None
    approval_status = _enum(_required(approval, "status"), frozenset({"unknown"}))
    approval_error = _enum(
        _required(approval, "error_code"), frozenset({"client_approval_state_not_exposed"})
    )
    verification_status = _enum(
        _required(verifications, "status"), frozenset({"unknown"})
    )
    verified_count = _required(verifications, "verified_count")
    if verified_count is not None:
        raise ExportError("The report contains an unsupported value.")
    verification_error = _enum(
        _required(verifications, "error_code"), frozenset({"no_persisted_app_results"})
    )

    return {
        "schema_version": 1,
        "runtime": {"version": _version(_required(runtime, "version"))},
        "installed_helper": {
            "status": helper_status,
            "version": helper_version,
            "matches_runtime": helper_matches_runtime,
            "error_code": helper_error,
        },
        "permissions": {
            "accessibility": _enum(
                _required(permissions, "accessibility"), frozenset({"granted", "not_granted"})
            ),
            "screen_recording": _enum(
                _required(permissions, "screen_recording"), frozenset({"granted", "not_granted"})
            ),
        },
        "browser_bridges": {
            "chrome": _sanitize_bridge(_required(bridges, "chrome"), can_be_probed=True),
            "firefox": _sanitize_bridge(_required(bridges, "firefox"), can_be_probed=True),
            "safari": _sanitize_bridge(_required(bridges, "safari"), can_be_probed=False),
        },
        "capture_methods": {
            "screen_capture_kit": _sanitize_capture(
                _required(captures, "screen_capture_kit"), method="screen_capture_kit"
            ),
            "skylight_window": _sanitize_capture(
                _required(captures, "skylight_window"), method="skylight_window"
            ),
        },
        "client_approval": {"status": approval_status, "error_code": approval_error},
        "app_verifications": {
            "status": verification_status,
            "verified_count": None,
            "error_code": verification_error,
        },
    }


def _write_new_file(path: str, data: bytes) -> None:
    parent_fd = -1
    file_fd = -1
    name: str | None = None
    try:
        parent_fd, name = _open_parent(path)
        file_fd = os.open(name, CREATE_FLAGS, 0o600, dir_fd=parent_fd)
        metadata = os.fstat(file_fd)
        if not stat.S_ISREG(metadata.st_mode):
            raise ExportError("Could not create the output file safely.")
        os.fchmod(file_fd, 0o600)

        remaining = memoryview(data)
        while remaining:
            written = os.write(file_fd, remaining)
            if written <= 0:
                raise ExportError("Could not finish writing the output file.")
            remaining = remaining[written:]
        os.fsync(file_fd)
    except ExportError:
        raise
    except OSError as exc:
        raise ExportError("Could not safely create the output file.") from exc
    finally:
        if file_fd >= 0:
            _close_quietly(file_fd)
        if parent_fd >= 0:
            _close_quietly(parent_fd)


def main(argv: list[str] | None = None) -> int:
    parser = QuietArgumentParser(
        description="Export a privacy-filtered mac_diagnostics structuredContent JSON report."
    )
    parser.add_argument("--input", metavar="FILE", help="Read a report file; default is stdin.")
    parser.add_argument("--output", required=True, metavar="FILE", help="Create a new 0600 output file.")

    try:
        arguments = parser.parse_args(argv)
        raw = (
            _read_bounded_file(arguments.input)
            if arguments.input and arguments.input != "-"
            else _read_stdin()
        )
        clean = sanitize_report(_decode_json(raw))
        encoded = (json.dumps(clean, ensure_ascii=True, separators=(",", ":")) + "\n").encode("ascii")
        if len(encoded) > MAX_OUTPUT_BYTES:
            raise ExportError("The sanitized report exceeds the output size limit.")
        _write_new_file(arguments.output, encoded)
    except ExportError as exc:
        print(f"Export failed: {exc}", file=sys.stderr)
        return 2
    print("Sanitized diagnostics report exported.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
