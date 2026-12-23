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

private enum FixtureMode: String {
    case none
    case genericSheet = "generic-sheet"
    case openPanel = "open-panel"
    case savePanel = "save-panel"

    var isNativePanel: Bool { self == .openPanel || self == .savePanel }
}

private struct FixtureDirectoryIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let owner: uid_t
    let mode: mode_t
}

/// A unique, owner-only empty directory used only as the initial location for native panels.
/// Cleanup refuses recursion and removes only the exact empty directory created here.
private final class FixturePanelDirectory {
    let url: URL
    private let identity: FixtureDirectoryIdentity

    init() throws {
        let template = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("mac-control-dialog-inspect-XXXXXX", isDirectory: true)
        var templateBytes = Array(template.path.utf8CString)
        let createdPath = templateBytes.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let baseAddress = buffer.baseAddress,
                  let path = mkdtemp(baseAddress) else { return nil }
            return String(cString: path)
        }
        guard let createdPath else {
            throw FixtureFailure("Could not create a private temporary root for a native-panel fixture.")
        }
        guard chmod(createdPath, mode_t(S_IRWXU)) == 0 else {
            _ = rmdir(createdPath)
            throw FixtureFailure("Could not restrict the native-panel fixture root to its owner.")
        }
        var attributes = stat()
        guard lstat(createdPath, &attributes) == 0,
              (attributes.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              attributes.st_uid == geteuid(),
              (attributes.st_mode & mode_t(0o777)) == mode_t(0o700) else {
            _ = rmdir(createdPath)
            throw FixtureFailure("The native-panel fixture root was not an owner-only directory.")
        }
        self.url = URL(fileURLWithPath: createdPath, isDirectory: true)
        self.identity = FixtureDirectoryIdentity(device: attributes.st_dev, inode: attributes.st_ino,
                                                 owner: attributes.st_uid,
                                                 mode: attributes.st_mode & mode_t(0o7777))
    }

    func assertEmpty() throws {
        guard try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty else {
            throw FixtureFailure("The native-panel fixture root changed unexpectedly; no contents were removed.")
        }
    }

    func removeAfterCancel() throws {
        var attributes = stat()
        guard lstat(url.path, &attributes) == 0,
              (attributes.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              FixtureDirectoryIdentity(device: attributes.st_dev, inode: attributes.st_ino,
                                       owner: attributes.st_uid,
                                       mode: attributes.st_mode & mode_t(0o7777)) == identity else {
            throw FixtureFailure("Native-panel fixture root identity changed; cleanup refused.")
        }
        try assertEmpty()
        guard rmdir(url.path) == 0 else {
            throw FixtureFailure("Could not remove the exact empty native-panel fixture root (errno \(errno)).")
        }
        guard lstat(url.path, &attributes) != 0, errno == ENOENT else {
            throw FixtureFailure("Native-panel fixture root removal could not be confirmed.")
        }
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
    private let mode: FixtureMode

    init(mode: FixtureMode, panelDirectory: FixturePanelDirectory? = nil,
         saveFilenameSentinel: String? = nil) throws {
        guard mode.isNativePanel == (panelDirectory != nil),
              (mode == .savePanel) == (saveFilenameSentinel != nil) else {
            throw FixtureFailure("Native-panel fixture arguments did not match the selected mode.")
        }
        let token = "DIALOG_INSPECT_FIXTURE_\(UUID().uuidString)"
        let child = Process()
        let pipe = Pipe()
        let shutdownPipe = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["--fixture-child", token, mode.rawValue,
                           panelDirectory?.url.path ?? "", saveFilenameSentinel ?? ""]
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
        } catch let primaryError {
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
        self.mode = mode
    }

    func stopAndVerify() throws {
        var shutdownCloseError: Error?
        do { try shutdown.close() }
        catch { shutdownCloseError = error }
        var cancelAckError: Error?
        do {
            let acknowledgement = try readLine(from: output.fileHandleForReading.fileDescriptor, timeout: 10)
            guard String(decoding: acknowledgement, as: UTF8.self) == "CANCELLED:\(mode.rawValue)" else {
                throw FixtureFailure("The synthetic \(mode.rawValue) surface did not confirm programmatic cancellation.")
            }
        } catch {
            cancelAckError = error
        }
        waitForExit(process, seconds: 3)
        if process.isRunning {
            do { try stopOwnedProcess(process, pid: pid, identity: identity, description: "fixture") }
            catch {
                output.fileHandleForReading.closeFile()
                throw FixtureFailure("Could not stop the exact fixture process after cancellation: \(error)")
            }
        } else {
            process.waitUntilExit()
        }
        output.fileHandleForReading.closeFile()
        if let shutdownCloseError {
            throw FixtureFailure("The fixture exited, but closing its shutdown pipe failed: \(shutdownCloseError)")
        }
        if let cancelAckError {
            throw FixtureFailure("Fixture cleanup did not confirm programmatic cancellation: \(cancelAckError)")
        }
        guard process.terminationStatus == 0, case .gone = processState(pid) else {
            throw FixtureFailure("The cancelled fixture did not exit successfully or could not be confirmed gone.")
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

    private static func isWaitingForApproval(_ response: [String: Any]) -> Bool {
        guard let result = response["result"] as? [String: Any], result["isError"] as? Bool == true,
              let content = result["content"] as? [[String: Any]], let text = content.first?["text"] as? String,
              let body = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let error = body["error"] as? [String: Any], let message = error["message"] as? String else { return false }
        return error["code"] as? String == "PERMISSION_DENIED" && error["delivered"] as? Bool == false
            && message.contains(" yet. Nothing was read or sent. ")
    }

    func callTool(_ name: String, arguments: [String: Any]) throws -> [String: Any] {
        var response = try request("tools/call", params: ["name": name, "arguments": arguments])
        // Since 0.128.22 the person is asked first. Nothing was sent, so the call is repeated while they can answer.
        let deadline = ProcessInfo.processInfo.systemUptime + 60
        while Self.isWaitingForApproval(response), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 1)
            response = try request("tools/call", params: ["name": name, "arguments": arguments])
        }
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
        if args.count == 5, args[0] == "--fixture-child",
           let mode = FixtureMode(rawValue: args[2]) {
            runFixtureChild(token: args[1], mode: mode, panelDirectoryPath: args[3],
                            saveFilenameSentinel: args[4])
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
            print("DialogInspectIntegration passed: no-sheet, generic-sheet, NSOpenPanel, and NSSavePanel summaries were bounded and read-only.")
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

            try runCase(mode: .none, desktop: desktop, client: client)
            try runCase(mode: .genericSheet, desktop: desktop, client: client)
            try runCase(mode: .openPanel, desktop: desktop, client: client)
            try runCase(mode: .savePanel, desktop: desktop, client: client)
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

    private static func runCase(mode: FixtureMode, desktop: DesktopSnapshot,
                                client: MCPClient) throws {
        let launchStatus = try client.callTool("mac_status", arguments: [:])
        try assertRemoteDesktop(launchStatus, matches: desktop)
        let panelDirectory = mode.isNativePanel ? try FixturePanelDirectory() : nil
        let saveFilenameSentinel = mode == .savePanel
            ? "DIALOG_INSPECT_SAVE_FILENAME_SENTINEL_\(UUID().uuidString).txt" : nil
        let fixture: FixtureProcess
        do {
            fixture = try FixtureProcess(mode: mode, panelDirectory: panelDirectory,
                                         saveFilenameSentinel: saveFilenameSentinel)
        } catch let startupError {
            if let panelDirectory {
                do { try panelDirectory.removeAfterCancel() }
                catch let cleanupError {
                    throw FixtureFailure("\(startupError); native-panel fixture root cleanup also failed: \(cleanupError)")
                }
            }
            throw startupError
        }
        let expectedStatus = mode == .none ? "none" : "found"
        var bodyFailure: Error?
        var passLine: String?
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
            let matches = discovery["matches"] as? [[String: Any]] ?? []
            let ownerRef = matches.count == 1 ? matches[0]["ref"] as? String : nil
            let ownerDiscovered = discovery["complete"] as? Bool == true
                && (discovery["stopped_by"] is NSNull || discovery["stopped_by"] == nil)
                && matches.count == 1
                && matches[0]["role"] as? String == "AXWindow"
                && matches[0]["title"] as? String == fixture.title
                && ownerRef.map { !$0.isEmpty } == true
            guard ownerDiscovered, let discoveredRef = ownerRef else {
                if mode.isNativePanel {
                    throw SafeSkip.reason("the native panel was shown, but the synthetic owner AXWindow/ref was not uniquely discoverable")
                }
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
                "owner_window_ref": discoveredRef,
                "include_filenames": mode.isNativePanel
            ])
            if mode.isNativePanel,
               !(summary["status"] as? String == "found"
                 && summary["surface_kind"] as? String == "sheet"
                 && summary["owner_match"] as? Bool == true) {
                throw SafeSkip.reason("the native panel was cancelled safely, but mac_dialog_inspect did not expose a verified owner-bound AXSheet")
            }
            let wantedSurface = expectedStatus == "found" ? "sheet" : "none"
            let wantedOwner = expectedStatus == "found"
            let filenameFields: Set<String> = [
                "selected_filenames_status", "selected_filenames",
                "save_target_filename_status", "save_target_filename"
            ]
            let expectedKeys: Set<String> = expectedStatus == "found"
                ? Set(["status", "surface_kind", "panel_kind", "owner_match", "fallback", "guidance"]).union(filenameFields)
                : Set(["status", "surface_kind", "panel_kind", "owner_match"]).union(filenameFields)
            let panelKind = summary["panel_kind"] as? String
            let expectedPanelKind: String
            switch mode {
            case .none: expectedPanelKind = "none"
            case .genericSheet: expectedPanelKind = "generic"
            case .openPanel: expectedPanelKind = "open_panel"
            case .savePanel: expectedPanelKind = "save_panel"
            }
            let panelClassificationAccepted = panelKind == expectedPanelKind
                || (mode.isNativePanel && panelKind == "generic")
            let filenames = summary["selected_filenames"] as? [String]
            let filenameStatusesMatch: Bool
            if !mode.isNativePanel {
                filenameStatusesMatch = summary["selected_filenames_status"] as? String == "not_requested"
                    && summary["save_target_filename_status"] as? String == "not_requested"
            } else if mode == .openPanel {
                let selectedStatus = summary["selected_filenames_status"] as? String
                let allowedSelectedStatuses = panelKind == "open_panel"
                    ? Set(["none", "unavailable"]) : Set(["unavailable"])
                filenameStatusesMatch = selectedStatus.map(allowedSelectedStatuses.contains) == true
                    && summary["save_target_filename_status"] as? String ==
                        (panelKind == "open_panel" ? "not_applicable" : "unavailable")
            } else {
                filenameStatusesMatch = summary["selected_filenames_status"] as? String ==
                    (panelKind == "save_panel" ? "not_applicable" : "unavailable")
                    && summary["save_target_filename_status"] as? String ==
                        (panelKind == "save_panel" ? "unsupported" : "unavailable")
            }
            let summaryData = try JSONSerialization.data(withJSONObject: summary,
                                                         options: [.sortedKeys, .withoutEscapingSlashes])
            let summaryText = String(decoding: summaryData, as: UTF8.self)
            guard Set(summary.keys) == expectedKeys,
                  summary["status"] as? String == expectedStatus,
                  summary["surface_kind"] as? String == wantedSurface,
                  panelClassificationAccepted,
                  summary["owner_match"] as? Bool == wantedOwner,
                  filenames?.isEmpty == true, filenameStatusesMatch,
                  summary["save_target_filename"] is NSNull,
                  summaryData.count <= 16 * 1024,
                  !summaryText.contains(fixture.title), !summaryText.contains(discoveredRef),
                  panelDirectory.map({ !summaryText.contains($0.url.path) }) ?? true,
                  saveFilenameSentinel.map({ !summaryText.contains($0) }) ?? true else {
                throw FixtureFailure("mac_dialog_inspect returned an unexpected, unbounded, or insufficiently redacted summary for the synthetic \(mode.rawValue) case.")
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
            if let panelDirectory { try panelDirectory.assertEmpty() }
            let classificationNote = mode.isNativePanel && panelKind == "generic"
                ? "; panel kind remained generic, so Open/Save type identification is unavailable"
                : ""
            let selectionNote = mode == .openPanel
                ? "; selected-row filename behavior remains unverified because the fixture cannot establish a deterministic native selection"
                : ""
            passLine = "PASS: mac_dialog_inspect verified the \(mode.rawValue) owner-bound \(wantedSurface) summary\(classificationNote)\(selectionNote)."
        } catch {
            bodyFailure = error
        }
        var cleanupFailures: [String] = []
        var fixtureStopped = false
        do {
            try fixture.stopAndVerify()
            fixtureStopped = true
        } catch {
            cleanupFailures.append(String(describing: error))
        }
        if fixtureStopped, let panelDirectory {
            do { try panelDirectory.removeAfterCancel() }
            catch { cleanupFailures.append(String(describing: error)) }
        }
        let cleanupFailure = cleanupFailures.isEmpty
            ? nil : FixtureFailure(cleanupFailures.joined(separator: "; "))
        let combinedFailure: Error?
        if let bodyFailure, let cleanupFailure {
            combinedFailure = FixtureFailure("\(bodyFailure); fixture cleanup also failed: \(cleanupFailure)")
        } else {
            combinedFailure = bodyFailure ?? cleanupFailure
        }
        try finishFixtureCase(bodyFailure: combinedFailure,
                              verifyWorkspace: {
                                  try desktop.assertUnchanged(stage: "after fixture cleanup")
                              },
                              verifyRemoteStatus: {
                                  let afterCleanupStatus = try client.callTool("mac_status", arguments: [:])
                                  try assertRemoteDesktop(afterCleanupStatus, matches: desktop, verifyWorkspace: false)
                              })
        if let passLine { print(passLine) }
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

    private static func runFixtureChild(token: String, mode: FixtureMode,
                                        panelDirectoryPath: String,
                                        saveFilenameSentinel: String) {
        let app = NSApplication.shared
        guard app.setActivationPolicy(.regular) else {
            fputs("Could not register the synthetic app without an explicit activation.\n", stderr)
            exit(2)
        }
        let panelDirectory: URL?
        if mode.isNativePanel {
            guard panelDirectoryPath.hasPrefix("/"),
                  (mode == .savePanel) == !saveFilenameSentinel.isEmpty else {
                fputs("Native panel fixture arguments were invalid.\n", stderr)
                exit(2)
            }
            var attributes = stat()
            guard lstat(panelDirectoryPath, &attributes) == 0,
                  (attributes.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
                  attributes.st_uid == geteuid(),
                  (attributes.st_mode & mode_t(0o777)) == mode_t(0o700) else {
                fputs("Native panel fixture root was not a private owner-only directory.\n", stderr)
                exit(2)
            }
            panelDirectory = URL(fileURLWithPath: panelDirectoryPath, isDirectory: true)
        } else {
            guard panelDirectoryPath.isEmpty, saveFilenameSentinel.isEmpty else {
                fputs("Unexpected native panel arguments for the selected fixture mode.\n", stderr)
                exit(2)
            }
            panelDirectory = nil
        }
        app.finishLaunching()
        let owner = NSWindow(contentRect: NSRect(x: 90, y: 90, width: 240, height: 120),
                             styleMask: [.titled], backing: .buffered, defer: false)
        owner.title = token
        owner.isReleasedWhenClosed = false
        owner.isMovable = false
        owner.ignoresMouseEvents = true
        owner.orderFrontRegardless()

        var finished = false
        let finish: (Bool) -> Void = { wasCancelled in
            guard wasCancelled else {
                fputs("Synthetic panel did not complete with NSModalResponseCancel.\n", stderr)
                exit(3)
            }
            FileHandle.standardOutput.write(Data("CANCELLED:\(mode.rawValue)\n".utf8))
            owner.close()
            app.stop(nil)
            finished = true
        }
        var genericSheet: NSPanel?
        var nativePanel: NSSavePanel?
        switch mode {
        case .none:
            break
        case .genericSheet:
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 90),
                                styleMask: [.titled], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.isMovable = false
            panel.ignoresMouseEvents = true
            genericSheet = panel
            owner.beginSheet(panel, completionHandler: { response in
                finish(response == .cancel)
            })
        case .openPanel:
            guard let panelDirectory else {
                fputs("The Open panel fixture has no private directory.\n", stderr)
                exit(2)
            }
            let panel = NSOpenPanel()
            panel.directoryURL = panelDirectory
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = false
            panel.title = "Synthetic dialog inspect fixture"
            nativePanel = panel
            panel.beginSheetModal(for: owner) { response in
                finish(response == .cancel)
            }
        case .savePanel:
            guard let panelDirectory, !saveFilenameSentinel.isEmpty else {
                fputs("The Save panel fixture has no private directory or synthetic filename.\n", stderr)
                exit(2)
            }
            let panel = NSSavePanel()
            panel.directoryURL = panelDirectory
            panel.nameFieldStringValue = saveFilenameSentinel
            panel.canCreateDirectories = false
            panel.showsTagField = false
            panel.title = "Synthetic dialog inspect fixture"
            nativePanel = panel
            panel.beginSheetModal(for: owner) { response in
                finish(response == .cancel)
            }
        }
        FileHandle.standardOutput.write(Data("\(token):\(getpid())\n".utf8))
        DispatchQueue.global(qos: .utility).async {
            _ = FileHandle.standardInput.readDataToEndOfFile()
            DispatchQueue.main.async {
                if let nativePanel {
                    nativePanel.cancel(nil)
                } else if let genericSheet {
                    owner.endSheet(genericSheet, returnCode: .cancel)
                } else {
                    finish(true)
                }
            }
        }
        while !finished {
            _ = CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
    }
}
