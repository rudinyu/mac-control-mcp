#!/usr/bin/env python3
"""Local stdio-to-browser-bridge liveness tests with synthetic Native Messaging peers only."""

import json
import os
import select
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid


MAX_FRAME_BYTES = 1_000_000
OPERATION_PROMPT_UNAVAILABLE = "The active operation status could not be registered, so the operation was not performed."


class OperationPromptUnavailable(Exception):
    pass


def send_frame(connection, message):
    body = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if not body or len(body) > MAX_FRAME_BYTES:
        raise AssertionError("synthetic native peer frame is outside the wire bounds")
    connection.sendall(struct.pack("<I", len(body)) + body)


def receive_exact(connection, byte_count, deadline):
    data = bytearray()
    while len(data) < byte_count:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("synthetic browser bridge frame timed out")
        readable, _, _ = select.select([connection], [], [], remaining)
        if not readable:
            raise TimeoutError("synthetic browser bridge frame timed out")
        chunk = connection.recv(byte_count - len(data))
        if not chunk:
            raise ConnectionError("MacControl closed the synthetic browser peer")
        data.extend(chunk)
    return bytes(data)


def receive_frame(connection, timeout=2.0):
    deadline = time.monotonic() + timeout
    length = struct.unpack("<I", receive_exact(connection, 4, deadline))[0]
    if length <= 0 or length > MAX_FRAME_BYTES:
        raise AssertionError("MacControl sent a frame outside the documented bounds")
    return json.loads(receive_exact(connection, length, deadline))


class MCPClient:
    def __init__(self, process):
        self.next_id = 0
        self.process = process

    def notify(self, method, params=None):
        message = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()

    def request(self, method, params):
        self.next_id += 1
        request_id = self.next_id
        self.process.stdin.write(json.dumps({
            "jsonrpc": "2.0", "id": request_id, "method": method, "params": params,
        }) + "\n")
        self.process.stdin.flush()
        while True:
            line = self.process.stdout.readline()
            if not line:
                stderr = self.process.stderr.read()
                raise AssertionError(f"the local MCP server exited before replying: {stderr[-2000:]}")
            response = json.loads(line)
            if response.get("id") == request_id:
                return response

    def start_diagnostics(self, arguments):
        result = []
        error = []

        def run():
            try:
                result.append(self.request("tools/call", {
                    "name": "mac_diagnostics", "arguments": arguments,
                }))
            except Exception as exception:  # surfaced on the controlling test thread
                error.append(exception)

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return thread, result, error

    @staticmethod
    def join_call(call, timeout=4.0):
        thread, result, error = call
        thread.join(timeout)
        if thread.is_alive():
            raise AssertionError("mac_diagnostics exceeded its bounded probe deadline")
        if error:
            raise error[0]
        if not result or "result" not in result[0]:
            raise AssertionError(f"mac_diagnostics returned no tool result: {result!r}")
        tool_result = result[0]["result"]
        if tool_result.get("isError", False):
            maybe_raise_operation_prompt_unavailable(tool_result)
            raise AssertionError(f"mac_diagnostics returned a tool error: {tool_result!r}")
        structured = tool_result.get("structuredContent")
        if structured is not None:
            return structured
        return json.loads(tool_result["content"][0]["text"])

    def close(self):
        if self.process is None:
            return
        self.process.stdin.close()
        try:
            self.process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            self.process.terminate()
            try:
                self.process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=2)
        self.process.stdout.close()
        self.process.stderr.close()


def connect_peer(socket_path, browser):
    peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    deadline = time.monotonic() + 3
    while True:
        try:
            peer.connect(socket_path)
            break
        except OSError:
            if time.monotonic() >= deadline:
                peer.close()
                raise
            time.sleep(0.01)
    send_frame(peer, {"type": "hello", "browser": browser})
    ready = receive_frame(peer)
    if ready != {"type": "ready", "browser": browser}:
        peer.close()
        raise AssertionError(f"unexpected native bridge handshake: {ready!r}")
    return peer


def wait_for_probe(peers, timeout=3.0):
    sockets = list(peers.values())
    readable, _, _ = select.select(sockets, [], [], timeout)
    if not readable:
        raise AssertionError("no diagnostic ping arrived at a connected synthetic peer")
    ready = readable[0]
    browser = next(name for name, peer in peers.items() if peer is ready)
    request = receive_frame(ready)
    if set(request) != {"command", "request_id"} or request.get("command") != "diagnostics_ping":
        raise AssertionError(f"unexpected browser probe request: {request!r}")
    try:
        uuid.UUID(request["request_id"])
    except (ValueError, TypeError, AttributeError) as error:
        raise AssertionError("diagnostic ping did not use a request UUID") from error
    return browser, request["request_id"]


def acknowledge(peer, browser, request_id, *, matching=True, response_type="diagnostics_pong",
                response_browser=None, extra_fields=None):
    response_id = request_id if matching else str(uuid.uuid4())
    response = {"request_id": response_id, "type": response_type,
                "browser": browser if response_browser is None else response_browser}
    if extra_fields:
        response.update(extra_fields)
    send_frame(peer, response)


def diagnostics_probe_round(client, peers, chrome_acknowledgement=None):
    call = client.start_diagnostics({"probe_browser_extensions": True})
    acknowledged = {"chrome": False, "firefox": False}
    while not all(acknowledged.values()):
        browser, request_id = wait_for_probe(peers)
        if acknowledged[browser]:
            raise AssertionError(f"duplicate {browser} ping in one diagnostics call")
        if browser == "chrome" and chrome_acknowledgement is not None:
            chrome_acknowledgement(peers[browser], request_id)
        else:
            acknowledge(peers[browser], browser, request_id)
        acknowledged[browser] = True
    return client.join_call(call)


def assert_browsers_responding(report, context):
    for browser in ("chrome", "firefox"):
        bridge = report["browser_bridges"][browser]
        if bridge["extension_connection_status"] != "responding" or bridge["error_code"] != "none":
            raise AssertionError(f"{context}: valid {browser} acknowledgement was not accepted: {bridge!r}")


def diagnostics_report(client, arguments):
    response = client.request("tools/call", {"name": "mac_diagnostics", "arguments": arguments})["result"]
    if response.get("isError", False):
        maybe_raise_operation_prompt_unavailable(response)
        raise AssertionError(f"unexpected mac_diagnostics tool error: {response!r}")
    if "structuredContent" in response:
        return response["structuredContent"]
    return json.loads(response["content"][0]["text"])


def maybe_raise_operation_prompt_unavailable(tool_result):
    contents = tool_result.get("content", [])
    for item in contents:
        if item.get("type") != "text":
            continue
        try:
            payload = json.loads(item["text"])
        except (KeyError, TypeError, json.JSONDecodeError):
            continue
        error = payload.get("error", {})
        if error.get("code") == "SETUP_PROBLEM" and error.get("message") == OPERATION_PROMPT_UNAVAILABLE:
            raise OperationPromptUnavailable(OPERATION_PROMPT_UNAVAILABLE)


def check_second_profile_is_refused(client, peers, socket_path):
    second = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        second.settimeout(10)
        second.connect(socket_path)
        send_frame(second, {"type": "hello", "browser": "chrome"})
        answer = receive_frame(second, timeout=8.0)  # the server first gives the old connection time to close
        if answer != {"type": "refused", "browser": "chrome"}:
            raise AssertionError(f"a second Chrome profile was not refused: {answer!r}")
    finally:
        second.close()
    assert_browsers_responding(diagnostics_probe_round(client, peers), "after refusing a second profile")
    peers["chrome"].close()
    peers["chrome"] = connect_peer(socket_path, "chrome")
    assert_browsers_responding(diagnostics_probe_round(client, peers), "after the extension restarted")
    print("ok   a second profile is refused, and a restarted extension reconnects")


def check_takeover(owner, peers, server, environment, socket_path):
    successor = MCPClient(subprocess.Popen(
        [server], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, bufsize=1, env=environment,
    ))
    try:
        successor.request("initialize", {
            "protocolVersion": "2025-11-25", "capabilities": {},
            "clientInfo": {"name": "browser-takeover-fixture", "version": "1"},
        })
        successor.notify("notifications/initialized")
        assert_browsers_responding(diagnostics_probe_round(successor, peers), "through the first server")
        owner.close()
        for peer in peers.values():
            peer.close()
        call = successor.start_diagnostics({"probe_browser_extensions": True})
        for browser in peers:
            peers[browser] = connect_peer(socket_path, browser)
        for _ in peers:
            browser, request_id = wait_for_probe(peers)
            acknowledge(peers[browser], browser, request_id)
        assert_browsers_responding(successor.join_call(call), "after the first server quit")
        print("ok   another server takes the browser bridge over when its owner quits")
    finally:
        successor.close()


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: test_browser_diagnostics_bridge_integration.py /path/to/mac-control-mcp")
    server = os.path.abspath(sys.argv[1])
    if not os.path.isfile(server):
        raise SystemExit(f"MCP server executable not found: {server}")

    with tempfile.TemporaryDirectory(prefix="mcdiag-") as temporary_directory:
        os.chmod(temporary_directory, 0o700)
        socket_path = os.path.join(temporary_directory, "b")
        environment = os.environ.copy()
        environment["MACCONTROL_BROWSER_BRIDGE_SOCKET_PATH"] = socket_path
        process_client = MCPClient(subprocess.Popen(
            [server], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1, env=environment,
        ))
        peers = {}
        try:
            initialized = process_client.request("initialize", {
                "protocolVersion": "2025-11-25", "capabilities": {},
                "clientInfo": {"name": "browser-diagnostics-fixture", "version": "1"},
            })
            if "result" not in initialized:
                raise AssertionError("the local MCP server did not initialize")
            process_client.notify("notifications/initialized")

            curtain_result = process_client.request("tools/call", {
                "name": "mac_curtain_status", "arguments": {},
            })["result"]
            if not curtain_result.get("isError", False):
                curtain = json.loads(curtain_result["content"][0]["text"])
                if (curtain.get("state") == "fault" and
                        curtain.get("native_screen_locked") is True and
                        type(curtain.get("display_count")) is int and curtain["display_count"] == 0):
                    print("SKIP locked desktop has no available display (mac_curtain_status)")
                    return 0

            tools = process_client.request("tools/list", {})["result"]["tools"]
            diagnostic_tool = next(tool for tool in tools if tool["name"] == "mac_diagnostics")
            input_schema = diagnostic_tool["inputSchema"]
            if set(input_schema["properties"]) != {"probe_browser_extensions"} or input_schema.get("additionalProperties") is not False:
                raise AssertionError(f"the diagnostics opt-in schema is not strict: {input_schema!r}")
            bridge_schemas = diagnostic_tool["outputSchema"]["properties"]["browser_bridges"]["properties"]
            if bridge_schemas["safari"]["properties"]["extension_connection_status"]["enum"] != ["unknown"]:
                raise AssertionError("Safari liveness schema changed")

            peers["chrome"] = connect_peer(socket_path, "chrome")
            peers["firefox"] = connect_peer(socket_path, "firefox")

            try:
                default_report = diagnostics_report(process_client, {})
            except OperationPromptUnavailable:
                print("SKIP mac_diagnostics operation prompt is unavailable in this desktop session")
                return 0
            time.sleep(0.05)
            for browser in peers:
                readable, _, _ = select.select([peers[browser]], [], [], 0)
                if readable:
                    raise AssertionError(f"default diagnostics sent an unexpected {browser} browser request")
                bridge = default_report["browser_bridges"][browser]
                if bridge["extension_connection_status"] != "unknown" or bridge["error_code"] != "extension_connection_not_probed":
                    raise AssertionError(f"default diagnostics changed {browser} liveness: {bridge!r}")
            print("ok   default mac_diagnostics leaves connected Chrome and Firefox untouched")

            report = diagnostics_probe_round(process_client, peers)
            assert_browsers_responding(report, "initial opt-in probe")
            if report["browser_bridges"]["safari"]["extension_connection_status"] != "unknown":
                raise AssertionError("Safari was probed or reported as live")
            if report["client_approval"]["status"] != "unknown" or report["app_verifications"]["status"] != "unknown":
                raise AssertionError("browser diagnostics changed unrelated verification evidence")
            serialized_report = json.dumps(report, sort_keys=True)
            if "diagnostics_ping" in serialized_report or "diagnostics_pong" in serialized_report or "request_id" in serialized_report:
                raise AssertionError("diagnostics leaked Native Messaging ping details")
            print("ok   opt-in Chrome and Firefox probes expose only fixed liveness evidence")

            mismatch_call = process_client.start_diagnostics({"probe_browser_extensions": True})
            mismatch_ack = {"chrome": False, "firefox": False}
            while not all(mismatch_ack.values()):
                browser, request_id = wait_for_probe(peers)
                acknowledge(peers[browser], browser, request_id, matching=(browser != "chrome"))
                mismatch_ack[browser] = True
            mismatch_report = process_client.join_call(mismatch_call)
            if mismatch_report["browser_bridges"]["chrome"]["extension_connection_status"] != "unknown" or \
                    mismatch_report["browser_bridges"]["chrome"]["error_code"] != "invalid_probe_response":
                raise AssertionError("mismatched Chrome response did not fail closed")
            if mismatch_report["browser_bridges"]["firefox"]["extension_connection_status"] != "responding":
                raise AssertionError("valid Firefox response was lost after the mismatched Chrome response")
            print("ok   mismatched response fails closed without contaminating Firefox dispatch")

            malformed_chrome_replies = [
                ("wrong acknowledgement type", lambda peer, request_id: acknowledge(
                    peer, "chrome", request_id, response_type="diagnostics_ack")),
                ("wrong browser name", lambda peer, request_id: acknowledge(
                    peer, "chrome", request_id, response_browser="firefox")),
                ("extra acknowledgement key", lambda peer, request_id: acknowledge(
                    peer, "chrome", request_id, extra_fields={"extra": True})),
            ]
            for case_name, chrome_reply in malformed_chrome_replies:
                malformed_report = diagnostics_probe_round(process_client, peers, chrome_reply)
                chrome = malformed_report["browser_bridges"]["chrome"]
                if chrome["extension_connection_status"] != "unknown" or \
                        chrome["error_code"] != "invalid_probe_response":
                    raise AssertionError(f"Chrome {case_name} did not fail closed: {chrome!r}")
                firefox = malformed_report["browser_bridges"]["firefox"]
                if firefox["extension_connection_status"] != "responding" or firefox["error_code"] != "none":
                    raise AssertionError(f"Firefox valid acknowledgement failed during Chrome {case_name}: {firefox!r}")

                subsequent_report = diagnostics_probe_round(process_client, peers)
                assert_browsers_responding(subsequent_report, f"valid probe after Chrome {case_name}")
                print(f"ok   Chrome {case_name} fails closed; Firefox and a subsequent valid probe still work")

            timeout_call = process_client.start_diagnostics({"probe_browser_extensions": True})
            timed_out_chrome_id = None
            firefox_acknowledged = False
            while not firefox_acknowledged:
                browser, request_id = wait_for_probe(peers, timeout=3.0)
                if browser == "chrome":
                    timed_out_chrome_id = request_id
                    continue
                acknowledge(peers[browser], browser, request_id)
                firefox_acknowledged = True
            timeout_report = process_client.join_call(timeout_call)
            if not timed_out_chrome_id:
                raise AssertionError("the synthetic Chrome peer did not receive its bounded probe")
            if timeout_report["browser_bridges"]["chrome"]["extension_connection_status"] != "unknown" or \
                    timeout_report["browser_bridges"]["chrome"]["error_code"] != "probe_timed_out":
                raise AssertionError("Chrome timeout did not remain unknown")
            if timeout_report["browser_bridges"]["firefox"]["extension_connection_status"] != "responding":
                raise AssertionError("Firefox probe did not complete after Chrome timed out")
            readable, _, _ = select.select([peers["chrome"]], [], [], 0)
            if readable and peers["chrome"].recv(1, socket.MSG_PEEK) == b"":
                raise AssertionError("bounded probe timeout disconnected the Chrome peer")
            acknowledge(peers["chrome"], "chrome", timed_out_chrome_id)
            print("ok   Chrome timeout is bounded and the peer stays open for its late reply")

            recovered = None
            for _ in range(5):
                recovery_call = process_client.start_diagnostics({"probe_browser_extensions": True})
                received = {"chrome": False, "firefox": False}
                while True:
                    ready, _, _ = select.select(list(peers.values()), [], [], 0.1)
                    if not ready:
                        thread, result, error = recovery_call
                        if not thread.is_alive():
                            recovered = process_client.join_call(recovery_call)
                            break
                        continue
                    peer = ready[0]
                    browser = next(name for name, candidate in peers.items() if candidate is peer)
                    request = receive_frame(peer)
                    if set(request) != {"command", "request_id"} or request["command"] != "diagnostics_ping":
                        raise AssertionError(f"unexpected recovery request: {request!r}")
                    acknowledge(peer, browser, request["request_id"])
                    received[browser] = True
                if recovered and all(recovered["browser_bridges"][browser]["extension_connection_status"] == "responding"
                                     for browser in ("chrome", "firefox")):
                    break
                time.sleep(0.05)
            if not recovered or not all(recovered["browser_bridges"][browser]["extension_connection_status"] == "responding"
                                        for browser in ("chrome", "firefox")):
                raise AssertionError("late Chrome reply did not restore successful subsequent probes")
            print("ok   late reply is consumed before the next successful Chrome/Firefox probes")

            check_second_profile_is_refused(process_client, peers, socket_path)
            check_takeover(process_client, peers, server, environment, socket_path)
        finally:
            for peer in peers.values():
                peer.close()
            process_client.close()


if __name__ == "__main__":
    main()
