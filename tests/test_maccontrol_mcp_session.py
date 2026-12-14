"""Offline contract tests for the local JSON-RPC stdio session manager."""

from __future__ import annotations

import asyncio
import base64
import math
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_mcp_session import (
    MAX_FRAME_BYTES,
    AsyncMacControlMCPSession,
    MCPStdioBusyError,
    MCPStdioClosedError,
    MCPStdioProtocolError,
    MCPStdioStartupError,
    MCPStdioTimeoutError,
    MCPStdioTransportError,
    MacControlMCPSession,
)


FAKE_SERVER = Path(__file__).with_name("fixtures") / "fake_mcp_stdio_server.py"


def _argv(mode: str = "normal", marker: str | None = None) -> list[str]:
    command = [sys.executable, str(FAKE_SERVER), "--mode", mode]
    if marker is not None:
        command.extend(("--marker", marker))
    return command


def _events(marker: str) -> list[str]:
    path = Path(marker)
    return path.read_text(encoding="utf-8").splitlines() if path.exists() else []


def _wait_for_event(marker: str, event: str, timeout: float = 1.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if event in _events(marker):
            return
        time.sleep(0.005)
    raise AssertionError("The synthetic server did not reach the expected local test state.")


async def _wait_for_event_async(marker: str, event: str, timeout: float = 1.0) -> None:
    deadline = asyncio.get_running_loop().time() + timeout
    while asyncio.get_running_loop().time() < deadline:
        if event in _events(marker):
            return
        await asyncio.sleep(0.005)
    raise AssertionError("The synthetic server did not reach the expected local test state.")


class SyncMCPSessionTests(unittest.TestCase):
    def test_initialize_handshake_sequential_tools_mapping_and_context_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            session = MacControlMCPSession(_argv(marker=marker), startup_timeout=1.0)
            self.assertTrue(session.ready)
            process = session._process
            with session as transport:
                first = transport("echo", {"sequence": 1})
                second = transport("echo", {"sequence": 2})
            self.assertFalse(session.ready)
            self.assertTrue(first["initialized"] if "initialized" in first else first["structuredContent"]["initialized"])
            self.assertFalse(first["isError"])
            self.assertEqual(first["structuredContent"]["sequence"], 1)
            self.assertEqual(first["structuredContent"]["arguments"], {"sequence": 1})
            self.assertEqual(second["structuredContent"]["sequence"], 2)
            self.assertEqual(_events(marker), ["call", "call", "eof"])
            self.assertIsNotNone(process)
            self.assertIsNotNone(process.poll())

    def test_tool_error_mapping_and_stderr_is_drained_to_devnull(self) -> None:
        with MacControlMCPSession(_argv("tool_error"), startup_timeout=1.0) as session:
            result = session("unknown", {})
        self.assertTrue(result["isError"])
        self.assertEqual(result["content"][0]["text"], "synthetic error")

        with MacControlMCPSession(_argv("stderr_flood"), startup_timeout=1.0) as session:
            self.assertFalse(session("echo", {})["isError"])

    def test_oversized_response_is_protocol_error_and_poisons_session(self) -> None:
        with MacControlMCPSession(_argv("oversized"), startup_timeout=1.0, max_frame_bytes=1024) as session:
            with self.assertRaises(MCPStdioProtocolError):
                session("echo", {"synthetic": "payload sentinel"})
            self.assertTrue(session.poisoned)
            with self.assertRaises(MCPStdioClosedError):
                session("echo", {})

    def test_malformed_non_object_bad_correlation_and_bad_is_error_fail_closed(self) -> None:
        for mode in ("malformed_json", "non_object", "wrong_call_id", "bad_is_error"):
            with self.subTest(mode=mode):
                session = MacControlMCPSession(_argv(mode), startup_timeout=1.0, max_frame_bytes=1024)
                try:
                    with self.assertRaises(MCPStdioProtocolError) as caught:
                        session("echo", {"prompt-secret-sentinel": "synthetic"})
                    self.assertTrue(session.poisoned)
                    self.assertNotIn("prompt-secret-sentinel", str(caught.exception))
                    self.assertNotIn(str(FAKE_SERVER), str(caught.exception))
                    with self.assertRaises(MCPStdioClosedError):
                        session("echo", {})
                finally:
                    session.close()

    def test_operation_timeout_cancels_once_poisons_and_closes_by_eof(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            session = MacControlMCPSession(_argv("timeout", marker), startup_timeout=1.0, close_timeout=1.0)
            try:
                with self.assertRaises(MCPStdioTimeoutError):
                    session("echo", {"private-sentinel": "synthetic"}, timeout=0.05)
                self.assertTrue(session.poisoned)
                with self.assertRaises(MCPStdioClosedError):
                    session("echo", {})
            finally:
                session.close()
            events = _events(marker)
            self.assertEqual(events.count("call"), 1)
            self.assertEqual(events.count("cancelled"), 1)
            self.assertEqual(events.count("eof"), 1)

    def test_early_exit_and_startup_failures_are_sanitized(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            with self.assertRaises((MCPStdioTransportError, MCPStdioTimeoutError)) as caught:
                MacControlMCPSession(_argv("early_init_exit", marker), startup_timeout=0.5)
            self.assertNotIn(str(FAKE_SERVER), str(caught.exception))
            self.assertIn("early_init_exit", _events(marker))

            with self.assertRaises(MCPStdioTimeoutError):
                MacControlMCPSession(_argv("startup_timeout", marker), startup_timeout=0.05, close_timeout=1.0)

            with self.assertRaises(MCPStdioProtocolError):
                MacControlMCPSession(_argv("wrong_init_id"), startup_timeout=1.0)
            with self.assertRaises(MCPStdioProtocolError):
                MacControlMCPSession(_argv("bad_init_version"), startup_timeout=1.0)

    def test_operation_early_exit_and_single_inflight_request(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            session = MacControlMCPSession(_argv("timeout", marker), startup_timeout=1.0)
            outcome: list[BaseException | MappingResult] = []

            def call_once() -> None:
                try:
                    outcome.append(session("first", {}, timeout=1.0))
                except BaseException as error:
                    outcome.append(error)

            worker = threading.Thread(target=call_once)
            worker.start()
            _wait_for_event(marker, "call")
            with self.assertRaises(MCPStdioBusyError):
                session("second", {})
            worker.join(timeout=2)
            self.assertFalse(worker.is_alive())
            self.assertEqual(len(outcome), 1)
            self.assertIsInstance(outcome[0], dict)
            session.close()
            self.assertEqual(_events(marker).count("call"), 1)

        exited = MacControlMCPSession(_argv("early_call_exit"), startup_timeout=1.0)
        with self.assertRaises(MCPStdioTransportError):
            exited("echo", {})
        self.assertTrue(exited.poisoned)
        exited.close()

    def test_default_frame_budget_covers_maximum_adapter_image(self) -> None:
        base64_bytes = math.ceil((20 * 1024 * 1024) / 3) * 4
        self.assertGreater(MAX_FRAME_BYTES, base64_bytes + 8192)

    def test_descriptor_setup_failure_reaps_started_child(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            real_popen = subprocess.Popen
            spawned: list[subprocess.Popen[bytes]] = []

            def spawn(*args: Any, **kwargs: Any) -> subprocess.Popen[bytes]:
                process = real_popen(*args, **kwargs)
                spawned.append(process)
                return process

            with mock.patch("clients.maccontrol_mcp_session.subprocess.Popen", side_effect=spawn):
                with mock.patch("clients.maccontrol_mcp_session.os.set_blocking", side_effect=OSError):
                    with self.assertRaises(MCPStdioStartupError):
                        MacControlMCPSession(_argv(marker=marker), close_timeout=0.5)

            self.assertEqual(len(spawned), 1)
            self.assertIsNotNone(spawned[0].poll())
            self.assertIn("eof", _events(marker))


MappingResult = dict[str, Any]


class AsyncMCPSessionTests(unittest.IsolatedAsyncioTestCase):
    async def test_initialize_handshake_sequential_tools_and_async_context_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            async with AsyncMacControlMCPSession(_argv(marker=marker), startup_timeout=1.0) as session:
                first = await session("echo", {"sequence": 1})
                second = await session("echo", {"sequence": 2})
            self.assertFalse(session.ready)
            self.assertTrue(first["structuredContent"]["initialized"])
            self.assertEqual(first["structuredContent"]["sequence"], 1)
            self.assertEqual(second["structuredContent"]["sequence"], 2)
            self.assertEqual(_events(marker), ["call", "call", "eof"])

    async def test_concurrent_start_is_serialized_and_close_reaps_one_child(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            session = AsyncMacControlMCPSession(
                _argv(marker=marker), startup_timeout=1.0, close_timeout=0.5
            )
            real_create_subprocess_exec = asyncio.create_subprocess_exec
            spawned: list[asyncio.subprocess.Process] = []
            exchange_methods: list[str] = []

            async def spawn(*args: Any, **kwargs: Any) -> asyncio.subprocess.Process:
                # Hold the process creation await open long enough for a second
                # start() caller to hit the lifecycle boundary.
                await asyncio.sleep(0.05)
                process = await real_create_subprocess_exec(*args, **kwargs)
                spawned.append(process)
                return process

            real_exchange = session._exchange

            async def track_exchange(
                method: str, params: MappingResult, timeout: float
            ) -> dict[str, Any]:
                exchange_methods.append(method)
                return await real_exchange(method, params, timeout)

            try:
                with mock.patch(
                    "clients.maccontrol_mcp_session.asyncio.create_subprocess_exec",
                    side_effect=spawn,
                ) as spawn_mock:
                    with mock.patch.object(session, "_exchange", side_effect=track_exchange):
                        first, second = await asyncio.gather(session.start(), session.start())
                    self.assertEqual(spawn_mock.await_count, 1)

                self.assertIs(first, session)
                self.assertIs(second, session)
                self.assertEqual(exchange_methods, ["initialize"])
                self.assertEqual(len(spawned), 1)
                self.assertIs(session._process, spawned[0])
                result = await session("echo", {})
                self.assertTrue(result["structuredContent"]["initialized"])

                await session.close()
                self.assertIsNotNone(spawned[0].returncode)
                self.assertEqual(_events(marker).count("eof"), 1)
            finally:
                await session.close()
                for process in spawned:
                    if process.returncode is None:
                        if process.stdin is not None:
                            process.stdin.close()
                        try:
                            await asyncio.wait_for(process.wait(), timeout=0.5)
                        except asyncio.TimeoutError:
                            process.kill()
                            await asyncio.wait_for(process.wait(), timeout=0.5)

    async def test_tool_error_mapping_and_oversized_malformed_responses(self) -> None:
        async with AsyncMacControlMCPSession(_argv("tool_error"), startup_timeout=1.0) as session:
            self.assertTrue((await session("bad", {}))["isError"])

        for mode in ("malformed_json", "non_object", "wrong_call_id", "bad_is_error", "oversized"):
            with self.subTest(mode=mode):
                session = AsyncMacControlMCPSession(_argv(mode), startup_timeout=1.0, max_frame_bytes=1024)
                await session.start()
                try:
                    with self.assertRaises(MCPStdioProtocolError):
                        await session("echo", {"synthetic": "sentinel"})
                    self.assertTrue(session.poisoned)
                    with self.assertRaises(MCPStdioClosedError):
                        await session("echo", {})
                finally:
                    await session.close()

    async def test_timeout_cancellation_no_retry_and_async_single_inflight(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            session = AsyncMacControlMCPSession(_argv("timeout", marker), startup_timeout=1.0, close_timeout=1.0)
            await session.start()
            with self.assertRaises(MCPStdioTimeoutError):
                await session("echo", {"private-sentinel": "synthetic"}, timeout=0.05)
            self.assertTrue(session.poisoned)
            with self.assertRaises(MCPStdioClosedError):
                await session("echo", {})
            await session.close()
            events = _events(marker)
            self.assertEqual(events.count("call"), 1)
            self.assertEqual(events.count("cancelled"), 1)
            self.assertEqual(events.count("eof"), 1)

        with tempfile.TemporaryDirectory() as directory:
            marker = str(Path(directory) / "events")
            session = AsyncMacControlMCPSession(_argv("async_cancel", marker), startup_timeout=1.0, close_timeout=1.0)
            await session.start()
            task = asyncio.create_task(session("echo", {}, timeout=2.0))
            await _wait_for_event_async(marker, "call")
            with self.assertRaises(MCPStdioBusyError):
                await session("second", {})
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
            self.assertTrue(session.poisoned)
            await session.close()
            events = _events(marker)
            self.assertEqual(events.count("call"), 1)
            self.assertEqual(events.count("cancelled"), 1)

    async def test_startup_timeout_early_exit_and_tool_early_exit(self) -> None:
        with self.assertRaises(MCPStdioTimeoutError):
            await AsyncMacControlMCPSession(
                _argv("startup_timeout"), startup_timeout=0.05, close_timeout=1.0
            ).start()
        with self.assertRaises(MCPStdioTransportError):
            await AsyncMacControlMCPSession(_argv("early_init_exit"), startup_timeout=0.5).start()

        session = AsyncMacControlMCPSession(_argv("early_call_exit"), startup_timeout=1.0)
        await session.start()
        with self.assertRaises(MCPStdioTransportError):
            await session("echo", {})
        self.assertTrue(session.poisoned)
        await session.close()


if __name__ == "__main__":
    unittest.main()
