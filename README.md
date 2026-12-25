# mac-control-mcp

English | [繁體中文](README.zh-TW.md)

**Easiest way:** [download MacControl.app](https://github.com/rudinyu/mac-control-mcp/releases/latest), which installs and connects everything for you. See [docs/APP.md](docs/APP.md).

**Guides:** [MacControl.app](docs/APP.md) · [Installation from source](docs/INSTALL.md) · [Usage and tool reference](docs/USAGE.md) · [Browser DOM control](docs/BROWSER_CONTROL.md) · [mac-exec: sandboxed commands and files](docs/EXEC.md)

[Background computer use feature plan (Traditional Chinese)](docs/COMPUTER_USE_FEATURE_PLAN.zh-TW.md)

An MCP server that runs on your own Mac and lets Claude Desktop, Claude Code, or Codex on that Mac use macOS screenshots, Accessibility, keyboard, mouse, and screen recording. It talks to the MCP host only over standard input and output. mac-control opens no network port and does not offer arbitrary shell commands.

The repository also contains **mac-exec**, a separate MCP server that runs commands and works with files inside an isolated Docker container by default. See [docs/EXEC.md](docs/EXEC.md).

## Tools

| Tool | What it does |
| --- | --- |
| `mac_status` | Reports the display, the frontmost app, and permission status |
| `mac_list_apps` | Lists running apps, including apps with no open window |
| `mac_launch_app` | Opens the installed app with the specified bundle ID |
| `mac_curtain_status` | Reports the local Screen Curtain, which MacControl.app draws over every display (see [docs/USAGE.md](docs/USAGE.md#mac_curtain_status)) |
| `mac_curtain_enable` | Asks MacControl.app to cover every display without locking macOS; supported app Accessibility control remains available, and only the person at the Mac restores the displays, by holding Esc for 2 seconds or with Control-Option-Command-F12 |
| `mac_request_control_return` | Asks you in the conversation to end a pause, if you turned that on (see [docs/USAGE.md](docs/USAGE.md#returning-control-from-a-conversation)) |
| `mac_request_screen_recording` | Triggers the macOS Screen Recording permission prompt |
| `mac_screenshot` | Captures a display or a single background window as JPEG |
| `mac_screenshot_markup` | Returns an annotated PNG with opaque redactions and local Apple Vision OCR |
| `mac_computer_use` | Operates a window by screenshot, mouse, and keyboard when AX controls are unavailable. Returns the next image after each action |
| `mac_ui_tree` | Reads Accessibility elements of the frontmost app, or of the app named by `app`, with password field values hidden |
| `mac_prepare_web_accessibility` | Asks a named running app to expose its web controls and returns the resulting AX tree |
| `mac_find` | Searches an app's windows for elements by role and text, returning refs |
| `mac_wait` | Waits until a matching element appears or goes away |
| `mac_ax_action` | Operates a specific Accessibility element by ref. Apps may come to the front when handling an action |
| `mac_window` | Lists windows, and focuses, moves, resizes, minimizes, or restores one |
| `mac_mouse` | Moves, clicks, double-clicks, right-clicks, and drags |
| `mac_scroll` | Scrolls vertically or horizontally |
| `mac_type_text` | Types Unicode text by placing it on the clipboard and pressing Command-V, then restores the clipboard |
| `mac_key` | Presses Enter, arrow keys, letter keys, and combinations with Command and other modifiers |
| `mac_record_start` / `mac_record_status` / `mac_record_stop` | Records the main display to a local MOV file, up to 120 seconds at a time |

If AX cannot operate a visible control, start `mac_computer_use` with the target `app` and `action: "screenshot"`. Use the returned image to locate the control, pass its ID with a click, and inspect the next image before typing or pressing Enter. The default mode sends input to the target window in the background. [Screenshot-guided input](docs/USAGE.md#mac_computer_use)

Chrome and Electron apps can expose additional controls when `mac_prepare_web_accessibility` requests their web accessibility tree. [App compatibility](docs/USAGE.md#app-compatibility)

Recordings are saved in `~/Movies/MacControl/` with MacControl.app, or in `.build/recordings/` for a source build. The recording tools return the local file path and capture video only.

Pass the target app's name or bundle ID, such as `TextEdit` or `com.apple.TextEdit`. To inspect an app while you keep working, use `mac_ui_tree` or capture its window with `mac_screenshot` and `background: true`. For foreground mouse input the server checks the screenshot, window geometry and app under the point. `mac_scroll` checks the app under the pointer.

`mac_ui_tree`, `mac_find`, and `mac_wait` give each element that can be acted on a `ref`, such as `k3f9q2.12`, with the actions it offers. The part before the dot is the snapshot ID. It stays the same across reads, so an element read again keeps its ref; it is random, so a ref kept from before mac-control restarted is refused instead of naming another element. `mac_ax_action` acts on that exact element through Accessibility. In a large window, read `mac_ui_tree` with a small `max_depth`, then pass a ref as `root` to read below it, or use `mac_find`. A ref stops working when the element goes away, when the app quits or relaunches, or after the app's snapshot has given out 5000 refs; the tool then sends nothing and asks for a new `mac_ui_tree`. If `app` is given, it must be the ref's app. Afterwards `mac_ax_action` reads the element back where there is a state to read, and its result says whether the outcome was `verified`, and lists any menu, sheet, dialog, popover, panel, or window the action opened or closed, with refs.

In `mac_ui_tree` output, terminals such as iTerm2 use NUL in Accessibility text both to pad wide characters and to mark blank cells. Padding after a wide character is removed, other NULs become spaces, and blanks at the end of each line are trimmed.

`mac_type_text` uses the system clipboard briefly and then restores what was there. If another program changes the clipboard during the paste, that change is not overwritten. Clipboard contents larger than 40 MB, or contents that cannot be fully preserved, cancel the input. Pasting is more reliable than sending Unicode key events, both with input methods such as Zhuyin (Bopomofo) and in app text fields.

## Build and test

Requires macOS with the Xcode Command Line Tools, Swift, and Python 3.

```sh
sh scripts/ci.sh
```

This builds `.build/mac-control-mcp` and `.build/terminal-text-tests`, runs the terminal text unit tests, and runs MCP protocol tests that do not control the desktop. Tests run only on a Mac, not on GitHub Actions.

To run the same checks before every commit, enable the project's Git hook once after cloning:

```sh
git config core.hooksPath .githooks
```

The hook needs nothing beyond the tools above. If `codex-precommit-check` and the `claude` CLI are installed, it also runs a Claude code review; otherwise the review is skipped. Set `CODEX_SKIP_REVIEW=1` to skip the review for one commit.

## Connect Claude Code and Codex

The agent configuration contains this clone's absolute path, so it is not tracked; do not commit it. Generate it after cloning:

```sh
sh scripts/init-agents.sh
```

This creates the following files in the project root from the templates in [`examples/`](examples/), with your clone's path filled in. Existing files are kept unless you pass `--force`.

| File | Used by | Template |
| --- | --- | --- |
| `.mcp.json` | Claude Code: starts the MCP server for this project | [`examples/mcp.json`](examples/mcp.json) |
| `CLAUDE.md` | Claude Code: tells it to use mac-control and how | [`examples/CLAUDE.md`](examples/CLAUDE.md) |
| `.codex/config.toml` | Codex: starts the MCP server for this project | [`examples/codex/config.toml`](examples/codex/config.toml) |
| `AGENTS.md` | Codex: tells it to use mac-control and how | [`examples/AGENTS.md`](examples/AGENTS.md) |

Only the two MCP configuration files are required; `CLAUDE.md` and `AGENTS.md` are optional instructions. Both MCP configuration files start `scripts/run-server.sh`, which rebuilds the server when the binary is missing or a source file has changed. `init-agents.sh` also prints the entry for Claude Desktop (template: [`examples/claude_desktop_config.json`](examples/claude_desktop_config.json)). Add it to `mcpServers` in `~/Library/Application Support/Claude/claude_desktop_config.json` yourself, because that file also holds your other servers, then quit and reopen Claude.

1. Start a **new local** Claude Code or Codex session in the project directory.
2. The first time Claude Code loads the project MCP server, review and approve it in Claude Code. Codex loads `.codex/config.toml` only after you trust the project.
3. Check that `mac-control` / `mac_control` is connected in the agent's MCP list, then call `mac_status` first.
4. Describe the task to the agent, for example: "Use mac-control to read the current screen, open Finder, then record a 10-second video of it."

To try this clone in a fresh terminal Codex CLI session without changing user-wide MCP settings, run `sh scripts/init-agents.sh`, then start `codex` from this repository's root. Trust the project when prompted; Codex will use the generated project-local `.codex/config.toml`.

This configuration applies only to this project. To use the server in every project, add the same local stdio command to your user-level MCP configuration, and do not keep a duplicate entry with the same name.

To use it in other projects, run these commands yourself, replacing the path with the location of your clone. They change each tool's user-level configuration; the project files are not changed for you:

```sh
codex mcp add mac_control -- /bin/sh /path/to/mac-control-mcp/scripts/run-server.sh
claude mcp add --scope user --transport stdio mac-control -- /bin/sh /path/to/mac-control-mcp/scripts/run-server.sh
```

The project build never runs the Claude CLI; the second command is only there if you want it.

## macOS permissions

`mac_status` shows `screen_recording` and `accessibility`. If Screen Recording is not granted, call `mac_request_screen_recording` and approve it in the macOS request or in System Settings > Privacy & Security > Screen & System Audio Recording. Keyboard, mouse, and Accessibility elements need System Settings > Privacy & Security > Accessibility before macOS 27, Device Control and Data Access on macOS 27.0–27.2, or System & App Protection Override on macOS 27.3 and later. If the responsible app is missing from a section, add it with +. With Claude Desktop or the Codex app, grant both to the server itself (the standalone MacControlHelper.app installed at `~/Library/Application Support/MacControl/MacControlHelper.app`); with a terminal client, grant them to the terminal app. macOS may require restarting Claude Code, Codex, or their host app before the permission takes effect.

The server must run in a **logged-in Mac desktop session**. CI and some sandboxes have no graphical display, so the tests check only the MCP protocol and input validation and never click or record. Screenshots and recordings hand screen contents to the agent, so close private windows you do not want to share first.

The MacControl app also has a local screenshot editor: press **Control-Option-Command-5** or choose **Capture Screenshot…** from the menu bar. It saves or copies the final PNG and can copy local OCR text. The first capture asks for Screen Recording permission for MacControl.app itself, separate from the MCP server's permission.

## Usage

Call `mac_status` first. After sending a key or pressing a control, use `mac_wait`, read its AX state, or take a fresh screenshot to verify the expected change.

Recording example: call `mac_record_start` with `{"duration_seconds":10}` and keep the returned `recording_id`, then check it with `mac_record_status`. When the state is `ready`, it returns the absolute path of the MOV file. Call `mac_record_stop` to stop early. If macOS has not granted permission, the recording tools report the missing permission.
