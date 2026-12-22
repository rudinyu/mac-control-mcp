"""Checks that the Helper asks through its client before an agent uses the screen.

The client here is this test, so no window opens and no app is used: every answer it gives refuses the call.
"""

import json
import os
import subprocess
import sys
import unittest

SERVER = sys.argv.pop(1) if len(sys.argv) > 1 else ".build/mac-control-mcp"


class Client:
    def __init__(self, capabilities):
        self.process = subprocess.Popen(
            [SERVER], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1,
            env={**os.environ, "MACCONTROL_APPROVAL_PROMPTS": "on"},
        )
        self.next_id = 0
        self.questions = []
        self.call("initialize", {"protocolVersion": "2025-11-25", "capabilities": capabilities,
                                 "clientInfo": {"name": "approval-test", "version": "1"}})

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
                    self.send({"id": message["id"], "result": answer})
            elif message.get("method") == "notifications/cancelled" and answer is None:
                return message
            elif message.get("id") == self.next_id:
                return message

    def screenshot(self, answer=None):
        reply = self.call("tools/call", {"name": "mac_screenshot", "arguments": {}}, answer)
        return reply if answer is None else json.loads(reply["result"]["content"][0]["text"]).get("error")

    def close(self):
        self.process.stdin.close()
        self.process.wait(timeout=15)
        self.process.stdout.close()


class ApprovalElicitationTests(unittest.TestCase):
    def setUp(self):
        self.client = Client({"elicitation": {"form": {}}})
        self.addCleanup(self.client.close)

    def refuse(self, answer):
        error = self.client.screenshot(answer)
        if not self.client.questions:
            self.skipTest(f"this Mac already has an answer for the whole screen: {error and error['code']}")
        self.assertEqual((error["code"], error["delivered"]), ("PERMISSION_DENIED", False))
        return error["message"]

    def test_the_question_offers_exact_choices_without_a_default(self):
        self.refuse({"action": "cancel"})
        question = self.client.questions[0]
        decision = question["requestedSchema"]["properties"]["decision"]
        self.assertEqual(len(decision["enum"]), 3)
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

    def test_cancelling_the_call_withdraws_the_question(self):
        self.refuse({"action": "cancel"})
        withdrawn = self.client.screenshot(None)
        self.assertEqual(withdrawn["method"], "notifications/cancelled")
        self.assertIn("result", self.client.call("tools/call", {"name": "mac_status", "arguments": {}}))


if __name__ == "__main__":
    unittest.main()
