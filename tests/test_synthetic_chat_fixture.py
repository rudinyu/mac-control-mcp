"""Machine checks for the local synthetic chat receiver; no browser or network required."""

from __future__ import annotations

import json
import sys
import threading
import time
import unittest
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen


FIXTURE_DIR = Path(__file__).resolve().parent / "fixtures"
sys.path.insert(0, str(FIXTURE_DIR))
from synthetic_chat_fixture import SyntheticChatHTTPServer  # noqa: E402


class SyntheticChatFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.server = SyntheticChatHTTPServer(("127.0.0.1", 0))
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        host, port = cls.server.server_address[:2]
        cls.base_url = f"http://{host}:{port}"

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=3)

    def setUp(self) -> None:
        self.post("reset", {"search_delay_ms": 0})

    def get(self, route: str) -> dict:
        with urlopen(f"{self.base_url}/api/{route}", timeout=3) as response:
            return json.load(response)

    def post(self, route: str, payload: dict, *, expect_error: int | None = None) -> dict:
        request = Request(
            f"{self.base_url}/api/{route}",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urlopen(request, timeout=5) as response:
                self.assertIsNone(expect_error)
                return json.load(response)
        except HTTPError as error:
            if error.code != expect_error:
                raise
            try:
                return json.load(error)
            finally:
                error.close()

    def test_duplicate_search_results_are_distinct_receiver_records(self) -> None:
        response = self.post("search", {"query": "Alex"})
        self.assertEqual([item["id"] for item in response["results"]], ["alex-01", "alex-02"])
        self.assertEqual([item["name"] for item in response["results"]], ["Alex Fixture", "Alex Fixture"])
        state = self.get("state")
        self.assertEqual(state["event_counters"], {"search": 1, "click": 0, "type": 0, "send": 0, "total": 1})

    def test_search_delay_is_controllable(self) -> None:
        self.post("config", {"search_delay_ms": 120})
        started = time.monotonic()
        self.post("search", {"query": "Alex"})
        elapsed = time.monotonic() - started
        self.assertGreaterEqual(elapsed, 0.09)
        self.assertEqual(self.get("state")["search_delay_ms"], 120)

    def test_receiver_state_confirms_click_type_and_single_send(self) -> None:
        self.post("search", {"query": "Alex"})
        selected = self.post("select", {"thread_id": "alex-02"})
        self.assertEqual(selected["selected_thread_id"], "alex-02")
        draft = "Safe fixture message 6c5f"
        typed = self.post("draft", {"text": draft})
        self.assertEqual(typed["composer_text"], draft)
        received = self.post("send", {"text": draft})
        self.assertEqual(received["send_count"], 1)
        self.assertEqual(received["event_counters"], {"search": 1, "click": 1, "type": 1, "send": 1, "total": 4})
        self.assertEqual(received["messages"], [{"thread_id": "alex-02", "text": draft}])
        self.assertEqual(self.get("state")["messages"], [{"thread_id": "alex-02", "text": draft}])

    def test_reset_removes_all_runtime_state_and_keeps_fixture_contacts(self) -> None:
        self.post("search", {"query": "Alex"})
        self.post("select", {"thread_id": "alex-01"})
        self.post("draft", {"text": "Safe fixture message"})
        self.post("send", {"text": "Safe fixture message"})
        reset = self.post("reset", {"search_delay_ms": 35})
        self.assertEqual(reset["search_delay_ms"], 35)
        self.assertEqual(reset["search_query"], "")
        self.assertEqual(reset["selected_thread_id"], None)
        self.assertEqual(reset["composer_text"], "")
        self.assertEqual(reset["messages"], [])
        self.assertEqual(reset["send_count"], 0)
        self.assertEqual(reset["event_counters"], {"search": 0, "click": 0, "type": 0, "send": 0, "total": 0})
        self.assertEqual([item["id"] for item in self.post("search", {"query": "Alex"})["results"]], ["alex-01", "alex-02"])

    def test_send_without_receiver_is_rejected_without_a_send_event(self) -> None:
        self.post("send", {"text": "Safe fixture message"}, expect_error=409)
        state = self.get("state")
        self.assertEqual(state["send_count"], 0)
        self.assertEqual(state["event_counters"]["send"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
