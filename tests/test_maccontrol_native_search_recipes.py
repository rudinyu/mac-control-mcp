"""Offline contracts for fixed LINE and WeChat native search recipes."""

from __future__ import annotations

import asyncio
import json
import sys
import unittest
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
from clients.maccontrol_native_search_recipes import (
    NATIVE_SEARCH_RECIPE_REGISTRY,
    run_native_search_recipe,
    run_native_search_recipe_async,
)


LINE_APP = "LINE"
WECHAT_APP = "WeChat"
QUERY = "SYNTHETIC_QUERY_SENTINEL"
ACTION_MESSAGE = "SYNTHETIC_ACTION_MESSAGE_SENTINEL"


def _reply(data: dict[str, Any]) -> dict[str, Any]:
    return {
        "content": [{"type": "text", "text": json.dumps(data, separators=(",", ":"))}],
        "structuredContent": data,
    }


def _find(app: str, role: str, label: str, snapshot: str, value: str) -> dict[str, Any]:
    return _reply({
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
    })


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


class FakeTransport:
    def __init__(self, responses: list[Mapping[str, Any]]):
        self.responses = list(responses)
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        return self.responses.pop(0)


class FakeAsyncTransport:
    def __init__(self, responses: list[Mapping[str, Any]]):
        self.responses = list(responses)
        self.calls: list[tuple[str, dict[str, Any], float]] = []

    async def __call__(self, name: str, arguments: Mapping[str, Any], *, timeout: float) -> Mapping[str, Any]:
        self.calls.append((name, dict(arguments), timeout))
        if not self.responses:
            raise AssertionError("unexpected additional tools/call")
        return self.responses.pop(0)


class NativeSearchRecipeTests(unittest.TestCase):
    def test_registry_records_exact_observed_locators_and_versions(self) -> None:
        self.assertEqual(
            {
                name: (
                    recipe.observed_app_display_name,
                    recipe.observed_app_version,
                    recipe.role,
                    recipe.label,
                )
                for name, recipe in NATIVE_SEARCH_RECIPE_REGISTRY.items()
            },
            {
                "line": ("LINE", "26.6.0", "AXTextField", "搜尋聊天和訊息"),
                "wechat": ("WeChat", "4.2.1", "AXTextArea", "Search"),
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
                "app": WECHAT_APP, "role": "AXTextArea", "text": "Search", "exact": True, "limit": 50,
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

    def test_unknown_recipe_fails_before_sync_or_async_dispatch(self) -> None:
        sync_transport = FakeTransport([])
        with self.assertRaises(NativeSearchWorkflowInputError):
            run_native_search_recipe(sync_transport, "unknown", app=LINE_APP, value=QUERY)
        self.assertEqual(sync_transport.calls, [])

        async def exercise() -> None:
            async_transport = FakeAsyncTransport([])
            with self.assertRaises(NativeSearchWorkflowInputError):
                await run_native_search_recipe_async(async_transport, "unknown", app=LINE_APP, value=QUERY)
            self.assertEqual(async_transport.calls, [])

        asyncio.run(exercise())

    def test_mismatched_observed_app_name_fails_before_sync_or_async_dispatch(self) -> None:
        sync_transport = FakeTransport([])
        with self.assertRaises(NativeSearchWorkflowInputError):
            run_native_search_recipe(sync_transport, "line", app=WECHAT_APP, value=QUERY)
        self.assertEqual(sync_transport.calls, [])

        async def exercise() -> None:
            async_transport = FakeAsyncTransport([])
            with self.assertRaises(NativeSearchWorkflowInputError):
                await run_native_search_recipe_async(
                    async_transport, "line", app=WECHAT_APP, value=QUERY,
                )
            self.assertEqual(async_transport.calls, [])

        asyncio.run(exercise())


if __name__ == "__main__":
    unittest.main()
