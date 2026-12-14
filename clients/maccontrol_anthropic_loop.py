"""Bounded, SDK-free caller-owned loop for Anthropic Messages computer use.

The caller owns provider callbacks, credentials, request policy, and the MCP
session. This module only connects assistant ``computer`` tool-use blocks to an
already configured MacControl adapter and returns a final response or a safe
bound-stop result.
"""

from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass
from typing import Any, Protocol

from clients.maccontrol_computer import (
    AsyncAnthropicComputerAdapter,
    AnthropicComputerAdapter,
)


DEFAULT_MAX_MODEL_TURNS = 8
DEFAULT_MAX_COMPUTER_BLOCKS = 16
MAX_MODEL_TURNS = 16
MAX_COMPUTER_BLOCKS = 32


class CreateMessage(Protocol):
    """Caller-owned synchronous Anthropic Messages create callback."""

    def __call__(self, request: Mapping[str, Any]) -> Mapping[str, Any]: ...


class AsyncCreateMessage(Protocol):
    """Caller-owned asynchronous Anthropic Messages create callback."""

    async def __call__(self, request: Mapping[str, Any]) -> Mapping[str, Any]: ...


class AnthropicLoopError(RuntimeError):
    """A malformed Messages result or unsupported tool use stopped the loop."""


@dataclass(frozen=True)
class AnthropicLoopResult:
    """Safe loop outcome; only a normal provider stop exposes its response."""

    completed: bool
    stop_reason: str | None
    model_turns: int
    computer_blocks: int
    final_response: Mapping[str, Any] | None


def run_anthropic_messages_loop(
    create_message: CreateMessage,
    adapter: AnthropicComputerAdapter,
    initial_request: Mapping[str, Any],
    *,
    max_model_turns: int = DEFAULT_MAX_MODEL_TURNS,
    max_computer_blocks: int = DEFAULT_MAX_COMPUTER_BLOCKS,
) -> AnthropicLoopResult:
    """Run a bounded Anthropic Messages computer-use loop synchronously."""

    base_request, messages = _validate_initial_request(
        initial_request, max_model_turns, max_computer_blocks
    )
    seen_tool_ids: set[str] = set()
    model_turns = 0
    computer_blocks = 0

    while True:
        request = dict(base_request)
        request["messages"] = [dict(message) for message in messages]
        try:
            response = create_message(request)
            calls = _inspect_response(response, seen_tool_ids)
        except BaseException:
            if computer_blocks:
                adapter.invalidate()
            raise
        model_turns += 1

        if response["stop_reason"] != "tool_use":
            return AnthropicLoopResult(
                completed=True,
                stop_reason=None,
                model_turns=model_turns,
                computer_blocks=computer_blocks,
                final_response=response,
            )

        if computer_blocks + len(calls) > max_computer_blocks:
            return _bound_stop("max_computer_blocks", model_turns, computer_blocks)
        if model_turns >= max_model_turns:
            return _bound_stop("max_model_turns", model_turns, computer_blocks)

        seen_tool_ids.update(call["id"] for call in calls)
        try:
            dispatch = adapter.handle_response(response)
            tool_results = _validated_tool_results(dispatch.provider_output, calls)
            continuation = _continuation_messages(response["content"], tool_results)
            messages.extend(continuation)
        except BaseException:
            adapter.invalidate()
            raise

        # All blocks in this response are dispatched as one ordered adapter
        # batch, so the next loop turn can receive every corresponding result.
        computer_blocks += len(calls)


async def run_anthropic_messages_loop_async(
    create_message: AsyncCreateMessage,
    adapter: AsyncAnthropicComputerAdapter,
    initial_request: Mapping[str, Any],
    *,
    max_model_turns: int = DEFAULT_MAX_MODEL_TURNS,
    max_computer_blocks: int = DEFAULT_MAX_COMPUTER_BLOCKS,
) -> AnthropicLoopResult:
    """Async counterpart; callback/adapter failures and cancellation are not retried."""

    base_request, messages = _validate_initial_request(
        initial_request, max_model_turns, max_computer_blocks
    )
    seen_tool_ids: set[str] = set()
    model_turns = 0
    computer_blocks = 0

    while True:
        request = dict(base_request)
        request["messages"] = [dict(message) for message in messages]
        try:
            response = await create_message(request)
            calls = _inspect_response(response, seen_tool_ids)
        except BaseException:
            if computer_blocks:
                adapter.invalidate()
            raise
        model_turns += 1

        if response["stop_reason"] != "tool_use":
            return AnthropicLoopResult(
                completed=True,
                stop_reason=None,
                model_turns=model_turns,
                computer_blocks=computer_blocks,
                final_response=response,
            )

        if computer_blocks + len(calls) > max_computer_blocks:
            return _bound_stop("max_computer_blocks", model_turns, computer_blocks)
        if model_turns >= max_model_turns:
            return _bound_stop("max_model_turns", model_turns, computer_blocks)

        seen_tool_ids.update(call["id"] for call in calls)
        try:
            dispatch = await adapter.handle_response(response)
            tool_results = _validated_tool_results(dispatch.provider_output, calls)
            continuation = _continuation_messages(response["content"], tool_results)
            messages.extend(continuation)
        except BaseException:
            adapter.invalidate()
            raise
        computer_blocks += len(calls)


def _validate_initial_request(
    initial_request: Mapping[str, Any],
    max_model_turns: int,
    max_computer_blocks: int,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    if not isinstance(initial_request, Mapping):
        raise TypeError("initial_request must be a mapping.")
    if type(max_model_turns) is not int or not 1 <= max_model_turns <= MAX_MODEL_TURNS:
        raise ValueError(f"max_model_turns must be an integer from 1 to {MAX_MODEL_TURNS}.")
    if type(max_computer_blocks) is not int or not 1 <= max_computer_blocks <= MAX_COMPUTER_BLOCKS:
        raise ValueError(f"max_computer_blocks must be an integer from 1 to {MAX_COMPUTER_BLOCKS}.")

    raw_messages = initial_request.get("messages")
    if not isinstance(raw_messages, list):
        raise ValueError("initial_request.messages must be a list.")
    messages: list[dict[str, Any]] = []
    for message in raw_messages:
        if not isinstance(message, Mapping) or "content" not in message:
            raise ValueError("initial_request.messages contains an invalid message.")
        role = message.get("role")
        if not isinstance(role, str) or role not in {"user", "assistant"}:
            raise ValueError("initial_request.messages contains an invalid message.")
        messages.append(dict(message))

    base_request = dict(initial_request)
    base_request["messages"] = []
    return base_request, messages


def _inspect_response(
    response: Any,
    seen_tool_ids: set[str],
) -> list[Mapping[str, Any]]:
    if (
        not isinstance(response, Mapping)
        or response.get("type") != "message"
        or response.get("role") != "assistant"
        or not isinstance(response.get("id"), str)
        or not response.get("id")
        or not isinstance(response.get("content"), list)
        or not isinstance(response.get("stop_reason"), str)
        or not response.get("stop_reason")
    ):
        raise AnthropicLoopError("The Messages callback returned an invalid assistant response.")

    calls: list[Mapping[str, Any]] = []
    ids: set[str] = set()
    unsupported_tool_use = False
    for block in response["content"]:
        if not isinstance(block, Mapping):
            raise AnthropicLoopError("The assistant response contains an invalid content block.")
        block_type = block.get("type")
        if not isinstance(block_type, str) or not block_type:
            raise AnthropicLoopError("The assistant response content block has no valid type.")
        if block_type == "tool_use":
            if block.get("toolset_name") != "computer":
                unsupported_tool_use = True
                continue
            name = block.get("name")
            tool_input = block.get("input")
            if not isinstance(name, str) or not name or not isinstance(tool_input, Mapping):
                raise AnthropicLoopError("Computer tool_use blocks have an invalid shape.")
            tool_id = block.get("id")
            if not isinstance(tool_id, str) or not tool_id.strip() or tool_id in ids or tool_id in seen_tool_ids:
                raise AnthropicLoopError("Computer tool-use IDs must be non-empty and unique.")
            ids.add(tool_id)
            calls.append(block)
        elif block_type.endswith("_tool_use") or block_type == "server_tool_use":
            unsupported_tool_use = True

    if unsupported_tool_use:
        raise AnthropicLoopError(
            "Only computer tool_use blocks are supported; no computer action was dispatched."
        )
    if response["stop_reason"] == "tool_use":
        if not calls:
            raise AnthropicLoopError("A tool_use stop requires at least one computer tool_use block.")
    elif calls:
        raise AnthropicLoopError(
            "Computer tool_use blocks require stop_reason=tool_use; no computer action was dispatched."
        )
    return calls


def _validated_tool_results(
    provider_output: Any,
    calls: list[Mapping[str, Any]],
) -> list[Mapping[str, Any]]:
    if not isinstance(provider_output, list) or len(provider_output) != len(calls):
        raise AnthropicLoopError("The computer adapter returned an incomplete tool result batch.")

    results: list[Mapping[str, Any]] = []
    for result, call in zip(provider_output, calls):
        if (
            not isinstance(result, Mapping)
            or result.get("type") != "tool_result"
            or result.get("tool_use_id") != call.get("id")
            or result.get("toolset_name") != "computer"
            or not isinstance(result.get("content"), list)
            or ("is_error" in result and type(result["is_error"]) is not bool)
        ):
            raise AnthropicLoopError("The computer adapter returned an unmatched tool result.")
        results.append(result)
    return results


def _continuation_messages(
    assistant_content: list[Any],
    tool_results: list[Mapping[str, Any]],
) -> list[dict[str, Any]]:
    assistant_message = {
        "role": "assistant",
        "content": [dict(block) for block in assistant_content],
    }
    user_message = {"role": "user", "content": [dict(result) for result in tool_results]}
    return [assistant_message, user_message]


def _bound_stop(
    stop_reason: str,
    model_turns: int,
    computer_blocks: int,
) -> AnthropicLoopResult:
    return AnthropicLoopResult(
        completed=False,
        stop_reason=stop_reason,
        model_turns=model_turns,
        computer_blocks=computer_blocks,
        final_response=None,
    )


__all__ = [
    "AsyncCreateMessage",
    "AnthropicLoopError",
    "AnthropicLoopResult",
    "CreateMessage",
    "DEFAULT_MAX_COMPUTER_BLOCKS",
    "DEFAULT_MAX_MODEL_TURNS",
    "MAX_COMPUTER_BLOCKS",
    "MAX_MODEL_TURNS",
    "run_anthropic_messages_loop",
    "run_anthropic_messages_loop_async",
]
