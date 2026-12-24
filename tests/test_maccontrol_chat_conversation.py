"""Offline checks for finding and opening one chat conversation; no app, window, or real chat is used.

The fake server follows responses recorded from a synthetic chat app: refs expire
after every effect, a screenshot ID works once and only while it is the latest,
and typing is refused unless the named field is focused.
"""

from __future__ import annotations

import asyncio
import json
import sys
import unittest
from pathlib import Path
from typing import Any, Mapping


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_chat_conversation import (  # noqa: E402
    ChatConversationInputError,
    open_chat_conversation,
    open_chat_conversation_async,
)


APP, NAME, DRAFT = "Synthetic Chat", "測試小林", "合成草稿\n第二行"
SEARCH = "搜尋聊天和訊息"
UNREADABLE = ("An element that Accessibility cannot read may be at the screenshot point; "
              "no SkyLight click was sent.")
ROWS = [("family", "測試家庭群"), ("lin", NAME), ("lin-work", "測試小林（公司）")]


class FakeChat:
    """One window with a search field, a list, a title, and a message field."""

    def __init__(self, **options: Any) -> None:
        self.options = options
        self.now = 0.0
        self.focused = self.opened = None
        self.query, self.typed_at, self.composer = options.get("query", ""), None, options.get("composer", "")
        self.snapshot, self.latest_id, self.opened_at = 1, None, 0.0
        self.calls: list[tuple[str, dict[str, Any]]] = []
        self.opened_rows: list[str] = []
        self.drafts: list[str] = []
        self.captures = 0
        self.visual_id = None

    def clock(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds

    async def sleep_async(self, seconds: float) -> None:
        self.now += seconds

    def __call__(self, tool: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        arguments = dict(arguments)
        self.calls.append((tool, arguments))
        self.now += 0.2
        assert arguments["app"] == APP
        fail = self.options.get("fail", {}).get(tool)
        if fail is not None:
            answer = fail(self, arguments)
            if answer is not None:
                return answer
        return {"mac_window": self.windows, "mac_find": self.find, "mac_ui_tree": self.tree,
                "mac_screenshot_markup": self.capture, "mac_mouse": self.click,
                "mac_computer_use": self.visual, "mac_type_text": self.type_text, "mac_ax_action": self.set_value}[tool](arguments)

    async def call_async(self, tool: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        return self(tool, arguments, timeout=timeout)

    # Responses

    @staticmethod
    def ok(data: dict[str, Any], *, image: bool = False) -> dict[str, Any]:
        content = [{"type": "text", "text": json.dumps(data)}]
        if image:
            content.append({"type": "image", "data": "AAAA", "mimeType": "image/png"})
        return {"isError": False, "structuredContent": data, "content": content}

    @staticmethod
    def error(code: str, delivered: Any = False, message: str = "refused", retry: str = "refresh") -> dict[str, Any]:
        body = {"error": {"code": code, "delivered": delivered, "message": message, "retry": retry}}
        return {"isError": True, "content": [{"type": "text", "text": json.dumps(body)}]}

    def effect(self) -> None:
        self.snapshot += 1

    def ref(self, element: int) -> str:
        return f"s{self.snapshot}.{element}"

    def find(self, arguments: dict[str, Any]) -> dict[str, Any]:
        fields = [("AXTextField", SEARCH, self.query, self.ref(1)), ("AXTextArea", "Message", self.composer, self.ref(2))]
        if arguments.get("root") != self.ref(9):
            # Without the captured window's ref, another window of the app answers too.
            fields.append(("AXTextArea", "Message", "", self.ref(20)))
        if self.options.get("no_message_field"):
            fields = [field for field in fields if field[3] != self.ref(2)]
        if self.options.get("two_message_fields"):
            fields.append(("AXTextArea", "Notes", "", self.ref(3)))
        matches = [{"role": role, "description": label, "value": value, "ref": ref, "actions": ["set_value"]}
                   for role, label, value, ref in fields
                   if role == arguments["role"] and arguments.get("text", label) == label]
        data = {"app": APP, "app_version": None, "snapshot": f"s{self.snapshot}", "matches": matches,
                "complete": True, "stopped_by": None}
        data.update(self.options.get("find", {}))
        return self.ok(data)

    def tree(self, arguments: dict[str, Any]) -> dict[str, Any]:
        assert arguments == {"app": APP, "root": self.ref(9), "max_depth": 2}
        control = self.options.get("title_control", dict(ROWS).get(self.opened, ""))
        beside = [{"role": "AXTextField", "title": SEARCH, "value": self.query}, {"role": "AXList", "more_children": 9},
                  {"role": "AXButton", "title": control}, {"role": "AXGrowArea"},
                  *self.options.get("beside", [])]
        # LINE also has a sidebar button with the name of this one conversation.
        tree = {"role": "AXWindow", "title": "Synthetic Chat", "children": [
            {"role": "AXButton", "title": NAME}, {"role": "AXSplitGroup", "title": "", "children": beside}]}
        return self.ok({"app": APP, "root": self.ref(9), "tree": tree, "complete": True, "truncated": False,
                        "stopped_by": None, **self.options.get("tree", {})})

    def windows(self, arguments: dict[str, Any]) -> dict[str, Any]:
        assert arguments == {"action": "list", "app": APP}
        window = {"app": APP, "minimized": False, "main": True, "focused": True, "title": "Synthetic Chat"}
        listed = [{**window, "ref": self.ref(9), "window_id": 7, "frame": {"x": 560, "y": 228, "width": 860, "height": 592}}]
        # LINE keeps an invisible window like this one.
        listed.append({**window, "ref": self.ref(10), "window_id": 8, "frame": {"x": 80, "y": 263, "width": 1, "height": 1}})
        listed += [{**window, "ref": self.ref(11), **extra} for extra in self.options.get("extra_windows", [])]
        return self.ok({"windows": listed, "failed_apps": [], "complete": True, "truncated": False, "stopped_by": None,
                        **self.options.get("window_list", {})})

    def rows(self) -> list[tuple[str, str]]:
        rows = list(ROWS) + self.options.get("extra_rows", [])
        waited = self.now - self.typed_at if self.typed_at is not None else 0
        if self.typed_at is None or waited < self.options.get("delay", 0):
            return rows
        if waited >= self.options.get("late_after", 1e9):
            rows.append(("lin-2", NAME))
        if self.opened and self.options.get("duplicate_after_open"):
            rows.append(("lin-2", NAME))
        return [row for row in rows if self.query in row[1]] if self.options.get("filters", True) else rows

    def title(self) -> str:
        if not self.opened or self.now - self.opened_at < self.options.get("title_delay", 0):
            return ""
        return self.options.get("title", dict(ROWS + self.options.get("extra_rows", [])).get(self.opened, NAME))

    def capture(self, arguments: dict[str, Any]) -> dict[str, Any]:
        if arguments.get("window") != self.ref(9):
            return self.error("ACTION_UNSUPPORTED", message="More than one AX window can match", retry="fix")
        self.captures += 1
        self.latest_id = f"shot-{self.captures}"
        confidence = self.options.get("confidence", 0.3)
        self.now += self.options.get("capture_seconds", 0)
        items = [("Synthetic Chat", 60, 16, 300, 34), (self.query or SEARCH, 42, 114, 116 if self.query else 201, 34)]
        if self.options.get("echo") and self.query:
            items[1] = (self.options["echo"], *items[1][1:])
        for index, (_, name) in enumerate(self.rows()):
            items += [(name, 147, 226 + index * 108, 116, 34),
                      (self.options.get("previews", {}).get(name, "synthetic contact"), 144, 275 + index * 108, 192, 31)]
        if self.title():
            items += [(self.title(), 602, 109, 141, 42), (self.title(), 602, 227, 108, 29)]
        if self.options.get("never_settles") and self.query:
            items.append((f"row {self.captures}", 147, 900, 90, 30))
        items += self.options.get("extra_texts", [])
        items += self.options.get("result_texts", []) if self.query else []
        items = [item for item in items if item[2] + item[4] <= 1184]  # rows below the window are not drawn
        candidates = [{"text": text, "bounds": {"x": x, "y": y, "width": w, "height": h}, "confidence": confidence,
                       "source": "apple_vision", "screenshot_id": self.latest_id, "verified": False,
                       "text_truncated": False} for text, x, y, w, h in items]
        data = {"width": 1720, "height": 1184, "full_resolution": True, "screenshot_id": self.latest_id,
                "coordinate_space": "window", "background": True, "window": self.ref(9), "window_id": 7, "ocr": True,
                "window_frame": {"x": 560, "y": 228, "width": 860, "height": 592}, "changed_during_capture": False,
                "recognized_text": [], "recognized_text_candidates": candidates, "message": "captured"}
        change = self.options.get("capture")
        if change:
            change(self, data)
        return self.ok(data, image=True)

    def click(self, arguments: dict[str, Any]) -> dict[str, Any]:
        assert arguments["method"] == "sky_click" and arguments["background"] is True
        if arguments["screenshot_id"] != self.latest_id:
            return self.error("STALE_SCREENSHOT")
        self.latest_id = None
        x, y = arguments["x"], arguments["y"]
        if self.options.get("unreadable_rows") and y > 200:
            return self.error("APP_UNRESPONSIVE", message=UNREADABLE, retry="safe")
        return self.clicked(x, y)

    def visual(self, arguments: dict[str, Any]) -> dict[str, Any]:
        assert (arguments["window_id"], arguments["background"], arguments["full_resolution"]) == (7, True, True)
        frame = {"x": 560, "y": 228, "width": 860, "height": 592}
        data = {"app": APP, "window_id": 7, "background": True, "full_resolution": True, "width": 1720, "height": 1184,
                "coordinate_space": "image_pixels_top_left", "window_frame": frame, "event_posted": False,
                "foreground_changed": False, "delivered": False}
        if arguments["action"] == "screenshot":
            self.visual_id = f"visual-{self.snapshot}"
            data.update({"screenshot_id": self.visual_id, **self.options.get("visual", {})})
            return self.ok(data, image=True)
        assert (arguments["action"], arguments["method"]) == ("click", "sky_click")
        if arguments["screenshot_id"] != self.visual_id:
            return self.error("STALE_SCREENSHOT")
        self.visual_id = None
        self.clicked(arguments["x"], arguments["y"])
        return self.ok({**data, "event_posted": True, "delivered": "unknown", "screenshot_id": "next"}, image=True)

    def clicked(self, x: int, y: int) -> dict[str, Any]:
        self.effect()
        if y < 200:
            self.focused = None if self.options.get("focus_never") else "search"
        elif x < 530:
            row = self.rows()[(y - 220) // 108]
            self.opened, self.opened_at = row[0], self.now
            self.opened_rows.append(row[0])
        return self.ok({"action": "click", "app": APP, "method": "sky_click", "event_posted": True,
                        "delivered": "unknown", "verified": False, "window": None, "foreground_app_before": "Other",
                        "foreground_app_after": "Other", "foreground_changed": False, "message": "posted"})

    def type_text(self, arguments: dict[str, Any]) -> dict[str, Any]:
        assert arguments["background"] is True and "screenshot_id" not in arguments
        if arguments["field"] != self.ref(1):
            return self.error("STALE_REF")
        if self.focused != "search":
            return self.error("NOT_FOCUSED")
        self.query, self.typed_at = arguments["text"], self.now
        self.effect()
        return self.ok({"characters": len(self.query), "app": APP, "background": True, "verified": True,
                        "event_posted": True, "foreground_changed": False, "message": "typed"})

    def set_value(self, arguments: dict[str, Any]) -> dict[str, Any]:
        assert arguments["action"] == "set_value" and arguments["background"] is True
        if arguments["ref"] == self.ref(20):
            self.drafts.append("written in another window")
        elif arguments["ref"] != self.ref(2):
            return self.error("STALE_REF")
        self.composer = arguments["value"]
        self.drafts.append(self.composer)
        self.effect()
        return self.ok({"delivered": True, "verified": True, "foreground_changed": False, "message": "set"})


class ChatConversationTests(unittest.TestCase):
    def run_chat(self, chat: FakeChat, *, draft: str | None = DRAFT, conversation: str = NAME, **options: Any):
        result = open_chat_conversation(
            chat, app=APP, conversation=conversation, draft=draft, search_role="AXTextField", search_label=SEARCH,
            clock=chat.clock, sleep=chat.sleep, **options)
        self.assertFalse(result.sent)
        serialized = json.dumps(result.as_dict(), ensure_ascii=False) + repr(result)
        self.assertNotIn(NAME, serialized)
        self.assertNotIn("合成草稿", serialized)
        # Nothing the workflow can call presses a key, so it cannot send with Enter.
        self.assertLessEqual({tool for tool, _ in chat.calls}, {
            "mac_window", "mac_ui_tree",
            "mac_find", "mac_screenshot_markup", "mac_mouse", "mac_type_text", "mac_ax_action", "mac_computer_use"})
        self.assertLessEqual({arguments["action"] for tool, arguments in chat.calls if tool == "mac_computer_use"},
                             {"screenshot", "click"})
        return result

    def assert_stopped(self, chat: FakeChat, reason: str, *, opened: list[str] | None = None, **options: Any):
        result = self.run_chat(chat, **options)
        # A click whose result was never confirmed must not look like a clean stop.
        status = "outcome_unknown" if result.conversation_opened is None else "stopped"
        self.assertEqual((result.status, result.reason), (status, reason))
        self.assertEqual(chat.opened_rows, opened or [])
        self.assertEqual(chat.drafts, [])
        self.assertIs(result.draft_written, False)
        return result

    def test_exact_conversation_receives_one_draft_and_nothing_is_sent(self) -> None:
        chat = FakeChat()
        result = self.run_chat(chat)
        self.assertEqual(result.as_dict(), {
            "status": "draft_ready", "reason": None, "error_code": None, "match_count": 1, "search_text_left": True,
            "conversation_opened": True, "title_verified": True, "draft_written": True, "unchecked_result_click": False, "sent": False})
        self.assertEqual((chat.opened_rows, chat.drafts), (["lin"], [DRAFT]))
        self.assertEqual([tool for tool, _ in chat.calls].count("mac_mouse"), 2)

    def test_without_a_draft_the_message_field_is_not_touched(self) -> None:
        chat = FakeChat(composer="someone's text")
        result = self.run_chat(chat, draft=None)
        self.assertEqual((result.status, result.draft_written, chat.drafts), ("opened", False, []))
        self.assertNotIn("mac_ax_action", [tool for tool, _ in chat.calls])

    def test_async_route_gives_the_same_result(self) -> None:
        chat = FakeChat()
        result = asyncio.run(open_chat_conversation_async(
            chat.call_async, app=APP, conversation=NAME, draft=DRAFT, search_role="AXTextField", search_label=SEARCH,
            clock=chat.clock, sleep=chat.sleep_async))
        self.assertEqual((result, chat.drafts), (self.run_chat(FakeChat()), [DRAFT]))

    def test_two_conversations_with_the_same_name_stop_before_opening(self) -> None:
        result = self.assert_stopped(FakeChat(extra_rows=[("lin-2", NAME)]), "conversation_ambiguous")
        self.assertEqual((result.match_count, result.search_text_left), (2, True))

    def test_same_name_read_together_with_its_time_counts_as_a_match(self) -> None:
        for suffix in (" 昨天", " 下午 3:20", " 12/20", " Yesterday", "昨天", "3:20", "12/20", "Yesterday"):
            with self.subTest(suffix=suffix):
                self.assert_stopped(FakeChat(extra_rows=[("lin-2", NAME + suffix)]), "conversation_ambiguous")

    def test_a_longer_name_is_not_the_requested_one(self) -> None:
        chat = FakeChat(extra_rows=[("alex", "Alex"), ("alex-chen", "Alex Chen")])
        self.assertEqual(self.run_chat(chat, conversation="Alex").status, "draft_ready")
        self.assertEqual(chat.opened_rows, ["alex"])

    def test_second_match_that_arrives_while_settling_stops_before_opening(self) -> None:
        self.assert_stopped(FakeChat(late_after=1.5), "conversation_ambiguous")

    def test_second_match_seen_after_opening_stops_before_the_draft(self) -> None:
        result = self.assert_stopped(FakeChat(duplicate_after_open=True), "conversation_ambiguous", opened=["lin"])
        self.assertIsNone(result.conversation_opened)

    def test_delayed_results_wait_for_the_new_list(self) -> None:
        chat = FakeChat(delay=5)
        self.assertEqual(self.run_chat(chat).status, "draft_ready")
        self.assertGreater(chat.opened_at - chat.typed_at, 5)

    def test_list_that_never_answers_is_not_clicked(self) -> None:
        self.assert_stopped(FakeChat(delay=999), "results_not_updated")
        self.assert_stopped(FakeChat(never_settles=True), "results_not_settled")

    def test_missing_conversation_stops(self) -> None:
        self.assertEqual(self.assert_stopped(
            FakeChat(), "conversation_not_found", conversation="小林").match_count, 0)

    def test_wrong_title_stops_before_the_draft(self) -> None:
        result = self.assert_stopped(FakeChat(title="測試家庭群"), "title_not_confirmed", opened=["lin"])
        self.assertIsNone(result.conversation_opened)
        self.assertFalse(result.title_verified)

    def test_title_read_together_with_its_icons_needs_the_exact_title_control(self) -> None:
        icons = f"D {NAME} G"
        self.assert_stopped(FakeChat(title=icons), "title_not_confirmed", opened=["lin"])
        for title in (icons, f"ロ{NAME} 乓", NAME):
            with self.subTest(title=title):
                chat = FakeChat(title=title)
                result = self.run_chat(chat, title_role="AXButton")
                self.assertEqual((result.status, result.title_verified), ("draft_ready", True))
                self.assertEqual((chat.opened_rows, chat.drafts), (["lin"], [DRAFT]))
        result = asyncio.run(self.async_with_icons(icons))
        self.assertEqual(result.status, "draft_ready")

    @staticmethod
    async def async_with_icons(title: str):
        chat = FakeChat(title=title)
        return await open_chat_conversation_async(
            chat.call_async, app=APP, conversation=NAME, draft=DRAFT, search_role="AXTextField", search_label=SEARCH,
            title_role="AXButton", clock=chat.clock, sleep=chat.sleep_async)

    def test_title_control_that_does_not_prove_the_name_stops_before_the_draft(self) -> None:
        field = {"role": "AXTextField", "title": SEARCH}
        cases = {
            "longer name": {"title_control": "測試小林（公司）"},
            "other name": {"title_control": "測試家庭群"},
            "no control": {"title_control": ""},
            "two controls": {"beside": [{"role": "AXButton", "title": NAME}]},
            "other role": {"title_control": "", "beside": [{"role": "AXStaticText", "title": NAME}]},
            "deeper row": {"title_control": "", "beside": [
                {"role": "AXList", "children": [{"role": "AXButton", "title": NAME}]}]},
            "two search fields": {"beside": [{"role": "AXGroup", "children": [field]}]},
            "incomplete": {"tree": {"complete": False}},
            "truncated": {"tree": {"truncated": True}},
            "other app": {"tree": {"app": "Other"}},
            "other window": {"tree": {"root": "s1.10"}},
            "malformed": {"tree": {"tree": [None]}},
            "refused": {"fail": {"mac_ui_tree": lambda fake, arguments: fake.error("STALE_REF")}},
            "name not in the picture": {"title": "測試家庭群", "title_control": NAME},
        }
        for case, options in cases.items():
            with self.subTest(case=case):
                self.assert_stopped(FakeChat(**{"title": f"D {NAME} G", **options}), "title_not_confirmed",
                                    opened=["lin"], title_role="AXButton")

    def test_title_control_that_changes_after_the_draft_is_reported(self) -> None:
        def set_then_switch(arguments: dict[str, Any]) -> dict[str, Any]:
            answer = original(arguments)
            chat.options["title_control"] = "測試家庭群"
            return answer
        chat = FakeChat(title=f"D {NAME} G")
        original, chat.set_value = chat.set_value, set_then_switch
        result = self.run_chat(chat, title_role="AXButton")
        self.assertEqual((result.reason, result.draft_written, result.title_verified),
                         ("title_not_confirmed", True, False))

    def test_a_sender_name_below_the_header_is_not_a_title(self) -> None:
        texts = [(NAME, 602, 227, 108, 29)]
        self.assert_stopped(FakeChat(title="測試家庭群", extra_texts=texts), "title_not_confirmed", opened=["lin"])

    def test_slow_title_is_waited_for(self) -> None:
        self.assertEqual(self.run_chat(FakeChat(title_delay=3)).status, "draft_ready")

    def test_title_that_changes_after_the_draft_is_reported(self) -> None:
        def set_then_switch(arguments: dict[str, Any]) -> dict[str, Any]:
            answer = original(arguments)
            chat.options["title"] = "測試家庭群"
            return answer
        chat = FakeChat()
        original, chat.set_value = chat.set_value, set_then_switch
        result = self.run_chat(chat)
        self.assertEqual((result.status, result.reason), ("stopped", "title_not_confirmed"))
        self.assertEqual((result.draft_written, result.title_verified), (True, False))

    def test_name_that_cannot_be_read_in_the_search_field_stops(self) -> None:
        self.assert_stopped(FakeChat(echo="測試小朋"), "search_text_not_readable")

    def test_recognition_confidence(self) -> None:
        self.assert_stopped(FakeChat(confidence=0.1), "low_confidence")

    def test_existing_text_is_never_replaced(self) -> None:
        chat = FakeChat(query="舊的搜尋")
        self.assertFalse(self.assert_stopped(chat, "search_field_not_empty").search_text_left)
        self.assertEqual([tool for tool, _ in chat.calls], ["mac_window", "mac_screenshot_markup", "mac_find"])
        chat = FakeChat(composer="尚未完成的草稿")
        self.assert_stopped(chat, "message_field_not_empty", opened=["lin"])
        self.assertEqual(chat.composer, "尚未完成的草稿")

    def test_message_field_must_be_unique_without_a_label(self) -> None:
        self.assert_stopped(FakeChat(two_message_fields=True), "message_field_ambiguous", opened=["lin"])
        self.assertEqual(self.run_chat(FakeChat(two_message_fields=True), composer_label="Message").status, "draft_ready")

    def test_unfocused_search_field_is_never_typed_into(self) -> None:
        chat = FakeChat(focus_never=True)
        result = self.assert_stopped(chat, "search_field_not_focused")
        self.assertEqual((chat.query, result.search_text_left, result.error_code), ("", False, "NOT_FOCUSED"))
        self.assertEqual([tool for tool, _ in chat.calls].count("mac_type_text"), 3)

    def test_thumbnail_stops_before_any_input(self) -> None:
        for message in ("SkyLight returned 196 x 194 pixels, which do not prove the full AX window at display scale",
                        "SkyLight did not return a full-window backing image for the selected window."):
            chat = FakeChat(fail={"mac_screenshot_markup": lambda *_, message=message: FakeChat.error(
                "ACTION_UNSUPPORTED", message=message, retry="fix")})
            with self.subTest(message=message):
                result = self.assert_stopped(chat, "window_not_fully_visible")
                self.assertEqual(result.error_code, "ACTION_UNSUPPORTED")
                self.assertEqual([tool for tool, _ in chat.calls], ["mac_window", "mac_screenshot_markup"])

    def test_the_window_is_chosen_from_a_complete_list(self) -> None:
        frame = {"x": 0, "y": 0, "width": 400, "height": 500}
        self.assert_stopped(FakeChat(extra_windows=[{"window_id": 9, "frame": frame}]), "window_ambiguous")
        self.assertEqual(self.run_chat(FakeChat(
            extra_windows=[{"window_id": 9, "frame": frame, "minimized": True}])).status, "draft_ready")
        for change, reason in (({"windows": []}, "window_not_found"), ({"complete": False}, "window_list_incomplete"),
                               ({"truncated": True}, "window_list_incomplete"), ({"windows": ["x"]}, "window_list_invalid"),
                               ({"windows": [{"app": "Other"}]}, "window_list_invalid"),
                               ({"windows": [{"app": APP, "frame": None}]}, "window_list_invalid")):
            with self.subTest(change=change):
                self.assert_stopped(FakeChat(window_list=change), reason)

    def test_picture_of_another_window_is_refused(self) -> None:
        self.assert_stopped(FakeChat(capture=lambda _fake, data: data.update(window_id=8)), "window_changed")

    def test_not_approved_app_reports_the_code(self) -> None:
        chat = FakeChat(fail={"mac_window": lambda *_: FakeChat.error("PERMISSION_DENIED")})
        self.assertEqual(self.assert_stopped(chat, "window_list_unavailable").error_code, "PERMISSION_DENIED")

    def test_changed_window_and_malformed_captures_stop(self) -> None:
        def moved(fake: FakeChat, data: dict[str, Any]) -> None:
            if fake.query:
                data["window_id"] = 8
        self.assert_stopped(FakeChat(capture=moved), "window_changed")
        def resized(fake: FakeChat, data: dict[str, Any]) -> None:
            if fake.query:
                data["window_frame"] = {**data["window_frame"], "width": 870}
        self.assert_stopped(FakeChat(capture=resized), "window_changed")
        for change in ({"width": True}, {"background": False}, {"full_resolution": False}, {"screenshot_id": ""},
                       {"window_frame": None}, {"window_frame": {"x": 10 ** 400, "y": 0, "width": 9, "height": 9}}, {"recognized_text_candidates": None}):
            with self.subTest(change=change):
                self.assert_stopped(FakeChat(capture=lambda _fake, data, change=change: data.update(change)),
                                    "screenshot_invalid")
        self.assert_stopped(FakeChat(capture=lambda _fake, data: data.update(changed_during_capture=True)),
                            "window_keeps_changing")
        self.assert_stopped(FakeChat(capture=lambda _fake, data: data.update(window=None)), "window_not_identified")
        many = [("x", 900, 900, 5, 5)] * 100
        self.assert_stopped(FakeChat(extra_texts=many), "too_much_text_on_screen")

    def test_shortened_text_never_matches(self) -> None:
        def shorten(fake: FakeChat, data: dict[str, Any]) -> None:
            for item in data["recognized_text_candidates"]:
                item["text_truncated"] = bool(fake.query) and item["bounds"]["y"] > 200
        self.assert_stopped(FakeChat(capture=shorten), "conversation_not_found")

    def test_incomplete_accessibility_search(self) -> None:
        partial = {"complete": False, "stopped_by": "read_error", "only_unreadable_elements": True}
        self.assert_stopped(FakeChat(find=partial), "accessibility_search_incomplete")
        self.assertEqual(self.run_chat(FakeChat(find=partial), allow_unreadable_elements=True).status, "draft_ready")
        self.assert_stopped(FakeChat(find={"complete": False, "stopped_by": "time_limit"}),
                            "accessibility_search_incomplete", allow_unreadable_elements=True)

    def test_unknown_result_click_is_not_repeated(self) -> None:
        def lost(fake: FakeChat, arguments: dict[str, Any]):
            if arguments["y"] > 200:
                raise TimeoutError
        chat = FakeChat(fail={"mac_mouse": lost})
        result = self.run_chat(chat)
        self.assertEqual((result.status, result.reason), ("outcome_unknown", "result_click_unknown"))
        self.assertIsNone(result.conversation_opened)
        self.assertEqual([tool for tool, _ in chat.calls].count("mac_mouse"), 2)
        self.assertEqual(chat.drafts, [])

    def test_unknown_typing_is_read_back_instead_of_repeated(self) -> None:
        def typed_but_lost(fake: FakeChat, arguments: dict[str, Any]):
            fake.type_text(arguments)
            raise TimeoutError
        chat = FakeChat(fail={"mac_type_text": typed_but_lost})
        self.assertEqual(self.run_chat(chat).status, "draft_ready")
        self.assertEqual([tool for tool, _ in chat.calls].count("mac_type_text"), 1)

    def test_draft_outcomes(self) -> None:
        refused = self.run_chat(FakeChat(fail={"mac_ax_action": lambda *_: FakeChat.error("ACTION_UNSUPPORTED", retry="fix")}))
        self.assertEqual((refused.reason, refused.draft_written), ("draft_refused", False))

        def partly(fake: FakeChat, _arguments: dict[str, Any]):
            fake.composer = "合成"
            return FakeChat.error("OUTCOME_UNKNOWN", "unknown")
        chat = FakeChat(fail={"mac_ax_action": partly})
        result = self.run_chat(chat)
        self.assertEqual((result.status, result.reason, result.draft_written), ("outcome_unknown", "draft_not_confirmed", None))
        self.assertEqual([tool for tool, _ in chat.calls].count("mac_ax_action"), 1)

    def test_cancelling_before_each_call_never_reports_an_unstarted_step_as_unknown(self) -> None:
        total = len((lambda chat: (self.run_chat(chat), chat.calls)[1])(FakeChat()))
        for limit in range(total):
            chat = FakeChat()
            result = self.run_chat(chat, cancelled=lambda chat=chat, limit=limit: len(chat.calls) >= limit)
            with self.subTest(limit=limit):
                self.assertEqual((result.status, len(chat.calls)), ("cancelled", limit))
                self.assertEqual(result.search_text_left, bool(chat.query))
                self.assertEqual(result.conversation_opened is False, not chat.opened_rows)
                self.assertEqual(result.draft_written is False, not chat.drafts)

    def test_cancelled_async_task_stops_at_once(self) -> None:
        chat = FakeChat()

        async def transport(tool: str, arguments: Mapping[str, Any], *, timeout: float):
            if tool == "mac_mouse" and arguments["y"] > 200:
                raise asyncio.CancelledError
            return chat(tool, arguments, timeout=timeout)
        result = asyncio.run(open_chat_conversation_async(
            transport, app=APP, conversation=NAME, draft=DRAFT, search_role="AXTextField", search_label=SEARCH,
            clock=chat.clock, sleep=chat.sleep_async))
        self.assertEqual((result.status, result.conversation_opened, chat.drafts), ("cancelled", None, []))

    def test_full_and_half_width_forms_read_the_same(self) -> None:
        chat = FakeChat(echo="測試小林(公司)")
        self.assertEqual(self.run_chat(chat, conversation="測試小林（公司）").status, "draft_ready")
        self.assertEqual(chat.opened_rows, ["lin-work"])

    def test_invalid_arguments_call_nothing(self) -> None:
        chat = FakeChat()
        for options in ({"conversation": ""}, {"conversation": " x"}, {"conversation": "a\nb"}, {"draft": "a\x00b"},
                        {"draft": ""}, {"conversation": "x" * 101}, {"settle_seconds": 0}, {"settle_seconds": True},
                        {"results_timeout_seconds": float("nan")}, {"results_timeout_seconds": 2.0},
                        {"composer_role": "Button"}, {"title_role": "Button"}, {"title_role": ""}, {"cancelled": 1}, {"allow_unreadable_elements": 1},
                        {"allow_unreadable_result_click": "yes"}):
            with self.subTest(options=options), self.assertRaises(ChatConversationInputError):
                self.run_chat(chat, **options)
        self.assertEqual(chat.calls, [])

    def test_message_field_of_another_window_is_never_used(self) -> None:
        self.assert_stopped(FakeChat(no_message_field=True), "message_field_not_found", opened=["lin"])

    def test_name_that_is_only_a_message_preview_is_not_opened(self) -> None:
        # The matching text is the second line of a row whose own name is different.
        for extra in ([], [("last", "其他小林丙")]):
            chat = FakeChat(extra_rows=[("group", "小林丙的群組"), *extra], previews={"小林丙的群組": "小林丙"})
            with self.subTest(extra=extra):
                self.assert_stopped(chat, "result_not_a_conversation_name", conversation="小林丙")

    def test_results_that_may_continue_are_not_opened(self) -> None:
        long_list = [(f"other-{index}", f"{NAME}{index}號") for index in range(7)]
        self.assert_stopped(FakeChat(extra_rows=long_list), "results_may_continue")
        for text in ("顯示更多", "查看全部", "Show more", "See all results"):
            with self.subTest(text=text):
                self.assert_stopped(FakeChat(result_texts=[(text, 147, 700, 120, 30)]), "results_may_continue")
        # A filter tab is not a sign of hidden results.
        self.assertEqual(self.run_chat(FakeChat(result_texts=[("全部", 147, 176, 60, 20)])).status, "draft_ready")

    # A footer like LINE's advertisement, and enough other rows to show that the search filtered the list.
    FOOTER = [("合成廣告標題", 147, 1068, 298, 33), ("合成廣告內容", 147, 1108, 308, 26)]
    OTHERS = [(f"unrelated-{index}", f"合成聯絡人{index}") for index in range(4)]

    def test_fixed_footer_below_the_list_does_not_hide_its_end(self) -> None:
        chat = FakeChat(extra_rows=self.OTHERS, extra_texts=self.FOOTER)
        self.assertEqual((self.run_chat(chat).status, chat.opened_rows), ("draft_ready", ["lin"]))

    def test_footer_never_hides_that_results_may_continue(self) -> None:
        # The results reach the footer, so more of them can be behind it.
        reaching = self.OTHERS + [(f"other-{index}", f"{NAME}{index}號") for index in range(6)]
        fixed = [(f"固定文字{index}", 147, 1100 - index * 60, 200, 30) for index in range(5)]
        for label, options in {
            "results reach the footer": {"extra_rows": reaching, "extra_texts": self.FOOTER},
            "footer appeared with the results": {"extra_rows": self.OTHERS, "result_texts": self.FOOTER},
            "footer moved": {"extra_rows": self.OTHERS, "extra_texts": self.FOOTER[:1],
                             "result_texts": [("合成廣告標題", 147, 1108, 298, 33)]},
            "footer is too tall": {"extra_rows": self.OTHERS + [(f"more-{index}", f"其他{index}") for index in range(3)],
                                   "extra_texts": fixed},
        }.items():
            with self.subTest(label):
                self.assert_stopped(FakeChat(**options), "results_may_continue")

    @staticmethod
    def visual_actions(chat: FakeChat) -> list[str]:
        return [arguments["action"] for tool, arguments in chat.calls if tool == "mac_computer_use"]

    def test_unreadable_result_row_is_only_clicked_when_the_caller_allows_it(self) -> None:
        chat = FakeChat(unreadable_rows=True)
        result = self.assert_stopped(chat, "result_click_refused")
        self.assertEqual((result.error_code, result.unchecked_result_click, self.visual_actions(chat)),
                         ("APP_UNRESPONSIVE", False, []))
        chat = FakeChat(unreadable_rows=True)
        result = self.run_chat(chat, allow_unreadable_result_click=True)
        self.assertEqual((result.status, result.unchecked_result_click), ("draft_ready", True))
        self.assertEqual((chat.opened_rows, chat.drafts), (["lin"], [DRAFT]))
        self.assertEqual(self.visual_actions(chat), ["screenshot", "click"])

    def test_replies_inside_a_json_rpc_envelope_give_the_same_result(self) -> None:
        chat = FakeChat(unreadable_rows=True)
        result = open_chat_conversation(
            lambda *args, **options: {"jsonrpc": "2.0", "id": 1, "result": chat(*args, **options)}, app=APP,
            conversation=NAME, draft=DRAFT, search_role="AXTextField", search_label=SEARCH,
            allow_unreadable_result_click=True, clock=chat.clock, sleep=chat.sleep)
        self.assertEqual((result.status, result.unchecked_result_click, chat.drafts), ("draft_ready", True, [DRAFT]))

    def test_readable_rows_keep_the_checked_click(self) -> None:
        chat = FakeChat()
        result = self.run_chat(chat, allow_unreadable_result_click=True)
        self.assertEqual((result.status, result.unchecked_result_click, self.visual_actions(chat)),
                         ("draft_ready", False, []))

    def test_other_refusals_and_the_search_field_never_use_the_unchecked_click(self) -> None:
        for code, message, delivered in (("ACTION_UNSUPPORTED", "The screenshot point targets a password field", False),
                                         ("APP_UNRESPONSIVE", "The target app did not answer", False),
                                         ("APP_UNRESPONSIVE", UNREADABLE, "unknown"),
                                         ("STALE_SCREENSHOT", UNREADABLE, False)):
            chat = FakeChat(fail={"mac_mouse": lambda _fake, arguments, reply=(code, delivered, message):
                                  FakeChat.error(
                                      *reply, retry="fix" if reply[0] == "ACTION_UNSUPPORTED" else "safe") if arguments["y"] > 200 else None})
            with self.subTest(code=code, message=message, delivered=delivered):
                reason = "result_click_refused" if delivered is False else "result_click_unknown"
                self.assert_stopped(chat, reason, allow_unreadable_result_click=True)
                self.assertEqual(self.visual_actions(chat), [])
        chat = FakeChat(fail={"mac_mouse": lambda *_: FakeChat.error("APP_UNRESPONSIVE", message=UNREADABLE)})
        result = self.assert_stopped(chat, "search_field_click_failed", allow_unreadable_result_click=True)
        self.assertEqual((result.error_code, self.visual_actions(chat)), ("APP_UNRESPONSIVE", []))

    def test_unchecked_click_needs_the_same_window_and_the_same_list(self) -> None:
        for change, reason in (({"window_id": 8}, "window_changed"), ({"width": 1719}, "window_changed"),
                               ({"window_frame": None}, "window_changed"), ({"screenshot_id": None}, "screenshot_invalid"),
                               ({"full_resolution": False}, "screenshot_invalid")):
            chat = FakeChat(unreadable_rows=True, visual=change)
            with self.subTest(change=change):
                self.assert_stopped(chat, reason, allow_unreadable_result_click=True)
                self.assertEqual(self.visual_actions(chat), ["screenshot"])

        def moved(fake: FakeChat, data: dict[str, Any]) -> None:
            if fake.visual_id:
                for item in data["recognized_text_candidates"]:
                    item["bounds"]["y"] += 108 if item["bounds"]["y"] > 200 else 0
        chat = FakeChat(unreadable_rows=True, capture=moved)
        self.assert_stopped(chat, "results_changed", allow_unreadable_result_click=True)
        self.assertEqual(self.visual_actions(chat), ["screenshot"])

    def test_unchecked_click_outcomes(self) -> None:
        def answer(reply):
            return lambda _fake, arguments: reply() if arguments["action"] == "click" else None

        def lost():
            raise TimeoutError
        for reply, status, reason, opened, unchecked in (
                (lambda: FakeChat.error("FOCUS_LOST"), "stopped", "result_click_refused", False, False),
                (lost, "outcome_unknown", "result_click_unknown", None, True),
                (lambda: FakeChat.error("OUTCOME_UNKNOWN", "unknown"), "outcome_unknown", "result_click_unknown", None, True)):
            chat = FakeChat(unreadable_rows=True, fail={"mac_computer_use": answer(reply)})
            result = self.run_chat(chat, allow_unreadable_result_click=True)
            with self.subTest(reason=reason, status=status):
                self.assertEqual((result.status, result.reason, result.conversation_opened, result.unchecked_result_click),
                                 (status, reason, opened, unchecked))
                self.assertEqual((self.visual_actions(chat), chat.drafts), (["screenshot", "click"], []))

    def test_wrong_title_after_an_unchecked_click_stops_before_the_draft(self) -> None:
        result = self.assert_stopped(FakeChat(unreadable_rows=True, title="測試家庭群"), "title_not_confirmed",
                                     opened=["lin"], allow_unreadable_result_click=True)
        self.assertTrue(result.unchecked_result_click)

    def test_cancelling_during_the_unchecked_click(self) -> None:
        options = {"allow_unreadable_result_click": True}
        whole = FakeChat(unreadable_rows=True)
        self.run_chat(whole, **options)
        for limit in range(len(whole.calls)):
            chat = FakeChat(unreadable_rows=True)
            result = self.run_chat(chat, cancelled=lambda chat=chat, limit=limit: len(chat.calls) >= limit, **options)
            with self.subTest(limit=limit):
                self.assertEqual((result.status, len(chat.calls)), ("cancelled", limit))
                self.assertEqual(result.conversation_opened is False, not chat.opened_rows)
                self.assertEqual(result.unchecked_result_click, bool(chat.opened_rows))

    def test_old_list_that_only_moved_or_grew_is_not_an_answer(self) -> None:
        def busy(fake: FakeChat, data: dict[str, Any]) -> None:
            if fake.query:
                for item in data["recognized_text_candidates"]:
                    if item["bounds"]["y"] > 200:
                        item["bounds"]["y"] += 60
        self.assert_stopped(FakeChat(delay=999, capture=busy), "results_not_updated")

    def test_click_that_changed_the_foreground_stops(self) -> None:
        def activated(fake: FakeChat, arguments: dict[str, Any]):
            answer = fake.click(arguments)["structuredContent"]
            return FakeChat.ok({**answer, "foreground_changed": True})
        chat = FakeChat(fail={"mac_mouse": activated})
        self.assert_stopped(chat, "search_field_click_failed")
        self.assertEqual(chat.query, "")

    def test_title_seen_only_once_is_not_enough(self) -> None:
        def flash(fake: FakeChat, data: dict[str, Any]) -> None:
            if fake.opened:
                fake.options["title"] = "測試家庭群"
        self.assert_stopped(FakeChat(capture=flash), "title_not_confirmed", opened=["lin"])

    def test_slow_captures_still_need_three_equal_lists(self) -> None:
        chat = FakeChat(capture_seconds=3)
        self.assertEqual(self.run_chat(chat, results_timeout_seconds=60).status, "draft_ready")
        self.assertGreaterEqual(chat.opened_at - chat.typed_at, 12)  # one read-back capture and three equal lists

    def test_answers_about_another_app_or_malformed_matches_stop(self) -> None:
        self.assert_stopped(FakeChat(find={"app": "Other"}), "app_mismatch")
        for match in ({"title": ["x"]}, {"description": {}}, "text"):
            with self.subTest(match=match):
                self.assert_stopped(FakeChat(find={"matches": [match]}), "accessibility_result_invalid")

    def test_search_text_that_reads_back_differently_stops(self) -> None:
        def altered(fake: FakeChat, arguments: dict[str, Any]):
            answer = fake.type_text(arguments)
            fake.query = "測試小"
            return answer
        chat = FakeChat(fail={"mac_type_text": altered})
        self.assertTrue(self.assert_stopped(chat, "search_text_not_confirmed").search_text_left)

    def test_draft_that_cannot_be_read_back_is_unknown(self) -> None:
        chat = FakeChat(fail={"mac_find": lambda fake, _: FakeChat.error("TIMEOUT") if fake.drafts else None})
        result = self.run_chat(chat)
        self.assertEqual((result.status, result.reason, result.draft_written),
                         ("outcome_unknown", "message_field_unavailable", None))
        self.assertEqual(chat.drafts, [DRAFT])


if __name__ == "__main__":
    unittest.main(verbosity=2)
