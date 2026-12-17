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
            "name": "mac_menu_bar_extras", "arguments": {"app": "TextEdit", "title": "sentinel"},
        }},
        {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {
            "name": "mac_menu_bar_extras", "arguments": {},
        }},
    ]
    completed = subprocess.run(
        [server],
        input="".join(json.dumps(request) + "\n" for request in requests),
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    if completed.returncode != 0:
        raise AssertionError(f"MCP server exited with status {completed.returncode}")
    responses = [json.loads(line) for line in completed.stdout.splitlines()]
    if [item.get("id") for item in responses] != [1, 2, 3, 4]:
        raise AssertionError("MCP server did not return the four expected stdio responses")

    tools = responses[1].get("result", {}).get("tools", [])
    tool = next((item for item in tools if item.get("name") == "mac_menu_bar_extras"), None)
    if tool is None:
        raise AssertionError("mac_menu_bar_extras is missing from tools/list")
    input_schema = tool.get("inputSchema", {})
    output_schema = tool.get("outputSchema", {})
    if input_schema.get("required") != ["app"] or set(input_schema.get("properties", {})) != {"app"}:
        raise AssertionError("mac_menu_bar_extras must require only the explicit app target")
    if input_schema.get("additionalProperties") is not False:
        raise AssertionError("mac_menu_bar_extras must reject unknown input fields")
    if output_schema.get("required") != ["status", "app", "bundle_id", "pid", "complete", "items", "message"]:
        raise AssertionError("mac_menu_bar_extras output fields changed")
    if output_schema.get("additionalProperties") is not False:
        raise AssertionError("mac_menu_bar_extras output must remain bounded")
    if output_schema["properties"]["status"].get("enum") != ["found", "none", "unknown", "unavailable"]:
        raise AssertionError("mac_menu_bar_extras status enum changed")
    if output_schema["properties"]["app"].get("type") != ["string", "null"] or \
            output_schema["properties"]["bundle_id"].get("type") != ["string", "null"] or \
            output_schema["properties"]["pid"].get("type") != ["integer", "null"]:
        raise AssertionError("unresolved process identity fields must be nullable")
    items = output_schema["properties"]["items"]
    if items.get("maxItems") != 32:
        raise AssertionError("mac_menu_bar_extras item count limit changed")
    item_schema = items.get("items", {})
    if set(item_schema.get("properties", {})) != {"index", "label", "label_truncated"}:
        raise AssertionError("mac_menu_bar_extras item fields are not privacy bounded")
    if item_schema["properties"]["label"].get("maxLength") != 120:
        raise AssertionError("mac_menu_bar_extras label length limit changed")
    if not tool.get("annotations", {}).get("readOnlyHint"):
        raise AssertionError("mac_menu_bar_extras must be marked read-only")

    extra_parameter = responses[2].get("result", {}).get("content", [{}])[0].get("text", "")
    missing_app = responses[3].get("result", {}).get("content", [{}])[0].get("text", "")
    if "does not take title" not in extra_parameter or "It accepts: app" not in extra_parameter:
        raise AssertionError("unknown arguments were not rejected before AX discovery")
    if "app is required" not in missing_app:
        raise AssertionError("a missing app target reached discovery")
    print("menu bar extras stdio smoke: PASS")


if __name__ == "__main__":
    main()
