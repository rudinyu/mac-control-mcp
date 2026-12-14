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
            "name": "mac_dialog_inspect",
            "arguments": {"app": "TextEdit", "owner_window_ref": "zzzzzz.1", "title": "sentinel"},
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
    if [item.get("id") for item in responses] != [1, 2, 3]:
        raise AssertionError("MCP server did not return the three expected stdio responses")
    tools = responses[1].get("result", {}).get("tools", [])
    tool = next((item for item in tools if item.get("name") == "mac_dialog_inspect"), None)
    if tool is None:
        raise AssertionError("mac_dialog_inspect is missing from tools/list")
    input_schema = tool["inputSchema"]
    output_schema = tool["outputSchema"]
    if input_schema.get("required") != ["app", "owner_window_ref"]:
        raise AssertionError("mac_dialog_inspect must require app and owner_window_ref")
    if set(input_schema.get("properties", {})) != {"app", "owner_window_ref"} or input_schema.get("additionalProperties") is not False:
        raise AssertionError("mac_dialog_inspect input schema is not exact")
    if any(input_schema["properties"][key].get("type") != "string" for key in ("app", "owner_window_ref")):
        raise AssertionError("mac_dialog_inspect app and owner ref must be strings")
    if output_schema.get("required") != ["status", "surface_kind", "owner_match"]:
        raise AssertionError("mac_dialog_inspect output schema must require the fixed summary fields")
    if set(output_schema.get("properties", {})) != {"status", "surface_kind", "owner_match"} or output_schema.get("additionalProperties") is not False:
        raise AssertionError("mac_dialog_inspect output schema is not bounded")
    if output_schema["properties"]["status"].get("enum") != ["found", "none", "unknown", "unavailable"]:
        raise AssertionError("mac_dialog_inspect status enum changed")
    if output_schema["properties"]["surface_kind"].get("enum") != ["sheet", "none", "unknown"]:
        raise AssertionError("mac_dialog_inspect surface kind enum changed")
    if output_schema["properties"]["owner_match"].get("type") != ["boolean", "null"]:
        raise AssertionError("mac_dialog_inspect owner_match must be tri-state")
    if tool.get("annotations", {}).get("readOnlyHint") is not True:
        raise AssertionError("mac_dialog_inspect must be marked read-only")
    description = tool.get("description", "").lower()
    for contract in ("direct axchildren", "cross-process axsheet child", "axparent is cfequal",
                     "process-start identity", "does not read titles", "unprovable panels are unknown"):
        if contract not in description:
            raise AssertionError(f"mac_dialog_inspect description is missing contract: {contract}")
    rejected = responses[2].get("result", {})
    if rejected.get("isError") is not True:
        raise AssertionError("an unsupported title argument must be rejected")
    message = rejected.get("content", [{}])[0].get("text", "")
    if "does not take title" not in message or "app, owner_window_ref" not in message:
        raise AssertionError("the unsupported argument must be rejected before dispatch with accepted keys named")
    print("Dialog inspection MCP stdio smoke passed")


if __name__ == "__main__":
    main()
