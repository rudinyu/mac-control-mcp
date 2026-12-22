import CoreGraphics
import Darwin
import Foundation

@main
private struct OperationPromptTests {
    static func main() throws {
        if CommandLine.arguments.count == 6, CommandLine.arguments[1] == "--reserve-prompt" {
            try runReservationChild(arguments: CommandLine.arguments)
            return
        }
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--prune-prompt-records" {
            try runPromptRegistryReaperChild(arguments: CommandLine.arguments)
            return
        }
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--hold-prompt-lock" {
            try runRegistryLockHolderChild(arguments: CommandLine.arguments)
            return
        }
        testClientNameSanitizationAndFallback()
        testPresentationContextAndCapturePolicy()
        testCompactLayoutAndStacking()
        testTransientVisibilityPolicy()
        try testDiagnosticsPromptRequiresExactOptIn()
        try testOverviewAggregatesHelpersFromNeutralRuntime()
        try testOverviewBoundsEntriesAndLeavesExpiredRecordsUntouched()
        try testOverviewUsesUnavailableForMissingOrCorruptRegistry()
        try testOverviewBusyRegistryLockIsUnavailable()
        testOverviewPresentationContainsOnlyDisplayMetadata()
        try testConcurrentProcessReservationAndRetirement()
        try testFailedPresentationRetiresReservation()
        try testReaperSkipsBusyRegistryLock()
        try testExpiredRecordsAndSymlinkRejection()
        print("OperationPromptTests: all checks passed")
    }

    private static func testClientNameSanitizationAndFallback() {
        let cleaned = OperationPromptPresentationPolicy.sanitizedName(
            "  Codex\n\u{0000} desktop\t ", fallback: "Unknown")
        check(cleaned == "Codex desktop", "control characters are stripped before display")
        check(OperationPromptPresentationPolicy.sanitizedName(" \n\t", fallback: "Fallback") == "Fallback",
              "empty names use a localized fallback")
        let longName = String(repeating: "A", count: 100)
        check(OperationPromptPresentationPolicy.sanitizedName(longName, fallback: "Fallback").count == 64,
              "display name length is capped")
        check(OperationPromptPresentationPolicy.clientName(
            initializeParams: ["clientInfo": ["name": "Agent\u{0007} One"]], fallback: "Fallback") == "Agent One",
              "initialize clientInfo.name is treated as untrusted display text")
    }

    private static func testPresentationContextAndCapturePolicy() {
        let background = OperationPromptPresentationPolicy.context(
            toolName: "mac_mouse", arguments: ["app": "Safari", "background": true],
            clientName: "Codex", targetApp: "Safari")
        check(background == OperationPromptContext(clientName: "Codex", targetApp: "Safari", location: .background),
              "background prompt shows only client, target app, and coarse location")
        let defaultComputerUse = OperationPromptPresentationPolicy.context(
            toolName: "mac_computer_use", arguments: ["app": "Safari"], clientName: "Codex",
            targetApp: "Safari")
        check(defaultComputerUse?.location == .background,
              "computer-use prompt matches its default background mode")
        let defaultLaunch = OperationPromptPresentationPolicy.context(
            toolName: "mac_launch_app", arguments: ["bundle_id": "com.example.Fixture"],
            clientName: "Codex", targetApp: "Fixture App")
        check(defaultLaunch?.location == .background,
              "app launch prompt matches its default background launch")
        let foregroundLaunch = OperationPromptPresentationPolicy.context(
            toolName: "mac_launch_app", arguments: ["bundle_id": "com.example.Fixture", "background": false],
            clientName: "Codex", targetApp: "Fixture App")
        check(foregroundLaunch?.location == .desktop,
              "explicit foreground launch overrides its background default")
        let namedAXAction = OperationPromptPresentationPolicy.context(
            toolName: "mac_ax_action", arguments: ["app": "Fixture App", "action": "press"],
            clientName: "Codex", targetApp: "Fixture App")
        check(namedAXAction?.location == .background,
              "app-named AX actions default to the background route")
        let unnamedAXAction = OperationPromptPresentationPolicy.context(
            toolName: "mac_ax_action", arguments: ["action": "press"],
            clientName: "Codex", targetApp: "Fixture App")
        check(unnamedAXAction?.location == .desktop,
              "AX action without app defaults to foreground")
        let dialogInspect = OperationPromptPresentationPolicy.context(
            toolName: "mac_dialog_inspect",
            arguments: ["app": "Fixture App", "owner_window_ref": "k3f9q2.1"],
            clientName: "Codex", targetApp: "Fixture App")
        check(dialogInspect == OperationPromptContext(clientName: "Codex", targetApp: "Fixture App", location: .desktop),
              "a valid owner-bound dialog inspection still receives its existing visible operation prompt")
        for action in ["focus", "raise"] {
            let deliberateAXAction = OperationPromptPresentationPolicy.context(
                toolName: "mac_ax_action", arguments: ["app": "Fixture App", "action": action],
                clientName: "Codex", targetApp: "Fixture App")
            check(deliberateAXAction?.location == .desktop,
                  "AX \(action) prompt matches its deliberate foreground default")
        }
        let desktop = OperationPromptPresentationPolicy.context(
            toolName: "mac_screenshot", arguments: ["window": "secret window title"],
            clientName: "Claude", desktopName: "Desktop")
        check(desktop == OperationPromptContext(clientName: "Claude", targetApp: "Desktop", location: .desktop),
              "window title and content are not copied into the prompt")
        check(OperationPromptPresentationPolicy.context(toolName: "mac_status", arguments: [:], clientName: "Codex") == nil,
              "status polling does not show an operation prompt")
        let referenceTarget = OperationPromptPresentationPolicy.resolvedTargetApp(
            arguments: ["ref": "k3f9q2.12", "window_title": "Private title",
                        "text": "Private chat", "file_path": "/private/secret.txt"],
            resolveExplicitTarget: { _ in nil },
            resolveReference: { $0 == "k3f9q2.12" ? "Fixture Browser" : nil },
            resolveScreenshot: { _ in nil })
        check(referenceTarget == "Fixture Browser",
              "AX reference attribution uses only its trusted resolved process name")
        let screenshotTarget = OperationPromptPresentationPolicy.resolvedTargetApp(
            arguments: ["screenshot_id": "opaque-local-token", "window": "Private window title",
                        "text": "Private chat", "file_path": "/private/secret.txt"],
            resolveExplicitTarget: { _ in nil },
            resolveReference: { _ in nil },
            resolveScreenshot: { $0 == "opaque-local-token" ? "Fixture Editor" : nil })
        check(screenshotTarget == "Fixture Editor",
              "screenshot attribution uses the local session's trusted process name")
        let unresolvedTarget = OperationPromptPresentationPolicy.resolvedTargetApp(
            arguments: ["screenshot_id": "opaque-local-token", "window_title": "Private title",
                        "text": "Private chat", "file_path": "/private/secret.txt"],
            resolveExplicitTarget: { _ in nil },
            resolveReference: { _ in nil },
            resolveScreenshot: { _ in nil })
        check(unresolvedTarget == nil
              && OperationPromptPresentationPolicy.context(
                toolName: "mac_mouse", arguments: ["screenshot_id": "opaque-local-token",
                                                    "window_title": "Private title"],
                clientName: "Codex", targetApp: unresolvedTarget)?.targetApp == "Desktop",
              "unresolved refs, tokens, titles, text, and file paths fall back to Desktop")
        check(OperationPromptWindowPolicy.ignoresMouseEvents
              && !OperationPromptWindowPolicy.canBecomeKey
              && !OperationPromptWindowPolicy.canBecomeMain
              && OperationPromptWindowPolicy.usesNonactivatingPanelStyle,
              "prompt windows pass clicks through and cannot take keyboard focus")
        let windows = [SyntheticWindow(id: 1, bundleIdentifier: OperationPromptWindowPolicy.helperBundleIdentifier),
                       SyntheticWindow(id: 2, bundleIdentifier: "com.apple.Safari"),
                       SyntheticWindow(id: 3, bundleIdentifier: OperationPromptWindowPolicy.helperBundleIdentifier)]
        let excluded = OperationPromptWindowPolicy.excludedWindows(from: windows, bundleIdentifier: \.bundleIdentifier)
        check(excluded.map(\.id) == [1, 3]
              && OperationPromptWindowPolicy.excludesCaptureWindow(
                bundleIdentifier: OperationPromptWindowPolicy.helperBundleIdentifier)
              && !OperationPromptWindowPolicy.excludesCaptureWindow(bundleIdentifier: "com.apple.Safari"),
              "display-capture policy filters only Helper windows")
    }

    private static func testCompactLayoutAndStacking() {
        let visible = CGRect(x: 100, y: 200, width: 1440, height: 900)
        let first = OperationPromptLayoutPolicy.frame(in: visible, stackIndex: 0)
        let second = OperationPromptLayoutPolicy.frame(in: visible, stackIndex: 1)
        check(first.size == CGSize(width: 280, height: 40),
              "operation prompts use a compact 280 by 40 point panel")
        check(first.maxX == visible.maxX - OperationPromptLayoutPolicy.edgeInset
              && first.maxY == visible.maxY - OperationPromptLayoutPolicy.edgeInset,
              "the first prompt sits just inside the visible screen's top-right edge")
        check(second.minX == first.minX
              && second.maxY == first.minY - OperationPromptLayoutPolicy.stackSpacing,
              "concurrent prompts stack downward without overlapping")

        let rowsPerColumn = OperationPromptLayoutPolicy.rowsPerColumn(in: visible)
        let nextColumn = OperationPromptLayoutPolicy.frame(in: visible, stackIndex: rowsPerColumn)
        check(nextColumn.minX == first.minX - first.width - OperationPromptLayoutPolicy.stackSpacing
              && nextColumn.maxY == first.maxY,
              "prompt stacks continue in a new column to the left")
        check(OperationPromptLayoutPolicy.frame(in: visible, stackIndex: -1) == first,
              "negative registry slots safely use the first stack position")

        let narrowVisible = CGRect(x: 0, y: 0, width: 300, height: 200)
        let narrowFrame = OperationPromptLayoutPolicy.frame(in: narrowVisible, stackIndex: 0)
        check(narrowFrame.maxX == narrowVisible.maxX - OperationPromptLayoutPolicy.edgeInset
              && narrowFrame.width < OperationPromptLayoutPolicy.panelSize.width
              && narrowFrame.minX >= narrowVisible.minX,
              "a narrow screen keeps the panel within its visible horizontal bounds")
    }

    private static func testTransientVisibilityPolicy() {
        let duration = OperationPromptTransientVisibilityPolicy.duration
        check(duration >= 1.5 && duration <= 2,
              "the operation prompt visibility window is brief")
        check(OperationPromptTransientVisibilityPolicy.isVisible(elapsed: duration - 0.01)
              && !OperationPromptTransientVisibilityPolicy.isVisible(elapsed: duration)
              && OperationPromptTransientVisibilityPolicy.remainingDuration(elapsed: 0.5) == duration - 0.5,
              "the operation prompt becomes hidden at its visibility deadline")
        check(!OperationPromptTransientVisibilityPolicy.isVisible(elapsed: -0.01)
              && !OperationPromptTransientVisibilityPolicy.isVisible(elapsed: .nan),
              "invalid timestamps do not keep an operation prompt visible")
    }

    private static func testDiagnosticsPromptRequiresExactOptIn() throws {
        let defaultContext = OperationPromptPresentationPolicy.context(
            toolName: "mac_diagnostics", arguments: [:], clientName: "Codex")
        check(defaultContext == nil,
              "default read-only diagnostics does not present a Helper operation prompt")

        let falseArguments = try diagnosticsArguments("false")
        check(OperationPromptPresentationPolicy.context(
            toolName: "mac_diagnostics", arguments: falseArguments, clientName: "Codex") == nil,
              "an exact JSON false diagnostics opt-in does not present a Helper operation prompt")

        for value in ["true", "0", "1", "\"false\"", "null", "[]", "{}"] {
            let arguments = try diagnosticsArguments(value)
            check(OperationPromptPresentationPolicy.context(
                toolName: "mac_diagnostics", arguments: arguments,
                clientName: "Codex", desktopName: "Desktop")
                == OperationPromptContext(clientName: "Codex", targetApp: "Desktop", location: .desktop),
                  "diagnostics value \(value) keeps its visible prompt unless it is the exact JSON false boolean")
        }
    }

    private static func diagnosticsArguments(_ probeValue: String) throws -> [String: Any] {
        let data = Data("{\"probe_browser_extensions\":\(probeValue)}".utf8)
        guard let arguments = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            fatalError("synthetic mac_diagnostics arguments were not a JSON object")
        }
        return arguments
    }

    private static func testOverviewAggregatesHelpersFromNeutralRuntime() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let helpers = [
            (UUID(), "Claude Desktop", "Fixture Browser", OperationPromptLocation.desktop, Int32(241), UInt32(501)),
            (UUID(), "Codex", "Fixture Editor", OperationPromptLocation.background, Int32(242), UInt32(502))
        ]
        for (id, client, app, location, pid, windowID) in helpers {
            let context = OperationPromptContext(clientName: client, targetApp: app, location: location)
            _ = try OperationPromptIPCStore.reserve(instanceID: id, processID: pid, context: context,
                                                    at: root, now: 100)
            try OperationPromptIPCStore.setWindowID(windowID, for: id, at: root, now: 100)
        }

        let otherAppSupport = root.appendingPathComponent(
            "Library/Application Support/OtherApp/operation-prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: otherAppSupport, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let decoyID = UUID()
        let decoy = OperationPromptRecord(
            instanceID: decoyID, processID: 243, slot: 0, windowID: 503,
            context: OperationPromptContextRecord(OperationPromptContext(
                clientName: "Other app support decoy", targetApp: "Wrong App",
                location: .background)), updatedAt: 100)
        let decoyURL = otherAppSupport.appendingPathComponent("prompt-\(decoyID.uuidString.lowercased()).json")
        try CurtainPrivateFile.writeAtomically(try JSONEncoder().encode(decoy), to: decoyURL)

        guard let runtime = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else {
            fatalError("the synthetic neutral runtime directory was not created")
        }
        let promptDirectory = runtime.appendingPathComponent("operation-prompts", isDirectory: true)
        check(runtime.lastPathComponent == "tw.com.eaman.MacControl.curtain"
              && promptDirectory.lastPathComponent == "operation-prompts",
              "overview reads through the existing app-neutral CurtainIPCStore runtime path")

        let presentation = OperationPromptOverviewPolicy.read(at: root, now: 100)
        guard case let .available(activeCount, entries, omittedCount) = presentation else {
            fatalError("a valid synthetic registry must be available")
        }
        check(activeCount == 2 && omittedCount == 0
              && entries == [
                OperationPromptOverviewEntry(clientName: "Claude Desktop", targetApp: "Fixture Browser",
                                             location: .desktop),
                OperationPromptOverviewEntry(clientName: "Codex", targetApp: "Fixture Editor",
                                             location: .background)
              ],
              "the overview aggregates multiple Helper registrations using only sanitized display context")
        check(FileManager.default.fileExists(atPath: decoyURL.path)
              && !String(describing: presentation).contains("Other app support decoy"),
              "the overview ignores and leaves another app's synthetic Application Support data untouched")
    }

    private static func testOverviewBoundsEntriesAndLeavesExpiredRecordsUntouched() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<8 {
            let id = UUID()
            _ = try OperationPromptIPCStore.reserve(
                instanceID: id, processID: Int32(300 + index),
                context: OperationPromptContext(clientName: "Client \(index)", targetApp: "Fixture \(index)",
                                                location: index.isMultiple(of: 2) ? .background : .desktop),
                at: root, now: 90)
        }
        let expiredID = UUID()
        _ = try OperationPromptIPCStore.reserve(
            instanceID: expiredID, processID: 399,
            context: OperationPromptContext(clientName: "Expired client", targetApp: "Expired app",
                                            location: .background),
            at: root, now: 50)
        let promptDirectory = try overviewPromptDirectory(at: root)
        let expiredURL = promptDirectory.appendingPathComponent("prompt-\(expiredID.uuidString.lowercased()).json")

        let presentation = OperationPromptOverviewPolicy.read(at: root, now: 111)
        guard case let .available(activeCount, entries, omittedCount) = presentation else {
            fatalError("an expired record beside valid registrations must leave the overview available")
        }
        check(activeCount == 8 && entries.count == OperationPromptOverviewPolicy.maximumVisibleEntries
              && omittedCount == 2,
              "the overview retains the exact aggregate count and bounds the displayed list")
        check(entries.first == OperationPromptOverviewEntry(clientName: "Client 0", targetApp: "Fixture 0",
                                                            location: .background)
              && entries.last == OperationPromptOverviewEntry(clientName: "Client 5", targetApp: "Fixture 5",
                                                             location: .desktop),
              "the bounded list uses deterministic sanitized display ordering")
        check(FileManager.default.fileExists(atPath: expiredURL.path),
              "the read-only overview ignores expired records without deleting registry files")

        let oversizedRoot = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: oversizedRoot) }
        let firstID = UUID()
        _ = try OperationPromptIPCStore.reserve(
            instanceID: firstID, processID: 500,
            context: OperationPromptContext(clientName: "Client 0", targetApp: "Fixture App",
                                            location: .background),
            at: oversizedRoot, now: 100)
        let oversizedDirectory = try overviewPromptDirectory(at: oversizedRoot)
        for index in 1...OperationPromptIPCStore.maximumOverviewRecordFiles {
            let id = UUID()
            let record = OperationPromptRecord(
                instanceID: id, processID: Int32(500 + index), slot: index, windowID: nil,
                context: OperationPromptContextRecord(OperationPromptContext(
                    clientName: "Client \(index)", targetApp: "Fixture App", location: .background)),
                updatedAt: 100)
            let url = oversizedDirectory.appendingPathComponent("prompt-\(id.uuidString.lowercased()).json")
            try CurtainPrivateFile.writeAtomically(try JSONEncoder().encode(record), to: url)
        }
        check(OperationPromptOverviewPolicy.read(at: oversizedRoot, now: 100) == .unavailable,
              "an oversized record directory is unavailable rather than partially counted")
    }

    private static func testOverviewUsesUnavailableForMissingOrCorruptRegistry() throws {
        let missingRoot = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: missingRoot) }
        check(OperationPromptOverviewPolicy.read(at: missingRoot, now: 100) == .unavailable,
              "a missing runtime registry is unavailable rather than a false zero")

        let corruptRoot = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: corruptRoot) }
        let id = UUID()
        _ = try OperationPromptIPCStore.reserve(
            instanceID: id, processID: 411,
            context: OperationPromptContext(clientName: "Synthetic client", targetApp: "Fixture App",
                                            location: .desktop),
            at: corruptRoot, now: 100)
        let recordURL = try overviewPromptDirectory(at: corruptRoot)
            .appendingPathComponent("prompt-\(id.uuidString.lowercased()).json")
        try CurtainPrivateFile.writeAtomically(Data("{not-json".utf8), to: recordURL)
        check(OperationPromptOverviewPolicy.read(at: corruptRoot, now: 100) == .unavailable,
              "a corrupt registry is unavailable rather than a false zero")
    }

    private static func testOverviewBusyRegistryLockIsUnavailable() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        _ = try OperationPromptIPCStore.reserve(
            instanceID: id, processID: 412,
            context: OperationPromptContext(clientName: "Synthetic client", targetApp: "Fixture App",
                                            location: .desktop),
            at: root, now: 100)
        let readyURL = root.appendingPathComponent("lock-holder-ready")
        let releaseURL = root.appendingPathComponent("release-lock-holder")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["--hold-prompt-lock", root.path, readyURL.path, releaseURL.path]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            try? Data().write(to: releaseURL)
            if child.isRunning { terminateAndWait(child) }
        }

        let readyDeadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: readyURL.path) && Date() < readyDeadline {
            if !child.isRunning { break }
            usleep(10_000)
        }
        guard FileManager.default.fileExists(atPath: readyURL.path) else {
            terminateAndWait(child)
            fatalError("the synthetic Helper did not acquire the registry lock")
        }

        let startedAt = Date()
        let presentation = OperationPromptOverviewPolicy.read(at: root, now: 100)
        let readDuration = Date().timeIntervalSince(startedAt)
        try Data().write(to: releaseURL)
        let childExited = waitForChild(child, timeout: 3)
        if !childExited { terminateAndWait(child) }

        check(presentation == .unavailable && readDuration < 1,
              "a busy Helper-owned exclusive flock makes the overview promptly unavailable")
        check(childExited && child.terminationStatus == 0,
              "the synthetic lock holder exits after its release barrier")
    }

    private static func testOverviewPresentationContainsOnlyDisplayMetadata() {
        let id = UUID(uuidString: "F0000000-0000-4000-8000-000000000001")!
        let record = OperationPromptRecord(
            instanceID: id, processID: 987_654_321, slot: 12, windowID: 765_432_109,
            context: OperationPromptContextRecord(OperationPromptContext(
                clientName: "Visible client", targetApp: "Visible app", location: .background)),
            updatedAt: 100)
        let presentation = OperationPromptOverviewPolicy.presentation(for: [record])
        guard case let .available(activeCount, entries, omittedCount) = presentation,
              let entry = entries.first else {
            fatalError("the synthetic record should produce one display entry")
        }
        let fieldNames = Mirror(reflecting: entry).children.compactMap(\.label)
        check(activeCount == 1 && omittedCount == 0
              && fieldNames == ["clientName", "targetApp", "location"]
              && !String(describing: presentation).contains(id.uuidString)
              && !String(describing: presentation).contains("987654321")
              && !String(describing: presentation).contains("765432109"),
              "the presentation model contains only client, target app, location, and aggregate counts")
        check(OperationPromptOverviewPolicy.activeOperationCount(in: presentation) == 1
              && OperationPromptOverviewPolicy.activeOperationCount(in: .unavailable) == 0,
              "the menu-bar activity indicator follows only available active-operation counts")
    }

    private static func overviewPromptDirectory(at root: URL) throws -> URL {
        guard let runtime = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else {
            throw CurtainPrivateFile.error(ENOENT, path: "synthetic neutral runtime directory")
        }
        return runtime.appendingPathComponent("operation-prompts", isDirectory: true)
    }

    private static func testConcurrentProcessReservationAndRetirement() throws {
        let root = try temporaryDirectory()
        let release = root.appendingPathComponent("release-children")
        let count = 8
        var children: [Process] = []
        var childStderr: [Pipe] = []
        defer {
            try? Data().write(to: release)
            for child in children where child.isRunning { child.terminate() }
            for child in children where child.isRunning { child.waitUntilExit() }
            try? FileManager.default.removeItem(at: root)
        }

        for index in 0..<count {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            child.arguments = ["--reserve-prompt", root.path, release.path,
                               root.appendingPathComponent("slot-\(index)").path, UUID().uuidString]
            child.standardOutput = FileHandle.nullDevice
            let stderr = Pipe()
            child.standardError = stderr
            try child.run()
            children.append(child)
            childStderr.append(stderr)
        }

        let slotFiles = (0..<count).map { root.appendingPathComponent("slot-\($0)") }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline && !slotFiles.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) {
            if children.contains(where: { !$0.isRunning }) { break }
            usleep(10_000)
        }
        guard slotFiles.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            try? Data().write(to: release)
            for child in children { child.waitUntilExit() }
            check(false, "concurrent Helper reservation failed: \(childFailureDetails(children, stderr: childStderr))")
            return
        }
        let slots = try slotFiles.map { try Int(String(contentsOf: $0, encoding: .utf8)) }
        check(Set(slots) == Set(0..<count), "atomic IPC reservation assigns distinct visible prompt slots")
        let active = try OperationPromptIPCStore.activeRecords(at: root)
        check(active.count == count && Set(active.map(\.slot)) == Set(0..<count)
              && active.allSatisfy { $0.windowID != nil },
              "each process owns a distinct registered prompt window")

        try Data().write(to: release)
        for child in children { child.waitUntilExit() }
        check(children.allSatisfy { $0.terminationStatus == 0 },
              "each Helper retires its own IPC record on completion: \(childFailureDetails(children, stderr: childStderr))")
        let cleared = try OperationPromptIPCStore.activeRecords(at: root)
        check(cleared.isEmpty,
              "all concurrent registrations clear after their Helpers return")
    }

    private static func testExpiredRecordsAndSymlinkRejection() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let expiredID = UUID()
        _ = try OperationPromptIPCStore.reserve(instanceID: expiredID, processID: getpid(),
                                                context: OperationPromptContext(clientName: "Old", targetApp: "App",
                                                                                location: .desktop),
                                                at: root, now: 10)
        try OperationPromptIPCStore.setWindowID(500, for: expiredID, at: root, now: 10)
        let activeID = UUID()
        _ = try OperationPromptIPCStore.reserve(instanceID: activeID, processID: getpid(),
                                                context: OperationPromptContext(clientName: "Current", targetApp: "App",
                                                                                location: .background),
                                                at: root, now: 90)

        guard let runtime = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else {
            fatalError("test runtime directory was not created")
        }
        let prompts = runtime.appendingPathComponent("operation-prompts", isDirectory: true)
        let expiredFile = prompts.appendingPathComponent("prompt-\(expiredID.uuidString.lowercased()).json")
        let activeFile = prompts.appendingPathComponent("prompt-\(activeID.uuidString.lowercased()).json")
        try OperationPromptIPCStore.pruneExpiredRecords(at: root, now: 100)
        check(!FileManager.default.fileExists(atPath: expiredFile.path),
              "the explicit reaper API removes a stale record without a prompt call")
        check(FileManager.default.fileExists(atPath: activeFile.path),
              "the explicit reaper API preserves an active record")
        let active = try OperationPromptIPCStore.activeRecords(at: root, now: 100)
        check(active.map(\.instanceID) == [activeID],
              "active record enumeration retains only the current Helper registration")

        let maliciousID = UUID()
        let link = prompts.appendingPathComponent("prompt-\(maliciousID.uuidString.lowercased()).json")
        let linkResult = "/dev/null".withCString { source in
            link.path.withCString { destination in symlink(source, destination) }
        }
        guard linkResult == 0 else { throw CurtainPrivateFile.error(errno, path: link.path) }
        do {
            try OperationPromptIPCStore.pruneExpiredRecords(at: root, now: 101)
            fatalError("the reaper must reject symlinked operation prompt records")
        } catch let error as NSError {
            check(error.domain == NSPOSIXErrorDomain, "reaper symlink rejection uses the private-file error path")
        }
        do {
            _ = try OperationPromptIPCStore.activeRecords(at: root, now: 101)
            fatalError("symlinked operation prompt records must be rejected")
        } catch let error as NSError {
            check(error.domain == NSPOSIXErrorDomain, "symlink rejection uses the private-file error path")
        }
    }

    private static func testFailedPresentationRetiresReservation() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        _ = try OperationPromptIPCStore.reserve(
            instanceID: id, processID: getpid(),
            context: OperationPromptContext(clientName: "Synthetic client", targetApp: "Fixture App",
                                            location: .desktop), at: root)
        do {
            try OperationPromptIPCStore.setWindowID(0, for: id, at: root)
            fatalError("invalid window registration should fail presentation setup")
        } catch {
            try OperationPromptIPCStore.retire(id, at: root)
        }
        let active = try OperationPromptIPCStore.activeRecords(at: root)
        check(active.isEmpty,
              "presentation failure cleanup retires its prior slot reservation")
    }

    private static func testReaperSkipsBusyRegistryLock() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let expiredID = UUID()
        _ = try OperationPromptIPCStore.reserve(instanceID: expiredID, processID: getpid(),
                                                context: OperationPromptContext(clientName: "Old", targetApp: "App",
                                                                                location: .desktop),
                                                at: root, now: 10)
        guard let runtime = try CurtainIPCStore.directoryURL(baseDirectory: root, create: false) else {
            fatalError("test runtime directory was not created")
        }
        let prompts = runtime.appendingPathComponent("operation-prompts", isDirectory: true)
        let expiredFile = prompts.appendingPathComponent("prompt-\(expiredID.uuidString.lowercased()).json")
        let lockFile = prompts.appendingPathComponent(".registry.lock")
        var lockDescriptor = open(lockFile.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard lockDescriptor >= 0 else { throw CurtainPrivateFile.error(errno, path: lockFile.path) }
        defer {
            if lockDescriptor >= 0 {
                _ = flock(lockDescriptor, LOCK_UN)
                _ = close(lockDescriptor)
            }
        }
        guard flock(lockDescriptor, LOCK_EX) == 0 else {
            throw CurtainPrivateFile.error(errno, path: lockFile.path)
        }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["--prune-prompt-records", root.path, "100"]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let completedWithoutBlocking = waitForChild(child, timeout: 3)
        if !completedWithoutBlocking { terminateAndWait(child) }
        let childStatus = child.terminationStatus
        let recordRemainedWhileLocked = FileManager.default.fileExists(atPath: expiredFile.path)

        _ = flock(lockDescriptor, LOCK_UN)
        _ = close(lockDescriptor)
        lockDescriptor = -1
        try OperationPromptIPCStore.pruneExpiredRecords(at: root, now: 100)
        let recordRemovedAfterUnlock = !FileManager.default.fileExists(atPath: expiredFile.path)

        check(completedWithoutBlocking && childStatus == 0,
              "a reaper tick skips a busy registry lock without blocking")
        check(recordRemainedWhileLocked,
              "a reaper tick does not remove records while another Helper owns the registry lock")
        check(recordRemovedAfterUnlock,
              "a later reaper pass removes the expired record after the lock is released")
    }

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("operation-prompt-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try CurtainPrivateFile.verifyDirectory(url, permissions: 0o700)
        return url
    }

    private static func runReservationChild(arguments: [String]) throws {
        let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let release = URL(fileURLWithPath: arguments[3])
        let result = URL(fileURLWithPath: arguments[4])
        guard let id = UUID(uuidString: arguments[5]) else {
            throw CurtainPrivateFile.error(EINVAL, path: "synthetic prompt ID")
        }
        let reservation = try OperationPromptIPCStore.reserve(
            instanceID: id, processID: getpid(),
            context: OperationPromptContext(clientName: "Synthetic client", targetApp: "Fixture App",
                                            location: .background), at: root)
        try OperationPromptIPCStore.setWindowID(UInt32(100 + reservation.slot), for: id, at: root)
        try String(reservation.slot).write(to: result, atomically: true, encoding: .utf8)
        let deadline = Date().addingTimeInterval(30)
        while !FileManager.default.fileExists(atPath: release.path), Date() < deadline { usleep(10_000) }
        guard FileManager.default.fileExists(atPath: release.path) else {
            throw CurtainPrivateFile.error(ETIMEDOUT, path: "synthetic prompt release barrier")
        }
        try OperationPromptIPCStore.retire(id, at: root)
    }

    private static func runPromptRegistryReaperChild(arguments: [String]) throws {
        let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
        guard let now = Double(arguments[3]), now.isFinite else {
            throw CurtainPrivateFile.error(EINVAL, path: "synthetic prompt reaper time")
        }
        try OperationPromptIPCStore.pruneExpiredRecords(at: root, now: now)
    }

    private static func runRegistryLockHolderChild(arguments: [String]) throws {
        let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let ready = URL(fileURLWithPath: arguments[3])
        let release = URL(fileURLWithPath: arguments[4])
        let lockURL = try overviewPromptDirectory(at: root).appendingPathComponent(".registry.lock")
        let descriptor = open(lockURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CurtainPrivateFile.error(errno, path: lockURL.path) }
        defer {
            _ = flock(descriptor, LOCK_UN)
            _ = close(descriptor)
        }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CurtainPrivateFile.error(errno, path: lockURL.path) }
        try CurtainPrivateFile.writeAtomically(Data("ready".utf8), to: ready)
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: release.path) && Date() < deadline { usleep(10_000) }
        guard FileManager.default.fileExists(atPath: release.path) else {
            throw CurtainPrivateFile.error(ETIMEDOUT, path: "synthetic overview lock release")
        }
    }

    private static func waitForChild(_ child: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while child.isRunning && Date() < deadline { usleep(10_000) }
        guard !child.isRunning else { return false }
        child.waitUntilExit()
        return true
    }

    private static func terminateAndWait(_ child: Process) {
        guard child.isRunning else {
            child.waitUntilExit()
            return
        }
        child.terminate()
        if !waitForChild(child, timeout: 1) {
            _ = kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
        }
    }

    private static func childFailureDetails(_ children: [Process], stderr: [Pipe]) -> String {
        children.enumerated().map { index, child in
            let output = stderr[index].fileHandleForReading.readDataToEndOfFile()
            let message = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "child[\(index)] status=\(child.terminationStatus) stderr=\(message)"
        }.joined(separator: "; ")
    }

    private struct SyntheticWindow {
        let id: Int
        let bundleIdentifier: String?
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError("OperationPromptTests: \(message)") }
    }
}
