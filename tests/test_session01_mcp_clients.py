"""Synthetic two-client stdio integration for SESSION-01 coordination primitives.

This launches two production MacControlMCPSession clients against the local Swift fixture.
The fixture uses production scheduler, generation, session-token, AX-ref, and prompt-store code,
but it is not the MacControl MCP handler and never talks to a desktop application.
"""

from __future__ import annotations

import concurrent.futures
import json
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path
from typing import Any, Mapping
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT_ROOT))

from clients.maccontrol_mcp_session import (  # noqa: E402
    MCPStdioProtocolError,
    MacControlMCPSession,
)


WAIT_SECONDS = 8.0
CALL_SECONDS = 20.0


class FixtureClient:
    def __init__(self, binary: Path, client_id: str, client_name: str, scope: str,
                 generation_dir: Path, prompt_dir: Path, marker_dir: Path, release_dir: Path):
        argv = [
            str(binary), "--serve", client_id, scope, str(generation_dir), str(prompt_dir),
            str(marker_dir), str(release_dir),
        ]
        original_exchange = MacControlMCPSession._exchange

        def named_initialize(session: MacControlMCPSession, method: str,
                             params: Mapping[str, Any], timeout: float) -> dict[str, Any]:
            if method == "initialize":
                params = dict(params)
                params["clientInfo"] = {"name": client_name, "version": "1.0.0"}
            return original_exchange(session, method, params, timeout)

        with mock.patch.object(MacControlMCPSession, "_exchange", named_initialize):
            self.session = MacControlMCPSession(
                argv, startup_timeout=WAIT_SECONDS, operation_timeout=CALL_SECONDS, close_timeout=3.0
            )
        process = self.session._process
        if process is None or process.args != argv:
            self.session.close()
            raise AssertionError("MacControlMCPSession did not retain its exact fixture child.")
        self.process = process

    def call(self, name: str, arguments: Mapping[str, Any]) -> dict[str, Any]:
        response = self.session(name, arguments, timeout=CALL_SECONDS)
        structured = response.get("structuredContent")
        if response.get("isError") is True or not isinstance(structured, dict):
            raise AssertionError(f"Fixture tool {name} did not return structuredContent.")
        return structured

    def close(self) -> None:
        self.session.close()
        if self.process.poll() != 0:
            raise AssertionError(f"Synthetic MCP child exited unexpectedly: {self.process.returncode}.")


def _marker(directory: Path, operation: str, stage: str) -> Path:
    return directory / f"{operation}-{stage}"


def _wait_for_marker(directory: Path, operation: str, stage: str,
                     timeout: float = WAIT_SECONDS) -> None:
    path = _marker(directory, operation, stage)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if path.is_file():
            return
        time.sleep(0.005)
    raise AssertionError(f"Timed out waiting for fixture barrier {path.name}.")


def _wait_for_block_or_enter(directory: Path, operation: str) -> str:
    deadline = time.monotonic() + WAIT_SECONDS
    while time.monotonic() < deadline:
        if _marker(directory, operation, "blocked").is_file():
            return "blocked"
        if _marker(directory, operation, "entered").is_file():
            return "entered"
        time.sleep(0.005)
    raise AssertionError(f"Timed out waiting for fixture operation {operation} to block or enter.")


def _release(directory: Path, operation: str) -> None:
    (directory / operation).touch()


def _assert_invalid_scope_rejected(binary: Path) -> None:
    invalid_scope = "session01-../.."
    cleanup = subprocess.run(
        [str(binary), "--cleanup-locks", invalid_scope],
        capture_output=True, timeout=3,
    )
    serve = subprocess.run(
        [str(binary), "--serve", "a", invalid_scope, "/unused/generation", "/unused/prompt",
         "/unused/markers", "/unused/release"],
        capture_output=True, timeout=3,
    )
    if cleanup.returncode != 2 or serve.returncode != 2:
        raise AssertionError("Fixture accepted a malformed scope before shared-lock path access.")


def _prompt_records(prompt_base: Path) -> list[dict[str, Any]]:
    store = prompt_base / "tw.com.eaman.MacControl.curtain" / "operation-prompts"
    if not store.exists():
        return []
    records = []
    for path in sorted(store.glob("prompt-*.json")):
        if path.is_symlink():
            raise AssertionError("Fixture prompt store unexpectedly contains a symlink.")
        if path.stat().st_mode & 0o777 != 0o600:
            raise AssertionError("Fixture prompt record is not owner-only.")
        record = json.loads(path.read_text(encoding="utf-8"))
        if abs(time.time() - record["updatedAt"]) <= 60:
            records.append(record)
    return records


def _assert_prompt_attribution(records: list[dict[str, Any]]) -> None:
    by_name = {record["context"]["clientName"]: record for record in records}
    expected = {"Synthetic client A", "Synthetic client B"}
    if set(by_name) != expected:
        raise AssertionError(f"Overlapping prompt records had unexpected client attribution: {set(by_name)}")
    first, second = (by_name[name] for name in sorted(expected))
    if first["processID"] == second["processID"] or first["slot"] == second["slot"]:
        raise AssertionError("Concurrent helper prompt records did not retain isolated process IDs and slots.")
    if {first["windowID"], second["windowID"]} != {9101, 9102}:
        raise AssertionError("Concurrent helper prompt records lost their synthetic window attribution.")
    for record in records:
        if record["context"]["targetApp"] not in {"Synthetic target A", "Synthetic target B"}:
            raise AssertionError("Prompt record did not retain its synthetic target app attribution.")
        if record["context"]["location"] != "background":
            raise AssertionError("Prompt record did not retain its coarse background location.")


def run_fixture(binary: Path) -> None:
    if not binary.is_file():
        raise SystemExit(f"Synthetic MCP fixture binary is missing: {binary}")
    _assert_invalid_scope_rejected(binary)
    scope = "session01-" + uuid.uuid4().hex
    clients: list[FixtureClient] = []
    executor = concurrent.futures.ThreadPoolExecutor(max_workers=4)
    active_operations = [
        "independent-a", "independent-b", "serial-a", "serial-b", "global-target-held",
        "global-exclusive", "global-held", "target-after-global",
    ]
    try:
        with tempfile.TemporaryDirectory(prefix="session01-mcp-") as temporary:
            root = Path(temporary)
            generation = root / "generation"
            prompt = root / "prompt-runtime"
            marker = root / "markers"
            release = root / "release"
            for directory in (generation, prompt, marker, release):
                directory.mkdir(mode=0o700)
            client_a = FixtureClient(binary, "a", "Synthetic client A", scope,
                                     generation, prompt, marker, release)
            clients.append(client_a)
            client_b = FixtureClient(binary, "b", "Synthetic client B", scope,
                                     generation, prompt, marker, release)
            clients.append(client_b)

            # Different synthetic process identities hold leases at the same time.
            independent_a = executor.submit(client_a.call, "hold_target",
                                            {"operation": "independent-a", "target": "a", "window_id": 9101})
            independent_b = executor.submit(client_b.call, "hold_target",
                                            {"operation": "independent-b", "target": "b", "window_id": 9102})
            _wait_for_marker(marker, "independent-a", "entered")
            _wait_for_marker(marker, "independent-b", "entered")
            _assert_prompt_attribution(_prompt_records(prompt))
            _release(release, "independent-a")
            if independent_a.result(timeout=CALL_SECONDS).get("entered") is not True:
                raise AssertionError("Client A did not complete its independent synthetic target operation.")
            records_after_a = _prompt_records(prompt)
            if len(records_after_a) != 1 or records_after_a[0]["context"]["clientName"] != "Synthetic client B":
                raise AssertionError("Normal return did not retire only client A's call-scoped prompt record.")
            _release(release, "independent-b")
            if independent_b.result(timeout=CALL_SECONDS).get("entered") is not True:
                raise AssertionError("Client B did not complete its independent synthetic target operation.")
            if _prompt_records(prompt):
                raise AssertionError("Normal return did not retire both call-scoped prompt records.")

            # Different window IDs for the same synthetic process share the production target lock.
            serial_a = executor.submit(client_a.call, "hold_target",
                                       {"operation": "serial-a", "target": "a", "window_id": 9101})
            _wait_for_marker(marker, "serial-a", "entered")
            serial_b = executor.submit(client_b.call, "hold_target",
                                       {"operation": "serial-b", "target": "a", "window_id": 9102})
            if _wait_for_block_or_enter(marker, "serial-b") != "blocked":
                raise AssertionError("Same-process operations on different windows entered concurrently.")
            if _marker(marker, "serial-b", "entered").exists():
                raise AssertionError("Same-process target lock entered before the first window released.")
            _release(release, "serial-a")
            serial_a.result(timeout=CALL_SECONDS)
            _release(release, "serial-b-retry")
            _wait_for_marker(marker, "serial-b", "entered")
            _release(release, "serial-b")
            serial_b.result(timeout=CALL_SECONDS)

            # Global-exclusive operations serialize both against an existing target lease and ahead of a new one.
            held_target = executor.submit(client_a.call, "hold_target",
                                          {"operation": "global-target-held", "target": "a", "window_id": 9101})
            _wait_for_marker(marker, "global-target-held", "entered")
            exclusive = executor.submit(client_b.call, "hold_global", {"operation": "global-exclusive"})
            if _wait_for_block_or_enter(marker, "global-exclusive") != "blocked":
                raise AssertionError("Global-exclusive operation did not wait for the target lease.")
            _release(release, "global-target-held")
            held_target.result(timeout=CALL_SECONDS)
            _release(release, "global-exclusive-retry")
            _wait_for_marker(marker, "global-exclusive", "entered")

            target_after_global = executor.submit(client_a.call, "hold_target",
                                                  {"operation": "target-after-global", "target": "b", "window_id": 9101})
            if _wait_for_block_or_enter(marker, "target-after-global") != "blocked":
                raise AssertionError("Target lease did not wait for the global-exclusive operation.")
            _release(release, "global-exclusive")
            exclusive.result(timeout=CALL_SECONDS)
            _release(release, "target-after-global-retry")
            _wait_for_marker(marker, "target-after-global", "entered")
            _release(release, "target-after-global")
            target_after_global.result(timeout=CALL_SECONDS)

            # Each helper owns its own screenshot registry and AX ref registry; both bind to shared target generations.
            observation_a = client_a.call("observe", {"target": "a", "screenshot_id": "synthetic-shot-a"})
            observation_b = client_b.call("observe", {"target": "a", "screenshot_id": "synthetic-shot-b"})
            if client_a.call("check_token", {"target": "a", "screenshot_id": "synthetic-shot-a"}).get("accepted") is not True:
                raise AssertionError("Client A rejected its own live screenshot token.")
            if client_b.call("check_token", {"target": "a", "screenshot_id": "synthetic-shot-b"}).get("accepted") is not True:
                raise AssertionError("Client B rejected its own live screenshot token.")
            if client_a.call("check_ref", {"target": "a", "ref": observation_a["ref"]}).get("accepted") is not True:
                raise AssertionError("Client A rejected its own live AX ref.")
            if client_b.call("check_ref", {"target": "a", "ref": observation_b["ref"]}).get("accepted") is not True:
                raise AssertionError("Client B rejected its own live AX ref.")
            if client_a.call("check_token", {"target": "a", "screenshot_id": "synthetic-shot-b"}).get("accepted") is not False:
                raise AssertionError("Client A accepted client B's screenshot token.")
            if client_b.call("check_token", {"target": "a", "screenshot_id": "synthetic-shot-a"}).get("accepted") is not False:
                raise AssertionError("Client B accepted client A's screenshot token.")
            if client_a.call("check_ref", {"target": "a", "ref": observation_b["ref"]}).get("accepted") is not False:
                raise AssertionError("Client A accepted client B's AX ref.")
            if client_b.call("check_ref", {"target": "a", "ref": observation_a["ref"]}).get("accepted") is not False:
                raise AssertionError("Client B accepted client A's AX ref.")
            client_b.call("bump_target", {"target": "a"})
            if client_a.call("check_token", {"target": "a", "screenshot_id": "synthetic-shot-a"}).get("accepted") is not False:
                raise AssertionError("Client A retained a screenshot token after shared target generation changed.")
            if client_a.call("check_ref", {"target": "a", "ref": observation_a["ref"]}).get("accepted") is not False:
                raise AssertionError("Client A retained an AX ref after shared target generation changed.")
            if client_b.call("check_token", {"target": "a", "screenshot_id": "synthetic-shot-b"}).get("accepted") is not False:
                raise AssertionError("Client B retained a screenshot token after shared target generation changed.")
            if client_b.call("check_ref", {"target": "a", "ref": observation_b["ref"]}).get("accepted") is not False:
                raise AssertionError("Client B retained an AX ref after shared target generation changed.")

            # A fixture call that fails after reservation must still retire its own call-scoped record.
            try:
                client_b.call("hold_target", {"operation": "failure-cleanup", "target": "not-synthetic"})
            except MCPStdioProtocolError:
                pass
            else:
                raise AssertionError("Invalid synthetic target unexpectedly completed.")
            if _prompt_records(prompt):
                raise AssertionError("Tool failure left a call-scoped prompt record behind.")

    finally:
        try:
            # Release exact barriers before closing sessions so every synthetic helper can exit cleanly.
            if "release" in locals() and release.is_dir():
                for operation in active_operations:
                    _release(release, operation)
                    _release(release, operation + "-retry")
        finally:
            try:
                executor.shutdown(wait=True, cancel_futures=False)
            finally:
                try:
                    first_close_error: BaseException | None = None
                    for client in reversed(clients):
                        try:
                            client.close()
                        except BaseException as error:
                            if first_close_error is None:
                                first_close_error = error
                    if first_close_error is not None:
                        raise first_close_error
                finally:
                    subprocess.run([str(binary), "--cleanup-locks", scope], check=True, timeout=3)
    print("PASS: two production MacControlMCPSession clients exercised synthetic scheduler, token/ref, generation, and call-scoped prompt-store boundaries.")


def main() -> int:
    if len(sys.argv) != 2:
        raise SystemExit("Usage: test_session01_mcp_clients.py /path/to/session01-synthetic-mcp-server")
    run_fixture(Path(sys.argv[1]).resolve())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
