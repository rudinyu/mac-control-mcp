import json
import pathlib
import plistlib
import re
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent
EXTENSION = ROOT / "BrowserExtension"


class BrowserExtensionTests(unittest.TestCase):
    def test_manifests_reference_packaged_files_and_optional_site_access(self):
        for browser in ("chrome", "firefox", "safari"):
            with self.subTest(browser=browser):
                manifest = json.loads((EXTENSION / browser / "manifest.json").read_text(encoding="utf-8"))
                background = manifest["background"]
                scripts = background.get("scripts", [])
                if "service_worker" in background:
                    scripts.append(background["service_worker"])
                for script in scripts:
                    browser_script = EXTENSION / browser / script
                    shared_script = EXTENSION / script
                    self.assertTrue(browser_script.is_file() or shared_script.is_file(),
                                    f"{browser}: missing {script}")
                action = manifest.get("action", manifest.get("browser_action"))
                self.assertTrue((EXTENSION / action["default_popup"]).is_file())
                self.assertNotIn("content_scripts", manifest)
                self.assertNotIn("host_permissions", manifest)
                self.assertIn("activeTab", manifest.get("permissions", []))
                if browser == "chrome":
                    self.assertIn("storage", manifest.get("permissions", []))
                    self.assertIn("downloads", manifest.get("optional_permissions", []))
                elif browser == "firefox":
                    self.assertIn("downloads", manifest.get("optional_permissions", []))
                    self.assertIn("storage", manifest.get("permissions", []))
                else:
                    self.assertNotIn("downloads", manifest.get("permissions", []))
                    self.assertNotIn("downloads", manifest.get("optional_permissions", []))
                if browser in {"chrome", "safari"}:
                    self.assertIn("scripting", manifest.get("permissions", []))

    def test_native_messaging_and_per_site_permissions_are_browser_specific(self):
        chrome = json.loads((EXTENSION / "chrome/manifest.json").read_text(encoding="utf-8"))
        firefox = json.loads((EXTENSION / "firefox/manifest.json").read_text(encoding="utf-8"))
        safari = json.loads((EXTENSION / "safari/manifest.json").read_text(encoding="utf-8"))
        self.assertIn("nativeMessaging", chrome["optional_permissions"])
        self.assertEqual(set(chrome["optional_host_permissions"]), {"http://*/*", "https://*/*"})
        self.assertIn("nativeMessaging", firefox["optional_permissions"])
        self.assertIn("http://*/*", firefox["optional_permissions"])
        self.assertIn("https://*/*", firefox["optional_permissions"])
        self.assertIn("downloads", chrome["optional_permissions"])
        self.assertIn("downloads", firefox["optional_permissions"])
        self.assertIn("storage", chrome["permissions"])
        # Firefox cannot match a port, so the extension itself keeps the exact sites that the user chose.
        self.assertIn("storage", firefox["permissions"])
        self.assertNotIn("downloads", safari.get("permissions", []))
        self.assertNotIn("downloads", safari.get("optional_permissions", []))
        self.assertIn("nativeMessaging", safari["permissions"])
        self.assertEqual(set(safari["optional_host_permissions"]), {"http://*/*", "https://*/*"})
        safari_popup = (EXTENSION / "popup/popup-safari.js").read_text(encoding="utf-8")
        self.assertIn("api.permissions.request({ origins: [pattern] })", safari_popup)
        self.assertEqual(firefox["browser_specific_settings"]["gecko"]["id"],
                         "maccontrol-browser@openai.example")

    def test_download_permission_is_separate_user_opt_in_and_safari_is_unsupported(self):
        popup = (EXTENSION / "popup.js").read_text(encoding="utf-8")
        safari_popup = (EXTENSION / "popup/popup-safari.js").read_text(encoding="utf-8")
        html = (EXTENSION / "popup/popup.html").read_text(encoding="utf-8")
        self.assertIn('id="download-permission"', html)
        self.assertIn('id="download-status"', html)
        self.assertIn('call(api.permissions, "request", { permissions: ["downloads"] })', popup)
        self.assertNotIn('request({ permissions: ["downloads"], origins:', popup)
        self.assertIn('Download tracking unsupported in Safari', safari_popup)
        self.assertIn('Chrome and Firefox only', safari_popup)

    def test_download_flow_has_bounded_opaque_tracking_and_never_returns_file_details(self):
        core = (EXTENSION / "shared/background-core.js").read_text(encoding="utf-8")
        swift = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        mac_control = (ROOT / "Sources/MacControl/MacControl.swift").read_text(encoding="utf-8")
        self.assertIn('request.command === "download"', core)
        self.assertIn('request.command === "download_status"', core)
        self.assertIn('call(api.downloads, "download", { url: destination })', core)
        self.assertIn('call(api.downloads, "search", { id: entry.download_id })', core)
        self.assertIn('const maximumDownloadRefs = 32', core)
        self.assertIn('const downloadRefLifetimeMs = 30 * 60 * 1000', core)
        self.assertIn('const downloadEntriesKey = "maccontrolDownloadRefsV1"', core)
        self.assertIn('api.storage?.session', core)
        self.assertIn('source_origin: sourceOrigin', core)
        self.assertIn('destination_origin: destinationOrigin', core)
        self.assertIn('!await hasSitePermission(destination)', core)
        self.assertIn('downloadsStillGranted = await downloadPermissionGranted()', core)
        self.assertIn('downloadRef: null, delivered: null, outcomeUnknown: true', core)
        self.assertIn('destination: downloadDestinationLabel', core)
        self.assertNotIn('api.downloads.cancel(', core)
        self.assertNotIn('api.downloads.erase(', core)
        self.assertNotIn('api.downloads.open(', core)
        self.assertIn('"name": "mac_browser_download"', swift)
        self.assertIn('"name": "mac_browser_download_status"', swift)
        self.assertIn('"command": "download", "tab_id": tabID, "url": destinationURL', swift)
        self.assertIn('"command": "download_status", "tab_id": tabID, "download_ref": downloadRef', swift)
        self.assertIn('"mac_browser_download"', mac_control)
        self.assertIn('"mac_browser_download_status"', mac_control)
        self.assertIn('Safari download tracking is unsupported', swift)

    def test_native_host_connection_name_manifest_name_and_filename_match(self):
        core = (EXTENSION / "shared/background-core.js").read_text(encoding="utf-8")
        package = (ROOT / "scripts/package-browser-extensions.sh").read_text(encoding="utf-8")
        declared = dict(re.findall(r'(chrome|firefox):\s*"([^"]+)"', core))
        self.assertEqual(declared, {
            "chrome": "com.openai.maccontrol.browser.chrome",
            "firefox": "com.openai.maccontrol.browser.firefox",
        })
        self.assertIn("connectNative(hostNames[browserName])", core)
        for browser, host_name in declared.items():
            with self.subTest(browser=browser):
                self.assertIn(f'$out/native-host/{host_name}.json', package)
                self.assertIn(f'"name": "{host_name}"', package)
        self.assertIn('cp "$project_dir/BrowserExtension/firefox/background.js" "$out/firefox/background.js"', package)

    def test_browser_actions_share_input_lock_and_check_cancellation_before_dispatch(self):
        mac_control = (ROOT / "Sources/MacControl/MacControl.swift").read_text(encoding="utf-8")
        browser_control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        wire = (ROOT / "Sources/Shared/BrowserNativeWire.swift").read_text(encoding="utf-8")
        input_tools = re.search(r'private let inputTools: Set<String> = \[(.*?)\]', mac_control)
        self.assertIsNotNone(input_tools)
        self.assertIn('"mac_browser_action"', input_tools.group(1))
        self.assertIn('"mac_browser_navigate"', input_tools.group(1))
        self.assertIn('"mac_browser_download"', input_tools.group(1))
        self.assertNotIn('"mac_browser_download_status"', input_tools.group(1), "status reads must remain read-only")
        self.assertIn("let requestCancellation = BrowserRequestAccess.cancellation(following: cancellation, isAllowed: isStillAllowed)", browser_control)
        self.assertIn("browserRequestMayChangeState(payload) || isStillAllowed() else {", browser_control)
        self.assertIn("if sent { retire(peer, browser: browser) }", browser_control)
        self.assertIn('if name == "mac_browser_action" || name == "mac_browser_navigate" || name == "mac_browser_download" { try cancellation.check() }', browser_control)
        self.assertIn('try cancellation?.check()', browser_control)
        self.assertIn('if mayChangeState { dispatched = true }', browser_control)
        self.assertIn('if sent && command != "diagnostics_ping" { retire(peer, browser: browser) }', browser_control)
        self.assertIn('catch BrowserNativeResponseChannelError.timedOut where command == "diagnostics_ping"', browser_control)
        self.assertIn("while !peer.ioLock.try()", browser_control)
        self.assertIn('beforeWrite: { try self.markDispatched(request) }', browser_control)
        self.assertIn('try beforeWrite?()', wire)
        self.assertIn('"mac_browser_tabs", "mac_browser_snapshot", "mac_browser_action", "mac_browser_navigate", "mac_browser_download", "mac_browser_download_status"', mac_control)

    def test_managed_chrome_firefox_mutations_refresh_identity_and_policy_before_bridge(self):
        browser_control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        policy = (ROOT / "Sources/Shared/AppAccessPolicy.swift").read_text(encoding="utf-8")
        self.assertIn('if name == "mac_browser_action", (browser == "chrome" || browser == "firefox"),', browser_control)
        self.assertIn('case .managed = policyState', browser_control)
        self.assertIn('AppAccessPolicyEnforcement.allowsBrowserRequest(', browser_control)
        self.assertIn('dispatchBrowserActionWithFreshPolicy(', browser_control)
        self.assertIn('resolveCurrentIdentity: {\n                        currentBrowserProcessIdentity(browserKind: browser,', browser_control)
        self.assertIn('loadCurrentPolicy: { AppApprovalStore.policy() }', browser_control)
        self.assertIn('else if name == "mac_browser_navigate", (browser == "chrome" || browser == "firefox"),', browser_control)
        self.assertIn('dispatchBrowserNavigationWithFreshPolicy(', browser_control)
        self.assertIn('let needsProcessStartIdentity = (name == "mac_browser_tabs" || name == "mac_browser_snapshot" ||\n                                             name == "mac_browser_download_status" ||', browser_control)
        self.assertIn('includeProcessStartIdentity: needsProcessStartIdentity', browser_control)
        self.assertIn('currentBrowserProcessIdentity(browserKind: browser,\n                                                      includeProcessStartIdentity: true)', browser_control)
        self.assertIn('processStartTime(application.processIdentifier)', browser_control)
        self.assertIn('processStartSeconds: processStart.tv_sec', browser_control)
        self.assertIn('processStartMicroseconds: Int(processStart.tv_usec)', browser_control)
        self.assertIn('(tool == "mac_browser_tabs" || tool == "mac_browser_snapshot" ||\n                tool == "mac_browser_download_status" || tool == "mac_browser_action" ||', policy)
        self.assertIn('browserKind == "chrome" || browserKind == "firefox"', policy)
        self.assertIn('case "mac_browser_navigate", "mac_browser_download":\n            return [.backgroundInput]', policy)
        managed_helper_start = policy.index('private static func dispatchManagedBrowserRequestWithFreshPolicy<T>(')
        managed_helper_end = policy.index('\n    }\n}', managed_helper_start)
        managed_helper = policy[managed_helper_start:managed_helper_end]
        self.assertIn('let currentIdentity = resolveCurrentIdentity()', managed_helper)
        self.assertIn('let currentPolicy = loadCurrentPolicy()', managed_helper)
        self.assertLess(managed_helper.index('let currentIdentity = resolveCurrentIdentity()'),
                        managed_helper.index('let currentPolicy = loadCurrentPolicy()'))
        self.assertIn('guard case .identifiedProcess = currentIdentity,\n              currentIdentity == initiallyResolvedIdentity else { return nil }', managed_helper)

    def test_managed_chrome_firefox_read_routes_refresh_exact_identity_and_policy(self):
        browser_control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        policy = (ROOT / "Sources/Shared/AppAccessPolicy.swift").read_text(encoding="utf-8")
        swift_tests = (ROOT / "tests/AppAccessPolicyEnforcementTests.swift").read_text(encoding="utf-8")
        read_routes = ("mac_browser_tabs", "mac_browser_snapshot", "mac_browser_download_status")
        read_gate_start = browser_control.index('if (name == "mac_browser_tabs"')
        read_gate_end = browser_control.index('} else if name == "mac_browser_action"', read_gate_start)
        managed_read_gate = browser_control[read_gate_start:read_gate_end]
        helper_start = policy.index("static func dispatchBrowserObservationWithFreshPolicy")
        helper_end = policy.index("private static func dispatchManagedBrowserRequestWithFreshPolicy", helper_start)
        observation_helper = policy[helper_start:helper_end]
        self.assertIn('let observationBrowserRoutes = ["mac_browser_tabs", "mac_browser_snapshot", "mac_browser_download_status"]', swift_tests)

        for route in read_routes:
            with self.subTest(route=route):
                self.assertIn(f'"{route}"', managed_read_gate)
                self.assertIn(f'"{route}"', observation_helper)
                self.assertIn("dispatchBrowserObservationWithFreshPolicy(", browser_control)
                self.assertIn('initiallyResolvedIdentity: processIdentity', browser_control)
                self.assertIn('loadCurrentPolicy: { AppApprovalStore.policy() }', browser_control)
                self.assertIn("guard case .managed = currentPolicy else { return nil }", policy)
                self.assertIn("entry observation grant accepts exact process identity", swift_tests)
                self.assertIn("with fresh grant and identity dispatches exactly once", swift_tests)
                self.assertIn("blocks observation revoke after identity refresh", swift_tests)
                self.assertIn("fails closed when policy is unavailable", swift_tests)
                self.assertIn("fails closed if latest policy returns to legacy", swift_tests)
                self.assertIn("denies missing, weak, dead, or mismatched identity", swift_tests)
                self.assertIn("rejects weak entry identity before dispatch", swift_tests)

    def test_managed_chrome_firefox_download_refreshes_identity_and_policy_before_bridge(self):
        browser_control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        policy = (ROOT / "Sources/Shared/AppAccessPolicy.swift").read_text(encoding="utf-8")
        self.assertIn('else if name == "mac_browser_download", (browser == "chrome" || browser == "firefox"),', browser_control)
        self.assertIn('AppAccessPolicyEnforcement.dispatchBrowserDownloadWithFreshPolicy(', browser_control)
        self.assertIn('static func dispatchBrowserDownloadWithFreshPolicy<T>(', policy)
        self.assertIn('browserKind: browserKind, tool: "mac_browser_download",', policy)
        self.assertIn('case "mac_browser_navigate", "mac_browser_download":\n            return [.backgroundInput]', policy)
        unsupported_branch = browser_control[browser_control.index('if unsupportedSafariDownload {'):
                                             browser_control.index('let requestCancellation = ')]
        self.assertIn('unsupportedDownload(browser: browser, tabID:', unsupported_branch)
        self.assertNotIn('dispatchBrowserDownloadWithFreshPolicy', unsupported_branch)
        self.assertIn('name == "mac_browser_download_status"', browser_control)
        self.assertIn('"mac_browser_download_status"', policy)

    def test_managed_fresh_browser_gates_reject_policy_downgrade_to_legacy(self):
        browser_control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        policy = (ROOT / "Sources/Shared/AppAccessPolicy.swift").read_text(encoding="utf-8")
        swift_tests = (ROOT / "tests/AppAccessPolicyEnforcementTests.swift").read_text(encoding="utf-8")
        helper_start = policy.index("private static func dispatchManagedBrowserRequestWithFreshPolicy")
        helper_end = policy.index("\n    }\n}\n\nenum AppAccessPolicyStore", helper_start)
        fresh_helper = policy[helper_start:helper_end]
        self.assertIn("guard case .managed = currentPolicy else { return nil }", fresh_helper)
        self.assertNotIn("requireManagedPolicy", fresh_helper)

        for route in ("action", "navigation", "download"):
            with self.subTest(route=route):
                self.assertIn(
                    f"managed \\(browserKind) {route} fails closed if refreshed policy returns to legacy",
                    swift_tests,
                )

        fallback_start = browser_control.index(
            "} else {\n            guard let result = try AppAccessPolicyEnforcement.dispatchBrowserRequestIfAllowed("
        )
        fallback_end = browser_control.index("\n            dispatchedResult = result", fallback_start)
        legacy_entry_fallback = browser_control[fallback_start:fallback_end]
        self.assertIn("dispatchBrowserRequestIfAllowed(", legacy_entry_fallback)
        self.assertNotIn("dispatchBrowserActionWithFreshPolicy", legacy_entry_fallback)
        self.assertNotIn("dispatchBrowserNavigationWithFreshPolicy", legacy_entry_fallback)
        self.assertNotIn("dispatchBrowserDownloadWithFreshPolicy", legacy_entry_fallback)

    def test_legacy_chrome_firefox_entry_rechecks_current_policy_before_bridge(self):
        browser_control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        policy = (ROOT / "Sources/Shared/AppAccessPolicy.swift").read_text(encoding="utf-8")
        entry_capture = browser_control.index("let policyState = AppApprovalStore.policy()")
        process_identity_resolution = browser_control.index("let processIdentity: BrowserProcessIdentityResolution?")
        self.assertLess(entry_capture, process_identity_resolution)
        self.assertIn(
            '} else if (browser == "chrome" || browser == "firefox"), case .legacy = policyState {',
            browser_control,
        )
        self.assertIn("dispatchBrowserRequestAfterLegacyEntryWithFreshPolicy(", browser_control)
        self.assertIn("includeProcessStartIdentity: true", browser_control)
        self.assertIn("static func dispatchBrowserRequestAfterLegacyEntryWithFreshPolicy<T>(", policy)
        self.assertIn('guard case .legacy = entryState', policy)
        self.assertIn('browserKind == "chrome" || browserKind == "firefox"', policy)

    def test_navigation_is_authorized_same_tab_only_and_never_reads_content(self):
        core = (EXTENSION / "shared/background-core.js").read_text(encoding="utf-8")
        swift = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        self.assertIn('request.command === "navigate"', core)
        self.assertIn('function navigationURL(rawURL)', core)
        self.assertIn('!await hasSitePermission(destination)', core)
        self.assertIn('!await hasSitePermission(currentTab.url || "")', core)
        self.assertIn('call(api.tabs, "update", request.tab_id, { url: destination })', core)
        self.assertNotIn('call(api.tabs, "create"', core)
        self.assertIn('"command": "navigate", "tab_id": tabID, "url": destinationURL', swift)
        self.assertIn('"name": "mac_browser_navigate"', swift)
        self.assertIn('"destructiveHint": true', swift)
        self.assertIn('verified: false, user_action_required: false', core)
        self.assertIn('if (authority.includes("@")) return null;', core)
        self.assertIn('delivered: null,\n            outcome_unknown: true', core)
        self.assertIn('if name == "mac_browser_action" || name == "mac_browser_navigate" || name == "mac_browser_download" { try cancellation.check() }', swift)

    def test_action_outcome_schema_and_retry_guidance_cover_unknown_delivery(self):
        source = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        english = (ROOT / "docs/BROWSER_CONTROL.md").read_text(encoding="utf-8")
        chinese = (ROOT / "docs/BROWSER_CONTROL.zh-TW.md").read_text(encoding="utf-8")
        self.assertIn('"delivered": ["type": ["boolean", "null"]', source)
        self.assertIn('"outcome_unknown": ["type": "boolean"', source)
        self.assertIn("let outcomeUnknown = mayChangeState && dispatched", source)
        self.assertIn("let outcomeUnknown = mayChangeState && request.dispatched", source)
        self.assertIn('result["delivered"] = outcomeUnknown ? NSNull() : false', source)
        self.assertIn('if mayChangeState { result["outcome_unknown"] = result["outcome_unknown"] as? Bool ?? false }', source)
        self.assertIn("safariRequests.removeAll { $0 === request }", source)
        self.assertIn("safariPending[request.id] = nil", source)
        self.assertIn("safariPending[id]?.response = response", source)
        self.assertIn("private func invalidAction", source)
        self.assertIn('"delivered": false, "outcome_unknown": false', source)
        self.assertIn("outcome_unknown` is true", english)
        self.assertIn("fresh snapshot", english)
        self.assertIn("outcome_unknown` 為 true", chinese)
        self.assertIn("新快照", chinese)

    def test_browser_file_input_click_handoff_is_pre_dispatch_and_enum_only(self):
        agent = (EXTENSION / "shared/dom-agent.js").read_text(encoding="utf-8")
        browser_control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        fixture = (ROOT / "tests/browser_content_fixture.js").read_text(encoding="utf-8")
        click_case = agent[agent.index('case "click":'):agent.index('case "fill_text":')]
        self.assertIn('element instanceof HTMLInputElement && element.type.toLowerCase() === "file"', click_case)
        self.assertLess(click_case.index('fallback: "computer_use_visual"'), click_case.index("element.click()"))
        self.assertIn("outcome_unknown: false", click_case)
        self.assertNotIn("element.files", click_case)
        self.assertNotIn("element.value", click_case)
        self.assertIn('func browserActionFallbackValue(', browser_control)
        self.assertIn('outcomeUnknown: Any?,', browser_control)
        self.assertIn('value == "computer_use_visual"', browser_control)
        self.assertIn('browserContentBooleanValue(delivered ?? NSNull()) == false', browser_control)
        self.assertIn('browserContentBooleanValue(outcomeUnknown ?? NSNull()) == false', browser_control)
        self.assertIn('browserContentBooleanValue(verified ?? NSNull()) == false', browser_control)
        self.assertIn('response["fallback"] = fallback', browser_control)
        self.assertIn('response["delivered"] = false', browser_control)
        self.assertIn('response["verified"] = false', browser_control)
        self.assertIn('response["user_action_required"] = false', browser_control)
        self.assertIn('if action == "click",', browser_control)
        self.assertIn('if arguments["text"] != nil && !["fill_text", "select_option"].contains(action)', browser_control)
        self.assertIn('item.file_selected = element.files.length > 0', agent)
        self.assertIn('fileInput.clicked', fixture)
        self.assertIn('assert.equal(item?.file_selected, true)', fixture)
        self.assertIn('assert.equal(emptyItem?.file_selected, false)', fixture)
        self.assertIn('assert.deepEqual(fileListReads, ["length"]', fixture)
        self.assertIn("BROWSER_FILE_PATH_SENTINEL", fixture)
        self.assertIn("BROWSER_FILE_NAME_SENTINEL", fixture)
        self.assertIn("BROWSER_FILE_BYTES_SENTINEL", fixture)

    def test_dom_agent_keeps_refs_isolated_and_omits_password_values(self):
        source = (EXTENSION / "shared/dom-agent.js").read_text(encoding="utf-8")
        self.assertIn("new Map()", source)
        self.assertIn("refs.set(ref, { element, generation: snapshotGeneration, fingerprint: targetFingerprint })", source)
        self.assertIn("snapshotGeneration += 1", source)
        self.assertIn("refs.clear()", source)
        self.assertIn("entry?.generation === snapshotGeneration", source)
        self.assertIn("JSON.stringify(current) !== JSON.stringify(entry.fingerprint)", source)
        self.assertIn("!element.isConnected || !visible(element)", source)
        self.assertIn('element.matches(":disabled")', source)
        self.assertIn('element.type.toLowerCase() === "password"', source)
        self.assertNotIn("data-maccontrol-ref", source)
        self.assertNotIn("eval(", source)
        self.assertNotIn("new Function", source)

    def test_browser_content_is_opt_in_bounded_and_document_scoped(self):
        swift = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        core = (EXTENSION / "shared/background-core.js").read_text(encoding="utf-8")
        agent = (EXTENSION / "shared/dom-agent.js").read_text(encoding="utf-8")
        docs = (ROOT / "docs/BROWSER_CONTROL.zh-TW.md").read_text(encoding="utf-8")
        self.assertIn('"include_content": ["type": "boolean"', swift)
        self.assertIn('if includeContent { payload["include_content"] = true }', swift)
        self.assertIn('request.include_content === true', core)
        self.assertIn('currentIdentity.token !== documentIdentity.token', core)
        self.assertIn('currentOrigin !== authorizedOrigin', core)
        self.assertIn('!stillAuthorized', core)
        self.assertIn('"content_cursor": ["type": "string", "maxLength": 52', swift)
        self.assertIn('"next_content_cursor": ["type": "string", "maxLength": 52', swift)
        self.assertIn('const maxContentItems = 40', agent)
        self.assertIn('const maxContentText = 400', agent)
        self.assertIn('const maxContentPageText = 6000', agent)
        self.assertIn('const maxTextNodeScanUnits = 8192', agent)
        self.assertIn('const maxTextScanUnitsPerRequest = 50000', agent)
        self.assertIn('"spinbutton", "slider", "scrollbar", "progressbar", "meter"', agent)
        self.assertIn('const maxAncestorChecksPerRequest = 50000', agent)
        self.assertIn('ancestorCheckLimitReached', agent)
        self.assertIn("hasExplicitClip", agent)
        self.assertIn("fullyInsideOverflowClip", agent)
        self.assertIn("transparentTextColor", agent)
        self.assertIn('`contenteditable`', docs)
        self.assertIn('`role=textbox/searchbox/combobox`', docs)
        self.assertIn('role=spinbutton/slider/scrollbar/progressbar/meter', docs)
        self.assertIn('視窗外的 link 仍可能以空標籤附 ref', docs)
        self.assertIn('像素級可見度', docs)
        self.assertIn('UTF-16 code units', docs)
        self.assertNotIn("element.innerText", agent)

    def test_browser_content_cursor_is_single_use_page_bound_and_bounded(self):
        swift = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        core = (EXTENSION / "shared/background-core.js").read_text(encoding="utf-8")
        agent = (EXTENSION / "shared/dom-agent.js").read_text(encoding="utf-8")
        english = (ROOT / "docs/BROWSER_CONTROL.md").read_text(encoding="utf-8")
        chinese = (ROOT / "docs/BROWSER_CONTROL.zh-TW.md").read_text(encoding="utf-8")
        self.assertIn('"content_cursor": ["type": "string", "maxLength": 52', swift)
        self.assertIn('"next_content_cursor": ["type": "string", "maxLength": 52', swift)
        self.assertIn('content_cursor requires include_content:true.', swift)
        self.assertIn('payload["content_cursor"] = contentCursor', swift)
        self.assertIn('if includeContent {', swift)
        self.assertIn('content_cursor: request.content_cursor', core)
        self.assertIn('contentCursors.delete(token)', agent)
        self.assertIn('state.queryVersion !== contentQueryVersion', agent)
        self.assertIn('state.mutationEpoch !== mutationEpoch', agent)
        self.assertIn('documentHref: globalThis.location?.href || ""', agent)
        self.assertIn('state.documentHref !== (globalThis.location?.href || "")', agent)
        self.assertIn('expiresAt: Date.now() + contentCursorLifetimeMs', agent)
        self.assertIn('const contentCursorLifetimeMs = 30_000', agent)
        self.assertIn('new globalThis.MutationObserver', agent)
        self.assertIn('currentIdentity.href !== authorizedURL', core)
        self.assertIn('currentIdentity.mutation_epoch !== documentIdentity.mutation_epoch', core)
        self.assertIn('await hasSitePermission(currentTab?.url || "")', core)
        self.assertIn('state stores positions and metadata only, never page text', english)
        self.assertIn('超出尾段不能透過續讀取得', chinese)
        self.assertIn('不發游標', chinese)

    def test_browser_content_fixture_covers_authorization_navigation_and_content_boundaries(self):
        completed = subprocess.run(
            ["node", str(ROOT / "tests/browser_content_fixture.js")],
            check=True, capture_output=True, text=True
        )
        self.assertIn("browser content fixture passed", completed.stdout)

    def test_browser_content_unicode_snapshot_parses_with_foundation_jsonserialization(self):
        generated = subprocess.run(
            ["node", str(ROOT / "tests/browser_content_fixture.js"), "--emit-json"],
            check=True, capture_output=True, text=True
        )
        parsed = subprocess.run(
            ["swift", str(ROOT / "tests/browser_content_json_fixture.swift")],
            check=True, capture_output=True, text=True, input=generated.stdout
        )
        self.assertIn("Foundation JSONSerialization parsed browser content", parsed.stdout)

    def test_browser_include_content_accepts_only_json_boolean_types(self):
        sources = [
            ROOT / "Sources/MacControl/BrowserControl.swift",
            ROOT / "Sources/MacControl/CapabilityDiagnostics.swift",
            ROOT / "Sources/MacControl/Failure.swift",
            ROOT / "Sources/MacControl/SharedLock.swift",
            ROOT / "Sources/MacControl/TargetProcessScheduler.swift",
            ROOT / "Sources/MacControl/RefRegistry.swift",
            ROOT / "Sources/Shared/BrowserNativeWire.swift",
            ROOT / "Sources/Shared/BrowserRequestAccess.swift",
            ROOT / "Sources/Shared/Cancellation.swift",
            ROOT / "Sources/Shared/CurtainState.swift",
            ROOT / "Sources/Shared/AgentDisplayPlacement.swift",
            ROOT / "Sources/Shared/AppAccessPolicy.swift",
            ROOT / "Sources/Shared/AppApproval.swift",
            ROOT / "Sources/Shared/UserActivity.swift",
            ROOT / "Sources/Shared/JSON.swift",
            ROOT / "tests/browser_content_boolean_fixture.swift",
        ]
        with tempfile.TemporaryDirectory() as temporary_directory:
            executable = pathlib.Path(temporary_directory) / "browser-content-boolean-tests"
            subprocess.run(
                ["swiftc", "-parse-as-library", "-module-cache-path", str(ROOT / ".build/module-cache"),
                 *(str(source) for source in sources), "-o", str(executable)],
                check=True, capture_output=True, text=True,
            )
            completed = subprocess.run(
                [str(executable)], check=True, capture_output=True, text=True
            )
        self.assertIn("Browser content booleans and cursors are validated", completed.stdout)

    def test_extension_status_requires_a_native_handshake_and_reports_safari_poll_state(self):
        core = (EXTENSION / "shared/background-core.js").read_text(encoding="utf-8")
        popup = (EXTENSION / "popup.js").read_text(encoding="utf-8")
        safari_popup = (EXTENSION / "popup/popup-safari.js").read_text(encoding="utf-8")
        control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        self.assertIn('return { state: connectionState, connected: connectionState === "connected", message: connectionMessage }', core)
        self.assertIn('message?.type === "ready" && message.browser === browserName', core)
        self.assertIn("nativeReady = true", core)
        self.assertIn('if (incoming?.type === "idle" || incoming?.type === "request")', core)
        self.assertIn('setStatus("disconnected", `Safari could not reach MacControl:', core)
        self.assertIn('} else if (incoming?.type === "error") {\n            setStatus("disconnected", incoming.message || "Safari could not reach MacControl.");\n            await new Promise(resolve => setTimeout(resolve, 1500));', core)
        native_handler = control[control.index("private func handleNativeMessage"):control.index("private func handleProxyRequest")]
        self.assertLess(native_handler.index("peers[browser] = peer"),
                        native_handler.index('BrowserNativeWire.send(["type": "ready", "browser": browser]'))
        self.assertIn("let shouldRetirePeer = peers[browser] === peer", native_handler)
        self.assertNotIn("Boolean(nativePort)", core)
        self.assertIn("connection?.connected", popup)
        self.assertIn("connection?.state === \"connecting\"", popup)
        self.assertIn("connection?.connected", safari_popup)

    def test_a_safari_request_that_ended_is_never_sent(self):
        control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        waiting = control[control.index("private func safariRequest("):control.index("private func handleSafariMessage")]
        # Both ways to stop waiting, a cancellation and the time limit, take the request out of the queue.
        self.assertEqual(waiting.count("endSafariRequestLocked(request)"), 2)
        ending = control[control.index("private func endSafariRequestLocked"):control.index("private func markDispatched")]
        self.assertIn("request.ended = true", ending)
        self.assertIn("safariRequests.removeAll { $0 === request }", ending)
        dispatch = control[control.index("private func markDispatched"):control.index("private func handleNativeMessage")]
        self.assertLess(dispatch.index("guard !request.ended"), dispatch.index("request.dispatched = true"))

    def test_diagnostics_ping_is_fixed_and_precedes_any_page_inspection(self):
        core = (EXTENSION / "shared/background-core.js").read_text(encoding="utf-8")
        handler = core[core.index("async function handle(request"):core.index("api.runtime.onMessage.addListener")]
        ping_start = handler.index('if (request.command === "diagnostics_ping")')
        tabs_start = handler.index('if (request.command === "tabs")')
        ping = handler[ping_start:tabs_start]
        self.assertLess(ping_start, tabs_start)
        self.assertIn("diagnostics_pong", ping)
        self.assertIn("request_id: requestID", ping)
        self.assertIn("browser: browserName", ping)
        for page_or_permission_api in ("api.tabs", "hasSitePermission", "originPattern", "api.permissions", "executeAgent"):
            self.assertNotIn(page_or_permission_api, ping)

    def test_browser_requests_proxy_through_the_owner_with_cancellation_and_request_ids(self):
        wire = (ROOT / "Sources/Shared/BrowserNativeWire.swift").read_text(encoding="utf-8")
        control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        tests = (ROOT / "tests/BrowserNativeWireTests.swift").read_text(encoding="utf-8")
        self.assertIn('"type": "proxy_request", "request_id": requestID', wire)
        self.assertIn('response["request_id"] as? String == requestID', wire)
        self.assertIn("requestStarted?()", wire)
        self.assertLess(wire.index('to: descriptor, beforeWrite: { try cancellation?.check() })\n        requestStarted?()'),
                        wire.index('let response = try receive(from: descriptor, cancellation: cancellation, timeout: timeout)'))
        self.assertIn("static func serveProxyRequest", wire)
        self.assertIn("state.revents & Int16(POLLHUP | POLLERR | POLLNVAL)", wire)
        self.assertIn("activeOwnerAfterBindError(error, at: BrowserNativeWire.socketPath)", control)
        self.assertIn("flock(descriptor, LOCK_EX)", wire)
        self.assertIn("activeOwnerExists(at: path)", wire)
        self.assertIn("unlinkSocketIfSame(at: path, as: boundSocket)", wire)
        self.assertIn("proxyOwnerActive", control)
        self.assertIn("serveProxyRequest(on: descriptor, message: message)", control)
        self.assertIn("peer.retire()", control)
        self.assertIn("let outcomeUnknown = mayChangeState && requestStarted", control)
        self.assertIn('result["delivered"] = outcomeUnknown ? NSNull() : false', control)
        self.assertIn("post-dispatch cancellation releases a response wait promptly", tests)
        self.assertIn("secondary cancellation reaches the primary request promptly", tests)
        self.assertIn("secondary client proxies a request", tests)

    def test_safari_app_group_listener_is_deferred_until_a_safari_request(self):
        control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        bridge = control[control.index("private final class BrowserBridge"):control.index("final class BrowserControl")]
        initializer = bridge[bridge.index("    init() {"):bridge.index("    private func ensureSafariListener")]
        setup = bridge[bridge.index("    private func ensureSafariListener"):bridge.index("    func request(")]
        request = bridge[bridge.index("    func request("):bridge.index("    private func retire(")]
        safari_request = bridge[bridge.index("    private func safariRequest"):bridge.index("    private func handleSafariMessage")]

        self.assertIn("BrowserNativeWire.bindAndListen()", initializer)
        self.assertNotIn("safariSocketPath", initializer)
        self.assertNotIn("bindAndListen(at:", initializer)
        self.assertIn("safariSetupLock.lock()", setup)
        self.assertLess(setup.index("hasSafariAppGroupEntitlement()"), setup.index("BrowserNativeWire.safariSocketPath"))
        self.assertIn("BrowserNativeWire.safariSocketPath", setup)
        self.assertIn("BrowserNativeWire.bindAndListen(at: path)", setup)
        self.assertLess(safari_request.index("try cancellation?.check()"), safari_request.index("ensureSafariListener()"))
        self.assertIn("ensureSafariListener()", safari_request)
        self.assertLess(request.index("while isProxying"), request.index('if browser == "safari"'))
        self.assertIn("private var safariPollerGraceDeadline: Date?", bridge)
        self.assertIn("if safariPollerGraceDeadline == nil", safari_request)
        self.assertIn("let pollDeadline = safariPollerGraceDeadline ?? Date()", safari_request)
        self.assertNotIn("let pollDeadline = Date().addingTimeInterval(3)", safari_request)
        self.assertIn("while safariPollers == 0 && Date() < pollDeadline", safari_request)

    def test_browser_tool_urls_redact_query_and_fragment_and_docs_explain_it(self):
        core = (EXTENSION / "shared/background-core.js").read_text(encoding="utf-8")
        control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        english = (ROOT / "docs/BROWSER_CONTROL.md").read_text(encoding="utf-8")
        chinese = (ROOT / "docs/BROWSER_CONTROL.zh-TW.md").read_text(encoding="utf-8")
        self.assertIn('url.search = ""', core)
        self.assertIn('url.hash = ""', core)
        self.assertIn("redactBrowserURLs", control)
        self.assertIn("query strings and fragments are redacted", english)
        self.assertIn("查詢字串與片段", chinese)

    def test_native_host_and_safari_packaging_include_cancellation_dependency(self):
        build_app = (ROOT / "scripts/build-app.sh").read_text(encoding="utf-8")
        package = (ROOT / "scripts/package-browser-extensions.sh").read_text(encoding="utf-8")
        wire = (ROOT / "Sources/Shared/BrowserNativeWire.swift").read_text(encoding="utf-8")
        wire_tests = (ROOT / "tests/BrowserNativeWireTests.swift").read_text(encoding="utf-8")
        self.assertIn('"$project_dir/Sources/Shared/Cancellation.swift"', build_app)
        self.assertIn('"$project_dir/Sources/Shared/Cancellation.swift" \\\n    -o "$out/native-host/mac-control-browser-host"', package)
        self.assertIn('tail -n +3 "$project_dir/Sources/Shared/Cancellation.swift" >> "$safari_extension/SafariWebExtensionHandler.swift"', package)
        self.assertIn("getsockopt(fd, SOL_SOCKET, SO_TYPE", wire)
        self.assertIn("Darwin.write(fd, base.advanced(by: sent), raw.count - sent)", wire)
        self.assertIn("round-trips a framed message over a Native Messaging pipe", wire_tests)

    def test_helper_and_safari_extension_share_the_same_app_group(self):
        def groups(path):
            with path.open("rb") as source:
                return plistlib.load(source)["com.apple.security.application-groups"]

        helper = groups(ROOT / "App/Helper.entitlements")
        safari = groups(EXTENSION / "safari/AppGroup.entitlements")
        wire = (ROOT / "Sources/Shared/BrowserNativeWire.swift").read_text(encoding="utf-8")
        self.assertEqual(helper, safari)
        self.assertEqual(helper, ["group.tw.com.eaman.MacControlBrowser"])
        self.assertIn(f'static let safariAppGroup = "{helper[0]}"', wire)


if __name__ == "__main__":
    unittest.main(verbosity=2)
