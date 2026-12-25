"""Checks that the Helper asks through its client before an agent uses an app.

The client here is this test, so no window opens and no app is used: every answer it gives refuses the call.
The answers go to a temporary folder, never to the person's own approvals.
"""

import fcntl
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
import uuid

from protocol_environment import (TEST_STATE_VARIABLE, USER_HANDOFF_STATE_DIRECTORY, make_test_state,
                                  require_test_state_server)

if len(sys.argv) < 2:
    sys.exit("usage: test_app_approval_elicitation.py TEST_STATE_SERVER")
SERVER = require_test_state_server(sys.argv.pop(1))


# Every answer here refuses the call, so nothing about this browser is read and it need not be running.
STATUS = {"browser": "chrome", "tab_id": 1, "download_ref": "synthetic"}
WAIT = {"app": "com.apple.finder", "text": "synthetic text that is not there", "timeout_seconds": 0.5}


def host_apps():
    """Bundle IDs of the apps this test runs under, nearest first."""
    found, pid = [], os.getpid()
    while pid > 1:
        text = subprocess.run(["lsappinfo", "info", "-only", "bundleid", f"#{pid}"], capture_output=True, text=True).stdout
        if '="' in text:
            found.append(text.split('="')[1].split('"')[0])
        parent = subprocess.run(["ps", "-o", "ppid=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        pid = int(parent or 0)
    return found


class Client:
    def __init__(self, state, capabilities, delay=0.8, name="approval-test"):
        # Quicker refusals count as the client's own, not a person's.
        self.delay = delay
        self.process = subprocess.Popen(
            [SERVER], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1,
            env={**os.environ, "MACCONTROL_APPROVAL_PROMPTS": "client", TEST_STATE_VARIABLE: state},
        )
        self.next_id = 0
        self.questions = []
        self.while_open = None
        self.call("initialize", {"protocolVersion": "2025-11-25", "capabilities": capabilities,
                                 "clientInfo": {"name": name, "version": "1"}})

    def send(self, message):
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")

    def call(self, method, params, answer=None):
        self.next_id += 1
        self.send({"id": self.next_id, "method": method, "params": params})
        while True:
            message = json.loads(self.process.stdout.readline())
            if message.get("method") == "elicitation/create":
                self.questions.append(message["params"])
                # A ping while the question is open must still be answered, and an unknown reply ignored.
                self.send({"id": "ping", "method": "ping"})
                self.send({"id": "server-unknown", "result": {"action": "accept", "content": {"decision": "x"}}})
                if answer is None:
                    self.send({"method": "notifications/cancelled", "params": {"requestId": self.next_id}})
                else:
                    time.sleep(self.delay)
                    if self.while_open:
                        self.while_open()
                    self.send({"id": message["id"], "result": answer})
            elif message.get("method") == "notifications/cancelled" and answer is None:
                return message
            elif message.get("id") == self.next_id:
                return message

    def read(self, answer=None):
        # A pause does not refuse this read, so these tests also run during one.
        reply = self.call("tools/call", {"name": "mac_browser_download_status", "arguments": STATUS}, answer)
        return reply if answer is None else json.loads(reply["result"]["content"][0]["text"]).get("error")

    def close(self):
        self.process.stdin.close()
        self.process.wait(timeout=15)
        self.process.stdout.close()


class ApprovalElicitationTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.state = make_test_state(os.path.join(folder.name, "state"), always=[])
        self.client = Client(self.state, {"elicitation": {"form": {}}})
        self.addCleanup(self.client.close)

    def refuse(self, answer):
        error = self.client.read(answer)
        if not self.client.questions:
            self.skipTest(f"no app shows this test, or this Mac already has an answer: {error and error['code']}")
        self.assertEqual((error["code"], error["delivered"]), ("PERMISSION_DENIED", False))
        return error["message"]

    def test_the_question_offers_exact_choices_without_a_default(self):
        self.refuse({"action": "cancel"})
        question = self.client.questions[0]
        decision = question["requestedSchema"]["properties"]["decision"]
        self.assertIn(len(decision["enum"]), (2, 3))
        self.assertNotIn("default", decision)
        self.assertEqual(question["requestedSchema"]["required"], ["decision"])

    def test_closing_the_question_is_not_remembered(self):
        self.refuse({"action": "cancel"})
        self.refuse({"action": "cancel"})
        self.assertEqual(len(self.client.questions), 2)

    def test_declining_is_remembered_for_this_connection(self):
        self.assertIn("did not allow", self.refuse({"action": "decline"}))
        self.refuse({"action": "decline"})
        self.assertEqual(len(self.client.questions), 1)

    def test_an_unclear_answer_allows_nothing(self):
        for content in ({}, {"decision": "yes"}, {"decision": True}):
            self.refuse({"action": "accept", "content": content})

    def test_a_client_that_refuses_by_itself_is_not_the_person(self):
        self.client.delay = 0
        for action in ("decline", "cancel"):
            message = self.refuse({"action": action})
            self.assertNotIn("did not allow", message)
        # It is not asked again on this connection.
        self.assertEqual(len(self.client.questions), 1)

    def test_claude_desktop_is_not_asked_because_it_hides_the_question(self):
        if "com.anthropic.claudefordesktop" not in host_apps()[:1]:
            self.skipTest("this test does not run under Claude Desktop")
        self.refuse({"action": "cancel"})
        code = Client(self.state, {"elicitation": {"form": {}}}, name="claude-code")
        self.addCleanup(code.close)
        error = code.read({"action": "cancel"})
        self.assertEqual((error["code"], error["delivered"]), ("PERMISSION_DENIED", False))
        self.assertEqual(code.questions, [])

    def test_other_agents_cannot_use_the_app_that_shows_the_question(self):
        other = Client(self.state, {})
        self.addCleanup(other.close)
        seen = []

        # Reading is refused by the same check as input, and cannot do harm if the check is broken.
        def attack():
            for app in host_apps():
                reply = other.call("tools/call", {"name": "mac_wait", "arguments": {**WAIT, "app": app}}, {})
                seen.append(json.loads(reply["result"]["content"][0]["text"]).get("error") or {"message": "it was read"})

        attack()
        if any("input is paused" in error["message"] for error in seen):
            self.skipTest("agent input is paused, which refuses the other agent first")
        seen.clear()
        self.client.while_open = attack
        self.refuse({"action": "cancel"})
        blocked = [error for error in seen if "showing the user a question" in error["message"]]
        self.assertEqual(len(blocked), 1, seen)
        self.assertFalse(blocked[0]["delivered"])
        seen.clear()
        attack()
        self.assertFalse([error for error in seen if "showing the user a question" in error["message"]])

    def test_a_paused_read_does_not_ask(self):
        self.client.delay = 0
        # Pauses only the servers that use this test's folder. Like MacControl.app, it holds the input lock meanwhile.
        lock = os.open(os.path.join(self.state, "mac-control-input.lock"), os.O_RDWR | os.O_CREAT, 0o600)
        self.addCleanup(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        paused = os.path.join(self.state, USER_HANDOFF_STATE_DIRECTORY, "user-handoff-state")
        with open(os.open(paused, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as file:
            file.write(f"1\npaused\n{str(uuid.uuid4()).upper()}\n")

        def read(name, arguments):
            reply = self.client.call("tools/call", {"name": name, "arguments": arguments}, {"action": "cancel"})
            return json.loads(reply["result"]["content"][0]["text"]).get("error") or {}

        self.assertIn("input is paused", read("mac_find", {"app": "com.apple.finder", "role": "AXButton"}).get("message", ""))
        status = self.client.call("tools/call", {"name": "mac_status", "arguments": {}})["result"]
        self.assertIs(json.loads(status["content"][0]["text"])["input_paused"], True)
        # A wait says so at once too, instead of reporting after its whole time that nothing matched.
        started = time.monotonic()
        error = read("mac_wait", {**WAIT, "timeout_seconds": 10})
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual((error["code"], error["delivered"]), ("SETUP_PROBLEM", False))
        self.assertIn("input is paused", error["message"])
        self.assertEqual(self.client.questions, [])

    def test_an_outdated_ref_is_not_reported_as_a_missing_permission(self):
        # No app has these refs, so the calls reach nothing.
        calls = (
            ("mac_ax_action", {"ref": "zzzzzz.1", "action": "press"}),
            ("mac_ui_tree", {"root": "zzzzzz.1"}),
            ("mac_find", {"root": "zzzzzz.1", "role": "AXButton"}),
            ("mac_wait", {"root": "zzzzzz.1", "text": WAIT["text"], "timeout_seconds": 0.5}),
            ("mac_window", {"action": "restore", "window": "zzzzzz.1"}),
        )
        for name, arguments in calls:
            with self.subTest(name):
                reply = self.client.call("tools/call", {"name": name, "arguments": arguments}, {"action": "cancel"})
                error = json.loads(reply["result"]["content"][0]["text"])["error"]
                if "input is paused" in error["message"]:
                    self.skipTest("agent input is paused, which refuses the call first")
                self.assertEqual((error["delivered"], error["retry"]), (False, "refresh"))
                # After a pause, an action needs a fresh look first, which is said before the ref is checked.
                if name in ("mac_ax_action", "mac_window") and error["code"] == "STALE_SCREENSHOT":
                    continue
                self.assertEqual(error["code"], "STALE_REF")
                self.assertIn("Unknown or expired ref zzzzzz.1", error["message"])
        self.assertEqual(self.client.questions, [])

    def test_a_script_cannot_return_control(self):
        def call(name):
            reply = self.client.call("tools/call", {"name": name, "arguments": {}},
                                     {"action": "accept", "content": {"decision": "Return Control"}})
            return json.loads(reply["result"]["content"][0]["text"])

        before = call("mac_status")["input_paused"]
        result = call("mac_request_control_return")
        # This test is no signed app, so its answer must not count, whatever the person turned on.
        self.assertEqual(self.client.questions, [])
        self.assertEqual(call("mac_status")["input_paused"], before)
        if before:
            self.assertEqual((result["error"]["code"], result["error"]["delivered"]), ("PERMISSION_DENIED", False))
        else:
            self.assertIs(result["input_paused"], False)

    def test_cancelling_the_call_withdraws_the_question(self):
        self.refuse({"action": "cancel"})
        withdrawn = self.client.read(None)
        self.assertEqual(withdrawn["method"], "notifications/cancelled")
        self.assertIn("result", self.client.call("tools/call", {"name": "mac_status", "arguments": {}}))


if __name__ == "__main__":
    unittest.main()
