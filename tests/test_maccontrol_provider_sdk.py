"""Offline tests for optional official-SDK call adapters."""

from __future__ import annotations

import asyncio
import importlib.util
import json
import sys
import unittest
from collections.abc import Mapping
from pathlib import Path
from types import SimpleNamespace
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_provider_sdk import (
    make_anthropic_messages_callback,
    make_async_anthropic_messages_callback,
    make_async_openai_responses_callback,
    make_openai_responses_callback,
)


HAS_HTTPX2 = importlib.util.find_spec("httpx2") is not None
HAS_OPENAI = importlib.util.find_spec("openai") is not None
HAS_ANTHROPIC = importlib.util.find_spec("anthropic") is not None


class FakeSDKResponse:
    def __init__(self, payload: Mapping[str, Any]) -> None:
        self.payload = payload

    def model_dump(self) -> Mapping[str, Any]:
        return self.payload


class FakeToDictResponse:
    def __init__(self, payload: Mapping[str, Any]) -> None:
        self.payload = payload

    def to_dict(self) -> Mapping[str, Any]:
        return self.payload


class FakeSyncClient:
    def __init__(self, resource_name: str, response: Any = None, error: BaseException | None = None) -> None:
        self.calls: list[dict[str, Any]] = []
        self.response = response
        self.error = error
        resource = SimpleNamespace(create=self.create)
        setattr(self, resource_name, resource)

    def create(self, **kwargs: Any) -> Any:
        self.calls.append(kwargs)
        if self.error is not None:
            raise self.error
        return self.response


class FakeAsyncClient:
    def __init__(self, resource_name: str, response: Any = None, error: BaseException | None = None) -> None:
        self.calls: list[dict[str, Any]] = []
        self.response = response
        self.error = error
        self.started = asyncio.Event()
        self.finish = asyncio.Event()
        resource = SimpleNamespace(create=self.create)
        setattr(self, resource_name, resource)

    async def create(self, **kwargs: Any) -> Any:
        self.calls.append(kwargs)
        self.started.set()
        if self.error is not None:
            raise self.error
        if self.finish.is_set():
            return self.response
        await self.finish.wait()
        return self.response


class ProviderSDKCallbackTests(unittest.TestCase):
    def test_sync_callbacks_forward_exact_kwargs_and_normalize_sdk_responses(self) -> None:
        request = {
            "model": "offline-model",
            "input": [{"type": "text", "text": "synthetic"}],
            "metadata": {"caller-owned": object()},
        }
        payload = {"id": "resp-test", "status": "completed", "output": []}
        openai = FakeSyncClient("responses", FakeSDKResponse(payload))
        anthropic = FakeSyncClient("messages", FakeToDictResponse(payload))

        openai_callback = make_openai_responses_callback(openai)
        anthropic_callback = make_anthropic_messages_callback(anthropic)

        self.assertEqual(openai.calls, [])
        self.assertEqual(anthropic.calls, [])
        self.assertEqual(openai_callback(request), payload)
        self.assertEqual(anthropic_callback(request), payload)
        for client in (openai, anthropic):
            self.assertEqual(client.calls, [request])
            self.assertIs(client.calls[0]["metadata"], request["metadata"])
        self.assertEqual(request["input"], [{"type": "text", "text": "synthetic"}])

    def test_sync_callbacks_preserve_mapping_responses_and_original_exceptions(self) -> None:
        response = {"id": "already-mapping", "output": []}
        openai = FakeSyncClient("responses", response)
        anthropic = FakeSyncClient("messages", response)
        self.assertIs(make_openai_responses_callback(openai)({}), response)
        self.assertIs(make_anthropic_messages_callback(anthropic)({}), response)

        error = RuntimeError("synthetic provider failure")
        for factory, resource_name in (
            (make_openai_responses_callback, "responses"),
            (make_anthropic_messages_callback, "messages"),
        ):
            with self.subTest(resource=resource_name):
                callback = factory(FakeSyncClient(resource_name, error=error))
                with self.assertRaises(RuntimeError) as caught:
                    callback({"model": "offline-model"})
                self.assertIs(caught.exception, error)

    def test_invalid_sync_client_surfaces_fail_during_wrapper_construction(self) -> None:
        for factory, client in (
            (make_openai_responses_callback, object()),
            (make_anthropic_messages_callback, object()),
            (make_openai_responses_callback, SimpleNamespace(responses=SimpleNamespace(create=None))),
            (make_anthropic_messages_callback, SimpleNamespace(messages=SimpleNamespace(create="not-callable"))),
        ):
            with self.subTest(factory=factory.__name__, client=client):
                with self.assertRaisesRegex(TypeError, r"client\.(responses|messages)\.create must be callable"):
                    factory(client)


class AsyncProviderSDKCallbackTests(unittest.IsolatedAsyncioTestCase):
    async def test_async_callbacks_forward_exact_kwargs_and_normalize_sdk_responses(self) -> None:
        request = {"model": "offline-model", "messages": [{"role": "user", "content": "synthetic"}]}
        payload = {"id": "message-test", "type": "message", "content": []}
        openai = FakeAsyncClient("responses", FakeSDKResponse(payload))
        anthropic = FakeAsyncClient("messages", FakeSDKResponse(payload))
        openai.finish.set()
        anthropic.finish.set()

        openai_callback = make_async_openai_responses_callback(openai)
        anthropic_callback = make_async_anthropic_messages_callback(anthropic)

        self.assertEqual(openai.calls, [])
        self.assertEqual(anthropic.calls, [])
        self.assertEqual(await openai_callback(request), payload)
        self.assertEqual(await anthropic_callback(request), payload)
        self.assertEqual(openai.calls, [request])
        self.assertEqual(anthropic.calls, [request])

    async def test_async_callbacks_propagate_original_exceptions_and_cancellation(self) -> None:
        error = RuntimeError("synthetic async provider failure")
        for factory, resource_name in (
            (make_async_openai_responses_callback, "responses"),
            (make_async_anthropic_messages_callback, "messages"),
        ):
            with self.subTest(resource=resource_name):
                callback = factory(FakeAsyncClient(resource_name, error=error))
                with self.assertRaises(RuntimeError) as caught:
                    await callback({"model": "offline-model"})
                self.assertIs(caught.exception, error)

        for factory, resource_name in (
            (make_async_openai_responses_callback, "responses"),
            (make_async_anthropic_messages_callback, "messages"),
        ):
            with self.subTest(cancelled_resource=resource_name):
                client = FakeAsyncClient(resource_name, response={"unused": True})
                callback = factory(client)
                task = asyncio.create_task(callback({"model": "offline-model"}))
                await client.started.wait()
                task.cancel()
                with self.assertRaises(asyncio.CancelledError):
                    await task
                self.assertEqual(len(client.calls), 1)

    async def test_invalid_async_client_surfaces_fail_during_wrapper_construction(self) -> None:
        for factory, client in (
            (make_async_openai_responses_callback, object()),
            (make_async_anthropic_messages_callback, object()),
            (make_async_openai_responses_callback, SimpleNamespace(responses=SimpleNamespace(create=None))),
            (make_async_anthropic_messages_callback, SimpleNamespace(messages=SimpleNamespace(create="not-callable"))),
        ):
            with self.subTest(factory=factory.__name__, client=client):
                with self.assertRaisesRegex(TypeError, r"client\.(responses|messages)\.create must be callable"):
                    factory(client)


class OfflineOpenAISDKMockTransportTests(unittest.TestCase):
    @unittest.skipUnless(HAS_HTTPX2 and HAS_OPENAI, "optional openai/httpx2 packages are not installed")
    def test_sync_official_client_uses_only_mock_transport_and_preserves_response_fields(self) -> None:
        import httpx2
        from openai import OpenAI

        request_json = {
            "model": "synthetic-openai-model",
            "input": [{"role": "user", "content": "offline fixture"}],
            "tools": [{"type": "computer", "display_width": 64, "display_height": 48}],
        }
        response_json = _openai_computer_call_response()
        received: list[dict[str, Any]] = []

        def handle_request(request: Any) -> Any:
            self.assertEqual(request.method, "POST")
            self.assertEqual(request.url.host, "127.0.0.1")
            self.assertEqual(request.url.path, "/v1/responses")
            received.append(json.loads(request.content))
            return httpx2.Response(200, json=response_json, request=request)

        http_client = httpx2.Client(
            transport=httpx2.MockTransport(handle_request),
            trust_env=False,
        )
        client = OpenAI(
            api_key="sk-test-placeholder",
            base_url="http://127.0.0.1:1/v1",
            http_client=http_client,
            max_retries=0,
        )
        try:
            response = make_openai_responses_callback(client)(request_json)
        finally:
            client.close()

        self.assertEqual(received, [request_json])
        call = response["output"][0]
        self.assertEqual(call["type"], "computer_call")
        self.assertEqual(call["call_id"], "call_offline_fixture")
        self.assertEqual(call["actions"], [{"type": "screenshot"}])


class AsyncOfflineOpenAISDKMockTransportTests(unittest.IsolatedAsyncioTestCase):
    @unittest.skipUnless(HAS_HTTPX2 and HAS_OPENAI, "optional openai/httpx2 packages are not installed")
    async def test_async_official_client_uses_only_mock_transport_and_preserves_response_fields(self) -> None:
        import httpx2
        from openai import AsyncOpenAI

        request_json = {
            "model": "synthetic-openai-model",
            "input": [{"role": "user", "content": "offline fixture"}],
            "tools": [{"type": "computer", "display_width": 64, "display_height": 48}],
        }
        response_json = _openai_computer_call_response()
        received: list[dict[str, Any]] = []

        def handle_request(request: Any) -> Any:
            self.assertEqual(request.method, "POST")
            self.assertEqual(request.url.host, "127.0.0.1")
            self.assertEqual(request.url.path, "/v1/responses")
            received.append(json.loads(request.content))
            return httpx2.Response(200, json=response_json, request=request)

        http_client = httpx2.AsyncClient(
            transport=httpx2.MockTransport(handle_request),
            trust_env=False,
        )
        client = AsyncOpenAI(
            api_key="sk-test-placeholder",
            base_url="http://127.0.0.1:1/v1",
            http_client=http_client,
            max_retries=0,
        )
        try:
            response = await make_async_openai_responses_callback(client)(request_json)
        finally:
            await client.close()

        self.assertEqual(received, [request_json])
        call = response["output"][0]
        self.assertEqual(call["type"], "computer_call")
        self.assertEqual(call["call_id"], "call_offline_fixture")
        self.assertEqual(call["actions"], [{"type": "screenshot"}])


class OfflineAnthropicSDKMockTransportTests(unittest.TestCase):
    @unittest.skipUnless(HAS_HTTPX2 and HAS_ANTHROPIC, "optional anthropic/httpx2 packages are not installed")
    def test_sync_official_client_uses_only_mock_transport_and_preserves_toolset_name(self) -> None:
        import httpx2
        from anthropic import Anthropic

        request_json = {
            "model": "synthetic-anthropic-model",
            "max_tokens": 64,
            "messages": [{"role": "user", "content": "offline fixture"}],
            "tools": [{"type": "computer_toolset_20260801"}],
        }
        response_json = _anthropic_tool_use_response()
        received: list[dict[str, Any]] = []

        def handle_request(request: Any) -> Any:
            self.assertEqual(request.method, "POST")
            self.assertEqual(request.url.host, "127.0.0.1")
            self.assertEqual(request.url.path, "/v1/messages")
            received.append(json.loads(request.content))
            return httpx2.Response(200, json=response_json, request=request)

        http_client = httpx2.Client(
            transport=httpx2.MockTransport(handle_request),
            trust_env=False,
        )
        client = Anthropic(
            api_key="sk-test-placeholder",
            base_url="http://127.0.0.1:1",
            http_client=http_client,
            max_retries=0,
        )
        try:
            response = make_anthropic_messages_callback(client)(request_json)
        finally:
            client.close()

        self.assertEqual(received, [request_json])
        tool_use = response["content"][0]
        self.assertEqual(tool_use["type"], "tool_use")
        self.assertEqual(tool_use["name"], "screenshot")
        self.assertEqual(tool_use["toolset_name"], "computer")
        self.assertEqual(tool_use["input"], {})


class AsyncOfflineAnthropicSDKMockTransportTests(unittest.IsolatedAsyncioTestCase):
    @unittest.skipUnless(HAS_HTTPX2 and HAS_ANTHROPIC, "optional anthropic/httpx2 packages are not installed")
    async def test_async_official_client_uses_only_mock_transport_and_preserves_toolset_name(self) -> None:
        import httpx2
        from anthropic import AsyncAnthropic

        request_json = {
            "model": "synthetic-anthropic-model",
            "max_tokens": 64,
            "messages": [{"role": "user", "content": "offline fixture"}],
            "tools": [{"type": "computer_toolset_20260801"}],
        }
        response_json = _anthropic_tool_use_response()
        received: list[dict[str, Any]] = []

        def handle_request(request: Any) -> Any:
            self.assertEqual(request.method, "POST")
            self.assertEqual(request.url.host, "127.0.0.1")
            self.assertEqual(request.url.path, "/v1/messages")
            received.append(json.loads(request.content))
            return httpx2.Response(200, json=response_json, request=request)

        http_client = httpx2.AsyncClient(
            transport=httpx2.MockTransport(handle_request),
            trust_env=False,
        )
        client = AsyncAnthropic(
            api_key="sk-test-placeholder",
            base_url="http://127.0.0.1:1",
            http_client=http_client,
            max_retries=0,
        )
        try:
            response = await make_async_anthropic_messages_callback(client)(request_json)
        finally:
            await client.close()

        self.assertEqual(received, [request_json])
        tool_use = response["content"][0]
        self.assertEqual(tool_use["type"], "tool_use")
        self.assertEqual(tool_use["name"], "screenshot")
        self.assertEqual(tool_use["toolset_name"], "computer")
        self.assertEqual(tool_use["input"], {})


def _openai_computer_call_response() -> dict[str, Any]:
    return {
        "id": "resp_offline_fixture",
        "object": "response",
        "created_at": 1,
        "status": "completed",
        "error": None,
        "incomplete_details": None,
        "instructions": None,
        "max_output_tokens": None,
        "model": "synthetic-openai-model",
        "output": [
            {
                "type": "computer_call",
                "id": "cu_offline_fixture",
                "call_id": "call_offline_fixture",
                "status": "completed",
                "pending_safety_checks": [],
                "actions": [{"type": "screenshot"}],
            }
        ],
        "parallel_tool_calls": True,
        "previous_response_id": None,
        "reasoning": {"effort": None, "summary": None},
        "store": False,
        "temperature": 1.0,
        "text": {"format": {"type": "text"}, "verbosity": "medium"},
        "tool_choice": "auto",
        "tools": [],
        "top_p": 1.0,
        "truncation": "disabled",
        "usage": {
            "input_tokens": 1,
            "input_tokens_details": {"cached_tokens": 0},
            "output_tokens": 1,
            "output_tokens_details": {"reasoning_tokens": 0},
            "total_tokens": 2,
        },
    }


def _anthropic_tool_use_response() -> dict[str, Any]:
    return {
        "id": "msg_offline_fixture",
        "type": "message",
        "role": "assistant",
        "model": "synthetic-anthropic-model",
        "content": [
            {
                "type": "tool_use",
                "id": "toolu_offline_fixture",
                "name": "screenshot",
                "toolset_name": "computer",
                "input": {},
            }
        ],
        "stop_reason": "tool_use",
        "stop_sequence": None,
        "usage": {
            "input_tokens": 1,
            "output_tokens": 1,
            "cache_creation_input_tokens": 0,
            "cache_read_input_tokens": 0,
        },
    }


if __name__ == "__main__":
    unittest.main()
