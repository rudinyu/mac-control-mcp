"""Version-aware native AX search recipes for observed LINE and WeChat builds.

The LINE locator was observed in version 26.6.0 and the WeChat locator in
version 4.2.1. Each recipe requires an exact runtime ``mac_find`` app-version
match before its underlying workflow can mutate the AX field. Missing or
mismatched version metadata takes the existing visual handoff without input.
Each recipe also pins its observed display name (``LINE`` or ``WeChat``), which
must match the exact app name returned by ``mac_find``; names are not localized
or inferred.

Execution reuses the bounded native search workflow: one background
``set_value``, a bounded wait, and a fresh readback. It does not press Enter,
click, send a message, or use visual input.
"""

from __future__ import annotations

from collections.abc import Callable, Mapping
from dataclasses import dataclass
from types import MappingProxyType
from typing import Any

from clients.maccontrol_computer import AsyncToolsCallTransport, ToolsCallTransport
from clients.maccontrol_native_app_visual_handoff import (
    NativeSearchVisualHandoffResult,
    run_native_search_field_workflow_with_visual_handoff,
    run_native_search_field_workflow_with_visual_handoff_async,
)
from clients.maccontrol_native_app_workflow import (
    NativeSearchFieldResult,
    NativeSearchWorkflowInputError,
    run_native_search_field_workflow,
    run_native_search_field_workflow_async,
)


@dataclass(frozen=True)
class NativeSearchRecipe:
    """An exact AX locator and version recorded from one observed app build."""

    name: str
    observed_app_display_name: str
    observed_app_version: str
    role: str
    label: str


NATIVE_SEARCH_RECIPE_REGISTRY: Mapping[str, NativeSearchRecipe] = MappingProxyType({
    "line": NativeSearchRecipe(
        name="line",
        observed_app_display_name="LINE",
        observed_app_version="26.6.0",
        role="AXTextField",
        label="搜尋聊天和訊息",
    ),
    "wechat": NativeSearchRecipe(
        name="wechat",
        observed_app_display_name="WeChat",
        observed_app_version="4.2.1",
        role="AXTextArea",
        label="Search",
    ),
})


def _recipe(name: str, app: str) -> NativeSearchRecipe:
    if type(name) is not str or not name or name != name.strip():
        raise NativeSearchWorkflowInputError("recipe_name must name a supported native search recipe")
    recipe = NATIVE_SEARCH_RECIPE_REGISTRY.get(name)
    if recipe is None:
        raise NativeSearchWorkflowInputError("unknown native search recipe")
    if type(app) is not str or app != recipe.observed_app_display_name:
        raise NativeSearchWorkflowInputError(
            "app must match the exact display name observed for the selected recipe"
        )
    return recipe


def run_native_search_recipe(
    transport: ToolsCallTransport,
    recipe_name: str,
    *,
    app: str,
    value: str,
    wait_timeout_seconds: float = 5.0,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSearchFieldResult:
    """Run a fixed recipe against the caller's existing synchronous session.

    ``app`` must exactly match this recipe's observed display name and the
    caller's exact ``mac_find`` app name. The workflow also requires the exact
    recorded runtime version before issuing an AX mutation.
    """

    recipe = _recipe(recipe_name, app)
    return run_native_search_field_workflow(
        transport,
        app=app,
        role=recipe.role,
        label=recipe.label,
        value=value,
        expected_app_version=recipe.observed_app_version,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )


async def run_native_search_recipe_async(
    transport: AsyncToolsCallTransport,
    recipe_name: str,
    *,
    app: str,
    value: str,
    wait_timeout_seconds: float = 5.0,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSearchFieldResult:
    """Async counterpart using the caller's existing asynchronous session."""

    recipe = _recipe(recipe_name, app)
    return await run_native_search_field_workflow_async(
        transport,
        app=app,
        role=recipe.role,
        label=recipe.label,
        value=value,
        expected_app_version=recipe.observed_app_version,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )


def run_native_search_recipe_with_visual_handoff(
    transport: ToolsCallTransport,
    recipe_name: str,
    *,
    app: str,
    value: str,
    wait_timeout_seconds: float = 5.0,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSearchVisualHandoffResult:
    """Run a fixed AX recipe and capture once only for its exact visual handoff.

    The caller must inspect a returned ``ready_for_review`` image before
    deciding whether to take any separately authorized visual action.
    """

    recipe = _recipe(recipe_name, app)
    return run_native_search_field_workflow_with_visual_handoff(
        transport,
        app=app,
        role=recipe.role,
        label=recipe.label,
        value=value,
        expected_app_version=recipe.observed_app_version,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )


async def run_native_search_recipe_with_visual_handoff_async(
    transport: AsyncToolsCallTransport,
    recipe_name: str,
    *,
    app: str,
    value: str,
    wait_timeout_seconds: float = 5.0,
    request_timeout_seconds: float = 10.0,
    cancelled: Callable[[], bool] | None = None,
) -> NativeSearchVisualHandoffResult:
    """Async counterpart using the caller's existing asynchronous session."""

    recipe = _recipe(recipe_name, app)
    return await run_native_search_field_workflow_with_visual_handoff_async(
        transport,
        app=app,
        role=recipe.role,
        label=recipe.label,
        value=value,
        expected_app_version=recipe.observed_app_version,
        wait_timeout_seconds=wait_timeout_seconds,
        request_timeout_seconds=request_timeout_seconds,
        cancelled=cancelled,
    )


__all__ = [
    "NATIVE_SEARCH_RECIPE_REGISTRY",
    "NativeSearchRecipe",
    "run_native_search_recipe",
    "run_native_search_recipe_async",
    "run_native_search_recipe_with_visual_handoff",
    "run_native_search_recipe_with_visual_handoff_async",
]
