"""Local component-integration contract for browser upload handoff.

The browser extension runs only against its Node synthetic DOM fixture. The
production browser workflow receives synthetic MCP replies; the one multipart
submit is sent to the real loopback-only upload receiver.
No browser, GUI, native chooser, screenshot geometry, or provider is used.
"""

from __future__ import annotations

import asyncio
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
    Locator,
    WorkflowStep,
    run_browser_upload_open_panel_workflow,
    run_browser_upload_open_panel_workflow_async,
)
from clients.maccontrol_native_app_workflow import (  # noqa: E402
    ACTION_TOOL as NATIVE_ACTION_TOOL,
    DIALOG_INSPECT_TOOL,
    UI_TREE_TOOL,
    WINDOW_TOOL,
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
_NATIVE_APP = "Synthetic Upload App"
_OWNER_WINDOW_REF = "owner01.1"
_OWNER_WINDOW_REF_AFTER_ACTION = "owner02.5"
_PANEL_CONFIRM_LABEL = "Open"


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
        self.selection_after_panel_confirmation: tuple[bool, ...] | None = None
        self._selection_snapshot_index = 0

    def native_panel_confirmed(self) -> None:
        self._selection_snapshot_index = 0

    def _file_selected_for_snapshot(self) -> bool:
        states = self.selection_after_panel_confirmation
        if states:
            state = states[min(self._selection_snapshot_index, len(states) - 1)]
            self._selection_snapshot_index += 1
            self.file_selected = state
        return self.file_selected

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
        file_selected = self._file_selected_for_snapshot()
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
                        "file_selected": file_selected,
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


class SyntheticNativePanelMCP:
    """Bounded native-panel response fixture that publishes selection on confirm."""

    def __init__(
        self,
        browser_mcp: SyntheticBrowserMCP,
        *,
        selected_basename: str = _SYNTHETIC_FILENAME,
        confirm_label: str = _PANEL_CONFIRM_LABEL,
    ) -> None:
        self.browser_mcp = browser_mcp
        self.selected_basename = selected_basename
        self.confirm_label = confirm_label
        self.panel_open = True
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        copied = dict(arguments)
        self.calls.append((name, copied, timeout))
        # As in the Helper, the confirmation makes the panel owner's first ref stale.
        owner_ref = _OWNER_WINDOW_REF if self.panel_open else _OWNER_WINDOW_REF_AFTER_ACTION
        if name == WINDOW_TOOL:
            return self._reply({"windows": [{
                "app": _NATIVE_APP, "bundle_id": "org.example.synthetic-upload",
                "pid": 501, "window_id": 4242, "ref": owner_ref,
            }], "complete": True})
        if name == DIALOG_INSPECT_TOOL:
            if copied.get("owner_window_ref") != owner_ref:
                raise AssertionError("stale owner window ref")
            return self._dialog_inspect()
        if name == UI_TREE_TOOL:
            return self._ui_tree()
        if name == NATIVE_ACTION_TOOL:
            if copied.get("app") != _NATIVE_APP or copied.get("action") != "press":
                raise AssertionError("unexpected native-panel action")
            if not self.panel_open:
                raise AssertionError("native panel was confirmed more than once")
            self.panel_open = False
            self.browser_mcp.native_panel_confirmed()
            return self._reply({"delivered": True})
        raise AssertionError("unexpected native-panel MCP tool")

    def _dialog_inspect(self) -> Mapping[str, Any]:
        open_now = self.panel_open
        data = {
            "status": "found" if open_now else "none",
            "surface_kind": "sheet" if open_now else "none",
            "panel_kind": "open_panel" if open_now else "none",
            "owner_match": True if open_now else False,
            "selected_filenames_status": "found" if open_now else "not_requested",
            "selected_filenames": [self.selected_basename] if open_now else [],
            "save_target_filename_status": "not_applicable" if open_now else "not_requested",
            "save_target_filename": None,
        }
        return self._reply(data)

    def _ui_tree(self) -> Mapping[str, Any]:
        return self._reply({
                "app": _NATIVE_APP,
                "bundle_id": "org.example.synthetic-upload",
                "snapshot": "owner01",
                "root": _OWNER_WINDOW_REF,
                "tree": {
                    "role": "AXWindow",
                    "ref": _OWNER_WINDOW_REF,
                    "children": [{
                        "role": "AXSheet",
                        "ref": "owner01.2",
                        "actions": ["cancel"],
                        "children": [{
                            "role": "AXButton",
                            "title": self.confirm_label,
                            "description": "",
                            "actions": ["press"],
                            "ref": "owner01.3",
                        }],
                    }],
                },
                "complete": True,
                "truncated": False,
                "stopped_by": None,
                "elements_read": 3,
                "unanswered": 0,
            })

    @staticmethod
    def _reply(data: Mapping[str, Any]) -> Mapping[str, Any]:
        return {
            "isError": False,
            "structuredContent": data,
            "content": [{"type": "text", "text": json.dumps(data, separators=(",", ":"))}],
        }


class SyntheticUploadCompositionTransport:
    """One transport object routes panel and browser tools in one synthetic session."""

    def __init__(self, browser_mcp: SyntheticBrowserMCP, *, selected_basename: str = _SYNTHETIC_FILENAME) -> None:
        self.browser_mcp = browser_mcp
        self.native_panel = SyntheticNativePanelMCP(
            browser_mcp,
            selected_basename=selected_basename,
        )
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        copied = dict(arguments)
        self.calls.append((name, copied, timeout))
        if name in {DIALOG_INSPECT_TOOL, UI_TREE_TOOL, NATIVE_ACTION_TOOL, WINDOW_TOOL}:
            return self.native_panel(name, copied, timeout=timeout)
        return self.browser_mcp(name, copied, timeout=timeout)


class SyntheticAsyncUploadCompositionTransport(SyntheticUploadCompositionTransport):
    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float,
    ) -> Mapping[str, Any]:
        return super().__call__(name, arguments, timeout=timeout)


class SyntheticReceiverReceiptObserver:
    def __init__(self, *, result: Any = True, error: Exception | None = None) -> None:
        self.result = result
        self.error = error
        self.calls = 0

    def __call__(self) -> Any:
        self.calls += 1
        if self.error is not None:
            raise self.error
        return self.result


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
        (WorkflowStep.act(
            "submit", role="button", label=_SUBMIT_LABEL, action="click",
            require_file_selected=Locator("file", _FILE_LABEL),
        ),),
    ))
    return runner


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
            call_count_before_submit = len(browser_mcp.calls)
            submit = runner.run("submit_upload").as_dict()
            submit_tool_calls = browser_mcp.calls[call_count_before_submit:]
            self.assertEqual(submit["state"], "completed")
            self.assertEqual(submit["steps"][0]["state"], "dispatched_unverified")
            self.assertEqual([name for name, _, _ in submit_tool_calls], [
                "mac_browser_snapshot", "mac_browser_action",
            ])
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
            call_count_before_submit = len(browser_mcp.calls)
            submit = runner.run("submit_upload").as_dict()
            submit_tool_calls = browser_mcp.calls[call_count_before_submit:]
            self.assertEqual(submit["state"], "stopped")
            self.assertEqual(submit["stop_reason"], "file_selection_unconfirmed")
            self.assertEqual(submit["steps"][0]["state"], "file_selection_unconfirmed")
            self.assertEqual([name for name, _, _ in submit_tool_calls], ["mac_browser_snapshot"])
            self.assertEqual(browser_mcp.submit_action_calls, 0)
            self.assertEqual(browser_mcp.multipart_request_attempts, 0)

            # Cancellation here is caller-side workflow cancellation, not a
            # native chooser cancellation; selection state remains synthetic.
            browser_mcp.file_selected = True
            call_count_before_cancel = len(browser_mcp.calls)
            cancelled = runner.run("submit_upload", cancelled=lambda: True).as_dict()
            self.assertEqual(cancelled["state"], "stopped")
            self.assertEqual(cancelled["stop_reason"], "cancelled")
            self.assertEqual(browser_mcp.submit_action_calls, 0)
            self.assertEqual(browser_mcp.multipart_request_attempts, 0)
            self.assertEqual(len(browser_mcp.calls), call_count_before_cancel)
            self.assertEqual(receiver.result["count"], 0)

    def test_unknown_submit_response_stops_without_retry_after_receiver_accepts(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            browser_mcp.file_selected = True
            browser_mcp.lose_submit_response = True
            runner = _runner(browser_mcp)
            call_count_before_submit = len(browser_mcp.calls)
            result = runner.run("submit_upload").as_dict()
            submit_tool_calls = browser_mcp.calls[call_count_before_submit:]

            self.assertEqual(result["state"], "stopped")
            self.assertEqual(result["stop_reason"], "outcome_unknown")
            self.assertEqual(result["steps"][0]["state"], "outcome_unknown")
            self.assertEqual(browser_mcp.submit_action_calls, 1)
            self.assertEqual(browser_mcp.multipart_request_attempts, 1)
            self.assertEqual([name for name, _, _ in submit_tool_calls], [
                "mac_browser_snapshot", "mac_browser_action",
            ])
            self.assertEqual(receiver.result["count"], 1)
            serialized = json.dumps({
                "result": result,
                "receiver": receiver.result,
                "calls": [(name, args) for name, args, _ in browser_mcp.calls],
                "receiver_summary": browser_mcp.last_receiver_summary,
            }, sort_keys=True)
            for secret in (_SYNTHETIC_FILENAME, _SYNTHETIC_PATH, _SYNTHETIC_PAYLOAD.decode("ascii")):
                self.assertNotIn(secret, serialized)

    def _run_composed(
        self,
        transport: Any,
        receiver_observer: Any,
        *,
        cancelled: Any = None,
    ):
        return run_browser_upload_open_panel_workflow(
            transport,
            browser=_BROWSER,
            tab_id=_TAB_ID,
            file_input_locator=Locator("file", _FILE_LABEL),
            submit_locator=Locator("button", _SUBMIT_LABEL),
            app=_NATIVE_APP,
            owner_window_ref=_OWNER_WINDOW_REF,
            expected_basename=_SYNTHETIC_FILENAME,
            confirm_button_label=_PANEL_CONFIRM_LABEL,
            receiver_observer=receiver_observer,
            selection_timeout_ms=1,
            submit_timeout_ms=1_000,
            request_timeout_seconds=1.0,
            cancelled=cancelled,
        )

    def test_composed_open_panel_receipt_and_single_submit_reach_local_receiver(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            browser_mcp.selection_after_panel_confirmation = (True, True)
            transport = SyntheticUploadCompositionTransport(browser_mcp)
            receipt = SyntheticReceiverReceiptObserver(result=True)

            result = self._run_composed(transport, receipt).as_dict()

            self.assertEqual(result, {
                "panel_status": "verified",
                "selection_status": "verified",
                "submit_status": "dispatched",
                "receiver_status": "verified",
            })
            self.assertEqual(receipt.calls, 1)
            self.assertEqual(browser_mcp.submit_action_calls, 1)
            self.assertEqual(browser_mcp.multipart_request_attempts, 1)
            self.assertIs(receiver.result["accepted"], True)
            self.assertEqual(receiver.result["count"], 1)
            self.assertEqual(receiver.result["byte_count"], len(_SYNTHETIC_PAYLOAD))
            self.assertEqual(browser_mcp.last_receiver_summary["sha256"],
                             hashlib.sha256(_SYNTHETIC_PAYLOAD).hexdigest())
            self.assertEqual(sum(name == NATIVE_ACTION_TOOL for name, _, _ in transport.calls), 1)
            self.assertEqual(sum(name == "mac_browser_snapshot" for name, _, _ in transport.calls), 2)
            self.assertEqual(sum(name == "mac_browser_action" for name, _, _ in transport.calls), 1)

            serialized = json.dumps({
                "result": result,
                "browser_calls": [(name, args) for name, args, _ in browser_mcp.calls],
                "composed_calls": [(name, args) for name, args, _ in transport.calls],
                "receiver_summary": browser_mcp.last_receiver_summary,
            }, sort_keys=True)
            for secret in (_SYNTHETIC_FILENAME, _SYNTHETIC_PATH, _SYNTHETIC_PAYLOAD.decode("ascii")):
                self.assertNotIn(secret, serialized)

    def test_composed_cancellation_and_panel_mismatch_do_not_reach_receiver(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            browser_mcp.selection_after_panel_confirmation = (True, True)
            transport = SyntheticUploadCompositionTransport(browser_mcp)
            receipt = SyntheticReceiverReceiptObserver(result=True)

            cancelled = self._run_composed(transport, receipt, cancelled=lambda: True).as_dict()

            self.assertEqual(cancelled["panel_status"], "cancelled")
            self.assertEqual(cancelled["selection_status"], "not_checked")
            self.assertEqual(cancelled["submit_status"], "not_attempted")
            self.assertEqual(cancelled["receiver_status"], "not_observed")
            self.assertEqual(transport.calls, [])
            self.assertEqual(receipt.calls, 0)
            self.assertEqual(browser_mcp.multipart_request_attempts, 0)

            mismatch_transport = SyntheticUploadCompositionTransport(
                browser_mcp,
                selected_basename="other-synthetic-file.bin",
            )
            mismatch = self._run_composed(mismatch_transport, receipt).as_dict()

            self.assertEqual(mismatch["panel_status"], "needs_review")
            self.assertEqual(mismatch["selection_status"], "not_checked")
            self.assertEqual(mismatch["submit_status"], "not_attempted")
            self.assertEqual(mismatch["receiver_status"], "not_observed")
            self.assertEqual(browser_mcp.submit_action_calls, 0)
            self.assertEqual(browser_mcp.multipart_request_attempts, 0)
            self.assertEqual(receipt.calls, 0)
            self.assertEqual(receiver.result["count"], 0)
            self.assertEqual(sum(name == "mac_browser_snapshot" for name, _, _ in mismatch_transport.calls), 0)

    def test_composed_false_selection_and_fresh_submit_gate_block_receiver(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            for selection_states, expected_snapshots in (((False,), 1), ((True, False), 2)):
                browser_mcp = SyntheticBrowserMCP(receiver)
                browser_mcp.selection_after_panel_confirmation = selection_states
                transport = SyntheticUploadCompositionTransport(browser_mcp)
                receipt = SyntheticReceiverReceiptObserver(result=True)

                result = self._run_composed(transport, receipt).as_dict()

                self.assertEqual(result["panel_status"], "verified")
                self.assertIn(result["selection_status"], {"not_confirmed", "verified"})
                self.assertEqual(result["submit_status"], "not_dispatched")
                self.assertEqual(result["receiver_status"], "not_observed")
                self.assertEqual(receipt.calls, 0)
                self.assertEqual(browser_mcp.submit_action_calls, 0)
                self.assertEqual(browser_mcp.multipart_request_attempts, 0)
                self.assertEqual(sum(name == "mac_browser_snapshot" for name, _, _ in transport.calls),
                                 expected_snapshots)
                self.assertEqual(receiver.result["count"], 0)

    def test_composed_response_loss_preserves_unknown_and_checks_receipt_once(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            browser_mcp.selection_after_panel_confirmation = (True, True)
            browser_mcp.lose_submit_response = True
            transport = SyntheticUploadCompositionTransport(browser_mcp)
            receipt = SyntheticReceiverReceiptObserver(result=True)

            result = self._run_composed(transport, receipt).as_dict()

            self.assertEqual(result["submit_status"], "outcome_unknown")
            self.assertEqual(result["receiver_status"], "verified")
            self.assertEqual(result["panel_status"], "verified")
            self.assertEqual(result["selection_status"], "verified")
            self.assertEqual(receipt.calls, 1)
            self.assertEqual(browser_mcp.submit_action_calls, 1)
            self.assertEqual(browser_mcp.multipart_request_attempts, 1)
            self.assertEqual(receiver.result["count"], 1)
            self.assertEqual(sum(name == "mac_browser_action" for name, _, _ in transport.calls), 1)

    def test_composed_receipt_observer_exception_is_private_and_strict(self) -> None:
        private_detail = "RECEIVER_CALLBACK_PRIVATE_DETAIL_SENTINEL"
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            browser_mcp.selection_after_panel_confirmation = (True, True)
            transport = SyntheticUploadCompositionTransport(browser_mcp)
            receipt = SyntheticReceiverReceiptObserver(error=RuntimeError(private_detail))

            result = self._run_composed(transport, receipt).as_dict()

            self.assertEqual(result["submit_status"], "dispatched")
            self.assertEqual(result["receiver_status"], "unknown")
            self.assertEqual(receipt.calls, 1)
            serialized = json.dumps(result, sort_keys=True)
            self.assertNotIn(private_detail, serialized)
            self.assertNotIn(_SYNTHETIC_FILENAME, serialized)
            self.assertNotIn(_SYNTHETIC_PATH, serialized)
            self.assertNotIn(_SYNTHETIC_PAYLOAD.decode("ascii"), serialized)
            self.assertEqual(receiver.result["count"], 1)

    def test_composed_async_workflow_has_sync_status_parity(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            browser_mcp.selection_after_panel_confirmation = (True, True)
            transport = SyntheticAsyncUploadCompositionTransport(browser_mcp)
            receipt_calls = [0]

            async def receiver_observer() -> bool:
                receipt_calls[0] += 1
                return True

            result = asyncio.run(run_browser_upload_open_panel_workflow_async(
                transport,
                browser=_BROWSER,
                tab_id=_TAB_ID,
                file_input_locator=Locator("file", _FILE_LABEL),
                submit_locator=Locator("button", _SUBMIT_LABEL),
                app=_NATIVE_APP,
                owner_window_ref=_OWNER_WINDOW_REF,
                expected_basename=_SYNTHETIC_FILENAME,
                confirm_button_label=_PANEL_CONFIRM_LABEL,
                receiver_observer=receiver_observer,
                selection_timeout_ms=1,
                submit_timeout_ms=1_000,
                request_timeout_seconds=1.0,
            )).as_dict()

            self.assertEqual(result, {
                "panel_status": "verified",
                "selection_status": "verified",
                "submit_status": "dispatched",
                "receiver_status": "verified",
            })
            self.assertEqual(receipt_calls[0], 1)
            self.assertEqual(browser_mcp.submit_action_calls, 1)
            self.assertEqual(browser_mcp.multipart_request_attempts, 1)
            self.assertEqual(receiver.result["count"], 1)

    def test_composed_async_unknown_submit_checks_false_receipt_once(self) -> None:
        with SyntheticUploadReceiver() as receiver:
            browser_mcp = SyntheticBrowserMCP(receiver)
            browser_mcp.selection_after_panel_confirmation = (True, True)
            browser_mcp.lose_submit_response = True
            transport = SyntheticAsyncUploadCompositionTransport(browser_mcp)
            receipt_calls = [0]

            async def receiver_observer() -> bool:
                receipt_calls[0] += 1
                return False

            result = asyncio.run(run_browser_upload_open_panel_workflow_async(
                transport,
                browser=_BROWSER,
                tab_id=_TAB_ID,
                file_input_locator=Locator("file", _FILE_LABEL),
                submit_locator=Locator("button", _SUBMIT_LABEL),
                app=_NATIVE_APP,
                owner_window_ref=_OWNER_WINDOW_REF,
                expected_basename=_SYNTHETIC_FILENAME,
                confirm_button_label=_PANEL_CONFIRM_LABEL,
                receiver_observer=receiver_observer,
                selection_timeout_ms=1,
                submit_timeout_ms=1_000,
                request_timeout_seconds=1.0,
            )).as_dict()

            self.assertEqual(result, {
                "panel_status": "verified",
                "selection_status": "verified",
                "submit_status": "outcome_unknown",
                "receiver_status": "not_confirmed",
            })
            self.assertEqual(receipt_calls[0], 1)
            self.assertEqual(browser_mcp.submit_action_calls, 1)
            self.assertEqual(browser_mcp.multipart_request_attempts, 1)
            self.assertEqual(receiver.result["count"], 1)
            self.assertEqual(sum(name == "mac_browser_action" for name, _, _ in transport.calls), 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
