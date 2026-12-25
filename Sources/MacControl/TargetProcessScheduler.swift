import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// The process identity shared by every window owned by one running application.
struct TargetProcessIdentity: Hashable, Sendable {
    let bundleIdentifier: String
    let pid: Int32
    let processStartSeconds: Int64
    let processStartMicroseconds: Int32

    init?(bundleIdentifier: String?, pid: Int32,
          processStartSeconds: Int64, processStartMicroseconds: Int32) {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty,
              pid > 0, processStartSeconds > 0,
              (0..<1_000_000).contains(processStartMicroseconds) else { return nil }
        self.bundleIdentifier = bundleIdentifier
        self.pid = pid
        self.processStartSeconds = processStartSeconds
        self.processStartMicroseconds = processStartMicroseconds
    }

    /// Identifies an app without a usual bundle ID, for display observations only. The prefix cannot occur in a
    /// valid bundle ID, so this never equals the identity of an app that can be a target.
    init?(observedBundleIdentifier: String?, pid: Int32,
          processStartSeconds: Int64, processStartMicroseconds: Int32) {
        self.init(bundleIdentifier: Self.observationPrefix + (observedBundleIdentifier ?? ""), pid: pid,
                  processStartSeconds: processStartSeconds, processStartMicroseconds: processStartMicroseconds)
    }

    private static let observationPrefix = "observed-only:"

    var isObservationOnly: Bool { bundleIdentifier.hasPrefix(Self.observationPrefix) }

    func matches(bundleIdentifier: String?, pid: Int32,
                 processStartSeconds: Int64, processStartMicroseconds: Int32) -> Bool {
        self.bundleIdentifier == bundleIdentifier
            && self.pid == pid
            && self.processStartSeconds == processStartSeconds
            && self.processStartMicroseconds == processStartMicroseconds
    }

    /// A bounded, deterministic filename; window IDs are intentionally absent so every window of this
    /// exact process shares one exclusive target lock.
    var lockName: String {
        let stableIdentity = "\(bundleIdentifier.utf8.count):\(bundleIdentifier)|\(pid)|\(processStartSeconds)|\(processStartMicroseconds)"
        let digest = SHA256.hash(data: Data(stableIdentity.utf8))
        return "target-" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// A monotonic value whose instance ID changes if its metadata file is recreated.
struct TargetProcessGenerationValue: Equatable, Sendable {
    let instanceID: String
    let value: UInt64
}

struct TargetProcessBoundGeneration: Equatable, Sendable {
    let identity: TargetProcessIdentity
    let generation: TargetProcessGenerationValue
}

/// Helper-local observations carry this value. Display-wide captures can bind to several processes;
/// background app captures and AX refs bind to exactly one process.
struct TargetProcessObservationStamp: Equatable, Sendable {
    let globalEpoch: TargetProcessGenerationValue
    let targets: [TargetProcessBoundGeneration]

    func includes(_ identity: TargetProcessIdentity) -> Bool {
        targets.contains { $0.identity == identity }
    }
}

enum TargetProcessObservationPolicy {
    static func matchesPinnedProcess(_ expected: TargetProcessIdentity,
                                     current: TargetProcessIdentity?) -> Bool {
        current == expected
    }

    /// `mac_mouse` reads the Helper's last capture for both coordinate conversion and policy checks,
    /// including legacy/background routes where the request may omit `screenshot_id`.
    static func shouldValidateLastCapture(tool: String, requestScreenshotID: String?,
                                          captureScreenshotID: String) -> Bool {
        requestScreenshotID == captureScreenshotID || tool == "mac_mouse"
    }

    static func accepts(_ stamp: TargetProcessObservationStamp,
                        for identity: TargetProcessIdentity,
                        using store: TargetProcessGenerationStore) throws -> Bool {
        guard stamp.includes(identity) else { return false }
        return try store.isCurrent(stamp)
    }

    /// Why a stale observation can no longer be used. Every input call advances a generation before it runs, so an
    /// earlier call ends older observations even when it was refused and no app changed.
    static func staleReason(_ stamp: TargetProcessObservationStamp?, using store: TargetProcessGenerationStore) -> String {
        guard let stamp, let current = try? store.isCurrent(stamp) else { return "it can no longer be matched to the current state" }
        return current ? "a target app quit or relaunched after it was taken"
            : "an agent tried another action after it was taken, which ends it even if that action was refused"
    }
}

/// Persistent counters are protected by the scheduler's input/target leases. Metadata is kept in
/// separate owner-only files so old Helpers can continue flocking the legacy `input` file unchanged.
final class TargetProcessGenerationStore {
    private static let recordHeader = "mac-control-observation-generation-v1"
    private let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? SharedLock.sharedFileURL("mac-control-generation-placeholder")
            .deletingLastPathComponent()
    }

    func metadataURL(for identity: TargetProcessIdentity? = nil) -> URL {
        directory.appendingPathComponent("mac-control-generation-\(identity?.lockName ?? Self.globalFileName).state",
                                         isDirectory: false)
    }

    func observationStamp(for identity: TargetProcessIdentity? = nil,
                          including relatedIdentities: [TargetProcessIdentity] = []) throws -> TargetProcessObservationStamp {
        // First use under a live lease establishes a fresh nonce. Existing observation checks below
        // never initialize missing files, so deleting metadata cannot make an old stamp current again.
        let globalEpoch = try read(Self.globalFileName, initializeIfMissing: true)
        var identities = relatedIdentities
        if let identity { identities.append(identity) }
        var unique: [TargetProcessIdentity: TargetProcessIdentity] = [:]
        for candidate in identities { unique[candidate] = candidate }
        let targets = try unique.values.map { candidate in
            TargetProcessBoundGeneration(identity: candidate,
                                         generation: try read(candidate.lockName, initializeIfMissing: true))
        }.sorted { $0.identity.lockName < $1.identity.lockName }
        return TargetProcessObservationStamp(globalEpoch: globalEpoch, targets: targets)
    }

    @discardableResult
    func advanceGlobalEpoch() throws -> TargetProcessGenerationValue {
        try advance(Self.globalFileName)
    }

    @discardableResult
    func advanceTargetGeneration(for identity: TargetProcessIdentity) throws -> TargetProcessGenerationValue {
        try advance(identity.lockName)
    }

    func isCurrent(_ stamp: TargetProcessObservationStamp) throws -> Bool {
        guard try read(Self.globalFileName, initializeIfMissing: false) == stamp.globalEpoch else { return false }
        for target in stamp.targets {
            guard try read(target.identity.lockName, initializeIfMissing: false) == target.generation else { return false }
        }
        return true
    }

    private static let globalFileName = "global"

    private func path(for name: String) -> String {
        directory.appendingPathComponent("mac-control-generation-\(name).state", isDirectory: false).path
    }

    private func read(_ name: String, initializeIfMissing: Bool) throws -> TargetProcessGenerationValue {
        let filePath = path(for: name)
        var descriptor = open(filePath, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT, initializeIfMissing {
            try createRecordIfMissing(filePath)
            descriptor = open(filePath, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        }
        if descriptor < 0, errno == ENOENT {
            throw ToolFailure("Observation generation metadata at \(filePath) is missing; no action was dispatched.", .setup)
        }
        guard descriptor >= 0 else { throw metadataFailure(filePath, operation: "open") }
        defer { close(descriptor) }
        try validateMetadataFile(descriptor, path: filePath)
        return try readRecord(descriptor, path: filePath)
    }

    private func advance(_ name: String) throws -> TargetProcessGenerationValue {
        let filePath = path(for: name)
        let descriptor = open(filePath, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT {
            // Only looking at an app creates its record, so an app that just started has none.
            throw ToolFailure("MacControl has not looked at this app since it started, so no action was dispatched. Look at it first, for example with mac_find or mac_computer_use action=screenshot, then act on what you see.", .staleScreenshot)
        }
        guard descriptor >= 0 else { throw metadataFailure(filePath, operation: "open") }
        defer { close(descriptor) }
        try validateMetadataFile(descriptor, path: filePath)
        let current = try readRecord(descriptor, path: filePath)
        guard current.value < UInt64.max else {
            throw ToolFailure("Observation generation metadata is exhausted; no action was dispatched.", .setup)
        }
        let next = TargetProcessGenerationValue(instanceID: current.instanceID, value: current.value + 1)
        try writeRecord(next, descriptor: descriptor, path: filePath)
        return next
    }

    private func createRecordIfMissing(_ filePath: String) throws {
        let temporaryPath = filePath + ".new-" + UUID().uuidString
        let descriptor = open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw metadataFailure(temporaryPath, operation: "create") }
        var keepTemporary = true
        defer {
            close(descriptor)
            if keepTemporary { _ = unlink(temporaryPath) }
        }
        let initial = TargetProcessGenerationValue(instanceID: UUID().uuidString, value: 0)
        try writeRecord(initial, descriptor: descriptor, path: temporaryPath)
        guard link(temporaryPath, filePath) == 0 || errno == EEXIST else {
            throw metadataFailure(filePath, operation: "publish")
        }
        keepTemporary = false
        _ = unlink(temporaryPath)
    }

    private func validateMetadataFile(_ descriptor: Int32, path: String) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_uid == getuid(),
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              (info.st_mode & mode_t(0o077)) == 0 else {
            throw ToolFailure("Observation generation metadata at \(path) is unsafe; no action was dispatched.", .setup)
        }
    }

    private func readRecord(_ descriptor: Int32, path: String) throws -> TargetProcessGenerationValue {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size > 0, info.st_size <= 256 else {
            throw ToolFailure("Observation generation metadata at \(path) is missing or corrupt; no action was dispatched.", .setup)
        }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        let count = pread(descriptor, &bytes, bytes.count, 0)
        guard count == bytes.count, let record = String(bytes: bytes, encoding: .utf8) else {
            throw ToolFailure("Observation generation metadata at \(path) is unreadable; no action was dispatched.", .setup)
        }
        let fields = record.split(separator: "\n", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0] == Self.recordHeader, !fields[1].isEmpty,
              UUID(uuidString: String(fields[1])) != nil,
              let value = UInt64(fields[2]), fields[3].isEmpty else {
            throw ToolFailure("Observation generation metadata at \(path) is corrupt; no action was dispatched.", .setup)
        }
        return TargetProcessGenerationValue(instanceID: String(fields[1]), value: value)
    }

    private func writeRecord(_ value: TargetProcessGenerationValue,
                             descriptor: Int32, path: String) throws {
        let data = Data("\(Self.recordHeader)\n\(value.instanceID)\n\(value.value)\n".utf8)
        let written = data.withUnsafeBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return 0 }
            var total = 0
            while total < rawBuffer.count {
                let result = pwrite(descriptor, baseAddress.advanced(by: total), rawBuffer.count - total, off_t(total))
                guard result > 0 else { return -1 }
                total += result
            }
            return total
        }
        guard written == data.count, ftruncate(descriptor, off_t(data.count)) == 0,
              fsync(descriptor) == 0 else {
            throw metadataFailure(path, operation: "write")
        }
    }

    private func metadataFailure(_ path: String, operation: String) -> ToolFailure {
        ToolFailure("Could not \(operation) observation generation metadata at \(path): \(String(cString: strerror(errno))). No action was dispatched.", .setup)
    }
}

struct TargetProcessAppDescriptor: Equatable {
    let identity: TargetProcessIdentity
    let localizedName: String?
}

enum TargetProcessIdentityResolver {
    static func unique(query rawQuery: String, pid: Int32? = nil,
                       from applications: [TargetProcessAppDescriptor]) -> TargetProcessIdentity? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let matches: [TargetProcessIdentity]
        if let pid {
            matches = uniqueIdentities(applications.filter {
                $0.identity.pid == pid && appMatches(query, application: $0)
            })
        } else {
            let bundleMatches = uniqueIdentities(applications.filter {
                $0.identity.bundleIdentifier.caseInsensitiveCompare(query) == .orderedSame
            })
            matches = bundleMatches.isEmpty
                ? uniqueIdentities(applications.filter {
                    $0.localizedName?.caseInsensitiveCompare(query) == .orderedSame
                })
                : bundleMatches
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func appMatches(_ query: String, application: TargetProcessAppDescriptor) -> Bool {
        application.identity.bundleIdentifier.caseInsensitiveCompare(query) == .orderedSame
            || application.localizedName?.caseInsensitiveCompare(query) == .orderedSame
    }

    private static func uniqueIdentities(_ applications: [TargetProcessAppDescriptor]) -> [TargetProcessIdentity] {
        Array(Set(applications.map(\.identity)))
    }
}

enum TargetProcessRouteCandidate: Equatable {
    case appQuery(String, pid: Int32?)
    /// The menu bar extras reader accepts GUI accessory apps as well as regular apps.
    /// Keep this route distinct so all other app queries remain regular-app-only.
    case menuBarExtraAppQuery(String, pid: Int32?)
    case accessibilityRef(String)
}

enum TargetProcessGenerationMutationScope: Equatable {
    case none
    case target
    case global
}

enum UserHandoffLockTimeoutDisposition: Equatable {
    case genericBusy
    case pausedUserControlSetup
}

enum UserHandoffLockTimeoutPolicy {
    static func disposition(handoffStateIsPaused: Bool?)
        -> UserHandoffLockTimeoutDisposition {
        handoffStateIsPaused == true ? .pausedUserControlSetup : .genericBusy
    }
}

/// Only routes with an explicit process-bound background path are eligible for target locks.
/// `nil` means callers must keep their legacy global exclusive lock.
enum TargetProcessRoutePolicy {
    private static let axActions: Set<String> = [
        "press", "show_menu", "increment", "decrement", "confirm", "cancel", "raise",
        "scroll_to_visible", "set_value", "focus", "select", "deselect", "expand", "collapse",
        "check", "uncheck"
    ]

    static func candidate(tool: String, arguments: [String: Any],
                          mutatingMenuOperation: Bool) -> TargetProcessRouteCandidate? {
        switch tool {
        case "mac_ui_tree", "mac_find":
            if arguments["root"] != nil { return referenceCandidate(arguments["root"]) }
            return appCandidate(arguments)
        case "mac_dialog_inspect":
            return referenceCandidate(arguments["owner_window_ref"])
        case "mac_menu_bar_extras":
            guard !mutatingMenuOperation else { return nil }
            return menuBarExtraAppCandidate(arguments)
        case "mac_dock_app_item":
            guard !mutatingMenuOperation else { return nil }
            return appCandidate(arguments)
        case "mac_menu_resolve":
            guard isBooleanOrMissing(arguments["open_submenus"]),
                  isBooleanOrMissing(arguments["press_target"]) else { return nil }
            guard !mutatingMenuOperation else { return nil }
            return appCandidate(arguments)
        case "mac_screenshot", "mac_screenshot_markup":
            guard isTrueBoolean(arguments["background"]) else { return nil }
            return appCandidate(arguments)
        case "mac_computer_use":
            guard ["screenshot", "wait_region"].contains(arguments["action"] as? String ?? ""),
                  backgroundDefaultsToTrue(arguments["background"]) else { return nil }
            return appCandidate(arguments, acceptsPID: true)
        case "mac_ax_action":
            guard isTrueBoolean(arguments["background"]),
                  let action = arguments["action"] as? String,
                  axActions.contains(action), action != "focus", action != "raise" else { return nil }
            return referenceCandidate(arguments["ref"])
        case "mac_ax_select_text":
            return referenceCandidate(arguments["ref"])
        default:
            return nil
        }
    }

    static func mutationScope(tool: String, arguments: [String: Any],
                              mutatingMenuOperation: Bool) -> TargetProcessGenerationMutationScope {
        let mutates: Bool
        switch tool {
        case "mac_mouse", "mac_scroll", "mac_type_text", "mac_paste_file", "mac_paste_clipboard",
             "mac_key", "mac_browser_action", "mac_browser_navigate", "mac_browser_download",
             "mac_launch_app", "mac_request_screen_recording", "mac_record_start", "mac_record_stop",
             "mac_prepare_web_accessibility", "mac_curtain_enable":
            mutates = true
        case "mac_ax_action", "mac_ax_select_text":
            mutates = true
        case "mac_screenshot", "mac_screenshot_markup":
            mutates = !isTrueBoolean(arguments["background"])
        case "mac_menu_resolve":
            mutates = mutatingMenuOperation
        case "mac_computer_use":
            let action = arguments["action"] as? String ?? ""
            mutates = ["click", "double_click", "triple_click", "right_click", "middle_click",
                       "move", "drag", "scroll", "type", "key"].contains(action)
                || (action == "screenshot" && arguments["background"] as? Bool == false)
        case "mac_agent_display":
            mutates = ["move", "restore"].contains(arguments["action"] as? String ?? "")
        case "mac_window":
            mutates = arguments["action"] as? String != "list"
        default:
            mutates = false
        }
        guard mutates else { return .none }
        let isTargetScoped = candidate(tool: tool, arguments: arguments,
                                       mutatingMenuOperation: mutatingMenuOperation) != nil
            || backgroundInputCandidate(tool: tool, arguments: arguments) != nil
        return isTargetScoped ? .target : .global
    }

    /// Background pointer and keyboard input goes to one named app, so it ends only that app's observations. It is
    /// not a lock candidate: these events still take the global exclusive lock, one agent at a time.
    static func backgroundInputCandidate(tool: String, arguments: [String: Any]) -> TargetProcessRouteCandidate? {
        switch tool {
        case "mac_computer_use":
            guard backgroundDefaultsToTrue(arguments["background"]),
                  ["click", "double_click", "triple_click", "right_click", "middle_click",
                   "move", "drag", "scroll", "type", "key"].contains(arguments["action"] as? String ?? "") else { return nil }
            return appCandidate(arguments, acceptsPID: true)
        case "mac_type_text", "mac_key", "mac_mouse":
            guard isTrueBoolean(arguments["background"]) else { return nil }
            return appCandidate(arguments)
        default:
            return nil
        }
    }

    private static func appCandidate(_ arguments: [String: Any],
                                     acceptsPID: Bool = false) -> TargetProcessRouteCandidate? {
        guard let rawQuery = arguments["app"] as? String else { return nil }
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        var pid: Int32?
        if let rawPID = arguments["pid"] {
            guard acceptsPID, let value = integerPID(rawPID) else { return nil }
            pid = value
        }
        return .appQuery(query, pid: pid)
    }

    private static func menuBarExtraAppCandidate(_ arguments: [String: Any]) -> TargetProcessRouteCandidate? {
        guard case .appQuery(let query, let pid) = appCandidate(arguments) else { return nil }
        return .menuBarExtraAppQuery(query, pid: pid)
    }

    private static func referenceCandidate(_ raw: Any?) -> TargetProcessRouteCandidate? {
        guard let reference = raw as? String, !reference.isEmpty else { return nil }
        return .accessibilityRef(reference)
    }

    private static func backgroundDefaultsToTrue(_ raw: Any?) -> Bool {
        guard let raw else { return true }
        return isTrueBoolean(raw)
    }

    private static func isTrueBoolean(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    private static func isBooleanOrMissing(_ raw: Any?) -> Bool {
        guard let raw else { return true }
        guard let number = raw as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func integerPID(_ raw: Any) -> Int32? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value.rounded(.towardZero) == value,
              value > 0, value <= Double(Int32.max) else { return nil }
        return Int32(value)
    }
}

/// The lock decision used by `MacControlServer.callTool`. A nil process target means a required
/// operation lock must use the legacy global exclusive input flock.
enum TargetProcessOperationLockPlan: Equatable {
    case unlocked
    case globalExclusive
    case processTarget(TargetProcessRouteCandidate)

    static func make(tool: String, arguments: [String: Any],
                     isInputTool: Bool, hasObservationScope: Bool,
                     mutatingMenuOperation: Bool) -> TargetProcessOperationLockPlan {
        // MacControl.app needs the exclusive input lock to cover the displays, so a call-wide lease here would
        // make every request expire. The handler takes the lock briefly to advance the epoch, then releases it.
        if tool == "mac_curtain_enable" { return .unlocked }
        let requiresLock = isInputTool
            || hasObservationScope
            || mutatingMenuOperation
            || TargetProcessRoutePolicy.mutationScope(
                tool: tool, arguments: arguments,
                mutatingMenuOperation: mutatingMenuOperation) != .none
            || tool == "mac_screenshot_markup"
            || (tool == "mac_window" && arguments["action"] as? String != "list")
        guard requiresLock else { return .unlocked }
        guard let candidate = TargetProcessRoutePolicy.candidate(
            tool: tool, arguments: arguments,
            mutatingMenuOperation: mutatingMenuOperation) else {
            return .globalExclusive
        }
        return .processTarget(candidate)
    }

    var requiresLock: Bool {
        self != .unlocked
    }

    var targetRoute: TargetProcessRouteCandidate? {
        guard case .processTarget(let candidate) = self else { return nil }
        return candidate
    }
}

/// Holds the shared legacy input lock and one process-specific exclusive lock as a single lease.
final class TargetProcessLockLease: @unchecked Sendable {
    private let globalSharedLock: SharedLock
    private let targetExclusiveLock: SharedLock
    private let releaseGuard = NSLock()
    private var released = false

    fileprivate init(globalSharedLock: SharedLock, targetExclusiveLock: SharedLock) {
        self.globalSharedLock = globalSharedLock
        self.targetExclusiveLock = targetExclusiveLock
    }

    func release() {
        releaseGuard.lock()
        guard !released else { releaseGuard.unlock(); return }
        released = true
        releaseGuard.unlock()
        targetExclusiveLock.unlock()
        globalSharedLock.unlock()
    }

    deinit { release() }
}

/// New background operations take a shared lease on the legacy `input` flock and then an exclusive
/// lock for the target process identity. Old Helpers keep taking `input` exclusively and therefore
/// continue to block every new target operation.
final class TargetProcessScheduler {
    private let globalLockName: String
    let generations: TargetProcessGenerationStore

    init(globalLockName: String = "input", generationDirectory: URL? = nil) {
        self.globalLockName = globalLockName
        generations = TargetProcessGenerationStore(directory: generationDirectory)
    }

    func acquire(_ identity: TargetProcessIdentity,
                 timeout: TimeInterval,
                 cancellation: Cancellation,
                 stopWaiting: () -> Bool = { false }) throws -> TargetProcessLockLease? {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        func remaining() -> TimeInterval { max(0, deadline - ProcessInfo.processInfo.systemUptime) }
        let globalSharedLock = SharedLock(globalLockName)
        guard try globalSharedLock.lockShared(timeout: remaining(),
                                              cancellation: cancellation,
                                              stopWaiting: stopWaiting) else { return nil }

        let targetExclusiveLock = SharedLock(identity.lockName)
        do {
            guard try targetExclusiveLock.lock(timeout: remaining(),
                                               cancellation: cancellation,
                                               stopWaiting: stopWaiting) else {
                globalSharedLock.unlock()
                return nil
            }
            return TargetProcessLockLease(globalSharedLock: globalSharedLock,
                                          targetExclusiveLock: targetExclusiveLock)
        } catch {
            globalSharedLock.unlock()
            throw error
        }
    }
}
