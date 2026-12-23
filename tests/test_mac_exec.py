import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

from tool_descriptions import check_output_schemas, check_tool_descriptions, structured_result_problems

SERVER = os.environ.get(
    "MAC_EXEC_SERVER",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".build", "mac-exec-mcp"),
)
IMAGE = os.environ.get("MAC_EXEC_IMAGE", "mac-exec-sandbox:latest")
PROJECT = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
# Docker runtimes that run in a VM, such as Colima, share only some Mac folders with it; Colima shares
# the home folder but not the system temporary folder, so test folders live under the home folder.
# Set MAC_EXEC_TEST_TMPDIR to use another folder that the Docker VM can see.
TEST_ROOT = os.path.realpath(os.path.expanduser(os.environ.get("MAC_EXEC_TEST_TMPDIR", "~/.cache/mac-exec-tests")))


def make_temp(prefix):
    # Each test removes its own folder; the parent stays so concurrent runs can share it.
    os.makedirs(TEST_ROOT, mode=0o700, exist_ok=True)
    return tempfile.mkdtemp(prefix=prefix, dir=TEST_ROOT)


def alive(pid, wait=3):
    # A killed process can stay a zombie for a moment until it is reaped, so poll before deciding.
    deadline = time.monotonic() + wait
    while True:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            pass  # it exists but belongs to someone else
        if time.monotonic() >= deadline:
            return True
        time.sleep(0.1)


def find_runtime():
    """The runtime the sandbox tests use, as (MAC_EXEC_RUNTIME value, program), or None when neither has the image."""
    requested = os.environ.get("MAC_EXEC_RUNTIME")
    for kind, name in (("docker", "docker"), ("apple", "container")):
        if requested not in (None, kind):
            continue
        program = shutil.which(name) or f"/usr/local/bin/{name}"
        try:
            if subprocess.run([program, "image", "inspect", IMAGE], capture_output=True, timeout=30).returncode == 0:
                return kind, program
        except (OSError, subprocess.TimeoutExpired):
            pass
    return None


RUNTIME = find_runtime()


def sandbox_containers():
    """The names of every sandbox container, running or not."""
    kind, program = RUNTIME
    if kind == "docker":
        listed = subprocess.run([program, "ps", "-a", "--filter", "label=mac-exec=1", "--format", "{{.Names}}"],
                                capture_output=True, text=True, check=True, timeout=30).stdout
        return listed.split()
    listed = subprocess.run([program, "list", "--all", "--format", "json"],
                            capture_output=True, text=True, check=True, timeout=30).stdout
    configurations = [container["configuration"] for container in json.loads(listed)]
    return [c["id"] for c in configurations if (c.get("labels") or {}).get("mac-exec") == "1"]


class Server:
    def __init__(self, **env):
        self.temp = make_temp("mac-exec-test-")
        self.workspace = os.path.join(self.temp, "workspace")
        self.audit = os.path.join(self.temp, "audit", "audit.log")
        environment = dict(os.environ, MAC_EXEC_WORKSPACE=self.workspace, MAC_EXEC_AUDIT_LOG=self.audit)
        environment.pop("MAC_EXEC_ALLOW_HOST", None)
        environment.update(env)
        self.process = subprocess.Popen([SERVER], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, text=True, bufsize=1, env=environment)
        self.next_id = 0
        self.tools = None
        # The server creates the workspace while starting; wait until it answers.
        self.request("ping")

    def request(self, method, params=None):
        self.next_id += 1
        message = {"jsonrpc": "2.0", "id": self.next_id, "method": method}
        if params is not None:
            message["params"] = params
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()
        response = json.loads(self.process.stdout.readline())
        assert response["id"] == self.next_id
        return response

    def call(self, name, **arguments):
        result = self.request("tools/call", {"name": name, "arguments": arguments})["result"]
        return result.get("isError", False), result["content"][0]["text"]

    def ok(self, name, **arguments):
        """The result of a call that must succeed, checked against the tool's outputSchema."""
        result = self.request("tools/call", {"name": name, "arguments": arguments})["result"]
        if result.get("isError", False):
            raise AssertionError(result["content"][0]["text"])
        if self.tools is None:
            self.tools = {tool["name"]: tool for tool in self.request("tools/list")["result"]["tools"]}
        problems = structured_result_problems(self.tools[name], result)
        if problems:
            raise AssertionError(f"{name}: {problems}")
        return json.loads(result["content"][0]["text"])

    def tool_names(self):
        return {tool["name"] for tool in self.request("tools/list")["result"]["tools"]}

    def audit_entries(self):
        with open(self.audit, encoding="utf-8") as f:
            return [json.loads(line) for line in f]

    def close(self):
        self.process.stdin.close()
        self.process.wait(timeout=10)
        self.process.stdout.close()
        self.process.stderr.close()
        shutil.rmtree(self.temp)


class ProtocolAndFileTests(unittest.TestCase):
    def setUp(self):
        self.server = Server()

    def tearDown(self):
        self.server.close()

    def test_tools_and_host_exec_off_by_default(self):
        info = self.server.request("initialize", {"protocolVersion": "2025-11-25"})["result"]["serverInfo"]
        self.assertEqual(info["name"], "mac-exec")
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "App", "Info.plist"), "rb") as plist:
            self.assertEqual(info["version"], plistlib.load(plist)["CFBundleShortVersionString"])
        self.assertEqual(self.server.tool_names(),
                         {"exec_status", "sandbox_exec", "sandbox_read_file", "sandbox_write_file", "sandbox_list"})
        is_error, text = self.server.call("host_exec", command="echo hi", reason="testing that it is off")
        self.assertTrue(is_error)
        self.assertIn("turned off", text)

    def test_workspace_is_created_and_reported(self):
        status = self.server.ok("exec_status")
        self.assertEqual(os.path.realpath(status["workspace"]), os.path.realpath(self.server.workspace))
        self.assertTrue(os.path.isdir(self.server.workspace))
        self.assertFalse(status["host_exec_enabled"])

    def test_file_round_trip(self):
        written = self.server.ok("sandbox_write_file", path="notes/a.txt", content="中文 line\n")
        self.assertEqual(written["path"], "/workspace/notes/a.txt")
        self.server.ok("sandbox_write_file", path="/workspace/notes/a.txt", content="more\n", append=True)
        self.assertEqual(self.server.ok("sandbox_read_file", path="notes/a.txt")["content"], "中文 line\nmore\n")
        entries = self.server.ok("sandbox_list", path="notes")["entries"]
        self.assertEqual([(e["name"], e["type"], e["bytes"]) for e in entries], [("a.txt", "file", len("中文 line\nmore\n".encode()))])
        entries = self.server.ok("sandbox_list")["entries"]
        self.assertEqual([(e["name"], e["type"]) for e in entries], [("notes", "folder")])

    def test_paths_cannot_leave_the_workspace(self):
        outside = os.path.join(self.server.temp, "outside.txt")
        with open(outside, "w", encoding="utf-8") as f:
            f.write("secret")
        os.symlink(self.server.temp, os.path.join(self.server.workspace, "escape"))
        attempts = ["../outside.txt", "/workspace/../outside.txt", outside, "~/outside.txt",
                    "escape/outside.txt", "notes/../../outside.txt", "/etc/passwd"]
        for path in attempts:
            for tool, extra in (("sandbox_read_file", {}), ("sandbox_write_file", {"content": "x"}), ("sandbox_list", {})):
                with self.subTest(path=path, tool=tool):
                    is_error, text = self.server.call(tool, path=path, **extra)
                    self.assertTrue(is_error, text)
        with open(outside, encoding="utf-8") as f:
            self.assertEqual(f.read(), "secret")

    def test_invalid_arguments(self):
        calls = [
            ("sandbox_exec", {"command": ""}),
            ("sandbox_exec", {"command": "true", "timeout_seconds": 0}),
            ("sandbox_exec", {"command": "true", "timeout_seconds": 601}),
            ("sandbox_exec", {"command": "true", "timeout_seconds": True}),
            ("sandbox_exec", {"command": "true", "cwd": "../"}),
            ("sandbox_exec", {"command": "x" * 20_001}),
            ("sandbox_read_file", {"path": "missing.txt"}),
            ("sandbox_write_file", {"path": "a.txt"}),
        ]
        for name, arguments in calls:
            with self.subTest(name=name, arguments=str(arguments)[:60]):
                self.assertTrue(self.server.call(name, **arguments)[0])

    def test_utf8_is_not_split_at_the_limit(self):
        self.server.ok("sandbox_write_file", path="zh.txt", content="中文字")  # 3 bytes per character
        for limit, expected in ((1, ""), (3, "中"), (4, "中"), (5, "中"), (6, "中文"), (9, "中文字")):
            with self.subTest(limit=limit):
                result = self.server.ok("sandbox_read_file", path="zh.txt", max_bytes=limit)
                self.assertEqual(result["content"], expected)
                self.assertEqual(result["truncated"], limit < 9)

    def test_symlinked_folders_are_not_followed_for_writes(self):
        outside = os.path.join(self.server.temp, "outside")
        os.makedirs(outside)
        os.symlink(outside, os.path.join(self.server.workspace, "link"))
        for path in ("link/new.txt", "link"):
            with self.subTest(path=path):
                self.assertTrue(self.server.call("sandbox_write_file", path=path, content="x")[0])
        self.assertEqual(os.listdir(outside), [])

    def test_listing_is_capped(self):
        folder = os.path.join(self.server.workspace, "many")
        os.makedirs(folder)
        for i in range(600):
            open(os.path.join(folder, f"f{i:04}"), "w").close()
        result = self.server.ok("sandbox_list", path="many")
        self.assertEqual(len(result["entries"]), 500)
        self.assertTrue(result["truncated"])

    def test_append_and_nested_folders(self):
        self.server.ok("sandbox_write_file", path="a/b/c/log.txt", content="one\n")
        self.server.ok("sandbox_write_file", path="a/b/c/log.txt", content="two\n", append=True)
        self.assertEqual(self.server.ok("sandbox_read_file", path="a/b/c/log.txt")["content"], "one\ntwo\n")

    def test_links_are_listed_as_links(self):
        os.symlink("/etc", os.path.join(self.server.workspace, "etc-link"))
        entries = self.server.ok("sandbox_list")["entries"]
        self.assertEqual([(e["name"], e["type"]) for e in entries], [("etc-link", "link")])
        self.assertTrue(self.server.call("sandbox_list", path="etc-link")[0])

    def test_fifos_are_refused_without_blocking(self):
        os.mkfifo(os.path.join(self.server.workspace, "pipe"))
        started = time.monotonic()
        for tool, extra in (("sandbox_read_file", {}), ("sandbox_write_file", {"content": "x", "append": True}),
                            ("sandbox_write_file", {"content": "x"})):
            with self.subTest(tool=tool, extra=extra):
                is_error, text = self.server.call(tool, path="pipe", **extra)
                self.assertTrue(is_error, text)
                self.assertIn("not a regular file", text)
        self.assertLess(time.monotonic() - started, 5)

    def test_sensitive_workspace_is_refused(self):
        server = Server(MAC_EXEC_WORKSPACE="~/.ssh")
        try:
            status = server.ok("exec_status")
            self.assertTrue(any(".ssh" in problem for problem in status["problems"]))
            is_error, text = server.call("sandbox_list")
            self.assertTrue(is_error)
            self.assertIn("cannot be used", text)
        finally:
            server.close()


class SettingsTests(unittest.TestCase):
    def check_refused(self, expected, **env):
        server = Server(**env)
        try:
            problems = server.ok("exec_status")["problems"]
            self.assertTrue(any(expected in problem for problem in problems), problems)
            self.assertTrue(server.call("sandbox_list")[0])
        finally:
            server.close()

    def test_workspace_with_a_comma_is_refused(self):
        self.check_refused("comma", MAC_EXEC_WORKSPACE=os.path.join(tempfile.gettempdir(), "a,readonly"))

    def test_workspace_inside_the_project_is_refused(self):
        self.check_refused("overlaps", MAC_EXEC_WORKSPACE=os.path.join(PROJECT, "tests"))

    def test_workspace_containing_the_project_is_refused(self):
        self.check_refused("overlaps", MAC_EXEC_WORKSPACE=os.path.dirname(PROJECT))

    def test_unknown_runtime_is_reported(self):
        server = Server(MAC_EXEC_RUNTIME="podman")
        try:
            status = server.ok("exec_status")
            self.assertTrue(any("MAC_EXEC_RUNTIME" in problem for problem in status["problems"]), status["problems"])
            self.assertIsNone(status["runtime"])
        finally:
            server.close()

    def test_network_is_reported(self):
        server = Server()
        try:
            self.assertEqual(server.ok("exec_status")["network"], "bridge")
        finally:
            server.close()
        server = Server(MAC_EXEC_NETWORK="none")
        try:
            self.assertEqual(server.ok("exec_status")["network"], "none")
            sandbox = next(tool for tool in server.request("tools/list")["result"]["tools"] if tool["name"] == "sandbox_exec")
            self.assertIn("no network access", sandbox["description"])
        finally:
            server.close()

    def test_unknown_network_is_refused(self):
        self.check_refused("MAC_EXEC_NETWORK", MAC_EXEC_NETWORK="host")

    def test_no_network_with_apple_runtime_is_refused(self):
        self.check_refused("cannot run a container without a network", MAC_EXEC_NETWORK="none",
                           MAC_EXEC_RUNTIME="apple", MAC_EXEC_CONTAINER="/usr/bin/true")

    def test_sensitive_read_only_folders_are_refused(self):
        for folder in ("~", "~/.ssh", "~/Library", "~/.claude", "~/.cursor", "~/.gemini", "~/.password-store",
                       "~/.some-new-agent/settings"):
            with self.subTest(folder=folder):
                self.check_refused("MAC_EXEC_READONLY_DIRS", MAC_EXEC_READONLY_DIRS=folder)

    def test_read_only_folder_inside_the_workspace_is_refused(self):
        workspace = make_temp("mac-exec-ws-")
        try:
            os.mkdir(os.path.join(workspace, "shared"))
            self.check_refused("is in the workspace", MAC_EXEC_WORKSPACE=workspace,
                               MAC_EXEC_READONLY_DIRS=os.path.join(workspace, "shared"))
        finally:
            shutil.rmtree(workspace)

    def test_read_only_folder_containing_the_workspace_is_allowed(self):
        parent = make_temp("mac-exec-parent-")
        try:
            server = Server(MAC_EXEC_WORKSPACE=os.path.join(parent, "workspace"), MAC_EXEC_READONLY_DIRS=parent)
            try:
                self.assertEqual(server.ok("exec_status")["problems"], [])
            finally:
                server.close()
        finally:
            shutil.rmtree(parent, ignore_errors=True)

    def test_read_only_folder_reached_through_the_workspace_is_refused(self):
        workspace, outside = make_temp("mac-exec-ws-"), make_temp("mac-exec-out-")
        try:
            os.mkdir(os.path.join(outside, "data"))
            os.symlink(outside, os.path.join(workspace, "link"))
            self.check_refused("is in the workspace", MAC_EXEC_WORKSPACE=workspace,
                               MAC_EXEC_READONLY_DIRS=os.path.join(workspace, "link", "data"))
        finally:
            shutil.rmtree(workspace)
            shutil.rmtree(outside)

    def test_audit_log_reached_through_the_workspace_is_refused(self):
        workspace, outside = make_temp("mac-exec-ws-"), make_temp("mac-exec-out-")
        try:
            os.symlink(outside, os.path.join(workspace, "link"))
            log = os.path.join(workspace, "link", "audit.log")
            self.check_refused("reached through the workspace", MAC_EXEC_WORKSPACE=workspace, MAC_EXEC_AUDIT_LOG=log)
            # host_exec does not depend on the workspace, but it must not run without a safe log either.
            marker = os.path.join(outside, "ran")
            server = Server(MAC_EXEC_WORKSPACE=workspace, MAC_EXEC_AUDIT_LOG=log, MAC_EXEC_ALLOW_HOST="1")
            try:
                is_error, text = server.call("host_exec", command=f"touch '{marker}'", reason="testing the log check")
                self.assertTrue(is_error)
                self.assertIn("reached through the workspace", text)
                self.assertFalse(os.path.exists(marker))
                self.assertFalse(os.path.exists(os.path.join(outside, "audit.log")))
            finally:
                server.close()
        finally:
            shutil.rmtree(workspace)
            shutil.rmtree(outside)

    def test_audit_log_inside_the_workspace_is_refused(self):
        workspace = make_temp("mac-exec-ws-")
        try:
            self.check_refused("MAC_EXEC_AUDIT_LOG", MAC_EXEC_WORKSPACE=workspace,
                               MAC_EXEC_AUDIT_LOG=os.path.join(workspace, "logs", "audit.log"))
        finally:
            shutil.rmtree(workspace)


class HostExecTests(unittest.TestCase):
    def setUp(self):
        self.server = Server(MAC_EXEC_ALLOW_HOST="1")

    def tearDown(self):
        self.server.close()

    def test_every_tool_and_parameter_is_described(self):
        tools = self.server.request("tools/list")["result"]["tools"]
        check_tool_descriptions(self, tools)
        check_output_schemas(self, tools)

    def test_host_exec_runs_and_is_audited(self):
        self.assertIn("host_exec", self.server.tool_names())
        result = self.server.ok("host_exec", command="echo host-ok", reason="testing host execution")
        self.assertEqual(result["exit_code"], 0)
        self.assertEqual(result["stdout"].strip(), "host-ok")
        events = [(e["tool"], e["event"]) for e in self.server.audit_entries()]
        self.assertEqual(events, [("host_exec", "start"), ("host_exec", "end")])
        self.assertEqual(self.server.audit_entries()[0]["reason"], "testing host execution")

    def test_a_full_audit_log_is_moved_aside(self):
        self.server.ok("host_exec", command="echo first", reason="testing log rotation")
        with open(self.server.audit, "a") as log:
            log.write("x" * 10_000_000 + "\n")
        with open(self.server.audit + ".1", "w") as older:
            older.write("replaced\n")
        self.server.ok("host_exec", command="echo second", reason="testing log rotation")
        events = [(e["tool"], e["event"]) for e in self.server.audit_entries()]
        self.assertEqual(events, [("host_exec", "start"), ("host_exec", "end")])
        self.assertEqual(self.server.audit_entries()[0]["command"], "echo second")
        with open(self.server.audit + ".1") as older:
            self.assertIn("echo first", older.readline())
        self.assertEqual(oct(os.stat(self.server.audit).st_mode & 0o777), "0o600")

    def test_audit_names_the_client(self):
        self.server.request("initialize", {"protocolVersion": "2025-11-25", "clientInfo": {"name": "test-client\n", "version": "1"}})
        self.server.ok("host_exec", command="echo hi", reason="testing the client name")
        self.assertEqual({e.get("client") for e in self.server.audit_entries()}, {"test-client"})

    def test_host_exec_refusals(self):
        for arguments in ({"command": "echo hi"}, {"command": "echo hi", "reason": "short"},
                          {"command": "sudo ls", "reason": "needs admin rights"},
                          {"command": "echo a; su root", "reason": "needs admin rights"}):
            with self.subTest(arguments=arguments):
                self.assertTrue(self.server.call("host_exec", **arguments)[0])
        self.assertFalse(os.path.exists(self.server.audit))

    def test_host_exec_timeout_kills_every_process(self):
        pid_file = os.path.join(self.server.temp, "child.pid")
        result = self.server.ok("host_exec", command=f"sleep 300 & echo $! > '{pid_file}'; sleep 30",
                                reason="testing the timeout", timeout_seconds=1)
        self.assertTrue(result["timed_out"])
        self.assertLess(result["duration_ms"], 10_000)
        with open(pid_file) as f:
            self.assertFalse(alive(int(f.read())), "a child of the timed-out command is still running")

    def test_cancelling_host_exec_kills_every_process(self):
        pid_file = os.path.join(self.server.temp, "child.pid")
        self.server.next_id += 1
        call_id = self.server.next_id
        self.server.process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": call_id, "method": "tools/call", "params": {
            "name": "host_exec", "arguments": {"command": f"sleep 300 & echo $! > '{pid_file}'; sleep 300",
                                               "reason": "testing cancellation"}}}) + "\n")
        self.server.process.stdin.flush()
        deadline = time.monotonic() + 10
        while not (os.path.exists(pid_file) and os.path.getsize(pid_file)) and time.monotonic() < deadline:
            time.sleep(0.05)
        started = time.monotonic()
        self.server.process.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled",
                                                    "params": {"requestId": call_id}}) + "\n")
        self.server.process.stdin.flush()
        # The cancelled call gets no answer, so the next one read is this call's, which runs after it has stopped.
        self.server.call("sandbox_list")
        self.assertLess(time.monotonic() - started, 5)
        with open(pid_file) as f:
            self.assertFalse(alive(int(f.read())), "a child of the cancelled command is still running")
        end = [entry for entry in self.server.audit_entries() if entry["event"] == "end"][-1]
        self.assertTrue(end["cancelled"])
        self.assertFalse(end["timed_out"])

    def test_stopping_the_server_kills_a_running_host_exec(self):
        pid_file = os.path.join(self.server.temp, "child.pid")
        self.server.next_id += 1
        self.server.process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.server.next_id, "method": "tools/call", "params": {
            "name": "host_exec", "arguments": {"command": f"sleep 300 & echo $! > '{pid_file}'; sleep 300",
                                               "reason": "testing shutdown"}}}) + "\n")
        self.server.process.stdin.flush()
        deadline = time.monotonic() + 10
        while not (os.path.exists(pid_file) and os.path.getsize(pid_file)) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.server.process.send_signal(signal.SIGTERM)
        self.server.process.wait(timeout=10)
        with open(pid_file) as f:
            self.assertFalse(alive(int(f.read())), "a child of the command outlived the server")
        end = [entry for entry in self.server.audit_entries() if entry["event"] == "end"][-1]
        self.assertTrue(end["cancelled"])

    def test_host_exec_cwd_and_quoting(self):
        folder = os.path.join(self.server.temp, "dir with 'quote\" and space")
        os.makedirs(folder)
        result = self.server.ok("host_exec", command='pwd -P; printf "%s\\n" "a  b"', cwd=folder, reason="testing the working folder")
        self.assertEqual(result["stdout"].split("\n")[:2], [os.path.realpath(folder), "a  b"])

    def test_background_processes_do_not_outlive_the_command(self):
        result = self.server.ok("host_exec", command="sleep 300 & echo $!", reason="testing leftover processes")
        self.assertEqual(result["exit_code"], 0)
        self.assertFalse(alive(int(result["stdout"].strip())))

    def test_output_is_capped(self):
        result = self.server.ok("host_exec", command="head -c 300000 /dev/zero | tr '\\0' a", reason="testing the output limit")
        self.assertTrue(result["output_truncated"])
        self.assertEqual(len(result["stdout"]), 100_000)

    def test_nothing_runs_when_the_audit_log_cannot_be_written(self):
        marker = os.path.join(self.server.temp, "ran")
        server = Server(MAC_EXEC_ALLOW_HOST="1", MAC_EXEC_AUDIT_LOG="/dev/null/audit.log")
        try:
            is_error, text = server.call("host_exec", command=f"touch '{marker}'", reason="testing audit failures")
            self.assertTrue(is_error)
            self.assertIn("audit log", text)
            self.assertFalse(os.path.exists(marker))
        finally:
            server.close()

    def test_audit_log_fifo_is_refused_without_blocking(self):
        folder = make_temp("mac-exec-log-")
        try:
            log = os.path.join(folder, "audit.log")
            os.mkfifo(log)
            marker = os.path.join(folder, "ran")
            server = Server(MAC_EXEC_ALLOW_HOST="1", MAC_EXEC_AUDIT_LOG=log)
            try:
                is_error, text = server.call("host_exec", command=f"touch '{marker}'", reason="testing audit FIFOs")
                self.assertTrue(is_error)
                self.assertIn("audit log", text)
                self.assertFalse(os.path.exists(marker))
            finally:
                server.close()
        finally:
            shutil.rmtree(folder)

    def test_audit_log_is_made_private(self):
        folder = make_temp("mac-exec-log-")
        try:
            log = os.path.join(folder, "audit.log")
            with open(log, "w", encoding="utf-8"):
                pass
            os.chmod(log, 0o644)
            server = Server(MAC_EXEC_ALLOW_HOST="1", MAC_EXEC_AUDIT_LOG=log)
            try:
                server.ok("host_exec", command="true", reason="testing audit modes")
                self.assertEqual(os.stat(log).st_mode & 0o777, 0o600)
            finally:
                server.close()
        finally:
            shutil.rmtree(folder)

    def test_audit_log_links_are_not_followed(self):
        folder = make_temp("mac-exec-log-")
        try:
            target = os.path.join(folder, "other.txt")
            with open(target, "w", encoding="utf-8") as f:
                f.write("keep")
            log = os.path.join(folder, "audit.log")
            os.symlink(target, log)
            marker = os.path.join(folder, "ran")
            server = Server(MAC_EXEC_ALLOW_HOST="1", MAC_EXEC_AUDIT_LOG=log)
            try:
                is_error, text = server.call("host_exec", command=f"touch '{marker}'", reason="testing audit links")
                self.assertTrue(is_error)
                self.assertIn("audit log", text)
                self.assertFalse(os.path.exists(marker))
                with open(target, encoding="utf-8") as f:
                    self.assertEqual(f.read(), "keep")
            finally:
                server.close()
        finally:
            shutil.rmtree(folder)


def SandboxServer(**env):
    return Server(MAC_EXEC_RUNTIME=RUNTIME[0], **env)


@unittest.skipUnless(RUNTIME, "no container runtime has the mac-exec-sandbox image")
class SandboxTests(unittest.TestCase):
    def setUp(self):
        self.server = SandboxServer()

    def tearDown(self):
        self.server.close()

    def test_runs_as_unprivileged_user_with_read_only_system(self):
        result = self.server.ok("sandbox_exec", command=(
            "id -u; "
            "touch /etc/probe 2>/dev/null && echo etc-writable || echo etc-readonly; "
            "touch /tmp/probe && echo tmp-writable; "
            "grep CapEff /proc/self/status | awk '{print $2}'"))
        self.assertEqual(result["exit_code"], 0, result["stderr"])
        self.assertEqual(result["stdout"].split(), ["1000", "etc-readonly", "tmp-writable", "0000000000000000"])

    def test_workspace_is_shared_and_cwd_applies(self):
        self.server.ok("sandbox_write_file", path="sub/in.txt", content="from host")
        result = self.server.ok("sandbox_exec", command="pwd; cat in.txt; echo from-sandbox > out.txt", cwd="sub")
        self.assertEqual(result["stdout"].split("\n")[:2], ["/workspace/sub", "from host"])
        self.assertEqual(self.server.ok("sandbox_read_file", path="sub/out.txt")["content"], "from-sandbox\n")

    def test_home_folder_is_not_visible(self):
        home = os.path.expanduser("~")
        result = self.server.ok("sandbox_exec", command=f"ls {home} 2>&1; ls /Users 2>&1; echo done")
        self.assertIn("No such file or directory", result["stdout"])
        self.assertTrue(result["stdout"].strip().endswith("done"))

    def test_timeout_stops_the_container(self):
        before = set(sandbox_containers())
        result = self.server.ok("sandbox_exec", command="sleep 60", timeout_seconds=2)
        self.assertTrue(result["timed_out"])
        self.assertEqual(set(sandbox_containers()) - before, set())

    def start_container(self, name, *labels):
        subprocess.run([RUNTIME[1], "run", "-d", "--rm", "--name", name, *labels, IMAGE, "sleep", "300"],
                       capture_output=True, check=True, timeout=60)
        self.addCleanup(subprocess.run, [RUNTIME[1], "rm", "-f", name], capture_output=True)

    def test_containers_left_by_an_ended_server_are_removed(self):
        # Named as if started by a server with process ID 1 at time 1; launchd started at another time.
        name = "mac-exec-o1.1-leftover-test"
        self.start_container(name, "--label", "mac-exec=1")
        self.server.ok("sandbox_exec", command="true")
        self.assertNotIn(name, sandbox_containers())
        removed = [entry["containers"] for entry in self.server.audit_entries() if entry.get("event") == "remove_leftovers"]
        self.assertIn(name, sum(removed, []))

    def test_other_containers_are_left_alone(self):
        # One belongs to a server that is still running, this test process; the other is not a sandbox container.
        started = subprocess.run(["ps", "-o", "lstart=", "-p", str(os.getpid())], capture_output=True, text=True,
                                 check=True, env={**os.environ, "LC_ALL": "C"}).stdout.strip()
        start = int(time.mktime(time.strptime(started, "%a %b %d %H:%M:%S %Y")))
        live, unlabeled = f"mac-exec-o{os.getpid()}.{start}-live-test", "mac-exec-o1.1-unlabeled-test"
        self.start_container(live, "--label", "mac-exec=1")
        self.start_container(unlabeled)
        self.server.ok("sandbox_exec", command="true")
        for name in (live, unlabeled):
            inspected = subprocess.run([RUNTIME[1], "inspect", name], capture_output=True, text=True)
            self.assertIn(name, inspected.stdout, "the cleanup removed a container it does not own")

    def test_container_of_a_killed_server_is_removed_by_the_next_one(self):
        killed = SandboxServer()
        killed.process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 99, "method": "tools/call", "params": {
            "name": "sandbox_exec", "arguments": {"command": "sleep 300"}}}) + "\n")
        killed.process.stdin.flush()
        prefix = f"mac-exec-o{killed.process.pid}."
        deadline = time.monotonic() + 30
        while not any(name.startswith(prefix) for name in sandbox_containers()):
            self.assertLess(time.monotonic(), deadline, "the container did not start")
            time.sleep(0.2)
        killed.process.kill()
        killed.close()
        self.server.ok("sandbox_exec", command="true")
        self.assertEqual([name for name in sandbox_containers() if name.startswith(prefix)], [])

    def test_read_only_folders_are_mounted_read_only(self):
        shared = make_temp("mac-exec-ro-")
        try:
            with open(os.path.join(shared, "data.txt"), "w", encoding="utf-8") as f:
                f.write("shared")
            server = SandboxServer(MAC_EXEC_READONLY_DIRS=shared)
            try:
                name = os.path.basename(shared)
                result = server.ok("sandbox_exec", command=(
                    f"cat /mnt/readonly/{name}/data.txt; echo; "
                    f"touch /mnt/readonly/{name}/new 2>/dev/null && echo writable || echo read-only"))
                self.assertEqual(result["stdout"].split(), ["shared", "read-only"])
                self.assertFalse(os.path.exists(os.path.join(shared, "new")))
            finally:
                server.close()
        finally:
            shutil.rmtree(shared)

    def test_read_only_folder_is_checked_again_before_each_run(self):
        folder = make_temp("mac-exec-ro-")
        try:
            os.mkdir(os.path.join(folder, "real"))
            link = os.path.join(folder, "shared")
            os.symlink(os.path.join(folder, "real"), link)
            server = SandboxServer(MAC_EXEC_READONLY_DIRS=link)
            try:
                self.assertEqual(server.ok("sandbox_exec", command="echo first")["exit_code"], 0)
                inside = os.path.join(server.workspace, "inside")
                os.mkdir(inside)
                os.remove(link)
                os.symlink(inside, link)
                is_error, text = server.call("sandbox_exec", command="ls /mnt/readonly/shared")
                self.assertTrue(is_error)
                self.assertIn("can no longer be shared", text)
            finally:
                server.close()
        finally:
            shutil.rmtree(folder)

    def test_commands_are_audited(self):
        self.server.ok("sandbox_exec", command="echo audited")
        entries = self.server.audit_entries()
        self.assertEqual([(e["tool"], e["event"]) for e in entries], [("sandbox_exec", "start"), ("sandbox_exec", "end")])
        self.assertEqual(entries[0]["command"], "echo audited")
        self.assertEqual(entries[1]["exit_code"], 0)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        SERVER = sys.argv[1]
    unittest.main(argv=[sys.argv[0]], verbosity=2)
