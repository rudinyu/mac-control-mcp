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
        try testDiagnosticsPromptRequiresExactOptIn()
        try testOverviewAggregatesHelpersFromNeutralRuntime()
        try testNoWindowRegistrationDrivesMenuBarIndicatorUntilRetired()
        try testOverviewBoundsEntriesAndLeavesExpiredRecordsUntouched()
        try testOverviewLeavesOutKilledHelpers()
        try testOverviewUsesUnavailableForMissingOrCorruptRegistry()
        try testOverviewBusyRegistryLockIsUnavailable()
        testOverviewPresentationContainsOnlyDisplayMetadata()
        try testConcurrentProcessReservationAndRetirement()
        testIndicatorTimingPolicy()
        try testRepeatedReservationReusesSlotAndReadsOlderRecords()
        try testReaperSkipsBusyRegistryLock()
        try testRegistrationGivesUpOnHeldRegistryLock()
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
              "a valid owner-bound dialog inspection still receives its operation registration")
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
                  "diagnostics value \(value) keeps its active registration unless it is the exact JSON false boolean")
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
            (UUID(), "Claude Desktop", "Fixture Browser", OperationPromptLocation.desktop, Int32(241)),
            (UUID(), "Codex", "Fixture Editor", OperationPromptLocation.background, Int32(242))
        ]
        for (id, client, app, location, pid) in helpers {
            let context = OperationPromptContext(clientName: client, targetApp: app, location: location)
            _ = try OperationPromptIPCStore.reserve(instanceID: id, processID: pid, context: context,
                                                    at: root, now: 100)
        }

        let otherAppSupport = root.appendingPathComponent(
            "Library/Application Support/OtherApp/operation-prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: otherAppSupport, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let decoyID = UUID()
        let decoy = OperationPromptRecord(
            instanceID: decoyID, processID: 243, slot: 0,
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

        let presentation = OperationPromptOverviewPolicy.read(at: root, now: 100, isProcessAlive: { _ in true })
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

    private static func testNoWindowRegistrationDrivesMenuBarIndicatorUntilRetired() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let instanceID = UUID()
        let context = OperationPromptContext(clientName: "Fixture client", targetApp: "Fixture app",
                                             location: .background)
        let reservation = try OperationPromptIPCStore.reserve(instanceID: instanceID, processID: getpid(),
                                                              context: context, at: root, now: 100)
        check(reservation.instanceID == instanceID && reservation.slot == 0,
              "a Helper registration needs only its own instance and a free slot")

        let activePresentation = OperationPromptOverviewPolicy.read(at: root, now: 100, isProcessAlive: { _ in true })
        let expectedEntry = OperationPromptOverviewEntry(clientName: "Fixture client", targetApp: "Fixture app",
                                                         location: .background)
        check(activePresentation == .available(activeCount: 1, entries: [expectedEntry], omittedCount: 0)
              && OperationPromptOverviewPolicy.activeOperationCount(in: activePresentation) == 1,
              "the menu-bar indicator counts a live no-window registration")

        try OperationPromptIPCStore.retire(instanceID, at: root)
        let retiredPresentation = OperationPromptOverviewPolicy.read(at: root, now: 100, isProcessAlive: { _ in true })
        check(retiredPresentation == .available(activeCount: 0, entries: [], omittedCount: 0)
              && OperationPromptOverviewPolicy.activeOperationCount(in: retiredPresentation) == 0,
              "retiring a no-window registration clears the menu-bar indicator")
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

        let presentation = OperationPromptOverviewPolicy.read(at: root, now: 111, isProcessAlive: { _ in true })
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
                instanceID: id, processID: Int32(500 + index), slot: index,
                context: OperationPromptContextRecord(OperationPromptContext(
                    clientName: "Client \(index)", targetApp: "Fixture App", location: .background)),
                updatedAt: 100)
            let url = oversizedDirectory.appendingPathComponent("prompt-\(id.uuidString.lowercased()).json")
            try CurtainPrivateFile.writeAtomically(try JSONEncoder().encode(record), to: url)
        }
        check(OperationPromptOverviewPolicy.read(at: oversizedRoot, now: 100, isProcessAlive: { _ in true }) == .unavailable,
              "an oversized record directory is unavailable rather than partially counted")
    }

    private static func testOverviewLeavesOutKilledHelpers() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { terminateAndWait(child) } }
        let context = OperationPromptContext(clientName: "Client", targetApp: "Fixture", location: .background)
        let killedID = UUID()
        _ = try OperationPromptIPCStore.reserve(instanceID: killedID, processID: child.processIdentifier,
                                                context: context, at: root)
        _ = try OperationPromptIPCStore.reserve(instanceID: UUID(), processID: getpid(), context: context, at: root)
        func count() -> Int { OperationPromptOverviewPolicy.activeOperationCount(in: OperationPromptOverviewPolicy.read(at: root)) }
        check(count() == 2, "running Helpers count as active operations")
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        check(count() == 1, "a killed Helper stops counting at once while the other operation stays")
        let killedURL = try overviewPromptDirectory(at: root)
            .appendingPathComponent("prompt-\(killedID.uuidString.lowercased()).json")
        check(FileManager.default.fileExists(atPath: killedURL.path),
              "the read-only overview leaves the killed Helper's file for the normal expiry")
        check(OperationPromptIPCStore.processExists(1) && !OperationPromptIPCStore.processExists(0),
              "a process owned by another user still counts as running")
    }

    private static func testOverviewUsesUnavailableForMissingOrCorruptRegistry() throws {
        let missingRoot = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: missingRoot) }
        check(OperationPromptOverviewPolicy.read(at: missingRoot, now: 100, isProcessAlive: { _ in true }) == .unavailable,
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
        check(OperationPromptOverviewPolicy.read(at: corruptRoot, now: 100, isProcessAlive: { _ in true }) == .unavailable,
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
        let presentation = OperationPromptOverviewPolicy.read(at: root, now: 100, isProcessAlive: { _ in true })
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
            instanceID: id, processID: 987_654_321, slot: 12,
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
              && !String(describing: presentation).contains("987654321"),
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
        check(Set(slots) == Set(0..<count), "atomic IPC reservation assigns distinct registration slots")
        let active = try OperationPromptIPCStore.activeRecords(at: root)
        check(active.count == count && Set(active.map(\.slot)) == Set(0..<count),
              "each process owns a distinct registration")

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

    private static func testIndicatorTimingPolicy() {
        typealias Policy = OperationPromptIndicatorPolicy
        check(Policy.minimumVisibleDuration > Policy.pollInterval,
              "a registration outlives one poll of the menu-bar indicator")
        check(Policy.remainingVisibleDuration(elapsed: 0) == Policy.minimumVisibleDuration
              && Policy.remainingVisibleDuration(elapsed: Policy.minimumVisibleDuration) == 0
              && Policy.remainingVisibleDuration(elapsed: 30) == 0
              && Policy.remainingVisibleDuration(elapsed: .nan) == Policy.minimumVisibleDuration,
              "only operations shorter than the minimum keep their registration afterwards")
        let active = OperationPromptOverviewPresentation.available(activeCount: 1, entries: [], omittedCount: 0)
        let idle = OperationPromptOverviewPresentation.available(activeCount: 0, entries: [], omittedCount: 0)
        let limit = Policy.unavailablePollsBeforeReporting
        check(Policy.presentation(current: active, polled: .unavailable,
                                  consecutiveUnavailablePolls: limit - 1) == active
              && Policy.presentation(current: active, polled: .unavailable,
                                     consecutiveUnavailablePolls: limit) == .unavailable,
              "a briefly busy registry keeps the indicator, and a persistent failure is still reported")
        check(Policy.presentation(current: active, polled: idle, consecutiveUnavailablePolls: 0) == idle,
              "a readable registry always replaces the previous state")
    }

    private static func testRepeatedReservationReusesSlotAndReadsOlderRecords() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let context = OperationPromptContext(clientName: "Synthetic client", targetApp: "Fixture App",
                                             location: .desktop)
        let first = try OperationPromptIPCStore.reserve(instanceID: id, processID: getpid(), context: context,
                                                        at: root, now: 100)
        let second = try OperationPromptIPCStore.reserve(instanceID: id, processID: getpid(), context: context,
                                                         at: root, now: 101)
        check(first.slot == second.slot, "a Helper's next operation replaces its own lingering registration")
        // Helpers up to 0.128.15 also wrote a windowID; the app must keep reading their records.
        let url = try overviewPromptDirectory(at: root)
            .appendingPathComponent("prompt-\(id.uuidString.lowercased()).json")
        guard var older = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            fatalError("the synthetic registration was not a JSON object")
        }
        older["windowID"] = 501
        try CurtainPrivateFile.writeAtomically(try JSONSerialization.data(withJSONObject: older), to: url)
        let active = try OperationPromptIPCStore.activeRecords(at: root, now: 101)
        check(active.map(\.instanceID) == [id], "a registration from an older Helper with a window ID is still read")
    }

    private static func testRegistrationGivesUpOnHeldRegistryLock() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-control-prompt-held-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let instanceID = UUID()
        let context = OperationPromptContext(clientName: "Client", targetApp: "Fixture", location: .background)
        _ = try OperationPromptIPCStore.reserve(instanceID: instanceID, processID: getpid(), context: context, at: root)
        let lockURL = try overviewPromptDirectory(at: root).appendingPathComponent(".registry.lock")
        let holder = open(lockURL.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        check(holder >= 0 && flock(holder, LOCK_EX | LOCK_NB) == 0, "the fixture holds the registry lock")
        defer { _ = close(holder) }
        let started = ProcessInfo.processInfo.systemUptime
        var refused = false
        do { try OperationPromptIPCStore.refresh(instanceID, at: root) } catch { refused = true }
        let waited = ProcessInfo.processInfo.systemUptime - started
        check(refused, "a held registry lock ends in an error instead of a hang")
        check(waited >= OperationPromptIPCStore.registryLockTimeout, "a writer waits for a briefly busy registry")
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
