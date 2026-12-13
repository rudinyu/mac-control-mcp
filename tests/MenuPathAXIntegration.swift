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

@main
private struct MenuPathAXIntegration {
    static func main() {
        if CommandLine.arguments.count >= 4,
           CommandLine.arguments[1] == "--menu-path-fixture-child" {
            runFixtureChild(modeName: CommandLine.arguments[2], readinessToken: CommandLine.arguments[3])
            return
        }

        do {
            try runReadOnlyIntegrationChecks()
            print("MenuPathAXIntegration passed")
        } catch {
            fputs("MenuPathAXIntegration failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func runReadOnlyIntegrationChecks() throws {
        guard AXIsProcessTrusted() else {
            throw FixtureFailure("Accessibility permission is not available; no permission prompt or setting change was requested.")
        }
        let originalFrontmostPID = fixtureFrontmostPID()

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
                  exportPath.steps.last?.component == "Export",
                  exportPath.steps.last?.role == "AXMenuItem" else {
                throw FixtureFailure("The real AXMenuBar → AXMenuBarItem → AXMenu → AXMenuItem path File → Export did not resolve uniquely: \(describe(exportResult)).")
            }

            let nestedResult = resolver.resolve(["File", "More", "Recent"], from: menuBar,
                                                 using: reader, isCancelled: { false })
            switch nestedResult {
            case .success(let nestedPath):
                guard nestedPath.steps.last?.component == "Recent",
                      nestedPath.steps.last?.role == "AXMenuItem" else {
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
        guard application.setActivationPolicy(.regular) else {
            fputs("Could not register the background AppKit fixture.\n", stderr)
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
