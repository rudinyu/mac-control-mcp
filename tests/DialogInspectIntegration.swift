import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

private struct FixtureFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private enum SafeSkip: Error, CustomStringConvertible {
    case reason(String)
    var description: String {
        if case .reason(let text) = self { return text }
        return "local preflight was unavailable"
    }
}

private struct DesktopSnapshot {
    let frontmostPID: pid_t
    let frontmostName: String
    let frontmostBundleID: String
    let cursor: CGPoint

    static func capture(status: [String: Any]) throws -> DesktopSnapshot {
        guard let name = status["frontmost_app"] as? String, !name.isEmpty,
              let bundleID = status["frontmost_bundle_id"] as? String, !bundleID.isEmpty,
              let cursorStatus = status["cursor_display"] as? [String: Any],
              let x = (cursorStatus["x"] as? NSNumber)?.doubleValue,
              let y = (cursorStatus["y"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite else {
            throw FixtureFailure("The first local mac_status response did not contain a known frontmost app and cursor; the GUI fixture was not started.")
        }

        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier > 1,
              app.localizedName == name,
              app.bundleIdentifier == bundleID else {
            throw FixtureFailure("The first local mac_status frontmost app name and bundle did not match NSWorkspace; the GUI fixture was not started.")
        }
        return DesktopSnapshot(frontmostPID: app.processIdentifier, frontmostName: name,
                               frontmostBundleID: bundleID, cursor: CGPoint(x: CGFloat(x), y: CGFloat(y)))
    }

    func assertUnchanged(stage: String) throws {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier == frontmostPID,
              app.localizedName == frontmostName,
              app.bundleIdentifier == frontmostBundleID else {
            throw FixtureFailure("The foreground app changed during the read-only fixture at \(stage); no restoration was attempted.")
        }
    }
}

private struct ProcessIdentity: Equatable {
    let pid: pid_t
    let startedSeconds: Int
    let startedMicroseconds: Int32
}

private enum ProcessState {
    case live(ProcessIdentity)
    case gone
    case unknown
}

private func processState(_ pid: pid_t) -> ProcessState {
    var info = proc_bsdinfo()
    let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
    if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize) == expectedSize {
        guard info.pbi_pid == UInt32(pid) else { return .unknown }
        return .live(ProcessIdentity(pid: pid, startedSeconds: Int(info.pbi_start_tvsec),
                                     startedMicroseconds: Int32(info.pbi_start_tvusec)))
    }
    if kill(pid, 0) == -1, errno == ESRCH { return .gone }
    return .unknown
}

private func waitForExit(_ process: Process, seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while process.isRunning && Date() < deadline {
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
}

private func stopOwnedProcess(_ process: Process, pid: pid_t, identity: ProcessIdentity,
                              description: String) throws {
    guard process.processIdentifier == pid else {
        throw FixtureFailure("\(description) cleanup refused because Process no longer names the launched PID.")
    }
    if !process.isRunning {
        process.waitUntilExit()
        guard case .gone = processState(pid) else {
            throw FixtureFailure("\(description) cleanup could not confirm the launched process exited.")
        }
        return
    }
    guard case .live(let current) = processState(pid), current == identity else {
        throw FixtureFailure("\(description) cleanup refused because the launched process identity changed or became unavailable.")
    }
    process.terminate()
    waitForExit(process, seconds: 3)
    if process.isRunning {
        guard case .live(let current) = processState(pid), current == identity else {
            throw FixtureFailure("\(description) cleanup refused escalation because process identity changed or became unavailable.")
        }
        _ = kill(pid, SIGKILL)
        waitForExit(process, seconds: 3)
    }
    if !process.isRunning { process.waitUntilExit() }
    guard process.processIdentifier == pid, !process.isRunning,
          case .gone = processState(pid) else {
        throw FixtureFailure("The exact \(description) process was not confirmed exited after cleanup.")
    }
}

private func stopFixtureAfterFailure(_ process: Process, pid: pid_t, identity: ProcessIdentity?,
                                    shutdown: FileHandle, output: Pipe) throws {
    var shutdownCloseError: Error?
    do { try shutdown.close() }
    catch { shutdownCloseError = error }
    waitForExit(process, seconds: 5)

    if let identity {
        try stopOwnedProcess(process, pid: pid, identity: identity, description: "fixture")
    } else {
        guard !process.isRunning else {
            let closeDetail = shutdownCloseError.map { "; shutdown pipe close failed: \($0)" } ?? ""
            throw FixtureFailure("Fixture cleanup could not confirm EOF shutdown; process identity was not verified, so no PID signal was sent\(closeDetail).")
        }
        process.waitUntilExit()
        guard pid > 1, process.processIdentifier == pid,
              case .gone = processState(pid) else {
            throw FixtureFailure("Fixture exit could not be verified without signaling an unverified process.")
        }
    }

    output.fileHandleForReading.closeFile()
    if let shutdownCloseError {
        throw FixtureFailure("The fixture exited, but closing its shutdown pipe failed: \(shutdownCloseError)")
    }
}

private func readLine(from descriptor: Int32, timeout: TimeInterval, limit: Int = 256 * 1024) throws -> Data {
    let deadline = Date().addingTimeInterval(timeout)
    var data = Data()
    while Date() < deadline {
        if let newline = data.firstIndex(of: 0x0A) { return Data(data[..<newline]) }
        var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let milliseconds = max(1, Int32(min(250, deadline.timeIntervalSinceNow * 1_000)))
        let result = poll(&state, 1, milliseconds)
        if result < 0 {
            if errno == EINTR { continue }
            throw FixtureFailure("Could not poll a fixture pipe (errno \(errno)).")
        }
        if result == 0 { continue }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count < 0 {
            if errno == EINTR { continue }
            throw FixtureFailure("Could not read a fixture pipe (errno \(errno)).")
        }
        guard count > 0 else { throw FixtureFailure("A fixture pipe closed before its response.") }
        data.append(contentsOf: buffer.prefix(count))
        guard data.count <= limit else { throw FixtureFailure("A fixture response exceeded its bounded size.") }
    }
    throw FixtureFailure("A fixture pipe did not respond before its deadline.")
}

private final class FixtureProcess {
    let process: Process
    let pid: pid_t
    let identity: ProcessIdentity
    let title: String
    let appName: String
    private let output: Pipe
    private let shutdown: FileHandle

    init(withSheet: Bool) throws {
        let token = "DIALOG_INSPECT_FIXTURE_\(UUID().uuidString)"
        let child = Process()
        let pipe = Pipe()
        let shutdownPipe = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["--fixture-child", token, withSheet ? "sheet" : "none"]
        child.standardInput = shutdownPipe
        child.standardOutput = pipe
        child.standardError = FileHandle.nullDevice
        try child.run()
        shutdownPipe.fileHandleForReading.closeFile()

        let childPID = pid_t(child.processIdentifier)
        guard childPID > 1, child.isRunning,
              case .live(let childIdentity) = processState(childPID), childIdentity.pid == childPID else {
            let startupError = FixtureFailure("The synthetic AppKit fixture did not start with a verifiable process identity.")
            do {
                try stopFixtureAfterFailure(child, pid: childPID, identity: nil,
                                            shutdown: shutdownPipe.fileHandleForWriting, output: pipe)
            } catch let cleanupError {
                throw FixtureFailure("\(startupError); fixture cleanup also failed: \(cleanupError)")
            }
            throw startupError
        }

        do {
            let readiness = try readLine(from: pipe.fileHandleForReading.fileDescriptor, timeout: 10)
            guard String(decoding: readiness, as: UTF8.self) == "\(token):\(childPID)" else {
                throw FixtureFailure("The synthetic AppKit fixture readiness identity did not match its launch token and PID.")
            }
            guard let app = NSRunningApplication(processIdentifier: childPID),
                  !app.isTerminated, let name = app.localizedName, !name.isEmpty else {
                throw FixtureFailure("The synthetic AppKit fixture did not register a readable running-app identity.")
            }
        } catch {
            let primaryError = error
            do {
                try stopFixtureAfterFailure(child, pid: childPID, identity: childIdentity,
                                            shutdown: shutdownPipe.fileHandleForWriting, output: pipe)
            }
            catch let cleanupError {
                throw FixtureFailure("\(primaryError); fixture cleanup also failed: \(cleanupError)")
            }
            throw primaryError
        }

        self.process = child
        self.pid = childPID
        self.identity = childIdentity
        self.title = token
        self.appName = NSRunningApplication(processIdentifier: childPID)?.localizedName ?? ""
        self.output = pipe
        self.shutdown = shutdownPipe.fileHandleForWriting
    }

    func stopAndVerify() throws {
        try stopOwnedProcess(process, pid: pid, identity: identity, description: "fixture")
        var shutdownCloseError: Error?
        do { try shutdown.close() }
        catch { shutdownCloseError = error }
        output.fileHandleForReading.closeFile()
        if let shutdownCloseError {
            throw FixtureFailure("The fixture exited, but closing its shutdown pipe failed: \(shutdownCloseError)")
        }
    }
}

private final class MCPClient {
    private static let responseLimit = 256 * 1024
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffered = Data()
    private var requestID = 0
    private var stopped = false
    private var identity: ProcessIdentity?

    init(server: URL) throws {
        process.executableURL = server
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let pid = pid_t(process.processIdentifier)
        do {
            guard pid > 1, process.isRunning,
                  case .live(let current) = processState(pid), current.pid == pid else {
                throw FixtureFailure("The explicit local MCP server did not start with a verifiable process identity.")
            }
            identity = current
            let initialized = try request("initialize", params: [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": ["name": "mac-control-dialog-inspect-fixture", "version": "1"]
            ])
            guard initialized["result"] is [String: Any] else {
                throw FixtureFailure("The local MCP server did not complete initialize.")
            }
            try notify("notifications/initialized")
        } catch {
            let primaryError = error
            do { try stopAndVerify() }
            catch let cleanupError {
                throw FixtureFailure("\(primaryError); MCP server cleanup also failed: \(cleanupError)")
            }
            throw primaryError
        }
    }

    func callTool(_ name: String, arguments: [String: Any]) throws -> [String: Any] {
        let response = try request("tools/call", params: ["name": name, "arguments": arguments])
        guard let result = response["result"] as? [String: Any], result["isError"] as? Bool != true,
              let content = result["structuredContent"] as? [String: Any] else {
            throw FixtureFailure("The local server returned no successful structured result for \(name).")
        }
        return content
    }

    func stopAndVerify() throws {
        guard !stopped else { return }
        var closeFailure: Error?
        do { try input.fileHandleForWriting.close() }
        catch { closeFailure = error }
        let pid = pid_t(process.processIdentifier)
        waitForExit(process, seconds: 5)
        if process.isRunning {
            guard let identity, case .live(let current) = processState(pid), current == identity else {
                throw FixtureFailure("MCP server cleanup refused because its process identity changed or became unavailable.")
            }
            try stopOwnedProcess(process, pid: pid, identity: identity, description: "MCP server")
        }
        if !process.isRunning { process.waitUntilExit() }
        output.fileHandleForReading.closeFile()
        guard !process.isRunning, case .gone = processState(pid) else {
            throw FixtureFailure("The local MCP server process was not confirmed exited during cleanup.")
        }
        stopped = true
        if let closeFailure {
            throw FixtureFailure("MCP stdin close failed although server exit was confirmed: \(closeFailure)")
        }
    }

    private func notify(_ method: String) throws {
        try write(["jsonrpc": "2.0", "method": method])
    }

    private func request(_ method: String, params: [String: Any]) throws -> [String: Any] {
        requestID += 1
        let id = requestID
        try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let line = try readResponseLine()
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              (object["id"] as? NSNumber)?.intValue == id, object["error"] == nil else {
            throw FixtureFailure("The local MCP server returned a malformed, mismatched, or failed JSON-RPC response.")
        }
        return object
    }

    private func write(_ object: [String: Any]) throws {
        let json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        var line = json
        line.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: line)
    }

    private func readResponseLine() throws -> Data {
        let descriptor = output.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let newline = buffered.firstIndex(of: 0x0A) {
                let line = Data(buffered[..<newline])
                buffered.removeSubrange(buffered.startIndex...newline)
                return line
            }
            var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = max(1, Int32(min(250, deadline.timeIntervalSinceNow * 1_000)))
            let ready = poll(&state, 1, milliseconds)
            if ready < 0 {
                if errno == EINTR { continue }
                throw FixtureFailure("Could not wait for an MCP response (errno \(errno)).")
            }
            if ready == 0 { continue }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw FixtureFailure("Could not read an MCP response (errno \(errno)).")
            }
            guard count > 0 else { throw FixtureFailure("The local MCP server exited before responding.") }
            buffered.append(contentsOf: bytes.prefix(count))
            guard buffered.count <= Self.responseLimit else { throw FixtureFailure("The MCP response exceeded its bounded read size.") }
        }
        throw FixtureFailure("The local MCP server did not respond before its deadline.")
    }
}

@main
private struct DialogInspectIntegration {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--self-test"] {
            do {
                try runPostCleanupSelfTest()
                print("PASS: post-cleanup verification runs both checks and preserves their errors.")
            } catch {
                fputs("DialogInspectIntegration self-test failed: \(error)\n", stderr)
                exit(1)
            }
            return
        }
        if args.count == 3, args[0] == "--fixture-child" {
            runFixtureChild(token: args[1], withSheet: args[2] == "sheet")
            return
        }
        do {
            guard args.count == 2, args[0] == "--mac-control-server" else {
                throw FixtureFailure("Expected --mac-control-server followed by an explicit local executable path.")
            }
            let server = URL(fileURLWithPath: args[1]).standardizedFileURL
            guard FileManager.default.isExecutableFile(atPath: server.path) else {
                throw FixtureFailure("The explicit local MCP server path is not executable.")
            }
            try runChecks(server: server)
            print("DialogInspectIntegration passed: same-process blank sheet and no-sheet summaries were read-only.")
        } catch let skip as SafeSkip {
            print("SAFE_SKIP: \(skip)")
        } catch {
            fputs("DialogInspectIntegration failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func runChecks(server: URL) throws {
        let client = try MCPClient(server: server)
        do {
            let status = try client.callTool("mac_status", arguments: [:])
            guard status["accessibility"] as? Bool == true else {
                throw SafeSkip.reason("the existing server Accessibility permission is unavailable; no prompt or permission change was requested")
            }
            guard status["screen_locked"] as? Bool == false,
                  status["display_available"] as? Bool == true,
                  status["curtain_state"] as? String == "off" else {
                throw SafeSkip.reason("the local desktop is locked, unavailable, or covered; no fixture was started")
            }
            let desktop = try DesktopSnapshot.capture(status: status)
            try assertRemoteDesktop(status, matches: desktop)

            try runCase(withSheet: false, expectedStatus: "none", desktop: desktop, client: client)
            try runCase(withSheet: true, expectedStatus: "found", desktop: desktop, client: client)
            try client.stopAndVerify()
        } catch let skip as SafeSkip {
            do { try client.stopAndVerify() }
            catch let cleanupError {
                throw FixtureFailure("\(skip); MCP server cleanup also failed: \(cleanupError)")
            }
            throw skip
        } catch let primaryError {
            do { try client.stopAndVerify() }
            catch let cleanupError {
                throw FixtureFailure("\(primaryError); MCP server cleanup also failed: \(cleanupError)")
            }
            throw primaryError
        }
    }

    private static func runCase(withSheet: Bool, expectedStatus: String,
                                desktop: DesktopSnapshot, client: MCPClient) throws {
        let launchStatus = try client.callTool("mac_status", arguments: [:])
        try assertRemoteDesktop(launchStatus, matches: desktop)
        let fixture = try FixtureProcess(withSheet: withSheet)
        var bodyFailure: Error?
        do {
            try desktop.assertUnchanged(stage: "after fixture startup")
            let apps = try client.callTool("mac_list_apps", arguments: [:])
            guard let entries = apps["apps"] as? [[String: Any]] else {
                throw FixtureFailure("mac_list_apps returned no running-app list for the synthetic fixture.")
            }
            let sameName = entries.filter { $0["name"] as? String == fixture.appName }
            guard sameName.count == 1,
                  (sameName[0]["pid"] as? NSNumber)?.int32Value == fixture.pid,
                  sameName[0]["active"] as? Bool == false else {
                throw FixtureFailure("The synthetic app name is ambiguous, active, or does not resolve to its exact background fixture PID.")
            }
            let status = try client.callTool("mac_status", arguments: [:])
            try assertRemoteDesktop(status, matches: desktop)
            try desktop.assertUnchanged(stage: "before owner ref discovery")

            let discovery = try client.callTool("mac_find", arguments: [
                "app": fixture.appName, "role": "AXWindow", "text": fixture.title,
                "exact": true, "limit": 2
            ])
            guard discovery["complete"] as? Bool == true,
                  discovery["stopped_by"] is NSNull || discovery["stopped_by"] == nil,
                  let matches = discovery["matches"] as? [[String: Any]], matches.count == 1,
                  matches[0]["role"] as? String == "AXWindow",
                  matches[0]["title"] as? String == fixture.title,
                  let discoveredRef = matches[0]["ref"] as? String, !discoveredRef.isEmpty else {
                throw FixtureFailure("mac_find did not return one complete exact synthetic AXWindow match; no activation or fallback was attempted.")
            }
            let isolated = try client.callTool("mac_ui_tree", arguments: [
                "app": fixture.appName, "root": discoveredRef, "max_depth": 0
            ])
            guard let root = isolated["tree"] as? [String: Any], root["role"] as? String == "AXWindow",
                  root["title"] as? String == fixture.title, root["ref"] as? String == discoveredRef else {
                throw FixtureFailure("A rooted mac_ui_tree read did not confirm the exact synthetic owner ref.")
            }
            let beforeInspectStatus = try client.callTool("mac_status", arguments: [:])
            try assertRemoteDesktop(beforeInspectStatus, matches: desktop)
            try desktop.assertUnchanged(stage: "before mac_dialog_inspect")
            let summary = try client.callTool("mac_dialog_inspect", arguments: [
                "app": fixture.appName,
                "owner_window_ref": discoveredRef
            ])
            let wantedSurface = expectedStatus == "found" ? "sheet" : "none"
            let wantedPanelKind = expectedStatus == "found" ? "generic" : "none"
            let wantedOwner = expectedStatus == "found"
            let filenameFields: Set<String> = [
                "selected_filenames_status", "selected_filenames",
                "save_target_filename_status", "save_target_filename"
            ]
            let expectedKeys: Set<String> = expectedStatus == "found"
                ? Set(["status", "surface_kind", "panel_kind", "owner_match", "fallback", "guidance"]).union(filenameFields)
                : Set(["status", "surface_kind", "panel_kind", "owner_match"]).union(filenameFields)
            guard Set(summary.keys) == expectedKeys,
                  summary["status"] as? String == expectedStatus,
                  summary["surface_kind"] as? String == wantedSurface,
                  summary["panel_kind"] as? String == wantedPanelKind,
                  summary["owner_match"] as? Bool == wantedOwner,
                  summary["selected_filenames_status"] as? String == "not_requested",
                  (summary["selected_filenames"] as? [String]).map(\.isEmpty) == true,
                  summary["save_target_filename_status"] as? String == "not_requested",
                  summary["save_target_filename"] is NSNull else {
                throw FixtureFailure("mac_dialog_inspect returned an unexpected bounded summary for the synthetic \(withSheet ? "sheet" : "no-sheet") case.")
            }
            if expectedStatus == "found" {
                let guidance = "For a found owner-bound direct sheet or same-process AXDialog only, call mac_computer_use with the same app, action=screenshot, background:true. Inspect the returned image only for visual positioning; if the panel or target control is not visible, stop without sending input. Then use its fresh screenshot_id for one background visual action with the same app and background:true, using coordinates from that image when needed. Inspect every returned image before the next action and use only its fresh screenshot_id; never reuse an AX ref or screenshot ID. Do not read panel contents or perform file operations. panel_kind comes from AXIdentifier and does not establish native panel behavior, selected item, or action effect."
                guard summary["fallback"] as? String == "computer_use_visual",
                      summary["guidance"] as? String == guidance,
                      !guidance.contains(fixture.title), !guidance.contains(discoveredRef),
                      !guidance.contains("/Users/"), !guidance.contains("/private/"),
                      !guidance.contains("mac_key"), !guidance.contains("mac_mouse") else {
                    throw FixtureFailure("mac_dialog_inspect did not return only fixed visual guidance for the verified sheet.")
                }
            } else if summary["fallback"] != nil || summary["guidance"] != nil {
                throw FixtureFailure("mac_dialog_inspect offered a visual fallback without a verified direct owner-bound sheet.")
            }
            try desktop.assertUnchanged(stage: "after mac_dialog_inspect")
            let afterInspectStatus = try client.callTool("mac_status", arguments: [:])
            try assertRemoteDesktop(afterInspectStatus, matches: desktop)
            print("PASS: mac_dialog_inspect returned the expected \(expectedStatus) summary for a synthetic \(withSheet ? "sheet" : "no-sheet") case.")
        } catch {
            bodyFailure = error
        }
        do { try fixture.stopAndVerify() }
        catch {
            if let bodyFailure { throw FixtureFailure("\(bodyFailure); fixture cleanup also failed: \(error)") }
            throw error
        }
        try finishFixtureCase(bodyFailure: bodyFailure,
                              verifyWorkspace: {
                                  try desktop.assertUnchanged(stage: "after fixture cleanup")
                              },
                              verifyRemoteStatus: {
                                  let afterCleanupStatus = try client.callTool("mac_status", arguments: [:])
                                  try assertRemoteDesktop(afterCleanupStatus, matches: desktop, verifyWorkspace: false)
                              })
    }

    private static func finishFixtureCase(bodyFailure: Error?,
                                          verifyWorkspace: () throws -> Void,
                                          verifyRemoteStatus: () throws -> Void) throws {
        var verificationFailures: [String] = []
        do {
            try verifyWorkspace()
        } catch {
            verificationFailures.append(String(describing: error))
        }
        do { try verifyRemoteStatus() }
        catch { verificationFailures.append(String(describing: error)) }

        let verificationDetails = verificationFailures.joined(separator: "; ")
        if let bodyFailure {
            if !verificationFailures.isEmpty {
                throw FixtureFailure("\(bodyFailure); post-cleanup desktop verification also failed: \(verificationDetails)")
            }
            throw bodyFailure
        }
        if !verificationFailures.isEmpty {
            throw FixtureFailure("Post-cleanup desktop verification failed: \(verificationDetails)")
        }
    }

    private static func runPostCleanupSelfTest() throws {
        var workspaceChecks = 0
        var remoteStatusChecks = 0
        do {
            try finishFixtureCase(bodyFailure: FixtureFailure("synthetic body failure"),
                                  verifyWorkspace: {
                                      workspaceChecks += 1
                                      throw FixtureFailure("synthetic workspace verification failure")
                                  },
                                  verifyRemoteStatus: {
                                      remoteStatusChecks += 1
                                      throw FixtureFailure("synthetic MCP status verification failure")
                                  })
            throw FixtureFailure("post-cleanup self-test expected the injected failures to be reported")
        } catch {
            let details = String(describing: error)
            guard workspaceChecks == 1,
                  remoteStatusChecks == 1,
                  details.contains("synthetic body failure"),
                  details.contains("synthetic workspace verification failure"),
                  details.contains("synthetic MCP status verification failure") else {
                throw FixtureFailure("post-cleanup self-test did not run both checks and preserve all three errors")
            }
        }
    }

    private static func assertRemoteDesktop(_ status: [String: Any], matches desktop: DesktopSnapshot,
                                            verifyWorkspace: Bool = true) throws {
        guard status["accessibility"] as? Bool == true,
              status["screen_locked"] as? Bool == false,
              status["display_available"] as? Bool == true,
              status["curtain_state"] as? String == "off",
              status["frontmost_app"] as? String == desktop.frontmostName,
              status["frontmost_bundle_id"] as? String == desktop.frontmostBundleID,
              let cursor = status["cursor_display"] as? [String: Any],
              let x = (cursor["x"] as? NSNumber)?.doubleValue,
              let y = (cursor["y"] as? NSNumber)?.doubleValue,
              abs(x - desktop.cursor.x) < 0.5, abs(y - desktop.cursor.y) < 0.5 else {
            throw FixtureFailure("MCP status could not confirm the original frontmost app name, bundle, and cursor position; no input or restoration was attempted.")
        }
        if verifyWorkspace { try desktop.assertUnchanged(stage: "MCP desktop verification") }
    }

    private static func runFixtureChild(token: String, withSheet: Bool) {
        let app = NSApplication.shared
        guard app.setActivationPolicy(.regular) else {
            fputs("Could not register the synthetic app without an explicit activation.\n", stderr)
            exit(2)
        }
        app.finishLaunching()
        let owner = NSWindow(contentRect: NSRect(x: 90, y: 90, width: 240, height: 120),
                             styleMask: [.titled], backing: .buffered, defer: false)
        owner.title = token
        owner.isReleasedWhenClosed = false
        owner.isMovable = false
        owner.ignoresMouseEvents = true
        owner.orderFrontRegardless()
        if withSheet {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 90),
                                styleMask: [.titled], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.isMovable = false
            panel.ignoresMouseEvents = true
            owner.beginSheet(panel, completionHandler: nil)
        }
        FileHandle.standardOutput.write(Data("\(token):\(getpid())\n".utf8))
        let shutdown = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = FileHandle.standardInput.readDataToEndOfFile()
            shutdown.signal()
        }
        while shutdown.wait(timeout: .now()) == .timedOut {
            _ = CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
    }
}
