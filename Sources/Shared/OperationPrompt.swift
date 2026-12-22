import CoreFoundation
import CoreGraphics
import Darwin
import Foundation

enum OperationPromptLocation: String, Codable, Equatable {
    case background
    case desktop
}

struct OperationPromptContext: Equatable {
    let clientName: String
    let targetApp: String
    let location: OperationPromptLocation
}

struct OperationPromptRecord: Codable, Equatable {
    let instanceID: UUID
    let processID: Int32
    let slot: Int
    let windowID: UInt32?
    let context: OperationPromptContextRecord
    let updatedAt: TimeInterval
}

struct OperationPromptContextRecord: Codable, Equatable {
    let clientName: String
    let targetApp: String
    let location: OperationPromptLocation

    init(_ context: OperationPromptContext) {
        clientName = context.clientName
        targetApp = context.targetApp
        location = context.location
    }
}

enum OperationPromptPresentationPolicy {
    static let maximumNameCharacters = 64
    static let fallbackClientName = "Unknown MCP client"
    static let fallbackTargetApp = "Desktop"
    private static let referenceArgumentKeys = ["ref", "window_ref", "owner_window_ref", "root", "window", "field"]

    static func sanitizedName(_ value: String?, fallback: String) -> String {
        guard let value else { return fallback }
        let scalars = value.unicodeScalars.prefix(256).filter {
            !CharacterSet.controlCharacters.contains($0)
        }
        let trimmed = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        return String(trimmed.prefix(maximumNameCharacters))
    }

    static func clientName(initializeParams: [String: Any], fallback: String = fallbackClientName) -> String {
        let clientInfo = initializeParams["clientInfo"] as? [String: Any]
        return sanitizedName(clientInfo?["name"] as? String, fallback: fallback)
    }

    /// Resolves display text only from trusted process metadata supplied by the caller's local registries.
    /// Request values such as refs and screenshot IDs are opaque lookup keys and are never display fallbacks.
    static func resolvedTargetApp(arguments: [String: Any],
                                  resolveExplicitTarget: (String) -> String?,
                                  resolveReference: (String) -> String?,
                                  resolveScreenshot: (String) -> String?) -> String? {
        if let target = (arguments["app"] as? String) ?? (arguments["bundle_id"] as? String),
           let name = nonemptyResolvedName(resolveExplicitTarget(target)) {
            return name
        }
        for key in referenceArgumentKeys {
            guard let reference = arguments[key] as? String, !reference.isEmpty,
                  let name = nonemptyResolvedName(resolveReference(reference)) else { continue }
            return name
        }
        if let screenshotID = arguments["screenshot_id"] as? String, !screenshotID.isEmpty {
            return nonemptyResolvedName(resolveScreenshot(screenshotID))
        }
        return nil
    }

    static func shouldPresent(toolName: String, arguments: [String: Any]) -> Bool {
        guard toolName.hasPrefix("mac_") else { return false }
        if toolName == "mac_diagnostics" {
            guard let probeValue = arguments["probe_browser_extensions"] else { return false }
            if exactJSONBoolean(probeValue) == false { return false }
        }
        if ["mac_status", "mac_curtain_status", "mac_request_screen_recording"].contains(toolName) { return false }
        if toolName == "mac_window" && arguments["action"] as? String == "list" { return false }
        if toolName == "mac_agent_display" && arguments["action"] as? String == "list" { return false }
        return true
    }

    static func context(toolName: String, arguments: [String: Any], clientName: String,
                        targetApp: String? = nil,
                        desktopName: String = fallbackTargetApp) -> OperationPromptContext? {
        guard shouldPresent(toolName: toolName, arguments: arguments) else { return nil }
        let usesBackground = backgroundMode(toolName: toolName, arguments: arguments)
        let location: OperationPromptLocation = usesBackground ? .background : .desktop
        let target = sanitizedName(targetApp, fallback: desktopName)
        return OperationPromptContext(clientName: sanitizedName(clientName, fallback: fallbackClientName),
                                      targetApp: target, location: location)
    }

    private static func backgroundMode(toolName: String, arguments: [String: Any]) -> Bool {
        if let explicit = arguments["background"] as? Bool { return explicit }
        switch toolName {
        case "mac_computer_use", "mac_launch_app":
            return true
        case "mac_ax_action":
            let deliberateForegroundAction = ["focus", "raise"].contains(arguments["action"] as? String ?? "")
            return arguments["app"] != nil && !deliberateForegroundAction
        default:
            return false
        }
    }

    private static func exactJSONBoolean(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func nonemptyResolvedName(_ value: String?) -> String? {
        guard let value else { return nil }
        let name = sanitizedName(value, fallback: "")
        return name.isEmpty ? nil : name
    }
}

/// Keeps per-helper operation disclosures compact and grouped against the visible screen's top-right edge.
/// Stack slots continue downward first, then move into columns to the left as before.
enum OperationPromptLayoutPolicy {
    static let panelSize = CGSize(width: 280, height: 40)
    static let edgeInset: CGFloat = 12
    static let stackSpacing: CGFloat = 6

    static func rowsPerColumn(in visibleFrame: CGRect) -> Int {
        let height = min(panelSize.height, max(1, visibleFrame.size.height - 2 * edgeInset))
        let availableHeight = max(0, visibleFrame.size.height - 2 * edgeInset)
        return max(1, Int((availableHeight + stackSpacing) / (height + stackSpacing)))
    }

    static func frame(in visibleFrame: CGRect, stackIndex: Int) -> CGRect {
        let width = min(panelSize.width, max(1, visibleFrame.size.width - 2 * edgeInset))
        let height = min(panelSize.height, max(1, visibleFrame.size.height - 2 * edgeInset))
        let slot = max(0, stackIndex)
        let rows = rowsPerColumn(in: visibleFrame)
        let row = slot % rows
        let column = slot / rows
        let horizontalOffset = CGFloat(column) * (width + stackSpacing)
        let verticalOffset = CGFloat(row) * (height + stackSpacing)
        let x = visibleFrame.maxX - width - edgeInset - horizontalOffset
        let y = visibleFrame.maxY - height - edgeInset - verticalOffset
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

enum OperationPromptTransientVisibilityPolicy {
    static let duration: TimeInterval = 1.8

    static func isVisible(elapsed: TimeInterval) -> Bool {
        elapsed.isFinite && elapsed >= 0 && elapsed < duration
    }

    static func remainingDuration(elapsed: TimeInterval) -> TimeInterval {
        guard elapsed.isFinite, elapsed >= 0 else { return duration }
        return max(0, duration - elapsed)
    }
}

/// Per-user, app-neutral runtime registrations. Each Helper gets its own owner-only file so concurrent
/// server processes cannot overwrite one another. The directory inherits CurtainIPCStore's verified runtime root.
enum OperationPromptIPCStore {
    static let lifetimeSeconds: TimeInterval = 60
    static let maximumOverviewRecordFiles = 128
    private static let maximumOverviewDirectoryEntries = 256
    private static let directoryName = "operation-prompts"
    private static let filePrefix = "prompt-"
    private static let lockFileName = ".registry.lock"
    private static let maximumFileBytes = 4096

    static func reserve(instanceID: UUID, processID: Int32, context: OperationPromptContext,
                        at baseDirectory: URL? = nil,
                        now: TimeInterval? = nil) throws -> OperationPromptRecord {
        let contextRecord = OperationPromptContextRecord(context)
        guard processID > 0, now?.isFinite != false, valid(contextRecord) else {
            throw CurtainPrivateFile.error(EINVAL, path: "operation prompt reservation")
        }
        guard let directory = try directoryURL(baseDirectory: baseDirectory, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: "operation prompt runtime directory")
        }
        return try withRegistryLock(in: directory) {
            let timestamp = now ?? Date().timeIntervalSince1970
            guard timestamp.isFinite else { throw CurtainPrivateFile.error(EINVAL, path: "operation prompt timestamp") }
            let active = try readActiveRecords(in: directory, now: timestamp)
            let occupied = Set(active.map(\.slot))
            var slot = 0
            while occupied.contains(slot) { slot += 1 }
            let record = OperationPromptRecord(instanceID: instanceID, processID: processID, slot: slot,
                                               windowID: nil, context: contextRecord, updatedAt: timestamp)
            try write(record, in: directory)
            return record
        }
    }

    static func setWindowID(_ windowID: UInt32, for instanceID: UUID,
                            at baseDirectory: URL? = nil,
                            now: TimeInterval? = nil) throws {
        guard windowID > 0, now?.isFinite != false,
              let directory = try directoryURL(baseDirectory: baseDirectory, create: false) else {
            throw CurtainPrivateFile.error(EINVAL, path: "operation prompt window registration")
        }
        try withRegistryLock(in: directory) {
            let timestamp = now ?? Date().timeIntervalSince1970
            guard timestamp.isFinite else { throw CurtainPrivateFile.error(EINVAL, path: "operation prompt timestamp") }
            guard let current = try readRecord(instanceID, in: directory) else {
                throw CurtainPrivateFile.error(ENOENT, path: "operation prompt reservation")
            }
            let updated = OperationPromptRecord(instanceID: current.instanceID, processID: current.processID,
                                                slot: current.slot, windowID: windowID,
                                                context: current.context, updatedAt: timestamp)
            try write(updated, in: directory)
        }
    }

    static func refresh(_ instanceID: UUID, at baseDirectory: URL? = nil,
                        now: TimeInterval? = nil) throws {
        guard now?.isFinite != false,
              let directory = try directoryURL(baseDirectory: baseDirectory, create: false) else {
            throw CurtainPrivateFile.error(ENOENT, path: "operation prompt runtime directory")
        }
        try withRegistryLock(in: directory) {
            let timestamp = now ?? Date().timeIntervalSince1970
            guard timestamp.isFinite else { throw CurtainPrivateFile.error(EINVAL, path: "operation prompt timestamp") }
            guard let current = try readRecord(instanceID, in: directory) else {
                throw CurtainPrivateFile.error(ENOENT, path: "operation prompt reservation")
            }
            let updated = OperationPromptRecord(instanceID: current.instanceID, processID: current.processID,
                                                slot: current.slot, windowID: current.windowID,
                                                context: current.context, updatedAt: timestamp)
            try write(updated, in: directory)
        }
    }

    static func activeRecords(at baseDirectory: URL? = nil,
                              now: TimeInterval? = nil) throws -> [OperationPromptRecord] {
        guard now?.isFinite != false,
              let directory = try directoryURL(baseDirectory: baseDirectory, create: false) else { return [] }
        return try withRegistryLock(in: directory) {
            let timestamp = now ?? Date().timeIntervalSince1970
            guard timestamp.isFinite else { throw CurtainPrivateFile.error(EINVAL, path: "operation prompt timestamp") }
            return try readActiveRecords(in: directory, now: timestamp)
        }
    }

    /// A read-only, nonblocking snapshot for MacControl.app's menu. A missing runtime directory or a busy
    /// registry lock returns nil so the UI cannot mistake an unavailable registry for zero active operations.
    /// The read is bounded by maximumRecordFiles and never creates a directory or lock file.
    static func readOnlyActiveRecords(at baseDirectory: URL? = nil,
                                      now: TimeInterval? = nil,
                                      maximumRecordFiles: Int) throws -> [OperationPromptRecord]? {
        guard maximumRecordFiles > 0, maximumRecordFiles <= Self.maximumOverviewRecordFiles,
              now?.isFinite != false else {
            throw CurtainPrivateFile.error(EINVAL, path: "operation prompt overview limits")
        }
        guard let directory = try directoryURL(baseDirectory: baseDirectory, create: false) else { return nil }
        let timestamp = now ?? Date().timeIntervalSince1970
        guard timestamp.isFinite else { throw CurtainPrivateFile.error(EINVAL, path: "operation prompt timestamp") }
        return try withRegistryReadLockIfAvailable(in: directory) {
            try readActiveRecords(in: directory, now: timestamp,
                                  maximumRecordFiles: maximumRecordFiles,
                                  maximumDirectoryEntries: maximumOverviewDirectoryEntries,
                                  pruneExpired: false)
        }
    }

    /// Removes expired registrations without returning their contents. If another Helper is using the
    /// registry, this tick skips cleanup and lets a later startup or timer tick retry.
    static func pruneExpiredRecords(at baseDirectory: URL? = nil,
                                    now: TimeInterval? = nil) throws {
        guard now?.isFinite != false else {
            throw CurtainPrivateFile.error(EINVAL, path: "operation prompt timestamp")
        }
        guard let directory = try directoryURL(baseDirectory: baseDirectory, create: false) else { return }
        _ = try withRegistryLockIfAvailable(in: directory) {
            let timestamp = now ?? Date().timeIntervalSince1970
            guard timestamp.isFinite else {
                throw CurtainPrivateFile.error(EINVAL, path: "operation prompt timestamp")
            }
            _ = try readActiveRecords(in: directory, now: timestamp)
        }
    }

    static func retire(_ instanceID: UUID, at baseDirectory: URL? = nil) throws {
        guard let directory = try directoryURL(baseDirectory: baseDirectory, create: false) else { return }
        try withRegistryLock(in: directory) { try retireUnlocked(instanceID, in: directory) }
    }

    private static func readActiveRecords(in directory: URL,
                                          now: TimeInterval,
                                          maximumRecordFiles: Int? = nil,
                                          maximumDirectoryEntries: Int? = nil,
                                          pruneExpired: Bool = true) throws -> [OperationPromptRecord] {
        let urls: [URL]
        if let maximumDirectoryEntries {
            var enumerationError: Error?
            guard let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants, .skipsPackageDescendants],
                errorHandler: { _, error in enumerationError = error; return false }) else {
                throw CurtainPrivateFile.error(EIO, path: directory.path)
            }
            var visitedEntries = 0
            var matchingURLs: [URL] = []
            while let url = enumerator.nextObject() as? URL {
                visitedEntries += 1
                if visitedEntries > maximumDirectoryEntries {
                    throw CurtainPrivateFile.error(EFBIG, path: directory.path)
                }
                if url.lastPathComponent.hasPrefix(filePrefix) && url.pathExtension == "json" {
                    matchingURLs.append(url)
                    if let maximumRecordFiles, matchingURLs.count > maximumRecordFiles {
                        throw CurtainPrivateFile.error(EFBIG, path: directory.path)
                    }
                }
            }
            if let enumerationError { throw enumerationError }
            urls = matchingURLs.sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else {
            urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(filePrefix) && $0.pathExtension == "json" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        if let maximumRecordFiles, urls.count > maximumRecordFiles {
            throw CurtainPrivateFile.error(EFBIG, path: directory.path)
        }
        var active: [OperationPromptRecord] = []
        for url in urls {
            guard let data = try CurtainPrivateFile.read(url, maxBytes: maximumFileBytes),
                  let record = try? JSONDecoder().decode(OperationPromptRecord.self, from: data),
                  url.lastPathComponent == filePrefix + record.instanceID.uuidString.lowercased() + ".json",
                  record.processID > 0, record.slot >= 0,
                  record.windowID == nil || record.windowID! > 0,
                  record.updatedAt.isFinite, valid(record.context) else {
                throw CurtainPrivateFile.error(EINVAL, path: url.path)
            }
            let age = now - record.updatedAt
            guard age.isFinite else { throw CurtainPrivateFile.error(EINVAL, path: url.path) }
            if abs(age) > lifetimeSeconds {
                if pruneExpired { try retireUnlocked(record.instanceID, in: directory) }
            } else {
                active.append(record)
            }
        }
        return active
    }

    private static func readRecord(_ instanceID: UUID, in directory: URL) throws -> OperationPromptRecord? {
        let url = fileURL(for: instanceID, in: directory)
        guard let data = try CurtainPrivateFile.read(url, maxBytes: maximumFileBytes) else { return nil }
        guard let record = try? JSONDecoder().decode(OperationPromptRecord.self, from: data),
              record.instanceID == instanceID, record.processID > 0, record.slot >= 0,
              record.windowID == nil || record.windowID! > 0,
              record.updatedAt.isFinite, valid(record.context) else {
            throw CurtainPrivateFile.error(EINVAL, path: url.path)
        }
        return record
    }

    private static func write(_ record: OperationPromptRecord, in directory: URL) throws {
        guard record.processID > 0, record.slot >= 0,
              record.windowID == nil || record.windowID! > 0,
              record.updatedAt.isFinite, valid(record.context) else {
            throw CurtainPrivateFile.error(EINVAL, path: "operation prompt record")
        }
        let data = try JSONEncoder().encode(record)
        guard data.count <= maximumFileBytes else { throw CurtainPrivateFile.error(EFBIG, path: directory.path) }
        try CurtainPrivateFile.writeAtomically(data, to: fileURL(for: record.instanceID, in: directory))
    }

    private static func valid(_ context: OperationPromptContextRecord) -> Bool {
        context.clientName == OperationPromptPresentationPolicy.sanitizedName(
            context.clientName, fallback: OperationPromptPresentationPolicy.fallbackClientName)
            && context.targetApp == OperationPromptPresentationPolicy.sanitizedName(
                context.targetApp, fallback: OperationPromptPresentationPolicy.fallbackTargetApp)
    }

    private static func retireUnlocked(_ instanceID: UUID, in directory: URL) throws {
        let url = fileURL(for: instanceID, in: directory)
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw CurtainPrivateFile.error(errno, path: url.path)
        }
        guard info.st_uid == geteuid(), (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (info.st_mode & mode_t(0o777)) == mode_t(0o600) else {
            throw CurtainPrivateFile.error(EACCES, path: url.path)
        }
        guard unlink(url.path) == 0 else { throw CurtainPrivateFile.error(errno, path: url.path) }
    }

    private static func withRegistryLock<T>(in directory: URL, _ body: () throws -> T) throws -> T {
        guard let result = try withRegistryLock(in: directory, nonblocking: false, body) else {
            throw CurtainPrivateFile.error(EIO, path: lockFileName)
        }
        return result
    }

    private static func withRegistryLockIfAvailable<T>(in directory: URL,
                                                       _ body: () throws -> T) throws -> T? {
        try withRegistryLock(in: directory, nonblocking: true, body)
    }

    private static func withRegistryReadLockIfAvailable<T>(in directory: URL,
                                                           _ body: () throws -> T) throws -> T? {
        let url = directory.appendingPathComponent(lockFileName, isDirectory: false)
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw CurtainPrivateFile.error(errno, path: url.path)
        }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CurtainPrivateFile.error(errno, path: url.path) }
        guard info.st_uid == geteuid(), (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (info.st_mode & mode_t(0o777)) == mode_t(0o600) else {
            throw CurtainPrivateFile.error(EACCES, path: url.path)
        }
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else {
            let code = errno
            if code == EWOULDBLOCK || code == EAGAIN { return nil }
            throw CurtainPrivateFile.error(code, path: url.path)
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try body()
    }

    private static func withRegistryLock<T>(in directory: URL,
                                            nonblocking: Bool,
                                            _ body: () throws -> T) throws -> T? {
        let url = directory.appendingPathComponent(lockFileName, isDirectory: false)
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw CurtainPrivateFile.error(errno, path: url.path) }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CurtainPrivateFile.error(errno, path: url.path) }
        guard info.st_uid == geteuid(), (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (info.st_mode & mode_t(0o777)) == mode_t(0o600) else {
            throw CurtainPrivateFile.error(EACCES, path: url.path)
        }
        let lockMode = nonblocking ? LOCK_EX | LOCK_NB : LOCK_EX
        guard flock(descriptor, lockMode) == 0 else {
            let code = errno
            if nonblocking && (code == EWOULDBLOCK || code == EAGAIN) { return nil }
            throw CurtainPrivateFile.error(code, path: url.path)
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try body()
    }

    private static func directoryURL(baseDirectory: URL?, create: Bool) throws -> URL? {
        guard let runtime = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory, create: create) else {
            return nil
        }
        let directory = runtime.appendingPathComponent(directoryName, isDirectory: true)
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            guard errno == ENOENT else { throw CurtainPrivateFile.error(errno, path: directory.path) }
            guard create else { return nil }
            guard mkdir(directory.path, mode_t(0o700)) == 0 || errno == EEXIST else {
                throw CurtainPrivateFile.error(errno, path: directory.path)
            }
        }
        try CurtainPrivateFile.verifyDirectory(directory, permissions: mode_t(0o700))
        return directory
    }

    private static func fileURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(filePrefix + id.uuidString.lowercased() + ".json", isDirectory: false)
    }
}

/// Display-only projection for MacControl.app. These values intentionally omit all registry identifiers.
struct OperationPromptOverviewEntry: Equatable {
    let clientName: String
    let targetApp: String
    let location: OperationPromptLocation
}

enum OperationPromptOverviewPresentation: Equatable {
    case unavailable
    case available(activeCount: Int, entries: [OperationPromptOverviewEntry], omittedCount: Int)
}

enum OperationPromptOverviewPolicy {
    static let maximumVisibleEntries = 6
    static let maximumRegistryFiles = OperationPromptIPCStore.maximumOverviewRecordFiles

    static func read(at baseDirectory: URL? = nil,
                     now: TimeInterval? = nil) -> OperationPromptOverviewPresentation {
        do {
            guard let records = try OperationPromptIPCStore.readOnlyActiveRecords(
                at: baseDirectory, now: now, maximumRecordFiles: maximumRegistryFiles) else {
                return .unavailable
            }
            return presentation(for: records)
        } catch {
            return .unavailable
        }
    }

    static func presentation(for records: [OperationPromptRecord]) -> OperationPromptOverviewPresentation {
        let entries = records.map { record in
            OperationPromptOverviewEntry(
                clientName: OperationPromptPresentationPolicy.sanitizedName(
                    record.context.clientName, fallback: OperationPromptPresentationPolicy.fallbackClientName),
                targetApp: OperationPromptPresentationPolicy.sanitizedName(
                    record.context.targetApp, fallback: OperationPromptPresentationPolicy.fallbackTargetApp),
                location: record.context.location)
        }.sorted { lhs, rhs in
            if lhs.clientName != rhs.clientName { return lhs.clientName < rhs.clientName }
            if lhs.targetApp != rhs.targetApp { return lhs.targetApp < rhs.targetApp }
            return lhs.location.rawValue < rhs.location.rawValue
        }
        let visibleEntries = Array(entries.prefix(maximumVisibleEntries))
        return .available(activeCount: entries.count, entries: visibleEntries,
                          omittedCount: entries.count - visibleEntries.count)
    }

    static func activeOperationCount(in presentation: OperationPromptOverviewPresentation) -> Int {
        guard case let .available(activeCount, _, _) = presentation else { return 0 }
        return max(0, activeCount)
    }
}

enum OperationPromptWindowPolicy {
    static let ignoresMouseEvents = true
    static let canBecomeKey = false
    static let canBecomeMain = false
    static let usesNonactivatingPanelStyle = true
    static let helperBundleIdentifier = "tw.com.eaman.MacControl.control"

    static func excludesCaptureWindow(bundleIdentifier: String?) -> Bool {
        bundleIdentifier == helperBundleIdentifier
    }

    static func excludedWindows<Window>(from windows: [Window],
                                        bundleIdentifier: (Window) -> String?) -> [Window] {
        windows.filter { excludesCaptureWindow(bundleIdentifier: bundleIdentifier($0)) }
    }
}
