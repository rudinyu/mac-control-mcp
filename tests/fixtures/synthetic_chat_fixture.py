"""Local-only synthetic chat receiver for computer-use compatibility checks.

The fixture binds to loopback, keeps all state in memory, and uses no real
contacts or chat service. It exposes an HTML chat-like page and a small JSON
receiver API so tests can inspect what the receiver actually accepted.
"""

from __future__ import annotations

import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any


THREADS = (
    {"id": "alex-01", "name": "Alex Fixture", "detail": "synthetic contact 01"},
    {"id": "alex-02", "name": "Alex Fixture", "detail": "synthetic contact 02"},
    {"id": "blair-01", "name": "Blair Fixture", "detail": "synthetic contact 03"},
)
HTML_PATH = Path(__file__).with_name("synthetic_chat_fixture.html")


class FixtureState:
    def __init__(self) -> None:
        self.lock = threading.RLock()
        self.reset()

    def reset(self, search_delay_ms: int = 0) -> dict[str, Any]:
        with self.lock:
            self.search_delay_ms = search_delay_ms
            self.search_query = ""
            self.composer_text = ""
            self.selected_thread_id: str | None = None
            self.messages: list[dict[str, str]] = []
            self.event_counters = {"search": 0, "click": 0, "type": 0, "send": 0, "total": 0}
            return self.snapshot()

    def snapshot(self) -> dict[str, Any]:
        with self.lock:
            selected = next((item for item in THREADS if item["id"] == self.selected_thread_id), None)
            return {
                "search_delay_ms": self.search_delay_ms,
                "search_query": self.search_query,
                "search_results": self._search_results_locked(self.search_query),
                "selected_thread_id": self.selected_thread_id,
                "selected_thread_name": selected["name"] if selected else None,
                "composer_text": self.composer_text,
                "messages": list(self.messages),
                "send_count": self.event_counters["send"],
                "event_counters": dict(self.event_counters),
            }

    def configure(self, search_delay_ms: int) -> dict[str, Any]:
        with self.lock:
            self.search_delay_ms = search_delay_ms
            return self.snapshot()

    def search(self, query: str) -> list[dict[str, str]]:
        with self.lock:
            delay_ms = self.search_delay_ms
            self.search_query = query
            self.event_counters["search"] += 1
            self.event_counters["total"] += 1
        if delay_ms:
            time.sleep(delay_ms / 1000)
        with self.lock:
            return self._search_results_locked(query)

    def select(self, thread_id: str) -> dict[str, Any]:
        with self.lock:
            if not any(item["id"] == thread_id for item in THREADS):
                raise KeyError("unknown_thread")
            self.selected_thread_id = thread_id
            self.event_counters["click"] += 1
            self.event_counters["total"] += 1
            return self.snapshot()

    def draft(self, text: str) -> dict[str, Any]:
        with self.lock:
            self.composer_text = text
            self.event_counters["type"] += 1
            self.event_counters["total"] += 1
            return self.snapshot()

    def send(self, text: str) -> dict[str, Any]:
        with self.lock:
            if not self.selected_thread_id:
                raise PermissionError("no_selected_thread")
            if not text:
                raise ValueError("empty_message")
            message = {"thread_id": self.selected_thread_id, "text": text}
            self.messages.append(message)
            self.composer_text = ""
            self.event_counters["send"] += 1
            self.event_counters["total"] += 1
            return self.snapshot()

    @staticmethod
    def _search_results_locked(query: str) -> list[dict[str, str]]:
        normalized = query.casefold().strip()
        if not normalized:
            return []
        return [dict(item) for item in THREADS if normalized in item["name"].casefold()]


class SyntheticChatHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address: tuple[str, int], state: FixtureState | None = None):
        if server_address[0] not in {"127.0.0.1", "::1", "localhost"}:
            raise ValueError("The synthetic chat fixture must bind to loopback")
        self.state = state or FixtureState()
        super().__init__(server_address, SyntheticChatHandler)


class SyntheticChatHandler(BaseHTTPRequestHandler):
    server: SyntheticChatHTTPServer

    def do_GET(self) -> None:
        if self.path == "/":
            try:
                content = HTML_PATH.read_bytes()
            except OSError:
                self._json(500, {"error": "fixture_page_unavailable"})
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(content)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(content)
            return
        if self.path == "/api/state":
            self._json(200, self.server.state.snapshot())
            return
        self._json(404, {"error": "not_found"})

    def do_POST(self) -> None:
        try:
            body = self._read_json()
            state = self.server.state
            if self.path == "/api/reset":
                delay = self._integer(body.get("search_delay_ms", 0), 0, 5000, "search_delay_ms")
                self._json(200, state.reset(delay))
            elif self.path == "/api/config":
                delay = self._integer(body.get("search_delay_ms"), 0, 5000, "search_delay_ms")
                self._json(200, state.configure(delay))
            elif self.path == "/api/search":
                query = self._string(body.get("query"), "query", limit=120)
                self._json(200, {"query": query, "results": state.search(query), "state": state.snapshot()})
            elif self.path == "/api/select":
                thread_id = self._string(body.get("thread_id"), "thread_id", limit=80)
                try:
                    self._json(200, state.select(thread_id))
                except KeyError:
                    self._json(404, {"error": "unknown_thread"})
            elif self.path == "/api/draft":
                text = self._string(body.get("text"), "text", limit=500)
                self._json(200, state.draft(text))
            elif self.path == "/api/send":
                text = self._string(body.get("text"), "text", limit=500)
                try:
                    self._json(200, state.send(text))
                except PermissionError:
                    self._json(409, {"error": "no_selected_thread"})
                except ValueError:
                    self._json(400, {"error": "empty_message"})
            else:
                self._json(404, {"error": "not_found"})
        except (UnicodeDecodeError, json.JSONDecodeError):
            self._json(400, {"error": "invalid_json"})
        except ValueError as error:
            self._json(400, {"error": str(error)})

    def log_message(self, _format: str, *_args: Any) -> None:
        # Search terms and synthetic message text stay out of process logs.
        return

    def _read_json(self) -> dict[str, Any]:
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise ValueError("invalid_content_length") from None
        if size < 0 or size > 8192:
            raise ValueError("request_too_large")
        raw = self.rfile.read(size)
        decoded = json.loads(raw.decode("utf-8"))
        if not isinstance(decoded, dict):
            raise ValueError("request_must_be_object")
        return decoded

    @staticmethod
    def _string(value: Any, name: str, limit: int) -> str:
        if not isinstance(value, str) or len(value) > limit:
            raise ValueError(f"invalid_{name}")
        return value

    @staticmethod
    def _integer(value: Any, minimum: int, maximum: int, name: str) -> int:
        if isinstance(value, bool) or not isinstance(value, int) or not minimum <= value <= maximum:
            raise ValueError(f"invalid_{name}")
        return value

    def _json(self, status: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1", help="loopback only")
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    server = SyntheticChatHTTPServer((args.host, args.port))
    host, port = server.server_address[:2]
    print(json.dumps({"url": f"http://{host}:{port}/", "state_url": f"http://{host}:{port}/api/state"}))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
