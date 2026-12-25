"""Tests how the Python sessions and the terminal example show the server's questions."""

from __future__ import annotations

import asyncio
import json
import os
import pty
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from protocol_environment import TEST_STATE_VARIABLE, make_test_state, require_test_state_server

from clients.maccontrol_ask_cli import ask_in_terminal, printable
from clients.maccontrol_mcp_session import (
    AsyncMacControlMCPSession,
    MacControlMCPSession,
    MCPQuestion,
    MCPStdioProtocolError,
)

HELPER = require_test_state_server(sys.argv.pop(1)) if len(sys.argv) > 1 and not sys.argv[1].startswith("-") else None
CHOICES = ["這次連線允許", "Always", "No"]

# Asks once in every tool call and returns what the client answered.
SERVER = r'''
import json, sys, time
mode = sys.argv[1]
def send(**m): print(json.dumps({"jsonrpc": "2.0", **m}), flush=True)
def read(): return json.loads(sys.stdin.readline())
hello = read()
send(id=hello["id"], result={"protocolVersion": "2025-11-25", "capabilities": {}, "serverInfo": {"name": "s", "version": "1"}})
read()
while True:
    line = sys.stdin.readline()
    if not line: break
    call = json.loads(line)
    if call["method"] != "tools/call": continue
    schema = {"type": "object", "required": ["decision"], "properties": {"decision": {"type": "string", "enum": ["這次連線允許", "Always", "No"]}}}
    if mode == "badform": schema["properties"]["decision"] = {"type": "string"}
    send(method="notifications/tools/list_changed")
    if mode == "notice":
        send(id=call["id"], result={"content": [{"type": "text", "text": "{}"}]})
        continue
    send(id="q1", method="ping" if mode == "other" else "elicitation/create", params={"message": "Allow?", "requestedSchema": schema})
    if mode == "withdraw":
        time.sleep(0.1)
        send(method="notifications/cancelled", params={"requestId": "q1"})
        reply = None
    else:
        reply = read()
    seen = {"declared": hello["params"]["capabilities"], "reply": reply}
    send(id=call["id"], result={"content": [{"type": "text", "text": json.dumps(seen)}]})
'''


def argv(mode="ask"):
    return [sys.executable, "-c", SERVER, mode]


def seen(result):
    return json.loads(result["content"][0]["text"])


class SyncQuestionTests(unittest.TestCase):
    def test_the_chosen_text_is_returned_unchanged(self):
        questions = []

        def choose(question):
            questions.append(question)
            return question.choices[0]

        with MacControlMCPSession(argv(), on_question=choose) as session:
            for _ in range(2):
                answer = seen(session("t", {}))
        self.assertEqual(questions[0], MCPQuestion("Allow?", tuple(CHOICES)))
        self.assertEqual(answer["declared"], {"elicitation": {"form": {}}})
        self.assertEqual(answer["reply"], {"jsonrpc": "2.0", "id": "q1",
                                           "result": {"action": "accept", "content": {"decision": CHOICES[0]}}})

    def test_closing_the_question_cancels_it(self):
        with MacControlMCPSession(argv(), on_question=lambda _question: None) as session:
            self.assertEqual(seen(session("t", {}))["reply"]["result"], {"action": "cancel"})

    def test_time_to_answer_does_not_count(self):
        def slow(question):
            time.sleep(0.6)
            return question.choices[1]

        with MacControlMCPSession(argv(), on_question=slow) as session:
            self.assertEqual(seen(session("t", {}, timeout=0.5))["reply"]["result"]["action"], "accept")

    def test_other_text_is_never_sent(self):
        with MacControlMCPSession(argv(), on_question=lambda _question: "yes") as session:
            with self.assertRaises(ValueError):
                session("t", {})
            self.assertTrue(session.poisoned)

    def test_unknown_requests_and_forms_are_refused(self):
        for mode, code in (("badform", -32602), ("other", -32601)):
            with self.subTest(mode=mode), MacControlMCPSession(argv(mode), on_question=self.fail) as session:
                self.assertEqual(seen(session("t", {}))["reply"]["error"]["code"], code)

    def test_without_a_handler_nothing_is_declared_and_questions_are_errors(self):
        with MacControlMCPSession(argv()) as session, self.assertRaises(MCPStdioProtocolError):
            session("t", {})

    def test_without_a_handler_notifications_are_skipped(self):
        with MacControlMCPSession(argv("notice")) as session:
            for _ in range(2):
                self.assertEqual(seen(session("t", {})), {})


class AsyncQuestionTests(unittest.IsolatedAsyncioTestCase):
    async def test_without_a_handler_notifications_are_skipped(self):
        async with AsyncMacControlMCPSession(argv("notice")) as session:
            for _ in range(2):
                self.assertEqual(seen(await session("t", {})), {})

    async def test_the_chosen_text_is_returned(self):
        async def choose(question):
            await asyncio.sleep(0.6)
            return question.choices[2]

        async with AsyncMacControlMCPSession(argv(), on_question=choose) as session:
            for _ in range(2):
                reply = seen(await session("t", {}, timeout=0.5))["reply"]
        self.assertEqual(reply["result"], {"action": "accept", "content": {"decision": "No"}})

    async def test_a_withdrawn_question_closes(self):
        closed = asyncio.Event()

        async def wait(_question):
            try:
                await asyncio.sleep(30)
            finally:
                closed.set()

        async with AsyncMacControlMCPSession(argv("withdraw"), on_question=wait) as session:
            self.assertIsNone(seen(await session("t", {}))["reply"])
            self.assertTrue(session.ready)
        self.assertTrue(closed.is_set())


class TerminalTests(unittest.TestCase):
    def ask(self, typed):
        parent, child = pty.openpty()
        self.addCleanup(os.close, parent)
        self.addCleanup(os.close, child)
        shown = bytearray()

        def person():
            while b"close: " not in shown:
                shown.extend(os.read(parent, 4096))
            os.write(parent, typed)

        thread = threading.Thread(target=person, daemon=True)
        thread.start()
        answer = ask_in_terminal(MCPQuestion("Use \x1b[2JCalc?", tuple(CHOICES)), os.ttyname(child))
        thread.join(5)
        self.assertNotIn(b"\x1b", shown)
        return answer

    def test_a_number_chooses_and_return_closes(self):
        self.assertEqual(self.ask(b"1\n"), CHOICES[0])
        self.assertEqual(self.ask(b"9\nyes\n3\n"), "No")
        self.assertIsNone(self.ask(b"\n"))

    def test_without_a_terminal_nobody_answers(self):
        self.assertIsNone(ask_in_terminal(MCPQuestion("Q", ("A",)), "/nonexistent/tty"))

    def test_control_characters_are_replaced(self):
        self.assertEqual(printable("a\x1b\r計算機\n"), "a??計算機\n")


@unittest.skipUnless(HELPER, "no Helper given")
class HelperTests(unittest.TestCase):
    def test_the_helper_asks_this_client(self):
        questions = []
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        state = make_test_state(os.path.join(folder.name, "state"), always=[])
        with mock.patch.dict(os.environ, {"MACCONTROL_APPROVAL_PROMPTS": "client", TEST_STATE_VARIABLE: state}):
            session = MacControlMCPSession([HELPER], on_question=questions.append)
        with session:
            result = session("mac_browser_download_status", {"browser": "chrome", "tab_id": 1, "download_ref": "synthetic"})
        if not questions:
            self.skipTest("no app shows this test, or this Mac already has an answer")
        self.assertIn(len(questions[0].choices), (2, 3))
        self.assertEqual(json.loads(result["content"][0]["text"])["error"]["code"], "PERMISSION_DENIED")


if __name__ == "__main__":
    unittest.main()
