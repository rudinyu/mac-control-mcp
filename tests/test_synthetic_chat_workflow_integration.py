"""Exercise the production browser workflow against the local synthetic chat receiver.

The browser tool transport is deterministic and backed only by the receiver's
loopback HTTP API. No browser, GUI, real chat app, provider, or external service
is started.
"""

from __future__ import annotations

import http.client
import json
import sys
import threading
import unittest
from pathlib import Path
from typing import Any, Mapping


ROOT = Path(__file__).resolve().parents[1]
FIXTURE_DIR = ROOT / "tests" / "fixtures"
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(FIXTURE_DIR))

from clients.maccontrol_browser_workflow import (  # noqa: E402
    BrowserWorkflow,
    BrowserWorkflowRunner,
    WorkflowStep,
)
from synthetic_chat_fixture import HTML_PATH, SyntheticChatHTTPServer  # noqa: E402


_BROWSER = "chrome"
_TAB_ID = 17
_SEARCH_QUERY = "Alex"
_ALEX_02_LABEL = "Alex Fixture — synthetic contact 02"
_DRAFT_TEXT = "Synthetic workflow message 6c5f"


class SyntheticChatBrowserMCP:
    """Deterministic browser-tool transport whose actions update the real local receiver."""

    def __init__(self, server: SyntheticChatHTTPServer) -> None:
        host, port = server.server_address[:2]
        if host != "127.0.0.1":
            raise AssertionError("synthetic chat integration must remain loopback-only")
        self.address = (host, port)
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self.action_targets: list[tuple[str, str]] = []
        self.mutation_paths: list[str] = []
        self.selected_thread_ids: list[str] = []
        self.draft_receipts: list[dict[str, Any]] = []
        self.send_receipts: list[dict[str, Any]] = []
        self.send_action_count = 0
        self._next_ref = 1
        self._current_refs: dict[str, tuple[str, str | None]] = {}

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        copied = dict(arguments)
        self.calls.append((name, copied, timeout))
        if name == "mac_browser_snapshot":
            return self._snapshot(copied)
        if name == "mac_browser_action":
            return self._action(copied)
        raise AssertionError("unexpected browser tool")

    def _snapshot(self, arguments: Mapping[str, Any]) -> Mapping[str, Any]:
        self._check_target(arguments)
        state = self._request("GET", "/api/state")
        self._current_refs = {}
        items = [
            # The page marks these native controls with aria-label; the browser
            # extension exposes input[type=search] as role "search" and textarea
            # as role "textbox".
            self._item("search", "Search", "search"),
            self._item("textbox", "Message", "composer"),
            self._item("button", "Send synthetic message", "send"),
        ]
        for result in state["search_results"]:
            label = f"{result['name']} — {result['detail']}"
            items.append(self._item("button", label, "thread", result["id"]))
        return {
            "isError": False,
            "structuredContent": {
                "browser": _BROWSER,
                "source": "chrome-web-extension",
                "connected": True,
                "user_action_required": False,
                "busy": False,
                "owner_active": False,
                "tab_id": _TAB_ID,
                "url": f"http://{self.address[0]}:{self.address[1]}/",
                "title": "Synthetic Chat Fixture",
                "items": items,
                "truncated": False,
                "message": "Synthetic chat snapshot.",
            },
            "content": [],
        }

    def _item(
        self,
        role: str,
        text: str,
        target: str,
        target_id: str | None = None,
    ) -> dict[str, str]:
        ref = f"mc-{self._next_ref:032x}"
        self._next_ref += 1
        self._current_refs[ref] = (target, target_id)
        return {"role": role, "text": text, "ref": ref}

    def _action(self, arguments: Mapping[str, Any]) -> Mapping[str, Any]:
        self._check_target(arguments)
        action = arguments.get("action")
        ref = arguments.get("ref")
        target = self._current_refs.pop(ref, None)
        if target is None:
            raise AssertionError("browser action did not use a ref from the latest snapshot")

        kind, target_id = target
        self.action_targets.append((action, kind))
        if action == "fill_text" and kind == "search":
            if arguments.get("text") != _SEARCH_QUERY:
                raise AssertionError("unexpected synthetic search query")
            self._request("POST", "/api/search", {"query": arguments["text"]})
            self.mutation_paths.append("/api/search")
        elif action == "click" and kind == "thread" and target_id is not None:
            receipt = self._request("POST", "/api/select", {"thread_id": target_id})
            self.mutation_paths.append("/api/select")
            self.selected_thread_ids.append(receipt["selected_thread_id"])
        elif action == "fill_text" and kind == "composer":
            receipt = self._request("POST", "/api/draft", {"text": arguments.get("text")})
            self.mutation_paths.append("/api/draft")
            self.draft_receipts.append(receipt)
        elif action == "click" and kind == "send":
            state = self._request("GET", "/api/state")
            if state["selected_thread_id"] != "alex-02" or state["composer_text"] != _DRAFT_TEXT:
                raise AssertionError("send was attempted before the exact selection and draft were received")
            self.send_action_count += 1
            receipt = self._request("POST", "/api/send", {"text": state["composer_text"]})
            self.mutation_paths.append("/api/send")
            self.send_receipts.append(receipt)
        else:
            raise AssertionError("unexpected synthetic browser action")

        return {
            "isError": False,
            "structuredContent": {
                "browser": _BROWSER,
                "connected": True,
                "user_action_required": False,
                "busy": False,
                "tab_id": _TAB_ID,
                "action": action,
                "delivered": True,
                "outcome_unknown": False,
                "verified": False,
                "message": "Synthetic receiver accepted one local action.",
            },
            "content": [],
        }

    @staticmethod
    def _check_target(arguments: Mapping[str, Any]) -> None:
        if arguments.get("browser") != _BROWSER or arguments.get("tab_id") != _TAB_ID:
            raise AssertionError("workflow target changed")

    def _request(
        self,
        method: str,
        path: str,
        payload: Mapping[str, Any] | None = None,
    ) -> dict[str, Any]:
        host, port = self.address
        connection = http.client.HTTPConnection(host, port, timeout=3)
        body = json.dumps(payload).encode("utf-8") if payload is not None else None
        try:
            connection.request(
                method,
                path,
                body=body,
                headers={"Content-Type": "application/json"} if body is not None else {},
            )
            response = connection.getresponse()
            response_body = response.read()
            if response.status != 200:
                raise AssertionError("synthetic chat receiver rejected a local API request")
            decoded = json.loads(response_body)
            if not isinstance(decoded, dict):
                raise AssertionError("synthetic chat receiver returned a non-object response")
            return decoded
        finally:
            connection.close()


class SyntheticChatWorkflowIntegrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.server = SyntheticChatHTTPServer(("127.0.0.1", 0))
        self.server.state.reset(search_delay_ms=0)
        self.server_thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.server_thread.start()
        self.browser_mcp = SyntheticChatBrowserMCP(self.server)

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.server_thread.join(timeout=3)
        self.assertFalse(self.server_thread.is_alive(), "synthetic chat receiver did not stop")

    def test_production_workflow_selects_drafts_and_sends_to_exact_receiver_once(self) -> None:
        page = HTML_PATH.read_text(encoding="utf-8")
        self.assertIn('aria-label="Search"', page)
        self.assertIn('aria-label="Message"', page)

        runner = BrowserWorkflowRunner(self.browser_mcp)
        runner.register(BrowserWorkflow(
            "synthetic_chat_send",
            _BROWSER,
            _TAB_ID,
            (
                WorkflowStep.act(
                    "search",
                    role="search",
                    label="Search",
                    action="fill_text",
                    text=_SEARCH_QUERY,
                ),
                WorkflowStep.wait_for_locator(
                    "second_alex_result_visible",
                    role="button",
                    label=_ALEX_02_LABEL,
                    timeout_ms=1_000,
                    poll_interval_ms=25,
                ),
                WorkflowStep.act(
                    "select_alex_02",
                    role="button",
                    label=_ALEX_02_LABEL,
                    action="click",
                ),
                WorkflowStep.act(
                    "draft_message",
                    role="textbox",
                    label="Message",
                    action="fill_text",
                    text=_DRAFT_TEXT,
                ),
                WorkflowStep.act(
                    "send_message",
                    role="button",
                    label="Send synthetic message",
                    action="click",
                ),
            ),
        ))

        result = runner.run("synthetic_chat_send").as_dict()

        self.assertEqual(result["state"], "completed")
        self.assertIsNone(result["stop_reason"])
        self.assertEqual(result["steps"][1]["state"], "observed")
        self.assertEqual(result["steps"][1]["match_count"], 1)
        self.assertEqual(self.browser_mcp.selected_thread_ids, ["alex-02"])
        self.assertEqual(len(self.browser_mcp.draft_receipts), 1)
        self.assertEqual(self.browser_mcp.draft_receipts[0]["selected_thread_id"], "alex-02")
        self.assertEqual(self.browser_mcp.draft_receipts[0]["composer_text"], _DRAFT_TEXT)
        self.assertEqual(self.browser_mcp.action_targets, [
            ("fill_text", "search"),
            ("click", "thread"),
            ("fill_text", "composer"),
            ("click", "send"),
        ])
        self.assertEqual(self.browser_mcp.mutation_paths, [
            "/api/search", "/api/select", "/api/draft", "/api/send",
        ])
        self.assertEqual(self.browser_mcp.send_action_count, 1)
        self.assertEqual(len(self.browser_mcp.send_receipts), 1)

        receiver_state = self.browser_mcp._request("GET", "/api/state")
        self.assertEqual(receiver_state["selected_thread_id"], "alex-02")
        self.assertEqual(receiver_state["composer_text"], "")
        self.assertEqual(receiver_state["send_count"], 1)
        self.assertEqual(receiver_state["event_counters"], {
            "search": 1, "click": 1, "type": 1, "send": 1, "total": 4,
        })
        self.assertEqual(receiver_state["messages"], [{
            "thread_id": "alex-02", "text": _DRAFT_TEXT,
        }])

        serialized_result = json.dumps(result, sort_keys=True)
        self.assertNotIn(_DRAFT_TEXT, serialized_result)
        self.assertNotIn("Alex Fixture", serialized_result)


if __name__ == "__main__":
    unittest.main(verbosity=2)
