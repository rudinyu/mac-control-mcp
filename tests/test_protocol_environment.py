import contextlib
import io
import json
import unittest
from unittest import mock

import protocol_environment
from protocol_environment import (approval_pending, desktop_session_missing, is_locked_desktop_unavailable,
                                  waits_for_approval)


def refusal(message, code="PERMISSION_DENIED", delivered=False):
    return {"isError": True, "content": [{"type": "text", "text": json.dumps(
        {"error": {"code": code, "delivered": delivered, "message": message}})}]}


PENDING = ("The user has not approved use of Fixture yet. Nothing was read or sent. Ask them to answer the question in "
           "the MacControl window at the Mac, then try again.")
DONE = {"isError": False, "content": [], "structuredContent": {}}


class ApprovalWaitTests(unittest.TestCase):
    def run_client(self, answers, method="tools/call", wrap=lambda result: result, waited=180):
        calls = []
        clock = iter(range(0, 10_000, max(1, waited // 3)))

        class Client:
            @waits_for_approval
            def request(self, method, params=None, timeout=40):
                calls.append((method, params, timeout))
                return wrap(answers[min(len(calls), len(answers)) - 1])

        with mock.patch.object(protocol_environment.time, "sleep"), \
                mock.patch.object(protocol_environment.time, "monotonic", lambda: next(clock)), \
                contextlib.redirect_stderr(io.StringIO()) as told:
            answer = Client().request(method, {"name": "mac_find"}, timeout=7)
        return answer, calls, told.getvalue()

    def test_repeats_the_same_call_until_the_person_answers(self):
        answer, calls, told = self.run_client([refusal(PENDING), DONE])
        self.assertEqual(answer, DONE)
        self.assertEqual(calls, [("tools/call", {"name": "mac_find"}, 7)] * 2)
        self.assertEqual(told.count("MacControl window"), 1)

    def test_reads_an_answer_that_is_the_whole_message(self):
        answer, calls, _ = self.run_client([refusal(PENDING), DONE], wrap=lambda result: {"id": 1, "result": result})
        self.assertEqual((answer["result"], len(calls)), (DONE, 2))

    def test_stops_when_nobody_answers(self):
        answer, calls, _ = self.run_client([refusal(PENDING)])
        self.assertTrue(approval_pending(answer))
        self.assertLessEqual(len(calls), 4)

    def test_never_repeats_anything_else(self):
        for result in [
            DONE,
            refusal("The user did not allow use of Fixture. Nothing was read or sent."),
            refusal("The user has not approved use of Fixture, and MacControl.app is not available to ask. Nothing was read or sent."),
            refusal(PENDING, delivered=True), refusal(PENDING, delivered="unknown"), refusal(PENDING, code="OUTCOME_UNKNOWN"),
            refusal("Accessibility permission is missing."),
            {"isError": True, "content": []}, {"isError": True, "content": [{"text": "not json"}]},
        ]:
            with self.subTest(result=result):
                answer, calls, told = self.run_client([result])
                self.assertEqual((answer, len(calls), told), (result, 1, ""))

    def test_the_server_still_says_what_is_recognized_here(self):
        with open(protocol_environment.__file__.replace("tests/protocol_environment.py", "Sources/MacControl/MacControl.swift"),
                  encoding="utf-8") as source:
            self.assertIn('"The user has not approved \\(approvalName(target)) yet. Nothing was read or sent. ', source.read())


class ProtocolEnvironmentTests(unittest.TestCase):
    def test_recognizes_only_locked_desktop_without_display_and_curtain_fault(self):
        status = {"screen_locked": True, "display_available": False}
        curtain = {"state": "fault", "native_screen_locked": True, "display_count": 0}
        self.assertTrue(is_locked_desktop_unavailable(status, curtain))

    def test_near_misses_are_not_skipped(self):
        status = {"screen_locked": True, "display_available": False}
        curtain = {"state": "fault", "native_screen_locked": True, "display_count": 0}
        cases = [
            ({**status, "screen_locked": False}, curtain),
            ({**status, "display_available": True}, curtain),
            (status, {**curtain, "state": "preparing"}),
            (status, {**curtain, "native_screen_locked": False}),
            (status, {**curtain, "display_count": 1}),
            (status, {**curtain, "display_count": False}),
            ({"screen_locked": True}, curtain),
            (status, {"state": "fault", "native_screen_locked": True}),
        ]
        for near_miss in cases:
            with self.subTest(status=near_miss[0], curtain=near_miss[1]):
                self.assertFalse(is_locked_desktop_unavailable(*near_miss))

    def test_missing_session_requires_the_explicit_false_flag(self):
        self.assertTrue(desktop_session_missing({"desktop_session_available": False, "screen_locked": True}))
        # Servers older than 0.128.17 omit the field; their status must keep its previous meaning.
        for status in ({}, {"screen_locked": True}, {"desktop_session_available": True},
                       {"desktop_session_available": None}, {"desktop_session_available": 0}):
            with self.subTest(status=status):
                self.assertFalse(desktop_session_missing(status))


if __name__ == "__main__":
    unittest.main(verbosity=2)
