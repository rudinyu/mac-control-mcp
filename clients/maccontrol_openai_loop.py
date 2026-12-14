"""Bounded, SDK-free caller-owned loop for OpenAI Responses computer use.

The caller owns the provider callback, credentials, request policy, and MCP
session. This module only connects Responses ``computer_call`` output items to
an already configured MacControl adapter and returns a completed response or a
safe bound-stop result.
"""

from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass
from typing import Any, Protocol

from clients.maccontrol_computer import (
    AsyncOpenAIComputerAdapter,
    OpenAIComputerAdapter,
)


DEFAULT_MAX_MODEL_TURNS = 8
DEFAULT_MAX_COMPUTER_CALLS = 8
MAX_MODEL_TURNS = 16
MAX_COMPUTER_CALLS = 16
_NON_CALL_TOOL_ITEMS = {"mcp_list_tools", "mcp_approval_request"}


class CreateResponse(Protocol):
    """Caller-owned synchronous Responses create callback."""

    def __call__(self, request: Mapping[str, Any]) -> Mapping[str, Any]: ...


class AsyncCreateResponse(Protocol):
    """Caller-owned asynchronous Responses create callback."""

    async def __call__(self, request: Mapping[str, Any]) -> Mapping[str, Any]: ...


class ResponsesLoopError(RuntimeError):
    """A malformed Responses result or unsupported tool call stopped the loop."""


@dataclass(frozen=True)
class ResponsesLoopResult:
    """Safe loop outcome; only a completed run exposes the final response."""

    completed: bool
    stop_reason: str | None
    model_turns: int
    computer_calls: int
    final_response: Mapping[str, Any] | None


def run_openai_responses_loop(
    create_response: CreateResponse,
    adapter: OpenAIComputerAdapter,
    initial_request: Mapping[str, Any],
    *,
    max_model_turns: int = DEFAULT_MAX_MODEL_TURNS,
    max_computer_calls: int = DEFAULT_MAX_COMPUTER_CALLS,
) -> ResponsesLoopResult:
    """Run a bounded Responses computer-use loop without owning an SDK/session."""

    _validate_inputs(initial_request, max_model_turns, max_computer_calls)
    request: dict[str, Any] = dict(initial_request)
    model_turns = 0
    computer_calls = 0

    while True:
        try:
            response = create_response(request)
            response_id, computer_call = _inspect_response(response)
        except BaseException:
            if computer_calls:
                adapter.invalidate()
            raise
        model_turns += 1

        if computer_call is None:
            return ResponsesLoopResult(
                completed=True,
                stop_reason=None,
                model_turns=model_turns,
                computer_calls=computer_calls,
                final_response=response,
            )

        # Do not perform an action unless there is room for a subsequent model
        # turn that can receive its result.
        if computer_calls >= max_computer_calls:
            return _bound_stop("max_computer_calls", model_turns, computer_calls)
        if model_turns >= max_model_turns:
            return _bound_stop("max_model_turns", model_turns, computer_calls)

        try:
            dispatch = adapter.handle_call(computer_call)
        except BaseException:
            adapter.invalidate()
            raise
        provider_output = dispatch.provider_output
        if (
            not isinstance(provider_output, Mapping)
            or provider_output.get("type") != "computer_call_output"
            or provider_output.get("call_id") != computer_call.get("call_id")
        ):
            adapter.invalidate()
            raise ResponsesLoopError(
                "The computer adapter returned an invalid or unmatched call result."
            )

        computer_calls += 1
        request = _continuation_request(initial_request, response_id, provider_output)


async def run_openai_responses_loop_async(
    create_response: AsyncCreateResponse,
    adapter: AsyncOpenAIComputerAdapter,
    initial_request: Mapping[str, Any],
    *,
    max_model_turns: int = DEFAULT_MAX_MODEL_TURNS,
    max_computer_calls: int = DEFAULT_MAX_COMPUTER_CALLS,
) -> ResponsesLoopResult:
    """Async counterpart; cancellation and callback errors are never retried."""

    _validate_inputs(initial_request, max_model_turns, max_computer_calls)
    request: dict[str, Any] = dict(initial_request)
    model_turns = 0
    computer_calls = 0

    while True:
        try:
            response = await create_response(request)
            response_id, computer_call = _inspect_response(response)
        except BaseException:
            if computer_calls:
                adapter.invalidate()
            raise
        model_turns += 1

        if computer_call is None:
            return ResponsesLoopResult(
                completed=True,
                stop_reason=None,
                model_turns=model_turns,
                computer_calls=computer_calls,
                final_response=response,
            )

        if computer_calls >= max_computer_calls:
            return _bound_stop("max_computer_calls", model_turns, computer_calls)
        if model_turns >= max_model_turns:
            return _bound_stop("max_model_turns", model_turns, computer_calls)

        try:
            dispatch = await adapter.handle_call(computer_call)
        except BaseException:
            adapter.invalidate()
            raise
        provider_output = dispatch.provider_output
        if (
            not isinstance(provider_output, Mapping)
            or provider_output.get("type") != "computer_call_output"
            or provider_output.get("call_id") != computer_call.get("call_id")
        ):
            adapter.invalidate()
            raise ResponsesLoopError(
                "The computer adapter returned an invalid or unmatched call result."
            )

        computer_calls += 1
        request = _continuation_request(initial_request, response_id, provider_output)


def _validate_inputs(
    initial_request: Mapping[str, Any],
    max_model_turns: int,
    max_computer_calls: int,
) -> None:
    if not isinstance(initial_request, Mapping):
        raise TypeError("initial_request must be a mapping.")
    if "previous_response_id" in initial_request and "conversation" in initial_request:
        raise ValueError("previous_response_id and conversation cannot be combined.")
    if type(max_model_turns) is not int or not 1 <= max_model_turns <= MAX_MODEL_TURNS:
        raise ValueError(f"max_model_turns must be an integer from 1 to {MAX_MODEL_TURNS}.")
    if type(max_computer_calls) is not int or not 1 <= max_computer_calls <= MAX_COMPUTER_CALLS:
        raise ValueError(f"max_computer_calls must be an integer from 1 to {MAX_COMPUTER_CALLS}.")


def _inspect_response(response: Any) -> tuple[str, Mapping[str, Any] | None]:
    if not isinstance(response, Mapping):
        raise ResponsesLoopError("The Responses callback must return an object.")
    response_id = response.get("id")
    if not isinstance(response_id, str) or not response_id:
        raise ResponsesLoopError("The Responses result has no valid response id.")
    if response.get("status") != "completed":
        raise ResponsesLoopError("Only completed Responses results can be processed.")
    output = response.get("output")
    if not isinstance(output, list):
        raise ResponsesLoopError("The Responses result has no valid output array.")

    computer_calls: list[Mapping[str, Any]] = []
    for item in output:
        if not isinstance(item, Mapping):
            raise ResponsesLoopError("The Responses output contains an invalid item.")
        item_type = item.get("type")
        if not isinstance(item_type, str) or not item_type:
            raise ResponsesLoopError("The Responses output item has no valid type.")
        if item_type == "computer_call":
            computer_calls.append(item)
        elif item_type.endswith("_call") or item_type in _NON_CALL_TOOL_ITEMS:
            raise ResponsesLoopError(
                "The Responses result contains an unsupported tool call; no computer action was dispatched."
            )

    if len(computer_calls) > 1:
        raise ResponsesLoopError(
            "The Responses result contains multiple computer calls; no computer action was dispatched."
        )
    return response_id, computer_calls[0] if computer_calls else None


def _continuation_request(
    initial_request: Mapping[str, Any],
    response_id: str,
    provider_output: Mapping[str, Any],
) -> dict[str, Any]:
    request = dict(initial_request)
    request.pop("conversation", None)
    request["previous_response_id"] = response_id
    request["input"] = [provider_output]
    return request


def _bound_stop(
    stop_reason: str,
    model_turns: int,
    computer_calls: int,
) -> ResponsesLoopResult:
    return ResponsesLoopResult(
        completed=False,
        stop_reason=stop_reason,
        model_turns=model_turns,
        computer_calls=computer_calls,
        final_response=None,
    )


__all__ = [
    "AsyncCreateResponse",
    "CreateResponse",
    "DEFAULT_MAX_COMPUTER_CALLS",
    "DEFAULT_MAX_MODEL_TURNS",
    "MAX_COMPUTER_CALLS",
    "MAX_MODEL_TURNS",
    "ResponsesLoopError",
    "ResponsesLoopResult",
    "run_openai_responses_loop",
    "run_openai_responses_loop_async",
]
