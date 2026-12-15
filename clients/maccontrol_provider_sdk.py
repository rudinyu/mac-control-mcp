"""Optional, dependency-free callbacks for official provider SDK clients.

The caller creates and configures the SDK client and owns its credentials. This
module only adapts the official Responses and Messages ``create`` methods to
the callback shape used by the bounded local loops.
"""

from __future__ import annotations

from collections.abc import Awaitable, Callable, Mapping
from typing import Any


ResponseCallback = Callable[[Mapping[str, Any]], Mapping[str, Any]]
AsyncResponseCallback = Callable[[Mapping[str, Any]], Awaitable[Mapping[str, Any]]]


def make_openai_responses_callback(client: Any) -> ResponseCallback:
    """Adapt ``client.responses.create`` to the OpenAI Responses loop callback."""

    create = _resolve_create(client, "responses")

    def create_response(request: Mapping[str, Any]) -> Mapping[str, Any]:
        return _response_mapping(create(**request), "OpenAI Responses")

    return create_response


def make_async_openai_responses_callback(client: Any) -> AsyncResponseCallback:
    """Adapt an async client's ``responses.create`` method to the loop callback."""

    create = _resolve_create(client, "responses")

    async def create_response(request: Mapping[str, Any]) -> Mapping[str, Any]:
        response = await create(**request)
        return _response_mapping(response, "OpenAI Responses")

    return create_response


def make_anthropic_messages_callback(client: Any) -> ResponseCallback:
    """Adapt ``client.messages.create`` to the Anthropic Messages loop callback."""

    create = _resolve_create(client, "messages")

    def create_message(request: Mapping[str, Any]) -> Mapping[str, Any]:
        return _response_mapping(create(**request), "Anthropic Messages")

    return create_message


def make_async_anthropic_messages_callback(client: Any) -> AsyncResponseCallback:
    """Adapt an async client's ``messages.create`` method to the loop callback."""

    create = _resolve_create(client, "messages")

    async def create_message(request: Mapping[str, Any]) -> Mapping[str, Any]:
        response = await create(**request)
        return _response_mapping(response, "Anthropic Messages")

    return create_message


def _resolve_create(client: Any, resource_name: str) -> Callable[..., Any]:
    resource = getattr(client, resource_name, None)
    create = getattr(resource, "create", None)
    if not callable(create):
        raise TypeError(f"client.{resource_name}.create must be callable.")
    return create


def _response_mapping(response: Any, provider: str) -> Mapping[str, Any]:
    if isinstance(response, Mapping):
        return response

    for method_name in ("model_dump", "to_dict"):
        dump = getattr(response, method_name, None)
        if callable(dump):
            result = dump()
            if isinstance(result, Mapping):
                return result
            raise TypeError(f"{provider} response {method_name}() must return a mapping.")

    raise TypeError(
        f"{provider} response must be a mapping or provide model_dump() or to_dict()."
    )
