# Usage

English | [繁體中文](USAGE.zh-TW.md)

This guide explains how an agent controls your Mac with mac-control-mcp, with every tool and its parameters. Set the server up first with the [installation guide](INSTALL.md).

For Chrome, Firefox, and Safari page access, see [Browser DOM control](BROWSER_CONTROL.md).
When reading visible body content beyond one bounded page, continue with the returned single-use `next_content_cursor`; it is tied to the unchanged authorized page and does not scroll.
`mac_browser_navigate` can change an existing authorized tab only when both its current site and destination origin are already permitted; inspect a fresh snapshot after navigation or an unknown outcome.
`mac_browser_download` starts a direct download only after the source and destination sites and the optional browser `downloads` permission are already authorized; check `mac_browser_download_status` with its opaque ref, and inspect the browser download manager before retrying an unknown start.

You normally do not call these tools yourself. You describe a task, and the agent picks the tools. Knowing how they work helps you write better requests and understand errors.

## The basic loop

1. Call `mac_status` and use `mac_list_apps` to identify the target app.
2. Read the target app with `mac_find` or `mac_ui_tree`. If you need to see the window, use `mac_screenshot` or `mac_screenshot_markup` with `app` and `background: true`.
3. Pass the control’s `ref`, its `app`, and `background: true` to `mac_ax_action`. Use `set_value` for a writable field, `press` for a button, or `confirm` when the control supports it.
4. If the app exposes no usable AX control, call `mac_computer_use` with the same `app` and `action: "screenshot"`. Find the control in the image, then send `action: "click"` with its coordinates and `screenshot_id`. Inspect the returned image before typing or choosing the next action. If an earlier AX action may have taken effect, check the screenshot before sending input again.
5. For a chat message, check the conversation header before sending and look for the new outgoing bubble in the transcript afterwards.

Example requests:

> Open TextEdit, create a new document, and type "Meeting notes".

> Take a screenshot and tell me which apps are open.

> Record a 15-second video of my screen while you open Finder and go to Downloads.

## Two rules that prevent most mistakes

**Use the latest image for coordinates.** Both `mac_screenshot` and `mac_screenshot_markup` return image dimensions. `(0, 0)` is the top-left corner of the captured display or window. On a Retina display, `full_resolution` returns more pixels for the same screen area. Take a fresh screenshot whenever the target moves or changes.

**Name the target app.** In the background, use `mac_find` to identify the element and act directly on its ref. A screenshot is optional unless you need a visual check or a coordinate-based click. In foreground mode `mac_mouse` checks the app under the point and its window against the display screenshot. `mac_scroll` checks the app under the pointer. Some system panels belong to a separate process.

Without `app`, the server still refuses input that would reach the app the agent itself runs in, such as the terminal, Claude, or Codex: keys and text while that app is in front, and clicks and scrolls over it. Pass `app` with that app's name to send input there on purpose. A click without `app` also needs the app that was in front for the last screenshot to still be in front, with its window unchanged. The app running the agent is found through the server's parent processes, so it is not found when the server runs under tmux or a similar tool.

For foreground keyboard input to a particular document, pass its `window` ref from `mac_window list`. That window must have focus. In background mode pass `app` and the expected `field` ref. To write directly to a field that lacks keyboard focus, use `mac_ax_action` with `set_value` when the field offers it.

Add a line like this to your request:

> Use `"app": "TextEdit"` with every mac-control tool.

## Results

A successful call returns one JSON object, as the result's `structuredContent` and again as its text, so clients that read either get the same thing. Each tool's `outputSchema` lists its fields. When there is something to say in a sentence, such as which app received a click, it is in `message`. Screenshot tools add the image after the JSON. A failed call has the same JSON text, without `structuredContent`; see [Error results](#error-results).

## Tool reference

### `mac_status`

Reports Accessibility and Screen Recording permission, whether the screen is locked (`screen_locked` and `screen_locked_reason`), whether this server process can reach the desktop session at all (`desktop_session_available`), the Screen Curtain's state (`curtain_state`), whether agent input is paused because you have taken control (`input_paused`), the frontmost app, the main display's size, every display in use (`displays`), the cursor position, and the size of the last screenshot. It takes no parameters and changes nothing. Call it first in every session.

When `desktop_session_available` is `false`, the server was started somewhere that cannot reach the desktop, such as a command sandbox or an SSH login. `screen_locked` is then `true` only so that input is refused; it does not mean the Mac is locked. Start the server in the logged-in desktop session, outside the sandbox.

### `mac_diagnostics`

Returns a local report with a fixed field allowlist: the running MCP process version, non-prompting Accessibility and Screen Recording preflight, and whether the ScreenCaptureKit framework and SkyLight capture symbols can load. A `not_granted` permission result means the preflight did not confirm a grant; it does not distinguish an explicit denial from an unknown state. The installed Helper version is reported only when this process's main bundle identifier and exact path match the standalone installed Helper; otherwise the version and match state stay unknown. The check reads only this process's bundle metadata and does not inspect any app's Application Support contents. Capture loadability is not a capture test. `extension_connection_status` stays `unknown`. The additive `in_memory_registration_evidence` field reports only a safe snapshot of this process's Chrome or Firefox peer registry: `peer_registered_unverified` means a handshake was recorded but may be stale, and `no_peer_registered` means only that this process currently has no registered peer. It does not test live reachability. A secondary proxy, a busy snapshot lock, or bridge setup failure yields `unknown`; Safari also stays `unknown` because its poll count is not read through a nonblocking snapshot. Client approval and app-specific verification are unknown without persisted evidence. The tool takes no parameters, does not capture pixels, and remains available while the Screen Curtain is preparing, releasing, or in a fault state. It returns no app or window names, PIDs, paths, screenshots, or private content.

### `mac_list_apps` and `mac_launch_app`

Call `mac_list_apps` with `{}` to discover running GUI apps, including those with no open windows. Each row identifies the app by name, bundle ID and PID, and includes its activation policy, active state and hidden state. Most control tools target regular apps with Dock icons. The inventory also includes accessory apps such as menu bar utilities.

Call `mac_launch_app` with an installed app's `bundle_id`, for example `{"bundle_id":"com.apple.TextEdit"}`. Background launch is the default. Pass `background: false` to bring the app forward. The result identifies the running process and reports its active state. Use `mac_window list` to check whether it opened a window.

### `mac_menu_bar_extras`

Lists the menu bar status items that one running app exposes through Accessibility, including apps without a Dock icon. Pass `app` as an exact name or bundle ID; use the bundle ID if the name is ambiguous. It returns up to 32 items with an index and label. It does not open menus, activate the app, or take screenshots, and it does not list status items for the whole system.

A `status` of `none` means the list was read completely and is empty. `unknown` and `unavailable` mean it could not be read, not that there are no items. Safari is not supported.

```json
{"app":"com.example.MenuBarUtility"}
```

### `mac_dock_app_item`

Pass one exact running regular app name or bundle ID to locate its Dock application item. The tool reads only the Dock process's direct Accessibility list and direct items; it does not inspect the target app's UI. A match requires the app's localized title to be unique among running regular apps, exactly one Dock application item with that title, and `AXIsApplicationRunning: true`. This is a unique running-title correlation, not a Dock-provided bundle identity. Missing or duplicate evidence returns `unknown` or `unavailable`; `none` is used only after a complete list contains no match.

The result contains at most one bounded title and one-based Dock-list index. It does not return AXURL, AXValue, filesystem paths, icon pixels, or other Dock items. The tool never activates an app, opens a Dock menu, performs an AX action, captures a screenshot, or changes focus. It requires Accessibility permission.

```json
{"app":"com.apple.TextEdit"}
```

### `mac_computer_use`

Use this tool when a window or editor exposes no usable Accessibility elements. It locates the window through WindowServer and returns an image. Each input uses the latest image from this tool. macOS Screen Recording permission covers capture, and Accessibility permission covers mouse and keyboard input.

1. Start with `{"app":"TextEdit","action":"screenshot"}`. When more than one window needs disambiguation, pass the numeric `window_id` for the intended window.
2. Pick coordinates in the returned image, measured from its top-left corner. Pass the same `app`, the image’s `screenshot_id`, `action: "click"`, and the chosen `x` and `y`. The tool maps the image pixels to the window and returns a new image and ID. If you requested `full_resolution: true`, keep that setting on subsequent actions.
3. Once you see the intended field is selected, pass that new ID with `action: "type"` and `text`. Inspect the resulting image to confirm the text appeared. Each input consumes its image ID. If the outcome is uncertain, take a fresh screenshot before deciding whether to repeat it.

Anthropic's `computer_toolset_20260801` `zoom` member accepts `region: [x0, y0, x1, y1]` as exact integer coordinates in the current full-window screenshot. It is a half-open rectangle; the right and bottom edges may equal the screenshot width and height. Zoom is read-only: MacControl recaptures the same background PID, window, and process start at native resolution, then derives both the crop and the renewed full-window token from that one capture. The returned JPEG is only the crop and may be scaled down proportionally, without upscaling, to fit both the original screenshot dimensions and Anthropic's image limits. Structured `width`/`height` and the new `screenshot_id` remain bound to the full-window coordinate space; `image_width`/`image_height` describe the crop JPEG. Coordinates therefore stay in the original space. Zoom consumes its input ID, and any capture, crop, identity, or foreground validation failure issues no replacement ID.

For an app that needs time to react before its result can be captured, an input action may set `wait_after_ms` from 0 to 5000 (default 0). The delay starts after that action's one event sequence is posted and ends before the same call captures and returns its fresh image. It never repeats the action. Cancellation or a safety check after posting returns an unknown outcome without a new screenshot ID. A click's `keyboard_ready` state is attached only to the fresh post-delay image.

To wait for one screenshot region to stop changing, call `action: "wait_region"` with that screenshot's fresh `screenshot_id` and a pixel rectangle. Without `expected_text`, it compares pixels only and preserves the existing pixel-only behavior. If `expected_text` is supplied (1–256 Unicode scalars), local Apple Vision OCR checks only the exact requested image-pixel crop; matching uses Unicode compatibility normalization, collapsed whitespace, and case-/diacritic-insensitive substring matching. OCR runs locally, the recognized text is never returned or sent to a remote service, and success adds `expected_text_observed: true`. The action consumes the ID before observing and returns a new full-window image and ID only after the region remains unchanged for `stable_for_ms` (100–5000, default 500) and, when requested, the text is observed. `require_change` defaults to `false`. Set it to `true` when waiting for an old row to be replaced: sampled pixels must currently differ from the consumed screenshot and then remain stable for `stable_for_ms`; this still applies alongside `expected_text`. If the required condition remains false, the wait uses the full `timeout_ms` rather than stopping after the 3-second no-progress interval. Returning to the original pixels, including an A→B→A cycle, cannot succeed; the existing cycle stop may end the wait early. `timeout_ms` starts before waiting for the shared input lock, so lock queue time, ScreenCaptureKit waits, OCR, and stability checks share one deadline (1000–10000, default 5000); it must exceed `stable_for_ms`. Some public WindowServer metadata calls are synchronous and cannot be interrupted; if one returns late, the action returns a timeout with no new screenshot ID, but the response can arrive after the requested deadline. A successful `region_stability` result contains `status`, the boolean `pixels_changed` relative to the consumed screenshot, and observation counts; `text_changed` is added only when `include_text_diff` is true. No OCR text or fingerprints are exposed. An OCR error fails closed. Set `include_text_diff: true` to compare local Vision text from the consumed screenshot ROI with the final stable ROI; only `region_stability.text_changed: true|false` is returned, and the option is off by default. Set `include_pixel_diff: true` to compare the consumed and final ROIs as RGBA8. It returns the exact aggregate `changed_pixel_count` and half-open `bounds` in full screenshot pixels (`null` when unchanged), plus `regions`: up to 64 8-connected components with their own changed-pixel count and half-open bounds, sorted top-to-bottom then left-to-right. `regions_truncated` is true if the 64-region cap omits components; if the bounded region-detail scratch budget is exceeded, `regions` is empty and the flag is true while the aggregate count and bounds remain exact. Pixel bytes are never returned. The two crops share the 64 MiB input bound, and the optional calculation is inside the existing deadline/cancellation path. This option is off by default, and any pixel-diff failure returns no screenshot ID. If `expected_text` is also set, each observation’s single OCR result serves both checks. Pixel stability alone does not confirm text or whether an earlier input took effect. A timeout, cancellation, OCR error, or identity/safety change returns no new screenshot ID; the consumed ID cannot be reused. A background wait keeps other agents out of that app until it returns, while they can still work in other apps in the background; with `background:false` it holds the shared input lock. Read-only capture runs behind a separate gate for each app: a timed-out system call cannot keep the input lock or issue a token, but the single outstanding worker may remain until macOS returns, and another `wait_region` for that app returns busy while it does. If a bounded capture cannot honor the requested deadline, the wait stops instead of using the synchronous private capture fallback.

When the stability engine stops, the error includes `error.region_wait` with the exact `stop_reason` (`timed_out`, `no_progress`, `cycle_detected`, `observation_limit`, or a validation reason), observation and stable-observation counts capped at 1024, and `needs_fresh_observation`. This detail contains no OCR text, pixels, or fingerprints. Existing error codes and retry guidance are unchanged, and a failed wait never issues a new screenshot ID.

```json
{"app":"TextEdit","action":"wait_region","screenshot_id":"fresh-id-from-mac_computer_use","region":{"x":120,"y":240,"width":320,"height":90},"expected_text":"Payment complete","stable_for_ms":500,"timeout_ms":5000,"require_change":true}
```

If the same app has multiple running copies, use the PID shown by `mac_list_apps` (or a prior result) to choose one: `{"app":"TextEdit","action":"screenshot","pid":1234}`. Without `pid`, the existing unique name or bundle ID selection applies. Follow-up actions resolve to the process pinned by the screenshot; you may repeat its `pid`, but a different PID invalidates that screenshot token.

For a background `click` or `double_click` where you want to select the explicit route, pass `method: "sky_click"` with a fresh screenshot ID. This route consumes the exact one-use `mac_computer_use` screenshot ID, targets its captured PID and window through SkyLight, and does not look up an AX element at the click point or move the physical cursor. It requires `background: true`, an unchanged known foreground app, Accessibility and event-post permission, and the required runtime SPI. Protected authentication processes and active Secure Event Input are refused before posting; the route checks Secure Event Input again after the click. If the click itself activates it, the click may already have been posted and the result is unknown. Because this route skips per-control AX lookup, it cannot identify every third-party password field. A field that does not enable Secure Event Input may be indistinguishable, so do not treat a screenshot-coordinate click as password-field detection. This remains an AX-independent fallback for controls whose type is known. This method is separate from `mac_mouse`'s `method: "sky_click"`; the screenshot IDs cannot be exchanged. Posting does not confirm that the app handled the click, so inspect the returned image before continuing.

For screenshot-bound `click`, `double_click`, and `triple_click`, you can pass `modifiers` as a unique list containing any of `cmd`, `shift`, `alt`, and `ctrl`. The same flags are applied to every mouse-down and mouse-up event in the sequence. `triple_click` sends three left-button down/up pairs with click states 1, 2, and 3. `right_click` also accepts this list and applies the same flags to `rightMouseDown` and `rightMouseUp`. `middle_click` also accepts this list and applies the flags to center-button down and up events. `drag` accepts the list and applies the flags to mouse-down, every interpolated drag event, mouse-up, and its best-effort abort release, for both background window-numbered and visible-desktop input. `scroll` also accepts this list and applies the same flags to its single event in both background window-numbered and visible-desktop routing. Other actions do not accept mouse modifiers. `method: "sky_click"` only supports left `click` and `double_click`; it refuses nonempty modifiers before posting and does not support right, middle, or triple clicks. The usual one-use screenshot ID and unverified event-post evidence rules still apply.

```json
{"app":"TextEdit","action":"right_click","screenshot_id":"fresh-id-from-mac_computer_use","x":120,"y":80,"modifiers":["ctrl"]}
```

```json
{"app":"TextEdit","action":"middle_click","screenshot_id":"fresh-id-from-mac_computer_use","x":120,"y":80,"modifiers":["shift"]}
```

```json
{"app":"TextEdit","action":"triple_click","screenshot_id":"fresh-id-from-mac_computer_use","x":120,"y":80,"modifiers":["shift"]}
```

```json
{"app":"TextEdit","action":"scroll","screenshot_id":"fresh-id-from-mac_computer_use","x":120,"y":80,"vertical":-3,"modifiers":["shift"]}
```

For `action: "key"`, optional `repeat` is an exact integer from 1 to 100 (default 1). Omitted or 1 preserves one key down/up pair and does not add a `repeat` field to the native arguments. A larger count creates that many fresh down/up pairs inside the same single MCP action, with the normal cancellation, target, frame, foreground, keyboard-readiness, and Secure Event Input checks before each pair. `repeat` greater than 1 cannot be combined with `hold_ms` or the held multi-key `keys` chord. If a later pair is stopped after earlier events were posted, the result is an unknown outcome; the screenshot ID is consumed and the action is never retried automatically. The operation timeline records only the fixed `key` action, not the key name or repeat count.

For a screenshot-bound left `click` or `key` action, optional `hold_ms` holds the left button or keyboard input for 1–1000 ms; omitting it preserves the existing immediate down/up behavior. For `key`, keep using `key` for one ordinary key, optionally with the existing `modifiers` list. To hold a chord of 2–4 ordinary keys, pass them in order in `keys` and require `hold_ms`; `keys` and `key` cannot appear together. Optional modifiers are pressed in canonical `cmd`, `shift`, `alt`, `ctrl` order, then ordinary keys are pressed in the supplied order. After the bounded hold, ordinary keys are released in reverse order, followed by modifiers in reverse order. Empty/unknown names, duplicate names or physical-key aliases, modifier names in `keys`, and more than four ordinary keys are rejected before events are sent. Text and holding a modifier by itself remain unsupported. Keyboard input still requires `keyboard_ready: true` from a fresh screenshot and Secure Event Input to be off. While held, MacControl repeats cancellation, screenshot-window identity, foreground, curtain, and input-safety checks at intervals no longer than 25 ms, using a monotonic deadline and bounded sleeps. If a check fails after any key-down, it makes a best-effort key-up for every posted key/modifier and reports an unknown outcome; the screenshot ID is consumed, so inspect a fresh screenshot before deciding what to do next. `hold_ms` is rejected for every other action and with `method: "sky_click"`, which does not support held clicks.

```json
{"app":"TextEdit","action":"click","screenshot_id":"fresh-id-from-mac_computer_use","x":120,"y":80,"hold_ms":450}
```

```json
{"app":"TextEdit","action":"key","screenshot_id":"fresh-id-from-mac_computer_use","key":"enter","hold_ms":120}
```

```json
{"app":"TextEdit","action":"key","screenshot_id":"fresh-id-from-mac_computer_use","key":"s","modifiers":["cmd","shift"],"hold_ms":250}
```

```json
{"app":"TextEdit","action":"key","screenshot_id":"fresh-id-from-mac_computer_use","keys":["a","b","c"],"modifiers":["cmd","shift"],"hold_ms":250}
```

`drag` keeps its existing `x`, `y`, `to_x`, and `to_y` endpoints and may add `path` with 1–32 intermediate `{ "x": number, "y": number }` points, in order and in pixels from the exact latest screenshot. Every waypoint must be inside that image; malformed, empty, oversized, non-finite, or out-of-bounds paths are rejected before any event is posted. The server sends one mouse-down, interpolates through each waypoint and the destination while held, and sends one mouse-up. Omitting `path` preserves the existing straight drag. If a check fails after the down event was posted, MacControl makes a best-effort release and reports an unknown outcome; the consumed screenshot ID cannot be replayed. Take a fresh screenshot and inspect before deciding what to do next.

```json
{"app":"TextEdit","action":"drag","screenshot_id":"fresh-id-from-mac_computer_use","x":40,"y":40,"to_x":180,"to_y":100,"path":[{"x":90,"y":40},{"x":120,"y":70}],"modifiers":["shift"]}
```

```json
{"app":"TextEdit","action":"click","screenshot_id":"fresh-id-from-mac_computer_use","x":120,"y":80,"method":"sky_click","background":true}
```

The available actions are `screenshot`, `click`, `double_click`, `triple_click`, `right_click`, `middle_click`, `move`, `drag`, `scroll`, `type`, and `key`. Background mode is the default. If macOS retains only a thumbnail or the app ignores background input, a new screenshot with `background: false` can bring the target forward. Use that mode when the task allows taking over the visible desktop, and keep the same mode for subsequent input.

To opt in to keeping a background window available while covered, pass `keep_alive_when_occluded: true` on an `action: "screenshot"` call with `background: true`; the default is `false`. It arms only after the initial screenshot passes the normal checks at native size and proves that part of the window is visible. The result reports `occlusion_keep_alive.status` (`enabled`, `already_enabled`, `not_armed`, `unavailable`, or `failed`) and may include a reason. This experimental, best-effort option uses a runtime SkyLight SPI and does not guarantee continued rendering across apps or in other Spaces. Cleanup and startup recovery attempt to restore the saved setting when the helper exits or the window closes; if another helper holds the shared lock or process or window identity cannot be verified, recovery waits and retries without blocking that helper. If the app remains alive but WindowServer returns no usable row for its closed window, cleanup remains pending; closing a window alone may not clear the record until metadata returns or the process exits. The prior value is saved immediately after the SkyLight setting changes, so an abrupt helper termination in that small interval can leave notifications disabled with no recovery record. The SPI provides no atomic transaction between changing the setting and saving that record.

```json
{"app":"TextEdit","action":"screenshot","background":true,"keep_alive_when_occluded":true}
```

### `mac_screenshot`

The default display capture returns a JPEG. Naming an `app` in this mode activates it before capture. For a background visual check, pass `app`, `background: true` and the window ref from `mac_window list`. This needs Accessibility and Screen Recording. While the [Screen Curtain](#mac_curtain_status) is active, a display capture without `app` shows the desktop beneath it and pointer input stays paused.

When ScreenCaptureKit reports a reduced frame, the server can try SkyLight for the same window. It checks the window’s identity and full image dimensions before returning coordinates. If Stage Manager supplies only a thumbnail, the screenshot is refused and the error lists what to try: the app’s AX controls first, then `mac_agent_display` if you have turned it on, and last a foreground screenshot, which brings the app to the front. Choose points directly in the returned window image, including on Retina displays.

| Parameter | Type | Notes |
| --- | --- | --- |
| `app` | string | Running app name or bundle ID. Required for a background window capture. |
| `background` | boolean | Capture the target window without activating the app. Default `false`. |
| `capture_method` | string | For background windows, `auto` uses ScreenCaptureKit first. Use `skylight` to request the window image from WindowServer. The result identifies the method that supplied the pixels. |
| `window` | string | AX window ref for background capture when you need a particular window. Get the ref from `mac_window list`. |
| `display` | integer | The `index` of a display in `mac_status` `displays`, which lists the main display first. Default 1. `mac_mouse` then takes positions on that display. |
| `full_resolution` | boolean | Keep every pixel of a Retina display, for reading small text. The image is about four times the data, and `mac_mouse` takes positions in its pixels. Default false. |

### `mac_screenshot_markup`

Accepts the same display or window target as `mac_screenshot`. It returns a PNG with annotations and opaque black redactions applied. Redaction and annotation positions are fractions of the image, from `(0, 0)` at the top-left to `(1, 1)` at the bottom-right. Apple Vision reads the final pixels locally. `recognized_text` holds the OCR lines, including Traditional Chinese and English when supported.

Set `include_ocr_candidates: true` to also return `recognized_text_candidates`. Each candidate includes the recognized text, Vision confidence, source, and a `bounds` rectangle in integer pixels from the top-left of the complete returned image. The rectangle uses that image's pixel dimensions, including Retina pixels. Each candidate repeats the response's `screenshot_id`; `verified` is always false. Candidates come from the final redacted image and are suggestions only: they do not confirm that text or a control is correct and do not authorize an input action. Inspect the image, then use the same fresh `screenshot_id` and visible coordinates if you choose to act. The existing screenshot lifetime and redaction click and drag blocks still apply. This option returns bounds for the full image; it does not crop or enlarge regions.

Set `number_ocr_candidates: true` as well (it requires `include_ocr_candidates: true` and `ocr: true`) to draw one-based badges on the image. Candidates are returned in top-to-bottom, then left-to-right order, with a matching `index` and `marker_bounds`. Badges avoid OCR text boxes, redactions, and other badges. If any badge cannot be placed safely, the marked screenshot fails and issues no usable input token. A click on a badge pixel or a drag crossing a badge is refused before a mouse event is sent. The numbers only help match visible badges to OCR suggestions; they do not verify a control or authorize a click.

Use the returned image directly for the next `mac_mouse` call. Choose a visible point outside all redactions and numbered badges. A drag must also stay clear of these areas along its path.

| Parameter | Type | Notes |
| --- | --- | --- |
| `app`, `background`, `window`, `capture_method` | as above | Select the display or a particular app window as for `mac_screenshot`. |
| `display` | integer | Display index from `mac_status`; default 1. |
| `full_resolution` | boolean | Keep every display pixel. Default false; very large PNG results are refused. |
| `annotations` | array, up to 50 | Optional rectangle and arrow marks. Each item needs `type`, `x1`, `y1`, `x2`, and `y2`; `color` can be `red`, `orange`, `yellow`, `green`, `blue`, or `white`, and `line_width` is 1–32 output pixels (default 4). A rectangle uses the bounding box between its two points; an arrow points from the first to the second. |
| `redactions` | array, up to 50 | Optional opaque black rectangles, each with normalized `x`, `y`, `width`, and `height`. Positive-area rectangles must stay inside the image. |
| `ocr` | boolean | Run local Apple Vision text recognition after drawing and redacting. Default true. Set false to return an empty `recognized_text` array. |
| `include_ocr_candidates` | boolean | Include up to 100 unverified text candidates with pixel bounds and confidence. Default false; requires `ocr: true`. Candidate strings are limited to 512 characters each and 10,000 characters total. |
| `number_ocr_candidates` | boolean | Draw one-based badges and add `index` and `marker_bounds` to candidates. Default false; requires `include_ocr_candidates: true` and `ocr: true`. The call is refused if any badge cannot be placed safely. |

```json
{
  "annotations": [
    {"type": "rectangle", "x1": 0.08, "y1": 0.12, "x2": 0.70, "y2": 0.48, "color": "red"},
    {"type": "arrow", "x1": 0.55, "y1": 0.75, "x2": 0.82, "y2": 0.53, "color": "yellow"}
  ],
  "redactions": [{"x": 0.74, "y": 0.10, "width": 0.18, "height": 0.08}],
  "ocr": true,
  "include_ocr_candidates": true,
  "number_ocr_candidates": true
}
```

The response always includes `recognized_text_candidates`; it is empty unless requested. Every candidate has `text`, `bounds` (`x`, `y`, `width`, and `height` in pixels), `confidence` from 0 to 1, `source: "apple_vision"`, the matching `screenshot_id`, `verified: false`, and `text_truncated`. Only with `number_ocr_candidates` enabled, each item also has a one-based `index` and the badge's pixel `marker_bounds`. Invalid, non-finite, or out-of-image bounds and invalid confidence values are omitted.

Malformed, non-finite, or out-of-bounds regions are rejected before capture. The app's visual editor also opens with **Control-Option-Command-5**; use **Save PNG** or **Copy Image** for the rendered result, or **Copy Text** for local OCR output. The app asks for its own Screen Recording permission on first capture; this is separate from the permission used by MCP capture.

### `mac_request_screen_recording`

Shows the macOS Screen Recording permission prompt. Use it once if `mac_status` reports `"screen_recording": false`, then grant the permission and restart the host app.

### `mac_mouse`

| Parameter | Type | Notes |
| --- | --- | --- |
| `action` | string, required | `move`, `click`, `double_click`, `right_click`, or `drag` |
| `x`, `y` | number, required | Position in the latest screenshot: screen points, or pixels with `full_resolution` |
| `to_x`, `to_y` | number | End position, required for `drag` |
| `app` | string | Use the app that owns the target. |
| `background` | boolean | Target the named app through its latest window capture. |
| `screenshot_id` | string | ID of the exact image used to pick the point. Required for `method: "mouse"`. |
| `method` | string | `auto` prefers an AX press for a background click. `mouse` sends an event to the target process. `sky_click` requests a left click in the window shown by the supplied `screenshot_id`. |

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
| `field` | string | Optional expected AX text-field ref for background input. The field must already have focus in the named app. |
| `background` | boolean | Post text to the named app without using the clipboard. |
| `screenshot_id` | string | For visual background input, use the latest window image showing the selected editor. Omit `field` and `window` in this mode. |
| `key_method` | string | Use `sky_key` with a background window screenshot to request temporary keyboard focus inside the target app. |

```json
{"text": "測試中文 abc", "app": "TextEdit"}
```

The text is pasted: the server puts it on the clipboard, presses Command-V, and then restores your previous clipboard. Pasting works with input methods such as Zhuyin, where simulated key presses would not. If another app changes the clipboard during the paste, the server leaves that change alone. A clipboard over 40 MB, or one that cannot be saved exactly, cancels the input instead of losing your data.

The result reports the target app and its focused window. For foreground input, Command-V posts the paste. Read back the field when you need to confirm its contents.

### `mac_paste_file`

| Parameter | Type | Notes |
| --- | --- | --- |
| `file_path` | string, required | Absolute path to one explicitly selected local `.png` or `.rtf` regular file. Symlinks and non-local volumes are refused. |
| `app` | string, required | Running app that owns the exact latest background window screenshot. |
| `background` | `true`, required | The target is never activated and the tool does not use global keyboard input. |
| `screenshot_id` | string, required | Fresh ID from the latest successful `mac_screenshot` or `mac_screenshot_markup` call with `app` and `background: true`. Display screenshots and `mac_computer_use` IDs are not accepted. |
| `field` | string | Optional current AX ref for a focused, non-password text field in the same window. It can be used together with `screenshot_id`. |

PNG files are limited to 16 MiB and 16,777,216 decoded pixels; RTF files are limited to 4 MiB and 1,000,000 parsed characters. The server checks the screenshot, window identity, foreground, field or visual keyboard responder, permissions, Screen Curtain and Secure Event Input before posting. If AX cannot identify the field, select it with screenshot-guided background input and take a new screenshot before calling this tool without `field`.

```json
{"file_path": "/absolute/path/diagram.png", "app": "TextEdit", "background": true, "screenshot_id": "latest-window-screenshot-id"}
```

The tool saves the current clipboard (up to 40 MB), places only the selected file on it with transient/concealed markers, and posts Command-V to the exact background window. It restores the saved clipboard only when the pasteboard change count is unchanged; newer clipboard contents are left untouched when a change is observed before paste or restoration, and this is reported as `clipboard_change_preserved`. macOS has no atomic clipboard compare-and-swap, so a simultaneous clipboard write in the narrow interval around the system pasteboard write cannot be excluded. The result includes the format and byte count, but not the file path, name, or contents. `event_posted` does not confirm that the app received or handled the paste, and `delivered` is always `unknown`. `verified` is `true` only when the focused field's text or insertion point changed. Inspect the target before retrying an unknown result.

Many apps, including native macOS, Chrome and Electron apps, act on Command-V only while they are in front. When the focused field can be read and did not change, the call fails with `OUTCOME_UNKNOWN` and says so; repeating it does not help. This also applies to `mac_paste_clipboard`.

### `mac_paste_clipboard`

| Parameter | Type | Notes |
| --- | --- | --- |
| `format` | `png` or `rtf`, required | Select exactly which type to read from the current clipboard. Exactly one clipboard item is required. |
| `app` | string, required | Running app that owns the exact latest background window screenshot. |
| `background` | `true`, required | The target is never activated and the tool does not use global keyboard input. |
| `screenshot_id` | string, required | Fresh ID from the latest successful `mac_screenshot` or `mac_screenshot_markup` call with `app` and `background: true`. |
| `field` | string | Optional current AX ref for a focused, non-password text field in the same window. It can be used together with `screenshot_id`. |

The source read requests only the selected pasteboard type from its single item. PNG is limited to 16 MiB and 16,777,216 decoded pixels; RTF is limited to 4 MiB and 1,000,000 parsed characters. The pasteboard change count is checked before and after reading and again before the payload is installed for paste. Missing data, multiple items, invalid content, an oversized payload, or a change during reading stops the operation before paste.

After source validation, the tool saves the existing clipboard so it can restore every format after the paste. This preservation snapshot reads the existing clipboard representations locally; the selected source payload is the only format returned to the paste flow, and no clipboard content is returned to the caller. If the source clipboard changes before the snapshot or before Command-V, the newer contents are left untouched and no event is posted. Once the temporary payload is installed, the existing file-paste checks apply: only an unchanged change count is restored, and a newer clipboard update is preserved. The result includes only the selected format and byte count plus delivery evidence. `event_posted` is not confirmation that the app received or handled the paste.

The source selection, byte validation, and change-count decisions are tested offline with synthetic payloads and fake readers; tests do not access a named or general pasteboard. In a real native macOS text view, a background paste arrived but was ignored. In tests with a local page, Chrome and Electron did not act on it either. Firefox pasted a PNG, and RTF as plain text, when the field had been focused while Firefox was in front.

### `mac_key`

| Parameter | Type | Notes |
| --- | --- | --- |
| `key` | string, required | A character that one key types without modifiers, such as `a`, `7`, `,`, or `/`; or `enter`/`return`, `tab`, `space`, `backspace`, `delete` (forward delete, also `forwarddelete`), `escape`/`esc`, `help`, `home`, `end`, `pageup`, `pagedown`, `left`, `right`, `up`, `down`, `f1`–`f20` |
| `modifiers` | array | Any of `cmd`, `shift`, `alt`, `ctrl` |
| `app` | string | Same as for `mac_type_text` |
| `window` | string | Same as for `mac_type_text` |
| `field` | string | For a background key that uses a text field, require this exact AX field to have focus. |
| `background` | boolean | Post directly to `app`. See [Background input](#background-input). |
| `screenshot_id` | string | For visual background input, bind this key to the window you just inspected. Omit `field` and `window`. |
| `key_method` | string | With a fresh background window screenshot, `sky_key` posts an editing key to the selected editor. It accepts ordinary characters, navigation and editing keys, and optional Shift. Use the existing shortcut path for Command, Option or Control. |

```json
{"key": "n", "modifiers": ["cmd"], "app": "TextEdit"}
{"key": "enter"}
```

Foreground `mac_key` checks the target before posting. `event_posted: true` records the Core Graphics call. It returns `verified: false` because the app's handling of the key is unknown. Use `mac_wait`, an AX read, or a fresh screenshot to check the effect before repeating a key such as Enter.

A character uses the current keyboard layout. For example, `cmd`+`z` uses the key marked Z on AZERTY and Dvorak. On a non-Latin layout, macOS's Latin shortcut layout is used. A digit refers to the top-row key, including on AZERTY. To type literal digits or characters that require a modifier, use `mac_type_text`, or give the base key and the modifier. Media keys are unsupported.

### Background input

With `background: true`, `mac_type_text` and `mac_key` post events to the specified app process. An app can activate itself while handling them. Pass `app` and omit `window`.

- For text and keys without `cmd` or `ctrl`, inspect the target's focused text field, text area, combo box or search field. When it has no focused field, use `mac_find` to locate the intended control and inspect its `actions`. Some address bars expose `press` to enter editing mode. After a background AX press, verify the field and foreground state before typing.
- Text goes in as typed characters, without the clipboard and without the input method, so Chinese and emoji arrive as given.
- For `mac_key`, combinations containing `cmd` or `ctrl` take the app-level path. They require an explicit running `app`, but do not require a focused text field. The server must confirm a different, known app in front; it sends events only to the target process, does not activate it, and does not use global HID. If the foreground app is unknown or is the target, no shortcut is sent. Combinations with only `shift` and/or `alt` stay on the text-field-safe path because `alt` can produce text.
- Process-targeted shortcuts are best-effort. Core Graphics provides no delivery or app-handling acknowledgment, so this path always returns `verified: false`; inspect the app before retrying. For text input and `mac_key` combinations containing only `shift` and/or `alt`, `verified` checks whether read-back showed the text or changed the focused field's text or selection. A key such as `end`, which only scrolls a text area, reports `verified: false`.
- While the [Screen Curtain](#mac_curtain_status) is active, use the existing background keyboard path. Visual input requires a fresh capture with the curtain inactive.
- For a background click, choose a visible point outside redactions and pass the image’s `screenshot_id`. The server posts events to the target process and supplies the window-local point through `CGEventSetWindowLocation`. macOS exports this function without declaring it in the public SDK headers. If it is unavailable, the tool reports that before posting. Some controls accept clicks only when their window is active. After `event_posted: true`, capture the window again to verify the effect and obtain a new ID for the next visual action.

When a custom editor has no accessible text field, click it using its screenshot coordinates. Take another background screenshot, confirm the editor and use its new `screenshot_id` with `mac_type_text` or `mac_key`. The server checks the window and the foreground app before posting keyboard events to the target process. Secure Event Input blocks this mode. Some windows ignore background keys. Verify the text or action in the next image before continuing.

For an editor that requires an active window, request `method: "sky_click"` at the visible control, inspect a new screenshot, then pass its ID and `key_method: "sky_key"` to the keyboard tool. The result reports the route used. `sky_key` requests temporary key-window focus inside the target app through a private macOS interface. For a custom editor whose window is verified but whose key-window status is uncertain, `windowed` sends the event directly to that window's process with its window number. MacControl chooses the route before posting. Read back the result before repeating a click or key that may have taken effect.

For background Accessibility actions, pass `app`, `ref` and `background: true`. The tool checks that the ref belongs to the app and that another known app has the foreground. The `foreground_app_before`, `foreground_app_after` and `foreground_changed` fields describe the observations around the action. `null` means the relevant observation was unavailable. If the target took focus, inspect it before continuing. In this mode `focus` and `raise` are refused.

### Asking before an app is used

The first time an agent reads or operates an app, MacControl asks you. If the agent's client supports MCP elicitation, the question appears in the conversation where the agent works. Otherwise MacControl.app opens a window at the Mac. The choices are the same:

- **Don't Allow**: this agent connection cannot use the app. A new connection asks again, unless the whole screen is always allowed.
- **Allow for This Session**: this agent connection can use it until it ends.
- **Always Allow**: every agent can use it from now on. This choice appears only after you turn on **Offer “Always Allow”** under **App access** in the MacControl window. It is off by default, so every permission ends with the agent's connection. Turning it off removes the apps you always allowed.

In the conversation, the call waits up to 5 minutes. If you close the question, or do not answer it, the call is refused and nothing is sent. **Decline** counts as Don't Allow.

While the question is open, no agent can use the app that shows it, so another agent cannot answer for you. MacControl.app opens its own window instead when:

- the client does not support questions;
- Claude Desktop runs the agent, including in its Code tab. On 2026-12-25 it accepted a question from Claude Code without showing it, so MacControl does not ask there. Claude Code in a terminal is still asked in the conversation;
- the client turns the question down by itself, within 0.7 seconds;
- MacControl cannot tell which app the client runs in, for example under tmux.

A program of your own can show the questions too: see `clients/maccontrol_ask_cli.py`. Show the question in a window of the program itself, or in the terminal it runs in: that is the app MacControl protects while the question is open. If it would appear anywhere else, such as in a web page, do not declare elicitation. The program must leave the answer to a person. MacControl cannot tell who answered. The same holds for its own window: agents cannot answer it through MacControl, but another program that can click your screen can.

With the MacControl window, the call waits up to 8 seconds. Without an answer it returns `PERMISSION_DENIED` and sends nothing; the question stays open for 30 minutes, so the agent can try again after you answer. If you will be away, approve the apps first.

Some calls need the whole screen, which includes every app: display screenshots, recordings, listing the windows of all apps, and pointer input without `app`. Name the app and use `background: true` to be asked for that app only. A foreground `mac_screenshot` captures a display, so it needs the whole screen even with `app`.

The whole screen shows even apps you did not allow, but clicks and typing do not reach those apps. Allowing a terminal, a script editor, or another app that runs commands gives access to everything you can access.

Agents cannot operate MacControl itself: calls that name it are refused, and so are real clicks and keys that would reach its windows. MacControl.app must be running to ask in its own window. Under **App access** in the MacControl window you can answer an open question with the keyboard, see your answers, and choose **Ask Again** to take one back. A managed list there replaces the questions. Your answers are kept in a file that other programs running as you could change, and an answer in the conversation is only as reliable as the client that shows the question. Calls that a pause of agent input refuses do not ask.

### Working while you use the Mac

MacControl.app must be running for this. Agents give way only in the app you use:

| What you do | What agents do |
| --- | --- |
| Type, click, drag, or scroll in an app, or switch to it | Leave that app alone until you have not used it for 5 seconds, or 30 seconds while it stays in front. Other apps are not affected |
| Only move the pointer | Background work continues. Actions that need the real pointer, keyboard, or front app wait |
| Anything on the Mac | Foreground actions wait for 30 seconds without local input; background pastes wait 5 seconds, because they borrow the clipboard |

A refused call returns `BUSY` with the seconds to wait, and sends nothing. Afterwards the agent must observe the app again: older screenshots and refs of that app stop working, and the first action returns `STALE_SCREENSHOT` until then. You do not return control or restart anything. An agent that has already stopped its loop has to be asked to continue.

In a browser the whole app counts, so agents also wait when you use another tab. An action that is already running finishes first, and an action sent within about a quarter of a second of your input can still reach the app. `mac_curtain_enable` and `mac_request_screen_recording` also wait for 30 seconds without local input. If MacControl.app stops responding, agents are refused after 15 seconds; if it is not running, nothing tracks your use and agents do not give way.

Every agent still pauses, until you return control from the menu or at the top of the MacControl window, when you choose **Stop Queued MacControl Input**, when someone uses the Mac while the Screen Curtain is on, when MacControl cannot monitor local input, or when you use the Mac while a Helper from before 0.128.21 is running. Only that last case needs the client restarted.

#### Returning control from a conversation

If you are away from the Mac, an agent can ask you in its conversation whether to end a pause, with `mac_request_control_return`. This is off by default, and no tool can turn it on. To set it up at the Mac:

1. Choose **Stop Queued MacControl Input** in the MacControl menu, so that no agent can take a screenshot with MacControl. The pause does not stop other programs: also quit other agents and anything that shares or records your screen.
2. Turn on **Let me return control from a conversation** under **App access** in the MacControl window.
3. Choose **Show QR Code**, scan it with an authenticator app on your phone, and type the number it shows.

Later, tell the agent that you want to return control. Answer from your phone or another device, not with this Mac's keyboard or mouse, because use within the last minute refuses the return. The question lists **Stay Paused** and **None of These**, then ten numbers. Choose the one your authenticator app shows; when a second question appears, choose the new one. If none matches, for example because you answered late, choose **None of These** for new numbers. A wrong number deletes the secret and turns the feature off until you set it up again, so a program that guesses succeeds once in a hundred times and gets no second try. Your phone and the Mac both need the right time. Never tell the agent the number in a message.

That ends the pause for every connected agent, for 30 minutes; it approves no app. Then every agent pauses again, and an agent can ask you again. If MacControl.app is not running at that time, input is refused all the same, but reading approved apps is not. A Helper from before 0.128.26 that has not updated itself yet refuses input during those 30 minutes. The menu shows the time. To return control without a limit, do it in the MacControl window or menu; if a limited return is still running, choose **Stop Queued MacControl Input** first.

Your answer counts for the pause you were asked about and no later one. After **Stay Paused**, that agent connection cannot ask again during the same pause; otherwise it can ask up to three times, and all agents together up to five times.

It is refused, and everything stays paused, when:

- someone used the keyboard or mouse in the last minute, or the Screen Curtain is on, or the screen is locked;
- the client is not part of a signed desktop app. Every program from the app to the Helper must be signed by the same developer and appear only once, and the Helper's input and output must lead to these programs. This stops ordinary scripts and a second copy of the client that an agent starts to answer for you. It also excludes clients in a terminal and programs of your own;
- the client cannot show questions, or answers within 0.7 seconds by itself;
- a Helper from before 0.128.21 is running, or MacControl.app is not.

After your answer, MacControl.app checks the state of the Mac and the client's signatures again for itself. Each request is in the log below.

The secret is in your login keychain, where macOS lets only MacControl.app read it without asking you; turning the option off deletes it. A program that runs as you can pass itself off as the client by writing MacControl's files, but it still has to guess. These checks do not stop a program that saw the QR code, one that runs as you and replaces MacControl's files and saved secret while the app is not running, or an agent that persuades you to choose a number for it.

#### Which apps agents used

Before a tool reads or operates an app, the Helper adds a line to `~/Library/Logs/MacControl/agent-activity.log`. If it cannot, the call is refused. Each line has the time, agent, tool, action name, app name, bundle ID and process ID, whether it was a read or an operation, whether it ran in the background or in front, and the result, including when the agent gave way to you. It holds no text, window titles, coordinates, or anything you did yourself. Tools that only report MacControl's own state or list running apps are not logged; `mac_request_control_return` is.

Choose **Apps Used by Agents…** in the MacControl menu for a list by app. Requests to return control have their own row. The log keeps five files of up to 5 MB. A Helper built from source writes `agent-activity-development.log` instead, which the window does not show. The log is not protected from other programs that run as you.

### App compatibility

Background capture depends on what WindowServer retains for the selected window. On a 2× display, SkyLight returned a complete 2582 × 1280 image of a 1291 × 640-point WeChat window while another app was in front. In another Stage Manager layout the same window yielded only 268 × 212 pixels. LINE yielded 214 × 222 pixels for a 1065 × 766-point window. MacControl refused both thumbnails as click targets. Background AX search remained available in both apps.

`mac_list_apps` includes apps with Dock icons and accessory apps such as menu-bar utilities. The desktop input tools target running apps with Dock icons by name or bundle ID. Finder, Chrome and LINE expose AX windows. Individual controls vary even between two windows of the same app. If a custom control has no AX action, use its window image for the click and check the next image for the expected change.

On macOS 27.2.1 a background AppKit document window received a screenshot-positioned click, Unicode text across two key events, and one Return in its custom editor. A separate run recorded one `sky_click` in that editor, followed by the exact text and one Return via `windowed`, while the original foreground app kept focus. A nonactivating `NSPanel` received the click and observed the keyboard events in its process, but its editor stayed empty. Check the visible result before trying another key.

In LINE 26.6.0, the chat-list search control was an `AXTextField` labelled `搜尋聊天和訊息`. In WeChat 4.2.1, the search control was an `AXTextArea` labelled `Search`, alongside a separate chat editor. Both accepted a short background `set_value`, allowed an independent readback, and returned to an empty search field after clearing. In the LINE test a 26-character query read back as its first 20 characters. Read the resulting value before repeating an action.

TextEdit has been checked for background text input. For a chat app, confirm the conversation header before sending and look for the outgoing message in that conversation after Enter.

### `mac_prepare_web_accessibility`

Chrome and Electron apps such as Slack and VS Code can build their web accessibility tree on demand. If only the window shell appears, call `mac_prepare_web_accessibility` with a running app name or bundle ID, for example `{"app":"com.google.Chrome","max_depth":5}`. The tool requests accessibility from that app, then returns its tree. The optional `max_depth` has the same range as in `mac_ui_tree`. The `web_accessibility` report records each flag’s status and readback. Look in the tree for the actual control, then use `mac_find` as usual. Ordinary `mac_ui_tree` calls remain read-only. Chrome also supports DOM control through the browser extension. [Browser DOM control](BROWSER_CONTROL.md)

### `mac_ui_tree`

| Parameter | Type | Notes |
| --- | --- | --- |
| `max_depth` | integer, 0 to 8 | How deep to read; default 5 |
| `root` | string | A ref to read below, instead of the focused window |
| `children_offset` | integer | With `root`, read a shallow page of direct children starting at this zero-based index. |
| `app` | string | App to read; default is the frontmost app |

Returns the Accessibility tree of the app's focused window as JSON, with each element's role, title, description, and value, plus the element that has keyboard focus. Use it to find buttons and fields by name instead of by pixel position. It reads at most 200 elements for at most 5 seconds, and cuts each value to 200 characters. Password field values are never included. With `app`, it reads that app without bringing it to the front.

Each actionable element has a `ref` and `actions`. A node with omitted children carries its own `ref` and `more_children`. To reach a sibling past the 200-element budget, pass that node's ref as `root` and set `children_offset` to `0`. Pass the returned `next_offset` with the same root to continue until it is `null`. Read each child ref separately when you need its descendants.

The result says whether the read stopped early:

| Field | Meaning |
| --- | --- |
| `complete` | `true` when everything down to `max_depth` was read. Elements left out only because of `max_depth` do not make it `false`. |
| `truncated` | `true` when the read stopped early |
| `stopped_by` | `element_limit` (200 elements), `time_limit` (5 seconds), `app_not_answering`, or `read_error`. A completed read returns `null`. |
| `elements_read` | How many elements were read |
| `unanswered` | How many elements the app did not answer for within 2 seconds. Each is marked `"unanswered": true`. |

When an app stops answering, as a busy or hung app does, the read stops there instead of waiting on every remaining element. Elements already read are kept. After that point, elements no longer list `actions`, but an element with children left out still has a `ref`, so you can read below it once the app responds again. A ref is the snapshot ID, a dot, and the element's number in that snapshot; the result's `snapshot` field names the snapshot. Every read, including a full `mac_ui_tree`, `mac_find`, `mac_wait`, and `mac_window list`, adds refs to the app's current snapshot: an element read again keeps its ref, and earlier refs keep working until their element goes away. After an app's snapshot has given out 5000 refs, its next read starts a new snapshot and the old refs stop working. Snapshot IDs are random, so a ref kept from before mac-control restarted is refused instead of naming another element. For a large window, read it with a small `max_depth` first, then drill in.

```json
{"app": "TextEdit", "max_depth": 6}
{"app": "Slack", "max_depth": 2}
{"app": "Slack", "root": "p8w2kd.7", "max_depth": 6}
```

### `mac_dialog_inspect`

| Parameter | Type | Notes |
| --- | --- | --- |
| `app` | string, required | The running app that owns the window ref. It is not activated. |
| `owner_window_ref` | string, required | A current `AXWindow` ref from `mac_window list` or `mac_ui_tree` for that app. |
| `include_filenames` | boolean, optional; default `false` | Exact `true` opts into bounded reads of the selected files' names on a stable, owner-verified `open_panel`. Omitted or `false` reads no filenames. |

This read-only inspection checks only the owner window's direct AX children. A same-process direct `AXSheet` is accepted with the current owner/ref checks. A same-process direct `AXWindow` with the `AXDialog` subrole is reported as a dialog. A cross-process direct sheet is accepted only when its `AXParent` compares equal to that exact owner window and its process-start identity is readable and unchanged immediately before and after the parent read; after the second `AXIdentifier` read, the tool re-reads `AXParent` and brackets that read with the same process-start check. The owner process/ref, candidate PID and role, and direct-child list are rechecked for stability. On the one verified candidate surface, the tool reads `AXIdentifier` and re-reads it for stability. Exact `open-panel` and `save-panel` values map to `open_panel` and `save_panel`; a missing, unsupported, or unrecognized value maps to `generic`. These values are observed on some macOS tools, but Apple does not guarantee that applications expose them. A complete stable scan with no direct sheet or dialog returns `none`/`none`/`none`/`false`. A mismatched owner parent or owner/ref process identity, a cross-process start identity that changes around its parent read, multiple surfaces, or any non-sheet direct child from another process returns `unknown` with unknown surface and panel kinds and a null owner match. An unreadable parent or process-start identity, unreadable or timed-out AX data, or a changing owner/candidate PID or role, direct-child list, subrole, or identifier returns `unavailable` with the same unknown kinds and null owner match. The direct-child list is capped at 64 and the read is time-bounded.

The result requires `status`, `surface_kind`, `panel_kind`, `owner_match`, and the filename status/value fields; a found owner-bound surface also includes the existing fixed visual-handoff fields. `panel_kind` describes only the exact identifier value. It does not establish native panel behavior or an action's effect. The tool never returns the raw identifier. With the default input, it performs no filename-related AX reads. With exact `include_filenames:true`, it traverses a bounded tree twice only for a stable `open_panel`, and reads names only from the selected elements: `AXSelectedChildren`, which must be direct children of their parent, and the `AXSelectedRows` of an outline or table, whose other rows are never read. For an `AXList` that reports selected elements, as icon view does, those may be deeper than its direct children. Every element must belong to the panel process or to macOS's own Open and Save panel service, which draws the panel's contents. For each selected element it reads `AXFilename` there or up to two levels inside it; without one, it uses the text of the only `AXTextField` inside, which is the name as the panel shows it, so a hidden extension is missing. A selected icon without either is named by the title of its only titled `AXImage`. A selected row with neither, such as a sidebar folder, is not a file. Two candidates return `unknown`, and a shown name with a slash returns `unavailable`. Unsupported `AXChildren` on a leaf or unsupported `AXSelectedChildren` on an ordinary node is treated as no children or selection on that node; raw read states must still agree across both passes. If the entire tree has no readable selection evidence, the result is `unavailable`. Both passes must agree on the complete tree, selected-node identities and order, and raw filename values; changed evidence returns `unknown`, while a failed read returns `unavailable`. Returned `selected_filenames` are basenames; any path components in an `AXFilename` value are stripped. It reads no other titles, and no descriptions, any other `AXValue` text, file contents, or the filesystem. A Save panel's target filename remains `unsupported`: no generic text field is scanned without a stable public identifier for that exact control. A verified save panel never exposes selected rows as a substitute for its target name. On macOS 27.3 a real Open panel in list view was seen to mark the selection on rows and show the name in a text field; this opt-in read that name correctly in 0.128.33. Icon view returned `unknown` there; 0.128.34 added it and read the name correctly there. Column view selects a folder in every column, so it always returns `unknown`. It does not inspect indirect panels; a separately hosted panel is considered only when it is a direct child and the exact AXParent/process proof succeeds. `none` means only that no directly attached sheet or dialog was found under this exact window. It never activates the app, presses controls, selects files, performs file operations, or reads file contents. The central Screen Curtain policy blocks it during preparing, releasing, and fault phases, as it does other ordinary Accessibility reads.

### `mac_menu_resolve`

| Parameter | Type | Notes |
| --- | --- | --- |
| `app` | string, required | The running app to read, by name or bundle ID. It is not brought forward. |
| `path` | array of 1–16 strings, required | Exact, case-sensitive labels from a menu bar item through the target item. Each label is 1–200 characters. |
| `open_submenus` | boolean, optional; default `false` | Opt into opening intermediate submenu levels. The named app must already be frontmost; this changes the visible desktop and never activates the app or presses the final path item. |
| `press_target` | boolean, optional; default `false` | Opt into AXPress on the final target only after fresh full-path re-resolution proves it is an `AXMenuItem`, complete child enumeration has no `AXMenu` child, and AXPress is available. Requires the exact app already frontmost with the same PID/process start and focused window; this changes the visible desktop and never activates the app. |

By default, resolves one menu level at a time from the app's `AXMenuBar`, matching only complete direct-child lists. It understands the common `AXMenuBar → AXMenuBarItem → AXMenu → AXMenuItem` shape and treats a unique `AXMenu` as a transparent submenu container. Duplicate labels, multiple containers, mixed container/direct-item structures, unreadable children, or changed process/tree snapshots fail closed. With `open_submenus:true`, it may AXPress only a uniquely resolved intermediate menu item that exposes exactly one `AXMenu` child with a complete, empty child list, and whose AXPress action is available. It re-reads the menu bar and re-resolves the next prefix after every press, checking the same process, focused window, and foreground app before continuing. The named app must already be frontmost; the tool never activates it and never presses the final path item. It refuses to press an already-exposed submenu, which could otherwise toggle it closed. This opt-in changes the visible desktop; background-only submenu opening is not supported. If the app does not expose enough AX structure to prove the submenu, opening is refused; use a fresh screenshot and the visual route instead.

With `press_target:true`, the tool may AXPress the final item only when a fresh `AXMenuBar` read resolves every path component to the same component, role, and AX identity, the registry snapshot and `target_ref` still match, the final role is exactly `AXMenuItem`, its complete direct children contain no `AXMenu`, and AXPress is available. Before and after dispatch it checks cancellation, the same process/start, foreground app, focused window, unlocked session, Accessibility access, and Screen Curtain state. The named app must already be frontmost; the tool never activates it. A failed preflight reports `delivered:false`. After `target_press_attempted` becomes true, any AXPress error or safety-check failure returns `OUTCOME_UNKNOWN`; inspect the app and do not retry blindly. If combined with `open_submenus:true`, `submenu_press_attempts`/`submenu_press_acknowledged` remain separate from `target_press_attempted`/`target_press_acknowledged`. `target_press_acknowledged` means only that `AXUIElementPerformAction` returned success. `final_leaf_activated` remains `false` because the app-level effect is not verified. A menu closing after the leaf action is allowed; the tool does not require the old path to remain open afterward.

The result includes the resolved path, a `target_ref`, and the registry `snapshot`; the ref names the element observed in this resolution and does not guarantee the menu structure remains unchanged later. `submenu_press_attempts` records intermediate components whose AXPress call began, and `submenu_press_acknowledged` records calls that returned success. The final target fields report its AXPress attempt and acknowledgment separately. None proves the app handled the action. If any AXPress was attempted but its result or safety state is uncertain, the result is `OUTCOME_UNKNOWN`; inspect the app before retrying. If the UI has changed or AX cannot resolve the menu, take a fresh screenshot and use `mac_computer_use` visual mouse/keyboard input to relocate it. Never reuse an old ref or coordinate, and do not treat a press attempt or acknowledgment as application-level success. `final_leaf_activated` stays false to mark that the app effect was not verified.

To perform a separate Accessibility action, pass `target_ref` to `mac_ax_action` with the same `app`; that call independently checks whether the ref is current and supports the requested action. Calls that omit both `open_submenus` and `press_target`, or set both to `false`, remain read-only.

```json
{"app": "com.apple.TextEdit", "path": ["File", "Export"]}
{"app": "com.apple.TextEdit", "path": ["File", "Export", "PDF…"], "open_submenus": true}
```

The synthetic local menu fixture is opt-in; default CI does not launch a desktop app. After compiling `MenuPathAXIntegration`, run `MACCONTROL_RUN_MENU_PATH_AX_INTEGRATION=1 python3 -B tests/test_menu_path_ax_integration.py .build/menu-path-ax-integration`. When a sibling `mac-control-mcp` binary is present, the fixture also calls read-only `mac_menu_resolve` against its synthetic menu app and checks the exact PID and `File → Export` path without pressing the item. The server process and fixture runner have separate Accessibility trust checks. In MCP mode, the server must pass its Accessibility, unlocked-screen, and Screen Curtain preflight before any synthetic child starts; the fixture runner also needs trust for its direct AX checks, but server trust alone is sufficient for the MCP path. If the server is absent, the legacy direct resolver path instead requires trust in the fixture runner. The runner never prompts for or changes permissions. The fixture checks that the frontmost app remains unchanged and always reaps its child and server.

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
- `read_error` means window discovery or an element read was incomplete.
- `match_limit` means the requested match count was reached with elements still to inspect. A depth-limited search can also return `complete: false` with `stopped_by: null`.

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

Checks about four times a second, looking up the app's windows each time, so a dialog that opens in a new window is found. With `present`, returns the matches with refs as soon as one appears. With `absent`, it returns only once a full search finds nothing. If time runs out, it fails with `TIMEOUT`, or with `APP_UNRESPONSIVE` when the app did not answer during the last check, since then nothing is known about the element. If other agents kept the app busy the whole time, so that it was never checked, it fails with `BUSY`. While you have control it fails at once with `SETUP_PROBLEM`. Use it after an action, for example to wait for a sheet to open or for a progress indicator to go away, instead of reading `mac_ui_tree` repeatedly.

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

`list` checks the focused window, main window and Accessibility window list. When they yield no windows, it also checks the app’s direct AX children. Each result includes the app, title, `frame` in screen points, `minimized`, `main`, `focused` and `ref`. With no `app`, it enumerates regular apps with Dock icons. `truncated` marks the 100-window cap. If `complete` is false, check `stopped_by` and `failed_apps` before interpreting a partial or empty list.

`focus` restores a minimized window, raises it, and brings its app to the front. `move` and `resize` return the window with `as_requested`, which is `false` when the app placed or sized it differently, for example to keep it on screen. A window whose size is fixed is refused with `ACTION_UNSUPPORTED`. `minimize` and `restore` send nothing when the window is already in that state. With Stage Manager on, macOS can ignore them; the tool then reports `OUTCOME_UNKNOWN`.

```json
{"action": "list", "app": "TextEdit"}
{"action": "move", "window": "m4c7tj.2", "x": 0, "y": 25}
{"action": "resize", "app": "TextEdit", "width": 900, "height": 700}
```

### `mac_agent_display`

Experimental, and off until you turn on **Allow Moving Windows to an Agent Display** in the MacControl menu. It moves one window to a virtual display so that it can be captured in full, then puts it back. The window leaves your desktop in the meantime. Verified on macOS 27.3 with a single display, including a window that started as a Stage Manager thumbnail; several displays have not been tested.

| `action` | Required | Notes |
| --- | --- | --- |
| `list` | None | Lists the saved restore records |
| `move` | `bundle_id`, `pid`, `window_id` | Take all three from one fresh `mac_window` list or `mac_computer_use` screenshot. A Stage Manager thumbnail cannot be captured, so use the list for it, then read the app with `mac_find` or `mac_ui_tree` before the move: the list alone does not count as a fresh observation. Returns a `record_id` |
| `restore` | `record_id` | Returns the window to its original place |

Every move or restore invalidates earlier screenshot IDs, so take a new screenshot afterwards. If a window is left behind, choose **Restore Parked Windows…** in the MacControl menu. That needs control to be with MacControl; if you have taken control, return it first.

### `mac_ax_action`

| Parameter | Type | Notes |
| --- | --- | --- |
| `ref` | string, required | A current ref from `mac_ui_tree`, `mac_find`, `mac_wait`, or `mac_menu_resolve` for the same app |
| `action` | string, required | `press`, `show_menu`, `increment`, `decrement`, `confirm`, `cancel`, `raise`, `scroll_to_visible`, `set_value`, `focus`, `select`, `deselect`, `expand`, `collapse`, `check`, or `uncheck` |
| `value` | string, up to 2000 characters | The text for `set_value`; not allowed with other actions |
| `app` | string | If given, must be the ref's app; required with `background: true` |
| `background` | boolean | Set `true` to require a different known app in front. This requires a matching `app` and excludes `focus` and `raise`. When omitted, ordinary actions with a named `app` use AX directly and report the foreground before and after, including when the target is already in front. |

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

### `mac_ax_select_text`

Select one exact occurrence in an editable native text field, or place a caret immediately before or after it. This changes only the field's selection; it does not type, set the field value, or move focus.

| Parameter | Type | Notes |
| --- | --- | --- |
| `app` | string, required | Running app that owns the ref. |
| `ref` | string, required | Current text-field ref from `mac_ui_tree`, `mac_find`, or `mac_wait`. |
| `expected_full_text` | string, required | Exact full `AXValue` observed for the field; maximum 100,000 UTF-16 units. |
| `target` | string, required | Non-empty literal occurrence; maximum 2,000 UTF-16 units. |
| `prefix`, `suffix` | string | Optional exact context immediately before or after `target`; each up to 2,000 UTF-16 units. |
| `placement` | `select`, `before`, or `after` | Select the target, or set a zero-length range at either edge. Default `select`. |

Matching is literal and does not normalize composed and decomposed Unicode. When the target repeats, provide enough immediate prefix or suffix context to leave exactly one match. The resolver rejects missing, ambiguous, stale, and composed-character-splitting ranges. It caps matching at 10,000,000 UTF-16 comparison units; a large field with long match/context strings can be refused with `INVALID_ARGS`.

The ref must still identify the same enabled editable text field in the named process. The field must already be the app's focused AX element, be non-password, expose settable `AXValue` and `AXSelectedTextRange`, and still have exactly `expected_full_text`. The tool checks those conditions just before setting the UTF-16 range, then independently reads back the range and checks the field state again. It never returns or logs the field value, target, or context.

```json
{"app":"TextEdit","ref":"k3f9q2.12","expected_full_text":"Draft: keep this. Replace this. Done.","target":"this","prefix":"Replace ","placement":"select"}
{"app":"TextEdit","ref":"k3f9q2.12","expected_full_text":"Draft: keep this. Replace this. Done.","target":"this","prefix":"Replace ","placement":"after"}
```

On success, `delivered` means AX accepted the range, and `verified` means the independent read-back matched while the original field text, ref, process, focus, and password status still matched. `range_utf16` contains only the range location and length. If the set succeeded but read-back or a post-check fails, the error reports `OUTCOME_UNKNOWN` with `delivered: true`; inspect the field before retrying.

Accessibility has no atomic compare-and-set for `AXValue` and `AXSelectedTextRange`. A user or app can still change the field in the small interval between the final pre-set read and AX's setter. The post-check catches observable changes, but this operation cannot guarantee an atomic selection against that race.

### `mac_curtain_status`

Reports the local Screen Curtain: `state`, `native_screen_locked`, `display_count`, and a `message` that says why agents are paused, if they are. It takes no parameters and changes nothing.

After an upgrade, reopen the updated MacControl.app so it can restore the previous curtain state and publish it to the Helper. While an older copy of the menu bar app is still running, a new Helper can report `fault` and pause input until the updated app takes over.

The Screen Curtain is a black cover that MacControl.app puts over every display, so people near the Mac do not see what the agent is doing. `mac_curtain_enable` can ask the already-running app to cover the displays; it does not launch the app and returns success only after full coverage is verified while macOS is unlocked. No tool can uncover the displays. The person at the Mac restores them by holding Esc for 2 seconds, as the black screen says, or with Control-Command-B. The curtain is a visual cover, not the macOS lock screen, and does not stop someone at the Mac from using it. macOS shows some of its own prompts, such as permission requests, above the curtain.

| `state` | What agents can do |
| --- | --- |
| `off` | Everything, as without a curtain |
| `active` | Read and act through Accessibility: `mac_ui_tree`, `mac_find`, `mac_wait`, `mac_ax_action`, `mac_ax_select_text`, and `mac_window` `list`. `mac_screenshot` without `app` shows the desktop beneath the curtain, and `mac_type_text` and `mac_key` work with `background`. Recording, mouse, scroll, other keyboard input, and window changes fail with `ACTION_UNSUPPORTED` |
| `preparing`, `releasing` | Nothing but `mac_status` and `mac_curtain_status`, while the curtain is being put up or taken down. Other tools fail with `SETUP_PROBLEM` |
| `fault` | The same, until the person at the Mac holds Esc or presses the shortcut again. This also covers a curtain the server cannot confirm: MacControl.app has stopped updating it, its panels do not cover every display, or panels still show while the curtain is recorded as off |

Covering the displays with the shortcut does not pause agents. Any other key, the mouse, or restoring the displays hands control to you, and agents stay paused until you return control from the MacControl menu or at the top of its window. Press the keys within about a second; a slower press pauses agents too.

With **Lock the Mac When Someone Uses It** on in the MacControl menu, the black screen shows no hint and holding Esc does not restore the displays. Any keyboard or mouse input at the Mac while the curtain is active, other than its shortcut and the modifier keys, locks the Mac within about half a second, as Control-Command-Q does. That first key or click still reaches the app behind the curtain. Unlocking it then restores the displays, since the person who unlocked it is you. Input from another program that posts keyboard or mouse events also counts, while agents' background input does not. If the Mac does not lock within 3 seconds, the curtain stays and agents pause. The setting is off by default.

A recording that is running when the curtain goes up can still be stopped, but its file is not returned. While macOS is locked, the curtain stays hidden behind the lock screen, and the lock's own limits apply.

### `mac_curtain_enable`

Asks the already-running MacControl.app to activate the Screen Curtain. It takes no parameters and returns only after the app's panels are verified to cover every display. The request fails if MacControl.app is not running, the user has taken control, the native session is locked, or full coverage cannot be confirmed. It is one-way: hold Esc for 2 seconds or press Control-Command-B at the Mac to uncover the displays.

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
| `refresh` | Take a new `mac_screenshot` or `mac_ui_tree`; for a menu target, resolve the exact path again with `mac_menu_resolve` | `STALE_SCREENSHOT`, `STALE_REF` |
| `safe` | The same call can be repeated | `FOCUS_LOST`, `APP_UNRESPONSIVE`, `BUSY`, `INTERNAL`, `TIMEOUT` |
| `user` | The user must act: grant a permission, unlock the Mac, or fix the setup | `PERMISSION_DENIED`, `SCREEN_LOCKED`, `SETUP_PROBLEM`, `CLIPBOARD_UNSAFE` |
| `check` | The action may have happened, or reached the app without the expected result; look before repeating it | `OUTCOME_UNKNOWN` |

## Cancelling a call

Calls run one at a time, in the order they arrive, so two input actions never interleave. Each client starts its own server, so when several clients, such as Claude Code and Codex, are connected at once, their servers also take turns: an input call waits up to 10 seconds while another server sends input, then fails with `BUSY` without sending anything. While you have control, it does not wait: it fails with `SETUP_PROBLEM` right away. Reading tools do not wait. When the client cancels a call, for example because you stopped the agent, the server stops it and sends no result:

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
| `The screen is locked` | Input is refused while the Mac is locked or another user is on the display, because it would go to the login window. Unlock the Mac, then ask the agent to continue. Background window screenshots are refused too. A whole-display screenshot still works but shows only the lock screen. |
| `Could not determine which app has focus` | Accessibility could not report the focused app. Check the Accessibility permission. |
| `Call mac_screenshot before mac_mouse` or coordinates rejected | Take a screenshot first, and use coordinates from that image. |
| `… was not steadily in front for the last mac_screenshot`, `… window moved, resized, or changed`, or `… is not over …` | Nothing was clicked. Take a new screenshot with the same `app`, then click using its coordinates. |
| `Unknown or expired ref`, `Expired ref … was replaced by snapshot …`, `… no longer exists or has changed`, `… the user used the app after this ref was read`, or `… has quit or relaunched since mac_ui_tree` | Nothing was sent. Read `mac_ui_tree` again, or resolve the exact menu path again with `mac_menu_resolve`, then use a fresh ref. |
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
