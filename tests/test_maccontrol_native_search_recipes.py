"""Offline contracts for fixed LINE and WeChat native search recipes."""

from __future__ import annotations

import asyncio
import base64
import json
import sys
import unittest
from unittest.mock import patch
from collections.abc import Mapping
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_native_app_workflow import (
    ACTION_TOOL,
    FIND_TOOL,
    WAIT_TOOL,
    NativeSearchWorkflowInputError,
)
from clients.maccontrol_native_app_visual_handoff import COMPUTER_USE_TOOL, READY_FOR_REVIEW
from clients.maccontrol_native_search_recipes import (
    NATIVE_SEARCH_RECIPE_REGISTRY,
    run_native_search_recipe,
    run_native_search_recipe_async,
    run_native_search_recipe_with_visual_handoff,
    run_native_search_recipe_with_visual_handoff_async,
)


LINE_APP = "LINE"
WECHAT_APP = "WeChat"
WECHAT_BUNDLE_ID = "com.tencent.xinWeChat"
QUERY = "SYNTHETIC_QUERY_SENTINEL"
ACTION_MESSAGE = "SYNTHETIC_ACTION_MESSAGE_SENTINEL"
JPEG = base64.b64encode(
    b"\xff\xd8\xff\xc0\x00\x11\x08\x00\x30\x00\x40"
    b"\x03\x01\x11\x00\x02\x11\x00\x03\x11\x00\xff\xd9"
).decode("ascii")
RECIPE_VERSIONS = {LINE_APP: "26.6.0", WECHAT_APP: "4.2.1"}
_MATCHING_VERSION = object()


def _reply(data: dict[str, Any]) -> dict[str, Any]:
    return {
        "content": [{"type": "text", "text": json.dumps(data, separators=(",", ":"))}],
        "structuredContent": data,
    }


def _find(
    app: str,
    role: str,
    label: str,
    snapshot: str,
    value: str,
    *,
    app_version: Any = _MATCHING_VERSION,
    include_app_version: bool = True,
) -> dict[str, Any]:
    data: dict[str, Any] = {
        "app": app,
        "snapshot": snapshot,
        "matches": [{
            "role": role,
            "title": label,
            "description": "",
            "value": value,
            "ref": f"{snapshot}.1",
            "actions": ["set_value"],
        }],
        "complete": True,
        "stopped_by": None,
    }
    if include_app_version:
        data["app_version"] = RECIPE_VERSIONS[app] if app_version is _MATCHING_VERSION else app_version
    return _reply(data)


def _responses(app: str, role: str, label: str, query: str) -> list[dict[str, Any]]:
    return [
        _find(app, role, label, "before001", "previous value"),
        _reply({
            "delivered": True,
            "verified": True,
            "checked": "AXValue",
            "opened": [],
            "closed": [],
            "foreground_app_before": "Synthetic Other App",
            "foreground_app_after": "Synthetic Other App",
            "foreground_changed": False,
            "message": ACTION_MESSAGE,
        }),
        _reply({
            "app": app,
            "state": "present",
            "waited_seconds": 0.1,
            "snapshot": "wait001",
            "matches": [{
                "role": role,
                "title": label,
                "description": "",
                "value": query,
                "ref": "wait001.1",
                "actions": ["set_value"],
            }],
        }),
        _find(app, role, label, "after001", query),
    ]


def _empty_find(app: str) -> dict[str, Any]:
    return _reply({
        "app": app,
        "app_version": RECIPE_VERSIONS[app],
        "snapshot": None,
        "matches": [],
        "complete": True,
        "stopped_by": None,
    })


def _action_error(code: str, delivered: bool | str, message: str) -> dict[str, Any]:
    return {
        "isError": True,
        "content": [{"type": "text", "text": json.dumps({"error": {
            "code": code,
            "delivered": delivered,
            "retry": "check" if delivered == "unknown" else "fix",
            "message": message,
        }}, separators=(",", ":"))}],
    }


def _screenshot_reply(app: str) -> dict[str, Any]:
    metadata = {
        "action": "screenshot",
        "app": app,
        "bundle_id": "test.synthetic.native-search",
        "pid": 123,
        "window_id": 45,
        "background": True,
        "mode": "background_window",
        "full_resolution": False,
        "capture_method": "screencapturekit",
        "coordinate_space": "image_pixels_top_left",
        "width": 64,
        "height": 48,
        "image_width": 64,
        "image_height": 48,
        "screenshot_id": "fresh-recipe-screen-001",
        "keyboard_ready": False,
        "event_posted": False,
        "delivered": False,
        "verified": False,
        "foreground_app_before": "Synthetic Foreground",
        "foreground_app_after": "Synthetic Foreground",
        "foreground_changed": False,
        "message": "SYNTHETIC_SCREENSHOT_MESSAGE_SENTINEL",
        "code": None,
        "retry": None,
        "reason": None,
        "evidence": ["validated_window_pixels"],
    }
    return {
        "isError": False,
        "content": [
            {"type": "text", "text": json.dumps(metadata, separators=(",", ":"))},
            {"type": "image", "mimeType": "image/jpeg", "data": JPEG},
        ],
        "structuredContent": metadata,
    }


def _skip_unreadable(reply: dict[str, Any], *, only: bool = True) -> dict[str, Any]:
    reply["structuredContent"]["complete"] = False
    reply["structuredContent"]["stopped_by"] = "read_error"
    if only:
        reply["structuredContent"]["only_unreadable_elements"] = True
    reply["content"][0]["text"] = json.dumps(reply["structuredContent"], separators=(",", ":"))
    return reply


def _non_handoff_cases(app: str, role: str, label: str) -> list[tuple[str, list[Any]]]:
    unique = _find(app, role, label, "before001", "previous value")
    ambiguous = _find(app, role, label, "before001", "previous value")
    ambiguous["structuredContent"]["matches"].append({
        **ambiguous["structuredContent"]["matches"][0],
        "ref": "before001.2",
    })
    ambiguous["content"][0]["text"] = json.dumps(ambiguous["structuredContent"], separators=(",", ":"))
    incomplete = _find(app, role, label, "before001", "previous value")
    incomplete["structuredContent"]["complete"] = False
    incomplete["structuredContent"]["stopped_by"] = "match_limit"
    incomplete["content"][0]["text"] = json.dumps(incomplete["structuredContent"], separators=(",", ":"))
    incomplete_unknown_version = _find(
        app, role, label, "before001", "previous value", app_version=None,
    )
    incomplete_unknown_version["structuredContent"]["complete"] = False
    incomplete_unknown_version["structuredContent"]["stopped_by"] = "match_limit"
    incomplete_unknown_version["content"][0]["text"] = json.dumps(
        incomplete_unknown_version["structuredContent"], separators=(",", ":"),
    )
    malformed_mismatched_version = _find(
        app, role, label, "before001", "previous value", app_version="99.0",
    )
    malformed_mismatched_version["structuredContent"]["matches"][0]["role"] = "AXOther"
    malformed_mismatched_version["content"][0]["text"] = json.dumps(
        malformed_mismatched_version["structuredContent"], separators=(",", ":"),
    )
    malformed_app_version = _find(
        app, role, label, "before001", "previous value", app_version={"bad": "version"},
    )
    outcome_unknown = _action_error("OUTCOME_UNKNOWN", "unknown", "Result must be observed.")
    permission_denied = _action_error("PERMISSION_DENIED", False, "AX permission denied.")
    stale_ref = _action_error("STALE_REF", False, "The AX reference is stale.")
    return [
        ("ambiguous", [ambiguous]),
        ("incomplete", [incomplete]),
        ("incomplete_unknown_version", [incomplete_unknown_version]),
        ("malformed_mismatched_version", [malformed_mismatched_version]),
        ("malformed_app_version", [malformed_app_version]),
        ("permission_denied", [unique, permission_denied]),
        ("stale_ref", [_find(app, role, label, "before001", "previous value"), stale_ref]),
        ("initial_timeout", [TimeoutError("SYNTHETIC_FIND_TIMEOUT_SENTINEL")]),
        ("unknown_action", [
            _find(app, role, label, "before001", "previous value"),
            outcome_unknown,
            _find(app, role, label, "after0001", QUERY),
        ]),
    ]


class FakeTransport:
    def __init__(self, responses: list[Any]):
        self.responses = list(responses)
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Any:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        return response


class FakeAsyncTransport:
    def __init__(self, responses: list[Any]):
        self.responses = list(responses)
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Any:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        response = self.responses.pop(0)
        if isinstance(response, BaseException):
            raise response
        return response


class NativeSearchRecipeTests(unittest.TestCase):
    def test_registry_records_exact_locators_and_required_versions(self) -> None:
        self.assertEqual(
            {
                name: (
                    recipe.observed_app_display_name,
                    recipe.required_app_version,
                    recipe.role,
                    recipe.label,
                )
                for name, recipe in NATIVE_SEARCH_RECIPE_REGISTRY.items()
            },
            {
                "line": ("LINE", None, "AXTextField", "搜尋聊天和訊息"),
                "wechat": ("WeChat", ("4.2.1", "4.2.2"), "AXTextArea", "Search"),
                "wechat-zh-hant": ("WeChat", "4.2.2", "AXTextArea", "搜尋"),
            },
        )
        with self.assertRaises(TypeError):
            NATIVE_SEARCH_RECIPE_REGISTRY["other"] = NATIVE_SEARCH_RECIPE_REGISTRY["line"]  # type: ignore[index]

    def test_sync_recipe_uses_exact_locator_once_and_returns_private_result(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["line"]
        transport = FakeTransport(_responses(LINE_APP, recipe.role, recipe.label, QUERY))

        result = run_native_search_recipe(
            transport,
            "line",
            app=LINE_APP,
            value=QUERY,
            wait_timeout_seconds=2.0,
            request_timeout_seconds=3.0,
        )

        self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL, ACTION_TOOL, WAIT_TOOL, FIND_TOOL])
        self.assertEqual(transport.calls[0][1], {
            "app": LINE_APP, "role": "AXTextField", "text": "搜尋聊天和訊息", "exact": True, "limit": 50,
        })
        self.assertEqual(transport.calls[1][1], {
            "app": LINE_APP,
            "ref": "before001.1",
            "action": "set_value",
            "value": QUERY,
            "background": True,
        })
        self.assertEqual(transport.calls[2][1], {
            "app": LINE_APP,
            "role": "AXTextField",
            "text": QUERY,
            "exact": True,
            "state": "present",
            "timeout_seconds": 2.0,
        })
        self.assertEqual(transport.calls[3][1], transport.calls[0][1])
        self.assertEqual([timeout for _, _, timeout in transport.calls], [3.0, 3.0, 3.0, 3.0])
        self.assertEqual(result.status, "verified")
        self.assertTrue(result.verified)
        rendered = json.dumps(result.as_dict(), ensure_ascii=False)
        for secret in (LINE_APP, QUERY, ACTION_MESSAGE, "搜尋聊天和訊息", "previous value"):
            self.assertNotIn(secret, rendered)

    def test_async_recipe_uses_wechat_ax_text_area_and_fresh_readback(self) -> None:
        async def exercise() -> None:
            recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat"]
            transport = FakeAsyncTransport(_responses(WECHAT_APP, recipe.role, recipe.label, QUERY))

            result = await run_native_search_recipe_async(
                transport,
                "wechat",
                app=WECHAT_APP,
                value=QUERY,
                wait_timeout_seconds=2.0,
                request_timeout_seconds=3.0,
            )

            self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL, ACTION_TOOL, WAIT_TOOL, FIND_TOOL])
            self.assertEqual(transport.calls[0][1], {
                "app": WECHAT_BUNDLE_ID, "role": "AXTextArea", "text": "Search", "exact": True, "limit": 50,
            })
            self.assertEqual(transport.calls[1][1]["action"], "set_value")
            self.assertEqual(transport.calls[1][1]["background"], True)
            self.assertEqual(transport.calls[2][1]["timeout_seconds"], 2.0)
            self.assertEqual(transport.calls[3][1], transport.calls[0][1])
            self.assertEqual(result.status, "verified")
            self.assertTrue(result.verified)
            rendered = json.dumps(result.as_dict(), ensure_ascii=False)
            for secret in (WECHAT_APP, QUERY, ACTION_MESSAGE, "Search", "previous value"):
                self.assertNotIn(secret, rendered)

        asyncio.run(exercise())

    def test_sync_visual_recipe_uses_exact_line_locator_and_hands_off_structural_failure(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["line"]
        transport = FakeTransport([
            _find(LINE_APP, recipe.role, recipe.label, "before001", "previous value"),
            _action_error(
                "ACTION_UNSUPPORTED",
                False,
                "The target does not offer set_value now; no action was sent.",
            ),
            _screenshot_reply(LINE_APP),
        ])

        result = run_native_search_recipe_with_visual_handoff(
            transport,
            "line",
            app=LINE_APP,
            value=QUERY,
            wait_timeout_seconds=2.0,
            request_timeout_seconds=3.0,
        )

        self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL, ACTION_TOOL, COMPUTER_USE_TOOL])
        self.assertEqual(transport.calls[0][1], {
            "app": LINE_APP, "role": "AXTextField", "text": "搜尋聊天和訊息", "exact": True, "limit": 50,
        })
        self.assertEqual(transport.calls[1][1], {
            "app": LINE_APP,
            "ref": "before001.1",
            "action": "set_value",
            "value": QUERY,
            "background": True,
        })
        self.assertEqual(transport.calls[2], (
            COMPUTER_USE_TOOL,
            {"app": LINE_APP, "action": "screenshot", "background": True},
            3.0,
        ))
        self.assertEqual(result.status, READY_FOR_REVIEW)
        self.assertEqual(result.workflow_status, "visual_handoff")
        self.assertTrue(result.action_attempted)
        self.assertEqual(result.screenshot_id, "fresh-recipe-screen-001")
        self.assertEqual(result.image_content, _screenshot_reply(LINE_APP)["content"][1])

    def test_sync_visual_recipe_hands_off_for_unsupported_locator_without_action(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat"]
        locator = _find(WECHAT_APP, recipe.role, recipe.label, "before001", "")
        locator["structuredContent"]["matches"][0]["actions"] = ["press"]
        locator["content"][0]["text"] = json.dumps(locator["structuredContent"], separators=(",", ":"))
        transport = FakeTransport([locator, _screenshot_reply(WECHAT_APP)])

        result = run_native_search_recipe_with_visual_handoff(
            transport, "wechat", app=WECHAT_APP, value=QUERY,
        )

        self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])
        self.assertEqual(transport.calls[0][1], {
            "app": WECHAT_BUNDLE_ID, "role": "AXTextArea", "text": "Search", "exact": True, "limit": 50,
        })
        self.assertEqual(transport.calls[1][1], {
            "app": WECHAT_BUNDLE_ID, "action": "screenshot", "background": True,
        })
        self.assertEqual(result.status, READY_FOR_REVIEW)
        self.assertFalse(result.action_attempted)

    def test_line_works_with_any_version_and_unreadable_elements(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["line"]
        versions = ({"app_version": "26.7.0"}, {"app_version": "99.0"}, {"app_version": None}, {"include_app_version": False})
        for version in versions:
            for skipped in (False, True):
                with self.subTest(version=version, skipped=skipped):
                    responses = _responses(LINE_APP, recipe.role, recipe.label, QUERY)
                    responses[0] = _find(LINE_APP, recipe.role, recipe.label, "before001", "previous value", **version)
                    if skipped:
                        for reply in (responses[0], responses[3]):
                            _skip_unreadable(reply)
                    transport = FakeTransport(responses)
                    result = run_native_search_recipe(transport, "line", app=LINE_APP, value=QUERY)
                    self.assertEqual(result.status, "verified")
                    self.assertTrue(result.verified)

    def test_a_partial_line_search_acts_only_on_one_exact_field(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["line"]
        none = _skip_unreadable(_empty_find(LINE_APP))
        two = _find(LINE_APP, recipe.role, recipe.label, "before001", "old")
        two["structuredContent"]["matches"].append({**two["structuredContent"]["matches"][0], "ref": "before001.2"})
        _skip_unreadable(two)
        # A window or a deeper level that was left out could hold another such field.
        cut = _skip_unreadable(_find(LINE_APP, recipe.role, recipe.label, "before001", "old"), only=False)
        for reply in (none, two, cut):
            transport = FakeTransport([reply])
            result = run_native_search_recipe(transport, "line", app=LINE_APP, value=QUERY)
            self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL])
            self.assertFalse(result.action_attempted)

    def test_traditional_chinese_wechat_uses_its_own_label_and_version(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat-zh-hant"]
        for version, effects in (("4.2.2", 1), ("4.2.1", 0)):
            with self.subTest(version=version), patch.dict(RECIPE_VERSIONS, {WECHAT_APP: version}):
                transport = FakeTransport(_responses(WECHAT_APP, recipe.role, recipe.label, QUERY))
                result = run_native_search_recipe(transport, "wechat-zh-hant", app=WECHAT_APP, value=QUERY)
                self.assertEqual(result.verified, effects == 1)
                self.assertEqual([name for name, _, _ in transport.calls].count(ACTION_TOOL), effects)
                self.assertEqual(transport.calls[0][1]["text"], "搜尋")

    def test_english_wechat_accepts_only_the_observed_versions(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat"]
        for version, effects in (("4.2.1", 1), ("4.2.2", 1), ("4.2", 0), ("4.2.3", 0), ("4.2.22", 0), (None, 0)):
            with self.subTest(version=version), patch.dict(RECIPE_VERSIONS, {WECHAT_APP: version}):
                transport = FakeTransport(_responses(WECHAT_APP, recipe.role, recipe.label, QUERY))
                result = run_native_search_recipe(transport, "wechat", app=WECHAT_APP, value=QUERY)
                self.assertEqual(result.verified, effects == 1)
                self.assertEqual([name for name, _, _ in transport.calls].count(ACTION_TOOL), effects)

    def test_wechat_calls_name_the_bundle_id_and_still_check_the_name(self) -> None:
        for name, version in (("wechat", "4.2.1"), ("wechat-zh-hant", "4.2.2")):
            recipe = NATIVE_SEARCH_RECIPE_REGISTRY[name]
            with self.subTest(recipe=name), patch.dict(RECIPE_VERSIONS, {WECHAT_APP: version}):
                transport = FakeTransport(_responses(WECHAT_APP, recipe.role, recipe.label, QUERY))
                self.assertTrue(run_native_search_recipe(transport, name, app=WECHAT_APP, value=QUERY).verified)
                self.assertEqual({arguments["app"] for _, arguments, _ in transport.calls}, {WECHAT_BUNDLE_ID})
                # A reply from an app with another name is not used.
                reply = _find("Other", recipe.role, recipe.label, "before001", "old", app_version=version)
                transport = FakeTransport([reply])
                result = run_native_search_recipe(transport, name, app=WECHAT_APP, value=QUERY)
                self.assertEqual((result.status, len(transport.calls)), ("failed", 1))

    def test_wechat_still_needs_a_complete_search(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat"]
        transport = FakeTransport([_skip_unreadable(_find(WECHAT_APP, recipe.role, recipe.label, "before001", "old"))])
        result = run_native_search_recipe(transport, "wechat", app=WECHAT_APP, value=QUERY)
        self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL])
        self.assertFalse(result.action_attempted)

    def test_sync_version_mismatch_or_unknown_hands_off_once_without_mutation(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat"]
        cases = (
            ("mismatch", _find(WECHAT_APP, recipe.role, recipe.label, "before001", "old", app_version="99.0")),
            ("unknown", _find(WECHAT_APP, recipe.role, recipe.label, "before001", "old", app_version=None)),
            ("missing", _find(
                WECHAT_APP, recipe.role, recipe.label, "before001", "old", include_app_version=False,
            )),
        )
        for name, locate in cases:
            with self.subTest(case=name):
                transport = FakeTransport([locate, _screenshot_reply(WECHAT_APP)])

                result = run_native_search_recipe_with_visual_handoff(
                    transport, "wechat", app=WECHAT_APP, value=QUERY,
                )

                self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])
                self.assertEqual(transport.calls[1][1], {
                    "app": WECHAT_BUNDLE_ID, "action": "screenshot", "background": True,
                })
                self.assertEqual(result.status, READY_FOR_REVIEW)
                self.assertEqual(result.workflow_status, "visual_handoff")
                self.assertFalse(result.action_attempted)
                self.assertEqual(result.screenshot_id, "fresh-recipe-screen-001")

    def test_sync_visual_recipe_never_captures_for_non_handoff_results(self) -> None:
        recipe = NATIVE_SEARCH_RECIPE_REGISTRY["line"]
        for case, responses in _non_handoff_cases(LINE_APP, recipe.role, recipe.label):
            with self.subTest(case=case):
                transport = FakeTransport(responses)

                result = run_native_search_recipe_with_visual_handoff(
                    transport, "line", app=LINE_APP, value=QUERY,
                    wait_timeout_seconds=2.0, request_timeout_seconds=3.0,
                )

                self.assertEqual(result.status, "workflow_not_handed_off")
                if case in {"incomplete_unknown_version", "malformed_mismatched_version", "malformed_app_version"}:
                    self.assertFalse(result.action_attempted)
                self.assertNotIn(COMPUTER_USE_TOOL, [name for name, _, _ in transport.calls])
                if case == "malformed_app_version":
                    self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL])
                self.assertEqual(transport.responses, [])

    def test_async_visual_recipe_uses_exact_wechat_locator_and_zero_match_handoff(self) -> None:
        async def exercise() -> None:
            recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat"]
            transport = FakeAsyncTransport([_empty_find(WECHAT_APP), _screenshot_reply(WECHAT_APP)])

            result = await run_native_search_recipe_with_visual_handoff_async(
                transport,
                "wechat",
                app=WECHAT_APP,
                value=QUERY,
                request_timeout_seconds=3.0,
            )

            self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])
            self.assertEqual(transport.calls[0][1], {
                "app": WECHAT_BUNDLE_ID, "role": "AXTextArea", "text": "Search", "exact": True, "limit": 50,
            })
            self.assertEqual(transport.calls[1], (
                COMPUTER_USE_TOOL,
                {"app": WECHAT_BUNDLE_ID, "action": "screenshot", "background": True},
                3.0,
            ))
            self.assertEqual(result.status, READY_FOR_REVIEW)
            self.assertFalse(result.action_attempted)
            self.assertEqual(result.screenshot_id, "fresh-recipe-screen-001")
            self.assertEqual(result.image_content["data"], JPEG)

        asyncio.run(exercise())

    def test_async_visual_recipe_never_captures_for_non_handoff_results(self) -> None:
        async def exercise() -> None:
            recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat"]
            for case, responses in _non_handoff_cases(WECHAT_APP, recipe.role, recipe.label):
                with self.subTest(case=case):
                    transport = FakeAsyncTransport(responses)

                    result = await run_native_search_recipe_with_visual_handoff_async(
                        transport, "wechat", app=WECHAT_APP, value=QUERY,
                        wait_timeout_seconds=2.0, request_timeout_seconds=3.0,
                    )

                    self.assertEqual(result.status, "workflow_not_handed_off")
                    if case in {"incomplete_unknown_version", "malformed_mismatched_version", "malformed_app_version"}:
                        self.assertFalse(result.action_attempted)
                    self.assertNotIn(COMPUTER_USE_TOOL, [name for name, _, _ in transport.calls])
                    if case == "malformed_app_version":
                        self.assertEqual([name for name, _, _ in transport.calls], [FIND_TOOL])
                    self.assertEqual(transport.responses, [])

        asyncio.run(exercise())

    def test_async_version_mismatch_or_unknown_hands_off_once_without_mutation(self) -> None:
        async def exercise() -> None:
            recipe = NATIVE_SEARCH_RECIPE_REGISTRY["wechat"]
            cases = (
                ("mismatch", _find(WECHAT_APP, recipe.role, recipe.label, "before001", "old", app_version="9.0")),
                ("unknown", _find(WECHAT_APP, recipe.role, recipe.label, "before001", "old", app_version=None)),
                ("missing", _find(
                    WECHAT_APP, recipe.role, recipe.label, "before001", "old", include_app_version=False,
                )),
            )
            for name, locate in cases:
                with self.subTest(case=name):
                    transport = FakeAsyncTransport([locate, _screenshot_reply(WECHAT_APP)])

                    result = await run_native_search_recipe_with_visual_handoff_async(
                        transport, "wechat", app=WECHAT_APP, value=QUERY,
                    )

                    self.assertEqual([call[0] for call in transport.calls], [FIND_TOOL, COMPUTER_USE_TOOL])
                    self.assertEqual(transport.calls[1][1], {
                        "app": WECHAT_BUNDLE_ID, "action": "screenshot", "background": True,
                    })
                    self.assertEqual(result.status, READY_FOR_REVIEW)
                    self.assertEqual(result.workflow_status, "visual_handoff")
                    self.assertFalse(result.action_attempted)
                    self.assertEqual(result.screenshot_id, "fresh-recipe-screen-001")

        asyncio.run(exercise())

    def test_unknown_recipe_fails_before_sync_or_async_dispatch(self) -> None:
        sync_transport = FakeTransport([])
        with self.assertRaises(NativeSearchWorkflowInputError):
            run_native_search_recipe(sync_transport, "unknown", app=LINE_APP, value=QUERY)
        self.assertEqual(sync_transport.calls, [])

        sync_visual_transport = FakeTransport([])
        with self.assertRaises(NativeSearchWorkflowInputError):
            run_native_search_recipe_with_visual_handoff(
                sync_visual_transport, "unknown", app=LINE_APP, value=QUERY,
            )
        self.assertEqual(sync_visual_transport.calls, [])

        async def exercise() -> None:
            async_transport = FakeAsyncTransport([])
            with self.assertRaises(NativeSearchWorkflowInputError):
                await run_native_search_recipe_async(async_transport, "unknown", app=LINE_APP, value=QUERY)
            self.assertEqual(async_transport.calls, [])

            async_visual_transport = FakeAsyncTransport([])
            with self.assertRaises(NativeSearchWorkflowInputError):
                await run_native_search_recipe_with_visual_handoff_async(
                    async_visual_transport, "unknown", app=LINE_APP, value=QUERY,
                )
            self.assertEqual(async_visual_transport.calls, [])

        asyncio.run(exercise())

    def test_mismatched_observed_app_name_fails_before_sync_or_async_dispatch(self) -> None:
        sync_transport = FakeTransport([])
        with self.assertRaises(NativeSearchWorkflowInputError):
            run_native_search_recipe(sync_transport, "line", app=WECHAT_APP, value=QUERY)
        self.assertEqual(sync_transport.calls, [])

        sync_visual_transport = FakeTransport([])
        with self.assertRaises(NativeSearchWorkflowInputError):
            run_native_search_recipe_with_visual_handoff(
                sync_visual_transport, "line", app=WECHAT_APP, value=QUERY,
            )
        self.assertEqual(sync_visual_transport.calls, [])

        async def exercise() -> None:
            async_transport = FakeAsyncTransport([])
            with self.assertRaises(NativeSearchWorkflowInputError):
                await run_native_search_recipe_async(
                    async_transport, "line", app=WECHAT_APP, value=QUERY,
                )
            self.assertEqual(async_transport.calls, [])

            async_visual_transport = FakeAsyncTransport([])
            with self.assertRaises(NativeSearchWorkflowInputError):
                await run_native_search_recipe_with_visual_handoff_async(
                    async_visual_transport, "line", app=WECHAT_APP, value=QUERY,
                )
            self.assertEqual(async_visual_transport.calls, [])

        asyncio.run(exercise())


if __name__ == "__main__":
    unittest.main()
