"""Offline tests for optional official-SDK call adapters."""

from __future__ import annotations

import asyncio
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


if __name__ == "__main__":
    unittest.main()
