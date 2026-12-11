# Mac desktop control in this project

For Mac desktop tasks, use the project `mac_control` MCP server. Start with `mac_status`. Use `mac_find` or `mac_ui_tree` to locate the control. For background work, pass its `ref`, its `app`, and `background: true` to `mac_ax_action`.

When a Chromium or Electron window exposes only its outer controls, call `mac_prepare_web_accessibility` for that `app` and inspect the returned tree.

If AX exposes no usable control, start `mac_computer_use` with the same `app` and `action: "screenshot"`. Inspect the image, then pass its `screenshot_id` and the visible control’s `x` and `y` with `action: "click"`. Each input returns the next image and ID. Confirm the chosen field there before typing. Inspect the effect of an uncertain action before repeating it. The default is background operation. Use `background: false` only when the task permits bringing the target forward and using the visible desktop.

Check the expected result with `mac_wait`, an AX read, or a fresh screenshot. For a message, verify the conversation header before sending and look for the outgoing message afterwards. A posted Enter event alone cannot confirm delivery. Follow the tool error's `retry` field before repeating an action. Use `mac_record_start`, `mac_record_status`, and `mac_record_stop` for video recording.

For a background editor that needs an active window, use `method: "sky_click"` on the visible control, inspect a fresh window screenshot, then use `key_method: "sky_key"` with its ID. Confirm the effect in the same window.

If macOS reports missing permission, ask the user to grant it in System Settings. Do not attempt to bypass macOS permissions. Ask the user before destructive or irreversible actions.

For running commands, installing packages, and working with files, use the `mac_exec` MCP server. Run commands with `sandbox_exec`, which runs them in an isolated Linux container, and keep files in the workspace (`/workspace`). Use `host_exec`, when it is available, only when the task cannot be done in the sandbox, for example to run a macOS program, and explain why in `reason`.
