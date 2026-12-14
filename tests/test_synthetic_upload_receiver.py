"""Offline checks for the loopback-only synthetic upload receiver."""

from __future__ import annotations

import hashlib
import http.client
import io
import json
import os
import unittest
from contextlib import redirect_stderr
from unittest.mock import patch

from synthetic_upload_receiver import MAX_REQUEST_BYTES, SyntheticUploadReceiver


BOUNDARY = "synthetic-boundary-9f3c"


def multipart(*parts: tuple[str, str, bytes], boundary: str = BOUNDARY) -> bytes:
    chunks: list[bytes] = []
    for name, filename, contents in parts:
        chunks.extend(
            (
                f"--{boundary}\r\n".encode("ascii"),
                f'Content-Disposition: form-data; name="{name}"; filename="{filename}"\r\n'.encode("ascii"),
                b"Content-Type: application/octet-stream\r\n\r\n",
                contents,
                b"\r\n",
            )
        )
    chunks.append(f"--{boundary}--\r\n".encode("ascii"))
    return b"".join(chunks)


def post(receiver: SyntheticUploadReceiver, body: bytes, *, token: str | None = None) -> tuple[int, bytes, dict]:
    host, port = receiver.address
    connection = http.client.HTTPConnection(host, port, timeout=3)
    try:
        connection.request(
            "POST",
            f"/{token if token is not None else receiver.token}",
            body=body,
            headers={
                "Content-Type": f'multipart/form-data; boundary="{BOUNDARY}"',
                "Content-Length": str(len(body)),
            },
        )
        response = connection.getresponse()
        raw = response.read()
        return response.status, raw, json.loads(raw)
    finally:
        connection.close()


class SyntheticUploadReceiverTests(unittest.TestCase):
    def test_receiver_binds_loopback_ephemeral_port_and_uses_unique_tokens(self) -> None:
        with SyntheticUploadReceiver() as first, SyntheticUploadReceiver() as second:
            self.assertEqual(first.address[0], "127.0.0.1")
            self.assertGreater(first.address[1], 0)
            self.assertEqual(second.address[0], "127.0.0.1")
            self.assertNotEqual(first.token, second.token)
            self.assertGreaterEqual(len(first.token), 40)

    def test_single_synthetic_file_returns_only_safe_hash_summary(self) -> None:
        synthetic_bytes = b"synthetic-upload-payload-\x00\x01\xfe"
        filename = "fixture.bin"
        with SyntheticUploadReceiver() as receiver:
            status, raw, response = post(receiver, multipart(("file", filename, synthetic_bytes)))

            self.assertEqual(status, 200)
            self.assertEqual(
                response,
                {
                    "accepted": True,
                    "count": 1,
                    "byte_count": len(synthetic_bytes),
                    "sha256": hashlib.sha256(synthetic_bytes).hexdigest(),
                },
            )
            self.assertNotIn(filename.encode(), raw)
            self.assertNotIn(synthetic_bytes, raw)
            self.assertEqual(receiver.result["count"], 1)

    def test_no_request_cancel_leaves_receiver_empty(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            self.assertEqual(
                receiver.result,
                {"accepted": False, "count": 0, "byte_count": 0, "sha256": None},
            )

    def test_wrong_token_does_not_increment_count(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            status, raw, response = post(
                receiver,
                multipart(("file", "fixture.bin", b"safe synthetic data")),
                token="wrong-token",
            )

            self.assertEqual(status, 404)
            self.assertEqual(response, {"accepted": False, "count": 0})
            self.assertNotIn(b"wrong-token", raw)
            self.assertEqual(receiver.result["count"], 0)

    def test_rejected_request_does_not_echo_or_log_filename_or_payload(self) -> None:
        filename = "../private-fixture-name.bin"
        payload = b"synthetic-private-payload-marker"
        logs = io.StringIO()
        with SyntheticUploadReceiver() as receiver:
            with redirect_stderr(logs):
                status, raw, response = post(receiver, multipart(("file", filename, payload)))

            self.assertEqual(status, 400)
            self.assertEqual(response, {"accepted": False, "count": 0})
            self.assertNotIn(filename.encode(), raw)
            self.assertNotIn(payload, raw)
            self.assertEqual(logs.getvalue(), "")
            self.assertEqual(receiver.result["count"], 0)

    def test_malformed_multiple_field_and_path_filename_requests_are_rejected(self) -> None:
        cases = (
            b"not a multipart body",
            multipart(("file", "one.bin", b"one"), ("file", "two.bin", b"two")),
            multipart(("file", "one.bin", b"one"), ("description", "note.txt", b"field")),
            multipart(("file", "../outside.bin", b"path")),
            multipart(("file", "C:relative.bin", b"path")),
            b"--synthetic-boundary-9f3c\r\nContent-Disposition: form-data; name=\"file\"; filename=\"bad.bin\"\r\n\r\ntruncated",
        )
        with SyntheticUploadReceiver() as receiver:
            for body in cases:
                with self.subTest(body_length=len(body)):
                    status, _, response = post(receiver, body)
                    self.assertEqual(status, 400)
                    self.assertEqual(response, {"accepted": False, "count": 0})
                    self.assertEqual(receiver.result["count"], 0)

    def test_oversized_request_is_rejected_without_count_change(self) -> None:
        body = b"x" * (MAX_REQUEST_BYTES + 1)
        with SyntheticUploadReceiver() as receiver:
            status, _, response = post(receiver, body)
            self.assertEqual(status, 413)
            self.assertEqual(response, {"accepted": False, "count": 0})
            self.assertEqual(receiver.result["count"], 0)

    def test_second_well_formed_request_is_rejected_without_changing_first_hash(self) -> None:
        first_bytes = b"first synthetic payload"
        with SyntheticUploadReceiver() as receiver:
            first_status, _, first_response = post(receiver, multipart(("file", "first.bin", first_bytes)))
            second_status, _, second_response = post(receiver, multipart(("file", "second.bin", b"second")))

            self.assertEqual(first_status, 200)
            self.assertEqual(first_response["sha256"], hashlib.sha256(first_bytes).hexdigest())
            self.assertEqual(second_status, 409)
            self.assertEqual(second_response, {"accepted": False, "count": 1})
            self.assertEqual(receiver.result["count"], 1)
            self.assertEqual(receiver.result["sha256"], hashlib.sha256(first_bytes).hexdigest())

    def test_request_handling_creates_no_files(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            with patch("builtins.open", side_effect=AssertionError("receiver must not open files")):
                original_os_open = os.open

                def deny_write_open(path, flags, *args, **kwargs):
                    write_flags = os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_APPEND
                    if flags & write_flags:
                        raise AssertionError("receiver must not create files")
                    return original_os_open(path, flags, *args, **kwargs)

                with patch("os.open", side_effect=deny_write_open):
                    status, _, _ = post(receiver, multipart(("file", "fixture.bin", b"memory only")))

            self.assertEqual(status, 200)


if __name__ == "__main__":
    unittest.main(verbosity=2)
