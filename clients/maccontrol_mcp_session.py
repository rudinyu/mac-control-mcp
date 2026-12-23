"""Local JSON-RPC stdio sessions for caller-owned MacControl MCP clients.

The sync and async sessions start only an argv-selected local subprocess (never
a shell), perform MCP initialization, expose validated ``tools/list`` pages,
and provide a serialized ``tools/call`` callable for existing MacControl
adapters. Stderr is discarded; protocol errors never include subprocess output
or request payloads.
"""

from __future__ import annotations

import asyncio
import json
import math
import os
import re
import select
import subprocess
import threading
import time
from collections.abc import Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass
from typing import Any


DEFAULT_PROTOCOL_VERSION = "2025-11-25"
SUPPORTED_PROTOCOL_VERSIONS = frozenset({
    "2024-11-05",
    "2025-03-26",
    "2025-06-18",
    "2025-11-25",
})
MAX_FRAME_BYTES = 32 * 1024 * 1024
MAX_CONFIGURABLE_FRAME_BYTES = 64 * 1024 * 1024
# Bound aggregate discovery if a server returns an unending cursor chain.
MAX_TOOL_LIST_PAGES = 100
DEFAULT_STARTUP_TIMEOUT = 10.0
DEFAULT_OPERATION_TIMEOUT = 60.0
DEFAULT_CLOSE_TIMEOUT = 1.0
_CANCEL_WRITE_TIMEOUT = 0.05
_IO_CHUNK_BYTES = 64 * 1024
_TOOL_NAME_PATTERN = re.compile(r"[A-Za-z0-9_.-]{1,128}", re.ASCII)


class MCPStdioSessionError(RuntimeError):
    """Base error for local MCP stdio session failures."""


class MCPStdioStartupError(MCPStdioSessionError):
    """A local server process could not be started or initialized."""


class MCPStdioProtocolError(MCPStdioSessionError):
    """The local server violated the bounded JSON-RPC stdio contract."""


class MCPStdioTransportError(MCPStdioSessionError):
    """The local server exited or its stdio transport failed."""


class MCPStdioTimeoutError(TimeoutError, MCPStdioSessionError):
    """A startup or operation deadline expired."""


class MCPStdioBusyError(MCPStdioSessionError):
    """Another request is already in flight on this serial session."""


class MCPStdioClosedError(MCPStdioSessionError):
    """The session is closed or poisoned and cannot accept more requests."""


@dataclass(frozen=True)
class MCPTool:
    """Validated, caller-facing fields from one MCP tool definition."""

    name: str
    input_schema: Mapping[str, Any]
    description: str | None = None
    title: str | None = None
    output_schema: Mapping[str, Any] | None = None
    annotations: Mapping[str, Any] | None = None

    @property
    def display_title(self) -> str:
        if self.title:
            return self.title
        if self.annotations is not None:
            annotation_title = self.annotations.get("title")
            if isinstance(annotation_title, str) and annotation_title:
                return annotation_title
        return self.name


@dataclass(frozen=True)
class MCPToolsPage:
    """One validated page of MCP tools and its optional opaque continuation cursor."""

    tools: tuple[MCPTool, ...]
    next_cursor: str | None = None


@dataclass(frozen=True)
class MCPQuestion:
    """A question from the server that only the person using the program may answer.

    Show ``message`` and every one of ``choices`` unchanged. Their text follows the
    language of the Mac, so compare nothing with fixed text.
    """

    message: str
    choices: tuple[str, ...]


# Returns the chosen text, or None when the person closed the question.
QuestionHandler = Callable[[MCPQuestion], "str | None"]
AsyncQuestionHandler = Callable[[MCPQuestion], Awaitable["str | None"]]


def _client_capabilities(on_question: Any) -> dict[str, Any]:
    return {} if on_question is None else {"elicitation": {"form": {}}}


def _validate_question_handler(value: Any) -> Any:
    if value is not None and not callable(value):
        raise TypeError("on_question must be callable or None.")
    return value


def _question_from_params(params: Any) -> tuple[MCPQuestion, str] | None:
    """The question and the name of its one field, or None for a form this client cannot show."""
    if not isinstance(params, Mapping) or params.get("mode", "form") != "form":
        return None
    message, schema = params.get("message"), params.get("requestedSchema")
    properties = schema.get("properties") if isinstance(schema, Mapping) else None
    if not isinstance(message, str) or not isinstance(properties, Mapping) or len(properties) != 1:
        return None
    (name, field), = properties.items()
    choices = field.get("enum") if isinstance(field, Mapping) and field.get("type") == "string" else None
    if (not isinstance(choices, list) or not choices or
            any(not isinstance(choice, str) or not choice for choice in choices) or
            len(set(choices)) != len(choices)):
        return None
    return MCPQuestion(message, tuple(choices)), name


def _answer_message(request_id: Any, name: str, question: MCPQuestion, answer: Any) -> dict[str, Any]:
    if answer is not None and answer not in question.choices:
        raise ValueError("on_question must return one of the question's choices or None.")
    result = {"action": "cancel"} if answer is None else {"action": "accept", "content": {name: answer}}
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def _refusal_message(message: Mapping[str, Any]) -> dict[str, Any]:
    known = message["method"] == "elicitation/create"
    error = {"code": -32602, "message": "Unsupported form"} if known else {"code": -32601, "message": "Method not found"}
    return {"jsonrpc": "2.0", "id": message["id"], "error": error}


def _is_server_message(message: Mapping[str, Any]) -> bool:
    """Whether this is the server's own request or notification instead of a response."""
    return (message.get("jsonrpc") == "2.0" and isinstance(message.get("method"), str) and
            ("id" not in message or type(message["id"]) in (str, int)))


def _withdraws(message: Mapping[str, Any], request_id: Any) -> bool:
    params = message.get("params")
    return (message["method"] == "notifications/cancelled" and isinstance(params, Mapping) and
            params.get("requestId") == request_id)


def _validate_argv(argv: Sequence[str]) -> list[str]:
    if isinstance(argv, (str, bytes)) or not isinstance(argv, Sequence):
        raise TypeError("argv must be a non-empty sequence of strings.")
    values = list(argv)
    if not values or any(not isinstance(item, str) or not item or "\x00" in item for item in values):
        raise ValueError("argv must be a non-empty sequence of valid strings.")
    return values


def _validate_timeout(value: Any, name: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"{name} must be a finite positive number of seconds.")
    try:
        seconds = float(value)
    except (OverflowError, ValueError):
        raise ValueError(f"{name} must be a finite positive number of seconds.") from None
    if not math.isfinite(seconds) or seconds <= 0:
        raise ValueError(f"{name} must be a finite positive number of seconds.")
    return seconds


def _validate_frame_limit(value: Any) -> int:
    if type(value) is not int or not 256 <= value <= MAX_CONFIGURABLE_FRAME_BYTES:
        raise ValueError(
            f"max_frame_bytes must be an integer from 256 to {MAX_CONFIGURABLE_FRAME_BYTES}."
        )
    return value


def _encode_frame(message: Mapping[str, Any], max_frame_bytes: int) -> bytes:
    try:
        line = json.dumps(
            message,
            ensure_ascii=False,
            allow_nan=False,
            separators=(",", ":"),
        ).encode("utf-8") + b"\n"
    except (TypeError, ValueError, UnicodeError, RecursionError):
        raise MCPStdioProtocolError("The local MCP request could not be encoded as JSON.") from None
    if len(line) > max_frame_bytes:
        raise MCPStdioProtocolError("The local MCP request exceeded the configured frame limit.")
    return line


def _reject_duplicate_object_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON object key")
        result[key] = value
    return result


def _reject_json_constant(_value: str) -> Any:
    raise ValueError("non-finite JSON number")


def _decode_message(frame: bytes) -> dict[str, Any]:
    try:
        response = json.loads(
            frame.decode("utf-8", errors="strict"),
            object_pairs_hook=_reject_duplicate_object_keys,
            parse_constant=_reject_json_constant,
        )
    except (UnicodeError, json.JSONDecodeError, ValueError, RecursionError):
        raise MCPStdioProtocolError("The local MCP server returned invalid JSON.") from None
    if not isinstance(response, dict):
        raise MCPStdioProtocolError("The local MCP server response must be a JSON object.")
    return response


def _check_response(response: Mapping[str, Any], expected_id: int, expected_method: str) -> dict[str, Any]:
    if response.get("jsonrpc") != "2.0":
        raise MCPStdioProtocolError("The local MCP server returned an invalid JSON-RPC version.")
    actual_id = response.get("id")
    if type(actual_id) is not type(expected_id) or actual_id != expected_id:
        raise MCPStdioProtocolError("The local MCP server response ID did not match the request.")
    if "result" in response and "error" in response:
        raise MCPStdioProtocolError("The local MCP server returned an ambiguous JSON-RPC response.")
    if "error" in response:
        error = response["error"]
        if (
            not isinstance(error, Mapping)
            or type(error.get("code")) is not int
            or not isinstance(error.get("message"), str)
        ):
            raise MCPStdioProtocolError("The local MCP server returned an invalid JSON-RPC error.")
        raise MCPStdioProtocolError("The local MCP server returned a JSON-RPC error response.")
    result = response.get("result")
    if not isinstance(result, dict):
        raise MCPStdioProtocolError("The local MCP server result must be a JSON object.")
    if expected_method == "tools/call":
        return _validate_tool_result(result)
    if expected_method == "tools/list":
        return _validate_tools_list_result(result)
    return result


def _validate_tool_result(result: Mapping[str, Any]) -> dict[str, Any]:
    value = dict(result)
    if "isError" in value and type(value["isError"]) is not bool:
        raise MCPStdioProtocolError("The local MCP tool result has an invalid isError field.")
    if "content" in value and not isinstance(value["content"], list):
        raise MCPStdioProtocolError("The local MCP tool result has an invalid content field.")
    return value


def _validate_tool_schema(value: Any) -> dict[str, Any]:
    schema_types = {"array", "boolean", "integer", "null", "number", "object", "string"}

    def validate_subschema(candidate: Any, depth: int, *, root: bool = False) -> None:
        if depth > 64 or not isinstance(candidate, Mapping):
            raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")
        if root and candidate.get("type") != "object":
            raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")

        if "type" in candidate:
            type_value = candidate["type"]
            if isinstance(type_value, str):
                if type_value not in schema_types:
                    raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")
            elif (
                not isinstance(type_value, list)
                or not type_value
                or any(not isinstance(item, str) or item not in schema_types for item in type_value)
                or len(set(type_value)) != len(type_value)
            ):
                raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")

        if "$schema" in candidate and not isinstance(candidate["$schema"], str):
            raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")
        if "required" in candidate:
            required = candidate["required"]
            if (
                not isinstance(required, list)
                or any(not isinstance(name, str) for name in required)
                or len(set(required)) != len(required)
            ):
                raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")

        for keyword in ("properties", "patternProperties", "$defs", "definitions", "dependentSchemas"):
            if keyword not in candidate:
                continue
            children = candidate[keyword]
            if not isinstance(children, Mapping) or any(not isinstance(name, str) for name in children):
                raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")
            if any(not isinstance(child, (bool, Mapping)) for child in children.values()):
                raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")
            for child in children.values():
                if isinstance(child, Mapping):
                    validate_subschema(child, depth + 1)

        for keyword in ("additionalProperties", "items", "contains", "propertyNames", "not", "if", "then", "else"):
            if keyword not in candidate:
                continue
            child = candidate[keyword]
            if isinstance(child, bool):
                continue
            if keyword == "items" and isinstance(child, list):
                for item in child:
                    if not isinstance(item, (bool, Mapping)):
                        raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")
                    if isinstance(item, Mapping):
                        validate_subschema(item, depth + 1)
                continue
            validate_subschema(child, depth + 1)

        for keyword in ("allOf", "anyOf", "oneOf", "prefixItems"):
            if keyword not in candidate:
                continue
            children = candidate[keyword]
            if not isinstance(children, list) or any(not isinstance(child, (bool, Mapping)) for child in children):
                raise MCPStdioProtocolError("The local MCP tool list contains an invalid JSON schema.")
            for child in children:
                if isinstance(child, Mapping):
                    validate_subschema(child, depth + 1)

    validate_subschema(value, 0, root=True)
    return dict(value)


def _validate_tools_list_result(result: Mapping[str, Any]) -> dict[str, Any]:
    tools = result.get("tools")
    if not isinstance(tools, list):
        raise MCPStdioProtocolError("The local MCP tool list has an invalid tools field.")

    validated_tools: list[dict[str, Any]] = []
    names: set[str] = set()
    for tool in tools:
        if not isinstance(tool, Mapping):
            raise MCPStdioProtocolError("The local MCP tool list contains an invalid tool definition.")
        name = tool.get("name")
        if not isinstance(name, str) or _TOOL_NAME_PATTERN.fullmatch(name) is None:
            raise MCPStdioProtocolError("The local MCP tool list contains an invalid tool name.")
        if name in names:
            raise MCPStdioProtocolError("The local MCP tool list contains duplicate tool names.")
        names.add(name)

        description = tool.get("description")
        if "description" in tool and not isinstance(description, str):
            raise MCPStdioProtocolError("The local MCP tool list contains an invalid tool definition.")
        title = tool.get("title")
        if "title" in tool and not isinstance(title, str):
            raise MCPStdioProtocolError("The local MCP tool list contains an invalid tool definition.")
        annotations = tool.get("annotations")
        if "annotations" in tool:
            if not isinstance(annotations, Mapping):
                raise MCPStdioProtocolError("The local MCP tool list contains invalid annotations.")
            annotations = dict(annotations)
            if "title" in annotations and not isinstance(annotations["title"], str):
                raise MCPStdioProtocolError("The local MCP tool list contains invalid annotations.")
            for hint in ("readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"):
                if hint in annotations and type(annotations[hint]) is not bool:
                    raise MCPStdioProtocolError("The local MCP tool list contains invalid annotations.")
        output_schema = tool.get("outputSchema")
        if "outputSchema" in tool:
            output_schema = _validate_tool_schema(output_schema)
        input_schema = _validate_tool_schema(tool.get("inputSchema"))

        normalized = {"name": name, "inputSchema": input_schema}
        if description is not None:
            normalized["description"] = description
        if title is not None:
            normalized["title"] = title
        if annotations is not None:
            normalized["annotations"] = annotations
        if output_schema is not None:
            normalized["outputSchema"] = output_schema
        validated_tools.append(normalized)

    next_cursor = result.get("nextCursor")
    if "nextCursor" in result and not isinstance(next_cursor, str):
        raise MCPStdioProtocolError("The local MCP tool list has invalid pagination metadata.")

    return {"tools": validated_tools, "nextCursor": next_cursor}


def _tool_page_from_result(result: Mapping[str, Any]) -> MCPToolsPage:
    return MCPToolsPage(
        tools=tuple(
            MCPTool(
                name=tool["name"],
                description=tool.get("description"),
                title=tool.get("title"),
                input_schema=tool["inputSchema"],
                output_schema=tool.get("outputSchema"),
                annotations=tool.get("annotations"),
            )
            for tool in result["tools"]
        ),
        next_cursor=result["nextCursor"],
    )


class MacControlMCPSession:
    """Synchronous local MCP subprocess session with discovery and call transport."""

    def __init__(
        self,
        argv: Sequence[str],
        *,
        startup_timeout: float = DEFAULT_STARTUP_TIMEOUT,
        operation_timeout: float = DEFAULT_OPERATION_TIMEOUT,
        close_timeout: float = DEFAULT_CLOSE_TIMEOUT,
        max_frame_bytes: int = MAX_FRAME_BYTES,
        protocol_version: str = DEFAULT_PROTOCOL_VERSION,
        on_question: QuestionHandler | None = None,
    ) -> None:
        self._on_question = _validate_question_handler(on_question)
        command = _validate_argv(argv)
        self.startup_timeout = _validate_timeout(startup_timeout, "startup_timeout")
        self.operation_timeout = _validate_timeout(operation_timeout, "operation_timeout")
        self.close_timeout = _validate_timeout(close_timeout, "close_timeout")
        self.max_frame_bytes = _validate_frame_limit(max_frame_bytes)
        if protocol_version not in SUPPORTED_PROTOCOL_VERSIONS:
            raise ValueError("protocol_version is not supported by this local MCP client.")

        self._process: subprocess.Popen[bytes] | None = None
        self._read_buffer = bytearray()
        self._next_request_id = 1
        self._inflight = threading.Lock()
        self._closed = False
        self._poisoned = False
        self._ready = False
        self._protocol_version = protocol_version

        try:
            self._process = subprocess.Popen(
                command,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                shell=False,
                bufsize=0,
                close_fds=True,
            )
            assert self._process.stdin is not None and self._process.stdout is not None
            os.set_blocking(self._process.stdin.fileno(), False)
            os.set_blocking(self._process.stdout.fileno(), False)
        except (OSError, ValueError, subprocess.SubprocessError):
            # Popen can succeed before descriptor setup fails. Reap only the
            # child created above, using the same bounded EOF/terminate/kill
            # lifecycle as an initialized session.
            self._poisoned = True
            self.close()
            raise MCPStdioStartupError("Could not start the local MCP server process.") from None

        try:
            self._initialize()
        except BaseException:
            self._poisoned = True
            self.close()
            raise

    @property
    def ready(self) -> bool:
        return self._ready and not self._closed and not self._poisoned

    @property
    def poisoned(self) -> bool:
        return self._poisoned

    def __enter__(self) -> "MacControlMCPSession":
        self._ensure_ready()
        return self

    def __exit__(self, _exc_type: Any, _exc: Any, _tb: Any) -> None:
        self.close()

    def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float | None = None,
    ) -> Mapping[str, Any]:
        if not isinstance(name, str) or not name or not isinstance(arguments, Mapping):
            raise TypeError("tools/call requires a tool name and an arguments mapping.")
        duration = self.operation_timeout if timeout is None else _validate_timeout(timeout, "timeout")
        self._ensure_ready()
        if not self._inflight.acquire(blocking=False):
            raise MCPStdioBusyError("This local MCP session already has an in-flight request.")
        try:
            return self._exchange("tools/call", {"name": name, "arguments": dict(arguments)}, duration)
        except MCPStdioProtocolError:
            self._poisoned = True
            raise
        finally:
            self._inflight.release()

    def list_tools(
        self,
        cursor: str | None = None,
        *,
        timeout: float | None = None,
    ) -> MCPToolsPage:
        """Return one validated tool page without invoking any listed tool."""
        if cursor is not None and not isinstance(cursor, str):
            raise TypeError("tools/list cursor must be a string or None.")
        duration = self.operation_timeout if timeout is None else _validate_timeout(timeout, "timeout")
        self._ensure_ready()
        if not self._inflight.acquire(blocking=False):
            raise MCPStdioBusyError("This local MCP session already has an in-flight request.")
        try:
            params = {} if cursor is None else {"cursor": cursor}
            return _tool_page_from_result(self._exchange("tools/list", params, duration))
        except MCPStdioProtocolError:
            self._poisoned = True
            raise
        finally:
            self._inflight.release()

    def list_all_tools(self, *, timeout: float | None = None) -> MCPToolsPage:
        """Fetch all tool pages sequentially; timeout applies to each page request."""
        tools: list[MCPTool] = []
        tool_names: set[str] = set()
        seen_cursors: set[str | None] = set()
        cursor: str | None = None
        try:
            for _ in range(MAX_TOOL_LIST_PAGES):
                if cursor in seen_cursors:
                    raise MCPStdioProtocolError("The local MCP server returned a cyclic tools/list cursor.")
                seen_cursors.add(cursor)
                page = self.list_tools(cursor, timeout=timeout)
                for tool in page.tools:
                    if tool.name in tool_names:
                        raise MCPStdioProtocolError(
                            "The local MCP server returned a duplicate tool across tools/list pages."
                        )
                    tool_names.add(tool.name)
                    tools.append(tool)
                next_cursor = page.next_cursor
                if next_cursor is None:
                    return MCPToolsPage(tuple(tools))
                if next_cursor in seen_cursors:
                    raise MCPStdioProtocolError("The local MCP server returned a cyclic tools/list cursor.")
                cursor = next_cursor
        except MCPStdioProtocolError:
            self._poisoned = True
            raise

        self._poisoned = True
        raise MCPStdioProtocolError("The local MCP server exceeded the tools/list page limit.")

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        process = self._process
        if process is None:
            return

        # EOF is the graceful shutdown signal for this child-owned stdio session.
        try:
            if process.stdin is not None:
                process.stdin.close()
        except OSError:
            pass

        try:
            process.wait(timeout=self.close_timeout)
        except subprocess.TimeoutExpired:
            try:
                process.terminate()
            except OSError:
                pass
            try:
                process.wait(timeout=self.close_timeout)
            except subprocess.TimeoutExpired:
                try:
                    process.kill()
                except OSError:
                    pass
                try:
                    process.wait(timeout=self.close_timeout)
                except subprocess.TimeoutExpired:
                    pass

        try:
            if process.stdout is not None:
                process.stdout.close()
        except OSError:
            pass

    def _initialize(self) -> None:
        result = self._exchange(
            "initialize",
            {
                "protocolVersion": self._protocol_version,
                "capabilities": _client_capabilities(self._on_question),
                "clientInfo": {"name": "maccontrol-python-client", "version": "1.0.0"},
            },
            self.startup_timeout,
        )
        version = result.get("protocolVersion")
        capabilities = result.get("capabilities")
        server_info = result.get("serverInfo")
        if (
            not isinstance(version, str)
            or version not in SUPPORTED_PROTOCOL_VERSIONS
            or not isinstance(capabilities, Mapping)
            or not isinstance(server_info, Mapping)
            or not isinstance(server_info.get("name"), str)
            or not isinstance(server_info.get("version"), str)
        ):
            raise MCPStdioProtocolError("The local MCP server returned an invalid initialize result.")
        self._protocol_version = version
        self._send_notification({"jsonrpc": "2.0", "method": "notifications/initialized"}, self.startup_timeout)
        self._ready = True

    def _ensure_ready(self) -> None:
        if self._closed or self._poisoned or not self._ready:
            raise MCPStdioClosedError("The local MCP session is not available.")
        process = self._process
        if process is None or process.poll() is not None:
            self._poisoned = True
            raise MCPStdioTransportError("The local MCP server process exited.")

    def _exchange(self, method: str, params: Mapping[str, Any], timeout: float) -> dict[str, Any]:
        if self._closed or self._poisoned:
            raise MCPStdioClosedError("The local MCP session is not available.")
        request_id = self._next_request_id
        self._next_request_id += 1
        message = {"jsonrpc": "2.0", "id": request_id, "method": method, "params": dict(params)}
        frame = _encode_frame(message, self.max_frame_bytes)
        deadline = time.monotonic() + timeout
        try:
            self._ensure_process_running()
            self._write_frame(frame, deadline)
            while True:
                response = _decode_message(self._read_frame(deadline))
                # Without on_question no server request is expected, but notifications can always arrive.
                if not _is_server_message(response) or (self._on_question is None and "id" in response):
                    return _check_response(response, request_id, method)
                if "id" in response:
                    # Time the person takes to answer does not count towards the operation.
                    asked_at = time.monotonic()
                    reply = self._answer(response)
                    deadline += time.monotonic() - asked_at
                    self._write_frame(_encode_frame(reply, self.max_frame_bytes), deadline)
        except BaseException:
            self._send_cancel_best_effort(request_id)
            self._poisoned = True
            raise

    def _answer(self, message: Mapping[str, Any]) -> dict[str, Any]:
        parsed = _question_from_params(message.get("params")) if message["method"] == "elicitation/create" else None
        if parsed is None or self._on_question is None:
            return _refusal_message(message)
        question, name = parsed
        return _answer_message(message["id"], name, question, self._on_question(question))

    def _ensure_process_running(self) -> None:
        process = self._process
        if process is None or process.poll() is not None:
            raise MCPStdioTransportError("The local MCP server process exited.")

    def _write_frame(self, frame: bytes, deadline: float) -> None:
        process = self._process
        if process is None or process.stdin is None:
            raise MCPStdioTransportError("The local MCP stdio transport is unavailable.")
        descriptor = process.stdin.fileno()
        offset = 0
        while offset < len(frame):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise MCPStdioTimeoutError("The local MCP operation timed out.")
            try:
                _readable, writable, _errors = select.select([], [descriptor], [], remaining)
                if not writable:
                    raise MCPStdioTimeoutError("The local MCP operation timed out.")
                written = os.write(descriptor, frame[offset:offset + _IO_CHUNK_BYTES])
            except MCPStdioTimeoutError:
                raise
            except BlockingIOError:
                continue
            except (OSError, ValueError, InterruptedError):
                raise MCPStdioTransportError("The local MCP stdio write failed.") from None
            if written <= 0:
                raise MCPStdioTransportError("The local MCP stdio write failed.")
            offset += written

    def _read_frame(self, deadline: float) -> bytes:
        process = self._process
        if process is None or process.stdout is None:
            raise MCPStdioTransportError("The local MCP stdio transport is unavailable.")
        descriptor = process.stdout.fileno()
        while True:
            newline = self._read_buffer.find(b"\n")
            if newline >= 0:
                frame_size = newline + 1
                if frame_size > self.max_frame_bytes:
                    raise MCPStdioProtocolError("The local MCP response exceeded the configured frame limit.")
                frame = bytes(self._read_buffer[:frame_size])
                del self._read_buffer[:frame_size]
                return frame
            if len(self._read_buffer) >= self.max_frame_bytes:
                raise MCPStdioProtocolError("The local MCP response exceeded the configured frame limit.")

            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise MCPStdioTimeoutError("The local MCP operation timed out.")
            try:
                readable, _writable, _errors = select.select([descriptor], [], [], remaining)
                if not readable:
                    raise MCPStdioTimeoutError("The local MCP operation timed out.")
                read_size = min(_IO_CHUNK_BYTES, self.max_frame_bytes + 1 - len(self._read_buffer))
                chunk = os.read(descriptor, read_size)
            except MCPStdioTimeoutError:
                raise
            except BlockingIOError:
                continue
            except (OSError, ValueError, InterruptedError):
                raise MCPStdioTransportError("The local MCP stdio read failed.") from None
            if not chunk:
                if self._read_buffer:
                    raise MCPStdioProtocolError("The local MCP server ended an incomplete JSON-RPC frame.")
                raise MCPStdioTransportError("The local MCP server closed its output stream.")
            self._read_buffer.extend(chunk)
            if len(self._read_buffer) > self.max_frame_bytes:
                raise MCPStdioProtocolError("The local MCP response exceeded the configured frame limit.")

    def _send_notification(self, message: Mapping[str, Any], timeout: float) -> None:
        frame = _encode_frame(message, self.max_frame_bytes)
        self._write_frame(frame, time.monotonic() + timeout)

    def _send_cancel_best_effort(self, request_id: int) -> None:
        process = self._process
        if process is None or process.stdin is None or process.poll() is not None:
            return
        try:
            frame = _encode_frame({
                "jsonrpc": "2.0",
                "method": "notifications/cancelled",
                "params": {"requestId": request_id, "reason": "client stopped waiting"},
            }, self.max_frame_bytes)
            self._write_frame(frame, time.monotonic() + _CANCEL_WRITE_TIMEOUT)
        except BaseException:
            pass


class AsyncMacControlMCPSession:
    """Async local MCP subprocess session with discovery and call transport."""

    def __init__(
        self,
        argv: Sequence[str],
        *,
        startup_timeout: float = DEFAULT_STARTUP_TIMEOUT,
        operation_timeout: float = DEFAULT_OPERATION_TIMEOUT,
        close_timeout: float = DEFAULT_CLOSE_TIMEOUT,
        max_frame_bytes: int = MAX_FRAME_BYTES,
        protocol_version: str = DEFAULT_PROTOCOL_VERSION,
        on_question: AsyncQuestionHandler | None = None,
    ) -> None:
        self._on_question = _validate_question_handler(on_question)
        self._argv = _validate_argv(argv)
        self.startup_timeout = _validate_timeout(startup_timeout, "startup_timeout")
        self.operation_timeout = _validate_timeout(operation_timeout, "operation_timeout")
        self.close_timeout = _validate_timeout(close_timeout, "close_timeout")
        self.max_frame_bytes = _validate_frame_limit(max_frame_bytes)
        if protocol_version not in SUPPORTED_PROTOCOL_VERSIONS:
            raise ValueError("protocol_version is not supported by this local MCP client.")

        self._protocol_version = protocol_version
        self._process: asyncio.subprocess.Process | None = None
        self._next_request_id = 1
        self._inflight = asyncio.Lock()
        self._lifecycle_lock = asyncio.Lock()
        self._closed = False
        self._poisoned = False
        self._ready = False

    @property
    def ready(self) -> bool:
        return self._ready and not self._closed and not self._poisoned

    @property
    def poisoned(self) -> bool:
        return self._poisoned

    async def start(self) -> "AsyncMacControlMCPSession":
        async with self._lifecycle_lock:
            return await self._start_locked()

    async def _start_locked(self) -> "AsyncMacControlMCPSession":
        if self._closed or self._poisoned:
            raise MCPStdioClosedError("The local MCP session is not available.")
        if self._ready:
            return self
        try:
            self._process = await asyncio.create_subprocess_exec(
                *self._argv,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL,
                limit=self.max_frame_bytes,
            )
        except (OSError, ValueError, subprocess.SubprocessError):
            self._poisoned = True
            raise MCPStdioStartupError("Could not start the local MCP server process.") from None

        try:
            result = await self._exchange(
                "initialize",
                {
                    "protocolVersion": self._protocol_version,
                    "capabilities": _client_capabilities(self._on_question),
                    "clientInfo": {"name": "maccontrol-python-client", "version": "1.0.0"},
                },
                self.startup_timeout,
            )
            version = result.get("protocolVersion")
            capabilities = result.get("capabilities")
            server_info = result.get("serverInfo")
            if (
                not isinstance(version, str)
                or version not in SUPPORTED_PROTOCOL_VERSIONS
                or not isinstance(capabilities, Mapping)
                or not isinstance(server_info, Mapping)
                or not isinstance(server_info.get("name"), str)
                or not isinstance(server_info.get("version"), str)
            ):
                raise MCPStdioProtocolError("The local MCP server returned an invalid initialize result.")
            self._protocol_version = version
            await self._send_notification({"jsonrpc": "2.0", "method": "notifications/initialized"}, self.startup_timeout)
            self._ready = True
            return self
        except BaseException:
            self._poisoned = True
            await self._close_locked()
            raise

    async def __aenter__(self) -> "AsyncMacControlMCPSession":
        return await self.start()

    async def __aexit__(self, _exc_type: Any, _exc: Any, _tb: Any) -> None:
        await self.close()

    async def __call__(
        self,
        name: str,
        arguments: Mapping[str, Any],
        *,
        timeout: float | None = None,
    ) -> Mapping[str, Any]:
        if not isinstance(name, str) or not name or not isinstance(arguments, Mapping):
            raise TypeError("tools/call requires a tool name and an arguments mapping.")
        duration = self.operation_timeout if timeout is None else _validate_timeout(timeout, "timeout")
        if not self.ready:
            raise MCPStdioClosedError("The local MCP session is not available.")
        if self._inflight.locked():
            raise MCPStdioBusyError("This local MCP session already has an in-flight request.")
        await self._inflight.acquire()
        try:
            return await self._exchange("tools/call", {"name": name, "arguments": dict(arguments)}, duration)
        except MCPStdioProtocolError:
            self._poisoned = True
            raise
        finally:
            self._inflight.release()

    async def list_tools(
        self,
        cursor: str | None = None,
        *,
        timeout: float | None = None,
    ) -> MCPToolsPage:
        """Return one validated tool page without invoking any listed tool."""
        if cursor is not None and not isinstance(cursor, str):
            raise TypeError("tools/list cursor must be a string or None.")
        duration = self.operation_timeout if timeout is None else _validate_timeout(timeout, "timeout")
        if not self.ready:
            raise MCPStdioClosedError("The local MCP session is not available.")
        if self._inflight.locked():
            raise MCPStdioBusyError("This local MCP session already has an in-flight request.")
        await self._inflight.acquire()
        try:
            params = {} if cursor is None else {"cursor": cursor}
            return _tool_page_from_result(await self._exchange("tools/list", params, duration))
        except MCPStdioProtocolError:
            self._poisoned = True
            raise
        finally:
            self._inflight.release()

    async def list_all_tools(self, *, timeout: float | None = None) -> MCPToolsPage:
        """Fetch all tool pages sequentially; timeout applies to each page request."""
        tools: list[MCPTool] = []
        tool_names: set[str] = set()
        seen_cursors: set[str | None] = set()
        cursor: str | None = None
        try:
            for _ in range(MAX_TOOL_LIST_PAGES):
                if cursor in seen_cursors:
                    raise MCPStdioProtocolError("The local MCP server returned a cyclic tools/list cursor.")
                seen_cursors.add(cursor)
                page = await self.list_tools(cursor, timeout=timeout)
                for tool in page.tools:
                    if tool.name in tool_names:
                        raise MCPStdioProtocolError(
                            "The local MCP server returned a duplicate tool across tools/list pages."
                        )
                    tool_names.add(tool.name)
                    tools.append(tool)
                next_cursor = page.next_cursor
                if next_cursor is None:
                    return MCPToolsPage(tuple(tools))
                if next_cursor in seen_cursors:
                    raise MCPStdioProtocolError("The local MCP server returned a cyclic tools/list cursor.")
                cursor = next_cursor
        except MCPStdioProtocolError:
            self._poisoned = True
            raise

        self._poisoned = True
        raise MCPStdioProtocolError("The local MCP server exceeded the tools/list page limit.")

    async def close(self) -> None:
        async with self._lifecycle_lock:
            await self._close_locked()

    async def _close_locked(self) -> None:
        if self._closed:
            return
        self._closed = True
        process = self._process
        if process is None:
            return
        if process.stdin is not None:
            process.stdin.close()
            try:
                await asyncio.wait_for(process.stdin.wait_closed(), timeout=self.close_timeout)
            except (asyncio.TimeoutError, OSError, RuntimeError):
                pass
        try:
            await asyncio.wait_for(process.wait(), timeout=self.close_timeout)
        except asyncio.TimeoutError:
            try:
                process.terminate()
            except ProcessLookupError:
                pass
            try:
                await asyncio.wait_for(process.wait(), timeout=self.close_timeout)
            except asyncio.TimeoutError:
                try:
                    process.kill()
                except ProcessLookupError:
                    pass
                try:
                    await asyncio.wait_for(process.wait(), timeout=self.close_timeout)
                except asyncio.TimeoutError:
                    pass

    async def _exchange(self, method: str, params: Mapping[str, Any], timeout: float) -> dict[str, Any]:
        if self._closed or self._poisoned:
            raise MCPStdioClosedError("The local MCP session is not available.")
        request_id = self._next_request_id
        self._next_request_id += 1
        frame = _encode_frame(
            {"jsonrpc": "2.0", "id": request_id, "method": method, "params": dict(params)},
            self.max_frame_bytes,
        )
        deadline = asyncio.get_running_loop().time() + timeout
        try:
            self._ensure_process_running()
            await self._write_frame(frame, deadline)
            while True:
                response = _decode_message(await self._read_frame(deadline))
                # Without on_question no server request is expected, but notifications can always arrive.
                if not _is_server_message(response) or (self._on_question is None and "id" in response):
                    return _check_response(response, request_id, method)
                if "id" in response:
                    # Time the person takes to answer does not count towards the operation.
                    asked_at = asyncio.get_running_loop().time()
                    reply = await self._answer(response)
                    deadline += asyncio.get_running_loop().time() - asked_at
                    if reply is not None:
                        await self._write_frame(_encode_frame(reply, self.max_frame_bytes), deadline)
        except asyncio.CancelledError:
            await self._send_cancel_best_effort(request_id)
            self._poisoned = True
            raise
        except BaseException:
            await self._send_cancel_best_effort(request_id)
            self._poisoned = True
            raise

    async def _answer(self, message: Mapping[str, Any]) -> dict[str, Any] | None:
        """The reply to the server's request, or None when it withdrew the question, whose handler is then cancelled."""
        parsed = _question_from_params(message.get("params")) if message["method"] == "elicitation/create" else None
        if parsed is None or self._on_question is None:
            return _refusal_message(message)
        question, name = parsed
        answer = asyncio.ensure_future(self._on_question(question))
        withdrawal = asyncio.ensure_future(self._wait_for_withdrawal(message["id"]))
        try:
            await asyncio.wait({answer, withdrawal}, return_when=asyncio.FIRST_COMPLETED)
            if answer.done():
                return _answer_message(message["id"], name, question, answer.result())
            withdrawal.result()
            return None
        finally:
            for task in (answer, withdrawal):
                task.cancel()
            await asyncio.gather(answer, withdrawal, return_exceptions=True)

    async def _wait_for_withdrawal(self, request_id: Any) -> None:
        while True:
            # A cancelled read leaves what it received in the stream's buffer.
            message = _decode_message(await self._read_frame(math.inf))
            if not _is_server_message(message) or "id" in message:
                raise MCPStdioProtocolError("The local MCP server answered while its question was open.")
            if _withdraws(message, request_id):
                return

    def _ensure_process_running(self) -> None:
        process = self._process
        if process is None or process.returncode is not None:
            raise MCPStdioTransportError("The local MCP server process exited.")

    async def _write_frame(self, frame: bytes, deadline: float) -> None:
        process = self._process
        if process is None or process.stdin is None:
            raise MCPStdioTransportError("The local MCP stdio transport is unavailable.")
        loop = asyncio.get_running_loop()
        for offset in range(0, len(frame), _IO_CHUNK_BYTES):
            remaining = deadline - loop.time()
            if remaining <= 0:
                raise MCPStdioTimeoutError("The local MCP operation timed out.")
            try:
                process.stdin.write(frame[offset:offset + _IO_CHUNK_BYTES])
                await asyncio.wait_for(process.stdin.drain(), timeout=remaining)
            except asyncio.TimeoutError:
                raise MCPStdioTimeoutError("The local MCP operation timed out.") from None
            except (BrokenPipeError, ConnectionResetError, OSError, RuntimeError):
                raise MCPStdioTransportError("The local MCP stdio write failed.") from None

    async def _read_frame(self, deadline: float) -> bytes:
        process = self._process
        if process is None or process.stdout is None:
            raise MCPStdioTransportError("The local MCP stdio transport is unavailable.")
        remaining = deadline - asyncio.get_running_loop().time()
        if remaining <= 0:
            raise MCPStdioTimeoutError("The local MCP operation timed out.")
        try:
            frame = await asyncio.wait_for(
                process.stdout.readline(), timeout=None if math.isinf(remaining) else remaining
            )
        except asyncio.TimeoutError:
            raise MCPStdioTimeoutError("The local MCP operation timed out.") from None
        except (asyncio.LimitOverrunError, ValueError):
            raise MCPStdioProtocolError("The local MCP response exceeded the configured frame limit.") from None
        except (BrokenPipeError, ConnectionResetError, OSError, RuntimeError):
            raise MCPStdioTransportError("The local MCP stdio read failed.") from None
        if not frame:
            raise MCPStdioTransportError("The local MCP server closed its output stream.")
        if len(frame) > self.max_frame_bytes:
            raise MCPStdioProtocolError("The local MCP response exceeded the configured frame limit.")
        if not frame.endswith(b"\n"):
            raise MCPStdioProtocolError("The local MCP server returned an incomplete JSON-RPC frame.")
        return frame

    async def _send_notification(self, message: Mapping[str, Any], timeout: float) -> None:
        frame = _encode_frame(message, self.max_frame_bytes)
        await self._write_frame(frame, asyncio.get_running_loop().time() + timeout)

    async def _send_cancel_best_effort(self, request_id: int) -> None:
        process = self._process
        if process is None or process.stdin is None or process.returncode is not None:
            return
        try:
            frame = _encode_frame({
                "jsonrpc": "2.0",
                "method": "notifications/cancelled",
                "params": {"requestId": request_id, "reason": "client stopped waiting"},
            }, self.max_frame_bytes)
            await self._write_frame(
                frame,
                asyncio.get_running_loop().time() + _CANCEL_WRITE_TIMEOUT,
            )
        except BaseException:
            pass


__all__ = [
    "AsyncMacControlMCPSession",
    "AsyncQuestionHandler",
    "DEFAULT_CLOSE_TIMEOUT",
    "DEFAULT_OPERATION_TIMEOUT",
    "DEFAULT_PROTOCOL_VERSION",
    "DEFAULT_STARTUP_TIMEOUT",
    "MAX_CONFIGURABLE_FRAME_BYTES",
    "MAX_FRAME_BYTES",
    "MCPTool",
    "MCPQuestion",
    "MCPStdioBusyError",
    "MCPStdioClosedError",
    "MCPStdioProtocolError",
    "MCPStdioSessionError",
    "MCPStdioStartupError",
    "MCPStdioTimeoutError",
    "MCPStdioTransportError",
    "MCPToolsPage",
    "MacControlMCPSession",
    "QuestionHandler",
    "SUPPORTED_PROTOCOL_VERSIONS",
]
