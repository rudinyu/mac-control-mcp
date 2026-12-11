# Mac desktop control in this project

For Mac desktop tasks, use the project `mac-control` MCP server. Start with `mac_status`. Use `mac_find` or `mac_ui_tree` to locate the control. For background work, pass its `ref`, its `app`, and `background: true` to `mac_ax_action`.

When a Chromium or Electron window exposes only its outer controls, call `mac_prepare_web_accessibility` for that `app` and inspect the returned tree.

If AX cannot find the control or reports that the action was never sent, capture the named window with `mac_screenshot` or `mac_screenshot_markup` and `background: true`. Inspect the returned image and use the visible control’s center for `x` and `y`. Pass its `screenshot_id`, the same `app`, `background: true`, and `method: "mouse"` to `mac_mouse` for a real click. Capture the window again to verify the result. For a custom editor, visually confirm that the intended input is selected, then pass the new image’s `screenshot_id` to `mac_type_text` or `mac_key`. If an earlier action might have taken effect, inspect the result before repeating it.

Check the expected result with `mac_wait`, an AX read, or a fresh screenshot. For a message, verify the conversation header before sending and look for the outgoing message afterwards. A posted Enter event alone cannot confirm delivery. Follow the tool error's `retry` field before repeating an action. Use `mac_record_start`, `mac_record_status`, and `mac_record_stop` for video recording.

For a background editor that needs an active window, use `method: "sky_click"` on the visible control, inspect a fresh window screenshot, then use `key_method: "sky_key"` with its ID. Confirm the effect in the same window.

If macOS reports missing permission, ask the user to grant it in System Settings. Do not attempt to bypass macOS permissions. Ask the user before destructive or irreversible actions.

For running commands, installing packages, and working with files, use the `mac-exec` MCP server. Run commands with `sandbox_exec`, which runs them in an isolated Linux container, and keep files in the workspace (`/workspace`). Use `host_exec`, when it is available, only when the task cannot be done in the sandbox, for example to run a macOS program, and explain why in `reason`.
