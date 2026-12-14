"""Loopback-only in-memory receiver for synthetic browser upload checks."""

from __future__ import annotations

import hashlib
import json
import re
import secrets
import threading
from email.parser import BytesParser
from email.policy import default as email_policy
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any


MAX_REQUEST_BYTES = 64 * 1024
_SOCKET_TIMEOUT_SECONDS = 2.0
_SERVER_JOIN_TIMEOUT_SECONDS = 4.0
_CONTENT_LENGTH = re.compile(r"[0-9]+\Z")


class _QuietThreadingHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = False

    def handle_error(self, request: Any, client_address: Any) -> None:
        # Never let request-derived details reach stderr through socketserver.
        return


class _UploadHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "SyntheticUploadReceiver"
    sys_version = ""

    @property
    def receiver(self) -> "SyntheticUploadReceiver":
        return self.server.receiver  # type: ignore[attr-defined]

    def log_message(self, format: str, *args: Any) -> None:
        # Request paths and parser errors can contain caller-controlled data.
        return

    def send_error(self, code: int, message: str | None = None, explain: str | None = None) -> None:
        self._reply(code, accepted=False)

    def handle_expect_100(self) -> bool:
        self._reply(417, accepted=False)
        return False

    def do_GET(self) -> None:
        self._reply(405, accepted=False)

    def do_POST(self) -> None:
        self.close_connection = True
        self.connection.settimeout(_SOCKET_TIMEOUT_SECONDS)

        if self.path != f"/{self.receiver.token}":
            self._reply(404, accepted=False)
            return
        if self.receiver._has_accepted_request():
            self._reply(409, accepted=False)
            return

        transfer_encoding = self.headers.get_all("Transfer-Encoding", [])
        if transfer_encoding:
            self._reply(400, accepted=False)
            return

        lengths = self.headers.get_all("Content-Length", [])
        if len(lengths) != 1 or not _CONTENT_LENGTH.fullmatch(lengths[0]):
            self._reply(400, accepted=False)
            return
        if len(lengths[0]) > 20:
            self._reply(400, accepted=False)
            return
        request_size = int(lengths[0])
        if request_size > MAX_REQUEST_BYTES:
            self._reply(413, accepted=False)
            return
        if request_size == 0:
            self._reply(400, accepted=False)
            return

        content_types = self.headers.get_all("Content-Type", [])
        if len(content_types) != 1:
            self._reply(400, accepted=False)
            return

        try:
            body = self.rfile.read(request_size)
        except (OSError, TimeoutError):
            self._reply(400, accepted=False)
            return
        if len(body) != request_size:
            self._reply(400, accepted=False)
            return

        file_bytes = _single_file_payload(content_types[0], body)
        if file_bytes is None:
            self._reply(400, accepted=False)
            return

        digest = hashlib.sha256(file_bytes).hexdigest()
        if not self.receiver._accept(len(file_bytes), digest):
            self._reply(409, accepted=False)
            return
        self._reply(200, accepted=True)

    def _reply(self, status: int, *, accepted: bool) -> None:
        result = self.receiver.result
        if accepted:
            payload = {
                "accepted": True,
                "count": result["count"],
                "byte_count": result["byte_count"],
                "sha256": result["sha256"],
            }
        else:
            payload = {"accepted": False, "count": result["count"]}
        encoded = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("ascii")
        self.close_connection = True
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(encoded)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            return


def _single_file_payload(content_type: str, body: bytes) -> bytes | None:
    try:
        content_type_bytes = content_type.encode("ascii")
    except UnicodeEncodeError:
        return None

    envelope = (
        b"MIME-Version: 1.0\r\nContent-Type: "
        + content_type_bytes
        + b"\r\n\r\n"
        + body
    )
    try:
        message = BytesParser(policy=email_policy).parsebytes(envelope)
        if message.defects or message.get_content_type() != "multipart/form-data":
            return None
        if not message.is_multipart() or message.get_boundary() is None:
            return None
        if message.preamble or message.epilogue:
            return None
        parts = list(message.iter_parts())
        if len(parts) != 1:
            return None
        part = parts[0]
        if part.is_multipart() or any(item.defects for item in part.walk()):
            return None

        dispositions = part.get_all("Content-Disposition", [])
        if len(dispositions) != 1:
            return None
        params = part.get_params(header="Content-Disposition", failobj=[])
        if not params or str(params[0][0]).lower() != "form-data":
            return None
        parameter_names = [str(name).lower() for name, _ in params[1:]]
        if sorted(parameter_names) != ["filename", "name"]:
            return None
        if part.get_param("name", header="Content-Disposition") != "file":
            return None

        filename = part.get_filename()
        if not isinstance(filename, str) or not filename or filename in {".", ".."}:
            return None
        if "/" in filename or "\\" in filename or ":" in filename or "\x00" in filename:
            return None
        if part.get("Content-Transfer-Encoding") is not None:
            return None
        file_bytes = part.get_payload(decode=True)
        return file_bytes if isinstance(file_bytes, bytes) else None
    except (LookupError, TypeError, ValueError):
        return None


class SyntheticUploadReceiver:
    """A one-request HTTP receiver that keeps accepted bytes only in memory."""

    def __init__(self) -> None:
        self.token = secrets.token_urlsafe(32)
        self._lock = threading.Lock()
        self._count = 0
        self._byte_count = 0
        self._sha256: str | None = None
        self._server: _QuietThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None

    def __enter__(self) -> "SyntheticUploadReceiver":
        self.start()
        return self

    def __exit__(self, exc_type: Any, exc_value: Any, traceback: Any) -> None:
        self.close()

    def start(self) -> None:
        if self._server is not None:
            return
        server = _QuietThreadingHTTPServer(("127.0.0.1", 0), _UploadHandler)
        server.receiver = self  # type: ignore[attr-defined]
        thread = threading.Thread(
            target=server.serve_forever,
            kwargs={"poll_interval": 0.05},
            name="synthetic-upload-receiver",
            daemon=True,
        )
        self._server = server
        self._thread = thread
        try:
            thread.start()
        except BaseException:
            server.server_close()
            self._server = None
            self._thread = None
            raise

    @property
    def address(self) -> tuple[str, int]:
        if self._server is None:
            raise RuntimeError("receiver is not started")
        host, port = self._server.server_address[:2]
        return str(host), int(port)

    @property
    def endpoint(self) -> str:
        host, port = self.address
        return f"http://{host}:{port}/{self.token}"

    @property
    def result(self) -> dict[str, bool | int | str | None]:
        with self._lock:
            return {
                "accepted": self._count == 1,
                "count": self._count,
                "byte_count": self._byte_count,
                "sha256": self._sha256,
            }

    def _has_accepted_request(self) -> bool:
        with self._lock:
            return self._count == 1

    def _accept(self, byte_count: int, digest: str) -> bool:
        with self._lock:
            if self._count != 0:
                return False
            self._count = 1
            self._byte_count = byte_count
            self._sha256 = digest
            return True

    def close(self) -> None:
        server, thread = self._server, self._thread
        if server is None:
            return
        try:
            server.shutdown()
        finally:
            server.server_close()
            if thread is not None:
                thread.join(timeout=_SERVER_JOIN_TIMEOUT_SECONDS)
                if thread.is_alive():
                    raise RuntimeError("synthetic upload receiver shutdown did not complete")
            self._server = None
            self._thread = None
