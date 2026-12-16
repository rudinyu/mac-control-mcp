# Browser DOM control

MacControl adds `mac_browser_tabs`, `mac_browser_snapshot`, `mac_browser_action`, `mac_browser_navigate`, `mac_browser_download`, and `mac_browser_download_status` for Chrome, Firefox, and Safari. These tools use a browser extension as a separate control source from macOS Accessibility.

## Chrome and Firefox setup

Create a package at a path you will keep in place:

```sh
sh scripts/package-browser-extensions.sh /absolute/path/to/mac-control-browser-package
```

Load `chrome/` as an unpacked extension from `chrome://extensions`, or load `firefox/manifest.json` as a temporary add-on from `about:debugging`. Then install the matching Native Messaging host manifest from `native-host/` into:

- Chrome: `com.openai.maccontrol.browser.chrome.json` in `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`
- Firefox: `com.openai.maccontrol.browser.firefox.json` in `~/Library/Application Support/Mozilla/NativeMessagingHosts/`

The host manifest points to the native host executable in the package directory, so keep that directory at the same path. If `MacControl.app` has already been built, the package manifest points to the signed browser-host executable inside the bundled `MacControlHelper.app`. MacControl also copies that signed helper to `~/Library/Application Support/MacControl/MacControlHelper.app` for its independent macOS permissions.

Open a normal HTTP or HTTPS page and click the extension button. Grant that site and connect MacControl. The extension asks for only the current site’s optional host permission. `activeTab` is used to identify the page after the toolbar click; it does not grant unattended MCP access by itself. Repeat for each site. Browser settings, internal browser pages, and file URLs are not controllable.

## Safari setup

The package script uses Apple’s Safari Web Extension packager to generate an Xcode project. To compile the generated wrapper and app extension without signing or installing them:

```sh
BUILD_SAFARI_PROJECT=1 sh scripts/package-browser-extensions.sh /absolute/path/to/new-package
```

The Safari app and app extension use the shared group `group.tw.com.eaman.MacControlBrowser`. That identifier must be registered for the signing team; change it consistently in `Sources/Shared/BrowserNativeWire.swift`, `App/Helper.entitlements`, and `BrowserExtension/safari/AppGroup.entitlements` if the team uses another group. Safari’s native app extension long-polls the App Group socket and relays bounded requests to its background script. Both the bundled helper and its signed copy in Application Support carry the same group entitlement. Safari still requires the user to enable the extension and grant site access in Safari’s extension controls.

The Helper opens the Safari App Group connection on the first browser tool call with `browser: "safari"`. Use the signed MacControlHelper installed by MacControl for Safari. Live access with a signed, enabled Safari extension and a Helper with the matching App Group entitlement still needs verification.

## Use

```json
{"browser":"chrome"}
```

Call `mac_browser_tabs` first, then pass a returned `tab_id` to `mac_browser_snapshot`. The snapshot returns up to 100 visible semantic controls with short labels and ephemeral refs. Password fields and all form values are omitted. A top-level editor explicitly marked `contenteditable="true"` or `contenteditable="plaintext-only"` appears as a textbox only when it has an external `aria-label` or `title`; snapshot labels and ref fingerprints never read its draft text. Tab and snapshot URLs keep their origin and path, while query strings and fragments are redacted by default. Refs stay in the extension’s isolated world, and each new snapshot invalidates refs from the previous snapshot. Before acting, the extension checks that the target is still visible and connected, still has the same role, tag, accessible label, type and enabled state, and is still suitable for the requested action. Take a fresh snapshot after page changes.

`mac_browser_action` accepts `click`, `fill_text`, `check`, `uncheck`, `select_option`, and `scroll_into_view`. It never accepts JavaScript or selectors. `fill_text` supports non-password text fields and the labelled top-level contenteditable editors described above. It replaces an editor’s contents with plain text and emits `input` and `change`; existing markup is not preserved. Disabled, `aria-disabled="true"`, `aria-readonly="true"`, unsupported editor values, and stale refs are rejected. The response contains only dispatch and boolean verification status, never field or draft contents. Clicks may submit forms or trigger other page actions; ask the user before consequential actions.

If a current snapshot ref targets `input[type=file]`, `click` is refused before dispatch and returns `delivered:false`, `outcome_unknown:false`, `verified:false`, and the fixed `fallback:"computer_use_visual"`. Take a fresh `mac_computer_use` screenshot of the browser, then use its screenshot-anchored visual UI to open the native file chooser and select only the user-designated file. On a later snapshot, a file input may include the optional exact boolean `file_selected`; `true` means only that its file list is non-empty. Older extensions may omit it. The snapshot does not return a file count, name, path, MIME type, size, bytes, or contents, and this state does not prove that the page uploaded or a receiver got the file. The browser-to-native-chooser-to-receiver flow and receiver-hash acceptance remain incomplete.

`mac_browser_navigate` changes the URL of one existing tab identified by `browser` and `tab_id`; it never creates a tab and never reads page content. The current page and destination origin must both already have site permission in the extension. It does not request permission. The destination must be an absolute HTTP or HTTPS URL without username or password credentials, at most 4,096 Unicode characters. Navigation can replace the page and its unsaved state. The returned URL omits its query and fragment. `delivered: true` only acknowledges the browser's `tabs.update` call; `verified` remains false because page loading is not checked. If `outcome_unknown` is true, inspect the current tab or take a fresh snapshot before deciding whether to retry. Cancelling after dispatch produces no tool result under MCP cancellation semantics, so inspect the tab before retrying. A later snapshot rechecks the redirected page's current site permission and will not expose DOM from an unapproved origin.

`mac_browser_download` starts a direct download from one existing `tab_id`. The current page and download destination origin must already be granted in the extension, and the optional **Enable browser download tracking** button in the Chrome or Firefox popup must have granted the `downloads` permission. The tool never requests permissions. It calls the browser download API with only the URL, so the browser profile supplies cookies and applies its normal downloads folder, filename conflict handling, and save-dialog preferences. Callers cannot set a filename, path, headers, or body. Results never include a URL, query, fragment, filename, local path, or file contents. A successful start returns an opaque `download_ref`; `mac_browser_download_status` uses that ref with the same browser and tab to report in-progress, complete, interrupted, or cancelled state and byte counts when known. Refs are held in an ephemeral session-only set of at most 32 entries for up to 30 minutes; status rechecks current, source, and destination site permission and the optional downloads permission. Status is read-only and never opens, cancels, removes, or reads a file. The fixed `browser_default_downloads` result label does not reveal or confirm a particular file path. Safari does not support download tracking in this increment. If starting a download or saving its reference has an unknown outcome, check the browser's download manager before retrying. MCP cancellation after dispatch suppresses the result, so inspect the manager before retrying in that case too.

For a bounded body-content read, set `include_content: true`. A page may return `next_content_cursor` when its 40-item, 6,000-character, or 500-candidate page limit leaves more visible content to scan. Pass that opaque value with `include_content: true` on the next snapshot of the same tab. A cursor is single-use, expires after 30 seconds, and is bound to the extension’s isolated document, exact page URL, fixed content query version, and DOM mutation epoch; current site authorization is checked again on every page. Reuse, malformed or expired cursors, navigation, a revoked site permission, or any observed DOM mutation fail closed and require a new snapshot. No scrolling occurs, and cursor state stores positions and metadata only, never page text. Each item still has a hard 400-character cap; text beyond that cap is not available through continuation. If mutation tracking or secure token generation is unavailable, content can be returned with `content_truncated: true` and no cursor. Other safety scan limits can also truncate content without a cursor.

Action results include `delivered`, `outcome_unknown`, and `verified`. If `outcome_unknown` is true, `delivered` is null: the action may have reached the page, but no reply arrived. Take a fresh snapshot and inspect the current page before retrying, to avoid repeating a click or submission. A known pre-dispatch failure reports `delivered: false` and `outcome_unknown: false`. Click delivery is not proof of the page’s result; read a fresh snapshot to confirm. Multiple MacControl MCP processes share the active owner through a private per-user Unix socket. Secondary processes proxy browser requests to that owner, which retains the native-host and Safari bridge sockets and serializes browser stream access. Cancelling a proxied request closes that request’s connection and cancels the owner’s wait; an aborted Chrome or Firefox stream is retired before it can be reused. The extension reports `connected` only after the native-host handshake succeeds. Safari reports connected after a successful poll response, and returns to a disconnected state when polling fails.
