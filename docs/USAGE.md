# Usage

English | [繁體中文](USAGE.zh-TW.md)

This guide explains how an agent controls your Mac with mac-control-mcp, with every tool and its parameters. Set the server up first with the [installation guide](INSTALL.md).

For Chrome, Firefox, and Safari page access, see [Browser DOM control](BROWSER_CONTROL.md).

You normally do not call these tools yourself. You describe a task, and the agent picks the tools. Knowing how they work helps you write better requests and understand errors.

## The basic loop

1. **`mac_status`**: checks permissions and reports the frontmost app.
2. **`mac_screenshot`**: shows the agent the screen.
3. **Act**: click with `mac_mouse`, type with `mac_type_text` or `mac_key`, or read controls with `mac_ui_tree` and act on one by its ref with `mac_ax_action`.
4. **`mac_screenshot` again**: confirms the result before the next step.

Example requests:

> Open TextEdit, create a new document, and type "Meeting notes".

> Take a screenshot and tell me which apps are open.

> Record a 15-second video of my screen while you open Finder and go to Downloads.

## Two rules that prevent most mistakes

**Mouse coordinates come from the latest screenshot.** `mac_mouse` uses positions in the most recent `mac_screenshot` image. The image is the size of the screen in points, as `mac_status` reports it, for example 1920 × 1080, so its positions are also the units of `mac_window` frames. With `full_resolution` it keeps every pixel of a Retina display, usually twice the width and height, and `mac_mouse` then takes pixel positions. Always go by the size the screenshot reports. Take a new screenshot after anything moves, and after the resolution changes.

**Always name the target app.** When the agent runs in a terminal or in Claude Desktop, focus often returns to that window between two tool calls. Input sent without a target then lands in the agent's own window, or in whatever app came to the front. Pass `app` to `mac_screenshot`, `mac_mouse`, `mac_scroll`, `mac_type_text`, and `mac_key`. The server brings that app to the front, checks again just before sending, and sends nothing if another app has taken focus. For `mac_mouse`, it also refuses to click when the last screenshot was not taken with that app in front, when its window has moved or resized since, or when the point is over another app, such as a window on top, the Dock, or a menu bar icon. `mac_scroll` refuses when the pointer is over another app. Some panels, such as Open and Save in sandboxed apps, run in a separate process; to click in one, leave out `app` for that click.

Without `app`, the server still refuses input that would reach the app the agent itself runs in, such as the terminal, Claude, or Codex: keys and text while that app is in front, and clicks and scrolls over it. Pass `app` with that app's name to send input there on purpose. A click without `app` also needs the app that was in front for the last screenshot to still be in front, with its window unchanged. The app running the agent is found through the server's parent processes, so it is not found when the server runs under tmux or a similar tool.

To make sure keys and text go to one window of an app, such as one document of several, pass `window` with a ref from `mac_window list`. Nothing is sent unless that window is the app's focused window; use `mac_window` `focus` first. The results of `mac_type_text` and `mac_key` name the window that had focus.

Add a line like this to your request:

> Use `"app": "TextEdit"` with every mac-control tool.

## Results

A successful call returns one JSON object, as the result's `structuredContent` and again as its text, so clients that read either get the same thing. Each tool's `outputSchema` lists its fields. When there is something to say in a sentence, such as which app received a click, it is in `message`. Screenshot tools add the image after the JSON. A failed call has the same JSON text, without `structuredContent`; see [Error results](#error-results).

## Tool reference

### `mac_status`

Reports Accessibility and Screen Recording permission, whether the screen is locked (`screen_locked` and `screen_locked_reason`), the Screen Curtain's state (`curtain_state`), the frontmost app, the main display's size, every display in use (`displays`), the cursor position, and the size of the last screenshot. It takes no parameters and changes nothing. Call it first in every session.

### `mac_screenshot`

Captures the main display, or another one, as a JPEG, scaled to the screen's size in points. The image size sets the coordinate space for `mac_mouse` until the next screenshot, and the result's `width`, `height`, `full_resolution`, and `display` say what it is. It needs Screen Recording permission. While the [Screen Curtain](#mac_curtain_status) is active, the image leaves out the curtain and shows the desktop beneath it; `app` is refused then, and mouse input stays paused.

| Parameter | Type | Notes |
| --- | --- | --- |
| `app` | string | App to bring to the front before capturing, as for `mac_type_text`. Also brings its window back from the Stage Manager strip; an app with no open window may open a new one. Needs Accessibility permission. |
| `display` | integer | The `index` of a display in `mac_status` `displays`, which lists the main display first. Default 1. `mac_mouse` then takes positions on that display. |
| `full_resolution` | boolean | Keep every pixel of a Retina display, for reading small text. The image is about four times the data, and `mac_mouse` takes positions in its pixels. Default false. |

### `mac_screenshot_markup`

Captures the same display as `mac_screenshot`, then returns a PNG with any annotations and opaque black redactions applied. Coordinates are normalized fractions of the output image, with `(0, 0)` at its top-left and `(1, 1)` at its bottom-right. Redactions cover the screenshot and every annotation beneath them; Apple Vision runs locally on those final pixels. `recognized_text` contains the OCR lines, including Traditional Chinese and English when supported by the installed macOS. The raw screenshot is never included in the result.

This tool does not change the `mac_mouse` screenshot baseline. Call `mac_screenshot` before using coordinates with `mac_mouse`.

| Parameter | Type | Notes |
| --- | --- | --- |
| `app` | string | Optional app to bring to the front before capture, as for `mac_screenshot`. |
| `display` | integer | Display index from `mac_status`; default 1. |
| `full_resolution` | boolean | Keep every display pixel. Default false; very large PNG results are refused. |
| `annotations` | array, up to 50 | Optional rectangle and arrow marks. Each item needs `type`, `x1`, `y1`, `x2`, and `y2`; `color` can be `red`, `orange`, `yellow`, `green`, `blue`, or `white`, and `line_width` is 1–32 output pixels (default 4). A rectangle uses the bounding box between its two points; an arrow points from the first to the second. |
| `redactions` | array, up to 50 | Optional opaque black rectangles, each with normalized `x`, `y`, `width`, and `height`. Positive-area rectangles must stay inside the image. |
| `ocr` | boolean | Run local Apple Vision text recognition after drawing and redacting. Default true. Set false to return an empty `recognized_text` array. |

```json
{
  "annotations": [
    {"type": "rectangle", "x1": 0.08, "y1": 0.12, "x2": 0.70, "y2": 0.48, "color": "red"},
    {"type": "arrow", "x1": 0.55, "y1": 0.75, "x2": 0.82, "y2": 0.53, "color": "yellow"}
  ],
  "redactions": [{"x": 0.74, "y": 0.10, "width": 0.18, "height": 0.08}],
  "ocr": true
}
```

Malformed, non-finite, or out-of-bounds regions are rejected before capture. The app's visual editor also opens with **Control-Option-Command-5**; use **Save PNG** or **Copy Image** for the rendered result, or **Copy Text** for local OCR output. The app asks for its own Screen Recording permission on first capture; this is separate from the permission used by MCP capture.

### `mac_request_screen_recording`

Shows the macOS Screen Recording permission prompt. Use it once if `mac_status` reports `"screen_recording": false`, then grant the permission and restart the host app.

### `mac_mouse`

| Parameter | Type | Notes |
| --- | --- | --- |
| `action` | string, required | `move`, `click`, `double_click`, `right_click`, or `drag` |
| `x`, `y` | number, required | Position in the latest screenshot: screen points, or pixels with `full_resolution` |
| `to_x`, `to_y` | number | End position, required for `drag` |
| `app` | string | App the click is meant for. Take the screenshot with the same `app` first. |

```json
{"action": "click", "x": 1039, "y": 2097}
{"action": "drag", "x": 400, "y": 300, "to_x": 900, "to_y": 300}
```

Coordinates outside the last screenshot are rejected. Calling `mac_mouse` before any screenshot is an error.

### `mac_scroll`

| Parameter | Type | Notes |
| --- | --- | --- |
| `vertical` | integer, -20 to 20 | Lines to scroll; positive scrolls up |
| `horizontal` | integer, -20 to 20 | Lines to scroll; positive scrolls left |
| `app` | string | App to bring to the front first, as for `mac_type_text` |

It scrolls wherever the pointer is, so move the pointer over the target with `mac_mouse` first. At least one value must be nonzero.

```json
{"vertical": -5}
```

### `mac_type_text`

| Parameter | Type | Notes |
| --- | --- | --- |
| `text` | string, required | 1 to 2000 characters; any Unicode, including Chinese and emoji |
| `app` | string | Name or bundle ID of a running app to type into, such as `TextEdit` or `com.apple.TextEdit` |
| `window` | string | A window ref from `mac_window list`; nothing is pasted unless it is its app's focused window |
| `background` | boolean | Type into `app`'s focused text field without bringing `app` to the front and without the clipboard. See [Background input](#background-input). |

```json
{"text": "測試中文 abc", "app": "TextEdit"}
```

The text is pasted: the server puts it on the clipboard, presses Command-V, and then restores your previous clipboard. Pasting works with input methods such as Zhuyin, where simulated key presses would not. If another app changes the clipboard during the paste, the server leaves that change alone. A clipboard over 40 MB, or one that cannot be saved exactly, cancels the input instead of losing your data.

The result names the app that received the text, for example `Inserted 8 characters into TextEdit via Command-V.`, and in `window` the title of its focused window.

### `mac_key`

| Parameter | Type | Notes |
| --- | --- | --- |
| `key` | string, required | A character that one key types without modifiers, such as `a`, `7`, `,`, or `/`; or `enter`/`return`, `tab`, `space`, `backspace`, `delete` (forward delete, also `forwarddelete`), `escape`/`esc`, `help`, `home`, `end`, `pageup`, `pagedown`, `left`, `right`, `up`, `down`, `f1`–`f20` |
| `modifiers` | array | Any of `cmd`, `shift`, `alt`, `ctrl` |
| `app` | string | Same as for `mac_type_text` |
| `window` | string | Same as for `mac_type_text` |
| `background` | boolean | Press a key without bringing `app` to the front. Ordinary keys and combinations containing only `shift` and/or `alt` use its focused text field; combinations containing `cmd` or `ctrl` use a process-targeted shortcut attempt and require a different, known app in front. See [Background input](#background-input). |

```json
{"key": "n", "modifiers": ["cmd"], "app": "TextEdit"}
{"key": "enter"}
```

A character is found on the keyboard layout in use, so `cmd`+`z` presses the key marked Z on AZERTY or Dvorak too. With a non-Latin layout, such as Russian, the Latin layout macOS uses for shortcuts is used. A digit is the top-row key even on AZERTY, where that key types the digit only with `shift`, since macOS matches shortcuts such as `cmd`+`1` to it; to type digits there, use `mac_type_text`. For a character that needs `shift` or `alt`, give the key and the modifier, such as `1` with `shift` for `!` on a US keyboard, or type it with `mac_type_text`. Media keys, such as volume, are not supported.

### Background input

With `background: true`, `mac_type_text` and `mac_key` send their input to `app`'s own process, so `app` stays where it is and whatever you are using keeps the keyboard. It needs `app`, and does not take `window`.

- `mac_type_text` and background `mac_key` input without `cmd` or `ctrl` require `app`'s focused element to be a text field, text area, combo box, or search field, and not a password field. This includes `alt` combinations, which can produce text. Focus one first, for example with `mac_ax_action` `focus`.
- Text goes in as typed characters, without the clipboard and without the input method, so Chinese and emoji arrive as given.
- For `mac_key`, combinations containing `cmd` or `ctrl` take the app-level path. They require an explicit running `app`, but do not require a focused text field. The server must confirm a different, known app in front; it sends events only to the target process, does not activate it, and does not use global HID. If the foreground app is unknown or is the target, no shortcut is sent. Combinations with only `shift` and/or `alt` stay on the text-field-safe path because `alt` can produce text.
- Process-targeted shortcuts are best-effort. Core Graphics provides no delivery or app-handling acknowledgment, so this path always returns `verified: false`; inspect the app before retrying. For text input and `mac_key` combinations containing only `shift` and/or `alt`, `verified` checks whether read-back showed the text or changed the focused field's text or selection. A key such as `end`, which only scrolls a text area, reports `verified: false`.
- It also works while the [Screen Curtain](#mac_curtain_status) is active, when other keyboard input is paused.
- `mac_mouse` and `mac_scroll` use the real pointer and cannot target a background app. Background pointer movement, clicking, dragging, and scrolling are not simulated; use `mac_ax_action` on an Accessibility element instead.

For background Accessibility actions, pass `background: true` and `app` with the app that owns the ref. The server requires a different, known app to be in front and does not activate the target. `focus` and `raise` are refused in this mode. Some apps can still activate themselves while handling an Accessibility action, so the result reports whether the original foreground PID stayed unchanged. If focus changed or could not be checked, the result says so; mac-control never restores focus.

Background text input was checked with TextEdit. Process-targeted shortcuts are best-effort and may be ignored or handled differently by each app, especially browsers and Electron apps. Since shortcut delivery and app handling cannot be confirmed, inspect the app before retrying.

### `mac_ui_tree`

| Parameter | Type | Notes |
| --- | --- | --- |
| `max_depth` | integer, 0 to 8 | How deep to read; default 5 |
| `root` | string | A ref to read below, instead of the focused window |
| `app` | string | App to read; default is the frontmost app |

Returns the Accessibility tree of the app's focused window as JSON, with each element's role, title, description, and value, plus the element that has keyboard focus. Use it to find buttons and fields by name instead of by pixel position. It reads at most 200 elements for at most 5 seconds, and cuts each value to 200 characters. Password field values are never included. With `app`, it reads that app without bringing it to the front.

Each element that can be acted on also has a `ref`, such as `"ref": "k3f9q2.12"`, and `actions`, the `mac_ax_action` actions it offers. An element whose children are not all listed shows `more_children`, the number left out, and also has a `ref`. Pass that ref as `root` to read below it. That happens for two reasons: `max_depth`, which you chose, and the read stopping early.

The result says whether the read stopped early:

| Field | Meaning |
| --- | --- |
| `complete` | `true` when everything down to `max_depth` was read. Elements left out only because of `max_depth` do not make it `false`. |
| `truncated` | `true` when the read stopped early |
| `stopped_by` | Why it stopped: `element_limit` (200 elements), `time_limit` (5 seconds), or `app_not_answering`; `null` when it did not |
| `elements_read` | How many elements were read |
| `unanswered` | How many elements the app did not answer for within 2 seconds. Each is marked `"unanswered": true`. |

When an app stops answering, as a busy or hung app does, the read stops there instead of waiting on every remaining element. Elements already read are kept. After that point, elements no longer list `actions`, but an element with children left out still has a `ref`, so you can read below it once the app responds again. A ref is the snapshot ID, a dot, and the element's number in that snapshot; the result's `snapshot` field names the snapshot. Every read, including a full `mac_ui_tree`, `mac_find`, `mac_wait`, and `mac_window list`, adds refs to the app's current snapshot: an element read again keeps its ref, and earlier refs keep working until their element goes away. After an app's snapshot has given out 5000 refs, its next read starts a new snapshot and the old refs stop working. Snapshot IDs are random, so a ref kept from before mac-control restarted is refused instead of naming another element. For a large window, read it with a small `max_depth` first, then drill in.

```json
{"app": "TextEdit", "max_depth": 6}
{"app": "Slack", "max_depth": 2}
{"app": "Slack", "root": "p8w2kd.7", "max_depth": 6}
```

### `mac_find`

| Parameter | Type | Notes |
| --- | --- | --- |
| `role` | string | Such as `button` or `AXTextField`; the `AX` prefix and case do not matter |
| `text` | string | Matched in the title, description, or value, ignoring case and accents |
| `exact` | boolean | Match the whole text instead of part of it |
| `limit` | integer, 1 to 50 | Most matches to return; default 20 |
| `root` | string | A ref to search below, instead of all of the app's windows |
| `scope` | `windows` or `menubar` | `menubar` searches the app's menu bar menus instead of its windows; not used with `root` |
| `app` | string | App to search; default is the frontmost app |

Give `role`, `text`, or both. Searches every window of the app, the focused one first, in screen-reader order, up to 5000 elements and 40 levels deep, for at most 5 seconds. That is much further than `mac_ui_tree` reads. Matches come back with their `ref` and `actions`, ready for `mac_ax_action`, and the app's existing refs keep working. The result's `snapshot` names the snapshot the refs belong to. With `scope` `menubar`, it searches the menu bar menus instead, which is often the most dependable way to reach a command, such as File > Export. Password field values are never matched or returned. `"complete": false` means the search was cut short, so a missing match is not certain. `stopped_by` says why:

- `element_limit` or `time_limit`: narrow the search with `root`.
- `app_not_answering`: the app is busy or hung, and the search stopped at its first unanswered question instead of waiting on every element.
- `null`: the search finished, but went no deeper than 40 levels somewhere, or could not read an element.

```json
{"app": "TextEdit", "role": "button", "text": "Save"}
{"app": "TextEdit", "scope": "menubar", "role": "menuitem", "text": "Export as PDF"}
```

### `mac_wait`

| Parameter | Type | Notes |
| --- | --- | --- |
| `role`, `text`, `exact`, `root`, `scope`, `app` | | Same as for `mac_find` |
| `state` | `present` or `absent` | Wait for a match to appear (default) or for none to be left |
| `timeout_seconds` | number, 0.5 to 30 | How long to wait; default 10 |

Checks about four times a second, looking up the app's windows each time, so a dialog that opens in a new window is found. With `present`, returns the matches with refs as soon as one appears. With `absent`, it returns only once a full search finds nothing. If time runs out, it fails with `TIMEOUT`, or with `APP_UNRESPONSIVE` when the app did not answer during the last check, since then nothing is known about the element. Use it after an action, for example to wait for a sheet to open or for a progress indicator to go away, instead of reading `mac_ui_tree` repeatedly.

```json
{"app": "TextEdit", "role": "sheet", "timeout_seconds": 5}
{"app": "Safari", "role": "progressindicator", "state": "absent", "timeout_seconds": 20}
```

### `mac_window`

| Parameter | Type | Notes |
| --- | --- | --- |
| `action` | string, required | `list`, `focus`, `move`, `resize`, `minimize`, or `restore` |
| `window` | string | A window ref from `list`, `mac_find`, or `mac_ui_tree` |
| `x`, `y` | number | For `move`: the new top-left corner |
| `width`, `height` | number | For `resize` |
| `app` | string | For `list`, the app to list; otherwise, act on this app's focused window when `window` is left out |

`list` returns each window's app, title, `frame`, `minimized`, `main`, and `focused`, and a `ref`. Without `app` it lists the windows of every app with a Dock icon, up to 100. Frames are in screen points, the units of `main_display` in `mac_status`, the same units as the default `mac_screenshot` image.

`focus` restores a minimized window, raises it, and brings its app to the front. `move` and `resize` return the window with `as_requested`, which is `false` when the app placed or sized it differently, for example to keep it on screen. A window whose size is fixed is refused with `ACTION_UNSUPPORTED`. `minimize` and `restore` send nothing when the window is already in that state. With Stage Manager on, macOS can ignore them; the tool then reports `OUTCOME_UNKNOWN`.

```json
{"action": "list", "app": "TextEdit"}
{"action": "move", "window": "m4c7tj.2", "x": 0, "y": 25}
{"action": "resize", "app": "TextEdit", "width": 900, "height": 700}
```

### `mac_ax_action`

| Parameter | Type | Notes |
| --- | --- | --- |
| `ref` | string, required | A ref from `mac_ui_tree`, `mac_find`, or `mac_wait`, still current for the app |
| `action` | string, required | `press`, `show_menu`, `increment`, `decrement`, `confirm`, `cancel`, `raise`, `scroll_to_visible`, `set_value`, `focus`, `select`, `deselect`, `expand`, `collapse`, `check`, or `uncheck` |
| `value` | string, up to 2000 characters | The text for `set_value`; not allowed with other actions |
| `app` | string | If given, must be the ref's app; required with `background: true` |
| `background` | boolean | Act on the ref without activating its app. Requires `app` to match the ref and a different, known app in front. `focus` and `raise` are refused. The result reports whether the original foreground PID stayed unchanged; an Accessibility action may still activate the target, and focus is never restored. Default `false` |

Acts on the element through Accessibility, so it works without coordinates, does not move the pointer, does not intentionally activate the app, and does not use the clipboard. Before sending, it checks that the app has not quit or relaunched, that the element still exists with the same role, and that it still offers the action. Password fields cannot be set. `select` and `deselect` set whether a row or item is selected; `expand` and `collapse` open or close an outline row or disclosure; `check` and `uncheck` press a checkbox only when it is not already in that state. These four pairs send nothing when the element is already in the asked-for state. `scroll_to_visible` scrolls the element into view; it is mostly offered by web content. `set_value` sends a number to an element that holds one, such as a slider or stepper, and refuses anything other than a finite decimal number there. Some apps may activate themselves while handling an Accessibility action; with `background: true`, mac-control reports the foreground after the action and does not try to switch back.

After sending, the element is read back where there is something to read:

| Action | Read back | When it does not match |
| --- | --- | --- |
| `select`, `deselect`, `expand`, `collapse`, `check`, `uncheck` | The state attribute, such as `AXSelected` | `OUTCOME_UNKNOWN` |
| `focus` | `AXFocused` | `OUTCOME_UNKNOWN` when it reads false; not verified when the element does not report focus, as some web elements do not |
| `set_value` with text | `AXValue` shows the new text | `OUTCOME_UNKNOWN`; many web fields need `mac_type_text` instead |
| `set_value` with a number | `AXValue` equals the number | Not verified, since a slider can round to its step |
| `increment`, `decrement` | `AXValue` went up or down | Not verified, since the element may be at its limit |
| `press`, `show_menu`, `confirm`, `cancel`, `raise`, `scroll_to_visible` | Nothing; these leave no state on the element | Never verified |

The result says what was checked. The value read back is never included, since it may be private:

```json
{"delivered": true, "verified": true, "checked": "AXSelected", "opened": [], "closed": [],
  "message": "Sent select to AXRow ref k3f9q2.12 in Finder; it is now in that state."}
```

`delivered` is false when nothing was sent because the element was already in that state. `verified` is true only when the attribute named in `checked` was read back and matched. When it is false, read `mac_ui_tree` to see the result.

The result also lists what the action opened and closed, so after pressing a pop-up button or choosing `show_menu` you can pick a menu item at once:

```json
{"delivered": true, "verified": false, "checked": null,
  "opened": [{"kind": "menu", "role": "AXMenu", "ref": "aflg2p.5", "children": [
    {"role": "AXMenuItem", "title": "Apple", "ref": "aflg2p.2", "actions": ["cancel", "press", "select", "deselect"]}]}],
  "closed": [], "message": "Sent show_menu to AXPopUpButton ref aflg2p.1 in Finder. show_menu leaves no state on the element to check, so call mac_ui_tree to see the result. Opened: menu (ref aflg2p.5); its items are listed in opened, or read below its ref with mac_ui_tree root."}
```

| `kind` | What it is |
| --- | --- |
| `menu` | A pop-up or context menu, under the element that opened it or under the app |
| `sheet` | A sheet attached to a window |
| `dialog` | A window with the `AXDialog` or `AXSystemDialog` subrole, such as an alert |
| `popover` | A popover |
| `panel` | A floating window, such as a tool palette |
| `window` | Any other new window |

Each entry in `opened` has a `ref` and its direct children, up to 30 elements; read below the ref with `mac_ui_tree` `root` for more. Each entry in `closed` has `kind` and `title`. After `press`, `show_menu`, `confirm`, and `cancel`, changes are watched for about 0.3 seconds, and for about a second after an action on a menu item, since the item flashes before its menu closes.

Some apps answer an action that opens a modal dialog only once the dialog is up, so `mac_ax_action` reports `OUTCOME_UNKNOWN`. Its error JSON then lists the dialog under `opened`, which usually means the action happened; check that it is the dialog you expected, since another app could open one at the same moment.

A menu bar item from `mac_find` with `scope` `menubar` can be pressed without opening its menu first. Opening a menu bar menu is not reported under `opened`, and neither is a submenu, since a menu item lists its submenu whether or not it is open.

```json
{"ref": "k3f9q2.12", "action": "press", "app": "Calculator"}
{"ref": "h5r1zb.4", "action": "set_value", "value": "Meeting notes", "app": "TextEdit"}
```

### `mac_curtain_status`

Reports the local Screen Curtain: `state`, `native_screen_locked`, `display_count`, and a `message` that says why agents are paused, if they are. It takes no parameters and changes nothing.

The Screen Curtain is a black cover that MacControl.app puts over every display, so people near the Mac do not see what the agent is doing. Only the person at the Mac turns it on and off, by pressing Control-Option-Command-F12; no tool can. It is a visual cover, not the macOS lock screen, and does not stop someone at the Mac from using it.

| `state` | What agents can do |
| --- | --- |
| `off` | Everything, as without a curtain |
| `active` | Read and act through Accessibility: `mac_ui_tree`, `mac_find`, `mac_wait`, `mac_ax_action`, and `mac_window` `list`. `mac_screenshot` without `app` shows the desktop beneath the curtain, and `mac_type_text` and `mac_key` work with `background`. Recording, mouse, scroll, other keyboard input, and window changes fail with `ACTION_UNSUPPORTED` |
| `preparing`, `releasing` | Nothing but `mac_status` and `mac_curtain_status`, while the curtain is being put up or taken down. Other tools fail with `SETUP_PROBLEM` |
| `fault` | The same, until the person at the Mac presses the shortcut again. This also covers a curtain the server cannot confirm: MacControl.app has stopped updating it, its panels do not cover every display, or panels still show while the curtain is recorded as off |

With **Lock the Mac When Someone Uses It** on in the MacControl menu, any keyboard or mouse input at the Mac while the curtain is active, other than its shortcut and the modifier keys, locks the Mac within about half a second, as Control-Command-Q does. That first key or click still reaches the app behind the curtain. Unlocking it then restores the displays, since the person who unlocked it is you. Input from another program that posts keyboard or mouse events also counts, while agents' background input does not. If the Mac does not lock within 3 seconds, the curtain stays and agents pause. The setting is off by default.

A recording that is running when the curtain goes up can still be stopped, but its file is not returned. While macOS is locked, the curtain stays hidden behind the lock screen, and the lock's own limits apply.

### `mac_record_start`, `mac_record_status`, `mac_record_stop`

| Tool | Parameter | Notes |
| --- | --- | --- |
| `mac_record_start` | `duration_seconds`, integer, 1 to 120, required | Starts recording the main display and returns a `recording_id` |
| `mac_record_status` | `recording_id`, required | Reports `recording`, `ready`, or `failed`, with the file path once ready |
| `mac_record_stop` | `recording_id`, required | Stops early and keeps what was recorded |

Only one recording runs at a time, across all clients; another client's `mac_record_start` fails with `BUSY` until it ends. When the client quits, its recording is stopped and kept. A recording runs about half a second longer than `duration_seconds`, since `screencapture` takes that long to start, and it stops at its time even if the server ends unexpectedly. Files are QuickTime MOV, saved in `~/Movies/MacControl/` with MacControl.app, or in `.build/recordings/` inside the clone for a source build. Only your account can open the folder. Recordings have no audio. `mac_record_stop` waits for the file to be finished and then returns the same fields as `mac_record_status`. A `screencapture` that has not finished 15 seconds after being asked to stop is ended, and that recording is lost; a stop sent before recording has begun leaves no file.

## Error results

When a tool fails, the result is marked `isError` and has one text part, a JSON object laid out like a successful one, with the sentence in `message`:

```json
{"error": {"code": "STALE_REF", "delivered": false, "retry": "refresh", "message": "Ref k3x9.4 was replaced by snapshot q7m2 of Finder after giving out its limit of refs; read mac_ui_tree again."}}
```

It has no `structuredContent`, since clients check that against the tool's `outputSchema`, which describes a successful result. Some failures add fields, such as `opened` when an action opened a dialog. `delivered` is `false` when nothing reached the app, `true` when the app accepted the action but did not show the expected result afterwards, and `"unknown"` when an action was sent but the app did not confirm receiving it. `retry` says what to do next:

| `retry` | Meaning | Codes |
| --- | --- | --- |
| `fix` | Change the arguments, or what they name, such as launching the app | `INVALID_ARGS`, `APP_NOT_FOUND`, `APP_AMBIGUOUS`, `ACTION_UNSUPPORTED` |
| `refresh` | Take a new `mac_screenshot` or `mac_ui_tree`, and use its coordinates or refs | `STALE_SCREENSHOT`, `STALE_REF` |
| `safe` | The same call can be repeated | `FOCUS_LOST`, `APP_UNRESPONSIVE`, `BUSY`, `INTERNAL`, `TIMEOUT` |
| `user` | The user must act: grant a permission, unlock the Mac, or fix the setup | `PERMISSION_DENIED`, `SCREEN_LOCKED`, `SETUP_PROBLEM`, `CLIPBOARD_UNSAFE` |
| `check` | The action may have happened, or reached the app without the expected result; look before repeating it | `OUTCOME_UNKNOWN` |

## Cancelling a call

Calls run one at a time, in the order they arrive, so two input actions never interleave. Each client starts its own server, so when several clients, such as Claude Code and Codex, are connected at once, their servers also take turns: an input call waits up to 10 seconds while another server sends input, then fails with `BUSY` without sending anything. Reading tools do not wait. When the client cancels a call, for example because you stopped the agent, the server stops it and sends no result:

- A call that has not started yet never runs.
- `mac_wait`, `mac_find`, and waiting for an app to come to the front stop within a fraction of a second.
- Input tools check once more just before sending. Once the click, key, or paste has been sent, it is not undone.

The server still answers the client's `ping` while a call runs.

## Troubleshooting

| Message or symptom | What to do |
| --- | --- |
| `Accessibility permission is missing` or `Screen Recording permission is missing` Grant the permission to the terminal app, or to MacControlHelper.app for Claude Desktop and the Codex app, then quit and reopen that app. See [installation, section 5](INSTALL.md#5-grant-macos-permissions). |
| `No running app with a Dock icon matches "…"` | Open the app first. Only apps with a Dock icon can be targeted, and names must match exactly, ignoring case. |
| `"…" matches N running apps` | Several apps share the name. Use the bundle ID shown in the message. |
| `… has focus instead of …; no input was sent` | Another app took focus right before sending. Nothing was typed. Ask the agent to try again. |
| `The screen is locked` | Input is refused while the Mac is locked or another user is on the display, because it would go to the login window. Unlock the Mac, then ask the agent to continue. Screenshots still work but show the lock screen. |
| `Could not determine which app has focus` | Accessibility could not report the focused app. Check the Accessibility permission. |
| `Call mac_screenshot before mac_mouse` or coordinates rejected | Take a screenshot first, and use coordinates from that image. |
| `… was not steadily in front for the last mac_screenshot`, `… window moved, resized, or changed`, or `… is not over …` | Nothing was clicked. Take a new screenshot with the same `app`, then click using its coordinates. |
| `Unknown or expired ref`, `Expired ref … was replaced by snapshot …`, `… no longer exists or has changed`, or `… has quit or relaunched since mac_ui_tree` | Nothing was sent. Read `mac_ui_tree` again and use a ref from it. |
| `… is not a ref` | The value is not shaped like a ref, such as `k3f9q2.12`; refs from earlier versions of mac-control look like `3.12` and no longer work. Read `mac_ui_tree` and use a ref from it. |
| `… may or may not have happened` | The app did not confirm the action. Read `mac_ui_tree` to see whether it happened before trying again. |
| Clicks land in the wrong place | The screen changed after the screenshot. Take a new one, and pass `app` so the server can check. |
| Text or a click went to the agent's own window or another app | `app` was not passed. Always pass it. |
| The tools do not appear in the client | Restart the client, then check the server path in its configuration. In Claude Code, run `/mcp`. |

## Privacy and safety

- Screenshots, recordings, and UI tree values send what is on your screen to the agent's model. Close private windows first.
- `mac_type_text` briefly puts the text on the system clipboard. It marks the text as transient and concealed, which clipboard history tools that follow the nspasteboard.org convention take as a request not to save it. Other tools, and Universal Clipboard on your other devices, can still capture it. Do not have the agent type passwords or other secrets.
- Recordings stay in `~/Movies/MacControl/` or `.build/recordings/` until you delete them. Delete the ones you no longer need.
- The server only reads and acts on your desktop. It opens no network port, does not run arbitrary shell commands, and talks only to the client that started it.
- The agent can click and type anything you could. Keep your client's approval prompts on, and do not let it confirm purchases, deletions, or messages without checking.
