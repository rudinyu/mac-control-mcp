import fcntl
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path

from tool_descriptions import check_output_schemas, check_structured_result, check_tool_descriptions
from protocol_environment import NO_DESKTOP_SESSION, desktop_session_missing, is_locked_desktop_unavailable

SERVER = os.environ.get(
    "MAC_CONTROL_SERVER",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".build", "mac-control-mcp"),
)
# A build of the server with its own state folder and no use of this Mac, which scripts/ci.sh makes. With it the
# protocol tests need no approval from the person. Without it they use SERVER and the person's own approvals.
TEST_STATE_SERVER = os.environ.get("MAC_CONTROL_TEST_STATE_SERVER")
TEST_STATE_VARIABLE = "MACCONTROL_TEST_STATE_DIRECTORY"
# The version the server reports comes from here when it is built.
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "App", "Info.plist"), "rb") as info:
    APP_VERSION = plistlib.load(info)["CFBundleShortVersionString"]
MENU_APP_BUNDLE_ID = "tw.com.eaman.MacControl"
LEGACY_BUILD_CUTOFF = 41
LEGACY_OWNER_MISMATCH = "does not match the running MacControl.app"
USER_HANDOFF_STATE_DIRECTORY = "tw.com.eaman.MacControl.curtain"
USER_HANDOFF_STATE_FILE = "user-handoff-state"


def running_menu_app_build():
    try:
        result = subprocess.run(
            ["/usr/bin/lsappinfo", "info", "-only", "CFBundleVersion", MENU_APP_BUNDLE_ID],
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    match = re.search(r'\bVersion\s*=\s*["\']?(\d+)["\']?(?=\s|$)', result.stdout)
    return int(match.group(1)) if match else None


def is_verified_legacy_mixture(build, status, curtain):
    return (
        build is not None
        and build < LEGACY_BUILD_CUTOFF
        and status.get("curtain_state") == "fault"
        and curtain.get("state") == "fault"
        and LEGACY_OWNER_MISMATCH in curtain.get("message", "")
    )


def user_state_directory():
    runtime_directory = subprocess.run(
        ["/usr/bin/getconf", "DARWIN_USER_DIR"], capture_output=True, text=True, check=True, timeout=5,
    ).stdout.strip()
    return os.path.join(runtime_directory, USER_HANDOFF_STATE_DIRECTORY)


def make_test_state(state, always):
    """A state folder for TEST_STATE_SERVER in which the person always allowed these apps; {} is the whole screen."""
    directory = os.path.join(state, USER_HANDOFF_STATE_DIRECTORY)
    os.makedirs(directory, mode=0o700)
    os.chmod(state, 0o700)
    with open(os.open(os.path.join(directory, "app-approvals.json"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as answers:
        json.dump({"version": 1, "always": always, "sessions": [], "offersAlways": True}, answers)
    # A running MacControl.app publishes that its curtain is off, and without that the server reports a fault.
    published = os.path.join(user_state_directory(), "status")
    if os.path.isfile(published):
        shutil.copy(published, os.path.join(directory, "status"))
    return state


def is_user_handoff_paused():
    try:
        runtime_directory = subprocess.run(
            ["/usr/bin/getconf", "DARWIN_USER_DIR"],
            capture_output=True,
            text=True,
            check=True,
            timeout=5,
        ).stdout.strip()
        if not runtime_directory or not os.path.isabs(runtime_directory):
            return False
        state_path = os.path.join(
            runtime_directory, USER_HANDOFF_STATE_DIRECTORY, USER_HANDOFF_STATE_FILE
        )
        with open(state_path, "rb") as state_file:
            data = state_file.read(257)
        if len(data) > 256:
            return False
        lines = data.decode("utf-8").splitlines()
        if len(lines) != 3 or lines[0] != "1" or lines[1] != "paused":
            return False
        uuid.UUID(lines[2])
        return True
    except (OSError, subprocess.SubprocessError, ValueError):
        return False


def is_whole_screen_approved():
    """These tests use many apps, so they need the approval that the person gives in MacControl.app."""
    try:
        runtime_directory = subprocess.run(
            ["/usr/bin/getconf", "DARWIN_USER_DIR"], capture_output=True, text=True, check=True, timeout=5,
        ).stdout.strip()
        with open(os.path.join(runtime_directory, USER_HANDOFF_STATE_DIRECTORY, "app-approvals.json"), "rb") as answers:
            return {} in json.loads(answers.read(262_145))["always"]
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return False


class TestStateServerContractTests(unittest.TestCase):
    """The build that skips the person's approvals must stay a test build that cannot use the Mac."""

    def test_the_real_server_has_no_test_state(self):
        with open(SERVER, "rb") as program:
            self.assertNotIn(TEST_STATE_VARIABLE.encode(), program.read())

    @unittest.skipUnless(os.environ.get("MAC_CONTROL_TEST_STATE_SERVER") or len(sys.argv) > 2, "no test-state server was given")
    def test_the_test_server_needs_its_own_folder_and_has_no_permissions(self):
        environment = {key: value for key, value in os.environ.items() if key != TEST_STATE_VARIABLE}
        calls = "".join(json.dumps({"jsonrpc": "2.0", "id": index, "method": "tools/call", "params": call}) + "\n"
                        for index, call in enumerate([
                            {"name": "mac_status", "arguments": {}},
                            {"name": "mac_find", "arguments": {"app": "Finder", "text": "x"}},
                        ], 1))
        ended = subprocess.run([TEST_STATE_SERVER], input=calls, capture_output=True, text=True, timeout=30, env=environment)
        status, find = (json.loads(line)["result"] for line in ended.stdout.splitlines())
        status = json.loads(status["content"][0]["text"])
        self.assertFalse(status["accessibility"])
        self.assertFalse(status["screen_recording"])
        self.assertTrue(find["isError"])

    @unittest.skipUnless(os.environ.get("MAC_CONTROL_TEST_STATE_SERVER") or len(sys.argv) > 2, "no test-state server was given")
    def test_nothing_is_used_before_the_person_approves_it(self):
        calls = [
            ("mac_find", {"app": "Finder", "text": "x"}, "Finder"),
            ("mac_ui_tree", {"app": "Finder"}, "Finder"),
            ("mac_window", {"action": "list", "app": "Finder"}, "Finder"),
            ("mac_menu_resolve", {"app": "Finder", "path": ["File"]}, "Finder"),
            # In the foreground this photographs the display, with every app that is on it.
            ("mac_screenshot", {"app": "Finder"}, "the whole screen"),
            ("mac_computer_use", {"action": "screenshot", "app": "Finder"}, "Finder"),
            ("mac_screenshot", {}, "the whole screen"),
        ]
        with tempfile.TemporaryDirectory(prefix="mcpa-", dir="/private/tmp") as folder:
            environment = {**os.environ, "MACCONTROL_APPROVAL_PROMPTS": "off",
                           TEST_STATE_VARIABLE: make_test_state(os.path.join(folder, "state"), always=[])}
            lines = "".join(json.dumps({"jsonrpc": "2.0", "id": index, "method": "tools/call",
                                        "params": {"name": name, "arguments": arguments}}) + "\n"
                            for index, (name, arguments, _) in enumerate(calls, 1))
            ended = subprocess.run([TEST_STATE_SERVER], input=lines, capture_output=True, text=True, timeout=30, env=environment)
        answers = [json.loads(line)["result"] for line in ended.stdout.splitlines()]
        self.assertEqual(len(answers), len(calls))
        for (name, arguments, asked_about), answer in zip(calls, answers):
            with self.subTest(name=name, arguments=arguments):
                error = json.loads(answer["content"][0]["text"])["error"]
                self.assertEqual((error["code"], error["delivered"]), ("PERMISSION_DENIED", False))
                self.assertIn("The user has not approved use of " + asked_about, error["message"])


    def answers(self, calls, always=({},), prepare=lambda directory: None):
        with tempfile.TemporaryDirectory(prefix="mcpa-", dir="/private/tmp") as folder:
            state = make_test_state(os.path.join(folder, "state"), always=list(always))
            prepare(os.path.join(state, USER_HANDOFF_STATE_DIRECTORY))
            lines = "".join(json.dumps({"jsonrpc": "2.0", "id": index, "method": "tools/call",
                                        "params": {"name": name, "arguments": arguments}}) + "\n"
                            for index, (name, arguments) in enumerate(calls, 1))
            ended = subprocess.run([TEST_STATE_SERVER], input=lines, capture_output=True, text=True, timeout=60,
                                   env={**os.environ, "MACCONTROL_APPROVAL_PROMPTS": "off", TEST_STATE_VARIABLE: state})
        answers = [json.loads(line)["result"] for line in ended.stdout.splitlines()]
        self.assertEqual(len(answers), len(calls))
        return [json.loads(answer["content"][0]["text"]) for answer in answers]

    @unittest.skipUnless(os.environ.get("MAC_CONTROL_TEST_STATE_SERVER") or len(sys.argv) > 2, "no test-state server was given")
    def test_an_approval_covers_only_its_own_app(self):
        finder, other, screen = self.answers([
            ("mac_find", {"app": "Finder", "text": "x"}),
            ("mac_find", {"app": "Dock", "text": "x"}),
            ("mac_screenshot", {}),
        ], always=[{"bundleID": "com.apple.finder"}])
        # Past the approval, this server is stopped only by its missing macOS permission.
        self.assertIn("Accessibility permission is missing", finder["error"]["message"])
        self.assertNotIn("Accessibility permission is missing", other["error"]["message"])
        self.assertIn("The user has not approved use of the whole screen", screen["error"]["message"])

    @unittest.skipUnless(os.environ.get("MAC_CONTROL_TEST_STATE_SERVER") or len(sys.argv) > 2, "no test-state server was given")
    def test_a_curtain_fault_stops_input_without_sending_it(self):
        ended = subprocess.Popen(["/usr/bin/true"])
        ended.wait()

        def leave_an_active_curtain(directory):
            # Written by an owner that is gone, whether or not another MacControl.app runs now.
            path = os.path.join(directory, "status")
            with open(path, "w") as status:
                status.write(f"active\n{time.time()}\n{ended.pid}\n{time.time() - 60}\n{str(uuid.uuid4()).upper()}\n")
            os.chmod(path, 0o600)

        before, *inputs, after = self.answers([
            ("mac_curtain_status", {}),
            ("mac_key", {"key": "a"}),
            ("mac_type_text", {"text": "x", "app": "Finder"}),
            ("mac_mouse", {"action": "click", "x": 1, "y": 1}),
            ("mac_ax_action", {"ref": "zzzzzz.1", "action": "press"}),
            ("mac_curtain_status", {}),
        ], prepare=leave_an_active_curtain)
        self.assertEqual((before["state"], after["state"]), ("fault", "fault"))
        for answer in inputs:
            self.assertEqual({key: answer["error"][key] for key in ("code", "delivered", "retry")},
                             {"code": "SETUP_PROBLEM", "delivered": False, "retry": "user"})

    @unittest.skipUnless(os.environ.get("MAC_CONTROL_TEST_STATE_SERVER") or len(sys.argv) > 2, "no test-state server was given")
    def test_the_test_server_keeps_its_locks_in_its_own_folder(self):
        # MacControl.app holds the real input lock while agents are paused, and every call here would wait for it.
        taken = []

        def take_the_input_lock(directory):
            lock = open(os.path.join(os.path.dirname(directory), "mac-control-input.lock"), "w")
            os.chmod(lock.name, 0o600)
            fcntl.flock(lock, fcntl.LOCK_EX)
            taken.append(lock)
            with open(os.path.join(directory, USER_HANDOFF_STATE_FILE), "w") as state:
                state.write(f"1\nresumed\n{str(uuid.uuid4()).upper()}\n")
            os.chmod(state.name, 0o600)

        try:
            answer, = self.answers([("mac_key", {"key": "a"})], prepare=take_the_input_lock)
        finally:
            for lock in taken:
                lock.close()
        self.assertEqual((answer["error"]["code"], answer["error"]["delivered"]), ("BUSY", False))

    @unittest.skipUnless(os.environ.get("MAC_CONTROL_TEST_STATE_SERVER") or len(sys.argv) > 2, "no test-state server was given")
    def test_a_person_in_control_stops_input_without_sending_it(self):
        def pause(directory):
            path = os.path.join(directory, USER_HANDOFF_STATE_FILE)
            with open(path, "w") as state:
                state.write(f"1\npaused\n{str(uuid.uuid4()).upper()}\n")
            os.chmod(path, 0o600)

        for answer in self.answers([
            ("mac_key", {"key": "a"}),
            ("mac_type_text", {"text": "x", "app": "Finder"}),
            ("mac_mouse", {"action": "click", "x": 1, "y": 1}),
        ], prepare=pause):
            self.assertEqual((answer["error"]["code"], answer["error"]["delivered"]), ("SETUP_PROBLEM", False))
            self.assertIn("paused", answer["error"]["message"].lower())


class MCPProtocolTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.menu_app_build = running_menu_app_build()
        cls.browser_socket_directory = tempfile.TemporaryDirectory(prefix="mcpb-", dir="/private/tmp")
        os.chmod(cls.browser_socket_directory.name, 0o700)
        cls.addClassCleanup(cls.browser_socket_directory.cleanup)
        browser_socket_path = os.path.join(cls.browser_socket_directory.name, "bridge.sock")
        environment = os.environ.copy()
        environment["MACCONTROL_BROWSER_BRIDGE_SOCKET_PATH"] = browser_socket_path
        if TEST_STATE_SERVER:
            state = make_test_state(os.path.join(cls.browser_socket_directory.name, "state"), always=[{}])
            environment[TEST_STATE_VARIABLE] = state
        cls.process = subprocess.Popen(
            [TEST_STATE_SERVER or SERVER],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=environment,
        )
        cls.addClassCleanup(cls._close_process)
        cls.next_id = 0
        if not TEST_STATE_SERVER and is_user_handoff_paused():
            cls._close_process()
            raise unittest.SkipTest(
                "live MCP protocol tests skipped: user handoff is paused in this macOS user session"
            )
        if not TEST_STATE_SERVER and not is_whole_screen_approved():
            cls._close_process()
            raise unittest.SkipTest(
                "live MCP protocol tests skipped: the whole screen is not always allowed in MacControl.app"
            )
        cls.initialize_response = cls.request("initialize", {"protocolVersion": "2025-11-25"})
        if "result" not in cls.initialize_response:
            raise AssertionError("MCP initialization failed before protocol tests began")
        cls.process.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
        cls.process.stdin.flush()
        cls.initial_status_response = cls.request("tools/call", {"name": "mac_status", "arguments": {}})
        cls.initial_curtain_response = cls.request("tools/call", {"name": "mac_curtain_status", "arguments": {}})
        status = json.loads(cls.initial_status_response["result"]["content"][0]["text"])
        curtain = json.loads(cls.initial_curtain_response["result"]["content"][0]["text"])
        if is_locked_desktop_unavailable(status, curtain):
            cls._close_process()
            if desktop_session_missing(status):
                raise unittest.SkipTest(f"desktop-dependent MCP protocol tests skipped: {NO_DESKTOP_SESSION}")
            raise unittest.SkipTest(
                "desktop-dependent MCP protocol tests skipped: screen_locked=true, display_available=false, "
                "Curtain fault, native_screen_locked=true, display_count=0"
            )
        cls.legacy_incompatible_owner = is_verified_legacy_mixture(cls.menu_app_build, status, curtain)
        if curtain["state"] == "fault" and not cls.legacy_incompatible_owner:
            raise AssertionError(
                "unexpected curtain fault; only a positively observed pre-build-41 menu app "
                "with the incompatible-owner diagnostic is a legacy mixture"
            )
        if LEGACY_OWNER_MISMATCH in curtain["message"] and not cls.legacy_incompatible_owner:
            raise AssertionError("incompatible-owner diagnostic did not match independently observed legacy metadata")
        if cls.legacy_incompatible_owner and "paused" not in curtain["message"].lower():
            raise AssertionError("verified legacy-owner fault did not report that agent actions are paused")

    def require_compatible_curtain_owner(self, behavior):
        if self.__class__.legacy_incompatible_owner:
            self.skipTest(
                f"{behavior} requires a compatible curtain owner; "
                "the verified legacy-owner branch is covered by test_20"
            )

    @classmethod
    def tearDownClass(cls):
        cls._close_process()

    @classmethod
    def _close_process(cls):
        process = getattr(cls, "process", None)
        if process is None:
            return
        process.stdin.close()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(timeout=5)
        process.stdout.close()
        process.stderr.close()
        cls.process = None

    @classmethod
    def request(cls, method, params=None):
        cls.next_id += 1
        message = {"jsonrpc": "2.0", "id": cls.next_id, "method": method}
        if params is not None:
            message["params"] = params
        cls.process.stdin.write(json.dumps(message) + "\n")
        cls.process.stdin.flush()
        result = json.loads(cls.process.stdout.readline())
        assert result["id"] == cls.next_id
        return result

    def test_01_initialize_and_tools(self):
        response = self.__class__.initialize_response
        self.assertEqual(response["result"]["protocolVersion"], "2025-11-25")
        self.assertIn("tools", response["result"]["capabilities"])
        self.assertEqual(response["result"]["serverInfo"]["version"], APP_VERSION)
        instructions = response["result"]["instructions"]
        self.assertIn("inspect the returned image", instructions)
        self.assertIn("include_accessibility=true", instructions)
        self.assertIn("AX succeeds without pixels", instructions)
        self.assertIn("method=mouse", instructions)
        self.assertIn("mac_computer_use", instructions)
        self.assertIn("mac_computer_use action=click", instructions)
        self.assertIn("two tools’ screenshot IDs are not interchangeable", instructions)
        self.assertIn("fresh screenshot_id", instructions)
        self.assertIn("do not blindly repeat Enter", instructions)
        self.assertIn("Secure Event Input", instructions)
        self.assertIn("does not inspect control password roles", instructions)
        self.assertIn("may be unidentifiable", instructions)
        self.assertNotIn("secure fields are refused", instructions.lower())
        self.assertIn("each visual screenshot authorizes only one input attempt", instructions)
        self.assertIn("process-targeted key events", instructions)
        self.assertIn("may be unavailable", instructions)
        self.assertIn("call mac_prepare_web_accessibility for that named app", instructions)
        self.assertIn("AX cannot locate or operate a visible control", instructions)
        self.assertIn("prefer mac_computer_use", instructions)
        self.assertIn("exact target app and action=screenshot, background:true", instructions)
        self.assertIn("fresh, unexpired screenshot_id", instructions)
        self.assertIn(
            "one mac_computer_use action at a time against the same app/window and background:true",
            instructions,
        )
        self.assertIn("Inspect the returned image before any next action", instructions)
        self.assertIn("never reuse a stale ID", instructions)
        self.assertIn(
            "mac_computer_use screenshot IDs are distinct from mac_screenshot/mac_screenshot_markup IDs used by mac_mouse",
            instructions,
        )
        self.assertIn("secure-input, protected-authentication, and password protections", instructions)
        self.assertIn("never blindly retry an action whose outcome may be unknown", instructions)
        self.assertIn("as a secondary fallback only when mac_computer_use is unavailable", instructions)
        self.assertIn("mac_mouse background:true, method=mouse", instructions)
        self.assertIn("mac_computer_use action=type or action=key with the latest fresh screenshot_id", instructions)
        self.assertIn("inspect its returned image before continuing", instructions)
        self.assertIn("before each legacy input, capture and inspect a fresh screenshot", instructions)
        self.assertIn("only for one legacy mac_mouse, mac_key, or mac_type_text action", instructions)
        self.assertIn("same app and background:true", instructions)
        self.assertIn("obtain a new legacy screenshot_id for it", instructions)
        self.assertIn("Never pass a mac_computer_use screenshot_id to legacy mac_mouse/mac_key/mac_type_text", instructions)

        listed = self.request("tools/list")["result"]["tools"]
        listed_by_name = {tool["name"]: tool for tool in listed}
        self.assertEqual(
            {tool["name"] for tool in listed},
            {
                "mac_status", "mac_diagnostics", "mac_curtain_status", "mac_curtain_enable", "mac_request_control_return", "mac_list_apps", "mac_menu_bar_extras", "mac_dock_app_item", "mac_launch_app", "mac_screenshot", "mac_screenshot_markup", "mac_request_screen_recording", "mac_ui_tree", "mac_dialog_inspect", "mac_menu_resolve", "mac_prepare_web_accessibility", "mac_ax_action", "mac_ax_select_text", "mac_find", "mac_wait", "mac_window", "mac_agent_display", "mac_record_start",
                "mac_record_status", "mac_record_stop", "mac_mouse", "mac_scroll", "mac_type_text", "mac_paste_file", "mac_paste_clipboard", "mac_key",
                "mac_computer_use",
                "mac_browser_tabs", "mac_browser_snapshot", "mac_browser_action",
                "mac_browser_navigate", "mac_browser_download", "mac_browser_download_status",
            },
        )
        check_tool_descriptions(self, listed)
        check_output_schemas(self, listed)
        menu_extras = listed_by_name["mac_menu_bar_extras"]
        self.assertEqual(menu_extras["inputSchema"]["required"], ["app"])
        self.assertEqual(set(menu_extras["inputSchema"]["properties"]), {"app"})
        self.assertEqual(menu_extras["inputSchema"]["properties"]["app"]["maxLength"], 200)
        self.assertFalse(menu_extras["inputSchema"]["additionalProperties"])
        self.assertEqual(menu_extras["outputSchema"]["properties"]["status"]["enum"],
                         ["found", "none", "unknown", "unavailable"])
        self.assertEqual(menu_extras["outputSchema"]["properties"]["app"]["type"], ["string", "null"])
        self.assertEqual(menu_extras["outputSchema"]["properties"]["bundle_id"]["type"], ["string", "null"])
        self.assertEqual(menu_extras["outputSchema"]["properties"]["pid"]["type"], ["integer", "null"])
        self.assertEqual(menu_extras["outputSchema"]["properties"]["items"]["maxItems"], 32)
        extra_item = menu_extras["outputSchema"]["properties"]["items"]["items"]
        self.assertEqual(set(extra_item["properties"]), {"index", "label", "label_truncated"})
        self.assertEqual(extra_item["properties"]["label"]["maxLength"], 120)
        self.assertTrue(menu_extras["annotations"]["readOnlyHint"])
        self.assertFalse(menu_extras["annotations"].get("destructiveHint", False))
        self.assertFalse(menu_extras["annotations"].get("idempotentHint", False))
        for phrase in ("NSAccessibilityExtrasMenuBarAttribute", "does not query system-wide",
                       "does not activate the app", "AXValue", "Safari is excluded"):
            self.assertIn(phrase, menu_extras["description"])
        for forbidden in ("path", "screenshot", "value", "actions", "ref"):
            self.assertNotIn(forbidden, menu_extras["outputSchema"]["properties"])
        dock_app_item = listed_by_name["mac_dock_app_item"]
        self.assertEqual(dock_app_item["inputSchema"]["required"], ["app"])
        self.assertEqual(set(dock_app_item["inputSchema"]["properties"]), {"app"})
        self.assertEqual(dock_app_item["inputSchema"]["properties"]["app"]["maxLength"], 200)
        self.assertFalse(dock_app_item["inputSchema"]["additionalProperties"])
        self.assertEqual(dock_app_item["outputSchema"]["properties"]["status"]["enum"],
                         ["found", "none", "unknown", "unavailable"])
        dock_item = dock_app_item["outputSchema"]["properties"]["item"]
        self.assertEqual(dock_item["type"], ["object", "null"])
        self.assertEqual(set(dock_item["properties"]), {"index", "label", "label_truncated"})
        self.assertEqual(dock_item["properties"]["index"]["maximum"], 256)
        self.assertEqual(dock_item["properties"]["label"]["maxLength"], 120)
        self.assertTrue(dock_app_item["annotations"]["readOnlyHint"])
        for phrase in ("unique running-title correlation", "AXDockItem", "AXApplicationDockItem",
                       "AXIsApplicationRunning", "does not read AXURL or AXValue"):
            self.assertIn(phrase, dock_app_item["description"])
        browser_snapshot = listed_by_name["mac_browser_snapshot"]
        snapshot_item = browser_snapshot["outputSchema"]["properties"]["items"]["items"]
        self.assertEqual(snapshot_item["type"], "object")
        self.assertEqual(snapshot_item["properties"]["file_selected"]["type"], "boolean")
        self.assertNotIn("file_selected", snapshot_item["required"])
        self.assertIn("file list is non-empty", snapshot_item["properties"]["file_selected"]["description"])
        browser_cursor = browser_snapshot["inputSchema"]["properties"]["content_cursor"]
        self.assertEqual(browser_cursor["type"], "string")
        self.assertEqual(browser_cursor["maxLength"], 52)
        self.assertEqual(browser_cursor["pattern"], r"^bcp-[0-9a-f]{48}$")
        self.assertIn("include_content:true", browser_cursor["description"])
        self.assertIn("single-use", browser_cursor["description"].lower())
        self.assertEqual(browser_snapshot["outputSchema"]["properties"]["next_content_cursor"]["pattern"],
                         r"^bcp-[0-9a-f]{48}$")
        self.assertIn("400 characters", browser_snapshot["description"])
        self.assertIn("no scrolling", browser_snapshot["description"])
        self.assertTrue(browser_snapshot["annotations"]["readOnlyHint"])
        browser_action = listed_by_name["mac_browser_action"]
        action_input = browser_action["inputSchema"]
        action_output = browser_action["outputSchema"]
        self.assertFalse(action_input["additionalProperties"])
        self.assertEqual(action_output["properties"]["fallback"]["enum"], ["computer_use_visual"])
        self.assertNotIn("fallback", action_output["required"])
        self.assertIn("fresh mac_computer_use screenshot", action_output["properties"]["fallback"]["description"])
        self.assertIn("native file chooser", browser_action["description"])
        self.assertIn("select_option only", action_input["properties"]["text"]["description"])
        for name in ("path", "filename", "file_name", "file_bytes", "file_contents"):
            self.assertNotIn(name, action_input["properties"])
            self.assertNotIn(name, action_output["properties"])
        browser_navigation = listed_by_name["mac_browser_navigate"]
        self.assertEqual(browser_navigation["inputSchema"]["required"], ["browser", "tab_id", "url"])
        self.assertEqual(browser_navigation["inputSchema"]["properties"]["url"]["maxLength"], 4096)
        self.assertIn("HTTP(S)", browser_navigation["inputSchema"]["properties"]["url"]["description"])
        self.assertIn("current page and destination origin", browser_navigation["description"])
        self.assertIn("no tab is created", browser_navigation["description"])
        self.assertIn("Cancellation after dispatch returns no tool result", browser_navigation["description"])
        self.assertFalse(browser_navigation["annotations"]["readOnlyHint"])
        self.assertTrue(browser_navigation["annotations"]["destructiveHint"])
        self.assertFalse(browser_navigation["annotations"]["idempotentHint"])
        self.assertTrue(browser_navigation["annotations"]["openWorldHint"])
        self.assertEqual(browser_navigation["outputSchema"]["properties"]["delivered"]["type"], ["boolean", "null"])
        self.assertEqual(browser_navigation["outputSchema"]["properties"]["verified"]["type"], "boolean")
        browser_download = listed_by_name["mac_browser_download"]
        self.assertEqual(browser_download["inputSchema"]["required"], ["browser", "tab_id", "url"])
        self.assertEqual(browser_download["outputSchema"]["properties"]["download_ref"]["type"], ["string", "null"])
        self.assertEqual(browser_download["outputSchema"]["properties"]["download_ref"]["pattern"], r"^bcd-[0-9a-f]{48}$")
        self.assertEqual(browser_download["outputSchema"]["properties"]["destination"]["enum"], ["browser_default_downloads"])
        self.assertFalse(browser_download["annotations"]["readOnlyHint"])
        self.assertTrue(browser_download["annotations"]["destructiveHint"])
        self.assertFalse(browser_download["annotations"]["idempotentHint"])
        self.assertTrue(browser_download["annotations"]["openWorldHint"])
        self.assertIn("normal cookies", browser_download["description"])
        self.assertIn("Chrome or Firefox", browser_download["description"])
        self.assertIn("browser download manager", browser_download["description"])
        browser_download_status = listed_by_name["mac_browser_download_status"]
        self.assertEqual(browser_download_status["inputSchema"]["required"], ["browser", "tab_id", "download_ref"])
        self.assertEqual(browser_download_status["inputSchema"]["properties"]["download_ref"]["pattern"], r"^bcd-[0-9a-f]{48}$")
        self.assertTrue(browser_download_status["annotations"]["readOnlyHint"])
        self.assertFalse(browser_download_status["annotations"]["destructiveHint"])
        self.assertIn("never opens, cancels, removes", browser_download_status["description"])
        self.assertIn("Safari", browser_download_status["description"])
        curtain_enable = next(tool for tool in listed if tool["name"] == "mac_curtain_enable")
        self.assertEqual(curtain_enable["inputSchema"], {"type": "object", "properties": {}, "additionalProperties": False})
        self.assertEqual(curtain_enable["outputSchema"]["properties"]["state"]["enum"], ["active"])
        self.assertFalse(curtain_enable["annotations"]["readOnlyHint"])
        self.assertFalse(curtain_enable["annotations"]["destructiveHint"])
        self.assertFalse(curtain_enable["annotations"]["openWorldHint"])
        self.assertNotIn("mac_curtain_disable", {tool["name"] for tool in listed})

        list_apps = next(tool for tool in listed if tool["name"] == "mac_list_apps")
        self.assertTrue(list_apps["annotations"]["readOnlyHint"])
        self.assertEqual(list_apps["outputSchema"]["properties"]["apps"]["items"]["properties"]["activation_policy"]["enum"], ["regular", "accessory"])
        launch_app = next(tool for tool in listed if tool["name"] == "mac_launch_app")
        self.assertEqual(launch_app["inputSchema"]["required"], ["bundle_id"])
        self.assertIn("Default true", launch_app["inputSchema"]["properties"]["background"]["description"])
        self.assertIn("without a reopen event", launch_app["outputSchema"]["properties"]["launched"]["description"])
        self.assertIn("Accessibility confirms this PID", launch_app["outputSchema"]["properties"]["active"]["description"])
        self.assertFalse(launch_app["annotations"]["readOnlyHint"])
        self.assertFalse(launch_app["annotations"]["destructiveHint"])
        self.assertFalse(launch_app["annotations"]["openWorldHint"])
        self.assertFalse(launch_app["annotations"]["idempotentHint"])
        agent_display = listed_by_name["mac_agent_display"]
        self.assertEqual(agent_display["inputSchema"]["properties"]["action"]["enum"],
                         ["list", "move", "restore"])
        self.assertEqual(agent_display["inputSchema"]["properties"]["action"]["description"],
                         "List restore records, move a window to the agent display, or restore a saved window.")
        self.assertFalse(agent_display["inputSchema"]["additionalProperties"])
        self.assertEqual(agent_display["outputSchema"]["required"],
                         ["action", "enabled", "records", "message"])
        record_schema = agent_display["outputSchema"]["properties"]["records"]["items"]
        self.assertEqual(record_schema["required"], [
            "record_id", "pid", "window_id", "phase", "source_display_id", "original_frame",
            "agent_display_id", "agent_display_frame", "placed_frame",
        ])
        for rectangle_name in ("agent_display_frame", "placed_frame"):
            rectangle_schema = record_schema["properties"][rectangle_name]
            self.assertEqual(rectangle_schema["type"], ["object", "null"])
            self.assertEqual(rectangle_schema["properties"], {
                "x": {"type": "number"},
                "y": {"type": "number"},
                "width": {"type": "number"},
                "height": {"type": "number"},
            })
            self.assertEqual(rectangle_schema["required"], ["x", "y", "width", "height"])
            self.assertIs(rectangle_schema["additionalProperties"], False)
        self.assertIn("record", agent_display["outputSchema"]["properties"])
        self.assertFalse(agent_display["annotations"]["readOnlyHint"],
                         "the mixed-action tool must not advertise list as read-only for move/restore")
        self.assertFalse(agent_display["annotations"]["destructiveHint"])
        self.assertFalse(agent_display["annotations"]["idempotentHint"])
        self.assertFalse(agent_display["annotations"]["openWorldHint"])

    def test_02_status_reports_permissions_without_requesting_them(self):
        response = self.__class__.initial_status_response
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        check_structured_result(self, listed["mac_status"], response["result"])
        info = json.loads(response["result"]["content"][0]["text"])
        self.assertIsInstance(info["screen_recording"], bool)
        self.assertIsInstance(info["accessibility"], bool)
        self.assertIsInstance(info["display_available"], bool)
        self.assertIsInstance(info["screen_locked"], bool)
        self.assertEqual(info["screen_locked"], info["screen_locked_reason"] is not None)
        self.assertIsInstance(info["desktop_session_available"], bool)
        if not info["desktop_session_available"]:
            self.assertTrue(info["screen_locked"])
        self.assertIn(info["curtain_state"], {"off", "preparing", "active", "releasing", "fault"})
        self.assertIsInstance(info["input_paused"], bool)
        observations = info["computer_use_observations"]
        self.assertEqual(observations["scope"], "responding_helper")
        self.assertEqual(observations["retained_observations"], 0)
        self.assertEqual(observations["estimated_image_bytes"], 0)
        self.assertEqual(observations["maximum_observations"], 6)
        self.assertGreater(observations["maximum_estimated_image_bytes"], 0)
        self.assertGreater(observations["maximum_age_seconds"], 0)
        self.assertIsInstance(info["main_display"]["width"], (int, float))
        self.assertEqual([d["index"] for d in info["displays"]], list(range(1, len(info["displays"]) + 1)))
        if info["displays"]:
            self.assertTrue(info["displays"][0]["main"])
            self.assertEqual(sum(d["main"] for d in info["displays"]), 1)

        curtain_response = self.__class__.initial_curtain_response
        check_structured_result(self, listed["mac_curtain_status"], curtain_response["result"])
        curtain = json.loads(curtain_response["result"]["content"][0]["text"])
        self.assertIn(curtain["state"], {"off", "preparing", "active", "releasing", "fault"})
        self.assertIsInstance(curtain["native_screen_locked"], bool)
        self.assertIsInstance(curtain["display_count"], int)
        self.assertEqual(info["curtain_state"], curtain["state"])
        self.assertEqual(
            self.__class__.legacy_incompatible_owner,
            is_verified_legacy_mixture(self.__class__.menu_app_build, info, curtain),
        )

    def test_03_capability_diagnostics_are_bounded_and_nonprompting(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_diagnostics"]
        self.assertTrue(tool["annotations"]["readOnlyHint"])
        self.assertEqual(tool["inputSchema"]["type"], "object")
        self.assertEqual(set(tool["inputSchema"]["properties"]), {"probe_browser_extensions"})
        self.assertEqual(tool["inputSchema"]["properties"]["probe_browser_extensions"]["type"], "boolean")
        self.assertFalse(tool["inputSchema"]["additionalProperties"])
        self.assertLessEqual(len(tool["description"]), 800)
        self.assertIn("Default: no TCC requests", tool["description"])
        self.assertIn("probe_browser_extensions set to exact boolean true", tool["description"])
        self.assertIn("Safari is not probed", tool["description"])
        self.assertIn("Safari poller-count registrations are anonymous in-memory presence only", tool["description"])
        self.assertIn("Agent-display paths are unverified", tool["description"])
        self.assertIn("exact path match the standalone installed Helper", tool["description"])
        helper_schema = tool["outputSchema"]["properties"]["installed_helper"]["properties"]
        self.assertEqual(helper_schema["status"]["enum"], ["unknown", "verified"])
        self.assertEqual(
            helper_schema["error_code"]["enum"],
            ["none", "installed_helper_identity_not_verified", "installed_helper_version_invalid"],
        )
        bridge_schemas = tool["outputSchema"]["properties"]["browser_bridges"]["properties"]
        registration_enum = ["unknown", "no_peer_registered", "peer_registered_unverified"]
        self.assertEqual(
            bridge_schemas["chrome"]["properties"]["in_memory_registration_evidence"]["enum"],
            registration_enum,
        )
        self.assertEqual(
            bridge_schemas["firefox"]["properties"]["in_memory_registration_evidence"]["enum"],
            registration_enum,
        )
        for browser in ("chrome", "firefox"):
            self.assertEqual(
                bridge_schemas[browser]["properties"]["extension_connection_status"]["enum"],
                ["unknown", "responding"],
            )
            self.assertIn(
                "fixed diagnostics ping acknowledgement",
                bridge_schemas[browser]["properties"]["extension_connection_status"]["description"],
            )
            self.assertEqual(
                bridge_schemas[browser]["properties"]["error_code"]["enum"],
                ["extension_connection_not_probed", "none", "no_connected_peer", "probe_timed_out",
                 "probe_pending", "bridge_busy", "invalid_probe_response", "probe_unavailable"],
            )
        self.assertEqual(
            bridge_schemas["safari"]["properties"]["in_memory_registration_evidence"]["enum"],
            registration_enum,
        )
        self.assertIn(
            "does not prove extension reachability",
            bridge_schemas["safari"]["properties"]["in_memory_registration_evidence"]["description"],
        )
        virtual_display_schema = tool["outputSchema"]["properties"]["virtual_display"]["properties"]
        self.assertEqual(
            virtual_display_schema["runtime_class_presence"]["enum"],
            ["all_present", "one_or_more_missing"],
        )
        self.assertEqual(
            virtual_display_schema["method_signature_compatibility"]["enum"],
            ["not_checked", "all_match", "mismatch"],
        )
        self.assertIn(
            "does not prove creation, movement, or restoration works",
            virtual_display_schema["method_signature_compatibility"]["description"],
        )
        self.assertEqual(virtual_display_schema["evidence_scope"]["enum"], ["class_and_method_metadata"])
        self.assertIn(
            "does not mean that a virtual display can be created or restored",
            virtual_display_schema["runtime_class_presence"]["description"],
        )
        self.assertEqual(virtual_display_schema["implementation_status"]["enum"], ["path_present_unverified"])
        self.assertIn("code paths are included", virtual_display_schema["implementation_status"]["description"])
        self.assertIn("matching method metadata do not prove",
                      virtual_display_schema["implementation_status"]["description"])
        self.assertEqual(virtual_display_schema["test_status"]["enum"], ["not_tested"])
        self.assertIn("have not been tested", virtual_display_schema["test_status"]["description"])
        self.assertEqual(
            virtual_display_schema["error_code"]["enum"],
            ["none", "required_runtime_class_unavailable", "required_runtime_method_signature_mismatch"],
        )
        response = self.request("tools/call", {"name": "mac_diagnostics", "arguments": {}})["result"]
        check_structured_result(self, tool, response)
        report = json.loads(response["content"][0]["text"])
        self.assertEqual(set(report), {
            "schema_version", "runtime", "installed_helper", "permissions", "browser_bridges",
            "capture_methods", "virtual_display", "client_approval", "app_verifications",
        })
        self.assertEqual(report["schema_version"], 1)
        self.assertEqual(report["runtime"]["version"], APP_VERSION)
        self.assertEqual(report["installed_helper"]["status"], "unknown")
        self.assertIsNone(report["installed_helper"]["version"])
        self.assertIsNone(report["installed_helper"]["matches_runtime"])
        self.assertEqual(report["installed_helper"]["error_code"], "installed_helper_identity_not_verified")
        self.assertIn(report["permissions"]["accessibility"], {"granted", "not_granted"})
        self.assertIn(report["permissions"]["screen_recording"], {"granted", "not_granted"})
        for browser, bridge in report["browser_bridges"].items():
            self.assertEqual(set(bridge), {
                "server_component_status", "extension_connection_status",
                "in_memory_registration_evidence", "error_code",
            })
            self.assertEqual(bridge["server_component_status"], "included")
            self.assertEqual(bridge["extension_connection_status"], "unknown")
            self.assertIn(bridge["in_memory_registration_evidence"], {
                "unknown", "no_peer_registered", "peer_registered_unverified",
            })
        for capture in report["capture_methods"].values():
            self.assertIn(capture["runtime_loadability"], {"available", "unavailable"})
            self.assertEqual(capture["test_status"], "not_tested")
        virtual_display = report["virtual_display"]
        self.assertIn(virtual_display["runtime_class_presence"], {"all_present", "one_or_more_missing"})
        self.assertIn(virtual_display["method_signature_compatibility"], {"not_checked", "all_match", "mismatch"})
        self.assertEqual(virtual_display["evidence_scope"], "class_and_method_metadata")
        self.assertEqual(virtual_display["implementation_status"], "path_present_unverified")
        self.assertEqual(virtual_display["test_status"], "not_tested")
        self.assertIn(virtual_display["error_code"], {
            "none", "required_runtime_class_unavailable", "required_runtime_method_signature_mismatch"
        })
        report_text = json.dumps(virtual_display, sort_keys=True)
        self.assertNotIn("CGVirtualDisplay", report_text)
        self.assertNotIn("setName:", report_text)
        self.assertNotIn("{CGSize=dd}", report_text)
        self.assertNotIn("/System/Library", report_text)
        self.assertEqual(report["client_approval"]["status"], "unknown")
        self.assertEqual(report["app_verifications"]["status"], "unknown")

        opt_in_response = self.request("tools/call", {
            "name": "mac_diagnostics", "arguments": {"probe_browser_extensions": True}
        })["result"]
        check_structured_result(self, tool, opt_in_response)
        opt_in_report = json.loads(opt_in_response["content"][0]["text"])
        self.assertEqual(opt_in_report["browser_bridges"]["chrome"]["extension_connection_status"], "unknown")
        self.assertEqual(opt_in_report["browser_bridges"]["chrome"]["error_code"], "no_connected_peer")
        self.assertEqual(opt_in_report["browser_bridges"]["firefox"]["extension_connection_status"], "unknown")
        self.assertEqual(opt_in_report["browser_bridges"]["firefox"]["error_code"], "no_connected_peer")
        self.assertEqual(opt_in_report["browser_bridges"]["safari"]["extension_connection_status"], "unknown")
        self.assertEqual(opt_in_report["browser_bridges"]["safari"]["error_code"], "extension_connection_not_probed")
        self.assertEqual(opt_in_report["client_approval"]["status"], "unknown")
        self.assertEqual(opt_in_report["app_verifications"]["status"], "unknown")
        self.assertIsNone(report["app_verifications"]["verified_count"])

    def test_browser_tools_reach_unconnected_extension_with_compatible_owner(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        self.require_compatible_curtain_owner("browser extension result")
        response = self.request("tools/call", {"name": "mac_browser_tabs", "arguments": {"browser": "chrome"}})["result"]
        check_structured_result(self, listed["mac_browser_tabs"], response)
        result = json.loads(response["content"][0]["text"])
        self.assertFalse(result["connected"])
        self.assertTrue(result["user_action_required"])
        self.assertEqual(result["tabs"], [])
        self.assertIn("extension popup", result["message"])

    def test_list_apps_returns_running_gui_inventory_without_windows(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        status_response = self.request("tools/call", {"name": "mac_status", "arguments": {}})["result"]
        status = json.loads(status_response["content"][0]["text"])
        if self.__class__.legacy_incompatible_owner:
            self.skipTest("GUI app inventory requires a compatible curtain owner; see test_20")
        if status["curtain_state"] in {"preparing", "releasing"}:
            self.skipTest("the current session cannot safely query GUI app inventory")
        self.assertNotEqual(status["curtain_state"], "fault", "an unclassified curtain fault must fail")
        response = self.request("tools/call", {"name": "mac_list_apps", "arguments": {}})["result"]
        check_structured_result(self, listed["mac_list_apps"], response)
        result = json.loads(response["content"][0]["text"])
        self.assertEqual(result["count"], len(result["apps"]))
        for app in result["apps"]:
            self.assertIn(app["activation_policy"], {"regular", "accessory"})
            self.assertIsInstance(app["pid"], int)
            self.assertIsInstance(app["active"], bool)
            self.assertIsInstance(app["hidden"], bool)

    def test_03_invalid_actions_cannot_send_input(self):
        calls = [
            ("mac_mouse", {"action": "click", "x": 0, "y": 0}),
            ("mac_scroll", {"vertical": 21}),
            ("mac_type_text", {"text": ""}),
            ("mac_key", {"key": "launchpad"}),
            ("mac_computer_use", {}),
            ("mac_computer_use", {"app": "TextEdit"}),
            ("mac_computer_use", {"app": "TextEdit", "action": "launch"}),
            ("mac_computer_use", {"app": "TextEdit", "action": "screenshot", "unknown": True}),
            ("mac_computer_use", {"app": "TextEdit", "action": "screenshot", "window_id": True}),
            ("mac_computer_use", {"app": "TextEdit", "action": "click", "x": True, "y": 10,
                                   "screenshot_id": "fixture"}),
            ("mac_computer_use", {"app": "TextEdit", "action": "type", "text": "x" * 2001,
                                   "screenshot_id": "fixture"}),
            ("mac_record_start", {"duration_seconds": 121}),
            ("mac_record_status", {"recording_id": "missing"}),
            ("mac_ui_tree", {"max_depth": 9}),
            ("mac_menu_resolve", {"app": "No Such App 7f3c", "path": []}),
            ("mac_menu_resolve", {"app": 42, "path": ["File"]}),
            ("mac_menu_resolve", {"app": "No Such App 7f3c", "path": ["File", ""]}),
            ("mac_ui_tree", {"root": "zzzzzz.1", "children_offset": True}),
            ("mac_ui_tree", {"root": "zzzzzz.1", "children_offset": 1.5}),
            ("mac_ui_tree", {"root": "zzzzzz.1", "children_offset": 1, "max_depth": 2}),
            ("mac_ui_tree", {"children_offset": 1}),
            ("mac_ui_tree", {"enable_web_accessibility": True}),
            ("mac_prepare_web_accessibility", {}),
            ("mac_prepare_web_accessibility", {"app": 42}),
            ("mac_prepare_web_accessibility", {"app": "TextEdit", "max_depth": True}),
            ("mac_prepare_web_accessibility", {"app": "TextEdit", "max_depth": 9}),
            ("mac_prepare_web_accessibility", {"app": "TextEdit", "root": "zzzzzz.1"}),
            ("mac_prepare_web_accessibility", {"app": "TextEdit", "children_offset": 0}),
            ("mac_launch_app", {"bundle_id": "/Applications/TextEdit.app"}),
            ("mac_launch_app", {"bundle_id": "https://example.com"}),
            ("mac_launch_app", {"bundle_id": "com.apple.TextEdit", "background": 1}),
            ("mac_launch_app", {"bundle_id": "com.apple.TextEdit", "url": "https://example.com"}),
            ("mac_screenshot_markup", {"redactions": [{"x": 0.9, "y": 0.2, "width": 0.2, "height": 0.2}]}),
            ("mac_screenshot_markup", {"annotations": [{"type": "rectangle", "x1": -0.1, "y1": 0.1, "x2": 0.5, "y2": 0.5}]}),
            ("mac_screenshot_markup", {"ocr": "yes"}),
            ("mac_screenshot_markup", {"redactions": [{"x": True, "y": 0, "width": 0.2, "height": 0.2}]}),
            ("mac_type_text", {"text": "x", "app": ""}),
            ("mac_type_text", {"text": "x", "app": "   "}),
            ("mac_type_text", {"text": "x", "app": "No Such App 7f3c"}),
            ("mac_key", {"key": "a", "app": "No Such App 7f3c"}),
            ("mac_ui_tree", {"app": 42}),
            ("mac_ui_tree", {"app": "No Such App 7f3c"}),
        ]
        for name, arguments in calls:
            with self.subTest(name=name):
                response = self.request("tools/call", {"name": name, "arguments": arguments})
                self.assertTrue(response["result"]["isError"])

    def test_browser_snapshot_cursor_arguments_are_rejected_before_bridge(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_browser_snapshot"]
        valid_shape = "bcp-" + "a" * 48
        cases = [
            ({"browser": "chrome", "tab_id": 7, "content_cursor": valid_shape},
             "content_cursor requires include_content:true."),
            ({"browser": "chrome", "tab_id": 7, "include_content": False, "content_cursor": valid_shape},
             "content_cursor requires include_content:true."),
            ({"browser": "chrome", "tab_id": 7, "include_content": True, "content_cursor": "forged"},
             "content_cursor is not a valid continuation token."),
        ]
        for arguments, expected_message in cases:
            with self.subTest(arguments=arguments):
                result = self.request("tools/call", {"name": "mac_browser_snapshot", "arguments": arguments})["result"]
                self.assertFalse(result.get("isError", False))
                check_structured_result(self, tool, result)
                payload = result["structuredContent"]
                self.assertEqual(payload["message"], expected_message)
                self.assertFalse(payload["user_action_required"])
                self.assertFalse(payload["connected"])
                self.assertNotIn("content", payload)

    def test_browser_navigation_rejects_invalid_arguments_before_bridge(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_browser_navigate"]
        cases = [
            ({"browser": "chrome", "tab_id": 7}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": 7, "url": "/relative"}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": 7, "url": "javascript:alert(1)"}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": 7, "url": "file:///tmp/page"}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": 7, "url": "https://user:pass@example.test/"}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": 7, "url": "https://@example.test/"}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": -1, "url": "https://example.test/"}, "tab_id must be a non-negative integer."),
        ]
        for arguments, expected_prefix in cases:
            with self.subTest(arguments=arguments):
                result = self.request("tools/call", {"name": "mac_browser_navigate", "arguments": arguments})["result"]
                self.assertFalse(result.get("isError", False))
                check_structured_result(self, tool, result)
                payload = result["structuredContent"]
                self.assertEqual(payload["source"], "mac-control", "invalid input must fail before bridge dispatch")
                self.assertFalse(payload["connected"])
                self.assertFalse(payload["delivered"])
                self.assertFalse(payload["outcome_unknown"])
                self.assertFalse(payload["verified"])
                self.assertFalse(payload["user_action_required"])
                self.assertTrue(payload["message"].startswith(expected_prefix))

    def test_browser_download_arguments_fail_closed_and_safari_is_explicitly_unsupported(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        start_tool = listed["mac_browser_download"]
        status_tool = listed["mac_browser_download_status"]
        cases = [
            ({"browser": "chrome", "tab_id": 7}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": 7, "url": "/relative"}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": 7, "url": "file:///tmp/secret"}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": 7, "url": "https://user:pass@example.test/file"}, "url must be an absolute HTTP(S) URL"),
            ({"browser": "chrome", "tab_id": -1, "url": "https://example.test/file"}, "tab_id must be a non-negative integer."),
        ]
        for arguments, expected_prefix in cases:
            with self.subTest(arguments=arguments):
                result = self.request("tools/call", {"name": "mac_browser_download", "arguments": arguments})["result"]
                self.assertFalse(result.get("isError", False))
                check_structured_result(self, start_tool, result)
                payload = result["structuredContent"]
                self.assertEqual(payload["source"], "mac-control", "invalid URL must fail before extension dispatch")
                self.assertEqual(payload["status"], "invalid")
                self.assertFalse(payload["connected"])
                self.assertFalse(payload["delivered"])
                self.assertFalse(payload["outcome_unknown"])
                self.assertIsNone(payload["download_ref"])
                self.assertTrue(payload["message"].startswith(expected_prefix))

        invalid_ref = self.request("tools/call", {"name": "mac_browser_download_status", "arguments": {
            "browser": "chrome", "tab_id": 7, "download_ref": "not-a-download-ref"}})["result"]
        self.assertFalse(invalid_ref.get("isError", False))
        check_structured_result(self, status_tool, invalid_ref)
        self.assertEqual(invalid_ref["structuredContent"]["source"], "mac-control")
        self.assertEqual(invalid_ref["structuredContent"]["status"], "unknown")
        self.assertIsNone(invalid_ref["structuredContent"]["download_ref"])

        for name, arguments, unknown, accepted in [
            ("mac_browser_download", {"browser": "chrome", "tab_id": 7,
                                      "url": "https://example.test/file", "filename": "chosen.pdf"},
             "filename", "browser, tab_id, url"),
            ("mac_browser_download_status", {"browser": "chrome", "tab_id": 7,
                                             "download_ref": "bcd-" + "a" * 48, "path": "/tmp/file"},
             "path", "browser, download_ref, tab_id"),
        ]:
            with self.subTest(name=name, unknown=unknown):
                response = self.request("tools/call", {"name": name, "arguments": arguments})["result"]
                self.assertTrue(response["isError"])
                error_text = response["content"][0]["text"]
                self.assertIn(f"{name} does not take {unknown}", error_text)
                self.assertIn(f"It accepts: {accepted}.", error_text)

        unsupported = self.request("tools/call", {"name": "mac_browser_download", "arguments": {
            "browser": "safari", "tab_id": 7, "url": "https://example.test/file"}})["result"]
        check_structured_result(self, start_tool, unsupported)
        self.assertEqual(unsupported["structuredContent"]["status"], "unsupported")
        self.assertIn("Safari download tracking is unsupported", unsupported["structuredContent"]["message"])

    def test_07_compatible_owner_checks_target_before_anything_else(self):
        # These fail on the app alone, before the screenshot, permission, or coordinate checks.
        self.require_compatible_curtain_owner("target-app validation ordering")
        for name, arguments in [
            ("mac_mouse", {"action": "click", "x": 0, "y": 0}),
            ("mac_scroll", {"vertical": 1}),
            ("mac_screenshot", {}),
            ("mac_screenshot_markup", {}),
        ]:
            for app, expected in [("No Such App 7f3c", "No running app"), (42, "non-empty app name")]:
                with self.subTest(name=name, app=app):
                    response = self.request("tools/call", {"name": name, "arguments": {**arguments, "app": app}})
                    self.assertTrue(response["result"]["isError"])
                    self.assertIn(expected, response["result"]["content"][0]["text"])

    def test_04_input_tools_accept_target_app(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        for name in ("mac_type_text", "mac_key", "mac_ui_tree", "mac_prepare_web_accessibility", "mac_mouse", "mac_scroll", "mac_screenshot", "mac_screenshot_markup"):
            with self.subTest(name=name):
                self.assertEqual(listed[name]["inputSchema"]["properties"]["app"]["type"], "string")

    def test_21_computer_use_schema(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_computer_use"]
        schema = tool["inputSchema"]
        properties = schema["properties"]
        self.assertEqual(schema["required"], ["app", "action"])
        self.assertFalse(schema["additionalProperties"])
        self.assertEqual(properties["action"]["enum"],
                         ["screenshot", "zoom", "wait_region", "click", "double_click", "triple_click", "right_click", "middle_click", "move", "drag", "scroll", "type", "key"])
        self.assertIn("read-only zoom crop", properties["action"]["description"])
        self.assertEqual(properties["region"]["required"], ["x", "y", "width", "height"])
        self.assertFalse(properties["region"]["additionalProperties"])
        self.assertIn("exact half-open crop rectangle", properties["region"]["description"])
        self.assertIn("same screenshot coordinate space", properties["region"]["description"])
        self.assertEqual(properties["app"]["type"], "string")
        self.assertEqual(properties["pid"]["type"], "integer")
        self.assertEqual(properties["pid"]["minimum"], 1)
        self.assertEqual(properties["pid"]["maximum"], 2147483647)
        self.assertNotIn("pid", schema["required"])
        self.assertIn("mac_list_apps", properties["pid"]["description"])
        self.assertEqual(properties["screenshot_id"]["type"], "string")
        self.assertEqual(properties["method"]["enum"], ["sky_click"])
        self.assertIn("exact fresh mac_computer_use screenshot_id", properties["method"]["description"])
        self.assertEqual(properties["hold_ms"]["type"], "integer")
        self.assertEqual(properties["hold_ms"]["minimum"], 1)
        self.assertEqual(properties["hold_ms"]["maximum"], 1000)
        self.assertIn("action=click or action=key", properties["hold_ms"]["description"])
        self.assertIn("modifier chord", properties["hold_ms"]["description"])
        self.assertIn("Every posted key and modifier", properties["hold_ms"]["description"])
        self.assertIn("method=sky_click", properties["hold_ms"]["description"])
        self.assertEqual(properties["keys"]["type"], "array")
        self.assertEqual(properties["keys"]["minItems"], 2)
        self.assertEqual(properties["keys"]["maxItems"], 4)
        self.assertEqual(properties["keys"]["items"]["type"], "string")
        self.assertTrue(properties["keys"]["uniqueItems"])
        self.assertIn("Requires hold_ms", properties["keys"]["description"])
        self.assertIn("mutually exclusive with key", properties["keys"]["description"])
        self.assertEqual(properties["repeat"]["type"], "integer")
        self.assertEqual(properties["repeat"]["minimum"], 1)
        self.assertEqual(properties["repeat"]["maximum"], 100)
        self.assertEqual(properties["repeat"]["default"], 1)
        self.assertIn("cannot be combined with hold_ms", properties["repeat"]["description"])
        self.assertEqual(properties["path"]["type"], "array")
        self.assertEqual(properties["path"]["minItems"], 1)
        self.assertEqual(properties["path"]["maxItems"], 32)
        self.assertIn("one mouse-down", properties["path"]["description"])
        self.assertFalse(properties["path"]["items"]["additionalProperties"])
        self.assertEqual(properties["path"]["items"]["required"], ["x", "y"])
        self.assertEqual(properties["path"]["items"]["properties"]["x"]["type"], "number")
        self.assertEqual(properties["path"]["items"]["properties"]["y"]["type"], "number")
        self.assertEqual(properties["background"]["type"], "boolean")
        self.assertEqual(properties["full_resolution"]["type"], "boolean")
        self.assertEqual(properties["wait_after_ms"]["type"], "integer")
        self.assertEqual(properties["wait_after_ms"]["minimum"], 0)
        self.assertEqual(properties["wait_after_ms"]["maximum"], 5000)
        self.assertEqual(properties["wait_after_ms"]["default"], 0)
        self.assertIn("Does not repeat input", properties["wait_after_ms"]["description"])
        self.assertEqual(properties["include_accessibility"]["type"], "boolean")
        self.assertIn("Default false", properties["include_accessibility"]["description"])
        self.assertIn("paired only if it matches", properties["include_accessibility"]["description"])
        self.assertEqual(properties["window_id"]["type"], "integer")
        self.assertEqual(properties["text"]["maxLength"], 2000)
        self.assertIn("screenshot_id", tool["description"])
        self.assertFalse(tool["annotations"]["readOnlyHint"])
        self.assertFalse(tool["annotations"].get("idempotentHint", False))
        output = tool["outputSchema"]
        for name in ("bundle_id", "pid", "window_id", "background", "full_resolution", "coordinate_space",
                     "mode", "window_frame", "presentation_frame", "width", "height", "image_width", "image_height", "screenshot_id",
                     "keyboard_ready", "event_posted", "delivered", "verified", "foreground_changed",
                     "code", "retry", "reason", "evidence", "next_step"):
            self.assertIn(name, output["properties"])
        for name in ("image_width", "image_height"):
            self.assertEqual(output["properties"][name]["type"], ["integer", "null"])
        self.assertEqual(output["properties"]["mode"]["enum"], ["background_window", "visible_desktop"])
        self.assertEqual(output["properties"]["screenshot_id"]["type"], ["string", "null"])
        self.assertEqual(output["properties"]["observation"]["properties"]["status"]["enum"],
                         ["paired", "partial", "unpaired", "image_only", "accessibility_only", "invalidated"])
        self.assertEqual(output["properties"]["accessibility"]["type"], ["object", "null"])
        self.assertEqual(output["properties"]["accessibility"]["properties"]["window_id"]["type"], ["integer", "null"])
        self.assertEqual(output["properties"]["capture_details"]["type"], "object")
        candidate_schema = output["properties"]["capture_details"]["properties"]["candidates"]["items"]
        self.assertEqual(candidate_schema["properties"]["window_id"]["type"], "integer")

    def test_24_computer_use_pid_rejects_malformed_values(self):
        for pid in (True, 0, -1, 2147483648):
            with self.subTest(pid=pid):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "screenshot", "pid": pid
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

    def test_25_computer_use_pid_rejects_app_pid_mismatch(self):
        self.require_compatible_curtain_owner("computer-use PID targeting")
        status_response = self.request("tools/call", {"name": "mac_status", "arguments": {}})["result"]
        status = json.loads(status_response["content"][0]["text"])
        if status["curtain_state"] != "off" or status["screen_locked"]:
            self.skipTest("PID target resolution requires an unlocked session with Screen Curtain off")

        inventory_response = self.request("tools/call", {"name": "mac_list_apps", "arguments": {}})["result"]
        inventory = json.loads(inventory_response["content"][0]["text"])
        regular_apps = [app for app in inventory["apps"]
                        if app["activation_policy"] == "regular" and app["pid"] > 0]
        if not regular_apps:
            self.skipTest("no regular running app is available for PID target validation")

        target = regular_apps[0]
        mismatch_response = self.request("tools/call", {"name": "mac_computer_use", "arguments": {
            "app": f"__pid_target_mismatch_{target['pid']}__",
            "action": "screenshot",
            "pid": target["pid"],
        }})
        self.assertTrue(mismatch_response["result"]["isError"])
        mismatch = json.loads(mismatch_response["result"]["content"][0]["text"])["error"]
        self.assertEqual(mismatch["code"], "APP_NOT_FOUND")
        self.assertIn("does not match", mismatch["message"])

    def test_26_computer_use_without_pid_preserves_legacy_ambiguity(self):
        self.require_compatible_curtain_owner("legacy computer-use app selection")
        status_response = self.request("tools/call", {"name": "mac_status", "arguments": {}})["result"]
        status = json.loads(status_response["content"][0]["text"])
        if status["curtain_state"] != "off" or status["screen_locked"]:
            self.skipTest("legacy target resolution requires an unlocked session with Screen Curtain off")
        inventory_response = self.request("tools/call", {"name": "mac_list_apps", "arguments": {}})["result"]
        inventory = json.loads(inventory_response["content"][0]["text"])
        regular_apps = [app for app in inventory["apps"]
                        if app["activation_policy"] == "regular" and app["pid"] > 0]

        by_bundle = {}
        by_name = {}
        for app in regular_apps:
            if app.get("bundle_id"):
                by_bundle.setdefault(app["bundle_id"].casefold(), []).append(app)
            if app.get("name"):
                by_name.setdefault(app["name"].casefold(), []).append(app)
        duplicate_bundle = next((apps[0]["bundle_id"] for apps in by_bundle.values() if len(apps) > 1), None)
        duplicate_name = next((apps[0]["name"] for apps in by_name.values() if len(apps) > 1), None)
        ambiguous_query = duplicate_bundle or duplicate_name
        if ambiguous_query is None:
            self.skipTest("no duplicate regular app is running to exercise legacy omitted-PID ambiguity")
        legacy = self.error_details("mac_computer_use", {
            "app": ambiguous_query,
            "action": "screenshot",
        })
        self.assertEqual(legacy["code"], "APP_AMBIGUOUS")

    def test_27_computer_use_sky_click_api_scope_and_token_guards(self):
        self.require_compatible_curtain_owner("computer-use SkyLight click API validation")
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        method = listed["mac_computer_use"]["inputSchema"]["properties"]["method"]
        self.assertEqual(method["enum"], ["sky_click"])
        self.assertIn("mac_mouse", method["description"])
        self.assertIn("physical cursor", method["description"])
        self.assertIn("No per-control AX lookup is done", method["description"])
        self.assertIn("third-party password fields may be unidentifiable", method["description"])

        for arguments in [
            {"app": "TextEdit", "action": "screenshot", "method": "sky_click"},
            {"app": "TextEdit", "action": "click", "method": "mouse"},
            {"app": "TextEdit", "action": "right_click", "method": "sky_click"},
            {"app": "TextEdit", "action": "middle_click", "method": "sky_click"},
            {"app": "TextEdit", "action": "triple_click", "method": "sky_click"},
            {"app": "TextEdit", "action": "click", "method": "sky_click", "background": False},
        ]:
            with self.subTest(arguments=arguments):
                self.assertEqual(self.error_details("mac_computer_use", arguments)["code"], "INVALID_ARGS")

        missing = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "click", "method": "sky_click", "x": 10, "y": 10,
        })
        self.assertEqual(missing["code"], "STALE_SCREENSHOT")
        stale = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "click", "method": "sky_click",
            "screenshot_id": "not-a-computer-use-token", "x": 10, "y": 10,
        })
        self.assertEqual(stale["code"], "STALE_SCREENSHOT")

    def test_28_computer_use_wait_after_ms_is_bounded_and_input_only(self):
        self.require_compatible_curtain_owner("computer-use post-action delay validation")
        for value in (True, None, -1, 5001, 1.5, "10"):
            with self.subTest(wait_after_ms=value):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "click", "wait_after_ms": value,
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

        screenshot_error = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "screenshot", "wait_after_ms": 0,
        })
        self.assertEqual(screenshot_error["code"], "INVALID_ARGS")

        # The default and accepted explicit bounds reach one-use token validation without
        # requiring a live screenshot or posting any input event.
        for extra in ({}, {"wait_after_ms": 0}, {"wait_after_ms": 5000}):
            with self.subTest(extra=extra):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "click", **extra,
                })
                self.assertEqual(error["code"], "STALE_SCREENSHOT")

        forged = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "click", "wait_after_ms": 125,
            "screenshot_id": "not-a-computer-use-token", "x": 10, "y": 10,
        })
        self.assertEqual(forged["code"], "STALE_SCREENSHOT")

    def test_30_computer_use_click_and_key_hold_ms_are_bounded_and_scoped(self):
        self.require_compatible_curtain_owner("computer-use click/key hold argument validation")
        for value in (True, None, 0, -1, 1_001, 1.5, "10"):
            with self.subTest(hold_ms=value):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "click", "hold_ms": value,
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

        for action in ("screenshot", "wait_region", "double_click", "triple_click", "right_click", "middle_click", "move",
                       "drag", "scroll", "type"):
            arguments = {"app": "TextEdit", "action": action, "hold_ms": 10}
            if action == "wait_region":
                arguments["region"] = {"x": 0, "y": 0, "width": 1, "height": 1}
            with self.subTest(action=action):
                response = self.request("tools/call", {"name": "mac_computer_use", "arguments": arguments})
                self.assertTrue(response["result"]["isError"])
                raw = response["result"]["content"][0]["text"]
                error = json.loads(raw)["error"]
                self.assertEqual(error["code"], "INVALID_ARGS")
                self.assertIn("hold_ms is only used with action=click or action=key", error["message"])

        response = self.request("tools/call", {"name": "mac_computer_use", "arguments": {
            "app": "TextEdit", "action": "click", "method": "sky_click", "hold_ms": 10,
        }})
        self.assertTrue(response["result"]["isError"])
        raw = response["result"]["content"][0]["text"]
        sky_click = json.loads(raw)["error"]
        self.assertEqual(sky_click["code"], "INVALID_ARGS")
        self.assertIn("unsupported with method=sky_click", sky_click["message"])

        for value in (True, None, 0, -1, 1_001, 1.5, "10"):
            with self.subTest(key_hold_ms=value):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", "key": "enter", "hold_ms": value,
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

        for modifiers in ([], ["cmd"], ["shift", "cmd"], ["ctrl", "alt", "cmd"]):
            with self.subTest(key_hold_modifiers=modifiers):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", "key": "s",
                    "modifiers": modifiers, "hold_ms": 250,
                })
                self.assertEqual(error["code"], "STALE_SCREENSHOT",
                                 "a valid key hold/chord must pass argument checks without dispatching without a fresh token")

        for modifiers in (["cmd", "cmd"], ["capslock"], "cmd"):
            with self.subTest(invalid_key_hold_modifiers=modifiers):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", "key": "s",
                    "modifiers": modifiers, "hold_ms": 250,
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

        modifier_only = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "key", "key": "shift", "hold_ms": 250,
        })
        self.assertEqual(modifier_only["code"], "INVALID_ARGS")

        for extra in ({}, {"hold_ms": 1}, {"hold_ms": 1_000}, {"hold_ms": 1, "modifiers": []},
                      {"hold_ms": 1, "modifiers": ["cmd"]}):
            with self.subTest(key_extra=extra):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", "key": "enter", **extra,
                })
                self.assertEqual(error["code"], "STALE_SCREENSHOT")

        # Omitted and valid durations pass argument validation and fail only because no fresh image exists.
        for extra in ({}, {"hold_ms": 1}, {"hold_ms": 1_000}):
            with self.subTest(extra=extra):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "click", **extra,
                })
                self.assertEqual(error["code"], "STALE_SCREENSHOT")

    def test_31_computer_use_drag_modifiers_are_declared_for_complete_event_path(self):
        self.require_compatible_curtain_owner("computer-use drag modifier schema")
        tool = {item["name"]: item for item in self.request("tools/list")["result"]["tools"]}["mac_computer_use"]
        properties = tool["inputSchema"]["properties"]
        self.assertIn("drag", properties["action"]["enum"])
        modifiers = properties["modifiers"]
        self.assertEqual(modifiers["type"], "array")
        self.assertTrue(modifiers["uniqueItems"])
        self.assertEqual(modifiers["items"]["enum"], ["cmd", "shift", "alt", "ctrl"])
        description = modifiers["description"]
        self.assertIn("For drag", description)
        self.assertIn("every interpolated drag event", description)
        self.assertIn("best-effort abort release", description)

    def test_32_computer_use_right_click_modifiers_are_declared_in_contract(self):
        self.require_compatible_curtain_owner("computer-use right-click modifier schema")
        tool = {item["name"]: item for item in self.request("tools/list")["result"]["tools"]}["mac_computer_use"]
        properties = tool["inputSchema"]["properties"]
        self.assertIn("right_click", properties["action"]["enum"])
        modifiers = properties["modifiers"]
        self.assertTrue(modifiers["uniqueItems"])
        self.assertEqual(modifiers["items"]["enum"], ["cmd", "shift", "alt", "ctrl"])
        description = modifiers["description"]
        self.assertIn("For click, double_click, triple_click, right_click, or middle_click", description)
        self.assertIn("mouse down and mouse up", description)
        self.assertIn("only supports click or double_click", description)
        self.assertNotIn("right_click", properties["method"]["description"])

        docs_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs")
        with open(os.path.join(docs_dir, "USAGE.md"), encoding="utf-8") as usage:
            english = usage.read()
        with open(os.path.join(docs_dir, "USAGE.zh-TW.md"), encoding="utf-8") as usage:
            traditional_chinese = usage.read()
        self.assertIn("`right_click` also accepts this list", english)
        self.assertIn("`right_click` 也接受這份清單", traditional_chinese)
        self.assertIn("`middle_click` also accepts this list", english)
        self.assertIn("`middle_click` 也接受這份清單", traditional_chinese)
        self.assertIn('"action":"right_click"', english)
        self.assertIn('"action":"right_click"', traditional_chinese)

    def test_33_computer_use_multi_key_hold_validates_bounds_and_names(self):
        self.require_compatible_curtain_owner("computer-use multi-key hold argument validation")
        for keys in ([], ["a"], ["a", "b", "c", "d", "e"], "ab",
                     ["a", 1], ["a", ""], ["a", "   "], ["a", "unknown-key"],
                     ["a", "shift"], ["a", "cmd"], ["a", "A"],
                     ["enter", "return"], ["escape", "esc"]):
            with self.subTest(invalid_keys=keys):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", "keys": keys, "hold_ms": 200,
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

        for arguments in (
            {"keys": ["a", "b"]},
            {"keys": ["a", "b"], "hold_ms": 200, "key": "c"},
            {"keys": ["a", "b"], "hold_ms": 0},
            {"keys": ["a", "b"], "hold_ms": 200, "modifiers": ["cmd", "cmd"]},
            {"keys": ["a", "b"], "hold_ms": 200, "modifiers": ["capslock"]},
        ):
            with self.subTest(invalid_key_chord=arguments):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", **arguments,
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

        valid_cases = (
            {"keys": ["a", "b"], "hold_ms": 1},
            {"keys": ["a", "enter", "f2", "/"], "hold_ms": 1_000},
            {"keys": ["a", "b", "c"], "hold_ms": 250, "modifiers": ["cmd", "shift"]},
        )
        for valid in valid_cases:
            with self.subTest(valid_key_chord=valid):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", **valid,
                })
                self.assertEqual(error["code"], "STALE_SCREENSHOT",
                                 "valid multi-key holds must pass validation then require a fresh screenshot")

        non_key_action = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "click", "keys": ["a", "b"], "hold_ms": 200,
        })
        self.assertEqual(non_key_action["code"], "INVALID_ARGS")

    def test_34_computer_use_scroll_modifiers_are_scoped_and_prevalidated(self):
        self.require_compatible_curtain_owner("computer-use scroll modifier argument validation")
        tool = {item["name"]: item for item in self.request("tools/list")["result"]["tools"]}["mac_computer_use"]
        properties = tool["inputSchema"]["properties"]
        modifiers = properties["modifiers"]
        self.assertEqual(modifiers["type"], "array")
        self.assertTrue(modifiers["uniqueItems"])
        self.assertEqual(modifiers["items"]["enum"], ["cmd", "shift", "alt", "ctrl"])
        self.assertIn("For scroll", modifiers["description"])
        self.assertIn("background window-numbered and visible desktop routing", modifiers["description"])

        docs_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs")
        with open(os.path.join(docs_dir, "USAGE.md"), encoding="utf-8") as usage:
            english = usage.read()
        with open(os.path.join(docs_dir, "USAGE.zh-TW.md"), encoding="utf-8") as usage:
            traditional_chinese = usage.read()
        self.assertIn("`scroll` also accepts this list", english)
        self.assertIn("`scroll` 也接受這份清單", traditional_chinese)
        self.assertIn('"action":"scroll"', english)
        self.assertIn('"action":"scroll"', traditional_chinese)

        for valid in ([], ["cmd"], ["shift", "alt", "ctrl"]):
            with self.subTest(valid_scroll_modifiers=valid):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "scroll", "modifiers": valid,
                })
                self.assertEqual(error["code"], "STALE_SCREENSHOT",
                                 "valid modifier lists must pass argument validation before requiring a fresh screenshot")

        for invalid in (["shift", "shift"], ["capslock"], "cmd", ["cmd", 1], None):
            with self.subTest(invalid_scroll_modifiers=invalid):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "scroll", "modifiers": invalid,
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

    def test_35_computer_use_key_repeat_is_bounded_and_conflicts_with_holds(self):
        self.require_compatible_curtain_owner("computer-use key repeat argument validation")
        tool = {item["name"]: item for item in self.request("tools/list")["result"]["tools"]}["mac_computer_use"]
        repeat = tool["inputSchema"]["properties"]["repeat"]
        self.assertEqual((repeat["type"], repeat["minimum"], repeat["maximum"], repeat["default"]),
                         ("integer", 1, 100, 1))

        for invalid in (True, 1.0, 1.5, 0, 101, "2", None):
            with self.subTest(invalid_repeat=invalid):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", "key": "a", "repeat": invalid,
                })
                self.assertEqual(error["code"], "INVALID_ARGS")

        for valid in ({}, {"repeat": 1}, {"repeat": 100}):
            with self.subTest(valid_repeat=valid):
                error = self.error_details("mac_computer_use", {
                    "app": "TextEdit", "action": "key", "key": "a", **valid,
                })
                self.assertEqual(error["code"], "STALE_SCREENSHOT",
                                 "valid repeat values must pass validation and then require a fresh screenshot")

        for incompatible in (
            {"repeat": 2, "hold_ms": 1},
            {"repeat": 2, "keys": ["a", "b"], "hold_ms": 1},
        ):
            with self.subTest(incompatible_repeat=incompatible):
                arguments = {"app": "TextEdit", "action": "key", **incompatible}
                if "keys" not in incompatible:
                    arguments["key"] = "a"
                error = self.error_details("mac_computer_use", arguments)
                self.assertEqual(error["code"], "INVALID_ARGS")

    def test_mac_paste_file_schema_and_offline_argument_guards(self):
        self.require_compatible_curtain_owner("local clipboard file transfer contract")
        listed = {item["name"]: item for item in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_paste_file"]
        schema = tool["inputSchema"]
        self.assertEqual(schema["required"], ["file_path", "app", "background", "screenshot_id"])
        self.assertFalse(schema["additionalProperties"])
        properties = schema["properties"]
        self.assertEqual(properties["file_path"]["type"], "string")
        self.assertEqual(properties["file_path"]["maxLength"], 4096)
        self.assertEqual(properties["background"]["enum"], [True])
        self.assertIn("mac_screenshot or mac_screenshot_markup", properties["screenshot_id"]["description"])
        self.assertIn("may be paired with field", properties["screenshot_id"]["description"])
        self.assertIn("latest unconsumed", properties["screenshot_id"]["description"])
        self.assertIn("currently focused AX text-field ref", properties["field"]["description"])
        self.assertIn("never activated", tool["description"])
        for name in ("format", "bytes", "event_posted", "delivered", "verified",
                     "clipboard_restored", "clipboard_change_preserved"):
            self.assertIn(name, tool["outputSchema"]["properties"])
        self.assertEqual(tool["outputSchema"]["properties"]["format"]["enum"], ["png", "rtf"])

        false_background = self.error_details("mac_paste_file", {
            "file_path": "/private/tmp/not-read.png", "app": "TextEdit",
            "background": False, "screenshot_id": "not-a-token",
        })
        self.assertEqual(false_background["code"], "INVALID_ARGS")

        missing_screenshot = self.error_details("mac_paste_file", {
            "file_path": "/private/tmp/not-read.png", "app": "TextEdit", "background": True,
        })
        self.assertEqual(missing_screenshot["code"], "STALE_SCREENSHOT")

        docs_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs")
        with open(os.path.join(docs_dir, "USAGE.md"), encoding="utf-8") as usage:
            english = usage.read()
        with open(os.path.join(docs_dir, "USAGE.zh-TW.md"), encoding="utf-8") as usage:
            traditional_chinese = usage.read()
        self.assertIn("### `mac_paste_file`", english)
        self.assertIn("### `mac_paste_file`", traditional_chinese)
        self.assertIn("newer clipboard contents are left untouched", english)
        self.assertIn("較新的剪貼簿內容會保留", traditional_chinese)

    def test_mac_paste_clipboard_schema_and_offline_source_guards(self):
        self.require_compatible_curtain_owner("local clipboard source transfer contract")
        listed = {item["name"]: item for item in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_paste_clipboard"]
        schema = tool["inputSchema"]
        self.assertEqual(schema["required"], ["format", "app", "background", "screenshot_id"])
        self.assertFalse(schema["additionalProperties"])
        properties = schema["properties"]
        self.assertEqual(set(properties), {"format", "app", "background", "screenshot_id", "field"})
        self.assertEqual(properties["format"]["type"], "string")
        self.assertEqual(properties["format"]["enum"], ["png", "rtf"])
        self.assertEqual(properties["background"]["enum"], [True])
        self.assertIn("fresh MacControl screenshot token", properties["screenshot_id"]["description"])
        self.assertIn("selected type", tool["description"])
        self.assertIn("exactly one item", tool["description"])
        self.assertIn("never returned", tool["description"])
        self.assertFalse(tool["annotations"]["readOnlyHint"])
        self.assertTrue(tool["annotations"]["destructiveHint"])
        output = tool["outputSchema"]["properties"]
        for name in ("format", "bytes", "event_posted", "delivered", "verified",
                     "clipboard_restored", "clipboard_change_preserved"):
            self.assertIn(name, output)
        self.assertEqual(output["format"]["enum"], ["png", "rtf"])

        for arguments in (
            {"app": "TextEdit", "background": True, "screenshot_id": "malformed"},
            {"format": "pdf", "app": "TextEdit", "background": True, "screenshot_id": "malformed"},
        ):
            response = self.request("tools/call", {"name": "mac_paste_clipboard", "arguments": arguments})["result"]
            self.assertTrue(response["isError"])
            error = json.loads(response["content"][0]["text"])["error"]
            self.assertEqual(error["code"], "INVALID_ARGS")
            self.assertFalse(error["delivered"])
            self.assertNotIn("event_posted", error)

        no_screenshot = self.error_details("mac_paste_clipboard", {
            "format": "png", "app": "TextEdit", "background": True,
        })
        self.assertEqual(no_screenshot["code"], "STALE_SCREENSHOT")
        self.assertFalse(no_screenshot["delivered"])

    def test_29_computer_use_wait_region_expected_text_is_optional_local_and_bounded(self):
        self.require_compatible_curtain_owner("computer-use region stability validation")
        tool = {item["name"]: item for item in self.request("tools/list")["result"]["tools"]}["mac_computer_use"]
        self.assertLessEqual(len(tool["description"]), 800)
        properties = tool["inputSchema"]["properties"]
        self.assertIn("wait_region", properties["action"]["enum"])
        self.assertIn("local Vision", tool["description"])
        self.assertIn("returns no OCR text", tool["description"])
        self.assertIn("pixel data", tool["description"])
        self.assertEqual(properties["region"]["type"], "object")
        self.assertEqual(properties["region"]["required"], ["x", "y", "width", "height"])
        self.assertEqual(properties["stable_for_ms"]["default"], 500)
        self.assertEqual(properties["timeout_ms"]["maximum"], 10_000)
        self.assertIn("shared input-lock waiting", properties["timeout_ms"]["description"])
        self.assertEqual(properties["require_change"]["type"], "boolean")
        self.assertEqual(properties["require_change"]["default"], False)
        self.assertIn("differ from the consumed screenshot", properties["require_change"]["description"])
        self.assertIn("wait until timeout_ms", properties["require_change"]["description"])
        expected_text = properties["expected_text"]
        self.assertEqual(expected_text["type"], "string")
        self.assertEqual(expected_text["minLength"], 1)
        self.assertEqual(expected_text["maxLength"], 256)
        self.assertIn("local Apple Vision", expected_text["description"])
        self.assertIn("never returned", expected_text["description"])
        include_text_diff = properties["include_text_diff"]
        self.assertEqual(include_text_diff["type"], "boolean")
        self.assertIs(include_text_diff["default"], False)
        self.assertIn("local OCR", include_text_diff["description"])
        self.assertIn("only region_stability.text_changed", include_text_diff["description"])
        include_pixel_diff = properties["include_pixel_diff"]
        self.assertEqual(include_pixel_diff["type"], "boolean")
        self.assertIs(include_pixel_diff["default"], False)
        self.assertIn("changed_pixel_count", include_pixel_diff["description"])
        self.assertIn("half-open screenshot-pixel bounds", include_pixel_diff["description"])
        self.assertIn("64 MiB", include_pixel_diff["description"])
        self.assertIn("8-connected", include_pixel_diff["description"])
        self.assertIn("regions_truncated", include_pixel_diff["description"])
        region_result = tool["outputSchema"]["properties"]["region_stability"]
        self.assertEqual(region_result["properties"]["status"]["enum"], ["stable"])
        self.assertEqual(region_result["properties"]["pixels_changed"]["type"], "boolean")
        self.assertEqual(region_result["properties"]["observation_count"]["type"], "integer")
        self.assertEqual(region_result["properties"]["text_changed"]["type"], "boolean")
        self.assertNotIn("text_changed", region_result["required"])
        self.assertNotIn("pixel_diff", region_result["required"])
        self.assertEqual(set(region_result["properties"]), {
            "status", "pixels_changed", "text_changed", "pixel_diff",
            "stable_observation_count", "observation_count"
        })
        pixel_diff = region_result["properties"]["pixel_diff"]
        self.assertEqual(set(pixel_diff["properties"]), {
            "changed_pixel_count", "bounds", "regions", "regions_truncated"
        })
        self.assertEqual(pixel_diff["properties"]["changed_pixel_count"]["type"], "integer")
        bounds = pixel_diff["properties"]["bounds"]
        self.assertEqual(bounds["type"], ["object", "null"])
        self.assertEqual(set(bounds["properties"]), {"x", "y", "width", "height"})
        self.assertEqual(bounds["required"], ["x", "y", "width", "height"])
        self.assertIn("half-open", bounds["description"])
        self.assertIn("null when no RGBA8 pixel changed", bounds["description"])
        regions = pixel_diff["properties"]["regions"]
        self.assertEqual(regions["type"], "array")
        self.assertEqual(set(regions["items"]["properties"]), {"changed_pixel_count", "bounds"})
        region_bounds = regions["items"]["properties"]["bounds"]
        self.assertEqual(region_bounds["type"], "object")
        self.assertEqual(set(region_bounds["properties"]), {"x", "y", "width", "height"})
        truncated = pixel_diff["properties"]["regions_truncated"]
        self.assertEqual(truncated["type"], "boolean")
        self.assertIn("scratch", truncated["description"])
        self.assertIn("never pixel data", pixel_diff["description"])
        expected_result = tool["outputSchema"]["properties"]["expected_text_observed"]
        self.assertEqual(expected_result["type"], "boolean")
        self.assertNotIn("expected_text_observed", tool["outputSchema"]["required"])
        self.assertNotIn("recognized_text", tool["outputSchema"]["properties"])
        self.assertNotIn("ocr_text", str(tool["outputSchema"]))
        self.assertNotIn("fingerprint", str(region_result))
        self.assertNotIn("rgba_data", str(region_result))
        docs_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs")
        with open(os.path.join(docs_dir, "USAGE.md"), encoding="utf-8") as usage:
            english_usage = usage.read()
        with open(os.path.join(docs_dir, "USAGE.zh-TW.md"), encoding="utf-8") as usage:
            traditional_chinese_usage = usage.read()
        for usage in (english_usage, traditional_chinese_usage):
            self.assertIn("error.region_wait", usage)
            self.assertIn("needs_fresh_observation", usage)
            self.assertIn("include_pixel_diff", usage)
            self.assertIn("changed_pixel_count", usage)
            self.assertIn("regions_truncated", usage)
            self.assertIn("64", usage)
            for stop_reason in ("timed_out", "no_progress", "cycle_detected", "observation_limit"):
                self.assertIn(stop_reason, usage)

        valid_region = {"x": 4, "y": 5, "width": 20, "height": 30}
        for arguments in [
            {"app": "TextEdit", "action": "wait_region"},
            {"app": "TextEdit", "action": "wait_region", "region": {**valid_region, "x": True}},
            {"app": "TextEdit", "action": "wait_region", "region": {**valid_region, "width": 0}},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "stable_for_ms": 99},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "timeout_ms": 1000,
             "stable_for_ms": 1000},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "require_change": "yes"},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "include_text_diff": "yes"},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "include_text_diff": 1},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "include_pixel_diff": "yes"},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "include_pixel_diff": 1},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "expected_text": ""},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "expected_text": " \t "},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region,
             "expected_text": "x" * 257},
            {"app": "TextEdit", "action": "wait_region", "region": valid_region, "expected_text": 42},
            {"app": "TextEdit", "action": "wait_region", "region": {**valid_region, "ocr": True}},
        ]:
            with self.subTest(arguments=arguments):
                self.assertEqual(self.error_details("mac_computer_use", arguments)["code"], "INVALID_ARGS")

        missing = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "wait_region", "region": valid_region,
        })
        self.assertEqual(missing["code"], "STALE_SCREENSHOT")
        forged = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "wait_region", "screenshot_id": "not-a-computer-use-token",
            "region": valid_region,
        })
        self.assertEqual(forged["code"], "STALE_SCREENSHOT")

    def test_23_computer_use_observation_argument_and_recovery_fields(self):
        self.require_compatible_curtain_owner("computer-use observation validation")
        invalid = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "screenshot", "include_accessibility": "yes"
        })
        self.assertEqual(invalid["code"], "INVALID_ARGS")
        self.assertEqual(invalid["retry"], "fix")
        self.assertIn("reason", invalid)
        self.assertIsInstance(invalid["evidence"], list)
        self.assertIn("next_step", invalid)

        misplaced = self.error_details("mac_computer_use", {
            "app": "TextEdit", "action": "click", "include_accessibility": True
        })
        self.assertEqual(misplaced["code"], "INVALID_ARGS")
        self.assertEqual(misplaced["retry"], "fix")

    def test_22_computer_use_stale_input_guards(self):
        self.require_compatible_curtain_owner("computer-use stale screenshot guards")
        for arguments, code in [
            ({"app": "TextEdit", "action": "click", "x": 10, "y": 10}, "STALE_SCREENSHOT"),
            ({"app": "TextEdit", "action": "type", "text": "x", "screenshot_id": "not-captured"},
             "STALE_SCREENSHOT"),
        ]:
            with self.subTest(arguments=arguments):
                self.assertEqual(self.error_details("mac_computer_use", arguments)["code"], code)

    def test_14_compatible_owner_keyboard_window_must_be_a_window_ref(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        for name, arguments in [("mac_type_text", {"text": "x"}), ("mac_key", {"key": "a"})]:
            self.assertEqual(listed[name]["inputSchema"]["properties"]["window"]["type"], "string")
        self.require_compatible_curtain_owner("window-reference validation")
        for name, arguments in [("mac_type_text", {"text": "x"}), ("mac_key", {"key": "a"})]:
            for window, expected in [
                (7, "window must be"),
                ("3.12", "3.12 is not a ref; no input was sent"),
                ("zzzzzz.1", "Unknown or expired ref zzzzzz.1"),
            ]:
                with self.subTest(name=name, window=window):
                    response = self.request("tools/call", {"name": name, "arguments": {**arguments, "window": window}})
                    self.assertTrue(response["result"]["isError"])
                    self.assertIn(expected, response["result"]["content"][0]["text"])

    def test_06_unknown_parameter_names_the_accepted_ones(self):
        response = self.request("tools/call", {"name": "mac_scroll", "arguments": {"dy": -5}})
        self.assertTrue(response["result"]["isError"])
        text = response["result"]["content"][0]["text"]
        self.assertIn("dy", text)
        self.assertIn("vertical", text)

    def test_dialog_inspect_is_narrow_read_only_and_requires_exact_owner_ref(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_dialog_inspect"]
        schema = tool["inputSchema"]
        self.assertEqual(schema["required"], ["app", "owner_window_ref"])
        self.assertEqual(set(schema["properties"]), {"app", "owner_window_ref", "include_filenames"})
        self.assertEqual(schema["properties"]["include_filenames"]["type"], "boolean")
        self.assertIn("Exact true opts into bounded basename reads of the selected files",
                      schema["properties"]["include_filenames"]["description"])
        self.assertFalse(schema["additionalProperties"])
        output = tool["outputSchema"]
        self.assertFalse(output["additionalProperties"])
        self.assertEqual(set(output["properties"]), {
            "status", "surface_kind", "panel_kind", "owner_match", "fallback", "guidance",
            "selected_filenames_status", "selected_filenames", "save_target_filename_status",
            "save_target_filename",
        })
        self.assertEqual(output["required"], [
            "status", "surface_kind", "panel_kind", "owner_match", "selected_filenames_status",
            "selected_filenames", "save_target_filename_status", "save_target_filename",
        ])
        self.assertEqual(output["properties"]["status"]["enum"], ["found", "none", "unknown", "unavailable"])
        self.assertEqual(output["properties"]["surface_kind"]["enum"], ["sheet", "dialog", "none", "unknown"])
        self.assertEqual(output["properties"]["panel_kind"]["enum"], ["open_panel", "save_panel", "generic", "none", "unknown"])
        self.assertIn("Raw identifiers are never returned", output["properties"]["panel_kind"]["description"])
        self.assertIn("Apple does not guarantee these values", output["properties"]["panel_kind"]["description"])
        self.assertEqual(output["properties"]["owner_match"]["type"], ["boolean", "null"])
        self.assertEqual(output["properties"]["selected_filenames_status"]["enum"],
                         ["not_requested", "found", "none", "unknown", "unavailable", "not_applicable"])
        self.assertEqual(output["properties"]["selected_filenames"]["maxItems"], 16)
        self.assertEqual(output["properties"]["selected_filenames"]["items"],
                         {"type": "string", "maxLength": 255})
        self.assertEqual(output["properties"]["save_target_filename_status"]["enum"],
                         ["not_requested", "unsupported", "unavailable", "not_applicable"])
        self.assertEqual(output["properties"]["save_target_filename"]["type"], ["string", "null"])
        self.assertIn("arbitrary text is never read",
                      output["properties"]["save_target_filename_status"]["description"])
        self.assertNotIn("fallback", output["required"])
        self.assertNotIn("guidance", output["required"])
        self.assertEqual(output["properties"]["fallback"]["enum"], ["computer_use_visual"])
        guidance = output["properties"]["guidance"]["enum"]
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
        self.assertEqual(guidance, [expected_guidance])
        guidance_text = guidance[0]
        self.assertIn("mac_computer_use", guidance_text)
        self.assertIn("action=screenshot", guidance_text)
        self.assertIn("background:true", guidance_text)
        self.assertIn("fresh screenshot_id", guidance_text)
        self.assertIn("one background visual action", guidance_text)
        self.assertIn("if the panel or target control is not visible, stop without sending input", guidance_text)
        self.assertIn("same-process AXDialog", guidance_text)
        self.assertIn("panel_kind comes from AXIdentifier", guidance_text)
        self.assertIn("does not establish native panel behavior", guidance_text)
        self.assertIn("Do not read panel contents", guidance_text)
        self.assertIn("perform file operations", guidance_text)
        self.assertNotIn("mac_key", guidance_text)
        self.assertNotIn("mac_mouse", guidance_text)
        self.assertIn("present only for status=found", output["properties"]["fallback"]["description"].lower())
        self.assertTrue(tool["annotations"]["readOnlyHint"])
        description = tool["description"]
        self.assertLessEqual(len(description), 800)
        self.assertIn("direct AXChildren", description)
        self.assertIn("same-process AXWindow/AXDialog", description)
        self.assertIn("cross-process sheets require", description)
        self.assertIn("AXParent CFEqual to the exact owner", description)
        self.assertIn("stable process-start identity", description)
        self.assertIn("No raw paths/IDs, panel contents", description)
        self.assertIn("Exact AXIdentifier open-panel/save-panel values classify", description)
        self.assertIn("Apple does not guarantee them", description)
        self.assertIn("ambiguity=unknown, failed/changed=unavailable", description)
        self.assertIn("Exact include_filenames:true reads only the selected files of one stable open_panel: AXFilename, else the name as shown; basenames only", description)
        self.assertIn("Save target unsupported", description)
        self.assertIn("no other text is read", description)
        self.assertIn("file operations", description)
        self.assertIn("activation, AX action", description)
        self.assertIn("Accessibility required", description)
        self.assertNotIn("mac_key", description)
        self.assertIn("AXParent", tool["description"])
        self.assertIn("process-start identity", tool["description"])

        self.require_compatible_curtain_owner("dialog inspect argument validation")
        for arguments, expected in [
            ({}, "app is required"),
            ({"app": "TextEdit"}, "owner_window_ref must be"),
            ({"app": "TextEdit", "owner_window_ref": "not-a-ref"}, "is not a ref"),
            ({"app": "TextEdit", "owner_window_ref": "zzzzzz.1", "title": "private"}, "does not take title"),
            ({"app": "TextEdit", "owner_window_ref": "zzzzzz.1", "include_filenames": 1},
             "include_filenames must be an exact boolean"),
            ({"app": "TextEdit", "owner_window_ref": "zzzzzz.1", "include_filenames": "true"},
             "include_filenames must be an exact boolean"),
        ]:
            with self.subTest(arguments=arguments):
                response = self.request("tools/call", {"name": "mac_dialog_inspect", "arguments": arguments})
                self.assertTrue(response["result"]["isError"])
                self.assertIn(expected, response["result"]["content"][0]["text"])

    def test_08_compatible_owner_ax_action_refuses_bad_arguments_and_unknown_refs(self):
        # All of these fail before Accessibility permission is checked, so they hold on any machine.
        self.require_compatible_curtain_owner("post-guard AX argument validation")
        for arguments, expected in [
            ({"ref": "1.1", "action": "launch"}, "Invalid action"),
            ({"ref": "1.1", "action": "set_value"}, "needs value"),
            ({"ref": "1.1", "action": "set_value", "value": "x" * 2001}, "up to 2000 characters"),
            ({"ref": "1.1", "action": "press", "value": "x"}, "only used with set_value"),
            ({"ref": "", "action": "press"}, "ref must be"),
            ({"ref": 7, "action": "press"}, "ref must be"),
            ({"ref": "3.12", "action": "press"}, "3.12 is not a ref; no action was sent"),
            ({"ref": "k3f9q2.0", "action": "press"}, "is not a ref"),
            ({"ref": "K3F9Q2.1", "action": "press"}, "is not a ref"),
            ({"ref": "k3f9q2.012", "action": "press"}, "is not a ref"),
            ({"ref": "3k9f2q.1", "action": "press"}, "is not a ref"),
            ({"ref": "k3f9q.1", "action": "press"}, "is not a ref"),
            ({"ref": "k3f9q2.1.1", "action": "press"}, "is not a ref"),
            ({"ref": "k3f9q2.", "action": "press"}, "is not a ref"),
            ({"ref": "k3f9q2.99999999999999999999", "action": "press"}, "is not a ref"),
            ({"ref": "k3f9q2.１", "action": "press"}, "is not a ref"),
            ({"ref": "x" * 500, "action": "press"}, "x" * 40 + "… is not a ref"),
            # The server never makes this ID before a full mac_ui_tree, and no test reads one.
            ({"ref": "zzzzzz.1", "action": "press"}, "Unknown or expired ref zzzzzz.1: snapshot zzzzzz is unknown"),
            ({"ref": "zzzzzz.1", "action": "set_value", "value": "x", "app": "No Such App 7f3c"}, "Unknown or expired ref"),
        ]:
            with self.subTest(arguments=arguments):
                response = self.request("tools/call", {"name": "mac_ax_action", "arguments": arguments})
                self.assertTrue(response["result"]["isError"])
                self.assertIn(expected, response["result"]["content"][0]["text"])

    def error_details(self, name, arguments):
        response = self.request("tools/call", {"name": name, "arguments": arguments})
        self.assertTrue(response["result"]["isError"])
        content = response["result"]["content"]
        self.assertEqual(len(content), 1)
        error = json.loads(content[0]["text"])["error"]
        self.assertTrue(error.pop("message"))
        return error

    def test_10_compatible_owner_errors_carry_code_delivery_and_retry(self):
        # None of these reach Accessibility, so they behave the same with or without permission.
        self.require_compatible_curtain_owner("post-guard error-code and retry validation")
        for name, arguments, code, retry in [
            ("mac_scroll", {"dy": -5}, "INVALID_ARGS", "fix"),
            ("no_such_tool", {}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "launchpad"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "☃"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "enter", "modifiers": "cmd"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "enter", "key_method": "sky_key", "app": "TextEdit", "background": False,
                          "screenshot_id": "capture"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "enter", "key_method": "sky_key", "app": "TextEdit", "background": True},
             "STALE_SCREENSHOT", "refresh"),
            ("mac_type_text", {"text": "x", "key_method": "sky_key", "app": "TextEdit", "background": True},
             "STALE_SCREENSHOT", "refresh"),
            ("mac_mouse", {"action": "click", "x": 1, "y": 1, "method": "sky_click",
                            "app": "TextEdit", "background": True}, "STALE_SCREENSHOT", "refresh"),
            ("mac_screenshot", {"capture_method": "skylight"}, "INVALID_ARGS", "fix"),
            ("mac_screenshot", {"capture_method": "skylight", "display": 1}, "INVALID_ARGS", "fix"),
            ("mac_screenshot_markup", {"capture_method": "unknown"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "a", "app": "No Such App 7f3c"}, "APP_NOT_FOUND", "fix"),
            ("mac_ax_action", {"ref": "zzzzzz.1", "action": "press"}, "STALE_REF", "refresh"),
            ("mac_ax_action", {"ref": "3.12", "action": "press"}, "INVALID_ARGS", "fix"),
            ("mac_record_status", {"recording_id": "missing"}, "INVALID_ARGS", "fix"),
            ("mac_screenshot", {"display": 0}, "INVALID_ARGS", "fix"),
            ("mac_type_text", {"text": "x", "background": "yes"}, "INVALID_ARGS", "fix"),
            ("mac_type_text", {"text": "x", "background": True}, "INVALID_ARGS", "fix"),
            ("mac_type_text", {"text": "x", "background": True, "window": "w1"}, "INVALID_ARGS", "fix"),
            ("mac_type_text", {"text": "x", "field": "k3f9q2.1"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "a", "background": True}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "a", "screenshot_id": "capture"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "a", "background": True, "screenshot_id": "capture"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "a", "background": 1, "app": "TextEdit", "screenshot_id": "capture"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "a", "background": True, "app": "TextEdit", "screenshot_id": "capture", "field": "k3f9q2.1"}, "INVALID_ARGS", "fix"),
            ("mac_type_text", {"text": "x", "background": True, "app": "TextEdit", "screenshot_id": "capture", "window": "zzzzzz.1"}, "INVALID_ARGS", "fix"),
            ("mac_type_text", {"text": "x", "background": True, "app": "TextEdit", "screenshot_id": 7}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "a", "background": True, "app": "No Such App 7f3c", "screenshot_id": "capture"}, "APP_NOT_FOUND", "fix"),
            ("mac_key", {"key": "z", "modifiers": ["cmd"], "background": True}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "z", "modifiers": ["cmd"], "background": True, "app": "No Such App 7f3c", "window": "zzzzzz.1"}, "INVALID_ARGS", "fix"),
            ("mac_key", {"key": "z", "modifiers": ["cmd"], "background": True, "app": "No Such App 7f3c"}, "APP_NOT_FOUND", "fix"),
            ("mac_key", {"key": "enter", "field": "k3f9q2.1"}, "INVALID_ARGS", "fix"),
            ("mac_ax_action", {"ref": "zzzzzz.1", "action": "press", "background": "yes"}, "INVALID_ARGS", "fix"),
            ("mac_ax_action", {"ref": "zzzzzz.1", "action": "press", "background": True}, "INVALID_ARGS", "fix"),
            ("mac_ax_action", {"ref": "zzzzzz.1", "action": "press", "background": True, "app": "No Such App 7f3c"}, "APP_NOT_FOUND", "fix"),
            ("mac_ax_action", {"ref": "zzzzzz.1", "action": "focus", "background": True}, "ACTION_UNSUPPORTED", "fix"),
            ("mac_ax_action", {"ref": "zzzzzz.1", "action": "raise", "background": True}, "ACTION_UNSUPPORTED", "fix"),
            ("mac_screenshot", {"display": 1.5}, "INVALID_ARGS", "fix"),
            ("mac_screenshot", {"display": True}, "INVALID_ARGS", "fix"),
            ("mac_screenshot", {"display": 99}, "INVALID_ARGS", "fix"),
        ]:
            with self.subTest(name=name, arguments=arguments):
                details = self.error_details(name, arguments)
                self.assertEqual(details, {"code": code, "delivered": False, "retry": retry})

    def test_11_compatible_owner_find_and_wait_refuse_bad_queries_before_reading(self):
        # All of these fail before Accessibility permission is checked.
        self.require_compatible_curtain_owner("post-guard find/wait argument validation")
        for name, arguments, expected in [
            ("mac_find", {}, "Give role, text, or both"),
            ("mac_find", {"role": ""}, "role must be text"),
            ("mac_find", {"text": "x" * 201}, "text must be text"),
            ("mac_find", {"text": "Save", "exact": "yes"}, "exact must be"),
            ("mac_find", {"text": "Save", "limit": 51}, "limit must be"),
            ("mac_find", {"text": "Save", "root": "zzzzzz.1"}, "replaced long ago; nothing was searched"),
            ("mac_find", {"text": "Save", "app": "No Such App 7f3c"}, "No running app"),
            ("mac_find", {"text": "Save", "scope": "menu"}, "scope must be windows or menubar"),
            ("mac_find", {"text": "Save", "scope": "menubar", "root": "zzzzzz.1"}, "Give root or scope menubar, not both"),
            ("mac_wait", {"text": "Save", "scope": 1}, "scope must be windows or menubar"),
            ("mac_wait", {"text": "Save", "state": "gone"}, "state must be"),
            ("mac_wait", {"text": "Save", "timeout_seconds": 31}, "timeout_seconds must be"),
            ("mac_wait", {"text": "Save", "timeout_seconds": 0.1}, "timeout_seconds must be"),
            ("mac_wait", {"role": "button", "root": "zzzzzz.1"}, "root must be a current ref from mac_ui_tree."),
            ("mac_ui_tree", {"root": "zzzzzz.1"}, "replaced long ago; nothing was read"),
            ("mac_ui_tree", {"root": ""}, "root must be a ref"),
        ]:
            with self.subTest(name=name, arguments=arguments):
                response = self.request("tools/call", {"name": name, "arguments": arguments})
                self.assertTrue(response["result"]["isError"])
                self.assertIn(expected, response["result"]["content"][0]["text"])

    def test_12_compatible_owner_window_refuses_bad_arguments_before_reading(self):
        self.require_compatible_curtain_owner("post-guard window argument validation")
        for arguments, expected in [
            ({"action": "close"}, "Invalid action"),
            ({"action": "move", "app": "Finder"}, "Missing or invalid x"),
            ({"action": "move", "x": 1, "y": 2, "width": 3}, "width is not used with move"),
            ({"action": "resize", "width": 0, "height": 10, "app": "Finder"}, "width is out of range"),
            ({"action": "minimize"}, "Give window"),
            ({"action": "list", "window": "1.1"}, "window is not used with list"),
            ({"action": "focus", "window": "zzzzzz.1"}, "replaced long ago; nothing was sent"),
            ({"action": "list", "app": "No Such App 7f3c"}, "No running app"),
        ]:
            with self.subTest(arguments=arguments):
                response = self.request("tools/call", {"name": "mac_window", "arguments": arguments})
                self.assertTrue(response["result"]["isError"])
                self.assertIn(expected, response["result"]["content"][0]["text"])

    def test_13_ax_action_lists_every_action(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        actions = listed["mac_ax_action"]["inputSchema"]["properties"]["action"]["enum"]
        for action in ("scroll_to_visible", "select", "deselect", "expand", "collapse", "check", "uncheck"):
            self.assertIn(action, actions)
        tree = listed["mac_ui_tree"]["description"]
        for word in ("complete", "stopped_by", "element_limit", "time_limit", "app_not_answering", "read_error", "unanswered", "more_children", "children_offset", "next_offset"):
            self.assertIn(word, tree)
        self.assertTrue(listed["mac_ui_tree"]["annotations"]["readOnlyHint"])
        self.assertNotIn("enable_web_accessibility", listed["mac_ui_tree"]["inputSchema"]["properties"])
        self.assertNotIn("web_accessibility", listed["mac_ui_tree"]["outputSchema"]["properties"])
        prepare = listed["mac_prepare_web_accessibility"]
        self.assertEqual(prepare["inputSchema"]["required"], ["app"])
        self.assertEqual(set(prepare["inputSchema"]["properties"]), {"app", "max_depth"})
        self.assertFalse(prepare["annotations"]["readOnlyHint"])
        self.assertIn("does not activate", prepare["description"].lower())
        self.assertIn("AXManualAccessibility", prepare["description"])
        self.assertIn("AXEnhancedUserInterface", prepare["description"])
        self.assertIn("web_accessibility", prepare["outputSchema"]["properties"])
        web_report = prepare["outputSchema"]["properties"]["web_accessibility"]
        self.assertEqual(web_report["properties"]["AXManualAccessibility"]["properties"]["status"]["enum"],
                         ["already_enabled", "accepted", "unsupported", "failed", "timed_out", "permission_denied", "not_attempted"])
        self.assertEqual(web_report["properties"]["AXManualAccessibility"]["properties"]["readback"]["enum"],
                         ["enabled", "disabled", "unknown"])
        self.assertIn("accepted", prepare["outputSchema"]["properties"]["web_accessibility"]["properties"]["AXManualAccessibility"]["properties"]["status"]["enum"])
        self.assertIn("stopped_by", listed["mac_find"]["outputSchema"]["required"])
        self.assertIn("app_version", listed["mac_find"]["outputSchema"]["properties"])
        self.assertEqual(
            listed["mac_find"]["outputSchema"]["properties"]["app_version"]["type"],
            ["string", "null"],
        )
        self.assertNotIn("app_version", listed["mac_find"]["outputSchema"]["required"])
        self.assertIn(
            "CFBundleShortVersionString",
            listed["mac_find"]["outputSchema"]["properties"]["app_version"]["description"],
        )
        self.assertIn("app_not_answering", listed["mac_find"]["description"])
        self.assertIn("read_error", listed["mac_find"]["description"])
        self.assertIn("match_limit", listed["mac_find"]["description"])
        self.assertIn("Finder's desktop surface", listed["mac_find"]["description"])
        self.assertIn("empty result includes visual_recovery", listed["mac_find"]["description"])
        self.assertIn("APP_UNRESPONSIVE", listed["mac_wait"]["description"])
        self.assertIn("no-match timeouts include visual_recovery", listed["mac_wait"]["description"])
        self.assertIn("visual_recovery", listed["mac_ui_tree"]["outputSchema"]["properties"])
        self.assertIn("visual_recovery", listed["mac_find"]["outputSchema"]["properties"])
        self.assertIn("partial AX result never proves an element is absent", listed["mac_find"]["description"])
        self.assertIn("complete", listed["mac_window"]["outputSchema"]["properties"])
        self.assertIn("failed_apps", listed["mac_window"]["outputSchema"]["properties"])
        self.assertIn("verifies roles", listed["mac_window"]["description"])
        description = listed["mac_ax_action"]["description"] + listed["mac_ax_action"]["inputSchema"]["properties"]["action"]["description"]
        for word in ("delivered", "verified", "checked", "OUTCOME_UNKNOWN", "opened", "closed"):
            self.assertIn(word, description)
        self.require_compatible_curtain_owner("unknown AX-ref validation")
        response = self.request("tools/call", {"name": "mac_ax_action", "arguments": {"ref": "zzzzzz.1", "action": "check"}})
        self.assertIn("Unknown or expired ref", response["result"]["content"][0]["text"])

    def test_13_menu_resolve_defaults_read_only_and_opt_in_opens_only_submenus(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_menu_resolve"]
        self.assertEqual(tool["inputSchema"]["required"], ["app", "path"])
        self.assertEqual(set(tool["inputSchema"]["properties"]), {"app", "path", "open_submenus", "press_target"})
        self.assertEqual(tool["inputSchema"]["properties"]["open_submenus"]["type"], "boolean")
        self.assertFalse(tool["inputSchema"]["properties"]["open_submenus"]["default"])
        self.assertIn("defaults to false", tool["inputSchema"]["properties"]["open_submenus"]["description"])
        self.assertEqual(tool["inputSchema"]["properties"]["press_target"]["type"], "boolean")
        self.assertFalse(tool["inputSchema"]["properties"]["press_target"]["default"])
        self.assertIn("defaults to false", tool["inputSchema"]["properties"]["press_target"]["description"])
        self.assertIn("complete direct children", tool["inputSchema"]["properties"]["press_target"]["description"])
        self.assertIn("OUTCOME_UNKNOWN", tool["inputSchema"]["properties"]["press_target"]["description"])
        self.assertIn("already in the foreground", tool["inputSchema"]["properties"]["press_target"]["description"])
        self.assertEqual(tool["inputSchema"]["properties"]["path"]["maxItems"], 16)
        self.assertEqual(tool["inputSchema"]["properties"]["path"]["items"]["maxLength"], 200)
        self.assertFalse(tool["annotations"]["readOnlyHint"])
        self.assertTrue(tool["annotations"]["destructiveHint"])
        self.assertLessEqual(len(tool["description"]), 800)
        self.assertIn("Read-only by default", tool["description"])
        self.assertIn("never activate the app", tool["description"])
        self.assertIn("press_target:true", tool["description"])
        self.assertIn("Re-resolve after every submenu press and before the final target press", tool["description"])
        self.assertIn("final_leaf_activated=false", tool["description"])
        self.assertIn("closed submenu may not be exposed", tool["description"])
        self.assertIn("Ref is snapshot-bound", tool["outputSchema"]["properties"]["target_ref"]["description"])
        self.assertIn("fallback=computer_use_visual and fallback_guidance", tool["description"])
        self.assertIn("Structural ACTION_UNSUPPORTED with zero submenu/target AXPress attempts", tool["description"])
        self.assertIn("Take fresh same-app mac_computer_use screenshot, background:true", tool["description"])
        self.assertIn("inspect; stop without input if unclear", tool["description"])
        self.assertIn("Caller authorization within requested scope", tool["description"])
        self.assertIn("one action per fresh screenshot_id", tool["description"])
        self.assertIn("attempted/unknown press: inspect only, never retry", tool["description"])
        self.assertEqual(
            set(tool["outputSchema"]["properties"]["path"]["items"]["properties"]),
            {"component", "role", "ref"},
        )
        self.assertEqual(tool["outputSchema"]["required"], [
            "app", "bundle_id", "pid", "snapshot", "complete", "path", "target_ref", "target_role",
            "open_submenus", "press_target", "submenu_press_attempts", "submenu_press_acknowledged",
            "target_press_attempted", "target_press_acknowledged", "final_leaf_activated", "message",
        ])

        response = self.request("tools/call", {
            "name": "mac_menu_resolve",
            "arguments": {"app": "No Such App 7f3c", "path": ["File", "Export"]},
        })["result"]
        self.assertTrue(response["isError"])
        failure = json.loads(response["content"][0]["text"])["error"]
        self.assertEqual(failure["code"], "APP_NOT_FOUND")
        self.assertFalse(failure["delivered"])
        self.assertEqual(failure["retry"], "fix")
        self.assertNotIn("fallback", failure)
        self.assertNotIn("fallback_guidance", failure)

        for open_submenus in (None, False):
            arguments = {"app": "No Such App 7f3c", "path": ["File", "Export"]}
            if open_submenus is not None:
                arguments["open_submenus"] = open_submenus
            result = self.request("tools/call", {"name": "mac_menu_resolve", "arguments": arguments})["result"]
            self.assertTrue(result["isError"])
            no_mutation = json.loads(result["content"][0]["text"])["error"]
            self.assertEqual(no_mutation["code"], "APP_NOT_FOUND")
            self.assertFalse(no_mutation["delivered"])

        for press_target in (None, False, True):
            arguments = {"app": "No Such App 7f3c", "path": ["File", "Export"]}
            if press_target is not None:
                arguments["press_target"] = press_target
            result = self.request("tools/call", {"name": "mac_menu_resolve", "arguments": arguments})["result"]
            self.assertTrue(result["isError"])
            no_target = json.loads(result["content"][0]["text"])["error"]
            self.assertEqual(no_target["code"], "APP_NOT_FOUND")
            self.assertFalse(no_target["delivered"])

        malformed = self.request("tools/call", {
            "name": "mac_menu_resolve",
            "arguments": {"app": "No Such App 7f3c", "path": ["File"], "open_submenus": 1},
        })["result"]
        self.assertTrue(malformed["isError"])
        invalid_flag = json.loads(malformed["content"][0]["text"])["error"]
        self.assertEqual(invalid_flag["code"], "INVALID_ARGS")
        self.assertNotIn("fallback", invalid_flag)
        self.assertNotIn("fallback_guidance", invalid_flag)

        malformed_target = self.request("tools/call", {
            "name": "mac_menu_resolve",
            "arguments": {"app": "No Such App 7f3c", "path": ["File"], "press_target": 1},
        })["result"]
        self.assertTrue(malformed_target["isError"])
        invalid_target_flag = json.loads(malformed_target["content"][0]["text"])["error"]
        self.assertEqual(invalid_target_flag["code"], "INVALID_ARGS")
        self.assertFalse(invalid_target_flag["delivered"])

    def test_14_ax_select_text_schema_and_private_errors(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        tool = listed["mac_ax_select_text"]
        schema = tool["inputSchema"]
        self.assertEqual(schema["required"], ["app", "ref", "expected_full_text", "target"])
        self.assertEqual(
            set(schema["properties"]),
            {"app", "ref", "expected_full_text", "target", "prefix", "suffix", "placement"},
        )
        self.assertEqual(schema["properties"]["expected_full_text"]["maxLength"], 100_000)
        self.assertEqual(schema["properties"]["target"]["maxLength"], 2_000)
        self.assertEqual(schema["properties"]["placement"]["enum"], ["select", "before", "after"])
        self.assertTrue(schema["additionalProperties"] is False)
        self.assertIn("no atomic compare-and-set", tool["description"])
        self.assertIn("Text contents are never returned", tool["description"])
        self.assertEqual(
            set(tool["outputSchema"]["properties"]),
            {"app", "placement", "range_utf16", "delivered", "verified", "checked", "message"},
        )
        self.assertIn("verified", tool["outputSchema"]["required"])
        self.assertFalse(tool["annotations"]["readOnlyHint"])
        self.assertFalse(tool["annotations"]["destructiveHint"])

        self.require_compatible_curtain_owner("unknown AX-ref validation")
        source_sentinel = "PRIVATE_SOURCE_SENTINEL"
        target_sentinel = "PRIVATE_TARGET_SENTINEL"
        response = self.request("tools/call", {
            "name": "mac_ax_select_text",
            "arguments": {
                "app": "TextEdit",
                "ref": "not-a-ref",
                "expected_full_text": source_sentinel,
                "target": target_sentinel,
            },
        })
        error_text = response["result"]["content"][0]["text"]
        self.assertTrue(response["result"].get("isError", False))
        self.assertNotIn(source_sentinel, error_text)
        self.assertNotIn(target_sentinel, error_text)

    def test_09_ax_action_schema(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        schema = listed["mac_ax_action"]["inputSchema"]
        self.assertEqual(schema["required"], ["ref", "action"])
        self.assertEqual(schema["properties"]["app"]["type"], "string")
        self.assertEqual(schema["properties"]["background"]["type"], "boolean")
        self.assertIn("actions other than focus and raise use the background AX path by default", listed["mac_ax_action"]["description"])
        self.assertIn("foreground_changed", listed["mac_ax_action"]["outputSchema"]["properties"])
        self.assertIn("set_value", schema["properties"]["action"]["enum"])

    def test_16_background_key_schema(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        schema = listed["mac_key"]["inputSchema"]
        self.assertEqual(schema["properties"]["background"]["type"], "boolean")
        self.assertEqual(schema["properties"]["key_method"]["enum"], ["auto", "sky_key"])
        self.assertEqual(schema["properties"]["field"]["type"], "string")
        self.assertIn("expected AX ref", schema["properties"]["field"]["description"])
        self.assertEqual(schema["properties"]["screenshot_id"]["type"], "string")
        text_schema = listed["mac_type_text"]["inputSchema"]["properties"]
        self.assertEqual(text_schema["key_method"]["enum"], ["auto", "sky_key"])
        self.assertEqual(text_schema["field"]["type"], "string")
        self.assertEqual(text_schema["screenshot_id"]["type"], "string")
        self.assertEqual(schema["properties"]["modifiers"]["items"]["enum"], ["cmd", "shift", "alt", "ctrl"])
        self.assertIn("Without screenshot_id", schema["properties"]["background"]["description"])
        self.assertIn("With screenshot_id, all modifiers", schema["properties"]["background"]["description"])
        self.assertIn("another known app must be in front", schema["properties"]["background"]["description"])
        self.assertIn("Secure Event Input must be off", schema["properties"]["background"]["description"])
        self.assertIn("field and window", schema["properties"]["screenshot_id"]["description"])
        self.assertIn("first keyboard post consumes it", schema["properties"]["screenshot_id"]["description"])
        self.assertIn("process-targeted", listed["mac_key"]["description"])
        self.assertIn("Inspect before another effect", listed["mac_key"]["description"])
        self.assertIn("window-numbered key pair", schema["properties"]["background"]["description"])
        self.assertIn("visual keyboard fallback, and foreground input always return false", listed["mac_key"]["outputSchema"]["properties"]["verified"]["description"].lower())
        self.assertIn("background shortcuts", listed["mac_key"]["outputSchema"]["properties"]["verified"]["description"])
        self.assertIn("not confirmation that", listed["mac_key"]["outputSchema"]["properties"]["event_posted"]["description"])

    def test_17_compatible_owner_background_key_accepts_supported_modifiers_before_app_lookup(self):
        # An unknown app fails before any event can be posted. Reaching APP_NOT_FOUND proves that
        # each combination passed mac_key's argument checks rather than being rejected as unsupported.
        self.require_compatible_curtain_owner("post-guard background-key validation")
        for modifiers in (["cmd"], ["alt"], ["ctrl"], ["shift"], ["cmd", "shift", "alt", "ctrl"]):
            with self.subTest(modifiers=modifiers):
                error = self.error_details("mac_key", {
                    "key": "z", "modifiers": modifiers, "background": True, "app": "No Such App 7f3c",
                })
                self.assertEqual(error["code"], "APP_NOT_FOUND")

    def test_05_unknown_method_is_json_rpc_error(self):
        response = self.request("unknown/method")
        self.assertEqual(response["error"]["code"], -32601)

    def test_15_a_new_version_knows_recordings_that_ended_before_it(self):
        with tempfile.TemporaryDirectory(prefix="mcpr-", dir="/private/tmp") as folder, \
                tempfile.NamedTemporaryFile(suffix=".mov") as movie:
            movie.write(b"movie")
            movie.flush()
            handoff = {"state": {"recordings": [{"id": "earlier", "path": movie.name, "duration": 5, "started_at": time.time() - 60.5}]}}
            calls = "".join(json.dumps({"jsonrpc": "2.0", "id": number, "method": "tools/call",
                                        "params": {"name": tool, "arguments": {"recording_id": "earlier"}}}) + "\n"
                            for number, tool in enumerate(("mac_record_status", "mac_record_stop")))
            environment = {**os.environ, "MACCONTROL_UPDATE_HANDOFF": json.dumps(handoff)}
            if TEST_STATE_SERVER:
                # Not the person's own state, in which a pause would refuse both calls.
                environment[TEST_STATE_VARIABLE] = make_test_state(os.path.join(folder, "state"), always=[{}])
            ended = subprocess.run([TEST_STATE_SERVER or SERVER], input=calls, capture_output=True, text=True, timeout=20,
                                   env=environment)
            for line in ended.stdout.splitlines():
                content = json.loads(line)["result"]["content"][0]["text"]
                self.assertNotIn("Unknown recording_id", content)
                # With the Screen Curtain on, results are withheld.
                if "Curtain" not in content:
                    result = json.loads(content)
                    self.assertEqual((result["state"], result["path"], result["bytes"]), ("ready", movie.name, 5))
            self.assertEqual(len(ended.stdout.splitlines()), 2)

    def test_18_markup_schema_is_additive_and_uses_normalized_regions(self):
        listed = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        screenshot = listed["mac_screenshot"]
        self.assertEqual(set(screenshot["inputSchema"]["properties"]),
                         {"app", "background", "window", "display", "full_resolution", "capture_method"})
        self.assertEqual(screenshot["outputSchema"]["required"],
                         ["width", "height", "full_resolution", "display", "display_id", "coordinate_space",
                          "background", "screenshot_id", "window", "window_id", "window_frame", "front_app", "message"])
        self.assertEqual(screenshot["outputSchema"]["properties"]["screenshot_id"]["type"], "string")
        self.assertEqual(screenshot["inputSchema"]["properties"]["capture_method"]["enum"], ["auto", "skylight"])
        self.assertEqual(screenshot["outputSchema"]["properties"]["capture_method"]["enum"],
                         ["screen_capture_kit", "skylight"])
        self.assertNotIn("ocr", screenshot["outputSchema"]["properties"])

        markup = listed["mac_screenshot_markup"]
        properties = markup["inputSchema"]["properties"]
        self.assertEqual(set(properties),
                         {"app", "background", "window", "display", "full_resolution", "annotations", "redactions", "ocr",
                          "capture_method", "include_ocr_candidates", "number_ocr_candidates"})
        self.assertEqual(properties["include_ocr_candidates"]["type"], "boolean")
        self.assertIn("Requires ocr:true", properties["include_ocr_candidates"]["description"])
        self.assertEqual(properties["number_ocr_candidates"]["type"], "boolean")
        self.assertIn("Requires include_ocr_candidates:true and ocr:true",
                      properties["number_ocr_candidates"]["description"])
        self.assertEqual(properties["capture_method"]["enum"], ["auto", "skylight"])
        self.assertEqual(properties["redactions"]["items"]["required"], ["x", "y", "width", "height"])
        self.assertEqual(properties["annotations"]["items"]["required"], ["type", "x1", "y1", "x2", "y2"])
        self.assertEqual(markup["outputSchema"]["properties"]["recognized_text"]["type"], "array")
        candidates = markup["outputSchema"]["properties"]["recognized_text_candidates"]
        self.assertEqual(candidates["type"], "array")
        self.assertEqual(candidates["maxItems"], 100)
        self.assertEqual(candidates["items"]["properties"]["verified"]["type"], "boolean")
        self.assertEqual(candidates["items"]["properties"]["index"]["minimum"], 1)
        self.assertEqual(candidates["items"]["properties"]["marker_bounds"]["properties"]["x"]["type"],
                         "integer")
        self.assertNotIn("index", candidates["items"]["required"])
        self.assertNotIn("marker_bounds", candidates["items"]["required"])
        self.assertIn("recognized_text_candidates", markup["outputSchema"]["required"])
        self.assertEqual(markup["outputSchema"]["properties"]["coordinate_space"]["enum"], ["display", "window"])
        self.assertEqual(markup["outputSchema"]["properties"]["screenshot_id"]["type"], "string")
        self.assertEqual(markup["outputSchema"]["properties"]["capture_method"]["enum"],
                         ["screen_capture_kit", "skylight"])
        self.assertIn("background", listed["mac_mouse"]["inputSchema"]["properties"])
        mouse_input = listed["mac_mouse"]["inputSchema"]["properties"]
        self.assertEqual(mouse_input["method"]["enum"], ["auto", "mouse", "sky_click"])
        self.assertEqual(mouse_input["ocr_candidate_index"]["type"], "integer")
        self.assertEqual(mouse_input["ocr_candidate_index"]["minimum"], 1)
        self.assertEqual(listed["mac_mouse"]["inputSchema"]["required"], ["action"])
        mouse_one_of = listed["mac_mouse"]["inputSchema"]["oneOf"]
        self.assertEqual(len(mouse_one_of), 2)
        self.assertEqual(mouse_one_of[0]["required"], ["x", "y"])
        self.assertEqual(mouse_one_of[0]["not"]["required"], ["ocr_candidate_index"])
        self.assertEqual(mouse_one_of[1]["required"], ["ocr_candidate_index"])
        self.assertEqual(set(requirement for branch in mouse_one_of[1]["not"]["anyOf"]
                             for requirement in branch["required"]), {"x", "y", "to_x", "to_y"})
        self.assertNotIn("screenshot_id", listed["mac_mouse"]["inputSchema"]["required"])
        self.assertIn("screenshot_id", mouse_input)
        self.assertIn("verified", listed["mac_mouse"]["outputSchema"]["properties"])
        self.assertEqual(listed["mac_mouse"]["outputSchema"]["properties"]["method"]["enum"],
                         ["ax_press", "mouse", "sky_click"])
        self.assertIn("event_posted", listed["mac_mouse"]["outputSchema"]["properties"])
        self.assertEqual(listed["mac_mouse"]["outputSchema"]["required"],
                         ["action", "app", "method", "event_posted", "delivered", "verified", "window", "foreground_app_before",
                          "foreground_app_after", "foreground_changed", "message"])

        rejected = self.error_details("mac_screenshot_markup", {
            "ocr": False, "include_ocr_candidates": True
        })
        self.assertEqual(rejected, {"code": "INVALID_ARGS", "delivered": False, "retry": "fix"})
        rejected = self.error_details("mac_screenshot_markup", {"number_ocr_candidates": True})
        self.assertEqual(rejected, {"code": "INVALID_ARGS", "delivered": False, "retry": "fix"})
        rejected = self.error_details("mac_screenshot_markup", {
            "include_ocr_candidates": True, "number_ocr_candidates": True, "ocr": False
        })
        self.assertEqual(rejected, {"code": "INVALID_ARGS", "delivered": False, "retry": "fix"})
        rejected = self.error_details("mac_screenshot_markup", {
            "include_ocr_candidates": True, "number_ocr_candidates": 1
        })
        self.assertEqual(rejected, {"code": "INVALID_ARGS", "delivered": False, "retry": "fix"})

        response = self.request("tools/call", {"name": "mac_screenshot_markup", "arguments": {"secret": "x"}})
        self.assertTrue(response["result"]["isError"])
        self.assertIn("mac_screenshot_markup does not take secret", response["result"]["content"][0]["text"])

    def test_mouse_ocr_candidate_gate_precedes_any_background_dispatch(self):
        source_path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                   "..", "Sources", "MacControl", "MacControl.swift")
        with open(source_path, encoding="utf-8") as source_file:
            source = source_file.read()
        start = source.index("private func mouse(_ rawArgs: [String: Any])")
        end = source.index("private func recheckForegroundMousePolicy", start)
        mouse = source[start:end]
        self.assertLess(mouse.index("indexedCandidateMouseArguments"), mouse.index('if method == "sky_click"'))
        self.assertIn('guard rawArgs.keys.contains("ocr_candidate_index") else { return rawArgs }', source)
        self.assertIn("candidateBoundsByIndex: capture.ocrCandidateBoundsByIndex", source)
        self.assertIn("protectedRects: capture.redactedRects + capture.ocrMarkerRects", source)
        self.assertIn("resolvedArgs[\"x\"] = Double(point.x)", source)
        self.assertIn("resolvedArgs[\"y\"] = Double(point.y)", source)
        ax_start = source.index("private func backgroundMouse(")
        ax_end = source.index("private func requireCapturedAXMouseWindowStillCurrent", ax_start)
        ax_route = source[ax_start:ax_end]
        self.assertLess(ax_route.index("validateBackgroundWindow(window, topology: topology)"),
                        ax_route.index("AXUIElementCopyElementAtPosition"))
        visual_start = source.index("private func backgroundVisualMouse(")
        visual_end = source.index("private func skyLightBackgroundMouse(", visual_start)
        event_route = source[visual_start:visual_end]
        self.assertLess(event_route.index("validateBackgroundMouseWindow(window, topology: topology"),
                        event_route.index("for (index, event) in events.enumerated()"))
        storage_start = source.index("coordinateCapture.numberedOCRCandidateScreenshotID = nil")
        storage_end = source.index("lastCapture = coordinateCapture", storage_start)
        stored_candidate_geometry = source[storage_start:storage_end]
        self.assertIn("coordinateCapture.ocrCandidateBoundsByIndex[index] = candidate.bounds", stored_candidate_geometry)
        self.assertNotIn("candidate.text", stored_candidate_geometry)

    def test_19_non_browser_status_calls_do_not_access_curtain_or_browser_state(self):
        sandbox_exec = "/usr/bin/sandbox-exec"
        protected_paths = [
            os.path.join(os.path.expanduser("~"), "Library", "Application Support", "MacControl", "curtain-state"),
            os.path.join(os.path.expanduser("~"), "Library", "Application Support", "MacControl", "curtain-enable-request"),
            os.path.join(os.path.expanduser("~"), "Library", "Group Containers", "group.tw.com.eaman.MacControlBrowser"),
        ]
        denied_paths = " ".join(f"(subpath {json.dumps(path)})" for path in protected_paths)
        profile = f"(version 1) (allow default) (deny file-read* file-write* {denied_paths} (with send-signal SIGKILL))"

        # A harmless command distinguishes a sandbox-exec/profile-application denial from a
        # real server access violation. The actual MCP child below is never retried or skipped.
        try:
            preflight = subprocess.run(
                [sandbox_exec, "-p", profile, "/usr/bin/true"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                text=True,
                timeout=5,
            )
        except subprocess.TimeoutExpired:
            self.fail("sandbox-exec preflight timed out")
        if preflight.returncode != 0:
            diagnostic = preflight.stderr.lower()
            if any(marker in diagnostic for marker in ("sandbox_apply", "sandbox_init", "operation not permitted")):
                self.skipTest("the system refused to apply the restrictive sandbox")
            self.fail(f"sandbox-exec preflight failed with status {preflight.returncode}")

        requests = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "mac_status", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "mac_curtain_status", "arguments": {}}},
        ]
        try:
            completed = subprocess.run(
                [sandbox_exec, "-p", profile, os.path.abspath(SERVER)],
                input="".join(json.dumps(request) + "\n" for request in requests),
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=15,
            )
        except subprocess.TimeoutExpired:
            self.fail("the sandboxed MCP server did not finish its status calls")

        self.assertNotIn(completed.returncode, (-9, 128 + 9), "the sandboxed MCP child was killed")
        self.assertEqual(completed.returncode, 0, "the sandboxed MCP server exited unsuccessfully")
        responses = [json.loads(line) for line in completed.stdout.splitlines()]
        self.assertEqual([response.get("id") for response in responses], [1, 2, 3])

        initialized = responses[0]["result"]
        self.assertEqual(initialized["protocolVersion"], "2025-11-25")
        self.assertIn("tools", initialized["capabilities"])

        status_result = responses[1]["result"]
        self.assertFalse(status_result.get("isError", False))
        status = status_result["structuredContent"]
        self.assertEqual(json.loads(status_result["content"][0]["text"]), status)
        self.assertIsInstance(status["screen_recording"], bool)
        self.assertIsInstance(status["accessibility"], bool)
        self.assertIsInstance(status["display_available"], bool)
        self.assertIsInstance(status["screen_locked"], bool)
        self.assertIn(status["curtain_state"], {"off", "preparing", "active", "releasing", "fault"})

        curtain_result = responses[2]["result"]
        self.assertFalse(curtain_result.get("isError", False))
        curtain = curtain_result["structuredContent"]
        self.assertEqual(json.loads(curtain_result["content"][0]["text"]), curtain)
        self.assertIn(curtain["state"], {"off", "preparing", "active", "releasing", "fault"})
        self.assertIsInstance(curtain["native_screen_locked"], bool)
        self.assertIsInstance(curtain["display_count"], int)

    def test_20_verified_legacy_owner_fault_pauses_actions_without_delivery(self):
        if not self.__class__.legacy_incompatible_owner:
            self.skipTest("legacy branch requires lsappinfo pre-build-41 metadata and the matching MCP diagnostic")

        def curtain_status():
            response = self.request("tools/call", {"name": "mac_curtain_status", "arguments": {}})["result"]
            self.assertFalse(response.get("isError", False))
            status = response["structuredContent"]
            self.assertEqual(json.loads(response["content"][0]["text"]), status)
            self.assertEqual(status["state"], "fault")
            self.assertIn(LEGACY_OWNER_MISMATCH, status["message"])
            self.assertIn("paused", status["message"].lower())
            return status

        curtain_status()
        for name, arguments in [
            ("mac_key", {"key": "☃"}),
            ("mac_type_text", {"text": "", "app": "No Such App 7f3c"}),
            ("mac_ax_action", {"ref": "bad-ref", "action": "not-an-action"}),
        ]:
            with self.subTest(name=name, arguments=arguments):
                self.assertEqual(self.error_details(name, arguments), {
                    "code": "SETUP_PROBLEM", "delivered": False, "retry": "user",
                })
        curtain_status()


class MacKeyPrePromptValidationSourceContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source_path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                   "..", "Sources", "MacControl", "MacControl.swift")
        with open(source_path, encoding="utf-8") as source_file:
            cls.source = source_file.read()

    def test_field_without_background_is_rejected_before_prompt_and_direct_dispatch(self):
        answer_start = self.source.index("func answer(tool name: String, arguments: [String: Any], cancellation: Cancellation)")
        answer_end = self.source.index("private func validateToolArgumentNames", answer_start)
        answer = self.source[answer_start:answer_end]
        self.assertLess(answer.index("try validateToolArgumentNames(name, arguments)"),
                        answer.index("OperationPromptPresentationPolicy.context"))

        validation_start = self.source.index("private func validateToolArgumentNames(")
        validation_end = self.source.index("\n    private func ", validation_start + len("private func validateToolArgumentNames("))
        validation = self.source[validation_start:validation_end]
        self.assertIn('if name == "mac_key", args["field"] != nil', validation)
        self.assertIn("let background = try backgroundFlag(args)", validation)
        self.assertIn("field is only used with background: true; no key was sent.", validation)

        call_start = self.source.index("private func callTool(_ name: String, _ args: [String: Any])")
        call_end = self.source.index("\n    private struct ", call_start)
        self.assertIn("try validateToolArgumentNames(name, args)", self.source[call_start:call_end])


class AppApprovalSourceContractTests(unittest.TestCase):
    """Runs without a server, unlike MCPProtocolTests."""

    def main_source(self):
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "MacControl", "MacControl.swift")
        with open(path, encoding="utf-8") as source:
            return source.read()

    def test_ended_process_does_not_ask_for_the_whole_screen(self):
        # A ref or screenshot of an app that quit must be reported as outdated, not become a wider question.
        text = self.main_source()
        body = text.split("private func approvalTargets(", 1)[1].split("// MARK: - Sharing the Mac", 1)[0]
        self.assertIn("current.tv_sec == start.tv_sec, current.tv_usec == start.tv_usec else { return nil }", body)
        for lookup in ("target(ref.pid, startedAt: ref.processStart)",
                       "target(session.frame.surface.pid, startedAt: session.frame.surface.processStart)",
                       "target(window.pid, startedAt: window.processStart)"):
            self.assertIn(lookup, body)

    def test_menu_press_recheck_resolves_the_named_app(self):
        # mac_menu_resolve takes no ref, so a recheck that looks for one refuses every press.
        body = self.main_source().split("func recheckCurrentMenuMutationPolicy() throws {", 1)[1].split("func validateTargetPressState()", 1)[0]
        self.assertIn("requireAXObservationTarget(args, route: currentRoute", body)
        self.assertNotIn("managedAXPolicyTarget(args", body)


class BackgroundMouseFallbackSourceContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source_path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                   "..", "Sources", "MacControl", "MacControl.swift")
        with open(source_path, encoding="utf-8") as source_file:
            source = source_file.read()
        cls.source = source
        ax_start = source.index("private func backgroundMouse(")
        ax_end = source.index("private func requireCapturedAXMouseWindowStillCurrent", ax_start)
        cls.background_mouse = source[ax_start:ax_end]
        action_start = cls.background_mouse.index("outcome = try axAction(")
        catch_start = cls.background_mouse.index("} catch {", action_start)
        catch_end = cls.background_mouse.index("\n        guard outcome.delivered", catch_start)
        cls.ax_failure_route = cls.background_mouse[catch_start:catch_end]

        preflight_start = source.index("private func backgroundInputWindow(")
        preflight_end = source.index("private func visualInputWindow(", preflight_start)
        cls.background_input_window = source[preflight_start:preflight_end]
        visual_input_end = source.index("private func visualMouseAuthorizationEntry(", preflight_end)
        cls.visual_input_window = source[preflight_end:visual_input_end]
        identity_start = source.index("private func requireScreenshotWindowIdentityStillCurrent(")
        identity_end = source.index("private func validateScreenshotID(", identity_start)
        cls.screenshot_window_identity = source[identity_start:identity_end]

        dispatch_start = source.index("private func mouse(_ rawArgs: [String: Any])")
        dispatch_end = source.index("private func recheckForegroundMousePolicy", dispatch_start)
        cls.mouse_dispatch = source[dispatch_start:dispatch_end]
        visual_start = source.index("private func backgroundVisualMouse(")
        visual_end = source.index("private func skyLightBackgroundMouse(", visual_start)
        cls.visual_mouse = source[visual_start:visual_end]
        recheck_start = source.index("private func recheckVisualMousePolicy(")
        recheck_end = source.index("private func recheckVisualInputPolicy(", recheck_start)
        cls.visual_mouse_recheck = source[recheck_start:recheck_end]
        keyboard_target_start = source.index("private func visualBackgroundTarget(")
        keyboard_target_end = source.index("private func visualKeyboardRoute(", keyboard_target_start)
        cls.visual_background_target = source[keyboard_target_start:keyboard_target_end]
        visual_text_start = source.index("private func visualTypeText(")
        visual_key_start = source.index("private func visualKey(", visual_text_start)
        cls.visual_type_text = source[visual_text_start:visual_key_start]
        visual_key_end = source.index("private func backgroundShortcutApp(", visual_key_start)
        cls.visual_key = source[visual_key_start:visual_key_end]
        type_dispatch_start = source.index("private func typeText(")
        key_dispatch_start = source.index("private func key(", type_dispatch_start)
        cls.type_dispatch = source[type_dispatch_start:key_dispatch_start]
        key_dispatch_end = source.index("\n    private func ", key_dispatch_start + len("private func key("))
        cls.key_dispatch = source[key_dispatch_start:key_dispatch_end]

    def test_only_current_explicit_screenshot_allows_pre_dispatch_stale_ref_fallback(self):
        route = self.ax_failure_route
        fallback_start = route.index("if let failure, failure.kind == .staleRef")
        fallback_end = route.index("\n            }", fallback_start)
        stale_ref_fallback = route[fallback_start:fallback_end]

        self.assertIn("failure.delivered != true", stale_ref_fallback)
        self.assertIn('let screenshotID = args["screenshot_id"] as? String', stale_ref_fallback)
        self.assertIn("screenshotID == capture.screenshotID", stale_ref_fallback)
        self.assertIn("currentCapture.screenshotID == screenshotID", stale_ref_fallback)
        self.assertIn("try validateScreenshotID(args, required: true)", stale_ref_fallback)
        self.assertIn("try requireCapturedAXMouseWindowStillCurrent(window, element: windowElement, topology: topology)",
                      stale_ref_fallback)
        self.assertIn("throw AXMouseUnavailable()", stale_ref_fallback)

    def test_ax_press_fallback_allowlist_requires_proven_unsupported_error(self):
        route = self.ax_failure_route
        allowlist_match = re.search(
            r"let provenNotSentAXErrors:\s*Set<Int>\s*=\s*\[(.*?)\]",
            route,
            re.DOTALL,
        )
        self.assertIsNotNone(allowlist_match)
        self.assertEqual(
            re.sub(r"\s+", "", allowlist_match.group(1)),
            "Int(AXError.actionUnsupported.rawValue),"
            "Int(AXError.notImplemented.rawValue),"
            "Int(AXError.illegalArgument.rawValue)",
        )

        unsupported_start = route.index("if let failure, failure.kind == .unsupported")
        unsupported_end = route.index("\n            }", unsupported_start)
        unsupported_fallback = route[unsupported_start:unsupported_end]
        self.assertIn("failure.delivered != true", unsupported_fallback)
        self.assertIn('failure.details["ax_error"] as? Int', unsupported_fallback)
        self.assertIn("provenNotSentAXErrors.contains(axError)", unsupported_fallback)
        self.assertIn("throw AXMouseUnavailable()", unsupported_fallback)

    def test_overlay_check_works_without_an_application_object(self):
        # The public AppKit query always answers 0 in this helper, so using it would refuse every click.
        sources = Path(__file__).resolve().parents[1] / "Sources/MacControl"
        screen = (sources / "ComputerUseScreen.swift").read_text(encoding="utf-8")
        self.assertEqual(screen.count("hitTest: WindowServerHitTest.window(at:)"), 2)
        self.assertNotIn("NSWindow.windowNumber(at:", screen)
        server = (sources / "MacControl.swift").read_text(encoding="utf-8")
        owner = server[server.index("private func windowOwner(at"):server.index("private func approvedFrontApp(")]
        self.assertLess(owner.index("WindowServerHitTest.window(at: point)"), owner.index("windows?.first"))

    def test_a_floating_window_is_reachable_only_by_name_in_front_and_never_for_keys(self):
        screen = (Path(__file__).resolve().parents[1] / "Sources/MacControl/ComputerUseScreen.swift").read_text(encoding="utf-8")
        self.assertEqual(screen.count("VisibleWindowCover.floatingLayer"), 1)
        self.assertIn("(!background && $0.id == windowID\n"
                      "                                      && $0.isEligible(onLayer: VisibleWindowCover.floatingLayer))", screen)
        validate = screen[screen.index("static func validate(_ surface"):screen.index("static func validateClickContext(")]
        self.assertIn("guard surface.layer == 0 || (!surface.background && !keyboard) else", validate)
        # Every later check must see the same window still on the level it was captured on.
        self.assertEqual(screen.count("isEligible(onLayer: surface.layer)"), 2)
        self.assertIn("quartz.isShareable(onLayer: surface.layer)", validate)
        server = (Path(__file__).resolve().parents[1] / "Sources/MacControl/MacControl.swift").read_text(encoding="utf-8")
        self.assertIn("surface.layer == 0 && ComputerUseKeyboardReadiness.next(", server)

    def test_pre_ax_stale_window_ref_requires_exact_identity_before_visual_route(self):
        preflight = self.background_input_window
        self.assertIn("allowStaleAXWindowRefForVisualFallback", preflight)
        self.assertIn("failure.kind == .staleRef && failure.delivered != true", preflight)
        self.assertIn("try validateScreenshotID(args, required: true)", preflight)
        self.assertIn("try requireScreenshotWindowIdentityStillCurrent(window, topology: topology)", preflight)
        self.assertIn("staleAXWindowRef = true", preflight)

        identity = self.screenshot_window_identity
        for helper in (
            "ScreenshotWindowIdentity.topologyIsUnchanged",
            "ScreenshotWindowIdentity.processStartMatches",
            "ScreenshotWindowIdentity.accessibilityWindowIDMatches",
            "ScreenshotWindowIdentity.accessibilityGeometryMatchesWhenWindowIDUnavailable",
            "ScreenshotWindowIdentity.skyLightCaptureIsEligible",
            "ScreenshotWindowIdentity.skyLightCurrentQuartzMatches",
            "ScreenshotWindowIdentity.matchCounts",
        ):
            self.assertIn(helper, identity)
        self.assertIn("target.captureMethod == .skyLight", identity)
        self.assertIn("matches.hasUniqueExactMatch", identity)
        self.assertIn("visibleMatches.hasUniqueExactMatch", identity)
        # Every fallback must prove the window is still on screen, not only one without an AX element.
        self.assertLess(identity.index("guard ScreenshotWindowIdentity.isOnScreen("),
                        identity.index("if target.element == nil"))
        # Panels and dialogs use other window layers and can be captured too.
        self.assertIn("onScreenQuartzWindows(anyLayer: true)", identity)

        self.assertIn("if input.staleAXWindowRef", self.mouse_dispatch)
        self.assertIn("catch let failure as ToolFailure where failure.kind == .staleRef", self.mouse_dispatch)
        self.assertIn("allowStaleAXWindowRef: true", self.mouse_dispatch)
        self.assertIn("validateBackgroundMouseWindow(window, topology: topology", self.visual_mouse)
        exact_recheck = self.visual_mouse.index(
            "try requireScreenshotWindowIdentityStillCurrent(window, topology: topology)")
        self.assertIn("allowStaleAXWindowRef: allowStaleAXWindowRef", self.visual_mouse_recheck)
        final_token_check = self.visual_mouse.rindex("try validateScreenshotID(args, required: true)")
        event_dispatch = self.visual_mouse.index("for (index, event) in events.enumerated()")
        capture_consumption = self.visual_mouse.index("lastCapture = nil")
        self.assertLess(exact_recheck, final_token_check)
        self.assertLess(final_token_check, capture_consumption)
        self.assertLess(capture_consumption, event_dispatch)

    def test_explicit_screenshot_mouse_enables_stale_ref_fallback_but_sky_click_does_not(self):
        sky_start = self.mouse_dispatch.index('if method == "sky_click"')
        mouse_start = self.mouse_dispatch.index('if method == "mouse"', sky_start)
        auto_start = self.mouse_dispatch.index("if background {", mouse_start)
        sky_route = self.mouse_dispatch[sky_start:mouse_start]
        mouse_route = self.mouse_dispatch[mouse_start:auto_start]

        self.assertNotIn("allowStaleAXWindowRefForVisualFallback", sky_route)
        self.assertIn("allowStaleAXWindowRefForVisualFallback: true", mouse_route)
        self.assertIn("allowStaleAXWindowRef: true", mouse_route)
        self.assertIn("requireScreenshotID: true", self.visual_input_window)
        self.assertIn("allowStaleAXWindowRefForVisualFallback: allowStaleAXWindowRefForVisualFallback",
                      self.visual_input_window)
        self.assertIn("where allowStaleAXWindowRefForVisualFallback && !forSkyLightInput",
                      self.background_input_window)

    def test_screenshot_keyboard_fallback_revalidates_window_before_dispatch(self):
        self.assertIn("if visual { return try visualTypeText(value, args: args, allowStaleAXWindowRef: true) }",
                      self.type_dispatch)
        self.assertIn("allowStaleAXWindowRef: true", self.key_dispatch)
        self.assertIn("allowStaleAXWindowRef: Bool = false", self.visual_type_text)
        self.assertIn("allowStaleAXWindowRef: Bool = false", self.visual_key)
        self.assertIn("allowStaleAXWindowRefForVisualFallback: allowStaleAXWindowRef",
                      self.visual_background_target)

        for route in (self.visual_type_text, self.visual_key):
            recheck = route.index("recheckVisualInputPolicy(")
            exact_window = route.index("requireScreenshotWindowIdentityStillCurrent(window, topology: topology)")
            consume = route.index("consumeVisualScreenshot(args)")
            dispatch = route.index(".postToPid(target.processIdentifier)")
            self.assertLess(recheck, exact_window)
            self.assertLess(exact_window, consume)
            self.assertLess(consume, dispatch)

        sky_start = self.source.index("private func skyLightTypeText(")
        sky_end = self.source.index("private func shouldUseWindowedSkyLightRoute(", sky_start)
        sky_route = self.source[sky_start:sky_end]
        self.assertIn("expectedRoute: expectedRoute", sky_route)
        self.assertNotIn("allowStaleAXWindowRef: true", sky_route)

    def test_other_ax_failures_throw_without_entering_visual_fallback(self):
        route = self.ax_failure_route
        stale_ref_fallback = route[route.index("if let failure, failure.kind == .staleRef"):]
        self.assertIn("failure?.kind == .outcomeUnknown", stale_ref_fallback)
        self.assertIn("failure?.delivered != false", stale_ref_fallback)
        self.assertIn("throw error", stale_ref_fallback)
        self.assertNotIn(".permissionDenied", stale_ref_fallback)
        self.assertNotIn(".staleScreenshot", stale_ref_fallback)
        self.assertIn("catch is AXMouseUnavailable", self.mouse_dispatch)
        self.assertIn("return try backgroundVisualMouse(args, action: action, target: visualTarget, window: window,",
                      self.mouse_dispatch)
        self.assertLess(self.visual_mouse.index("try validateScreenshotID(args, required: true)"),
                        self.visual_mouse.index("lastCapture = nil"))


if __name__ == "__main__":
    if len(sys.argv) > 1:
        SERVER = sys.argv[1]
    if len(sys.argv) > 2:
        TEST_STATE_SERVER = sys.argv[2]
    unittest.main(argv=[sys.argv[0]], verbosity=2)
