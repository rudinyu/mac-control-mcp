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
        self.assertIn('let requestCancellation = name == "mac_browser_action" ? cancellation : nil', browser_control)
        self.assertIn('if name == "mac_browser_action" { try cancellation.check() }', browser_control)
        self.assertIn('try cancellation?.check()', browser_control)
        self.assertIn('if isAction { dispatched = true }', browser_control)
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
        self.assertIn("private func invalidAction", source)
        self.assertIn('"delivered": false, "outcome_unknown": false', source)
        self.assertIn("outcome_unknown` is true", english)
        self.assertIn("fresh snapshot", english)
        self.assertIn("outcome_unknown` 為 true", chinese)
        self.assertIn("新快照", chinese)

    def test_dom_agent_keeps_refs_isolated_and_omits_password_values(self):
        source = (EXTENSION / "shared/dom-agent.js").read_text(encoding="utf-8")
        self.assertIn("new Map()", source)
        self.assertIn("refs.set(ref, element)", source)
        self.assertIn('element.type.toLowerCase() === "password"', source)
        self.assertNotIn("data-maccontrol-ref", source)
        self.assertNotIn("eval(", source)
        self.assertNotIn("new Function", source)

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
