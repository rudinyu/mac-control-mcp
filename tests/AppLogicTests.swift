// Unit tests for MacControl.app's logic that does not need a window: client configuration, runtime
// selection, and the setup window's states. Built with the files in app_logic_sources (scripts/sources.sh)
// by scripts/ci.sh.

import Foundation

private var failures = 0

private func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition {
        print("ok   \(name)")
    } else {
        failures += 1
        print("FAIL \(name) \(detail())")
    }
}

private func json(_ data: Data) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

@main
private enum AppLogicTests {
    static func main() async {
        let control = ServerSpec(name: "mac-control", command: "/Users/me/Library/Application Support/MacControl/MacControlHelper.app/Contents/MacOS/mac-control-mcp", environment: [:])
        let exec = ServerSpec(name: "mac-exec", command: "/Applications/MacControl.app/Contents/Helpers/mac-exec-mcp",
                              environment: ["MAC_EXEC_WORKSPACE": "/Users/me/Agent Workspace", "MAC_EXEC_ALLOW_HOST": "1"])

        // Claude Desktop merge
        let existing = Data(#"{"globalShortcut":"Cmd+Space","mcpServers":{"other":{"command":"/bin/other","args":["-x"]},"mac-control":{"command":"/old/path"}}}"#.utf8)
        let merged = try! ClientConfig.mergeClaudeDesktop(existing, servers: [control, exec])
        let root = json(merged)
        let servers = root["mcpServers"] as? [String: Any] ?? [:]
        check("merge keeps other settings", root["globalShortcut"] as? String == "Cmd+Space")
        check("merge keeps other servers", (servers["other"] as? [String: Any])?["command"] as? String == "/bin/other")
        check("merge replaces an old entry", (servers["mac-control"] as? [String: Any])?["command"] as? String == control.command)
        check("merge writes the environment", ((servers["mac-exec"] as? [String: Any])?["env"] as? [String: String]) == exec.environment)
        check("merge leaves no env for a server without one", (servers["mac-control"] as? [String: Any])?["env"] == nil)
        check("merging again changes nothing", (try? ClientConfig.mergeClaudeDesktop(merged, servers: [control, exec])) == merged)
        check("a merged file matches", ClientConfig.claudeDesktopMatches(merged, servers: [control, exec]))
        check("an old file does not match", !ClientConfig.claudeDesktopMatches(existing, servers: [control, exec]))
        check("a missing file does not match", !ClientConfig.claudeDesktopMatches(nil, servers: [control]))
        let without = try! ClientConfig.mergeClaudeDesktop(merged, servers: [control], dropping: ["mac-exec"])
        let kept = json(without)["mcpServers"] as? [String: Any] ?? [:]
        check("turning mac-exec off removes its entry", kept["mac-exec"] == nil && kept["mac-control"] != nil && kept["other"] != nil)
        check("a leftover mac-exec entry does not match", !ClientConfig.claudeDesktopMatches(merged, servers: [control], dropping: ["mac-exec"])
              && ClientConfig.claudeDesktopMatches(without, servers: [control], dropping: ["mac-exec"]))
        let ownBuild = Data(#"{"mcpServers":{"mac-exec":{"command":"/Users/me/src/run-exec-server.sh"}}}"#.utf8)
        let ownKept = json(try! ClientConfig.mergeClaudeDesktop(ownBuild, servers: [control], dropping: ["mac-exec"]))["mcpServers"] as? [String: Any]
        check("a source build named mac-exec is kept", ownKept?["mac-exec"] != nil)
        check("removal commands name the server as the client does", ClientConfig.removeCommand("mac-exec", codex: true) == ["mcp", "remove", "mac_exec"]
              && ClientConfig.removeCommand("mac-exec", codex: false) == ["mcp", "remove", "--scope", "user", "mac-exec"])
        check("merge creates a file from nothing", (json((try? ClientConfig.mergeClaudeDesktop(nil, servers: [control])) ?? Data())["mcpServers"] as? [String: Any])?["mac-control"] != nil)
        check("malformed JSON is refused", (try? ClientConfig.mergeClaudeDesktop(Data("{not json".utf8), servers: [control])) == nil)
        check("a non-object mcpServers is refused", (try? ClientConfig.mergeClaudeDesktop(Data(#"{"mcpServers":[1]}"#.utf8), servers: [control])) == nil)

        let removed = json(try! ClientConfig.removeFromClaudeDesktop(merged))
        check("removal keeps only other servers", Set((removed["mcpServers"] as? [String: Any] ?? [:]).keys) == ["other"])
        check("removal keeps other settings", removed["globalShortcut"] as? String == "Cmd+Space")
        check("removal refuses malformed JSON", (try? ClientConfig.removeFromClaudeDesktop(Data("{".utf8))) == nil)
        check("servers detected after merge", ClientConfig.claudeDesktopHasServers(merged))
        check("servers not detected after removal", !ClientConfig.claudeDesktopHasServers(try! ClientConfig.removeFromClaudeDesktop(merged)))
        check("servers not detected in a missing file", !ClientConfig.claudeDesktopHasServers(nil))

        // Claude Desktop's file keeps its layout
        let laidOut = """
        {
            "zeta": 1,
            "mcpServers": {
                "other": {"command": "/bin/other"},
                "mac-control": {"command": "/Users/me/Library/Application Support/MacControl/MacControlHelper.app/Contents/MacOS/mac-control-mcp"}
            },
            "alpha": [1, 2]
        }

        """
        let edited = String(data: try! ClientConfig.mergeClaudeDesktop(Data(laidOut.utf8), servers: [control, exec]), encoding: .utf8)!
        check("merge keeps the other lines as they were", edited.hasPrefix("{\n    \"zeta\": 1,\n    \"mcpServers\": {\n        \"other\": {\"command\": \"/bin/other\"},")
              && edited.hasSuffix("    },\n    \"alpha\": [1, 2]\n}\n"), edited)
        check("merge adds the new server at the members' indent, indenting by the file's step",
              edited.contains("\n        \"mac-exec\": {\n            \"args\": [],\n            \"command\": "), edited)
        check("the edited file has the expected content", ClientConfig.claudeDesktopMatches(Data(edited.utf8), servers: [control, exec]))
        let unedited = String(data: try! ClientConfig.removeFromClaudeDesktop(Data(edited.utf8)), encoding: .utf8)!
        check("removal leaves the rest of the file as it was",
              unedited == "{\n    \"zeta\": 1,\n    \"mcpServers\": {\n        \"other\": {\"command\": \"/bin/other\"}\n    },\n    \"alpha\": [1, 2]\n}\n", unedited)
        for (name, start) in [("no mcpServers", #"{"a": 1}"#), ("an empty mcpServers", #"{"mcpServers": {}}"#), ("an empty file object", "{}")] {
            let result = try! ClientConfig.mergeClaudeDesktop(Data(start.utf8), servers: [control])
            check("merge into \(name) works", ClientConfig.claudeDesktopMatches(result, servers: [control]), String(data: result, encoding: .utf8)!)
            let back = try! ClientConfig.removeFromClaudeDesktop(result)
            check("removal after merging into \(name) leaves no server", !ClientConfig.claudeDesktopHasServers(back), String(data: back, encoding: .utf8)!)
        }
        let first = #"{"mcpServers": {"mac-control": {"command": "\#(control.command)"}, "other": {"command": "x"}}}"#
        check("removing the first server keeps the second", String(data: try! ClientConfig.removeFromClaudeDesktop(Data(first.utf8)), encoding: .utf8)! == #"{"mcpServers": {"other": {"command": "x"}}}"#)

        // A development entry with the same name is not this app's
        let development = Data(#"{"mcpServers": {"mac-control": {"command": "/bin/sh", "args": ["/src/mac-control-mcp/scripts/run-server.sh"]}}}"#.utf8)
        check("a development entry is not counted as connected", !ClientConfig.claudeDesktopHasServers(development))
        check("a development entry is not removed", (try? ClientConfig.removeFromClaudeDesktop(development)) == development)
        check("an app helper is this app's", ClientConfig.isAppCommand(exec.command))
        check("a source build is not", !ClientConfig.isAppCommand("/src/mac-control-mcp/.build/mac-control-mcp"))

        // More layouts: these keep their text, or fall back to a full rewrite with the same content
        let middle = #"{"mcpServers": {"a": 1, "mac-control": {"command": "\#(control.command)"}, "b": 2}}"#
        check("removing the middle of three keeps the others", String(data: try! ClientConfig.removeFromClaudeDesktop(Data(middle.utf8)), encoding: .utf8)! == #"{"mcpServers": {"a": 1, "b": 2}}"#)
        let tabbed = "{\n\t\"mcpServers\": {\n\t\t\"other\": 1\n\t}\n}\n"
        let tabbedMerged = String(data: try! ClientConfig.mergeClaudeDesktop(Data(tabbed.utf8), servers: [control]), encoding: .utf8)!
        check("a tab-indented file gets tab-indented members", tabbedMerged.hasPrefix("{\n\t\"mcpServers\": {\n\t\t\"other\": 1,\n\t\t\"mac-control\": {\n\t\t\t\"args\": []"), tabbedMerged)
        let replacedEntry = String(data: try! ClientConfig.mergeClaudeDesktop(Data(#"{"mcpServers": {"mac-control": {"command": "/old"}, "z": 1}}"#.utf8), servers: [control]), encoding: .utf8)!
        check("an old entry is replaced where it was", replacedEntry.hasPrefix(#"{"mcpServers": {"mac-control": {"#) && replacedEntry.hasSuffix(#"}, "z": 1}}"#), replacedEntry)
        for (name, text) in [("CRLF line endings", "{\r\n  \"mcpServers\": {\r\n    \"other\": 1\r\n  }\r\n}\r\n"),
                             ("a byte order mark", "\u{FEFF}{\"mcpServers\": {\"other\": 1}}"),
                             ("escaped and non-ASCII keys", #"{"caf\u00e9": "\"x\"", "名稱": 1, "mcpServers": {"other": 1}}"#)] {
            guard let result = try? ClientConfig.mergeClaudeDesktop(Data(text.utf8), servers: [control]) else {
                check("a file with \(name) can be merged", false); continue
            }
            let content = String(data: result, encoding: .utf8)!
            check("a file with \(name) gets the expected content", ClientConfig.claudeDesktopMatches(result, servers: [control]), content)
            check("a file with \(name) keeps its other server", (json(result)["mcpServers"] as? [String: Any])?["other"] != nil, content)
            check("a file with \(name) does not get mixed line endings", !content.contains("\r") || !content.replacingOccurrences(of: "\r\n", with: "").contains("\n"), content)
        }

        // `mcp get` output
        let claudeGet = """
        mac-control:
          Scope: User config (available in all your projects)
          Status: ✔ Connected
          Type: stdio
          Command: /Users/me/Library/Application Support/MacControl/MacControlHelper.app/Contents/MacOS/mac-control-mcp
          Args:

        To remove this server, run: claude mcp remove "mac-control" -s user
        """
        check("claude's output with a path containing a space is this app's", ClientConfig.describesAppCommand(claudeGet))
        let codexGet = """
        mac_exec
          enabled: true
          transport: stdio
          command: /Applications/MacControl.app/Contents/Helpers/mac-exec-mcp
          args: -
          env: MAC_EXEC_WORKSPACE=*****
        """
        check("codex's output is this app's", ClientConfig.describesAppCommand(codexGet))
        let developmentGet = """
        mac_control
          command: /bin/sh
          args: /Users/me/Apps/MacControl.app/Contents/Helpers/mac-control-mcp
        """
        check("a command that only names the helper in its arguments is not this app's", !ClientConfig.describesAppCommand(developmentGet))
        check("output without a command line falls back to its words", ClientConfig.describesAppCommand("mac-exec \"\(exec.command)\""))

        // Claude Code's saved entry
        func saved(_ text: String) -> ClientConfig.SavedEntry { ClientConfig.claudeCodeEntry(Data(text.utf8), name: "mac-exec") }
        check("no entry, nothing to restore", saved(#"{"mcpServers": {}}"#) == .absent && ClientConfig.claudeCodeEntry(nil, name: "mac-exec") == .absent)
        check("an entry with this app's settings can be restored",
              saved(#"{"mcpServers": {"mac-exec": {"type": "stdio", "command": "/x/mac-exec-mcp", "env": {"MAC_EXEC_WORKSPACE": "/w"}}}}"#)
                == .restorable(#"{"command":"/x/mac-exec-mcp","env":{"MAC_EXEC_WORKSPACE":"/w"},"type":"stdio"}"#))
        check("an entry with other variables is not restored on a command line",
              saved(#"{"mcpServers": {"mac-exec": {"command": "/x", "env": {"API_TOKEN": "secret"}}}}"#) == .notRestorable)
        check("an entry with arguments is not restored on a command line",
              saved(#"{"mcpServers": {"mac-exec": {"command": "/x", "args": ["--token", "secret"]}}}"#) == .notRestorable)
        check("an entry with a URL is not restored on a command line",
              saved(#"{"mcpServers": {"mac-exec": {"type": "http", "url": "https://x/?key=secret"}}}"#) == .notRestorable)
        check("an entry whose env is not an object is not restored", saved(#"{"mcpServers": {"mac-exec": {"command": "/x", "env": "A=1"}}}"#) == .notRestorable)
        check("an entry with headers is not restored on a command line",
              saved(#"{"mcpServers": {"mac-exec": {"type": "http", "url": "https://x", "headers": {"Authorization": "Bearer x"}}}}"#) == .notRestorable)

        // CLI commands
        let claude = ClientConfig.claudeCodeCommands(exec)
        check("claude: remove first", claude[0] == ["mcp", "remove", "--scope", "user", "mac-exec"])
        check("claude: add for every project, environment sorted, command last",
              claude[1] == ["mcp", "add", "--scope", "user", "--transport", "stdio", "mac-exec",
                            "-e", "MAC_EXEC_ALLOW_HOST=1", "-e", "MAC_EXEC_WORKSPACE=/Users/me/Agent Workspace",
                            "--", exec.command], "\(claude[1])")
        let codex = ClientConfig.codexCommands(exec)
        check("codex: underscore name", codex[0] == ["mcp", "remove", "mac_exec"])
        check("codex: add", codex[1] == ["mcp", "add", "mac_exec", "--env", "MAC_EXEC_ALLOW_HOST=1",
                                         "--env", "MAC_EXEC_WORKSPACE=/Users/me/Agent Workspace", "--", exec.command], "\(codex[1])")
        check("display quotes spaces", ClientConfig.displayCommand("claude", ["-e", "A=b c"]) == "claude -e 'A=b c'")
        check("display quotes single quotes", ClientConfig.displayCommand("x", ["it's"]) == #"x 'it'\''s'"#)

        // Codex TOML option
        let toml = """
        model = "o3"

        [mcp_servers.mac_exec]
        command = "/x"

        [mcp_servers.mac_exec.env]
        tool_timeout_sec_note = "unrelated"

        [mcp_servers.other]
        tool_timeout_sec = 5
        """
        let added = ClientConfig.setCodexServerOption(toml, server: "mac_exec", key: "tool_timeout_sec", value: "620")
        check("toml: inserted under the server's own table",
              added.contains("[mcp_servers.mac_exec]\ntool_timeout_sec = 620\ncommand = \"/x\""), added)
        check("toml: other tables untouched", added.contains("[mcp_servers.other]\ntool_timeout_sec = 5")
              && added.contains("tool_timeout_sec_note = \"unrelated\""))
        let replaced = ClientConfig.setCodexServerOption(added.replacingOccurrences(of: "= 620", with: "= 30"),
                                                         server: "mac_exec", key: "tool_timeout_sec", value: "620")
        check("toml: an existing value is replaced, not duplicated",
              replaced.components(separatedBy: "tool_timeout_sec = 620").count == 2 && !replaced.contains("= 30"))
        check("toml: unchanged when the server is missing",
              ClientConfig.setCodexServerOption("a = 1", server: "mac_exec", key: "k", value: "1") == "a = 1")

        // Runtime selection
        check("Apple silicon on macOS 26 uses Apple container",
              RuntimeSelection.choose(cpu: .appleSilicon, macOSMajor: 26, workingDocker: "/usr/local/bin/docker") == .appleContainer)
        check("Apple silicon on macOS 15 reuses Docker",
              RuntimeSelection.choose(cpu: .appleSilicon, macOSMajor: 15, workingDocker: "/d") == .existingDocker("/d"))
        check("Intel reuses a working Docker", RuntimeSelection.choose(cpu: .intel, macOSMajor: 26, workingDocker: "/d") == .existingDocker("/d"))
        for choice in [RuntimeChoice.appleContainer, .managedColima, .existingDocker("/usr/local/bin/docker")] {
            check("a remembered \(choice.stored) reads back", RuntimeChoice(stored: choice.stored) == choice)
        }
        for stored in ["", "existingDocker:", "docker", "AppleContainer"] {
            check("\"\(stored)\" is not a remembered runtime", RuntimeChoice(stored: stored) == nil)
        }
        check("a remembered Docker that is gone is not kept", !RuntimeChoice.existingDocker("/nonexistent/docker").programExists)
        check("a remembered Docker that exists is kept", RuntimeChoice.existingDocker("/bin/sh").programExists)
        check("Intel without Docker installs Colima", RuntimeSelection.choose(cpu: .intel, macOSMajor: 26, workingDocker: nil) == .managedColima)

        // Version comparison for the update check
        check("newer patch", AppVersion.isNewer("v0.3.4", than: "0.3.3"))
        check("same version is not newer", !AppVersion.isNewer("v0.3.3", than: "0.3.3"))
        check("older is not newer", !AppVersion.isNewer("v0.3.2", than: "0.3.3"))
        check("numeric, not text, order", AppVersion.isNewer("0.3.10", than: "0.3.9"))
        check("missing parts count as zero", !AppVersion.isNewer("0.4", than: "0.4.0") && AppVersion.isNewer("0.4.1", than: "0.4"))
        check("suffix ignored", !AppVersion.isNewer("v0.3.3-beta", than: "0.3.3"))

        // Permission section names and Settings routes use the full OS version.
        func macOS(_ major: Int, _ minor: Int = 0, _ patch: Int = 0) -> OperatingSystemVersion {
            OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
        }
        check("macOS Sequoia 15.8.3 uses Accessibility",
              PrivacyPane.accessibilitySection(macOSVersion: macOS(15, 8, 3)) == .accessibility)
        check("macOS 26.0 baseline uses Accessibility",
              PrivacyPane.accessibilitySection(macOSVersion: macOS(26, 0)) == .accessibility)
        check("macOS Tahoe 26.7.3 uses Accessibility",
              PrivacyPane.accessibilitySection(macOSVersion: macOS(26, 7, 3)) == .accessibility)
        check("macOS 27.0 uses Device Control and Data Access",
              PrivacyPane.accessibilitySection(macOSVersion: macOS(27, 0)) == .deviceControlAndDataAccess)
        check("macOS 27.2.1 still uses Device Control and Data Access",
              PrivacyPane.accessibilitySection(macOSVersion: macOS(27, 2, 1)) == .deviceControlAndDataAccess)
        check("macOS 27.3 uses System and App Protection Override",
              PrivacyPane.accessibilitySection(macOSVersion: macOS(27, 3)) == .systemAndAppProtectionOverride)
        check("later macOS versions keep the System and App Protection Override guidance",
              PrivacyPane.accessibilitySection(macOSVersion: macOS(28)) == .systemAndAppProtectionOverride)
        check("permission request opens Accessibility first when neither grant is present",
              PrivacyPane.nextUnapprovedPermission(accessibilityGranted: false, screenRecordingGranted: false) == .accessibility)
        check("permission request opens Screen Recording after Accessibility is granted",
              PrivacyPane.nextUnapprovedPermission(accessibilityGranted: true, screenRecordingGranted: false) == .screenRecording)
        check("permission request opens no section after both grants are present",
              PrivacyPane.nextUnapprovedPermission(accessibilityGranted: true, screenRecordingGranted: true) == nil)
        for (release, version) in [("macOS Sequoia 15.8.3", macOS(15, 8, 3)),
                                   ("macOS 26.0 baseline", macOS(26, 0)),
                                   ("macOS Tahoe 26.7.3", macOS(26, 7, 3)),
                                   ("macOS 27.2.1", macOS(27, 2, 1))] {
            check("\(release) selects the Accessibility Settings anchor",
                  PrivacyPane.settingsURL(for: .accessibility, macOSVersion: version)?.absoluteString
                    == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            check("\(release) selects the Screen Recording Settings anchor",
                  PrivacyPane.settingsURL(for: .screenRecording, macOSVersion: version)?.absoluteString
                    == "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        }
        check("macOS 27.3 sends Accessibility guidance to the Privacy and Security root",
              PrivacyPane.settingsURL(for: .accessibility, macOSVersion: macOS(27, 3))?.absoluteString
                == "x-apple.systempreferences:com.apple.preference.security")
        check("macOS 27.3 sends Screen Recording guidance to the Privacy and Security root",
              PrivacyPane.settingsURL(for: .screenRecording, macOSVersion: macOS(27, 3))?.absoluteString
                == "x-apple.systempreferences:com.apple.preference.security")

        // Servers left running from before an update
        check("Claude Desktop through disclaimer", OldServers.clientName(ancestors: [
            "/Applications/Claude.app/Contents/Helpers/disclaimer", "/Applications/Claude.app/Contents/MacOS/Claude"]) == "Claude Desktop")
        check("Codex app", OldServers.clientName(ancestors: [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"]) == "Codex app")
        check("Claude Code from Homebrew", OldServers.clientName(ancestors: [
            "/usr/local/Caskroom/claude-code/2.1.308/claude", "/bin/zsh", "/Applications/iTerm.app/Contents/MacOS/iTerm2"]) == "Claude Code")
        check("Claude Code from the native installer", OldServers.clientName(ancestors: [
            "/Users/me/.local/share/claude/versions/2.1.308", "/bin/zsh"]) == "Claude Code")
        check("Codex CLI", OldServers.clientName(ancestors: ["/opt/homebrew/bin/codex", "/bin/zsh"]) == "Codex")
        check("ChatGPT without Codex", OldServers.clientName(ancestors: ["/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"]) == "ChatGPT")
        check("unknown client", OldServers.clientName(ancestors: ["/bin/zsh", "/usr/bin/login"]) == nil)

        // Manifest and checksums
        for download in [Manifest.colima(.intel), Manifest.colima(.appleSilicon), Manifest.lima(.intel), Manifest.lima(.appleSilicon),
                         Manifest.dockerCLI(.intel), Manifest.dockerCLI(.appleSilicon), Manifest.appleContainer] {
            check("manifest: \(download.url.lastPathComponent) uses HTTPS and a full SHA-256",
                  download.url.scheme == "https" && download.sha256.count == 64 && download.sha256.allSatisfy(\.isHexDigit))
        }
        check("manifest: architectures pick different files",
              Manifest.lima(.intel).url != Manifest.lima(.appleSilicon).url && Manifest.dockerCLI(.intel).sha256 != Manifest.dockerCLI(.appleSilicon).sha256)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("maccontrol-checksum-\(UUID().uuidString)")
        try! Data("abc".utf8).write(to: file)
        check("sha256 of a known value", (try? Checksum.sha256(of: file)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        check("a wrong checksum does not match", !Checksum.matches(file, String(repeating: "0", count: 64)))
        try? FileManager.default.removeItem(at: file)

        // Choosing the runtime
        var dockerChecks = 0
        func choose(override: String? = nil, remembered: RuntimeChoice? = nil, olderColima: Bool = false,
                    cpu: CPU = .intel, macOS: Int = 26, docker: String? = nil) async -> RuntimeChoice {
            await RuntimeSelection.choose(override: override, remembered: remembered, hasOlderColima: olderColima,
                                          cpu: cpu, macOSMajor: macOS) { dockerChecks += 1; return docker }
        }
        check("an override wins over a remembered runtime", await choose(override: "managedColima", remembered: .appleContainer) == .managedColima)
        check("an override of Apple container", await choose(override: "appleContainer", docker: "/d") == .appleContainer)
        check("an unknown override is ignored", await choose(override: "podman", docker: "/d") == .existingDocker("/d"))
        check("a remembered runtime is kept on a Mac that would choose another",
              await choose(remembered: .existingDocker("/d"), cpu: .appleSilicon, macOS: 26) == .existingDocker("/d"))
        check("an older version's Colima is kept", await choose(olderColima: true, cpu: .appleSilicon, macOS: 26, docker: "/d") == .managedColima)
        dockerChecks = 0
        check("Apple silicon on macOS 26 uses Apple container", await choose(cpu: .appleSilicon, macOS: 26, docker: "/d") == .appleContainer)
        _ = await choose(override: "managedColima")
        _ = await choose(remembered: .managedColima)
        check("Docker is not started to check it when something else decides", dockerChecks == 0, "\(dockerChecks)")
        check("otherwise a working Docker is reused", await choose(cpu: .intel, docker: "/d") == .existingDocker("/d") && dockerChecks == 1)
        check("and without one MacControl installs Colima", await choose(cpu: .appleSilicon, macOS: 15) == .managedColima)
        check("the override is read from its stored value", RuntimeSelection.override("appleContainer") == .appleContainer
              && RuntimeSelection.override(nil) == nil && RuntimeSelection.override("existingDocker:/d") == nil)

        // Removing MacControl
        check("removal deletes the image from the user's Docker", RuntimeSelection.removalDeletesImage(.existingDocker("/d"), appleContainerInstalled: false))
        check("removal deletes the VM, not the image, for the app's Colima", !RuntimeSelection.removalDeletesImage(.managedColima, appleContainerInstalled: true))
        check("removal deletes the image from an installed Apple container", RuntimeSelection.removalDeletesImage(.appleContainer, appleContainerInstalled: true))
        check("an Apple container that is not installed has no image", !RuntimeSelection.removalDeletesImage(.appleContainer, appleContainerInstalled: false))
        check("no runtime, nothing to delete", !RuntimeSelection.removalDeletesImage(nil, appleContainerInstalled: true))

        // A client's state
        func status(ready: Bool = true, enabled: Bool = true, connected: Bool = false, entry: Bool = false) -> ClientStatus {
            ClientStatus.of(locationReady: ready, enabled: enabled, connected: connected, hasEntry: entry)
        }
        check("connected", status(connected: true, entry: true) == ClientStatus(state: .done("Connected")))
        check("an entry with older settings needs applying", status(entry: true) == ClientStatus(state: .needsAction("Connected with older settings"), stale: true))
        check("no entry yet", status() == ClientStatus(state: .needsAction("Not connected yet")))
        check("turned off but still connected is a leftover", status(enabled: false, entry: true) == ClientStatus(state: .notNeeded("Turned off, but still connected"), leftover: true))
        check("turned off", status(enabled: false) == ClientStatus(state: .notNeeded("Turned off")))
        check("outside Applications, an entry is never called outdated", !status(ready: false, entry: true).stale && status(ready: false, entry: true).state.isDone)
        check("outside Applications, a client without an entry connects later",
              status(ready: false) == ClientStatus(state: .notNeeded("Connects once MacControl runs from Applications.")))
        check("outside Applications, a turned-off client still shows as turned off", status(ready: false, enabled: false, entry: true).leftover)

        // The summary. Texts are compared in English: the test has no localization bundle, so
        // String(localized:) returns the key.
        func summary(_ steps: [StepState] = [.done("")], busy: Bool = false, checked: Bool = true, translocated: Bool = false,
                     stale: Int = 0, clients: Int = 1, permissions: Bool = false, oldServers: Bool = false, exec: Bool = true) -> Summary {
            Summary.of(steps: steps, busy: busy, hasChecked: checked, isTranslocated: translocated, staleClients: stale,
                       enabledClients: clients, helperPermissionsMissing: permissions, oldServersRunning: oldServers, enableExec: exec)
        }
        check("work in progress comes first", summary([.working(""), .failed("")], translocated: true).level == .working)
        check("before the first check", summary(checked: false).text == "Checking this Mac…")
        check("a translocated copy comes before failures", summary([.failed("")], translocated: true).text == "Quit MacControl, then open it from Applications.")
        check("a failure", summary([.failed(""), .needsAction("")], stale: 1).level == .failed)
        check("settings to apply come before steps left", summary([.needsAction("")], stale: 2).text == "Settings changed. Apply them to 2 clients.")
        check("steps left are counted", summary([.needsAction(""), .needsAction(""), .notNeeded("")]).text == "2 steps left. Click Set Up.")
        check("no client", summary(clients: 0).text == "Install or turn on Claude Desktop, Claude Code, or Codex.")
        check("missing permissions", summary(permissions: true).text == "Turn on MacControlHelper in System Settings. Click Set Up.")
        let restart = summary(oldServers: true)
        check("old servers need a restart that Set Up cannot do", restart.level == .needsAction && !restart.setUpHelps)
        check("ready with the sandbox", summary(clients: 2) == Summary(level: .ready, text: "Ready: 2 clients connected, sandbox ready."))
        check("ready without the sandbox", summary(exec: false).text == "Ready: 1 client connected.")
        check("ready with one client and the sandbox", summary().text == "Ready: 1 client connected, sandbox ready.")
        check("busy alone is work in progress", summary(busy: true).level == .working)
        check("one step left", summary([.done(""), .unknown]).text == "1 step left. Click Set Up.")
        check("settings to apply to one client", summary(stale: 1).text == "Settings changed. Apply them to 1 client.")

        if failures > 0 {
            print("\(failures) app logic test(s) failed")
            exit(1)
        }
        print("All app logic tests passed")
    }
}
