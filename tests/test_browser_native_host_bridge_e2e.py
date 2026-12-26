"""Run the compiled Native Messaging host against a private synthetic bridge broker."""

from __future__ import annotations

import json
import os
import selectors
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path


SOCKET_PATH_ENVIRONMENT_VARIABLE = "MACCONTROL_BROWSER_BRIDGE_SOCKET_PATH"
FRAME_LIMIT = 1_000_000
IO_TIMEOUT_SECONDS = 5.0


def _read_exact_fd(descriptor: int, count: int, *, timeout: float = IO_TIMEOUT_SECONDS) -> bytes:
    deadline = time.monotonic() + timeout
    chunks: list[bytes] = []
    remaining = count
    with selectors.DefaultSelector() as selector:
        selector.register(descriptor, selectors.EVENT_READ)
        while remaining:
            wait = deadline - time.monotonic()
            if wait <= 0 or not selector.select(wait):
                raise TimeoutError("timed out reading a Native Messaging frame from the host")
            chunk = os.read(descriptor, remaining)
            if not chunk:
                raise EOFError("Native Messaging host closed its output during a frame")
            chunks.append(chunk)
            remaining -= len(chunk)
    return b"".join(chunks)


def _read_frame_fd(descriptor: int) -> dict[str, object]:
    length = struct.unpack("<I", _read_exact_fd(descriptor, 4))[0]
    if length == 0 or length > FRAME_LIMIT:
        raise AssertionError(f"host emitted an invalid frame length: {length}")
    value = json.loads(_read_exact_fd(descriptor, length).decode("utf-8"))
    if not isinstance(value, dict):
        raise AssertionError("host emitted a non-object Native Messaging frame")
    return value


def _read_exact_socket(connection: socket.socket, count: int) -> bytes:
    chunks: list[bytes] = []
    remaining = count
    while remaining:
        chunk = connection.recv(remaining)
        if not chunk:
            raise EOFError("Native Messaging host closed its bridge connection during a frame")
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def _read_frame_socket(connection: socket.socket) -> dict[str, object]:
    length = struct.unpack("<I", _read_exact_socket(connection, 4))[0]
    if length == 0 or length > FRAME_LIMIT:
        raise AssertionError(f"host sent an invalid bridge frame length: {length}")
    value = json.loads(_read_exact_socket(connection, length).decode("utf-8"))
    if not isinstance(value, dict):
        raise AssertionError("host sent a non-object bridge frame")
    return value


def _write_frame_fd(descriptor: int, value: dict[str, object]) -> None:
    body = json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if not body or len(body) > FRAME_LIMIT:
        raise AssertionError("fixture attempted to write an invalid Native Messaging frame")
    frame = memoryview(struct.pack("<I", len(body)) + body)
    while frame:
        written = os.write(descriptor, frame)
        if written <= 0:
            raise BrokenPipeError("could not write a complete Native Messaging frame")
        frame = frame[written:]


def _write_frame_socket(connection: socket.socket, value: dict[str, object]) -> None:
    body = json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if not body or len(body) > FRAME_LIMIT:
        raise AssertionError("fixture attempted to write an invalid bridge frame")
    connection.sendall(struct.pack("<I", len(body)) + body)


def _stop_and_reap(process: subprocess.Popen[bytes]) -> None:
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=2)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=2)


def run_fixture(host_path: Path, *, dropped: bool = False) -> None:
    if not host_path.is_file() or not os.access(host_path, os.X_OK):
        raise FileNotFoundError("the compiled mac-control-browser-host binary is missing or not executable")

    fixture_directory = Path(tempfile.mkdtemp(prefix="mcb-", dir="/private/tmp"))
    os.chmod(fixture_directory, 0o700)
    socket_path = fixture_directory / "bridge.sock"
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection: socket.socket | None = None
    process: subprocess.Popen[bytes] | None = None
    try:
        directory_info = fixture_directory.stat()
        if directory_info.st_uid != os.getuid() or directory_info.st_mode & 0o777 != 0o700:
            raise AssertionError("synthetic bridge directory is not private to the current Mac user")
        listener.bind(str(socket_path))
        listener.listen(1)
        listener.settimeout(IO_TIMEOUT_SECONDS)

        environment = os.environ.copy()
        environment[SOCKET_PATH_ENVIRONMENT_VARIABLE] = str(socket_path)
        process = subprocess.Popen(
            [str(host_path)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=environment,
            close_fds=True,
            start_new_session=True,
            bufsize=0,
        )
        if process.stdin is None or process.stdout is None:
            raise AssertionError("could not create the Native Messaging host protocol pipes")
        _write_frame_fd(process.stdin.fileno(), {"type": "hello", "browser": "chrome"})

        connection, _ = listener.accept()
        connection.settimeout(IO_TIMEOUT_SECONDS)
        hello = _read_frame_socket(connection)
        if hello != {"type": "hello", "browser": "chrome"}:
            raise AssertionError(f"host bridge handshake was unexpected: {hello!r}")

        _write_frame_socket(connection, {"type": "ready", "browser": "chrome"})
        ready = _read_frame_fd(process.stdout.fileno())
        if ready != {"type": "ready", "browser": "chrome"}:
            raise AssertionError(f"host did not forward the broker ready message: {ready!r}")

        request = {
            "type": "request",
            "request_id": "synthetic-1",
            "browser": "chrome",
            "payload": {"command": "tabs"},
        }
        _write_frame_socket(connection, request)
        forwarded_request = _read_frame_fd(process.stdout.fileno())
        if forwarded_request != request:
            raise AssertionError("host did not forward the synthetic bridge request exactly once")

        if dropped:
            # MacControl closes its end to drop a request. The host must leave at once, not wait for the busy page,
            # because that is how the extension learns that the request is gone.
            connection.close()
            process.wait(timeout=2)
            return

        response = {
            "type": "response",
            "request_id": "synthetic-1",
            "result": {"tabs": [{"id": 1, "url": "http://127.0.0.1/fixture"}]},
        }
        _write_frame_fd(process.stdin.fileno(), response)
        forwarded_response = _read_frame_socket(connection)
        if forwarded_response != response:
            raise AssertionError("host did not forward the synthetic response exactly once")
        if process.poll() is not None:
            raise AssertionError("host exited before the synthetic bridge exchange completed")

        # The host must leave when the extension does, or a stale connection would keep other profiles out.
        process.stdin.close()
        process.wait(timeout=IO_TIMEOUT_SECONDS)
        if connection.recv(1) != b"":
            raise AssertionError("host kept its bridge connection after the extension closed its end")
    finally:
        if connection is not None:
            connection.close()
        listener.close()
        if process is not None:
            _stop_and_reap(process)
            for stream in (process.stdin, process.stdout, process.stderr):
                if stream is not None:
                    stream.close()
        try:
            socket_path.unlink()
        except FileNotFoundError:
            pass
        fixture_directory.rmdir()


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else argv
    if len(arguments) != 1:
        print("usage: test_browser_native_host_bridge_e2e.py /path/to/mac-control-browser-host", file=sys.stderr)
        return 2
    try:
        run_fixture(Path(arguments[0]).expanduser().resolve())
        run_fixture(Path(arguments[0]).expanduser().resolve(), dropped=True)
    except Exception as error:
        print(f"FAIL: isolated Native Messaging host bridge fixture: {error}", file=sys.stderr)
        return 1
    print("PASS: compiled Native Messaging host inherited the isolated socket and relayed one synthetic request/response; no browser or GUI was used.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
