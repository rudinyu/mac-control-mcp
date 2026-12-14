import AppKit
import ApplicationServices
import CoreFoundation
import Darwin
import Foundation

private enum FixtureMode: String {
    case standard
    case duplicate
    case hidden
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
            print("Background AppKit menu fixture child became ready.")
            guard fixtureFrontmostPID() == originalFrontmostPID,
                  fixtureFrontmostPID() != launchedPID else {
                throw FixtureFailure("Starting the fixture changed the foreground app; the fixture remains background-only.")
            }
        } catch {
            if launchedProcess.isRunning {
                launchedProcess.terminate()
                launchedProcess.waitUntilExit()
            }
            throw error
        }

        self.process = launchedProcess
        self.output = launchedOutput
        self.pid = launchedPID
        self.readinessToken = token
    }

    func stopAndVerify() throws {
        guard process.processIdentifier == pid else {
            throw FixtureFailure("The fixture Process no longer names the child PID it created.")
        }
        guard process.isRunning, fixturePIDIsAlive(pid) else {
            throw FixtureFailure("The fixture child exited before the parent stopped it.")
        }
        process.terminate()
        process.waitUntilExit()
        output.fileHandleForReading.closeFile()
        guard process.processIdentifier == pid, !process.isRunning, !fixturePIDIsAlive(pid) else {
            throw FixtureFailure("The fixture child PID was not confirmed exited after termination.")
        }
        guard fixtureFrontmostPID() == originalFrontmostPID else {
            throw FixtureFailure("The foreground app changed during the read-only AX fixture test.")
        }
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
        let result = try callTool("mac_menu_resolve", arguments: [
            "app": appName,
            "path": ["File", "Export"]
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
              refs.count == entries.count,
              refs.allSatisfy({ !$0.isEmpty }),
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
        print("mac_menu_resolve MCP path matched the synthetic PID and File → Export without an AXPress.")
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
}

@main
private struct MenuPathAXIntegration {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.count >= 3, arguments[0] == "--menu-path-fixture-child" {
            runFixtureChild(modeName: arguments[1], readinessToken: arguments[2])
            return
        }

        do {
            let serverExecutableURL: URL?
            if arguments.isEmpty {
                serverExecutableURL = nil
            } else if arguments.count == 2, arguments[0] == "--mac-control-server" {
                let serverURL = URL(fileURLWithPath: arguments[1]).standardizedFileURL
                guard FileManager.default.isExecutableFile(atPath: serverURL.path) else {
                    throw FixtureFailure("The supplied MacControl MCP server binary is not executable.")
                }
                serverExecutableURL = serverURL
            } else {
                throw FixtureFailure("Expected no arguments or --mac-control-server followed by its executable path.")
            }
            try runReadOnlyIntegrationChecks(serverExecutableURL: serverExecutableURL)
            print("MenuPathAXIntegration passed")
        } catch {
            fputs("MenuPathAXIntegration failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func runReadOnlyIntegrationChecks(serverExecutableURL: URL?) throws {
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
                        try runMCPOnlyCheck(originalFrontmostPID: originalFrontmostPID,
                                            mcpClient: mcpClient)
                    }
                case .serverAccessibilityUnavailable:
                    throw FixtureFailure("Accessibility permission is not available; no permission prompt or setting change was requested.")
                case .desktopUnavailable:
                    throw FixtureFailure("The local desktop is locked or the Screen Curtain is not off; no fixture child or menu action was started.")
                }
            }
        } else {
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
            guard case .success(let exportPath) = exportResult,
                  exportPath.steps.map(\.component) == ["File", "Export"],
                  exportPath.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem"],
                  exportPath.identities.count == 2,
                  Set(exportPath.identities).count == exportPath.identities.count else {
                throw FixtureFailure("The real AXMenuBar → AXMenuBarItem → AXMenu → AXMenuItem path File → Export did not resolve uniquely: \(describe(exportResult)).")
            }
            if let mcpClient {
                try mcpClient.assertReadOnlyMenuResolution(for: fixture)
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
                  failure.issue == .ambiguousMatch(count: 2) else {
                throw FixtureFailure("Duplicate AXMenuItem titles must return an ambiguity failure, got \(describe(result)).")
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

    private static func runMCPOnlyCheck(originalFrontmostPID: pid_t?,
                                        mcpClient: FixtureMCPClient) throws {
        try withFixture(.standard, originalFrontmostPID: originalFrontmostPID) { fixture in
            try mcpClient.assertReadOnlyMenuResolution(for: fixture)
            try assertForegroundUnchanged(originalFrontmostPID, fixturePID: fixture.pid)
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
        let application = NSApplication.shared
        guard application.activationPolicy() == .accessory ||
              application.setActivationPolicy(.accessory) else {
            fputs("Could not register the accessory AppKit fixture.\n", stderr)
            exit(2)
        }
        application.mainMenu = makeMenu(for: mode)
        application.finishLaunching()
        guard application.windows.isEmpty else {
            fputs("The menu fixture unexpectedly created a window.\n", stderr)
            exit(2)
        }

        let readyLine = "\(readinessToken):\(getpid())\n"
        FileHandle.standardOutput.write(Data(readyLine.utf8))
        while true {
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
        case .standard:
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
