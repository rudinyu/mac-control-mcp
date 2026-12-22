import AppKit
import ApplicationServices
import CoreFoundation
import Darwin
import Foundation

private enum FixtureMode: String {
    case standard
    case duplicate
    case hidden
    case foregroundReadOnly
    case mutation
}

private struct AXElementIdentity: Hashable {
    let element: AXUIElement

    static func == (lhs: Self, rhs: Self) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }
}

private enum AXStringRead {
    case value(String)
    case unavailable
}

private struct FixtureAXReader: MenuPathNodeReader {
    let expectedPID: pid_t

    func identity(of node: AXUIElement, context: MenuPathReadContext) throws -> AXElementIdentity {
        try context.checkActive()
        AXUIElementSetMessagingTimeout(node, 1)
        var ownerPID: pid_t = 0
        let error = AXUIElementGetPid(node, &ownerPID)
        guard error == .success else { throw readFailure(error) }
        guard ownerPID == expectedPID else {
            throw MenuPathReadFailure(kind: .staleElement)
        }
        try context.checkActive()
        return AXElementIdentity(element: node)
    }

    func role(of node: AXUIElement, context: MenuPathReadContext) throws -> MenuPathRoleRead {
        switch try readString(node, attribute: kAXRoleAttribute as CFString, context: context) {
        case .value(let role): return .value(role)
        case .unavailable: return .unavailable
        }
    }

    func label(of node: AXUIElement, context: MenuPathReadContext) throws -> MenuPathLabelRead {
        switch try readString(node, attribute: kAXTitleAttribute as CFString, context: context) {
        case .value(let title): return .value(title)
        case .unavailable: return .unavailable
        }
    }

    func children(of node: AXUIElement,
                  maximumCount: Int,
                  context: MenuPathReadContext) throws -> MenuPathChildrenRead<AXUIElement> {
        try context.checkActive()
        AXUIElementSetMessagingTimeout(node, 1)

        var reportedCount: CFIndex = 0
        let countError = AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString,
                                                           &reportedCount)
        try context.checkActive()
        switch countError {
        case .success:
            break
        case .noValue, .attributeUnsupported:
            return .incomplete
        default:
            throw readFailure(countError)
        }
        guard reportedCount >= 0 else { throw MenuPathReadFailure(kind: .readError) }
        guard reportedCount <= CFIndex(maximumCount) else {
            return .exceededLimit(observedAtLeast: Int(reportedCount))
        }
        guard reportedCount > 0 else { return .complete([]) }

        var rawChildren: CFArray?
        let childrenError = AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString,
                                                          0, reportedCount, &rawChildren)
        try context.checkActive()
        guard childrenError == .success else {
            if childrenError == .noValue || childrenError == .attributeUnsupported { return .incomplete }
            throw readFailure(childrenError)
        }
        guard let rawChildren, CFGetTypeID(rawChildren) == CFArrayGetTypeID(),
              let children = rawChildren as? [AXUIElement],
              children.count == Int(reportedCount) else {
            return .incomplete
        }

        // A count change while copying means the snapshot was not complete enough to prove uniqueness.
        var confirmedCount: CFIndex = 0
        let confirmationError = AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString,
                                                                   &confirmedCount)
        try context.checkActive()
        guard confirmationError == .success, confirmedCount == reportedCount else {
            if confirmationError == .noValue || confirmationError == .attributeUnsupported {
                return .incomplete
            }
            if confirmationError != .success { throw readFailure(confirmationError) }
            return .incomplete
        }
        return .complete(children)
    }

    private func readString(_ node: AXUIElement,
                            attribute: CFString,
                            context: MenuPathReadContext) throws -> AXStringRead {
        try context.checkActive()
        AXUIElementSetMessagingTimeout(node, 1)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(node, attribute, &value)
        try context.checkActive()
        switch error {
        case .success:
            guard let value, let string = value as? String else {
                throw MenuPathReadFailure(kind: .readError)
            }
            return .value(string)
        case .noValue, .attributeUnsupported:
            return .unavailable
        default:
            throw readFailure(error)
        }
    }

    private func readFailure(_ error: AXError) -> MenuPathReadFailure {
        switch error {
        case .apiDisabled: return MenuPathReadFailure(kind: .permissionDenied)
        case .invalidUIElement: return MenuPathReadFailure(kind: .staleElement)
        case .cannotComplete: return MenuPathReadFailure(kind: .appNotAnswering)
        default: return MenuPathReadFailure(kind: .readError)
        }
    }
}

private struct FixtureFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

private final class FixtureProcess {
    let process: Process
    let pid: pid_t
    let mode: FixtureMode
    private let output: Pipe
    private let readinessToken: String
    private let originalFrontmostPID: pid_t?
    private var outputBuffer = Data()
    private var actionReceipts: [String] = []

    init(mode: FixtureMode, originalFrontmostPID: pid_t?) throws {
        self.mode = mode
        self.originalFrontmostPID = originalFrontmostPID
        let launchedProcess = Process()
        let launchedOutput = Pipe()
        let token = "MENU_PATH_FIXTURE_\(UUID().uuidString)"
        launchedProcess.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        launchedProcess.arguments = ["--menu-path-fixture-child", mode.rawValue, token]
        launchedProcess.standardOutput = launchedOutput
        launchedProcess.standardError = FileHandle.standardError

        try launchedProcess.run()
        let launchedPID = pid_t(launchedProcess.processIdentifier)
        guard launchedPID > 1, launchedProcess.isRunning, fixturePIDIsAlive(launchedPID) else {
            if launchedProcess.isRunning {
                launchedProcess.terminate()
                launchedProcess.waitUntilExit()
            }
            throw FixtureFailure("The menu fixture child did not start with a verifiable PID.")
        }

        do {
            try Self.waitForReadiness(token, pid: launchedPID, from: launchedOutput)
            if mode == .mutation {
                print("Synthetic mutation fixture became frontmost after the explicit idle-gated case started.")
                guard fixtureFrontmostPID() == launchedPID else {
                    throw FixtureFailure("The synthetic mutation fixture did not become the confirmed frontmost app.")
                }
            } else if mode == .foregroundReadOnly {
                guard Self.waitForFrontmostPID(launchedPID, originalFrontmostPID: originalFrontmostPID) else {
                    throw FixtureFailure(
                        "The synthetic read-only fixture did not become the confirmed frontmost app " +
                        "within the bounded activation wait; no menu action was sent."
                    )
                }
                print("Synthetic read-only menu fixture became the confirmed frontmost app.")
            } else {
                print("Background AppKit menu fixture child became ready.")
                guard fixtureFrontmostPID() == originalFrontmostPID,
                      fixtureFrontmostPID() != launchedPID else {
                    throw FixtureFailure("Starting the fixture changed the foreground app; the fixture remains background-only.")
                }
            }
        } catch {
            let restoredForeground = Self.restoreOriginalAppIfFixtureIsFrontmost(
                fixturePID: launchedPID,
                originalFrontmostPID: originalFrontmostPID
            )
            if launchedProcess.isRunning {
                launchedProcess.terminate()
                launchedProcess.waitUntilExit()
            }
            var cleanupDetails: [String] = []
            if !restoredForeground {
                cleanupDetails.append("Foreground restoration was unverified while the fixture was frontmost during startup cleanup.")
            }
            if launchedProcess.isRunning || fixturePIDIsAlive(launchedPID) {
                cleanupDetails.append("The fixture child was not confirmed exited after startup failure.")
            }
            if fixtureFrontmostPID() == launchedPID {
                cleanupDetails.append("The fixture remained frontmost after startup failure and cleanup.")
            }
            launchedOutput.fileHandleForReading.closeFile()
            if cleanupDetails.isEmpty { throw error }
            throw FixtureFailure("\(error) \(cleanupDetails.joined(separator: " "))")
        }

        self.process = launchedProcess
        self.output = launchedOutput
        self.pid = launchedPID
        self.readinessToken = token
    }

    func waitForActionReceipts(_ expected: [String]) throws {
        let descriptor = output.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(5)
        var buffer = [UInt8](repeating: 0, count: 1024)

        while actionReceipts.count < expected.count, Date() < deadline {
            if let newline = outputBuffer.firstIndex(of: 0x0A) {
                let line = String(decoding: outputBuffer[..<newline], as: UTF8.self)
                outputBuffer.removeSubrange(outputBuffer.startIndex...newline)
                let prefix = "MENU_ACTION:\(readinessToken):"
                guard line.hasPrefix(prefix) else {
                    throw FixtureFailure("The synthetic menu fixture emitted an unexpected action receipt.")
                }
                actionReceipts.append(String(line.dropFirst(prefix.count)))
                continue
            }

            var descriptorState = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let remainingMilliseconds = max(1, Int32(min(250, deadline.timeIntervalSinceNow * 1_000)))
            let pollResult = poll(&descriptorState, 1, remainingMilliseconds)
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw FixtureFailure("Could not wait for a synthetic menu action receipt (errno \(errno)).")
            }
            if pollResult == 0 { continue }
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw FixtureFailure("Could not read a synthetic menu action receipt (errno \(errno)).")
            }
            guard count > 0 else {
                throw FixtureFailure("The synthetic menu fixture exited before all expected action receipts arrived.")
            }
            outputBuffer.append(contentsOf: buffer.prefix(count))
        }

        guard actionReceipts == expected else {
            throw FixtureFailure("The synthetic menu action receipt sequence did not match the selected path.")
        }
    }

    func stopAndVerify() throws {
        let processIdentityMatches = process.processIdentifier == pid
        let childWasRunning = processIdentityMatches && process.isRunning && fixturePIDIsAlive(pid)
        let restoredForeground = Self.restoreOriginalAppIfFixtureIsFrontmost(
            fixturePID: pid,
            originalFrontmostPID: originalFrontmostPID
        )
        if processIdentityMatches {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        output.fileHandleForReading.closeFile()

        var cleanupFailures: [String] = []
        if !processIdentityMatches {
            cleanupFailures.append("The fixture Process no longer names the child PID it created.")
        }
        if mode == .mutation, !childWasRunning {
            let status = processIdentityMatches && !process.isRunning
                ? String(process.terminationStatus)
                : "unavailable"
            cleanupFailures.append("The mutation fixture child exited before the parent stopped it (termination status \(status)).")
        } else if mode != .mutation, !childWasRunning {
            cleanupFailures.append("The fixture child exited before the parent stopped it.")
        }
        if !processIdentityMatches || process.isRunning || fixturePIDIsAlive(pid) {
            cleanupFailures.append("The fixture child PID was not confirmed exited after termination.")
        }
        if !restoredForeground {
            cleanupFailures.append("Foreground restoration was unverified while the fixture was frontmost during cleanup.")
        }
        if fixtureFrontmostPID() == pid {
            cleanupFailures.append("The fixture is still the frontmost app after cleanup.")
        }
        if mode != .mutation, fixtureFrontmostPID() != originalFrontmostPID {
            cleanupFailures.append("The foreground app changed during the read-only AX fixture test.")
        }
        guard cleanupFailures.isEmpty else {
            throw FixtureFailure(cleanupFailures.joined(separator: " "))
        }
    }

    private static func restoreOriginalAppIfFixtureIsFrontmost(
        fixturePID: pid_t,
        originalFrontmostPID: pid_t?
    ) -> Bool {
        // A user may switch apps while a mutation fixture is running. Restore the
        // captured app only while the fixture itself still owns the foreground.
        let currentFrontmostPID = fixtureFrontmostPID()
        if currentFrontmostPID == originalFrontmostPID { return true }
        guard currentFrontmostPID == fixturePID,
              let originalFrontmostPID,
              originalFrontmostPID != fixturePID,
              let originalApp = NSRunningApplication(processIdentifier: originalFrontmostPID),
              !originalApp.isTerminated else {
            return false
        }

        // Check again after resolving the captured app so a user switch observed
        // during cleanup is respected rather than overwritten.
        guard fixtureFrontmostPID() == fixturePID else {
            return fixtureFrontmostPID() == originalFrontmostPID
        }
        _ = originalApp.activate(options: [])
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let frontmostPID = fixtureFrontmostPID()
            if frontmostPID == originalFrontmostPID { return true }
            if frontmostPID != fixturePID { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return fixtureFrontmostPID() == originalFrontmostPID
    }

    private static func waitForFrontmostPID(
        _ expectedPID: pid_t,
        originalFrontmostPID: pid_t?,
        timeout: TimeInterval = 2
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let currentPID = fixtureFrontmostPID()
            if currentPID == expectedPID { return true }
            if let currentPID, currentPID != originalFrontmostPID { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return fixtureFrontmostPID() == expectedPID
    }

    private static func waitForReadiness(_ token: String, pid: pid_t, from pipe: Pipe) throws {
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        let expected = Data("\(token):\(pid)\n".utf8)
        var collected = Data()
        let deadline = Date().addingTimeInterval(10)
        var buffer = [UInt8](repeating: 0, count: 1024)

        while Date() < deadline {
            var descriptorState = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let remainingMilliseconds = max(1, Int32(min(250, deadline.timeIntervalSinceNow * 1_000)))
            let pollResult = poll(&descriptorState, 1, remainingMilliseconds)
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw FixtureFailure("Could not wait for the fixture readiness pipe (errno \(errno)).")
            }
            if pollResult == 0 { continue }
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw FixtureFailure("Could not read the fixture readiness pipe (errno \(errno)).")
            }
            if count == 0 { break }
            collected.append(contentsOf: buffer.prefix(count))
            if collected.range(of: expected) != nil { return }
        }
        throw FixtureFailure("The fixture child did not report readiness for its own PID \(pid).")
    }
}

private final class FixtureMCPClient {
    private static let maximumResponseBytes = 256 * 1024

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var bufferedOutput = Data()
    private var requestID = 0
    private var stopped = false

    init(serverExecutableURL: URL) throws {
        process.executableURL = serverExecutableURL.standardizedFileURL
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        guard process.isRunning, process.processIdentifier > 1 else {
            throw FixtureFailure("The MacControl MCP server did not start as a verifiable process.")
        }

        do {
            let initialized = try request("initialize", params: ["protocolVersion": "2025-11-25"])
            guard initialized["result"] is [String: Any] else {
                throw FixtureFailure("The MacControl MCP server did not complete its read-only initialize handshake.")
            }
            try notifyInitialized()
        } catch {
            stopAfterInitializationFailure()
            throw error
        }
    }

    deinit {
        stopAfterInitializationFailure()
    }

    func preflight() throws -> FixtureMCPPreflight {
        let result = try callTool("mac_status", arguments: [:])
        guard result["isError"] as? Bool != true,
              let status = result["structuredContent"] as? [String: Any],
              let accessibility = status["accessibility"] as? Bool,
              let screenLocked = status["screen_locked"] as? Bool,
              let curtainState = status["curtain_state"] as? String else {
            throw FixtureFailure("The MacControl status did not prove Accessibility, unlock, and curtain state.")
        }
        if status["desktop_session_available"] as? Bool == false {
            return .desktopSessionMissing
        }
        guard !screenLocked, curtainState == "off" else {
            return .desktopUnavailable
        }
        guard accessibility else {
            return .serverAccessibilityUnavailable
        }
        return .ready
    }

    func assertReadOnlyMenuResolution(for fixture: FixtureProcess) throws {
        guard let appName = NSRunningApplication(processIdentifier: fixture.pid)?.localizedName,
              !appName.isEmpty else {
            throw FixtureFailure("The synthetic menu fixture has no unique running-app name for mac_menu_resolve.")
        }
        if fixture.mode == .foregroundReadOnly, fixtureFrontmostPID() != fixture.pid {
            throw FixtureFailure("The foreground read-only menu fixture must remain frontmost before mac_menu_resolve.")
        }
        let result = try callTool("mac_menu_resolve", arguments: [
            "app": appName,
            "path": ["File", "Export"],
            "open_submenus": false,
            "press_target": false
        ])
        guard result["isError"] as? Bool != true,
              let resolved = result["structuredContent"] as? [String: Any],
              let resolvedPID = (resolved["pid"] as? NSNumber)?.int32Value,
              let entries = resolved["path"] as? [[String: Any]] else {
            throw FixtureFailure("mac_menu_resolve did not return a successful structured result for the synthetic fixture.")
        }

        let components = entries.compactMap { $0["component"] as? String }
        let roles = entries.compactMap { $0["role"] as? String }
        let refs = entries.compactMap { $0["ref"] as? String }
        let targetRef = resolved["target_ref"] as? String
        let snapshot = resolved["snapshot"] as? String
        guard resolvedPID == fixture.pid,
              resolved["complete"] as? Bool == true,
              components == ["File", "Export"],
              roles == ["AXMenuBarItem", "AXMenuItem"],
              refs.count == 2,
              refs.count == entries.count,
              refs.allSatisfy({ !$0.isEmpty }),
              Set(refs).count == refs.count,
              refs.last == targetRef,
              targetRef?.isEmpty == false,
              snapshot?.isEmpty == false,
              resolved["target_role"] as? String == "AXMenuItem",
              resolved["open_submenus"] as? Bool == false,
              resolved["press_target"] as? Bool == false,
              (resolved["submenu_press_attempts"] as? [String])?.isEmpty == true,
              (resolved["submenu_press_acknowledged"] as? [String])?.isEmpty == true,
              resolved["target_press_attempted"] as? Bool == false,
              resolved["target_press_acknowledged"] as? Bool == false,
              resolved["final_leaf_activated"] as? Bool == false else {
            throw FixtureFailure("mac_menu_resolve did not preserve the exact synthetic PID/path or read-only result contract.")
        }
        if fixture.mode == .foregroundReadOnly, fixtureFrontmostPID() != fixture.pid {
            throw FixtureFailure("The read-only mac_menu_resolve route changed the foreground app.")
        }
        print("mac_menu_resolve MCP path matched the synthetic PID and File → Export without an AXPress.")
    }

    func assertSyntheticMenuMutations(for fixture: FixtureProcess) throws {
        guard fixture.mode == .mutation,
              let appName = NSRunningApplication(processIdentifier: fixture.pid)?.localizedName,
              !appName.isEmpty,
              fixtureFrontmostPID() == fixture.pid else {
            throw FixtureFailure("The mutation case requires its named synthetic receiver to remain frontmost.")
        }

        let path = ["File", "More", "Recent"]
        let submenuResult = try callTool("mac_menu_resolve", arguments: [
            "app": appName,
            "path": path,
            "open_submenus": true
        ])
        guard submenuResult["isError"] as? Bool != true,
              let submenu = submenuResult["structuredContent"] as? [String: Any],
              (submenu["pid"] as? NSNumber)?.int32Value == fixture.pid,
              submenu["complete"] as? Bool == true,
              (submenu["path"] as? [[String: Any]])?.compactMap({ $0["component"] as? String }) == path,
              (submenu["path"] as? [[String: Any]])?.compactMap({ $0["role"] as? String })
                == ["AXMenuBarItem", "AXMenuItem", "AXMenuItem"],
              submenu["open_submenus"] as? Bool == true,
              submenu["press_target"] as? Bool == false,
              submenu["submenu_press_attempts"] as? [String] == ["File", "More"],
              submenu["submenu_press_acknowledged"] as? [String] == ["File", "More"],
              submenu["target_press_attempted"] as? Bool == false,
              submenu["target_press_acknowledged"] as? Bool == false,
              submenu["final_leaf_activated"] as? Bool == false else {
            throw FixtureFailure("The opt-in MCP submenu case did not report the exact path and only its two selected intermediate presses.")
        }
        try fixture.waitForActionReceipts(["submenu:File", "submenu:More"])
        print("Synthetic MCP submenu case acknowledged File and More once each; Recent was not pressed.")

        let pressResult = try callTool("mac_menu_resolve", arguments: [
            "app": appName,
            "path": path,
            "press_target": true
        ])
        guard pressResult["isError"] as? Bool == true else {
            throw FixtureFailure("The receiver closed its focused window, but mac_menu_resolve did not report an unknown outcome.")
        }
        let failure = try errorPayload(from: pressResult)
        guard failure["code"] as? String == "OUTCOME_UNKNOWN",
              failure["delivered"] as? String == "unknown",
              failure["retry"] as? String == "check",
              failure["target_press_attempted"] as? Bool == true,
              failure["target_press_acknowledged"] as? Bool == true,
              failure["final_leaf_activated"] as? Bool == false else {
            throw FixtureFailure("The leaf case did not preserve attempt/ack evidence with OUTCOME_UNKNOWN.")
        }
        try fixture.waitForActionReceipts(["submenu:File", "submenu:More", "leaf:Recent"])
        print("Synthetic MCP leaf case recorded one Recent effect; its acknowledged result remained OUTCOME_UNKNOWN and was not retried.")
    }

    private func errorPayload(from result: [String: Any]) throws -> [String: Any] {
        guard let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String,
              let data = text.data(using: .utf8),
              let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let failure = envelope["error"] as? [String: Any] else {
            throw FixtureFailure("mac_menu_resolve returned no parseable structured error evidence.")
        }
        return failure
    }

    func stopAndVerify() throws {
        guard !stopped else { return }
        stopped = true
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        output.fileHandleForReading.closeFile()
        guard !process.isRunning, process.terminationStatus == 0 else {
            throw FixtureFailure("The MacControl MCP server was not reaped cleanly after stdin closed.")
        }
    }

    private func callTool(_ name: String, arguments: [String: Any]) throws -> [String: Any] {
        let response = try request("tools/call", params: ["name": name, "arguments": arguments])
        guard let result = response["result"] as? [String: Any] else {
            throw FixtureFailure("The MacControl MCP server did not return a tool result.")
        }
        return result
    }

    private func notifyInitialized() throws {
        let notification: [String: Any] = [
            "jsonrpc": "2.0",
            "method": "notifications/initialized"
        ]
        try writeLine(notification)
    }

    private func request(_ method: String, params: [String: Any]) throws -> [String: Any] {
        requestID += 1
        let requestID = self.requestID
        try writeLine([
            "jsonrpc": "2.0",
            "id": requestID,
            "method": method,
            "params": params
        ])
        let responseData = try readLine()
        guard let response = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              (response["id"] as? NSNumber)?.intValue == requestID else {
            throw FixtureFailure("The MacControl MCP server returned a malformed or mismatched JSON-RPC response.")
        }
        guard response["error"] == nil else {
            throw FixtureFailure("The MacControl MCP server returned a JSON-RPC error during the read-only fixture test.")
        }
        return response
    }

    private func writeLine(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        var line = data
        line.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: line)
    }

    private func readLine() throws -> Data {
        let descriptor = output.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let newline = bufferedOutput.firstIndex(of: 0x0A) {
                let line = Data(bufferedOutput[..<newline])
                bufferedOutput.removeSubrange(bufferedOutput.startIndex...newline)
                return line
            }
            var descriptorState = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let remainingMilliseconds = max(1, Int32(min(250, deadline.timeIntervalSinceNow * 1_000)))
            let pollResult = poll(&descriptorState, 1, remainingMilliseconds)
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw FixtureFailure("Could not wait for the MacControl MCP response pipe (errno \(errno)).")
            }
            if pollResult == 0 { continue }

            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw FixtureFailure("Could not read the MacControl MCP response pipe (errno \(errno)).")
            }
            guard count > 0 else {
                throw FixtureFailure("The MacControl MCP server exited before returning a response.")
            }
            bufferedOutput.append(contentsOf: buffer.prefix(count))
            guard bufferedOutput.count <= Self.maximumResponseBytes else {
                throw FixtureFailure("The MacControl MCP response exceeded the fixture's bounded read size.")
            }
        }
        throw FixtureFailure("The MacControl MCP server did not respond within the fixture deadline.")
    }

    private func stopAfterInitializationFailure() {
        guard !stopped else { return }
        stopped = true
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? output.fileHandleForReading.close()
    }
}

private enum FixtureMCPPreflight {
    case ready
    case serverAccessibilityUnavailable
    case desktopUnavailable
    case desktopSessionMissing
}

private final class FixtureLeafActionReceiver: NSObject {
    private let readinessToken: String
    weak var window: NSWindow?

    init(readinessToken: String) {
        self.readinessToken = readinessToken
    }

    func install(on item: NSMenuItem) {
        item.target = self
        item.action = #selector(selectRecent(_:))
    }

    @objc private func selectRecent(_ item: NSMenuItem) {
        emitFixtureAction("leaf:Recent", token: readinessToken)
        // Closing only the synthetic receiver window makes the post-AXPress
        // focused-window check fail after the action has been acknowledged.
        window?.close()
    }
}

private final class FixtureMenuMutationState: NSObject, NSMenuDelegate {
    let mainMenu = NSMenu(title: "Synthetic Mutation Menu")
    let fileMenu = NSMenu(title: "File")
    let moreMenu = NSMenu(title: "More")

    private let readinessToken: String
    private let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
    private let moreItem = NSMenuItem(title: "More", action: nil, keyEquivalent: "")
    private let recentItem = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
    private let leafReceiver: FixtureLeafActionReceiver

    init(readinessToken: String) {
        self.readinessToken = readinessToken
        self.leafReceiver = FixtureLeafActionReceiver(readinessToken: readinessToken)
        super.init()

        fileItem.submenu = fileMenu
        moreItem.submenu = moreMenu
        fileMenu.delegate = self
        moreMenu.delegate = self
        leafReceiver.install(on: recentItem)
        mainMenu.addItem(fileItem)
    }

    func attach(window: NSWindow) {
        leafReceiver.window = window
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === fileMenu {
            if fileMenu.items.isEmpty { fileMenu.addItem(moreItem) }
            emitFixtureAction("submenu:File", token: readinessToken)
        } else if menu === moreMenu {
            if moreMenu.items.isEmpty { moreMenu.addItem(recentItem) }
            emitFixtureAction("submenu:More", token: readinessToken)
        }
    }
}

private func emitFixtureAction(_ action: String, token: String) {
    let line = "MENU_ACTION:\(token):\(action)\n"
    FileHandle.standardOutput.write(Data(line.utf8))
}

@main
private struct MenuPathAXIntegration {
    private static let fixtureIdleEnvironmentVariable = "MACCONTROL_MENU_PATH_AX_USER_IDLE"
    private static let mutationOptInEnvironmentVariable = "MACCONTROL_RUN_MENU_PATH_AX_MUTATION_INTEGRATION"
    private static let mutationIdleEnvironmentVariable = "MACCONTROL_MENU_PATH_AX_MUTATION_USER_IDLE"

    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.count >= 3, arguments[0] == "--menu-path-fixture-child" {
            runFixtureChild(modeName: arguments[1], readinessToken: arguments[2])
            return
        }

        do {
            guard ProcessInfo.processInfo.environment[fixtureIdleEnvironmentVariable] == "1" else {
                throw FixtureFailure("Normal menu fixture execution requires explicit local user-idle attestation.")
            }
            var serverExecutableURL: URL?
            var includeMenuMutationCases = false
            var argumentIndex = 0
            while argumentIndex < arguments.count {
                switch arguments[argumentIndex] {
                case "--mac-control-server":
                    guard argumentIndex + 1 < arguments.count, serverExecutableURL == nil else {
                        throw FixtureFailure("--mac-control-server must be followed by one executable path.")
                    }
                    let serverURL = URL(fileURLWithPath: arguments[argumentIndex + 1]).standardizedFileURL
                    guard FileManager.default.isExecutableFile(atPath: serverURL.path) else {
                        throw FixtureFailure("The supplied MacControl MCP server binary is not executable.")
                    }
                    serverExecutableURL = serverURL
                    argumentIndex += 2
                case "--include-menu-mutation-cases":
                    guard !includeMenuMutationCases else {
                        throw FixtureFailure("--include-menu-mutation-cases may be supplied only once.")
                    }
                    includeMenuMutationCases = true
                    argumentIndex += 1
                default:
                    throw FixtureFailure("Unexpected MenuPathAXIntegration argument: \(arguments[argumentIndex]).")
                }
            }

            if includeMenuMutationCases {
                let environment = ProcessInfo.processInfo.environment
                guard environment[fixtureIdleEnvironmentVariable] == "1",
                      environment[mutationOptInEnvironmentVariable] == "1",
                      environment[mutationIdleEnvironmentVariable] == "1",
                      serverExecutableURL != nil else {
                    throw FixtureFailure("Synthetic menu mutation cases require explicit fixture and mutation idle attestations, mutation opt-in, and the local MCP server.")
                }
            }
            try runReadOnlyIntegrationChecks(serverExecutableURL: serverExecutableURL,
                                             includeMenuMutationCases: includeMenuMutationCases)
            print("MenuPathAXIntegration passed")
        } catch {
            fputs("MenuPathAXIntegration failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func runReadOnlyIntegrationChecks(serverExecutableURL: URL?,
                                                     includeMenuMutationCases: Bool) throws {
        let originalFrontmostPID = fixtureFrontmostPID()

        if let serverExecutableURL {
            try withMCPServer(serverExecutableURL) { mcpClient in
                switch try mcpClient.preflight() {
                case .ready:
                    if AXIsProcessTrusted() {
                        try runSyntheticResolverChecks(originalFrontmostPID: originalFrontmostPID,
                                                       mcpClient: mcpClient)
                    } else {
                        print("Direct AX resolver checks skipped: the fixture runner process lacks Accessibility trust; no permission prompt or setting change was requested.")
                    }
                    try runForegroundReadOnlyMCPCheck(originalFrontmostPID: originalFrontmostPID,
                                                       mcpClient: mcpClient)
                    if includeMenuMutationCases {
                        try runSyntheticMenuMutationChecks(originalFrontmostPID: originalFrontmostPID,
                                                           mcpClient: mcpClient)
                    }
                case .serverAccessibilityUnavailable:
                    throw FixtureFailure("Accessibility permission is not available; no permission prompt or setting change was requested.")
                case .desktopSessionMissing:
                    throw FixtureFailure("This server process cannot reach the macOS desktop session; no fixture child or menu action was started.")
                case .desktopUnavailable:
                    throw FixtureFailure("The local desktop is locked or the Screen Curtain is not off; no fixture child or menu action was started.")
                }
            }
        } else {
            guard !includeMenuMutationCases else {
                throw FixtureFailure("Synthetic menu mutation cases require the local MacControl MCP server.")
            }
            guard AXIsProcessTrusted() else {
                throw FixtureFailure("Accessibility permission is not available; no permission prompt or setting change was requested.")
            }
            print("MCP E2E skipped: no sibling mac-control-mcp binary was supplied; direct synthetic AX resolver checks will still run.")
            try runSyntheticResolverChecks(originalFrontmostPID: originalFrontmostPID, mcpClient: nil)
        }
    }

    private static func withMCPServer(_ executableURL: URL,
                                      body: (FixtureMCPClient) throws -> Void) throws {
        let client = try FixtureMCPClient(serverExecutableURL: executableURL)
        var bodyFailure: Error?
        do {
            try body(client)
        } catch {
            bodyFailure = error
        }
        do {
            try client.stopAndVerify()
        } catch {
            if let bodyFailure {
                throw FixtureFailure("\(bodyFailure); MacControl MCP server cleanup also failed: \(error)")
            }
            throw error
        }
        if let bodyFailure { throw bodyFailure }
    }

    private static func runSyntheticResolverChecks(originalFrontmostPID: pid_t?,
                                                    mcpClient: FixtureMCPClient?) throws {
        try withFixture(.standard, originalFrontmostPID: originalFrontmostPID) { fixture in
            let menuBar = try menuBarElement(for: fixture.pid)
            let resolver = MenuPathResolver(limits: MenuPathLimits(
                maximumDepth: 8,
                maximumChildrenPerNode: 64,
                maximumTotalNodes: 192,
                timeoutNanoseconds: 5_000_000_000
            ))
            let reader = FixtureAXReader(expectedPID: fixture.pid)

            let exportResult = resolver.resolve(["File", "Export"], from: menuBar,
                                                using: reader, isCancelled: { false })
            switch exportResult {
            case .success(let exportPath):
                guard exportPath.steps.map(\.component) == ["File", "Export"],
                      exportPath.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem"],
                      exportPath.identities.count == 2,
                      Set(exportPath.identities).count == exportPath.identities.count else {
                    throw FixtureFailure("The real AXMenuBar → AXMenuBarItem → AXMenu → AXMenuItem path File → Export resolved to the wrong items.")
                }
                if let mcpClient {
                    try mcpClient.assertReadOnlyMenuResolution(for: fixture)
                }
                print("The inactive fixture exposed the complete read-only File → Export path.")
            case .failure(let failure) where failure.issue == .noMatch || failure.issue == .childrenIncomplete:
                print("MCP E2E skipped: the inactive fixture exposed AXMenuBar but not its closed File submenu; no production assertion or menu action was attempted.")
            case .failure:
                throw FixtureFailure("The inactive fixture's menu resolver returned an unexpected result: \(describe(exportResult)).")
            }

            let nestedResult = resolver.resolve(["File", "More", "Recent"], from: menuBar,
                                                 using: reader, isCancelled: { false })
            switch nestedResult {
            case .success(let nestedPath):
                guard nestedPath.steps.map(\.component) == ["File", "More", "Recent"],
                      nestedPath.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem", "AXMenuItem"],
                      nestedPath.identities.count == 3,
                      Set(nestedPath.identities).count == nestedPath.identities.count else {
                    throw FixtureFailure("The exposed nested submenu resolved to the wrong AX item.")
                }
                print("Nested submenu was exposed in AX and resolved through direct children.")
            case .failure(let failure) where failure.issue == .noMatch || failure.issue == .childrenIncomplete:
                print("Nested submenu was not exposed in AX; the resolver failed closed.")
            case .failure(let failure):
                throw FixtureFailure("Nested submenu produced an unexpected resolver state: \(failure.issue).")
            }
            try assertForegroundUnchanged(originalFrontmostPID, fixturePID: fixture.pid)
        }

        try withFixture(.duplicate, originalFrontmostPID: originalFrontmostPID) { fixture in
            let menuBar = try menuBarElement(for: fixture.pid)
            let result = MenuPathResolver().resolve(["File", "Save"], from: menuBar,
                                                     using: FixtureAXReader(expectedPID: fixture.pid),
                                                     isCancelled: { false })
            guard case .failure(let failure) = result,
                  failure.issue == .ambiguousMatch(count: 2)
                    || failure.issue == .noMatch
                    || failure.issue == .childrenIncomplete else {
                throw FixtureFailure("Duplicate AXMenuItem titles must return an ambiguity failure, got \(describe(result)).")
            }
            if failure.issue != .ambiguousMatch(count: 2) {
                print("The inactive fixture did not expose the closed duplicate-label submenu; ambiguity was not asserted.")
            }
            try assertForegroundUnchanged(originalFrontmostPID, fixturePID: fixture.pid)
        }

        try withFixture(.hidden, originalFrontmostPID: originalFrontmostPID) { fixture in
            let menuBar = try menuBarElement(for: fixture.pid)
            let result = MenuPathResolver().resolve(["File", "Export"], from: menuBar,
                                                     using: FixtureAXReader(expectedPID: fixture.pid),
                                                     isCancelled: { false })
            guard case .failure(let failure) = result,
                  failure.issue == .noMatch || failure.issue == .childrenIncomplete else {
                throw FixtureFailure("A submenu absent from AX must fail closed, got \(describe(result)).")
            }
            try assertForegroundUnchanged(originalFrontmostPID, fixturePID: fixture.pid)
        }
    }

    private static func runSyntheticMenuMutationChecks(originalFrontmostPID: pid_t?,
                                                       mcpClient: FixtureMCPClient) throws {
        try withFixture(.mutation, originalFrontmostPID: originalFrontmostPID) { fixture in
            try mcpClient.assertSyntheticMenuMutations(for: fixture)
        }
    }

    private static func runForegroundReadOnlyMCPCheck(originalFrontmostPID: pid_t?,
                                                      mcpClient: FixtureMCPClient) throws {
        try withFixture(.foregroundReadOnly, originalFrontmostPID: originalFrontmostPID) { fixture in
            try mcpClient.assertReadOnlyMenuResolution(for: fixture)
            print("Foreground read-only MCP integration resolved File → Export with no submenu or target action attempts.")
        }
    }

    private static func withFixture(_ mode: FixtureMode,
                                    originalFrontmostPID: pid_t?,
                                    body: (FixtureProcess) throws -> Void) throws {
        let fixture = try FixtureProcess(mode: mode, originalFrontmostPID: originalFrontmostPID)
        var bodyFailure: Error?
        do {
            try body(fixture)
        } catch {
            bodyFailure = error
        }

        do {
            try fixture.stopAndVerify()
        } catch {
            if let bodyFailure {
                throw FixtureFailure("\(bodyFailure); fixture cleanup also failed: \(error)")
            }
            throw error
        }
        if let bodyFailure { throw bodyFailure }
    }

    private static func menuBarElement(for pid: pid_t) throws -> AXUIElement {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 1)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(application, kAXMenuBarAttribute as CFString, &value)
        guard error == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw FixtureFailure("The fixture app did not expose AXMenuBar (AXError \(error.rawValue)).")
        }
        let menuBar = value as! AXUIElement
        var ownerPID: pid_t = 0
        guard AXUIElementGetPid(menuBar, &ownerPID) == .success, ownerPID == pid else {
            throw FixtureFailure("The returned AXMenuBar did not belong to the fixture child PID.")
        }
        return menuBar
    }

    private static func runFixtureChild(modeName: String, readinessToken: String) {
        guard let mode = FixtureMode(rawValue: modeName) else {
            fputs("Unknown fixture mode.\n", stderr)
            exit(2)
        }
        let environment = ProcessInfo.processInfo.environment
        guard environment[fixtureIdleEnvironmentVariable] == "1" else {
            fputs("Normal menu fixture child requires explicit local user-idle attestation.\n", stderr)
            exit(2)
        }
        if mode == .mutation && (
            environment[mutationOptInEnvironmentVariable] != "1" ||
            environment[mutationIdleEnvironmentVariable] != "1"
        ) {
            fputs("Synthetic menu mutation child requires its separate explicit idle opt-in.\n", stderr)
            exit(2)
        }
        let application = NSApplication.shared
        let activationPolicy: NSApplication.ActivationPolicy = .regular
        guard application.activationPolicy() == activationPolicy ||
              application.setActivationPolicy(activationPolicy) else {
            fputs("Could not register the AppKit menu fixture.\n", stderr)
            exit(2)
        }

        let mutationState: FixtureMenuMutationState?
        let mutationWindow: NSWindow?
        if mode == .mutation {
            let state = FixtureMenuMutationState(readinessToken: readinessToken)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "Synthetic Menu Receiver"
            window.center()
            state.attach(window: window)
            application.mainMenu = state.mainMenu
            application.finishLaunching()
            application.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            mutationState = state
            mutationWindow = window
        } else if mode == .foregroundReadOnly {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 140),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "Synthetic Read-Only Menu Fixture"
            window.center()
            application.mainMenu = makeMenu(for: .standard)
            application.finishLaunching()
            application.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            guard window.isVisible else {
                fputs("The foreground read-only fixture window did not become visible.\n", stderr)
                exit(2)
            }
            mutationState = nil
            mutationWindow = window
        } else {
            application.mainMenu = makeMenu(for: mode)
            application.finishLaunching()
            guard application.windows.isEmpty else {
                fputs("The read-only menu fixture unexpectedly created a window.\n", stderr)
                exit(2)
            }
            mutationState = nil
            mutationWindow = nil
        }

        let readyLine = "\(readinessToken):\(getpid())\n"
        FileHandle.standardOutput.write(Data(readyLine.utf8))
        while true {
            _ = mutationState
            _ = mutationWindow
            _ = CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
    }

    private static func makeMenu(for mode: FixtureMode) -> NSMenu {
        let mainMenu = NSMenu(title: "Main")
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        mainMenu.addItem(fileItem)

        guard mode != .hidden else { return mainMenu }
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu

        switch mode {
        case .standard, .foregroundReadOnly:
            fileMenu.addItem(NSMenuItem(title: "Export", action: nil, keyEquivalent: ""))
            let moreItem = NSMenuItem(title: "More", action: nil, keyEquivalent: "")
            let moreMenu = NSMenu(title: "More")
            moreMenu.addItem(NSMenuItem(title: "Recent", action: nil, keyEquivalent: ""))
            moreItem.submenu = moreMenu
            fileMenu.addItem(moreItem)
        case .duplicate:
            fileMenu.addItem(NSMenuItem(title: "Save", action: nil, keyEquivalent: ""))
            fileMenu.addItem(NSMenuItem(title: "Save", action: nil, keyEquivalent: ""))
        case .hidden:
            break
        case .mutation:
            break
        }
        return mainMenu
    }

    private static func assertForegroundUnchanged(_ expectedPID: pid_t?, fixturePID: pid_t) throws {
        guard fixtureFrontmostPID() == expectedPID,
              fixtureFrontmostPID() != fixturePID else {
            throw FixtureFailure("The read-only AX resolver changed the foreground app or activated the fixture.")
        }
    }

    private static func describe<T, Identity: Hashable>(
        _ result: Result<MenuPathResolvedPath<T, Identity>, MenuPathResolutionFailure<Identity>>
    ) -> String {
        switch result {
        case .success(let path):
            return "resolved \(path.steps.map(\.component).joined(separator: " → "))"
        case .failure(let failure):
            return "\(failure.issue) at path index \(failure.stepIndex)"
        }
    }
}

private func fixtureFrontmostPID() -> pid_t? {
    NSWorkspace.shared.frontmostApplication?.processIdentifier
}

private func fixturePIDIsAlive(_ pid: pid_t) -> Bool {
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}
