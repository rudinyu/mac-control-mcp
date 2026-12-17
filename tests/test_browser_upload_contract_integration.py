"""Local component-integration contract for browser upload handoff.

The browser extension runs only against its Node synthetic DOM fixture. The
production browser workflow receives synthetic MCP replies; the one multipart
submit is sent to the real loopback-only upload receiver.
No browser, GUI, native chooser, screenshot geometry, or provider is used.
"""

from __future__ import annotations

import hashlib
import http.client
import json
import subprocess
import sys
import unittest
from pathlib import Path
from typing import Any, Mapping


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from clients.maccontrol_browser_workflow import (  # noqa: E402
    BrowserWorkflow,
    BrowserWorkflowRunner,
    WorkflowStep,
)
from synthetic_upload_receiver import SyntheticUploadReceiver  # noqa: E402


_BROWSER = "chrome"
_TAB_ID = 17
_FILE_LABEL = "Choose a test file"
_SUBMIT_LABEL = "Upload"
_MULTIPART_BOUNDARY = "browser-upload-contract-boundary"
_SYNTHETIC_FILENAME = "synthetic-fixture.bin"
_SYNTHETIC_PATH = "/private/tmp/browser-upload-fixture.bin"
_SYNTHETIC_PAYLOAD = b"synthetic-browser-upload-contract-payload"


def _multipart_body() -> bytes:
    return b"".join(
        (
            f"--{_MULTIPART_BOUNDARY}\r\n".encode("ascii"),
            f'Content-Disposition: form-data; name="file"; filename="{_SYNTHETIC_FILENAME}"\r\n'.encode("ascii"),
            b"Content-Type: application/octet-stream\r\n\r\n",
            _SYNTHETIC_PAYLOAD,
            b"\r\n",
            f"--{_MULTIPART_BOUNDARY}--\r\n".encode("ascii"),
        )
    )


class SyntheticBrowserMCP:
    """Synthetic browser contract that submits only to a real local receiver."""

    def __init__(self, receiver: SyntheticUploadReceiver) -> None:
        self.receiver = receiver
        self.file_selected = False
        self.calls: list[tuple[str, dict[str, Any], float]] = []
        self._next_ref = 1
        self._current_refs: dict[str, str] = {}
        self.file_input_click_calls = 0
        self.submit_action_calls = 0
        self.multipart_request_attempts = 0
        self.submit_without_selection = False
        self.lose_submit_response = False
        self.last_receiver_summary: dict[str, Any] | None = None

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
        if arguments.get("browser") != _BROWSER or arguments.get("tab_id") != _TAB_ID:
            raise AssertionError("snapshot target changed")
        file_ref = self._new_ref()
        submit_ref = self._new_ref()
        self._current_refs = {file_ref: "file", submit_ref: "submit"}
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
                "url": "http://127.0.0.1/synthetic-upload-form",
                "title": "Synthetic upload form",
                "items": [
                    {
                        "role": "file",
                        "text": _FILE_LABEL,
                        "tag": "input",
                        "type": "file",
                        "disabled": False,
                        "file_selected": self.file_selected,
                        "ref": file_ref,
                    },
                    {
                        "role": "button",
                        "text": _SUBMIT_LABEL,
                        "tag": "button",
                        "disabled": False,
                        "ref": submit_ref,
                    },
                ],
                "truncated": False,
                "message": "Synthetic browser snapshot.",
            },
            "content": [],
        }

    def _action(self, arguments: Mapping[str, Any]) -> Mapping[str, Any]:
        if (arguments.get("browser") != _BROWSER or arguments.get("tab_id") != _TAB_ID or
                arguments.get("action") != "click"):
            raise AssertionError("unexpected browser action")
        target = self._current_refs.get(arguments.get("ref"))
        if target is None:
            raise AssertionError("action did not use a ref from the latest snapshot")
        if target == "file":
            self.file_input_click_calls += 1
            # Mirror the refusal contract asserted by the Node DOM fixture.
            return self._action_response(
                delivered=False,
                outcome_unknown=False,
                fallback="computer_use_visual",
                message="File input click refused before dispatch.",
            )

        self.submit_action_calls += 1
        if self.file_selected is not True:
            self.submit_without_selection = True
            return self._action_response(
                delivered=False,
                outcome_unknown=False,
                message="Submit blocked by synthetic fixture.",
            )

        self._post_one_multipart_request()
        if self.lose_submit_response:
            # Model a response loss after the receiver accepted the single POST.
            raise TimeoutError("synthetic submit response loss")
        return self._action_response(
            delivered=True,
            outcome_unknown=False,
            message="Synthetic submit action dispatched.",
        )

    def _post_one_multipart_request(self) -> None:
        host, port = self.receiver.address
        if host != "127.0.0.1":
            raise AssertionError("synthetic receiver must remain loopback-only")
        body = _multipart_body()
        self.multipart_request_attempts += 1
        connection = http.client.HTTPConnection(host, port, timeout=3)
        try:
            connection.request(
                "POST",
                f"/{self.receiver.token}",
                body=body,
                headers={
                    "Content-Type": f'multipart/form-data; boundary="{_MULTIPART_BOUNDARY}"',
                    "Content-Length": str(len(body)),
                },
            )
            response = connection.getresponse()
            response_body = response.read()
            summary = json.loads(response_body)
            if response.status != 200 or summary.get("accepted") is not True:
                raise AssertionError("synthetic receiver rejected the single upload request")
            self.last_receiver_summary = {
                "accepted": summary["accepted"],
                "count": summary["count"],
                "byte_count": summary["byte_count"],
                "sha256": summary["sha256"],
            }
        finally:
            connection.close()

    def _action_response(
        self,
        *,
        delivered: bool,
        outcome_unknown: bool,
        message: str,
        fallback: str | None = None,
    ) -> Mapping[str, Any]:
        evidence: dict[str, Any] = {
            "browser": _BROWSER,
            "connected": True,
            "user_action_required": False,
            "busy": False,
            "tab_id": _TAB_ID,
            "action": "click",
            "delivered": delivered,
            "outcome_unknown": outcome_unknown,
            "verified": False,
            "message": message,
        }
        if fallback is not None:
            evidence["fallback"] = fallback
        return {"isError": False, "structuredContent": evidence, "content": []}

    def _new_ref(self) -> str:
        value = f"mc-{self._next_ref:032x}"
        self._next_ref += 1
        return value


def _runner(browser_mcp: SyntheticBrowserMCP) -> BrowserWorkflowRunner:
    runner = BrowserWorkflowRunner(browser_mcp)
    runner.register(BrowserWorkflow(
        "file_handoff",
        _BROWSER,
        _TAB_ID,
        (WorkflowStep.act("file_click", role="file", label=_FILE_LABEL, action="click"),),
    ))
    runner.register(BrowserWorkflow(
        "submit_upload",
        _BROWSER,
        _TAB_ID,
        (WorkflowStep.act("submit", role="button", label=_SUBMIT_LABEL, action="click"),),
    ))
    return runner


def _fresh_file_selection(browser_mcp: SyntheticBrowserMCP) -> bool:
    response = browser_mcp(
        "mac_browser_snapshot",
        {"browser": _BROWSER, "tab_id": _TAB_ID},
        timeout=3.0,
    )
    evidence = response.get("structuredContent")
    if not isinstance(evidence, Mapping):
        raise AssertionError("fresh browser snapshot is unavailable")
    if (response.get("isError") is not False or evidence.get("browser") != _BROWSER or
            evidence.get("tab_id") != _TAB_ID):
        raise AssertionError("fresh snapshot target or status was invalid")
    matches = [
        item for item in evidence.get("items", [])
        if isinstance(item, Mapping) and item.get("role") == "file" and item.get("text") == _FILE_LABEL
    ]
    if len(matches) != 1 or type(matches[0].get("file_selected")) is not bool:
        raise AssertionError("fresh snapshot did not return one exact boolean file_selected value")
    return matches[0]["file_selected"]


def _submit_if_selected(
    runner: BrowserWorkflowRunner,
    browser_mcp: SyntheticBrowserMCP,
) -> dict[str, Any] | None:
    """Model the caller gate; no submit runs without fresh exact true evidence."""

    if _fresh_file_selection(browser_mcp) is not True:
        return None
    return runner.run("submit_upload").as_dict()


class BrowserUploadContractIntegrationTests(unittest.TestCase):
    def assert_existing_dom_fixture_refuses_file_input_before_dispatch(self) -> None:
        completed = subprocess.run(
            ["node", str(ROOT / "tests/browser_content_fixture.js")],
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("browser content fixture passed", completed.stdout)

    def test_handoff_selection_and_single_submit_reach_only_the_local_receiver(self) -> None:
        self.assert_existing_dom_fixture_refuses_file_input_before_dispatch()
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            runner = _runner(browser_mcp)

            handoff = runner.run("file_handoff").as_dict()
            self.assertEqual(handoff["state"], "stopped")
            self.assertEqual(handoff["stop_reason"], "visual_fallback_required")
            self.assertEqual(handoff["steps"][0]["state"], "visual_fallback_required")
            self.assertEqual(handoff["steps"][0]["fallback"], "computer_use_visual")
            self.assertEqual(browser_mcp.file_input_click_calls, 1)

            # The fixture publishes an external selection outcome explicitly;
            # it does not infer one from an unmodeled GUI or chooser action.
            browser_mcp.file_selected = True
            submit = _submit_if_selected(runner, browser_mcp)

            self.assertIsNotNone(submit)
            assert submit is not None
            self.assertEqual(submit["state"], "completed")
            self.assertEqual(submit["steps"][0]["state"], "dispatched_unverified")
            self.assertEqual(browser_mcp.submit_action_calls, 1)
            self.assertFalse(browser_mcp.submit_without_selection)
            self.assertEqual(browser_mcp.multipart_request_attempts, 1)
            self.assertIs(receiver.result["accepted"], True)
            self.assertEqual(receiver.result["count"], 1)
            self.assertEqual(receiver.result["byte_count"], len(_SYNTHETIC_PAYLOAD))
            self.assertEqual(receiver.result["sha256"], hashlib.sha256(_SYNTHETIC_PAYLOAD).hexdigest())

            serialized = json.dumps({
                "handoff": handoff,
                "submit": submit,
                "receiver": receiver.result,
                "browser_calls": [(name, args) for name, args, _ in browser_mcp.calls],
                "receiver_summary": browser_mcp.last_receiver_summary,
            }, sort_keys=True)
            for secret in (_SYNTHETIC_FILENAME, _SYNTHETIC_PATH, _SYNTHETIC_PAYLOAD.decode("ascii")):
                self.assertNotIn(secret, serialized)

    def test_cancelled_or_false_selection_produces_no_submit_or_receiver_request(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            runner = _runner(browser_mcp)

            handoff = runner.run("file_handoff").as_dict()
            self.assertEqual(handoff["state"], "stopped")
            self.assertEqual(handoff["stop_reason"], "visual_fallback_required")
            self.assertIs(_fresh_file_selection(browser_mcp), False)

            submit = _submit_if_selected(runner, browser_mcp)
            self.assertIsNone(submit)
            self.assertEqual(browser_mcp.submit_action_calls, 0)
            self.assertEqual(browser_mcp.multipart_request_attempts, 0)

            # Cancellation here is caller-side workflow cancellation, not a
            # native chooser cancellation; selection state remains synthetic.
            browser_mcp.file_selected = True
            self.assertIs(_fresh_file_selection(browser_mcp), True)
            cancelled = runner.run("submit_upload", cancelled=lambda: True).as_dict()
            self.assertEqual(cancelled["state"], "stopped")
            self.assertEqual(cancelled["stop_reason"], "cancelled")
            self.assertEqual(browser_mcp.submit_action_calls, 0)
            self.assertEqual(browser_mcp.multipart_request_attempts, 0)
            self.assertEqual(receiver.result["count"], 0)

    def test_unknown_submit_response_stops_without_retry_after_receiver_accepts(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            browser_mcp.file_selected = True
            browser_mcp.lose_submit_response = True
            runner = _runner(browser_mcp)

            self.assertIs(_fresh_file_selection(browser_mcp), True)
            result = runner.run("submit_upload").as_dict()

            self.assertEqual(result["state"], "stopped")
            self.assertEqual(result["stop_reason"], "outcome_unknown")
            self.assertEqual(result["steps"][0]["state"], "outcome_unknown")
            self.assertEqual(browser_mcp.submit_action_calls, 1)
            self.assertEqual(browser_mcp.multipart_request_attempts, 1)
            self.assertEqual(receiver.result["count"], 1)
            serialized = json.dumps({
                "result": result,
                "receiver": receiver.result,
                "calls": [(name, args) for name, args, _ in browser_mcp.calls],
                "receiver_summary": browser_mcp.last_receiver_summary,
            }, sort_keys=True)
            for secret in (_SYNTHETIC_FILENAME, _SYNTHETIC_PATH, _SYNTHETIC_PAYLOAD.decode("ascii")):
                self.assertNotIn(secret, serialized)


if __name__ == "__main__":
    unittest.main(verbosity=2)
