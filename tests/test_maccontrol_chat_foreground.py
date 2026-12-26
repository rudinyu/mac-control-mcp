"""Offline checks for the chat workflow that takes the screen; no app, window, or real chat is used.

The fake follows WeChat 4.2.1: results appear in a second window only while the app is in front, that window
closes when another app comes forward, a named floating window can be clicked only in front, and activation
moves the focus away from the search field. With ``reading_ends_search`` it follows WeChat 4.2.2, which clears
the search and its focus when the main window is read, and with ``reading_scrolls`` it scrolls the results by a
row each time they are read, as that version does.
"""

from __future__ import annotations

import asyncio
import inspect
import json
import sys
import unittest
from pathlib import Path
from typing import Any, Mapping


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_chat_foreground import (  # noqa: E402
    ChatConversationInputError,
    open_chat_conversation_in_foreground,
    open_chat_conversation_in_foreground_async,
)

APP, BUNDLE, OTHER, THIRD = "Synthetic Chat", "com.example.chat", "com.example.editor", "com.example.notes"
NAME, DRAFT = "測試小林", "合成草稿"
ROWS = ["Contacts", NAME, "Chat History", "測試家庭群", "More", "Search ID", "Internet search results", NAME, "測試小林 蛋糕"]
HEADINGS = {"Contacts", "Group Chats", "Chat History", "Favorites", "More", "Internet search results", "Official Accounts",
            "Most used", "最常使用", "聯絡人", "聊天記錄"}
OPTIONS = dict(app=APP, bundle_id=BUNDLE, conversation=NAME, search_role="AXTextArea", search_label="Search",
               conversation_sections=["Contacts", "Group Chats"],
               other_sections=["Chat History", "Favorites", "More", "Internet search results"])


class FakeChat:
    def __init__(self, **options: Any) -> None:
        self.options, self.now, self.front = options, 0.0, options.get("front", OTHER)
        self.query = self.composer = ""
        self.focused = self.typed_at = self.shot = self.visual_id = None
        self.opened = options.get("opened", "別的對話")
        self.snapshot, self.clicks, self.calls, self.scrolled = 1, [], [], 0

    def clock(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += seconds

    async def sleep_async(self, seconds: float) -> None:
        self.now += seconds

    def __call__(self, tool: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        self.calls.append((tool, dict(arguments)))
        self.now += 0.1
        hook = self.options.get("hook")
        answer = hook(self, tool, arguments) if hook else None
        return getattr(self, tool)(arguments) if answer is None else answer

    async def call_async(self, tool: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        return self(tool, arguments, timeout=timeout)

    @staticmethod
    def ok(data: dict[str, Any]) -> dict[str, Any]:
        return {"isError": False, "structuredContent": data, "content": [{"type": "text", "text": json.dumps(data)}]}

    @staticmethod
    def error(code: str, delivered: Any = False) -> dict[str, Any]:
        body = {"error": {"code": code, "delivered": delivered, "message": "refused", "retry": "refresh"}}
        return {"isError": True, "content": [{"type": "text", "text": json.dumps(body)}]}

    def activate(self, bundle_id: str) -> None:
        self.front, self.focused = bundle_id, None
        if bundle_id != BUNDLE:
            self.query = "" if not self.options.get("keeps_query") else self.query

    def rows(self) -> list[str] | None:
        if not self.query or self.front != BUNDLE or self.options.get("no_results"):
            return None
        late = self.options.get("late_rows")
        return late if late and self.now - self.typed_at > 1 else self.options.get("rows", ROWS)

    def mac_status(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        return self.ok({"screen_locked": False, "input_paused": False, "frontmost_bundle_id": self.front,
                        **self.options.get("status", {})})

    def mac_launch_app(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        if not arguments["background"]:
            self.snapshot += 1
            self.activate(arguments["bundle_id"])
        return self.ok({"launched": False, "active": self.front == arguments["bundle_id"], "message": "ok"})

    def frame(self) -> dict[str, int]:
        return {"x": 456, "y": 217, "width": 368, "height": max(120, 40 * len(self.rows() or []))}

    def mac_window(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        assert arguments["app"] == BUNDLE
        window = {"app": APP, "bundle_id": BUNDLE, "minimized": False}
        listed = [{**window, "ref": f"s{self.snapshot}.1", "window_id": 7,
                   "frame": {"x": 408, "y": 182, "width": 880, "height": 640}}]
        if self.rows() is not None:
            listed.append({**window, "ref": f"s{self.snapshot}.2", "window_id": 9, "frame": self.frame()})
        return self.ok({"windows": listed + self.options.get("extra_windows", []), "complete": True, "truncated": False})

    def mac_find(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        assert arguments["root"] == f"s{self.snapshot}.1"
        if self.options.get("reading_ends_search") and self.focused == "search":
            self.query, self.focused = "", None
        fields = [("Search", self.query, 3), (self.opened, self.composer, 4)]
        return self.ok({"app": APP, "complete": True, "stopped_by": None, "matches": [
            {"role": "AXTextArea", "title": title, "description": "", "value": value, "ref": f"s{self.snapshot}.{number}"}
            for title, value, number in fields if title is not None]})

    def mac_ax_action(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        assert arguments["action"] == "focus"
        self.focused = {f"s{self.snapshot}.3": "search", f"s{self.snapshot}.4": "message"}[arguments["ref"]]
        self.snapshot += 1
        fresh = {"ref": f"s{self.snapshot}.{arguments['ref'].split('.')[1]}"} if self.options.get("focus_ref", True) else {}
        return self.ok({"delivered": True, "verified": True, "message": "focused", **fresh})

    def mac_type_text(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        wanted = {f"s{self.snapshot}.3": "search", f"s{self.snapshot}.4": "message"}.get(arguments["field"])
        if wanted is None or self.focused != wanted or self.front != BUNDLE:
            return self.error("FOCUS_LOST")
        if wanted == "search":
            self.query, self.typed_at = arguments["text"], self.now
        else:
            self.composer = arguments["text"]
        self.snapshot += 1
        return self.ok({"event_posted": True, "foreground_changed": False, "message": "typed",
                        "verified": self.options.get("typing_verified", True)})

    def mac_ui_tree(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        assert arguments["root"] == f"s{self.snapshot}.2"
        rows = [{"role": "AXStaticText", "title": "" if index < self.scrolled else row, "description": ""}
                for index, row in enumerate(self.rows() or [])]
        self.scrolled += self.options.get("reading_scrolls", 0)
        return self.ok({"app": APP, "root": arguments["root"], "complete": True, "truncated": False,
                        "tree": {"role": "AXWindow", "title": "", "children": [{"role": "AXList", "children": rows}]},
                        **self.options.get("tree", {})})

    def mac_screenshot_markup(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        assert arguments["background"] is True
        self.shot, frame = f"shot-{self.now}", self.frame()
        shown = self.options.get("picture", self.rows())[self.scrolled:]
        return self.ok({"width": 736, "height": frame["height"] * 2, "window_frame": frame, "window_id": 9,
                        "window": arguments["window"], "background": True, "full_resolution": True, "ocr": True,
                        "coordinate_space": "window", "screenshot_id": self.shot, "changed_during_capture": False,
                        "recognized_text_candidates": [
                            {"text": row, "bounds": {"x": 72 if row in HEADINGS else 160, "y": 80 * index + 20, "width": 100, "height": 28},
                             "confidence": 0.5, "screenshot_id": self.shot, "text_truncated": False}
                            for index, row in enumerate(shown)]})

    def mac_computer_use(self, arguments: Mapping[str, Any]) -> dict[str, Any]:
        assert (arguments["window_id"], arguments["background"], arguments["app"]) == (9, False, BUNDLE)
        if arguments["action"] == "screenshot":
            self.visual_id, frame = "visual", self.frame()
            return self.ok({"window_id": 9, "background": False, "full_resolution": True, "width": 736,
                            "height": frame["height"] * 2, "window_frame": frame, "screenshot_id": "visual",
                            "coordinate_space": "image_pixels_top_left", **self.options.get("visual", {})})
        assert arguments["action"] in ("click", "scroll") and arguments["screenshot_id"] == self.visual_id
        self.visual_id = None
        if arguments["action"] == "scroll":
            self.snapshot += 1
            self.scrolled = max(0, self.scrolled - self.options.get("scroll_rows", 1))
            return self.ok({"event_posted": True, "delivered": "unknown", "screenshot_id": "after-scroll"})
        index = arguments["y"] // 80 + self.scrolled
        row = (self.rows() or [])[index]
        self.clicks.append((index, row))
        self.opened, self.query = self.options.get("opens", row), ""
        self.snapshot += 1
        return self.error("OUTCOME_UNKNOWN", delivered="unknown")


class ForegroundChatTests(unittest.TestCase):
    def run_chat(self, chat: FakeChat, *, draft: str | None = DRAFT, front: str = OTHER, **options: Any):
        result = open_chat_conversation_in_foreground(
            chat, draft=draft, clock=chat.clock, sleep=chat.sleep, **{**OPTIONS, **options})
        self.assertEqual(chat.front, front)
        self.assertFalse(result.sent)
        serialized = json.dumps(result.as_dict(), ensure_ascii=False)
        self.assertNotIn(NAME, serialized)
        self.assertNotIn(DRAFT, serialized)
        tools = [tool for tool, _ in chat.calls]
        self.assertNotIn("mac_key", tools)
        self.assertLessEqual(len(chat.clicks), 1)
        return result

    def assert_stopped(self, chat: FakeChat, reason: str, *, clicks: int = 0, **options: Any):
        result = self.run_chat(chat, **options)
        self.assertEqual((result.reason, len(chat.clicks), chat.composer), (reason, clicks, ""))
        self.assertEqual(result.status, "outcome_unknown" if result.conversation_opened is None else "stopped")
        return result

    def test_contact_is_opened_and_the_earlier_app_comes_back(self) -> None:
        chat = FakeChat()
        self.assertEqual(self.run_chat(chat).as_dict(), {
            "status": "draft_ready", "reason": None, "error_code": None, "match_count": 1, "search_text_left": False,
            "already_open": False, "conversation_opened": True, "title_verified": True, "draft_written": True,
            "previous_app_restored": True, "sent": False})
        # Row 1 is the contact; row 7 is a web suggestion with the same words.
        self.assertEqual((chat.clicks, chat.composer), ([(1, NAME)], DRAFT))

    def test_app_that_ends_its_search_when_the_window_is_read(self) -> None:
        chat = FakeChat(reading_ends_search=True)
        self.assertEqual((self.run_chat(chat).status, chat.clicks, chat.composer), ("draft_ready", [(1, NAME)], DRAFT))
        # Without the new ref the field has to be found again, which ends the search; nothing is typed then.
        refused = self.assert_stopped(FakeChat(reading_ends_search=True, focus_ref=False), "search_text_refused")
        self.assertEqual((refused.error_code, refused.search_text_left), ("FOCUS_LOST", False))
        # Text that the server could not confirm is read back, and never searched for when it is gone.
        self.assert_stopped(FakeChat(reading_ends_search=True, typing_verified=False), "search_text_not_confirmed")

    def test_results_that_scroll_when_they_are_read(self) -> None:
        for step in (1, 2, 4):
            with self.subTest(step=step):
                chat = FakeChat(reading_ends_search=True, reading_scrolls=step)
                self.assertEqual((self.run_chat(chat).status, chat.clicks, chat.composer),
                                 ("draft_ready", [(1, NAME)], DRAFT))
        # A list that cannot be scrolled back never shows the whole section, so nothing is clicked.
        self.assert_stopped(FakeChat(reading_scrolls=2, scroll_rows=0), "conversation_not_found",
                            results_timeout_seconds=30.0)

    def test_results_are_read_again_from_the_top_when_a_section_arrives_late(self) -> None:
        def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> None:
            if tool == "mac_status" and any(called == "mac_ui_tree" for called, _ in chat.calls):
                chat.options["rows"] = ROWS
        chat = FakeChat(rows=["Contacts", NAME], reading_scrolls=1, hook=hook)
        self.assertEqual((self.run_chat(chat, results_timeout_seconds=30.0).status, chat.clicks), ("draft_ready", [(1, NAME)]))

    def test_older_server_or_unconfirmed_typing_reads_the_field_again(self) -> None:
        for options in ({"focus_ref": False}, {"typing_verified": False}):
            with self.subTest(options=options):
                self.assertEqual(self.run_chat(FakeChat(**options)).status, "draft_ready")

    def test_async_route_gives_the_same_result(self) -> None:
        chat = FakeChat()
        result = asyncio.run(open_chat_conversation_in_foreground_async(
            chat.call_async, draft=DRAFT, clock=chat.clock, sleep=chat.sleep_async, **OPTIONS))
        self.assertEqual((result, chat.front), (self.run_chat(FakeChat()), OTHER))

    def test_without_a_draft_nothing_is_typed_into_the_message_field(self) -> None:
        chat = FakeChat()
        self.assertEqual((self.run_chat(chat, draft=None).status, chat.composer), ("opened", ""))
        self.assertEqual([tool for tool, _ in chat.calls].count("mac_type_text"), 1)

    def test_a_web_suggestion_with_the_exact_name_is_never_clicked(self) -> None:
        rows = ["Chat History", "測試家庭群", "Internet search results", NAME]
        self.assertEqual(self.assert_stopped(FakeChat(rows=rows), "conversation_not_found").match_count, 0)

    def test_a_recently_opened_chat_moves_to_another_section(self) -> None:
        # WeChat 4.2.1 shows a contact under "Most used" instead of "Contacts" once it was opened from a search.
        rows = ["Most used", *ROWS[1:]]
        self.assert_stopped(FakeChat(rows=rows), "conversation_not_found")
        chat = FakeChat(rows=rows)
        result = self.run_chat(chat, conversation_sections=["Contacts", "Group Chats", "Most used"])
        self.assertEqual((result.status, result.match_count, len(chat.clicks)), ("draft_ready", 1, 1))

    def test_headings_in_another_language(self) -> None:
        for heading in ("聯絡人", "最常使用"):
            with self.subTest(heading=heading):
                chat = FakeChat(rows=[heading, NAME, "聊天記錄", "測試家庭群"])
                result = self.run_chat(chat, conversation_sections=["聯絡人", "最常使用"], other_sections=["聊天記錄"])
                self.assertEqual((result.status, len(chat.clicks)), ("draft_ready", 1))

    def test_two_conversations_with_the_name_stop(self) -> None:
        rows = ["Contacts", NAME, "Group Chats", NAME, "More", "Search ID"]
        self.assertEqual(self.assert_stopped(FakeChat(rows=rows), "conversation_ambiguous").match_count, 2)

    def test_hidden_rows_stop(self) -> None:
        for rows in (["Contacts", NAME], ["Contacts", NAME, "View All(9)", "More", "Search ID"]):
            with self.subTest(rows=rows):
                self.assert_stopped(FakeChat(rows=rows), "results_may_continue")
        self.assert_stopped(FakeChat(rows=["Contacts", NAME, "More", "Contacts", "More"]), "results_unclear")

    def test_late_second_match_is_seen_before_the_click(self) -> None:
        late = ["Contacts", NAME, NAME, "More", "Search ID"]
        self.assert_stopped(FakeChat(late_rows=late), "conversation_ambiguous")

    def test_list_that_changes_after_the_last_picture_is_not_clicked(self) -> None:
        def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> None:
            if tool == "mac_computer_use" and arguments["action"] == "screenshot":
                chat.options["late_rows"] = [NAME, *ROWS[1:]]
        self.assert_stopped(FakeChat(hook=hook), "results_changed")

    def test_picture_must_show_the_name_in_the_same_section(self) -> None:
        for picture in (["Contacts", "其他", *ROWS[2:]], [NAME, "Contacts", "Chat History"], ["Contacts", NAME]):
            with self.subTest(picture=picture):
                self.assert_stopped(FakeChat(picture=picture), "result_not_readable")

    def test_wrong_conversation_gets_no_draft_and_no_second_click(self) -> None:
        self.assertIsNone(self.assert_stopped(FakeChat(opens="測試家庭群"), "title_not_confirmed", clicks=1)
                          .conversation_opened)

    def test_a_listed_hint_after_the_name_is_accepted(self) -> None:
        hint, hints = "Hold touchpad to input by voice", {"composer_title_hints": ["Hold touchpad to input by voice"]}
        chat = FakeChat(opens=NAME + hint)
        self.assertEqual((self.run_chat(chat, **hints).status, chat.composer), ("draft_ready", DRAFT))
        self.assertTrue(self.run_chat(FakeChat(opened=NAME + hint), **hints).already_open)
        # The app may show the hint at one moment and leave it out at the next.
        def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> None:
            if tool == "mac_find" and chat.clicks:
                chat.opened = NAME if chat.opened != NAME else NAME + hint
        self.assertEqual(self.run_chat(FakeChat(hook=hook), **hints).status, "draft_ready")

    def test_any_other_text_around_the_name_is_refused(self) -> None:
        hint = "Hold touchpad to input by voice"
        self.assert_stopped(FakeChat(opens=NAME + hint), "title_not_confirmed", clicks=1)
        for title in (NAME + "2" + hint, "測試家庭群" + hint, hint, hint + NAME, NAME + hint + "2", NAME + hint + hint,
                      NAME + hint.lower(), NAME + hint[:-1]):
            with self.subTest(title=title):
                self.assert_stopped(FakeChat(opens=title), "title_not_confirmed", clicks=1, composer_title_hints=[hint])

    def test_existing_draft_is_kept(self) -> None:
        chat = FakeChat()
        chat.composer = "別人的草稿"
        self.assertEqual((self.run_chat(chat).reason, chat.composer), ("message_field_not_empty", "別人的草稿"))

    def test_user_switching_apps_stops_and_keeps_the_users_choice(self) -> None:
        def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> None:
            if tool == "mac_ui_tree":
                chat.activate(THIRD)
        result = self.assert_stopped(FakeChat(hook=hook), "chat_app_not_in_front", front=THIRD)
        self.assertIsNone(result.previous_app_restored)

    def test_every_failing_step_gives_the_screen_back(self) -> None:
        for tool in ("mac_find", "mac_ax_action", "mac_type_text", "mac_window", "mac_ui_tree",
                     "mac_screenshot_markup", "mac_computer_use"):
            for raises in (False, True):
                with self.subTest(tool=tool, raises=raises):
                    def hook(chat: FakeChat, called: str, arguments: Mapping[str, Any]) -> Any:
                        if called != tool or chat.front != BUNDLE:
                            return None
                        if raises:
                            raise RuntimeError("transport failed")
                        return chat.error("TIMEOUT")
                    chat = FakeChat(hook=hook)
                    self.assertIn(self.run_chat(chat).status, ("stopped", "outcome_unknown"))
                    self.assertEqual((chat.clicks, chat.composer), ([], ""))

    def test_unapproved_earlier_app_stops_before_anything_changes(self) -> None:
        def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> Any:
            if tool == "mac_launch_app" and arguments["bundle_id"] == OTHER:
                return chat.error("PERMISSION_DENIED")
        chat = FakeChat(hook=hook)
        self.assert_stopped(chat, "previous_app_not_available")
        self.assertFalse(any(arguments.get("background") is False for _, arguments in chat.calls))

    def test_locked_or_paused_mac_is_left_alone(self) -> None:
        self.assert_stopped(FakeChat(status={"screen_locked": True}), "screen_locked")
        self.assert_stopped(FakeChat(status={"input_paused": True}), "input_paused")

    def test_failure_to_return_is_reported(self) -> None:
        def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> Any:
            if tool == "mac_launch_app" and arguments["bundle_id"] == OTHER and not arguments["background"]:
                return chat.error("TIMEOUT")
        result = self.run_chat(FakeChat(hook=hook), front=BUNDLE)
        self.assertEqual((result.status, result.previous_app_restored), ("draft_ready", False))

    def test_chat_app_already_in_front_stays_there(self) -> None:
        result = self.run_chat(FakeChat(front=BUNDLE), front=BUNDLE)
        self.assertEqual((result.status, result.previous_app_restored), ("draft_ready", None))

    def test_leftover_search_text_is_reported(self) -> None:
        self.assertTrue(self.run_chat(FakeChat(no_results=True, keeps_query=True)).search_text_left)

    def test_already_open_conversation_is_reported(self) -> None:
        self.assertTrue(self.run_chat(FakeChat(opened=NAME)).already_open)

    def test_cancelling_at_any_step_gives_the_screen_back(self) -> None:
        total = len((lambda chat: (self.run_chat(chat), chat.calls)[1])(FakeChat()))
        for stop_at in range(total):
            with self.subTest(stop_at=stop_at):
                chat = FakeChat()
                self.run_chat(chat, cancelled=lambda: len(chat.calls) >= stop_at)

    def test_interrupted_reading_gives_the_screen_back(self) -> None:
        def interrupt(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> None:
            if tool == "mac_ui_tree":
                raise KeyboardInterrupt
        chat = FakeChat(hook=interrupt)
        with self.assertRaises(KeyboardInterrupt):
            open_chat_conversation_in_foreground(chat, draft=DRAFT, clock=chat.clock, sleep=chat.sleep, **OPTIONS)
        self.assertEqual(chat.front, OTHER)

    def test_interruption_at_every_call_gives_the_screen_back(self) -> None:
        total = len((lambda chat: (self.run_chat(chat), chat.calls)[1])(FakeChat()))
        for stop_at in range(1, total + 1):
            def interrupt(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> None:
                if len(chat.calls) == stop_at:
                    raise KeyboardInterrupt
            with self.subTest(stop_at=stop_at):
                chat = FakeChat(hook=interrupt)
                with self.assertRaises(KeyboardInterrupt):
                    open_chat_conversation_in_foreground(chat, draft=DRAFT, clock=chat.clock, sleep=chat.sleep, **OPTIONS)
                self.assertEqual(chat.front, OTHER)

    def test_cancelled_task_finishes_its_call_and_gives_the_screen_back(self) -> None:
        total = len((lambda chat: (self.run_chat(chat), chat.calls)[1])(FakeChat()))

        async def run(chat: FakeChat, stop_at: int, times: int) -> Any:
            broken = False

            async def transport(tool: str, arguments: Mapping[str, Any], *, timeout: float) -> Any:
                # Like a real session, this one is unusable once a call was broken off.
                nonlocal broken
                assert not broken
                try:
                    for _ in range(times if len(chat.calls) == stop_at - 1 else 0):
                        task.cancel()
                        await asyncio.sleep(0)
                    await asyncio.sleep(0)
                except asyncio.CancelledError:
                    broken = True
                    raise
                return chat(tool, arguments, timeout=timeout)
            task = asyncio.ensure_future(open_chat_conversation_in_foreground_async(
                transport, draft=DRAFT, clock=chat.clock, sleep=chat.sleep_async, **OPTIONS))
            return await asyncio.wait_for(asyncio.shield(task), 10)

        for stop_at in range(1, total + 1):
            for times in (1, 3):
                with self.subTest(stop_at=stop_at, times=times):
                    chat = FakeChat()
                    result = asyncio.run(run(chat, stop_at, times))
                    self.assertEqual(chat.front, OTHER)
                    self.assertIn(result.status, ("cancelled", "draft_ready"))
                    self.assertIn(result.previous_app_restored, (True,) if chat.clicks else (True, None))

    def test_dead_session_uses_the_recovery_route_to_give_the_screen_back(self) -> None:
        def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> None:
            if tool == "mac_ui_tree":
                chat.options["dead"] = True
            if chat.options.get("dead"):
                raise TimeoutError
        chat = FakeChat(hook=hook)

        def fresh(tool: str, arguments: Mapping[str, Any], *, timeout: float) -> Any:
            self.assertIn(tool, ("mac_status", "mac_launch_app"))
            return getattr(chat, tool)(arguments)
        self.assertTrue(self.run_chat(chat, recovery_transport=fresh).previous_app_restored)
        self.assertIs(self.run_chat(FakeChat(hook=hook), front=BUNDLE).previous_app_restored, False)

    def test_chat_app_that_comes_forward_late_is_sent_back(self) -> None:
        def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> Any:
            if tool == "mac_launch_app" and arguments["bundle_id"] == BUNDLE:
                chat.options["late_at"] = len(chat.calls) + 2
                return chat.ok({"launched": False, "active": False, "message": "requested"})
            if len(chat.calls) == chat.options.get("late_at"):
                chat.activate(BUNDLE)
        self.assertTrue(self.assert_stopped(FakeChat(hook=hook), "chat_app_not_in_front").previous_app_restored)

    def test_draft_that_shows_late_is_confirmed_and_a_missing_one_is_unknown(self) -> None:
        def typing(delay: int):
            def hook(chat: FakeChat, tool: str, arguments: Mapping[str, Any]) -> Any:
                if tool == "mac_type_text" and arguments["text"] == DRAFT:
                    chat.options["arrives"] = len(chat.calls) + delay
                    return chat.error("OUTCOME_UNKNOWN", delivered="unknown")
                if len(chat.calls) == chat.options.get("arrives"):
                    chat.composer = DRAFT
            return hook
        self.assertEqual(self.run_chat(FakeChat(hook=typing(4))).status, "draft_ready")
        result = self.run_chat(FakeChat(hook=typing(999)))
        self.assertEqual((result.status, result.reason, result.draft_written), ("outcome_unknown", "draft_not_confirmed", None))

    def test_name_below_an_unlisted_heading_is_not_clicked(self) -> None:
        rows = ["Contacts", "別人", "Official Accounts", NAME, "More", "Search ID"]
        self.assert_stopped(FakeChat(rows=rows), "result_not_readable")

    def test_invalid_arguments_call_nothing(self) -> None:
        for change in ({"draft": "第一行\n第二行"}, {"draft": "a\u2028b"}, {"draft": "a\u2029b"}, {"recovery_transport": 1},
                       {"bundle_id": "chat"}, {"conversation_sections": "Contacts"},
                       {"other_sections": ["Contacts"]}, {"conversation": "More"}, {"conversation": "Search"},
                       {"settle_seconds": 20}, {"other_sections": []}, {"composer_title_hints": "hint"},
                       {"composer_title_hints": [""]}, {"composer_title_hints": [" hint"]}):
            with self.subTest(change=change):
                chat = FakeChat()
                with self.assertRaises(ChatConversationInputError):
                    open_chat_conversation_in_foreground(chat, **{**OPTIONS, **change})
                self.assertEqual(chat.calls, [])

    def test_both_routes_take_the_same_options(self) -> None:
        routes = (open_chat_conversation_in_foreground, open_chat_conversation_in_foreground_async)
        self.assertEqual(*[[(name, parameter.default) for name, parameter in inspect.signature(route).parameters.items()
                            if name != "sleep"] for route in routes])


if __name__ == "__main__":
    unittest.main()
