"""Offline official-SDK callback and bounded-loop integration tests."""

from __future__ import annotations

import asyncio
import importlib.util
import json
import sys
import tempfile
import unittest
from collections.abc import Mapping
from pathlib import Path
from types import SimpleNamespace
from typing import Any
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_maccontrol_mcp_transport_e2e import (
    APP_NAME,
    WINDOW_ID,
    _call_summary as _stdio_fixture_call_summary,
    _argv as _stdio_fixture_argv,
    _events as _stdio_fixture_events,
)

from clients.maccontrol_provider_sdk import (
    make_anthropic_messages_callback,
    make_async_anthropic_messages_callback,
    make_async_openai_responses_callback,
    make_openai_responses_callback,
)
from clients.maccontrol_anthropic_loop import (
    run_anthropic_messages_loop,
    run_anthropic_messages_loop_async,
)
from clients.maccontrol_computer import (
    ANTHROPIC_TOOLSET,
    AnthropicComputerAdapter,
    AsyncAnthropicComputerAdapter,
    AsyncOpenAIComputerAdapter,
    OpenAIComputerAdapter,
)
from clients.maccontrol_mcp_session import (
    AsyncMacControlMCPSession,
    MacControlMCPSession,
)
from clients.maccontrol_openai_loop import (
    run_openai_responses_loop,
    run_openai_responses_loop_async,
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

    @unittest.skipUnless(HAS_HTTPX2 and HAS_OPENAI, "optional openai/httpx2 packages are not installed")
    def test_official_client_runs_bounded_loop_through_local_stdio_fixture(self) -> None:
        import httpx2
        from openai import OpenAI

        received: list[dict[str, Any]] = []
        responses = [
            _openai_loop_tool_response("response-screen", "call-screen", {"type": "screenshot"}),
            _openai_loop_tool_response(
                "response-click",
                "call-click",
                {"type": "click", "button": "left", "x": 5, "y": 7},
            ),
            _openai_loop_final_response("response-final"),
        ]

        def handle_request(request: Any) -> Any:
            self.assertEqual(request.method, "POST")
            self.assertEqual(request.url.host, "127.0.0.1")
            self.assertEqual(request.url.path, "/v1/responses")
            received.append(json.loads(request.content))
            return httpx2.Response(200, json=responses.pop(0), request=request)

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
            with tempfile.TemporaryDirectory() as directory:
                marker = str(Path(directory) / "events")
                session = MacControlMCPSession(
                    _stdio_fixture_argv(marker),
                    startup_timeout=2.0,
                    operation_timeout=2.0,
                    close_timeout=2.0,
                )
                child = session._process
                try:
                    result = run_openai_responses_loop(
                        make_openai_responses_callback(client),
                        OpenAIComputerAdapter(session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0),
                        _openai_loop_initial_request(),
                        max_model_turns=3,
                        max_computer_calls=2,
                    )
                finally:
                    session.close()

                self.assertEqual(child.poll(), 0)
                self.assertTrue(result.completed)
                self.assertEqual((result.model_turns, result.computer_calls), (3, 2))
                self.assertEqual(len(received), 3)
                self.assertEqual(
                    [request.get("previous_response_id") for request in received],
                    [None, "response-screen", "response-click"],
                )
                self.assertEqual(received[1]["input"][0]["call_id"], "call-screen")
                self.assertEqual(received[1]["input"][0]["output"]["type"], "computer_screenshot")
                self.assertEqual(received[2]["input"][0]["call_id"], "call-click")
                self.assertEqual(_stdio_fixture_events(marker), [
                    "initialize",
                    "notifications/initialized",
                    "tools/call",
                    "tools/call",
                    "eof",
                ])
        finally:
            client.close()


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

    @unittest.skipUnless(HAS_HTTPX2 and HAS_OPENAI, "optional openai/httpx2 packages are not installed")
    async def test_official_async_client_runs_bounded_loop_through_local_stdio_fixture(self) -> None:
        import httpx2
        from openai import AsyncOpenAI

        received: list[dict[str, Any]] = []
        responses = [
            _openai_loop_tool_response("response-screen", "call-screen", {"type": "screenshot"}),
            _openai_loop_tool_response(
                "response-click",
                "call-click",
                {"type": "click", "button": "left", "x": 5, "y": 7},
            ),
            _openai_loop_final_response("response-final"),
        ]

        def handle_request(request: Any) -> Any:
            self.assertEqual(request.method, "POST")
            self.assertEqual(request.url.host, "127.0.0.1")
            self.assertEqual(request.url.path, "/v1/responses")
            received.append(json.loads(request.content))
            return httpx2.Response(200, json=responses.pop(0), request=request)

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
            with tempfile.TemporaryDirectory() as directory:
                marker = str(Path(directory) / "events")
                exchange_methods: list[str] = []
                call_summaries: list[tuple[Any, ...]] = []
                original_exchange = AsyncMacControlMCPSession._exchange
                session = AsyncMacControlMCPSession(
                    _stdio_fixture_argv(marker),
                    startup_timeout=2.0,
                    operation_timeout=2.0,
                    close_timeout=2.0,
                )
                child = None

                async def track_exchange(
                    current_session: AsyncMacControlMCPSession,
                    method: str,
                    params: Mapping[str, Any],
                    timeout: float,
                ) -> dict[str, Any]:
                    exchange_methods.append(method)
                    if method == "tools/call":
                        call_summaries.append(_stdio_fixture_call_summary(params))
                    return await original_exchange(current_session, method, params, timeout)

                with mock.patch.object(AsyncMacControlMCPSession, "_exchange", track_exchange):
                    try:
                        async with session:
                            child = session._process
                            result = await run_openai_responses_loop_async(
                                make_async_openai_responses_callback(client),
                                AsyncOpenAIComputerAdapter(
                                    session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0
                                ),
                                _openai_loop_initial_request(),
                                max_model_turns=3,
                                max_computer_calls=2,
                            )
                    finally:
                        await session.close()

                self.assertIsNotNone(child)
                self.assertEqual(await child.wait(), 0)
                self.assertTrue(result.completed)
                self.assertEqual((result.model_turns, result.computer_calls), (3, 2))
                self.assertEqual(responses, [])
                self.assertEqual(len(received), 3)
                self.assertEqual(received[0], _openai_loop_initial_request())
                self.assertEqual(
                    [request.get("previous_response_id") for request in received],
                    [None, "response-screen", "response-click"],
                )
                for request, call_id in zip(received[1:], ("call-screen", "call-click")):
                    self.assertEqual(request["model"], _openai_loop_initial_request()["model"])
                    self.assertEqual(request["tools"], _openai_loop_initial_request()["tools"])
                    self.assertEqual(len(request["input"]), 1)
                    output = request["input"][0]
                    self.assertEqual(output["type"], "computer_call_output")
                    self.assertEqual(output["call_id"], call_id)
                    self.assertEqual(output["output"]["type"], "computer_screenshot")
                    self.assertTrue(output["output"]["image_url"].startswith("data:image/jpeg;base64,"))
                self.assertEqual(exchange_methods, ["initialize", "tools/call", "tools/call"])
                self.assertEqual(call_summaries, [
                    ("screenshot", True, True, True, True, True, True, True),
                    ("click", True, True, True, True, True, True, True),
                ])
                self.assertEqual(_stdio_fixture_events(marker), [
                    "initialize",
                    "notifications/initialized",
                    "tools/call",
                    "tools/call",
                    "eof",
                ])
        finally:
            await client.close()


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

    @unittest.skipUnless(HAS_HTTPX2 and HAS_ANTHROPIC, "optional anthropic/httpx2 packages are not installed")
    def test_official_client_runs_bounded_loop_through_local_stdio_fixture(self) -> None:
        import httpx2
        from anthropic import Anthropic

        received: list[dict[str, Any]] = []
        responses = [
            _anthropic_loop_tool_response("message-screen", "tool-screen", "screenshot", {}),
            _anthropic_loop_tool_response(
                "message-click", "tool-click", "left_click", {"coordinate": [5, 7]}
            ),
            _anthropic_loop_final_response("message-final"),
        ]

        def handle_request(request: Any) -> Any:
            self.assertEqual(request.method, "POST")
            self.assertEqual(request.url.host, "127.0.0.1")
            self.assertEqual(request.url.path, "/v1/messages")
            received.append(json.loads(request.content))
            return httpx2.Response(200, json=responses.pop(0), request=request)

        http_client = httpx2.Client(
            transport=httpx2.MockTransport(handle_request),
            trust_env=False,
        )
        client = Anthropic(
            api_key="sk-test-placeholder",
            base_url="http://127.0.0.1",
            http_client=http_client,
            max_retries=0,
        )
        try:
            with tempfile.TemporaryDirectory() as directory:
                marker = str(Path(directory) / "events")
                exchange_methods: list[str] = []
                call_summaries: list[tuple[Any, ...]] = []
                original_exchange = MacControlMCPSession._exchange

                def track_exchange(
                    session: MacControlMCPSession,
                    method: str,
                    params: Mapping[str, Any],
                    timeout: float,
                ) -> dict[str, Any]:
                    exchange_methods.append(method)
                    if method == "tools/call":
                        call_summaries.append(_stdio_fixture_call_summary(params))
                    return original_exchange(session, method, params, timeout)

                with mock.patch.object(MacControlMCPSession, "_exchange", track_exchange):
                    session = MacControlMCPSession(
                        _stdio_fixture_argv(marker),
                        startup_timeout=2.0,
                        operation_timeout=2.0,
                        close_timeout=2.0,
                    )
                    child = session._process
                    try:
                        result = run_anthropic_messages_loop(
                            make_anthropic_messages_callback(client),
                            AnthropicComputerAdapter(
                                session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0
                            ),
                            _anthropic_loop_initial_request(),
                            max_model_turns=3,
                            max_computer_blocks=2,
                        )
                    finally:
                        session.close()

                self.assertEqual(child.wait(timeout=2.0), 0)
                self.assertTrue(result.completed)
                self.assertEqual((result.model_turns, result.computer_blocks), (3, 2))
                self.assertEqual(responses, [])
                self.assertEqual(len(received), 3)
                initial_request = _anthropic_loop_initial_request()
                self.assertEqual(received[0], initial_request)
                for request in received:
                    self.assertEqual(request["model"], initial_request["model"])
                    self.assertEqual(request["max_tokens"], initial_request["max_tokens"])
                    self.assertEqual(request["tools"], initial_request["tools"])
                expected_tool_uses = (
                    {
                        "type": "tool_use",
                        "id": "tool-screen",
                        "name": "screenshot",
                        "toolset_name": "computer",
                        "input": {},
                        "caller": None,
                    },
                    {
                        "type": "tool_use",
                        "id": "tool-click",
                        "name": "left_click",
                        "toolset_name": "computer",
                        "input": {"coordinate": [5, 7]},
                        "caller": None,
                    },
                )
                for request, tool_use in zip(received[1:], expected_tool_uses):
                    self.assertEqual(request["messages"][0], initial_request["messages"][0])
                    self.assertEqual(request["messages"][-2], {"role": "assistant", "content": [tool_use]})
                    user_content = request["messages"][-1]
                    self.assertEqual(user_content["role"], "user")
                    self.assertEqual(len(user_content["content"]), 1)
                    tool_result = user_content["content"][0]
                    self.assertEqual(tool_result["type"], "tool_result")
                    self.assertEqual(tool_result["tool_use_id"], tool_use["id"])
                    self.assertEqual(tool_result["toolset_name"], "computer")
                self.assertEqual(exchange_methods, ["initialize", "tools/call", "tools/call"])
                self.assertEqual(call_summaries, [
                    ("screenshot", True, True, True, True, True, True, True),
                    ("click", True, True, True, True, True, True, True),
                ])
                self.assertEqual(_stdio_fixture_events(marker), [
                    "initialize",
                    "notifications/initialized",
                    "tools/call",
                    "tools/call",
                    "eof",
                ])
        finally:
            client.close()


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

    @unittest.skipUnless(HAS_HTTPX2 and HAS_ANTHROPIC, "optional anthropic/httpx2 packages are not installed")
    async def test_official_async_client_runs_bounded_loop_through_local_stdio_fixture(self) -> None:
        import httpx2
        from anthropic import AsyncAnthropic

        received: list[dict[str, Any]] = []
        responses = [
            _anthropic_loop_tool_response("message-screen", "tool-screen", "screenshot", {}),
            _anthropic_loop_tool_response(
                "message-click", "tool-click", "left_click", {"coordinate": [5, 7]}
            ),
            _anthropic_loop_final_response("message-final"),
        ]

        def handle_request(request: Any) -> Any:
            self.assertEqual(request.method, "POST")
            self.assertEqual(request.url.host, "127.0.0.1")
            self.assertEqual(request.url.path, "/v1/messages")
            received.append(json.loads(request.content))
            return httpx2.Response(200, json=responses.pop(0), request=request)

        http_client = httpx2.AsyncClient(
            transport=httpx2.MockTransport(handle_request),
            trust_env=False,
        )
        client = AsyncAnthropic(
            api_key="sk-test-placeholder",
            base_url="http://127.0.0.1",
            http_client=http_client,
            max_retries=0,
        )
        try:
            with tempfile.TemporaryDirectory() as directory:
                marker = str(Path(directory) / "events")
                session = AsyncMacControlMCPSession(
                    _stdio_fixture_argv(marker),
                    startup_timeout=2.0,
                    operation_timeout=2.0,
                    close_timeout=2.0,
                )
                child = None
                try:
                    async with session:
                        child = session._process
                        result = await run_anthropic_messages_loop_async(
                            make_async_anthropic_messages_callback(client),
                            AsyncAnthropicComputerAdapter(
                                session, app=APP_NAME, window_id=WINDOW_ID, timeout=2.0
                            ),
                            _anthropic_loop_initial_request(),
                            max_model_turns=3,
                            max_computer_blocks=2,
                        )
                finally:
                    await session.close()

                self.assertIsNotNone(child)
                self.assertEqual(await child.wait(), 0)
                self.assertTrue(result.completed)
                self.assertEqual((result.model_turns, result.computer_blocks), (3, 2))
                self.assertEqual(len(received), 3)
                self.assertEqual(
                    received[1]["messages"][-1]["content"][0]["tool_use_id"],
                    "tool-screen",
                )
                self.assertEqual(
                    received[2]["messages"][-1]["content"][0]["tool_use_id"],
                    "tool-click",
                )
                self.assertEqual(_stdio_fixture_events(marker), [
                    "initialize",
                    "notifications/initialized",
                    "tools/call",
                    "tools/call",
                    "eof",
                ])
        finally:
            await client.close()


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


def _openai_loop_initial_request() -> dict[str, Any]:
    return {
        "model": "synthetic-openai-model",
        "input": [{"role": "user", "content": "offline fixture"}],
        "tools": [{"type": "computer", "display_width": 64, "display_height": 48}],
    }


def _openai_loop_tool_response(
    response_id: str,
    call_id: str,
    action: Mapping[str, Any],
) -> dict[str, Any]:
    response = _openai_computer_call_response()
    response["id"] = response_id
    response["output"][0]["call_id"] = call_id
    response["output"][0]["actions"] = [dict(action)]
    return response


def _openai_loop_final_response(response_id: str) -> dict[str, Any]:
    response = _openai_computer_call_response()
    response["id"] = response_id
    response["output"] = []
    return response


def _anthropic_loop_initial_request() -> dict[str, Any]:
    return {
        "model": "synthetic-anthropic-model",
        "max_tokens": 64,
        "messages": [{"role": "user", "content": "offline fixture"}],
        "tools": [{"type": ANTHROPIC_TOOLSET}],
    }


def _anthropic_loop_tool_response(
    response_id: str,
    tool_id: str,
    name: str,
    tool_input: Mapping[str, Any],
) -> dict[str, Any]:
    response = _anthropic_tool_use_response()
    response["id"] = response_id
    response["content"][0].update({
        "id": tool_id,
        "name": name,
        "input": dict(tool_input),
    })
    return response


def _anthropic_loop_final_response(response_id: str) -> dict[str, Any]:
    response = _anthropic_tool_use_response()
    response["id"] = response_id
    response["content"] = []
    response["stop_reason"] = "end_turn"
    return response


if __name__ == "__main__":
    unittest.main()
