import json
import os
import subprocess
import sys


def main():
    server = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", ".build", "mac-control-mcp"
    )
    requests = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
            "name": "mac_dock_app_item", "arguments": {"app": "TextEdit", "title": "sentinel"},
        }},
        {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {
            "name": "mac_dock_app_item", "arguments": {},
        }},
    ]
    completed = subprocess.run(
        [server], input="".join(json.dumps(request) + "\n" for request in requests),
        capture_output=True, text=True, timeout=15, check=False,
    )
    if completed.returncode != 0:
        raise AssertionError(f"MCP server exited with status {completed.returncode}")
    responses = [json.loads(line) for line in completed.stdout.splitlines()]
    if [item.get("id") for item in responses] != [1, 2, 3, 4]:
        raise AssertionError("MCP server did not return the four expected stdio responses")

    tools = responses[1].get("result", {}).get("tools", [])
    tool = next((item for item in tools if item.get("name") == "mac_dock_app_item"), None)
    if tool is None:
        raise AssertionError("mac_dock_app_item is missing from tools/list")
    input_schema = tool.get("inputSchema", {})
    output_schema = tool.get("outputSchema", {})
    if input_schema.get("required") != ["app"] or set(input_schema.get("properties", {})) != {"app"}:
        raise AssertionError("mac_dock_app_item must require only the explicit app target")
    if input_schema["properties"]["app"].get("maxLength") != 200 or \
            input_schema.get("additionalProperties") is not False:
        raise AssertionError("mac_dock_app_item input must be bounded and reject extra fields")
    if output_schema.get("required") != ["status", "app", "bundle_id", "pid", "complete", "item", "message"]:
        raise AssertionError("mac_dock_app_item output fields changed")
    if output_schema.get("additionalProperties") is not False or \
            output_schema["properties"]["status"].get("enum") != ["found", "none", "unknown", "unavailable"]:
        raise AssertionError("mac_dock_app_item output must remain strict and fail closed")
    if output_schema["properties"]["item"].get("type") != ["object", "null"]:
        raise AssertionError("the single target item must be optional on non-found outcomes")
    item = output_schema["properties"]["item"]
    if set(item.get("properties", {})) != {"index", "label", "label_truncated"} or \
            item["properties"]["index"].get("maximum") != 256 or \
            item["properties"]["label"].get("maxLength") != 120:
        raise AssertionError("Dock result item fields or bounds changed")
    if not tool.get("annotations", {}).get("readOnlyHint"):
        raise AssertionError("mac_dock_app_item must be marked read-only")
    description = tool.get("description", "")
    for phrase in ("unique running-title correlation", "AXApplicationDockItem", "AXIsApplicationRunning",
                   "does not read AXURL or AXValue", "activate apps"):
        if phrase not in description:
            raise AssertionError(f"Dock tool description is missing its safety contract: {phrase}")
    for forbidden in ("path", "AXURL", "AXValue", "screenshot", "actions", "icon"):
        if forbidden in output_schema["properties"]:
            raise AssertionError(f"Dock output schema exposes a forbidden property: {forbidden}")

    extra_parameter = responses[2].get("result", {}).get("content", [{}])[0].get("text", "")
    missing_app = responses[3].get("result", {}).get("content", [{}])[0].get("text", "")
    if "does not take title" not in extra_parameter or "It accepts: app" not in extra_parameter:
        raise AssertionError("unknown arguments were not rejected before Dock discovery")
    if "app is required" not in missing_app:
        raise AssertionError("a missing app target reached Dock discovery")
    print("Dock app item stdio smoke: PASS")


if __name__ == "__main__":
    main()
