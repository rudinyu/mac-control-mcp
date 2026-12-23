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
        {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {
            "name": "mac_dialog_inspect",
            "arguments": {"app": "TextEdit"},
        }},
        {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {
            "name": "mac_dialog_inspect",
            "arguments": {"app": "TextEdit", "owner_window_ref": "not-a-ref"},
        }},
        {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {
            "name": "mac_dialog_inspect",
            "arguments": {"app": "TextEdit", "owner_window_ref": "zzzzzz.1", "include_filenames": 1},
        }},
        {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {
            "name": "mac_dialog_inspect",
            "arguments": {"app": "TextEdit", "owner_window_ref": "zzzzzz.1", "include_filenames": "true"},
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
    if [item.get("id") for item in responses] != [1, 2, 3, 4, 5, 6, 7]:
        raise AssertionError("MCP server did not return the seven expected stdio responses")
    tools = responses[1].get("result", {}).get("tools", [])
    tool = next((item for item in tools if item.get("name") == "mac_dialog_inspect"), None)
    if tool is None:
        raise AssertionError("mac_dialog_inspect is missing from tools/list")
    input_schema = tool["inputSchema"]
    output_schema = tool["outputSchema"]
    if input_schema.get("required") != ["app", "owner_window_ref"]:
        raise AssertionError("mac_dialog_inspect must require app and owner_window_ref")
    if set(input_schema.get("properties", {})) != {"app", "owner_window_ref", "include_filenames"} or input_schema.get("additionalProperties") is not False:
        raise AssertionError("mac_dialog_inspect input schema is not exact")
    if any(input_schema["properties"][key].get("type") != "string" for key in ("app", "owner_window_ref")):
        raise AssertionError("mac_dialog_inspect app and owner ref must be strings")
    if input_schema["properties"]["include_filenames"].get("type") != "boolean":
        raise AssertionError("filename opt-in must be a boolean")
    if output_schema.get("required") != ["status", "surface_kind", "panel_kind", "owner_match", "selected_filenames_status", "selected_filenames", "save_target_filename_status", "save_target_filename"]:
        raise AssertionError("mac_dialog_inspect output schema must require the fixed summary fields")
    if set(output_schema.get("properties", {})) != {"status", "surface_kind", "panel_kind", "owner_match", "fallback", "guidance", "selected_filenames_status", "selected_filenames", "save_target_filename_status", "save_target_filename"} or output_schema.get("additionalProperties") is not False:
        raise AssertionError("mac_dialog_inspect output schema is not bounded")
    if output_schema["properties"]["status"].get("enum") != ["found", "none", "unknown", "unavailable"]:
        raise AssertionError("mac_dialog_inspect status enum changed")
    if output_schema["properties"]["surface_kind"].get("enum") != ["sheet", "dialog", "none", "unknown"]:
        raise AssertionError("mac_dialog_inspect surface kind enum changed")
    if output_schema["properties"]["panel_kind"].get("enum") != ["open_panel", "save_panel", "generic", "none", "unknown"]:
        raise AssertionError("mac_dialog_inspect panel kind enum changed")
    if output_schema["properties"]["selected_filenames_status"].get("enum") != ["not_requested", "found", "none", "unknown", "unavailable", "not_applicable"]:
        raise AssertionError("selected filename status enum changed")
    if output_schema["properties"]["selected_filenames"].get("maxItems") != 16:
        raise AssertionError("selected filename output limit changed")
    if output_schema["properties"]["save_target_filename_status"].get("enum") != ["not_requested", "unsupported", "unavailable", "not_applicable"]:
        raise AssertionError("save target filename status enum changed")
    panel_description = output_schema["properties"]["panel_kind"].get("description", "")
    if "Raw identifiers are never returned" not in panel_description or "Apple does not guarantee these values" not in panel_description:
        raise AssertionError("mac_dialog_inspect panel kind must keep its bounded identifier contract")
    if output_schema["properties"]["owner_match"].get("type") != ["boolean", "null"]:
        raise AssertionError("mac_dialog_inspect owner_match must be tri-state")
    if "fallback" in output_schema["required"] or "guidance" in output_schema["required"]:
        raise AssertionError("visual fallback fields must be omitted unless a direct owner-bound sheet or same-process dialog is found")
    if output_schema["properties"]["fallback"].get("enum") != ["computer_use_visual"]:
        raise AssertionError("mac_dialog_inspect fallback must use the fixed visual fallback kind")
    if output_schema["properties"]["guidance"].get("type") != "string":
        raise AssertionError("mac_dialog_inspect visual guidance must be a fixed string")
    guidance = output_schema["properties"]["guidance"].get("enum")
    expected_guidance = (
        "For a found owner-bound direct sheet or same-process AXDialog only, call mac_computer_use "
        "with the same app, action=screenshot, background:true. Inspect the returned image only "
        "for visual positioning; if the panel or target control is not visible, stop without sending input. "
        "Then use its fresh screenshot_id for one background visual action "
        "with the same app and background:true, using coordinates from that image when needed. "
        "Inspect every returned image before the next action and use only its fresh screenshot_id; "
        "never reuse an AX ref or screenshot ID. Do not read panel contents or perform file "
        "operations. panel_kind comes from AXIdentifier and does not establish native panel behavior, "
        "selected item, or action effect."
    )
    if guidance != [expected_guidance]:
        raise AssertionError("mac_dialog_inspect visual guidance changed or is not bounded to its fixed text")
    if tool.get("annotations", {}).get("readOnlyHint") is not True:
        raise AssertionError("mac_dialog_inspect must be marked read-only")
    description = tool.get("description", "").lower()
    if len(description) > 800:
        raise AssertionError("mac_dialog_inspect description exceeds the 800-character tool limit")
    for contract in ("direct axchildren", "cross-process sheets require", "axparent cfequal to the exact owner",
                     "stable process-start identity", "exact include_filenames:true reads only the selected files of one stable open_panel",
                     "save target unsupported", "no other text is read", "same-process axwindow/axdialog",
                     "exact axidentifier open-panel/save-panel values classify", "ambiguity=unknown",
                     "file operations", "accessibility required", "activation, ax action"):
        if contract not in description:
            raise AssertionError(f"mac_dialog_inspect description is missing contract: {contract}")
    computer_tool = next((item for item in tools if item.get("name") == "mac_computer_use"), None)
    if computer_tool is None:
        raise AssertionError("mac_computer_use is missing from tools/list")
    computer_schema = computer_tool["inputSchema"]["properties"]
    if not {"app", "action", "background", "screenshot_id"}.issubset(computer_schema):
        raise AssertionError("mac_computer_use is missing fields required by the dialog visual handoff")
    if not {"screenshot", "click", "key"}.issubset(set(computer_schema["action"].get("enum", []))):
        raise AssertionError("mac_computer_use does not expose the screenshot and visual input actions")
    background_description = computer_schema["background"].get("description", "").lower()
    if "must match the screenshot's mode" not in background_description or "set false explicitly on the screenshot call" not in background_description:
        raise AssertionError("mac_computer_use background mode must remain explicit and bound to the screenshot")
    screenshot_id_description = computer_schema["screenshot_id"].get("description", "").lower()
    if "required for every action except screenshot" not in screenshot_id_description:
        raise AssertionError("mac_computer_use screenshot_id must bind every visual input action")
    rejected_unknown = responses[2].get("result", {})
    if rejected_unknown.get("isError") is not True:
        raise AssertionError("an unsupported title argument must be rejected")
    unknown_message = rejected_unknown.get("content", [{}])[0].get("text", "")
    if "does not take title" not in unknown_message or "app, include_filenames, owner_window_ref" not in unknown_message:
        raise AssertionError("the unsupported argument must be rejected before the operation prompt with accepted keys named")
    rejected_missing = responses[3].get("result", {})
    if rejected_missing.get("isError") is not True:
        raise AssertionError("a missing owner_window_ref must be rejected")
    missing_message = rejected_missing.get("content", [{}])[0].get("text", "")
    if "owner_window_ref must be" not in missing_message:
        raise AssertionError("the missing owner ref must be rejected before the operation prompt")
    rejected_malformed_ref = responses[4].get("result", {})
    if rejected_malformed_ref.get("isError") is not True:
        raise AssertionError("a malformed owner_window_ref must be rejected")
    malformed_ref_message = rejected_malformed_ref.get("content", [{}])[0].get("text", "")
    if "not-a-ref is not a ref" not in malformed_ref_message:
        raise AssertionError("a malformed owner ref must be rejected before the operation prompt")
    for rejected_boolean, value_kind in ((responses[5].get("result", {}), "numeric"),
                                         (responses[6].get("result", {}), "string")):
        boolean_error_text = rejected_boolean.get("content", [{}])[0].get("text", "{}")
        expected_message = (
            "include_filenames must be an exact boolean; pass true only to inspect selected AX filenames."
        )
        boolean_error = json.loads(boolean_error_text).get("error", {})
        if rejected_boolean.get("isError") is not True or boolean_error.get("message") != expected_message:
            raise AssertionError(f"{value_kind} values must be rejected before the operation prompt")
    print("Dialog inspection MCP stdio smoke passed")


if __name__ == "__main__":
    main()
