import json
import pathlib
import plistlib
import re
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
        self.assertIn("nativeMessaging", safari["permissions"])
        self.assertEqual(set(safari["optional_host_permissions"]), {"http://*/*", "https://*/*"})
        safari_popup = (EXTENSION / "popup/popup-safari.js").read_text(encoding="utf-8")
        self.assertIn("api.permissions.request({ origins: [pattern] })", safari_popup)
        self.assertEqual(firefox["browser_specific_settings"]["gecko"]["id"],
                         "maccontrol-browser@openai.example")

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
        self.assertIn("let requestCancellation = cancellation", browser_control)
        self.assertIn('if name == "mac_browser_action" { try cancellation.check() }', browser_control)
        self.assertIn('try cancellation?.check()', browser_control)
        self.assertIn('if isAction { dispatched = true }', browser_control)
        self.assertIn("if sent { retire(peer, browser: browser) }", browser_control)
        self.assertIn("while !peer.ioLock.try()", browser_control)
        self.assertIn('beforeWrite: { try self.markDispatched(request) }', browser_control)
        self.assertIn('try beforeWrite?()', wire)

    def test_action_outcome_schema_and_retry_guidance_cover_unknown_delivery(self):
        source = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        english = (ROOT / "docs/BROWSER_CONTROL.md").read_text(encoding="utf-8")
        chinese = (ROOT / "docs/BROWSER_CONTROL.zh-TW.md").read_text(encoding="utf-8")
        self.assertIn('"delivered": ["type": ["boolean", "null"]', source)
        self.assertIn('"outcome_unknown": ["type": "boolean"', source)
        self.assertIn("let outcomeUnknown = isAction && dispatched", source)
        self.assertIn("let outcomeUnknown = isAction && request.dispatched", source)
        self.assertIn('result["delivered"] = outcomeUnknown ? NSNull() : false', source)
        self.assertIn('if isAction { result["outcome_unknown"] = false }', source)
        self.assertIn("if !request.dispatched { safariRequests.removeAll", source)
        self.assertIn("safariPending[id] = nil", source)
        self.assertIn("safariPending[id]?.response = response", source)
        self.assertIn("private func invalidAction", source)
        self.assertIn('"delivered": false, "outcome_unknown": false', source)
        self.assertIn("outcome_unknown` is true", english)
        self.assertIn("fresh snapshot", english)
        self.assertIn("outcome_unknown` 為 true", chinese)
        self.assertIn("新快照", chinese)

    def test_dom_agent_keeps_refs_isolated_and_omits_password_values(self):
        source = (EXTENSION / "shared/dom-agent.js").read_text(encoding="utf-8")
        self.assertIn("new Map()", source)
        self.assertIn("refs.set(ref, { element, generation: snapshotGeneration, fingerprint: fingerprint(element) })", source)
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
        self.assertLess(native_handler.index("peers.updateValue(peer, forKey: browser)"),
                        native_handler.index('BrowserNativeWire.send(["type": "ready", "browser": browser]'))
        self.assertIn("let shouldRetirePeer = peers[browser] === peer", native_handler)
        self.assertNotIn("Boolean(nativePort)", core)
        self.assertIn("connection?.connected", popup)
        self.assertIn("connection?.state === \"connecting\"", popup)
        self.assertIn("connection?.connected", safari_popup)

    def test_browser_requests_proxy_through_the_owner_with_cancellation_and_request_ids(self):
        wire = (ROOT / "Sources/Shared/BrowserNativeWire.swift").read_text(encoding="utf-8")
        control = (ROOT / "Sources/MacControl/BrowserControl.swift").read_text(encoding="utf-8")
        tests = (ROOT / "tests/BrowserNativeWireTests.swift").read_text(encoding="utf-8")
        self.assertIn('"type": "proxy_request", "request_id": requestID', wire)
        self.assertIn('response["request_id"] as? String == requestID', wire)
        self.assertIn("requestStarted?()", wire)
        self.assertLess(wire.index('to: descriptor, beforeWrite: { try cancellation?.check() })\n        requestStarted?()'),
                        wire.index('let response = try receive(from: descriptor, cancellation: cancellation)'))
        self.assertIn("static func serveProxyRequest", wire)
        self.assertIn("state.revents & Int16(POLLHUP | POLLERR | POLLNVAL)", wire)
        self.assertIn("activeOwnerAfterBindError(error, at: BrowserNativeWire.socketPath)", control)
        self.assertIn("flock(descriptor, LOCK_EX)", wire)
        self.assertIn("activeOwnerExists(at: path)", wire)
        self.assertIn("unlinkSocketIfSame(at: path, as: boundSocket)", wire)
        self.assertIn("proxyOwnerActive", control)
        self.assertIn("serveProxyRequest(on: descriptor, message: message)", control)
        self.assertIn("peer.retire()", control)
        self.assertIn("let outcomeUnknown = isAction && requestStarted", control)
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
        self.assertLess(request.index("if proxyOwnerActive"), request.index('if browser == "safari"'))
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
